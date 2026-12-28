// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import FloeCAD
import FloeInteriorCore

extension BuildingFurnitureCollection.Item {
    /// Source identity from the reviewed catalogue. A high elevation or a
    /// lighting category alone is not evidence of a ceiling mount.
    var mountsOnCeiling: Bool {
        guard version == "1.9.3.2" else { return false }
        switch (id, category, sourceID) {
        case ("s213", "lighting", "Scopia#ceiling-lamp"):
            return contentSHA == "3303f750c58f6b2d6e85304612dbe2a6146f980a1bfd9180e8ea7e249d0cc4a6"
        case ("b92", "equipment", "Blend Swap CC-0#ceilingFan"):
            return contentSHA == "746f87ff5921f3a215ce25b8d09ec1a5143fa56b0f94e99863c625f3871e9fed"
        default: return false
        }
    }
}

/// An in-memory view of the recorded room rectangles, never a saved constraint.
/// Reuse the overhead boundary checked by BuildingRoomPolicy on native import.
struct BuildingCeilingPlacement {
    private let levels: [CADBuildingStorey]
    private let rooms: [CADBuildingElement]

    init(_ building: CADBuildingDocument) {
        levels = building.storeys
        rooms = building.elements.filter { $0.kind == .space }
    }

    /// Returns the height of the chosen anchor above its storey, in mm.
    /// Ambiguous rooms and unrecorded areas keep the existing input.
    func lift(floorID: UUID?, roomID: UUID?, pose: FurniturePose, size: SIMD3<Double>) -> Double? {
        guard pose.planXMM.isFinite, pose.planYMM.isFinite, pose.yawDegrees.isFinite,
              size.x.isFinite, size.y.isFinite, size.z.isFinite,
              size.x > 0, size.y > 0, size.z > 0 else { return nil }
        let candidates = levels.filter { level in
            level.elevationMM == pose.floorElevationMM &&
                (floorID == nil || floorID == level.id) &&
                (roomID == nil || rooms.contains { $0.id == roomID && $0.storeyID == level.id })
        }
        guard candidates.count == 1, let level = candidates.first else { return nil }
        let angle = pose.yawDegrees.truncatingRemainder(dividingBy: 360) * .pi / 180
        let u = SIMD2(cos(angle), sin(angle)) * (size.x / 2)
        let v = SIMD2(-sin(angle), cos(angle)) * (size.y / 2)
        var center = SIMD2(pose.planXMM, pose.planYMM)
        if pose.anchor == .bottomFrontLeft { center += u + v }
        let half = SIMD2(abs(u.x) + abs(v.x), abs(u.y) + abs(v.y))
        let lo = center - half, hi = center + half
        let epsilon = BuildingRoomClearance.epsilon
        var result: Double?
        for room in rooms where room.storeyID == level.id {
            guard room.a.count == 2, room.b.count == 2 else { return nil }
            let x = min(room.a[0], room.b[0]), y = min(room.a[1], room.b[1])
            let right = max(room.a[0], room.b[0]), back = max(room.a[1], room.b[1])
            guard center.x >= x, center.x <= right, center.y >= y, center.y <= back else { continue }
            guard result == nil, roomID == nil || room.id == roomID,
                  lo.x >= x - epsilon, lo.y >= y - epsilon,
                  hi.x <= right + epsilon, hi.y <= back + epsilon else { return nil }
            let top = BuildingRoomTopology.overhead(room, floor: level).lower - level.elevationMM
            guard top.isFinite, top <= level.heightMM + epsilon, top >= size.z else { return nil }
            result = top - (pose.anchor == .geometricCenter ? size.z / 2 : size.z)
        }
        return result
    }
}
#endif
