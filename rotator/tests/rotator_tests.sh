#!/usr/bin/env bash
# rotator_tests.sh — offline tests for the Qwen free model rotator.
# Usage: bash rotator/tests/rotator_tests.sh   (exits non-zero on any failure)
set -euo pipefail
IFS=$'\n\t'
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
die() { printf 'rotator_tests: %s\n' "$*" >&2; exit 1; }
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

TD=$(mktemp -d)
trap 'rm -rf "$TD"' EXIT

# --- scaffold checks (task 1) ---
R="$ROOT/rotator"
[[ -d $R/lib ]] || die "rotator/lib missing"
contains "$(cat "$R/.gitignore")" 'rotator.db*' 'scaffold: .gitignore ignores rotator.db*'
contains "$(cat "$R/.gitignore")" 'rotator.env' 'scaffold: .gitignore ignores rotator.env'
contains "$(cat "$R/.gitignore")" 'rotator.log' 'scaffold: .gitignore ignores rotator.log'
if command -v sqlite3 >/dev/null; then
  sqlite3 "$TD/s.db" < "$R/schema.sql" >/dev/null
  ok "$(sqlite3 "$TD/s.db" "SELECT group_concat(name) FROM pragma_table_info('models');")" \
    'id,model_id,model_type,priority,exhausted,exhausted_at,expires_on' 'scaffold: schema columns'
fi
contains "$(cat "$R/rotator.env.example")" 'BASE_URL_QWENFREE=http://127.0.0.1:8099/v1' 'scaffold: QWENFREE profile documented'

# --- task 2.1: config, logging, db init, validators ---
test_rot_core() {
  local d=$TD/core out rc
  mkdir -p "$d"
  printf '# c\nQWEN_API_KEY="sekret-123"\nROTATOR_PORT=9000\nBOGUS=1\n' > "$d/r.env"
  out=$( ROTATOR_ENV=$d/r.env ROTATOR_DB=$d/x/r.db ROTATOR_LOG=$d/r.log ROTATOR_PORT= \
    bash -c 'set -euo pipefail; IFS=$'"'"'\n\t'"'"'; source "$1"; rot_load_config
      rot_db_init; rot_log "key is $QWEN_API_KEY"
      printf "%s %s %s\n" "$ROTATOR_PORT" "$ROTATOR_CONTINUE" "$ROTATOR_TIMEOUT"
      rot_valid_type code && rot_valid_type audio && rot_valid_type text-to-speech && ! rot_valid_type bogus && rot_valid_id a/b:c.d-1 \
        && ! rot_valid_id "x;y" && ! rot_valid_id "" && echo valid' \
    _ "$R/lib/rotator.sh" 2>"$d/err" )
  ok "$out" $'9000 continue 120\nvalid' 'rot: config defaults/file + validators'
  [[ -f $d/x/r.db ]] && ok yes yes 'rot: db created' || ok no yes 'rot: db created'
  ok "$(cat "$d/err" "$d/r.log" | grep -c sekret || true)" "0" 'rot: key never logged'
  rc=0; QWEN_API_KEY= ROTATOR_ENV=$d/none bash -c 'source "$1"; rot_load_config' _ "$R/lib/rotator.sh" \
    2>"$d/e2" || rc=$?
  ok "$rc" 1 'rot: missing key exits 1'
  contains "$(cat "$d/e2")" QWEN_API_KEY 'rot: missing key names variable'
}
test_rot_core

# --- task 2.2: selection, marking, quota check, rewrite, errors ---
test_rot_helpers() {
  local d=$TD/help out
  mkdir -p "$d"
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority) VALUES
    ('a','code',1),('b','code',2),('c','text',3);"
  printf 'x The free quota has been exhausted y' > "$d/q.txt"
  printf 'other' > "$d/o.txt"
  out=$( ROTATOR_DB=$d/r.db ROTATOR_CONTINUE=go bash -c 'set -euo pipefail; IFS=$'"'"'\n\t'"'"'
      source "$1"; d=$2
      rot_select code; echo; rot_mark a; rot_select code; echo
      rot_mark b; rot_select code || echo none; rot_select bogus || echo bad
      rot_mark "x;y" || echo badid; rot_count; rot_count text
      rot_is_quota 429 "$d/q.txt" && echo q1
      rot_is_quota 200 "$d/q.txt" || echo q2
      rot_is_quota 500 "$d/q.txt" || echo q3
      rot_is_quota 400 "$d/o.txt" || echo q4
      rot_rewrite "{\"model_type\":\"code\",\"model\":\"auto\",\"t\":1,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}" m 1
      rot_error_json "boom" e' _ "$R/lib/rotator.sh" "$d" 2>&1 )
  ok "$out" "a
b
none
bad
badid
3
1
q1
q2
q3
q4
{\"model\":\"m\",\"t\":1,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"user\",\"content\":\"go\"}]}
{\"error\":{\"message\":\"boom\",\"type\":\"rotator_error\",\"param\":null,\"code\":\"e\"}}" 'rot: select/mark/count/quota/rewrite/error'
}
test_rot_helpers

# --- task 2.3: Property 6 ---
# Feature: qwen-free-model-rotator, Property 6: Selection matches the reference filter
# Validates: Requirements 3.1, 3.2
test_prop6_selection() {
  local d=$TD/p6 seed=${ROT_SEED:-$RANDOM} out
  mkdir -p "$d"
  log "prop6 seed=$seed (override with ROT_SEED)"
  out=$( ROTATOR_DB=$d/r.db bash -c 'set -euo pipefail; IFS=$'"'"'\n\t'"'"'
    source "$1"; schema=$2; seed=$3
    RANDOM=$seed
    types=(text code image video multimodal audio decision embedding ocr roleplay text-to-speech translation)
    for (( it = 1; it <= 120; it++ )); do
      rm -f "$ROTATOR_DB" "$ROTATOR_DB"-wal "$ROTATOR_DB"-shm
      sqlite3 "$ROTATOR_DB" < "$schema" >/dev/null
      n=$(( RANDOM % 9 )); rows="[]"; sql=""
      # unique priorities (shuffled) so the expected winner is unambiguous
      mapfile -t prios < <(shuf -i 1-50 -n "$n" --random-source=<(yes "$seed$it"))
      for (( i = 0; i < n; i++ )); do
        t=${types[RANDOM % ${#types[@]}]}; ex=$(( RANDOM % 3 == 0 ))
        rows=$(jq -c --arg id "m$i" --arg t "$t" --argjson p "${prios[i]}" --argjson e "$ex" \
          ". + [{id:\$id,t:\$t,p:\$p,e:\$e}]" <<<"$rows")
        sql+="INSERT INTO models(model_id,model_type,priority,exhausted) VALUES(\"m$i\",\"$t\",${prios[i]},$ex);"
      done
      [[ -z $sql ]] || sqlite3 "$ROTATOR_DB" "$sql"
      q=${types[RANDOM % ${#types[@]}]}
      (( RANDOM % 6 )) || q=""          # absent requested type means text
      want_t=${q:-text}
      want=$(jq -r --arg t "$want_t" \
        "[.[] | select(.t == \$t and .e == 0)] | sort_by(.p) | (.[0].id // \"\")" <<<"$rows")
      rc=0; got=$(rot_select "$want_t") || rc=$?
      if [[ -z $want ]]; then
        [[ $rc -ne 0 && -z $got ]] && continue
      else
        [[ $rc -eq 0 && $got == "$want" ]] && continue
      fi
      printf "FAIL seed=%s iter=%s type=%s\n  rows=%s\n  got=%q (rc=%s) want=%q\n" \
        "$seed" "$it" "$want_t" "$rows" "$got" "$rc" "$want"
      exit 1
    done
    printf ok' _ "$R/lib/rotator.sh" "$R/schema.sql" "$seed" 2>&1 ) || true
  ok "$out" ok "prop6: rot_select matches jq reference (120 iterations, seed $seed)"
}
test_prop6_selection

# Feature: qwen-free-model-rotator, Property 8: Quota detection is exact
test_prop8_quota() {
  local seed=${ROT_SEED:-$RANDOM$RANDOM} i n bad=0 st body want got phrase f
  local -a words=(alpha "quota" "free" "has been" exhausted "The free quota" '{"error":' '}' $'\n' ' ' 'x' "403"
                  "the free quota has been exhausted" "The free quota has been exhaust" "The  free quota has been exhausted")
  local -a codes=(200 201 204 301 302 304 400 401 403 404 429 499 500 502 503 399 500 100)
  phrase='The free quota has been exhausted'
  f=$TD/p8.body
  RANDOM=$seed
  log "prop8 seed=$seed (set ROT_SEED to reproduce)"
  for (( i = 0; i < 150; i++ )); do
    if (( RANDOM % 3 == 0 )); then st=$(( RANDOM % 600 )); else st=${codes[RANDOM % ${#codes[@]}]}; fi
    body=
    for (( n = RANDOM % 5; n > 0; n-- )); do body+=${words[RANDOM % ${#words[@]}]}; done
    (( RANDOM % 2 )) && body+=$phrase
    for (( n = RANDOM % 5; n > 0; n-- )); do body+=${words[RANDOM % ${#words[@]}]}; done
    printf '%s' "$body" > "$f"
    # independent reference: arithmetic range check plus glob substring match
    want=1
    if (( st >= 400 && st <= 499 )) && [[ $body == *"$phrase"* ]]; then want=0; fi
    got=0; ROTATOR_DB=$TD/p8.db bash -c 'source "$1"; rot_is_quota "$2" "$3"' _ "$R/lib/rotator.sh" "$st" "$f" || got=$?
    if [[ $got != "$want" ]]; then
      bad=$(( bad + 1 ))
      printf 'prop8 FAIL seed=%s iter=%d status=%s body=%q got_rc=%s want_rc=%s\n' "$seed" "$i" "$st" "$body" "$got" "$want" >&2
      break
    fi
  done
  ok "$bad" 0 'prop8: rot_is_quota iff 4xx and phrase (150 iterations)'
}
test_prop8_quota

# Feature: qwen-free-model-rotator, Property 7: Request rewriting changes only the intended fields
test_prop7_rewrite() {
  local seed=${ROT_SEED:-$RANDOM} i n k j body id cont text got want bad=0
  local -a chars=(a b Z 7 ' ' '"' '\' '/' é '{' '}' '$' "'" '&' '.')
  local -a roles=(user assistant system)
  local -a extra_keys=(temperature stream top_k max_tokens stop user seed tools)
  printf '[test] prop7 seed=%s (override with ROT_SEED)\n' "$seed" >&2
  RANDOM=$seed
  rnd_str() { local s='' len=$(( RANDOM % 8 )) q; for (( q=0; q<len; q++ )); do s+=${chars[RANDOM % ${#chars[@]}]}; done; printf '%s' "$s"; }
  for (( i=0; i<120; i++ )); do
    # random messages array (0-4 entries) plus random extra fields
    n=$(( RANDOM % 5 )); body=$(jq -nc '{messages: []}')
    for (( j=0; j<n; j++ )); do
      body=$(jq -c --arg r "${roles[RANDOM % 3]}" --arg c "$(rnd_str)" '.messages += [{role:$r,content:$c}]' <<<"$body")
    done
    for k in "${extra_keys[@]}"; do
      (( RANDOM % 2 )) || continue
      body=$(jq -c --arg k "$k" --argjson v "$RANDOM" --arg s "$(rnd_str)" \
        '.[$k] = (if $v % 3 == 0 then $v elif $v % 3 == 1 then $s else {"n":[$v,null,true],"s":$s} end)' <<<"$body")
    done
    (( RANDOM % 2 )) && body=$(jq -c --arg m "$(rnd_str)" '.model_type=$m' <<<"$body")
    (( RANDOM % 2 )) && body=$(jq -c --arg m "$(rnd_str)" '.model=$m' <<<"$body")
    id="m$RANDOM/$(( RANDOM % 9 )):x-1"; cont=$(( RANDOM % 2 )); text="t$(rnd_str)"  # non-empty: empty falls back to the default "continue"
    got=$(ROTATOR_CONTINUE=$text bash -c 'source "$1"; rot_rewrite "$2" "$3" "$4"' _ "$R/lib/rotator.sh" "$body" "$id" "$cont" | jq -cS .)
    # independent reference: object arithmetic instead of del/update-assignment
    want=$(jq -cS --arg id "$id" --arg t "$text" --argjson cont "$cont" \
      'with_entries(select(.key != "model_type" and .key != "model" and .key != "messages"))
       + {model: $id, messages: (.messages + (if $cont == 1 then [{role:"user",content:$t}] else [] end))}' <<<"$body")
    if [[ $got != "$want" ]]; then
      bad=$(( bad + 1 ))
      printf 'FAIL prop7 seed=%s iter=%d\n  body: %s\n  id=%s cont=%s text=%q\n  got:  %s\n  want: %s\n' \
        "$seed" "$i" "$body" "$id" "$cont" "$text" "$got" "$want" >&2
      break
    fi
  done
  ok "$bad" 0 "prop7: rewrite changes only intended fields (120 iterations, seed $seed)"
}
test_prop7_rewrite

# --- task 6.1: rotator-handle HTTP parsing, routing, models endpoint ---
test_handle_basic() {
  local d=$TD/h61 out big
  mkdir -p "$d"
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority) VALUES
    ('m-b','text',2),('m-a','code',1),('m-c','image',3);"
  hreq() { # $1 = raw request ; runs the handler with no socket
    printf '%b' "$1" | QWEN_API_KEY=dummy ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db \
      ROTATOR_LOG=$d/h.log "$R/rotator-handle" 2>/dev/null
  }
  out=$(hreq 'GET /v1/models HTTP/1.1\r\nHost: x\r\n\r\n')
  contains "$out" 'HTTP/1.1 200 OK' 'handle: models 200'
  contains "$out" 'Connection: close' 'handle: Connection: close'
  contains "$out" 'Content-Type: application/json' 'handle: content type'
  ok "$(jq -c '[.data[].id]' <<<"${out#*$'\r\n\r\n'}")" '["m-a","m-b","m-c"]' 'handle: models in priority order'
  ok "$(jq -r '.object, .data[0].object' <<<"${out#*$'\r\n\r\n'}" | paste -sd,)" 'list,model' 'handle: models shape'
  ok "$(grep -ao 'Content-Length: [0-9]*' <<<"$out" | tr -d '\r')" \
    "Content-Length: $(printf '%s' "${out#*$'\r\n\r\n'}" | wc -c)" 'handle: Content-Length is body bytes'
  out=$(hreq 'get /nope HTTP/1.1\r\n\r\n')
  contains "$out" 'HTTP/1.1 404 Not Found' 'handle: unknown route 404'
  contains "$out" '"type":"rotator_error"' 'handle: 404 is OpenAI-shaped'
  out=$(hreq 'POST /v1/chat/completions HTTP/1.1\r\ncontent-LENGTH: 3\r\n\r\n{x}')
  contains "$out" 'HTTP/1.1 400' 'handle: content-length header is case-insensitive, bad JSON 400'
  out=$(hreq 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: 25000000\r\n\r\n')
  contains "$out" 'HTTP/1.1 413' 'handle: oversized body 413'
  out=$(hreq 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: 50\r\n\r\n{}')
  contains "$out" 'HTTP/1.1 400' 'handle: short body 400'
  out=$(hreq 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: abc\r\n\r\n')
  contains "$out" 'HTTP/1.1 400' 'handle: bad Content-Length 400'
  big=$(QWEN_API_KEY= ROTATOR_ENV=$d/none "$R/rotator-handle" </dev/null 2>&1 || true)
  contains "$big" 'QWEN_API_KEY' 'handle: missing key names variable'
}
test_handle_basic

# --- task 3.1: rotator-models import/add/list/reset ---
test_rot_models_cli() {
  local d=$TD/cli out rc M="$R/rotator-models"
  mkdir -p "$d"
  export ROTATOR_DB=$d/r.db
  printf '# c\n\na  code\n  b\ttext  \r\nc multimodal\n' > "$d/ok.txt"
  out=$(env -u QWEN_API_KEY "$M" import "$d/ok.txt" 2>&1)
  ok "$out" "imported 3 models" 'models: import without API key'
  ok "$("$M" list)" $'1\ta\tcode\n2\tb\ttext\n3\tc\tmultimodal' 'models: list priority order'
  sqlite3 "$ROTATOR_DB" "UPDATE models SET exhausted=1, exhausted_at='T' WHERE model_id IN ('a','b');"
  contains "$("$M" list)" $'a\tcode\texhausted T' 'models: list shows exhausted'
  printf 'c text\na code\n' > "$d/re.txt"
  "$M" import "$d/re.txt" >/dev/null
  ok "$(sqlite3 "$ROTATOR_DB" "SELECT group_concat(model_id||model_type||priority||exhausted,',') FROM (SELECT * FROM models ORDER BY model_id);")" \
     'acode21,btext21,ctext10' 'models: upsert keeps flags, no duplicates'
  # bad file: names the line, DB unchanged
  printf 'x text\ny bogus\n' > "$d/bad.txt"
  rc=0; out=$("$M" import "$d/bad.txt" 2>&1) || rc=$?
  contains "$out" 'line 2' 'models: bad line number reported'
  ok "$rc" 1 'models: bad import exits 1'
  ok "$(sqlite3 "$ROTATOR_DB" 'SELECT count(*) FROM models;')" 3 'models: bad import leaves DB unchanged'
  rc=0; "$M" add z badtype >/dev/null 2>&1 || rc=$?
  ok "$rc" 1 'models: add rejects bad type'
  "$M" add z video >/dev/null
  ok "$("$M" list | tail -n1)" $'3\tz\tvideo' 'models: add appends at end'
  "$M" reset a >/dev/null
  ok "$(sqlite3 "$ROTATOR_DB" "SELECT group_concat(model_id) FROM models WHERE exhausted=1;")" b 'models: reset one'
  rc=0; out=$("$M" reset nope 2>&1) || rc=$?
  contains "$out" 'no such model' 'models: reset unknown id'
  "$M" reset >/dev/null
  ok "$(sqlite3 "$ROTATOR_DB" 'SELECT count(*) FROM models WHERE exhausted=1;')" 0 'models: reset all'
  unset ROTATOR_DB
}
test_rot_models_cli

# --- task 6.2: validation and the rotation loop (examples, against mock_qwen.py) ---
start_mock() { # $1 = port ; env MOCK_* inherited ; waits until it listens
  python3 "$ROOT/rotator/tests/mock_qwen.py" "$1" 2>/dev/null &
  MOCK_PIDS+=($!)
  local i
  for i in $(seq 50); do
    (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return 0
    sleep 0.1
  done
  die "mock did not start on $1"
}
free_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])'; }
MOCK_PIDS=()
trap 'kill "${MOCK_PIDS[@]}" 2>/dev/null || true; rm -rf "$TD"' EXIT

test_handle_chat() {
  local d=$TD/h62 out body p1 p2 p3 req
  mkdir -p "$d"; : > "$d/ex.txt"
  p1=$(free_port); p2=$(free_port); p3=$(free_port)
  MOCK_EXHAUSTED_FILE=$d/ex.txt MOCK_LOG=$d/m.log start_mock "$p1"
  MOCK_FORCE_STATUS=500 MOCK_FORCE_BODY='{"error":"boom"}' start_mock "$p2"
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority) VALUES
    ('c1','code',1),('c2','code',2),('t1','text',3),('i1','image',4);"
  creq() { # $1 = JSON body, $2 = upstream port ; runs the handler, prints raw response
    printf 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: %d\r\n\r\n%s' "${#1}" "$1" |
      QWEN_API_KEY=sentinel-key ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/h.log \
      ROTATOR_CONTINUE=go ROTATOR_TIMEOUT=10 \
      ROTATOR_UPSTREAM=http://127.0.0.1:$2/compatible-mode/v1 "$R/rotator-handle" 2>/dev/null
  }
  rbody() { printf '%s' "${1#*$'\r\n\r\n'}"; }
  # 400 cases
  out=$(creq 'not json' "$p1")
  contains "$out" 'HTTP/1.1 400' 'chat: invalid JSON 400'
  out=$(creq '{"messages":[],"stream":true}' "$p1")
  contains "$out" 'HTTP/1.1 400' 'chat: stream:true 400'
  contains "$out" 'streaming is not supported by the rotator' 'chat: stream message'
  out=$(creq '{"messages":[],"model_type":"bogus"}' "$p1")
  contains "$out" 'HTTP/1.1 400' 'chat: invalid type 400'
  contains "$out" 'text, code, image, video, multimodal, audio, decision, embedding, ocr, roleplay, text-to-speech, translation' 'chat: invalid type lists valid types'
  # plain success: default type text, model_type stripped, bearer seen by mock
  req='{"model":"auto","messages":[{"role":"user","content":"hi"}],"temperature":0.5}'
  out=$(creq "$req" "$p1")
  contains "$out" 'HTTP/1.1 200' 'chat: success 200'
  ok "$(rbody "$out" | jq -r .model)" t1 'chat: default type text routed to t1'
  ok "$(tail -n1 "$d/m.log" | jq -r '.headers.Authorization')" 'Bearer sentinel-key' 'chat: bearer header seen by mock'
  ok "$(tail -n1 "$d/m.log" | jq -c '.body|fromjson|.messages|length')" 1 'chat: no continue on first try'
  # rotation: c1 exhausted -> c2, continue appended once, quota error hidden
  printf 'c1\n' > "$d/ex.txt"
  out=$(creq '{"messages":[{"role":"user","content":"hi"}],"model_type":"code"}' "$p1")
  contains "$out" 'HTTP/1.1 200' 'chat: rotation ends 200'
  ok "$(rbody "$out" | jq -r .model)" c2 'chat: rotated to c2'
  [[ $out != *'free quota'* ]] && ok y y 'chat: quota error hidden' || ok n y 'chat: quota error hidden'
  ok "$(tail -n1 "$d/m.log" | jq -c '.body|fromjson|[.model,(.messages|last),has("model_type")]')" \
     '["c2",{"role":"user","content":"go"},false]' 'chat: continue appended, model_type removed'
  ok "$(sqlite3 "$d/r.db" "SELECT group_concat(model_id) FROM models WHERE exhausted=1;")" c1 'chat: c1 flagged'
  contains "$(cat "$d/h.log")" 'exhausted model=c1' 'chat: exhaustion logged'
  contains "$(cat "$d/h.log")" 'route type=code model=c2' 'chat: route logged'
  [[ $(grep -c sentinel-key "$d/h.log") == 0 ]] && ok y y 'chat: key not in log' || ok n y 'chat: key not in log'
  # all exhausted: bounded, 429 naming the type
  printf 'c1\nc2\n' > "$d/ex.txt"
  out=$(creq '{"messages":[],"model_type":"code"}' "$p1")
  contains "$out" 'HTTP/1.1 429' 'chat: all exhausted 429'
  ok "$(rbody "$out" | jq -r .error.code)" all_exhausted 'chat: all_exhausted code'
  contains "$(rbody "$out" | jq -r .error.message)" code 'chat: all_exhausted names the type'
  out=$(creq '{"messages":[],"model_type":"video"}' "$p1")
  contains "$out" 'HTTP/1.1 429' 'chat: type with no rows 429'
  # other upstream error passes through, no flag change
  sqlite3 "$d/r.db" "UPDATE models SET exhausted=0, exhausted_at=NULL;"
  out=$(creq '{"messages":[],"model_type":"text"}' "$p2")
  ok "$(head -n1 <<<"$out" | cut -c10-12)" 500 'chat: upstream status 500'
  ok "$(rbody "$out")" '{"error":"boom"}' 'chat: upstream 500 body unchanged'
  ok "$(sqlite3 "$d/r.db" 'SELECT count(*) FROM models WHERE exhausted=1;')" 0 'chat: 500 sets no flag'
  # unreachable upstream: 502, no flag change
  out=$(creq '{"messages":[],"model_type":"text"}' "$p3")
  contains "$out" 'HTTP/1.1 502' 'chat: closed port 502'
  contains "$out" 'cannot reach Qwen API' 'chat: 502 message'
  ok "$(sqlite3 "$d/r.db" 'SELECT count(*) FROM models WHERE exhausted=1;')" 0 'chat: 502 sets no flag'
}
test_handle_chat

# Feature: qwen-free-model-rotator, Property 1: Invalid model types are rejected
# Validates: Requirements 1.5, 3.6 (CLI half; the HTTP 400 half is covered by task 6.2)
test_prop1_invalid_types() {
  local d=$TD/p1 seed=${ROT_SEED:-$RANDOM$RANDOM} i n t before after rc bad=0 M="$R/rotator-models"
  local -a chars=(a b t e x T E X ' ' $'\t' $'\n' ';' "'" '"' '\' '$' '`' '(' ')' '|' '&' '*' '%' '-' '_' '/' '.' '0' é)
  local -a near=(Text TEXT 'text ' ' text' 'text;' 'texts' tex codes Code CODE ' ' '' image2 vid multi
                multimodal2 'text|code' "text'" 'x; DROP TABLE models;--' '$(id)' '`id`' '*' '%' "' OR '1'='1" 'text'$'\n')
  mkdir -p "$d"
  RANDOM=$seed
  log "prop1 seed=$seed (override with ROT_SEED)"
  export ROTATOR_DB=$d/r.db
  rm -f "$ROTATOR_DB"
  printf 'seed1 text\nseed2 code\n' > "$d/seed.txt"
  "$M" import "$d/seed.txt" >/dev/null
  for (( i = 0; i < 120; i++ )); do
    if (( RANDOM % 3 == 0 )); then
      t=${near[RANDOM % ${#near[@]}]}
    else
      t=''
      for (( n = RANDOM % 10; n > 0; n-- )); do t+=${chars[RANDOM % ${#chars[@]}]}; done
    fi
    case $t in text|code|image|video|multimodal|audio|decision|embedding|ocr|roleplay|text-to-speech|translation) t+='_';; esac   # keep the input outside the valid types
    before=$(sqlite3 "$ROTATOR_DB" 'SELECT * FROM models ORDER BY id;')
    rc=0; bash -c 'source "$1"; rot_valid_type "$2"' _ "$R/lib/rotator.sh" "$t" 2>/dev/null || rc=$?
    if (( rc == 0 )); then
      bad=1; printf 'prop1 FAIL seed=%s iter=%d: rot_valid_type accepted %q\n' "$seed" "$i" "$t" >&2; break
    fi
    rc=0; "$M" add "p1m$i" "$t" >/dev/null 2>&1 || rc=$?
    after=$(sqlite3 "$ROTATOR_DB" 'SELECT * FROM models ORDER BY id;')
    if (( rc == 0 )) || [[ $before != "$after" ]]; then
      bad=1; printf 'prop1 FAIL seed=%s iter=%d: add rc=%s (db changed: %s) type=%q\n' \
        "$seed" "$i" "$rc" "$([[ $before == "$after" ]] && echo no || echo yes)" "$t" >&2; break
    fi
  done
  unset ROTATOR_DB
  ok "$bad" 0 "prop1: invalid types rejected, DB unchanged (120 iterations, seed $seed)"
}
test_prop1_invalid_types

# Feature: qwen-free-model-rotator, Property 2: Adding a model twice keeps one row with the latest values
# Validates: Requirements 1.6
test_prop2_upsert() {
  local d=$TD/p2 seed=${ROT_SEED:-$RANDOM} out
  mkdir -p "$d"
  log "prop2 seed=$seed (override with ROT_SEED)"
  out=$( ROTATOR_DB=$d/r.db bash -c 'set -euo pipefail; IFS=$'"'"'\n\t'"'"'
    M=$1; schema=$2; seed=$3
    RANDOM=$seed
    types=(text code image video multimodal audio decision embedding ocr roleplay text-to-speech translation)
    chars=(a b c d e f g 0 1 2 3 . _ : / -)
    for (( it = 1; it <= 100; it++ )); do
      rm -f "$ROTATOR_DB" "$ROTATOR_DB"-wal "$ROTATOR_DB"-shm
      sqlite3 "$ROTATOR_DB" < "$schema" >/dev/null
      id=m; len=$(( 1 + RANDOM % 12 ))
      for (( i = 0; i < len; i++ )); do id+=${chars[RANDOM % ${#chars[@]}]}; done
      t1=${types[RANDOM % ${#types[@]}]}; t2=${types[RANDOM % ${#types[@]}]}
      n_before=$(( RANDOM % 4 )); n_between=$(( RANDOM % 4 ))
      # reference: CLI gives every add priority max(existing)+1, so the
      # second add of the id lands after everything added so far
      for (( i = 0; i < n_before; i++ )); do "$M" add "o$i" text >/dev/null; done
      "$M" add "$id" "$t1" >/dev/null
      for (( i = 0; i < n_between; i++ )); do "$M" add "p$i" code >/dev/null; done
      "$M" add "$id" "$t2" >/dev/null
      want_prio=$(( n_before + 1 + n_between + 1 ))
      want_total=$(( n_before + n_between + 1 ))
      cnt=$(sqlite3 "$ROTATOR_DB" "SELECT count(*) FROM models WHERE model_id=\"$id\";")
      total=$(sqlite3 "$ROTATOR_DB" "SELECT count(*) FROM models;")
      row=$(sqlite3 "$ROTATOR_DB" "SELECT model_type||\" \"||priority FROM models WHERE model_id=\"$id\";")
      # n_between == 0: the re-add still moves to max+1 (its own old slot counts)
      (( n_between > 0 )) || want_prio=$(( n_before + 2 ))
      if [[ $cnt == 1 && $total == "$want_total" && $row == "$t2 $want_prio" ]]; then continue; fi
      printf "FAIL seed=%s iter=%s id=%s t1=%s t2=%s before=%s between=%s\n  rows_for_id=%s total=%s (want %s) row=%q want=%q\n" \
        "$seed" "$it" "$id" "$t1" "$t2" "$n_before" "$n_between" "$cnt" "$total" "$want_total" "$row" "$t2 $want_prio"
      exit 1
    done
    printf ok' _ "$R/rotator-models" "$R/schema.sql" "$seed" 2>&1 ) || true
  ok "$out" ok "prop2: add twice keeps one row with latest type (100 iterations, seed $seed)"
}
test_prop2_upsert

# Feature: qwen-free-model-rotator, Property 3: Import then list round trip
# Validates: Requirements 2.1, 2.2, 6.5 (CLI half; /v1/models order is task 8.1)
test_prop3_roundtrip() {
  local seed=${ROT_SEED:-$RANDOM$RANDOM} d=$TD/p3 M="$R/rotator-models" it i n k t len ws
  local want got file bad=0
  local -a types=(text code image video multimodal audio decision embedding ocr roleplay text-to-speech translation) idch=(a b c Z 7 . _ : / -)
  mkdir -p "$d"
  export ROTATOR_DB=$d/r.db
  RANDOM=$seed
  log "prop3 seed=$seed (override with ROT_SEED)"
  for (( it = 1; it <= 100; it++ )); do
    rm -f "$ROTATOR_DB" "$ROTATOR_DB"-wal "$ROTATOR_DB"-shm
    n=$(( RANDOM % 9 )); want=''; file=''
    for (( i = 0; i < n; i++ )); do
      # unique ids (prefix m<i>-), so file order is the only possible priority order
      len=$(( 1 + RANDOM % 6 )); k="m$i-"
      while (( len-- > 0 )); do k+=${idch[RANDOM % ${#idch[@]}]}; done
      while (( RANDOM % 3 == 0 )); do file+=$'\n'; done
      (( RANDOM % 3 )) || file+="# comment $RANDOM ${types[RANDOM % ${#types[@]}]}"$'\n'
      ws=$(( RANDOM % 2 )); t=${types[RANDOM % ${#types[@]}]}
      (( ws )) && file+='  '
      file+="$k"
      if (( RANDOM % 2 )); then file+=$'\t'; else file+=' '; fi
      file+="$t"
      (( ws )) && file+='  '
      file+=$'\n'
      want+="$(( i + 1 ))"$'\t'"$k"$'\t'"$t"$'\n'
    done
    printf '%s' "$file" > "$d/in.txt"
    want=${want%$'\n'}
    "$M" import "$d/in.txt" >/dev/null 2>&1 || true
    got=$("$M" list 2>&1 || true)
    if [[ $got != "$want" ]]; then
      bad=$(( bad + 1 ))
      printf 'prop3 FAIL seed=%s iter=%d\n  input: %q\n  got:  %q\n  want: %q\n' \
        "$seed" "$it" "$file" "$got" "$want" >&2
      break
    fi
  done
  unset ROTATOR_DB
  ok "$bad" 0 "prop3: import then list round trip (100 iterations, seed $seed)"
}
test_prop3_roundtrip

# --- task 3.6: Property 5 ---
# Feature: qwen-free-model-rotator, Property 5: A malformed import changes nothing
# Validates: Requirements 2.5
test_prop5_atomic_import() {
  local d=$TD/p5 seed=${ROT_SEED:-$RANDOM$RANDOM} M="$R/rotator-models"
  local it n k pos kind ln i bad out rc before after hdr ok_all=1
  local types=(text code image video multimodal audio decision embedding ocr roleplay text-to-speech translation)
  local badtypes=(bogus Text CODE code2 txt x - 1)
  local badchars=(';' "'" '"' '$' '`' '(' ')' '*' '!' '|' '&' '<' '>' '\' '%' '?')
  local -a lines
  mkdir -p "$d"
  log "prop5 seed=$seed (override with ROT_SEED)"
  RANDOM=$seed
  for (( it = 1; it <= 100; it++ )); do
    rm -f "$d"/r.db "$d"/r.db-wal "$d"/r.db-shm
    # pre-existing DB contents, some exhausted, so "unchanged" is observable
    export ROTATOR_DB=$d/r.db
    sqlite3 "$ROTATOR_DB" < "$R/schema.sql" >/dev/null
    n=$(( RANDOM % 5 ))
    for (( i = 0; i < n; i++ )); do
      sqlite3 "$ROTATOR_DB" "INSERT INTO models(model_id,model_type,priority,exhausted,exhausted_at) VALUES('old$i','${types[RANDOM % ${#types[@]}]}',$((i + 1)),$((RANDOM % 2)),'T$i');"
    done
    # valid list (some ids overlap the old rows so an upsert would be visible)
    k=$(( RANDOM % 7 + 1 )); lines=()
    for (( i = 0; i < k; i++ )); do
      if (( RANDOM % 3 == 0 && n > 0 )); then bad="old$(( RANDOM % n ))"; else bad="new$i-$RANDOM"; fi
      lines+=("$bad ${types[RANDOM % ${#types[@]}]}")
    done
    # one malformed line at a random position
    kind=$(( RANDOM % 4 ))
    case $kind in
      0) bad="m$RANDOM ${badtypes[RANDOM % ${#badtypes[@]}]}";;
      1) bad="m${badchars[RANDOM % ${#badchars[@]}]}$RANDOM ${types[RANDOM % ${#types[@]}]}";;
      2) bad="m$RANDOM";;
      3) bad="m$RANDOM ${types[RANDOM % ${#types[@]}]} extra$RANDOM";;
    esac
    pos=$(( RANDOM % (k + 1) ))
    hdr=$(( RANDOM % 2 ))              # optional leading comment shifts line numbers
    {
      (( hdr )) && printf '# list\n'
      for (( i = 0; i < pos; i++ )); do printf '%s\n' "${lines[i]}"; done
      printf '%s\n' "$bad"
      for (( i = pos; i < k; i++ )); do printf '%s\n' "${lines[i]}"; done
    } > "$d/in.txt"
    ln=$(( pos + 1 + hdr ))
    before=$(sqlite3 "$ROTATOR_DB" '.dump models')
    rc=0; out=$("$M" import "$d/in.txt" 2>&1) || rc=$?
    after=$(sqlite3 "$ROTATOR_DB" '.dump models')
    if (( rc == 0 )) || [[ $out != *"line $ln:"* ]] || [[ $before != "$after" ]]; then
      ok_all=0
      printf 'FAIL prop5 seed=%s iter=%s rc=%s want-line=%s\n  out=%q\n  input:\n%s\n  before:\n%s\n  after:\n%s\n' \
        "$seed" "$it" "$rc" "$ln" "$out" "$(cat "$d/in.txt")" "$before" "$after" >&2
      break
    fi
  done
  unset ROTATOR_DB
  ok "$ok_all" 1 "prop5: malformed import exits non-zero, names line, DB unchanged (100 iterations, seed $seed)"
}
test_prop5_atomic_import


# Feature: qwen-free-model-rotator, Property 4: Reset clears exactly the requested flags
# Validates: Requirements 2.3, 2.4
test_prop4_reset() {
  local d=$TD/p4 seed=${ROT_SEED:-$RANDOM} out
  mkdir -p "$d"
  log "prop4 seed=$seed (override with ROT_SEED)"
  out=$( ROTATOR_DB=$d/r.db bash -c 'set -euo pipefail; IFS=$'"'"'\n\t'"'"'
    schema=$1; seed=$2; M=$3; db=$ROTATOR_DB
    RANDOM=$seed
    snap() { sqlite3 -json "$db" "SELECT model_id, exhausted, exhausted_at FROM models ORDER BY id;" | jq -c "[.[]?]"; }
    for (( it = 1; it <= 120; it++ )); do
      rm -f "$db" "$db"-wal "$db"-shm
      sqlite3 "$db" < "$schema" >/dev/null
      n=$(( 1 + RANDOM % 8 )); sql=""
      for (( i = 0; i < n; i++ )); do
        if (( RANDOM % 2 )); then at="T$RANDOM"; sql+="INSERT INTO models(model_id,model_type,priority,exhausted,exhausted_at) VALUES(\"m$i\",\"text\",$((i+1)),1,\"$at\");"
        else sql+="INSERT INTO models(model_id,model_type,priority) VALUES(\"m$i\",\"text\",$((i+1)));"; fi
      done
      sqlite3 "$db" "$sql"
      before=$(snap)
      if (( RANDOM % 4 )); then
        id="m$(( RANDOM % n ))"; mode="reset $id"
        want=$(jq -c --arg id "$id" "map(if .model_id == \$id then .exhausted = 0 | .exhausted_at = null else . end)" <<<"$before")
        "$M" reset "$id" >/dev/null 2>&1 || { printf "FAIL seed=%s iter=%s: %s exited non-zero\n  before=%s\n" "$seed" "$it" "$mode" "$before"; exit 1; }
      else
        mode="reset (all)"
        want=$(jq -c "map(.exhausted = 0 | .exhausted_at = null)" <<<"$before")
        "$M" reset >/dev/null 2>&1 || { printf "FAIL seed=%s iter=%s: %s exited non-zero\n  before=%s\n" "$seed" "$it" "$mode" "$before"; exit 1; }
      fi
      got=$(snap)
      [[ $got == "$want" ]] && continue
      printf "FAIL seed=%s iter=%s: %s\n  before=%s\n  got=   %s\n  want=  %s\n" "$seed" "$it" "$mode" "$before" "$got" "$want"
      exit 1
    done
    printf ok' _ "$R/schema.sql" "$seed" "$R/rotator-models" 2>&1 ) || true
  ok "$out" ok "prop4: reset clears exactly requested flags (120 iterations, seed $seed)"
}
test_prop4_reset

# Feature: qwen-free-model-rotator, Property 10: Rotation is bounded by the number of models
# Validates: Requirements 4.2, 4.6, 4.8
test_prop10_bounded_rotation() {
  local d=$TD/p10 seed=${ROT_SEED:-$RANDOM$RANDOM} port it n k t sql i out calls ex other want
  local types=(text code image video multimodal audio decision embedding ocr roleplay text-to-speech translation)
  mkdir -p "$d"; port=$(free_port)
  MOCK_ALWAYS_EXHAUSTED=1 MOCK_LOG=$d/m.log start_mock "$port"
  RANDOM=$seed
  log "prop10 seed=$seed"
  for (( it = 1; it <= 100; it++ )); do
    n=$(( RANDOM % 9 )); t=${types[RANDOM % ${#types[@]}]}; k=$(( RANDOM % 7 ))
    rm -f "$d/r.db" "$d/r.db-wal" "$d/r.db-shm" "$d/m.log"; : > "$d/m.log"
    sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
    sql=""
    for (( i = 0; i < n; i++ )); do
      sql+="INSERT INTO models(model_id,model_type,priority) VALUES('t$i','$t',$((i+1)));"
    done
    for (( i = 0; i < k; i++ )); do   # extra models of other types
      local ot=${types[RANDOM % ${#types[@]}]}
      [[ $ot == "$t" ]] && ot=${types[(RANDOM % (${#types[@]} - 1) + 1 + $(printf '%s\n' "${types[@]}" | grep -nx "$t" | cut -d: -f1) - 1) % ${#types[@]}]}
      sql+="INSERT INTO models(model_id,model_type,priority) VALUES('o$i','$ot',$((100+i)));"
    done
    sqlite3 "$d/r.db" "$sql"
    local body="{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"model_type\":\"$t\"}"
    out=$(printf 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: %d\r\n\r\n%s' "${#body}" "$body" |
      QWEN_API_KEY=k ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/h.log \
      ROTATOR_CONTINUE=go ROTATOR_TIMEOUT=10 \
      ROTATOR_UPSTREAM=http://127.0.0.1:$port/compatible-mode/v1 "$R/rotator-handle" 2>/dev/null) || true
    calls=$(grep -c '' "$d/m.log" || true)
    ex=$(sqlite3 "$d/r.db" "SELECT count(*) FROM models WHERE model_type='$t' AND exhausted=1;")
    other=$(sqlite3 "$d/r.db" "SELECT count(*) FROM models WHERE model_type<>'$t' AND exhausted=1;")
    want=$(head -n1 <<<"$out" | cut -c10-12)
    if (( calls > n )) || [[ $want != 429 ]] || [[ $(printf '%s' "${out#*$'\r\n\r\n'}" | jq -r .error.code 2>/dev/null) != all_exhausted ]] \
       || (( ex != n )) || (( other != 0 )); then
      fail=$(( fail + 1 ))
      printf 'FAIL prop10 seed=%s iter=%s: type=%s n=%s extras=%s calls=%s status=%s exhausted=%s other_exhausted=%s\n' \
        "$seed" "$it" "$t" "$n" "$k" "$calls" "$want" "$ex" "$other" >&2
      return 0
    fi
  done
  pass=$(( pass + 1 )); log "ok: prop10: rotation bounded (100 iterations, seed $seed)"
}
test_prop10_bounded_rotation

# --- task 7: rotator-serve ---
test_serve() {
  local d=$TD/serve out rc pm ps spid resp i
  mkdir -p "$d"
  # missing key refuses to start and names the variable
  rc=0; out=$(env -u QWEN_API_KEY ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/s.log \
    "$R/rotator-serve" 2>&1) || rc=$?
  ok "$(( rc != 0 ))" 1 'serve: missing key exits non-zero'
  contains "$out" QWEN_API_KEY 'serve: missing key names QWEN_API_KEY'
  # live start against the mock
  command -v socat >/dev/null || { log "skip serve live test: no socat"; return 0; }
  pm=$(free_port); ps=$(free_port)
  start_mock "$pm"
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority) VALUES ('t1','text',1);"
  QWEN_API_KEY=sentinel-key ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/s.log \
    ROTATOR_PORT=$ps ROTATOR_TIMEOUT=10 \
    ROTATOR_UPSTREAM=http://127.0.0.1:$pm/compatible-mode/v1 "$R/rotator-serve" >/dev/null 2>&1 &
  spid=$!; MOCK_PIDS+=("$spid")
  for i in $(seq 50); do
    (exec 3<>"/dev/tcp/127.0.0.1/$ps") 2>/dev/null && break
    sleep 0.1
  done
  resp=$(curl -sS --max-time 15 -X POST -H 'Content-Type: application/json' \
    -d '{"messages":[{"role":"user","content":"hi"}]}' "http://127.0.0.1:$ps/v1/chat/completions" 2>&1 || true)
  kill "$spid" 2>/dev/null || true
  ok "$(jq -r '.model' <<<"$resp" 2>/dev/null || printf bad)" t1 'serve: live POST proxied to t1'
}
test_serve

# Feature: qwen-free-model-rotator, Property 9: Other upstream errors pass through and set no flags
# Validates: Requirements 4.7
test_prop9_passthrough_errors() {
  local d=$TD/p9 seed=${ROT_SEED:-$RANDOM} port it st body n i out got before after req bad=0
  local alpha='abcdefghijklmnopqrstuvwxyz ABCXYZ0123456789{}:",.-_/'
  mkdir -p "$d"
  log "prop9 seed=$seed (override with ROT_SEED)"
  RANDOM=$seed
  port=$(free_port)
  MOCK_CONTROL_FILE=$d/ctl.json start_mock "$port"
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority,exhausted,exhausted_at) VALUES
    ('t1','text',1,1,'T1'),('t2','text',2,0,NULL),('t3','text',3,0,NULL);"
  for (( it = 1; it <= 120; it++ )); do
    if (( RANDOM % 2 )); then st=$(( 400 + RANDOM % 100 )); else st=$(( 500 + RANDOM % 100 )); fi
    n=$(( RANDOM % 40 )); body=""
    for (( i = 0; i < n; i++ )); do body+=${alpha:RANDOM % ${#alpha}:1}; done
    jq -n --argjson s "$st" --arg b "$body" '{status:$s,body:$b}' > "$d/ctl.json"
    before=$(sqlite3 "$d/r.db" "SELECT group_concat(model_id||exhausted||ifnull(exhausted_at,'-')) FROM models;")
    out=$(printf 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: 41\r\n\r\n%s' \
            '{"messages":[],"model_type":"text","x":1}' |
      QWEN_API_KEY=k ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/h.log \
      ROTATOR_CONTINUE=go ROTATOR_TIMEOUT=10 \
      ROTATOR_UPSTREAM=http://127.0.0.1:$port/compatible-mode/v1 "$R/rotator-handle" 2>/dev/null || true
      printf x)                     # sentinel: $() would strip the trailing \n of an empty body
    out=${out%x}
    got=$(head -n1 <<<"$out" | cut -c10-12)
    after=$(sqlite3 "$d/r.db" "SELECT group_concat(model_id||exhausted||ifnull(exhausted_at,'-')) FROM models;")
    if [[ $got != "$st" || ${out#*$'\r\n\r\n'} != "$body" || $before != "$after" ]]; then
      bad=1
      printf 'FAIL prop9 seed=%s iter=%s status=%s body=%q\n  got status=%s out=%q\n  flags before=%s after=%s\n' \
        "$seed" "$it" "$st" "$body" "$got" "$out" "$before" "$after" >&2
      break
    fi
  done
  ok "$bad" 0 "prop9: other upstream errors pass through, flags unchanged (120 iterations, seed $seed)"
}
test_prop9_passthrough_errors

# Feature: qwen-free-model-rotator, Property 11: Successful responses pass through unchanged
test_prop11_success_passthrough() {
  local d=$TD/p11 seed=${ROT_SEED:-$RANDOM$RANDOM} port it n=120 bad=0 i k
  local -a models=('' 'qwen3-coder-plus' 'ünï/çödé 模型' '日本語 🚀' 'a"b\c' $'tab\there' 'x y  z' 'Qwen/Qwen3-8B:free' 'null' '{"nested":1}' '\u00e9')
  local -a texts=('' 'hello' $'line1\nline2\n' 'ünïcödé 你好 🎉' '"quoted" \ back\slash' $'\ttabs\t' '<>&' '   ' 'ends with space ')
  mkdir -p "$d"; RANDOM=$seed
  log "prop11 seed=$seed (override with ROT_SEED)"
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority) VALUES ('t1','text',1);"
  port=$(free_port)
  MOCK_FORCE_STATUS=200 MOCK_FORCE_BODY_FILE=$d/body.bin start_mock "$port"
  for (( it = 1; it <= n; it++ )); do
    local m=${models[RANDOM % ${#models[@]}]} t=${texts[RANDOM % ${#texts[@]}]} extra
    extra=$(jq -nc --argjson k $(( RANDOM % 4 )) '[range($k)|{"i":.,"s":"v\(.)"}]')
    case $(( RANDOM % 3 )) in
      0) jq -nc --arg m "$m" --arg t "$t" --argjson x "$extra" \
           '{id:"c",object:"chat.completion",model:$m,choices:[{index:0,message:{role:"assistant",content:$t}}],x:$x}' ;;
      1) jq -n --arg m "$m" --arg t "$t" --argjson x "$extra" \
           '{model:$m,choices:[{message:{content:$t}}],x:$x}' ;;   # pretty: raw newlines + trailing newline
      2) jq -nj --arg m "$m" --arg t "$t" '{"model":$m,"u":$t}' ;;  # no trailing newline
    esac > "$d/body.bin"
    printf 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}' |
      QWEN_API_KEY=dummy ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/h.log \
      ROTATOR_CONTINUE=go ROTATOR_TIMEOUT=10 \
      ROTATOR_UPSTREAM=http://127.0.0.1:$port/compatible-mode/v1 "$R/rotator-handle" > "$d/resp.bin" 2>/dev/null || true
    k=$(python3 - "$d/resp.bin" "$d/body.bin" <<'PY'
import re, sys
r = open(sys.argv[1], "rb").read(); want = open(sys.argv[2], "rb").read()
head, sep, body = r.partition(b"\r\n\r\n")
cl = re.search(rb"(?im)^Content-Length:\s*(\d+)\s*$", head)
if not head.startswith(b"HTTP/1.1 200"): print("status", head[:40])
elif body != want: print("body differs: got %r want %r" % (body[:80], want[:80]))
elif not cl or int(cl.group(1)) != len(body): print("Content-Length mismatch")
else: print("ok")
PY
)
    [[ $k == ok ]] && continue
    bad=$(( bad + 1 ))
    printf 'FAIL prop11 seed=%s iter=%s model=%q: %s\n' "$seed" "$it" "$m" "$k" >&2
    break
  done
  ok "$bad" 0 "prop11: 200 body passes through byte-identical ($n iterations, seed $seed)"
}
test_prop11_success_passthrough

# --- task 8.2: smoke checks ---
test_smoke() {
  local f n out
  for f in rotator-handle rotator-models rotator-serve lib/rotator.sh tests/rotator_tests.sh; do
    if bash -n "$R/$f" 2>/dev/null; then ok 0 0 "smoke: bash -n $f"; else ok 1 0 "smoke: bash -n $f"; fi
  done
  for f in rotator-handle rotator-models rotator-serve; do
    ok "$(grep -c '^set -euo pipefail' "$R/$f" || true)" 1 "smoke: $f has set -euo pipefail"
  done
  for f in rotator-handle rotator-models rotator-serve lib/rotator.sh; do
    n=$(grep -c '' "$R/$f")
    if (( n <= 220 )); then ok 0 0 "smoke: $f <= 220 lines ($n)"; else ok "$n" "<=220" "smoke: $f length"; fi
  done
  if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    for f in rotator.db rotator.env; do
      if git -C "$ROOT" check-ignore -q "rotator/$f"; then ok 0 0 "smoke: $f ignored"; else ok 1 0 "smoke: $f ignored"; fi
    done
    if [[ ${ROT_CHECK_GIT_CLEAN:-0} == 1 ]]; then
      out=$(git -C "$ROOT" status --porcelain | grep -E '^( M|M |MM|A |D | D)' \
        | grep -vE ' (rotator|\.kiro)/' || true)
      ok "$out" '' 'smoke: no tracked file modified outside rotator/ and .kiro/'
    fi
  else
    log 'smoke: not a git repo, skipping git checks'
  fi

  # regression: Expect: 100-continue emits 100 Continue (and 413 rejects before 100)
  local req_100 resp_100
  req_100=$(printf 'POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\n{}')
  resp_100=$(QWEN_API_KEY=k ROTATOR_DB=$TD/smoke100.db ROTATOR_LOG=$TD/smoke100.log \
    "$R/rotator-handle" <<<"$req_100" 2>/dev/null)
  contains "$resp_100" 'HTTP/1.1 100 Continue' 'smoke: Expect: 100-continue sends 100 Continue'
  req_100=$(printf 'POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 25000000\r\n\r\n')
  resp_100=$(QWEN_API_KEY=k ROTATOR_DB=$TD/smoke100.db ROTATOR_LOG=$TD/smoke100.log \
    "$R/rotator-handle" <<<"$req_100" 2>/dev/null)
  contains "$resp_100" 'HTTP/1.1 413 Payload Too Large' 'smoke: oversized Expect: 100-continue returns 413'
  if [[ $resp_100 == *'100 Continue'* ]]; then
    ok 'has 100' 'no 100' 'smoke: 413 does not emit 100 Continue'
  else
    ok 0 0 'smoke: 413 does not emit 100 Continue'
  fi

  # regression: single-char quote in rotator.env does not crash rot_load_config
  printf 'QWEN_API_KEY=k\nROTATOR_CONTINUE="\n' > "$TD/singlequote.env"
  out=$(ROTATOR_ENV=$TD/singlequote.env ROTATOR_CONTINUE= \
    bash -c 'set -euo pipefail; IFS=$'"'"'\n\t'"'"'; source "$1"; rot_load_config; printf "%s" "$ROTATOR_CONTINUE"' _ "$R/lib/rotator.sh")
  ok "$out" '"' 'smoke: single-char quote in env file does not crash'
  if command -v python3 >/dev/null; then
    if python3 -m py_compile "$R/tests/mock_qwen.py" 2>/dev/null; then
      ok 0 0 'smoke: py_compile mock_qwen.py'
    else ok 1 0 'smoke: py_compile mock_qwen.py'; fi
  fi
}
test_smoke

# --- task 8.1: example + integration tests (Req 1.1-1.3, 3.5, 3.7, 4.5, 5.1, 5.2, 5.4, 6.1, 6.3, 6.5, 6.6) ---
wait_port() { # $1 = port
  local i
  for i in $(seq 50); do
    (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}
test_task81_config_and_handler() {
  local d=$TD/t81a out rc p t ty sent=sentinel-key-81
  mkdir -p "$d"
  # 1.1-1.3: schema table/columns and default DB location; 5.1: default upstream
  out=$(env -u ROTATOR_DB -u ROTATOR_UPSTREAM -u ROTATOR_LOG -u ROTATOR_CONTINUE ROTATOR_ENV=$d/none QWEN_API_KEY=k \
    bash -c 'set -euo pipefail; source "$1"; rot_load_config; printf "%s\n%s\n%s" "$ROTATOR_DB" "$ROTATOR_UPSTREAM" "$ROTATOR_CONTINUE"' _ "$R/lib/rotator.sh" 2>/dev/null)
  ok "$(sed -n 1p <<<"$out")" "$R/rotator.db" 'cfg: default DB is rotator/rotator.db'
  ok "$(sed -n 2p <<<"$out")" 'https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1' 'cfg: default upstream URL'
  ok "$(sed -n 3p <<<"$out")" continue 'cfg: default continue text'
  sqlite3 "$d/s.db" < "$R/schema.sql" >/dev/null
  ok "$(sqlite3 "$d/s.db" "SELECT group_concat(name) FROM sqlite_master WHERE type='table';")" models 'schema: only the models table'
  rc=0; sqlite3 "$d/s.db" "INSERT INTO models(model_id,model_type,priority) VALUES ('x','bogus',1);" 2>/dev/null || rc=$?
  ok "$(( rc != 0 ))" 1 'schema: invalid model_type rejected by CHECK'
  # 5.2: upstream override read from the env file reaches the mock; 4.5: custom continue text
  p=$(free_port)
  MOCK_EXHAUSTED=c1 MOCK_LOG=$d/m.log start_mock "$p"
  printf 'QWEN_API_KEY=%s\nROTATOR_UPSTREAM=http://127.0.0.1:%s/compatible-mode/v1\nROTATOR_CONTINUE=keep going please\nROTATOR_TIMEOUT=10\n' \
    "$sent" "$p" > "$d/r.env"
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority) VALUES ('c1','code',1),('c2','code',2);"
  local req='{"messages":[{"role":"user","content":"hi"}],"model_type":"code"}'
  out=$(printf 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: %d\r\n\r\n%s' "${#req}" "$req" |
    env -u QWEN_API_KEY -u ROTATOR_UPSTREAM -u ROTATOR_CONTINUE ROTATOR_ENV=$d/r.env ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/h.log \
    "$R/rotator-handle" 2>"$d/err")
  contains "$out" 'HTTP/1.1 200' 'upstream override: request reached the mock'
  ok "$(tail -n1 "$d/m.log" | jq -c '.body|fromjson|[.model,(.messages|last.content)]')" \
     '["c2","keep going please"]' 'custom ROTATOR_CONTINUE seen by the mock'
  # 5.4: key sentinel absent from DB, log, and output
  rc=0
  { grep -qa -- "$sent" "$d/r.db" || grep -qa -- "$sent" "$d/r.db-wal" 2>/dev/null \
      || grep -qa -- "$sent" "$d/h.log" || grep -qa -- "$sent" "$d/err" \
      || [[ $out == *"$sent"* ]]; } && rc=1
  ok "$rc" 0 'key sentinel absent from DB, log, stderr and response'
  # 3.7: all exhausted, per type
  kill "${MOCK_PIDS[-1]}" 2>/dev/null || true
  p=$(free_port)
  MOCK_ALWAYS_EXHAUSTED=1 start_mock "$p"
  sqlite3 "$d/r.db" "DELETE FROM models; INSERT INTO models(model_id,model_type,priority) VALUES
    ('m1','text',1),('m2','code',2),('m3','image',3),('m4','video',4),('m5','multimodal',5),('m6','audio',6),
    ('m7','decision',7),('m8','embedding',8),('m9','ocr',9),('m10','roleplay',10),('m11','text-to-speech',11),('m12','translation',12);"
  sed -i "s#127.0.0.1:[0-9]*/#127.0.0.1:$p/#" "$d/r.env"
  for ty in text code image video multimodal audio decision embedding ocr roleplay text-to-speech translation; do
    req=$(jq -nc --arg t "$ty" '{messages:[],model_type:$t}')
    out=$(printf 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: %d\r\n\r\n%s' "${#req}" "$req" |
      env -u QWEN_API_KEY -u ROTATOR_UPSTREAM -u ROTATOR_CONTINUE ROTATOR_ENV=$d/r.env ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/h.log \
      "$R/rotator-handle" 2>/dev/null)
    contains "$out" 'HTTP/1.1 429' "all-exhausted $ty: 429"
    contains "$(jq -r '.error.message' <<<"${out#*$'\r\n\r\n'}")" "of type $ty are exhausted" "all-exhausted $ty: message names type"
  done
  ok "$(sqlite3 "$d/r.db" 'SELECT count(*) FROM models WHERE exhausted=1;')" 12 'all-exhausted: every row flagged'
}
test_task81_config_and_handler

test_task81_live() {
  local d=$TD/t81b pm ps ps2 spid resp i out
  command -v socat >/dev/null || { log "skip task 8.1 live tests: no socat"; return 0; }
  mkdir -p "$d"
  pm=$(free_port); ps=$(free_port)
  MOCK_EXHAUSTED=c1 MOCK_LOG=$d/m.log start_mock "$pm"
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority) VALUES
    ('c1','code',1),('c2','code',2),('t1','text',3);"
  serve_up() { # $1 = port ; starts rotator-serve, sets spid
    QWEN_API_KEY=live-key-81 ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/s.log \
      ROTATOR_PORT=$1 ROTATOR_TIMEOUT=10 \
      ROTATOR_UPSTREAM=http://127.0.0.1:$pm/compatible-mode/v1 "$R/rotator-serve" >/dev/null 2>&1 &
    spid=$!; MOCK_PIDS+=("$spid")
    wait_port "$1" || die "rotator-serve did not start on $1"
  }
  serve_up "$ps"
  # 6.5: /v1/models order through the live listener
  resp=$(curl -sS --max-time 15 "http://127.0.0.1:$ps/v1/models")
  ok "$(jq -r '[.data[].id]|join(",")' <<<"$resp")" 'c1,c2,t1' 'live: GET /v1/models in priority order'
  # 6.6: stream:true -> 400
  resp=$(curl -sS --max-time 15 -o "$d/b.txt" -w '%{http_code}' -X POST -d '{"messages":[],"stream":true}' \
    "http://127.0.0.1:$ps/v1/chat/completions")
  ok "$resp" 400 'live: stream:true -> 400'
  contains "$(cat "$d/b.txt")" 'streaming is not supported' 'live: stream:true message'
  # 3.5: exhaustion persists across a listener restart
  curl -sS --max-time 15 -X POST -d '{"messages":[{"role":"user","content":"hi"}],"model_type":"code"}' \
    "http://127.0.0.1:$ps/v1/chat/completions" >/dev/null
  ok "$(sqlite3 "$d/r.db" "SELECT group_concat(model_id) FROM models WHERE exhausted=1;")" c1 'restart: c1 flagged before restart'
  kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true
  ps2=$(free_port)
  serve_up "$ps2"
  : > "$d/m.log"
  resp=$(curl -sS --max-time 15 -X POST -d '{"messages":[{"role":"user","content":"hi"}],"model_type":"code"}' \
    "http://127.0.0.1:$ps2/v1/chat/completions")
  ok "$(jq -r .model <<<"$resp")" c2 'restart: restarted listener answers with c2'
  ok "$(jq -r '.model' "$d/m.log" | paste -sd, -)" c2 'restart: c1 not retried after restart'
  kill "$spid" 2>/dev/null || true
  # 6.1, 6.3: one real mini-harness turn through the rotator (temp env, DB, workspace)
  ps=$(free_port); serve_up "$ps"
  mkdir -p "$d/ws"
  cat > "$d/h.env" <<EOF
PROFILE=QWENFREE
BASE_URL_QWENFREE=http://127.0.0.1:$ps/v1
API_KEY_QWENFREE=unused
MODEL_QWENFREE=auto
TIMEOUT_QWENFREE=30
CONTEXT_LIMIT_QWENFREE=32768
EXTRA_QWENFREE={"model_type":"text"}
EOF
  local rc=0
  out=$( cd "$d" && ENV_FILE=$d/h.env DB=$d/h.db WORKSPACE=$d/ws TRANSCRIPT_DIR=$d/sessions UI_MODE=plain \
    "$ROOT/mini-harness" "say hello" 2>&1 ) || rc=$?
  ok "$rc" 0 'harness: one-shot turn through the rotator exits 0'
  contains "$out" 'ok from t1' 'harness: reply from the rotator-routed model'
  ok "$(sqlite3 "$d/h.db" "SELECT group_concat(role) FROM messages;")" 'user,assistant' 'harness: turn persisted'
  kill "$spid" 2>/dev/null || true
}
test_task81_live

# --- task 10.1: expiry column, migration, selection, import, list (examples) ---
test_expiry_basics() {
  local d=$TD/exp out rc M="$R/rotator-models" yday tmrw
  mkdir -p "$d"
  yday=$(date -u -d yesterday +%F); tmrw=$(date -u -d tomorrow +%F)
  # 9.9: pre-expiry DB keeps rows and flags, gains the column; second init is a no-op
  sqlite3 "$d/old.db" "CREATE TABLE models (id INTEGER PRIMARY KEY, model_id TEXT NOT NULL UNIQUE,
    model_type TEXT NOT NULL, priority INTEGER NOT NULL, exhausted INTEGER NOT NULL DEFAULT 0, exhausted_at TEXT);
    INSERT INTO models(model_id,model_type,priority,exhausted) VALUES ('a','text',1,1),('b','text',2,0);"
  out=$( ROTATOR_DB=$d/old.db bash -c 'set -euo pipefail; IFS=$'"'"'\n\t'"'"'; source "$1"
      rot_db_init; rot_db_init
      sqlite3 "$ROTATOR_DB" "SELECT group_concat(model_id||exhausted||ifnull(expires_on,\"-\"),\",\") FROM models;"' _ "$R/lib/rotator.sh" )
  ok "$out" 'a1-,b0-' 'expiry: migration keeps rows and flags'
  # selection skips expired, never touches flags (9.3, 9.11); today is still eligible
  export ROTATOR_DB=$d/r.db
  printf 'a text %s\nb text %s\nc text\n' "$yday" "$tmrw" > "$d/l.txt"
  "$M" import "$d/l.txt" >/dev/null
  ok "$(bash -c 'source "$1"; rot_select text; echo; rot_count text' _ "$R/lib/rotator.sh" | paste -sd, -)" 'b,2' 'expiry: select/count skip expired'
  sqlite3 "$ROTATOR_DB" "UPDATE models SET expires_on=date('now') WHERE model_id='a';"
  ok "$(bash -c 'source "$1"; rot_select text' _ "$R/lib/rotator.sh")" a 'expiry: today still eligible'
  sqlite3 "$ROTATOR_DB" "UPDATE models SET expires_on='$yday' WHERE model_id='a';"
  ok "$(sqlite3 "$ROTATOR_DB" 'SELECT sum(exhausted) FROM models;')" 0 'expiry: flags untouched by expiry'
  # list markers
  out=$("$M" list)
  contains "$out" $'a\ttext\texpires '"$yday"$'\tEXPIRED' 'expiry: list marks expired'
  contains "$out" $'b\ttext\texpires '"$tmrw" 'expiry: list shows date'
  # add: no 3rd arg keeps expiry; 3rd arg sets
  "$M" add b text >/dev/null
  ok "$(sqlite3 "$ROTATOR_DB" "SELECT expires_on FROM models WHERE model_id='b';")" "$tmrw" 'expiry: add keeps expiry'
  "$M" add b text 2031-01-02 >/dev/null
  ok "$(sqlite3 "$ROTATOR_DB" "SELECT expires_on FROM models WHERE model_id='b';")" 2031-01-02 'expiry: add sets expiry'
  # import: two-field line clears; bad date rejects whole import naming the line
  printf 'a text\nb text\nc text\n' > "$d/clr.txt"
  "$M" import "$d/clr.txt" >/dev/null
  ok "$(sqlite3 "$ROTATOR_DB" "SELECT count(expires_on) FROM models;")" 0 'expiry: two-field import clears'
  printf 'a text 2030-01-01\nb text 2026-02-30\n' > "$d/bad.txt"
  rc=0; out=$("$M" import "$d/bad.txt" 2>&1) || rc=$?
  ok "$rc" 1 'expiry: impossible date rejects import'
  contains "$out" 'line 2' 'expiry: bad date names line'
  ok "$(sqlite3 "$ROTATOR_DB" "SELECT count(expires_on) FROM models;")" 0 'expiry: bad import leaves DB unchanged'
  printf 'a text 30-1-1\n' > "$d/bad2.txt"
  rc=0; "$M" import "$d/bad2.txt" >/dev/null 2>&1 || rc=$?
  ok "$rc" 1 'expiry: malformed date rejected'
  unset ROTATOR_DB
}
test_expiry_basics

# --- task 10.2: /v1/models hides expired; all-expired 429 wording (examples) ---
test_expiry_handler() {
  local d=$TD/exph out yday port
  mkdir -p "$d"; yday=$(date -u -d yesterday +%F); port=$(free_port)
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority,exhausted,expires_on) VALUES
    ('live','text',1,0,NULL),('gone','text',2,0,'$yday'),('exh','text',3,1,NULL),
    ('x1','code',4,0,'$yday'),('x2','code',5,1,NULL);"
  hreq() { # $1 = request line + headers/body ; prints raw response
    printf '%b' "$1" | QWEN_API_KEY=k ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/h.log \
      ROTATOR_UPSTREAM=http://127.0.0.1:$port/v1 "$R/rotator-handle" 2>/dev/null
  }
  out=$(hreq 'GET /v1/models HTTP/1.1\r\n\r\n')
  ok "$(jq -r '[.data[].id]|join(",")' <<<"${out#*$'\r\n\r\n'}")" 'live,exh,x2' 'handler: /v1/models omits expired, keeps exhausted'
  out=$(hreq 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: 35\r\n\r\n{"messages":[],"model_type":"code"}')
  contains "$out" 'HTTP/1.1 429' 'handler: all-expired 429'
  contains "$out" 'have expired' 'handler: all-expired message says expired'
  ok "$(jq -r .error.code <<<"${out#*$'\r\n\r\n'}")" all_exhausted 'handler: all-expired keeps all_exhausted code'
}
test_expiry_handler

# Feature: qwen-free-model-rotator, Property 12: Expired models are never selected
# Validates: Requirements 9.2, 9.3, 9.4, 9.8
test_prop12_expired_selection() {
  local d=$TD/p12 seed=${ROT_SEED:-$RANDOM$RANDOM} it i n t e x q rc got want resp wantlist gotlist
  local yday tmrw today ex_sql sql rows bad=0
  local -a types=(text code image video multimodal audio decision embedding ocr roleplay text-to-speech translation) prios dates
  yday=$(date -u -d yesterday +%F); tmrw=$(date -u -d tomorrow +%F); today=$(date -u +%F)
  dates=("" "" 2000-01-01 "$yday" "$today" "$tmrw" 2999-12-31)
  mkdir -p "$d"
  RANDOM=$seed
  log "prop12 seed=$seed (override with ROT_SEED)"
  for (( it = 1; it <= 100 && bad == 0; it++ )); do
    rm -f "$d/r.db" "$d/r.db"-wal "$d/r.db"-shm
    sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
    n=$(( RANDOM % 10 )); rows='[]'; sql=''
    mapfile -t prios < <(shuf -i 1-60 -n "$n" --random-source=<(yes "$seed$it"))
    for (( i = 0; i < n; i++ )); do
      t=${types[RANDOM % ${#types[@]}]}; x=$(( RANDOM % 3 == 0 )); e=${dates[RANDOM % ${#dates[@]}]}
      rows=$(jq -c --arg id "m$i" --arg t "$t" --argjson p "${prios[i]}" --argjson x "$x" --arg e "$e" \
        '. + [{id:$id,t:$t,p:$p,x:$x,e:$e}]' <<<"$rows")
      ex_sql=NULL; [[ -z $e ]] || ex_sql="'$e'"
      sql+="INSERT INTO models(model_id,model_type,priority,exhausted,expires_on) VALUES('m$i','$t',${prios[i]},$x,$ex_sql);"
    done
    [[ -z $sql ]] || sqlite3 "$d/r.db" "$sql"
    q=${types[RANDOM % ${#types[@]}]}
    # independent reference: string comparison on ISO dates in jq
    want=$(jq -r --arg t "$q" --arg today "$today" \
      '[.[] | select(.t == $t and .x == 0 and (.e == "" or .e >= $today))] | sort_by(.p) | (.[0].id // "")' <<<"$rows")
    rc=0; got=$(ROTATOR_DB=$d/r.db bash -c 'source "$1"; rot_select "$2"' _ "$R/lib/rotator.sh" "$q") || rc=$?
    if [[ -z $want ]]; then
      [[ $rc -ne 0 && -z $got ]] || bad=1
    else
      [[ $rc -eq 0 && $got == "$want" ]] || bad=1
    fi
    if (( bad )); then
      printf 'FAIL prop12 seed=%s iter=%s (select) type=%s\n  rows=%s\n  got=%q rc=%s want=%q\n' \
        "$seed" "$it" "$q" "$rows" "$got" "$rc" "$want" >&2
      break
    fi
    # GET /v1/models: exactly the non-expired rows (exhausted kept), priority order
    wantlist=$(jq -r --arg today "$today" '[.[] | select(.e == "" or .e >= $today)] | sort_by(.p) | map(.id) | join(",")' <<<"$rows")
    resp=$(printf 'GET /v1/models HTTP/1.1\r\nHost: x\r\n\r\n' | QWEN_API_KEY=dummy ROTATOR_ENV=$d/none \
      ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/h.log "$R/rotator-handle" 2>/dev/null)
    gotlist=$(jq -r '[.data[].id] | join(",")' <<<"${resp#*$'\r\n\r\n'}" 2>&1 || true)
    if [[ $gotlist != "$wantlist" ]]; then
      bad=1
      printf 'FAIL prop12 seed=%s iter=%s (models)\n  rows=%s\n  got=%q want=%q\n' "$seed" "$it" "$rows" "$gotlist" "$wantlist" >&2
    fi
  done
  ok "$bad" 0 "prop12: expired never selected or listed (100 iterations, seed $seed)"
}
test_prop12_expired_selection

# Feature: qwen-free-model-rotator, Property 13: Import round trip preserves expiry dates
# Validates: Requirements 9.1, 9.5, 9.6, 9.7
test_prop13_expiry_roundtrip() {
  local d=$TD/p13 seed=${ROT_SEED:-$RANDOM$RANDOM} M="$R/rotator-models"
  local it i n k t dt y m dd mx today want got file bad rc out before after pos ln hdr ok_all=1
  local -a types=(text code image video multimodal audio decision embedding ocr roleplay text-to-speech translation) ids dates badds lines
  local -a mdays=(31 28 31 30 31 30 31 31 30 31 30 31)
  local -a years=(2000 2020 2024 2028 2100 2026 2031 2099 1999 2023)
  badds=(2026-02-30 2026-13-01 26-1-1 2026-1-1 2025-02-29 2100-02-29 2026-04-31 2026-00-10 2026-01-00 2026/01/01 20260101 2026-01-01x)
  mkdir -p "$d"
  export ROTATOR_DB=$d/r.db
  today=$(date -u +%F)
  RANDOM=$seed
  log "prop13 seed=$seed (override with ROT_SEED)"
  for (( it = 1; it <= 100 && ok_all; it++ )); do
    rm -f "$ROTATOR_DB" "$ROTATOR_DB"-wal "$ROTATOR_DB"-shm
    n=$(( 1 + RANDOM % 8 )); ids=(); dates=(); lines=()
    want=''; file=''
    for (( i = 0; i < n; i++ )); do
      k="m$i-$RANDOM"; t=${types[RANDOM % ${#types[@]}]}; dt=''
      if (( RANDOM % 3 )); then
        y=${years[RANDOM % ${#years[@]}]}; (( RANDOM % 4 )) || y=$(( 2000 + RANDOM % 100 ))
        m=$(( 1 + RANDOM % 12 )); mx=${mdays[m - 1]}
        if (( m == 2 && (y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)) )); then mx=29; fi
        if (( m == 2 && RANDOM % 3 == 0 )); then   # bias toward the leap day
          (( mx == 29 )) && dd=29 || dd=28
        else dd=$(( 1 + RANDOM % mx )); fi
        dt=$(printf '%04d-%02d-%02d' "$y" "$m" "$dd")
        (( RANDOM % 8 )) || dt=$today
      fi
      ids+=("$k"); dates+=("$dt")
      lines+=("$k $t${dt:+ $dt}")
      # independent expectation of one `list` line
      want+="$(( i + 1 ))"$'\t'"$k"$'\t'"$t"
      if [[ -n $dt ]]; then
        want+=$'\t'"expires $dt"
        [[ $dt < $today ]] && want+=$'\t'EXPIRED
      fi
      want+=$'\n'
    done
    want=${want%$'\n'}
    printf '%s\n' "${lines[@]}" > "$d/in.txt"
    rc=0; "$M" import "$d/in.txt" >/dev/null 2>&1 || rc=$?
    got=$("$M" list 2>&1 || true)
    if (( rc != 0 )) || [[ $got != "$want" ]]; then
      ok_all=0
      printf 'FAIL prop13 seed=%s iter=%s (import/list) rc=%s\n  input:\n%s\n  got:  %q\n  want: %q\n' \
        "$seed" "$it" "$rc" "$(cat "$d/in.txt")" "$got" "$want" >&2
      break
    fi
    # invalid date at a random line: whole import rejected, DB dump unchanged
    bad="x$RANDOM ${types[RANDOM % ${#types[@]}]} ${badds[RANDOM % ${#badds[@]}]}"
    pos=$(( RANDOM % (n + 1) )); hdr=$(( RANDOM % 2 ))
    {
      (( hdr )) && printf '# list\n'
      for (( i = 0; i < pos; i++ )); do printf '%s\n' "${lines[i]}"; done
      printf '%s\n' "$bad"
      for (( i = pos; i < n; i++ )); do printf '%s\n' "${lines[i]}"; done
    } > "$d/bad.txt"
    ln=$(( pos + 1 + hdr ))
    before=$(sqlite3 "$ROTATOR_DB" '.dump models')
    rc=0; out=$("$M" import "$d/bad.txt" 2>&1) || rc=$?
    after=$(sqlite3 "$ROTATOR_DB" '.dump models')
    if (( rc == 0 )) || [[ $out != *"line $ln:"* ]] || [[ $before != "$after" ]]; then
      ok_all=0
      printf 'FAIL prop13 seed=%s iter=%s (bad date) rc=%s want-line=%s\n  out=%q\n  input:\n%s\n' \
        "$seed" "$it" "$rc" "$ln" "$out" "$(cat "$d/bad.txt")" >&2
      break
    fi
    # re-import the same ids without dates: every date cleared, order kept
    want=''
    for (( i = 0; i < n; i++ )); do
      want+="$(( i + 1 ))"$'\t'"${lines[i]%% *}"$'\t'"$(cut -d' ' -f2 <<<"${lines[i]}")"$'\n'
    done
    want=${want%$'\n'}
    for (( i = 0; i < n; i++ )); do lines[i]=$(cut -d' ' -f1,2 <<<"${lines[i]}"); done
    printf '%s\n' "${lines[@]}" > "$d/clr.txt"
    rc=0; "$M" import "$d/clr.txt" >/dev/null 2>&1 || rc=$?
    got=$("$M" list 2>&1 || true)
    if (( rc != 0 )) || [[ $got != "$want" ]] \
       || [[ $(sqlite3 "$ROTATOR_DB" 'SELECT count(expires_on) FROM models;') != 0 ]]; then
      ok_all=0
      printf 'FAIL prop13 seed=%s iter=%s (clear) rc=%s\n  got:  %q\n  want: %q\n' \
        "$seed" "$it" "$rc" "$got" "$want" >&2
      break
    fi
  done
  unset ROTATOR_DB
  ok "$ok_all" 1 "prop13: expiry import round trip, invalid date atomic, re-import clears (100 iterations, seed $seed)"
}
test_prop13_expiry_roundtrip

# --- task 10.5: migration via the CLI, exact expired wording, flags untouched by expiry (examples) ---
test_expiry_examples() {
  local d=$TD/e105 out yday snap1 snap2 port M="$R/rotator-models"
  mkdir -p "$d"; yday=$(date -u -d yesterday +%F); port=$(free_port)
  # 9.9: an OLD-schema DB (no expires_on) opened by the CLI keeps rows, flags, exhausted_at
  sqlite3 "$d/old.db" "CREATE TABLE models (id INTEGER PRIMARY KEY, model_id TEXT NOT NULL UNIQUE,
    model_type TEXT NOT NULL, priority INTEGER NOT NULL, exhausted INTEGER NOT NULL DEFAULT 0, exhausted_at TEXT);
    INSERT INTO models(model_id,model_type,priority,exhausted,exhausted_at) VALUES
    ('a','text',1,1,'2025-01-01 00:00:00'),('b','text',2,0,NULL),('c','code',3,1,'2025-02-02 00:00:00');"
  out=$(ROTATOR_DB=$d/old.db "$M" list)
  contains "$out" $'1\ta\ttext\texhausted 2025-01-01 00:00:00' 'migrate-cli: exhausted row and timestamp kept'
  ok "$(sqlite3 "$d/old.db" "SELECT group_concat(model_id||exhausted||ifnull(expires_on,'-'),',') FROM (SELECT * FROM models ORDER BY id);")" \
    'a1-,b0-,c1-' 'migrate-cli: 3 rows, flags kept, expires_on NULL'
  # 9.10: exact wording, and the plain wording stays for truly exhausted types
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority,exhausted,expires_on) VALUES
    ('t1','text',1,0,'$yday'),('t2','text',2,0,'$yday'),('c1','code',3,1,NULL),('c2','code',4,0,'$yday');"
  hreq() {
    printf '%b' "$1" | QWEN_API_KEY=k ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/h.log \
      ROTATOR_UPSTREAM=http://127.0.0.1:$port/v1 "$R/rotator-handle" 2>/dev/null
  }
  snap1=$(sqlite3 "$d/r.db" "SELECT model_id,exhausted,ifnull(exhausted_at,'-') FROM models ORDER BY id;")
  out=$(hreq 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: 35\r\n\r\n{"messages":[],"model_type":"text"}')
  ok "$(jq -r .error.message <<<"${out#*$'\r\n\r\n'}")" 'the remaining free models of type text have expired' 'wording: all-expired text message'
  out=$(hreq 'POST /v1/chat/completions HTTP/1.1\r\nContent-Length: 35\r\n\r\n{"messages":[],"model_type":"code"}')
  contains "$out" 'have expired' 'wording: mixed exhausted+expired code says expired'
  # 9.11: handler, select, count, list never changed any flag or timestamp
  ROTATOR_DB=$d/r.db "$M" list >/dev/null
  bash -c 'source "$1"; rot_select text || true; rot_count text >/dev/null' _ "$R/lib/rotator.sh" 2>/dev/null || true
  snap2=$(sqlite3 "$d/r.db" "SELECT model_id,exhausted,ifnull(exhausted_at,'-') FROM models ORDER BY id;")
  ok "$snap2" "$snap1" 'expiry: flags and exhausted_at unchanged after handler/list/select'
  # an exhausted row that is also expired stays exhausted
  sqlite3 "$d/r.db" "UPDATE models SET exhausted=1, exhausted_at='2025-03-03 00:00:00' WHERE model_id='t1';"
  ok "$(ROTATOR_DB=$d/r.db bash -c 'source "$1"; rot_select text || echo none' _ "$R/lib/rotator.sh")" none 'expiry: expired+exhausted not selected'
  ok "$(sqlite3 "$d/r.db" "SELECT exhausted||exhausted_at FROM models WHERE model_id='t1';")" '12025-03-03 00:00:00' 'expiry: expired row keeps exhausted flag'
}
test_expiry_examples

# --- migration: existing DB with old 5-type CHECK constraint upgraded to all ROT_TYPES ---
test_type_check_migration() {
  local d=$TD/type_mig out rc M="$R/rotator-models"
  mkdir -p "$d"
  sqlite3 "$d/old5.db" "CREATE TABLE models (
    id INTEGER PRIMARY KEY, model_id TEXT NOT NULL UNIQUE,
    model_type TEXT NOT NULL CHECK (model_type IN ('text','code','image','video','multimodal')),
    priority INTEGER NOT NULL, exhausted INTEGER NOT NULL DEFAULT 0,
    exhausted_at TEXT, expires_on TEXT);
    INSERT INTO models(model_id,model_type,priority,exhausted,exhausted_at,expires_on) VALUES
    ('t1','text',1,1,'2026-01-01 00:00:00','2028-12-31'),('c1','code',2,0,NULL,NULL);"
  ROTATOR_DB=$d/old5.db "$M" add qwen-audio audio >/dev/null
  ROTATOR_DB=$d/old5.db "$M" add qwen-tts text-to-speech >/dev/null
  out=$(ROTATOR_DB=$d/old5.db "$M" list)
  contains "$out" $'1\tt1\ttext\texhausted 2026-01-01 00:00:00\texpires 2028-12-31' 'type-mig: existing row, flag, expiry preserved'
  contains "$out" $'3\tqwen-audio\taudio' 'type-mig: audio model added after migration'
  contains "$out" $'4\tqwen-tts\ttext-to-speech' 'type-mig: text-to-speech model added after migration'
  rc=0; sqlite3 "$d/old5.db" "INSERT INTO models(model_id,model_type,priority) VALUES ('bad','bogus',5);" 2>/dev/null || rc=$?
  ok "$(( rc != 0 ))" 1 'type-mig: CHECK constraint still rejects invalid types'
}
test_type_check_migration

# --- POST /v1/embeddings + rotator/extras/*.sh end-to-end ---
test_embeddings_and_extras() {
  local d=$TD/extras pm pr out s
  mkdir -p "$d"
  for s in chat.sh gen-image.sh embed.sh ocr.sh vision.sh translate.sh transcribe.sh; do
    bash -n "$R/extras/$s" && ok 0 0 "extras: bash -n $s" || ok 1 0 "extras: bash -n $s"
    "$R/extras/$s" --help >/dev/null && ok 0 0 "extras: --help $s" || ok 1 0 "extras: --help $s"
  done
  pm=$(free_port); pr=$(free_port)
  MOCK_EXHAUSTED=emb1 MOCK_LOG=$d/m.log start_mock "$pm"
  sqlite3 "$d/r.db" < "$R/schema.sql" >/dev/null
  sqlite3 "$d/r.db" "INSERT INTO models(model_id,model_type,priority) VALUES
    ('emb1','embedding',1),('emb2','embedding',2),
    ('ocr1','ocr',3),('vis1','multimodal',4),('tr1','translation',5),('asr1','audio',6),
    ('rp1','roleplay',7);"
  QWEN_API_KEY=k ROTATOR_ENV=$d/none ROTATOR_DB=$d/r.db ROTATOR_LOG=$d/h.log \
    ROTATOR_PORT=$pr ROTATOR_TIMEOUT=10 \
    ROTATOR_UPSTREAM=http://127.0.0.1:$pm/compatible-mode/v1 \
    "$R/rotator-serve" >/dev/null 2>&1 &
  MOCK_PIDS+=($!)
  local i
  for i in $(seq 50); do
    (exec 3<>"/dev/tcp/127.0.0.1/$pr") 2>/dev/null && break
    sleep 0.1
  done
  # chat.sh with --type roleplay, --system, --temp, piped stdin, and --log-file
  out=$(printf 'extra context' | "$R/extras/chat.sh" -t roleplay -s "be spooky" --temp 0.8 -p "hello" -f - -l "$d/logs/chat.tsv" -u "http://127.0.0.1:$pr/v1/chat/completions")
  ok "$out" 'ok from rp1' 'extras: chat.sh routed to rp1'
  ok "$(tail -n1 "$d/m.log" | jq -c '.body|fromjson|[.messages[0].role, .messages[0].content, .temperature, (.messages[1].content|contains("extra context"))]')" \
    '["system","be spooky",0.8,true]' 'extras: chat.sh sent system, temp, and stdin'
  contains "$(cat "$d/logs/chat.tsv")" $'\troleplay\trp1\t' 'extras: chat.sh wrote TSV log'
  # embed.sh: emb1 hits quota and rotates to emb2, returns vector array
  out=$("$R/extras/embed.sh" -t "hello world" -D 512 -l "$d/logs/embed.tsv" -u "http://127.0.0.1:$pr/v1/embeddings")
  ok "$out" '[0.1,0.2,0.3]' 'extras: embed.sh rotated emb1->emb2 and returned vector'
  ok "$(sqlite3 "$d/r.db" "SELECT exhausted FROM models WHERE model_id='emb1';")" 1 'extras: emb1 marked exhausted'
  ok "$(tail -n1 "$d/m.log" | jq -c '[.path, .model, (.body|fromjson|.dimensions), (.body|fromjson|has("model_type"))]')" \
    '["/compatible-mode/v1/embeddings","emb2",512,false]' 'extras: embeddings payload forwarded cleanly'
  contains "$(cat "$d/logs/embed.tsv")" $'\temb2\t512\t' 'extras: embed.sh wrote TSV log'
  # ocr.sh with local file
  printf 'fake-png-bytes' > "$d/doc.png"
  out=$("$R/extras/ocr.sh" -i "$d/doc.png" -l "$d/logs/ocr.tsv" -u "http://127.0.0.1:$pr/v1/chat/completions")
  ok "$out" 'ok from ocr1' 'extras: ocr.sh routed to ocr1'
  ok "$(tail -n1 "$d/m.log" | jq -r '.body|fromjson|.messages[0].content[0].type')" 'image_url' 'extras: ocr.sh sent image_url block'
  contains "$(cat "$d/logs/ocr.tsv")" $'\tocr1\t' 'extras: ocr.sh wrote TSV log'
  # vision.sh with 2 images + system prompt
  out=$("$R/extras/vision.sh" -i "$d/doc.png" -i "https://example.com/b.png" -s "sys" -p "compare" -l "$d/logs/vision.tsv" -u "http://127.0.0.1:$pr/v1/chat/completions")
  ok "$out" 'ok from vis1' 'extras: vision.sh routed to vis1'
  ok "$(tail -n1 "$d/m.log" | jq -c '.body|fromjson|[.messages[0].role, (.messages[1].content|length)]')" \
    '["system",3]' 'extras: vision.sh sent system + 2 images + text'
  contains "$(cat "$d/logs/vision.tsv")" $'\tvis1\t' 'extras: vision.sh wrote TSV log'
  # translate.sh with --from/--to/--domain
  out=$("$R/extras/translate.sh" -t "Hola" --from Spanish --to English --domain tech -l "$d/logs/translate.tsv" -u "http://127.0.0.1:$pr/v1/chat/completions")
  ok "$out" 'ok from tr1' 'extras: translate.sh routed to tr1'
  ok "$(tail -n1 "$d/m.log" | jq -c '.body|fromjson|.translation_options')" \
    '{"source_lang":"Spanish","target_lang":"English","domains":"tech"}' 'extras: translate.sh sent translation_options'
  contains "$(cat "$d/logs/translate.tsv")" $'\ttr1\tSpanish->English\t' 'extras: translate.sh wrote TSV log'
  # transcribe.sh with URL (defaults to multimodal, auto-detects wav format)
  out=$("$R/extras/transcribe.sh" -a "https://example.com/a.wav" -l "$d/logs/transcribe.tsv" -u "http://127.0.0.1:$pr/v1/chat/completions")
  ok "$out" 'ok from vis1' 'extras: transcribe.sh routed to vis1'
  ok "$(tail -n1 "$d/m.log" | jq -c '.body|fromjson|[.messages[0].content[0].type, .messages[0].content[0].input_audio.format, .messages[0].content[1].type]')" \
    '["input_audio","wav","text"]' 'extras: transcribe.sh sent input_audio + format + text'
  contains "$(cat "$d/logs/transcribe.tsv")" $'\tvis1\thttps://example.com/a.wav\t' 'extras: transcribe.sh wrote TSV log'
}
test_embeddings_and_extras

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 )) || exit 1
