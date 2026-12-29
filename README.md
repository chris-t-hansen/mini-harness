```text
               ███╗   ███╗██╗███╗   ██╗██╗
               ████╗ ████║██║████╗  ██║██║
               ██╔████╔██║██║██╔██╗ ██║██║
               ██║╚██╔╝██║██║██║╚██╗██║██║
               ██║ ╚═╝ ██║██║██║ ╚████║██║
               ╚═╝     ╚═╝╚═╝╚═╝  ╚═══╝╚═╝
██╗  ██╗ █████╗ ██████╗ ███╗   ██╗███████╗███████╗███████╗
██║  ██║██╔══██╗██╔══██╗████╗  ██║██╔════╝██╔════╝██╔════╝
███████║███████║██████╔╝██╔██╗ ██║█████╗  ███████╗███████╗
██╔══██║██╔══██║██╔══██╗██║╚██╗██║██╔══╝  ╚════██║╚════██║
██║  ██║██║  ██║██║  ██║██║ ╚████║███████╗███████║███████║
╚═╝  ╚═╝╚═╝  ╚═╝╚═╝  ╚═╝╚═╝  ╚═══╝╚══════╝╚══════╝╚══════╝
```

# mini-harness — a minimal AI coding agent in pure bash

One entry-point script plus a handful of sourced libraries that talk to any
OpenAI-compatible chat endpoint, execute tools, and keep the entire
conversation in SQLite. Built as a learning exercise: every design choice is
something worth internalizing about agents, transports, and provider
portability.

No SDKs. Dependencies: `bash`, `curl`, `jq`, `sqlite3` (whiptail optional).

## Why this exists

The interesting problems in an agent harness are not the model — they are the
plumbing. This project makes the plumbing the point:

- **SQLite is the transcript.** The request payload is rebuilt from the
  database at the start of every turn, so nothing conversation-shaped lives in
  process memory. Resume, replay, token accounting, context trimming, and
  provider switching all fall out of this one decision.
- **One config shape for every provider.** llama.cpp's server, LM Studio,
  Ollama's OpenAI-compatible endpoint, OpenRouter, and Vercel AI Gateway all
  speak `/v1/chat/completions`. A provider is a profile in `.env`, not a code
  path. Switching providers mid-session is a command, not a redesign.
- **A text tool protocol instead of native function-calling** (native is a
  flagged extra). Tool history becomes plain text, which is portable to any
  model — including small local ones that mangle `tool_calls` objects.
- **Skills as files.** Coding instructions (code review, debugging, test-first
  workflows) live in `skills/*.md` and the model loads them on demand.

## Features

- REPL (`./mini-harness`) and one-shot (`./mini-harness "do thing"`) sharing one turn loop
- `@file` and `@file:start-end` prompt tagging (works in both REPL and one-shot;
  jail-checked, binary-guarded, and budget-capped to `CONTEXT_LIMIT`)
- Tools: `read_file`, `write_file`, `edit_file`, `bash_exec`, `use_skill`
- Mid-session provider and model switching (`/profile openrouter`, `/profile local`)
- Model discovery: `/models [substring]` with a favorites shortlist (`/fav`,
  `/unfav`) and per-session model overrides (`/profile <profile> <model-id>`)
- Sampling controls per profile: temperature, top_p, top_k, top_a, min_p,
  frequency_penalty, repetition_penalty, presence_penalty, max_tokens —
  with a per-provider field-rename/drop map (`/sampling`, `--sampling k=v`)
- Thinking level controls per profile and at runtime (`off`, `low`, `medium`,
  `high`, `default`) via `/thinking`, `--thinking`, and `THINKING_<P>` /
  `THINKING_FORMAT_<P>` (supports `reasoning_effort`, nested `reasoning`,
  `chat_template_kwargs`, and `think`)
- Session persistence, `--resume` (by id or interactive menu), `--replay`
- Reasoning-trace capture (stored, never sent back to providers)
- Per-call raw request/response logging with token and latency accounting
- Retry with backoff on 429/5xx — `Retry-After` honored, every attempt
  (retried, exhausted, or fatal) audited in `api_calls` + `session_events`
- `--diff`: a `diff -u` after write/edit, shown to the model and logged
  to the transcript
- Spinner during network waits (tty-only, kill -0 loop; `SPINNER=0` off)
- Optional SSE streaming per profile (`STREAM_<P>=1`): live deltas on a
  tty, reconstructed responses for logging/`/usage` when piped
- Workspace path jail, command denylist, approval gate (`--yolo` to bypass)
- Optional whiptail UI layer (`UI_MODE=auto|plain|whiptail`) for approvals
  (default-No, ESC shows the prospective diff), profile/session menus,
  `/prompt` persona editing, hidden `/key` entry, and a `/transcript`
  tailbox; plain fallbacks everywhere, chat surface stays plain ANSI
- Interactive REPL startup banner (`BANNER=auto|1|0`) and per-prompt dimmed
  status line framed by `-` rule lines above `> ` (`PROMPT_STATUS=auto|1|0`), updating live as you
  switch profiles, models, thinking levels, or sessions
- Context trimming driven by per-profile context limits

## Requirements

- bash 4.4+ (5.x recommended), curl, jq, sqlite3, coreutils (`timeout`, `realpath`)
- Optional: whiptail (Debian/Ubuntu: preinstalled; elsewhere `apt install whiptail`)
- Any OpenAI-compatible endpoint: a local llama.cpp / Ollama / LM Studio
  server, an [OpenRouter](https://openrouter.ai/docs/api_reference/overview)
  key, or a [Vercel AI Gateway](https://vercel.com/docs/ai-gateway/sdks-and-apis/openai-chat-completions) token

### Running local models

The harness has no opinion: it speaks HTTP to any OpenAI-compatible
`/v1/chat/completions` server, so you pick the runtime and point a profile's
`BASE_URL_*` at it:

| Runtime | Start command | `BASE_URL_*` |
|---|---|---|
| llama.cpp | `llama-server -m model.gguf --port 8080` | `http://127.0.0.1:8080/v1` |
| Ollama | `ollama serve` | `http://127.0.0.1:11434/v1` |
| LM Studio | (developer tab, server on) | `http://127.0.0.1:1234/v1` |
| vLLM | `vllm serve model ...` | `http://127.0.0.1:8000/v1` |

llama.cpp is the reference for sampling coverage (it accepts the full knob
set, though it spells `repetition_penalty` as `repeat_penalty` — that is what
`RENAME_<P>` is for). Ollama and LM Studio trade knobs for convenience;
vLLM accepts nearly everything.

## Quick start

```bash
git clone https://github.com/chris-t-hansen/mini-harness.git && cd mini-harness
cp .env.example .env
$EDITOR .env           # set PROFILE and one BASE_URL_*/API_KEY_*/MODEL_* trio
./mini-harness "introduce yourself and list the tools you can use"
./mini-harness              # REPL mode
```

### `.env` example

```bash
PROFILE=local

BASE_URL_LOCAL=http://127.0.0.1:8080/v1
API_KEY_LOCAL=
MODEL_LOCAL=qwen3-8b
TIMEOUT_LOCAL=300
CONTEXT_LIMIT_LOCAL=8192
TEMPERATURE_LOCAL=0.7
TOP_K_LOCAL=40
MIN_P_LOCAL=0.05
REPETITION_PENALTY_LOCAL=1.1
RENAME_LOCAL={"repetition_penalty":"repeat_penalty"}

BASE_URL_OLLAMA=http://127.0.0.1:11434/v1
API_KEY_OLLAMA=
MODEL_OLLAMA=qwen3:8b
TIMEOUT_OLLAMA=300
CONTEXT_LIMIT_OLLAMA=8192
STREAM_OLLAMA=1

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
MAX_TOOL_ROUNDS=12
MAX_API_RETRIES=3
BACKOFF_BASE_MS=1000
BACKOFF_MAX_MS=30000
#STREAM_LOCAL=1                        # SSE streaming for the profile above
#ALLOW_OVERWRITE=1                     # let write_file replace existing files
UI_MODE=auto
```

Note the model naming differences per provider (`qwen3-8b` vs
`qwen/qwen3-8b`): that is exactly the kind of thing profiles absorb. The
`EXTRA_<PROFILE>` JSON is merged into every request body, which is how
provider quirks like `max_tokens` are handled without code.

## Usage

```bash
./mini-harness "one-shot prompt"
./mini-harness "review @README.md"      # attach a workspace file directly
./mini-harness "check @lib/tags.sh:1-40" # attach a specific line slice (great for small models)
./mini-harness                          # interactive REPL (@file works here too)
./mini-harness --resume 12              # continue a session
./mini-harness --resume                 # pick from a menu
./mini-harness --replay 12              # print a transcript (thinking dimmed)
./mini-harness --profile openrouter "..." # one-shot on a specific profile
./mini-harness --sampling temp=0.7 --sampling top_k=40 "..."
./mini-harness --thinking high "..."    # set reasoning effort (off|low|medium|high|default)
./mini-harness --models qwen            # list the provider's models, favorites first
./mini-harness --yolo "..."             # skip the tool approval gate
./mini-harness --yolo --diff "..."      # + diff -u after every write/edit
./mini-harness --usage                  # token usage, every session
```

REPL commands:

| Command | Effect |
|---|---|
| `/profile` | interactive profile/model picker, switches mid-session |
| `/profile <profile>` | switch provider+model immediately |
| `/profile <profile> <model-id>` | switch and use a specific model this session |
| `/models [substring]` | browse the provider's catalog, favorites first |
| `/fav <id>` / `/unfav <id>` | star / unstar a model for this profile |
| `/sampling [key value]` | show or set sampling knobs (`off` unsets) |
| `/thinking [level]` | show/pick or set thinking level (`off`\|`low`\|`medium`\|`high`\|`default`) |
| `/skills` | list available skills |
| `/use <skill>` | inject a skill's instructions into the next turn |
| `/usage [all]` | token usage for this session (or every session) |
| `/prompt` | edit the system-prompt persona (saved to `SYSTEM_PROMPT_FILE`; skills + tool protocol are always re-appended) |
| `/key` | enter the current profile's API key (hidden input; live for the session, optionally saved to `.env`) |
| `/transcript` | view this session's `transcript.log` (tailbox when dialogs are on) |
| `/new`, `/resume [id]`, `/exit` | session management |

### Switching providers mid-session

Start on a local model, hit a task it handles badly, and switch:

```
› /profile openrouter
[switched: local -> openrouter, model qwen/qwen3-8b]
› now refactor the function you just read
```

The next request is rebuilt from SQLite against the new profile: new base URL,
new model id, and context re-trimmed to the new profile's `CONTEXT_LIMIT` —
so dropping from a 128k cloud model to an 8k local model is handled on the
same turn. Switches are recorded in `session_events` and visible in `--replay`.
Every assistant message also records which model produced it.

### Tuning sampling per provider

All nine knobs are per-profile env vars — set only what the provider accepts;
anything unset is simply not sent:

```bash
TEMPERATURE_LOCAL=0.7
TOP_K_LOCAL=40
MIN_P_LOCAL=0.05
REPETITION_PENALTY_LOCAL=1.1
RENAME_LOCAL={"repetition_penalty":"repeat_penalty"}
```

`RENAME_<P>` is a JSON map from our canonical field names to the provider's
(renaming `repetition_penalty` to llama.cpp's `repeat_penalty` above); mapping
a name to `""` drops it entirely, which is how you keep `top_k`/`top_a`/`min_p`
away from strict OpenAI-style endpoints that reject unknown fields. At runtime,
`/sampling` shows the current state, `/sampling temp 0.9` changes it, and the
one-shot `--sampling temp=0.9` flag scripts it. Knob changes are logged to
`session_events`; the raw wire JSON in `api_calls.request_json` is ground truth.

### Controlling thinking levels

For reasoning-capable models, set a default per profile in `.env` or change it
live in the REPL or on the command line:

```bash
THINKING_OLLAMA=medium                  # off | low | medium | high | default (unset = not sent)
THINKING_FORMAT_OLLAMA=reasoning_effort # optional; default is reasoning_effort
```

At runtime:
- `/thinking` shows the current level and wire format (or opens a menu picker when whiptail dialogs are active).
- `/thinking off`, `/thinking low`, `/thinking medium`, `/thinking high`, or `/thinking default` changes it for the current session and logs a `thinking_change` event to `session_events`.
- `--thinking <level>` sets it from the command line (overrides `.env`, even when combined with `--profile`).
- When set, the active level is shown in the startup status line (`| thinking <level>`).

`THINKING_FORMAT_<P>` adapts the outbound wire shape without provider-specific code:
- `reasoning_effort` *(default)*: `{"reasoning_effort":"low"|"medium"|"high"|"none"}` — OpenAI, Ollama (`/v1/chat/completions`), OpenRouter, Vercel AI Gateway, and modern llama.cpp.
- `reasoning`: `{"reasoning":{"effort":"low"|"medium"|"high"|"none"}}` — OpenRouter nested format.
- `chat_template_kwargs`: `{"chat_template_kwargs":{"enable_thinking":true|false}}` — llama.cpp / vLLM Qwen3/DeepSeek toggle.
- `think`: `{"think":false|"low"|"medium"|"high"}`.

### Tools

| Tool | Behavior |
|---|---|
| `read_file` | path-jailed, line-numbered, truncated to `MAX_BYTES` |
| `write_file` | refuses silent overwrites without config flag |
| `edit_file` | exact-string replace, preserves trailing newlines, reports match count |
| `bash_exec` | `timeout`-bounded, stdout/stderr/exit-code captured, denylisted commands refused |
| `use_skill` | loads a `skills/*.md` body into the conversation |

The model calls tools with a fenced block:

````
```tool
{"name":"read_file","args":{"path":"lib/tools.sh"}}
```
````

Unknown tool names return the whitelist as the result, so the model
self-corrects. All calls are logged to the `tool_calls` table before they run.

### Skills

`skills/*.md` files carry a name and trigger line in an HTML comment header.
The index (one line per skill) is always in the system prompt; the body is
only injected when the model calls `use_skill` (or you run `/use`). Shipped
starter skills: `code-review`, `debug`, `test-first`, `refactor`,
`git-commit`, `explore`, `bash-pitfalls`. Write your own by dropping a file
in `skills/` — no registration step.

### Deleting sessions

`./delete-session.sh <id>` deletes one session. It asks you to type the id
to confirm (`--yes` skips the prompt), first writes a verified JSON backup to
`${XDG_DATA_HOME:-~/.local/share}/mini-harness-backups` (outside the
workspace), then removes the session's rows and its `sessions/<id>/` files in
a single transaction.

```bash
./delete-session.sh 12 --dry-run             # show the plan, change nothing
./delete-session.sh 12                       # confirm by typing 12
./delete-session.sh --restore <backup.json>  # bring a deleted session back
./delete-session.sh --clean-orphans          # remove session dirs with no DB row
```


Other options: `--db`, `--backup-dir`, `--sessions-dir`. Backup files match
`session-*-backup-*.json` in `.gitignore`.

Ids are never reused (`AUTOINCREMENT`). The first start after upgrading to 0.1.04
migrates an older `mini-harness.db` automatically, after copying it to
`${XDG_DATA_HOME:-~/.local/share}/mini-harness-backups/mini-harness-pre-autoincrement-<timestamp>.db`.


## Project layout

```
mini-harness       entry point (arg parsing, REPL, turn loop)
lib/config.sh      .env loader, profiles, mid-session switching
lib/tuning.sh      sampling knobs, thinking levels, model overrides, favorites
lib/transport.sh   payload building, curl, 429/5xx backoff retries, response validation
lib/spinner.sh     curl spinner + background curl capture (tty-only)
lib/stream.sh      SSE streaming (STREAM=1): delta parsing, response reconstruction
lib/tools.sh       tool dispatcher, whitelist, approval gate, path jail, bash_exec
lib/files.sh       tool_read_file + tool_write_file (overwrite guard, --diff)
lib/edit.sh        tool_edit_file (literal find/replace + diff receipt)
lib/tags.sh        @file / @file:start-end prompt tagging (jailed, budget-capped)
lib/skills.sh      skills index, rendering, use_skill
lib/db.sh          schema, inserts, payload rebuild, context trimmer
lib/migrate.sh     one-time AUTOINCREMENT migration of an older database (pre-migration backup first)
lib/prompt.sh      system prompt assembly, skills index injection
lib/ui.sh          UI_MODE detection, geometry, tty checks, startup banner, prompt status
lib/widgets.sh     the seven dialog widgets + plain fallbacks
lib/repl_cmds.sh   REPL commands: pickers, /models, /prompt, /key, /transcript
schema.sql         SQLite schema
delete-session.sh  safe session deletion with verified backup, --restore, --clean-orphans
skills/            markdown skill files
favorites.txt      your starred models per profile (gitignored)
system_prompt.txt  /prompt-edited persona override (gitignored)
scripts/mock_llm.py    offline OpenAI-compatible mock (magic words + SSE)
scripts/fake_whiptail   whiptail contract double for dialog tests
scripts/unit_tests.sh  parser/denylist/jail/retry/diff/ui/tags unit tests
scripts/e2e_tests.sh   offline end-to-end suite (retries, streaming, --diff, UI/pty, tags)
```

A human-oriented tour of the whole codebase — what each file does and
how a turn flows through them — is in [GUIDE.md](GUIDE.md).

The database (`mini-harness.db`) holds `sessions`, `messages` (with `thinking`
and per-turn `model`), `tool_calls`, `api_calls` (raw requests/responses,
tokens, latency), and `session_events`. A plain-text
`sessions/<id>/transcript.log` is appended every turn as the human-readable
ground truth.

## Safety

Every path is jailed to `WORKSPACE` via `realpath` prefix check. A command
denylist refuses the classics (`rm -rf /`, `mkfs`, `dd of=/dev/`, `curl|sh`).
Destructive tool calls prompt for approval by default. The gate covers the
mutating tools only (`bash_exec`, `write_file`, `edit_file`) — `read_file`
is read-only and runs freely. `--yolo` auto-approves; a non-interactive
run without `--yolo` (piped prompt / one-shot) is denied rather than
guessed. `write_file` also refuses to overwrite existing files unless
`ALLOW_OVERWRITE=1` or `--yolo` (use `edit_file` for changes). Every call —
approved, denied, or hard-refused — is logged to `tool_calls` before it
runs. Model output is never `eval`'d. This is a learning
harness, not a hardened product — run it in a workspace you can afford to lose.

## Building it yourself

The full build process — milestones, corrected reference snippets,
definition-of-done checks per step, and an offline mock server so transport
work costs zero tokens — is in [AGENTS.md](AGENTS.md). It is written to be
followable by a human or an AI agent, in order, without further design
decisions.

Candidate ideas for future improvements (especially for educational clarity
and running smoothly on 2B–4B local models) are tracked in
[FOLLOWUP.md](FOLLOWUP.md) as proposals for consideration — keeping
[AGENTS.md](AGENTS.md) focused on what is already built and verified.

## Status

Steps 0-11 of the build plan are implemented and tested (offline, against the
bundled mock LLM server, a unit-test script, and an end-to-end suite that
includes a real-pty run and a whiptail contract double), plus post-step-11
additions (`@file` / `@file:start-end` prompt tagging, small-model
refinements, and `/thinking` / `--thinking` level controls): scaffold, transport, session persistence, provider profiles,
mid-session switching, the skills library (both forms: REPL `/use` and the
model-invoked `use_skill` tool), the sampling-knob layer with provider rename
maps, model discovery with favorites (`/models`, `/fav`, `--models`),
`--replay`, the `bash_exec` tool loop with a command denylist, the file tools
(`read_file`/`write_file`/`edit_file`) with the workspace path jail and
approval gate, `@file` prompt tagging, reasoning-trace capture from three
provider conventions, a plain-text `transcript.log` per session, a token cost
report (`/usage`, `--usage`), 429/5xx backoff retries with `Retry-After`
honored, `--diff` mode, the tty spinner, SSE streaming (`STREAM_<P>=1`), and
the whiptail modal layer (`UI_MODE`, dialog approvals with ESC diff
escalation, `/prompt`, `/key`, `/transcript`).

Run the two mocks and try it with zero tokens:

```bash
python3 scripts/mock_llm.py --port 9371 --model mock-a-8b &
python3 scripts/mock_llm.py --port 9372 --model mock-b-70b &
./mini-harness "hello"                          # one-shot
./mini-harness "TOOL: echo hi"                  # full tool loop: call, execute, reply
./mini-harness --yolo 'TOOL: {"name":"write_file","args":{"path":"demo.txt","content":"hi\n"}}'
./mini-harness --yolo --diff 'TOOL: {"name":"write_file","args":{"path":"demo.txt","content":"hi\n"}}'
./mini-harness --yolo 'TOOL: {"name":"use_skill","args":{"skill":"debug"}}'   # model loads a skill
./mini-harness "say PARAMS:"                    # reply echoes the request fields sent
./mini-harness --models                         # browse the mock catalog
./mini-harness --resume 1 --profile mockb "hi"    # mid-session switch
./mini-harness --replay 1                       # transcript with both models
bash scripts/unit_tests.sh                 # parser/denylist/jail/retry/diff/ui units
bash scripts/e2e_tests.sh                  # full offline e2e (retries, streaming, UI, pty)

# whiptail dialogs without whiptail installed (the contract double):
mkdir -p bin && ln -s "$PWD/scripts/fake_whiptail" bin/whiptail
printf '/profile\nhello\n/exit\n' | PATH="$PWD/bin:$PATH" UI_MODE=whiptail \
  ./mini-harness --profile mocka
```
