# SPDX-License-Identifier: MPL-2.0
"""Exercise the real home view, replay, settings and restart with a private test clock."""
from pathlib import Path
import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import uuid

app, out = [Path(x).resolve() for x in sys.argv[1:]]
out.mkdir(parents=True, exist_ok=True)
assets = Path(__file__).resolve().parents[2] / "FloeHolidays"
names = ("ornaments.png", "dates.csv", "fixed.csv", "colors.csv", "ribbons.png")
expected = {n: hashlib.sha256((assets/n).read_bytes()).hexdigest() for n in names}
for language in ("zh", "en"):
    with tempfile.TemporaryDirectory() as tmp:
        profile = uuid.uuid4().hex
        store = Path(tmp) / ("FloeSmoke-" + profile)
        for phase in ("stage", "reopen", "installed", "snowfall"):
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_THEME_VECTORS=str(assets.parent / "docs" / "holidays" / "theme-vectors.json"),
                       FLOE_TEST_THEME_PACK=str(assets.parent / "docs" / "holidays" / "examples" / "starlit" / "floe-theme.json"),
                       FLOE_TEST_IMAGES=str(out), FLOE_TEST_HOLIDAYS=language, FLOE_TEST_HOLIDAY_PHASE=phase)
            log = store / (phase + ".log")
            try:
                child = subprocess.run([app, "--smoke-test"], env=env, cwd=tmp, timeout=95)
                if (store / "failure.log").exists():
                    raise SystemExit((store / "failure.log").read_text())
                assert child.returncode == 0
                actual = {name: digest for tag, name, digest in
                          (line.split() for line in log.read_text().splitlines() if line.startswith("SHA256 "))}
                assert actual == expected
                with sqlite3.connect(store / "desktop.sqlite") as db:
                    assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                    for table in ("threads", "device_runs", "pending_inputs", "messages"):
                        assert db.execute(f"SELECT count(*) FROM {table}").fetchone() == (0,)
                    settings = db.execute("SELECT v FROM preferences WHERE k='settings'").fetchone()[0]
                    assert json.loads(settings)["HolidayEffects"] == (phase != "stage")
                    days = db.execute("SELECT v FROM preferences WHERE k='ui.holiday.played'").fetchone()[0]
                    assert days.split(",") == ["20261225","20261224","20280528","20260925","20260217"]
                db.close()
                print("PASS", language, phase, "embedded assets identical, only local state, no task or send")
            finally:
                if log.exists():
                    print(log.read_text(), end="")
