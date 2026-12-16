// SPDX-License-Identifier: MPL-2.0
import Foundation
import CoreGraphics
import CoreText
import FloeElectronicsCore

/// Bake artwork in board millimetres. SCNShape provides the final clip and
/// drill walls, so there are no transparent quads or per-track scene nodes.
struct EDBoardSurface: Sendable {
    let board: EDABoard
    let revision: UInt64
    let definitions: [UUID: EDAFootprintDefinition]
    let bounds: CGRect

    /// Both faces together retain at most 18 MiB of RGBA, regardless of
    /// screen scale, board dimensions or zoom. Release each temporary mask
    /// before generating the next one.
    #if compiler(>=6.2)
    @concurrent
    #endif
    func textures() async -> (front: CGImage?, back: CGImage?) {
        (image(back: false), image(back: true))
    }

    private func image(back: Bool) -> CGImage? {
        guard !Task.isCancelled, bounds.width > 0, bounds.height > 0,
              bounds.width.isFinite, bounds.height.isFinite else { return nil }
        let scale = min(32, 1536 / max(bounds.width, bounds.height))
        let width = max(1, Int(ceil(min(1536, bounds.width * scale))))
        let height = max(1, Int(ceil(min(1536, bounds.height * scale))))
        guard let color = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let mask = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }

        let face = back ? "B." : "F."
        let copper = face + "Cu"
        let opening = face + "Mask"
        let silk = face + "SilkS"
        let masked = board.layers.contains { $0.id == opening && $0.kind == .mask }
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        color.setFillColor(red: 0.37, green: 0.23, blue: 0.11, alpha: 1)
        color.fill(canvas)
        mask.setFillColor(gray: 1, alpha: 1)
        mask.fill(canvas)
        for context in [color, mask] {
            // SceneKit maps board +Y to v=0 and reverses U on the back.
            context.scaleBy(x: (back ? -1 : 1) * CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)
            context.translateBy(x: back ? -bounds.maxX : -bounds.minX, y: -bounds.minY)
            context.setLineCap(.round)
            context.setLineJoin(.round)
        }
        let gold = CGColor(red: 0.97, green: 0.76, blue: 0.36, alpha: 1)
        color.setStrokeColor(gold)
        color.setFillColor(gold)
        mask.setFillColor(gray: 0, alpha: 1)
        mask.setStrokeColor(gray: 0, alpha: 1)

        for zone in board.zones where zone.layer == copper && zone.fillRevision == revision {
            guard !Task.isCancelled else { return nil }
            for polygon in zone.filledPolygons where polygon.count >= 3 {
                color.addLines(between: polygon.map(\.cg))
                color.closePath()
            }
            color.fillPath(using: .evenOdd)
        }
        for track in board.tracks where track.layer == copper && track.points.count > 1 {
            guard !Task.isCancelled else { return nil }
            color.setLineWidth(track.width)
            color.addLines(between: track.points.map(\.cg))
            color.strokePath()
        }
        for via in board.vias where via.startLayer == copper || via.endLayer == copper {
            color.fillEllipse(in: via.position.circle(via.diameter))
            if via.maskLayers?.contains(opening) == true {
                mask.fillEllipse(in: via.position.circle(via.diameter))
            }
        }

        func artwork(silkscreen: Bool) {
            func draw(_ graphics: [EDAGraphic], layers: [EDAGraphicLayerAssignment?]?, at fp: EDAFootprint?) {
                guard let layers, layers.count == graphics.count else { return }
                for (index, graphic) in graphics.enumerated() {
                    guard !Task.isCancelled else { return }
                    guard let layer = layers[index], (layer.kind == .silkscreen) == silkscreen,
                          [.silkscreen, .mask, .copper].contains(layer.kind),
                          let resolved = try? EDAGraphicLayers.resolve(layer, index: index, board: board, footprintSide: fp?.side),
                          [silk, copper, opening].contains(resolved.layerID) else { continue }
                    let context = resolved.layerID == opening ? mask : color
                    context.drawGraphic(graphic, footprint: fp, mirrorText: back != (fp?.side == "B.Cu"))
                }
            }
            draw(board.graphics, layers: board.graphicLayers, at: nil)
            for fp in board.footprints {
                guard !Task.isCancelled else { return }
                guard let definition = definitions[fp.definitionID] else { continue }
                color.saveGState()
                mask.saveGState()
                for context in [color, mask] {
                    context.translateBy(x: fp.position.x, y: fp.position.y)
                    context.rotate(by: fp.angle * .pi / 180)
                    if fp.side == "B.Cu" { context.scaleBy(x: -1, y: 1) }
                }
                if !silkscreen {
                    let relative = back != (fp.side == "B.Cu") ? "B." : "F."
                    for pad in definition.pads {
                        if pad.layers.contains(relative + "Cu") { color.fillPad(pad) }
                        if pad.layers.contains(relative + "Mask") { mask.fillPad(pad) }
                    }
                }
                draw(definition.graphics, layers: definition.graphicLayers, at: fp)
                color.restoreGState()
                mask.restoreGState()
            }
        }
        artwork(silkscreen: false)
        guard !Task.isCancelled else { return nil }
        if masked, let coating = mask.makeImage() {
            color.saveGState()
            color.concatenate(color.ctm.inverted())
            color.clip(to: canvas, mask: coating)
            color.setFillColor(red: 0, green: 0.35, blue: 0.23, alpha: 0.75)
            color.fill(canvas)
            color.restoreGState()
        }
        let ink = CGColor(gray: 0.98, alpha: 1)
        color.setStrokeColor(ink)
        color.setFillColor(ink)
        artwork(silkscreen: true)
        // A blind or one-sided tented via has no through cut in the mesh.
        color.setFillColor(gray: 0.07, alpha: 1)
        for via in board.vias where !via.hasSurfaceThroughHole && (via.startLayer == copper || via.endLayer == copper) {
            if via.maskLayers?.contains(opening) != false { color.fillEllipse(in: via.position.circle(via.drill)) }
        }
        return Task.isCancelled ? nil : color.makeImage()
    }
}

extension EDAVia {
    var hasSurfaceThroughHole: Bool {
        guard (startLayer == "F.Cu" && endLayer == "B.Cu") ||
              (startLayer == "B.Cu" && endLayer == "F.Cu") else { return false }
        guard let maskLayers else { return true }
        return maskLayers.contains("F.Mask") && maskLayers.contains("B.Mask")
    }
}

private extension EDAPoint {
    var cg: CGPoint { CGPoint(x: x, y: y) }
    func circle(_ d: Double) -> CGRect { CGRect(x: x - d/2, y: y - d/2, width: d, height: d) }
}

private extension CGContext {
    func fillPad(_ pad: EDAPad) {
        if pad.shape == .polygon {
            guard let vertices = EDAPolygonPadGeometry.vertices(pad) else { return }
            addLines(between: vertices.map(\.cg))
            closePath()
            fillPath()
            return
        }
        saveGState()
        defer { restoreGState() }
        translateBy(x: pad.position.x, y: pad.position.y)
        rotate(by: pad.angle * .pi / 180)
        let rect = CGRect(x: -pad.size.x/2, y: -pad.size.y/2, width: pad.size.x, height: pad.size.y)
        switch pad.shape {
        case .circle: fillEllipse(in: rect)
        case .rectangle: fill(rect)
        case .roundRectangle, .oval:
            let half = min(rect.width, rect.height) / 2
            guard let radius = pad.shape == .oval ? half : pad.roundRectangleRadius, radius > 0, radius <= half else { return }
            addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            fillPath()
        case .polygon: break
        }
    }

    func drawGraphic(_ graphic: EDAGraphic, footprint: EDAFootprint?, mirrorText: Bool) {
        switch graphic {
        case .line(let a, let b, let width):
            setLineWidth(width)
            strokeLineSegments(between: [a.cg, b.cg])
        case .rectangle(let a, let b, let width):
            stroke(CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized, width: width)
        case .circle(let center, let radius, let width):
            setLineWidth(width)
            strokeEllipse(in: center.circle(2 * radius))
        case .arc(let center, let radius, let start, let sweep, let width):
            setLineWidth(width)
            addArc(center: center.cg, radius: radius, startAngle: start * .pi / 180,
                   endAngle: (start + sweep) * .pi / 180, clockwise: sweep < 0)
            strokePath()
        case .text(let value, let position, let height, let angle):
            let label: String
            if let footprint, ["REF**", "REF***", "${REFERENCE}", "%R"].contains(value), !footprint.reference.isEmpty {
                label = footprint.reference
            } else if let footprint, ["${VALUE}", "%V"].contains(value), !footprint.value.isEmpty {
                label = footprint.value
            } else { label = value }
            guard !label.isEmpty, height > 0 else { return }
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 1, nil)
            let text = NSAttributedString(string: String(label.prefix(256)), attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
            ])
            let line = CTLineCreateWithAttributedString(text)
            let size = height / CTFontGetCapHeight(font)
            saveGState()
            translateBy(x: position.x, y: position.y)
            rotate(by: angle * .pi / 180)
            scaleBy(x: mirrorText ? -size : size, y: size)
            textMatrix = .identity
            textPosition = CGPoint(x: -CTLineGetTypographicBounds(line, nil, nil, nil)/2, y: -CTFontGetCapHeight(font)/2)
            CTLineDraw(line, self)
            restoreGState()
        case .dimension: break
        }
    }
}
