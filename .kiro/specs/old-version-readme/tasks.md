# Implementation Plan: old-version-readme

## Overview

Write `old_version/README.md` section by section from the source facts in `design.md`, then verify it with shell checks. Only one new file is created. No script or test suite is edited.

## Tasks

- [x] 1. Draft the README skeleton and folder overview
  - [x] 1.1 Create `old_version/README.md` with the level-1 title, the intro paragraph, and the `## What is in this folder` file table
    - State that the files are historical prototypes and the root `mini-harness` is the maintained version
    - List `mini-harness.sh`, `mini_harness.py`, and `mini_harness_screenshot.svg` with one-line descriptions
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 8.1_

- [x] 2. Write the prototype sections
  - [x] 2.1 Write `## Bash prototype: mini-harness.sh`
    - Cover stack, stateless chat loop, in-memory JSON history, config file and saved settings, menu features, chat-only limit, and the `3>&1 1>&2 2>&3` fd swap with its reason
    - Copy names and defaults verbatim from `old_version/mini-harness.sh`
    - _Requirements: 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 6.1, 6.3_
  - [x] 2.2 Write `## Python prototype: mini_harness.py`
    - Cover stack, tool-calling loop, the four tools, approval gate, handled slash commands, config file, thread worker, UI move from whiptail to Textual, and dependency and model requirements
    - Mention the `/help` versus `/save` mismatch in one sentence, listing only handled commands
    - Copy names and defaults verbatim from `old_version/mini_harness.py`
    - _Requirements: 3.1, 3.2, 3.3, 3.4, 3.5, 3.6, 3.7, 3.8, 3.9, 6.1, 6.3_
  - [x] 2.3 Write `## Screenshot`
    - Add a relative image or link to `mini_harness_screenshot.svg`, say it shows the Python prototype, and describe it in one or two sentences without the localhost port
    - _Requirements: 4.1, 4.2, 4.3, 6.5_

- [x] 3. Write the evolution section
  - [x] 3.1 Write `## How they grew into the current harness`
    - Add the comparison table (language, UI, history storage, tool support, provider configuration, file layout) for the three versions
    - List ideas kept from each prototype, then what changed: pure bash, text tool protocol with the `AGENTS.md` reason, SQLite transcript, `.env` profiles
    - Link to the root `README.md`, `AGENTS.md`, and `CHANGELOG.md` using relative paths
    - Check the current-harness facts against `AGENTS.md`, `README.md`, and `CHANGELOG.md`
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, 5.8, 6.2, 6.4_

- [x] 4. Checkpoint: verify the README
  - [x] 4.1 Run the shell checks from the design's Testing Strategy
    - File exists and starts with `# `; all three filenames, config paths, commands, and tool names are present and match the sources via `grep -F`
    - Relative links resolve with `test -f`; no `/home/`, `sk-`, `vrck_`, or localhost port strings
    - `wc -l` is 200 or less; second-level headings match the design table
    - Fix any failure and rerun
    - _Requirements: 1.1, 1.5, 2.1, 3.1, 4.1, 5.1, 6.1, 6.2, 6.3, 6.4, 6.5, 8.1, 8.2, 8.3_
  - [x] 4.2 Confirm scope with git
    - `git status --porcelain` shows only `?? old_version/README.md` from this work, and `git diff --stat` shows no change to existing files
    - _Requirements: 7.1, 7.2, 7.3_

## Notes

- Property-based tests are not used. The README is static prose, so checks are example and smoke checks.
- No `VERSION` bump or `CHANGELOG.md` entry is planned because no code changes.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["2.1", "2.2", "2.3"] },
    { "id": 2, "tasks": ["3.1"] },
    { "id": 3, "tasks": ["4.1"] },
    { "id": 4, "tasks": ["4.2"] }
  ]
}
```
