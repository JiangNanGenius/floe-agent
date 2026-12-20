#if canImport(UIKit)
import SwiftUI
import PDFKit
import Combine
import FloeCore

/// PDF points measured from the top-left, with one-based page numbers.
struct PDFReadingDestination:Equatable {let page:Int;let x:Double;let y:Double}

extension Notification.Name {
    /// Posted after any PDF tool commits a document, so an open reader can
    /// refresh in near-real-time instead of waiting for its poll interval.
    static let floePDFDocumentDidChange = Notification.Name("org.floeagent.pdf-document-did-change")
}

/// Both presentation sizes share one document and reading position. The
/// document is never decoded as text and PDF passwords never leave this view.
@MainActor
final class PDFReadingSession: ObservableObject {
    @Published var document: PDFDocument?
    @Published var error: String?
    @Published var locked = false
    @Published var fullScreen = false
    @Published var destination:PDFReadingDestination?
    weak var activeView: PDFView?
    var pageIndex = 0
    var pagePoint = CGPoint.zero
    var zoomRelativeToFit: CGFloat?
    private var modificationDate: Date?
    private var byteCount: Int?
    private var loadedURL:URL?
    @Published private(set) var searchDocumentReady=false
    @Published private(set) var sourceSHA256 = ""
    @Published private(set) var currentPage = 1
    @Published private(set) var selectedPage: Int?
    @Published private(set) var selectedText = ""
    @Published private(set) var selectedBounds: [Double]?
    @Published private(set) var hasSelection = false
    private var viewObservers = Set<AnyCancellable>()

    struct SearchKey: Hashable { var query: String; var matchCase: Bool; var revision: UUID }
    @Published var searchVisible = false
    @Published var searchQuery = ""
    @Published var searchMatchCase = false
    @Published private(set) var searchBusy = false
    @Published private(set) var searchCount = 0
    @Published private(set) var searchIndex = -1
    @Published private(set) var searchCapped = false
    @Published private(set) var searchFailure: String?
    @Published private(set) var searchRevision = UUID()
    @Published private(set) var searchNavigation = UUID()
    @Published var documentRevision = UUID()
    private(set) var searchMatches = [PDFSelection]()
    private var searchDocument: PDFDocument?
    private var searchObservers = Set<AnyCancellable>()
    private var activeSearchKey: SearchKey?
    private var searchReadValidation:(() throws -> Void)?
    static let maximumSearchMatches = 1000
    var searchKey: SearchKey { .init(query: searchVisible ? searchQuery : "", matchCase: searchMatchCase, revision: documentRevision) }
    var selectedSearchMatch: PDFSelection? { searchMatches.indices.contains(searchIndex) ? searchMatches[searchIndex] : nil }

    func clearSearch() {
        // Clear identity before cancelling: synchronous or queued old hits
        // cannot attach themselves to the next query or another PDF.
        let previous = searchDocument
        searchDocument = nil; activeSearchKey = nil; searchObservers.removeAll()
        if let previous { try? withPDFExceptionGuard { previous.cancelFindString() } }
        searchBusy = false; searchMatches = []; searchCount = 0; searchIndex = -1
        searchCapped = false; searchFailure = nil; searchRevision = UUID()
    }
    func closeSearch() { searchVisible = false; searchQuery = ""; clearSearch() }
    func beginSearch() {
        let key = searchKey
        do {try searchReadValidation?()} catch {clearSearch();searchFailure=error.localizedDescription;return}
        guard activeSearchKey != key || searchDocument == nil else { return }
        clearSearch()
        guard searchVisible, !key.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let document, !locked, error == nil, searchDocumentReady else { return }
        guard key.query.utf16.count <= 1024 else {
            searchFailure = IDELanguageRunText.t("搜索内容过长", "Search text is too long"); return
        }
        do {
            // PDFKit's public asynchronous find stays on the reader's main
            // run loop. A separate copied document fences late notifications;
            // no UI-owned PDF object is transferred to a worker thread.
            let copied = try withPDFExceptionGuard { document.copy() as? PDFDocument }
            guard let copied, copied !== document, !copied.isLocked else {
                searchFailure = IDELanguageRunText.t("暂时无法搜索此 PDF", "This PDF cannot be searched right now"); return
            }
            searchDocument = copied; activeSearchKey = key; searchBusy = true
            NotificationCenter.default.publisher(for: .PDFDocumentDidFindMatch, object: copied)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] notice in
                    MainActor.assumeIsolated { self?.receiveSearchMatch(notice) }
                }.store(in: &searchObservers)
            NotificationCenter.default.publisher(for: .PDFDocumentDidEndFind, object: copied)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] notice in
                    MainActor.assumeIsolated { self?.finishSearch(notice) }
                }.store(in: &searchObservers)
            try withPDFExceptionGuard { copied.beginFindString(key.query, withOptions: key.matchCase ? [.literal] : [.literal, .caseInsensitive]) }
        } catch {
            clearSearch(); searchFailure = error.localizedDescription
        }
    }
    private func receiveSearchMatch(_ notice: Notification) {
        guard let searched = notice.object as? PDFDocument, searched === searchDocument,
              activeSearchKey == searchKey, searchMatches.count < Self.maximumSearchMatches,
              let found = notice.userInfo?["PDFDocumentFoundSelection"] as? PDFSelection,
              let document else { return }
        do {
            try searchReadValidation?()
            let result = try withPDFExceptionGuard { () -> PDFSelection? in
                let result = PDFSelection(document: document)
                var pieces = 0
                for page in found.pages {
                    let index = searched.index(for: page)
                    guard index != NSNotFound, let target = document.page(at: index) else { continue }
                    for part in 0..<found.numberOfTextRanges(on: page) {
                        let range = found.range(at: part, on: page)
                        guard range.location != NSNotFound, range.length > 0,
                              range.location <= target.numberOfCharacters,
                              range.length <= target.numberOfCharacters - range.location,
                              let selection = target.selection(for: range) else { continue }
                        result.add(selection); pieces += 1
                    }
                }
                guard pieces > 0 else { return nil }
                result.color = UIColor.systemYellow.withAlphaComponent(0.35)
                return result
            }
            guard let result else { return }
            searchMatches.append(result); searchCount = searchMatches.count
            if searchIndex < 0 { searchIndex = 0; searchNavigation = UUID() }
            if searchCount == 1 || searchCount.isMultiple(of: 32) { searchRevision = UUID() }
            if searchCount == Self.maximumSearchMatches {
                searchCapped = true; searchBusy = false; searchRevision = UUID()
                try withPDFExceptionGuard { searched.cancelFindString() }
            }
        } catch {
            clearSearch(); searchFailure = error.localizedDescription
        }
    }
    private func finishSearch(_ notice: Notification) {
        guard let searched = notice.object as? PDFDocument, searched === searchDocument,
              activeSearchKey == searchKey else { return }
        searchBusy = false; searchRevision = UUID()
    }
    func moveSearch(_ step: Int) {
        guard !searchMatches.isEmpty else { return }
        do {try searchReadValidation?()} catch {clearSearch();searchFailure=error.localizedDescription;return}
        searchIndex = (max(0, searchIndex) + step % searchMatches.count + searchMatches.count) % searchMatches.count
        searchRevision = UUID(); searchNavigation = UUID()
    }

    func capture() {
        guard let view = activeView, let document, view.document === document,
              let page = view.currentPage else { return }
        pageIndex = document.index(for: page)
        pagePoint = view.currentDestination?.point ?? .zero
        let fit=view.scaleFactorForSizeToFit
        let zoom=view.scaleFactor/fit
        zoomRelativeToFit=fit.isFinite && fit>0 && zoom.isFinite && zoom>0 ? zoom:nil
    }

    func attach(view: PDFView) {
        if activeView !== view { viewObservers.removeAll() }
        activeView = view
        guard viewObservers.isEmpty else { return }
        NotificationCenter.default.publisher(for: .PDFViewSelectionChanged, object: view)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    guard let self, let view, self.activeView === view else { return }
                    self.updateSelection(view.currentSelection)
                }
            }.store(in: &viewObservers)
        NotificationCenter.default.publisher(for: .PDFViewPageChanged, object: view)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    guard let self, let view, self.activeView === view else { return }
                    self.capture()
                    self.updateCurrentPage(view.currentPage)
                }
            }.store(in: &viewObservers)
        updateCurrentPage(view.currentPage)
        updateSelection(view.currentSelection)
    }

    private func updateCurrentPage(_ page: PDFPage?) {
        guard let document, let page else { return }
        let index = document.index(for: page)
        if index != NSNotFound { currentPage = index + 1 }
    }

    private func updateSelection(_ selection: PDFSelection?) {
        guard let document, activeView == nil || activeView?.document === document else {
            selectedText = ""; selectedBounds = nil; selectedPage = nil; hasSelection = false; return
        }
        let text = selection?.string ?? ""
        let firstPage = selection?.pages.first
        let captured = selection.flatMap { try? StudioPDFSelection.capture(selection: $0, in: document, sourceSHA256: sourceSHA256, revision: documentRevision) }
        selectedText = text
        if let firstPage {
            let index = document.index(for: firstPage)
            selectedPage = index == NSNotFound ? nil : index + 1
        } else {
            selectedPage = nil
        }
        selectedBounds = captured?.bounds
        hasSelection = captured != nil
    }

    /// Binds a copy action to the exact loaded bytes and reader generation.
    var copyBinding: StudioPDFCopyBinding? {
        guard let document, !locked, error == nil, !sourceSHA256.isEmpty else { return nil }
        return StudioPDFCopyBinding(sourceSHA256: sourceSHA256, revision: documentRevision, pageCount: document.pageCount)
    }

    /// Refuses a copy whose reading revision was replaced or reloaded, even if
    /// the replacement at the same path has the same page count.
    func validateCopyBinding(_ binding: StudioPDFCopyBinding) throws {
        try searchReadValidation?()
        guard let document, !locked, error == nil else { throw StudioPDFError.lockedDocument }
        if let view = activeView, view.document !== document { throw StudioPDFError.revisionChanged }
        try binding.validate(currentSHA256: sourceSHA256, currentRevision: documentRevision,
                             currentPageCount: document.pageCount)
    }

    /// Captures the live text selection when present, otherwise the visible
    /// page. Revalidates the host's read authority at capture time.
    func currentCapture() throws -> StudioPDFSelection {
        try searchReadValidation?()
        guard let document, !locked, error == nil else { throw StudioPDFError.lockedDocument }
        if let view = activeView {
            guard view.document === document else { throw StudioPDFError.revisionChanged }
            if let selection = view.currentSelection {
                do { return try StudioPDFSelection.capture(selection: selection, in: document, sourceSHA256: sourceSHA256, revision: documentRevision) }
                catch StudioPDFError.emptySelection { }
            }
        }
        var visibleIndex: Int?
        if let view = activeView, let current = view.currentPage {
            let index = document.index(for: current)
            if index != NSNotFound { visibleIndex = index }
        }
        let fallbackIndex = visibleIndex ?? min(max(0, pageIndex), max(0, document.pageCount - 1))
        guard let page = document.page(at: fallbackIndex) else {
            throw StudioPDFError.invalidPage
        }
        return try StudioPDFSelection.capturePage(page, in: document, sourceSHA256: sourceSHA256, revision: documentRevision)
    }

    func pageSnapshot() throws -> Data? {
        try searchReadValidation?()
        guard let document, !locked else { return nil }
        if let view = activeView, view.document !== document { throw StudioPDFError.revisionChanged }
        guard let page = activeView?.currentPage ?? document.page(at: currentPage - 1) else { return nil }
        return try StudioPDFPageSnapshot.jpeg(page: page)
    }

    func load(_ url: URL, force: Bool = false, validateRead: (() throws -> Void)? = nil) async {
        searchReadValidation=validateRead
        if force || loadedURL != url {clearSearch();searchDocumentReady=false}
        do {
            try validateRead?()
            var freshURL = url
            freshURL.removeAllCachedResourceValues()
            let info = try freshURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            guard force || loadedURL != url || document == nil || info.contentModificationDate != modificationDate
                    || info.fileSize != byteCount else { return }
            guard (info.fileSize ?? 0) <= 64 * 1024 * 1024 else {
                throw CocoaError(.fileReadTooLarge)
            }
            clearSearch();searchDocumentReady=false
            // Read bytes off the main thread, but build the document on the
            // MainActor: this PDFDocument is owned by PDFView and must never
            // migrate threads (the previous background-built handoff was a
            // top crash candidate). Tool edits use separate, gated documents.
            let bytes = try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
            try Task.checkCancellation()
            let loaded = try withPDFExceptionGuard { PDFDocument(data: bytes) }
            guard let loaded else { throw CocoaError(.fileReadCorruptFile) }
            let digest = FloeDigest.sha256Hex(bytes)
            capture()
            clearSearch()
            documentRevision = UUID()
            modificationDate = info.contentModificationDate
            byteCount = info.fileSize
            error = nil
            locked = loaded.isLocked
            document = loaded
            sourceSHA256 = digest
            selectedText = ""; selectedBounds = nil; selectedPage = nil; hasSelection = false
            currentPage = min(max(1, pageIndex + 1), max(1, loaded.pageCount))
            loadedURL=url;searchDocumentReady=true
        } catch is CancellationError {
        } catch {
            clearSearch();searchDocumentReady=false
            self.error = error.localizedDescription
        }
    }
}

struct InlinePDFReader: View {
    let url: URL
    var validateRead: (() throws -> Void)? = nil
    var destination:PDFReadingDestination? = nil
    var onSource:(@MainActor (Int,Double,Double)->Void)? = nil
    /// Optional workspace/Space host wiring for the PDF assistant and
    /// non-destructive annotation/form copies. Nil keeps the plain reader.
    var host: StudioPDFHostContext? = nil
    @StateObject private var session = PDFReadingSession()
    @State private var expanded = false
    @State private var password = ""
    @State private var wrongPassword = false
    @State private var activeCopy: StudioPDFCopyDestination?
    @State private var activeCopyURL: URL?
    @State private var preparingAssistant = false
    @State private var assistantSheet: StudioPDFAssistantSheetRequest?
    @State private var copyRequest: StudioPDFCopyRequest?
    @State private var creatingCopy = false
    @State private var actionError: String?

    private var displayedURL: URL { activeCopyURL ?? url }
    private var activeHost: StudioPDFHostContext? {
        guard let host else { return nil }
        return activeCopy.map { host.forCopy($0) } ?? host
    }
    private var displayedValidateRead: (() throws -> Void)? {
        if activeCopyURL != nil {
            return { try host?.validateRead?() }
        }
        return validateRead
    }

    var body: some View {
        reader(inFullScreen: false)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    searchButton
                    assistantButton
                    copyMenu
                    Button {
                        session.capture()
                        session.fullScreen = true
                        expanded = true
                    } label: {
                        Label("pdf.reader.expand", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    .disabled(session.document == nil || session.locked)
                    .accessibilityIdentifier("pdf.reader.expand")
                }
            }
            .task(id: displayedURL) {
                session.destination=destination
                await session.load(displayedURL, force: true, validateRead: displayedValidateRead)
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { break }
                    await session.load(displayedURL, validateRead: displayedValidateRead)
                }
            }
            .onChange(of:destination) {_,value in session.destination=value}
            .safeAreaInset(edge: .top, spacing: 0) {
                if let activeCopy {
                    HStack(spacing: 8) {
                        Image(systemName: "doc.badge.checkmark").foregroundStyle(.tint)
                        Text(copyBanner(activeCopy)).font(.caption).lineLimit(2)
                        Spacer(minLength: 4)
                        Button(IDELanguageRunText.t("查看原件", "View Original")) { showOriginal() }
                            .font(.caption).buttonStyle(.bordered)
                            .frame(minHeight: FloeTheme.minimumTarget)
                            .accessibilityIdentifier("pdf.reader.copy.showOriginal")
                    }
                    .padding(.horizontal, 12).padding(.vertical, 4).background(.bar)
                }
            }
            .overlay(alignment:.bottomTrailing) {
                if let onSource,session.document != nil,!session.locked {
                    Button(IDELanguageRunText.t("定位到源码","Locate source"),systemImage:"text.line.first.and.arrowtriangle.forward") {
                        do {
                            try withPDFExceptionGuard {
                                guard let view=session.activeView,let document=session.document,
                                      let page=view.page(for:CGPoint(x:view.bounds.midX,y:view.bounds.midY),nearest:true) else {return}
                                let point=view.convert(CGPoint(x:view.bounds.midX,y:view.bounds.midY),to:page),box=page.bounds(for:.mediaBox)
                                onSource(document.index(for:page)+1,point.x-box.minX,box.maxY-point.y)
                            }
                        } catch {session.error=error.localizedDescription}
                    }.buttonStyle(.bordered).padding(12).accessibilityIdentifier("latex.pdf.source")
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .floePDFDocumentDidChange)) { notification in
                guard let changed = notification.object as? URL, changed == displayedURL else { return }
                Task { await session.load(displayedURL, force: true, validateRead: displayedValidateRead) }
            }
            .sheet(item: $assistantSheet) { sheet in
                if let environment = activeHost?.environment {
                    NavigationStack {
                        ThreadDetailView(conversationID: sheet.conversationID, center: environment.conversationCenter, embedded: true)
                            .navigationTitle(IDELanguageRunText.t("PDF 助手", "PDF Assistant"))
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    EditorAssistantCloseButton(accessibilityID: "pdf.reader.assistant.done") { assistantSheet = nil }
                                }
                            }
                    }
                }
            }
            .sheet(item: $copyRequest) { request in
                StudioPDFCopySheet(request: request, session: session,
                                   fallbackPage: session.currentPage, fallbackBounds: session.selectedBounds,
                                   busy: creatingCopy) { text in
                    Task { await createCopy(request, text: text) }
                }
            }
            .alert(IDELanguageRunText.t("PDF 操作未完成", "PDF Action Incomplete"),
                   isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
                Button(IDELanguageRunText.t("好", "OK"), role: .cancel) {}
            } message: { Text(actionError ?? "") }
            .fullScreenCover(isPresented: $expanded, onDismiss: { password = ""; session.fullScreen = false }) {
                NavigationStack {
                    reader(inFullScreen: true)
                        .navigationTitle(displayedURL.lastPathComponent)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItemGroup(placement: .topBarLeading) { searchButton; assistantButton; copyMenu }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("action.done") {
                                    session.capture()
                                    session.fullScreen = false
                                    expanded = false
                                }
                                .accessibilityIdentifier("pdf.reader.collapse")
                            }
                        }
                }
            }
    }

    @ViewBuilder private var assistantButton: some View {
        if let host = activeHost, host.canAskAssistant {
            Button {
                Task { await askAssistant() }
            } label: {
                if preparingAssistant { ProgressView().controlSize(.small) }
                else { Label(IDELanguageRunText.t("询问助手", "Ask Assistant"), systemImage: "sparkles") }
            }
            .disabled(session.document == nil || session.locked || preparingAssistant)
            .accessibilityLabel(IDELanguageRunText.t("询问助手", "Ask Assistant"))
            .accessibilityIdentifier("pdf.reader.askAssistant")
        }
    }

    @ViewBuilder private var copyMenu: some View {
        if let host = activeHost, host.canCreateCopy {
            Menu {
                Button(IDELanguageRunText.t("高亮选区副本", "Highlight Selection Copy")) {
                    startCopy(mode: .highlight, page: session.currentPage, bounds: session.selectedBounds, inline: true)
                }.disabled(!session.hasSelection)
                Button(IDELanguageRunText.t("便签副本…", "Note Copy…")) {
                    startCopy(mode: .note, page: session.selectedPage ?? session.currentPage, bounds: session.selectedBounds)
                }.disabled(!session.hasSelection)
                Button(IDELanguageRunText.t("文本框副本…", "Text Box Copy…")) {
                    startCopy(mode: .freeText, page: session.selectedPage ?? session.currentPage, bounds: session.selectedBounds)
                }.disabled(!session.hasSelection)
                Divider()
                Button(IDELanguageRunText.t("填写表单副本…", "Fill Form Copy…")) {
                    startCopy(mode: .form, page: session.currentPage, bounds: nil)
                }
            } label: {
                Label(IDELanguageRunText.t("批注与填表副本", "Annotate & Fill Copy"), systemImage: "doc.badge.plus")
            }
            .disabled(session.document == nil || session.locked || creatingCopy)
            .accessibilityIdentifier("pdf.reader.copyMenu")
        }
    }

    private func startCopy(mode: StudioPDFCopyRequest.Mode, page: Int, bounds: [Double]?, inline: Bool = false) {
        guard let binding = session.copyBinding else {
            actionError = StudioPDFError.revisionChanged.localizedDescription
            return
        }
        let request = StudioPDFCopyRequest(mode: mode, page: page, bounds: bounds, binding: binding)
        if inline {
            Task { await createCopy(request, text: "") }
        } else {
            copyRequest = request
        }
    }

    private func copyBanner(_ destination: StudioPDFCopyDestination) -> String {
        switch destination {
        case .workspace(let path):
            return IDELanguageRunText.t("已打开副本：\((path as NSString).lastPathComponent)，原件未修改",
                                        "Opened copy: \((path as NSString).lastPathComponent). Original unchanged.")
        case .library:
            return IDELanguageRunText.t("已打开新文件副本，原件未修改", "Opened a new file copy. Original unchanged.")
        }
    }

    private func showOriginal() {
        session.capture()
        activeCopy = nil
        activeCopyURL = nil
    }

    @MainActor private func askAssistant() async {
        guard !preparingAssistant, let host = activeHost, let environment = host.environment else { return }
        preparingAssistant = true
        defer { preparingAssistant = false }
        do {
            let capture = try session.currentCapture()
            let image = try session.pageSnapshot()
            let center = host.center ?? environment.workspaceCenter
            let conversation = try await StudioPDFReaderWorkflow.askAssistant(
                capture: capture, pageImage: image, host: host, center: center, environment: environment)
            assistantSheet = StudioPDFAssistantSheetRequest(conversationID: conversation)
        } catch { actionError = error.localizedDescription }
    }

    @MainActor private func createCopy(_ request: StudioPDFCopyRequest, text: String) async {
        guard !creatingCopy, let host = activeHost, let environment = host.environment else { return }
        creatingCopy = true
        defer { creatingCopy = false }
        do {
            try session.validateCopyBinding(request.binding)
            let center = host.center ?? environment.workspaceCenter
            let destination: StudioPDFCopyDestination
            switch request.mode {
            case .highlight:
                guard let selection = try? session.currentCapture(), !selection.isWholePage else { throw StudioPDFError.emptySelection }
                destination = try await StudioPDFReaderWorkflow.createAnnotatedCopy(
                    url: displayedURL, host: host, center: center, environment: environment,
                    annotations: [.highlight(selection)], expectedSourceSHA256: request.binding.sourceSHA256)
            case .note, .freeText:
                let draft: StudioPDFAnnotationDraft
                if let bounds = request.bounds {
                    draft = StudioPDFAnnotationDraft(kind: request.mode.annotationKind, page: request.page, bounds: bounds, text: text)
                } else {
                    let selection = try session.currentCapture()
                    draft = request.mode == .note ? .note(on: selection, text: text) : .freeText(on: selection, text: text)
                }
                destination = try await StudioPDFReaderWorkflow.createAnnotatedCopy(
                    url: displayedURL, host: host, center: center, environment: environment,
                    annotations: [draft], expectedSourceSHA256: request.binding.sourceSHA256)
            case .form:
                destination = try await StudioPDFReaderWorkflow.createFilledCopy(
                    url: displayedURL, host: host, center: center, environment: environment,
                    fillsJSON: text, expectedSourceSHA256: request.binding.sourceSHA256)
            }
            copyRequest = nil
            session.capture()
            activeCopyURL = try StudioPDFReaderWorkflow.openCopy(destination, host: host, center: center)
            activeCopy = destination
        } catch { actionError = error.localizedDescription }
    }

    private var searchButton: some View {
        Button {
            if session.searchVisible { session.closeSearch() } else { session.searchVisible = true }
        } label: {
            Label(IDELanguageRunText.t("搜索 PDF", "Search PDF"), systemImage: "magnifyingglass")
        }
        .disabled(session.document == nil || session.locked || !session.searchDocumentReady)
        .accessibilityIdentifier("pdf.reader.search")
    }
    private var searchBar: some View {
        VStack(spacing: 4) {
            HStack {
                TextField(IDELanguageRunText.t("搜索 PDF", "Search PDF"), text: $session.searchQuery)
                    .textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search).onSubmit { session.beginSearch() }
                    .accessibilityIdentifier("pdf.reader.search.query")
                Menu {
                    Toggle(IDELanguageRunText.t("匹配大小写", "Match case"), isOn: $session.searchMatchCase)
                } label: { Image(systemName: "textformat") }
                    .accessibilityLabel(IDELanguageRunText.t("搜索选项", "Search options"))
                Button { session.closeSearch() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel(IDELanguageRunText.t("结束搜索", "Close search"))
                    .accessibilityIdentifier("pdf.reader.search.close")
            }
            HStack {
                Button { session.moveSearch(-1) } label: { Image(systemName: "chevron.up") }
                    .disabled(session.searchCount == 0).accessibilityLabel(IDELanguageRunText.t("上一个结果", "Previous match"))
                    .accessibilityIdentifier("pdf.reader.search.previous")
                if session.searchBusy { ProgressView().controlSize(.mini) }
                Text(searchStatus).font(.caption).monospacedDigit().lineLimit(2)
                    .accessibilityIdentifier("pdf.reader.search.status")
                Button { session.moveSearch(1) } label: { Image(systemName: "chevron.down") }
                    .disabled(session.searchCount == 0).accessibilityLabel(IDELanguageRunText.t("下一个结果", "Next match"))
                    .accessibilityIdentifier("pdf.reader.search.next")
                Spacer(minLength: 0)
            }.buttonStyle(.borderless)
        }.padding(.horizontal, 10).padding(.vertical, 6)
    }
    private var searchStatus: String {
        if let failure = session.searchFailure { return failure }
        if session.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return IDELanguageRunText.t("输入要查找的内容", "Enter text to find") }
        if session.searchCount > 0 {
            let count = String(session.searchIndex + 1) + " / " + String(session.searchCount)
            return session.searchCapped ? count + IDELanguageRunText.t("（前 1000 个）", " (first 1000)") : count
        }
        return session.searchBusy ? IDELanguageRunText.t("正在搜索…", "Searching…") : IDELanguageRunText.t("未找到结果", "No matches")
    }
    private func reader(inFullScreen: Bool) -> some View {
        VStack(spacing: 0) {
            if session.searchVisible, session.document != nil, !session.locked { searchBar; Divider() }
            readerContent(inFullScreen: inFullScreen)
        }
        .task(id: session.searchKey) {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard !Task.isCancelled else { return }
            session.beginSearch()
        }
        .onChange(of: session.searchQuery) { _, _ in session.clearSearch() }
        .onChange(of: session.searchMatchCase) { _, _ in session.clearSearch() }
        .onDisappear { if inFullScreen == session.fullScreen { session.clearSearch() } }
    }
    @ViewBuilder private func readerContent(inFullScreen: Bool) -> some View {
        if let error = session.error {
            ContentUnavailableView {
                Label("inspector.preview.error", systemImage: "exclamationmark.triangle")
            } description: { Text(error) } actions: {
                Button("pdf.reader.retry") { Task { await session.load(displayedURL, force: true, validateRead: displayedValidateRead) } }
            }
        } else if session.locked {
            VStack(spacing: 16) {
                Image(systemName: "lock.doc").font(.largeTitle)
                SecureField("pdf.reader.password", text: $password)
                    .textFieldStyle(.roundedBorder)
                if wrongPassword { Text("pdf.reader.wrong_password").foregroundStyle(.red) }
                Button("pdf.reader.unlock") {
                    let value = password
                    password = ""
                    let unlocked = (try? withPDFExceptionGuard { session.document?.unlock(withPassword: value) == true }) ?? false
                    wrongPassword = !unlocked
                    session.locked = !unlocked
                    if unlocked { session.documentRevision = UUID() }
                }.buttonStyle(.borderedProminent)
            }.padding().frame(maxWidth: 360)
        } else if session.document != nil {
            PDFReadingSurface(session: session, presentationID: inFullScreen)
                .accessibilityIdentifier("pdf.reader.document")
        } else {
            ProgressView("inspector.preview.loading")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

final class ReadingPDFView: PDFView {
    var restoreViewport: ((ReadingPDFView) -> Void)?
    var resizeViewport: ((ReadingPDFView, CGFloat, PDFDestination?) -> Void)?
    private var laidOutSize: CGSize?
    private var laidOutFit: CGFloat?
    private var layingOut = false
    override func layoutSubviews() {
        guard !layingOut else { return }
        layingOut = true
        defer { layingOut = false }
        // The fit already reflects the incoming bounds by layout time. Keep
        // the preceding layout's fit so a manual zoom retains its meaning.
        let resized = laidOutSize.map { $0 != bounds.size } ?? false
        let zoom = autoScales ? 1 : laidOutFit.map { scaleFactor / $0 }
        let position = resized ? currentDestination : nil
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if let restore = restoreViewport {
            restoreViewport = nil
            restore(self)
        } else if resized, let zoom, zoom.isFinite, zoom > 0 {
            resizeViewport?(self, zoom, position)
        }
        laidOutSize = bounds.size
        let fit = scaleFactorForSizeToFit
        laidOutFit = fit.isFinite && fit > 0 ? fit : nil
    }
}

struct PDFReadingSurface: UIViewRepresentable {
    @ObservedObject var session: PDFReadingSession
    let presentationID: Bool

    func makeUIView(context: Context) -> ReadingPDFView {
        let view = ReadingPDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .secondarySystemBackground
        return view
    }

    func updateUIView(_ view: ReadingPDFView, context: Context) {
        guard presentationID == session.fullScreen else { return }
        let changed = view.document !== session.document
        let restored = session.activeView !== view
        if !changed && !restored {
            applyDestination(view,coordinator:context.coordinator)
            applySearch(view,coordinator:context.coordinator,restored:false)
            return
        }
        view.document = session.document
        if changed {context.coordinator.lastDestination=nil;context.coordinator.searchRevision=nil;context.coordinator.searchNavigation=nil}
        let coordinator=context.coordinator,expectedDocument=session.document,revision=session.documentRevision
        coordinator.presentationID = presentationID
        session.attach(view: view)
        view.resizeViewport = { [weak session] rendered, zoom, position in
            guard let session, presentationID == session.fullScreen, session.activeView === rendered,
                  session.documentRevision == revision, rendered.document === expectedDocument else { return }
            do {
                try withPDFExceptionGuard {
                    let fit = rendered.scaleFactorForSizeToFit
                    if abs(zoom - 1) > 0.02, fit.isFinite, fit > 0, (fit * zoom).isFinite {
                        rendered.autoScales = false
                        rendered.scaleFactor = min(rendered.maxScaleFactor, max(rendered.minScaleFactor, fit * zoom))
                    } else { rendered.autoScales = true }
                    if let position, position.page?.document === expectedDocument { rendered.go(to: position) }
                }
            } catch { session.error = error.localizedDescription }
        }
        // SwiftUI can supply the final bounds after updateUIView. Restore once
        // at a real layout boundary; search-result batches must not reset zoom.
        view.restoreViewport = { [weak session] rendered in
            guard let session,presentationID==session.fullScreen,session.activeView === rendered,
                  session.documentRevision==revision,rendered.document === expectedDocument else {return}
            do {
                try withPDFExceptionGuard {
                    if let document=rendered.document,let page=document.page(at:min(session.pageIndex,max(0,document.pageCount-1))) {
                        let fit=rendered.scaleFactorForSizeToFit
                        if let zoom=session.zoomRelativeToFit,abs(zoom-1)>0.02,fit.isFinite,fit>0,(fit*zoom).isFinite {
                            rendered.autoScales=false
                            rendered.scaleFactor=min(rendered.maxScaleFactor,max(rendered.minScaleFactor,fit*zoom))
                        } else {rendered.autoScales=true}
                        if session.zoomRelativeToFit != nil {rendered.go(to:PDFDestination(page:page,at:session.pagePoint))}
                        else {rendered.go(to:page)}
                    }
                }
                applyDestination(rendered,coordinator:coordinator)
                applySearch(rendered,coordinator:coordinator,restored:true)
            } catch {session.error=error.localizedDescription}
        }
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    private func applySearch(_ view:PDFView,coordinator:Coordinator,restored:Bool) {
        do {
            try withPDFExceptionGuard {
                if restored || coordinator.searchRevision != session.searchRevision {
                    view.highlightedSelections=session.searchMatches
                    view.setCurrentSelection(session.selectedSearchMatch,animate:false)
                    coordinator.searchRevision=session.searchRevision
                }
                if restored || coordinator.searchNavigation != session.searchNavigation {
                    if let match=session.selectedSearchMatch {view.go(to:match)}
                    coordinator.searchNavigation=session.searchNavigation
                }
            }
        }catch {session.error=error.localizedDescription}
    }
    private func applyDestination(_ view:PDFView,coordinator:Coordinator) {
        guard let destination=session.destination,destination != coordinator.lastDestination,
              destination.page>0,destination.x.isFinite,destination.y.isFinite else {return}
        do {
            try withPDFExceptionGuard {
                guard let page=session.document?.page(at:destination.page-1) else {return}
                let box=page.bounds(for:.mediaBox)
                view.go(to:PDFDestination(page:page,at:CGPoint(x:box.minX+destination.x,y:box.maxY-destination.y)))
                coordinator.lastDestination=destination
            }
        } catch {session.error=error.localizedDescription}
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var presentationID: Bool?;var lastDestination:PDFReadingDestination?;var searchRevision:UUID?;var searchNavigation:UUID? }
}

// MARK: - Annotation and form-fill copy sheet

private struct StudioPDFAssistantSheetRequest: Identifiable {
    let id = UUID()
    let conversationID: UUID
}

private struct StudioPDFCopyRequest: Identifiable {
    enum Mode {
        case highlight, note, freeText, form
        var annotationKind: StudioPDFAnnotationKind {
            switch self {
            case .note: .note
            case .freeText: .freeText
            case .highlight: .highlight
            case .form: .note
            }
        }
    }
    let id = UUID()
    let mode: Mode
    let page: Int
    let bounds: [Double]?
    let binding: StudioPDFCopyBinding
}

private struct StudioPDFCopySheet: View {
    let request: StudioPDFCopyRequest
    @ObservedObject var session: PDFReadingSession
    let fallbackPage: Int
    let fallbackBounds: [Double]?
    let busy: Bool
    let onSubmit: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var fields: [StudioPDFFormField] = []
    @State private var values: [String: StudioPDFFormExpected] = [:]
    @State private var loadFailed = false

    private var bindingStale: Bool {
        (try? session.validateCopyBinding(request.binding)) == nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if bindingStale {
                    Section {
                        Label(IDELanguageRunText.t("PDF 已更新，请关闭后重新打开副本。",
                                                   "The PDF changed. Close this sheet and start the copy again."),
                              systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("pdf.reader.copySheet.stale")
                    }
                }
                if request.mode == .form { formContent } else { annotationContent }
                if busy { Section { HStack { Spacer(); ProgressView(); Spacer() } } }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(IDELanguageRunText.t("取消", "Cancel")) { dismiss() }
                        .disabled(busy).accessibilityIdentifier("pdf.reader.copySheet.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submitTitle) { submit() }
                        .disabled(busy || bindingStale || !canSubmit).accessibilityIdentifier("pdf.reader.copySheet.submit")
                }
            }
            .task { loadFields() }
        }
        .presentationDetents([.medium, .large])
    }

    private var title: String {
        switch request.mode {
        case .note: IDELanguageRunText.t("添加便签副本", "Add Note Copy")
        case .freeText: IDELanguageRunText.t("添加文本框副本", "Add Text Box Copy")
        case .form: IDELanguageRunText.t("填写表单副本", "Fill Form Copy")
        case .highlight: IDELanguageRunText.t("高亮副本", "Highlight Copy")
        }
    }

    private var submitTitle: String {
        request.mode == .form ? IDELanguageRunText.t("填写并打开副本", "Fill & Open Copy")
            : IDELanguageRunText.t("创建并打开副本", "Create & Open Copy")
    }

    private var canSubmit: Bool {
        request.mode == .form ? !values.isEmpty : !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder private var annotationContent: some View {
        Section {
            LabeledContent(IDELanguageRunText.t("页码", "Page"), value: String(request.page))
            TextField(IDELanguageRunText.t("批注内容", "Annotation text"), text: $text, axis: .vertical)
                .lineLimit(3...8).accessibilityIdentifier("pdf.reader.copySheet.text")
        } footer: {
            Text(IDELanguageRunText.t("将保存为新副本并打开，原 PDF 不会被修改。",
                                      "Saves and opens a new copy. The original PDF is never modified."))
        }
    }

    @ViewBuilder private var formContent: some View {
        if fields.isEmpty {
            Section {
                Text(loadFailed ? IDELanguageRunText.t("暂时无法读取表单字段。", "Unable to read form fields right now.")
                     : IDELanguageRunText.t("此 PDF 没有可填写的交互表单字段。", "This PDF has no fillable interactive form fields."))
                    .foregroundStyle(.secondary)
            }
        } else {
            Section(IDELanguageRunText.t("表单字段", "Form fields")) {
                ForEach(fields, id: \.name) { field in
                    fieldRow(field)
                }
            }
            Section {
                Text(IDELanguageRunText.t("仅填写你修改的字段；结果保存为新副本，原件保留。",
                                          "Only changed fields are filled. The result opens as a new copy and the original is kept."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func fieldRow(_ field: StudioPDFFormField) -> some View {
        if field.type == "checkBox" {
            Toggle(field.name, isOn: Binding(
                get: { if case .checked(let on)? = values[field.name] { return on }; return false },
                set: { values[field.name] = .checked($0) }))
                .disabled(field.readOnly || busy)
                .accessibilityIdentifier("pdf.reader.copySheet.field.\(field.name)")
        } else if !field.options.isEmpty {
            Picker(field.name, selection: Binding(
                get: { if case .text(let value)? = values[field.name] { return value }; return "" },
                set: { if !$0.isEmpty { values[field.name] = .text($0) } })) {
                Text(IDELanguageRunText.t("未选择", "Not selected")).tag("")
                ForEach(field.options, id: \.self) { option in Text(option).tag(option) }
            }.disabled(field.readOnly || busy)
                .accessibilityIdentifier("pdf.reader.copySheet.field.\(field.name)")
        } else {
            TextField(field.name, text: Binding(
                get: { if case .text(let value)? = values[field.name] { return value }; return "" },
                set: { values[field.name] = $0.isEmpty ? nil : .text($0) }))
                .disabled(field.readOnly || busy)
                .accessibilityIdentifier("pdf.reader.copySheet.field.\(field.name)")
        }
    }

    private func loadFields() {
        guard request.mode == .form else { return }
        do {
            try session.validateCopyBinding(request.binding)
            let document = session.document
            let loaded = try PDFKitGate.run { () throws -> [StudioPDFFormField] in
                try withPDFExceptionGuard {
                    guard let document, !document.isLocked else { throw StudioPDFError.lockedDocument }
                    var seen = Set<String>()
                    return StudioPDFFormField.inspect(in: document).filter { field in
                        guard field.type != "signature", field.type != "button", field.type != "other" else { return false }
                        return seen.insert(field.name).inserted
                    }
                }
            }
            fields = loaded
            loadFailed = false
        } catch { loadFailed = true }
    }

    private func submit() {
        guard canSubmit, !busy, !bindingStale else { return }
        if request.mode == .form {
            let object = values.mapValues { entry -> Any in
                switch entry { case .text(let value): value; case .checked(let on): on }
            }
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
            onSubmit(String(decoding: data, as: UTF8.self))
        } else {
            onSubmit(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
#endif
