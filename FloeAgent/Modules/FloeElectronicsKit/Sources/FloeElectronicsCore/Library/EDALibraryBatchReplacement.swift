// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Explicit component selection for batch replacement: either exact logical
/// component IDs or a deterministic metadata filter. No fuzzy name guessing.
public struct EDALibraryReplacementFilter: Codable, Hashable, Sendable {
    public var value: String?
    public var partNumber: String?
    public var referencePrefix: String?
    public var footprintID: UUID?
    public var unassignedFootprintOnly: Bool

    public init(value: String? = nil, partNumber: String? = nil, referencePrefix: String? = nil,
                footprintID: UUID? = nil, unassignedFootprintOnly: Bool = false) {
        self.value = value; self.partNumber = partNumber; self.referencePrefix = referencePrefix
        self.footprintID = footprintID; self.unassignedFootprintOnly = unassignedFootprintOnly
    }

    public var isEmpty: Bool {
        value == nil && partNumber == nil && referencePrefix == nil && footprintID == nil && !unassignedFootprintOnly
    }

    func matches(_ component: EDAComponent, project: EDAProject) -> Bool {
        if let value, component.value != value { return false }
        if let partNumber, (component.fields["PartNumber"] ?? "") != partNumber { return false }
        if let referencePrefix, !component.reference.hasPrefix(referencePrefix) { return false }
        if let footprintID, component.footprintID != footprintID { return false }
        if unassignedFootprintOnly && component.footprintID != nil { return false }
        return true
    }
}

public struct EDALibraryBatchReplacementItem: Codable, Hashable, Sendable {
    public let componentID: UUID
    public let reference: String
    public let beforeValue: String
    public let afterValue: String
    public let beforeFootprint: String?
    public let afterFootprint: String?
    public let plan: EDALibraryReplacementPlan
    public var differences: [EDALibraryDifference] { plan.differences }
    public var blockingReasons: [String] { plan.blockingReasons }
    public var canApply: Bool { plan.canApply }
}

/// Revision-bound review of replacing many components with one verified
/// library snapshot. Every component keeps its own pin/lock/compatibility
/// findings; one blocked component blocks the atomic batch.
public struct EDALibraryBatchReplacementPlan: Codable, Hashable, Sendable {
    public let projectID: UUID
    public let sourceRevision: UInt64
    public let snapshot: EDALibrarySnapshot
    public let componentIDs: [UUID]
    public let items: [EDALibraryBatchReplacementItem]
    public let requiredDifferenceCodes: [String]
    public let blockingReasons: [String]
    public var canApply: Bool { blockingReasons.isEmpty && !items.isEmpty && items.allSatisfy(\.canApply) }
}

public enum EDALibraryBatchReplacement {
    public static let maximumBatchComponents = 500

    public static func preview(snapshot: EDALibrarySnapshot, componentIDs: [UUID]? = nil,
                               filter: EDALibraryReplacementFilter? = nil, project: EDAProject,
                               cancelled: @Sendable () -> Bool = { false }) throws -> EDALibraryBatchReplacementPlan {
        try snapshot.validate()
        let selected: [UUID]
        if let componentIDs {
            guard !componentIDs.isEmpty, componentIDs.count <= maximumBatchComponents,
                  Set(componentIDs).count == componentIDs.count else {
                throw EDAError.invalid("batch replacement requires 1...500 distinct component IDs")
            }
            selected = componentIDs.sorted { $0.uuidString < $1.uuidString }
        } else if let filter, !filter.isEmpty {
            selected = project.components.filter { $0.matchesFilter(filter, project: project) }
                .map(\.id).sorted { $0.uuidString < $1.uuidString }
        } else {
            throw EDAError.invalid("batch replacement needs explicit componentIDs or a non-empty filter")
        }
        var items: [EDALibraryBatchReplacementItem] = [], blocking: [String] = [], codes = Set<String>()
        if selected.isEmpty {
            blocking.append("No components in this project match the batch replacement selection.")
        }
        if selected.count > maximumBatchComponents {
            throw EDAError.invalid("batch replacement exceeds 500 matched components")
        }
        let footprints = Dictionary(project.footprints.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let afterValue = snapshot.part.parameters["Value"] ?? snapshot.part.name
        let afterFootprint = snapshot.part.footprint?.name
        for id in selected {
            if cancelled() { throw EDAError.cancelled }
            guard let component = project.components.first(where: { $0.id == id }) else {
                blocking.append("Component \(id.uuidString) is absent from this original.")
                continue
            }
            do {
                let plan = try EDALibraryProject.planReplacement(snapshot, componentID: id, project: project)
                for difference in plan.differences { codes.insert(difference.code) }
                for reason in plan.blockingReasons { blocking.append("\(component.reference): \(reason)") }
                items.append(.init(componentID: id, reference: component.reference,
                    beforeValue: component.value, afterValue: afterValue,
                    beforeFootprint: component.footprintID.flatMap { footprints[$0] },
                    afterFootprint: afterFootprint, plan: plan))
            } catch {
                blocking.append("\(component.reference): \(String(describing: error))")
            }
        }
        return .init(projectID: project.id, sourceRevision: project.revision, snapshot: snapshot,
            componentIDs: selected, items: items, requiredDifferenceCodes: codes.sorted(), blockingReasons: blocking)
    }

    /// Applies every reviewed replacement in one candidate value. The caller
    /// (`EDAEditingSession.transaction` / `EDWorkbenchSession.transaction`)
    /// performs the single monotonic revision bump, validation and CAS save.
    @discardableResult
    public static func apply(_ plan: EDALibraryBatchReplacementPlan, acceptedDifferences: Set<String>,
                             in project: inout EDAProject,
                             cancelled: @Sendable () -> Bool = { false }) throws -> [UUID] {
        guard plan.projectID == project.id, plan.sourceRevision == project.revision else {
            throw EDAError.staleRevision(expected: plan.sourceRevision, actual: project.revision)
        }
        let current = try preview(snapshot: plan.snapshot, componentIDs: plan.componentIDs,
                                  project: project, cancelled: cancelled)
        guard current == plan, plan.canApply,
              Set(plan.requiredDifferenceCodes).isSubset(of: acceptedDifferences) else {
            throw EDAError.invalid("review the actual batch replacement differences before applying")
        }
        var candidate = project
        for item in plan.items {
            if cancelled() { throw EDAError.cancelled }
            try EDALibraryProject.replace(item.plan, acceptedDifferences: acceptedDifferences, in: &candidate)
        }
        try EDAValidation.validate(candidate)
        project = candidate
        return plan.componentIDs
    }
}

private extension EDAComponent {
    func matchesFilter(_ filter: EDALibraryReplacementFilter, project: EDAProject) -> Bool {
        filter.matches(self, project: project)
    }
}

public extension EDALibraryProject {
    /// Rebuilds exact single-part library packages embedded in a portable
    /// original so reopening can reuse the existing `EDALibraryStore`
    /// installation without changing the user's active version choices.
    /// Multi-part snapshots whose complete package is not embedded are never
    /// fabricated under the original package identity.
    static func restorablePackages(in project: EDAProject) -> [EDALibraryPackage] {
        var packages: [EDALibraryPackage] = [], seen = Set<String>()
        for (key, text) in project.preservedSource.sorted(by: { $0.key < $1.key })
        where key.hasPrefix("library/snapshots/") {
            let hash = String(key.dropFirst("library/snapshots/".count))
            guard EDALibraryDigest.validSHA256(hash), let data = text.data(using: .utf8),
                  EDALibraryDigest.sha256(data) == hash,
                  let snapshot = try? JSONDecoder().decode(EDALibrarySnapshot.self, from: data),
                  (try? snapshot.validate()) != nil,
                  let sources = snapshot.originalSources,
                  !seen.contains(snapshot.packageID + "/" + snapshot.packageVersion) else { continue }
            let package = EDALibraryPackage(id: snapshot.packageID, version: snapshot.packageVersion,
                title: snapshot.part.name, parts: [snapshot.part], licenses: snapshot.licenses, sourcePayloads: sources)
            guard (try? package.validate()) != nil,
                  let bytes = try? EDALibraryDigest.encoded(package),
                  EDALibraryDigest.sha256(bytes) == snapshot.packageSHA256 else { continue }
            seen.insert(snapshot.packageID + "/" + snapshot.packageVersion)
            packages.append(package)
        }
        return packages
    }
}
