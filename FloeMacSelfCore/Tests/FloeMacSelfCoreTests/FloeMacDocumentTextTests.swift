// SPDX-License-Identifier: MPL-2.0
//
// Synthetic bounded-extraction regression tests for PDF and DOCX attachment
// text. PDF fixtures are rendered by Core Graphics/CoreText, DOCX fixtures
// are hand-built ZIP packages (stored, deflated and data-descriptor forms);
// every test is in-memory or under a fresh 0700 temporary directory. No user
// database, Keychain, provider, network, App, simulator or shared build
// resource is touched. The coordinator runs the canonical SwiftPM target.

import Foundation
import CoreGraphics
import CoreText
import Testing
#if canImport(zlib)
import zlib
#endif
@testable import FloeMacSelfCore

// MARK: - Fixture roots

private func makeDocumentTextRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "floe-mac-document-text-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: root,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    return root
}

// MARK: - PDF fixtures (Core Graphics + CoreText, no AppKit)

private func renderPDF(
    at url: URL,
    lines: [String],
    password: String? = nil
) throws {
    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    var auxiliaryInfo: [CFString: Any] = [:]
    if let password {
        auxiliaryInfo[kCGPDFContextUserPassword] = password
        auxiliaryInfo[kCGPDFContextOwnerPassword] = password
    }
    guard let context = CGContext(
        url as CFURL,
        mediaBox: &mediaBox,
        auxiliaryInfo as CFDictionary
    ) else {
        throw CocoaError(.fileWriteUnsupportedScheme)
    }
    context.beginPDFPage(nil)
    if !lines.isEmpty {
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        var y: CGFloat = 740
        for line in lines {
            let attributed = NSAttributedString(
                string: line,
                attributes: [.font: font]
            )
            let textLine = CTLineCreateWithAttributedString(attributed)
            context.textPosition = CGPoint(x: 50, y: y)
            CTLineDraw(textLine, context)
            y -= 28
        }
    } else {
        // A drawn-but-text-less page: a "scanned" page with no text layer.
        context.setFillColor(gray: 0.2, alpha: 1)
        context.fill(CGRect(x: 40, y: 40, width: 532, height: 712))
    }
    context.endPDFPage()
    context.closePDF()
}

// MARK: - DOCX fixtures (hand-built bounded ZIP)

private struct ZipEntrySpec {
    var name: String
    var data: [UInt8]
    var method: UInt16
    /// Emit the standard data-descriptor form: bit 3 set, zero local CRC and
    /// sizes, and a signatured descriptor after the payload.
    var usesDataDescriptor = false
    /// Override the declared uncompressed size in both headers (zip-bomb).
    var declaredSize: Int?
    /// Override the recorded CRC (corruption tests).
    var crcOverride: UInt32?
    /// Force general-purpose flag bits (encryption-refusal tests).
    var flagsOverride: UInt16?
}

private let fixtureCRCTable: [UInt32] = (0..<256).map { value -> UInt32 in
    var crc = UInt32(value)
    for _ in 0..<8 {
        crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1
    }
    return crc
}

private func fixtureCRC32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xffff_ffff
    for byte in bytes {
        crc = (crc >> 8) ^ fixtureCRCTable[Int((crc ^ UInt32(byte)) & 0xff)]
    }
    return crc ^ 0xffff_ffff
}

#if canImport(zlib)
/// Raw-DEFLATE (window bits -15) compression through the bundled zlib, the
/// exact store form ZIP method 8 uses.
private func fixtureDeflate(_ bytes: [UInt8]) -> [UInt8] {
    precondition(!bytes.isEmpty)
    var stream = z_stream()
    precondition(
        deflateInit2_(
            &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -15, 8,
            Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK
    )
    var output = [UInt8](repeating: 0, count: max(64, bytes.count + bytes.count / 2 + 64))
    let capacity = output.count
    let written: Int = output.withUnsafeMutableBytes { destination in
        bytes.withUnsafeBytes { source in
            stream.next_in = UnsafeMutablePointer<Bytef>(
                mutating: source.baseAddress!.assumingMemoryBound(to: Bytef.self))
            stream.avail_in = uInt(bytes.count)
            stream.next_out = destination.baseAddress!.assumingMemoryBound(to: Bytef.self)
            stream.avail_out = uInt(capacity)
            _ = deflate(&stream, Z_FINISH)
            return Int(stream.total_out)
        }
    }
    deflateEnd(&stream)
    precondition(written > 0)
    return Array(output.prefix(written))
}
#endif

private func fixtureZip(_ entries: [ZipEntrySpec]) -> Data {
    func appendUInt16(_ value: UInt16, to array: inout [UInt8]) {
        array.append(UInt8(value & 0xff))
        array.append(UInt8(value >> 8))
    }
    func appendUInt32(_ value: UInt32, to array: inout [UInt8]) {
        for shift in [0, 8, 16, 24] {
            array.append(UInt8((value >> shift) & 0xff))
        }
    }
    var output: [UInt8] = []
    var central: [UInt8] = []
    for entry in entries {
        let crc = entry.crcOverride ?? fixtureCRC32(entry.data)
        let stored: [UInt8]
        let method: UInt16
        if entry.method == 8 {
            stored = fixtureDeflate(entry.data)
            method = 8
        } else {
            stored = entry.data
            method = 0
        }
        let declared = UInt32(entry.declaredSize ?? entry.data.count)
        let flags = entry.flagsOverride ?? (entry.usesDataDescriptor ? 0x0008 : 0)
        let localOffset = UInt32(output.count)

        appendUInt32(0x0403_4b50, to: &output) // local file header
        appendUInt16(20, to: &output) // version needed
        appendUInt16(flags, to: &output)
        appendUInt16(method, to: &output)
        appendUInt16(0, to: &output) // modification time
        appendUInt16(0, to: &output) // modification date
        appendUInt32(entry.usesDataDescriptor ? 0 : crc, to: &output)
        appendUInt32(entry.usesDataDescriptor ? 0 : UInt32(stored.count), to: &output)
        appendUInt32(entry.usesDataDescriptor ? 0 : declared, to: &output)
        appendUInt16(UInt16(entry.name.utf8.count), to: &output)
        appendUInt16(0, to: &output) // extra length
        output.append(contentsOf: entry.name.utf8)
        output.append(contentsOf: stored)
        if entry.usesDataDescriptor {
            appendUInt32(0x0807_4b50, to: &output) // data descriptor signature
            appendUInt32(crc, to: &output)
            appendUInt32(UInt32(stored.count), to: &output)
            appendUInt32(declared, to: &output)
        }

        appendUInt32(0x0201_4b50, to: &central) // central directory entry
        appendUInt16(20, to: &central) // version made by
        appendUInt16(20, to: &central) // version needed
        appendUInt16(flags, to: &central)
        appendUInt16(method, to: &central)
        appendUInt16(0, to: &central) // modification time
        appendUInt16(0, to: &central) // modification date
        appendUInt32(crc, to: &central)
        appendUInt32(UInt32(stored.count), to: &central)
        appendUInt32(declared, to: &central)
        appendUInt16(UInt16(entry.name.utf8.count), to: &central)
        appendUInt16(0, to: &central) // extra length
        appendUInt16(0, to: &central) // comment length
        appendUInt16(0, to: &central) // disk number
        appendUInt16(0, to: &central) // internal attributes
        appendUInt32(0, to: &central) // external attributes
        appendUInt32(localOffset, to: &central)
        central.append(contentsOf: entry.name.utf8)
    }
    let directoryOffset = UInt32(output.count)
    output.append(contentsOf: central)
    appendUInt32(0x0605_4b50, to: &output) // end of central directory
    appendUInt16(0, to: &output) // disk number
    appendUInt16(0, to: &output) // central directory disk
    appendUInt16(UInt16(entries.count), to: &output)
    appendUInt16(UInt16(entries.count), to: &output)
    appendUInt32(UInt32(central.count), to: &output)
    appendUInt32(directoryOffset, to: &output)
    appendUInt16(0, to: &output) // comment length
    return Data(output)
}

private let fixtureWordNamespace =
    "http://schemas.openxmlformats.org/wordprocessingml/2006/main"

private func fixtureDocumentXML(paragraphs: [String]) -> String {
    let body = paragraphs
        .map { "<w:p><w:r><w:t xml:space=\"preserve\">\($0)</w:t></w:r></w:p>" }
        .joined()
    return #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
        + "<w:document xmlns:w=\"\(fixtureWordNamespace)\">"
        + "<w:body>\(body)</w:body></w:document>"
}

private func makeDOCX(paragraphs: [String], method: UInt16) -> Data {
    fixtureZip([
        ZipEntrySpec(
            name: "[Content_Types].xml",
            data: Array("<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"/>".utf8),
            method: 0
        ),
        ZipEntrySpec(
            name: "word/document.xml",
            data: Array(fixtureDocumentXML(paragraphs: paragraphs).utf8),
            method: method
        ),
    ])
}

// MARK: - Suite

@Suite("Bounded PDF and DOCX attachment text extraction")
struct FloeMacDocumentTextTests {

    // MARK: PDF

    @Test("Text-layer PDF yields its page text within the budget")
    func pdfTextLayerExtracts() throws {
        let root = try makeDocumentTextRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("text.pdf")
        try renderPDF(at: url, lines: ["Floe Mac PDF fixture", "second readable line"])
        let pdf = try Data(contentsOf: url)
        let text = try FloeMacDocumentText.extract(pdf, type: .pdf, limit: 10_000)
        #expect(text.contains("Floe Mac PDF fixture"))
        #expect(text.contains("second readable line"))
        #expect(text.count <= 10_000)
    }

    @Test("PDF extraction throws limitExceeded when the budget is smaller than the text")
    func pdfHonorsLimit() throws {
        let root = try makeDocumentTextRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("limited.pdf")
        try renderPDF(at: url, lines: ["A reasonably long PDF line for the limit test"])
        let pdf = try Data(contentsOf: url)
        #expect(throws: FloeMacDocumentTextError.limitExceeded) {
            _ = try FloeMacDocumentText.extract(pdf, type: .pdf, limit: 10)
        }
    }

    @Test("Scanned (text-less) PDF reports no readable text")
    func pdfScannedHasNoText() throws {
        let root = try makeDocumentTextRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("scanned.pdf")
        try renderPDF(at: url, lines: [])
        let pdf = try Data(contentsOf: url)
        #expect(throws: FloeMacDocumentTextError.noReadableText) {
            _ = try FloeMacDocumentText.extract(pdf, type: .pdf, limit: 10_000)
        }
    }

    @Test("Password-protected PDF reports no readable text")
    func pdfEncryptedHasNoText() throws {
        let root = try makeDocumentTextRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("encrypted.pdf")
        try renderPDF(
            at: url,
            lines: ["secret fixture line"],
            password: "fixture-password"
        )
        let pdf = try Data(contentsOf: url)
        #expect(throws: FloeMacDocumentTextError.noReadableText) {
            _ = try FloeMacDocumentText.extract(pdf, type: .pdf, limit: 10_000)
        }
    }

    @Test("Malformed and wrong-magic PDF bytes are malformed")
    func pdfMalformedThrows() throws {
        #expect(throws: FloeMacDocumentTextError.malformedDocument) {
            _ = try FloeMacDocumentText.extract(
                Data("%PDF-1.4\nnot a real cross-reference".utf8),
                type: .pdf,
                limit: 10_000
            )
        }
        #expect(throws: FloeMacDocumentTextError.malformedDocument) {
            _ = try FloeMacDocumentText.extract(
                Data("plain text, not a pdf".utf8),
                type: .pdf,
                limit: 10_000
            )
        }
    }

    // MARK: DOCX

    @Test("Stored DOCX extracts paragraph text in order")
    func docxStoredExtracts() throws {
        let docx = makeDOCX(paragraphs: ["First paragraph", "Second paragraph"], method: 0)
        let text = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        #expect(text == "First paragraph\nSecond paragraph")
    }

    @Test("Deflated DOCX extracts paragraph text including non-ASCII")
    func docxDeflatedExtracts() throws {
        let docx = makeDOCX(paragraphs: ["Floe 文档 fixture", "tail line"], method: 8)
        let text = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        #expect(text.contains("Floe 文档 fixture"))
        #expect(text.hasSuffix("tail line"))
    }

    @Test("Data-descriptor DOCX (streaming writer form) extracts")
    func docxDataDescriptorExtracts() throws {
        let xml = fixtureDocumentXML(paragraphs: ["streamed paragraph"])
        let docx = fixtureZip([
            ZipEntrySpec(
                name: "word/document.xml",
                data: Array(xml.utf8),
                method: 8,
                usesDataDescriptor: true
            ),
        ])
        let text = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        #expect(text == "streamed paragraph")
    }

    @Test("DOCX honors an exact character budget and rejects one less")
    func docxHonorsLimit() throws {
        let docx = makeDOCX(paragraphs: ["First", "Second"], method: 8)
        // Joined text is exactly "First\nSecond" (12 characters).
        let exact = try FloeMacDocumentText.extract(docx, type: .docx, limit: 12)
        #expect(exact == "First\nSecond")
        #expect(throws: FloeMacDocumentTextError.limitExceeded) {
            _ = try FloeMacDocumentText.extract(docx, type: .docx, limit: 11)
        }
    }

    @Test("DOCX without a word/document.xml member is malformed")
    func docxMissingMemberThrows() throws {
        let docx = fixtureZip([
            ZipEntrySpec(
                name: "[Content_Types].xml",
                data: Array("<Types/>".utf8),
                method: 0
            ),
        ])
        #expect(throws: FloeMacDocumentTextError.malformedDocument) {
            _ = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        }
    }

    @Test("DOCX with a DOCTYPE or entity declaration is refused")
    func docxExternalEntitiesRejected() throws {
        let xml = #"<?xml version="1.0"?>"#
            + "<w:document xmlns:w=\"\(fixtureWordNamespace)\"><w:body><w:p><w:r>"
            + "<w:t>&xxe;</w:t></w:r></w:p></w:body></w:document>"
        let docx = fixtureZip([
            ZipEntrySpec(name: "word/document.xml", data: Array(xml.utf8), method: 0),
        ])
        #expect(throws: FloeMacDocumentTextError.malformedDocument) {
            _ = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        }
    }

    @Test("DOCX whose declared member size breaks the expansion caps is oversized")
    func docxZipBombRejected() throws {
        let xml = fixtureDocumentXML(paragraphs: ["tiny real payload"])
        var spec = ZipEntrySpec(
            name: "word/document.xml",
            data: Array(xml.utf8),
            method: 8
        )
        spec.declaredSize = 512 * 1_024 * 1_024
        let docx = fixtureZip([spec])
        #expect(throws: FloeMacDocumentTextError.oversizedDocument) {
            _ = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        }
    }

    @Test("DOCX with duplicate word/document.xml members is malformed")
    func docxDuplicateMemberThrows() throws {
        let xml = fixtureDocumentXML(paragraphs: ["one"])
        let docx = fixtureZip([
            ZipEntrySpec(name: "word/document.xml", data: Array(xml.utf8), method: 0),
            ZipEntrySpec(name: "word/document.xml", data: Array(xml.utf8), method: 0),
        ])
        #expect(throws: FloeMacDocumentTextError.malformedDocument) {
            _ = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        }
    }

    @Test("DOCX with an encrypted member is refused")
    func docxEncryptedMemberRejected() throws {
        let xml = fixtureDocumentXML(paragraphs: ["one"])
        var spec = ZipEntrySpec(
            name: "word/document.xml",
            data: Array(xml.utf8),
            method: 0
        )
        spec.flagsOverride = 0x0001
        let docx = fixtureZip([spec])
        #expect(throws: FloeMacDocumentTextError.malformedDocument) {
            _ = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        }
    }

    @Test("DOCX with a traversal member name is refused")
    func docxTraversalMemberRejected() throws {
        let xml = fixtureDocumentXML(paragraphs: ["one"])
        let docx = fixtureZip([
            ZipEntrySpec(name: "../word/document.xml", data: Array(xml.utf8), method: 0),
        ])
        #expect(throws: FloeMacDocumentTextError.malformedDocument) {
            _ = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        }
    }

    @Test("DOCX with a CRC mismatch is malformed")
    func docxCRCMismatchRejected() throws {
        let xml = fixtureDocumentXML(paragraphs: ["corrupt me"])
        var spec = ZipEntrySpec(
            name: "word/document.xml",
            data: Array(xml.utf8),
            method: 0
        )
        spec.crcOverride = 0xdead_beef
        let docx = fixtureZip([spec])
        #expect(throws: FloeMacDocumentTextError.malformedDocument) {
            _ = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        }
    }

    @Test("DOCX whose body has no text runs reports no readable text")
    func docxEmptyBodyHasNoText() throws {
        let xml = "<w:document xmlns:w=\"\(fixtureWordNamespace)\"><w:body></w:body></w:document>"
        let docx = fixtureZip([
            ZipEntrySpec(name: "word/document.xml", data: Array(xml.utf8), method: 0),
        ])
        #expect(throws: FloeMacDocumentTextError.noReadableText) {
            _ = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        }
    }

    @Test("DOCX capturing CDATA text runs")
    func docxCapturesCDATA() throws {
        let xml = #"<?xml version="1.0"?>"#
            + "<w:document xmlns:w=\"\(fixtureWordNamespace)\"><w:body><w:p><w:r>"
            + "<w:t><![CDATA[cdata fixture text]]></w:t></w:r></w:p></w:body></w:document>"
        let docx = fixtureZip([
            ZipEntrySpec(name: "word/document.xml", data: Array(xml.utf8), method: 0),
        ])
        let text = try FloeMacDocumentText.extract(docx, type: .docx, limit: 10_000)
        #expect(text == "cdata fixture text")
    }

    @Test("Non-positive extraction budget is invalid for both kinds")
    func invalidLimitThrows() throws {
        #expect(throws: FloeMacDocumentTextError.invalidLimit) {
            _ = try FloeMacDocumentText.extract(Data("x".utf8), type: .docx, limit: 0)
        }
        #expect(throws: FloeMacDocumentTextError.invalidLimit) {
            _ = try FloeMacDocumentText.extract(Data("%PDF-".utf8), type: .pdf, limit: -1)
        }
    }

    @Test("Truncated DOCX bytes are malformed")
    func docxMalformedThrows() throws {
        let full = makeDOCX(paragraphs: ["hello"], method: 8)
        let truncated = full.prefix(24)
        #expect(throws: FloeMacDocumentTextError.malformedDocument) {
            _ = try FloeMacDocumentText.extract(Data(truncated), type: .docx, limit: 10_000)
        }
        #expect(throws: FloeMacDocumentTextError.malformedDocument) {
            _ = try FloeMacDocumentText.extract(
                Data([0x50, 0x4b, 0x03, 0x04, 0, 0, 0, 0]),
                type: .docx,
                limit: 10_000
            )
        }
    }
}

// MARK: - Office body projection & verified editable-copy fixtures (iPad 425 parity)

private let fixtureSpreadsheetNamespace =
    "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let fixtureOfficeRelNamespace =
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

private func makeOfficeDOCX(paragraphs: [String], header: String? = nil, footer: String? = nil) -> Data {
    var entries = [
        ZipEntrySpec(name: "[Content_Types].xml", data: Array("<Types/>".utf8), method: 8),
        ZipEntrySpec(
            name: "word/document.xml",
            data: Array(fixtureDocumentXML(paragraphs: paragraphs).replacingOccurrences(
                of: "<w:body><w:p>", with: "<w:body><w:p><w:pPr><w:pStyle w:val=\"Title\"/></w:pPr>").utf8),
            method: 8
        ),
    ]
    if let header {
        let xml = "<w:hdr xmlns:w=\"\(fixtureWordNamespace)\"><w:p><w:r><w:t>\(header)</w:t></w:r></w:p></w:hdr>"
        entries.append(ZipEntrySpec(name: "word/header1.xml", data: Array(xml.utf8), method: 8))
    }
    if let footer {
        let xml = "<w:ftr xmlns:w=\"\(fixtureWordNamespace)\"><w:p><w:r><w:t>\(footer)</w:t></w:r></w:p></w:ftr>"
        entries.append(ZipEntrySpec(name: "word/footer1.xml", data: Array(xml.utf8), method: 0))
    }
    return fixtureZip(entries)
}

private func makeOfficeXLSX(includeRelationships: Bool = true) -> Data {
    let workbook = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
        + "<workbook xmlns=\"\(fixtureSpreadsheetNamespace)\" xmlns:r=\"\(fixtureOfficeRelNamespace)\"><sheets>"
        + "<sheet name=\"Public\" sheetId=\"1\" r:id=\"rId1\"/>"
        + "<sheet name=\"Secret\" sheetId=\"2\" state=\"hidden\" r:id=\"rId2\"/>"
        + "<sheet name=\"VerySecret\" sheetId=\"3\" state=\"veryHidden\" r:id=\"rId3\"/>"
        + "</sheets></workbook>"
    let rels = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
        + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
        + "<Relationship Id=\"rId1\" Type=\"\(fixtureOfficeRelNamespace)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
        + "<Relationship Id=\"rId2\" Type=\"\(fixtureOfficeRelNamespace)/worksheet\" Target=\"worksheets/sheet2.xml\"/>"
        + "<Relationship Id=\"rId3\" Type=\"\(fixtureOfficeRelNamespace)/worksheet\" Target=\"worksheets/sheet3.xml\"/>"
        + "</Relationships>"
    let sheet1 = "<worksheet xmlns=\"\(fixtureSpreadsheetNamespace)\">"
        + "<cols><col min=\"3\" max=\"3\" hidden=\"1\"/></cols><sheetData>"
        + "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>Visible A1</t></is></c>"
        + "<c r=\"C1\" t=\"inlineStr\"><is><t>Hidden Col C</t></is></c>"
        + "<c r=\"D1\" t=\"s\"><v>0</v></c></row>"
        + "<row r=\"2\" hidden=\"1\"><c r=\"A2\" t=\"inlineStr\"><is><t>Hidden Row A2</t></is></c></row>"
        + "<row r=\"3\"><c r=\"B3\"><v>42</v></c></row>"
        + "</sheetData></worksheet>"
    func hiddenSheet(_ text: String) -> String {
        "<worksheet xmlns=\"\(fixtureSpreadsheetNamespace)\"><sheetData>"
            + "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>\(text)</t></is></c></row>"
            + "</sheetData></worksheet>"
    }
    let shared = "<sst xmlns=\"\(fixtureSpreadsheetNamespace)\"><si><t>Shared Visible</t></si></sst>"
    var entries = [
        ZipEntrySpec(name: "[Content_Types].xml", data: Array("<Types/>".utf8), method: 0),
        ZipEntrySpec(name: "xl/workbook.xml", data: Array(workbook.utf8), method: 8),
        ZipEntrySpec(name: "xl/sharedStrings.xml", data: Array(shared.utf8), method: 8),
        ZipEntrySpec(name: "xl/worksheets/sheet1.xml", data: Array(sheet1.utf8), method: 8),
        ZipEntrySpec(name: "xl/worksheets/sheet2.xml", data: Array(hiddenSheet("Hidden Sheet Cell").utf8), method: 8),
        ZipEntrySpec(name: "xl/worksheets/sheet3.xml", data: Array(hiddenSheet("Very Hidden Cell").utf8), method: 8),
    ]
    if includeRelationships {
        entries.append(ZipEntrySpec(name: "xl/_rels/workbook.xml.rels", data: Array(rels.utf8), method: 8))
    }
    return fixtureZip(entries)
}

private func makeOfficePPTX() -> Data {
    let drawing = "http://schemas.openxmlformats.org/drawingml/2006/main"
    func slide(_ text: String) -> String {
        "<p:sld xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\" xmlns:a=\"\(drawing)\">"
            + "<p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>\(text)</a:t></a:r></a:p>"
            + "</p:txBody></p:sp></p:spTree></p:cSld></p:sld>"
    }
    return fixtureZip([
        ZipEntrySpec(name: "ppt/slides/slide1.xml", data: Array(slide("Slide One Title").utf8), method: 8),
        ZipEntrySpec(name: "ppt/slides/slide2.xml", data: Array(slide("Slide Two Body").utf8), method: 8),
        ZipEntrySpec(name: "ppt/notesSlides/notesSlide1.xml", data: Array(slide("Private Speaker Notes").utf8), method: 8),
    ])
}

// MARK: - Office projection & copy suite

@Suite("Mac Office visible-body projection and verified editable copies")
struct FloeMacOfficeProjectionTests {

    @Test("Workbook projection omits hidden and unresolved cells and refuses writes to them")
    func workbookProjectionMatchesIPadVisibleCellContract() throws {
        let part = "xl/worksheets/sheet1.xml", hidden = "xl/worksheets/sheet2.xml"
        let sheets = [
            OfficeWorkbookSheetPreview(
                name: "Public", visibility: .visible, target: part, section: "Sheet 1",
                hiddenRows: [2], hiddenColumnSpans: [.init(first: 3, last: Int.max)]
            ),
            OfficeWorkbookSheetPreview(name: "Hidden", visibility: .veryHidden, target: hidden, section: "Sheet 2"),
        ]
        let ids = [part + "|c|A1", part + "|c|B2", part + "|c|C1", part + "|c|A2", hidden + "|c|A1"]
        var snapshot = OfficeDocumentSnapshot(
            kind: .workbook,
            fields: ids.map { OfficeEditableField(id: $0, section: "", label: "", text: $0) },
            packageEntries: 4,
            packageBytes: 256,
            sha256: String(repeating: "a", count: 64),
            workbookPreview: .init(sheets: sheets)
        )
        let page = try FloeMacOfficeProjection.project(snapshot, fileName: "QA.xlsx", updates: [part + "|c|B1": "new"])
        #expect(page.partial && page.sheets.count == 1 && page.savedOnly)
        #expect(page.fields.map(\.id) == [ids[0]])
        #expect(!page.allowsCell("XFD1048576", inSheet: part)) // Hidden span C through XFD.
        #expect(page.allowsCell("B1048576", inSheet: part))
        for invalid in ["XFE1", "A1048577", "A0", "A01", "a1", "B2", "C1"] {
            #expect(!page.allowsCell(invalid, inSheet: part), "\(invalid) must not be creatable/visible")
        }
        for id in ids.dropFirst() {
            #expect(throws: FloeMacOfficeError.invalidUpdate, "\(id) must be refused") {
                _ = try FloeMacOfficeProjection.project(snapshot, fileName: "QA.xlsx", updates: [id: "hidden"])
            }
        }
        snapshot.workbookPreview = nil
        let unresolved = try FloeMacOfficeProjection.project(snapshot, fileName: "QA.xlsx", updates: [:])
        #expect(unresolved.partial && unresolved.fields.isEmpty && unresolved.sheets.isEmpty)
        #expect(throws: FloeMacOfficeError.invalidUpdate) {
            _ = try FloeMacOfficeProjection.project(snapshot, fileName: "QA.xlsx", updates: [ids[0]: "x"])
        }
        // Duplicate field IDs and a missing revision fail closed.
        var duplicate = snapshot
        duplicate.workbookPreview = .init(sheets: [sheets[0]])
        duplicate.fields = [ids[0], ids[0]].map { OfficeEditableField(id: $0, section: "", label: "", text: "x") }
        #expect(throws: FloeMacOfficeError.invalidUpdate) {
            _ = try FloeMacOfficeProjection.project(duplicate, fileName: "QA.xlsx")
        }
        duplicate.sha256 = nil
        #expect(throws: FloeMacOfficeError.changedDocument) {
            _ = try FloeMacOfficeProjection.project(duplicate, fileName: "QA.xlsx")
        }
    }

    @Test("DOCX body reads paragraphs, headers and footers; verified copy preserves original")
    func docxBodyReadAndVerifiedCopyPreservesOriginal() throws {
        let root = try makeDocumentTextRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Plan.docx")
        let output = root.appendingPathComponent("Plan copy.docx")
        try makeOfficeDOCX(
            paragraphs: ["Quarterly Plan", "Visible body paragraph", ""],
            header: "Header Text",
            footer: "Footer Text"
        ).write(to: source, options: .withoutOverwriting)
        let originalBytes = try Data(contentsOf: source)
        let page = try FloeMacOfficeProjection.inspect(url: source)
        #expect(page.format == "docx" && !page.partial && page.fields.count == 4)
        #expect(page.fields.map(\.label).contains("Title"))
        let body = try page.bodyText(limit: 10_000)
        #expect(body.contains("Quarterly Plan"))
        #expect(body.contains("Visible body paragraph"))
        #expect(body.contains("Header Text") && body.contains("Footer Text"))

        let reopened = try FloeMacOfficeProjection.writeVerifiedCopy(
            sourceURL: source, outputURL: output, fileName: source.lastPathComponent,
            updates: ["word/document.xml|p|1": "已更新正文 Updated"], expectedSHA256: page.revision
        )
        #expect(try Data(contentsOf: source) == originalBytes, "Original DOCX bytes must be untouched")
        #expect(reopened.revision != page.revision)
        #expect(try reopened.bodyText(limit: 10_000).contains("已更新正文 Updated"))
        #expect(try reopened.bodyText(limit: 10_000).contains("Quarterly Plan"))

        // In-place writes, no-op edits and stale revisions fail closed.
        #expect(throws: FloeMacOfficeError.invalidUpdate) {
            try FloeMacOfficeProjection.writeVerifiedCopy(
                sourceURL: source, outputURL: source, fileName: source.lastPathComponent,
                updates: ["word/document.xml|p|1": "nope"], expectedSHA256: page.revision
            )
        }
        #expect(throws: FloeMacOfficeError.invalidUpdate) {
            try FloeMacOfficeProjection.writeVerifiedCopy(
                sourceURL: source, outputURL: root.appendingPathComponent("Noop.docx"),
                fileName: source.lastPathComponent,
                updates: ["word/document.xml|p|1": "Visible body paragraph"], expectedSHA256: page.revision
            )
        }
        try makeOfficeDOCX(paragraphs: ["External replacement"]).write(to: source, options: .atomic)
        let externalBytes = try Data(contentsOf: source)
        let blocked = root.appendingPathComponent("Blocked.docx")
        #expect(throws: FloeMacOfficeError.changedDocument) {
            try FloeMacOfficeProjection.writeVerifiedCopy(
                sourceURL: source, outputURL: blocked, fileName: source.lastPathComponent,
                updates: ["word/document.xml|p|0": "Stale"], expectedSHA256: page.revision
            )
        }
        #expect(!FileManager.default.fileExists(atPath: blocked.path))
        #expect(try Data(contentsOf: source) == externalBytes)
    }

    @Test("XLSX copy edits visible cells and creates visible cells while refusing hidden ones")
    func xlsxVisibleCellsEditAndHiddenCellsRefuse() throws {
        let root = try makeDocumentTextRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Book.xlsx")
        let output = root.appendingPathComponent("Book copy.xlsx")
        try makeOfficeXLSX().write(to: source, options: .withoutOverwriting)
        let originalBytes = try Data(contentsOf: source)
        let page = try FloeMacOfficeProjection.inspect(url: source)
        let part = "xl/worksheets/sheet1.xml"
        #expect(page.partial)
        #expect(page.sheets.map(\.name) == ["Public"])
        #expect(page.fields.map(\.id) == [part + "|c|A1", part + "|c|D1", part + "|c|B3"])
        let text = try page.bodyText(limit: 10_000)
        #expect(text.contains("Visible A1") && text.contains("Shared Visible") && text.contains("42"))
        for hidden in ["Hidden Col C", "Hidden Row A2", "Hidden Sheet Cell", "Very Hidden Cell"] {
            #expect(!text.contains(hidden), "Hidden workbook content must not be surfaced")
        }

        let reopened = try FloeMacOfficeProjection.writeVerifiedCopy(
            sourceURL: source, outputURL: output, fileName: source.lastPathComponent,
            updates: [part + "|c|A1": "Edited A1", part + "|c|B4": "99"],
            expectedSHA256: page.revision
        )
        #expect(try Data(contentsOf: source) == originalBytes, "Original XLSX bytes must be untouched")
        let values = Dictionary(uniqueKeysWithValues: reopened.fields.map { ($0.id, $0.text) })
        #expect(values[part + "|c|A1"] == "Edited A1")
        #expect(values[part + "|c|B4"] == "99")
        #expect(values[part + "|c|B3"] == "42")
        #expect(reopened.allowsCell("B4", inSheet: part), "Visible B4 remains a valid visible cell")

        for hiddenUpdate in [
            [part + "|c|C1": "x"],
            [part + "|c|A2": "x"],
            ["xl/worksheets/sheet2.xml|c|A1": "x"],
            [part + "|c|C9": "new hidden col"],
        ] {
            let blocked = root.appendingPathComponent("Blocked-\(UUID().uuidString).xlsx")
            #expect(throws: FloeMacOfficeError.invalidUpdate) {
                try FloeMacOfficeProjection.writeVerifiedCopy(
                    sourceURL: source, outputURL: blocked, fileName: source.lastPathComponent,
                    updates: hiddenUpdate, expectedSHA256: page.revision
                )
            }
            #expect(!FileManager.default.fileExists(atPath: blocked.path))
        }
        #expect(try Data(contentsOf: source) == originalBytes)
    }

    @Test("XLSX without resolvable relationships surfaces no cells and refuses edits")
    func xlsxUnresolvedRelationshipsFailClosed() throws {
        let root = try makeDocumentTextRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Broken.xlsx")
        try makeOfficeXLSX(includeRelationships: false).write(to: source, options: .withoutOverwriting)
        let page = try FloeMacOfficeProjection.inspect(url: source)
        #expect(page.partial && page.fields.isEmpty && page.sheets.isEmpty)
        #expect(throws: FloeMacOfficeError.noReadableText) { _ = try page.bodyText(limit: 100) }
        #expect(throws: FloeMacOfficeError.invalidUpdate) {
            try FloeMacOfficeProjection.writeVerifiedCopy(
                sourceURL: source, outputURL: root.appendingPathComponent("Out.xlsx"),
                fileName: source.lastPathComponent,
                updates: ["xl/worksheets/sheet1.xml|c|A1": "x"], expectedSHA256: page.revision
            )
        }
    }

    @Test("PPTX surfaces slide text without speaker notes and preserves the original")
    func pptxSurfacesSlideTextWithoutNotes() throws {
        let root = try makeDocumentTextRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Deck.pptx")
        let output = root.appendingPathComponent("Deck copy.pptx")
        try makeOfficePPTX().write(to: source, options: .withoutOverwriting)
        let originalBytes = try Data(contentsOf: source)
        let page = try FloeMacOfficeProjection.inspect(url: source)
        #expect(page.partial && page.fields.count == 2)
        let text = try page.bodyText(limit: 10_000)
        #expect(text.contains("Slide One Title") && text.contains("Slide Two Body"))
        #expect(!text.contains("Private Speaker Notes"))

        let reopened = try FloeMacOfficeProjection.writeVerifiedCopy(
            sourceURL: source, outputURL: output, fileName: source.lastPathComponent,
            updates: ["ppt/slides/slide2.xml|p|0": "Updated Slide"], expectedSHA256: page.revision
        )
        #expect(try Data(contentsOf: source) == originalBytes)
        #expect(try reopened.bodyText(limit: 10_000).contains("Updated Slide"))
        #expect(throws: FloeMacOfficeError.invalidUpdate) {
            try FloeMacOfficeProjection.writeVerifiedCopy(
                sourceURL: source, outputURL: root.appendingPathComponent("Notes.pptx"),
                fileName: source.lastPathComponent,
                updates: ["ppt/notesSlides/notesSlide1.xml|p|0": "leak"], expectedSHA256: page.revision
            )
        }
    }

    @Test("Office body text enforces exact character budgets")
    func officeBodyTextHonorsBudget() throws {
        let snapshot = OfficeDocumentSnapshot(
            kind: .word,
            fields: [
                OfficeEditableField(id: "word/document.xml|p|0", section: "Document", label: "Text 1", text: "First"),
                OfficeEditableField(id: "word/document.xml|p|1", section: "Document", label: "Text 2", text: "Second"),
            ],
            packageEntries: 2,
            packageBytes: 128,
            sha256: String(repeating: "b", count: 64)
        )
        let page = try FloeMacOfficeProjection.project(snapshot, fileName: "note.docx")
        #expect(try page.bodyText(limit: 12) == "First\nSecond")
        #expect(throws: FloeMacOfficeError.limitExceeded) { _ = try page.bodyText(limit: 11) }
        #expect(throws: FloeMacOfficeError.limitExceeded) { _ = try page.bodyText(limit: 0) }
        #expect(page.changedUpdates(["word/document.xml|p|0": "First"]).isEmpty)
        #expect(page.changedUpdates(["word/document.xml|p|0": "First!", "word/document.xml|p|1": "Second"])
            == ["word/document.xml|p|0": "First!"])
    }
}
