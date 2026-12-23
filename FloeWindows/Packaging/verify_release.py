"""Verify the public preview release independently of CI and the local signing identity."""
import argparse
import base64
import hashlib
import json
import re
import struct
import subprocess
import tempfile
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

REPO = "JiangNanGenius/floe-agent"
ROOT = Path(__file__).resolve().parents[1]
FEED = f"https://raw.githubusercontent.com/{REPO}/main/FloeWindows/feed/preview.json"


def require(ok, reason):
    if not ok:
        raise SystemExit(reason)


def gh(route):
    return json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/{route}"]))


def download(url, path, ceiling):
    subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                    "--proto", "=https", "--proto-redir", "=https", "--max-redirs", "6",
                    "--retry", "3", "--max-filesize", str(ceiling), url, "-o", str(path)], check=True)


def digest(file):
    h = hashlib.sha256()
    with file.open("rb") as f:
        for data in iter(lambda: f.read(1024 * 1024), b""):
            h.update(data)
    return h.hexdigest()


def decode(envelope, version):
    document = json.loads(envelope)
    key = base64.b64decode((ROOT / "Updates/public.key").read_bytes().strip(), validate=True)
    sig = document["signature"]
    require(sig["alg"].lower() == "ed25519" and base64.b64decode(sig["publicKey"], validate=True) == key,
            "Unexpected OTA signing identity")
    payload = base64.b64decode(document["signed"], validate=True)
    Ed25519PublicKey.from_public_bytes(key).verify(base64.b64decode(sig["sig"], validate=True), payload)
    body = json.loads(payload)
    require([body[k] for k in ("schema", "identity", "channel", "arch")] == [1, "Floe.Agent", "preview", "x64"],
            "Wrong channel")
    release = max(body["releases"], key=lambda r: r["build"])
    require(release["version"] == version and release["build"] > 0, "Unexpected release")
    return release


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--version", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--previous-latest", required=True)
    parser.add_argument("--feed", type=Path, help="Check candidate locally against published assets before activating")
    opts = parser.parse_args()
    require(re.fullmatch(r"\d+\.\d+\.\d+-preview\.\d+", opts.version), "Invalid preview version")
    tag = "floe-windows-v" + opts.version
    release = gh("releases/tags/" + tag)
    require(release["prerelease"] and not release["draft"] and release["tag_name"] == tag, "Not a public prerelease")
    require(gh("commits/" + tag)["sha"] == opts.sha, "Wrong source commit")
    require(gh("releases/latest")["tag_name"] == opts.previous_latest, "Shared Latest changed, verify release ownership")
    assets = {a["name"]: a for a in release["assets"]}
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        feed = opts.feed or tmp / "preview.json"
        if not opts.feed:
            download(FEED, feed, 1048576)
        entry = decode(feed.read_bytes(), opts.version)
        installer = f"Floe-Agent-Setup-{opts.version}-x64.exe"
        require(entry["artifacts"]["installer"]["name"] == installer, "Wrong installer name")
        for role in ("installer", "payload"):
            item = entry["artifacts"][role]
            name = item["name"]
            require(re.fullmatch(r"[A-Za-z0-9._-]+", name) and name not in (".", ".."), "Unexpected filename")
            url = f"https://github.com/{REPO}/releases/download/{tag}/{name}"
            actual = assets[name]
            require(item["url"] == actual["browser_download_url"] == url, "Asset URL does not match")
            require(0 < item["size"] == actual["size"] < 2**31, "Wrong size")
            require(actual["digest"] == "sha256:" + item["sha256"].lower(), "GitHub SHA-256 mismatch")
            file = tmp / name
            download(url, file, item["size"])
            require(file.stat().st_size == item["size"] and digest(file) == item["sha256"].lower(), "Public download mismatch")
            if role == "installer":
                with file.open("rb") as handle:
                    require(handle.read(2) == b"MZ", "Missing executable header")
                    handle.seek(60)
                    handle.seek(struct.unpack("<I", handle.read(4))[0])
                    require(handle.read(4) == b"PE\0\0", "Not a Windows PE installer")
            print(role, name, item["size"], digest(file))
        checksum = installer + ".sha256"
        download(assets[checksum]["browser_download_url"], tmp / checksum, 1024)
        require((tmp / checksum).read_text().strip().split() == [digest(tmp / installer), installer],
                "Installer checksum file mismatch")
    print(tag, opts.sha, "verified", "staged" if opts.feed else "live", "preview feed")


if __name__ == "__main__":
    main()
