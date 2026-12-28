# Requirements Document

## Introduction

The Qwen Free Model Rotator is an extension to mini-harness. It adds a local OpenAI-compatible endpoint that forwards chat requests to the Qwen Cloud Pay-As-You-Go API (`https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1`) and uses only the free-tier models. The user supplies a prioritized list of models, each tagged with a model type (text, code, image, video, multimodal). The rotator records the models whose free quota is exhausted in its own SQLite database and always serves a request from the highest-priority model of the right type that is not yet exhausted. When Qwen reports that a model's free quota is exhausted, the rotator marks that model, moves to the next eligible model, and sends a continue message so the conversation proceeds.

mini-harness reaches the rotator through an ordinary provider profile (`BASE_URL`, `API_KEY`, `MODEL`) and needs no per-provider code. The extension adds new files (a rotator database, schema, scripts, and tests), all inside its own `rotator/` directory, and touches nothing outside `rotator/` apart from this spec, so users who do not need it are unaffected. The user must supply their own valid Qwen API key as `QWEN_API_KEY` in `rotator/rotator.env`. It follows the project's design principles: pure bash with curl, jq, and sqlite3, human-readable code, and about 200 lines per script.

## Glossary

- **Rotator**: The new extension as a whole, consisting of the Rotator_Endpoint, the Rotator_DB, and the scripts that manage them.
- **Rotator_Endpoint**: The local HTTP endpoint that accepts OpenAI-compatible `POST /v1/chat/completions` requests from mini-harness and forwards them to the Qwen_API.
- **Rotator_DB**: The SQLite database, separate from `mini-harness.db`, that stores the Model_List and exhaustion state.
- **Qwen_API**: The upstream service at `https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1`.
- **Model_List**: The prioritized list of free Qwen models that the user provides and the Rotator stores in the Rotator_DB.
- **Model_Entry**: One row of the Model_List, holding a model id, a Model_Type, a priority, and an Exhausted_Flag.
- **Model_Type**: One of `text`, `code`, `image`, `video`, or `multimodal`.
- **Expiry_Date**: An optional `YYYY-MM-DD` date on a Model_Entry. The model is usable through the end of that UTC date and expired afterwards.
- **Priority**: An integer on a Model_Entry. A lower number means a higher priority.
- **Exhausted_Flag**: The marker on a Model_Entry showing that the Qwen_API reported its free quota as exhausted.
- **Quota_Message**: The Qwen_API error text that begins with `[API Error: 403 The free quota has been exhausted.` and continues with the payment-information instructions. The Rotator matches on the leading phrase `The free quota has been exhausted`.
- **Continue_Message**: A user-role chat message, with the default text `continue`, appended to the request that the Rotator sends to the next model after a rotation.
- **Requested_Type**: The Model_Type a request asks for, read from the `model_type` field of the request body. It defaults to `text` when absent.
- **Rotator_Key**: The Qwen API key, read from the Rotator's own configuration and never written to logs or the Rotator_DB.
- **mini-harness**: The existing pure-bash AI harness in this repository.

## Requirements

### Requirement 1: Model list storage

**User Story:** As a user, I want to keep my prioritized free-model list in a dedicated database, so that the rotation order and quota state survive restarts and stay separate from conversation data.

#### Acceptance Criteria

1. THE Rotator SHALL store the Model_List and all Exhausted_Flag values in the Rotator_DB, which is a different file from `mini-harness.db`.
2. THE Rotator_DB SHALL record for each Model_Entry a model id, a Model_Type, a Priority, an Exhausted_Flag, and the time the Exhausted_Flag was set.
3. THE Rotator SHALL create the Rotator_DB schema when the Rotator_DB file does not exist.
4. THE Rotator SHALL keep the Rotator_DB file out of version control.
5. IF a Model_Entry is supplied with a Model_Type other than `text`, `code`, `image`, `video`, or `multimodal`, THEN THE Rotator SHALL reject the entry and report the invalid value.
6. IF a Model_Entry is supplied with a model id that already exists in the Rotator_DB, THEN THE Rotator SHALL update the existing entry instead of creating a duplicate.

### Requirement 2: Model list management

**User Story:** As a user, I want simple commands to load and inspect my model list, so that I can maintain it without editing the database by hand.

#### Acceptance Criteria

1. WHEN the user runs the import command with a model list file, THE Rotator SHALL load each line of the file as a Model_Entry, with Priority following the line order.
2. WHEN the user runs the list command, THE Rotator SHALL print every Model_Entry in Priority order with its Model_Type and whether the Exhausted_Flag is set.
3. WHEN the user runs the reset command for one model id, THE Rotator SHALL clear the Exhausted_Flag of that Model_Entry.
4. WHEN the user runs the reset command with no model id, THE Rotator SHALL clear the Exhausted_Flag of every Model_Entry.
5. IF the import file contains a malformed line, THEN THE Rotator SHALL report the line number and leave the Rotator_DB unchanged.
6. THE model list file format SHALL be plain text with one Model_Entry per line, readable and editable by hand.

### Requirement 3: Model selection

**User Story:** As a user, I want each request served by the best available free model of the right type, so that I always use the highest-priority model that still has quota.

#### Acceptance Criteria

1. WHEN the Rotator_Endpoint receives a chat request, THE Rotator SHALL query the Rotator_DB for the Model_Entry with the lowest Priority number whose Model_Type equals the Requested_Type and whose Exhausted_Flag is not set.
2. WHEN a request omits the `model_type` field, THE Rotator SHALL use `text` as the Requested_Type.
3. WHEN the Rotator selects a Model_Entry, THE Rotator SHALL replace the `model` field of the forwarded request with the id of that Model_Entry.
4. WHEN the Rotator forwards a request, THE Rotator SHALL remove the `model_type` field from the body sent to the Qwen_API.
5. WHEN the Rotator_Endpoint starts, THE Rotator SHALL select models from the stored Exhausted_Flag values and SHALL NOT assume that every model is available.
6. IF the Requested_Type is not one of the five Model_Type values, THEN THE Rotator_Endpoint SHALL respond with HTTP 400 and an error message naming the valid types.
7. IF no Model_Entry of the Requested_Type has an unset Exhausted_Flag, THEN THE Rotator_Endpoint SHALL respond with an OpenAI-shaped error that states all free models of that type are exhausted.

### Requirement 4: Quota exhaustion detection and rotation

**User Story:** As a user, I want the rotator to notice when a model's free quota runs out and switch to the next model, so that my session continues without manual intervention.

#### Acceptance Criteria

1. WHEN the Qwen_API returns an HTTP error response whose body contains the Quota_Message phrase, THE Rotator SHALL set the Exhausted_Flag of the Model_Entry that produced it.
2. WHEN the Rotator sets an Exhausted_Flag, THE Rotator SHALL select the next eligible Model_Entry of the same Model_Type by the rule in Requirement 3.
3. WHEN the Rotator rotates to the next Model_Entry, THE Rotator SHALL append the Continue_Message to the messages of the request before forwarding it.
4. WHEN the Rotator rotates, THE Rotator SHALL resend the request to the Qwen_API without returning the Quota_Message to mini-harness.
5. WHERE the user sets a custom Continue_Message text in the Rotator configuration, THE Rotator SHALL append that text instead of `continue`.
6. IF every eligible Model_Entry of the Requested_Type becomes exhausted during one request, THEN THE Rotator_Endpoint SHALL respond with the all-exhausted error from Requirement 3.7.
7. IF the Qwen_API returns an error other than the Quota_Message, THEN THE Rotator_Endpoint SHALL return that status and body to mini-harness unchanged and SHALL NOT set any Exhausted_Flag.
8. THE Rotator SHALL limit rotations within one request to the number of Model_Entry rows in the Rotator_DB, so a request cannot loop forever.

### Requirement 5: Upstream routing and authentication

**User Story:** As a user, I want requests sent to my Qwen Pay-As-You-Go account, so that the free models I list are billed to and available in that account.

#### Acceptance Criteria

1. THE Rotator_Endpoint SHALL forward chat requests to `https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1/chat/completions`.
2. WHERE the user sets a different upstream base URL in the Rotator configuration, THE Rotator SHALL forward requests to that URL instead.
3. WHEN the Rotator forwards a request, THE Rotator SHALL send the Rotator_Key as a bearer token in the `Authorization` header.
4. THE Rotator SHALL NOT write the Rotator_Key to the Rotator_DB, to logs, or to standard output.
5. IF the Rotator_Key is not configured, THEN THE Rotator SHALL refuse to start and report which setting is missing.
6. WHEN the Qwen_API returns a successful response, THE Rotator_Endpoint SHALL return that response body and status to mini-harness unchanged.

### Requirement 6: mini-harness integration

**User Story:** As a user, I want to point mini-harness at the rotator like any other provider, so that I can switch to it with `/profile` and keep every existing feature working.

#### Acceptance Criteria

1. THE Rotator SHALL be usable from mini-harness through a provider profile in `.env` that sets `BASE_URL` to the Rotator_Endpoint address, with no new code branch in mini-harness for the Rotator.
2. THE Rotator SHALL ship a documented example profile in a new example file, so that `.env.example` needs no change.
3. WHEN mini-harness sends a request to the Rotator_Endpoint, THE Rotator_Endpoint SHALL accept the standard OpenAI-compatible chat completions body that mini-harness builds.
4. THE Rotator SHALL implement its behavior in new files, and any change to existing mini-harness files SHALL be limited to what the integration strictly requires.
5. THE Rotator SHALL expose a `GET /v1/models` response listing the model ids in the Rotator_DB, so that the `/models` command in mini-harness works against it.
6. IF a request sets `stream` to true, THEN THE Rotator_Endpoint SHALL respond with HTTP 400 and an error message stating that streaming is not supported.

### Requirement 7: Observability

**User Story:** As a user, I want to see which model served each request and when a rotation happened, so that I can understand quota use and debug problems.

#### Acceptance Criteria

1. WHEN the Rotator selects a model for a request, THE Rotator SHALL log the model id and Model_Type to its log output.
2. WHEN the Rotator sets an Exhausted_Flag, THE Rotator SHALL log the model id and the time of the change.
3. WHEN the Rotator_Endpoint returns a successful response, THE Rotator SHALL include the id of the model that served it in the `model` field of the response body, as the Qwen_API reports it.
4. IF the Qwen_API cannot be reached, THEN THE Rotator_Endpoint SHALL respond with HTTP 502 and a readable error message.

### Requirement 8: Simplicity and testability

**User Story:** As a maintainer, I want the extension to stay small and testable offline, so that it matches the rest of mini-harness and costs no tokens to verify.

#### Acceptance Criteria

1. THE Rotator SHALL use only bash, curl, jq, and sqlite3, and SHALL NOT use an SDK.
2. THE Rotator SHALL keep each of its script files to about 200 lines or fewer.
3. THE Rotator SHALL follow the ground rules in `AGENTS.md` section 2, including `set -euo pipefail`, jq-built JSON, and parameter-safe SQL for model-supplied values.
4. WHERE the user sets an upstream base URL, THE Rotator SHALL allow that URL to point at a local mock server, so the full rotation flow can be tested without paid tokens.
5. THE Rotator SHALL include offline tests that cover selection order, exhaustion marking, rotation with a Continue_Message, and the all-exhausted error.

### Requirement 9: Model expiration dates

**User Story:** As a user, I want to record when a free model expires, so that the rotator stops using it after that date without my deleting it from the database.

#### Acceptance Criteria

1. THE Rotator_DB SHALL record for each Model_Entry an optional Expiry_Date, where an Expiry_Date is a calendar date in the form `YYYY-MM-DD`.
2. WHEN a Model_Entry has an Expiry_Date, THE Rotator SHALL treat the Model_Entry as eligible through the end of that date in UTC and as expired from the following UTC date.
3. WHEN the Rotator selects a model by the rule in Requirement 3, THE Rotator SHALL skip every expired Model_Entry.
4. WHEN a Model_Entry has no Expiry_Date, THE Rotator SHALL treat it as never expiring.
5. THE model list file format SHALL accept an optional third field holding the Expiry_Date, and WHEN the user imports a file, THE Rotator SHALL set, update, or clear the Expiry_Date of each listed Model_Entry to match its line.
6. IF a line carries a third field that is not a valid calendar date in the form `YYYY-MM-DD`, THEN THE Rotator SHALL reject the whole import, report the line number, and leave the Rotator_DB unchanged.
7. WHEN the user runs the list command, THE Rotator SHALL show each Model_Entry's Expiry_Date and mark expired entries.
8. WHEN the Rotator_Endpoint answers `GET /v1/models`, THE Rotator SHALL omit expired Model_Entry rows from the response.
9. WHEN the Rotator opens a Rotator_DB created before Expiry_Date existed, THE Rotator SHALL add the Expiry_Date column without losing any stored Model_Entry or Exhausted_Flag.
10. WHEN every unexhausted Model_Entry of the Requested_Type is expired, THE Rotator_Endpoint SHALL respond with the all-exhausted error from Requirement 3.7, and the error message SHALL state that the remaining models have expired.
11. THE Rotator SHALL NOT change any Exhausted_Flag because of an Expiry_Date.
