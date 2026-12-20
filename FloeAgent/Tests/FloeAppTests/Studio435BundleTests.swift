// SPDX-License-Identifier: MPL-2.0
//
// Target membership: add `Tests/FloeAppTests/Studio435BundleTests.swift` to
// the explicit FloeAppTests source list in `FloeAgent/project.yml` (Main-owned),
// alongside `FloeApp/Space/StudioDeliveryPackage.swift` in the FloeAgent target.
#if canImport(UIKit)
import Foundation
import CryptoKit
import PDFKit
import Darwin
import Testing
import ZIPFoundation
import FloeCore
import FloeTools
@testable import FloeApp

@MainActor @Suite("Studio delivery package", .serialized)
struct Studio435BundleTests {
    private struct HarnessFailure: Error, CustomStringConvertible {
        let description: String
    }

    private func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func writeFile(_ url: URL, _ data: Data) throws {
        try makeDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: .withoutOverwriting)
    }

    private func makeSparseFile(_ url: URL, bytes: Int) throws {
        try makeDirectory(url.deletingLastPathComponent())
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw HarnessFailure(description: "Cannot create sparse fixture") }
        defer { Darwin.close(fd) }
        guard ftruncate(fd, off_t(bytes)) == 0 else { throw HarnessFailure(description: "Cannot size sparse fixture") }
    }

    private func revision(_ seed: String) -> String {
        SHA256.hash(data: Data(seed.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func directoryNames(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    private func readManifest(_ zip: URL) throws -> StudioDeliveryPackage.Manifest {
        let archive = try Archive(url: zip, accessMode: .read)
        let entry = try #require(archive["manifest.json"])
        var data = Data()
        _ = try archive.extract(entry, bufferSize: 64 * 1_024) { data.append($0) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(StudioDeliveryPackage.Manifest.self, from: data)
    }

    private func centralDirectoryRange(in zip: URL) throws -> (offset: UInt64, size: UInt64) {
        let handle = try FileHandle(forReadingFrom: zip)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        try handle.seek(toOffset: length - 22)
        let eocdData = try handle.read(upToCount: 22)
        let eocd = try #require(eocdData)
        let size = eocd.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) }
        let offset = eocd.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self) }
        return (UInt64(offset), UInt64(size))
    }

    private func entryOffsets(_ entry: Entry, in zip: URL) throws -> (local: UInt64, data: UInt64) {
        let mirror = Mirror(reflecting: entry)
        let cds = try #require(mirror.descendant("centralDirectoryStructure"))
        let rawOffset = try #require(Mirror(reflecting: cds).descendant("relativeOffsetOfLocalHeader") as? UInt32)
        let local = UInt64(rawOffset)
        let handle = try FileHandle(forReadingFrom: zip)
        defer { try? handle.close() }
        try handle.seek(toOffset: local)
        let headerData = try handle.read(upToCount: 30)
        let header = try #require(headerData)
        let nameLength = UInt64(header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 26, as: UInt16.self) })
        let extraLength = UInt64(header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: UInt16.self) })
        return (local, local + 30 + nameLength + extraLength)
    }

    private func rebuildArchive(from source: URL, to target: URL,
                                transform: (inout [(String, Data)]) throws -> Void) throws {
        let archive = try Archive(url: source, accessMode: .read)
        var items: [(String, Data)] = []
        for entry in archive {
            var data = Data()
            _ = try archive.extract(entry, bufferSize: 64 * 1_024) { data.append($0) }
            items.append((entry.path, data))
        }
        try transform(&items)
        let output = try Archive(url: target, accessMode: .create)
        for (path, data) in items {
            try output.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count),
                                compressionMethod: .none, bufferSize: 16 * 1_024) { position, size in
                data.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
    }

    @Test(.timeLimit(.minutes(2))) func finalPackageRoundTripAndStandaloneReadback() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: FloeL10n.defaultsKey)
        FloeL10n.setPreference(rawValue: FloeL10n.preferenceEn, standardDefaults: defaults, suiteDefaults: nil)
        defer { FloeL10n.setPreference(rawValue: previous, standardDefaults: defaults, suiteDefaults: nil) }
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let inputs = root.appendingPathComponent("inputs", isDirectory: true)
        let destination = root.appendingPathComponent("package", isDirectory: true)
        try makeDirectory(destination)

        let gcode = Data(("G28\n; plate\n" + String(repeating: "G1 X10 Y20 E0.5\n", count: 5_000)).utf8)
        let summary = Data(#"{"plates":1,"status":"current"}"#.utf8)
        var binary = Data(count: 1_024 * 1_024 + 517)
        for index in binary.indices { binary[index] = UInt8((index * 17) & 0xFF) }
        let first = inputs.appendingPathComponent("Plate-1.gcode")
        let second = inputs.appendingPathComponent("Plates.json")
        let third = inputs.appendingPathComponent("底座.step")
        try writeFile(first, gcode)
        try writeFile(second, summary)
        try writeFile(third, binary)

        let projectID = UUID()
        let sourceRevision = revision("final-round-trip")
        let zip = try await StudioDeliveryPackage.build(
            files: [first, second, third], destination: destination, title: "Two inserts 底座",
            projectID: projectID, revision: sourceRevision, draft: false,
            findings: [.init("edge", .warning, "print", nil, "请检查底板边缘附着。", "Check edge adhesion.")],
            repairs: ["Re-sliced with saved settings"]
        )
        #expect(zip.deletingLastPathComponent().standardizedFileURL == destination.standardizedFileURL)
        let names = try directoryNames(destination)
        #expect(names == ["Report.pdf", zip.lastPathComponent].sorted())
        let originalInputs = try [Data(contentsOf: first), Data(contentsOf: second), Data(contentsOf: third)]
        #expect(originalInputs == [gcode, summary, binary])

        try await StudioDeliveryPackage.verify(zip)
        let standalone = root.appendingPathComponent("standalone.zip")
        try FileManager.default.copyItem(at: zip, to: standalone)
        try await StudioDeliveryPackage.verify(standalone)

        let manifest = try readManifest(zip)
        #expect(manifest.schema == 1)
        #expect(manifest.revision == sourceRevision)
        #expect(manifest.projectID == projectID)
        #expect(!manifest.draft)
        #expect(manifest.fileCount == 3)
        #expect(manifest.totalFileBytes == gcode.count + summary.count + binary.count)
        #expect(manifest.report.blockers == 0)
        #expect(manifest.report.warnings == 1)
        #expect(manifest.report.repairs == 1)
        let expectedDigests = [sha256(gcode), sha256(summary), sha256(binary)]
        #expect(manifest.files.map(\.sha256) == expectedDigests)

        let reportURL = destination.appendingPathComponent("Report.pdf")
        let reportData = try Data(contentsOf: reportURL)
        #expect(reportData.count == manifest.report.bytes)
        #expect(sha256(reportData) == manifest.report.sha256)
        let archive = try Archive(url: zip, accessMode: .read)
        let embeddedEntry = try #require(archive["Report.pdf"])
        var embeddedReport = Data()
        _ = try archive.extract(embeddedEntry, bufferSize: 64 * 1_024) { embeddedReport.append($0) }
        #expect(embeddedReport == reportData)

        let pageCount = try PDFKitGate.run { () throws -> Int in
            let document = try #require(PDFDocument(url: reportURL))
            let text = document.string ?? ""
            #expect(document.pageCount == manifest.report.pages)
            #expect(document.pageCount >= 1)
            for needle in [sourceRevision, projectID.uuidString, "Plate-1.gcode", "底座.step",
                           "Check edge adhesion.", "Re-sliced with saved settings"] {
                #expect(text.contains(needle), "Missing report text: \(needle)")
            }
            #expect(!text.contains(root.path))
            #expect(!text.lowercased().contains("mock"))
            return document.pageCount
        }
        #expect(pageCount == manifest.report.pages)
    }

    @Test(.timeLimit(.minutes(2))) func draftReportMarksIssuesAcrossPagesInChinese() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: FloeL10n.defaultsKey)
        FloeL10n.setPreference(rawValue: "zhHans", standardDefaults: defaults, suiteDefaults: nil)
        defer {
            FloeL10n.setPreference(rawValue: previous, standardDefaults: defaults, suiteDefaults: nil)
        }
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let inputs = root.appendingPathComponent("inputs", isDirectory: true)
        let destination = root.appendingPathComponent("package", isDirectory: true)
        try makeDirectory(destination)
        let gcode = inputs.appendingPathComponent("Draft-Plate-1.gcode")
        let summary = inputs.appendingPathComponent("Draft-Plates.json")
        try writeFile(gcode, Data("G28\nM104 S210\n".utf8))
        try writeFile(summary, Data(#"{"draft":true}"#.utf8))

        var findings = (0..<6).map { index in
            StudioDeliveryFinding("slice.\(index)", .blocker, "print", UUID(),
                                  "打印板 \(index + 1) 需要重新切片。", "Slice plate \(index + 1) again.")
        }
        findings += (0..<50).map { index in
            StudioDeliveryFinding("adhesion.\(index)", .warning, "print", nil,
                                  "第 \(index + 1) 层附着提醒：请检查底板清洁度与首层高度。",
                                  "Layer \(index + 1) adhesion warning.")
        }
        let zip = try await StudioDeliveryPackage.build(
            files: [gcode, summary], destination: destination, title: "双插件打印", projectID: UUID(),
            revision: revision("draft-zh"), draft: true, findings: findings,
            repairs: ["从工程恢复了 2 个模型"]
        )
        try await StudioDeliveryPackage.verify(zip)
        let manifest = try readManifest(zip)
        #expect(manifest.draft)
        #expect(zip.lastPathComponent.hasPrefix("Draft-"))
        #expect(manifest.language == "zh-Hans")
        #expect(manifest.report.blockers == 6)
        #expect(manifest.report.warnings == 50)
        #expect(manifest.report.repairs == 1)

        let reportURL = destination.appendingPathComponent("Report.pdf")
        try PDFKitGate.run { () throws -> Void in
            let document = try #require(PDFDocument(url: reportURL))
            let total = document.pageCount
            #expect(total >= 2)
            for index in 0..<total {
                let page = try #require(document.page(at: index))
                let text = page.string ?? ""
                #expect(text.contains("草稿 · 请勿用于生产"))
                #expect(text.contains("第 \(index + 1) 页 / 共 \(total) 页"))
            }
            let firstPage = document.page(at: 0)?.string ?? ""
            #expect(firstPage.contains("交付检查报告"))
            #expect(firstPage.contains("阻碍 · 打印板 1 需要重新切片。"))
            let fullText = document.string ?? ""
            #expect(fullText.contains("已执行修复 (1)"))
            #expect(fullText.contains("从工程恢复了 2 个模型"))
        }
    }

    @Test(.timeLimit(.minutes(2))) func buildRejectsCollisionsBoundsAndInvalidInputs() async throws {
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let inputs = root.appendingPathComponent("inputs", isDirectory: true)
        try makeDirectory(inputs)
        let projectID = UUID()
        let validRevision = revision("invalid-inputs")
        let first = inputs.appendingPathComponent("Part.stl")
        let caseTwin = inputs.appendingPathComponent("sub/part.stl")
        try writeFile(first, Data("solid part\nendsolid\n".utf8))
        try writeFile(caseTwin, Data("solid twin\nendsolid\n".utf8))
        let originalBytes = try Data(contentsOf: first)

        func expectRejected(_ files: [URL], title: String = "Bracket", revision: String? = nil,
                            draft: Bool = false, findings: [StudioDeliveryFinding] = [],
                            repairs: [String] = [], prefillDestination: Bool = false) async throws {
            let destination = root.appendingPathComponent("dest-" + UUID().uuidString, isDirectory: true)
            try makeDirectory(destination)
            if prefillDestination {
                try writeFile(destination.appendingPathComponent("keep.txt"), Data("keep".utf8))
            }
            do {
                _ = try await StudioDeliveryPackage.build(
                    files: files, destination: destination, title: title, projectID: projectID,
                    revision: revision ?? validRevision, draft: draft, findings: findings, repairs: repairs
                )
                Issue.record("Expected build rejection")
            } catch {
                #expect(error is PersonalContentError || error is PersonalFileActionError
                        || error is PersonalContentPreviewError)
            }
            let expected = prefillDestination ? ["keep.txt"] : []
            let remaining = try directoryNames(destination)
            #expect(remaining == expected)
            let unchanged = try Data(contentsOf: first)
            #expect(unchanged == originalBytes)
        }

        try await expectRejected([first, caseTwin])
        let nfc = inputs.appendingPathComponent("Caf\u{00e9}.txt")
        let nfd = inputs.appendingPathComponent("sub/Cafe\u{0301}.txt")
        try writeFile(nfc, Data("a".utf8))
        try writeFile(nfd, Data("b".utf8))
        try await expectRejected([nfc, nfd])

        for (index, name) in ["manifest.json", "Report.pdf", "REPORT.PDF", ".hidden", "a\\b.txt", "a:b.txt"].enumerated() {
            let bad = inputs.appendingPathComponent("bad\(index)/\(name)")
            try writeFile(bad, Data("x".utf8))
            try await expectRejected([bad])
        }
        try await expectRejected([])
        let empty = inputs.appendingPathComponent("empty.gcode")
        try writeFile(empty, Data())
        try await expectRejected([empty])
        try await expectRejected([inputs.appendingPathComponent("missing.step")])
        let folder = inputs.appendingPathComponent("folder.step")
        try makeDirectory(folder)
        try await expectRejected([folder])
        let link = inputs.appendingPathComponent("link.step")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        try await expectRejected([link])
        try await expectRejected([first], prefillDestination: true)
        try await expectRejected([first], revision: "short")
        try await expectRejected([first], title: "   ")
        try await expectRejected([first], findings: [.init("stale", .blocker, "print", nil, "需切片", "Slice again")])
        try await expectRejected([first], draft: true, repairs: ["bad\u{0007}note"])

        let many = try (0..<33).map { index -> URL in
            let url = inputs.appendingPathComponent("many/f\(index).txt")
            try writeFile(url, Data("x".utf8))
            return url
        }
        try await expectRejected(many)
        let oversize = root.appendingPathComponent("oversize.bin")
        try makeSparseFile(oversize, bytes: 256 * 1_024 * 1_024 + 1)
        try await expectRejected([oversize])
        let group = try (0..<5).map { index -> URL in
            let url = root.appendingPathComponent("group-\(index).bin")
            try makeSparseFile(url, bytes: 210 * 1_024 * 1_024)
            return url
        }
        try await expectRejected(group)
    }

    @Test(.timeLimit(.minutes(2))) func verifyRejectsTamperedMembersHeadersAndManifest() async throws {
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let inputs = root.appendingPathComponent("inputs", isDirectory: true)
        let destination = root.appendingPathComponent("package", isDirectory: true)
        let variants = root.appendingPathComponent("variants", isDirectory: true)
        try makeDirectory(destination)
        try makeDirectory(variants)
        let first = inputs.appendingPathComponent("alpha.txt")
        let second = inputs.appendingPathComponent("beta.json")
        try writeFile(first, Data(String(repeating: "alpha-payload-", count: 600).utf8))
        try writeFile(second, Data(#"{"ok":true}"#.utf8))
        let zip = try await StudioDeliveryPackage.build(
            files: [first, second], destination: destination, title: "Verify", projectID: UUID(),
            revision: revision("verify-tamper"), draft: false, findings: [], repairs: []
        )
        let original = try Data(contentsOf: zip)

        func expectInvalid(_ candidate: URL) async throws {
            do {
                try await StudioDeliveryPackage.verify(candidate)
                Issue.record("Expected verification failure for \(candidate.lastPathComponent)")
            } catch {
                #expect(error is PersonalContentError || error is PersonalFileActionError)
            }
        }

        let archive = try Archive(url: zip, accessMode: .read)
        for name in ["files/alpha.txt", "manifest.json", "Report.pdf"] {
            let entry = try #require(archive[name])
            let offsets = try entryOffsets(entry, in: zip)
            let mutated = variants.appendingPathComponent("flip-" + name.replacingOccurrences(of: "/", with: "-") + ".zip")
            try original.write(to: mutated)
            let handle = try FileHandle(forUpdating: mutated)
            try handle.seek(toOffset: offsets.data)
            let prefixData = try handle.read(upToCount: 1)
            let prefix = try #require(prefixData)
            try handle.seek(toOffset: offsets.data)
            try handle.write(contentsOf: Data([prefix[0] ^ 0xFF]))
            try handle.close()
            try await expectInvalid(mutated)
        }

        let truncated = variants.appendingPathComponent("truncated.zip")
        try original.dropLast(8).write(to: truncated)
        try await expectInvalid(truncated)
        let trailing = variants.appendingPathComponent("trailing.zip")
        try (original + Data([0, 0, 0, 0])).write(to: trailing)
        try await expectInvalid(trailing)

        let slip = variants.appendingPathComponent("slip.zip")
        try rebuildArchive(from: zip, to: slip) { $0.append(("../escape.txt", Data("bad".utf8))) }
        try await expectInvalid(slip)
        let duplicate = variants.appendingPathComponent("duplicate.zip")
        try rebuildArchive(from: zip, to: duplicate) { items in
            let firstItem = items[0]
            items.append(firstItem)
        }
        try await expectInvalid(duplicate)
        let caseDuplicate = variants.appendingPathComponent("case-duplicate.zip")
        try rebuildArchive(from: zip, to: caseDuplicate) { items in
            let payload = items[2].1
            items.append(("files/ALPHA.TXT", payload))
        }
        try await expectInvalid(caseDuplicate)
        let extra = variants.appendingPathComponent("extra.zip")
        try rebuildArchive(from: zip, to: extra) { $0.append(("files/extra.txt", Data("x".utf8))) }
        try await expectInvalid(extra)
        let missingReport = variants.appendingPathComponent("missing-report.zip")
        try rebuildArchive(from: zip, to: missingReport) { $0.removeAll { $0.0 == "Report.pdf" } }
        try await expectInvalid(missingReport)

        func rewriteManifest(_ label: String, _ mutate: (inout [String: Any]) -> Void) throws -> URL {
            let target = variants.appendingPathComponent(label + ".zip")
            try rebuildArchive(from: zip, to: target) { items in
                for index in items.indices where items[index].0 == "manifest.json" {
                    let decoded = try JSONSerialization.jsonObject(with: items[index].1) as? [String: Any]
                    var object = try #require(decoded)
                    mutate(&object)
                    items[index].1 = try JSONSerialization.data(withJSONObject: object)
                }
            }
            return target
        }
        let badCount = try rewriteManifest("bad-count") { $0["fileCount"] = 99 }
        try await expectInvalid(badCount)
        let badPages = try rewriteManifest("bad-pages") { object in
            var report = object["report"] as? [String: Any] ?? [:]
            report["pages"] = 99
            object["report"] = report
        }
        try await expectInvalid(badPages)
        let badDigest = try rewriteManifest("bad-digest") { object in
            var files = object["files"] as? [[String: Any]] ?? []
            if !files.isEmpty { files[0]["sha256"] = String(repeating: "0", count: 64) }
            object["files"] = files
        }
        try await expectInvalid(badDigest)
        let unmarkedBlocker = try rewriteManifest("unmarked-blocker") { object in
            object["draft"] = false
            object["findings"] = [["code": "x", "severity": "blocker", "area": "cad", "zh": "问题", "en": "Issue"]]
        }
        try await expectInvalid(unmarkedBlocker)

        let spoof = variants.appendingPathComponent("local-name-spoof.zip")
        try original.write(to: spoof)
        let spoofEntry = try #require(archive["files/alpha.txt"])
        let spoofOffsets = try entryOffsets(spoofEntry, in: zip)
        let spoofHandle = try FileHandle(forUpdating: spoof)
        try spoofHandle.seek(toOffset: spoofOffsets.local + 30)
        try spoofHandle.write(contentsOf: Data("files/beta.json".utf8))
        try spoofHandle.close()
        try await expectInvalid(spoof)

        let encrypted = variants.appendingPathComponent("encrypted-flag.zip")
        try original.write(to: encrypted)
        let cd = try centralDirectoryRange(in: encrypted)
        let encryptedHandle = try FileHandle(forUpdating: encrypted)
        try encryptedHandle.seek(toOffset: cd.offset)
        let firstHeaderData = try encryptedHandle.read(upToCount: 46)
        let firstHeader = try #require(firstHeaderData)
        let nameLength = Int(firstHeader.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: UInt16.self) })
        let extraLength = Int(firstHeader.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 30, as: UInt16.self) })
        let commentLength = Int(firstHeader.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 32, as: UInt16.self) })
        let secondRecord = cd.offset + UInt64(46 + nameLength + extraLength + commentLength)
        try encryptedHandle.seek(toOffset: secondRecord + 8)
        let flagsData = try encryptedHandle.read(upToCount: 2)
        let flagsBytes = try #require(flagsData)
        var encryptedFlags = flagsBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt16.self) } | 1
        try encryptedHandle.seek(toOffset: secondRecord + 8)
        try encryptedHandle.write(contentsOf: Data(bytes: &encryptedFlags, count: 2))
        try encryptedHandle.close()
        try await expectInvalid(encrypted)

        let oversized = variants.appendingPathComponent("oversized.zip")
        try original.write(to: oversized)
        let oversizedHandle = try FileHandle(forUpdating: oversized)
        try oversizedHandle.seek(toOffset: cd.offset + 24)
        var huge = UInt32(300 * 1_024 * 1_024).littleEndian
        try oversizedHandle.write(contentsOf: Data(bytes: &huge, count: 4))
        try oversizedHandle.close()
        try await expectInvalid(oversized)
    }

    @Test(.timeLimit(.minutes(1))) func cancellationLeavesDestinationEmpty() async throws {
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let inputs = root.appendingPathComponent("inputs", isDirectory: true)
        let destination = root.appendingPathComponent("package", isDirectory: true)
        try makeDirectory(destination)
        let big = inputs.appendingPathComponent("large.bin")
        try makeSparseFile(big, bytes: 64 * 1_024 * 1_024)
        let projectID = UUID()
        let sourceRevision = revision("cancelled")
        let task = Task {
            try await StudioDeliveryPackage.build(
                files: [big], destination: destination, title: "Cancelled", projectID: projectID,
                revision: sourceRevision, draft: false, findings: [], repairs: []
            )
        }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancelled build should not succeed")
        } catch is CancellationError {
            // Expected.
        }
        let remaining = try directoryNames(destination)
        #expect(remaining.isEmpty)
    }
}
#endif
