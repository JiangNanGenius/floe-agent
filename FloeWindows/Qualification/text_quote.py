# SPDX-License-Identifier: MPL-2.0
"""Read-only text quotes from the task inspector. No network or system interaction."""
import os
import office_fixtures
from zipfile import ZipFile
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import uuid

app, out = [Path(x).resolve() for x in sys.argv[1:3]]
completed = sys.argv[3:] == ["--completed"]
out.mkdir(parents=True, exist_ok=True)
for language in ("zh", "en"):
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        store = Path(tmp) / ("FloeSmoke-" + profile)
        root = Path(tmp) / "Studio"
        if completed:
            office_fixtures.build(root)
            report = root / "Report.docx"
            with ZipFile(report) as source:
                entries = {name: source.read(name) for name in source.namelist()}
            content = '<w:p><w:r><w:rPr><w:vanish/></w:rPr><w:t>Hidden</w:t></w:r></w:p><w:p><w:r><w:t>第二行</w:t></w:r></w:p>'
            entries["word/document.xml"] = entries["word/document.xml"].replace(b"</w:body>", content.encode() + b"</w:body>")
            with ZipFile(report, "w") as output:
                for name, data in entries.items():
                    output.writestr(name, data)
            (root / "Extra.txt").write_text("Extra")
            (root / "Later.txt").write_text("Later")
            (Path(tmp) / "B" / "Studio").mkdir(parents=True)
        else:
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
        for phase in (("completed", "completed-reopen") if completed else ("stage", "reopen")):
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
                    for table, count in zip(("device_runs", "pending_inputs", "messages"), (1, 0, 2) if completed else (0, 0, 0)):
                        assert db.execute(f"SELECT count(*) FROM {table}").fetchone() == (count,)
                db.close()
                print("PASS", language, phase, "unchanged originals, SQLite intact, no extra run, queue or message")
            finally:
                log = store / (phase + ".log")
                if log.exists():
                    print(log.read_text(), end="")
