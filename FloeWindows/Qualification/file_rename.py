# SPDX-License-Identifier: MPL-2.0
"""Rename verified local files without changing originals. No network or system interaction."""
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import uuid
from zipfile import ZipFile
from xml.etree import ElementTree

import office_fixtures

app, out = [Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
for language in ("zh", "en"):
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        store = Path(tmp) / ("FloeSmoke-" + profile)
        root = Path(tmp) / "Studio"
        office_fixtures.build(root)
        (root / "Keep.txt").write_text("Keep")
        (root / "Saved.txt").write_text("Saved")
        (root / "Earlier.txt").write_text("Earlier")
        (root / "Other.docx").write_bytes(b"Existing")
        (root / "Notes.md").write_bytes(("\ufeff" + "x"*42000 + "正文尾行\r\n").encode())
        renamed = root / ("报价.docx" if language == "zh" else "Quote.docx")

        def originals():
            return {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}

        before = originals()
        for phase in ("stage", "reopen"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_RENAME=language,
                       FLOE_RENAME_PHASE=phase)
            try:
                child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=65)
                if (store / "failure.log").exists():
                    raise SystemExit((store / "failure.log").read_text())
                assert child.returncode == 0
                after = originals()
                expected = dict(before)
                expected[renamed] = expected.pop(root / "Report.docx")
                expected[root / "Updated.md"] = expected.pop(root / "Notes.md")
                assert after == expected
                with ZipFile(renamed) as z:
                    assert z.testzip() is None
                    fields = list(ElementTree.fromstring(z.read("word/document.xml")).itertext())
                    assert fields == ["Report draft"]
                with sqlite3.connect(store / "desktop.sqlite") as db:
                    assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                    for table in ("device_runs", "pending_inputs", "messages"):
                        assert db.execute(f"SELECT count(*) FROM {table}").fetchone() == (0,)
                db.close()
                print("PASS", language, phase, "exactly two renames, contents and SQLite intact, no run, input queue or messages")
            finally:
                log = store / (phase + ".log")
                if log.exists():
                    print(log.read_text(), end="")
