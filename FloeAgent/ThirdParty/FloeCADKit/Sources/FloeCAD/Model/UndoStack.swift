//
//  UndoStack.swift
//  openshape3d
//
//  Own command stack rather than UndoManager: no responder-chain surprises,
//  and drag coalescing is explicit (amendLast).
//

import Foundation
import Observation

@MainActor
@Observable
final class UndoStack {
    private(set) var undoCommands: [DocumentCommand] = []
    private(set) var redoCommands: [DocumentCommand] = []
    private let limit = 50
    #if os(iOS)
    @ObservationIgnored private var placementStart: Int?
    #endif

    var canUndo: Bool { !undoCommands.isEmpty }
    var canRedo: Bool { !redoCommands.isEmpty }
    var undoTitle: String? { undoCommands.last?.title }

    func perform(_ command: DocumentCommand, on document: inout DesignDocument) {
        command.apply(to: &document)
        #if os(iOS)
        if let start = placementStart {
            // Keep reference refreshes and all body commands. Only adjacent
            // assembly replacements can fold into their two endpoints.
            if undoCommands.count > start,
               let previous = undoCommands.last as? SetAssemblyDataCommand,
               let next = command as? SetAssemblyDataCommand, previous.after == next.before {
                undoCommands[undoCommands.count - 1] = SetAssemblyDataCommand(before: previous.before, after: next.after)
            } else {
                undoCommands.append(command)
            }
            redoCommands.removeAll()
            return
        }
        #endif
        undoCommands.append(command)
        if undoCommands.count > limit {
            undoCommands.removeFirst()
        }
        redoCommands.removeAll()
    }

    /// Replace the most recent command (drag coalescing: push once on gesture
    /// end, then amend if the same interaction continues).
    func amendLast(_ command: DocumentCommand, on document: inout DesignDocument) {
        guard !undoCommands.isEmpty else {
            perform(command, on: &document)
            return
        }
        undoCommands[undoCommands.count - 1] = command
        command.apply(to: &document)
    }

    func undo(on document: inout DesignDocument) {
        guard let command = undoCommands.popLast() else { return }
        command.revert(in: &document)
        redoCommands.append(command)
    }

    func redo(on document: inout DesignDocument) {
        guard let command = redoCommands.popLast() else { return }
        command.apply(to: &document)
        undoCommands.append(command)
    }

    /// Exact history snapshot used around a speculative edit and a failed
    /// save. Restoring it does NOT touch the document; the caller restores the
    /// matching document value. This preserves a pre-existing redo history
    /// instead of letting a rejected edit become redoable.
    nonisolated struct Checkpoint {
        fileprivate let undo: [DocumentCommand]
        fileprivate let redo: [DocumentCommand]
    }

    func checkpoint() -> Checkpoint {
        Checkpoint(undo: undoCommands, redo: redoCommands)
    }

    func restore(_ checkpoint: Checkpoint) {
        undoCommands = checkpoint.undo
        redoCommands = checkpoint.redo
    }

    func reset() {
        undoCommands.removeAll()
        redoCommands.removeAll()
    }
}

#if os(iOS)
private struct BuildingPlacementStep: DocumentCommand {
    let id: UUID
    let removedInstance: UUID?
    let command: CompositeCommand
    var title: String { command.title }
    func apply(to document: inout DesignDocument) { command.apply(to: &document) }
    func revert(in document: inout DesignDocument) { command.revert(in: &document) }
}

fileprivate extension UndoStack {
    // One synchronous MainActor scope, never held over parsing, a save or a yield.
    // Only the final composite consumes a history slot, even for >50 parts.
    func groupPlacement<T>(_ id: UUID, removing: UUID? = nil, _ changes: () throws -> T) throws -> T {
        guard placementStart == nil else { throw CADBuildingError.invalid("A placement is already in progress.") }
        let start = undoCommands.count
        placementStart = start
        defer {
            placementStart = nil
            if undoCommands.count > limit { undoCommands.removeFirst(undoCommands.count - limit) }
        }
        let result = try changes()
        // Removal is already one composite. Never fold a second writer into it.
        let count = undoCommands.count - start
        guard (removing == nil ? count >= 2 : count == 1) else { throw CADBuildingError.invalid("Incomplete furniture placement.") }
        let combined = CompositeCommand(title: undoCommands[start].title, commands: Array(undoCommands[start...]))
        undoCommands.removeSubrange(start...)
        undoCommands.append(BuildingPlacementStep(id: id, removedInstance: removing, command: combined))
        return result
    }

    func discardPlacementBranch() {
        if redoCommands.contains(where: { $0 is BuildingPlacementStep }) { redoCommands.removeAll() }
    }
}

@MainActor public extension FloeCADDocument {
    /// The caller owns the edit checkpoint and restores it on failure.
    func groupBuildingPlacement<T>(_ id: UUID, _ changes: () throws -> T) throws -> T {
        guard !isClosed, !isReadOnly, session.writeBlock == nil, !hasUnfinishedBuildingDraftingInput else {
            throw CADBuildingError.invalid("This document is not available for placement.")
        }
        return try session.undoStack.groupPlacement(id, changes)
    }

    /// Placement uses its instance identity. Each removal has a distinct operation token.
    /// A restored instance may be removed again on a different branch.
    func buildingPlacementStep(redo: Bool) -> UUID? {
        let stack = session.undoStack
        return ((redo ? stack.redoCommands.last : stack.undoCommands.last) as? BuildingPlacementStep)?.id
    }

    /// A conflict may leave a foreign writer's changes intact. Do not allow a
    /// publication that would lose references for an unmatched native step.
    func buildingPlacementHistoryMatches(instances: Set<UUID>) -> Bool {
        let stack = session.undoStack
        // The nearest applied step (or the next redo if none) decides presence.
        // Earlier inserts and later removals can legitimately coexist on a stack.
        var seen = Set<UUID>()
        for applied in [true, false] {
            let commands = applied ? stack.undoCommands : stack.redoCommands
            for case let step as BuildingPlacementStep in commands.reversed() {
                let item = step.removedInstance ?? step.id
                if seen.insert(item).inserted,
                   instances.contains(item) != (applied == (step.removedInstance == nil)) { return false }
            }
        }
        return true
    }

    /// A building recipe is independent of a flat mesh placement. Do not infer
    /// ownership from node names, or allow arbitrary unrecognised CAD features.
    private static func permitsFurnitureRemoval(_ graph: FeatureGraph, building: CADBuildingDocument?,
                                                excluding placement: Set<UUID>) throws -> Bool {
        guard graph.rollbackIndex == nil else { return false }
        guard let building else { return graph.nodes.isEmpty }
        guard building.exportContext == nil,
              !building.elements.contains(where: { !placement.isDisjoint(with: $0.bodyIDs) }),
              graph.nodes.allSatisfy({ node in
                  !placement.contains(node.id.raw) &&
                  !node.outputBodyIDs.contains(where: { placement.contains($0.raw) }) &&
                  !node.consumedBodyIDs.contains(where: { placement.contains($0.raw) })
              }) else { return false }

        let current = try CADBuildingGeometry.recipe(building)
        // matches() verifies an ordered slice. Require the entire graph here.
        guard current.count == graph.nodes.count else { return false }
        if current.isEmpty { return true }
        if try CADBuildingCornerCopy.matches(current, in: graph) { return true }
        let legacy = try CADBuildingGeometry.recipe(building, joined: false)
        return try legacy.count == graph.nodes.count && CADBuildingCornerCopy.matches(legacy, in: graph)
    }

    /// Caller owns the edit checkpoint. Only flat, exclusively owned imported meshes
    /// may be removed. Never cascade through constraints, nesting or drawings.
    func removeBuildingPlacement(_ item: UUID, token: UUID, instances: [UUID], bodies: [UUID],
                                 expectedChange: Int) throws {
        let ids = Set(instances), parts = Set(bodies)
        let doc = session.document
        guard !isClosed, !isReadOnly, session.writeBlock == nil, !hasUnfinishedBuildingDraftingInput,
              expectedChange == buildingChangeCount, token != item,
              !ids.isEmpty, instances.count == bodies.count, ids.count == instances.count,
              parts.count == bodies.count, ids.isDisjoint(with: parts),
              doc.sketches.isEmpty, doc.planes.isEmpty,
              doc.axes.isEmpty, doc.datumPoints.isEmpty, doc.symbols.isEmpty,
              doc.drawingsData == nil, doc.animationData == nil, doc.scriptsData == nil else {
            throw CADBuildingError.invalid("Cannot isolate this placement from other CAD references.")
        }
        let building = try CADBuildingDocument.decode(doc.buildingData)
        let placement = parts.union(ids).union([item])
        guard try Self.permitsFurnitureRemoval(doc.features, building: building, excluding: placement) else {
            throw CADBuildingError.invalid("Cannot isolate this placement from building features.")
        }
        var assembly = try CADAssembly.decode(from: doc.assemblyData)
        guard assembly.instances.allSatisfy({ !$0.isSubassembly && $0.children.isEmpty && $0.constraints.isEmpty }),
              !assembly.constraints.contains(where: { ids.contains($0.instanceA) || ($0.instanceB.map(ids.contains) ?? false) }),
              !assembly.explodedViews.contains(where: { $0.entries.contains { ids.contains($0.instanceID) } }),
              !assembly.partReferences.contains(where: { parts.contains($0.stagedBodyID) }),
              !assembly.partMetadata.contains(where: { parts.contains($0.id) || ids.contains($0.id) }),
              !doc.itemFolders.contains(where: { folder in
                  folder.members.contains { key in
                      if case let .body(body) = key { return parts.contains(body.raw) }
                      return false
                  }
              }) else { throw CADBuildingError.invalid("This furniture has other assembly references.") }

        var pairs = Dictionary(uniqueKeysWithValues: zip(instances, bodies))
        for row in assembly.instances {
            if ids.contains(row.id) {
                guard pairs.removeValue(forKey: row.id) == row.bodyID, !row.isHidden,
                      !row.isIndependentCopy, row.copiedBodyID == nil, row.sourceReferenceID == nil else {
                    throw CADBuildingError.invalid("The furniture instance has changed.")
                }
            } else if parts.contains(row.bodyID) || (row.copiedBodyID.map(parts.contains) ?? false) {
                throw CADBuildingError.invalid("A furniture body is shared.")
            }
        }
        let bodyIDs = Set(bodies.map { BodyID(raw: $0) })
        let deletion = DeleteBodiesCommand(ids: bodyIDs, document: doc)
        guard pairs.isEmpty, deletion.removed.count == parts.count,
              Set(deletion.removed.map { $0.body.id }) == bodyIDs,
              deletion.removed.allSatisfy({ !$0.body.isHidden && $0.body.brep == nil &&
                  $0.body.surfaceBRep == nil && $0.body.primitive == nil }) else {
            throw CADBuildingError.invalid("The imported meshes have changed.")
        }
        assembly.instances.removeAll { ids.contains($0.id) }
        let after = try assembly.encoded()
        let detach = SetAssemblyDataCommand(before: doc.assemblyData, after: after)
        try session.undoStack.groupPlacement(token, removing: item) {
            // Submit the ordinary composite to DocumentSession so scene-object
            // reference checks see both operations before the history is tagged.
            session.perform(CompositeCommand(title: deletion.title, commands: [detach, deletion]))
            guard session.document.assemblyData == after,
                  try buildingPlacementIsAbsent(bodies: bodies, instances: instances) else {
                throw CADBuildingError.invalid("Removal was refused.")
            }
        }
    }

    /// Inspect the real document, not the bounded body list returned by discovery.
    func buildingPlacementIsAbsent(bodies: [UUID], instances: [UUID]) throws -> Bool {
        let parts = Set(bodies), placed = Set(instances)
        guard !isClosed, !parts.isEmpty, !placed.isEmpty,
              !session.document.bodies.contains(where: { parts.contains($0.id.raw) }) else { return false }
        let assembly = try CADAssembly.decode(from: session.document.assemblyData)
        return !assembly.occurrences(includeHidden: true).contains { row in
            placed.contains(row.instance.id) || parts.contains(row.instance.bodyID)
                || row.effectiveBodyID.map(parts.contains) == true
        }
    }

    /// A finish-only edit forks the editor history without issuing a native command.
    func discardBuildingPlacementRedo() { session.undoStack.discardPlacementBranch() }
}
#endif
