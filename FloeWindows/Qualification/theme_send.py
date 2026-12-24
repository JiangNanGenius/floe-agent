# SPDX-License-Identifier: MPL-2.0
"""Same-window send button state transitions. No provider or system input."""
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import uuid

app, out = [Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
sample = Path(__file__).resolve().parents[2] / "docs/holidays/examples/snowfall/floe-theme.json"
for lang, stage in (("zh", "zh-wide"), ("en", "en-compact")):
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        store = Path(tmp) / ("FloeSmoke-" + profile)
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                   FLOE_TEST_THEME_PACK=str(sample), FLOE_TEST_IMAGES=str(out),
                   FLOE_TEST_HOLIDAYS=lang, FLOE_TEST_HOLIDAY_PHASE="send")
        try:
            child = subprocess.run([app, "--smoke-test"], cwd=tmp, env=env, timeout=45)
            if (store / "failure.log").exists():
                raise SystemExit((store / "failure.log").read_text())
            assert child.returncode == 0
            with sqlite3.connect(store / "desktop.sqlite") as db:
                assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                for table in ("threads", "device_runs", "pending_inputs", "messages"):
                    assert db.execute(f"SELECT count(*) FROM {table}").fetchone() == (0,)
            db.close()
            print("PASS", stage, "no send, queue or history")
        finally:
            log = store / "send.log"
            if log.exists():
                print(log.read_text(), end="")
