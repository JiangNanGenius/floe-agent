# SPDX-License-Identifier: MPL-2.0
"""Local extension settings and approval isolation with synthetic skill files."""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import uuid

app, out = [Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
for language in ("zh", "en"):
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        folder = Path(tmp) / ("FloeSmoke-" + profile)
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                   FLOE_TEST_IMAGES=str(out), FLOE_TEST_EXTENSION_EDITOR=language)
        try:
            child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=65)
            if (folder/"failure.log").exists():
                raise SystemExit((folder/"failure.log").read_text())
            assert child.returncode == 0
            with sqlite3.connect(folder/"desktop.sqlite") as db:
                assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
                assert db.execute("SELECT count(*) FROM threads").fetchone()==(0,)
                assert db.execute("SELECT count(*) FROM pending_inputs").fetchone()==(0,)
                saved = db.execute("SELECT v FROM preferences WHERE k='settings'").fetchone()[0]
                data = json.loads(saved)
                active, paused = (json.loads(data[k]) for k in ("Extensions", "PausedExtensions"))
                assert [item["name"] for item in active["mcp"]] == ["Docs", "Help"]
                assert len(active["skills"]) == len(paused["skills"]) == 1
                assert paused["mcp"][0]["future"] == "unknown-marker"
                assert db.execute("SELECT count(*) FROM preferences WHERE k LIKE 'key/%'").fetchone()==(0,)
                assert "private=1" not in saved and "Synthetic reference material" not in saved
            db.close()
            print("PASS", language, "no tasks, queued sends or unsaved preferences persisted")
        finally:
            if (folder/"editor.log").exists():
                print((folder/"editor.log").read_text(), end="")
