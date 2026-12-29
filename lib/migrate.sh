# shellcheck shell=bash
# migrate.sh — one-time schema migration: add AUTOINCREMENT to the id column
# of the five tables so deleted ids are never reused (spec delete-session,
# Requirement 11). Called by db_init BEFORE schema.sql is applied.
#
# Safety: (1) VACUUM INTO writes a WAL-safe copy of the DB to the backup
# directory first (0700 dir, 0600 file, outside repo and workspace);
# (2) the rebuild runs in ONE transaction with `.bail on`, guarded by row-count
# and foreign_key_check assertions, so any failure rolls back and leaves the
# DB unchanged; (3) a migrated DB has AUTOINCREMENT in sqlite_master, so the
# second run finds nothing to do.

MIGRATE_TABLES=(sessions messages tool_calls api_calls session_events)

# migrate_backup_dir: print the resolved backup dir (rc 0) or a reason (rc 1).
# MH_BACKUP_DIR overrides; else ${XDG_DATA_HOME:-$HOME/.local/share}/mini-harness-backups
migrate_backup_dir() {
  local d=${MH_BACKUP_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mini-harness-backups}
  local rp root ws
  [[ -n $d ]] || { printf 'backup directory is empty'; return 1; }
  rp=$(realpath -m -- "$d") || { printf 'cannot resolve backup directory'; return 1; }
  root=$(realpath -m -- "$ROOT")
  ws=${WORKSPACE:+$(realpath -m -- "$WORKSPACE")}
  local b
  for b in "$root" "$ws"; do
    [[ -n $b ]] || continue
    if [[ $rp == "$b" || $rp == "${b%/}"/* ]]; then
      printf 'backup directory must be outside the repository and workspace: %s' "$rp"
      return 1
    fi
  done
  printf '%s' "$rp"
}

# migrate_pending: print the tables (one per line) that exist without AUTOINCREMENT.
migrate_pending() {
  local t sql
  for t in "${MIGRATE_TABLES[@]}"; do
    sql=$(sqlite3 "$DB" "SELECT sql FROM sqlite_master WHERE type='table' AND name='$t';")
    [[ -n $sql ]] || continue
    [[ ${sql^^} == *AUTOINCREMENT* ]] || printf '%s\n' "$t"
  done
}

# migrate_autoincrement: returns 0 when nothing to do or migrated; 1 on failure
# (DB unchanged, reason logged).
migrate_autoincrement() {
  [[ -s $DB ]] || return 0
  local -a pending
  mapfile -t pending < <(migrate_pending)
  (( ${#pending[@]} )) || return 0
  [[ -n ${pending[0]} ]] || return 0

  local bdir bfile
  if ! bdir=$(migrate_backup_dir); then log "migration aborted: $bdir"; return 1; fi
  ( umask 077; mkdir -p -m 700 -- "$bdir" ) \
    || { log "migration aborted: cannot create $bdir"; return 1; }
  bfile=$bdir/mini-harness-pre-autoincrement-$(date +%Y%m%d-%H%M%S)-$$.db
  local n=0   # never overwrite (or delete) an earlier backup
  while [[ -e $bfile ]]; do n=$(( n + 1 )); bfile=${bfile%.db}.$n.db; done
  if ! ( umask 077; sqlite3 "$DB" "VACUUM INTO '${bfile//\'/\'\'}';" ) >/dev/null 2>&1; then
    rm -f -- "$bfile"
    log "migration aborted: cannot write backup $bfile"; return 1
  fi
  chmod 600 -- "$bfile" || true

  # target definitions come from schema.sql itself (single source of truth)
  local script t oldcols newcols cols def fkn
  local err ref rc=0
  script=$(mktemp); err=$(mktemp); ref=$(mktemp)
  sqlite3 "$ref" < "$ROOT/schema.sql" >/dev/null   # reference schema
  fkn=$(sqlite3 "$DB" "SELECT count(*) FROM pragma_foreign_key_check;")
  {
    printf '.bail on\nPRAGMA foreign_keys=OFF;\nBEGIN IMMEDIATE;\n'
    printf 'CREATE TEMP TABLE mig_guard(ok INTEGER CHECK(ok=1));\n'
    if [[ $(sqlite3 "$DB" "SELECT count(*) FROM sqlite_master WHERE name='sqlite_sequence';") == 1 ]]; then
      printf 'CREATE TEMP TABLE mig_seq AS SELECT name, seq FROM sqlite_sequence;\n'
    else
      printf 'CREATE TEMP TABLE mig_seq(name TEXT, seq INTEGER);\n'
    fi
    for t in "${pending[@]}"; do
      def=$(sqlite3 "$ref" \
              "SELECT sql FROM sqlite_master WHERE type='table' AND name='$t';" 2>/dev/null) || { rm -f "$script" "$err" "$ref"; return 1; }
      def=${def/"CREATE TABLE $t "/"CREATE TABLE ${t}_new "}
      oldcols=$(sqlite3 "$DB" "SELECT name FROM pragma_table_info('$t');")
      newcols=$(sqlite3 "$ref" "SELECT name FROM pragma_table_info('$t');" 2>/dev/null)
      cols=$(comm -12 <(sort <<<"$oldcols") <(sort <<<"$newcols") | paste -sd, -)
      printf '%s;\n' "$def"
      printf 'INSERT INTO %s_new(%s) SELECT %s FROM %s;\n' "$t" "$cols" "$cols" "$t"
      printf 'INSERT INTO mig_guard VALUES((SELECT count(*) FROM %s_new) = (SELECT count(*) FROM %s));\n' "$t" "$t"
      printf 'DROP TABLE %s;\nALTER TABLE %s_new RENAME TO %s;\n' "$t" "$t" "$t"
      # sequence = max(max id, previous sequence)
      printf "UPDATE sqlite_sequence SET seq = max(seq, coalesce((SELECT seq FROM mig_seq WHERE name='%s'),0)) WHERE name='%s';\n" "$t" "$t"
      printf "INSERT INTO sqlite_sequence(name, seq) SELECT '%s', seq FROM mig_seq WHERE name='%s' AND NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name='%s');\n" "$t" "$t" "$t"
    done
    printf 'INSERT INTO mig_guard VALUES((SELECT count(*) FROM pragma_foreign_key_check) <= %s);\n' "$fkn"
    printf 'COMMIT;\n'
  } > "$script"
  sqlite3 "$DB" < "$script" >/dev/null 2>"$err" || rc=$?
  if (( rc )); then
    log "migration failed, database unchanged: $(head -c 300 "$err")"
    log "pre-migration backup kept at $bfile"
    rm -f "$script" "$err" "$ref"
    return 1
  fi
  rm -f "$script" "$err" "$ref"
  log "database migrated to AUTOINCREMENT ids (tables: ${pending[*]}); backup: $bfile"
}
