#!/usr/bin/env bash
# chat.sh — one-off CLI chat (sgpt-style) via rotator-serve (text/code/roleplay).
set -euo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
Usage:
  chat.sh -p "your prompt" [options]
  chat.sh "your prompt" [options]
  cat script.sh | chat.sh -t code -p "Find bugs in this script" -f -

Send a one-off chat completion through rotator-serve without needing mini-harness.

Options:
  -p, --prompt TEXT         User prompt (can also be passed as a positional arg)
  -f, --file FILE           Read input from FILE (use - for stdin). If combined
                            with -p, file contents are appended after the prompt.
  -t, --type TYPE           model_type to route to (default: text; e.g. text, code, roleplay)
  -s, --system TEXT         Optional system prompt / character persona
      --temp FLOAT          Optional sampling temperature (e.g. 0.2, 0.7, 1.0)
      --max-tokens INT      Optional max_tokens cap
  -o, --output-file FILE    Write reply to FILE instead of stdout
      --raw                 Print the full JSON response instead of just text
  -u, --url URL             Rotator endpoint (default: $ROTATOR_URL or
                            http://127.0.0.1:8099/v1/chat/completions)
  -l, --log-file FILE       TSV log file (default: extras/logs/chat.tsv; "" to disable)
  -h, --help                Show this help message and exit

Examples:
  # Quick coding question routed to your 'code' models
  ./chat.sh -t code "Write a bash one-liner to find the 10 largest files"

  # Review a file piped from stdin
  cat app.py | ./chat.sh -t code -p "Spot any edge cases in this code:" -f -

  # Roleplay with a custom persona
  ./chat.sh -t roleplay \
    -s "You are the Crypt-Keeper. Speak in campy horror puns." \
    -p "Give me three tips for planning a romantic dinner."

  # Save a response to a file with low temperature
  ./chat.sh -t code --temp 0.2 -p "Explain SQLite WAL mode in 5 bullets" -o wal.md
EOF
}

die() { printf 'chat.sh: %s\n' "$*" >&2; exit 1; }
need_arg() { (( $# >= 2 )) || die "option $1 requires a value (see --help)"; }
tsv_clean() { local s=${1//$'\t'/ }; s=${s//$'\r'/ }; printf '%s' "${s//$'\n'/ }"; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROMPT=""
IN_FILE=""
TYPE="text"
SYSTEM=""
TEMP=""
MAX_TOKENS=""
OUT=""
RAW=0
URL=${ROTATOR_URL:-http://127.0.0.1:8099/v1/chat/completions}
LOG_FILE="$SCRIPT_DIR/logs/chat.tsv"

while (( $# > 0 )); do
  case $1 in
    -h|--help)         usage; exit 0;;
    -p|--prompt)       need_arg "$@"; PROMPT=$2; shift 2;;
    -f|--file)         need_arg "$@"; IN_FILE=$2; shift 2;;
    -t|--type)         need_arg "$@"; TYPE=$2; shift 2;;
    -s|--system)       need_arg "$@"; SYSTEM=$2; shift 2;;
    --temp)            need_arg "$@"; TEMP=$2; shift 2;;
    --max-tokens)      need_arg "$@"; MAX_TOKENS=$2; shift 2;;
    -o|--output-file)  need_arg "$@"; OUT=$2; shift 2;;
    --raw)             RAW=1; shift;;
    -u|--url)          need_arg "$@"; URL=$2; shift 2;;
    -l|--log-file)     need_arg "$@"; LOG_FILE=$2; shift 2;;
    --)                shift; break;;
    -*)                die "unknown option: $1 (see --help)";;
    *)
      [[ -z $PROMPT ]] || die "unexpected argument: $1 (see --help)"
      PROMPT=$1; shift;;
  esac
done

if [[ -n $IN_FILE ]]; then
  if [[ $IN_FILE == - ]]; then
    file_text=$(cat; printf x); file_text=${file_text%x}
  else
    [[ -f $IN_FILE ]] || die "file not found: $IN_FILE"
    file_text=$(cat "$IN_FILE"; printf x); file_text=${file_text%x}
  fi
  if [[ -n $PROMPT ]]; then
    PROMPT="${PROMPT}"$'\n\n'"${file_text}"
  else
    PROMPT=$file_text
  fi
fi

[[ -n $PROMPT ]] || { usage >&2; exit 1; }
if [[ -n $TEMP && ! $TEMP =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
  die "--temp must be numeric (e.g. 0.7), got: $TEMP"
fi
if [[ -n $MAX_TOKENS && ! $MAX_TOKENS =~ ^[1-9][0-9]*$ ]]; then
  die "--max-tokens must be a positive integer, got: $MAX_TOKENS"
fi

tmp=$(mktemp)
body_file=$(mktemp)
trap 'rm -f "$tmp" "$body_file"' EXIT

jq -nc \
  --arg type "$TYPE" \
  --arg sys "$SYSTEM" \
  --arg prompt "$PROMPT" \
  --arg temp "$TEMP" \
  --arg maxt "$MAX_TOKENS" '
  {
    model: "auto",
    model_type: $type,
    messages: (
      (if $sys != "" then [{ role: "system", content: $sys }] else [] end)
      + [{ role: "user", content: $prompt }]
    )
  }
  + (if $temp != "" then { temperature: ($temp | tonumber) } else {} end)
  + (if $maxt != "" then { max_tokens: ($maxt | tonumber) } else {} end)
' > "$body_file"

status=$(curl -sS --max-time 180 -o "$tmp" -w '%{http_code}' \
  -H 'Content-Type: application/json' \
  -d @"$body_file" \
  "$URL")

if [[ $status != 200 ]]; then
  printf 'HTTP %s:\n%s\n' "$status" "$(cat "$tmp")" >&2
  exit 1
fi

if (( RAW )); then
  result=$(cat "$tmp")
else
  result=$(jq -r '.choices[0].message.content // empty' "$tmp")
  [[ -n $result ]] || die "unexpected response (no .choices[0].message.content): $(cat "$tmp")"
fi

if [[ -n $OUT ]]; then
  printf '%s\n' "$result" > "$OUT"
  printf 'Saved %s\n' "$OUT" >&2
else
  printf '%s\n' "$result"
fi

if [[ -n $LOG_FILE ]]; then
  model=$(jq -r '.model // "unknown"' "$tmp")
  mkdir -p -- "$(dirname -- "$LOG_FILE")"
  printf '%s\t%s\t%s\t%s\t%s\n' \
    "$(date -Iseconds)" "$TYPE" "$model" "${OUT:--}" "$(tsv_clean "$PROMPT")" >> "$LOG_FILE"
fi
