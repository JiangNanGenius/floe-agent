#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Project immutable inputs without reading or editing a concurrent checkout.
set -euo pipefail
cd "$(dirname "$0")/../.."
dest=$1
mkdir -m 700 "$dest"
base=8d2172da67b03794eb03bf78ef47e653a7edb609
loop=03d9c55120d4ef6c7d64b204aa2da8cf9f0d1335
git show "$base:FloeWindows/Core/manifest/sources.json" | python3 -c 'import json,sys
for target in json.load(sys.stdin)["targets"].values():
    for f in target["files"]: print(f["src"])' > "$dest/paths"
files=()
while IFS= read -r file; do files+=("$file"); done < "$dest/paths"
git archive "$base" FloeWindows/Core FloeAgent/Sources/FloeSecurity/Resources "${files[@]}" | tar xf - -C "$dest"
# Share the iPad guard projection and progress-aware engine, keeping the
# existing Linux approval source, dependencies and wire protocol unchanged.
git archive "$loop" FloeWindows/Core/prepare.py \
    FloeWindows/Core/Sources/FloeWindowsCore/{ProviderRunEngine,DesktopToolProgress}.swift \
    FloeWindows/Core/Tests/FloeWindowsCoreTests/EngineLoopTests.swift | tar xf - -C "$dest"
