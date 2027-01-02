#!/usr/bin/env python3
"""Materialize the FloeWindows/Core generated sources.

Copies the tracked upstream files listed in manifest/sources.json into
Generated/ (byte-identical by default) and applies the documented Windows
patch sites from Patches/. Every input is pinned by SHA-256: any upstream
drift fails closed before anything is written. Generated/ is git-ignored and
rebuilt deterministically; no symlinks are ever created.

Usage (from FloeWindows/Core):
    python3 prepare.py            # materialize Generated/
    python3 prepare.py --check    # verify pins + patch anchors only

Python 3.9+ (macOS system interpreter), stdlib only. Windows: py -3 prepare.py.
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import sys

CORE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(CORE))
MANIFEST = os.path.join(CORE, "manifest", "sources.json")
GENERATED = os.path.join(CORE, "Generated")


class PrepareError(Exception):
    pass


def sha256_of_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def read_pinned(root_relative_src: str) -> bytes:
    path = os.path.join(ROOT, root_relative_src)
    if not os.path.isfile(path):
        raise PrepareError(f"missing tracked input: {root_relative_src}")
    with open(path, "rb") as fh:
        return fh.read()


def load_patch_hunks(patches_dir: str, name: str) -> list[dict]:
    """A patch is a directory under Patches/ holding ordered hunk files:
    000-anchor.txt + 000-replacement.txt, 001-..., etc."""
    pdir = os.path.join(patches_dir, name)
    if not os.path.isdir(pdir):
        raise PrepareError(f"patch '{name}' has no directory {pdir}")
    hunks = []
    idx = 0
    while True:
        anchor_path = os.path.join(pdir, f"{idx:03d}-anchor.txt")
        repl_path = os.path.join(pdir, f"{idx:03d}-replacement.txt")
        if not os.path.exists(anchor_path) and not os.path.exists(repl_path):
            if idx == 0:
                raise PrepareError(f"patch '{name}' is empty")
            break
        if not (os.path.exists(anchor_path) and os.path.exists(repl_path)):
            raise PrepareError(f"patch '{name}' hunk {idx} needs both anchor and replacement")
        with open(anchor_path, "r", encoding="utf-8") as fh:
            anchor = fh.read()
        with open(repl_path, "r", encoding="utf-8") as fh:
            replacement = fh.read()
        hunks.append({"anchor": anchor, "replacement": replacement})
        idx += 1
    return hunks


def apply_patch(name: str, data: bytes, hunks: list[dict], src: str) -> bytes:
    text = data.decode("utf-8")
    for i, hunk in enumerate(hunks):
        anchor = hunk["anchor"]
        count = text.count(anchor)
        if count != 1:
            raise PrepareError(
                f"patch '{name}' hunk {i} anchor occurs {count} times in {src} "
                f"(expected exactly 1); upstream text drifted — re-derive the anchor")
        text = text.replace(anchor, hunk["replacement"], 1)
    return text.encode("utf-8")


def provenance(runtime: bytes) -> bytes:
    """Project only the upstream pure capture classifier, not the app actor."""
    start = b"    static func executionWasTruncated("
    end = b"    /// Removes retained captured results for one task"
    if runtime.count(start) != 1 or runtime.count(end) != 1 or runtime.index(start) >= runtime.index(end):
        raise PrepareError("Review AgentRuntime result provenance anchors")
    methods = runtime[runtime.index(start):runtime.index(end)]
    if methods.count(b"static func ") != 3 or b"static func legacyShellCut(" not in methods \
            or b"static func reportsExecutionCaptureTruncation(" not in methods:
        raise PrepareError("Review projected provenance functions")
    return (b"\nimport FloeModels\nextension ToolResultPagingTool {\n" +
            methods.replace(start, b"    public static func executionWasTruncated(", 1) + b"}\n")


def tool_loop_guard(runtime: bytes) -> bytes:
    """Project the iPad harness without bringing in the Apple runtime actor."""
    start = b"struct ToolLoopGuardrailDecision {"
    end = b"/// Dispatch-time budget for cross-turn tool-pair replay."
    if runtime.count(start) != 1 or runtime.count(end) != 1 or runtime.index(start) >= runtime.index(end):
        raise PrepareError("Review AgentRuntime tool loop anchors")
    guard = runtime[runtime.index(start):runtime.index(end)]
    # Only access levels change. Keep all state and decision logic upstream.
    for member in [start, b"struct ToolLoopGuard {", b"var shouldStop: Bool",
                   b"mutating func beginSettleBatch(", b"mutating func endSettleBatch(",
                   b"mutating func record(", b"mutating func blockDecision(",
                   b"static func canonicalRoute("]:
        if guard.count(member) != 1:
            raise PrepareError(f"Review shared tool loop member {member!r}")
        guard = guard.replace(member, b"package " + member)
    guard = guard.replace(b"package struct ToolLoopGuard {",
                          b"package struct ToolLoopGuard {\n    package init() {}")
    return b"import Foundation\nimport FloeCore\nimport FloeModels\n" + guard


def main(argv: list[str]) -> int:
    check_only = "--check" in argv
    with open(MANIFEST, "r", encoding="utf-8") as fh:
        manifest = json.load(fh)
    patches_dir = os.path.join(CORE, manifest["patches_dir"])

    plan = []  # (dest_path, bytes, src_label)
    errors = []
    for target, spec in manifest["targets"].items():
        for entry in spec["files"]:
            src = entry["src"]
            label = f"{target}: {src}"
            try:
                data = read_pinned(src)
            except PrepareError as exc:
                errors.append(str(exc))
                continue
            digest = sha256_of_bytes(data)
            if digest != entry["sha256"]:
                errors.append(
                    f"{label}: sha256 mismatch (upstream drifted). "
                    f"got {digest}, manifest pins {entry['sha256']}. "
                    f"Re-run tools/build_manifest.py and re-verify patches.")
                continue
            for patch_name in entry.get("patches", []):
                try:
                    hunks = load_patch_hunks(patches_dir, patch_name)
                    data = apply_patch(patch_name, data, hunks, src)
                except PrepareError as exc:
                    errors.append(f"{label}: {exc}")
                    data = None
                    break
            if data is None:
                continue
            plan.append((os.path.join(GENERATED, *entry["dest"].split("/")), data, label))

    # Start from the pinned, already ported modules. The full Apple target
    # is excluded from both desktop shipping graphs. No second source pin.
    result_files = {
        "ToolResultCaptureStore.swift": "desktop-volatile-capture",
        "ToolResultSelection.swift": None,
        "ToolResultPagingTool.swift": "desktop-paging",
    }
    for filename, adapter in result_files.items():
        source = os.path.join(GENERATED, "Sources", "FloeAgentRuntime", filename)
        matches = [body for path, body, _ in plan if path == source]
        if len(matches) != 1:
            errors.append(f"Expected one pinned runtime input for {filename}")
            continue
        body = matches[0]
        if adapter:
            try:
                body = apply_patch(adapter, body, load_patch_hunks(patches_dir, adapter), filename)
            except PrepareError as exc:
                errors.append(str(exc))
                continue
        if filename == "ToolResultPagingTool.swift":
            runtime = os.path.join(GENERATED, "Sources", "FloeAgentRuntime", "AgentRuntime.swift")
            upstream = [data for path, data, _ in plan if path == runtime]
            if len(upstream) != 1:
                errors.append("Missing or ambiguous pinned AgentRuntime source")
                continue
            try:
                body += provenance(upstream[0])
                plan.append((os.path.join(GENERATED, "Sources", "FloeDesktopResults", "ToolLoopGuard.swift"),
                             tool_loop_guard(upstream[0]), "FloeDesktopResults: AgentRuntime.ToolLoopGuard"))
            except PrepareError as exc:
                errors.append(str(exc))
                continue
        plan.append((os.path.join(GENERATED, "Sources", "FloeDesktopResults", filename),
                     body, f"FloeDesktopResults: {filename}"))

    for resource_dir, entries in manifest.get("resources", {}).items():
        for entry in entries:
            src = entry["src"]
            base = os.path.basename(src)
            try:
                data = read_pinned(src)
            except PrepareError as exc:
                errors.append(str(exc))
                continue
            digest = sha256_of_bytes(data)
            if digest != entry["sha256"]:
                errors.append(f"resource {src}: sha256 mismatch")
                continue
            plan.append((os.path.join(GENERATED, "Sources", resource_dir, base), data, src))


    if errors:
        for e in errors:
            print(f"ERROR: {e}", file=sys.stderr)
        print(f"prepare: {len(errors)} error(s); nothing written", file=sys.stderr)
        return 1

    if check_only:
        print(f"prepare --check: OK ({len(plan)} files, all pins and patch anchors verified)")
        return 0

    if os.path.isdir(GENERATED):
        shutil.rmtree(GENERATED)
    emitted = {}
    for dest, data, label in plan:
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "wb") as fh:
            fh.write(data)
        emitted[os.path.relpath(dest, GENERATED)] = sha256_of_bytes(data)
    receipt = {
        "version": manifest["version"],
        "files": len(plan),
        "sha256": emitted,
    }
    with open(os.path.join(GENERATED, "manifest.json"), "w", encoding="utf-8") as fh:
        json.dump(receipt, fh, indent=1, sort_keys=True)
        fh.write("\n")
    print(f"prepare: materialized {len(plan)} files into {os.path.relpath(GENERATED, CORE)}/")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
