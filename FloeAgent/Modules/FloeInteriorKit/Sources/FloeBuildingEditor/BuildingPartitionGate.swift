// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import FloeCAD

enum BuildingPartitionGate {
    enum Issue: Error, Equatable {
        case cross, reveal
        func message(_ zh: Bool) -> String {
            switch self {
            case .cross:
                zh ? "新墙会穿过已有墙。请在交点结束这一段，再从交点继续画。" :
                     "The new wall crosses an existing wall. End this segment at the intersection and continue from there."
            case .reveal:
                zh ? "墙角会挡住门窗，请先移开门窗或调整墙端。" :
                     "The joint would block an opening. Move the opening or adjust the wall end."
            }
        }
    }

    static func validate(_ new: CADBuildingElement, against elements: [CADBuildingElement]) throws {
        let walls = elements.filter { $0.kind == .wall && $0.storeyID == new.storeyID && $0.id != new.id }
        func side(_ line: CADBuildingElement, _ p: [Double]) -> Int {
            let d = ((line.b[0]-line.a[0]) * (p[1]-line.a[1]) - (line.b[1]-line.a[1]) * (p[0]-line.a[0])) / line.lengthMM
            return abs(d) < 1e-6 ? 0 : d > 0 ? 1 : -1
        }
        for wall in walls {
            guard max(wall.baseOffsetMM, new.baseOffsetMM) <
                    min(wall.baseOffsetMM + wall.heightMM, new.baseOffsetMM + new.heightMM) else { continue }
            if side(wall,new.a) * side(wall,new.b) < 0 && side(new,wall.a) * side(new,wall.b) < 0 {
                throw Issue.cross
            }
            guard let i = BuildingRoomTopology.axis(wall), BuildingRoomTopology.axis(new) == 1-i else { continue }
            let j = 1-i, p = new.a[i], y = wall.a[j]
            guard min(wall.a[i],wall.b[i]) <= p, p <= max(wall.a[i],wall.b[i]),
                  min(new.a[j],new.b[j]) <= y, y <= max(new.a[j],new.b[j]) else { continue }
            for (owner, position, radius, axis) in [(wall,p,new.thicknessMM/2,i),(new,y,wall.thicknessMM/2,j)] {
                let distance = abs(owner.a[axis] - position)
                for hole in elements where hole.hostID == owner.id {
                    guard let x = hole.offsetMM, let w = hole.widthMM,
                          !BuildingRoomTopology.intersects(x,x+w,distance-radius,distance+radius) else {
                        throw Issue.reveal
                    }
                }
            }
        }
    }
}
#endif
