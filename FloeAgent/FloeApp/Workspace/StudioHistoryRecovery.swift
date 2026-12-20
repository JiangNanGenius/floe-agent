// SPDX-License-Identifier: MPL-2.0
//
// StudioHistoryRecovery — bounded Studio recovery points and detached
// conflict comparison for IDE professional projects.
//
// Recovery points never overwrite a live original: restoring always publishes
// an independent workspace copy, and a failed or oversized recovery point is
// reported separately from the original file's own save result.

#if canImport(UIKit)
import Foundation
import CoreFoundation
import CryptoKit
import Combine
import FloeTools
import FloeModels
import FloePersistence
import FloeWorkspace
import FloeElectronicsCore
import FloeDiagramCore
import FloeDiagramExchange
import ZIPFoundation

// MARK: - Bounded per-project recovery points

/// Bounded local snapshots. Restoring always creates an independent project;
/// history never silently replaces a newer file or grants access to another root.
nonisolated enum StudioProjectHistory {
    /// Covers projects beyond the retired 128 MiB ceiling (including 129 MiB
    /// archives) while bounding per-project cache growth.
    static let maximumVersionBytes = 256 << 20
    static let maximumVersions = 5
    /// Holds five ~200 MiB versions (including 5 × 129 MiB) per project.
    static let totalBudgetBytes = 1 << 30

    enum Source: String, Codable, Sendable {
        case automatic, manual
    }

    struct Metadata: Codable, Sendable, Equatable {
        let ownerID: UUID
        let digest: String
        let revision: String
        let workspaceID: UUID
        let relativePath: String
        let source: Source
        let capturedAt: Date
    }

    struct Version: Identifiable, Sendable, Equatable {
        let id: URL
        let date: Date
        let size: Int
        let digest: String
        let metadata: Metadata?

        init(id: URL, date: Date, size: Int, digest: String? = nil, metadata: Metadata? = nil) {
            self.id = id
            self.date = date
            self.size = size
            self.digest = digest ?? id.deletingPathExtension().lastPathComponent
            self.metadata = metadata
        }

        var revision: String? { metadata?.revision }
        var ownerID: UUID? { metadata?.ownerID }
        var relativePath: String? { metadata?.relativePath }

        /// Reviewed against the project's last actually saved file digest and revision.
        func matchesLastSaved(digest: String, revision: String) -> Bool {
            self.digest == digest && (metadata == nil || metadata?.revision == revision)
        }
    }

    enum CaptureResult: Sendable, Equatable {
        case captured(Version)
        case alreadySaved(Version)
        case overLimit(size: Int, limit: Int)

        var version: Version? {
            switch self {
            case .captured(let version), .alreadySaved(let version): return version
            case .overLimit: return nil
            }
        }
    }

    enum HistoryError: LocalizedError, Equatable {
        case foreignProject
        case integrityFailed
        case unsupportedRemote
        case unreadableOriginal

        var errorDescription: String? {
            switch self {
            case .foreignProject:
                return IDELanguageRunText.t("恢复点不属于当前工程，未恢复。",
                                            "This recovery point belongs to another project and was not restored.")
            case .integrityFailed:
                return IDELanguageRunText.t("恢复点校验失败，文件可能已损坏，未恢复。",
                                            "The recovery point failed its integrity check and was not restored.")
            case .unsupportedRemote:
                return IDELanguageRunText.t("远程工程请先另存本地副本，再使用恢复点。",
                                            "Save a local copy of this remote project before using recovery points.")
            case .unreadableOriginal:
                return IDELanguageRunText.t("原工程已更改或无法读取，未创建恢复点。",
                                            "The original changed or couldn't be read, so no recovery point was created.")
            }
        }
    }

    private static func rootFolder() throws -> URL {
        try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true).standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("StudioHistory", isDirectory: true)
    }

    static func folder(_ id: UUID) throws -> URL {
        try rootFolder().appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func metadataURL(for dataURL: URL) -> URL {
        dataURL.deletingPathExtension().appendingPathExtension("json")
    }

    static func purge(_ id: UUID) {
        if let url = try? folder(id) { try? FileManager.default.removeItem(at: url) }
    }

    /// Lists verified-shape snapshots for one project only. Sidecar metadata is
    /// accepted only when it matches the filename digest and this project.
    static func versions(_ id: UUID) throws -> [Version] {
        let dir = try folder(id)
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        let fm = FileManager.default
        let urls = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return try urls.compactMap { url -> Version? in
            guard url.pathExtension.lowercased() != "json" else { return nil }
            let meta = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            guard meta.isRegularFile == true, meta.isSymbolicLink != true,
                  let date = meta.contentModificationDate, let size = meta.fileSize else { return nil }
            let digest = url.deletingPathExtension().lastPathComponent
            guard digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { return nil }
            var sidecar: Metadata?
            if let data = try? Data(contentsOf: metadataURL(for: url)),
               let decoded = try? JSONDecoder().decode(Metadata.self, from: data),
               decoded.ownerID == id, decoded.digest == digest {
                sidecar = decoded
            }
            return Version(id: url, date: sidecar?.capturedAt ?? date, size: size, digest: digest, metadata: sidecar)
        }.sorted { $0.date > $1.date }
    }

    /// Backward-compatible entry point for callers without binding context.
    @discardableResult
    static func capture(_ request: WorkspaceFileDeletionRequest, owner: UUID) throws -> CaptureResult {
        try captureSync(request, owner: owner, revision: nil, workspaceID: request.scope.workspaceID, source: .automatic)
    }

    /// Captures the exact saved bytes described by `request`. Oversized files
    /// return `.overLimit` without touching existing history; I/O and integrity
    /// failures throw so the caller can report them distinctly from the save.
    @discardableResult
    static func capture(_ request: WorkspaceFileDeletionRequest, owner: UUID, revision: String?,
                        workspaceID: UUID, source: Source) async throws -> CaptureResult {
        try await personalPreviewOffMain {
            try captureSync(request, owner: owner, revision: revision, workspaceID: workspaceID, source: source)
        }
    }

    private static func captureSync(_ request: WorkspaceFileDeletionRequest, owner: UUID, revision: String?,
                                    workspaceID: UUID, source: Source) throws -> CaptureResult {
        try Task.checkCancellation()
        let size = Int(request.metadata.size)
        guard size > 0, !request.isDirectory else { throw PersonalContentError.invalidProject }
        guard size <= maximumVersionBytes else {
            return .overLimit(size: size, limit: maximumVersionBytes)
        }
        let dir = try folder(owner)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try cleanupStaleTemporaryFiles(in: dir)
        let ext = request.resolvedURL.pathExtension
        let target = dir.appendingPathComponent(request.metadata.sha256).appendingPathExtension(ext)
        if fm.fileExists(atPath: target.path) {
            let existing = try PersonalPreviewFile(root: dir, url: target, maximumBytes: maximumVersionBytes)
            guard try existing.sha256() == request.metadata.sha256 else { throw HistoryError.integrityFailed }
            let version = try recordMetadataIfNeeded(for: target, owner: owner, revision: revision,
                                                     workspaceID: workspaceID, relativePath: request.relativePath,
                                                     source: source)
            try prune(owner)
            return .alreadySaved(version)
        }
        let tempData = dir.appendingPathComponent("." + UUID().uuidString + ".tmp")
        let tempMeta = dir.appendingPathComponent("." + UUID().uuidString + ".meta")
        defer {
            try? fm.removeItem(at: tempData)
            try? fm.removeItem(at: tempMeta)
        }
        let input = try PersonalPreviewFile(root: request.scope.root, url: request.resolvedURL, maximumBytes: maximumVersionBytes)
        guard try input.copy(to: tempData, checkCancellation: { try Task.checkCancellation() }) == request.metadata.sha256 else {
            throw StudioSyncError.conflict
        }
        let capturedAt = Date()
        let metadata = Metadata(ownerID: owner, digest: request.metadata.sha256,
                                revision: revision ?? request.metadata.sha256,
                                workspaceID: workspaceID, relativePath: request.relativePath,
                                source: source, capturedAt: capturedAt)
        try JSONEncoder().encode(metadata).write(to: tempMeta, options: .withoutOverwriting)
        try fm.moveItem(at: tempData, to: target)
        do {
            if fm.fileExists(atPath: metadataURL(for: target).path) {
                try fm.removeItem(at: metadataURL(for: target))
            }
            try fm.moveItem(at: tempMeta, to: metadataURL(for: target))
        } catch {
            try? fm.removeItem(at: target)
            throw error
        }
        try prune(owner)
        return .captured(Version(id: target, date: capturedAt, size: size,
                                 digest: request.metadata.sha256, metadata: metadata))
    }

    private static func recordMetadataIfNeeded(for url: URL, owner: UUID, revision: String?,
                                               workspaceID: UUID, relativePath: String, source: Source) throws -> Version {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let sidecar = metadataURL(for: url)
        if let data = try? Data(contentsOf: sidecar),
           let existing = try? JSONDecoder().decode(Metadata.self, from: data),
           existing.ownerID == owner, existing.digest == url.deletingPathExtension().lastPathComponent {
            return Version(id: url, date: existing.capturedAt, size: values.fileSize ?? 0,
                           digest: existing.digest, metadata: existing)
        }
        let metadata = Metadata(ownerID: owner, digest: url.deletingPathExtension().lastPathComponent,
                                revision: revision ?? url.deletingPathExtension().lastPathComponent,
                                workspaceID: workspaceID, relativePath: relativePath,
                                source: source, capturedAt: values.contentModificationDate ?? Date())
        try JSONEncoder().encode(metadata).write(to: sidecar, options: .atomic)
        return Version(id: url, date: metadata.capturedAt, size: values.fileSize ?? 0,
                       digest: metadata.digest, metadata: metadata)
    }

    /// Keeps the newest `maximumVersions` within `totalBudgetBytes`, always
    /// retaining the newest snapshot when it fits the per-version cap.
    private static func prune(_ owner: UUID) throws {
        let fm = FileManager.default
        let all = try versions(owner)
        var retainedBytes = 0
        for (index, version) in all.enumerated() {
            let fitsCount = index < maximumVersions
            let fitsBudget = index == 0 || retainedBytes + version.size <= totalBudgetBytes
            if fitsCount && fitsBudget {
                retainedBytes += version.size
            } else {
                try? fm.removeItem(at: version.id)
                try? fm.removeItem(at: metadataURL(for: version.id))
            }
        }
    }

    private static func cleanupStaleTemporaryFiles(in dir: URL) throws {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-3600)
        for url in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: []) {
            let name = url.lastPathComponent
            guard name.hasPrefix("."), name.hasSuffix(".tmp") || name.hasSuffix(".meta") else { continue }
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if modified == nil || modified! < cutoff { try? fm.removeItem(at: url) }
        }
    }

    /// Rebuilds a recovery point for the project's current last-saved original.
    /// Never snapshots external bytes that replaced the original behind our back.
    @MainActor static func rebuild(_ project: WorkspaceProfessionalProject, center: WorkspaceCenter) async throws -> CaptureResult {
        let request = project.request
        try request.scope.validate(center)
        guard !project.isRemote else { throw HistoryError.unsupportedRemote }
        guard ProfessionalFormat(path: request.relativePath) != .building else { throw PersonalContentError.invalidProject }
        let current = try await WorkspaceFileDeletion.prepare(path: request.relativePath, scope: request.scope, center: center)
        guard current.metadata.sha256 == project.binding.digest,
              current.resolvedURL == request.resolvedURL else { throw StudioSyncError.conflict }
        let revision = try await project.revision()
        guard revision == project.binding.revision else { throw PersonalContentError.changedDocument }
        let result = try await capture(current, owner: project.record.id, revision: project.binding.revision,
                                       workspaceID: request.scope.workspaceID, source: .manual)
        try request.scope.validate(center)
        return result
    }

    @MainActor static func recover(_ version: Version, project: WorkspaceProfessionalProject, center: WorkspaceCenter) async throws -> String {
        let request = project.request
        let owner = project.record.id
        let file = version.id
        let dir = try folder(owner)
        guard !project.isRemote, file.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL,
              file.pathExtension == request.resolvedURL.pathExtension else { throw HistoryError.foreignProject }
        if let metadata = version.metadata {
            guard metadata.ownerID == owner, metadata.digest == version.digest else { throw HistoryError.foreignProject }
        }
        guard version.size > 0, version.size <= maximumVersionBytes else { throw HistoryError.integrityFailed }
        // Re-read the last-saved binding before restoring: an external original
        // replacement must be surfaced, never silently treated as our own save.
        let live = try await WorkspaceFileDeletion.prepare(path: request.relativePath, scope: request.scope, center: center)
        guard live.metadata.sha256 == project.binding.digest else { throw StudioSyncError.conflict }
        let digest = file.deletingPathExtension().lastPathComponent
        let stem = (request.name as NSString).deletingPathExtension
        let parent = (request.relativePath as NSString).deletingLastPathComponent
        let token = CancellationToken()
        let observation = center.$currentWorkspace.dropFirst().sink { _ in token.cancel() }
        defer { observation.cancel() }
        for _ in 0..<5 {
            try Task.checkCancellation()
            try request.scope.validate(center)
            let suffix = UUID().uuidString.prefix(6)
            let name = "\(stem)-\(suffix).\(file.pathExtension)"
            let path = parent.isEmpty ? name : parent + "/" + name
            guard let service = center.fileService, !center.isCloudWorkspacePath(path), !center.isNetworkWorkspacePath(path) else {
                throw WorkspaceFileDeletionError.external
            }
            do {
                try await personalPreviewOffMain {
                    let source = try PersonalPreviewFile(root: dir, url: file, maximumBytes: maximumVersionBytes)
                    try source.verifyHash(digest)
                    _ = try service.importUserFile(from: file, to: path, expectedSHA256: digest, cancellation: token)
                }
                try request.scope.validate(center)
                guard project.request.relativePath == request.relativePath else { throw PersonalContentError.changedDocument }
                return path
            } catch let error as WorkspaceToolError where isDestinationCollision(error) {
                continue
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private static func isDestinationCollision(_ error: WorkspaceToolError) -> Bool {
        switch error {
        case .alreadyExists, .alreadyExistsOverwritable: return true
        default: return false
        }
    }
}

// MARK: - Save-time recovery status

/// Outcome of the recovery-point attempt that precedes overwriting a local
/// original. Kept separate from the original write so history pressure or I/O
/// errors never misreport a committed original as unsaved.
enum StudioHistoryCaptureStatus: Sendable, Equatable {
    case captured
    case unchanged
    case overLimit(size: Int, limit: Int)
    case failed(String)

    var notice: String? {
        switch self {
        case .captured, .unchanged:
            return nil
        case .overLimit(let size, let limit):
            let actual = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            let cap = StudioConflictComparator.formatLimit(limit)
            return IDELanguageRunText.t(
                "原件已保存，但未创建恢复点：文件 \(actual) 超过单版上限 \(cap)。可在工程详情中另存副本保留版本。",
                "Original saved, but no recovery point was created: \(actual) exceeds the \(cap) per-version limit. Save a copy from project details to keep a version.")
        case .failed(let reason):
            return IDELanguageRunText.t(
                "原件已保存，但恢复点创建失败（\(reason)）。修改已写入原件，可重试保存恢复点或另存副本。",
                "Original saved, but the recovery point failed (\(reason)). Your edits were written to the original; retry Save Recovery Point or save a copy.")
        }
    }

    static func describe(_ error: Error) -> String {
        if let history = error as? StudioProjectHistory.HistoryError, let text = history.errorDescription { return text }
        if let cocoa = error as? CocoaError {
            switch cocoa.code {
            case .fileWriteOutOfSpace: return IDELanguageRunText.t("设备空间不足", "not enough device storage")
            case .fileWriteNoPermission, .fileReadNoPermission: return IDELanguageRunText.t("没有读写权限", "permission denied")
            default: break
            }
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            if ns.code == ENOSPC { return IDELanguageRunText.t("设备空间不足", "not enough device storage") }
            if ns.code == EACCES || ns.code == EPERM { return IDELanguageRunText.t("没有读写权限", "permission denied") }
        }
        if error is CancellationError { return IDELanguageRunText.t("操作已取消", "cancelled") }
        let raw = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let first = raw.split(separator: "\n").first.map(String.init) ?? raw
        return String(first.prefix(120))
    }
}

// MARK: - Isolated copy continuation route

/// Identifiable navigation target for continuing work in an independent copy.
/// The copy opens under its own Space record and assistant conversation.
struct StudioCopyRoute: Identifiable, Equatable {
    let id = UUID()
    let path: String
    let format: ProfessionalFormat
    let openAssistant: Bool
}

struct StudioComparisonRoute: Identifiable, Equatable {
    let id = UUID()
    let report: StudioConflictComparison
}

// MARK: - Detached conflict comparison

/// Categorized comparison lines so delivery version review can present object
/// parameters, assets/materials and machining/print operations separately.
nonisolated struct StudioComparisonSection: Sendable, Equatable, Identifiable {
    enum Category: String, Sendable, CaseIterable {
        case parameters, assets, operations, files
    }
    let category: Category
    var lines: [String]
    var totalChanges: Int
    var id: String { category.rawValue }
}

/// Honest comparison result: itemized changes where supported, plus explicit
/// notes for sections or formats that cannot be compared field by field.
nonisolated struct StudioConflictComparison: Sendable, Equatable {
    enum Availability: Sendable, Equatable {
        case itemized
        case unsupported(String)
    }

    var availability: Availability
    var lines: [String]
    var notes: [String]
    var totalChanges: Int
    var sections: [StudioComparisonSection] = []

    var isItemized: Bool {
        if case .itemized = availability { return true }
        return false
    }

    static func unsupported(_ reason: String) -> StudioConflictComparison {
        StudioConflictComparison(availability: .unsupported(reason), lines: [], notes: [], totalChanges: 0)
    }
}

nonisolated enum StudioConflictComparator {
    static let byteLimit = 32 << 20
    private static let maxSectionLines = 80
    private static let textDiffLimit = 256 * 1024

    static func formatLimit(_ bytes: Int) -> String {
        bytes > 0 && bytes % (1 << 20) == 0 ? "\(bytes >> 20) MiB"
            : ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static func compare(original: Data, working: URL, kind: PersonalContentKind,
                        limit: Int = byteLimit) throws -> StudioConflictComparison {
        try Task.checkCancellation()
        let edited: Data
        do {
            edited = try PersonalPreviewFile(root: working.deletingLastPathComponent(), url: working, maximumBytes: limit).data()
        } catch {
            let cap = formatLimit(limit)
            return .unsupported(IDELanguageRunText.t("工作副本超过 \(cap) 比较上限或无法读取。",
                                                     "The working copy exceeds the \(cap) comparison limit or cannot be read."))
        }
        guard original.count <= limit else {
            let cap = formatLimit(limit)
            return .unsupported(IDELanguageRunText.t(
                "原件超过 \(cap)，无法进行逐项比较。",
                "The original exceeds \(cap) and can't be compared item by item."))
        }
        if edited == original {
            return StudioConflictComparison(availability: .itemized, lines: [], notes: [], totalChanges: 0)
        }
        switch kind {
        case .electronics:
            return compareElectronics(original: original, edited: edited)
        case .diagram:
            return compareDiagrams(original: original, edited: edited)
        case .geography:
            return compareGeography(original: original, edited: edited)
        case .cad2D, .cad3D, .printing, .manufacturing, .document, .image, .drawing, .video,
             .music, .canvas, .game, .latex, .chemistry, .biology, .meeting:
            return comparePortableArchive(original: original, edited: edited, kind: kind, limit: limit)
        default:
            return .unsupported(IDELanguageRunText.t("此工程类型暂不支持逐项比较。",
                                                     "Itemized comparison isn't supported for this project type yet."))
        }
    }

    // MARK: Electronics / PCB

    private static func compareElectronics(original: Data, edited: Data) -> StudioConflictComparison {
        let oldEnvelope: (project: EDAProject, assets: [EDAProjectAsset])
        let newEnvelope: (project: EDAProject, assets: [EDAProjectAsset])
        do {
            oldEnvelope = try EDAExchange.decodeEnvelope(original)
            newEnvelope = try EDAExchange.decodeEnvelope(edited)
        } catch {
            return .unsupported(IDELanguageRunText.t("电路工程格式不受支持或校验失败，无法逐项比较。",
                                                     "The electronics project format is unsupported or failed validation."))
        }
        var lines: [String] = []
        var total = 0
        var categorized: [StudioComparisonSection.Category: (lines: [String], total: Int)] = [:]
        func emit(_ line: String, _ category: StudioComparisonSection.Category = .parameters) {
            total += 1
            if lines.count < maxSectionLines * 3 { lines.append(line) }
            categorized[category, default: ([], 0)].total += 1
            if categorized[category]!.lines.count < maxSectionLines * 3 { categorized[category]!.lines.append(line) }
        }
        let old = oldEnvelope.project, new = newEnvelope.project
        if old.title != new.title {
            emit(IDELanguageRunText.t("∆ 工程名称：\(old.title) → \(new.title)",
                                      "∆ Project title: \(old.title) → \(new.title)"))
        }
        // Schematic components
        let oldParts = uniqueBy(old.components, key: \.reference)
        let newParts = uniqueBy(new.components, key: \.reference)
        let oldFootprints = Dictionary(old.footprints.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let newFootprints = Dictionary(new.footprints.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        for ref in Set(oldParts.keys).union(newParts.keys).sorted() {
            try? Task.checkCancellation()
            let a = oldParts[ref], b = newParts[ref]
            if a == nil { emit("+ \(ref)  \(describePart(b!, footprints: newFootprints))"); continue }
            if b == nil { emit("− \(ref)  \(describePart(a!, footprints: oldFootprints))"); continue }
            if a != b {
                emit("∆ \(ref)  \(describePart(a!, footprints: oldFootprints)) → \(describePart(b!, footprints: newFootprints))")
            }
        }
        // PCB boards and placed objects
        let oldBoards = uniqueBy(old.boards, key: \.name)
        let newBoards = uniqueBy(new.boards, key: \.name)
        for name in Set(oldBoards.keys).union(newBoards.keys).sorted() {
            let a = oldBoards[name], b = newBoards[name]
            if a == nil { emit("+ \(boardTitle) \(name)"); continue }
            if b == nil { emit("− \(boardTitle) \(name)"); continue }
            compareBoard(a!, b!) { emit($0, .parameters) }
        }
        // Schematic sheets, wires, labels
        let oldSheets = uniqueBy(old.sheets, key: \.name)
        let newSheets = uniqueBy(new.sheets, key: \.name)
        for name in Set(oldSheets.keys).union(newSheets.keys).sorted() {
            let a = oldSheets[name], b = newSheets[name]
            if a == nil { emit("+ \(sheetTitle) \(name)"); continue }
            if b == nil { emit("− \(sheetTitle) \(name)"); continue }
            if a!.wires.count != b!.wires.count {
                emit(IDELanguageRunText.t("∆ 原理图 \(name) 导线：\(a!.wires.count) → \(b!.wires.count)",
                                          "∆ Sheet \(name) wires: \(a!.wires.count) → \(b!.wires.count)"))
            }
            let oldLabels = Set(a!.labels.map(\.name)), newLabels = Set(b!.labels.map(\.name))
            for label in newLabels.subtracting(oldLabels).sorted() {
                emit(IDELanguageRunText.t("+ 网络标签 \(label)（\(name)）", "+ Net label \(label) (\(name))"))
            }
            for label in oldLabels.subtracting(newLabels).sorted() {
                emit(IDELanguageRunText.t("− 网络标签 \(label)（\(name)）", "− Net label \(label) (\(name))"))
            }
            if a!.children != b!.children {
                emit(IDELanguageRunText.t("∆ 原理图 \(name) 子图引用已更改", "∆ Sheet \(name) child-sheet links changed"))
            }
        }
        if old.variants != new.variants {
            emit(IDELanguageRunText.t("∆ 装配变体：\(old.variants.joined(separator: ", ")) → \(new.variants.joined(separator: ", "))",
                                      "∆ Variants: \(old.variants.joined(separator: ", ")) → \(new.variants.joined(separator: ", "))"))
        }
        if old.simulations != new.simulations {
            emit(IDELanguageRunText.t("∆ 仿真设置已更改", "∆ Simulation setups changed"))
        }
        // Embedded 3D model assets
        let oldAssets = Dictionary(oldEnvelope.assets.map { ($0.fileName, $0) }, uniquingKeysWith: { first, _ in first })
        let newAssets = Dictionary(newEnvelope.assets.map { ($0.fileName, $0) }, uniquingKeysWith: { first, _ in first })
        for file in Set(oldAssets.keys).union(newAssets.keys).sorted() {
            let a = oldAssets[file], b = newAssets[file]
            let size = ByteCountFormatter.string(fromByteCount: Int64((b ?? a)?.byteCount ?? 0), countStyle: .file)
            if a == nil { emit(IDELanguageRunText.t("+ 3D 模型 \(file)（\(size)）", "+ 3D model \(file) (\(size))"), .assets) }
            else if b == nil { emit(IDELanguageRunText.t("− 3D 模型 \(file)", "− 3D model \(file)"), .assets) }
            else if a != b {
                emit(IDELanguageRunText.t("∆ 3D 模型 \(file) 内容或许可信息已更改", "∆ 3D model \(file) content or license changed"), .assets)
            }
        }
        var notes: [String] = []
        if total > lines.count {
            notes.append(IDELanguageRunText.t("仅显示前 \(lines.count) 项电路变化。",
                                              "Showing the first \(lines.count) circuit changes."))
        }
        return StudioConflictComparison(availability: .itemized, lines: lines, notes: notes, totalChanges: total,
                                        sections: makeSections(categorized))
    }

    private static var boardTitle: String { IDELanguageRunText.t("电路板", "Board") }
    private static var sheetTitle: String { IDELanguageRunText.t("原理图", "Sheet") }

    private static func describePart(_ part: EDAComponent, footprints: [UUID: String]) -> String {
        let footprint = part.footprintID.flatMap { footprints[$0] } ?? "–"
        var text = "\(part.value) · \(footprint)"
        if !part.fields.isEmpty {
            let fields = part.fields.sorted { $0.key < $1.key }.map { "\($0.key)=\(String($0.value.prefix(40)))" }.joined(separator: ", ")
            text += " · " + String(fields.prefix(80))
        }
        return String(text.prefix(140))
    }

    private static func compareBoard(_ a: EDABoard, _ b: EDABoard, emit: (String) -> Void) {
        if a.outline != b.outline || a.cutouts != b.cutouts {
            emit(IDELanguageRunText.t("∆ \(a.name) 板框或开槽已更改", "∆ \(a.name) outline or cutouts changed"))
        }
        if a.layers != b.layers {
            emit(IDELanguageRunText.t("∆ \(a.name) 层叠结构已更改", "∆ \(a.name) layer stackup changed"))
        }
        if a.boardEdgeClearance != b.boardEdgeClearance || a.edgePlated != b.edgePlated || a.drcConstraints != b.drcConstraints {
            emit(IDELanguageRunText.t("∆ \(a.name) 板边间距或 DRC 约束已更改", "∆ \(a.name) edge clearance or DRC constraints changed"))
        }
        let oldFP = uniqueBy(a.footprints, key: \.reference)
        let newFP = uniqueBy(b.footprints, key: \.reference)
        for ref in Set(oldFP.keys).union(newFP.keys).sorted() {
            let x = oldFP[ref], y = newFP[ref]
            if x == nil { emit("+ \(ref) @ \(a.name)"); continue }
            if y == nil { emit("− \(ref) @ \(a.name)"); continue }
            if x != y {
                let left = "(\(trim(x!.position.x)), \(trim(x!.position.y))) \(trim(x!.angle))° \(x!.side)"
                let right = "(\(trim(y!.position.x)), \(trim(y!.position.y))) \(trim(y!.angle))° \(y!.side)"
                if x!.position != y!.position || x!.angle != y!.angle || x!.side != y!.side {
                    emit(IDELanguageRunText.t("∆ \(ref) 位置/朝向：\(left) → \(right)",
                                              "∆ \(ref) placement: \(left) → \(right)"))
                } else {
                    emit("∆ \(ref) @ \(a.name)")
                }
            }
        }
        compareTracks(a.tracks, b.tracks, board: a.name, emit: emit)
        compareVias(a.vias, b.vias, board: a.name, emit: emit)
        compareZones(a.zones, b.zones, board: a.name, emit: emit)
        if a.keepouts != b.keepouts {
            emit(IDELanguageRunText.t("∆ \(a.name) 禁布区：\(a.keepouts.count) → \(b.keepouts.count)",
                                      "∆ \(a.name) keepouts: \(a.keepouts.count) → \(b.keepouts.count)"))
        }
        if a.holes != b.holes {
            emit(IDELanguageRunText.t("∆ \(a.name) 安装孔/槽孔：\(a.holes.count) → \(b.holes.count)",
                                      "∆ \(a.name) holes/slots: \(a.holes.count) → \(b.holes.count)"))
        }
        if a.graphics != b.graphics {
            emit(IDELanguageRunText.t("∆ \(a.name) 丝印/装配图形已更改", "∆ \(a.name) silkscreen/fabrication graphics changed"))
        }
        let oldNC = uniqueBy(a.netClasses, key: \.name)
        let newNC = uniqueBy(b.netClasses, key: \.name)
        for name in Set(oldNC.keys).union(newNC.keys).sorted() where oldNC[name] != newNC[name] {
            if let x = oldNC[name], let y = newNC[name] {
                emit(IDELanguageRunText.t(
                    "∆ 网络类 \(name)：间距 \(trim(x.clearance))→\(trim(y.clearance)) mm，线宽 \(trim(x.trackWidth))→\(trim(y.trackWidth)) mm",
                    "∆ Net class \(name): clearance \(trim(x.clearance))→\(trim(y.clearance)) mm, width \(trim(x.trackWidth))→\(trim(y.trackWidth)) mm"))
            } else {
                emit("∆ \(boardTitle) \(a.name) · \(name)")
            }
        }
    }

    private static func compareTracks(_ a: [EDATrack], _ b: [EDATrack], board: String, emit: (String) -> Void) {
        struct Summary: Equatable { var count: Int; var width: Double; var length: Double }
        func group(_ tracks: [EDATrack]) -> [String: Summary] {
            var result: [String: Summary] = [:]
            for track in tracks {
                let key = "\(track.netID.isEmpty ? "–" : track.netID) · \(track.layer)"
                var item = result[key] ?? Summary(count: 0, width: track.width, length: 0)
                item.count += 1
                item.width = track.width
                item.length += track.length
                result[key] = item
            }
            return result
        }
        let old = group(a), new = group(b)
        for key in Set(old.keys).union(new.keys).sorted() {
            let x = old[key], y = new[key]
            if x == y { continue }
            let left = x.map { "\($0.count) 段 / \(trim($0.length)) mm / \(trim($0.width)) mm" } ?? "–"
            let right = y.map { "\($0.count) 段 / \(trim($0.length)) mm / \(trim($0.width)) mm" } ?? "–"
            emit(IDELanguageRunText.t("∆ \(board) 走线 \(key)：\(left) → \(right)",
                                      "∆ \(board) tracks \(key): \(left) → \(right)"))
        }
    }

    private static func compareVias(_ a: [EDAVia], _ b: [EDAVia], board: String, emit: (String) -> Void) {
        func group(_ vias: [EDAVia]) -> [String: String] {
            var result: [String: String] = [:]
            for via in vias {
                let key = via.netID.isEmpty ? "–" : via.netID
                let detail = "Ø\(trim(via.diameter))/\(trim(via.drill)) \(via.startLayer)→\(via.endLayer)"
                result[key] = (result[key] ?? "") + (result[key] == nil ? "" : ", ") + detail
            }
            return result
        }
        let old = group(a), new = group(b)
        for key in Set(old.keys).union(new.keys).sorted() where old[key] != new[key] {
            let countA = a.filter { ($0.netID.isEmpty ? "–" : $0.netID) == key }.count
            let countB = b.filter { ($0.netID.isEmpty ? "–" : $0.netID) == key }.count
            emit(IDELanguageRunText.t("∆ \(board) 过孔 \(key)：\(countA) → \(countB) 个（\(String((new[key] ?? old[key] ?? "–").prefix(60)))）",
                                      "∆ \(board) vias \(key): \(countA) → \(countB) (\(String((new[key] ?? old[key] ?? "–").prefix(60))))"))
        }
    }

    private static func compareZones(_ a: [EDAZone], _ b: [EDAZone], board: String, emit: (String) -> Void) {
        let old = Dictionary(a.map { ("\($0.netID):\($0.layer):\($0.id)", $0) }, uniquingKeysWith: { first, _ in first })
        let new = Dictionary(b.map { ("\($0.netID):\($0.layer):\($0.id)", $0) }, uniquingKeysWith: { first, _ in first })
        if old.count != new.count {
            emit(IDELanguageRunText.t("∆ \(board) 铺铜区数量：\(a.count) → \(b.count)",
                                      "∆ \(board) copper zones: \(a.count) → \(b.count)"))
            return
        }
        for (key, x) in old {
            guard let y = new[key], x != y else { continue }
            let label = "\(x.netID.isEmpty ? "–" : x.netID) · \(x.layer)"
            if x.outline != y.outline {
                emit(IDELanguageRunText.t("∆ \(board) 铺铜 \(label) 轮廓已更改", "∆ \(board) zone \(label) outline changed"))
            } else {
                emit(IDELanguageRunText.t("∆ \(board) 铺铜 \(label) 参数或填充已更改", "∆ \(board) zone \(label) settings or fill changed"))
            }
        }
    }

    // MARK: Diagram & GIS

    private static func compareDiagrams(original: Data, edited: Data) -> StudioConflictComparison {
        guard let old = try? DiagramExchange.importData(original, format: .floemap),
              let new = try? DiagramExchange.importData(edited, format: .floemap) else {
            return .unsupported(IDELanguageRunText.t("脑图文件无法解析，未逐项比较。", "The mind map couldn't be parsed for itemized comparison."))
        }
        var lines: [String] = [], total = 0
        var categorized: [StudioComparisonSection.Category: (lines: [String], total: Int)] = [:]
        func emit(_ text: String, _ category: StudioComparisonSection.Category = .parameters) {
            total += 1
            if lines.count < maxSectionLines { lines.append(text) }
            categorized[category, default: ([], 0)].total += 1
            if categorized[category]!.lines.count < maxSectionLines { categorized[category]!.lines.append(text) }
        }
        let oldPages = uniqueBy(old.document.pages, key: \.title)
        let newPages = uniqueBy(new.document.pages, key: \.title)
        for title in Set(oldPages.keys).union(newPages.keys).sorted() {
            let a = oldPages[title], b = newPages[title]
            if a == nil { emit("+ \(pageTitle) \(title)"); continue }
            if b == nil { emit("− \(pageTitle) \(title)"); continue }
            let oldTopics = uniqueBy(a!.elements, key: \.id)
            let newTopics = uniqueBy(b!.elements, key: \.id)
            for id in Set(oldTopics.keys).union(newTopics.keys).sorted(by: { $0.uuidString < $1.uuidString }) {
                let x = oldTopics[id], y = newTopics[id]
                if x == nil { emit("+ \(String((y?.title ?? "").prefix(80)))"); continue }
                if y == nil { emit("− \(String((x?.title ?? "").prefix(80)))"); continue }
                if x!.title != y!.title {
                    emit("∆ \(String(x!.title.prefix(50))) → \(String(y!.title.prefix(50)))")
                } else if x!.parentID != y!.parentID || x!.collapsed != y!.collapsed || x!.content != y!.content {
                    emit(IDELanguageRunText.t("∆ 节点 \(String(x!.title.prefix(60))) 结构或内容已更改",
                                              "∆ Topic \(String(x!.title.prefix(60))) structure or notes changed"))
                }
            }
            if a!.connections != b!.connections {
                emit(IDELanguageRunText.t("∆ \(title) 连线：\(a!.connections.count) → \(b!.connections.count)",
                                          "∆ \(title) connections: \(a!.connections.count) → \(b!.connections.count)"))
            }
        }
        let oldTasks = uniqueBy(old.document.tasks, key: \.id)
        let newTasks = uniqueBy(new.document.tasks, key: \.id)
        for id in Set(oldTasks.keys).union(newTasks.keys).sorted(by: { $0.uuidString < $1.uuidString }) where oldTasks[id] != newTasks[id] {
            emit(IDELanguageRunText.t("∆ 任务 \(String((newTasks[id]?.title ?? oldTasks[id]?.title ?? "").prefix(60))) 已更改",
                                      "∆ Task \(String((newTasks[id]?.title ?? oldTasks[id]?.title ?? "").prefix(60))) changed"))
        }
        compareAssetLists(old.document.assets.map { ($0.fileName, $0.byteCount, $0.sha256 ?? "") },
                          new.document.assets.map { ($0.fileName, $0.byteCount, $0.sha256 ?? "") },
                          label: attachmentLabel) { emit($0, .assets) }
        var notes: [String] = []
        if total > lines.count {
            notes.append(IDELanguageRunText.t("仅显示前 \(lines.count) 项脑图变化。", "Showing the first \(lines.count) mind-map changes."))
        }
        return StudioConflictComparison(availability: .itemized, lines: lines, notes: notes, totalChanges: total,
                                        sections: makeSections(categorized))
    }

    private static var pageTitle: String { IDELanguageRunText.t("页面", "Page") }
    private static var attachmentLabel: String { IDELanguageRunText.t("附件", "Attachment") }

    private static func compareGeography(original: Data, edited: Data) -> StudioConflictComparison {
        guard let a = try? JSONSerialization.jsonObject(with: original) as? [String: Any],
              let b = try? JSONSerialization.jsonObject(with: edited) as? [String: Any],
              a["kind"] as? String == "gis", b["kind"] as? String == "gis",
              let oldData = a["data"] as? [String: Any], let newData = b["data"] as? [String: Any] else {
            return .unsupported(IDELanguageRunText.t("地图工程格式不受支持，无法逐项比较。",
                                                     "The GIS project format is unsupported for itemized comparison."))
        }
        var lines: [String] = [], total = 0
        func emit(_ text: String) { total += 1; if lines.count < maxSectionLines { lines.append(text) } }
        if let x = oldData["crs"] as? String, let y = newData["crs"] as? String, x != y {
            emit(IDELanguageRunText.t("∆ 坐标系：\(x) → \(y)", "∆ CRS: \(x) → \(y)"))
        }
        let oldLayers = layersByName(oldData["layers"])
        let newLayers = layersByName(newData["layers"])
        for name in Set(oldLayers.keys).union(newLayers.keys).sorted() {
            let x = oldLayers[name], y = newLayers[name]
            if x == nil { emit("+ \(layerTitle) \(name)"); continue }
            if y == nil { emit("− \(layerTitle) \(name)"); continue }
            let fx = featureCount(x!), fy = featureCount(y!)
            if fx != fy {
                emit(IDELanguageRunText.t("∆ 图层 \(name) 要素数：\(fx) → \(fy)", "∆ Layer \(name) features: \(fx) → \(fy)"))
            } else if canonicalJSON(x!) != canonicalJSON(y!) {
                emit(IDELanguageRunText.t("∆ 图层 \(name) 样式或属性已更改", "∆ Layer \(name) style or attributes changed"))
            }
        }
        return StudioConflictComparison(availability: .itemized, lines: lines, notes: [], totalChanges: total)
    }

    private static var layerTitle: String { IDELanguageRunText.t("图层", "Layer") }

    private static func layersByName(_ value: Any?) -> [String: [String: Any]] {
        guard let array = value as? [[String: Any]] else { return [:] }
        var result: [String: [String: Any]] = [:]
        for (index, layer) in array.enumerated() {
            let name = layer["name"] as? String ?? "Layer \(index + 1)"
            if result[name] == nil { result[name] = layer }
        }
        return result
    }

    private static func featureCount(_ layer: [String: Any]) -> Int {
        ((layer["data"] as? [String: Any])?["features"] as? [Any])?.count ?? 0
    }

    // MARK: Portable .floework archives (CAD, print, CAM, documents, media, games)

    private struct ArchiveEntry {
        let size: Int
        let sha256: String
        /// Retained only for bounded structured documents (≤16 MiB) so large
        /// geometry/material blobs are compared by streaming digest + size.
        let data: Data?
        let text: String?
        var isText: Bool { text != nil }
    }

    private static func comparePortableArchive(original: Data, edited: Data, kind: PersonalContentKind,
                                               limit: Int) -> StudioConflictComparison {
        let oldEntries: [String: ArchiveEntry], newEntries: [String: ArchiveEntry]
        do {
            oldEntries = try readPortableEntries(original, limit: limit)
            newEntries = try readPortableEntries(edited, limit: limit)
        } catch {
            return .unsupported(IDELanguageRunText.t("工程包无法安全读取或超过比较上限，未逐项比较。",
                                                      "The project archive couldn't be read safely or exceeds the comparison limit."))
        }
        var lines: [String] = [], notes: [String] = [], total = 0
        var categorized: [StudioComparisonSection.Category: (lines: [String], total: Int)] = [:]
        var binaryChanges = 0
        func emit(_ text: String, _ category: StudioComparisonSection.Category = .files) {
            total += 1
            if lines.count < maxSectionLines * 2 { lines.append(text) }
            categorized[category, default: ([], 0)].total += 1
            if categorized[category]!.lines.count < maxSectionLines * 2 { categorized[category]!.lines.append(text) }
        }
        if kind == .cad2D || kind == .cad3D || kind == .printing || kind == .manufacturing {
            let path = "Document.floecad/document.json"
            if oldEntries[path] != nil || newEntries[path] != nil {
                if (oldEntries[path] != nil && oldEntries[path]?.data == nil)
                    || (newEntries[path] != nil && newEntries[path]?.data == nil) {
                    notes.append(IDELanguageRunText.t("CAD 文档元数据过大，未逐项比较参数。",
                                                      "CAD metadata is too large; parameter comparison was skipped."))
                } else {
                    compareCAD(oldEntries[path]?.data, newEntries[path]?.data, emit: { emit($0, .parameters) }, notes: &notes)
                }
            }
        }
        for name in Set(oldEntries.keys).union(newEntries.keys).sorted() {
            try? Task.checkCancellation()
            if kind == .cad2D || kind == .cad3D || kind == .printing || kind == .manufacturing,
               name == "Document.floecad/document.json" { continue }
            // Export receipt carries a fresh timestamp on every snapshot, not a user edit.
            if name == "LibraryCopy.json" { continue }
            let a = oldEntries[name], b = newEntries[name]
            if name.hasPrefix("Document.floecad/blobs/") {
                if a?.sha256 != b?.sha256 {
                    binaryChanges += 1
                    emit("∆ \(String(name.prefix(90)))", .assets)
                }
                continue
            }
            if name == "Project.json" {
                if a?.sha256 != b?.sha256 { compareArchiveHeader(a?.data, b?.data) { emit($0, .files) } }
                continue
            }
            if a == nil {
                emit("+ \(String(name.prefix(100))) (\(ByteCountFormatter.string(fromByteCount: Int64(b!.size), countStyle: .file)))",
                     b!.isText ? .files : .assets)
                if !b!.isText { binaryChanges += 1 }
                continue
            }
            if b == nil {
                emit("− \(String(name.prefix(100)))", a!.isText ? .files : .assets)
                if !a!.isText { binaryChanges += 1 }
                continue
            }
            guard a!.sha256 != b!.sha256 else { continue }
            if name == "Printing/print.json" || name == "Printing/manifest.json",
               let left = a!.text, let right = b!.text {
                comparePrint(name: name, old: left, new: right) { emit($0, .operations) }
            } else if name == "Manufacturing/draft.json", let left = a!.text, let right = b!.text {
                compareManufacturing(name: name, old: left, new: right) { emit($0, .operations) }
            } else if let left = a!.text, let right = b!.text, isLineDiffable(name) {
                let category: StudioComparisonSection.Category = name.hasSuffix("/draft.json") ? .operations : .files
                appendTextDiff(name: name, old: left, new: right) { emit($0, category) }
            } else {
                let oldSize = ByteCountFormatter.string(fromByteCount: Int64(a!.size), countStyle: .file)
                let newSize = ByteCountFormatter.string(fromByteCount: Int64(b!.size), countStyle: .file)
                let category: StudioComparisonSection.Category = a!.isText && b!.isText ? .files : .assets
                emit("∆ \(String(name.prefix(90))) (\(oldSize) → \(newSize))", category)
                if !a!.isText || !b!.isText { binaryChanges += 1 }
            }
        }
        if binaryChanges > 0 {
            notes.append(IDELanguageRunText.t(
                "\(binaryChanges) 项二进制素材/几何缓存仅按内容摘要与大小比对，不支持内部结构逐项比较。",
                "\(binaryChanges) binary asset/geometry change(s) compared by digest and size only; internal structure comparison is unsupported."))
        }
        if total > lines.count {
            notes.append(IDELanguageRunText.t("仅显示前 \(lines.count) 项变化。", "Showing the first \(lines.count) changes."))
        }
        return StudioConflictComparison(availability: .itemized, lines: lines, notes: notes, totalChanges: total,
                                        sections: makeSections(categorized))
    }

    private static func readPortableEntries(_ bytes: Data, limit: Int) throws -> [String: ArchiveEntry] {
        let archive = try Archive(data: bytes, accessMode: .read)
        var result: [String: ArchiveEntry] = [:]
        var remaining = limit * 2
        var count = 0
        let retainLimit = 16 << 20
        for entry in archive {
            try Task.checkCancellation()
            guard entry.type != .symlink else { throw PersonalContentError.invalidProject }
            guard entry.type == .file else { continue }
            count += 1
            // PortableWorkArchive stores its small Header at the archive root;
            // every payload file lives under Content/.
            let path = entry.path
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            let isRootHeader = path == "Project.json"
            guard count <= 2048, path.utf8.count < 2048, components.count <= 48,
                  isRootHeader || components.first == "Content",
                  !path.contains("\\"), !path.contains(":"),
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  entry.uncompressedSize <= UInt64(isRootHeader ? 8192 : limit),
                  entry.uncompressedSize <= UInt64(remaining)
            else { throw PersonalContentError.invalidProject }
            let name = isRootHeader ? path : String(path.dropFirst("Content/".count))
            guard result[name] == nil else { throw PersonalContentError.invalidProject }
            let retain = Int(entry.uncompressedSize) <= retainLimit
            var data = Data()
            if retain { data.reserveCapacity(min(Int(entry.uncompressedSize), 1 << 20)) }
            var hasher = SHA256()
            var extracted = 0
            let checksum = try archive.extract(entry, bufferSize: 65536) { chunk in
                try Task.checkCancellation()
                guard chunk.count <= remaining else { throw PersonalContentError.invalidProject }
                remaining -= chunk.count
                extracted += chunk.count
                hasher.update(data: chunk)
                if retain { data.append(chunk) }
            }
            guard checksum == entry.checksum, extracted == Int(entry.uncompressedSize) else {
                throw PersonalContentError.invalidProject
            }
            let text = retain ? decodedText(data) : nil
            result[name] = ArchiveEntry(size: extracted,
                                        sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
                                        data: retain ? data : nil, text: text)
        }
        return result
    }

    /// Compares user-meaningful header fields only; `sourceID`/`contentID`
    /// identify the Space copy and legitimately differ across copies.
    private static func compareArchiveHeader(_ oldData: Data?, _ newData: Data?, emit: (String) -> Void) {
        guard let oldData, let newData else {
            emit(IDELanguageRunText.t("∆ 工程包元数据已更改", "∆ Archive metadata changed"))
            return
        }
        if let oldHeader = try? JSONDecoder().decode(PortableWorkArchive.Header.self, from: oldData),
           let newHeader = try? JSONDecoder().decode(PortableWorkArchive.Header.self, from: newData) {
            if oldHeader.title != newHeader.title {
                emit(IDELanguageRunText.t("∆ 工程名称：\(oldHeader.title) → \(newHeader.title)",
                                          "∆ Project title: \(oldHeader.title) → \(newHeader.title)"))
            }
            if oldHeader.kind != newHeader.kind {
                emit(IDELanguageRunText.t("∆ 工程类型：\(oldHeader.kind.rawValue) → \(newHeader.kind.rawValue)",
                                          "∆ Project kind: \(oldHeader.kind.rawValue) → \(newHeader.kind.rawValue)"))
            }
        } else {
            emit(IDELanguageRunText.t("∆ 工程包元数据已更改", "∆ Archive metadata changed"))
        }
    }

    /// UTF-8 text without NUL or binary C0 control bytes (tab/LF/FF/CR stay
    /// valid), so binary assets never masquerade as text just because a short
    /// byte sequence happens to decode.
    private static func decodedText(_ data: Data) -> String? {
        guard data.count <= textDiffLimit, let text = String(data: data, encoding: .utf8) else { return nil }
        if text.unicodeScalars.contains(where: {
            $0.value < 32 && $0.value != 9 && $0.value != 10 && $0.value != 12 && $0.value != 13
        }) { return nil }
        return text
    }

    private static func isLineDiffable(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["txt", "md", "markdown", "csv", "tsv", "json", "xml", "yaml", "yml", "html", "htm", "css",
                "js", "ts", "py", "swift", "tex", "bib", "sty", "cls", "gd", "cs", "tscn", "tres",
                "shader", "glsl", "vert", "frag", "toml", "ini", "cfg", "svg"].contains(ext)
    }

    private static func appendTextDiff(name: String, old: String, new: String, emit: (String) -> Void) {
        let a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        let prefix = zip(a, b).prefix(while: { $0 == $1 }).count
        let suffixLimit = min(a.count, b.count) - prefix
        let suffix = min(suffixLimit, zip(a.reversed(), b.reversed()).prefix(while: { $0 == $1 }).count)
        let removed = a.count - suffix - prefix
        let added = b.count - suffix - prefix
        let label = String(name.prefix(70))
        let hunkLineCap = 20
        if removed > 0, prefix < a.count {
            for index in prefix..<(prefix + min(removed, hunkLineCap)) {
                emit("− \(label):\(index + 1)  \(String(a[index].prefix(110)))")
            }
        }
        if added > 0, prefix < b.count {
            for index in prefix..<(prefix + min(added, hunkLineCap)) {
                emit("+ \(label):\(index + 1)  \(String(b[index].prefix(110)))")
            }
        }
        if removed > 1 || added > 1 {
            emit(IDELanguageRunText.t("∆ \(label)：+\(added) / −\(removed) 行",
                                      "∆ \(label): +\(added) / −\(removed) lines"))
        }
    }

    private static func makeSections(
        _ categorized: [StudioComparisonSection.Category: (lines: [String], total: Int)]
    ) -> [StudioComparisonSection] {
        StudioComparisonSection.Category.allCases.compactMap { category in
            guard let value = categorized[category], value.total > 0 else { return nil }
            return StudioComparisonSection(category: category, lines: value.lines, totalChanges: value.total)
        }
    }

    // MARK: Print layout / process and CAM tool / operation comparison

    private static func jsonRows(_ value: Any?) -> [String: [String: Any]] {
        guard let list = value as? [[String: Any]] else { return [:] }
        var result: [String: [String: Any]] = [:]
        for (index, row) in list.enumerated() {
            let key = (row["id"] as? String) ?? (row["name"] as? String) ?? "#\(index)"
            if result[key] == nil { result[key] = row }
        }
        return result
    }

    private static func scalarText(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "–" }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return trim(number.doubleValue)
        }
        if let text = value as? String { return String(text.prefix(60)) }
        if let array = value as? [Any], array.count <= 8, array.allSatisfy({ $0 is NSNumber }) {
            return "[" + array.compactMap { ($0 as? NSNumber).map { trim($0.doubleValue) } }.joined(separator: ", ") + "]"
        }
        return canonicalJSON(value).prefix(60).description
    }

    private static func comparePrint(name: String, old: String, new: String, emit: (String) -> Void) {
        guard let a = try? JSONSerialization.jsonObject(with: Data(old.utf8)) as? [String: Any],
              let b = try? JSONSerialization.jsonObject(with: Data(new.utf8)) as? [String: Any] else {
            emit("∆ \(String(name.prefix(90)))")
            return
        }
        let label = IDELanguageRunText.t("打印", "Print")
        for key in ["layerHeight", "preset", "cadAttached"] where !isEqualJSON(a[key] ?? NSNull(), b[key] ?? NSNull()) {
            emit("∆ \(label) · \(key): \(scalarText(a[key])) → \(scalarText(b[key]))")
        }
        let oldSettings = a["processSettings"] as? [String: Any] ?? [:]
        let newSettings = b["processSettings"] as? [String: Any] ?? [:]
        for key in Set(oldSettings.keys).union(newSettings.keys).sorted()
        where !isEqualJSON(oldSettings[key] ?? NSNull(), newSettings[key] ?? NSNull()) {
            emit("∆ \(label) · \(key): \(scalarText(oldSettings[key])) → \(scalarText(newSettings[key]))")
        }
        if canonicalJSON(a["machine"]) != canonicalJSON(b["machine"]) {
            emit(IDELanguageRunText.t("∆ 打印机或热床配置已更改", "∆ Printer or bed configuration changed"))
        }
        let oldPlates = jsonRows(a["plates"]), newPlates = jsonRows(b["plates"])
        for (id, plate) in newPlates where oldPlates[id] == nil {
            emit(IDELanguageRunText.t("+ 打印盘 \(plate["name"] as? String ?? id)",
                                      "+ Print plate \(plate["name"] as? String ?? id)"))
        }
        for (id, plate) in oldPlates where newPlates[id] == nil {
            emit(IDELanguageRunText.t("− 打印盘 \(plate["name"] as? String ?? id)",
                                      "− Print plate \(plate["name"] as? String ?? id)"))
        }
        for (id, plate) in newPlates {
            guard let prior = oldPlates[id] else { continue }
            let plateName = plate["name"] as? String ?? prior["name"] as? String ?? id
            if (prior["name"] as? String) != (plate["name"] as? String) {
                emit(IDELanguageRunText.t("∆ 打印盘重命名：\(prior["name"] as? String ?? id) → \(plateName)",
                                          "∆ Plate renamed: \(prior["name"] as? String ?? id) → \(plateName)"))
            }
            if canonicalJSON(prior["settings"]) != canonicalJSON(plate["settings"]) {
                emit(IDELanguageRunText.t("∆ 打印盘 \(plateName) 工艺参数已更改", "∆ Plate \(plateName) process settings changed"))
            }
        }
        let oldObjects = jsonRows(a["objects"]), newObjects = jsonRows(b["objects"])
        for (id, object) in newObjects where oldObjects[id] == nil {
            let objectName = object["name"] as? String ?? id
            emit(IDELanguageRunText.t("+ 打印对象 \(objectName)", "+ Print object \(objectName)"))
        }
        for (id, object) in oldObjects where newObjects[id] == nil {
            let objectName = object["name"] as? String ?? id
            emit(IDELanguageRunText.t("− 打印对象 \(objectName)", "− Print object \(objectName)"))
        }
        for (id, object) in newObjects {
            guard let prior = oldObjects[id] else { continue }
            let objectName = object["name"] as? String ?? prior["name"] as? String ?? id
            for key in ["name", "toolID", "plateID", "meshAsset"] where !isEqualJSON(prior[key] ?? NSNull(), object[key] ?? NSNull()) {
                emit("∆ \(IDELanguageRunText.t("打印对象", "Object")) \(objectName) · \(key): \(scalarText(prior[key])) → \(scalarText(object[key]))")
            }
            if canonicalJSON(prior["cadPlacement"]) != canonicalJSON(object["cadPlacement"]) {
                emit(IDELanguageRunText.t("∆ 打印对象 \(objectName) 位置/朝向/缩放已更改",
                                          "∆ Print object \(objectName) placement/orientation/scale changed"))
            }
        }
    }

    private static func compareManufacturing(name: String, old: String, new: String, emit: (String) -> Void) {
        guard let a = try? JSONSerialization.jsonObject(with: Data(old.utf8)) as? [String: Any],
              let b = try? JSONSerialization.jsonObject(with: Data(new.utf8)) as? [String: Any] else {
            emit("∆ \(String(name.prefix(90)))")
            return
        }
        if (a["name"] as? String) != (b["name"] as? String) {
            emit(IDELanguageRunText.t("∆ 加工任务名称：\(a["name"] as? String ?? "–") → \(b["name"] as? String ?? "–")",
                                      "∆ Machining study: \(a["name"] as? String ?? "–") → \(b["name"] as? String ?? "–")"))
        }
        for key in ["stock", "turning", "milling", "machineSetup", "turningSetup", "acMotion", "parameters"] {
            let left = a[key] as? [String: Any], right = b[key] as? [String: Any]
            if canonicalJSON(left ?? [:]) == canonicalJSON(right ?? [:]) { continue }
            var leftScalars: [String: String] = [:], rightScalars: [String: String] = [:]
            if let left { collectScalars(left, path: "", depth: 0, into: &leftScalars) }
            if let right { collectScalars(right, path: "", depth: 0, into: &rightScalars) }
            var emitted = false
            for field in Set(leftScalars.keys).union(rightScalars.keys).sorted() where leftScalars[field] != rightScalars[field] {
                let title = key == "stock" ? IDELanguageRunText.t("毛坯", "Stock") : key
                emit("∆ \(title) · \(field): \(leftScalars[field] ?? "–") → \(rightScalars[field] ?? "–")")
                emitted = true
            }
            if !emitted {
                emit(IDELanguageRunText.t("∆ 加工设置 \(key) 已更改", "∆ Machining setup \(key) changed"))
            }
        }
        let oldCAM = a["cam"] as? [String: Any] ?? [:]
        let newCAM = b["cam"] as? [String: Any] ?? [:]
        let oldTools = jsonRows(oldCAM["tools"]), newTools = jsonRows(newCAM["tools"])
        for (id, tool) in newTools where oldTools[id] == nil {
            emit(IDELanguageRunText.t("+ 刀具 \(tool["name"] as? String ?? id)",
                                      "+ Tool \(tool["name"] as? String ?? id)"))
        }
        for (id, tool) in oldTools where newTools[id] == nil {
            emit(IDELanguageRunText.t("− 刀具 \(tool["name"] as? String ?? id)",
                                      "− Tool \(tool["name"] as? String ?? id)"))
        }
        for (id, tool) in newTools {
            guard let prior = oldTools[id] else { continue }
            let toolName = tool["name"] as? String ?? prior["name"] as? String ?? id
            for key in ["name", "kind", "diameterMM", "cuttingLengthMM", "tipAngleDegrees", "flutes"]
            where !isEqualJSON(prior[key] ?? NSNull(), tool[key] ?? NSNull()) {
                emit("∆ \(IDELanguageRunText.t("刀具", "Tool")) \(toolName) · \(key): \(scalarText(prior[key])) → \(scalarText(tool[key]))")
            }
        }
        let oldOpsList = oldCAM["operations"] as? [[String: Any]] ?? []
        let newOpsList = newCAM["operations"] as? [[String: Any]] ?? []
        let oldOps = jsonRows(oldOpsList), newOps = jsonRows(newOpsList)
        if oldOpsList.compactMap({ $0["id"] as? String }) != newOpsList.compactMap({ $0["id"] as? String }),
           Set(oldOps.keys) == Set(newOps.keys), !oldOps.isEmpty {
            emit(IDELanguageRunText.t("∆ 加工工序顺序已调整", "∆ Machining operation order changed"))
        }
        for (id, op) in newOps where oldOps[id] == nil {
            let opName = op["name"] as? String ?? id
            let strategy = op["strategy"] as? String ?? ""
            emit(IDELanguageRunText.t("+ 工序 \(opName)\(strategy.isEmpty ? "" : " (\(strategy))")",
                                      "+ Operation \(opName)\(strategy.isEmpty ? "" : " (\(strategy))")"))
        }
        for (id, op) in oldOps where newOps[id] == nil {
            let opName = op["name"] as? String ?? id
            emit(IDELanguageRunText.t("− 工序 \(opName)", "− Operation \(opName)"))
        }
        let processFields = ["name", "enabled", "strategy", "toolID", "depthMM", "stepDownMM", "stepOverMM",
                             "wallStockMM", "floorStockMM", "breakThroughMM", "clearanceMM", "feedMMPerMinute",
                             "plungeFeedMMPerMinute", "rapidMMPerMinute", "dwellSeconds", "cycle", "peckDepthMM",
                             "climb", "springPasses", "frame", "minUVMM", "maxUVMM", "centerUVMM", "radiusMM"]
        for (id, op) in newOps {
            guard let prior = oldOps[id] else { continue }
            let opName = op["name"] as? String ?? prior["name"] as? String ?? id
            for key in processFields where !isEqualJSON(prior[key] ?? NSNull(), op[key] ?? NSNull()) {
                emit("∆ \(IDELanguageRunText.t("工序", "Operation")) \(opName) · \(key): \(scalarText(prior[key])) → \(scalarText(op[key]))")
            }
            for key in ["contourUVMM", "holesUVMM", "cutting", "parameters"] where canonicalJSON(prior[key]) != canonicalJSON(op[key]) {
                emit(IDELanguageRunText.t("∆ 工序 \(opName) · \(key) 已更改", "∆ Operation \(opName) · \(key) changed"))
            }
        }
    }

    // MARK: CAD parameter / sketch / body comparison from verified document.json

    private struct CADRecord: Decodable, Equatable {
        struct Variable: Decodable, Equatable {
            let variableID: UUID
            let orderIndex: Int
            let name: String
            let expression: String
            let value: Double
        }
        struct Feature: Decodable, Equatable {
            let featureID: UUID
            let orderIndex: Int
            let name: String
            let suppressed: Bool
            let kind: Data
        }
        struct Body: Decodable, Equatable {
            let bodyID: UUID
            let name: String
            let isHidden: Bool
            let meshSHA256: String?
            let brepSHA256: String?
        }
        struct Blob: Decodable, Equatable {
            let blobID: UUID
            let data: Data
            let sha256: String
        }
        struct Image: Decodable, Equatable {
            let imageID: UUID
            let imageSHA256: String?
        }
        let variables: [Variable]
        let features: [Feature]
        let bodies: [Body]
        let sketches: [Blob]
        let planes: [Blob]
        let axes: [Blob]
        let images: [Image]?
        let datumPoints: [Blob]?
        let assembly: Data?
        let drawings: Data?
        let scripts: Data?
        let materials: Data?
        let animation: Data?
        let building: Data?
    }

    private static func compareCAD(_ oldData: Data?, _ newData: Data?, emit: (String) -> Void, notes: inout [String]) {
        guard let oldData, let newData else {
            emit(IDELanguageRunText.t("∆ CAD 文档已创建或移除", "∆ CAD document added or removed"))
            return
        }
        guard oldData.count <= 16 << 20, newData.count <= 16 << 20,
              let old = try? JSONDecoder().decode(CADRecord.self, from: oldData),
              let new = try? JSONDecoder().decode(CADRecord.self, from: newData) else {
            notes.append(IDELanguageRunText.t("CAD 文档元数据过大或无法解析，未逐项比较参数。",
                                              "CAD metadata is too large or unreadable; parameter comparison was skipped."))
            return
        }
        let a = old, b = new
        // Variables
        let oldVars = uniqueBy(a.variables, key: \.variableID)
        let newVars = uniqueBy(b.variables, key: \.variableID)
        for (id, x) in oldVars where newVars[id] == nil {
            emit(IDELanguageRunText.t("− CAD 变量 \(x.name)", "− CAD variable \(x.name)"))
        }
        for (id, y) in newVars {
            guard let x = oldVars[id] else {
                emit(IDELanguageRunText.t("+ CAD 变量 \(y.name) = \(formatScalar(y.expression, value: y.value))",
                                          "+ CAD variable \(y.name) = \(formatScalar(y.expression, value: y.value))"))
                continue
            }
            if x.name != y.name || x.expression != y.expression || x.value != y.value {
                emit(IDELanguageRunText.t(
                    "∆ CAD 变量 \(y.name)：\(formatScalar(x.expression, value: x.value)) → \(formatScalar(y.expression, value: y.value))",
                    "∆ CAD variable \(y.name): \(formatScalar(x.expression, value: x.value)) → \(formatScalar(y.expression, value: y.value))"))
            }
        }
        // Feature history & typed parameters
        let oldFeatures = uniqueBy(a.features, key: \.featureID)
        let newFeatures = uniqueBy(b.features, key: \.featureID)
        let oldOrder = a.features.sorted { $0.orderIndex < $1.orderIndex }.map(\.featureID)
        let newOrder = b.features.sorted { $0.orderIndex < $1.orderIndex }.map(\.featureID)
        if oldOrder != newOrder, Set(oldOrder) == Set(newOrder) {
            emit(IDELanguageRunText.t("∆ CAD 特征历史顺序已调整", "∆ CAD feature history order changed"))
        }
        var opaqueFeatureChange = false
        for (id, x) in oldFeatures where newFeatures[id] == nil {
            emit("− \(featureTitle) \(x.name)")
        }
        for (id, y) in newFeatures {
            guard let x = oldFeatures[id] else {
                let params = featureParameters(y.kind)
                opaqueFeatureChange = opaqueFeatureChange || params == nil
                emit("+ \(featureTitle) \(y.name)\(params.map { $0.isEmpty ? "" : " (" + summarize($0) + ")" } ?? "")")
                continue
            }
            if x.name != y.name {
                emit(IDELanguageRunText.t("∆ 特征重命名：\(x.name) → \(y.name)", "∆ Feature renamed: \(x.name) → \(y.name)"))
            }
            if x.suppressed != y.suppressed {
                emit(IDELanguageRunText.t(
                    "∆ 特征 \(y.name)：\(x.suppressed ? "已抑制" : "已启用") → \(y.suppressed ? "已抑制" : "已启用")",
                    "∆ Feature \(y.name): \(x.suppressed ? "suppressed" : "active") → \(y.suppressed ? "suppressed" : "active")"))
            }
            guard x.kind != y.kind else { continue }
            let left = featureParameters(x.kind), right = featureParameters(y.kind)
            if let left, let right {
                let kindName = right["kind"] ?? left["kind"] ?? ""
                for key in Set(left.keys).union(right.keys).sorted() where key != "kind" && left[key] != right[key] {
                    emit("∆ \(featureTitle) \(y.name)\(kindName.isEmpty ? "" : " (\(kindName))") · \(key)：\(left[key] ?? "–") → \(right[key] ?? "–")")
                }
            } else {
                opaqueFeatureChange = true
                emit("∆ \(featureTitle) \(y.name)")
            }
        }
        if opaqueFeatureChange {
            notes.append(IDELanguageRunText.t("部分网格/曲面/混合特征的参数不支持逐项展开。",
                                              "Some mesh/surface/hybrid feature parameters can't be expanded item by item."))
        }
        // Bodies (geometry/material/visibility)
        let oldBodies = uniqueBy(a.bodies, key: \.bodyID)
        let newBodies = uniqueBy(b.bodies, key: \.bodyID)
        for (id, y) in newBodies {
            guard let x = oldBodies[id] else {
                emit(IDELanguageRunText.t("+ 实体 \(y.name)", "+ Body \(y.name)"))
                continue
            }
            if x.name != y.name || x.isHidden != y.isHidden {
                emit(IDELanguageRunText.t("∆ 实体 \(y.name) 名称或可见性已更改", "∆ Body \(y.name) name or visibility changed"))
            }
            if x.meshSHA256 != y.meshSHA256 || x.brepSHA256 != y.brepSHA256 {
                emit(IDELanguageRunText.t("∆ 实体 \(y.name) 几何已更改", "∆ Body \(y.name) geometry changed"))
            }
        }
        for (id, x) in oldBodies where newBodies[id] == nil {
            emit(IDELanguageRunText.t("− 实体 \(x.name)", "− Body \(x.name)"))
        }
        // Sketches (dimensions & entity geometry)
        let oldSketches = uniqueBy(a.sketches, key: \.blobID)
        let newSketches = uniqueBy(b.sketches, key: \.blobID)
        for (id, y) in newSketches {
            guard let x = oldSketches[id] else {
                emit(IDELanguageRunText.t("+ 草图", "+ Sketch"))
                continue
            }
            if x.sha256 != y.sha256 { compareSketch(x.data, y.data, emit: emit, notes: &notes) }
        }
        for (id, _) in oldSketches where newSketches[id] == nil {
            emit(IDELanguageRunText.t("− 草图", "− Sketch"))
        }
        if a.planes != b.planes || a.axes != b.axes || a.datumPoints != b.datumPoints {
            emit(IDELanguageRunText.t("∆ 基准面/轴/点已更改", "∆ Datum planes/axes/points changed"))
        }
        if a.images != b.images {
            emit(IDELanguageRunText.t("∆ CAD 参考图片已更改", "∆ CAD reference images changed"))
        }
        if a.assembly != b.assembly || a.drawings != b.drawings || a.scripts != b.scripts
            || a.materials != b.materials || a.animation != b.animation || a.building != b.building {
            notes.append(IDELanguageRunText.t(
                "CAD 装配、工程图、脚本、材质或动画记录已更改，这些扩展记录暂不支持逐项比较。",
                "CAD assembly, drawing, script, material or animation records changed; itemized comparison of these extensions is unsupported."))
        }
    }

    private static var featureTitle: String { IDELanguageRunText.t("特征", "Feature") }

    private static func formatScalar(_ expression: String, value: Double) -> String {
        let number = trim(value)
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == number ? number : "\(number) (\(String(trimmed.prefix(40))))"
    }

    /// Extracts scalar feature parameters from the canonical `FeatureKind` JSON
    /// without instantiating an OCCT kernel. Reference IDs, geometry caches and
    /// opaque mesh/surface payloads are excluded rather than guessed.
    private static func featureParameters(_ data: Data) -> [String: String]? {
        guard data.count <= 1 << 20,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root.count == 1, let kind = root.keys.first, let payload = root[kind] as? [String: Any] else {
            return nil
        }
        if ["hybrid", "polygonCage", "voxelRemesh", "surface"].contains(kind) { return nil }
        var result: [String: String] = ["kind": kind]
        for (key, value) in payload.sorted(by: { $0.key < $1.key }) {
            collectScalars(value, path: key, depth: 0, into: &result)
        }
        return result
    }

    private static func collectScalars(_ value: Any, path: String, depth: Int, into result: inout [String: String]) {
        guard depth <= 4, result.count < 40 else { return }
        let leaf = path.split(separator: ".").last.map(String.init) ?? path
        if isReferenceKey(leaf) { return }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            result[path] = trim(number.doubleValue)
        } else if let flag = value as? Bool {
            if ["symmetric", "flipped", "keepOriginal", "locked", "reverse", "reversed"].contains(leaf) {
                result[path] = flag ? "true" : "false"
            }
        } else if let text = value as? String {
            if ["formula", "mode", "kind", "hand", "ends", "representation", "op", "end"].contains(leaf) {
                result[path] = String(text.prefix(60))
            }
        } else if let array = value as? [Any] {
            if ["points", "translation", "originMM", "axis", "delta", "minUVMM", "maxUVMM"].contains(leaf),
               array.count <= 8, array.allSatisfy({ $0 is NSNumber }) {
                result[path] = "[" + array.compactMap { ($0 as? NSNumber).map { trim($0.doubleValue) } }.joined(separator: ", ") + "]"
            } else if !array.isEmpty, array.allSatisfy({ $0 is [String: Any] }), array.count <= 16 {
                for (index, item) in array.enumerated() {
                    if let dict = item as? [String: Any] {
                        for (key, child) in dict where ["name", "value", "formula", "pitch", "diameter", "length", "radius", "distance", "angle", "count", "spacing"].contains(key) {
                            collectScalars(child, path: "\(path)[\(index)].\(key)", depth: depth + 1, into: &result)
                        }
                    }
                }
            }
        } else if let dict = value as? [String: Any] {
            if path.hasSuffix("spec") || path.hasSuffix("delta") || path.hasSuffix("placement")
                || ["distance", "angle", "radius", "setback", "thickness", "pitch", "effectiveLength",
                    "depth", "counterboreDiameter", "counterboreDepth", "countersinkDiameter", "countersinkAngle",
                    "factor", "taperAngle"].contains(leaf) {
                for (key, child) in dict.sorted(by: { $0.key < $1.key }) {
                    if key == "formula", let formula = child as? String {
                        result["\(path).formula"] = String(formula.prefix(60))
                    } else if key != "formula" {
                        collectScalars(child, path: "\(path).\(key)", depth: depth + 1, into: &result)
                    }
                }
            }
        }
    }

    private static func isReferenceKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        if lower.hasSuffix("id") || lower.hasSuffix("uuid") || lower == "raw" { return true }
        return ["profile", "plane", "axis", "body", "target", "tools", "face", "faces", "edges",
                "resolvedtargets", "extraprofiles", "sourcesketchid", "placement_translation"].contains(lower)
            && lower != "placement"
    }

    private static func summarize(_ params: [String: String]) -> String {
        params.filter { $0.key != "kind" }.sorted { $0.key < $1.key }.prefix(3)
            .map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    }

    private static func compareSketch(_ oldData: Data, _ newData: Data, emit: (String) -> Void, notes: inout [String]) {
        guard let a = try? JSONSerialization.jsonObject(with: oldData) as? [String: Any],
              let b = try? JSONSerialization.jsonObject(with: newData) as? [String: Any] else {
            notes.append(IDELanguageRunText.t("草图几何已更改，但无法解析尺寸。",
                                              "Sketch geometry changed, but its dimensions couldn't be parsed."))
            return
        }
        let name = (b["name"] as? String) ?? (a["name"] as? String) ?? ""
        if let x = a["name"] as? String, let y = b["name"] as? String, x != y {
            emit(IDELanguageRunText.t("∆ 草图重命名：\(x) → \(y)", "∆ Sketch renamed: \(x) → \(y)"))
        }
        let oldDims = dimensionsByID(a["dimensions"])
        let newDims = dimensionsByID(b["dimensions"])
        for (id, y) in newDims {
            let value = y["value"] as? Double ?? 0
            let formula = y["formula"] as? String
            let unit = (y["kind"] as? String) == "angle" ? "rad" : "mm"
            if let x = oldDims[id] {
                let oldValue = x["value"] as? Double ?? 0
                if oldValue != value || (x["formula"] as? String) != formula {
                    emit(IDELanguageRunText.t(
                        "∆ 草图 \(name) 尺寸：\(formatScalar(x["formula"] as? String ?? "", value: oldValue)) \(unit) → \(formatScalar(formula ?? "", value: value)) \(unit)",
                        "∆ Sketch \(name) dimension: \(formatScalar(x["formula"] as? String ?? "", value: oldValue)) \(unit) → \(formatScalar(formula ?? "", value: value)) \(unit)"))
                }
            } else {
                emit(IDELanguageRunText.t("+ 草图 \(name) 尺寸 \(formatScalar(formula ?? "", value: value)) \(unit)",
                                          "+ Sketch \(name) dimension \(formatScalar(formula ?? "", value: value)) \(unit)"))
            }
        }
        for id in oldDims.keys where newDims[id] == nil {
            emit(IDELanguageRunText.t("− 草图 \(name) 尺寸约束", "− Sketch \(name) dimension"))
        }
        let oldEntities = (a["entities"] as? [Any])?.count ?? 0
        let newEntities = (b["entities"] as? [Any])?.count ?? 0
        if oldEntities != newEntities {
            emit(IDELanguageRunText.t("∆ 草图 \(name) 图元数量：\(oldEntities) → \(newEntities)",
                                      "∆ Sketch \(name) entities: \(oldEntities) → \(newEntities)"))
        } else if canonicalJSON(a["dimensions"]) == canonicalJSON(b["dimensions"]),
                  canonicalJSON(a["entities"]) != canonicalJSON(b["entities"]) {
            emit(IDELanguageRunText.t("∆ 草图 \(name) 图元几何已更改", "∆ Sketch \(name) entity geometry changed"))
        }
    }

    private static func dimensionsByID(_ value: Any?) -> [String: [String: Any]] {
        guard let list = value as? [[String: Any]] else { return [:] }
        var result: [String: [String: Any]] = [:]
        for item in list {
            if let id = item["id"] as? String { result[id] = item }
        }
        return result
    }

    // MARK: Shared helpers

    private static func compareAssetLists(_ a: [(String, Int, String)], _ b: [(String, Int, String)],
                                          label: String, emit: (String) -> Void) {
        let old = Dictionary(a.map { ($0.0, $0) }, uniquingKeysWith: { first, _ in first })
        let new = Dictionary(b.map { ($0.0, $0) }, uniquingKeysWith: { first, _ in first })
        for name in Set(old.keys).union(new.keys).sorted() {
            let x = old[name], y = new[name]
            if x == nil { emit("+ \(label) \(name)"); continue }
            if y == nil { emit("− \(label) \(name)"); continue }
            if x!.1 != y!.1 || x!.2 != y!.2 {
                emit("∆ \(label) \(name)")
            }
        }
    }

    private static func uniqueBy<T, K: Hashable>(_ list: [T], key: KeyPath<T, K>) -> [K: T] {
        var result: [K: T] = [:]
        for item in list where result[item[keyPath: key]] == nil { result[item[keyPath: key]] = item }
        return result
    }

    private static func trim(_ value: Double) -> String {
        guard value.isFinite else { return "–" }
        if value == 0 { return "0" }
        let rounded = (value * 1_000_000).rounded() / 1_000_000
        if rounded == rounded.rounded(), abs(rounded) < 1e15 { return String(Int64(rounded)) }
        return String(format: "%.4f", rounded)
            .replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)
    }

    private static func canonicalJSON(_ value: Any?) -> String {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func isEqualJSON(_ a: Any, _ b: Any) -> Bool {
        if let x = a as? NSNumber, let y = b as? NSNumber {
            if CFGetTypeID(x) == CFBooleanGetTypeID() || CFGetTypeID(y) == CFBooleanGetTypeID() {
                return CFGetTypeID(x) == CFGetTypeID(y) && x.boolValue == y.boolValue
            }
            return x.doubleValue == y.doubleValue
        }
        if let x = a as? String, let y = b as? String { return x == y }
        return canonicalJSON(a) == canonicalJSON(b)
    }
}
#endif
