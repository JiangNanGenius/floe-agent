// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeToolboxUtilities

// Only the owner of the serialized timer pipe can perform these actions.
private struct TimerAction: Decodable {
    enum Operation: String, Decodable {
        case read, start, lap, pause, reset, add, pauseTimer, resumeTimer, remove, csv
    }
    let op: Operation
    let revision: UInt64?
    let id: UUID?
    let label: String?
    let duration: Double?

    func apply(to archive: inout ToolboxTimekeepingArchive, at now: ToolboxTimeSample) throws {
        guard op != .read else { return }
        guard revision == archive.revision else { throw ToolboxTimekeepingError.staleArchive }
        switch op {
        case .read, .csv: return
        case .start: archive.stopwatch.start(at: now)
        case .pause: archive.stopwatch.pause(at: now)
        case .reset: archive.stopwatch.reset()
        case .lap: try archive.stopwatch.lap(at: now)
        case .add:
            guard archive.timers.count < ToolboxTimekeepingArchive.maximumTimers else {
                throw ToolboxTimekeepingError.limit
            }
            guard let label, let duration, duration >= 60, duration <= 86400,
                  duration.truncatingRemainder(dividingBy: 60) == 0 else { throw ToolboxTimekeepingError.invalid }
            archive.timers.append(try ToolboxCountdown(label: label.trimmingCharacters(in: .whitespacesAndNewlines),
                                                       duration: duration, now: now))
        case .pauseTimer, .resumeTimer, .remove:
            guard let index = archive.timers.firstIndex(where: { $0.id == id }) else {
                throw ToolboxTimekeepingError.staleArchive
            }
            if op == .remove { archive.timers.remove(at: index) }
            else if op == .pauseTimer, archive.timers[index].phase == .running { archive.timers[index].pause(at: now) }
            else if op == .resumeTimer, archive.timers[index].phase == .paused { archive.timers[index].resume(at: now) }
            else { throw ToolboxTimekeepingError.invalid }
        }
    }
}

private struct TimerFrame: Encodable {
    let archive: ToolboxTimekeepingArchive
    let elapsed: Double
    let remaining: [Double]
    let elapsedText: String
    let remainingText: [String]
    let lapText: [String]
    let csv: String?
    init(_ value: ToolboxTimekeepingArchive, at now: ToolboxTimeSample, export: Bool) {
        archive = value
        elapsed = value.stopwatch.elapsed(at: now)
        remaining = value.timers.map { $0.remaining(at: now) }
        elapsedText = ToolboxTimeText.duration(elapsed)
        remainingText = remaining.map { ToolboxTimeText.duration($0) }
        lapText = value.stopwatch.laps.enumerated().map { i, lap in
            "\(i + 1)  \(ToolboxTimeText.duration(lap.split))  /  \(ToolboxTimeText.duration(lap.elapsed))"
        }
        csv = export ? value.csv(at: now) : nil
    }
}

// No scheduled work. A visible page asks for a snapshot, a hidden page
// needs no refreshes. The time samples in the Apple archive survive EOF.
enum SilentTimekeeping {
    private static func load(_ lease: TimerDirectory) async throws -> ToolboxTimekeepingArchive {
        try lease.verify()
        let archive = try await lease.store.load()
        try lease.verify()
        guard !archive.timers.contains(where: { $0.reminder || $0.pendingAlarmAction != nil }) else {
            throw ToolboxTimekeepingError.invalid
        }
        return archive
    }

    static func run(_ writer: StdoutWriter) async {
        writer.writeLine(#"{"v":1,"op":"timekeeping","event":"ready"}"#)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        var lease: TimerDirectory?
        var current: ToolboxTimekeepingArchive?
        var pending = Data()
        while true {
            while !pending.contains(10) {
                let chunk = FileHandle.standardInput.availableData
                if chunk.isEmpty { return }
                pending.append(chunk)
                guard pending.count <= 4097 else { writer.writeLine(#"{"error":"invalid"}"#); return }
            }
            // A second request must wait for the previous answer.
            guard pending.firstIndex(of: 10) == pending.endIndex - 1,
                  let action = try? JSONDecoder().decode(TimerAction.self, from: pending) else {
                writer.writeLine(#"{"error":"invalid"}"#)
                return
            }
            pending.removeAll(keepingCapacity: true)
            var saving = false
            do {
                if lease == nil {
                    guard action.op == .read else { throw ToolboxTimekeepingError.staleArchive }
                    lease = try TimerDirectory()
                }
                guard let lease else { throw TimerDirectory.Failure.unsafe }
                // Re-entering a pane or exporting must not expose a cached
                // label if the saved record was removed or replaced.
                let original = try await load(lease)
                guard current == nil || current == original else { throw ToolboxTimekeepingError.staleArchive }
                current = original
                let now = ToolboxTimeSample.now
                var next = original
                next.recover(at: now)
                let recovered = next != original
                if !recovered { try action.apply(to: &next, at: now) }
                if next != original {
                    guard try await load(lease) == original else { throw ToolboxTimekeepingError.staleArchive }
                    next.revision += 1
                    guard next.isValid else { throw ToolboxTimekeepingError.limit }
                    saving = true
                    try await lease.store.save(next)
                    let stored = try await load(lease)
                    guard stored.revision == next.revision else { throw TimerDirectory.Failure.unsafe }
                    current = stored
                    saving = false
                    if recovered && action.op != .read { throw ToolboxTimekeepingError.staleArchive }
                }
                let frame = TimerFrame(next, at: now, export: action.op == .csv)
                writer.writeLine(String(decoding: try encoder.encode(frame), as: UTF8.self))
            } catch {
                if saving { writer.writeLine(#"{"error":"storage"}"#); return }
                switch error {
                case TimerDirectory.Failure.busy: writer.writeLine(#"{"error":"busy"}"#)
                case ToolboxTimekeepingError.staleArchive: writer.writeLine(#"{"error":"stale"}"#)
                case ToolboxTimekeepingError.corruptArchive: writer.writeLine(#"{"error":"corrupt"}"#)
                case ToolboxTimekeepingError.limit: writer.writeLine(#"{"error":"limit"}"#); continue
                case ToolboxTimekeepingError.invalid: writer.writeLine(#"{"error":"invalid"}"#); if current != nil { continue }
                default: writer.writeLine(#"{"error":"storage"}"#)
                }
                return
            }
        }
    }
}
