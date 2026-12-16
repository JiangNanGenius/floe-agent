// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
@testable import FloeApp

@Suite("Portable work asset streaming", .serialized)
struct Studio19ArchiveTests {
    private typealias Asset = PortableWorkArchive.Asset

    private struct Fixture {
        let root: URL
        let candidate: URL
        let target: URL
        let header: PortableWorkArchive.Header
        let source: PersonalPreviewFile
        let hash: String

        init() throws {
            let location = try PortableWorkArchive.staging()
            root = location
            candidate = location.appendingPathComponent("Candidate.floework")
            target = location.appendingPathComponent("Published.floework")
            header = .init(schema: 1, kind: .video, sourceID: UUID(), contentID: UUID(), title: "Review")
            try FileManager.default.createDirectory(at: location.appendingPathComponent("Content/Assets/Proxy"),
                                                    withIntermediateDirectories: true)
            try Data("metadata".utf8).write(to: location.appendingPathComponent("Content/Media.json"))
            let url = location.appendingPathComponent("Source.bin")
            // A non-aligned tail exercises the ZIP provider's final short read.
            var bytes = Data(repeating: 0x53, count: 1 << 20)
            bytes.append(contentsOf: "project tail".utf8)
            try bytes.write(to: url)
            let file = try PersonalPreviewFile(root: location, url: url, maximumBytes: 2 << 20)
            source = file
            hash = try file.sha256()
        }

        func asset(_ path: String = "Assets/Proxy/sample.mp4", sha256: String? = nil) -> Asset {
            .init(path: path, source: source, sha256: sha256 ?? hash)
        }

        func pack(_ assets: [Asset]) throws {
            try PortableWorkArchive.pack(header, folder: root, target: candidate, assets: assets)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func completeArchiveNeedsNeitherStagedCopyNorSource() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let asset = f.asset()
        try f.pack([asset])
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("Content/" + asset.path).path))
        try FileManager.default.removeItem(at: f.source.url)
        let revision = try PortableWorkArchive.publish(f.candidate, to: f.target, expected: "7", current: "7")
        #expect(revision == "7")
        let extracted = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: extracted) }
        let header = try PortableWorkArchive.unpack(f.target, to: extracted)
        #expect(header.sourceID == f.header.sourceID && header.contentID == f.header.contentID)
        let file = try PersonalPreviewFile(root: extracted, url: extracted.appendingPathComponent("Content/" + asset.path),
                                           maximumBytes: 2 << 20)
        #expect(try file.sha256() == f.hash)
        #expect(try Data(contentsOf: extracted.appendingPathComponent("Content/Media.json")) == Data("metadata".utf8))
    }

    @Test func changedRevisionCannotPublishOrOverwrite() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.pack([f.asset()])
        #expect(throws: PersonalContentError.changedDocument) {
            try PortableWorkArchive.publish(f.candidate, to: f.target, expected: "7", current: "8")
        }
        #expect(!FileManager.default.fileExists(atPath: f.target.path))
        let previous = Data("external change".utf8)
        try previous.write(to: f.target)
        #expect(throws: (any Error).self) {
            try PortableWorkArchive.publish(f.candidate, to: f.target, expected: "7", current: "7")
        }
        #expect(try Data(contentsOf: f.target) == previous)
    }

    @Test func replacingSourceEvenWithIdenticalBytesInvalidatesSnapshot() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let bytes = try Data(contentsOf: f.source.url)
        try bytes.write(to: f.source.url, options: .atomic)
        #expect(throws: PersonalContentError.changedDocument) { try f.pack([f.asset()]) }
    }

    @Test func badDigestIsRejected() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        #expect(throws: PersonalContentError.changedDocument) {
            try f.pack([f.asset(sha256: String(repeating: "0", count: 64))])
        }
    }

    @Test func symlinkInSourcePathCannotReuseAValidatedFile() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let folder = f.root.appendingPathComponent("Original")
        let moved = f.root.appendingPathComponent("Moved")
        let file = folder.appendingPathComponent("Source.bin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: f.source.url, to: file)
        let source = try PersonalPreviewFile(root: f.root, url: file, maximumBytes: 2 << 20)
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
        #expect(throws: PersonalContentError.changedDocument) {
            try f.pack([Asset(path: "Assets/sample.mp4", source: source, sha256: f.hash)])
        }
    }

    @Test(arguments: ["../source", "Assets/../source", "media.JSON", "Assets/Proxy/SAMPLE.mp4"])
    func conflictingOrEscapingEntryIsRejected(_ path: String) throws {
        let f = try Fixture()
        defer { f.cleanup() }
        #expect(throws: PersonalContentError.invalidProject) { try f.pack([f.asset(), f.asset(path)]) }
    }

    @Test func sizeLimitCountsEveryPayloadBeforeStreaming() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let count = PortableWorkArchive.limit / Int(f.source.identity.size) + 1
        let assets = (0..<count).map { f.asset("Assets/\($0).mp4", sha256: "must-not-read") }
        do {
            try f.pack(assets)
            Issue.record("Aggregate size limit was not enforced")
        } catch PersonalFileActionError.tooLarge {}
    }
}
#endif
