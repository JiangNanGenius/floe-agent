# SPDX-License-Identifier: MPL-2.0
"""Verified Office copies from the task inspector. No network or system interaction."""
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
        home = Path(tmp) / "Office"
        if language == "zh":
            home_before = office_fixtures.build(home)
        (root / "Keep.txt").write_text("Picker only")
        suffix = "副本" if language == "zh" else "Copy"
        (root / f"Report - {suffix}.docx").write_bytes((root / "Report.docx").read_bytes())
        (root / "Race.docx").write_bytes((root / "Report.docx").read_bytes())
        copies = {f"Report - {suffix} 2.docx": "Reviewed Report",
                  f"Costs - {suffix}.xlsx": "Reviewed Costs",
                  f"Plan - {suffix}.pptx": "Reviewed Plan"}
        conflict = f"Race - {suffix}.docx"

        def originals():
            return {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}

        before = originals()
        for phase in ("stage", "reopen"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_OFFICE_COPY=language,
                       FLOE_COPY_PHASE=phase)
            try:
                child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=65)
                if (store / "failure.log").exists():
                    raise SystemExit((store / "failure.log").read_text())
                assert child.returncode == 0
                if language == "zh" and phase == "reopen":
                    office_fixtures.verify(home, home_before)
                after = originals()
                assert all(after.get(p) == data for p, data in before.items())
                assert {p.name for p in after.keys() - before.keys()} == set(copies) | {conflict}
                assert after[root / conflict] == before[root / "Race.docx"]
                for name, edited in copies.items():
                    with ZipFile(root / name) as z:
                        assert z.testzip() is None
                        fields = [text for part in z.namelist() if part.endswith(".xml")
                                  for text in ElementTree.fromstring(z.read(part)).itertext()]
                        assert fields.count(edited) == 1
                    print("PASS", language, phase, "independent XML readback", name)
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
