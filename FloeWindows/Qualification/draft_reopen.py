# SPDX-License-Identifier: MPL-2.0
"""Reopen one isolated desktop profile in separate app processes."""
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import uuid


def stage_check(app, images, tmp, profile, stage):
    root = Path(tmp) / ("FloeSmoke-" + profile)
    env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
               FLOE_TEST_IMAGES=str(images), FLOE_TEST_DRAFT_STAGE=stage)
    child = subprocess.run([app, "--smoke-test"], cwd=tmp, env=env, timeout=30)
    if (root / "failure.log").exists():
        raise SystemExit((root / "failure.log").read_text(encoding="utf-8"))
    assert child.returncode == 0
    print((root / (stage + ".passed")).read_text(encoding="utf-8"), end="")
    with sqlite3.connect(root / "desktop.sqlite") as db:
        assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
        rows = list(db.execute("SELECT body FROM composer_drafts"))
        assert len(rows) == {"seed": 3, "reopen": 1, "verify": 2, "final": 1}[stage]
        if stage == "final":
            assert rows == [(b"\x00",)]
        for (body,) in rows:
            for excluded in (b"firstdata", b"untouched", b"transfer pending", b"memory only", b"excluded"):
                assert excluded not in body
        assert db.execute("SELECT count(*) FROM messages").fetchone() == (2,)
    db.close()
    print("PASS", stage, "profile integrity, expected drafts and unchanged history")


if __name__ == "__main__":
    app, images = map(lambda arg: Path(arg).resolve(), sys.argv[1:])
    images.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        for stage in ("seed", "reopen", "verify", "final"):
            stage_check(app, images, tmp, profile, stage)
