#!/usr/bin/env python3
"""Offline mock of an OpenAI-compatible /v1/chat/completions endpoint.

Lets you develop and test the harness with zero tokens and no network:

    python3 scripts/mock_llm.py --port 9371 --model mock-a-8b
    python3 scripts/mock_llm.py --port 9372 --model mock-b-70b

Magic words in the last user message (for testing specific paths):
    TOOL:  -> the reply is a fenced ```tool block. If the text after
              "TOOL:" parses as a JSON object with a "name" key, it is
              used verbatim as the call (any tool, e.g.
              'TOOL: {"name":"edit_file","args":{...}}'); otherwise it
              becomes the cmd of a bash_exec call (e.g. "TOOL: echo hi")
    PARAMS: -> the reply is a JSON dump of every request field except
              "messages" (sampling-knob / rename-map testing)
    FAIL:  -> responds HTTP 500 (transport error-path testing)
    RETRY: <n>  -> the first n identical requests get HTTP 429 with a
              "Retry-After: 1" header, then the request succeeds
              (retry/backoff testing)
    RETRY5: <n> -> same, but HTTP 500 and no Retry-After (tests the
              exponential-backoff path)

If the request body has "stream": true, the reply is SSE (build step 9):
three data: chunks carrying the content (reasoning in the first, usage
in the last), then data: [DONE].

Every reply carries a reasoning_content field so thinking capture is
exercised. The reply echoes the last user message, so request contents
are visible in the transcript. GET /v1/models serves a small catalog
(for /models and favorites testing).
"""
import argparse
import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def model_catalog(model: str):
    base = model.rsplit("-", 1)[0] if "-" in model else model
    return [model, f"{base}-mini", f"{base}-nano", f"{base}-micro"]


def make_handler(model: str):
    class Handler(BaseHTTPRequestHandler):
        # RETRY:/RETRY5: countdown state, keyed by the exact last user
        # message (the harness re-sends identical payloads on retries,
        # so the key makes "fail n times, then succeed" deterministic)
        retry_counts = {}

        def log_message(self, fmt, *args):  # quieter default logging
            print(f"[mock {model}] {self.command} {self.path}", flush=True)

        def _send_json(self, code: int, obj: dict):
            payload = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def _retry_word(self, last_user: str):
            """RETRY:/RETRY5: -> (attempts still failing, status code)."""
            for word, code in (("RETRY:", 429), ("RETRY5:", 500)):
                if word in last_user:
                    rest = last_user.split(word, 1)[1].strip()
                    try:
                        n = int(rest.split()[0])
                    except (ValueError, IndexError):
                        n = 1
                    remaining = type(self).retry_counts.get(last_user, n)
                    type(self).retry_counts[last_user] = remaining - 1
                    return remaining, code
            return 0, 0

        def _send_sse(self, model_id: str, content: str, raw_len: int):
            # three data: chunks (reasoning first, usage last), then DONE.
            # HTTP/1.0 + no Content-Length: EOF delimits the stream.
            n = max(1, (len(content) + 2) // 3)
            parts = [content[i:i + n] for i in range(0, len(content), n)] or [""]
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            for i, part in enumerate(parts):
                delta = {"role": "assistant", "content": part}
                if i == 0 and "NOREASON:" not in content:
                    rkey = "reasoning" if "REASON_ALT:" in content else "reasoning_content"
                    delta[rkey] = \
                        "(mock thinking) considering the request briefly."
                chunk = {"id": "mock-stream", "object": "chat.completion.chunk",
                         "model": model_id,
                         "choices": [{"index": 0, "delta": delta}]}
                if i == len(parts) - 1:
                    chunk["usage"] = {"prompt_tokens": max(1, raw_len // 4),
                                      "completion_tokens": 16}
                self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
                self.wfile.flush()
                time.sleep(0.02)
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()

        def do_POST(self):
            if not self.path.endswith("/chat/completions"):
                self.send_error(404, "unknown path")
                return
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) or b"{}"
            try:
                body = json.loads(raw)
            except json.JSONDecodeError:
                self.send_error(400, "invalid JSON")
                return
            messages = body.get("messages", [])
            last_user = next(
                (m.get("content", "") for m in reversed(messages)
                 if m.get("role") == "user"), "")

            if "FAIL:" in last_user:
                self._send_json(500, {"error": "mock failure"})
                return

            remaining, code = self._retry_word(last_user)
            if remaining:
                payload = json.dumps({"error": f"mock transient {code}"}).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                if code == 429:
                    self.send_header("Retry-After", "1")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return

            if "PARAMS:" in last_user:
                # echo every non-message request field, so the harness can
                # prove what its sampling/extra/rename merge actually sent
                content = json.dumps(
                    {k: v for k, v in body.items() if k != "messages"})
            elif "TOOL:" in last_user:
                # text after TOOL: is either a full call JSON object (any
                # tool) or the cmd of a bash_exec call (defaults to a
                # harmless echo) — e.g. "TOOL: echo hi"
                rest = last_user.split("TOOL:", 1)[1].strip()
                call = None
                try:
                    parsed = json.loads(rest)
                    if isinstance(parsed, dict) and "name" in parsed:
                        call = parsed
                except ValueError:
                    pass   # not JSON: treat the text as a bash_exec cmd
                if call is None:
                    call = {"name": "bash_exec",
                            "args": {"cmd": rest or "echo tool-was-here"}}
                content = "```tool\n" + json.dumps(call) + "\n```"
            else:
                auth = "yes" if self.headers.get("Authorization") else "no"
                content = (f"mock-reply from {model} "
                           f"(auth={auth}): {last_user}")

            if body.get("stream"):
                self._send_sse(body.get("model", model), content, len(raw))
                return

            self._send_json(200, {
                "id": "mock", "object": "chat.completion",
                "model": body.get("model", model),
                "choices": [{
                    "index": 0,
                    "message": {
                        "role": "assistant",
                        "content": content,
                        "reasoning_content":
                            "(mock thinking) considering the request briefly.",
                    },
                    "finish_reason": "stop",
                }],
                "usage": {
                    "prompt_tokens": max(1, len(raw) // 4),
                    "completion_tokens": 16,
                },
            })

        def do_GET(self):
            if not self.path.rstrip("/").endswith("/models"):
                self.send_error(404, "unknown path")
                return
            self._send_json(200, {
                "object": "list",
                "data": [{"id": m, "object": "model"}
                         for m in model_catalog(model)],
            })

    return Handler


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--port", type=int, default=9371)
    ap.add_argument("--model", default="mock-a-8b")
    args = ap.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port),
                                 make_handler(args.model))
    print(f"mock LLM '{args.model}' listening on 127.0.0.1:{args.port}",
          flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
