# AGENTS.md — Build Plan for the Mini Bash AI Harness

This file is the canonical build process. An agent (human or AI) should be able to
scaffold and build the entire project by following the steps in order. Each step
has a **Definition of Done (DoD)**: do not move to the next step until the DoD
passes. Never redesign the locked decisions in section 3 — they exist so that
later features (provider switching, skills, resume, replay) stay cheap.

## 1. Mission and non-goals

Build a minimal AI coding-agent harness in pure bash as a learning exercise.

**Status:** steps 0-11 plus post-step-11 additions (section 18) are
implemented and tested (offline, against `scripts/mock_llm.py`,
`scripts/unit_tests.sh`, and `scripts/e2e_tests.sh`): scaffold, transport,
session persistence, provider profiles, mid-session switching, the
sampling-knob layer, thinking level controls (`/thinking`, `--thinking`),
model discovery with favorites, the tool loop (`bash_exec` + file tools with
path jail and approval gate), `@file` / `@file:start-end` prompt tagging,
skills in both forms (REPL `/use`, model-invoked `use_skill`), reasoning
normalization (`extract_thinking`), per-session transcript logs, the token
usage report (`/usage`, `--usage`), 429/5xx backoff retries (Retry-After
honored, every attempt audited including curl failures), `--diff` mode, the
curl spinner, SSE streaming (`STREAM_<P>=1`), the step 10 whiptail modal
layer (`lib/ui.sh` + `lib/widgets.sh` + `lib/repl_cmds.sh`: `UI_MODE`,
`ui_banner`, dialog approvals with ESC diff escalation, menu pickers,
`/prompt`, `/key`, `/transcript`, the `scripts/fake_whiptail` contract
double, and a `script(1)` pty test for the tty path), and REPL error
recovery. Step 11 (final checks, section 17) is done: the whole-project DoD
was run and passed (see the as-built notes there). Follow the steps in order
— the existing code is the reference implementation for style and pitfalls.

**Goals**
- One REPL + one-shot entry point sharing a single `run_turn` function.
- Works against any OpenAI-compatible `/v1/chat/completions` endpoint:
  llama.cpp server, LM Studio, Ollama, OpenRouter, Vercel AI Gateway.
- Tool use (read/write/edit files, run commands) via a text protocol.
- SQLite as the single source of truth for conversation state.
- Mid-session provider/model switching.
- A markdown "skills" library the model can load on demand.

**Non-goals**
- Production robustness, multi-user use, concurrent sessions on one DB.
- Native function-calling as the primary path (it is a flagged extra).
- SDKs of any kind. curl + jq + sqlite3 only.

## 2. Ground rules (bash discipline — enforced in review)

1. `set -euo pipefail` at the top of every executable script.
2. `IFS=$'\n\t'`.
3. Arrays for all argument lists (never strings that get word-split).
4. `printf` over `echo`.
5. Build JSON with `jq -n --arg/--argjson`, never string concatenation.
6. `mktemp` for every temp file + `trap 'rm -f "$tmp"' EXIT`.
7. `jq --rawfile` to embed file contents in JSON without hand-escaping.
8. Never `eval` model output. Ever.
9. Never let `local x=$(cmd)` swallow an exit code you care about under `set -e`.
10. `sqlite3 -json` + jq for all DB reads.
11. Validate every model-supplied value (tool names, paths, session IDs) before use.
12. `UI_MODE=plain` is the reference code path. Everything must work with no
    terminal and no whiptail so it stays scriptable and testable.
13. **Versioning & changelog:** `VERSION` in `mini-harness` is the single
    source of truth for the version string (never hardcode it elsewhere).
    On every code update/release, bump `VERSION` in `mini-harness`, add a
    dated entry to `CHANGELOG.md`, and run `bash -n` plus `scripts/unit_tests.sh`
    and `scripts/e2e_tests.sh`.

## 3. Locked architectural decisions

1. **SQLite is the transcript.** The request payload is rebuilt from the DB at
   the start of every turn. Nothing conversation-shaped lives in memory across
   turns. This is what makes `--resume`, `--replay`, context trimming, and
   mid-session provider switching all one mechanism.
2. **Text tool protocol first.** The model calls tools by emitting a fenced
   ``` ```tool ``` block containing JSON. Tool results go back as plain
   `role:"user"` messages. This keeps history fully portable across providers
   (including models with no native tool support). Native tool calling is a
   later, flagged extra — never the default.
3. **One config shape for all providers.** A provider is three env vars
   (`BASE_URL`, `API_KEY`, `MODEL`) plus optional extras. No per-provider code
   branches. Adding Vercel after OpenRouter is config, not code.
4. **Non-streaming first.** SSE streaming is the final bonus milestone.
5. **Never send `thinking` back.** Reasoning traces are stored, never included
   in outbound payloads. Outbound message objects are exactly `{role, content}`.

## 4. File layout (scaffold exactly this)

```
mini-harness/
  mini-harness       # entry point: arg parsing, REPL loop, one-shot dispatch
  lib/config.sh      # .env loader, profiles, switch_profile()
  lib/tuning.sh      # sampling knobs, thinking levels, model_set(), favorites (split of config.sh)
  lib/transport.sh   # payload building, curl, retries, response normalization
  lib/tools.sh       # tool dispatcher + whitelist, approval gate, jail, bash_exec
  lib/files.sh       # tool_read_file + tool_write_file (step 11 split of tools.sh)
  lib/edit.sh        # tool_edit_file (step 11 split of tools.sh)
  lib/tags.sh        # @file / @file:start-end prompt tagging (post-step 11)
  lib/skills.sh      # skills index, render, use_skill tool
  lib/db.sh          # schema init, prepared insert helpers, trimmer
  lib/prompt.sh      # system prompt assembly (incl. skills index), context rebuild
  lib/ui.sh          # UI_MODE detection, geometry, tty checks, ui_banner(), ui_prompt_status()
  lib/widgets.sh     # step 11 split of ui.sh; the seven dialog widgets
  lib/repl_cmds.sh   # added at step 10; REPL commands moved off the entry point
  lib/spinner.sh     # curl spinner + background curl capture (tty-only)
  lib/stream.sh      # SSE streaming reader (STREAM_<P>=1)
  schema.sql
  scripts/mock_llm.py   # offline OpenAI-compatible mock for zero-token testing
  scripts/unit_tests.sh # offline unit tests (parser, tools, tags, thinking, ui)
  scripts/e2e_tests.sh  # offline end-to-end suite against mock_llm.py + pty
  scripts/fake_whiptail # contract double for whiptail dialog tests
  skills/            # one .md file per skill (step 7)
  .env               # never committed
  .env.example       # committed
  .gitignore         # .env, mini-harness.db, *.db-wal, *.db-shm, favorites.txt, sessions/, output/
```

Each lib file stays under ~200 lines. When one grows past that, split it.

## 5. Schema (`schema.sql`)

```sql
PRAGMA journal_mode=WAL;

CREATE TABLE IF NOT EXISTS sessions (
  id INTEGER PRIMARY KEY,
  started_at TEXT DEFAULT (datetime('now')),
  title TEXT,
  cwd TEXT,
  current_profile TEXT,          -- active profile, updated on switch
  current_model  TEXT,
  current_base_url TEXT
);

CREATE TABLE IF NOT EXISTS messages (
  id INTEGER PRIMARY KEY,
  session_id INTEGER NOT NULL REFERENCES sessions(id),
  role TEXT NOT NULL,            -- system|user|assistant
  content TEXT,
  thinking TEXT,                 -- stored, never sent
  model TEXT,                    -- which model produced this turn
  created_at TEXT DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS tool_calls (
  id INTEGER PRIMARY KEY,
  session_id INTEGER,
  message_id INTEGER,
  name TEXT, args_json TEXT, result TEXT,
  exit_code INTEGER, duration_ms INTEGER,
  approved INTEGER DEFAULT 0,
  created_at TEXT DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS api_calls (
  id INTEGER PRIMARY KEY,
  session_id INTEGER,
  request_json TEXT, response_json TEXT,
  http_status INTEGER,
  prompt_tokens INTEGER, completion_tokens INTEGER,
  latency_ms INTEGER,
  created_at TEXT DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS session_events (
  id INTEGER PRIMARY KEY,
  session_id INTEGER,
  kind TEXT,                     -- e.g. profile_switch, session_start
  detail_json TEXT,
  created_at TEXT DEFAULT (datetime('now'))
);
```

Notes: `role:"tool"` rows are NOT stored as a distinct role — tool results are
stored as user-role text (locked decision 2), so history is provider-portable.
`session_events` is for replay-only metadata and is never sent to a provider.

## 6. Step 0 — Scaffolding

```bash
mkdir -p mini-harness/lib mini-harness/skills
cd mini-harness && git init
printf '.env\nmini-harness.db\n*.db-wal\n*.db-shm\nfavorites.txt\nsystem_prompt.txt\nsessions/\noutput/\n' > .gitignore
cp schema.sql .   # as written in section 5
for f in config transport tools skills db prompt; do : > "lib/$f.sh"; done
printf '#!/usr/bin/env bash\nset -euo pipefail\nIFS=$'"'"'\\n\\t'"'"'\n' > mini-harness
chmod +x mini-harness
```

Create `.env.example` with at least local + ollama + openrouter + vercel
profiles (see README for the template).

**DoD:** `./mini-harness --help` prints usage; `bash -n` passes on every file;
`git status` shows no `.env`.

## 7. Step 1 — Ping

`lib/transport.sh`:

```bash
api_chat() {                       # $1 = messages_json ; prints response body
  local payload body resp
  local extra=${PROFILE_EXTRA_JSON:-}
  [[ -z $extra ]] && extra='{}'   # jq --argjson rejects the literal string \{\}
  payload=$(jq -nc --arg model "$MODEL" --argjson messages "$1" \
             --argjson extra "$extra" \
             '{model:$model, messages:$messages, stream:false} * $extra')
  body=$(mktemp); trap 'rm -f "$body"' RETURN
  printf '%s' "$payload" > "$body"
  local -a a=(-sS --max-time "$TIMEOUT" -H 'Content-Type: application/json'
              -d @"$body" -w '\n%{http_code}')
  [[ -n ${API_KEY:-} ]] && a+=(-H "Authorization: Bearer $API_KEY")
  resp=$(curl "${a[@]}" "$BASE_URL/chat/completions")
  local status=${resp##*$'\n'}
  [[ $status == 200 ]] || die "HTTP $status from $BASE_URL"
  jq -e '.choices[0].message.content' >/dev/null <<<"$resp" \
    || die "non-JSON or malformed response"
  printf '%s' "$resp"
}
```

Implementation notes (these fix known traps — keep the comments in code):
- The `* $extra` merge is how per-profile quirks (`max_tokens` for OpenRouter,
  sampling params for local servers) are handled with zero code branches.
  Default the empty case to the string `{}` in a separate step: inside double
  quotes, `\{\}` reaches jq as backslash-brace and is invalid JSON.
- `TIMEOUT` is per-profile: 300 for local (CPU inference is slow), 60 remote.
- Arrays for curl args; never `${var:+...}` string tricks.

**Offline test without burning tokens:** run the bundled mock server
(`scripts/mock_llm.py`: `http.server` answering POST `/v1/chat/completions`
with an OpenAI-shaped body, GET `/v1/models` with a small catalog) and point
`BASE_URL_LOCAL` at it. Magic words steer it: `PARAMS:` in your message makes
the reply echo every non-message request field (proves what the payload
merge sent), `TOOL:` makes it emit a fenced tool block, `FAIL:` returns
HTTP 500, `RETRY: <n>` returns 429 (with `Retry-After: 1`) for the first
n identical requests, `RETRY5: <n>` the same as 500 without the header,
and a `"stream": true` request body gets an SSE response (three data:
chunks, usage in the last). Use it for every transport-related DoD.

**DoD:** `./mini-harness "say pong"` against the mock prints `pong`; a second run
against a closed port exits non-zero with a readable error (not a jq stack dump).

## 8. Step 2 — Session persistence

- `lib/db.sh`: `db_init`, `session_new`, `msg_add "$sid" "$role" "$content"`,
  and the payload rebuilder:
  ```bash
  messages_json() {  # $1 = sid
    sqlite3 -json "$DB" \
      "SELECT role, content FROM messages WHERE session_id=$1 ORDER BY id;" \
      | jq -c '[.[] | {role, content}]'
  }
  ```
  Guard the caller: `[[ $sid =~ ^[0-9]+$ ]] || die "bad session id"`.
- `mini-harness` gains: create session on start; log user + assistant rows each turn;
  `--resume <id>` and `--resume` interactive list; `--new`.

**DoD:** two invocations sharing a session id produce a conversation that
remembers the previous turn; `sqlite3 mini-harness.db 'select role from messages'`
shows alternating roles.

## 9. Step 3 — Profiles

`.env.example` shape (committed; real `.env` never):

```bash
PROFILE=local
BASE_URL_LOCAL=http://127.0.0.1:8080/v1
API_KEY_LOCAL=
MODEL_LOCAL=qwen3-8b
TIMEOUT_LOCAL=300
CONTEXT_LIMIT_LOCAL=8192

BASE_URL_OLLAMA=http://127.0.0.1:11434/v1
API_KEY_OLLAMA=
MODEL_OLLAMA=qwen3:8b
CONTEXT_LIMIT_OLLAMA=8192

BASE_URL_OPENROUTER=https://openrouter.ai/api/v1
API_KEY_OPENROUTER=sk-or-...
MODEL_OPENROUTER=qwen/qwen3-8b
CONTEXT_LIMIT_OPENROUTER=131072
EXTRA_OPENROUTER='{"max_tokens":4096}'

BASE_URL_VERCEL=https://ai-gateway.vercel.sh/v1
API_KEY_VERCEL=vrck_...
MODEL_VERCEL=openai/gpt-4o-mini
CONTEXT_LIMIT_VERCEL=128000

WORKSPACE=$PWD
CMD_TIMEOUT=60
MAX_BYTES=48000
UI_MODE=auto
```

`lib/config.sh` loads `.env` (parse `KEY=VALUE`, ignore comments, no `eval`
on values from the file), then exports the active profile's five vars.
Model naming differs per provider (`qwen3-8b` vs `qwen/qwen3-8b`) — that is
config, and that is the point.

**DoD:** flipping `PROFILE` in `.env` and re-running hits a different mock
endpoint; no script other than `config.sh` references `*_LOCAL` style names.

## 9b. Step 3b — Sampling controls (first-class, per profile)

Nine knobs, all optional per profile in `.env`: `TEMPERATURE_<P>`,
`TOP_P_<P>`, `TOP_K_<P>`, `TOP_A_<P>`, `MIN_P_<P>`,
`FREQUENCY_PENALTY_<P>`, `REPETITION_PENALTY_<P>`, `PRESENCE_PENALTY_<P>`,
`MAX_TOKENS_<P>`. Unset = not sent. Set values must be numeric (a non-numeric
value is skipped with a log line, never a crash). Implementation lives in
`lib/tuning.sh` (split from config.sh to honor the ~200-line rule).

- Merge order in `api_chat`: `{model, messages, stream:false} * $samp * $extra`
  — `EXTRA_<P>` stays the final escape hatch and can override a knob.
- `RENAME_<P>` (JSON object) maps canonical names to the provider's field
  names; `""` drops a key entirely. llama.cpp spells it
  `{"repetition_penalty":"repeat_penalty"}`; strict OpenAI-style endpoints
  400 on unknown fields, so `{"top_k":"","top_a":"","min_p":""}`
  keeps those off the wire for them.
- REPL: `/sampling` shows all nine + the rename map; `/sampling temp 0.7`
  sets; `/sampling temp off` unsets. Changes are logged as `sampling_change`
  session events (replay-only, like all events). One-shot flag:
  `--sampling key=value`, repeatable, applied after profile load so it wins.
- Traps fixed here (also in the bash-pitfalls skill): hand-rolled JSON objects
  need **quoted keys** — `{temperature:0.7}` makes jq die with "Invalid
  literal"; and `local IFS=' '` leaks into every later helper's unquoted `$(...)`
  word-splitting.

**DoD:** against the mock (magic word `PARAMS:` echoes every non-message
request field), a profile with `TEMPERATURE=0.7 TOP_K=40
REPETITION_PENALTY=1.1` and `RENAME={"repetition_penalty":"repeat_penalty"}`
sends `temperature:0.7, top_k:40, repeat_penalty:1.1`; `--sampling min_p=0.05`
adds `min_p`; `/sampling temp off` removes `temperature`; a profile with no
knobs sends none of them.

## 10. Step 4 — Mid-session provider/model switching

This is a first-class feature, not a flag. Implementation:

- `lib/config.sh`:
  ```bash
  switch_profile() {   # $1 = profile name, pre-validated by caller
    local p=$1 v
    for v in BASE_URL API_KEY MODEL TIMEOUT CONTEXT_LIMIT; do
      eval "$v=\${${v}_${p}:-}"
    done
    PROFILE_EXTRA_JSON=$(eval "echo \${EXTRA_${p}:-}")
    PROFILE=$p
    [[ -n ${SID:-} ]] && {
      sqlite3 "$DB" "UPDATE sessions SET current_profile='$p',
        current_model='$MODEL', current_base_url='$BASE_URL' WHERE id=$SID;"
      sqlite3 "$DB" "INSERT INTO session_events(session_id,kind,detail_json)
        VALUES($SID,'profile_switch',
        json_object('from','${PREV_PROFILE:-}','to','$p','model','$MODEL'));"
    }
  }
  ```
  Validate `$p` against a whitelist built from `.env` keys (`mapfile -t
  profiles < <(grep -oP '^BASE_URL_\K[A-Z0-9_]+' .env)`) BEFORE any `eval`.
  The `eval` here is over validated profile names only — never model output.
- REPL commands: `/profile` (interactive picker), `/profile <profile>`.
  One-shot flag: `--profile <profile>`.
- The context trimmer must run **inside the payload rebuild**, not at turn
  start, against the **current** profile's `CONTEXT_LIMIT`. Reason: switching
  from a 128k cloud model to an 8k local model mid-session must re-trim
  immediately. Trimming policy: system prompt + last N turns verbatim; older
  turns replaced by one summary row `[earlier: ...]`.
- Never inject a `role:"system"` note about the switch into the payload
  (providers are inconsistent about mid-history system messages). The switch
  lives in `session_events` and shows in `--replay` only.

**DoD:** start on mock A, `/profile mockb`, next turn's request (visible in
`api_calls.request_json`) goes to mock B with mock B's model id, the
`session_events` row exists, and with a tiny `CONTEXT_LIMIT` the payload
shrinks on the same turn.

## 10b. Step 4b — Model discovery: `/models`, favorites, model overrides

Providers like OpenRouter and Vercel expose hundreds of model ids via
`GET /v1/models`. Favorites keep the short list short.

- `fetch_models()` (transport.sh): GET `$BASE_URL/models`, jq out
  `.data[].id` (falls back to `.models[].id`). Soft-fails with a log line —
  a provider without a model catalog must not break the REPL.
- Favorites: plain text `favorites.txt` (gitignored), one `PROFILE MODEL`
  line per favorite — deliberately grep-able and hand-editable. Helpers
  `fav_list` / `fav_add` / `fav_remove` in `lib/tuning.sh`;
  `FAVORITES_FILE=` relocates it.
- REPL: `/models [substring]` lists favorites first (marked `*`), then the
  rest; in a tty it offers to set one immediately. `/fav <id>`, `/unfav <id>`.
  One-shot: `./mini-harness --models [substring]` (the substring is the first
  positional word).
- `/profile <profile> <model-id>` switches profile AND overrides the model for
  this session: `model_set()` updates `MODEL`, the session row, and logs a
  `model_switch` event (replay-only, same as profile switches). This is the
  "switch to my favorite openrouter model" one-liner.
- The whiptail model picker (step 10 ui.sh) is a radiolist of favorites
  followed by the full catalog — the plain path above is the reference
  implementation.

**DoD:** `/models` against the mock lists the mock catalog (the mock serves
`GET /v1/models`); `/fav mock-a-mini` then `/models` shows it starred;
`/profile mockb mock-b-70b-mini` is proven by the next `api_calls.request_json`
carrying `mock-b-70b-mini` plus a `model_switch` event; a closed port makes
`/models` log an error and the REPL keeps running.

## 11. Step 5 — One tool: `bash_exec` (text protocol)

- `lib/prompt.sh` system prompt includes the tool block format. Example of a
  valid assistant reply (exactly this shape, nothing outside the fence):

      ```tool
      {"name":"bash_exec","args":{"cmd":"ls -l"}}
      ```

  Rules stated in the prompt: one tool call per turn; use only whitelisted
  tool names; JSON on a single line inside the fence.
- Parser in `lib/tools.sh`:
  ```bash
  call=$(awk '/^[[:space:]]*```tool[[:space:]]*$/{f=1;next}
              f && /^[[:space:]]*```[[:space:]]*$/{f=0}
              f' <<<"$reply")
  ```
  Tolerant of surrounding prose (use the block if present and valid). If two
  blocks appear: run the first, return "one tool call per turn" as the result.
- Dispatch: `jq -e '.name and .args'` validation, whitelist check
  (`case $name in bash_exec) ;; *) error ;; esac`), unknown names return the
  whitelist as the tool result so the model self-corrects.
- Execution:
  ```bash
  set +e
  out=$(timeout "$CMD_TIMEOUT" bash -c "$cmd" 2>/tmp/h.err)
  rc=$?
  set -e
  ```
  Log the call to `tool_calls` BEFORE running it. Truncate combined output to
  `MAX_BYTES`. Feed back as a user message: `[tool bash_exec rc=$rc]\n<stdout>\n-- stderr --\n<stderr>`.
- REPL loop: assistant reply → parse → execute → append result as user row →
  call API again → repeat until a reply has no tool block (bounded by
  `MAX_TOOL_ROUNDS=12`).

**DoD:** asking the mock (scripted to emit a tool block) to run `echo hi`
produces a `tool_calls` row, the model receives the result, and a second mock
reply ends the turn; `set -e` does not fire when the model runs `grep` with
exit 1.

Implementation notes (deviations from the sketch above, all tested):
- The denylist classics (`rm -rf /`, `mkfs`, `of=/dev/`, `curl … | sh`) are
  pulled forward from step 6: bash_exec already executes model text, so the
  bare minimum ships now. The approval gate stays in step 6.
- `/tmp/h.err` became `mktemp` (ground rule 6), and stderr is truncated with
  stdout to `MAX_BYTES` before storing or echoing.
- `msg_add` now prints the inserted row id (needed for `tool_calls.message_id`);
  callers that ignore it redirect to /dev/null. `tool_call_start` (before
  execution) + `tool_call_finish` (after) keep the audit-then-run ordering.
- `run_turn` is a bounded `while` loop: reply → parse → execute → append the
  result as a user row → call the API again, capped by `MAX_TOOL_ROUNDS`
  (default 12). Every iteration rebuilds the payload from SQLite, so the tool
  loop inherits switching/trimming for free.
- Two blocks: the first runs, the result is prefixed with a "one tool call
  per turn" note. Empty/garbage block: an error message is fed back instead.
- The mock's `TOOL:` magic word takes the command from your message
  (`TOOL: echo hi`), and `scripts/unit_tests.sh` covers what the mock cannot:
  multi-block replies, unknown tools, malformed JSON, denylist, jail.

## 12. Step 6 — File tools + path jail

- `read_file`: `head -c "$MAX_BYTES" -- "$path"`, prefix each line with numbers.
- `write_file`: refuse to overwrite unless `--yolo` or config `ALLOW_OVERWRITE=1`;
  else require the model to call `edit_file`.
- `edit_file` — the known traps are fixed here, keep the comments
  (corrected: the original sketch used `$(<"$path"; printf x)`, which
  silently reads NOTHING — the `$(<file)` shorthand only works standing
  entirely alone; with `; printf x` after it, it is a bare no-op
  redirection. `cat` is mandatory once anything follows):
  ```bash
  content=$(cat "$p"; printf x)      # sentinel keeps trailing-newline info
  content=${content%x}
  [[ -n $find ]] || result='[tool error] empty find string'
  count=$(grep -oF -- "$find" <<<"$content" | wc -l || true)   # occurrences
  (( count > 0 )) || result="string not found (0 matches). The file is N lines; use read_file first." 
  new=${content/"$find"/"$replace"}  # BOTH quoted => literal; first occurrence
  new=${content//"$find"/"$replace"} # replace_all variant (also quoted)
  printf '%s' "$new" > "$p"
  ```
  1. `$()` strips trailing newlines — the `printf x` sentinel preserves
     them, on BOTH ends: reading the file (cat) and decoding args
     (`jq -j`, raw with no added newline; `jq -r` + `$()` would eat a
     trailing newline the model actually sent).
  2. pattern and replacement must stay quoted: quoted portions of
     `${var/pat/rep}` are literal, and in bash >= 5.2 an unquoted `&` in
     the replacement expands to the matched text.
  3. Return the match count and a unified diff to the model so it knows
     what changed and whether `replace_all` is needed.
- Path jail for every path-taking tool (implemented returning rc 1 + a
  reason instead of dying: a jail violation is data for the model's next
  turn, not a crash that takes the REPL down and loses the refusal from
  the transcript):
  ```bash
  jail() {  # $1 = path; prints resolved path (rc 0) or refusal reason (rc 1)
    local rp   # relative paths resolve against $WORKSPACE, not the cwd
    [[ $1 == /* ]] && rp=$(realpath -m -- "$1") || rp=$(realpath -m -- "$WORKSPACE/$1")
    case $rp in "$WORKSPACE"|"$WORKSPACE"/*) printf '%s' "$rp";;
               *) printf 'path outside workspace: ...'; return 1;; esac
  }
  ```
- Command denylist before any `bash_exec`: `rm -rf /`, `mkfs`, `dd of=/dev/`,
  `curl|sh`, `:(){`.
- Approval gate: `read -rp "[y/N] "` in a tty (plain mode; whiptail arrives
  step 10); `--yolo`/`YOLO=1` auto-approves; non-interactive stdin WITHOUT
  `--yolo` denies (secure default — a piped one-shot never guesses).
  Mutating tools only: `bash_exec`, `write_file`, `edit_file`; `read_file`
  is read-only and ungated. Denials still logged with `approved=0`.

**DoD:** a `../../etc/passwd` read is refused with a clear error; an edit on a
file ending in a newline produces a diff showing exactly one changed line;
`tool_calls` rows exist for approved and denied calls.

**Implemented and verified** (45 unit checks + mock e2e: write→read→edit
chain byte-exact on disk, denials logged with `approved=0`, `TOOL:` now
accepts a full call JSON for any tool). Two implementation notes beyond the
sketch: `read_file` refuses binary files (NUL byte in the first 4 KiB,
checked via `od` — `grep -q` would early-close and risk SIGPIPE under
`pipefail`), and `jail` resolves relative paths against `WORKSPACE` rather
than the harness cwd.

## 13. Step 7 — Skills

- `skills/*.md`, each starting with an HTML comment header:
  ```markdown
  <!-- name: code-review
       trigger: review the diff, audit code quality, find bugs
  -->
  ...imperative checklist body, under 60 lines...
  ```
- `lib/skills.sh`:
  - `skills_index`: one line per skill (`name: trigger`) injected into the
    system prompt on every turn (~15 tokens/skill).
  - `use_skill` joins the tool whitelist:
    `{"name":"use_skill","args":{"skill":"debug"}}` — validate against the
    index, render the body, inject as the next user message:
    `[skill: debug]\n<body>`. Unknown name returns the index as the result
    (same self-correction pattern as tools).
  - REPL `/use <name>` and `/skills` (list) as thin wrappers.
- Starter skills to ship: `code-review`, `debug`, `test-first`, `refactor`,
  `git-commit`, `explore`, `bash-pitfalls`. The `bash-pitfalls` body is the
  ground rules in section 2 of this file — the harness's own lessons become
  model-loadable instructions.
- Bodies are checklists, not essays. No skill body exceeds ~60 lines.

**DoD:** with the mock scripted to call `use_skill`, the rendered skill body
appears in `api_calls.request_json` of the following turn; `/skills` lists
all skills; an unknown skill name returns the index, not an error crash.

**Implemented and verified** (60 unit checks + mock e2e, all three DoD
items). Implementation notes: the rendered body becomes the tool RESULT,
which the turn loop already appends as the next user message — so the
"inject as next user message" requirement falls out of the step-5 loop
for free, and the payload is byte-identical to the REPL `/use` injection
(`[skill: name]\n<body>`). `use_skill` is read-only (text injection), so it
is not approval-gated, but it is still audited in `tool_calls`. The mock's
`TOOL:` magic word takes a full call JSON, which is how the DoD e2e scripts
the call. Also added to `unit_tests.sh`: a `bash -n` gate over `harness` +
all of `lib/*.sh` — a half-applied edit once shipped a syntax error that
sourcing-in-tests would have crashed on, so every file is parsed up front.

## 14. Step 8 — Thinking capture + raw logging

- Normalize reasoning in ONE place in `transport.sh`:
  ```bash
  thinking=$(jq -r '.choices[0].message.reasoning_content
                  // .choices[0].message.reasoning // empty' <<<"$resp")
  thinking=${thinking:-$(awk '/^<think>$/{f=1;next} /^<\/think>$/{f=0} f' <<<"$content")}
  ```
  The `:-` guard matters: without it the awk fallback clobbers a successful
  jq extraction (a bug found in review of the original brainstorm).
- Store full request/response in `api_calls`; parse `usage` into token columns.
- `--replay <session>` prints the transcript; `messages.model` column shows
  which model said what; thinking dimmed via `printf '\033[2m...\033[0m'`.
- Cost report: `sqlite3` one-liner summing tokens per session.
- Every turn also appends plain text to `sessions/<id>/transcript.log`
  (human-readable ground truth; consumed later by `--tailbox`).

**DoD:** `--replay` on a session with a switch event shows both models; the
cost report totals match the sum of `api_calls` rows; thinking never appears
in any `request_json`.

**Implemented and verified** (65 unit checks + mock e2e, all three DoD
items). Notes: `extract_thinking` lives in transport.sh and is the single
normalizer (field, then field, then inline-tag awk fallback with the
`:-` guard — unit-tested both ways); usage parsing and full raw
request/response logging in `api_calls` had shipped with earlier steps;
`replay`'s model prefix + dimmed thinking already worked. New in this
step: `transcript_append` writes `sessions/<id>/transcript.log`
(gitignored, best-effort — a read-only FS logs and continues), and
`cost_report` (`/usage` in the REPL, `--usage [id]`) sums straight from
`api_calls` so report and rows cannot disagree. `--usage` and `--replay`
no longer require a provider profile (pure local-DB reports).

## 15. Step 9 — Polish — IMPLEMENTED

All four items are done and tested offline. `scripts/e2e_tests.sh` boots
the mock and drives them end to end (the mock's `RETRY:`/`RETRY5:`/`FAIL:`
magic words make it fail deterministically; `bash scripts/unit_tests.sh`
covers the pure helpers).

- Retry with backoff on 429/5xx (honor `Retry-After` when present), max 3:
  `lib/transport.sh` — `retryable_status`, `retry_after_seconds` (numeric
  seconds only; HTTP-dates fall back to the curve), `retry_wait_ms`
  (Retry-After beats `BACKOFF_BASE_MS << (attempt-1)`, both capped at
  `BACKOFF_MAX_MS`), and the attempt loop in `api_chat`. Every attempt —
  retried, budget-exhausted, or fatal 4xx — leaves an `api_calls` row;
  each backoff also writes an `api_retry` session event.
- `--diff` mode: after write/edit, show and log `diff -u`: `lib/tools.sh`.
  `write_file` captures the prior bytes before writing (creates diff
  against `/dev/null`, overwrites against the old content); `edit_file`
  keeps its result diff (step 6) and adds a transcript entry. Enabled by
  `--diff` or `DIFF=1`; both the tool result and the human
  `transcript.log` carry the diff.
- Spinner during curl (kill -0 loop), never a `--gauge` for network
  waits: `lib/spinner.sh` — `curl_spin` polls the background wrapper with
  kill -0, guarded by the rc file because kill -0 keeps succeeding on
  zombies (bash-pitfalls #18). Tty-only, `SPINNER=0` disables; piped
  runs stay byte-identical to the pre-spinner output.
- SSE streaming (`curl -N`, parse `data:` lines, append to a transcript
  pane) — bonus level, behind `STREAM=1` per profile: `lib/stream.sh` —
  `sse_chat`. Deltas print live on a tty (content to stdout, reasoning
  dimmed on stderr; the reply is never printed twice); non-tty runs
  accumulate silently. `RESP_JSON` is reconstructed in the non-streaming
  shape, so db logging, `/usage`, and `extract_thinking` are unchanged.
  `EXTRA_<P>` can still force `stream:false` — the escape hatch stays
  final.

## 16. Step 10 — `lib/ui.sh` (whiptail modal layer)

- `UI_MODE=auto|plain|whiptail`; auto-detect:
  `[[ -t 0 && -t 1 && ${TERM:-dumb} != dumb ]] && command -v whiptail`.
- Every call wrapped: results via `3>&1 1>&2 2>&3`, Cancel handled with
  `if ui_confirm; then ...; fi` so `set -e` never fires on exit 1/255.
- Geometry: compute from `stty size`, cap at 30x100.
- Uses: profile picker (feeds `switch_profile`), `--resume` menu, approval
  gate (`--yesno --defaultno` + `--textbox` escalation), diff review,
  system-prompt `--editbox`, API key `--passwordbox`.
- Chat surface stays plain ANSI + `read -r -e -p '> '` with `history -s`.
  The transcript is never rendered inside whiptail.

**DoD:** `UI_MODE=plain ./mini-harness ...` (piped, no tty) completes a full turn;
in a tty, Cancel on the approval gate logs a denial and continues the session.

**Implementation notes (as built):**
- `lib/ui.sh` holds mode/geometry helpers and `ui_banner()`; the seven dialog
  widgets (confirm/menu/inputbox/passwordbox/textbox/tailbox/editbox) each with
  a plain fallback live in `lib/widgets.sh`; REPL-level commands moved to
  `lib/repl_cmds.sh` (pickers, `/models`, `/prompt`, `/key`, `/transcript`),
  which keeps `mini-harness` under ~380 lines.
- ESC escalation: `approve(desc, details_file)` — with details, ESC opens a
  `--scrolltext --textbox` (the prospective diff, computed before approval)
  and re-asks; Cancel or ESC-without-details is a plain No. `--diff` plus
  dialogs additionally shows the applied diff in a review box.
- whiptail was not available in the dev sandbox, so the dialog paths are
  tested against `scripts/fake_whiptail`, a contract double (box->stdout,
  answer->stderr, rc 0/1/255, `FAKE_WHIPTAIL_SCRIPT=esc,ok` sequences,
  `FAKE_WHIPTAIL_LOG` for assertion). `UI_MODE=whiptail` is the explicit
  test seam; real whiptail still needs a terminal.
- The tty DoD clause runs under a real pty via `script -qec` (util-linux):
  piped `n` answers the plain y/N gate, denial is audited, session continues.
- `/prompt` edits only the persona (`system_prompt_base`); the skills index
  and tool protocol are appended at request time, so an edit cannot break
  the tool loop. Saved to `SYSTEM_PROMPT_FILE` (default `system_prompt.txt`,
  gitignored). Real whiptail `--editbox` is line-oriented — plain mode's
  `$EDITOR` path is the better tool for long prompts.
- `/key` enters the current profile's key hidden, applies it live (plus
  `API_KEY_<P>` so a later `/profile` switch does not revert it), optionally
  persists to `.env` via `env_upsert` (value via `ENVIRON`, never `awk -v`).
  The value never reaches stdout-as-log, session_events, or the transcript.
- Deviation honored from `db.sh`: `/transcript` is the promised `--tailbox`
  viewer (plain mode: `tail -n 40`).
- New pitfall entries #21 (whiptail fd contract / set -e on Cancel) and #22
  (`read -r a b` does not split on spaces when `IFS=$'\n\t'`) came from
  this step and are already in `skills/bash-pitfalls.md`.

## 17. Whole-project DoD

1. Fresh clone + `.env` + mock server: milestones 1–8 pass with zero paid tokens.
2. One real session: local → `/profile openrouter` → `/profile vercel` mid-session,
   each turn's `request_json` proves the switch, `--replay` renders it.
3. `./mini-harness "read lib/tools.sh and fix the quoting bug in jail()"` completes
   end-to-end with tools, skills available via `use_skill`.
4. `bash -n` clean on all files; no lib file over ~220 lines.
5. `.env` and `mini-harness.db` absent from `git status`.

**Step 11 as-built notes (final checks, all five items run):**

1. Fresh-clone check: a clean checkout plus a `.env` pointing only at
   `scripts/mock_llm.py` (MOCKA/MOCKB) runs both suites green with zero
   paid tokens — unit checks and e2e scenarios covering every milestone,
   all offline.
2. Mid-session switching: scripted against the two mock profiles —
   `mocka` turn, `/profile mockb`, `mockb` turn. Every `api_calls.request_json`
   in the session DB proves the switch (model id + base URL change),
   `--replay` renders all three turns, and the switch is in
   `session_events`. The literal `openrouter`/`vercel` run needs real
   keys and stays a one-command manual check for the reader.
3. One agentic session exercising read_file, bash_exec, `use_skill`,
   write_file, and edit_file against the mock (one tool per turn is the
   protocol); all five calls audited in `tool_calls`, and the rendered
   `[skill: debug]` body shows up in the NEXT turn's `request_json` —
   the step-7 injection contract, verified at project level.
4. `bash -n` passes on `mini-harness` + all `lib/*.sh`. Lib files were split
   to stay around ~200 lines (`tools.sh` + `files.sh` + `edit.sh`; `ui.sh` +
   `widgets.sh`; `config.sh` + `tuning.sh`; `tags.sh`); the two test suites
   and `mock_llm.py` are scripts, not shipped lib code, and are exempt.
5. `.env`, `mini-harness.db`, `favorites.txt`, `system_prompt.txt`,
   `sessions/`, and `output/` are all gitignored and absent from `git status`.
   The 7 starter skills in `skills/` are committed.

   Housekeeping of the same class: the sqlite3 CLI is an external
   dependency (not always preinstalled); the test suites find it on
   PATH. `skills/bash-pitfalls.md` carries 22 numbered entries and is
   the model-loadable form of section 2's ground rules.

## 18. Post-step-11 additions (implemented and tested)

These four capabilities were added after step 11 while preserving all locked
decisions in section 3.

### 18a. `@file` and `@file:start-end` prompt tagging (`lib/tags.sh`)

- Called at the top of `run_turn` (`expand_file_tags "$content"`), so it works
  identically in REPL and one-shot turns.
- Scans whitespace-delimited tokens for `@<path>`, `@<path>:<line>`, or
  `@<path>:<start>-<end>`:
  - Strips trailing sentence punctuation (`.,;:!?)]}"'`).
  - Ignores email addresses (`user@example.com`) and bare `@mentions` (tokens
    with no `/` or `.` that do not resolve to an existing file in `WORKSPACE`).
  - Deduplicates repeated tags within the same turn.
- Security & binary safety: every path runs through `jail()` and the NUL-byte
  binary check (refusing outside-workspace paths and binary files without
  crashing).
- Context budget for small models: combined attached bytes per turn are capped
  at `TAG_MAX_BYTES` (default `min(MAX_BYTES, CONTEXT_LIMIT * 3 / 2)`). If an
  attachment is truncated, append a hint suggesting `@<path>:START-END`.
- Format: appended below the user prompt as
  `[attached file: <path> (N lines, M bytes)]` (or `line K of N` /
  `lines A-B of N`) followed by line-numbered content (`%5d  %s`).

**DoD:** `@file.txt:2-3` injects only lines 2–3 into the outbound payload;
emails and bare `@mentions` stay untouched; `@../../etc/passwd` and binary
files are refused; small `CONTEXT_LIMIT` truncates with the `@file:START-END`
hint.

### 18b. Thinking level controls (`lib/tuning.sh`, `lib/config.sh`, `lib/transport.sh`)

- Per-profile `.env` knobs: `THINKING_<P>` (`off` | `low` | `medium` | `high` |
  `default`; unset = not sent) and `THINKING_FORMAT_<P>` (default:
  `reasoning_effort`), keeping zero per-provider code branches:
  - `reasoning_effort`: `{"reasoning_effort":"low"|"medium"|"high"|"none"}`
  - `reasoning`: `{"reasoning":{"effort":"low"|"medium"|"high"|"none"}}`
  - `chat_template_kwargs`: `{"chat_template_kwargs":{"enable_thinking":true|false}}`
  - `think`: `{"think":false|"low"|"medium"|"high"}`
- Payload merge order in `api_chat` (`lib/transport.sh`):
  `{model, messages, stream} * $samp * $think * $extra`, so `EXTRA_<P>` remains
  the final escape hatch.
- Runtime & CLI: `/thinking` (shows active level + wire format, or opens a
  whiptail menu when `ui_active`), `/thinking <level>`, and `--thinking <level>`
  (validated at arg-parse time, applied after profile/session setup so it
  overrides `.env` even when combined with `--profile`). Every change is
  audited as a `thinking_change` row in `session_events`.
- Note on locked decision 5: this controls outbound *effort* requests only;
  returned `thinking` traces are still stored in `messages.thinking` and never
  sent back in message history.

**DoD:** `--thinking high` sends `reasoning_effort:"high"`; `/thinking off`
sends `"none"`; `/thinking default` omits the key; all four `THINKING_FORMAT`
variants produce exact JSON; `thinking_change` events are recorded.

### 18c. Startup ANSI Shadow title banner & per-prompt status line (`lib/ui.sh`)

- Called at the start of `repl()` (`ui_banner`) and before each interactive
  `> ` prompt (`ui_prompt_status`) in `mini-harness`.
- Controlled by `BANNER=auto|1|0` and `PROMPT_STATUS=auto|1|0` (both default
  to `auto`: active only on interactive ttys with `TERM != dumb`; `1` forces
  on; `0` disables).
- Renders a two-line centered ANSI Shadow block title (`MINI` over `HARNESS`)
  in bold green (`\033[1;32m`, omitted when `NO_COLOR` is set or non-tty).
- `ui_status_line` formats the status line (`session <id> | profile <profile> |
  model <model> [| thinking <level>] | workspace <ws>  (type /help)`). On an
  interactive tty, `ui_prompt_status` prints it dimmed (`\033[2m`) right above
  every `> ` prompt, with a rule line of `-` characters above and below it
  (terminal width from `stty size`, then `$COLUMNS`, else 80; dimmed like the
  status line, same gating), so mid-session `/profile`, `/thinking`, `/new`, and
  `/resume` changes stay visible with zero cursor-movement tricks (skipped in
  pipes; `ui_banner` prints it once when non-tty so startup never duplicates
  it).
- Falls back to the status line alone on narrow terminals (`< 60` columns) or
  non-tty stderr.

**DoD:** `BANNER=0` and non-tty `BANNER=auto` print only the single-line status
header; `BANNER=1 COLUMNS=80` renders both block-letter lines + status line;
`COLUMNS=50` falls back to the single-line header; setting `THINKING=high`
appends `| thinking high`; `ui_prompt_status` is silent on non-tty stdin/stderr
and prints the live profile/model/thinking status line, with a `-` rule line
above and below it (terminal width, 80 fallback), when `PROMPT_STATUS=1`.

### 18d. REPL error recovery, curl-failure auditing, and small-model/streaming polish

- **Non-fatal API failures (`lib/transport.sh`, `mini-harness`):** `api_chat`
  logs errors and returns `1` instead of calling `die`. Failed curl invocations
  (network unreachable, timeout) are audited in `api_calls` with `http_status=0`
  and `{"error":"curl failed","curl_exit":...,"stderr":...}`. In `run_turn`,
  a failure on round 0 rolls back the unanswered user message via `msg_delete`
  so the transcript stays clean; the REPL stays alive (`run_turn ... || true`)
  while one-shot mode still exits non-zero.
- **Context trimmer safeguard (`lib/db.sh`):** never drop the latest user
  message even when it alone exceeds `CONTEXT_LIMIT` (keeps system prompt +
  context-trimmed note + latest message).
- **Empty-content warning (`mini-harness`):** if a reply's content is blank
  (e.g., reasoning-only or a stripped native tool call), log a clear warning.
- **Thinking/reply spacing & SSE robustness (`mini-harness`, `lib/stream.sh`):**
  print a blank line between dimmed thinking and the reply in both non-streaming
  and tty-streaming paths; support both `delta.reasoning_content` and
  `delta.reasoning` in SSE chunks; guard against `choices: []` usage-only
  chunks in `lib/stream.sh`.

**DoD:** a closed-port curl failure logs a readable error, writes an
`api_calls` row with `http_status=0` + `curl_exit`, rolls back the unanswered
user row, and keeps the REPL alive for a subsequent successful turn; an
oversized latest message survives `build_context_json`; SSE handles
`delta.reasoning` and empty-`choices` chunks cleanly.
