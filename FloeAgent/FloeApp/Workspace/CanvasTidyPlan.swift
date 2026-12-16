// SPDX-License-Identifier: MPL-2.0
import Foundation
import CoreGraphics
import FloeCore

/// Immutable sheet input. The document's storage is shared until a write.
nonisolated struct CanvasTidySelection: Identifiable, Sendable {
    let id = UUID()
    fileprivate let projectID: UUID
    fileprivate let revision: Int64
    fileprivate let document: FloeCore.CanvasDocument
    fileprivate let selectedIDs: Set<UUID>

    init?(project: FloeCore.CanvasProject, selectedIDs: Set<UUID>) {
        guard let page = project.documents.first(where: { $0.id == project.selectedDocumentID }) else { return nil }
        self.projectID = project.id
        self.revision = project.revision
        self.document = page
        self.selectedIDs = selectedIDs
    }
}

nonisolated enum CanvasTidyIssue: Error, Equatable {
    case stale, insufficient, invalidGeometry
}

nonisolated struct CanvasTidyOptions: Sendable, Equatable {
    enum Layout: CaseIterable, Sendable { case grid, row, column }
    var layout: Layout = .grid
    var spacing: Double = 32
    /// Zero requests automatic wrapping.
    var columns = 0
}

nonisolated struct CanvasTidyPlan: Sendable {
    let options: CanvasTidyOptions
    let columns: Int
    let rows: Int
    let unitCount: Int
    let skippedCount: Int
    let positions: [UUID: CanvasPoint]
    let before: Preview
    let after: Preview
    private let input: CanvasTidySelection

    struct Preview: Sendable {
        let bounds: CGRect
        let blocks: [CGRect]
        let fixed: [CGRect]
        let links: [(CGPoint, CGPoint)]
    }

    private struct Unit {
        let indices: [Int]
        let bounds: CGRect
        let order: Int
    }

    init(selection: CanvasTidySelection, options: CanvasTidyOptions) throws {
        let page = selection.document
        let nodes = page.nodes
        let ids = selection.selectedIDs
        guard (0...160).contains(options.spacing), options.columns >= 0 else { throw CanvasTidyIssue.invalidGeometry }
        var index: [UUID: Int] = [:], neighbors: [UUID: [UUID]] = [:]
        for (i, node) in nodes.enumerated() {
            guard index.updateValue(i, forKey: node.id) == nil else { throw CanvasTidyIssue.stale }
            // Old groups can have a shared ID without a visible container.
            if let group = node.groupID {
                neighbors[group, default: []].append(node.id)
                neighbors[node.id, default: []].append(group)
            }
        }
        guard ids.allSatisfy({ index[$0] != nil || neighbors[$0] != nil }) else { throw CanvasTidyIssue.stale }

        // One traversal per connected group, including nested containers. No
        // recursive descent or repeated firstIndex searches on large pages.
        var visited = Set<UUID>(), units: [Unit] = [], fixed: [CGRect] = []
        var skipped = 0
        for (i, node) in nodes.enumerated() where !visited.contains(node.id) {
            try Task.checkCancellation()
            var stack = [node.id], members: [Int] = [], bounds = CGRect.null
            var selected = 0, locked = false
            while let id = stack.popLast() {
                guard visited.insert(id).inserted else { continue }
                if let adjacent = neighbors[id] { stack.append(contentsOf: adjacent) }
                guard let j = index[id] else { continue }
                let member = nodes[j]
                members.append(j)
                bounds = bounds.union(try Self.frame(member))
                if ids.contains(id) { selected += 1 }
                locked = locked || member.isLocked
            }
            if !locked && selected == members.count {
                units.append(Unit(indices: members, bounds: bounds, order: i))
            } else {
                skipped += selected
                fixed.append(bounds)
            }
        }
        guard units.count > 1 else { throw CanvasTidyIssue.insufficient }
        let gap = CGFloat(options.spacing)
        let ordered = Self.ordered(units, layout: options.layout)
        let count = ordered.count
        let columns: Int
        switch options.layout {
        case .row: columns = count
        case .column: columns = 1
        case .grid:
            let typicalWidth = ordered.map { $0.bounds.width }.sorted()[count / 2] + gap
            let typicalHeight = ordered.map { $0.bounds.height }.sorted()[count / 2] + gap
            let ideal = (CGFloat(count) * 1.5 * typicalHeight / typicalWidth).squareRoot()
            guard ideal.isFinite else { throw CanvasTidyIssue.invalidGeometry }
            columns = options.columns > 0 ? min(count, options.columns) : Int(min(CGFloat(count), max(2, ideal.rounded())))
        }
        let rows = (count - 1) / columns + 1
        var widths = Array(repeating: CGFloat.zero, count: columns)
        var heights = Array(repeating: CGFloat.zero, count: rows)
        var original = CGRect.null
        for (i, unit) in ordered.enumerated() {
            widths[i % columns] = max(widths[i % columns], unit.bounds.width)
            heights[i / columns] = max(heights[i / columns], unit.bounds.height)
            original = original.union(unit.bounds)
        }
        let w = widths.reduce(0, +) + gap * CGFloat(columns - 1)
        let h = heights.reduce(0, +) + gap * CGFloat(rows - 1)
        let grid = CGRect(x: original.midX - w / 2, y: original.midY - h / 2, width: w, height: h)
        guard grid.minX.isFinite, grid.maxX.isFinite, grid.minY.isFinite, grid.maxY.isFinite else {
            throw CanvasTidyIssue.invalidGeometry
        }
        let placed = Self.avoidingObstacles(grid, fixed: fixed, gap: gap)
        func centers(_ sizes: [CGFloat], start: CGFloat) -> [CGFloat] {
            var cursor = start
            return sizes.map { length in
                defer { cursor += length + gap }
                return cursor + length / 2
            }
        }
        let x = centers(widths, start: placed.minX), y = centers(heights, start: placed.minY)
        var changes: [UUID: CanvasPoint] = [:], frames: [CGRect] = []
        for (i, unit) in ordered.enumerated() {
            let dx = x[i % columns] - unit.bounds.midX, dy = y[i / columns] - unit.bounds.midY
            frames.append(unit.bounds.offsetBy(dx: dx, dy: dy))
            guard abs(dx) > 0.000001 || abs(dy) > 0.000001 else { continue }
            for j in unit.indices {
                let member = nodes[j]
                let center = CanvasPoint(x: member.x + dx, y: member.y + dy)
                guard center.x.isFinite, center.y.isFinite else { throw CanvasTidyIssue.invalidGeometry }
                changes[member.id] = center
            }
        }

        func preview(_ bounds: CGRect, _ blocks: [CGRect], _ changed: [UUID: CanvasPoint]) -> Preview {
            let viewport = bounds.insetBy(dx: -bounds.width * 0.06, dy: -bounds.height * 0.08)
            var lines: [(CGPoint, CGPoint)] = []
            for edge in page.connections where lines.count < 1_000 {
                guard ids.contains(edge.sourceNodeID) || ids.contains(edge.destinationNodeID),
                      let a = index[edge.sourceNodeID], let b = index[edge.destinationNodeID] else { continue }
                let from = changed[edge.sourceNodeID] ?? nodes[a].position
                let to = changed[edge.destinationNodeID] ?? nodes[b].position
                lines.append((CGPoint(x: from.x, y: from.y), CGPoint(x: to.x, y: to.y)))
            }
            return Preview(bounds: viewport, blocks: blocks, fixed: fixed.filter { viewport.intersects($0) }, links: lines)
        }
        self.before = preview(original, ordered.map(\.bounds), [:])
        self.after = preview(placed, frames, changes)
        self.positions = changes
        self.columns = columns
        self.rows = rows
        self.unitCount = count
        self.skippedCount = skipped
        self.options = options
        self.input = selection
    }

    /// The host commits this one candidate with its existing CAS and undo
    /// machinery. Edges, ports, stroke data, asset references and z-order stay intact.
    func applying(to project: FloeCore.CanvasProject, selectedIDs: Set<UUID>) throws -> FloeCore.CanvasProject {
        guard !positions.isEmpty, project.id == input.projectID, project.revision == input.revision,
              project.selectedDocumentID == input.document.id, selectedIDs == input.selectedIDs,
              let page = project.documents.firstIndex(where: { $0.id == input.document.id }),
              project.documents[page] == input.document else { throw CanvasTidyIssue.stale }
        var result = project
        for (i, node) in input.document.nodes.enumerated() {
            if let point = positions[node.id] { result.documents[page].nodes[i].position = point }
        }
        let now = Date()
        result.documents[page].updatedAt = now
        result.updatedAt = now
        return result
    }

    private static func frame(_ node: FloeCore.CanvasNode) throws -> CGRect {
        let radians = node.rotation.truncatingRemainder(dividingBy: 360) * .pi / 180
        let cosine = abs(cos(radians)), sine = abs(sin(radians))
        let width = cosine * node.width + sine * node.height
        let height = cosine * node.height + sine * node.width
        guard node.width > 0, node.height > 0, width.isFinite, height.isFinite,
              node.x.isFinite, node.y.isFinite else { throw CanvasTidyIssue.invalidGeometry }
        return CGRect(x: node.x - width / 2, y: node.y - height / 2, width: width, height: height)
    }

    private static func ordered(_ units: [Unit], layout: CanvasTidyOptions.Layout) -> [Unit] {
        func horizontal(_ a: Unit, _ b: Unit) -> Bool {
            (a.bounds.midX, a.bounds.midY, a.order) < (b.bounds.midX, b.bounds.midY, b.order)
        }
        if layout == .row { return units.sorted(by: horizontal) }
        let vertical = units.sorted {
            ($0.bounds.midY, $0.bounds.midX, $0.order) < ($1.bounds.midY, $1.bounds.midX, $1.order)
        }
        guard layout == .grid else { return vertical }
        // Recover reading order even if the centers of a row are slightly staggered.
        let tolerance = units.map { $0.bounds.height }.sorted()[units.count / 2] * 0.45
        var result: [Unit] = [], start = 0
        while start < vertical.count {
            var end = start + 1
            while end < vertical.count, vertical[end].bounds.midY - vertical[start].bounds.midY <= tolerance { end += 1 }
            result.append(contentsOf: vertical[start..<end].sorted(by: horizontal))
            start = end
        }
        return result
    }

    /// For each axis, merge the forbidden translation intervals touching
    /// zero. Move the entire grid by the smaller displacement, never moving
    /// an obstacle. This remains O(n log n) even for dense selections.
    private static func avoidingObstacles(_ grid: CGRect, fixed: [CGRect], gap: CGFloat) -> CGRect {
        let padded = grid.insetBy(dx: -gap, dy: -gap)
        guard fixed.contains(where: { padded.intersects($0) }) else { return grid }
        func offset(horizontal: Bool) -> CGFloat {
            var spans: [(CGFloat, CGFloat)] = []
            for frame in fixed {
                if horizontal {
                    guard frame.maxY > padded.minY, frame.minY < padded.maxY else { continue }
                    spans.append((frame.minX - padded.maxX, frame.maxX - padded.minX))
                } else {
                    guard frame.maxX > padded.minX, frame.minX < padded.maxX else { continue }
                    spans.append((frame.minY - padded.maxY, frame.maxY - padded.minY))
                }
            }
            spans.sort { $0.0 < $1.0 }
            var low = CGFloat.zero, high = -CGFloat.infinity
            for (start, end) in spans {
                if start >= high && high > 0 { break }
                if start >= high && start >= 0 { return 0 }
                if start >= high { low = start; high = end }
                else { low = min(low, start); high = max(high, end) }
            }
            guard high > 0 else { return 0 }
            return abs(low) < abs(high) ? low : high
        }
        let x = offset(horizontal: true), y = offset(horizontal: false)
        return abs(x) < abs(y) ? grid.offsetBy(dx: x, dy: 0) : grid.offsetBy(dx: 0, dy: y)
    }
}
