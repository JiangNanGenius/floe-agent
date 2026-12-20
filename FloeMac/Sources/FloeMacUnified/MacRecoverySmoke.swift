// SPDX-License-Identifier: MPL-2.0
#if FLOE_MAC_HOST_SMOKE
import Darwin
import Foundation

/// Exercises the actual OTA target's filesystem, locking and digest implementations.
enum MacRecoverySmoke {
    static func run(in base: URL) throws -> [String: Bool] {
        let project = base.appendingPathComponent("Source", isDirectory: true)
        let journal = base.appendingPathComponent("Journal", isDirectory: true)
        let copy = base.appendingPathComponent("Restored", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        let workspace = UUID(), conversation = UUID(), run = UUID()
        let store = try MacProjectRecoveryStore(rootURL: project, workspaceID: workspace, storeRoot: journal)
        let files = (0..<12).map { project.appendingPathComponent("file-\($0).txt") }
        func save(_ text: String, to file: URL) throws {
            try Data(text.utf8).write(to: file, options: .atomic)
        }
        func edit(_ file: URL, _ text: String) throws {
            var before = stat(), after = stat()
            guard lstat(file.path, &before) == 0 else { throw CocoaError(.fileReadUnknown) }
            let ticket = try store.prepareWrite(context: .init(workspaceID: workspace, conversationID: conversation,
                runID: run, callID: UUID().uuidString, tool: "workspace.writeFile", operation: .write,
                path: file.lastPathComponent), beforeBytes: Data(contentsOf: file), beforeIdentity: .init(before),
                beforeExists: true, beforeLinkCount: UInt16(before.st_nlink))
            try save(text, to: file)
            guard lstat(file.path, &after) == 0 else { throw CocoaError(.fileReadUnknown) }
            _ = try ticket.commit(afterBytes: Data(text.utf8), afterIdentity: .init(after))
        }
        func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
        for file in files { try save("Original " + file.lastPathComponent, to: file) }
        let first = try store.saveVersion(name: "Before")
        for file in files {
            try edit(file, "Intermediate")
            try edit(file, "Latest")
        }
        try save("External 1", to: files[0])
        try save("External 2", to: files[1])
        let reopened = try MacProjectRecoveryStore(rootURL: project, workspaceID: workspace, storeRoot: journal)
        let plan = try reopened.makeUndoPlan(.turn(runID: run, conversationID: conversation))
        let partial = try reopened.executeUndoPlan(plan)
        var checks = [
            "tenRestored": partial.restoredCount == 10 && files.dropFirst(2).allSatisfy { read($0) == "Original " + $0.lastPathComponent },
            "twoConflicts": partial.pendingConfirmationCount == 2 && read(files[0]) == "External 1" && read(files[1]) == "External 2"
        ]
        let next = try reopened.makeUndoPlan(.turn(runID: run, conversationID: conversation))
        try save("Edited again", to: files[0])
        let ids = Set(next.items.map(\.id))
        let reviewed = try reopened.executeUndoPlan(next, confirmedConflictIDs: ids)
        checks["checkedAtConfirmation"] = read(files[0]) == "Edited again" && reviewed.unresolvedCount == 1
        checks["confirmedIndependently"] = read(files[1]) == "Original file-1.txt"
        let second = try reopened.saveVersion(name: "After")
        let unchanged = try reopened.estimateVersion()
        checks["reused"] = unchanged.newBytes == 0 && unchanged.reusedFileCount == 12 && second.reusedBytes > 0
        checks["comparison"] = reopened.compare(first, to: second).changedItems.map(\.path) == ["file-0.txt"]
        let restored = try reopened.restoreVersion(first, to: copy)
        checks["separateCopy"] = restored.restoredFiles == 12 && read(files[0]) == "Edited again"
            && files.allSatisfy { read(copy.appendingPathComponent($0.lastPathComponent)) == "Original " + $0.lastPathComponent }
        checks["noOverwrite"] = (try? reopened.restoreVersion(second, to: copy)) == nil
        checks["rejectInsideProject"] = (try? reopened.restoreVersion(first, to: project.appendingPathComponent("child"))) == nil
        return checks
    }
}
#endif
