// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeMeetings

/// Follow-up list for one meeting session. Every row keeps its original
/// recording anchor, reminder state and protected user edits; dismissing is a
/// durable status change rather than a destructive delete.
struct MeetingTodoSection: View {
    @Bindable var session: MeetingProjectSession
    @Binding var followupTodo: TodoItem?
    var inputFocus: FocusState<Bool>.Binding
    @State private var filter: Filter = .open
    @State private var draft = ""
    @State private var editing: TodoItem?
    @State private var editedText = ""

    private enum Filter: String, CaseIterable, Identifiable {
        case open, done, dismissed
        var id: String { rawValue }
        func title(_ t: (String, String) -> String) -> String {
            switch self {
            case .open: t("待办", "To-do")
            case .done: t("已完成", "Done")
            case .dismissed: t("已忽略", "Dismissed")
            }
        }
    }

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    private func count(_ status: Filter) -> Int {
        switch status {
        case .open: session.todos.filter { $0.status == .open }.count
        case .done: session.todos.filter { $0.status == .done }.count
        case .dismissed: session.todos.filter { $0.status == .dismissed }.count
        }
    }

    private var visibleItems: [TodoItem] {
        session.todos.filter {
            switch filter {
            case .open: $0.status == .open
            case .done: $0.status == .done
            case .dismissed: $0.status == .dismissed
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(t("结论与待办", "Decisions and to-dos")).font(.headline)
                Spacer(minLength: 4)
                Picker(t("待办筛选", "To-do filter"), selection: $filter) {
                    ForEach(Filter.allCases) { item in
                        Text("\(item.title(t)) \(count(item))").tag(item)
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)
                .accessibilityIdentifier("meeting.todos.filter")
            }
            ForEach(session.decisions) { decision in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "checkmark.seal").font(.caption).foregroundStyle(.secondary).padding(.top, 3)
                    Text(decision.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if let source = session.sourceDescription(decision.source) {
                        Button { session.play(decision.source) } label: {
                            Image(systemName: "play.circle").frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .disabled(session.isRecording)
                        .accessibilityLabel(t("回听结论来源", "Play decision source"))
                        .accessibilityValue(source)
                    }
                }
            }
            if visibleItems.isEmpty {
                Text(emptyText)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("meeting.todos.empty")
            }
            ForEach(visibleItems) { item in
                MeetingTodoRow(
                    item: item,
                    sourceText: session.sourceDescription(item.source),
                    reminderSaved: session.followups?.records[item.id.rawValue]?.phase == .saved,
                    canPlaySource: !session.isRecording && item.source != .none,
                    onToggle: { value in Task { await session.setDone(item, done: value) } },
                    onPlaySource: { session.play(item.source) },
                    onFollowUp: { followupTodo = item },
                    onEdit: { editedText = item.text; editing = item },
                    onStatus: { status in Task { await session.setTodoStatus(item, status: status) } })
            }
            HStack(spacing: 8) {
                TextField(t("添加待办（自动记录播放位置）", "Add to-do (attaches playback time)"), text: $draft, axis: .vertical)
                    .focused(inputFocus)
                    .accessibilityIdentifier("meeting.todos.input")
                Button(t("添加", "Add"), systemImage: "plus.circle") {
                    let text = draft
                    Task { if await session.addTodo(text), draft == text { draft = "" } }
                }
                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("meeting.todos.add")
            }
        }
        .alert(t("编辑待办", "Edit to-do"), isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField(t("待办内容", "To-do text"), text: $editedText, axis: .vertical)
            Button(t("保存", "Save")) {
                if let editing {
                    let text = editedText
                    Task { _ = await session.updateTodo(editing, text: text) }
                }
                editing = nil
            }
            .disabled(editedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("meeting.todos.edit.save")
            Button(t("取消", "Cancel"), role: .cancel) { editing = nil }
        }
    }

    private var emptyText: String {
        switch filter {
        case .open: t("还没有待办。回放时添加会自动带上时间点，也可以让会议助手从逐字稿提取。", "No open to-dos. Add one during playback to keep its timestamp, or ask the meeting assistant to extract them.")
        case .done: t("还没有已完成的待办。", "No completed to-dos yet.")
        case .dismissed: t("没有已忽略的待办。", "No dismissed to-dos.")
        }
    }
}

private struct MeetingTodoRow: View {
    let item: TodoItem
    let sourceText: String?
    let reminderSaved: Bool
    let canPlaySource: Bool
    let onToggle: (Bool) -> Void
    let onPlaySource: () -> Void
    let onFollowUp: () -> Void
    let onEdit: () -> Void
    let onStatus: (TodoStatus) -> Void

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                Toggle(item.text, isOn: Binding(get: { item.status == .done }, set: onToggle))
                    .disabled(item.status == .dismissed)
                    .strikethrough(item.status == .done)
                    .foregroundStyle(item.status == .dismissed ? Color.secondary : Color.primary)
                    .accessibilityIdentifier("meeting.todos.toggle.\(item.id.rawValue.uuidString)")
                if item.origin == .aiProposed && !item.userModified {
                    Text("AI")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.quaternary.opacity(0.5), in: Capsule())
                        .padding(.top, 10)
                        .accessibilityLabel(t("助手提取", "Extracted by assistant"))
                }
                Menu {
                    Button(t("编辑", "Edit"), systemImage: "square.and.pencil", action: onEdit)
                    if item.status != .open {
                        Button(t("重新打开", "Reopen"), systemImage: "arrow.uturn.backward") { onStatus(.open) }
                    }
                    if item.status != .dismissed {
                        Button(t("忽略", "Dismiss"), systemImage: "eye.slash") { onStatus(.dismissed) }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                }
                .accessibilityLabel(t("待办操作", "To-do actions"))
                .accessibilityIdentifier("meeting.todos.actions.\(item.id.rawValue.uuidString)")
            }
            HStack(spacing: 8) {
                if let sourceText {
                    Button(action: onPlaySource) {
                        Label(sourceText, systemImage: "play.fill")
                            .font(.caption.monospacedDigit()).lineLimit(1)
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary).frame(minHeight: 44)
                    .disabled(!canPlaySource)
                    .accessibilityLabel(t("回听待办来源", "Play to-do source"))
                    .accessibilityIdentifier("meeting.todos.source.\(item.id.rawValue.uuidString)")
                }
                Spacer(minLength: 4)
                if reminderSaved {
                    Label(t("已提醒", "Reminder set"), systemImage: "checkmark.circle.fill")
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("meeting.todos.reminded.\(item.id.rawValue.uuidString)")
                }
                if item.status == .open {
                    Button(t("跟进", "Follow up"), systemImage: "bell.badge", action: onFollowUp)
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("meeting.todos.followup.\(item.id.rawValue.uuidString)")
                }
            }
        }
    }
}
#endif
