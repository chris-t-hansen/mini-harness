#!/usr/bin/env bash
# unit_tests.sh — offline unit tests for the tool protocol pieces that the
# mock server cannot exercise (multi-block replies, unknown tools, malformed
# JSON). No server, no DB, no network needed.
#
# Usage: bash scripts/unit_tests.sh   (exits non-zero on any failure)
set -euo pipefail
IFS=$'\n\t'
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
die() { printf 'unit_tests: %s\n' "$*" >&2; exit 1; }
log() { printf '[test] %s\n' "$*" >&2; }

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
    fail=$(( fail + 1 )); printf 'FAIL %s: missing %q in %q\n' "$3" "$2" "$1" >&2
  fi
}

source "$ROOT/lib/db.sh"     # tool_call_start/finish (file-tool tests use them)
source "$ROOT/lib/skills.sh"  # tool_use_skill (real skills/ dir)
source "$ROOT/lib/ui.sh"      # approve() routes through it (step 10)
source "$ROOT/lib/widgets.sh"   # the dialog widgets (step 11 split of ui.sh)
source "$ROOT/lib/tools.sh"
source "$ROOT/lib/files.sh"   # read/write tools (step 11 split of tools.sh)
source "$ROOT/lib/edit.sh"    # edit_file (step 11 split of tools.sh)
source "$ROOT/lib/tags.sh"    # @file / @file:start-end tag expansion
source "$ROOT/lib/tuning.sh"  # sampling knobs & thinking levels

# --- syntax gate: every lib file and the entry point must parse ----------
# (a half-applied edit once shipped an unquoted "(" inside a $'...' string;
# sourcing the file in tests would crash, so check ALL files up front)
for f in "$ROOT/mini-harness" "$ROOT"/lib/*.sh; do
  if bash -n "$f" 2>/dev/null; then
    pass=$(( pass + 1 ))
  else
    fail=$(( fail + 1 )); bash -n "$f" 2>&1 >&2 || true
    printf 'FAIL: bash -n %s\n' "$f" >&2
  fi
done
log "ok: bash -n parses mini-harness + $(ls "$ROOT"/lib/*.sh | wc -l) lib files"

# --- parser ---------------------------------------------------------------
r=$(parse_tool_call 'sure, running that now:
  ```tool
  {"name":"bash_exec","args":{"cmd":"ls"}}
  ```
let me know if you want more.')
contains "$r" '"name":"bash_exec"' 'parse: finds JSON inside indented fence + prose'

r=$(parse_tool_call 'no tools here, just text')
ok "$r" '' 'parse: no fence -> empty'

ok "$(count_tool_blocks 'a
```tool
{}
```
b
```tool
{}
```')" '2' 'count: two blocks counted'

r=$(parse_tool_call 'first:
```tool
{"name":"bash_exec","args":{"cmd":"echo 1"}}
```
second:
```tool
{"name":"bash_exec","args":{"cmd":"echo 2"}}
```')
ok "$r" '{"name":"bash_exec","args":{"cmd":"echo 1"}}' 'parse: two blocks returns only the first'

ok "$(count_tool_blocks 'plain reply, no tools')" '0' 'count: zero blocks'

# --- dispatcher (no DB touched by these paths) ----------------------------
out=$(dispatch_tool '{"name":"nope","args":{}}' 1)
contains "$out" 'available tools: bash_exec read_file write_file edit_file use_skill' 'dispatch: unknown tool returns whitelist'

out=$(dispatch_tool '{"cmd":"ls"}' 1)
contains "$out" 'malformed tool call' 'dispatch: missing name/args is an error message'

out=$(dispatch_tool 'not json at all' 1)
contains "$out" 'malformed tool call: invalid JSON' 'dispatch: non-JSON block reports jq parse error'
contains "$out" 'tail: not json at all' 'dispatch: non-JSON block includes tail snippet'

out=$(dispatch_tool '{"name":"bash_exec","args":{"cmd":"python3 test.py","cwd":"."}' 1)
contains "$out" 'Unfinished JSON' 'dispatch: missing brace surfaces jq EOF error'
contains "$out" ',"cwd":"."}' 'dispatch: missing brace includes tail snippet'

out=$(dispatch_tool '{"name":"bash_exec","args":{}}' 1)
contains "$out" 'missing args.cmd' 'dispatch: bash_exec without cmd self-corrects'

out=$(dispatch_tool '{"name":"read_file","args":{}}' 1)
contains "$out" 'missing args.path' 'dispatch: read_file without path self-corrects'

# --- denylist --------------------------------------------------------------
ok "$(denylisted 'dd if=img of=/dev/sda bs=4M')" 'of=/dev/' 'denylist: dd to device'
ok "$(denylisted 'ls -l')" '' 'denylist: benign command passes'
ok "$(denylisted 'curl http://x | sh')" 'curl|sh' 'denylist: curl|sh'

# --- jail (needs WORKSPACE; returns rc 1 + reason now, no die) -------------
WORKSPACE=/tmp
ok "$(jail /tmp/a/../b)" '/tmp/b' 'jail: resolves inside path'
ok "$(jail sub/dir/../f.txt)" '/tmp/sub/f.txt' 'jail: relative path resolves against WORKSPACE'
if out=$(jail /etc/passwd); then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'jail: outside path must return 1' >&2
else
  contains "$out" 'path outside workspace' 'jail: outside path refused (reason, not a crash)'
fi
if out=$(jail ../../etc/passwd); then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'jail: traversal must return 1' >&2
else
  contains "$out" 'path outside workspace' 'jail: ../../ traversal refused'
fi

# --- file tools: temp DB + temp workspace ----------------------------------
TD=$(mktemp -d)
DB=$TD/test.db
db_init
SID=1                     # no FK constraints; a bare id is fine for tests
WORKSPACE=$TD/ws
mkdir -p "$WORKSPACE"
YOLO=1                    # approval gate: tests run non-interactively
mid=1

# write_file: exact bytes roundtrip incl. trailing newline (sentinel check)
out=$(dispatch_tool '{"name":"write_file","args":{"path":"a.txt","content":"one\ntwo\n"}}' "$mid")
contains "$out" '[tool write_file] ' 'write_file: succeeds'
ok "$(cat "$WORKSPACE/a.txt"; printf x)" 'one
two
x' 'write_file: trailing newline preserved (sentinel check)'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE name='write_file' AND approved=1;")" '1' \
  'write_file: approved tool_calls row exists'

# write_file: multibyte content — byte count, not char count
out=$(dispatch_tool '{"name":"write_file","args":{"path":"u.txt","content":"héllo\n"}}' "$mid")
contains "$out" '7 bytes' 'write_file: byte count for multibyte content'

# write_file: refuses overwrite without --yolo / ALLOW_OVERWRITE (DB row kept)
out=$(YOLO=0 dispatch_tool '{"name":"write_file","args":{"path":"a.txt","content":"clobber\n"}}' "$mid" < /dev/null)
contains "$out" 'refusing to overwrite' 'write_file: overwrite refused'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE name='write_file' AND approved=0;")" '1' \
  'write_file: refusal logged with approved=0'
ok "$(cat "$WORKSPACE/a.txt"; printf x)" 'one
two
x' 'write_file: refused overwrite did not touch the file'

# write_file: ALLOW_OVERWRITE lifts the overwrite refusal, gate still applies
out=$(YOLO=0 ALLOW_OVERWRITE=1 dispatch_tool '{"name":"write_file","args":{"path":"a.txt","content":"clobber\n"}}' "$mid" < /dev/null)
if [[ $out == *'refusing to overwrite'* ]]; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'write_file: ALLOW_OVERWRITE must bypass overwrite refusal' >&2
else
  pass=$(( pass + 1 )); log 'ok: write_file ALLOW_OVERWRITE moves past the overwrite refusal'
fi
contains "$out" 'refused] user did not approve' 'write_file: approval gate still applies with ALLOW_OVERWRITE'

# read_file: numbered lines, byte/line counts
out=$(dispatch_tool '{"name":"read_file","args":{"path":"a.txt"}}' "$mid")
contains "$out" '[tool read_file] ' 'read_file: succeeds'
contains "$out" ' 1  one' 'read_file: line numbers included'
contains "$out" '8 bytes, 2 lines' 'read_file: size and line count'

# read_file: the DoD jail case — ../../etc/passwd is refused, not crashed
out=$(dispatch_tool '{"name":"read_file","args":{"path":"../../etc/passwd"}}' "$mid")
contains "$out" '[tool read_file refused] path outside workspace' 'read_file: ../../etc/passwd refused'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE name='read_file' AND approved=0;")" '1' \
  'read_file: jail refusal logged with approved=0'

# read_file: missing file is an error the model can react to
out=$(dispatch_tool '{"name":"read_file","args":{"path":"nope.txt"}}' "$mid")
contains "$out" 'no such file' 'read_file: missing file self-corrects'

# read_file: binary files are kept out of the context
printf 'ab\x00cd' > "$WORKSPACE/bin.dat"
out=$(dispatch_tool '{"name":"read_file","args":{"path":"bin.dat"}}' "$mid")
contains "$out" 'looks binary' 'read_file: NUL byte detected, file not dumped'

# bash_exec: non-interactive without --yolo is denied, not guessed
out=$(YOLO=0 dispatch_tool '{"name":"bash_exec","args":{"cmd":"echo pwned"}}' "$mid" < /dev/null)
contains "$out" 'refused] user did not approve' 'bash_exec: approval gate denies non-interactive'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE name='bash_exec' AND approved=0;")" '1' \
  'bash_exec: denial logged with approved=0'

# edit_file: the sentinel + quoted-replace traps (AGENTS.md step 6)
out=$(dispatch_tool '{"name":"edit_file","args":{"path":"a.txt","find":"two","replace":"TWO"}}' "$mid")
contains "$out" 'replaced 1 of 1 match' 'edit_file: match count reported'
ok "$(cat "$WORKSPACE/a.txt"; printf x)" 'one
TWO
x' 'edit_file: one line changed, trailing newline intact'
contains "$out" '+TWO' 'edit_file: diff shows the changed line'
contains "$out" '-two' 'edit_file: diff shows the removed line'

# edit_file: "&" in the replacement stays literal (bash 5.2 trap)
printf 'beta\n' > "$WORKSPACE/c.txt"
dispatch_tool '{"name":"edit_file","args":{"path":"c.txt","find":"beta","replace":"x&y"}}' "$mid" >/dev/null
ok "$(cat "$WORKSPACE/c.txt"; printf x)" 'x&y
x' 'edit_file: unquoted-& trap avoided (& is literal)'

# edit_file: replace_all
printf 'x\nx\nx\n' > "$WORKSPACE/d.txt"
out=$(dispatch_tool '{"name":"edit_file","args":{"path":"d.txt","find":"x","replace":"y","replace_all":true}}' "$mid")
contains "$out" 'replaced 3 of 3 match' 'edit_file: replace_all hits every match'
ok "$(cat "$WORKSPACE/d.txt"; printf x)" 'y
y
y
x' 'edit_file: replace_all result on disk'

# edit_file: not found -> count 0 + line count, file untouched
printf 'alpha\nbeta\n' > "$WORKSPACE/e.txt"
out=$(dispatch_tool '{"name":"edit_file","args":{"path":"e.txt","find":"nope","replace":"x"}}' "$mid")
contains "$out" 'string not found (0 matches)' 'edit_file: not-found reports 0 matches'
ok "$(cat "$WORKSPACE/e.txt"; printf x)" 'alpha
beta
x' 'edit_file: not-found leaves the file untouched'

# edit_file: jail still applies
out=$(dispatch_tool '{"name":"edit_file","args":{"path":"../e.txt","find":"a","replace":"b"}}' "$mid")
contains "$out" '[tool edit_file refused] path outside workspace' 'edit_file: jail refusal'

# no trailing newline: edit must not add one
printf 'end' > "$WORKSPACE/f.txt"
dispatch_tool '{"name":"edit_file","args":{"path":"f.txt","find":"end","replace":"END"}}' "$mid" >/dev/null
ok "$(cat "$WORKSPACE/f.txt"; printf x)" 'ENDx' 'edit_file: file without trailing newline stays that way'

# multi-line find: 1 match (not N lines), labeled diff, non-contiguous rejected
printf 'line1\nline2\nline3\nline4\n' > "$WORKSPACE/ml.txt"
out=$(dispatch_tool '{"name":"edit_file","args":{"path":"ml.txt","find":"line2\nline3","replace":"LINE2\nLINE3"}}' "$mid")
contains "$out" 'replaced 1 of 1 match' 'edit_file: multi-line find counts as 1 match'
contains "$out" '--- a/ml.txt' 'edit_file: diff header uses a/<path> label'
contains "$out" '+++ b/ml.txt' 'edit_file: diff header uses b/<path> label'
out=$(dispatch_tool '{"name":"edit_file","args":{"path":"ml.txt","find":"line1\nline4","replace":"X"}}' "$mid")
contains "$out" 'string not found (0 matches)' 'edit_file: non-contiguous multi-line find rejected'

# trailing newlines in find/replace args must be preserved (jq -j + sentinel)
printf 'a\n\nb\n' > "$WORKSPACE/nl.txt"
dispatch_tool '{"name":"edit_file","args":{"path":"nl.txt","find":"a\n\n","replace":"a\n"}}' "$mid" >/dev/null
ok "$(cat "$WORKSPACE/nl.txt"; printf x)" 'a
b
x' 'edit_file: preserves trailing newlines in find/replace args'

# malformed tool call audited in tool_calls when DB+SID are active
out=$(dispatch_tool '{"name":"bash_exec","args":{"cmd":"ls"}' "$mid")
contains "$out" 'invalid JSON' 'dispatch (DB): malformed JSON returns error'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE name='malformed' AND approved=0;")" '1' \
  'dispatch (DB): malformed tool call audited with approved=0'

# --- bash_exec: WORKSPACE default, optional jailed cwd, stderr, truncation -
mkdir -p "$WORKSPACE/sub"
out=$(dispatch_tool '{"name":"bash_exec","args":{"cmd":"pwd"}}' "$mid")
contains "$out" "$WORKSPACE" 'bash_exec: runs in WORKSPACE by default'
if [[ $out == *'-- stderr --'* ]]; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'bash_exec: omits -- stderr -- when stderr is empty' >&2
else
  pass=$(( pass + 1 )); log 'ok: bash_exec: omits -- stderr -- when stderr is empty'
fi
out=$(dispatch_tool '{"name":"bash_exec","args":{"cmd":"echo err >&2"}}' "$mid")
contains "$out" '-- stderr --' 'bash_exec: includes -- stderr -- when stderr is non-empty'
out=$(dispatch_tool '{"name":"bash_exec","args":{"cmd":"pwd","cwd":"sub"}}' "$mid")
contains "$out" "$WORKSPACE/sub" 'bash_exec: honors optional jailed args.cwd'
out=$(dispatch_tool '{"name":"bash_exec","args":{"cmd":"pwd","cwd":"../../etc"}}' "$mid")
contains "$out" '[tool bash_exec refused] path outside workspace' 'bash_exec: refuses args.cwd outside WORKSPACE'
out=$(dispatch_tool '{"name":"bash_exec","args":{"cmd":"pwd","cwd":"no_such_dir"}}' "$mid")
contains "$out" 'cwd is not a directory' 'bash_exec: errors cleanly on non-existent cwd'
out=$(MAX_BYTES=10 dispatch_tool '{"name":"bash_exec","args":{"cmd":"printf 0123456789abcdef"}}' "$mid")
contains "$out" '[... truncated after 10 bytes ...]' 'bash_exec: marks truncated stdout'

# --- use_skill (needs $ROOT/skills, $DB, $SID from above) -----------------
out=$(dispatch_tool '{"name":"use_skill","args":{}}' "$mid")
contains "$out" 'missing args.skill' 'use_skill: missing arg self-corrects'

out=$(dispatch_tool '{"name":"use_skill","args":{"skill":"nope"}}' "$mid")
contains "$out" 'unknown skill "nope"' 'use_skill: unknown name reports it'
contains "$out" '- debug:' 'use_skill: unknown name returns the index'

out=$(dispatch_tool '{"name":"use_skill","args":{"skill":"debug"}}' "$mid")
contains "$out" '[skill: debug]' 'use_skill: known skill renders with the [skill:] prefix'
contains "$out" '## Debug protocol' 'use_skill: body below the header is included'
contains "$out" 'smallest possible input' 'use_skill: body content intact'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM tool_calls WHERE name='use_skill' AND approved=1;")" '1' \
  'use_skill: call audited in tool_calls'

# --- extract_thinking (reasoning normalization, build step 8) -------------
source "$ROOT/lib/transport.sh"

# inline tags built by concatenation: editors and output pipelines eat
# literal ones, and this file must stay greppable
tk=$(printf '<%s>' think); ctk=$(printf '</%s>' think)

resp='{"choices":[{"message":{"content":"hi","reasoning_content":"deep thoughts"}}]}'
ok "$(extract_thinking "$resp" 'ignored')" 'deep thoughts' 'thinking: .reasoning_content preferred'

resp='{"choices":[{"message":{"content":"hi","reasoning":"alt field"}}]}'
ok "$(extract_thinking "$resp" 'ignored')" 'alt field' 'thinking: .reasoning fallback field'

resp='{"choices":[{"message":{"content":"plain answer"}}]}'
ok "$(extract_thinking "$resp" 'plain answer')" '' 'thinking: none anywhere -> empty'

# inline-tag fallback: no reasoning fields, trace embedded in the content
content=$(printf 'preamble\n%s\ninline trace\n%s\nfinal answer' "$tk" "$ctk")
resp='{"choices":[{"message":{"content":"ignored"}}]}'
ok "$(extract_thinking "$resp" "$content")" 'inline trace' 'thinking: inline tags dug out of content'

# the :- guard: a successful field extraction must NOT be clobbered by
# the awk fallback (the content ALSO carries inline tags here)
resp='{"choices":[{"message":{"content":"x","reasoning_content":"field wins"}}]}'
ok "$(extract_thinking "$resp" "$content")" 'field wins' 'thinking: :- guard keeps the field extraction'

# --- retry helpers (build step 9: 429/5xx backoff) -------------------------
hdrs=$(mktemp)
printf 'HTTP/1.1 429 Too Many Requests\r\nContent-Type: application/json\r\nRetry-After: 3\r\n' > "$hdrs"
ok "$(retry_after_seconds "$hdrs")" '3' 'retry-after: numeric header found'
printf 'HTTP/2 500\r\nretry-after: 7\r\n' > "$hdrs"
ok "$(retry_after_seconds "$hdrs")" '7' 'retry-after: header name is case-insensitive'
printf 'HTTP/1.1 429\r\nRetry-After: Wed, 21 Oct 2015 07:28:00 GMT\r\n' > "$hdrs"
ok "$(retry_after_seconds "$hdrs")" '' 'retry-after: HTTP-date ignored (falls back to backoff)'
printf 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n' > "$hdrs"
ok "$(retry_after_seconds "$hdrs")" '' 'retry-after: absent header'
rm -f "$hdrs"

ok "$(retry_wait_ms 1 '')" '1000' 'backoff: first retry waits 1x base'
ok "$(retry_wait_ms 2 '')" '2000' 'backoff: second retry doubles'
ok "$(retry_wait_ms 3 '')" '4000' 'backoff: third retry quadruples'
ok "$(retry_wait_ms 1 5)" '5000' 'backoff: Retry-After beats the curve'
ok "$(retry_wait_ms 1 120)" '30000' 'backoff: Retry-After capped at max'
ok "$(BACKOFF_BASE_MS=50 BACKOFF_MAX_MS=200 retry_wait_ms 3 '')" '200' \
  'backoff: env knobs respected and capped'
if retryable_status 429; then pass=$(( pass + 1 )); log 'ok: retryable: 429';
else fail=$(( fail + 1 )); printf 'FAIL %s\n' 'retryable: 429 must retry' >&2; fi
if retryable_status 503; then pass=$(( pass + 1 )); log 'ok: retryable: 5xx';
else fail=$(( fail + 1 )); printf 'FAIL %s\n' 'retryable: 5xx must retry' >&2; fi
if retryable_status 400; then fail=$(( fail + 1 )); printf 'FAIL %s\n' 'retryable: 400 must die immediately' >&2
else pass=$(( pass + 1 )); log 'ok: retryable: 400 not retried'; fi
if retryable_status 200; then fail=$(( fail + 1 )); printf 'FAIL %s\n' 'retryable: 200 not an error' >&2
else pass=$(( pass + 1 )); log 'ok: retryable: 200 not retried'; fi

# --- --diff mode (build step 9) --------------------------------------------
# keep test transcript writes out of the repo
TRANSCRIPT_DIR=$TD/transcripts
mkdir -p "$TRANSCRIPT_DIR"

out=$(DIFF=1 dispatch_tool '{"name":"write_file","args":{"path":"n.txt","content":"new\nline\n"}}' "$mid")
contains "$out" '[tool write_file] ' 'diff-write: create still succeeds'
contains "$out" '--- diff ---' 'diff-write: diff section present in the result'
contains "$out" '+new' 'diff-write: create diff shows added lines'
t="$TRANSCRIPT_DIR/$SID/transcript.log"
contains "$(cat "$t" 2>/dev/null || printf '')" 'diff: ---' \
  'diff-write: diff logged to the transcript'

out=$(DIFF=1 ALLOW_OVERWRITE=1 dispatch_tool '{"name":"write_file","args":{"path":"n.txt","content":"replaced\n"}}' "$mid")
contains "$out" '-new' 'diff-write: overwrite diff shows removed lines'
contains "$out" '+replaced' 'diff-write: overwrite diff shows added lines'
ok "$(cat "$WORKSPACE/n.txt"; printf x)" 'replaced
x' 'diff-write: file contents are the new bytes'

# edit_file: the diff stays in the result (step 6); --diff adds the
# transcript entry
printf 'one\ntwo\n' > "$WORKSPACE/g.txt"
out=$(DIFF=1 dispatch_tool '{"name":"edit_file","args":{"path":"g.txt","find":"two","replace":"TWO"}}' "$mid")
contains "$out" '+TWO' 'diff-edit: result diff unchanged'
contains "$(cat "$t" 2>/dev/null || printf '')" '+TWO' \
  'diff-edit: diff logged to the transcript'

# DIFF off (default): create results stay lean, no transcript diff entry
before=$(wc -c < "$t")
out=$(dispatch_tool '{"name":"write_file","args":{"path":"plain.txt","content":"x\n"}}' "$mid")
if [[ $out == *'--- diff ---'* ]]; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'diff-off: no diff section without DIFF=1' >&2
else
  pass=$(( pass + 1 )); log 'ok: diff-off: no diff section without DIFF=1'
fi
ok "$(wc -c < "$t")" "$before" 'diff-off: transcript untouched without DIFF=1'

# --- ui layer (build step 10) ----------------------------------------------
# The real whiptail is not always installed, and tests have no tty: the
# contract double scripts/fake_whiptail stands in, driven by UI_MODE=whiptail
# (the explicit test seam — auto mode would never open dialogs here).
FAKEBIN=$TD/fakebin
mkdir -p "$FAKEBIN"
ln -s "$ROOT/scripts/fake_whiptail" "$FAKEBIN/whiptail"
export FAKE_WHIPTAIL_STATE=$TD/fw.state
export FAKE_WHIPTAIL_LOG=$TD/fw.log
fwreset() { rm -f -- "$FAKE_WHIPTAIL_STATE" "$FAKE_WHIPTAIL_LOG"; }

ok "$(_ui_clamp 50 200)" '30 100' 'ui: geometry capped at 30x100'
ok "$(_ui_clamp 3 20)" '6 40' 'ui: geometry floored for tiny terminals'
ok "$(_ui_clamp 24 80)" '24 80' 'ui: geometry passes normal sizes through'
if [[ $(ui_geom) =~ ^[0-9]+[[:space:]][0-9]+$ ]]; then
  pass=$(( pass + 1 )); log 'ok: ui: ui_geom prints "ROWS COLS"'
else
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: ui_geom prints ROWS COLS' >&2
fi

if UI_MODE=plain ui_active; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: plain mode must never open dialogs' >&2
else
  pass=$(( pass + 1 )); log 'ok: ui: plain mode never opens dialogs'
fi
if UI_MODE=whiptail PATH="$FAKEBIN:$PATH" ui_active; then
  pass=$(( pass + 1 )); log 'ok: ui: forced whiptail works without a tty (test seam)'
else
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: forced whiptail must use the double' >&2
fi
if ui_active; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: auto mode must stay off without a tty' >&2
else
  pass=$(( pass + 1 )); log 'ok: ui: auto mode stays off without a tty'
fi
if UI_MODE=plain ui_interactive; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: plain non-tty must not count as interactive' >&2
else
  pass=$(( pass + 1 )); log 'ok: ui: plain non-tty is not interactive'
fi
if UI_MODE=whiptail ui_interactive; then
  pass=$(( pass + 1 )); log 'ok: ui: forced dialogs count as interactive'
else
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: forced dialogs must count as interactive' >&2
fi

# menu through the double: tag out, rc 1 on cancel (no set -e death)
fwreset
r=$(UI_MODE=whiptail PATH="$FAKEBIN:$PATH" FAKE_WHIPTAIL_ANSWER=b \
    ui_menu 'pick one' a 'Option A' b 'Option B')
ok "$r" 'b' 'ui: menu returns the chosen tag'
rc=0
UI_MODE=whiptail PATH="$FAKEBIN:$PATH" FAKE_WHIPTAIL_SCRIPT=cancel \
  ui_menu 'pick' a 'Option A' b 'Option B' || rc=$?
ok "$rc" '1' 'ui: menu cancel is rc 1, not a set -e death'

# plain fallbacks (the pipe keeps the env prefix inside its subshell)
r=$(printf '2\n' | UI_MODE=plain ui_menu 'pick' a 'Option A' b 'Option B')
ok "$r" 'b' 'ui: plain menu picks by number'
r=$(printf 'a\n' | UI_MODE=plain ui_menu 'pick' a 'Option A' b 'Option B')
ok "$r" 'a' 'ui: plain menu picks by tag name'
rc=0
r=$(printf '\n' | UI_MODE=plain ui_menu 'pick' a 'Option A' b 'Option B') || rc=$?
ok "$rc" '1' 'ui: plain menu blank input = cancel'
ok "$r" '' 'ui: plain menu cancel prints nothing'

r=$(printf 'sekret\n' | UI_MODE=plain ui_passwordbox 'enter key')
ok "$r" 'sekret' 'ui: plain password entry reads the line'

printf 'orig\n' > "$TD/ed.txt"
rc=0
r=$(UI_MODE=plain ui_editbox "$TD/ed.txt" < /dev/null) || rc=$?
ok "$r" 'orig' 'ui: editbox without a tty prints the text unchanged'
ok "$rc" '1' 'ui: editbox without a tty reports cancelled'

# approve through the double
fwreset
if YOLO=0 UI_MODE=whiptail PATH="$FAKEBIN:$PATH" FAKE_WHIPTAIL_SCRIPT=ok approve 'bash_exec: echo hi'; then
  pass=$(( pass + 1 )); log 'ok: ui: dialog approval passes the gate'
else
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: dialog approval must pass the gate' >&2
fi
if YOLO=0 UI_MODE=whiptail PATH="$FAKEBIN:$PATH" FAKE_WHIPTAIL_SCRIPT=cancel approve 'bash_exec: echo hi'; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: dialog Cancel must deny' >&2
else
  pass=$(( pass + 1 )); log 'ok: ui: dialog Cancel denies'
fi
if YOLO=0 UI_MODE=whiptail PATH="$FAKEBIN:$PATH" FAKE_WHIPTAIL_SCRIPT=esc approve 'bash_exec: echo hi'; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: ESC without details must deny' >&2
else
  pass=$(( pass + 1 )); log 'ok: ui: ESC without details denies'
fi

# ESC escalation: details textbox, then the re-ask gets OK
fwreset
printf 'old line\n' > "$TD/details.txt"
if YOLO=0 UI_MODE=whiptail PATH="$FAKEBIN:$PATH" FAKE_WHIPTAIL_SCRIPT=esc,ok \
   approve 'write_file: a.txt' "$TD/details.txt"; then
  pass=$(( pass + 1 )); log 'ok: ui: ESC escalation re-asks after the details'
else
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: ESC escalation must re-ask then accept' >&2
fi
contains "$(cat "$FAKE_WHIPTAIL_LOG")" '--textbox' 'ui: escalation showed the details in a textbox'
contains "$(cat "$FAKE_WHIPTAIL_LOG")" '--defaultno' 'ui: approval dialog defaults to No'

# YOLO short-circuits before any dialog is drawn
fwreset
if YOLO=1 approve 'anything at all'; then
  pass=$(( pass + 1 )); log 'ok: ui: YOLO skips the gate entirely'
else
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: YOLO must skip the gate' >&2
fi
if [[ -e $FAKE_WHIPTAIL_LOG ]]; then
  fail=$(( fail + 1 )); printf 'FAIL %s\n' 'ui: YOLO must not draw any dialog' >&2
else
  pass=$(( pass + 1 )); log 'ok: ui: YOLO drew no dialog'
fi

# gate wiring through dispatch_tool (the run_turn call path)
fwreset
out=$(YOLO=0 UI_MODE=whiptail PATH="$FAKEBIN:$PATH" FAKE_WHIPTAIL_SCRIPT=cancel \
      dispatch_tool '{"name":"bash_exec","args":{"cmd":"echo gated"}}' "$mid" < /dev/null)
contains "$out" 'refused] user did not approve' 'ui: dialog denial flows through dispatch_tool'
fwreset
out=$(YOLO=0 UI_MODE=whiptail PATH="$FAKEBIN:$PATH" FAKE_WHIPTAIL_SCRIPT=ok \
      dispatch_tool '{"name":"write_file","args":{"path":"ui.txt","content":"via dialog\n"}}' "$mid" < /dev/null)
contains "$out" '[tool write_file] ' 'ui: dialog-approved write succeeds'
ok "$(cat "$WORKSPACE/ui.txt"; printf x)" 'via dialog
x' 'ui: dialog-approved write exact bytes on disk'

# --- @file tagging + 2B-model budget & trimmer safeguards -------------------
printf 'line1\nline2\nline3\nline4\n' > "$WORKSPACE/tagged.txt"
printf '\x00\x01\x02binary' > "$WORKSPACE/bin.dat"

# plain @file with trailing punctuation + deduplication
out=$(CONTEXT_LIMIT=8192 expand_file_tags "Please edit @tagged.txt, and check (@tagged.txt)." 2>/dev/null)
contains "$out" '[attached file: tagged.txt (' 'tags: attaches file with punctuation stripped'
contains "$out" '    1  line1' 'tags: includes numbered line 1'
contains "$out" '    4  line4' 'tags: includes numbered line 4'
ok "$(grep -c '\[attached file: tagged.txt' <<<"$out")" '1' 'tags: deduplicates repeated tag'

# line-range @file:2-3 and single-line @file:3
out=$(CONTEXT_LIMIT=8192 expand_file_tags "Look at @tagged.txt:2-3 please" 2>/dev/null)
contains "$out" '[attached file: tagged.txt lines 2-3 of 4]' 'tags: range header'
contains "$out" '    2  line2' 'tags: range includes line 2'
contains "$out" '    3  line3' 'tags: range includes line 3'
if [[ $out == *'    1  line1'* || $out == *'    4  line4'* ]]; then
  fail=$(( fail + 1 )); printf 'FAIL tags: range leaked out-of-range lines\n' >&2
else
  pass=$(( pass + 1 )); log 'ok: tags: range excludes lines outside 2-3'
fi

out=$(CONTEXT_LIMIT=8192 expand_file_tags "Check @tagged.txt:3" 2>/dev/null)
contains "$out" '[attached file: tagged.txt line 3 of 4]' 'tags: single-line header'
contains "$out" '    3  line3' 'tags: single-line includes line 3'

# email addresses and bare @mentions stay untouched
out=$(CONTEXT_LIMIT=8192 expand_file_tags "Email user@example.com about @TODO" 2>/dev/null)
ok "$out" 'Email user@example.com about @TODO' 'tags: ignores emails and bare @mentions'

# jail enforcement + binary guard
out=$(CONTEXT_LIMIT=8192 expand_file_tags "Read @../../etc/passwd and @bin.dat" 2>/dev/null)
ok "$out" 'Read @../../etc/passwd and @bin.dat' 'tags: refuses outside-workspace and binary files'

# context-budget truncation (small 2B model CONTEXT_LIMIT)
printf '%0.sa' {1..600} > "$WORKSPACE/big.txt"
printf '\n' >> "$WORKSPACE/big.txt"
out=$(CONTEXT_LIMIT=100 expand_file_tags "Check @big.txt" 2>/dev/null)
contains "$out" 'truncated at 150 bytes (context budget)' 'tags: caps attachment to CONTEXT_LIMIT * 3 / 2'
contains "$out" '@big.txt:START-END' 'tags: truncation hint suggests line-range slicing'

# build_context_json: oversized latest message must never be dropped
SID=99
msg_add "$SID" user 'earlier short msg' '' '' >/dev/null
msg_add "$SID" assistant 'earlier reply' '' '' >/dev/null
big_turn="prompt $(printf '%0.sx' {1..400})"
msg_add "$SID" user "$big_turn" '' '' >/dev/null
ctx=$(CONTEXT_LIMIT=50 build_context_json "$SID")
ok "$(jq 'length' <<<"$ctx")" '2' 'trimmer: keeps context note + oversized latest message'
contains "$(jq -r '.[1].content' <<<"$ctx")" 'prompt xxxxx' 'trimmer: latest oversized message preserved'

# ui_banner: startup title + status bar
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws BANNER=0 ui_banner 2>&1)
ok "$out" 'session 7 | profile LOCAL | model qwen3-8b | workspace /tmp/ws  (type /help)' \
  'banner: BANNER=0 prints compact single-line header'
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws BANNER=auto ui_banner 2>&1)
ok "$out" 'session 7 | profile LOCAL | model qwen3-8b | workspace /tmp/ws  (type /help)' \
  'banner: BANNER=auto stays compact when stderr is not a tty'
expected_ver=$(sed -n "s/^VERSION='\([^']*\)'$/\1/p" "$ROOT/mini-harness")
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws VERSION=$expected_ver BANNER=1 COLUMNS=80 ui_banner 2>&1)
contains "$out" '███╗   ███╗██╗███╗   ██╗██╗' 'banner: renders MINI block letters'
contains "$out" '██╗  ██╗ █████╗ ██████╗ ███╗   ██╗███████╗███████╗███████╗' 'banner: renders HARNESS block letters'
contains "$out" "v$expected_ver" 'banner: renders version under logo'
contains "$out" 'session 7 | profile LOCAL | model qwen3-8b | workspace /tmp/ws  (type /help)' 'banner: renders original status line'
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws VERSION=0.2.0 BANNER=1 COLUMNS=80 ui_banner 2>&1)
contains "$out" 'v0.2.0' 'banner: respects VERSION variable'
ok "$("$ROOT/mini-harness" --version)" "mini-harness $expected_ver" 'cli: --version prints version'
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws BANNER=1 COLUMNS=50 ui_banner 2>&1)
ok "$out" 'session 7 | profile LOCAL | model qwen3-8b | workspace /tmp/ws  (type /help)' \
  'banner: falls back to compact header on narrow terminals'
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b THINKING=high WORKSPACE=/tmp/ws BANNER=0 ui_banner 2>&1)
ok "$out" 'session 7 | profile LOCAL | model qwen3-8b | thinking high | workspace /tmp/ws  (type /help)' \
  'banner: shows thinking level in status line when set'
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws ui_prompt_status 2>&1)
ok "$out" '' 'prompt-status: silent when non-tty'
out=$(SID=7 PROFILE=OPENROUTER MODEL=qwen/qwen3-8b THINKING=low WORKSPACE=/tmp/ws PROMPT_STATUS=1 COLUMNS=56 NO_COLOR=1 ui_prompt_status 2>&1)
rule56=$(printf '%*s' 56 '' | tr ' ' '-')
ok "$out" "${rule56}"$'\n''session 7 | profile OPENROUTER | model qwen/qwen3-8b | thinking low | workspace /tmp/ws  (type /help)'$'\n'"${rule56}" \
  'prompt-status: renders current profile/model/thinking when enabled'

# Feature: status-bar-adjustment, example tests (fallback, color, request example)
rule80=$(printf '%*s' 80 '' | tr ' ' '-')
st_env=(SID=7 PROFILE=OPENROUTER MODEL=qwen/qwen3-8b THINKING=low WORKSPACE=/tmp/ws PROMPT_STATUS=1 NO_COLOR=1)
st_line='session 7 | profile OPENROUTER | model qwen/qwen3-8b | thinking low | workspace /tmp/ws  (type /help)'
out=$(env -u COLUMNS "${st_env[@]}" bash -c "source '$ROOT/lib/ui.sh'; ui_prompt_status" 2>&1)
ok "$out" "${rule80}"$'\n'"${st_line}"$'\n'"${rule80}" 'prompt-status: COLUMNS unset falls back to 80'
for badcols in abc '' 0 -5 '12x'; do
  out=$(env "${st_env[@]}" COLUMNS="$badcols" bash -c "source '$ROOT/lib/ui.sh'; ui_prompt_status" 2>&1)
  ok "$out" "${rule80}"$'\n'"${st_line}"$'\n'"${rule80}" "prompt-status: COLUMNS='$badcols' falls back to 80"
done
out=$(env "${st_env[@]}" COLUMNS=56 NO_COLOR=1 bash -c "source '$ROOT/lib/ui.sh'; ui_prompt_status" 2>&1)
ok "$(grep -c $'\033' <<< "$out" || true)" '0' 'prompt-status: NO_COLOR gives no escape sequences'
# the request example: 56 columns, rule / status / rule, no color
rule56=$(printf '%*s' 56 '' | tr ' ' '-')
ok "$(sed -n 1p <<< "$out")" "$rule56" 'prompt-status 56 cols: line 1 is a 56-hyphen rule'
ok "$(sed -n 2p <<< "$out")" "$st_line" 'prompt-status 56 cols: line 2 is the status line'
ok "$(sed -n 3p <<< "$out")" "$rule56" 'prompt-status 56 cols: line 3 is the same rule'
ok "$(wc -l <<< "$out" | tr -d ' ')" '3' 'prompt-status 56 cols: exactly three lines'

# pty: color on wraps each of the three lines in dim ... reset
if command -v script > /dev/null 2>&1; then
  pty_cmd="env -u NO_COLOR TERM=xterm SID=7 PROFILE=OPENROUTER MODEL=qwen/qwen3-8b THINKING=low WORKSPACE=/tmp/ws PROMPT_STATUS=1 COLUMNS=56 bash -c \"source '$ROOT/lib/ui.sh'; ui_prompt_status\""
  pty_out=$(script -qec "$pty_cmd" /dev/null 2>&1 < /dev/null | tr -d '\r' || true)
  ok "$(wc -l <<< "$pty_out" | tr -d ' ')" '3' 'prompt-status pty: three lines'
  dim=$'\033[2m' rst=$'\033[0m'
  # width comes from the pty size when stty reports one, so match any hyphen run
  [[ $(sed -n 1p <<< "$pty_out") =~ ^$'\033'\[2m-+$'\033'\[0m$ ]] && r1=yes || r1=no
  [[ $(sed -n 3p <<< "$pty_out") =~ ^$'\033'\[2m-+$'\033'\[0m$ ]] && r3=yes || r3=no
  ok "$r1" yes 'prompt-status pty: line 1 wrapped in dim...reset'
  ok "$(sed -n 2p <<< "$pty_out")" "${dim}${st_line}${rst}" 'prompt-status pty: line 2 wrapped in dim...reset'
  ok "$r3" yes 'prompt-status pty: line 3 wrapped in dim...reset'
  ok "$(sed -n 1p <<< "$pty_out")" "$(sed -n 3p <<< "$pty_out")" 'prompt-status pty: both rules identical'
fi

# thinking levels: canon, wire formats, set/show
ok "$(thinking_canon med)" 'medium' 'thinking: canon med -> medium'
ok "$(thinking_canon none)" 'off' 'thinking: canon none -> off'
ok "$(thinking_canon default)" '' 'thinking: canon default -> empty'
if thinking_canon ultra >/dev/null 2>&1; then
  fail=$(( fail + 1 )); printf 'FAIL thinking: invalid level should return 1\n' >&2
else
  pass=$(( pass + 1 )); log 'ok: thinking: invalid level rejected'
fi
ok "$(THINKING='' thinking_json)" '{}' 'thinking: unset emits {}'
ok "$(THINKING=high THINKING_FORMAT=reasoning_effort thinking_json)" '{"reasoning_effort":"high"}' \
  'thinking: reasoning_effort format'
ok "$(THINKING=off THINKING_FORMAT=reasoning_effort thinking_json)" '{"reasoning_effort":"none"}' \
  'thinking: reasoning_effort off -> none'
ok "$(THINKING=low THINKING_FORMAT=reasoning thinking_json)" '{"reasoning":{"effort":"low"}}' \
  'thinking: nested reasoning format'
ok "$(THINKING=off THINKING_FORMAT=chat_template_kwargs thinking_json)" '{"chat_template_kwargs":{"enable_thinking":false}}' \
  'thinking: chat_template_kwargs off -> false'
ok "$(THINKING=medium THINKING_FORMAT=chat_template_kwargs thinking_json)" '{"chat_template_kwargs":{"enable_thinking":true}}' \
  'thinking: chat_template_kwargs medium -> true'
ok "$(THINKING=off THINKING_FORMAT=think thinking_json)" '{"think":false}' \
  'thinking: think format off -> false'
ok "$(THINKING=high THINKING_FORMAT=think thinking_json)" '{"think":"high"}' \
  'thinking: think format high'
out=$(PROFILE=LOCAL THINKING=medium THINKING_FORMAT=reasoning_effort thinking_show)
ok "$out" 'thinking for LOCAL: medium (format: reasoning_effort)' 'thinking: thinking_show output'

# Feature: status-bar-adjustment, Property 1: Bug Condition
# With the gate open (PROMPT_STATUS=1), ui_prompt_status must print exactly
# three stderr lines: W hyphens, the ui_status_line text, W hyphens.
test_prompt_status_rules_property() {
  local seed=${UT_SEED:-$RANDOM} i n=100 w sid prof model think ws rule want got first=''
  log "prompt-status rules property: seed=$seed iterations=$n"
  RANDOM=$seed
  local -a levels=('' low medium high off)
  for (( i = 0; i < n; i++ )); do
    w=$(( RANDOM % 400 + 1 ))
    sid=$(( RANDOM % 1000 + 1 ))
    prof="P$RANDOM"; model="vendor/m-$RANDOM:$(( RANDOM % 9 ))b"
    think=${levels[RANDOM % ${#levels[@]}]}
    ws="/tmp/ws$RANDOM"
    rule=$(printf '%*s' "$w" '' | tr ' ' '-')
    want=$(SID=$sid PROFILE=$prof MODEL=$model THINKING=$think WORKSPACE=$ws ui_status_line)
    want="$rule"$'\n'"$want"$'\n'"$rule"
    got=$(SID=$sid PROFILE=$prof MODEL=$model THINKING=$think WORKSPACE=$ws \
          PROMPT_STATUS=1 COLUMNS=$w NO_COLOR=1 ui_prompt_status 2>&1 >/dev/null)
    if [[ $got != "$want" ]]; then
      first="seed=$seed iter=$i W=$w"$'\n'"got:  $got"$'\n'"want: $want"
      break
    fi
  done
  ok "$first" '' 'prompt-status: rule/status/rule block for random inputs (Property 1)'
}
test_prompt_status_rules_property

# Feature: status-bar-adjustment, Property 2: Preservation
# When the gate fails (PROMPT_STATUS=0, or auto without a tty on stdin/stderr),
# ui_prompt_status prints nothing to stdout or stderr. stdin is /dev/null and
# both streams are captured, so the auto gate is closed regardless of how the
# suite itself was started.
test_prompt_status_gate_property() {
  local seed=${UT_SEED:-$RANDOM} i n=100 w sid prof model think ws mode got first=''
  log "prompt-status gate property: seed=$seed iterations=$n"
  RANDOM=$seed
  local -a levels=('' low medium high off) modes=(0 auto)
  for (( i = 0; i < n; i++ )); do
    w=$(( RANDOM % 400 + 1 ))
    sid=$(( RANDOM % 1000 + 1 ))
    prof="P$RANDOM"; model="vendor/m-$RANDOM:$(( RANDOM % 9 ))b"
    think=${levels[RANDOM % ${#levels[@]}]}
    ws="/tmp/ws$RANDOM"
    mode=${modes[i % 2]}
    got=$(SID=$sid PROFILE=$prof MODEL=$model THINKING=$think WORKSPACE=$ws \
          PROMPT_STATUS=$mode COLUMNS=$w ui_prompt_status </dev/null 2>&1)
    if [[ -n $got ]]; then
      first="seed=$seed iter=$i mode=$mode W=$w"$'\n'"got: $got"
      break
    fi
  done
  ok "$first" '' 'prompt-status: silent when gate fails (Property 2)'
}
test_prompt_status_gate_property

# Preservation examples (status-bar-adjustment 3.3, 3.5, 3.6): the banner
# prints no rule lines (no line made only of hyphens) and PROMPT_STATUS=1
# keeps stdout empty; the status block goes to stderr only.
status='session 7 | profile LOCAL | model qwen3-8b | workspace /tmp/ws  (type /help)'
hyphen_lines() { grep -cE '^-+$' <<<"$1" || true; }
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws BANNER=1 COLUMNS=50 ui_banner 2>&1)
ok "$out" "$status" 'banner (COLUMNS=50): output unchanged, header only'
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws BANNER=0 ui_banner 2>&1)
ok "$(hyphen_lines "$out")" '0' 'banner (BANNER=0): no rule lines'
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws BANNER=auto ui_banner 2>&1)
ok "$(hyphen_lines "$out")" '0' 'banner (auto, non-tty): no rule lines'
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws BANNER=1 COLUMNS=80 ui_banner 2>&1)
ok "$(hyphen_lines "$out")" '0' 'banner (BANNER=1 COLUMNS=80): no rule lines'
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws BANNER=1 COLUMNS=50 ui_banner 2>&1)
ok "$(hyphen_lines "$out")" '0' 'banner (COLUMNS=50): no rule lines'
out=$(SID=7 PROFILE=LOCAL MODEL=qwen3-8b WORKSPACE=/tmp/ws PROMPT_STATUS=1 ui_prompt_status 2>/dev/null)
ok "$out" '' 'prompt-status (PROMPT_STATUS=1): nothing on stdout'

# --- delete-session.sh (spec delete-session, task 9.1) ---------------------
# Everything runs against mktemp dirs with explicit --db/--sessions-dir/
# --backup-dir; the real mini-harness.db, sessions/, output/ and
# ~/.local/share/mini-harness-backups are never touched.
DS="$ROOT/delete-session.sh"
DSD=$(mktemp -d)
trap 'rm -rf "$DSD"' EXIT
mkdir -p "$DSD/home" "$DSD/ws"
DS_DB="$DSD/t.db" DS_SES="$DSD/sessions" DS_BK="$DSD/backups"

ds_seed() { # fresh DB with sessions 1 and 2, files for 1, empty backup dir
  rm -rf "$DS_DB" "$DS_SES" "$DS_BK"; mkdir -p "$DS_SES/1/sub" "$DS_BK"
  sqlite3 "$DS_DB" < "$ROOT/schema.sql" >/dev/null
  sqlite3 "$DS_DB" "
    INSERT INTO sessions(id,title,started_at,current_model) VALUES
      (1,'first','2020-01-01 00:00:00','m-one'),(2,'second','2020-01-01 00:00:00','m-two');
    INSERT INTO messages(id,session_id,role,content,created_at) VALUES
      (1,1,'user','hi','2020-01-01 00:00:00'),(2,1,'assistant','yo','2020-01-01 00:00:01'),
      (3,2,'user','other','2020-01-01 00:00:00');
    INSERT INTO tool_calls(session_id,message_id,name) VALUES (1,2,'bash_exec'),(NULL,2,'x'),(2,3,'y');
    INSERT INTO api_calls(session_id,request_json) VALUES (1,'{}'),(2,'{}');
    INSERT INTO session_events(session_id,kind) VALUES (1,'session_start');" >/dev/null
  printf 'log one\n' > "$DS_SES/1/transcript.log"
  printf 'nested\n' > "$DS_SES/1/sub/n.txt"
  printf '\000\377\001bin\n' > "$DS_SES/1/blob.bin"
  printf 'keep\n' > "$DSD/untouched"
}
ds_state() { # fingerprint of db + sessions dir + backup dir
  { sqlite3 "$DS_DB" '.dump' 2>&1; find "$DS_SES" "$DS_BK" 2>&1 | sort; } | cksum
}
ds_run() { # args...; sets ds_rc, ds_out (stdout+stderr); stdin from /dev/null
  ds_rc=0
  ds_out=$(HOME="$DSD/home" XDG_DATA_HOME="$DSD/home/xdg" WORKSPACE="$DSD/ws" \
    bash "$DS" "$@" </dev/null 2>&1) || ds_rc=$?
}
ds_args() { printf '%s\n' --db "$DS_DB" --sessions-dir "$DS_SES" --backup-dir "$DS_BK"; }
ds_cmd() { # extra args...; run with the three explicit temp paths
  local -a a; mapfile -t a < <(ds_args); ds_run "$@" "${a[@]}"
}

# argument validation: nothing may change (Req 1.1-1.6)
ds_seed; before=$(ds_state)
ds_cmd;                                  ok "$ds_rc" 1 'ds: missing id exits 1'
contains "$ds_out" 'sage' 'ds: missing id prints usage'
for bad in 0 -3 abc '1; DROP TABLE sessions' 01; do
  ds_cmd "$bad"; ok "$ds_rc" 1 "ds: bad id '$bad' exits 1"
done
ds_cmd 1 --bogus;                        ok "$ds_rc" 1 'ds: unknown option exits 1'
ds_cmd 1 2;                              ok "$ds_rc" 1 'ds: two ids exit 1'
ds_cmd 99 --yes;                         ok "$ds_rc" 1 'ds: unknown session exits 1'
ds_run 1 --db "$DSD/missing.db" --sessions-dir "$DS_SES" --backup-dir "$DS_BK"
ok "$ds_rc" 1 'ds: missing DB exits 1'
[[ ! -e $DSD/missing.db ]]; ok "$?" 0 'ds: missing DB is not created'
ok "$(ds_state)" "$before" 'ds: invalid invocations leave db/sessions/backups unchanged'
ds_cmd --help;                           ok "$ds_rc" 0 'ds: --help exits 0'
contains "$ds_out" 'sage' 'ds: --help prints usage'
ds_cmd -h;                               ok "$ds_rc" 0 'ds: -h exits 0'
ok "$(ds_state)" "$before" 'ds: help leaves state unchanged'

# summary and --dry-run (Req 2.1, 2.3)
ds_cmd 1 --dry-run;                      ok "$ds_rc" 0 'ds: --dry-run exits 0'
contains "$ds_out" 'first' 'ds: summary shows title'
contains "$ds_out" 'm-one' 'ds: summary shows model'
contains "$ds_out" '2020-01-01' 'ds: summary shows start time'
contains "$ds_out" 'messages:       2' 'ds: summary shows message count'
contains "$ds_out" 'tool_calls:     2' 'ds: summary counts tool_calls by session_id or message_id'
contains "$ds_out" 'api_calls:      1' 'ds: summary shows api_calls count'
contains "$ds_out" 'session_events: 1' 'ds: summary shows session_events count'
contains "$ds_out" "$DS_BK/session-1-" 'ds: summary shows backup path'
contains "$ds_out" "$DS_SES/1" 'ds: summary shows session dir'
[[ $ds_out != *'confirm'* ]]; ok "$?" 0 'ds: --dry-run does not prompt'
ok "$(ds_state)" "$before" 'ds: --dry-run changes nothing, writes no backup'

# confirmation (Req 3.4, 3.5)
ds_cmd 1;                                ok "$ds_rc" 3 'ds: non-tty without --yes exits 3'
ok "$(ds_state)" "$before" 'ds: refusal writes no backup, db unchanged'
ds_cmd 1 --yes;                          ok "$ds_rc" 0 'ds: --yes proceeds'
ok "$(sqlite3 "$DS_DB" 'select count(*) from sessions where id=1')" 0 'ds: --yes deleted the session'
ok "$(sqlite3 "$DS_DB" 'select count(*) from messages where session_id=2')" 1 'ds: other session kept'
[[ ! -e $DS_SES/1 ]]; ok "$?" 0 'ds: session dir removed'

# backup contents, modes, unique names (Req 4.3, 4.4, 5.4, 5.5)
ds_seed
ds_cmd 1 --yes; ok "$ds_rc" 0 'ds: delete for backup test'
mapfile -t bks < <(find "$DS_BK" -maxdepth 1 -name 'session-1-*.json')
ok "${#bks[@]}" 1 'ds: exactly one backup file'
bk=${bks[0]:-/nonexistent}
case $(basename "$bk") in session-1-[0-9]*.json) r=ok;; *) r=bad;; esac
ok "$r" ok 'ds: backup name has id and timestamp'
jq -e . "$bk" >/dev/null 2>&1; ok "$?" 0 'ds: backup parses'
ok "$(jq -r '.source_db' "$bk")" "$DS_DB" 'ds: backup records source db path'
[[ $(jq -r '.backed_up_at' "$bk") == 20* ]]; ok "$?" 0 'ds: backup records backup time'
ok "$(jq -c '.tables|map_values(length)' "$bk")" \
   '{"sessions":1,"messages":2,"tool_calls":2,"api_calls":1,"session_events":1}' 'ds: per-table counts'
ok "$(jq -r '.tables.messages[0].content' "$bk")" hi 'ds: full column values kept'
ok "$(jq -r '[.files[].path]|sort|join(",")' "$bk")" 'blob.bin,sub/n.txt,transcript.log' 'ds: every file incl. nested'
ok "$(jq -r '.files[]|select(.path=="blob.bin")|.b64' "$bk" | base64 -d | od -An -tx1 | tr -d ' \n')" \
   '00ff0162696e0a' 'ds: binary file byte-exact'
ok "$(jq -r '.files[]|select(.path=="sub/n.txt")|.b64' "$bk" | base64 -d)" nested 'ds: nested file content'
ok "$(stat -c %a "$bk")" 600 'ds: backup file mode 600'
# fresh dir is created 0700
ds_seed; rm -rf "$DS_BK"
ds_cmd 1 --yes; ok "$ds_rc" 0 'ds: delete with absent backup dir'
ok "$(stat -c %a "$DS_BK")" 700 'ds: backup dir created mode 700'
# a later backup never overwrites an earlier one
ds_seed
ds_cmd 1 --yes
sqlite3 "$DS_DB" "INSERT INTO sessions(id,title) VALUES (1,'again'); INSERT INTO messages(session_id,role,content) VALUES (1,'user','z');"
ds_cmd 1 --yes; ok "$ds_rc" 0 'ds: second delete of same id'
ok "$(find "$DS_BK" -maxdepth 1 -name 'session-1-*.json' | wc -l | tr -d ' ')" 2 'ds: two backups of same id have unique names'

# default backup dir is outside the repo; dry-run creates nothing there (Req 5.1, 5.7)
ds_seed
ds_run 1 --dry-run --db "$DS_DB" --sessions-dir "$DS_SES"
ok "$ds_rc" 0 'ds: dry-run with default backup dir'
contains "$ds_out" "$DSD/home/xdg/mini-harness-backups/session-1-" 'ds: default dir is $XDG_DATA_HOME/mini-harness-backups'
[[ $ds_out != *"$ROOT/output"* ]]; ok "$?" 0 'ds: default never uses output/'
[[ $DSD/home/xdg != "$ROOT"* ]]; ok "$?" 0 'ds: default dir is outside the repo'
[[ ! -e $DSD/home/xdg ]]; ok "$?" 0 'ds: dry-run did not create default backup dir'
grep -q 'mini-harness-backups' "$DS"; ok "$?" 0 'ds: script names the mini-harness-backups default'

# backup dir inside the repo or workspace is rejected (Req 5.3)
ds_seed; before=$(ds_state)
ds_run 1 --yes --db "$DS_DB" --sessions-dir "$DS_SES" --backup-dir "$ROOT/ds-test-never-created"
ok "$ds_rc" 1 'ds: backup dir inside repo rejected'
[[ ! -e $ROOT/ds-test-never-created ]]; ok "$?" 0 'ds: repo-internal backup dir not created'
ds_run 1 --yes --db "$DS_DB" --sessions-dir "$DS_SES" --backup-dir "$DSD/ws/bk"
ok "$ds_rc" 1 'ds: backup dir inside workspace rejected'
[[ ! -e $DSD/ws/bk ]]; ok "$?" 0 'ds: workspace-internal backup dir not created'
ok "$(ds_state)" "$before" 'ds: rejected backup dir leaves db and sessions unchanged'

# conventions and isolation (Req 5.6, 5.8, 9.1, 9.2)
# (lib/migrate.sh is exempt: it writes the one-time pre-AUTOINCREMENT DB backup)
if grep -rniE 'mini-harness-backups|backup[-_]dir|delete-session' "$ROOT/mini-harness" "$ROOT"/lib/ --exclude=migrate.sh >/dev/null 2>&1; then r=found; else r=none; fi
ok "$r" none 'ds: mini-harness and lib/ never reference the backup dir'
if grep -qi 'python' "$DS"; then r=found; else r=none; fi
ok "$r" none 'ds: no python in delete-session.sh'
grep -qxF 'set -euo pipefail' "$DS"; ok "$?" 0 'ds: header has set -euo pipefail'
grep -qxF "IFS=\$'\\n\\t'" "$DS"; ok "$?" 0 'ds: header has IFS=$'"'"'\n\t'"'"
bash -n "$DS"; ok "$?" 0 'ds: bash -n delete-session.sh'
if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  git -C "$ROOT" check-ignore -q session-1-backup-x.json; ok "$?" 0 'ds: git ignores session-*-backup-*.json'
fi


# --- AUTOINCREMENT ids + one-time migration (spec delete-session, task 13.1) --
# Only temp DBs; XDG_DATA_HOME/MH_BACKUP_DIR point at temp dirs.
MG=$(mktemp -d)
export XDG_DATA_HOME=$MG/xdg
OLD_SCHEMA=$MG/old_schema.sql
git -C "$ROOT" show HEAD:schema.sql 2>/dev/null | sed 's/PRIMARY KEY AUTOINCREMENT/PRIMARY KEY/' > "$OLD_SCHEMA" || true
[[ -s $OLD_SCHEMA ]] || sed 's/PRIMARY KEY AUTOINCREMENT/PRIMARY KEY/' "$ROOT/schema.sql" > "$OLD_SCHEMA"
mg_old_db() { # $1 = path ; old-schema DB, sessions 1,5; messages/events; WAL on
  rm -f "$1" "$1"-wal "$1"-shm
  sqlite3 "$1" < "$OLD_SCHEMA" >/dev/null
  sqlite3 "$1" "INSERT INTO sessions(id,title) VALUES(1,'a'),(5,'b');
    INSERT INTO messages(id,session_id,role,content) VALUES(3,1,'user','x'),(9,5,'user','y');
    INSERT INTO tool_calls(id,session_id,name) VALUES(4,5,'t');
    INSERT INTO session_events(id,session_id,kind) VALUES(2,5,'session_start');"
}
mg_dump() { sqlite3 "$1" "SELECT 's',id,title FROM sessions UNION ALL SELECT 'm',id,content FROM messages UNION ALL SELECT 't',id,name FROM tool_calls UNION ALL SELECT 'e',id,kind FROM session_events ORDER BY 1,2;"; }

# fresh DB gets AUTOINCREMENT on all five tables; ids are not reused
DB=$MG/fresh.db; db_init
n=$(sqlite3 "$DB" "SELECT count(*) FROM sqlite_master WHERE type='table' AND sql LIKE '%AUTOINCREMENT%' AND name IN ('sessions','messages','tool_calls','api_calls','session_events');")
ok "$n" 5 'autoinc: fresh schema has AUTOINCREMENT on five tables'
PROFILE=p MODEL=m BASE_URL=u
session_new one; session_new two; hi=$SID
sqlite3 "$DB" "DELETE FROM sessions WHERE id=$hi;"
session_new three
ok "$(( SID > hi ))" 1 'autoinc: id after deleting the highest session is strictly higher'
mid=$(msg_add "$SID" user hi "" ""); sqlite3 "$DB" "DELETE FROM messages WHERE id=$mid;"
mid2=$(msg_add "$SID" user hi "" "")
ok "$(( mid2 > mid ))" 1 'autoinc: message ids are not reused either'

# old-schema DB migrates: rows/ids kept, sequence >= max id, backup 0600, WAL kept
DB=$MG/old.db; mg_old_db "$DB"; sqlite3 "$DB" "PRAGMA journal_mode=WAL;" >/dev/null
before=$(mg_dump "$DB")
export MH_BACKUP_DIR=$MG/bk
WORKSPACE=$MG/ws
db_init 2>/dev/null
ok "$(mg_dump "$DB")" "$before" 'migrate: every row and id kept'
ok "$(sqlite3 "$DB" "SELECT seq FROM sqlite_sequence WHERE name='sessions';")" 5 'migrate: sessions sequence = max id'
ok "$(sqlite3 "$DB" "SELECT seq FROM sqlite_sequence WHERE name='messages';")" 9 'migrate: messages sequence = max id'
ok "$(sqlite3 "$DB" "PRAGMA journal_mode;")" wal 'migrate: WAL mode kept'
ok "$(sqlite3 "$DB" "SELECT count(*) FROM pragma_foreign_key_check;")" 0 'migrate: foreign_key_check clean'
bk=("$MG"/bk/mini-harness-pre-autoincrement-*.db)
ok "${#bk[@]}" 1 'migrate: one pre-migration backup written'
ok "$(stat -c %a "${bk[0]}")" 600 'migrate: backup file mode 0600'
ok "$(stat -c %a "$MG/bk")" 700 'migrate: backup dir mode 0700'
ok "$(mg_dump "${bk[0]}")" "$before" 'migrate: backup holds the pre-migration rows'
ok "$(sqlite3 "${bk[0]}" "SELECT count(*) FROM sqlite_master WHERE sql LIKE '%AUTOINCREMENT%';")" 0 'migrate: backup has the OLD schema'
sqlite3 "$DB" "DELETE FROM sessions WHERE id=5;"; session_new after
ok "$(( SID > 5 ))" 1 'migrate: deleted max id (5) is not reused after migration'

# second run is a no-op (no new backup, same rows)
db_init 2>/dev/null
bk=("$MG"/bk/mini-harness-pre-autoincrement-*.db)
ok "${#bk[@]}" 1 'migrate: second run writes no second backup'

# failure path: blocker table makes the rebuild fail -> DB unchanged, rc 1
DB=$MG/fail.db; mg_old_db "$DB"; sqlite3 "$DB" "CREATE TABLE messages_new(x);"
before=$(sqlite3 "$DB" ".dump")
rc=0; migrate_autoincrement 2>/dev/null || rc=$?
ok "$rc" 1 'migrate: failure returns 1'
ok "$(sqlite3 "$DB" ".dump")" "$before" 'migrate: failure rolls back and leaves DB unchanged'
# backup dir inside the repo is refused before anything is touched
DB=$MG/refuse.db; mg_old_db "$DB"; before=$(sqlite3 "$DB" ".dump")
rc=0; MH_BACKUP_DIR=$ROOT/should-not-exist migrate_autoincrement 2>/dev/null || rc=$?
ok "$rc" 1 'migrate: backup dir inside repo is refused'
[[ ! -e $ROOT/should-not-exist ]]; ok "$?" 0 'migrate: refused backup dir not created'
ok "$(sqlite3 "$DB" ".dump")" "$before" 'migrate: refusal leaves DB unchanged'
bash -n "$ROOT/lib/migrate.sh"; ok "$?" 0 'migrate: bash -n lib/migrate.sh'
unset MH_BACKUP_DIR XDG_DATA_HOME
rm -rf "$MG"

# cleanup
rm -rf "$TD"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 )) || exit 1
