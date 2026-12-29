# Implementation Plan: delete-session

## Overview

Rewrite `delete-session.sh` as a pure bash script (sqlite3 + jq) with typed-id confirmation, a verified backup outside the workspace, a single-transaction delete, transcript removal, and a `--restore` mode. Tests are offline and use temporary databases. Implementation language: bash.

## Tasks

- [x] 1. Script skeleton, argument parsing, and validation
  - [x] 1.1 Replace the prototype with a bash skeleton
    - Add `set -euo pipefail`, `IFS=$'\n\t'`, `ROOT`, defaults for `--db`, `--sessions-dir`, `--backup-dir`, usage text, and the exit-code constants (0, 1, 2, 3)
    - Implement `parse_args` for `<id>`, `--dry-run`, `--yes`, `--db`, `--backup-dir`, `--sessions-dir`, `--restore`, `-h/--help`
    - Reject unknown options and extra ids; print usage to stderr
    - _Requirements: 1.1, 1.3, 1.4, 9.1, 9.2, 9.6_
  - [x] 1.2 Add input validation and the sqlite wrapper
    - `validate_id` with `^[1-9][0-9]*$` before any SQL; check database file exists; check session exists
    - `q` wrapper using `sqlite3 -bail` with a bounded busy timeout (overridable by an environment variable for tests)
    - Add `mktemp` temp files with an `EXIT` trap
    - _Requirements: 1.2, 1.5, 1.6, 7.1, 9.3, 9.5_

- [x] 2. Backup directory safety
  - [x] 2.1 Implement `check_backup_dir`
    - Default to `${XDG_DATA_HOME:-$HOME/.local/share}/mini-harness-backups`; never `output/`
    - Resolve with `realpath -m`; reject paths inside `ROOT` or the workspace (workspace read from `.env` without `eval`)
    - Create with `mkdir -p -m 700` and use `umask 077`
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 5.7_
  - [x] 2.2 Update `.gitignore`
    - Add `session-*-backup-*.json`
    - _Requirements: 5.8_

- [x] 3. Summary, dry run, and confirmation
  - [x] 3.1 Implement `summary` and `--dry-run`
    - Print id, title, start time, model, per-table counts (use `sqlite3 -json` and `jq`), backup path, and session directory path
    - `--dry-run` exits 0 before any prompt, backup, or write
    - _Requirements: 2.1, 2.2, 2.3, 9.4_
  - [x] 3.2 Implement `confirm` and the recent-activity warning
    - Prompt to type the session id; accept only an exact match
    - Cancel (exit 3) on anything else; exit 3 when stdin is not a tty and `--yes` is absent; `--yes` skips the prompt
    - Warn when the newest message is within the recent window
    - No backup or database change before approval
    - _Requirements: 3.1, 3.2, 3.3, 3.4, 3.5, 3.6, 7.3_

- [x] 4. Backup export and verification
  - [x] 4.1 Implement `export_backup`
    - One `sqlite3 -json` read per table, including `tool_calls` matched by `session_id` or by `message_id`
    - Add `backup_files`: every file under `sessions/<id>/` as `{path, b64}` (base64) in a `files` array
    - Build the JSON with `jq` (`--slurpfile`/`--rawfile`) including `format`, `backed_up_at`, `source_db`, `session_id`, `tables`, and `files`
    - Write to a temp file in the backup dir, `chmod 600`, rename to `session-<id>-<timestamp>.json`, add `-<pid>` on collision
    - _Requirements: 4.1, 4.2, 4.3, 4.4, 4.7, 5.5, 9.4_
  - [x] 4.2 Implement `verify_backup`
    - `jq -e` structure check and per-table length equals database count
    - On write or verification failure remove the file, print an error, exit 2 without touching the database
    - _Requirements: 4.5, 4.6_

- [x] 5. Transactional delete and cleanup
  - [x] 5.1 Implement `delete_session`
    - Single `sqlite3` run with `.bail on`, `BEGIN IMMEDIATE`, recount against the backup counts, the five deletes in dependency order, `COMMIT`
    - Abort and remove the backup if counts changed; rollback and exit 2 on any SQL error or lock timeout; keep the backup in the failure case after verification
    - _Requirements: 6.1, 6.2, 7.1, 7.2_
  - [x] 5.2 Remove the session directory and report
    - Remove `sessions/<id>/` and all its files after commit; warn and exit 2 if removal fails
    - Print deleted row counts, run `PRAGMA foreign_key_check` (warn and exit 2 on violations), print the backup path and restore hint
    - Confirm other sessions' rows are unchanged
    - _Requirements: 6.3, 6.4, 6.5, 6.6, 6.7, 8.2_

- [x] 6. Restore mode
  - [x] 6.1 Implement `restore_backup`
    - Validate the file with `jq`; refuse if the session id already exists
    - Re-insert all table rows with original ids in one transaction using `json_each`; rewrite every `files` entry, rejecting absolute or `..` paths
    - _Requirements: 8.1, 8.3_

- [x] 7. Cleanup of earlier deletes and the legacy backup
  - [x] 7.1 Implement `move_legacy_backup`
    - Copy `output/mini-harness.backup-20261229-001111.db` to the Backup_Directory with `cp -p`, mode 0600, verify size, then remove the original; skip when absent; keep the original and error on a name collision
    - _Requirements: 10.1 (superseded; removed in task 8)_
  - [x] 7.2 Implement `--clean-orphans`
    - List directories under `sessions/` with no matching `sessions.id`, with file count and size; `--dry-run` only lists
    - After confirmation, write and verify one backup per orphan (all files), then remove it; on failure keep it and continue; never touch directories whose id exists
    - Note: the legacy-backup move was dropped (the file was lost in testing and held only test chats); task 8 removes `move_legacy_backup` and its wiring
    - _Requirements: 10.1, 10.2, 10.3, 10.4, 10.5, 10.6_

- [x] 8. Checkpoint: script runs end to end
  - Run `bash -n delete-session.sh` and a manual dry run against a temporary database; ask the user if questions arise.
  - _Requirements: 9.1, 9.2_

- [x] 9. Tests
  - [x] 9.1 Add the `delete-session` section to `scripts/unit_tests.sh`
    - Build temporary databases from `schema.sql`; cover argument validation, summary and dry run, confirmation cases, backup contents and permissions, backup-dir rejection, `grep` that `mini-harness` and `lib/` never reference the backup dir, no `python`, header lines
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 2.1, 2.3, 3.2, 3.3, 3.4, 3.5, 4.3, 4.4, 5.1, 5.3, 5.4, 5.5, 5.6, 5.7, 5.8, 9.1, 9.2, 9.8_
  - [x] 9.2 Add the delete and restore scenarios to `scripts/e2e_tests.sh`
    - Cleanup scenarios: orphans listed, dry run, backup then remove, live session dir kept, one failed backup continues
    - _Requirements: 10.1, 10.2, 10.3, 10.4, 10.5, 10.6_
    - Two seeded sessions across all five tables, with extra files in the session directory; assert full removal of the target, the other session unchanged, transcript directory gone, rollback on a forced SQL failure, lock timeout exit 2, tty confirmation via `script -qec`, delete then restore round trip, restore refusal on an existing id
    - _Requirements: 2.2, 3.1, 4.1, 4.5, 4.6, 4.7, 6.1, 6.2, 6.3, 6.4, 6.5, 6.6, 7.1, 7.2, 7.3, 8.1, 8.3, 9.8_

- [x] 10. Release housekeeping
  - [x] 10.1 Bump `VERSION` in `mini-harness`, add a dated `CHANGELOG.md` entry, and update README usage for `delete-session.sh`
    - Run `bash -n`, `scripts/unit_tests.sh`, and `scripts/e2e_tests.sh`
    - _Requirements: 9.7_

- [x] 11. Run the one-time cleanup on the real data
  - Run `./delete-session.sh --clean-orphans --dry-run`, review the list with the user, then run it for real
  - Confirm `output/` holds no database backup, the backup directory holds the orphan backups, and `sessions/` only has directories for existing sessions
  - _Requirements: 10.1, 10.3, 10.5_

- [x] 12. Final checkpoint: all tests pass

- [x] 13. Never reuse IDs
  - [x] 13.1 Add AUTOINCREMENT to `schema.sql` and a one-time migration in `db_init`
    - Declare `id INTEGER PRIMARY KEY AUTOINCREMENT` on all five tables; migrate existing databases by table rebuild in one transaction with ids preserved and sequences set to at least the current maximum id
    - Copy the database file to the Backup_Directory (mode 0600) before migrating; run once; roll back on failure
    - Add unit and e2e tests (delete highest id then create a new session gets a higher id; migration keeps rows and ids; second run is a no-op); bump `VERSION` and `CHANGELOG.md`
    - _Requirements: 11.1, 11.2, 11.3, 11.4, 11.5_
  - Ensure all tests pass; ask the user if questions arise.

## Notes

- The prototype's `output/` backup location was temporary; the new default is outside the repo.
- Property-based tests are not used; see the design's Testing Strategy.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2", "2.2"] },
    { "id": 2, "tasks": ["2.1"] },
    { "id": 3, "tasks": ["3.1"] },
    { "id": 4, "tasks": ["3.2", "4.1"] },
    { "id": 5, "tasks": ["4.2"] },
    { "id": 6, "tasks": ["5.1"] },
    { "id": 7, "tasks": ["5.2", "6.1", "7.1"] },
    { "id": 8, "tasks": ["7.2"] },
    { "id": 9, "tasks": ["8"] },
    { "id": 10, "tasks": ["9.1", "9.2"] },
    { "id": 11, "tasks": ["10.1"] },
    { "id": 12, "tasks": ["11"] },
    { "id": 13, "tasks": ["12"] },
    { "id": 14, "tasks": ["13.1"] }
  ]
}
```
