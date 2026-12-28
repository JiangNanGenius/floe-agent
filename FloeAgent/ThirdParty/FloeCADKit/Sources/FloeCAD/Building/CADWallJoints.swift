// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Ordered along the original centre line. No changes to dimensions, IDs or
/// distances to openings. Through walls own tees. At elbows the taller owns
/// the corner (horizontal on ties). Non-orthogonal runs remain editable.
public nonisolated struct CADWallJoints {
    public struct Run: Sendable {
        public let a: [Double]
        public let b: [Double]
        public let width: Double
        public let start: Double
        public let end: Double
    }
    public let runs: [UUID: Run]
    public init(_ elements: [CADBuildingElement]) {
        let walls = elements.filter { $0.kind == .wall && $0.a.count == 2 && $0.b.count == 2 }
        let openings = Dictionary(grouping: elements.filter { $0.hostID != nil }, by: \.hostID)
        var result = [UUID: Run]()
        for wall in walls {
            let axis = wall.a[1] == wall.b[1] ? 0 : 1
            let side = 1 - axis
            guard wall.a[side] == wall.b[side], wall.lengthMM > 0 else { continue }
            let sign: Double = wall.b[axis] > wall.a[axis] ? 1 : -1
            func allowance(_ p: [Double]) -> Double {
                let others = walls.filter { w in
                    w.storeyID == wall.storeyID && w.baseOffsetMM == wall.baseOffsetMM &&
                    w.a[axis] == p[axis] && w.b[axis] == p[axis] &&
                    min(w.a[side], w.b[side]) <= p[side] && max(w.a[side], w.b[side]) >= p[side]
                }
                guard let returnWall = others.first else { return 0 }
                let through = others.contains { $0.a[side] != p[side] && $0.b[side] != p[side] }
                let straight = walls.contains { peer in
                    peer.id != wall.id && peer.storeyID == wall.storeyID &&
                    peer.baseOffsetMM == wall.baseOffsetMM && peer.a[side] == p[side] && peer.b[side] == p[side]
                        && (peer.a == p || peer.b == p)
                }
                if straight && !through { return others.count == 1 || axis == 0 ? 0 : -returnWall.thicknessMM / 2 }
                let radius = returnWall.thicknessMM / 2
                if through || others.count > 1 { return -radius }
                let owns = wall.heightMM == returnWall.heightMM ? axis == 0 : wall.heightMM > returnWall.heightMM
                return owns ? radius : -radius
            }
            let start = -allowance(wall.a), end = wall.lengthMM + allowance(wall.b)
            guard end - start > 0.1, (openings[wall.id] ?? []).allSatisfy({ item in
                guard let p = item.offsetMM, let w = item.widthMM else { return false }
                return p >= start && p + w <= end
            }) else { continue }
            var a = wall.a, b = wall.b
            a[axis] += start * sign
            b[axis] += (end - wall.lengthMM) * sign
            result[wall.id] = Run(a: a, b: b, width: end - start, start: start, end: end)
        }
        runs = result
    }
}
