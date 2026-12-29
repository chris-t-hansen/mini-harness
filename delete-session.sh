#!/usr/bin/env bash
# delete-session.sh - delete one mini-harness session after confirmation,
# with a verified backup written first. See .kiro/specs/delete-session/.
set -euo pipefail
IFS=$'\n\t'

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

# Exit codes (design.md "Exit codes").
readonly EX_OK=0 EX_INVALID=1 EX_FAIL=2 EX_CANCEL=3

# Defaults; overridable with --db / --sessions-dir / --backup-dir.
DB="$ROOT/mini-harness.db"
SESSIONS_DIR="$ROOT/sessions"
BACKUP_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/mini-harness-backups"

# Bounded SQLite busy timeout in ms (Req 7.1); tests shorten it via env.
BUSY_TIMEOUT_MS=${DS_BUSY_TIMEOUT_MS:-5000}

# Filled by parse_args.
MODE=delete          # delete | restore | clean-orphans
SESSION_ID=""        # raw, unvalidated (validate_id comes later)
RESTORE_FILE=""
DRY_RUN=0
ASSUME_YES=0

usage() {
  cat <<'EOF'
Usage:
  delete-session.sh <session_id> [--dry-run] [--yes] [--db PATH]
                    [--backup-dir PATH] [--sessions-dir PATH]
  delete-session.sh --restore <backup.json> [--db PATH] [--sessions-dir PATH]
  delete-session.sh --clean-orphans [--dry-run] [--yes] [--db PATH]
                    [--backup-dir PATH] [--sessions-dir PATH]
  delete-session.sh -h | --help

Deletes a session and all its data after you type its id to confirm. A
backup is written first (default: ${XDG_DATA_HOME:-$HOME/.local/share}/
mini-harness-backups) and can be restored with --restore.

Options:
  --dry-run            show what would happen; change nothing
  --yes                skip the confirmation prompt
  --db PATH            database file (default: <script dir>/mini-harness.db)
  --backup-dir PATH    backup directory (must be outside the repo/workspace)
  --sessions-dir PATH  sessions directory (default: <script dir>/sessions)
  --restore FILE       restore a session from a backup file
  --clean-orphans      back up and remove session dirs with no database row
  -h, --help           show this help

Exit codes: 0 ok, 1 invalid input, 2 failure, 3 cancelled.
EOF
}

# err_usage MSG: print an error plus usage to stderr, exit 1.
err_usage() {
  printf 'Error: %s\n' "$1" >&2
  usage >&2
  exit "$EX_INVALID"
}

# need_value OPT COUNT: an option that takes a value must have one.
need_value() {
  (( $2 >= 2 )) || err_usage "$1 requires a value"
}

parse_args() {
  local restore=0 clean=0
  while (( $# > 0 )); do
    case $1 in
      -h|--help) usage; exit "$EX_OK" ;;
      --dry-run) DRY_RUN=1; shift ;;
      --yes) ASSUME_YES=1; shift ;;
      --clean-orphans) clean=1; shift ;;
      --restore)
        need_value "$1" "$#"
        restore=1; RESTORE_FILE=$2; shift 2 ;;
      --db)
        need_value "$1" "$#"
        DB=$2; shift 2 ;;
      --backup-dir)
        need_value "$1" "$#"
        BACKUP_DIR=$2; shift 2 ;;
      --sessions-dir)
        need_value "$1" "$#"
        SESSIONS_DIR=$2; shift 2 ;;
      -*) err_usage "unknown option '$1'" ;;
      *)
        [[ -z $SESSION_ID ]] \
          || err_usage "unexpected argument '$1' (expected a single session id)"
        SESSION_ID=$1; shift ;;
    esac
  done

  if (( restore && clean )); then
    err_usage "--restore and --clean-orphans cannot be combined"
  fi
  if (( restore )); then
    MODE=restore
    [[ -z $SESSION_ID ]] || err_usage "--restore takes a backup file, not a session id"
  elif (( clean )); then
    MODE=clean-orphans
    [[ -z $SESSION_ID ]] || err_usage "--clean-orphans does not take a session id"
  else
    [[ -n $SESSION_ID ]] || err_usage "missing session id"
  fi
}

# Temp files created by make_temp; removed by the EXIT trap (Req 9.5).
TMP_FILES=()

cleanup() {
  local f
  for f in "${TMP_FILES[@]+"${TMP_FILES[@]}"}"; do
    rm -f -- "$f"
  done
  if [[ -n $RESTORE_STAGE && -d $RESTORE_STAGE ]]; then
    rm -rf -- "$RESTORE_STAGE"
  fi
}
trap cleanup EXIT

# Staging directory of an in-progress restore; removed by cleanup on any exit
# that did not move it into place.
RESTORE_STAGE=""

# make_temp_var VAR [DIR]: create a temp file (in DIR if given), register it
# for the EXIT trap, and store its path in VAR. Not a $(...) helper: a subshell
# would lose the TMP_FILES registration.
make_temp_var() {  # $1 = variable name, $2 = optional directory
  local _f
  if [[ -n ${2:-} ]]; then
    _f=$(mktemp -- "$2/.ds-tmp.XXXXXX") || return 1
  else
    _f=$(mktemp) || return 1
  fi
  TMP_FILES+=("$_f")
  printf -v "$1" '%s' "$_f"
}

# validate_id ID: positive integer only, checked before any SQL (Req 1.2, 9.3).
validate_id() {
  [[ $1 =~ ^[1-9][0-9]*$ ]] \
    || { printf 'Error: session id must be a positive integer, got: %q\n' "$1" >&2
         exit "$EX_INVALID"; }
}

# q SQL...: sqlite3 with bail-on-error and a bounded busy timeout (Req 7.1).
# Extra sqlite3 options (e.g. -json) go before the SQL, as usual.
q() {
  sqlite3 -bail -cmd ".timeout $BUSY_TIMEOUT_MS" "$DB" "$@"
}

# check_db: the database file must exist (Req 1.5).
check_db() {
  [[ -f $DB ]] || { printf 'Error: database not found: %s\n' "$DB" >&2
                    exit "$EX_INVALID"; }
}

# check_session ID: the id must be validated already; no backup is written
# when the session is absent (Req 1.6).
check_session() {
  local n
  n=$(q "SELECT count(*) FROM sessions WHERE id=$1;") \
    || { printf 'Error: cannot read database: %s\n' "$DB" >&2
         exit "$EX_FAIL"; }
  [[ $n == 1 ]] \
    || { printf 'Error: session %s not found in %s\n' "$1" "$DB" >&2
         exit "$EX_INVALID"; }
}

# read_env_key FILE KEY: print the value of KEY from a .env file using a plain
# key=value parse (no eval, no sourcing), like load_env in lib/config.sh:
# comments skipped, one pair of matching quotes stripped, last assignment wins.
read_env_key() {
  local line k v out=""
  [[ -f $1 ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%%$'\r'}
    case $line in ''|'#'*) continue ;; esac
    [[ $line == *=* ]] || continue
    k=${line%%=*}; v=${line#*=}
    k=${k//[[:space:]]/}
    [[ $k == "$2" ]] || continue
    case $v in
      \'*\') v=${v#\'}; v=${v%\'} ;;
      \"*\") v=${v#\"}; v=${v%\"} ;;
    esac
    out=$v
  done < "$1"
  printf '%s' "$out"
}

# resolve_workspace: print the resolved Workspace. Process env wins over .env
# (as in load_env); relative values resolve against $PWD (as mini-harness
# does); unset or empty falls back to ROOT.
resolve_workspace() {
  local ws=${WORKSPACE:-}
  [[ -n $ws ]] || ws=$(read_env_key "$ROOT/.env" WORKSPACE)
  [[ -n $ws ]] || ws=$ROOT
  [[ $ws == /* ]] || ws="$PWD/$ws"
  realpath -m -- "$ws"
}

# path_within P BASE: true when P equals BASE or lies under it.
path_within() {
  [[ $1 == "$2" || $1 == "${2%/}"/* ]]
}

# check_backup_dir: resolve BACKUP_DIR, refuse the repo and the Workspace
# (Req 5.3), create it mode 0700 (Req 5.4) and set umask 077 for later
# writes (Req 5.5). Under --dry-run nothing is created. Never defaults to
# output/ (Req 5.7).
check_backup_dir() {
  local resolved ws root_real
  [[ -n $BACKUP_DIR ]] \
    || { printf 'Error: backup directory is empty\n' >&2; exit "$EX_INVALID"; }
  resolved=$(realpath -m -- "$BACKUP_DIR") \
    || { printf 'Error: cannot resolve backup directory: %s\n' "$BACKUP_DIR" >&2
         exit "$EX_INVALID"; }
  ws=$(resolve_workspace) \
    || { printf 'Error: cannot resolve workspace\n' >&2; exit "$EX_FAIL"; }
  root_real=$(realpath -m -- "$ROOT")
  if path_within "$resolved" "$root_real" || path_within "$resolved" "$ws"; then
    printf 'Error: backup directory must be outside the repository (%s) and the workspace (%s): %s\n' \
      "$root_real" "$ws" "$resolved" >&2
    exit "$EX_INVALID"
  fi
  BACKUP_DIR=$resolved
  umask 077
  (( DRY_RUN )) && return 0
  mkdir -p -m 700 -- "$BACKUP_DIR" \
    || { printf 'Error: cannot create backup directory: %s\n' "$BACKUP_DIR" >&2
         exit "$EX_FAIL"; }
}

# Planned paths, set by summary and reused by later steps.
BACKUP_PATH=""
SESSION_PATH=""

# summary ID: print the session header, per-table row counts and the paths
# that would be written/removed (Req 2.1, 2.2). Read-only; ID is validated.
# tool_calls counts rows matched by session_id OR via message_id, the same
# predicate delete_session uses.
summary() {
  local id=$1 json
  json=$(q -json "
    SELECT s.id, s.title, s.started_at,
           COALESCE(s.current_model, '') AS model,
           (SELECT count(*) FROM messages WHERE session_id = s.id) AS messages,
           (SELECT count(*) FROM tool_calls
             WHERE session_id = s.id
                OR message_id IN (SELECT id FROM messages
                                   WHERE session_id = s.id)) AS tool_calls,
           (SELECT count(*) FROM api_calls WHERE session_id = s.id) AS api_calls,
           (SELECT count(*) FROM session_events
             WHERE session_id = s.id) AS session_events
      FROM sessions s WHERE s.id = $id;") \
    || { printf 'Error: cannot read database: %s\n' "$DB" >&2
         exit "$EX_FAIL"; }
  BACKUP_PATH="$BACKUP_DIR/session-$id-$(date +%Y%m%d-%H%M%S).json"
  SESSION_PATH="$SESSIONS_DIR/$id"
  jq -r --arg backup "$BACKUP_PATH" --arg dir "$SESSION_PATH" '
    .[0] |
    "Session:        \(.id)",
    "Title:          \(if (.title // "") == "" then "(none)" else .title end)",
    "Started:        \(.started_at // "(unknown)")",
    "Model:          \(if .model == "" then "(unknown)" else .model end)",
    "Rows to delete:",
    "  sessions:       1",
    "  messages:       \(.messages)",
    "  tool_calls:     \(.tool_calls)",
    "  api_calls:      \(.api_calls)",
    "  session_events: \(.session_events)",
    "Backup file:    \($backup)",
    "Session dir:    \($dir)"' <<<"$json"
}

# Window (seconds) in which a newer message means the session may be in use.
RECENT_WINDOW_S=300

# recent_activity_warning ID: warn on stderr when the newest message of the
# session is within RECENT_WINDOW_S of now (Req 7.3). messages.created_at is
# UTC (datetime('now')), so compare with sqlite's own clock. Read-only; it
# never blocks by itself, confirm still decides.
recent_activity_warning() {
  local age
  age=$(q "SELECT COALESCE(CAST(strftime('%s','now') AS INTEGER)
                  - max(CAST(strftime('%s', created_at) AS INTEGER)), '')
             FROM messages WHERE session_id = $1;") \
    || { printf 'Error: cannot read database: %s\n' "$DB" >&2
         exit "$EX_FAIL"; }
  [[ $age =~ ^-?[0-9]+$ ]] || return 0      # no messages: nothing to warn about
  if (( age <= RECENT_WINDOW_S )); then
    printf 'Warning: session %s had activity %ss ago and may be in use by a running harness.\n' \
      "$1" "$(( age < 0 ? 0 : age ))" >&2
  fi
}

# confirm ID: the user must type the exact session id (Req 3). Writes nothing.
# --yes skips the prompt; a non-tty stdin without --yes cancels (Req 3.4).
confirm() {
  local id=$1 ans=""
  recent_activity_warning "$id"
  (( ASSUME_YES )) && return 0
  if [[ ! -t 0 ]]; then
    printf 'cancelled: stdin is not a terminal; use --yes to delete non-interactively\n' >&2
    exit "$EX_CANCEL"
  fi
  printf 'Type the session id (%s) to confirm deletion: ' "$id" >&2
  IFS= read -r ans || ans=""
  if [[ $ans != "$id" ]]; then
    printf 'cancelled\n' >&2
    exit "$EX_CANCEL"
  fi
}

# fail_export MSG: print an error and exit 2 (temps are removed by the trap).
fail_export() {
  printf 'Error: backup failed: %s\n' "$1" >&2
  exit "$EX_FAIL"
}

# table_json OUT SQL: run a read query with sqlite3 -json and write a
# normalized JSON array to OUT. sqlite3 -json prints nothing for zero rows;
# that is treated as [] (Req 4.4).
table_json() {  # $1 = output file, $2 = SQL
  local raw
  raw=$(q -json "$2") || return 1
  if [[ -z $raw ]]; then
    printf '[]\n' > "$1"
  else
    jq -c 'if type == "array" then . else error("not an array") end' \
      <<<"$raw" > "$1"
  fi
}

# tree_check DIR: fail (rc 1, reason on stderr) unless every directory under
# DIR is readable+searchable and every regular file is readable, and find
# itself exits 0 with no diagnostics. An unreadable entry would otherwise be
# silently missing from a backup while the directory is still removed.
tree_check() {  # $1 = directory
  local dir=${1%/} errf bad rc=0
  [[ -d $dir ]] || return 0
  make_temp_var errf || return 1
  bad=$(find "$dir" \( -type d ! \( -readable -executable \) \) \
        -o \( -type f ! -readable \) -print -quit 2>"$errf") || rc=$?
  if (( rc != 0 )) || [[ -s $errf ]]; then
    printf 'cannot scan %s: %s\n' "$dir" "$(head -c 300 "$errf")" >&2
    return 1
  fi
  if [[ -n $bad ]]; then
    printf 'unreadable entry: %s\n' "$bad" >&2
    return 1
  fi
}

# tree_count DIR: print the number of regular files under DIR; rc 1 if find
# reports any error (independent of the list backup_files walks).
tree_count() {  # $1 = directory
  local dir=${1%/} errf out rc=0
  make_temp_var errf || return 1
  out=$(find "$dir" -type f -printf '.' 2>"$errf") || rc=$?
  if (( rc != 0 )) || [[ -s $errf ]]; then
    printf 'cannot count files in %s: %s\n' "$dir" "$(head -c 300 "$errf")" >&2
    return 1
  fi
  printf '%s' "${#out}"
}

# backup_files DIR OUT: write one {path, b64} JSON object per line to OUT for
# every regular file under DIR, nested paths included (Req 4.7). Paths are
# relative to DIR; symlinks are not followed (find -type f). Each base64 goes
# through a temp file and --rawfile, so no argv size limit applies.
backup_files() {  # $1 = directory, $2 = output file (NDJSON)
  local dir=${1%/} out=$2 f rel b64f listf
  : > "$out"
  [[ -d $dir ]] || return 0
  tree_check "$dir" || return 1
  make_temp_var b64f "$BACKUP_DIR" || return 1
  make_temp_var listf "$BACKUP_DIR" || return 1
  # List first so a find failure is seen (process substitution hides it).
  find "$dir" -type f -print0 > "$listf" || return 1
  while IFS= read -r -d '' f; do
    rel=${f#"$dir"/}
    base64 -w0 -- "$f" > "$b64f" || return 1
    jq -nc --arg path "$rel" --rawfile b64 "$b64f" \
      '{path:$path, b64:$b64}' >> "$out" || return 1
  done < "$listf"
}

# export_backup ID DIR ORPHAN: write the backup JSON for session ID (format in
# design.md "Data Models") and set BACKUP_PATH to the final file. DIR is the
# session directory to capture. ORPHAN=1 skips every DB read: tables are empty
# arrays and "orphan": true is set (for clean-orphans). ID must already be
# validated. Written to a temp file in the backup dir under umask 077,
# chmod 600, then renamed; on a name clash -<pid> is appended (Req 4.3).
# Failures print an error and exit 2.
export_backup() {  # $1 = id, $2 = session dir, $3 = orphan (0|1)
  local id=$1 dir=$2 orphan=${3:-0} t f tmp final ts filesf
  local -a names=(sessions messages tool_calls api_calls session_events)
  local -A tf=() sql=()
  sql[sessions]="SELECT * FROM sessions WHERE id=$id;"
  sql[messages]="SELECT * FROM messages WHERE session_id=$id ORDER BY id;"
  sql[tool_calls]="SELECT * FROM tool_calls WHERE session_id=$id
      OR message_id IN (SELECT id FROM messages WHERE session_id=$id)
      ORDER BY id;"
  sql[api_calls]="SELECT * FROM api_calls WHERE session_id=$id ORDER BY id;"
  sql[session_events]="SELECT * FROM session_events WHERE session_id=$id ORDER BY id;"

  umask 077
  for t in "${names[@]}"; do
    make_temp_var f "$BACKUP_DIR" || fail_export "cannot create temp file in $BACKUP_DIR"
    tf[$t]=$f
    if (( orphan )); then
      printf '[]\n' > "$f"
    else
      table_json "$f" "${sql[$t]}" || fail_export "cannot read table $t from $DB"
    fi
  done
  make_temp_var filesf "$BACKUP_DIR" || fail_export "cannot create temp file in $BACKUP_DIR"
  backup_files "$dir" "$filesf" || fail_export "cannot read files under $dir"
  make_temp_var tmp "$BACKUP_DIR" || fail_export "cannot create temp file in $BACKUP_DIR"

  jq -n --argjson id "$id" --argjson orphan "$orphan" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg db "$(realpath -m -- "$DB")" \
        --slurpfile s "${tf[sessions]}" --slurpfile m "${tf[messages]}" \
        --slurpfile t "${tf[tool_calls]}" --slurpfile a "${tf[api_calls]}" \
        --slurpfile e "${tf[session_events]}" --slurpfile files "$filesf" '
    {format: 1, backed_up_at: $at, source_db: $db, session_id: $id}
    + (if $orphan == 1 then {orphan: true} else {} end)
    + {tables: {sessions: $s[0], messages: $m[0], tool_calls: $t[0],
                api_calls: $a[0], session_events: $e[0]},
       files: $files}' > "$tmp" || fail_export "cannot build JSON"

  chmod 600 -- "$tmp" || fail_export "cannot set permissions on $tmp"
  ts=$(date +%Y%m%d-%H%M%S)
  final="$BACKUP_DIR/session-$id-$ts.json"
  [[ ! -e $final ]] || final="$BACKUP_DIR/session-$id-$ts-$$.json"
  mv -n -- "$tmp" "$final" || fail_export "cannot rename to $final"
  [[ ! -e $tmp ]] || fail_export "backup file name already exists: $final"
  BACKUP_PATH=$final
}

# fail_verify FILE MSG: remove the backup (final or temp) and exit 2; the
# database is never touched by export or verify (Req 4.6).
fail_verify() {  # $1 = backup file, $2 = message
  rm -f -- "$1"
  printf 'Error: backup verification failed: %s (backup removed)\n' "$2" >&2
  exit "$EX_FAIL"
}

# verify_backup FILE ID DIR ORPHAN: jq -e structure check (format, session_id,
# the five table arrays, files array whose b64 decodes), then per-table length
# against the database (tool_calls by the session_id OR message_id rule) and
# files length against the regular-file count under DIR. ORPHAN=1 skips the DB
# comparison. Any failure removes FILE and exits 2 (Req 4.5, 4.6).
verify_backup() {  # $1 = file, $2 = id, $3 = session dir, $4 = orphan (0|1)
  local file=$1 id=$2 dir=${3%/} orphan=${4:-0} t want got nfiles
  local -A sql=()
  [[ -s $file ]] || fail_verify "$file" "backup file is missing or empty"
  jq -e --argjson id "$id" '
      .format == 1 and .session_id == $id
      and (.tables | type == "object")
      and ([.tables.sessions, .tables.messages, .tables.tool_calls,
            .tables.api_calls, .tables.session_events]
           | all(type == "array"))
      and (.files | type == "array")
      and (.files | all(type == "object"
             and (.path | type == "string")
             and (.b64 | type == "string")
             and ((.b64 | @base64d | type) == "string")))' \
    "$file" >/dev/null 2>&1 \
    || fail_verify "$file" "invalid structure or undecodable files"

  nfiles=0
  if [[ -d $dir ]]; then
    tree_check "$dir" || fail_verify "$file" "unreadable entries under $dir"
    nfiles=$(tree_count "$dir") || fail_verify "$file" "cannot count files under $dir"
  fi
  got=$(jq '.files | length' "$file") || fail_verify "$file" "cannot read files array"
  [[ $got == "$nfiles" ]] \
    || fail_verify "$file" "files count $got != $nfiles on disk"

  (( orphan )) && return 0
  sql[sessions]="SELECT count(*) FROM sessions WHERE id=$id;"
  sql[messages]="SELECT count(*) FROM messages WHERE session_id=$id;"
  sql[tool_calls]="SELECT count(*) FROM tool_calls WHERE session_id=$id
      OR message_id IN (SELECT id FROM messages WHERE session_id=$id);"
  sql[api_calls]="SELECT count(*) FROM api_calls WHERE session_id=$id;"
  sql[session_events]="SELECT count(*) FROM session_events WHERE session_id=$id;"
  for t in sessions messages tool_calls api_calls session_events; do
    want=$(q "${sql[$t]}") || fail_verify "$file" "cannot count $t in database"
    got=$(jq --arg t "$t" '.tables[$t] | length' "$file") \
      || fail_verify "$file" "cannot read table $t"
    [[ $got == "$want" ]] \
      || fail_verify "$file" "table $t has $got rows, database has $want"
  done
}

# Per-table deleted row counts, filled by delete_session (printed by 5.2).
declare -A DELETED=()

# test_hook NAME: true only when DS_TEST_MODE=1 and env NAME=1. Test hooks are
# inert in production runs.
test_hook() {
  [[ ${DS_TEST_MODE:-0} == 1 && ${!1:-0} == 1 ]]
}

# delete_session ID BACKUP: one sqlite3 run, one transaction holding the write
# lock (Req 6.1, 7.2). BEGIN IMMEDIATE takes the lock (bounded by the busy
# timeout, Req 7.1); the rows are recounted and compared with the verified
# backup, then the five deletes run in dependency order with SELECT changes()
# after each. `.bail on` stops at the first error and SQLite rolls back the
# open transaction on exit, so any failure leaves every row in place (Req 6.2).
# The guard table makes a count mismatch a constraint error inside the SQL
# stream. ID must be validated; it is checked again here before interpolation.
# On success DELETED[table] holds the counts. Failures exit 2, keeping the
# backup, except a count mismatch, which removes it (the session changed).
delete_session() {  # $1 = validated id, $2 = verified backup file
  local id=$1 backup=$2 t line i=0 out err rc=0
  local -A want=()
  [[ $id =~ ^[1-9][0-9]*$ ]] || { printf 'Error: bad session id\n' >&2; exit "$EX_INVALID"; }
  for t in sessions messages tool_calls api_calls session_events; do
    want[$t]=$(jq --arg t "$t" '.tables[$t] | length' "$backup") \
      || { printf 'Error: cannot read backup counts: %s\n' "$backup" >&2; exit "$EX_FAIL"; }
    [[ ${want[$t]} =~ ^[0-9]+$ ]] \
      || { printf 'Error: bad backup count for %s\n' "$t" >&2; exit "$EX_FAIL"; }
  done
  local tc_pred="session_id=$id OR message_id IN (SELECT id FROM messages WHERE session_id=$id)"
  local fail_sql=""
  if test_hook DS_TEST_FAIL_DELETE; then
    fail_sql="SELECT * FROM ds_test_forced_failure;"   # no such table: SQL error mid-transaction
  fi
  make_temp_var out || { printf 'Error: cannot create temp file\n' >&2; exit "$EX_FAIL"; }
  make_temp_var err || { printf 'Error: cannot create temp file\n' >&2; exit "$EX_FAIL"; }

  q > "$out" 2> "$err" <<SQL || rc=$?
.bail on
BEGIN IMMEDIATE;
CREATE TEMP TABLE ds_guard (counts_match INTEGER CHECK (counts_match = 1));
INSERT INTO ds_guard VALUES (
      (SELECT count(*) FROM sessions WHERE id=$id) = ${want[sessions]}
  AND (SELECT count(*) FROM messages WHERE session_id=$id) = ${want[messages]}
  AND (SELECT count(*) FROM tool_calls WHERE $tc_pred) = ${want[tool_calls]}
  AND (SELECT count(*) FROM api_calls WHERE session_id=$id) = ${want[api_calls]}
  AND (SELECT count(*) FROM session_events WHERE session_id=$id) = ${want[session_events]});
DELETE FROM tool_calls WHERE $tc_pred;
SELECT changes();
DELETE FROM api_calls WHERE session_id=$id;
SELECT changes();
DELETE FROM session_events WHERE session_id=$id;
SELECT changes();
DELETE FROM messages WHERE session_id=$id;
SELECT changes();
DELETE FROM sessions WHERE id=$id;
SELECT changes();
$fail_sql
COMMIT;
SQL

  if (( rc != 0 )); then
    if grep -q 'counts_match' "$err"; then
      rm -f -- "$backup"
      printf 'Error: session %s changed during backup; nothing deleted, backup removed.\n' "$id" >&2
    else
      printf 'Error: delete failed, rolled back, nothing deleted (backup kept: %s): %s\n' \
        "$backup" "$(head -c 500 "$err" | tr '\n' ' ')" >&2
    fi
    exit "$EX_FAIL"
  fi

  local -a order=(tool_calls api_calls session_events messages sessions)
  while IFS= read -r line; do
    [[ $line =~ ^[0-9]+$ ]] || continue
    (( i < ${#order[@]} )) || break
    DELETED[${order[i]}]=$line; i=$((i+1))
  done < "$out"
  if (( i != ${#order[@]} )); then
    printf 'Error: could not read deleted row counts (delete committed; backup: %s)\n' "$backup" >&2
    exit "$EX_FAIL"
  fi
}

# remove_session_dir ID: remove sessions/<id>/ after the commit (Req 6.3).
# rm -rf runs only on "<resolved SESSIONS_DIR>/<numeric id>" and only when that
# is a real directory (not a symlink) directly under SESSIONS_DIR. A symlink at
# that name is unlinked itself, never followed. Returns 1 with a warning on
# failure; a missing directory is fine.
remove_session_dir() {  # $1 = validated id
  local id=$1 base target
  [[ $id =~ ^[1-9][0-9]*$ ]] || { printf 'Warning: bad session id, directory not removed\n' >&2; return 1; }
  base=$(realpath -m -- "$SESSIONS_DIR") \
    || { printf 'Warning: cannot resolve sessions directory: %s\n' "$SESSIONS_DIR" >&2; return 1; }
  target="${base%/}/$id"
  if [[ -L $target ]]; then
    rm -f -- "$target" \
      || { printf 'Warning: could not remove symlink %s\n' "$target" >&2; return 1; }
    return 0
  fi
  [[ -e $target ]] || return 0
  [[ -d $target && $(dirname -- "$target") == "$base" ]] \
    || { printf 'Warning: not removing %s: not a directory directly under %s\n' "$target" "$base" >&2
         return 1; }
  rm -rf -- "$target" && [[ ! -e $target ]] \
    || { printf 'Warning: could not remove session directory %s\n' "$target" >&2; return 1; }
}

# report_deletion BACKUP: print per-table deleted counts, the backup path and
# the restore hint (Req 6.5, 6.7, 8.2).
report_deletion() {  # $1 = backup file
  local t
  printf 'Deleted rows:\n'
  for t in sessions messages tool_calls api_calls session_events; do
    printf '  %-15s %s\n' "$t:" "${DELETED[$t]:-0}"
  done
  printf 'Backup: %s\n' "$1"
  printf 'To restore: delete-session.sh --restore %q\n' "$1"
}

# fk_check: PRAGMA foreign_key_check; any output row is a violation (Req 6.6).
# Returns 1 with a warning on stderr (or if the check itself fails).
fk_check() {
  local v
  v=$(q "PRAGMA foreign_key_check;") \
    || { printf 'Warning: foreign key check could not run\n' >&2; return 1; }
  if [[ -n $v ]]; then
    printf 'Warning: foreign key violations after delete:\n%s\n' "$v" >&2
    return 1
  fi
}

# die_restore CODE MSG: print an error and exit with CODE.
die_restore() {  # $1 = exit code, $2 = message
  printf 'Error: restore: %s\n' "$2" >&2
  exit "$1"
}

# validate_restore_file FILE: jq structure check (format 1, five table arrays,
# files array of {path,b64}); every path must be relative, free of control
# characters, empty/"."/".." components, and unique. Row ownership is checked
# so a backup cannot write rows into another session. Prints the session id.
validate_restore_file() {  # $1 = file ; prints id
  local file=$1 id
  [[ -f $file && -r $file ]] || die_restore "$EX_INVALID" "cannot read backup file: $file"
  jq -e . "$file" >/dev/null 2>&1 || die_restore "$EX_INVALID" "not valid JSON: $file"
  jq -e '
      .format == 1
      and (.session_id | type == "number" and . == floor and . >= 1)
      and (.tables | type == "object")
      and ([.tables.sessions, .tables.messages, .tables.tool_calls,
            .tables.api_calls, .tables.session_events]
           | all(type == "array" and all(type == "object")))
      and (.files | type == "array")
      and (.files | all(type == "object"
             and (.path | type == "string")
             and (.b64 | type == "string")
             and ((.b64 | @base64d | type) == "string")))' \
    "$file" >/dev/null 2>&1 \
    || die_restore "$EX_INVALID" "unsupported format or invalid structure: $file"
  # Path safety (Req 4.7): relative, no .., no control chars, no duplicates.
  jq -e '
      (.files | map(.path)) as $p
      | ($p | all(length > 0
                  and (startswith("/") | not)
                  and (explode | all(. > 31 and . != 127))
                  and (split("/") | all(. != "" and . != "." and . != ".."))))
        and (($p | unique | length) == ($p | length))' \
    "$file" >/dev/null 2>&1 \
    || die_restore "$EX_INVALID" "unsafe or duplicate file path in backup (absolute, '..', empty component or control character)"
  id=$(jq -r '.session_id' "$file") || die_restore "$EX_INVALID" "cannot read session id"
  [[ $id =~ ^[1-9][0-9]*$ ]] || die_restore "$EX_INVALID" "bad session id in backup: $id"
  if jq -e '.orphan == true' "$file" >/dev/null 2>&1; then
    jq -e '[.tables[] | length] | all(. == 0)' "$file" >/dev/null 2>&1 \
      || die_restore "$EX_INVALID" "orphan backup has table rows"
  else
    jq -e --argjson id "$id" '
        (.tables.sessions | length == 1 and .[0].id == $id)
        and (.tables.messages | all(.session_id == $id))
        and (.tables.api_calls | all(.session_id == $id))
        and (.tables.session_events | all(.session_id == $id))
        and ((.tables.messages | map(.id)) as $m
             | .tables.tool_calls | all(.session_id == $id
                                        or ((.message_id // null) as $x
                                            | $x != null and ($m | index($x)) != null)))' \
      "$file" >/dev/null 2>&1 \
      || die_restore "$EX_INVALID" "rows do not all belong to session $id"
  fi
  printf '%s' "$id"
}

# stage_restore_files FILE STAGE: decode every files entry under STAGE. Each
# destination is re-checked to resolve inside STAGE (defence in depth on top
# of the jq path validation). Dirs 0700, files 0600 (umask 077).
stage_restore_files() {  # $1 = backup, $2 = stage dir (exists)
  local file=$1 stage=$2 n i rel dest real stage_real b64f
  stage_real=$(realpath -- "$stage") || return 1
  n=$(jq '.files | length' "$file") || return 1
  make_temp_var b64f || return 1
  for (( i = 0; i < n; i++ )); do
    rel=$(jq -j --argjson i "$i" '.files[$i].path' "$file"; printf x) || return 1
    rel=${rel%x}
    dest="$stage_real/$rel"
    real=$(realpath -m -- "$dest") || return 1
    path_within "$real" "$stage_real" && [[ $real != "$stage_real" ]] \
      || die_restore "$EX_INVALID" "path escapes session directory: $rel"
    mkdir -p -m 700 -- "$(dirname -- "$dest")" || return 1
    jq -j --argjson i "$i" '.files[$i].b64' "$file" > "$b64f" || return 1
    base64 -d -- "$b64f" > "$dest" || return 1
    chmod 600 -- "$dest" || return 1
  done
}

# restore_sql FILE ID: print the single-transaction SQL. Row data is read with
# json_each from per-table temp files (readfile), columns come from the backup
# keys but only if they exist in PRAGMA table_info; no value is ever spliced
# into the SQL text. A guard row aborts if the id appeared meanwhile.
restore_sql() {  # $1 = backup, $2 = id ; prints SQL ; temp files registered
  local file=$1 id=$2 t c known keys cols sel rf
  printf '.bail on\nBEGIN IMMEDIATE;\n'
  printf 'CREATE TEMP TABLE ds_guard (id_free INTEGER CHECK (id_free = 1));\n'
  printf 'INSERT INTO ds_guard VALUES ((SELECT count(*) FROM sessions WHERE id=%s) = 0);\n' "$id"
  for t in sessions messages tool_calls api_calls session_events; do
    [[ $(jq --arg t "$t" '.tables[$t] | length' "$file") -gt 0 ]] || continue
    known=$(q "SELECT name FROM pragma_table_info('$t');") \
      || die_restore "$EX_FAIL" "cannot read schema of $t"
    keys=$(jq -r --arg t "$t" '[.tables[$t][] | keys[]] | unique | .[]' "$file") \
      || die_restore "$EX_FAIL" "cannot read columns of $t"
    cols="" sel=""
    while IFS= read -r c; do
      [[ -n $c ]] || continue
      [[ $c =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] \
        && grep -qxF -- "$c" <<<"$known" \
        || die_restore "$EX_INVALID" "unknown column '$c' for table $t"
      cols+="${cols:+, }\"$c\""
      sel+="${sel:+, }json_extract(j.value, '\$.$c')"
    done <<<"$keys"
    make_temp_var rf || die_restore "$EX_FAIL" "cannot create temp file"
    jq -c --arg t "$t" '.tables[$t]' "$file" > "$rf" \
      || die_restore "$EX_FAIL" "cannot extract rows of $t"
    printf "INSERT INTO %s (%s) SELECT %s FROM json_each(CAST(readfile('%s') AS TEXT)) AS j ORDER BY j.key;\n" \
      "$t" "$cols" "$sel" "${rf//\'/\'\'}"
    printf 'SELECT changes();\n'
  done
  printf 'COMMIT;\n'
}

# restore_backup FILE: re-insert a session from a backup (Req 8.1, 8.3).
# Refuses (exit 1) when the id already exists in the database or the session
# directory already exists; never overwrites. Files are decoded into a staging
# dir first, the DB rows go in one transaction, then the staging dir is renamed
# to sessions/<id>. Orphan backups restore files only.
restore_backup() {  # $1 = backup file
  local file=$1 id orphan=0 n base target out err rc=0 line i=0 sql t
  local -a order=()
  local -A got=()
  id=$(validate_restore_file "$file") || exit $?
  jq -e '.orphan == true' "$file" >/dev/null 2>&1 && orphan=1
  check_db
  n=$(q "SELECT count(*) FROM sessions WHERE id=$id;") \
    || die_restore "$EX_FAIL" "cannot read database: $DB"
  [[ $n == 0 ]] || die_restore "$EX_INVALID" "session $id already exists in $DB; refusing to overwrite"
  umask 077
  mkdir -p -m 700 -- "$SESSIONS_DIR" || die_restore "$EX_FAIL" "cannot create $SESSIONS_DIR"
  base=$(realpath -- "$SESSIONS_DIR") || die_restore "$EX_FAIL" "cannot resolve $SESSIONS_DIR"
  target="$base/$id"
  if [[ -e $target || -L $target ]]; then
    die_restore "$EX_INVALID" "session directory already exists: $target; refusing to overwrite"
  fi
  RESTORE_STAGE=$(mktemp -d -- "$base/.ds-restore.XXXXXX") \
    || die_restore "$EX_FAIL" "cannot create staging directory in $base"
  stage_restore_files "$file" "$RESTORE_STAGE" \
    || die_restore "$EX_FAIL" "cannot write session files"

  if (( ! orphan )); then
    make_temp_var out || die_restore "$EX_FAIL" "cannot create temp file"
    make_temp_var err || die_restore "$EX_FAIL" "cannot create temp file"
    # Not a $(...) or pipe: restore_sql registers temp files for the trap.
    make_temp_var sql || die_restore "$EX_FAIL" "cannot create temp file"
    restore_sql "$file" "$id" > "$sql"
    q < "$sql" > "$out" 2> "$err" || rc=$?
    if (( rc != 0 )); then
      die_restore "$EX_FAIL" "database insert failed, rolled back, nothing restored: $(head -c 500 "$err" | tr '\n' ' ')"
    fi
    for t in sessions messages tool_calls api_calls session_events; do
      [[ $(jq --arg t "$t" '.tables[$t] | length' "$file") -gt 0 ]] && order+=("$t")
    done
    while IFS= read -r line; do
      [[ $line =~ ^[0-9]+$ ]] || continue
      (( i < ${#order[@]} )) || break
      got[${order[i]}]=$line; i=$((i+1))
    done < "$out"
  fi

  # Rows are committed; put the files in place. -T/-n style: target is absent.
  [[ ! -e $target && ! -L $target ]] \
    || die_restore "$EX_FAIL" "session directory appeared during restore: $target (rows were restored)"
  mv -T -- "$RESTORE_STAGE" "$target" \
    || die_restore "$EX_FAIL" "cannot move files into $target (rows were restored)"
  RESTORE_STAGE=""
  chmod 700 -- "$target" 2>/dev/null || true

  printf 'Restored session %s from %s\n' "$id" "$file"
  if (( orphan )); then
    printf '  (orphan backup: files only, no database rows)\n'
  else
    printf 'Restored rows:\n'
    for t in sessions messages tool_calls api_calls session_events; do
      printf '  %-15s %s\n' "$t:" "${got[$t]:-0}"
    done
  fi
  printf 'Files restored: %s\n' "$(jq '.files | length' "$file")"
  printf 'Session dir:    %s\n' "$target"
}

# list_orphans: print one numeric directory name per line (sorted) for every
# real directory directly under SESSIONS_DIR whose name is a positive integer
# with no sessions.id row (Req 10.1, 10.6). Non-numeric names, files and
# symlinks are ignored. A DB read error is fatal: never guess an id is absent.
list_orphans() {
  local base p name n
  base=$(realpath -m -- "$SESSIONS_DIR") || return 1
  [[ -d $base ]] || return 0
  for p in "$base"/*; do
    [[ -d $p && ! -L $p ]] || continue
    name=${p##*/}
    [[ $name =~ ^[1-9][0-9]*$ ]] || continue
    n=$(q "SELECT count(*) FROM sessions WHERE id=$name;") \
      || { printf 'Error: cannot read database: %s\n' "$DB" >&2; return 1; }
    [[ $n == 0 ]] && printf '%s\n' "$name"
  done | sort -n
}

# confirm_orphans COUNT: typed confirmation for a multi-id action (Req 10.3,
# Req 3): the user types the word "delete" or the number of directories.
# --yes skips it; no tty without --yes exits 3. Writes nothing.
confirm_orphans() {  # $1 = orphan count
  local n=$1 ans=""
  (( ASSUME_YES )) && return 0
  if [[ ! -t 0 ]]; then
    printf 'cancelled: stdin is not a terminal; use --yes to clean up non-interactively\n' >&2
    exit "$EX_CANCEL"
  fi
  if (( n > 0 )); then
    printf 'Type "delete" or the number of directories (%s) to confirm: ' "$n" >&2
  else
    printf 'Type "delete" to confirm: ' >&2
  fi
  IFS= read -r ans || ans=""
  if [[ $ans == delete ]] || { (( n > 0 )) && [[ $ans == "$n" ]]; }; then
    return 0
  fi
  printf 'cancelled\n' >&2
  exit "$EX_CANCEL"
}

# backup_orphan ID DIR: export + verify one orphan backup in a subshell so a
# failure (the helpers exit 2) only ends this directory (Req 10.4). The
# subshell gets its own EXIT trap so its temp files are removed. Prints the
# backup path on success.
backup_orphan() {  # $1 = id, $2 = dir
  (
    trap cleanup EXIT
    export_backup "$1" "$2" 1
    verify_backup "$BACKUP_PATH" "$1" "$2" 1
    printf '%s' "$BACKUP_PATH"
  )
}

# clean_orphans: Req 10. Each orphan: backup -> verify -> re-check
# that the id is still absent from the DB -> remove. A failure keeps that
# directory and continues; exit 2 at the end if anything failed.
clean_orphans() {
  local -a orphans=()
  local id dir nfiles size bp rc=0 failed=0 written=0 removed=0 kept=0
  mapfile -t orphans < <(list_orphans)
  [[ ${#orphans[@]} -eq 0 || -n ${orphans[0]} ]] || orphans=()

  printf 'Orphan session directories (no row in sessions): %s\n' "${#orphans[@]}"
  for id in "${orphans[@]}"; do
    dir="${SESSIONS_DIR%/}/$id"
    # Unreadable entries must not abort the listing; the backup step will
    # fail and keep that directory (Req 10.4).
    nfiles=$(find "$dir" -type f 2>/dev/null | wc -l || true)
    size=$(du -sb -- "$dir" 2>/dev/null | cut -f1 || true)
    printf '  %-8s %s files, %s bytes  %s\n' "$id" "$nfiles" "$size" "$dir"
  done
  if (( DRY_RUN )); then
    exit "$EX_OK"   # Req 10.2: nothing written or removed
  fi
  if (( ${#orphans[@]} == 0 )); then
    printf 'Nothing to clean.\n'
    exit "$EX_OK"
  fi

  confirm_orphans "${#orphans[@]}"

  for id in "${orphans[@]}"; do
    dir="${SESSIONS_DIR%/}/$id"
    set +e
    bp=$(backup_orphan "$id" "$dir")
    rc=$?
    set -e
    if (( rc != 0 )); then
      printf 'Error: backup of orphan %s failed; directory kept: %s\n' "$id" "$dir" >&2
      kept=$((kept + 1)); failed=1
      continue
    fi
    written=$((written + 1))
    printf 'Backup written: %s\n' "$bp"
    # Req 10.6: a session row may have appeared since the listing.
    if [[ $(q "SELECT count(*) FROM sessions WHERE id=$id;") != 0 ]]; then
      printf 'Error: session %s now exists in the database; directory kept: %s\n' "$id" "$dir" >&2
      kept=$((kept + 1)); failed=1
      continue
    fi
    if remove_session_dir "$id"; then
      removed=$((removed + 1))
    else
      kept=$((kept + 1)); failed=1
    fi
  done

  printf 'Report: backups written %s, directories removed %s, directories kept %s\n' \
    "$written" "$removed" "$kept"
  (( failed )) && exit "$EX_FAIL"
  exit "$EX_OK"
}

main() {
  parse_args "$@"
  if [[ $MODE == clean-orphans ]]; then
    check_db
  fi
  if [[ $MODE == delete ]]; then
    validate_id "$SESSION_ID"
    check_db
    check_session "$SESSION_ID"
  fi
  if [[ $MODE == delete || $MODE == clean-orphans ]]; then
    check_backup_dir
  fi
  if [[ $MODE == delete ]]; then
    summary "$SESSION_ID"
    if (( DRY_RUN )); then
      exit "$EX_OK"   # Req 2.3: before any prompt, backup or write
    fi
  fi
  if [[ $MODE == delete ]]; then
    confirm "$SESSION_ID"
    export_backup "$SESSION_ID" "$SESSION_PATH" 0
    # Test hook (needs DS_TEST_MODE=1): DS_TEST_CORRUPT_BACKUP=1 truncates the
    # backup to simulate a bad write so the verify-failure path can be run.
    if test_hook DS_TEST_CORRUPT_BACKUP; then
      head -c 20 -- "$BACKUP_PATH" > "$BACKUP_PATH.cut" && mv -f -- "$BACKUP_PATH.cut" "$BACKUP_PATH"
    fi
    verify_backup "$BACKUP_PATH" "$SESSION_ID" "$SESSION_PATH" 0
    printf 'Backup written: %s\n' "$BACKUP_PATH"
    delete_session "$SESSION_ID" "$BACKUP_PATH"
    local rc=0
    remove_session_dir "$SESSION_ID" || rc=$EX_FAIL
    fk_check || rc=$EX_FAIL
    report_deletion "$BACKUP_PATH"
    exit "$rc"
  fi
  if [[ $MODE == restore ]]; then
    restore_backup "$RESTORE_FILE"
    exit "$EX_OK"
  fi
  clean_orphans
}

main "$@"
