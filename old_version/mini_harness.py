#!/usr/bin/env python3
"""
mini-harness.py — the bash+whiptail harness, rewritten in Python + Textual.

Same skeleton, one level deeper. The bash version could only *chat*:

    while true:
        input -> append role:user -> POST /chat/completions -> show reply

This version adds the thing that makes a harness a *coding* harness:
TOOL CALLING. The model no longer just returns text; it can return
"please run read_file / write_file / edit_file / run_shell", the harness
executes it locally, appends the result as a role:"tool" message, and
re-asks the model. That loop is what Claude Code, ZCode, Kimi CLI etc. do.

    while True:
        response = POST /chat/completions (whole history + tool schemas)
        if response contains tool_calls:
            for each tool_call: approve -> execute -> append role:"tool" result
            repeat (model now sees the results)
        else:
            that's the final answer; stop

Other ideas demonstrated (compare with mini-harness.sh):

    whiptail menu/dialogs   -> Textual widgets (RichLog, Input, modal Screen)
    curl + jq               -> urllib + json (stdlib, no extra deps)
    fd swap 3>&1 1>&2 2>&3  -> not needed: Textual owns the whole screen
    background request      -> a thread worker (@work(thread=True))
    settings menu           -> slash commands (/model, /url, /key, ...)
    nothing                 -> the approval gate (y/n/a) real harnesses have

Needs only:  pip install textual
Tested with a tool-capable model via Ollama (qwen3, qwen2.5-coder,
llama3.1+ support the OpenAI "tools" API).
"""
from __future__ import annotations

import json
import os
import subprocess
import threading
import urllib.error
import urllib.request
from dataclasses import dataclass, asdict
from pathlib import Path
from typing import Any

from textual import work
from textual.app import App, ComposeResult
from textual.containers import Vertical
from textual.screen import ModalScreen
from textual.widgets import Footer, Header, Input, RichLog, Static
from rich.text import Text

def config_path() -> str:
    # resolved on every call (not at import) so the env var can override it
    return os.environ.get(
        "MINI_HARNESS_PY_CONFIG", str(Path.home() / ".mini_harness_py.json")
    )

MAX_STEPS = 12          # max tool round-trips per message (loop guard)
REQUEST_TIMEOUT = 120   # seconds
CLIP = 8000             # max characters returned from any tool result


class HarnessError(Exception):
    """A request-level failure (connection, HTTP error, bad JSON)."""


# --------------------------------------------------------------------------
# Configuration — same fields as the bash version's ~/.mini_harness.conf
# --------------------------------------------------------------------------
@dataclass
class Config:
    base_url: str = "http://localhost:11434/v1"
    model: str = "qwen3:4b"
    api_key: str = ""       # Ollama ignores it; cloud APIs need it
    system_prompt: str = (
        "You are a coding assistant. You have tools: read_file, write_file, "
        "edit_file, run_shell. Use them whenever the user asks anything about "
        "files, code, or commands instead of guessing."
    )
    approve_actions: bool = True   # ask y/n before Write/Edit/Shell

    @classmethod
    def load(cls) -> "Config":
        try:
            data = json.loads(Path(config_path()).read_text())
            return cls(**{k: v for k, v in data.items() if k in cls.__dataclass_fields__})
        except Exception:
            return cls()  # first run: defaults

    def save(self) -> None:
        Path(config_path()).write_text(json.dumps(asdict(self), indent=2))


# --------------------------------------------------------------------------
# The four tools. The JSON schema below is *the model-facing API*: the model
# never sees your Python, only these names/descriptions, so they matter.
# --------------------------------------------------------------------------
TOOLS_SCHEMA = [
    {
        "type": "function",
        "function": {
            "name": "read_file",
            "description": "Read a text file from disk. Returns its content.",
            "parameters": {
                "type": "object",
                "properties": {"path": {"type": "string"}},
                "required": ["path"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "write_file",
            "description": "Create or overwrite a text file with content.",
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "content": {"type": "string"},
                },
                "required": ["path", "content"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "edit_file",
            "description": (
                "Replace an exact old_string with new_string in a file. "
                "old_string must match exactly and appear exactly once."
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "old_string": {"type": "string"},
                    "new_string": {"type": "string"},
                },
                "required": ["path", "old_string", "new_string"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "run_shell",
            "description": "Run a shell command and return stdout/stderr.",
            "parameters": {
                "type": "object",
                "properties": {"command": {"type": "string"}},
                "required": ["command"],
            },
        },
    },
]


def _clip(text: str, limit: int = CLIP) -> str:
    if len(text) <= limit:
        return text
    return text[:limit] + f"\n... [truncated, {len(text)} chars total]"


# Each tool takes plain kwargs and returns a plain string. The string is
# appended to the conversation as {"role": "tool", ...} — that is the model's
# only way of seeing what happened. Exceptions become error strings on purpose:
# telling the model "file not found" lets it correct course, just like a human.
def tool_read_file(path: str) -> str:
    p = Path(path).expanduser()
    data = p.read_text(encoding="utf-8", errors="replace")
    return _clip(data)


def tool_write_file(path: str, content: str) -> str:
    p = Path(path).expanduser()
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(content, encoding="utf-8")
    return f"Wrote {len(content)} chars to {p}"


def tool_edit_file(path: str, old_string: str, new_string: str) -> str:
    p = Path(path).expanduser()
    content = p.read_text(encoding="utf-8", errors="replace")
    n = content.count(old_string)
    if n == 0:
        return f"ERROR: old_string not found in {p}"
    if n > 1:
        # Same rule real harnesses use: force the model to give more context
        # so it can't silently edit the wrong spot.
        return f"ERROR: old_string matches {n} times; provide a longer unique string"
    p.write_text(content.replace(old_string, new_string, 1), encoding="utf-8")
    return f"Edited {p}: replaced 1 occurrence"


def tool_run_shell(command: str) -> str:
    # Learning tool, real permissions: shell runs as *you*. That is exactly
    # why the approval gate exists. Real harnesses sandbox further (worktrees,
    # containers, allow-lists).
    try:
        proc = subprocess.run(
            command, shell=True, capture_output=True, text=True, timeout=60
        )
    except subprocess.TimeoutExpired:
        return "ERROR: command timed out after 60s"
    out = f"exit code: {proc.returncode}"
    if proc.stdout:
        out += "\nstdout:\n" + proc.stdout
    if proc.stderr:
        out += "\nstderr:\n" + proc.stderr
    return _clip(out)


TOOL_FUNCS = {
    "read_file": tool_read_file,
    "write_file": tool_write_file,
    "edit_file": tool_edit_file,
    "run_shell": tool_run_shell,
}


# --------------------------------------------------------------------------
# The one API call. urllib instead of curl; jq becomes dict access.
# --------------------------------------------------------------------------
def chat_completion(cfg: Config, messages: list[dict]) -> dict:
    payload = {
        "model": cfg.model,
        "messages": messages,
        "tools": TOOLS_SCHEMA,   # <- what makes this a harness, not a chatbot
        "stream": False,
    }
    headers = {"Content-Type": "application/json"}
    if cfg.api_key:
        headers["Authorization"] = f"Bearer {cfg.api_key}"
    req = urllib.request.Request(
        f"{cfg.base_url.rstrip('/')}/chat/completions",
        data=json.dumps(payload).encode(),
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=REQUEST_TIMEOUT) as r:
            return json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        try:
            detail = json.loads(e.read().decode()).get("error", {}).get("message", "")
        except Exception:
            detail = e.reason
        raise HarnessError(f"HTTP {e.code}: {detail}") from e
    except urllib.error.URLError as e:
        raise HarnessError(f"connection failed: {e.reason}") from e


def extract_reply(resp: dict) -> dict:
    try:
        return resp["choices"][0]["message"]
    except (KeyError, IndexError) as e:
        raise HarnessError(f"unexpected response shape: {e}") from e


# --------------------------------------------------------------------------
# The approval gate. Write/Edit/Shell can affect your system, so the worker
# thread pauses until the UI thread gets an answer from a modal screen.
# 'y' allow once, 'a' allow everything for this session, 'n'/Esc deny.
# A denied call is fed back to the model as an error string — same as
# Claude Code & friends, so the model can change its plan.
# --------------------------------------------------------------------------
class ConfirmScreen(ModalScreen[bool]):
    DEFAULT_CSS = """
    ConfirmScreen { align: center middle; }
    #confirm-box {
        width: 76; max-height: 80%; border: round $accent;
        background: $surface; padding: 1 2;
    }
    """
    BINDINGS = [
        ("y", "allow", "Allow"),
        ("a", "always", "Always (session)"),
        ("n", "deny", "Deny"),
        ("escape", "deny", "Deny"),
    ]

    def __init__(self, summary: str) -> None:
        super().__init__()
        self.summary = summary

    def on_mount(self) -> None:
        # Take focus away from the chat Input on the screen below, otherwise
        # it would swallow y/n/a as ordinary text keystrokes.
        self.set_focus(None)

    def compose(self) -> ComposeResult:
        # Text(...) disables markup parsing: model/tool text may contain
        # square brackets that Rich would otherwise treat as tags.
        with Vertical(id="confirm-box"):
            yield Static(Text("Allow this action?  [y] yes  [a] always  [n] no"))
            yield Static(Text(self.summary))

    def action_allow(self) -> None:
        self.dismiss(True)

    def action_always(self) -> None:
        self.app.allow_all = True   # session-wide skip
        self.dismiss(True)

    def action_deny(self) -> None:
        self.dismiss(False)


# --------------------------------------------------------------------------
# The app.
# --------------------------------------------------------------------------
class MiniHarness(App):
    CSS = """
    #log { height: 1fr; padding: 0 1; }
    #input { dock: bottom; border: round $primary; margin: 0 1; }
    """
    BINDINGS = [("ctrl+q", "quit", "Quit")]

    def __init__(self, cfg: Config | None = None) -> None:
        super().__init__()
        self.cfg = cfg or Config.load()
        self.history: list[dict] = []   # the model-facing memory (same as bash HISTORY)
        self.busy = False
        self.allow_all = False          # set by 'a' in the approval dialog
        self.turn_done = threading.Event()
        self.last_final = ""            # handy for tests

    def compose(self) -> ComposeResult:
        yield Header()
        yield RichLog(id="log", markup=True, wrap=True)
        yield Input(placeholder="Message, or /help for commands", id="input")
        yield Footer()

    def on_mount(self) -> None:
        self.refresh_title()
        log = self.query_one("#log", RichLog)
        log.write(f"[b]Mini Harness (Python + Textual)[/] — {self.cfg.base_url}  model: {self.cfg.model}")
        log.write("[dim]Type /help for commands. Ctrl+Q quits.[/]")
        self.query_one("#input", Input).focus()
        self._reset_history()

    def refresh_title(self) -> None:
        self.title = f"Mini Harness — {self.cfg.model} @ {self.cfg.base_url}"

    def _reset_history(self) -> None:
        self.history = (
            [{"role": "system", "content": self.cfg.system_prompt}]
            if self.cfg.system_prompt
            else []
        )

    # --------------------------- logging helpers --------------------------
    def log_line(self, text: str, style: str = "") -> None:
        self.query_one("#log", RichLog).write(f"{style}{text}" if style else text)

    def log_block(self, label: str, body: str, style: str) -> None:
        self.query_one("#log", RichLog).write(f"{style}[b]{label}[/]\n{Text(body)}")

    # ------------------------ slash commands (UI thread) ------------------
    def on_input_submitted(self, event: Input.Submitted) -> None:
        text = event.value.strip()
        event.input.value = ""
        if not text:
            return
        if text.startswith("/"):
            self._command(text)
            return
        if self.busy:
            self.log_line("[still working — wait for the current turn]", "[red]")
            return
        self.busy = True
        self.turn_done.clear()
        self.run_turn(text)

    def _command(self, text: str) -> None:
        parts = text[1:].split(maxsplit=1)
        cmd, arg = parts[0].lower(), parts[1] if len(parts) > 1 else ""
        if cmd == "help":
            self.log_line(
                "[b]Commands:[/] /model <name>  /url <base_url>  /key <api_key>  "
                "/system <prompt>  /config (show)  /save  /clear  /help  /quit"
            )
        elif cmd == "model" and arg:
            self.cfg.model = arg; self.cfg.save(); self.refresh_title()
            self.log_line(f"model -> {arg}", "[green]")
        elif cmd == "url" and arg:
            self.cfg.base_url = arg; self.cfg.save(); self.refresh_title()
            self.log_line(f"base_url -> {arg}", "[green]")
        elif cmd == "key" and arg:
            self.cfg.api_key = arg; self.cfg.save()
            self.log_line("api_key updated", "[green]")
        elif cmd == "system" and arg:
            self.cfg.system_prompt = arg; self.cfg.save()
            self.log_line("system prompt saved — takes effect after /clear", "[green]")
        elif cmd == "config":
            self.log_line(json.dumps({k: v for k, v in asdict(self.cfg).items()
                                      if k != "api_key"}, indent=2))
        elif cmd == "clear":
            self._reset_history()
            self.log_line("[history cleared]", "[dim]")
        elif cmd == "quit":
            self.exit()
        else:
            self.log_line(f"unknown command: {text} (try /help)", "[red]")

    # --------------------- the agent loop (worker thread) ------------------
    @work(thread=True, exclusive=True)
    def run_turn(self, user_text: str) -> None:  # noqa: D102 — see module docstring
        try:
            self.history.append({"role": "user", "content": user_text})
            self.call_from_thread(self.log_block, "you", user_text, "[bold cyan]")

            for step in range(MAX_STEPS):
                resp = chat_completion(self.cfg, self.history)
                msg = extract_reply(resp)

                tool_calls = msg.get("tool_calls") or []
                if not tool_calls:
                    # No tool request -> this is the final answer. Append it
                    # so /clear-free memory stays correct for the next turn.
                    self.history.append(
                        {"role": "assistant", "content": msg.get("content") or ""}
                    )
                    self.last_final = msg.get("content") or ""
                    self.call_from_thread(self.log_block, "assistant",
                                          self.last_final, "[bold white]")
                    return

                # Append the assistant message verbatim FIRST — the protocol
                # requires the assistant tool_call before any tool results.
                self.history.append(msg)
                for tc in tool_calls:
                    name = tc["function"]["name"]
                    # OpenAI returns arguments as a JSON *string*; some
                    # OpenAI-compatible servers (incl. Ollama) send an object.
                    raw_args = tc["function"].get("arguments") or "{}"
                    try:
                        args = json.loads(raw_args) if isinstance(raw_args, str) else raw_args
                    except json.JSONDecodeError:
                        args = {}
                    summary = f"{name}({json.dumps(args, ensure_ascii=False)})"

                    approved = (
                        self.cfg.approve_actions is False
                        or name == "read_file"
                        or self.allow_all
                        or self._ask_approval(summary)
                    )
                    if approved:
                        self.call_from_thread(self.log_line,
                                              f"[yellow]tool -> {summary}[/]")
                        try:
                            result = TOOL_FUNCS.get(name, lambda **_: "ERROR: unknown tool")(**args)
                        except Exception as e:            # tool failures are content
                            result = f"ERROR: {type(e).__name__}: {e}"
                    else:
                        result = "User denied this action."
                        self.call_from_thread(self.log_line,
                                              f"[yellow]denied -> {summary}[/]")

                    self.call_from_thread(self.log_block, f"tool result ({name})",
                                          result, "[dim green]")
                    self.history.append({
                        "role": "tool",
                        "tool_call_id": tc.get("id", f"call_{step}"),
                        "content": result,
                    })
                # loop continues: the model now sees the tool results

            self.call_from_thread(
                self.log_line, f"[red]stopped after {MAX_STEPS} tool steps[/]")
        except HarnessError as e:
            self.call_from_thread(self.log_line, f"[red]error: {e}[/]")
        except Exception as e:                       # never kill the app from a worker
            self.call_from_thread(self.log_line,
                                  f"[red]internal error: {type(e).__name__}: {e}[/]")
        finally:
            self.busy = False
            self.turn_done.set()

    def _ask_approval(self, summary: str) -> bool:
        """Called from the worker thread: show modal, block until y/n/a."""
        done = threading.Event()
        holder: dict[str, bool] = {}

        def ask_on_ui_thread() -> None:
            self.push_screen(
                ConfirmScreen(summary),
                callback=lambda ok: (holder.__setitem__("v", ok), done.set()),
            )

        self.call_from_thread(ask_on_ui_thread)
        done.wait(timeout=600)
        return holder.get("v", False)


if __name__ == "__main__":
    MiniHarness().run()
