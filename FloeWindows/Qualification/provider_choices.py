# SPDX-License-Identifier: MPL-2.0
"""Model source and credential isolation using an injected in-process HTTP handler."""
import hashlib
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import uuid

app, out = [Path(x).resolve() for x in sys.argv[1:]]
catalog = Path(__file__).resolve().parents[2]/"content-hub/providers/ProviderCatalog.json"
out.mkdir(parents=True, exist_ok=True)
for language in ("zh", "en"):
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        folder = Path(tmp) / ("FloeSmoke-" + profile)
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                   FLOE_TEST_IMAGES=str(out), FLOE_TEST_PROVIDER_CHOICES=language,
                   FLOE_TEST_CATALOG=hashlib.sha256(catalog.read_bytes()).hexdigest())
        try:
            child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=65)
            if (folder/"failure.log").exists():
                raise SystemExit((folder/"failure.log").read_text())
            assert child.returncode == 0
            with sqlite3.connect(folder/"desktop.sqlite") as db:
                assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
                assert db.execute("SELECT count(*) FROM threads").fetchone()==(0,)
                assert db.execute("SELECT count(*) FROM pending_inputs").fetchone()==(0,)
                saved = db.execute("SELECT v FROM preferences WHERE k='settings'").fetchone()[0]
                assert "Studio" in saved and "api.openai.com" in saved and "responses" in saved
                assert db.execute("SELECT count(*) FROM preferences WHERE k LIKE 'key/%'").fetchone()==(0,)
                for value in ("discard-this","manual-embed-id","opaque-fixture","private.invalid"):
                    assert value not in saved
            db.close()
            print("PASS", language, "no tasks, queued sends or unsaved preferences persisted")
        finally:
            if (folder/"choices.log").exists():
                print((folder/"choices.log").read_text(), end="")
