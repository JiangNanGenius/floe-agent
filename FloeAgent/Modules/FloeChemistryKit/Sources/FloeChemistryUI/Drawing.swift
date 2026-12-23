import SwiftUI
import FloeChemistryCore

@MainActor struct ChemistryDrawing: View {
    let state: ChemistryEditorState
    let object: ChemicalObject
    @State private var session: NativeDrawingSession
    @State private var retry = UUID()
    private struct LoadID: Equatable {
        let revision: UInt64
        let retry: UUID
    }
    init(state: ChemistryEditorState, object: ChemicalObject) {
        self.state = state; self.object = object
        _session = State(initialValue: state.drawingSession(for: object))
    }
    var body: some View {
        NativeDrawingWorkbench(session: session, retry: { retry = UUID() })
            .task(id: LoadID(revision: object.revision, retry: retry)) { await session.load(object) }
            .onDisappear { Task { await session.flush() } }
    }
}
