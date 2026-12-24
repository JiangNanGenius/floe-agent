# SPDX-License-Identifier: MPL-2.0
"""Edit UTF-8 text into new siblings only. No network or system interaction."""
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
        (Path(tmp) / ".text-edit-test").write_text(profile)
        root.mkdir()
        (root / "Nested").mkdir()
        (root / "Nested" / "Data.txt").write_bytes(b"Old")
        (root / "Boundary.tsv").write_bytes(b"b" * 32768)
        suffix = " 副本" if language == "zh" else " copy"
        (root / "Keep.txt").write_bytes(b"Keep")
        (root / "Run.cmd").write_bytes(b"rem Preview only")
        (root / "Large.txt").write_bytes(b"a" * 32769)
        (root / "Mixed.txt").write_bytes(b"a\r\nb\nc")
        (root / "Notes.md").write_bytes("\ufeff第一行\r\nDraft\r\n".encode())
        (root / f"Notes{suffix}.md").write_bytes(b"Existing")
        expected = {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}
        expected[root / f"Notes{suffix} 2.md"] = "\ufeff第一行\r\nFinal 🌿\r\n".encode()
        expected[root / f"Notes{suffix} 2{suffix}.md"] = "\ufeffSecond\r\nRevision\r\n".encode()
        expected[root / "Nested" / f"Data{suffix}.txt"] = b"New"
        expected[root / f"Keep{suffix}.txt"] = b"Plain\nLine"

        for phase in ("stage", "reopen"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_TEXT_EDIT=language,
                       FLOE_TEXT_EDIT_PHASE=phase)
            try:
                child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=65)
                if (store / "failure.log").exists():
                    raise SystemExit((store / "failure.log").read_text())
                assert child.returncode == 0
                assert {p: p.read_bytes() for p in root.rglob("*") if p.is_file()} == expected
                with sqlite3.connect(store / "desktop.sqlite") as db:
                    assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                    for table in ("device_runs", "pending_inputs", "messages"):
                        assert db.execute(f"SELECT count(*) FROM {table}").fetchone() == (0,)
                db.close()
                print("PASS", language, phase, "four copies only, all originals and SQLite intact, no run, input queue or messages")
            finally:
                log = store / (phase + ".log")
                if log.exists():
                    print(log.read_text(), end="")
