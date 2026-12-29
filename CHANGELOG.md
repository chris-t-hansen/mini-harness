# Changelog

All notable changes to `mini-harness` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project uses `0.x.y` versioning during early beta.

## [0.1.04] - 2026-12-29

### Changed
- **Ids are never reused:** `schema.sql` now declares `id INTEGER PRIMARY KEY AUTOINCREMENT` on `sessions`, `messages`, `tool_calls`, `api_calls` and `session_events`, so deleting the highest-numbered session no longer lets the next one take its id (a `delete-session.sh` backup can always be restored).

### Added
- **One-time migration (`lib/migrate.sh`, called from `db_init`):** an existing database whose tables lack `AUTOINCREMENT` is first copied (`VACUUM INTO`, WAL-safe) to `${XDG_DATA_HOME:-~/.local/share}/mini-harness-backups/mini-harness-pre-autoincrement-<timestamp>.db` (dir 0700, file 0600; `MH_BACKUP_DIR` overrides; refused inside the repo/workspace), then rebuilt in a single transaction with ids preserved and sequences set to at least the highest id. Any failure rolls back, leaves the database unchanged and stops the start with an error. Later starts are no-ops.

## [0.1.03] - 2026-12-29

### Added
- **`delete-session.sh`:** Safe, standalone session deletion. Requires typing the session id to confirm (skip with `--yes`), writes a verified JSON backup outside the workspace at `${XDG_DATA_HOME:-~/.local/share}/mini-harness-backups` before touching anything, then removes the session's rows and its `sessions/<id>/` directory files in a single SQLite transaction. `--restore <backup.json>` re-creates a deleted session, `--clean-orphans` backs up and removes session directories that have no database row, and `--dry-run` shows the plan without changing anything. `.gitignore` gains `session-*-backup-*.json` so stray backups are never committed.

## [0.1.02] - 2026-12-28

### Changed
- **Stricter tool-fence prompt guidance:** Clarified in `system_prompt` (`lib/prompt.sh`) that the opening ```` ```tool ```` fence must start on its own line (never glued to the end of a prose sentence) so models emit valid fenced tool blocks without relaxing the parser.

## [0.1.01] - 2026-12-28

### Changed
- **Single-source-of-truth versioning:** Deduplicated hardcoded version strings in `lib/ui.sh` and `scripts/unit_tests.sh` so `VERSION` in `mini-harness` is the sole source of truth, and documented the release/changelog checklist in `AGENTS.md` (Ground Rule #13).

### Fixed
- **Streaming `finish_reason` capture:** Preserve `.choices[0].finish_reason` from SSE chunks in `sse_chat` (`lib/stream.sh`) instead of hardcoding `"stop"`, so `api_calls.response_json` accurately records `"length"` truncations.
- **Clearer `max_tokens` truncation warnings:** Detect `finish_reason == "length"` or `completion_tokens >= max_tokens` in `run_turn` (`mini-harness`) and report when a response is truncated (during reasoning or mid-reply) with a `/sampling max_tokens off` hint, instead of attributing empty reasoning-only replies to stripped native tool calls.

## [0.1.0] - 2026-12-28

Early beta release of the pure-Bash AI coding-agent harness (`bash` + `curl` + `jq` + `sqlite3`).

### Added
- **Core harness & persistence:** Unified REPL and one-shot `run_turn` loop backed by SQLite (`sessions`, `messages`, `tool_calls`, `api_calls`, `session_events`), per-session plain-text transcripts, `--resume`, `--replay`, and `--usage` token reporting.
- **Providers & tuning:** Config-driven OpenAI-compatible provider profiles (`local`, `ollama`, `openrouter`, `vercel`), mid-session `/profile` switching with automatic context trimming, `/models` discovery with `favorites.txt`, per-profile sampling knobs (`/sampling`, `--sampling`), and thinking-level controls (`/thinking`, `--thinking`).
- **Transport:** 429/5xx exponential backoff retries honoring `Retry-After`, SSE streaming (`STREAM_<P>=1`), tty spinner, and reasoning trace normalization (`extract_thinking`).
- **Text tool protocol:** `bash_exec`, `read_file`, `write_file`, `edit_file`, and `use_skill` with workspace path jail, command denylist, interactive approval gate (`--yolo` bypass), `--diff` receipts, and `@file` / `@file:start-end` prompt tagging.
- **Terminal UI:** Optional `whiptail` modal dialogs (`UI_MODE=auto|plain|whiptail`), green ASCII startup banner with version display, framed per-prompt status bar, `/prompt`, `/key`, and `/transcript`.
- **CLI:** `--version` / `-V` flag and centered version display (`v0.1.0`) under the startup logo.

### Fixed
- Surface concrete one-line `jq` parse errors and tail snippets for malformed ```` ```tool ```` JSON calls, and audit them in `tool_calls`.
- Stop `parse_tool_call` at the first closing fence so multi-block replies execute only the first tool call.
- Support optional jailed `args.cwd` in `bash_exec` (defaulting to `$WORKSPACE`), mark stdout/stderr truncation, and omit empty `-- stderr --` footers.
- Preserve trailing newlines in `edit_file` `find`/`replace` arguments via `jq -j` + sentinel.
- Fix `MAX_TOOL_ROUNDS` off-by-one check in `run_turn`.
