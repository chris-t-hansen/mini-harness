# shellcheck shell=bash
# edit.sh — tool_edit_file: literal first-occurrence (or replace_all)
# substitution with a match count and a unified diff as the receipt
# (split from tools.sh at step 11 to honor the ~200-line DoD).
# Relies on jail()/approve()/tool_refused()/tool_call_start() from
# lib/tools.sh, so it must be sourced AFTER tools.sh.
tool_edit_file() { # $1 = call JSON, $2 = assistant message id. Literal
                 # first-occurrence replace (or all occurrences with
                 # replace_all). Returns the match count and a diff, so the
                 # model knows exactly what changed.
  local call=$1 mid=$2 path p out content find replace replace_all
  local count new diff tcid t0 ms replaced nlines result details approved
  path=$(jq -r '.args.path // empty' <<<"$call")
  if [[ -z $path ]]; then
    printf '[tool edit_file error] missing args.path: call it as {"name":"edit_file","args":{"path":"f.txt","find":"old","replace":"new"}}\n'
    return 0
  fi
  if ! jq -e '(.args.find    | type) == "string" and
              (.args.replace | type) == "string"' <<<"$call" >/dev/null 2>&1; then
    printf '[tool edit_file error] args.find and args.replace must both be literal JSON strings (not regex or null); example: {"name":"edit_file","args":{"path":"f.txt","find":"last line","replace":"last line\\nnew line"}}\n'
    return 0
  fi
  # jq -j + sentinel preserves trailing newlines in find/replace ($() strips them)
  find=$(jq -j '.args.find' <<<"$call"; printf x); find=${find%x}
  replace=$(jq -j '.args.replace' <<<"$call"; printf x); replace=${replace%x}
  replace_all=$(jq -r '.args.replace_all // false' <<<"$call")

  if [[ -z $find ]]; then
    # an empty find would match position 0 and corrupt the file
    printf '[tool edit_file error] empty find string: match a short unique snippet verbatim; to append, include the last few words in both find and replace, e.g. {"find":"last words.","replace":"last words.\\nnew text"}\n'
    return 0
  fi

  if ! out=$(jail "$path"); then
    tool_refused edit_file "$mid" "$call" "$out"
    return 0
  fi
  p=$out
  if [[ ! -f $p ]]; then
    printf '[tool edit_file error] no such file: %s (use read_file to check the path)\n' "$p"
    return 0
  fi

  # trap 1: $() strips ALL trailing newlines — the printf x sentinel
  # keeps that information so we can write the file back exactly.
  # NOTE: $(<file) reads the file ONLY when it stands entirely alone;
  # `$(<file; printf x)` is a bare redirection + a command and silently
  # produces just "x" — once anything follows, cat is mandatory.
  content=$(cat "$p"; printf x)
  content=${content%x}

  # literal occurrence count (works for both single-line and multi-line $find;
  # grep -oF treats each newline in $find as a separate pattern and miscounts)
  local rem=$content
  count=0
  while [[ $rem == *"$find"* ]]; do
    count=$(( count + 1 ))
    rem=${rem#*"$find"}
  done
  if (( count == 0 )); then
    nlines=$(printf '%s' "$content" | awk 'END{print NR}')
    printf '[tool edit_file error] string not found (0 matches) in %s (%d lines). Check for extra leading/trailing newlines or typos (a short unique snippet works; only call read_file if you have not read this file yet).\n' \
      "$p" "$nlines"
    return 0
  fi

  # the replacement and its diff are computed BEFORE approval (step 10)
  # so the gate can show exactly what would change; the write only
  # happens after. (Both parts stay quoted — bash-pitfalls #6.)
  if [[ $replace_all == true ]]; then
    new=${content//"$find"/"$replace"}
    replaced=$count
  else
    new=${content/"$find"/"$replace"}
    replaced=1
  fi

  # the diff is the receipt: one changed line must show up as exactly
  # one -/+ pair (diff exits 1 on differences — keep it from tripping set -e)
  diff=$(diff -u --label "a/$path" --label "b/$path" \
         <(printf '%s' "$content") <(printf '%s' "$new") || true)
  diff=${diff:0:MAX_BYTES}

  # approval details for the dialog gate (plain mode never creates them)
  details=''
  if ui_active; then
    details=$(mktemp)
    printf '%s\n' "$diff" > "$details"
  fi
  approved=0
  if approve "edit_file: $path ($count match(es))" "$details"; then approved=1; fi
  if [[ -n $details ]]; then rm -f -- "$details"; fi
  if (( ! approved )); then
    tool_refused edit_file "$mid" "$call" \
      "user did not approve this edit; do not retry it unchanged — ask the user"
    return 0
  fi

  tcid=$(tool_call_start "$SID" "$mid" edit_file "$call" 1)
  t0=$(date +%s%3N)
  printf '%s' "$new" > "$p"
  ms=$(( $(date +%s%3N) - t0 ))

  # --diff (build step 9): also log the change to the human transcript
  if [[ ${DIFF:-0} == 1 && -n $diff && -n ${SID:-} ]]; then
    transcript_append "$SID" diff "$diff" '' ''
  fi
  # step 10: a scrollable review box when dialogs are on (DIFF opt-in)
  if [[ ${DIFF:-0} == 1 && -n $diff ]] && ui_active; then
    local dt; dt=$(mktemp); printf '%s\n' "$diff" > "$dt"
    ui_textbox "$dt" "diff: $path"
    rm -f -- "$dt"
  fi
  nlines=$(printf '%s' "$new" | awk 'END{print NR}')
  result=$(printf '[tool edit_file] %s: replaced %d of %d match(es) (%s); file now %d lines\n--- diff ---\n%s' \
    "$p" "$replaced" "$count" \
    "$([[ $replace_all == true ]] && printf 'all' || printf 'first occurrence')" \
    "$nlines" "$diff")
  tool_call_finish "$tcid" "$result" 0 "$ms"
  printf '%s\n' "$result"
}
