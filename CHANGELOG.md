# Changelog

All notable changes to `mini-harness` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project uses `0.x.y` versioning during early beta.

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
