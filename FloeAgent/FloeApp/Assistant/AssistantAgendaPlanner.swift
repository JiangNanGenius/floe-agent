// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
@preconcurrency import EventKit
import FloeAssistantKit

/// Only user-created pairs are editable here. Never update an inferred
/// match from the agenda or reuse another calendar item's identifier.
@MainActor
final class AssistantAgendaPlanner: ObservableObject {
    @Published private(set) var entries: [AssistantAppointment] = []
    @Published private(set) var busy = false
    @Published private(set) var issue: String?
    private let url = URL.applicationSupportDirectory.appending(path: "FloeAgent/AgendaPairs.json")
    private var store: EKEventStore { EKEventStore() }
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    private var permitted: Bool {
        UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.enabledKey) &&
        UserDefaults.standard.bool(forKey: "floe.proactiveAssistant.agenda") &&
        AppleCapabilityPreferences.isEnabled(.calendar) && EKEventStore.authorizationStatus(for: .event) == .fullAccess
    }

    private func load() throws -> [AssistantAppointment] {
        guard permitted else { throw AssistantError.sourceUnavailable }
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([AssistantAppointment].self, from: Data(contentsOf: url))
    }

    func refresh() {
        do { entries = try load().filter { $0.end > Date() || $0.step != .done } }
        catch { entries = []; issue = t("无法读取安排，请检查日历权限。", "Check calendar access to view your plans.") }
    }

    private func save(_ plan: AssistantAppointment, replacing old: AssistantAppointment?) throws {
        guard permitted else { throw AssistantError.sourceUnavailable }
        var list = try load()
        guard list.first(where: { $0.id == plan.id }) == old else { throw AssistantError.idConflict }
        list.removeAll { $0.id == plan.id || ($0.step == .done && $0.end <= Date()) }
        list.append(plan)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(list).write(to: url, options: [.atomic, .completeFileProtection])
        refresh()
    }

    private func event(_ plan: AssistantAppointment, in calendar: EKEventStore, at time: Date) throws -> EKEvent {
        guard let id = plan.eventID, let value = calendar.event(withIdentifier: id),
              value.title == plan.title, value.startDate == time, value.endDate == time.addingTimeInterval(3600),
              !value.isAllDay, !value.hasRecurrenceRules, !value.isDetached, !value.hasAttendees,
              value.status != .canceled, value.calendar.allowsContentModifications else { throw AssistantError.idConflict }
        return value
    }

    private func reminder(_ plan: AssistantAppointment, in calendar: EKEventStore, due: Date) throws -> EKReminder {
        guard let id = plan.reminderID, let value = calendar.calendarItem(withIdentifier: id) as? EKReminder,
              !value.isCompleted, !value.hasRecurrenceRules, value.title == plan.title,
              value.calendar.allowsContentModifications, let components = value.dueDateComponents,
              Calendar.current.date(from: components) == due, value.alarms?.count == 1,
              value.alarms?.first?.absoluteDate == due else { throw AssistantError.idConflict }
        return value
    }

    func schedule(_ input: AssistantAppointment, delay: Bool = false) async {
        guard !busy, permitted else { return }
        busy = true
        defer { busy = false }
        issue = nil
        var plan = input
        do {
            let saved = try load().first { $0.id == plan.id }
            guard saved == nil || saved == plan else { throw AssistantError.idConflict }
            if delay { try plan.delayHour() }
            guard plan.due > Date(), !plan.title.isEmpty, plan.title.utf8.count <= 512 else {
                throw AssistantError.invalidSelection
            }
            if plan.step == .event {
                let calendar = store
                let predicate = calendar.predicateForEvents(withStart: plan.start, end: plan.end, calendars: nil)
                guard !calendar.events(matching: predicate).contains(where: {
                    !$0.isAllDay && $0.status != .canceled && $0.availability != .free &&
                    $0.startDate < plan.end && $0.endDate > plan.start
                }) else { throw AssistantError.idConflict }
                let selected: EKEvent
                if let previous = plan.previous {
                    guard AppleCapabilityPreferences.isEnabled(.reminders),
                          EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
                        throw AppleReminderCreationError.permissionDenied
                    }
                    _ = try reminder(plan, in: calendar, due: previous.addingTimeInterval(-1800))
                    selected = try event(plan, in: calendar, at: previous)
                } else {
                    guard let target = calendar.defaultCalendarForNewEvents, target.allowsContentModifications else {
                        throw AssistantError.sourceUnavailable
                    }
                    selected = EKEvent(eventStore: calendar)
                    selected.calendar = target
                    selected.title = plan.title
                }
                selected.startDate = plan.start
                selected.endDate = plan.end
                try plan.begin()
                try save(plan, replacing: saved)
                try calendar.save(selected, span: .thisEvent, commit: true)
                let intent = plan
                guard let id = selected.eventIdentifier else { throw AssistantError.idConflict }
                try plan.verified(id: id, time: selected.startDate)
                _ = try event(plan, in: store, at: plan.start)
                try save(plan, replacing: intent)
            }
            guard plan.step == .reminder else { throw AssistantError.idConflict }
            _ = try event(plan, in: store, at: plan.start)
            let previousPlan = plan
            try plan.begin()
            let intent = plan
            let reminderID: String
            if let previous = plan.previous, let id = plan.reminderID {
                guard AppleCapabilityPreferences.isEnabled(.reminders),
                      EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
                    throw AppleReminderCreationError.permissionDenied
                }
                let calendar = store
                let value = try reminder(plan, in: calendar, due: previous.addingTimeInterval(-1800))
                value.dueDateComponents = Calendar.current.dateComponents(in: .current, from: plan.due)
                value.alarms = [EKAlarm(absoluteDate: plan.due)]
                try save(plan, replacing: previousPlan)
                try calendar.save(value, commit: true)
                reminderID = id
            } else {
                let receipt = try await AppleReminderCreationService.create(
                    .init(title: plan.title, notes: nil, due: plan.due, addAlarm: true)
                ) { [self] in
                    guard permitted else { throw AssistantError.sourceUnavailable }
                    _ = try event(intent, in: store, at: intent.start)
                    try save(intent, replacing: previousPlan)
                }
                reminderID = receipt.identifier
            }
            try plan.verified(id: reminderID, time: plan.due)
            _ = try reminder(plan, in: store, due: plan.due)
            try save(plan, replacing: intent)
        } catch {
            refresh()
            if let failure = error as? AppleReminderCreationError { issue = failure.localizedDescription }
            else {
                issue = t("请核对时间、日历和提醒事项。不会自动重复创建。", "Check the time, calendar and reminder before trying again.")
            }
        }
    }
}

struct AssistantAgendaActions: View {
    let events: [AssistantAgendaItem]
    @StateObject private var planner = AssistantAgendaPlanner()
    @State private var title = ""
    @State private var slot: Date?
    @State private var showing = false

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }
    var body: some View {
        Group {
            if let issue = planner.issue { Text(issue).foregroundStyle(.orange) }
            ForEach(planner.entries) { item in
                VStack(alignment: .leading) {
                    Text(item.title).font(.headline)
                    Text(item.start, format: .dateTime.month().day().hour().minute())
                    switch item.step {
                    case .done:
                        Button(t("活动和提醒推迟一小时", "Move event and reminder one hour later")) {
                            Task { await planner.schedule(item, delay: true) }
                        }.disabled(item.due <= Date())
                    case .reminder:
                        Button(t("日历已保存，补办提醒", "Calendar saved. Finish reminder")) {
                            Task { await planner.schedule(item) }
                        }
                    case .writingEvent, .writingReminder:
                        Text(t("请到系统日历和提醒事项核对结果。", "Check the result in Calendar and Reminders."))
                    case .event: EmptyView()
                    }
                }.buttonStyle(.bordered)
            }
            if let slot {
                Button(t("安排一小时", "Schedule one hour")) { showing = true }
                    .alert(t("安排活动和提前半小时的提醒", "Schedule with a 30-minute reminder"), isPresented: $showing) {
                        TextField(t("活动名称", "Event title"), text: $title)
                        Button(t("保存", "Save")) {
                            let item = AssistantAppointment(title: title.trimmingCharacters(in: .whitespacesAndNewlines), start: slot)
                            title = ""
                            Task { await planner.schedule(item) }
                        }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button(t("取消", "Cancel"), role: .cancel) {}
                    } message: {
                        Text(slot, format: .dateTime.month().day().hour().minute())
                    }
            }
        }
        .disabled(planner.busy)
        .task(id: events) {
            planner.refresh()
            let calendar = Calendar.current
            let now = Date()
            if let first = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: now),
               let last = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now), last > first {
                slot = AssistantAgendaItem.freeHour(in: .init(start: first, end: last),
                    after: now.addingTimeInterval(1800), busy: events, calendar: calendar)
            }
        }
    }
}
#endif
