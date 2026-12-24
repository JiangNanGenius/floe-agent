// SPDX-License-Identifier: MPL-2.0
import Foundation
import CoreGraphics
import FloeToolboxCore

/// Each page owns its orientation-normalized image and its own recognition results.
public struct OpticsDocument: Sendable {
    public struct Page: Identifiable, Sendable {
        public let id = UUID()
        public let image: CGImage
        public let items: [OpticsScanItem]
    }
    public private(set) var pages: [Page] = []
    public private(set) var revision = UUID()
    private static let maximumBytes = 96 * 1024 * 1024
    public init() {}

    public mutating func append(_ image: CGImage, items: [OpticsScanItem]) throws {
        guard pages.count < OpticsScanExport.maximumPages,
              image.width > 0, image.height > 0, image.width <= 8192, image.height <= 8192,
              image.bytesPerRow > 0, image.bytesPerRow <= Self.maximumBytes / image.height,
              pages.reduce(0, { $0 + $1.image.bytesPerRow * $1.image.height })
                <= Self.maximumBytes - image.bytesPerRow * image.height,
              items.count <= OpticsRecognition.maximumResults,
              items.allSatisfy({ $0.payload.utf8.count <= OpticsRecognition.maximumPayloadCharacters }) else {
            throw ToolboxError.limit("scan pages")
        }
        pages.append(Page(image: image, items: items))
        revision = UUID()
    }

    @discardableResult
    public mutating func move(_ id: UUID, by delta: Int) -> Bool {
        guard delta == -1 || delta == 1, let index = pages.firstIndex(where: { $0.id == id }),
              pages.indices.contains(index + delta) else { return false }
        pages.swapAt(index, index + delta)
        revision = UUID()
        return true
    }

    @discardableResult
    public mutating func remove(_ id: UUID) -> Bool {
        guard let index = pages.firstIndex(where: { $0.id == id }) else { return false }
        pages.remove(at: index)
        revision = UUID()
        return true
    }

    public func pdf() throws -> Data {
        try Task.checkCancellation()
        return try OpticsScanExport.pdf(pages: pages.map(\.image))
    }

    public var text: String? {
        var text = ""
        for (index, page) in pages.enumerated() where !page.items.isEmpty {
            if !text.isEmpty { text += "\n\n" }
            text += "— \(index + 1) —\n"
            text += page.items.map(\.payload).joined(separator: "\n")
            guard text.utf8.count <= OpticsScanExport.maximumTextBytes else { return nil }
        }
        return text.isEmpty ? nil : text
    }
}
