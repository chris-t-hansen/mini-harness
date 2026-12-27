<!-- name: test-first
     trigger: write tests for a new feature, before or alongside the code
-->
## Test-first protocol

The suite is `scripts/unit_tests.sh` (fast, no network) and
`scripts/e2e_tests.sh` (spins up `scripts/mock_llm.py`, no paid tokens).
`UI_MODE=plain` is the reference path — everything must pass piped.

1. Write the failing test first. Name it after the behavior:
   `ok "$(fn input)" "want" 'fn: describes the behavior'`.
2. Choose the level:
   - pure function -> unit test, source the lib file
   - tool dispatch -> unit test with a call JSON
   - network path -> e2e with mock magic words (`TOOL:`, `FAIL:`)
   - tty-only path -> `script -qec` pty harness or a contract double
3. Assert exact values, not "non-empty". `ok "$(cat f; printf x)" \
   'wantx'` keeps trailing-newline bugs visible.
4. Every test cleans up after itself: its own DB, its own WORKSPACE,
   `mktemp` paths under trap. Two suites must be runnable twice in a
   row with the same result.
5. Never let a test depend on wall-clock timing or network state.
   Poll with a bounded loop instead.
6. Run the whole suite, not just your file: sourcing order and shared
   temp dirs are where cross-test bugs live.
7. If a test flakes once, treat it as a real bug: isolate it before
   adding sleeps.
