// SPDX-License-Identifier: MPL-2.0
import Foundation
import CoreGraphics
import PencilKit
import FloeCanvasCore
import FloeDiagramCore
import FloeDiagramExchange

/// Shared stroke/PencilKit filtering for region, selection and scene exports.
/// Whole-page exports pass `clip == nil` and keep every stroke untouched.
enum CanvasScopedInk {
    static func strokes(_ strokes: [CanvasStrokeSnapshot], intersecting clip: CanvasGeometry.Frame?) -> [CanvasStrokeSnapshot] {
        guard let clip else { return strokes }
        let rect = CGRect(x: clip.minX, y: clip.minY, width: clip.size.width, height: clip.size.height)
        return strokes.filter { stroke in
            guard let first = stroke.points.first else { return false }
            var bounds = CGRect(x: first.x, y: first.y, width: 0, height: 0)
            for point in stroke.points.dropFirst() where CanvasExchangeGeometry.isUsableCoordinate(point.x) && CanvasExchangeGeometry.isUsableCoordinate(point.y) {
                bounds = bounds.union(CGRect(x: point.x, y: point.y, width: 0, height: 0))
            }
            return bounds.insetBy(dx: -stroke.width, dy: -stroke.width).intersects(rect)
        }
    }

    static func pencilData(_ data: Data?, intersecting clip: CanvasGeometry.Frame?) -> Data? {
        guard let data, let clip else { return data }
        #if os(macOS)
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        #endif
        guard let drawing = try? PKDrawing(data: data) else { return data }
        let rect = CGRect(x: clip.minX, y: clip.minY, width: clip.size.width, height: clip.size.height)
        let kept = drawing.strokes.filter { $0.renderBounds.intersects(rect) }
        guard !kept.isEmpty else { return nil }
        return PKDrawing(strokes: kept).dataRepresentation()
    }

    static func pencilBounds(_ data: Data?, intersecting clip: CanvasGeometry.Frame?) throws -> (minX: Double, minY: Double, maxX: Double, maxY: Double)? {
        guard let data else { return nil }
        #if os(macOS)
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        #endif
        if let clip {
            guard let filtered = pencilData(data, intersecting: clip) else { return nil }
            guard let rect = try DiagramNativeInk.bounds(filtered) else { return nil }
            let cx = max(Double(rect.x), clip.minX), cy = max(Double(rect.y), clip.minY)
            let maxX = min(Double(rect.maxX), clip.maxX), maxY = min(Double(rect.maxY), clip.maxY)
            guard maxX > cx, maxY > cy else { return nil }
            return (cx, cy, maxX, maxY)
        }
        guard let rect = try DiagramNativeInk.bounds(data) else { return nil }
        return (rect.x, rect.y, rect.maxX, rect.maxY)
    }
}
