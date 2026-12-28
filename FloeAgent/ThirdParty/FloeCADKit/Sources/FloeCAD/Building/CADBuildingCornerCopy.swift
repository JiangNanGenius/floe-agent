// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Never persisted. A preview pins the input and requested output, including the
/// legacy/new recipe choice even when their semantic building payload is equal.
public nonisolated struct CADBuildingCornerCopy: Equatable, Sendable {
    public enum Mode: Sendable { case join, previousVersion }
    public let mode: Mode
    public let source: CADBuildingDocument
    public let result: CADBuildingDocument
    public let changedWalls: Set<UUID>
    public let sourceJoined: Bool

    static func matches(_ recipe: [FeatureNode], in graph: FeatureGraph) throws -> Bool {
        let ids = Set(recipe.map(\.id))
        let owned = graph.nodes.indices.filter { ids.contains(graph.nodes[$0].id) }
        guard graph.rollbackIndex == nil, ids.count == recipe.count, owned.count == recipe.count,
              let first = owned.first, owned.last == first + recipe.count - 1 else { return false }
        let outputs = Set(recipe.flatMap(\.outputBodyIDs))
        for item in graph.nodes where !ids.contains(item.id) {
            guard outputs.isDisjoint(with: item.outputBodyIDs),
                  outputs.isDisjoint(with: item.consumedBodyIDs) else { return false }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for (index, expected) in zip(owned, recipe) {
            let actual = graph.nodes[index]
            guard actual.id == expected.id, actual.name == expected.name, !actual.suppressed,
                  actual.outputBodyIDs == expected.outputBodyIDs,
                  try encoder.encode(actual.kind) == encoder.encode(expected.kind) else { return false }
        }
        return true
    }

    static func fixedHeights(_ model: CADBuildingDocument) throws -> CADBuildingDocument {
        var result = model
        for i in result.elements.indices where result.elements[i].kind == .space {
            let room = result.elements[i]
            guard let floor = result.storeys.first(where: { $0.id == room.storeyID }) else {
                throw CADBuildingError.invalid("Missing storey.")
            }
            result.elements[i].heightMM = room.clearHeight(on: floor)
            result.elements[i].followsStoreyHeight = nil
            result.elements[i].ceilingDropMM = nil
        }
        try result.validate()
        return result
    }
}

@MainActor public extension FloeCADDocument {
    /// Legacy walls keep their original footprints for picking and collision.
    func authoredBuildingJoints(_ model: CADBuildingDocument) throws -> CADWallJoints {
        let joints = CADWallJoints(model.elements)
        guard model.exportContext == nil, model.elements.contains(where: { wall in
            guard let run = joints.runs[wall.id] else { return false }
            return run.a != wall.a || run.b != wall.b
        }) else { return joints }
        let old = try CADBuildingGeometry.recipe(model, joined: false)
        return try CADBuildingCornerCopy.matches(old, in: session.document.features) ? CADWallJoints([]) : joints
    }

    func previewBuildingCorners(_ mode: CADBuildingCornerCopy.Mode) throws -> CADBuildingCornerCopy? {
        guard !isClosed, let model = try building(), model.exportContext == nil else { return nil }
        let graph = session.document.features
        let previous = try CADBuildingGeometry.recipe(model, joined: false)
        let joined = try CADBuildingGeometry.recipe(model)
        let wasJoined = try CADBuildingCornerCopy.matches(joined, in: graph)
        if !wasJoined, try !CADBuildingCornerCopy.matches(previous, in: graph) {
            throw CADBuildingError.invalid("The stored building features differ from the generated recipe.")
        }
        let joints = CADWallJoints(model.elements)
        let changed = Set(model.elements.compactMap { wall -> UUID? in
            guard let run = joints.runs[wall.id], run.a != wall.a || run.b != wall.b else { return nil }
            return wall.id
        })
        let result = try mode == .join ? model : CADBuildingCornerCopy.fixedHeights(model)
        let movesEnds = !changed.isEmpty && wasJoined != (mode == .join)
        guard movesEnds || result != model else { return nil }
        return CADBuildingCornerCopy(mode: mode, source: model, result: result,
            changedWalls: movesEnds ? changed : [], sourceJoined: wasJoined)
    }

    /// Called only on the editor's private staging mount. Revalidate after open,
    /// never transplant a source graph or touch a user's original CAD document.
    func applyBuildingCornerCopy(_ preview: CADBuildingCornerCopy, expectedChangeCount: Int) throws {
        guard !isClosed, !isReadOnly, session.writeBlock == nil, session.changeCount == expectedChangeCount,
              try previewBuildingCorners(preview.mode) == preview else {
            throw CADBuildingError.invalid("Reopen the copy preview.")
        }
        let before = session.document.features
        let replacement = try CADBuildingGeometry.recipe(preview.result, joined: preview.mode == .join)
        let ids = Set(replacement.map(\.id))
        var after = before
        let indices = before.nodes.indices.filter { ids.contains(before.nodes[$0].id) }
        guard indices.count == replacement.count else { throw CADBuildingError.invalid("Incomplete recipe.") }
        for (i, new) in zip(indices, replacement) {
            guard before.nodes[i].id == new.id, before.nodes[i].outputBodyIDs == new.outputBodyIDs else {
                throw CADBuildingError.invalid("Changed building outputs.")
            }
            after.nodes[i] = new
        }
        let metadata = SetBuildingDataCommand(before: session.document.buildingData, after: try preview.result.encoded())
        if preview.changedWalls.isEmpty {
            session.perform(metadata)
        } else {
            guard session.performAssociativeTransaction([
                SetBuildingFeaturesCommand(before: before, after: after), metadata
            ], title: FloeCADStrings.text("cad.building.edit", "Edit building"), strictValidation: true) else {
                throw CADBuildingError.invalid("The updated walls could not be rebuilt.")
            }
        }
        guard session.changeCount != expectedChangeCount, try building() == preview.result,
              try CADBuildingCornerCopy.matches(replacement, in: session.document.features) else {
            throw CADBuildingError.invalid("The rebuilt copy did not match its preview.")
        }
    }
}
