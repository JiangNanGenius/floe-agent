// SPDX-License-Identifier: MPL-2.0
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import FloeCanvasCore

/// Verified single-region / selection / scene export bound to an exact canvas
/// revision and page. Never widens a stale or missing target to the whole page.
public struct CanvasRegionExport: Sendable, Hashable {
    public enum Format: String, Codable, Sendable, CaseIterable {
        case pdf, png, svg
        public var exchangeFormat: CanvasExchangeFormat {
            switch self { case .pdf: return .pdf; case .png: return .png; case .svg: return .svg }
        }
    }
    public enum Failure: Error, Equatable, Sendable {
        case changed
        case targetMissing
        case unreadable
    }

    public var canvasID: UUID
    public var revision: Int64
    public var pageID: UUID
    public var scope: CanvasExportScope
    public var format: Format
    public var appearance: CanvasRenderAppearance

    public init(canvasID: UUID, revision: Int64, pageID: UUID, scope: CanvasExportScope,
                format: Format, appearance: CanvasRenderAppearance = .light) {
        self.canvasID = canvasID; self.revision = revision; self.pageID = pageID
        self.scope = scope; self.format = format; self.appearance = appearance
    }

    public static func region(canvasID: UUID, revision: Int64, pageID: UUID, regionID: UUID,
                              format: Format, appearance: CanvasRenderAppearance = .light) -> Self {
        .init(canvasID: canvasID, revision: revision, pageID: pageID, scope: .region(regionID), format: format, appearance: appearance)
    }

    @MainActor
    public func render(snapshot: CanvasSnapshot, assetResolver: (any CanvasAssetResolver)? = nil) async throws -> CanvasExchangeOutput {
        guard snapshot.id == canvasID, snapshot.revision == revision else { throw Failure.changed }
        guard let page = snapshot.pages.first(where: { $0.id == pageID }) else { throw Failure.targetMissing }
        switch scope {
        case .region(let id):
            guard page.regions.contains(where: { $0.id == id }) else { throw Failure.targetMissing }
        case .selection(let ids):
            guard !ids.isEmpty, ids.isSubset(of: Set(page.nodes.map(\.id))) else { throw Failure.targetMissing }
        case .scene(let id):
            guard page.scenes.contains(where: { $0.id == id }) else { throw Failure.targetMissing }
        case .wholePage:
            break
        }
        let output = try await CanvasExchange.export(snapshot, format: format.exchangeFormat, options: .init(
            pageID: pageID, assetResolver: assetResolver, scope: scope,
            regionPresentation: .expandedContents, appearance: appearance))
        guard output.files.count == 1, let file = output.files.first, !file.data.isEmpty else { throw Failure.unreadable }
        try Self.verify(file.data, format: format)
        return output
    }

    public static func verify(_ data: Data, format: Format) throws {
        switch format {
        case .pdf:
            guard data.starts(with: Data("%PDF-".utf8)),
                  let provider = CGDataProvider(data: data as CFData),
                  let document = CGPDFDocument(provider), document.numberOfPages == 1,
                  let page = document.page(at: 1) else { throw Failure.unreadable }
            let box = page.getBoxRect(.mediaBox)
            guard box.width > 0, box.height > 0, box.width.isFinite, box.height.isFinite else { throw Failure.unreadable }
        case .png:
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= CanvasExchangeLimits.maxRasterDimension,
                  height <= CanvasExchangeLimits.maxRasterDimension else { throw Failure.unreadable }
        case .svg:
            guard let text = String(data: data, encoding: .utf8), text.contains("<svg"), text.contains("viewBox=") else {
                throw Failure.unreadable
            }
        }
    }
}
