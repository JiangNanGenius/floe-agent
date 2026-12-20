// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CryptoKit
import FloeCore
import FloeModels
import FloeTools
import FloeCAD
import FloeElectronicsCore
import FloeManufacturingCore
import ZIPFoundation

nonisolated enum StudioDeliveryArea: String, Codable, Sendable, CaseIterable {
    case cad, cam, print, pcb
    static func choices(_ kind: PersonalContentKind) -> [Self] {
        switch kind {
        case .cad3D: [.cad, .print, .cam]
        case .cad2D: [.cad]
        case .electronics: [.pcb]
        case .printing: [.print]
        default: []
        }
    }
}

nonisolated struct StudioDeliveryRequest: Codable, Sendable, Equatable {
    let projectID: UUID
    let area: StudioDeliveryArea
    var boardID: UUID?
    var variant: String?
}

nonisolated struct StudioDeliveryReview: Codable, Sendable, Equatable {
    let request: StudioDeliveryRequest
    let revision: String
    var findings: [StudioDeliveryFinding]
    var repairs: [String] = []
    var blocked: Bool { findings.contains { $0.severity == .blocker } }
    var automatic: String? {
        let blockers = findings.filter { $0.severity == .blocker }
        switch request.area {
        case .pcb: return findings.contains { $0.repair == "restoreModel" } ? "restoreModel" : nil
        case .print: return !blockers.isEmpty && blockers.allSatisfy { $0.repair == "slice" } ? "slice" : nil
        case .cam: return !blockers.isEmpty && blockers.allSatisfy { $0.repair == "calculate" } ? "calculate" : nil
        case .cad: return nil
        }
    }
}

nonisolated struct StudioDeliveryBatch: Codable, Identifiable, Sendable, Equatable {
    struct Member: Codable, Identifiable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable { case file, report, archive }
        let kind: Kind
        let name: String
        let bytes: Int
        let sha256: String
        var id: String { kind.rawValue + "/" + name }
    }

    /// Restorable source snapshot captured under the same revision fence as
    /// the delivery. Legacy receipts omit this field and remain readable.
    struct Snapshot: Codable, Identifiable, Sendable, Equatable {
        let name: String
        let format: String
        let kind: PersonalContentKind
        let bytes: Int
        let sha256: String
        let projectID: UUID
        let sourceID: UUID
        let savedRevision: String
        let includesUnsaved: Bool
        var id: String { name }
    }

    static let receiptName = "receipt.json"
    static let snapshotDirectory = "snapshot"
    static let maximumReceiptBytes = 8 * 1_024 * 1_024
    static let maximumMemberBytes = 1_073_741_824
    static let maximumSnapshotBytes = 256 * 1_024 * 1_024
    static let maximumMembers = 40
    /// Unpinned drafts roll over at the newest 5 versions within 1 GiB.
    /// Formal deliverables and manually kept (`pinned`) versions are exempt.
    static let maximumDraftVersions = 5
    static let draftBudgetBytes = 1 << 30
    static let maximumNoteCharacters = 500

    let id: UUID
    let date: Date
    let review: StudioDeliveryReview
    let draft: Bool
    let members: [Member]
    let operationKey: String?
    let inputRevision: String?
    var pinned: Bool
    var note: String?
    var snapshot: Snapshot?
    /// Machine-readable reason when no snapshot could be attached (`overLimit`).
    var snapshotIssue: String?

    init(id: UUID, date: Date, review: StudioDeliveryReview, draft: Bool, members: [Member],
         operationKey: String?, inputRevision: String?, pinned: Bool = false,
         note: String? = nil, snapshot: Snapshot? = nil, snapshotIssue: String? = nil) {
        self.id = id
        self.date = date
        self.review = review
        self.draft = draft
        self.members = members
        self.operationKey = operationKey
        self.inputRevision = inputRevision
        self.pinned = pinned
        self.note = note
        self.snapshot = snapshot
        self.snapshotIssue = snapshotIssue
    }

    private enum CodingKeys: String, CodingKey {
        case id, date, review, draft, members, operationKey, inputRevision, pinned, note, snapshot, snapshotIssue
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        date = try values.decode(Date.self, forKey: .date)
        review = try values.decode(StudioDeliveryReview.self, forKey: .review)
        draft = try values.decode(Bool.self, forKey: .draft)
        members = try values.decode([Member].self, forKey: .members)
        operationKey = try values.decodeIfPresent(String.self, forKey: .operationKey)
        inputRevision = try values.decodeIfPresent(String.self, forKey: .inputRevision)
        pinned = try values.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        note = try values.decodeIfPresent(String.self, forKey: .note)
        snapshot = try values.decodeIfPresent(Snapshot.self, forKey: .snapshot)
        snapshotIssue = try values.decodeIfPresent(String.self, forKey: .snapshotIssue)
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(date, forKey: .date)
        try values.encode(review, forKey: .review)
        try values.encode(draft, forKey: .draft)
        try values.encode(members, forKey: .members)
        try values.encodeIfPresent(operationKey, forKey: .operationKey)
        try values.encodeIfPresent(inputRevision, forKey: .inputRevision)
        if pinned { try values.encode(pinned, forKey: .pinned) }
        try values.encodeIfPresent(note, forKey: .note)
        try values.encodeIfPresent(snapshot, forKey: .snapshot)
        try values.encodeIfPresent(snapshotIssue, forKey: .snapshotIssue)
    }

    var hasRestorableSnapshot: Bool { snapshot != nil }

    /// Legacy/cache root (`Caches/StudioDeliveries/<project>`). Retained for
    /// existing callers and pre-436 packages; formal batches live in
    /// `persistentRoot(_:)`.
    static func root(_ project: UUID) throws -> URL {
        try directory(project, persistent: false, create: true)
    }

    /// Durable Application Support root for formal deliverables and pinned versions.
    static func persistentRoot(_ project: UUID) throws -> URL {
        try directory(project, persistent: true, create: true)
    }

    static func root(_ project: UUID, draft: Bool) throws -> URL {
        try directory(project, persistent: !draft, create: true)
    }

    static func directory(_ project: UUID, persistent: Bool, create: Bool) throws -> URL {
        let manager = FileManager.default
        let support = try manager.url(for: persistent ? .applicationSupportDirectory : .cachesDirectory,
                                      in: .userDomainMask, appropriateFor: nil, create: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        let names = persistent ? ["FloeAgent", "StudioDeliveries", project.uuidString]
                               : ["StudioDeliveries", project.uuidString]
        var current = support
        for name in names {
            current.appendPathComponent(name, isDirectory: true)
            if create {
                try manager.createDirectory(at: current, withIntermediateDirectories: true)
            } else if !manager.fileExists(atPath: current.path) {
                continue
            }
            guard current.resolvingSymlinksInPath() == current else { throw PersonalContentError.invalidProject }
        }
        return current
    }

    static func load(_ project: UUID, id: UUID) throws -> Self {
        let persistent = try directory(project, persistent: true, create: false)
        let cached = try directory(project, persistent: false, create: false)
        var failure: Error?
        for base in [persistent, cached] {
            let receipt = base.appendingPathComponent(id.uuidString, isDirectory: true)
                .appendingPathComponent(receiptName)
            guard FileManager.default.fileExists(atPath: receipt.path) else { continue }
            do {
                let source = try PersonalPreviewFile(root: base, url: receipt, maximumBytes: maximumReceiptBytes)
                let batch = try JSONDecoder().decode(Self.self, from: source.data())
                try batch.validateReceipt(project: project, id: id)
                return batch
            } catch {
                failure = error
            }
        }
        throw failure ?? PersonalContentError.missingDocument
    }

    static func history(_ project: UUID, area: StudioDeliveryArea) throws -> [Self] {
        try all(project).filter { $0.review.request.area == area }
    }

    static func all(_ project: UUID) throws -> [Self] {
        let manager = FileManager.default
        var found: [UUID: Self] = [:]
        for persistent in [true, false] {
            let base = try directory(project, persistent: persistent, create: false)
            guard manager.fileExists(atPath: base.path) else { continue }
            for name in try manager.contentsOfDirectory(atPath: base.path) {
                guard let id = UUID(uuidString: name), found[id] == nil,
                      let batch = try? load(project, id: id) else { continue }
                found[id] = batch
            }
        }
        return found.values.sorted {
            $0.date == $1.date ? $0.id.uuidString > $1.id.uuidString : $0.date > $1.date
        }
    }

    /// Removes both durable formal/kept versions and cached drafts for a
    /// permanently deleted project. Missing roots are a successful no-op.
    static func purge(_ project: UUID) throws {
        var failure: Error?
        for persistent in [true, false] {
            let base = try directory(project, persistent: persistent, create: false)
            guard FileManager.default.fileExists(atPath: base.path) else { continue }
            do { try FileManager.default.removeItem(at: base) }
            catch { failure = error }
        }
        if let failure { throw failure }
    }

    private static func isDigest(_ value: String) -> Bool {
        value.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
    }

    private static func isMemberName(_ name: String) -> Bool {
        RunOutputFile.isValidDisplayName(name) && !name.contains(":")
            && !["", ".", "..", receiptName].contains(name)
    }

    func validateReceipt(project: UUID, id: UUID) throws {
        guard self.id == id, review.request.projectID == project,
              !review.revision.isEmpty, review.revision.utf8.count <= 256,
              draft || !review.blocked,
              members.count <= Self.maximumMembers,
              members.filter({ $0.kind == .archive }).count == members.filter({ $0.kind == .report }).count,
              members.filter({ $0.kind == .archive }).count <= 1,
              members.contains(where: { $0.kind == .file }) || snapshot != nil,
              Set(members.map(\.id)).count == members.count,
              (operationKey?.utf8.count ?? 0) <= 256, (inputRevision?.utf8.count ?? 0) <= 256,
              snapshot == nil || snapshotIssue == nil,
              snapshotIssue.map({ ["overLimit", "unsavedChanges", "expired"].contains($0) }) ?? true else {
            throw PersonalContentError.invalidProject
        }
        var total: Int64 = 0
        for member in members {
            guard Self.isMemberName(member.name), member.bytes > 0, member.bytes <= Self.maximumMemberBytes,
                  Self.isDigest(member.sha256),
                  Int64(member.bytes) <= Int64(Self.maximumMemberBytes) + 64 * 1_024 * 1_024 - total else {
                throw PersonalContentError.invalidProject
            }
            total += Int64(member.bytes)
        }
        if let note {
            guard !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  note.count <= Self.maximumNoteCharacters,
                  note.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw PersonalContentError.invalidProject
            }
        }
        if let snapshot {
            let format = (snapshot.name as NSString).pathExtension.lowercased()
            let validKind: Bool
            switch review.request.area {
            case .pcb: validKind = snapshot.kind == .electronics && format == "floeeda"
            case .cad: validKind = (snapshot.kind == .cad2D || snapshot.kind == .cad3D) && format == "floework"
            case .cam: validKind = snapshot.kind == .cad3D && format == "floework"
            case .print: validKind = (snapshot.kind == .printing || snapshot.kind == .cad3D) && format == "floework"
            }
            guard Self.isMemberName(snapshot.name), snapshot.name == "Source.\(format)",
                  snapshot.format == format, validKind,
                  snapshot.bytes > 0, snapshot.bytes <= Self.maximumSnapshotBytes,
                  Self.isDigest(snapshot.sha256), Self.isDigest(snapshot.savedRevision) || snapshot.savedRevision.utf8.count <= 256,
                  !snapshot.savedRevision.isEmpty, snapshot.projectID == project else {
                throw PersonalContentError.invalidProject
            }
        }
    }

    fileprivate func batchRoot() throws -> URL {
        let preferred = try Self.directory(review.request.projectID, persistent: !draft || pinned, create: false)
        if FileManager.default.fileExists(atPath: preferred.appendingPathComponent(id.uuidString, isDirectory: true).path) {
            return preferred
        }
        return try Self.directory(review.request.projectID, persistent: draft && !pinned, create: false)
    }

    func verified(_ member: Member) throws -> URL {
        guard Self.isMemberName(member.name), member.bytes > 0, member.bytes <= Self.maximumMemberBytes,
              Self.isDigest(member.sha256),
              members.contains(where: { $0.id == member.id && $0.sha256 == member.sha256 && $0.bytes == member.bytes }) else {
            throw PersonalContentError.invalidProject
        }
        let root = try batchRoot()
        let directory = member.kind == .file ? "files" : "package"
        let url = root.appendingPathComponent(id.uuidString).appendingPathComponent(directory).appendingPathComponent(member.name)
        let file = try PersonalPreviewFile(root: root, url: url, maximumBytes: Self.maximumMemberBytes)
        guard file.identity.size == member.bytes else { throw PersonalContentError.changedDocument }
        try file.verifyHash(member.sha256)
        return url
    }

    func verifiedSnapshot() throws -> (Snapshot, URL) {
        guard let snapshot,
              Self.isMemberName(snapshot.name), snapshot.projectID == review.request.projectID,
              snapshot.bytes > 0, snapshot.bytes <= Self.maximumSnapshotBytes, Self.isDigest(snapshot.sha256) else {
            throw PersonalContentError.invalidProject
        }
        let root = try batchRoot()
        let url = root.appendingPathComponent(id.uuidString)
            .appendingPathComponent(Self.snapshotDirectory, isDirectory: true)
            .appendingPathComponent(snapshot.name)
        let file = try PersonalPreviewFile(root: root, url: url, maximumBytes: Self.maximumSnapshotBytes)
        guard file.identity.size == snapshot.bytes else { throw PersonalContentError.changedDocument }
        try file.verifyHash(snapshot.sha256)
        try StudioDeliverySnapshotCodec.verify(snapshot, data: file.data())
        return (snapshot, url)
    }

    /// Re-verifies every member, the standalone report against the ZIP
    /// manifest, and the restorable snapshot before comparison, restore or
    /// status reporting.
    func verifyAll() async throws {
        let files = members.filter { $0.kind == .file }
        let zip = try await personalPreviewOffMain { () -> URL? in
            for member in files { _ = try verified(member) }
            if snapshot != nil { _ = try verifiedSnapshot() }
            return try members.first(where: { $0.kind == .archive }).map { try verified($0) }
        }
        guard let zip else { return }
        let manifest = try await StudioDeliveryPackage.inspectManifest(zip)
        guard manifest.projectID == review.request.projectID, manifest.revision == review.revision,
              manifest.draft == draft, manifest.findings == review.findings, manifest.repairs == review.repairs,
              manifest.files.count == files.count else { throw PersonalContentError.changedDocument }
        let byName = Dictionary(uniqueKeysWithValues: files.map { ($0.name, $0) })
        for entry in manifest.files {
            guard let member = byName[entry.name], member.bytes == entry.bytes, member.sha256 == entry.sha256 else {
                throw PersonalContentError.changedDocument
            }
        }
        if let report = members.first(where: { $0.kind == .report }) {
            let digest = try await personalPreviewOffMain { () -> (Int64, String) in
                let url = try verified(report)
                let source = try PersonalPreviewFile(root: url.deletingLastPathComponent(), url: url,
                                                     maximumBytes: Self.maximumMemberBytes)
                return (source.identity.size, try source.sha256())
            }
            guard digest.0 == manifest.report.bytes, digest.1 == manifest.report.sha256 else {
                throw PersonalContentError.changedDocument
            }
        }
    }
}

/// Bounded capture and structural ownership verification for delivery snapshots.
nonisolated enum StudioDeliverySnapshotCodec {
    static let portableName = "Source.floework"
    static let electronicsName = "Source.floeeda"
    private static let maximumPackageNodes = 16_384
    private static let maximumPackageBytes = 512 * 1_024 * 1_024

    nonisolated static func verify(_ snapshot: StudioDeliveryBatch.Snapshot, data: Data) throws {
        switch snapshot.format {
        case "floework":
            let archive = try Archive(data: data, accessMode: .read)
            guard let entry = archive["Project.json"], entry.type == .file, entry.uncompressedSize <= 8192 else {
                throw PersonalContentError.invalidProject
            }
            var bytes = Data()
            let crc = try archive.extract(entry, bufferSize: 8192) { chunk in
                guard bytes.count + chunk.count <= 8192 else { throw PersonalContentError.invalidProject }
                bytes.append(chunk)
            }
            guard crc == entry.checksum else { throw PersonalContentError.invalidProject }
            let header = try JSONDecoder().decode(PortableWorkArchive.Header.self, from: bytes)
            let expectedKind: PersonalContentKind = snapshot.kind == .printing ? .cad3D : snapshot.kind
            guard header.schema == 1, header.sourceID == snapshot.sourceID, header.kind == expectedKind else {
                throw PersonalContentError.invalidProject
            }
        case "floeeda":
            let envelope = try EDAExchange.decodeEnvelope(data)
            guard envelope.project.id == snapshot.sourceID else { throw PersonalContentError.invalidProject }
        default:
            throw PersonalContentError.invalidProject
        }
    }

    @MainActor static func capture(record: PersonalContentRecord, directory: URL, area: StudioDeliveryArea,
                                   review: StudioDeliveryReview, into stage: URL) async throws -> StudioDeliveryBatch.Snapshot? {
        try Task.checkCancellation()
        let folder = stage.appendingPathComponent(StudioDeliveryBatch.snapshotDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        switch area {
        case .pcb:
            let saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
            try saved.validate()
            let exported: (data: Data, revision: UInt64)
            do { exported = try await PersonalContentService.shared.projectSnapshot(record) }
            catch PersonalContentPreviewError.tooLarge { return nil }
            catch PersonalFileActionError.tooLarge { return nil }
            guard exported.data.count <= StudioDeliveryBatch.maximumSnapshotBytes else { return nil }
            try await personalPreviewOffMain {
                let envelope = try EDAExchange.decodeEnvelope(exported.data)
                guard envelope.project.id == record.id else { throw PersonalContentError.changedDocument }
            }
            let latest = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
            guard latest.digest == saved.digest else { throw PersonalContentError.changedDocument }
            let target = folder.appendingPathComponent(electronicsName)
            try exported.data.write(to: target, options: .withoutOverwriting)
            return try await personalPreviewOffMain {
                try makeSnapshot(name: electronicsName, format: "floeeda", kind: .electronics,
                                 projectID: record.id, sourceID: record.id, savedRevision: saved.digest,
                                 includesUnsaved: true, stage: stage, target: target)
            }
        case .cad, .cam, .print:
            return try await capturePortable(record: record, directory: directory, review: review, stage: stage, folder: folder)
        }
    }

    @MainActor private static func capturePortable(record: PersonalContentRecord, directory: URL, review: StudioDeliveryReview,
                                        stage: URL, folder: URL) async throws -> StudioDeliveryBatch.Snapshot? {
        let cadURL = directory.appendingPathComponent("Document.floecad")
        let target = folder.appendingPathComponent(portableName)
        // A standalone print layout has no CAD package yet; the canonical
        // portable exporter creates the editable CAD shell without touching
        // any live CAD session.
        if record.kind == .printing, !FileManager.default.fileExists(atPath: cadURL.path) {
            do {
                let revision = try await PortableWorkOriginal.export(record, sourceID: record.id, target: target)
                return try makeSnapshot(name: portableName, format: "floework", kind: .cad3D,
                                        projectID: record.id, sourceID: record.id, savedRevision: revision,
                                        includesUnsaved: true, stage: stage, target: target)
            } catch PersonalFileActionError.tooLarge {
                return nil
            }
        }
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        guard !document.isClosed,
              document.url.standardizedFileURL == directory.appendingPathComponent("Document.floecad").standardizedFileURL else {
            throw PersonalContentError.changedDocument
        }
        let revision = document.revision
        let changeCount = document.exchangeChangeCount
        let savedRevision = document.contentSHA256
        let unsaved = document.hasUnsavedChanges
        guard let identity = await FloeCADDocument.storedIdentity(at: document.url),
              identity.contentSHA256 == savedRevision else { throw PersonalContentError.changedDocument }

        let disk = PrintProjectDisk(root: directory.appendingPathComponent("Printing"))
        let printDocument = try await disk.hasManifest() ? try await disk.load() : nil
        if let printDocument { guard printDocument.projectID == record.id else { throw PersonalContentError.changedDocument } }

        let work = stage.appendingPathComponent(".snapshot-work", isDirectory: true)
        let content = work.appendingPathComponent("Content", isDirectory: true)
        try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        try await personalPreviewOffMain {
            try copyPackage(from: directory.appendingPathComponent("Document.floecad"),
                            to: content.appendingPathComponent("Document.floecad"))
        }
        if let printDocument {
            try await copyPrint(printDocument, from: disk, to: content.appendingPathComponent("Printing"), projectID: record.id)
        }
        if try await personalPreviewOffMain({ try ManufacturingSessions.portableSetupRevision(in: directory) }) != "--" {
            try await ManufacturingSessions.copySetup(from: directory, to: content, newID: record.id)
        }
        guard let copied = await FloeCADDocument.storedIdentity(at: content.appendingPathComponent("Document.floecad")),
              copied.contentSHA256 == savedRevision,
              let after = await FloeCADDocument.storedIdentity(at: document.url), after.contentSHA256 == savedRevision,
              document.revision == revision, document.exchangeChangeCount == changeCount,
              document.hasUnsavedChanges == unsaved else { throw PersonalContentError.changedDocument }
        if let printDocument {
            guard try await disk.load().revision == printDocument.revision else { throw PersonalContentError.changedDocument }
        }
        let header = PortableWorkArchive.Header(schema: 1, kind: record.kind == .cad2D ? .cad2D : .cad3D,
                                                sourceID: record.id, contentID: record.id, title: record.title)
        do {
            try await personalPreviewOffMain {
                try PortableWorkArchive.pack(header, folder: work, target: target)
            }
        } catch PersonalFileActionError.tooLarge {
            return nil
        }
        let savedToken = printDocument.map { "\(savedRevision):print:\($0.revision)" } ?? savedRevision
        return try await personalPreviewOffMain {
            try makeSnapshot(name: portableName, format: "floework",
                             kind: record.kind == .cad2D ? .cad2D : .cad3D,
                             projectID: record.id, sourceID: record.id, savedRevision: savedToken,
                             includesUnsaved: !unsaved, stage: stage, target: target)
        }
    }

    nonisolated private static func makeSnapshot(name: String, format: String, kind: PersonalContentKind, projectID: UUID,
                                     sourceID: UUID, savedRevision: String, includesUnsaved: Bool,
                                     stage: URL, target: URL) throws -> StudioDeliveryBatch.Snapshot {
        let file = try PersonalPreviewFile(root: stage, url: target, maximumBytes: StudioDeliveryBatch.maximumSnapshotBytes)
        let snapshot = StudioDeliveryBatch.Snapshot(
            name: name, format: format, kind: kind, bytes: Int(file.identity.size), sha256: try file.sha256(),
            projectID: projectID, sourceID: sourceID, savedRevision: savedRevision, includesUnsaved: includesUnsaved)
        try verify(snapshot, data: file.data())
        return snapshot
    }

    nonisolated private static func copyPackage(from source: URL, to destination: URL) throws {
        var pending = [(source, destination, 0)]
        var nodes = 0
        var bytes: Int64 = 0
        let manager = FileManager.default
        while let (input, output, depth) = pending.popLast() {
            try Task.checkCancellation()
            guard depth <= 32 else { throw PersonalFileActionError.tooLarge }
            let values = try input.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw PersonalContentError.invalidProject }
            try manager.createDirectory(at: output, withIntermediateDirectories: false)
            for child in try manager.contentsOfDirectory(at: input, includingPropertiesForKeys: nil) {
                try Task.checkCancellation()
                nodes += 1
                guard nodes <= maximumPackageNodes else { throw PersonalFileActionError.tooLarge }
                let info = try child.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey])
                guard info.isSymbolicLink != true,
                      child.standardizedFileURL.resolvingSymlinksInPath() == child.standardizedFileURL else {
                    throw PersonalContentError.invalidProject
                }
                let target = output.appendingPathComponent(child.lastPathComponent)
                if info.isDirectory == true {
                    pending.append((child, target, depth + 1))
                } else {
                    guard info.isRegularFile == true, let size = info.fileSize, size >= 0,
                          size <= maximumPackageBytes - Int(bytes) else { throw PersonalFileActionError.tooLarge }
                    let anchored = try PersonalPreviewFile(root: input, url: child, maximumBytes: maximumPackageBytes)
                    bytes += anchored.identity.size
                    guard bytes <= maximumPackageBytes else { throw PersonalFileActionError.tooLarge }
                    _ = try anchored.copy(to: target) { try Task.checkCancellation() }
                }
            }
        }
    }

    @MainActor private static func copyPrint(_ frozen: PrintProjectDocument, from source: PrintProjectDisk,
                                  to root: URL, projectID: UUID) async throws {
        let disk = PrintProjectDisk(root: root)
        var next = frozen
        next.clearTopLevelResult()
        next.plates = next.plates?.map { plate in
            var copy = plate
            copy.clearResult()
            return copy
        }
        var objects = frozen.objects ?? frozen.meshAsset.map {
            [PrintObjectDocument(plateID: frozen.plateID, name: frozen.meshName ?? "Model", meshAsset: $0)]
        } ?? []
        guard objects.count <= 200 else { throw PersonalFileActionError.tooLarge }
        var stored = Set<String>()
        var bytes = 0
        for index in objects.indices {
            let mesh = try await source.meshAsset(objects[index].meshAsset)
            if stored.insert(objects[index].meshAsset).inserted { bytes += mesh.positions.count * 4 }
            guard bytes <= maximumPackageBytes else { throw PersonalFileActionError.tooLarge }
            objects[index].meshAsset = try await disk.storeMesh(mesh)
        }
        if var provenance = next.sourceSnapshot {
            for asset in [provenance.geometryAsset, provenance.initialPlacement?.geometryAsset].compactMap({ $0 }) {
                guard stored.insert(asset).inserted else { continue }
                let mesh = try await source.meshAsset(asset)
                bytes += mesh.positions.count * 4
                guard bytes <= maximumPackageBytes, try await disk.storeMesh(mesh) == asset else {
                    throw PersonalContentError.changedDocument
                }
            }
            if frozen.cadAttached == true {
                provenance.sourceDocumentID = "cad:" + projectID.uuidString
                provenance.sourceOwnerID = projectID.uuidString
                provenance.sourceLocator = "CAD/" + projectID.uuidString
                provenance.workspaceID = nil
                provenance.conversationID = nil
                next.sourceSnapshot = provenance
            }
        }
        next.objects = objects
        next.meshAsset = objects.first(where: { $0.plateID == next.plateID })?.meshAsset
        next.meshName = objects.first(where: { $0.plateID == next.plateID })?.name
        try await disk.create(next)
        try? FileManager.default.removeItem(at: root.appendingPathComponent(".print.lock"))
    }
}

nonisolated struct StudioDeliveryComparison: Sendable, Equatable {
    struct Section: Sendable, Equatable, Identifiable {
        enum Category: String, Sendable, CaseIterable {
            case parameters, assets, operations, issues, files
        }
        let category: Category
        var lines: [String]
        var totalChanges: Int
        var id: String { category.rawValue }
    }

    let projectID: UUID
    let baseID: UUID
    let targetID: UUID
    var sections: [Section]
    var notes: [String]
    var totalChanges: Int { sections.reduce(0) { $0 + $1.totalChanges } }
}

@MainActor final class StudioDeliveryCenter {
    static let shared = StudioDeliveryCenter()
    typealias Fence = @MainActor @Sendable () async throws -> Void
    enum Action: Sendable { case review, repair, deliver(draft: Bool) }
    struct Result: Sendable {
        var review: StudioDeliveryReview
        var batch: StudioDeliveryBatch?
        var reused: Bool = false
    }
    private var active = Set<UUID>()

    func perform(_ action: Action, request: StudioDeliveryRequest, expected: String?, record: PersonalContentRecord,
                 directory: URL, operationKey: String? = nil, fence: @escaping Fence) async throws -> Result {
        try validate(request: request, record: record)
        let id = record.id
        guard active.insert(id).inserted else { throw PersonalFileActionError.busy }
        defer { active.remove(id) }
        let use = try PersonalLibraryFileActions.acquireUse(id: id, directory: directory)
        defer { use.release() }
        let job = Job(request: request, record: record, directory: directory, fence: fence)
        var review = try await job.inspect()
        if case .review = action { return Result(review: review) }
        if case .deliver(let draft) = action, let operationKey {
            let prior = try await personalPreviewOffMain {
                try StudioDeliveryBatch.history(id, area: request.area).first { $0.operationKey == operationKey }
            }
            if let prior {
                guard prior.review.request == request, prior.inputRevision == expected,
                      prior.review.revision == review.revision, prior.draft == draft,
                      prior.review.findings == review.findings else { throw PersonalContentError.changedDocument }
                try await prior.verifyAll()
                try await job.check(review.revision)
                return Result(review: prior.review, batch: prior)
            }
        }
        guard expected == review.revision else { throw PersonalContentError.changedDocument }

        // A request can regenerate derived data only. Never infer an approval
        // for another edit from a finding, filenames, model text or a retry.
        var seen = Set<String>()
        for _ in 0..<3 {
            guard let fix = review.automatic, seen.insert(fix + review.revision).inserted else { break }
            try await job.check(review.revision)
            let before = review.findings.filter { $0.repair != nil }.count
            let note: String?
            do { note = try await job.repair(fix, revision: review.revision, findings: review.findings) }
            catch is CancellationError { throw CancellationError() }
            catch {
                try await fence()
                var current = try await job.inspect()
                current.repairs = review.repairs
                current.findings.append(.init("repairFailed", .blocker, request.area.rawValue, nil,
                    "自动处理未完成，请打开工程检查。", "Automatic repair did not finish. Check the project."))
                review = current
                break
            }
            guard let note else { break }
            var next = try await job.inspect()
            next.repairs = review.repairs + [note]
            review = next
            if next.findings.filter({ $0.repair != nil }).count >= before { break }
        }
        guard case .deliver(let draft) = action, draft || !review.blocked else { return Result(review: review) }
        // An unchanged revision delivered again under a new call re-verifies
        // and reuses the existing successful package instead of minting a
        // duplicate ZIP/report. A formal handoff never reuses a draft.
        if let existing = try await reusableBatch(request: request, review: review, draft: draft) {
            try await existing.verifyAll()
            try await job.check(review.revision)
            return Result(review: review, batch: existing, reused: true)
        }
        return try await job.package(review, draft: draft, operationKey: operationKey, inputRevision: expected, note: nil, pinned: false)
    }

    private func reusableBatch(request: StudioDeliveryRequest, review: StudioDeliveryReview,
                               draft: Bool) async throws -> StudioDeliveryBatch? {
        let project = request.projectID, area = request.area
        let saved = try await personalPreviewOffMain { try StudioDeliveryBatch.history(project, area: area) }
        let findingIDs = review.findings.map(\.id)
        return saved.first { candidate in
            // A kept snapshot is a restore point, never a delivered package.
            guard candidate.members.contains(where: { $0.kind == .archive }),
                  candidate.members.contains(where: { $0.kind == .report }) else { return false }
            return StudioDeliveryReuse.canReuse(
                candidateDraft: candidate.draft, candidateBlocked: candidate.review.blocked,
                candidateRequestMatches: candidate.review.request == request,
                candidateRevision: candidate.review.revision,
                candidateFindingIDs: candidate.review.findings.map(\.id),
                candidateRepairs: candidate.review.repairs,
                requestedDraft: draft, revision: review.revision,
                findingIDs: findingIDs, repairs: review.repairs)
        }
    }

    /// Manually keeps the current saved engineering state (with a restorable
    /// snapshot and review receipt) even when no production package is exported.
    func keepVersion(request: StudioDeliveryRequest, note: String?, record: PersonalContentRecord,
                     directory: URL, fence: @escaping Fence) async throws -> StudioDeliveryBatch {
        try validate(request: request, record: record)
        let cleanNote = try Self.validatedNote(note)
        let id = record.id
        guard active.insert(id).inserted else { throw PersonalFileActionError.busy }
        defer { active.remove(id) }
        let use = try PersonalLibraryFileActions.acquireUse(id: id, directory: directory)
        defer { use.release() }
        let job = Job(request: request, record: record, directory: directory, fence: fence)
        let review = try await job.inspect()
        // A kept version is a pinned recovery point, not a production release.
        let result = try await job.package(review, draft: true, operationKey: nil, inputRevision: review.revision,
                                           note: cleanNote, pinned: true, snapshotOnly: true)
        guard let batch = result.batch else { throw StudioDeliveryCenterError.snapshotUnavailable }
        return batch
    }

    func setPinned(_ batch: StudioDeliveryBatch, pinned: Bool, note: String? = nil) async throws -> StudioDeliveryBatch {
        let project = batch.review.request.projectID
        guard active.insert(project).inserted else { throw PersonalFileActionError.busy }
        defer { active.remove(project) }
        let cleanNote = try Self.validatedNote(note ?? batch.note)
        var current = try await personalPreviewOffMain { try StudioDeliveryBatch.load(project, id: batch.id) }
        guard current.review.revision == batch.review.revision, current.draft == batch.draft else {
            throw PersonalContentError.changedDocument
        }
        try await current.verifyAll()
        let targetPersistent = !current.draft || pinned
        let targetBase = try StudioDeliveryBatch.directory(project, persistent: targetPersistent, create: true)
        let sourceBase = try current.batchRoot()
        let sourceFolder = sourceBase.appendingPathComponent(current.id.uuidString, isDirectory: true)
        let targetFolder = targetBase.appendingPathComponent(current.id.uuidString, isDirectory: true)
        let manager = FileManager.default
        guard sourceFolder.resolvingSymlinksInPath() == sourceFolder else { throw PersonalContentError.invalidProject }
        if sourceFolder.standardizedFileURL != targetFolder.standardizedFileURL {
            guard !manager.fileExists(atPath: targetFolder.path) else { throw PersonalContentError.changedDocument }
            try manager.moveItem(at: sourceFolder, to: targetFolder)
        }
        current.pinned = pinned
        current.note = cleanNote
        do {
            let data = try JSONEncoder().encode(current)
            guard data.count <= StudioDeliveryBatch.maximumReceiptBytes else { throw PersonalFileActionError.tooLarge }
            let receipt = targetFolder.appendingPathComponent(StudioDeliveryBatch.receiptName)
            try current.validateReceipt(project: project, id: current.id)
            try data.write(to: receipt, options: .atomic)
            return current
        } catch {
            if sourceFolder.standardizedFileURL != targetFolder.standardizedFileURL,
               manager.fileExists(atPath: targetFolder.path), !manager.fileExists(atPath: sourceFolder.path) {
                try? manager.moveItem(at: targetFolder, to: sourceFolder)
            }
            throw error
        }
    }

    /// Compares two verified batches: object/feature parameters, assets,
    /// machining/print operations, review findings and deliverable files.
    func compare(_ base: StudioDeliveryBatch, _ target: StudioDeliveryBatch) async throws -> StudioDeliveryComparison {
        let project = base.review.request.projectID
        guard target.review.request.projectID == project else { throw StudioProjectHistory.HistoryError.foreignProject }
        let older = try await personalPreviewOffMain { try StudioDeliveryBatch.load(project, id: base.id) }
        let newer = try await personalPreviewOffMain { try StudioDeliveryBatch.load(project, id: target.id) }
        try await older.verifyAll()
        try await newer.verifyAll()
        let ordered = older.date <= newer.date ? (older, newer) : (newer, older)
        let (first, second) = ordered
        var sections: [StudioDeliveryComparison.Section] = []
        var notes: [String] = []

        if let a = first.snapshot, let b = second.snapshot {
            let (_, urlA) = try first.verifiedSnapshot()
            let (_, urlB) = try second.verifiedSnapshot()
            if a.sha256 == b.sha256 {
                for category in [StudioDeliveryComparison.Section.Category.parameters, .assets, .operations] {
                    sections.append(.init(category: category, lines: [], totalChanges: 0))
                }
            } else if a.format == b.format {
                let comparison = try await personalPreviewOffMain {
                    let dataA = try PersonalPreviewFile(root: urlA.deletingLastPathComponent(), url: urlA,
                                                        maximumBytes: StudioDeliveryBatch.maximumSnapshotBytes).data()
                    return try StudioConflictComparator.compare(original: dataA, working: urlB, kind: a.kind,
                                                                limit: StudioDeliveryBatch.maximumSnapshotBytes)
                }
                if case .unsupported(let reason) = comparison.availability {
                    notes.append(reason)
                    for category in [StudioDeliveryComparison.Section.Category.parameters, .assets, .operations] {
                        sections.append(.init(category: category, lines: [], totalChanges: 0))
                    }
                } else {
                    for category in [StudioDeliveryComparison.Section.Category.parameters, .assets, .operations] {
                        let section = comparison.sections.first(where: { $0.category.rawValue == category.rawValue })
                        sections.append(.init(category: category, lines: section?.lines ?? [],
                                              totalChanges: section?.totalChanges ?? 0))
                    }
                    notes.append(contentsOf: comparison.notes)
                }
            } else {
                notes.append(IDELanguageRunText.t("两个版本的工程快照格式不同，无法逐项比较。",
                                                  "The two versions use different snapshot formats and can't be compared item by item."))
            }
        } else {
            notes.append(IDELanguageRunText.t("较早的交付包未包含工程快照，仅比较检查问题与交付文件；新生成的版本会自动关联快照。",
                                              "An earlier package has no project snapshot, so only findings and deliverable files are compared. New versions include a snapshot."))
        }

        sections.append(contentsOf: Self.compareFindings(first.review, second.review))
        sections.append(Self.compareFiles(first, second))
        return StudioDeliveryComparison(projectID: project, baseID: first.id, targetID: second.id,
                                        sections: sections, notes: notes)
    }

    /// Restores a verified snapshot into a brand-new independent Space project.
    /// The original project and its files are never overwritten.
    @discardableResult
    func restoreSnapshot(_ batch: StudioDeliveryBatch, title: String? = nil,
                         fence: @escaping Fence = {}) async throws -> PersonalContentRecord {
        let project = batch.review.request.projectID
        guard active.insert(project).inserted else { throw PersonalFileActionError.busy }
        defer { active.remove(project) }
        let verified = try await personalPreviewOffMain { try StudioDeliveryBatch.load(project, id: batch.id) }
        try await verified.verifyAll()
        let (snapshot, url) = try verified.verifiedSnapshot()
        let library = try await PersonalContentService.shared.library()
        let original = try? await library.resolve(project)
        let folders = original?.record.folders ?? []
        try await fence()
        let scratch = try FloeScratch.makeDirectory(purpose: "delivery-restore")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent(snapshot.name)
        _ = try await personalPreviewOffMain {
            let anchored = try PersonalPreviewFile(root: url.deletingLastPathComponent(), url: url,
                                                   maximumBytes: StudioDeliveryBatch.maximumSnapshotBytes)
            let digest = try anchored.copy(to: copy) { try Task.checkCancellation() }
            guard digest == snapshot.sha256 else { throw PersonalContentError.changedDocument }
            try StudioDeliverySnapshotCodec.verify(snapshot, data: anchored.data())
        }
        let restored: PersonalContentRecord
        switch snapshot.format {
        case "floework":
            restored = try await PortableWorkOriginal.restore(file: copy, folders: folders).0
        case "floeeda":
            restored = try await PersonalContentService.shared.importFile(copy, folders: folders)
        default:
            throw PersonalContentError.invalidProject
        }
        guard restored.id != project else { throw PersonalContentError.changedDocument }
        try await fence()
        if let title {
            let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.count <= 200, !clean.contains("/"), !clean.contains("\\"), !clean.contains(":") else {
                throw PersonalContentError.invalidName
            }
            try await library.markChanged(restored.id, title: clean)
            return try await library.resolve(restored.id).record
        }
        return restored
    }

    private static func validatedNote(_ note: String?) throws -> String? {
        guard let note else { return nil }
        let clean = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        guard clean.count <= StudioDeliveryBatch.maximumNoteCharacters,
              clean.rangeOfCharacter(from: .controlCharacters) == nil else { throw PersonalContentError.invalidProject }
        return clean
    }

    private func validate(request: StudioDeliveryRequest, record: PersonalContentRecord) throws {
        guard request.projectID == record.id, StudioDeliveryArea.choices(record.kind).contains(request.area),
              request.area == .pcb || (request.boardID == nil && request.variant == nil),
              (request.variant?.utf8.count ?? 0) <= 128 else { throw PersonalContentError.invalidProject }
    }

    private static func compareFindings(_ a: StudioDeliveryReview, _ b: StudioDeliveryReview)
        -> [StudioDeliveryComparison.Section] {
        struct Key: Hashable { let area: String; let code: String; let objectID: UUID? }
        func key(_ item: StudioDeliveryFinding) -> Key { Key(area: item.area, code: item.code, objectID: item.objectID) }
        func describe(_ item: StudioDeliveryFinding) -> String {
            let tag = item.severity == .blocker ? IDELanguageRunText.t("阻碍", "Blocker")
                : IDELanguageRunText.t("提醒", "Warning")
            return "[\(tag)] \(IDELanguageRunText.t(item.zh, item.en))"
        }
        let old = Dictionary(a.findings.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        let new = Dictionary(b.findings.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        var lines: [String] = []
        for (k, item) in new where old[k] == nil {
            lines.append("+ " + describe(item))
        }
        for (k, item) in old where new[k] == nil {
            lines.append("− " + describe(item))
        }
        for (k, item) in new {
            if let prior = old[k], prior.severity != item.severity {
                lines.append("∆ " + describe(item))
            }
        }
        let oldRepairs = Set(a.repairs)
        for repair in b.repairs where !oldRepairs.contains(repair) {
            lines.append("+ " + IDELanguageRunText.t("已修复：", "Repaired: ") + repair)
        }
        return [.init(category: .issues, lines: lines, totalChanges: lines.count)]
    }

    private static func compareFiles(_ a: StudioDeliveryBatch, _ b: StudioDeliveryBatch)
        -> StudioDeliveryComparison.Section {
        let old = Dictionary(a.members.filter { $0.kind == .file }.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let new = Dictionary(b.members.filter { $0.kind == .file }.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var lines: [String] = []
        for name in Set(old.keys).union(new.keys).sorted() {
            let x = old[name], y = new[name]
            let oldSize = x.map { ByteCountFormatter.string(fromByteCount: Int64($0.bytes), countStyle: .file) } ?? "–"
            let newSize = y.map { ByteCountFormatter.string(fromByteCount: Int64($0.bytes), countStyle: .file) } ?? "–"
            if x == nil {
                lines.append("+ \(name) (\(newSize))")
            } else if y == nil {
                lines.append("− \(name) (\(oldSize))")
            } else if x!.sha256 != y!.sha256 || x!.bytes != y!.bytes {
                lines.append("∆ \(name) (\(oldSize) → \(newSize))")
            }
        }
        if a.snapshot?.sha256 != b.snapshot?.sha256 {
            let label = IDELanguageRunText.t("工程快照", "Project snapshot")
            if a.snapshot == nil { lines.append("+ \(label)") }
            else if b.snapshot == nil { lines.append("− \(label)") }
            else { lines.append("∆ \(label)") }
        }
        return .init(category: .files, lines: lines, totalChanges: lines.count)
    }

    @MainActor private struct Job {
        let request: StudioDeliveryRequest
        let record: PersonalContentRecord
        let directory: URL
        let fence: Fence
        var area: String { request.area.rawValue }

        func revision() async throws -> String {
            try Task.checkCancellation()
            try await fence()
            let input: String
            switch request.area {
            case .cad, .cam:
                input = try await StudioCADDelivery.fingerprint(record: record, directory: directory, area: area)
            case .pcb:
                input = try await StudioPCBDelivery.fingerprint(record: record, directory: directory)
            case .print:
                input = try await StudioPrintDelivery.fingerprint(record, directory)
            }
            return StudioToolOutput.hash(try StudioToolOutput.data(request) + Data(input.utf8))
        }

        func check(_ expected: String) async throws {
            guard try await revision() == expected else { throw PersonalContentError.changedDocument }
            try await fence()
            try Task.checkCancellation()
        }

        func inspect() async throws -> StudioDeliveryReview {
            let token = try await revision()
            let issues: [StudioDeliveryFinding]
            switch request.area {
            case .cad, .cam:
                issues = try await StudioCADDelivery.inspect(record: record, directory: directory, area: area)
            case .pcb:
                issues = try await StudioPCBDelivery.inspect(record: record, directory: directory,
                    boardID: request.boardID, variant: request.variant)
            case .print:
                issues = try await StudioPrintDelivery.inspect(record, directory)
            }
            try await check(token)
            return .init(request: request, revision: token, findings: issues)
        }

        func repair(_ fix: String, revision: String, findings: [StudioDeliveryFinding]) async throws -> String? {
            switch (request.area, fix) {
            case (.pcb, "restoreModel"):
                let count = try await StudioPCBDelivery.restoreModels(record: record, directory: directory)
                guard count > 0 else { return nil }
                return IDELanguageRunText.t("从工程恢复了 \(count) 个模型", "Restored \(count) embedded models")
            case (.print, "slice"):
                guard let session = try await StudioPrintDelivery.session(record, directory) else { return nil }
                try await check(revision)
                guard !session.cadSourceNeedsUpdate, !session.hasUnsavedSettings else { throw PersonalContentError.changedDocument }
                let plates = Set(findings.filter { $0.repair == "slice" }.compactMap(\.objectID))
                try await session.regenerateForDelivery(plates)
                try await PersonalContentService.shared.library().markChanged(record.id)
                return IDELanguageRunText.t("按原排版和参数重新切片", "Re-sliced with the saved layout and settings")
            case (.cam, "calculate"):
                let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
                guard let model = try ManufacturingSessions.readExistingCAD(document: document,
                    directory: directory.appendingPathComponent("Manufacturing"), ownerID: record.id),
                    !model.isBusy, !model.requiresSourceUpdate else { return nil }
                try await ManufacturingSessions.validateCADSource(document: document, model: model, ownerID: record.id)
                try await check(revision)
                _ = try await model.calculateAndWait()
                try await PersonalContentService.shared.library().markChanged(record.id)
                return IDELanguageRunText.t("按原工序重新计算刀路", "Recalculated the saved operations")
            default: return nil
            }
        }

        func package(_ review: StudioDeliveryReview, draft: Bool, operationKey: String?, inputRevision: String?,
                     note: String?, pinned: Bool, snapshotOnly: Bool = false) async throws -> Result {
            typealias Batch = StudioDeliveryBatch
            let persistent = !draft || pinned
            let root = try StudioDeliveryBatch.directory(record.id, persistent: persistent, create: true)
            let id = UUID(), manager = FileManager.default
            let stage = root.appendingPathComponent("." + id.uuidString, isDirectory: true)
            let files = stage.appendingPathComponent("files", isDirectory: true)
            let package = stage.appendingPathComponent("package", isDirectory: true)
            try manager.createDirectory(at: stage, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: stage) }
            try await check(review.revision)
            let exported: (urls: [URL], archive: URL)?
            if snapshotOnly {
                exported = nil
            } else {
                try manager.createDirectory(at: files, withIntermediateDirectories: false)
                try manager.createDirectory(at: package, withIntermediateDirectories: false)
                let urls: [URL]
                switch request.area {
                case .cad, .cam:
                    urls = try await StudioCADDelivery.export(record: record, directory: directory, area: area, destination: files, draft: draft)
                case .pcb:
                    urls = try await StudioPCBDelivery.export(record: record, directory: directory, boardID: request.boardID,
                        variant: request.variant, destination: files, draft: draft)
                case .print:
                    urls = try await StudioPrintDelivery.export(record, directory, files, draft: draft)
                }
                guard !urls.isEmpty else { return Result(review: review) }
                try await check(review.revision)
                let built = try await StudioDeliveryPackage.build(files: urls, destination: package, title: record.title,
                    projectID: record.id, revision: review.revision, draft: draft, findings: review.findings, repairs: review.repairs)
                try await StudioDeliveryPackage.verify(built)
                exported = (urls, built)
            }
            let urls = exported?.urls ?? []
            let archive = exported?.archive
            // Capture the restorable source snapshot inside the same revision
            // fence. Oversized sources still deliver their verified files and
            // record why no snapshot is attached; manual keep fails explicitly.
            let captured: (snapshot: Batch.Snapshot?, issue: String?)
            do {
                let made = try await StudioDeliverySnapshotCodec.capture(record: record, directory: directory,
                                                                         area: request.area, review: review, into: stage)
                captured = (made, made == nil ? "overLimit" : nil)
            } catch PersonalFileActionError.tooLarge {
                captured = (nil, "overLimit")
            } catch PersonalContentPreviewError.tooLarge {
                captured = (nil, "overLimit")
            }
            let snapshot = captured.snapshot
            let snapshotIssue = captured.issue
            if snapshot == nil {
                try? manager.removeItem(at: stage.appendingPathComponent(Batch.snapshotDirectory, isDirectory: true))
                if snapshotOnly { throw StudioDeliveryCenterError.snapshotTooLarge }
            }
            let batch = try await personalPreviewOffMain { [urls, archive, snapshot, snapshotIssue] in
                var entries: [(URL, Batch.Member.Kind)] = []
                if let archive {
                    entries = [(archive, .archive), (package.appendingPathComponent("Report.pdf"), .report)] + urls.map { ($0, .file) }
                }
                let members = try entries.map { url, kind -> Batch.Member in
                    let parent = kind == .file ? files : package
                    guard url.deletingLastPathComponent().standardizedFileURL.path == parent.standardizedFileURL.path else {
                        throw PersonalContentError.invalidProject
                    }
                    let source = try PersonalPreviewFile(root: stage, url: url, maximumBytes: Batch.maximumMemberBytes)
                    return .init(kind: kind, name: url.lastPathComponent, bytes: Int(source.identity.size), sha256: try source.sha256())
                }
                let value = Batch(id: id, date: Date(), review: review, draft: draft, members: members,
                                  operationKey: operationKey, inputRevision: inputRevision,
                                  pinned: pinned, note: note, snapshot: snapshot, snapshotIssue: snapshotIssue)
                try value.validateReceipt(project: record.id, id: id)
                let data = try JSONEncoder().encode(value)
                guard data.count <= Batch.maximumReceiptBytes else { throw PersonalFileActionError.tooLarge }
                try data.write(to: stage.appendingPathComponent(Batch.receiptName), options: .withoutOverwriting)
                return value
            }
            let final = try await inspect()
            guard final.revision == review.revision,
                  draft || (!final.blocked && Set(final.findings) == Set(review.findings)) else {
                throw PersonalContentError.changedDocument
            }
            let destination = root.appendingPathComponent(id.uuidString, isDirectory: true)
            guard !manager.fileExists(atPath: destination.path) else { throw PersonalContentError.changedDocument }
            try manager.moveItem(at: stage, to: destination)
            if !pinned {
                let projectID = record.id
                try? await personalPreviewOffMain {
                    if draft { try StudioDeliveryCenter.pruneDrafts(projectID) }
                    else { try StudioDeliveryCenter.rotateSnapshots(projectID) }
                }
            }
            return Result(review: review, batch: batch)
        }
    }

    /// Retain the receipt, files and report for every delivery. Retire only
    /// unpinned source snapshots, after the new receipt commits successfully.
    nonisolated private static func rotateSnapshots(_ project: UUID) throws {
        var bytes = 0, count = 0
        for var item in try StudioDeliveryBatch.all(project) {
            guard !item.draft, !item.pinned, let snapshot = item.snapshot else { continue }
            if count < 5 && bytes + snapshot.bytes <= 1 << 30 {
                count += 1
                bytes += snapshot.bytes
                continue
            }
            let folder = try item.batchRoot().appendingPathComponent(item.id.uuidString, isDirectory: true)
            let source = folder.appendingPathComponent(StudioDeliveryBatch.snapshotDirectory, isDirectory: true)
                .appendingPathComponent(snapshot.name)
            guard folder.resolvingSymlinksInPath() == folder, source.resolvingSymlinksInPath() == source else { continue }
            item.snapshot = nil
            item.snapshotIssue = "expired"
            try item.validateReceipt(project: project, id: item.id)
            let data = try JSONEncoder().encode(item)
            guard data.count <= StudioDeliveryBatch.maximumReceiptBytes else { continue }
            try data.write(to: folder.appendingPathComponent(StudioDeliveryBatch.receiptName), options: .atomic)
            try FileManager.default.removeItem(at: source)
        }
    }

    /// Rolling cache policy: only unpinned drafts in the cache root are
    /// evicted (newest 5 within 1 GiB). Persistent formal deliverables and
    /// pinned versions are retained independently.
    nonisolated private static func pruneDrafts(_ project: UUID) throws {
        let base = try StudioDeliveryBatch.directory(project, persistent: false, create: false)
        let manager = FileManager.default
        guard manager.fileExists(atPath: base.path) else { return }
        var drafts: [StudioDeliveryBatch] = []
        for name in try manager.contentsOfDirectory(atPath: base.path) {
            guard let id = UUID(uuidString: name),
                  let batch = try? StudioDeliveryBatch.load(project, id: id),
                  batch.draft, !batch.pinned else { continue }
            drafts.append(batch)
        }
        drafts.sort { lhs, rhs in
            lhs.date == rhs.date ? lhs.id.uuidString > rhs.id.uuidString : lhs.date > rhs.date
        }
        var retainedBytes = 0
        for (index, batch) in drafts.enumerated() {
            let memberBytes = batch.members.reduce(0) { $0 + $1.bytes }
            let size = memberBytes + (batch.snapshot?.bytes ?? 0)
            let withinCount = index < StudioDeliveryBatch.maximumDraftVersions
            let nextTotal = retainedBytes + size
            let withinBudget = index == 0 || nextTotal <= StudioDeliveryBatch.draftBudgetBytes
            if withinCount && withinBudget {
                retainedBytes = nextTotal
                continue
            }
            let folder = base.appendingPathComponent(batch.id.uuidString, isDirectory: true)
            guard folder.resolvingSymlinksInPath() == folder else { continue }
            try? manager.removeItem(at: folder)
        }
        let cutoff = Date().addingTimeInterval(-3600)
        for name in try manager.contentsOfDirectory(atPath: base.path) where name.hasPrefix(".") {
            let folder = base.appendingPathComponent(name, isDirectory: true)
            let modified = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if modified == nil || modified! < cutoff { try? manager.removeItem(at: folder) }
        }
    }
}

nonisolated enum StudioDeliveryCenterError: Error, LocalizedError {
    case snapshotTooLarge
    case snapshotUnavailable

    var errorDescription: String? {
        switch self {
        case .snapshotTooLarge:
            IDELanguageRunText.t("工程超过 \(StudioConflictComparator.formatLimit(StudioDeliveryBatch.maximumSnapshotBytes)) 快照上限，无法保留可恢复版本；仍可在检查与交付中导出文件。",
                                 "The project exceeds the \(StudioConflictComparator.formatLimit(StudioDeliveryBatch.maximumSnapshotBytes)) snapshot limit, so no restorable version was kept. You can still export files from Review & Deliver.")
        case .snapshotUnavailable:
            IDELanguageRunText.t("未能创建可恢复快照，版本未保留。", "No restorable snapshot was created, so the version was not kept.")
        }
    }
}
#endif
