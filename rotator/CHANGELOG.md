# Changelog

All notable changes to the `rotator` extension (Qwen Free Model Rotator) will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this extension uses `0.x.y` versioning during early beta.

## [0.1.3] - 2027-01-02

### Added
- **`POST /v1/embeddings` route (`rotator-handle`):** Added embeddings endpoint routing with quota exhaustion detection and priority rotation across `embedding` models (plus `/embeddings` support in `tests/mock_qwen.py`).
- **Companion scripts (`rotator/extras/`):** Added `chat.sh` (one-off `sgpt`-style CLI for `text`/`code`/`roleplay` with `--system` and stdin piping), `embed.sh` (`embedding`), `ocr.sh` (`ocr`), `vision.sh` (`multimodal`), `translate.sh` (`translation`), and `transcribe.sh` (`audio`), each with `-h`/`--help` usage examples, unified TSV logging to `rotator/extras/logs/*.tsv` (`-l`/`--log-file`, gitignored; also updated `gen-image.sh`), and offline end-to-end tests in `tests/rotator_tests.sh`.

## [0.1.2] - 2027-01-01

### Added
- **Image generation companion script (`extras/gen-image.sh`):** Standalone CLI helper for generating and editing images through `rotator-serve` (`model_type: image`), supporting `--photo-description`, `--output-file`, `--size`, `--negative-prompt`, `--seed`, `--count`, `--input-image`, `--extend`/`--no-extend`, `--watermark`/`--no-watermark`, TSV logging, and `--help` usage examples.

## [0.1.1] - 2027-01-01

### Added
- **Expanded model types:** Added `audio`, `decision`, `embedding`, `ocr`, `roleplay`, `text-to-speech`, and `translation` to the supported `model_type` values (`ROT_TYPES` in `lib/rotator.sh`, `schema.sql`, `rotator-models`, `rotator-handle`, and docs), with automatic in-place SQLite `CHECK` constraint migration in `rot_db_init` for existing databases.

## [0.1.0] - 2026-12-28

Initial early-beta release of the standalone Qwen Free Model Rotator extension for `mini-harness`.

### Added
- **Local OpenAI-compatible proxy (`rotator-serve`, `rotator-handle`):** `socat`-backed `127.0.0.1` listener serving `GET /v1/models` and `POST /v1/chat/completions`, routing by `model_type` (`text`, `code`, `image`, `video`, `multimodal`) and rotating across free-tier models on 4xx quota exhaustion.
- **SQLite model catalog & CLI (`rotator-models`, `schema.sql`, `lib/rotator.sh`):** Priority-ordered model management (`import`, `add`, `list`, `reset`), atomic imports, permanent `exhausted` flags, optional UTC `expires_on` dates with automatic schema migration, WAL mode, and key isolation (`rotator.env`, redacted in logs, passed to `curl` via header file).
- **Offline test suite (`tests/rotator_tests.sh`, `tests/mock_qwen.py`):** Unit, live `socat`, `mini-harness` integration, and seeded property-based tests (`ROT_SEED`).

### Fixed
- **Working-directory-safe config template (`rotator.env.example`):** Commented out optional default settings (`ROTATOR_DB`, `ROTATOR_LOG`, etc.) so copying `rotator.env.example` to `rotator.env` uses `$ROT_HOME`-anchored defaults instead of creating a new relative DB when launched outside the repo root.
- **Eliminated 1-second `curl` stall on >1 KB requests (`rotator-handle`):** Added `Expect: 100-continue` handling right after the 1 MiB `Content-Length` check so large chat payloads transmit immediately while oversized bodies still fail fast with `413 Payload Too Large`.
- **Single-quote config guard (`lib/rotator.sh`):** Guarded outer-quote stripping in `rot_load_config` with `(( ${#v} >= 2 ))` so a single-character quote value cannot cause a negative substring error under `set -e`.
- **Post-merge test stability (`tests/rotator_tests.sh`):** Gated the repo-wide git-cleanliness smoke check behind `ROT_CHECK_GIT_CLEAN=1` so unrelated edits in `mini-harness` do not break rotator tests, and added regression tests for `Expect: 100-continue` and single-character quote config values.
