// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import simd

/// Only the building host supplies a palette. All dimensions come from the
/// current CAD model. Display trim never enters the document or export graph.
public nonisolated struct CADBuildingPalette: Equatable, Sendable {
    public enum Opening: String, CaseIterable, Sendable {
        case lightOak, walnut, ivory, silver, graphite, champagne
        public var rgb: UInt32 {
            switch self {
            case .lightOak: 0xD4A471
            case .walnut: 0x85553A
            case .ivory: 0xECE4D6
            case .silver: 0x89959D
            case .graphite: 0x46505A
            case .champagne: 0xBAA683
            }
        }
    }
    /// Display-only default, supplied by the building editor, never serialized.
    public var whiteWallTile: Data? = nil
    public var leftTiles: [UUID: Data] = [:]
    public var rightTiles: [UUID: Data] = [:]
    public var left: [UUID: UInt32] = [:]
    public var right: [UUID: UInt32] = [:]
    /// IDs of existing rectangular spaces and authored slabs only.
    public var floors: [UUID: UInt32] = [:]
    public var floorTiles: [UUID: Data] = [:]
    public var floorRepeatMM: [UUID: SIMD2<Double>] = [:]
    public var leftRepeatMM: [UUID: SIMD2<Double>] = [:]
    public var rightRepeatMM: [UUID: SIMD2<Double>] = [:]

    /// At a recorded slab, offer that slab rather than covering its finish with a second plane.
    /// Do not infer associations by name, wall count or array position.
    public static func floorSurfaces(in model: CADBuildingDocument) -> [CADBuildingElement] {
        let slabs = model.elements.filter { $0.kind == .slab }
        return model.elements.filter { element in
            guard element.a.count == 2, element.b.count == 2 else { return false }
            if element.kind == .slab { return true }
            guard element.kind == .space else { return false }
            return !slabs.contains { slab in
                guard slab.storeyID == element.storeyID,
                      slab.a.count == 2, slab.b.count == 2,
                      slab.baseOffsetMM <= element.baseOffsetMM + 0.25,
                      slab.baseOffsetMM + slab.thicknessMM >= element.baseOffsetMM else { return false }
                for axis in 0...1 {
                    let lo = max(min(element.a[axis], element.b[axis]), min(slab.a[axis], slab.b[axis]))
                    let hi = min(max(element.a[axis], element.b[axis]), max(slab.a[axis], slab.b[axis]))
                    if hi <= lo { return false }
                }
                return true
            }
        }
    }

    public var openings: [UUID: Opening] = [:]
    public init() {}
}

private struct CADBuildingPaletteKey: EnvironmentKey {
    static let defaultValue: CADBuildingPalette? = nil
}

public extension EnvironmentValues {
    var cadBuildingPalette: CADBuildingPalette? {
        get { self[CADBuildingPaletteKey.self] }
        set { self[CADBuildingPaletteKey.self] = newValue }
    }
}

@MainActor
extension CADBuildingPalette {
    func decorate(_ source: ViewportScene, model: CADBuildingDocument) -> ViewportScene {
        var scene = source
        let elements = Dictionary(model.elements.map { ($0.bodyID, $0) }, uniquingKeysWith: { a, _ in a })
        let walls = Dictionary(model.elements.filter { $0.kind == .wall }.map { ($0.id, $0) },
                               uniquingKeysWith: { a, _ in a })
        for i in source.bodies.indices {
            let body = source.bodies[i]
            guard body.assemblyInstanceID == nil, !body.isTranslucent,
                  let element = elements[body.id.raw], !body.renderMesh.indices.isEmpty else { continue }
            if element.kind == .slab, let finish = floors[element.id] {
                guard body.material == nil, body.faceMaterials.isEmpty else { continue }
                // Keep the underside and edges as authored.
                let mesh = body.renderMesh
                let top = (0..<mesh.triangleCount).filter { index in
                    let vertex = Int(mesh.indices[3 * index])
                    guard mesh.normals.indices.contains(vertex) else { return false }
                    let normal = body.modelMatrix * SIMD4(mesh.normals[vertex], 0)
                    return simd_normalize(SIMD3(normal.x, normal.y, normal.z)).y > 0.999
                }
                if !top.isEmpty {
                    var material = Self.paint(finish, roughness: 0.74)
                    if mesh.texcoords == nil, let tile = floorTiles[element.id],
                       let scale = Self.validScale(floorRepeatMM[element.id]),
                       let textured = Self.tileMaterial(tile) {
                        let vertices = mesh.positions.map { body.modelMatrix * SIMD4<Float>($0, 1) }
                        scene.bodies[i].renderMesh.texcoords = vertices.map { SIMD2($0.x / scale.x, $0.z / scale.y) }
                        scene.bodies[i].meshRevision = Self.uvRevision(body.meshRevision, scale, .zero)
                        material = textured
                    }
                    scene.bodies[i].faceMaterials = [.init(faceIndex: 1, triangles: top, material: material)]
                }
            } else if element.kind == .wall {
                // Explicit native face assignments and in-progress material
                // previews retain priority over plan finishes and defaults.
                guard body.material == nil else { continue }
                // Preserve native material previews, face UVs and existing mesh
                // charts. Only the display copy receives the plaster mapping.
                if whiteWallTile != nil || leftTiles[element.id] != nil || rightTiles[element.id] != nil,
                   body.faceMaterials.isEmpty,
                   body.renderMesh.texcoords == nil,
                   let uv = Self.wallCoordinates(body, wall: element, repeatMM: .init(repeating: 1000)) {
                    let leftScale = Self.validScale(leftRepeatMM[element.id]) ?? .init(repeating: 1000)
                    let rightScale = Self.validScale(rightRepeatMM[element.id]) ?? .init(repeating: 1000)
                    scene.bodies[i].renderMesh.texcoords = Self.sideCoordinates(uv, body: body, wall: element,
                                                                                left: leftScale, right: rightScale)
                    if leftScale != .init(repeating: 1000) || rightScale != .init(repeating: 1000) {
                        scene.bodies[i].meshRevision = Self.uvRevision(body.meshRevision, leftScale, rightScale)
                    }
                    if let tile = whiteWallTile {
                        scene.bodies[i].material = Self.tileMaterial(tile)
                    }
                }
                if scene.bodies[i].material == nil {
                    scene.bodies[i].material = Self.paint(0xF2EDE3, roughness: 0.84)
                }
                if body.faceMaterials.isEmpty, left[element.id] != nil || right[element.id] != nil {
                    scene.bodies[i].faceMaterials = facePaint(body, wall: element, projected: body.renderMesh.texcoords == nil && scene.bodies[i].renderMesh.texcoords != nil)
                }
            } else if element.kind == .door || element.kind == .window {
                guard let host = element.hostID, let wall = walls[host], wall.lengthMM > 0,
                      let width = element.widthMM, width > 1, element.heightMM > 1 else { continue }
                let door = element.kind == .door
                let finish = openings[element.id] ?? (door ? .lightOak : .silver)
                if body.material == nil {
                    scene.bodies[i].material = door
                        ? Self.paint(finish.rgb, roughness: 0.58)
                        : Self.paint(0x9BC7D8, roughness: 0.16, opacity: 0.34)
                }
                let trim = Self.paint(finish.rgb, roughness: door ? 0.54 : 0.32, metal: door ? 0.0 : 0.48)
                scene.bodies += Self.trim(body, wall: wall, opening: element, width: width, material: trim)
            }
        }
        if !floors.isEmpty {
            for room in Self.floorSurfaces(in: model) where room.kind == .space {
                guard let rgb = floors[room.id],
                      let storey = model.storeys.first(where: { $0.id == room.storeyID }) else { continue }
                // A room has no solid. Use only its recorded clear footprint, never a wall loop.
                // Keep the scene decoration out of the CAD document and its takeoff.
                let w = abs(room.b[0] - room.a[0]), d = abs(room.b[1] - room.a[1])
                let center = SIMD4<Float>(Float((room.a[0] + room.b[0]) / 2),
                    Float(storey.elevationMM + room.baseOffsetMM + 0.25),
                    -Float((room.a[1] + room.b[1]) / 2), 1)
                let matrix = simd_float4x4(columns: (SIMD4(Float(w),0,0,0), SIMD4(0,1,0,0),
                                                      SIMD4(0,0,Float(d),0), center))
                var finish = Self.paint(rgb, roughness: 0.74)
                var plane = Self.floorPlane
                var revision: UInt64 = 1
                if let tile = floorTiles[room.id], let scale = Self.validScale(floorRepeatMM[room.id]),
                   let textured = Self.tileMaterial(tile) {
                    let extent = SIMD2(Float(w), Float(d)) / scale
                    plane.texcoords = [SIMD2(0,extent.y),extent,SIMD2(extent.x,0),.zero]
                    revision = Self.uvRevision(revision, scale, extent)
                    finish = textured
                }
                scene.bodies.append(BodyDrawable(
                    id: BodyID(raw: CADBuildingIdentity.uuid(room.id, "display-floor")),
                    renderMesh: plane, edges: nil, meshRevision: revision,
                    modelMatrix: matrix, baseColor: finish.baseColor, material: finish))
            }
        }
        return scene
    }

    private static func validScale(_ scale: SIMD2<Double>?) -> SIMD2<Float>? {
        guard let scale, (1...100_000).contains(scale.x), (1...100_000).contains(scale.y) else { return nil }
        return SIMD2(Float(scale.x), Float(scale.y))
    }

    private static func uvRevision(_ base: UInt64, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> UInt64 {
        // The render cache can outlive a finish or size change on the same CAD body.
        var hash = Hasher()
        hash.combine(base)
        hash.combine(a)
        hash.combine(b)
        return UInt64(truncatingIfNeeded: hash.finalize())
    }

    static func sideCoordinates(_ uv: [SIMD2<Float>], body: BodyDrawable, wall: CADBuildingElement,
                                left: SIMD2<Float>, right: SIMD2<Float>) -> [SIMD2<Float>] {
        let unit = SIMD2<Float>(repeating: 1000)
        guard (left != unit || right != unit), wall.lengthMM > 0,
              uv.count == body.renderMesh.normals.count else { return uv }
        let normal = SIMD3<Float>(Float((wall.a[1] - wall.b[1]) / wall.lengthMM), 0,
                                  Float((wall.a[0] - wall.b[0]) / wall.lengthMM))
        return uv.indices.map { index in
            let n = body.modelMatrix * SIMD4(body.renderMesh.normals[index], 0)
            let dot = simd_dot(simd_normalize(SIMD3(n.x, n.y, n.z)), normal)
            if dot > 0.999 { return uv[index] * (unit / left) }
            if dot < -0.999 { return uv[index] * (unit / right) }
            return uv[index]
        }
    }

    private static let floorPlane = RenderMesh(
        positions: [SIMD3(-0.5,0,0.5), SIMD3(0.5,0,0.5), SIMD3(0.5,0,-0.5), SIMD3(-0.5,0,-0.5)],
        normals: Array(repeating: SIMD3(0,1,0), count: 4), indices: [0,1,2,0,2,3])

    private static func paint(_ rgb: UInt32, roughness: Double, metal: Double = 0,
                              opacity: Double = 1) -> BodyMaterial {
        func component(_ shift: UInt32) -> Double {
            let c = Double((rgb >> shift) & 255) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        var spec = BodyMaterialSpec.default
        spec.baseColor = SIMD4(component(16), component(8), component(0), opacity)
        spec.roughness = roughness
        spec.metallic = metal
        return BodyMaterial(spec: spec, meshHasTexcoords: false, revision: 0)
    }

    /// Project in wall millimetres, including after subtraction has baked the
    /// placement into world-space vertices. The same origin spans both sides
    /// of each opening. The reveal and cap use the other two box planes.
    static func wallCoordinates(_ body: BodyDrawable, wall: CADBuildingElement,
                                repeatMM: SIMD2<Double>) -> [SIMD2<Float>]? {
        let mesh = body.renderMesh
        let length = wall.lengthMM
        guard length.isFinite, length > 0, repeatMM.x.isFinite, repeatMM.y.isFinite,
              repeatMM.x > 0, repeatMM.y > 0, mesh.positions.count == mesh.normals.count,
              !mesh.positions.isEmpty, !mesh.indices.isEmpty else { return nil }
        let u = Float((wall.b[0] - wall.a[0]) / length)
        let v = Float((wall.b[1] - wall.a[1]) / length)
        let origin = SIMD3<Float>(Float(wall.a[0]), 0, -Float(wall.a[1]))
        func local(_ p: SIMD3<Float>, w: Float) -> SIMD3<Float> {
            let q = body.modelMatrix * SIMD4<Float>(p, w)
            let x = q.x - origin.x * w
            let z = q.z - origin.z * w
            return SIMD3(u * x - v * z, q.y, v * x + u * z)
        }
        return MaterialUVProjector.project(positions: mesh.positions.map { local($0, w: 1) },
                                           normals: mesh.normals.map { local($0, w: 0) },
                                           indices: mesh.indices,
                                           mapping: .init(source: .boxProjection, scaleMM: repeatMM))
    }

    private static func tileMaterial(_ bytes: Data) -> BodyMaterial? {
        var appearance = BodyMaterialSpec.default
        appearance.baseColor = SIMD4(1, 1, 1, 1)
        appearance.roughness = 0.84
        appearance.metallic = 0
        appearance.baseColorTexture = bytes
        let finish = BodyMaterial(spec: appearance, meshHasTexcoords: true, revision: 0)
        return finish.hasAnyMap ? finish : nil
    }

    private func facePaint(_ body: BodyDrawable, wall: CADBuildingElement, projected: Bool) -> [BodyFaceMaterial] {
        func surface(_ bytes: Data?, color: UInt32) -> BodyMaterial {
            if projected, let bytes, let material = Self.tileMaterial(bytes) { return material }
            return Self.paint(color, roughness: 0.76)
        }
        guard wall.lengthMM > 0 else { return [] }
        let normal = SIMD3<Float>(Float((wall.a[1] - wall.b[1]) / wall.lengthMM), 0,
                                  Float((wall.a[0] - wall.b[0]) / wall.lengthMM))
        let mesh = body.renderMesh
        var positive: [Int] = [], negative: [Int] = []
        for index in 0..<mesh.triangleCount {
            let vertex = Int(mesh.indices[3 * index])
            guard mesh.normals.indices.contains(vertex) else { continue }
            let n = body.modelMatrix * SIMD4(mesh.normals[vertex], 0)
            let cosine = simd_dot(simd_normalize(SIMD3(n.x,n.y,n.z)), normal)
            if cosine > 0.999 { positive.append(index) }
            if cosine < -0.999 { negative.append(index) }
        }
        var result: [BodyFaceMaterial] = []
        if let color = left[wall.id], !positive.isEmpty {
            result.append(.init(faceIndex: 1, triangles: positive, material: surface(leftTiles[wall.id], color: color)))
        }
        if let color = right[wall.id], !negative.isEmpty {
            result.append(.init(faceIndex: 2, triangles: negative, material: surface(rightTiles[wall.id], color: color)))
        }
        return result
    }

    /// The same unit mesh is drawn at each jamb/head/sill. Its placement is
    /// referenced to the live leaf/glazing, not a fixed screen projection.
    private static func trim(_ body: BodyDrawable, wall: CADBuildingElement, opening: CADBuildingElement,
                             width: Double, material: BodyMaterial) -> [BodyDrawable] {
        let bounds = body.renderMesh.localAABB
        let mid = body.modelMatrix * SIMD4((bounds.min + bounds.max) * 0.5, 1)
        let center = SIMD3(mid.x, mid.y, mid.z)
        let x = SIMD3<Float>(Float((wall.b[0] - wall.a[0]) / wall.lengthMM), 0,
                             Float((wall.a[1] - wall.b[1]) / wall.lengthMM))
        let y = SIMD3<Float>(0,1,0), z = simd_cross(x, y)
        let w = Float(width), h = Float(opening.heightMM), door = opening.kind == .door
        let strip = min(door ? 65 : 55, min(w,h) * 0.12)
        let depth = Float(wall.thicknessMM) + (door ? 24 : 6)
        func rail(_ name: String, _ u: Float, _ v: Float, _ a: Float, _ b: Float) -> BodyDrawable {
            let id = BodyID(raw: CADBuildingIdentity.uuid(opening.id, "display-" + name))
            let matrix = simd_float4x4(columns: (SIMD4(x * a,0), SIMD4(y * b,0), SIMD4(z * depth,0),
                                               SIMD4(center + x * u + y * v,1)))
            return BodyDrawable(id: id, renderMesh: block, edges: nil, meshRevision: 1,
                                modelMatrix: matrix, baseColor: material.baseColor, material: material)
        }
        let dx = (w - strip) / 2, dy = (h - strip) / 2
        var parts = [rail("left", -dx, 0, strip,h), rail("right", dx,0,strip,h),
                     rail("head", 0,dy,w - 2 * strip,strip)]
        if !door {
            parts.append(rail("sill", 0,-dy,w - 2 * strip,strip))
            if w >= 950 { parts.append(rail("mullion", 0,0,strip * 0.72,h - 2 * strip)) }
        }
        return parts
    }

    private static let block: RenderMesh = {
        var mesh = RenderMesh(positions: [], normals: [], indices: [])
        let x = SIMD3<Float>(1,0,0), y = SIMD3<Float>(0,1,0), z = SIMD3<Float>(0,0,1)
        for (n,u) in [(x,y), (-x,y), (y,z), (-y,z), (z,x), (-z,x)] {
            let v = simd_cross(n,u), start = UInt32(mesh.positions.count)
            for corner in [-u-v,u-v,u+v,-u+v] {
                mesh.positions.append((n + corner) * 0.5)
                mesh.normals.append(n)
            }
            mesh.indices += [start,start+1,start+2,start,start+2,start+3]
        }
        return mesh
    }()
}
#endif
