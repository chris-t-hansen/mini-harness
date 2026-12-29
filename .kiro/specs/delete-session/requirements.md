# Requirements Document

## Introduction

Users accumulate chat sessions in `mini-harness.db` that they no longer want. This feature gives them one command, `delete-session.sh`, that removes a session and all of its data from the database after an explicit confirmation, and writes a backup first so the session can be restored later.

A prototype `delete-session.sh` exists. A review of it found these gaps, which the requirements below close:

- It never asks the user to confirm. Passing a session id deletes immediately.
- It embeds a Python program, which breaks the project rule of curl + jq + sqlite3 only, and the bash ground rules in AGENTS.md section 2.
- It writes the backup to `output/`, inside the harness workspace. The harness `read_file` tool and `@file` tagging can read anything under `WORKSPACE`, so the main app can reach the backup.
- It does not remove `sessions/<id>/transcript.log`, so session data survives the delete.
- It creates the backup with default file permissions and does not check the backup is complete against the database before deleting.
- It does not guard against deleting a session that a running harness is using, and it does not handle a locked database.

## Glossary

- **Delete_Script**: The `delete-session.sh` bash script at the repository root.
- **Database**: The SQLite file `mini-harness.db` (or the path given with `--db`).
- **Session**: One row in the `sessions` table, identified by a positive integer `id`.
- **Session_Data**: Every row tied to a Session: its `sessions` row, its `messages` rows, its `tool_calls` rows (matched by `session_id` or by `message_id` of its messages), its `api_calls` rows, and its `session_events` rows.
- **Session_Directory**: The directory `sessions/<id>/` that holds the Session's `transcript.log` and any other files written for that Session.
- **Orphan_Directory**: A Session_Directory whose id has no row in the `sessions` table, left behind by an earlier delete.
- **Backup**: A file written by the Delete_Script that contains all Session_Data and enough metadata to restore it.
- **Backup_Directory**: The directory where Backups are stored.
- **Workspace**: The directory the main harness treats as `WORKSPACE`, which its file tools and `@file` tagging can read.
- **Main_App**: The `mini-harness` program and its tools.
- **Confirmation**: The user's explicit typed approval to delete a named Session.
- **Dry_Run**: A run with `--dry-run` that reports what would happen and changes nothing.

## Requirements

### Requirement 1: Argument validation

**User Story:** As a user, I want bad input rejected before anything happens, so that I never delete the wrong thing by mistake.

#### Acceptance Criteria

1. WHEN the Delete_Script is started without a session id, THE Delete_Script SHALL print usage to stderr and exit with a non-zero status.
2. IF the session id is not a positive integer, THEN THE Delete_Script SHALL print an error to stderr and exit with a non-zero status without opening the Database.
3. IF an unknown option or more than one session id is given, THEN THE Delete_Script SHALL print an error and usage to stderr and exit with a non-zero status.
4. WHEN the Delete_Script is started with `-h` or `--help`, THE Delete_Script SHALL print usage and exit with status 0.
5. IF the Database file does not exist, THEN THE Delete_Script SHALL print an error to stderr and exit with a non-zero status.
6. IF the Session does not exist in the Database, THEN THE Delete_Script SHALL print an error to stderr and exit with a non-zero status without writing a Backup.

### Requirement 2: Summary before deletion

**User Story:** As a user, I want to see what a session contains before I approve its deletion, so that I can be sure it is the right one.

#### Acceptance Criteria

1. WHEN a valid existing Session is selected, THE Delete_Script SHALL print the Session id, title, start time, model, and the row count of each table in Session_Data.
2. WHEN a valid existing Session is selected, THE Delete_Script SHALL print the paths of the Backup that would be written and of the Session_Directory that would be removed.
3. WHERE `--dry-run` is given, THE Delete_Script SHALL print the summary, then exit with status 0 without writing a Backup, prompting, or deleting anything.

### Requirement 3: Explicit confirmation

**User Story:** As a user, I want to be asked to confirm before anything is deleted, so that a typo or a stray command cannot destroy a session.

#### Acceptance Criteria

1. WHEN the summary has been shown and `--dry-run` is not given, THE Delete_Script SHALL prompt the user to type the session id to confirm deletion.
2. WHEN the user types exactly the Session id at the prompt, THE Delete_Script SHALL treat the deletion as approved.
3. IF the user types anything other than the Session id, including an empty line or `y`, THEN THE Delete_Script SHALL print that the deletion was cancelled and exit with a non-zero status without writing a Backup or changing the Database.
4. IF standard input is not a terminal and `--yes` is not given, THEN THE Delete_Script SHALL exit with a non-zero status without writing a Backup or changing the Database.
5. WHERE `--yes` is given, THE Delete_Script SHALL treat the deletion as approved without prompting.
6. THE Delete_Script SHALL NOT write a Backup file or modify the Database before the deletion is approved.

### Requirement 4: Backup creation

**User Story:** As a user, I want a separate backup made before a session is removed, so that I can restore it if I change my mind.

#### Acceptance Criteria

1. WHEN the deletion is approved, THE Delete_Script SHALL write a Backup containing all Session_Data before deleting any row.
2. THE Delete_Script SHALL write the Backup to a temporary file in the Backup_Directory and rename it to its final name only after the write completes.
3. THE Delete_Script SHALL name each Backup with the Session id and a timestamp so that a later Backup never overwrites an earlier one.
4. THE Delete_Script SHALL include in the Backup the source Database path, the backup time, and the full column values of every Session_Data row.
5. WHEN the Backup is written, THE Delete_Script SHALL verify that the Backup parses and that its per-table row counts equal the counts read from the Database.
6. IF the Backup cannot be written or fails verification, THEN THE Delete_Script SHALL remove the incomplete Backup file, print an error to stderr, and exit with a non-zero status without deleting any row.
7. WHEN the Session_Directory exists, THE Delete_Script SHALL include every file in it, with relative path and content, in the Backup.

### Requirement 5: Backup isolation from the Main_App

**User Story:** As a user, I want backups kept out of the harness's reach, so that the model and its tools cannot read, alter, or delete them.

#### Acceptance Criteria

1. THE Delete_Script SHALL default the Backup_Directory to a path outside the Workspace and outside the repository directory.
2. WHERE `--backup-dir` is given, THE Delete_Script SHALL use that directory as the Backup_Directory.
3. IF the resolved Backup_Directory is inside the repository directory or inside the Workspace, THEN THE Delete_Script SHALL print an error to stderr and exit with a non-zero status without writing a Backup.
4. THE Delete_Script SHALL create the Backup_Directory with mode 0700 when it does not exist.
5. THE Delete_Script SHALL create each Backup file with mode 0600.
6. THE Main_App SHALL NOT read or list the Backup_Directory in any of its code paths, and SHALL write to it only through the one-time database migration in Requirement 11.4.
7. THE Delete_Script SHALL use `${XDG_DATA_HOME:-$HOME/.local/share}/mini-harness-backups` as the permanent default Backup_Directory, and THE Delete_Script SHALL NOT use `output/` for Backups.
8. THE repository `.gitignore` SHALL list the pattern `session-*-backup-*.json` so that a Backup copied into the repository directory is never committed.

### Requirement 6: Complete removal of Session_Data

**User Story:** As a user, I want a deleted session to leave nothing behind, so that its content is truly gone from my chat history.

#### Acceptance Criteria

1. WHEN the Backup has been verified, THE Delete_Script SHALL delete all Session_Data from `tool_calls`, `api_calls`, `session_events`, `messages`, and `sessions` in a single transaction.
2. IF any delete statement fails, THEN THE Delete_Script SHALL roll back the transaction, print an error to stderr, and exit with a non-zero status leaving all Session_Data in the Database.
3. WHEN the transaction commits, THE Delete_Script SHALL remove the Session_Directory and all files in it.
4. WHEN the transaction commits, THE Delete_Script SHALL leave every row that does not belong to the Session unchanged.
5. WHEN the transaction commits, THE Delete_Script SHALL print the number of rows deleted from each table.
6. WHEN the deletion finishes, THE Delete_Script SHALL run a foreign key check and exit with a non-zero status and a warning if it reports violations.
7. WHEN the deletion finishes, THE Delete_Script SHALL print the path of the Backup.

### Requirement 7: Safe handling of the live database

**User Story:** As a user, I want the script to behave sensibly when the harness is running or the database is busy, so that I do not corrupt a session in use or hang.

#### Acceptance Criteria

1. IF the Database is locked, THEN THE Delete_Script SHALL wait up to a bounded busy timeout, and then print an error to stderr and exit with a non-zero status without deleting any row.
2. THE Delete_Script SHALL read the Session_Data for the Backup and perform the delete in one transaction that holds a write lock, so the Backup matches the rows that are deleted.
3. WHERE the Session was the most recent Session activity within a recent time window, THE Delete_Script SHALL warn that the Session may be in use and ask for Confirmation unless `--yes` is given.

### Requirement 8: Restore support

**User Story:** As a user, I want to be able to restore a deleted session from its backup, so that a mistaken delete is recoverable.

#### Acceptance Criteria

1. THE Backup SHALL contain all information needed to re-insert Session_Data with its original ids and restore every file of the Session_Directory.
2. THE Delete_Script SHALL print, after a successful deletion, how a user can find the Backup to restore it.
3. IF a restore would conflict with an existing Session of the same id, THEN THE restore procedure SHALL refuse to overwrite it.

### Requirement 9: Project conventions and safety

**User Story:** As a maintainer, I want the script to follow the project's bash rules, so that it is consistent, testable, and safe.

#### Acceptance Criteria

1. THE Delete_Script SHALL be implemented in bash using only `sqlite3` and `jq` for data access, with no embedded Python.
2. THE Delete_Script SHALL start with `set -euo pipefail` and `IFS=$'\n\t'`.
3. THE Delete_Script SHALL pass the Session id to SQL only after it has been validated as a positive integer.
4. THE Delete_Script SHALL build JSON with `jq` and read the Database with `sqlite3 -json`, and SHALL NOT build JSON by string concatenation.
5. THE Delete_Script SHALL create temporary files with `mktemp` and remove them with a `trap` on exit.
6. THE Delete_Script SHALL write errors to stderr and exit with a distinct non-zero status for cancelled, invalid input, and failure cases.
7. WHEN the Delete_Script changes behavior, THE project SHALL bump `VERSION`, add a dated entry to `CHANGELOG.md`, and pass `bash -n`, `scripts/unit_tests.sh`, and `scripts/e2e_tests.sh`.
8. THE Delete_Script SHALL have offline tests that run against a temporary Database and Backup_Directory and never touch the real `mini-harness.db`.

### Requirement 10: Cleanup of earlier deletes

**User Story:** As a user, I want leftovers from earlier manual deletes backed up and removed, so that no old session data stays in the sessions folder.

#### Acceptance Criteria

1. WHEN the Delete_Script is started with `--clean-orphans`, THE Delete_Script SHALL list every Orphan_Directory with its file count and size.
2. WHEN the Delete_Script is started with `--clean-orphans` and `--dry-run`, THE Delete_Script SHALL list the Orphan_Directories and exit with status 0 without writing a Backup or deleting anything.
3. WHEN the user approves the cleanup with the same Confirmation rules as Requirement 3, THE Delete_Script SHALL write one verified Backup per Orphan_Directory containing all its files, before removing it.
4. IF the Backup of an Orphan_Directory cannot be written or verified, THEN THE Delete_Script SHALL keep that Orphan_Directory, print an error to stderr, and continue with the next Orphan_Directory.
5. WHEN the Backup of an Orphan_Directory is verified, THE Delete_Script SHALL remove that Orphan_Directory.
6. THE Delete_Script SHALL NOT remove a Session_Directory whose id still has a row in the `sessions` table.

### Requirement 11: IDs are never reused

**User Story:** As a user, I want a deleted session's id to stay retired, so that a new session never takes the id of a deleted one and a backup can always be restored.

#### Acceptance Criteria

1. THE `schema.sql` SHALL declare the `id` column of `sessions`, `messages`, `tool_calls`, `api_calls`, and `session_events` as `INTEGER PRIMARY KEY AUTOINCREMENT`.
2. WHEN the highest-numbered row of a table is deleted, THE Database SHALL assign the next new row an id greater than the deleted id.
3. WHEN `db_init` opens an existing Database whose tables lack `AUTOINCREMENT`, THE harness SHALL migrate those tables in one transaction, keep every row and id unchanged, and set each sequence to at least the highest existing id.
4. THE migration SHALL back up the Database file before changing it, to the Backup_Directory with mode 0600, and SHALL run only once per Database.
5. IF the migration fails, THEN THE harness SHALL roll back and leave the Database unchanged.
