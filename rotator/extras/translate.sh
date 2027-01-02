#!/usr/bin/env bash
# translate.sh — translate text via rotator-serve (model_type: translation).
set -euo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
Usage:
  translate.sh -t "text" --to English [options]
  translate.sh -f input.txt --to Spanish [options]
  echo "Bonjour" | translate.sh --to English

Translate text through rotator-serve (model_type: translation, Qwen-MT models).
Reads from stdin automatically when piped and neither -t nor -f is given.

Options:
  -t, --text TEXT           Text to translate
  -f, --file FILE           Read text to translate from FILE (use - for stdin)
      --from LANG           Source language (default: auto)
      --to LANG             Target language (required, e.g. English, Spanish, Japanese)
      --domain TEXT         Optional domain/style hint (e.g. "software engineering")
  -o, --output-file FILE    Write translation to FILE instead of stdout
      --raw                 Print the full JSON response instead of just text
  -u, --url URL             Rotator endpoint (default: $ROTATOR_URL or
                            http://127.0.0.1:8099/v1/chat/completions)
  -l, --log-file FILE       TSV log file (default: extras/logs/translate.tsv; "" to disable)
  -h, --help                Show this help message and exit

Examples:
  # Auto-detect source language and translate to English
  ./translate.sh -t "Bonjour tout le monde!" --to English

  # Translate a document to Japanese with a technical domain hint
  ./translate.sh -f README.md --from English --to Japanese --domain "software documentation" -o README.ja.md

  # Pipe directly from transcribe.sh or stdin
  ./transcribe.sh -a welcome.mp3 | ./translate.sh --to English
EOF
}

die() { printf 'translate.sh: %s\n' "$*" >&2; exit 1; }
need_arg() { (( $# >= 2 )) || die "option $1 requires a value (see --help)"; }
tsv_clean() { local s=${1//$'\t'/ }; s=${s//$'\r'/ }; printf '%s' "${s//$'\n'/ }"; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TEXT=""
IN_FILE=""
FROM="auto"
TO=""
DOMAIN=""
OUT=""
RAW=0
URL=${ROTATOR_URL:-http://127.0.0.1:8099/v1/chat/completions}
LOG_FILE="$SCRIPT_DIR/logs/translate.tsv"

while (( $# > 0 )); do
  case $1 in
    -h|--help)         usage; exit 0;;
    -t|--text)         need_arg "$@"; TEXT=$2; shift 2;;
    -f|--file)         need_arg "$@"; IN_FILE=$2; shift 2;;
    --from)            need_arg "$@"; FROM=$2; shift 2;;
    --to)              need_arg "$@"; TO=$2; shift 2;;
    --domain)          need_arg "$@"; DOMAIN=$2; shift 2;;
    -o|--output-file)  need_arg "$@"; OUT=$2; shift 2;;
    --raw)             RAW=1; shift;;
    -u|--url)          need_arg "$@"; URL=$2; shift 2;;
    -l|--log-file)     need_arg "$@"; LOG_FILE=$2; shift 2;;
    --)                shift; break;;
    -*)                die "unknown option: $1 (see --help)";;
    *)
      [[ -z $TEXT ]] || die "unexpected argument: $1 (see --help)"
      TEXT=$1; shift;;
  esac
done

if [[ -z $TEXT && -z $IN_FILE && ! -t 0 ]]; then
  IN_FILE=-
fi

if [[ -n $IN_FILE ]]; then
  if [[ $IN_FILE == - ]]; then
    TEXT=$(cat; printf x); TEXT=${TEXT%x}
  else
    [[ -f $IN_FILE ]] || die "file not found: $IN_FILE"
    TEXT=$(cat "$IN_FILE"; printf x); TEXT=${TEXT%x}
  fi
fi

[[ -n $TEXT && -n $TO ]] || { usage >&2; exit 1; }

tmp=$(mktemp)
body_file=$(mktemp)
trap 'rm -f "$tmp" "$body_file"' EXIT

jq -nc --arg text "$TEXT" --arg from "$FROM" --arg to "$TO" --arg dom "$DOMAIN" '{
  model: "auto",
  model_type: "translation",
  messages: [ { role: "user", content: $text } ],
  translation_options: (
    { source_lang: $from, target_lang: $to }
    + (if $dom != "" then { domains: $dom } else {} end)
  )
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
  printf '%s\t%s\t%s->%s\t%s\t%s\n' \
    "$(date -Iseconds)" "$model" "$FROM" "$TO" "${OUT:--}" "$(tsv_clean "$TEXT")" >> "$LOG_FILE"
fi
