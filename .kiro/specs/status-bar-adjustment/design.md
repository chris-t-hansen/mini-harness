# Bugfix Design: Status Bar Rule Lines

## Overview

`ui_prompt_status` in `lib/ui.sh` prints the dimmed status line directly above each interactive `> ` prompt. Nothing separates it from the end of the model reply above or from the prompt below. The fix prints one hyphen rule above and one below the status line, so the reply, the status block, and the prompt are visually distinct. The change is confined to `lib/ui.sh` (one new helper, a few lines in `ui_prompt_status`) plus updated tests and a README mention. `ui_status_line`, the banner, the `PROMPT_STATUS` gating, and one-shot mode are untouched.

## Glossary

- **Status line**: The text from `ui_status_line`: `session <id> | profile <p> | model <m> [| thinking <t>] | workspace <ws>  (type /help)`.
- **Rule line**: A line made only of `-` characters, printed on stderr above or below the status line.
- **Status block**: The three lines rule, status line, rule printed before each interactive prompt.
- **Gate**: The existing condition in `ui_prompt_status` that decides whether anything is printed (`PROMPT_STATUS` plus tty and `TERM` checks).
- **Terminal width**: The column count of the controlling terminal, taken from `stty size < /dev/tty`, then `$COLUMNS`, then 80.

## Bug Details

### Bug Condition

The defect shows whenever the gate passes and the status line is printed. The status line is then printed with no rule above it and none below it.

```pascal
FUNCTION isBugCondition(X)
  INPUT: X = a call to ui_prompt_status
  OUTPUT: boolean

  RETURN gatePasses(X)      // PROMPT_STATUS=1, or auto with tty stdin/stderr and TERM != dumb
END FUNCTION
```

### Examples

- Interactive REPL, `PROMPT_STATUS` unset, after a reply: output is the reply, the status line, then `> `. Expected: reply, rule, status line, rule, `> `.
- `PROMPT_STATUS=1` piped through a test: output is one line (the status line). Expected: three lines.
- `PROMPT_STATUS=0`: output is nothing. This is not affected by the bug and must stay empty.

## Expected Behavior

For every input where the bug condition holds, `ui_prompt_status` writes exactly three lines to stderr, in order:

1. a rule line of `-` characters, as wide as the terminal (80 when the width is unknown);
2. the status line, exactly as `ui_status_line` returns it;
3. a rule line identical to the first.

All three lines are wrapped in the same dim escape sequence when color is enabled, and none are wrapped when `NO_COLOR` is set or the stream is not a terminal.

Where the bug condition does not hold, behavior is unchanged: nothing is printed.

**Validates: Requirements 2.1, 2.2, 2.3, 2.4**

## Hypothesized Root Cause

The status line was added as a single `printf` in `ui_prompt_status` (step 18c in `AGENTS.md`) with no thought for separators. There is no hidden logic error: the function never had code to print rules. The new helper and two extra `printf` calls complete the intended behavior.

One trap to avoid: the existing geometry helper `ui_geom` clamps columns to 40–100 for dialogs. Reusing it would stop the rule at 100 columns on wide terminals and widen it to 40 on narrow ones, so the new code reads the terminal width separately.

## Correctness Properties

### Property 1: Bug Condition — the status block has rule, status, rule

_For any_ status-line inputs (session id, profile, model, optional thinking level, workspace) and any terminal width W from 1 to 400, when the gate passes, the stderr output of `ui_prompt_status` is exactly three lines. The first and third lines consist of exactly W `-` characters. The second line equals the output of `ui_status_line` for the same inputs.

**Validates: Requirements 2.1, 2.2, 2.3, 3.4**

### Property 2: Preservation — nothing is printed when the gate fails

_For any_ status-line inputs, when `PROMPT_STATUS` is `0`, or `PROMPT_STATUS` is `auto` and stdin or stderr is not a terminal, `ui_prompt_status` prints nothing to stdout or stderr, as before the fix.

**Validates: Requirements 3.1, 3.2, 3.5**

## Fix Implementation

### Changes Required

**File**: `lib/ui.sh`

1. Add a small helper `ui_term_cols` that prints the terminal width: try `stty size < /dev/tty` (only when stderr is a terminal), then a numeric `$COLUMNS`, then `80`; values below 1 fall back to 80. It does not clamp the upper bound.
2. Add a helper `ui_rule` that prints a line of `-` characters of that width, built with `printf -v` and `${s// /-}` (no loop).
3. In `ui_prompt_status`, build `rule=$(ui_rule)` once and print `rule`, status line, `rule`, each wrapped in `c_dim`/`c_reset`, to stderr. The gate and color logic stay as they are.
4. Keep `lib/ui.sh` near the ~200-line guideline. It is currently 148 lines, so the addition (about 15 lines) fits.

**Docs and tests**

- `README.md` and the `PROMPT_STATUS` help text in `mini-harness`: change "dimmed status line above '> '" to mention the rule lines. Section 18c of `AGENTS.md` is updated to match.
- `scripts/unit_tests.sh`: the existing check `prompt-status: renders current profile/model/thinking when enabled` compares exact output, so it is updated to expect the three-line block. New checks cover the width property, the `NO_COLOR` case, and the stdout-empty case.

### Out of Scope

- The startup banner and its single-line status header.
- One-shot mode output.
- Rule characters other than `-`, configurable rule width, or rule color other than dim.

## Testing Strategy

### Fix Checking

Property 1 is checked with a randomized loop in `scripts/unit_tests.sh`, at least 100 iterations with a printed seed. Each iteration picks random inputs, sets `PROMPT_STATUS=1` and `COLUMNS` to a random width, runs `ui_prompt_status` with stderr captured, and compares the three lines to a reference built from `ui_status_line` and `printf '%*s'`. The test sets `COLUMNS` and runs without a terminal, so `stty` is skipped and the `$COLUMNS` path is exercised.

Example tests cover:
- the 80-column fallback when `COLUMNS` is unset or not a number;
- color on (the block is wrapped in `\033[2m ... \033[0m` per line) and `NO_COLOR` set (no escapes), run under a pty with `script -qec`, as the existing tty test does;
- the example from the request, with a 56-column terminal.

### Preservation Checking

Property 2 is checked with a loop over random inputs. Example tests keep the existing checks: silent without a tty under `auto`, silent with `PROMPT_STATUS=0`, stdout empty when the block is printed. The existing banner tests (`ui_banner` output, `BANNER=0`, `COLUMNS=50`) must pass unchanged, and `scripts/e2e_tests.sh` must pass with no edits, which shows one-shot mode output is unchanged.

### Integration

One pty test runs the REPL under `script -qec`, sends one prompt against the mock server, and checks that the captured terminal output contains rule, status line, rule, then the prompt.
