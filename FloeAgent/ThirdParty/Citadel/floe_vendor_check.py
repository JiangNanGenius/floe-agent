#!/usr/bin/env python3
"""Verify the live vendor files and reverse the reviewed patch in scratch."""

import hashlib
import json
import shutil
import subprocess
import tempfile
from pathlib import Path


root = Path(__file__).resolve().parent
ignored = {".git", ".build", ".swiftpm", "__pycache__"}


def manifest(path):
    return {name: digest for digest, name in
            (line.split("  ", 1) for line in path.read_text().splitlines())}


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


expected = manifest(root / "FLOE_SHA256SUMS")
actual = {str(path.relative_to(root)): sha256(path) for path in root.rglob("*")
          if path.is_file() and not ignored.intersection(path.relative_to(root).parts)
          and path.name != "FLOE_SHA256SUMS"}
if actual != expected:
    raise SystemExit("Vendor digest mismatch. Restore or review the exact pinned files.")

metadata = json.loads((root / "PROVENANCE.json").read_text())
if metadata["revision"] != "ae8562f895de06ccb86fdb1cbb65fd99c8976e12" or actual["LICENSE"] != metadata["licenseSHA256"]:
    raise SystemExit("Citadel upstream pin or license mismatch")

upstream = manifest(root / "UPSTREAM_SHA256SUMS")
patched = set(metadata["patchedUpstreamFiles"])
if patched != {name for name, digest in upstream.items() if actual.get(name) != digest}:
    raise SystemExit("Unexpected upstream file changes")
if any(actual.get(name) != digest for name, digest in metadata["additions"].items()):
    raise SystemExit("Floe extension digest mismatch")

with tempfile.TemporaryDirectory(prefix="floe-citadel-") as work:
    recovered = Path(work)
    for name in sorted(patched):
        destination = recovered / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / name, destination)
    subprocess.run(["git", "apply", "--reverse", "--whitespace=nowarn", str(root / metadata["patch"])],
                   cwd=recovered, check=True)
    for name in patched:
        if sha256(recovered / name) != upstream[name]:
            raise SystemExit(f"Unable to reconstruct pinned upstream file: {name}")

print("PASS: exact upstream source/license, reviewed patch, and Floe extensions")
