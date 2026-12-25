# SPDX-License-Identifier: MPL-2.0
"""Render two isolated task readers with local static responses and no network."""
from pathlib import Path
import os
import sqlite3
import subprocess
import sys
import tempfile
import uuid

app, out = [Path(x).resolve() for x in sys.argv[1:3]]
attached = sys.argv[3:] == ["--attached"]
out.mkdir(parents=True, exist_ok=True)
for language in ("zh", "en"):
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        root = Path(tmp) / ("FloeSmoke-" + profile)
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                   FLOE_TEST_IMAGES=str(out), FLOE_TEST_MESSAGE_LINKS=language)
        if attached:
            (Path(tmp) / "A" / "Studio").mkdir(parents=True)
            (Path(tmp) / "B" / "Studio").mkdir(parents=True)
            source = Path(tmp) / "A" / "Studio" / "Keep.txt"
            source.write_bytes(b"KEEP-ORIGINAL")
        try:
            for phase in (("stage","reopen") if attached else ("normal",)):
                if attached:
                    env["FLOE_TEST_QUOTE_ATTACHMENT"] = phase
                child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=55)
                if (root / "failure.log").exists():
                    raise SystemExit((root / "failure.log").read_text(encoding="utf-8"))
                assert child.returncode == 0
                if attached:
                    assert source.read_bytes() == b"KEEP-ORIGINAL"
            with sqlite3.connect(root / "desktop.sqlite") as db:
                assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                assert db.execute("SELECT count(*) FROM device_runs").fetchone() == ((1,) if attached else (0,))
                assert db.execute("SELECT count(*) FROM pending_inputs").fetchone() == (0,)
                assert db.execute("SELECT count(*) FROM messages").fetchone() == ((2,) if attached else (18,))
            db.close()
            print("PASS", language, "original intact, no new turn or queue" if attached else
                  "unchanged messages, no runs or queued inputs")
        finally:
            if (root / "links.log").exists():
                print((root / "links.log").read_text(encoding="utf-8"), end="")
