# Requirements Document

## Introduction

`TOOL_COMPARISON.md` compares `mini-harness` with Pi, OpenCode, Claude Code, Antigravity, and Hermes Agent. This feature adds Kiro-CLI as a seventh harness. It places Kiro-CLI between Claude Code and Antigravity, fills every metric row for it, and updates the opening section and the Key Takeaways section.

The change is documentation only. No code under `lib/` or `mini-harness` changes. The `VERSION` bump and `CHANGELOG.md` entry from AGENTS.md section 2.13 are not part of this change. The change ships as a single git commit with a descriptive message.

## Glossary

- **Comparison_Document**: The file `TOOL_COMPARISON.md` at the repository root.
- **Comparison_Table**: The Markdown table under the "Side-by-Side Comparison" heading of the Comparison_Document.
- **Kiro_CLI**: The Kiro command-line agentic assistant, the harness being added.
- **Kiro_Column**: The new column in the Comparison_Table with the header "Kiro-CLI".
- **Metric_Row**: One row of the Comparison_Table, identified by its first-cell category label (for example "Read files").
- **Opening_Section**: The title, the introductory paragraph, and the bulleted harness list that precede the Comparison_Table.
- **Key_Takeaways_Section**: The numbered list under the "Key Takeaways" heading.
- **Existing_Column**: Any Comparison_Table column other than the Kiro_Column.
- **Documentation_Change**: The complete set of edits to the repository made by this feature.
- **Commit_Message**: The git commit message that records the Documentation_Change.
- **Format_Conventions**: The existing style of the Comparison_Document: bold tool counts, backticked tool names, parenthetical capability notes, italic parentheticals for absent features, and `*(none ...)*` for missing capabilities.

## Requirements

### Requirement 1: Kiro-CLI table column

**User Story:** As a reader comparing harnesses, I want Kiro-CLI to appear as its own column in the table, so that I can compare it against the other tools at a glance.

#### Acceptance Criteria

1. THE Comparison_Table SHALL contain exactly one Kiro_Column.
2. THE Comparison_Table SHALL place the Kiro_Column immediately after the Claude Code column and immediately before the Antigravity column.
3. THE Comparison_Table SHALL use the header text "Kiro-CLI" for the Kiro_Column.
4. THE Comparison_Table SHALL contain a cell in the Kiro_Column for every Metric_Row.
5. THE Comparison_Table SHALL keep a delimiter row with the same number of columns as the header row, using left alignment (`:---`) for every column.

### Requirement 2: Complete metric coverage

**User Story:** As a reader, I want every metric filled in for Kiro-CLI, so that no row has gaps or placeholders.

#### Acceptance Criteria

1. THE Kiro_Column SHALL contain a non-empty value for each of these Metric_Rows: Built-in tool count, Primary scope, Read files, Create / edit files, Dedicated search, Run commands, Skills & memory, Web & browser, Media & GUI, Subagents & tasks, Timers / cron, Structured UX, Extensibility.
2. THE Kiro_Column SHALL NOT contain placeholder text such as "TBD", "TODO", or "?".
3. IF Kiro_CLI has no built-in tool for a Metric_Row, THEN THE Kiro_Column SHALL state this using the `*(none ...)*` form already used in the Comparison_Table.
4. THE Kiro_Column SHALL give the Built-in tool count as a bold number, with a grouped or optional-tool note in italics where the count is approximate, matching the style of the Existing_Columns.
5. THE Kiro_Column SHALL name each tool using backticks, matching the Format_Conventions.

### Requirement 3: Factual accuracy of Kiro-CLI entries

**User Story:** As a maintainer, I want the Kiro-CLI entries to reflect what Kiro-CLI actually ships, so that the comparison can be trusted.

#### Acceptance Criteria

1. THE Kiro_Column SHALL describe only capabilities that the Kiro-CLI documentation or the Kiro-CLI tool list confirms.
2. WHEN a Kiro_CLI capability cannot be confirmed from documentation or the tool list, THE Kiro_Column SHALL describe the capability as absent or optional instead of asserting it.
3. THE Kiro_Column SHALL describe file reading, file writing, file editing, shell execution, workspace search, web access, subagents, skills, steering, hooks, specs, and MCP support according to the confirmed Kiro-CLI capabilities.
4. WHERE the Built-in tool count for Kiro_CLI depends on configuration, THE Kiro_Column SHALL state the count together with the condition that changes it.
5. THE Comparison_Document SHALL record the date on which the Kiro-CLI entries were last verified.

### Requirement 4: Preservation of existing content

**User Story:** As a maintainer, I want the existing comparison left intact, so that adding Kiro-CLI does not alter facts about other tools.

#### Acceptance Criteria

1. THE Comparison_Document SHALL keep every Existing_Column cell identical to its pre-change text.
2. THE Comparison_Table SHALL keep the existing Metric_Rows in their original order and add no new Metric_Row.
3. THE Comparison_Document SHALL keep the existing four Key_Takeaways_Section items, with edits limited to those required by Requirements 5 and 6.
4. THE Comparison_Table SHALL remain valid Markdown table syntax, with no unescaped pipe characters inside cells.

### Requirement 5: Opening section update

**User Story:** As a reader, I want the introduction to mention Kiro-CLI, so that I know up front which tools are compared.

#### Acceptance Criteria

1. THE Opening_Section SHALL change the title and the introductory text so that they refer to seven harnesses and include Kiro-CLI.
2. THE Opening_Section SHALL contain one bullet for Kiro-CLI, placed immediately after the Claude Code bullet and immediately before the Antigravity bullet.
3. THE Kiro-CLI bullet SHALL give a one-line description of Kiro_CLI in the same form as the other bullets (bold name, em-dash, short description).
4. THE Opening_Section SHALL keep `mini-harness` first and keep the ordering statement consistent with the new position of Kiro_CLI.

### Requirement 6: Key takeaways update

**User Story:** As a reader, I want the takeaways to reflect Kiro-CLI, so that the conclusions cover all seven tools.

#### Acceptance Criteria

1. THE Key_Takeaways_Section SHALL replace the count "all six" with "all seven" and mention Kiro-CLI where the invariant core is described.
2. THE Key_Takeaways_Section SHALL mention Kiro-CLI in the takeaway about where dedicated tools such as search, web, and subagents begin to appear, if Kiro_CLI ships those tools.
3. THE Key_Takeaways_Section SHALL place Kiro-CLI correctly in the takeaway about tool-schema size versus capability, according to the confirmed Kiro-CLI tool surface.
4. THE Key_Takeaways_Section SHALL keep the statement that `mini-harness` is the only harness using a text-fenced ```` ```tool ```` protocol, provided Kiro_CLI uses native function calling.
5. THE Key_Takeaways_Section SHALL contain at least one statement that distinguishes Kiro-CLI, based on its confirmed capabilities such as spec-driven workflow, steering files, or hooks.

### Requirement 7: Style and formatting consistency

**User Story:** As a maintainer, I want the new content to match the document's style, so that the file reads as one coherent document.

#### Acceptance Criteria

1. THE Comparison_Document SHALL apply the Format_Conventions to all added text.
2. THE Comparison_Document SHALL keep the Comparison_Table as a single table with one row per line.
3. THE Comparison_Document SHALL use American English and plain wording, with no marketing language.
4. IF the edit changes the Comparison_Document, THEN THE Comparison_Document SHALL remain valid Markdown that renders without broken table rows.

### Requirement 8: Release handling and commit message

**User Story:** As a maintainer, I want this documentation change committed with a clear message and no version churn, so that the project history stays clean.

#### Acceptance Criteria

1. THE Documentation_Change SHALL NOT modify the `VERSION` value in `mini-harness`.
2. THE Documentation_Change SHALL NOT modify `CHANGELOG.md`.
3. THE Documentation_Change SHALL modify only `TOOL_COMPARISON.md` among the existing tracked repository files, and SHALL add only the files under `.kiro/specs/add-kiro-to-tool-comparison/`.
4. WHEN the Documentation_Change is committed, THE Commit_Message SHALL begin with a subject line of at most 72 characters that states the change, such as "docs: add Kiro-CLI to TOOL_COMPARISON".
5. WHEN the Documentation_Change is committed, THE Commit_Message SHALL include a body that lists the added column, the updated opening section, and the updated takeaways.
