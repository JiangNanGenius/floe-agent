// SPDX-License-Identifier: MPL-2.0
import Foundation
import Synchronization
import Testing
@testable import FloeDeviceSync

@Suite(.serialized) @MainActor
struct DeviceFollowTests {
    private final class Clock: Sendable {
        let value = Mutex<Int64>(1_800_000_000)
        func read() -> Int64 { value.withLock { $0 } }
        func day(_ n: Int64 = 1) { value.withLock { $0 += n * 86400 } }
    }

    @MainActor private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let clock = Clock()
        var peerEnabled = true
        var files = true
        var checkCount = 0
        var revokeAt: Int?
        let id = UUID()
        var grant = UUID()
        var project: DeviceTaskProject { .init(projectID: id, grantID: grant, name: "项目", files: files) }
        var root: URL { directory.appendingPathComponent("workspace") }
        var data: URL { root.appendingPathComponent("offers.csv") }
        var notes: URL { root.appendingPathComponent("notes") }
        let sample = Data("项目,数量,单价\r\n支架,3,14\r\n螺丝,2,\r\n".utf8)

        init() throws {
            try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
            try sample.write(to: data)
            try Data("交期周五".utf8).write(to: notes.appendingPathComponent("brief.md"))
        }

        func make(_ capable: Bool = true) -> DeviceTaskHost {
            let clock = clock
            let follow = DeviceFollowHost(directory: directory.appendingPathComponent("jobs"), now: { clock.read() }) {
                [self] peer, projectID, grantID in
                guard peerEnabled, files, peer == "peer", id == projectID, grant == grantID else {
                    throw DeviceHistorySyncError.notShared
                }
                return .init(scope: "root", url: root, guardCurrent: { [self] in
                    try await check(grantID)
                })
            }
            return DeviceTaskHost(directory: directory.appendingPathComponent("receipts"), follow: capable ? follow : nil,
                projects: { [self] peer in
                    guard peerEnabled else { throw DeviceHistorySyncError.notShared }
                    return [project]
                }, mutate: { _,_ in Issue.record("Ordinary task invoked"); throw DeviceHistorySyncError.notShared },
                snapshot: { _,_ in throw DeviceHistorySyncError.notShared },
                result: { _,_ in throw DeviceHistorySyncError.notShared })
        }

        func check(_ id: UUID) throws {
            checkCount += 1
            if revokeAt == checkCount { files = false }
            guard peerEnabled, files, grant == id else { throw DeviceHistorySyncError.notShared }
        }

        func send(_ host: DeviceTaskHost, _ request: DeviceTaskRequest, peer: String = "peer") async throws -> DeviceTaskReply {
            let bytes = try await host.handle(peer, payload: deviceCanonical(request))
            let answer = try JSONDecoder().decode(DeviceTaskReply.self, from: bytes)
            try answer.validate(for: request)
            return answer
        }

        func wait(_ host: DeviceTaskHost, _ planID: UUID, _ count: Int) async throws -> DeviceFollowPlan {
            for _ in 0..<100 {
                if let plan = try await send(host, .followStatus(project: project, planID: planID)).plan, plan.checks.count == count {
                    return plan
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw DeviceHistorySyncError.unavailable
        }
    }

    @Test func restartsAndControls() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let startID = UUID()
        let start = DeviceTaskRequest.followStart(project: f.project, operationID: startID, folder: ".", kind: .quote)
        let first = f.make()
        _ = try await f.send(first, start)
        let initial = try await f.wait(first, startID, 1)
        #expect(initial.checks.first?.draft?.contains("42") == true)
        #expect(initial.checks.first?.draft?.contains("螺丝,2, ·") == true)
        #expect(initial.checks.first?.draft?.contains("交期周五") == false)
        #expect(initial.nextAt == f.clock.read() + 86400)
        let second = f.make()
        #expect(try await f.send(second, .receipt(project: f.project, operationID: startID)).receipt?.planID == startID)
        #expect(try await f.send(second, start).receipt?.planID == startID)
        await #expect(throws: DeviceHistorySyncError.conflict) {
            try await f.send(second, .followStart(project: f.project, operationID: startID, folder: ".", kind: .quote, once: true))
        }
        await #expect(throws: DeviceHistorySyncError.conflict) {
            try await f.send(second, .followStart(project: f.project, operationID: UUID(), folder: ".", kind: .quote))
        }
        f.clock.day(3)
        try await second.follow?.runDue()
        try await second.follow?.runDue()
        let back = try await f.wait(second, startID, 2)
        #expect(back.checks.map(\.outcome) == [.draft, .unchanged])
        #expect(back.nextAt == f.clock.read() + 86400)
        let pause = DeviceTaskRequest.followControl(project: f.project, operationID: UUID(), planID: startID, action: .pause, revision: 1)
        _ = try await f.send(second, pause)
        f.clock.day()
        try await second.follow?.runDue()
        let paused = try await f.wait(second, startID, 2)
        #expect(paused.nextAt == nil && paused.state == .paused)
        await #expect(throws: DeviceHistorySyncError.conflict) {
            try await f.send(second, .followControl(project: f.project, operationID: UUID(), planID: startID, action: .resume, revision: 1))
        }
        try Data("项目,数量,单价\n支架,2,14.50".utf8).write(to: f.data)
        _ = try await f.send(second, .followControl(project: f.project, operationID: UUID(), planID: startID, action: .resume, revision: 2))
        let resumed = try await f.wait(second, startID, 3)
        #expect(resumed.checks.last?.draft?.contains("29") == true)
        _ = try await f.send(second, pause)
        #expect(try await f.wait(second, startID, 3).state == .active)
        _ = try await f.send(second, .followControl(project: f.project, operationID: UUID(), planID: startID, action: .stop, revision: 3))
        f.clock.day()
        try await f.make().follow?.runDue()
        #expect(try await f.wait(second, startID, 3).state == .stopped)
    }

    @Test func onceIsolationAndAuthorization() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let host = f.make()
        let project = f.project
        let id = UUID()
        let start = DeviceTaskRequest.followStart(project: project, operationID: id, folder: "notes", kind: .brief, once: true)
        #expect(try await f.send(f.make(false), .directory).projects?.first?.followVersion == nil)
        f.files = false
        #expect(try await f.send(host, .directory).projects?.first?.followVersion == nil)
        await #expect(throws: DeviceHistorySyncError.notShared) { try await f.send(host, start) }
        f.files = true
        #expect(try await f.send(host, .directory).projects?.first?.followVersion == 1)
        try FileManager.default.createSymbolicLink(at: f.notes.appendingPathComponent("other.md"), withDestinationURL: f.data)
        try Data("HIDDEN".utf8).write(to: f.notes.appendingPathComponent("private_key.md"))
        _ = try await f.send(host, start)
        let plan = try await f.wait(host, id, 1)
        #expect(plan.state == .stopped && plan.nextAt == nil && plan.once == true)
        let draft = try #require(plan.checks.first?.draft)
        #expect(draft.contains("交期周五") && !draft.contains("支架") && !draft.contains("HIDDEN"))
        f.clock.day()
        try await f.make().follow?.runDue()
        #expect(try await f.wait(host, id, 1) == plan)
        await #expect(throws: DeviceHistorySyncError.conflict) {
            try await f.send(host, .followControl(project: project, operationID: UUID(), planID: id, action: .resume, revision: 1))
        }
        await #expect(throws: DeviceHistorySyncError.notShared) {
            try await f.send(host, .followStatus(project: project, planID: id), peer: "other")
        }
        for path in ["/", "../", "..", ".git", "a/../b", "a\\b", "a//b", ".ssh", ".floe"] {
            #expect(!DeviceFollowPlan.permitsFolder(path))
        }
        f.grant = UUID()
        await #expect(throws: DeviceHistorySyncError.notShared) { try await f.send(host, .receipt(project: project, operationID: id)) }
        await #expect(throws: DeviceHistorySyncError.notShared) { try await f.send(host, .followStatus(project: f.project, planID: id)) }
    }

    @Test func revokedWhileReadingAndChangedFolder() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let host = f.make()
        let id = UUID()
        _ = try await f.send(host, .followStart(project: f.project, operationID: id, folder: "notes", kind: .brief))
        _ = try await f.wait(host, id, 1)
        f.clock.day()
        f.revokeAt = f.checkCount + 2
        try await host.follow?.runDue()
        #expect(!f.files)
        await #expect(throws: DeviceHistorySyncError.notShared) { try await f.send(host, .followStatus(project: f.project, planID: id)) }
        f.files = true
        let before = try await f.wait(host, id, 1)
        #expect(before.checks.count == 1)
        try FileManager.default.moveItem(at: f.notes, to: f.root.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: f.notes, withIntermediateDirectories: false)
        try Data("OTHER".utf8).write(to: f.notes.appendingPathComponent("brief.md"))
        try await host.follow?.runDue()
        let latest = try await f.wait(host, id, 2)
        #expect(latest.checks.last?.outcome == .failed && latest.checks.last?.draft == nil)
        #expect(try Data(contentsOf: f.data) == f.sample)
    }
}

extension DeviceFollowTests {
    @Test func perFileChangesAcrossRestart() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let first = f.make(), id = UUID()
        _ = try await f.send(first, .followStart(project: f.project, operationID: id, folder: ".", kind: .quote))
        let original = try await f.wait(first, id, 1)
        #expect(original.checks.first?.draft?.contains("支架") == true)
        func afterRestart() async throws -> DeviceFollowCheck {
            f.clock.day()
            let host = f.make()
            try await host.follow?.runDue()
            let reply = try await f.send(host, .followStatus(project: f.project, planID: id))
            return try #require(reply.plan?.checks.last)
        }
        let extra = f.root.appendingPathComponent("add.csv")
        try Data("项目,数量,单价\n滚轮,5,13".utf8).write(to: extra)
        let addition = try await afterRestart()
        #expect(addition.draft?.contains("滚轮") == true && addition.draft?.contains("65") == true)
        #expect(addition.draft?.contains("支架") == false && addition.draft?.contains("offers.csv") == false)
        #expect(try await afterRestart().outcome == .unchanged)
        try Data("项目,数量,单价\n盖板,2,6".utf8).write(to: extra)
        let broken = f.root.appendingPathComponent("incomplete.txt")
        try Data([0xff, 0x80]).write(to: broken)
        #expect(try await afterRestart().outcome == .failed)
        try FileManager.default.removeItem(at: broken)
        let retry = try await afterRestart()
        #expect(retry.draft?.contains("盖板") == true && retry.draft?.contains("支架") == false)
        try FileManager.default.removeItem(at: extra)
        #expect(try await afterRestart().outcome == .unchanged)
        try FileManager.default.removeItem(at: f.data)
        #expect(try await afterRestart().outcome == .empty)
        try f.sample.write(to: f.data)
        #expect(try await afterRestart().draft?.contains("支架") == true)
        let last = try await f.wait(f.make(), id, 7)
        #expect(last.checks.count == 7 && last.checks.last?.at == f.clock.read())
    }
}
