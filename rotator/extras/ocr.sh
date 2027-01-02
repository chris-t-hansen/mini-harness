#!/usr/bin/env bash
# ocr.sh — extract text from an image via rotator-serve (model_type: ocr).
set -euo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
Usage:
  ocr.sh -i image.png [options]
  ocr.sh image.png [options]

Extract text from an image through rotator-serve (model_type: ocr).

Options:
  -i, --image FILE|URL      Image file or https:// URL to read (required)
  -p, --prompt TEXT         Custom OCR instruction (default: extract all text)
  -o, --output-file FILE    Write extracted text to FILE instead of stdout
      --raw                 Print the full JSON response instead of just text
  -u, --url URL             Rotator endpoint (default: $ROTATOR_URL or
                            http://127.0.0.1:8099/v1/chat/completions)
  -l, --log-file FILE       TSV log file (default: extras/logs/ocr.tsv; "" to disable)
  -h, --help                Show this help message and exit

Examples:
  # Extract all text from a local screenshot or scan
  ./ocr.sh -i receipt.png

  # Extract a table as markdown and save to a file
  ./ocr.sh -i invoice.jpg -p "Extract the line items as a Markdown table." -o invoice.md

  # Read text from a remote image URL
  ./ocr.sh -i "https://example.com/document.png"
EOF
}

die() { printf 'ocr.sh: %s\n' "$*" >&2; exit 1; }
need_arg() { (( $# >= 2 )) || die "option $1 requires a value (see --help)"; }
tsv_clean() { local s=${1//$'\t'/ }; s=${s//$'\r'/ }; printf '%s' "${s//$'\n'/ }"; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
IMG=""
PROMPT="Extract all text from this image accurately, preserving layout where possible."
OUT=""
RAW=0
URL=${ROTATOR_URL:-http://127.0.0.1:8099/v1/chat/completions}
LOG_FILE="$SCRIPT_DIR/logs/ocr.tsv"

while (( $# > 0 )); do
  case $1 in
    -h|--help)         usage; exit 0;;
    -i|--image)        need_arg "$@"; IMG=$2; shift 2;;
    -p|--prompt)       need_arg "$@"; PROMPT=$2; shift 2;;
    -o|--output-file)  need_arg "$@"; OUT=$2; shift 2;;
    --raw)             RAW=1; shift;;
    -u|--url)          need_arg "$@"; URL=$2; shift 2;;
    -l|--log-file)     need_arg "$@"; LOG_FILE=$2; shift 2;;
    --)                shift; break;;
    -*)                die "unknown option: $1 (see --help)";;
    *)
      [[ -z $IMG ]] || die "unexpected argument: $1 (see --help)"
      IMG=$1; shift;;
  esac
done

[[ -n $IMG ]] || { usage >&2; exit 1; }

tmp=$(mktemp)
body_file=$(mktemp)
img_file=$(mktemp)
trap 'rm -f "$tmp" "$body_file" "$img_file"' EXIT

if [[ $IMG == http://* || $IMG == https://* || $IMG == data:* ]]; then
  printf '%s' "$IMG" > "$img_file"
else
  [[ -f $IMG ]] || die "image file not found: $IMG"
  mime=$(file -b --mime-type "$IMG" 2>/dev/null || printf 'image/png')
  { printf 'data:%s;base64,' "$mime"; base64 -w0 "$IMG"; } > "$img_file"
fi

jq -nc --rawfile url "$img_file" --arg p "$PROMPT" '{
  model: "auto",
  model_type: "ocr",
  messages: [
    {
      role: "user",
      content: [
        { type: "image_url", image_url: { url: $url } },
        { type: "text", text: $p }
      ]
    }
  ]
}' > "$body_file"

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
    "$(date -Iseconds)" "$model" "$IMG" "${OUT:--}" "$(tsv_clean "$PROMPT")" >> "$LOG_FILE"
fi
