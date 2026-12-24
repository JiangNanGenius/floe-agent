# SPDX-License-Identifier: MPL-2.0
"""Reopen one synthetic profile. No provider, injected credentials or desktop input."""
from pathlib import Path
import os
import sqlite3
import subprocess
import sys
import tempfile
import uuid

app, out = [Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory() as tmp:
    profile = uuid.uuid4().hex
    root = Path(tmp) / ("FloeSmoke-" + profile)
    for stage in ("zh-wide", "en-compact", "zh-compact", "en-wide"):
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                   FLOE_TEST_IMAGES=str(out), FLOE_TEST_UNSENT=stage)
        child = subprocess.run([app, "--smoke-test"], cwd=tmp, env=env, timeout=45)
        log = root / (stage + ".log")
        if log.exists():
            print(log.read_text(encoding="utf-8"), end="")
        if (root / "failure.log").exists():
            raise SystemExit((root / "failure.log").read_text(encoding="utf-8"))
        assert child.returncode == 0 and log.exists()
        with sqlite3.connect(root / "desktop.sqlite") as db:
            assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
            for table in ("messages", "pending_inputs", "device_grants", "web_runs"):
                assert db.execute("SELECT count(*) FROM " + table).fetchone() == (0,)
            assert db.execute("SELECT count(*) FROM threads").fetchone() == (1,)
            blobs = db.execute("SELECT body FROM unsent_drafts UNION ALL SELECT body FROM composer_drafts").fetchall()
            assert all(t not in b for b, in blobs for t in
                       (b"never-send-file-text", b"transient-only", b"corrupted-overwrite"))
            assert not db.execute("SELECT 1 FROM threads WHERE run IS NOT NULL").fetchall()
        db.close()
        print("PASS", stage, "database intact, no file bytes, transient chat, pending work, grants or runs")
