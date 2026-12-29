# Design Document

## Overview

This feature adds one Markdown file, `old_version/README.md`, that explains the two archived prototypes and how they led to the current `mini-harness`. No code changes. The design therefore describes the document's structure, the source facts each section must state, and how the document is checked against the sources.

Key decisions:

- **Single file, no generated content.** The README is hand-written from a close reading of `mini-harness.sh`, `mini_harness.py`, and the SVG. A generator would add tooling for a one-time document.
- **Facts come from the sources.** Every name, default, and path in the README is copied from the source files (Requirement 6). The "Source facts" tables below are the checked list the author writes from.
- **Evolution is told as three steps.** Bash chat-only, then Python with tools, then the current bash harness. A comparison table carries the detail so the prose stays short (Requirement 5, Requirement 8).
- **Property-based testing does not fit.** The output is a static prose document. Verification uses a shell checklist (example and smoke checks) rather than generated inputs.

## Architecture

The README is derived from three inputs in `old_version/` plus two reference documents in the repository root.

```mermaid
flowchart LR
  A[old_version/mini-harness.sh] --> R[old_version/README.md]
  B[old_version/mini_harness.py] --> R
  C[old_version/mini_harness_screenshot.svg] --> R
  D[AGENTS.md sections 1, 3] --> R
  E[README.md and CHANGELOG.md root] --> R
  R -. links to .-> D
  R -. links to .-> E
```

Evolution the README narrates:

```mermaid
flowchart LR
  P1["Bash prototype<br/>chat only, whiptail menus,<br/>JSON array in memory"] --> P2["Python prototype<br/>native tool calling,<br/>Textual UI, approval gate"]
  P2 --> P3["Current harness<br/>pure bash, text tool protocol,<br/>SQLite transcript, profiles"]
  P1 -. keeps chat loop, curl+jq, whiptail .-> P3
  P2 -. keeps tools, approval gate, file tools .-> P3
```

## Components and Interfaces

The only component is the document. Its sections, in order, with the requirements each one satisfies:

| # | Heading (level 2 unless noted) | Content | Requirements |
|---|---|---|---|
| 0 | `# Old versions of mini-harness` (level 1) and intro paragraph | States these are historical prototypes and that the root `mini-harness` is maintained | 1.1, 1.2, 1.3, 1.4 |
| 1 | `## What is in this folder` | Table of the three files with one-line descriptions | 1.5, 8.1 |
| 2 | `## Bash prototype: mini-harness.sh` | Stack, chat loop, history, config, menu features, chat-only limit, fd swap | 2.1 to 2.8 |
| 3 | `## Python prototype: mini_harness.py` | Stack, tool loop, tools, approval gate, slash commands, config, thread worker, dependencies | 3.1 to 3.9 |
| 4 | `## Screenshot` | Relative image link and a one or two sentence description | 4.1 to 4.3 |
| 5 | `## How they grew into the current harness` | Comparison table, kept ideas from each prototype, what changed and why, pointers to root docs | 5.1 to 5.8 |

Constraints that apply to the whole document: repository-relative paths only, no secrets or absolute machine paths (6.4, 6.5), at most 200 lines (8.2), plain wording (8.3).

### Source facts to state

These are the exact values the README uses. They were read from the source files on 2026-12-29.

**Bash prototype (`old_version/mini-harness.sh`, 232 lines)**

| Fact | Value in source |
|---|---|
| Stack | bash, whiptail, curl, jq (the script checks for all three at startup) |
| Config file | `~/.mini_harness.conf`, overridable with `MINI_HARNESS_CONFIG` |
| Saved settings | `BASE_URL`, `MODEL`, `API_KEY`, `SYSTEM_PROMPT` |
| Defaults | `BASE_URL=http://localhost:11434/v1` (Ollama), `MODEL=qwen3:4b` |
| History | `HISTORY` shell variable holding a JSON array; a plain-text transcript in a temp dir is shown by "View conversation" |
| Request | `jq -n` builds `{model, messages, stream:false}`; `curl --max-time 120` posts to `$BASE_URL/chat/completions` |
| Why non-streaming | whiptail cannot render a stream (source comment) |
| Main menu | Send a message, View conversation, Settings, Debug: show last raw response, Clear conversation, Quit |
| Settings menu | Edit base URL, Edit model name, Pick model from `/v1/models`, Edit API key, Edit system prompt (applies after Clear) |
| Input limit | whiptail input box is single-line only |
| fd swap | `ui() { whiptail "$@" 3>&1 1>&2 2>&3; }`: whiptail draws on stdout and returns the chosen value on stderr, so the swap lets `$( )` capture the value while the UI still draws on the terminal |
| Tool calling | none; a trailing comment lists tool calling, streaming, context trimming, and sub-agents as "ideas for v2" |

**Python prototype (`old_version/mini_harness.py`, 504 lines)**

| Fact | Value in source |
|---|---|
| Stack | Python 3, Textual (`pip install textual`), stdlib `urllib` and `json` |
| Model requirement | a model that supports the OpenAI `tools` API (the docstring names qwen3, qwen2.5-coder, llama3.1+ via Ollama) |
| Config file | `~/.mini_harness_py.json`, overridable with `MINI_HARNESS_PY_CONFIG` |
| Config fields | `base_url`, `model`, `api_key`, `system_prompt`, `approve_actions` (same defaults as bash; default system prompt names the four tools) |
| Tools | `read_file`, `write_file`, `edit_file` (exact `old_string` must match exactly once), `run_shell` (60 s timeout) |
| Tool plumbing | `TOOLS_SCHEMA` sent in each request; results appended as `role:"tool"` with `tool_call_id`; output clipped to 8000 characters; exceptions returned as error strings |
| Loop guard | `MAX_STEPS = 12` tool round-trips per message; `REQUEST_TIMEOUT = 120` |
| Approval gate | modal screen: `y` allow once, `a` allow for the session, `n` or Esc deny; `read_file` is never gated; denial is fed back as "User denied this action." |
| Threading | `@work(thread=True, exclusive=True)` worker runs the agent loop; the UI thread shows the modal via `call_from_thread` |
| Slash commands handled | `/help`, `/model <name>`, `/url <base_url>`, `/key <api_key>`, `/system <prompt>`, `/config`, `/clear`, `/quit` |
| Known quirk | `/help` also lists `/save`, but `_command` has no `save` branch, so it reports an unknown command (settings are already saved on each change). The README lists only the handled commands and may note the quirk in one sentence. |
| History | in-memory list; lost on exit |
| Limits to mention | no path restriction on file tools; `run_shell` runs as the user |

**Screenshot (`old_version/mini_harness_screenshot.svg`)**

A Rich/Textual terminal capture of the Python prototype with title `Mini Harness — mock-small @ http://127.0.0.1:...`. It shows a chat turn, a `read_file` tool call and its result, a `run_shell` tool call and its result, the input box with the `/help` placeholder, and the `^q Quit` footer. The README describes this in prose without quoting the localhost port.

**Current harness (from `AGENTS.md`, `README.md`, `CHANGELOG.md`)**

| Fact | Value |
|---|---|
| Language and deps | pure bash with curl, jq, sqlite3; whiptail optional (`UI_MODE`) |
| State | SQLite is the transcript; the request is rebuilt from the DB each turn (locked decision 1) |
| Tool protocol | text protocol with fenced `tool` blocks, so history stays portable across providers (locked decision 2); native tool calling is a flagged extra, not the default |
| Providers | named profiles in `.env` (`BASE_URL_<P>`, `API_KEY_<P>`, `MODEL_<P>`), mid-session `/profile` switching |
| Tools | `bash_exec`, `read_file`, `write_file`, `edit_file`, `use_skill`, with a workspace path jail, command denylist, and approval gate |
| Layout | `mini-harness` entry point plus `lib/*.sh` modules, `schema.sql`, `scripts/` tests, `skills/` |

### Comparison table (section 5)

Rows: Language, UI, History storage, Tool support, Provider configuration, File layout. Columns: Bash prototype, Python prototype, Current harness. Cell values come from the tables above.

### Evolution narrative (section 5)

Short paragraphs or bullets covering, in this order:

1. Kept from the bash prototype: stateless API plus resend-the-history loop, `jq`-built payloads, curl transport, whiptail dialogs with the fd swap, `/v1/models` model picking.
2. Kept from the Python prototype: tool use, the y/a/n-style approval gate (now with `--yolo` and denial logging), the four-tool set (shell, read, write, edit), edit requires a unique match, loop cap (12 rounds), output truncation.
3. Changed: back to pure bash; native `tools` schema replaced by the text tool protocol (reason from `AGENTS.md`: portability across providers and models without native tool support); history moved into SQLite for resume, replay, trimming, and provider switching; one saved config replaced by `.env` profiles.
4. Pointers to the root `README.md`, `AGENTS.md`, and `CHANGELOG.md`.

## Data Models

None. The deliverable is a static Markdown file. The "Source facts" tables above are the only structured data, and they live in this design document, not in the repository code.

## Error Handling

The risks are inaccurate or stale statements, not runtime errors.

- **Unverifiable claim.** IF a statement cannot be traced to a source line, THEN the author removes it or rewords it to what the source shows (Requirement 6.1, 6.2).
- **Spelling drift.** Config paths, env var names, command names, and tool names are copied verbatim from the sources (6.3). The check script below greps for each one.
- **Known quirk.** The `/save` mismatch is described accurately, not hidden and not "fixed" (Requirement 7 forbids touching the scripts).
- **Length overrun.** If the draft exceeds 200 lines, the author trims prose and keeps the tables (8.2).
- **Accidental edits.** `git status` must show only `old_version/README.md` as new, and the three existing files unchanged (7.1 to 7.3).

## Testing Strategy

Property-based testing is not used: the artifact is a single static document with no input domain to generate. Verification is a set of example and smoke checks that the implementation task runs once with shell commands.

| Check | Command or method | Requirements |
|---|---|---|
| File exists, is Markdown, starts with a title | `test -f old_version/README.md`; `head -1` starts with `# ` | 1.1, 1.2, 1.3 |
| Intro states historical status and points to the current harness | read the first paragraph | 1.4 |
| Every file listed | `for f in mini-harness.sh mini_harness.py mini_harness_screenshot.svg; do grep -q "$f" old_version/README.md; done` | 1.5 |
| Bash facts present | grep for `whiptail`, `curl`, `jq`, `~/.mini_harness.conf`, `3>&1 1>&2 2>&3`, `/v1/models`, `stream` rationale, "no tool" statement | 2.1 to 2.8 |
| Python facts present | grep for `Textual`, `urllib`, `read_file`, `write_file`, `edit_file`, `run_shell`, `role":"tool"` (or equivalent wording), `~/.mini_harness_py.json`, `/help`, `/model`, `/url`, `/key`, `/system`, `/config`, `/clear`, `/quit`, `pip install textual`, `tools` API | 3.1 to 3.9 |
| Screenshot link resolves | extract the `mini_harness_screenshot.svg` link target and `test -f` it relative to `old_version/` | 4.1 to 4.3 |
| Evolution section and table | grep for the `## How they grew` heading; confirm table rows for the six dimensions; grep for `SQLite`, `.env`, `text tool protocol`, `README.md`, `AGENTS.md`, `CHANGELOG.md` | 5.1 to 5.8 |
| Spelling accuracy | for each config path, command, and tool name in the README, `grep -F` it in the source file | 6.1 to 6.3 |
| No absolute paths or secrets | `grep -nE '/home/|sk-|vrck_|127\.0\.0\.1:[0-9]{5}'` returns nothing | 6.4, 6.5 |
| Link targets exist | every relative link in the README points to an existing file | 6.4 |
| Scope | `git status --porcelain` lists only `?? old_version/README.md`; `git diff --stat` shows no change to existing files | 7.1 to 7.3 |
| Readability | `wc -l` is 200 or less; section headings match the table in Components; a human skim for plain wording | 8.1 to 8.3 |

Ground rule 13 in `AGENTS.md` asks for a `VERSION` bump and a `CHANGELOG.md` entry on code updates. This change touches no code, so no version bump or changelog entry is planned.
