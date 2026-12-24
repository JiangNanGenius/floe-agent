# SPDX-License-Identifier: MPL-2.0
"""Only synthetic files and a fresh isolated profile. No model or external app."""
from pathlib import Path
import os
import sqlite3
import subprocess
import sys
import tempfile
import uuid

import office_fixtures


app, out = [Path(p).resolve() for p in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
for language in ("zh", "en"):
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        dbroot = Path(tmp) / ("FloeSmoke-" + profile)
        folder = Path(tmp) / "Studio"
        office_fixtures.build(folder)
        (folder / "Keep.txt").write_text("OnlyInBody")
        (folder / "报价-Delta.txt").write_text("Selected item")
        (folder / "Other.txt").write_text("Not selected")
        (folder / "Region").mkdir()
        office_fixtures.build(folder / "Region" / "Alpha")
        (folder / "Region" / "Alpha" / "Local.txt").write_text("Nested")
        (folder / "Subfolder").mkdir()
        (folder / "Subfolder" / "OnlyInBody.txt").write_text("Not in root")

        def files():
            return {p: p.read_bytes() for p in folder.rglob("*") if p.is_file()}

        original = files()
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                   FLOE_TEST_IMAGES=str(out), FLOE_TEST_FOLDER_FILTER=language)
        try:
            child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=70)
            if (dbroot / "failure.log").exists():
                raise SystemExit((dbroot / "failure.log").read_text())
            assert child.returncode == 0 and original == files()
            with sqlite3.connect(dbroot / "desktop.sqlite") as db:
                assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                for table in ("device_runs", "pending_inputs", "messages"):
                    assert db.execute(f"SELECT count(*) FROM {table}").fetchone() == (0,)
            db.close()
            print("PASS", language, "project bytes unchanged, SQLite intact, no messages, runs or queued inputs")
        finally:
            if (dbroot / "folder.log").exists():
                print((dbroot / "folder.log").read_text(), end="")
