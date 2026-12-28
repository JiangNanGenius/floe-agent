// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Converts the reviewed Sweet Home 3D Wavefront subset. Only pinned members
/// are read. Never use a path from the archive as a local file name.
extension BuildingFurnitureCollection.Item {
    func converted(_ archive: Data) throws -> [String: Data] {
        typealias Point = SIMD3<Double>
        let invalid = CocoaError(.fileReadCorruptFile)
        guard model.accepts(archive), rotation.count == 9, members.count >= 2,
              members[0].name == "model.obj", members[1].name == "model.mtl" else { throw invalid }
        var files = [String: Data]()
        for (index, part) in members.enumerated() {
            try Task.checkCancellation()
            guard index < 2 || part.name.range(of: #"^image[0-9]+\.(jpg|jpeg|png)$"#, options: .regularExpression) != nil,
                  files[part.name] == nil else { throw invalid }
            files[part.name] = try part.extract(archive)
        }
        let obj = String(decoding: files["model.obj"]!, as: UTF8.self)
        let mtl = String(decoding: files["model.mtl"]!, as: UTF8.self)
        var materials = [String: String]()
        var palette = ""
        for line in mtl.split(whereSeparator: \.isNewline) {
            let pair = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard pair.count == 2 else { continue }
            let key = String(pair[0]), value = pair[1].trimmingCharacters(in: .whitespaces)
            switch key {
            case "newmtl":
                let name = "m\(materials.count)"
                materials[value] = name
                palette += "newmtl \(name)\n"
            case "Kd", "Ks", "Ka", "d", "Ns", "illum", "Ke", "Ni":
                guard value.split(whereSeparator: \.isWhitespace).allSatisfy({ Double($0)?.isFinite == true }) else { throw invalid }
                palette += "\(key) \(value)\n"
            case "map_Kd", "map_d":
                guard let image = members.dropFirst(2).first(where: { $0.source.lowercased() == value.lowercased() }) else { throw invalid }
                palette += "\(key) \(image.name)\n"
            default: continue
            }
        }
        struct Corner { let vertex: Int, uv: Int }
        struct Triangle { let material: String?, a: Corner, b: Corner, c: Corner }
        var points = [Point](), uv = [SIMD2<Double>](), triangles = [Triangle]()
        var material: String?
        func number(_ token: Substring) throws -> Double {
            guard let value = Double(token), value.isFinite else { throw invalid }
            return value
        }
        for (index, line) in obj.split(whereSeparator: \.isNewline).enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            let words = line.split(whereSeparator: \.isWhitespace)
            switch words.first {
            case "v":
                guard words.count >= 4 else { throw invalid }
                let p = try Point(number(words[1]), number(words[2]), number(words[3]))
                func axis(_ n: Int) -> Double {
                    p.x * rotation[n] + p.y * rotation[n+1] + p.z * rotation[n+2]
                }
                points.append(Point(axis(0), axis(3), axis(6)))
            case "vt":
                guard words.count >= 3 else { throw invalid }
                uv.append(try .init(number(words[1]), number(words[2])))
            case "usemtl":
                guard let next = materials[words.dropFirst().joined(separator: " ")] else { throw invalid }
                material = next
            case "f":
                let face: [Corner] = try words.dropFirst().map {
                    let parts = $0.split(separator: "/", omittingEmptySubsequences: false)
                    guard let raw = Int(parts[0]), raw != 0 else { throw invalid }
                    let vertex = raw > 0 ? raw - 1 : points.count + raw
                    var tex = 0
                    if parts.count > 1, !parts[1].isEmpty {
                        guard let t = Int(parts[1]) else { throw invalid }
                        tex = t < 0 ? uv.count + t + 1 : t
                    }
                    guard points.indices.contains(vertex), (0...uv.count).contains(tex) else { throw invalid }
                    return Corner(vertex: vertex, uv: tex)
                }
                // Some reviewed models also encode wire edges as two-point faces.
                if face.count == 2 { continue }
                guard face.count >= 3 else { throw invalid }
                for i in 2..<face.count {
                    let a = face[0], b = face[i-1], c = face[i]
                    if points[a.vertex] == points[b.vertex] || points[b.vertex] == points[c.vertex] || points[a.vertex] == points[c.vertex] { continue }
                    guard triangles.count < 30_000 else { throw invalid }
                    triangles.append(.init(material: material, a: a, b: b, c: c))
                }
            default: continue
            }
        }
        guard !triangles.isEmpty else { throw invalid }
        let used = Set(triangles.flatMap { [$0.a.vertex, $0.b.vertex, $0.c.vertex] }).sorted()
        var low = Point(repeating: .infinity), high = Point(repeating: -.infinity)
        for i in used {
            for j in 0..<3 {
                low[j] = min(low[j], points[i][j])
                high[j] = max(high[j], points[i][j])
            }
        }
        let span = high - low, size = Point(dimensions.x, dimensions.z, dimensions.y)
        guard span.min() > 0 else { throw invalid }
        var indices = [Int](repeating: 0, count: points.count)
        var output = "mtllib model.mtl\n"
        for (index, i) in used.enumerated() {
            indices[i] = index + 1
            let p = (points[i] - low) / span * size - Point(size.x/2, 0, size.z/2)
            let q = (p * 10_000).rounded(.toNearestOrEven) / 10_000
            points[i] = q
            output += "v \(q.x) \(q.y) \(q.z)\n"
        }
        for v in uv { output += "vt \(v.x) \(v.y)\n" }
        func token(_ c: Corner) -> String {
            String(indices[c.vertex]) + (c.uv == 0 ? "" : "/\(c.uv)")
        }
        var last: String?
        for (index, f) in triangles.enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            let p = points[f.a.vertex], a = points[f.b.vertex] - p, b = points[f.c.vertex] - p
            if (0..<3).allSatisfy({ j in
                let k = (j + 2) % 3
                return abs(a[j] * b[k] - b[j] * a[k]) < 1e-7
            }) { continue }
            if let name = f.material, name != last { output += "usemtl \(name)\n"; last = name }
            output += "f \(token(f.a)) \(token(f.b)) \(token(f.c))\n"
        }
        files["model.obj"] = Data(output.utf8)
        files["model.mtl"] = Data(palette.utf8)
        return files
    }
}
