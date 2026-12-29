// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import CryptoKit
import simd
import FloeCAD
import FloeBuildingResources
import FloeBuildingCAD
import FloeInteriorCore

/// Positive-volume witnesses only. Never fill the air between furniture parts.
/// Source coordinates are OBJ millimetres (Y up). Reuse the wall SAT and
/// its contact epsilon after the exact pose, including the source anchor.
enum BuildingFurnitureContact {
    typealias G = BuildingRoomClearance
    typealias V = G.V
    struct Core: Sendable {
        let contour: [V]
        let low, high: Double

        // For rounded boards join the straight-edge endpoints with chords.
        // Stay inside both bevel rings. For drawer faces inset the vertical
        // span as well, leaving the front and back bevels free.
        init(_ x: Double, _ x1: Double, _ z: Double, _ z1: Double,
             _ low: Double, _ high: Double, _ r: Double = 0) {
            self.low = low
            self.high = high
            contour = r > 0
                ? [V(x+r,z),V(x1-r,z),V(x1,z+r),V(x1,z1-r),
                   V(x1-r,z1),V(x+r,z1),V(x,z1-r),V(x,z+r)]
                : [V(x,z),V(x1,z),V(x1,z1),V(x,z1)]
        }
    }

    struct Model: Sendable {
        let version, digest: String
        let center: V
        let cores: [Core]
    }

    static let library: [String: Model] = {
        var models = [String: Model]()
        for item in BuildingEssential.allCases {
            let hash = SHA256.hash(data: item.geometry).map { String(format: "%02x", $0) }.joined()
            let cores = item.boxes.map { b in
                Core(Double(b.x), Double(b.x+b.w), Double(b.z), Double(b.z+b.d), Double(b.y), Double(b.y+b.h))
            }
            models[item.assetID] = Model(version: item.version, digest: hash,
                center: V(item.dimensions.x, item.dimensions.y) / 2, cores: cores)
        }
        for item in BuildingLocalModel.all {
            let cores = authoredCores(digest: item.digest) + originalFixtureCores(item)
            guard !cores.isEmpty else { continue }
            models[item.assetID] = Model(version: item.version, digest: item.digest, center: .zero, cores: cores)
        }
        return models
    }()

    private static func matching(_ input: FurniturePlacementInput) -> Model? {
        guard let model = library[input.assetID], model.version == input.assetVersion,
              model.digest == input.sourceSHA256, input.dependencySHA256.isEmpty,
              input.orientation == .cadYUp else { return nil }
        return model
    }

    static func placed(_ input: FurniturePlacementInput, plan: FurniturePlacementPlan,
                       lift: Double = 0) throws -> [G.Part] {
        guard let model = matching(input) else { return [] }
        guard plan.instanceID == input.instanceID, plan.assetID == input.assetID,
              plan.assetVersion == input.assetVersion, lift.isFinite else { throw G.Conflict.geometry }
        let scale = plan.scaleAlongOrientedAxes
        // A non-uniform approximation cannot prove that a panel intersects.
        guard scale.x == scale.y, scale.y == scale.z else { return [] }
        let m = plan.nativeMatrixColumnMajor
        guard m.count == 16, m.allSatisfy(\.isFinite), m[1] == 0, m[4] == 0, m[6] == 0,
              m[9] == 0, m[5] > 0 else { throw G.Conflict.geometry }
        return project(model, origin: V(m[12], -m[14]), x: V(m[0], -m[2]), z: V(m[8], -m[10]),
                       bottom: m[13] + lift, vertical: m[5])
    }

    typealias Panels = [UUID: CADRoomPanel.Source]

    // Only the app bundle is read, once per matching local digest. A
    // coincident key or display name cannot select a reference geometry.
    @MainActor private static var references = [String: CADRoomPanel.Reference]()
    @MainActor static func panels(_ bindings: [FloeBuildingCADFurnitureBinding], in document: FloeCADDocument) -> Panels {
        var sources = Set<UUID>(), surfaceIDs = Set<UUID>(), proofs = [UUID: CADRoomPanel.Reference]()
        for binding in bindings where binding.nativeImportVerified {
            guard matching(binding.placementInput) == nil else { continue }
            sources.formUnion(binding.bodyIDs)
            if binding.bodyIDs.count == 1, case .rotation3x3 = binding.placementInput.orientation,
               case .sourceUnits = binding.placementInput.sizing {
                surfaceIDs.insert(binding.bodyIDs[0])
            }
            let digest = binding.sourceSHA256
            guard binding.bodyIDs.count == 1, binding.importUnitScale == 1,
                  binding.placementInput.orientation == .cadYUp, binding.dependencySHA256.isEmpty,
                  let local = BuildingLocalModel.all.first(where: { $0.digest == digest }) else { continue }
            if references[digest] == nil,
               let url = try? BuildingResourceCatalog.fixture(local.id),
               let bytes = try? Data(contentsOf: url, options: .mappedIfSafe), bytes.count == local.size {
                references[digest] = CADRoomPanel.Reference(bytes: bytes, digest: digest)
            }
            proofs[binding.bodyIDs[0]] = references[digest]
        }
        return document.buildingSolidPanels(sources: sources, references: proofs, surfaceIDs: surfaceIDs)
    }

    // Only use the imported body's own triangles, never the name, catalog
    // dimensions or a second read of a file that might have been replaced.
    static func surface(_ b: FloeBuildingCADFurnitureBinding, panels: Panels,
                        lift: Double = 0) -> CADRoomSurface.Placed? {
        let input = b.placementInput, plan = b.placementPlan, t = b.instanceTransform
        guard b.nativeImportVerified, b.bodyIDs.count == 1, b.assemblyInstanceIDs.count == 1,
              b.importedBodyBounds.count == 1, let source = panels[b.bodyIDs[0]],
              let surface = source.surface, b.instanceID == input.instanceID,
              b.assetID == input.assetID, b.assetVersion == input.assetVersion,
              b.sourceSHA256 == input.sourceSHA256, b.dependencySHA256 == input.dependencySHA256,
              case .rotation3x3 = input.orientation, case let .sourceUnits(unit) = input.sizing,
              unit == b.importUnitScale, unit.isFinite, unit > 0, lift.isFinite,
              (try? plan.validateDerivedSnapshot(for: input)) != nil,
              t.position.count == 3, t.rotation.count == 4, t.scale.count == 3,
              t.scale.allSatisfy({ $0.isFinite && $0 > 0 && $0 == t.scale[0] }),
              abs(t.scale[0] - b.appliedUniformScale) < 1e-9 else { return nil }
        let bounds = b.importedBodyBounds[0], m = plan.nativeMatrixColumnMajor
        guard bounds.minimum.count == 3, bounds.maximum.count == 3,
              m.count == 16, Array(m[12...14]) == t.position else { return nil }
        let q = simd_quatd(ix: t.rotation[0], iy: t.rotation[1], iz: t.rotation[2], r: t.rotation[3])
        for i in 0..<3 {
            var axis = SIMD3<Double>.zero
            axis[i] = 1
            let column = SIMD3<Double>(m[4*i],m[4*i+1],m[4*i+2])
            guard abs(bounds.minimum[i] - source.low[i]) < G.epsilon,
                  abs(bounds.maximum[i] - source.high[i]) < G.epsilon,
                  simd_distance(q.act(axis) * (t.scale[0] * unit), column) < 1e-8 else { return nil }
        }
        return surface.placed(rotation: q, scale: t.scale[0],
            position: [t.position[0],t.position[1] + lift,t.position[2]])
    }

    private static func crosses(_ surface: CADRoomSurface.Placed?, bounds: [G.Part],
                                solids: [G.Part]) -> Bool {
        guard let surface else { return false }
        for part in solids where part.points.count == 4 && bounds.contains(where: { $0.overlaps(part) }) {
            let p = part.points, u = p[1] - p[0], v = p[3] - p[0]
            let w = simd_length(u), d = simd_length(v)
            guard w > G.epsilon, d > G.epsilon,
                  abs(simd_dot(u/w, v/d)) < 1e-10,
                  simd_distance(p[0] + u + v, p[2]) < G.epsilon else { continue }
            let c = (p[0] + p[2]) * 0.5
            if surface.crosses(center: [c.x, (part.lower + part.upper) * 0.5, -c.y],
                               half: [w/2, (part.upper - part.lower)/2, d/2],
                               yaw: atan2(u.y,u.x), epsilon: G.epsilon) { return true }
        }
        return false
    }

    static func solids(_ binding: FloeBuildingCADFurnitureBinding, panels: Panels,
                       lift: Double = 0) throws -> [G.Part] {
        let input = binding.placementInput, plan = binding.placementPlan
        let known = try placed(input, plan: plan, lift: lift)
        guard known.isEmpty, binding.nativeImportVerified, !panels.isEmpty else { return known }
        guard binding.instanceID == input.instanceID, binding.assetID == input.assetID,
              binding.assetVersion == input.assetVersion, binding.sourceSHA256 == input.sourceSHA256,
              binding.dependencySHA256 == input.dependencySHA256 else { return [] }
        return recovered(input, plan: plan, transform: binding.instanceTransform,
            unit: binding.importUnitScale, ids: binding.bodyIDs, bounds: binding.importedBodyBounds,
            panels: panels, lift: lift)
    }

    static func recovered(_ input: FurniturePlacementInput, plan: FurniturePlacementPlan,
                          transform t: FloeBuildingCADTransformBinding, unit: Double,
                          ids: [UUID], bounds: [FloeBuildingCADBounds], panels: Panels,
                          lift: Double = 0) -> [G.Part] {
        guard !ids.isEmpty, ids.count == bounds.count, Set(ids).count == ids.count,
              lift.isFinite, unit.isFinite, unit > 0, input.orientation == .cadYUp,
              (try? plan.validateDerivedSnapshot(for: input)) != nil,
              t.rotation.count == 4, t.position.count == 3, t.scale.count == 3,
              t.rotation[0] == 0, t.rotation[2] == 0, t.position.allSatisfy(\.isFinite),
              t.scale.allSatisfy({ $0.isFinite && $0 > 0 && $0 == t.scale[0] }),
              abs(hypot(t.rotation[1], t.rotation[3])-1) < 1e-9 else { return [] }
        let q = simd_quatd(ix: 0, iy: t.rotation[1], iz: 0, r: t.rotation[3])
        let scale = t.scale[0]
        let m = plan.nativeMatrixColumnMajor
        guard m.count == 16, t.position == Array(m[12...14]) else { return [] }
        for i in 0..<3 {
            var axis = SIMD3<Double>.zero
            axis[i] = 1
            let column = SIMD3<Double>(m[i*4], m[i*4+1], m[i*4+2])
            guard simd_distance(q.act(axis) * (scale * unit), column) < 1e-9 else { return [] }
        }
        func xy(_ x: Double, _ z: Double) -> V {
            let p = q.act(SIMD3<Double>(x,0,z)) * scale
            return V(p.x + t.position[0], -p.z - t.position[2])
        }
        var result = [G.Part]()
        for (id, box) in zip(ids, bounds) {
            guard let source = panels[id] else { continue }
            guard box.minimum.count == 3, box.maximum.count == 3,
                  (0..<3).allSatisfy({ abs(box.minimum[$0] - source.low[$0]) < G.epsilon &&
                                      abs(box.maximum[$0] - source.high[$0]) < G.epsilon }) else { return [] }
            if let digest = source.verifiedDigest {
                guard ids.count == 1, unit == 1, digest == input.sourceSHA256, input.dependencySHA256.isEmpty,
                      let model = library.values.first(where: { $0.digest == digest }) else { return [] }
                return project(model, origin: V(m[12], -m[14]), x: V(m[0], -m[2]), z: V(m[8], -m[10]),
                               bottom: m[13] + lift, vertical: m[5])
            }
            for panel in source.parts {
                let l = panel.low, h = panel.high
                result.append(G.Part([xy(l.x,l.z),xy(h.x,l.z),xy(h.x,h.z),xy(l.x,h.z)],
                                     l.y * scale + t.position[1] + lift, h.y * scale + t.position[1] + lift))
            }
        }
        return result
    }

    static func preview(asset: String, center: V, yaw: Double, bottom: Double) -> [G.Part] {
        guard let model = library[asset] else { return [] }
        let a = yaw.truncatingRemainder(dividingBy: 360) * Double.pi / 180
        let x = V(cos(a), sin(a)), z = V(sin(a), -cos(a))
        let origin = center - x * model.center.x - z * model.center.y
        return project(model, origin: origin, x: x, z: z, bottom: bottom, vertical: 1)
    }

    private static func project(_ model: Model, origin: V, x: V, z: V,
                                bottom: Double, vertical: Double) -> [G.Part] {
        model.cores.map { core in
            let polygon = core.contour.map { origin + x * $0.x + z * $0.y }
            return G.Part(polygon, bottom + vertical * core.low, bottom + vertical * core.high)
        }
    }

    static func validate(parts: [G.Part], cores: [G.Part], moving: UUID?,
                         occupied: [(UUID, [G.Part], [G.Part])],
                         surface: CADRoomSurface.Placed? = nil,
                         surfaces: [UUID: CADRoomSurface.Placed] = [:]) throws {
        for (id, other, fixed) in occupied where id != moving {
            // Avoid narrow-phase work across the room. Overlapping body
            // bounds alone never block a chair from sliding under a table.
            if !cores.isEmpty, !fixed.isEmpty,
               parts.contains(where: { p in other.contains { p.overlaps($0) } }) {
                try BuildingFurnitureContact.check(cores, against: fixed)
            }
            if crosses(surface, bounds: parts, solids: fixed) ||
                crosses(surfaces[id], bounds: other, solids: cores) {
                throw G.Conflict.occupied
            }
            // Preserve the previous exact stacking guard for all assets.
            if parts.count == other.count && zip(parts, other).allSatisfy({ a,b in
                abs(a.lower - b.lower) <= G.epsilon && abs(a.upper - b.upper) <= G.epsilon
                    && a.points.count == b.points.count && a.points.allSatisfy { x in
                        b.points.contains { simd_distance(x,$0) <= G.epsilon }
                    }
            }) { throw G.Conflict.occupied }
        }
    }

    private static func check(_ candidate: [G.Part], against fixed: [G.Part]) throws {
        for a in candidate {
            for b in fixed where a.overlaps(b) { throw G.Conflict.occupied }
        }
    }

    // Inscribe vertical prisms in each tapered segment. A moving centre
    // costs half its travel within this band. The smallest cap apothem
    // bounds every intermediate section, including the bevels.
    private static func leg(x: Double, z: Double, drift: V, height: Double,
                            sides: Int, profile: [(Double, Double, Int)]) -> [Core] {
        let start = V(x,z)
        var result = [Core]()
        for i in 1..<profile.count {
            let (a, ra, _) = profile[i-1]
            let (b, rb, count) = profile[i]
            let step = (b-a) / Double(count)
            for k in 0..<count {
                let low = a + Double(k) * step
                let mid = start + drift * ((low + step/2) / height)
                let r = ra + (rb-ra) * Double(rb >= ra ? k : k+1) / Double(count)
                let safe = r * cos(Double.pi / Double(sides)) - simd_length(drift) * (step / (2*height)) - 0.01
                // Every vertex fits inside the safe disk (0.92² + 0.38² < 1).
                let h = 0.92 * safe
                result.append(Core(mid.x-h, mid.x+h, mid.y-h, mid.y+h, low, low+step, 0.54 * safe))
            }
        }
        return result
    }

    private static func supports(table: Bool) -> [Core] {
        var result = [Core]()
        for sx in [-1.0, 1.0] {
            if table {
                for sz in [-1.0, 1.0] {
                    result += leg(x: 365*sx, z: 172*sz, drift: V(-36*sx,-36*sz), height: 372,
                                  sides: 20, profile: [(0,16,0),(3,19,1),(368,29,8),(372,26,1)])
                }
            } else {
                for z in [-144.0, 134.0] {
                    result += leg(x: 171*sx, z: z, drift: .zero, height: 84,
                                  sides: 16, profile: [(0,17,0),(3,20,1),(84,24,2)])
                }
            }
        }
        return result
    }

    // Inside the five original OBJ solids only. Keep hollow basins and toe recesses clear.
    // Coordinates are local millimetres (X, Z, then Y). A new revision needs its own review.
    private static func originalFixtureCores(_ item: BuildingLocalModel) -> [Core] {
        guard item.version == "1.0.0" else { return [] }
        switch (item.assetID, item.digest) {
        case ("floe.starter.original.toilet-380",
              "acb92412cb4c1ec39dbbbce9dbfb319a9ea090a9398b9a35ff8ec8c3e611bda2"):
            return [
                Core(-105, 105, -250, 125, 0, 285, 88), // pedestal
                Core(-80, 80, 0, 174, 210, 249), // bowl
                Core(-173, -141, 20, 158, 360, 386), // bowl
                Core(141, 173, 20, 158, 360, 386), // bowl
                Core(-36, 36, 300, 337, 360, 386), // bowl
                Core(-36, 36, -158, -112, 360, 386), // bowl
                Core(-147, 147, -319, -117, 249, 390, 42), // rear bridge
                Core(-165, 165, -327, -175, 408, 742, 29), // cistern
                Core(-190, 190, -345, -157, 755, 770, 40), // cistern lid
                Core(-99.5, 99.5, -157.5, -104.5, 398, 411, 16), // hinge
                Core(-168, -120, 53, 143, 405, 417), // open seat
                Core(120, 168, 53, 143, 405, 417), // open seat
                Core(-34, 34, 281, 333, 405, 417), // open seat
                Core(-34, 34, -136, -77, 405, 417), // open seat
            ]
        case ("floe.starter.original.vanity-800",
              "bbcd0819c3a6740718be41425008bf609a896fa9970e21d5007bb97d666e48b9"):
            return [
                Core(-358, 358, -232.5, 152.5, 1, 93, 8), // plinth
                Core(-386, 386, -241, 179, 95, 786, 9), // carcass
                Core(-377, 377, 178, 201, 112, 422), // drawer 0
                Core(-98, 98, 220, 232, 369, 377), // pull 0
                Core(-377, 377, 178, 201, 445, 755), // drawer 1
                Core(-98, 98, 220, 232, 702, 710), // pull 1
                Core(-400, 400, -250, 250, 792, 794, 38), // basin
                Core(-400, -308, -211, 211, 794, 842), // basin
                Core(308, 400, -211, 211, 794, 842), // basin
                Core(-362, 362, 197, 250, 794, 842), // basin
                Core(-362, 362, -250, -139, 794, 842), // basin
                Core(-12, 12, -195, -171, 857, 979), // mixer stem
                Core(-19, 19, -200.5, -49.5, 956, 970, 15), // spout
                Core(-15, 15, -199, -101, 982, 994, 14), // lever
            ]
        case ("floe.starter.original.bathtub-1700",
              "7c3af0f3d2fcc93f6c0c6c54d46ff3dc24af6cf2be12d68a2b5cca3de847bccc"):
            return [
                Core(-690, 690, -258, 258, 0, 119, 208), // tub shell
                Core(-464, 464, -303, -250, 120, 190), // tub shell
                Core(-464, 464, 250, 303, 120, 190), // tub shell
                Core(-745, -635, -60, 60, 120, 190), // tub shell
                Core(635, 745, -60, 60, 120, 190), // tub shell
                Core(-464, 464, -315, -275, 190, 300), // tub shell
                Core(-464, 464, 275, 315, 190, 300), // tub shell
                Core(-764, -697, -60, 60, 190, 300), // tub shell
                Core(697, 764, -60, 60, 190, 300), // tub shell
                Core(-464, 464, -334, -304, 300, 470), // tub shell
                Core(-464, 464, 304, 334, 300, 470), // tub shell
                Core(-791, -770, -60, 60, 300, 470), // tub shell
                Core(770, 791, -60, 60, 300, 470), // tub shell
                Core(-464, 464, -357, -330, 470, 575), // tub shell
                Core(-464, 464, 330, 357, 470, 575), // tub shell
                Core(-819, -805, -60, 60, 470, 575), // tub shell
                Core(805, 819, -60, 60, 470, 575), // tub shell
                Core(-464, 464, -362, -331, 575, 580), // tub shell
                Core(-464, 464, 331, 362, 575, 580), // tub shell
                Core(-828, -806, -60, 60, 575, 580), // tub shell
                Core(806, 828, -60, 60, 575, 580), // tub shell
                Core(-849.75, -800, -36, 36, 559, 564), // tub shell
                Core(800, 849.75, -36, 36, 559, 564), // tub shell
            ]
        case ("floe.starter.original.wardrobe-1200",
              "001b35c4d5c916dfcb252edf89a043d0789e7af8b4c84207c64774e4c3605275"):
            return [
                Core(-565, 565, -278, 224, 1, 92, 5), // plinth
                Core(-600, 600, -300, 246, 94, 2198, 6), // carcass
                Core(-591.5, -4.5, 245, 269, 104, 2185), // door 0
                Core(-53, -45, 288, 300, 894, 1286), // handle 0
                Core(4.5, 591.5, 245, 269, 104, 2185), // door 1
                Core(45, 53, 288, 300, 894, 1286), // handle 1
            ]
        case ("floe.starter.original.base-cabinet-800",
              "947f7abab0f4839be35fa184788fd8366bcd7f20f3c931325a3d8980c1ea9ddd"):
            return [
                Core(-376, 376, -292, 186, 1, 115, 6), // toe kick
                Core(-394, 394, -297, 233, 116, 862, 5), // carcass
                Core(-386, -4, 232, 254, 126, 667), // door 0
                Core(-268, -122, 273, 285, 620, 628), // door pull 0
                Core(4, 386, 232, 254, 126, 667), // door 1
                Core(122, 268, 273, 285, 620, 628), // door pull 1
                Core(-386, 386, 232, 254, 683, 849), // drawer
                Core(-132, 132, 273, 285, 762, 770), // drawer pull
                Core(-400, 400, -300, 300, 865, 897, 9), // countertop
            ]
        default: return []
        }
    }

    // Inner sections from the exact shipped OBJ rings, not their outer
    // envelopes. Other versions use only their own verified panels, if available.
    private static func authoredCores(digest: String) -> [Core] {
        switch digest {
        case "76afdf4b5cb0f9e9ea1ac44b746ba3ed043e95b9f0b27810fd833feae7dfa00d": // writing_desk_1200
            return [
                Core(-600, 600, -300, 300, 723, 747, 24), // desktop
                Core(-562, -518, -250, -206, 2, 718, 8), // upright
                Core(-562, -518, 206, 250, 2, 718, 8), // upright
                Core(-559, -521, -206, 206, 101, 136, 6), // stretcher
                Core(-518, 213, -249, -227, 495, 719, 4), // apron
                Core(233, 539, -237, 205, 1, 61, 8), // plinth
                Core(213, 559, -266, 230, 63, 719, 7), // pedestal
                Core(217, 555, 232, 248, 74, 341), // drawer0
                Core(317, 455, 270.5, 279.5, 295.5, 298.5), // handle0
                Core(217, 555, 232, 248, 360, 528), // drawer1
                Core(317, 455, 270.5, 279.5, 482.5, 485.5), // handle1
                Core(217, 555, 232, 248, 547, 708), // drawer2
                Core(317, 455, 270.5, 279.5, 662.5, 665.5), // handle2
            ]
        case "b6ec34c0060debbfc7ddc1e5f6c4b708efc8cca466ec1f5d6c38081b81ed44f9": // nightstand_450
            return [
                Core(-215, 215, -193, 181, 85, 104, 9), // base
                Core(-215, -195, -193, 181, 106, 475, 5), // side
                Core(195, 215, -193, 181, 106, 475, 5), // side
                Core(-195, 195, -193, -179, 106, 475, 3), // back
                Core(-192, 192, -176, 154, 109, 292, 6), // drawer box
                Core(-193, 193, 150.5, 167.5, 113, 289), // drawer
                Core(-195, 195, -179, 181, 297, 313, 5), // shelf
                Core(-225, 225, -200, 200, 478, 498, 21), // top
            ] + supports(table: false)
        case "eddf5c505e37d1d5785e9154e578a0f57f25affa30c6ccaf6b2a4e07b5e66b0c": // coffee_table_900
            return [
                Core(-450, 450, -250, 250, 376, 396, 120), // top
                Core(-312, 312, -178, 178, 125, 139, 68), // shelf
                Core(-336, 336, -165, -137, 96, 121, 7), // rail
                Core(-336, 336, 137, 165, 96, 121, 7), // rail
            ] + supports(table: true)
        case "9753143939c90eddb4f8a579b194090cc70102bfc8d4ba4b0d58a7fa0293d0b2": // bookcase_800
            return [
                Core(-376, 376, -138, 122, 1, 69, 4), // plinth
                Core(-400, 400, -150, 150, 71, 93, 6), // deck
                Core(-400, 400, -150, 150, 1777, 1799, 6), // top
                Core(-397, -375, -148, 148, 95, 1775, 4), // side
                Core(375, 397, -148, 148, 95, 1775, 4), // side
                Core(-375, 375, -148, -138, 95, 1775, 3), // back
                Core(-375, 375, -138, 142, 433, 451, 4), // shelf
                Core(-375, 375, -138, 142, 769, 787, 4), // shelf
                Core(-375, 375, -138, 142, 1105, 1123, 4), // shelf
                Core(-375, 375, -138, 142, 1441, 1459, 4), // shelf
                Core(-129, -111, -138, 140, 95, 431, 4), // divider
                Core(121, 139, -138, 140, 789, 1103, 4), // divider
                Core(-129, -111, -138, 140, 1461, 1775, 4), // divider
            ]
        default: return []
        }
    }
}

/// Immutable obstacles for one project revision and one storey. Built again
/// at commit even when the gesture already has a matching preview.
struct BuildingRoomPolicy {
    typealias G = BuildingRoomClearance
    typealias V = G.V
    let floor: UUID
    let barriers: [(UUID, G.Wall)]
    private var panels: BuildingFurnitureContact.Panels
    private let surfaces: [UUID: CADRoomSurface.Placed]
    private let cabinetParts: [G.Part]
    private let occupied: [(UUID, [G.Part], [G.Part])]
    // Same storey and conservative body footprints used by validateBoards.
    var cabinetObstacles: [G.Part] { cabinetParts + occupied.flatMap { $0.1 } }
    let envelope: BuildingRoomOutline?
    let overhead: [G.Part]

    init(floor: UUID, snapshot: BuildingWallSnapshot, building: CADBuildingDocument?,
         furniture: [FloeBuildingCADFurnitureBinding], rooms: [FloeBuildingCADRoomBinding], joint: CADWallJoints,
         panels: BuildingFurnitureContact.Panels = [:],
         cabinets: [FloeBuildingCADCabinetBinding] = []) throws {
        cabinetParts = try cabinets.filter { $0.placement?.storeyID == floor }.flatMap {
            try G.parts($0.roomCorners().flatMap { $0 })
        }
        self.panels = panels
        self.floor = floor
        guard let level = snapshot.storeys.first(where: { $0.id == floor }) else { throw G.Conflict.geometry }
        let walls = snapshot.walls.filter { $0.storeyID == floor }
        let openings = (building?.elements ?? []).filter { $0.kind == .door && $0.storeyID == floor }
        if let building, let storey = building.storeys.first(where: { $0.id == floor }) {
            overhead = building.elements.filter { $0.storeyID == floor && $0.kind == .space }.map {
                BuildingRoomTopology.overhead($0, floor: storey)
            }
        } else { overhead = [] }
        barriers = try walls.map { wall in
            let run = joint.runs[wall.id]
            let a = run?.a ?? wall.a, b = run?.b ?? wall.b
            guard wall.a.count == 2, wall.b.count == 2 else { throw G.Conflict.geometry }
            let bottom = level.elevationMM + wall.baseOffsetMM
            let doors = openings.compactMap { opening -> G.Wall.Door? in
                guard opening.hostID == wall.id, let start = opening.offsetMM,
                      let width = opening.widthMM else { return nil }
                let sill = bottom + opening.baseOffsetMM
                return .init(offset: start - (run?.start ?? 0), width: width, low: sill, high: sill + opening.heightMM)
            }
            return (wall.id, .init(a: V(a[0], a[1]), b: V(b[0], b[1]),
                width: wall.thicknessMM, low: bottom, high: bottom + wall.heightMM, doors: doors))
        }
        var currentSurfaces = [UUID: CADRoomSurface.Placed]()
        occupied = try furniture.filter { $0.onFloor(floor, in: building, snapshot: snapshot) }.map {
            guard let body = $0.placedBodyCorners else { throw G.Conflict.geometry }
            let cores = try BuildingFurnitureContact.solids($0, panels: panels)
            currentSurfaces[$0.instanceID] = BuildingFurnitureContact.surface($0, panels: panels)
            return ($0.instanceID, try G.parts(body), cores)
        }
        surfaces = currentSurfaces
        // Only an unambiguous closed, four-wall floor has an outside here.
        // A partial room record never fences off the rest of a floor.
        let outline = building.flatMap { model in
            BuildingRoomOutline.measured(in: model, rooms: rooms).first(where: { $0.storeyID == floor })
                ?? BuildingRoomOutline(model, storeyID: floor)
        }
        envelope = outline.flatMap { Set($0.wallIDs) == Set(walls.map(\.id)) ? $0 : nil }
    }

    private func validate(parts: [G.Part], cores: [G.Part], moving: UUID? = nil, from delta: V = .zero,
                          surface: CADRoomSurface.Placed? = nil) throws {
        let old = occupied.first { $0.0 == moving }?.1 ?? []
        guard !parts.isEmpty, moving == nil || old.count == parts.count else { throw G.Conflict.geometry }
        for ceiling in overhead where parts.contains(where: { $0.overlaps(ceiling) }) {
            throw BuildingRoomTopology.Issue.contents
        }
        // Use the oriented boards, never a solid box spanning the empty bays.
        if !cabinetParts.isEmpty, parts.contains(where: { body in
            cabinetParts.contains { body.overlaps($0, from: delta) }
        }) { throw G.Conflict.occupied }
        var returning = [UUID: Set<Int>]()
        if let room = envelope {
            for k in 0...1 {
                let low = room.minimum[k] - G.epsilon, high = room.maximum[k] + G.epsilon
                guard parts.allSatisfy({ part in part.points.allSatisfy { $0[k] >= low && $0[k] <= high } }) else {
                    throw G.Conflict.outside
                }
                // An old multipart item can straddle a wall, e.g. feet on
                // opposite sides. Exempt only the outside parts on that edge,
                // for an inward move into a fully validated destination.
                for (i, part) in old.enumerated() {
                    if delta[k] < 0, part.points.contains(where: { $0[k] < low }) {
                        returning[room.wallIDs[k == 0 ? 3 : 0], default: []].insert(i)
                    }
                    if delta[k] > 0, part.points.contains(where: { $0[k] > high }) {
                        returning[room.wallIDs[k == 0 ? 1 : 2], default: []].insert(i)
                    }
                }
            }
        }
        for (id, wall) in barriers {
            try wall.check(parts, old: old, from: delta, returning: returning[id] ?? [])
        }
        try BuildingFurnitureContact.validate(parts: parts, cores: cores, moving: moving, occupied: occupied,
                                               surface: surface, surfaces: surfaces)
    }

    static func containedPanels(_ pose: FloeBuildingCADCabinetPlacement, corners: [[[Double]]],
                                in model: CADBuildingDocument) throws -> [G.Part] {
        guard let level = model.storeys.first(where: { $0.id == pose.storeyID }),
              let room = model.elements.first(where: {
                  $0.id == pose.roomID && $0.kind == .space && $0.storeyID == level.id
              }), room.a.count == 2, room.b.count == 2,
              abs(pose.floorMM - (level.elevationMM + room.baseOffsetMM)) <= G.epsilon,
              !corners.isEmpty, corners.allSatisfy({ $0.count == 8 }) else { throw G.Conflict.geometry }
        let top = BuildingRoomTopology.overhead(room, floor: level).lower
        let parts = try G.parts(corners.flatMap { $0 })
        for part in parts {
            guard part.lower >= pose.floorMM - G.epsilon, part.upper <= top + G.epsilon else {
                throw BuildingRoomTopology.Issue.contents
            }
            for axis in 0...1 {
                let low = min(room.a[axis], room.b[axis]), high = max(room.a[axis], room.b[axis])
                guard part.points.allSatisfy({ $0[axis] >= low - G.epsilon && $0[axis] <= high + G.epsilon })
                else { throw G.Conflict.outside }
            }
        }
        return parts
    }

    func validateCabinet(_ pose: FloeBuildingCADCabinetPlacement, corners: [[[Double]]],
                         in model: CADBuildingDocument, from source: FloeBuildingCADCabinetBinding? = nil) throws {
        guard floor == pose.storeyID else { throw G.Conflict.geometry }
        let final = try Self.containedPanels(pose, corners: corners, in: model)
        if let source, let prior = source.placement {
            guard prior.storeyID == pose.storeyID, prior.floorMM == pose.floorMM,
                  prior.roomID == pose.roomID || (prior.liftMM == pose.liftMM &&
                     (prior.yawDegrees - pose.yawDegrees).truncatingRemainder(dividingBy: 360) == 0)
            else { throw G.Conflict.crossing }
            // Translate the original measured boards before any in-place change.
            // Travel depends on XY alone, never on recipe, lift or angle equality.
            let delta = V(prior.xMM - pose.xMM, prior.yMM - pose.yMM)
            if delta != .zero {
                let original = try G.parts(source.roomCorners().flatMap { $0 })
                let arrival = original.map { part in
                    G.Part(part.points.map { $0 - delta }, part.lower, part.upper)
                }
                for ceiling in overhead where arrival.contains(where: { $0.overlaps(ceiling, from: delta) }) {
                    throw BuildingRoomTopology.Issue.contents
                }
                try validateBoards(arrival, from: delta)
            }
        }
        try validateBoards(final, from: .zero)
    }

    private func validateBoards(_ parts: [G.Part], from delta: V) throws {
        // Same conservative per-body rule in both directions, including
        // external meshes for which no solid decomposition was certified.
        for (_, bodies, _) in occupied where parts.contains(where: { board in
            bodies.contains { board.overlaps($0, from: delta) }
        }) { throw G.Conflict.occupied }
        try validate(parts: parts, cores: parts, from: delta)
    }

    // The new source bodies do not exist until import. Only read them
    // inside the existing acceptance transaction, before recording history.
    @MainActor func including(_ binding: FloeBuildingCADFurnitureBinding,
                              in document: FloeCADDocument) -> Self {
        let added = BuildingFurnitureContact.panels([binding], in: document)
        guard !added.isEmpty else { return self }
        var next = self
        next.panels.merge(added) { _, actual in actual }
        return next
    }

    func validate(_ binding: FloeBuildingCADFurnitureBinding, moving old: FloeBuildingCADFurnitureBinding? = nil) throws {
        guard let corners = binding.placedBodyCorners else { throw G.Conflict.geometry }
        var from = V.zero
        if let old {
            guard old.instanceID == binding.instanceID, let first = BuildingFurnitureFootprint(old),
                  let end = BuildingFurnitureFootprint(binding) else { throw G.Conflict.geometry }
            from = first.center - end.center
        }
        let cores = try BuildingFurnitureContact.solids(binding, panels: panels)
        try validate(parts: G.parts(corners), cores: cores, moving: old?.instanceID, from: from,
                     surface: BuildingFurnitureContact.surface(binding, panels: panels))
    }

    // A duplicate has a travel path but cannot use the original's recovery
    // exception or ignore it when checking the destination for stacking.
    func validateCopy(_ parts: [G.Part], center: V, target: FloeBuildingCADFurnitureBinding,
                      lift: Double = 0, from source: FloeBuildingCADFurnitureBinding) throws {
        guard let frame = BuildingFurnitureFootprint(source),
              occupied.contains(where: { $0.0 == source.instanceID }) else { throw G.Conflict.geometry }
        let cores = try BuildingFurnitureContact.solids(target, panels: panels, lift: lift)
        try validate(parts: parts, cores: cores, from: frame.center - center,
                     surface: BuildingFurnitureContact.surface(target, panels: panels, lift: lift))
    }

    func validateCopy(_ target: FloeBuildingCADFurnitureBinding, from source: FloeBuildingCADFurnitureBinding) throws {
        guard let frame = BuildingFurnitureFootprint(target), let corners = target.placedBodyCorners else {
            throw G.Conflict.geometry
        }
        try validateCopy(G.parts(corners), center: frame.center, target: target, from: source)
    }

    /// Preview verified bottom-centred dimensions before download. The transaction
    /// checks the measured binding again before adding history or pins.
    func preview(_ item: BuildingPlanItem, center: [Double], yaw: Double, bottom: Double) throws {
        guard center.count == 2, center.allSatisfy(\.isFinite), yaw.isFinite, bottom.isFinite else {
            throw G.Conflict.geometry
        }
        switch item {
        case .basic, .collection: break
        case .fixture(let local):
            guard let model = BuildingFurnitureContact.library[local.assetID],
                  model.version == local.version, model.digest == local.digest else { return }
        default: return
        }
        let d = item.dimensions
        let angle = yaw * Double.pi / 180
        let u = V(cos(angle),sin(angle)) * (d.x / 2)
        let v = V(-sin(angle),cos(angle)) * (d.y / 2)
        let p = V(center[0],center[1])
        let cores = BuildingFurnitureContact.preview(asset: item.key.assetID, center: p, yaw: yaw, bottom: bottom)
        try validate(parts: [.init([p-u-v,p+u-v,p+u+v,p-u+v],bottom,bottom+d.z)], cores: cores)
    }

    func resolve(_ edit: BuildingFurnitureMove, for selection: BuildingFurnitureSelection,
                 copying: Bool = false) throws -> FloeBuildingCADFurnitureBinding {
        guard selection.floor == floor else { throw G.Conflict.geometry }
        let pose = try edit.resolve(selection)
        let target = try selection.item.repositioned(x: pose.planXMM, y: pose.planYMM, yaw: pose.yawDegrees)
        if copying { try validateCopy(target, from: selection.item) }
        else { try validate(target, moving: selection.item) }
        return target
    }

    /// Snap only to the original side and only when the item actually fits
    /// along this finite wall. No snap may bypass the final swept test.
    func drag(_ item: BuildingFurnitureSelection, delta: V) throws -> (V, BuildingFurnitureMove, Bool) {
        guard let footprint = BuildingFurnitureFootprint(item.item) else { throw G.Conflict.geometry }
        let pose = item.item.placementInput.pose
        func move(_ v: V) -> BuildingFurnitureMove {
            .absolute(x: pose.planXMM + v.x, y: pose.planYMM + v.y, yaw: pose.yawDegrees)
        }
        var options = [(Double, V)]()
        for wall in item.walls {
            for side in [InteriorWallSide.left, .right] {
                let m = try footprint.measure(wall, side: side)
                let gap = m.gap + simd_dot(delta, m.normal)
                let along = m.along + simd_dot(delta, m.tangent)
                if m.gap >= -G.epsilon, abs(gap) <= 35, along >= 0, along <= m.maximumAlong,
                   simd_dot(delta, m.normal) < 0 {
                    options.append((abs(gap), delta - m.normal * gap))
                }
            }
        }
        for (_, value) in options.sorted(by: { $0.0 < $1.0 }) {
            if (try? resolve(move(value), for: item)) != nil { return (value, move(value), true) }
        }
        _ = try resolve(move(delta), for: item)
        return (delta, move(delta), false)
    }
}

@MainActor extension BuildingEditorProjectSession {
    func roomPolicy(floor: UUID, snapshot: BuildingWallSnapshot,
                    building: CADBuildingDocument?, excludingCabinet: UUID? = nil) throws -> BuildingRoomPolicy {
        try .init(floor: floor, snapshot: snapshot, building: building,
            furniture: cad.manifest.furniture, rooms: cad.manifest.building?.rooms ?? [],
            joint: building.map { try nativeDocument.authoredBuildingJoints($0) } ?? CADWallJoints([]),
            panels: BuildingFurnitureContact.panels(cad.manifest.furniture.filter {
                $0.onFloor(floor, in: building, snapshot: snapshot)
            }, in: nativeDocument), cabinets: cad.manifest.cabinets.filter { $0.cabinetID != excludingCabinet })
    }
}
#endif
