// SPDX-License-Identifier: MPL-2.0
import Foundation
import simd

/// Exact-coordinate analysis. Never weld nearby vertices or cap an unknown hole.
/// Edge statistics describe the surface after excluding duplicate/zero-area faces.
public struct PrintMeshCheck: Sendable {
    public let minimum, maximum: SIMD3<Double>
    public let degenerateFaces, duplicateFaces, boundaryEdges, nonManifoldEdges, inconsistentEdges: Int
    public let triangleCount: Int
    public var removableFaces: Int { degenerateFaces + duplicateFaces }
    public var isClosedAndConsistent: Bool { boundaryEdges + nonManifoldEdges + inconsistentEdges == 0 }

    public init(minimum: SIMD3<Double>, maximum: SIMD3<Double>, degenerateFaces: Int, duplicateFaces: Int,
                boundaryEdges: Int, nonManifoldEdges: Int, inconsistentEdges: Int, triangleCount: Int = 0) {
        self.minimum = minimum; self.maximum = maximum
        self.degenerateFaces = degenerateFaces; self.duplicateFaces = duplicateFaces
        self.boundaryEdges = boundaryEdges; self.nonManifoldEdges = nonManifoldEdges
        self.inconsistentEdges = inconsistentEdges; self.triangleCount = triangleCount
    }

    public func fits(_ machine: PrintMachineConfiguration) -> Bool {
        minimum.x >= -machine.bedWidth/2 && maximum.x <= machine.bedWidth/2 &&
        minimum.y >= -machine.bedDepth/2 && maximum.y <= machine.bedDepth/2 &&
        minimum.z >= 0 && maximum.z <= machine.buildHeight
    }

    public func overlapsBounds(of other: Self) -> Bool {
        (0..<3).allSatisfy { minimum[$0] < other.maximum[$0] && other.minimum[$0] < maximum[$0] }
    }

    public static func inspect(_ mesh: PrintMesh) throws -> Self { try analyze(mesh, repair: false).0 }
    public static func removingRedundantFaces(from mesh: PrintMesh) throws -> PrintMesh {
        try analyze(mesh, repair: true).1 ?? mesh
    }

    private static func analyze(_ mesh: PrintMesh, repair: Bool) throws -> (Self, PrintMesh?) {
        let p = mesh.positions
        var low = SIMD3<Double>(repeating: .infinity), high = -low
        var duplicates = 0, degenerate = 0
        var edges: [UInt64] = []
        if !repair { edges.reserveCapacity(mesh.triangleCount * 3) }
        var clean: [Float] = []
        if repair { clean.reserveCapacity(p.count) }
        var vertices = [SIMD3<Float>: UInt32]()
        var faces = Set<SIMD3<UInt32>>()
        func identifier(_ point: SIMD3<Float>) -> UInt32 {
            if let id = vertices[point] { return id }
            let id = UInt32(vertices.count)
            vertices[point] = id
            return id
        }
        func edge(_ a: UInt32, _ b: UInt32) -> UInt64 {
            UInt64(min(a, b)) << 32 | UInt64(max(a, b)) << 1 | (a > b ? 1 : 0)
        }
        for i in stride(from: 0, to: p.count, by: 9) {
            if i.isMultiple(of: 4096 * 9) { try Task.checkCancellation() }
            let a = SIMD3(p[i], p[i+1], p[i+2]), b = SIMD3(p[i+3], p[i+4], p[i+5]), c = SIMD3(p[i+6], p[i+7], p[i+8])
            let x = SIMD3<Double>(a), y = SIMD3<Double>(b), z = SIMD3<Double>(c)
            low = simd_min(low, simd_min(x, simd_min(y, z)))
            high = simd_max(high, simd_max(x, simd_max(y, z)))
            let normal = simd_cross(y-x, z-x)
            if abs(normal.x) + abs(normal.y) + abs(normal.z) <= 1e-10 { degenerate += 1; continue }
            let u = identifier(a), v = identifier(b), w = identifier(c)
            let first = min(u, v, w), last = max(u, v, w)
            let key = SIMD3(first, u + v + w - first - last, last)
            if !faces.insert(key).inserted { duplicates += 1; continue }
            if repair {
                clean.append(contentsOf: p[i..<(i+9)])
            } else {
                edges.append(edge(u,v)); edges.append(edge(v,w)); edges.append(edge(w,u))
            }
        }
        try Task.checkCancellation()
        edges.sort()
        var boundary = 0, nonManifold = 0, inconsistent = 0, i = 0
        while i < edges.count {
            if i.isMultiple(of: 8192) { try Task.checkCancellation() }
            var j = i + 1
            while j < edges.count, (edges[i] >> 1) == (edges[j] >> 1) { j += 1 }
            if j - i == 1 { boundary += 1 }
            else if j - i > 2 { nonManifold += 1 }
            else if edges[i] == edges[i+1] { inconsistent += 1 }
            i = j
        }
        let result = Self(minimum: low, maximum: high, degenerateFaces: degenerate, duplicateFaces: duplicates,
                          boundaryEdges: boundary, nonManifoldEdges: nonManifold, inconsistentEdges: inconsistent,
                          triangleCount: mesh.triangleCount)
        return (result, try repair && result.removableFaces > 0 ? PrintMesh(positions: clean) : nil)
    }
}
