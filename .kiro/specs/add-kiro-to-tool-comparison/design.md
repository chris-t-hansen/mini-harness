# Design Document

## Overview

This change edits one file, `TOOL_COMPARISON.md`. It adds a Kiro-CLI column between Claude Code and Antigravity, adds a Kiro-CLI bullet and title/intro wording for seven harnesses, and revises the Key Takeaways. Nothing else in the repository changes (Requirement 8). The result is committed once with a descriptive message.

Key decisions:

- **Source of facts.** Kiro-CLI cell content comes from the official built-in tools reference at `https://kiro.dev/docs/reference/built-in-tools/` (fetched 2026-12-29), plus the Kiro-CLI feature set (steering, hooks, specs, skills, MCP, custom agents) already known to this session. Anything not confirmed there is written as absent or optional (Requirements 3.1, 3.2).
- **Edit method.** The table is edited with a one-off script run by the implementer (insert a cell after the Claude Code cell in each row), so Existing_Column text is never retyped (Requirement 4.1). The script is not committed.
- **No new rows.** The 13 Metric_Rows keep their order (Requirement 4.2).
- **Verification date.** A single italic line under the table records "Kiro-CLI entries verified against kiro.dev docs on 2026-12-29" (Requirement 3.5).

## Architecture

The document has four regions, and the change touches three of them.

```mermaid
flowchart TD
  A[Title + intro + harness bullets] -->|edit: seven harnesses, new bullet| B
  B[Side-by-Side table] -->|edit: new column after Claude Code| C
  C[Verification date line] -->|new line| D
  D[Key Takeaways] -->|edit: all seven, Kiro-CLI mentions| E[Commit]
```

## Components and Interfaces

### 1. Title and Opening_Section (Requirement 5)

- Title: `# Tool Comparison: mini-harness vs. Pi vs. OpenCode vs. Claude Code vs. Kiro-CLI vs. Antigravity vs. Hermes` (keeping the existing backticks around `mini-harness`).
- Intro: "six AI coding/agent harnesses" becomes "seven". The ordering sentence stays, since Kiro-CLI sits in the middle of the existing spectrum.
- New bullet between Claude Code and Antigravity:

  `- **Kiro-CLI** — AWS's terminal agent with dedicated search, web, code-intelligence, and subagent tools, plus spec-driven workflows, steering files, hooks, and custom agents with per-tool permissions.`

### 2. Comparison_Table (Requirements 1, 2, 3, 7)

Header gains `| Kiro-CLI` after `| Claude Code`. The delimiter row gains one `:---` cell. Each row gains one cell after the Claude Code cell. Planned cell content:

| Metric_Row | Kiro-CLI cell |
| :--- | :--- |
| Built-in tool count | `**~19**` *(documented built-ins; MCP tools are loaded on demand and not counted)* |
| Primary scope | Spec-driven terminal coding with custom agents |
| Read files | `read` (text, folders, images; allow/deny path lists) |
| Create / edit files | `write` (create + edit, inline diff, allow/deny path lists) |
| Dedicated search | `grep`, `glob` (respect `.gitignore`), `code` (symbol search, LSP) |
| Run commands | `shell` (allow/deny command regex, read-only auto-allow, `denyByDefault`), `aws` |
| Skills & memory | Skills, steering files (`.kiro/steering`), `knowledge` (semantic, cross-session), `todo` |
| Web & browser | `web_search`, `web_fetch` (selective/truncated/full, trusted/blocked URL regex) *(no browser tool)* |
| Media & GUI | Read images *(none for generation or GUI control)* |
| Subagents & tasks | `subagent` (parallel, isolated context, per-agent config), `delegate` (async background), `todo`, `/goal` loop |
| Timers / cron | *(none built-in)* |
| Structured UX | TUI + slash commands + interactive approval prompts |
| Extensibility | MCP servers (loaded on demand), hooks, custom agents, steering, specs, skills |

The count of 19 is tallied from the reference page: `read`, `glob`, `grep`, `write`, `shell`, `aws`, `web_search`, `web_fetch`, `introspect`, `code`, `tool_search`, `delegate`, `report`, `knowledge`, `thinking`, `todo`, `goal`, `session`, `subagent`. The note about configuration-dependent counts satisfies Requirement 3.4: `tool_search` and `goal` apply only in some session versions, so the cell says "~19".

Pipes inside cells are avoided, and `|` never appears in cell text (Requirement 4.4). Empty-capability cells use `*(none ...)*` (Requirement 2.3). The cells that say "per-agent config" or "allow/deny" claim only what the reference page states.

### 3. Key_Takeaways_Section (Requirement 6)

1. Takeaway 1: "all six" becomes "all seven", and Kiro-CLI's `read` + `write` + `shell` nucleus is named.
2. Takeaway 2: the sentence adds Kiro-CLI to the harnesses with dedicated `grep` / `glob` (Kiro-CLI also adds `code`), `web_fetch` / `web_search`, and subagents.
3. Takeaway 3: Kiro-CLI sits in the middle on schema size (~19 tools). It limits context cost by loading MCP tools on demand (`tool_search` / `tool_load`) rather than grouping toolsets, so it is not a fit for 2B–8B local models the way `mini-harness` and Pi are.
4. Takeaway 4: unchanged in meaning. Kiro-CLI uses native tool calling, so `mini-harness` remains the only text-fenced harness. Add a sentence that Kiro-CLI moves safety into per-tool config (`allowedPaths`, `deniedCommands`, `denyByDefault`) rather than a hard-coded jail.
5. New takeaway 5: Kiro-CLI's distinguishing feature is workflow structure: specs, steering, hooks, and custom agents that persist project intent across sessions (Requirement 6.5).

### 4. Verification line (Requirement 3.5)

An italic line directly below the table: `*Kiro-CLI entries verified against the official built-in tools reference on 2026-12-29.*`

### 5. Commit (Requirement 8)

```
docs: add Kiro-CLI to TOOL_COMPARISON

- Add Kiro-CLI column between Claude Code and Antigravity, all 13 rows
- Update title, intro, and harness bullets for seven tools
- Revise key takeaways and add one on spec-driven workflow
- Record the verification date for the new entries
```

`TOOL_COMPARISON.md` and the spec folder `.kiro/specs/add-kiro-to-tool-comparison/` are staged by name. `VERSION` and `CHANGELOG.md` are untouched.

## Data Models

None. The only structure is the Markdown table: 7 data columns plus the category column (8 cells per row, 13 rows plus header and delimiter).

## Error Handling

- **Column misalignment.** A script that inserts cells by splitting on ` | ` would break on text containing pipes. The existing cells contain none, and the check script below asserts a constant cell count per row.
- **Uncertain facts.** If a capability cannot be confirmed, the cell says absent or optional (Requirement 3.2). No cell is left empty or marked TBD.
- **Accidental edits to other columns.** The check compares every Existing_Column cell against `git show HEAD:TOOL_COMPARISON.md`.

## Testing Strategy

Property-based testing does not fit. The work is a fixed documentation edit with no input space, so the correctness-properties section is omitted. Verification uses example-based and smoke checks run by a throwaway shell script (not committed), in `UI_MODE=plain` style: offline, no tty.

| Check | Requirements |
| :--- | :--- |
| Header row has 8 cells with `Kiro-CLI` at position 5 (after Claude Code, before Antigravity); delimiter row has 8 `:---` cells | 1.1, 1.2, 1.3, 1.5 |
| Every table row has 8 cells and none in the Kiro column is empty | 1.4, 2.1, 7.2 |
| `grep -iE 'TBD\|TODO\|\?'` finds nothing in the Kiro column | 2.2 |
| Tool names in the Kiro column are backticked; the count cell starts with a bold number | 2.4, 2.5 |
| After deleting column 5 from the new table, it is byte-identical to the old table from `git show HEAD:` | 4.1, 4.2 |
| Four original takeaways still match their old text, apart from the planned edits | 4.3 |
| Title and intro say seven; the Kiro bullet sits between Claude Code and Antigravity | 5.1–5.4 |
| Takeaways contain "all seven", and Kiro-CLI appears in takeaways 1, 2, 3, 5 | 6.1–6.5 |
| The verification date line exists | 3.5 |
| Manual review: each Kiro cell matches the reference page; wording follows the style conventions | 3.1–3.4, 7.1, 7.3, 7.4 |
| `git diff --name-only` lists only `TOOL_COMPARISON.md` among existing tracked files, and the only added files are under `.kiro/specs/add-kiro-to-tool-comparison/`; `git log -1` subject is ≤ 72 characters and the body names the three changes | 8.1–8.5 |
