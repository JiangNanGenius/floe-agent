// SPDX-License-Identifier: MPL-2.0
import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import FloeCore
import FloeProviders
@testable import FloeApp

final class RemoteImageCreationTests: XCTestCase {
    // Synthetic pixels only. No Photos permissions, account, or paid request.
    private func fixture(width: Int = 32, frames: Int = 1) throws -> CGImageSource {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let type = frames > 1 ? UTType.gif : UTType.png
        let target = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, frames, nil))
        for _ in 0..<frames {
            CGImageDestinationAddImage(target, image, [kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N"
            ]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(target))
        return try XCTUnwrap(CGImageSourceCreateWithData(data, nil))
    }

    func testReencodedPreviewPreservesAlphaAndOmitsMetadata() throws {
        let reference = try FileImageReference.prepare(fixture(width: 4096))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(reference.data as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 3072)
        XCTAssertEqual(properties[kCGImagePropertyHasAlpha] as? Bool, true)
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        XCTAssertLessThanOrEqual(reference.preview.width, 240)
    }

    func testAnimationIsNotSilentlyReducedToFirstFrame() throws {
        let source = try fixture(frames: 2)
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        XCTAssertThrowsError(try FileImageReference.prepare(source))
    }

    func testEditCannotBecomeTextAfterRemovalOrModelSwitch() throws {
        var batch = FileImageReferences()
        let a = try FileImageReference.prepare(fixture())
        let b = try FileImageReference.prepare(fixture(width: 40))
        XCTAssertFalse(batch.canSend(usingReferences: true, maximum: 2))
        try batch.append(a, maximum: 2)
        try batch.append(b, maximum: 2)
        XCTAssertTrue(batch.canSend(usingReferences: true, maximum: 2))
        XCTAssertFalse(batch.canSend(usingReferences: true, maximum: 1))
        XCTAssertFalse(batch.canSend(usingReferences: false, maximum: 0))
        XCTAssertThrowsError(try batch.append(a, maximum: 2))
        XCTAssertEqual(batch.images.map(\.id), [a.id, b.id])
        batch.remove(a.id)
        XCTAssertTrue(batch.canSend(usingReferences: true, maximum: 1))
        XCTAssertEqual(batch.images.map(\.data), [b.data])
        batch.remove(b.id)
        XCTAssertFalse(batch.canSend(usingReferences: true, maximum: 1))
        XCTAssertTrue(batch.canSend(usingReferences: false, maximum: 0))
    }

    func testOverBudgetAppendLeavesEarlierReferencesIntact() throws {
        var batch = FileImageReferences()
        let image = try FileImageReference.prepare(fixture())
        let full = FileImageReference(data: Data(count: 12 * 1_024 * 1_024), preview: image.preview)
        for _ in 0..<4 { try batch.append(full, maximum: 16) }
        XCTAssertThrowsError(try batch.append(image, maximum: 16))
        XCTAssertEqual(batch.images.count, 4)
    }

    @MainActor
    func testEditingOnlyRouteKeepsOrderAndRejectsStaleConfirmation() throws {
        let provider = ProviderProfile(kind: .openAI, wireProtocol: .openAIChatCompletions,
            baseURL: try XCTUnwrap(URL(string: "https://example.invalid/v1")))
        let model = ModelProfile(providerID: provider.id, remoteModelID: "gpt-image-1",
            displayName: "Reference", limits: .init(contextTokens: 4096, maxOutputTokens: 1),
            capabilities: [.imageEditing], useSurfaces: [.imageGeneration])
        XCTAssertTrue(model.supportsImageGenerationSurface)
        XCTAssertFalse(model.capabilities.contains(.imageGeneration))
        var contract = ImageGenerationPresetResolver.parameterContract(provider: provider, model: model, operation: .edit)
        let route = FilesCenter.RemoteImageModelOption(provider: provider, model: model, contract: contract)
        var batch = FileImageReferences()
        let a = try FileImageReference.prepare(fixture())
        let b = try FileImageReference.prepare(fixture(width: 44))
        try batch.append(a, maximum: contract.maximumReferenceImages)
        try batch.append(b, maximum: contract.maximumReferenceImages)
        let approved = FilesCenter.ConfirmedImageEdit(option: route, references: batch)
        XCTAssertEqual(try approved.payload(for: route), [a.data, b.data])
        XCTAssertThrowsError(try approved.payload(for: nil))
        var changed = provider
        changed.baseURL = try XCTUnwrap(URL(string: "https://changed.invalid/v1"))
        XCTAssertThrowsError(try approved.payload(for: .init(provider: changed, model: model, contract: contract)))
        contract.maximumReferenceImages = 1
        XCTAssertThrowsError(try approved.payload(for: .init(provider: provider, model: model, contract: contract)))
        XCTAssertThrowsError(try FilesCenter.ConfirmedImageEdit(option: route, references: .init()).payload(for: route))
    }
}
