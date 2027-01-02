#!/usr/bin/env bash
# gen-image.sh — generate images via rotator-serve and save them to disk.
set -euo pipefail
IFS=$'\n\t'

usage() {
  cat <<'EOF'
Usage:
  gen-image.sh -d "description" [options]
  gen-image.sh "description" [options]

Generate an image through rotator-serve (model_type: image) and save it to disk.

Options:
  -d, --photo-description TEXT   Prompt describing the image to generate (required)
  -o, --output-file FILE         Output path (default: image-YYYYMMDD-HHMMSS.png)
                                 When --count > 1, saves as <name>-1.<ext>, <name>-2.<ext>, ...
  -s, --size W*H                 Resolution in width*height format (e.g. 1024*1024,
                                 1536*1024, 2048*2048, 2688*1536, 1536*2688)
  -n, --negative-prompt TEXT     Elements/styles to avoid (up to 500 chars)
  -r, --seed INT                 Random seed (0..2147483647) for reproducible output
  -c, --count INT                Number of images to generate (default: 1)
  -i, --input-image FILE|URL     Reference image for image-to-image editing
                                 (local file is base64-encoded automatically)
      --extend                   Enable Qwen prompt expansion (default on server)
      --no-extend                Disable prompt expansion (follow prompt literally)
      --watermark                Add a watermark to the generated image
      --no-watermark             Omit watermark (default on server)
  -u, --url URL                  Rotator endpoint (default: $ROTATOR_URL or
                                 http://127.0.0.1:8099/v1/chat/completions)
  -l, --log-file FILE            TSV log file (default: extras/logs/images.tsv; "" to disable)
  -h, --help                     Show this help message and exit

Examples:
  # Basic image generation
  ./gen-image.sh -d "A cartoon of diverse people high-fiving" -o high-five.png

  # Landscape aspect ratio with negative prompt and literal prompt adherence
  ./gen-image.sh \
    -d "Flat vector cartoon of a cozy coffee shop, warm lighting" \
    -o cafe.png \
    -s "1536*1024" \
    -n "photorealistic, blurry, extra limbs, distorted text" \
    --no-extend

  # Reproducible generation with a fixed seed and no watermark
  ./gen-image.sh \
    --photo-description "Watercolor mountain lake at sunrise" \
    --output-file lake.png \
    --size "2048*2048" \
    --seed 42 \
    --no-watermark

  # Generate 2 variations (saves poster-1.png and poster-2.png)
  ./gen-image.sh -d "Retro sci-fi travel poster for Mars" -o poster.png -c 2

  # Edit an existing image
  ./gen-image.sh -i high-five.png -d "Turn this photo into a 1990s comic book panel" -o comic.png
EOF
}

die() { printf 'gen-image.sh: %s\n' "$*" >&2; exit 1; }
need_arg() { (( $# >= 2 )) || die "option $1 requires a value (see --help)"; }
tsv_clean() { local s=${1//$'\t'/ }; s=${s//$'\r'/ }; printf '%s' "${s//$'\n'/ }"; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROMPT=""
OUT=""
SIZE=""
NEG=""
SEED=""
COUNT=""
INPUT_IMG=""
EXTEND=""      # "" | true | false
WATERMARK=""   # "" | true | false
URL=${ROTATOR_URL:-http://127.0.0.1:8099/v1/chat/completions}
LOG_FILE="$SCRIPT_DIR/logs/images.tsv"

while (( $# > 0 )); do
  case $1 in
    -h|--help)               usage; exit 0;;
    -d|--photo-description)  need_arg "$@"; PROMPT=$2; shift 2;;
    -o|--output-file)        need_arg "$@"; OUT=$2; shift 2;;
    -s|--size)               need_arg "$@"; SIZE=$2; shift 2;;
    -n|--negative-prompt)    need_arg "$@"; NEG=$2; shift 2;;
    -r|--seed)               need_arg "$@"; SEED=$2; shift 2;;
    -c|--count)              need_arg "$@"; COUNT=$2; shift 2;;
    -i|--input-image)        need_arg "$@"; INPUT_IMG=$2; shift 2;;
    --extend)                EXTEND=true; shift;;
    --no-extend)             EXTEND=false; shift;;
    --watermark)             WATERMARK=true; shift;;
    --no-watermark)          WATERMARK=false; shift;;
    -u|--url)                need_arg "$@"; URL=$2; shift 2;;
    -l|--log-file)           need_arg "$@"; LOG_FILE=$2; shift 2;;
    --)                      shift; break;;
    -*)                      die "unknown option: $1 (see --help)";;
    *)
      if [[ -z $PROMPT ]]; then PROMPT=$1; shift
      elif [[ -z $OUT ]]; then OUT=$1; shift
      else die "unexpected argument: $1 (see --help)"; fi
      ;;
  esac
done

[[ -n $PROMPT ]] || { usage >&2; exit 1; }
[[ -n $OUT ]] || OUT="image-$(date +%Y%m%d-%H%M%S).png"

if [[ -n $SIZE && ! $SIZE =~ ^[0-9]+\*[0-9]+$ ]]; then
  die "--size must be in width*height format (e.g. 1536*1024), got: $SIZE"
fi
if [[ -n $SEED && ! $SEED =~ ^[0-9]+$ ]]; then
  die "--seed must be a non-negative integer, got: $SEED"
fi
if [[ -n $COUNT && ( ! $COUNT =~ ^[1-9][0-9]*$ ) ]]; then
  die "--count must be a positive integer, got: $COUNT"
fi

tmp=$(mktemp)
body_file=$(mktemp)
content_file=$(mktemp)
img_file=$(mktemp)
trap 'rm -f "$tmp" "$body_file" "$content_file" "$img_file"' EXIT

# Build content array (optional input image + text prompt)
jq -nc --arg p "$PROMPT" '[{ type: "text", text: $p }]' > "$content_file"
if [[ -n $INPUT_IMG ]]; then
  if [[ $INPUT_IMG == http://* || $INPUT_IMG == https://* || $INPUT_IMG == data:* ]]; then
    printf '%s' "$INPUT_IMG" > "$img_file"
  else
    [[ -f $INPUT_IMG ]] || die "--input-image file not found: $INPUT_IMG"
    mime=$(file -b --mime-type "$INPUT_IMG" 2>/dev/null || printf 'image/png')
    { printf 'data:%s;base64,' "$mime"; base64 -w0 "$INPUT_IMG"; } > "$img_file"
  fi
  jq -c --rawfile img "$img_file" '[{ image: $img }] + .' "$content_file" > "$body_file"
  mv "$body_file" "$content_file"
fi

# Build optional parameters object
params_json='{}'
[[ -z $SIZE ]]      || params_json=$(jq -nc --argjson o "$params_json" --arg v "$SIZE" '$o + {size: $v}')
[[ -z $NEG ]]       || params_json=$(jq -nc --argjson o "$params_json" --arg v "$NEG" '$o + {negative_prompt: $v}')
[[ -z $SEED ]]      || params_json=$(jq -nc --argjson o "$params_json" --argjson v "$SEED" '$o + {seed: $v}')
[[ -z $COUNT ]]     || params_json=$(jq -nc --argjson o "$params_json" --argjson v "$COUNT" '$o + {n: $v}')
[[ -z $EXTEND ]]    || params_json=$(jq -nc --argjson o "$params_json" --argjson v "$EXTEND" '$o + {prompt_extend: $v}')
[[ -z $WATERMARK ]] || params_json=$(jq -nc --argjson o "$params_json" --argjson v "$WATERMARK" '$o + {watermark: $v}')

jq -c --argjson params "$params_json" '
  {
    model: "auto",
    model_type: "image",
    messages: [ { role: "user", content: . } ]
  } + (if ($params | length) > 0 then { parameters: $params } else {} end)
' "$content_file" > "$body_file"

status=$(curl -sS --max-time 180 -o "$tmp" -w '%{http_code}' \
  -H 'Content-Type: application/json' \
  -d @"$body_file" \
  "$URL")

if [[ $status != 200 ]]; then
  printf 'HTTP %s:\n%s\n' "$status" "$(cat "$tmp")" >&2
  exit 1
fi

# Extract all image URLs or base64 data URIs from the response
mapfile -t imgs < <(jq -r '
  [ .. | objects | (.image? // .image_url?.url? // .url? // .b64_json? // empty) | select(type == "string") ]
  | unique[]
' "$tmp")

# Fallback: URLs embedded in a text content string
if (( ${#imgs[@]} == 0 )); then
  mapfile -t imgs < <(grep -Eo 'https://[^"'\'' )>]+' "$tmp" | awk '!seen[$0]++' || true)
fi

if (( ${#imgs[@]} == 0 )); then
  printf 'Could not find image URL/data in response:\n%s\n' "$(cat "$tmp")" >&2
  exit 1
fi

save_one() { # $1 = url/b64, $2 = dest path
  local src=$1 dest=$2
  if [[ $src == data:image/*\;base64,* ]]; then
    printf '%s' "${src#*,}" | base64 -d > "$dest"
  elif [[ $src == http* ]]; then
    curl -sS -L -o "$dest" "$src"
  else
    printf '%s' "$src" | base64 -d > "$dest"
  fi
  printf 'Saved %s (%s)\n' "$dest" "$(file -b "$dest" 2>/dev/null || wc -c < "$dest")"
}

model=$(jq -r '.model // "unknown"' "$tmp")
saved=()

if (( ${#imgs[@]} == 1 )); then
  save_one "${imgs[0]}" "$OUT"
  saved+=("$OUT")
else
  base=${OUT%.*}
  ext=${OUT##*.}
  [[ $base != "$OUT" ]] || ext="png"
  idx=1
  for src in "${imgs[@]}"; do
    dest="${base}-${idx}.${ext}"
    save_one "$src" "$dest"
    saved+=("$dest")
    idx=$((idx + 1))
  done
fi

if [[ -n $LOG_FILE ]]; then
  mkdir -p -- "$(dirname -- "$LOG_FILE")"
  for f in "${saved[@]}"; do
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$(date -Iseconds)" "$f" "$model" "${SIZE:--}" "${SEED:--}" "$(tsv_clean "$PROMPT")" >> "$LOG_FILE"
  done
fi
