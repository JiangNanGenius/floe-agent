// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CryptoKit
import Darwin
import ZIPFoundation

/// The ZIP carries a versioned, typed exchange document. Native repositories
/// rebuild their own records. No paths from the archive become live bindings.
nonisolated enum PortableWorkArchive {
    struct Header: Sendable, Codable {
        let schema: Int
        let kind: PersonalContentKind
        let sourceID: UUID
        let contentID: UUID
        let title: String
    }

    static let limit = 2 << 30
    static let maximumEntries = 20_000

    /// A content-addressed file already on disk. Stream it directly into
    /// this self-contained ZIP without first making a second staging copy.
    struct Asset: Sendable {
        let path: String
        let source: PersonalPreviewFile
        let sha256: String

        private func validateSource() throws {
            try Task.checkCancellation()
            do { try source.validate() }
            catch { throw PersonalContentError.changedDocument }
        }

        func append(to archive: Archive) throws {
            // The authorized root can be below Apple's /var alias. Prohibit
            // links at the root and every relative component beneath it.
            try validateSource()
            let root = Darwin.open(source.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard root >= 0 else { throw PersonalContentError.changedDocument }
            defer { Darwin.close(root) }
            let fd = openat(root, source.relativePath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw PersonalContentError.changedDocument }
            defer { Darwin.close(fd) }
            func checkIdentity() throws {
                var info = stat()
                guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                      PersonalPreviewFile.Identity(info) == source.identity else { throw PersonalContentError.changedDocument }
            }
            try checkIdentity()
            let length = source.identity.size
            var hash = SHA256(), consumed: Int64 = 0
            try archive.addEntry(with: "Content/" + path, type: .file, uncompressedSize: length,
                                 compressionMethod: .none, bufferSize: 256 << 10) { offset, count in
                try Task.checkCancellation()
                guard offset == consumed, count > 0, count <= length - consumed else {
                    throw PersonalContentError.invalidProject
                }
                var chunk = Data(count: count)
                try chunk.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                    var read = 0
                    while read < count {
                        let n = Darwin.read(fd, buffer.baseAddress?.advanced(by: read), count - read)
                        if n < 0, errno == EINTR { continue }
                        guard n > 0 else { throw PersonalContentError.changedDocument }
                        read += n
                    }
                }
                consumed += Int64(count)
                hash.update(data: chunk)
                return chunk
            }
            try checkIdentity()
            try validateSource()
            guard consumed == length, hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256
            else { throw PersonalContentError.changedDocument }
        }
    }

    private static func validate(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.count <= 48, path.utf8.count < 2048,
              path.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\:"))) == nil,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }),
              path == "Project.json" || components.first == "Content" else { throw PersonalContentError.invalidProject }
    }

    static func staging() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func pack(_ header: Header, folder: URL, target: URL, assets: [Asset] = []) throws {
        guard assets.count <= maximumEntries else { throw PersonalContentError.invalidProject }
        let archive = try Archive(url: target, accessMode: .create)
        let fm = FileManager.default
        try JSONEncoder().encode(header).write(to: folder.appendingPathComponent("Project.json"), options: .withoutOverwriting)
        var total = 0, names = Set<String>(), directories = Set<String>()
        func reserve(_ relative: String) throws {
            try Task.checkCancellation()
            try validate(relative)
            guard names.count < maximumEntries, names.insert(relative.precomposedStringWithCanonicalMapping.lowercased()).inserted
            else { throw PersonalContentError.invalidProject }
        }
        func add(_ relative: String) throws {
            try reserve(relative)
            let url = folder.appendingPathComponent(relative)
            let info = try url.resourceValues(forKeys: [.isRegularFileKey,.isDirectoryKey,.isSymbolicLinkKey,.fileSizeKey])
            guard info.isSymbolicLink != true else { throw PersonalContentError.invalidProject }
            if info.isDirectory == true {
                directories.insert(relative)
                try archive.addEntry(with: relative + "/", relativeTo: folder)
                for name in try fm.contentsOfDirectory(atPath: url.path).sorted() { try add(relative + "/" + name) }
            } else {
                guard info.isRegularFile == true, let size = info.fileSize, size >= 0, size <= limit - total else {
                    throw PersonalFileActionError.tooLarge
                }
                total += size
                try archive.addEntry(with: relative, relativeTo: folder, compressionMethod: .none)
            }
        }
        try add("Project.json")
        try add("Content")
        for asset in assets {
            let relative = "Content/" + asset.path
            try reserve(relative)
            guard directories.contains((relative as NSString).deletingLastPathComponent) else {
                throw PersonalContentError.invalidProject
            }
            guard asset.source.identity.size <= limit - total else { throw PersonalFileActionError.tooLarge }
            total += Int(asset.source.identity.size)
        }
        for asset in assets { try asset.append(to: archive) }
    }

    /// Only the caller's private stage can contain an unverified candidate.
    /// Never label bytes from an earlier snapshot with a more recent revision.
    static func publish(_ candidate: URL, to target: URL, expected: String, current: String) throws -> String {
        try Task.checkCancellation()
        guard current == expected else { throw PersonalContentError.changedDocument }
        try FileManager.default.moveItem(at: candidate, to: target)
        return expected
    }

    static func unpack(_ file: URL, to folder: URL) throws -> Header {
        let archive = try Archive(url: file, accessMode: .read)
        var total = 0, names = Set<String>()
        guard try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty else { throw PersonalContentError.invalidProject }
        for entry in archive {
            try Task.checkCancellation()
            let path = entry.type == .directory && entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            try validate(path)
            guard names.count < maximumEntries, names.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted,
                  entry.type == .file || entry.type == .directory, entry.uncompressedSize <= UInt64(limit - total),
                  path != "Project.json" || (entry.type == .file && entry.uncompressedSize <= 8192)
            else { throw PersonalContentError.invalidProject }
            let target = folder.appendingPathComponent(path)
            if entry.type == .directory {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            total += Int(entry.uncompressedSize)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: target, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            var remaining = Int(entry.uncompressedSize)
            let crc = try archive.extract(entry, bufferSize: 1 << 16) { bytes in
                try Task.checkCancellation()
                guard bytes.count <= remaining else { throw PersonalContentError.invalidProject }
                try handle.write(contentsOf: bytes)
                remaining -= bytes.count
            }
            guard remaining == 0, crc == entry.checksum else { throw PersonalContentError.invalidProject }
        }
        let header = try JSONDecoder().decode(Header.self, from: Data(contentsOf: folder.appendingPathComponent("Project.json")))
        guard header.schema == 1, !header.title.isEmpty, header.title.utf8.count <= 1024,
              try folder.appendingPathComponent("Content").resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw PersonalContentError.invalidProject
        }
        return header
    }
}
#endif
