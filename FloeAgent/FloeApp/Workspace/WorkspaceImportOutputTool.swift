// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
#if canImport(Darwin)
import Darwin
#endif
import FloeCore
import FloeAssistantKit
import FloeModels
import FloePersistence
import FloeTools
import FloeWorkspace

/// Copies a persisted, same-task user output into the task's explicit local
/// workspace. Model arguments identify evidence, never a private source path
/// or a claimed digest. The immutable source snapshot is never modified.
struct WorkspaceImportOutputTool: AgentTool {
    struct Arguments: Decodable, Sendable {
        let runID: UUID
        let outputID: String
        let path: String
        init(runID: UUID, outputID: String, path: String) {
            self.runID = runID; self.outputID = outputID; self.path = path
        }
        private struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            guard container.allKeys.allSatisfy({ ["runID", "outputID", "path"].contains($0.stringValue) }) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                    debugDescription: "Only runID, outputID and destination path are accepted"))
            }
            runID = try container.decode(UUID.self, forKey: Key(stringValue: "runID")!)
            outputID = try container.decode(String.self, forKey: Key(stringValue: "outputID")!)
            path = try container.decode(String.self, forKey: Key(stringValue: "path")!)
        }
    }
    static let name = "workspace.importOutput"
    static let toolDescription = "Copy a verified saved output file from this task into its local task workspace. Use runID and outputID from actual outputFiles receipts or chat.content.list output references, and choose a new workspace-relative path. The source snapshot is retained and an existing destination is never overwritten. Files from another task, failed or uncertain results, unverified bytes, empty files and network destinations are refused. This copies bytes only; it does not execute, install, decode or re-render media."
    static let parametersJSON = #"{"type":"object","properties":{"runID":{"type":"string","format":"uuid","description":"Source run ID from this same task's actual saved output"},"outputID":{"type":"string","pattern":"^[0-9a-f]{64}$","description":"Exact saved output identity; never a source path or digest override"},"path":{"type":"string","maxLength":4096,"description":"New workspace-relative local destination; must not already exist"}},"required":["runID","outputID","path"],"additionalProperties":false}"#
    static let riskLabels: Set<RiskLabel> = [.readsFiles, .writesFiles]
    static let isSideEffecting = true

    let conversations: any ConversationStore
    let runs: any RunStore
    /// Native test injection only. No model-facing root or receipt override.
    var artifactRoot: URL? = nil

    func validate(_ args: Arguments) throws {
        guard RunOutputFile.isValidSHA256Hex(args.outputID), args.outputID == args.outputID.lowercased(),
              !args.path.isEmpty, args.path.utf8.count <= 4096,
              !args.path.hasPrefix("/"), !args.path.hasPrefix("~"),
              !args.path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw FloeError.validationFailed("Use an actual output ID and a new relative workspace path")
        }
        let parts = args.path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty, !parts.contains(".."), parts.contains(where: { $0 != "." }),
              parts.first(where: { $0 != "." }) != "Network" else {
            throw FloeError.validationFailed("Choose a new local workspace file; network destinations are not supported")
        }
    }

    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try validate(args)
        try context.cancellation.throwIfCancelled()
        try Task.checkCancellation()
        guard context.executionToolName == Self.name,
              context.toolCallID?.isEmpty == false, context.approvalGrantID != nil,
              !context.temporaryReadOnly, !context.publicWebOnly,
              context.allowedToolNames?.contains(Self.name) != false,
              context.frozenEffectiveCatalogNames?.contains(Self.name) != false,
              case .local = context.scope,
              let taskID = context.conversationID else {
            throw FloeError.unauthorized
        }
        guard let root = context.workspaceRootURL, root.isFileURL, root.path.hasPrefix("/") else {
            throw FloeError.validationFailed("This task has no local workspace; open its workspace before importing an output")
        }
        if let child = context.childExecution, child.identity.rootTaskID != taskID {
            throw FloeError.unauthorized
        }
        if let origin = context.callOrigin {
            guard origin.runID == context.runID, origin.callID == context.toolCallID,
                  origin.toolName == Self.name else { throw FloeError.unauthorized }
            if origin.kind == .delegatedChild, origin.rootTaskID != taskID { throw FloeError.unauthorized }
        }
        try context.authorizeWorkspacePath(args.path)
        let outcome = try await WorkspaceOutputImportCore.importVerifiedOutput(
            callerRunID: context.runID, runID: args.runID, outputID: args.outputID,
            destinationPath: args.path, taskID: taskID, expectedRoot: root,
            allowedWorkspacePaths: context.allowedWorkspacePaths,
            cancellation: context.cancellation, conversations: conversations, runs: runs,
            artifactRoot: artifactRoot)
        struct Result: Encodable {
            let importedPath: String
            let sourceRunID: UUID
            let outputID: String
            let byteCount: Int
            let sha256: String
            let mimeType: String
            let sourcePreserved: Bool
        }
        let result = Result(importedPath: outcome.importedPath, sourceRunID: outcome.sourceRunID,
            outputID: outcome.outputID, byteCount: outcome.bytesWritten, sha256: outcome.sha256,
            mimeType: outcome.mimeType, sourcePreserved: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return ToolExecutionOutput(digesting: String(decoding: try encoder.encode(result), as: UTF8.self),
            exitStatus: 0, maximumSummaryCharacters: 16_384)
    }
}

struct WorkspaceOutputImportOutcome: Sendable, Equatable {
    let importedPath: String
    let sourceRunID: UUID
    let outputID: String
    let bytesWritten: Int
    let sha256: String
    let mimeType: String
}

/// Shared ownership, receipt, snapshot and streaming-import pipeline used by
/// both `workspace.importOutput` (after its runtime `ToolContext` authority
/// checks) and the native "Add to Current Project" card action. Neither entry
/// point trusts a caller-supplied path, digest or unsealed receipt.
enum ChatImportHistory {
    static func location(_ artifactRoot: URL? = nil) -> URL {
        let folder = artifactRoot ?? URL.applicationSupportDirectory.appending(path: "FloeAgent")
        return folder.appending(path: "project-imports.sqlite")
    }

    static func rootID(_ root: URL) -> String {
        FloeDigest.sha256Hex(Data(root.standardizedFileURL.resolvingSymlinksInPath().path.utf8))
    }

    static func move(root: URL, from: String, to: String?) throws {
        let url = location()
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try ProjectOutputJournal(url: url).relocated(root: rootID(root), from: from, to: to)
    }
}

enum WorkspaceOutputImportCore {
    static func importVerifiedOutput(
        callerRunID: UUID,
        runID: UUID,
        outputID: String,
        destinationPath: String,
        taskID: UUID,
        expectedRoot: URL,
        allowedWorkspacePaths: [String] = [],
        expectedReceipt: RunOutputFile? = nil,
        validateBeforeCommit: (@Sendable () throws -> Void)? = nil,
        cancellation: CancellationToken,
        conversations: any ConversationStore,
        runs: any RunStore,
        artifactRoot: URL? = nil
    ) async throws -> WorkspaceOutputImportOutcome {
        try WorkspaceImportOutputTool(conversations: conversations, runs: runs)
            .validate(.init(runID: runID, outputID: outputID, path: destinationPath))
        try cancellation.throwIfCancelled()
        try Task.checkCancellation()
        guard expectedRoot.isFileURL, expectedRoot.path.hasPrefix("/") else {
            throw FloeError.validationFailed("This task has no local workspace; open its workspace before importing an output")
        }
        let pathAuthority = ToolContext(
            runID: callerRunID, allowedWorkspacePaths: allowedWorkspacePaths, cancellation: cancellation)
        try pathAuthority.authorizeWorkspacePath(destinationPath)

        try await requireCaller(callerRunID: callerRunID, sourceRunID: runID, taskID: taskID,
                                conversations: conversations, runs: runs)
        guard let reference = ChatContentReference(kind: .output, ownerID: runID, contentID: outputID),
              case .output(let receipt, let resolvedContext) = try await ChatInlineContentResolver.resolve(
                reference, scope: .init(conversationID: taskID, isTemporary: false),
                conversations: conversations, runs: runs),
              receipt.role == .userFile, receipt.runID == runID, receipt.outputID == outputID,
              receipt.taskID == taskID,
              RunOutputReceiptGate.accepts(receipt, in: RunOutputReceiptContext(
                runID: runID, conversationID: taskID,
                callID: resolvedContext.callID, toolName: resolvedContext.toolName)),
              expectedReceipt == nil || expectedReceipt == receipt else {
            throw FloeError.unauthorized
        }
        guard receipt.byteCount > 0 else {
            throw FloeError.validationFailed("Empty output files cannot be imported yet")
        }
        guard receipt.byteCount <= RunOutputCaps.standard.perFileBytes else {
            throw FloeError.validationFailed("This output exceeds the supported copy size")
        }
        // An async lookup must not retarget this operation to current UI state.
        // Recheck durable ownership and keep the pinned root below.
        try await requireCaller(callerRunID: callerRunID, sourceRunID: runID, taskID: taskID,
                                conversations: conversations, runs: runs)
        guard try await runs.run(id: receipt.runID)?.conversationID == taskID else { throw FloeError.unauthorized }
        try cancellation.throwIfCancelled()
        try Task.checkCancellation()

        let guardResolver = WorkspacePathGuard(
            rootURL: expectedRoot,
            maxReadBytes: 10 * 1024 * 1024,
            maxWriteBytes: 4 * 1024 * 1024,
            mounts: WorkspaceMountRegistry.shared.mounts(for: expectedRoot))
        guard guardResolver.rootURL.standardizedFileURL.resolvingSymlinksInPath()
                == expectedRoot.standardizedFileURL.resolvingSymlinksInPath() else { throw FloeError.unauthorized }
        let service = WorkspaceFileService(
            guard: guardResolver, mutationGuard: WorkspaceToolEnvironment.designFreezeGate())
        let token = cancellation.derived(), snapshotRoot = artifactRoot
        let worker = Task.detached(priority: .userInitiated) {
            try token.throwIfCancelled(); try Task.checkCancellation()
            let verification = RunOutputSnapshotStore.verify(receipt, artifactRoot: snapshotRoot)
            try token.throwIfCancelled(); try Task.checkCancellation()
            guard case .verified(let source) = verification else {
                throw FloeError.validationFailed("The saved output is missing or changed; generate it again")
            }
            // Verified snapshot bytes cross the existing streaming import
            // boundary. Path/freeze/cancellation/no-overwrite checks stay there.
            let root = ChatImportHistory.rootID(expectedRoot)
            let ledger = try ProjectOutputJournal(url: ChatImportHistory.location(snapshotRoot))
            let destination = try guardResolver.resolve(destinationPath)
            let direct = guardResolver.rootURL.appendingPathComponent(destinationPath).standardizedFileURL
            guard destination.path == direct.path else { throw FloeError.unauthorized }
            try guardResolver.assertWritable(destination)
            func lookup() throws -> ProjectOutputJournal.Binding? {
                try ledger.bindings(task: taskID, root: root, output: receipt.outputID,
                                    digest: receipt.sha256).first { $0.path == destinationPath }
            }
            func verify(_ binding: ProjectOutputJournal.Binding) throws {
                guard try guardResolver.resolve(destinationPath).path == destination.path else {
                    throw FloeError.unauthorized
                }
                try ledger.confirm(binding, at: destination) {
                    try FloeDigest.sha256Hex(ofFileAt: $0, isCancelled: { token.isCancelled })
                }
            }
            if let prior = try lookup(), FileManager.default.fileExists(atPath: destination.path) {
                try validateBeforeCommit?()
                try verify(prior)
                return WriteOutcome(bytesWritten: receipt.byteCount, sha256: receipt.sha256, mtime: 0)
            }
            let imported = try service.importUserFile(from: source, to: destinationPath,
                expectedSHA256: receipt.sha256, cancellation: token,
                recordStagedFile: { staged in
                    try ledger.stage(task: taskID, root: root, output: receipt.outputID,
                                     digest: receipt.sha256, path: destinationPath, file: staged)
                }, validateBeforeCommit: validateBeforeCommit)
            guard let committed = try lookup() else { throw WorkspaceProjectImportError.failed }
            try verify(committed)
            return imported
        }
        let written = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            // Own derived token only: no parent/sibling cancellation.
            token.cancel(); worker.cancel()
        }
        return WorkspaceOutputImportOutcome(
            importedPath: destinationPath, sourceRunID: receipt.runID, outputID: receipt.outputID,
            bytesWritten: written.bytesWritten, sha256: written.sha256, mimeType: receipt.mimeType)
    }

    private static func requireCaller(callerRunID: UUID, sourceRunID: UUID, taskID: UUID,
                                      conversations: any ConversationStore, runs: any RunStore) async throws {
        guard let caller = try await runs.run(id: callerRunID), caller.conversationID == taskID,
              let source = try await runs.run(id: sourceRunID), source.conversationID == taskID,
              let conversation = try await conversations.conversation(id: taskID),
              conversation.purpose != .temporary else { throw FloeError.unauthorized }
    }
}

// MARK: - Native "Add to Current Project" import

struct WorkspaceProjectRootLease: Sendable {
    let url: URL
    let release: @Sendable () -> Void
}

struct WorkspaceProjectImportTarget: Sendable, Equatable {
    let conversationID: UUID
    let workspaceID: UUID
    let projectName: String
    let rootURL: URL
    /// Workspace-relative local subdirectory derived from the persisted
    /// inspector selection, or nil for the project root.
    let selectedSubdirectory: String?
}

enum WorkspaceProjectImportError: Error, Equatable {
    case unauthorized
    case temporaryUnavailable
    case noLocalProject
    case invalidFileName
    case invalidSubdirectory
    case destinationExists
    case snapshotUnavailable
    case emptyOrOversized
    case failed

    static func map(_ error: Error) -> WorkspaceProjectImportError {
        if error is ChatInlineContentResolutionError { return .unauthorized }
        if let typed = error as? WorkspaceProjectImportError { return typed }
        if let toolError = error as? WorkspaceToolError {
            switch toolError {
            case .alreadyExists: return .destinationExists
            case .escapesRoot, .secretFile, .invalidArguments: return .invalidSubdirectory
            default: return .failed
            }
        }
        if let floe = error as? FloeError {
            switch floe {
            case .unauthorized: return .unauthorized
            case .validationFailed(let message):
                if message.contains("Empty output") || message.contains("exceeds the supported copy size") {
                    return .emptyOrOversized
                }
                if message.contains("missing or changed") { return .snapshotUnavailable }
                return .failed
            default: return .failed
            }
        }
        return .failed
    }
}

/// Resolves the current conversation's explicit local `.project` workspace
/// (never a temporary session, `.privateTask` directory, unbound fallback or
/// host target) and imports one verified output without overwriting. The
/// security-scoped root lease is held only for the duration of each operation.
struct WorkspaceProjectOutputImporter: Sendable {
    /// Virtual/remote namespaces are not plain local project directories.
    static let reservedVirtualRoots: Set<String> = ["Network", "Mounts", "Cloud"]

    let conversations: any ConversationStore
    let runs: any RunStore
    let workspaces: any WorkspaceStore
    let acquireRoot: @Sendable (WorkspaceRecord, UUID) async throws -> WorkspaceProjectRootLease
    var artifactRoot: URL? = nil

    @MainActor
    init(environment: AppEnvironment, workspaceCenter: WorkspaceCenter, artifactRoot: URL? = nil) {
        self.init(
            conversations: environment.conversationStore,
            runs: environment.runStore,
            workspaces: SQLiteWorkspaceStore(database: environment.database),
            acquireRoot: { record, ownerID in
                let lease = try await workspaceCenter.acquireDocumentRootOnly(
                    record, ownerConversationID: ownerID)
                return WorkspaceProjectRootLease(url: lease.url, release: lease.release)
            },
            artifactRoot: artifactRoot)
    }

    init(conversations: any ConversationStore, runs: any RunStore, workspaces: any WorkspaceStore,
         acquireRoot: @escaping @Sendable (WorkspaceRecord, UUID) async throws -> WorkspaceProjectRootLease,
         artifactRoot: URL? = nil) {
        self.conversations = conversations
        self.runs = runs
        self.workspaces = workspaces
        self.acquireRoot = acquireRoot
        self.artifactRoot = artifactRoot
    }

    func resolveTarget(taskID: UUID, activeConversationID: UUID?) async throws -> WorkspaceProjectImportTarget {
        guard let activeConversationID, activeConversationID == taskID else {
            throw WorkspaceProjectImportError.unauthorized
        }
        guard let conversation = try await conversations.conversation(id: taskID) else {
            throw WorkspaceProjectImportError.unauthorized
        }
        guard conversation.purpose != .temporary else {
            throw WorkspaceProjectImportError.temporaryUnavailable
        }
        guard let record = try await ownedWorkspaceRecord(conversationID: taskID) else {
            throw WorkspaceProjectImportError.noLocalProject
        }
        try validateLocalProject(record)
        let lease = try await acquireRoot(record, taskID)
        defer { lease.release() }
        try validateRootDirectory(lease.url)
        try await requireSameProject(record, taskID: taskID)
        return WorkspaceProjectImportTarget(
            conversationID: taskID, workspaceID: record.id, projectName: record.name,
            rootURL: lease.url, selectedSubdirectory: Self.selectedSubdirectory(for: record, root: lease.url))
    }

    /// Maps the persisted inspector selection to a real local subdirectory:
    /// a selected directory itself, or the parent of a selected regular file.
    /// Symlinks, escapes, secrets and virtual/remote roots are never offered.
    static func selectedSubdirectory(for record: WorkspaceRecord, root: URL) -> String? {
        guard let raw = record.inspectorState.selectedRelativePath, !raw.isEmpty else { return nil }
        let guarder = WorkspacePathGuard(rootURL: root)
        let canonicalRoot = guarder.rootURL
        func checkedDirectory(_ candidate: String) -> String? {
            guard isSafeRelativeDirectory(candidate),
                  let resolved = try? guarder.resolve(candidate),
                  resolved.path.hasPrefix(canonicalRoot.path + "/"),
                  !guarder.isSecretPath(resolved),
                  hasNoSymlinkComponents(candidate, root: canonicalRoot),
                  let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { return nil }
            return candidate
        }
        if checkedDirectory(raw) != nil { return raw }
        guard let resolved = try? guarder.resolve(raw),
              resolved.path.hasPrefix(canonicalRoot.path + "/"),
              !guarder.isSecretPath(resolved),
              hasNoSymlinkComponents(raw, root: canonicalRoot),
              let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        let parent = (raw as NSString).deletingLastPathComponent
        return checkedDirectory(parent)
    }

    /// Validates the single filename and optional local subdirectory, returning
    /// the normalized workspace-relative destination path.
    static func validateDestination(fileName: String, subdirectory: String, root: URL) throws -> String {
        let guarder = WorkspacePathGuard(rootURL: root)
        guard RunOutputFile.isValidDisplayName(fileName),
              !guarder.isSecretPath(guarder.rootURL.appendingPathComponent(fileName)) else {
            throw WorkspaceProjectImportError.invalidFileName
        }
        let composed: String
        if subdirectory.isEmpty {
            composed = fileName
        } else {
            guard isSafeRelativeDirectory(subdirectory),
                  subdirectory.utf8.count + fileName.utf8.count + 1 <= 4096,
                  !guarder.isSecretPath(guarder.rootURL.appendingPathComponent(subdirectory)) else {
                throw WorkspaceProjectImportError.invalidSubdirectory
            }
            composed = subdirectory + "/" + fileName
        }
        let resolved: URL
        do {
            resolved = try guarder.resolve(composed)
        } catch let error as WorkspaceToolError {
            switch error {
            case .secretFile: throw WorkspaceProjectImportError.invalidFileName
            default: throw WorkspaceProjectImportError.invalidSubdirectory
            }
        } catch {
            throw WorkspaceProjectImportError.invalidSubdirectory
        }
        let canonicalRoot = guarder.rootURL
        guard resolved.path.hasPrefix(canonicalRoot.path + "/") else {
            throw WorkspaceProjectImportError.invalidSubdirectory
        }
        guard hasNoSymlinkComponents(composed, root: canonicalRoot) else {
            throw WorkspaceProjectImportError.invalidSubdirectory
        }
        return composed
    }

    func destinationExists(fileName: String, subdirectory: String, target: WorkspaceProjectImportTarget) -> Bool {
        guard let path = try? Self.validateDestination(
            fileName: fileName, subdirectory: subdirectory, root: target.rootURL),
              let url = try? WorkspacePathGuard(rootURL: target.rootURL).resolve(path) else { return true }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Convenience prefill only; `importUserFile` still enforces atomic
    /// no-overwrite at commit even if a file appears after this check.
    func suggestedFileName(for receipt: RunOutputFile, subdirectory: String,
                           target: WorkspaceProjectImportTarget) -> String {
        let initial = RunOutputFile.isValidDisplayName(receipt.displayName) ? receipt.displayName : "output"
        guard destinationExists(fileName: initial, subdirectory: subdirectory, target: target) else { return initial }
        let ext = (initial as NSString).pathExtension
        let stem = (initial as NSString).deletingPathExtension
        func candidate(_ index: Int) -> String {
            let suffix = ext.isEmpty ? "-\(index)" : "-\(index).\(ext)"
            let budget = max(1, RunOutputFile.maximumDisplayNameUTF8Bytes - suffix.utf8.count)
            var prefix = stem
            while prefix.utf8.count > budget { prefix.removeLast() }
            return prefix + suffix
        }
        for index in 2...999 where !destinationExists(
            fileName: candidate(index), subdirectory: subdirectory, target: target) {
            return candidate(index)
        }
        let suffix = ext.isEmpty ? "-\(UUID().uuidString.prefix(8))" : "-\(UUID().uuidString.prefix(8)).\(ext)"
        let budget = max(1, RunOutputFile.maximumDisplayNameUTF8Bytes - suffix.utf8.count)
        var prefix = stem
        while prefix.utf8.count > budget { prefix.removeLast() }
        return prefix + suffix
    }

    /// The ledger only suggests a destination. Reacquire live ownership and
    /// reject links, virtual mounts, missing files and unconfirmed replacements.
    func previousImport(receipt: RunOutputFile, context: RunOutputReceiptContext,
                        target: WorkspaceProjectImportTarget, activeConversationID: UUID?) async throws -> String? {
        guard activeConversationID == target.conversationID, context.conversationID == target.conversationID,
              RunOutputReceiptGate.accepts(receipt, in: context),
              let record = try await ownedWorkspaceRecord(conversationID: target.conversationID),
              record.id == target.workspaceID else { throw WorkspaceProjectImportError.unauthorized }
        try validateLocalProject(record)
        let lease = try await acquireRoot(record, target.conversationID)
        defer { lease.release() }
        let root = ChatImportHistory.rootID(lease.url)
        guard root == ChatImportHistory.rootID(target.rootURL) else { throw WorkspaceProjectImportError.unauthorized }
        let url = ChatImportHistory.location(artifactRoot)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let ledger = try ProjectOutputJournal(url: url)
        for binding in try ledger.bindings(task: target.conversationID, root: root,
                                           output: receipt.outputID, digest: receipt.sha256) {
            let path = binding.path as NSString
            guard let relative = try? Self.validateDestination(fileName: path.lastPathComponent,
                subdirectory: path.deletingLastPathComponent, root: lease.url), relative == binding.path else { continue }
            let file = try WorkspacePathGuard(rootURL: lease.url).resolve(relative)
            guard (try? ProjectOutputJournal.identity(file)) != nil else { continue }
            if !binding.completed {
                try ledger.confirm(binding, at: file) { try FloeDigest.sha256Hex(ofFileAt: $0) }
            }
            try await requireSameProject(record, taskID: target.conversationID)
            return relative
        }
        return nil
    }

    func importOutput(receipt: RunOutputFile, context: RunOutputReceiptContext,
                      fileName: String, subdirectory: String,
                      target: WorkspaceProjectImportTarget, activeConversationID: UUID?,
                      cancellation: CancellationToken = CancellationToken()) async throws -> WorkspaceOutputImportOutcome {
        do {
            guard let activeConversationID, activeConversationID == target.conversationID,
                  receipt.taskID == target.conversationID, context.conversationID == target.conversationID,
                  RunOutputReceiptGate.accepts(receipt, in: context) else {
                throw WorkspaceProjectImportError.unauthorized
            }
            let path = try Self.validateDestination(
                fileName: fileName, subdirectory: subdirectory, root: target.rootURL)
            guard let record = try await ownedWorkspaceRecord(conversationID: target.conversationID),
                  record.id == target.workspaceID else { throw WorkspaceProjectImportError.unauthorized }
            try validateLocalProject(record)
            let lease = try await acquireRoot(record, target.conversationID)
            defer { lease.release() }
            guard lease.url.standardizedFileURL.resolvingSymlinksInPath()
                    == target.rootURL.standardizedFileURL.resolvingSymlinksInPath() else {
                throw WorkspaceProjectImportError.unauthorized
            }
            guard try Self.validateDestination(
                fileName: fileName, subdirectory: subdirectory, root: lease.url) == path else {
                throw WorkspaceProjectImportError.unauthorized
            }
            try await requireSameProject(record, taskID: target.conversationID)
            let outcome = try await WorkspaceOutputImportCore.importVerifiedOutput(
                callerRunID: receipt.runID, runID: receipt.runID, outputID: receipt.outputID,
                destinationPath: path, taskID: target.conversationID, expectedRoot: lease.url,
                expectedReceipt: receipt,
                validateBeforeCommit: { try cancellation.throwIfCancelled() },
                cancellation: cancellation, conversations: conversations, runs: runs,
                artifactRoot: artifactRoot)
            NotificationCenter.default.post(name: .floeWorkspaceFilesDidSync, object: target.workspaceID)
            return outcome
        } catch is CancellationError {
            throw CancellationError()
        } catch FloeError.cancelled {
            throw CancellationError()
        } catch {
            throw WorkspaceProjectImportError.map(error)
        }
    }

    private func validateLocalProject(_ record: WorkspaceRecord) throws {
        guard record.kind == .project, record.activeTarget == .local else {
            throw WorkspaceProjectImportError.noLocalProject
        }
    }

    private func validateRootDirectory(_ root: URL) throws {
        guard root.isFileURL, root.path.hasPrefix("/") else { throw WorkspaceProjectImportError.noLocalProject }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw WorkspaceProjectImportError.noLocalProject }
    }

    private func ownedWorkspaceRecord(conversationID: UUID) async throws -> WorkspaceRecord? {
        guard let id = try await workspaces.workspaceID(conversationID: conversationID) else { return nil }
        return try await workspaces.workspace(id: id)
    }

    private func requireSameProject(_ record: WorkspaceRecord, taskID: UUID) async throws {
        guard let current = try await ownedWorkspaceRecord(conversationID: taskID),
              current.id == record.id, current.kind == .project, current.activeTarget == .local,
              current.rootBookmark == record.rootBookmark,
              current.internalRelativePath == record.internalRelativePath else {
            throw WorkspaceProjectImportError.unauthorized
        }
    }

    private static func isSafeRelativeDirectory(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 4096,
              !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let first = parts.first, !reservedVirtualRoots.contains(where: { $0.caseInsensitiveCompare(String(first)) == .orderedSame }) else { return false }
        return parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
    }

    /// Lexical `lstat` walk matching `WorkspaceFileService.importUserFile`:
    /// refuses any symlink ancestor inside the project, even one that resolves
    /// back inside the same root.
    private static func hasNoSymlinkComponents(_ relativePath: String, root: URL) -> Bool {
        var cursor = root
        for component in relativePath.split(separator: "/", omittingEmptySubsequences: true) {
            cursor.appendPathComponent(String(component))
            var info = stat()
            if lstat(cursor.path, &info) == 0 {
                if (info.st_mode & S_IFMT) == S_IFLNK { return false }
            } else if errno != ENOENT {
                return false
            }
        }
        return true
    }
}

func registerWorkspaceImportOutputTool(conversations: any ConversationStore, runs: any RunStore,
                                       registry: ToolRunnerRegistry = .shared) {
    ToolCatalog.register(WorkspaceImportOutputTool.self)
    registry.register(WorkspaceImportOutputTool(conversations: conversations, runs: runs))
}
#endif
