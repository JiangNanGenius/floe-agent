"""Exercise the same updater as the desktop host in a disposable per-user layout."""
import base64
import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import zipfile
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

SOURCE = Path(__file__).resolve().parents[1] / "Updates"
sys.path.insert(0, str(SOURCE / "tools"))
from testserver import make_handler

WINDOWS = os.name == "nt"


def b64(data):
    return base64.b64encode(data).decode("ascii")


def require(condition, error):
    if not condition:
        raise RuntimeError(error)


def check(work):
    source, output, public = work / "library", work / "published", work / "public"
    install = work / "桌面 应用 (测试) %TEMP% ! Floe Agent"
    current = install / "current"
    previous = install / "versions" / "1.0.0-preview.1+1"
    data = work / "FloeAgent/Data"
    data.mkdir(parents=True)
    sentinel = data / "user.txt"
    sentinel.write_text("keep")
    public.mkdir()
    key = Ed25519PrivateKey.generate()
    pin = b64(key.public_key().public_bytes_raw())
    shutil.copytree(SOURCE, source, ignore=shutil.ignore_patterns("bin", "obj", "public.key", "__pycache__"))
    (source / "public.key").write_text(pin + "\n", encoding="ascii")
    subprocess.run(["dotnet", "publish", "tests/FloeTestHost", "-c", "Release", "-o", output], cwd=source, check=True)
    if not WINDOWS:
        shutil.copy2(output / "FloeAgent", output / "FloeAgent.exe")
    identity = dict(identity="Floe.Agent", channel="preview", arch="x64")
    manifest = ".floe-install.json"

    # Synthetic signed migration, with the same channel before and after P8.
    def label(n):
        return {9: "1.0.0", 10: "1.0.1", 11: "1.0.2", 12: "1.0.3", 13: "1.0.4", 14: "1.0.5", 15: "1.0.6", 16: "1.0.7", 17: "1.0.8", 18: "1.0.9"}.get(n, f"1.0.0-preview.{n}")

    def build(n, broken=False):
        tree = work / f"fixture-{n}"
        shutil.copytree(output, tree)
        version = label(n)
        metadata = dict(**identity, version=version, build=n, entryPoint="FloeAgent.exe")
        (tree / manifest).write_text(json.dumps(metadata))
        if broken:
            (tree / "behavior.nohealth").touch()
        (tree / "Core").mkdir()
        (tree / "Core" / "data").write_text(f"build-{n}")
        payload = public / f"Floe-Agent-{version}-win-x64.zip"
        with zipfile.ZipFile(payload, "w", zipfile.ZIP_DEFLATED) as archive:
            for item in sorted(tree.rglob("*")):
                if item.is_file():
                    archive.write(item, item.relative_to(tree).as_posix())
        return tree, payload

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), make_handler(str(public))) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        url = f"http://127.0.0.1:{server.server_port}"
        env = dict(os.environ, FLOE_TEST_INSTALL_ROOT=str(install), FLOE_TEST_FEED_URL=url + "/preview.json",
                   FLOE_TEST_HEALTH_TIMEOUT_MS="6000")
        feed = public / "preview.json"
        state = install / "updates/state.json"
        log = install / "updates/apply.log"

        def invoke(command, expected, code=0):
            result = subprocess.run([current / "FloeAgent.exe", command], env=env, timeout=35,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            require(result.returncode == code and expected in result.stdout, f"{command}: {result.returncode} {result.stdout}")

        def publish(n, payload, channel="preview", bad=False, redirect=False):
            path = ("/redirect/" if redirect else "/") + payload.name
            version = label(n)
            item = dict(name=payload.name, url=url + path, size=payload.stat().st_size,
                        sha256=hashlib.sha256(payload.read_bytes()).hexdigest())
            record = dict(version=version, build=n, notes="offline", artifacts={"payload": item})
            document = dict(**identity, schema=1, releasedAt="2026-01-01T00:00:00Z", releases=[record])
            document["channel"] = channel
            signed = json.dumps(document, separators=(",", ":")).encode()
            signature = (Ed25519PrivateKey.generate() if bad else key).sign(signed)
            envelope = dict(signed=b64(signed), signature=dict(alg="Ed25519", keyId="floe-windows-preview-1",
                                                               publicKey=pin, sig=b64(signature)))
            feed.write_text(json.dumps(envelope))
            return document

        def wait_for(target, phase):
            for _ in range(100):
                if state.exists() and current.exists() and current.resolve() == target.resolve():
                    if json.loads(state.read_text(encoding="utf-8-sig"))["phase"] == phase:
                        print("Verified", phase, target.name, flush=True)
                        return
                time.sleep(.2)
            raise RuntimeError(log.read_text() if log.exists() else "Apply never started")

        tree, one = build(1)
        shutil.copytree(tree, previous)
        (install / ".floe-setup.json").write_text(json.dumps(identity))
        if WINDOWS:
            subprocess.run('cmd.exe /d /v:off /c mklink /J "%LINK_PATH%" "%TARGET_PATH%"',
                           env=dict(env, LINK_PATH=str(current), TARGET_PATH=str(previous)), check=True)
        else:
            current.symlink_to(previous, target_is_directory=True)
        try:
            publish(1, one)
            invoke("check", "CURRENT")
            _, two = build(2)
            publish(2, two, bad=True)
            invoke("check", "FeedVerificationException", 1)
            publish(2, two, channel="other")
            invoke("check", "FeedVerificationException", 1)
            document = publish(2, two)
            invoke("check", "1.0.0-preview.2")
            item = document["releases"][0]["artifacts"]["payload"]
            item["url"] = "https://github.com/JiangNanGenius/floe-agent/releases/download/floe-windows-v1.0.0-preview.2/" + two.name
            unsigned = work / "unsigned.json"
            unsigned.write_text(json.dumps(document))
            for signer, ok in ((key, True), (Ed25519PrivateKey.generate(), False)):
                proc = subprocess.run([sys.executable, source / "sign.py", "--feed", unsigned, "--out", work / "signed.json"],
                                      input=signer.private_bytes_raw())
                require((proc.returncode == 0) == ok, "Signer mismatch policy")
            shutil.copyfile(work / "signed.json", feed)
            invoke("check", "1.0.0-preview.2")
            publish(2, two)
            original = two.read_bytes()
            two.write_bytes(bytes([original[0] ^ 1]) + original[1:])
            invoke("install", "PayloadIntegrityException", 1)
            require(current.resolve() == previous.resolve(), "Modified update switched versions")
            two.write_bytes(original)
            print("Verified signer, feed identity, signature, monotonic check and modified package refusal", flush=True)
            if WINDOWS:
                for n, archive in [(2, two), (3, build(3)[1])]:
                    publish(n, archive, redirect=n == 2)
                    invoke("install", "INSTALL_STAGED")
                    target = previous.parent / f"1.0.0-preview.{n}+{n}"
                    wait_for(target, "Confirmed")
                    invoke("run", "READY")
                    require((current / "Core/data").read_text() == f"build-{n}", "Incorrect extracted content")
                require(not previous.exists() and (previous.parent / "1.0.0-preview.2+2").is_dir(), "Retention failed")
                publish(1, one)
                invoke("check", "CURRENT")
                publish(4, build(4, broken=True)[1])
                invoke("install", "INSTALL_STAGED")
                wait_for(target, "RolledBack")
                invoke("run", "READY")
                require((data / "starts.log").is_file(), "No healthy application launches")

                eight = build(8)[1]
                nine = build(9)[1]
                ten = build(10)[1]
                eleven = build(11)[1]
                for n, archive in [(8, eight), (9, nine), (10, ten), (11, eleven), (12, build(12)[1]), (13, build(13)[1]), (14, build(14)[1]), (15, build(15)[1]), (16, build(16)[1]), (17, build(17)[1])]:
                    publish(n, archive)
                    invoke("check", "UPDATE:" + label(n))
                    invoke("install", "INSTALL_STAGED")
                    target = previous.parent / f"{label(n)}+{n}"
                    wait_for(target, "Confirmed")
                    invoke("version", f"{label(n)} {n}")
                    invoke("run", "READY")
                    require((current / "Core/data").read_text() == f"build-{n}", "Migration content")
                publish(8, eight)
                invoke("check", "CURRENT")
                publish(9, nine)
                invoke("check", "CURRENT")
                publish(10, ten)
                invoke("check", "CURRENT")
                publish(11, eleven)
                invoke("check", "CURRENT")
                broken = build(18, broken=True)[1]
                publish(18, broken)
                invoke("check", "UPDATE:1.0.9")
                invoke("install", "INSTALL_STAGED")
                wait_for(target, "RolledBack")
                invoke("version", "1.0.8 17")
                invoke("run", "READY")
                require((current / "Core/data").read_text() == "build-17", "Recovery changed payload")
                print("Verified signed preview-to-stable and stable-to-stable migration, downgrade refusal and rollback")
                # Launch the raw archive with no Setup marker or registration.
                # Keep the installed copy live alongside this independent root.
                installed = current
                current = work / "免安装 目录 %TEMP% !"
                shutil.copytree(work / "fixture-15", current)
                env["FLOE_TEST_INSTALL_ROOT"] = str(current)
                side = current / ".floe-portable"
                state, log = side / "updates/state.json", side / "updates/apply.log"
                invoke("version", "1.0.6 15")
                invoke("run", "READY")
                require(not side.exists(), "Basic launch wrote update files")
                publish(18, broken)
                invoke("install", "INSTALL_STAGED")
                wait_for(current, "RolledBack")
                invoke("run", "READY")
                invoke("version", "1.0.6 15")
                require(not (side / "active.txt").exists(), "First rollback did not restore root")
                publish(17, archive)
                invoke("check", "UPDATE:1.0.8")
                invoke("install", "INSTALL_STAGED")
                wait_for(current, "Confirmed")
                invoke("version", "1.0.8 17")
                invoke("run", "READY")
                publish(18, broken)
                invoke("install", "INSTALL_STAGED")
                wait_for(current, "RolledBack")
                invoke("version", "1.0.8 17")
                invoke("run", "READY")
                require((current / "Core/data").read_text() == "build-15" and
                        (installed / "Core/data").read_text() == "build-17", "An unrelated tree changed")
                moved = work / "迁移后 Portable"
                for attempt in range(25):
                    try:
                        current.rename(moved)
                        break
                    except PermissionError:
                        if attempt == 24:
                            raise
                        time.sleep(.2)
                current = moved
                env["FLOE_TEST_INSTALL_ROOT"] = str(current)
                invoke("version", "1.0.8 17")
                (current / ".floe-portable/active.txt").write_text("../outside")
                invoke("check", "InstallLayoutException", 1)
                print("Verified flat ZIP launch, first rollback, trailing separator, signed switch, later rollback, relocation and invalid pointer")
            require(sentinel.read_text() == "keep", "User data changed")
        finally:
            server.shutdown()
            if log.is_file():
                print(log.read_text(encoding="utf-8-sig"))


if __name__ == "__main__":
    if WINDOWS:
        # CI captures output through a pipe. The legacy Windows code page
        # cannot represent paths in the updater's UTF-8 recovery log.
        sys.stdout.reconfigure(encoding="utf-8")
        sys.stderr.reconfigure(encoding="utf-8")
    with tempfile.TemporaryDirectory(prefix="floe-ota-") as folder:
        check(Path(folder).resolve(strict=True))
