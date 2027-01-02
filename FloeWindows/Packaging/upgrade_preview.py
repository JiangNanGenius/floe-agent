# SPDX-License-Identifier: MPL-2.0
"""Hosted Windows runner only. Upgrade a pinned public installation with the candidate."""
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

# Source, run, size and digests come from the verified public release and its payload.
BASELINES = {
    "Floe-Agent-Setup-1.0.7-x64.exe": (
        "1.0.7", 16, "d58e22f8a80ca7cc3ba7cbfeadfa9970957038ae", "53290895869", 105523763,
        "56da2e8fac0cd073dbf51ab6a8afc923a7a83345c96e9e2f330ae2982e866445",
        "b031f0b8fe67c99b2f0a512bdd6cead8cd76bf590cd8bfc731cf8e825d89f650",
        "d624eefed389e30f1556013f38576a96edbe4b5bd767bbf238b9f0ec465c1936"),
    "Floe-Agent-Setup-1.0.6-x64.exe": (
        "1.0.6", 15, "03d9c55120d4ef6c7d64b204aa2da8cf9f0d1335", "53285516161", 94706561,
        "23761ca10cc62714ef5d1489d00d31dae97434066ac7a3932ec6c05f5a422391",
        "aa33ab56fd065c4ed999b2f7e0eb018f3895a412d770f0ae2f34fe6a7eef6b2d",
        "4aea43f1aad6e963167bcdd4d36e74066f918cb0f955c1d92bb273691e20cf36"),
    "Floe-Agent-Setup-1.0.5-x64.exe": (
        "1.0.5", 14, "e0227fa1795a18811b769f65300dd0ad19baedac", "53278081890", 94664632,
        "81b8f1e9822fd59d9a722f25d533833042827deac27d5875097cbebd491ccbb4",
        "a02389d05d16a66cefe93c8d88faca423b0cef9367ac478edeaecf5f2f06169e",
        "26305f8bdb0a51ebfd165acdba2a116c9499e75aed1cde47cbcc3f8a6836e057"),
    "Floe-Agent-Setup-1.0.4-x64.exe": (
        "1.0.4", 13, "8d2172da67b03794eb03bf78ef47e653a7edb609", "53260557375", 94650394,
        "33a6fb243c59bff89ef3da3288e7d9e2fbcf1b223f3a0f0e0910b0392624ffb8",
        "9fafa4e51e94160724affd888f9ae9fef823ba8f07134c71c2a87f42d9facc94",
        "beb7747e9f50cf7228e11ddfc22c239101d13eceea2903958c795d30187d0ee0"),
    "Floe-Agent-Setup-1.0.3-x64.exe": (
        "1.0.3", 12, "870afe597b8bfad262a409f52258ab522cac11c9", "52498356188", 94528079,
        "00959aee36861006a8e5b381f78f2938814dd800b6222c51d18306306b3fc249",
        "69e5c5a058374a1f8fa65e50aa2350729cf0a47b782322d92ea4b5b0b0c42299",
        "d19227208557ef3b41b302716c15c21a54b8430331579c7e54c60cf82717b5c1"),
    "Floe-Agent-Setup-1.0.2-x64.exe": (
        "1.0.2", 11, "819a6274fe3f464b7d001d50cbdc4c2c9f4b3ba7", "52373475969", 94481205,
        "4c12f58b1dfb9bf2860ae2cefb47d0a65b008934309a75ef3c8c0cea53ee1baa",
        "5fa57aa8f44753d994f7f46c1b1c8157a8bb553696426728b07a15f1b9ede2a4",
        "bc071fb67892e1edcd3e6d553c71ad99081577ed87c8edd975315f2767b77864"),
    "Floe-Agent-Setup-1.0.1-x64.exe": (
        "1.0.1", 10, "2a9cd1122071a60c1aead0e41ea4693675071a6d", "52017560410", 94421863,
        "089a715999282126b6480fcb6d88d0f57a8b06f5c3e57cb64b6b5a13369e6e2e",
        "45ba5e6151f69bacb86d2b2154cad78b03c4c0b56f0ed2fb22337f504af27858",
        "d008e1b307c7050a72bf1ffd19e4f49c3fffbad5b83fcb4edf74d4ed11a9b39d"),
    "Floe-Agent-Setup-1.0.0-x64.exe": (
        "1.0.0", 9, "63198c36a6c69380a9dae44368095122c7a99fe8", "51957841409", 94452046,
        "39a03d3de6e7e780207078f0d3e035e916e6076222dfa99dbceec0d6db4150f1",
        "1d62c71c684391910a9520f1002ccf79ed8f2f4e1f3d4f6562ddf6fd2904c88f",
        "3ac1d9108bd998bc996534b543369e64104d1dd2749688217f0c770b61d1836e"),
    "Floe-Agent-Setup-1.0.0-preview.8-x64.exe": (
        "1.0.0-preview.8", 8, "2472451c779bc82891282ffc4d4e6778b9a01327", "51936139701", 94424749,
        "76b4870ba025be193d7e4cdcbb491ffeaf94992a850bf271222838b6c7030124",
        "a3b00bf9ddd6f72f6644554170b6b7b65c6d465e794b65dcd8ee9b24def234c6",
        "09edeadce633beabe0449c3ee04546b00f6a83800dd70cd8236578465bb8e7b5"),
}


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


def check_entry(root, version, build, digest, assembly, legacy=False):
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
    if not legacy:
        require(json.loads("\n".join(lines)) == manifest, "setup marker")
    else:
        require(lines == ["{", *fixed, r'  "userData": "%LOCALAPPDATA%\FloeAgent\Data"', "}"], "setup marker")
    require(sha(here / "FloeAgent.exe") == digest, "unexpected executable")
    require(sha(here / "FloeAgent.dll") == assembly, "unexpected assembly")


def main():
    require(sys.platform == "win32" and os.getenv("GITHUB_ACTIONS") == "true" and
            os.getenv("RUNNER_ENVIRONMENT") == "github-hosted" and __debug__, "disposable runner required")
    prior, setup, payload, version, build, images = sys.argv[1:]
    prior, setup, payload, images = map(Path, (prior, setup, payload, images))
    require(version == "1.0.8" and build == "17" and
            setup.name == f"Floe-Agent-Setup-{version}-x64.exe", "candidate build")
    require(prior.name in BASELINES, "unknown baseline")
    old, number, source, run, size, checksum, dll, exe = BASELINES[prior.name]
    require(prior.stat().st_size == size and sha(prior) == checksum, "wrong baseline installer")
    print("Pinned release inputs", old, number, source, run, checksum)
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
    check_entry(root, old, number, exe, dll, legacy=number < 13)
    marker = sha(root / ".floe-setup.json")
    new_digest = sha(payload / "FloeAgent.exe")
    new_dll = sha(payload / "FloeAgent.dll")
    require(new_digest != exe, "candidate must be different")
    images.mkdir(exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="floe-upgrade-") as tmp:
        profile = uuid.uuid4().hex
        folder = Path(tmp) / ("FloeSmoke-" + profile)
        stage_check(app, images, tmp, profile, "seed")
        history, drafts = snapshot(folder)
        require(len(history) == 2 and len({row[1] for row in history}) == 2 and
                [(r[2], r[3]) for r in history] == [("user", "web"), ("user", "remote")] and
                len(drafts) == 3, "baseline fixture not populated")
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
        check_entry(root, old, number, exe, dll, legacy=number < 13)
        require(sha(root / ".floe-setup.json") == marker and snapshot(folder) == (history, drafts),
                "failed install changed marker or profile")
        require(target.resolve(strict=True) == target.absolute() and not reservation.is_symlink()
                and os.path.samestat(directory, target.stat()) and os.path.samestat(stamp, reservation.stat()) and
                reservation.read_bytes() == b"reserved by isolated upgrade QA", "reservation changed")
        reservation.unlink()
        target.rmdir()
        print("PASS occupied target rejected before activation, baseline entry and profile intact")
        require(sha(setup) == candidate, "candidate changed")
        install(setup)
        check_entry(root, version, int(build), new_digest, new_dll)
        require(sha(root / "versions" / f"{old}+{number}" / "FloeAgent.exe") == exe, "recovery binary")
        require(snapshot(folder) == (history, drafts), "setup changed user data")
        for row in json.loads((payload.parent / "windows-payload.json").read_text(encoding="utf-8-sig")):
            require(sha(app.parent / row["path"]) == row["sha256"].lower(), "payload drift")
        for step in ("reopen", "verify", "final"):
            stage_check(app, images, tmp, profile, step)
            require(snapshot(folder)[0] == history, "history changed")
        preserved = snapshot(folder)
        # Keep the prior version on disk. P8 relies on that target to prevent reactivation.
        active_marker = sha(root / ".floe-setup.json")
        for rejected in (setup, prior):
            require(sha(rejected) == (candidate if rejected == setup else checksum), "installer drift")
            install(rejected, reject=True)
            check_entry(root, version, int(build), new_digest, new_dll)
            require(sha(root / ".floe-setup.json") == active_marker and snapshot(folder) == preserved,
                    "reinstall or downgrade changed state")
        print("PASS same-build and retained downgrade refused", old)
        install(root / "uninstall.exe")
        absent()
        require(snapshot(folder) == preserved, "uninstall changed profile")
        print("PASS manual upgrade, drafts, selection, attachments, history and uninstall", old, version)


if __name__ == "__main__":
    main()
