// SPDX-License-Identifier: MPL-2.0
import Foundation
import simd

/// Persistent furniture identity, distinct from both mesh and assembly identities.
public nonisolated struct CADRoomItem: Equatable, Sendable {
    public let id: UUID
    public let sources: [UUID]
    public let occurrences: [UUID]
    public let selectable: Bool

    // Unknown ownership is visible for inspection, never inferred from a transform.
    public let storeyID: UUID?

    public init(id: UUID, sources: [UUID], occurrences: [UUID], selectable: Bool, storeyID: UUID? = nil) {
        self.storeyID = storeyID
        self.id = id
        self.sources = sources
        self.occurrences = occurrences
        self.selectable = selectable
    }
}

/// Local to the architectural viewport. Never writes a CAD camera or a history entry.
nonisolated struct CADRoomCameraPose: Equatable, Sendable {
    struct Box: Equatable, Sendable {
        let low: SIMD3<Float>
        let high: SIMD3<Float>
        var center: SIMD3<Float> { (low + high) * 0.5 }

        init?(_ low: SIMD3<Float>, _ high: SIMD3<Float>) {
            guard (0..<3).allSatisfy({ low[$0].isFinite && high[$0].isFinite && low[$0] <= high[$0] }) else { return nil }
            self.low = low
            self.high = high
        }

        func includes(_ point: SIMD3<Float>, padding: Float = 0) -> Bool {
            (0..<3).allSatisfy { point[$0] >= low[$0] - padding && point[$0] <= high[$0] + padding }
        }
    }

    var camera: TurntableCamera
    var lookingAround = false

    static func framed(_ box: Box, aspect: Float, elevation: Float = .pi * 0.38) -> Self {
        var view = TurntableCamera()
        view.elevation = elevation
        view.fit(boundsMin: box.low, boundsMax: box.high, aspect: aspect)
        return Self(camera: view)
    }

    static func plan(_ box: Box, aspect: Float) -> Self {
        var view = TurntableCamera()
        let size = box.high - box.low
        view.target = box.center
        view.azimuth = 0
        view.elevation = .pi / 2
        view.upVector = SIMD3(0, 0, -1)
        view.projection = .orthographic
        let halfHeight = max(size.z, size.x / max(0.01, aspect)) * 0.56
        view.distance = max(1, size.y * 0.55, halfHeight / tan(view.fovY / 2))
        return Self(camera: view)
    }

    // Look from within the room containing the subject (or nearest the
    // current aim), not from outside a solid wall with a shallow orbit.
    static func interior(rooms: [Box], aim: SIMD3<Float>, subject: Box?, obstacles: [Box]) -> Self? {
        func separation(_ box: Box) -> Float {
            let point = subject?.center ?? aim
            return simd_distance_squared(simd_clamp(point, box.low, box.high), point)
        }
        guard let room = rooms.min(by: { separation($0) < separation($1) }) else { return nil }
        let size = room.high - room.low
        guard min(size.x, size.y, size.z) > 1 else { return nil }
        let subject = subject.flatMap { room.includes($0.center) ? $0 : nil }
        var target = subject?.center ?? room.center
        if subject == nil { target.y = room.low.y + min(1050, size.y * 0.45) }
        let height = room.low.y + min(1500, size.y * 0.76)
        let dx = max(0.35 * size.x, size.x / 2 - 260)
        let dz = max(0.35 * size.z, size.z / 2 - 260)
        let center = SIMD3(room.center.x, height, room.center.z)
        let candidates: [(Float, Float)] = [(-dx, dz), (dx, dz), (-dx, -dz), (dx, -dz),
                          (0, dz), (0, -dz), (dx, 0), (-dx, 0)]
        var best: SIMD3<Float>?
        var span: Float = 0
        for (x,z) in candidates {
            let eye = center + SIMD3(x, 0, z)
            let horizontal = hypot(eye.x - target.x, eye.z - target.z)
            guard horizontal > span, !obstacles.contains(where: { $0.includes(eye, padding: 20) }) else { continue }
            best = eye
            span = horizontal
        }
        guard let eye = best else { return nil }
        let offset = eye - target
        var view = TurntableCamera()
        view.target = target
        view.distance = simd_length(offset)
        view.azimuth = atan2(offset.x, offset.z)
        view.elevation = atan2(offset.y, span)
        view.projection = .perspective(fovY: .pi * 0.38)
        return Self(camera: view, lookingAround: true)
    }

    mutating func drag(_ delta: CGSize, viewport: CGSize) {
        guard delta != .zero else { return }
        let eye = camera.position
        if camera.projection == .orthographic {
            // Leave the pole with the ordinary Y-up basis. Keeping -Z as
            // up after orbiting through the horizon would invert the view.
            camera.projection = .perspective(fovY: TurntableCamera.defaultFovY)
            camera.upVector = SIMD3(0, 1, 0)
        }
        camera.navigateDrag(deltaPixels: delta, viewportSize: viewport, planar: false)
        if lookingAround { camera.target += eye - camera.position }
    }
}

/// Only the architectural presentation removes redundant import geometry.
/// Never modify document visibility, infer ownership from names, or suppress a
/// free-standing body on the strength of a stale manifest alone.
struct CADRoomLayer {
    let scene: ViewportScene
    let owners: [UUID: UUID]
    private let panes: Set<UUID>
    private let floorOverlays: Set<UUID>

    init(_ raw: ViewportScene, liveSources: [UUID: UUID], items: [CADRoomItem],
         transparentPanes: Set<UUID> = [], floorOverlays: Set<UUID> = [],
         editingStorey: UUID? = nil, overview: Bool = false) {
        self.panes = transparentPanes
        self.floorOverlays = floorOverlays
        let rows = Dictionary(grouping: raw.bodies, by: { $0.id.raw })
        let itemCount = Dictionary(grouping: items, by: \.id)
        let sourceCount = Dictionary(grouping: items.flatMap(\.sources), by: { $0 })
        let occurrenceCount = Dictionary(grouping: items.flatMap(\.occurrences), by: { $0 })
        var excluded = Set<UUID>()
        var offStorey = Set<UUID>()
        var ownership = [UUID: UUID]()
        for item in items {
            guard itemCount[item.id]?.count == 1, !item.sources.isEmpty,
                  item.sources.count == item.occurrences.count,
                  zip(item.sources, item.occurrences).allSatisfy({ source, instance in
                      sourceCount[source]?.count == 1 && occurrenceCount[instance]?.count == 1
                          && liveSources[instance] == source && rows[instance]?.count == 1
                          && rows[instance]?.first?.assemblyInstanceID == instance
                          && rows[instance]?.first?.renderMesh.indices.isEmpty == false
                          && occurrenceCount[source] == nil
                  }) else { continue }
            excluded.formUnion(item.sources)
            if overview { continue }
            if let editingStorey, let owner = item.storeyID, owner != editingStorey {
                offStorey.formUnion(item.occurrences)
            } else if item.selectable, editingStorey == nil || item.storeyID == editingStorey {
                for id in item.occurrences { ownership[id] = item.id }
            }
        }
        var displayed = raw
        displayed.bodies.removeAll { body in
            if let instance = body.assemblyInstanceID {
                return body.id.raw == instance && offStorey.contains(instance)
            }
            return excluded.contains(body.id.raw)
        }
        scene = displayed
        owners = ownership
    }

    private init(scene: ViewportScene, owners: [UUID:UUID], panes: Set<UUID>, floorOverlays: Set<UUID>) {
        self.panes = panes
        self.floorOverlays = floorOverlays
        self.scene = scene
        self.owners = owners
    }

    func presenting(_ view: ViewportScene) -> Self {
        Self(scene: view, owners: owners, panes: panes, floorOverlays: floorOverlays)
    }

    // Only the actual displayed occurrences owned by this instance count.
    // The source mesh can be at the origin and another copy can share its name.
    func bounds(of item: UUID? = nil) -> CADRoomCameraPose.Box? {
        var frame = scene
        if let item {
            frame = ViewportScene()
            frame.bodies = scene.bodies.filter { owners[$0.id.raw] == item }
        }
        guard let box = frame.worldBounds else { return nil }
        return .init(box.min, box.max)
    }

    func indoorObstacles() -> [CADRoomCameraPose.Box] {
        scene.bodies.compactMap { part in
            guard part.assemblyInstanceID != nil, !part.renderMesh.indices.isEmpty else { return nil }
            var single = ViewportScene()
            single.bodies = [part]
            guard let box = single.worldBounds else { return nil }
            return .init(box.min, box.max)
        }
    }

    // Keep the render scene intact. Only whole transparent window panes can
    // pass a ray. Rails, solid doors and unrelated translucent materials cannot.
    private func front(_ ray: Ray) -> PickHit? {
        guard !panes.isEmpty else { return HitTester.pickBody(ray: ray, in: scene) }
        var targets = scene
        targets.bodies.removeAll {
            $0.assemblyInstanceID == nil && panes.contains($0.id.raw)
        }
        return HitTester.pickBody(ray: ray, in: targets)
    }

    func visibleFloor(_ ray: Ray, elevation: Double) -> SIMD2<Double>? {
        let y = Float(elevation)
        guard y.isFinite, ray.direction.y < 0,
              let t = ray.intersect(planePoint: .init(0,y,0), planeNormal: .init(0,1,0)),
              t.isFinite, t > 0 else { return nil }
        let p = ray.point(at: t)
        guard p.x.isFinite, p.z.isFinite else { return nil }
        if let stop = front(ray), stop.distance < simd_distance(p,ray.origin) {
            // CADBuildingPalette draws the floor finish 0.25 mm above this plane.
            guard floorOverlays.contains(stop.bodyID.raw),
                  abs(stop.worldPoint.y - (y + 0.25)) <= 0.01 else { return nil }
        }
        return SIMD2(Double(p.x), -Double(p.z))
    }

    func hit(_ ray: Ray) -> (id: UUID, point: SIMD3<Float>)? {
        guard let hit = front(ray), let owner = owners[hit.bodyID.raw] else { return nil }
        return (owner, hit.worldPoint)
    }

    /// The drag plane goes through the grabbed surface. Subtracting an initial
    /// floor intersection instead would make the object slip in perspective.
    static func offset(ray: Ray, grab: SIMD3<Float>) -> SIMD2<Double>? {
        guard let t = ray.intersect(planePoint: grab, planeNormal: .init(0, 1, 0)) else { return nil }
        let v = ray.point(at: t) - grab
        guard v.x.isFinite, v.z.isFinite, abs(v.x) < 1e9, abs(v.z) < 1e9 else { return nil }
        return SIMD2(Double(v.x), -Double(v.z))
    }

    func preview(item: UUID, delta: SIMD2<Double>, state: UInt32) -> ViewportScene {
        var result = scene
        for i in result.bodies.indices where owners[result.bodies[i].id.raw] == item {
            result.bodies[i].modelMatrix.columns.3.x += Float(delta.x)
            result.bodies[i].modelMatrix.columns.3.z -= Float(delta.y)
            result.bodies[i].selectionState = state
        }
        return result
    }
}

#if os(iOS)
import CryptoKit
import os

/// A bounded surface snapshot, never a claim that an imported mesh is a closed solid.
/// The policy owns it for one revision. Only build the query tree on first proximity.
public nonisolated struct CADRoomSurface: Sendable {
    private let vertices: [SIMD3<Float>]
    private let triangles: [UInt32]
    private let pivot: SIMD3<Double>
    private let cached = OSAllocatedUnfairLock<CADInterferenceMeshGeometry?>(initialState: nil)

    fileprivate init?(_ mesh: RenderMesh, pivot: SIMD3<Double>) {
        guard mesh.indices.count.isMultiple(of: 3),
              mesh.indices.allSatisfy({ Int($0) < mesh.positions.count }) else { return nil }
        vertices = mesh.positions
        triangles = mesh.indices
        self.pivot = pivot
    }

    public nonisolated struct Placed: Sendable {
        fileprivate let source: CADRoomSurface
        fileprivate let transform: CADInterferenceTransform

        /// The caller supplies a certified rectangular part, not an asset envelope.
        public func crosses(center: SIMD3<Double>, half: SIMD3<Double>,
                            yaw: Double, epsilon: Double) -> Bool {
            guard yaw.isFinite, epsilon.isFinite, epsilon > 0,
                  (0..<3).allSatisfy({ center[$0].isFinite && half[$0].isFinite &&
                      half[$0] > epsilon && half[$0] < 1e9 }) else { return false }
            let geometry = source.cached.withLock { slot -> CADInterferenceMeshGeometry in
                if let slot { return slot }
                let value = CADInterferenceMeshGeometry.build(
                    positions: source.vertices, indices: source.triangles)
                slot = value
                return value
            }
            guard geometry.isValid else { return false }
            // Round towards the inside. Keep the box local to avoid Float loss
            // when the project origin is far away. Pure contact is not crossing.
            func inside(_ value: Double) -> Float {
                let rounded = Float(value)
                return Double(rounded) > value ? rounded.nextDown : rounded
            }
            let x = inside(half.x), y = inside(half.y), z = inside(half.z)
            let corners: [SIMD3<Float>] = [
                [-x,-y,-z],[x,-y,-z],[x,y,-z],[-x,y,-z],
                [-x,-y,z],[x,-y,z],[x,y,z],[-x,y,z]]
            let box = CADInterferenceMeshGeometry.build(positions: corners, indices: [
                0,3,2,0,2,1,4,5,6,4,6,7,0,1,5,0,5,4,
                3,7,6,3,6,2,0,4,7,0,7,3,1,2,6,1,6,5])
            let pose = CADInterferenceTransform(rotation: simd_quatd(angle: yaw, axis: [0,1,0]),
                                                scale: 1, translation: center)
            let result = CADInterferenceGeometry.surfacePair(
                a: .init(geometry: box, placement: pose),
                b: .init(geometry: geometry, placement: transform), toleranceMM: epsilon)
            return result.surfaceCrossing
        }
    }

    /// The CAD importer already applied source units. Restore its centre exactly
    /// once, before the assembly rotation, uniform scale and translation.
    public func placed(rotation: simd_quatd, scale: Double, position: SIMD3<Double>) -> Placed? {
        guard abs(simd_length(rotation.vector) - 1) < 1e-9 else { return nil }
        let placement = CADInterferenceTransform(rotation: rotation, scale: scale,
            translation: position + rotation.act(pivot * scale))
        guard placement.isFinite else { return nil }
        return Placed(source: self, transform: placement)
    }
}

/// A solid certified from the stored triangles, not a body's bounding box.
/// Never infer a solid from an open mesh or from its name or asset version.
public nonisolated struct CADRoomPanel: Sendable {
    public let low, high: SIMD3<Double>

    /// Stored CAD bodies pivot around the part centre. A reference is only
    /// useful when the live, centred geometry and its pivot agree exactly.
    public struct Reference: Sendable {
        let mesh: RenderMesh
        let pivot: SIMD3<Double>
        let digest: String

        public init?(bytes: Data, digest: String) {
            guard bytes.count <= 512 * 1024,
                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest,
                  let parts = try? OBJTexturedImporter.parts(from: bytes, siblings: [:], unitScale: 1),
                  parts.count == 1 else { return nil }
            let (centered, center) = ImportedPart.centeredForImport(parts[0])
            mesh = centered
            pivot = SIMD3<Double>(center)
            self.digest = digest
        }
    }

    public struct Source: Sendable {
        public let low, high: SIMD3<Double>
        public let parts: [CADRoomPanel]
        public let verifiedDigest: String?
        public fileprivate(set) var surface: CADRoomSurface? = nil
    }

    static func source(_ mesh: RenderMesh, pivot: SIMD3<Double>, rotation: SIMD4<Double>,
                       scale: Double, reference: Reference?, allowSurface: Bool = false) -> Source? {
        guard rotation == SIMD4<Double>(0,0,0,1), scale == 1,
              pivot.x.isFinite, pivot.y.isFinite, pivot.z.isFinite,
              !mesh.positions.isEmpty, mesh.positions.count <= 65536,
              !mesh.indices.isEmpty, mesh.indices.count <= 196608,
              mesh.positions.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { return nil }
        let box = mesh.localAABB
        let a = SIMD3<Double>(box.min), b = SIMD3<Double>(box.max)
        guard simd_length((a+b)*0.5) <= 0.0001 else { return nil }
        if let reference {
            guard reference.pivot == pivot, reference.mesh.indices == mesh.indices,
                  reference.mesh.positions == mesh.positions else { return nil }
            return .init(low: a+pivot, high: b+pivot, parts: [], verifiedDigest: reference.digest)
        }
        // Put each verified panel back into imported source millimetres
        // once, before applying the separate assembly instance transform.
        let pieces = panels(mesh).map { Self(low: $0.low+pivot, high: $0.high+pivot) }
        var source = Source(low: a+pivot, high: b+pivot, parts: pieces, verifiedDigest: nil)
        if allowSurface { source.surface = CADRoomSurface(mesh, pivot: pivot) }
        guard !pieces.isEmpty || source.surface != nil else { return nil }
        return source
    }

    static func panels(_ mesh: RenderMesh) -> [Self] {
        // The original panel writer emits twelve consecutive triangles per
        // cuboid. No order requirement within a cuboid, no partial matches.
        guard !mesh.indices.isEmpty, mesh.indices.count <= 36 * 128,
              mesh.indices.count.isMultiple(of: 36) else { return [] }
        var panels = [Self]()
        for start in stride(from: 0, to: mesh.indices.count, by: 36) {
            var points = [SIMD3<Double>]()
            var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
            for index in mesh.indices[start..<(start+36)] {
                guard Int(index) < mesh.positions.count else { return [] }
                let p = SIMD3<Double>(mesh.positions[Int(index)])
                guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { return [] }
                lo = simd_min(lo,p)
                hi = simd_max(hi,p)
                points.append(p)
            }
            guard lo.x < hi.x, lo.y < hi.y, lo.z < hi.z else { return [] }
            var faces = [[Set<Int>]](repeating: [], count: 6)
            for i in stride(from: 0, to: 36, by: 3) {
                let a = points[i], b = points[i+1], c = points[i+2]
                let normal = simd_cross(b-a,c-a)
                guard let axis = (0..<3).first(where: { normal[$0] != 0 }),
                      a[axis] == b[axis], a[axis] == c[axis],
                      a[axis] == (normal[axis] > 0 ? hi[axis] : lo[axis]) else { return [] }
                let u = (axis+1)%3, v = (axis+2)%3
                var corners = Set<Int>()
                for p in [a,b,c] {
                    guard (p[u] == lo[u] || p[u] == hi[u]), (p[v] == lo[v] || p[v] == hi[v]) else { return [] }
                    corners.insert((p[u] == lo[u] ? 0 : 1) + (p[v] == lo[v] ? 0 : 2))
                }
                guard corners.count == 3 else { return [] }
                faces[2*axis + (normal[axis] > 0 ? 1 : 0)].append(corners)
            }
            for pair in faces {
                guard pair.count == 2 else { return [] }
                let common = pair[0].intersection(pair[1])
                // Two triangles on this face must share a diagonal, not a side.
                guard common.count == 2, common.reduce(0, ^) == 3 else { return [] }
            }
            panels.append(Self(low: lo, high: hi))
        }
        return panels
    }
}

@MainActor public extension FloeCADDocument {
    func buildingSolidPanels(sources: Set<UUID>, references: [UUID: CADRoomPanel.Reference],
                             surfaceIDs: Set<UUID> = [])
        -> [UUID: CADRoomPanel.Source] {
        guard !isClosed, !sources.isEmpty else { return [:] }
        var result = [UUID: CADRoomPanel.Source]()
        for body in session.document.bodies where sources.contains(body.id.raw) {
            guard body.brep == nil, body.primitive == nil else { continue }
            let t = body.transform
            result[body.id.raw] = CADRoomPanel.source(body.render, pivot: t.translation,
                rotation: t.rotation.vector, scale: t.scale, reference: references[body.id.raw],
                allowSurface: surfaceIDs.contains(body.id.raw))
        }
        return result
    }
}
#endif
