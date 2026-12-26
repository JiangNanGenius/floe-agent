// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
@preconcurrency import SceneKit
import simd
import FloeManufacturingCore

@MainActor enum CAMSurfaceGeometry {
    /// Playback uses exact source triangles and flat face normals. Avoid
    /// rebuilding the per-corner adjacency and angle weights on the UI thread
    /// for each moving frame. Pausing restores the chosen shading.
    private static func moving(_ raw: [[Double]], triangles: [[Int]],
                               coordinate: ([Double]) -> SCNVector3) -> SCNGeometry {
        guard !triangles.isEmpty, triangles.count <= 180_000, raw.count <= 540_000 else { return SCNGeometry() }
        var points = [SCNVector3]()
        points.reserveCapacity(raw.count)
        for v in raw {
            guard v.count == 3, v[0].isFinite, v[1].isFinite, v[2].isFinite else { return SCNGeometry() }
            points.append(coordinate(v))
        }
        var vertices = [SCNVector3](), normals = [SCNVector3]()
        vertices.reserveCapacity(triangles.count * 3)
        normals.reserveCapacity(triangles.count * 3)
        for t in triangles {
            guard t.count == 3, points.indices.contains(t[0]), points.indices.contains(t[1]),
                  points.indices.contains(t[2]) else { return SCNGeometry() }
            let a = points[t[0]], b = points[t[1]], c = points[t[2]]
            let cross = simd_cross(SIMD3(b.x-a.x,b.y-a.y,b.z-a.z), SIMD3(c.x-a.x,c.y-a.y,c.z-a.z))
            let n = simd_length_squared(cross) > 1e-24 ? simd_normalize(cross) : SIMD3<Float>(0,0,1)
            let normal = SCNVector3(n.x,n.y,n.z)
            vertices.append(a); vertices.append(b); vertices.append(c)
            normals.append(normal); normals.append(normal); normals.append(normal)
        }
        let faces = SCNGeometryElement(indices:Array(0..<Int32(vertices.count)),primitiveType:.triangles)
        return SCNGeometry(sources:[SCNGeometrySource(vertices:vertices), SCNGeometrySource(normals:normals)], elements:[faces])
    }

    static func make(_ raw:[[Double]],triangles rawTriangles:[[Int]],smooth:Bool,cellSize:Double,live:Bool = false,coordinate:([Double])->SCNVector3)->SCNGeometry {
        if live { return moving(raw, triangles:rawTriangles, coordinate:coordinate) }
        let mesh = smooth ? ManufacturingDisplaySurface.mesh(raw,triangles:rawTriangles,cellSizeMM:cellSize) : nil
        let vertices = mesh?.vertices ?? raw,triangles = mesh?.triangles ?? rawTriangles
        if mesh?.circularRings == true {
            var points = [SCNVector3](),normals = [SCNVector3]()
            points.reserveCapacity(triangles.count*3);normals.reserveCapacity(triangles.count*3)
            for t in triangles {
                let p = t.map { vertices[$0] },a = SIMD3(p[0][0],p[0][1],p[0][2]),b = SIMD3(p[1][0],p[1][1],p[1][2]),c = SIMD3(p[2][0],p[2][1],p[2][2])
                let cross = simd_cross(b-a,c-a)
                let planar = abs(p[0][2]-p[1][2])<1e-7 && abs(p[0][2]-p[2][2])<1e-7
                let face = simd_length_squared(cross)>1e-24 ? simd_normalize(cross):SIMD3<Double>(0,0,1)
                let centre = (a+b+c)/3,sign = face.x*centre.x+face.y*centre.y>=0 ? 1.0 : -1.0
                for q in p {
                    points.append(coordinate(q))
                    let r = hypot(q[0],q[1])
                    normals.append(coordinate(planar || r<1e-12 ? [face.x,face.y,face.z] : [sign*q[0]/r,sign*q[1]/r,0]))
                }
            }
            return .init(sources:[SCNGeometrySource(vertices:points),SCNGeometrySource(normals:normals)],elements:[SCNGeometryElement(indices:Array(0..<Int32(points.count)),primitiveType:.triangles)])
        }
        guard let shaded = ManufacturingDisplaySurface.shadedMesh(vertices,triangles:triangles,smoothing:smooth) else { return SCNGeometry() }
        return .init(sources:[SCNGeometrySource(vertices:shaded.vertices.map(coordinate)),SCNGeometrySource(normals:shaded.normals.map(coordinate))],
                     elements:[SCNGeometryElement(indices:shaded.triangles.flatMap { $0.map(Int32.init) },primitiveType:.triangles)])
    }
}
#endif
