#!/usr/bin/env bash

set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="${ROOT}/lemmy-migrator.sh"
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

# shellcheck source=../lemmy-migrator.sh
source "$SCRIPT"
API_TMP="$TEST_TMP"

passed=0
failed=0

pass() { echo "ok - $1"; ((passed++)); }
fail() { echo "not ok - $1"; ((failed++)); }

run_test() {
    local name="$1"
    shift
    if ("$@"); then pass "$name"; else fail "$name"; fi
}

test_resume_state_is_target_scoped() {
    EXPORT_DIR="${TEST_TMP}/export"
    [[ "$(resume_key 'https://one.example' 'https://remote.example/c/test')" != \
       "$(resume_key 'https://two.example' 'https://remote.example/c/test')" ]]
}

test_legacy_resume_state_is_migrated() {
    EXPORT_DIR="${TEST_TMP}/legacy"
    mkdir -p "$EXPORT_DIR"
    printf '%s\n' 'https://remote.example/c/test' >"${EXPORT_DIR}/.imported_communities"
    prepare_resume_state 'https://target.example'
    grep -qxF "$(resume_key 'https://target.example' 'https://remote.example/c/test')" "$RESUME_FILE"
}

test_dry_run_does_not_create_resume_state() {
    local export_dir="${TEST_TMP}/dry-run"
    mkdir -p "$export_dir"
    printf '%s\n' '{"format":"lemmy-migrator","format_version":1,"communities":[{"name":"test","ap_id":"https://remote.example/c/test"}]}' >"${export_dir}/communities.json"
    (
        EXPORT_DIR="$export_dir"
        DRY_RUN=1
        login() { API_VERSION=4; API_BASE='https://target.example/api/v4'; }
        fetch_account() { :; }
        resolve_community() { RESOLVED_ID=42; }
        do_import 'https://target.example' '' '' 'token' >/dev/null
    )
    [[ ! -e "${export_dir}/.imported_communities" ]]
}

# Runs an export against a canned account response.
export_account() {
    local version="$1" response="$2"
    EXPORT_DIR="${TEST_TMP}/account"
    rm -rf "$EXPORT_DIR"
    login() { API_VERSION="$version"; API_BASE="https://source.example/api/v${version}"; }
    api_request() {
        case "$2" in */api/v3/site|*/api/v4/account) ;; *) return 1 ;; esac
        API_HTTP_CODE=200
        API_RESPONSE="$response"
    }
    do_export 'https://source.example' '' '' 'token'
}

test_v3_export() {
    export_account 3 '{"my_user":{"follows":[
        {"community":{"name":"b","actor_id":"https://mbin.example/m/b","nsfw":true}},
        {"community":{"name":"a","actor_id":"https://lemmy.example/c/a","nsfw":false}}]}}' >/dev/null
    jq -e '[.communities[] | [.name, .ap_id, .nsfw]] ==
        [["a","https://lemmy.example/c/a",false],["b","https://mbin.example/m/b",true]]' \
        "${EXPORT_DIR}/communities.json" >/dev/null
}

test_large_v4_export() {
    export_account 4 "$(jq -nc '{follows:[range(500) | {community:{
        name:"c\(.)",ap_id:"https://lemmy.example/c/c\(.)",sidebar:("x" * 1000)}}]}')" >/dev/null
    [[ "$(jq '.communities | length' "${EXPORT_DIR}/communities.json")" -eq 500 ]]
}

test_empty_export() {
    export_account 3 '{"my_user":{"follows":[]}}' >/dev/null
    [[ "$(jq '.communities | length' "${EXPORT_DIR}/communities.json")" -eq 0 ]]
}

test_missing_subscription_list_is_rejected() {
    local output
    output=$( (export_account 4 '{"local_user_view":{}}') 2>&1) && return 1
    [[ "$output" == *'no subscription list'* ]]
}

test_invalid_v3_token_is_rejected() {
    local output
    output=$( (export_account 3 '{"version":"0.19.22"}') 2>&1) && return 1
    [[ "$output" == *'did not accept the token'* && ! -e "${TEST_TMP}/account/communities.json" ]]
}

test_v1_without_v4_api_is_rejected() {
    local output
    output=$( (
        api_request() {
            API_HTTP_CODE=200
            API_RESPONSE='{"version":"1.0.0"}'
            [[ "$2" == */api/v3/site ]] || { API_HTTP_CODE=503; API_RESPONSE=''; }
        }
        detect_api 'https://source.example'
    ) 2>&1) && return 1
    [[ "$output" == *'API v4 is unavailable'* ]]
}

# Runs an import of five communities whose resolution always ends with the given status.
failing_import() {
    local status="$1" response="$2"
    EXPORT_DIR="${TEST_TMP}/failing"
    ASSUME_YES=1
    mkdir -p "$EXPORT_DIR"
    jq -n '{format:"lemmy-migrator",format_version:1,communities:[range(5) |
        {name:"c\(.)",ap_id:"https://remote.example/c/c\(.)"}]}' >"${EXPORT_DIR}/communities.json"
    login() { API_VERSION=3; API_BASE='https://target.example/api/v3'; }
    fetch_account() { :; }
    api_request() { API_HTTP_CODE="$status"; API_RESPONSE="$response"; }
    do_import 'https://target.example' '' '' 'token'
}

test_import_continues_after_unresolved_community() {
    local output
    output=$( (failing_import 400 '{"error":"couldnt_find_object"}') 2>&1) && return 1
    [[ "$output" == *'[5/5]'*'couldnt_find_object'*'5 failed'* ]]
}

test_import_stops_at_rate_limit() {
    local output
    output=$( (failing_import 400 '{"error":"rate_limit_error"}') 2>&1) && return 1
    [[ "$output" == *'[1/5]'*'rate limit'* && "$output" != *'[2/5]'* ]]
}

test_import_stops_when_target_is_down() {
    local output
    output=$( (failing_import 000 '') 2>&1) && return 1
    [[ "$output" == *'[3/5]'*'does not respond'* && "$output" != *'[4/5]'* ]]
}

test_secrets_stay_out_of_curl_arguments() {
    local args_file="${TEST_TMP}/curl-args" stdin_file="${TEST_TMP}/curl-stdin"
    REQUEST_DELAY=0
    API_TOKEN='secret-token'
    curl() { printf '%s\n' "$@" >"$args_file"; cat >"$stdin_file"; printf '200'; }
    api_request POST 'https://target.example/login' '{"password":"secret-\"pass\\word"}'
    ! grep -q secret "$args_file" && \
        grep -qF 'Bearer secret-token' "$stdin_file" && \
        grep -qF 'data-binary = "{\"password\":\"secret-\\\"pass\\\\word\"}"' "$stdin_file"
}

test_status_is_retried() {
    local initial_status="$1" error="${2:-transient}" counter_file="${TEST_TMP}/retry-count-${1}"
    printf '0\n' >"$counter_file"
    REQUEST_DELAY=0
    MAX_RETRIES=2
    RETRY_BASE_DELAY=0
    sleep() { :; }
    curl() {
        local output_file='' header_file='' previous='' arg count
        for arg in "$@"; do
            [[ "$previous" == '-o' ]] && output_file="$arg"
            [[ "$previous" == '-D' ]] && header_file="$arg"
            previous="$arg"
        done
        count=$(<"$counter_file")
        count=$((count + 1))
        printf '%s\n' "$count" >"$counter_file"
        if [[ "$count" -eq 1 ]]; then
            [[ "$initial_status" -eq 429 ]] && printf 'Retry-After: 0\r\n' >"$header_file" || : >"$header_file"
            printf '{"error":"%s"}' "$error" >"$output_file"
            printf '%s' "$initial_status"
        else
            : >"$header_file"
            printf '{"ok":true}' >"$output_file"
            printf '200'
        fi
    }
    api_request GET 'https://target.example/api/v4/site' >/dev/null 2>&1
    [[ "$(<"$counter_file")" -eq 2 && "$API_HTTP_CODE" -eq 200 && "$API_RESPONSE" == '{"ok":true}' ]]
}

test_rate_limit_is_retried() { test_status_is_retried 429; }
test_v3_rate_limit_is_retried() { test_status_is_retried 400 rate_limit_error; }
test_server_error_is_retried() { test_status_is_retried 503; }

test_missing_option_value_is_rejected() {
    local output
    output=$("$SCRIPT" export --source 2>&1)
    [[ $? -ne 0 && "$output" == *'--source requires a non-empty value'* ]]
}

test_empty_option_value_is_rejected() {
    local output
    output=$("$SCRIPT" import --export-dir '' 2>&1)
    [[ $? -ne 0 && "$output" == *'--export-dir requires a non-empty value'* ]]
}

test_next_option_is_not_consumed_as_value() {
    local output
    output=$("$SCRIPT" export --source --token token 2>&1)
    [[ $? -ne 0 && "$output" == *'--source requires a non-empty value'* ]]
}

test_invalid_retry_configuration_is_rejected() {
    local output
    output=$(MAX_RETRIES=invalid "$SCRIPT" export --source https://source.example --token token 2>&1)
    [[ $? -ne 0 && "$output" == *'MAX_RETRIES must be a non-negative integer'* ]]
}

test_invalid_url_is_rejected_before_any_request() {
    local output
    output=$("$SCRIPT" full --source https://source.example --source-token a \
        --target target.example --target-token b 2>&1) && return 1
    [[ "$output" == *'Invalid instance URL: target.example'* && "$output" != *'==='* ]]
}

run_test 'resume state is scoped to the target' test_resume_state_is_target_scoped
run_test 'legacy resume state is migrated to the current target' test_legacy_resume_state_is_migrated
run_test 'dry runs do not create resume state' test_dry_run_does_not_create_resume_state
run_test 'API v3 subscriptions are exported' test_v3_export
run_test 'large API v4 subscription lists are exported' test_large_v4_export
run_test 'accounts without subscriptions are exported' test_empty_export
run_test 'missing subscription lists are rejected' test_missing_subscription_list_is_rejected
run_test 'invalid API v3 tokens are rejected' test_invalid_v3_token_is_rejected
run_test 'Lemmy 1.x without API v4 is rejected' test_v1_without_v4_api_is_rejected
run_test 'imports continue after an unresolved community' test_import_continues_after_unresolved_community
run_test 'imports stop at a persistent rate limit' test_import_stops_at_rate_limit
run_test 'imports stop when the target is down' test_import_stops_when_target_is_down
run_test 'secrets stay out of the curl arguments' test_secrets_stay_out_of_curl_arguments
run_test 'Lemmy 0.19 rate limits are retried' test_v3_rate_limit_is_retried
run_test 'HTTP 429 responses are retried' test_rate_limit_is_retried
run_test 'HTTP 503 responses are retried' test_server_error_is_retried
run_test 'missing option values are rejected' test_missing_option_value_is_rejected
run_test 'empty option values are rejected' test_empty_option_value_is_rejected
run_test 'another option is not consumed as a value' test_next_option_is_not_consumed_as_value
run_test 'invalid URLs are rejected before any request' test_invalid_url_is_rejected_before_any_request
run_test 'invalid retry configuration is rejected' test_invalid_retry_configuration_is_rejected

echo "${passed} passed, ${failed} failed"
[[ "$failed" -eq 0 ]]
