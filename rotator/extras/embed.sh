#!/usr/bin/env bash
# embed.sh — generate text embeddings via rotator-serve (POST /v1/embeddings).
set -euo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
Usage:
  embed.sh -t "text to embed" [options]
  embed.sh -f input.txt [options]
  embed.sh "text to embed" [options]

Generate text embeddings through rotator-serve (model_type: embedding).

Options:
  -t, --text TEXT           Text string to embed
  -f, --file FILE           Read text to embed from FILE (use - for stdin)
  -D, --dimensions INT      Optional output vector dimensions (e.g. 256, 512, 1024, 2048)
  -e, --encoding FORMAT     Optional encoding_format: float (default) or base64
      --raw                 Print the full JSON response instead of just the vector array
  -o, --output-file FILE    Write output to FILE instead of stdout
  -u, --url URL             Rotator embeddings endpoint (default: $ROTATOR_EMBED_URL or
                            http://127.0.0.1:8099/v1/embeddings)
  -l, --log-file FILE       TSV log file (default: extras/logs/embed.tsv; "" to disable)
  -h, --help                Show this help message and exit

Examples:
  # Embed a short string (prints JSON vector array)
  ./embed.sh -t "Bash is a great glue language"

  # Embed a file with 1024 dimensions and save full JSON response
  ./embed.sh -f notes.txt -D 1024 --raw -o notes.emb.json

  # Pipe text from stdin
  printf 'Hello world' | ./embed.sh -f -
EOF
}

die() { printf 'embed.sh: %s\n' "$*" >&2; exit 1; }
need_arg() { (( $# >= 2 )) || die "option $1 requires a value (see --help)"; }
tsv_clean() { local s=${1//$'\t'/ }; s=${s//$'\r'/ }; printf '%s' "${s//$'\n'/ }"; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TEXT=""
IN_FILE=""
DIMS=""
ENCODING=""
RAW=0
OUT=""
URL=${ROTATOR_EMBED_URL:-http://127.0.0.1:8099/v1/embeddings}
LOG_FILE="$SCRIPT_DIR/logs/embed.tsv"

while (( $# > 0 )); do
  case $1 in
    -h|--help)         usage; exit 0;;
    -t|--text)         need_arg "$@"; TEXT=$2; shift 2;;
    -f|--file)         need_arg "$@"; IN_FILE=$2; shift 2;;
    -D|--dimensions)   need_arg "$@"; DIMS=$2; shift 2;;
    -e|--encoding)     need_arg "$@"; ENCODING=$2; shift 2;;
    --raw)             RAW=1; shift;;
    -o|--output-file)  need_arg "$@"; OUT=$2; shift 2;;
    -u|--url)          need_arg "$@"; URL=$2; shift 2;;
    -l|--log-file)     need_arg "$@"; LOG_FILE=$2; shift 2;;
    --)                shift; break;;
    -*)                die "unknown option: $1 (see --help)";;
    *)
      [[ -z $TEXT ]] || die "unexpected argument: $1 (see --help)"
      TEXT=$1; shift;;
  esac
done

if [[ -n $IN_FILE ]]; then
  if [[ $IN_FILE == - ]]; then
    TEXT=$(cat; printf x); TEXT=${TEXT%x}
  else
    [[ -f $IN_FILE ]] || die "file not found: $IN_FILE"
    TEXT=$(cat "$IN_FILE"; printf x); TEXT=${TEXT%x}
  fi
fi

[[ -n $TEXT ]] || { usage >&2; exit 1; }
if [[ -n $DIMS && ! $DIMS =~ ^[1-9][0-9]*$ ]]; then
  die "--dimensions must be a positive integer, got: $DIMS"
fi
if [[ -n $ENCODING && $ENCODING != float && $ENCODING != base64 ]]; then
  die "--encoding must be 'float' or 'base64', got: $ENCODING"
fi

tmp=$(mktemp)
body_file=$(mktemp)
trap 'rm -f "$tmp" "$body_file"' EXIT

jq -nc --arg input "$TEXT" --arg dims "$DIMS" --arg enc "$ENCODING" '
  { model: "auto", model_type: "embedding", input: $input }
  + (if $dims != "" then { dimensions: ($dims | tonumber) } else {} end)
  + (if $enc  != "" then { encoding_format: $enc } else {} end)
' > "$body_file"

status=$(curl -sS --max-time 120 -o "$tmp" -w '%{http_code}' \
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
  result=$(jq -c '.data[0].embedding // empty' "$tmp")
  [[ -n $result ]] || die "unexpected response (no .data[0].embedding): $(cat "$tmp")"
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
    "$(date -Iseconds)" "$model" "${DIMS:--}" "${OUT:--}" "$(tsv_clean "$TEXT")" >> "$LOG_FILE"
fi
