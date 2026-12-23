// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
@testable import FloeLinuxCore

final class ExecutionBoundaryTests: XCTestCase {
    func testAliasCannotPutWorkspaceInsidePrivateHistory() throws {
        let sandbox = TestSandbox()
        defer { sandbox.cleanup() }
        let link = sandbox.root + "/alias"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: sandbox.stateRoot)
        try FileManager.default.createDirectory(atPath: sandbox.stateRoot + "/nested", withIntermediateDirectories: false)
        XCTAssertThrowsError(try FloeLinuxStateLayout.validate(
            stateRoot: sandbox.stateRoot, workspace: link + "/nested", owner: "test"))
    }

    func testNoRunFromStatusLayoutOrRedirectedRunsDirectory() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.cleanup() }
        try FileManager.default.createSymbolicLink(atPath: sandbox.stateRoot + "/runs", withDestinationPath: sandbox.workspace)
        for layout in try [sandbox.readOnlyLayout(), sandbox.layout()] {
            let host = FloeLinuxTaskHost(layout: layout)
            do {
                _ = try await host.run(descriptor: .init(taskName: "test", workload: FloeLinuxWorkspaceSummaryWorkload()))
                XCTFail("expected rejection")
            } catch FloeLinuxHostError.invalidStateLayout { }
            let items = try await host.list()
            XCTAssertTrue(items.isEmpty)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: sandbox.workspace).isEmpty)
    }

    func testScheduledReplaysUseMostRecentInterval() throws {
        let id = UUID()
        let start = "2026-12-01T00:00:00Z"
        let anchor = try XCTUnwrap(ISO8601DateFormatter().date(from: start))
        func plan(_ offset: Double) throws -> FloeLinuxSchedule {
            try FloeLinuxSchedule(id: id, cadence: "interval", at: start, timezone: nil,
                                  interval: 60, now: anchor.addingTimeInterval(offset))
        }
        XCTAssertNil(try plan(-1).occurrenceID)
        XCTAssertEqual(try plan(121).occurrenceID, try plan(179).occurrenceID)
        XCTAssertNotEqual(try plan(179).occurrenceID, try plan(180).occurrenceID)
        XCTAssertEqual(try plan(181).nextFireTime, anchor.addingTimeInterval(240))
    }
}
