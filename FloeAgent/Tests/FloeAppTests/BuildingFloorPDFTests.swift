// SPDX-License-Identifier: MPL-2.0
#if canImport(PDFKit)
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import FloeApp

@MainActor
final class BuildingFloorPDFTests: XCTestCase {
    // Plain ASCII objects keep CropBox, its offset, and /Rotate independent of the renderer.
    private func source(_ angles: [Int], crop: String = "30 40 230 140", media: String = "0 0 360 300") -> Data {
        let ids = angles.indices.map { "\($0 + 4) 0 R" }.joined(separator: " ")
        let paint = "0 0 1 rg 0 0 30 300 re f 1 0 0 rg 30 40 60 30 re f\n"
        var objects = ["<< /Type /Catalog /Pages 2 0 R >>",
                       "<< /Type /Pages /Count \(angles.count) /Kids [\(ids)] >>",
                       "<< /Length \(paint.utf8.count) >>\nstream\n\(paint)endstream"]
        for angle in angles {
            objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [\(media)] /CropBox [\(crop)] /Rotate \(angle) /Resources << >> /Contents 3 0 R >>")
        }
        var pdf = "%PDF-1.6\n", xref = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for (index, object) in objects.enumerated() {
            xref += String(format: "%010d 00000 n \n", pdf.utf8.count)
            pdf += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        return Data((pdf + xref + "trailer\n<< /Root 1 0 R /Size \(objects.count + 1) >>\nstartxref\n\(pdf.utf8.count)\n%%EOF\n").utf8)
    }

    private func image(_ data: Data) throws -> CGImage {
        XCTAssertLessThanOrEqual(data.count, 4 * 1024 * 1024)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertLessThanOrEqual(max(image.width, image.height), 3072)
        XCTAssertLessThanOrEqual(image.width * image.height, 8_000_000)
        return image
    }

    private func rgb(_ image: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
        let part = try XCTUnwrap(image.cropping(to: CGRect(x: image.width * x / 10, y: image.height * y / 10,
                                                          width: 1, height: 1)))
        // Compare in the renderer's sRGB space, independent of the host display gamut.
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
        return [bytes[0],bytes[1],bytes[2]]
    }

    func testCropRotationAndWhiteBackground() async throws {
        let data = source([0,90,180,270])
        for index in 0..<4 {
            let result = try await BuildingFloorPDF.render(data, page: index + 1)
            XCTAssertEqual(result.pages, 4)
            let picture = try image(result.image)
            XCTAssertEqual(picture.width, index.isMultiple(of: 2) ? 3072 : 1536)
            XCTAssertEqual(picture.height, index.isMultiple(of: 2) ? 1536 : 3072)
            let corners = try [(1,9),(1,1),(9,1),(9,9)].map { try rgb(picture,$0.0,$0.1) }
            let patch = corners[index]
            XCTAssertTrue(patch[0] > 220 && patch[1] < 40 && patch[2] < 40, "Page \(index + 1): \(corners)")
            for (other, sample) in corners.enumerated() where other != index {
                XCTAssertTrue(sample.allSatisfy { $0 > 240 }, "Page \(index + 1): \(corners)")
            }
            XCTAssertTrue(try rgb(picture,5,5).allSatisfy { $0 > 240 })
        }
    }

    private func rejects(_ data: Data, _ page: Int, _ reason: BuildingFloorPDF.Failure) async {
        do {
            _ = try await BuildingFloorPDF.render(data, page: page)
            XCTFail("Unexpected image")
        } catch let failure as BuildingFloorPDF.Failure {
            XCTAssertEqual(failure, reason)
            XCTAssertFalse(failure.localizedDescription.isEmpty)
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    func testInvalidInputAndBounds() async {
        await rejects(Data(), 1, .invalid)
        await rejects(Data("broken".utf8), 1, .invalid)
        await rejects(source([0]), Int.min, .invalidPage)
        await rejects(source([0]), 2, .invalidPage)
        await rejects(source(Array(repeating: 0, count: 501)), 1, .tooManyPages)
        await rejects(source([0], media: "0 0 250000 300"), 1, .geometry)
        await rejects(Data(count: 32 * 1024 * 1024 + 1), 1, .tooLarge)
    }

    func testEncryptedDocument() async throws {
        let bytes = NSMutableData()
        let sink = try XCTUnwrap(CGDataConsumer(data: bytes))
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let options = [kCGPDFContextUserPassword: "test-only", kCGPDFContextOwnerPassword: "owner-test-only",
                       kCGPDFContextEncryptionKeyLength: 128] as CFDictionary
        let pdf = try XCTUnwrap(CGContext(consumer: sink, mediaBox: &box, options))
        pdf.beginPDFPage(nil)
        pdf.fill(box)
        pdf.endPDFPage()
        pdf.closePDF()
        await rejects(bytes as Data, 1, .encrypted)
    }

    func testSquarePixelBudgetAndOversizedEncoding() async throws {
        let square = try await BuildingFloorPDF.render(source([0],crop: "0 0 250 250"),page: 1)
        let rendered = try image(square.image)
        XCTAssertEqual(rendered.width, rendered.height)
        XCTAssertGreaterThan(rendered.width, 2700)
        let size = 2800
        let canvas = try XCTUnwrap(CGContext(data: nil,width: size,height: size,bitsPerComponent: 8,
                                             bytesPerRow: size * 4,space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt32.self)
        var state: UInt32 = 123
        for i in 0..<(size * size) {
            state = state &* 1664525 &+ 1013904223
            pixels[i] = state
        }
        let noisy = try XCTUnwrap(canvas.makeImage())
        let encoded = try image(BuildingFloorPDF.encode(noisy))
        XCTAssertLessThan(encoded.width, size)
        XCTAssertEqual(encoded.height, encoded.width)
    }

    func testCancellation() async throws {
        let data = source([0])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BuildingFloorPDF.render(data,page: 1)
        }
        do { _ = try await task.value; XCTFail("Cancelled render returned an image") }
        catch is CancellationError { }
    }
}
#endif
