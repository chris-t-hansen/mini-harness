# shellcheck shell=bash
# skills.sh — markdown skills with a name/trigger header, an always-on
# one-line index in the system prompt, and bodies injected on demand.
#
# File format:
#   <!-- name: debug
#        trigger: diagnose an error, investigate a failure
#   -->
#   ...imperative checklist body, under ~60 lines...
#
# In this scaffold, skills are injected via the REPL /use command.
# From build step 7 on, the model can also pull them itself via the
# use_skill tool (same text protocol as other tools).
SKILLS_DIR=${SKILLS_DIR:-$ROOT/skills}

skills_files() { # prints paths of existing skill files
  local f
  for f in "$SKILLS_DIR"/*.md; do
    if [[ -f $f ]]; then printf '%s\n' "$f"; fi
  done
  return 0
}

_skill_name() { sed -n 's/^[[:space:]]*\(<!--[[:space:]]*\)\{0,1\}name:[[:space:]]*//p' "$1" | head -n1; }
_skill_trigger() { sed -n 's/^[[:space:]]*trigger:[[:space:]]*//p' "$1" | head -n1; }

skills_index() { # one "  - name: trigger" line per skill
  local f name trigger out=''
  while IFS= read -r f; do
    name=$(_skill_name "$f")
    if [[ -n $name ]]; then
      trigger=$(_skill_trigger "$f")
      if [[ -n $out ]]; then out+=$'\n'; fi
      out+="  - $name: ${trigger:-}"
    fi
  done < <(skills_files)
  printf '%s' "$out"
}

skills_render() { # $1 = skill name; prints the body (below the --> line)
  local want=$1 f name
  while IFS= read -r f; do
    name=$(_skill_name "$f")
    if [[ $name == "$want" ]]; then
      awk 'printed; /^[[:space:]]*-->/{printed=1}' "$f"
      return 0
    fi
  done < <(skills_files)
  return 1
}

# --- model-invoked use_skill (build step 7) --------------------------------

tool_use_skill() { # $1 = call JSON, $2 = assistant message id. The rendered
                 # body becomes the tool result, which the turn loop appends
                 # as the next user message — the same [skill: name] payload
                 # the REPL /use command injects, just model-initiated.
  local call=$1 mid=$2 want body tcid result
  want=$(jq -r '.args.skill // empty' <<<"$call")
  if [[ -z $want ]]; then
    printf '[tool use_skill error] missing args.skill: call it as {"name":"use_skill","args":{"skill":"debug"}}\n'
    return 0
  fi
  if ! body=$(skills_render "$want"); then
    # same self-correction pattern as unknown tools: hand back the index
    printf '[tool use_skill error] unknown skill "%s"; available skills:\n%s\n' \
      "$want" "$(skills_index)"
    return 0
  fi
  # read-only (it only injects text): no approval gate, but still audited
  # like every tool call.
  tcid=$(tool_call_start "$SID" "$mid" use_skill "$call" 1)
  result=$'[skill: '"$want"$']\n'"$body"
  tool_call_finish "$tcid" "$result" 0 0
  printf '%s\n' "$result"
}
