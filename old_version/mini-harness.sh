#!/usr/bin/env bash
#
# mini-harness.sh — a tiny learning harness: bash + whiptail + curl + jq
#
# The skeleton that every chat/coding harness shares:
#
#     while true:
#         get user input
#         append {"role":"user", ...} to a JSON "messages" array
#         POST the whole array to /chat/completions      <- the API is STATELESS
#         extract the assistant's message from the response
#         append {"role":"assistant", ...} to the array  <- this is how it "remembers"
#
# That's the whole trick. Everything else (streaming, tool calling, sub-agents,
# context trimming) is machinery layered on top of this loop.
#
# Defaults to Ollama's OpenAI-compatible server. Point BASE_URL at any
# OpenAI-style endpoint (plus an API key) and nothing else changes.
#
# Usage:  ./mini-harness.sh     (config saved to ~/.mini_harness.conf)
#
set -u

CONFIG_FILE="${MINI_HARNESS_CONFIG:-$HOME/.mini_harness.conf}"

# ------------------------------ state -----------------------------------
BASE_URL="http://localhost:11434/v1"   # Ollama; e.g. https://api.openai.com/v1
MODEL="qwen3:4b"                       # change via Settings > "Pick model"
API_KEY=""                             # Ollama ignores it; cloud APIs need it
SYSTEM_PROMPT=""                       # becomes messages[0] if non-empty

HISTORY='[]'        # the messages array (JSON) — the harness's entire memory
TRANSCRIPT=""       # human-readable log shown by "View conversation"
LAST_INPUT=""       # prefills the input box
TMP_DIR=""

# Globals written by send_chat(): REPLY_CONTENT, SEND_ERR, LAST_RESP_FILE

# ------------------------------ UI helper -------------------------------
# whiptail draws its UI on stdout but returns widget VALUES on stderr.
# The standard idiom swaps the two fds so that $( ) captures the value
# while the UI still draws on the terminal:  3>&1 1>&2 2>&3
ui() { whiptail "$@" 3>&1 1>&2 2>&3; }

# ------------------------------ config ----------------------------------
load_config() {
  [[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"
}

save_config() {
  # printf %q quotes values safely, so `source` can always read them back
  { printf 'BASE_URL=%q\n'      "$BASE_URL"
    printf 'MODEL=%q\n'         "$MODEL"
    printf 'API_KEY=%q\n'       "$API_KEY"
    printf 'SYSTEM_PROMPT=%q\n' "$SYSTEM_PROMPT"
  } > "$CONFIG_FILE"
}

# --------------------------- conversation -------------------------------
reset_history() {
  if [[ -n "$SYSTEM_PROMPT" ]]; then
    HISTORY=$(jq -cn --arg s "$SYSTEM_PROMPT" '[{role:"system", content:$s}]')
  else
    HISTORY='[]'
  fi
  TRANSCRIPT="$TMP_DIR/transcript.txt"
  printf 'Mini Harness transcript — %s\n' "$(date)" > "$TRANSCRIPT"
}

append_msg() {  # append_msg ROLE CONTENT -> JSON history + plain-text transcript
  HISTORY=$(jq --arg r "$1" --arg c "$2" '. + [{role:$r, content:$c}]' <<<"$HISTORY")
  printf '\n=== %s ===\n%s\n' "$1" "$2" >> "$TRANSCRIPT"
}

# --------------------------- the API call -------------------------------
send_chat() {  # on success sets REPLY_CONTENT; on failure sets SEND_ERR
  REPLY_CONTENT="" SEND_ERR=""
  local payload resp err
  local auth=()

  # Real harnesses send stream:true and parse SSE lines as they arrive;
  # whiptail can't render a stream, so we request the full response and
  # display it afterwards. Same endpoint, same payload shape otherwise.
  payload=$(jq -n --arg m "$MODEL" --argjson h "$HISTORY" \
                 '{model:$m, messages:$h, stream:false}') \
    || { SEND_ERR="failed to build JSON payload"; return; }

  [[ -n "$API_KEY" ]] && auth=(-H "Authorization: Bearer $API_KEY")

  LAST_RESP_FILE="$TMP_DIR/last_response.json"
  if ! resp=$(curl -sS --max-time 120 \
                   -H "Content-Type: application/json" "${auth[@]}" \
                   --data "$payload" \
                   "$BASE_URL/chat/completions" 2>"$TMP_DIR/curl.err"); then
    SEND_ERR="curl failed: $(cat "$TMP_DIR/curl.err")"
    return
  fi
  printf '%s' "$resp" > "$LAST_RESP_FILE"

  # Server-side problems (unknown model, bad key, rate limits) arrive as JSON
  err=$(jq -r '.error.message // empty' <<<"$resp" 2>/dev/null)
  if [[ -n "$err" ]]; then SEND_ERR="$err"; return; fi

  REPLY_CONTENT=$(jq -r '.choices[0].message.content // empty' <<<"$resp" 2>/dev/null)
  if [[ -z "$REPLY_CONTENT" ]]; then
    SEND_ERR="no .choices[0].message.content in response — see Debug menu"
  fi
}

# ------------------------------ UI flows --------------------------------
send_flow() {
  local input
  input=$(ui --title "Mini Harness" --inputbox \
    "Your message (sent as role=user). whiptail is single-line only." 12 76 "$LAST_INPUT") || return
  [[ -z "$input" ]] && return
  LAST_INPUT=$input

  append_msg user "$input"
  send_chat
  if [[ -n "$SEND_ERR" ]]; then
    ui --msgbox "Request failed:\n\n$SEND_ERR" 14 76
    return
  fi
  append_msg assistant "$REPLY_CONTENT"
  printf '%s' "$REPLY_CONTENT" > "$TMP_DIR/reply.txt"
  ui --title "Assistant — $MODEL" --textbox "$TMP_DIR/reply.txt" --scrolltext 24 80
}

view_conversation() {
  ui --title "Conversation" --textbox "$TRANSCRIPT" --scrolltext 26 84
}

show_raw_response() {
  if [[ -s "${LAST_RESP_FILE:-}" ]]; then
    ui --title "Raw response JSON" --textbox "$LAST_RESP_FILE" --scrolltext 26 84
  else
    ui --msgbox "No response captured yet." 8 50
  fi
}

pick_model() {  # queries GET /v1/models (Ollama supports this)
  local list args=() picked m
  list=$(curl -sS --max-time 10 "$BASE_URL/models" 2>/dev/null \
         | jq -r '.data[]?.id' 2>/dev/null) || list=""
  if [[ -z "$list" ]]; then
    ui --msgbox "Could not list models at:\n$BASE_URL/models\n\nIs the server running?" 12 64
    return
  fi
  while IFS= read -r m; do args+=("$m" ""); done <<<"$list"
  picked=$(ui --title "Pick a model" --menu "Models available at $BASE_URL" 20 70 10 "${args[@]}") || return
  MODEL=$picked
  save_config
}

settings_menu() {
  local v choice
  while true; do
    choice=$(ui --title "Settings" --menu \
      "endpoint: $BASE_URL\nmodel:    $MODEL" 20 76 6 \
      1 "Edit base URL" \
      2 "Edit model name" \
      3 "Pick model from /v1/models" \
      4 "Edit API key (empty for Ollama)" \
      5 "Edit system prompt (applies after Clear)" \
      0 "Back") && [[ "$choice" != "0" ]] || return

    case "$choice" in
      1) v=$(ui --inputbox "Base URL (nothing is appended; script posts to /chat/completions)" 12 76 "$BASE_URL") \
           && { BASE_URL=$v; save_config; } ;;
      2) v=$(ui --inputbox "Model name (e.g. qwen3:4b, ling-mini, llama3.2)" 12 76 "$MODEL") \
           && { MODEL=$v; save_config; } ;;
      3) pick_model ;;
      4) v=$(ui --inputbox "API key — Ollama ignores this field" 12 76 "$API_KEY") \
           && { API_KEY=$v; save_config; } ;;
      5) v=$(ui --inputbox "System prompt (sent as messages[0] after Clear conversation)" 12 76 "$SYSTEM_PROMPT") \
           && { SYSTEM_PROMPT=$v; save_config; } ;;
    esac
  done
}

# ------------------------------ main ------------------------------------
main() {
  local missing=() c choice
  for c in curl jq whiptail; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  if ((${#missing[@]})); then
    echo "Missing required tools: ${missing[*]}" >&2
    echo "Debian/Ubuntu: sudo apt install ${missing[*]}" >&2
    echo "macOS:         brew install newt  (provides whiptail)" >&2
    exit 1
  fi

  TMP_DIR=$(mktemp -d)
  trap 'rm -rf "$TMP_DIR"' EXIT

  load_config
  reset_history

  while true; do
    choice=$(ui --title "Mini Harness" --menu \
      "$BASE_URL   |   model: $MODEL   |   msgs in history: $(jq length <<<"$HISTORY")" \
      22 84 6 \
      1 "Send a message" \
      2 "View conversation" \
      3 "Settings" \
      4 "Debug: show last raw response" \
      5 "Clear conversation" \
      0 "Quit") || exit 0

    case "$choice" in
      1) send_flow ;;
      2) view_conversation ;;
      3) settings_menu ;;
      4) show_raw_response ;;
      5) reset_history ;;
      0) exit 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Ideas for v2 (each is one step deeper into "how real harnesses work"):
#   * streaming:     curl -N ... | while read -r line; do  (parse SSE, print tokens)
#   * tool calling:  add "tools":[...] to the payload; check .finish_reason;
#                    run the named bash function; append role:"tool"; re-ask
#   * context trim:  jq '.[1:-2]' to drop old turns when HISTORY gets huge
#   * sub-agents:    run send_chat recursively with a different system prompt
# ---------------------------------------------------------------------------
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
