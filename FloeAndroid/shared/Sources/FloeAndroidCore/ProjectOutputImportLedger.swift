// SPDX-License-Identifier: MPL-2.0
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif
import FloeCore
import FloePersistence
import FloeTools
import FloeWorkspace

public enum ProjectOutputImportError: Error, Sendable, Equatable {
    /// A binding exists for this exact import, but the file now at its path
    /// has a different regular-file identity (it was replaced or recreated
    /// out of band). Never overwrite or adopt that file.
    case replaced
}

/// Connects `ProjectOutputJournal` to the live workspace file service and the
/// C01 recent-import source index (`android_project_output_origins`).
///
/// Crash/recovery contract:
///   1. `stage` persists the staged file's `device:inode` under the workspace
///      mutation lock immediately before the no-overwrite rename commits.
///   2. `confirm` proves the destination still names that exact inode and
///      digest, then marks the binding completed.
///   3. If the process dies or the source-index write fails after the rename
///      committed, retrying the same `(task, root, outputID, digest, path)`
///      verifies the proven inode and repairs `ProjectOutputOrigin` without
///      copying again or resetting any subsequent user edits.
///   4. Unbound same-name files, foreign tasks/outputs and untracked replaced
///      files are refused; an explicit Save a Copy chooses a new vacant path
///      and produces an independent file.
struct ProjectOutputImportLedger: Sendable {
    static let journalFileName = "project-imports.sqlite"

    let journal: ProjectOutputJournal
    let journalURL: URL
    let workspaceID: UUID
    let taskID: UUID
    let rootURL: URL
    let rootID: String

    init(journalURL: URL, workspaceID: UUID, taskID: UUID, rootURL: URL) throws {
        self.journalURL = journalURL
        self.journal = try ProjectOutputJournal(url: journalURL)
        self.workspaceID = workspaceID
        self.taskID = taskID
        self.rootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        self.rootID = ProjectOutputJournal.rootID(self.rootURL)
        ProjectOutputMutationRouter.shared.register(rootID: rootID, journalURL: journalURL, journal: journal)
    }

    static func live(workspaceID: UUID, taskID: UUID, rootURL: URL) throws -> ProjectOutputImportLedger {
        guard let live = G02RuntimeComposition.shared.installedComposition else {
            throw G04DocumentError.retired
        }
        return try ProjectOutputImportLedger(
            journalURL: live.cluster.identity.root.artifactStoreURL.appendingPathComponent(journalFileName),
            workspaceID: workspaceID, taskID: taskID, rootURL: rootURL)
    }

    static func removeWorkspace(storageRoot: RuntimeStorageRoot, workspaceID: UUID) {
        let url = storageRoot.artifactStoreURL.appendingPathComponent(journalFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? ProjectOutputJournal(url: url).remove(workspace: workspaceID)
    }

    /// Finds and verifies a prior import of this exact output at `path`.
    /// Returns nil only when no binding exists or the destination is still
    /// vacant (a stale staging row whose rename never committed is removed).
    @discardableResult
    func lookup(path: String, outputID: String, digest: String, service: WorkspaceFileService,
                isCancelled: @escaping @Sendable () -> Bool) throws -> ProjectOutputJournal.Binding? {
        guard let binding = try journal.binding(task: taskID, root: rootID, output: outputID,
                                                digest: digest, path: path) else { return nil }
        let destination = try verifiedDestination(path: path, service: service)
        var info = stat()
        if lstat(destination.path, &info) != 0 {
            if errno == ENOENT {
                try journal.remove(binding)
                return nil
            }
            throw ProjectOutputJournalError.idConflict
        }
        let liveIdentity = try ProjectOutputJournal.identity(destination)
        guard liveIdentity == binding.identity else { throw ProjectOutputImportError.replaced }
        if isCancelled() { throw CancellationError() }
        if !binding.completed {
            let actualDigest = try FloeDigest.sha256Hex(ofFileAt: destination, isCancelled: isCancelled)
            if actualDigest == binding.currentDigest {
                return try journal.confirm(binding, at: destination) { _ in actualDigest }
            } else {
                // Same staged inode edited in place before confirmation: keep
                // the user's bytes and finish recording the source lineage.
                return try journal.confirmEdited(binding, at: destination) { _ in actualDigest }
            }
        }
        return binding
    }

    /// Called inside `WorkspaceFileService.importUserFile` while the mutation
    /// lock is held and before the staged file is renamed into place.
    @discardableResult
    func stage(outputID: String, digest: String, path: String,
               stagedFile: URL) throws -> ProjectOutputJournal.Binding {
        try journal.stage(task: taskID, workspace: workspaceID, root: rootID,
                          output: outputID, digest: digest, path: path, file: stagedFile)
    }

    /// Post-commit read-back: confirms the exact staged inode at its final
    /// path and returns the live file's current SHA-256.
    @discardableResult
    func confirm(_ binding: ProjectOutputJournal.Binding, path: String, service: WorkspaceFileService,
                 isCancelled: @escaping @Sendable () -> Bool) throws -> String {
        let destination = try verifiedDestination(path: path, service: service)
        var confirmedDigest = ""
        try journal.confirm(binding, at: destination) {
            let digest = try FloeDigest.sha256Hex(ofFileAt: $0, isCancelled: isCancelled)
            confirmedDigest = digest
            return digest
        }
        return confirmedDigest
    }

    /// Current digest of an already-confirmed recovered file. In-place edits
    /// keep the inode and are reflected in `currentDigest`, never reverted.
    func currentDigest(of binding: ProjectOutputJournal.Binding, path: String,
                       service: WorkspaceFileService,
                       isCancelled: @escaping @Sendable () -> Bool) throws -> String {
        let destination = try verifiedDestination(path: path, service: service)
        let liveIdentity = try ProjectOutputJournal.identity(destination)
        guard liveIdentity == binding.identity else { throw ProjectOutputImportError.replaced }
        let digest = try FloeDigest.sha256Hex(ofFileAt: destination, isCancelled: isCancelled)
        if digest != binding.currentDigest {
            try journal.record(.wrote(path: path, identity: liveIdentity, sha256: digest,
                                      continuesExistingFile: true), root: rootID)
        }
        return digest
    }

    /// Repairs the bounded "Recently added" source index after a committed
    /// import. A revoked/rebound task inserts zero rows and is refused.
    func repairOrigin(database: DatabaseManager, runID: UUID, path: String,
                      isProject: Bool) async throws {
        guard isProject else { return }
        let recorded = try await ProjectOutputOrigin.record(
            database: database, workspaceID: workspaceID, taskID: taskID, runID: runID, path: path)
        guard recorded else { throw G04DocumentError.ownerChanged }
    }

    private func verifiedDestination(path: String, service: WorkspaceFileService) throws -> URL {
        let root = service.guardResolver.rootURL
        let destination = try service.guardResolver.resolve(path)
        try rejectRoot(destination, root: root, path: path)
        let lexical = root.appendingPathComponent(path)
        guard lexical.path == destination.path else { throw WorkspaceToolError.escapesRoot(path) }
        var cursor = lexical
        while cursor.path != root.path && cursor.path.hasPrefix(root.path + "/") {
            var info = stat()
            if lstat(cursor.path, &info) == 0 {
                guard (info.st_mode & mode_t(S_IFMT)) != mode_t(S_IFLNK) else {
                    throw WorkspaceToolError.escapesRoot(path)
                }
            } else if errno != ENOENT {
                throw WorkspaceToolError.escapesRoot(path)
            }
            cursor.deleteLastPathComponent()
        }
        return destination
    }

    private func rejectRoot(_ destination: URL, root: URL, path: String) throws {
        guard destination.path != root.path, destination.path.hasPrefix(root.path + "/") else {
            throw WorkspaceToolError.escapesRoot(path)
        }
    }
}

/// Routes `WorkspaceFileService` mutations (which may run in editor sessions
/// created outside the import call) to the matching workspace's journal.
/// Managed roots derive `<storageRoot>/Workspace/{Projects,PrivateTasks}/<id>`
/// so a cold-start move/edit/delete before the first import tap is still
/// journaled without creating empty databases for unrelated workspaces.
final class ProjectOutputMutationRouter: WorkspaceFileMutationObserver, @unchecked Sendable {
    static let shared = ProjectOutputMutationRouter()

    private let lock = NSLock()
    private var explicitRoots: [String: URL] = [:]
    private var opened: [URL: ProjectOutputJournal] = [:]
    private var installed = false

    private init() {}

    func register(rootID: String, journalURL: URL, journal: ProjectOutputJournal) {
        lock.lock()
        explicitRoots[rootID] = journalURL
        opened[journalURL] = journal
        if !installed {
            installed = true
            WorkspaceFileMutationHub.shared.register(self)
        }
        lock.unlock()
    }

    func workspaceFileService(rootURL: URL, didPerform mutation: WorkspaceFileMutation) {
        let key = ProjectOutputJournal.rootID(rootURL)
        lock.lock()
        let url = explicitRoots[key] ?? Self.managedJournalURL(forWorkspaceRoot: rootURL)
        let journal: ProjectOutputJournal?
        if let url {
            if let cached = opened[url] {
                journal = cached
            } else if let created = try? ProjectOutputJournal(url: url) {
                opened[url] = created
                explicitRoots[key] = url
                journal = created
            } else {
                journal = nil
            }
        } else {
            journal = nil
        }
        lock.unlock()
        guard let journal else { return }
        // A failed journal write fails closed on the next lookup (the live
        // inode will differ from the recorded one); file bytes are untouched.
        try? journal.record(mutation, root: key)
    }

    private static func managedJournalURL(forWorkspaceRoot rootURL: URL) -> URL? {
        let canonical = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let kindDir = canonical.deletingLastPathComponent()
        guard kindDir.lastPathComponent == "Projects" || kindDir.lastPathComponent == "PrivateTasks",
              UUID(uuidString: canonical.lastPathComponent) != nil else { return nil }
        let workspaceDir = kindDir.deletingLastPathComponent()
        guard workspaceDir.lastPathComponent == "Workspace" else { return nil }
        let candidate = workspaceDir.deletingLastPathComponent()
            .appendingPathComponent("FloeAgent", isDirectory: true)
            .appendingPathComponent(ProjectOutputImportLedger.journalFileName)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }
}
