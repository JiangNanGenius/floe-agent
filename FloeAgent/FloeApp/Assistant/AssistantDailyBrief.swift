// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import UserNotifications
@preconcurrency import EventKit
import FloeAssistantKit
import FloeExecution
import FloeModels

/// Persistent daily briefing schedule for the proactive assistant.
///
/// Host contract (the caller owns everything not implemented here):
/// - The host asks the user for approval BEFORE invoking `chat(action:"daily_set",…)`.
/// - The host invokes `due(upcoming:)` on foreground and background wakes,
///   delivers the returned snapshot itself, and deduplicates deliveries by the
///   returned `key` (stable for one local day at the configured time).
/// - This enum never prompts for permission, never schedules model work, and
///   never mutates `TaskScheduleRecord`s; calendar data is only read while the
///   exact same authorization the agenda UI requires is already effective.
/// - Agenda details belong only in the private conversation. The system
///   notification is a separate, generic reminder.
///
/// Everything is gated behind `ProactiveAssistantCenter.enabledKey` and refuses
/// to run in the ephemeral (non-durable) launch state, matching
/// `ProactiveAssistantCenter`.
@MainActor
enum AssistantDailyBrief {
    /// Persisted "HH:mm" schedule. Presence of this value IS the schedule; the
    /// host may read it (e.g. to arm its own wake mechanism).
    static let timeKey = "floe.assistant.dailyBrief.time"

    /// The configured briefing time in strict "HH:mm" form, if any.
    static var scheduledTime: String? {
        guard let raw = UserDefaults.standard.string(forKey: timeKey),
              let parsed = parseTime(raw) else { return nil }
        return parsed.text
    }

    // MARK: - Chat actions

    /// Handle one assistant chat action. Throws only for an unknown action;
    /// every user-facing failure is returned as a localized chat string so the
    /// host can render it directly.
    static func chat(action: String, time: String?, upcoming: [TaskScheduleRecord], profile: AssistantPersonalContext = .init()) async throws -> String {
        switch action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "daily_set":
            return await setDaily(time: time, profile: profile)
        case "daily_status":
            return status(upcoming: upcoming)
        case "daily_stop":
            stop()
            return t("每日简报已停止，不会再发送。", "Daily briefing stopped. It will not be sent again.")
        case "agenda_today":
            return await agendaToday(upcoming: upcoming)
        default:
            throw AssistantError.invalidSelection
        }
    }

    /// Snapshot for the current local day, or nil when nothing is due. The
    /// returned `key` is stable for (local day, configured time) so repeated
    /// wakes deduplicate to one delivery per day.
    static func due(upcoming: [TaskScheduleRecord], alreadyPosted: (String) -> Bool) async -> (key: String, text: String)? {
        let now = Date()
        let calendar = Calendar.current
        guard permitted, let time = persistedTime(),
              let day = calendar.dateInterval(of: .day, for: now),
              let fire = fireTime(on: day.start, at: time, calendar: calendar),
              fire <= now else { return nil }
        let key = dedupeKey(day: dayKey(day.start, calendar: calendar), time: time)
        guard !alreadyPosted(key) else { return nil }
        return (key, await agendaToday(upcoming: upcoming))
    }

    /// Disable and reset: clears the persisted schedule. Delivery state is
    /// owned by the host, which forgets the pending dedupe key on its side.
    static func stop() {
        UserDefaults.standard.removeObject(forKey: timeKey)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["assistant.daily"])
    }

    // MARK: - Gating

    private static func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    private static var permitted: Bool {
        UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.enabledKey)
            && FloeAgentApp.liveEnvironment.isEphemeral == false
    }

    /// Calendar read is available only under the exact same gates as the
    /// agenda UI: assistant on, agenda toggle on, capability enabled and full
    /// EventKit access already granted. Never requests access.
    private static func todayAgenda(now: Date) -> [AssistantAgendaItem]? {
        guard UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.enabledKey),
              UserDefaults.standard.bool(forKey: "floe.proactiveAssistant.agenda"),
              AppleCapabilityPreferences.isEnabled(.calendar),
              EKEventStore.authorizationStatus(for: .event) == .fullAccess,
              let day = Calendar.current.dateInterval(of: .day, for: now) else { return nil }
        let store = EKEventStore()
        var seen = Set<String>()
        var items: [AssistantAgendaItem] = []
        for event in store.events(matching: store.predicateForEvents(withStart: day.start, end: day.end, calendars: nil)) {
            guard !event.isAllDay, event.status != .canceled, event.availability != .free,
                  let identifier = event.eventIdentifier, let start = event.startDate,
                  let end = event.endDate, let title = event.title, end > now else { continue }
            let id = CalendarOccurrenceIdentity(eventIdentifier: identifier, start: start).token
            guard seen.insert(id).inserted else { continue }
            items.append(.init(id: id, title: title, start: start, end: end))
        }
        return items.sorted { $0.start < $1.start }
    }

    // MARK: - Actions

    private static var noticeGeneration = UUID()

    static func updateQuietHours(_ profile: AssistantPersonalContext) async {
        if let time = scheduledTime { _ = await setDaily(time: time, profile: profile) }
    }

    private static func setDaily(time: String?, profile: AssistantPersonalContext) async -> String {
        guard permitted else { return disabledText() }
        guard let time, let parsed = parseTime(time) else {
            return t("时间格式应为 HH:mm（24 小时制），例如 07:30。", "Use the 24-hour HH:mm format, for example 07:30.")
        }
        UserDefaults.standard.set(parsed.text, forKey: timeKey)
        let generation = UUID()
        noticeGeneration = generation
        let notifications = UNUserNotificationCenter.current()
        notifications.removePendingNotificationRequests(withIdentifiers: ["assistant.daily"])
        if !profile.quiet(hour: parsed.hour, minute: parsed.minute),
           await BackgroundRunCoordinator.currentNotificationAuthorization().canPresentAlert,
           generation == noticeGeneration, permitted, scheduledTime == parsed.text {
            let content = UNMutableNotificationContent()
            content.title = t("Floe 助理", "Floe Assistant")
            content.body = t("打开助理查看今天的安排。", "Open your assistant for today’s briefing.")
            content.threadIdentifier = "floe.assistant"
            let trigger = UNCalendarNotificationTrigger(
                dateMatching: DateComponents(hour: parsed.hour, minute: parsed.minute), repeats: true)
            try? await notifications.add(.init(identifier: "assistant.daily", content: content, trigger: trigger))
            if !permitted || scheduledTime == nil {
                notifications.removePendingNotificationRequests(withIdentifiers: ["assistant.daily"])
            }
        }
        return t("好的，每日简报已设置为 \(clockDescription(parsed))。到点后会汇总今天的日程和计划任务。",
                 "Done. Your daily briefing is set for \(clockDescription(parsed)). It will summarize today’s calendar and scheduled tasks.")
    }

    private static func status(upcoming: [TaskScheduleRecord]) -> String {
        guard permitted else { return disabledText() }
        guard let time = persistedTime() else {
            return t("尚未设置每日简报。提供时间（HH:mm）即可设置。",
                     "No daily briefing is set. Provide a time (HH:mm) to set one.")
        }
        let tasks = todayTasks(now: Date(), calendar: Calendar.current, upcoming: upcoming).count
        let taskPart = tasks == 0
            ? t("今天没有到期的计划任务。", "No scheduled tasks are due today.")
            : t("今天有 \(tasks) 个到期的计划任务。", "\(tasks) scheduled task\(tasks == 1 ? " is" : "s are") due today.")
        return t("每日简报时间为 \(clockDescription(time))，到点后在助理可运行时发送。\(taskPart)",
                 "Daily briefing is set for \(clockDescription(time)) and arrives when the assistant can run. \(taskPart)")
    }

    private static func agendaToday(upcoming: [TaskScheduleRecord]) async -> String {
        guard permitted else { return disabledText() }
        let now = Date()
        let calendar = Calendar.current
        let agenda = todayAgenda(now: now)
        var lines: [String] = []
        if let agenda {
            if agenda.isEmpty {
                lines.append(t("今天没有日程。", "No calendar events today."))
            } else {
                lines.append(t("今日日程：", "Today’s calendar:"))
                for item in agenda.prefix(20) {
                    lines.append("\(clock(item.start))–\(clock(item.end)) \(item.title)")
                }
            }
        } else {
            lines.append(t("日历暂不可用；仅列出计划任务。", "Calendar is unavailable; listing scheduled tasks only."))
        }
        let tasks = todayTasks(now: now, calendar: calendar, upcoming: upcoming)
        if tasks.isEmpty {
            lines.append(t("今天没有到期的计划任务。", "No scheduled tasks are due today."))
        } else {
            lines.append(t("今日计划任务：", "Scheduled tasks due today:"))
            for record in tasks.prefix(20) {
                let when = record.nextExpectedAt.map(clock) ?? t("时间未定", "time unset")
                lines.append("\(when) \(record.title)")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Local wall clock

    struct BriefTime: Equatable {
        let hour: Int
        let minute: Int
        var text: String { String(format: "%02d:%02d", hour, minute) }
    }

    /// Strict "HH:mm" parse; anything else is rejected (no guessing).
    static func parseTime(_ raw: String?) -> BriefTime? {
        guard let raw else { return nil }
        let bytes = Array(raw.utf8)
        guard bytes.count == 5, bytes[2] == 0x3A else { return nil }
        guard bytes[0].isASCIIDigit, bytes[1].isASCIIDigit, bytes[3].isASCIIDigit, bytes[4].isASCIIDigit else { return nil }
        let hour = Int(bytes[0] - 0x30) * 10 + Int(bytes[1] - 0x30)
        let minute = Int(bytes[3] - 0x30) * 10 + Int(bytes[4] - 0x30)
        guard hour <= 23, minute <= 59 else { return nil }
        return BriefTime(hour: hour, minute: minute)
    }

    private static func persistedTime() -> BriefTime? {
        parseTime(UserDefaults.standard.string(forKey: timeKey))
    }

    /// Today's fire instant for a schedule time, on the local day containing
    /// `dayStart`. `bySettingHour` keeps wall-clock semantics across DST.
    static func fireTime(on dayStart: Date, at time: BriefTime, calendar: Calendar) -> Date? {
        calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: dayStart)
    }

    /// Local Gregorian "yyyy-MM-dd" bucket for the dedupe key.
    static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func dedupeKey(day: String, time: BriefTime) -> String {
        "floe.dailyBrief.\(day)@\(time.text)"
    }

    private static func todayTasks(now: Date, calendar: Calendar, upcoming: [TaskScheduleRecord]) -> [TaskScheduleRecord] {
        upcoming.filter {
            guard $0.isEnabled, let date = $0.nextExpectedAt else { return false }
            return calendar.isDate(date, inSameDayAs: now)
        }.sorted { ($0.nextExpectedAt ?? .distantFuture) < ($1.nextExpectedAt ?? .distantFuture) }
    }

    // MARK: - Copy

    private static func disabledText() -> String {
        t("助理当前已关闭，开启后才能使用每日简报。", "The assistant is off. Turn it on to use the daily briefing.")
    }

    private static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private static func clockDescription(_ time: BriefTime) -> String {
        var components = DateComponents()
        components.hour = time.hour
        components.minute = time.minute
        let calendar = Calendar.current
        let reference = calendar.date(from: components) ?? Date()
        return clock(reference)
    }
}

private extension UInt8 {
    var isASCIIDigit: Bool { self >= 0x30 && self <= 0x39 }
}
#endif
