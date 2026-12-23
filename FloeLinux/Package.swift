// swift-tools-version: 6.2
// SPDX-License-Identifier: MPL-2.0
//
// Floe Linux headless host for the shared Floe self core.
//
// The FloeCore, FloeModels and FloeProviders targets below are SLICES of the exact upstream
// FloeAgent sources: every source file is a symlink, and
// Sources/UPSTREAM.json binds each file to its canonical upstream path and
// SHA-256 (verify with Scripts/verify-upstream.sh). They keep the real module
// names so the host compiles against the shared domain types under their
// canonical identities; when the full modules compile on Linux these slices
// are replaced by the complete upstream directories without host rewrites.
// This package does not implement a second agent loop, tool policy or
// persistence model, and it opens no network listener.
import PackageDescription

let upstreamSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableExperimentalFeature("StrictConcurrency"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "FloeLinux",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "FloeLinuxCore", targets: ["FloeLinuxCore"]),
        .executable(name: "floe-linux", targets: ["floe-linux"]),
    ],
    dependencies: [
        // Existing pinned dependency of the repository (same pin the
        // FloeMacSelfCore composition layer uses). The upstream Digest.swift
        // links this exact copy, never a second incompatible version.
        .package(path: "../FloeAgent/ThirdParty/swift-crypto"),
    ],
    targets: [
        // Exact upstream FloeCore bytes (see Sources/UPSTREAM.json).
        .target(
            name: "FloeCore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto")
            ],
            path: "Sources/FloeCore",
            swiftSettings: upstreamSwiftSettings
        ),
        // Exact upstream FloeModels bytes. Keeps `import FloeCore` working
        // against the slice above under the canonical module name.
        .target(
            name: "FloeModels",
            dependencies: [
                "FloeCore",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/FloeModels",
            swiftSettings: upstreamSwiftSettings
        ),
        .target(name: "CFloeProcess"),
        .target(name: "FloeProviders", swiftSettings: upstreamSwiftSettings),
        .target(
            name: "FloeLinuxCore",
            dependencies: ["CFloeProcess", "FloeProviders", "FloeCore", "FloeModels", .product(name: "Crypto", package: "swift-crypto")],
            path: "Sources/FloeLinuxCore",
            swiftSettings: upstreamSwiftSettings
        ),
        .executableTarget(
            name: "floe-linux",
            dependencies: ["FloeLinuxCore"],
            path: "Sources/floe-linux",
            swiftSettings: upstreamSwiftSettings
        ),
        .testTarget(
            name: "FloeLinuxCoreTests",
            dependencies: ["FloeLinuxCore", "FloeModels", "FloeCore"],
            path: "Tests/FloeLinuxCoreTests",
            swiftSettings: upstreamSwiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
