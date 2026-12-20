# SPDX-License-Identifier: MPL-2.0
"""Resume a length-limited answer through the real Mac runtime, preserving the composer."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
from threading import Thread
from time import sleep


class StreamingFixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        model = request["model"]
        prefixes = {"performance-history": "HISTORY", "performance-other": "OTHER", "draft-stream": "DRAFT"}
        if model not in prefixes:
            self.send_error(400)
            return
        prefix = prefixes[model]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def send(delta, reason=None):
            frame = {"id": model, "object": "chat.completion.chunk", "model": model,
                     "choices": [{"index": 0, "delta": delta, "finish_reason": reason}]}
            self.wfile.write(("data: " + json.dumps(frame) + "\n\n").encode())
            self.wfile.flush()

        try:
            follow = self.server.turns > 0
            self.server.turns += 1
            if follow:
                messages = json.dumps(request["messages"])
                self.server.valid = ("PART_ONE" in messages and "Continue that exact reply" in messages
                                     and "Unsent follow-up" not in messages and "Not sent" not in messages)
            send({"role": "assistant", "content": "PART_TWO" if follow else "PART_ONE"})
            send({}, "stop" if follow else "length")
            self.wfile.write(b"data: [DONE]\n\n")
        except (BrokenPipeError, ConnectionResetError):
            return


def main(app, evidence):
    evidence.mkdir(parents=True)
    contents = app / "Contents"
    binary = contents / "MacOS" / plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleExecutable"]
    with ThreadingHTTPServer(("127.0.0.1", 0), StreamingFixture) as server:
        server.turns = 0
        server.valid = False
        Thread(target=server.serve_forever, daemon=True).start()
        report = evidence / "app.json"
        command = [str(binary), "--truncated-answer-only", "--project-task-fixture",
                   f"http://127.0.0.1:{server.server_port}/v1", "--unified-smoke-report", str(report)]
        try:
            with (evidence / "app.log").open("wb") as log:
                subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=70)
        finally:
            server.shutdown()
    result = json.loads(report.read_bytes())
    print(json.dumps(result, indent=2))
    assert server.turns == 2 and server.valid, server.turns
    assert len(result) == 9 and all(value is True for value in result.values()), result

if __name__ == "__main__":
    main(*(Path(value) for value in sys.argv[1:]))
