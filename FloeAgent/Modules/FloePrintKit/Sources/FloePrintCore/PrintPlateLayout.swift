// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Bed-centred placement for one plate. Work only with bounding boxes until a
/// complete layout exists. Object order, scale and orientation are preserved.
public enum PrintPlateLayout {
    public enum Failure: LocalizedError {
        case tooLarge, noSpace

        public var errorDescription: String? {
            let zh = Locale.current.language.languageCode?.identifier == "zh"
            switch self {
            case .tooLarge:
                return zh ? "有模型超出平台尺寸。请旋转或缩小模型，或检查机器配置。" :
                    "An object exceeds the build volume. Rotate or scale it, or check the machine settings."
            case .noSpace:
                return zh ? "无法为所有模型留出 2 mm 间距。请手动排列或将部分模型移到另一盘。" :
                    "Couldn’t arrange all objects with 2 mm spacing. Arrange manually or move some objects to another plate."
            }
        }
    }

    public static func arrange(_ meshes: [PrintMesh], on machine: PrintMachineConfiguration) throws -> [PrintMesh] {
        guard !meshes.isEmpty, meshes.count <= 200 else { throw PrintError.invalidMesh }
        try machine.validate()
        let bed = SIMD3(machine.bedWidth, machine.bedDepth, machine.buildHeight)
        var lows: [SIMD3<Double>] = [], sizes: [SIMD3<Double>] = []
        for mesh in meshes {
            var low = SIMD3<Double>(repeating: .infinity), high = -low
            for i in stride(from: 0, to: mesh.positions.count, by: 3) {
                if i % 12_288 == 0 { try Task.checkCancellation() }
                for axis in 0..<3 {
                    let value = Double(mesh.positions[i + axis])
                    low[axis] = min(low[axis], value)
                    high[axis] = max(high[axis], value)
                }
            }
            let size = high - low
            guard size.x <= bed.x, size.y <= bed.y, size.z <= bed.z else { throw Failure.tooLarge }
            lows.append(low)
            sizes.append(size)
        }
        // Try rows then columns without rotating parts. Tallest first gives
        // each row a fixed depth, so later objects can fill earlier gaps.
        guard let origins = pack(sizes, bed: bed, across: 0) ?? pack(sizes, bed: bed, across: 1) else {
            throw Failure.noSpace
        }
        return try meshes.indices.map { index in
            var vertices = meshes[index].positions
            for i in stride(from: 0, to: vertices.count, by: 3) {
                if i % 12_288 == 0 { try Task.checkCancellation() }
                for axis in 0..<3 {
                    let offset = Double(vertices[i + axis]) - lows[index][axis]
                    let value = Float(offset + origins[index][axis])
                    // Keep the same inclusive build envelope as PrintInput,
                    // including after rounding to the stored Float coordinates.
                    let limit = axis == 2 ? bed.z : bed[axis] / 2
                    guard abs(Double(value)) <= limit else { throw Failure.tooLarge }
                    vertices[i + axis] = value
                }
            }
            return try PrintMesh(positions: vertices)
        }
    }

    private static func pack(_ sizes: [SIMD3<Double>], bed: SIMD3<Double>, across: Int) -> [SIMD3<Double>]? {
        let along = 1 - across, spacing = 2.0
        let order = sizes.indices.sorted { i, j in
            if sizes[i][along] != sizes[j][along] { return sizes[i][along] > sizes[j][along] }
            if sizes[i][across] != sizes[j][across] { return sizes[i][across] > sizes[j][across] }
            return i < j
        }
        var rows: [(members: [Int], width: Double, depth: Double)] = []
        var depth = 0.0
        for i in order {
            let width = sizes[i][across]
            if let row = rows.firstIndex(where: { $0.width + spacing + width <= bed[across] }) {
                rows[row].members.append(i)
                rows[row].width += spacing + width
            } else {
                depth += (rows.isEmpty ? 0 : spacing) + sizes[i][along]
                guard depth <= bed[along] else { return nil }
                rows.append(([i], width, sizes[i][along]))
            }
        }
        var origins = [SIMD3<Double>](repeating: .zero, count: sizes.count)
        var y = -depth / 2
        for row in rows {
            var x = -row.width / 2
            for i in row.members {
                origins[i][across] = x
                origins[i][along] = y + (row.depth - sizes[i][along]) / 2
                x += sizes[i][across] + spacing
            }
            y += row.depth + spacing
        }
        return origins
    }
}
