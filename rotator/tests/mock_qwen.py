#!/usr/bin/env python3
"""Offline mock of the Qwen (DashScope compatible-mode) chat endpoint.

    python3 rotator/tests/mock_qwen.py 9381        # or MOCK_PORT=9381

POST /compatible-mode/v1/chat/completions answers an OpenAI-shaped 200 whose
"model" echoes the request. Environment knobs (all re-read per request):
    MOCK_EXHAUSTED=a,b       model ids that get the 403 quota error
    MOCK_EXHAUSTED_FILE=path same, one id per line or comma-separated
    MOCK_ALWAYS_EXHAUSTED=1  every model gets the 403 quota error
    MOCK_FORCE_STATUS=500    reply with this status ...
    MOCK_FORCE_BODY='...'    ... and this raw body (pass-through tests)
    MOCK_CONTROL_FILE=path   per-request JSON {status,body}; overrides FORCE_* when present
    MOCK_FORCE_BODY_FILE=path  if the file exists, reply (status MOCK_FORCE_STATUS
                             or 200) with its raw bytes; re-read per request
    MOCK_LOG=path            append one JSON line per request:
                             {path, model, headers, body}
"""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

QUOTA = ('[API Error: 403 The free quota has been exhausted. To continue '
         'accessing the model on a paid basis, please complete your payment '
         'information \uff08or disable the "use free tier only" mode in the '
         'management console if already completed).')
PATHS = {
    "/compatible-mode/v1/chat/completions",
    "/compatible-mode/v1/embeddings",
}


def exhausted_ids():
    ids = os.environ.get("MOCK_EXHAUSTED", "")
    f = os.environ.get("MOCK_EXHAUSTED_FILE")
    if f and os.path.exists(f):
        with open(f) as fh:
            ids += "," + fh.read().replace("\n", ",")
    return {i.strip() for i in ids.split(",") if i.strip()}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        print(f"[mock_qwen] {self.command} {self.path}", file=sys.stderr, flush=True)

    def _send(self, code, raw: bytes):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode("utf-8", "replace")
        if self.path not in PATHS:
            return self._send(404, b'{"error":{"message":"not found"}}')
        try:
            req = json.loads(body)
            model = req.get("model", "") if isinstance(req, dict) else ""
        except ValueError:
            req, model = None, ""
        log = os.environ.get("MOCK_LOG")
        if log:
            with open(log, "a") as fh:
                fh.write(json.dumps({"path": self.path, "model": model,
                                     "headers": dict(self.headers.items()),
                                     "body": body}) + "\n")
        if req is None:
            return self._send(400, b'{"error":{"message":"invalid JSON"}}')
        ctl = os.environ.get("MOCK_CONTROL_FILE")  # JSON {"status":N,"body":"raw"}, re-read per request
        if ctl and os.path.exists(ctl):
            with open(ctl) as fh:
                c = json.load(fh)
            return self._send(int(c["status"]), str(c.get("body", "")).encode())
        bf = os.environ.get("MOCK_FORCE_BODY_FILE")  # raw bytes, re-read per request
        if bf and os.path.exists(bf):
            with open(bf, "rb") as fh:
                return self._send(int(os.environ.get("MOCK_FORCE_STATUS") or 200), fh.read())
        if os.environ.get("MOCK_FORCE_STATUS"):
            return self._send(int(os.environ["MOCK_FORCE_STATUS"]),
                              os.environ.get("MOCK_FORCE_BODY", "").encode())
        if os.environ.get("MOCK_ALWAYS_EXHAUSTED") == "1" or model in exhausted_ids():
            err = {"error": {"message": QUOTA, "type": "AllocationQuota.FreeTierOnly",
                             "code": "AllocationQuota.FreeTierOnly"}}
            return self._send(403, json.dumps(err, ensure_ascii=False).encode())
        if self.path.endswith("/embeddings"):
            resp = {"object": "list", "model": model,
                    "data": [{"object": "embedding", "index": 0, "embedding": [0.1, 0.2, 0.3]}],
                    "usage": {"prompt_tokens": 4, "total_tokens": 4}}
            return self._send(200, json.dumps(resp).encode())
        resp = {"id": "chatcmpl-mock", "object": "chat.completion", "model": model,
                "choices": [{"index": 0, "finish_reason": "stop",
                             "message": {"role": "assistant", "content": f"ok from {model}"}}],
                "usage": {"prompt_tokens": 5, "completion_tokens": 3, "total_tokens": 8}}
        self._send(200, json.dumps(resp).encode())


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("MOCK_PORT", "9381"))
    print(f"[mock_qwen] listening on 127.0.0.1:{port}", file=sys.stderr, flush=True)
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
