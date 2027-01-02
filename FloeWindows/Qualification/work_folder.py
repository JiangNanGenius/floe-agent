# SPDX-License-Identifier: MPL-2.0
"""Debug desktop entry, isolated profile, local Swift engine and synthetic approval provider."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import uuid


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.path == "/v1/chat/completions"
        messages = req["messages"]
        text = next(m["content"] for m in messages if m["role"] == "user")
        if isinstance(text, list):
            text = text[0]["text"]
        if req["model"] == "reviewer":
            assert [m["role"] for m in messages] == ["system", "user"] and not req.get("tools")
            action, _ = json.JSONDecoder().raw_decode(text.split("Exact arguments JSON:", 1)[1].lstrip())
            context, _ = json.JSONDecoder().raw_decode(text.split("Action context JSON:",1)[1].lstrip())
            name = context["userRequests"][0]
            if name.startswith("shell-"):
                assert action["host"] == "cmd" and action["command"] == "echo hello" and action["cwd"] == "."
                assert "environment" not in action and "stdin" not in action and "administrator" in action
            else:
                assert action["path"] == name + ".txt" and action["content"] == "sample"
            self.server.seen.append(name)
            name = name.removeprefix("shell-")
            if name == "failure":
                self.send_error(503)
                return
            delta, finish = {"content": json.dumps({"decision": name if name in ("allow", "deny") else "ask"})}, "stop"
        elif messages[-1]["role"] == "tool":
            delta, finish = {"content": "review complete"}, "stop"
        else:
            name = text.splitlines()[0]
            tool = next(t["function"]["name"] for t in req["tools"]
                        if t["function"]["name"].replace("_", ".") == "workspace.createFile")
            args = {"path": name + (".ps1" if name == "high" else ".txt"), "content": "sample"}
            delta = {"tool_calls": [{"index": 0, "id": name, "type": "function",
                                     "function": {"name": tool, "arguments": json.dumps(args)}}]}
            finish = "tool_calls"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for content, reason in ((delta, None), ({}, finish)):
            row = dict(id="fixture", object="chat.completion.chunk", created=1, model=req["model"],
                       choices=[dict(index=0, delta=content, finish_reason=reason)])
            self.wfile.write(("data: " + json.dumps(row) + "\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")


app, images = [Path(x).resolve() for x in sys.argv[1:3]]
images.mkdir(parents=True, exist_ok=True)
for language in ("zh", "en"):
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
        server.seen = []
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            for review in (False, True):
                with tempfile.TemporaryDirectory() as tmp:
                    profile = uuid.uuid4().hex
                    folder = Path(tmp) / ("FloeSmoke-" + profile)
                    env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                               FLOE_TEST_WORK_FOLDER=language, FLOE_TEST_IMAGES=str(images),
                               FLOE_TEST_APPROVAL_PORT=str(server.server_port) if review else "")
                    result = subprocess.run([app, "--smoke-test"], cwd=tmp, env=env, timeout=100)
                    if (folder/"work.log").exists():
                        print(language, (folder/"work.log").read_text(), flush=True)
                    if (folder/"failure.log").exists():
                        raise SystemExit((folder/"failure.log").read_text())
                    assert result.returncode == 0
            assert server.seen == ["allow", "deny", "uncertain", "failure", "stop", "shell-allow", "shell-deny", "shell-uncertain"], server.seen
        finally:
            server.shutdown()
            worker.join()
