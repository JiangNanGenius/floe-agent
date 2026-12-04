// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Guidance state for one route. Coordinates are local metres.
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
                                 now: Date = Date(), course: Double? = nil) -> Update {
        if arrived { return .arrived }
        let age = now.timeIntervalSince(timestamp)
        guard age >= -2, age <= 15, accuracy > 0, accuracy <= 50,
              point.x.isFinite, point.y.isFinite, lastFix.map({ timestamp > $0 }) ?? true else { return .waiting }

        let elapsed = lastFix.map { timestamp.timeIntervalSince($0) } ?? 0
        lastFix = timestamp
        let tolerance = max(18, accuracy * 1.6)
        let metresPerSecond = speed.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 25
        let window = travelled - tolerance...travelled + max(150, min(2_000, elapsed * metresPerSecond + tolerance))
        let heading = speed.flatMap { $0 >= 2 ? course : nil }
        guard let projection = nearest(to: point, within: window, course: heading, maxError: tolerance) else {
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

    /// Bind a manoeuvre to the route using its own geometry and a forward-only search.
    public func offset(of point: Point, atOrAfter minimum: Double, expected: Double) -> Double? {
        let lower = min(totalDistance, max(0, minimum))
        let upper = min(totalDistance, max(lower, expected + 250))
        return nearest(to: point, within: lower...upper, expected: expected)?.offset
    }

    public func corridorOffset(of point: Point, between offsets: ClosedRange<Double>, maxDistance: Double) -> Double? {
        nearest(to: point, within: offsets, maxError: maxDistance)?.offset
    }

    public func point(at offset: Double) -> Point? {
        let offset = min(totalDistance, max(0, offset))
        guard let segment = segments.first(where: { $0.offset + $0.distance >= offset }) ?? segments.last else { return nil }
        let fraction = (offset - segment.offset) / segment.distance
        return .init(x: segment.start.x + (segment.end.x - segment.start.x) * fraction,
                     y: segment.start.y + (segment.end.y - segment.start.y) * fraction)
    }

    private func nearest(to point: Point, within window: ClosedRange<Double>, course: Double? = nil,
                         expected: Double? = nil, maxError: Double = .infinity) -> (offset: Double, error: Double)? {
        var best: (offset: Double, error: Double, score: Double)?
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
            guard error <= maxError else { continue }
            let headingPenalty: Double
            if let course, course.isFinite, (0..<360).contains(course) {
                let radians = course * .pi / 180
                let agreement = (sin(radians) * dx + cos(radians) * dy) / segment.distance
                headingPenalty = max(0, 1 - agreement) * 18
            } else {
                headingPenalty = 0
            }
            let progressPenalty = expected.map { abs(offset - $0) * 0.03 } ?? 0
            let score = error + headingPenalty + progressPenalty
            if best.map({ score < $0.score }) ?? true { best = (offset, error, score) }
        }
        return best.map { ($0.offset, $0.error) }
    }
}

/// Presentation and speech share this advance state. Route replacement creates a new instance.
public struct ToolboxManeuverProgress: Sendable {
    public enum Mode: Sendable { case driving, walking, cycling }
    public enum Prompt: Equatable, Sendable { case upcoming, now }

    public struct Guidance: Equatable, Sendable {
        public let index: Int
        public let distance: Double
        public let prompt: Prompt?
    }

    private let offsets: [Double]
    private let mode: Mode
    private var index = 0
    private var announced: Prompt?

    public init(offsets: [Double], mode: Mode) {
        self.offsets = offsets
        self.mode = mode
    }

    public mutating func observe(travelled: Double, speed: Double?) -> Guidance? {
        guard travelled.isFinite else { return nil }
        let thresholds: (advance: Double, immediate: Double) = switch mode {
        case .driving: (140, 32)
        case .walking: (35, 10)
        case .cycling: (75, 18)
        }
        while index < offsets.count, travelled > offsets[index] + thresholds.immediate / 2 {
            index += 1
            announced = nil
        }
        guard index < offsets.count else { return nil }
        let distance = max(0, offsets[index] - travelled)
        let speed = speed.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        let early = max(thresholds.advance, min(350, speed * 11))
        let immediate = max(thresholds.immediate, min(85, speed * 2.5))
        let prompt: Prompt?
        if distance <= immediate, announced != .now {
            prompt = .now
        } else if distance <= early, announced == nil {
            prompt = .upcoming
        } else {
            prompt = nil
        }
        if let prompt { announced = prompt }
        return Guidance(index: index, distance: distance, prompt: prompt)
    }
}
