#!/usr/bin/env bash
# lemmy-migrator.sh
# Copyright (c) 2026 Oliver Pifferi, E-Mail: oliver@pifferi.net
# ---------------------
# Migrates community subscriptions between two Lemmy instances.
# Dependencies: curl, jq

set -o pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

EXPORT_DIR="${EXPORT_DIR:-lemmy_export}"
if [[ "$EXPORT_DIR" != /* ]]; then
    EXPORT_DIR="$(pwd)/${EXPORT_DIR}"
fi

REQUEST_DELAY="${REQUEST_DELAY:-0.5}"
MAX_RETRIES="${MAX_RETRIES:-3}"
RETRY_BASE_DELAY="${RETRY_BASE_DELAY:-1}"
RATE_LIMIT_DELAY="${RATE_LIMIT_DELAY:-60}"
DEBUG=0
DRY_RUN=0
ASSUME_YES=0
API_VERSION=""
API_BASE=""
API_TOKEN=""
API_TMP=""
RESUME_FILE="${EXPORT_DIR}/.imported_communities"

# ---------------------------------------------------------------------------
# Helper functions
# ---------------------------------------------------------------------------

usage() {
    cat <<'EOF'
Lemmy Migrator — export and import subscribed communities

Usage:
  ./lemmy-migrator.sh export --source URL [--user NAME --password PASS | --token TOKEN]
  ./lemmy-migrator.sh import --target URL [--user NAME --password PASS | --token TOKEN] [--dry-run] [--yes]
  ./lemmy-migrator.sh full   --source URL --source-user NAME --source-password PASS \
                             --target URL --target-user NAME --target-password PASS [--yes]

Options:
  --source URL       Source Lemmy instance
  --target URL       Target Lemmy instance
  --user NAME        Username or email for export/import
  --password PASS    Account password
  --token TOKEN      Lemmy JWT/Bearer token
  --dry-run          Resolve communities without subscribing
  --yes              Skip the confirmation prompt
  --debug            Verbose curl output (authorization headers are hidden)
  --source-user NAME
                     Username or email on the source instance (full)
  --source-password PASS
                     Account password for the source instance (full)
  --source-token TOK Token for the source instance (full)
  --target-user NAME Username or email on the target instance (full)
  --target-password PASS
                     Account password for the target instance (full)
  --target-token TOK Token for the target instance (full)
  --export-dir PATH  Export directory (default: ./lemmy_export)
  -h, --help         Show this help

Credentials can also be supplied via SOURCE_TOKEN, SOURCE_PASSWORD,
TARGET_TOKEN and TARGET_PASSWORD environment variables.

MAX_RETRIES, RETRY_BASE_DELAY, RATE_LIMIT_DELAY and REQUEST_DELAY tune retries
and pauses between requests.
EOF
}

die() { echo "  ✗ $*" >&2; exit 1; }
rdelay() { sleep "$REQUEST_DELAY"; }

check_deps() {
    local missing=() cmd
    for cmd in curl jq; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Error: Missing required tools: ${missing[*]}"
        echo "  Debian/Ubuntu: sudo apt install curl jq"
        echo "  macOS:         brew install jq"
        exit 1
    fi
}

normalise_url() {
    local url="${1%/}"
    [[ "$url" =~ ^https?://[^/]+$ ]] || die "Invalid instance URL: ${1} (expected https://instance.example)"
    printf '%s' "$url"
}

# Escapes a value for a double-quoted string in a curl config file.
curl_quote() {
    printf '%s' "$1" | sed 's/[\\"]/\\&/g'
}

is_success() { [[ "$API_HTTP_CODE" =~ ^2[0-9][0-9]$ ]]; }

# Lemmy 0.19 reports rate limits as HTTP 400, Lemmy 1.x as HTTP 429.
is_rate_limited() {
    [[ "$API_HTTP_CODE" == 429 ]] || \
        [[ "$API_HTTP_CODE" == 400 && "$API_RESPONSE" == *'"rate_limit_error"'* ]]
}

api_error() {
    local message
    [[ "$API_HTTP_CODE" == 000 ]] && { printf 'no response'; return; }
    message=$(jq -r '.error // .message // "unknown error"' <<<"$API_RESPONSE" 2>/dev/null)
    printf 'HTTP %s: %s' "$API_HTTP_CODE" "${message:-unexpected response}"
}

# Sets API_RESPONSE and API_HTTP_CODE; the code is 000 if no response arrived.
api_request() {
    local method="$1" url="$2" data="${3:-}" body headers config='' rc
    local attempt=0 retry_delay retry_after
    [[ -n "$API_TMP" ]] || API_TMP=$(mktemp -d) || die "Could not create a temporary directory."
    body="${API_TMP}/body"
    headers="${API_TMP}/headers"

    # Token and request body go through stdin to stay out of the process list.
    [[ -n "$API_TOKEN" ]] && \
        config+="header = \"Authorization: Bearer $(curl_quote "$API_TOKEN")\""$'\n'
    [[ -n "$data" ]] && \
        config+="header = \"Content-Type: application/json\""$'\n'"data-binary = \"$(curl_quote "$data")\""$'\n'

    while true; do
        : >"$body"
        : >"$headers"
        [[ "$DEBUG" -eq 1 ]] && echo "  → ${method} ${url}" >&2
        rdelay
        rc=0
        API_HTTP_CODE=$(curl -sS --connect-timeout 15 --max-time 120 -D "$headers" -o "$body" \
            -w '%{http_code}' -X "$method" -H 'Accept: application/json' -K - "$url" <<<"$config") || rc=$?
        [[ "$rc" -eq 0 ]] || API_HTTP_CODE=000
        API_RESPONSE=$(<"$body")
        retry_after=$(tr -d '\r' <"$headers" | sed -n 's/^[Rr]etry-[Aa]fter:[[:space:]]*//p' | tail -n 1)
        [[ "$DEBUG" -eq 1 ]] && echo "  ← HTTP ${API_HTTP_CODE}" >&2

        if [[ "$rc" -eq 0 && ! "$API_HTTP_CODE" =~ ^5[0-9][0-9]$ ]] && ! is_rate_limited; then
            return
        fi
        [[ "$attempt" -ge "$MAX_RETRIES" ]] && return

        retry_delay=$((RETRY_BASE_DELAY * (2 ** attempt)))
        if is_rate_limited; then
            retry_delay="$RATE_LIMIT_DELAY"
            [[ "$retry_after" =~ ^[0-9]+$ ]] && retry_delay="$retry_after"
        fi
        ((attempt++))
        echo "  Retrying ${method} ${url} in ${retry_delay}s ($(api_error), attempt $((attempt + 1))/$((MAX_RETRIES + 1))) ..." >&2
        sleep "$retry_delay"
    done
}

require_success() {
    is_success || die "${1} failed ($(api_error))"
}

detect_api() {
    local instance="$1" v4_error version
    api_request GET "${instance}/api/v4/site"
    if is_success && jq -e '.version' <<<"$API_RESPONSE" >/dev/null 2>&1; then
        API_VERSION=4
    else
        v4_error=$(api_error)
        api_request GET "${instance}/api/v3/site"
        require_success "API detection"
        version=$(jq -r '.version // empty' <<<"$API_RESPONSE" 2>/dev/null)
        [[ -n "$version" ]] || die "${instance} does not look like a Lemmy instance."
        # Lemmy 1.x still answers API v3, but always with an empty subscription list.
        [[ "$version" == 0.* ]] || \
            die "${instance} runs Lemmy ${version}, but its API v4 is unavailable (${v4_error})."
        API_VERSION=3
    fi
    API_BASE="${instance}/api/v${API_VERSION}"
}

# Lemmy ignores invalid tokens on public endpoints, so check the account explicitly.
# Leaves the followed communities of the account in API_RESPONSE.
fetch_account() {
    local path=site filter='.my_user'
    [[ "$API_VERSION" -eq 4 ]] && { path=account; filter='.'; }
    api_request GET "${API_BASE}/${path}"
    if [[ "$API_VERSION" -eq 4 && "$API_HTTP_CODE" =~ ^40[013]$ ]] && ! is_rate_limited; then
        die "The instance did not accept the token ($(api_error)). Is it expired or from another instance?"
    fi
    require_success "Fetching the account"
    API_RESPONSE=$(jq -c "$filter" <<<"$API_RESPONSE" 2>/dev/null)
    [[ -n "$API_RESPONSE" && "$API_RESPONSE" != null ]] || \
        die "The instance did not accept the token. Is it expired or from another instance?"
}

login() {
    local instance="$1" username="$2" password="$3" token="$4"
    API_TOKEN="$token"
    detect_api "$instance"

    if [[ -n "$API_TOKEN" ]]; then
        echo "  Using Bearer token (API v${API_VERSION})."
        return
    fi
    [[ -n "$username" && -n "$password" ]] || \
        die "Provide --token or both --user and --password."

    echo "  Logging in to ${instance} as '${username}' (API v${API_VERSION}) ..."
    local path
    [[ "$API_VERSION" -eq 4 ]] && path="account/auth/login" || path="user/login"
    api_request POST "${API_BASE}/${path}" \
        "$(LOGIN_PASSWORD="$password" jq -nc --arg user "$username" \
            '{username_or_email:$user,password:env.LOGIN_PASSWORD}')"
    [[ "$API_RESPONSE" == *'"missing_totp_token"'* ]] && \
        die "This account uses two-factor authentication. Use --token instead."
    require_success "Login"
    API_TOKEN=$(jq -r '.jwt // empty' <<<"$API_RESPONSE")
    [[ -n "$API_TOKEN" ]] || die "Login response did not contain a token."
    echo "  ✓ Login successful."
}

community_host() {
    jq -r 'try (.ap_id | capture("^https?://(?<host>[^/]+)").host) catch ""' <<<"$1"
}

community_handle() {
    local item="$1" name host
    name=$(jq -r '.name' <<<"$item")
    host=$(community_host "$item")
    [[ -n "$name" && -n "$host" ]] || return 1
    printf '!%s@%s' "$name" "$host"
}

resume_key() {
    printf '%s\t%s' "$1" "$2"
}

prepare_resume_state() {
    local target="$1" line tmp
    mkdir -p "$EXPORT_DIR"
    RESUME_FILE="${EXPORT_DIR}/.imported_communities"
    [[ -f "$RESUME_FILE" ]] || { touch "$RESUME_FILE"; return; }
    grep -qv $'\t' "$RESUME_FILE" || return

    tmp=$(mktemp "${EXPORT_DIR}/.imported_communities.XXXXXX")
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "$line" ]] || continue
        if [[ "$line" == *$'\t'* ]]; then
            printf '%s\n' "$line"
        else
            resume_key "$target" "$line"
            printf '\n'
        fi
    done <"$RESUME_FILE" >"$tmp"
    mv "$tmp" "$RESUME_FILE"
}

require_option_value() {
    [[ $# -ge 2 ]] || die "${1} requires a non-empty value."
    [[ -n "$2" && "$2" != --* ]] || die "${1} requires a non-empty value."
}

validate_runtime_options() {
    [[ "$REQUEST_DELAY" =~ ^[0-9]+([.][0-9]+)?$ ]] || \
        die "REQUEST_DELAY must be a non-negative number."
    [[ "$MAX_RETRIES" =~ ^[0-9]+$ ]] || \
        die "MAX_RETRIES must be a non-negative integer."
    [[ "$RETRY_BASE_DELAY" =~ ^[0-9]+$ ]] || \
        die "RETRY_BASE_DELAY must be a non-negative integer."
    [[ "$RATE_LIMIT_DELAY" =~ ^[0-9]+$ ]] || \
        die "RATE_LIMIT_DELAY must be a non-negative integer."
    # Force base 10, otherwise bash reads values such as 08 as octal.
    MAX_RETRIES=$((10#$MAX_RETRIES))
    RETRY_BASE_DELAY=$((10#$RETRY_BASE_DELAY))
}

# ---------------------------------------------------------------------------
# Export
# ---------------------------------------------------------------------------

do_export() {
    local source="$1" username="$2" password="$3" token="$4"
    mkdir -p "$EXPORT_DIR"
    echo "=== Lemmy subscription export ==="
    echo ""
    login "$source" "$username" "$password" "$token"
    echo ""
    echo "Fetching subscribed communities ..."

    # The account lists every subscription in one response, including NSFW and
    # pending ones that the paginated community list can leave out.
    fetch_account
    jq -e '.follows | type == "array"' <<<"$API_RESPONSE" >/dev/null 2>&1 || \
        die "The instance returned no subscription list."

    local exported_at output output_file output_tmp count
    exported_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    output=$(jq -c --arg format 'lemmy-migrator' --argjson version 1 \
        --arg exported_at "$exported_at" --arg source "$source" --argjson api "$API_VERSION" '
        {format:$format,format_version:$version,exported_at:$exported_at,
         source_instance:$source,source_api_version:$api,
         communities: [.follows[] | (.community // {}) | {
           name, title, ap_id:(.ap_id // .actor_id), nsfw, local
         }] | unique_by(.ap_id)}' <<<"$API_RESPONSE")
    jq -e '.communities | all(.name and .ap_id)' <<<"$output" >/dev/null || \
        die "The instance returned incomplete community data."
    output_file="${EXPORT_DIR}/communities.json"
    output_tmp=$(mktemp "${output_file}.XXXXXX")
    if ! printf '%s\n' "$output" >"$output_tmp" || ! mv "$output_tmp" "$output_file"; then
        rm -f "$output_tmp"
        die "Could not write export atomically: ${output_file}"
    fi
    count=$(jq '.communities | length' <<<"$output")
    echo "  ✓ ${count} subscriptions saved to ${output_file}"
}

# ---------------------------------------------------------------------------
# Import
# ---------------------------------------------------------------------------

resolve_community() {
    local ap_id="$1" handle="$2" query url
    query=$(jq -rn --arg v "$ap_id" '$v|@uri')
    url="${API_BASE}/resolve_object?q=${query}"
    api_request GET "$url"
    if ! is_success && ! is_rate_limited && [[ "$API_HTTP_CODE" != 000 ]]; then
        query=$(jq -rn --arg v "$handle" '$v|@uri')
        api_request GET "${API_BASE}/resolve_object?q=${query}"
    fi
    is_success || return 1
    if [[ "$API_VERSION" -eq 4 ]]; then
        RESOLVED_ID=$(jq -r 'select(.type_ == "community") | .community.id // empty' <<<"$API_RESPONSE")
    else
        RESOLVED_ID=$(jq -r '.community.community.id // empty' <<<"$API_RESPONSE")
    fi
    [[ -n "$RESOLVED_ID" ]]
}

# Ends the import when continuing would only turn every remaining entry into a failure.
# Uses the counter "unreachable" of do_import.
stop_if_blocked() {
    is_rate_limited && \
        die "${target} still enforces its rate limit. Re-run the same command later to resume."
    [[ "$API_HTTP_CODE" == 000 ]] || { unreachable=0; return; }
    ((unreachable++))
    [[ "$unreachable" -lt 3 ]] || \
        die "${target} does not respond. Re-run the same command later to resume."
}

do_import() {
    local target="$1" username="$2" password="$3" token="$4"
    local file="${EXPORT_DIR}/communities.json"
    [[ -f "$file" ]] || die "Export not found: ${file}. Run 'export' first."
    jq -e '.format == "lemmy-migrator" and .format_version == 1 and (.communities|type == "array")' \
        "$file" >/dev/null || die "Invalid or unsupported export file: ${file}"

    echo "=== Lemmy subscription import ==="
    echo ""
    login "$target" "$username" "$password" "$token"
    fetch_account
    RESUME_FILE="${EXPORT_DIR}/.imported_communities"
    local total
    total=$(jq '.communities | length' "$file")
    echo ""
    echo "${total} communities will be resolved on ${target}."
    [[ "$DRY_RUN" -eq 1 ]] && echo "Dry-run mode: no subscriptions will be changed."
    if [[ "$ASSUME_YES" -ne 1 && "$DRY_RUN" -ne 1 ]]; then
        [[ -t 0 ]] || die "Import needs confirmation. Re-run with --yes in non-interactive mode."
        read -r -p "Continue? [y/N] " answer
        [[ "$answer" =~ ^[Yy]$ ]] || { echo "Import cancelled."; return; }
    fi

    [[ "$DRY_RUN" -eq 1 ]] || prepare_resume_state "$target"
    local index=0 imported=0 skipped=0 failed=0 unreachable=0 item ap_id handle payload
    while IFS= read -r item; do
        ((index++))
        ap_id=$(jq -r '.ap_id' <<<"$item")
        handle=$(community_handle "$item") || { echo "[${index}/${total}] ✗ Invalid entry"; ((failed++)); continue; }
        if [[ -f "$RESUME_FILE" ]] && grep -qxF "$(resume_key "$target" "$ap_id")" "$RESUME_FILE"; then
            echo "[${index}/${total}] ↩ Skipped (already imported): ${handle}"
            ((skipped++)); continue
        fi
        printf '[%s/%s] Resolving %s ... ' "$index" "$total" "$handle"
        if ! resolve_community "$ap_id" "$handle"; then
            if is_success; then echo "✗ not a community"; else echo "✗ not found ($(api_error))"; fi
            ((failed++))
            stop_if_blocked
            continue
        fi
        unreachable=0
        if [[ "$DRY_RUN" -eq 1 ]]; then
            echo "✓ community ID ${RESOLVED_ID} (dry run)"
            ((imported++)); continue
        fi
        payload=$(jq -nc --argjson id "$RESOLVED_ID" '{community_id:$id,follow:true}')
        api_request POST "${API_BASE}/community/follow" "$payload"
        if is_success; then
            echo "✓ subscribed"
            resume_key "$target" "$ap_id" >>"$RESUME_FILE"
            printf '\n' >>"$RESUME_FILE"
            ((imported++))
        else
            echo "✗ $(api_error)"
            ((failed++))
            stop_if_blocked
        fi
    done < <(jq -c '.communities[]' "$file")

    echo ""
    echo "Import complete: ${imported} successful, ${skipped} skipped, ${failed} failed."
    [[ "$failed" -eq 0 ]]
}

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

main() {
    local command="${1:-}"
    [[ -n "$command" ]] || { usage; return 1; }
    case "$command" in export|import|full) shift ;; -h|--help) usage; return 0 ;; *) usage; return 1 ;; esac

    local source='' target='' username='' password='' token=''
    local source_user='' source_password="${SOURCE_PASSWORD:-}" source_token="${SOURCE_TOKEN:-}"
    local target_user='' target_password="${TARGET_PASSWORD:-}" target_token="${TARGET_TOKEN:-}"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --source) require_option_value "$@"; source="$2"; shift 2 ;;
            --target) require_option_value "$@"; target="$2"; shift 2 ;;
            --user) require_option_value "$@"; username="$2"; shift 2 ;;
            --password) require_option_value "$@"; password="$2"; shift 2 ;;
            --token) require_option_value "$@"; token="$2"; shift 2 ;;
            --source-user) require_option_value "$@"; source_user="$2"; shift 2 ;;
            --source-password) require_option_value "$@"; source_password="$2"; shift 2 ;;
            --source-token) require_option_value "$@"; source_token="$2"; shift 2 ;;
            --target-user) require_option_value "$@"; target_user="$2"; shift 2 ;;
            --target-password) require_option_value "$@"; target_password="$2"; shift 2 ;;
            --target-token) require_option_value "$@"; target_token="$2"; shift 2 ;;
            --export-dir)
                require_option_value "$@"
                EXPORT_DIR="$2"
                [[ "$EXPORT_DIR" != /* ]] && EXPORT_DIR="$(pwd)/$EXPORT_DIR"
                shift 2
                ;;
            --dry-run) DRY_RUN=1; shift ;; --yes) ASSUME_YES=1; shift ;;
            --debug) DEBUG=1; shift ;; -h|--help) usage; return 0 ;;
            *) die "Unknown option: $1" ;;
        esac
    done

    validate_runtime_options
    check_deps
    if [[ -n "$source" ]]; then source=$(normalise_url "$source") || exit 1; fi
    if [[ -n "$target" ]]; then target=$(normalise_url "$target") || exit 1; fi
    trap '[[ -z "$API_TMP" ]] || rm -rf "$API_TMP"' EXIT
    case "$command" in
        export)
            [[ -n "$source" ]] || die "--source is required."
            do_export "$source" "$username" "${password:-${source_password:-}}" "${token:-${source_token:-}}"
            ;;
        import)
            [[ -n "$target" ]] || die "--target is required."
            do_import "$target" "$username" "${password:-${target_password:-}}" "${token:-${target_token:-}}"
            ;;
        full)
            [[ -n "$source" && -n "$target" ]] || die "--source and --target are required."
            [[ -n "$source_token" || ( -n "$source_user" && -n "$source_password" ) ]] || \
                die "Provide --source-token or source username and password."
            [[ -n "$target_token" || ( -n "$target_user" && -n "$target_password" ) ]] || \
                die "Provide --target-token or target username and password."
            do_export "$source" "$source_user" "$source_password" "$source_token"
            API_TOKEN=''; API_VERSION=''; API_BASE=''
            do_import "$target" "$target_user" "$target_password" "$target_token"
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
