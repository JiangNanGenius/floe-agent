// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeToolboxUtilities

// One ordered pipe per toolbox. Only oriented image dimensions and view events
// cross it. The client retains all pixels, files, picker and export ownership.
private enum PhotoFailure: String, Error { case invalid, stale, unavailable }

private struct PhotoEvent: Decodable {
    enum Op: String, Decodable {
        case image, viewport, fit, down, move, up, cancel, zoom
        case mode, unit, apply, undo, clear, recalibrate, read, csv
    }
    let op: Op
    let imageID: UUID
    let width, height: Int?
    let viewWidth, viewHeight, x, y, factor: Double?
    let mode: String?
    let unit: PhotoUnit?
    let value: String?

    func validate(_ data: Data) throws {
        let fields: [String]
        switch op {
        case .image: fields = ["width","height","viewWidth","viewHeight","mode","unit"]
        case .viewport: fields = ["viewWidth","viewHeight"]
        case .down, .move, .up: fields = ["x","y"]
        case .zoom: fields = ["x","y","factor"]
        case .mode: fields = ["mode"]
        case .unit: fields = ["unit"]
        case .apply: fields = ["value"]
        default: fields = []
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == Set(fields + ["op","imageID"]),
              !object.values.contains(where: { $0 is NSNull }) else { throw PhotoFailure.invalid }
    }

    func point() throws -> PhotoPoint {
        guard let x, let y, abs(x) <= 1_000_000, abs(y) <= 1_000_000 else { throw PhotoFailure.invalid }
        return PhotoPoint(x,y)
    }
    func viewport() throws -> PhotoPoint {
        guard let viewWidth, let viewHeight, (1...65536).contains(viewWidth),
              (1...65536).contains(viewHeight) else { throw PhotoFailure.invalid }
        return PhotoPoint(viewWidth,viewHeight)
    }
}

struct PhotoMeasureSession {
    private struct Gesture {
        let original: PhotoMeasureStore
        let transform: PhotoViewTransform
        let handle: UUID?
        var previous: PhotoPoint
        var dragged = false
    }
    private var gesture: Gesture?
    private var store = PhotoMeasureStore()
    private var imagePixels: PhotoPoint
    private var viewSize: PhotoPoint
    private var transform: PhotoViewTransform
    private var mode: PhotoMeasureMode
    private var unit: PhotoUnit

    private init(_ event: PhotoEvent) throws {
        guard let width = event.width, let height = event.height,
              (1...4096).contains(width), (1...4096).contains(height), width * height <= 8_000_000,
              let mode = PhotoMeasureMode(rawValue: event.mode ?? ""), let unit = event.unit else {
            throw PhotoFailure.invalid
        }
        imagePixels = PhotoPoint(Double(width),Double(height))
        viewSize = try event.viewport()
        guard let fit = PhotoViewTransform.fitting(imageSize: imagePixels, into: viewSize) else {
            throw PhotoFailure.invalid
        }
        transform = fit
        self.mode = mode
        self.unit = unit
        store.beginImage(event.imageID)
    }

    // Match MacPhotoMeasureModel: keep the image position under the viewport
    // centre on resize, and resolve the nearest handle in logical screen units.
    private mutating func resize(_ size: PhotoPoint, fitOnly: Bool) throws {
        guard let fit = PhotoViewTransform.fitting(imageSize: imagePixels, into: size),
              let prior = PhotoViewTransform.fitting(imageSize: imagePixels, into: viewSize) else {
            throw PhotoFailure.invalid
        }
        if fitOnly {
            transform = fit
        } else if viewSize != size {
            let zoom = max(1, transform.scale / prior.scale)
            let scale = min(fit.scale * zoom, max(fit.scale, 64))
            let focus = transform.imagePoint(fromView: PhotoPoint(viewSize.x / 2, viewSize.y / 2))
            let offset = PhotoPoint(size.x / 2 - focus.x * scale, size.y / 2 - focus.y * scale)
            transform = (PhotoViewTransform(scale: scale, offset: offset) ?? fit)
                .clampedPan(imageSize: imagePixels, viewSize: size)
        }
        viewSize = size
    }

    private func hit(_ at: PhotoPoint) -> UUID? {
        var best: (UUID,Double)?
        for p in store.referencePoints + store.vertices {
            guard let d = PhotoMeasurementMath.distance(transform.viewPoint(fromImage: p.position), at),
                  d <= 26, d < (best?.1 ?? .infinity) else { continue }
            best = (p.id,d)
        }
        return best?.0
    }

    private mutating func drag(_ point: PhotoPoint, end: Bool) throws {
        guard var g = gesture else { throw PhotoFailure.stale }
        let raw = transform.imagePoint(fromView: point)
        if let id = g.handle {
            let bounded = PhotoPoint(min(max(raw.x,0),imagePixels.x), min(max(raw.y,0),imagePixels.y))
            if point != g.previous {
                if store.referencePoints.contains(where: { $0.id == id }) {
                    try store.moveReferencePoint(id: id, to: bounded)
                } else { try store.moveVertex(id: id, to: bounded) }
            }
        } else {
            let delta = PhotoPoint(point.x - g.previous.x,point.y - g.previous.y)
            if abs(delta.x) + abs(delta.y) > 0.5 {
                guard let next = transform.panned(by: delta) else { throw PhotoFailure.invalid }
                transform = next.clampedPan(imageSize: imagePixels, viewSize: viewSize)
                g.dragged = true
            }
            if end && !g.dragged && hit(point) == nil && raw.x >= 0 && raw.x <= imagePixels.x &&
                raw.y >= 0 && raw.y <= imagePixels.y {
                if store.isCalibrated { try store.addVertex(raw) }
                else { try store.addReferencePoint(raw) }
            }
        }
        g.previous = point
        gesture = end ? nil : g
    }

    private mutating func cancel() {
        if let g = gesture {
            store = g.original
            transform = g.transform
            gesture = nil
        }
    }

    private mutating func apply(_ e: PhotoEvent) throws {
        guard e.imageID == store.imageID else { throw PhotoFailure.stale }
        if gesture != nil && ![.move,.up,.cancel,.read].contains(e.op) { throw PhotoFailure.unavailable }
        switch e.op {
        case .viewport: try resize(e.viewport(), fitOnly: false)
        case .fit: try resize(viewSize, fitOnly: true)
        case .down:
            let p = try e.point()
            guard (0...viewSize.x).contains(p.x), (0...viewSize.y).contains(p.y) else { throw PhotoFailure.invalid }
            gesture = Gesture(original: store, transform: transform, handle: hit(p), previous: p)
        case .move, .up: try drag(e.point(), end: e.op == .up)
        case .cancel: cancel()
        case .zoom:
            guard let factor = e.factor, let next = transform.zoomed(by: factor, anchor: try e.point())
            else { throw PhotoFailure.invalid }
            transform = next.clampedPan(imageSize: imagePixels, viewSize: viewSize)
        case .mode:
            guard let next = PhotoMeasureMode(rawValue: e.mode ?? "") else { throw PhotoFailure.invalid }
            mode = next
        case .unit:
            guard let next = e.unit else { throw PhotoFailure.invalid }
            unit = next
        case .apply:
            let text = (e.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = text.contains(".") ? text : text.replacingOccurrences(of: ",", with: ".")
            guard let value = Double(normalized), value.isFinite else { throw PhotoMeasurementError.invalidLength }
            try store.applyCalibration(value: value, unit: unit)
        case .undo: store.undo()
        case .clear: store.clearVertices()
        case .recalibrate: store.reset()
        case .read, .csv: break
        case .image: throw PhotoFailure.stale
        }
    }

    private typealias Fields = [String: Any]
    private func xy(_ p: PhotoPoint) -> Fields { ["x":p.x,"y":p.y] }
    private func point(_ p: PhotoMeasurePoint) -> Fields {
        ["id":p.id.uuidString,"position":xy(p.position),"role":p.role.rawValue]
    }
    private func angleText(_ angle: Double) -> String {
        String(format: "%.1f°", locale: Locale(identifier: "en_US_POSIX"), angle)
    }

    // MacPhotoMeasureModel's image-space layout feeds both renderers. Use the
    // original readout even when only a prefix of the angle triples is complete.
    private func primitives(_ r: PhotoMeasureReadout) -> [Fields] {
        var values: [Fields] = []
        func line(_ a: PhotoPoint, _ b: PhotoPoint, _ role: String = "vertex") {
            values.append(["kind":"segment","a":xy(a),"b":xy(b),"role":role])
        }
        func label(_ p: PhotoPoint, _ text: String) {
            values.append(["kind":"label","a":xy(p),"text":text,"role":"vertex"])
        }
        func mark(_ p: PhotoMeasurePoint) {
            values.append(["kind":"marker","a":xy(p.position),"role":p.role.rawValue])
        }
        let reference = store.referencePoints
        if reference.count == 2 { line(reference[0].position,reference[1].position,"reference") }
        reference.forEach(mark)
        guard r.hasCalibration else { return values }
        let vertices = store.vertices.map(\.position)
        switch mode {
        case .length:
            for (i,meters) in r.segmentLengths.enumerated() {
                let a = vertices[i], b = vertices[i+1]
                line(a,b)
                label(PhotoPoint((a.x+b.x)/2,(a.y+b.y)/2),unit.format(meters))
            }
        case .area:
            if vertices.count >= 3 {
                for i in vertices.indices { line(vertices[i],vertices[(i+1) % vertices.count]) }
                if let area = r.area {
                    let n = Double(vertices.count)
                    let center = PhotoPoint(vertices.reduce(0) { $0 + $1.x } / n,vertices.reduce(0) { $0 + $1.y } / n)
                    label(center,unit.areaFormat(area))
                }
            }
        case .angle:
            for i in stride(from: 0, to: vertices.count, by: 3) where i+2 < vertices.count {
                let a = vertices[i], b = vertices[i+1], c = vertices[i+2]
                line(b,a)
                line(b,c)
                if let angle = PhotoMeasurementMath.angle(vertex: b, first: a, second: c) {
                    label(b,angleText(angle))
                }
            }
        }
        store.vertices.forEach(mark)
        return values
    }

    private func frame(csv: Bool) throws -> String {
        guard let imageID = store.imageID else { throw PhotoFailure.stale }
        let r = PhotoMeasurementMath.readout(mode: mode,vertices: store.vertices,calibration: store.calibration)
        let table = gesture == nil ? store.measurementCSV(mode: mode,unit: unit) : nil
        var labels: Fields = [:]
        var values: Fields = ["pointCount":r.pointCount,"hasCalibration":r.hasCalibration,
                              "segmentLengthsPixels":r.segmentLengthsPixels,"totalPixels":r.totalPixels,
                              "angles":r.angles,"segmentLengths":r.segmentLengths]
        if let c = store.calibration {
            let locale = Locale(identifier: "en_US_POSIX")
            labels["lengthMeters"] = String(format: "%.1f mm",locale: locale,c.lengthMeters * 1000)
            labels["metersPerPixel"] = String(format: "%.5f mm",locale: locale,c.metersPerPixel * 1000)
            labels["angles"] = r.angles.map(angleText)
            labels["segmentLengths"] = r.segmentLengths.map(unit.format)
            if mode == .length && r.pointCount > 1 {
                values["total"] = r.total
                if r.total > 0 { labels["total"] = unit.format(r.total) }
            }
            if let area = r.area {
                values["area"] = area
                values["areaSquarePixels"] = r.areaSquarePixels
                labels["area"] = unit.areaFormat(area)
            }
        }
        var out: Fields = [
            "imageID":imageID.uuidString, "mode":mode.rawValue, "unit":unit.rawValue,
            "transform":["scale":transform.scale,"offset":xy(transform.offset)] as Fields,
            "referencePoints":store.referencePoints.map(point), "vertices":store.vertices.map(point),
            "hasCalibration":r.hasCalibration,"readout":values,"labels":labels,"primitives":primitives(r),
            "canExportPNG":r.hasCalibration && gesture == nil,"canExportCSV":table != nil
        ]
        if csv {
            guard let table else { throw PhotoFailure.unavailable }
            out["csv"] = table
        }
        let data = try JSONSerialization.data(withJSONObject: out)
        guard data.count < 512 * 1024 else { throw PhotoFailure.invalid }
        return String(decoding: data,as: UTF8.self)
    }

    static func run(_ writer: StdoutWriter) {
        writer.writeLine(#"{"v":1,"op":"photoMeasure","event":"ready"}"#)
        var session: Self?
        var images = Set<UUID>()
        var pending = Data()
        while true {
            while !pending.contains(10) {
                let chunk = FileHandle.standardInput.availableData
                if chunk.isEmpty { return }
                pending.append(chunk)
                guard pending.count <= 4097 else { writer.writeLine(#"{"error":"invalid"}"#); return }
            }
            guard pending.firstIndex(of: 10) == pending.endIndex - 1 else {
                writer.writeLine(#"{"error":"invalid"}"#)
                return
            }
            defer { pending.removeAll(keepingCapacity: true) }
            var reason = PhotoFailure.invalid.rawValue
            do {
                let event = try JSONDecoder().decode(PhotoEvent.self, from: pending)
                try event.validate(pending)
                var next: Self
                if event.op == .image {
                    guard !images.contains(event.imageID) else { throw PhotoFailure.stale }
                    guard images.count < 4096 else { throw PhotoFailure.unavailable }
                    next = try Self(event)
                } else {
                    guard let active = session else { throw PhotoFailure.stale }
                    next = active
                    try next.apply(event)
                }
                let reply = try next.frame(csv: event.op == .csv)
                session = next
                if event.op == .image { images.insert(event.imageID) }
                writer.writeLine(reply)
                continue
            } catch let error as PhotoMeasurementError {
                reason = String(describing: error)
                session?.cancel()
            } catch let error as PhotoFailure {
                reason = error.rawValue
            } catch {}
            writer.writeLine(#"{"error":"\#(reason)"}"#)
        }
    }
}
