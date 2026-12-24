# SPDX-License-Identifier: MPL-2.0
"""Real local send, process restart and attachment preview in an isolated profile."""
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


class Model(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        data = self.rfile.read(int(self.headers["Content-Length"]))
        assert b"attachment-snapshot" in data and b"LocalFiles" not in data
        assert b"private-subdirectory" not in data and b"FloeSmoke-" not in data
        self.server.calls += 1
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta, finish in ((dict(content="Attachments received."), None), ({}, "stop")):
            chunk = dict(id="fixture", object="chat.completion.chunk", created=1, model="fixture",
                         choices=[dict(index=0, delta=delta, finish_reason=finish)])
            self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())


app, out = [Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server, tempfile.TemporaryDirectory() as tmp:
    profile = uuid.uuid4().hex
    root = Path(tmp) / ("FloeSmoke-" + profile)
    server.calls = 0
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        for reopen in ("0", "1"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_HISTORY_PORT=str(server.server_port),
                       FLOE_HISTORY_REOPEN=reopen)
            child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=70)
            if (root / "failure.log").exists():
                raise SystemExit((root / "failure.log").read_text(encoding="utf-8"))
            assert child.returncode == 0 and server.calls == 1
            with sqlite3.connect(root / "desktop.sqlite") as db:
                assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                assert db.execute("PRAGMA foreign_key_check").fetchall() == []
                assert db.execute("SELECT count(*) FROM pending_files").fetchone() == (0,)
                [(seq, data)] = db.execute("SELECT seq,data FROM history_files").fetchall()
                assert len(data) < 4096 and b"attachment-snapshot" not in data and b"FloeSmoke-" not in data
                assert db.execute("SELECT first_seq FROM device_runs").fetchall() == [(seq,)]
            db.close()
        print("PASS one model call, no source metadata in provider, local index only, run boundary and SQL integrity")
    finally:
        server.shutdown()
        if (root / "history.log").exists():
            print((root / "history.log").read_text(encoding="utf-8"), end="")
