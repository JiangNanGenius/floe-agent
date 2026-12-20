// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CryptoKit
import PDFKit
import Darwin
import ZIPFoundation
import FloeCore
import FloeModels
import FloeTools

/// Independent staging archiver and read-back verifier for Studio handoff
/// packages. The caller owns project authorization, revision fencing and UI;
/// this service only reads the supplied staging files and writes a new ZIP and
/// standalone `Report.pdf` into an empty destination directory.
@MainActor enum StudioDeliveryPackage {
    nonisolated static let manifestName = "manifest.json"
    nonisolated static let reportName = "Report.pdf"
    nonisolated static let filesDirectory = "files"
    nonisolated static let maximumManifestBytes = 2 * 1_024 * 1_024
    nonisolated static let maximumFindings = 256
    nonisolated static let maximumRepairs = 64
    nonisolated static let maximumRepairCharacters = 500
    nonisolated static let maximumTitleCharacters = 160
    nonisolated static let maximumReportPages = 200
    nonisolated static let streamBufferBytes = 256 * 1_024
    nonisolated static let archiveOverheadAllowance = 32 * 1_024 * 1_024

    // MARK: - Manifest

    nonisolated struct Manifest: Codable, Sendable, Equatable {
        static let currentSchema = 1

        struct FileEntry: Codable, Sendable, Equatable {
            let name: String
            let path: String
            let bytes: Int
            let sha256: String
        }

        struct ReportSummary: Codable, Sendable, Equatable {
            let file: String
            let bytes: Int
            let sha256: String
            let pages: Int
            let blockers: Int
            let warnings: Int
            let repairs: Int
        }

        let schema: Int
        let title: String
        let projectID: UUID
        let revision: String
        let draft: Bool
        let createdAt: Date
        let language: String
        let files: [FileEntry]
        let fileCount: Int
        let totalFileBytes: Int
        let report: ReportSummary
        let findings: [StudioDeliveryFinding]
        let repairs: [String]
    }

    // MARK: - Public entry points

    /// Builds a complete same-revision ZIP plus a standalone `Report.pdf` in
    /// `destination`. All blocking work runs off the main actor on anchored,
    /// symlink-free descriptors; partial outputs stay inside a private work
    /// folder that is removed on success, failure, cancellation or disk error.
    static func build(files: [URL], destination: URL, title: String, projectID: UUID, revision: String,
                      draft: Bool, findings: [StudioDeliveryFinding], repairs: [String]) async throws -> URL {
        let caps = RunOutputCaps.standard
        let cleanTitle = try validatedTitle(title)
        try validate(revision: revision, draft: draft, findings: findings, repairs: repairs)
        guard files.allSatisfy(\.isFileURL), !files.isEmpty else { throw PersonalContentError.invalidProject }
        guard files.count <= caps.perRunFiles else { throw PersonalFileActionError.tooLarge }
        guard destination.isFileURL else { throw PersonalContentError.invalidProject }
        let copy = ReportCopy.current()
        let createdAt = Date()
        let inputs = try prepareInputs(files, caps: caps)
        let dest = try prepareDestination(destination)
        let output = destination.appendingPathComponent(archiveName(title: cleanTitle, revision: revision, draft: draft))
        try Task.checkCancellation()

        return try await personalPreviewOffMain {
            do {
                return try buildOnDisk(inputs: inputs, destination: dest, output: output, title: cleanTitle,
                                       projectID: projectID, revision: revision, draft: draft,
                                       findings: findings, repairs: repairs, copy: copy, createdAt: createdAt, caps: caps)
            } catch {
                throw normalizedWriteError(error)
            }
        }
    }

    /// Independently reopens a delivery ZIP from disk, audits its central and
    /// local headers, checks every member against `manifest.json` (CRC-32,
    /// size and SHA-256), and reopens the embedded `Report.pdf` through
    /// `PDFKitGate` to confirm it matches the recorded revision and status.
    static func verify(_ archive: URL) async throws -> Void {
        _ = try await inspectManifest(archive)
    }

    /// Performs the same full structural, digest and PDF read-back audit as
    /// `verify(_:)` and returns the verified manifest so callers can
    /// cross-check it against an external delivery receipt.
    static func inspectManifest(_ archive: URL) async throws -> Manifest {
        guard archive.isFileURL else { throw PersonalContentError.invalidProject }
        try Task.checkCancellation()
        let manifest = try await personalPreviewOffMain {
            do {
                return try verifyOnDisk(archive)
            } catch {
                throw normalizedReadError(error)
            }
        }
        try Task.checkCancellation()
        return manifest
    }

    // MARK: - Input and destination validation

    nonisolated private struct PreparedInput: Sendable {
        let name: String
        let source: PersonalPreviewFile
    }

    nonisolated private static func validatedTitle(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= maximumTitleCharacters, value.utf8.count <= 600,
              value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw PersonalContentError.invalidProject
        }
        return value
    }

    nonisolated private static func isValidRevision(_ revision: String) -> Bool {
        revision.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
    }

    nonisolated private static func isValidDigest(_ digest: String) -> Bool {
        RunOutputFile.isValidSHA256Hex(digest)
    }

    nonisolated private static func isReservedName(_ name: String) -> Bool {
        let key = name.precomposedStringWithCanonicalMapping.lowercased()
        return key == manifestName || key == reportName.lowercased()
    }

    nonisolated private static func isValidMemberName(_ name: String) -> Bool {
        RunOutputFile.isValidDisplayName(name) && !name.contains(":")
            && !isReservedName(name)
    }

    nonisolated private static func validate(revision: String, draft: Bool,
                                             findings: [StudioDeliveryFinding], repairs: [String]) throws {
        guard isValidRevision(revision), findings.count <= maximumFindings, repairs.count <= maximumRepairs,
              draft || !findings.contains(where: { $0.severity == .blocker }) else {
            throw PersonalContentError.invalidProject
        }
        for finding in findings {
            guard !finding.code.isEmpty, finding.code.utf8.count <= 128,
                  !finding.area.isEmpty, finding.area.utf8.count <= 64,
                  finding.zh.count <= 320, finding.en.count <= 320,
                  finding.zh.rangeOfCharacter(from: .controlCharacters) == nil,
                  finding.en.rangeOfCharacter(from: .controlCharacters) == nil,
                  finding.code.rangeOfCharacter(from: .controlCharacters) == nil,
                  finding.area.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw PersonalContentError.invalidProject
            }
        }
        for repair in repairs {
            guard !repair.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  repair.count <= maximumRepairCharacters,
                  repair.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw PersonalContentError.invalidProject
            }
        }
    }

    nonisolated private static func prepareInputs(_ files: [URL], caps: RunOutputCaps) throws -> [PreparedInput] {
        var names = Set<String>()
        var total: Int64 = 0
        var result: [PreparedInput] = []
        result.reserveCapacity(files.count)
        for url in files {
            try Task.checkCancellation()
            guard url.isFileURL else { throw PersonalContentError.invalidProject }
            let name = url.lastPathComponent
            let canonical = name.precomposedStringWithCanonicalMapping.lowercased()
            guard isValidMemberName(name), names.insert(canonical).inserted else {
                throw PersonalContentError.invalidProject
            }
            let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            let resolved = parent.appendingPathComponent(name)
            guard url.standardizedFileURL.resolvingSymlinksInPath() == resolved else {
                throw PersonalContentError.invalidProject
            }
            let source = try PersonalPreviewFile(root: parent, url: resolved, maximumBytes: caps.perFileBytes)
            let size = source.identity.size
            guard size > 0, size <= Int64(caps.perRunBytes) - total else { throw PersonalFileActionError.tooLarge }
            total += size
            result.append(PreparedInput(name: name, source: source))
        }
        return result
    }

    nonisolated private static func prepareDestination(_ destination: URL) throws -> URL {
        let manager = FileManager.default
        let resolved = destination.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: resolved.path, isDirectory: &isDirectory) {
            let values = try resolved.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard isDirectory.boolValue, values.isDirectory == true, values.isSymbolicLink != true,
                  try manager.contentsOfDirectory(atPath: resolved.path).isEmpty else {
                throw PersonalContentError.invalidProject
            }
        } else {
            try manager.createDirectory(at: resolved, withIntermediateDirectories: true)
        }
        guard resolved.resolvingSymlinksInPath() == resolved else { throw PersonalContentError.invalidProject }
        return resolved
    }

    nonisolated private static func archiveName(title: String, revision: String, draft: Bool) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        var cleaned = String(String.UnicodeScalarView(title.unicodeScalars.map { allowed.contains($0) ? $0 : "-" }))
        while cleaned.contains("--") { cleaned = cleaned.replacingOccurrences(of: "--", with: "-") }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-. "))
        if cleaned.isEmpty { cleaned = "Delivery" }
        while cleaned.utf8.count > 120 { cleaned.removeLast() }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-. "))
        if cleaned.isEmpty { cleaned = "Delivery" }
        return (draft ? "Draft-" : "") + "\(cleaned)-\(revision.prefix(8)).zip"
    }

    // MARK: - Build on background worker

    nonisolated private static func buildOnDisk(inputs: [PreparedInput], destination: URL, output: URL,
                                                title: String, projectID: UUID, revision: String, draft: Bool,
                                                findings: [StudioDeliveryFinding], repairs: [String],
                                                copy: ReportCopy, createdAt: Date,
                                                caps: RunOutputCaps) throws -> URL {
        let manager = FileManager.default
        guard !inputs.contains(where: { $0.source.url.path.hasPrefix(destination.path + "/") }) else {
            throw PersonalContentError.invalidProject
        }
        let totalInputBytes = inputs.reduce(Int64(0)) { $0 + $1.source.identity.size }
        let required = UInt64(clamping: totalInputBytes) + 24 * 1_024 * 1_024
        if let values = try? destination.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let available = values.volumeAvailableCapacityForImportantUsage, available >= 0,
           UInt64(available) < required {
            throw PersonalContentError.storageUnavailable
        }

        let work = destination.appendingPathComponent(".package-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: work) }

        let totalFileBytes = inputs.reduce(Int64(0)) { $0 + $1.source.identity.size }
        var entries: [Manifest.FileEntry] = []
        entries.reserveCapacity(inputs.count)
        for input in inputs {
            try Task.checkCancellation()
            let digest = try input.source.sha256()
            entries.append(.init(name: input.name, path: filesDirectory + "/" + input.name,
                                 bytes: Int(input.source.identity.size), sha256: digest))
        }

        let pdfURL = work.appendingPathComponent(reportName)
        try renderReport(to: pdfURL, title: title, projectID: projectID, revision: revision, draft: draft,
                         findings: findings, repairs: repairs, files: entries, copy: copy, createdAt: createdAt)
        try Task.checkCancellation()
        let pdfInspection = try inspectPDF(at: pdfURL, expectedRevision: revision, projectID: projectID,
                                           draft: draft, language: copy.language)
        let pdfSource = try PersonalPreviewFile(root: work, url: pdfURL, maximumBytes: caps.perFileBytes)
        let pdfHash = try pdfSource.sha256()
        let pdfSize = Int(pdfSource.identity.size)
        guard totalFileBytes + Int64(pdfSize) <= caps.perRunBytes else { throw PersonalFileActionError.tooLarge }
        let blockers = findings.filter { $0.severity == .blocker }.count
        let manifest = Manifest(
            schema: Manifest.currentSchema, title: title, projectID: projectID, revision: revision,
            draft: draft, createdAt: createdAt, language: copy.language, files: entries,
            fileCount: entries.count, totalFileBytes: Int(totalFileBytes),
            report: .init(file: reportName, bytes: pdfSize, sha256: pdfHash, pages: pdfInspection,
                          blockers: blockers, warnings: findings.count - blockers, repairs: repairs.count),
            findings: findings, repairs: repairs
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(manifest)
        guard manifestData.count <= maximumManifestBytes else { throw PersonalFileActionError.tooLarge }
        try validate(manifest: manifest, caps: caps)
        let manifestURL = work.appendingPathComponent(manifestName)
        try manifestData.write(to: manifestURL, options: .withoutOverwriting)

        let stagedZIP = work.appendingPathComponent(output.lastPathComponent)
        try writeArchive(at: stagedZIP, manifestURL: manifestURL, pdfURL: pdfURL, inputs: inputs)
        // Independently read back the staged archive before publishing either file.
        try verifyOnDisk(stagedZIP)
        try Task.checkCancellation()

        let finalPDF = destination.appendingPathComponent(reportName)
        guard !manager.fileExists(atPath: finalPDF.path), !manager.fileExists(atPath: output.path) else {
            throw PersonalContentError.invalidProject
        }
        try manager.moveItem(at: pdfURL, to: finalPDF)
        do {
            try manager.moveItem(at: stagedZIP, to: output)
        } catch {
            try? manager.removeItem(at: finalPDF)
            throw error
        }
        let publishedPDF = try PersonalPreviewFile(root: destination, url: finalPDF, maximumBytes: caps.perFileBytes)
        guard publishedPDF.identity.size == Int64(pdfSize), try publishedPDF.sha256() == pdfHash else {
            try? manager.removeItem(at: output)
            try? manager.removeItem(at: finalPDF)
            throw PersonalContentError.changedDocument
        }
        try Task.checkCancellation()
        return output
    }

    nonisolated private static func writeArchive(at url: URL, manifestURL: URL, pdfURL: URL,
                                                 inputs: [PreparedInput]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        let buffer = streamBufferBytes
        try archive.addEntry(with: manifestName, fileURL: manifestURL, compressionMethod: .none, bufferSize: buffer)
        try archive.addEntry(with: reportName, fileURL: pdfURL, compressionMethod: .none, bufferSize: buffer)
        for input in inputs {
            try Task.checkCancellation()
            try append(input: input, to: archive, bufferSize: buffer)
        }
    }

    /// Streams one anchored input descriptor into the ZIP without a second
    /// staging copy, re-checking file identity and cancellation on each chunk.
    nonisolated private static func append(input: PreparedInput, to archive: Archive, bufferSize: Int) throws {
        try input.source.validate()
        let root = Darwin.open(input.source.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw PersonalContentError.changedDocument }
        defer { Darwin.close(root) }
        let fd = openat(root, input.source.relativePath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw PersonalContentError.changedDocument }
        defer { Darwin.close(fd) }
        func checkIdentity() throws {
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  PersonalPreviewFile.Identity(info) == input.source.identity else {
                throw PersonalContentError.changedDocument
            }
        }
        try checkIdentity()
        let length = input.source.identity.size
        var consumed: Int64 = 0
        do {
            try archive.addEntry(with: filesDirectory + "/" + input.name,
                                 type: .file, uncompressedSize: length,
                                 compressionMethod: .none, bufferSize: bufferSize) { offset, count in
                try Task.checkCancellation()
                guard offset == consumed, count > 0, count <= length - consumed else {
                    throw PersonalContentError.invalidProject
                }
                var chunk = Data(count: count)
                try chunk.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    var read = 0
                    while read < count {
                        try Task.checkCancellation()
                        let n = Darwin.read(fd, raw.baseAddress?.advanced(by: read), count - read)
                        if n < 0, errno == EINTR { continue }
                        guard n > 0 else { throw PersonalContentError.changedDocument }
                        read += n
                    }
                }
                consumed += Int64(count)
                return chunk
            }
        } catch Archive.ArchiveError.cancelledOperation {
            throw CancellationError()
        }
        try checkIdentity()
        try input.source.validate()
        guard consumed == length else { throw PersonalContentError.changedDocument }
    }

    // MARK: - Independent verification

    nonisolated private struct MemberAudit: Sendable {
        let path: String
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let compressionMethod: UInt16
        let localHeaderOffset: UInt64
        let dataOffset: UInt64
        let usesDataDescriptor: Bool
    }

    @discardableResult
    nonisolated private static func verifyOnDisk(_ archiveURL: URL) throws -> Manifest {
        try Task.checkCancellation()
        let caps = RunOutputCaps.standard
        let parent = archiveURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let resolved = parent.appendingPathComponent(archiveURL.lastPathComponent)
        guard archiveURL.standardizedFileURL.resolvingSymlinksInPath() == resolved else {
            throw PersonalContentError.invalidProject
        }
        let maximumArchiveBytes = caps.perRunBytes + archiveOverheadAllowance
        let source = try PersonalPreviewFile(root: parent, url: resolved, maximumBytes: maximumArchiveBytes)
        let root = Darwin.open(source.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw PersonalContentError.invalidProject }
        defer { Darwin.close(root) }
        let fd = openat(root, source.relativePath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw PersonalContentError.invalidProject }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              PersonalPreviewFile.Identity(info) == source.identity else {
            throw PersonalContentError.changedDocument
        }
        let fileSize = UInt64(info.st_size)
        let audits = try auditStructure(fd: fd, fileSize: fileSize, caps: caps)

        let archive = try Archive(url: resolved, accessMode: .read)
        var index = 0
        for entry in archive {
            try Task.checkCancellation()
            guard index < audits.count else { throw PersonalContentError.invalidProject }
            let expected = audits[index]
            guard entry.type == .file, entry.path == expected.path,
                  entry.uncompressedSize == expected.uncompressedSize,
                  entry.compressedSize == expected.compressedSize,
                  entry.checksum == expected.crc32 else {
                throw PersonalContentError.invalidProject
            }
            index += 1
        }
        // ZIPFoundation's iterator stops early on unreadable/encrypted records;
        // requiring an exact count match rejects truncated central directories.
        guard index == audits.count else { throw PersonalContentError.invalidProject }
        let byPath = Dictionary(uniqueKeysWithValues: audits.map { ($0.path, $0) })

        let manifestEntry = try requireMember(manifestName, in: archive, audits: byPath)
        guard manifestEntry.uncompressedSize <= UInt64(maximumManifestBytes) else {
            throw PersonalContentError.invalidProject
        }
        let manifestData = try extractData(manifestEntry, from: archive, limit: maximumManifestBytes)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(Manifest.self, from: manifestData)
        try validate(manifest: manifest, caps: caps)
        let expectedPaths = Set([manifestName, reportName] + manifest.files.map(\.path))
        guard Set(byPath.keys) == expectedPaths, audits.count == manifest.files.count + 2 else {
            throw PersonalContentError.invalidProject
        }

        let scratch = try FloeScratch.makeDirectory(purpose: "delivery-verify")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let pdfURL = scratch.appendingPathComponent(reportName)
        let pdfAudit = try requireMember(reportName, in: archive, audits: byPath)
        guard pdfAudit.uncompressedSize == UInt64(manifest.report.bytes) else {
            throw PersonalContentError.invalidProject
        }
        let pdfDigest = try extractToFile(pdfAudit, from: archive, destination: pdfURL,
                                          expectedBytes: manifest.report.bytes)
        guard pdfDigest == manifest.report.sha256 else { throw PersonalContentError.invalidProject }

        for file in manifest.files {
            try Task.checkCancellation()
            let entry = try requireMember(file.path, in: archive, audits: byPath)
            guard entry.uncompressedSize == UInt64(file.bytes) else { throw PersonalContentError.invalidProject }
            let digest = try extractDigest(entry, from: archive, limit: file.bytes)
            guard digest == file.sha256 else { throw PersonalContentError.invalidProject }
        }
        let actualPages = try inspectPDF(at: pdfURL, expectedRevision: manifest.revision, projectID: manifest.projectID,
                                         draft: manifest.draft, language: manifest.language)
        guard actualPages == manifest.report.pages else { throw PersonalContentError.invalidProject }
        try source.validate()
        try Task.checkCancellation()
        return manifest
    }

    nonisolated private static func requireMember(_ path: String, in archive: Archive,
                                                  audits: [String: MemberAudit]) throws -> Entry {
        guard audits[path] != nil, let entry = archive[path], entry.type == .file else {
            throw PersonalContentError.invalidProject
        }
        return entry
    }

    nonisolated private static func extractData(_ entry: Entry, from archive: Archive, limit: Int) throws -> Data {
        var data = Data()
        data.reserveCapacity(Int(entry.uncompressedSize))
        let crc = try archive.extract(entry, bufferSize: 64 * 1_024) { chunk in
            try Task.checkCancellation()
            guard data.count + chunk.count <= limit, data.count + chunk.count <= entry.uncompressedSize else {
                throw PersonalContentError.invalidProject
            }
            data.append(chunk)
        }
        guard data.count == Int(entry.uncompressedSize), crc == entry.checksum else {
            throw PersonalContentError.invalidProject
        }
        return data
    }

    nonisolated private static func extractDigest(_ entry: Entry, from archive: Archive, limit: Int) throws -> String {
        var hasher = SHA256()
        var count = 0
        let crc = try archive.extract(entry, bufferSize: 64 * 1_024) { chunk in
            try Task.checkCancellation()
            count += chunk.count
            guard count <= limit, count <= entry.uncompressedSize else { throw PersonalContentError.invalidProject }
            hasher.update(data: chunk)
        }
        guard count == Int(entry.uncompressedSize), crc == entry.checksum else {
            throw PersonalContentError.invalidProject
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func extractToFile(_ entry: Entry, from archive: Archive,
                                                  destination: URL, expectedBytes: Int) throws -> String {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw PersonalContentError.storageUnavailable
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        var hasher = SHA256()
        var count = 0
        let crc = try archive.extract(entry, bufferSize: 64 * 1_024) { chunk in
            try Task.checkCancellation()
            count += chunk.count
            guard count <= expectedBytes, count <= entry.uncompressedSize else {
                throw PersonalContentError.invalidProject
            }
            hasher.update(data: chunk)
            try handle.write(contentsOf: chunk)
        }
        try handle.synchronize()
        guard count == expectedBytes, crc == entry.checksum else { throw PersonalContentError.invalidProject }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - ZIP structure audit

    nonisolated private static func readExact(_ fd: Int32, offset: UInt64, count: Int) throws -> Data {
        guard count >= 0, offset <= UInt64(Int64.max), count <= Int(Int64.max) - Int(offset) else {
            throw PersonalContentError.invalidProject
        }
        var data = Data(count: count)
        if count == 0 { return data }
        try data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            var done = 0
            while done < count {
                try Task.checkCancellation()
                let n = Darwin.pread(fd, raw.baseAddress?.advanced(by: done), count - done, off_t(offset) + off_t(done))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw PersonalContentError.invalidProject }
                done += n
            }
        }
        return data
    }

    nonisolated private static func u16(_ data: Data, _ offset: Int) -> UInt16 {
        data.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
    }

    nonisolated private static func u32(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    nonisolated private static func u64(_ data: Data, _ offset: Int) -> UInt64 {
        data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }

    /// Validates EOCD/ZIP64 bounds, central-directory records and local file
    /// headers before any entry is inflated, blocking zip-slip, symlink,
    /// duplicate-name, overlapping-range and local/central spoofing attacks.
    nonisolated private static func auditStructure(fd: Int32, fileSize: UInt64,
                                                   caps: RunOutputCaps) throws -> [MemberAudit] {
        guard fileSize >= 22 else { throw PersonalContentError.invalidProject }
        let tailCount = Int(min(fileSize, 65_579))
        let tailOffset = fileSize - UInt64(tailCount)
        let tail = try readExact(fd, offset: tailOffset, count: tailCount)
        var eocdIndex: Int?
        var cursor = tailCount - 22
        while cursor >= 0 {
            if u32(tail, cursor) == 0x06054b50, tailCount - (cursor + 22) == Int(u16(tail, cursor + 20)) {
                eocdIndex = cursor
                break
            }
            cursor -= 1
        }
        guard let eocd = eocdIndex else { throw PersonalContentError.invalidProject }
        let eocdOffset = tailOffset + UInt64(eocd)
        guard u16(tail, eocd + 4) == 0, u16(tail, eocd + 6) == 0,
              u16(tail, eocd + 8) == u16(tail, eocd + 10) else { throw PersonalContentError.invalidProject }
        var entryCount = UInt64(u16(tail, eocd + 10))
        var cdSize = UInt64(u32(tail, eocd + 12))
        var cdOffset = UInt64(u32(tail, eocd + 16))
        var cdEnd = eocdOffset

        if eocdOffset >= 20 {
            let locator = try readExact(fd, offset: eocdOffset - 20, count: 20)
            if u32(locator, 0) == 0x07064b50 {
                let locatorOffset = eocdOffset - 20
                guard u32(locator, 4) == 0, u32(locator, 16) == 1, locatorOffset >= 56 else {
                    throw PersonalContentError.invalidProject
                }
                let zip64Offset = u64(locator, 8)
                guard zip64Offset <= locatorOffset - 56, locatorOffset - zip64Offset == 56 else {
                    throw PersonalContentError.invalidProject
                }
                let record = try readExact(fd, offset: zip64Offset, count: 56)
                let recordSize = u64(record, 4)
                let available = locatorOffset - zip64Offset - 12
                guard u32(record, 0) == 0x06064b50, recordSize >= 44, recordSize == available,
                      u32(record, 16) == 0, u32(record, 20) == 0,
                      u64(record, 24) == u64(record, 32) else { throw PersonalContentError.invalidProject }
                entryCount = u64(record, 32)
                cdSize = u64(record, 40)
                cdOffset = u64(record, 48)
                cdEnd = zip64Offset
                if u16(tail, eocd + 10) != 0xFFFF, UInt64(u16(tail, eocd + 10)) != entryCount {
                    throw PersonalContentError.invalidProject
                }
                if u32(tail, eocd + 12) != 0xFFFF_FFFF, UInt64(u32(tail, eocd + 12)) != cdSize {
                    throw PersonalContentError.invalidProject
                }
                if u32(tail, eocd + 16) != 0xFFFF_FFFF, UInt64(u32(tail, eocd + 16)) != cdOffset {
                    throw PersonalContentError.invalidProject
                }
            }
        }
        let maxEntries = UInt64(caps.perRunFiles + 2)
        guard entryCount >= 3, entryCount <= maxEntries,
              cdSize > 0, cdSize <= UInt64(maximumManifestBytes),
              cdOffset < cdEnd, cdSize == cdEnd - cdOffset, cdEnd <= fileSize else {
            throw PersonalContentError.invalidProject
        }

        let directory = try readExact(fd, offset: cdOffset, count: Int(cdSize))
        var audits: [MemberAudit] = []
        audits.reserveCapacity(Int(entryCount))
        var seen = Set<String>()
        var position = 0
        var totalUncompressed: UInt64 = 0
        for _ in 0..<entryCount {
            try Task.checkCancellation()
            guard position + 46 <= directory.count, u32(directory, position) == 0x02014b50 else {
                throw PersonalContentError.invalidProject
            }
            let flags = u16(directory, position + 8)
            let method = u16(directory, position + 10)
            let crc = u32(directory, position + 16)
            let comp32 = u32(directory, position + 20)
            let uncomp32 = u32(directory, position + 24)
            let nameLength = Int(u16(directory, position + 28))
            let extraLength = Int(u16(directory, position + 30))
            let commentLength = Int(u16(directory, position + 32))
            let diskStart = u16(directory, position + 34)
            let externalAttributes = u32(directory, position + 38)
            let local32 = u32(directory, position + 42)
            let end = position + 46 + nameLength + extraLength + commentLength
            guard nameLength > 0, end <= directory.count, (flags & 0x0041) == 0,
                  method == 0 || method == 8, diskStart == 0 || diskStart == 0xFFFF else {
                throw PersonalContentError.invalidProject
            }
            let nameBytes = directory.subdata(in: (position + 46)..<(position + 46 + nameLength))
            guard let path = String(data: nameBytes, encoding: .utf8) else {
                throw PersonalContentError.invalidProject
            }
            try validateEntryPath(path)
            let unixMode = (externalAttributes >> 16) & 0o170000
            guard unixMode != 0o120000, unixMode != 0o040000 else { throw PersonalContentError.invalidProject }
            let canonical = path.precomposedStringWithCanonicalMapping.lowercased()
            guard seen.insert(canonical).inserted else { throw PersonalContentError.invalidProject }

            let extra = directory.subdata(in: (position + 46 + nameLength)..<(position + 46 + nameLength + extraLength))
            let zip64 = try zip64Values(extra: extra, needsUncomp: uncomp32 == .max,
                                        needsComp: comp32 == .max, needsOffset: local32 == .max,
                                        needsDisk: diskStart == 0xFFFF)
            let uncompressed = zip64.uncomp ?? UInt64(uncomp32)
            let compressed = zip64.comp ?? UInt64(comp32)
            let localOffset = zip64.offset ?? UInt64(local32)
            if let disk = zip64.disk, disk != 0 { throw PersonalContentError.invalidProject }
            guard uncompressed > 0, uncompressed <= UInt64(caps.perFileBytes),
                  compressed <= UInt64(caps.perRunBytes + archiveOverheadAllowance),
                  method != 0 || compressed == uncompressed,
                  uncompressed <= UInt64(caps.perRunBytes) - totalUncompressed else {
                throw PersonalFileActionError.tooLarge
            }
            totalUncompressed += uncompressed

            guard cdOffset >= 30, localOffset <= cdOffset - 30 else { throw PersonalContentError.invalidProject }
            let local = try readExact(fd, offset: localOffset, count: 30)
            guard u32(local, 0) == 0x04034b50, u16(local, 6) == flags, u16(local, 8) == method,
                  Int(u16(local, 26)) == nameLength else { throw PersonalContentError.invalidProject }
            let headerLength = UInt64(30 + nameLength) + UInt64(u16(local, 28))
            guard headerLength <= cdOffset - localOffset else { throw PersonalContentError.invalidProject }
            let dataOffset = localOffset + headerLength
            guard compressed <= cdOffset - dataOffset else { throw PersonalContentError.invalidProject }
            let localName = try readExact(fd, offset: localOffset + 30, count: nameLength)
            guard localName == nameBytes else { throw PersonalContentError.invalidProject }
            let usesDescriptor = (flags & 0x0008) != 0
            if !usesDescriptor {
                guard u32(local, 14) == crc, u32(local, 18) == comp32, u32(local, 22) == uncomp32 else {
                    throw PersonalContentError.invalidProject
                }
            }
            audits.append(.init(path: path, crc32: crc, compressedSize: compressed, uncompressedSize: uncompressed,
                                compressionMethod: method, localHeaderOffset: localOffset,
                                dataOffset: dataOffset, usesDataDescriptor: usesDescriptor))
            position = end
        }
        guard position == directory.count else { throw PersonalContentError.invalidProject }

        let ordered = audits.sorted { $0.localHeaderOffset < $1.localHeaderOffset }
        var expectedOffset: UInt64 = 0
        for member in ordered {
            guard member.localHeaderOffset == expectedOffset else { throw PersonalContentError.invalidProject }
            let payloadEnd = member.dataOffset + member.compressedSize
            if member.usesDataDescriptor {
                let gap = ordered.drop { $0.localHeaderOffset < member.localHeaderOffset }.dropFirst().first?.localHeaderOffset ?? cdOffset
                guard gap >= payloadEnd, gap - payloadEnd <= 24 else { throw PersonalContentError.invalidProject }
                expectedOffset = gap
            } else {
                expectedOffset = payloadEnd
            }
        }
        guard expectedOffset == cdOffset else { throw PersonalContentError.invalidProject }
        return audits
    }

    nonisolated private static func validateEntryPath(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.hasPrefix("/"), !path.hasSuffix("/"), path.utf8.count <= 1_024,
              path.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\:"))) == nil,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }) else {
            throw PersonalContentError.invalidProject
        }
        if components.count == 1 {
            guard path == manifestName || path == reportName else { throw PersonalContentError.invalidProject }
        } else {
            guard components.count == 2, components[0] == filesDirectory, isValidMemberName(components[1]) else {
                throw PersonalContentError.invalidProject
            }
        }
    }

    nonisolated private static func zip64Values(extra: Data, needsUncomp: Bool, needsComp: Bool,
                                                needsOffset: Bool, needsDisk: Bool) throws
        -> (uncomp: UInt64?, comp: UInt64?, offset: UInt64?, disk: UInt32?) {
        var cursor = 0
        while cursor + 4 <= extra.count {
            let tag = u16(extra, cursor)
            let size = Int(u16(extra, cursor + 2))
            cursor += 4
            guard cursor + size <= extra.count else { throw PersonalContentError.invalidProject }
            if tag == 0x0001 {
                let field = extra.subdata(in: cursor..<(cursor + size))
                var offset = 0
                func take64(_ needed: Bool) throws -> UInt64? {
                    guard needed else { return nil }
                    guard offset + 8 <= field.count else { throw PersonalContentError.invalidProject }
                    defer { offset += 8 }
                    return u64(field, offset)
                }
                let uncomp = try take64(needsUncomp)
                let comp = try take64(needsComp)
                let local = try take64(needsOffset)
                var disk: UInt32?
                if needsDisk {
                    guard offset + 4 <= field.count else { throw PersonalContentError.invalidProject }
                    disk = u32(field, offset)
                }
                return (uncomp, comp, local, disk)
            }
            cursor += size
        }
        if needsUncomp || needsComp || needsOffset || needsDisk { throw PersonalContentError.invalidProject }
        return (nil, nil, nil, nil)
    }

    // MARK: - Manifest validation

    nonisolated private static func validate(manifest: Manifest, caps: RunOutputCaps) throws {
        _ = try validatedTitle(manifest.title)
        try validate(revision: manifest.revision, draft: manifest.draft,
                     findings: manifest.findings, repairs: manifest.repairs)
        guard manifest.schema == Manifest.currentSchema,
              manifest.language == "zh-Hans" || manifest.language == "en",
              manifest.files.count == manifest.fileCount,
              !manifest.files.isEmpty, manifest.files.count <= caps.perRunFiles else {
            throw PersonalContentError.invalidProject
        }
        var names = Set<String>()
        var paths = Set<String>()
        var total: Int64 = 0
        for file in manifest.files {
            let canonical = file.name.precomposedStringWithCanonicalMapping.lowercased()
            guard isValidMemberName(file.name), names.insert(canonical).inserted,
                  file.path == filesDirectory + "/" + file.name, paths.insert(file.path).inserted,
                  isValidDigest(file.sha256), file.bytes > 0, file.bytes <= caps.perFileBytes,
                  Int64(file.bytes) <= Int64(caps.perRunBytes) - total else {
                throw PersonalContentError.invalidProject
            }
            total += Int64(file.bytes)
        }
        let combined = Int64(manifest.totalFileBytes).addingReportingOverflow(Int64(manifest.report.bytes))
        guard total == Int64(manifest.totalFileBytes), manifest.totalFileBytes >= 0, manifest.report.bytes > 0,
              !combined.overflow, combined.partialValue <= Int64(caps.perRunBytes),
              manifest.report.file == reportName,
              manifest.report.bytes <= caps.perFileBytes, isValidDigest(manifest.report.sha256),
              manifest.report.pages > 0, manifest.report.pages <= maximumReportPages else {
            throw PersonalContentError.invalidProject
        }
        let blockers = manifest.findings.filter { $0.severity == .blocker }.count
        guard manifest.report.blockers == blockers, manifest.report.warnings == manifest.findings.count - blockers,
              manifest.report.repairs == manifest.repairs.count else {
            throw PersonalContentError.invalidProject
        }
    }

    // MARK: - PDF inspection

    @discardableResult
    nonisolated private static func inspectPDF(at url: URL, expectedRevision: String, projectID: UUID,
                                               draft: Bool, language: String) throws -> Int {
        try Task.checkCancellation()
        return try PDFKitGate.run {
            try withPDFExceptionGuard {
                guard let document = PDFDocument(url: url), !document.isLocked,
                      document.pageCount > 0, document.pageCount <= maximumReportPages else {
                    throw PersonalContentError.invalidProject
                }
                var text = ""
                for index in 0..<document.pageCount {
                    try Task.checkCancellation()
                    guard let page = document.page(at: index) else { throw PersonalContentError.invalidProject }
                    let bounds = page.bounds(for: .mediaBox)
                    guard bounds.width > 100, bounds.height > 100,
                          let pageText = page.string,
                          !pageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          text.utf8.count + pageText.utf8.count <= 1_000_000 else {
                        throw PersonalContentError.invalidProject
                    }
                    text += pageText
                }
                let compact = text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
                let normalized = String(String.UnicodeScalarView(compact)).lowercased()
                let idCompact = projectID.uuidString.lowercased()
                guard normalized.contains(expectedRevision.lowercased()), normalized.contains(idCompact) else {
                    throw PersonalContentError.invalidProject
                }
                if draft {
                    let marker = language == "zh-Hans" ? "草稿" : "draft"
                    guard normalized.contains(marker) else { throw PersonalContentError.invalidProject }
                } else {
                    let marker = language == "zh-Hans" ? "成品" : "final"
                    guard normalized.contains(marker) else { throw PersonalContentError.invalidProject }
                }
                return document.pageCount
            }
        }
    }

    // MARK: - PDF report rendering

    nonisolated private struct ReportCopy: Sendable {
        let language: String
        let reportTitle: String
        let draftBadge: String
        let finalBadge: String
        let draftNotice: String
        let finalNotice: String
        let projectLabel: String
        let projectIDLabel: String
        let revisionLabel: String
        let dateLabel: String
        let summaryLabel: String
        let filesLabel: String
        let findingsLabel: String
        let noFindings: String
        let repairsLabel: String
        let blockerLabel: String
        let warningLabel: String
        let objectLabel: String
        let integrityLabel: String
        let integrityNote: String

        static func current() -> Self {
            func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }
            return ReportCopy(
                language: FloeL10n.isChinese ? "zh-Hans" : "en",
                reportTitle: t("交付检查报告", "Delivery Review Report"),
                draftBadge: t("草稿 · 请勿用于生产", "Draft · Not for production"),
                finalBadge: t("成品", "Final"),
                draftNotice: t("此草稿包含未解决的问题，仅供查看，请勿用于生产。",
                               "This draft has unresolved issues. Review only — do not use for production."),
                finalNotice: t("交付文件已核对，与清单记录一致。",
                               "Deliverables verified against the package manifest."),
                projectLabel: t("工程", "Project"),
                projectIDLabel: t("工程 ID", "Project ID"),
                revisionLabel: t("源修订", "Source revision"),
                dateLabel: t("日期", "Date"),
                summaryLabel: t("概要", "Summary"),
                filesLabel: t("交付文件", "Deliverables"),
                findingsLabel: t("检查发现", "Review findings"),
                noFindings: t("未发现阻碍交付的问题。", "No delivery issues found."),
                repairsLabel: t("已执行修复", "Applied repairs"),
                blockerLabel: t("阻碍", "Blocker"),
                warningLabel: t("提醒", "Warning"),
                objectLabel: t("对象", "Object"),
                integrityLabel: t("完整性", "Integrity"),
                integrityNote: t("压缩包内的 manifest.json 记录了每个文件的大小与 SHA-256 摘要。",
                                 "manifest.json inside the ZIP records the size and SHA-256 digest of every file.")
            )
        }

        func message(_ finding: StudioDeliveryFinding) -> String {
            IDELanguageRunText.t(finding.zh, finding.en)
        }

        func footer(_ page: Int, _ total: Int) -> String {
            language == "zh-Hans" ? "第 \(page) 页 / 共 \(total) 页" : "Page \(page) of \(total)"
        }

        func summary(fileCount: Int, bytes: Int64, blockers: Int, warnings: Int, repairs: Int) -> String {
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            if language == "zh-Hans" {
                return "共 \(fileCount) 个文件（\(size)）· 阻碍 \(blockers) 项 · 提醒 \(warnings) 项 · 已修复 \(repairs) 项"
            }
            return "\(fileCount) files (\(size)) · \(blockers) blockers · \(warnings) warnings · \(repairs) repairs"
        }
    }

    nonisolated private static func renderReport(to url: URL, title: String, projectID: UUID, revision: String,
                                                 draft: Bool, findings: [StudioDeliveryFinding], repairs: [String],
                                                 files: [Manifest.FileEntry], copy: ReportCopy, createdAt: Date) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { throw PersonalContentError.invalidProject }
        let layout = ReportLayout(title: title, projectID: projectID, revision: revision, draft: draft,
                                  findings: findings, repairs: repairs, files: files, copy: copy, createdAt: createdAt)
        let totalPages = try layout.run(context: nil, totalPages: nil)
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextTitle as String: title,
            kCGPDFContextCreator as String: "Floe Agent",
            kCGPDFContextSubject as String: copy.reportTitle
        ]
        let renderer = UIGraphicsPDFRenderer(bounds: ReportLayout.pageRect, format: format)
        // UIGraphicsPDFDrawingActions is a non-throwing ObjC block: capture any
        // layout/cancellation failure and rethrow once writePDF returns.
        var drawingError: Error?
        try renderer.writePDF(to: url) { context in
            do {
                let drawn = try layout.run(context: context, totalPages: totalPages)
                guard drawn == totalPages else { throw PersonalContentError.invalidProject }
            } catch {
                drawingError = error
            }
        }
        if let drawingError { throw drawingError }
    }

    nonisolated private struct ReportLayout {
        static let pageRect = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
        static let marginX: CGFloat = 42
        static let bottomMargin: CGFloat = 58
        static let ink = UIColor.black
        static let muted = UIColor.darkGray
        static let blockerInk = UIColor(red: 0.72, green: 0.08, blue: 0.08, alpha: 1)
        static let warningInk = UIColor(red: 0.70, green: 0.38, blue: 0.0, alpha: 1)
        static let finalInk = UIColor(red: 0.08, green: 0.46, blue: 0.20, alpha: 1)

        let title: String
        let projectID: UUID
        let revision: String
        let draft: Bool
        let findings: [StudioDeliveryFinding]
        let repairs: [String]
        let files: [Manifest.FileEntry]
        let copy: ReportCopy
        let createdAt: Date

        var contentWidth: CGFloat { Self.pageRect.width - 2 * Self.marginX }
        var contentTop: CGFloat { draft ? 54 : 40 }

        func run(context: UIGraphicsPDFRendererContext?, totalPages: Int?) throws -> Int {
            let draw = context != nil
            var page = 1
            var y = contentTop
            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: copy.language)
            dateFormatter.dateStyle = .medium
            dateFormatter.timeStyle = .medium

            func rule() {
                if draw {
                    let lineY = y + 2
                    let path = UIBezierPath()
                    path.move(to: CGPoint(x: Self.marginX, y: lineY))
                    path.addLine(to: CGPoint(x: Self.marginX + contentWidth, y: lineY))
                    UIColor.lightGray.setStroke()
                    path.lineWidth = 0.5
                    path.stroke()
                }
                y += 13
            }

            func finishPage() {
                guard draw, let totalPages else { return }
                let lineY = Self.pageRect.height - 38
                let path = UIBezierPath()
                path.move(to: CGPoint(x: Self.marginX, y: lineY))
                path.addLine(to: CGPoint(x: Self.marginX + contentWidth, y: lineY))
                UIColor.lightGray.setStroke()
                path.lineWidth = 0.5
                path.stroke()
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 8), .foregroundColor: Self.muted
                ]
                (copy.reportTitle as NSString).draw(at: CGPoint(x: Self.marginX, y: lineY + 8), withAttributes: attributes)
                let label = copy.footer(page, totalPages) as NSString
                let size = label.size(withAttributes: attributes)
                label.draw(at: CGPoint(x: Self.marginX + contentWidth - size.width, y: lineY + 8), withAttributes: attributes)
            }

            func beginPage() throws {
                if draw {
                    try Task.checkCancellation()
                    context?.beginPage()
                    if draft {
                        let rect = CGRect(x: Self.marginX, y: 18, width: contentWidth, height: 24)
                        Self.blockerInk.withAlphaComponent(0.10).setFill()
                        UIBezierPath(roundedRect: rect, cornerRadius: 4).fill()
                        let attributes: [NSAttributedString.Key: Any] = [
                            .font: UIFont.boldSystemFont(ofSize: 10.5), .foregroundColor: Self.blockerInk
                        ]
                        let size = (copy.draftBadge as NSString).size(withAttributes: attributes)
                        (copy.draftBadge as NSString).draw(
                            at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                            withAttributes: attributes
                        )
                    }
                }
                y = contentTop
            }

            func ensure(_ height: CGFloat) throws {
                if y + height > Self.pageRect.height - Self.bottomMargin {
                    finishPage()
                    page += 1
                    try beginPage()
                }
            }

            @discardableResult
            func text(_ value: String, font: UIFont, color: UIColor = Self.ink, spacing: CGFloat = 4) -> CGFloat {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineBreakMode = .byWordWrapping
                paragraph.lineSpacing = 2
                let attributed = NSAttributedString(string: value, attributes: [
                    .font: font, .foregroundColor: color, .paragraphStyle: paragraph
                ])
                let height = ceil(attributed.boundingRect(
                    with: CGSize(width: contentWidth, height: 1_000),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
                ).height)
                if draw {
                    attributed.draw(with: CGRect(x: Self.marginX, y: y, width: contentWidth, height: height + 2),
                                    options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                }
                y += height + spacing
                return height
            }

            func badge(_ label: String, color: UIColor) {
                let font = UIFont.boldSystemFont(ofSize: 10)
                let width = min(contentWidth, ceil((label as NSString).size(withAttributes: [.font: font]).width) + 20)
                if draw {
                    let rect = CGRect(x: Self.marginX, y: y, width: width, height: 22)
                    color.withAlphaComponent(0.12).setFill()
                    UIBezierPath(roundedRect: rect, cornerRadius: 5).fill()
                    (label as NSString).draw(at: CGPoint(x: rect.minX + 10, y: rect.minY + 4),
                                             withAttributes: [.font: font, .foregroundColor: color])
                }
                y += 28
            }

            try beginPage()
            text(copy.reportTitle, font: .systemFont(ofSize: 20, weight: .bold), spacing: 8)
            badge(draft ? copy.draftBadge : copy.finalBadge, color: draft ? Self.blockerInk : Self.finalInk)
            text(title, font: .systemFont(ofSize: 15, weight: .semibold), spacing: 8)
            rule()

            let blockers = findings.filter { $0.severity == .blocker }.count
            let warnings = findings.count - blockers
            let totalBytes = files.reduce(Int64(0)) { $0 + Int64($1.bytes) }
            let metadata: [(String, String, UIFont)] = [
                (copy.projectLabel, title, .systemFont(ofSize: 10.5)),
                (copy.projectIDLabel, projectID.uuidString, .monospacedSystemFont(ofSize: 9.5, weight: .regular)),
                (copy.revisionLabel, revision, .monospacedSystemFont(ofSize: 8.5, weight: .regular)),
                (copy.dateLabel, dateFormatter.string(from: createdAt), .systemFont(ofSize: 10.5)),
                (copy.summaryLabel, copy.summary(fileCount: files.count, bytes: totalBytes,
                                                 blockers: blockers, warnings: warnings, repairs: repairs.count),
                 .systemFont(ofSize: 10.5))
            ]
            for (label, value, font) in metadata {
                let valueHeight = ceil((value as NSString).boundingRect(
                    with: CGSize(width: contentWidth, height: 1_000),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: font], context: nil
                ).height)
                try ensure(15 + valueHeight + 8)
                text(label, font: .boldSystemFont(ofSize: 10), color: Self.muted, spacing: 1)
                text(value, font: font, spacing: 6)
            }
            text(draft ? copy.draftNotice : copy.finalNotice, font: .systemFont(ofSize: 10.5),
                 color: draft ? Self.blockerInk : Self.muted, spacing: 6)
            rule()

            try ensure(48)
            text(copy.filesLabel, font: .systemFont(ofSize: 13, weight: .bold), spacing: 6)
            for file in files {
                let size = ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file)
                try ensure(54)
                text("\(file.name)  ·  \(size)", font: .systemFont(ofSize: 10.5, weight: .medium), spacing: 2)
                text("SHA-256: \(file.sha256)", font: .monospacedSystemFont(ofSize: 7.5, weight: .regular),
                     color: Self.muted, spacing: 6)
            }
            rule()

            try ensure(48)
            text("\(copy.findingsLabel) (\(findings.count))", font: .systemFont(ofSize: 13, weight: .bold), spacing: 6)
            if findings.isEmpty {
                text(copy.noFindings, font: .systemFont(ofSize: 10.5), color: Self.finalInk, spacing: 6)
            } else {
                for finding in findings {
                    let isBlocker = finding.severity == .blocker
                    let tag = isBlocker ? copy.blockerLabel : copy.warningLabel
                    let message = "\(tag) · \(copy.message(finding))"
                    let messageHeight = ceil((message as NSString).boundingRect(
                        with: CGSize(width: contentWidth, height: 1_000), options: [.usesLineFragmentOrigin, .usesFontLeading],
                        attributes: [.font: UIFont.systemFont(ofSize: 10.5)], context: nil
                    ).height)
                    try ensure(messageHeight + (finding.objectID == nil ? 14 : 30))
                    text(message, font: .systemFont(ofSize: 10.5, weight: isBlocker ? .semibold : .regular),
                         color: isBlocker ? Self.blockerInk : Self.warningInk, spacing: 2)
                    if let objectID = finding.objectID {
                        text("\(copy.objectLabel): \(objectID.uuidString)",
                             font: .monospacedSystemFont(ofSize: 8, weight: .regular), color: Self.muted, spacing: 2)
                    }
                    y += 4
                }
            }

            if !repairs.isEmpty {
                rule()
                try ensure(48)
                text("\(copy.repairsLabel) (\(repairs.count))", font: .systemFont(ofSize: 13, weight: .bold), spacing: 6)
                for (index, repair) in repairs.enumerated() {
                    let line = "\(index + 1). \(repair)"
                    let height = ceil((line as NSString).boundingRect(
                        with: CGSize(width: contentWidth, height: 1_000), options: [.usesLineFragmentOrigin, .usesFontLeading],
                        attributes: [.font: UIFont.systemFont(ofSize: 10.5)], context: nil
                    ).height)
                    try ensure(height + 8)
                    text(line, font: .systemFont(ofSize: 10.5), spacing: 4)
                }
            }

            rule()
            try ensure(64)
            text(copy.integrityLabel, font: .systemFont(ofSize: 13, weight: .bold), spacing: 6)
            text(copy.integrityNote, font: .systemFont(ofSize: 9.5), color: Self.muted, spacing: 4)
            finishPage()
            return page
        }
    }

    // MARK: - Error normalization

    nonisolated private static func normalizedReadError(_ error: Error) -> Error {
        if error is CancellationError || error is PersonalContentError || error is PersonalFileActionError {
            return error
        }
        if let preview = error as? PersonalContentPreviewError {
            switch preview {
            case .tooLarge: return PersonalFileActionError.tooLarge
            case .sourceChanged: return PersonalContentError.changedDocument
            default: return PersonalContentError.invalidProject
            }
        }
        return PersonalContentError.invalidProject
    }

    nonisolated private static func normalizedWriteError(_ error: Error) -> Error {
        if error is CancellationError || error is PersonalContentError || error is PersonalFileActionError {
            return error
        }
        if error is Archive.ArchiveError { return PersonalContentError.storageUnavailable }
        if let preview = error as? PersonalContentPreviewError {
            switch preview {
            case .tooLarge: return PersonalFileActionError.tooLarge
            case .sourceChanged: return PersonalContentError.changedDocument
            default: return PersonalContentError.invalidProject
            }
        }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            if ns.code == NSFileWriteOutOfSpaceError { return PersonalContentError.storageUnavailable }
            return PersonalContentError.invalidProject
        }
        if ns.domain == NSPOSIXErrorDomain {
            if ns.code == ENOSPC || ns.code == EIO || ns.code == EDQUOT { return PersonalContentError.storageUnavailable }
            if ns.code == ECANCELED { return CancellationError() }
            return PersonalContentError.invalidProject
        }
        return PersonalContentError.invalidProject
    }
}
#endif
