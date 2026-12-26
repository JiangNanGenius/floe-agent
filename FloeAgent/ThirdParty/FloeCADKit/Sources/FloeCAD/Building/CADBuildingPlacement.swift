// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import simd

@MainActor public extension FloeCADDocument {
    /// A mesh import may have several bodies. Replace the poses of the exact
    /// top-level occurrences together so a single native undo restores all of them.
    func moveBuildingPlacement(instances: [UUID], bodies: [UUID], transform: CADTransform,
                               expectedChange: Int) throws {
        let ids = Set(instances)
        guard !isClosed, !isReadOnly, session.writeBlock == nil,
              CADServiceOperations.readOnlyRefusal(document: self, kind: "assembly", action: "setTransform") == nil,
              expectedChange == buildingChangeCount, !hasUnfinishedBuildingDraftingInput,
              !ids.isEmpty, ids.count == instances.count, instances.count == bodies.count,
              Set(bodies).count == bodies.count, transform.isPlaceable,
              abs(simd_length(transform.rotation) - 1) < 1e-7 else {
            throw CADBuildingError.invalid("This placement is not available for editing.")
        }
        let before = session.document.assemblyData
        var assembly = try CADAssembly.decode(from: before)
        for scoped in assembly.constraintsWithScope() {
            let relation = scoped.constraint
            guard (relation.joint?.version ?? 1) == 1, relation.bindingA?.supported ?? true,
                  relation.bindingB?.supported ?? true,
                  relation.isSuppressed || (!ids.contains(relation.instanceA)
                    && !(relation.instanceB.map(ids.contains) ?? false)) else {
                throw CADBuildingError.invalid("Check assembly constraints before moving this furniture.")
            }
        }
        var expected = Dictionary(uniqueKeysWithValues: zip(instances, bodies))
        for i in assembly.instances.indices where ids.contains(assembly.instances[i].id) {
            let row = assembly.instances[i]
            guard row.bodyID == expected.removeValue(forKey: row.id), row.copiedBodyID == nil,
                  row.sourceReferenceID == nil, !row.isHidden, !row.isSubassembly,
                  row.transform.isPlaceable, simd_length(row.transform.scale - transform.scale) < 1e-9 else {
                throw CADBuildingError.invalid("The placement has changed. Select it again.")
            }
            assembly.instances[i].transform = transform
        }
        guard expected.isEmpty else { throw CADBuildingError.invalid("A placement is missing.") }
        let after = try assembly.encoded()
        session.perform(SetAssemblyDataCommand(before: before, after: after))
        guard session.document.assemblyData == after else {
            throw CADBuildingError.invalid("Could not update the placement.")
        }
    }
}
#endif
