#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Prepare the pinned shared Swift tool engine in a new private staging tree."""

import importlib.util
import shutil
import sys
from pathlib import Path

repo = Path(__file__).resolve().parents[2]
source = repo / "FloeWindows/Core"
dest = Path(sys.argv[1]).resolve()
dest.mkdir(parents=True, exist_ok=False)
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("shared", source / "prepare.py")
shared = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shared)
shared.GENERATED = str(dest / "Generated")
if shared.main([]):
    sys.exit(1)
for name in ["Sources", "Tests"]:
    shutil.copytree(source / name, dest / name)
# Linux uses the Linux CLI's toolchain and swift-asn1 pin. Keep the layout
# <stage>/FloeLinux/Engine so the vendored Crypto relative path is unchanged.
manifest = (source / "Package.swift").read_text()
assert manifest.startswith("// swift-tools-version: 6.4")
(dest / "Package.swift").write_text(
    manifest.replace("swift-tools-version: 6.4", "swift-tools-version: 6.2", 1).replace(
        "#if os(Windows)", "#if os(Windows) || os(Linux)"
    )
)
shutil.copyfile(repo / "FloeLinux/Package.resolved", dest / "Package.resolved")


# Apply only to the generated copy, after the shared pin check. Linux has
# no Apple app group. Use the shared bounded delegate for SSE on corelibs.
def patch(path, old, new, count):
    file = dest / "Generated/Sources" / path
    contents = file.read_text()
    if contents.count(old) != count:
        raise RuntimeError(f"Review Linux projection for {path}")
    file.write_text(contents.replace(old, new))


patch("FloeCore/WidgetTaskSnapshot.swift", "#if os(Windows)", "#if os(Windows) || os(Linux)", 1)
provider = "FloeProviders/ProviderAdapter.swift"
patch(provider, "#if os(Linux)", "#if false", 2)
patch(provider, "os(Windows) || os(macOS)", "os(Windows) || os(macOS) || os(Linux)", 4)
