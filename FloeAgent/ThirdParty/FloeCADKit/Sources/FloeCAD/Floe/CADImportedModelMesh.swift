// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Validated, immutable render buffers in source-local millimetres. No exact
/// shape, CAD document or live kernel handle crosses this interface.
public nonisolated struct CADImportedModelMesh: Sendable {
    public let name: String
    public let positions: [SIMD3<Float>]
    public let normals: [SIMD3<Float>]
    public let indices: [UInt32]
    /// sRGB RRGGBBAA supplied by the exact exchange model, nil for unstyled faces.
    public var sourceRGBA: UInt32? = nil
}

public nonisolated struct CADImportedModelGeometry: Sendable {
    public let meshes: [CADImportedModelMesh]
    public let triangleCount: Int
    public let bufferBytes: Int
    public let parsedOffMain: Bool
}

/// A small-model consumer of the existing exact import scheduler. Its limits
/// are deliberately below the general CAD editor's limits: a PCB can contain
/// many components. Callers still bound the number of models in their scene.
public nonisolated enum CADImportedModelMeshLoader {
    public static let maximumInputBytes = 16 * 1024 * 1024
    public static let maximumTriangles = 200_000
    public static let maximumVertices = 600_000
    public static let maximumMeshes = 128
    // A single packaged component can contain hundreds of contact and shield
    // solids. Bound the input separately from the SceneKit draw batches.
    private static let maximumSolids = 512
    public static let maximumBufferBytes = 24 * 1024 * 1024
    public static let maximumAbsoluteCoordinateMM: Float = 10_000
    private static let maximumRetainedPlanBytes = 48 * 1024 * 1024

    /// Uses the one global CAD exact-reader gate, triangle/part budget and
    /// cooperative token. The retained plan is checked before buffer export;
    /// this is not a peak-allocation ceiling inside a synchronous OCCT call.
    /// Cancellation joins both parsing and export, fencing late completion.
    public static func loadExactOffMain(data: Data, format: String, fileName: String,
                                       cancellation: MeshImportCancellation)
        async throws -> CADImportedModelGeometry {
        try await withTaskCancellationHandler {
            try checkCancellation(cancellation)
            guard !data.isEmpty, data.count <= maximumInputBytes else {
                throw failure("import_over_budget", "Component model input exceeds the preview limit.")
            }
            let format = format.lowercased()
            guard ["step", "stp", "iges", "igs"].contains(format),
                  !fileName.isEmpty, fileName.utf8.count <= 4_096 else {
                throw failure("unsupported_format", "Use a supported exact model file.")
            }
            let plan = try await CADExactImportService.parseOffMain(
                data: data, format: format, fileName: fileName,
                limits: .init(maximumTriangles: maximumTriangles,
                              maximumParts: maximumSolids,
                              maximumExpandedBytes: maximumRetainedPlanBytes,
                              maximumArchiveEntries: 1),
                cancellation: cancellation, componentAppearance: true)
            try checkCancellation(cancellation)
            let worker = Task.detached(priority: .utility) {
                try validatedBuffers(from: plan, cancellation: cancellation)
            }
            return try await withTaskCancellationHandler {
                let value = try await worker.value
                try checkCancellation(cancellation)
                return value
            } onCancel: {
                cancellation.cancel()
                worker.cancel()
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    // Internal for malformed-buffer tests. Production only calls this on the
    // detached worker above. Arrays retain their value buffers with COW;
    // exported values do not retain the serialized exact plan or its edges.
    static func validatedBuffers(from plan: CADExactImportPlan,
                                 cancellation: MeshImportCancellation) throws -> CADImportedModelGeometry {
        try checkCancellation(cancellation)
        guard !plan.bodies.isEmpty, plan.bodies.count <= maximumSolids,
              plan.skippedSurfaceCount == 0,
              plan.chargedBytes >= 0, plan.chargedBytes <= maximumRetainedPlanBytes,
              plan.retainedBytes >= 0, plan.retainedBytes <= maximumRetainedPlanBytes else {
            throw failure("invalid_component_model", "The model is incomplete or exceeds the preview limit.")
        }
        var meshes: [CADImportedModelMesh] = []
        meshes.reserveCapacity(plan.bodies.count)
        var vertices = 0, triangles = 0, bytes = 0
        for body in plan.bodies {
            try checkCancellation(cancellation)
            let mesh = body.render
            guard !mesh.positions.isEmpty, mesh.normals.count == mesh.positions.count,
                  !mesh.indices.isEmpty, mesh.indices.count % 3 == 0,
                  mesh.positions.count <= maximumVertices - vertices,
                  mesh.indices.count / 3 <= maximumTriangles - triangles else {
                throw failure("invalid_component_model", "The model has invalid or oversized geometry buffers.")
            }
            vertices += mesh.positions.count
            triangles += mesh.indices.count / 3
            // Counts have been bounded before any arithmetic or export.
            let size = mesh.positions.count * MemoryLayout<SIMD3<Float>>.stride * 2
                + mesh.indices.count * MemoryLayout<UInt32>.stride
            guard size <= maximumBufferBytes - bytes else {
                throw failure("import_over_budget", "Component model buffers exceed the preview limit.")
            }
            bytes += size
            for index in mesh.positions.indices {
                if index % 2_048 == 0 { try checkCancellation(cancellation) }
                let point = mesh.positions[index], normal = mesh.normals[index]
                guard point.x.isFinite, point.y.isFinite, point.z.isFinite,
                      abs(point.x) <= maximumAbsoluteCoordinateMM,
                      abs(point.y) <= maximumAbsoluteCoordinateMM,
                      abs(point.z) <= maximumAbsoluteCoordinateMM,
                      normal.x.isFinite, normal.y.isFinite, normal.z.isFinite else {
                    throw failure("invalid_component_model", "The model contains invalid coordinates or normals.")
                }
            }
            for (offset, index) in mesh.indices.enumerated() {
                if offset % 8_192 == 0 { try checkCancellation(cancellation) }
                guard Int(index) < mesh.positions.count else {
                    throw failure("invalid_component_model", "The model contains an invalid triangle index.")
                }
            }
            meshes.append(.init(name: body.baseName, positions: mesh.positions,
                                normals: mesh.normals, indices: mesh.indices))
        }
        try checkCancellation(cancellation)
        guard triangles == plan.triangleCount else {
            throw failure("invalid_component_model", "The model triangle count does not match its buffers.")
        }
        if plan.bodies.contains(where: { $0.triangleRGBA != nil }) {
            return try styledBuffers(from: plan, cancellation: cancellation)
        }
        // Component bodies are already in the same source-local coordinates.
        // Merge only after all input counts, indices and geometry are checked.
        if meshes.count > maximumMeshes {
            let stride = (meshes.count + maximumMeshes - 1) / maximumMeshes
            var groups = [CADImportedModelMesh]()
            for start in Swift.stride(from: 0, to: meshes.count, by: stride) {
                try checkCancellation(cancellation)
                let batch = meshes[start..<min(start + stride, meshes.count)]
                var positions = [SIMD3<Float>](), normals = [SIMD3<Float>](), indices = [UInt32]()
                for mesh in batch {
                    let base = UInt32(positions.count)
                    positions.append(contentsOf: mesh.positions)
                    normals.append(contentsOf: mesh.normals)
                    indices.append(contentsOf: mesh.indices.lazy.map { base + $0 })
                }
                groups.append(.init(name: meshes[start].name, positions: positions, normals: normals, indices: indices))
            }
            meshes = groups
        }
        return .init(meshes: meshes, triangleCount: triangles, bufferBytes: bytes,
                     parsedOffMain: plan.parsedOffMain && !Thread.isMainThread)
    }

    // Merge by appearance only after the original coordinates, counts and
    // indices pass validation. Reindex per body so local indices cannot alias.
    // OCCT emits independent vertices for each face. Budget the new buffers
    // again rather than assuming vertices are never shared between styles.
    private nonisolated struct Batch {
        let name: String
        let rgba: UInt32
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []
    }

    private static func styledBuffers(from plan: CADExactImportPlan,
                                      cancellation: MeshImportCancellation) throws -> CADImportedModelGeometry {
        var batches = [Batch]()
        var lookup = [UInt32: Int]()
        var vertices = 0
        var bytes = plan.triangleCount * 3 * MemoryLayout<UInt32>.stride
        for body in plan.bodies {
            guard body.triangleRGBA == nil || body.triangleRGBA?.count == body.triangleCount else {
                throw failure("invalid_component_model", "The model surface data does not match its triangles.")
            }
            var remap = [UInt64: UInt32]()
            for triangle in 0..<body.triangleCount {
                if triangle.isMultiple(of: 2_048) { try checkCancellation(cancellation) }
                var rgba = body.triangleRGBA?[triangle] ?? 0
                // Reserve one neutral fallback for absent or excessive styles.
                if lookup[rgba] == nil, batches.count >= maximumMeshes - 1 { rgba = 0 }
                let slot: Int
                if let existing = lookup[rgba] {
                    slot = existing
                } else {
                    slot = batches.count
                    lookup[rgba] = slot
                    batches.append(Batch(name: body.baseName, rgba: rgba))
                }
                for corner in 0..<3 {
                    let source = body.render.indices[triangle * 3 + corner]
                    let key = UInt64(slot) << 32 | UInt64(source)
                    if let mapped = remap[key] {
                        batches[slot].indices.append(mapped)
                    } else {
                        vertices += 1
                        bytes += 2 * MemoryLayout<SIMD3<Float>>.stride
                        guard vertices <= maximumVertices, bytes <= maximumBufferBytes else {
                            throw failure("import_over_budget", "Styled geometry exceeds the component preview budget.")
                        }
                        let mapped = UInt32(batches[slot].positions.count)
                        remap[key] = mapped
                        batches[slot].positions.append(body.render.positions[Int(source)])
                        batches[slot].normals.append(body.render.normals[Int(source)])
                        batches[slot].indices.append(mapped)
                    }
                }
            }
        }
        let meshes = batches.map {
            CADImportedModelMesh(name: $0.name, positions: $0.positions, normals: $0.normals,
                                 indices: $0.indices, sourceRGBA: $0.rgba == 0 ? nil : $0.rgba)
        }
        try checkCancellation(cancellation)
        return .init(meshes: meshes, triangleCount: plan.triangleCount, bufferBytes: bytes,
                     parsedOffMain: plan.parsedOffMain && !Thread.isMainThread)
    }

    private static func checkCancellation(_ cancellation: any MeshImportCancellationChecking) throws {
        try Task.checkCancellation()
        if cancellation.isCancelled { throw CancellationError() }
    }
    private static func failure(_ code: String, _ message: String) -> CADDocumentError {
        CADDocumentError(code: code, message: message)
    }
}
