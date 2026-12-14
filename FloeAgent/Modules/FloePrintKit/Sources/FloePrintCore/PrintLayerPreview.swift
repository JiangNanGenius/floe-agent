// SPDX-License-Identifier: MPL-2.0
import Foundation

public struct PrintPathSegment: Sendable {
    public enum Kind: String, Sendable { case shell, infill, support, travel, extrusion }
    public let start: [Float], end: [Float]
    public let kind: Kind
}
public struct PrintPathLayer: Sendable, Identifiable {
    public let id: Int
    public let z: Double
    public let segments: [PrintPathSegment]
}
public struct PrintGCodePreview: Sendable {
    public let layers: [PrintPathLayer]
    public let summary: GCodeSummary
    public let movementSeconds: Double
    public let hasUnknownFeed: Bool
    public let kinds: Set<PrintPathSegment.Kind>
    public let truncated: Bool

    /// Preview the validated output bytes; neither the source mesh nor a
    /// synthetic clipping plane stands in for actual extrusion paths.
    /// G0/G1 linear moves plus G2/G3 arcs (XY IJ or R centres, helical Z
    /// interpolation and P repeats) are tessellated into bounded segments.
    public static func read(_ data: Data, maximumSegments: Int = 500_000) throws -> Self {
        guard (1...500_000).contains(maximumSegments) else { throw PrintError.sizeLimit }
        var seconds = 0.0, count = 0, truncated = false
        var hasUnknownFeed = false, kinds = Set<PrintPathSegment.Kind>()
        var paths: [Int64: [PrintPathSegment]] = [:], currentZ: Int64?
        let summary = try GCodeInspector.inspect(data) { move in
            let start = move.start, end = move.end
            let dz = end[2] - start[2]
            if move.feed > 0 {
                // Compute the true helical length independently of the
                // display tessellation budget, even after truncation.
                let planar = move.arc.map { abs($0.radius * $0.sweep) } ?? hypot(end[0] - start[0], end[1] - start[1])
                let elapsed = hypot(planar, dz) / move.feed * 60
                guard elapsed.isFinite, seconds + elapsed < 1e12 else { throw PrintError.invalidArtifact }
                seconds += elapsed
            } else { hasUnknownFeed = true }
            if move.kind != .travel {
                let key = Int64((end[2] * 10_000).rounded())
                currentZ = key
                if paths[key] == nil { paths[key] = [] }
            }
            guard let z = currentZ else { return }
            kinds.insert(move.kind)
            func emit(_ a: [Double], _ b: [Double]) {
                paths[z, default: []].append(.init(start: a.map(Float.init), end: b.map(Float.init), kind: move.kind))
                count += 1
            }
            guard count < maximumSegments else { truncated = true; return }
            if let arc = move.arc {
                let steps = max(1, min(720, Int((abs(arc.sweep) / (.pi / 18)).rounded(.up))))
                var previous = start
                for step in 1...steps {
                    guard count < maximumSegments else { truncated = true; return }
                    let fraction = Double(step) / Double(steps)
                    let angle = arc.startAngle + arc.sweep * fraction
                    let point = step == steps ? end : [arc.centerX + arc.radius * cos(angle),
                        arc.centerY + arc.radius * sin(angle), start[2] + dz * fraction]
                    emit(previous, point)
                    previous = point
                }
            } else { emit(start, end) }
        }
        let layers = paths.keys.sorted().enumerated().map { index, z in
            PrintPathLayer(id: index, z: Double(z) / 10_000, segments: paths[z] ?? [])
        }
        return Self(layers: layers, summary: summary, movementSeconds: seconds,
                    hasUnknownFeed: hasUnknownFeed, kinds: kinds, truncated: truncated)
    }
}

public struct PrintCTBLayer: Sendable {
    public let width: Int, height: Int
    public let z: Float
    public let pixels: Data
}

/// Bounded CTB v3 layer decoding for the format emitted by the pinned
/// Kiri:Moto adapter. Upstream MIT notice remains bundled with that component.
public struct PrintCTBPreview: Sendable {
    public let header: CTBHeader
    private let data: Data
    public init(data: Data) throws { let owned = Data(data); header = try CTBHeader.inspect(owned); self.data = owned }
    public func layer(_ index: Int) throws -> PrintCTBLayer {
        guard (0..<header.layerCount).contains(index), header.widthPixels * header.heightPixels <= 16_777_216 else { throw PrintError.sizeLimit }
        func u32(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        let entry = Int(u32(0x40)) + index * 36, offset = Int(u32(entry + 12)), length = Int(u32(entry + 16))
        guard offset <= data.count, length <= data.count - offset else { throw PrintError.invalidArtifact }
        var bytes = Array(data[offset..<offset + length])
        let seed = u32(0x64)
        if seed != 0 {
            let initial = seed &* 0x2d83cdac &+ 0xd8a83423
            var key = (UInt32(index) &* 0x1e1530cd &+ 0xec3d47cd) &* initial
            for i in bytes.indices {
                bytes[i] ^= UInt8(truncatingIfNeeded: key >> (8 * (i % 4)))
                if i % 4 == 3 { key = key &+ initial }
            }
        }
        var pixels = [UInt8](repeating: 0, count: header.widthPixels * header.heightPixels), cursor = 0, output = 0
        while cursor < bytes.count, output < pixels.count {
            try Task.checkCancellation()
            let code = bytes[cursor]; cursor += 1
            var count = 1
            if code & 0x80 != 0 {
                guard cursor < bytes.count else { throw PrintError.invalidArtifact }
                let first = bytes[cursor]; cursor += 1
                let extra: Int
                if first & 0x80 == 0 { count = Int(first); extra = 0 }
                else if first & 0xc0 == 0x80 { count = Int(first & 0x3f); extra = 1 }
                else if first & 0xe0 == 0xc0 { count = Int(first & 0x1f); extra = 2 }
                else if first & 0xf0 == 0xe0 { count = Int(first & 0x0f); extra = 3 }
                else { throw PrintError.invalidArtifact }
                guard extra <= bytes.count - cursor else { throw PrintError.invalidArtifact }
                for _ in 0..<extra { count = count << 8 | Int(bytes[cursor]); cursor += 1 }
            }
            guard count > 0, count <= pixels.count - output else { throw PrintError.invalidArtifact }
            let value: UInt8 = code & 0x7f == 0 ? 0 : (code & 0x7f) << 1 | 1
            for i in output..<output + count { pixels[i] = value }; output += count
        }
        guard output == pixels.count, cursor == bytes.count else { throw PrintError.invalidArtifact }
        return .init(width: header.widthPixels, height: header.heightPixels,
            z: Float(bitPattern: u32(entry)), pixels: Data(pixels))
    }
}
