# SPDX-License-Identifier: MPL-2.0
"""Exercise the Windows composer with a local-only, controlled SSE provider."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        entries = [m["content"] for m in request["messages"] if m["role"] == "user"]
        last = entries[-1]
        if isinstance(last, list):
            last = last[0]["text"]
        scenario = last.splitlines()[0]
        self.server.seen.append(scenario)
        studio = self.server.root / "Studio"

        def pause(label):
            (studio / (label + "-ready")).touch()
            for _ in range(500):
                if (studio / "release").exists() and label == "first":
                    return
                if self.server.finished.wait(.02):
                    return

        if scenario == "first":
            assert "attachment-snapshot" in last and "must-not-appear" not in last
            pause("first")
            result = "first result"
        elif scenario == "queued":
            result = "queued result"
        elif scenario == "steer-start":
            (studio / "steer-ready").touch()
            time.sleep(.85)
            result = "initial"
        elif scenario == "change direction":
            result = "steered result"
        elif scenario == "stop-start":
            pause("stop")
            return
        else:
            raise ValueError("Unexpected prompt")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta, finish in ((dict(content=result), None), ({}, "stop")):
            chunk = dict(id="fixture", object="chat.completion.chunk", created=1, model="fixture",
                         choices=[dict(index=0, delta=delta, finish_reason=finish)])
            self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")


def main():
    app, images = [Path(x).resolve() for x in sys.argv[1:]]
    images.mkdir(parents=True, exist_ok=True)
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server, tempfile.TemporaryDirectory() as tmp:
        server.finished = threading.Event()
        server.seen = []
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp,
                   FLOE_TEST_FLOW_PORT=str(server.server_port), FLOE_TEST_IMAGES=str(images))
        child = subprocess.Popen([app, "--smoke-test"], env=env, cwd=tmp)
        root = server.root = Path(tmp) / ("FloeSmoke-" + str(child.pid))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            code = child.wait(timeout=60)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
            server.finished.set()
            server.shutdown()
        if (root / "failure.log").exists():
            print("Synthetic prompts",server.seen)
            raise SystemExit((root / "failure.log").read_text(encoding="utf-8"))
        assert code == 0
        print((root / "workflow-passed").read_text(encoding="utf-8"), end="")
        assert server.seen == ["first", "queued", "steer-start", "change direction", "stop-start"], server.seen
        with sqlite3.connect(root / "desktop.sqlite") as db:
            assert db.execute("SELECT preview FROM pending_inputs").fetchall() == [("after cancellation",)]
        db.close()
        print("PASS only expected model calls and surviving unsent input")


if __name__ == "__main__":
    main()
