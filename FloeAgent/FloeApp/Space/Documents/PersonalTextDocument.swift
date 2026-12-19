// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import SwiftUI
import Observation
import CryptoKit

@MainActor @Observable final class PersonalTextDocument {
    private static var sessions: [URL: PersonalTextDocument] = [:]
    let url: URL
    let projectID: UUID
    private(set) var text: String
    private(set) var revision: String
    private(set) var saving = false
    private(set) var isClosed = false
    private(set) var isClosing = false
    var diagnostic: String?
    private(set) var lastEditReceipt: StudioTextEditReceipt?
    var pendingPreview: StudioTextDiffPreview?
    private var pending: Task<Void, Never>?
    private var activeSave: Task<Bool, Never>?
    private var editRevision = 0
    private var attachedToEditor = false
    private var assistantUndo: AssistantEditCheckpoint?
    private var assistantRedo: AssistantEditCheckpoint?
    private var restoringAssistantEdit = false
    private nonisolated static let maximumBytes = 4 * 1_024 * 1_024
    private nonisolated static let maximumHistoryEntries = 50
    nonisolated static let textExtensions: Set<String> = ["md", "markdown", "txt", "json", "csv", "yaml", "yml"]
    private init(url: URL, projectID: UUID, data: Data) throws {
        guard data.count <= Self.maximumBytes, let text = String(data: data, encoding: .utf8) else { throw PersonalContentError.invalidProject }
        self.url = url; self.projectID = projectID; self.text = text
        revision = Self.digest(data)
    }
    var outline: [StudioTextHeading] { StudioTextOutline.headings(in: text) }
    static func existing(url: URL, projectID: UUID) -> PersonalTextDocument? {
        guard let session = sessions[url], session.projectID == projectID,
              !session.isClosed, !session.isClosing else { return nil }
        return session
    }
    private static func resolve(url: URL, projectID: UUID) throws -> PersonalTextDocument {
        try PersonalLibraryFileActions.requireAvailable(projectID)
        if let session = sessions[url] {
            guard session.projectID == projectID, !session.isClosed, !session.isClosing else {
                throw PersonalContentError.changedDocument
            }
            return session
        }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
              size <= maximumBytes else { throw PersonalContentError.invalidProject }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count == size else { throw PersonalContentError.changedDocument }
        return try Self(url: url, projectID: projectID, data: data)
    }

    static func open(url: URL, projectID: UUID) throws -> PersonalTextDocument {
        let value = try resolve(url: url, projectID: projectID)
        value.attachedToEditor = true
        sessions[url] = value
        return value
    }

    /// A tool read observes live input, but must never acquire an editor
    /// lifetime or pin a stale disk snapshot after returning.
    static func inspect(url: URL, projectID: UUID) throws -> String {
        try resolve(url: url, projectID: projectID).text
    }

    /// Read-only diff preview of an assistant replace/append against the live
    /// buffer. Never writes to disk or acquires an editor lifetime.
    nonisolated static func previewAssistantEdit(current: String, expectedRevision: String,
                                                 text: String, append: Bool) throws -> StudioTextDiffPreview {
        guard digest(Data(current.utf8)) == expectedRevision else { throw PersonalContentError.changedDocument }
        let next = append ? current + text : text
        guard next.utf8.count <= maximumBytes else { throw PersonalContentError.invalidProject }
        return StudioTextDiff.preview(before: current, after: next)
    }

    @discardableResult
    static func applyAssistantEdit(url: URL, projectID: UUID, expectedRevision: String,
                                   text: String, append: Bool, checkCancellation: @MainActor () throws -> Void) async throws -> StudioTextDiffPreview {
        let document = try resolve(url: url, projectID: projectID)
        // Share a writer with any view that mounts during the disk transaction.
        sessions[url] = document
        defer {
            if !document.attachedToEditor, sessions[url] === document { sessions.removeValue(forKey: url) }
        }
        if let active = document.activeSave, !(await active.value) { throw PersonalContentError.changedDocument }
        try checkCancellation()
        guard !document.isClosing, !document.isClosed, !document.restoringAssistantEdit, sessions[url] === document,
              document.activeSave == nil, digest(Data(document.text.utf8)) == expectedRevision else {
            throw PersonalContentError.changedDocument
        }
        let prior = document.text
        let next = append ? prior + text : text
        guard next.utf8.count <= maximumBytes else { throw PersonalContentError.invalidProject }
        let diff = StudioTextDiff.preview(before: prior, after: next)
        if diff.isEmpty { return diff }
        // Capture the exact live buffer before the edit. Disk history only
        // holds the last saved bytes, which can predate unsaved manual typing.
        let checkpoint = AssistantEditCheckpoint(
            before: prior, after: next,
            beforeRevision: digest(Data(prior.utf8)), afterRevision: digest(Data(next.utf8)), diff: diff)
        document.pending?.cancel()
        document.pending = nil
        document.text = next
        document.editRevision += 1
        let stamp = document.editRevision
        guard await document.save() else {
            // Restore the original live draft if the CAS failed. Never roll
            // back newer typing or an already committed original.
            if stamp == document.editRevision, document.revision != checkpoint.afterRevision {
                document.text = prior
                document.editRevision += 1
            }
            throw PersonalContentError.changedDocument
        }
        // Typing that arrived during the save owns the buffer now; never
        // publish an undo receipt that could revert that newer input.
        guard !document.isClosed, !document.isClosing, stamp == document.editRevision, document.text == next else { return diff }
        document.assistantUndo = checkpoint
        document.assistantRedo = nil
        document.lastEditReceipt = StudioTextEditReceipt(
            projectID: projectID, action: append ? "append" : "replace",
            baseRevision: checkpoint.beforeRevision, revision: checkpoint.afterRevision,
            diff: diff, canUndo: true, outline: document.outline)
        return diff
    }
    private nonisolated static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    func setText(_ value: String) {
        guard !isClosed, !isClosing, !value.utf8.elementsEqual(text.utf8) else { return }
        text = value; editRevision += 1
        lastEditReceipt = nil
        assistantUndo = nil
        assistantRedo = nil
        pending?.cancel()
        pending = Task { [self] in
            do { try await Task.sleep(for: .milliseconds(700)); try Task.checkCancellation(); _ = await save() }
            catch {}
        }
    }

    var canUndoAssistantEdit: Bool { assistantUndo != nil && !isClosed && !isClosing }
    var canRedoAssistantEdit: Bool { assistantRedo != nil && !isClosed && !isClosing }

    /// Undoes the latest assistant edit back to the exact live text that
    /// preceded it (including manual edits still inside the autosave window).
    @discardableResult
    func undoAssistantEdit(expectedRevision: String) async throws -> StudioTextEditReceipt {
        if let activeSave, !(await activeSave.value) { throw PersonalContentError.changedDocument }
        guard !isClosed, !isClosing, !restoringAssistantEdit,
              let checkpoint = assistantUndo, checkpoint.afterRevision == expectedRevision else {
            throw AssistantEditSupersededError()
        }
        return try await restoreAssistantCheckpoint(checkpoint, undoing: true)
    }

    /// Redoes an undone assistant edit only while the live buffer still
    /// matches the exact post-undo text.
    @discardableResult
    func redoAssistantEdit(expectedRevision: String) async throws -> StudioTextEditReceipt {
        if let activeSave, !(await activeSave.value) { throw PersonalContentError.changedDocument }
        guard !isClosed, !isClosing, !restoringAssistantEdit,
              let checkpoint = assistantRedo, checkpoint.beforeRevision == expectedRevision else {
            throw AssistantEditSupersededError()
        }
        return try await restoreAssistantCheckpoint(checkpoint, undoing: false)
    }

    private func restoreAssistantCheckpoint(_ checkpoint: AssistantEditCheckpoint, undoing: Bool) async throws -> StudioTextEditReceipt {
        guard !isClosed, !isClosing, !restoringAssistantEdit else { throw PersonalContentError.changedDocument }
        let source = undoing ? checkpoint.after : checkpoint.before
        let target = undoing ? checkpoint.before : checkpoint.after
        let sourceRevision = undoing ? checkpoint.afterRevision : checkpoint.beforeRevision
        let targetRevision = undoing ? checkpoint.beforeRevision : checkpoint.afterRevision
        guard text == source, Self.digest(Data(text.utf8)) == sourceRevision else {
            throw AssistantEditSupersededError()
        }
        restoringAssistantEdit = true
        defer { restoringAssistantEdit = false }
        pending?.cancel(); pending = nil
        text = target
        editRevision += 1
        let stamp = editRevision
        guard await save() else {
            if stamp == editRevision, revision != targetRevision {
                text = source
                editRevision += 1
            }
            throw PersonalContentError.changedDocument
        }
        let receipt = StudioTextEditReceipt(
            projectID: projectID, action: undoing ? "undoAssistantEdit" : "redoAssistantEdit",
            baseRevision: sourceRevision, revision: targetRevision,
            diff: undoing ? StudioTextDiff.preview(before: checkpoint.after, after: checkpoint.before) : checkpoint.diff,
            canUndo: !undoing, outline: outline)
        guard !isClosed, !isClosing, stamp == editRevision, text == target else { return receipt }
        assistantUndo = undoing ? nil : checkpoint
        assistantRedo = undoing ? checkpoint : nil
        lastEditReceipt = receipt
        return receipt
    }

    private struct AssistantEditCheckpoint: Equatable, Sendable {
        let before: String
        let after: String
        let beforeRevision: String
        let afterRevision: String
        let diff: StudioTextDiffPreview
    }

    private struct AssistantEditSupersededError: LocalizedError {
        var errorDescription: String? {
            IDELanguageRunText.t("助手修改后内容已继续编辑，已保留当前输入，未执行撤销或重做。",
                                 "The text changed after the assistant edit. Current input was kept and nothing was undone or redone.")
        }
    }
    /// Old views retain a closed value but cannot write back to a moved root.
    static func requireClosedForFileAction(projectID: UUID) throws {
        guard !sessions.values.contains(where: { $0.projectID == projectID && !$0.isClosed }) else {
            throw PersonalFileActionError.closeFirst
        }
    }
    @discardableResult func close() async -> Bool {
        if isClosed { return true }
        guard !isClosing else { return false }
        isClosing = true; defer { isClosing = false }
        pending?.cancel(); pending = nil
        // Join an autosave already writing to disk instead of refusing Done
        // with "Still saving"; then flush any remaining edit before closing.
        if let activeSave, await activeSave.value == false { return false }
        guard await save() else { return false }
        isClosed = true
        assistantUndo = nil
        assistantRedo = nil
        lastEditReceipt = nil
        if Self.sessions[url] === self { Self.sessions.removeValue(forKey: url) }
        return true
    }
    @discardableResult func save() async -> Bool {
        if let activeSave { return await activeSave.value }
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            defer { self.activeSave = nil }
            // Edits can arrive while the coordinated write or library update
            // is suspended. A caller joining this task waits for those too.
            while true {
                let stamp = self.editRevision
                guard await self.performSave() else { return false }
                if stamp == self.editRevision { return true }
            }
        }
        activeSave = task
        return await task.value
    }
    private func performSave() async -> Bool {
        guard !isClosed else {
            diagnostic = IDELanguageRunText.t("文档已关闭，请重新打开。", "This document is closed. Reopen it to edit."); return false
        }
        guard !saving else { return false }
        let data = Data(text.utf8), expected = revision
        guard data.count <= Self.maximumBytes else { diagnostic = IDELanguageRunText.t("文档过大，请缩小内容后保存。", "Reduce this document before saving."); return false }
        guard Self.digest(data) != expected else { return true }
        saving = true; defer { saving = false }
        do {
            let file = url
            try await Task.detached(priority: .userInitiated) {
                var coordinationError: NSError?, outcome: Result<Void, Error>?
                NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &coordinationError) { target in
                    outcome = Result {
                        let targetCanonical = target.standardizedFileURL.resolvingSymlinksInPath()
                        let originalCanonical = file.standardizedFileURL.resolvingSymlinksInPath()
                        let targetValues = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                        guard targetCanonical == originalCanonical, targetValues.isRegularFile == true,
                              targetValues.isSymbolicLink != true else { throw PersonalContentError.changedDocument }
                        let current = try Data(contentsOf: target)
                        guard Self.digest(current) == expected else { throw PersonalContentError.changedDocument }
                        let history = PersonalTextDocument.historyDirectory(for: target)
                        let manager = FileManager.default
                        if !manager.fileExists(atPath: history.path) {
                            try manager.createDirectory(at: history, withIntermediateDirectories: false)
                        }
                        let historyValues = try history.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        guard historyValues.isDirectory == true, historyValues.isSymbolicLink != true else {
                            throw PersonalContentError.invalidProject
                        }
                        let ext = PersonalTextDocument.textExtensions.contains(target.pathExtension.lowercased())
                            ? target.pathExtension.lowercased() : "md"
                        try current.write(to: history.appendingPathComponent(UUID().uuidString + "." + ext), options: .atomic)
                        PersonalTextDocument.pruneHistory(in: history, keeping: PersonalTextDocument.maximumHistoryEntries)
                        try data.write(to: target, options: .atomic)
                    }
                }
                if let coordinationError { throw coordinationError }
                guard let outcome else { throw PersonalContentError.storageUnavailable }
                try outcome.get()
            }.value
            revision = Self.digest(data); diagnostic = nil
            try await PersonalContentService.shared.library().markChanged(projectID)
            NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: projectID)
            return true
        } catch { diagnostic = error.localizedDescription; return false }
    }

    // MARK: - History inspection and recovery

    nonisolated private static func historyDirectory(for file: URL) -> URL {
        file.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DocumentHistory", isDirectory: true)
    }

    nonisolated private static func isSnapshotFile(_ url: URL) -> Bool {
        guard textExtensions.contains(url.pathExtension.lowercased()),
              let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return false }
        return url.lastPathComponent == id.uuidString + "." + url.pathExtension.lowercased()
    }

    /// Cheap directory count for `studio.read`; never reads snapshot bytes.
    nonisolated static func historyCount(url: URL) -> Int {
        let folder = historyDirectory(for: url)
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return 0 }
        return urls.reduce(0) { $0 + (isSnapshotFile($1) ? 1 : 0) }
    }

    nonisolated private static func pruneHistory(in folder: URL, keeping limit: Int) {
        let manager = FileManager.default
        let urls = (try? manager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])) ?? []
        let snapshots = urls.filter { url in
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            return values?.isRegularFile == true && values?.isSymbolicLink != true && isSnapshotFile(url)
        }.sorted { lhs, rhs in
            let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return l == r ? lhs.lastPathComponent < rhs.lastPathComponent : l < r
        }
        guard snapshots.count > limit else { return }
        for old in snapshots.prefix(snapshots.count - limit) { try? manager.removeItem(at: old) }
    }

    nonisolated private static func readHistorySnapshots(file: URL) throws -> [(entry: StudioTextHistoryEntry, text: String)] {
        let folder = historyDirectory(for: file)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw PersonalContentError.invalidProject }
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        var result: [(StudioTextHistoryEntry, String)] = []
        for url in urls where isSnapshotFile(url) {
            let rv = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            guard rv.isRegularFile == true, rv.isSymbolicLink != true,
                  let size = rv.fileSize, size > 0, size <= maximumBytes else { continue }
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            guard data.count == size, let snapshot = String(data: data, encoding: .utf8) else { continue }
            result.append((StudioTextHistoryEntry(id: UUID(uuidString: url.deletingPathExtension().lastPathComponent)!,
                          fileName: url.lastPathComponent, byteCount: size, sha256: digest(data),
                          modifiedAt: rv.contentModificationDate ?? .distantPast), snapshot))
        }
        return result.sorted {
            $0.0.modifiedAt != $1.0.modifiedAt ? $0.0.modifiedAt > $1.0.modifiedAt : $0.0.id.uuidString < $1.0.id.uuidString
        }
    }

    static func historySummary(url: URL, projectID: UUID, expectedRevision: String,
                               limit: Int = 20) async throws -> StudioTextHistorySummary {
        let boundedLimit = min(max(1, limit), 50)
        let current = try resolve(url: url, projectID: projectID).text
        guard digest(Data(current.utf8)) == expectedRevision else { throw PersonalContentError.changedDocument }
        let snapshots = try await Task.detached(priority: .userInitiated) {
            try PersonalTextDocument.readHistorySnapshots(file: url)
        }.value
        let currentRevision = try resolve(url: url, projectID: projectID).text
        guard currentRevision == current else { throw PersonalContentError.changedDocument }
        let all = snapshots.map { item in
            let diff = StudioTextDiff.preview(before: current, after: item.text, maximumLines: 1)
            return StudioTextHistoryItem(entry: item.entry, addedLines: diff.addedLines, removedLines: diff.removedLines)
        }
        return StudioTextHistorySummary(
            projectID: projectID, revision: expectedRevision,
            canUndo: all.contains { $0.addedLines + $0.removedLines > 0 },
            truncated: all.count > boundedLimit, items: Array(all.prefix(boundedLimit)))
    }

    func historyPreview(entryID: UUID) async throws -> (entry: StudioTextHistoryEntry, text: String, diff: StudioTextDiffPreview) {
        guard !isClosed, !isClosing else { throw PersonalContentError.changedDocument }
        let file = url, live = text
        let found = try await Task.detached(priority: .userInitiated) {
            try PersonalTextDocument.readHistorySnapshots(file: file).first { $0.entry.id == entryID }
        }.value
        guard let found, text == live else { throw PersonalContentError.changedDocument }
        return (found.entry, found.text, StudioTextDiff.preview(before: live, after: found.text))
    }

    @discardableResult
    func restoreHistory(entryID: UUID? = nil, expectedRevision: String) async throws -> StudioTextEditReceipt {
        guard !isClosed, !isClosing, !restoringAssistantEdit else { throw PersonalContentError.changedDocument }
        if let activeSave, !(await activeSave.value) { throw PersonalContentError.changedDocument }
        // Undoing the latest assistant edit restores its exact pre-edit live
        // buffer rather than the older on-disk snapshot.
        if entryID == nil, let checkpoint = assistantUndo, checkpoint.afterRevision == expectedRevision,
           text == checkpoint.after {
            return try await restoreAssistantCheckpoint(checkpoint, undoing: true)
        }
        pending?.cancel(); pending = nil
        guard !isClosing, !isClosed, activeSave == nil, !restoringAssistantEdit,
              Self.digest(Data(text.utf8)) == expectedRevision else { throw PersonalContentError.changedDocument }
        let file = url, live = text
        let found = try await Task.detached(priority: .userInitiated) { () -> (entry: StudioTextHistoryEntry, text: String)? in
            let disk = try Data(contentsOf: file)
            guard PersonalTextDocument.digest(disk) == expectedRevision else { throw PersonalContentError.changedDocument }
            let snapshots = try PersonalTextDocument.readHistorySnapshots(file: file)
            if let entryID { return snapshots.first { $0.entry.id == entryID } }
            return snapshots.first { $0.text != live }
        }.value
        guard let found, text == live else { throw PersonalContentError.changedDocument }
        let diff = StudioTextDiff.preview(before: live, after: found.text)
        if diff.isEmpty {
            return StudioTextEditReceipt(projectID: projectID, action: "restoreHistory",
                                         baseRevision: expectedRevision, revision: expectedRevision,
                                         diff: diff, canUndo: false, outline: outline)
        }
        text = found.text
        editRevision += 1
        let stamp = editRevision
        guard await save() else {
            if stamp == editRevision, revision != Self.digest(Data(found.text.utf8)) {
                text = live; editRevision += 1
            }
            throw PersonalContentError.changedDocument
        }
        let receipt = StudioTextEditReceipt(
            projectID: projectID, action: "restoreHistory",
            baseRevision: expectedRevision, revision: revision,
            diff: diff, canUndo: true, outline: outline)
        if stamp == editRevision, text == found.text {
            assistantUndo = nil
            assistantRedo = nil
            lastEditReceipt = receipt
        }
        return receipt
    }

    static func restoreLatestHistory(url: URL, projectID: UUID, entryID: UUID? = nil,
                                     expectedRevision: String,
                                     checkCancellation: @MainActor () throws -> Void) async throws -> StudioTextEditReceipt {
        let document = try resolve(url: url, projectID: projectID)
        sessions[url] = document
        defer {
            if !document.attachedToEditor, sessions[url] === document { sessions.removeValue(forKey: url) }
        }
        try checkCancellation()
        return try await document.restoreHistory(entryID: entryID, expectedRevision: expectedRevision)
    }
}

// MARK: - Native text editor with outline, history diff preview and undo

struct PersonalTextDocumentView: View {
    @Bindable var document: PersonalTextDocument
    @State private var selection: TextSelection?
    @State private var showingOutline = false
    @State private var showingHistory = false
    @State private var showingLastDiff = false
    @State private var showingPendingDiff = false
    @State private var undoing = false
    @State private var actionError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(["md", "markdown"].contains(document.url.pathExtension.lowercased()) ? "Markdown" : document.url.pathExtension.uppercased())
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if document.saving { ProgressView() }
                Button(IDELanguageRunText.t("大纲", "Outline"), systemImage: "list.bullet.indent") { showingOutline = true }
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    .accessibilityIdentifier("space.document.outline")
                    .popover(isPresented: $showingOutline) { outlinePopover }
                Button(IDELanguageRunText.t("历史版本", "History"), systemImage: "clock.arrow.counterclockwise") { showingHistory = true }
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    .disabled(document.isClosing || document.isClosed)
                    .accessibilityIdentifier("space.document.history")
                    .sheet(isPresented: $showingHistory) { StudioTextHistorySheet(document: document) }
                Button(IDELanguageRunText.t("保存", "Save"), systemImage: "checkmark") { Task { await document.save() } }
                    .disabled(document.saving || document.isClosing || document.isClosed).frame(minHeight: 44)
            }.padding(.horizontal)
            Divider()
            TextEditor(text: Binding(get: { document.text }, set: { document.setText($0) }), selection: $selection)
                .font(.body).padding(12).disabled(document.isClosing || document.isClosed).accessibilityIdentifier("space.document.editor")
            if let preview = document.pendingPreview {
                HStack(spacing: 8) {
                    Label(IDELanguageRunText.t("助手修改预览 +\(preview.addedLines) / −\(preview.removedLines) 行",
                                               "Assistant preview +\(preview.addedLines) / −\(preview.removedLines) lines"),
                          systemImage: "doc.text.magnifyingglass").font(.callout).lineLimit(1)
                    Spacer(minLength: 4)
                    Button(IDELanguageRunText.t("查看差异", "Review diff")) { showingPendingDiff = true }
                        .frame(minHeight: 44)
                    Button(IDELanguageRunText.t("忽略", "Dismiss")) { document.pendingPreview = nil }
                        .frame(minHeight: 44)
                }
                .padding(.horizontal, 12).background(.bar)
                .accessibilityIdentifier("space.document.pendingDiff")
                .sheet(isPresented: $showingPendingDiff) {
                    NavigationStack {
                        StudioTextDiffView(diff: preview)
                            .navigationTitle(IDELanguageRunText.t("助手修改预览", "Assistant preview"))
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(IDELanguageRunText.t("完成", "Done")) { showingPendingDiff = false } } }
                    }
                }
            }
            if let receipt = document.lastEditReceipt {
                HStack(spacing: 8) {
                    Label(receipt.action == "undoAssistantEdit"
                          ? IDELanguageRunText.t("已撤销助手修改", "Assistant edit undone")
                          : IDELanguageRunText.t("已更新 +\(receipt.diff.addedLines) / −\(receipt.diff.removedLines) 行",
                                                 "Updated +\(receipt.diff.addedLines) / −\(receipt.diff.removedLines) lines"),
                          systemImage: receipt.action == "undoAssistantEdit" ? "arrow.uturn.backward" : "doc.text.magnifyingglass")
                        .font(.callout).lineLimit(1)
                    Spacer(minLength: 4)
                    Button(IDELanguageRunText.t("查看差异", "Review diff")) { showingLastDiff = true }
                        .frame(minHeight: 44)
                    if receipt.canUndo {
                        Button(IDELanguageRunText.t("撤销", "Undo"), systemImage: "arrow.uturn.backward") {
                            Task {
                                guard !undoing else { return }
                                undoing = true; defer { undoing = false }
                                do {
                                    if receipt.action == "restoreHistory" {
                                        _ = try await document.restoreHistory(entryID: nil, expectedRevision: receipt.revision)
                                    } else {
                                        _ = try await document.undoAssistantEdit(expectedRevision: receipt.revision)
                                    }
                                } catch { actionError = error.localizedDescription }
                            }
                        }
                        .disabled(undoing || document.saving)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("space.document.undoAssistant")
                    }
                    if document.canRedoAssistantEdit {
                        Button(IDELanguageRunText.t("重做", "Redo"), systemImage: "arrow.uturn.forward") {
                            Task {
                                guard !undoing else { return }
                                undoing = true; defer { undoing = false }
                                do { _ = try await document.redoAssistantEdit(expectedRevision: receipt.revision) }
                                catch { actionError = error.localizedDescription }
                            }
                        }
                        .disabled(undoing || document.saving)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("space.document.redoAssistant")
                    }
                }
                .padding(.horizontal, 12).background(.bar)
                .sheet(isPresented: $showingLastDiff) {
                    NavigationStack {
                        StudioTextDiffView(diff: receipt.diff)
                            .navigationTitle(IDELanguageRunText.t("修改差异", "Changes"))
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(IDELanguageRunText.t("完成", "Done")) { showingLastDiff = false } } }
                    }
                }
            }
            if let error = document.diagnostic {
                DisclosureGroup(IDELanguageRunText.t("尚未保存，查看详情", "Not saved. View details")) { Text(error).font(.caption) }.padding()
            }
        }
        .background(Color(uiColor: .systemBackground))
        .alert(IDELanguageRunText.t("无法撤销或重做", "Couldn’t undo or redo"),
               isPresented: .init(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button(IDELanguageRunText.t("好", "OK")) { actionError = nil }
        } message: { Text(actionError ?? "") }
    }

    private var outlinePopover: some View {
        NavigationStack {
            Group {
                if document.outline.isEmpty {
                    ContentUnavailableView(IDELanguageRunText.t("暂无标题", "No headings"),
                                           systemImage: "text.alignleft",
                                           description: Text(IDELanguageRunText.t("使用 # 标题或 === / --- 下划线标题后，可在此快速跳转。",
                                                                                  "Use # headings or === / --- underlines to jump between sections.")))
                } else {
                    List(document.outline) { heading in
                        Button {
                            jump(to: heading)
                        } label: {
                            HStack(spacing: 8) {
                                Text("H\(heading.level)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    .frame(width: 24, alignment: .leading)
                                Text(heading.title).lineLimit(2)
                                Spacer()
                            }
                            .padding(.leading, CGFloat(max(0, heading.level - 1)) * 12)
                            .frame(minHeight: 36)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle(IDELanguageRunText.t("大纲", "Outline"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(IDELanguageRunText.t("完成", "Done")) { showingOutline = false } } }
        }
        .frame(minWidth: 280, minHeight: 240)
    }

    private func jump(to heading: StudioTextHeading) {
        let current = document.text
        let offset = min(max(0, heading.utf16Location), current.utf16.count)
        guard let utf16Index = current.utf16.index(current.utf16.startIndex, offsetBy: offset, limitedBy: current.utf16.endIndex),
              let index = utf16Index.samePosition(in: current) else { return }
        selection = TextSelection(insertionPoint: index)
        showingOutline = false
    }
}

/// Bounded line-diff rendering shared by assistant edit receipts and history
/// recovery previews.
struct StudioTextDiffView: View {
    let diff: StudioTextDiffPreview

    var body: some View {
        if diff.isEmpty {
            ContentUnavailableView(IDELanguageRunText.t("没有差异", "No changes"),
                                   systemImage: "equal.circle")
        } else {
            List {
                ForEach(Array(diff.hunks.enumerated()), id: \.offset) { _, hunk in
                    Section {
                        ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                            HStack(alignment: .top, spacing: 6) {
                                Text(prefix(for: line.kind))
                                    .font(.caption.monospaced().weight(.semibold))
                                    .foregroundStyle(color(for: line.kind))
                                    .frame(width: 14, alignment: .leading)
                                Text(line.text.isEmpty ? " " : line.text)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(line.kind == .context ? .secondary : .primary)
                                    .textSelection(.enabled)
                            }
                            .listRowBackground(background(for: line.kind))
                        }
                    } header: {
                        Text(IDELanguageRunText.t("原文第 \(hunk.oldStart) 行 · 新文第 \(hunk.newStart) 行",
                                                  "Old line \(hunk.oldStart) · New line \(hunk.newStart)"))
                            .font(.caption.monospacedDigit())
                    }
                }
                if diff.truncated {
                    Text(IDELanguageRunText.t("差异较长，仅显示前一部分；完整内容请保存后在编辑器中查看。",
                                              "Large diff: showing the first part only. Save and review the full text in the editor."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func prefix(for kind: StudioTextDiffLine.Kind) -> String {
        switch kind { case .context: " "; case .added: "+"; case .removed: "−" }
    }
    private func color(for kind: StudioTextDiffLine.Kind) -> Color {
        switch kind { case .context: .secondary; case .added: .green; case .removed: .red }
    }
    private func background(for kind: StudioTextDiffLine.Kind) -> Color {
        switch kind {
        case .context: .clear
        case .added: Color.green.opacity(0.10)
        case .removed: Color.red.opacity(0.10)
        }
    }
}

/// History browser: selecting a snapshot shows its exact line diff against the
/// current live buffer before any restore is committed.
private struct StudioTextHistorySheet: View {
    @Bindable var document: PersonalTextDocument
    @Environment(\.dismiss) private var dismiss
    @State private var summary: StudioTextHistorySummary?
    @State private var selectedID: UUID?
    @State private var preview: (entry: StudioTextHistoryEntry, text: String, diff: StudioTextDiffPreview)?
    @State private var loading = false
    @State private var restoring = false
    @State private var confirmingRestore = false
    @State private var showingDiff = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if loading && summary == nil {
                    ProgressView(IDELanguageRunText.t("正在读取历史版本", "Loading history"))
                } else if let summary, !summary.items.isEmpty {
                    List {
                        ForEach(summary.items, id: \.entry.id) { item in
                            Button {
                                Task { await select(item.entry.id) }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.entry.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.callout.weight(.medium))
                                    HStack(spacing: 8) {
                                        Text("+\(item.addedLines) / −\(item.removedLines)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(item.addedLines + item.removedLines == 0 ? .secondary : .primary)
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(item.entry.byteCount), countStyle: .file))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(minHeight: 36)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    ContentUnavailableView(IDELanguageRunText.t("暂无历史版本", "No history yet"),
                                           systemImage: "clock",
                                           description: Text(IDELanguageRunText.t("每次保存修改前，上一个版本会保留在这里。",
                                                                                  "The previous version is kept here before each saved change.")))
                }
            }
            .navigationTitle(IDELanguageRunText.t("历史版本", "History"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(IDELanguageRunText.t("关闭", "Close")) { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) {
                if let preview {
                    VStack(spacing: 0) {
                        Divider()
                        HStack {
                            Text(IDELanguageRunText.t("与当前内容相比 +\(preview.diff.addedLines) / −\(preview.diff.removedLines) 行",
                                                      "Compared with current: +\(preview.diff.addedLines) / −\(preview.diff.removedLines) lines"))
                                .font(.callout)
                            Spacer()
                            Button(IDELanguageRunText.t("恢复此版本", "Restore version"), systemImage: "arrow.uturn.backward") {
                                confirmingRestore = true
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(restoring || preview.diff.isEmpty || summary?.revision != document.revision)
                        }
                        .padding(12)
                        if preview.diff.truncated {
                            Text(IDELanguageRunText.t("差异预览已截断，恢复前请确认。", "Diff preview is truncated; confirm before restoring."))
                                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12)
                        }
                        if let error { Text(error).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12) }
                    }
                    .background(.bar)
                } else if let error {
                    Text(error).font(.caption).padding()
                }
            }
            .sheet(isPresented: Binding(get: { preview != nil && showingDiff }, set: { showingDiff = $0 })) {
                if let preview {
                    NavigationStack {
                        StudioTextDiffView(diff: preview.diff)
                            .navigationTitle(IDELanguageRunText.t("恢复预览", "Restore preview"))
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(IDELanguageRunText.t("完成", "Done")) { showingDiff = false } } }
                    }
                }
            }
            .confirmationDialog(IDELanguageRunText.t("恢复所选历史版本？", "Restore the selected version?"),
                                isPresented: $confirmingRestore, titleVisibility: .visible) {
                Button(IDELanguageRunText.t("恢复", "Restore")) { Task { await restore() } }
                Button(IDELanguageRunText.t("取消", "Cancel"), role: .cancel) {}
            } message: {
                Text(IDELanguageRunText.t("当前内容会先保存为新的历史版本，再替换为所选版本。",
                                          "The current text is saved as a new history version before restoring the selected one."))
            }
            .task { await load() }
        }
    }

    private func load() async {
        loading = true; defer { loading = false }
        do {
            let rev = document.revision
            summary = try await PersonalTextDocument.historySummary(
                url: document.url, projectID: document.projectID, expectedRevision: rev)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func select(_ id: UUID) async {
        selectedID = id
        do {
            preview = try await document.historyPreview(entryID: id)
            showingDiff = true
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func restore() async {
        guard let preview, !restoring else { return }
        restoring = true; defer { restoring = false }
        do {
            _ = try await document.restoreHistory(entryID: preview.entry.id, expectedRevision: document.revision)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
#endif
