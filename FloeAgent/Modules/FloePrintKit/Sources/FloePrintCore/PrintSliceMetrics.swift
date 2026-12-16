// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Durable material and time quantities measured from the actual verified
/// slice bytes, never inferred from mesh volume or bounding boxes.
public struct PrintSliceMetrics: Codable, Sendable, Equatable {
    public let format: PrintFormat
    public let layerCount: Int
    /// FDM extruded filament length in millimetres.
    public let filamentMM: Double?
    public let extrusionMoves: Int?
    /// FDM motion time at known feed rates (excludes warmup, pauses and unknown-feed moves).
    public let motionSeconds: Double?
    public let hasUnknownFeed: Bool
    /// FDM: complete motion estimate when every move has a feed rate.
    /// Resin: header exposure time (bottom + regular layers; excludes lift/retract).
    public let estimatedSeconds: Double?

    public init(format: PrintFormat, layerCount: Int, filamentMM: Double?, extrusionMoves: Int?,
                motionSeconds: Double?, hasUnknownFeed: Bool, estimatedSeconds: Double?) {
        self.format = format
        self.layerCount = layerCount
        self.filamentMM = filamentMM
        self.extrusionMoves = extrusionMoves
        self.motionSeconds = motionSeconds
        self.hasUnknownFeed = hasUnknownFeed
        self.estimatedSeconds = estimatedSeconds
    }

    public static func measure(data: Data, preset: PrintPreset) throws -> PrintSliceMetrics {
        try measure(data: data, format: preset.format)
    }

    public static func measure(data: Data, format: PrintFormat) throws -> PrintSliceMetrics {
        try Task.checkCancellation()
        switch format {
        case .gcode:
            var seconds = 0.0
            var unknownFeed = false
            let summary = try GCodeInspector.inspect(data) { move in
                if move.feed > 0 {
                    let planar = move.arc.map { abs($0.radius * $0.sweep) }
                        ?? hypot(move.end[0] - move.start[0], move.end[1] - move.start[1])
                    let elapsed = hypot(planar, move.end[2] - move.start[2]) / move.feed * 60
                    guard elapsed.isFinite, seconds + elapsed < 1e12 else { throw PrintError.invalidArtifact }
                    seconds += elapsed
                } else {
                    unknownFeed = true
                }
            }
            return PrintSliceMetrics(format: format, layerCount: summary.layerCount,
                                     filamentMM: summary.filamentMM, extrusionMoves: summary.extrusionMoves,
                                     motionSeconds: seconds > 0 ? seconds : nil, hasUnknownFeed: unknownFeed,
                                     estimatedSeconds: !unknownFeed && seconds > 0 ? seconds : nil)
        case .ctbV3:
            let header = try CTBHeader.inspect(data)
            let bottom = min(max(0, header.bottomLayers), header.layerCount)
            let exposure = Double(bottom) * Double(header.bottomExposureSeconds)
                + Double(header.layerCount - bottom) * Double(header.exposureSeconds)
            guard exposure.isFinite, exposure >= 0 else { throw PrintError.invalidArtifact }
            return PrintSliceMetrics(format: format, layerCount: header.layerCount,
                                     filamentMM: nil, extrusionMoves: nil, motionSeconds: nil,
                                     hasUnknownFeed: false, estimatedSeconds: exposure)
        }
    }
}
