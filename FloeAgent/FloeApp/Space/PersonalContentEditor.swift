// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import QuickLook
import FloeCanvasUI
import FloeCanvasIntegration
import FloeDiagramCore
import FloeDiagramUI
import FloeDiagramIntegration
import FloeManufacturingUI
import FloeNotes
import FloeWorkbench
import FloeCAD
import FloeChemistryUI
import FloeElectronicsUI

private struct EditorFocusNotice: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var isDeletion: Bool
}

struct PersonalContentEditor: View {
    let record: PersonalContentRecord
    var opensAssistantOnLoad = false
    var opensPrintOnLoad = false
    var changeFocus: StudioChangeFocus? = nil
    @State private var openedInitialPrint = false
    @State private var printAfterImport: UUID?
    @State private var programPreview = false
    @State private var slicedArchive: Data?
    @State private var assistantAfterPrint = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isPresented) private var isPresented
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var environment: AppEnvironment
    @State private var fileUsage: PersonalLibraryUsageLease?
    @State private var content: LoadedContent?
    @State private var error: String?
    @State private var cadRecoveryPreview: CADRecoveryPreview?
    @State private var presentedCADRecovery: CADRecoveryPreview?
    @State private var recoveredCADRecord: PersonalContentRecord?
    @State private var showingAssistant = false
    @State private var openedInitialAssistant = false
    @State private var preparingAssistant = false
    @State private var childWork: PersonalContentRecord?
    @State private var sourceNote: NoteDocument?
    @State private var sourceNotes = NotesSession()
    @State private var printPreparation: CADPrintRoute?
    @State private var printLeave = PrintDeparture()
    @State private var printPreparationError: String?
    @State private var cadImportRequest: PersonalCADImportRequest?
    @State private var importedCADRecord: PersonalContentRecord?
    @State private var chemistryNotesRequest: ChemistryNotesRequest?
    @State private var chemistryEpoch = UUID()
    @StateObject private var biologyNotesReturn = BiologyNotesReturn()
    @StateObject private var recordingLeave = MeetingRecordingLeaveCoordinator()
    @StateObject private var assistantLeave = DocumentAssistantLeaveCoordinator()
    @StateObject private var sourceAssistantLeave = DocumentAssistantLeaveCoordinator()
    @State private var closing = false
    @State private var loading = false
    @State private var presentationGeneration = UUID()
    @State private var editorOwnsTextInput = false
    @State private var officeReopenInFlight = false
    @State private var changeFocusNotice: EditorFocusNotice?
    @State private var appliedInlineFocusID: String?
    @State private var camFocusRoute: CAMFocusRoute?
    @State private var assistantAfterCAM = false

    private struct CAMFocusRoute: Identifiable {
        let id = UUID()
        let document: FloeCADDocument
        let directory: URL
        let focus: StudioChangeFocus
    }

    private struct ChemistryNotesRequest: Identifiable {
        let id = UUID()
        let recordID: UUID
        let projectID: UUID
        let objectID: UUID?
    }

    private enum LoadedContent {
        case canvas(CanvasEditorStore)
        case diagram(DiagramEditorModel)
        case file(URL)
        case printing(PrintProjectSession)
        case manufacturing(ManufacturingModel)
        case music(MusicProjectSession)
        case meeting(MeetingProjectSession)
        case chemistry(ChemistryProjectSession)
        case biology(BiologyProjectSession)
        case latex(LaTeXProjectSession)
        case electronics(ElectronicsProjectSession)
        case geography(GISProjectSession, UUID)
        case text(PersonalTextDocument)
        case office(PersonalOfficeDocument)
        case media(URL)
        case cad(FloeCADDocument)
        case building(URL)
    }

    var body: some View {
        GeometryReader { viewport in
            editorPresentation
                .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
                .editorLayoutObservation("presentation.frame")
        }
        .editorLayoutObservation("presentation.viewport")
        .ignoresSafeArea(.keyboard, edges: canvasKeyboardEdges)
        // Assistants hosted inside this editor (inspector or embedded surface)
        // use the live editor's work identity to suppress duplicate open actions.
        .environment(\.studioEditorWorkID, record.id)
    }

    private var canvasKeyboardEdges: Edge.Set {
        let office: Bool
        if case .office? = content { office = true } else { office = false }
        let canvas = office || [.music, .cad2D, .cad3D, .drawing, .image, .video, .electronics, .chemistry].contains(record.kind)
        return canvas && !editorOwnsTextInput ? .bottom : []
    }

    private var editorPresentation: some View {
        Group {
            if case .building(let directory) = content {
                BuildingProjectSpaceEditor(recordID: record.id, title: record.title, directory: directory,
                                           opensAssistantOnLoad: opensAssistantOnLoad,
                                           onClose: { dismissAfterClosing() })
            } else if let content, case .diagram(let model) = content {
                // This editor owns its split navigation. Wrapping that split in
                // another NavigationStack can discard its detail column.
                DiagramEditorView(model: model, onClose: { Task { await finish() } },
                    onAssistant: { showingAssistant = true })
            } else if let content, case .canvas(let store) = content {
                // The original canvas owns its split navigation and close path.
                CreativeCanvasSurface(record: record, store: store, onClose: { dismissAfterClosing() })
                    .withChangeFocus(changeFocus)
            } else if let content, case .geography(let session, _) = content {
                GISProjectEditorSurface(session: session, onClose: { Task { await finish() } },
                    onAssistant: { showingAssistant = true })
            } else if let content, case .manufacturing(let model) = content {
                ManufacturingWorkbenchView(model: model, onClose: {
                    Task { await finish() }
                }, onAssistant: { showingAssistant = true })
            } else if let content, case .office(let document) = content {
                NavigationStack {
                    PersonalOfficeDocumentView(document: document, onClose: { dismissAfterClosing() },
                        onAssistant: { showingAssistant = true },
                        presentationIsActive: isPresented,
                        onRetryOpen: { Task { await reopenOffice(document) } },
                        beforeClose: { await authorizeAssistantDeparture() })
                        .id(ObjectIdentifier(document))
                        .ignoresSafeArea(.keyboard, edges: canvasKeyboardEdges)
                        .editorLayoutObservation("office.original")
                        .background {
                            EditorInputOwnership(ownerID: record.id) { editorOwnsTextInput = $0 }
                                .id(record.id).allowsHitTesting(false)
                        }
                }
                .editorLayoutObservation("office.navigation.host")
                .ignoresSafeArea(.keyboard, edges: canvasKeyboardEdges)
            } else {
                navigationContent
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if showsInlineFocusBanner, let changeFocusNotice {
                inlineFocusBanner(changeFocusNotice)
            }
        }
        .task(id: "\(record.id.uuidString):\(changeFocus?.id ?? "")") {
            await applyInlineChangeFocus()
        }
        .task {
            let generation = presentationGeneration
            await load()
            if opensPrintOnLoad, !openedInitialPrint, !Task.isCancelled, isPresented,
               presentationGeneration == generation, case .cad(let document) = content, record.kind == .cad3D {
                openedInitialPrint = true
                printPreparation = CADPrintRoute(document:document,owner:record.id)
                return
            }
            guard !Task.isCancelled, isPresented, presentationGeneration == generation,
                  content != nil, record.kind != .building, opensAssistantOnLoad, !openedInitialAssistant else { return }
            openedInitialAssistant = true
            await presentAssistant()
        }
        .interactiveDismissDisabled()
        .documentAssistantLeavePresentation(assistantLeave)
        .meetingRecordingLeavePresentation(recordingLeave)
        .modifier(PrintDepartureDialog(leave: printLeave))
        .environment(\.documentAssistantLeaveIntent, DocumentAssistantLeaveIntent(authorize: {
            guard !closing else { return false }
            closing = true; defer { closing = false }
            return await authorizeEditorDeparture()
        }))
        .onChange(of: isPresented) { _, presented in
            if !presented {
                presentationGeneration = UUID()
                recordingLeave.cancel(); printLeave.resolve(.stay)
                biologyNotesReturn.cancel()
                if case .biology(let session) = content { Task { await session.close() } }
                if case .geography(let session, let owner) = content { Task { await session.presentationEnded(owner) } }
                if case .office(let document) = content { Task { await document.unmount() } }
                fileUsage?.release(); fileUsage = nil
            }
        }
        .onDisappear {
            // An internal full-screen preview still covers a presented editor.
            // Only dismissal releases its ownership; state deinit is a fallback.
            if !isPresented { fileUsage?.release(); fileUsage = nil }
        }
        .environment(\.editorCanvasOwnsTextInput, editorOwnsTextInput)
        .environment(\.cadWorkbenchTransientlyCovered,
                     (showingAssistant && horizontalSizeClass != .regular)
                     || childWork != nil || sourceNote != nil || printPreparation != nil || programPreview)
        .fullScreenCover(item: $printPreparation, onDismiss: {
            if assistantAfterPrint { assistantAfterPrint = false; showingAssistant = true }
        }) { route in
            CADPrintEditor(route: route, changeFocus: route.focus, onAssistant: { assistantAfterPrint = true })
        }
        .fullScreenCover(item: $camFocusRoute, onDismiss: {
            if assistantAfterCAM { assistantAfterCAM = false; showingAssistant = true }
        }) { route in
            StudioCAMFocusHost(document: route.document, directory: route.directory,
                ownerID: record.id, changeFocus: route.focus,
                onClose: { camFocusRoute = nil },
                onAssistant: { assistantAfterCAM = true })
        }
        .sheet(isPresented:$programPreview) { CADProgramPreview() }
        .alert(IDELanguageRunText.t("操作未完成", "Couldn’t complete the action"), isPresented: Binding(
            get: { content != nil && error != nil }, set: { if !$0, content != nil { error = nil } })) {
            Button(IDELanguageRunText.t("好", "OK")) { error = nil }
        } message: { Text(error ?? "") }
        .alert(IDELanguageRunText.t("打印项目", "Print project"), isPresented: Binding(
            get: { printPreparationError != nil }, set: { if !$0 { printPreparationError = nil } })) {
            Button(IDELanguageRunText.t("好", "OK")) { printPreparationError = nil }
        } message: { Text(printPreparationError ?? "") }
        .onChange(of: record.id) { _, _ in
            presentationGeneration = UUID()
            recordingLeave.cancel(); printLeave.resolve(.stay)
            editorOwnsTextInput = false
            biologyNotesReturn.cancel()
            showingAssistant = false
            openedInitialAssistant = false
            printPreparation = nil; camFocusRoute = nil; assistantAfterCAM = false
            chemistryNotesRequest = nil; chemistryEpoch = UUID()
            cadImportRequest = nil; importedCADRecord = nil
            cadRecoveryPreview = nil; presentedCADRecovery = nil; recoveredCADRecord = nil
            changeFocusNotice = nil; appliedInlineFocusID = nil
        }
        .sheet(item: $chemistryNotesRequest, onDismiss: { refreshEditor() }) { request in
            NotesChemistryReturnSheet(recordID: request.recordID, projectID: request.projectID, objectID: request.objectID)
        }
        .sheet(item: Binding(get: { biologyNotesReturn.request }, set: { if $0 == nil { biologyNotesReturn.cancel() } }),
               onDismiss: { biologyNotesReturn.cancel(); refreshEditor() }) { request in
            BiologyNotesReturnSheet(request: request) { result in biologyNotesReturn.finish(id: request.id, result: result) }
        }
        .inspector(isPresented: Binding(get: { showingAssistant && record.kind != .meeting },
                                        set: { if record.kind != .meeting { showingAssistant = $0 } })) {
            StudioAssistantView(record: record, onClose: { showingAssistant = false })
                .environment(\.studioSelectionSource, selectionSource)
                .id(record.id)
                .inspectorColumnWidth(min: 320, ideal: 420, max: 520)
        }
        .onChange(of: showingAssistant) { _, visible in
            if !visible, record.kind != .meeting { refreshEditor() }
        }
        .sheet(item: $childWork, onDismiss: { refreshEditor() }) { value in
            PersonalContentEditor(record: value, opensPrintOnLoad: printAfterImport == value.id)
        }
        .sheet(item: $cadImportRequest, onDismiss: {
            if let value = importedCADRecord { importedCADRecord = nil; childWork = value }
        }) { request in
            PersonalCADImportSheet(request: request) { value in
                printAfterImport = request.directSlice ? value.id : nil; importedCADRecord = value; cadImportRequest = nil
            }
        }
        .sheet(item: $presentedCADRecovery, onDismiss: {
            if let recoveredCADRecord { childWork = recoveredCADRecord; self.recoveredCADRecord = nil }
        }) { preview in
            CADRecoveryPreviewSheet(preview: preview, mode: .decide, restore: {
                let generation = presentationGeneration
                let (restored, result) = try await PersonalCADSessions.restoreCopy(of: record, preview: preview)
                guard isPresented, generation == presentationGeneration else { throw CancellationError() }
                recoveredCADRecord = restored
                return result
            }, onRestored: { _ in presentedCADRecovery = nil },
            onClose: { presentedCADRecovery = nil }, onRefresh: {
                presentedCADRecovery = nil
                Task { await load() }
            })
        }
        .sheet(item: $sourceNote, onDismiss: { refreshEditor() }) { value in
            NavigationStack {
                if let current = sourceNotes.document, current.id == value.id {
                    NotesDocumentEditor(session: sourceNotes, document: current, embedded: true)
                        .modifier(NotesConflictAccess(session: sourceNotes))
                        .toolbar { ToolbarItem(placement: .confirmationAction) {
                            Button(IDELanguageRunText.t("完成", "Done")) {
                                Task { if await sourceNotes.select(nil) { sourceNote = nil } }
                            }
                        } }
                }
            }
            .interactiveDismissDisabled()
            .documentAssistantLeavePresentation(sourceAssistantLeave)
            .task {
                DocumentAssistantLeaveBindings.installNotes(on: sourceNotes, environment: environment,
                                                            coordinator: sourceAssistantLeave)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .floeStudioDocumentDidChange)) { notification in
            if notification.object as? UUID == record.id {
                refreshEditor()
                Task { await revalidateInlineFocusIfNeeded() }
            }
        }
    }

    @ViewBuilder private var navigationContent: some View {
        if let content, case .cad(let document) = content {
            // Building is a navigation sibling of the viewport. Keep its host
            // presenter above the stack so the destination and sheet share it.
            editorNavigation.modifier(CADBuildingProfessionalEntry(document: document))
        } else {
            editorNavigation
        }
    }

    private var editorNavigation: some View {
        NavigationStack {
            ZStack(alignment: .topLeading) {
                if let content {
                    switch content {
                    case .canvas(let store):
                        CreativeCanvasSurface(record: record, store: store, onClose: { dismissAfterClosing() })
                            .withChangeFocus(changeFocus)
                    case .diagram(let model):
                        DiagramEditorView(model: model)
                    case .file(let url):
                        if CADProgramPreview.supportedExtensions.contains(url.pathExtension.lowercased()) {
                            CADProgramPreview(url:url, sourceData:slicedArchive)
                        } else { PersonalFilePreview(url: url) }
                    case .printing(let session):
                        PrintProjectView(session: session, changeFocus: changeFocus)
                    case .manufacturing, .building:
                        EmptyView()
                    case .music(let session):
                        MusicEditorView(session: session)
                            .ignoresSafeArea(.keyboard, edges: canvasKeyboardEdges)
                            .editorLayoutObservation("music")
                            .background {
                                EditorInputOwnership(ownerID: record.id) { editorOwnsTextInput = $0 }
                                    .id(record.id).allowsHitTesting(false)
                            }
                    case .meeting(let session):
                        MeetingProjectView(session: session, record: record, assistantRequested: $showingAssistant)
                    case .chemistry(let session):
                        chemistrySurface(session)
                            .ignoresSafeArea(.keyboard, edges: canvasKeyboardEdges)
                            .editorLayoutObservation("chemistry")
                            .background {
                                EditorInputOwnership(ownerID: record.id) { editorOwnsTextInput = $0 }
                                    .id(record.id).allowsHitTesting(false)
                            }
                    case .biology(let session):
                        BiologyEditorSurface(session: session, onInsertIntoNotes: { [returns = biologyNotesReturn] payload in
                            try await returns.insert(payload, host: session.host)
                        }, onAssistant: {
                            guard case .biology(let current) = content, current.projectID == session.projectID else { return }
                            showingAssistant = true
                        })
                    case .latex(let session):
                        LaTeXEditorSurface(session:session)
                    case .electronics(let session):
                        ElectronicsEditorSurface(session: session, changeFocus: changeFocus)
                            .ignoresSafeArea(.keyboard, edges: canvasKeyboardEdges)
                            .editorLayoutObservation("electronics")
                            .background {
                                EditorInputOwnership(ownerID: record.id) { editorOwnsTextInput = $0 }
                                    .id(record.id).allowsHitTesting(false)
                            }
                    case .geography:
                        EmptyView() // GIS owns its qualified native split-view chrome above.
                    case .text(let document):
                        PersonalTextDocumentView(document: document)
                    case .office:
                        EmptyView() // The Office branch above owns guarded close and chrome.
                    case .media(let directory):
                        PersonalMediaEditorView(record: record, directory: directory, onAssistant: { showingAssistant = true })
                            .ignoresSafeArea(.keyboard, edges: canvasKeyboardEdges)
                            .editorLayoutObservation("media")
                            .background {
                                EditorInputOwnership(ownerID: record.id) { editorOwnsTextInput = $0 }
                                    .id(record.id).allowsHitTesting(false)
                            }
                    case .cad(let document):
                        Group {
                            if record.kind == .cad2D {
                                FloeCAD2DWorkbenchView(document: document)
                                    .modifier(PersonalCADPromoteEntry(record: record, document: document, onCreated: { childWork = $0 }))
                            } else {
                                // The work's editor kind owns these entries. A 3D
                                // workbench remains 3D while editing a sketch.
                                FloeCADWorkbenchView(document: document)
                                    .modifier(CADLibrarySketchImportEntry(document: document))
                                    .modifier(CADManufacturingEntry(document: document,
                                        directory: document.url.deletingLastPathComponent().appendingPathComponent("Manufacturing", isDirectory: true),
                                        ownerID: record.id,
                                        onPreparePrint: { printPreparation = CADPrintRoute(document:document,owner:record.id) },
                                        onAssistant: { showingAssistant = true },
                                        onImportProgram: { programPreview = true }))
                                    .modifier(CADSimulationEntry(document: document,
                                        directory: document.url.deletingLastPathComponent().appendingPathComponent("Simulation", isDirectory: true), ownerID: record.id))
                            }
                        }
                        .environment(\.cadCanvasKeyboardAvoidanceEnabled, editorOwnsTextInput)
                        .ignoresSafeArea(.keyboard, edges: canvasKeyboardEdges)
                        .editorLayoutObservation("cad")
                        .background {
                            EditorInputOwnership(ownerID: record.id) { editorOwnsTextInput = $0 }
                                .id(record.id).allowsHitTesting(false)
                        }
                    }
                } else if let error {
                    ContentUnavailableView {
                        Label(IDELanguageRunText.t("无法打开", "Unable to open"), systemImage: "exclamationmark.triangle")
                    } description: { Text(error) } actions: {
                        if let cadRecoveryPreview {
                            Button(IDELanguageRunText.t("查看可恢复的版本", "Review recoverable version")) {
                                presentedCADRecovery = cadRecoveryPreview
                            }
                        }
                        Button(IDELanguageRunText.t("重试", "Retry")) { Task { await load() } }
                    }
                } else {
                    ProgressView(IDELanguageRunText.t("正在打开", "Opening"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(.keyboard, edges: canvasKeyboardEdges)
            .editorLayoutObservation("navigation.content")
            .navigationTitle(editorTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(IDELanguageRunText.t("完成", "Done")) { Task { await finish() } }
                        .accessibilityIdentifier("space.editor.done")
                }
                if canOpenFileInCAD {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(IDELanguageRunText.t("直接切片", "Slice directly"), systemImage: "printer") {
                            if case .file(let file) = content { cadImportRequest = .init(record: record, file: file, directSlice:true) }
                        }.accessibilityIdentifier("space.editor.sliceInCAD")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(IDELanguageRunText.t("在 CAD 打开", "Open in CAD"), systemImage: "cube") {
                            if case .file(let file) = content { cadImportRequest = .init(record: record, file: file) }
                        }.accessibilityIdentifier("space.editor.openInCAD")
                    }
                }
                if content != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        let assistantShown = showingAssistant && record.kind != .meeting
                        Button {
                            if assistantShown {
                                // Collapse to reveal the editor's changes; the
                                // bound conversation stays persisted for reopen.
                                showingAssistant = false
                            } else {
                                Task { await presentAssistant() }
                            }
                        } label: {
                            Label(assistantShown
                                  ? IDELanguageRunText.t("收起助手", "Hide assistant")
                                  : (record.kind == .meeting
                                     ? IDELanguageRunText.t("会议助手", "Meeting assistant")
                                     : IDELanguageRunText.t("作品助手", "Work assistant")),
                                  systemImage: "sparkles")
                        }
                        .disabled(preparingAssistant || closing)
                        .accessibilityIdentifier("space.editor.assistant")
                    }
                }
            }
        }
        .editorLayoutObservation("navigation.host")
        .ignoresSafeArea(.keyboard, edges: canvasKeyboardEdges)
    }
    private var editorTitle: String {
        // Biology owns a bounded project heading within its sidebar or compact header.
        if record.kind == .biology { return "" }
        if let content, case .music(let session) = content { return session.document.name }
        return record.title
    }

    @MainActor private func chemistrySurface(_ session: ChemistryProjectSession) -> some View {
        let epoch = chemistryEpoch
        return ChemistryEditorSurface(session: session, onInsertIntoNotes: { recordID, projectID, objectID in
            guard chemistryEpoch == epoch, record.id == recordID, projectID == recordID else { throw CancellationError() }
            chemistryNotesRequest = .init(recordID: recordID, projectID: projectID, objectID: objectID)
        })
    }

    private var canOpenFileInCAD: Bool {
        switch content {
        case .file(let url): return slicedArchive == nil && PrintProjectHandoff.fileExtensions.contains(url.pathExtension.lowercased())
        default: return false
        }
    }
    @MainActor private func load() async {
        // SwiftUI can restart the presentation task when an editor is covered
        // or reconstructed. Keep its existing owner instead of opening the
        // same original a second time, and serialize explicit retries.
        guard isPresented, content == nil, !loading else { return }
        loading = true
        defer { loading = false }
        let generation = presentationGeneration
        error = nil
        cadRecoveryPreview = nil
        do {
            let library = try await PersonalContentService.shared.library()
            let value = try await library.resolve(record.id)
            try Task.checkCancellation()
            guard isPresented, presentationGeneration == generation, record.id == value.record.id else { return }
            let loadingUse = try PersonalLibraryFileActions.acquireUse(id: record.id, directory: value.url)
            defer { loadingUse.release() }
            if fileUsage == nil { fileUsage = try PersonalLibraryFileActions.acquireUse(id: record.id, directory: value.url) }
            try Task.checkCancellation()
            switch record.kind {
            case .canvas:
                let repository = try FileCanvasRepository(root: value.url.appendingPathComponent("Canvas"))
                _ = try await repository.load(canvasID: record.id)
                try Task.checkCancellation()
                guard isPresented, presentationGeneration == generation, record.id == value.record.id else { return }
                let navigation = CanvasHostNavigation(openWork: { id in
                    let work = try await library.resolve(id)
                    childWork = work.record
                }, openSource: { id, _ in
                    if let work = try? await library.resolve(id) {
                        childWork = work.record
                    } else {
                        let store = try await NotesRepository.shared.store()
                        let note = try await store.document(id)
                        guard note.deletedAt == nil else { throw PersonalContentError.missingDocument }
                        await sourceNotes.open(using: store)
                        _ = await sourceNotes.select(note)
                        sourceNote = note
                    }
                }, openAssistant: { _ in showingAssistant = true })
                let services = try await CanvasHostServices.make(record: record, directory: value.url,
                    environment: environment, navigation: navigation)
                try Task.checkCancellation()
                guard isPresented, presentationGeneration == generation, record.id == value.record.id else { return }
                content = .canvas(CanvasEditorStore(canvasID: record.id,
                    services: services))
            case .diagram:
                let repository = try FileDiagramRepository(directory: value.url.appendingPathComponent("Diagram"))
                let assets = try FileDiagramAssets(directory: value.url.appendingPathComponent("Assets"))
                let document = try await repository.load(record.id)
                content = .diagram(DiagramEditorModel(document: document, repository: repository, assets: assets))
            case .document:
                let file = try await PersonalContentService.shared.originalFile(record.id)
                if file.pathExtension.lowercased() == "3mf",
                   case .printing(let bytes) = try await personalPreviewOffMain({ try CADProgramPreview.load(url: file) }) {
                    slicedArchive = bytes
                    content = .file(file)
                } else if WorkspaceFileType.isOffice(file.lastPathComponent) {
                    content = .office(try await PersonalOfficeDocument.open(record: record, directory: value.url, url: file))
                } else if ["md", "markdown", "txt", "json", "csv", "yaml", "yml"].contains(file.pathExtension.lowercased()) {
                    content = .text(try PersonalTextDocument.open(url: file, projectID: record.id))
                } else { content = .file(file) }
            case .image, .drawing, .video:
                try await PersonalMediaFactory.verify(kind: record.kind, id: record.id, directory: value.url)
                content = .media(value.url)
            case .cad2D, .cad3D:
                do {
                    content = .cad(try await PersonalCADSessions.open(id: record.id, directory: value.url))
                } catch {
                    let package = value.url.appendingPathComponent("Document.floecad")
                    if case .damaged(_, let previous) = await FloeCADDocument.recoveryInspection(at: package),
                       isPresented, presentationGeneration == generation, !Task.isCancelled {
                        cadRecoveryPreview = previous
                        self.error = previous == nil
                            ? IDELanguageRunText.t("CAD 工程文件不完整，找不到可恢复的版本。", "The CAD project is incomplete and has no recoverable version.")
                            : IDELanguageRunText.t("CAD 工程文件不完整，可以查看上次保存的版本。", "The CAD project is incomplete. You can review the last saved version.")
                        return
                    }
                    throw error
                }
            case .building:
                try await PersonalContentService.shared.verify(record)
                content = .building(value.url)
            case .printing:
                content = .printing(try await PrintProjectSession.open(id: record.id, directory: value.url.appendingPathComponent("Printing")))
            case .manufacturing:
                content = .manufacturing(ManufacturingSessions.open(id: record.id, directory: value.url.appendingPathComponent("Manufacturing")))
            case .music:
                content = .music(try await MusicProjectSession.open(id: record.id, directory: value.url.appendingPathComponent("Music"), environment: environment))
            case .chemistry:
                let epoch = chemistryEpoch
                let session = try await ChemistryProjectSession.open(id: record.id, directory: value.url, environment: environment)
                guard chemistryEpoch == epoch else { throw CancellationError() }
                content = .chemistry(session)
            case .biology:
                let host = try await environment.biologyComposition.host()
                try BiologyOriginalBinding.verify(id: record.id, directory: value.url)
                content = .biology(try await BiologyProjectSession.open(id: record.id, directory: value.url, host: host))
            case .latex:
                content = .latex(try await LaTeXProjectSession.open(id:record.id,composition:environment.latexComposition))
            case .geography:
                let session = try await GISProjectSession.open(id: value.record.id, directory: value.url)
                let owner = try session.beginPresentation()
                guard !Task.isCancelled, isPresented, presentationGeneration == generation, record.id == value.record.id else {
                    await session.presentationEnded(owner)
                    throw CancellationError()
                }
                content = .geography(session, owner)
            case .electronics:
                content = .electronics(try await ElectronicsProjectSession.open(id: record.id, directory: value.url))
            case .meeting:
                content = .meeting(try await MeetingProjectSession.open(id: record.id, directory: value.url.appendingPathComponent("Meeting"), environment: environment))
            default:
                throw PersonalContentError.invalidProject
            }
            try await library.markOpened(record.id)
            guard isPresented, presentationGeneration == generation else { return }
            await applyInlineChangeFocus()
        } catch {
            guard isPresented, presentationGeneration == generation else { return }
            if case nil = content { fileUsage?.release(); fileUsage = nil }
            self.error = error.localizedDescription
        }
    }

    /// Recovery of a pre-mount failure must resolve and open the same original
    /// again. A terminally closed owner is never reused for the new attempt.
    @MainActor private func reopenOffice(_ previous: PersonalOfficeDocument) async {
        guard !officeReopenInFlight, isPresented, record.id == previous.record.id,
              case .office(let current) = content, current === previous else { return }
        officeReopenInFlight = true
        defer { officeReopenInFlight = false }
        let generation = presentationGeneration
        func isCurrent() -> Bool {
            guard isPresented, presentationGeneration == generation, record.id == previous.record.id,
                  case .office(let current) = content else { return false }
            return current === previous
        }
        do {
            let replacement = try await previous.replacement()
            guard isCurrent() else { _ = await replacement.close(); return }
            content = .office(replacement)
        } catch {
            guard isCurrent() else { return }
            previous.session.reportOpenFailure(error)
        }
    }

    private var selectionSource: StudioSelectionSource? {
        let id = record.id
        switch content {
        case .office(let document):
            return .init(ownerID: id, title: IDELanguageRunText.t("引用当前页", "Quote visible page")) {
                let page = try await document.session.liveEnginePageReadout()
                try Task.checkCancellation()
                guard document.record.id == id else {
                    throw PersonalContentError.changedDocument
                }
                return .init(name: IDELanguageRunText.t("当前文档画面.jpg", "Visible document.jpg"),
                             bytes: page.page.pngData, image: true)
            }
        case .cad(let document) where record.kind == .cad3D:
            return .init(ownerID: id, title: IDELanguageRunText.t("引用所选对象", "Quote selection")) {
                let selection = document.assistantSelectionContext()
                guard !document.isClosed, !selection.isEmpty, !selection.truncated else { throw PersonalContentError.changedDocument }
                let context: [String: Any] = ["kind": "cad_selection", "project": id.uuidString,
                    "selection": selection.jsonObject(), "revision": document.revision, "model_sha256": document.modelSHA256,
                    "authority": "context only; verify the live selection before editing"]
                return .init(name: IDELanguageRunText.t("所选对象.json", "Selected objects.json"),
                             bytes: try JSONSerialization.data(withJSONObject: context, options: .sortedKeys),
                             locate: { !document.isClosed && document.assistantSelectionContext().observationKey == selection.observationKey })
            }
        case .media(let directory) where record.kind == .video:
            return .init(ownerID: id, title: IDELanguageRunText.t("引用所选片段", "Quote clip")) {
                let root = PersonalMediaFactory.mediaRoot(directory: directory)
                guard let session = try MediaV2Session.existingForAudioObservation(id: id, root: root),
                      !session.saving, !session.hasPendingSubmissions, !session.processingTool,
                      !session.multipleClipSelection, session.compoundEditorRoute == nil,
                      let selected = session.selectedClip else { throw PersonalContentError.changedDocument }
                let revision = session.project.revision
                let clip = selected.clip
                let start = clip.timelineRange.startSeconds, end = clip.timelineRange.endSeconds
                let context: [String: Any] = ["kind": "timeline_clip", "project": id.uuidString,
                    "revision": revision, "track": selected.track.id.uuidString, "clip": clip.id.uuidString,
                    "start_seconds": start, "end_seconds": end, "authority": "context only; verify revision before editing"]
                return .init(name: String(format: IDELanguageRunText.t("片段 %.2f–%.2f 秒.json", "Clip %.2f–%.2f s.json"), start, end),
                             bytes: try JSONSerialization.data(withJSONObject: context, options: .sortedKeys),
                             locate: { [weak session] in
                    guard let session, session.project.revision == revision, !session.saving,
                          !session.hasPendingSubmissions, !session.processingTool, !session.multipleClipSelection,
                          session.compoundEditorRoute == nil, let target = session.document.trackGraph.clip(id: clip.id) else { return false }
                    session.select(target.track, clip: target.clip)
                    session.scrub(start)
                    return true
                })
            }
        default: return nil
        }
    }

    /// Match the in-editor assistant button even when the request arrives
    /// through the shared toolbar or a direct open link.
    @MainActor private func presentAssistant() async {
        guard !preparingAssistant, !closing, isPresented else { return }
        let generation = presentationGeneration, id = record.id
        preparingAssistant = true
        defer { preparingAssistant = false }
        do {
            switch content {
            case .biology(let session):
                try await session.prepareVisibleSelectionForAssistant()
            case .chemistry(let session):
                guard await session.flushForClose() else { return }
            case .diagram(let model):
                await model.waitForIdle()
                guard !model.isSaving, model.failedBatch == nil else {
                    error = IDELanguageRunText.t("请先恢复图表中未保存的修改。", "Recover the unsaved diagram changes first.")
                    return
                }
            default: break
            }
            try Task.checkCancellation()
            guard isPresented, !closing, id == record.id, generation == presentationGeneration else { return }
            showingAssistant = true
        } catch is CancellationError { }
        catch {
            guard isPresented, id == record.id, generation == presentationGeneration else { return }
            self.error = error.localizedDescription
        }
    }
    private var showsInlineFocusBanner: Bool {
        switch content {
        case .canvas?, .electronics?, .printing?: false
        default: true
        }
    }

    @ViewBuilder private func inlineFocusBanner(_ notice: EditorFocusNotice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: notice.isDeletion ? "info.circle" : "scope")
                .foregroundStyle(notice.isDeletion ? Color.secondary : Color.accentColor)
            Text(notice.text).font(.caption).lineLimit(2)
            Spacer(minLength: 4)
            if notice.isDeletion {
                Button(IDELanguageRunText.t("刷新", "Refresh")) {
                    Task { await reloadFocusedSurface() }
                }
                .font(.caption).buttonStyle(.borderless)
                .accessibilityIdentifier("space.editor.changeFocus.refresh")
            }
            Button { changeFocusNotice = nil } label: {
                Image(systemName: "xmark").frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(IDELanguageRunText.t("关闭提示", "Dismiss"))
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(notice.isDeletion ? Color.yellow.opacity(0.12) : Color.accentColor.opacity(0.10))
        .accessibilityIdentifier("space.editor.changeFocus.banner")
    }

    @MainActor private func reloadFocusedSurface() async {
        refreshEditor()
        await applyInlineChangeFocus()
    }

    /// Applies a navigation hint only after re-checking the live editor model.
    /// Deleted targets never fall back to a neighbor or move the playhead.
    @MainActor private func applyInlineChangeFocus() async {
        appliedInlineFocusID = changeFocus?.id
        guard let changeFocus, changeFocus.matches(projectID: record.id), isPresented else {
            changeFocusNotice = nil
            return
        }
        let deletedText = StudioChangeFocus.deletedRefreshText(chinese: IDELanguageRunText.isChinese)
        switch content {
        case .media(let directory) where [.video, .image, .drawing].contains(record.kind):
            do {
                let session = try await PersonalMediaFactory.session(id: record.id, directory: directory)
                try await session.reload()
                guard !Task.isCancelled, isPresented, changeFocus.projectID == record.id else { return }
                switch StudioMediaFocus.resolve(focus: changeFocus, projectID: record.id, in: session.document) {
                case .clip(_, let clipID, let startSeconds):
                    guard let hit = session.document.trackGraph.clip(id: clipID) else { return }
                    session.select(hit.track, clip: hit.clip)
                    if session.project.kind == .video { session.scrub(startSeconds) }
                    changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
                case .track(let trackID, let startSeconds):
                    guard let track = session.document.trackGraph.track(trackID) else { return }
                    session.select(track)
                    if let startSeconds, session.project.kind == .video { session.scrub(startSeconds) }
                    changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
                case .layer(let layerID):
                    guard let layer = session.document.layers.first(where: { $0.id == layerID }) else { return }
                    session.select(layer)
                    session.fitCanvas()
                    changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
                case .deleted:
                    session.selectedClipID = nil
                    session.selectedClipIDs = []
                    changeFocusNotice = EditorFocusNotice(text: deletedText, isDeletion: true)
                case .summaryOnly:
                    changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
                case .mismatch:
                    changeFocusNotice = nil
                }
            } catch {
                changeFocusNotice = EditorFocusNotice(text: error.localizedDescription, isDeletion: true)
            }
        case .diagram(let model):
            await model.waitForIdle()
            guard !Task.isCancelled, !model.isClosed else { return }
            switch StudioDiagramFocus.resolve(focus: changeFocus, projectID: record.id, in: model.document) {
            case .element(let pageID, let elementID):
                if model.pageID != pageID { model.selectPage(pageID) }
                model.select(elementID)
                model.centerRequest = elementID
                changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
            case .page(let pageID):
                model.selectPage(pageID)
                changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
            case .deleted:
                model.selection = []
                changeFocusNotice = EditorFocusNotice(text: deletedText, isDeletion: true)
            case .summaryOnly:
                changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
            case .mismatch:
                changeFocusNotice = nil
            }
        case .music(let session):
            try? await session.reload()
            guard !Task.isCancelled, !session.isMIDIRecording else { return }
            switch StudioMusicFocus.resolve(focus: changeFocus, projectID: record.id, in: session.document) {
            case .clip(let trackID, let clipID, let sampleOffset):
                guard let clip = session.document.tracks.first(where: { $0.id == trackID })?.clips.first(where: { $0.id == clipID }) else { return }
                session.selectClip(clip)
                if let sampleOffset {
                    session.seek(to: Double(sampleOffset) / Double(session.document.tempoMap.sampleRate))
                }
                changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
            case .track(let trackID):
                session.selectTrack(trackID)
                changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
            case .deleted:
                changeFocusNotice = EditorFocusNotice(text: deletedText, isDeletion: true)
            case .summaryOnly:
                changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
            case .mismatch:
                changeFocusNotice = nil
            }
        case .cad(let document):
            switch changeFocus.surface {
            case .printing where record.kind == .cad3D:
                changeFocusNotice = nil
                if printPreparation?.focus?.id != changeFocus.id {
                    printPreparation = CADPrintRoute(document: document, owner: record.id, focus: changeFocus)
                }
            case .manufacturing where record.kind == .cad3D:
                changeFocusNotice = nil
                if camFocusRoute?.focus.id != changeFocus.id {
                    let directory = document.url.deletingLastPathComponent().appendingPathComponent("Manufacturing", isDirectory: true)
                    camFocusRoute = CAMFocusRoute(document: document, directory: directory, focus: changeFocus)
                }
            case .cad2D, .cad3D:
                switch StudioCADFocus.resolve(focus: changeFocus, projectID: record.id, in: document) {
                case .body(let id, _, let hidden):
                    if !hidden { document.focusForReview(.body(id)) }
                    let suffix = hidden
                        ? IDELanguageRunText.t("\n该零件当前已隐藏，可在对象列表中显示。", "\nThis part is hidden; show it in the Items panel.")
                        : ""
                    changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText + suffix, isDeletion: false)
                case .sketch(let id, _, _):
                    document.focusForReview(.sketch(id))
                    changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
                case .feature(let id, _, _):
                    document.focusForReview(.feature(id))
                    changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
                case .instance(let id, _, _, let hidden):
                    if !hidden { document.focusForReview(.instance(id)) }
                    changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
                case .drawingPage, .summaryOnly:
                    changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
                case .deleted:
                    changeFocusNotice = EditorFocusNotice(text: deletedText, isDeletion: true)
                case .mismatch:
                    changeFocusNotice = nil
                }
            default:
                changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
            }
        case .canvas, .electronics, .printing:
            changeFocusNotice = nil
        default:
            if changeFocus.targets.isEmpty, changeFocus.deletedCount > 0 {
                changeFocusNotice = EditorFocusNotice(text: deletedText, isDeletion: true)
            } else {
                changeFocusNotice = EditorFocusNotice(text: changeFocus.summaryText, isDeletion: false)
            }
        }
    }

    @MainActor private func revalidateInlineFocusIfNeeded() async {
        guard let changeFocus, appliedInlineFocusID == changeFocus.id,
              changeFocusNotice?.isDeletion == false else { return }
        let chinese = IDELanguageRunText.isChinese
        let deleted = StudioChangeFocus.deletedRefreshText(chinese: chinese)
        switch content {
        case .media(let directory) where [.video, .image, .drawing].contains(record.kind):
            let root = PersonalMediaFactory.mediaRoot(directory: directory)
            guard let session = try? MediaV2Session.existingForAudioObservation(id: record.id, root: root) else { return }
            if case .deleted = StudioMediaFocus.resolve(focus: changeFocus, projectID: record.id, in: session.document) {
                changeFocusNotice = EditorFocusNotice(text: deleted, isDeletion: true)
            }
        case .diagram(let model):
            if case .deleted = StudioDiagramFocus.resolve(focus: changeFocus, projectID: record.id, in: model.document) {
                changeFocusNotice = EditorFocusNotice(text: deleted, isDeletion: true)
            }
        case .music(let session):
            if case .deleted = StudioMusicFocus.resolve(focus: changeFocus, projectID: record.id, in: session.document) {
                changeFocusNotice = EditorFocusNotice(text: deleted, isDeletion: true)
            }
        case .cad(let document) where changeFocus.surface == .cad2D || changeFocus.surface == .cad3D:
            if StudioCADFocus.resolve(focus: changeFocus, projectID: record.id, in: document).isDeleted {
                changeFocusNotice = EditorFocusNotice(text: deleted, isDeletion: true)
            }
        default: break
        }
    }

    @MainActor private func refreshEditor() {
        switch content {
        case .diagram(let model):
            model.flushPendingInk(); model.reload()
        case .canvas(let store):
            Task { await store.refreshFromHost() }
        case .meeting(let session): Task { await session.refresh() }
        case .chemistry(let session): Task { await session.refreshFromHost() }
        case .biology(let session):
            Task {
                do { try await session.refreshFromHost() }
                catch is CancellationError { }
                catch { session.workbenchModel.notice = error.localizedDescription }
            }
        case .latex(let session): Task { await session.refresh() }
        case .geography(let session, let owner): Task { try? await session.refresh(owner) }
        default: break // These process-owned sessions are already observed.
        }
    }
    @MainActor private func dismissAfterClosing() {
        presentationGeneration = UUID()
        fileUsage?.release(); fileUsage = nil
        dismiss()
    }
    @MainActor private func authorizeAssistantDeparture() async -> Bool {
        let id = record.id, generation = presentationGeneration
        do {
            return try await DocumentAssistantLeaveBindings.studio(record: record, environment: environment,
                coordinator: assistantLeave, isStillCurrent: {
                    record.id == id && presentationGeneration == generation && isPresented
                })
        } catch { self.error = error.localizedDescription; return false }
    }
    @MainActor private func authorizeEditorDeparture() async -> Bool {
        let id = record.id, generation = presentationGeneration
        if case .meeting(let session) = content {
            guard await recordingLeave.authorize(session: session, isStillCurrent: {
                record.id == id && presentationGeneration == generation && isPresented
            }) else { return false }
        }
        guard await authorizeAssistantDeparture() else { return false }
        guard case .printing(let session) = content else { return true }
        if session.isEditing {
            printPreparationError = IDELanguageRunText.t("正在更新打印盘，请稍后再退出。", "The plate is updating. Try closing again shortly.")
            return false
        }
        let revision = session.document.revision
        let dirty = session.hasUnsavedSettings
        guard dirty || session.isBusy else { return true }
        let decision = await printLeave.ask(busy: session.isBusy)
        guard record.id == id, generation == presentationGeneration, isPresented, !session.isEditing else { return false }
        if decision == .continueSlicing {
            // Let the first plate commit its captured draft before releasing the editor.
            guard !session.hasUnsavedSettings else {
                printPreparationError = IDELanguageRunText.t("打印设置尚未保存，请在首盘检查结束后再退出。", "Print settings are still unsaved. Try closing after the first plate check.")
                return false
            }
            return true
        }
        guard !session.isBusy, dirty, revision == session.document.revision else { return false }
        switch decision {
        case .discard: session.discardUnsavedSettings()
        case .save:
            do { try await session.saveSettingsForClose() }
            catch { printPreparationError = error.localizedDescription; return false }
        default: return false
        }
        return isPresented && record.id == id && generation == presentationGeneration && !session.hasUnsavedSettings
    }
    @MainActor private func finish() async {
        guard !closing else { return }
        closing = true; defer { closing = false }
        guard await authorizeEditorDeparture() else { return }
        switch content {
        case .media(let directory):
            do { try await PortableMediaOriginal.flush(record: record, directory: directory) }
            catch { self.error = error.localizedDescription; return }
        case .diagram(let model): guard await model.closeIfSaved() else { return }
        case .manufacturing(let model):
            do { try model.saveDraft() } catch { model.report(error); return }
        case .text(let document): guard await document.close() else { return }
        case .chemistry(let session): guard await session.flushForClose() else { return }
        case .biology(let session):
            guard await session.flushForClose() else {
                error = session.diagnostic ?? IDELanguageRunText.t("未能确认工程已保存。", "Couldn’t verify the saved project.")
                return
            }
            await session.close()
        case .latex(let session): guard await session.flushForClose() else {return}
        case .electronics(let session): guard await session.flushForClose() else { return }
        case .geography(let session, let owner):
            if let continued = assistantLeave.continuedSnapshot,
               continued.documentID == record.id,
               environment.conversationCenter.documentAssistantWorkIsOutstanding(continued),
               await session.endPresentationKeepingModelWork(owner) {
                // The same service still owns its lease and pending commit.
                // This ends only presentation, and makes no save-success claim.
            } else { guard await session.flushForClose(owner) else { return } }
        case .cad(let document):
            do { try await CADSimulationSessions.close(document:document) }
            catch { self.error = error.localizedDescription; return }
            if document.hasUnsavedChanges {
                let saved = await document.save()
                guard saved.succeeded else { error = saved.error; return }
            }
            document.close()
        default: break
        }
        dismissAfterClosing()
    }
}

private struct PersonalFilePreview: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { url as NSURL }
    }
}
#endif
