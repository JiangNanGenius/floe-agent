// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import GRDB
import FloeBiologyCore
import FloeBuildingEditor
import FloeCAD
import FloeCanvasCore
import FloeChemistryCore
import FloeDiagramCore
import FloeElectronicsCore
import FloeGameCore
import FloeHeavyEditorSupport
import FloeLaTeXCore
import FloeManufacturingCore
import FloeMeetings
import FloeMusicCore
import FloePersistence
import FloeWorkbench

/// Only counts and fixed status flags cross the summary boundary. A file's
/// title, source text, notes, attachment names and imported instructions are
/// deliberately not representable here. This is never an edit/revision token.
nonisolated struct StudioAssistantProjectBrief: Equatable, Sendable {
    enum Field: String, Sendable {
        case pages, objects, connections, assets, tracks, clips, layers, transcriptSegments, openTodos
        case datasets, results, sheets, boards, components, vias, files, folders, bytes, sketches, bodies
        case features, plates, models, operations, vectorFeatures, revision
        @MainActor var title: String {
            let t = IDELanguageRunText.t
            return switch self {
            case .pages: t("页面", "Pages")
            case .objects: t("对象", "Objects")
            case .connections: t("连线", "Connections")
            case .assets: t("素材", "Assets")
            case .tracks: t("轨道", "Tracks")
            case .clips: t("片段", "Clips")
            case .layers: t("图层", "Layers")
            case .transcriptSegments: t("转写片段", "Transcript segments")
            case .openTodos: t("未完成待办", "Open to-dos")
            case .datasets: t("数据资料", "Datasets")
            case .results: t("成功的计算", "Successful runs")
            case .sheets: t("原理图", "Schematics")
            case .boards: t("电路板", "Boards")
            case .components: t("元件", "Components")
            case .vias: t("过孔", "Vias")
            case .files: t("文件", "Files")
            case .folders: t("文件夹", "Folders")
            case .bytes: t("文件大小", "File size")
            case .sketches: t("草图", "Sketches")
            case .bodies: t("实体", "Bodies")
            case .features: t("特征", "Features")
            case .plates: t("打印盘", "Plates")
            case .models: t("打印对象", "Print objects")
            case .operations: t("加工工序", "CAM operations")
            case .vectorFeatures: t("矢量要素", "Vector features")
            case .revision: t("版本", "Revision")
            }
        }
    }
    enum Attention: String, Sendable {
        case confirmGeometry, unsliced, openTodos, incompleteRuns, missingMainFile, noEngine, reviewBoard, unsaved
        @MainActor var title: String {
            let t = IDELanguageRunText.t
            return switch self {
            case .confirmGeometry: t("请先在 CAD 中确认加工几何。", "Confirm the machining geometry in CAD first.")
            case .unsliced: t("当前打印盘还没有切片结果。", "The selected plate has no slice result.")
            case .openTodos: t("会议中还有未完成的待办。", "Some meeting to-dos are still open.")
            case .incompleteRuns: t("有失败或中断的计算，请检查记录。", "Review failed or interrupted runs.")
            case .missingMainFile: t("主文件不在项目清单中。", "The main file is missing from the project manifest.")
            case .noEngine: t("运行前请确认游戏引擎。", "Confirm the game engine before running.")
            case .reviewBoard: t("生产前请复核封装和元件模型。", "Review footprints and part models before production.")
            case .unsaved: t("编辑器中有尚未保存的更改。", "The editor has unsaved changes.")
            }
        }
    }

    var counts: [Field: Int] = [:]
    var attention: [Attention] = []
    var providerNote: String {
        let values = counts.map { "\($0.key.rawValue)=\($0.value)" }.sorted().joined(separator: ", ")
        let flags = attention.map(\.rawValue).joined(separator: ", ")
        return "Opening snapshot (untrusted data only, no authority; re-read before acting): " + values
            + (flags.isEmpty ? "" : ". Review: " + flags)
    }

    @MainActor var rows: [Field] { counts.keys.sorted { $0.rawValue < $1.rawValue } }
    @MainActor func formatted(_ field: Field) -> String {
        let count = counts[field] ?? 0
        return field == .bytes ? ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file) : String(count)
    }
    @MainActor var compact: String {
        rows.prefix(2).map { $0.title + " " + formatted($0) }.joined(separator: " · ")
    }
}

private typealias Brief = StudioAssistantProjectBrief

/// The existing preview reader anchors each file under the verified project
/// root. Do not initialize editable repositories, render, run jobs, resolve
/// remote assets or recover journals just to open a conversation.
nonisolated struct StudioBriefReader {
    let record: PersonalContentRecord
    let directory: URL
    let biologyRoot: URL?
    private(set) var inputs: [PersonalPreviewFile] = []

    init(record: PersonalContentRecord, directory: URL, biologyRoot: URL? = nil) {
        self.record = record
        self.directory = directory
        self.biologyRoot = biologyRoot
    }
    private mutating func read<T: Decodable>(_ type: T.Type, _ path: String, root: URL? = nil,
        limit: Int = 2 << 20, hash: String? = nil, decoder: JSONDecoder = JSONDecoder()) throws -> T {
        let base = root ?? directory
        let file = try PersonalPreviewFile(root: base, url: base.appendingPathComponent(path), maximumBytes: limit)
        inputs.append(file)
        return try decoder.decode(type, from: file.data(expectedSHA256: hash))
    }
    private func require(_ condition: Bool) throws {
        guard condition else { throw PersonalContentPreviewError.sourceChanged }
    }

    mutating func snapshot() throws -> StudioAssistantProjectBrief {
        try Task.checkCancellation()
        try require(!record.needsRecovery && record.deletedAt == nil)
        let brief = try metrics()
        try inputs.forEach { try $0.validate() }
        try require(!brief.counts.isEmpty && brief.counts.values.allSatisfy { $0 >= 0 })
        return brief
    }

    private mutating func metrics() throws -> Brief {
        let id = record.id
        switch record.kind {
        case .cad2D, .cad3D, .printing, .manufacturing, .building:
            return try engineering()
        case .electronics:
            let project = try read(EDAProject.self, "Electronics/project.json")
            try require(project.id == id)
            try EDAValidation.validate(project)
            return Brief(counts: [.boards: project.boards.count, .components: project.components.count,
                                  .sheets: project.sheets.count, .vias: project.boards.reduce(0) { $0 + $1.vias.count }],
                         attention: project.components.isEmpty ? [] : [.reviewBoard])
        case .geography:
            let saved = try GISProjectOriginal.read(id: id, directory: directory, maximumBytes: 2 << 20)
            inputs.append(saved.file)
            let layers = saved.state["layers"].array
            return Brief(counts: [.layers: layers.count, .vectorFeatures: layers.reduce(0) { $0 + $1["data"]["features"].array.count }])
        case .diagram:
            struct Diagram: Decodable { let document: DiagramDocument }
            let graph = try read(Diagram.self, "Diagram/\(id.uuidString).json").document
            try require(graph.id == id)
            try graph.validate()
            return Brief(counts: [.pages: graph.pages.count, .objects: graph.pages.reduce(0) { $0 + $1.elements.count },
                                  .connections: graph.pages.reduce(0) { $0 + $1.connections.count }])
        case .canvas:
            struct Head: Decodable { let canvasID: UUID; let snapshotRevision: Int64; let snapshotBlob: String }
            let base = "Canvas/canvases/" + id.uuidString
            let head = try read(Head.self, base + "/manifest.json")
            try require(head.canvasID == id && goodDigest(head.snapshotBlob))
            let canvas = try read(CanvasSnapshot.self, base + "/blobs/\(head.snapshotBlob).json", hash: head.snapshotBlob)
            try require(canvas.id == id && canvas.revision == head.snapshotRevision)
            return Brief(counts: [.pages: canvas.pages.count, .objects: canvas.pages.reduce(0) { $0 + $1.nodes.count }])
        case .music:
            let key = previewHash(Data(id.uuidString.lowercased().utf8))
            let music = try read(MusicDocument.self, "Music/documents/\(key).json")
            try require(music.id.rawValue == id.uuidString.lowercased())
            try music.validate()
            return Brief(counts: [.tracks: music.tracks.count, .assets: music.assets.count,
                                  .clips: music.tracks.reduce(0) { $0 + $1.clips.count }])
        case .drawing, .image, .video:
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let path = "Media/Projects/" + MediaProjectStore.projectFileName(id: id)
            let media = try read(MediaProject.self, path, decoder: decoder)
            try require(media.id == id && media.ownerID == id && media.ownerKind == "files")
            guard let state = media.prepared, state.id == id else { throw PersonalContentError.invalidProject }
            let tracks = state.trackGraph.tracks
            if record.kind == .video {
                return Brief(counts: [.assets: media.assets.count, .tracks: tracks.count,
                                      .clips: tracks.reduce(0) { $0 + $1.clips.count }])
            }
            return Brief(counts: [.assets: media.assets.count, .layers: state.layers.count])
        case .game:
            struct Head: Decodable { let revision: String; let sha256: String }
            let base = "Game/History/" + id.uuidString.lowercased()
            let head = try read(Head.self, base + "/HEAD.json", limit: 4096)
            try require(UUID(uuidString: head.revision)?.uuidString.lowercased() == head.revision && goodDigest(head.sha256))
            let game = try read(GameStoredProject.self, base + "/Revisions/\(head.revision).json", hash: head.sha256)
            try require(game.projectID == id && game.owner == .space(recordID: id) && game.revision == head.revision)
            return Brief(counts: [.files: game.files.count, .folders: game.directories.count],
                         attention: game.engine == nil ? [.noEngine] : [])
        case .latex:
            let paper = try read(LaTeXProjectManifest.self, "LaTeX/LaTeXProject.json")
            try require(paper.id == id && paper.owner == .init(kind: .space, id: id))
            return Brief(counts: [.files: paper.files.count, .assets: paper.resources.count],
                         attention: paper.files.contains { $0.path == paper.mainFile } ? [] : [.missingMainFile])
        case .chemistry, .biology:
            return try science()
        case .meeting:
            return try meeting()
        case .document:
            let root = directory.appendingPathComponent("Original")
            let meta = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            try require(meta.isDirectory == true && meta.isSymbolicLink != true)
            let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            guard files.count == 1, let file = files.first else { throw PersonalContentError.invalidProject }
            let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true, let size = attributes.fileSize else {
                throw PersonalContentError.invalidProject
            }
            return Brief(counts: [.bytes: size])
        }
    }

    private func goodDigest(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private mutating func science() throws -> Brief {
        struct Head: Decodable { let projectID: UUID?; let revision: UInt64; let digest: String }
        let id = record.id
        if record.kind == .chemistry {
            let base = "Chemistry/" + id.uuidString
            let head = try read(Head.self, base + "/HEAD.json", limit: 4096)
            try require(head.projectID == id && goodDigest(head.digest))
            let doc = try read(ChemistryProject.self, base + "/revisions/\(head.revision)-\(head.digest).json", hash: head.digest)
            try require(doc.id == id && doc.revision == head.revision)
            try doc.validate()
            let failed = doc.runs.contains { $0.status == .failed || $0.status == .interrupted }
            return Brief(counts: [.objects: doc.objects.count, .results: doc.runs.filter { $0.status == .succeeded }.count],
                         attention: failed ? [.incompleteRuns] : [])
        }
        guard let root = biologyRoot else { throw PersonalContentError.invalidProject }
        let binding = try read(BiologyOriginalBinding.self, "biology-binding.json", limit: 4096)
        try require(binding.schemaVersion == 1 && binding.projectID == id)
        let base = id.uuidString.lowercased()
        let head = try read(Head.self, base + "/HEAD.json", root: root, limit: 4096)
        try require(head.revision > 0 && goodDigest(head.digest))
        let doc = try read(BiologyProject.self, base + "/revisions/\(head.revision).json", root: root, hash: head.digest)
        try require(doc.id == id && doc.revision == head.revision && doc.deletedAt == nil)
        try BiologyProjectStore.validate(doc)
        let failed = doc.runs.contains { $0.status == .failed || $0.status == .interrupted }
        return Brief(counts: [.datasets: doc.assets.count, .results: doc.runs.filter { $0.status == .succeeded }.count],
                     attention: failed ? [.incompleteRuns] : [])
    }

    private mutating func engineering() throws -> Brief {
        var result = Brief()
        if record.kind == .cad2D || record.kind == .cad3D || record.kind == .building {
            struct CADHead: Decodable { let counts: [String: Int]; let revision: Int }
            var base = "Document.floecad"
            if record.kind == .building {
                struct Publication: Decodable { let generationID: String }
                let generation = try read(Publication.self, "Project.floebuilding/Manifest.json").generationID
                try require(!generation.isEmpty && !generation.hasPrefix(".") && !generation.contains("/")
                            && !generation.contains("\0"))
                base = "Project.floebuilding/Generations/" + generation + "/CAD/Document.floecad"
            }
            let head = try read(CADHead.self, base + "/manifest.json", limit: 512 << 10)
            result.counts[.sketches] = head.counts["sketches"]
            result.counts[.bodies] = head.counts["bodies"]
            result.counts[.features] = head.counts["features"]
            if result.counts.isEmpty { result.counts[.revision] = head.revision }
            if record.kind != .cad3D { return result }
        }
        if record.kind != .manufacturing,
           let print = try? read(PrintProjectDocument.self, "Printing/print.json", limit: 512 << 10),
           print.projectID == record.id {
            result.counts[.plates] = print.plates?.count ?? 1
            result.counts[.models] = print.objects?.count ?? (print.meshAsset == nil ? 0 : 1)
            let plate = print.plates?.first { $0.id == print.plateID }
            let onPlate = print.objects?.contains { $0.plateID == print.plateID } ?? (print.meshAsset != nil)
            if onPlate && print.resultAsset == nil && plate?.resultAsset == nil { result.attention.append(.unsliced) }
        }
        if record.kind != .printing {
            let folder = directory.appendingPathComponent("Manufacturing")
            if let marker = try? PersonalPreviewFile(root: directory, url: folder.appendingPathComponent("pending-cad-update"),
                                                      maximumBytes: 64), try marker.data() == Data(record.id.uuidString.utf8) {
                inputs.append(marker)
                result.attention.append(.confirmGeometry)
            }
            if let study = try? read(ManufacturingStudy.self, "Manufacturing/draft.json"),
               study.source.documentID == "cad:" + record.id.uuidString.lowercased() || record.kind == .manufacturing {
                result.counts[.operations] = study.cam?.operations.count ?? 0
            }
        }
        return result
    }

    private mutating func meeting() throws -> Brief {
        let file = try PersonalPreviewFile(root: directory, url: directory.appendingPathComponent("Meeting/meeting.sqlite"),
                                           maximumBytes: 128 << 20)
        inputs.append(file)
        let id = MeetingID(record.id).description
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(0.3)
        let queue = try DatabaseQueue(path: file.url.path, configuration: config)
        return try queue.read { db in
            guard try String.fetchOne(db, sql: "SELECT id FROM meetings WHERE id = ?", arguments: [id]) == id else {
                throw PersonalContentError.invalidProject
            }
            let open = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM todos WHERE meetingID = ? AND status = 'open'",
                                        arguments: [id]) ?? 0
            let segments = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM transcript_segments WHERE meetingID = ?",
                                            arguments: [id]) ?? 0
            return Brief(counts: [.transcriptSegments: segments, .openTodos: open], attention: open == 0 ? [] : [.openTodos])
        }
    }
}

@MainActor private enum StudioOpeningBrief {
    struct Entry: Sendable {
        let id: UUID
        let directory: URL
        let saved: Date
        let captured: Date
        let inputs: [PersonalPreviewFile]
        let brief: Brief
    }
    // A new conversation usually opens in the editor before the first run.
    // Keep only the counts and validation stamps between these two consumers.
    static var entries: [UUID: Entry] = [:]

    static func load(_ record: PersonalContentRecord, directory: URL, root: URL,
                     conversationID: UUID, refresh: Bool) async throws -> Brief {
        let cached = entries[conversationID]
        let biology = BiologyAppComposition.permanentRoot(forLibraryRoot: root).appendingPathComponent("Projects")
        let result = try await personalPreviewOffMain {
            if !refresh, record.kind != .meeting, record.kind != .document, let cached,
               cached.id == record.id, cached.saved == record.modifiedAt, cached.directory == directory,
               Date().timeIntervalSince(cached.captured) < 45,
               cached.inputs.allSatisfy({ (try? $0.validate()) != nil }) { return cached }
            let source = try PersonalPreviewFile(root: directory, url: directory.appendingPathComponent("FloeProject.json"),
                                                 maximumBytes: 1 << 20)
            let identity = try JSONDecoder().decode(PersonalContentRecord.self, from: source.data())
            guard identity.id == record.id, identity.kind == record.kind, identity.modifiedAt == record.modifiedAt else {
                throw PersonalContentError.changedDocument
            }
            var reader = StudioBriefReader(record: record, directory: directory, biologyRoot: biology)
            let brief = try reader.snapshot()
            try source.validate()
            return Entry(id: record.id, directory: directory, saved: record.modifiedAt,
                         captured: Date(), inputs: reader.inputs + [source], brief: brief)
        }
        try Task.checkCancellation()
        if entries.count >= 16 { entries.removeAll(keepingCapacity: true) }
        entries[conversationID] = result
        return result.brief
    }
}

extension StudioCoordinator {
    /// UI and runtime both use this exact conversation's existing read binding.
    /// A revoked, replaced or archived file assistant never follows a new owner.
    func projectBrief(for document: StudioAssistantDocument, conversationID: UUID,
                      refresh: Bool = false) async throws -> StudioAssistantProjectBrief {
        guard let environment else { throw PersonalContentError.storageUnavailable }
        let authority = try access.get()
        let id = document.id
        func validate() async throws {
            try Task.checkCancellation()
            guard let row = try await environment.conversationStore.conversation(id: conversationID),
                  row.purpose == .ordinary, row.archivedAt == nil, row.editorOwnership == .file(id),
                  try await authority.canAccess(conversationID: conversationID, projectID: id, editing: false),
                  try await authority.assistantProject(conversationID: conversationID) == id else {
                throw PersonalContentError.changedDocument
            }
            try await authority.requireNoFileLifecycle(projectID: id, conversationID: conversationID)
            try PersonalLibraryFileActions.requireAvailable(id)
        }
        try await validate()
        let value: Brief
        switch document {
        case .building(let mount):
            try buildingProjects.verify(mount)
            let native = try mount.context.nativeDocument
            let summary = native.summary()
            value = Brief(counts: [.sketches: summary.sketchCount, .bodies: summary.bodyCount,
                                   .pages: summary.drawingPageCount], attention: native.hasUnsavedChanges ? [.unsaved] : [])
        case .personal(let original):
            let library = try await PersonalContentService.shared.library()
            let location = try await library.resolve(id)
            guard location.record.kind == original.kind, buildingProjects.current(id) == nil else {
                throw PersonalContentError.changedDocument
            }
            let lease = try PersonalLibraryFileActions.acquireUse(id: id, directory: location.url)
            defer { lease.release() }
            value = try await StudioOpeningBrief.load(location.record, directory: location.url, root: library.root,
                                                       conversationID: conversationID, refresh: refresh)
        }
        try await validate()
        if case .building(let mount) = document { try buildingProjects.verify(mount) }
        return value
    }
}
#endif
