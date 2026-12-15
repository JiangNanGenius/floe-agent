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
    private var pending: Task<Void, Never>?
    private var activeSave: Task<Bool, Never>?
    private var editRevision = 0
    private var attachedToEditor = false
    private static let maximumBytes = 4 * 1_024 * 1_024
    private init(url: URL, projectID: UUID, data: Data) throws {
        guard data.count <= Self.maximumBytes, let text = String(data: data, encoding: .utf8) else { throw PersonalContentError.invalidProject }
        self.url = url; self.projectID = projectID; self.text = text
        revision = Self.digest(data)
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

    static func applyAssistantEdit(url: URL, projectID: UUID, expectedRevision: String,
                                   text: String, append: Bool, checkCancellation: @MainActor () throws -> Void) async throws {
        let document = try resolve(url: url, projectID: projectID)
        // Share a writer with any view that mounts during the disk transaction.
        sessions[url] = document
        defer {
            if !document.attachedToEditor, sessions[url] === document { sessions.removeValue(forKey: url) }
        }
        if let active = document.activeSave, !(await active.value) { throw PersonalContentError.changedDocument }
        try checkCancellation()
        guard !document.isClosing, !document.isClosed, sessions[url] === document,
              document.activeSave == nil, digest(Data(document.text.utf8)) == expectedRevision else {
            throw PersonalContentError.changedDocument
        }
        let prior = document.text
        let next = append ? prior + text : text
        guard next.utf8.count <= maximumBytes else { throw PersonalContentError.invalidProject }
        document.pending?.cancel()
        document.pending = nil
        document.text = next
        document.editRevision += 1
        let stamp = document.editRevision
        guard await document.save() else {
            // Restore the original live draft if the CAS failed. Never roll
            // back newer typing or an already committed original.
            if stamp == document.editRevision, document.revision != digest(Data(next.utf8)) {
                document.text = prior
                document.editRevision += 1
            }
            throw PersonalContentError.changedDocument
        }
    }
    private nonisolated static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    func setText(_ value: String) {
        guard !isClosed, !isClosing, !value.utf8.elementsEqual(text.utf8) else { return }
        text = value; editRevision += 1
        pending?.cancel()
        pending = Task { [self] in
            do { try await Task.sleep(for: .milliseconds(700)); try Task.checkCancellation(); _ = await save() }
            catch {}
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
                        let history = target.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("DocumentHistory")
                        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
                        try current.write(to: history.appendingPathComponent(UUID().uuidString + ".md"), options: .atomic)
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
}

struct PersonalTextDocumentView: View {
    @Bindable var document: PersonalTextDocument
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(["md", "markdown"].contains(document.url.pathExtension.lowercased()) ? "Markdown" : document.url.pathExtension.uppercased())
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if document.saving { ProgressView() }
                Button(IDELanguageRunText.t("保存", "Save"), systemImage: "checkmark") { Task { await document.save() } }
                    .disabled(document.saving || document.isClosing || document.isClosed).frame(minHeight: 44)
            }.padding(.horizontal)
            Divider()
            TextEditor(text: Binding(get: { document.text }, set: { document.setText($0) }))
                .font(.body).padding(12).disabled(document.isClosing || document.isClosed).accessibilityIdentifier("space.document.editor")
            if let error = document.diagnostic {
                DisclosureGroup(IDELanguageRunText.t("尚未保存，查看详情", "Not saved. View details")) { Text(error).font(.caption) }.padding()
            }
        }.background(Color(uiColor: .systemBackground))
    }
}
#endif
