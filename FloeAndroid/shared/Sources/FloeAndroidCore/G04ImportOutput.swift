// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeModels
import FloePersistence
import FloeTools
import FloeWorkspace

/// Native UI and model callers share the durable receipt reader and no-clobber commit.
struct G04ImportOutput: AgentTool {
    static let name = "workspace.importOutput"
    static let toolDescription = "Copy a verified saved output from the same task to a new local workspace-relative file, keeping the original. Use the actual runID and outputID from output receipts. Never overwrite a file."
    static let parametersJSON = #"{"type":"object","properties":{"runID":{"type":"string","format":"uuid"},"outputID":{"type":"string","pattern":"^[0-9a-f]{64}$"},"path":{"type":"string","maxLength":4096}},"required":["runID","outputID","path"],"additionalProperties":false}"#
    static let riskLabels: Set<RiskLabel> = [.readsFiles, .writesFiles]
    static let isSideEffecting = true
    static let toolEffect: ToolEffect = .mutating
    let routing: G04ExternalEditRouting

    struct Arguments: Decodable, Sendable {
        let runID: UUID
        let outputID: String
        let path: String

        init(runID: UUID, outputID: String, path: String) {
            self.runID = runID
            self.outputID = outputID
            self.path = path
        }

        init(from decoder: Decoder) throws {
            let fields = try [String: String](from: decoder)
            guard fields.count == 3, let run = fields["runID"].flatMap(UUID.init(uuidString:)),
                  let output = fields["outputID"], let path = fields["path"]
            else { throw FloeError.validationFailed("Expected runID, outputID and path") }
            self.init(runID: run, outputID: output, path: path)
            try check()
        }

        func check() throws {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard outputID.utf8.count == 64,
                  outputID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  !path.isEmpty, path.utf8.count <= 4096, !path.hasPrefix("~"),
                  !path.contains("\\"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  path == path.trimmingCharacters(in: .whitespacesAndNewlines),
                  !["network", "mounts"].contains(parts.first?.lowercased() ?? ""),
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255
                      && $0.lowercased() != ".git" && !$0.lowercased().hasPrefix(".floe-") })
            else { throw FloeError.validationFailed("Choose a new local file and a valid saved output") }
        }
    }

    func validate(_ args: Arguments) throws { try args.check() }

    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try validate(args)
        try context.cancellation.throwIfCancelled()
        guard !context.temporaryReadOnly, !context.publicWebOnly, context.scope == .local,
              context.childExecution == nil, let task = context.conversationID,
              let callID = context.toolCallID, !callID.isEmpty, context.approvalGrantID != nil,
              context.allowedToolNames?.contains(Self.name) != false,
              context.frozenEffectiveCatalogNames?.contains(Self.name) != false,
              let root = context.workspaceRootURL, routing.isLive(),
              let owner = await routing.resolveOwner(task), owner.epoch == routing.epoch
        else { throw FloeError.unauthorized }
        if let origin = context.callOrigin {
            guard origin.kind == .mainRunDelegate, origin.toolName == Self.name,
                  origin.runID == context.runID, origin.callID == callID else { throw FloeError.unauthorized }
        }
        try context.authorizeWorkspacePath(args.path)
        let saved = try await Self.copy(args, owner: owner, access: routing.access,
            root: root, caller: context.runID, cancellation: context.cancellation)
        let data = try JSONSerialization.data(withJSONObject: [
            "importedPath": args.path, "sourceRunID": args.runID.uuidString, "outputID": args.outputID,
            "sha256": saved.sha256, "currentSha256": saved.currentSha256,
            "byteCount": saved.bytesWritten, "recovered": saved.recovered, "sourcePreserved": true
        ], options: [.sortedKeys])
        return ToolExecutionOutput(digesting: String(decoding: data, as: UTF8.self), exitStatus: 0)
    }

    static func copy(_ args: Arguments, owner: G04WorkspaceOwner, access: any G04WorkspaceAccessPort,
                     root: URL? = nil, caller: UUID? = nil,
                     cancellation: CancellationToken? = nil) async throws -> G04ImportCopyOutcome {
        try args.check()
        let authority = RuntimeFacadeRunOutput.shared
        guard let (domain, _) = RunDomainFacade.current(epoch: owner.epoch),
              domain.components.durable.identity == .ordinary,
              let binding = authority.currentBinding(), binding.epoch == owner.epoch,
              let token = authority.acquireLease(runID: args.runID, owner: "workspace.importOutput")
        else { throw G04DocumentError.retired }
        defer { authority.releaseLease(token) }
        let bundle = domain.components.durable
        if let caller {
            guard try await bundle.runs.run(id: caller)?.conversationID == owner.taskID
            else { throw FloeError.unauthorized }
        }
        let reader = RunOutputPersistedReader(runStore: bundle.runs, childRunStore: bundle.childRuns)
        guard case .owned(let result) = await reader.lookup(conversationID: owner.taskID,
            runID: args.runID, outputID: args.outputID), result.receipt.byteCount > 0,
              result.receipt.role == .userFile,
              case .resolved(let url) = authority.verifiedRead(result.receipt, requestingConversationID: owner.taskID)
        else { throw FloeError.validationFailed("The saved output is unavailable or changed") }
        let lease = try await access.acquire(owner: owner, intent: .fileMutation, relativePath: args.path)
        do {
            let service = lease.service
            if let root {
                guard root.standardizedFileURL.resolvingSymlinksInPath() ==
                        service.guardResolver.rootURL.standardizedFileURL.resolvingSymlinksInPath()
                else { throw G04DocumentError.ownerChanged }
            }
            guard let live = G02RuntimeComposition.shared.installedComposition, live.epoch == owner.epoch,
                  let record = try await live.cluster.workspaceStore.workspace(id: owner.workspaceID),
                  record.kind == .privateTask || C01ProjectRootLayout.isManagedProject(record)
            else { throw G04DocumentError.ownerChanged }
            let isProject = C01ProjectRootLayout.isManagedProject(record)
            let ledger = try ProjectOutputImportLedger(
                journalURL: live.cluster.identity.root.artifactStoreURL
                    .appendingPathComponent(ProjectOutputImportLedger.journalFileName),
                workspaceID: owner.workspaceID, taskID: owner.taskID, rootURL: service.guardResolver.rootURL)
            let isCancelled: @Sendable () -> Bool = {
                lease.cancellation.isCancelled || cancellation?.isCancelled == true || Task.isCancelled
            }
            @Sendable func requireLiveAuthority() throws {
                try Task.checkCancellation()
                try lease.cancellation.throwIfCancelled()
                try cancellation?.throwIfCancelled()
                guard authority.currentBinding() == binding, G02NativeRootEpoch.readback() == owner.epoch
                else { throw G04DocumentError.retired }
            }

            // Idempotent retry: a staged or confirmed binding for THIS exact
            // output+path recovers the existing file (including user edits)
            // and repairs an interrupted source-index write without recopying.
            if let prior = try ledger.lookup(path: args.path, outputID: args.outputID,
                                             digest: result.receipt.sha256, service: service,
                                             isCancelled: isCancelled) {
                try requireLiveAuthority()
                let currentSha = try ledger.currentDigest(of: prior, path: args.path,
                                                          service: service, isCancelled: isCancelled)
                try await ledger.repairOrigin(database: live.cluster.database, runID: args.runID,
                                              path: args.path, isProject: isProject)
                try requireLiveAuthority()
                let mtime = (try? service.metadata(args.path).mtime) ?? 0
                await lease.release()
                return G04ImportCopyOutcome(bytesWritten: result.receipt.byteCount,
                    sha256: result.receipt.sha256, currentSha256: currentSha,
                    mtime: mtime, recovered: true)
            }

            try WorkspaceToolEnvironment.designFreezeGate()(service.guardResolver.resolve(args.path))
            let stagedBox = G04StagedImportBox()
            let saved = try service.importUserFile(
                from: url, to: args.path, expectedSHA256: result.receipt.sha256,
                cancellation: lease.cancellation,
                recordStagedFile: { staged in
                    let binding = try ledger.stage(outputID: args.outputID, digest: result.receipt.sha256,
                                                   path: args.path, stagedFile: staged)
                    stagedBox.set(binding)
                },
                validateBeforeCommit: {
                    try requireLiveAuthority()
                    try WorkspaceToolEnvironment.designFreezeGate()(service.guardResolver.resolve(args.path))
                })
            guard let staged = stagedBox.get() else { throw G04DocumentError.invalidTransfer }
            let currentSha = try ledger.confirm(staged, path: args.path, service: service,
                                                isCancelled: isCancelled)
            try await ledger.repairOrigin(database: live.cluster.database, runID: args.runID,
                                          path: args.path, isProject: isProject)
            try requireLiveAuthority()
            await lease.release()
            return G04ImportCopyOutcome(bytesWritten: saved.bytesWritten, sha256: saved.sha256,
                                        currentSha256: currentSha, mtime: saved.mtime, recovered: false)
        } catch {
            await lease.release()
            throw error
        }
    }
}

struct G04ImportCopyOutcome: Sendable, Equatable {
    let bytesWritten: Int
    /// Immutable source snapshot digest from the sealed output receipt.
    let sha256: String
    /// Actual committed/recovered file digest (differs from `sha256` when the
    /// user edited the imported file before retrying).
    let currentSha256: String
    let mtime: Double
    let recovered: Bool
}

/// Lock-protected handoff from `importUserFile`'s synchronous `@Sendable`
/// `recordStagedFile` hook back to its caller on the same mutation lock.
private final class G04StagedImportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var binding: ProjectOutputJournal.Binding?
    func set(_ value: ProjectOutputJournal.Binding) { lock.withLock { binding = value } }
    func get() -> ProjectOutputJournal.Binding? { lock.withLock { binding } }
}
