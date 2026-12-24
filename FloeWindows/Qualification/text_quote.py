# SPDX-License-Identifier: MPL-2.0
"""Read-only text quotes from the task inspector. No network or system interaction."""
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
        store = Path(tmp) / ("FloeSmoke-" + profile)
        root = Path(tmp) / "Studio"
        root.mkdir()
        for name, text in {
            "Keep.txt": "Picker only",
            "Notes.md": "\ufeffLine 1\r\n\r\n第二行\nFinal",
            "Large.txt": "Select here\n" + "x" * 32755 + "🚲\nHidden tail",
            "Letters.txt": "汉" * 10923,
            "Restricted.txt": "密钥：",
        }.items():
            (root / name).write_bytes(text.encode())

        (root / "Invalid.txt").write_bytes(b"bad\xffutf8")

        def originals():
            return {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}

        before = originals()
        for phase in ("stage", "reopen"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_TEXT_QUOTE=language,
                       FLOE_TEXT_PHASE=phase)
            try:
                child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=65)
                if (store / "failure.log").exists():
                    raise SystemExit((store / "failure.log").read_text())
                assert child.returncode == 0 and originals() == before
                with sqlite3.connect(store / "desktop.sqlite") as db:
                    assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                    for table in ("device_runs", "pending_inputs", "messages"):
                        assert db.execute(f"SELECT count(*) FROM {table}").fetchone() == (0,)
                db.close()
                print("PASS", language, phase, "unchanged originals, SQLite intact, no run, input queue or messages")
            finally:
                log = store / (phase + ".log")
                if log.exists():
                    print(log.read_text(), end="")
