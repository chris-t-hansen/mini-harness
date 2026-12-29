# Tool Comparison: `mini-harness` vs. Pi vs. OpenCode vs. Claude Code vs. Antigravity vs. Hermes

A high-level comparison of the toolsets and architectural trade-offs across six AI coding/agent harnesses — ordered with **`mini-harness` first**, followed by the spectrum from radical minimalism to full autonomous agent OS:

- **`mini-harness`** — pure Bash (`bash` + `curl` + `jq` + `sqlite3`) learning harness in this repo.
- **Pi** (`@mariozechner/pi-coding-agent`) — minimal open-source TypeScript/Node terminal coding agent by Mario Zechner.
- **OpenCode** — open-source, provider-agnostic terminal coding agent with granular per-tool permissions.
- **Claude Code** — Anthropic's terminal coding agent with dedicated search, web, subagent, and planning tools.
- **Antigravity** — full-featured agentic coding environment with native async orchestration, web/media tools, and workspace-branched subagents.
- **Hermes Agent** (Nous Research) — always-on general/personal autonomous agent framework with 30+ built-in tools organized into toggleable toolsets.

## Side-by-Side Comparison

| Category | `mini-harness` (`lib/tools.sh`) | Pi | OpenCode | Claude Code | Antigravity (CLI) | Hermes Agent |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Built-in tool count** | **5** | **4** *(+ optional `grep`, `find`, `ls`)* | **~11–12** | **~15+** | **14** | **30+** *(grouped into toggleable toolsets)* |
| **Primary scope** | Portable Bash coding | Minimal terminal coding | Provider-agnostic terminal coding | Full-featured terminal coding | Coding + multi-agent orchestration | Always-on general / personal autonomous agent |
| **Read files** | `read_file` (text, jailed, line numbers) | `read` (text + images) | `read` (text, dir listing, images/PDF) | `Read` (text, images, PDF, notebooks) | `view_file` (text, images, PDF, audio, video) | `read_file` |
| **Create / edit files** | `write_file` (no overwrite by default), `edit_file` (literal find/replace) | `write`, `edit` (exact text replace) | `write`, `edit` (exact string replace) | `Write`, `Edit`, `NotebookEdit` | `write_to_file`, `replace_file_content` | `patch` (file edits/patches) |
| **Dedicated search** | *(via `bash_exec`)* | *(via `bash`, or optional flags)* | `grep`, `glob` | `Grep`, `Glob` | *(via `run_command`; IDE adds search tools)* | *(via `terminal`)* |
| **Run commands** | `bash_exec` (sync, timeout, denylist + approval gate) | `bash` (permissionless by default) | `bash` (`allow`/`ask`/`deny` rules) | `Bash` (sync/background, permission rules + sandbox) | `run_command` (sync/async/daemon/persistent) + `manage_task` | `terminal` (persistent env/cwd), `process_manage`, `execute_code` |
| **Skills & memory** | `use_skill` (`skills/<name>.md`) | Agent Skills (`SKILL.md` via `read`) | `skill` (`SKILL.md`), project rules | `Skill` (`SKILL.md`), `CLAUDE.md`, memory | Reads `SKILL.md` via `view_file` | `memory` (persistent), `session_search`, `skill_manage` (self-authored skills) |
| **Web & browser** | *(none — `curl` via `bash_exec`)* | *(none built-in)* | `webfetch`, `websearch` | `WebFetch`, `WebSearch` | `search_web`, `read_url_content` | `web_search`, `web_extract`, `x_search`, **Chromium CDP** (`browser_exec`, `browser_cdp`, `browser_vault`) |
| **Media & GUI** | *(none)* | Read images | Read images/PDF | Read images/PDF | Read media + `generate_image` | `vision_analyze`, `image_generate`, `text_to_speech`, video tools, **`computer_use`** (desktop GUI) |
| **Subagents & tasks** | *(none)* | *(via TS extensions)* | `task` (subagents), `todowrite` / `todoread` | `Agent` (isolated subagents), task/todo tracking, plan mode | `define_subagent`, `invoke_subagent` (branched workspaces), `manage_subagents`, `send_message` | `delegate_task`, `todo_list` |
| **Timers / cron** | *(none)* | *(none built-in)* | *(none built-in)* | Scheduled/cron tasks (`CronCreate` etc.) | `schedule` (one-shot timers & cron) | `cronjob_manage` |
| **Structured UX** | Terminal / `whiptail` dialogs | TypeScript TUI + extension UI | TUI + `question` tool | TUI + `AskUserQuestion` | `ask_question` (multi-choice modals) | `clarify` + messaging gateways |
| **Extensibility** | Markdown skills + `.env` profiles | TypeScript extensions, custom tools, Pi packages | Custom tools, plugins, MCP | MCP servers, hooks, plugins, skills | MCP servers, plugins, hooks, skills, custom subagents | MCP (`mcp__*`), toolsets, plugins (Home Assistant, Spotify, etc.) |

## Key Takeaways

1. **The invariant core:** Across all six — from 4-tool Pi and 5-tool `mini-harness` up to 30+-tool Hermes — the actual coding loop always comes down to the same nucleus: **read + edit/write + shell**.
2. **Where dedicated tools start appearing:** OpenCode and Claude Code add dedicated **`grep` / `glob`** (faster, safer, and cheaper to approve than arbitrary `bash`), **`webfetch` / `websearch`**, and **subagents**.
3. **Tool-schema tax vs. capability:** `mini-harness` and Pi keep tool definitions tiny (<1k tokens), which makes them work well even with small 2B–8B local models. Larger harnesses like Hermes group tools into toggleable **toolsets** specifically to avoid overwhelming the model's context window.
4. **Protocol & safety:** `mini-harness` is the only one using a **text-fenced ```` ```tool ```` protocol** (portable to models without native function calling) while still shipping a workspace jail, denylist, overwrite guard, and approval gate out of the box.
