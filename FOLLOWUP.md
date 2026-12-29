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
