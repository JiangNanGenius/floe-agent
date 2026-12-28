// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import CoreGraphics
import FloeCAD
import FloeBuildingCAD
import FloeInteriorCore

/// A conservative preview for an explicit command, never a model inference on load.
/// Match the same inside-face convention as the native rectangular room bridge.
struct BuildingRoomOutline: Equatable {
    let storeyID: UUID
    let minimum: [Double]
    let maximum: [Double]
    let thickness: Double
    let height: Double
    let wallIDs: [UUID]
    let openingIDs: [UUID]

    init?(_ model: CADBuildingDocument, storeyID: UUID) {
        guard model.elements.count < 1_000, model.storeys.contains(where: { $0.id == storeyID }) else { return nil }
        let floor = model.elements.filter { $0.storeyID == storeyID }
        guard !floor.contains(where: { $0.kind == .slab || $0.kind == .space }) else { return nil }
        self.init(storeyID: storeyID, floor: floor)
    }

    /// Only call a distance "inside" if the four referenced walls and the
    /// recorded space still agree. A slab or an unbound rectangle is not a room.
    static func measured(in model: CADBuildingDocument, rooms: [FloeBuildingCADRoomBinding]) -> [Self] {
        var elements: [UUID: CADBuildingElement] = [:]
        for item in model.elements {
            guard elements.updateValue(item, forKey: item.id) == nil else { return [] }
        }
        var seen = Set<UUID>()
        return rooms.compactMap { room in
            guard let space = elements[room.roomID], space.kind == .space,
                  space.storeyID == room.storeyID, space.baseOffsetMM == 0,
                  room.wallIDs.count == 4, Set(room.wallIDs).count == 4 else { return nil }
            let walls = room.wallIDs.compactMap { elements[$0] }
            if let matched = try? BuildingRoomTopology.link(space, in: walls),
               Set(matched.wallIDs) == Set(room.wallIDs), seen.insert(space.id).inserted {
                return Self(space: space, link: matched)
            }
            guard walls.allSatisfy({ $0.storeyID == room.storeyID }),
                  let outline = Self(storeyID: room.storeyID, floor: walls),
                  space.a.count == 2, space.b.count == 2,
                  (0..<2).allSatisfy({ abs(space.a[$0] - outline.minimum[$0]) < 1e-6 &&
                                     abs(space.b[$0] - outline.maximum[$0]) < 1e-6 }),
                  seen.insert(space.id).inserted else { return nil }
            return outline
        }
    }

    private init(space: CADBuildingElement, link: FloeBuildingCADRoomBinding) {
        minimum = space.a
        maximum = space.b
        storeyID = space.storeyID
        height = space.heightMM
        thickness = space.thicknessMM
        wallIDs = link.wallIDs
        openingIDs = []
    }

    static func mm(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
    }

    var sizeText: String {
        "\(Self.mm(maximum[0] - minimum[0])) × \(Self.mm(maximum[1] - minimum[1])) mm"
    }

    private init?(storeyID: UUID, floor: [CADBuildingElement]) {
        let walls = floor.filter { $0.kind == .wall }
        guard walls.count == 4, let first = walls.first, walls.allSatisfy({
            $0.a.count == 2 && $0.b.count == 2 && $0.baseOffsetMM == 0 &&
            $0.thicknessMM == first.thicknessMM
        }) else { return nil }

        // Reject gaps, diagonal edges, duplicated sides and intermediate corner points.
        let horizontal = walls.filter { $0.a[1] == $0.b[1] }.sorted { $0.a[1] < $1.a[1] }
        let vertical = walls.filter { $0.a[0] == $0.b[0] }.sorted { $0.a[0] < $1.a[0] }
        guard horizontal.count == 2, vertical.count == 2 else { return nil }
        let x = vertical.map { $0.a[0] }, y = horizontal.map { $0.a[1] }
        guard horizontal.allSatisfy({ [$0.a[0], $0.b[0]].sorted() == x }),
              vertical.allSatisfy({ [$0.a[1], $0.b[1]].sorted() == y }),
              x[1] - x[0] > first.thicknessMM + 0.1, y[1] - y[0] > first.thicknessMM + 0.1 else { return nil }
        let half = first.thicknessMM / 2
        minimum = [x[0] + half, y[0] + half]
        maximum = [x[1] - half, y[1] - half]
        self.storeyID = storeyID
        thickness = first.thicknessMM
        height = walls.map(\.heightMM).min() ?? first.heightMM
        let ids = [horizontal[0].id, vertical[1].id, horizontal[1].id, vertical[0].id]
        wallIDs = ids
        openingIDs = floor.compactMap { item in
            guard item.kind == .door || item.kind == .window,
                  let host = item.hostID, ids.contains(host) else { return nil }
            return item.id
        }
    }
}

/// Position the single measured label in screen points. Skip it rather
/// than clipping text or covering a plan object at small scales.
enum BuildingRoomLabel {
    static func frame(size: CGSize, inside room: CGRect, viewport: CGSize, avoiding occupied: [CGRect]) -> CGRect? {
        guard size.width > 0, size.height > 0, viewport.width > 16, viewport.height > 50 else { return nil }
        let visible = CGRect(x: 8, y: 8, width: viewport.width - 16, height: viewport.height - 50)
        let area = room.intersection(visible)
        guard area.width >= size.width, area.height >= size.height else { return nil }
        // Walls reserve the room edges. Try the interior before the perimeter
        // so furniture at the centre does not hide an otherwise readable label.
        let dx = (area.width - size.width) / 4
        let dy = (area.height - size.height) / 4
        let columns = [area.midX, area.midX - dx, area.midX + dx, area.minX + size.width / 2, area.maxX - size.width / 2]
        for y in [area.midY, area.midY - dy, area.midY + dy, area.minY + size.height / 2, area.maxY - size.height / 2] {
            for x in columns {
                let box = CGRect(x: x - size.width / 2, y: y - size.height / 2, width: size.width, height: size.height)
                if !occupied.contains(where: { box.intersects($0) }) { return box }
            }
        }
        return nil
    }
}

/// Only an isolated rectangular shell or its matching recorded space defines
/// one editable inside span. Never choose a side by wall direction or name.
struct BuildingInsideSpan: Equatable {
    /// Distances from the authored wall endpoints to the two interior corners.
    /// A can be the high coordinate. The return walls can have different thicknesses.
    var openingLimits: BuildingOpeningLimits {
        let increasing = wall.b[axis] > wall.a[axis]
        let first = increasing ? outline.minimum[axis] : outline.maximum[axis]
        return .init(start: abs(first - wall.a[axis]), length: millimetres)
    }

    let wall: CADBuildingElement
    let roomID: UUID?
    let outline: BuildingRoomOutline
    let axis: Int
    var millimetres: Double { outline.maximum[axis] - outline.minimum[axis] }

    init?(_ wall: CADBuildingElement, in model: CADBuildingDocument, rooms: [FloeBuildingCADRoomBinding]) {
        let floor = model.elements.filter { $0.storeyID == wall.storeyID }
        let walls = floor.filter { $0.kind == .wall }
        let wallIDs = Set(walls.map(\.id))
        guard wall.kind == .wall, walls.count == 4, walls.contains(wall),
              walls.allSatisfy({ $0.thicknessMM == wall.thicknessMM }),
              wallIDs.count == 4, !floor.contains(where: { $0.kind == .slab }) else { return nil }
        let spaces = floor.filter { $0.kind == .space }
        let links = rooms.filter { $0.storeyID == wall.storeyID || !wallIDs.isDisjoint(with: $0.wallIDs) }
        if spaces.isEmpty, links.isEmpty {
            guard let loop = BuildingRoomOutline(model, storeyID: wall.storeyID) else { return nil }
            outline = loop
            roomID = nil
        } else {
            guard links.count == 1, spaces.count == 1, let link = links.first,
                  link.roomID == spaces.first?.id, link.storeyID == wall.storeyID,
                  let loop = BuildingRoomOutline.measured(in: model, rooms: [link]).first else { return nil }
            outline = loop
            roomID = link.roomID
        }
        self.wall = wall
        axis = wall.a[1] == wall.b[1] ? 0 : 1
    }

    func centreline(for inside: Double) -> Double { wall.lengthMM + (inside - millimetres) }
    func inside(for centreline: Double) -> Double { millimetres + (centreline - wall.lengthMM) }

    /// A centreline-valid opening may still be buried by the perpendicular
    /// return. Test both parallel walls in world coordinates, including B → A.
    func validateOpenings(in model: CADBuildingDocument) throws {
        let parallel = Set(model.elements.lazy.filter {
            self.outline.wallIDs.contains($0.id) && $0.a[1 - self.axis] == $0.b[1 - self.axis]
        }.map(\.id))
        for item in model.elements where item.kind == .door || item.kind == .window {
            guard let host = item.hostID, parallel.contains(host) else { continue }
            guard item.a.count == 2, item.b.count == 2,
                  min(item.a[axis], item.b[axis]) >= outline.minimum[axis] - 1e-6,
                  max(item.a[axis], item.b[axis]) <= outline.maximum[axis] + 1e-6 else {
                throw BuildingPlanEdit.Problem.corner
            }
        }
    }
}

/// Keep the user's literal draft when switching references. Converting back
/// uses the original number, never a rounded preview.
struct BuildingPlanLength {
    let span: BuildingInsideSpan?
    var fixedEnd: InteriorWallEndpoint = .start
    private(set) var inside: Bool
    private var sourceInside: Bool
    private var sourceText: String
    private var sourceValue: Double?

    init(wall: CADBuildingElement, span: BuildingInsideSpan?) {
        self.span = span
        inside = span != nil
        sourceInside = span != nil
        let mm = span?.millimetres ?? wall.lengthMM
        sourceValue = mm
        sourceText = span == nil ? Self.exact(mm) : BuildingRoomOutline.mm(mm)
    }

    private static func exact(_ value: Double) -> String {
        value.rounded() == value ? String(format: "%.0f", value) : String(value)
    }

    private func value(inside requested: Bool) -> Double? {
        guard let input = sourceValue else { return nil }
        guard let span, requested != sourceInside else { return input }
        return requested ? span.inside(for: input) : span.centreline(for: input)
    }

    var text: String {
        get {
            if inside == sourceInside { return sourceText }
            return value(inside: inside).map(Self.exact) ?? ""
        }
        set {
            sourceInside = inside
            sourceText = newValue
            let literal = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let separator = Locale.current.decimalSeparator ?? "."
            let input = Double(literal.replacingOccurrences(of: separator, with: "."))
            sourceValue = input?.isFinite == true ? input : nil
        }
    }

    mutating func select(inside requested: Bool) -> Bool {
        guard span != nil, sourceValue != nil else { return false }
        inside = requested
        return true
    }

    var alternate: String? {
        guard span != nil, let n = value(inside: !inside), n > 0, n <= 1_000_000 else { return nil }
        return BuildingRoomOutline.mm(n) + " mm"
    }

    func edit(wallID: UUID) -> BuildingPlanEdit? {
        guard let mm = value(inside: inside), span == nil || span?.wall.id == wallID else { return nil }
        // Moving A requires the same corner and room checks in both units.
        if inside || fixedEnd == .end {
            guard let span, let target = value(inside: true) else { return nil }
            return .insideLength(span, target, fixed: fixedEnd)
        }
        return .length(wallID, mm)
    }
}

struct WallPlanProjection: Equatable {
    let size: CGSize
    let centre: [Double]
    let mmPerPoint: Double

    func screen(_ point: [Double]) -> CGPoint {
        CGPoint(x: size.width / 2 + (point[0] - centre[0]) / mmPerPoint,
                y: size.height / 2 - (point[1] - centre[1]) / mmPerPoint)
    }

    func plan(_ point: CGPoint) -> [Double] {
        [centre[0] + (point.x - size.width / 2) * mmPerPoint,
         centre[1] - (point.y - size.height / 2) * mmPerPoint]
    }
}

/// One immutable wall edit, evaluated by the same command as commitWallEdit.
/// A plan's Y coordinate grows upwards. Never infer A/B from screen position.
struct BuildingWallMotion {
    enum Side: Equatable { case left, right, top, bottom }
    let edit: BuildingPlanEdit
    let before: [CADBuildingElement]
    let after: [CADBuildingElement]
    let fixedEnd: InteriorWallEndpoint
    let oldWall: CADBuildingElement
    let wall: CADBuildingElement
    let movingWall: CADBuildingElement
    let side: Side
    let distance: Double
    let outward: Bool
    let horizontal: Bool

    init(_ draft: BuildingPlanLength, in model: CADBuildingDocument,
         rooms: [FloeBuildingCADRoomBinding]) throws {
        guard let span = draft.span,
              BuildingInsideSpan(span.wall, in: model, rooms: rooms) == span,
              let change = draft.edit(wallID: span.wall.id) else { throw BuildingPlanEdit.Problem.stale }
        let target = try change.evaluated(in: model, rooms: rooms)
        let ids = Set(span.outline.wallIDs)
        let old = model.elements.filter { ids.contains($0.id) }
        let new = target.elements.filter { ids.contains($0.id) }
        guard old.count == 4, new.count == 4,
              let selected = new.first(where: { $0.id == span.wall.id }),
              let next = BuildingInsideSpan(selected, in: target, rooms: rooms),
              next.roomID == span.roomID, next.outline.wallIDs == span.outline.wallIDs else {
            throw BuildingPlanEdit.Problem.connection
        }
        // Centreline edits also need to clear the inside face on both returns.
        try next.validateOpenings(in: target)

        let keepA = draft.fixedEnd == .start
        let pivot = keepA ? span.wall.a : span.wall.b
        let from = keepA ? span.wall.b : span.wall.a
        let to = keepA ? selected.b : selected.a
        let axis = span.axis
        let returns = old.filter { $0.id != span.wall.id && ($0.a == from || $0.b == from) }
        guard pivot == (keepA ? selected.a : selected.b), from[1-axis] == to[1-axis],
              returns.count == 1, let prior = returns.first,
              let moved = new.first(where: { $0.id == prior.id }),
              moved.a[axis] == to[axis], moved.b[axis] == to[axis],
              moved.a[1-axis] == prior.a[1-axis], moved.b[1-axis] == prior.b[1-axis] else {
            throw BuildingPlanEdit.Problem.connection
        }
        let positive = from[axis] > pivot[axis]
        side = axis == 0 ? (positive ? .right : .left) : (positive ? .top : .bottom)
        distance = abs(to[axis] - from[axis])
        outward = selected.lengthMM > span.wall.lengthMM
        horizontal = axis == 0
        edit = change
        before = old
        after = new
        fixedEnd = draft.fixedEnd
        oldWall = span.wall
        wall = selected
        movingWall = moved
    }

    /// One transform for both sets of centre lines, with room for end labels.
    func projection(in size: CGSize) -> WallPlanProjection? {
        let points = (before + after).flatMap { [$0.a, $0.b] }
        let xs = points.map { $0[0] }, ys = points.map { $0[1] }
        guard let left = xs.min(), let right = xs.max(), let top = ys.max(), let bottom = ys.min(),
              size.width.isFinite, size.height.isFinite, size.width > 64, size.height > 64 else { return nil }
        let scale = max((right - left) / (size.width - 64), (top - bottom) / (size.height - 64))
        guard scale.isFinite, scale > 0 else { return nil }
        return WallPlanProjection(size: size, centre: [(left + right) / 2, (bottom + top) / 2],
                                  mmPerPoint: scale)
    }
}

/// The dragged corners describe finished faces. Normalize direction before adding wall thickness.
struct BuildingRoomRectangle: Equatable {
    let minimum: [Double]
    let width: Double
    let depth: Double

    init?(_ a: [Double], _ b: [Double]) {
        guard a.count == 2, b.count == 2, (a + b).allSatisfy({ $0.isFinite }) else { return nil }
        let lo = zip(a, b).map { (min($0, $1) / 50).rounded() * 50 }
        let hi = zip(a, b).map { (max($0, $1) / 50).rounded() * 50 }
        minimum = lo
        width = hi[0] - lo[0]
        depth = hi[1] - lo[1]
        guard (300...100_000).contains(width), (300...100_000).contains(depth) else { return nil }
    }
}

/// Empty-floor preset. Width and depth are finished inside dimensions.
/// Use the same opening solver and room outline as hand-drawn walls.
struct BuildingRoomPreset {
    var width = 4000.0
    var depth = 3000.0
    var height = 2700.0
    var thickness = 200.0
    var openings = true
    var origin: [Double] = [0, 0]

    func walls(in original: CADBuildingDocument, floor: UUID, chinese: Bool) throws -> (CADBuildingDocument, BuildingRoomOutline) {
        guard original.elements.isEmpty, original.storeys.contains(where: { $0.id == floor }) else {
            throw BuildingPlanEdit.Problem.stale
        }
        guard origin.count == 2, origin.allSatisfy(\.isFinite),
              [width, depth, height, thickness].allSatisfy({ $0.isFinite && (1...100_000).contains($0) }),
              !openings || (width >= 1800 && height >= 2200) else {
            throw BuildingPlanEdit.Problem.range
        }
        var model = original
        let r = thickness / 2
        let x = origin[0] - r, y = origin[1] - r
        let right = origin[0] + width + r, top = origin[1] + depth + r
        let p = [[x, y], [right, y], [right, top], [x, top]]
        let walls = (0..<4).map { i in
            CADBuildingElement(storeyID: floor, kind: .wall, name: (chinese ? "墙 " : "Wall ") + String(i + 1),
                               a: p[i], b: p[(i + 1) % 4], thicknessMM: thickness, heightMM: height)
        }
        model.elements.append(contentsOf: walls)
        try model.validate()
        if openings {
            model = try BuildingPlanEdit.opening(walls[0].id, id: nil, kind: .door, offset: r + 150, width: 900,
                                                 height: 2100, sill: 0).evaluated(in: model, rooms: [])
            model = try BuildingPlanEdit.opening(walls[2].id, id: nil, kind: .window, offset: (width + thickness - 1500) / 2,
                                                 width: 1500, height: 1200, sill: 900).evaluated(in: model, rooms: [])
        }
        guard let outline = BuildingRoomOutline(model, storeyID: floor) else { throw BuildingPlanEdit.Problem.inside }
        return (model, outline)
    }
}

/// Edits are evaluated on a value copy for the inspector and again behind the
/// live session's revision fence. No second drawing or persistent object IDs.
/// Test only the changed part of a rectangular resize. A wall-face furniture
/// move stores a pose, not an attachment. Never edit or infer an attachment.
struct BuildingWallSweep {
    enum Effect { case clear, separates, crosses }
    private let axis: Int
    private let origin: Double
    private let sign: Double
    private let travel: Double
    private let half: Double
    private let tangent: ClosedRange<Double>
    private let base: Double
    private let top: Double
    private let growing: Bool
    private let epsilon = 1e-6 // mm, same as the inside-length readback

    init?(_ edit: BuildingPlanEdit, in model: CADBuildingDocument,
          after: [CADBuildingElement], rooms: [FloeBuildingCADRoomBinding]) throws {
        switch edit {
        case .length, .insideLength: break
        case .opening, .remove: return nil
        }
        guard let wall = model.elements.first(where: { $0.id == edit.wallID }),
              let span = BuildingInsideSpan(wall, in: model, rooms: rooms) else { return nil }
        guard let next = after.first(where: { $0.id == wall.id }),
              let floor = model.storeys.first(where: { $0.id == wall.storeyID }) else {
            throw BuildingPlanEdit.Problem.stale
        }
        let keepA = next.a == wall.a
        guard keepA || next.b == wall.b else { throw BuildingPlanEdit.Problem.connection }
        let from = keepA ? wall.b : wall.a, to = keepA ? next.b : next.a
        let i = span.axis, j = 1 - i, delta = to[i] - from[i]
        guard abs(delta) > epsilon else { return nil }
        axis = i
        origin = from[i]
        sign = delta > 0 ? 1 : -1
        travel = abs(delta)
        let radius = span.outline.thickness / 2
        half = radius
        tangent = (span.outline.minimum[j] - radius)...(span.outline.maximum[j] + radius)
        base = floor.elevationMM + wall.baseOffsetMM
        top = base + span.outline.height
        growing = next.lengthMM > wall.lengthMM
    }

    /// Cull unaffected assemblies before asking CAD to revalidate their
    /// bindings. Bounds here are only a broad phase, never the collision test.
    func nearby(minimum a: [Double], maximum b: [Double]) throws -> Bool {
        guard a.count == 3, b.count == 3,
              zip(a, b).allSatisfy({ $0.isFinite && $1.isFinite && $0 <= $1 }) else {
            throw BuildingPlanEdit.Problem.unknownClearance
        }
        guard b[1] > base + epsilon, a[1] < top - epsilon else { return false }
        let low = [a[0], -b[2]], high = [b[0], -a[2]]
        let target = origin + sign * travel
        return high[axis] >= min(origin, target) - half - epsilon &&
            low[axis] <= max(origin, target) + half + epsilon &&
            high[1 - axis] >= tangent.lowerBound - half - epsilon &&
            low[1 - axis] <= tangent.upperBound + half + epsilon
    }

    /// Each projected box is checked separately. Clip to the wall's actual
    /// span before measuring depth, so a rotated box's empty AABB corners
    /// cannot stop an edit. The projected vertices need no winding order.
    func effect(of points: ArraySlice<SIMD2<Double>>, bottom: Double, top upper: Double) throws -> Effect {
        guard bottom.isFinite, upper.isFinite, bottom <= upper, !points.isEmpty,
              points.count <= 8, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            throw BuildingPlanEdit.Problem.unknownClearance
        }
        guard upper > base + epsilon, bottom < top - epsilon else { return .clear }
        let j = 1 - axis
        func clipped(_ range: ClosedRange<Double>) -> ClosedRange<Double>? {
            let lo = range.lowerBound, hi = range.upperBound
            guard points.contains(where: { $0[j] > lo + epsilon }),
                  points.contains(where: { $0[j] < hi - epsilon }) else { return nil }
            var low = Double.infinity, high = -Double.infinity
            func include(_ coordinate: Double) {
                let depth = sign * (coordinate - origin)
                low = min(low, depth)
                high = max(high, depth)
            }
            for p in points {
                if range.contains(p[j]) { include(p[axis]) }
                // All box edges are among these pairs. Diagonals are inside
                // the convex projection and cannot enlarge its clipped extent.
                for edge in [lo, hi] where p[j] < edge {
                    for q in points where q[j] > edge {
                        let t = (edge - p[j]) / (q[j] - p[j])
                        include(p[axis] + t * (q[axis] - p[axis]))
                    }
                }
            }
            return low <= high ? low...high : nil
        }
        // The exposed half-ends of the parallel walls grow up to the new centreline.
        if growing {
            for cap in [(tangent.lowerBound - half)...tangent.lowerBound,
                        tangent.upperBound...(tangent.upperBound + half)] {
                if let end = clipped(cap),
                   end.lowerBound >= -epsilon, end.lowerBound < travel - epsilon,
                   end.upperBound > epsilon { return .crosses }
            }
        }
        guard let box = clipped(tangent) else { return .clear }
        // The leading face may come flush, but cannot enter or jump over
        // a previously clear box. A pre-existing overlap alone is not a hit.
        let near = box.lowerBound, far = box.upperBound
        if near >= half - epsilon, near < half + travel - epsilon { return .crosses }
        // A prior overlap is different from newly losing the entire
        // portion that still lay ahead of the leading face.
        if far > half + epsilon, far < travel + half - epsilon { return .crosses }
        if abs(far + half) <= epsilon { return .separates }
        return .clear
    }

    /// A high shelf and a low support can have different footprints.
    /// Only compare each footprint at its own elevation.
    func furniture(_ corners: [[Double]], bodies: Int) throws -> Effect {
        guard bodies > 0, corners.count.isMultiple(of: 8), corners.count / 8 == bodies else {
            throw BuildingPlanEdit.Problem.unknownClearance
        }
        var result = Effect.clear
        var footprint: [SIMD2<Double>] = []
        footprint.reserveCapacity(8)
        for start in stride(from: 0, to: corners.count, by: 8) {
            footprint.removeAll(keepingCapacity: true)
            var lower = Double.infinity
            var upper = -Double.infinity
            for p in corners[start..<(start + 8)] {
                guard p.count == 3, p.allSatisfy(\.isFinite) else {
                    throw BuildingPlanEdit.Problem.unknownClearance
                }
                lower = min(lower, p[1])
                upper = max(upper, p[1])
                footprint.append(SIMD2(p[0], -p[2]))
            }
            switch try effect(of: footprint[...], bottom: lower, top: upper) {
            case .crosses: return .crosses
            case .separates: result = .separates
            case .clear: break
            }
        }
        return result
    }

    func panel(minimum a: [Double], maximum b: [Double]) throws -> Effect {
        guard try nearby(minimum: a, maximum: b) else { return .clear }
        let points = [SIMD2(a[0], -a[2]), SIMD2(b[0], -a[2]), SIMD2(b[0], -b[2]), SIMD2(a[0], -b[2])]
        return try effect(of: points[...], bottom: a[1], top: b[1])
    }
}

/// Only the presentation changes reference. CAD always stores the distance from A.
struct BuildingOpeningLimits: Equatable {
    let start: Double
    let length: Double

    func offset(distance: Double, width: Double, fromB: Bool) -> Double {
        start + (fromB ? length - distance - width : distance)
    }

    func distance(offset: Double, width: Double, fromB: Bool) -> Double {
        fromB ? start + length - offset - width : offset - start
    }

    func accepts(offset: Double, width: Double) -> Bool {
        offset.isFinite && width.isFinite && width > 0 && offset >= start - 1e-6 &&
            offset + width <= start + length + 1e-6
    }

    func proposedOffset(width: Double, openings: [CADBuildingElement]) -> Double {
        var cursor = start, best = start, space = 0.0
        for item in openings.sorted(by: { ($0.offsetMM ?? 0) < ($1.offsetMM ?? 0) }) {
            guard let left = item.offsetMM, let size = item.widthMM else { continue }
            if left - cursor > space { best = cursor; space = left - cursor }
            cursor = max(cursor, left + size)
        }
        if start + length - cursor > space { best = cursor; space = start + length - cursor }
        return best + max(0, (space - width) / 2)
    }
}

enum BuildingPlanEdit {
    case length(UUID, Double)
    case insideLength(BuildingInsideSpan, Double, fixed: InteriorWallEndpoint = .start)
    case opening(UUID, id: UUID?, kind: CADBuildingElement.Kind, offset: Double,
                 width: Double, height: Double, sill: Double)
    case remove(UUID, id: UUID)

    var wallID: UUID {
        switch self {
        case let .insideLength(span, _, _): span.wall.id
        case let .length(id, _), let .opening(id, _, _, _, _, _, _), let .remove(id, _): id
        }
    }

    enum Problem: Error {
        case inside, corner, wall, range, height, overlap, connection, stale, linkedRoom
        case furnitureClearance, panelClearance, unknownClearance
        func message(chinese: Bool) -> String {
            switch self {
            case .inside: chinese ? "净尺寸须大于 0.1 毫米，换算后的中心线长度不能超过 1,000,000 毫米。" : "Enter more than 0.1 mm and keep the centreline within 1,000,000 mm."
            case .furnitureClearance:
                chinese ? "墙会移入或越过家具占地。请调整尺寸、改固定端或先移开家具。"
                        : "The wall would cross a furniture footprint. Change the length or fixed end, or move the furniture first."
            case .panelClearance:
                chinese ? "墙会移入或越过柜板范围。请调整尺寸或改固定端。"
                        : "The wall would cross a cabinet panel. Change the length or fixed end."
            case .unknownClearance:
                chinese ? "无法核实家具或柜板位置，请检查后再改墙。"
                        : "Check furniture and cabinet panel positions before resizing the wall."
            case .corner: chinese ? "门窗会伸入墙角。请增加净尺寸或先调整门窗位置。" : "An opening would extend into a corner. Increase the inside length or move the opening first."
            case .wall: chinese ? "墙长须为 1 至 1,000,000 毫米。" : "Use a length from 1 to 1,000,000 mm."
            case .range: chinese ? "洞口宽度须大于 1 毫米，且起点和末端都要在墙内。" : "The opening must be wider than 1 mm and fit entirely on the wall."
            case .height: chinese ? "底距不能为负，高度至少 1 毫米，顶部不能超过墙高。" : "Use a nonnegative sill and at least 1 mm of height. Keep the top within the wall."
            case .overlap: chinese ? "与已有门窗重叠，请调整位置或尺寸。" : "This overlaps another opening. Change its position or size."
            case .connection: chinese ? "这个长度会破坏墙体连接或房间边界。请调整长度或先处理相连墙体。" : "This would disrupt a joint or room boundary. Adjust the length or edit adjoining walls first."
            case .linkedRoom: chinese ? "这一步会改变资料或家具所属的房间。请先检查并解除相关绑定。" : "This would change the room assigned to records or furniture. Review and unlink affected items first."
            case .stale: chinese ? "对象已变化，请关闭后重新选择。" : "The model changed. Close and reselect."
            }
        }
    }

    static func span(_ wall: CADBuildingElement, offset: Double, width: Double) throws -> ([Double], [Double]) {
        guard offset >= 0, width > 1, offset + width <= wall.lengthMM else { throw Problem.range }
        let dx = (wall.b[0] - wall.a[0]) / wall.lengthMM
        let dy = (wall.b[1] - wall.a[1]) / wall.lengthMM
        func point(_ t: Double) -> [Double] { [wall.a[0] + t * dx, wall.a[1] + t * dy] }
        return (point(offset), point(offset + width))
    }

    func evaluated(in original: CADBuildingDocument, rooms: [FloeBuildingCADRoomBinding]) throws -> CADBuildingDocument {
        guard let wall = original.elements.first(where: { $0.id == wallID && $0.kind == .wall }) else { throw Problem.stale }
        var model = original
        switch self {
        case let .insideLength(span, mm, fixed):
            guard let current = BuildingInsideSpan(wall, in: original, rooms: rooms),
                  current == span else { throw Problem.stale }
            let length = current.centreline(for: mm)
            guard mm.isFinite, mm > 0.1, (1...1_000_000).contains(length) else { throw Problem.inside }
            if abs(mm - current.millimetres) < 1e-8 { return original }
            try Self.resize(&model, wall: wall, to: length, rooms: rooms, fixed: fixed)
            guard let changed = model.elements.first(where: { $0.id == wall.id }),
                  let next = BuildingInsideSpan(changed, in: model, rooms: rooms),
                  next.roomID == current.roomID, next.outline.wallIDs == current.outline.wallIDs,
                  abs(next.millimetres - mm) < 1e-6 else { throw Problem.connection }
            try next.validateOpenings(in: model)
        case let .length(_, mm):
            guard (1...1_000_000).contains(mm) else { throw Problem.wall }
            if abs(mm - wall.lengthMM) < 1e-8 { return original }
            try Self.resize(&model, wall: wall, to: mm, rooms: rooms)
        case let .remove(_, id):
            guard let index = model.elements.firstIndex(where: {
                $0.id == id && $0.hostID == wallID && ($0.kind == .door || $0.kind == .window)
            }) else { throw Problem.stale }
            model.elements.remove(at: index)
        case let .opening(_, id, kind, offset, width, height, sill):
            guard kind == .door || kind == .window else { throw Problem.stale }
            let (a, b) = try Self.span(wall, offset: offset, width: width)
            guard height >= 1, sill >= 0, sill + height <= wall.heightMM else { throw Problem.height }
            for other in model.elements where other.hostID == wallID && other.id != id {
                guard let start = other.offsetMM, let size = other.widthMM else { continue }
                if start < offset + width, offset < start + size,
                   other.baseOffsetMM < sill + height, sill < other.baseOffsetMM + other.heightMM {
                    throw Problem.overlap
                }
            }
            if let id {
                guard let index = model.elements.firstIndex(where: {
                    $0.id == id && $0.hostID == wallID && $0.kind == kind && $0.storeyID == wall.storeyID
                }) else { throw Problem.stale }
                model.elements[index].offsetMM = offset
                model.elements[index].widthMM = width
                model.elements[index].heightMM = height
                model.elements[index].baseOffsetMM = sill
                model.elements[index].a = a
                model.elements[index].b = b
            } else {
                let count = model.elements.lazy.filter { $0.kind == kind }.count
                model.elements.append(.init(storeyID: wall.storeyID, kind: kind,
                    name: (kind == .door ? "Door " : "Window ") + String(count + 1),
                    a: a, b: b, thicknessMM: kind == .door ? 40 : 20, heightMM: height,
                    baseOffsetMM: sill, hostID: wallID, offsetMM: offset, widthMM: width))
            }
        }
        try model.validate()
        return model
    }

    /// Move the perpendicular run at the free end as a unit,
    /// stretching only parallel returns. Never infer a joint from room names.
    private static func resize(_ model: inout CADBuildingDocument, wall: CADBuildingElement,
                               to mm: Double, rooms: [FloeBuildingCADRoomBinding],
                               fixed: InteriorWallEndpoint = .start) throws {
        let walls = model.elements.filter { $0.kind == .wall && $0.storeyID == wall.storeyID }
        let anchor = fixed == .start ? wall.a : wall.b
        let moving = fixed == .start ? wall.b : wall.a
        let ux = (moving[0] - anchor[0]) / wall.lengthMM
        let uy = (moving[1] - anchor[1]) / wall.lengthMM
        let delta = mm - wall.lengthMM
        func shifted(_ p: [Double]) -> [Double] { [p[0] + ux * delta, p[1] + uy * delta] }
        var vertices: Set<[Double]> = [moving]
        var queue = [moving]
        let ends = Dictionary(grouping: walls.flatMap { [($0.a, $0.b), ($0.b, $0.a)] }, by: { $0.0 })
        while let p = queue.popLast() {
            for (_, q) in ends[p] ?? [] {
                let x = q[0] - p[0], y = q[1] - p[1]
                if abs(x * ux + y * uy) < 1e-7 {
                    if vertices.insert(q).inserted { queue.append(q) }
                } else if abs(x * uy - y * ux) > 1e-7 { throw Problem.connection }
            }
        }
        guard !vertices.contains(anchor) else { throw Problem.connection }
        var moved: [UUID: CADBuildingElement] = [:]
        for i in model.elements.indices {
            var item = model.elements[i]
            guard item.kind == .wall, item.storeyID == wall.storeyID else { continue }
            let ma = vertices.contains(item.a), mb = vertices.contains(item.b)
            guard ma || mb else { continue }
            let a = item.a, b = item.b
            if ma { item.a = shifted(a) }
            if mb { item.b = shifted(b) }
            guard item.lengthMM >= 1,
                  (b[0]-a[0]) * (item.b[0]-item.a[0]) + (b[1]-a[1]) * (item.b[1]-item.a[1]) > 0
            else { throw Problem.connection }
            moved[item.id] = item
            model.elements[i] = item
        }
        // Reject implicit tee joints, crossings and newly coincident ends.
        // Common explicit endpoints have moved together above.
        for old in walls {
            guard let next = moved[old.id] else { continue }
            for other in walls where other.id != old.id {
                let peer = moved[other.id] ?? other
                if unsafeJoint(old, other) || unsafeJoint(next, peer) { throw Problem.connection }
                for p in [old.a, old.b] where vertices.contains(p) {
                    let q = shifted(p)
                    if (q == peer.a && p != other.a) || (q == peer.b && p != other.b) { throw Problem.connection }
                }
            }
        }
        for i in model.elements.indices {
            let item = model.elements[i]
            if let host = item.hostID, let parent = moved[host],
               let offset = item.offsetMM, let width = item.widthMM {
                // Offsets are always stored from authored A. When B is fixed,
                // keep openings on parallel walls at their world positions.
                // Translated returns retain their offsets and move as a unit.
                var start = offset
                if fixed == .end, let old = walls.first(where: { $0.id == host }),
                   vertices.contains(old.a), !vertices.contains(old.b) {
                    start += parent.lengthMM - old.lengthMM
                }
                let (a, b) = try span(parent, offset: start, width: width)
                model.elements[i].offsetMM = start
                model.elements[i].a = a
                model.elements[i].b = b
            } else if item.kind == .space, let binding = rooms.first(where: { $0.roomID == item.id }),
                      binding.wallIDs.contains(where: { moved[$0] != nil }) {
                // The native room rectangle is measured at the inside faces.
                guard abs(ux) < 1e-8 || abs(uy) < 1e-8 else { throw Problem.connection }
                let axis = abs(ux) > abs(uy) ? 0 : 1
                for edge in walls where binding.wallIDs.contains(edge.id) && vertices.contains(edge.a) && vertices.contains(edge.b) {
                    let distance = edge.a[axis]
                    let half = edge.thicknessMM / 2
                    let change = axis == 0 ? delta * ux : delta * uy
                    if abs(item.a[axis] - distance - half) < 1e-6 { model.elements[i].a[axis] += change }
                    else if abs(item.b[axis] - distance + half) < 1e-6 { model.elements[i].b[axis] += change }
                    else { throw Problem.connection }
                }
                guard model.elements[i].b[axis] > model.elements[i].a[axis] else { throw Problem.connection }
            }
        }
    }

    private static func unsafeJoint(_ u: CADBuildingElement, _ v: CADBuildingElement) -> Bool {
        func side(_ line: CADBuildingElement, _ p: [Double]) -> Int {
            let d = ((line.b[0]-line.a[0]) * (p[1]-line.a[1]) - (line.b[1]-line.a[1]) * (p[0]-line.a[0])) / line.lengthMM
            return abs(d) < 1e-6 ? 0 : (d > 0 ? 1 : -1)
        }
        func interior(_ p: [Double], _ line: CADBuildingElement) -> Bool {
            guard p != line.a, p != line.b, side(line, p) == 0 else { return false }
            return (p[0]-line.a[0]) * (p[0]-line.b[0]) + (p[1]-line.a[1]) * (p[1]-line.b[1]) < 0
        }
        return interior(u.a, v) || interior(u.b, v) || interior(v.a, u) || interior(v.b, u)
            || (side(u, v.a) * side(u, v.b) < 0 && side(v, u.a) * side(v, u.b) < 0)
    }
}
#endif
