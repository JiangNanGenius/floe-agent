// SPDX-License-Identifier: MPL-2.0
import XCTest
import CoreGraphics
import FloeToolboxUtilities
@testable import FloeMacMediaCore

@MainActor final class MacScanOrderTests: XCTestCase {
    private func png(_ n: Int) throws -> Data {
        let image = try XCTUnwrap(MacTestFixtures.textImage("Page \(n)", width: 320, height: 80 * n))
        return try MacTestFixtures.pngData(for: image)
    }

    func testRealWriteRetryAndOrder() async throws {
        let root = try MacTestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = MacScannerDraftOwner()
        let ticket = owner.appear()
        let original = root.appendingPathComponent("1.png")
        let input = try png(1)
        try input.write(to: original, options: .withoutOverwriting)
        try owner.addImage(MacFileImageReader.readImageData(at: original), source: .imported, ticket: ticket)
        for i in 2...3 { try owner.addImage(png(i), source: .imported, ticket: ticket) }
        let ids = owner.pages.map(\.id)
        let prior = try await owner.preparePDF(ticket: ticket)
        try owner.removePage(ids[1], ticket: ticket)
        try owner.movePage(ids[2], by: -1, ticket: ticket)
        let rev = owner.currentRevision
        let target = root.appendingPathComponent("pages.pdf")
        XCTAssertThrowsError(try owner.commitExport(prior, to: target))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertThrowsError(try owner.movePage(ids[2], by: -1, ticket: ticket))
        XCTAssertThrowsError(try owner.movePage(ids[2], by: .max, ticket: ticket))
        XCTAssertThrowsError(try owner.addImage(Data([1,2,3]), source: .imported, ticket: ticket))
        XCTAssertEqual(owner.currentRevision, rev)
        let collision = try await owner.preparePDF(ticket: ticket)
        try owner.commitExport(collision, to: original)
        await MacTestFixtures.waitUntil { !owner.hasPendingWork }
        XCTAssertEqual(owner.lastReceipt?.outcome, .failed)
        XCTAssertEqual(try Data(contentsOf: original), input)
        XCTAssertEqual(owner.pages.map(\.id), [ids[2], ids[0]])
        let stale = try await owner.preparePDF(ticket: ticket)
        owner.disappear()
        let next = owner.appear()
        XCTAssertThrowsError(try owner.commitExport(stale, to: target))
        let request = try await owner.preparePDF(ticket: next)
        try owner.commitExport(request, to: target)
        await MacTestFixtures.waitUntil { !owner.hasPendingWork }
        XCTAssertEqual(owner.lastReceipt?.outcome, .committed)
        XCTAssertEqual(owner.lastReceipt?.revision, rev)
        let doc = try XCTUnwrap(CGPDFDocument(target as CFURL))
        XCTAssertEqual(doc.numberOfPages, 2)
        for (index, n) in [3,1].enumerated() {
            let page = try XCTUnwrap(doc.page(at: index + 1))
            XCTAssertEqual(page.getBoxRect(.mediaBox).height, CGFloat(153 * n), accuracy: 0.1)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["1.png", "pages.pdf"])
    }

    func testRecognitionTracksPageIdentity() async throws {
        let session = MacScanSession(testingCompleteTextRecognizer: { page in
            [OpticsScanItem(kind: .text, payload: "第\(page.pixelHeight / 80)页", detail: "text")]
        })
        for i in 1...3 {
            let page = try session.addPage(OpticsImageDecoder.decode(png(i)), source: .imported)
            _ = await session.recognizePage(id: page.id)
        }
        session.removePage(id: session.pages[1].id)
        try session.movePage(id: session.pages[1].id, by: -1)
        XCTAssertEqual(session.results.map(\.payload), ["第3页", "第1页"])
        XCTAssertEqual(session.exportableText, "— 1 —\n第3页\n\n— 2 —\n第1页")
    }
}
