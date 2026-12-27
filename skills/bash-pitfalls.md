<!-- name: bash-pitfalls
     trigger: before writing bash, before debugging a shell surprise, always
-->
The harness's own scars, in the order we earned them. Each was found by
a failing test, not by review. Read before contributing.

1. `cond && cmd` as the LAST command of a function/group returns the
   condition's status: a false condition yields 1, `set -e` (or a
   trailing `|| fallback`) fires. Use `if cond; then cmd; fi`.
2. `set -euo pipefail` at the top of EVERY script — without it,
   failures are silent and downstream logic runs on garbage.
3. `IFS=$'\n\t'` globally, and quote every expansion: unquoted `$var`
   then joins instead of splitting — fine for argv, fatal for strings.
4. `printf` over `echo`: `echo` mangles leading dashes and backslashes.
5. Argument lists are arrays, never space-joined strings — a filename
   with a space becomes two arguments and no error.
6. Quote BOTH parts of `${var//"$find"/"$replace"}`: unquoted, glob
   characters in the pattern (or replacement) expand mid-substitution.
7. Build JSON with `jq -n --arg/--argjson`; string concatenation breaks
   on the first quote in user content.
8. Pipelines and `$(...)` run in subshells: variables set inside them
   vanish. Write results to a file, or restructure.
9. `local x=$(cmd)` returns local's exit code (0), not cmd's. Split it:
   `local x; x=$(cmd)`.
10. `mktemp` + `trap 'rm -f "$tmp"' EXIT` for every temp file — named
    temp files collide between tests and leak on failure.
11. `jq --rawfile` embeds a file's bytes in JSON without hand-escaping;
    `--arg` alone does not survive newlines in content.
12. Never `eval` model output. Ever. It is the one unrecoverable bug
    class in an agent harness.
13. Model output is hostile input: validate tool names, paths, and IDs
    against the whitelist/jail before use. Read the DB with
    `sqlite3 -json` + jq — box format is for humans.
14. `$(<file; cmd)` does NOT feed file to cmd — bash eats the redirect
    as the `$(<file)` cat-elimination special case. Use `cmd < file`.
15. `$(...)` strips ALL trailing newlines, so "file ends with newline"
    is untestable that way. Assert with the `printf x` sentinel:
    `ok "$(cat f; printf x)" 'want x'`. For jq use `-j` (raw, no
    newline) plus the same sentinel.
16. `grep -q` exits at first match and SIGPIPEs the producer under
    pipefail. Feed it a file or redirect, not a live pipe.
17. Here-strings (`<<<`) always append a trailing newline: awk `NR`,
    byte counts, and round-trips differ from the original data. Compare
    byte-exact against files, not here-strings.
18. `kill -0 $pid` keeps succeeding after the child exits (it only
    fails for unknown pids) — a poll loop on it never ends. Check the
    child's completion via an rc-file it writes before exiting.
19. curl's `-w` trailer has no trailing newline: the final `read`
    returns 1 with a partial line. Use `read ... || [[ -n $line ]]`.
20. `$?` is clobbered by ANY later command. Persist it immediately
    (`printf '%s' "$?" > "$rcfile"`) — or lose it to the next `date`.
21. whiptail's fd contract: box on stdout, answer on stderr — capture
    with `3>&1 1>&2 2>&3`. Cancel is rc 1, ESC rc 255: both kill
    `set -e` unless wrapped in `if ui_confirm; then ...; fi`.
22. `read -r a b` does not split on spaces when `IFS=$'\n\t'`. Use a
    one-shot prefix: `IFS=' ' read -r a b <<< "$line"`.
