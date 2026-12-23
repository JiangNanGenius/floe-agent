// SPDX-License-Identifier: MPL-2.0
import XCTest
@testable import FloeLinuxCore

final class StateLayoutTests: XCTestCase {
    var sandbox: TestSandbox!
    override func setUp() { sandbox = TestSandbox() }
    override func tearDown() { sandbox.cleanup() }

    func testValidLayout() throws {
        let layout = try sandbox.layout(owner: "host-a")
        XCTAssertEqual(layout.stateRoot, sandbox.stateRoot)
        XCTAssertEqual(layout.workspace, sandbox.workspace)
        XCTAssertEqual(layout.owner, "host-a")
    }

    func testRejectsMissingStateRoot() {
        XCTAssertThrowsError(
            try FloeLinuxStateLayout.validate(
                stateRoot: sandbox.root + "/nope",
                workspace: sandbox.workspace,
                owner: "a"
            )
        ) { error in
            guard case FloeLinuxHostError.invalidStateLayout = error else {
                return XCTFail("expected invalidStateLayout, got \(error)")
            }
        }
    }

    func testRejectsNonPrivateStateRoot() throws {
        chmod(sandbox.stateRoot, 0o755)
        XCTAssertThrowsError(try sandbox.layout()) { error in
            guard case FloeLinuxHostError.invalidStateLayout(let detail) = error else {
                return XCTFail("expected invalidStateLayout, got \(error)")
            }
            XCTAssertTrue(detail.contains("0700"), detail)
        }
    }

    func testRejectsSymlinkStateRoot() throws {
        let link = sandbox.root + "/state-link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: sandbox.stateRoot)
        XCTAssertThrowsError(
            try FloeLinuxStateLayout.validate(stateRoot: link, workspace: sandbox.workspace, owner: "a")
        ) { error in
            guard case FloeLinuxHostError.invalidStateLayout(let detail) = error else {
                return XCTFail("expected invalidStateLayout, got \(error)")
            }
            XCTAssertTrue(detail.contains("symbolic link"), detail)
        }
    }

    func testRejectsNestedRoots() throws {
        let nestedWorkspace = sandbox.stateRoot + "/workspace"
        try FileManager.default.createDirectory(atPath: nestedWorkspace, withIntermediateDirectories: true)
        XCTAssertThrowsError(
            try FloeLinuxStateLayout.validate(stateRoot: sandbox.stateRoot, workspace: nestedWorkspace, owner: "a")
        ) { error in
            guard case FloeLinuxHostError.invalidStateLayout(let detail) = error else {
                return XCTFail("expected invalidStateLayout, got \(error)")
            }
            XCTAssertTrue(detail.contains("nested"), detail)
        }
    }

    func testRejectsEmptyAndControlCharOwner() {
        XCTAssertThrowsError(try sandbox.layout(owner: "")) { error in
            guard case FloeLinuxHostError.invalidStateLayout = error else {
                return XCTFail("expected invalidStateLayout, got \(error)")
            }
        }
        XCTAssertThrowsError(try sandbox.layout(owner: "bad\u{0}owner")) { error in
            guard case FloeLinuxHostError.invalidStateLayout = error else {
                return XCTFail("expected invalidStateLayout, got \(error)")
            }
        }
    }
}
