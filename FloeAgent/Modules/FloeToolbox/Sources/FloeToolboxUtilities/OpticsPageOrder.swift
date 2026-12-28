// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Common scan limits and per-page PDF geometry. No image or encoder dependency.
public enum OpticsPageLayout {
    public static let maximumPages = 24
    static let maximumBytes = 96 * 1024 * 1024

    public static func mediaBox(width: Int, height: Int) -> (width: Double, height: Double) {
        let ratio = Double(height) / Double(max(1, width))
        return (612, max(1, 612 * ratio))
    }
}

/// A value snapshot. The owner supplies immutable page geometry and retains its
/// own payload (a decoded image on Apple, dimensions only in the desktop host).
public struct OpticsPageOrder<Page: Identifiable & Sendable>: Sendable where Page.ID == UUID {
    public private(set) var pages: [Page] = []
    public private(set) var revision = UUID()
    public typealias Geometry = (width: Int, height: Int, bytesPerRow: Int)
    private let geometry: @Sendable (Page) -> Geometry

    public init(geometry: @escaping @Sendable (Page) -> Geometry) {
        self.geometry = geometry
    }

    @discardableResult
    public mutating func append(_ page: Page) -> Bool {
        guard pages.count < OpticsPageLayout.maximumPages,
              !pages.contains(where: { $0.id == page.id }) else { return false }
        var remaining = OpticsPageLayout.maximumBytes
        for entry in pages + [page] {
            let size = geometry(entry)
            guard (1...8192).contains(size.width), (1...8192).contains(size.height),
                  size.bytesPerRow > 0, size.bytesPerRow <= remaining / size.height else { return false }
            remaining -= size.bytesPerRow * size.height
        }
        pages.append(page)
        revision = UUID()
        return true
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
}
