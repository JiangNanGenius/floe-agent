#!/bin/bash
# Build the actual wire and client sources without touching SwiftPM's shared scratch.
# INPUTS points to a native macOS Debug products folder containing the pinned
# IrohLib, libiroh_ffi, and FloeDesktopSync dependencies. OUT is isolated scratch.
set -euo pipefail
cd "$(dirname "$0")/../../.."
: "${INPUTS:?Supply macOS Debug products}" "${OUT:?Supply an isolated test output directory}"
mkdir -p "$OUT"
tests=FloeAgent/Tests/DeviceNetwork
app=FloeAgent/FloeApp/Settings
python3 -B "$tests/verify_vectors.py" -v
args=(-swift-version 6 -I "$OUT" -I "$INPUTS" -I "$INPUTS/include" -parse-as-library)
for name in FloeDeviceLink FloeDeviceSync; do
    xcrun swiftc "${args[@]}" -enable-testing -whole-module-optimization -module-name "$name" \
        -emit-module -emit-module-path "$OUT/$name.swiftmodule" -emit-object -o "$OUT/$name.o" \
        "FloeDeviceLink/Sources/$name/"*.swift
done
xcrun swiftc "${args[@]}" "$app/RemoteWorkJournal.swift" "$app/RemoteProjectSession.swift" \
    "$tests/RemoteProjectChecks.swift" "$OUT/FloeDeviceLink.o" "$OUT/FloeDeviceSync.o" \
    "$INPUTS/FloeDesktopSync.o" "$INPUTS/IrohLib.o" "$INPUTS/libiroh_ffi.a" \
    -framework Security -framework SystemConfiguration -framework CoreFoundation -o "$OUT/RemoteProjectChecks"
"$OUT/RemoteProjectChecks"
probe=$(mktemp -d "$OUT/cold.XXXXXXXX")
trap 'rm -rf "$probe"' EXIT
for stage in send recover revoke after; do
    "$OUT/RemoteProjectChecks" "$stage" "$probe"
done
