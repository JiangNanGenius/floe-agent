// SPDX-License-Identifier: MPL-2.0

import CryptoKit
import FloeDeviceSync
import Foundation
import Observation

/// A grant is valid on one authenticated machine only. Completed bookmarks
/// store identifiers and dates. Only pending requests retain replay bytes.
struct RemoteWorkScope: Hashable, Codable, Sendable {
    let peer: String
    let project: UUID
    let grant: UUID
}

@Observable @MainActor
final class RemoteWorkJournal {
    struct Bookmark: Codable, Equatable, Identifiable {
        let scope: RemoteWorkScope
        let id: UUID
        let started: Date
    }
    struct Pending: Codable, Equatable {
        let scope: RemoteWorkScope
        let id: UUID
        let conversation: UUID?
        let payload: Data
    }
    private struct Index: Codable, Equatable {
        var tasks: [Bookmark] = []
        var pending: [Pending] = []
    }

    private let url: URL
    private var index: Index?
    @ObservationIgnored private var directoryReads: [String: UUID] = [:]
    // In-memory only. A revoked grant cannot make an old link live again.
    private var access: [RemoteWorkScope: (files: Bool, stamp: UUID)] = [:]

    // If the atomic write failed, keep the exact old journal for cleanup.
    // Even a later listing of the same grant cannot expose it in the meantime.
    private var retired: Set<RemoteWorkScope> = []

    func stamp(_ scope: RemoteWorkScope, files: Bool) -> UUID? {
        guard !retired.contains(scope), let current = access[scope], current.files == files else { return nil }
        return current.stamp
    }

    func beginDirectory(_ peer: String) -> UUID {
        let ticket = UUID()
        directoryReads[peer] = ticket
        return ticket
    }

    func isCurrent(_ ticket: UUID, peer: String) -> Bool { directoryReads[peer] == ticket }

    // A denial can also mean the directory changed during the read. Hide
    // links now, but only a complete authoritative listing can prune tasks.
    func denyDirectory(_ ticket: UUID, peer: String) {
        guard isCurrent(ticket, peer: peer) else { return }
        directoryReads[peer] = nil
        access = access.filter { $0.key.peer != peer }
    }

    func applyDirectory(_ projects: [DeviceTaskProject], ticket: UUID, peer: String) throws {
        guard isCurrent(ticket, peer: peer) else { throw CancellationError() }
        guard projects.count <= 512, Set(projects.map(\.projectID)).count == projects.count,
              projects.allSatisfy({ (1...1024).contains($0.name.utf8.count) }) else {
            throw DeviceHistorySyncError.invalidResponse
        }
        directoryReads[peer] = nil
        var next = access.filter { $0.key.peer != peer }
        for project in projects {
            let key = RemoteWorkScope(peer: peer, project: project.projectID, grant: project.grantID)
            next[key] = (project.files, stamp(key, files: project.files) ?? UUID())
        }
        access = next
        try prune(reconciling: peer) { $0.peer == peer && next[$0] == nil }
    }

    var tasks: [Bookmark] { index?.tasks ?? [] }
    var pending: [Pending] { index?.pending ?? [] }

    init(directory: URL) {
        url = directory.appendingPathComponent("operations.json")
    }

    // Do not treat inaccessible protected data or a damaged journal as an
    // empty index. A failed preflight write must prevent sending the command.
    private func update(_ change: (inout Index) throws -> Void) throws {
        var current: Index
        if let index { current = index }
        else {
            do { current = try JSONDecoder().decode(Index.self, from: Data(contentsOf: url)) }
            catch CocoaError.fileReadNoSuchFile { current = Index() }
        }
        var next = current
        try change(&next)
        if current != next {
            var folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try folder.setResourceValues(flags)
            // Only unresolved commands need their exact bytes for a retry.
            // Remove them in the same commit that records the conversation.
            try JSONEncoder().encode(next).write(to: url, options: [.atomic, .completeFileProtection])
        }
        index = next
    }

    func begin(_ operation: Pending) throws {
        guard !retired.contains(operation.scope) else { throw Failure.invalidOperation }
        try update { index in
            guard !index.pending.contains(where: { $0.id == operation.id || $0.scope == operation.scope }),
                  operation.conversation == nil || index.tasks.contains(where: {
                      $0.scope == operation.scope && $0.id == operation.conversation
                  }) else { throw Failure.invalidOperation }
            index.pending.append(operation)
        }
        directoryReads[operation.scope.peer] = nil
    }

    func finish(_ operation: Pending, accepted: UUID?) throws {
        guard !retired.contains(operation.scope) else { throw Failure.invalidOperation }
        try update { index in
            guard index.pending.contains(operation) else { throw Failure.invalidOperation }
            if let accepted {
                if let existing = operation.conversation {
                    guard existing == accepted else { throw Failure.invalidOperation }
                } else if !index.tasks.contains(where: { $0.scope == operation.scope && $0.id == accepted }) {
                    index.tasks.insert(Bookmark(scope: operation.scope, id: accepted, started: .now), at: 0)
                }
            }
            index.pending.removeAll { $0.id == operation.id }
        }
        directoryReads[operation.scope.peer] = nil
    }

    func prune(reconciling peer: String? = nil, _ removed: (RemoteWorkScope) -> Bool) throws {
        for scope in Array(access.keys) where removed(scope) {
            access[scope] = nil
            directoryReads[scope.peer] = nil
        }
        // Only an authoritative directory for this peer can retry failed
        // removals while retaining the grant. No writes to those scopes
        // are possible until cleanup succeeds.
        var attempts = Set(retired.filter { $0.peer == peer || removed($0) })
        do {
            try update { index in
                for item in index.pending where removed(item.scope) { attempts.insert(item.scope) }
                for item in index.tasks where removed(item.scope) { attempts.insert(item.scope) }
                index.pending.removeAll { attempts.contains($0.scope) }
                index.tasks.removeAll { attempts.contains($0.scope) }
            }
            retired.subtract(attempts)
        } catch {
            retired.formUnion(attempts)
            throw error
        }
    }

    enum Failure: Error { case invalidOperation }
}

/// Uncommitted bytes stay private. Only expose the URL after the final
/// whole-file digest matches, including when resuming a partial transfer.
actor RemoteWorkDownload {
    enum Failure: Error { case invalidResult }
    private let folder: URL
    private let output: URL
    private var handle: FileHandle?
    private var expected: (size: Int, digest: String)?
    private var hash = SHA256()
    private(set) var offset = 0
    private var closed = false

    static func safePath(_ path: String) -> Bool {
        DeviceTaskProject.permitsFilePath(path) && path.rangeOfCharacter(from: .controlCharacters) == nil
    }

    init(parent: URL, path: String?) throws {
        if let path, !Self.safePath(path) { throw Failure.invalidResult }
        folder = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        output = folder.appendingPathComponent(path?.split(separator: "/").last.map(String.init) ?? "Reply.txt")
    }

    func append(at position: Int, size: Int, digest: String, bytes: Data, more: Bool) throws -> URL? {
        guard !closed, position == offset, size >= offset, bytes.count <= size - offset,
              bytes.count <= 393_216, !bytes.isEmpty || size == 0,
              more == (bytes.count < size - offset), digest.utf8.count == 64,
              expected == nil || (expected?.size == size && expected?.digest == digest)
        else { discard(); throw Failure.invalidResult }
        do {
            if expected == nil {
                expected = (size, digest)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data().write(to: output, options: [.withoutOverwriting, .completeFileProtection])
                handle = try FileHandle(forWritingTo: output)
            }
            guard let handle else { throw Failure.invalidResult }
            try handle.write(contentsOf: bytes)
            hash.update(data: bytes)
            offset += bytes.count
            if more { return nil }
            try handle.close()
            self.handle = nil
            closed = true
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
                throw Failure.invalidResult
            }
            return output
        } catch { discard(); throw error }
    }

    func discard() {
        closed = true
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: folder)
    }
}
