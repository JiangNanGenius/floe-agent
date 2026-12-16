// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCore
import FloeBiologyCore
import FloeBiologyEngine
import FloeChemistryCore
import FloeMeetings
import FloeNotes

/// Exchange the saved document and its owned resources. Device credentials,
/// execution owners, pending jobs and assistant sessions are never imported.
@MainActor enum PortableScienceOriginal {
    private static let capacity = 2 << 30

    static func revision(record: PersonalContentRecord, directory: URL) async throws -> String {
        switch record.kind {
        case .chemistry:
            let store = try await ChemistryHostFactory.verifiedStore(id: record.id, directory: directory)
            return String(try await store.load(record.id).revision)
        case .biology:
            try BiologyOriginalBinding.verify(id: record.id, directory: directory)
            let host = try await PersonalContentService.shared.configuredBiology()
            return String(try await host.store.load(record.id).revision)
        case .meeting:
            let root = directory.appendingPathComponent("Meeting")
            let snapshot = try await meetingSnapshot(record.id, root: root)
            var components = [previewHash(snapshot.data)]
            for path in snapshot.media {
                components.append(try PersonalPreviewFile(root: root, url: root.appendingPathComponent(path),
                    maximumBytes: capacity).identity.token)
            }
            let state = root.appendingPathComponent("intelligence.json")
            if FileManager.default.fileExists(atPath: state.path) {
                components.append(try PersonalPreviewFile(root: root, url: state, maximumBytes: 4 << 20).sha256())
            }
            if let note = try await notebook(root) {
                let store = try await NotesRepository.shared.store()
                let snapshot = try await store.archiveSnapshot(note.id, expectedRevision: note.revision)
                for page in snapshot.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
                    components.append(page.id.uuidString)
                    components.append(String(page.revision))
                    components.append(String(page.updatedAt.timeIntervalSince1970))
                    components.append(contentsOf: page.resourceIDs.map(\.uuidString).sorted())
                }
            }
            return previewHash(Data(components.joined(separator: "|").utf8))
        default: throw PersonalContentError.invalidProject
        }
    }

    static func export(record: PersonalContentRecord, directory: URL, to output: URL) async throws {
        switch record.kind {
        case .chemistry:
            let store = try await ChemistryHostFactory.verifiedStore(id: record.id, directory: directory)
            let snapshot = try await store.load(record.id)
            try await personalPreviewOffMain {
                var document = snapshot
                sanitize(&document)
                try document.validate()
                try write(document, at: output.appendingPathComponent("chemistry.json"))
            }
        case .biology:
            try BiologyOriginalBinding.verify(id: record.id, directory: directory)
            let host = try await PersonalContentService.shared.configuredBiology()
            var project = try await host.store.load(record.id)
            sanitize(&project)
            var remaining = UInt64(capacity)
            for i in project.assets.indices {
                guard let ref = project.assets[i].fileReference else { continue }
                guard ref.byteCount <= remaining else { throw PersonalFileActionError.tooLarge }
                remaining -= ref.byteCount
                let file = try await host.files.prepareNativeExport(ref, context: .init(projectID: record.id, owner: nil))
                do {
                    let target = output.appendingPathComponent(project.assets[i].id.uuidString + ".asset")
                    try await personalPreviewOffMain {
                        let source = try PersonalPreviewFile(root: file.url.deletingLastPathComponent(), url: file.url,
                            maximumBytes: Int(ref.byteCount))
                        guard try source.copy(to: target, checkCancellation: { try Task.checkCancellation() }) == ref.sha256
                        else { throw PersonalContentError.changedDocument }
                    }
                    await host.files.finishNativeExport(file)
                } catch { await host.files.finishNativeExport(file); throw error }
                let assetID = project.assets[i].id
                project.assets[i].fileReference?.environmentID = "portable"
                project.assets[i].fileReference?.id = assetID
            }
            let snapshot = project
            try await personalPreviewOffMain {
                try BiologyProjectStore.validate(snapshot)
                try write(snapshot, at: output.appendingPathComponent("biology.json"))
            }
        case .meeting:
            let root = directory.appendingPathComponent("Meeting", isDirectory: true)
            let snapshot = try await meetingSnapshot(record.id, root: root)
            try await personalPreviewOffMain {
                try snapshot.data.write(to: output.appendingPathComponent("meeting.json"), options: .withoutOverwriting)
                try transferMedia(snapshot.media, from: root, to: output)
            }
            if let state = try intelligence(root) {
                try state.write(to: output.appendingPathComponent("intelligence.json"), options: .withoutOverwriting)
            }
            if let note = try await notebook(root) {
                let store = try await NotesRepository.shared.store()
                try await NotesArchive.export(document: note, store: store, to: output.appendingPathComponent("notebook.zip"))
            }
        default: throw PersonalContentError.invalidProject
        }
    }

    static func restore(kind: PersonalContentKind, sourceID: UUID, input: URL, id: UUID, directory: URL) async throws {
        guard sourceID != id else { throw PersonalContentError.invalidProject }
        switch kind {
        case .chemistry:
            let project = try await personalPreviewOffMain {
                var document = try read(ChemistryProject.self, from: input, name: "chemistry.json", limit: 128 << 20)
                guard document.id == sourceID else { throw PersonalContentError.invalidProject }
                sanitize(&document)
                document.id = id
                document.revision = 0
                try document.validate()
                return document
            }
            let store = try ChemistryProjectStore(root: ChemistryHostFactory.storeDirectory(in: directory))
            _ = try await store.save(project, expectedRevision: 0)
        case .biology:
            try await restoreBiology(sourceID: sourceID, input: input, id: id, directory: directory)
        case .meeting:
            let root = directory.appendingPathComponent("Meeting", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let data = try await personalPreviewOffMain {
                try PersonalPreviewFile(root: input, url: input.appendingPathComponent("meeting.json"),
                    maximumBytes: 128 << 20).data()
            }
            let database = try MeetingDatabase(path: root.appendingPathComponent("meeting.sqlite").path)
            let media = try await database.restorePortableSnapshot(data, source: MeetingID(sourceID), as: MeetingID(id))
            try await personalPreviewOffMain { try transferMedia(media, from: input, to: root) }
            if let state = try intelligence(input) {
                try state.write(to: root.appendingPathComponent("intelligence.json"), options: .withoutOverwriting)
            }
            let archive = input.appendingPathComponent("notebook.zip")
            if FileManager.default.fileExists(atPath: archive.path) {
                let file = try PersonalPreviewFile(root: input, url: archive, maximumBytes: capacity)
                let store = try await NotesRepository.shared.store()
                let notes = try await NotesArchive.importDocuments(from: archive, notebookID: nil, store: store)
                try file.validate()
                guard let first = notes.first, first.kind == .notebook else { throw PersonalContentError.invalidProject }
                try write(first.id, at: root.appendingPathComponent("personal-note.json"))
            }
        default: throw PersonalContentError.invalidProject
        }
    }

    private static func restoreBiology(sourceID: UUID, input: URL, id: UUID, directory: URL) async throws {
        let host = try await PersonalContentService.shared.configuredBiology()
        var project = try await personalPreviewOffMain {
            var value = try read(BiologyProject.self, from: input, name: "biology.json", limit: BiologyProjectStore.maximumProjectBytes)
            guard value.id == sourceID else { throw PersonalContentError.invalidProject }
            sanitize(&value)
            try BiologyProjectStore.validate(value)
            return value
        }
        // The imported namespace is unique, local and never an execution environment.
        // Its opaque handles cannot replace any existing project or task's grants.
        let environment = "portable." + UUID().uuidString
        let root = host.files.root.appendingPathComponent(FloeDigest.sha256Hex(Data(environment.utf8)), isDirectory: true)
        var committed = false, allocated = false
        defer { if allocated && !committed { try? FileManager.default.removeItem(at: root) } }
        project.id = id
        if project.assets.contains(where: { $0.fileReference != nil }) {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            allocated = true
            let files = try BiologyWorkspaceFiles(root: root, environmentID: environment, maximumBytes: UInt64(capacity)) { context, writing in
                guard writing, context.owner == nil, context.projectID == id else { throw PersonalContentError.invalidProject }
                try Task.checkCancellation()
            }
            for i in project.assets.indices {
                guard let ref = project.assets[i].fileReference else { continue }
                guard ref.id == project.assets[i].id, ref.environmentID == "portable", ref.byteCount <= UInt64(capacity)
                else { throw PersonalContentError.invalidProject }
                let url = input.appendingPathComponent(ref.id.uuidString + ".asset")
                let source = try PersonalPreviewFile(root: input, url: url, maximumBytes: Int(ref.byteCount))
                let fresh = try await files.register(trustedSourceURL: url, fileName: BiologyHostFiles.safeExportFileName(ref.fileName),
                    context: BiologyFileContext(projectID: id, owner: nil))
                try source.validate()
                guard ref.sha256 == fresh.sha256, ref.byteCount == fresh.byteCount else { throw PersonalContentError.invalidProject }
                project.assets[i].fileReference = fresh
            }
        }
        try Task.checkCancellation()
        try BiologyOriginalBinding(projectID: id).write(to: directory)
        _ = try await host.store.createBound(id: id, snapshot: project)
        committed = true
    }

    private nonisolated static func sanitize(_ value: inout ChemistryProject) {
        value.defaultEnvironmentID = "native.local"
        for i in value.runs.indices {
            value.runs[i].externalExecution = nil
            if [.queued, .running].contains(value.runs[i].status) { value.runs[i].status = .interrupted }
        }
    }

    private nonisolated static func sanitize(_ value: inout BiologyProject) {
        value.createdByOperation = nil
        value.mutationReceipts = nil
        value.deletedAt = nil
        value.chemistryLinks = []
        for i in value.runs.indices {
            value.runs[i].owner = nil
            if value.runs[i].isActive { value.runs[i].status = .interrupted }
            value.runs[i].workerStopUnconfirmed = nil
        }
    }

    private static func meetingSnapshot(_ id: UUID, root: URL) async throws -> (data: Data, media: [String]) {
        let file = root.appendingPathComponent("meeting.sqlite")
        _ = try PersonalPreviewFile(root: root, url: file, maximumBytes: 128 << 20)
        let database = try MeetingDatabase(path: file.path)
        return try await database.portableSnapshot(meeting: MeetingID(id))
    }

    private static func notebook(_ root: URL) async throws -> NoteDocument? {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("personal-note.json").path) else { return nil }
        let id = try read(UUID.self, from: root, name: "personal-note.json", limit: 1024)
        let store = try await NotesRepository.shared.store()
        let note = try await store.document(id)
        guard note.deletedAt == nil, note.kind == .notebook else { throw PersonalContentError.missingDocument }
        return note
    }

    private static func intelligence(_ root: URL) throws -> Data? {
        let file = "intelligence.json"
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(file).path) else { return nil }
        var state = try read(MeetingIntelligenceState.self, from: root, name: file, limit: 4 << 20)
        state.transcriptionServiceID = nil
        state.liveTranscription = false
        state.automaticSummary = false
        state.summaryInterval = min(3600, max(15, state.summaryInterval))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(state)
    }

    private nonisolated static func transferMedia(_ paths: [String], from source: URL, to target: URL) throws {
        var remaining = 2 << 30
        for path in paths {
            try Task.checkCancellation()
            let file = try PersonalPreviewFile(root: source, url: source.appendingPathComponent(path), maximumBytes: remaining)
            let output = target.appendingPathComponent(path)
            let folder = output.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }
            guard !FileManager.default.fileExists(atPath: output.path) else { throw PersonalContentError.invalidProject }
            _ = try file.copy(to: output, checkCancellation: { try Task.checkCancellation() })
            remaining -= Int(file.identity.size)
        }
    }

    private nonisolated static func read<T: Decodable>(_ type: T.Type, from root: URL, name: String, limit: Int) throws -> T {
        let file = try PersonalPreviewFile(root: root, url: root.appendingPathComponent(name), maximumBytes: limit)
        return try JSONDecoder().decode(type, from: file.data())
    }

    private nonisolated static func write<T: Encodable>(_ value: T, at target: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: target, options: .withoutOverwriting)
    }
}
#endif
