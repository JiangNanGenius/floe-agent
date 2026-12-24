// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeToolboxUtilities

@Suite struct EverydayReportTests {
    @Test func pausedTimersSurviveReopenAndExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("time.json")
        let process = UUID()
        func now(_ seconds: Double) -> ToolboxTimeSample {
            .init(wall: Date(timeIntervalSince1970: 100 + seconds), continuous: seconds, process: process)
        }
        var state = ToolboxTimekeepingArchive()
        state.stopwatch.start(at: now(0))
        try state.stopwatch.lap(at: now(3))
        try state.stopwatch.lap(at: now(10))
        state.stopwatch.pause(at: now(12))
        var timer = try ToolboxCountdown(label: "\t=报价,\"明细\"\n表", duration: 60, now: now(0))
        timer.pause(at: now(12))
        state.timers = [timer]
        try await ToolboxTimekeepingStore(url: url).save(state)
        var restored = try await ToolboxTimekeepingStore(url: url).load()
        restored.recover(at: now(50))
        #expect(restored.csv(at: now(50)) == state.csv(at: now(12)))
        restored.stopwatch.start(at: now(50))
        restored.timers[0].resume(at: now(50))
        let report = restored.csv(at: now(52))
        let file = root.appendingPathComponent("time.csv")
        try Data(report.utf8).write(to: file, options: .withoutOverwriting)
        let rows = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\r\n")
        #expect(rows.count == 5)
        #expect(rows.contains("Lap,1,3.0,3.0,,,"))
        #expect(rows.contains("Lap,2,7.0,10.0,,,"))
        #expect(rows.contains("Stopwatch,,,14.0,,,running"))
        #expect(rows.contains("Timer,\"' =报价,\"\"明细\"\" 表\",,,60.0,46.0,running"))
        #expect(restored.csv(at: now(99)).hasSuffix(",0.0,finished"))
        #expect(restored.timers[0].phase == .running)
    }

    @Test func recalibrationAndUnits() throws {
        var store = PhotoMeasureStore()
        #expect(store.measurementCSV(mode: .length, unit: .meter) == nil)
        try store.addReferencePoint(.init(0,0))
        try store.addReferencePoint(.init(100,0))
        try store.applyCalibration(value: 10, unit: .centimeter)
        try store.addVertex(.init(0,0))
        try store.addVertex(.init(50,0))
        let csv = try #require(store.measurementCSV(mode: .length, unit: .centimeter))
        #expect(csv.contains("Reference,1,10.0,cm,100.0"))
        #expect(csv.contains("Total,1,5.0,cm,50.0"))
        #expect(store.measurementCSV(mode: .angle, unit: .meter) == nil)
        try store.applyCalibration(value: 20, unit: .centimeter)
        #expect(store.measurementCSV(mode: .length, unit: .millimeter)?.contains("Total,1,100.0,mm,50.0") == true)
        try store.addVertex(.init(50,50))
        #expect(store.measurementCSV(mode: .angle, unit: .meter)?.contains("Angle,1,90.0,deg,") == true)
        let area = try #require(store.measurementCSV(mode: .area, unit: .centimeter))
        #expect(area.contains("Area,1,50.0,cm²,1250.0"))
        store.clearVertices()
        #expect(store.measurementCSV(mode: .area, unit: .centimeter) == nil)
    }
}
