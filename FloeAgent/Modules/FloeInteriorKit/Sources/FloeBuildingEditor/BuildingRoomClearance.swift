// SPDX-License-Identifier: MPL-2.0
import Foundation
import simd

/// Millimetres in the architectural plan. One convex prism per imported part,
/// not the world AABB of the entire asset. The contact epsilon is independent
/// of the UI's magnetic range.
enum BuildingRoomClearance {
    typealias V = SIMD2<Double>
    static let epsilon = 0.0001
    enum Conflict: Error, Equatable {
        case geometry, wall, crossing, doorway, occupied, outside
        func message(_ zh: Bool) -> String {
            switch self {
            case .geometry: zh ? "无法核对家具边界，请重新选择。" : "Reselect the item to check its bounds."
            case .wall: zh ? "家具碰到墙了，请向内移。" : "Move the item clear of the wall."
            case .crossing: zh ? "不能穿墙移动，请从足够宽的门洞通过。" : "Move through a doorway large enough for this item."
            case .doorway: zh ? "请留出门洞，不要把家具放在门内。" : "Keep the doorway clear."
            case .occupied: zh ? "这里已有家具，请换个位置。" : "Another item occupies this space."
            case .outside: zh ? "请放在房间内。" : "Place the item inside the room."
            }
        }
    }
    struct Part {
        let points: [V]
        let lower: Double
        let upper: Double
        init(_ points: [V], _ lower: Double, _ upper: Double) {
            self.points = points
            self.lower = lower
            self.upper = upper
        }

        func overlaps(_ other: Part, from start: V = .zero) -> Bool {
            guard min(upper, other.upper) - max(lower, other.lower) > epsilon else { return false }
            // An exact swept polygon for translation is the convex hull of
            // both endpoints. Its only extra edge direction is the travel.
            let shape = points, obstacle = other.points
            func separated(_ edge: V) -> Bool {
                let length = simd_length(edge)
                guard length > epsilon else { return false }
                let normal = V(-edge.y, edge.x) / length
                let a = shape.map { simd_dot($0, normal) }
                let b = obstacle.map { simd_dot($0, normal) }
                let motion = simd_dot(start, normal)
                return a.max()! + max(0, motion) <= b.min()! + epsilon ||
                    b.max()! <= a.min()! + min(0, motion) + epsilon
            }
            if separated(start) { return false }
            for polygon in [shape, obstacle] {
                for i in polygon.indices where separated(polygon[(i + 1) % polygon.count] - polygon[i]) {
                    return false
                }
            }
            return true
        }
    }

    static func parts(_ corners: [[Double]]) throws -> [Part] {
        guard !corners.isEmpty, corners.count.isMultiple(of: 8),
              corners.allSatisfy({ $0.count == 3 && $0.allSatisfy(\.isFinite) }) else { throw Conflict.geometry }
        return try stride(from: 0, to: corners.count, by: 8).map { i in
            let box = corners[i..<(i + 8)]
            let xy = box.map { V($0[0], -$0[2]) }
            let sorted = xy.sorted { a,b in a.x == b.x ? a.y < b.y : a.x < b.x }
            func chain(_ values: [V]) -> [V] {
                var hull = [V]()
                for p in values {
                    while hull.count >= 2 {
                        let a = hull.last! - hull[hull.count - 2]
                        let b = p - hull.last!
                        if a.x*b.y > a.y*b.x { break }
                        hull.removeLast()
                    }
                    hull.append(p)
                }
                return Array(hull.dropLast())
            }
            let polygon = chain(sorted) + chain(Array(sorted.reversed()))
            guard polygon.count >= 3 else { throw Conflict.geometry }
            let y = box.map { $0[1] }
            return Part(polygon, y.min()!, y.max()!)
        }
    }

    struct Wall {
        let a, b: V
        let width, low, high: Double
        struct Door {
            let offset, width, low, high: Double
        }
        let doors: [Door]
        func check(_ final: [Part], old: [Part], from start: V, returning: Set<Int> = []) throws {
            let length = simd_distance(b, a)
            guard length > epsilon, width > 0, high > low, !final.isEmpty else { throw Conflict.geometry }
            let along = (b - a) / length
            let n = V(-along.y, along.x) * (width / 2)
            func barrier(_ l: Double, _ r: Double) -> Part {
                let p = a + along * l, q = a + along * r
                return Part([p + n, q + n, q - n, p - n], low, high)
            }
            let full = barrier(0, length)
            let bottom = final.map(\.lower).min()!, top = final.map(\.upper).max()!
            var gaps = [Part](), solid = [Part]()
            var cursor = 0.0
            for door in doors.sorted(by: { $0.offset < $1.offset }) {
                let end = door.offset + door.width
                guard door.offset >= cursor, end <= length + epsilon, door.width > 0,
                      bottom >= door.low - epsilon, top <= door.high + epsilon else { continue }
                if door.offset > cursor { solid.append(barrier(cursor, door.offset)) }
                gaps.append(barrier(door.offset, end))
                cursor = end
            }
            if length > cursor { solid.append(barrier(cursor, length)) }
            for (i, piece) in final.enumerated() {
                if piece.overlaps(full) {
                    throw gaps.contains(where: { piece.overlaps($0) }) ? Conflict.doorway : Conflict.wall
                }
                guard start != .zero, !returning.contains(i), piece.overlaps(full, from: start) else { continue }
                for strip in solid where piece.overlaps(strip, from: start) {
                    // A bad saved pose can be pulled out of the strip it
                    // already intersects. It gets no exemption on other walls.
                    if old.indices.contains(i), old[i].overlaps(strip) { continue }
                    throw Conflict.crossing
                }
            }
        }
    }
}
