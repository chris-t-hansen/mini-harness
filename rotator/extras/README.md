# `rotator/extras/` — Standalone CLI Companion Scripts

Zero-dependency bash CLI tools that talk directly to `rotator-serve`
(`http://127.0.0.1:8099/v1`). No `mini-harness` installation is required —
just `bash`, `curl`, `jq`, and a running `rotator-serve`.

## Scripts

| Script | Default `model_type` | Endpoint | Purpose |
|---|---|---|---|
| `chat.sh` | `text` (`-t code`, `-t roleplay`, ...) | `POST /v1/chat/completions` | One-off CLI chat (`sgpt`-style) with `--system` persona, `--temp`, `--max-tokens`, and stdin piping |
| `gen-image.sh` | `image` | `POST /v1/chat/completions` | Generate or edit images (`--size`, `--negative-prompt`, `--seed`, `--count`, `--input-image`) and save PNGs to disk |
| `embed.sh` | `embedding` | `POST /v1/embeddings` | Generate text embedding vectors (`--dimensions`, `--encoding`) |
| `ocr.sh` | `ocr` | `POST /v1/chat/completions` | Extract text or tables from a local image or URL |
| `vision.sh` | `multimodal` | `POST /v1/chat/completions` | Ask questions about one or more images (repeatable `-i`) |
| `translate.sh` | `translation` | `POST /v1/chat/completions` | Translate text, files, or piped stdin with `--from`, `--to`, and optional `--domain` |
| `transcribe.sh` | `multimodal` | `POST /v1/chat/completions` | Transcribe speech from a local audio file or URL (`qwen-omni`; auto-detects format) |

Run any script with `-h` or `--help` for its full option list and examples.

## Common flags

- `-h, --help` — show usage and examples
- `-o, --output-file FILE` — write output to a file instead of stdout (for `gen-image.sh`, defaults to `image-YYYYMMDD-HHMMSS.png`)
- `-u, --url URL` — override the rotator URL (`ROTATOR_URL` / `ROTATOR_EMBED_URL`)
- `-l, --log-file FILE` — override the TSV log path (pass `-l ""` to disable logging)
- `--raw` — print the full raw JSON response (all text/embedding scripts)

## Logging

Every script appends a tab-separated row (timestamp, model, parameters/input, output) to
`rotator/extras/logs/<name>.tsv` by default. The `logs/` directory is created
automatically on first run and ignored by `rotator/.gitignore`.

## Quick examples

```bash
# One-off coding or roleplay chat
./chat.sh -t code "Write a bash one-liner to find the 10 largest files"
./chat.sh -t roleplay -s "You are the Crypt-Keeper." -p "Give me dinner tips."

# Generate an image
./gen-image.sh -d "Flat vector cartoon of diverse people high-fiving" -o high-five.png -s "1536*1024"

# OCR a receipt or whiteboard
./ocr.sh -i receipt.jpg -p "Extract as Markdown."

# Inspect or compare images
./vision.sh -i before.png -i after.png -p "What changed?"

# Generate a 1024-dim embedding vector
./embed.sh -t "Bash is a great glue language" -D 1024

# Pipe audio transcription straight into translation
./transcribe.sh -a welcome.mp3 | ./translate.sh --to English
```
