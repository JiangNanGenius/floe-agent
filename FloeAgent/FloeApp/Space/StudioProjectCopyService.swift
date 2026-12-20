// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCore
import FloeTools
import FloeCAD
import FloePrintCore
import FloeManufacturingCore
import FloeManufacturingUI
import FloeElectronicsCore
import FloeElectronicsUI

/// Creates restricted independent Space copies, synchronizes derived print/CAM
/// results ONLY inside such copies, and merges parallel CAD feature edits into
/// a brand-new copy against a verified common baseline.
///
/// Invariants:
/// - Originals and incoming copies are never overwritten or checkpointed.
/// - Copies carry a durable `StudioCopyLineage.json` written before library
///   publication, plus the native `LibraryCopy.json` receipt.
/// - CAD merges run read-only in scratch first; conflicts or unsupported edits
///   stop before any library project is created.
/// - Derived sync never connects to a machine, starts a print, or sends data.
@MainActor enum StudioProjectCopyService {
    static let supportedKinds: Set<PersonalContentKind> = [.cad2D, .cad3D, .printing, .electronics]
    typealias Fence = StudioDeliveryCenter.Fence

    struct CopyOutcome: Sendable {
        let record: PersonalContentRecord
        let lineage: StudioCopyLineage
        let baseVersionName: String?
        let replayed: Bool
    }

    struct SyncOutcome: Sendable {
        let projectID: UUID
        let review: StudioDeliveryReview
        let notes: [String]
        let replayed: Bool
    }

    struct MergePreflight: Sendable {
        let baseVersionID: UUID
        let baseContentSHA256: String
        let baseModelSHA256: String
        let review: CADTwoCopyMergeReview
        let rows: [StudioCopyMergePlanner.Row]
        let conflicts: [StudioCopyMergePlanner.Row]
        let unsupported: [StudioCopyMergePlanner.Row]
    }

    enum MergeOutcome: Sendable {
        case conflicts(MergePreflight)
        case merged(record: PersonalContentRecord, lineage: StudioCopyLineage,
                    preflight: MergePreflight, applied: Bool,
                    syncNotes: [String], review: StudioDeliveryReview, replayed: Bool)
    }

    // MARK: - Lineage

    nonisolated static func loadLineage(in directory: URL) -> StudioCopyLineage? {
        let url = directory.appendingPathComponent(StudioCopyLineage.fileName)
        guard let data = try? PersonalPreviewFile(root: directory, url: url,
                                                  maximumBytes: StudioCopyLineage.maximumBytes).data(),
              let lineage = try? JSONDecoder().decode(StudioCopyLineage.self, from: data),
              (try? lineage.validated(for: lineage.copyProjectID)) != nil else { return nil }
        return lineage
    }

    static func requireIndependentCopy(_ record: PersonalContentRecord, directory: URL) throws -> StudioCopyLineage {
        guard let lineage = loadLineage(in: directory),
              lineage.copyProjectID == record.id, lineage.sourceProjectID != record.id else {
            throw StudioCopyError.notIndependentCopy
        }
        return lineage
    }

    // MARK: - Create independent copy

    @discardableResult
    static func createCopy(from record: PersonalContentRecord, directory: URL,
                           title: String? = nil, area: StudioDeliveryArea? = nil,
                           boardID: UUID? = nil, variant: String? = nil,
                           batch: StudioDeliveryBatch? = nil, expectedRevision: String? = nil,
                           id: UUID = UUID(), fence: @escaping Fence = {}) async throws -> CopyOutcome {
        guard supportedKinds.contains(record.kind), record.deletedAt == nil else {
            throw StudioCopyError.unsupportedKind
        }
        let cleanTitle = try StudioCopyLineage.validatedTitle(
            title ?? StudioCopyLineage.suggestedTitle(basedOn: record.title, suffix: String(id.uuidString.prefix(6))))
        let library = try await PersonalContentService.shared.library()
        let live = try await library.resolve(record.id)
        guard live.url == directory, live.record.kind == record.kind else { throw StudioCopyError.sourceChanged }
        let use = try PersonalLibraryFileActions.acquireUse(id: record.id, directory: directory)
        defer { use.release() }

        let snapshotInput: SnapshotInput?
        let effectiveKind: PersonalContentKind
        let sourceRevision: String
        if let batch {
            guard batch.review.request.projectID == record.id else { throw StudioCopyError.sourceChanged }
            try await batch.verifyAll()
            let (snapshot, url) = try batch.verifiedSnapshot()
            let bytes = try await personalPreviewOffMain {
                try PersonalPreviewFile(root: url.deletingLastPathComponent(), url: url,
                                        maximumBytes: StudioDeliveryBatch.maximumSnapshotBytes).data()
            }
            switch snapshot.format {
            case "floework":
                let header = try await personalPreviewOffMain {
                    let root = try PortableWorkArchive.staging()
                    defer { try? FileManager.default.removeItem(at: root) }
                    let scratch = root.appendingPathComponent("verify", isDirectory: true)
                    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
                    let file = root.appendingPathComponent("Source.floework")
                    try bytes.write(to: file, options: .withoutOverwriting)
                    return try PortableWorkArchive.unpack(file, to: scratch)
                }
                guard header.kind == .cad2D || header.kind == .cad3D else { throw StudioCopyError.unsupportedKind }
                effectiveKind = header.kind
                snapshotInput = SnapshotInput(kind: header.kind, bytes: bytes, assets: [])
            case "floeeda":
                let envelope = try await personalPreviewOffMain { try EDAExchange.decodeEnvelope(bytes) }
                guard envelope.project.id == record.id else { throw StudioCopyError.sourceChanged }
                effectiveKind = .electronics
                snapshotInput = SnapshotInput(kind: .electronics, bytes: bytes, assets: envelope.assets)
            default:
                throw StudioCopyError.unsupportedKind
            }
            sourceRevision = snapshot.savedRevision
        } else {
            effectiveKind = record.kind
            snapshotInput = nil
            sourceRevision = try await requireCleanSource(record, directory: directory, area: area,
                                                          boardID: boardID, variant: variant, expectedRevision: expectedRevision, fence: fence)
        }
        try await fence()

        let sourceLineage = loadLineage(in: directory)
        let provenanceSourceID = sourceLineage?.sourceProjectID ?? record.id
        let created = try await library.create(kind: effectiveKind, title: cleanTitle,
                                               in: record.folders, id: id) { staging, newID in
            try await prepareStaging(source: record, sourceDirectory: directory, kind: effectiveKind,
                                     title: cleanTitle, snapshot: snapshotInput, provenanceSourceID: provenanceSourceID, sourceRevision: sourceRevision,
                                     staging: staging, newID: newID)
            if snapshotInput == nil {
                let latest = try await requireCleanSource(record, directory: directory, area: area, fence: fence)
                guard latest == sourceRevision else { throw StudioCopyError.sourceChanged }
            } else {
                try await fence()
            }
        }
        try await fence()
        let resolved = try await library.resolve(created.id)
        guard let lineage = loadLineage(in: resolved.url) else { throw StudioCopyError.sourceChanged }
        let baseName: String? = try await readBaseName(in: resolved.url, id: lineage.baseVersionID)
        return CopyOutcome(record: created, lineage: lineage, baseVersionName: baseName, replayed: false)
    }

    private struct SnapshotInput: Sendable {
        let kind: PersonalContentKind
        let bytes: Data
        let assets: [EDAProjectAsset]
    }

    private static func prepareStaging(source: PersonalContentRecord, sourceDirectory: URL,
                                       kind: PersonalContentKind, title: String,
                                       snapshot: SnapshotInput?, provenanceSourceID: UUID, sourceRevision: String,
                                       staging: URL, newID: UUID) async throws {
        try Task.checkCancellation()
        var baseVersionID: UUID?
        var baseContentSHA256: String?
        var baseModelSHA256: String?
        switch kind {
        case .cad2D, .cad3D, .printing:
            let cadInput: URL
            let cadSourceRecord: PersonalContentRecord
            var scratch: URL?
            if let snapshot {
                let root = try PortableWorkArchive.staging()
                scratch = root
                let file = root.appendingPathComponent("Source.floework")
                try snapshot.bytes.write(to: file, options: .withoutOverwriting)
                let unpacked = root.appendingPathComponent("unpacked", isDirectory: true)
                try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false)
                let header = try PortableWorkArchive.unpack(file, to: unpacked)
                guard header.kind == kind else { throw StudioCopyError.sourceChanged }
                cadInput = unpacked.appendingPathComponent("Content", isDirectory: true)
                cadSourceRecord = PersonalContentRecord(id: header.sourceID, kind: kind, title: title,
                                                        createdAt: Date(), modifiedAt: Date(), folders: [], relativePath: "")
            } else {
                cadInput = sourceDirectory
                cadSourceRecord = source
            }
            defer { if let scratch { try? FileManager.default.removeItem(at: scratch) } }
            try await PersonalLibraryFileActions.prepareCADCopy(cadSourceRecord, from: cadInput,
                                                                to: staging, title: title, id: newID)
            let cadURL = staging.appendingPathComponent("Document.floecad")
            let document = try await FloeCADDocument.open(at: cadURL)
            do {
                let content = document.contentSHA256
                let model = document.modelSHA256
                let sibling = try await findSiblingBaseline(
                    sourceID: provenanceSourceID, contentSHA256: content,
                    modelSHA256: model, excluding: newID)
                // A legacy package needs a named checkpoint to raise the storage
                // floor. Only migrate this unpublished copy, never the original.
                if sibling == nil || !document.supportsDirectCopyBaseInstall {
                    let name = StudioCopyText.t("共同基线 ", "Shared baseline ")
                        + String(content.prefix(8)) + "-" + String(newID.uuidString.prefix(4))
                    let created = try await document.ensureCopyBaseVersion(named: name)
                    baseVersionID = created.id
                    baseContentSHA256 = created.contentSHA256
                    baseModelSHA256 = created.modelSHA256
                }
                if let sibling {
                    let installed = try await document.installCopyBaseVersion(
                        from: sibling.url.appendingPathComponent("Document.floecad"),
                        baseVersionID: sibling.baseVersionID)
                    guard installed.contentSHA256 == content,
                          model.isEmpty || installed.modelSHA256 == nil || installed.modelSHA256 == model else {
                        throw StudioCopyError.baseMismatch
                    }
                    baseVersionID = installed.id
                    baseContentSHA256 = installed.contentSHA256
                    baseModelSHA256 = installed.modelSHA256
                }
                document.close()
            } catch {
                document.close()
                throw error
            }
        case .electronics:
            let project: EDAProject
            let assets: [EDAProjectAsset]
            if let snapshot {
                var decoded = try EDAExchange.decodeEnvelope(snapshot.bytes).project
                decoded.id = newID; decoded.title = title; decoded.revision = 0
                decoded.createdAt = Date(); decoded.modifiedAt = decoded.createdAt
                project = decoded
                assets = snapshot.assets
            } else {
                let store = try EDAProjectStore(root: sourceDirectory.appendingPathComponent("Electronics"),
                                                projectID: source.id, readOnly: true)
                let saved = try await store.load()
                var copy = saved.project
                copy.id = newID; copy.title = title; copy.revision = 0
                copy.createdAt = Date(); copy.modifiedAt = copy.createdAt
                project = copy
                let original = ElectronicsProjectSnapshot.embeddedContentFromOriginal(
                    directory: sourceDirectory, projectID: source.id)
                if case .invalid = original { throw StudioCopyError.sourceChanged }
                assets = original.assets
                guard try await store.load().digest == saved.digest else { throw StudioCopyError.sourceChanged }
            }
            var next = project
            for board in next.boards.indices { for zone in next.boards[board].zones.indices {
                next.boards[board].zones[zone].filledPolygons = []
                next.boards[board].zones[zone].fillRevision = nil
                next.boards[board].zones[zone].fillState = nil
            } }
            let root = staging.appendingPathComponent("Electronics")
            _ = try await EDAProjectStore.create(root: root, project: next)
            if !assets.isEmpty {
                let bundle = try EDAExchange.export(next, format: .project, assets: assets)
                guard let file = bundle.files.first else { throw StudioCopyError.sourceChanged }
                let originals = root.appendingPathComponent("Imported", isDirectory: true)
                try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: false)
                try file.data.write(to: originals.appendingPathComponent("Original.floeeda"), options: .withoutOverwriting)
                struct ImportReceipt: Encodable {
                    let sourceProjectID: UUID; let importedProjectID: UUID
                    let sourceRevision: UInt64; let sourceSHA256: String
                }
                let receipt = ImportReceipt(sourceProjectID: next.id, importedProjectID: newID,
                                            sourceRevision: next.revision, sourceSHA256: previewHash(file.data))
                try JSONEncoder().encode(receipt).write(to: originals.appendingPathComponent("Import.json"),
                                                        options: .withoutOverwriting)
                guard ElectronicsProjectSnapshot.embeddedContentFromOriginal(directory: staging, projectID: newID)
                        == .verified(assets) else { throw StudioCopyError.sourceChanged }
                _ = try await ElectronicsProjectSnapshot.installEmbeddedContent(assets, project: next)
            }
        default:
            throw StudioCopyError.unsupportedKind
        }
        // `sourceRevision` records the verified content identity, never a path.
        let lineage = StudioCopyLineage(
            copyProjectID: newID, sourceProjectID: provenanceSourceID, sourceTitle: source.title,
            sourceRevision: sourceRevision,
            baseVersionID: baseVersionID, baseContentSHA256: baseContentSHA256, baseModelSHA256: baseModelSHA256)
        let data = try JSONEncoder().encode(lineage)
        guard data.count <= StudioCopyLineage.maximumBytes else { throw StudioCopyError.sourceChanged }
        try data.write(to: staging.appendingPathComponent(StudioCopyLineage.fileName), options: .withoutOverwriting)
    }

    private static func findSiblingBaseline(sourceID: UUID, contentSHA256: String,
                                            modelSHA256: String, excluding: UUID) async throws
        -> (url: URL, baseVersionID: UUID)? {
        guard StudioCopyLineage.isDigest(contentSHA256) else { return nil }
        let library = try await PersonalContentService.shared.library()
        let records = try await library.records()
        var checked = 0
        for record in records where record.id != excluding && record.kind == .cad3D {
            try Task.checkCancellation()
            guard let location = try? await library.resolve(record.id),
                  let lineage = loadLineage(in: location.url),
                  lineage.sourceProjectID == sourceID,
                  lineage.baseContentSHA256 == contentSHA256,
                  lineage.baseModelSHA256 == nil || modelSHA256.isEmpty || lineage.baseModelSHA256 == modelSHA256,
                  let baseID = lineage.baseVersionID else { continue }
            checked += 1
            if checked > 8 { break }
            // Ignore a missing or damaged historical package, but propagate
            // failures to actually install a known good checkpoint.
            guard (try? await readBaseName(in: location.url, id: baseID)) != nil else { continue }
            return (location.url, baseID)
        }
        return nil
    }

    private static func readBaseName(in directory: URL, id: UUID?) async throws -> String? {
        guard let id else { return nil }
        let cadURL = directory.appendingPathComponent("Document.floecad")
        guard FileManager.default.fileExists(atPath: cadURL.path) else { return nil }
        return try await FloeCADDocument.copyBaseVersion(at: cadURL, id: id).name
    }

    /// Verifies the source has no unsaved editor state and returns a saved
    /// revision token. When `expectedRevision` is supplied, it must match
    /// either `PortableWorkOriginal.revision` or the selected area's review.
    @discardableResult
    static func requireCleanSource(_ record: PersonalContentRecord, directory: URL,
                                   area: StudioDeliveryArea? = nil,
                                   boardID: UUID? = nil, variant: String? = nil,
                                   expectedRevision: String? = nil,
                                   fence: @escaping Fence = {}) async throws -> String {
        try PersonalLibraryFileActions.requireAvailable(record.id)
        let savedToken: String
        switch record.kind {
        case .cad2D, .cad3D:
            let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
            guard !document.isClosed, !document.hasUnsavedChanges else { throw StudioCopyError.unsavedChanges }
            let printDirectory = directory.appendingPathComponent("Printing", isDirectory: true)
            if let print = try await CADPrintAttachment.inspect(document: document, id: record.id, directory: printDirectory) {
                guard !print.hasUnsavedSettings else { throw StudioCopyError.unsavedChanges }
                guard !print.isBusy, !print.isEditing else { throw StudioCopyError.busy }
            }
            if let cam = try ManufacturingSessions.readExistingCAD(
                document: document, directory: directory.appendingPathComponent("Manufacturing"), ownerID: record.id) {
                guard !cam.isBusy else { throw StudioCopyError.busy }
            }
            savedToken = try await PortableWorkOriginal.revision(record)
        case .printing:
            let session = try await PrintProjectSession.open(id: record.id, directory: directory.appendingPathComponent("Printing"))
            guard !session.hasUnsavedSettings else { throw StudioCopyError.unsavedChanges }
            guard !session.isBusy, !session.isEditing else { throw StudioCopyError.busy }
            savedToken = try await PortableWorkOriginal.revision(record)
        case .electronics:
            if let live = try ElectronicsProjectSession.existing(id: record.id, directory: directory) {
                await live.awaitPublication()
                let workbench = live.workbench
                guard !workbench.conflictWithOriginal, !workbench.isDirty else { throw StudioCopyError.unsavedChanges }
                guard !workbench.busy, !workbench.isChecking, !workbench.isRouting,
                      !workbench.isFilling, !workbench.isExporting else { throw StudioCopyError.busy }
            }
            let saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
            try saved.validate()
            savedToken = saved.digest
        default:
            throw StudioCopyError.unsupportedKind
        }
        if let expectedRevision {
            var matched = expectedRevision == savedToken
            if !matched {
                let selected = area ?? StudioDeliveryArea.choices(record.kind).first
                if let selected, StudioDeliveryArea.choices(record.kind).contains(selected) {
                    let request = StudioDeliveryRequest(projectID: record.id, area: selected,
                                                        boardID: boardID, variant: variant)
                    let reviewed = try await StudioDeliveryCenter.shared.perform(
                        .review, request: request, expected: nil, record: record, directory: directory, fence: fence)
                    matched = reviewed.review.revision == expectedRevision
                }
            }
            guard matched else { throw StudioCopyError.staleRevision }
        }
        try await fence()
        return savedToken
    }

    // MARK: - Derived sync inside an independent copy only

    @discardableResult
    static func synchronizeCopy(record: PersonalContentRecord, directory: URL,
                                area: StudioDeliveryArea, boardID: UUID? = nil, variant: String? = nil,
                                expectedRevision: String? = nil, fence: @escaping Fence = {}) async throws -> SyncOutcome {
        _ = try requireIndependentCopy(record, directory: directory)
        let use = try PersonalLibraryFileActions.acquireUse(id: record.id, directory: directory)
        defer { use.release() }
        let before = try await StudioDeliveryCenter.shared.perform(
            .review, request: StudioDeliveryRequest(projectID: record.id, area: area, boardID: boardID, variant: variant),
            expected: nil, record: record, directory: directory, fence: fence)
        if let expectedRevision, before.review.revision != expectedRevision {
            throw StudioCopyError.staleRevision
        }
        let notes = try await syncDerived(record: record, directory: directory, area: area, fence: fence)
        let after = try await StudioDeliveryCenter.shared.perform(
            .review, request: before.review.request, expected: nil, record: record, directory: directory, fence: fence)
        return SyncOutcome(projectID: record.id, review: after.review, notes: notes, replayed: false)
    }

    /// Runs only after the caller has proved independent-copy lineage (or just
    /// created the copy in this same fenced operation).
    private static func syncDerived(record: PersonalContentRecord, directory: URL,
                                    area: StudioDeliveryArea, fence: @escaping Fence) async throws -> [String] {
        try Task.checkCancellation()
        switch area {
        case .cad:
            return []
        case .pcb:
            let count = try await StudioPCBDelivery.restoreModels(record: record, directory: directory)
            try await fence()
            if count > 0 {
                try await PersonalContentService.shared.library().markChanged(record.id)
                return [StudioCopyText.t("从副本内嵌数据恢复了 \(count) 个模型", "Restored \(count) models from the copy's embedded data")]
            }
            return []
        case .cam:
            let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
            let manufacturing = directory.appendingPathComponent("Manufacturing", isDirectory: true)
            guard let model = try ManufacturingSessions.readExistingCAD(
                document: document, directory: manufacturing, ownerID: record.id), !model.isBusy else {
                throw StudioCopyError.busy
            }
            var notes: [String] = []
            if let update = try await ManufacturingSessions.pendingCADUpdate(document: document, model: model, ownerID: record.id) {
                try Task.checkCancellation()
                try ManufacturingSessions.confirmCADUpdate(update, document: document, model: model)
                notes.append(StudioCopyText.t("已在副本中同步当前 CAD 几何并保留工序设置",
                                              "Synced current CAD geometry in the copy while keeping operations"))
            }
            try await fence()
            _ = try await model.calculateAndWait()
            try await fence()
            try await PersonalContentService.shared.library().markChanged(record.id)
            notes.append(StudioCopyText.t("已按副本几何重新计算刀路", "Recalculated toolpaths for the copy geometry"))
            return notes
        case .print:
            let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
            guard !document.hasUnsavedChanges else { throw StudioCopyError.unsavedChanges }
            let session = try await CADPrintAttachment.open(
                document: document, id: record.id, directory: directory.appendingPathComponent("Printing"),
                synchronize: true)
            guard !session.hasUnsavedSettings else { throw StudioCopyError.unsavedChanges }
            let outdated = session.outdatedPopulatedPlates.map(\.id)
            var notes: [String] = [StudioCopyText.t("已在副本中更新打印模型并保留排版设置",
                                                    "Updated the plate model in the copy while keeping layout and settings")]
            if !outdated.isEmpty {
                try await fence()
                try await session.regenerateForDelivery(Set(outdated))
                notes.append(StudioCopyText.t("已重新切片 \(outdated.count) 个打印盘",
                                              "Re-sliced \(outdated.count) plate(s)"))
            }
            try await fence()
            try await PersonalContentService.shared.library().markChanged(record.id)
            return notes
        }
    }

    // MARK: - Parallel merge into a brand-new copy

    static func mergeCopies(current: (record: PersonalContentRecord, url: URL),
                            incoming: (record: PersonalContentRecord, url: URL),
                            baseVersionID requestedBaseID: UUID? = nil,
                            title: String? = nil, area: StudioDeliveryArea = .cad,
                            expectedCurrentRevision: String? = nil,
                            expectedIncomingRevision: String? = nil,
                            resolutions: [String: String]? = nil,
                            syncDerived: Bool = true,
                            id: UUID = UUID(), fence: @escaping Fence = {}) async throws -> MergeOutcome {
        guard current.record.kind == .cad3D, incoming.record.kind == .cad3D,
              current.record.id != incoming.record.id else { throw StudioCopyError.unsupportedKind }
        let currentUse = try PersonalLibraryFileActions.acquireUse(id: current.record.id, directory: current.url)
        defer { currentUse.release() }
        let incomingUse = try PersonalLibraryFileActions.acquireUse(id: incoming.record.id, directory: incoming.url)
        defer { incomingUse.release() }

        let currentToken = try await requireCleanSource(current.record, directory: current.url,
                                                        area: .cad, expectedRevision: expectedCurrentRevision, fence: fence)
        let incomingToken = try await requireCleanSource(incoming.record, directory: incoming.url,
                                                         area: .cad, expectedRevision: expectedIncomingRevision, fence: fence)
        let currentLineage = loadLineage(in: current.url)
        let incomingLineage = loadLineage(in: incoming.url)
        if let a = currentLineage, let b = incomingLineage, a.sourceProjectID != b.sourceProjectID {
            throw StudioCopyError.baseMismatch
        }

        // Phase 1: read-only scratch preflight. Neither source nor the library
        // is modified while checking baseline, conflicts and unsupported rows.
        let preflight = try await scratchPreflight(current: current, incoming: incoming,
                                                   requestedBaseID: requestedBaseID,
                                                   currentLineage: currentLineage, incomingLineage: incomingLineage)
        _ = try await requireCleanSource(current.record, directory: current.url,
                                         area: .cad, expectedRevision: currentToken, fence: fence)
        _ = try await requireCleanSource(incoming.record, directory: incoming.url,
                                         area: .cad, expectedRevision: incomingToken, fence: fence)
        if !preflight.unsupported.isEmpty {
            throw StudioCopyError.unsupportedChanges(count: preflight.unsupported.count)
        }
        if let resolutions {
            try StudioCopyMergePlanner.validateResolutions(resolutions, conflictIDs: preflight.review.conflictIDs)
        } else if !preflight.conflicts.isEmpty {
            return .conflicts(preflight)
        }

        // Phase 2: publish a new independent copy seeded from `current`, then
        // run the authoritative CADTwoCopyMergeService compare/apply on it.
        let copy = try await createCopy(from: current.record, directory: current.url,
                                        title: title, area: .cad, expectedRevision: currentToken,
                                        id: id, fence: fence)
        let mergedDirectory = try await PersonalContentService.shared.library().resolve(copy.record.id).url
        let document = try await PersonalCADSessions.open(id: copy.record.id, directory: mergedDirectory)
        let incomingCAD = incoming.url.appendingPathComponent("Document.floecad")
        if (try? await document.copyBaseVersion(preflight.baseVersionID)) == nil {
            _ = try await document.installCopyBaseVersion(from: incomingCAD, baseVersionID: preflight.baseVersionID)
        }
        let live = try await document.compareCopy(at: incomingCAD, baseVersionID: preflight.baseVersionID)
        guard live.unsupportedIDs.isEmpty, live.conflictIDs == preflight.review.conflictIDs,
              live.rows.map(\.id) == preflight.review.rows.map(\.id) else {
            throw StudioCopyError.sourceChanged
        }
        _ = try await requireCleanSource(current.record, directory: current.url,
                                         area: .cad, expectedRevision: currentToken, fence: fence)
        _ = try await requireCleanSource(incoming.record, directory: incoming.url,
                                         area: .cad, expectedRevision: incomingToken, fence: fence)
        var applied = false
        if !live.rows.isEmpty {
            let result = try await document.mergeCopy(planID: live.id, resolutions: resolutions ?? [:])
            applied = result.applied
        }
        try await fence()
        var notes: [String] = []
        if syncDerived, area == .cam || area == .print {
            notes = try await self.syncDerived(record: copy.record, directory: mergedDirectory, area: area, fence: fence)
        }
        let request = StudioDeliveryRequest(projectID: copy.record.id, area: area)
        let reviewed = try await StudioDeliveryCenter.shared.perform(
            .review, request: request, expected: nil, record: copy.record, directory: mergedDirectory, fence: fence)
        return .merged(record: copy.record, lineage: copy.lineage, preflight: preflight,
                       applied: applied, syncNotes: notes, review: reviewed.review, replayed: false)
    }

    private static func scratchPreflight(current: (record: PersonalContentRecord, url: URL),
                                         incoming: (record: PersonalContentRecord, url: URL),
                                         requestedBaseID: UUID?,
                                         currentLineage: StudioCopyLineage?,
                                         incomingLineage: StudioCopyLineage?) async throws -> MergePreflight {
        let scratch = try FloeScratch.makeDirectory(purpose: "studio-copy-merge")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let currentURL = scratch.appendingPathComponent("Current.floecad")
        let incomingURL = scratch.appendingPathComponent("Incoming.floecad")
        try await personalPreviewOffMain {
            try copyCADTree(from: current.url.appendingPathComponent("Document.floecad"), to: currentURL)
            try copyCADTree(from: incoming.url.appendingPathComponent("Document.floecad"), to: incomingURL)
        }
        let scratchCurrent = try await FloeCADDocument.open(at: currentURL)
        defer { scratchCurrent.close() }
        let scratchIncoming = try await FloeCADDocument.open(at: incomingURL)
        defer { scratchIncoming.close() }

        var baseID = requestedBaseID ?? incomingLineage?.baseVersionID ?? currentLineage?.baseVersionID
        if baseID == nil { baseID = (try? await scratchCurrent.matchingCopyBaseVersion())?.id }
        if baseID == nil { baseID = (try? await scratchIncoming.matchingCopyBaseVersion())?.id }
        guard let baseID else { throw StudioCopyError.missingCommonBase }
        if let a = currentLineage?.baseVersionID, let b = incomingLineage?.baseVersionID, a != b {
            if let ac = currentLineage?.baseContentSHA256, let bc = incomingLineage?.baseContentSHA256, ac != bc {
                throw StudioCopyError.baseMismatch
            }
            if let am = currentLineage?.baseModelSHA256, let bm = incomingLineage?.baseModelSHA256, am != bm {
                throw StudioCopyError.baseMismatch
            }
        }
        do {
            if (try? await scratchCurrent.copyBaseVersion(baseID)) == nil {
                _ = try await scratchCurrent.installCopyBaseVersion(from: incomingURL, baseVersionID: baseID)
            }
            if (try? await scratchIncoming.copyBaseVersion(baseID)) == nil {
                _ = try await scratchIncoming.installCopyBaseVersion(from: currentURL, baseVersionID: baseID)
            }
        } catch let error as CADDocumentError where error.code == "merge_base_unreadable" {
            throw StudioCopyError.missingCommonBase
        } catch let error as CADDocumentError where error.code == "merge_base_mismatch" {
            throw StudioCopyError.baseMismatch
        }
        let base: CADNamedVersionSummary
        do { base = try await scratchCurrent.verifySharedCopyBase(baseID, with: incomingURL) }
        catch let error as CADDocumentError where error.code == "merge_base_mismatch" || error.code == "merge_base_unreadable" {
            throw StudioCopyError.baseMismatch
        }
        let review: CADTwoCopyMergeReview
        do { review = try await scratchCurrent.compareCopy(at: incomingURL, baseVersionID: baseID) }
        catch let error as CADDocumentError where error.code == "merge_base_mismatch" {
            throw StudioCopyError.baseMismatch
        }
        let rows = review.rows.prefix(StudioCopyMergePlanner.maximumRows).map {
            StudioCopyMergePlanner.Row(id: $0.id, name: $0.name, status: $0.status,
                                       current: $0.current, incoming: $0.incoming)
        }
        return MergePreflight(
            baseVersionID: baseID, baseContentSHA256: base.contentSHA256,
            baseModelSHA256: base.modelSHA256 ?? "", review: review, rows: rows,
            conflicts: rows.filter { $0.status == "conflict" },
            unsupported: rows.filter { $0.status == "unsupported" })
    }

    /// Bounded, symlink-free package clone for read-only scratch preflight.
    nonisolated private static func copyCADTree(from source: URL, to destination: URL) throws {
        var pending = [(source, destination, 0)]
        var nodes = 0
        var bytes = 0
        let manager = FileManager.default
        let limit = 512 * 1_024 * 1_024
        while let (input, output, depth) = pending.popLast() {
            try Task.checkCancellation()
            guard depth <= 32 else { throw StudioCopyError.unsupportedKind }
            let values = try input.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw StudioCopyError.sourceChanged }
            try manager.createDirectory(at: output, withIntermediateDirectories: false)
            for child in try manager.contentsOfDirectory(at: input, includingPropertiesForKeys: nil) {
                try Task.checkCancellation()
                nodes += 1
                guard nodes <= 16_384 else { throw StudioCopyError.unsupportedKind }
                let info = try child.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey])
                guard info.isSymbolicLink != true,
                      child.standardizedFileURL.resolvingSymlinksInPath() == child.standardizedFileURL else {
                    throw StudioCopyError.sourceChanged
                }
                let target = output.appendingPathComponent(child.lastPathComponent)
                if info.isDirectory == true {
                    pending.append((child, target, depth + 1))
                } else {
                    guard info.isRegularFile == true, let size = info.fileSize, size >= 0, size <= limit - bytes else {
                        throw StudioCopyError.unsupportedKind
                    }
                    bytes += size
                    let anchored = try PersonalPreviewFile(root: input, url: child, maximumBytes: limit)
                    _ = try anchored.copy(to: target) { try Task.checkCancellation() }
                }
            }
        }
    }
}
#endif
