#!/usr/bin/env bash
# e2e_tests.sh — offline end-to-end tests against the mock LLM server.
#
# Boots one mock on a scratch port (9373) and drives the harness through
# piped one-shot invocations, asserting on stdout/stderr and on the DB.
# Covers the paths the unit tests cannot reach:
#   - 429/5xx retry with backoff (Retry-After honored, attempts audited)
#   - retry exhaustion (die after MAX_API_RETRIES extra attempts)
#   - SSE streaming (STREAM_<P>=1): payload, reply, thinking, usage, tools
#   - --diff end to end (result + transcript)
#   - piped runs stay spinner-free (tty-only output)
#   - the UI layer (step 10): UI_MODE=plain piped turn; a REAL pty via
#     script(1) where Cancel on the approval gate logs a denial and the
#     session continues; and the dialog paths driven by the
#     scripts/fake_whiptail contract double (UI_MODE=whiptail):
#     approve/deny/ESC-escalation, the /profile menu, /prompt, /key
#
# Usage: bash scripts/e2e_tests.sh   (exits non-zero on any failure)
set -euo pipefail
IFS=$'\n\t'
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
die() { printf 'e2e: %s\n' "$*" >&2; exit 1; }
log() { printf '[e2e] %s\n' "$*" >&2; }

pass=0 fail=0
ok() { # $1 = got, $2 = want, $3 = label
  if [[ $1 == "$2" ]]; then
    pass=$(( pass + 1 )); log "ok: $3"
  else
    fail=$(( fail + 1 ))
    printf 'FAIL %s:\n  got:  %q\n  want: %q\n' "$3" "$1" "$2" >&2
  fi
}
contains() { # $1 = haystack, $2 = needle, $3 = label
  if [[ $1 == *"$2"* ]]; then
    pass=$(( pass + 1 )); log "ok: $3"
  else
    fail=$(( fail + 1 )); printf 'FAIL %s: missing %q in:\n%s\n' "$3" "$2" "$1" >&2
  fi
}

# --- scratch world ---------------------------------------------------------
PORT=9373
BASE=http://127.0.0.1:$PORT/v1
TMP=$(mktemp -d)
DB=$TMP/e2e.db
WS=$TMP/ws
OUT_FILE=$TMP/out.txt
mkdir -p "$WS"

cat > "$TMP/.env" <<EOF
PROFILE=MOCKA
BASE_URL_MOCKA=$BASE
API_KEY_MOCKA=mock-key
MODEL_MOCKA=mock-a-8b
TIMEOUT_MOCKA=15
CONTEXT_LIMIT_MOCKA=8192
BASE_URL_MOCKB=$BASE
API_KEY_MOCKB=mock-key
MODEL_MOCKB=mock-b-70b
CONTEXT_LIMIT_MOCKB=8192
BASE_URL_MOCKC=$BASE
MODEL_MOCKC=mock-c-mini
CONTEXT_LIMIT_MOCKC=8192
EOF

# --- boot the mock ---------------------------------------------------------
python3 "$ROOT/scripts/mock_llm.py" --port "$PORT" --model mock-a-8b \
  > "$TMP/mock.log" 2>&1 &
MOCK_PID=$!
trap 'kill "$MOCK_PID" 2>/dev/null || true' EXIT

for _ in $(seq 1 50); do
  if curl -s -o /dev/null "$BASE/models" 2>/dev/null; then break; fi
  sleep 0.1
done
curl -s -o /dev/null "$BASE/models" || { cat "$TMP/mock.log" >&2; die "mock did not start"; }

# harness environment: fast backoff so the retry tests stay quick
export ENV_FILE="$TMP/.env" DB="$DB" WORKSPACE="$WS" TRANSCRIPT_DIR="$TMP/sessions"
export MAX_API_RETRIES=3 BACKOFF_BASE_MS=30 BACKOFF_MAX_MS=90

run() { # $@ = harness args; sets RUN_RC and LAST_OUT. Output goes to a
     # FILE, not a command substitution: $() would run this whole
     # function in a subshell and RUN_RC would never survive it
     # (bash-pitfalls #8 — its own test caught it)
  local rc=0
  ( cd "$TMP" && exec "$ROOT/mini-harness" "$@" ) > "$OUT_FILE" 2>&1 || rc=$?
  RUN_RC=$rc
  LAST_OUT=$(cat "$OUT_FILE")
}
run_stdin() { # $1 = input file, rest = harness args: the REPL fed from a
           # file (piping into run() would put run in a pipeline subshell
           # and lose RUN_RC — same pitfall #8)
  local in=$1; shift
  local rc=0
  ( cd "$TMP" && exec "$ROOT/mini-harness" "$@" ) < "$in" > "$OUT_FILE" 2>&1 || rc=$?
  RUN_RC=$rc
  LAST_OUT=$(cat "$OUT_FILE")
}
sid() { sqlite3 "$DB" "SELECT max(id) FROM sessions;"; }

# --- S1: sanity — a plain turn still works, no spinner in pipes -----------
run "hello"
OK=$RUN_RC; out=$LAST_OUT
ok "$OK" 0 'S1 sanity: exit 0'
contains "$out" 'mock-reply from mock-a-8b (auth=yes): hello' 'S1 sanity: reply echoed'
if [[ $out == *$'\r'* ]]; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'S1 sanity: no \r spinner output when piped' >&2
else
  pass=$(( pass + 1 )); log 'ok: S1 sanity: piped output has no spinner \r'
fi

# --- S2: 429 with Retry-After: honored, audited, then success -------------
# the cap must exceed Retry-After: 1 or it would clip the honored wait
BACKOFF_MAX_MS=1200
run "RETRY: 2 then succeed"
export BACKOFF_MAX_MS=90
ok "$RUN_RC" 0 'S2 429: exit 0 after retries'
contains "$LAST_OUT" 'HTTP 429' 'S2 429: failure logged'
contains "$LAST_OUT" 'retrying in 1.000s' 'S2 429: Retry-After: 1 honored'
contains "$LAST_OUT" 'mock-reply from mock-a-8b' 'S2 429: eventual success reply'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT group_concat(http_status) FROM api_calls WHERE session_id=$s;")" \
   '429,429,200' 'S2 429: three attempts audited in api_calls'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM session_events WHERE session_id=$s AND kind='api_retry';")" \
   '2' 'S2 429: two api_retry events recorded'

# --- S3: 500 without Retry-After: exponential backoff, then success -------
run "RETRY5: 2 then succeed"
ok "$RUN_RC" 0 'S3 5xx: exit 0 after retries'
contains "$LAST_OUT" 'retrying in 0.030s' 'S3 5xx: first backoff is BACKOFF_BASE_MS'
contains "$LAST_OUT" 'retrying in 0.060s' 'S3 5xx: second backoff doubles'
contains "$LAST_OUT" 'mock-reply from mock-a-8b' 'S3 5xx: eventual success reply'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT count(*) FROM api_calls WHERE session_id=$s;")" '3' \
   'S3 5xx: three api_calls rows'

# --- S4: exhaustion — die after the retry budget ---------------------------
run "FAIL: now"
if [[ $RUN_RC -eq 0 ]]; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'S4 exhaust: must exit non-zero' >&2
else
  pass=$(( pass + 1 )); log 'ok: S4 exhaust: exits non-zero'
fi
contains "$LAST_OUT" 'HTTP 500' 'S4 exhaust: status in the error'
contains "$LAST_OUT" 'after 4 attempt(s)' 'S4 exhaust: died after 1+MAX_API_RETRIES attempts'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT count(*) FROM api_calls WHERE session_id=$s;")" '4' \
   'S4 exhaust: all four attempts audited'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM messages WHERE session_id=$s AND role='assistant';")" \
   '0' 'S4 exhaust: no assistant message row survived'

# --- S5: SSE streaming — payload, reply, thinking, usage -------------------
STREAM_MOCKA=1 run "streaming hello"
ok "$RUN_RC" 0 'S5 stream: exit 0'
contains "$LAST_OUT" 'mock-reply from mock-a-8b (auth=yes): streaming hello' \
  'S5 stream: full reply assembled from chunks'
s=$(sid)
contains "$(sqlite3 "$DB" "SELECT request_json FROM api_calls WHERE session_id=$s;")" \
  '"stream":true' 'S5 stream: request carried stream:true'
ok "$(sqlite3 "$DB" "SELECT thinking FROM messages WHERE session_id=$s AND role='assistant';")" \
   '(mock thinking) considering the request briefly.' \
   'S5 stream: reasoning captured from the first chunk'
toks=$(sqlite3 "$DB" "SELECT sum(prompt_tokens) FROM api_calls WHERE session_id=$s;")
if [[ $toks -gt 0 ]]; then
  pass=$(( pass + 1 )); log 'ok: S5 stream: usage captured from the final chunk'
else
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'S5 stream: usage tokens missing' >&2
fi

# --- S6: streaming + tool loop ----------------------------------------------
STREAM_MOCKA=1 run --yolo 'TOOL: echo streamed-tool'
ok "$RUN_RC" 0 'S6 stream+tool: exit 0'
contains "$LAST_OUT" '[tool bash_exec rc=0]' 'S6 stream+tool: tool executed'
contains "$LAST_OUT" 'streamed-tool' 'S6 stream+tool: tool output fed back'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE name='bash_exec' AND approved=1;")" \
   '1' 'S6 stream+tool: bash_exec audited'

# --- S7: --diff end to end --------------------------------------------------
run --yolo --diff 'TOOL: {"name":"write_file","args":{"path":"diffdemo.txt","content":"a\nb\n"}}'
ok "$RUN_RC" 0 'S7 diff: exit 0'
contains "$LAST_OUT" '[tool write_file] ' 'S7 diff: write succeeded'
contains "$LAST_OUT" '--- diff ---' 'S7 diff: diff shown in the result'
contains "$LAST_OUT" '+a' 'S7 diff: added line visible'
s=$(sid)
contains "$(cat "$TRANSCRIPT_DIR/$s/transcript.log" 2>/dev/null || printf '')" \
  'diff: ---' 'S7 diff: diff logged to the transcript'
ok "$(cat "$WS/diffdemo.txt"; printf x)" 'a
b
x' 'S7 diff: exact bytes on disk'

# --- S8: UI_MODE=plain, piped — full turn (step 10 DoD, part 1) ------------
export UI_MODE=plain
run --yolo 'TOOL: echo plain-mode'
ok "$RUN_RC" 0 'S8 plain: full turn with a tool, exit 0'
contains "$LAST_OUT" '[tool bash_exec rc=0]' 'S8 plain: tool executed'
run 'TOOL: echo gated'   # no --yolo, no tty: still denied
ok "$RUN_RC" 0 'S8 plain: gated turn still completes (refusal is data)'
contains "$LAST_OUT" 'refused] user did not approve' 'S8 plain: piped gate denies'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE session_id=$s AND approved=0;")" \
   '1' 'S8 plain: denial audited'
unset UI_MODE

# --- S9: a REAL tty (script(1) pty): Cancel logs a denial, session lives ---
# script(1) gives the child a pty; the 'n' we pipe is forwarded to it.
# whiptail is not on PATH here, so auto mode resolves to the plain y/N gate.
PTY_OUT=$TMP/pty.out
rc=0
printf 'n\n' | script -qec \
  "SPINNER=0 $ROOT/mini-harness --profile mocka 'TOOL: echo hi'" \
  /dev/null > "$PTY_OUT" 2>&1 || rc=$?
ok "$rc" 0 'S9 tty: exit 0 after declining the gate'
contains "$(cat "$PTY_OUT")" 'refused] user did not approve' \
  'S9 tty: Cancel on the gate logged a denial'
contains "$(cat "$PTY_OUT")" 'mock-reply from mock-a-8b' \
  'S9 tty: session continued after the denial (refusal fed back, reply arrived)'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE session_id=$s AND approved=0;")" \
   '1' 'S9 tty: denial audited'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM messages WHERE session_id=$s AND role='assistant';")" \
   '2' 'S9 tty: tool call + final reply both in the transcript'

# --- S10-S14: dialog paths via the fake whiptail contract double ------------
FAKEBIN=$TMP/bin
mkdir -p "$FAKEBIN"
ln -s "$ROOT/scripts/fake_whiptail" "$FAKEBIN/whiptail"
FW_STATE=$TMP/fw.state
FW_LOG=$TMP/fw.log
SAVE_PATH=$PATH
export UI_MODE=whiptail PATH="$FAKEBIN:$PATH"
export FAKE_WHIPTAIL_STATE=$FW_STATE FAKE_WHIPTAIL_LOG=$FW_LOG
fwreset() { rm -f -- "$FW_STATE" "$FW_LOG"; }

# S10: the gate approves via dialog
fwreset
export FAKE_WHIPTAIL_SCRIPT=ok
run 'TOOL: echo via-dialog'
ok "$RUN_RC" 0 'S10 dialog: gated tool turn, exit 0'
contains "$LAST_OUT" '[tool bash_exec rc=0]' 'S10 dialog: tool approved via dialog'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE session_id=$s AND approved=1;")" \
   '1' 'S10 dialog: approval audited'
contains "$(cat "$FW_LOG")" '--defaultno' 'S10 dialog: approval box defaults to No'

# S11: dialog Cancel denies; the refusal is fed back and the session continues
fwreset
export FAKE_WHIPTAIL_SCRIPT=cancel
run 'TOOL: echo denied-by-dialog'
ok "$RUN_RC" 0 'S11 dialog-cancel: turn completes'
contains "$LAST_OUT" 'refused] user did not approve' 'S11 dialog-cancel: denial text'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE session_id=$s AND approved=0;")" \
   '1' 'S11 dialog-cancel: denial audited'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM messages WHERE session_id=$s AND role='assistant';")" \
   '2' 'S11 dialog-cancel: session continued'

# S12: ESC escalation — the prospective diff is shown, then the re-ask passes
fwreset
export FAKE_WHIPTAIL_SCRIPT=esc,ok
run 'TOOL: {"name":"write_file","args":{"path":"esc.txt","content":"v\n"}}'
ok "$RUN_RC" 0 'S12 esc: write approved after escalation, exit 0'
ok "$(cat "$WS/esc.txt"; printf x)" 'v
x' 'S12 esc: file written with exact bytes'
contains "$(cat "$FW_LOG")" '--textbox' 'S12 esc: details shown in a textbox'
nyes=$(grep -c -e '--yesno' "$FW_LOG" || true)
ok "$nyes" '2' 'S12 esc: the gate re-asked after the textbox'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE session_id=$s AND name='write_file' AND approved=1;")" \
   '1' 'S12 esc: write audited as approved'
unset FAKE_WHIPTAIL_SCRIPT

# S13: /profile menu -> profile switch, next request carries the new model
fwreset
export FAKE_WHIPTAIL_ANSWER=MOCKB
printf '/profile\nhello-after-switch\n/exit\n' > "$TMP/in.txt"
run_stdin "$TMP/in.txt" --profile mocka
ok "$RUN_RC" 0 'S13 menu: REPL turn, exit 0'
contains "$LAST_OUT" 'switched: MOCKA -> MOCKB' 'S13 menu: profile switched via menu'
contains "$LAST_OUT" 'hello-after-switch' 'S13 menu: turn ran after the switch'
s=$(sid)
contains "$(sqlite3 "$DB" "SELECT request_json FROM api_calls WHERE session_id=$s ORDER BY id DESC LIMIT 1;")" \
  '"mock-b-70b"' 'S13 menu: request payload rebuilt for the new model'
contains "$(sqlite3 "$DB" "SELECT response_json FROM api_calls WHERE session_id=$s ORDER BY id DESC LIMIT 1;")" \
  '"model": "mock-b-70b"' 'S13 menu: the provider saw the new model id'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM session_events WHERE session_id=$s AND kind='profile_switch';")" \
   '1' 'S13 menu: switch recorded in session_events'
unset FAKE_WHIPTAIL_ANSWER

# S14: /prompt — persona edit lands in SYSTEM_PROMPT_FILE and the next request
export SYSTEM_PROMPT_FILE=$TMP/system_prompt.txt
fwreset
export FAKE_WHIPTAIL_ANSWER='You are a terse pirate.'
printf '/prompt\nahoy\n/exit\n' > "$TMP/in.txt"
run_stdin "$TMP/in.txt" --profile mocka
ok "$RUN_RC" 0 'S14 prompt: REPL turn, exit 0'
contains "$(cat "$TMP/system_prompt.txt")" 'pirate' 'S14 prompt: persona saved to file'
s=$(sid)
contains "$(sqlite3 "$DB" "SELECT request_json FROM api_calls WHERE session_id=$s ORDER BY id DESC LIMIT 1;")" \
  'pirate' 'S14 prompt: next request carried the edited persona'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM session_events WHERE session_id=$s AND kind='prompt_edit';")" \
   '1' 'S14 prompt: edit recorded in session_events'
unset FAKE_WHIPTAIL_ANSWER SYSTEM_PROMPT_FILE

# S15: /key — hidden entry, live for the session, optionally persisted
fwreset
export FAKE_WHIPTAIL_ANSWER=sekret
printf '/key\nhello\n/exit\n' > "$TMP/in.txt"
run_stdin "$TMP/in.txt" --profile mockc
ok "$RUN_RC" 0 'S15 key: REPL turn, exit 0'
contains "$LAST_OUT" 'auth=yes' 'S15 key: Authorization header now sent (mock says auth=yes)'
contains "$(cat "$TMP/.env")" 'API_KEY_MOCKC=sekret' 'S15 key: persisted to .env'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT count(*) FROM session_events WHERE session_id=$s AND kind='api_key_set';")" \
   '1' 'S15 key: event recorded (never the value itself)'
if grep -q 'sekret' "$TMP/mock.log" 2>/dev/null || grep -q 'sekret' "$OUT_FILE" 2>/dev/null; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'S15 key: secret must not leak into harness logs' >&2
else
  pass=$(( pass + 1 )); log 'ok: S15 key: secret absent from output/logs'
fi
unset FAKE_WHIPTAIL_ANSWER
export PATH="$SAVE_PATH"
unset UI_MODE FAKE_WHIPTAIL_STATE FAKE_WHIPTAIL_LOG

# --- S16: curl failure audited in api_calls + user row rolled back ----------
BASE_URL_MOCKA=http://127.0.0.1:1/v1 run "hello closed port"
if [[ $RUN_RC -eq 0 ]]; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'S16 curl-fail: must exit non-zero' >&2
else
  pass=$(( pass + 1 )); log 'ok: S16 curl-fail: exits non-zero'
fi
contains "$LAST_OUT" 'curl exit' 'S16 curl-fail: readable curl error'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT count(*) FROM api_calls WHERE session_id=$s AND http_status=0;")" \
   '1' 'S16 curl-fail: failed curl attempt audited with http_status=0'
contains "$(sqlite3 "$DB" "SELECT response_json FROM api_calls WHERE session_id=$s LIMIT 1;")" \
   '"curl_exit":' 'S16 curl-fail: curl_exit recorded in response_json'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM messages WHERE session_id=$s;")" \
   '0' 'S16 curl-fail: unanswered user message rolled back'

# --- S17: REPL survives API failure without stacking orphaned user rows -----
printf 'FAIL: now\nafter failure\n/exit\n' > "$TMP/in.txt"
run_stdin "$TMP/in.txt" --profile mocka
ok "$RUN_RC" 0 'S17 repl-recover: REPL stayed alive and exited 0'
contains "$LAST_OUT" 'HTTP 500' 'S17 repl-recover: error logged for failed turn'
contains "$LAST_OUT" 'mock-reply from mock-a-8b (auth=yes): after failure' \
   'S17 repl-recover: subsequent turn succeeded'
s=$(sid)
ok "$(sqlite3 "$DB" "SELECT group_concat(role) FROM messages WHERE session_id=$s ORDER BY id;")" \
   'user,assistant' 'S17 repl-recover: no orphaned user row left from failed turn'

# --- S18: SSE streaming without reasoning & with Ollama-style delta.reasoning
STREAM_MOCKA=1 run "NOREASON: plain stream"
ok "$RUN_RC" 0 'S18 stream-noreason: exit 0 (choices does not collapse to [])'
contains "$LAST_OUT" 'NOREASON: plain stream' 'S18 stream-noreason: reply assembled'
STREAM_MOCKA=1 run "REASON_ALT: ollama-style"
ok "$RUN_RC" 0 'S18 stream-reason-alt: exit 0'
s=$(sid)
contains "$(sqlite3 "$DB" "SELECT thinking FROM messages WHERE session_id=$s AND role='assistant';")" \
   'considering the request' 'S18 stream-reason-alt: delta.reasoning captured'

# --- S19: blank line between thinking and reply (non-streaming + tty SSE) ---
run "spacing check"
ok "$RUN_RC" 0 'S19 spacing: non-streaming exit 0'
contains "$LAST_OUT" $'(mock thinking) considering the request briefly.\n\nmock-reply from mock-a-8b' \
   'S19 spacing: non-streaming has blank line between thinking and reply'

PTY_STREAM=$TMP/pty_stream.out
rc=0
script -qec \
  "STREAM_MOCKA=1 SPINNER=0 $ROOT/mini-harness --profile mocka 'stream spacing'" \
  /dev/null > "$PTY_STREAM" 2>&1 || rc=$?
ok "$rc" 0 'S19 spacing: tty stream exit 0'
# strip CR and ANSI SGR codes so the check is purely about line separation
pty_clean=$(tr -d '\r' < "$PTY_STREAM" | sed $'s/\033\\[[0-9;]*m//g')
contains "$pty_clean" $'(mock thinking) considering the request briefly.\n\nmock-reply from mock-a-8b' \
   'S19 spacing: tty stream prints thinking then blank line then reply'

# --- S20: @file and @file:start-end tagging end-to-end ----------------------
printf 'alpha\nbeta\ngamma\ndelta\n' > "$WS/note.txt"
run "Please review @note.txt:2-3."
ok "$RUN_RC" 0 'S20 tags: one-shot with @file:start-end exits 0'
contains "$LAST_OUT" 'attached: [attached file: note.txt lines 2-3 of 4]' \
   'S20 tags: stderr logs attached slice'
s=$(sid)
req=$(sqlite3 "$DB" "SELECT request_json FROM api_calls WHERE session_id=$s ORDER BY id DESC LIMIT 1;")
contains "$req" '[attached file: note.txt lines 2-3 of 4]' \
   'S20 tags: outbound payload carries attached file header'
contains "$req" '    2  beta' 'S20 tags: outbound payload carries line 2'
contains "$req" '    3  gamma' 'S20 tags: outbound payload carries line 3'
if [[ $req == *'    1  alpha'* ]]; then
  fail=$(( fail + 1 )); printf 'FAIL S20 tags: line 1 should not be in slice\n' >&2
else
  pass=$(( pass + 1 )); log 'ok: S20 tags: out-of-range line 1 excluded'
fi

# --- S21: thinking levels (--thinking, /thinking, wire payload + events) ----
run --thinking high "PARAMS: check high"
ok "$RUN_RC" 0 'S21 thinking: one-shot --thinking high exits 0'
contains "$LAST_OUT" '"reasoning_effort": "high"' 'S21 thinking: outbound payload carries reasoning_effort=high'

cat > "$TMP/think.in" <<'EOF'
/thinking
/thinking off
PARAMS: check off
/thinking default
PARAMS: check default
/exit
EOF
run_stdin "$TMP/think.in" --thinking low
ok "$RUN_RC" 0 'S21 thinking: REPL /thinking flow exits 0'
contains "$LAST_OUT" 'thinking for MOCKA: low' 'S21 thinking: /thinking shows active level'
contains "$LAST_OUT" '"reasoning_effort": "none"' 'S21 thinking: /thinking off sends reasoning_effort=none'
s=$(sid)
ev_n=$(sqlite3 "$DB" "SELECT count(*) FROM session_events WHERE session_id=$s AND kind='thinking_change';")
ok "$ev_n" '3' 'S21 thinking: thinking_change events recorded (CLI + 2 REPL changes)'
last_req=$(sqlite3 "$DB" "SELECT request_json FROM api_calls WHERE session_id=$s ORDER BY id DESC LIMIT 1;")
ok "$(jq 'has("reasoning_effort")' <<<"$last_req")" 'false' \
  'S21 thinking: /thinking default omits reasoning_effort from payload'

# --- S22: pty REPL shows rule / status line / rule, then the '> ' prompt ----
PTY_REPL=$TMP/pty_repl.out
rc=0
printf 'status bar check\n/exit\n' | script -qec \
  "TERM=xterm PROMPT_STATUS=1 BANNER=0 NO_COLOR=1 SPINNER=0 $ROOT/mini-harness --profile mocka" \
  /dev/null > "$PTY_REPL" 2>&1 || rc=$?
ok "$rc" 0 'S22 status-bar pty: REPL exit 0'
pty_clean=$(tr -d '\r' < "$PTY_REPL" | sed $'s/\033\\[[?0-9;]*[a-zA-Z]//g')
contains "$pty_clean" 'mock-reply from mock-a-8b' 'S22 status-bar pty: prompt reached the mock'
# (readline adds bracketed-paste CSI codes around the prompt; stripped above)
# first status block: rule, status line, rule, then '> ' on the next line
blk=$(awk '/^-+$/ && !f {r=$0; getline s; getline t; getline p;
           if (s ~ /^session [0-9]+ \| profile MOCKA \| model mock-a-8b/ && t == r && p ~ /^> /) print "yes"; else print "no";
           f=1}' <<< "$pty_clean")
ok "$blk" 'yes' 'S22 status-bar pty: rule, status line, same rule, then "> "'

# --- wrap up ----------------------------------------------------------------
kill "$MOCK_PID" 2>/dev/null || true
rm -rf "$TMP"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 )) || exit 1
