# shellcheck shell=bash
# config.sh — .env loader, provider profiles, mid-session switching.
#
# A provider is a profile: BASE_URL_<P>, API_KEY_<P>, MODEL_<P>,
# TIMEOUT_<P>, CONTEXT_LIMIT_<P>, STREAM_<P> (SSE streaming on/off),
# EXTRA_<P> (JSON merged into every request body), plus optional
# sampling knobs and RENAME_<P> handled in tuning.sh. No per-provider
# code branches anywhere else.

load_env() { # $1 = env file path
  local envfile=$1 line key val
  [[ -f $envfile ]] || die "no .env at $envfile (cp .env.example .env)"
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%%$'\r'}
    case $line in ''|'#'*) continue ;; esac
    [[ $line == *=* ]] || continue
    key=${line%%=*}; val=${line#*=}
    key=${key//[[:space:]]/}
    [[ $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    # strip one pair of matching surrounding quotes, if present
    case $val in
      \'*\') val=${val#\'}; val=${val%\'} ;;
      \"*\") val=${val#\"}; val=${val%\"} ;;
    esac
    # process environment wins over .env (lets CI/tests override single vars)
    if [[ -n ${!key:-} ]]; then continue; fi
    printf -v "$key" '%s' "$val"
  done < "$envfile"
  unset key val line
}

profile_list() { # prints profile names (BASE_URL_<NAME> keys in .env)
  local envfile=${ENV_FILE:-$ROOT/.env}
  if [[ -f $envfile ]]; then
    grep -oP '^BASE_URL_\K[A-Z0-9_]+' "$envfile" || true
  fi
  return 0
}

profile_valid() { # $1 = uppercase profile name
  local p=$1 q
  for q in $(profile_list); do
    if [[ $q == "$p" ]]; then return 0; fi
  done
  return 1
}

apply_profile() { # $1 = profile name (any case); dies if unknown
  local p=${1^^} v k
  profile_valid "$p" || die "unknown profile: $p (known: $(profile_list | tr '\n' ' '))"
  for v in BASE_URL API_KEY MODEL TIMEOUT CONTEXT_LIMIT STREAM THINKING_FORMAT; do
    eval "$v=\${${v}_${p}:-}"
  done
  # shellcheck disable=SC2016  # deliberate: expanded by eval at runtime
  eval "PROFILE_EXTRA_JSON=\${EXTRA_${p}:-}"
  eval "PROFILE_RENAME_JSON=\${RENAME_${p}:-}"
  eval "v=\${THINKING_${p}:-}"
  if [[ -n $v ]]; then
    if ! THINKING=$(thinking_canon "$v"); then
      log "thinking: ignoring invalid THINKING_${p}='$v' (valid: off low medium high default)"
      THINKING=''
    fi
  else
    THINKING=''
  fi
  # load the profile's sampling knobs into the SAMPLING map (tuning.sh);
  # a knob absent from .env is simply not sent. eval runs over our own
  # fixed key names — never over model or user output.
  for k in "${SAMPLING_KEYS[@]}"; do
    # shellcheck disable=SC2016
    eval "v=\${${k^^}_${p}:-}"
    if [[ -n $v ]]; then SAMPLING[$k]=$v; else unset "SAMPLING[$k]" 2>/dev/null || true; fi
  done
  PROFILE=$p
  # API_KEY stays a shell global (not exported) so bash_exec children do not inherit it
  export BASE_URL MODEL PROFILE
}

switch_profile() { # $1 = profile name; re-points env + session row + event
  local p=${1^^}
  if ! profile_valid "$p"; then
    log "unknown profile: $1 (known: $(profile_list | tr '\n' ' '))"
    return 1
  fi
  local prev=${PROFILE:-}
  apply_profile "$p"
  if [[ -n ${SID:-} ]]; then
    sqlite3 "$DB" "UPDATE sessions SET
        current_profile=$(sql_str "$PROFILE"),
        current_model=$(sql_str "$MODEL"),
        current_base_url=$(sql_str "$BASE_URL")
      WHERE id=$SID;"
    sqlite3 "$DB" "INSERT INTO session_events(session_id,kind,detail_json)
      VALUES($SID,'profile_switch',
             json_object('from',$(sql_str "$prev"),
                         'to',$(sql_str "$PROFILE"),
                         'model',$(sql_str "$MODEL")));"
  fi
  log "switched: ${prev:-(none)} -> $PROFILE (model $MODEL)"
  # The next run_turn rebuilds the payload from SQLite against the new
  # profile — including re-trimming to the new CONTEXT_LIMIT and
  # reloading the new profile's sampling knobs. Nothing else changes.
}
