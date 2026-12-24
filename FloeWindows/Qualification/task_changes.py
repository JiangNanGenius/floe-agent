# SPDX-License-Identifier: MPL-2.0
"""Synthetic workspaces and the existing loopback model. No user files."""
from pathlib import Path
from http.server import ThreadingHTTPServer
import os, sqlite3, subprocess, sys, tempfile, threading, uuid
from workflow import Model
import office_fixtures

app, out = [Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server, tempfile.TemporaryDirectory() as tmp:
    profile = uuid.uuid4().hex
    root = server.root = Path(tmp) / ("FloeSmoke-" + profile)
    folder = root / "A" / "Studio"
    folder.parent.mkdir(parents=True)
    office_fixtures.build(folder)
    office = (folder / "Report.docx").read_bytes()
    server.finished = threading.Event()
    server.seen = []
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        for reopen in ("0","1"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_CHANGES=str(server.server_port),
                       FLOE_CHANGES_REOPEN=reopen)
            child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=70)
            if (root / "failure.log").exists():
                raise SystemExit((root / "failure.log").read_text(encoding="utf-8"))
            assert child.returncode == 0
            assert server.seen == ["local-auto","local-auto","local-deny","local-deny"]
            with sqlite3.connect(root / "desktop.sqlite") as db:
                assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
                assert db.execute("SELECT count(*) FROM threads").fetchone()==(2,)
                assert db.execute("SELECT count(*) FROM pending_inputs").fetchone()==(0,)
            db.close()
        prior = folder.with_name("Studio.prior")
        assert (prior / "Report.docx").read_bytes()==office
        assert (prior / "local-auto.txt").read_text()=="later version"
        assert not (prior / "local-deny.txt").exists()
        records=list((root / "Tasks").rglob("journal.jsonl"))
        assert len(records)==2 and all(len(f.read_text().splitlines())==1 for f in records)
        print("PASS exact model calls, two committed records only, original Office document and later edits intact")
    finally:
        server.finished.set()
        server.shutdown()
        if (root / "changes.log").exists():
            print((root / "changes.log").read_text(encoding="utf-8"), end="")
