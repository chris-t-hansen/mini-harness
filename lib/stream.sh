# shellcheck shell=bash
# stream.sh — SSE streaming for api_chat (build step 9, bonus level).
#
# Enabled per profile with STREAM_<P>=1 (config.sh copies it into STREAM);
# the request body then carries "stream": true (EXTRA_<P> can still force
# it off — the escape hatch stays final). Deltas are printed live ONLY
# when stdout is a tty, so piped one-shot output stays clean; run_turn
# then prints the reply the normal way. RESP_JSON is reconstructed in
# the non-streaming response shape, so db logging, /usage, and
# extract_thinking all work without knowing streaming happened.

sse_chat() { # $@ = shared curl args from api_chat, ending in the URL.
          # Sets RESP_JSON, API_STATUS, API_LATENCY_MS, STREAM_SHOWN
          # (1 = reply already printed live). Dies on a curl failure.
  local -a args=(-N "$@")
  local rcfile line t0 rc d piece u i fr
  local content='' reason='' usage='' finish_reason=''
  local reason_shown=0 content_started=0
  rcfile=$(mktemp)

  STREAM_SHOWN=0
  local show=0
  if [[ -t 1 ]]; then show=1; fi

  t0=$(date +%s%3N)
  # `read` alone drops a final unterminated line — and curl's -w status
  # trailer is exactly that (bash-pitfalls #19): `|| [[ -n $line ]]` keeps
  # it. The rc file: curl's exit code cannot be read out of a process
  # substitution directly, so the wrapper writes it just before the pipe
  # closes.
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    case $line in
      data:*)
        d=${line#data:}; d=${d# }
        if [[ $d == '[DONE]' ]]; then continue; fi
        # jq -j + sentinel: deltas keep their exact bytes (pitfall #15 —
        # jq -r + $() would eat a trailing newline mid-stream).
        # Handle reasoning before content so a chunk carrying both still
        # prints thinking first, followed by a blank line before the reply.
        piece=$(jq -j '.choices[0].delta.reasoning_content // .choices[0].delta.reasoning // empty' <<<"$d" 2>/dev/null; printf x)
        piece=${piece%x}
        if [[ -n $piece ]]; then
          reason+=$piece
          if (( show )) && [[ -t 2 ]]; then
            printf '\033[2m%s\033[0m' "$piece" >&2
            reason_shown=1
          fi
        fi
        piece=$(jq -j '.choices[0].delta.content // empty' <<<"$d" 2>/dev/null; printf x)
        piece=${piece%x}
        if [[ -n $piece ]]; then
          content+=$piece
          if (( show )); then
            if (( reason_shown && ! content_started )); then
              if [[ $reason == *$'\n' ]]; then printf '\n' >&2
              else printf '\n\n' >&2; fi
            fi
            content_started=1
            printf '%s' "$piece"
          fi
        fi
        fr=$(jq -r '.choices[0].finish_reason // empty' <<<"$d" 2>/dev/null) || fr=''
        if [[ -n $fr ]]; then finish_reason=$fr; fi
        u=$(jq -c '.usage // empty' <<<"$d" 2>/dev/null) || u=''
        if [[ -n $u ]]; then usage=$u; fi
        ;;
      [0-9][0-9][0-9])
        # the -w trailer, never SSE payload: data lines always arrive
        # inside `data:` JSON, so a bare 3-digit line can only be ours
        API_STATUS=$line
        ;;
    esac
  done < <(curl "${args[@]}"; printf '%s' "$?" > "$rcfile")

  # the rc file is written before the pipe closes; poll briefly anyway
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if [[ -s $rcfile ]]; then break; fi
    sleep 0.05
  done
  rc=$(cat "$rcfile" 2>/dev/null) || rc=''
  rm -f "$rcfile"
  API_LATENCY_MS=$(( $(date +%s%3N) - t0 ))
  if (( show )); then printf '\n'; STREAM_SHOWN=1; fi
  if (( rc )); then
    API_STATUS=0
    RESP_JSON=$(jq -nc --argjson rc "$rc" '{error: "curl failed", curl_exit: $rc}')
    return "$rc"
  fi
  API_STATUS=${API_STATUS:-000}

  # non-2xx: no SSE payload arrived; leave RESP_JSON empty so api_chat's
  # retry/die path speaks for the attempt
  if [[ $API_STATUS != 2* ]]; then
    RESP_JSON=''
    return 0
  fi

  # reconstruct the non-streaming response shape: one message, one usage.
  # Merge reasoning_content conditionally: using ($r | select(. != ""))
  # inside an object literal emits jq `empty`, which drops the whole
  # message and collapses choices to [] whenever reasoning is absent.
  RESP_JSON=$(jq -nc --arg c "$content" --arg r "$reason" \
                      --arg fr "${finish_reason:-stop}" \
                      --argjson u "${usage:-null}" \
    '{id: "stream", object: "chat.completion",
      choices: [{index: 0,
                 message: ({role: "assistant", content: $c}
                           + (if $r != "" then {reasoning_content: $r} else {} end)),
                 finish_reason: $fr}],
      usage: $u}')
  return 0
}
