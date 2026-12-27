<!-- name: refactor
     trigger: restructure existing code without changing behavior
-->
## Refactor protocol

Rule zero: behavior is frozen. The suite is the contract.

1. Before touching anything: run both suites and note the green count.
   That number must be identical after the refactor.
2. Make the smallest moves with the biggest payoff first:
   - extract a repeated block into a named function
   - replace string-built argv with an array
   - replace hand-escaped JSON with `jq -n --arg`
   - hoist a copy-pasted constant into one variable
3. One commit-sized step at a time; after each step run `bash -n` on
   the touched files plus the unit suite. Stop at the first red.
4. Keep the file layout contract: `mini-harness` stays the thin entry point;
   logic moves to `lib/*.sh`; nothing grows past ~200 lines.
5. Do not "improve" output formats, prompts, or JSON keys while
   refactoring — string changes are behavior changes here.
6. If a move would break the locked decisions (AGENTS.md section 3),
   stop and reconsider: those exist so provider switching, skills, and
   replay stay cheap.
7. At the end: re-run both suites, then re-read the diff top to bottom
   as if someone else wrote it.
