# SPDX-License-Identifier: MPL-2.0
"""Hosted Windows runner only. Upgrade the public P4 installation with the candidate."""
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import closing

OLD = "1.0.0-preview.4"
SOURCE = "5dce6a8bc7201b7b8adabbebf34e75b93da4657d"
RUN = "51812977448"
SETUP = "7b900bc8cfcac13395cc4e927a28d102e7113a9851f22139fd7fe2377f2fbe04"
DLL = "3bc644b530390f2330e4ef0ae41fee8324091b49e8b660e8cff18f13440c7c13"
APP = "d7b76fef98dc01156d29759c99628107b442c21158b996b1a8c825eaf9f07971"


def require(ok, check):
    if not ok:
        raise RuntimeError(check)


def sha(path):
    digest = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def snapshot(folder):
    path = folder / "desktop.sqlite"
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
        require(db.execute("pragma integrity_check").fetchone() == ("ok",), "damaged profile")
        history = db.execute("select seq,owner,role,content,images from messages order by seq").fetchall()
        drafts = db.execute("select slot,owner,body from composer_drafts order by slot").fetchall()
        return history, drafts


def check_entry(root, version, build, digest):
    import winreg
    here = root / "current"
    require(here.lstat().st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT, "missing current junction")
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER,
                        r"Software\Microsoft\Windows\CurrentVersion\Uninstall\Floe Agent") as entry:
        require(winreg.QueryValueEx(entry, "DisplayVersion")[0] == f"{version}+{build}" and
                Path(winreg.QueryValueEx(entry, "DisplayIcon")[0]) == here / "FloeAgent.exe", "user entry")
    expected = root / "versions" / f"{version}+{build}"
    require(here.resolve(strict=True) == expected.resolve(strict=True) and
            expected.resolve(strict=True) == expected.absolute(), "wrong current junction")
    manifest = json.loads((here / ".floe-install.json").read_text(encoding="utf-8-sig"))
    require(manifest == dict(identity="Floe.Agent", channel="preview", arch="x64",
                             version=version, build=build, entryPoint="FloeAgent.exe"), "wrong manifest")
    # Legacy NSIS writes the Windows path hint with literal backslashes.
    # Compare its exact lines instead of treating that hint as JSON or a path.
    lines = (root / ".floe-setup.json").read_text(encoding="utf-8-sig").splitlines()
    fixed = ["  " + json.dumps(k) + ": " + json.dumps(v) + "," for k, v in manifest.items()]
    require(lines == ["{", *fixed, r'  "userData": "%LOCALAPPDATA%\FloeAgent\Data"', "}"], "setup marker")
    require(sha(here / "FloeAgent.exe") == digest, "unexpected executable")
    if version == OLD:
        require(sha(here / "FloeAgent.dll") == DLL, "unexpected P4 assembly")


def main():
    require(sys.platform == "win32" and os.getenv("GITHUB_ACTIONS") == "true" and
            os.getenv("RUNNER_ENVIRONMENT") == "github-hosted" and __debug__, "disposable runner required")
    prior, setup, payload, version, build, images = sys.argv[1:]
    prior, setup, payload, images = map(Path, (prior, setup, payload, images))
    require(version == "1.0.0-preview.8" and build == "8" and
            setup.name == f"Floe-Agent-Setup-{version}-x64.exe", "candidate build")
    require(prior.name == f"Floe-Agent-Setup-{OLD}-x64.exe" and prior.stat().st_size == 94185140 and
            sha(prior) == SETUP, "wrong Preview 4")
    print("P4 pinned release inputs", SOURCE, RUN, SETUP)
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Qualification"))
    from draft_reopen import stage_check
    root = Path(os.environ["LOCALAPPDATA"]) / "Floe Agent"
    app = root / "current" / "FloeAgent.exe"
    def absent():
        for _ in range(90):
            if not os.path.lexists(root):
                return
            time.sleep(.5)
        raise RuntimeError("installation still present")
    def install(path, reject=False):
        status = subprocess.run([path, "/S"], timeout=180).returncode
        require(status in (1, 2) if reject else status == 0, "unexpected setup result")
    absent()
    candidate = sha(setup)
    install(prior)
    check_entry(root, OLD, 4, APP)
    marker = sha(root / ".floe-setup.json")
    new_digest = sha(payload / "FloeAgent.exe")
    require(new_digest != APP, "candidate must be different")
    images.mkdir(exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="floe-upgrade-") as tmp:
        profile = uuid.uuid4().hex
        folder = Path(tmp) / ("FloeSmoke-" + profile)
        stage_check(app, images, tmp, profile, "seed")
        history, drafts = snapshot(folder)
        require(len(history) == 2 and len({row[1] for row in history}) == 2 and
                [(r[2], r[3]) for r in history] == [("user", "web"), ("user", "remote")] and
                len(drafts) == 3, "P4 fixture not populated")
        # Exercise NSIS target_free guard. No deletion of installed files.
        target = root / "versions" / f"{version}+{build}"
        require(not os.path.lexists(target), "test reservation already occupied")
        target.mkdir()
        reservation = target / "FloeAgent.exe"
        with reservation.open("xb") as f:
            f.write(b"reserved by isolated upgrade QA")
        stamp = reservation.stat()
        directory = target.stat()
        require(sha(setup) == candidate, "candidate changed")
        install(setup, reject=True)
        check_entry(root, OLD, 4, APP)
        require(sha(root / ".floe-setup.json") == marker and snapshot(folder) == (history, drafts),
                "failed install changed marker or profile")
        require(target.resolve(strict=True) == target.absolute() and not reservation.is_symlink()
                and os.path.samestat(directory, target.stat()) and os.path.samestat(stamp, reservation.stat()) and
                reservation.read_bytes() == b"reserved by isolated upgrade QA", "reservation changed")
        reservation.unlink()
        target.rmdir()
        print("PASS occupied target rejected before activation, P4 entry and profile intact")
        require(sha(setup) == candidate, "candidate changed")
        install(setup)
        check_entry(root, version, int(build), new_digest)
        require(sha(root / "versions" / f"{OLD}+4" / "FloeAgent.exe") == APP, "P4 recovery binary")
        require(snapshot(folder) == (history, drafts), "setup changed user data")
        for row in json.loads((payload.parent / "windows-payload.json").read_text(encoding="utf-8-sig")):
            require(sha(app.parent / row["path"]) == row["sha256"].lower(), "payload drift")
        for step in ("reopen", "verify", "final"):
            stage_check(app, images, tmp, profile, step)
            require(snapshot(folder)[0] == history, "history changed")
        preserved = snapshot(folder)
        install(root / "uninstall.exe")
        absent()
        require(snapshot(folder) == preserved, "uninstall changed profile")
        print("PASS manual P4 upgrade, drafts, selection, attachments, history and uninstall")


if __name__ == "__main__":
    main()
