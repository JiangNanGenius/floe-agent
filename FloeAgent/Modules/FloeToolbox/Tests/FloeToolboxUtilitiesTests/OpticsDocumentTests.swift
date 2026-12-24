// SPDX-License-Identifier: MPL-2.0
import CoreGraphics
import Foundation
import Testing
import FloeToolboxUtilities

@Suite struct OpticsDocumentTests {
    private func image(_ n: Int) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 32, height: n * 8, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: CGFloat(n) / 4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 8*n))
        return try #require(context.makeImage())
    }
    @Test func orderedDocumentAndText() throws {
        var doc = OpticsDocument()
        #expect(throws: (any Error).self) { try doc.pdf() }
        for i in 1...3 {
            try doc.append(image(i), items: [.init(kind: .text, payload: "第\(i)页", detail: "Text")])
        }
        let ids = doc.pages.map(\.id)
        #expect(doc.remove(ids[1]) == true)
        #expect(doc.move(ids[2], by: -1) == true)
        let revision = doc.revision
        #expect(!doc.move(ids[1], by: 1) == true)
        #expect(!doc.move(ids[2], by: .min) == true)
        #expect(doc.revision == revision)
        #expect(doc.text == "— 1 —\n第3页\n\n— 2 —\n第1页")
        let bytes = try doc.pdf()
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let pdf = try #require(CGPDFDocument(provider))
        #expect(pdf.numberOfPages == 2)
        #expect(pdf.page(at: 1)?.getBoxRect(.mediaBox).height == 459)
        #expect(pdf.page(at: 2)?.getBoxRect(.mediaBox).height == 153)
    }
    @Test func limitsAndCancellationLeavePagesIntact() async throws {
        var doc = OpticsDocument()
        let first = try image(1)
        for _ in 0..<OpticsScanExport.maximumPages { try doc.append(first, items: []) }
        let saved = doc
        #expect(throws: (any Error).self) { try doc.append(first, items: []) }
        #expect(doc.revision == saved.revision)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try saved.pdf()
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try !doc.pdf().isEmpty)
    }
}
