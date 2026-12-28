# Bugfix Requirements Document

## Introduction

In the interactive REPL, `ui_prompt_status` (in `lib/ui.sh`) prints the dimmed status line (`session <id> | profile <profile> | model <model> ... | workspace <ws>  (type /help)`) directly above each `> ` prompt. The status line sits flush against the end of the model's reply, so the reply text, the status line, and the prompt run together and are hard to tell apart. The user wants a horizontal rule printed both above and below the status line, so the status line and prompt form a visually distinct block.

Affected code: `ui_prompt_status` in `lib/ui.sh`, called before each interactive `> ` prompt in `mini-harness`. The status line text itself (`ui_status_line`) is correct and unchanged.

## Bug Analysis

### Current Behavior (Defect)

At an interactive prompt, the status line is printed with no separator before or after it:

```
Hello! How can I assist you today?
session 27 | profile OLLAMA | model coding-qwen3.5:2b | workspace /home/ai-dev/projects/mini-harness  (type /help)
>
```

1.1 WHEN the REPL shows the per-prompt status line on an interactive terminal THEN the system prints no rule line above the status line, so the status line runs directly into the end of the preceding reply
1.2 WHEN the REPL shows the per-prompt status line on an interactive terminal THEN the system prints no rule line below the status line, so the status line runs directly into the `> ` prompt

### Expected Behavior (Correct)

At an interactive prompt, a rule line is printed above and below the status line:

```
Hello! How can I assist you today?
--------------------------------------------------------
session 27 | profile OLLAMA | model coding-qwen3.5:2b | workspace /home/ai-dev/projects/mini-harness  (type /help)
--------------------------------------------------------
>
```

The rule is made of hyphen characters (`-`) and is styled like the status line (dimmed, and plain when `NO_COLOR` is set). Its width is the terminal width, with a fallback of 80 columns when the width cannot be determined.

2.1 WHEN the REPL shows the per-prompt status line on an interactive terminal THEN the system SHALL print one rule line immediately above the status line
2.2 WHEN the REPL shows the per-prompt status line on an interactive terminal THEN the system SHALL print one rule line immediately below the status line, directly before the `> ` prompt
2.3 WHEN the REPL prints a rule line THEN the system SHALL build it from `-` characters and size it to the terminal width, falling back to 80 columns when the width is unknown
2.4 WHEN the REPL prints a rule line THEN the system SHALL style it the same way as the status line, dimmed on a color terminal and unstyled when `NO_COLOR` is set

### Unchanged Behavior (Regression Prevention)

3.1 WHEN `PROMPT_STATUS` is `0` THEN the system SHALL CONTINUE TO print no status line and no rule lines
3.2 WHEN `PROMPT_STATUS` is `auto` and stdin or stderr is not a terminal, or `TERM` is `dumb`, THEN the system SHALL CONTINUE TO print nothing before the prompt
3.3 WHEN `PROMPT_STATUS` is `1` THEN the system SHALL CONTINUE TO print the status line even without a terminal, and SHALL also print the two rule lines around it
3.4 WHEN the status line is printed THEN the system SHALL CONTINUE TO use the text produced by `ui_status_line`, including the `| thinking <level>` segment when thinking is set
3.5 WHEN the status block is printed THEN the system SHALL CONTINUE TO write it to stderr and the `> ` prompt SHALL CONTINUE TO be read from stdin, so piped stdout is unaffected
3.6 WHEN the startup banner is shown THEN the system SHALL CONTINUE TO print the banner and its single-line status header exactly as before, with no rule lines added
3.7 WHEN one-shot mode runs a prompt from the command line THEN the system SHALL CONTINUE TO print no status line and no rule lines
