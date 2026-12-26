"""Verify the public Windows release independently of CI and the local signing identity."""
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


def release_order(version):
    """The Windows line uses three numeric parts and historical preview.N tags."""
    number = r"(0|[1-9][0-9]*)"
    match = re.fullmatch(rf"{number}\.{number}\.{number}(?:-preview\.{number})?", version)
    require(match, "Invalid Windows version")
    major, minor, patch, preview = match.groups()
    return int(major), int(minor), int(patch), preview is None, int(preview or 0)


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
    stable = release_order(opts.version)[3]
    tag = "floe-windows-v" + opts.version
    release = gh("releases/tags/" + tag)
    require(release["prerelease"] is (not stable) and release["draft"] is False and
            release["tag_name"] == tag, "Unexpected Windows release status")
    require(gh("commits/" + tag)["sha"] == opts.sha, "Wrong source commit")
    require(opts.previous_latest != tag, "Windows may not claim Latest")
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
        require(entry["artifacts"]["payload"]["name"] == f"Floe-Agent-{opts.version}-win-x64.zip", "Wrong payload name")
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
            if role == "installer" or stable:
                checksum = name + ".sha256"
                sidecar = assets[checksum]
                require(sidecar["browser_download_url"] == url + ".sha256" and 0 < sidecar["size"] <= 1024,
                        "Unexpected checksum asset")
                download(sidecar["browser_download_url"], tmp / checksum, 1024)
                require((tmp / checksum).stat().st_size == sidecar["size"] and
                        sidecar["digest"] == "sha256:" + digest(tmp / checksum) and
                        (tmp / checksum).read_text().strip().split() == [digest(file), name],
                        "Checksum file mismatch")
    print(tag, opts.sha, "verified", "staged" if opts.feed else "live", "preview feed")


if __name__ == "__main__":
    main()
