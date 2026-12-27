<!-- name: code-review
     trigger: review the diff, audit code quality, check a change before commit
-->
## Code-review protocol

Review in this order — cheap and fatal checks first.

1. Correctness under `set -euo pipefail`:
   - every command whose failure matters is checked or guarded
   - no `local x=$(cmd)` where the exit code matters
   - pipes that can SIGPIPE a producer are pipefail-safe
2. Quoting and splitting:
   - all expansions in double quotes; arrays for argument lists
   - no string that will be word-split into argv
3. JSON discipline: built with `jq -n --arg/--argjson/--rawfile`, never
   concatenated; every model-supplied value validated before use.
4. Temp files: `mktemp` + `trap 'rm -f "$tmp"' EXIT` around them.
5. Resource hygiene: background PIDs waited or killed; no orphan curls.
6. Readability: `printf` over `echo`; named traps over magic numbers;
   functions under ~40 lines doing one thing.
7. Tests: the change has a test that fails without it. If not, write one
   first.
8. Run `bash -n` on every touched file before saying "done" — a
   half-applied edit parses fine to a human and not to bash.
