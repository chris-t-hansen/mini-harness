# shellcheck shell=bash
# transport.sh — payload building, curl, retries, response validation.
#
# Sets globals: RESP_JSON (response body, or a reconstructed one in
# streaming mode), API_STATUS (http code), API_LATENCY_MS, REQ_JSON (the
# payload as sent), STREAM_SHOWN (1 if the reply was already printed live
# by the streaming path). Call directly (not in $()) or the globals are
# lost to the subshell.

# --- retry policy (build step 9) -------------------------------------------
# 429 and 5xx responses are retried up to MAX_API_RETRIES extra times.
# A numeric Retry-After header wins over the exponential curve; both are
# capped by BACKOFF_MAX_MS. Every failed attempt is audited exactly like
# a successful one (an api_calls row + an api_retry session event).
MAX_API_RETRIES=${MAX_API_RETRIES:-3}
BACKOFF_BASE_MS=${BACKOFF_BASE_MS:-1000}
BACKOFF_MAX_MS=${BACKOFF_MAX_MS:-30000}

retryable_status() { # $1 = http status; rc 0 when a retry makes sense
  if [[ $1 == 429 || $1 == 5* ]]; then return 0; fi
  return 1
}

retry_after_seconds() { # $1 = headers file from curl -D; prints the numeric
                     # Retry-After value, or nothing. Only plain integer
                     # seconds count — an HTTP-date or garbage behaves as
                     # absent (falls back to exponential backoff).
  if [[ ! -f $1 ]]; then return 0; fi
  local v
  v=$(tr -d '\r' < "$1" |
      awk -F': *' 'tolower($1) == "retry-after" { print $2; exit }') || true
  if [[ $v =~ ^[0-9]+$ ]]; then printf '%s' "$v"; fi
  return 0
}

retry_wait_ms() { # $1 = attempt number (1-based), $2 = Retry-After seconds
               # ('' = absent or non-numeric); prints the sleep in ms
  local ms
  if [[ $2 =~ ^[0-9]+$ ]]; then
    ms=$(( $2 * 1000 ))
  else
    ms=$(( BACKOFF_BASE_MS << ( $1 - 1 ) ))   # 1x, 2x, 4x, ...
  fi
  if (( ms > BACKOFF_MAX_MS )); then ms=$BACKOFF_MAX_MS; fi
  printf '%s' "$ms"
}

sleep_ms() { # $1 = milliseconds; sleep(1) takes fractional seconds
  sleep "$(printf '%d.%03d' $(( $1 / 1000 )) $(( $1 % 1000 )))"
}

audit_failed_attempt() { # logs the current failed attempt to api_calls —
                       # every wire request leaves a row, including the one
                       # that exhausted the retry budget or died on a 4xx
  local fb=$body
  if [[ -z $fb ]]; then
    fb=$(jq -nc --arg s "$API_STATUS" '{error: "no body captured", http_status: $s}')
  fi
  log_api_call "$SID" "$REQ_JSON" "$fb"
}

api_chat() { # $1 = messages JSON array
  # merge order: base payload * sampling knobs * per-profile extras.
  # EXTRA stays the final escape hatch (it can override a sampling knob
  # — or even turn stream back off). {} defaults: jq --argjson rejects
  # the literal string "{}" written inside double quotes — backslash-brace
  # reaches jq as invalid JSON.
  local extra=${PROFILE_EXTRA_JSON:-}
  if [[ -z $extra ]]; then extra='{}'; fi
  local samp think stream_flag=false
  samp=$(sampling_json)
  think=$(thinking_json)
  if [[ ${STREAM:-0} == 1 ]]; then stream_flag=true; fi
  local payload
  payload=$(jq -nc --arg model "$MODEL" --argjson messages "$1" \
                    --argjson samp "$samp" --argjson think "$think" \
                    --argjson extra "$extra" --argjson stream "$stream_flag" \
    '{model: $model, messages: $messages, stream: $stream} * $samp * $think * $extra')
  REQ_JSON=$payload
  STREAM_SHOWN=0

  local tmp hdrs rc=0 status body attempt=0 ra wait_ms errtxt
  tmp=$(mktemp); hdrs=$(mktemp)
  printf '%s' "$payload" > "$tmp"
  # arrays for curl args: ${var:+...} word-splits and sends garbage
  local -a args=(-sS --max-time "${TIMEOUT:-60}"
                 -H 'Content-Type: application/json'
                 -d @"$tmp" -D "$hdrs" -w $'\n%{http_code}')
  if [[ -n ${API_KEY:-} ]]; then
    args+=(-H "Authorization: Bearer $API_KEY")
  fi

  while :; do
    attempt=$(( attempt + 1 ))
    body=''
    : > "$hdrs"   # curl -D truncates per invocation; keep that explicit

    if [[ ${STREAM:-0} == 1 ]]; then
      # lib/stream.sh: live deltas on a tty; RESP_JSON reconstructed in
      # the non-streaming shape; API_STATUS / API_LATENCY_MS set
      rc=0
      sse_chat "${args[@]}" "$BASE_URL/chat/completions" || rc=$?
      body=${RESP_JSON:-}
      if (( rc )); then
        if [[ -n ${DB:-} && -n ${SID:-} ]]; then audit_failed_attempt; fi
        rm -f "$tmp" "$hdrs"
        log "request failed (curl exit $rc) talking to $BASE_URL"
        return 1
      fi
    else
      rc=0
      curl_spin "$MODEL" "${args[@]}" "$BASE_URL/chat/completions" || rc=$?
      body=$(cat "$CURL_OUT")
      errtxt=$(cat "$CURL_ERR"); rm -f "$CURL_OUT" "$CURL_ERR"
      # curl's own stderr only surfaces AFTER the spinner is erased
      if [[ -n $errtxt ]]; then printf '%s\n' "$errtxt" >&2; fi
      if (( rc )); then
        API_STATUS=0
        API_LATENCY_MS=$CURL_MS
        body=$(jq -nc --argjson rc "$rc" --arg err "$errtxt" \
          '{error: "curl failed", curl_exit: $rc, stderr: $err}')
        if [[ -n ${DB:-} && -n ${SID:-} ]]; then audit_failed_attempt; fi
        rm -f "$tmp" "$hdrs"
        log "request failed (curl exit $rc) talking to $BASE_URL"
        return 1
      fi
      status=${body##*$'\n'}
      body=${body%$'\n'$status}
      API_STATUS=$status
      API_LATENCY_MS=$CURL_MS
      RESP_JSON=$body   # the sync path's response — the stream path sets
                        # RESP_JSON itself and body mirrors it
    fi
    ra=$(retry_after_seconds "$hdrs") || ra=''

    if [[ $API_STATUS == 2* ]]; then
      rm -f "$tmp" "$hdrs"
      # a hard, readable error beats a cryptic jq failure three steps later
      if ! jq -e '.choices[0].message.content' <<<"$RESP_JSON" > /dev/null 2>&1; then
        if [[ -n ${DB:-} && -n ${SID:-} ]]; then audit_failed_attempt; fi
        log "malformed response from $BASE_URL: $(head -c 300 <<<"$RESP_JSON")"
        return 1
      fi
      return 0
    fi

    if (( attempt <= MAX_API_RETRIES )) && retryable_status "$API_STATUS"; then
      wait_ms=$(retry_wait_ms "$attempt" "$ra")
      log "HTTP $API_STATUS from $BASE_URL — attempt $attempt failed; retrying in $(printf '%d.%03d' $(( wait_ms / 1000 )) $(( wait_ms % 1000 )))s (retry $attempt of $MAX_API_RETRIES)"
      if [[ -n ${DB:-} && -n ${SID:-} ]]; then
        audit_failed_attempt
        log_api_retry "$SID" "$attempt" "$API_STATUS" "$wait_ms" "${ra:-}"
      fi
      sleep_ms "$wait_ms"
      continue
    fi

    if [[ -n ${DB:-} && -n ${SID:-} ]]; then
      audit_failed_attempt   # the attempt that gives up is audited too
    fi
    rm -f "$tmp" "$hdrs"
    if [[ -z $body ]]; then
      log "HTTP $API_STATUS from $BASE_URL after $attempt attempt(s) (streaming mode; no body captured)"
    else
      log "HTTP $API_STATUS from $BASE_URL after $attempt attempt(s): $(head -c 300 <<<"$body")"
    fi
    return 1
  done
}

extract_thinking() { # $1 = response JSON, $2 = message content; prints the
                   # reasoning trace or nothing. The ONE place reasoning is
                   # normalized (build step 8): .reasoning_content
                   # (DeepSeek/Qwen-style) -> .reasoning (OpenRouter-style)
                   # -> <think> tags inline in the content (llama.cpp-style).
                   # The :- guard matters: without it the awk fallback
                   # clobbers a successful jq extraction (a bug found in
                   # review of the original brainstorm).
  local t
  t=$(jq -r '.choices[0].message.reasoning_content
            // .choices[0].message.reasoning // empty' <<<"$1")
  printf '%s' "${t:-$(awk '/^<think>$/{f=1;next} /^<\/think>$/{f=0} f' <<<"$2")}"
}

fetch_models() { # prints model ids from GET $BASE_URL/models; soft fail
  local -a args=(-sS --max-time "${TIMEOUT:-60}" -w $'\n%{http_code}')
  if [[ -n ${API_KEY:-} ]]; then
    args+=(-H "Authorization: Bearer $API_KEY")
  fi
  local rc=0 status body ids errtxt
  curl_spin "models" "${args[@]}" "$BASE_URL/models" || rc=$?
  body=$(cat "$CURL_OUT")
  errtxt=$(cat "$CURL_ERR"); rm -f "$CURL_OUT" "$CURL_ERR"
  if [[ -n $errtxt ]]; then printf '%s\n' "$errtxt" >&2; fi
  if (( rc )); then
    log "could not reach $BASE_URL/models (curl exit $rc)"
    return 1
  fi
  status=${body##*$'\n'}
  body=${body%$'\n'$status}
  if [[ $status != 2* ]]; then
    log "HTTP $status from $BASE_URL/models: $(head -c 200 <<<"$body")"
    return 1
  fi
  # OpenAI shape is {"data":[{"id":...}]}; some servers use "models".
  # Either way this is advisory data from the provider, never executed.
  ids=$(jq -r '[(.data // .models // [])[] | .id?] | .[]' <<<"$body" 2>/dev/null) || ids=''
  if [[ -z $ids ]]; then
    log "$BASE_URL/models returned no ids (provider may not support listing)"
    return 1
  fi
  printf '%s' "$ids"
}
