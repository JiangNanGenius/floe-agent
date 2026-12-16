// SPDX-License-Identifier: MPL-2.0
import Foundation
import simd

public struct PrintLayoutObject: Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let toolID: Int
    public let mesh: PrintMesh

    public init(id: UUID, name: String, toolID: Int, mesh: PrintMesh) {
        self.id = id
        self.name = name
        self.toolID = toolID
        self.mesh = mesh
    }
}

/// Identifies the exact objects that could not be placed so the UI can select
/// and repair them instead of showing a plate-wide dead end.
public struct PrintLayoutFailure: LocalizedError, Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable { case tooLarge, noSpace }
    public let reason: Reason
    public let objectIDs: [UUID]
    public let objectNames: [String]

    public init(reason: Reason, objectIDs: [UUID], objectNames: [String]) {
        self.reason = reason
        self.objectIDs = objectIDs
        self.objectNames = objectNames
    }

    public var errorDescription: String? {
        let zh = Locale.current.language.languageCode?.identifier == "zh"
        let listed = objectNames.prefix(4).joined(separator: "、")
        let suffix = objectNames.count > 4 ? " (+\(objectNames.count - 4))" : ""
        switch reason {
        case .tooLarge:
            return zh ? "模型超出平台尺寸：\(listed)\(suffix)。请旋转、缩小或检查机器配置。"
                      : "Objects exceed the build volume: \(listed)\(suffix). Rotate, scale, or check the machine settings."
        case .noSpace:
            return zh ? "平台空间不足，无法放入：\(listed)\(suffix)。请增加打印盘、调整模型或分批打印。"
                      : "Not enough plate space for: \(listed)\(suffix). Add plates, adjust objects, or print in batches."
        }
    }
}

public struct PrintCrossPlatePlan: Sendable, Equatable {
    public struct Plate: Sendable, Equatable {
        public let toolID: Int
        public let objectIDs: [UUID]
        public init(toolID: Int, objectIDs: [UUID]) {
            self.toolID = toolID
            self.objectIDs = objectIDs
        }
    }
    /// Non-empty plates in deterministic order (one tool per plate).
    public let plates: [Plate]
    /// Bed-centred meshes keyed by object ID. Orientation and scale are unchanged.
    public let meshes: [UUID: PrintMesh]

    public init(plates: [Plate], meshes: [UUID: PrintMesh]) {
        self.plates = plates
        self.meshes = meshes
    }
}

/// Deterministic cross-plate rectangle packing (MaxRects best short-side fit).
/// Objects keep their orientation, scale, tool assignment and stable IDs;
/// only translation changes. Parts never spill onto another tool's plate.
public enum PrintCrossPlateLayout {
    public static let spacing = 2.0

    private struct Rect: Equatable {
        var x: Double, y: Double, w: Double, h: Double
    }

    private struct Item {
        let index: Int
        let object: PrintLayoutObject
        let low: SIMD3<Double>
        let size: SIMD3<Double>
    }

    private struct Bin {
        let toolID: Int
        var free: [Rect]
        var members: [(item: Item, rect: Rect)] = []
        var usedW = 0.0, usedH = 0.0

        init(toolID: Int, bed: SIMD3<Double>) {
            self.toolID = toolID
            self.free = [Rect(x: 0, y: 0, w: bed.x + spacing, h: bed.y + spacing)]
        }

        /// Score for placing an item without mutating the bin.
        func score(width: Double, height: Double) -> (Double, Double)? {
            let rw = width + spacing, rh = height + spacing
            var best: (Double, Double)?
            for f in free where rw <= f.w && rh <= f.h {
                let dx = f.w - rw, dy = f.h - rh
                let candidate = (min(dx, dy), max(dx, dy))
                if best == nil || candidate < best! { best = candidate }
            }
            return best
        }

        mutating func insert(_ item: Item) -> Rect? {
            let rw = item.size.x + spacing, rh = item.size.y + spacing
            var bestIndex: Int?
            var bestScore: (Double, Double)?
            for (index, f) in free.enumerated() where rw <= f.w && rh <= f.h {
                let dx = f.w - rw, dy = f.h - rh
                let candidate = (min(dx, dy), max(dx, dy))
                if bestScore == nil || candidate < bestScore! ||
                    (candidate == bestScore! && (f.y, f.x) < (free[bestIndex!].y, free[bestIndex!].x)) {
                    bestScore = candidate; bestIndex = index
                }
            }
            guard let chosen = bestIndex else { return nil }
            let origin = free[chosen]
            let placed = Rect(x: origin.x, y: origin.y, w: rw, h: rh)
            var split: [Rect] = []
            for f in free {
                if let pieces = Self.split(f, by: placed) { split.append(contentsOf: pieces) }
            }
            free = Self.prune(split)
            let actual = Rect(x: origin.x, y: origin.y, w: item.size.x, h: item.size.y)
            members.append((item, actual))
            usedW = max(usedW, actual.x + actual.w)
            usedH = max(usedH, actual.y + actual.h)
            return actual
        }

        private static func intersects(_ a: Rect, _ b: Rect) -> Bool {
            a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
        }

        private static func split(_ free: Rect, by used: Rect) -> [Rect]? {
            guard intersects(free, used) else { return nil }
            var out: [Rect] = []
            if used.x > free.x {
                out.append(Rect(x: free.x, y: free.y, w: used.x - free.x, h: free.h))
            }
            if used.x + used.w < free.x + free.w {
                let x = used.x + used.w
                out.append(Rect(x: x, y: free.y, w: free.x + free.w - x, h: free.h))
            }
            if used.y > free.y {
                out.append(Rect(x: free.x, y: free.y, w: free.w, h: used.y - free.y))
            }
            if used.y + used.h < free.y + free.h {
                let y = used.y + used.h
                out.append(Rect(x: free.x, y: y, w: free.w, h: free.y + free.h - y))
            }
            return out
        }

        private static func contains(_ outer: Rect, _ inner: Rect) -> Bool {
            outer.x <= inner.x && outer.y <= inner.y &&
            outer.x + outer.w >= inner.x + inner.w && outer.y + outer.h >= inner.y + inner.h
        }

        private static func prune(_ rects: [Rect]) -> [Rect] {
            var kept: [Rect] = []
            kept.reserveCapacity(rects.count)
            for (index, rect) in rects.enumerated() where rect.w > 0 && rect.h > 0 {
                var contained = false
                for (otherIndex, other) in rects.enumerated() where otherIndex != index {
                    if contains(other, rect) {
                        // Identical rectangles: keep only the first occurrence.
                        if other != rect || otherIndex < index { contained = true; break }
                    }
                }
                if !contained { kept.append(rect) }
            }
            return kept
        }
    }

    public static func plan(objects: [PrintLayoutObject], on machine: PrintMachineConfiguration,
                            existingPlates: Int, maximumPlates: Int = 32,
                            allowNewPlates: Bool = true) throws -> PrintCrossPlatePlan {
        guard !objects.isEmpty, objects.count <= 200 else { throw PrintError.invalidMesh }
        guard existingPlates >= 1, maximumPlates >= existingPlates else { throw PrintError.sizeLimit }
        try Task.checkCancellation()
        try machine.validate()
        let bed = SIMD3(machine.bedWidth, machine.bedDepth, machine.buildHeight)
        let plateLimit = allowNewPlates ? maximumPlates : min(existingPlates, maximumPlates)

        var items: [Item] = []
        items.reserveCapacity(objects.count)
        var oversized: [PrintLayoutObject] = []
        for (index, object) in objects.enumerated() {
            try Task.checkCancellation()
            let mesh = object.mesh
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
            guard size.x.isFinite, size.y.isFinite, size.z.isFinite,
                  size.x <= bed.x, size.y <= bed.y, size.z <= bed.z else {
                oversized.append(object); continue
            }
            items.append(Item(index: index, object: object, low: low, size: size))
        }
        guard oversized.isEmpty else {
            throw PrintLayoutFailure(reason: .tooLarge, objectIDs: oversized.map(\.id), objectNames: oversized.map(\.name))
        }

        let ordered = items.sorted { a, b in
            if a.object.toolID != b.object.toolID { return a.object.toolID < b.object.toolID }
            let am = max(a.size.x, a.size.y), bm = max(b.size.x, b.size.y)
            if am != bm { return am > bm }
            let aa = a.size.x * a.size.y, ba = b.size.x * b.size.y
            if aa != ba { return aa > ba }
            if a.size.z != b.size.z { return a.size.z > b.size.z }
            return a.index < b.index
        }

        var bins: [Bin] = []
        var unplaced: [PrintLayoutObject] = []
        var cursor = 0
        while cursor < ordered.count {
            try Task.checkCancellation()
            let tool = ordered[cursor].object.toolID
            var end = cursor + 1
            while end < ordered.count, ordered[end].object.toolID == tool { end += 1 }
            for item in ordered[cursor..<end] {
                var bestBin: Int?
                var bestScore: (Double, Double)?
                for (index, bin) in bins.enumerated() where bin.toolID == tool {
                    guard let candidate = bin.score(width: item.size.x, height: item.size.y) else { continue }
                    if bestScore == nil || candidate < bestScore! {
                        bestScore = candidate; bestBin = index
                    }
                }
                if let target = bestBin {
                    _ = bins[target].insert(item)
                } else if bins.count < plateLimit {
                    var bin = Bin(toolID: tool, bed: bed)
                    guard bin.insert(item) != nil else {
                        throw PrintLayoutFailure(reason: .tooLarge, objectIDs: [item.object.id], objectNames: [item.object.name])
                    }
                    bins.append(bin)
                } else {
                    unplaced.append(item.object)
                }
            }
            cursor = end
        }
        guard unplaced.isEmpty else {
            throw PrintLayoutFailure(reason: .noSpace, objectIDs: unplaced.map(\.id), objectNames: unplaced.map(\.name))
        }

        var plates: [PrintCrossPlatePlan.Plate] = []
        var meshes: [UUID: PrintMesh] = [:]
        plates.reserveCapacity(bins.count)
        for bin in bins {
            try Task.checkCancellation()
            let originX = -bin.usedW / 2, originY = -bin.usedH / 2
            for (item, rect) in bin.members {
                if item.index % 8 == 0 { try Task.checkCancellation() }
                var vertices = item.object.mesh.positions
                let dx = originX + rect.x - item.low.x
                let dy = originY + rect.y - item.low.y
                let dz = -item.low.z
                for i in stride(from: 0, to: vertices.count, by: 3) {
                    let x = Double(vertices[i]) + dx
                    let y = Double(vertices[i + 1]) + dy
                    let z = Double(vertices[i + 2]) + dz
                    guard abs(x) <= bed.x / 2, abs(y) <= bed.y / 2, z >= -1e-6, z <= bed.z else {
                        throw PrintLayoutFailure(reason: .tooLarge, objectIDs: [item.object.id], objectNames: [item.object.name])
                    }
                    vertices[i] = Float(x); vertices[i + 1] = Float(y); vertices[i + 2] = Float(max(0, z))
                }
                meshes[item.object.id] = try PrintMesh(positions: vertices)
            }
            plates.append(.init(toolID: bin.toolID, objectIDs: bin.members.map(\.item.object.id)))
        }
        return PrintCrossPlatePlan(plates: plates, meshes: meshes)
    }
}
