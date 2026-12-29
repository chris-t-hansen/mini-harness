# Implementation Plan

## Overview

Edit `TOOL_COMPARISON.md` to add Kiro-CLI, verify the result with a throwaway check script, and commit only that file. No `VERSION` or `CHANGELOG.md` change.

## Tasks

- [x] 1. Prepare the baseline
  - [x] 1.1 Confirm `git status` is clean for `TOOL_COMPARISON.md` and capture the original with `git show HEAD:TOOL_COMPARISON.md` to a temp file
    - _Requirements: 4.1, 8.3_
  - [x] 1.2 Re-fetch `https://kiro.dev/docs/reference/built-in-tools/` and confirm the tool list used for the cell text and the ~19 count
    - _Requirements: 3.1, 3.2, 3.4_

- [x] 2. Edit the comparison table
  - [x] 2.1 Insert the `Kiro-CLI` header cell and a `:---` delimiter cell after the Claude Code column
    - _Requirements: 1.1, 1.2, 1.3, 1.5_
  - [x] 2.2 Insert a Kiro-CLI cell after the Claude Code cell in each of the 13 Metric_Rows, using the cell text in the design and the existing format conventions
    - _Requirements: 1.4, 2.1, 2.2, 2.3, 2.4, 2.5, 3.3, 3.4, 4.2, 4.4, 7.1, 7.2_
  - [x] 2.3 Add the italic verification-date line below the table
    - _Requirements: 3.5_

- [x] 3. Edit the opening and takeaways
  - [x] 3.1 Update the title and intro to seven harnesses, and add the Kiro-CLI bullet between Claude Code and Antigravity
    - _Requirements: 5.1, 5.2, 5.3, 5.4_
  - [x] 3.2 Revise takeaways 1–4 for Kiro-CLI and add the new takeaway on spec-driven workflow, steering, and hooks
    - _Requirements: 4.3, 6.1, 6.2, 6.3, 6.4, 6.5, 7.3_

- [x] 4. Verify
  - [x] 4.1 Write and run a throwaway shell check script covering the structural checks in the design's Testing Strategy: cell counts, header position, no empty or placeholder Kiro cells, Existing_Columns identical to `HEAD`, takeaways and intro text
    - _Requirements: 1.1, 1.2, 1.4, 1.5, 2.1, 2.2, 4.1, 4.2, 4.3, 4.4, 5.1, 5.2, 6.1, 3.5_
  - [x] 4.2 Review the rendered text by eye for style and factual consistency with the reference page
    - _Requirements: 3.1, 3.2, 7.1, 7.3, 7.4_

- [x] 5. Checkpoint: confirm all checks pass and `git diff --name-only` lists only `TOOL_COMPARISON.md` among existing tracked files
  - _Requirements: 8.1, 8.2, 8.3_

- [x] 6. Commit
  - [x] 6.1 Stage `TOOL_COMPARISON.md` and the spec folder `.kiro/specs/add-kiro-to-tool-comparison/` by name and commit with the subject and body from the design (subject at most 72 characters)
    - _Requirements: 8.3, 8.4, 8.5_

## Notes

- The check script is not committed.
- Property-based tests do not apply; see the design's Testing Strategy.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1", "1.2"] },
    { "id": 1, "tasks": ["2.1"] },
    { "id": 2, "tasks": ["2.2", "3.1"] },
    { "id": 3, "tasks": ["2.3", "3.2"] },
    { "id": 4, "tasks": ["4.1", "4.2"] },
    { "id": 5, "tasks": ["5"] },
    { "id": 6, "tasks": ["6.1"] }
  ]
}
```
