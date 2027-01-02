// swift-tools-version: 6.4
// SPDX-License-Identifier: MPL-2.0
//
// Floe Windows Core — SwiftPM package for the FloeCoreHost headless Windows
// executable (Windows 11 x64, Swift 6.4) and its macOS compile-check twin.
//
// Every Floe* target below is a GENERATED slice of the exact upstream
// FloeAgent sources (byte-identical modulo the documented Windows patch
// sites in Patches/; see PROVENANCE.md). Run `python3 prepare.py` to
// materialize Generated/ from manifest/sources.json (SHA-256 pinned, no
// symlinks). GRDB, GRDBSQLite and FloeTransport are the tracked vendored
// ports from FloeAndroid/shared. No Apple binary dependencies are linked;
// all Apple-only imports are upstream guard points, not build inputs.

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableExperimentalFeature("StrictConcurrency"),
    .enableUpcomingFeature("InferSendableFromCaptures"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

#if os(Linux)
// The Linux projection stages sources and tests only.
let supportFiles: [String] = []
#else
let supportFiles = ["Patches", "tools", "scripts", "manifest", "prepare.py", "BUILDING.md", "README.md", "PROVENANCE.md"]
#endif

let package = Package(
    name: "FloeWindowsCore",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "FloeCoreHost", targets: ["FloeCoreHost"]),
        .library(name: "FloeWindowsCore", targets: ["FloeWindowsCore"]),
    ],
    dependencies: [
        // Repository-vendored swift-crypto (3.15.1 + documented Floe patch;
        // FLOE_UPSTREAM.json pins the exact upstream revision). The same
        // dependency FloeAgent/FloeLinux build against; no network fetch is
        // required and the Windows build cannot drift from the reviewed copy.
        .package(path: "../../FloeAgent/ThirdParty/swift-crypto"),
    ],
    targets: [
        // Vendored SQLite 3.54.1 amalgamation (tracked in
        // FloeAndroid/shared/Sources/GRDBSQLite; the NDK/SDK ships no
        // sqlite3 stub on the target platforms).
        .target(
            name: "GRDBSQLite",
            path: "Generated/Sources/GRDBSQLite",
            publicHeadersPath: ".",
            cSettings: [
                .define("SQLITE_ENABLE_FTS5", to: "1"),
                .define("SQLITE_THREADSAFE", to: "2"),
                .define("SQLITE_ENABLE_SNAPSHOT", to: "1"),
            ]
        ),
        // Vendored GRDB 7.8.0 (tracked port; upstream 7.8.0 already carries
        // its Windows conditions, plus the four documented `os(Windows)`
        // patch sites in Patches/grdb-windows-corelibs).
        .target(
            name: "GRDB",
            dependencies: ["GRDBSQLite"],
            path: "Generated/Sources/GRDB",
            swiftSettings: [.define("SQLITE_ENABLE_FTS5")]
        ),
        // Incremental bounded URLSessionDataDelegate transport (tracked
        // verbatim from FloeAndroid/shared/Sources/FloeTransport).
        .target(
            name: "FloeTransport",
            dependencies: [],
            path: "Generated/Sources/FloeTransport",
            swiftSettings: strictSettings
        ),
        .target(
            name: "FloeCore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Generated/Sources/FloeCore",
            swiftSettings: strictSettings
        ),
        .target(
            name: "FloeModels",
            dependencies: [
                "FloeCore",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Generated/Sources/FloeModels",
            swiftSettings: strictSettings
        ),
        .target(
            name: "FloeSecurity",
            dependencies: [
                "FloeCore", "FloeModels",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Generated/Sources/FloeSecurity",
            resources: [.copy("Resources/catastrophic-patterns.json")],
            swiftSettings: strictSettings
        ),
        .target(
            name: "FloeTools",
            dependencies: [
                "FloeCore", "FloeModels", "FloeTransport",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Generated/Sources/FloeTools",
            swiftSettings: strictSettings
        ),
        .target(
            name: "FloeProviders",
            dependencies: [
                "FloeCore", "FloeModels", "FloeTransport",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            // Keep Apple's internal adapter builders and stream boundary internal.
            // Linux stages both trees from this same package.
            path: ".",
            exclude: supportFiles + ["Tests", "Sources/FloeWindowsCore", "Sources/CQRRead", "Sources/FloeCoreHost",
                      "Generated/manifest.json", "Generated/Tests"] +
                     ["FloeCore", "FloeModels", "FloeSecurity", "FloeTools", "FloePersistence",
                      "FloeAgentRuntime", "FloeApproval", "FloeDesktopResults", "FloeTransport", "FloeToolboxCore", "FloeToolboxUtilities", "GRDB", "GRDBSQLite"].map { "Generated/Sources/" + $0 },
            sources: ["Generated/Sources/FloeProviders", "Sources/TemporaryProvider"],
            swiftSettings: strictSettings
        ),
        .target(
            name: "FloePersistence",
            dependencies: [
                "FloeCore", "FloeModels", "FloeSecurity", "GRDB",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Generated/Sources/FloePersistence",
            swiftSettings: strictSettings
        ),
        .target(
            name: "FloeAgentRuntime",
            dependencies: [
                "FloeCore", "FloeModels", "FloeProviders", "FloeTools",
                "FloePersistence", "FloeSecurity", "GRDB",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Generated/Sources/FloeAgentRuntime",
            swiftSettings: strictSettings
        ),
        // The portable slice is also consumed by the Linux host. It has no
        // dependency on the system tool registry or native execution targets.
        .target(
            name: "FloeDesktopResults",
            dependencies: ["FloeCore", "FloeModels", "FloeProviders"],
            path: "Generated/Sources/FloeDesktopResults",
            swiftSettings: strictSettings
        ),
        // Windows-specific adapters: the v1 UTF-8 JSONL wire protocol
        // (typed stdin operations / stdout events), the run engine driving
        // the real provider adapters + streaming tool loop, and the
        // in-memory-only credential supply. Keys never leave RAM.
        .target(
            name: "FloeApproval",
            dependencies: ["FloeCore", "FloeModels", "FloeSecurity", "FloeProviders"],
            path: "Generated/Sources/FloeApproval",
            swiftSettings: strictSettings
        ),
        .target(
            name: "FloeWindowsCore",
            dependencies: [
                "FloeCore", "FloeModels", "FloeProviders", "FloePersistence", "FloeDesktopResults", "FloeSecurity", "FloeApproval",
            ],
            path: "Sources/FloeWindowsCore",
            swiftSettings: strictSettings
        ),
        .target(
            name: "FloeToolboxCore",
            path: "Generated/Sources/FloeToolboxCore",
            swiftSettings: strictSettings
        ),
        .target(
            name: "FloeToolboxUtilities",
            dependencies: ["FloeToolboxCore", .product(name: "Crypto", package: "swift-crypto")],
            path: "Generated/Sources/FloeToolboxUtilities",
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "FloeToolboxUtilitiesTests",
            dependencies: ["FloeToolboxCore", "FloeToolboxUtilities"],
            path: "Generated/Tests/FloeToolboxUtilitiesTests",
            swiftSettings: strictSettings
        ),
        .target(
            name: "CQRRead",
            path: "Sources/CQRRead",
            publicHeadersPath: "include",
            cSettings: [.define("ZUECI_EMBED_NO_TO_ECI")],
            cxxSettings: [
                .headerSearchPath("zxing"),
                // Upstream HybridBinarizer writes threshold images if NDEBUG is absent.
                .define("NDEBUG"),
                .define("NOMINMAX", .when(platforms: [.windows])),
                .define("_CRT_SECURE_NO_WARNINGS", .when(platforms: [.windows])),
            ]
        ),
        .executableTarget(
            name: "FloeCoreHost",
            dependencies: ["FloeWindowsCore", "FloeToolboxCore", "FloeToolboxUtilities", "CQRRead"],
            path: "Sources/FloeCoreHost",
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "FloeWindowsCoreTests",
            dependencies: ["FloeWindowsCore", "FloeModels", "FloeProviders", "FloeDesktopResults"],
            path: "Tests/FloeWindowsCoreTests",
            swiftSettings: strictSettings
        ),
    ],
    swiftLanguageModes: [.v6],
    cxxLanguageStandard: .cxx20
)

#if os(Windows)
// Native tools and approvals belong to the .NET desktop host. Keep the
// POSIX tool store and its dependent runtime out of Windows test builds.
package.targets.removeAll { ["FloeTools", "FloeAgentRuntime"].contains($0.name) }
#endif
