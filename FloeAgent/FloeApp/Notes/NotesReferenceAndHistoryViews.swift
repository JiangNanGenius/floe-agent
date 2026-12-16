// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UniformTypeIdentifiers
import FloeNotes
import FloeCore

/// Picker for inserting a cross-page / cross-notebook reference onto the
/// current notebook page, or jumping straight to another page/topic.
struct NotesCrossPageReferencePicker: View {
    let documents: [NoteDocument]
    let currentDocument: NoteDocument
    let currentPageID: UUID?
    let onInsert: (NotesCrossPageReference.Target) -> Void
    let onOpen: (NotesCrossPageReference.Target) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    private var targets: [NotesCrossPageReference.Target] {
        let all = NotesCrossPageReference.targets(
            in: documents, excludingDocumentID: currentDocument.id, excludingPageID: currentPageID)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        return all.filter {
            $0.documentTitle.localizedStandardContains(trimmed)
                || $0.excerpt.localizedStandardContains(trimmed)
                || $0.locationLabel.localizedStandardContains(trimmed)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if targets.isEmpty {
                    ContentUnavailableView(
                        t("没有可引用的页面", "No pages to reference"),
                        systemImage: "doc.text.magnifyingglass",
                        description: Text(t("可先在其他页面或思维导图中记录内容，再回到本页插入引用。",
                                            "Add content on another page or mind map first, then insert a reference here.")))
                }
                ForEach(targets) { target in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: target.kind == .mindMap ? "point.3.connected.trianglepath.dotted" : "doc.text")
                                .foregroundStyle(.secondary)
                            Text(target.documentTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text("· \(target.locationLabel)").font(.caption).foregroundStyle(.secondary)
                        }
                        Text(target.excerpt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        HStack(spacing: 12) {
                            Button(t("插入引用", "Insert reference"), systemImage: "quote.badge.plus") {
                                onInsert(target)
                            }
                            .font(.caption.weight(.medium)).frame(minHeight: 44)
                            .accessibilityIdentifier("notes.reference.insert.\(target.id)")
                            Button(t("打开", "Open"), systemImage: "arrow.up.forward.app") {
                                onOpen(target)
                            }
                            .font(.caption).frame(minHeight: 44)
                            .accessibilityIdentifier("notes.reference.open.\(target.id)")
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .searchable(text: $query, prompt: t("搜索页面、主题或正文", "Search pages, topics or text"))
            .navigationTitle(t("引用其他页面", "Reference another page"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(t("完成", "Done")) { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("notes.reference.picker")
    }
}

/// Lists inbound cross-page references ("被引用") for one page or document.
struct NotesBacklinksView: View {
    let title: String
    let backlinks: [NotesCrossPageReference.Backlink]
    let onOpen: (NoteSourceReference) -> Void
    @Environment(\.dismiss) private var dismiss

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        NavigationStack {
            List {
                if backlinks.isEmpty {
                    ContentUnavailableView(
                        t("暂无反向引用", "No backlinks yet"),
                        systemImage: "link",
                        description: Text(t("其他页面插入此页的引用后，会显示在这里。", "References to this page from other pages appear here.")))
                }
                ForEach(backlinks) { link in
                    Button {
                        onOpen(link.source)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(link.sourceDocumentTitle) · \(link.locationLabel)")
                                .font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                            Text(link.excerpt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .accessibilityIdentifier("notes.backlink.\(link.id)")
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(t("完成", "Done")) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("notes.backlinks")
    }
}

/// Attachment integrity audit, exact-byte repair and relink sheet.
struct NotesAttachmentIntegrityView: View {
    let session: NotesSession
    let document: NoteDocument
    @Environment(\.dismiss) private var dismiss
    @State private var repairing: NotesAttachmentIntegrity.Item?
    @State private var relinking: NotesAttachmentIntegrity.Item?
    @State private var importingRepair = false
    @State private var importingRelink = false
    @State private var busy = false
    @State private var failure: String?

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if session.isCheckingAttachments || busy {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(t("正在校验附件…", "Checking attachments…")) }
                    } else if let report = session.attachmentReport {
                        Label(report.summary, systemImage: report.isIntact ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(report.isIntact ? Color.green : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("notes.integrity.summary")
                    }
                }
                if let report = session.attachmentReport, !report.items.isEmpty {
                    Section(t("附件明细", "Attachment details")) {
                        ForEach(report.items) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: icon(for: item.status)).foregroundStyle(color(for: item.status))
                                    Text(item.role).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 4)
                                    Text(item.status.title).font(.caption).foregroundStyle(color(for: item.status))
                                }
                                Text("\(ByteCountFormatter.string(fromByteCount: item.actualBytes, countStyle: .file)) · \(item.resourceID.uuidString.prefix(8))")
                                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                if item.status != .verified {
                                    HStack(spacing: 12) {
                                        Button(t("原样修复…", "Repair original…"), systemImage: "bandage") {
                                            repairing = item; importingRepair = true
                                        }.font(.caption).frame(minHeight: 44)
                                        Button(t("重新链接…", "Relink…"), systemImage: "link.badge.plus") {
                                            relinking = item; importingRelink = true
                                        }.font(.caption).frame(minHeight: 44)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                if let failure {
                    Section { Text(failure).font(.callout).foregroundStyle(.red) }
                }
            }
            .navigationTitle(t("检查附件完整性", "Check attachment integrity"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("重新检查", "Recheck")) { Task { await session.checkAttachments(documentID: document.id) } }
                        .disabled(session.isCheckingAttachments || busy)
                }
                ToolbarItem(placement: .confirmationAction) { Button(t("完成", "Done")) { dismiss() } }
            }
            .fileImporter(isPresented: $importingRepair, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
                handleRepair(result)
            }
            .fileImporter(isPresented: $importingRelink, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
                handleRelink(result)
            }
            .task { await session.checkAttachments(documentID: document.id) }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("notes.integrity.sheet")
    }

    private func icon(for status: NotesAttachmentIntegrity.Status) -> String {
        switch status {
        case .verified: "checkmark.circle.fill"
        case .missing: "doc.badge.exclamationmark"
        case .digestMismatch: "exclamationmark.triangle.fill"
        case .unreadable: "lock.slash"
        }
    }
    private func color(for status: NotesAttachmentIntegrity.Status) -> Color {
        switch status {
        case .verified: .green
        case .missing, .digestMismatch: .orange
        case .unreadable: .red
        }
    }

    private func handleRepair(_ result: Result<[URL], Error>) {
        guard let store = session.store, let item = repairing else { return }
        busy = true; failure = nil
        Task {
            defer { busy = false; repairing = nil }
            do {
                guard let url = try result.get().first else { return }
                try await NotesAttachmentIntegrity.restore(resourceID: item.resourceID, from: url, store: store)
                await session.checkAttachments(documentID: document.id)
            } catch { failure = error.localizedDescription }
        }
    }

    private func handleRelink(_ result: Result<[URL], Error>) {
        guard let store = session.store, let item = relinking else { return }
        busy = true; failure = nil
        Task {
            defer { busy = false; relinking = nil }
            do {
                guard let url = try result.get().first else { return }
                let current = try await store.document(document.id)
                let attachment = try await NoteFileImporter.attachment(url, store: store)
                let edits = try NotesAttachmentIntegrity.relink(item, to: attachment.resourceID, in: current)
                _ = try await session.commit(edits, documentID: current.id, expectedRevision: current.revision)
                await session.checkAttachments(documentID: document.id)
            } catch { failure = error.localizedDescription }
        }
    }
}

/// Assistant & user modification timeline: inspect exact changed locations,
/// tap to jump/highlight, and restore an earlier snapshot as a new undoable
/// forward revision.
struct NotesHistoryPanel: View {
    let session: NotesSession
    let document: NoteDocument
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [NotesHistoryEntry] = []
    @State private var expanded: UUID?
    @State private var restoring: NotesHistoryEntry?
    @State private var confirmEntry: NotesHistoryEntry?
    @State private var loading = false
    @State private var failure: String?

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        NavigationStack {
            List {
                if loading && entries.isEmpty {
                    HStack { Spacer(); ProgressView(t("正在读取历史…", "Loading history…")); Spacer() }
                } else if entries.isEmpty {
                    ContentUnavailableView(
                        t("暂无修改记录", "No modifications yet"),
                        systemImage: "clock.arrow.counterclockwise",
                        description: Text(t("助手或你对手记做出的修改会记录在这里，可随时定位或恢复。",
                                            "Assistant and user edits are recorded here so you can locate or restore them at any time.")))
                }
                ForEach(entries) { entry in
                    Section {
                        Button {
                            withAnimation { expanded = expanded == entry.id ? nil : entry.id }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(entry.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                                    Text(entry.author.title)
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(entry.author == .assistant ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.12), in: Capsule())
                                }
                                HStack(spacing: 6) {
                                    Text("v\(entry.revisionBefore) → v\(entry.revisionAfter)")
                                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                    Text("· \(entry.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption2).foregroundStyle(.secondary)
                                    Spacer(minLength: 0)
                                    Text(t("\(entry.changes.count) 处修改", "\(entry.changes.count) changes"))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityIdentifier("notes.history.entry.\(entry.id.uuidString)")
                        if expanded == entry.id {
                            ForEach(entry.changes) { change in
                                Button {
                                    Task {
                                        let opened = await session.openSource(change.source, excerpt: change.detail)
                                        if opened { dismiss() }
                                    }
                                } label: {
                                    Label(change.summary, systemImage: "location")
                                        .font(.caption).foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .accessibilityIdentifier("notes.history.locate.\(change.id.uuidString)")
                            }
                            Button(role: .none) {
                                confirmEntry = entry
                            } label: {
                                Label(t("恢复到此修改之前", "Restore to before this change"), systemImage: "arrow.uturn.backward.circle")
                                    .font(.callout.weight(.medium))
                                    .frame(minHeight: 44)
                            }
                            .disabled(restoring != nil || document.revision <= entry.revisionBefore)
                            .accessibilityIdentifier("notes.history.restore.\(entry.id.uuidString)")
                        }
                    }
                }
                if let failure { Section { Text(failure).font(.callout).foregroundStyle(.red) } }
            }
            .navigationTitle(t("修改历史与定位", "Modification history"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(t("完成", "Done")) { dismiss() } } }
            .confirmationDialog(
                t("恢复到此修改之前的版本？", "Restore to the version before this change?"),
                isPresented: Binding(get: { confirmEntry != nil }, set: { if !$0 { confirmEntry = nil } }),
                titleVisibility: .visible
            ) {
                if let entry = confirmEntry {
                    Button(t("恢复（生成可撤销的新版本）", "Restore (creates an undoable new revision)")) {
                        restore(entry)
                    }
                    .accessibilityIdentifier("notes.history.restore.confirm")
                }
                Button(t("取消", "Cancel"), role: .cancel) { confirmEntry = nil }
            } message: {
                Text(t("当前内容不会被覆盖删除；恢复会作为一次新的可撤销修改保存。",
                       "Current content is never overwritten destructively; the restore is saved as a new undoable revision."))
            }
            .task { await reload() }
            .onChange(of: document.revision) { _, _ in Task { await reload() } }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("notes.history.panel")
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do { entries = try await NotesAssistantHistoryStore.shared.entries(documentID: document.id) }
        catch { failure = error.localizedDescription }
    }

    private func restore(_ entry: NotesHistoryEntry) {
        confirmEntry = nil
        restoring = entry
        failure = nil
        Task {
            defer { restoring = nil }
            if await session.restoreHistoryEntry(entry) {
                await reload()
                dismiss()
            } else {
                failure = session.errorMessage
            }
        }
    }
}
#endif
