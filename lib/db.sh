# shellcheck shell=bash
# db.sh — schema init, session/message helpers, context rebuild + trimmer.

source "$ROOT/lib/migrate.sh"   # one-time AUTOINCREMENT migration

db_init() {
  [[ -f $DB ]] || : > "$DB"
  migrate_autoincrement || die "database migration failed; database left unchanged (see log above)"
  sqlite3 "$DB" < "$ROOT/schema.sql" > /dev/null
}

# SQL string literal with correct '' escaping (SQLite has no other
# string-literal escapes, so this is injection-safe).
sql_str() { printf "'%s'" "${1//\'/\'\'}"; }

session_new() { # $1 = title (optional); sets SID
  local title=${1:-}
  title=${title:0:44}
  SID=$(sqlite3 "$DB" "INSERT INTO sessions(title, cwd,
                                            current_profile, current_model, current_base_url)
                       VALUES($(sql_str "$title"), $(sql_str "$PWD"),
                              $(sql_str "$PROFILE"), $(sql_str "$MODEL"),
                              $(sql_str "$BASE_URL"));
                       SELECT last_insert_rowid();")
  sqlite3 "$DB" "INSERT INTO session_events(session_id, kind, detail_json)
                 VALUES($SID, 'session_start',
                        json_object('profile', $(sql_str "$PROFILE"),
                                    'model',    $(sql_str "$MODEL")));"
}

session_load() { # $1 = numeric id; restores SID and the session's profile
  [[ $1 =~ ^[0-9]+$ ]] || die "bad session id: $1"
  local row
  row=$(sqlite3 -separator '|' "$DB" \
    "SELECT id, coalesce(current_profile,'') FROM sessions WHERE id=$1;")
  if [[ -z $row ]]; then die "no such session: $1"; fi
  SID=$1
  local sp
  IFS='|' read -r _ sp <<<"$row"
  if [[ -n $sp && $sp != "$PROFILE" ]]; then
    if profile_valid "$sp"; then
      apply_profile "$sp"
      log "resumed session $SID on profile $PROFILE (model $MODEL)"
    else
      log "warning: session profile '$sp' is not in .env; staying on $PROFILE"
    fi
  fi
}

sessions_list() { # newest 20: id <TAB> title <TAB> turns <TAB> profile
  sqlite3 -separator $'\t' "$DB" \
    "SELECT s.id,
            coalesce(nullif(substr(replace(coalesce(s.title,''), char(10), ' '),1,44),''),'untitled'),
            (SELECT count(*) FROM messages m WHERE m.session_id = s.id) || ' turns',
            coalesce(s.current_profile,'-')
     FROM sessions s ORDER BY s.id DESC LIMIT 20;"
}

msg_add() { # $1=sid $2=role $3=content $4=model $5=thinking; prints new row id
  sqlite3 "$DB" "INSERT INTO messages(session_id, role, content, thinking, model)
                 VALUES($1, $(sql_str "$2"), $(sql_str "$3"),
                        $(sql_str "$5"), $(sql_str "$4"));
                 SELECT last_insert_rowid();"
}

msg_delete() { # $1 = numeric message id; rolls back an unanswered user turn
  [[ $1 =~ ^[0-9]+$ ]] || return 1
  sqlite3 "$DB" "DELETE FROM messages WHERE id=$1;"
}

tool_call_start() { # $1=sid $2=message_id $3=name $4=args_json $5=approved(0|1)
                   # logged BEFORE execution: a crash mid-tool still leaves
                   # an audit row saying what was about to run. Prints row id.
  sqlite3 "$DB" "INSERT INTO tool_calls(session_id, message_id, name,
                            args_json, approved)
                 VALUES($1, ${2:-NULL}, $(sql_str "$3"), $(sql_str "$4"), $5);
                 SELECT last_insert_rowid();"
}

tool_call_finish() { # $1=row id $2=result $3=exit_code $4=duration_ms
                     # exit_code may be the literal NULL (denied, never ran)
  sqlite3 "$DB" "UPDATE tool_calls SET result=$(sql_str "$2"),
                   exit_code=$3, duration_ms=$4 WHERE id=$1;"
}

# --- the core mechanism: rebuild the outbound message array from SQLite --
build_context_json() { # $1 = sid; prints a trimmed [{role,content}] array
  local sid=$1 rows arr
  [[ $sid =~ ^[0-9]+$ ]] || die "bad session id: $sid"
  rows=$(sqlite3 -json "$DB" \
    "SELECT role, content FROM messages WHERE session_id=$sid ORDER BY id;")
  if [[ -z $rows ]]; then printf '[]'; return 0; fi
  arr=$(printf '%s' "$rows" | jq -c 'map({role, content})')

  # Trim against the CURRENT profile's context limit. Runs on every
  # rebuild so a mid-session switch to a smaller model re-trims at once.
  local limit=${CONTEXT_LIMIT:-32768}
  local budget=$(( limit * 3 ))    # ~4 chars/token, headroom for system+reply
  local n start sz
  n=$(jq 'length' <<<"$arr")
  start=$n
  while (( start > 0 )); do
    sz=$(jq -r ".[$(( start - 1 ))].content | length" <<<"$arr")
    budget=$(( budget - sz - 8 ))
    # Always keep at least the latest message (start < n) so an oversized
    # current turn (e.g. with @file attachments on a small-context model)
    # is never sliced away entirely.
    if (( budget < 0 && start < n )); then break; fi
    start=$(( start - 1 ))
  done
  if (( start == 0 )); then printf '%s' "$arr"; return 0; fi
  printf '%s' "$arr" | jq -c --argjson s "$start" \
    --arg note "[context note: $start earlier messages omitted to fit the ${limit}-token context]" \
    '[{role:"user", content:$note}] + .[$s:]'
}

log_api_call() { # $1=sid $2=request_json $3=response_json
              # Used for successful AND failed attempts (build step 9
              # retries): a body that is empty or non-JSON must not
              # corrupt the insert, so the token counts default to 0.
  local pt ct
  pt=$(jq -r '.usage.prompt_tokens // 0' <<<"$3" 2>/dev/null) || pt=0
  ct=$(jq -r '.usage.completion_tokens // 0' <<<"$3" 2>/dev/null) || ct=0
  pt=${pt:-0}; ct=${ct:-0}
  sqlite3 "$DB" "INSERT INTO api_calls(session_id, request_json, response_json,
                    http_status, prompt_tokens, completion_tokens, latency_ms)
                VALUES($1, $(sql_str "$2"), $(sql_str "$3"),
                       ${API_STATUS:-0}, $pt, $ct, ${API_LATENCY_MS:-0});"
}

log_api_retry() { # $1=sid $2=attempt $3=http status $4=wait_ms $5=retry_after
               # Every backoff is an auditable event, like every call:
               # --replay shows when the provider made us wait and why.
  sqlite3 "$DB" "INSERT INTO session_events(session_id, kind, detail_json)
                 VALUES($1, 'api_retry',
                        json_object('attempt', $2,
                                    'status', $(sql_str "$3"),
                                    'wait_ms', $4,
                                    'retry_after_s', $(sql_str "$5")));"
}

replay() { # $1 = session id; prints transcript + events to stdout
  local sid=$1
  [[ $sid =~ ^[0-9]+$ ]] || die "bad session id: $sid"
  local meta
  meta=$(sqlite3 -separator '|' "$DB" \
    "SELECT id, coalesce(current_model, coalesce(current_profile,'?')), started_at
     FROM sessions WHERE id=$sid;")
  if [[ -z $meta ]]; then die "no such session: $sid"; fi
  printf '=== session %s ===\n' "$meta"
  # one compact JSON record per line: multi-line content cannot break the parse
  local row role model content thinking
  while IFS= read -r row; do
    role=$(jq -r '.role' <<<"$row")
    model=$(jq -r '.model // ""' <<<"$row")
    content=$(jq -r '.content // ""' <<<"$row")
    thinking=$(jq -r '.thinking // ""' <<<"$row")
    if [[ -n $model ]]; then printf '[%s] ' "$model"; fi
    printf '%s: %s\n' "$role" "$content"
    if [[ -n $thinking ]]; then
      if [[ -t 1 ]]; then printf '\033[2m  (thinking) %s\033[0m\n' "$thinking"
      else printf '  (thinking) %s\n' "$thinking"; fi
    fi
  done < <(sqlite3 -json "$DB" \
    "SELECT role, model, content, thinking FROM messages
     WHERE session_id=$sid ORDER BY id;" | jq -c '.[]')
  printf -- '--- session events ---\n'
  local k d t
  while IFS= read -r row; do
    t=$(jq -r '.created_at' <<<"$row")
    k=$(jq -r '.kind' <<<"$row")
    d=$(jq -r '.detail_json // ""' <<<"$row")
    printf '[%s] %s %s\n' "$t" "$k" "$d"
  done < <(sqlite3 -json "$DB" \
    "SELECT created_at, kind, detail_json FROM session_events
     WHERE session_id=$sid ORDER BY id;" | jq -c '.[]')
}

# --- human-readable transcript log + cost report (build step 8) -----------

TRANSCRIPT_DIR=${TRANSCRIPT_DIR:-$ROOT/sessions}

transcript_append() { # $1=sid $2=label $3=content $4=model $5=thinking
                    # Plain-text ground truth per session (SQLite stays the
                    # source of truth for rebuilds; this log is for humans
                    # and, later, the whiptail --tailbox viewer).
  local dir="$TRANSCRIPT_DIR/$1" stamp model tag
  mkdir -p -- "$dir"   # best effort: a read-only FS must not kill the REPL
  stamp=$(date '+%F %T')
  [[ -n ${4:-} ]] && tag=" ($4)" || tag=''
  {
    printf '[%s] %s%s: %s\n' "$stamp" "$2" "$tag" "$3"
    # if/then, not [[ ]] && printf: a bare && chain as the group's last
    # command returns 1 when thinking is empty and trips the || below —
    # found by the step 9 unit tests (bash-pitfalls #1, again)
    if [[ -n ${5:-} ]]; then printf '[%s]   (thinking) %s\n' "$stamp" "$5"; fi
  } >> "$dir/transcript.log" 2>/dev/null || \
    log "transcript append failed for session $1 (continuing)"
  return 0
}

cost_report() { # $1 = sid, or empty for all sessions; prints token totals.
              # Totals come straight from api_calls, so the report and the
              # raw rows can never disagree (DoD: they must match).
  local where='1=1' sid=${1:-}
  [[ -n $sid ]] && { [[ $sid =~ ^[0-9]+$ ]] || die "bad session id: $sid"
                     where="session_id=$sid"; }
  sqlite3 -separator $'\t' "$DB" \
    "SELECT session_id,
            count(*),
            coalesce(sum(prompt_tokens),0),
            coalesce(sum(completion_tokens),0),
            coalesce(sum(prompt_tokens),0)+coalesce(sum(completion_tokens),0)
     FROM api_calls WHERE $where GROUP BY session_id ORDER BY session_id;" |
  while IFS=$'\t' read -r s n p c t; do
    printf 'session %-4s %3d call(s)  prompt %7d tok  completion %6d tok  total %7d tok\n' \
      "$s" "$n" "$p" "$c" "$t"
  done
}
