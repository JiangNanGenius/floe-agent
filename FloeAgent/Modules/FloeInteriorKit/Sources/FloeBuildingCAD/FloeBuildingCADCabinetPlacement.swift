// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import FloeCAD
import FloeInteriorCore

/// Plan X/Y locate the centre of the carcass, not the handle/front envelope.
/// The front faces -Y at zero. Only the occurrences move. Bodies and sketches
/// remain in the recipe frame used by the cut list and shop drawings.
public nonisolated struct FloeBuildingCADCabinetPlacement: Codable, Equatable, Sendable {
    public let storeyID: UUID
    public let roomID: UUID
    public let floorMM: Double
    public let xMM: Double
    public let yMM: Double
    public let liftMM: Double
    public let yawDegrees: Double

    public init(storeyID: UUID, roomID: UUID, floorMM: Double, xMM: Double, yMM: Double,
                liftMM: Double, yawDegrees: Double) {
        self.storeyID = storeyID
        self.roomID = roomID
        self.floorMM = floorMM
        self.xMM = xMM
        self.yMM = yMM
        self.liftMM = liftMM
        self.yawDegrees = yawDegrees
    }

    package func frame(for recipe: CabinetRecipe) throws -> CADTransform {
        guard [xMM, yMM, floorMM, liftMM, yawDegrees, recipe.widthMM, recipe.carcassDepthMM]
            .allSatisfy({ $0.isFinite && abs($0) <= 1e9 }), liftMM >= 0 else {
            throw FloeBuildingCADError.invalidInput("Invalid cabinet placement.")
        }
        let angle = yawDegrees.truncatingRemainder(dividingBy: 360) * .pi / 180
        let c = cos(angle), s = sin(angle), x = recipe.widthMM / 2, y = recipe.carcassDepthMM / 2
        return CADTransform(position: SIMD3(xMM - c*x + s*y, floorMM + liftMM, -yMM + s*x + c*y),
                            rotation: SIMD4(0, sin(angle/2), 0, cos(angle/2)))
    }

    package func panelCorners(_ assembly: CabinetAssembly) throws -> [[[Double]]] {
        let transform = try frame(for: assembly.recipe)
        return try assembly.panels.map {
            let box = FloeBuildingCADCabinetRules.worldBounds($0)
            return try Self.corners(box.minimum, box.maximum, transform)
        }
    }

    static func corners(_ low: [Double], _ high: [Double], _ frame: CADTransform) throws -> [[Double]] {
        guard low.count == 3, high.count == 3,
              zip(low, high).allSatisfy({ $0.isFinite && $1.isFinite && $0 < $1 }) else {
            throw FloeBuildingCADError.invalidBinding("Invalid cabinet panel bounds.")
        }
        let q = frame.rotation
        let rotation = [q.x, q.y, q.z, q.w]
        return FloeBuildingCADGeometry.corners(minimum: low, maximum: high).map { point in
            let p = FloeBuildingCADGeometry.rotate(rotation, SIMD3(point)) + frame.position
            return [p.x, p.y, p.z]
        }
    }
}

extension FloeBuildingCADCabinetBinding {
    var inDrawingCoordinates: Self {
        var local = self
        local.placement = nil
        local.schemaVersion = 1
        return local
    }

    package func roomCorners() throws -> [[[Double]]] {
        let frame = try placement?.frame(for: recipe) ?? .identity
        return try panelBindings.map {
            try FloeBuildingCADCabinetPlacement.corners($0.worldBoundsMin, $0.worldBoundsMax, frame)
        }
    }
}

extension FloeBuildingCADSession {
    func setCabinetFrame(_ panels: [FloeBuildingCADPanelBinding], to frame: CADTransform) throws {
        try document.moveBuildingPlacement(instances: panels.map(\.instanceID), bodies: panels.map(\.bodyID),
                                           transform: frame, expectedChange: document.buildingChangeCount)
    }

    /// Only invoked on the verified private sheet copy. The live document
    /// always retains the room placement. Validate both sides of this change.
    func drawingFrame(_ source: FloeBuildingCADCabinetBinding) throws -> FloeBuildingCADCabinetBinding {
        guard source.placement != nil else { return source }
        try validateCabinetBinding(source)
        try setCabinetFrame(source.panelBindings, to: .identity)
        let local = source.inDrawingCoordinates
        try validateCabinetBinding(local)
        return local
    }
}
#endif
