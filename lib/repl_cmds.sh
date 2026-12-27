# shellcheck shell=bash
# repl_cmds.sh — REPL-level commands built on the ui layer (step 10):
# the profile picker, the session picker, model browsing, and the
# /prompt, /key, /transcript commands. Split out of the entry point so
# `mini-harness` stays parse-and-dispatch only.
#
# Contract notes:
#   - pickers answer via stdout (callers wrap them in $()); all chatter
#     goes to stderr so a $() capture stays clean
#   - secrets never hit stdout-as-log, session_events, or the transcript

# --- pickers ----------------------------------------------------------------

pick_profile() { # /profile with no args: a menu (dialog or numbered list)
               # that feeds switch_profile. Cancel is a no-op (rc 0).
  local -a opts items=()
  mapfile -t opts < <(profile_list)
  if (( ${#opts[@]} == 0 )); then log 'no profiles found in .env'; return 1; fi
  local p m
  for p in "${opts[@]}"; do
    # shellcheck disable=SC2016  # fixed key names, expanded per profile
    eval "m=\${MODEL_${p}:-}"
    items+=("$p" "model: ${m:-(unset)}")
  done
  local pick
  if pick=$(ui_menu 'Switch to which profile?' "${items[@]}"); then
    switch_profile "$pick"
  else
    log 'profile switch cancelled'
    return 0
  fi
}

prompt_pick_session() { # prints a chosen numeric session id, or returns 1
                      # (blank/cancel = start a new session instead)
  local rows id title turns prof
  rows=$(sessions_list)
  if [[ -z $rows ]]; then log 'no sessions yet'; return 1; fi
  local -a items=()
  while IFS=$'\t' read -r id title turns prof; do
    title=${title//$'\t'/ }   # tabs would corrupt the tab-separated read
    items+=("$id" "$title ($turns, $prof)")
  done <<< "$rows"
  items+=('new' 'start a new session instead')
  local tag
  if tag=$(ui_menu 'Resume which session?' "${items[@]}"); then
    if [[ $tag == new ]]; then return 1; fi
    printf '%s' "$tag"
    return 0
  fi
  return 1
}

# --- /models ------------------------------------------------------------------

models_browse() { # $1 = optional substring filter; lists favorites first
  local filter=${1:-} raw
  if ! raw=$(fetch_models); then return 1; fi
  local -a ids favs
  mapfile -t ids < <(printf '%s\n' "$raw" | sort -u)
  mapfile -t favs < <(fav_list)
  local m f starred
  local -a out_f=() out_o=()
  local -A seen=()
  for m in "${ids[@]}"; do
    [[ -z $filter || $m == *"$filter"* ]] || continue
    seen[$m]=1
    starred=0
    # if/then (not [[ ]] && cmd): a bare && chain returning false on the last
    # iteration would make the for loop exit 1 and trip set -e
    for f in "${favs[@]:-}"; do
      if [[ $f == "$m" ]]; then starred=1; fi
    done
    if (( starred )); then out_f+=("* $m"); else out_o+=("  $m"); fi
  done
  # favorites the provider did NOT list (hidden/renamed ids) still matter:
  # show them too so /profile <profile> <id> can switch to them
  for f in "${favs[@]:-}"; do
    if [[ -n $f && -z ${seen[$f]:-} ]] && { [[ -z $filter ]] || [[ $f == *"$filter"* ]]; }; then
      out_f+=("* $f (not listed)")
    fi
  done
  if (( ${#out_f[@]} == 0 && ${#out_o[@]} == 0 )); then
    log "no models match '$filter'"
    return 1
  fi
  printf 'Models on %s (%d favorite(s), marked *):\n' "$PROFILE" "${#out_f[@]}"
  for m in "${out_f[@]:-}"; do printf '%s\n' "$m"; done
  for m in "${out_o[@]:-}"; do printf '%s\n' "$m"; done
  if ui_interactive; then
    local pick
    if pick=$(ui_inputbox "set model (blank = keep $MODEL)"); then
      if [[ -n $pick ]]; then model_set "$pick"; fi
    fi
  else
    printf 'switch now: /profile %s <id>  |  star it: /fav <id>\n' "$PROFILE"
  fi
  return 0
}

# --- /prompt ------------------------------------------------------------------

edit_system_prompt() { # edit the persona paragraph (system_prompt_base);
                     # saved to SYSTEM_PROMPT_FILE. The skills index and
                     # tool protocol are appended at request time, so they
                     # can never be edited away by accident.
  if ! ui_interactive; then
    log '/prompt needs a terminal (or UI_MODE=whiptail); the current prompt is:'
    system_prompt
    return 0
  fi
  local tmp new cur
  tmp=$(mktemp)
  system_prompt_base > "$tmp"
  if ! new=$(ui_editbox "$tmp"); then
    log 'system prompt edit cancelled'
    rm -f -- "$tmp"
    return 0
  fi
  rm -f -- "$tmp"
  cur=$(system_prompt_base)
  if [[ $new == "$cur" ]]; then
    log 'system prompt unchanged'
    return 0
  fi
  printf '%s' "$new" > "$SYSTEM_PROMPT_FILE"
  log "saved: $SYSTEM_PROMPT_FILE (delete the file to restore the default)"
  if [[ -n ${SID:-} ]]; then
    local nbytes
    nbytes=$(printf '%s' "$new" | wc -c)
    sqlite3 "$DB" "INSERT INTO session_events(session_id,kind,detail_json)
      VALUES($SID,'prompt_edit',
             json_object('bytes',$nbytes,'file',$(sql_str "$SYSTEM_PROMPT_FILE")));"
  fi
}

# --- /key ---------------------------------------------------------------------

env_upsert() { # $1 = KEY, $2 = value: rewrites KEY's line in the env file
             # (or appends it). The value travels via ENVIRON, not awk -v,
             # so it never appears in a `ps` listing.
  local key=$1 val=$2 f=${ENV_FILE:-$ROOT/.env} tmp
  [[ -f $f ]] || { log "no env file at $f"; return 1; }
  [[ $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { log "bad env key: $key"; return 1; }
  tmp=$(mktemp)
  H_KEY="$key" H_VAL="$val" awk '
    BEGIN { line = ENVIRON["H_KEY"] "=" ENVIRON["H_VAL"]
            klen = length(ENVIRON["H_KEY"]) + 1; seen = 0 }
    index($0, substr(line, 1, klen)) == 1 { print line; seen = 1; next }
    { print }
    END { if (!seen) print line }
  ' "$f" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -- "$tmp" "$f"
  return 0
}

set_api_key() { # /key — hidden entry of the CURRENT profile's API key.
              # Applied live (this session) and optionally persisted to
              # .env. The key value itself is never logged or stored in
              # any table — only the fact that it was entered.
  if ! ui_interactive; then
    log "/key needs a terminal (or UI_MODE=whiptail); set API_KEY_${PROFILE} in .env instead"
    return 0
  fi
  local key
  if ! key=$(ui_passwordbox "API key for $PROFILE (input hidden)"); then
    log 'key entry cancelled'
    return 0
  fi
  if [[ -z $key ]]; then log 'empty key — nothing changed'; return 0; fi
  # live for the rest of this session; API_KEY_<P> too, or a /profile switch
  # (which re-runs apply_profile) would silently revert it. Kept unexported
  # so bash_exec children do not inherit it.
  API_KEY=$key
  printf -v "API_KEY_${PROFILE}" '%s' "$key"
  log "API key for $PROFILE set for this session"
  local saved=0
  if ui_confirm "also save it to ${ENV_FILE:-$ROOT/.env} (plain text) ?"; then
    if env_upsert "API_KEY_${PROFILE}" "$key"; then
      saved=1
      log "saved to .env — make sure it stays gitignored"
    fi
  fi
  if [[ -n ${SID:-} ]]; then
    sqlite3 "$DB" "INSERT INTO session_events(session_id,kind,detail_json)
      VALUES($SID,'api_key_set',
             json_object('profile',$(sql_str "$PROFILE"),'saved_to_env',$saved));"
  fi
}

# --- /transcript ----------------------------------------------------------------

show_transcript() { # the human log: a live tailbox when dialogs are on
                  # (the db.sh comment promised this viewer), plain tail
                  # otherwise
  local f="$TRANSCRIPT_DIR/$SID/transcript.log"
  if [[ ! -f $f ]]; then
    log "no transcript yet for session $SID"
    return 0
  fi
  ui_tailbox "$f" "session $SID transcript"
  return 0
}
