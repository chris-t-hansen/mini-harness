# Requirements Document

## Introduction

The `old_version/` folder holds the earliest prototypes of this project: a bash and whiptail chat harness (`mini-harness.sh`), a Python and Textual rewrite with native tool calling (`mini_harness.py`), and a Textual terminal screenshot of the Python version (`mini_harness_screenshot.svg`). These prototypes later grew into the current pure-bash, SQLite-backed `mini-harness` described in the top-level `AGENTS.md`.

This feature adds a `README.md` inside `old_version/`. The README analyzes the old scripts, summarizes what each one does, and explains how the ideas in them evolved into the current harness. The deliverable is documentation only. No script in `old_version/` or elsewhere is modified.

Assumption: the request text ended at "eventually grew into". This spec reads that as "the current `mini-harness` in the repository root".

## Glossary

- **Old_Version_README**: The new file `old_version/README.md` produced by this feature.
- **Old_Version_Folder**: The directory `old_version/` at the repository root.
- **Bash_Prototype**: The file `old_version/mini-harness.sh`, a chat-only harness built on bash, whiptail, curl, and jq.
- **Python_Prototype**: The file `old_version/mini_harness.py`, a Textual-based harness with native OpenAI-style tool calling.
- **Screenshot_Asset**: The file `old_version/mini_harness_screenshot.svg`, a terminal screenshot of the Python_Prototype.
- **Current_Harness**: The present-day `mini-harness` entry point and its `lib/*.sh` modules in the repository root, as specified in `AGENTS.md`.
- **Reader**: A person opening the Old_Version_README to learn how the project began.

## Requirements

### Requirement 1: README file placement and basic form

**User Story:** As a Reader, I want a README inside the old_version folder, so that I can understand that folder without reading the scripts first.

#### Acceptance Criteria

1. THE Old_Version_README SHALL exist at the path `old_version/README.md`.
2. THE Old_Version_README SHALL be written in Markdown.
3. THE Old_Version_README SHALL begin with a title heading that identifies the folder as the archived early versions of mini-harness.
4. THE Old_Version_README SHALL contain a short introduction stating that the files are historical prototypes and that the Current_Harness is the maintained version.
5. THE Old_Version_README SHALL list every file in the Old_Version_Folder, other than the Old_Version_README itself, with a one-line description of each.

### Requirement 2: Bash prototype summary

**User Story:** As a Reader, I want to know what the first bash script does, so that I can see the original core idea.

#### Acceptance Criteria

1. THE Old_Version_README SHALL include a section describing the Bash_Prototype.
2. THE Old_Version_README SHALL state that the Bash_Prototype uses bash, whiptail, curl, and jq.
3. THE Old_Version_README SHALL explain the stateless chat loop in the Bash_Prototype: append the user message to the history, POST the whole history to `/chat/completions`, and append the assistant reply.
4. THE Old_Version_README SHALL state that the Bash_Prototype keeps its conversation history in an in-memory JSON array.
5. THE Old_Version_README SHALL name the Bash_Prototype configuration file location and the settings it saves.
6. THE Old_Version_README SHALL list the Bash_Prototype features visible in its menus, including model picking from `/v1/models`, viewing the conversation, and viewing the raw response.
7. THE Old_Version_README SHALL state that the Bash_Prototype supports chat only and has no tool calling.
8. THE Old_Version_README SHALL explain the whiptail file-descriptor swap `3>&1 1>&2 2>&3` used by the Bash_Prototype and why it is needed.

### Requirement 3: Python prototype summary

**User Story:** As a Reader, I want to know what the Python rewrite added, so that I can see why it was a step forward.

#### Acceptance Criteria

1. THE Old_Version_README SHALL include a section describing the Python_Prototype.
2. THE Old_Version_README SHALL state that the Python_Prototype uses Python with the Textual library and the standard-library `urllib` and `json` modules for HTTP and JSON.
3. THE Old_Version_README SHALL explain the tool-calling loop in the Python_Prototype: request with tool schemas, receive tool calls, approve, execute, append `role:"tool"` results, and re-ask until a reply has no tool calls.
4. THE Old_Version_README SHALL list the tools the Python_Prototype provides: read_file, write_file, edit_file, and run_shell.
5. THE Old_Version_README SHALL describe the approval gate in the Python_Prototype.
6. THE Old_Version_README SHALL list the slash commands the Python_Prototype provides and its configuration file location.
7. THE Old_Version_README SHALL describe how the Python_Prototype moved UI work from whiptail menus to Textual widgets and slash commands.
8. THE Old_Version_README SHALL state that the Python_Prototype runs its network requests in a background thread worker.
9. THE Old_Version_README SHALL state the dependency the Python_Prototype requires (`pip install textual`) and the kind of model it needs (one supporting the OpenAI `tools` API).

### Requirement 4: Screenshot description

**User Story:** As a Reader, I want to see what the Python version looked like, so that I get a feel for the interface.

#### Acceptance Criteria

1. THE Old_Version_README SHALL reference the Screenshot_Asset using a relative Markdown image or link.
2. THE Old_Version_README SHALL state that the Screenshot_Asset depicts the Python_Prototype.
3. THE Old_Version_README SHALL describe in one or two sentences what the Screenshot_Asset shows.

### Requirement 5: Evolution into the current harness

**User Story:** As a Reader, I want to see how the prototypes led to the current harness, so that I understand why the current design looks the way it does.

#### Acceptance Criteria

1. THE Old_Version_README SHALL include a section explaining how the Bash_Prototype and the Python_Prototype grew into the Current_Harness.
2. THE Old_Version_README SHALL include a comparison table covering the Bash_Prototype, the Python_Prototype, and the Current_Harness across language, UI, history storage, tool support, provider configuration, and file layout.
3. THE Old_Version_README SHALL state which ideas the Current_Harness kept from the Bash_Prototype, including the stateless-API chat loop, curl and jq transport, and whiptail dialogs.
4. THE Old_Version_README SHALL state which ideas the Current_Harness kept from the Python_Prototype, including tool use, the approval gate, and the file tools.
5. THE Old_Version_README SHALL explain that the Current_Harness returned to pure bash and replaced native tool calling with the text tool protocol, and give the reason stated in `AGENTS.md`.
6. THE Old_Version_README SHALL explain that the Current_Harness replaced the single in-memory or file-based state of the prototypes with SQLite as the transcript, enabling resume, replay, and mid-session provider switching.
7. THE Old_Version_README SHALL state that the Current_Harness replaced the single saved config of the prototypes with named provider profiles in `.env`.
8. THE Old_Version_README SHALL point the Reader to the top-level `README.md`, `AGENTS.md`, and `CHANGELOG.md` for the current design.

### Requirement 6: Accuracy and verifiability

**User Story:** As a maintainer, I want every claim in the README to match the actual scripts, so that the history is trustworthy.

#### Acceptance Criteria

1. THE Old_Version_README SHALL state only facts about the Bash_Prototype and the Python_Prototype that are verifiable from their source code.
2. THE Old_Version_README SHALL state only facts about the Current_Harness that are verifiable from the repository root documentation and source.
3. IF a configuration path, command name, default value, or tool name is mentioned, THEN THE Old_Version_README SHALL use the exact spelling found in the source file.
4. THE Old_Version_README SHALL refer to files by repository-relative paths.
5. THE Old_Version_README SHALL contain no secrets, API keys, or machine-specific absolute paths.

### Requirement 7: Scope and non-interference

**User Story:** As a maintainer, I want this change to be documentation only, so that nothing in the project can break.

#### Acceptance Criteria

1. THE Old_Version_README SHALL be the only new or modified file in the Old_Version_Folder as a result of this feature.
2. WHEN the Old_Version_README is added, THE Bash_Prototype, THE Python_Prototype, and THE Screenshot_Asset SHALL remain byte-identical to their previous contents.
3. WHEN the Old_Version_README is added, THE Current_Harness source files and test suites SHALL remain unmodified.

### Requirement 8: Readability

**User Story:** As a Reader, I want a short, scannable document, so that I can get the history quickly.

#### Acceptance Criteria

1. THE Old_Version_README SHALL use second-level headings to separate the folder overview, the Bash_Prototype, the Python_Prototype, the Screenshot_Asset, and the evolution section.
2. THE Old_Version_README SHALL be no longer than 200 lines.
3. THE Old_Version_README SHALL use plain, direct language and avoid marketing wording.
