#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# Two synthetic endpoints and a fresh Mac state directory. No Keychain,
# user pairings or public relay. Set FLOE_DRAFT_ADDRESS_MODE=advertised to
# exercise original interface hints instead of the default loopback test.
set -euo pipefail
cd "$(dirname "$0")/../../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
toolchain=$(xcodebuild -version | awk '/Build version/ {print $3}')
checkout=$(pwd | shasum -a 256 | cut -c1-12)
work="${FLOE_DRAFT_SCRATCH:-$HOME/Library/Caches/CodexBuild/FloeAgent/$checkout/$toolchain/PairedDrafts}"
mkdir -p "$work"
pkg="$work/PairTestHost"
mkdir -p "$pkg/Tests/HandOff" "$pkg/Sources"
ln -sfn "$PWD/FloeMacBridge/Sources/FloeMacBridgeProtocol" "$pkg/Sources/FloeMacBridgeProtocol"
cat > "$pkg/Package.swift" <<EOF
// swift-tools-version: 6.2
import PackageDescription
let package = Package(name:"PairTestHost", platforms:[.macOS(.v15)],
  dependencies:[.package(path:"$PWD/FloeDeviceLink")],
  targets:[.target(name:"FloeMacBridgeProtocol"),
           .testTarget(name:"HandOff",dependencies:["FloeMacBridgeProtocol",.product(name:"FloeDeviceLink",package:"FloeDeviceLink"),.product(name:"FloeDeviceSync",package:"FloeDeviceLink")])])
EOF
cp FloeDeviceLink/Package.resolved "$pkg/Package.resolved"
# Compile the actual mobile transport without its UIKit guard in this Mac test host.
sed -n '/^public protocol MacBridgeProjectFollowUpTransport/,/^}/p' \
    FloeAgent/Sources/FloeExecution/MacBridge/MacBridgeProjectFollowUpClient.swift > "$pkg/Tests/HandOff/Transport.swift"
sed '/^#if canImport(UIKit)/d; /^#endif/d; /^import FloeExecution/d' \
    FloeAgent/FloeApp/Assistant/PairedDraftTransport.swift >> "$pkg/Tests/HandOff/Transport.swift"
cp FloeAgent/Qualification/PairedDrafts/PairedDraftFlowTests.swift \
   FloeMacBridge/Sources/FloeMacBridgeApp/{BridgePaths,BridgeProjectFollowUpEngine,PairedDraftHost}.swift "$pkg/Tests/HandOff/"
swift test --package-path "$pkg" --scratch-path "$work/pair-run" --disable-automatic-resolution -j 3 --filter testRecoveryAndOfflineFollowUp
