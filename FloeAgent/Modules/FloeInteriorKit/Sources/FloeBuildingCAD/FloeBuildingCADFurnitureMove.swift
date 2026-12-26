// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import FloeCAD
import FloeInteriorCore

public extension FloeBuildingCADFurnitureBinding {
    /// Derive a pose from the original, pinned import. Never apply a delta to
    /// an already-rotated world envelope or fit the source to a new size.
    func repositioned(x: Double, y: Double, yaw: Double) throws -> Self {
        var result = self
        result.placementInput.pose.planXMM = x
        result.placementInput.pose.planYMM = y
        result.placementInput.pose.yawDegrees = yaw
        let plan = try FurniturePlacementPlanner.make(result.placementInput)
        guard instanceID == plan.instanceID, !bodyIDs.isEmpty, importedBodyBounds.count == bodyIDs.count,
              let pose = FloeBuildingCADGeometry.uniformPlacement(
                fromColumnMajor: plan.nativeMatrixColumnMajor, importUnitScale: importUnitScale,
                maximumRelativeSpread: 0.005),
              abs(pose.scale - appliedUniformScale) < 1e-9 else {
            throw FloeBuildingCADError.invalidBinding("The furniture scale no longer matches its import.")
        }
        let transform = FloeBuildingCADTransformBinding(position: pose.translation, rotation: pose.rotation,
                                                   scale: [pose.scale, pose.scale, pose.scale])
        guard let points = placedCorners(using: transform),
              let bounds = FloeBuildingCADGeometry.bounds(of: points),
              let source = FloeBuildingCADGeometry.union(importedBodyBounds.map { ($0.minimum, $0.maximum) }),
              let box = FloeBuildingCADGeometry.bounds(of: FloeBuildingCADGeometry.corners(
                minimum: source.minimum, maximum: source.maximum).map { Self.placed($0, using: transform) }) else {
            throw FloeBuildingCADError.invalidBinding("The original furniture bounds are missing.")
        }
        // The planner rotates the aggregate source box. The assembly rotates
        // each part instead: the widest arm and deepest leg need not coincide.
        // Check like against like, retaining the tighter live bounds for CAD.
        let envelope = plan.envelopeInNativeMM
        let error = max(FloeBuildingCADGeometry.maxDifference(box.minimum, envelope.minimum.values),
                        FloeBuildingCADGeometry.maxDifference(box.maximum, envelope.maximum.values))
        guard error <= max(0.05, maximumSizingErrorMM) else {
            throw FloeBuildingCADError.unsupportedFurnitureFit("This rotation exceeds the imported fit tolerance.")
        }
        result.placementPlan = plan
        result.instanceTransform = transform
        result.nativeEnvelopeMinimum = bounds.minimum
        result.nativeEnvelopeMaximum = bounds.maximum
        result.planResidualMM = max(error, sizingErrorMM)
        result.physicalVerified = false
        result.manufacturingVerified = false
        return result
    }
    /// Projections of the same per-body boxes used for native validation.
    var planCorners: [SIMD2<Double>]? {
        placedCorners(using: instanceTransform)?.map { SIMD2($0[0], -$0[2]) }
    }

    private static func placed(_ p: [Double], using t: FloeBuildingCADTransformBinding) -> [Double] {
        let rotated = FloeBuildingCADGeometry.rotate(t.rotation, SIMD3(p[0], p[1], p[2]))
        return (0..<3).map { rotated[$0] * t.scale[$0] + t.position[$0] }
    }

    private func placedCorners(using t: FloeBuildingCADTransformBinding) -> [[Double]]? {
        guard t.rotation.count == 4, t.scale.count == 3, t.position.count == 3,
              !bodyIDs.isEmpty, importedBodyBounds.count == bodyIDs.count else { return nil }
        var points: [[Double]] = []
        for bounds in importedBodyBounds {
            guard bounds.minimum.count == 3, bounds.maximum.count == 3,
                  zip(bounds.minimum, bounds.maximum).allSatisfy({ $0.isFinite && $1.isFinite && $0 <= $1 }) else {
                return nil
            }
            for point in FloeBuildingCADGeometry.corners(minimum: bounds.minimum, maximum: bounds.maximum) {
                let placed = Self.placed(point, using: t)
                guard placed.allSatisfy(\.isFinite) else { return nil }
                points.append(placed)
            }
        }
        return points
    }
}

extension FloeBuildingCADFurnitureBinding {
    /// Eight world-space corners per imported body, in binding order.
    package var placedBodyCorners: [[Double]]? {
        placedCorners(using: instanceTransform)
    }
}

public extension FloeBuildingCADSession {
    /// The editor owns the paired native/manifest checkpoint and persists
    /// the new references before accepting this edit into its history.
    func moveFurniture(_ original: FloeBuildingCADFurnitureBinding, x: Double, y: Double, yaw: Double,
                       expectedChange: Int) throws -> FloeBuildingCADFurnitureBinding {
        try beginExclusiveOperation()
        defer { endExclusiveOperation() }
        guard manifest.furniture.contains(original), document.buildingChangeCount == expectedChange else {
            throw FloeBuildingCADError.externalModification("Select the furniture again.")
        }
        try validateFurnitureBinding(original)
        let moved = try original.repositioned(x: x, y: y, yaw: yaw)
        let t = moved.instanceTransform
        let transform = CADTransform(position: SIMD3(t.position), rotation: SIMD4(t.rotation), scale: SIMD3(t.scale))
        let checkpoint = document.captureEditCheckpoint()
        do {
            try document.moveBuildingPlacement(instances: original.assemblyInstanceIDs, bodies: original.bodyIDs,
                                               transform: transform, expectedChange: expectedChange)
            try testMutationCheckpoint("furniture.afterReposition")
            try validateFurnitureBinding(moved)
            putFurniture(moved)
            return moved
        } catch {
            if document.buildingChangeCount != expectedChange { document.restoreEditCheckpoint(checkpoint) }
            throw error
        }
    }
}
#endif
