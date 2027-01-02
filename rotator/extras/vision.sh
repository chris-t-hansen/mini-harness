#!/usr/bin/env bash
# vision.sh — ask questions about one or more images via rotator-serve (model_type: multimodal).
set -euo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
Usage:
  vision.sh -i image.png -p "What is in this image?" [options]

Send one or more images with a prompt through rotator-serve (model_type: multimodal).

Options:
  -i, --image FILE|URL      Image file or https:// URL (repeatable for multiple images)
  -p, --prompt TEXT         Question or instruction about the image(s) (required)
  -s, --system TEXT         Optional system prompt
  -o, --output-file FILE    Write reply to FILE instead of stdout
      --raw                 Print the full JSON response instead of just text
  -u, --url URL             Rotator endpoint (default: $ROTATOR_URL or
                            http://127.0.0.1:8099/v1/chat/completions)
  -l, --log-file FILE       TSV log file (default: extras/logs/vision.tsv; "" to disable)
  -h, --help                Show this help message and exit

Examples:
  # Describe a single image
  ./vision.sh -i high-five.png -p "Describe this photo in two sentences."

  # Compare two images side by side
  ./vision.sh -i before.png -i after.png -p "What changed between these two screenshots?"

  # Inspect a diagram with a custom system prompt and save the analysis
  ./vision.sh -i arch.png -s "You are a senior systems architect." -p "Review this diagram." -o review.md
EOF
}

die() { printf 'vision.sh: %s\n' "$*" >&2; exit 1; }
need_arg() { (( $# >= 2 )) || die "option $1 requires a value (see --help)"; }
tsv_clean() { local s=${1//$'\t'/ }; s=${s//$'\r'/ }; printf '%s' "${s//$'\n'/ }"; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
IMGS=()
PROMPT=""
SYSTEM=""
OUT=""
RAW=0
URL=${ROTATOR_URL:-http://127.0.0.1:8099/v1/chat/completions}
LOG_FILE="$SCRIPT_DIR/logs/vision.tsv"

while (( $# > 0 )); do
  case $1 in
    -h|--help)         usage; exit 0;;
    -i|--image)        need_arg "$@"; IMGS+=("$2"); shift 2;;
    -p|--prompt)       need_arg "$@"; PROMPT=$2; shift 2;;
    -s|--system)       need_arg "$@"; SYSTEM=$2; shift 2;;
    -o|--output-file)  need_arg "$@"; OUT=$2; shift 2;;
    --raw)             RAW=1; shift;;
    -u|--url)          need_arg "$@"; URL=$2; shift 2;;
    -l|--log-file)     need_arg "$@"; LOG_FILE=$2; shift 2;;
    --)                shift; break;;
    -*)                die "unknown option: $1 (see --help)";;
    *)
      if [[ -z $PROMPT ]]; then PROMPT=$1; shift
      else die "unexpected argument: $1 (see --help)"; fi;;
  esac
done

(( ${#IMGS[@]} > 0 )) && [[ -n $PROMPT ]] || { usage >&2; exit 1; }

tmp=$(mktemp)
body_file=$(mktemp)
content_file=$(mktemp)
img_file=$(mktemp)
trap 'rm -f "$tmp" "$body_file" "$content_file" "$img_file"' EXIT

printf '[]' > "$content_file"
for img in "${IMGS[@]}"; do
  if [[ $img == http://* || $img == https://* || $img == data:* ]]; then
    printf '%s' "$img" > "$img_file"
  else
    [[ -f $img ]] || die "image file not found: $img"
    mime=$(file -b --mime-type "$img" 2>/dev/null || printf 'image/png')
    { printf 'data:%s;base64,' "$mime"; base64 -w0 "$img"; } > "$img_file"
  fi
  jq -c --rawfile url "$img_file" '. + [{ type: "image_url", image_url: { url: $url } }]' \
    "$content_file" > "$body_file"
  mv "$body_file" "$content_file"
done

jq -c --arg sys "$SYSTEM" --arg p "$PROMPT" '{
  model: "auto",
  model_type: "multimodal",
  messages: (
    (if $sys != "" then [{ role: "system", content: $sys }] else [] end)
    + [{ role: "user", content: (. + [{ type: "text", text: $p }]) }]
  )
}' "$content_file" > "$body_file"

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
  img_list=$(printf '%s,' "${IMGS[@]}"); img_list=${img_list%,}
  mkdir -p -- "$(dirname -- "$LOG_FILE")"
  printf '%s\t%s\t%s\t%s\t%s\n' \
    "$(date -Iseconds)" "$model" "$img_list" "${OUT:--}" "$(tsv_clean "$PROMPT")" >> "$LOG_FILE"
fi
