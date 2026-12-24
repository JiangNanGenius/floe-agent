# SPDX-License-Identifier: MPL-2.0
"""Local workbench and inspector checks. Only synthetic temporary folders."""
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import uuid

import office_fixtures


app, out = [Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
for language in ("zh", "en"):
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        store = Path(tmp) / ("FloeSmoke-" + profile)
        root = Path(tmp) / "Alpha" / "Studio"
        other = Path(tmp) / "Beta" / "Studio"
        root.parent.mkdir()
        other.mkdir(parents=True)
        office_fixtures.build(root)
        (root / "Keep.txt").write_text("Keep")
        (root / "Folder").mkdir()
        (root / "Alias").symlink_to(other, target_is_directory=True)
        leaf = "新资料" if language == "zh" else "Research"

        def contents():
            return {p: p.read_bytes() if p.is_file() else None for p in root.rglob("*")}

        before = contents()
        for phase in ("stage", "reopen"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_NEW_FOLDER=language,
                       FLOE_NEW_FOLDER_PHASE=phase)
            try:
                child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=65)
                if (store / "failure.log").exists():
                    raise SystemExit((store / "failure.log").read_text())
                assert child.returncode == 0
                assert contents() == {**before, root / leaf: None, root / "Folder" / leaf: None}
                assert not list(other.iterdir()) and (root / "Alias").is_symlink()
                assert (root / leaf).is_dir() and (root / "Folder" / leaf).is_dir()
                with sqlite3.connect(store / "desktop.sqlite") as db:
                    assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                    for table in ("device_runs", "pending_inputs", "messages"):
                        assert db.execute(f"SELECT count(*) FROM {table}").fetchone() == (0,)
                db.close()
                print("PASS", language, phase, "only two empty folders, originals and SQLite intact, no new activity")
            finally:
                log = store / (phase + ".log")
                if log.exists():
                    print(log.read_text(), end="")
