# Design Document

## Overview

The Qwen Free Model Rotator is a small local HTTP proxy that sits between mini-harness and the Qwen Cloud OpenAI-compatible API. mini-harness treats it as one more provider profile. For each chat request the proxy picks the highest-priority free model of the requested type that is not marked exhausted, forwards the request, and passes the answer back. When Qwen answers with the "free quota has been exhausted" error, the proxy marks that model in its own SQLite database, retries on the next model with a trailing `continue` user message, and hides the error from the client.

Key decisions:

1. **Separate process, standard profile.** The rotator runs as its own listener, so mini-harness needs no code change. The user adds a profile whose `BASE_URL` is `http://127.0.0.1:8099/v1`. This satisfies Requirements 6.1 and 6.4.
2. **Listener is `socat` plus a handler script.** `socat TCP-LISTEN:...,fork EXEC:rotator-handle` gives one handler process per connection, with the request on stdin and the response on stdout. This keeps the server pure bash with no HTTP library. `socat` is the only dependency beyond curl, jq, and sqlite3, and it is already installed on the dev machine. The handler is plain bash, so tests can also pipe a raw request into it without any socket.
3. **State lives only in SQLite.** The handler reads the Rotator_DB on every request, so a restart loses nothing (Requirement 3.5). This mirrors locked decision 1 of the harness.
4. **Non-streaming only.** The harness default is `stream:false`. A request with `stream:true` gets HTTP 400 (Requirement 6.6). Streaming would need the rotator to parse SSE mid-flight, which breaks the 200-line budget.
5. **Quota detection looks at errors only.** A response counts as quota exhaustion only when its status is 4xx and its body contains the phrase `The free quota has been exhausted`. A successful completion that happens to quote the phrase cannot flip a flag.
6. **No edits to existing files.** The rotator touches nothing outside `rotator/` (apart from this spec): code, tests, the mock, the DB, and the private env file all live there, so users who do not need it are unaffected. A `rotator/.gitignore` keeps the DB and the private env file out of git, so the root `.gitignore` and `.env.example` stay untouched (Requirements 1.4, 6.2).
7. **Rotation is per request, bounded.** One request tries at most as many models as there are rows. The `continue` message is added once, on the first rotation, not once per rotation.

## Architecture

```mermaid
flowchart LR
  H[mini-harness<br/>profile QWENFREE] -->|POST /v1/chat/completions| S[socat listener<br/>rotator-serve]
  S -->|one process per connection| R[rotator-handle]
  R <-->|select / mark| D[(rotator.db)]
  R -->|rewritten request + Bearer key| Q[Qwen API<br/>ap-southeast-1 compatible-mode/v1]
  Q -->|200 or 403 quota error| R
  R -->|passthrough or all-exhausted error| H
  M[rotator-models CLI<br/>import / list / reset / add] --> D
```

Request flow inside `rotator-handle`:

```mermaid
flowchart TD
  A[parse request line, headers, body] --> B{route}
  B -->|GET /v1/models| C[list ids from DB]
  B -->|POST /v1/chat/completions| D{stream true?}
  D -->|yes| E[400 streaming unsupported]
  D -->|no| F{model_type valid?}
  F -->|no| G[400 names valid types]
  F -->|yes| H[select top unexhausted of type]
  H -->|none| I[error: all free models exhausted]
  H -->|id| J[rewrite body, curl upstream]
  J -->|curl failed| K[502]
  J -->|4xx with quota phrase| L[mark exhausted, set cont=1, tries+1]
  L -->|tries less than row count| H
  L -->|tries at limit| I
  J -->|anything else| M[return status and body unchanged]
```

## Components and Interfaces

New files (all under the workspace, none modify existing code):

| File | Purpose | Approx. lines |
|---|---|---|
| `rotator/lib/rotator.sh` | Sourced helpers: config, DB access, selection, rewrite, quota check | 120 |
| `rotator/rotator-handle` | One connection: HTTP parse, routing, rotation loop, response writer | 130 |
| `rotator/rotator-serve` | Config check, DB init, `exec socat` | 30 |
| `rotator/rotator-models` | CLI: `import`, `list`, `add`, `reset` | 100 |
| `rotator/schema.sql` | Table definition | 15 |
| `rotator/models.example.txt` | Example Model_List | 15 |
| `rotator/rotator.env.example` | Settings and the example mini-harness profile | 25 |
| `rotator/.gitignore` | `rotator.db*`, `rotator.env`, `rotator.log` | 3 |
| `rotator/tests/mock_qwen.py` | Offline upstream mock that returns the 403 quota error per model on demand | 70 |
| `rotator/tests/rotator_tests.sh` | Offline unit, property-style, and integration tests | 200 |

### Configuration (`rotator/rotator.env`, with shell override)

| Variable | Default | Meaning |
|---|---|---|
| `QWEN_API_KEY` | none, required; the user must supply their own valid Qwen API key in `rotator/rotator.env` | Upstream bearer token (Requirement 5.3, 5.5) |
| `ROTATOR_UPSTREAM` | `https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1` | Upstream base URL (Requirement 5.1, 5.2, 8.4) |
| `ROTATOR_PORT` | `8099` | Listen port on 127.0.0.1 |
| `ROTATOR_DB` | `rotator/rotator.db` | Rotator_DB path (Requirement 1.1) |
| `ROTATOR_CONTINUE` | `continue` | Continue_Message text (Requirement 4.5) |
| `ROTATOR_TIMEOUT` | `120` | Upstream curl `--max-time` seconds |
| `ROTATOR_LOG` | `rotator/rotator.log` | Log file; the handler also writes to stderr |

`rotator.env` is parsed as `KEY=VALUE` lines with no `eval`, like `lib/config.sh`. Variables already exported in the shell win.

### `rotator/lib/rotator.sh` functions

```bash
rot_log()            # $* ; timestamped line to stderr and ROTATOR_LOG; never prints the key
rot_load_config()    # read rotator.env, apply defaults, die if QWEN_API_KEY empty (5.5)
rot_db_init()        # create schema when the file is missing (1.3)
rot_valid_type()     # $1 ; rc 0 only for text|code|image|video|multimodal (1.5, 3.6)
rot_valid_id()       # $1 ; rc 0 only for ^[A-Za-z0-9._:/-]+$ ; guards all SQL use of ids
rot_select()         # $1=type ; prints the id with the lowest priority and exhausted=0, rc 1 if none (3.1)
rot_mark()           # $1=id ; sets exhausted=1 and exhausted_at (4.1)
rot_count()          # prints the number of rows (4.8)
rot_is_quota()       # $1=http_status $2=body_file ; rc 0 only if status is 4xx and body has the phrase (4.1)
rot_rewrite()        # $1=body_json $2=model_id $3=cont(0|1) ; prints the forwarded body (3.3, 3.4, 4.3)
rot_error_json()     # $1=message $2=code ; prints an OpenAI-shaped error object
```

`rot_rewrite` is one jq program:

```bash
jq -c --arg id "$2" --arg c "${ROTATOR_CONTINUE}" --argjson cont "$3" \
  'del(.model_type) | .model=$id
   | if $cont==1 then .messages += [{"role":"user","content":$c}] else . end' <<<"$1"
```

SQL values come only from validated ids (`rot_valid_id`) and whitelisted types. Free-form text never reaches a SQL string.

### `rotator/rotator-models` commands

```
rotator-models import FILE     # all-or-nothing load; priority = order of valid lines
rotator-models list            # priority  model_id  model_type  [exhausted <time>]
rotator-models add ID TYPE     # upsert at the end of the list
rotator-models reset [ID]      # clear one flag or all flags
```

**Model_List file format** (one entry per line; blank lines and `#` comments ignored):

```
# model_id            model_type
qwen3-coder-flash     code
qwen3-max             text
qwen3-vl-plus         multimodal
```

Fields are split with `IFS=' ' read -r` inside a local scope. This avoids the harness pitfall where the global `IFS=$'\n\t'` stops `read` from splitting on spaces. `import` validates every line first, then writes in a single `BEGIN IMMEDIATE ... COMMIT` transaction, so a bad line changes nothing (Requirement 2.5). An upsert on an existing id keeps its row and updates type and priority (Requirement 1.6) and clears no flag unless `reset` is run.

### `rotator/rotator-handle` behavior

1. Read the request line and headers with `IFS= read -r`, strip `\r`, read `Content-Length`, then `head -c` the body (cap 1 MiB).
2. `GET /v1/models` returns `{"object":"list","data":[{"id":...,"object":"model"}]}` in priority order (6.5).
3. `POST /v1/chat/completions` runs the loop below. Any other route returns 404.
4. Validation order: JSON parse (400 on failure), `stream==true` (400, 6.6), `model_type` default `text` then whitelist (400, 3.2, 3.6).
5. Rotation loop:

```bash
tries=0 cont=0 max=$(rot_count)
while (( tries < max )); do
  id=$(rot_select "$type") || break
  rot_log "route type=$type model=$id"
  payload=$(rot_rewrite "$body" "$id" "$cont")
  curl ... -w '%{http_code}' -o "$out" -H "Authorization: Bearer $QWEN_API_KEY" \
       -d @"$payload_file" "$ROTATOR_UPSTREAM/chat/completions" || { send 502; exit 0; }
  if rot_is_quota "$status" "$out"; then
    rot_mark "$id"; rot_log "exhausted model=$id"; cont=1; tries=$((tries+1)); continue
  fi
  send "$status" "$out"; exit 0          # success or any other error, unchanged (4.7, 5.6)
done
send 429-shaped all-exhausted error     # (3.7, 4.6, 4.8)
```

The key is passed to curl through a header file created with `mktemp`, so it never appears in `ps` output or logs (5.4). Temp files are removed by `trap`.

The all-exhausted error uses HTTP 429 and the body from `rot_error_json "all free models of type X are exhausted" "all_exhausted"`. 429 makes mini-harness's retry loop wait and retry up to three times, which is harmless and cheap because the answer comes from the database without calling Qwen.

### `rotator/rotator-serve`

```bash
rot_load_config; rot_db_init
exec socat "TCP-LISTEN:${ROTATOR_PORT},bind=127.0.0.1,reuseaddr,fork" \
     "EXEC:${DIR}/rotator-handle"
```

It binds to 127.0.0.1 only, since the endpoint forwards a paid API key.

### mini-harness profile (documented in `rotator/rotator.env.example`)

```bash
BASE_URL_QWENFREE=http://127.0.0.1:8099/v1
API_KEY_QWENFREE=unused
MODEL_QWENFREE=auto
TIMEOUT_QWENFREE=180
CONTEXT_LIMIT_QWENFREE=32768
# pick a request type per profile with the existing EXTRA escape hatch:
EXTRA_QWENFREE={"model_type":"code"}
```

`API_KEY_QWENFREE` is ignored by the rotator. The real key lives in `rotator.env`. `TIMEOUT_QWENFREE` must exceed `ROTATOR_TIMEOUT`.

## Model Expiration (Requirement 9)

- **Column:** `models.expires_on TEXT` holds `YYYY-MM-DD` or NULL (never expires).
- **Eligibility:** a row is eligible when `expires_on IS NULL OR expires_on >= date('now')`. SQLite's `date('now')` is UTC, so a model works through the end of its expiry date and is expired from the next UTC day. `rot_select` adds this condition. A fresh `rot_expired_clause` helper in `rotator/lib/rotator.sh` keeps the condition in one place so `rot_select`, `rot_count`, and `GET /v1/models` share it.
- **Import format:** an optional third whitespace-separated field, `model_id model_type 2026-03-31`. Import validates it with a regex plus `date -d` (rejects `2026-02-30`). The import sets, updates, or clears (a two-field line sets NULL) the column. A bad date rejects the whole import with the line number, like any other bad line.
- **Migration:** `rot_db_init` also runs when the file exists. It checks `PRAGMA table_info(models)` and runs `ALTER TABLE models ADD COLUMN expires_on TEXT` if the column is missing. Rows and flags are untouched.
- **Listing:** `list` appends `expires <date>` and an `EXPIRED` marker for past dates.
- **`GET /v1/models`:** expired rows are omitted. Exhausted rows are still listed.
- **All-exhausted message:** when the type has unexhausted rows that are all expired, the 429 message says the remaining models have expired instead of "exhausted".
- **Flags:** expiration never writes the `exhausted` column.

## Data Models

`rotator/schema.sql`:

```sql
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS models (
  id           INTEGER PRIMARY KEY,
  model_id     TEXT NOT NULL UNIQUE,
  model_type   TEXT NOT NULL CHECK (model_type IN
                 ('text','code','image','video','multimodal')),
  priority     INTEGER NOT NULL,
  exhausted    INTEGER NOT NULL DEFAULT 0,
  exhausted_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_models_pick ON models(model_type, exhausted, priority);
```

Selection query: `SELECT model_id FROM models WHERE model_type='<type>' AND exhausted=0 ORDER BY priority LIMIT 1;`. Connections set `.timeout 5000` so concurrent handlers wait on the WAL write lock instead of failing.

## Error Handling

| Condition | Response |
|---|---|
| Body is not valid JSON | 400, error JSON |
| `stream` is true | 400, "streaming is not supported by the rotator" |
| `model_type` not in the five types | 400, message lists the valid types |
| No unexhausted model of the type, or rotation limit hit | 429, code `all_exhausted` |
| curl cannot reach upstream (exit non-zero) | 502, "cannot reach Qwen API", no flag change |
| Upstream 4xx/5xx without the quota phrase | Status and body passed through, no flag change |
| Unknown route | 404 |
| Missing `QWEN_API_KEY` | `rotator-serve` exits 1 naming the variable |
| Import file has a bad line | `rotator-models` exits 1 naming the line number, DB unchanged |
| Unknown model id on `reset ID` | Exits 1 with "no such model" |

All errors from the handler are OpenAI-shaped JSON, so the harness's existing error logging shows a readable message.

## Testing Strategy

`rotator/tests/rotator_tests.sh` runs fully offline against `rotator/tests/mock_qwen.py`, which returns a 403 body containing the quota phrase for any model id listed in a mock-controlled set and a normal completion otherwise. It follows the style of `scripts/unit_tests.sh` (`ok`, `contains`, pass/fail counters).

**Property-based tests.** There is no PBT library for bash. Each property test is a loop of at least 100 iterations that builds random inputs from `$RANDOM` with a printed seed (`ROT_SEED` overrides it) and compares the result to an independent reference computed in jq or plain arithmetic. A failure prints the seed and the failing input. Each test carries a comment of the form `# Feature: qwen-free-model-rotator, Property N: <title>`.

**Example and integration tests** cover the criteria that are not properties:

- Schema creation and column set (1.1, 1.2, 1.3), key never appearing in DB, log, or output (5.4), missing key refusal (5.5).
- Default upstream URL and override to the mock (5.1, 5.2, 8.4); bearer header seen by the mock (5.3).
- Persistence across restarts (3.5); end-to-end rotation with `continue` appended and the quota error hidden (4.2, 4.4, 4.5); all-exhausted for each type (3.7, 4.6); unreachable upstream gives 502 (7.4); log lines (7.1, 7.2); `GET /v1/models` (6.5).
- One mini-harness turn through a rotator profile against the mock (6.1, 6.3).
- Smoke checks: `bash -n` on every new script, `set -euo pipefail` present, each file at most about 200 lines, `git status` showing no existing file modified and no `.db` or `rotator.env` tracked (1.4, 6.2, 6.4, 8.2, 8.3).

Requirements 2.6, 8.1, and 8.5 are design or meta statements and are satisfied by the file format section, the dependency list, and the existence of this suite.

## Correctness Properties

*A property is a characteristic that holds across all valid executions. Each property below is a universal statement checked by one randomized test of at least 100 iterations.*

### Property 1: Invalid model types are rejected

*For any* string that is not one of `text`, `code`, `image`, `video`, `multimodal`, `rot_valid_type` returns failure, `rotator-models add` with that type exits non-zero and leaves the database unchanged, and a chat request with that `model_type` receives HTTP 400.

**Validates: Requirements 1.5, 3.6**

### Property 2: Adding a model twice keeps one row with the latest values

*For any* model id and any two (type, priority) assignments applied in sequence with `add`, the database contains exactly one row for that id and its type equals the second assignment.

**Validates: Requirements 1.6**

### Property 3: Import then list round trip

*For any* valid Model_List file, importing it and then listing the database returns the same model ids and types in the same order as the file lines, with every Exhausted_Flag unset, and the `GET /v1/models` ids match that order.

**Validates: Requirements 2.1, 2.2, 6.5**

### Property 4: Reset clears exactly the requested flags

*For any* database state and any model id in it, `reset ID` leaves that entry unexhausted and every other entry's flag unchanged, and `reset` with no id leaves every flag unset.

**Validates: Requirements 2.3, 2.4**

### Property 5: A malformed import changes nothing

*For any* valid Model_List with one malformed line inserted at a random position, `import` exits non-zero, names that line's number, and the database contents are identical to the contents before the import.

**Validates: Requirements 2.5**

### Property 6: Selection matches the reference filter

*For any* set of Model_Entry rows, any flag assignment, and any Requested_Type (including an absent one, which means `text`), `rot_select` returns the model id with the lowest priority among rows of that type with the flag unset, and returns failure when no such row exists.

**Validates: Requirements 3.1, 3.2**

### Property 7: Request rewriting changes only the intended fields

*For any* JSON request body with a `messages` array and arbitrary extra fields, any model id, any continue text, and either value of the rotation flag, `rot_rewrite` produces a body where `model` equals the chosen id, `model_type` is absent, every other field except `messages` is unchanged, and `messages` equals the original messages when the flag is 0 and the original messages followed by one user message with the continue text when the flag is 1.

**Validates: Requirements 3.3, 3.4, 4.3, 4.5**

### Property 8: Quota detection is exact

*For any* HTTP status and body, `rot_is_quota` succeeds if and only if the status is in 400-499 and the body contains `The free quota has been exhausted`, regardless of the text around the phrase.

**Validates: Requirements 4.1**

### Property 9: Other upstream errors pass through and set no flags

*For any* upstream status that is 4xx or 5xx and any body that lacks the quota phrase, the client receives that same status and body and the set of Exhausted_Flag values is unchanged.

**Validates: Requirements 4.7**

### Property 10: Rotation is bounded by the number of models

*For any* number N of Model_Entry rows of one type and an upstream that always answers with the quota error, one request makes at most N upstream calls, ends with the all-exhausted error, and leaves every entry of that type exhausted.

**Validates: Requirements 4.2, 4.6, 4.8**

### Property 11: Successful responses pass through unchanged

*For any* upstream 200 response body, the body returned to the client is byte-identical, including the `model` field that Qwen reported.

**Validates: Requirements 5.6, 7.3**

### Property 12: Expired models are never selected

*For any* set of Model_Entry rows with random Expiry_Date values (past, today, future, or none), any flag assignment, and any Requested_Type, `rot_select` returns the lowest-priority row of that type whose flag is unset and whose Expiry_Date is absent or on or after today (UTC), and `GET /v1/models` lists exactly the rows whose Expiry_Date is absent or on or after today.

**Validates: Requirements 9.2, 9.3, 9.4, 9.8**

### Property 13: Import round trip preserves expiry dates

*For any* valid Model_List whose lines carry an optional valid Expiry_Date, importing it and listing the database returns each entry's date (or none), and re-importing the same ids without a date clears them. A line with an invalid date rejects the whole import and leaves the database unchanged.

**Validates: Requirements 9.1, 9.5, 9.6, 9.7**
