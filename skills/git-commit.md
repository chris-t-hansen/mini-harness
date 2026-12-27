<!-- name: git-commit
     trigger: commit the work, write a commit message, split changes
-->
## Git-commit protocol

1. One commit = one purpose. If the diff mixes a feature, a refactor,
   and a doc fix, split it: `git add -p` is the honest tool.
2. Before staging, review the actual diff — not what you remember
   writing:
   - `git status --short` for strays (temp files, .db, tool output)
   - `git diff` for accidental whitespace/mode churn
3. .env, mini-harness.db, favorites.txt, system_prompt.txt, sessions/ are
   never committed. If they appear in `git status`, the ignore rules
   broke — fix that first.
4. Message format: one-line summary in the imperative mood, blank line,
   then the *why* — the reasoning a future reader cannot reconstruct
   from the code. Mention the DoD item or test name that verifies it.
5. Never commit secrets: grep the staged diff for `sk-`, tokens, keys.
   If a key leaked into a file, rotate it — history is forever.
6. Run both suites immediately before committing; a red suite is not
   committable, it is a to-do.
7. If the commit completes a build step, update the AGENTS.md status
   line in the same commit.
