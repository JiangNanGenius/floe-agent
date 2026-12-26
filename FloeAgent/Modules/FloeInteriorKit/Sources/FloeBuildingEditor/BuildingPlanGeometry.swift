// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import FloeCAD
import FloeBuildingCAD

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
            guard walls.allSatisfy({ $0.storeyID == room.storeyID }),
                  let outline = Self(storeyID: room.storeyID, floor: walls),
                  space.a.count == 2, space.b.count == 2,
                  (0..<2).allSatisfy({ abs(space.a[$0] - outline.minimum[$0]) < 1e-6 &&
                                     abs(space.b[$0] - outline.maximum[$0]) < 1e-6 }),
                  seen.insert(space.id).inserted else { return nil }
            return outline
        }
    }

    var sizeText: String {
        func mm(_ value: Double) -> String {
            value.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
        }
        return "\(mm(maximum[0] - minimum[0])) × \(mm(maximum[1] - minimum[1])) mm"
    }

    private init?(storeyID: UUID, floor: [CADBuildingElement]) {
        let walls = floor.filter { $0.kind == .wall }
        guard walls.count == 4, let first = walls.first, walls.allSatisfy({
            $0.a.count == 2 && $0.b.count == 2 && $0.baseOffsetMM == 0 &&
            $0.thicknessMM == first.thicknessMM && $0.heightMM == first.heightMM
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
        height = first.heightMM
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

/// Edits are evaluated on a value copy for the inspector and again behind the
/// live session's revision fence. No second drawing or persistent object IDs.
enum BuildingPlanEdit {
    case length(UUID, Double)
    case opening(UUID, id: UUID?, kind: CADBuildingElement.Kind, offset: Double,
                 width: Double, height: Double, sill: Double)
    case remove(UUID, id: UUID)

    var wallID: UUID {
        switch self {
        case let .length(id, _), let .opening(id, _, _, _, _, _, _), let .remove(id, _): id
        }
    }

    enum Problem: Error {
        case wall, range, height, overlap, connection, stale, linkedRoom
        func message(chinese: Bool) -> String {
            switch self {
            case .wall: chinese ? "墙长须为 1 至 1,000,000 毫米。" : "Use a length from 1 to 1,000,000 mm."
            case .range: chinese ? "洞口宽度须大于 1 毫米，且起点和末端都要在墙内。" : "The opening must be wider than 1 mm and fit entirely on the wall."
            case .height: chinese ? "底距不能为负，高度至少 1 毫米，顶部不能超过墙高。" : "Use a nonnegative sill and at least 1 mm of height. Keep the top within the wall."
            case .overlap: chinese ? "与已有门窗重叠，请调整位置或尺寸。" : "This overlaps another opening. Change its position or size."
            case .connection: chinese ? "这个长度会破坏墙体连接或房间边界。请调整长度或先处理相连墙体。" : "This would disrupt a joint or room boundary. Adjust the length or edit adjoining walls first."
            case .linkedRoom: chinese ? "房间仍关联资料或家具，请先解除关联再撤销建房。" : "This room still has linked records or furniture. Unlink them before undoing room creation."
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

    /// Keep A fixed. At B move the connected perpendicular run as a unit,
    /// stretching only parallel returns. Never infer a joint from room names.
    private static func resize(_ model: inout CADBuildingDocument, wall: CADBuildingElement,
                               to mm: Double, rooms: [FloeBuildingCADRoomBinding]) throws {
        let walls = model.elements.filter { $0.kind == .wall && $0.storeyID == wall.storeyID }
        let ux = (wall.b[0] - wall.a[0]) / wall.lengthMM
        let uy = (wall.b[1] - wall.a[1]) / wall.lengthMM
        let delta = mm - wall.lengthMM
        func shifted(_ p: [Double]) -> [Double] { [p[0] + ux * delta, p[1] + uy * delta] }
        var vertices: Set<[Double]> = [wall.b]
        var queue = [wall.b]
        let ends = Dictionary(grouping: walls.flatMap { [($0.a, $0.b), ($0.b, $0.a)] }, by: { $0.0 })
        while let p = queue.popLast() {
            for (_, q) in ends[p] ?? [] {
                let x = q[0] - p[0], y = q[1] - p[1]
                if abs(x * ux + y * uy) < 1e-7 {
                    if vertices.insert(q).inserted { queue.append(q) }
                } else if abs(x * uy - y * ux) > 1e-7 { throw Problem.connection }
            }
        }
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
                let (a, b) = try span(parent, offset: offset, width: width)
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
