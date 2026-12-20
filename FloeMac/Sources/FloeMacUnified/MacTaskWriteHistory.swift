// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeTools
import Darwin

/// Only an executor constructed from a host-owned workspace can supply this
/// context. No path, run ID or workspace ID comes from a model argument.
struct MacTaskWriteHistory: Sendable {
    @TaskLocal static var current: Self?
    let store: MacProjectRecoveryStore
    let tool: String
    let operation: MacRecoveryOperation
    let conversationID: UUID
    let runID: UUID
    let callID: String

    #if FLOE_MAC_HOST_SMOKE
    static let smokeBase = FileManager.default.temporaryDirectory
        .appendingPathComponent("Floe-Recovery-Test-" + UUID().uuidString)
    #endif

    static func open(root: URL, id: UUID) throws -> MacProjectRecoveryStore {
        #if FLOE_MAC_HOST_SMOKE
        if CommandLine.arguments.contains("--unified-smoke-report") {
            return try MacProjectRecoveryStore(rootURL: root, workspaceID: id,
                storeRoot: smokeBase.appendingPathComponent(id.uuidString))
        }
        #endif
        return try MacProjectRecoveryStore(rootURL: root, workspaceID: id)
    }

    init?(root: URL, workspaceID: UUID?, tool: String, callID: String, context: ToolContext) {
        switch tool {
        case MacAgentWorkspaceTools.createFileToolName: operation = .create
        case MacAgentWorkspaceTools.writeFileToolName: operation = .write
        case MacAgentWorkspaceTools.appendFileToolName: operation = .append
        case MacAgentWorkspaceTools.replaceTextToolName: operation = .replace
        case MacAgentWorkspaceTools.applyPatchToolName: operation = .patch
        case MacAgentWorkspaceTools.createDirectoryToolName: operation = .makeDirectory
        default: return nil
        }
        guard let id = workspaceID, let conversation = context.conversationID,
              let ledger = try? Self.open(root: root, id: id) else { return nil }
        store = ledger
        conversationID = conversation
        self.tool = tool
        runID = context.runID
        self.callID = callID
    }

    private func context(_ path: String) -> MacWorkspaceWriteContext {
        .init(workspaceID: store.workspaceID, conversationID: conversationID, runID: runID, callID: callID,
              tool: tool, operation: operation, path: path)
    }

    func capture(_ path: String, bytes: Data, identity: stat) -> MacProjectRecoveryStore.PreparedWrite? {
        try? store.prepareWrite(context: context(path), beforeBytes: bytes, beforeIdentity: .init(identity),
                                beforeExists: true, beforeLinkCount: UInt16(clamping: identity.st_nlink))
    }

    func created(_ path: String, bytes: Data, identity: stat) {
        _ = try? store.recordCreated(context: context(path), afterBytes: bytes, afterIdentity: .init(identity))
    }

    func directory(_ path: String, identity: stat) {
        _ = try? store.recordDirectoryCreated(context: context(path), identity: .init(identity))
    }
}
