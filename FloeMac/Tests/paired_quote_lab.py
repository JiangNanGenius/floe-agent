# SPDX-License-Identifier: MPL-2.0
"""Launch a temporary OTA Debug host. Pair only through the visible settings UI."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread
import json
import os
import re
import subprocess
import sys
import time


class QuoteFixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= 2_000_000:
            self.send_error(400)
            return
        request = json.loads(self.rfile.read(size))
        model = request["model"]
        scenario = model.removeprefix("quote-lab-")
        if scenario not in ("approval", "question", "stream"):
            self.send_error(400)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def send(delta, reason=None):
            frame = {"id": model, "object": "chat.completion.chunk", "model": model,
                     "choices": [{"index": 0, "delta": delta, "finish_reason": reason}]}
            self.wfile.write(("data: " + json.dumps(frame) + "\n\n").encode())
            self.wfile.flush()

        try:
            messages = request["messages"]
            done = {m.get("tool_call_id") for m in messages if m["role"] == "tool"}
            if any("Create only a task title" in str(m.get("content")) for m in messages if m["role"] == "system"):
                send({"role": "assistant", "content": "Quote Lab " + scenario})
                send({}, "stop")
            elif scenario == "stream":
                send({"role": "assistant", "content": "Quote Lab live\n"})
                for i in range(600):
                    time.sleep(0.5)
                    send({"content": f"Step {i + 1}\n"})
                send({}, "stop")
            elif scenario in done or not request.get("tools"):
                send({"role": "assistant", "content": "Quote Lab · task ended"})
                send({}, "stop")
            else:
                names = {re.sub("[^a-z]", "", t["function"]["name"].lower()): t["function"]["name"]
                         for t in request["tools"]}
                if scenario == "question":
                    tool = "user.ask"
                    args = {"waitPolicy": "required", "questions": [{"question": "Which output?", "selection": "single",
                            "options": [{"id": "report", "label": "Report"}, {"id": "notes", "label": "Notes"}]}]}
                else:
                    tool = "exec.shell"
                    args = {"command": "echo Approved > lab-choice.txt", "access": "workspace"}
                name = names.get(tool.replace(".", ""))
                step = scenario
                if not name:
                    step = "find-" + scenario
                    name, args = names.get("toolssearch"), {"query": tool}
                if not name or step in done:
                    send({"role": "assistant", "content": "Fixture tool unavailable"}, "stop")
                else:
                    send({"role": "assistant", "tool_calls": [{"index": 0, "id": step, "type": "function",
                         "function": {"name": name, "arguments": json.dumps(args)}}]})
                    send({}, "tool_calls")
            self.wfile.write(b"data: [DONE]\n\n")
        except (BrokenPipeError, ConnectionResetError):
            return


def main(app, directory):
    directory.mkdir(mode=0o700, parents=True, exist_ok=False)
    report = directory / "status.json"
    with ThreadingHTTPServer(("127.0.0.1", 0), QuoteFixture) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            command = [str(app / "Contents/MacOS/Floe Agent"), "--android-quote-lab-only",
                       "--project-task-fixture", f"http://127.0.0.1:{server.server_port}/v1",
                       "--unified-smoke-report", str(report)]
            subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, check=True, env={**os.environ, "TMPDIR": str(directory)})
        finally:
            server.shutdown()


if __name__ == "__main__":
    main(*(Path(a).resolve() for a in sys.argv[1:]))
