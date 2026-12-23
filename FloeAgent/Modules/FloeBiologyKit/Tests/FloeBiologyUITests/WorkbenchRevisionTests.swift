// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeBiologyCore
import FloeBiologyEngine
@testable import FloeBiologyUI

@MainActor
struct WorkbenchRevisionTests {
    // Only opaque text markers. No reference, file access, backend or run.
    @Test(arguments: [false, true])
    func refreshInvalidatesOnlyChangedItemHistory(redo: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try BiologyProjectStore(root: root)
        let first = BiologyAsset(title: "A", payload: .externalDataset("A"),
                                 originalData: Data(), originalFormat: "txt")
        let other = BiologyAsset(title: "B", payload: .externalDataset("A"),
                                 originalData: Data(), originalFormat: "txt")
        var seed = BiologyProject(title: "A")
        seed.assets = [first, other]
        let project = try await store.create(title: "A", contents: seed)
        let service = try BiologyService(store: store, backends: []) { access in
            guard access.projectID == project.id, access.action == .read || access.action == .edit else {
                throw BiologyError.unavailable("Unexpected service access")
            }
        }
        let local = BiologyWorkbenchModel(service: service, projectID: project.id)
        let writer = BiologyWorkbenchModel(service: service, projectID: project.id)
        local.selectedID = first.id
        await local.refresh()
        try await local.savePayload(.externalDataset("B"), for: first)
        try await local.savePayload(.externalDataset("B"), for: other)
        try #require(local.canUndo)
        if redo {
            await local.undoEdit()
            try #require(local.canRedo)
            #expect(local.selected?.payload == .externalDataset("A"))
        }

        writer.selectedID = first.id
        await writer.refresh()
        let current = try #require(writer.selected)
        try #require(current.id == first.id)
        try await writer.savePayload(.externalDataset("C"), for: current)
        let external = try await store.load(project.id)
        await local.refresh()
        try #require(local.selected?.payload == .externalDataset("C"))
        #expect(!local.canUndo)
        #expect(!local.canRedo)
        if redo { await local.redoEdit() } else { await local.undoEdit() }
        let readback = try await store.load(project.id)
        #expect(readback.revision == external.revision)
        #expect(readback.assets == external.assets)
        #expect(local.selected?.payload == .externalDataset("C"))
        #expect(local.error == nil)

        local.selectedID = other.id
        try #require(local.canUndo)
        await local.undoEdit()
        #expect(local.selected?.payload == .externalDataset("A"))
        #expect(local.canRedo)
        await local.redoEdit()
        #expect(local.selected?.payload == .externalDataset("B"))
        local.selectedID = first.id
        #expect(local.selected?.payload == .externalDataset("C"))
        #expect(!local.canUndo)
        #expect(!local.canRedo)
    }
}
#endif
