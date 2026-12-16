// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeDiagramCore

/// Pure multi-node alignment, equal-gap distribution and size-aware grid tidy.
/// Locked carriers (a locked node or any ancestor carrying a locked descendant)
/// are never moved; moving a container/topic translates its unlocked subtree
/// rigidly and keeps internal manual waypoints attached.
public enum DiagramSelectionArranger {
    public enum Alignment: String, Codable, CaseIterable, Sendable {
        case left, centerX, right, top, centerY, bottom
    }
    public enum Axis: String, Codable, CaseIterable, Sendable {
        case horizontal, vertical
    }

    public struct Plan: Sendable, Equatable {
        /// Only elements whose frame actually changes.
        public var frames: [UUID: DiagramRect]
        public var skippedLockedIDs: Set<UUID>
        public var isEmpty: Bool { frames.isEmpty }

        public init(frames: [UUID: DiagramRect], skippedLockedIDs: Set<UUID>) {
            self.frames = frames; self.skippedLockedIDs = skippedLockedIDs
        }

        public func edits(on page: DiagramPage) -> [DiagramEdit] {
            page.elements.compactMap { old in
                guard let frame = frames[old.id], frame != old.frame else { return nil }
                var node = old; node.frame = frame
                return .upsertElement(pageID: page.id, element: node)
            }
        }
    }

    private struct Movable {
        var element: DiagramElement
        var frame: DiagramRect
        var descendants: [UUID]
    }

    private static func prepare(_ page: DiagramPage, selection: Set<UUID>) throws -> (roots: [Movable], bounds: DiagramRect, skipped: Set<UUID>) {
        guard !selection.isEmpty else { throw DiagramError.invalid("empty arrangement selection") }
        let index = DiagramPageIndex(page)
        guard selection.isSubset(of: Set(index.elements.keys)) else { throw DiagramError.invalid("unknown arrangement selection") }
        let layoutFrames = (try? DiagramLayoutEngine.layout(page).frames) ?? [:]
        var carryingLocked = index.effectivelyLockedIDs
        var queue = Array(carryingLocked), cursor = 0
        while cursor < queue.count {
            let id = queue[cursor]; cursor += 1
            for parent in [index.elements[id]?.parentID, index.elements[id]?.containerID].compactMap({ $0 }) where carryingLocked.insert(parent).inserted {
                queue.append(parent)
            }
        }
        let selected = page.elements.filter { selection.contains($0.id) }
        var all: [Movable] = [], roots: [Movable] = [], skipped = Set<UUID>()
        var union: DiagramRect?
        for element in selected {
            guard let frame = element.frame ?? layoutFrames[element.id], frame.isValid else { continue }
            union = union?.union(frame) ?? frame
            if carryingLocked.contains(element.id) { skipped.insert(element.id); continue }
            let descendants = index.descendants(of: [element.id]).subtracting([element.id]).filter { !carryingLocked.contains($0) }
            let item = Movable(element: element, frame: frame, descendants: descendants.sorted())
            all.append(item)
        }
        // Only translate top-most selected carriers so nested selections never move twice.
        let selectedAll = Set(all.map(\.element.id))
        for item in all {
            var ancestor = item.element.parentID ?? item.element.containerID
            var covered = false
            var seen = Set<UUID>()
            while let id = ancestor, seen.insert(id).inserted {
                if selectedAll.contains(id) { covered = true; break }
                ancestor = index.elements[id]?.parentID ?? index.elements[id]?.containerID
            }
            if !covered { roots.append(item) }
        }
        guard let union else { throw DiagramError.invalid("selection has no valid frames") }
        return (roots, union, skipped)
    }

    public static func align(_ alignment: Alignment, page: DiagramPage, selection: Set<UUID>) throws -> Plan {
        let context = try prepare(page, selection: selection)
        guard !context.roots.isEmpty else { return Plan(frames: [:], skippedLockedIDs: context.skipped) }
        let b = context.bounds
        var targets: [UUID: DiagramRect] = [:]
        for item in context.roots {
            var f = item.frame
            switch alignment {
            case .left: f.x = b.x
            case .right: f.x = b.maxX - f.width
            case .centerX: f.x = b.center.x - f.width / 2
            case .top: f.y = b.y
            case .bottom: f.y = b.maxY - f.height
            case .centerY: f.y = b.center.y - f.height / 2
            }
            targets[item.element.id] = f
        }
        return applyRigid(targets, context: context, page: page)
    }

    /// Distributes nodes with equal *visual gaps* between heterogeneous box sizes.
    /// With `spacing == nil`, the outer edges of the first and last items stay anchored;
    /// with an explicit `spacing`, the first item stays anchored and later items follow.
    public static func distribute(_ axis: Axis, page: DiagramPage, selection: Set<UUID>, spacing: Double? = nil) throws -> Plan {
        if let spacing {
            guard spacing.isFinite, spacing >= 0, spacing < 1_000_000 else { throw DiagramError.invalid("distribution spacing") }
        }
        let context = try prepare(page, selection: selection)
        guard context.roots.count >= 2 else {
            if context.roots.isEmpty { return Plan(frames: [:], skippedLockedIDs: context.skipped) }
            throw DiagramError.invalid("distribute requires at least two movable items")
        }
        let horizontal = axis == .horizontal
        let ordered = context.roots.sorted {
            let a = horizontal ? $0.frame.center.x : $0.frame.center.y
            let b = horizontal ? $1.frame.center.x : $1.frame.center.y
            return a == b ? $0.element.id.uuidString < $1.element.id.uuidString : a < b
        }
        let totalSize = ordered.reduce(0.0) { $0 + (horizontal ? $1.frame.width : $1.frame.height) }
        let first = ordered[0].frame, last = ordered[ordered.count - 1].frame
        let gap: Double
        if let spacing { gap = spacing }
        else {
            let available = (horizontal ? last.maxX - first.x : last.maxY - first.y) - totalSize
            gap = available / Double(ordered.count - 1)
        }
        guard gap.isFinite, abs(gap) < 10_000_000 else { throw DiagramError.invalid("distribution overflow") }
        var targets: [UUID: DiagramRect] = [:]
        var cursor = horizontal ? first.x : first.y
        for item in ordered {
            var f = item.frame
            if horizontal { f.x = cursor; cursor += f.width + gap }
            else { f.y = cursor; cursor += f.height + gap }
            targets[item.element.id] = f
        }
        return applyRigid(targets, context: context, page: page)
    }

    /// Packs movable items into a size-aware grid in reading order, anchored at
    /// the selection's original bounding-box center.
    public static func tidyGrid(page: DiagramPage, selection: Set<UUID>, spacing: Double = 32, columns: Int? = nil) throws -> Plan {
        guard spacing.isFinite, spacing >= 0, spacing < 1_000_000 else { throw DiagramError.invalid("grid spacing") }
        if let columns, !(1...1_000).contains(columns) { throw DiagramError.invalid("grid columns") }
        let context = try prepare(page, selection: selection)
        guard context.roots.count >= 2 else {
            if context.roots.isEmpty { return Plan(frames: [:], skippedLockedIDs: context.skipped) }
            throw DiagramError.invalid("grid tidy requires at least two movable items")
        }
        let sorted = readingOrder(context.roots)
        let count = sorted.count
        let columnCount = columns ?? max(1, Int(ceil(sqrt(Double(count)))))
        let columnWidth = sorted.map(\.frame.width).max() ?? 0
        var rows: [[Movable]] = []
        for start in stride(from: 0, to: count, by: columnCount) {
            rows.append(Array(sorted[start..<min(count, start + columnCount)]))
        }
        let rowHeights = rows.map { row in row.map(\.frame.height).max() ?? 0 }
        let totalWidth = Double(rows.map(\.count).max() ?? 1) * columnWidth + Double(max(0, (rows.map(\.count).max() ?? 1) - 1)) * spacing
        let totalHeight = rowHeights.reduce(0, +) + Double(max(0, rows.count - 1)) * spacing
        var targets: [UUID: DiagramRect] = [:]
        var y = context.bounds.center.y - totalHeight / 2
        for (rowIndex, row) in rows.enumerated() {
            let rowWidth = Double(row.count) * columnWidth + Double(max(0, row.count - 1)) * spacing
            var x = context.bounds.center.x - totalWidth / 2 + (totalWidth - rowWidth) / 2
            for item in row {
                var f = item.frame
                f.x = x + (columnWidth - f.width) / 2
                f.y = y + (rowHeights[rowIndex] - f.height) / 2
                targets[item.element.id] = f
                x += columnWidth + spacing
            }
            y += rowHeights[rowIndex] + spacing
        }
        return applyRigid(targets, context: context, page: page)
    }

    private static func readingOrder(_ items: [Movable]) -> [Movable] {
        let heights = items.map(\.frame.height).sorted()
        let tolerance = max(24, heights[heights.count / 2] * 0.5)
        var rows: [[Movable]] = []
        for item in items.sorted(by: { $0.frame.center.y == $1.frame.center.y ? $0.frame.center.x < $1.frame.center.x : $0.frame.center.y < $1.frame.center.y }) {
            if var last = rows.last, let anchor = last.first, abs(anchor.frame.center.y - item.frame.center.y) <= tolerance {
                last.append(item); rows[rows.count - 1] = last
            } else {
                rows.append([item])
            }
        }
        return rows.flatMap { $0.sorted { $0.frame.center.x == $1.frame.center.x ? $0.element.id.uuidString < $1.element.id.uuidString : $0.frame.center.x < $1.frame.center.x } }
    }

    private static func applyRigid(_ targets: [UUID: DiagramRect], context: (roots: [Movable], bounds: DiagramRect, skipped: Set<UUID>), page: DiagramPage) -> Plan {
        var frames: [UUID: DiagramRect] = [:]
        let byID = Dictionary(page.elements.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for root in context.roots {
            guard let target = targets[root.element.id] else { continue }
            let delta = DiagramPoint(x: target.x - root.frame.x, y: target.y - root.frame.y)
            if delta.x == 0, delta.y == 0 { continue }
            if root.frame != target { frames[root.element.id] = target }
            for id in root.descendants {
                guard let node = byID[id] else { continue }
                // Unpinned descendants are laid out from their pinned ancestor by DiagramLayoutEngine.
                guard let frame = node.frame else { continue }
                frames[id] = frame.translated(by: delta)
            }
        }
        return Plan(frames: frames, skippedLockedIDs: context.skipped)
    }
}
