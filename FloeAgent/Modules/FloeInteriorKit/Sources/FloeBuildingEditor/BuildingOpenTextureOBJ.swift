// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import ModelIO
import simd

/// Only the two immutable, transform-free Z-up USDC meshes checked by the
/// store reach this writer. No imported material paths or USD links are used.
enum BuildingOpenTextureOBJ {
    static func make(_ item: BuildingOpenAsset, mesh: MDLMesh, group: MDLSubmesh) throws -> Data {
        let bad = CocoaError(.fileReadCorruptFile)
        let count = mesh.vertexCount
        guard item.baseColor != nil, count > 0, count <= 3 * item.triangles,
              group.geometryType == .triangles, group.indexCount == 3 * item.triangles,
              let xyz = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3),
              let st = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeTextureCoordinate, as: .float2),
              (12...4096).contains(xyz.stride), (8...4096).contains(st.stride),
              xyz.bufferSize >= (count - 1) * xyz.stride + 12,
              st.bufferSize >= (count - 1) * st.stride + 8 else { throw bad }
        let width: Int
        switch group.indexType {
        case .uInt8: width = 1
        case .uInt16: width = 2
        case .uInt32: width = 4
        default: throw bad
        }
        guard group.indexBuffer.length >= group.indexCount * width else { throw bad }
        let map = group.indexBuffer.map()
        defer { withExtendedLifetime((map, xyz, st, mesh, group)) {} }
        var writer = Writer()
        for offset in stride(from: 0, to: group.indexCount, by: 3) {
            if offset.isMultiple(of: 768) { try Task.checkCancellation() }
            var face = [Corner]()
            for i in offset..<(offset + 3) {
                let index: Int
                switch width {
                case 1: index = Int(map.bytes.load(fromByteOffset: i, as: UInt8.self))
                case 2: index = Int(map.bytes.loadUnaligned(fromByteOffset: 2 * i, as: UInt16.self))
                default: index = Int(map.bytes.loadUnaligned(fromByteOffset: 4 * i, as: UInt32.self))
                }
                guard index < count else { throw bad }
                let p = xyz.dataStart.advanced(by: index * xyz.stride)
                let position = SIMD3(p.loadUnaligned(as: Float.self),
                                     p.loadUnaligned(fromByteOffset: 4, as: Float.self),
                                     p.loadUnaligned(fromByteOffset: 8, as: Float.self))
                let uv = st.dataStart.loadUnaligned(fromByteOffset: index * st.stride, as: SIMD2<Float>.self)
                face.append(Corner(position: position, uv: uv))
            }
            try writer.append(face)
        }
        guard item.matchesModelSize(writer.maximum - writer.minimum),
              writer.faces == item.triangles, writer.hasSeam else { throw bad }
        return try writer.encoded(material: item.id + ".mtl")
    }

    struct Corner {
        let position: SIMD3<Float>
        let uv: SIMD2<Float>
    }

    /// Positions and UVs have independent OBJ indices. Reuse a position at a
    /// seam without overwriting either corner's UV. USD st and OBJ vt both
    /// use the bottom-left origin; FloeCAD converts to image space on import.
    struct Writer {
        private var positions = [SIMD3<Float>: Int]()
        private var texcoords = [SIMD2<Float>: Int]()
        private var firstUV = [Int: Int]()
        private var vertices = "", coordinates = "", triangles = ""
        private(set) var minimum = SIMD3<Double>(repeating: .infinity)
        private(set) var maximum = SIMD3<Double>(repeating: -.infinity)
        private(set) var faces = 0
        private(set) var hasSeam = false

        mutating func append(_ corners: [Corner]) throws {
            let bad = CocoaError(.fileReadCorruptFile)
            guard corners.count == 3 else { throw bad }
            var face = "f"
            for corner in corners {
                let p = corner.position, uv = corner.uv
                guard (0..<3).allSatisfy({ p[$0].isFinite && abs(p[$0]) <= 5 }),
                      uv.x.isFinite, uv.y.isFinite else { throw bad }
                let v: Int
                if let known = positions[p] { v = known }
                else {
                    v = positions.count + 1
                    positions[p] = v
                    vertices += "v \(p.x) \(p.y) \(p.z)\n"
                    minimum = simd_min(minimum, SIMD3<Double>(p))
                    maximum = simd_max(maximum, SIMD3<Double>(p))
                }
                let t: Int
                if let known = texcoords[uv] { t = known }
                else {
                    t = texcoords.count + 1
                    texcoords[uv] = t
                    coordinates += "vt \(uv.x) \(uv.y)\n"
                }
                if let first = firstUV[v] { hasSeam = hasSeam || first != t }
                else { firstUV[v] = t }
                face += " \(v)/\(t)"
            }
            let a = SIMD3<Double>(corners[0].position)
            let b = SIMD3<Double>(corners[1].position)
            let c = SIMD3<Double>(corners[2].position)
            guard simd_length_squared(simd_cross(b - a, c - a)) > 0 else { throw bad }
            triangles += face + "\n"
            faces += 1
        }

        func encoded(material: String) throws -> Data {
            guard faces > 0, texcoords.count >= 3 else { throw CocoaError(.fileReadCorruptFile) }
            let data = Data(("mtllib \(material)\n" + vertices + coordinates + "usemtl wood_or_fabric\n" + triangles).utf8)
            guard data.count <= 16_777_216 else { throw CocoaError(.fileReadCorruptFile) }
            return data
        }
    }
}
#endif
