# SPDX-License-Identifier: MPL-2.0
"""Read-only Office quotes from the task inspector. No network or system interaction."""
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import uuid
from zipfile import ZipFile

import office_fixtures

app, out = [Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
for language in ("zh", "en"):
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        store = Path(tmp) / ("FloeSmoke-" + profile)
        root = Path(tmp) / "Studio"
        office_fixtures.build(root)
        (root / "Keep.txt").write_text("Picker only")
        with ZipFile(root / "Report.docx") as z:
            template = {name: z.read(name) for name in z.namelist()}

        def word(name, paragraphs):
            with ZipFile(root / name, "w") as z:
                for entry, contents in template.items():
                    if entry == "word/document.xml":
                        contents = contents.replace(b"</w:body>", paragraphs.encode() + b"</w:body>")
                    z.writestr(entry, contents)

        word("Report.docx", '<w:p><w:r><w:rPr><w:vanish/></w:rPr><w:t>Hidden</w:t></w:r></w:p>'
                            '<w:p><w:r><w:t>  第二行  </w:t></w:r></w:p>')
        word("Long.docx", "<w:p><w:r><w:t>" + "x" * 131073 + "</w:t></w:r></w:p>")
        word("Restricted.docx", "<w:p><w:r><w:t>密钥：</w:t></w:r></w:p>")

        def originals():
            return {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}

        before = originals()
        for phase in ("stage", "reopen"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_OFFICE_QUOTE=language,
                       FLOE_QUOTE_PHASE=phase)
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
