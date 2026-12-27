<!-- name: debug
     trigger: diagnose an error, investigate a failure, something does not work
-->
## Debug protocol

Goal: find the smallest possible input that reproduces the failure, then
fix the cause — not the symptom.

1. Reproduce first. If you cannot reproduce it, you cannot fix it. Write
   the exact command and its full output down before changing anything.
2. Shrink the input. Strip everything that is not needed to trigger the
   bug: one file, one call, one turn. Binary-search the trigger by
   deleting halves.
3. Read the error message completely. Bash and jq error text names the
   file, line, and often the exact token. Do not guess past it.
4. State one hypothesis before testing it. "X is empty at line N" is a
   hypothesis; "something is wrong" is not.
5. Test with a probe, not a rewrite:
   - `printf '%s\n' "$var" | jq .` to see the real bytes
   - `set -x` on a narrow function to watch execution
   - `sqlite3 db .schema` before blaming a query
6. One change at a time. If a fix needs two edits, verify each lands
   separately — half-applied edits are how syntax errors ship.
7. After the fix: re-run the failing case AND the existing suite. A fix
   that breaks a passing test is a regression, not a fix.
8. Write the pitfall down. If it cost you time, the next agent (or you,
   next week) deserves a one-line entry in bash-pitfalls.md.
