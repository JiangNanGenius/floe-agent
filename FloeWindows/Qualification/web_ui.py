"""Isolated WebUI host checks. Pairing and bearer data never leave the test process."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading


class LocalModel(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.path == "/v1/chat/completions" and body["model"] == "fixture"
        tools = {t["function"]["name"].replace("_", "."): t["function"]["name"] for t in body["tools"]}
        users = [m["content"] for m in body["messages"] if m["role"] == "user"]
        prompt = users[0][0]["text"] if isinstance(users[0], list) else users[0]
        prompt = prompt.splitlines()[0]
        assert len(users) == 1 and "Desktop-only" not in str(body) and "Hidden fixture" not in str(body)
        access = prompt in {"read", "hidden", "write", "decline", "edit", "revoke", "drift"}
        files = {"workspace.readFile", "workspace.createFile", "workspace.writeFile", "workspace.applyPatch"}
        assert set(tools) == (files | {"user.ask"} if access else {"user.ask"}), (list(tools),access,len(prompt))
        results = [item["content"] for item in body["messages"] if item["role"] == "tool"]
        if prompt == "no-files":
            delta, finish = {"content": "No file tools"}, "stop"
        elif not results:
            if prompt in {"read", "hidden"}:
                name, args = "workspace.readFile", {"path": ".env" if prompt == "hidden" else "note.txt"}
            elif prompt == "edit":
                name, args = "workspace.writeFile", {"path": "written.txt", "content": "Replace"}
            elif access:
                name = "workspace.createFile"
                args = {"path": "written.txt" if prompt == "write" else prompt + ".txt", "content": "Approved"}
            else:
                name, args = "user.ask", {"question": "Which format?"}
            delta = {"tool_calls": [{"index": 0, "id": "offline", "type": "function", "function": {
                "name": tools[name], "arguments": json.dumps(args)}}]}
            finish = "tool_calls"
        else:
            assert len(results) == 1
            if prompt == "read":
                assert "Only Alpha" in results[0] and "Only Beta" not in results[0]
                answer = "Only Alpha"
            elif prompt == "write":
                assert "written.txt" in results[0]
                answer = "Saved"
            elif prompt in {"hidden", "decline", "edit"}:
                assert "操作未执行" in results[0] or "Operation unavailable" in results[0]
                answer = "Blocked"
            else:
                assert "Report" in results[0]
                answer = "Web fixture complete"
            delta, finish = {"content": answer}, "stop"
        self.server.turns += 1
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for part, reason in ((delta, None), ({}, finish)):
            chunk = dict(id="local", object="chat.completion.chunk", model="fixture", created=1,
                         choices=[dict(index=0, delta=part, finish_reason=reason)])
            self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")


def main():
    app, images = [Path(p).resolve() for p in sys.argv[1:]]
    images.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as folder, ThreadingHTTPServer(("127.0.0.1", 0), LocalModel) as server:
        server.turns = 0
        threading.Thread(target=server.serve_forever, daemon=True).start()
        env = dict(os.environ, TEMP=folder, TMP=folder, TMPDIR=folder, FLOE_TEST_IMAGES=str(images),
                   FLOE_TEST_WEB_PORT=str(server.server_port))
        proc = subprocess.Popen([app, "--smoke-test"], cwd=folder, env=env)
        try:
            code = proc.wait(timeout=70)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            server.shutdown()
        root = Path(folder) / ("FloeSmoke-" + str(proc.pid))
        if (root / "failure.log").exists():
            if (root / "web-checks.log").exists():
                print((root / "web-checks.log").read_text(), end="")
            raise SystemExit((root / "failure.log").read_text())
        if code or server.turns != 18:
            raise SystemExit(f"WebUI smoke failed, exit {code}, model requests {server.turns}")
        print((root / "web-passed").read_text(), end="")
        print("PASS 18 local model requests and per-grant tools")


if __name__ == "__main__":
    main()
