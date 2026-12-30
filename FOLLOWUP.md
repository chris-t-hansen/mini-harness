# FOLLOWUP.md — Next Improvements for `mini-harness`

> **Note:** This file tracks candidate ideas for **new feature consideration**.
> Items here are proposals to evaluate and prioritize in future sessions, not
> committed roadmap requirements.

High-ROI follow-up ideas focused on the project's two core goals:
1. **Educational clarity** — making how harnesses, prompts, and context windows work visible and hands-on.
2. **Small-model usability** — helping 2B–4B local models (e.g., `qwen3.5:2b` on modest hardware) succeed reliably without paid subscriptions.

---

## 1. Context-aware tool output caps + line-range `read_file`

**Why:** `@file` tagging (`lib/tags.sh`) already caps attachments to `min(MAX_BYTES, CONTEXT_LIMIT * 3 / 2)`, but `read_file` and `bash_exec` still use the flat `MAX_BYTES=48000` (~12k tokens). On a 4k–8k context 2B model, a single large `read_file` or `git diff` overflows the window and forces the trimmer to drop earlier turns. In addition, humans can slice with `@file:1-40`, but the model itself cannot request a line range from `read_file`.

**Proposed design:**
- Add optional `start_line` and `end_line` integer arguments to `read_file`:
  `{"name":"read_file","args":{"path":"lib/db.sh","start_line":80,"end_line":130}}`
- Cap combined `read_file` and `bash_exec` output to `min(MAX_BYTES, CONTEXT_LIMIT * 3 / 2)` (same formula as `TAG_MAX_BYTES`).
- When `read_file` truncates, include total line count and a hint showing how to read the next slice with `start_line`/`end_line`.
- Document the optional args concisely in `lib/prompt.sh`.

**Files:** `lib/files.sh`, `lib/tools.sh`, `lib/prompt.sh`, `scripts/unit_tests.sh`.

**DoD:**
- `read_file` with `start_line`/`end_line` returns only those numbered lines and validates bounds cleanly.
- `read_file` and `bash_exec` respect small `CONTEXT_LIMIT` values and include a slicing hint on truncation.

---

## 2. Live `/context` (prompt & token-budget inspector) in the REPL

**Why:** Teaching how prompts and context windows behave is much easier when learners can inspect the live payload right inside the REPL instead of running `sqlite3` queries.

**Proposed design:**
- `/context` prints a compact summary of the current session's next outbound request:
  - Active profile, model, `CONTEXT_LIMIT`, and thinking level
  - System prompt size (~bytes / ~tokens)
  - Total DB messages vs. messages kept after trimming (and omitted count, if any)
  - Estimated total prompt tokens vs. `CONTEXT_LIMIT` (with percentage bar or ratio)
- `/context prompt` prints the fully assembled `system_prompt()` (persona + skills index + tool protocol) so learners can see exactly what the model sees.

**Files:** `lib/repl_cmds.sh`, `mini-harness`, `scripts/unit_tests.sh`.

**DoD:**
- `/context` works in both plain and interactive modes with no network calls.
- `/context prompt` outputs the live system prompt reflecting any `/prompt` edits or `/profile` switches.

---

## 3. ~~Clearer JSON error feedback for malformed ```` ```tool ```` blocks~~ *(Done in v0.1.0)*

**Status:** Implemented in `lib/tools.sh` (`dispatch_tool`) with unit tests in `scripts/unit_tests.sh`. Invalid JSON inside a ```` ```tool ```` block now returns the 1-line `jq` parse error + a 30-char tail snippet and is audited in `tool_calls`.

---

## 4. Small-model (2B) preset & tips in `.env.example` and `README.md`

**Why:** New users trying `mini-harness` on low-powered hardware (e.g., Ollama + `qwen3.5:2b` or llama.cpp) benefit from a copy-paste profile tuned for small context windows and fast iteration.

**Proposed design:**
- Add a commented `OLLAMA_2B` (or `LOCAL_SMALL`) example profile in `.env.example` with sensible defaults:
  - `CONTEXT_LIMIT=4096` (or `8192`)
  - `THINKING=off` (or `low`) to avoid long reasoning loops
  - `MAX_TOKENS=1024`
  - `STREAM=1`
- Add a short **"Tips for 2B–4B local models"** subsection in `README.md` highlighting `@file:start-end` slicing, `/thinking off|low`, `CONTEXT_LIMIT`, and `/profile` escalation when a task needs a larger model.

**Files:** `.env.example`, `README.md`.

**DoD:**
- `.env.example` includes the small-model profile block with clear comments.
- `README.md` includes a concise, practical guide for running smoothly on 2B–4B hardware.

---

## 5. Revisit `rotator` appending `continue` on quota rotation (consecutive `user` messages)

**Why:** On a non-streaming 4xx quota error, the exhausted model produced zero tokens, so the outbound `messages` array already ends with a `role:"user"` turn. When `rot_rewrite` in `rotator/lib/rotator.sh` appends `{"role":"user","content":"continue"}` (`cont=1`), the next model receives two consecutive `user` messages (`[..., user, user]`). Some strict OpenAI-compatible / Qwen chat templates reject consecutive `user` roles with HTTP 400, and `"continue"` is unnecessary when no partial reply was generated.

**Proposed design:**
- Test real Qwen Cloud free-tier rotation behavior to see whether Qwen accepts consecutive `user` messages or rejects them with 400.
- If problematic or unnecessary, either skip appending `ROTATOR_CONTINUE` when `messages[-1].role == "user"`, or default `ROTATOR_CONTINUE` to empty (`""`, opt-in) and only append when non-empty.

**Files:** `rotator/lib/rotator.sh`, `rotator/README.md`, `rotator/tests/rotator_tests.sh`.

**DoD:**
- Quota rotation succeeds against real Qwen endpoints without triggering consecutive-role 400 errors.
- `rotator/tests/rotator_tests.sh` updated to cover the chosen behavior.

---

## 6. Resolve symlinks for `ROOT` (`realpath`) so `mini-harness` can be symlinked into `PATH`

**Why:** `mini-harness` currently computes `ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)`, which does not follow symlinks. Creating a symlink such as `~/.local/bin/mini-harness -> /path/to/mini-harness/mini-harness` sets `ROOT` to `~/.local/bin`, breaking `source "$ROOT/lib/..."`, `DB`, `TRANSCRIPT_DIR`, and `.env` resolution.

**Proposed design:**
- Resolve `${BASH_SOURCE[0]}` through symlinks before taking its directory, e.g.:
  `ROOT=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")` (or `readlink -f`, which is already relied on alongside `realpath` in `mini-harness` / `lib/tools.sh`).
- Document symlinking into `~/.local/bin` as a supported install option in `README.md` (preserving the repo's `mini-harness.db`, `sessions/`, and `.env` while keeping `WORKSPACE=.` relative to `$PWD`).

**Files:** `mini-harness`, `README.md`, `scripts/e2e_tests.sh`.

**DoD:**
- Invoking `mini-harness` via a symlink from another directory loads `lib/*.sh`, `.env`, `mini-harness.db`, and `sessions/` from the real repo directory while resolving `WORKSPACE=.` to the caller's `$PWD`.
- Covered by an offline test in `scripts/e2e_tests.sh`.

---

## 7. Medium permission mode: auto-approve workspace file writes/edits, keep `bash_exec` gated

**Why:** The approval gate today is all-or-nothing: `--yolo`/`YOLO=1` skips it for every mutating tool (`bash_exec`, `write_file`, `edit_file`), and non-interactive runs without it deny all of them. There is no middle setting for the common case "let the model create/edit files inside the workspace freely, but still ask before running shell commands". Forcing `--yolo` to get unattended file edits also switches off the approval gate for `bash_exec`, which most users would not want.

**Proposed design:**
- Add a medium permission level (name TBD, e.g. `APPROVE_FILES=1` env var or `--approve-files` flag) that auto-approves `write_file` and `edit_file` **only after `jail()` passes** (resolved path inside `$WORKSPACE`).
- `bash_exec` keeps requiring approval exactly as today (interactive prompt / whiptail dialog, denied when non-interactive without `--yolo`).
- The path jail, denylist, overwrite guard, and `tool_calls` audit logging stay unchanged — auto-approval happens inside `approve()` or at the `write_file`/`edit_file` call sites, never by skipping the hard refusal layers.
- `--yolo` remains the highest level and still bypasses everything except the jail/denylist.

**Files:** `lib/tools.sh` (`approve()`), `lib/files.sh`, `lib/edit.sh`, `mini-harness` (flag parsing + usage), `.env.example`, `README.md`, `scripts/unit_tests.sh`.

**DoD:**
- With the medium mode on, `write_file`/`edit_file` inside the workspace execute without prompting (approved=1 audited); `bash_exec` still prompts interactively and is denied non-interactively.
- A jail violation (`../../etc/passwd`) is still refused even in medium mode.
- `--yolo` behavior is unchanged; unit tests cover all three permission levels.

---

## 8. Require an explicit `-o`/`--oneshot` flag for one-shot prompts

**Why:** Today any positional argument triggers a full one-shot turn (`./mini-harness "write a file that says hello"`), complete with the tool loop (`bash_exec`, `write_file`, `edit_file`). A one-shot invocation is easy to trigger accidentally — from a shell script, an alias, an IDE keybinding, or a pasted command — and once running it can spend API tokens and execute tool calls (with `--yolo`, without any prompt at all). An explicit opt-in flag makes the potentially destructive action deliberate and visible in the command line, the same way other tools require explicit flags for one-shot/print modes.

**Proposed design:**
- Require `-o <prompt>` / `--oneshot <prompt>` to run a one-shot turn; positional arguments no longer implicitly start one.
- With no prompt flag, the REPL starts as today (or prints usage if stdin is non-interactive and no action flag is given).
- Positional-args compatibility option to decide during implementation: either a hard error with a usage hint (`unknown one-shot invocation; did you mean -o "..."?`) or a deprecated warning that still runs. Lean toward the hard error for safety.
- Update the usage text, README examples, and all existing one-shot invocations in the test suites to use `-o`.

**Files:** `mini-harness` (arg parsing + usage), `README.md`, `scripts/e2e_tests.sh`, `scripts/unit_tests.sh`.

**DoD:**
- `./mini-harness "do something"` (positional only) does not execute a turn; it fails with a clear hint pointing to `-o`.
- `./mini-harness -o "do something"` runs the one-shot turn exactly as today's positional form does.
- REPL startup with no arguments is unchanged; all other flags (`--resume`, `--profile`, `--yolo`, etc.) behave as before.
- `scripts/e2e_tests.sh` one-shot scenarios updated to the `-o` form and passing.

---

## 9. Up/down arrow command history in the REPL, recalled from SQLite session logs

**Why:** The REPL reads input with `IFS= read -r -e -p '> '` (`mini-harness:211`), which enables readline line editing — but nothing ever populates the readline history list (no `history -s`, no HISTFILE handling anywhere in the code; AGENTS.md step 10 mentions `history -s`, but it is not present). As a result, ↑/↓ have no entries to cycle through, and users must retype repeated prompts or REPL commands (`/profile`, `/thinking`, `/sampling`, …) by hand. Since SQLite already preserves every session's messages (locked decision 1: SQLite is the transcript), the session logs are a natural recall source — no separate history file needed.

**Proposed design:**
- At REPL startup (and on `/resume` / `/new`), seed readline's history list from SQLite — `SELECT content FROM messages WHERE session_id=$SID AND role='user' ORDER BY id` (current session; optionally all sessions) — feeding entries via `history -s`. ↑/↓ then use readline's native cycling and editing.
- Also `history -s` each line as typed, so the current session's exact raw input is always recallable.
- Caveats to handle during implementation:
  - Tool results and skill injections are stored as **user-role rows** too (`[tool ...]`, `[skill: ...]` prefixes) — they must be filtered out, or recall will cycle through tool-output blobs.
  - `run_turn` expands `@file` tags **before** `msg_add` (`mini-harness:116-117`), so the stored user row holds the expanded `[attached file: ...]` dump, not the raw `@file` prompt. Raw-prompt fidelity for older entries would need either filtering those rows or storing the raw prompt alongside (small schema addition).
- The non-tty path (`read -r` without `-e`) stays unchanged — history applies to interactive reads only.

**Files:** `mini-harness` (REPL loop), `lib/db.sh` (recall query), possibly `schema.sql` (raw-prompt column), `README.md`, `scripts/e2e_tests.sh` (pty test via `script -qec` sending arrow keys).

**DoD:**
- In a pty, ↑ recalls earlier user prompts from the current session's SQLite log and ↓ moves forward; entries typed this session are exact.
- Tool-result and `[attached file: ...]` rows do not pollute the recall list.
- Piped/non-interactive input behavior is unchanged.

---

## 10. Tab completion for `/` commands in the REPL

**Why:** The REPL has a growing set of slash commands (`/profile`, `/models`, `/sampling`, `/thinking`, `/use`, `/skills`, `/usage`, `/prompt`, `/key`, `/transcript`, `/resume`, …), but each must be typed in full — easy to fumble, and undiscoverable for new users. Completion turns the REPL's own command list into discoverable documentation: type `/us` + Tab and the line becomes `/usage`.

**Proposed design:**
- Complete against the REPL's command table in `mini-harness` / `lib/repl_cmds.sh` — make that table the single source of truth (e.g. a `REPL_COMMANDS` array) so usage text, dispatch, and completion cannot drift apart.
- Implementation note: `read -r -e` does **not** directly support bash programmable completion (`complete -F` only works in the interactive shell loop). Options to evaluate:
  1. Manual TAB handling — read keystrokes when the line starts with `/` and complete against the command list (most control, most code);
  2. A small shared interactive-input helper that both this item and item 9 (history recall) can build on.
- Unique prefix completes inline; ambiguous prefix lists the matches (or beeps, readline-style); non-`/` input and the non-tty path are untouched.
- Optionally extend later to argument completion (profile names for `/profile`, skill names for `/use`) — out of scope for the initial item.

**Files:** `mini-harness` (REPL loop + command table), `lib/repl_cmds.sh`, `README.md`, `scripts/e2e_tests.sh` (pty test via `script -qec` sending `/us\t`).

**DoD:**
- In a pty, `/us` + Tab completes to `/usage`; an ambiguous prefix (e.g. `/s`) lists or cycles the matching commands.
- The completion candidates always match the commands the REPL actually dispatches (single command table).
- Piped/non-interactive input behavior is unchanged.

---

## 11. Name sessions: `/name` REPL command and `--title` flag

**Why:** Sessions have a `title` column that shows up in the `/resume` picker and `sessions_list`, but there is no way to set or change it. One-shot mode auto-titles from the first word of the prompt (`session_new "$first"`, `mini-harness:390` — `./mini-harness "say pong"` titles the session `say`), and REPL `/new` always creates `untitled` sessions (`mini-harness:219`). After a few sessions everything is called `untitled` or some arbitrary first word, making the resume picker useless for finding a session by topic. Naming is a small, purely local feature (SQLite is the source of truth) with no provider interaction.

**Proposed design:**
- `session_rename()` helper in `lib/db.sh`: `UPDATE sessions SET title=... WHERE id=$SID`, reusing the existing `sql_str()` escaping and the same 44-char truncation as `session_new`.
- REPL `/name <title>` sets the current session's title; `/name` with no argument prints the current title. Thin wrapper in `lib/repl_cmds.sh`, same pattern as `/prompt`.
- One-shot flag `--title <title>` for explicitly naming a new session (overrides the automatic first-word default). Existing auto-title behavior stays as the fallback when no flag is given.
- Optionally, let the agent name the session itself if the user prefers: a `name_session` tool (validated like other tools, audited in `tool_calls`) or an automatic title suggestion after the first turn, so the model can title the session from the conversation instead of the human typing `/name`.
- Optionally log a `session_rename` row in `session_events` (replay-only metadata, same pattern as `profile_switch`) so renames are auditable.

**Files:** `lib/db.sh` (`session_rename`), `lib/repl_cmds.sh` (`/name`), `mini-harness` (flag parsing + usage), `README.md`, `scripts/unit_tests.sh`.

**DoD:**
- `/name fix login redirect` sets the title; it appears in the `/resume` picker and `sessions_list` output.
- `/name` with no argument prints the current title; `/name` after `/new` shows `untitled` until set.
- Titles are escaped and truncated exactly like `session_new` (44 chars, `sql_str()` quoting) — a title containing `'`, `"`, or SQL metacharacters cannot break the query.
- `--title "my session"` on a one-shot invocation names the new session explicitly, overriding the first-word default.
