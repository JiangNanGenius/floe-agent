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
    private var order = OpticsPageOrder<Page> { page in
        (page.image.width, page.image.height, page.image.bytesPerRow)
    }
    public var pages: [Page] { order.pages }
    public var revision: UUID { order.revision }
    public init() {}

    public mutating func append(_ image: CGImage, items: [OpticsScanItem]) throws {
        guard items.count <= OpticsRecognition.maximumResults,
              items.allSatisfy({ $0.payload.utf8.count <= OpticsRecognition.maximumPayloadCharacters }),
              order.append(Page(image: image, items: items)) else {
            throw ToolboxError.limit("scan pages")
        }
    }

    @discardableResult
    public mutating func move(_ id: UUID, by delta: Int) -> Bool {
        order.move(id, by: delta)
    }

    @discardableResult
    public mutating func remove(_ id: UUID) -> Bool {
        order.remove(id)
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
