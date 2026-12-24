# SPDX-License-Identifier: MPL-2.0
"""One loopback provider and an isolated database reused across two launches."""
from pathlib import Path
from http.server import ThreadingHTTPServer
import os, sqlite3, subprocess, sys, tempfile, threading, uuid
from workflow import Model

app, out = [Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server, tempfile.TemporaryDirectory() as tmp:
    profile = uuid.uuid4().hex
    root = server.root = Path(tmp) / ("FloeSmoke-" + profile)
    server.finished = threading.Event()
    server.seen = []
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        for reopen in ("0","1"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_INSPECTOR=str(server.server_port),
                       FLOE_INSPECTOR_REOPEN=reopen)
            child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=60)
            if (root / "failure.log").exists():
                raise SystemExit((root / "failure.log").read_text(encoding="utf-8"))
            assert child.returncode == 0
            assert server.seen == ["choices","local-deny","local-deny"]
            with sqlite3.connect(root / "desktop.sqlite") as db:
                assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
                assert db.execute("SELECT count(*) FROM inspector_runs").fetchone()==(4,)
                assert db.execute("SELECT count(*) FROM pending_inputs").fetchone()==(0,)
            db.close()
        print("PASS only expected provider calls, no pending inputs and four runs across restart")
    finally:
        server.finished.set()
        server.shutdown()
        if (root / "inspector.log").exists():
            print((root / "inspector.log").read_text(encoding="utf-8"), end="")
