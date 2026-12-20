// swift-tools-version: 6.2
// SPDX-License-Identifier: MPL-2.0
import PackageDescription

let package = Package(
    name: "FloeAssistantKit",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [.library(name: "FloeAssistantKit", targets: ["FloeAssistantKit"])],
    dependencies: [.package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.8.0")],
    targets: [
        .target(name: "FloeAssistantKit", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "FloeAssistantKitTests", dependencies: [
            "FloeAssistantKit", .product(name: "GRDB", package: "GRDB.swift"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
