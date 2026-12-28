// SPDX-License-Identifier: MPL-2.0
import Foundation

public nonisolated enum CADRoomVisibility: String, CaseIterable, Sendable {
    case automatic, solid, translucent, hidden

    /// Evaluate in plan mm, not screen coordinates. A dead band avoids
    /// flicker near the ceiling plane or a wall seen exactly end-on.
    public func ceiling(eyeY: Double, plane: Double, previouslyHidden: Bool) -> Self {
        guard self == .automatic else { return self }
        return eyeY > plane + (previouslyHidden ? -15 : 15) ? .hidden : .solid
    }

    public func wall(_ wall: CADBuildingElement, floor: CADBuildingStorey,
                     rooms: [CADBuildingElement], eye: SIMD3<Double>,
                     previouslyFaded: Bool) -> Self {
        guard self == .automatic else { return self }
        let k = wall.a[1] == wall.b[1] ? 0 : 1, j = 1-k
        guard wall.a[j] == wall.b[j], wall.baseOffsetMM == 0,
              eye.y > floor.elevationMM + wall.heightMM + (previouslyFaded ? -15 : 15) else { return .solid }
        return Self.isExterior(wall, rooms: rooms, eye: eye, along: k, across: j,
                               wasNear: previouslyFaded) ? .translucent : .solid
    }

    fileprivate static func isExterior(_ wall: CADBuildingElement, rooms: [CADBuildingElement],
                                       eye: SIMD3<Double>, along k: Int, across j: Int, wasNear: Bool) -> Bool {
        let p = j == 0 ? eye.x : -eye.z
        let distance = p - wall.a[j]
        guard abs(distance) > wall.thicknessMM/2 + (wasNear ? 0 : 50) else { return false }
        var opposite = false
        for room in rooms where room.kind == .space && room.storeyID == wall.storeyID {
            guard max(room.a[k],min(wall.a[k],wall.b[k])) < min(room.b[k],max(wall.a[k],wall.b[k])) else { continue }
            let plus = abs(room.a[j] - wall.a[j] - wall.thicknessMM/2) < 1e-6
            let minus = abs(room.b[j] - wall.a[j] + wall.thicknessMM/2) < 1e-6
            if distance > 0 ? plus : minus { return false }
            if distance > 0 ? minus : plus { opposite = true }
        }
        return opposite
    }
}

/// A temporary viewport choice. No visibility state is stored in a CAD document.
public nonisolated struct CADRoomNearWall: Equatable, Sendable {
    public enum Style: Hashable, Sendable { case fade, hide }
    public let storeyID: UUID
    public let style: Style

    public init(storeyID: UUID, style: Style) {
        self.storeyID = storeyID
        self.style = style
    }

    /// Take the first wall on the plan segment from the eye to the orbit
    /// centre, then require a room on the far side only. Never skip an
    /// interior wall in order to hide another room's exterior behind it.
    func front(in elements: [CADBuildingElement], rooms: [CADBuildingElement],
               floor: CADBuildingStorey, eye: SIMD3<Double>, target: SIMD3<Double>,
               previous: UUID?) -> UUID? {
        guard floor.id == storeyID, eye.y > floor.elevationMM else { return nil }
        let start = SIMD2(eye.x, -eye.z)
        let delta = SIMD2(target.x, -target.z) - start
        var first: (wall: CADBuildingElement, time: Double)?
        for wall in elements where wall.kind == .wall && wall.storeyID == storeyID {
            let a = SIMD2(wall.a[0], wall.a[1])
            let edge = SIMD2(wall.b[0], wall.b[1]) - a
            let cross = delta.x * edge.y - delta.y * edge.x
            guard abs(cross) > 1e-8 else { continue }
            let fromEye = a - start
            let t = (fromEye.x * edge.y - fromEye.y * edge.x) / cross
            let u = (fromEye.x * delta.y - fromEye.y * delta.x) / cross
            guard t > 0, t < 1, u >= 0, u <= 1 else { continue }
            if let hit = first, t > hit.time || (t == hit.time && wall.id != previous) { continue }
            first = (wall, t)
        }
        guard let wall = first?.wall, wall.baseOffsetMM == 0 else { return nil }
        let along = wall.a[1] == wall.b[1] ? 0 : 1
        let across = 1 - along
        guard wall.a[across] == wall.b[across],
              CADRoomVisibility.isExterior(wall, rooms: rooms, eye: eye, along: along,
                                           across: across, wasNear: previous == wall.id) else { return nil }
        return wall.id
    }
}
