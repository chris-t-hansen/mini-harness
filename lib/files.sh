# shellcheck shell=bash
# files.sh — the read/write half of the file trio (split from tools.sh
# at step 11 to honor the ~200-line DoD; tool_edit_file lives in
# lib/edit.sh). Both tools share the jail(), approve(), and audit
# helpers from lib/tools.sh, so this file must be sourced AFTER it.
#
# read_file is ungated (read-only); write_file creates freely after
# approval but refuses to clobber existing bytes unless the user opts
# in (ALLOW_OVERWRITE=1 / --yolo) — surgical changes go to edit_file.
tool_read_file() { # $1 = call JSON, $2 = assistant message id. Read-only:
                 # no approval gate, but the jail still applies.
  local call=$1 mid=$2 path p out content nlines nbytes maxb tcid t0 ms hexdump result
  path=$(jq -r '.args.path // empty' <<<"$call")
  if [[ -z $path ]]; then
    printf '[tool read_file error] missing args.path: call it as {"name":"read_file","args":{"path":"src/main.py"}}\n'
    return 0
  fi
  if ! out=$(jail "$path"); then
    tool_refused read_file "$mid" "$call" "$out"
    return 0
  fi
  p=$out

  if [[ -d $p ]]; then
    printf '[tool read_file error] %s is a directory; list it with bash_exec {"cmd":"ls -la <path>"}\n' "$p"
    return 0
  fi
  if [[ ! -f $p ]]; then
    printf '[tool read_file error] no such file: %s\n' "$p"
    return 0
  fi

  # binary guard: a NUL byte in the first 4 KiB means this is not text.
  # (Checked via od, not grep -q: grep -q closes its stdin on first match,
  # which under pipefail can SIGPIPE the producer and flip the result.)
  hexdump=$(head -c 4096 -- "$p" | od -An -v -tx1)
  if [[ $hexdump == *' 00'* ]]; then
    printf '[tool read_file error] %s looks binary (NUL byte found); read_file is for text — use bash_exec with a targeted command instead\n' "$p"
    return 0
  fi

  nbytes=$(wc -c < "$p")
  nlines=$(awk 'END{print NR}' < "$p")
  maxb=$MAX_BYTES
  # numbered lines: the numbers are what edit_file users quote back
  content=$(head -c "$maxb" -- "$p" | awk '{printf "%5d  %s\n", NR, $0}')
  if (( nbytes > maxb )); then
    content+="[... truncated after $maxb bytes of $nbytes ...]"
  fi

  tcid=$(tool_call_start "$SID" "$mid" read_file "$call" 1)
  t0=$(date +%s%3N)
  result=$(printf '[tool read_file] %s (%d bytes, %d lines)\n%s' "$p" "$nbytes" "$nlines" "$content")
  ms=$(( $(date +%s%3N) - t0 ))
  tool_call_finish "$tcid" "$result" 0 "$ms"
  printf '%s\n' "$result"
}

tool_write_file() { # $1 = call JSON, $2 = assistant message id. Creates new
                  # files freely (after approval); overwrites only with
                  # --yolo or ALLOW_OVERWRITE=1 — otherwise the model is
                  # told to use edit_file for surgical changes.
  local call=$1 mid=$2 path p out content nbytes nlines tcid t0 ms action old diff
  old=''; diff=''
  path=$(jq -r '.args.path // empty' <<<"$call")
  if [[ -z $path ]]; then
    printf '[tool write_file error] missing args.path: call it as {"name":"write_file","args":{"path":"notes.txt","content":"line1\\nline2\\n"}}\n'
    return 0
  fi
  if ! jq -e '(.args.content | type) == "string"' <<<"$call" >/dev/null 2>&1; then
    printf '[tool write_file error] missing args.content (a JSON string; encode newlines as \\n)\n'
    return 0
  fi
  # jq -j: raw output with NO added newline, so the sentinel trick
  # preserves trailing newlines exactly (jq -r + $() would strip them:
  # $() eats every trailing newline, including ones the model sent)
  content=$(jq -j '.args.content' <<<"$call"; printf x)
  content=${content%x}

  if ! out=$(jail "$path"); then
    tool_refused write_file "$mid" "$call" "$out"
    return 0
  fi
  p=$out

  if [[ -e $p ]]; then
    if [[ ${ALLOW_OVERWRITE:-0} != 1 && ${YOLO:-0} != 1 ]]; then
      tool_refused write_file "$mid" "$call" \
        "file exists; refusing to overwrite it wholesale (use edit_file for changes, or the user can set ALLOW_OVERWRITE=1 / --yolo)"
      return 0
    fi
    action=overwrite
  else
    mkdir -p -- "$(dirname -- "$p")"   # inside the jail by construction
    action=create
  fi

  # --diff and the whiptail approval escalation (step 10) both want the
  # previous bytes: capture them BEFORE the write (cat, not $(<f; ...):
  # bash-pitfalls #14)
  local old=''
  if [[ -f $p ]] && { [[ ${DIFF:-0} == 1 ]] || ui_active; }; then
    old=$(cat "$p"; printf x); old=${old%x}
  fi

  nbytes=$(printf '%s' "$content" | wc -c)   # bytes on disk, not chars

  # the prospective diff is computed BEFORE approval so the gate can
  # show it (whiptail ESC) and the result can include it (DIFF=1).
  # diff exits 1 on differences — keep it from tripping set -e.
  local diff=''
  if [[ ${DIFF:-0} == 1 ]] || ui_active; then
    if [[ -n $old ]]; then
      diff=$(diff -u <(printf '%s' "$old") <(printf '%s' "$content") || true)
    else
      diff=$(diff -u /dev/null <(printf '%s' "$content") || true)
    fi
    diff=${diff:0:MAX_BYTES}
  fi

  # approval details: only materialized when a dialog can show them
  local details=''
  if ui_active; then
    details=$(mktemp)
    printf '%s\n' "$diff" > "$details"
  fi
  local approved=0
  if approve "write_file ($action): $path ($nbytes bytes)" "$details"; then approved=1; fi
  if [[ -n $details ]]; then rm -f -- "$details"; fi
  if (( ! approved )); then
    tool_refused write_file "$mid" "$call" \
      "user did not approve this write; do not retry it unchanged — ask the user"
    return 0
  fi

  tcid=$(tool_call_start "$SID" "$mid" write_file "$call" 1)
  t0=$(date +%s%3N)
  printf '%s' "$content" > "$p"       # printf %s: exact bytes, no added newline
  ms=$(( $(date +%s%3N) - t0 ))
  nlines=$(printf '%s' "$content" | awk 'END{print NR}')   # printf: <<< adds a newline and inflates NR

  local result
  result=$(printf '[tool write_file] %s (%s, %d bytes, %d lines)' "$p" "$action" "$nbytes" "$nlines")
  if [[ ${DIFF:-0} == 1 && -n $diff ]]; then
    result+=$'\n--- diff ---\n'"$diff"
    if [[ -n ${SID:-} ]]; then transcript_append "$SID" diff "$diff" '' ''; fi
    # step 10: with dialogs on, also show it in a scrollable review box
    # (textbox output goes to the terminal, never into this $() capture)
    if ui_active; then
      local dt; dt=$(mktemp); printf '%s\n' "$diff" > "$dt"
      ui_textbox "$dt" "diff: $path"
      rm -f -- "$dt"
    fi
  fi
  tool_call_finish "$tcid" "$result" 0 "$ms"
  printf '%s\n' "$result"
}
