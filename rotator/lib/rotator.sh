# rotator.sh — sourced helpers for the Qwen free model rotator.
# Source this file; do not execute it. The caller sets `set -euo pipefail`
# and IFS=$'\n\t'. Requires bash, jq, sqlite3, curl.

ROT_HOME=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

rot_die() { printf 'rotator: %s\n' "$*" >&2; exit 1; }

# --- logging -----------------------------------------------------------

rot_log() { # $* = message ; timestamped, to stderr and ROTATOR_LOG
  local msg="$*" line
  # Never print the key, even if a caller interpolates it by mistake.
  [[ -z ${QWEN_API_KEY:-} ]] || msg=${msg//"$QWEN_API_KEY"/'***'}
  line=$(printf '%s %s' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$msg")
  printf '%s\n' "$line" >&2
  if [[ -n ${ROTATOR_LOG:-} ]]; then
    printf '%s\n' "$line" >> "$ROTATOR_LOG" 2>/dev/null || true  # best effort
  fi
}

# --- configuration -----------------------------------------------------

# Known keys and defaults. Only these are read from rotator.env.
rot_default() { # $1 = key ; prints its default
  case $1 in
    ROTATOR_UPSTREAM) printf '%s' 'https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1';;
    ROTATOR_PORT)     printf '%s' '8099';;
    ROTATOR_DB)       printf '%s' "$ROT_HOME/rotator.db";;
    ROTATOR_CONTINUE) printf '%s' 'continue';;
    ROTATOR_TIMEOUT)  printf '%s' '120';;
    ROTATOR_LOG)      printf '%s' "$ROT_HOME/rotator.log";;
    *)                printf '%s' '';;
  esac
}

rot_load_config() { # [$1 = nokey] reads $ROTATOR_ENV (default rotator/rotator.env); dies without key unless "nokey"
  local file=${ROTATOR_ENV:-$ROT_HOME/rotator.env} k v line need_key=1
  [[ ${1-} == nokey ]] && need_key=0
  local -a keys=(QWEN_API_KEY ROTATOR_UPSTREAM ROTATOR_PORT ROTATOR_DB
                 ROTATOR_CONTINUE ROTATOR_TIMEOUT ROTATOR_LOG)
  if [[ -f $file ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      line=${line%$'\r'}
      [[ $line =~ ^[[:space:]]*([A-Z_]+)=(.*)$ ]] || continue   # skips comments
      k=${BASH_REMATCH[1]} v=${BASH_REMATCH[2]}
      if (( ${#v} >= 2 )) && [[ $v == \"*\" || $v == \'*\' ]]; then v=${v:1:${#v}-2}; fi
      # whitelist (not "${keys[*]}": IFS has no space here)
      case $k in QWEN_API_KEY|ROTATOR_UPSTREAM|ROTATOR_PORT|ROTATOR_DB|ROTATOR_CONTINUE|ROTATOR_TIMEOUT|ROTATOR_LOG) ;; *) continue;; esac
      [[ -n ${!k:-} ]] && continue                               # shell wins
      printf -v "$k" '%s' "$v"
    done < "$file"
  fi
  for k in "${keys[@]:1}"; do
    [[ -n ${!k:-} ]] || printf -v "$k" '%s' "$(rot_default "$k")"
  done
  (( ! need_key )) || [[ -n ${QWEN_API_KEY:-} ]] || rot_die "QWEN_API_KEY is not set (put it in $file or export it)"
  export QWEN_API_KEY "${keys[@]:1}"
}

# --- database ----------------------------------------------------------

rot_db_init() { # creates the schema if the DB file is missing; migrates older DBs
  local has
  if [[ ! -f $ROTATOR_DB ]]; then
    mkdir -p -- "$(dirname -- "$ROTATOR_DB")"
    sqlite3 "$ROTATOR_DB" < "$ROT_HOME/schema.sql" >/dev/null \
      || rot_die "cannot create database $ROTATOR_DB"
    return 0
  fi
  # Migration (Requirement 9.9): add expires_on to a pre-expiry DB. Rows and
  # exhausted flags are untouched; ADD COLUMN leaves existing rows NULL.
  has=$(rot_sql "SELECT count(*) FROM pragma_table_info('models') WHERE name='expires_on';") \
    || rot_die "cannot read database $ROTATOR_DB"
  [[ $has == 0 ]] || return 0
  # A concurrent process may add the column first; re-check before failing.
  rot_sql "ALTER TABLE models ADD COLUMN expires_on TEXT;" 2>/dev/null || {
    has=$(rot_sql "SELECT count(*) FROM pragma_table_info('models') WHERE name='expires_on';")
    [[ $has != 0 ]] || rot_die "cannot migrate database $ROTATOR_DB"
  }
}

# --- validators --------------------------------------------------------

rot_valid_type() { # $1 = type ; rc 0 only for the five known types
  case ${1-} in text|code|image|video|multimodal) return 0;; *) return 1;; esac
}

rot_valid_id() { # $1 = model id ; guards every SQL use of an id
  [[ ${1-} =~ ^[A-Za-z0-9._:/-]+$ ]]
}

# --- selection and marking ---------------------------------------------

rot_sql() { # $1 = SQL (built only from validated values) ; 5s busy timeout
  sqlite3 -cmd '.timeout 5000' "$ROTATOR_DB" "$1"
}

# One place for the expiry rule (Requirement 9.2): usable through the end of
# expires_on, UTC (SQLite date('now') is UTC). No column write ever happens
# because of expiry (9.11).
rot_eligible_clause() { printf '%s' "(expires_on IS NULL OR expires_on >= date('now'))"; }
rot_expired_clause()  { printf '%s' "(expires_on IS NOT NULL AND expires_on < date('now'))"; }

rot_select() { # $1 = type ; prints best non-exhausted id, rc 1 if none
  local id
  rot_valid_type "${1-}" || return 1
  id=$(rot_sql "SELECT model_id FROM models WHERE model_type='$1' AND exhausted=0 AND $(rot_eligible_clause) ORDER BY priority LIMIT 1;") || return 1
  [[ -n $id ]] || return 1
  printf '%s' "$id"
}

rot_mark() { # $1 = id ; flags the model as quota-exhausted
  rot_valid_id "${1-}" || return 1
  rot_sql "UPDATE models SET exhausted=1, exhausted_at=datetime('now') WHERE model_id='$1';"
}

rot_count() { # [$1 = type] ; prints the number of rows (of that type, if given)
  if [[ -n ${1-} ]]; then
    rot_valid_type "$1" || return 1
    rot_sql "SELECT count(*) FROM models WHERE model_type='$1' AND $(rot_eligible_clause);"
  else
    rot_sql "SELECT count(*) FROM models WHERE $(rot_eligible_clause);"
  fi
}

# --- upstream response handling ----------------------------------------

rot_is_quota() { # $1 = http status, $2 = body file ; rc 0 only for a quota error
  [[ ${1-} =~ ^4[0-9][0-9]$ && -f ${2-} ]] || return 1
  grep -qF -- 'The free quota has been exhausted' "$2"
}

rot_rewrite() { # $1 = body json, $2 = model id, $3 = cont (0|1) ; prints new body
  jq -c --arg id "$2" --arg c "${ROTATOR_CONTINUE:-continue}" --argjson cont "${3:-0}" \
    'del(.model_type) | .model=$id
     | if $cont==1 then .messages += [{"role":"user","content":$c}] else . end' <<<"$1"
}

rot_error_json() { # $1 = message, $2 = code ; OpenAI-shaped error object
  jq -nc --arg m "$1" --arg c "$2" \
    '{"error":{"message":$m,"type":"rotator_error","param":null,"code":$c}}'
}
