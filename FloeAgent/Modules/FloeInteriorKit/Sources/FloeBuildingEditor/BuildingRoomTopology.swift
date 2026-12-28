// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import FloeCAD
import FloeBuildingCAD

/// A recorded space owns the clear rectangle. A wall may support a subspan
/// on either face and can therefore occur in more than one binding.
enum BuildingRoomTopology {
    typealias Element = CADBuildingElement
    typealias Link = FloeBuildingCADRoomBinding
    enum Issue: Error, Equatable {
        case height, opening, boundary, contents, duplicate
        case openingClearance(Double)
        case lowDivider, furnitureAssignment, recordLink, assignmentAndLink
        case partitionFurniture, partitionPanel, reducedClearance, unknownBounds
        private static func clearanceMessage(_ mm: Double, _ zh: Bool) -> String {
            let value = mm.rounded() == mm ? String(format: "%.0f", mm) : String(mm)
            return zh
                ? "底距与洞口高度之和超过房间净高（\(value) mm）。请减小底距或洞口高度。共墙须满足两侧净高。"
                : "The sill plus opening height exceeds the room’s clear height (\(value) mm). Lower the sill or reduce the height. On shared walls, check both rooms."
        }

        func message(_ zh: Bool) -> String {
            switch self {
            case .openingClearance(let mm): Self.clearanceMessage(mm, zh)
            case .height: zh ? "房间高度不能超过层高，吊顶下吊后须留出净高。" : "Keep the room within the storey height and leave clearance below the ceiling."
            case .opening: zh ? "顶面或隔墙会碰到门窗，请先调整门窗。" : "The ceiling or partition would cut an opening. Adjust the opening first."
            case .boundary: zh ? "请将隔墙两端吸附到相对的墙上，并留出房间净宽。" : "Snap the partition to opposite walls and leave clear space on both sides."
            case .contents: zh ? "家具超过房间净高，请调整位置或高度。" : "The item exceeds the clear height. Adjust its location or height."
            case .lowDivider: zh ? "隔墙太矮。请把墙高设为至少与房间高度相同，再画隔墙。" : "The partition is too low. Set its height to at least the room height and draw it again."
            case .furnitureAssignment: zh ? "有家具归属此房间，暂不能分房。移动家具不会改变归属，请先保留原布局。" : "Furniture is assigned to this room. Moving it will not remove the assignment. Keep the room intact for now."
            case .recordLink: zh ? "此房间已关联资料。可先另存建筑工程副本，在副本的“关联房间资料”中解除关联后再试。" : "This room has a linked record. Save a building project copy, then use Link room records to unlink it in the copy and try again."
            case .assignmentAndLink: zh ? "此房间同时关联了资料和家具，暂不能分房。解除资料关联不会改变家具归属。" : "This room has a linked record and assigned furniture. Unlinking the record will not remove the furniture assignment or allow the split."
            case .partitionFurniture: zh ? "隔墙会碰到家具。请调整隔墙位置，或先将未绑定房间的家具移开。" : "The partition would hit furniture. Adjust the partition or move any unassigned furniture out of its way."
            case .partitionPanel: zh ? "隔墙会碰到柜板，请调整隔墙位置。" : "The partition would hit a cabinet panel. Adjust its position."
            case .reducedClearance: zh ? "净高降低后会碰到家具或柜板。请提高房间高度或减少吊顶下吊。" : "The lowered ceiling would hit furniture or a cabinet panel. Increase the room height or reduce the ceiling drop."
            case .unknownBounds: zh ? "无法核对家具或柜板的范围，未应用修改。请先检查模型。" : "The furniture or cabinet bounds could not be verified. Check the model. No changes were applied."
            case .duplicate: zh ? "这里已有墙，请沿用原墙。" : "Reuse the existing wall here."
            }
        }
    }

    /// Records are bound outside CAD history. Protect both the room that
    /// disappears and a retained ID whose shell changes on a split or merge.
    /// Do not infer topology from the presence of a floor finish.
    static func preservesOwnership(from current: [Link], to next: [Link],
                                   records: [UUID], furniture: [UUID?]) -> Bool {
        let bound = Set(records).union(furniture.compactMap { $0 })
        if bound.isEmpty { return true }
        var owners: [UUID: Link] = [:]
        for room in current where bound.contains(room.roomID) {
            guard owners.updateValue(room, forKey: room.roomID) == nil else { return false }
        }
        for room in next where bound.contains(room.roomID) {
            guard let previous = owners.removeValue(forKey: room.roomID),
                  previous.storeyID == room.storeyID,
                  previous.wallIDs.count == room.wallIDs.count,
                  Set(previous.wallIDs) == Set(room.wallIDs) else { return false }
        }
        return owners.isEmpty
    }

    static func axis(_ wall: Element) -> Int? {
        if wall.a[1] == wall.b[1] { return 0 }
        if wall.a[0] == wall.b[0] { return 1 }
        return nil
    }

    static func intersects(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Bool {
        min(max(a,b),max(c,d)) - max(min(a,b),min(c,d)) > 1e-6
    }

    /// bottom, right, top, left; preserve authored directions.
    static func link(_ space: Element, in elements: [Element]) throws -> Link {
        let walls = elements.filter { $0.kind == .wall && $0.storeyID == space.storeyID && $0.baseOffsetMM == 0 }
        var ids = [UUID](), openings = [UUID]()
        for side in 0..<4 {
            let k = side % 2, j = 1-k, low = side == 0 || side == 3
            let edge = low ? space.a[j] : space.b[j]
            let matches = walls.filter { wall in
                let face = wall.a[j] + (low ? 0.5 : -0.5) * wall.thicknessMM
                return axis(wall) == k && abs(face-edge) < 1e-6 &&
                    min(wall.a[k],wall.b[k]) <= space.a[k] && max(wall.a[k],wall.b[k]) >= space.b[k]
            }
            guard matches.count == 1, let wall = matches.first else { throw Issue.boundary }
            ids.append(wall.id)
            for door in elements where door.hostID == wall.id {
                guard let offset = door.offsetMM, let width = door.widthMM else { throw Issue.opening }
                let sign: Double = wall.b[k] > wall.a[k] ? 1 : -1
                let a = wall.a[k] + sign * offset, b = a + sign * width
                if intersects(a,b,space.a[k],space.b[k]) {
                    guard min(a,b) >= space.a[k]-1e-6, max(a,b) <= space.b[k]+1e-6 else { throw Issue.opening }
                    openings.append(door.id)
                }
            }
        }
        return Link(roomID: space.id, name: space.name, storeyID: space.storeyID,
                    wallIDs: ids, openingIDs: openings)
    }

    /// An equal numeric height is still a fixed height. Only an explicit choice
    /// to link it or to add a drop needs the extended on-disk representation.
    static func hasHeightOptions(_ elements: [Element]) -> Bool {
        elements.contains { $0.followsStoreyHeight != nil || $0.ceilingDropMM != nil }
    }

    static func needsHeightUpgrade(_ elements: [Element], height: Double?, drop: Double) -> Bool {
        (height == nil || drop > 0) && !hasHeightOptions(elements)
    }

    enum UpgradeIssue: Error { case confirmation, backup }

    static func setHeight(_ id: UUID, height: Double?, drop: Double,
                          level: CADBuildingStorey, elements: inout [Element], rooms: [Link]) throws {
        guard let index = elements.firstIndex(where: { $0.id == id && $0.kind == .space && $0.storeyID == level.id }),
              let previous = rooms.first(where: { $0.roomID == id }) else { throw Issue.boundary }
        var room = elements[index]
        let binding = try link(room, in: elements)
        guard Set(previous.wallIDs) == Set(binding.wallIDs) else { throw Issue.boundary }
        let h = height ?? level.heightMM
        guard h.isFinite, h <= level.heightMM, drop.isFinite, drop >= 0, h - drop >= 1 else { throw Issue.height }
        room.heightMM = h
        room.followsStoreyHeight = height == nil ? true : nil
        room.ceilingDropMM = drop == 0 ? nil : drop
        for opening in elements where binding.openingIDs.contains(opening.id) {
            guard opening.baseOffsetMM + opening.heightMM <= h-drop else { throw Issue.opening }
        }
        elements[index] = room
        // A room top can be lowered independently. Never shorten a structural
        // wall or its neighbour. Raise a low return only when enclosing a room.
        for i in elements.indices where binding.wallIDs.contains(elements[i].id) {
            elements[i].heightMM = max(elements[i].heightMM, h)
        }
    }

    /// Input is the newly drawn wall, already appended to this transaction.
    /// A complete orthogonal divider creates one new space and retains the
    /// original identity on the low-coordinate side. Never clone a host wall.
    static func split(_ wall: Element, elements: inout [Element], rooms: inout [Link],
                      floors: inout [String:String], name: String,
                      furnitureRooms: Set<UUID>, recordRooms: Set<UUID>) throws -> UUID? {
        guard let k = axis(wall), wall.baseOffsetMM == 0 else { return nil }
        let j = 1-k, x = wall.a[j], r = wall.thicknessMM / 2
        let low = min(wall.a[k],wall.b[k]), high = max(wall.a[k],wall.b[k])
        let same = elements.filter { $0.storeyID == wall.storeyID && $0.id != wall.id && $0.baseOffsetMM == 0 }
        for old in same where old.kind == .wall && axis(old) == k {
            if abs(old.a[j]-x) < 1e-6 && intersects(low,high,old.a[k],old.b[k]) { throw Issue.duplicate }
        }
        for index in elements.indices {
            var first = elements[index]
            guard first.kind == .space, first.storeyID == wall.storeyID,
                  let old = rooms.firstIndex(where: { $0.roomID == first.id }),
                  x > first.a[j], x < first.b[j], low <= first.a[k], high >= first.b[k] else { continue }
            let before = try link(first, in: same)
            guard Set(before.wallIDs) == Set(rooms[old].wallIDs) else { throw Issue.boundary }
            let ends = same.filter { before.wallIDs.contains($0.id) && axis($0) == j }
            guard ends.count == 2, ends.contains(where: { $0.a[k] == low }),
                  ends.contains(where: { $0.a[k] == high }),
                  x-r > first.a[j]+1, x+r < first.b[j]-1 else { throw Issue.boundary }
            // The blocked set remains the union of the same two sources.
            switch (furnitureRooms.contains(first.id), recordRooms.contains(first.id)) {
            case (true, true): throw Issue.assignmentAndLink
            case (true, false): throw Issue.furnitureAssignment
            case (false, true): throw Issue.recordLink
            case (false, false): break
            }
            for opening in same where ends.contains(where: { $0.id == opening.hostID }) {
                guard let host = ends.first(where: { $0.id == opening.hostID }),
                      let offset = opening.offsetMM, let width = opening.widthMM else { throw Issue.opening }
                let s: Double = host.b[j] > host.a[j] ? 1 : -1
                let a = host.a[j] + s * offset
                if intersects(a,a+s*width,x-r,x+r) { throw Issue.opening }
            }
            guard wall.heightMM >= first.heightMM else { throw Issue.lowDivider }
            var second = first
            second.id = UUID()
            second.name = name
            first.b[j] = x-r
            second.a[j] = x+r
            let l = try link(first, in: elements), h = try link(second, in: elements)
            elements[index] = first
            elements.append(second)
            rooms[old] = l
            rooms.append(h)
            floors[second.id.uuidString] = floors[first.id.uuidString]
            return second.id
        }
        return nil
    }
}

extension BuildingRoomTopology {
    /// Search from the just-closed edge only. A continuous wall across a tee
    /// may bound several rectangles. Do not fill voids on load or infer rooms
    /// across missing corners or through another partition.
    static func enclosure(ending wall: Element, in elements: [Element], name: String) throws -> (Element, Link)? {
        guard let k = axis(wall), wall.baseOffsetMM == 0 else { return nil }
        let j = 1-k
        let walls = elements.filter { $0.kind == .wall && $0.storeyID == wall.storeyID && $0.baseOffsetMM == 0 }
        func spans(_ w: Element, _ i: Int, _ p: Double) -> Bool {
            min(w.a[i],w.b[i]) <= p && p <= max(w.a[i],w.b[i])
        }
        let low = min(wall.a[k],wall.b[k]), high = max(wall.a[k],wall.b[k])
        let y = wall.a[j]
        let returns = walls.filter { axis($0) == j && spans($0,j,y) }
        let starts = returns.filter { $0.a[k] == low }, ends = returns.filter { $0.a[k] == high }
        guard starts.count == 1, ends.count == 1 else { return nil }
        let first = starts[0], last = ends[0]
        var found: (Element, Link)?
        for opposite in walls where axis(opposite) == k && opposite.a[j] != y &&
            spans(opposite,k,low) && spans(opposite,k,high) {
            let z = opposite.a[j]
            guard spans(first,j,z), spans(last,j,z) else { continue }
            var a = wall.a, b = wall.b
            a[k] = low + first.thicknessMM/2
            b[k] = high - last.thicknessMM/2
            a[j] = min(y,z) + (y < z ? wall : opposite).thicknessMM/2
            b[j] = max(y,z) - (y < z ? opposite : wall).thicknessMM/2
            guard a[0]+1 < b[0], a[1]+1 < b[1] else { continue }
            let sides = [first, last, wall, opposite]
            let ids = Set(sides.map(\.id))
            guard !walls.contains(where: { other in
                guard !ids.contains(other.id) else { return false }
                let t = other.thicknessMM/2
                return (0...1).allSatisfy { d in
                    let r = axis(other) == d ? 0 : t
                    return intersects(a[d], b[d], min(other.a[d],other.b[d])-r, max(other.a[d],other.b[d])+r)
                }
            }), !elements.contains(where: { other in
                [.space,.slab].contains(other.kind) && other.storeyID == wall.storeyID &&
                    (0...1).allSatisfy { intersects(a[$0], b[$0], other.a[$0], other.b[$0]) }
            }) else { continue }
            guard found == nil else { return nil }
            let space = Element(storeyID: wall.storeyID, kind: .space, name: name,
                                a: a, b: b, thicknessMM: wall.thicknessMM,
                                heightMM: sides.map(\.heightMM).min()!)
            let binding = try link(space, in: elements)
            found = (space, binding)
        }
        return found
    }

    static func overhead(_ space: Element, floor: CADBuildingStorey) -> BuildingRoomClearance.Part {
        let a = space.a, b = space.b
        let bottom = floor.elevationMM + space.baseOffsetMM + space.clearHeight(on: floor)
        return .init([.init(a[0],a[1]), .init(b[0],a[1]), .init(b[0],b[1]), .init(a[0],b[1])],
                     bottom, max(bottom+1, floor.elevationMM + floor.heightMM))
    }
}
#endif
