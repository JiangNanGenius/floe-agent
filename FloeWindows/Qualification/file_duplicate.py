# SPDX-License-Identifier: MPL-2.0
"""Duplicate verified local files without changing originals. No network or system interaction."""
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
        suffix = " 副本" if language == "zh" else " copy"
        (root / "Folder").mkdir()
        (root / "Keep.txt").write_text("Keep")
        (root / "Alias.txt").symlink_to("Keep.txt")
        (root / "Notes.md").write_bytes(("\ufeff" + "x"*42000 + "正文尾行\r\n").encode())
        with (root / "Large.bin").open("wb") as handle:
            handle.truncate(8 * 1024 * 1024 + 1)
        (root / f"Report{suffix}.docx").write_bytes(b"Existing")
        (root / f"Report{suffix} 2.docx").mkdir()
        copy = root / f"Report{suffix} 3.docx"
        notes = root / f"Notes{suffix}.md"
        def originals():
            return {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}

        before = originals()
        for phase in ("stage", "reopen"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_DUPLICATE=language,
                       FLOE_DUPLICATE_PHASE=phase)
            try:
                child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=65)
                if (store / "failure.log").exists():
                    raise SystemExit((store / "failure.log").read_text())
                assert child.returncode == 0
                after = originals()
                assert all(after.get(p) == data for p,data in before.items())
                assert after.keys() - before.keys() == {copy, notes}
                assert copy.read_bytes() == before[root / "Report.docx"]
                assert notes.read_bytes() == before[root / "Notes.md"]
                assert (root / "Alias.txt").is_symlink() and (root / f"Report{suffix} 2.docx").is_dir()
                with ZipFile(copy) as z:
                    assert z.testzip() is None
                    fields = list(ElementTree.fromstring(z.read("word/document.xml")).itertext())
                    assert fields == ["Report draft"]
                with sqlite3.connect(store / "desktop.sqlite") as db:
                    assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                    for table in ("device_runs", "pending_inputs", "messages"):
                        assert db.execute(f"SELECT count(*) FROM {table}").fetchone() == (0,)
                db.close()
                print("PASS", language, phase, "only two exact copies, originals and SQLite intact, no run, input queue or messages")
            finally:
                log = store / (phase + ".log")
                if log.exists():
                    print(log.read_text(), end="")
