"""Prepare offline inputs from an exact validated CI build before signing."""
import argparse
from datetime import datetime, timezone
import json
import subprocess
import sys
from pathlib import Path
from zipfile import ZipFile

from verify_release import ROOT, REPO, decode, digest, gh, release_order, require


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("directory", type=Path)
    ap.add_argument("--run", required=True, type=int)
    ap.add_argument("--version", required=True)
    ap.add_argument("--build", required=True, type=int)
    ap.add_argument("--notes", required=True)
    args = ap.parse_args()
    candidate = release_order(args.version)
    run = gh(f"actions/runs/{args.run}")
    require(run["conclusion"] == "success" and run["head_repository"]["full_name"] == REPO
            and run["path"] == ".github/workflows/windows-preview.yml", "Unqualified build")
    tag = "floe-windows-v" + args.version
    sha = run["head_sha"]
    require(gh("commits/" + tag)["sha"] == sha, "Tag and producer commit differ")
    folder = args.directory.resolve(strict=True)
    record = json.loads((folder / "windows-build.json").read_text(encoding="utf-8-sig"))
    require(record["source"] == sha and str(record["run"]) == str(args.run), "Run metadata mismatch")
    require(record["build"] == args.build and record["version"] == args.version, "Build identity mismatch")
    release = dict(version=args.version, build=args.build, notes=args.notes, artifacts={})
    for role, name in [("installer", f"Floe-Agent-Setup-{args.version}-x64.exe"),
                       ("payload", f"Floe-Agent-{args.version}-win-x64.zip")]:
        path = folder / name
        sha256 = digest(path)
        require(record["hashes"][name] == sha256, "Producer checksum mismatch")
        if role == "payload":
            with ZipFile(path) as z:
                manifest = json.loads(z.read(".floe-install.json"))
                require(manifest["build"] == args.build and manifest["version"] == args.version
                        and manifest["arch"] == "x64" and manifest["identity"] == "Floe.Agent"
                        and manifest["channel"] == "preview" and manifest["entryPoint"] == "FloeAgent.exe",
                        "Payload identity mismatch")
                for file in ["FloeAgent.exe", "Core/FloeCoreHost.exe", "floe_link_native.dll", "coreclr.dll"]:
                    require(z.read(file).startswith(b"MZ"), f"Missing {file}")
                require(z.testzip() is None, "Corrupt archive")
        (folder / (name + ".sha256")).write_text(f"{sha256}  {name}\n", encoding="ascii")
        release["artifacts"][role] = dict(name=name, size=path.stat().st_size, sha256=sha256,
            url=f"https://github.com/{REPO}/releases/download/{tag}/{name}")
    prior = ROOT / "feed/preview.json"
    if prior.exists():
        envelope = prior.read_bytes()
        import base64
        current = max(json.loads(base64.b64decode(json.loads(envelope)["signed"]))["releases"], key=lambda e:e["build"])
        decode(envelope, current["version"])
        require(current["build"] < args.build and release_order(current["version"]) <= candidate,
                "Refusing non-monotonic publication")
    feed = dict(schema=1, identity="Floe.Agent", channel="preview", arch="x64",
                releasedAt=datetime.now(timezone.utc).isoformat(), releases=[release])
    unsigned = folder / "candidate.json"
    signed = folder / "preview.json"
    unsigned.write_text(json.dumps(feed, ensure_ascii=False), encoding="utf-8")
    subprocess.run([sys.executable, str(ROOT / "Packaging/keychain.py"), "sign", "--feed", str(unsigned),
                    "--out", str(signed)], check=True)
    require(decode(signed.read_bytes(), args.version) == release, "Round-trip failed")
    print("Prepared", tag, sha, "from run", args.run)


if __name__ == "__main__":
    main()
