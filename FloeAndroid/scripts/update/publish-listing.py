#!/usr/bin/env python3
"""Project one public GitHub release onto the Android backup listing after byte verification."""
import argparse
import hashlib
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
REPO = "JiangNanGenius/floe-agent"


def project(release, version, directory):
    tag = "android/v" + version
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("expected stable Android version")
    if (release["tag_name"] != tag or release["draft"] is not False or
            release["prerelease"] is not False or not release["published_at"]):
        raise ValueError("not the published stable release")
    listing = {key: release[key] for key in ("tag_name", "draft", "prerelease", "body")}
    assets = {}
    for item in release["assets"]:
        name = item["name"]
        if (not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,159}", name) or name in assets or
                item["browser_download_url"] != f"https://github.com/{REPO}/releases/download/{tag}/{name}" or
                item["url"] != f"https://api.github.com/repos/{REPO}/releases/assets/{int(item['id'])}"):
            raise ValueError("invalid asset")
        path = directory / name
        with path.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        if item["size"] != path.stat().st_size or item["digest"] != "sha256:" + digest:
            raise ValueError("asset mismatch")
        assets[name] = {key: item[key] for key in ("name", "size", "url", "browser_download_url", "digest")}
    if not {"SHA256SUMS", f"Floe-Android-{version}-full-arm64-v8a.apk"} <= assets.keys():
        raise ValueError("missing required asset")
    listing["assets"] = [assets[key] for key in sorted(assets)]
    body = json.dumps([listing], ensure_ascii=False, indent=2) + "\n"
    if len(body.encode()) > 128 * 1024:
        raise ValueError("oversized listing")
    return body


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("verified_assets", type=pathlib.Path)
    args = parser.parse_args()
    body = project(json.load(sys.stdin), args.version, args.verified_assets)
    output = ROOT / "update-feed.json"
    if output.exists():
        previous = json.loads(output.read_text())[0]["tag_name"].removeprefix("android/v")
        if tuple(map(int, previous.split("."))) > tuple(map(int, args.version.split("."))):
            raise ValueError("would roll back Android listing")
    output.write_text(body)
