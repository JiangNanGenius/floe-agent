// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Darwin
import FloeGameCore

/// The library resolves the containing directory and record first. This small
/// manifest verifies identity; it never selects a workspace or execution owner.
struct SpaceGameOriginal: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let projectID: UUID

    struct Location: Sendable {
        let files: URL
        let history: URL
        let support: URL
        let importJobs: URL
        let originalArchives: URL
        let transferJobs: URL
    }

    static func location(directory: URL) -> Location {
        let game = directory.appendingPathComponent("Game", isDirectory: true)
        let support = game.appendingPathComponent("Support", isDirectory: true)
        return .init(files: game.appendingPathComponent("Files", isDirectory: true),
            history: game.appendingPathComponent("History", isDirectory: true), support: support,
            importJobs: support.appendingPathComponent("ImportJobs", isDirectory: true),
            originalArchives: support.appendingPathComponent("OriginalArchives", isDirectory: true),
            transferJobs: support.appendingPathComponent("TransferJobs", isDirectory: true))
    }

    /// Called inside PersonalContentLibrary.create's unpublished staging area.
    /// No template is seeded: importing an external project remains the next step.
    static func create(id: UUID, title: String, directory: URL) async throws {
        let paths = location(directory: directory)
        for url in [paths.files, paths.history, paths.support, paths.importJobs, paths.originalArchives, paths.transferJobs] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
        }
        let repository = try FileGameProjectRepository(directory: paths.history)
        _ = try await repository.createProject(projectID: id, owner: .space(recordID: id), title: title)
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(Self(schemaVersion: 1, projectID: id))
        try data.write(to: directory.appendingPathComponent("Game/Original.json"), options: [.atomic])
    }

    static func verifiedLocation(id: UUID, directory: URL) async throws -> Location {
        let reader = try GameProjectReader(rootURL: directory, maximumFileBytes: 8_192)
        guard let data = try reader.read(GameRelativePath("Game/Original.json")) else { throw PersonalContentError.invalidProject }
        let original = try JSONDecoder().decode(Self.self, from: data)
        guard original.schemaVersion == 1, original.projectID == id else { throw PersonalContentError.invalidProject }
        let paths = location(directory: directory)
        for url in [paths.files, paths.history, paths.support] {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw PersonalContentError.invalidProject }
        }
        return paths
    }

    /// A live mount may advance HEAD while adopting a workspace version. Only
    /// portable content, not that local version, should dirty the outer file.
    static func portableRevision(id: UUID, directory: URL) async throws -> String {
        let project = try await read(id: id, directory: directory).project
        struct Contents: Encodable {
            let engine: String?
            let directories: [String]
            let files: [GameProjectFile]
        }
        let contents = Contents(engine: project.engine?.rawValue,
            directories: project.directories.map(\.value).sorted(),
            files: project.files.sorted { $0.path.value < $1.path.value })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return previewHash(try encoder.encode(contents))
    }

    /// Called only in the Library's unpublished import directory. The live IDE
    /// owns Files, while the standalone repository writes only immutable history.
    static func restorePortableFiles(from source: URL, id: UUID, paths: Location,
                                     expectedRevision: String) async throws {
        guard try !FileManager.default.contentsOfDirectory(atPath: source.path).isEmpty else { return }
        let repository = try FileGameProjectRepository(directory: paths.history)
        let project = try await repository.importContents(from: source, into: id,
            owner: .space(recordID: id), expectedRevision: expectedRevision)
        try await materializeUnattachedProject(project, paths: paths, repository: repository)
    }

    /// Also recover 429 imports that have never been mounted. Once attached,
    /// deleting every file in the IDE is a valid change and must stay deleted.
    static func materializeUnattachedProject(_ project: GameStoredProject, paths: Location,
                                              repository: FileGameProjectRepository) async throws {
        guard project.workspaceRevision == nil, !project.files.isEmpty || !project.directories.isEmpty else { return }
        let repositoryDirectory = await repository.directory
        guard project.owner == .space(recordID: project.projectID),
              repositoryDirectory.path == paths.history.standardizedFileURL.resolvingSymlinksInPath().path else {
            throw PersonalContentError.invalidProject
        }
        guard try FileManager.default.contentsOfDirectory(atPath: paths.files.path).isEmpty else { return }
        let staged = paths.files.deletingLastPathComponent().appendingPathComponent(".restore-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        _ = try await repository.export(project.projectID, owner: project.owner,
                                         expectedRevision: project.revision, to: staged)
        try Task.checkCancellation()
        // Directory-over-directory rename cannot replace a non-empty tree.
        guard rename(staged.path, paths.files.path) == 0 else { throw PersonalContentError.changedDocument }
    }

    static func read(id: UUID, directory: URL) async throws -> (paths: Location, project: GameStoredProject) {
        let paths = try await verifiedLocation(id: id, directory: directory)
        let repository = try FileGameProjectRepository(directory: paths.history)
        let project = try await repository.open(id, owner: .space(recordID: id))
        guard project.projectID == id, project.owner == .space(recordID: id) else { throw PersonalContentError.invalidProject }
        return (paths, project)
    }
}
#endif
