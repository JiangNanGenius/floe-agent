// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeToolboxUtilities
@testable import FloeMacToolbox

@MainActor @Suite struct MacTimerReportTests {
    private func writeSnapshot(root: URL) async throws -> String {
        let clock = MacSilentTimekeeping(store: MacSilentClockStore(root: root))
        await clock.load()
        try #require(clock.loaded)
        clock.startStopwatch()
        for _ in 0..<2 {
            try await Task.sleep(for: .milliseconds(15))
            clock.lap()
        }
        clock.pauseStopwatch()
        clock.addTimer(name: "=验收,\"第二批\"", seconds: 90)
        let timer = try #require(clock.archive.timers.first)
        clock.pause(timer.id)
        clock.closeAdmissions()
        try #require(await clock.drain(timeout: 2))
        return clock.archive.csv(at: .now)
    }

    @Test func macStoreRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = try await writeSnapshot(root: root)
        let csv = root.appendingPathComponent("report.csv")
        try Data(snapshot.utf8).write(to: csv, options: .withoutOverwriting)
        let restored = MacSilentTimekeeping(store: MacSilentClockStore(root: root))
        await restored.load()
        try #require(restored.loaded)
        let content = try String(contentsOf: csv, encoding: .utf8)
        #expect(content == restored.archive.csv(at: .now))
        #expect(content.components(separatedBy: "\r\n").filter { $0.hasPrefix("Lap,") }.count == 2)
        #expect(content.contains("Timer,\"'=验收,\"\"第二批\"\"\""))
        #expect(restored.archive.timers.first?.phase == .paused)
        #expect(restored.archive.stopwatch.running == false)
        restored.closeAdmissions()
        #expect(await restored.drain(timeout: 2))
    }
}
