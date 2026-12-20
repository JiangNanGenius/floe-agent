#!/bin/bash
# Pass the Debug products directory from the arm64 FloeMacOTACandidate build.
set -euo pipefail
products="${1:?expected DerivedData/Build/Products/Debug}"
maps="$products/../../Intermediates.noindex/GeneratedModuleMaps"
cd "$(dirname "$0")"
src=../../Sources/FloeMacUnified
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -swift-version 6 -strict-concurrency=complete "$src/MacComposerParity/MacComposerParityPolicy.swift" Composer/main.swift -o "$tmp/composer"
"$tmp/composer"
xcrun swiftc -swift-version 6 -strict-concurrency=complete -target arm64-apple-macosx15.0 \
    ../../../FloeAgent/Sources/FloeWorkspace/WorkspaceText{Policy,MutationContract}.swift \
    -Xcc "-fmodule-map-file=$maps/CFloeExtentShim.modulemap" \
    -Xcc "-fmodule-map-file=$maps/CFloeSparseRewriteShim.modulemap" \
    -I "$products" "$src"/MacProjectRecovery/*.swift RecoveryEngineTests.swift \
    "$products"/{FloeCore,Crypto,CFloeExtentShim,CFloeSparseRewriteShim}.o "$products/libFloeMacBridgeProtocol.a" -o "$tmp/recovery"
"$tmp/recovery"
