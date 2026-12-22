// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import SwiftUI
import Darwin
import FloeTools
import FloeCAD
import FloeManufacturingCore
import FloeManufacturingUI
import FloeWorkspace

private struct CADManufacturingHandoffError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Calculation state outlives an individual editor presentation. Every
/// window opening this same project observes the same native service model.
@MainActor enum ManufacturingSessions {
    private static var models: [UUID: ManufacturingModel] = [:]
    static func requireIdleForDeletion(id: UUID) throws {
        guard models[id]?.isBusy != true,models[id]?.hasActiveResearchWork != true else { throw PersonalFileActionError.busy }
    }

    // URLs built before a companion exists can lack the trailing slash.
    // The editor and the assistant must still share a single project owner.
    private static func cadKey(_ directory:URL) -> URL {
        URL(fileURLWithPath:directory.standardizedFileURL.path,isDirectory:true)
    }
    private static var cadModels: [URL: ManufacturingModel] = [:]
    private static var cadGenerations: [URL: Data] = [:]
    private final class ResearchOwner {
        weak var document:FloeCADDocument?
        let generation:Data
        let sessions:ManufacturingResearchSessions
        init(document:FloeCADDocument,generation:Data,sessions:ManufacturingResearchSessions) {
            self.document = document;self.generation = generation;self.sessions = sessions
        }
    }
    private static var researchOwners:[URL:ResearchOwner] = [:]
    static func researchSessions(document:FloeCADDocument,directory:URL,ownerID:UUID) throws -> ManufacturingResearchSessions {
        let key = cadKey(directory),owner = "cad:"+ownerID.uuidString.lowercased()
        guard !document.isClosed else { throw ManufacturingError.stale }
        let generation = try CADMachiningCompanion.locationGeneration(directory:key)
        if let existing = researchOwners[key] {
            if existing.document === document,existing.generation == generation {
                try existing.sessions.requireOwner(directory:key,documentID:owner);return existing.sessions
            }
            guard existing.document == nil || existing.document?.isClosed == true else { throw ManufacturingError.stale }
            existing.sessions.release();researchOwners[key] = nil
        }
        let sessions = ManufacturingResearchSessions(directory:key,ownerDocumentID:owner)
        sessions.storageLeaseProvider = { [weak document] in
            guard let document,!document.isClosed,
                  try CADMachiningCompanion.locationGeneration(directory:key) == generation else { throw ManufacturingError.stale }
            return try CADMachiningCompanion.storageLease(cadURL:document.url,directory:key)
        }
        researchOwners[key] = .init(document:document,generation:generation,sessions:sessions)
        return sessions
    }
    /// Machine studies are independent of the cutting mesh. An empty CAD
    /// document can open one without creating or replacing its cutting draft.
    static func openResearch(document:FloeCADDocument,directory:URL,ownerID:UUID?,
                             family:ManufacturingResearchFamily) async throws -> ManufacturingResearchSessions {
        let key = cadKey(directory)
        let sessions:ManufacturingResearchSessions
        if let ownerID {
            sessions = try researchSessions(document:document,directory:key,ownerID:ownerID)
        } else if let live = researchOwners[key], live.document === document,
                  live.generation == (try CADMachiningCompanion.locationGeneration(directory:key)) {
            sessions = live.sessions
        } else if let existing = try readExistingCAD(document:document,directory:key) {
            sessions = existing.researchSessions
        } else {
            sessions = try researchSessions(document:document,directory:key,ownerID:UUID())
        }
        let prior = try sessions.snapshot(family)
        guard prior.state == "none", FileManager.default.fileExists(atPath:key.path) else { return sessions }
        let cadURL = document.url
        let work = Task.detached(priority:.userInitiated) {
            try CADSavedManufacturingResearchReader.resumeData(family:family,cadURL:cadURL,directory:key)
        }
        let resume = try await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
        try Task.checkCancellation()
        guard !document.isClosed, document.url == cadURL, researchOwners[key]?.sessions === sessions else {
            throw ManufacturingError.stale
        }
        if let resume {
            _ = try sessions.adoptSaved(family,data:resume.data,isArchive:resume.isArchive,expectedFingerprint:prior.fingerprint)
        }
        return sessions
    }

    private static var openingCAD: Set<URL> = []
    static func open(id: UUID, directory: URL) -> ManufacturingModel {
        if let value = models[id] { return value }
        let value = ManufacturingModel(directory: directory)
        models[id] = value
        return value
    }

    private static let updateMarker = "pending-cad-update"

    /// The copy and its dirty check must select the same editable input.
    /// A result is consulted only for legacy projects without a draft.
    private nonisolated struct SetupInput {
        let family: ManufacturingResearchFamily?
        let file: PersonalPreviewFile
        let isDraft: Bool
    }

    private nonisolated static func setupInputs(in project: URL) throws -> [SetupInput] {
        guard try hasDirectory(project) else { throw ManufacturingError.stale }
        let root = project.standardizedFileURL.resolvingSymlinksInPath()
        let source = root.appendingPathComponent("Manufacturing", isDirectory: true)
        guard try hasDirectory(source) else { return [] }
        var inputs: [SetupInput] = []
        func select(_ folder: URL, _ family: ManufacturingResearchFamily?) throws {
            let draft = folder.appendingPathComponent("draft.json")
            let draftLimit = family == nil ? ManufacturingArchive.draftByteLimit : 2 * 1_024 * 1_024
            let isDraft = try hasRegularFile(draft, limit: draftLimit)
            let url = isDraft ? draft : folder.appendingPathComponent(family?.fileName ?? "latest.floemanufacturing")
            let limit = isDraft ? draftLimit : (family == nil ? ManufacturingArchive.archiveByteLimit : ResearchArchive.byteLimit)
            if !isDraft, try !hasRegularFile(url, limit: limit) { return }
            let file = try PersonalPreviewFile(root: root, url: url, maximumBytes: limit)
            inputs.append(SetupInput(family: family, file: file, isDraft: isDraft))
        }
        try select(source, nil)
        for family in ManufacturingResearchFamily.allCases {
            let folder = source.appendingPathComponent(family.directoryName, isDirectory: true)
            if try hasDirectory(folder) { try select(folder, family) }
        }
        return inputs
    }

    nonisolated static func portableSetupRevision(in root: URL) throws -> String {
        // Retain the legacy two hash slots for projects without research.
        var cam = "--", research = ""
        for input in try setupInputs(in: root) {
            let digest = try input.file.sha256()
            if let family = input.family {
                research += ":" + family.rawValue + ":" + (input.isDraft ? "d:" : "a:") + digest
            } else {
                cam = input.isDraft ? digest + "-" : "-" + digest
            }
        }
        return cam + research
    }

    /// Both URLs are project roots. Copy only editable, verified setup values
    /// into a new companion. Never publish old toolpaths under the new owner.
    static func copySetup(from:URL,to:URL,newID:UUID) async throws {
        let source = from.appendingPathComponent("Manufacturing",isDirectory:true)
        let target = to.appendingPathComponent("Manufacturing",isDirectory:true)
        let marker = updateMarker
        guard source.standardizedFileURL != target.standardizedFileURL,
              cadModels[cadKey(source)]?.isBusy != true,
              researchOwners[cadKey(source)]?.sessions.isBusy != true else { throw PersonalFileActionError.busy }
        let work = Task.detached(priority:.userInitiated) {
            let fm = FileManager.default
            let inputs = try setupInputs(in: from)
            guard !inputs.isEmpty else { return }
            guard !fm.fileExists(atPath:target.path), try hasDirectory(to) else { throw ManufacturingError.stale }
            let staging = to.appendingPathComponent(".machining-copy-" + UUID().uuidString,isDirectory:true)
            try fm.createDirectory(at:staging,withIntermediateDirectories:false)
            defer { try? fm.removeItem(at:staging) }
            let decoder = JSONDecoder()
            for input in inputs {
                try Task.checkCancellation()
                // Archive decoders require a URL. Give them a verified private
                // snapshot, never a re-opened path from the source project.
                let saved = staging.appendingPathComponent(".archive-" + UUID().uuidString)
                let data: Data?
                if input.isDraft {
                    data = try input.file.data()
                } else {
                    _ = try input.file.copy(to: saved, checkCancellation: { try Task.checkCancellation() })
                    data = nil
                }
                defer { if !input.isDraft { try? fm.removeItem(at: saved) } }
                guard let family = input.family else {
                    var study = try data.map { try decoder.decode(ManufacturingStudy.self, from: $0) }
                        ?? ManufacturingArchive.open(saved).0
                    try study.validate(requireOperations:false)
                    study.id = newID
                    study.source.documentID = "cad:" + newID.uuidString.lowercased()
                    try study.validate(requireOperations:false)
                    try ManufacturingArchive.writeVerified(study.encoded(),to:staging.appendingPathComponent("draft.json"),
                                                            limit:ManufacturingArchive.draftByteLimit)
                    // Retain the original mesh hash for inspection, even for a
                    // clone with identical geometry. Updating still requires consent.
                    try Data(newID.uuidString.utf8).write(to:staging.appendingPathComponent(marker),options:.withoutOverwriting)
                    continue
                }
                let output = staging.appendingPathComponent(family.directoryName).appendingPathComponent("draft.json")
                if let data { _ = try ManufacturingResearchSessions.inputFingerprint(data, family: family) }
                switch family {
                case .manufacturingCell:
                    var cell = try data.map { try decoder.decode(ManufacturingCellProject.self,from:$0) } ?? ManufacturingCellArchive.open(saved).0
                    cell.cell.id = UUID()
                    try cell.validate()
                    try ResearchArchive.saveInput(cell,to:output)
                case .virtualMachine:
                    var twin = try data.map { try decoder.decode(VirtualMachineProject.self,from:$0) } ?? VirtualMachineArchive.open(saved).0
                    twin.id = UUID()
                    try twin.validate()
                    try ResearchArchive.saveInput(twin,to:output)
                case .engineeringAnalysis:
                    var analysis = try data.map { try decoder.decode(EngineeringAnalysisProject.self,from:$0) } ?? EngineeringAnalysisArchive.open(saved).0
                    analysis.id = UUID()
                    try analysis.validate()
                    try ResearchArchive.saveInput(analysis,to:output)
                }
            }
            try Task.checkCancellation()
            let current = try setupInputs(in: from)
            guard current.count == inputs.count, zip(current, inputs).allSatisfy({
                $0.file.relativePath == $1.file.relativePath && $0.file.identity == $1.file.identity
            }) else { throw ManufacturingError.stale }
            let contents = try fm.contentsOfDirectory(atPath: staging.path)
            guard !contents.isEmpty, !contents.contains(where: { $0.hasPrefix(".archive-") }),
                  renameatx_np(AT_FDCWD,staging.path,AT_FDCWD,target.path,UInt32(RENAME_EXCL)) == 0 else {
                throw ManufacturingError.stale
            }
        }
        try await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
    }
    private nonisolated static func hasDirectory(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw ManufacturingError.stale
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw ManufacturingError.stale }
        return true
    }
    private nonisolated static func hasRegularFile(_ url:URL,limit:Int) throws -> Bool {
        var info = stat()
        if lstat(url.path,&info) != 0 {
            if errno == ENOENT { return false }
            throw ManufacturingError.stale
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= limit else {
            throw ManufacturingError.archive("Invalid machining input")
        }
        return true
    }

    /// Both CAD hosts and task tools resolve the same process-owned model.
    /// The first job contains the actual CAD mesh, never the shaft sample.
    static func openCAD(document: FloeCADDocument, directory: URL, ownerID: UUID? = nil) async throws -> ManufacturingModel {
        let key = cadKey(directory)
        if let existing = try readExistingCAD(document: document, directory: key, ownerID: ownerID) { return existing }
        guard openingCAD.insert(key).inserted else { throw PersonalFileActionError.busy }
        defer { openingCAD.remove(key) }
        // A workspace may open an independent machine study before it has
        // any solid geometry. Keep that owner when the first part is added.
        let existing = researchOwners[key]
        let sourceID = existing?.document === document ? existing?.sessions.ownerDocumentID : nil
        let initial = try await captureCAD(document, ownerID: ownerID, existingSourceID:sourceID)
        let value = ManufacturingModel(directory: key, initialStudy: initial)
        try installStorageLease(value, document:document)
        if matches(initial,value.study) { bindCurrentSource(document,model:value) }
        cadModels[key] = value
        return value
    }

    static func prepareForCADMove(directory: URL) throws {
        let key = cadKey(directory)
        guard !openingCAD.contains(key), cadModels[key]?.isBusy != true,
              cadModels[key]?.hasActiveResearchWork != true,researchOwners[key]?.sessions.isBusy != true else { throw PersonalFileActionError.busy }
        researchOwners.removeValue(forKey:key)?.sessions.release()
        cadModels.removeValue(forKey: key)
        cadGenerations.removeValue(forKey:key)
    }

    /// Read-only discovery for the CAD assistant. Missing work never creates a
    /// draft or a sample. Corrupt documents are reported rather than replaced.
    static func readExistingCAD(document: FloeCADDocument, directory: URL, ownerID: UUID? = nil) throws -> ManufacturingModel? {
        let key = cadKey(directory)
        if let value = cadModels[key] {
            if cadGenerations[key] != (try CADMachiningCompanion.locationGeneration(directory:key)) {
                guard !value.isBusy else { throw ManufacturingError.stale }
                cadModels.removeValue(forKey:key); cadGenerations.removeValue(forKey:key)
            } else {
            if let ownerID, value.study.source.documentID != "cad:" + ownerID.uuidString.lowercased() { throw ManufacturingError.stale }
            try installStorageLease(value,document:document)
            return value
            }
        }
        let draft = key.appendingPathComponent("draft.json"), archive = key.appendingPathComponent("latest.floemanufacturing")
        let initial: ManufacturingStudy
        if FileManager.default.fileExists(atPath: draft.path) {
            let size = try draft.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            guard size <= 32_000_000 else { throw ManufacturingError.invalid("draft file budget") }
            initial = try JSONDecoder().decode(ManufacturingStudy.self, from: Data(contentsOf: draft))
            try initial.validate(requireOperations: false)
        } else if FileManager.default.fileExists(atPath: archive.path) {
            initial = try ManufacturingArchive.open(archive).0
        } else { return nil }
        if let ownerID {
            guard initial.source.documentID == "cad:" + ownerID.uuidString.lowercased() else { throw ManufacturingError.stale }
        } else {
            guard initial.source.documentID.hasPrefix("cad:") else { throw ManufacturingError.stale }
        }
        let value = ManufacturingModel(directory: key, initialStudy: initial)
        try installStorageLease(value, document:document)
        cadModels[key] = value
        return value
    }

    private static func installStorageLease(_ model:ManufacturingModel,document:FloeCADDocument) throws {
        let cadURL = document.url
        let directory = model.directory
        let generation = try CADMachiningCompanion.locationGeneration(directory:directory)
        cadGenerations[cadKey(directory)] = generation
        if model.study.source.documentID.hasPrefix("cad:"),
           let ownerID = UUID(uuidString:String(model.study.source.documentID.dropFirst(4))) {
            try model.attachResearchSessions(researchSessions(document:document,directory:directory,ownerID:ownerID))
        }
        model.prepareResearch = { [weak document, weak model] family in
            guard let document, let model, !document.isClosed, document.url == cadURL else { throw ManufacturingError.stale }
            let sessions = try await openResearch(document:document,directory:directory,ownerID:nil,family:family)
            guard sessions === model.researchSessions else { throw ManufacturingError.stale }
        }
        if model.isLiveSourceCurrent == nil { model.isLiveSourceCurrent = { false } }
        model.validateLiveSource = { [weak document, weak model] in
            guard let document, let model, !document.isClosed, document.url == cadURL else { throw ManufacturingError.stale }
            try await validateCADSource(document: document, model: model)
        }
        model.storageLeaseProvider = { [weak document] in
            guard let document,!document.isClosed,document.url == cadURL else { throw ManufacturingError.stale }
            let lease = try CADMachiningCompanion.storageLease(cadURL:cadURL,directory:directory)
            guard try CADMachiningCompanion.locationGeneration(directory:directory) == generation else { throw ManufacturingError.stale }
            return lease
        }
    }

    /// An update is a proposal, not a write. The confirmation must refer to
    /// the same open CAD instance, same geometry and same machining draft.
    struct CADUpdate: Identifiable {
        let id = UUID()
        let proposed: ManufacturingStudy
        let stockExpanded: Bool
        fileprivate let expectedFingerprint: String
        fileprivate let modelID: ObjectIdentifier
        fileprivate let stillCurrent: @MainActor (FloeCADDocument) -> Bool
    }

    private static func currentDocument(_ document: FloeCADDocument) -> @MainActor (FloeCADDocument) -> Bool {
        let revision = document.revision, changes = document.exchangeChangeCount
        let digest = document.contentSHA256, url = document.url
        return { [weak document] candidate in
            document === candidate && !candidate.isClosed && candidate.url == url &&
            candidate.revision == revision && candidate.exchangeChangeCount == changes && candidate.contentSHA256 == digest
        }
    }

    private static func matches(_ captured: ManufacturingStudy, _ study: ManufacturingStudy) -> Bool {
        captured.source.documentID == study.source.documentID &&
        captured.source.contentSHA256 == study.source.contentSHA256 &&
        captured.cam?.partMesh == study.cam?.partMesh
    }

    private static func bindCurrentSource(_ document: FloeCADDocument, model: ManufacturingModel) {
        let current = currentDocument(document)
        let source = model.study.source, mesh = model.study.cam?.partMesh
        model.isLiveSourceCurrent = { [weak document, weak model] in
            guard let document, let model, current(document) else { return false }
            return model.study.source == source && model.study.cam?.partMesh == mesh
        }
    }

    private static func changedGeometry(document: FloeCADDocument, model: ManufacturingModel,
                                        ownerID: UUID?) async throws -> ManufacturingStudy? {
        let sourceID = model.study.source.documentID
        guard !document.isClosed, sourceID.hasPrefix("cad:"),
              ownerID.map({ "cad:" + $0.uuidString.lowercased() == sourceID }) ?? true else { throw ManufacturingError.stale }
        let key = cadKey(model.directory)
        guard cadModels[key] === model, researchOwners[key] == nil || researchOwners[key]?.document === document else { throw ManufacturingError.stale }
        if model.isLiveSourceCurrent?() == true { return nil }
        let current = currentDocument(document)
        let fresh = try await captureCAD(document,ownerID:ownerID,existingSourceID:sourceID)
        try Task.checkCancellation()
        guard current(document), cadModels[key] === model, model.study.source.documentID == sourceID else {
            throw ManufacturingError.stale
        }
        if matches(fresh,model.study), !FileManager.default.fileExists(atPath:key.appendingPathComponent(updateMarker).path) {
            bindCurrentSource(document,model:model)
            return nil
        }
        // Keep the last archive and the editable draft. The old path cannot
        // be replayed or exported as the result for this new geometry.
        model.isLiveSourceCurrent = { false }
        if model.artifact != nil && !model.isBusy { model.invalidate() }
        return fresh
    }

    static func pendingCADUpdate(document: FloeCADDocument, model: ManufacturingModel,
                                 ownerID: UUID? = nil) async throws -> CADUpdate? {
        guard !model.isBusy else { throw PersonalFileActionError.busy }
        let expected = try model.study.fingerprint()
        let current = currentDocument(document)
        guard let geometry = try await changedGeometry(document:document,model:model,ownerID:ownerID) else { return nil }
        guard !model.isBusy, current(document), try model.study.fingerprint() == expected else { throw ManufacturingError.stale }
        var proposed = model.study
        proposed.source = geometry.source
        proposed.profile = geometry.profile
        if proposed.cam == nil { proposed.cam = geometry.cam }
        else { proposed.cam?.partMesh = geometry.cam?.partMesh }
        // Box stock can intentionally cover only part of a model. For turning,
        // the radial profile must fit the cylindrical blank to remain editable.
        if proposed.turning.enabled || proposed.milling.enabled {
            proposed.stock.radiusMM = max(proposed.stock.radiusMM, geometry.stock.radiusMM)
            proposed.stock.zMinMM = min(proposed.stock.zMinMM, geometry.stock.zMinMM)
            proposed.stock.zMaxMM = max(proposed.stock.zMaxMM, geometry.stock.zMaxMM)
            let bounds = proposed.stock.bounds
            while proposed.stock.resolutionMM < 4,
                  zip(bounds.min,bounds.max).reduce(1.0, { $0 * (ceil(($1.1-$1.0)/proposed.stock.resolutionMM)+1) }) > Double(proposed.budget.maxCells) {
                proposed.stock.resolutionMM = min(4, proposed.stock.resolutionMM * 1.1)
            }
        }
        try proposed.validate(requireOperations:false)
        return CADUpdate(proposed:proposed,stockExpanded:proposed.stock != model.study.stock,
                         expectedFingerprint:expected,modelID:ObjectIdentifier(model),stillCurrent:current)
    }

    static func confirmCADUpdate(_ update: CADUpdate, document: FloeCADDocument, model: ManufacturingModel) throws {
        guard !document.isReadOnly, update.stillCurrent(document), update.modelID == ObjectIdentifier(model),
              cadModels[cadKey(model.directory)] === model,
              update.proposed.source.documentID == model.study.source.documentID else { throw ManufacturingError.stale }
        let lease = try model.storageLeaseProvider?()
        defer { withExtendedLifetime(lease) {} }
        try model.replaceStudy(update.proposed,expectedFingerprint:update.expectedFingerprint)
        let marker = model.directory.appendingPathComponent(updateMarker)
        if unlink(marker.path) != 0, errno != ENOENT { throw ManufacturingError.stale }
        bindCurrentSource(document,model:model)
    }

    static func validateCADSource(document: FloeCADDocument, model: ManufacturingModel, ownerID: UUID? = nil) async throws {
        guard try await changedGeometry(document:document,model:model,ownerID:ownerID) == nil else {
            throw ManufacturingError.stale
        }
    }

    /// The resolved personal-work owner and file-use lease are supplied by the
    /// coordinator. This reads only the cell archive, never a default example.
    static func savedCellInspection(cadURL:URL, projectDirectory:URL, ownerID:UUID,
                                    cancellation:CancellationToken) async throws -> CADManufacturingCellInspection {
        let operation = Task.detached(priority:.userInitiated) {
            try CADSavedManufacturingCellReader.inspect(cadURL:cadURL,projectDirectory:projectDirectory,
                                                       ownerID:ownerID,cancellation:cancellation)
        }
        return try await withTaskCancellationHandler(operation:{ try await operation.value },onCancel:{ operation.cancel() })
    }

    private static func captureCAD(_ document: FloeCADDocument, ownerID: UUID?, existingSourceID: String? = nil) async throws -> ManufacturingStudy {
        guard !document.isClosed else { throw ManufacturingError.stale }
        let revision = document.revision, changes = document.exchangeChangeCount, content = document.contentSHA256
        let data: Data
        switch document.nativePrintGeometrySnapshot(expectedRevision: revision, expectedChangeCount: changes, expectedContentSHA256: content) {
        case .success(let bytes, _, let coverage):
            guard coverage.includedCount > 0, coverage.excludedCount == 0 else { throw CADManufacturingHandoffError(message: IDELanguageRunText.t("请先补齐模型中无法转换的零件。", "Resolve parts that cannot be converted before machining.")) }
            data = bytes
        case .failure(let error):
            if error.code == "empty_selection" {
                throw CADManufacturingHandoffError(message: IDELanguageRunText.t("先在 CAD 中添加实体，再重新准备模型。", "Add a solid in CAD, then prepare the model again."))
            }
            throw error
        case .coverageRequired, .coverage:
            throw CADManufacturingHandoffError(message: IDELanguageRunText.t("加工需要完整模型。请检查模型中的零件后重试。", "Machining needs the complete model. Check the document's parts and try again."))
        }
        let name = document.name
        let emptyModelMessage = IDELanguageRunText.t("当前模型没有立体厚度，请先完成实体建模。", "The model has no 3D thickness. Finish the solid model first.")
        let sourceID = ownerID.map { "cad:" + $0.uuidString.lowercased() } ?? existingSourceID ?? ("cad:" + UUID().uuidString.lowercased())
        let result = try await Task.detached(priority: .userInitiated) {
            let imported = try ManufacturingMeshImport.read(data, extension: "stl")
            let vertices = imported.mesh.vertices
            var lo = [Double](repeating: .infinity, count: 3), hi = [Double](repeating: -.infinity, count: 3)
            for point in vertices { for axis in 0..<3 { lo[axis] = min(lo[axis], point[axis]); hi[axis] = max(hi[axis], point[axis]) } }
            guard zip(lo, hi).allSatisfy({ $0.0 < $0.1 }) else { throw ManufacturingError.invalid(emptyModelMessage) }
            var envelope: [Double: Double] = [:]
            for p in vertices { envelope[p[2]] = max(envelope[p[2]] ?? 0, hypot(p[0], p[1])) }
            let levels = envelope.keys.sorted()
            let stride = max(1, Int(ceil(Double(levels.count)/254)))
            var sampled = levels.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
            if sampled.last != levels.last, let last = levels.last { sampled.append(last) }
            let profile = sampled.map { ProfilePoint(envelope[$0] ?? 0, $0) }
            var study = ManufacturingStudy(name: name, source: .init(documentID: sourceID, revision: revision,
                contentSHA256: imported.contentSHA256), profile: profile)
            study.turning.enabled = false; study.milling.enabled = false; study.fixtures = []
            study.stock.shape = "box"; study.stock.minMM = lo; study.stock.maxMM = hi
            study.stock.zMinMM = lo[2]; study.stock.zMaxMM = hi[2]
            study.stock.radiusMM = max(0.1, vertices.map { hypot($0[0], $0[1]) }.max() ?? 0.1)
            var resolution = max(0.1, min(4, pow(zip(lo, hi).reduce(1.0) { $0 * ($1.1 - $1.0) } / 65_536, 1.0/3.0)))
            while zip(lo, hi).reduce(1.0, { $0 * (ceil(($1.1-$1.0)/resolution)+1) }) > Double(study.budget.maxCells), resolution < 4 { resolution = min(4, resolution * 1.1) }
            study.stock.resolutionMM = resolution
            study.cam = .init(tools: [], operations: [], partMesh: imported.mesh)
            try study.validate(requireOperations: false)
            return study
        }.value
        try Task.checkCancellation()
        guard !document.isClosed, document.revision == revision, document.exchangeChangeCount == changes, document.contentSHA256 == content else { throw ManufacturingError.stale }
        return result
    }
}

/// Assistant-facing CAM sequence edits, dispatched from the machining
/// configure route. The payload is one strict JSON object
/// `{sequenceAction: moveEarlier|moveLater|duplicate|rename, operationIDs: [...], name?}`;
/// any unknown field, wrong type, stale selection or budget overrun is
/// refused before the study is touched, so a rejected request never writes
/// back to the draft. Moves and duplicates reuse the workbench's own
/// `CAMSequenceEdit` primitives, keeping boundary no-ops and the
/// twelve-operation budget identical to the UI swipe actions.
@MainActor enum StudioCAMSequencePatch {
    enum SequenceAction: String {
        case moveEarlier, moveLater, duplicate, rename
    }

    /// Compact per-operation selection hints in machining order, so the model
    /// can name exact operationIDs. An empty list means there is no CAM setup
    /// to sequence; disabled rows stay listed and flagged.
    static func summary(_ study: ManufacturingStudy) -> [[String: Any]] {
        guard let cam = study.cam else { return [] }
        return cam.operations.enumerated().map { offset, operation in
            var row: [String: Any] = [
                "order": offset + 1,
                "id": operation.id,
                "name": operation.name,
                "toolID": operation.toolID,
                "enabled": operation.enabled,
            ]
            if let tool = cam.tools.first(where: { $0.id == operation.toolID }) {
                row["toolName"] = tool.name
            }
            return row
        }
    }

    static func applying(_ data: Data, to study: ManufacturingStudy) throws -> ManufacturingStudy {
        let request = try parse(data)
        switch request.action {
        case .moveEarlier:
            return try CAMSequenceEdit.moving(study, operationIDs: Set(request.operationIDs), by: -1)
        case .moveLater:
            return try CAMSequenceEdit.moving(study, operationIDs: Set(request.operationIDs), by: 1)
        case .duplicate:
            return try CAMSequenceEdit.duplicating(study, operationIDs: Set(request.operationIDs)).study
        case .rename:
            return try renaming(study, operationID: request.operationIDs[0], name: request.name ?? "")
        }
    }

    private struct Request {
        let action: SequenceAction
        let operationIDs: [String]
        let name: String?
    }

    private static func parse(_ data: Data) throws -> Request {
        func refuse(_ reason: String) -> ManufacturingError { .invalid("CAM sequence: " + reason) }
        guard data.count <= 64 * 1_024 else { throw refuse("payload exceeds the 64 KB budget") }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) }
        catch { throw refuse("payload must be a JSON object") }
        guard let body = object as? [String: Any] else { throw refuse("payload must be a JSON object") }
        let unknown = Set(body.keys).subtracting(["sequenceAction", "operationIDs", "name"])
        guard unknown.isEmpty else {
            throw refuse("unsupported fields: \(unknown.sorted().joined(separator: ", "))")
        }
        guard let rawAction = body["sequenceAction"] as? String, let action = SequenceAction(rawValue: rawAction) else {
            throw refuse("sequenceAction must be moveEarlier, moveLater, duplicate or rename")
        }
        guard let ids = body["operationIDs"] as? [String] else {
            throw refuse("operationIDs must be an array of operation id strings")
        }
        guard !ids.isEmpty else { throw refuse("operationIDs must not be empty") }
        guard ids.allSatisfy({ !$0.isEmpty }) else { throw refuse("operationIDs must not contain empty strings") }
        guard Set(ids).count == ids.count else { throw refuse("operationIDs must not repeat an id") }
        let rawName = body["name"]
        guard rawName == nil || rawName is String else { throw refuse("name must be a string") }
        switch action {
        case .rename:
            guard ids.count == 1 else { throw refuse("rename requires exactly one operationID") }
            guard let trimmed = (rawName as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { throw refuse("rename requires a non-empty name") }
            guard trimmed.utf8.count <= 512 else { throw refuse("name exceeds the 512-byte budget") }
            return Request(action: action, operationIDs: ids, name: trimmed)
        case .moveEarlier, .moveLater, .duplicate:
            guard rawName == nil else { throw refuse("name is only supported for rename") }
            return Request(action: action, operationIDs: ids, name: nil)
        }
    }

    private static func renaming(_ study: ManufacturingStudy, operationID: String, name: String) throws -> ManufacturingStudy {
        guard var cam = study.cam else { throw ManufacturingError.invalid("CAM sequence: no CAM setup") }
        guard let index = cam.operations.firstIndex(where: { $0.id == operationID }) else {
            throw ManufacturingError.invalid("CAM sequence: operation no longer exists")
        }
        cam.operations[index].name = name
        var draft = study
        draft.cam = cam
        try draft.validate(requireOperations: false)
        return draft
    }
}

/// A cell is an independent saved program in this CAD work's companion. Its
/// schedule/material results do not imply the ordinary CAM study was computed
/// or that the cell program uses the current CAD geometry.
struct CADManufacturingCellInspection:Codable,Sendable {
    enum Status:String,Codable,Sendable { case none, saved }
    struct RemainingWorkpiece:Codable,Sendable {
        let workpieceID:String
        let remainingVolumeMM3:Double
    }
    struct SavedResult:Codable,Sendable {
        let cellProjectID:UUID
        let name:String
        let inputSHA256:String
        let archiveSHA256:String
        let archiveByteCount:Int
        let scheduleTotalSeconds:Double
        let computedOperationCount:Int
        let transferRecordCount:Int
        let remainingWorkpieces:[RemainingWorkpiece]
        let calculationElapsedSeconds:Double
    }
    let family:String
    let ownerCADProjectID:UUID
    let status:Status
    let savedResult:SavedResult?
}

/// Descriptor-relative reads prevent a replaced cell path or symbolic link
/// from selecting another work. The service's existing shared storage lease
/// also fences supported CAD/companion transfers during validation.
private enum CADSavedManufacturingCellReader {
    static func inspect(cadURL:URL,projectDirectory:URL,ownerID:UUID,cancellation:CancellationToken) throws -> CADManufacturingCellInspection {
        try CADSavedManufacturingResearchReader.withData(family:.manufacturingCell,cadURL:cadURL,projectDirectory:projectDirectory,cancellation:cancellation) { bytes in
            guard let bytes else { return .init(family:"manufacturingCell",ownerCADProjectID:ownerID,status:.none,savedResult:nil) }
            let (project,artifact) = try ManufacturingCellArchive.open(data:bytes)
            let result = CADManufacturingCellInspection.SavedResult(cellProjectID:project.id,name:project.cell.name,
                inputSHA256:artifact.inputSHA256,archiveSHA256:ManufacturingStudy.digest(bytes),archiveByteCount:bytes.count,
                scheduleTotalSeconds:artifact.schedule.totalSeconds,computedOperationCount:artifact.jobs.count,
                transferRecordCount:artifact.schedule.transfers.count,
                remainingWorkpieces:artifact.finalStock.keys.sorted().map { .init(workpieceID:$0,remainingVolumeMM3:artifact.finalStock[$0]!.remainingMM3) },
                calculationElapsedSeconds:artifact.elapsedSeconds)
            return .init(family:"manufacturingCell",ownerCADProjectID:ownerID,status:.saved,savedResult:result)
        }
    }
}

enum CADSavedManufacturingResearchReader {
    private struct ArchiveHeader: Decodable { let inputSHA256: String }

    static func resumeData(family:ManufacturingResearchFamily,cadURL:URL,directory:URL) throws -> (data:Data,isArchive:Bool)? {
        let parent = directory.deletingLastPathComponent()
        let workspace = directory.standardizedFileURL.path == CADMachiningCompanion.directory(forCADURL:cadURL).standardizedFileURL.path
        guard workspace || directory.lastPathComponent == "Manufacturing" else { throw ManufacturingError.stale }
        let cancellation = CancellationToken()
        return try withData(family:family,cadURL:cadURL,projectDirectory:parent,workspace:workspace,cancellation:cancellation) { archive in
            try withData(family:family,isDraft:true,cadURL:cadURL,projectDirectory:parent,workspace:workspace,cancellation:cancellation) { draft in
                guard let draft else { return archive.map { ($0,true) } }
                let digest = try ManufacturingResearchSessions.inputFingerprint(draft,family:family)
                // The full envelope is validated by adoptSaved. An older
                // result must not displace a newer, uncomputed draft.
                if let archive, let header = try? JSONDecoder().decode(ArchiveHeader.self,from:archive),
                   header.inputSHA256 == digest { return (archive,true) }
                return (draft,false)
            }
        }
    }

    static func withData<Value>(family:ManufacturingResearchFamily,isDraft:Bool = false,cadURL:URL,projectDirectory:URL,
                                workspace:Bool = false,cancellation:CancellationToken,body:(Data?) throws -> Value) throws -> Value {
        let directory = workspace ? CADMachiningCompanion.directory(forCADURL:cadURL) :
            projectDirectory.appendingPathComponent("Manufacturing",isDirectory:true)
        guard directory.deletingLastPathComponent().standardizedFileURL.path == projectDirectory.standardizedFileURL.path else {
            throw ManufacturingError.stale
        }
        let leaf = isDraft ? "draft.json":family.fileName
        let limit = isDraft ? 2 * 1_024 * 1_024:ResearchArchive.byteLimit
        func checkCancellation() throws { try Task.checkCancellation();try cancellation.throwIfCancelled() }
        func none() throws -> Value { try checkCancellation();return try body(nil) }
        try checkCancellation()
        let root = Darwin.open(projectDirectory.path,O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard root >= 0 else { throw ManufacturingError.stale }
        defer { Darwin.close(root) }
        let rootIdentity = try status(root,directory:true)
        guard let manufacturing = try openDirectory(root,directory.lastPathComponent) else { return try none() }
        defer { Darwin.close(manufacturing) }
        let manufacturingIdentity = try status(manufacturing,directory:true)
        guard let cell = try openDirectory(manufacturing,family.directoryName) else { return try none() }
        defer { Darwin.close(cell) }
        let cellIdentity = try status(cell,directory:true)
        let file = openat(cell,leaf,O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if file < 0, errno == ENOENT { return try none() }
        guard file >= 0 else { throw ManufacturingError.archive("Saved manufacturing research cannot be opened without following links") }
        defer { Darwin.close(file) }
        let before = try status(file,directory:false)
        guard before.st_size >= 0, before.st_size <= limit else {
            throw ManufacturingError.archive("Saved manufacturing research exceeds the inspection byte budget")
        }
        let storageLease = try CADMachiningCompanion.storageLease(cadURL:cadURL,directory:directory)
        defer { withExtendedLifetime(storageLease) {} }
        let generation = try CADMachiningCompanion.locationGeneration(directory:directory)
        var bytes = Data(); bytes.reserveCapacity(Int(before.st_size))
        var buffer = [UInt8](repeating:0,count:64 * 1_024)
        while true {
            try checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(file,$0.baseAddress!,$0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw ManufacturingError.archive("Saved manufacturing research could not be read") }
            if count == 0 { break }
            guard bytes.count <= limit - count else {
                throw ManufacturingError.archive("Saved manufacturing research grew beyond the inspection byte budget")
            }
            bytes.append(contentsOf:buffer.prefix(count))
        }
        try verify()
        let result = try body(bytes)
        try verify()
        return result

        func verify() throws {
            try checkCancellation()
            let after = try status(file,directory:false)
            guard sameFile(before,after), bytes.count == after.st_size,
                  sameFile(after,try namedStatus(cell,leaf)),
                  sameIdentity(rootIdentity,try namedStatus(AT_FDCWD,projectDirectory.path)),
                  sameIdentity(manufacturingIdentity,try namedStatus(root,directory.lastPathComponent)),
                  sameIdentity(cellIdentity,try namedStatus(manufacturing,family.directoryName)),
                  try CADMachiningCompanion.locationGeneration(directory:directory) == generation else {
                throw ManufacturingError.stale
            }
        }
    }
    private static func openDirectory(_ parent:Int32,_ name:String) throws -> Int32? {
        let descriptor = openat(parent,name,O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw ManufacturingError.archive("Saved manufacturing research directory is not a regular owned directory") }
        return descriptor
    }
    private static func status(_ descriptor:Int32,directory:Bool) throws -> stat {
        var value = stat()
        guard fstat(descriptor,&value) == 0,
              value.st_mode & S_IFMT == (directory ? S_IFDIR:S_IFREG) else {
            throw ManufacturingError.archive("Saved manufacturing research source has an invalid file type")
        }
        return value
    }
    private static func namedStatus(_ parent:Int32,_ name:String) throws -> stat {
        var value = stat()
        guard fstatat(parent,name,&value,AT_SYMLINK_NOFOLLOW) == 0 else { throw ManufacturingError.stale }
        return value
    }
    private static func sameIdentity(_ a:stat,_ b:stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && (a.st_mode & S_IFMT) == (b.st_mode & S_IFMT)
    }
    private static func sameFile(_ a:stat,_ b:stat) -> Bool {
        sameIdentity(a,b) && a.st_size == b.st_size &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }
}

/// Opens the existing machining workbench for a delivery-review focus. The
/// target operation or tool is re-checked against the live study first; a
/// deleted or cross-project target is never silently redirected to another
/// operation, and geometry is never synchronized without confirmation.
@MainActor struct StudioCAMFocusHost: View {
    let document: FloeCADDocument
    let directory: URL
    let ownerID: UUID
    let changeFocus: StudioChangeFocus
    let onClose: () -> Void
    var onAssistant: (() -> Void)? = nil

    @State private var model: ManufacturingModel?
    @State private var notice: String?
    @State private var isDeleted = false
    @State private var operationID: String?
    @State private var simulation: SimulationRequest?
    @State private var closing = false

    private struct SimulationRequest: Identifiable {
        let id = UUID()
        let source: CAMPreviewSource
        let operationID: String?
    }

    private var canSimulateOperation: Bool {
        guard let current = model else { return false }
        return current.artifact != nil && !current.requiresSourceUpdate && !current.isBusy
    }

    var body: some View {
        VStack(spacing: 0) {
            if let text = notice {
                focusBanner(text: text, deleted: isDeleted, showsToolpath: operationID != nil && !isDeleted)
            }
            workbenchContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .interactiveDismissDisabled()
        .task(id: "\(document.exchangeChangeCount):\(changeFocus.id)") { await load() }
        .fullScreenCover(item: $simulation) { request in
            CAMSimulationWorkbenchView(source: request.source,
                directory: directory.appendingPathComponent("preview", isDirectory: true),
                initialOperationID: request.operationID)
        }
    }

    private func focusBanner(text: String, deleted: Bool, showsToolpath: Bool) -> some View {
        let background = deleted ? Color.yellow.opacity(0.12) : Color.accentColor.opacity(0.10)
        return HStack(spacing: 8) {
            Image(systemName: deleted ? "info.circle" : "scope")
                .foregroundStyle(deleted ? Color.secondary : Color.accentColor)
            Text(text).font(.caption).lineLimit(3)
            Spacer(minLength: 4)
            if showsToolpath {
                Button(IDELanguageRunText.t("查看刀路", "View toolpath"), action: openSimulation)
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .disabled(!canSimulateOperation)
                    .accessibilityIdentifier("manufacturing.changeFocus.simulate")
            }
            Button(action: { notice = nil }) {
                Image(systemName: "xmark").frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(IDELanguageRunText.t("关闭提示", "Dismiss"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(background)
        .accessibilityIdentifier("manufacturing.changeFocus.banner")
    }

    @ViewBuilder private var workbenchContent: some View {
        if let current = model {
            ManufacturingWorkbenchView(model: current, hostedInCAD: true, beforeCalculate: {
                try await ManufacturingSessions.validateCADSource(document: document, model: current, ownerID: ownerID)
            }, onClose: {
                finish(assistant: false)
            }, onAssistant: onAssistant == nil ? nil : {
                finish(assistant: true)
            })
        } else {
            Spacer()
            ProgressView(IDELanguageRunText.t("正在打开加工…", "Opening machining…"))
            Spacer()
        }
    }

    private func load() async {
        do {
            let value = try await ManufacturingSessions.openCAD(document: document, directory: directory, ownerID: ownerID)
            try Task.checkCancellation()
            guard changeFocus.projectID == ownerID, !document.isClosed else { throw ManufacturingError.stale }
            try? await ManufacturingSessions.validateCADSource(document: document, model: value, ownerID: ownerID)
            model = value
            switch StudioCAMFocus.resolve(focus: changeFocus, projectID: ownerID, in: value.study) {
            case .operation(let id, _, let enabled):
                operationID = id
                isDeleted = false
                notice = changeFocus.summaryText + (enabled ? "" : IDELanguageRunText.t("（该工序当前已停用）", " (This operation is currently disabled)"))
            case .tool, .setup:
                operationID = nil
                isDeleted = false
                notice = changeFocus.summaryText
            case .deleted:
                operationID = nil
                isDeleted = true
                notice = StudioChangeFocus.deletedRefreshText(chinese: IDELanguageRunText.isChinese)
            case .mismatch:
                operationID = nil
                isDeleted = true
                notice = IDELanguageRunText.t("该问题不属于当前工程，未定位到其他对象。",
                                              "This issue does not belong to the current project; nothing else was selected.")
            }
        } catch is CancellationError {
            return
        } catch {
            operationID = nil
            isDeleted = true
            notice = error.localizedDescription
        }
    }

    private func openSimulation() {
        guard let model, let artifact = model.artifact, !model.requiresSourceUpdate, !model.isBusy else { return }
        simulation = SimulationRequest(source: .study(model.study, artifact), operationID: operationID)
    }

    private func finish(assistant: Bool) {
        guard !closing else { return }
        if let model {
            if model.isBusy {
                notice = IDELanguageRunText.t("请等待计算完成或先停止。", "Wait for the calculation to finish or stop it first.")
                return
            }
            do { try model.saveDraft() }
            catch { model.report(error); return }
        }
        closing = true
        onClose()
        if assistant { onAssistant?() }
    }
}
#endif
