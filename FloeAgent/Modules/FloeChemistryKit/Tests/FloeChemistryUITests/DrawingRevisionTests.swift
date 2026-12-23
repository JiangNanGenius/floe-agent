// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeChemistryCore
import FloeChemistryEngine
import FloeChemistrySketch
@testable import FloeChemistryUI

@MainActor
struct DrawingRevisionTests {
    private actor SaveProbe {
        private(set) var attempts = 0

        func refuse(_ access: ChemistryAccess) throws {
            if access.action == .edit { attempts += 1 }
            throw ChemistryError.unavailable("Unexpected service access")
        }
    }

    // The first request stays suspended even if its caller is cancelled.
    // Any unexpected follow-up must fail immediately, never block the test.
    @MainActor private final class Gate: ChemistryStructureProcessing {
        private var pending: CheckedContinuation<ChemistrySketchSnapshot, Error>?
        private(set) var calls = 0
        var isWaiting: Bool { pending != nil }
        private var observer: CheckedContinuation<Void, Never>?
        private var signalled = false

        func waitForStart() async {
            if !signalled { await withCheckedContinuation { observer = $0 } }
        }

        func notifyStartOrExit() {
            signalled = true
            observer?.resume()
            observer = nil
        }

        func evaluate(_ source: String, layout: Bool) async throws -> ChemistrySketchSnapshot {
            calls += 1
            guard calls == 1 else { throw ChemistryError.invalid("Unexpected conversion") }
            return try await withCheckedThrowingContinuation {
                pending = $0
                notifyStartOrExit()
            }
        }

        func release(_ result: String?) {
            let request = pending
            pending = nil
            if let result {
                request?.resume(returning: .init(ket: result, format: nil, source: nil, smiles: nil))
            } else {
                request?.resume(throwing: ChemistryError.invalid("A"))
            }
        }
    }

    private func drawing(_ label: String) throws -> String {
        var paper = try ChemicalDrawing2D()
        try paper.addText(label, at: .init(0, 0))
        return try paper.encoded()
    }

    @Test(arguments: [false, true])
    func externalRevisionFencesLateDrawingWork(opening: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = SaveProbe()
        let service = try ChemistryService(store: ChemistryProjectStore(root: root), backends: []) {
            try await probe.refuse($0)
        }
        var page = ChemistryProject(title: "A")
        let editor = ChemistryEditorState(service: service, projectID: page.id)
        let a = try drawing("A"), b = try drawing("B"), c = try drawing("C")
        var object = ChemicalObject(title: "A", format: "ket", source: a)
        // An opaque, unparseable draft exercises the injected opening path.
        object.sketchDocument = opening ? "A" : a
        page.objects = [object]
        editor.project = page
        let gate = Gate()
        let session = NativeDrawingSession(editor: editor, object: object, processor: gate)
        let original = object
        let old = Task { @MainActor in
            defer { gate.notifyStartOrExit() }
            if opening { await session.load(original) }
            else { await session.cleanLayout() }
        }
        await gate.waitForStart()
        try #require(gate.isWaiting)
        object.revision += 1
        object.source = b
        object.sketchDocument = b
        page.objects = [object]
        editor.project = page
        await session.load(object)
        gate.release(opening ? nil : c)
        await old.value
        await session.flush()
        let attempts = await probe.attempts
        #expect(attempts == 0)
        #expect(gate.calls == 1)
        #expect(session.loaded)
        #expect(session.expectedRevision == object.revision)
        #expect(session.document.annotations.map(\.text) == ["B"])
        #expect(session.warning == nil)
        #expect(!session.isDirty)
        #expect(!session.canUndo)
        #expect(!session.canRedo)
        #expect(editor.sketchStatuses[object.id] == .saved)
    }
}
