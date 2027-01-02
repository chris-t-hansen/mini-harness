#!/usr/bin/env bash
# transcribe.sh — transcribe audio via rotator-serve (default model_type: multimodal).
set -euo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
Usage:
  transcribe.sh -a clip.mp3 [options]
  transcribe.sh -a "https://example.com/clip.wav" [options]

Transcribe speech from an audio file or URL through rotator-serve.
Defaults to model_type: multimodal (qwen-omni models, which support input_audio
on /v1/chat/completions; dedicated ASR models use a different DashScope endpoint).

Options:
  -a, --audio FILE|URL      Audio file or https:// URL to transcribe (required)
  -f, --format FMT          Audio format: mp3, wav, ogg, flac, m4a (auto-detected)
  -t, --type TYPE           model_type to route to (default: multimodal)
  -p, --prompt TEXT         Custom instruction (default: verbatim transcript only)
  -o, --output-file FILE    Write transcript to FILE instead of stdout
      --raw                 Print the full JSON response instead of just text
  -u, --url URL             Rotator endpoint (default: $ROTATOR_URL or
                            http://127.0.0.1:8099/v1/chat/completions)
  -l, --log-file FILE       TSV log file (default: extras/logs/transcribe.tsv; "" to disable)
  -h, --help                Show this help message and exit

Examples:
  # Transcribe a local MP3 clip
  ./transcribe.sh -a voice-note.mp3

  # Transcribe from a URL and save to a text file
  ./transcribe.sh -a "https://example.com/meeting.wav" -o transcript.txt

  # Summarize instead of verbatim transcription
  ./transcribe.sh -a podcast.mp3 -p "Summarize the key points in 3 bullets."
EOF
}

die() { printf 'transcribe.sh: %s\n' "$*" >&2; exit 1; }
need_arg() { (( $# >= 2 )) || die "option $1 requires a value (see --help)"; }
tsv_clean() { local s=${1//$'\t'/ }; s=${s//$'\r'/ }; printf '%s' "${s//$'\n'/ }"; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
AUDIO=""
FMT=""
TYPE="multimodal"
PROMPT="Transcribe the spoken audio verbatim. Output only the transcript, nothing else."
OUT=""
RAW=0
URL=${ROTATOR_URL:-http://127.0.0.1:8099/v1/chat/completions}
LOG_FILE="$SCRIPT_DIR/logs/transcribe.tsv"

while (( $# > 0 )); do
  case $1 in
    -h|--help)         usage; exit 0;;
    -a|--audio)        need_arg "$@"; AUDIO=$2; shift 2;;
    -f|--format)       need_arg "$@"; FMT=$2; shift 2;;
    -t|--type)         need_arg "$@"; TYPE=$2; shift 2;;
    -p|--prompt)       need_arg "$@"; PROMPT=$2; shift 2;;
    -o|--output-file)  need_arg "$@"; OUT=$2; shift 2;;
    --raw)             RAW=1; shift;;
    -u|--url)          need_arg "$@"; URL=$2; shift 2;;
    -l|--log-file)     need_arg "$@"; LOG_FILE=$2; shift 2;;
    --)                shift; break;;
    -*)                die "unknown option: $1 (see --help)";;
    *)
      [[ -z $AUDIO ]] || die "unexpected argument: $1 (see --help)"
      AUDIO=$1; shift;;
  esac
done

[[ -n $AUDIO ]] || { usage >&2; exit 1; }

if [[ -z $FMT ]]; then
  ext=${AUDIO%%\?*}
  ext=${ext##*.}
  ext=${ext,,}
  case $ext in
    mp3|wav|ogg|flac|m4a|aac|opus|webm) FMT=$ext;;
    *) FMT=mp3;;
  esac
fi

tmp=$(mktemp)
body_file=$(mktemp)
audio_file=$(mktemp)
trap 'rm -f "$tmp" "$body_file" "$audio_file"' EXIT

if [[ $AUDIO == http://* || $AUDIO == https://* || $AUDIO == data:* ]]; then
  printf '%s' "$AUDIO" > "$audio_file"
else
  [[ -f $AUDIO ]] || die "audio file not found: $AUDIO"
  case $FMT in
    mp3)  mime=audio/mpeg;;
    wav)  mime=audio/wav;;
    ogg)  mime=audio/ogg;;
    flac) mime=audio/flac;;
    m4a)  mime=audio/mp4;;
    *)    mime=$(file -b --mime-type "$AUDIO" 2>/dev/null || printf 'audio/mpeg');;
  esac
  { printf 'data:%s;base64,' "$mime"; base64 -w0 "$AUDIO"; } > "$audio_file"
fi

jq -nc --rawfile data "$audio_file" --arg fmt "$FMT" --arg type "$TYPE" --arg p "$PROMPT" '{
  model: "auto",
  model_type: $type,
  messages: [
    {
      role: "user",
      content: [
        { type: "input_audio", input_audio: { data: $data, format: $fmt } },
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
    "$(date -Iseconds)" "$model" "$AUDIO" "${OUT:--}" "$(tsv_clean "${PROMPT:--}")" >> "$LOG_FILE"
fi
