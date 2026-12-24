# SPDX-License-Identifier: MPL-2.0
"""Isolated folder selection, durable draft, local-only send after restart."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import uuid

import office_fixtures


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.calls += 1
        text = json.dumps(request["messages"])
        assert all(text.count(word) == 1 for word in ("KEEP-MARKER", "FIRST-MARKER", "LAST-MARKER"))
        assert not any(word in text for word in ("HIDDEN-MARKER", "CHANGED-MARKER", "OTHER-MARKER", "FloeSmoke-"))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta, finish in ((dict(content="Selection received."), None), ({}, "stop")):
            chunk = dict(id="fixture", object="chat.completion.chunk", created=1, model="fixture",
                         choices=[dict(index=0, delta=delta, finish_reason=finish)])
            self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())


app, out = [Path(p).resolve() for p in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        for language in ("zh", "en"):
            with tempfile.TemporaryDirectory() as tmp:
                profile = uuid.uuid4().hex
                store = Path(tmp) / ("FloeSmoke-" + profile)
                root = Path(tmp) / "Studio"
                office_fixtures.build(root)
                (root / "Child").mkdir()
                (root / "Child" / "A-quote.txt").write_text("OTHER-MARKER")
                for name, value in (("Keep.txt", "KEEP"), ("A-quote.txt", "FIRST"), ("B-note.md", "HIDDEN"),
                                    ("C-quote.txt", "LAST"), ("Remove.txt", "REMOVED")):
                    (root / name).write_text(value + "-MARKER")
                (root / "Limit.txt").write_bytes(b"a" * (8 * 1024 * 1024 - 1))
                (root / "Invalid.bin").write_bytes(bytes([0, 255]))
                with (root / "Huge.txt").open("wb") as f:
                    f.truncate(8 * 1024 * 1024 + 1)
                doc = (root / "Report.docx").read_bytes()
                server.calls = 0
                for phase in ("stage", "send"):
                    env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                               FLOE_TEST_IMAGES=str(out), FLOE_TEST_MULTI_PORT=str(server.server_port),
                               FLOE_MULTI_PHASE=phase, FLOE_MULTI_LANGUAGE=language)
                    try:
                        child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=75)
                        if (store / "failure.log").exists():
                            raise SystemExit((store / "failure.log").read_text())
                        assert child.returncode == 0 and server.calls == int(phase == "send")
                        assert (root / "Report.docx").read_bytes() == doc
                        with sqlite3.connect(store / "desktop.sqlite") as db:
                            assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                            assert db.execute("SELECT count(*) FROM pending_inputs").fetchone() == (0,)
                            assert db.execute("SELECT count(*) FROM device_runs").fetchone() == (server.calls,)
                        db.close()
                        print("PASS", language, phase, "expected provider count, intact database and original document")
                    finally:
                        log = store / (phase + ".log")
                        if log.exists():
                            print(log.read_text(), end="")
    finally:
        server.shutdown()
