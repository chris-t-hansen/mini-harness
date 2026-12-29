# Old versions of mini-harness

This folder holds the archived early versions of mini-harness. They are historical prototypes, kept to show how the project started. They are not maintained. The maintained version is the `mini-harness` entry point and its `lib/` modules in the repository root.

## What is in this folder

| File | Description |
|---|---|
| `old_version/mini-harness.sh` | First prototype: a chat-only harness built on bash, whiptail, curl, and jq. |
| `old_version/mini_harness.py` | Second prototype: a Python and Textual rewrite that adds native tool calling. |
| `old_version/mini_harness_screenshot.svg` | Terminal screenshot of the Python prototype. |

## Bash prototype: mini-harness.sh

A chat-only harness in one bash script (232 lines). It needs `bash`, `whiptail`, `curl`, and `jq`, and checks for all three tools at startup. The defaults point at Ollama (`BASE_URL=http://localhost:11434/v1`, `MODEL=qwen3:4b`), and any OpenAI-style endpoint works by changing `BASE_URL` (plus `API_KEY` for cloud APIs).

**Chat loop.** The API is stateless, so each message repeats the same steps:

1. Append the user message to the history.
2. POST the whole history to `$BASE_URL/chat/completions` (`send_chat`).
3. Append the assistant reply to the history.

The request is built with `jq -n` as `{model, messages, stream:false}` and sent with `curl --max-time 120`. It is not streamed because whiptail cannot render a stream, so the full reply is shown after it arrives.

**History.** The shell variable `HISTORY` holds the messages as a JSON array. It is the only memory and is lost on exit. A plain-text transcript in a temp directory feeds "View conversation". If `SYSTEM_PROMPT` is set, it becomes the first message.

**Config.** Settings are saved to `~/.mini_harness.conf`. Set `MINI_HARNESS_CONFIG` to use another path. The file stores `BASE_URL`, `MODEL`, `API_KEY`, and `SYSTEM_PROMPT`, and is read back with `source`.

**Menus.**

- Main menu: Send a message, View conversation, Settings, Debug: show last raw response, Clear conversation, Quit.
- Settings: edit base URL, model name, API key, and system prompt (applies after Clear), or pick a model from `/v1/models`.
- The input box is single-line only.

**No tool calling.** The script only chats. It cannot read files or run commands. A comment at the end lists tool calling, streaming, context trimming, and sub-agents under "Ideas for v2".

**The fd swap.** The script wraps whiptail as `ui() { whiptail "$@" 3>&1 1>&2 2>&3; }`. whiptail draws its UI on stdout and returns the chosen value on stderr. Swapping the two lets `$( )` capture the value while the UI still draws on the terminal.

## Python prototype: mini_harness.py

A rewrite in Python 3 (504 lines) that adds native tool calling. It uses Textual for the UI (`pip install textual`) and the standard library `urllib` and `json` for HTTP, so there are no other dependencies. The model must support the OpenAI `tools` API (the source names qwen3, qwen2.5-coder, and llama3.1+ via Ollama).

**Tool-calling loop.** Each message runs this loop:

1. Send the whole history plus the tool schemas (`TOOLS_SCHEMA`) to `/chat/completions`.
2. If the reply has `tool_calls`, ask for approval, then run each tool.
3. Append each result as a `role:"tool"` message with its `tool_call_id`, and ask the model again.
4. Stop when a reply has no tool calls, or after `MAX_STEPS = 12` round-trips.

**Tools.**

- `read_file`: read a file.
- `write_file`: write a file.
- `edit_file`: replace `old_string` with `new_string`. `old_string` must match exactly once, otherwise the tool returns an error.
- `run_shell`: run a shell command with a 60 second timeout.

Output from any tool is clipped to 8000 characters (`CLIP`). Exceptions are returned to the model as error strings. The file tools have no path restriction, and `run_shell` runs as the user.

**Approval gate.** Before `write_file`, `edit_file`, or `run_shell` runs, a modal screen asks: `y` allows once, `a` allows for the rest of the session, and `n` or Esc denies. `read_file` is never gated. A denial is fed back to the model as the tool result, so it can change course.

**Slash commands.** The handled commands are `/help`, `/model <name>`, `/url <base_url>`, `/key <api_key>`, `/system <prompt>`, `/config`, `/clear`, and `/quit`. `/help` also lists `/save`, but no handler exists for it, so it reports an unknown command (settings are already saved on each change).

**Config.** Settings are saved to `~/.mini_harness_py.json`. Set `MINI_HARNESS_PY_CONFIG` to use another path. The file stores `base_url`, `model`, `api_key`, `system_prompt`, and `approve_actions`.

**From whiptail to Textual.** The whiptail menus became Textual widgets (a `RichLog` transcript, an `Input` box, and a modal `ConfirmScreen`). The settings menu became the slash commands above. The network request and agent loop run in a thread worker (`@work(thread=True, exclusive=True)`), which asks the UI thread for approval through `call_from_thread`. History is an in-memory list and is lost on exit.

## Screenshot

![Screenshot of the Python prototype (mini_harness.py)](mini_harness_screenshot.svg)

[mini_harness_screenshot.svg](mini_harness_screenshot.svg) is a terminal capture of the Python prototype, not the bash one. It shows a chat turn, a `read_file` tool call with its result, and a `run_shell` tool call with its result. Below the transcript are the input box with its `/help` placeholder and the `^q Quit` footer.

## How they grew into the current harness

The current harness (`mini-harness` and `lib/*.sh` in the repository root) is a third design, not a patch of either prototype. It keeps the useful ideas from both and changes the parts that limited them. For the current design, read [../README.md](../README.md), [../AGENTS.md](../AGENTS.md), and [../CHANGELOG.md](../CHANGELOG.md).

| | Bash prototype | Python prototype | Current harness |
|---|---|---|---|
| Language | bash | Python 3 with Textual | pure bash (`curl`, `jq`, `sqlite3`; whiptail optional) |
| UI | whiptail menus | Textual widgets and slash commands | plain REPL with slash commands, optional whiptail dialogs (`UI_MODE`) |
| History storage | in-memory JSON array (`HISTORY`) | in-memory list | SQLite database; the request is rebuilt from it every turn |
| Tool support | none (chat only) | native OpenAI `tools` calling | text tool protocol (fenced `tool` block with JSON) |
| Provider configuration | one saved config (`~/.mini_harness.conf`) | one saved config (`~/.mini_harness_py.json`) | named profiles in `.env`, switchable mid-session |
| File layout | one script | one script | entry point `mini-harness`, `lib/*.sh`, `schema.sql`, `skills/`, `scripts/` |

### Ideas kept from the bash prototype

- Stateless API: send the whole history on every request and append the reply. The current harness rebuilds that history from SQLite instead of a shell variable.
- Payloads built with `jq -n`, never by string concatenation.
- `curl` as the only transport, with no SDKs.
- whiptail dialogs, now an optional layer. The plain path stays the reference path.
- Picking a model from `/v1/models`, now `/models` with a favorites list.

### Ideas kept from the Python prototype

- Tool use: the model can read files, write files, edit files, and run commands.
- The approval gate before anything that changes files or runs commands. Reading is not gated.
- The same kinds of tools: shell, read, write, and edit (`bash_exec`, `read_file`, `write_file`, `edit_file`).
- Edit by exact match: the prototype's `edit_file` needs `old_string` to match exactly once. The current `edit_file` also requires the text to be found, reports the match count, and adds `replace_all` for several matches.
- A cap of 12 tool rounds per turn (`MAX_TOOL_ROUNDS=12`, the prototype's `MAX_STEPS = 12`).
- Truncating tool output so it cannot flood the context (`MAX_BYTES`, the prototype's `CLIP`).

### What changed

- **Back to pure bash.** The Python and Textual dependency is gone. The harness needs only `bash`, `curl`, `jq`, and `sqlite3`.
- **Text tool protocol instead of native tool calling.** The model calls a tool by writing a fenced `tool` block with one line of JSON, and results go back as plain user messages. `AGENTS.md` gives the reason: history stays portable across providers, including models with no native tool support.
- **SQLite as the transcript.** Neither prototype kept history after exit. The current harness stores every message in SQLite and rebuilds the request from it each turn. That one mechanism gives `--resume`, `--replay`, context trimming, and mid-session provider switching.
- **Named profiles in `.env`.** A single saved config became one profile per provider (`BASE_URL_<P>`, `API_KEY_<P>`, `MODEL_<P>`, plus optional extras). `/profile` switches provider or model in the middle of a session.
