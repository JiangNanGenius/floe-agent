// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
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

    static func pack(_ header: Header, folder: URL, target: URL) throws {
        let archive = try Archive(url: target, accessMode: .create)
        let fm = FileManager.default
        try JSONEncoder().encode(header).write(to: folder.appendingPathComponent("Project.json"), options: .withoutOverwriting)
        var total = 0, count = 0
        func add(_ relative: String) throws {
            try Task.checkCancellation()
            try validate(relative)
            let url = folder.appendingPathComponent(relative)
            let info = try url.resourceValues(forKeys: [.isRegularFileKey,.isDirectoryKey,.isSymbolicLinkKey,.fileSizeKey])
            guard count < maximumEntries, info.isSymbolicLink != true else { throw PersonalContentError.invalidProject }
            count += 1
            if info.isDirectory == true {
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
