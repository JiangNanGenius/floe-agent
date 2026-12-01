// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Foreground guidance state for one route. Coordinates are local metres.
public struct ToolboxRouteProgress: Sendable {
    public struct Point: Sendable, Equatable {
        public let x: Double
        public let y: Double

        public init(x: Double, y: Double) { self.x = x; self.y = y }

        fileprivate func distance(to other: Self) -> Double { hypot(other.x - x, other.y - y) }
    }

    public enum Update: Sendable, Equatable {
        case waiting, onRoute, offRoute, reroute, arrived
    }

    private struct Segment: Sendable {
        let start: Point
        let end: Point
        let distance: Double
        let offset: Double
    }

    private let segments: [Segment]
    public let totalDistance: Double
    public private(set) var travelled = 0.0
    private var lastFix: Date?
    private var offRouteSince: Date?
    private var offRouteFixes = 0
    private var lastReroute: Date?
    private var arrivalFixes = 0
    private var arrived = false

    public init?(points: [Point]) {
        var segments: [Segment] = []
        var offset = 0.0
        for (start, end) in zip(points, points.dropFirst()) {
            let distance = start.distance(to: end)
            guard distance.isFinite else { return nil }
            if distance > 0.01 {
                segments.append(Segment(start: start, end: end, distance: distance, offset: offset))
                offset += distance
            }
        }
        guard !segments.isEmpty else { return nil }
        self.segments = segments
        totalDistance = offset
    }

    public var remainingDistance: Double { max(0, totalDistance - travelled) }

    public mutating func suspend() {
        offRouteSince = nil
        offRouteFixes = 0
        arrivalFixes = 0
    }

    public mutating func observe(point: Point, accuracy: Double, speed: Double?, timestamp: Date,
                                 now: Date = Date()) -> Update {
        if arrived { return .arrived }
        let age = now.timeIntervalSince(timestamp)
        guard age >= -2, age <= 15, accuracy > 0, accuracy <= 50,
              point.x.isFinite, point.y.isFinite, lastFix.map({ timestamp > $0 }) ?? true else { return .waiting }

        let elapsed = lastFix.map { timestamp.timeIntervalSince($0) } ?? 0
        lastFix = timestamp
        let tolerance = max(40, accuracy * 2)
        let metresPerSecond = speed.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 25
        let window = travelled - tolerance...travelled + max(150, min(2_000, elapsed * metresPerSecond + tolerance))
        guard let projection = nearest(to: point, within: window), projection.error <= tolerance else {
            arrivalFixes = 0
            if offRouteSince == nil { offRouteSince = timestamp }
            offRouteFixes += 1
            if offRouteFixes >= 3, let offRouteSince, timestamp.timeIntervalSince(offRouteSince) >= 8,
               lastReroute.map({ timestamp.timeIntervalSince($0) >= 20 }) ?? true {
                lastReroute = timestamp
                return .reroute
            }
            return .offRoute
        }

        offRouteSince = nil
        offRouteFixes = 0
        travelled = max(travelled, projection.offset)
        if let end = segments.last?.end, remainingDistance <= max(25, accuracy),
           point.distance(to: end) <= max(25, accuracy) {
            arrivalFixes += 1
            if arrivalFixes >= 2 { arrived = true; return .arrived }
        } else {
            arrivalFixes = 0
        }
        return .onRoute
    }

    private func nearest(to point: Point, within window: ClosedRange<Double>) -> (offset: Double, error: Double)? {
        var best: (offset: Double, error: Double)?
        for segment in segments {
            if segment.offset + segment.distance < window.lowerBound { continue }
            if segment.offset > window.upperBound { break }
            let dx = segment.end.x - segment.start.x
            let dy = segment.end.y - segment.start.y
            let fraction = ((point.x - segment.start.x) * dx + (point.y - segment.start.y) * dy)
                / (segment.distance * segment.distance)
            let offset = min(window.upperBound, max(window.lowerBound, segment.offset + min(1, max(0, fraction)) * segment.distance))
            let position = (offset - segment.offset) / segment.distance
            let error = point.distance(to: Point(x: segment.start.x + dx * position, y: segment.start.y + dy * position))
            if best.map({ error < $0.error }) ?? true { best = (offset, error) }
        }
        return best
    }
}
