# Changelog

All notable changes to Lemmy Migrator are documented in this file.

## [0.3] - 2026-12-26

### Fixed

- Export NSFW and pending subscriptions from Lemmy 1.x. They were silently missing if the account hides NSFW content or the subscription was still pending.
- Export large subscription lists from Lemmy 1.x instead of failing with "Argument list too long".
- Export subscriptions to communities on other platforms such as Mbin, whose URLs do not contain `/c/`. A single one of them aborted the export from Lemmy 0.19.
- Recognise the rate limit of Lemmy 0.19, which responds with HTTP 400. Affected communities were reported as "not found".
- Wait 60 seconds at a rate limit without `Retry-After` header, configurable with `RATE_LIMIT_DELAY`, and stop the import if the limit persists.
- Continue the import if a single request gets no response, and stop it if the target no longer responds at all.
- Reject expired or invalid tokens before the export or import starts.
- Refuse to fall back to API v3 on Lemmy 1.x, where it always returns an empty subscription list.
- Reject invalid instance URLs, including the target URL of `full`, before sending any request.
- Keep passwords and tokens out of the arguments of `curl` and `jq`, and remove temporary files after an interruption.
- Restore the symbols in the script output and the executable permissions, both broken in 0.2.

### Changed

- Read subscriptions from the account data in a single request. This replaces the settings backup, which has a strict rate limit, and the paginated community list.
- Show the reason when a community cannot be resolved.

## [0.2] - 2026-11-21

### Fixed

- Detect repeated pages in the API v3 community-list fallback export and abort instead of looping forever when an instance keeps returning the same page.
- Document the `full` subcommand credential options (`--source-user`, `--source-password`, `--source-token`, `--target-user`, `--target-password`, `--target-token`) in the usage help.

## [0.1] - 2026-08-19

### Added

- Export and import of community subscriptions between Lemmy instances.
- Support for Lemmy API v3 and v4, password login, and Bearer tokens.
- Dry-run, confirmation, debug, custom export directory, and resumable imports.
- Automatic retries for HTTP 429, HTTP 5xx, and transient curl failures, with configurable exponential backoff.
- A dependency-free regression test suite.

### Fixed

- Scope import resume state to the target instance so migrations to multiple targets do not interfere with one another ([#1](https://github.com/hr4fn46ud/lemmy-migrator/issues/1)).
- Reject malformed paginated responses and repeated API v4 cursors instead of silently producing incomplete exports ([#2](https://github.com/hr4fn46ud/lemmy-migrator/issues/2)).
- Retry rate-limited and transient API requests while respecting numeric `Retry-After` headers ([#3](https://github.com/hr4fn46ud/lemmy-migrator/issues/3)).
- Reject missing, empty, and invalid CLI or retry-configuration values with actionable errors ([#4](https://github.com/hr4fn46ud/lemmy-migrator/issues/4)).

[0.3]: https://github.com/hr4fn46ud/lemmy-migrator/releases/tag/v0.3
[0.2]: https://github.com/hr4fn46ud/lemmy-migrator/releases/tag/v0.2
[0.1]: https://github.com/hr4fn46ud/lemmy-migrator/releases/tag/v0.1
