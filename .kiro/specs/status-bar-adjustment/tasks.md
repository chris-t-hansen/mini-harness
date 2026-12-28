# Implementation Plan

## Overview

Fix `ui_prompt_status` in `lib/ui.sh` so the per-prompt status line is framed by a hyphen rule above and below. Tasks run in order. First an exploration test that fails on the unfixed code shows the defect. Then preservation tests that pass on the unfixed code pin the behavior that must not change. Then the fix, the docs, and a full regression run. All tests are added to `scripts/unit_tests.sh` in the existing `ok`/`contains` style, with randomized loops of at least 100 iterations and a printed seed (`UT_SEED` overrides it).

## Tasks

- [x] 1. Write the bug condition exploration test
  - **Property 1: Bug Condition** - the status block has rule, status, rule
  - **CRITICAL**: This test MUST FAIL on the unfixed code. A failure confirms the bug exists. Do NOT fix the code or the test when it fails
  - Add one function to `scripts/unit_tests.sh` with the comment `# Feature: status-bar-adjustment, Property 1: Bug Condition`
  - Loop at least 100 iterations with a printed seed. Each iteration picks random session id, profile, model, optional thinking level, workspace, and a width W from 1 to 400, sets `PROMPT_STATUS=1` and `COLUMNS=$W`, and runs `ui_prompt_status` with stderr captured
  - Assert the output is exactly three lines, the first and third being W `-` characters and the second equal to `ui_status_line` for the same inputs. Build the expected rule with `printf '%*s' "$W" '' | tr ' ' '-'`
  - Run on the unfixed code and record the counterexample (one line of output, no rules)
  - **EXPECTED OUTCOME**: Test FAILS (this proves the bug exists)
  - _Requirements: 1.1, 1.2, 2.1, 2.2, 2.3, 3.4_

- [x] 2. Write the preservation tests (BEFORE implementing the fix)
  - **Property 2: Preservation** - nothing is printed when the gate fails
  - **IMPORTANT**: Follow the observation-first approach. Run the unfixed code and record what it does, then write tests that assert it
  - [x] 2.1 Write the property test for the failing gate
    - Add one function with the comment `# Feature: status-bar-adjustment, Property 2: Preservation`
    - Loop at least 100 iterations with random inputs. For each, assert `ui_prompt_status` prints nothing to stdout and stderr when `PROMPT_STATUS=0`, and when `PROMPT_STATUS=auto` with stdin and stderr not terminals
    - Run on the unfixed code. **EXPECTED OUTCOME**: Tests PASS (this confirms the baseline)
    - _Requirements: 3.1, 3.2, 3.5_
  - [x] 2.2 Write example tests for the unchanged surrounding behavior
    - Banner: `ui_banner` output for `BANNER=0`, non-tty `auto`, `BANNER=1 COLUMNS=80`, and `COLUMNS=50` stays identical, and it prints no rule lines (the existing banner checks already cover most of this; add one assertion that no output line consists only of hyphens)
    - `PROMPT_STATUS=1` writes nothing to stdout
    - Run on the unfixed code. **EXPECTED OUTCOME**: Tests PASS
    - _Requirements: 3.3, 3.5, 3.6_

- [x] 3. Fix the status bar rules

  - [x] 3.1 Implement the fix in `lib/ui.sh`
    - Add `ui_term_cols`: try `stty size < /dev/tty` when stderr is a terminal, then a numeric `$COLUMNS`, then 80; values below 1 become 80; no upper clamp. Do not reuse `ui_geom`, which clamps to 40-100
    - Add `ui_rule`: print `-` characters of that width using `printf -v` and `${s// /-}`, no loop
    - In `ui_prompt_status`, build the rule once and print rule, status line, rule to stderr, each wrapped in `c_dim`/`c_reset`; leave the gate and the color logic as they are
    - Keep `lib/ui.sh` near the ~200-line guideline
    - _Bug_Condition: isBugCondition(X) where gatePasses(X), PROMPT_STATUS=1 or auto with tty stdin/stderr and TERM not dumb_
    - _Expected_Behavior: three stderr lines, rule of terminal width (80 fallback), status line from `ui_status_line`, same rule; dim unless `NO_COLOR`_
    - _Preservation: no output when the gate fails; stderr only; banner and one-shot output unchanged_
    - _Requirements: 2.1, 2.2, 2.3, 2.4, 3.1, 3.2, 3.3, 3.4, 3.5, 3.6, 3.7_

  - [x] 3.2 Verify the exploration test now passes
    - **Property 1: Expected Behavior** - the status block has rule, status, rule
    - **IMPORTANT**: Re-run the SAME test from task 1. Do not write a new test
    - **EXPECTED OUTCOME**: Test PASSES (this confirms the bug is fixed)
    - _Requirements: 2.1, 2.2, 2.3, 3.4_

  - [x] 3.3 Verify the preservation tests still pass
    - **Property 2: Preservation** - nothing is printed when the gate fails
    - **IMPORTANT**: Re-run the SAME tests from task 2. Do not write new tests
    - **EXPECTED OUTCOME**: Tests PASS (this confirms there are no regressions)
    - _Requirements: 3.1, 3.2, 3.3, 3.5, 3.6_

- [x] 4. Update the affected tests, add the remaining examples, and update docs
  - [x] 4.1 Update the existing exact-match status-line test
    - Change `prompt-status: renders current profile/model/thinking when enabled` in `scripts/unit_tests.sh` to expect the three-line block, using `COLUMNS` to fix the width
    - _Requirements: 2.1, 2.2, 3.4_
  - [x] 4.2 Add example tests for fallback, color, and the request example
    - The 80-column fallback when `COLUMNS` is unset or non-numeric; `NO_COLOR` set gives no escape sequences; a 56-column run reproduces the layout from the request
    - A pty test with `script -qec` (as the existing tty tests do) that checks color on gives `\033[2m` ... `\033[0m` around each of the three lines
    - One pty REPL test against `scripts/mock_llm.py` that sends one prompt and checks the captured output contains rule, status line, rule, then `> `
    - _Requirements: 2.3, 2.4, 3.7_
  - [x] 4.3 Update the documentation
    - `README.md` and the `PROMPT_STATUS` line in the `mini-harness` help text mention the rule lines; update section 18c of `AGENTS.md` (including its DoD)
    - _Requirements: 2.1, 2.2_

- [x] 5. Checkpoint: full regression
  - Run `bash scripts/unit_tests.sh`, `bash scripts/e2e_tests.sh`, and `bash -n lib/ui.sh`. Run the randomized tests with two different seeds. Confirm `lib/ui.sh` is still near 200 lines and that `git status` shows only the intended files. Ensure all tests pass, ask the user if questions arise

## Notes

- Tasks 1 and 2 must run before task 3.1. Task 1 is expected to fail and task 2 is expected to pass on the unfixed code.
- The rule width follows the terminal, not the 56 characters shown in the request. If you prefer a fixed width, change `ui_term_cols` and the width assertions in the tests.
- The fix and tests are in `lib/ui.sh` and `scripts/unit_tests.sh`. No other library file changes.
