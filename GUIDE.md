# GUIDE.md — how this harness works, file by file

This is the guided tour for readers of the codebase. README.md tells you how
to *use* the harness; AGENTS.md tells you how it was *built*, step by step.
This document explains what is actually running: what each file is
responsible for, and how a single message travels through the whole system.

Everything here is bash + curl + jq + sqlite3. There is no framework, no
SDK, and no daemon: one process per invocation, plain files on disk.

## The three design decisions everything else falls out of

Most of the "nice" behavior below is not implemented per-feature — it is a
consequence of three early decisions (AGENTS.md section 3):

1. **SQLite is the conversation, not memory.** Every user message, reply,
   tool result, and even reasoning trace is written to the database first.
   The outbound request is *rebuilt from the database* at the start of every
   API call. Nothing conversation-shaped lives in process state. Therefore:
   - resume = load a session id and keep calling the same functions
   - replay = a read-only query over `messages` and `session_events`
   - token accounting = `sum()` over `api_calls`
   - context trimming = happens on every rebuild, against the *current*
     profile's limit, so switching to a smaller model mid-session re-trims
     on the very next turn
   - a crash loses nothing that was not already committed
2. **A provider is a profile, not a code path.** Every endpoint — llama.cpp,
   Ollama, LM Studio, OpenRouter, Vercel AI Gateway, the offline mock — is a
   set of `BASE_URL_<NAME>` / `API_KEY_<NAME>` / `MODEL_<NAME>` variables in
   `.env`. No `if provider == ...` anywhere. Provider quirks are data:
   sampling knobs, a JSON `RENAME_<P>` map for renamed fields, and
   `EXTRA_<P>` as the final merge-anything escape hatch.
3. **Tools are text, not native function-calling.** The model calls a tool
   by emitting a fenced ``` ```tool ``` block containing one JSON object.
   The result is appended to the conversation as a plain `user` message.
   Tool history therefore looks identical for every provider, survives
   provider switches mid-session, and works on small local models that
   mangle `tool_calls` objects.

If you keep those three in mind, almost every function has an "of course
it works that way" flavor.

## The life of one turn

You type `fix the quoting bug in lib/tools.sh` (or pass it as a one-shot
argument; both paths share the same function). Here is the exact journey:

```
 REPL / one-shot
   │  mini-harness: run_turn "$content"
   ▼
 0. expand_file_tags   expand @file / @file:start-end tags into numbered
                       [attached file: ...] blocks (jailed, binary-guarded,
                       capped to CONTEXT_LIMIT * 3 / 2 or TAG_MAX_BYTES)
 1. msg_add            write your message to SQLite (messages row)
 2. build_context_json read ALL rows back, trim to the context budget
                       (always keeping at least the latest message),
                       prepend an omission note if anything was dropped
 3. messages_payload   [system prompt] + context
                       (system_prompt is assembled NOW: current profile,
                       current tool whitelist, current skills index — it is
                       never stored, so it can never be stale)
 4. api_chat           {model, messages} * sampling knobs * thinking * EXTRA_<P>
                       ── curl ──▶ provider
                       429/5xx → backoff retry (Retry-After honored),
                       every attempt (including curl failures, status=0)
                       audited in api_calls; on round-0 failure, msg_delete
                       rolls back the unanswered user row and REPL stays alive
   │
   ▼ reply arrives (or SSE deltas were already printed live)
 5. extract_thinking   normalize the reasoning trace from three provider
                       conventions into one field; stored, never sent back
 6. msg_add            write the assistant reply (with model + thinking)
 7. log_api_call       write raw request/response JSON, status, tokens,
                       latency — the ground-truth audit row
 8. count_tool_blocks  does the reply contain a ```tool fence?
      │ no  → print the reply, done
      ▼ yes
 9. parse_tool_call     extract the JSON object from the first fence
10. dispatch_tool      ── the safety stack, in order ──
                       hard refusals: denylist / path jail / overwrite guard
                       approval gate:  y/N question, dialog, or --yolo
                       execute, measure, wrap result as
                       "[tool bash_exec rc=0]\n<stdout>\n-- stderr --\n..."
11. back to step 1:    the result becomes the next user message; the loop
                       runs again (same run_turn machinery) until the model
                       replies without a tool block, or MAX_TOOL_ROUNDS
```

The loop in step 11 is the entire agent. There is no scheduler: the turn
function is simply applied to its own output, and every iteration rebuilds
the payload from SQLite — which is what makes a mid-turn `/profile` switch,
a resume, or a context re-trim "just work".

## The tool protocol

The system prompt (lib/prompt.sh) teaches the model exactly one shape:

````
```tool
{"name":"read_file","args":{"path":"lib/tools.sh"}}
```
````

- One tool call per turn. Multiple fences are counted
  (`count_tool_blocks`) and the extras are ignored with a note.
- Parsing is deliberately tolerant (indented fences, surrounding prose)
  and deliberately dumb: an awk line-filter, never `eval`. Malformed JSON
  becomes a `[tool error] ...` message the model can self-correct from.
- The result is formatted `[tool <name> rc=<n>]` + stdout + `-- stderr --`
  and appended as a user message — data for the model, not a crash for
  the harness.
- Unknown tool names return the whitelist, so the model fixes itself.

Tools: `bash_exec` (timeout-bounded, rc/stdout/stderr captured),
`read_file` (line-numbered, byte-truncated, binary-guarded),
`write_file` (refuses silent overwrites), `edit_file` (literal
first-occurrence or `replace_all` replace, always returns a diff),
`use_skill` (pulls a `skills/*.md` body into the conversation).

## The safety stack

Two layers, in this order, both audited in `tool_calls` (`approved=0`
rows leave a trail):

1. **Hard refusals** — never run, no flag can enable them: a command
   denylist (`rm -rf /`, `mkfs`, `dd of=/dev/`, `curl | sh`, fork bombs),
   a filesystem jail (`jail()`: every path is `realpath`-resolved and
   prefix-checked against `WORKSPACE`), and the overwrite guard on
   `write_file`. A refusal is *data* fed back to the model, not an exit.
2. **The approval gate** — every mutating tool asks first. `--yolo`
   skips it. A non-interactive run (piped stdin, no tty, no forced
   dialogs) is **denied by default** — the secure choice — with a hint
   to rerun with `--yolo`. `read_file` is read-only and ungated.

Model output is never `eval`'d. The one `eval` in the codebase
(config.sh) expands our own fixed variable names per profile, never
model or user text.

## File-by-file tour

```
mini-harness (≈350 lines) entry point: arg parsing, usage, REPL loop, run_turn
lib/*.sh                  everything else, sourced in dependency order
schema.sql                the 5 SQLite tables (idempotent, safe to re-run)
skills/*.md               markdown skills (name/trigger header + checklist body)
scripts/                  the offline test world (mock server, doubles, suites)
```

### mini-harness — the entry point

`main()` parses flags, loads `.env`, initializes the DB, and then either
runs one `run_turn` (one-shot) or `repl()` (the `> ` loop). The REPL is a
`case` statement over `/commands`; everything non-trivial lives in a lib.
`run_turn` is the numbered pipeline above. Watch for two things in it:
globals that are *intentionally* globals (`RESP_JSON`, `REQ_JSON`,
`STREAM_SHOWN` — set by transport functions that must be called directly,
not in a `$()`, or the subshell would eat them), and the comment on
`local mid=$(...)` — never hide an exit code like that under `set -e`.

### lib/config.sh — profiles

`load_env` parses `.env` (process environment wins, so CI/tests can
override single vars), `profile_list` discovers profile names from
`BASE_URL_*` keys, `apply_profile` copies a profile's variables into the
active `BASE_URL` / `API_KEY` / `MODEL` / ... globals and loads its
sampling knobs plus `THINKING_<P>` / `THINKING_FORMAT_<P>`. `switch_profile` re-points env *and* the session row and
appends a `profile_switch` event — a switch is a logged fact, not a
side-effect.

### lib/tuning.sh — sampling knobs, thinking levels, and favorites

Nine optional knobs (`SAMPLING` map, unset = not sent), the canonical-name
aliases for `/sampling temp 0.7`, `sampling_json()` which renders the map
to JSON and applies `RENAME_<P>` (rename a field for this provider, or map
to `""` to drop it), thinking level controls (`thinking_canon`, `thinking_set`,
`thinking_json`, `thinking_show`, `pick_thinking` for `/thinking` and
`--thinking`: `off`/`low`/`medium`/`high`/`default`, rendered in the
profile's `THINKING_FORMAT_<P>` — `reasoning_effort`, `reasoning`,
`chat_template_kwargs`, or `think`), `model_set` (per-session model override
+ event), and `favorites.txt` handling (`/fav`, starred models per profile).

### lib/transport.sh — one HTTP call, with manners

`api_chat` builds the payload with the merge order
`{model, messages, stream} * sampling * thinking * EXTRA_<P>` — extras are always the
final escape hatch. Then curl, wrapped in the retry loop: 429/5xx are
retried up to `MAX_API_RETRIES` extra times; a numeric `Retry-After`
header wins over the exponential curve; both are capped by
`BACKOFF_MAX_MS`; every attempt — retried, exhausted, malformed, or curl
failure/timeout (`http_status=0` with `curl_exit` in `response_json`) — is
audited in `api_calls` plus an `api_retry` session event. On failure,
`api_chat` logs and returns `1` so the REPL stays alive (rolling back an
unanswered round-0 user row via `msg_delete`) while one-shot mode still
exits non-zero.
`extract_thinking` normalizes reasoning traces (`.reasoning_content`,
`.reasoning`, or inline `<think>` tags) in exactly one place.
`fetch_models` is the advisory `/models` catalog read.

### lib/spinner.sh and lib/stream.sh — the two "polish" files

`curl_spin` runs curl with output captured to files (never a pipe the
spinner would corrupt), draws a `\r`-refreshed line on a tty only, and
uses a *rc-file* to smuggle the exit code out of a background job
(`kill -0` succeeds on zombies — pitfall #18). `sse_chat` parses SSE
`data:` lines with `read ... || [[ -n $line ]]` (curl's `-w` trailer has
no trailing newline — pitfall #19), captures both `delta.reasoning_content`
and `delta.reasoning` (Ollama/OpenRouter), prints deltas live only when
stdout is a tty (with a blank line between dimmed thinking and the reply,
matching non-streaming output), and then reconstructs the *non-streaming*
response shape (merging `reasoning_content` conditionally so empty reasoning
never emits jq `empty` and collapses `choices` to `[]`) so that db logging,
`/usage`, and thinking extraction never learn that streaming happened.

### lib/tools.sh + lib/files.sh + lib/edit.sh — the tool loop

`tools.sh` owns the protocol: `parse_tool_call` (fence extraction),
`dispatch_tool` (the static `case` — never a name-to-function eval), the
approval gate, the denylist, and `bash_exec` (which reports
`(succeeded, no output)` when `rc=0` with empty stdout/stderr so small
models don't doubt silent commands) plus `jail()`, the path resolver every
file tool shares. `files.sh` and `edit.sh` are the file trio, split out at
step 11 when tools.sh outgrew the ~200-line budget: read_file (ungated,
binary-guarded), write_file (overwrite guard — existing bytes are sacred
without `--yolo`/`ALLOW_OVERWRITE`), and edit_file (pure-bash literal
single- or multi-line find/replace with an accurate match count and an
`a/<path>` / `b/<path>` labeled diff receipt). Order matters: both are
sourced after `tools.sh` because they call its helpers.

### lib/tags.sh — `@file` prompt tagging

`expand_file_tags` runs at the top of `run_turn()` (so REPL and one-shot
behave identically) and expands `@path`, `@path:start-end`, and `@path:line`
tokens into numbered `[attached file: ...]` blocks before the user message
is written to SQLite. It reuses `jail()` and the NUL-byte binary guard,
ignores email addresses and bare `@mentions`, deduplicates repeated tags,
and caps total attached bytes per turn to `min(MAX_BYTES, CONTEXT_LIMIT * 3 / 2)`
(overridable via `TAG_MAX_BYTES`) so small (~2B) models stay within their
context window.

### lib/db.sh — the single source of truth

`session_new` / `session_load` / `sessions_list`, `msg_add` / `msg_delete`,
`tool_call_start`/`tool_call_finish` (the audit row is written BEFORE
execution — a crash mid-tool still leaves a trail), and the two stars:
`build_context_json` (rebuild + trim against the current profile's
`CONTEXT_LIMIT`, prepending an omission note) and `log_api_call` (raw
wire JSON + tokens + latency). Plus `replay()`, `transcript_append`
(the human-readable `sessions/<id>/transcript.log`), and `cost_report`
(totals computed straight from `api_calls`, so the report and the raw
rows cannot disagree).

### lib/prompt.sh — the system prompt, always fresh

`system_prompt` is assembled at request time from
`system_prompt_base()` (the built-in persona, or `SYSTEM_PROMPT_FILE`
after a `/prompt` edit) plus the current skills index, the tool
protocol, and the current profile line. It is never stored, so it can
never go stale, and an edit can never remove the tool protocol — only
the persona paragraph is editable.

### lib/skills.sh — skills as files

A skill is a markdown file with a `<!-- name: ... trigger: ... -->`
header and a checklist body. The index (one line per skill) rides in
every system prompt; bodies are injected on demand by `/use` or by the
model's own `use_skill` call. Adding a skill = dropping a file in
`skills/`. Nothing registers.

### lib/ui.sh + lib/widgets.sh — the modal layer (whiptail, or plain)

`ui.sh` is the policy: `UI_MODE=auto|plain|whiptail`. Auto = dialogs
only when both fds are ttys, `TERM` isn't dumb, and whiptail exists,
plus the geometry helper, the bold-green ANSI Shadow startup title
(`ui_banner`, controlled by `BANNER=auto|1|0`), and the per-prompt status
line (`ui_status_line` / `ui_prompt_status`, controlled by
`PROMPT_STATUS=auto|1|0`). On interactive ttys, `ui_prompt_status` prints
the dimmed session/profile/model/thinking/workspace line, framed by a `-` rule above and below (terminal width, 80 if
unknown), right above every
`> ` prompt so mid-session switches stay visible without cursor tricks;
piped runs skip it and emit the status line once at startup. `widgets.sh`
(the step 11 split) is the seven widgets: `ui_confirm`, `ui_menu`,
`ui_inputbox`, `ui_passwordbox`, `ui_textbox`, `ui_tailbox`, `ui_editbox`.
Every widget has a plain `read`/`cat` fallback, so nothing ever *requires*
whiptail. The chat surface is never a dialog — only discrete decisions are.

The fd dance, because it is the interesting part: whiptail draws its
box on **stdout** and prints the user's answer on **stderr**; Cancel
exits 1, ESC exits 255. So:

```bash
out=$(whiptail --menu ... 3>&1 1>&2 2>&3) || rc=$?
```

reads as: fd3 := the capture pipe; fd1 (the box) := the terminal; fd2
(the answer) := the capture. The `|| rc=$?` is not decoration — under
`set -e`, "the user pressed Cancel" would otherwise kill the process
(pitfall #21). Widgets with no answer are called directly with `1>&2`
so the box never lands in some enclosing `$()` capture.

The approval gate uses this for an escalation trick: `approve
"desc" details_file` shows a `--defaultno` yes/no; if the user presses
ESC, the details file (the *prospective* diff, computed before
approval) opens in a `--scrolltext --textbox` and the question is
re-asked. Cancel, or ESC without details, is a plain No.

### lib/repl_cmds.sh — REPL commands built on the ui layer

The profile picker and session picker (menus that feed `switch_profile`
/ `session_load`), `/models` browsing, `/prompt` (edit the persona into
`SYSTEM_PROMPT_FILE`, event logged), `/key` (hidden entry of the
current profile's API key — applied live, optionally persisted to
`.env` via `env_upsert`, which passes the secret through `ENVIRON`
rather than `awk -v` so it never shows up in `ps`; the value itself is
never logged or stored in any table), and `/transcript` (a live
`--tailbox` over this session's transcript.log, plain `tail`
otherwise).

## The database

Five tables in `mini-harness.db` (schema.sql, WAL mode, idempotent):

| table | one row per ... | the fields that matter |
|---|---|---|
| `sessions` | conversation | `current_profile/model/base_url` (updated on every switch), `title`, `cwd` |
| `messages` | message (user, assistant, or tool result as user text) | `content`, `thinking` (stored, never sent back), `model` per turn |
| `tool_calls` | tool invocation, **written before execution** | `args_json`, `result`, `exit_code`, `duration_ms`, `approved` (0 = refused/denied — refusals are audited too) |
| `api_calls` | wire request, **including every failed retry and curl failure (`http_status=0`)** | `request_json`, `response_json` (raw), `http_status`, tokens, `latency_ms` |
| `session_events` | noteworthy fact | kinds: `session_start`, `profile_switch`, `model_switch`, `sampling_change`, `thinking_change`, `api_retry`, `prompt_edit`, `api_key_set` |

Two ground rules hold everywhere: the DB is the source of truth for
rebuilds, and the plain-text `sessions/<id>/transcript.log` is the
human-readable mirror (`--replay` reads the DB; `/transcript` tails the
log).

## Providers and sampling in one screen

```bash
PROFILE=local                       # default profile
BASE_URL_LOCAL=http://127.0.0.1:8080/v1
API_KEY_LOCAL=                      # empty = no Authorization header
MODEL_LOCAL=qwen3-8b
TIMEOUT_LOCAL=300
CONTEXT_LIMIT_LOCAL=8192            # tokens; drives context trimming
TEMPERATURE_LOCAL=0.7               # 9 optional sampling knobs; unset = not sent
TOP_K_LOCAL=40
REPETITION_PENALTY_LOCAL=1.1
RENAME_LOCAL={"repetition_penalty":"repeat_penalty"}   # llama.cpp spelling
#THINKING_LOCAL=medium              # off | low | medium | high | default
#THINKING_FORMAT_LOCAL=reasoning_effort  # reasoning_effort|reasoning|chat_template_kwargs|think
EXTRA_LOCAL={"max_tokens":4096}     # merged last: the escape hatch
#STREAM_LOCAL=1                     # SSE streaming for this profile
```

A second profile is just another `BASE_URL_<NAME>` block.
`/profile openrouter` mid-session re-points everything and re-trims the
context to the new limit on the next turn; the switch is recorded in
`session_events` and visible in `--replay`.

## Testing without a provider

The whole system is testable with zero tokens and no network:

- `scripts/mock_llm.py` — an OpenAI-compatible endpoint whose replies are
  scripted by magic words in your prompt: `TOOL: echo hi` replies with a
  ```tool fence; `TOOL: {"name":"edit_file",...}` uses the JSON verbatim;
  `PARAMS:` echoes every non-messages request field (so tests can prove
  what the merge actually sent); `FAIL:` returns 500;
  `RETRY: 2 then succeed` fails twice with 429 + `Retry-After: 1`;
  `RETRY5:` does 500s without a header; `NOREASON:` omits reasoning from
  SSE chunks and `REASON_ALT:` uses Ollama/OpenRouter's `delta.reasoning`.
  Otherwise every reply carries `reasoning_content`, and `stream:true` gets
  real SSE chunks.
- `scripts/fake_whiptail` — a contract double for whiptail (box → stdout,
  answer → stderr, rc 0/1/255), scripted with `FAKE_WHIPTAIL_SCRIPT=esc,ok`
  sequences and `FAKE_WHIPTAIL_ANSWER`, logging each call to
  `FAKE_WHIPTAIL_LOG`. Symlink it onto PATH as `whiptail` and force
  `UI_MODE=whiptail` — the explicit test seam for dialog code.
- `scripts/unit_tests.sh` — parser, denylist, jail, file tools, thinking
  extraction, retry math, `--diff`, and the ui layer against the double;
  plus a `bash -n` gate on every file (a half-applied edit once shipped a
  syntax error; the gate catches it before anything runs).
- `scripts/e2e_tests.sh` — boots the mock, drives the real `./mini-harness`
  through piped one-shots and REPL-input files, and asserts on stdout and
  the DB. It also runs one scenario under a **real pty** via
  `script -qec` — that is how "Cancel on the approval gate in a tty logs
  a denial and the session continues" is tested without a human.

## Environment variables

| variable | default | meaning |
|---|---|---|
| `ENV_FILE` | `<repo>/.env` | profile file (gitignored) |
| `WORKSPACE` | `.` | the path jail root for file tools |
| `DB` | `<repo>/mini-harness.db` | SQLite file (gitignored) |
| `TRANSCRIPT_DIR` | `<repo>/sessions` | per-session transcript.log (gitignored) |
| `SYSTEM_PROMPT_FILE` | `<repo>/system_prompt.txt` | written by `/prompt` (gitignored) |
| `FAVORITES_FILE` | `<repo>/favorites.txt` | `/fav` starred models (gitignored) |
| `UI_MODE` | `auto` | `auto` / `plain` / `whiptail` |
| `STREAM_<P>` | off | SSE streaming for profile P |
| `MAX_API_RETRIES` | 3 | extra attempts on 429/5xx |
| `BACKOFF_BASE_MS` / `BACKOFF_MAX_MS` | 1000 / 30000 | backoff curve + Retry-After cap |
| `CMD_TIMEOUT` | 60 | bash_exec timeout |
| `MAX_BYTES` | 48000 | tool output / file read truncation |
| `TAG_MAX_BYTES` | `min(MAX_BYTES, CONTEXT_LIMIT * 3 / 2)` | max combined bytes injected by `@file` tags per turn |
| `MAX_TOOL_ROUNDS` | 12 | tool-loop bound per turn |
| `SPINNER` | 1 | curl spinner on a tty (0 disables) |
| `BANNER` | `auto` | startup ANSI Shadow title banner in the REPL (`auto` = tty only, `1` = always, `0` = off) |
| `PROMPT_STATUS` | `auto` | dimmed status line between two `-` rule lines above every `> ` prompt (`auto` = interactive tty only, `1` = always, `0` = off) |
| `ALLOW_OVERWRITE` | 0 | let write_file replace existing files |
| `YOLO` | 0 | skip the approval gate (same as `--yolo`) |

Process environment always beats `.env` — that is how the test suites
override single knobs.

## Where the bodies are buried

Every trap this project hit is written down in
`skills/bash-pitfalls.md` — read it before contributing. The ones most
likely to bite again: `$()` eats *all* trailing newlines (use the
`printf x` sentinel), `$(<file; cmd)` silently does not read the file,
`grep -q` can SIGPIPE a producer under `pipefail`, `read` in a pipe runs
in a subshell (variables vanish), a `local x=$(cmd)` hides the exit
code, whiptail Cancel is a set -e death without rc isolation, and
`read -r a b` does not split on spaces when `IFS=$'\n\t'` (scope a
one-shot `IFS=' '` prefix instead), and `{k: ($v | select(. != ""))}` in
jq emits `empty` and drops the whole enclosing object when `$v` is empty
(merge optional keys conditionally with `+ (if ... then {...} else {} end)`
instead). Every one of these was found by a test or a live run, not by
review.

## What to try next

Ideas that fit the architecture (each is a small diff, by design):
- a `glob`/`grep` tool (read-only, no approval needed — copy
  `tool_read_file`'s shape)
- per-skill `use_skill` counters from the `tool_calls` table (a single
  GROUP BY)
- native function-calling as an `EXTRA_<P>`-style flag layer, keeping the
  text protocol the default (AGENTS.md's "flagged extra")
- context eviction that summarizes instead of just dropping oldest rows
  (the trimmer is one function in `db.sh`)
