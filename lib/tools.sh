# shellcheck shell=bash
# tools.sh — the text tool protocol: parser, dispatcher, safety layers,
# bash_exec. The file trio lives in lib/files.sh (read/write) and
# lib/edit.sh (edit) — the step 11 split that keeps every lib file
# under the ~200-line DoD. Source tools.sh first: the trio calls the
# jail()/approve()/tool_refused() helpers defined here.
#
# The model calls tools by emitting a fenced ```tool block containing
# one JSON object. Tool results go back as plain role:"user" text, so
# history stays portable across providers (locked decision 2).
#
# Whitelist: bash_exec (step 5), the file tools in files.sh/edit.sh
# (step 6), use_skill (step 7). Everything model-supplied is validated
# before use; nothing is ever eval'd.
#
# Two safety layers, in order:
#   1. hard refusals (denylist, path jail, overwrite guard) — never run,
#      logged with approved=0;
#   2. the approval gate (approve) — every mutating tool (bash_exec,
#      write_file, edit_file) asks the user first; read_file is read-only
#      and ungated. --yolo / YOLO=1 bypasses the gate only.
# A refusal is never a crash: it is a [tool ... refused] message fed
# back for self-correction, exactly like any other tool error.

TOOL_WHITELIST=(bash_exec read_file write_file edit_file use_skill)
MAX_TOOL_ROUNDS=${MAX_TOOL_ROUNDS:-12}
MAX_BYTES=${MAX_BYTES:-48000}

count_tool_blocks() { # $1 = reply text; prints the number of ```tool fences
  awk '/^[[:space:]]*```tool[[:space:]]*$/{n++} END{print n+0}' <<<"$1"
}

parse_tool_call() { # $1 = assistant reply; prints the JSON inside the first
                   # ```tool fence, or nothing. Tolerant of surrounding
                   # prose and indented fences.
  awk '/^[[:space:]]*```tool[[:space:]]*$/{f=1; next}
       f && /^[[:space:]]*```[[:space:]]*$/{exit}
       f' <<<"$1"
}

dispatch_tool() { # $1 = call JSON, $2 = id of the assistant message that
                 # made the call; prints the result message for the model.
                 # Never fails: errors are data fed back for self-correction.
  local call=$1 mid=$2 name jerr tail msg
  if ! jerr=$(jq -e '(.name | type) == "string" and (.args | type) == "object"' \
       <<<"$call" 2>&1 >/dev/null); then
    jerr=${jerr%%$'\n'*}
    if [[ -n $jerr ]]; then
      if (( ${#call} > 30 )); then tail="...${call: -30}"; else tail=$call; fi
      tail=${tail//$'\n'/ }
      msg=$(printf '[tool error] malformed tool call: invalid JSON (%s; tail: %s)' "$jerr" "$tail")
    else
      msg='[tool error] malformed tool call: expected one JSON object {"name":"...","args":{...}} inside the ```tool fence'
    fi
    if [[ -n ${DB:-} && -n ${SID:-} ]]; then
      local tcid; tcid=$(tool_call_start "$SID" "$mid" malformed "$call" 0)
      tool_call_finish "$tcid" "$msg" NULL 0
    fi
    printf '%s\n' "$msg"
    return 0
  fi
  name=$(jq -r '.name' <<<"$call")
  case $name in
    bash_exec)  tool_bash_exec  "$call" "$mid" ;;
    read_file)  tool_read_file  "$call" "$mid" ;;
    write_file) tool_write_file "$call" "$mid" ;;
    edit_file)  tool_edit_file  "$call" "$mid" ;;
    use_skill)  tool_use_skill  "$call" "$mid" ;;   # lib/skills.sh
    *)
      # unknown name: return the whitelist so the model self-corrects
      printf '[tool error] unknown tool "%s"; available tools: %s\n' \
        "$name" "$(printf '%s ' "${TOOL_WHITELIST[@]}")"
      ;;
  esac
  return 0
}

# --- shared helpers -------------------------------------------------------

tool_refused() { # $1=name $2=mid $3=call JSON $4=reason; prints the refusal
               # result and logs it with approved=0 (denials leave a trail).
  local result="[tool $1 refused] $4"
  if [[ -n ${DB:-} && -n ${SID:-} ]]; then
    local tcid
    tcid=$(tool_call_start "$SID" "$mid" "$1" "$3" 0)
    tool_call_finish "$tcid" "$result" NULL 0
  fi
  printf '%s\n' "$result"
}

approve() { # $1 = one-line description of the action, $2 = optional file
          # with the details (the prospective diff) — the whiptail gate
          # shows it when the user presses ESC (lib/widgets.sh, step 10).
          # rc 0 = approved. YOLO short-circuits; a non-interactive run
          # (no tty, no forced dialogs) is denied, never guessed.
  if [[ ${YOLO:-0} == 1 ]]; then return 0; fi
  if ! ui_interactive; then
    log "approval needed: $1 — denied (stdin is not interactive; rerun with --yolo to allow)"
    return 1
  fi
  if ui_active; then
    if ui_confirm "$1" "${2:-}"; then return 0; fi
    return 1
  fi
  local a
  read -rp "approve $1? [y/N] " a || a=n
  [[ $a == [yY] ]]
}

# Commands we refuse outright, before the approval gate even runs.
# Substring patterns first, then one regex for piped-to-shell installs.
DENYLIST=('rm -rf /' 'rm -rf ~' 'mkfs' 'of=/dev/' ':(){ ')
DENYLIST_RE='(curl|wget)[^|;]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z|da)?sh([[:space:]]|$)'

denylisted() { # $1 = cmd; prints the matched pattern, or nothing
  local pat
  for pat in "${DENYLIST[@]}"; do
    if [[ $1 == *"$pat"* ]]; then
      printf '%s' "$pat"
      return 0
    fi
  done
  # piped-to-shell: "curl ... | sh", "wget ... | sudo bash", etc.
  if grep -qE "$DENYLIST_RE" <<<"$1"; then
    printf 'curl|sh'
    return 0
  fi
  return 0
}

jail() { # $1 = path; prints the resolved path (rc 0) — or a refusal reason
       # (rc 1). Relative paths resolve against WORKSPACE, not the harness
       # cwd. Callers convert the reason into a [tool ... refused] result:
       # a jail violation is data for the model, not a crash for the harness
       # (deviation from the AGENTS.md sketch, which called die — dying
       # would take the whole REPL down and lose the refusal from the
       # transcript).
  local rp
  if [[ $1 == /* ]]; then rp=$(realpath -m -- "$1")
  else rp=$(realpath -m -- "$WORKSPACE/$1"); fi
  case $rp in
    "$WORKSPACE"|"$WORKSPACE"/*) printf '%s' "$rp" ;;
    *)
      printf 'path outside workspace: %s (resolved to %s; everything is jailed to %s)' \
        "$1" "$rp" "$WORKSPACE"
      return 1
      ;;
  esac
}

# --- bash_exec (step 5) ---------------------------------------------------

tool_bash_exec() { # $1 = call JSON, $2 = assistant message id
  local call=$1 mid=$2
  local cmd cwd workdir label tcid out rc err ms t0 errfile result maxb pat
  cmd=$(jq -r '.args.cmd // empty' <<<"$call")
  if [[ -z $cmd ]]; then
    printf '[tool bash_exec error] missing args.cmd: call it as {"name":"bash_exec","args":{"cmd":"ls -l"}}\n'
    return 0
  fi

  # optional args.cwd (undocumented in prompt.sh to keep small-model schema
  # minimal, but jailed and honored when a model sends it); default: WORKSPACE
  cwd=$(jq -r '.args.cwd // empty' <<<"$call")
  if [[ -n $cwd ]]; then
    if ! workdir=$(jail "$cwd"); then
      tool_refused bash_exec "$mid" "$call" "$workdir"
      return 0
    fi
    if [[ ! -d $workdir ]]; then
      printf '[tool bash_exec error] cwd is not a directory: %s\n' "$workdir"
      return 0
    fi
  else
    workdir=${WORKSPACE:-$PWD}
  fi
  label="bash_exec: $cmd"
  if [[ -n $cwd && $cwd != . ]]; then label="bash_exec (in $cwd): $cmd"; fi

  # layer 1: hard denylist
  pat=$(denylisted "$cmd")
  if [[ -n $pat ]]; then
    tool_refused bash_exec "$mid" "$call" \
      "command matches denylist pattern '$pat' and was not run"
    return 0
  fi

  # layer 2: the approval gate
  if ! approve "$label"; then
    tool_refused bash_exec "$mid" "$call" \
      "user did not approve this command (non-interactive without --yolo, or answered no); do not retry it unchanged — ask the user to run it or explain what you need"
    return 0
  fi

  # audit row BEFORE execution (a crash mid-command still leaves a trail)
  tcid=$(tool_call_start "$SID" "$mid" bash_exec "$call" 1)

  errfile=$(mktemp)
  t0=$(date +%s%3N)
  # set +e around the model's command: rc=1 from grep must not kill the
  # harness — the exit code is information, not a failure.
  set +e
  out=$(cd -- "$workdir" && timeout "${CMD_TIMEOUT:-60}" bash -c "$cmd" 2>"$errfile")
  rc=$?
  set -e
  ms=$(( $(date +%s%3N) - t0 ))
  err=$(<"$errfile")
  rm -f "$errfile"

  # truncate before storing or echoing (keeps DB rows and context bounded)
  maxb=$MAX_BYTES
  if (( ${#out} > maxb )); then out="${out:0:maxb}"$'\n'"[... truncated after $maxb bytes ...]"; fi
  if (( ${#err} > maxb )); then err="${err:0:maxb}"$'\n'"[... truncated after $maxb bytes ...]"; fi
  if (( rc == 124 )); then
    err="(timed out after ${CMD_TIMEOUT:-60}s)"$'\n'"$err"
  fi

  if (( rc == 0 )) && [[ -z $out && -z $err ]]; then
    result='[tool bash_exec rc=0] (succeeded, no output)'
  elif [[ -n $err ]]; then
    result=$(printf '[tool bash_exec rc=%d]\n%s\n-- stderr --\n%s' "$rc" "$out" "$err")
  else
    result=$(printf '[tool bash_exec rc=%d]\n%s' "$rc" "$out")
  fi
  tool_call_finish "$tcid" "$result" "$rc" "$ms"
  printf '%s\n' "$result"
}
