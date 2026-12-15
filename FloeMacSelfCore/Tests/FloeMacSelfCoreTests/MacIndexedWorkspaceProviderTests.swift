// SPDX-License-Identifier: MPL-2.0
//
// Standalone synthetic Swift Testing suite for MacIndexedWorkspaceProvider.
// Drop into FloeMacSelfCoreTests (no Package.swift edits required beyond the
// existing test target). Every file fixture lives in a fresh 0700 temporary
// directory and is removed on teardown; index-store fixtures use a synthetic
// in-memory database. No user files, Keychain, credentials, user database,
// provider account, network or App process is accessed.

import Foundation
import CoreGraphics
import CoreText
import GRDB
import Testing
#if canImport(PDFKit)
import PDFKit
#endif
@testable import FloeMacSelfCore

// MARK: - Synthetic fixture helpers

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { storage = value }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ value: Value) {
        lock.lock()
        storage = value
        lock.unlock()
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var workspaceScans: [UUID: Int] = [:]
    private var acquires = 0
    private var releases = 0

    func scanned(_ id: UUID) {
        lock.lock()
        workspaceScans[id, default: 0] += 1
        lock.unlock()
    }

    func scanCount(_ id: UUID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return workspaceScans[id] ?? 0
    }

    func acquired() {
        lock.lock()
        acquires += 1
        lock.unlock()
    }

    func released() {
        lock.lock()
        releases += 1
        lock.unlock()
    }

    func counts() -> (acquires: Int, releases: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (acquires, releases)
    }
}

private struct SyntheticWorkspace {
    let id: UUID
    let ownerID: String
    let root: URL

    init(id: UUID = UUID(), root: URL, ownerID: String? = nil) {
        self.id = id
        self.root = root
        // Matches WorkspaceCenter / MacSourceRoots convention (ownerID == workspace UUID).
        self.ownerID = ownerID ?? id.uuidString
    }

    func url(_ relative: String) -> URL {
        root.appendingPathComponent(relative, isDirectory: false)
    }

    @discardableResult
    func write(_ relative: String, _ text: String) throws -> URL {
        let target = url(relative)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: target)
        return target
    }

    @discardableResult
    func writeData(_ relative: String, _ data: Data) throws -> URL {
        let target = url(relative)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: target)
        return target
    }

    func lease(counter: CallCounter? = nil) -> GlobalWorkspaceReadLease {
        GlobalWorkspaceReadLease(
            workspaceID: id,
            ownerID: ownerID,
            root: root,
            release: { counter?.released() }
        )
    }
}

private struct SyntheticSandbox {
    let base: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(
            "floe-mac-indexed-ws-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    func makeWorkspace(_ label: String) throws -> SyntheticWorkspace {
        let root = base.appendingPathComponent(label, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return SyntheticWorkspace(root: root)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }
}

private func makeProvider(
    workspaces: [SyntheticWorkspace],
    counter: CallCounter? = nil,
    limits: MacIndexedWorkspaceProviderLimits = .init(),
    failingIDs: Set<UUID> = []
) -> MacIndexedWorkspaceProvider {
    let ids = workspaces.map(\.id)
    let byID = Dictionary(uniqueKeysWithValues: workspaces.map { ($0.id, $0) })
    return MacIndexedWorkspaceProvider(
        workspaceIDs: { ids },
        acquire: { id in
            if failingIDs.contains(id) { throw GlobalSourceJobError.unavailable }
            guard let workspace = byID[id] else { throw GlobalSourceJobError.unavailable }
            counter?.acquired()
            return workspace.lease(counter: counter)
        },
        limits: limits,
        observer: MacIndexedWorkspaceObserver(
            didScanWorkspace: { id in counter?.scanned(id) }
        )
    )
}

private func collectAll(
    _ provider: MacIndexedWorkspaceProvider,
    pageSize: Int = 64
) async throws -> (sources: [GlobalSourceDescriptor], unavailable: [String], pages: Int) {
    var cursor: String?
    var sources: [GlobalSourceDescriptor] = []
    var unavailable: [String] = []
    var pages = 0
    repeat {
        let page = try await provider.inventory(cursor: cursor, limit: pageSize)
        sources.append(contentsOf: page.sources)
        unavailable.append(contentsOf: page.unavailableOwners)
        cursor = page.nextCursor
        pages += 1
    } while cursor != nil
    return (sources, unavailable, pages)
}

// MARK: - CoreText PDF & minimal stored-ZIP OOXML fixtures

private func renderSyntheticPDF(at url: URL, lines: [String], password: String? = nil) throws {
    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    var info: [CFString: Any] = [:]
    if let password {
        info[kCGPDFContextUserPassword] = password
        info[kCGPDFContextOwnerPassword] = "owner-" + password
    }
    guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, info as CFDictionary) else {
        throw CocoaError(.fileWriteUnsupportedScheme)
    }
    context.beginPDFPage(nil)
    if lines.isEmpty {
        // Drawn page with no text layer (synthetic "scanned" page).
        context.setFillColor(gray: 0.25, alpha: 1)
        context.fill(CGRect(x: 36, y: 36, width: 540, height: 720))
    } else {
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        var y: CGFloat = 740
        for line in lines {
            let attributed = NSAttributedString(string: line, attributes: [.font: font])
            let textLine = CTLineCreateWithAttributedString(attributed)
            context.textPosition = CGPoint(x: 48, y: y)
            CTLineDraw(textLine, context)
            y -= 26
        }
    }
    context.endPDFPage()
    context.closePDF()
}

private let syntheticCRCTable: [UInt32] = (0..<256).map { value -> UInt32 in
    var crc = UInt32(value)
    for _ in 0..<8 { crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1 }
    return crc
}

private func syntheticCRC32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xffff_ffff
    for byte in bytes { crc = (crc >> 8) ^ syntheticCRCTable[Int((crc ^ UInt32(byte)) & 0xff)] }
    return crc ^ 0xffff_ffff
}

/// Minimal stored-method (method 0) ZIP package, sufficient for ZIPFoundation
/// and OfficeDocumentService.inspect without any external fixture files.
private func syntheticStoredZip(_ entries: [(name: String, xml: String)]) -> Data {
    func u16(_ value: UInt16, into bytes: inout [UInt8]) {
        bytes.append(UInt8(value & 0xff))
        bytes.append(UInt8((value >> 8) & 0xff))
    }
    func u32(_ value: UInt32, into bytes: inout [UInt8]) {
        for shift in [0, 8, 16, 24] { bytes.append(UInt8((value >> UInt32(shift)) & 0xff)) }
    }
    var output: [UInt8] = []
    var central: [UInt8] = []
    for entry in entries {
        let name = Array(entry.name.utf8)
        let payload = Array(entry.xml.utf8)
        let crc = syntheticCRC32(payload)
        let offset = UInt32(output.count)

        u32(0x0403_4b50, into: &output)
        u16(20, into: &output) // version needed
        u16(0x0800, into: &output) // UTF-8 names
        u16(0, into: &output) // stored
        u16(0, into: &output) // time
        u16(0x0021, into: &output) // 1980-01-01
        u32(crc, into: &output)
        u32(UInt32(payload.count), into: &output)
        u32(UInt32(payload.count), into: &output)
        u16(UInt16(name.count), into: &output)
        u16(0, into: &output)
        output.append(contentsOf: name)
        output.append(contentsOf: payload)

        u32(0x0201_4b50, into: &central)
        u16(20, into: &central) // version made by
        u16(20, into: &central) // version needed
        u16(0x0800, into: &central)
        u16(0, into: &central)
        u16(0, into: &central)
        u16(0x0021, into: &central)
        u32(crc, into: &central)
        u32(UInt32(payload.count), into: &central)
        u32(UInt32(payload.count), into: &central)
        u16(UInt16(name.count), into: &central)
        u16(0, into: &central) // extra
        u16(0, into: &central) // comment
        u16(0, into: &central) // disk
        u16(0, into: &central) // internal attrs
        u32(0, into: &central) // external attrs
        u32(offset, into: &central)
        central.append(contentsOf: name)
    }
    let centralOffset = UInt32(output.count)
    output.append(contentsOf: central)
    u32(0x0605_4b50, into: &output)
    u16(0, into: &output)
    u16(0, into: &output)
    u16(UInt16(entries.count), into: &output)
    u16(UInt16(entries.count), into: &output)
    u32(UInt32(central.count), into: &output)
    u32(centralOffset, into: &output)
    u16(0, into: &output)
    return Data(output)
}

private struct SyntheticSheet {
    let name: String
    let part: String
    /// `nil` omits `state` (OOXML default = visible); `"hidden"`, `"veryHidden"`
    /// or an unrecognized string exercise explicit/unknown tab visibility.
    let state: String?
    let xml: String

    init(_ name: String, _ part: String, state: String? = nil, xml: String) {
        self.name = name
        self.part = part
        self.state = state
        self.xml = xml
    }
}

private func syntheticXMLAttribute(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
}

private func syntheticWorksheet(rows: String, cols: String = "") -> String {
    """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">\(cols)<sheetData>\(rows)</sheetData></worksheet>
    """
}

private func syntheticInlineCell(_ reference: String, _ text: String) -> String {
    "<c r=\"\(reference)\" t=\"inlineStr\"><is><t>\(text)</t></is></c>"
}

/// Builds a synthetic OOXML workbook whose `xl/workbook.xml` + relationships
/// resolve exactly like a real Excel file (or omit them / add orphan parts to
/// exercise unknown-metadata fail-closed behavior).
private func syntheticXLSX(
    sheets: [SyntheticSheet],
    includeWorkbookParts: Bool = true,
    extraParts: [(name: String, xml: String)] = []
) -> Data {
    var entries: [(name: String, xml: String)] = []
    if includeWorkbookParts {
        var sheetTags = ""
        var relationshipTags = ""
        for (index, sheet) in sheets.enumerated() {
            let relationshipID = "rId\(index + 1)"
            let stateAttribute = sheet.state.map { " state=\"\(syntheticXMLAttribute($0))\"" } ?? ""
            sheetTags += "<sheet name=\"\(syntheticXMLAttribute(sheet.name))\" sheetId=\"\(index + 1)\"\(stateAttribute) r:id=\"\(relationshipID)\"/>"
            let target = sheet.part.hasPrefix("/") ? sheet.part : String(sheet.part.dropFirst("xl/".count))
            relationshipTags += "<Relationship Id=\"\(relationshipID)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"\(syntheticXMLAttribute(target))\"/>"
        }
        entries.append(("xl/workbook.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>\(sheetTags)</sheets></workbook>
            """))
        entries.append(("xl/_rels/workbook.xml.rels", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(relationshipTags)</Relationships>
            """))
    }
    for sheet in sheets {
        let entryName = sheet.part.hasPrefix("/") ? String(sheet.part.dropFirst()) : sheet.part
        entries.append((entryName, sheet.xml))
    }
    entries.append(contentsOf: extraParts)
    return syntheticStoredZip(entries)
}

private func syntheticSlide(_ text: String) -> String {
    """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>\(text)</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>
    """
}

// MARK: - Suite

@Suite("MacIndexedWorkspaceProvider")
struct MacIndexedWorkspaceProviderTests {
    @Test("Batched pages traverse each project only once and always release leases")
    func paginationTraversesEachWorkspaceOnce() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let alpha = try sandbox.makeWorkspace("alpha")
        let beta = try sandbox.makeWorkspace("beta")
        for index in 0..<5 { try alpha.write("file-\(index).txt", "alpha body \(index)") }
        for index in 0..<4 { try beta.write("docs/note-\(index).md", "beta body \(index)") }
        let counter = CallCounter()
        let provider = makeProvider(workspaces: [beta, alpha], counter: counter)

        let result = try await collectAll(provider, pageSize: 2)
        #expect(result.pages == 5)
        #expect(result.sources.count == 9)
        #expect(result.unavailable.isEmpty)
        #expect(Set(result.sources.map(\.workspaceID)).count == 2)
        #expect(counter.scanCount(alpha.id) == 1)
        #expect(counter.scanCount(beta.id) == 1)
        let counts = counter.counts()
        // Owners are sorted by UUID. Only the odd-length owner first
        // causes page three to cross the boundary and lease both roots.
        let expected = alpha.id.uuidString < beta.id.uuidString ? 6 : 5
        #expect(counts.acquires == expected)
        #expect(counts.releases == expected)
    }

    @Test("An expired page cache rescans once on continuation without losing or duplicating files")
    func expiredCacheContinuationRescansSafely() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let alpha = try sandbox.makeWorkspace("alpha")
        let beta = try sandbox.makeWorkspace("beta")
        for index in 0..<3 { try alpha.write("a\(index).txt", "alpha \(index)") }
        try beta.write("b0.txt", "beta 0")
        let counter = CallCounter()
        let limits = MacIndexedWorkspaceProviderLimits(maximumCachedWorkspaces: 2, cacheLifetime: 0.15)
        let provider = makeProvider(workspaces: [alpha, beta], counter: counter, limits: limits)
        let alphaFirst = alpha.id.uuidString < beta.id.uuidString
        let expectedOrder = alphaFirst
            ? ["a0.txt", "a1.txt", "a2.txt", "b0.txt"]
            : ["b0.txt", "a0.txt", "a1.txt", "a2.txt"]

        let first = try await provider.inventory(cursor: nil, limit: 2)
        #expect(first.sources.map(\.locator) == Array(expectedOrder.prefix(2)))
        let cursor = try #require(first.nextCursor)
        try await Task.sleep(for: .milliseconds(300))
        let second = try await provider.inventory(cursor: cursor, limit: 2)
        #expect(second.sources.map(\.locator) == Array(expectedOrder.dropFirst(2)))
        #expect(second.nextCursor == nil)
        // Alpha has 3 files so its expired entry is rescanned once on page 2;
        // beta has 1 file and is fully consumed on page 1 in either UUID order.
        #expect(counter.scanCount(alpha.id) == 2)
        #expect(counter.scanCount(beta.id) == 1)
        let counts = counter.counts()
        #expect(counts.acquires == counts.releases)
    }

    @Test("A workspace list change mid-pagination aborts instead of marking unseen files deleted")
    func workspaceListChangeMidPaginationAborts() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let alpha = try sandbox.makeWorkspace("alpha")
        let beta = try sandbox.makeWorkspace("beta")
        let gamma = try sandbox.makeWorkspace("gamma")
        for ws in [alpha, beta] {
            for index in 0..<3 { try ws.write("f\(index).txt", "body \(index)") }
        }
        let current = LockedBox([alpha.id, beta.id].sorted { $0.uuidString < $1.uuidString })
        let byID = [alpha.id: alpha, beta.id: beta, gamma.id: gamma]
        let provider = MacIndexedWorkspaceProvider(
            workspaceIDs: { current.get() },
            acquire: { id in
                guard let ws = byID[id] else { throw GlobalSourceJobError.unavailable }
                return ws.lease()
            }
        )
        let first = try await provider.inventory(cursor: nil, limit: 2)
        let cursor = try #require(first.nextCursor)
        current.set([alpha.id, gamma.id].sorted { $0.uuidString < $1.uuidString })
        await #expect(throws: GlobalSourceJobError.self) {
            _ = try await provider.inventory(cursor: cursor, limit: 2)
        }
    }

    @Test("Root rebinding, root replacement and symlinked roots never serve old descriptors")
    func rootRebindingIsIsolated() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let original = try sandbox.makeWorkspace("original")
        let rebound = try sandbox.makeWorkspace("rebound")
        let originalFile = try original.write("notes/plan.md", "same-size-body")
        let reboundFile = try rebound.write("notes/plan.md", "other-body-contents")
        // Give both files identical size and mtime to prove identity is not size/date alone.
        let attrs = try FileManager.default.attributesOfItem(atPath: originalFile.path)
        let date = try #require(attrs[.modificationDate] as? Date)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: reboundFile.path)

        let activeRoot = LockedBox(original.root)
        let workspaceID = original.id
        let provider = MacIndexedWorkspaceProvider(
            workspaceIDs: { [workspaceID] },
            acquire: { id in
                GlobalWorkspaceReadLease(
                    workspaceID: id, ownerID: id.uuidString, root: activeRoot.get(), release: {}
                )
            }
        )
        let indexed = try await collectAll(provider)
        let descriptor = try #require(indexed.sources.first)
        #expect(try await provider.read(descriptor).text.contains("same-size-body"))

        // 1. Rebind to a different real directory.
        activeRoot.set(rebound.root)
        #expect(await provider.isAccessible(descriptor) == false)
        await #expect(throws: GlobalSourceJobError.sourceChanged) {
            _ = try await provider.read(descriptor)
        }

        // 2. Replace root with a symlink to the original directory.
        let linkRoot = sandbox.base.appendingPathComponent("linked-root", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: original.root)
        activeRoot.set(linkRoot)
        #expect(await provider.isAccessible(descriptor) == false)
        await #expect(throws: GlobalSourceJobError.self) {
            _ = try await provider.read(descriptor)
        }
    }

    @Test("Symlink files, symlink directories, ancestor swaps and escaping locators are rejected")
    func symlinksAndEscapesAreRejected() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        let outside = sandbox.base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("outside secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try ws.write("real.txt", "inside body")
        try ws.write("sub/kept.txt", "anchored body")
        try FileManager.default.createSymbolicLink(
            at: ws.url("link.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt")
        )
        try FileManager.default.createSymbolicLink(at: ws.url("linkdir"), withDestinationURL: outside)

        let provider = makeProvider(workspaces: [ws])
        let indexed = try await collectAll(provider)
        #expect(Set(indexed.sources.map(\.locator)) == ["real.txt", "sub/kept.txt"])

        let sampleRevision = try #require(indexed.sources.first).revision
        for locator in ["../outside/secret.txt", "/etc/hosts", "sub/../../outside/secret.txt", "linkdir/secret.txt", "link.txt", "./real.txt"] {
            let forged = GlobalSourceDescriptor(
                id: "workspace:forged:\(locator)", providerID: provider.id, kind: .workspaceFile,
                ownerID: ws.ownerID, revision: sampleRevision, title: "forged.txt",
                locator: locator, workspaceID: ws.id, modifiedAt: Date()
            )
            #expect(await provider.isAccessible(forged) == false)
            await #expect(throws: GlobalSourceJobError.self) { _ = try await provider.read(forged) }
        }

        // Swap an already-indexed ancestor directory for a symlink to its old contents.
        let kept = try #require(indexed.sources.first { $0.locator == "sub/kept.txt" })
        try FileManager.default.moveItem(at: ws.url("sub"), to: ws.url("sub-real"))
        try FileManager.default.createSymbolicLink(at: ws.url("sub"), withDestinationURL: ws.url("sub-real"))
        #expect(await provider.isAccessible(kept) == false)
        await #expect(throws: GlobalSourceJobError.self) { _ = try await provider.read(kept) }
    }

    @Test("Sensitive paths, build/dependency directories and binary artifacts are excluded")
    func sensitiveAndBuildPathsAreExcluded() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        let excluded = [
            ".env", ".env.local", ".ssh/id_rsa", ".aws/credentials", "certs/server.pem",
            "keys/AuthKey_ABC123.p8", "credentials.json", "service-account.json",
            "node_modules/pkg/index.js", ".build/debug/generated.swift", "build/out.txt",
            "Build/products.txt", "dist/bundle.js", "out/classes.txt", "DerivedData/log.txt",
            ".git/config", "target/debug/main.rs", "__pycache__/mod.py", "venv/lib/site.py",
            "Pods/Lib/source.swift", "cmake-build-debug/a.cpp", "compiled.o", "libfoo.dylib",
            "MyApp.app/Contents/Info.plist", "password=hunter2.txt", "sk-abcdefghijklmnop.md"
        ]
        for path in excluded { try ws.write(path, "must never be indexed") }
        try ws.write("src/main.swift", "let permittedSentinel = 42")
        try ws.write("docs/guide.md", "permitted guide body")

        let provider = makeProvider(workspaces: [ws])
        let indexed = try await collectAll(provider)
        #expect(Set(indexed.sources.map(\.locator)) == ["docs/guide.md", "src/main.swift"])

        for locator in [".env", "node_modules/pkg/index.js", "certs/server.pem", "password=hunter2.txt"] {
            let forged = GlobalSourceDescriptor(
                id: "workspace:forged:\(locator)", providerID: provider.id, kind: .workspaceFile,
                ownerID: ws.ownerID, revision: "mac-ws-file-v1|x|\(MacWorkspaceSourcePolicy.extractorRevision)|1|2|3|4|5",
                title: (locator as NSString).lastPathComponent, locator: locator,
                workspaceID: ws.id, modifiedAt: Date()
            )
            #expect(await provider.isAccessible(forged) == false)
            await #expect(throws: GlobalSourceJobError.self) { _ = try await provider.read(forged) }
        }
    }

    @Test("Oversized, binary-disguised and empty files stay bounded and fail closed")
    func sizeAndBinaryLimitsFailClosed() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        try ws.write("small.txt", "hello world")
        try ws.write("empty.md", "")
        try ws.writeData("binary.txt", Data([0x41, 0x00, 0x42, 0x43, 0x00, 0x44]))
        try ws.write("huge.txt", String(repeating: "x", count: 4_096))
        let limits = MacIndexedWorkspaceProviderLimits(maximumFileBytes: 1_024)
        let provider = makeProvider(workspaces: [ws], limits: limits)

        let indexed = try await collectAll(provider)
        #expect(Set(indexed.sources.map(\.locator)) == ["binary.txt", "empty.md", "small.txt"])

        for descriptor in indexed.sources {
            let snapshot = try await provider.read(descriptor)
            switch descriptor.locator {
            case "small.txt":
                #expect(snapshot.source.availability == .available)
                #expect(snapshot.text == "hello world")
            case "empty.md", "binary.txt":
                #expect(snapshot.source.availability == .needsTextExtraction)
                #expect(snapshot.text == descriptor.title)
            default:
                Issue.record("Unexpected descriptor \(descriptor.locator)")
            }
        }
    }

    @Test("Plain text and source code are decoded strictly with credential scrubbing")
    func plainTextCodeAndSecretScrubbing() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        try ws.write("main.swift", "struct SentinelModel { let value = 7 }\n")
        try ws.write("notes.md", "Visible line\napi_key=sk-supersecretvalue123456\nAnother line\n")
        try ws.writeData("utf16.txt", try #require("Unicode UTF16 sentinel".data(using: .utf16)))
        let provider = makeProvider(workspaces: [ws])
        let indexed = try await collectAll(provider)
        #expect(indexed.sources.count == 3)
        for descriptor in indexed.sources {
            let snapshot = try await provider.read(descriptor)
            #expect(snapshot.source.availability == .available)
            #expect(!snapshot.text.contains("sk-supersecretvalue"))
            switch descriptor.locator {
            case "main.swift": #expect(snapshot.text.contains("SentinelModel"))
            case "notes.md":
                #expect(snapshot.text.contains("Visible line"))
                #expect(snapshot.text.contains("Another line"))
            case "utf16.txt": #expect(snapshot.text.contains("Unicode UTF16 sentinel"))
            default: Issue.record("Unexpected \(descriptor.locator)")
            }
        }
    }

    #if canImport(PDFKit)
    @Test("PDF text layers use PDFKitGate while scanned and locked PDFs index by filename only")
    func pdfTextLayerAndScannedFallback() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        let textURL = ws.url("paper.pdf")
        let scanURL = ws.url("scan.pdf")
        let lockedURL = ws.url("locked.pdf")
        try FileManager.default.createDirectory(at: ws.root, withIntermediateDirectories: true)
        try renderSyntheticPDF(at: textURL, lines: ["Mac PDF text layer sentinel"])
        try renderSyntheticPDF(at: scanURL, lines: [])
        try renderSyntheticPDF(at: lockedURL, lines: ["Hidden behind password"], password: "secret-pw")

        let provider = makeProvider(workspaces: [ws])
        let indexed = try await collectAll(provider)
        #expect(indexed.sources.count == 3)
        for descriptor in indexed.sources {
            let snapshot = try await provider.read(descriptor)
            switch descriptor.locator {
            case "paper.pdf":
                #expect(snapshot.source.availability == .available)
                #expect(snapshot.text.contains("Mac PDF text layer sentinel"))
            case "scan.pdf", "locked.pdf":
                #expect(snapshot.source.availability == .needsTextExtraction)
                #expect(snapshot.text == descriptor.title)
                #expect(GlobalSourceTextPolicy.chunks(snapshot).contains { $0.text.contains(descriptor.title) })
            default:
                Issue.record("Unexpected \(descriptor.locator)")
            }
        }
    }
    #endif

    @Test("docx, xlsx and pptx extract through FloeDocuments; empty and legacy Office use filename only")
    func officeDocumentsExtractViaFloeDocuments() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        let docxXML = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:pPr><w:pStyle w:val="Title"/></w:pPr><w:r><w:t>Mac docx title sentinel</w:t></w:r></w:p><w:p><w:r><w:t>Docx body paragraph</w:t></w:r></w:p></w:body></w:document>
            """
        let xlsxSheet = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>Mac xlsx cell sentinel</t></is></c></row></sheetData></worksheet>
            """
        let xlsxWorkbook = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Summary" sheetId="1" r:id="rId1"/></sheets></workbook>
            """
        let xlsxRels = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>
            """
        let pptxSlide = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>Mac pptx slide sentinel</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>
            """
        try ws.writeData("report.docx", syntheticStoredZip([("word/document.xml", docxXML)]))
        try ws.writeData("sheet.xlsx", syntheticStoredZip([
            ("xl/worksheets/sheet1.xml", xlsxSheet),
            ("xl/workbook.xml", xlsxWorkbook),
            ("xl/_rels/workbook.xml.rels", xlsxRels)
        ]))
        try ws.writeData("slides.pptx", syntheticStoredZip([("ppt/slides/slide1.xml", pptxSlide)]))
        try ws.writeData("empty.docx", syntheticStoredZip([
            ("word/document.xml", "<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body><w:p/></w:body></w:document>")
        ]))
        try ws.write("broken.docx", "this is not a zip package")
        try ws.writeData("legacy.doc", Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]))

        let provider = makeProvider(workspaces: [ws])
        let indexed = try await collectAll(provider)
        #expect(indexed.sources.count == 6)
        for descriptor in indexed.sources {
            if descriptor.locator == "broken.docx" {
                #expect(await provider.isAccessible(descriptor) == false)
                await #expect(throws: GlobalSourceJobError.sourceChanged) { _ = try await provider.read(descriptor) }
                continue
            }
            let snapshot = try await provider.read(descriptor)
            switch descriptor.locator {
            case "report.docx":
                #expect(snapshot.source.availability == .available)
                #expect(snapshot.text.contains("Mac docx title sentinel"))
                #expect(snapshot.text.contains("Docx body paragraph"))
            case "sheet.xlsx":
                #expect(snapshot.source.availability == .available)
                #expect(snapshot.text.contains("Mac xlsx cell sentinel"))
            case "slides.pptx":
                #expect(snapshot.source.availability == .available)
                #expect(snapshot.text.contains("Mac pptx slide sentinel"))
            case "empty.docx", "legacy.doc":
                #expect(snapshot.source.availability == .needsTextExtraction)
                #expect(snapshot.text == descriptor.title)
            default:
                Issue.record("Unexpected \(descriptor.locator)")
            }
        }
    }

    @Test("Moves, deletions, same-path replacements and stale hits fail closed")
    func movesDeletionsAndStaleHitsFailClosed() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        try ws.write("old/name.txt", "original body text")
        let provider = makeProvider(workspaces: [ws])
        let first = try await collectAll(provider)
        let original = try #require(first.sources.first)

        // Replace at the same path with different content/inode.
        try FileManager.default.removeItem(at: ws.url("old/name.txt"))
        try ws.write("old/name.txt", "replacement content!")
        #expect(await provider.isAccessible(original) == false)
        await #expect(throws: GlobalSourceJobError.sourceChanged) { _ = try await provider.read(original) }

        let second = try await collectAll(provider)
        let replacement = try #require(second.sources.first)
        #expect(replacement.revision != original.revision)

        // Move within the workspace: old locator is no longer readable.
        try FileManager.default.createDirectory(at: ws.url("new"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: ws.url("old/name.txt"), to: ws.url("new/moved.txt"))
        #expect(await provider.isAccessible(replacement) == false)
        await #expect(throws: GlobalSourceJobError.self) { _ = try await provider.read(replacement) }

        let movedPage = try await provider.inventory(cursor: nil, limit: 64)
        #expect(movedPage.sources.map(\.locator) == ["new/moved.txt"])
        let moved = try #require(movedPage.sources.first)
        #expect(try await provider.read(moved).text == "replacement content!")

        // Delete: stale hit fails closed.
        try FileManager.default.removeItem(at: ws.url("new/moved.txt"))
        #expect(await provider.isAccessible(moved) == false)
        await #expect(throws: GlobalSourceJobError.self) { _ = try await provider.read(moved) }
    }

    @Test("Workspace access failures are isolated per owner and leases are released on read failures")
    func accessFailuresAreIsolatedAndLeasesReleased() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let alpha = try sandbox.makeWorkspace("alpha")
        let beta = try sandbox.makeWorkspace("beta")
        let gamma = try sandbox.makeWorkspace("gamma")
        try alpha.write("a.txt", "alpha text")
        try beta.write("b.txt", "beta text")
        try gamma.write("c.txt", "gamma text")
        let counter = CallCounter()
        let provider = makeProvider(
            workspaces: [alpha, beta, gamma], counter: counter, failingIDs: [beta.id]
        )
        let result = try await collectAll(provider, pageSize: 1)
        #expect(Set(result.sources.map(\.locator)) == ["a.txt", "c.txt"])
        #expect(result.unavailable == [beta.ownerID])

        let gammaSource = try #require(result.sources.first { $0.workspaceID == gamma.id })
        var wrongOwner = gammaSource
        wrongOwner.ownerID = UUID().uuidString
        #expect(await provider.isAccessible(wrongOwner) == false)
        await #expect(throws: GlobalSourceJobError.self) { _ = try await provider.read(wrongOwner) }

        var wrongProvider = gammaSource
        wrongProvider.providerID = "other.provider"
        await #expect(throws: GlobalSourceJobError.self) { _ = try await provider.read(wrongProvider) }

        let counts = counter.counts()
        #expect(counts.acquires == counts.releases)
    }

    @Test("Cancelled reads still release the workspace lease")
    func cancellationReleasesLease() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        try ws.write("doc.md", "cancellable body")
        let counter = CallCounter()
        let provider = makeProvider(workspaces: [ws], counter: counter)
        let indexed = try await collectAll(provider)
        let descriptor = try #require(indexed.sources.first)

        let task = Task {
            try await provider.read(descriptor)
        }
        task.cancel()
        _ = try? await task.value
        let counts = counter.counts()
        #expect(counts.acquires == counts.releases)
    }

    @Test("XLSX hidden rows, columns and tabs are never indexed / 隐藏行列页签不入索引")
    func xlsxHiddenRowsColumnsAndTabsAreExcluded() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        let visibleRows = """
            <row r="1">\
            \(syntheticInlineCell("A1", "Visible-A1"))\
            \(syntheticInlineCell("B1", "Secret-ColB"))\
            \(syntheticInlineCell("C1", "Visible-C1"))\
            \(syntheticInlineCell("D1", "Visible-D1"))\
            \(syntheticInlineCell("Z1", "Visible-Z1"))\
            \(syntheticInlineCell("AA1", "Secret-ColAA"))\
            \(syntheticInlineCell("AB1", "Secret-ColAB"))\
            \(syntheticInlineCell("AC1", "Visible-AC1"))\
            \(syntheticInlineCell("AD1", "可见单元格"))\
            </row>\
            <row r="2" hidden="1">\(syntheticInlineCell("A2", "Secret-HiddenRow2"))</row>\
            <row r="3" hidden="true">\(syntheticInlineCell("A3", "Secret-HiddenRow3"))</row>\
            <row r="4" hidden="0">\(syntheticInlineCell("A4", "Visible-Row4"))</row>\
            <row r="5" hidden="false">\(syntheticInlineCell("A5", "Visible-Row5"))</row>\
            <row r="6">\
            \(syntheticInlineCell("a6", "Secret-Lowercase"))\
            \(syntheticInlineCell("A06", "Secret-LeadingZero"))\
            \(syntheticInlineCell("A0", "Secret-ZeroRow"))\
            \(syntheticInlineCell("XFE6", "Secret-ColOverflow"))\
            \(syntheticInlineCell("A1048577", "Secret-RowOverflow"))\
            \(syntheticInlineCell("E6", "Visible-E6"))\
            </row>\
            <row r="1048576">\(syntheticInlineCell("XFD1048576", "Visible-LastCell"))</row>
            """
        let cols = """
            <cols>\
            <col min="2" max="2" hidden="1"/>\
            <col min="27" max="28" hidden="true"/>\
            <col min="4" max="4" hidden="0"/>\
            </cols>
            """
        let package = syntheticXLSX(sheets: [
            SyntheticSheet("Visible", "xl/worksheets/sheet1.xml", xml: syntheticWorksheet(rows: visibleRows, cols: cols)),
            SyntheticSheet("HiddenTab", "xl/worksheets/sheet2.xml", state: "hidden", xml: syntheticWorksheet(
                rows: "<row r=\"1\">\(syntheticInlineCell("A1", "Secret-HiddenTab"))</row>"
            )),
            SyntheticSheet("VeryHiddenTab", "xl/worksheets/sheet3.xml", state: "veryHidden", xml: syntheticWorksheet(
                rows: "<row r=\"1\">\(syntheticInlineCell("A1", "Secret-VeryHiddenTab"))</row>"
            ))
        ])
        try ws.writeData("layout.xlsx", package)

        let provider = makeProvider(workspaces: [ws])
        let indexed = try await collectAll(provider)
        let descriptor = try #require(indexed.sources.first { $0.locator == "layout.xlsx" })
        let snapshot = try await provider.read(descriptor)
        #expect(snapshot.source.availability == .available)
        for expected in [
            "Visible-A1", "Visible-C1", "Visible-D1", "Visible-Z1", "Visible-AC1",
            "Visible-Row4", "Visible-Row5", "Visible-E6", "Visible-LastCell", "可见单元格"
        ] {
            #expect(snapshot.text.contains(expected), "Missing visible cell \(expected)")
        }
        #expect(!snapshot.text.contains("Secret-"), "Hidden row/column/tab content leaked: \(snapshot.text)")
    }

    @Test("XLSX unknown or truncated visibility metadata fails closed / 未知或截断可见性元数据失败关闭")
    func xlsxUnknownOrTruncatedVisibilityFailsClosed() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        let simpleRow = "<row r=\"1\">\(syntheticInlineCell("A1", "Secret-Cell"))</row>"

        // 1. No workbook.xml / rels: worksheet fields exist but tab visibility is unproven.
        try ws.writeData("missing-meta.xlsx", syntheticXLSX(
            sheets: [SyntheticSheet("Sheet1", "xl/worksheets/sheet1.xml", xml: syntheticWorksheet(rows: simpleRow))],
            includeWorkbookParts: false
        ))
        // 2. Unrecognized sheet state: workbook preview resolver refuses the whole tab list.
        try ws.writeData("unknown-state.xlsx", syntheticXLSX(sheets: [
            SyntheticSheet("Mystery", "xl/worksheets/sheet1.xml", state: "suspended", xml: syntheticWorksheet(rows: simpleRow))
        ]))
        // 3. Unreferenced worksheet part: relationships do not account for every worksheet.
        try ws.writeData("orphan-part.xlsx", syntheticXLSX(
            sheets: [SyntheticSheet("One", "xl/worksheets/sheet1.xml", xml: syntheticWorksheet(rows: simpleRow))],
            extraParts: [("xl/worksheets/sheet2.xml", syntheticWorksheet(rows: simpleRow))]
        ))
        // 4. Malformed hidden column span marks that sheet's layout truncated.
        try ws.writeData("bad-col-span.xlsx", syntheticXLSX(sheets: [
            SyntheticSheet("Cols", "xl/worksheets/sheet1.xml", xml: syntheticWorksheet(
                rows: simpleRow, cols: "<cols><col min=\"5\" max=\"2\" hidden=\"1\"/></cols>"
            ))
        ]))
        // 5. Exceeding the 1024 hidden-row / 128 hidden-column-span bounds is truncated.
        let manyRows = (1...1_025).map { "<row r=\"\($0)\" hidden=\"1\">\(syntheticInlineCell("A\($0)", "Secret-ManyRows"))</row>" }.joined()
        try ws.writeData("many-hidden-rows.xlsx", syntheticXLSX(sheets: [
            SyntheticSheet("Rows", "xl/worksheets/sheet1.xml", xml: syntheticWorksheet(rows: manyRows))
        ]))
        let manyCols = (1...129).map { "<col min=\"\($0)\" max=\"\($0)\" hidden=\"1\"/>" }.joined()
        try ws.writeData("many-hidden-cols.xlsx", syntheticXLSX(sheets: [
            SyntheticSheet("Cols", "xl/worksheets/sheet1.xml", xml: syntheticWorksheet(rows: simpleRow, cols: "<cols>\(manyCols)</cols>"))
        ]))
        // 6. One fully-known visible sheet survives while an unknown-layout sheet is excluded.
        try ws.writeData("partial-truncated.xlsx", syntheticXLSX(sheets: [
            SyntheticSheet("Good", "xl/worksheets/sheet1.xml", xml: syntheticWorksheet(
                rows: "<row r=\"1\">\(syntheticInlineCell("A1", "Good-VisibleCell"))</row>"
                    + "<row r=\"9\" hidden=\"1\">\(syntheticInlineCell("A9", "Secret-GoodHidden"))</row>"
            )),
            SyntheticSheet("BadRowFlag", "xl/worksheets/sheet2.xml", xml: syntheticWorksheet(
                rows: "<row r=\"1\">\(syntheticInlineCell("A1", "Secret-BadSheetA1"))</row>"
                    + "<row r=\"2\" hidden=\"maybe\">\(syntheticInlineCell("A2", "Secret-BadSheetA2"))</row>"
            ))
        ]))

        let provider = makeProvider(workspaces: [ws])
        let indexed = try await collectAll(provider)
        #expect(indexed.sources.count == 7)
        for descriptor in indexed.sources {
            let snapshot = try await provider.read(descriptor)
            #expect(!snapshot.text.contains("Secret-"), "Unproven cell leaked from \(descriptor.locator)")
            if descriptor.locator == "partial-truncated.xlsx" {
                #expect(snapshot.source.availability == .available)
                #expect(snapshot.text.contains("Good-VisibleCell"))
            } else {
                #expect(snapshot.source.availability == .needsTextExtraction)
                #expect(snapshot.text == descriptor.title)
            }
        }
    }

    @Test("PPTX indexes public slides only and never speaker notes / 仅索引公开幻灯片不索引备注")
    func pptxIndexesPublicSlidesOnly() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        try ws.writeData("deck.pptx", syntheticStoredZip([
            ("ppt/slides/slide1.xml", syntheticSlide("Public slide one")),
            ("ppt/slides/slide2.xml", syntheticSlide("Public slide two")),
            ("ppt/notesSlides/notesSlide1.xml", syntheticSlide("Confidential speaker notes one")),
            ("ppt/notesSlides/notesSlide2.xml", syntheticSlide("Confidential speaker notes two"))
        ]))

        let provider = makeProvider(workspaces: [ws])
        let indexed = try await collectAll(provider)
        let descriptor = try #require(indexed.sources.first { $0.locator == "deck.pptx" })
        let snapshot = try await provider.read(descriptor)
        #expect(snapshot.source.availability == .available)
        #expect(snapshot.text.contains("Public slide one"))
        #expect(snapshot.text.contains("Public slide two"))
        #expect(!snapshot.text.contains("Confidential"))
        #expect(!snapshot.text.contains("speaker notes"))
    }

    @Test("Legacy extractor revisions fail closed and stale index bodies are purged / 旧索引失效并重新验证")
    func legacyRevisionFailsClosedAndStaleIndexIsPurged() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let ws = try sandbox.makeWorkspace("project")
        try ws.writeData("book.xlsx", syntheticXLSX(sheets: [
            SyntheticSheet("Visible", "xl/worksheets/sheet1.xml", xml: syntheticWorksheet(
                rows: "<row r=\"1\">\(syntheticInlineCell("A1", "Current visible cell"))</row>"
            ))
        ]))
        let provider = makeProvider(workspaces: [ws])
        let indexed = try await collectAll(provider)
        let current = try #require(indexed.sources.first)
        #expect(MacWorkspaceSourcePolicy.extractorRevision == "mac-native-text-2")
        #expect(MacWorkspaceSourcePolicy.expectedRootToken(fromRevision: current.revision) != nil)

        // Even with identical file bytes/inode/mtime, a build 66 descriptor is refused.
        var legacy = current
        legacy.revision = current.revision.replacingOccurrences(
            of: MacWorkspaceSourcePolicy.extractorRevision, with: "mac-native-text-1"
        )
        #expect(legacy.revision != current.revision)
        #expect(MacWorkspaceSourcePolicy.expectedRootToken(fromRevision: legacy.revision) == nil)
        #expect(await provider.isAccessible(legacy) == false)
        await #expect(throws: GlobalSourceJobError.self) { _ = try await provider.read(legacy) }

        // Existing on-disk index rows from an older extractor are purged on prepare,
        // while current rows, other providers and Forget suppressions survive.
        let db = try DatabaseManager.inMemory()
        try await db.migrate()
        let index = GlobalSourceIndexStore(database: db)
        try await index.macPrepare()
        let rootToken = String(repeating: "a", count: 64)
        let legacyRevision = "mac-ws-file-v1|\(rootToken)|mac-native-text-1|1|2|3|4|5"
        let currentRevision = "mac-ws-file-v1|\(rootToken)|\(MacWorkspaceSourcePolicy.extractorRevision)|1|2|3|4|5"
        let messageRevision = MemoryContentDigest.make("ordinary body")
        try await db.writer { db in
            func insert(
                _ id: String, providerID: String, kind: GlobalSourceKind,
                revision: String, text: String, excluded: Bool = false
            ) throws {
                let descriptor = GlobalSourceDescriptor(
                    id: id, providerID: providerID, kind: kind, ownerID: UUID().uuidString,
                    revision: revision, title: "fixture", locator: id, modifiedAt: Date()
                )
                try db.execute(sql: """
                    INSERT INTO global_memory_sources(id,provider_id,owner_id,revision,descriptor,available,excluded,seen_token,indexed_at)
                    VALUES (?,?,?,?,?,?,?,NULL,?)
                    """, arguments: [
                        id, providerID, descriptor.ownerID, revision,
                        try JSONEncoder().encode(descriptor), true, excluded, Date().timeIntervalSince1970
                    ])
                let chunkID = id + ":0"
                try db.execute(sql: """
                    INSERT INTO global_memory_chunks(id,source_id,revision,ordinal,offset,text,digest)
                    VALUES (?,?,?,0,0,?,?)
                    """, arguments: [chunkID, id, revision, text, MemoryContentDigest.make(text)])
                try db.execute(sql: "INSERT INTO global_memory_fts(chunk_id,title,text) VALUES (?,?,?)",
                               arguments: [chunkID, "fixture", text])
                try db.execute(sql: "INSERT INTO global_memory_jobs(source_id,revision,phase) VALUES (?,?,'queued')",
                               arguments: [id, revision])
            }
            try insert("workspace:legacy", providerID: MacIndexedWorkspaceProvider.defaultID,
                       kind: .workspaceFile, revision: legacyRevision, text: "legacy hidden body")
            try insert("workspace:excluded", providerID: MacIndexedWorkspaceProvider.defaultID,
                       kind: .workspaceFile, revision: legacyRevision, text: "excluded hidden body", excluded: true)
            try insert("workspace:current", providerID: MacIndexedWorkspaceProvider.defaultID,
                       kind: .workspaceFile, revision: currentRevision, text: "current visible body")
            try insert("message:ordinary", providerID: "mac.ordinary.v1",
                       kind: .conversationMessage, revision: messageRevision, text: "ordinary conversation body")
            try db.execute(sql: "UPDATE mac_source_control SET last=12345 WHERE id=1")
        }

        try await index.macPrepare()
        try await db.reader { db in
            let sourcesValue1047 = try String.fetchOne(db, sql: "SELECT id FROM global_memory_sources WHERE id='workspace:legacy'")
            #expect(sourcesValue1047 == nil)
            let chunksValue1048 = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM global_memory_chunks WHERE source_id='workspace:legacy'")
            #expect(chunksValue1048 == 0)
            let jobsValue1049 = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM global_memory_jobs WHERE source_id='workspace:legacy'")
            #expect(jobsValue1049 == 0)
            let ftsValue1050 = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM global_memory_fts WHERE global_memory_fts MATCH 'legacy'")
            #expect(ftsValue1050 == 0)
            let ftsValue1051 = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM global_memory_fts WHERE global_memory_fts MATCH 'excluded'")
            #expect(ftsValue1051 == 0)

            let sourcesValue1053 = try Bool.fetchOne(db, sql: "SELECT excluded FROM global_memory_sources WHERE id='workspace:excluded'")
            #expect(sourcesValue1053 == true)
            let sourcesValue1054 = try Bool.fetchOne(db, sql: "SELECT available FROM global_memory_sources WHERE id='workspace:excluded'")
            #expect(sourcesValue1054 == false)
            let sourcesValue1055 = try String.fetchOne(db, sql: "SELECT revision FROM global_memory_sources WHERE id='workspace:excluded'")
            #expect(sourcesValue1055 == "")

            let sourcesValue1057 = try String.fetchOne(db, sql: "SELECT revision FROM global_memory_sources WHERE id='workspace:current'")
            #expect(sourcesValue1057 == currentRevision)
            let sourcesValue1058 = try String.fetchOne(db, sql: "SELECT revision FROM global_memory_sources WHERE id='message:ordinary'")
            #expect(sourcesValue1058 == messageRevision)
            let ftsValue1059 = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM global_memory_fts WHERE global_memory_fts MATCH 'current'")
            #expect(ftsValue1059 == 1)
            let ftsValue1060 = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM global_memory_fts WHERE global_memory_fts MATCH 'ordinary'")
            #expect(ftsValue1060 == 1)
            let mac_source_controlValue1061 = try Double.fetchOne(db, sql: "SELECT last FROM mac_source_control WHERE id=1")
            #expect(mac_source_controlValue1061 == nil)
        }
        // Idempotent on subsequent launches.
        try await index.macPrepare()
        #expect(try await index.status().indexedSources == 2)
        try await db.close()
    }
}
