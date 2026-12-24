// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Observation
import Darwin
import FloeGISKit
import FloeHeavyEditorSupport

/// A receipt is local presentation metadata, never a capability for a model.
/// Only this project's GIS/Exports/<uuid> children are eligible.
nonisolated struct GISExportRecord: Codable, Identifiable, Sendable {
    let id: UUID
    let project: UUID
    let revision: UInt64
    let originalSHA256: String
    let receipt: HeavyEditorExportReceipt
    let created: Date

    private static let metadata = ".floe-export-v1.json"
    private static let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    private var key: String { id.uuidString.lowercased() }
    private static func token(_ project: UUID, _ id: UUID) -> String {
        "gis:\(project.uuidString.lowercased()):export:\(id.uuidString.lowercased())"
    }
    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count < 240 && !name.hasPrefix(".") &&
        !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
        !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    func belongsTo(revision: UInt64, digest: String) -> Bool {
        self.revision == revision && originalSHA256 == digest
    }
    private static func exports(_ root: URL, create: Bool) throws -> Int32 {
        guard root.isFileURL, root == root.resolvingSymlinksInPath() else { throw PersonalContentError.changedDocument }
        let base = Darwin.open(root.path, flags)
        guard base >= 0 else { throw PersonalContentError.changedDocument }
        defer { Darwin.close(base) }
        let gis = openat(base, "GIS", flags)
        guard gis >= 0 else { throw PersonalContentError.changedDocument }
        defer { Darwin.close(gis) }
        if create, mkdirat(gis, "Exports", 0o700) != 0, errno != EEXIST { throw POSIXError(.EIO) }
        let fd = openat(gis, "Exports", flags)
        if fd < 0 && (create || errno != ENOENT) { throw PersonalContentError.changedDocument }
        return fd
    }

    private static func write(_ data: Data, name: String, in folder: Int32) throws {
        let fd = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
    }

    private func folder(_ root: URL) -> URL {
        root.appendingPathComponent("GIS/Exports/" + key, isDirectory: true)
    }
    private func file(in root: URL) throws -> PersonalPreviewFile {
        guard Self.validName(receipt.name), receipt.byteCount > 0 else { throw PersonalContentError.changedDocument }
        let file = try PersonalPreviewFile(root: root, url: folder(root).appendingPathComponent(receipt.name),
                                           maximumBytes: receipt.byteCount)
        guard file.identity.size == receipt.byteCount else { throw PersonalContentError.changedDocument }
        return file
    }
    private static func read(_ root: URL, project: UUID, id: UUID) throws -> Self {
        let url = root.appendingPathComponent("GIS/Exports/" + id.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(metadata)
        let data = try PersonalPreviewFile(root: root, url: url, maximumBytes: 8192).data()
        let record = try JSONDecoder().decode(Self.self, from: data)
        guard record.id == id, record.project == project, record.receipt.fileID == token(project, id),
              record.originalSHA256.utf8.count == 64, record.originalSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              validName(record.receipt.name), record.receipt.byteCount > 0 else { throw PersonalContentError.changedDocument }
        return record
    }

    static func save(root: URL, project: UUID, revision: UInt64, digest: String,
                     artifact: HeavyEditorArtifact, original: PersonalPreviewFile) throws -> (Self, PersonalPreviewFile) {
        guard validName(artifact.name), !artifact.data.isEmpty else { throw HeavyEditorError.invalidDocument }
        let id = UUID(), receipt = try HeavyEditorExportReceipt(fileID: token(project, id), artifact: artifact)
        let record = Self(id: id, project: project, revision: revision, originalSHA256: digest, receipt: receipt, created: Date())
        try original.validate(); try Task.checkCancellation()
        let parent = try exports(root, create: true)
        defer { Darwin.close(parent) }
        guard mkdirat(parent, record.key, 0o700) == 0 else { throw POSIXError(.EIO) }
        let folder = openat(parent, record.key, flags)
        guard folder >= 0 else { throw PersonalContentError.changedDocument }
        defer { Darwin.close(folder) }
        do {
            try write(artifact.data, name: artifact.name, in: folder)
            let file = try record.file(in: root)
            try file.verifyHash(receipt.sha256)
            try original.validate(); try Task.checkCancellation()
            // The metadata is the commit marker. Interrupted folders never appear as successful exports.
            let data = try JSONEncoder().encode(record)
            try write(data, name: metadata, in: folder)
            let marker = try PersonalPreviewFile(root: root, url: record.folder(root).appendingPathComponent(metadata), maximumBytes: 8192)
            guard try marker.data() == data else { throw PersonalContentError.changedDocument }
            try file.validate(); try original.validate()
            return (record, file)
        } catch {
            unlinkat(folder, metadata, 0); unlinkat(folder, artifact.name, 0)
            unlinkat(parent, record.key, AT_REMOVEDIR)
            throw error
        }
    }

    /// A display/search hint only. Authorization always uses the entire receipt.
    var exportNumber: String { String(id.uuidString.prefix(8)) }

    func matches(_ query: String) -> Bool {
        if query.isEmpty { return true }
        return query.split(whereSeparator: { $0.isWhitespace }).allSatisfy { term in
            let word = String(term)
            if word.hasPrefix("#") { return ("#" + exportNumber).hasPrefix(word.uppercased()) }
            if word.first?.lowercased() == "r", let number = UInt64(word.dropFirst()) { return revision == number }
            return receipt.name.localizedCaseInsensitiveContains(word)
                || exportNumber.caseInsensitiveCompare(word) == .orderedSame
        }
    }

    nonisolated struct Cursor: Comparable, Sendable {
        let created: Date
        let id: UUID

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.created == rhs.created ? lhs.id.uuidString < rhs.id.uuidString : lhs.created < rhs.created
        }
    }
    var cursor: Cursor { Cursor(created: created, id: id) }

    // A moving offset can repeat or omit rows when another export arrives.
    // Reopen the receipts for every page and verify only matching payloads.
    static func history(root: URL, project: UUID, query: String = "", after cursor: Cursor? = nil) throws
        -> (items: [Self], next: Cursor?, incomplete: Bool) {
        try Task.checkCancellation()
        let fd = try exports(root, create: false)
        if fd < 0 { return ([], nil, false) }
        guard let stream = fdopendir(fd) else { Darwin.close(fd); throw POSIXError(.EIO) }
        defer { closedir(stream) }
        var candidates = [Self](), skipped = false, inspected = 0
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw POSIXError(.EIO) }
                break
            }
            inspected += 1
            if inspected > 1024 { skipped = true; break }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            guard let id = UUID(uuidString: name), id.uuidString.lowercased() == name else { continue }
            guard let item = try? read(root, project: project, id: id) else { skipped = true; continue }
            if let cursor, item.cursor >= cursor { continue }
            if item.matches(query) { candidates.append(item) }
        }

        let limit = 256 * 1024 * 1024
        var items = [Self](), budget = limit, last: Cursor?
        for item in candidates.sorted(by: { $0.cursor > $1.cursor }) {
            try Task.checkCancellation()
            let bytes = item.receipt.byteCount
            guard bytes <= limit else { skipped = true; continue }
            // Leave the first item that didn't fit for the next read. Corrupt
            // payloads also consume budget, so the cursor must advance past them.
            if items.count == 64 || bytes > budget { return (items, last, skipped) }
            last = item.cursor
            do {
                let file = try item.file(in: root)
                budget -= bytes
                try file.verifyHash(item.receipt.sha256)
                items.append(item)
            } catch { skipped = true }
        }
        try Task.checkCancellation()
        return (items, nil, skipped)
    }

    func sameExport(as other: Self) -> Bool {
        project == other.project && cursor == other.cursor && belongsTo(revision: other.revision, digest: other.originalSHA256)
            && receipt.name == other.receipt.name && receipt.byteCount == other.receipt.byteCount
            && receipt.fileID == other.receipt.fileID && receipt.sha256 == other.receipt.sha256
    }

    /// Never hand a mutable project path to a share extension.
    func copyForShare(root: URL, project: UUID, to destination: URL) throws {
        try Task.checkCancellation()
        guard try sameExport(as: Self.read(root, project: project, id: id)) else {
            throw PersonalContentError.changedDocument
        }
        let file = try file(in: root)
        guard try file.copy(to: destination, checkCancellation: { try Task.checkCancellation() }) == receipt.sha256,
              try sameExport(as: Self.read(root, project: project, id: id)) else {
            throw PersonalContentError.changedDocument
        }
        try Task.checkCancellation()
    }
}

/// UI and tools hold this one durable Space original. Preview never opens it.
@MainActor @Observable final class GISProjectSession {
    private static var sessions: [UUID: GISProjectSession] = [:]
    private static var opening: [UUID: Task<GISProjectSession, Error>] = [:]
    let id: UUID
    let directory: URL
    let controller: HeavyEditorController
    private var sourceFile: PersonalPreviewFile
    private var sourceRevision: UInt64
    private var sourceSHA256: String
    // Valid only while checking a verified external replacement against the
    // still-live camera. Never use this file to authorize edits or exports.
    private var replacementProbe: PersonalPreviewFile?
    private(set) var isClosed = false
    private(set) var isRefreshing = false
    private var presentationID: UUID?
    private var modelUses = Set<UUID>()
    private var exported: [String: (url: URL, receipt: HeavyEditorExportReceipt)] = [:]
    private(set) var listingError: String?
    private(set) var exportHistory = [GISExportRecord]()
    private(set) var incompleteHistory = false

    private(set) var historyQuery = ""
    private(set) var loadingHistory = false
    private(set) var historyFailed = false
    private var historyCursor: GISExportRecord.Cursor?
    var hasMoreHistory: Bool { historyCursor != nil }
    @ObservationIgnored private var historyRequest = UUID()

    // Do not enumerate or re-authorize old exports on model-only opens.
    func loadExportHistory(query: String = "", more: Bool = false) async {
        guard !isClosed, !Task.isCancelled else { return }
        if more && (loadingHistory || query != historyQuery || !hasMoreHistory) { return }
        let root = directory, project = id, request = UUID()
        let cursor = more ? historyCursor : nil
        historyRequest = request
        loadingHistory = true
        historyFailed = false
        if query != historyQuery {
            historyQuery = query
            exportHistory = []
            historyCursor = nil
            incompleteHistory = false
        }
        let existing = Set(exportHistory.map(\.id))
        defer { if request == historyRequest { loadingHistory = false } }
        do {
            let history = try await personalPreviewOffMain {
                try GISExportRecord.history(root: root, project: project, query: query, after: cursor)
            }
            guard request == historyRequest, !isClosed else { return }
            try await requireOriginal()
            guard request == historyRequest, !isClosed, !Task.isCancelled else { return }
            // A new export may have completed while hashing this page.
            let kept = more ? exportHistory : exportHistory.filter { !existing.contains($0.id) }
            let loaded = Set(kept.map(\.id))
            exportHistory = (kept + history.items.filter { !loaded.contains($0.id) }).sorted { $0.cursor > $1.cursor }
            historyCursor = history.next
            incompleteHistory = (more && incompleteHistory) || history.incomplete
        } catch {
            if request == historyRequest && !Task.isCancelled && !isClosed { historyFailed = true }
        }
    }

    private func includeExport(_ item: GISExportRecord) {
        guard item.project == id, item.matches(historyQuery) else { return }
        exportHistory.removeAll { $0.id == item.id }
        let index = exportHistory.firstIndex { $0.cursor < item.cursor } ?? exportHistory.endIndex
        exportHistory.insert(item, at: index)
    }

    func isCurrent(_ item: GISExportRecord) -> Bool {
        !isClosed && !isRefreshing && item.project == id && controller.document.revision == sourceRevision &&
        item.belongsTo(revision: sourceRevision, digest: sourceSHA256)
    }

    func share(_ item: GISExportRecord) async throws -> PersonalShareArtifact {
        let project = id, root = directory
        guard !isClosed, exportHistory.contains(where: { $0.sameExport(as: item) }), item.project == project else {
            throw PersonalContentError.changedDocument
        }
        try await requireOriginal()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent(item.receipt.name)
        do {
            try await personalPreviewOffMain { try item.copyForShare(root: root, project: project, to: url) }
            try await requireOriginal()
            guard !isClosed, exportHistory.contains(where: { $0.sameExport(as: item) }) else {
                throw PersonalContentError.changedDocument
            }
            return PersonalShareArtifact(url: url, directory: folder)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private init(id: UUID, directory: URL, controller: HeavyEditorController, saved: GISProjectSavedSnapshot) {
        self.id = id; self.directory = directory; self.controller = controller
        sourceFile = saved.file; sourceRevision = saved.document.revision; sourceSHA256 = saved.sha256
    }
    static func open(id: UUID, directory: URL) async throws -> GISProjectSession {
        let root = directory.standardizedFileURL
        guard root == root.resolvingSymlinksInPath() else { throw PersonalContentError.changedDocument }
        if let value = sessions[id], !value.isClosed {
            guard value.directory == root else { throw PersonalContentError.changedDocument }
            try await value.requireOriginal(); return value
        }
        if let pending = opening[id] {
            let value = try await pending.value
            guard value.directory == root else { throw PersonalContentError.changedDocument }
            return value
        }
        let pending = Task { @MainActor in
            // Existence and identity are mandatory. describe/query never create originals.
            let saved = try await personalPreviewOffMain { try GISProjectOriginal.read(id: id, directory: root) }
            let owner = GISProjectSessionHooks()
            let hooks = HeavyEditorHostHooks(authorize: { request in
                guard let session = await owner.session else { throw PersonalContentError.changedDocument }
                try await session.authorize(request)
            }, didSave: { document in
                guard let session = await owner.session else { return }
                await session.saved(document)
            }, export: { projectID, artifact in
                guard let session = await owner.session else { throw PersonalContentError.changedDocument }
                return try await session.export(projectID: projectID, artifact: artifact)
            })
            let controller = try await GISWorkbench.open(directory: GISProjectOriginal.root(in: root), documentID: id, owner: .space(id), hooks: hooks)
            guard controller.document == saved.document else { throw HeavyEditorError.revisionConflict }
            try saved.validate()
            let session = GISProjectSession(id: id, directory: root, controller: controller, saved: saved)
            await owner.attach(session)
            try await session.requireOriginal()
            try await controller.waitUntilReady()
            return session
        }
        opening[id] = pending
        defer { opening[id] = nil }
        let result = try await pending.value
        sessions[id] = result
        return result
    }
    private func location() async throws -> (record: PersonalContentRecord, url: URL) {
        guard !isClosed else { throw PersonalContentError.changedDocument }
        try PersonalLibraryFileActions.requireAvailable(id)
        let value = try await PersonalContentService.shared.library().resolve(id)
        guard value.record.kind == .geography, value.url.standardizedFileURL == directory,
              !value.record.needsRecovery else { throw PersonalContentError.changedDocument }
        try PersonalLibraryFileActions.requireAvailable(id)
        return value
    }
    func requireOriginal() async throws {
        _ = try await location()
        guard sourceRevision == controller.document.revision else { throw HeavyEditorError.revisionConflict }
        // This is a live O_NOFOLLOW/fstat identity check, not a cached success.
        // Atomic replacement or an in-place change invalidates the saved SHA
        // pin, without decoding/re-hashing raster samples for every UI tap.
        try sourceFile.validate()
        _ = try await location(); try sourceFile.validate(); try Task.checkCancellation()
    }
    private func authorize(_ request: HeavyEditorAccessRequest) async throws {
        guard request.documentID == id, request.owner == .space(id), request.revision == controller.document.revision else { throw HeavyEditorError.wrongDocument }
        if isRefreshing {
            guard request.access == .read, request.command == "document.presentation" else { throw PersonalFileActionError.busy }
            if let probe = replacementProbe {
                _ = try await location()
                guard isRefreshing, replacementProbe?.identity == probe.identity,
                      sourceRevision == request.revision, controller.document.revision == request.revision else {
                    throw HeavyEditorError.revisionConflict
                }
                try probe.validate()
                try Task.checkCancellation()
                return
            }
        }
        try await requireOriginal()
    }
    private func saved(_ document: HeavyEditorDocument) async {
        do {
            try await refreshSourcePin(document)
        } catch {
            // The commit already reached Document.json, but this controller can
            // no longer be paired with the file identity on disk. Evict this
            // mount so closing succeeds and the next open reads the durable
            // original instead of failing on a stale in-memory pin forever.
            await retireChangedOriginal(message: IDELanguageRunText.t(
                "地图已写入，但磁盘文件已被其他操作更新。请重新打开以载入最新版本。",
                "The map was written, but the file changed on disk. Reopen it to load the latest version."))
            return
        }
        do {
            try await requireOriginal()
            try await PersonalContentService.shared.library().markChanged(id, title: document.title)
            listingError = nil
            NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: id)
        } catch {
            listingError = IDELanguageRunText.t("地图已保存，文件列表暂未更新。请稍后刷新。", "The map was saved; refresh the file list shortly.")
        }
    }
    private func retireChangedOriginal(message: String) async {
        isClosed = true; presentationID = nil; controller.cancel()
        if Self.sessions[id] === self { Self.sessions[id] = nil }
        await controller.endPresentation()
        listingError = message
        NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: id)
    }
    private func refreshSourcePin(_ document: HeavyEditorDocument) async throws {
        let projectID = id, root = directory
        let saved = try await personalPreviewOffMain { try GISProjectOriginal.read(id: projectID, directory: root) }
        guard saved.document == document else { throw HeavyEditorError.revisionConflict }
        try saved.validate()
        sourceFile = saved.file; sourceRevision = document.revision; sourceSHA256 = saved.sha256
    }
    private func export(projectID: UUID, artifact: HeavyEditorArtifact) async throws -> HeavyEditorExportReceipt {
        guard projectID == id else { throw HeavyEditorError.wrongDocument }
        try await requireOriginal(); try Task.checkCancellation()
        let root = directory, revision = sourceRevision, digest = sourceSHA256, pin = sourceFile
        let (item, file) = try await personalPreviewOffMain {
            try GISExportRecord.save(root: root, project: projectID, revision: revision, digest: digest,
                                     artifact: artifact, original: pin)
        }
        try await requireOriginal(); try file.validate()
        guard isCurrent(item) else { throw HeavyEditorError.revisionConflict }
        exported[item.receipt.fileID] = (file.url, item.receipt)
        includeExport(item)
        return item.receipt
    }
    func exportFile(_ receipt: HeavyEditorExportReceipt) throws -> URL {
        guard let value = exported[receipt.fileID], value.receipt.sha256 == receipt.sha256,
              value.receipt.byteCount == receipt.byteCount, value.receipt.name == receipt.name else { throw PersonalContentError.missingDocument }
        let file = try PersonalPreviewFile(root: directory, url: value.url, maximumBytes: max(1, receipt.byteCount))
        guard file.identity.size == receipt.byteCount else { throw PersonalContentError.changedDocument }
        try file.verifyHash(receipt.sha256); return value.url
    }
    func originalSHA256() throws -> String {
        guard sourceRevision == controller.document.revision else { throw HeavyEditorError.revisionConflict }
        try sourceFile.validate(); return sourceSHA256
    }
    func retainModelUse() throws -> UUID {
        guard !isClosed else { throw PersonalContentError.changedDocument }
        guard !isRefreshing else { throw PersonalFileActionError.busy }
        let token = UUID(); modelUses.insert(token); return token
    }
    /// Single-command describe runs outside the controller's operation queue.
    /// Wait for a presentation refresh or another command to settle instead of
    /// failing the schema read as "editor not ready", but keep the wait bounded
    /// and never adopt work for a closed/replaced original.
    func retainModelUseWhenSettled(timeout: Duration = .seconds(8)) async throws -> UUID {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            guard !isClosed else { throw PersonalContentError.changedDocument }
            try Task.checkCancellation()
            if !isRefreshing, !controller.isWorking {
                let token = UUID(); modelUses.insert(token); return token
            }
            guard ContinuousClock.now < deadline else { throw HeavyEditorError.unavailable }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    func releaseModelUse(_ token: UUID) { modelUses.remove(token); closeIfUnused() }
    func beginPresentation() throws -> UUID {
        guard !isClosed else { throw PersonalContentError.changedDocument }
        guard presentationID == nil, !isRefreshing else { throw PersonalFileActionError.busy }
        let id = UUID()
        presentationID = id
        return id
    }
    private func closeIfUnused() {
        guard !isClosed, !isRefreshing, presentationID == nil, modelUses.isEmpty, !controller.isWorking else { return }
        isClosed = true; controller.cancel()
        if Self.sessions[id] === self { Self.sessions[id] = nil }
    }
    func refresh(_ owner: UUID) async throws {
        guard presentationID == owner else { throw CancellationError() }
        guard !isClosed else { throw PersonalContentError.changedDocument }
        guard !isRefreshing, !controller.isWorking, modelUses.isEmpty else { throw PersonalFileActionError.busy }
        isRefreshing = true
        defer { isRefreshing = false; closeIfUnused() }
        var beganReload = false
        do {
            _ = try await location()
            let projectID = id, root = directory
            let saved = try await personalPreviewOffMain { try GISProjectOriginal.read(id: projectID, directory: root) }
            _ = try await location(); try saved.validate()
            guard presentationID == owner else { throw CancellationError() }
            // reload() assigns its new document before invoking our normal
            // presentation authorization. Bind only this verified same-ID,
            // same-location snapshot first; all other operations stay fenced.
            let unchanged = controller.document == saved.document
            if !unchanged {
                guard saved.document.revision > sourceRevision, sourceRevision == controller.document.revision,
                      controller.isReady else { throw HeavyEditorError.revisionConflict }
                // A camera gesture need not have reached the native snapshot
                // yet. Read the old live page before replacing its document.
                replacementProbe = saved.file
                defer { replacementProbe = nil }
                try await controller.refreshPresentation()
                guard presentationID == owner, !controller.isWorking, modelUses.isEmpty,
                      presentationViewMatchesSaved() else { throw HeavyEditorError.revisionConflict }
                try saved.validate()
            }
            sourceFile = saved.file; sourceRevision = saved.document.revision; sourceSHA256 = saved.sha256
            // Our own commits echo .floeStudioDocumentDidChange back into the
            // open editor. When the live controller already holds this exact
            // document, reloading the WKWebView would rebuild the map for no
            // reason and interrupt the user's current interaction.
            if !unchanged {
                beganReload = true
                try await controller.reload()
                guard controller.document == saved.document else { throw HeavyEditorError.revisionConflict }
            }
            try await requireOriginal(); try saved.validate()
            listingError = nil
        } catch {
            guard presentationID == owner else { throw CancellationError() }
            // Failure before switching the Web page must retain local gestures.
            if !beganReload {
                listingError = IDELanguageRunText.t(
                    "地图已在其他地方更新，当前视图已保留。", "The map changed elsewhere. Your current view was kept.")
                throw error
            }
            // A racing commit or failed reload may have changed the controller.
            // Never leave that controller paired with another revision's pin.
            // Its immutable disk original remains untouched; next open creates
            // a fresh session, and this surface can still close without saving.
            await retireChangedOriginal(message: IDELanguageRunText.t(
                "地图已改变，请关闭后重新打开。", "The map changed. Close and reopen it."))
            throw error
        }
    }
    /// The current live camera as the same presentation projection the native
    /// view reads. Only an actual center/zoom change needs a view-committing
    /// document.save on close; content commits already refreshed the source pin.
    private func presentationViewMatchesSaved() -> Bool {
        let content = controller.document.content
        let current = controller.presentation["view"], saved = (content["data"] == .null ? content : content["data"])["view"]
        let center = current["center"].array.compactMap(\.number), savedCenter = saved["center"].array.compactMap(\.number)
        guard center.count == 2, center.allSatisfy(\.isFinite) else { return false }
        let zoom = current["zoom"].number ?? 2, savedZoom = saved["zoom"].number ?? 2
        let base = savedCenter.count == 2 ? savedCenter : [0, 20]
        return abs(center[0] - base[0]) < 1e-9 && abs(center[1] - base[1]) < 1e-9 && abs(zoom - savedZoom) < 1e-9
    }
    func flushForClose(_ owner: UUID) async -> Bool {
        if isClosed { return true }
        guard presentationID == owner, !isRefreshing, !controller.isWorking, modelUses.isEmpty else { return false }
        do {
            // refreshPresentation itself requests access to the pinned file.
            // Handle a stale identity at that boundary too, before any save.
            do {
                try await controller.refreshPresentation()
                try await requireOriginal()
            } catch PersonalContentPreviewError.sourceChanged {
                try await refresh(owner)
                try await controller.refreshPresentation()
                try await requireOriginal()
            }
            guard presentationID == owner, !isRefreshing, !controller.isWorking, modelUses.isEmpty,
                  controller.isReady, controller.document.revision == sourceRevision else { return false }
            if !presentationViewMatchesSaved() {
                try await controller.save()
                try await requireOriginal()
            }
            guard presentationID == owner, !controller.isWorking, modelUses.isEmpty else { return false }
            await presentationEnded(owner)
            return true
        } catch {
            if presentationID == owner {
                if case HeavyEditorError.revisionConflict = error {
                    listingError = IDELanguageRunText.t(
                        "地图已在其他地方更新，当前修改未覆盖原文件。请关闭后重新打开。",
                        "The map was updated elsewhere. Your changes did not overwrite the original; close and reopen it.")
                } else {
                    listingError = error.localizedDescription
                }
            }
            return false
        }
    }
    /// Dismissal does not stop a service-owned model edit. Its use lease still
    /// prevents moving/deleting this original until the actual invocation ends.
    func presentationEnded(_ owner: UUID) async {
        guard presentationID == owner else { return }
        presentationID = nil
        await controller.endPresentation()
        closeIfUnused()
    }
    /// Explicit Continue from the native leave decision only. Every model edit
    /// commits through the existing controller/host hook; this is not a flush
    /// receipt and does not release or transfer that model's original lease.
    func endPresentationKeepingModelWork(_ owner: UUID) async -> Bool {
        guard presentationID == owner, !isClosed, !isRefreshing, !modelUses.isEmpty else { return false }
        do {
            try await requireOriginal()
            guard presentationID == owner, !isClosed, !isRefreshing, !modelUses.isEmpty else { return false }
            await presentationEnded(owner)
            return true
        } catch {
            if presentationID == owner { listingError = error.localizedDescription }
            return false
        }
    }
    static func prepareForFileAction(id: UUID, directory: URL) async throws {
        guard opening[id] == nil else { throw PersonalFileActionError.busy }
        guard let value = sessions[id], !value.isClosed else { return }
        guard value.directory == directory.standardizedFileURL, !value.isRefreshing, !value.controller.isWorking, value.modelUses.isEmpty else { throw PersonalFileActionError.busy }
        await value.controller.endPresentation(); value.controller.cancel(); value.isClosed = true
        sessions[id] = nil
    }
}

/// Hooks do not retain a view or a ToolContext from whichever window opened first.
private actor GISProjectSessionHooks {
    weak var session: GISProjectSession?
    func attach(_ session: GISProjectSession) { self.session = session }
}
#endif
