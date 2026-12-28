// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MetalKit)
import Foundation
import simd

/// Presentation state lives only as long as this revision of this viewport.
/// Never hide an unassociated native body, another assembly or an authored roof.
@MainActor struct CADRoomCutaway {
    private let elements: [CADBuildingElement]
    private let floors: [UUID:CADBuildingStorey]
    private var followers: [UUID:[UUID]] = [:]
    private var lastNear: UUID?
    private var last = [UUID:CADRoomVisibility]()

    init(_ building: CADBuildingDocument) {
        elements = building.elements
        floors = Dictionary(uniqueKeysWithValues: building.storeys.map { ($0.id,$0) })
        for opening in elements where opening.kind == .door || opening.kind == .window {
            guard let id = opening.hostID else { continue }
            let rails = ["left","right","head","sill","mullion"].map {
                CADBuildingIdentity.uuid(opening.id,"display-" + $0)
            }
            followers[id,default:[]] += [opening.bodyID] + rails
        }
    }

    mutating func project(_ source: ViewportScene, eye: SIMD3<Double>, walls: CADRoomVisibility,
                          ceilings: CADRoomVisibility, near: CADRoomNearWall? = nil,
                          target: SIMD3<Double>? = nil) -> ViewportScene {
        var flags = [UUID:CADRoomVisibility]()
        let rooms = elements.filter { $0.kind == .space }
        if let near, let target, let floor = floors[near.storeyID] {
            lastNear = near.front(in: elements, rooms: rooms, floor: floor, eye: eye,
                                  target: target, previous: lastNear)
        } else { lastNear = nil }
        for element in elements {
            guard let floor = floors[element.storeyID] else { continue }
            switch element.kind {
            case .wall:
                let mode: CADRoomVisibility
                if let near {
                    mode = element.id == lastNear ? (near.style == .hide ? .hidden : .translucent) : .solid
                } else {
                    mode = walls.wall(element, floor: floor, rooms: rooms, eye: eye,
                                      previouslyFaded: last[element.bodyID] == .translucent)
                }
                flags[element.bodyID] = mode
                for id in followers[element.id] ?? [] { flags[id] = mode }
            case .space:
                let id = CADBuildingIdentity.uuid(element.id,"display-ceiling")
                let plane = floor.elevationMM + element.baseOffsetMM + element.clearHeight(on: floor)
                flags[id] = ceilings.ceiling(eyeY: eye.y, plane: plane, previouslyHidden: last[id] == .hidden)
            default: break
            }
        }
        last = flags
        var scene = source
        scene.bodies = source.bodies.compactMap { body in
            guard body.assemblyInstanceID == nil, let mode = flags[body.id.raw] else { return body }
            if mode == .hidden { return nil }
            guard mode == .translucent else { return body }
            var faded = body
            // The renderer uses the blended pass, and HitTester skips
            // translucent bodies. Keep both authored material channels.
            faded.isTranslucent = true
            faded.baseColor.w = 0.21
            faded.material?.opacity = 0.21
            for i in faded.faceMaterials.indices { faded.faceMaterials[i].material.opacity = 0.21 }
            return faded
        }
        return scene
    }
}
#endif
