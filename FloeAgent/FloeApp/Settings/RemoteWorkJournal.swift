// SPDX-License-Identifier: MPL-2.0

import CryptoKit
import FloeDeviceSync
import Foundation

/// A grant is valid on one authenticated machine only. Completed bookmarks
/// store identifiers and dates. Only pending requests retain replay bytes.
struct RemoteWorkScope: Hashable, Codable, Sendable {
    let peer: String
    let project: UUID
    let grant: UUID
}

@MainActor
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
        try update { index in
            guard !index.pending.contains(where: { $0.id == operation.id || $0.scope == operation.scope }),
                  operation.conversation == nil || index.tasks.contains(where: {
                      $0.scope == operation.scope && $0.id == operation.conversation
                  }) else { throw Failure.invalidOperation }
            index.pending.append(operation)
        }
    }

    func finish(_ operation: Pending, accepted: UUID?) throws {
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
    }

    func prune(_ removed: (RemoteWorkScope) -> Bool) throws {
        try update { index in
            index.pending.removeAll { removed($0.scope) }
            index.tasks.removeAll { removed($0.scope) }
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
