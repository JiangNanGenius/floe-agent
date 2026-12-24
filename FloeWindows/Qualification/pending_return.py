# SPDX-License-Identifier: MPL-2.0
"""Delay the real question and review fixtures until the inspector is visible."""
from http.server import ThreadingHTTPServer
from pathlib import Path
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import uuid

from workflow import Model


class GatedModel(Model):
    def do_POST(self):
        gate = self.server.root / ("question" if not self.server.seen else "approval")
        for _ in range(800):
            if gate.exists():
                return super().do_POST()
            if self.server.finished.wait(.025):
                return
        raise TimeoutError(gate.name)


app, out = [Path(p).resolve() for p in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
with ThreadingHTTPServer(("127.0.0.1", 0), GatedModel) as server, tempfile.TemporaryDirectory() as tmp:
    profile = uuid.uuid4().hex
    root = server.root = Path(tmp) / ("FloeSmoke-" + profile)
    server.seen = []
    server.finished = threading.Event()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                   FLOE_TEST_IMAGES=str(out), FLOE_TEST_PENDING_RETURN=str(server.server_port))
        child = subprocess.run([app, "--smoke-test"], cwd=tmp, env=env, timeout=65)
        if (root / "failure.log").exists():
            raise SystemExit((root / "failure.log").read_text())
        assert child.returncode == 0
        assert server.seen == ["choices", "local-deny", "local-deny"]
        assert not (root / "Studio" / "local-deny.txt").exists()
        assert (root / "Studio" / "draft.txt").read_text() == "unsent file"
        with sqlite3.connect(root / "desktop.sqlite") as db:
            assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
            assert db.execute("SELECT count(*) FROM pending_inputs").fetchone() == (0,)
        db.close()
        print("PASS exact provider calls, no writes or queued inputs, SQLite integrity")
    finally:
        server.finished.set()
        server.shutdown()
        if (root / "pending.log").exists():
            print((root / "pending.log").read_text(), end="")
