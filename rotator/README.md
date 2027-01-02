# Qwen Free Model Rotator

An optional extension for mini-harness. It runs a small local OpenAI-compatible
endpoint that forwards chat requests to the Qwen Cloud Pay-As-You-Go API and
uses only the free-tier models you list. When Qwen says a model's free quota is
used up, the rotator marks that model in its own SQLite database and retries
on the next model, so your session keeps going.

Everything lives in this directory. If you don't need it, ignore it: no other
file in mini-harness depends on it.

## How it works

```
mini-harness  ->  rotator-serve (127.0.0.1:8099)  ->  Qwen API
   profile           socat + rotator-handle              compatible-mode/v1
                           |
                      rotator.db  (model list, exhausted flags, expiry dates)
```

For each `POST /v1/chat/completions` request the rotator:

1. Reads `model_type` from the request body (default `text`).
2. Picks the highest-priority model of that type that is not exhausted and not
   expired.
3. Replaces the `model` field, removes `model_type`, and forwards the request
   with your Qwen key.
4. If Qwen answers with an HTTP 4xx error containing "The free quota has been
   exhausted", it marks that model exhausted, appends a `continue` user message,
   and tries the next model. The error never reaches mini-harness.
5. Any other answer (success or error) is passed back unchanged.

An exhausted flag is permanent. The rotator never clears one on its own.

## Requirements

`bash`, `curl`, `jq`, `sqlite3`, and `socat` (the listener). Python 3 is only
needed to run the offline tests.

## Setup

**1. Add your Qwen API key.** The key lives only in the rotator's own file,
never in the main `.env`:

```bash
cp rotator/rotator.env.example rotator/rotator.env
# edit rotator/rotator.env and set QWEN_API_KEY=sk-...
```

**2. Create the database.** Either start from the example (three sample models):

```bash
cp rotator/rotator.example.db rotator/rotator.db
```

or skip this step and `rotator-serve` creates an empty database on first run.

**3. Load your model list.** Edit a text file (see `models.example.txt`), then:

```bash
rotator/rotator-models import mymodels.txt
rotator/rotator-models list
```

**4. Start the rotator:**

```bash
rotator/rotator-serve
```

It binds to 127.0.0.1 only. Keep it running in a terminal or under `tmux`.

**5. Add a profile to the main `.env`:**

```bash
BASE_URL_QWENFREE=http://127.0.0.1:8099/v1
API_KEY_QWENFREE=unused
MODEL_QWENFREE=auto
TIMEOUT_QWENFREE=180
CONTEXT_LIMIT_QWENFREE=32768
#EXTRA_QWENFREE={"model_type":"code"}
```

`API_KEY_QWENFREE` is ignored; the rotator uses the key from `rotator.env`.
`TIMEOUT_QWENFREE` must be larger than `ROTATOR_TIMEOUT`. Uncomment `EXTRA_QWENFREE`
to request a different model type (`text` is the default). Then use it like any
profile: `./mini-harness --profile qwenfree "hello"` or `/profile qwenfree` in the REPL.

## The model list file

One model per line, highest priority first. Blank lines and `#` comments are
ignored.

```
# model_id            model_type   [expiry_date]
qwen3-coder-flash     code
qwen3-max             text         2026-12-31
qwen3-vl-plus         multimodal
```

- **Types:** `text`, `code`, `image`, `video`, `multimodal`, `audio`, `decision`, `embedding`, `ocr`, `roleplay`, `text-to-speech`, `translation`.
- **Expiry date (optional):** `YYYY-MM-DD`, UTC. The model works through the end
  of that day and is skipped afterwards. It stays in the database and is hidden
  from `GET /v1/models`.
- **Ids** may contain letters, digits, and `. _ : / -`.

## Commands

| Command | What it does |
|---|---|
| `rotator-models import FILE` | Load a list. Priority follows line order. Updates existing ids, adds new ones, keeps exhausted flags. A line without a date clears that model's expiry. All-or-nothing: a bad line rejects the whole import and names the line number. |
| `rotator-models add ID TYPE [DATE]` | Add or update one model at the end of the list. Leaves an existing expiry alone unless you pass a date. |
| `rotator-models list` | Show priority, id, type, expiry, and exhausted time, in priority order. |
| `rotator-models reset [ID]` | Clear the exhausted flag of one model, or all models. A "just in case" escape hatch. |
| `rotator-serve` | Start the listener. Refuses to start without `QWEN_API_KEY`. |

The importer never deletes models. To remove one:
`sqlite3 rotator/rotator.db "DELETE FROM models WHERE model_id='...'"`.

## Database schema (`rotator/rotator.db`)

Defined in `rotator/schema.sql` (SQLite, WAL mode):

```sql
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS models (
  id           INTEGER PRIMARY KEY,
  model_id     TEXT NOT NULL UNIQUE,
  model_type   TEXT NOT NULL CHECK (model_type IN
                 ('text','code','image','video','multimodal','audio',
                  'decision','embedding','ocr','roleplay','text-to-speech','translation')),
  priority     INTEGER NOT NULL,
  exhausted    INTEGER NOT NULL DEFAULT 0,
  exhausted_at TEXT,
  expires_on   TEXT          -- YYYY-MM-DD (UTC) or NULL = never expires
);
CREATE INDEX IF NOT EXISTS idx_models_pick ON models(model_type, exhausted, priority);
```

| Column | Type | Meaning |
|---|---|---|
| `id` | `INTEGER PRIMARY KEY` | Auto-increment row id (tie-breaker after `priority`) |
| `model_id` | `TEXT NOT NULL UNIQUE` | Upstream model identifier sent in `POST /v1/chat/completions` |
| `model_type` | `TEXT NOT NULL` | Routing bucket; constrained by `CHECK` to the 12 supported types |
| `priority` | `INTEGER NOT NULL` | Selection order within a `model_type` (lower number is picked first) |
| `exhausted` | `INTEGER NOT NULL` | `0` = usable, `1` = permanently skipped after a `4xx` quota error until `rotator-models reset` |
| `exhausted_at` | `TEXT` | UTC timestamp (`datetime('now')`) when `exhausted` was set to `1`, or `NULL` |
| `expires_on` | `TEXT` | Optional UTC date (`YYYY-MM-DD`). Usable through the end of that day; skipped afterwards without modifying `exhausted` |

Existing databases with an older schema (missing `expires_on` or an older `CHECK` constraint) are migrated automatically in place by `rot_db_init` on first use.

## Settings (`rotator/rotator.env`)

| Variable | Default | Meaning |
|---|---|---|
| `QWEN_API_KEY` | none, required | Upstream bearer token |
| `ROTATOR_UPSTREAM` | `https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1` | Upstream base URL |
| `ROTATOR_PORT` | `8099` | Listen port on 127.0.0.1 |
| `ROTATOR_DB` | `rotator/rotator.db` | Database path |
| `ROTATOR_CONTINUE` | `continue` | Text of the message sent after a rotation |
| `ROTATOR_TIMEOUT` | `120` | Upstream request timeout, seconds |
| `ROTATOR_LOG` | `rotator/rotator.log` | Log file (also printed to stderr) |

Variables exported in your shell override the file.

## Responses and errors

| Situation | Response |
|---|---|
| Normal answer, or any non-quota upstream error | Passed through unchanged |
| Invalid JSON, invalid `model_type`, or `stream: true` | 400 |
| No usable model of the requested type | 429 `all_exhausted` ("exhausted", or "have expired" when only expired models remain) |
| Qwen cannot be reached | 502 |
| Unknown route | 404 |

`GET /v1/models` lists the non-expired model ids in priority order, so
`/models` in mini-harness works against it.

## Limits

- No streaming. Leave `STREAM_QWENFREE` unset in your profile.
- The 429 for "all exhausted" makes mini-harness retry up to three times. The
  answer comes from the database, so those retries cost nothing upstream.
- `rotator.db` is a plain SQLite file. If the schema changes in a future
  release, regenerate `rotator.example.db` with `rotator-models import`.

## Files

| Path | Purpose |
|---|---|
| `rotator-serve` | Starts the `socat` listener |
| `rotator-handle` | Handles one connection: HTTP parsing, routing, the rotation loop |
| `rotator-models` | Model list CLI |
| `lib/rotator.sh` | Shared helpers: config, SQL, selection, request rewrite |
| `schema.sql` | Database schema |
| `models.example.txt` | Example model list |
| `rotator.example.db` | Ready-made database to copy to `rotator.db` |
| `rotator.env.example` | Settings template |
| `extras/` | Standalone companion scripts (`chat.sh`, `gen-image.sh`, `embed.sh`, `ocr.sh`, `vision.sh`, `translate.sh`, `transcribe.sh`) |
| `tests/` | Offline test suite and a mock Qwen server |

## Extras

`rotator/extras/` contains standalone CLI companion scripts routed through
`rotator-serve` (`POST /v1/chat/completions` and `POST /v1/embeddings`) — no
`mini-harness` required. Every script supports `-h` / `--help` with full options
and examples, and appends a TSV log row to `rotator/extras/logs/<name>.tsv` by
default (gitignored; override with `-l / --log-file FILE` or `-l ""` to disable):

| Script | `model_type` | Purpose |
|---|---|---|
| `extras/chat.sh` | `text`, `code`, `roleplay`, ... | One-off CLI chat (`sgpt`-style) with `--type`, `--system` persona, `--temp`, and stdin piping |
| `extras/gen-image.sh` | `image` | Generate or edit images and save PNGs to disk |
| `extras/embed.sh` | `embedding` | Generate text embedding vectors via `POST /v1/embeddings` |
| `extras/ocr.sh` | `ocr` | Extract text/tables from a local image or URL |
| `extras/vision.sh` | `multimodal` | Ask questions about one or more images (repeatable `-i`) |
| `extras/translate.sh` | `translation` | Translate text/files with `--from`, `--to`, and optional `--domain` |
| `extras/transcribe.sh` | `multimodal` | Transcribe speech from an audio file or URL (`qwen-omni`, `-t` to override) |

```bash
./rotator/extras/chat.sh -t code "Write a bash one-liner to find the 10 largest files"
./rotator/extras/chat.sh -t roleplay -s "You are the Crypt-Keeper." -p "Give me dinner tips."
./rotator/extras/gen-image.sh -d "A cartoon of diverse people high-fiving" -o high-five.png
./rotator/extras/embed.sh -t "Hello world" -D 1024
./rotator/extras/ocr.sh -i receipt.png
./rotator/extras/vision.sh -i before.png -i after.png -p "What changed?"
./rotator/extras/translate.sh -t "Bonjour tout le monde!" --to English
./rotator/extras/transcribe.sh -a voice-note.mp3
```

## Tests

Offline, no tokens spent:

```bash
bash rotator/tests/rotator_tests.sh          # ROT_SEED=123 to reproduce a run
```

The property tests print their random seed. Set `ROT_SEED` to replay a failure.

## Git

`rotator.env`, `rotator.db*`, and `rotator.log` are ignored by `rotator/.gitignore`.
`rotator.example.db` and `rotator.env.example` are meant to be committed.
