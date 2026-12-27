# shellcheck shell=bash
# tuning.sh — sampling knobs, model overrides, and favorite models.
# Split out of config.sh to keep files under ~200 lines.
#
# Nine optional sampling knobs, set per profile in .env as
# TEMPERATURE_<P>, TOP_P_<P>, TOP_K_<P>, TOP_A_<P>, MIN_P_<P>,
# FREQUENCY_PENALTY_<P>, REPETITION_PENALTY_<P>, PRESENCE_PENALTY_<P>,
# MAX_TOKENS_<P>. Unset = not sent. Set = merged into every request body.
# RENAME_<P> (JSON) maps a canonical name to the provider's field name;
# "" drops the key (strict endpoints 400 on unknown fields).

# Canonical knobs, in display order. Env suffix = uppercase name.
SAMPLING_KEYS=(temperature top_p top_k top_a min_p
               frequency_penalty repetition_penalty presence_penalty
               max_tokens)
declare -A SAMPLING           # canonical name -> numeric string; unset = not sent

# Where favorites live: plain text, one "PROFILE MODEL" line per favorite.
FAVORITES_FILE=${FAVORITES_FILE:-$ROOT/favorites.txt}

# --- sampling -------------------------------------------------------------

sampling_canon() { # $1 = user-typed key -> canonical name; rc 1 if unknown
  case $1 in
    temp|temperature)                  printf 'temperature' ;;
    top_p|top-p|topp)                  printf 'top_p' ;;
    top_k|top-k|topk)                  printf 'top_k' ;;
    top_a|top-a|topa)                  printf 'top_a' ;;
    min_p|min-p|minp)                  printf 'min_p' ;;
    freq*|frequency-penalty)           printf 'frequency_penalty' ;;
    rep*|repetition-penalty)           printf 'repetition_penalty' ;;
    pres*|presence-penalty)            printf 'presence_penalty' ;;
    max_tokens|maxtokens|max-tokens)   printf 'max_tokens' ;;
    *) return 1 ;;
  esac
}

sampling_set() { # $1 = canonical key, $2 = value ('' / off / '-' = unset)
  local k=$1 v=$2
  if [[ -z $v || $v == off || $v == - ]]; then
    unset "SAMPLING[$k]" 2>/dev/null || true
    v=''
  else
    # numbers only: providers 400 on strings, and we never want a typo
    # like "0,7" silently changing model behavior
    if [[ ! $v =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
      log "sampling: '$v' is not a number (use off to unset $k)"
      return 1
    fi
    SAMPLING[$k]=$v
  fi
  if [[ -n ${SID:-} ]]; then
    sqlite3 "$DB" "INSERT INTO session_events(session_id,kind,detail_json)
      VALUES($SID,'sampling_change',
             json_object('key',$(sql_str "$k"),'value',$(sql_str "$v"),
                         'profile',$(sql_str "$PROFILE")));"
  fi
  if [[ -n $v ]]; then log "sampling: $k = $v"; else log "sampling: $k off"; fi
}

sampling_json() { # prints the active knobs as a JSON object, renames applied
  local k v pairs='' ren
  for k in "${SAMPLING_KEYS[@]}"; do
    v=${SAMPLING[$k]:-}
    [[ -n $v ]] || continue
    if [[ ! $v =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
      log "sampling: skipping non-numeric $k=$v"
      continue
    fi
    # keys MUST be quoted: {temperature:0.7} is invalid JSON, jq will
    # parse-error on it. Only the numeric values go in bare.
    pairs+="\"$k\":$v,"
  done
  if [[ -z $pairs ]]; then printf '{}'; return 0; fi
  pairs=${pairs%,}
  # RENAME_<P>: {canonical:"provider_field"} renames, {canonical:""} drops
  ren=${PROFILE_RENAME_JSON:-}
  [[ -n $ren ]] || ren='{}'
  printf '{%s}' "$pairs" | jq -c --argjson ren "$ren" '
    with_entries(if (.key | in($ren)) then
                  (if $ren[.key] == "" then empty else .key = $ren[.key] end)
                else . end)'
}

sampling_show() { # human view: all nine knobs + the rename map
  local k v
  printf 'sampling knobs for %s (unset ones are not sent)\n' "$PROFILE"
  for k in "${SAMPLING_KEYS[@]}"; do
    v=${SAMPLING[$k]:-}
    [[ -n $v ]] || v='-'
    printf '  %-20s %s\n' "$k" "$v"
  done
  if [[ -n ${PROFILE_RENAME_JSON:-} ]]; then
    printf '  rename map: %s\n' "$PROFILE_RENAME_JSON"
  fi
}

# --- thinking level -------------------------------------------------------
# Canonical levels: off | low | medium | high | '' (default = not sent).
# THINKING_FORMAT_<P> selects the wire shape (default: reasoning_effort).

thinking_canon() { # $1 = user-typed level -> canonical value; rc 1 if unknown
  case ${1,,} in
    ''|default|auto|-) printf '' ;;
    off|none|0|false)  printf 'off' ;;
    low)               printf 'low' ;;
    medium|med)        printf 'medium' ;;
    high)              printf 'high' ;;
    *) return 1 ;;
  esac
}

thinking_set() { # $1 = level (off|low|medium|high|default)
  local canon
  if ! canon=$(thinking_canon "$1"); then
    log "unknown thinking level: $1 (valid: off low medium high default)"
    return 1
  fi
  THINKING=$canon
  if [[ -n ${SID:-} ]]; then
    sqlite3 "$DB" "INSERT INTO session_events(session_id,kind,detail_json)
      VALUES($SID,'thinking_change',
             json_object('level',$(sql_str "$THINKING"),
                         'format',$(sql_str "${THINKING_FORMAT:-reasoning_effort}"),
                         'profile',$(sql_str "$PROFILE")));"
  fi
  if [[ -n $THINKING ]]; then log "thinking: $THINKING"; else log "thinking: default (not sent)"; fi
}

thinking_json() { # prints the active thinking field as JSON, or {}
  local lvl=${THINKING:-} fmt=${THINKING_FORMAT:-reasoning_effort}
  if [[ -z $lvl ]]; then printf '{}'; return 0; fi
  local effort=$lvl
  if [[ $lvl == off ]]; then effort=none; fi
  case $fmt in
    reasoning_effort)
      jq -nc --arg e "$effort" '{reasoning_effort: $e}' ;;
    reasoning)
      jq -nc --arg e "$effort" '{reasoning: {effort: $e}}' ;;
    chat_template_kwargs)
      local en=true; if [[ $lvl == off ]]; then en=false; fi
      jq -nc --argjson en "$en" '{chat_template_kwargs: {enable_thinking: $en}}' ;;
    think)
      if [[ $lvl == off ]]; then printf '{"think":false}'
      else jq -nc --arg e "$lvl" '{think: $e}'; fi ;;
    *)
      log "thinking: unknown THINKING_FORMAT '$fmt'; using reasoning_effort"
      jq -nc --arg e "$effort" '{reasoning_effort: $e}' ;;
  esac
}

thinking_show() { # human view of current thinking level + wire format
  local lvl=${THINKING:-default (not sent)} fmt=${THINKING_FORMAT:-reasoning_effort}
  printf 'thinking for %s: %s (format: %s)\n' "$PROFILE" "$lvl" "$fmt"
}

pick_thinking() { # /thinking with no args: menu when dialogs are active, else show
  if ! ui_active; then
    thinking_show
    return 0
  fi
  local cur=${THINKING:-default} pick
  local -a items=(
    'off'     'disable reasoning'
    'low'     'light reasoning'
    'medium'  'balanced reasoning'
    'high'    'deep reasoning'
    'default' 'unset (provider default)'
  )
  if pick=$(ui_menu "Thinking level for $PROFILE (current: $cur)" "${items[@]}"); then
    thinking_set "$pick"
  else
    log 'thinking change cancelled'
  fi
}

# --- model override -------------------------------------------------------

model_set() { # $1 = model id; runtime override on the current profile
  MODEL=$1
  if [[ -n ${SID:-} ]]; then
    sqlite3 "$DB" "UPDATE sessions SET current_model=$(sql_str "$MODEL") WHERE id=$SID;"
    sqlite3 "$DB" "INSERT INTO session_events(session_id,kind,detail_json)
      VALUES($SID,'model_switch',
             json_object('model',$(sql_str "$MODEL"),'profile',$(sql_str "$PROFILE")));"
  fi
  log "model is now $MODEL (profile $PROFILE)"
}

# --- favorites (per-profile starred models) ------------------------------

fav_list() { # favorite model ids for the CURRENT profile
  [[ -f $FAVORITES_FILE ]] || return 0
  awk -v p="$PROFILE" '$1 == p { print $2 }' "$FAVORITES_FILE"
  return 0
}

fav_add() { # $1 = model id
  touch -- "$FAVORITES_FILE"
  if grep -qxF -- "$PROFILE $1" "$FAVORITES_FILE"; then
    log "$1 is already a favorite on $PROFILE"
    return 0
  fi
  printf '%s %s\n' "$PROFILE" "$1" >> "$FAVORITES_FILE"
  log "favorited $1 on $PROFILE"
}

fav_remove() { # $1 = model id (exact-line filter; model ids have no spaces)
  if [[ ! -f $FAVORITES_FILE ]]; then log "no favorites yet"; return 0; fi
  local tmp; tmp=$(mktemp)
  awk -v line="$PROFILE $1" '$0 != line' "$FAVORITES_FILE" > "$tmp"
  mv -- "$tmp" "$FAVORITES_FILE"
  log "unfavorited $1 on $PROFILE"
}
