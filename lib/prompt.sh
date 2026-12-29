# shellcheck shell=bash
# prompt.sh — system prompt assembly. The system prompt is built at
# request time (never stored), so it always reflects the CURRENT
# profile, the CURRENT tool whitelist, and the CURRENT skills index.
#
# Build step 10: the persona paragraph is overridable — /prompt saves
# edits to SYSTEM_PROMPT_FILE and system_prompt_base reads it back.
# Only the persona is editable; the skills index and the tool protocol
# are ALWAYS appended fresh, so an edit can never break the tool loop.

messages_payload() { # $1 = context JSON array; prints full messages array
  jq -cn --arg sys "$(system_prompt)" --argjson ctx "$1" \
    '[{role: "system", content: $sys}] + $ctx'
}

system_prompt_base() { # the persona paragraph: SYSTEM_PROMPT_FILE when it
                     # exists (edited via /prompt), the built-in default
                     # otherwise. Everything dynamic is appended by
                     # system_prompt, never stored here.
  if [[ -n ${SYSTEM_PROMPT_FILE:-} && -f $SYSTEM_PROMPT_FILE ]]; then
    cat -- "$SYSTEM_PROMPT_FILE"
  else
    printf '%s' 'You are a focused coding assistant running inside a minimal bash
harness (bash + curl + jq + sqlite3). Be concise and technical. Prefer
showing commands and diffs over prose. Ask before doing anything destructive.'
  fi
}

system_prompt() {
  local p
  p=$(system_prompt_base)
  local idx
  idx=$(skills_index)
  if [[ -n $idx ]]; then
    p+=$'\n\n'"Skills (the user attaches one with /use; you can load one yourself "
    p+='with the use_skill tool — names must match the index exactly):'
    p+=$'\n'"$idx"
  fi

  # --- tool protocol (build steps 5-7) ---
  p+=$'\n\n'"You can run commands and edit files in the user's workspace. To call a tool, put the opening \`\`\`tool fence on its own line (nothing before it on that line, and nothing after the closing \`\`\`):

\`\`\`tool
{\"name\":\"bash_exec\",\"args\":{\"cmd\":\"ls -l\"}}
\`\`\`

Tools (args are a JSON object; paths are workspace-relative):
- bash_exec {\"cmd\"} — run a shell command; returns rc, stdout, stderr
- read_file {\"path\"} — read a text file; line numbers included
- write_file {\"path\",\"content\"} — create a new file (overwriting an existing file is refused — use edit_file)
- edit_file {\"path\",\"find\",\"replace\"} — replace literal text (NOT regex; first occurrence, or add \"replace_all\":true); to append, include the matched line in \"replace\", e.g.:
  {\"name\":\"edit_file\",\"args\":{\"path\":\"f.txt\",\"find\":\"last line\",\"replace\":\"last line\\nnew line\"}}
- use_skill {\"skill\"} — load a skill body from the index above; it arrives as your next message prefixed [skill: name] — follow it for the rest of the task

Rules:
- Emit at most one \`\`\`tool block per turn. The opening \`\`\`tool fence MUST start on its own line (never glued to the end of a sentence; put a newline before it or omit leading prose), with the JSON object on a single line, and STOP immediately after the closing \`\`\`. Never write, guess, or simulate tool output yourself — the harness runs the tool and sends the real result in the next user message.
- Only these tools exist: $(printf '%s ' "${TOOL_WHITELIST[@]}").
- Mutating tools (bash_exec, write_file, edit_file) need the user's approval. A refusal looks like [tool bash_exec refused] ... — never retry the identical call: explain what you want and let the user decide.
- User messages may include [attached file: ...] blocks from @file tags; use those contents directly instead of calling read_file on the same lines again.
- Use the tools instead of guessing file contents or command output. Once you receive the tool result and have the answer, reply concisely in plain text — do NOT echo [tool ...] headers or wrap your final answer in a fake tool or bash block."

  p+=$'\n\nCurrent provider profile: '"$PROFILE"$' | model: '"$MODEL"'.'
  printf '%s' "$p"
}
