// SPDX-License-Identifier: MPL-2.0
import Foundation

public enum PrintGeometryIssueKind: String, Codable, Sendable, CaseIterable {
    case unreadableMesh, outsideBed, belowBed, floating, overlap, mixedTools
    case openEdges, nonManifoldEdges, inconsistentEdges, removableFaces
}

public enum PrintIssueSeverity: String, Codable, Sendable, Equatable {
    case error, warning
}

public struct PrintGeometryIssue: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let plateID: UUID
    /// Objects involved in this issue. Empty only for plate-level failures.
    public let objectIDs: [UUID]
    public let kind: PrintGeometryIssueKind
    public let severity: PrintIssueSeverity
    /// Edge or face count where applicable (0 otherwise).
    public let count: Int

    public init(plateID: UUID, objectIDs: [UUID], kind: PrintGeometryIssueKind,
                severity: PrintIssueSeverity, count: Int = 0) {
        self.id = UUID()
        self.plateID = plateID
        self.objectIDs = objectIDs
        self.kind = kind
        self.severity = severity
        self.count = count
    }
}

public struct PrintObjectGeometryInput: Sendable {
    public let id: UUID
    public let name: String
    public let toolID: Int
    public let check: PrintMeshCheck?

    public init(id: UUID, name: String, toolID: Int, check: PrintMeshCheck?) {
        self.id = id
        self.name = name
        self.toolID = toolID
        self.check = check
    }
}

public struct PrintPlateValidity: Sendable, Equatable {
    public let plateID: UUID
    public let objectCount: Int
    public let triangleCount: Int
    public let toolIDs: [Int]
    public let issues: [PrintGeometryIssue]

    public var errors: [PrintGeometryIssue] { issues.filter { $0.severity == .error } }
    public var warnings: [PrintGeometryIssue] { issues.filter { $0.severity == .warning } }
    public var canSlice: Bool { objectCount > 0 && errors.isEmpty }

    public init(plateID: UUID, objectCount: Int, triangleCount: Int, toolIDs: [Int], issues: [PrintGeometryIssue]) {
        self.plateID = plateID
        self.objectCount = objectCount
        self.triangleCount = triangleCount
        self.toolIDs = toolIDs
        self.issues = issues
    }
}

/// Pure geometry and plate-composition validation over already verified
/// meshes. Warnings (open edges, overlaps, floating) stay advisory; build
/// envelope, below-bed geometry, unreadable meshes and mixed tools block slicing.
public enum PrintGeometryValidator {
    public static func evaluate(plateID: UUID, objects: [PrintObjectGeometryInput],
                                machine: PrintMachineConfiguration) -> PrintPlateValidity {
        var issues: [PrintGeometryIssue] = []
        var triangles = 0
        let tools = Array(Set(objects.map(\.toolID))).sorted()
        if tools.count > 1 {
            issues.append(.init(plateID: plateID, objectIDs: objects.map(\.id), kind: .mixedTools, severity: .error))
        }
        for object in objects {
            guard let check = object.check else {
                issues.append(.init(plateID: plateID, objectIDs: [object.id], kind: .unreadableMesh, severity: .error))
                continue
            }
            triangles += check.triangleCount
            if !check.fits(machine) {
                issues.append(.init(plateID: plateID, objectIDs: [object.id], kind: .outsideBed, severity: .error))
            }
            if check.minimum.z < -0.001 {
                issues.append(.init(plateID: plateID, objectIDs: [object.id], kind: .belowBed, severity: .error))
            } else if check.minimum.z > 0.001 {
                issues.append(.init(plateID: plateID, objectIDs: [object.id], kind: .floating, severity: .warning))
            }
            if check.boundaryEdges > 0 {
                issues.append(.init(plateID: plateID, objectIDs: [object.id], kind: .openEdges, severity: .warning, count: check.boundaryEdges))
            }
            if check.nonManifoldEdges > 0 {
                issues.append(.init(plateID: plateID, objectIDs: [object.id], kind: .nonManifoldEdges, severity: .warning, count: check.nonManifoldEdges))
            }
            if check.inconsistentEdges > 0 {
                issues.append(.init(plateID: plateID, objectIDs: [object.id], kind: .inconsistentEdges, severity: .warning, count: check.inconsistentEdges))
            }
            if check.removableFaces > 0 {
                issues.append(.init(plateID: plateID, objectIDs: [object.id], kind: .removableFaces, severity: .warning, count: check.removableFaces))
            }
        }
        for i in objects.indices {
            guard let a = objects[i].check else { continue }
            for j in objects.indices where j > i {
                guard let b = objects[j].check else { continue }
                if a.overlapsBounds(of: b) {
                    issues.append(.init(plateID: plateID, objectIDs: [objects[i].id, objects[j].id], kind: .overlap, severity: .warning))
                }
            }
        }
        return PrintPlateValidity(plateID: plateID, objectCount: objects.count,
                                  triangleCount: triangles, toolIDs: tools, issues: issues)
    }
}
