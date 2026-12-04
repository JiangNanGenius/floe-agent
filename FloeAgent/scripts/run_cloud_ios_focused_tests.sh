#!/usr/bin/env bash
set -euo pipefail

app_root="$(cd "$(dirname "$0")/.." && pwd)"
test_package="$(mktemp -d "${RUNNER_TEMP:-/tmp}/floe-ios-tests.XXXXXXXX")"
mkdir -p "$test_package"/{Markdown,MarkdownTests,Utilities,UtilitiesTests,Core,CoreTests}

cp "$app_root"/Sources/FloeMarkdown/*.swift "$test_package/Markdown/"
cp "$app_root"/Tests/FloeMarkdownTests/*.swift "$test_package/MarkdownTests/"
toolbox="$app_root/Modules/FloeToolbox"
cp "$toolbox"/Sources/FloeToolboxUtilities/{InstrumentMath,ToolboxRouteProgress,ToolboxTrip,ToolboxRouteArchive}.swift "$test_package/Utilities/"
cp "$toolbox"/Tests/FloeToolboxUtilitiesTests/{InstrumentMathTests,ToolboxRouteProgressTests,ToolboxTripTests,ToolboxRouteArchiveTests}.swift "$test_package/UtilitiesTests/"
cp "$app_root"/Sources/FloeCore/LatestMessageFollowState.swift "$test_package/Core/"
cp "$app_root"/Tests/FloeCoreTests/LatestMessageFollowStateTests.swift "$test_package/CoreTests/"

cat > "$test_package/Package.swift" <<'SWIFT'
// swift-tools-version: 6.2
import PackageDescription

let package = Package(name: "FloeCloudIOSFocusedTests", platforms: [.macOS(.v15)], targets: [
    .target(name: "FloeMarkdown", path: "Markdown"),
    .target(name: "FloeToolboxUtilities", path: "Utilities"),
    .target(name: "FloeCore", path: "Core"),
    .testTarget(name: "MarkdownTests", dependencies: ["FloeMarkdown"], path: "MarkdownTests"),
    .testTarget(name: "UtilitiesTests", dependencies: ["FloeToolboxUtilities"], path: "UtilitiesTests"),
    .testTarget(name: "CoreTests", dependencies: ["FloeCore"], path: "CoreTests"),
])
SWIFT
xcrun swift test --package-path "$test_package" --jobs 4
