// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeAndroidWorkspaceTools
import FloeCore
import FloeTools
import FloeWorkspace

/// Local display only. An observed commit is never a grant or evidence of a
/// subsequent transfer. In particular an idle session does not claim success.
final class G04LiveActivity: @unchecked Sendable {
    static let shared = G04LiveActivity()
    private let lock = NSLock()
    private struct Pass {
        var epoch: UInt64
        var time: Int64 = 0
        var conflicts: [String] = []
        var waiting: [String] = []
        var pending = false
        var activeSession: String?
    }
    private var passes: [UUID: Pass] = [:]

    func record(_ binding: WorkspaceGrantBinding, session: String, operation: String, reply: [String: Any]) {
        guard ["exportBegin", "exportCommit", "importBegin", "importCommit"].contains(operation) else { return }
        lock.lock(); defer { lock.unlock() }
        let id = binding.workspaceID
        var pass = passes[id] ?? Pass(epoch: binding.rootEpoch)
        if pass.epoch != binding.rootEpoch { pass = Pass(epoch: binding.rootEpoch) }
        pass.activeSession = session
        if operation == "exportCommit" {
            pass.conflicts = Array(((reply["conflicts"] as? [[String: Any]]) ?? []).compactMap { $0["path"] as? String }.prefix(64))
            pass.waiting = Array(((reply["waiting"] as? [String]) ?? []).prefix(64))
        }
        // An empty delta is complete. The guest sends no commit in this case.
        let emptyPull = operation == "importBegin" && (reply["entries"] as? [Any])?.isEmpty == true
        pass.pending = (operation.hasSuffix("Begin") && !emptyPull) || (reply["result"] as? String == "aborted")
        if !pass.pending && (!emptyPull || pass.time == 0) {
            pass.time = Int64(Date().timeIntervalSince1970 * 1000)
        }
        if passes.count >= 128, passes[id] == nil, let oldest = passes.min(by: { $0.value.time < $1.value.time }) {
            passes.removeValue(forKey: oldest.key)
        }
        passes[id] = pass
    }

    /// An old session finishing must not mark a replacement session idle.
    func closed(session: String) {
        lock.lock(); defer { lock.unlock() }
        for id in Array(passes.keys) where passes[id]?.activeSession == session {
            passes[id]?.activeSession = nil
            passes[id]?.pending = false
        }
    }

    func snapshot(_ owner: G04WorkspaceOwner, trash: [String: Any]) -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        var pass = passes[owner.workspaceID] ?? Pass(epoch: owner.epoch)
        if pass.epoch != owner.epoch { pass = Pass(epoch: owner.epoch) }
        let state = !pass.conflicts.isEmpty ? "conflict" : pass.pending || !pass.waiting.isEmpty ? "waiting" :
            pass.activeSession == nil || pass.time == 0 ? "idle" : "synced"
        return ["state": state, "conflicts": pass.conflicts, "waiting": pass.waiting,
                "trashBytes": trash["totalBytes"] ?? 0, "trashCount": (trash["items"] as? [Any])?.count ?? 0,
                "lastSyncAtMs": pass.time]
    }
}

enum G04WorkspaceTrash {
    static func preserve(_ relative: String, service: WorkspaceFileService, owner: G04WorkspaceOwner,
                         storageRoot: String, cancellation: CancellationToken) throws {
        let resolver = service.guardResolver
        let root = resolver.rootURL
        let trash = WorkspaceTrashStore(workspaceRoot: root.path, workspaceID: owner.workspaceID, storageRoot: storageRoot)
        let dirty = G04WorkspaceDraftIndex.shared.paths(for: owner.workspaceID)
        guard !dirty.contains(where: { $0 == relative || $0.hasPrefix(relative + "/") })
        else { throw G04DocumentError.dirtyDocument }
        try cancellation.throwIfCancelled()
        let file = try resolver.resolve(relative)
        guard file.path == root.appendingPathComponent(relative).path else { throw G04DocumentError.invalidTransfer }
        let info = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
        guard info.isSymbolicLink != true, info.isDirectory == true || info.isRegularFile == true else {
            throw G04DocumentError.invalidTransfer
        }
        _ = try trash.preserveBeforeDelete(relativePath: relative,
            kind: info.isDirectory == true ? .directory : .file, source: "user")
        try cancellation.throwIfCancelled()
    }
}
