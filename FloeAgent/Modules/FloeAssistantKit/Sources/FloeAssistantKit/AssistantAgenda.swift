// SPDX-License-Identifier: MPL-2.0
import Foundation

/// A transient calendar projection. Titles and dates never enter the follow-up
/// database, model prompts or notification payloads.
public struct AssistantAgendaItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let start: Date
    public let end: Date

    public init(id: String, title: String, start: Date, end: Date) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
    }

    public static func overlapping(_ items: [Self]) -> Set<String> {
        let valid = items.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var seen = Set<String>()
        var latest: Self?
        var result = Set<String>()
        for item in valid where seen.insert(item.id).inserted {
            if let latest, item.start < latest.end {
                result.insert(latest.id)
                result.insert(item.id)
            }
            if latest == nil || item.end > (latest?.end ?? .distantPast) { latest = item }
        }
        return result
    }
}

extension AssistantAgendaItem {
    /// Find a full elapsed hour, starting on a local quarter hour. Include
    /// meetings already in progress and never bridge a working-day boundary.
    public static func freeHour(in window: DateInterval, after: Date, busy: [Self], calendar: Calendar) -> Date? {
        let lower = max(window.start, after)
        guard lower < window.end else { return nil }
        let sorted = busy.filter { $0.end > lower && $0.start < window.end && $0.end > $0.start }
            .sorted { $0.start < $1.start }
        var cursor = lower
        for item in sorted {
            if item.end <= cursor { continue }
            guard let candidate = rounded(cursor, calendar: calendar) else { return nil }
            if candidate.addingTimeInterval(3600) <= item.start { return candidate }
            cursor = max(cursor, item.end)
        }
        guard let candidate = rounded(cursor, calendar: calendar),
              candidate.addingTimeInterval(3600) <= window.end else { return nil }
        return candidate
    }

    private static func rounded(_ date: Date, calendar: Calendar) -> Date? {
        guard let minute = calendar.dateInterval(of: .minute, for: date)?.start else { return nil }
        let remainder = calendar.component(.minute, from: minute) % 15
        let advance = remainder == 0 && minute == date ? 0 : 15 - remainder
        return calendar.date(byAdding: .minute, value: advance, to: minute)
    }
}

/// Durable operation state. A process exit after "writing" must reconcile
/// the existing object. An uncertain creation may never be retried blindly.
public struct AssistantAppointment: Identifiable, Codable, Equatable, Sendable {
    public enum Step: String, Codable, Sendable { case event, writingEvent, reminder, writingReminder, done }
    public let id: UUID
    public let title: String
    public private(set) var start: Date
    public private(set) var previous: Date?
    public private(set) var eventID: String?
    public private(set) var reminderID: String?
    public private(set) var step: Step
    public var end: Date { start.addingTimeInterval(3600) }
    public var due: Date { start.addingTimeInterval(-1800) }

    public init(title: String, start: Date) {
        id = UUID()
        self.title = title
        self.start = start
        step = .event
    }

    public mutating func begin() throws {
        switch step {
        case .event: step = .writingEvent
        case .reminder: step = .writingReminder
        default: throw AssistantError.idConflict
        }
    }

    public mutating func verified(id: String, time: Date) throws {
        guard !id.isEmpty else { throw AssistantError.idConflict }
        switch step {
        case .writingEvent where start == time && (eventID == nil || id == eventID):
            eventID = id
            step = .reminder
        case .writingReminder where due == time && (reminderID == nil || id == reminderID):
            reminderID = id
            step = .done
            previous = nil
        default: throw AssistantError.idConflict
        }
    }

    public mutating func delayHour() throws {
        guard step == .done else { throw AssistantError.idConflict }
        previous = start
        start = end
        step = .event
    }
}
