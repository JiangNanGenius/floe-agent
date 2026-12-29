// SPDX-License-Identifier: MPL-2.0
import Foundation

public enum InteriorDesignError: Error, Equatable, Sendable {
    case unsupportedVersion(Int)
    case invalidDimension(String)
    case duplicateIdentity
    case invalidBayConfiguration
    case insufficientInternalSpace
    case researchBudgetExceeded
    case staleAssemblySnapshot
}

/// Component coordinates: X width, Y depth from front to back, Z height; mm.
public struct InteriorVector3: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var z: Double
    public init(_ x: Double, _ y: Double, _ z: Double) { self.x=x; self.y=y; self.z=z }
    public var values: [Double] { [x,y,z] }
}

public struct InteriorRuleReference: Codable, Equatable, Sendable {
    public var id: String
    public var version: String
    public init(id: String, version: String) { self.id=id; self.version=version }
}

public struct InteriorPanelMaterial: Codable, Equatable, Sendable {
    public var id: String
    public var version: String
    public var thicknessMM: Double
    public init(id: String, version: String, thicknessMM: Double) {
        self.id=id; self.version=version; self.thicknessMM=thicknessMM
    }
}

public struct CabinetBay: Codable, Equatable, Sendable {
    public var id: UUID
    /// Stable IDs are retained when a shelf is moved or the cabinet is resized.
    public var shelfIDs: [UUID]
    public init(id: UUID, shelfIDs: [UUID]) { self.id=id; self.shelfIDs=shelfIDs }
}

public struct CabinetFronts: Codable, Equatable, Sendable {
    public var material: InteriorPanelMaterial
    public var revealMM: Double
    public var gapMM: Double
    public var distanceFromCarcassMM: Double
    public init(material: InteriorPanelMaterial, revealMM: Double,
                gapMM: Double, distanceFromCarcassMM: Double) {
        self.material=material; self.revealMM=revealMM
        self.gapMM=gapMM; self.distanceFromCarcassMM=distanceFromCarcassMM
    }
}

/// Starting layouts only. A project keeps the edited recipe, never a preset key.
public enum CabinetLayoutPreset: String, CaseIterable, Sendable {
    case wardrobe, sideboard, bookcase, shoeCabinet

    /// Width, height and carcass depth exclude the fronts.
    public var dimensionsMM: (width: Double, height: Double, depth: Double) {
        switch self {
        case .wardrobe: (1800, 2200, 580)
        case .sideboard: (1500, 850, 420)
        case .bookcase: (1200, 2000, 320)
        case .shoeCabinet: (900, 1100, 350)
        }
    }

    public var shelvesPerBay: [Int] {
        switch self {
        case .wardrobe: [0, 4, 0]
        case .sideboard: [1, 2, 1]
        case .bookcase: [5, 5, 5]
        case .shoeCabinet: [5, 5]
        }
    }

    public var includesFronts: Bool { self != .bookcase }
}

/// First research recipe: between-side top/bottom, inset back between rails,
/// fixed shelves and optional slab fronts. This is not a manufacturing solver.
public struct CabinetRecipe: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var id: UUID
    public var name: String
    public var widthMM: Double
    public var heightMM: Double
    /// Front thickness and stand-off are outside this explicit carcass depth.
    public var carcassDepthMM: Double
    public var carcassMaterial: InteriorPanelMaterial
    public var backMaterial: InteriorPanelMaterial
    public var shelfFrontSetbackMM: Double
    public var constructionRule: InteriorRuleReference
    public var bays: [CabinetBay]
    public var fronts: CabinetFronts?

    public static let bayRange = 1...16
    public static let shelfRange = 0...32

    public init(id: UUID, name: String, widthMM: Double, heightMM: Double,
                carcassDepthMM: Double, carcassMaterial: InteriorPanelMaterial,
                backMaterial: InteriorPanelMaterial, shelfFrontSetbackMM: Double,
                constructionRule: InteriorRuleReference, bays: [CabinetBay],
                fronts: CabinetFronts? = nil, schemaVersion: Int = 1) {
        self.schemaVersion=schemaVersion; self.id=id; self.name=name
        self.widthMM=widthMM; self.heightMM=heightMM; self.carcassDepthMM=carcassDepthMM
        self.carcassMaterial=carcassMaterial; self.backMaterial=backMaterial
        self.shelfFrontSetbackMM=shelfFrontSetbackMM; self.constructionRule=constructionRule
        self.bays=bays; self.fronts=fronts
    }

    public func validate() throws {
        guard schemaVersion == 1 else { throw InteriorDesignError.unsupportedVersion(schemaVersion) }
        for (name,value) in [("width",widthMM),("height",heightMM),("carcassDepth",carcassDepthMM),
                             ("boardThickness",carcassMaterial.thicknessMM),("backThickness",backMaterial.thicknessMM)] {
            guard value.isFinite, value>0 else { throw InteriorDesignError.invalidDimension(name) }
            guard value<=20_000 else { throw InteriorDesignError.researchBudgetExceeded }
        }
        guard shelfFrontSetbackMM.isFinite, shelfFrontSetbackMM>=0 else {
            throw InteriorDesignError.invalidDimension("shelfSetback")
        }
        guard !name.isEmpty, !constructionRule.id.isEmpty, !constructionRule.version.isEmpty,
              !carcassMaterial.id.isEmpty, !carcassMaterial.version.isEmpty,
              !backMaterial.id.isEmpty, !backMaterial.version.isEmpty else {
            throw InteriorDesignError.invalidBayConfiguration
        }
        guard constructionRule.id == "between-sides-inset-back", constructionRule.version == "1" else {
            throw InteriorDesignError.invalidBayConfiguration
        }
        guard Self.bayRange.contains(bays.count), bays.allSatisfy({ Self.shelfRange.contains($0.shelfIDs.count) }) else {
            throw InteriorDesignError.invalidBayConfiguration
        }
        let identities = bays.map(\.id) + bays.flatMap(\.shelfIDs)
        guard Set(identities).count==identities.count else { throw InteriorDesignError.duplicateIdentity }
        let thickness=carcassMaterial.thicknessMM
        let clearWidth=(widthMM-2*thickness-Double(bays.count-1)*thickness)/Double(bays.count)
        guard clearWidth>0, heightMM>2*thickness,
              carcassDepthMM>backMaterial.thicknessMM+shelfFrontSetbackMM,
              bays.allSatisfy({ heightMM-2*thickness-Double($0.shelfIDs.count)*thickness>0 }) else {
            throw InteriorDesignError.insufficientInternalSpace
        }
        if let fronts {
            for (name,value) in [("frontThickness",fronts.material.thicknessMM),
                                 ("frontReveal",fronts.revealMM),("frontGap",fronts.gapMM),
                                 ("frontStandOff",fronts.distanceFromCarcassMM)] {
                guard value.isFinite, value>=0, (name != "frontThickness" || value>0), value<=20_000 else {
                    throw InteriorDesignError.invalidDimension(name)
                }
            }
            guard !fronts.material.id.isEmpty, !fronts.material.version.isEmpty,
                  widthMM-2*fronts.revealMM-Double(bays.count-1)*fronts.gapMM>0,
                  heightMM-2*fronts.revealMM>0 else { throw InteriorDesignError.insufficientInternalSpace }
        }
        let count = fixedPanelCount + bays.reduce(0) { $0 + $1.shelfIDs.count }
        guard count <= Self.panelLimit else { throw InteriorDesignError.researchBudgetExceeded }
    }

    private static let panelLimit = 512
    private var fixedPanelCount: Int { 5 + max(0, bays.count - 1) + (fronts == nil ? 0 : bays.count) }
}

extension CabinetRecipe {
    /// The current CAD adapter updates the existing panels in place. Counts
    /// alone do not distinguish a new shelf from a removed one at the same Z.
    public func preservesPanelLayout(of placed: Self) -> Bool {
        id == placed.id && bays == placed.bays && (fronts == nil) == (placed.fronts == nil)
    }

    /// Retain bays from the left and shelves from the bottom. Never reassign a
    /// removed panel's drawing references to a newly created panel.
    private func arranged(_ counts: [Int]) throws -> [CabinetBay] {
        guard Self.bayRange.contains(counts.count), counts.allSatisfy({ Self.shelfRange.contains($0) }) else {
            throw InteriorDesignError.invalidBayConfiguration
        }
        return counts.enumerated().map { index, count in
            var bay = bays.indices.contains(index) ? bays[index] : CabinetBay(id: UUID(), shelfIDs: [])
            bay.shelfIDs = Array(bay.shelfIDs.prefix(count))
            while bay.shelfIDs.count < count { bay.shelfIDs.append(UUID()) }
            return bay
        }
    }

    private mutating func setFronts(_ enabled: Bool) {
        if !enabled { fronts = nil }
        else if fronts == nil {
            var board = carcassMaterial
            board.thicknessMM = 18
            fronts = CabinetFronts(material: board, revealMM: 2, gapMM: 2, distanceFromCarcassMM: 2)
        }
    }

    public func applying(_ layout: CabinetLayoutPreset) throws -> Self {
        var next = self
        let size = layout.dimensionsMM
        next.widthMM = size.width
        next.heightMM = size.height
        next.carcassDepthMM = size.depth
        next.bays = try arranged(layout.shelvesPerBay)
        next.setFronts(layout.includesFronts)
        try next.validate()
        return next
    }

    public func settingBayCount(_ count: Int) throws -> Self {
        guard Self.bayRange.contains(count) else { throw InteriorDesignError.invalidBayConfiguration }
        var next = self
        let counts = (0..<count).map { bays.indices.contains($0) ? bays[$0].shelfIDs.count : 0 }
        next.bays = try arranged(counts)
        try next.validate()
        return next
    }

    public func settingShelfCount(_ count: Int, in bayID: UUID) throws -> Self {
        guard let index = bays.firstIndex(where: { $0.id == bayID }) else {
            throw InteriorDesignError.invalidBayConfiguration
        }
        var counts = bays.map { $0.shelfIDs.count }
        counts[index] = count
        var next = self
        next.bays = try arranged(counts)
        try next.validate()
        return next
    }

    func clearHeightMM(shelves: Int) -> Double {
        let t = carcassMaterial.thicknessMM
        return (heightMM - 2 * t - Double(shelves) * t) / Double(shelves + 1)
    }

    /// A nil bay requests a uniform layout across the whole cabinet. Preview
    /// without allocating panel IDs, using the same clearance as the builder.
    public func shelfSpacing(minimumClearHeightMM minimum: Double, in bayID: UUID?) throws
        -> (shelves: Int, clearHeightMM: Double) {
        try validate()
        guard minimum.isFinite, minimum > 0 else { throw InteriorDesignError.invalidDimension("clearHeight") }
        let untouched = bays.filter { bayID != nil && $0.id != bayID }
        let affected = bays.count - untouched.count
        guard affected > 0 else { throw InteriorDesignError.invalidBayConfiguration }
        let reserved = fixedPanelCount + untouched.reduce(0) { $0 + $1.shelfIDs.count }
        for count in Self.shelfRange.reversed() where reserved + affected * count <= Self.panelLimit {
            let clearance = clearHeightMM(shelves: count)
            if clearance >= minimum { return (count, clearance) }
        }
        throw InteriorDesignError.insufficientInternalSpace
    }

    public func spacingShelves(minimumClearHeightMM minimum: Double, in bayID: UUID?) throws -> Self {
        let spacing = try shelfSpacing(minimumClearHeightMM: minimum, in: bayID)
        if let bayID { return try settingShelfCount(spacing.shelves, in: bayID) }
        var next = self
        next.bays = try arranged(Array(repeating: spacing.shelves, count: bays.count))
        try next.validate()
        return next
    }

    public func includingFronts(_ enabled: Bool) throws -> Self {
        var next = self
        next.setFronts(enabled)
        try next.validate()
        return next
    }
}
