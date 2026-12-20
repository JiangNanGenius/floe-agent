// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import SwiftUI
import FloeCore
import FloeDocuments

/// A projection of the saved package, never a claim about a live cursor or an
/// unsaved Office draft. Only surfaced fields can be changed in a new copy.
struct StudioOfficePage: Encodable, Sendable {
    struct Sheet: Codable, Sendable {
        let name: String
        let part: String
    }
    let format: String
    let fileName: String
    let revision: String
    let fields: [OfficeEditableField]
    let sheets: [Sheet]
    let savedOnly = true
    let partial: Bool
    /// Whether a structured original-edit snapshot is available to undo.
    var canUndoOriginal: Bool = false

    private struct VisibleSheet {
        let rows: Set<Int>
        let columns: IndexSet
        init(_ sheet: OfficeWorkbookSheetPreview) {
            rows = Set(sheet.hiddenRows)
            var hidden = IndexSet()
            for span in sheet.hiddenColumnSpans where (1...16384).contains(span.first) && span.last >= span.first {
                hidden.insert(integersIn: span.first...min(span.last, 16384))
            }
            columns = hidden
        }
        func contains(_ reference: String) -> Bool {
            guard reference.utf8.count <= 10,
                  reference.range(of: "^[A-Z]{1,3}[1-9][0-9]{0,6}$", options: .regularExpression) != nil,
                  let position = WorkbookCoverPlanner.cellPosition(reference),
                  position.column < 16384, position.row < 1048576 else { return false }
            return !columns.contains(position.column + 1) && !rows.contains(position.row + 1)
        }
    }

    static func inspect(_ file: URL, updates: [String: String] = [:]) throws -> Self {
        try project(OfficeDocumentService.inspect(url: file), fileName: file.lastPathComponent, updates: updates)
    }

    static func project(_ snapshot: OfficeDocumentSnapshot, fileName: String, updates: [String: String]) throws -> Self {
        guard let revision = snapshot.sha256 else { throw PersonalContentError.changedDocument }
        var sheets = [Sheet](), visible = [String: VisibleSheet]()
        for sheet in snapshot.workbookPreview?.sheets ?? [] where sheet.visibility == .visible
            && !sheet.hiddenRowsTruncated && !sheet.hiddenColumnsTruncated {
            sheets.append(Sheet(name: sheet.name, part: sheet.target))
            visible[sheet.target] = VisibleSheet(sheet)
        }
        func visibleCell(_ id: String) -> Bool {
            let parts = id.components(separatedBy: "|c|")
            return parts.count == 2 && visible[parts[0]]?.contains(parts[1]) == true
        }
        let fields = snapshot.fields.filter {
            switch snapshot.kind {
            case .workbook: return visibleCell($0.id)
            case .presentation: return $0.section.hasPrefix("Slide ")
            case .word: return true
            }
        }
        let ids = Set(fields.map(\.id))
        guard Set(snapshot.fields.map(\.id)).count == snapshot.fields.count,
              updates.keys.allSatisfy({ ids.contains($0) || (snapshot.kind == .workbook && visibleCell($0)) })
        else { throw PersonalContentError.invalidProject }
        return Self(format: snapshot.kind.rawValue, fileName: fileName, revision: revision,
                    fields: fields, sheets: sheets, partial: fields.count != snapshot.fields.count
                    || snapshot.fields.count >= 20_000 || snapshot.workbookPreview?.fieldsTruncated == true
                    || (snapshot.kind == .workbook && snapshot.workbookPreview?.sheets.count != sheets.count))
    }
}

extension PersonalOfficeDocument {
    static func requireSaved(projectID: UUID, file: URL, revision: String) async throws {
        guard let owner = sessions[projectID] else { return }
        guard owner.url.standardizedFileURL == file.standardizedFileURL, owner.mounted, !owner.closed,
              owner.closeTask == nil else { throw PersonalContentError.changedDocument }
        let live = try await owner.session.liveEngineStatus()
        guard sessions[projectID] === owner, owner.mounted, !owner.closed, owner.closeTask == nil,
              !live.unsavedChanges, live.sha256 == revision else {
            throw FloeError.validationFailed(IDELanguageRunText.t("请先保存文档，再让助手重新读取。", "Save the document, then let the assistant read it again."))
        }
    }
}

extension PersonalContentService {
    func createOfficeCopy(id: UUID, title: String, file: URL, sourceID: UUID, revision: String,
                          updates: [String: String], check: @escaping @Sendable () throws -> Void) async throws -> PersonalContentRecord {
        let record = try await library().create(kind: .document, title: title, id: id) { directory, _ in
            let output = directory.appendingPathComponent("Original/Document").appendingPathExtension(file.pathExtension)
            try check()
            let page = try StudioOfficePage.inspect(file, updates: updates)
            guard page.revision == revision else { throw PersonalContentError.changedDocument }
            let result = try OfficeDocumentService.update(sourceURL: file, outputURL: output, updates: updates,
                expectedSHA256: revision, allowsWorkbookCellCreation: true)
            guard result.sha256 != nil, result.sha256 != revision else { throw PersonalContentError.changedDocument }
            try check()
            try await PersonalOfficeDocument.requireSaved(projectID: sourceID, file: file, revision: revision)
            try check()
        }
        // A replay can find an existing copy. Never overwrite subsequent edits.
        let page = try StudioOfficePage.inspect(try await originalFile(record.id))
        let values = Dictionary(uniqueKeysWithValues: page.fields.map { ($0.id, $0.text) })
        guard updates.allSatisfy({ (values[$0.key] ?? "") == $0.value }) else {
            throw PersonalContentError.changedDocument
        }
        return record
    }
}

extension PersonalContentService {
    /// Real OOXML creation, published through the existing library transaction.
    /// A replay validates the requested format instead of replacing old bytes.
    func createDocument(format: PersonalOfficeFormat, title: String, folders: [String] = [], id: UUID = UUID()) async throws -> PersonalContentRecord {
        let record = try await library().create(kind: .document, title: title, in: folders, id: id) { directory, _ in
            try await Task.detached(priority: .userInitiated) {
                _ = try PersonalOfficeOriginalFactory.create(format: format, title: title, directory: directory)
            }.value
        }
        let file = try await originalFile(record.id)
        try await Task.detached(priority: .userInitiated) {
            try PersonalOfficeOriginalFactory.verify(format: format, url: file)
        }.value
        return record
    }
}

extension PersonalOfficeFormat {
    var title: String {
        switch self {
        case .word: IDELanguageRunText.t("Word 文档", "Word document")
        case .workbook: IDELanguageRunText.t("Excel 表格", "Excel workbook")
        case .presentation: IDELanguageRunText.t("PowerPoint 演示文稿", "PowerPoint presentation")
        case .plainText: IDELanguageRunText.t("纯文本", "Plain text")
        }
    }
    var systemImage: String {
        switch self {
        case .word: "doc.text"
        case .workbook: "tablecells"
        case .presentation: "rectangle.on.rectangle"
        case .plainText: "text.alignleft"
        }
    }
}

/// The existing native session remains responsible for permissions, protected
/// documents, working copies, CAS save, recovery, undo and bounded engine close.
/// This owner only binds that session to the actual personal original/root.
@MainActor final class PersonalOfficeDocument: ObservableObject {
    private static var sessions: [UUID: PersonalOfficeDocument] = [:]
    let record: PersonalContentRecord
    let directory: URL
    let url: URL
    let session = OfficeFileSession()
    private let contentService: PersonalContentService
    private var openedDigest: String
    private var started = false
    private var mounted = false
    private var closed = false
    private var ownershipGeneration = UUID()
    private var openTask: Task<Void, Never>?
    private var closeTask: Task<Bool, Never>?
    @Published private(set) var pendingEditPreview: StudioOfficeEditPreview?
    @Published private(set) var lastEditReceipt: StudioOfficeEditReceipt?
    @Published private(set) var editInProgress = false
    /// Actionable feedback when an edit/undo history write or snapshot needs
    /// reconciliation. Never blocks reading or manual editing of the original.
    @Published private(set) var historyIssue: String?

    private init(record: PersonalContentRecord, directory: URL, url: URL, contentService: PersonalContentService) throws {
        self.record = record; self.directory = directory; self.url = url; self.contentService = contentService
        openedDigest = try FloeDigest.sha256Hex(ofFileAt: url)
    }

    static func open(record: PersonalContentRecord, directory: URL, url: URL,
                     contentService: PersonalContentService = .shared) async throws -> PersonalOfficeDocument {
        try PersonalLibraryFileActions.requireAvailable(record.id)
        guard record.kind == .document, WorkspaceFileType.isOffice(url.lastPathComponent),
              url.deletingLastPathComponent().lastPathComponent == "Original",
              url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else {
            throw PersonalContentError.invalidProject
        }
        if let previous = sessions[record.id] {
            // A second mounted view must not create a competing working copy.
            guard !previous.mounted, await previous.close() else { throw PersonalFileActionError.closeFirst }
        }
        let owner = try Self(record: record, directory: directory, url: url, contentService: contentService)
        let root = directory, file = url
        let report = await Task.detached(priority: .userInitiated) {
            StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: file)
        }.value
        owner.historyIssue = report.issues.first
        sessions[record.id] = owner
        return owner
    }

    static func requireClosedForFileAction(projectID: UUID) throws {
        guard sessions[projectID] == nil else { throw PersonalFileActionError.closeFirst }
    }

    /// The live owner for an open document, if one exists. Never creates one.
    static func existing(projectID: UUID) -> PersonalOfficeDocument? {
        guard let owner = sessions[projectID], !owner.closed, owner.closeTask == nil else { return nil }
        return owner
    }

    func clearPendingEditPreview() {
        pendingEditPreview = nil
    }

    func dismissEditReceipt() {
        guard !editInProgress else { return }
        lastEditReceipt = nil
    }

    /// Re-runs restart reconciliation on demand after a history write failed
    /// or a snapshot was fenced, refreshing the receipt's truthful undo state.
    func recoverHistory() async {
        guard !editInProgress else { return }
        editInProgress = true
        defer { editInProgress = false }
        let root = directory, file = url
        let report = await Task.detached(priority: .userInitiated) {
            StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: file)
        }.value
        historyIssue = report.issues.first
        if let receipt = lastEditReceipt, receipt.action == "editOriginal" {
            let active = StudioOfficeHistoryStore.latestActive(
                projectDirectory: root, committedRevision: receipt.revision)
            let canUndo = active?.id == receipt.undoBatchID
            if canUndo != receipt.canUndo || active?.id != receipt.undoBatchID {
                lastEditReceipt = StudioOfficeEditReceipt(
                    projectID: receipt.projectID, action: receipt.action,
                    baseRevision: receipt.baseRevision, revision: receipt.revision,
                    changes: receipt.changes, undoBatchID: active?.id ?? receipt.undoBatchID,
                    canUndo: canUndo, needsRecalculation: receipt.needsRecalculation,
                    verifiedFields: receipt.verifiedFields, openURL: receipt.openURL)
            }
        }
        if report.changedAnything {
            try? await contentService.library().markChanged(record.id)
            NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: record.id)
        }
    }

    private func requireActiveOwner() throws {
        guard !closed, closeTask == nil, Self.sessions[record.id] === self else {
            throw PersonalContentError.changedDocument
        }
    }

    private enum EditorCommitMode {
        case liveEditable
        case readOnlyPreview
        case diskOnly
    }

    /// Classifies the mounted session before an assistant original edit. A busy
    /// or dirty editor is refused so an assistant commit can never be silently
    /// overwritten by a later manual save.
    private func editorCommitMode() async throws -> EditorCommitMode {
        if session.hasUncommittedChanges { throw PersonalFileActionError.busy }
        switch session.phase {
        case .loading, .insertingAttachment, .readingAttachments, .saving, .closing:
            throw PersonalFileActionError.busy
        case .ready:
            if session.commandReady, !session.readOnly { return .liveEditable }
            guard !(await session.hasLocalEditsToProtect()), !(await session.hasActivePenContact()) else {
                throw FloeError.validationFailed(IDELanguageRunText.t(
                    "编辑器有未保存的修改，请先保存或放弃后再让助手修改原件。",
                    "The editor has unsaved changes. Save or discard them before the assistant edits the original."))
            }
            return .readOnlyPreview
        case .idle, .failed:
            return .diskOnly
        }
    }

    private func originalDidCommit() async {
        guard !closed, let digest = try? FloeDigest.sha256Hex(ofFileAt: url) else { return }
        openedDigest = digest
        try? await contentService.library().markChanged(record.id)
        NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: record.id)
    }

    /// Read-only diff preview of visible-field original updates. Publishes the
    /// preview to the mounted editor and changes nothing on disk.
    @discardableResult
    func previewOriginalEdit(updates: [String: String], expectedRevision: String,
                             check: @escaping @MainActor () throws -> Void) async throws -> StudioOfficeEditPreview {
        try requireActiveOwner()
        try check()
        let mode = try await editorCommitMode()
        if mode == .liveEditable {
            let live = try await session.liveEngineStatus()
            guard live.sha256.lowercased() == expectedRevision.lowercased() else {
                throw OfficeDocumentError.revisionConflict
            }
        }
        let id = record.id, file = url
        let preview = try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard try FloeDigest.sha256Hex(ofFileAt: file).lowercased() == expectedRevision.lowercased() else {
                throw OfficeDocumentError.revisionConflict
            }
            return try StudioOfficeFieldDiff.make(projectID: id, file: file, updates: updates)
        }.value
        try requireActiveOwner()
        try check()
        pendingEditPreview = preview
        return preview
    }

    /// Commits visible-field updates to the original through the mounted
    /// editable engine when ready, or through the coordinated CAS transaction
    /// otherwise, then publishes the diff receipt and change notification.
    @discardableResult
    func applyOriginalEdit(updates: [String: String], expectedRevision: String,
                           batchID: String? = nil,
                           check: @escaping @MainActor () throws -> Void) async throws -> StudioOfficeEditReceipt {
        try requireActiveOwner()
        guard !editInProgress else { throw PersonalFileActionError.busy }
        editInProgress = true
        defer { editInProgress = false }
        let mode = try await editorCommitMode()
        try check()
        let receipt: StudioOfficeEditReceipt
        if mode == .liveEditable {
            let id = record.id, file = url
            let preview = try await Task.detached(priority: .userInitiated) {
                try StudioOfficeFieldDiff.make(projectID: id, file: file, updates: updates)
            }.value
            guard preview.baseRevision.lowercased() == expectedRevision.lowercased() else {
                throw OfficeDocumentError.revisionConflict
            }
            let result = try await session.applyStructuredFieldUpdates(
                updates, projectID: record.id, projectDirectory: directory,
                expectedSHA256: expectedRevision, batchID: batchID)
            // Bind undo to THIS exact batch, and only when its history commit
            // is actually durable and verified against the committed SHA.
            let indexed = StudioOfficeHistoryStore.latestActive(
                projectDirectory: directory, committedRevision: result.sha256)?.id == result.batchID
            let canUndo = result.canUndo && indexed
            historyIssue = canUndo ? nil : (result.historyIssue
                ?? StudioOfficeTransactionError.historyCommitPending.localizedDescription)
            receipt = StudioOfficeEditReceipt(
                projectID: record.id, action: "editOriginal",
                baseRevision: result.baseSHA256, revision: result.sha256,
                changes: preview.changes, undoBatchID: result.batchID,
                canUndo: canUndo,
                needsRecalculation: preview.needsRecalculation,
                verifiedFields: result.verifiedFields,
                openURL: "floe://work/" + record.id.uuidString.lowercased())
        } else {
            let id = record.id, root = directory, file = url
            let batch = (batchID ?? UUID().uuidString).lowercased()
            receipt = try await Task.detached(priority: .userInitiated) {
                try StudioOfficeOriginalTransaction.apply(
                    projectID: id, projectDirectory: root, originalURL: file,
                    updates: updates, expectedRevision: expectedRevision, batchID: batch) {
                    try Task.checkCancellation()
                }
            }.value
            historyIssue = nil
            openedDigest = receipt.revision
            if mode == .readOnlyPreview {
                do {
                    try await session.replaceWithExternalVersion(url: url, readOnly: true)
                } catch {
                    // The durable commit stands; `session.error` carries the
                    // recoverable reload failure on the editor surface.
                    session.recordOwnerStage("space.original.reloadFailed", ["domain": (error as NSError).domain])
                }
            }
        }
        try requireActiveOwner()
        openedDigest = receipt.revision
        pendingEditPreview = nil
        lastEditReceipt = receipt
        try await contentService.library().markChanged(record.id)
        NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: record.id)
        return receipt
    }

    /// Reverts an assistant original edit with an exact CAS guard. Uses the
    /// mounted engine's batch revert when armed, otherwise restores the
    /// journaled pre-edit snapshot through the coordinated transaction.
    @discardableResult
    func undoOriginalEdit(expectedRevision: String, batchID: String? = nil,
                          check: @escaping @MainActor () throws -> Void) async throws -> StudioOfficeEditReceipt {
        try requireActiveOwner()
        guard !editInProgress else { throw PersonalFileActionError.busy }
        editInProgress = true
        defer { editInProgress = false }
        let mode = try await editorCommitMode()
        try check()
        // Settle any interrupted undo write-ahead fence against the actual
        // original bytes before choosing live-engine revert vs. disk replay.
        let recoveryRoot = directory, recoveryFile = url
        let recovery = await Task.detached(priority: .userInitiated) {
            StudioOfficeHistoryStore.reconcile(projectDirectory: recoveryRoot, originalURL: recoveryFile)
        }.value
        if recovery.hasIssues { historyIssue = recovery.issues.first }
        try requireActiveOwner()
        try check()
        let requestedRecord: StudioOfficeHistoryRecord?
        if let batchID {
            requestedRecord = StudioOfficeHistoryStore.records(projectDirectory: directory).first { $0.id == batchID.lowercased() }
        } else {
            requestedRecord = StudioOfficeHistoryStore.latestActive(projectDirectory: directory, committedRevision: expectedRevision)
        }
        if let target = requestedRecord, target.undoneAt == nil {
            guard target.isUndoable, target.committedRevision.lowercased() == expectedRevision.lowercased() else {
                throw OfficeDocumentError.revisionConflict
            }
        }
        let receipt: StudioOfficeEditReceipt
        if mode == .liveEditable, let target = requestedRecord, target.undoneAt == nil,
           session.canRevertLastEngineBatch || session.engineBatchID == target.id
                || OfficeCommittedBatchJournal.shared.entry(batchID: target.id) != nil {
            let id = record.id, root = directory, file = url
            let changes = try await Task.detached(priority: .userInitiated) { () -> [StudioOfficeFieldChange] in
                let snapshot = try StudioOfficeHistoryStore.verifiedSnapshot(projectDirectory: root, record: target)
                let currentPage = try StudioOfficePage.inspect(file)
                guard currentPage.revision.lowercased() == expectedRevision.lowercased() else {
                    throw OfficeDocumentError.revisionConflict
                }
                return StudioOfficeFieldDiff.changes(from: currentPage, to: try StudioOfficePage.inspect(snapshot))
            }.value
            // Revert THIS exact batch only; the session refuses if its armed
            // batch is a different one, and finalizes the undo journal itself.
            guard await session.revertEngineBatch(batchID: target.id, expectedSHA256: expectedRevision) else {
                throw FloeError.validationFailed(session.error ?? IDELanguageRunText.t(
                    "未能撤销该修改，原件保持不变。",
                    "The edit could not be reverted; the original is unchanged."))
            }
            guard try FloeDigest.sha256Hex(ofFileAt: url).lowercased() == target.baseRevision.lowercased(),
                  StudioOfficeHistoryStore.records(projectDirectory: directory)
                    .first(where: { $0.id == target.id })?.undoneAt != nil else {
                throw StudioOfficeTransactionError.historyUndoPending
            }
            historyIssue = nil
            let nextUndo = StudioOfficeHistoryStore.latestActive(
                projectDirectory: directory, committedRevision: target.baseRevision)
            receipt = StudioOfficeEditReceipt(
                projectID: id, action: "undoOfficeEdit",
                baseRevision: expectedRevision.lowercased(), revision: target.baseRevision,
                changes: changes,
                undoBatchID: nextUndo?.id, canUndo: nextUndo != nil,
                needsRecalculation: target.fileExtension == "xlsx",
                verifiedFields: changes.count,
                openURL: "floe://work/" + id.uuidString.lowercased())
        } else {
            let id = record.id, root = directory, file = url
            receipt = try await Task.detached(priority: .userInitiated) {
                try StudioOfficeOriginalTransaction.undo(
                    projectID: id, projectDirectory: root, originalURL: file,
                    batchID: batchID, expectedRevision: expectedRevision) {
                    try Task.checkCancellation()
                }
            }.value
            historyIssue = nil
            openedDigest = receipt.revision
            if mode == .readOnlyPreview {
                do {
                    try await session.replaceWithExternalVersion(url: url, readOnly: true)
                } catch {
                    session.recordOwnerStage("space.original.reloadFailed", ["domain": (error as NSError).domain])
                }
            }
        }
        try requireActiveOwner()
        openedDigest = receipt.revision
        lastEditReceipt = receipt
        try await contentService.library().markChanged(record.id)
        NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: record.id)
        return receipt
    }

    /// Opening belongs to this document, not the lifetime of a SwiftUI task.
    /// A temporary cover can cancel its view task without cancelling the open.
    @discardableResult
    func start(environment: AppEnvironment) async -> Bool {
        guard !closed, closeTask == nil, Self.sessions[record.id] === self else { return false }
        mounted = true
        let root = directory, file = url
        let report = await Task.detached(priority: .userInitiated) {
            StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: file)
        }.value
        guard !closed, closeTask == nil, Self.sessions[record.id] === self else { return false }
        historyIssue = report.issues.first
        guard !started else { return true }
        started = true
        session.onCommitted = { [weak self] in
            Task { @MainActor [weak self] in await self?.originalDidCommit() }
        }
        let generation = ownershipGeneration
        let task = Task { @MainActor in
            await self.openOwned(environment: environment, generation: generation)
        }
        openTask = task
        await task.value
        openTask = nil
        // This appearance was accepted. A real close that cancelled it must
        // never be mistaken for a request to create another owner.
        return true
    }

    private func ownsOpen(_ generation: UUID) -> Bool {
        mounted && !closed && ownershipGeneration == generation && Self.sessions[record.id] === self
    }

    private func openOwned(environment: AppEnvironment, generation: UUID) async {
        session.recordOwnerStage("space.open.resolve.started")
        do {
            try Task.checkCancellation()
            let location = try await contentService.library().resolve(record.id)
            guard ownsOpen(generation) else { return }
            let original = try await contentService.originalFile(record.id)
            try Task.checkCancellation()
            guard ownsOpen(generation) else { return }
            guard location.url.standardizedFileURL == directory.standardizedFileURL,
                  original.standardizedFileURL == url.standardizedFileURL else { throw PersonalContentError.changedDocument }
            session.shedIdleLocalModelForOffice = { [weak environment] reason in
                await environment?.shedIdleLocalModelForOffice(reason: reason)
            }
            session.officeDeviceFontFacts = { [weak environment] in
                await environment?.officeDeviceFontFacts() ?? [:]
            }
            await session.open(url)
            guard ownsOpen(generation), !Task.isCancelled else { return }
            if session.error == nil { await session.requestEditing() }
        } catch {
            guard ownsOpen(generation) else { return }
            session.reportOpenFailure(error)
        }
    }

    /// Called by OfficeDocumentEditorView only after its real save/discard/keep
    /// decision. A failed original save never reaches this close callback.
    func close() async -> Bool {
        if closed { return true }
        if let closeTask { return await closeTask.value }
        mounted = false
        ownershipGeneration = UUID()
        openTask?.cancel()
        let task = Task { @MainActor in await self.closeOwnedSession() }
        closeTask = task
        let result = await task.value
        closeTask = nil
        return result
    }

    private func closeOwnedSession() async -> Bool {
        // The cancelled opener checks the generation after every suspension.
        // Drain it before releasing its session so it cannot mount a controller
        // after close or reopen an old copy behind a replacement owner.
        if let openTask { await openTask.value }
        await session.release()
        // A requested teardown may still be queued behind an engine operation.
        // Keep the owner/file-action barrier until a real idle close is observed.
        guard session.phase == .idle else { return false }
        do {
            let current = try await contentService.library().resolve(record.id)
            guard current.url.standardizedFileURL == directory.standardizedFileURL else { throw PersonalContentError.changedDocument }
            if try FloeDigest.sha256Hex(ofFileAt: url) != openedDigest {
                try await contentService.library().markChanged(record.id)
                NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: record.id)
            }
            closed = true; mounted = false
            if Self.sessions[record.id] === self { Self.sessions.removeValue(forKey: record.id) }
            return true
        } catch { session.error = error.localizedDescription; return false }
    }

    /// The factory resolves the same owned original again after a real close.
    /// It never substitutes a working/recovery copy or revives this instance.
    func replacement() async throws -> PersonalOfficeDocument {
        guard await close() else { throw PersonalFileActionError.closeFirst }
        let location = try await contentService.library().resolve(record.id)
        let original = try await contentService.originalFile(record.id)
        guard location.url.standardizedFileURL == directory.standardizedFileURL,
              original.standardizedFileURL == url.standardizedFileURL else {
            throw PersonalContentError.changedDocument
        }
        return try await Self.open(record: location.record, directory: location.url, url: original,
                                   contentService: contentService)
    }

    func unmount() async {
        mounted = false
        _ = await close()
    }
}

/// Composed inside PersonalContentEditor's existing navigation stack. The Office
/// host owns Back/save/exit; an outer unguarded Done button must not bypass it.
struct PersonalOfficeDocumentView: View {
    @ObservedObject var document: PersonalOfficeDocument
    let onClose: () -> Void
    let onAssistant: () -> Void
    let presentationIsActive: Bool
    let onRetryOpen: () -> Void
    var beforeClose: (@MainActor () async -> Bool)? = nil
    @EnvironmentObject private var environment: AppEnvironment
    @State private var visible = false

    var body: some View {
        OfficeDocumentEditorView(relativePath: "Original/" + document.url.lastPathComponent,
            session: document.session,
            documentRoot: document.directory,
            stableInkIdentity: .init(workspaceIdentity: "personal:" + document.record.id.uuidString,
                relativePath: "Original/" + document.url.lastPathComponent),
            onSaved: nil,
            onClose: {
                Task {
                    guard visible, await document.close(), visible else { return }
                    onClose()
                }
            },
            beforeDocumentLeave: beforeClose,
            inlineHeader: AnyView(HStack(spacing: 8) {
                Text(document.record.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Button(IDELanguageRunText.t("作品助手", "Work assistant"), systemImage: "sparkles", action: onAssistant)
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    .accessibilityIdentifier("space.editor.assistant")
            }),
            requestsEditingOnAppear: false,
            retryOpen: {
                // A retained working-copy recovery owns its own reopen. Only
                // the pre-mount idle outcome asks the original-file loader.
                if visible, presentationIsActive, document.session.phase == .idle { onRetryOpen() }
            })
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StudioOfficeEditReviewBar(document: document)
        }
        // Give the document its own group instead of propagating this virtual
        // identifier onto native editor controls and their readiness state.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("space.office.editor")
        .task {
            visible = true
            let retained = await document.start(environment: environment)
            if !retained, visible, presentationIsActive { onRetryOpen() }
        }
        .onChange(of: presentationIsActive) { _, active in
            if !active { visible = false; Task { await document.unmount() } }
        }
        .onDisappear {
            visible = false
            // The parent remains presented while an internal sheet/cover is
            // visible. Only a real departure closes this document owner.
            if !presentationIsActive { Task { await document.unmount() } }
        }
    }
}

/// Compact diff preview / undo bar for structured original edits on this exact
/// mounted document. Never covers the editor's own proposal review banner.
private struct StudioOfficeEditReviewBar: View {
    @ObservedObject var document: PersonalOfficeDocument
    @State private var undoing = false
    @State private var failure: String?

    var body: some View {
        if let preview = document.pendingEditPreview {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(preview.summary, systemImage: "doc.text.magnifyingglass")
                        .font(.callout.weight(.medium))
                    Spacer(minLength: 8)
                    Button(IDELanguageRunText.t("完成", "Done")) { document.clearPendingEditPreview() }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("office.original.diffDone")
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(preview.changes.prefix(50)) { change in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(change.section) · \(change.label)")
                                    .font(.caption).foregroundStyle(.secondary)
                                if !change.isNewCell, !change.before.isEmpty {
                                    Text(change.before).font(.callout).strikethrough()
                                        .foregroundStyle(.secondary).lineLimit(3)
                                }
                                Text(change.after.isEmpty ? IDELanguageRunText.t("（清空）", "(empty)") : change.after)
                                    .font(.callout).lineLimit(4)
                            }
                        }
                        if preview.changes.count > 50 {
                            Text(IDELanguageRunText.t("另有 \(preview.changes.count - 50) 处修改",
                                                      "+\(preview.changes.count - 50) more changes"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxHeight: 180)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .accessibilityIdentifier("office.original.diffPreview")
        } else if let receipt = document.lastEditReceipt {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Label(receipt.action == "undoOfficeEdit"
                          ? IDELanguageRunText.t("已撤销修改", "Edit reverted")
                          : IDELanguageRunText.t("已修改 \(receipt.changes.count) 个字段",
                                                 "Updated \(receipt.changes.count) field(s)"),
                          systemImage: receipt.action == "undoOfficeEdit" ? "arrow.uturn.backward" : "checkmark.circle")
                        .font(.callout)
                    Spacer(minLength: 8)
                    if receipt.canUndo {
                        Button(IDELanguageRunText.t("撤销", "Undo"), systemImage: "arrow.uturn.backward") {
                            Task { await undo(receipt) }
                        }
                        .disabled(undoing || document.editInProgress)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("office.original.undo")
                    }
                    Button(IDELanguageRunText.t("完成", "Done")) { document.dismissEditReceipt() }
                        .disabled(undoing || document.editInProgress)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("office.original.receiptDone")
                }
                if receipt.needsRecalculation {
                    Text(IDELanguageRunText.t("表格包含公式，打开表格后可在编辑器中重新计算。",
                                              "This workbook has formulas; recalculate in the editor to refresh cached results."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let issue = document.historyIssue {
                    recoveryRow(issue)
                } else if let failure {
                    Text(failure).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("office.original.undoError")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .accessibilityIdentifier("office.original.editReceipt")
        } else if let issue = document.historyIssue {
            recoveryRow(issue)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.bar)
        }
    }

    private func recoveryRow(_ issue: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            Text(issue).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(IDELanguageRunText.t("重试", "Retry")) {
                failure = nil
                Task { await document.recoverHistory() }
            }
            .disabled(undoing || document.editInProgress)
            .frame(minHeight: 44)
            .accessibilityIdentifier("office.original.historyRetry")
        }
        .accessibilityIdentifier("office.original.historyIssue")
    }

    private func undo(_ receipt: StudioOfficeEditReceipt) async {
        guard !undoing else { return }
        undoing = true
        failure = nil
        defer { undoing = false }
        do {
            _ = try await document.undoOriginalEdit(expectedRevision: receipt.revision, batchID: receipt.undoBatchID) {}
        } catch {
            failure = error.localizedDescription
        }
    }
}
#endif
