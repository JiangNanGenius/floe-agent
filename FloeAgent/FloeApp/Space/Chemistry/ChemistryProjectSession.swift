// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Observation
import FloeChemistryCore
import FloeChemistryEngine
import FloeChemistryUI
import FloeTools

enum ChemistryHostFactory {
    static func storeDirectory(in directory: URL) -> URL { directory.appendingPathComponent("Chemistry", isDirectory: true) }
    static func create(id: UUID, title: String, directory: URL) async throws {
        let store = try ChemistryProjectStore(root: storeDirectory(in: directory))
        // The PersonalContentLibrary writer owns this new original. Using
        // service.create would create a second, unrelated project identity.
        _ = try await store.save(ChemistryProject(id: id, title: title), expectedRevision: 0)
    }
    static func verifiedStore(id: UUID, directory: URL) async throws -> ChemistryProjectStore {
        let folder = storeDirectory(in: directory)
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true,
              folder.resolvingSymlinksInPath().path.hasPrefix(directory.resolvingSymlinksInPath().path + "/") else {
            throw PersonalContentError.invalidProject
        }
        let store = try ChemistryProjectStore(root: folder)
        guard try await store.load(id).id == id else { throw PersonalContentError.invalidProject }
        return store
    }
}

/// A native purge may inspect only the already-confirmed, still-fenced
/// original. It never changes the library's active-only resolver or a model's
/// grants, and an inherited callback loses this authority when the scope ends.
@MainActor private final class ChemistryLibraryPurgeAccess {
    let record: PersonalContentRecord
    let directory: URL
    let library: PersonalContentLibrary
    let plan: PersonalPermanentDeletePlan
    private var directoryIdentity: String?
    private var valid = true
    init(record: PersonalContentRecord, directory: URL, library: PersonalContentLibrary, plan: PersonalPermanentDeletePlan) {
        self.record = record; self.directory = directory; self.library = library; self.plan = plan
    }
    func invalidate() { valid = false }
    func prepare() async throws {
        try PersonalLibraryFileActions.requireHeldFileAction(record.id)
        guard plan.requiresPreparation, plan.members.contains(record) else { throw PersonalFileActionError.changed }
        let fresh = try await library.permanentDeletionProposals([plan.entry])
        guard fresh.count == 1, try fresh[0].includingBiology(plan.biologySources) == plan else {
            throw PersonalFileActionError.changed
        }
        let root = await library.root
        directoryIdentity = try PersonalLibraryPurgeIO.resourceIdentity(root: root, path: record.relativePath)
        _ = try await resolve()
    }
    func resolve() async throws -> (record: PersonalContentRecord, url: URL) {
        try PersonalLibraryFileActions.requireHeldFileAction(record.id)
        guard valid, let directoryIdentity else { throw PersonalFileActionError.changed }
        let entries = try await library.recentlyDeleted()
        guard entries.contains(plan.entry),
              let current = try await library.records(includingDeleted: true).first(where: { $0.id == record.id }),
              current.kind == .chemistry, current.deletedAt != nil,
              current.relativePath == record.relativePath, current.modifiedAt == record.modifiedAt else {
            throw PersonalFileActionError.changed
        }
        let root = await library.root
        let url = try await library.confined(root.appendingPathComponent(current.relativePath, isDirectory: true))
        guard valid, ChemistryWorkerFiles.canonical(url).path == ChemistryWorkerFiles.canonical(directory).path,
              try PersonalLibraryPurgeIO.resourceIdentity(root: root, path: current.relativePath) == directoryIdentity else {
            throw PersonalFileActionError.changed
        }
        try PersonalLibraryFileActions.requireHeldFileAction(record.id)
        return (current, url)
    }
}

private enum ChemistryLibraryPurgeScope {
    @TaskLocal static var access: ChemistryLibraryPurgeAccess?
}

/// A single service owns the calculation tasks for this original. Opening
/// Notes or an assistant must not construct a second service and mislabel
/// this service's live calculations as interrupted.
@MainActor @Observable final class ChemistryProjectSession {
    private static var sessions: [UUID: ChemistryProjectSession] = [:]
    private static var opening: [UUID: Task<ChemistryProjectSession, Error>] = [:]
    let projectID: UUID
    let root: URL
    let service: ChemistryService
    let editor: ChemistryEditorState
    @ObservationIgnored weak var environment: AppEnvironment?
    var diagnostic: String?
    /// Transient, informative lifecycle feedback for the native surface
    /// (calculation completed / stopped). Distinct from `diagnostic`, which
    /// reports errors that block an operation.
    var notice: String?
    @ObservationIgnored private var seenRunStatuses: [UUID: ChemistryRunStatus] = [:]
    private(set) var closing = false
    private var owners: [UUID: ChemistryHostRunOwner] = [:]

    private init(id: UUID, root: URL, service: ChemistryService, environment: AppEnvironment) throws {
        projectID = id; self.root = root; self.service = service; self.environment = environment
        editor = ChemistryEditorState(service: service, projectID: id)
        let file = root.appendingPathComponent("ChemistryHostRuns.json")
        if FileManager.default.fileExists(atPath: file.path) {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  (values.fileSize ?? Int.max) <= 4 * 1_024 * 1_024 else { throw PersonalContentError.invalidProject }
            owners = try JSONDecoder().decode([UUID: ChemistryHostRunOwner].self, from: Data(contentsOf: file))
        }
    }
    static func open(id: UUID, directory: URL, environment: AppEnvironment,
                     additionalBackends: [any ChemistryBackend] = []) async throws -> ChemistryProjectSession {
        try PersonalLibraryFileActions.requireAvailable(id)
        return try await openVerified(id: id, directory: directory, environment: environment, additionalBackends: additionalBackends)
    }
    /// Called only after the file-action barrier has excluded editors/tools.
    /// The existing job reconciler examines persisted workers before tombstoning.
    static func prepareForLibraryDeletion(record: PersonalContentRecord, directory: URL, environment: AppEnvironment,
        permanentPlan: PersonalPermanentDeletePlan? = nil) async throws {
        if let permanentPlan {
            let access = ChemistryLibraryPurgeAccess(record: record, directory: directory,
                library: try await PersonalContentService.shared.library(), plan: permanentPlan)
            defer { access.invalidate() }
            try await access.prepare()
            try await ChemistryLibraryPurgeScope.$access.withValue(access) {
                _ = try await openVerified(id: record.id, directory: directory, environment: environment, additionalBackends: [])
                try await prepareForDeletion(id: record.id)
            }
        } else {
            _ = try await openVerified(id: record.id, directory: directory, environment: environment, additionalBackends: [])
            try await prepareForDeletion(id: record.id)
        }
    }
    static func resolveLibraryOriginal(id: UUID, directory: URL) async throws -> (record: PersonalContentRecord, url: URL) {
        if let access = ChemistryLibraryPurgeScope.access {
            guard access.record.id == id,
                  ChemistryWorkerFiles.canonical(access.directory).path == ChemistryWorkerFiles.canonical(directory).path else {
                throw PersonalContentError.changedDocument
            }
            return try await access.resolve()
        }
        return try await PersonalContentService.shared.library().resolve(id)
    }
    private static func openVerified(id: UUID, directory: URL, environment: AppEnvironment,
                                     additionalBackends: [any ChemistryBackend]) async throws -> ChemistryProjectSession {
        if let value = sessions[id] {
            guard value.root.standardizedFileURL == directory.standardizedFileURL,
                  value.environment === environment, !value.closing else { throw PersonalContentError.changedDocument }
            return value
        }
        if let pending = opening[id] {
            let value = try await pending.value
            guard value.root.standardizedFileURL == directory.standardizedFileURL,
                  value.environment === environment else { throw PersonalContentError.changedDocument }
            return value
        }
        let pending = Task { @MainActor in
            let location = try await resolveLibraryOriginal(id: id, directory: directory)
            guard location.record.kind == .chemistry, location.url.standardizedFileURL == directory.standardizedFileURL else {
                throw PersonalContentError.changedDocument
            }
            let store = try await ChemistryHostFactory.verifiedStore(id: id, directory: directory)
            var backends: [any ChemistryBackend] = [NativeChemistryBackend()]
            backends.append(contentsOf: additionalBackends)
            let service = try ChemistryService(store: store, backends: backends) { access in
                // This is the native UI's existing personal-original ownership
                // boundary, not an imported task grant. Agent calls additionally
                // pass StudioCoordinator.location on their real ToolContext.
                guard access.projectID == id, access.action != .create else {
                    throw ChemistryError.unavailable("This service is bound to one existing personal chemistry original.")
                }
                let current = try await resolveLibraryOriginal(id: id, directory: directory)
                guard current.record.kind == .chemistry, current.url.standardizedFileURL == directory.standardizedFileURL else {
                    throw PersonalContentError.changedDocument
                }
            }
            let session = try ChemistryProjectSession(id: id, root: directory, service: service, environment: environment)
            environment.chemistryEnvironmentJobs.installEditorHooks(session)
            await session.editor.refresh()
            guard session.editor.project?.id == id else { throw PersonalContentError.invalidProject }
            await session.reconcileLibraryTitle(location.record)
            sessions[id] = session
            return session
        }
        opening[id] = pending
        defer { opening[id] = nil }
        return try await pending.value
    }
    func refreshFromHost() async {
        if !editor.hasPendingEdits {
            if let location = try? await Self.resolveLibraryOriginal(id: projectID, directory: root) {
                await reconcileLibraryTitle(location.record)
            } else {
                await editor.refresh()
            }
        }
        await refreshCalculationNotice()
    }
    /// Space/Files renames the Library wrapper; keep the native project's
    /// saved title identical so reopening, navigation and exports never show
    /// a stale title. Uses the store's CAS and re-resolves the wrapper first.
    private func reconcileLibraryTitle(_ record: PersonalContentRecord) async {
        let title = record.title
        guard record.id == projectID, record.kind == .chemistry,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.utf8.count <= 4096 else { return }
        for _ in 0..<2 {
            guard let current = try? await service.store.load(projectID) else { return }
            guard current.title != title else {
                // Assistant edits advance the original's revision without changing
                // its title. Refresh the visible objects and baseline text together
                // before locating a new object or accepting another local edit.
                if !editor.hasPendingEdits,
                   editor.project?.revision != current.revision || editor.project?.title != title {
                    await editor.refresh()
                }
                return
            }
            guard let fresh = try? await Self.resolveLibraryOriginal(id: projectID, directory: root),
                  fresh.record.title == title else { return }
            var next = current; next.title = title
            do {
                _ = try await service.store.save(next, expectedRevision: current.revision)
                await editor.refresh()
                NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: projectID)
                return
            } catch let error as ChemistryError {
                guard case .conflict = error else { return }
            } catch { return }
        }
    }
    /// Native rename keeps the CAS-protected original and its Library wrapper
    /// on the same title. Space/Files uses the same 160-character limit.
    func rename(title: String) async throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 160, trimmed.utf8.count <= 4096 else {
            throw PersonalContentError.invalidName
        }
        let location = try await Self.resolveLibraryOriginal(id: projectID, directory: root)
        guard location.record.kind == .chemistry else { throw PersonalContentError.changedDocument }
        for _ in 0..<4 {
            try Task.checkCancellation()
            let current = try await service.store.load(projectID)
            if current.title == trimmed { break }
            var next = current; next.title = trimmed
            do {
                _ = try await service.store.save(next, expectedRevision: current.revision)
                break
            } catch let error as ChemistryError {
                guard case .conflict = error else { throw error }
            }
        }
        let saved = try await service.store.load(projectID)
        guard saved.title == trimmed else { throw PersonalContentError.changedDocument }
        try await PersonalContentService.shared.library().markChanged(projectID, title: trimmed)
        await refreshFromHost()
        NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: projectID)
    }
    /// Selects an actual saved object so returning from the assistant or
    /// reference search shows the exact object that was read or edited.
    func locateObject(_ objectID: UUID) {
        guard editor.project?.objects.contains(where: { $0.id == objectID }) == true else { return }
        editor.selectedID = objectID
    }
    func searchReference(_ query: String, limit: Int = 50) async throws -> [ChemistryReferenceMatch] {
        let project = try await projectForRead()
        return Self.matchingReference(in: project, query: query, limit: limit)
    }
    func textBlock(_ id: UUID) async throws -> String? {
        try await projectForRead().blocks.first(where: { $0.id == id && $0.objectID == nil })?.text
    }
    nonisolated static func matchingReference(in project: ChemistryProject, query: String,
                                              limit: Int = 50) -> [ChemistryReferenceMatch] {
        let boundedLimit = min(max(1, limit), 200)
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        func matches(_ fields: [String?]) -> Bool {
            guard !tokens.isEmpty else { return true }
            let haystack = fields.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            return tokens.allSatisfy { haystack.range(of: $0, options: .caseInsensitive) != nil }
        }
        func snippet(_ text: String, limit: Int = 180) -> String {
            let flat = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " ")
            if let first = tokens.first, let range = flat.range(of: first, options: .caseInsensitive) {
                let start = flat.index(range.lowerBound, offsetBy: -40, limitedBy: flat.startIndex) ?? flat.startIndex
                let remaining = flat[start...]
                return (start > flat.startIndex ? "…" : "") + String(remaining.prefix(limit)) + (remaining.count > limit ? "…" : "")
            }
            return String(flat.prefix(limit)) + (flat.count > limit ? "…" : "")
        }
        var results: [ChemistryReferenceMatch] = []
        for object in project.objects {
            guard results.count < boundedLimit else { return results }
            let annotationTexts = object.sketchDocument.flatMap { try? ChemicalDrawing2D($0) }?
                .annotations.map(\.text).filter { !$0.isEmpty } ?? []
            let textLike = ["smi", "smiles", "xyz", "reaction.json", "text", "csv", "mol", "sdf", "pdb", "ket"]
                .contains(object.format.lowercased())
            var fields: [String?] = [object.title, object.kind.rawValue, object.format, object.originalFormat,
                object.facts?["formula"]?.string, object.sketchSMILES,
                textLike ? String(object.source.prefix(8192)) : nil]
            for text in annotationTexts { fields.append(text) }
            guard matches(fields) else { continue }
            let detail = [object.facts?["formula"]?.string ?? object.kind.rawValue, "r\(object.revision)"].joined(separator: " · ")
            let previewSource = annotationTexts.isEmpty ? object.source : annotationTexts.joined(separator: " ")
            results.append(.init(id: object.id, kind: .object, objectID: object.id, runID: nil,
                title: object.title, detail: detail, snippet: snippet(previewSource), revision: object.revision))
        }
        let objectsByID = Dictionary(uniqueKeysWithValues: project.objects.map { ($0.id, $0) })
        for block in project.blocks where block.objectID == nil {
            guard results.count < boundedLimit else { return results }
            guard matches([block.text]) else { continue }
            results.append(.init(id: block.id, kind: .text, objectID: nil, runID: block.runID,
                title: IDELanguageRunText.t("文档文字", "Document text"), detail: "",
                snippet: snippet(block.text), revision: nil))
        }
        for run in project.runs.reversed() {
            guard results.count < boundedLimit else { return results }
            guard matches([run.method, run.status.rawValue, run.input.title, run.input.facts?["formula"]?.string, run.environmentID]) else { continue }
            results.append(.init(id: run.id, kind: .run, objectID: objectsByID[run.input.id]?.id, runID: run.id,
                title: run.input.title, detail: run.method + " · " + run.status.rawValue,
                snippet: snippet(run.error ?? run.method), revision: run.input.revision))
        }
        return results
    }
    /// Surfaces a calculation that transitioned from live to terminal since
    /// the last observed refresh. Runs first seen already terminal (for
    /// example after reopening a restored project) stay quiet, so restoring
    /// history never invents a new completion event.
    private func refreshCalculationNotice() async {
        let active: Set<ChemistryRunStatus> = [.queued, .running]
        guard let runs = editor.project?.runs else { seenRunStatuses = [:]; return }
        var next: [UUID: ChemistryRunStatus] = [:]
        var lines: [String] = []
        for run in runs {
            let previous = seenRunStatuses[run.id]
            next[run.id] = run.status
            guard let previous, previous != run.status,
                  active.contains(previous), !active.contains(run.status) else { continue }
            lines.append(calculationNoticeLine(for: run))
        }
        seenRunStatuses = next
        guard !lines.isEmpty else { return }
        let text = lines.prefix(3).joined(separator: "\n")
        notice = String(text.prefix(600))
    }
    private func calculationNoticeLine(for run: ChemistryRun) -> String {
        let state: String
        switch run.status {
        case .succeeded: state = IDELanguageRunText.t("已完成", "Completed")
        case .failed: state = IDELanguageRunText.t("未完成", "Failed")
        case .cancelled: state = IDELanguageRunText.t("已停止", "Stopped")
        case .interrupted: state = IDELanguageRunText.t("已中断", "Interrupted")
        case .queued, .running: state = run.status.rawValue
        }
        return run.method + " · " + run.input.title + " · " + state
    }
    func flushForClose() async -> Bool {
        await editor.flush()
        // ChemistryEditorState.flush() skips a text block whose save is already
        // in flight. Its draft stays non-nil until that write commits, so wait
        // briefly for the real write instead of reporting unsaved work early.
        if editor.error == nil, !editor.drafts.isEmpty {
            for _ in 0..<80 {
                if editor.drafts.isEmpty || editor.error != nil || Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            if editor.error == nil, !Task.isCancelled { await editor.flush() }
        }
        guard !editor.hasPendingEdits else {
            diagnostic = IDELanguageRunText.t("请先完成保存或处理未保存的绘图。", "Finish saving or resolve the unsaved drawing first.")
            return false
        }
        return true
    }
    func projectForRead() async throws -> ChemistryProject { try await service.project(projectID) }
    func requireReadyForAgentEdit(expectedRevision: UInt64? = nil) async throws {
        guard !closing, !editor.hasPendingEdits else { throw PersonalContentError.changedDocument }
        let project = try await service.project(projectID)
        if let expectedRevision, project.revision != expectedRevision { throw PersonalContentError.changedDocument }
    }
    func savedRunOwner(_ runID: UUID) -> ChemistryHostRunOwner? { owners[runID] }
    func recordOwner(runID: UUID, context: ToolContext, environmentID: String) throws {
        guard let conversationID = context.conversationID else { throw PersonalContentError.invalidProject }
        var next = owners
        next[runID] = .init(calculationID: runID, taskRunID: context.runID, conversationID: conversationID,
            toolCallID: context.toolCallID, environmentID: environmentID, recordedAt: Date())
        let data = try JSONEncoder().encode(next)
        guard data.count <= 4 * 1_024 * 1_024 else { throw PersonalContentError.invalidProject }
        try data.write(to: root.appendingPathComponent("ChemistryHostRuns.json"), options: .atomic)
        owners = next
    }
    static func prepareForDeletion(id: UUID) async throws {
        if let pending = opening[id] { _ = try await pending.value }
        guard let session = sessions[id] else { return }
        guard await session.flushForClose() else { throw PersonalContentError.changedDocument }
        guard let environment = session.environment else { throw PersonalContentError.storageUnavailable }
        try await environment.chemistryEnvironmentJobs.prepareForDeletion(session: session)
        session.closing = true
        var stopped = false
        defer { if !stopped { session.closing = false } }
        let project = try await session.service.project(id)
        for run in project.runs where [.queued, .running].contains(run.status) {
            try await session.service.cancel(id, runID: run.id)
            _ = try await session.service.wait(id, runID: run.id)
        }
        sessions.removeValue(forKey: id)
        stopped = true
    }
}

nonisolated struct ChemistryReferenceMatch: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable { case object, text, run }
    let id: UUID
    let kind: Kind
    let objectID: UUID?
    let runID: UUID?
    let title: String
    let detail: String
    let snippet: String
    let revision: UInt64?
}

struct ChemistryHostRunOwner: Codable, Sendable {
    let calculationID: UUID
    let taskRunID: UUID
    let conversationID: UUID
    let toolCallID: String?
    let environmentID: String
    let recordedAt: Date
}

/// Integration seam only. Root supplies a real, probed environment and its
/// already-authorized job/owner transport. No endpoint, executable, installer,
/// interpreter or transport is configured by this App integration batch.
enum ChemistryHostConfiguredWorkers {
    static func backend(environmentID: UUID, engineVersion: String, verifiedMethods: Set<String>,
        execute: @escaping @Sendable (Data) async throws -> Data) throws -> ConfiguredChemistryBackend {
        guard !engineVersion.isEmpty, engineVersion.utf8.count <= 1024,
              !verifiedMethods.isEmpty, verifiedMethods.count <= 256,
              verifiedMethods.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) else { throw PersonalContentError.invalidProject }
        return .worker(environmentID: environmentID.uuidString.lowercased(), engineVersion: engineVersion,
                       methods: verifiedMethods, execute: execute)
    }
}
#endif
