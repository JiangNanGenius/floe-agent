// SPDX-License-Identifier: MPL-2.0
import XCTest
@testable import FloeLinuxCore
@testable import FloeModels

/// Every test uses its own uniquely named root under the system temporary
/// directory; nothing shared, nothing fixed.
final class TestSandbox {
    let root: String
    let stateRoot: String
    let workspace: String

    init() {
        root = NSTemporaryDirectory() + "FloeLinuxTests-\(UUID().uuidString)"
        stateRoot = root + "/state"
        workspace = root + "/workspace"
        try? FileManager.default.createDirectory(atPath: stateRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
        chmod(stateRoot, 0o700)
        chmod(workspace, 0o700)
    }

    func layout(owner: String = "tester") throws -> FloeLinuxStateLayout {
        try FloeLinuxStateLayout.validate(stateRoot: stateRoot, workspace: workspace, owner: owner)
    }

    func readOnlyLayout() throws -> FloeLinuxStateLayout {
        try FloeLinuxStateLayout.validateStateRootOnly(stateRoot)
    }

    func writeWorkspaceFile(_ relative: String, contents: Data) throws {
        let path = workspace + "/" + relative
        let parent = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try contents.write(to: URL(fileURLWithPath: path))
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: root)
    }
}
