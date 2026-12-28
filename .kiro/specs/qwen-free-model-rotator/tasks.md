# Implementation Plan: Qwen Free Model Rotator

## Overview

Build the rotator as new bash files under `rotator/` including its tests (`rotator/tests/mock_qwen.py` and `rotator/tests/rotator_tests.sh`). The rotator touches nothing outside `rotator/` (apart from this spec), and no existing mini-harness file is edited. The user must supply their own valid Qwen API key as `QWEN_API_KEY` in `rotator/rotator.env`. Work goes bottom-up: scaffold and shared library, then the model-list CLI, then the offline mock, then the HTTP handler and listener, then integration and smoke tests. Every script stays at about 200 lines or fewer and follows the ground rules in `AGENTS.md` section 2 (`set -euo pipefail`, `IFS=$'\n\t'`, jq-built JSON, `mktemp` plus `trap`, no `eval`).

Property tests are randomized loops of at least 100 iterations with a printed seed (`ROT_SEED` overrides it), each compared with an independent jq or arithmetic reference. Each carries the comment `# Feature: qwen-free-model-rotator, Property N: <title>`.

## Tasks

- [x] 1. Scaffold the rotator directory and static files
  - Create `rotator/`, `rotator/lib/`, `rotator/.gitignore` (ignoring `rotator.db*`, `rotator.env`, `rotator.log`), `rotator/schema.sql` per the design, `rotator/models.example.txt`, and `rotator/rotator.env.example` (settings table plus the example `QWENFREE` mini-harness profile)
  - Create an empty `rotator/tests/rotator_tests.sh` with the `ok`/`contains` helpers and pass/fail counters copied in the style of `scripts/unit_tests.sh`
  - _Requirements: 1.1, 1.2, 1.4, 5.1, 6.2, 6.4_

- [x] 2. Implement the shared library `rotator/lib/rotator.sh`
  - [x] 2.1 Write config, logging, DB init, and validators
    - `rot_load_config` (parse `rotator.env` without `eval`, apply defaults, die naming `QWEN_API_KEY` when empty), `rot_log` (stderr and `ROTATOR_LOG`, never the key), `rot_db_init` (apply schema when the file is missing), `rot_valid_type`, `rot_valid_id`
    - _Requirements: 1.1, 1.3, 1.5, 3.6, 5.1, 5.2, 5.4, 5.5_
  - [x] 2.2 Write selection, marking, quota check, rewrite, and error helpers
    - `rot_select`, `rot_mark`, `rot_count`, `rot_is_quota` (4xx status and phrase `The free quota has been exhausted`), `rot_rewrite` (single jq program), `rot_error_json`; SQLite connections use a 5 s busy timeout
    - _Requirements: 3.1, 3.2, 3.3, 3.4, 4.1, 4.3, 4.5, 4.8_
  - [x] 2.3 Write property test for selection
    - **Property 6: Selection matches the reference filter**
    - **Validates: Requirements 3.1, 3.2**
  - [x] 2.4 Write property test for request rewriting
    - **Property 7: Request rewriting changes only the intended fields**
    - **Validates: Requirements 3.3, 3.4, 4.3, 4.5**
  - [x] 2.5 Write property test for quota detection
    - **Property 8: Quota detection is exact**
    - **Validates: Requirements 4.1**

- [x] 3. Implement the `rotator/rotator-models` CLI
  - [x] 3.1 Write `import`, `add`, `list`, and `reset`
    - `import FILE` validates every line first (split with `IFS=' ' read -r` in a local scope), then writes in one transaction; `add` upserts by model id; `list` prints priority, id, type, and exhausted time; `reset [ID]` clears one or all flags and fails on an unknown id
    - _Requirements: 1.5, 1.6, 2.1, 2.2, 2.3, 2.4, 2.5, 2.6_
  - [x] 3.2 Write property test for invalid types
    - **Property 1: Invalid model types are rejected** (CLI half; the HTTP 400 half is covered in task 6.2)
    - **Validates: Requirements 1.5, 3.6**
  - [x] 3.3 Write property test for duplicate adds
    - **Property 2: Adding a model twice keeps one row with the latest values**
    - **Validates: Requirements 1.6**
  - [x] 3.4 Write property test for the import and list round trip
    - **Property 3: Import then list round trip** (CLI half; the `GET /v1/models` ordering half is covered in task 8.1)
    - **Validates: Requirements 2.1, 2.2, 6.5**
  - [x] 3.5 Write property test for reset
    - **Property 4: Reset clears exactly the requested flags**
    - **Validates: Requirements 2.3, 2.4**
  - [x] 3.6 Write property test for atomic import
    - **Property 5: A malformed import changes nothing**
    - **Validates: Requirements 2.5**

- [x] 4. Checkpoint: library and CLI
  - Run `bash rotator/tests/rotator_tests.sh` and `bash -n` on the new files; ensure all tests pass, ask the user if questions arise.

- [x] 5. Write the offline upstream mock `rotator/tests/mock_qwen.py`
  - `http.server` answering `POST /compatible-mode/v1/chat/completions` with an OpenAI-shaped 200 whose `model` echoes the request; return HTTP 403 with the quota phrase for model ids listed in a control file or `MOCK_EXHAUSTED` env var; support an "always exhausted" mode, an arbitrary status/body mode for pass-through tests, and a per-request JSON log (including the `Authorization` header) for assertions
  - _Requirements: 4.4, 5.2, 5.3, 8.4_

- [x] 6. Implement `rotator/rotator-handle`
  - [x] 6.1 Write HTTP parsing, routing, and the models endpoint
    - Read request line, headers (strip `\r`, parse `Content-Length`), and body with `head -c` (1 MiB cap); `send()` writes status line, `Content-Type`, `Content-Length`, `Connection: close`; `GET /v1/models` lists ids in priority order; unknown routes return 404
    - _Requirements: 6.3, 6.5_
  - [x] 6.2 Write validation and the rotation loop
    - Return 400 for invalid JSON, `stream:true`, or an invalid `model_type` (default `text`); run the bounded rotation loop from the design with the key passed through a `mktemp` header file; mark and set `cont=1` on quota errors; 502 when curl fails; 429 `all_exhausted` when no model remains or the bound is hit; pass every other upstream status and body through unchanged; log model selection and exhaustion events
    - _Requirements: 3.1, 3.2, 3.3, 3.6, 3.7, 4.1, 4.2, 4.3, 4.4, 4.6, 4.7, 4.8, 5.3, 5.4, 5.6, 6.6, 7.1, 7.2, 7.4_
  - [x] 6.3 Write property test for pass-through of other errors
    - **Property 9: Other upstream errors pass through and set no flags**
    - **Validates: Requirements 4.7**
  - [x] 6.4 Write property test for bounded rotation
    - **Property 10: Rotation is bounded by the number of models**
    - **Validates: Requirements 4.2, 4.6, 4.8**
  - [x] 6.5 Write property test for successful pass-through
    - **Property 11: Successful responses pass through unchanged**
    - **Validates: Requirements 5.6, 7.3**

- [x] 7. Implement `rotator/rotator-serve`
  - Load config, initialize the DB, and `exec socat TCP-LISTEN:$ROTATOR_PORT,bind=127.0.0.1,reuseaddr,fork EXEC:rotator-handle`; exit 1 with a message naming `QWEN_API_KEY` when it is missing; make all three scripts executable
  - _Requirements: 3.5, 5.4, 5.5, 6.1_

- [x] 8. Write the integration and smoke tests in `rotator/tests/rotator_tests.sh`
  - [x] 8.1 Add example and integration tests against `mock_qwen.py`
    - Schema columns and DB location (1.1, 1.2, 1.3); default upstream URL and override (5.1, 5.2); bearer header seen by the mock (5.3); key sentinel absent from DB, log, and output (5.4); missing-key refusal (5.5); persistence across a listener restart (3.5); end-to-end rotation with `continue` appended, custom continue text, and the quota error hidden (4.2, 4.4, 4.5); all-exhausted per type (3.7, 4.6); `stream:true` 400 (6.6); unreachable upstream 502 (7.4); log lines (7.1, 7.2); `GET /v1/models` order (6.5); one real mini-harness turn through a `QWENFREE` profile (6.1, 6.3)
    - _Requirements: 1.1, 1.2, 1.3, 3.5, 3.7, 4.2, 4.4, 4.5, 4.6, 5.1, 5.2, 5.3, 5.4, 5.5, 6.1, 6.3, 6.5, 6.6, 7.1, 7.2, 7.4, 8.4_
  - [x] 8.2 Add smoke checks
    - `bash -n` on every new script; `set -euo pipefail` present; each new script at most about 220 lines; `git check-ignore` confirms `rotator/rotator.db` and `rotator/rotator.env` are ignored; `git status --porcelain` shows no modified existing file
    - _Requirements: 1.4, 6.2, 6.4, 8.2, 8.3_

- [x] 9. Final checkpoint
  - Run `bash rotator/tests/rotator_tests.sh`, `bash scripts/unit_tests.sh`, and `bash scripts/e2e_tests.sh`; ensure all tests pass and the existing suites are unaffected, ask the user if questions arise.

- [x] 10. Add model expiration dates (Requirement 9)
  - [x] 10.1 Add the column, migration, selection filter, and CLI support
    - Add `expires_on TEXT` to `rotator/schema.sql`; make `rot_db_init` migrate an existing DB with `ALTER TABLE ... ADD COLUMN` when `PRAGMA table_info` lacks it; add the shared eligibility clause in `rotator/lib/rotator.sh` and use it in `rot_select` and `rot_count`; extend `rotator-models import` with the optional third `YYYY-MM-DD` field (regex plus `date -d` validation, whole-import rejection with line number, set/update/clear semantics); show `expires <date>` and `EXPIRED` in `list`; update `rotator/models.example.txt`
    - _Requirements: 9.1, 9.2, 9.3, 9.4, 9.5, 9.6, 9.7, 9.9, 9.11_
  - [x] 10.2 Hide expired models from `/v1/models` and word the all-exhausted error
    - In `rotator/rotator-handle`, omit expired rows from `GET /v1/models`; when every unexhausted row of the type is expired, return the 429 with a message saying the remaining models have expired
    - _Requirements: 9.8, 9.10_
  - [x]* 10.3 Write property test for expiry-aware selection and listing
    - **Property 12: Expired models are never selected**
    - **Validates: Requirements 9.2, 9.3, 9.4, 9.8**
  - [x]* 10.4 Write property test for the expiry import round trip
    - **Property 13: Import round trip preserves expiry dates**
    - **Validates: Requirements 9.1, 9.5, 9.6, 9.7**
  - [x] 10.5 Add example tests and rerun the suites
    - Example tests for the migration of a pre-existing DB (rows and flags kept, 9.9), the expired-message wording (9.10), and a flag untouched by expiry (9.11); rerun `rotator/tests/rotator_tests.sh`, `scripts/unit_tests.sh`, and `scripts/e2e_tests.sh`
    - _Requirements: 9.9, 9.10, 9.11_

## Notes

- Tasks marked `*` are optional and can be skipped for a faster MVP. The example and smoke tests in task 8 are required because Requirement 8.5 asks for offline coverage of selection, exhaustion marking, rotation, and the all-exhausted error.
- All tests share `rotator/tests/rotator_tests.sh`. Add each test as its own function so tasks that run in the same wave do not touch the same lines.
- The final exhaustion error uses HTTP 429, which mini-harness retries up to three times at no upstream cost.
- The listener adds `socat` as a dependency beyond curl, jq, and sqlite3.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1"] },
    { "id": 1, "tasks": ["2.1", "5"] },
    { "id": 2, "tasks": ["2.2"] },
    { "id": 3, "tasks": ["2.3", "2.4", "2.5", "3.1", "6.1"] },
    { "id": 4, "tasks": ["3.2", "3.3", "3.4", "3.5", "3.6", "6.2"] },
    { "id": 5, "tasks": ["4", "6.3", "6.4", "6.5", "7"] },
    { "id": 6, "tasks": ["8.1", "8.2"] },
    { "id": 7, "tasks": ["9"] },
    { "id": 8, "tasks": ["10.1"] },
    { "id": 9, "tasks": ["10.2", "10.3", "10.4"] },
    { "id": 10, "tasks": ["10.5"] }
  ]
}
```
