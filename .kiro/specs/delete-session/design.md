# Design Document

## Overview

`delete-session.sh` is rewritten as a pure bash script (sqlite3 + jq) that deletes one session and all its data after an explicit confirmation, with a verified backup written first to a directory the main harness cannot reach. The Python block in the prototype is dropped.

Key decisions:

- **Pure bash, sqlite3 + jq.** Matches AGENTS.md ground rules (section 2) and the "no SDKs" non-goal. All reads use `sqlite3 -json`; all JSON is built with `jq`.
- **Typed-id confirmation.** The user must type the session id. A `y` is not accepted, which prevents muscle-memory deletes. `--yes` is the explicit non-interactive escape hatch. Non-tty stdin without `--yes` refuses, matching the harness approval gate's secure default.
- **Backup outside the workspace.** Default `${XDG_DATA_HOME:-$HOME/.local/share}/mini-harness-backups`, mode 0700, files 0600. The script refuses any backup directory inside the repository directory or the `WORKSPACE`, because the jail in `lib/files.sh` lets the model read anything under `WORKSPACE`. No `lib/*.sh` file or `mini-harness` code path references the backup directory, and the script is not sourced by the harness.
- **Permanent home and git safety.** `output/` was a temporary choice because it is gitignored, but it sits inside the workspace. The permanent default is outside the repository, so git never sees it. As defense in depth, `.gitignore` also gets `session-*-backup-*.json`, so a backup copied into the repo (for example to restore it) cannot be committed. The script still refuses to write backups into the repo or workspace (Req 5.3, 5.7, 5.8).
- **Backup is a JSON file, not a DB copy.** One JSON document per session holds each table's rows plus the transcript text. It restores selectively without touching other sessions, and a whole-DB copy would also expose other sessions.
- **Backup and delete share one write lock.** The script opens a single `sqlite3` process with `BEGIN IMMEDIATE`, so the rows exported are the rows deleted. Because the backup must be verified before the delete, the flow is: lock-free read and write backup, verify, then `BEGIN IMMEDIATE`, re-count rows, and compare with the backup counts before deleting. If counts differ, the delete aborts and the backup is removed (the session changed during backup).
- **Restore is part of the same script** (`--restore <backup.json>`), so the backup format and its reader live in one file and are tested together.

### Prototype review findings

| Finding | Severity | Resolution |
| --- | --- | --- |
| No confirmation before delete | High | Requirement 3 |
| Backup in `output/` inside workspace, readable by model tools | High | Requirement 5 |
| Embedded Python violates project rules | Medium | Requirement 9 |
| `sessions/<id>/transcript.log` survives delete | Medium | Requirements 4.7, 6.3 |
| Backup has default permissions (often 0644) | Medium | Requirements 5.4, 5.5 |
| Backup not compared to DB counts; no lock between read and delete | Medium | Requirements 4.5, 7.2 |
| No busy timeout; fails opaquely on a locked DB | Low | Requirement 7.1 |
| No check for session in use | Low | Requirement 7.3 |
| `assert` used for verification (stripped under `python -O`) | Low | Requirement 4.5 |
| Backup written and file renamed correctly (tmp then `os.replace`) | OK | Kept in 4.2 |
| Session id validated as positive integer | OK | Kept in 1.2 and 9.3 |

## Architecture

```mermaid
flowchart TD
  A[parse args] --> B[validate id and paths]
  B --> C[read summary]
  C --> D{dry-run?}
  D -- yes --> Z[exit 0]
  D -- no --> E{confirmed?}
  E -- no --> X[exit cancelled]
  E -- yes --> F[export JSON to temp file in backup dir]
  F --> G[verify JSON and counts]
  G -- fail --> Y[remove temp, exit failure]
  G -- ok --> H[rename to final name, chmod 0600]
  H --> I[BEGIN IMMEDIATE, recount, delete 5 tables, COMMIT]
  I -- fail --> R[rollback, exit failure, backup kept]
  I -- ok --> J[remove sessions/id dir]
  J --> K[foreign_key_check, print report]
```

## Components and Interfaces

All functions live in `delete-session.sh` (about 200 lines; split into `lib/` only if it grows past the project limit).

### CLI

```
delete-session.sh <session_id> [--dry-run] [--yes] [--db PATH]
                  [--backup-dir PATH] [--sessions-dir PATH]
delete-session.sh --restore <backup.json> [--db PATH] [--sessions-dir PATH]
delete-session.sh --clean-orphans [--dry-run] [--yes] [--db PATH]
                  [--backup-dir PATH] [--sessions-dir PATH]
delete-session.sh -h | --help
```

Defaults: `--db` is `$ROOT/mini-harness.db`; `--sessions-dir` is `$ROOT/sessions`; `--backup-dir` is `${XDG_DATA_HOME:-$HOME/.local/share}/mini-harness-backups`. `ROOT` is the script's directory.

### Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success, dry run, or help |
| 1 | Invalid input or missing database or session |
| 2 | Failure: backup, lock, SQL, or foreign key check |
| 3 | Cancelled by the user, or non-interactive without `--yes` |

### Functions

- `parse_args`: fills an arguments array into variables; rejects unknown options (Req 1).
- `validate_id`: `[[ $id =~ ^[1-9][0-9]*$ ]]` before any SQL (Req 1.2, 9.3).
- `check_backup_dir`: resolves with `realpath -m`, rejects paths equal to or under `ROOT` or the workspace (`WORKSPACE` from the environment or `.env` loader semantics, else `ROOT`), creates it with `mkdir -p -m 700`, and `umask 077` for all writes (Req 5). The workspace is read from `.env` by a small key-value parse (no `eval`), the same way `load_env` does.
- `q`: wrapper `sqlite3 -bail -cmd '.timeout 5000' "$DB" "$@"` giving the bounded busy timeout (Req 7.1).
- `summary`: runs `sqlite3 -json` count queries and prints the report (Req 2).
- `confirm`: reads from `/dev/tty`-checked stdin with `read -r`; compares the answer to the id with `[[ $ans == "$id" ]]` (Req 3).
- `recent_activity_warning`: compares the newest `messages.created_at` with `now - 300s` (Req 7.3).
- `export_backup`: builds the JSON with one `sqlite3 -json` call per table and `jq -n --slurpfile/--rawfile` (Req 4.4, 4.7, 9.4).
- `verify_backup`: `jq -e` checks structure and compares per-table `length` with the counts from the database (Req 4.5).
- `delete_session`: one `sqlite3` invocation fed a here-document with `BEGIN IMMEDIATE; ...; COMMIT;`, `.bail on`, and `SELECT changes()` after each delete. The id is interpolated only after validation (Req 6.1, 6.2).
- `backup_files`: walks `sessions/<id>/` with `find -type f -print0` and emits a `files` array of `{path, b64}` objects using `base64 -w0`, so any file (not only `transcript.log`) is captured byte-exactly. Paths are stored relative and are rejected on restore if they contain `..` or start with `/` (Req 4.7).
- `clean_orphans`: lists directories under `sessions/` whose numeric name is absent from `sessions.id`, and for each one writes and verifies an orphan backup (`tables` all empty arrays, `files` filled, `orphan: true`), then removes the directory. A failure on one directory keeps it and moves on (Req 10.3 to 10.6).
- `restore_backup`: validates the file with `jq`, refuses if `sessions.id` already exists (Req 8.3), re-inserts rows with original ids in a single transaction using `json_each`, and rewrites `transcript.log`.

### SQL sketch

```sql
.timeout 5000
BEGIN IMMEDIATE;
DELETE FROM tool_calls WHERE session_id = :id
   OR message_id IN (SELECT id FROM messages WHERE session_id = :id);
DELETE FROM api_calls WHERE session_id = :id;
DELETE FROM session_events WHERE session_id = :id;
DELETE FROM messages WHERE session_id = :id;
DELETE FROM sessions WHERE id = :id;
COMMIT;
```

## Data Models

Backup file `session-<id>-<YYYYmmdd-HHMMSS>.json`, mode 0600:

```json
{
  "format": 1,
  "backed_up_at": "2026-12-29T12:00:00Z",
  "source_db": "/abs/path/mini-harness.db",
  "session_id": 12,
  "tables": {
    "sessions": [ {"id": 12, "...": "..."} ],
    "messages": [],
    "tool_calls": [],
    "api_calls": [],
    "session_events": []
  },
  "files": [ {"path": "transcript.log", "b64": "..."} ]
}
```

An orphan backup uses the same layout with `"orphan": true` and empty `tables` arrays. Restoring a backup writes every `files` entry back under `sessions/<id>/`.

A same-second collision is avoided by appending `-<pid>` to the name when the target exists (Req 4.3). The schema is unchanged.

### One-time cleanup of existing leftovers

Running `delete-session.sh --clean-orphans` backs up and removes `sessions/<n>` directories whose id no longer exists in the database (for example 1, 4, 8, 13). The legacy whole-database copy in `output/` was lost during development and the user confirmed it held only test chats, so there is no legacy-backup move.

### Accepted exception: migration copy

`lib/migrate.sh` (Requirement 11) writes one pre-migration copy of the database into the Backup_Directory, once per database. This is the only harness code path that touches that directory, and it never reads or lists it. The isolation test in `scripts/unit_tests.sh` excludes `migrate.sh` for this reason.

## Error Handling

- Invalid arguments, absent database, or absent session: exit 1, nothing written (Req 1).
- Cancel, empty answer, or no tty without `--yes`: exit 3, nothing written (Req 3).
- Backup write or verification failure: delete the temp and incomplete files in a `trap`, exit 2, database untouched (Req 4.6).
- Locked database after the busy timeout, or any SQL error: `.bail on` aborts, SQLite rolls back the open transaction, exit 2, backup kept (Req 6.2, 7.1).
- Unsafe backup directory: exit 1 before the backup (Req 5.3).
- Foreign key violations after delete: warning on stderr, exit 2 (Req 6.6).
- Failure to remove `sessions/<id>`: warning with the path, exit 2. The database delete has already committed and the backup exists.

## Testing Strategy

Property-based testing is not used. The behavior is a command-line workflow with filesystem and database side effects over a small input space, so example-based and integration tests fit better and match the project's bash test style.

Add a `delete-session` section to `scripts/unit_tests.sh` and `scripts/e2e_tests.sh`. Each test builds a temporary database from `schema.sql`, a temporary sessions directory, and a temporary backup directory, so the real `mini-harness.db` is never touched (Req 9.8).

- **Argument validation (Req 1):** missing id, `0`, `-3`, `abc`, `1; DROP TABLE sessions`, unknown option, two ids, `--help`, missing database, unknown session. Assert exit codes and that the database and backup directory are unchanged.
- **Summary and dry run (Req 2):** output contains each count; `--dry-run` creates no backup and no prompt.
- **Confirmation (Req 3):** piped correct id deletes; `y`, empty, and wrong id exit 3 with no backup; non-tty without `--yes` exits 3; `--yes` deletes. Interactive path via `script -qec`, as the existing pty test does.
- **Backup (Req 4):** file exists, parses, per-table counts match; includes every file in the session directory, including extra and binary-ish files and nested paths; a simulated unwritable backup dir and a failed verification leave the database intact; two backups of the same id get different names.
- **Isolation (Req 5):** `git check-ignore session-1-backup-x.json` succeeds (Req 5.8); default dir is outside the repo; `--backup-dir` inside the repo or workspace is rejected; directory mode is 700 and file mode is 600; `grep` over `mini-harness` and `lib/` finds no reference to the backup directory (Req 5.6).
- **Deletion (Req 6):** seed two sessions with rows in all five tables, including a `tool_calls` row linked only by `message_id`; after delete, no row for the target remains in any table, the other session is unchanged, the session directory is gone, counts printed, foreign key check passes. A forced SQL failure (read-only trigger) rolls back fully.
- **Live database (Req 7):** a second `sqlite3` process holding a write lock makes the script exit 2 after the timeout (the test sets a short timeout through an environment variable); a session with a recent message triggers the warning.
- **Cleanup (Req 10):** orphan dirs listed; dry run changes nothing; each orphan is backed up with all files and then removed; a dir whose id is in `sessions` is never removed; one failed orphan backup keeps that dir and continues;.
- **Restore (Req 8):** delete, then restore, then compare table dumps with the original (round trip); restore refuses when the id exists.
- **Conventions (Req 9):** `bash -n`, `grep` for `python`, the header lines, and `shellcheck` if available.

Then bump `VERSION`, add a `CHANGELOG.md` entry, and run `bash -n`, `scripts/unit_tests.sh`, and `scripts/e2e_tests.sh` (Req 9.7).
