// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeModels

/// The operator's timer supplies the schedule on each wake-up. Persist only
/// the resulting identity in the run journal, never a reusable command.
public struct FloeLinuxSchedule: Encodable, Sendable {
    public let scheduleID: UUID
    public let fireTime: Date?
    public let nextFireTime: Date?
    public let occurrenceID: UUID?

    public init(id: UUID, cadence: String, at: String, timezone: String?, interval: Int?, now: Date = Date()) throws {
        guard let kind = TaskScheduleCadence(rawValue: cadence), kind != .afterSuccess,
              let start = ISO8601DateFormatter().date(from: at),
              let zone = TimeZone(identifier: timezone ?? "UTC"),
              (kind == .interval) == (interval != nil), (interval ?? 1) > 0 else {
            throw FloeLinuxHostError.usage("invalid cadence, ISO 8601 start, time zone or interval")
        }
        let record = TaskScheduleRecord(id: id, title: "", prompt: "", cadence: kind, scheduledAt: start,
                                        intervalSeconds: interval, anchorTimezone: zone.identifier)
        let target = TaskSchedulePlanner.selectedRunTarget(record: record, now: now)
        scheduleID = id
        fireTime = target?.fireTime
        occurrenceID = target?.occurrenceID
        nextFireTime = start > now ? start : TaskSchedulePlanner.nextFireTime(after: now, record: record)
    }
}

public struct FloeLinuxAlreadyClaimed: Error, Sendable {
    public let runID: UUID
}
