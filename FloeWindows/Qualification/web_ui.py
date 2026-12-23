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
        assert {item["function"]["name"] for item in body["tools"]} == {"user.ask"}
        results = [item["content"] for item in body["messages"] if item["role"] == "tool"]
        if not results:
            delta = {"tool_calls": [{"index": 0, "id": "offline", "type": "function", "function": {
                "name": "user.ask", "arguments": json.dumps({"question": "Which format?"})}}]}
            finish = "tool_calls"
        else:
            assert len(results) == 1 and "Report" in results[0]
            delta, finish = {"content": "Web fixture complete"}, "stop"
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
            raise SystemExit((root / "failure.log").read_text())
        if code or server.turns != 5:
            raise SystemExit(f"WebUI smoke failed, exit {code}, model requests {server.turns}")
        print((root / "web-passed").read_text(), end="")
        print("PASS five local model turns and only the question tool")


if __name__ == "__main__":
    main()
