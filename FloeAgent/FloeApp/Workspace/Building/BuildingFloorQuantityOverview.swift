// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Pure value model for building floor/component changes and quantity takeoff.
/// The UIKit bridge binds these values to the mounted project's native CAD
/// document and Records snapshot; no path or host grant is represented here.
nonisolated enum BuildingFloorQuantityError: Error, LocalizedError, Equatable {
    case stale(expected: Int, actual: Int)
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .stale:
            return BuildingQuantityText.t("建筑模型已被其他操作修改，请刷新后重试。", "The building model changed in another operation. Refresh and retry.")
        case .invalid(let message): return message
        }
    }
}

nonisolated enum BuildingQuantityText {
    static func t(_ zh: String, _ en: String) -> String {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
    }
}

nonisolated struct BuildingFloorSpec: Codable, Sendable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var elevationMM: Double
    var heightMM: Double

    init(id: UUID = UUID(), name: String, elevationMM: Double = 0, heightMM: Double = 3000) {
        self.id = id; self.name = name; self.elevationMM = elevationMM; self.heightMM = heightMM
    }
}

nonisolated struct BuildingComponentSpec: Codable, Sendable, Equatable, Identifiable {
    static let supportedKinds: Set<String> = ["wall", "slab", "roof", "stair", "column", "beam", "door", "window", "space", "pipe", "duct"]

    var id: UUID
    var storeyID: UUID
    var kind: String
    var name: String
    var a: [Double]
    var b: [Double]
    var thicknessMM: Double
    var heightMM: Double
    var baseOffsetMM: Double
    var hostID: UUID?
    var offsetMM: Double?
    var widthMM: Double?
    var stepCount: Int?

    init(id: UUID = UUID(), storeyID: UUID, kind: String, name: String, a: [Double], b: [Double],
         thicknessMM: Double = 200, heightMM: Double = 3000, baseOffsetMM: Double = 0,
         hostID: UUID? = nil, offsetMM: Double? = nil, widthMM: Double? = nil, stepCount: Int? = nil) {
        self.id = id; self.storeyID = storeyID; self.kind = kind; self.name = name
        self.a = a; self.b = b; self.thicknessMM = thicknessMM; self.heightMM = heightMM
        self.baseOffsetMM = baseOffsetMM; self.hostID = hostID; self.offsetMM = offsetMM
        self.widthMM = widthMM; self.stepCount = stepCount
    }

    var lengthMM: Double {
        guard a.count == 2, b.count == 2 else { return .nan }
        return hypot(b[0] - a[0], b[1] - a[1])
    }
    var areaM2: Double {
        guard a.count == 2, b.count == 2 else { return .nan }
        return abs((b[0] - a[0]) * (b[1] - a[1])) / 1_000_000
    }
}

nonisolated struct BuildingModelSnapshot: Codable, Sendable, Equatable {
    var name: String
    var storeys: [BuildingFloorSpec]
    var elements: [BuildingComponentSpec]

    func validated() throws -> BuildingModelSnapshot {
        func validText(_ value: String) -> Bool {
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 1024
        }
        guard validText(name), (1...128).contains(storeys.count), elements.count <= 1000,
              Set(storeys.map(\.id)).count == storeys.count,
              Set(elements.map(\.id)).count == elements.count else {
            throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("建筑楼层或构件记录无效。", "The building floors or components are invalid."))
        }
        let floorIDs = Set(storeys.map(\.id))
        for floor in storeys {
            guard validText(floor.name), floor.elevationMM.isFinite, abs(floor.elevationMM) <= 10_000_000,
                  floor.heightMM.isFinite, (100...100_000).contains(floor.heightMM) else {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("请填写有效的楼层名称、标高和 100–100000 mm 层高。", "Use a valid floor name, elevation and 100–100000 mm height."))
            }
        }
        for element in elements {
            guard BuildingComponentSpec.supportedKinds.contains(element.kind), floorIDs.contains(element.storeyID), validText(element.name),
                  element.a.count == 2, element.b.count == 2,
                  (element.a + element.b).allSatisfy({ $0.isFinite && abs($0) <= 10_000_000 }),
                  element.lengthMM.isFinite, element.lengthMM > 0.1, element.lengthMM <= 1_000_000,
                  element.thicknessMM.isFinite, (1...100_000).contains(element.thicknessMM),
                  element.heightMM.isFinite, (1...100_000).contains(element.heightMM),
                  element.baseOffsetMM.isFinite, abs(element.baseOffsetMM) <= 100_000 else {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("构件坐标或尺寸无效（毫米）。", "Component coordinates or dimensions (mm) are invalid."))
            }
            if ["slab", "roof", "space"].contains(element.kind) {
                guard abs(element.b[0] - element.a[0]) > 0.1, abs(element.b[1] - element.a[1]) > 0.1 else {
                    throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("楼板、屋面或房间需要两个对角点。", "A slab, roof or space needs two opposite corners."))
                }
            }
            if element.kind == "stair", !(2...64).contains(element.stepCount ?? 12) {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("楼梯步数需在 2 到 64 之间。", "Stair steps must be between 2 and 64."))
            }
            if ["door", "window"].contains(element.kind) {
                guard let hostID = element.hostID,
                      let wall = elements.first(where: { $0.id == hostID && $0.kind == "wall" }),
                      wall.storeyID == element.storeyID,
                      let offset = element.offsetMM, offset.isFinite, offset >= 0,
                      let width = element.widthMM, width.isFinite, width > 1,
                      offset + width <= wall.lengthMM,
                      element.baseOffsetMM >= 0, element.baseOffsetMM + element.heightMM <= wall.heightMM else {
                    throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("门窗必须位于同层墙体内，且不超出墙长或墙高。", "Place each door or window inside a wall on the same floor within its length and height."))
                }
            } else if element.hostID != nil || element.offsetMM != nil || element.widthMM != nil {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("只有门窗可以关联墙体洞口。", "Only doors and windows may reference a wall opening."))
            }
        }
        return self
    }
}

nonisolated enum BuildingModelEdit: Sendable, Equatable {
    case addFloor(name: String, elevationMM: Double?, heightMM: Double)
    case updateFloor(id: UUID, name: String?, elevationMM: Double?, heightMM: Double?)
    case deleteFloor(id: UUID, moveElementsTo: UUID?)
    case addComponent(BuildingComponentSpec)
    case updateComponent(id: UUID, name: String?, storeyID: UUID?, a: [Double]?, b: [Double]?,
                         thicknessMM: Double?, heightMM: Double?, baseOffsetMM: Double?, stepCount: Int?)
    case deleteComponent(id: UUID)

    @discardableResult
    func apply(to model: inout BuildingModelSnapshot) throws -> UUID? {
        switch self {
        case .addFloor(let name, let elevation, let height):
            guard model.storeys.count < 128 else {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("楼层数量已达上限。", "The floor limit has been reached."))
            }
            let top = model.storeys.map { $0.elevationMM + $0.heightMM }.max() ?? 0
            let floor = BuildingFloorSpec(name: name, elevationMM: elevation ?? top, heightMM: height)
            model.storeys.append(floor)
            _ = try model.validated()
            return floor.id
        case .updateFloor(let id, let name, let elevation, let height):
            guard let index = model.storeys.firstIndex(where: { $0.id == id }) else {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("楼层不存在。", "The floor no longer exists."))
            }
            if let name { model.storeys[index].name = name }
            if let elevation { model.storeys[index].elevationMM = elevation }
            if let height {
                let old = model.storeys[index].heightMM
                model.storeys[index].heightMM = height
                // Hosted openings must still fit inside their wall after a floor height change.
                for index in model.elements.indices where model.elements[index].storeyID == id
                    && ["wall", "column"].contains(model.elements[index].kind)
                    && model.elements[index].heightMM == old {
                    model.elements[index].heightMM = height
                }
            }
            _ = try model.validated()
            return id
        case .deleteFloor(let id, let moveElementsTo):
            guard model.storeys.count > 1 else {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("至少保留一个楼层。", "Keep at least one floor."))
            }
            guard model.storeys.contains(where: { $0.id == id }) else {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("楼层不存在。", "The floor no longer exists."))
            }
            let occupants = model.elements.filter { $0.storeyID == id }
            if !occupants.isEmpty {
                guard let destination = moveElementsTo, destination != id,
                      model.storeys.contains(where: { $0.id == destination }) else {
                    throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("楼层内仍有构件，请选择迁入楼层或先清空构件。", "This floor still has components. Choose a destination floor or remove them first."))
                }
                for index in model.elements.indices where model.elements[index].storeyID == id {
                    model.elements[index].storeyID = destination
                }
            }
            model.storeys.removeAll { $0.id == id }
            _ = try model.validated()
            return id
        case .addComponent(let component):
            guard model.elements.count < 1000 else {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("构件数量已达上限。", "The component limit has been reached."))
            }
            model.elements.append(component)
            _ = try model.validated()
            return component.id
        case .updateComponent(let id, let name, let storeyID, let a, let b, let thickness, let height, let baseOffset, let steps):
            guard let index = model.elements.firstIndex(where: { $0.id == id }) else {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("构件不存在。", "The component no longer exists."))
            }
            if let name { model.elements[index].name = name }
            if let storeyID {
                guard !["door", "window"].contains(model.elements[index].kind) else {
                    throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("门窗随所在墙体楼层，请先移动墙体。", "Doors and windows follow their host wall's floor."))
                }
                model.elements[index].storeyID = storeyID
            }
            if let a { model.elements[index].a = a }
            if let b { model.elements[index].b = b }
            if let thickness { model.elements[index].thicknessMM = thickness }
            if let height { model.elements[index].heightMM = height }
            if let baseOffset { model.elements[index].baseOffsetMM = baseOffset }
            if let steps { model.elements[index].stepCount = steps }
            _ = try model.validated()
            return id
        case .deleteComponent(let id):
            guard model.elements.contains(where: { $0.id == id }) else {
                throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("构件不存在。", "The component no longer exists."))
            }
            model.elements.removeAll { $0.id == id || $0.hostID == id }
            _ = try model.validated()
            return id
        }
    }
}

nonisolated struct BuildingFloorQuantity: Codable, Sendable, Equatable, Identifiable {
    var id: UUID { storeyID }
    let storeyID: UUID
    let name: String
    let elevationMM: Double
    let heightMM: Double
    let countsByKind: [String: Int]
    let wallLengthM: Double
    let wallGrossAreaM2: Double
    let openingAreaM2: Double
    let wallNetAreaM2: Double
    let slabAreaM2: Double
    let spaceAreaM2: Double
    let structureVolumeM3: Double
}

nonisolated struct BuildingBOMQuantity: Codable, Sendable, Equatable {
    var totalsByKind: [String: Double]
    var countedItemCount: Int
    var uncountedItemCount: Int
    var byRole: [String: Double]
    var draftsNeedingReview: Int
    var blockedDrafts: Int

    static let empty = BuildingBOMQuantity(totalsByKind: [:], countedItemCount: 0, uncountedItemCount: 0,
                                           byRole: [:], draftsNeedingReview: 0, blockedDrafts: 0)
}

nonisolated struct BuildingQuantityOverview: Codable, Sendable, Equatable {
    let projectName: String
    let floors: [BuildingFloorQuantity]
    let totalsByKind: [String: Int]
    let totalWallLengthM: Double
    let totalWallNetAreaM2: Double
    let totalSlabAreaM2: Double
    let totalStructureVolumeM3: Double
    let bom: BuildingBOMQuantity

    // Derive from the unrounded floor measurements, including in older saved overviews.
    var totalOpeningAreaM2: Double { floors.reduce(0) { $0 + $1.openingAreaM2 } }
    var totalSpaceAreaM2: Double { floors.reduce(0) { $0 + $1.spaceAreaM2 } }

    func csv() -> String {
        func cell(_ value: String) -> String {
            value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r")
                ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
        }
        func text(_ value: String) -> String {
            // Escape formula-like labels, never negative elevations or other numeric cells.
            guard let first = value.trimmingCharacters(in: .whitespacesAndNewlines).first,
                  "=+-@".contains(first) else { return value }
            return "'" + value
        }
        func number(_ value: Double) -> String {
            value.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.fractionLength(0...3)))
        }
        let zh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        var rows = [[zh ? "楼层" : "Floor", zh ? "标高(mm)" : "Elevation (mm)", zh ? "层高(mm)" : "Height (mm)",
                     zh ? "墙体长度(m)" : "Wall length (m)", zh ? "墙体净面积(m²)" : "Net wall area (m²)",
                     zh ? "洞口面积(m²)" : "Opening area (m²)", zh ? "楼板面积(m²)" : "Slab area (m²)",
                     zh ? "房间面积(m²)" : "Space area (m²)", zh ? "结构体积(m³)" : "Structure volume (m³)",
                     zh ? "构件明细" : "Component counts"].map(cell).joined(separator: ",")]
        for floor in floors {
            let counts = floor.countsByKind.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: "; ")
            rows.append([text(floor.name), number(floor.elevationMM), number(floor.heightMM), number(floor.wallLengthM),
                         number(floor.wallNetAreaM2), number(floor.openingAreaM2), number(floor.slabAreaM2),
                         number(floor.spaceAreaM2), number(floor.structureVolumeM3), text(counts)].map(cell).joined(separator: ","))
        }
        rows.append([zh ? "合计" : "Total", "", "", number(totalWallLengthM), number(totalWallNetAreaM2),
                     number(totalOpeningAreaM2), number(totalSlabAreaM2), number(totalSpaceAreaM2), number(totalStructureVolumeM3),
                     text(totalsByKind.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: "; "))].map(cell).joined(separator: ","))
        rows.append("")
        rows.append([zh ? "清单计量类型" : "BOM quantity kind", zh ? "数量" : "Quantity"].map(cell).joined(separator: ","))
        for (kind, value) in bom.totalsByKind.sorted(by: { $0.key < $1.key }) {
            rows.append([text(kind), number(value)].map(cell).joined(separator: ","))
        }
        rows.append([zh ? "已计数条目" : "Counted BOM items", "\(bom.countedItemCount)"].map(cell).joined(separator: ","))
        rows.append([zh ? "未计数条目" : "Uncounted BOM items", "\(bom.uncountedItemCount)"].map(cell).joined(separator: ","))
        rows.append([zh ? "待审核草稿" : "Drafts needing review", "\(bom.draftsNeedingReview)"].map(cell).joined(separator: ","))
        return "\u{FEFF}" + rows.joined(separator: "\r\n") + "\r\n"
    }
}

nonisolated enum BuildingQuantityEngine {
    static func overview(model: BuildingModelSnapshot, bom: BuildingBOMQuantity) -> BuildingQuantityOverview {
        let openings = model.elements.filter { ["door", "window"].contains($0.kind) }
        let floors = model.storeys.map { floor -> BuildingFloorQuantity in
            let elements = model.elements.filter { $0.storeyID == floor.id }
            let walls = elements.filter { $0.kind == "wall" }
            let wallIDs = Set(walls.map(\.id))
            let floorOpenings = openings.filter { $0.hostID.map(wallIDs.contains) == true }
            let openingArea = floorOpenings.reduce(0.0) { $0 + ($1.widthMM ?? 0) * $1.heightMM / 1_000_000 }
            let grossWall = walls.reduce(0.0) { $0 + $1.lengthMM * $1.heightMM / 1_000_000 }
            let counts = Dictionary(grouping: elements, by: \.kind).mapValues(\.count)
            let slabs = elements.filter { ["slab", "roof"].contains($0.kind) }.reduce(0.0) { $0 + $1.areaM2 }
            let spaces = elements.filter { $0.kind == "space" }.reduce(0.0) { $0 + $1.areaM2 }
            let structure = elements.reduce(0.0) { sum, element in
                switch element.kind {
                case "slab", "roof": sum + element.areaM2 * element.thicknessMM / 1000
                case "column": sum + pow(element.thicknessMM / 1000, 2) * element.heightMM / 1000
                case "beam": sum + element.lengthMM / 1000 * (element.thicknessMM / 1000) * (element.heightMM / 1000)
                default: sum
                }
            }
            return BuildingFloorQuantity(storeyID: floor.id, name: floor.name, elevationMM: floor.elevationMM,
                heightMM: floor.heightMM, countsByKind: counts, wallLengthM: walls.reduce(0) { $0 + $1.lengthMM / 1000 },
                wallGrossAreaM2: grossWall, openingAreaM2: openingArea, wallNetAreaM2: max(0, grossWall - openingArea),
                slabAreaM2: slabs, spaceAreaM2: spaces, structureVolumeM3: structure)
        }
        let totals = Dictionary(grouping: model.elements, by: \.kind).mapValues(\.count)
        return BuildingQuantityOverview(projectName: model.name, floors: floors, totalsByKind: totals,
            totalWallLengthM: floors.reduce(0) { $0 + $1.wallLengthM },
            totalWallNetAreaM2: floors.reduce(0) { $0 + $1.wallNetAreaM2 },
            totalSlabAreaM2: floors.reduce(0) { $0 + $1.slabAreaM2 },
            totalStructureVolumeM3: floors.reduce(0) { $0 + $1.structureVolumeM3 }, bom: bom)
    }
}
