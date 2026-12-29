// SPDX-License-Identifier: MPL-2.0
import Foundation
import CryptoKit
import UniformTypeIdentifiers
import Darwin

struct LANStoredFile: Sendable, Identifiable, Equatable {
    let url: URL
    let size: Int64
    let modified: Date
    var id: URL { url }
}

enum LANStorage {
    enum Failure: Error { case inaccessible, limit, changed, name }
    static func inbox() throws -> URL {
        let root = URL.applicationSupportDirectory.appending(path: "FloeAgent/LANInbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let properties = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard properties.isDirectory == true, properties.isSymbolicLink != true else { throw Failure.inaccessible }
        return root
    }

    /// Only completed, regular files are user-visible. Never resolve incoming links.
    static func list() throws -> [LANStoredFile] {
        let root = try inbox()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys),
                                                                 options: [.skipsHiddenFiles])
        return children.compactMap { url -> LANStoredFile? in
            guard let v = try? url.resourceValues(forKeys: keys),
                  v.isRegularFile == true, v.isSymbolicLink != true, let size = v.fileSize else { return nil }
            return LANStoredFile(url: url, size: Int64(size), modified: v.contentModificationDate ?? .distantPast)
        }.sorted { $0.modified > $1.modified }
    }

    static func staging() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "Floe-Send-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    struct Selection: Sendable {
        let url: URL
        let name: String
        init(_ url: URL, name: String? = nil) {
            self.url = url
            self.name = name ?? url.lastPathComponent
        }
    }

    static func snapshot(_ selection: Selection, into root: URL, remaining: Int64) throws -> LANOutgoing {
        let name = selection.name
        guard !name.isEmpty, !name.hasPrefix("."), !name.hasSuffix("."),
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: { $0.properties.isBidiControl }),
              name.utf8.count <= 240,
              !name.contains("/"), !name.contains("\\"), !name.contains(":"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw Failure.name }
        let access = selection.url.startAccessingSecurityScopedResource()
        defer { if access { selection.url.stopAccessingSecurityScopedResource() } }
        let fd = open(selection.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.inaccessible }
        let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? source.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              before.st_size >= 0 else { throw Failure.inaccessible }
        guard before.st_size <= remaining else { throw Failure.limit }
        let id = UUID().uuidString
        let url = root.appendingPathComponent(id)
        let target = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard target >= 0 else { throw Failure.inaccessible }
        let output = FileHandle(fileDescriptor: target, closeOnDealloc: true)
        var complete = false
        defer {
            try? output.close()
            if !complete { try? FileManager.default.removeItem(at: url) }
        }
        var sum = SHA256()
        var bytes: Int64 = 0
        while true {
            try Task.checkCancellation()
            guard let chunk = try source.read(upToCount: 256 * 1024), !chunk.isEmpty else { break }
            bytes += Int64(chunk.count)
            guard bytes <= before.st_size else { throw Failure.changed }
            try output.write(contentsOf: chunk)
            sum.update(data: chunk)
        }
        try output.close()
        var after = stat()
        guard fstat(fd, &after) == 0, bytes == before.st_size, bytes == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw Failure.changed }
        let type = UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType
        let hash = sum.finalize().map { String(format: "%02x", $0) }.joined()
        complete = true
        return LANOutgoing(file: LANFile(id: id, fileName: name, size: bytes,
                                          fileType: type ?? "application/octet-stream", sha256: hash), url: url)
    }

    static func stage(_ sources: [Selection], into directory: URL, used: Int64) throws -> [LANOutgoing] {
        var items = [LANOutgoing]()
        var remaining = LANLimits.totalBytes - used
        do {
            for item in sources {
                let copy = try snapshot(item, into: directory, remaining: remaining)
                items.append(copy)
                remaining -= copy.file.size
            }
            return items
        } catch {
            for item in items { try? FileManager.default.removeItem(at: item.url) }
            throw error
        }
    }
}
