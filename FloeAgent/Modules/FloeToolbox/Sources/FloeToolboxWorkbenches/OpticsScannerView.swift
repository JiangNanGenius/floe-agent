import SwiftUI
import FloeToolboxCore
import FloeToolboxUtilities

#if os(iOS)
import AVFoundation
import UIKit
import VisionKit

/// Barcode/QR live scanning, imported-image recognition (codes + on-device
/// OCR), and multi-page document scanning through VisionKit. Recognized
/// content can be copied, exported as real PNG/PDF/TXT through the host, or
/// saved to Notes. Scanned links are never opened automatically.
@MainActor public struct ToolboxScannerView: View {
    private let importImage: @MainActor () async throws -> Data?
    private let exportArtifact: @MainActor (Data, String) -> Void
    private let saveNote: (@MainActor (String) async throws -> Void)?

    public init(importImage: @escaping @MainActor () async throws -> Data?,
                exportArtifact: @escaping @MainActor (Data, String) -> Void,
                saveNote: (@MainActor (String) async throws -> Void)? = nil) {
        self.importImage = importImage
        self.exportArtifact = exportArtifact
        self.saveNote = saveNote
        _model = StateObject(wrappedValue: OpticsScannerModel())
    }

    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject private var service = OpticsCaptureService.shared
    @StateObject private var model: OpticsScannerModel
    @State private var showDocumentCamera = false
    @State private var documentCaptureToken: UUID?

    private var surface: OpticsScannerModel.Surface {
        model.surface(authorization: service.authorization, issue: service.issue, running: service.running)
    }

    public var body: some View {
        Group {
            switch surface {
            case .idle: idlePanel
            case .starting: startingPanel
            case .denied: deniedPanel
            case .busy: busyPanel
            case .interrupted: interruptedPanel
            case .running: runningSurface
            }
        }
        .background(.background)
        .navigationTitle(workbenchText("扫描与识别", "Scanner", locale))
        .sheet(isPresented: $showDocumentCamera, onDismiss: {
            model.endDocumentCapture()
            documentCaptureToken = nil
        }) {
            if let token = documentCaptureToken {
                OpticsDocumentCamera(
                    isPresented: $showDocumentCamera,
                    onResult: { scan in model.commitDocumentScan(scan, captureToken: token) },
                    onError: { error in model.noteDocumentError(error, captureToken: token) }
                )
                .ignoresSafeArea()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            controlBar
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.bar)
        }
        .onDisappear {
            showDocumentCamera = false
            model.stop()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                showDocumentCamera = false
                model.stop()
            }
        }
        .onChange(of: service.latestCodes) { _, codes in
            model.appendLiveCodes(codes)
        }
    }

    // MARK: - Surfaces

    private var idlePanel: some View {
        ScrollView {
            VStack(spacing: 24) {
                OpticsMessagePanel(
                    systemImage: "qrcode.viewfinder",
                    title: workbenchText("扫描条码或二维码", "Scan a barcode or QR code", locale),
                    message: workbenchText("开始后对准图码。也可以从下方选图识别文字。", "Start the camera and point it at a code. To read text, choose an image below.", locale),
                    actionTitle: workbenchText("开始扫描", "Start Scanning", locale),
                    actionIdentifier: "toolbox.scanner.start",
                    note: model.busyNotice
                        ? workbenchText("相机正被其他工具使用，请稍后再试。", "The camera is in use by another tool. Try again shortly.", locale)
                        : (model.results.isEmpty ? nil : resultsSummaryNote)
                ) { model.start() }
                if !model.document.pages.isEmpty { pageStrip }
                if !model.results.isEmpty {
                    if !model.canExportTXT {
                        Text(workbenchText("文字过长，请分批导出。", "Too much text. Export in smaller batches.", locale))
                    }
                    resultsHeader
                    resultsCard
                }
            }
            .padding(.vertical, 24)
        }
    }

    private var startingPanel: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(workbenchText("正在启动相机…", "Starting the camera…", locale))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var deniedPanel: some View {
        OpticsMessagePanel(
            systemImage: "camera.fill",
            title: workbenchText("需要相机权限", "Camera Access Needed", locale),
            message: workbenchText("请在“设置 › 隐私与安全性 › 相机”中允许访问后重新打开扫描。", "Allow camera access in Settings › Privacy & Security › Camera, then open the scanner again.", locale),
            actionTitle: nil, actionIdentifier: nil, note: nil
        ) {}
        .accessibilityIdentifier("toolbox.scanner.denied")
    }

    private var busyPanel: some View {
        OpticsMessagePanel(
            systemImage: "camera.fill",
            title: workbenchText("相机正在使用中", "Camera in Use", locale),
            message: workbenchText("系统相机或其他应用正在使用相机。关闭后再试，扫描不会抢占相机。", "The system camera or another app is using the camera. Close it and retry; the scanner will not take the camera over.", locale),
            actionTitle: workbenchText("重试", "Retry", locale),
            actionIdentifier: "toolbox.scanner.retry",
            note: nil
        ) { model.retry() }
        .accessibilityIdentifier("toolbox.scanner.busy")
    }

    private var interruptedPanel: some View {
        OpticsMessagePanel(
            systemImage: "exclamationmark.triangle",
            title: workbenchText("相机已中断", "Camera Interrupted", locale),
            message: workbenchText("相机被系统暂时中断，可尝试恢复。", "The camera was temporarily interrupted by the system. You can try to resume.", locale),
            actionTitle: workbenchText("恢复", "Resume", locale),
            actionIdentifier: "toolbox.scanner.resume",
            note: nil
        ) { model.retry() }
        .accessibilityIdentifier("toolbox.scanner.interrupted")
    }

    // MARK: - Running surface: preview beside (wide) or above (compact) results

    private var runningSurface: some View {
        Group {
            if sizeClass == .regular {
                HStack(spacing: 0) {
                    previewPane
                    Divider()
                    resultsPane.frame(width: 360)
                }
            } else {
                VStack(spacing: 0) {
                    previewPane
                    Divider()
                    resultsPane
                }
            }
        }
    }

    private var previewPane: some View {
        ZStack {
            OpticsCameraPreview(session: service.session, host: model.previewHost)
                .accessibilityLabel(workbenchText("相机预览，对准条码或二维码", "Camera preview. Point at a barcode or QR code.", locale))
                .accessibilityIdentifier("toolbox.scanner.preview")
        }
    }

    private var resultsPane: some View {
        VStack(spacing: 0) {
            if !model.document.pages.isEmpty { pageStrip }
            resultsHeader
            Divider()
            if model.results.isEmpty {
                ContentUnavailableView(
                    label: { Label(workbenchText("暂无识别结果", "No Results Yet", locale), systemImage: "qrcode") },
                    description: { Text(workbenchText("对准条码或二维码，或识别图片与文档。", "Point at a code, or recognize an image or document.", locale)) }
                )
                .accessibilityIdentifier("toolbox.scanner.empty")
            } else {
                List(model.results) { item in
                    OpticsResultRow(item: item, locale: locale) {
                        model.copyItem(item)
                    }
                }
                .listStyle(.plain)
                .accessibilityIdentifier("toolbox.scanner.results")
            }
        }
    }

    private var resultsHeader: some View {
        HStack(spacing: 8) {
            Text(workbenchText("识别结果", "Results", locale))
                .font(.headline)
            Text("\(model.results.count)")
                .font(.system(.subheadline, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer(minLength: 0)
            if model.canExportTXT {
                Button { model.copyAll() } label: {
                    Label(workbenchText("复制全部", "Copy All", locale), systemImage: "doc.on.doc")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(workbenchText("复制全部", "Copy All", locale))
                .accessibilityIdentifier("toolbox.scanner.copy")
                if let saveNote {
                    Button { model.saveToNotes(using: saveNote, locale: locale) } label: {
                        Label(workbenchText("存入手记", "Save to Notes", locale), systemImage: "note.text")
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isSavingNote)
                    .accessibilityLabel(workbenchText("存入手记", "Save to Notes", locale))
                    .accessibilityIdentifier("toolbox.scanner.saveNote")
                }
            }
        }
        .labelStyle(ScannerActionStyle(compact: sizeClass == .compact))
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private struct ScannerActionStyle: LabelStyle {
        let compact: Bool
        @ViewBuilder func makeBody(configuration: Configuration) -> some View {
            if compact {
                configuration.icon.frame(minWidth: 32)
            } else {
                HStack { configuration.icon; configuration.title }
            }
        }
    }

    private var resultsSummaryNote: String {
        workbenchText("已有 \(model.results.count) 条识别结果，可在下方查看、复制或导出。", "You have \(model.results.count) recognized results. Review, copy, or export them below.", locale)
    }

    private var resultsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(model.results) { item in
                OpticsResultRow(item: item, locale: locale) { model.copyItem(item) }
            }

        }
        .frame(maxWidth: 560)
        .padding(20)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 16))
        .padding(.horizontal, 20)
    }

    // MARK: - Control bar

    private var pageStrip: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            HStack(spacing: 12) {
                ForEach(Array(model.document.pages.enumerated()), id: \.element.id) { index, page in
                    VStack(spacing: 2) {
                        Button {
                            model.selectPage(page.id)
                        } label: {
                            Image(decorative: page.image, scale: 1)
                                .resizable().scaledToFit()
                                .frame(width: 128, height: 72)
                                .overlay(RoundedRectangle(cornerRadius: 6)
                                    .stroke(model.selectedPageID == page.id ? Color.accentColor : Color.clear, lineWidth: 2))
                                .padding(3)
                        }
                        .accessibilityLabel(workbenchText("第 \(index + 1) 页", "Page \(index + 1)", locale))
                        .accessibilityAddTraits(model.selectedPageID == page.id ? .isSelected : [])
                        Text("\(index + 1) / \(model.document.pages.count)").font(.caption).monospacedDigit()
                        HStack(spacing: 0) {
                            ForEach([-1, 1], id: \.self) { delta in
                                Button { model.movePage(page.id, delta) } label: {
                                    Image(systemName: delta < 0 ? "arrow.left" : "arrow.right")
                                        .frame(width: 44, height: 44).contentShape(Rectangle())
                                }
                                .accessibilityLabel(delta < 0 ? workbenchText("前移", "Move earlier", locale)
                                                    : workbenchText("后移", "Move later", locale))
                                .disabled(!model.document.pages.indices.contains(index + delta))
                            }
                            Button(role: .destructive) { model.removePage(page.id) } label: {
                                Image(systemName: "trash").frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel(workbenchText("移除第 \(index + 1) 页", "Remove page \(index + 1)", locale))
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.busy)
                }
            }
            .padding(.horizontal, 12)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("toolbox.scanner.pages")
    }

    private var controlBar: some View {
        VStack(spacing: 6) {
            if let notice = model.notice {
                Label(notice, systemImage: "info.circle").font(.callout)
            }
            if model.busy {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(workbenchText("正在处理", "Processing", locale))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { controlsRow }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) { controlsRow }
                        .labelStyle(CompactActionLabel())
                        .padding(.vertical, 2)
                }
                .defaultScrollAnchor(.center, for: .alignment)
            }
        }
    }

    private struct CompactActionLabel: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            VStack(spacing: 4) {
                configuration.icon
                configuration.title.font(.caption.weight(.medium))
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var controlsRow: some View {
        Group {
            if model.ownsCapture && service.running {
                OpticsBarButton(
                    title: workbenchText("停止", "Stop", locale),
                    systemImage: "stop.fill",
                    identifier: "toolbox.scanner.stop"
                ) { model.stop() }
            } else if surface == .idle && (!model.results.isEmpty || !model.document.pages.isEmpty) {
                OpticsBarButton(
                    title: workbenchText("开始扫描", "Start", locale),
                    systemImage: "play.fill",
                    identifier: "toolbox.scanner.startLive"
                ) { model.start() }
            }
            OpticsBarButton(
                title: model.document.pages.isEmpty ? workbenchText("识别图片", "Recognize Image", locale)
                    : workbenchText("添加图片", "Add Image", locale),
                systemImage: "photo",
                identifier: "toolbox.scanner.import"
            ) { importAndRecognize() }
            .disabled(model.busy)
            if VNDocumentCameraViewController.isSupported {
                OpticsBarButton(
                    title: workbenchText("扫描文档", "Scan Document", locale),
                    systemImage: "doc.text.viewfinder",
                    identifier: "toolbox.scanner.document"
                ) { beginDocumentScan() }
                .disabled(model.busy)
            }
            if !model.results.isEmpty || !model.document.pages.isEmpty { exportMenu }
        }
    }

    private var exportMenu: some View {
        Menu {
            if model.canExportPDF {
                Button { exportPDF() } label: {
                    Label(workbenchText("导出 PDF", "Export PDF", locale), systemImage: "doc.fill")
                }
            }
            if model.canExportPNG {
                Button { exportPNG() } label: {
                    Label(workbenchText("导出图片", "Export Image", locale), systemImage: "photo")
                }
            }
            if model.canExportTXT {
                Button { exportTXT() } label: {
                    Label(workbenchText("导出文字", "Export Text", locale), systemImage: "doc.text")
                }
            }
            if !model.canExportPDF && !model.canExportPNG && !model.canExportTXT {
                Text(workbenchText("暂无可导出的内容", "Nothing to export yet", locale))
            }
        } label: {
            Label(workbenchText("导出", "Export", locale), systemImage: "square.and.arrow.up")
                .font(.body)
                .frame(minHeight: 44)
                .padding(.horizontal, 14)
        }
        .buttonStyle(.bordered)
        .disabled(model.busy)
        .accessibilityIdentifier("toolbox.scanner.export")
    }

    // MARK: - Actions

    private func importAndRecognize() {
        Task {
            await model.recognizeImportedImage(using: importImage, locale: locale)
        }
    }

    private func beginDocumentScan() {
        guard scenePhase == .active else { return }
        Task {
            guard let token = await model.beginDocumentCapture() else { return }
            guard scenePhase == .active, model.presentDocumentCapture(token: token) else {
                model.cancelDocumentCapture(token: token)
                return
            }
            documentCaptureToken = token
            showDocumentCamera = true
        }
    }

    private func exportPDF() {
        Task {
            guard let data = await model.makePDF() else { return }
            exportArtifact(data, "pdf")
        }
    }

    private func exportPNG() {
        Task {
            guard let data = await model.makePNG() else { return }
            exportArtifact(data, "png")
        }
    }

    private func exportTXT() {
        guard let data = model.makeTXT() else { return }
        exportArtifact(data, "txt")
    }
}

// MARK: - Model

@MainActor final class OpticsScannerModel: ObservableObject {
    enum Surface: Equatable {
        case idle, starting, denied, busy, interrupted, running
    }

    @Published private(set) var document = OpticsDocument()
    @Published private var liveItems: [OpticsScanItem] = []
    @Published private(set) var selectedPageID: UUID?
    @Published private var rendering = false
    private var exportJob: Task<Data, Error>?
    var busy: Bool { isRecognizing || isProcessingDocument || rendering }
    var results: [OpticsScanItem] {
        // Keep the selected page separate from other pages. Live scanning
        // has its own source and does not overwrite document recognition.
        let items = document.pages.first { $0.id == selectedPageID }?.items ?? []
        return ownsCapture ? liveItems + items : items + liveItems
    }

    func selectPage(_ id: UUID) {
        guard !busy, document.pages.contains(where: { $0.id == id }) else { return }
        selectedPageID = id
    }
    func movePage(_ id: UUID, _ delta: Int) {
        guard !busy else { return }
        document.move(id, by: delta)
    }
    func removePage(_ id: UUID) {
        guard !busy, document.remove(id) else { return }
        if selectedPageID == id { selectedPageID = document.pages.last?.id }
    }
    @Published private(set) var notice: String?
    @Published private(set) var isRecognizing = false
    @Published private(set) var isProcessingDocument = false
    @Published private(set) var isSavingNote = false
    @Published var busyNotice = false

    let previewHost = OpticsPreviewHost()

    private let service = OpticsCaptureService.shared
    private var lease: OpticsCaptureLease?
    private var documentLease: OpticsCaptureLease?
    private var documentCaptureToken: UUID?
    private var documentPresented = false
    private var generation = UUID()
    private var recognitionTask: Task<Void, Never>?
    private var seenPayloads = Set<String>()
    private var noticeTask: Task<Void, Never>?

    init() {}

    var ownsCapture: Bool { service.owns(lease) }

    func surface(authorization: OpticsCaptureAuthorization,
                 issue: OpticsCaptureIssue,
                 running: Bool) -> Surface {
        guard ownsCapture else { return .idle }
        if authorization == .denied { return .denied }
        if case .cameraBusy = issue { return .busy }
        if issue == .interrupted { return .interrupted }
        if running { return .running }
        if lease != nil { return .starting }
        return .idle
    }

    // MARK: - Live scanning

    func start() {
        guard lease == nil, documentLease == nil else { return }
        guard let newLease = service.acquire(.scanner) else {
            busyNotice = true
            return
        }
        busyNotice = false
        lease = newLease
        service.requestStart(lease: newLease)
    }

    func retry() {
        stop()
        start()
    }

    func stop() {
        cancelRecognition()
        if let lease {
            service.release(lease)
        }
        lease = nil
        documentCaptureToken = nil
        // The system camera keeps the reservation until its dismissal has
        // completed. A second window must not enter during that transition.
        if !documentPresented { endDocumentCapture() }
    }

    private func cancelRecognition() {
        generation = UUID()
        exportJob?.cancel()
        exportJob = nil
        rendering = false
        recognitionTask?.cancel()
        recognitionTask = nil
        isRecognizing = false
        isProcessingDocument = false
    }

    func appendLiveCodes(_ codes: [OpticsCapturedCode]) {
        guard ownsCapture, service.running else { return }
        for code in codes {
            guard seenPayloads.count < 512 else { break }
            let key = code.payload
            guard !key.isEmpty, !seenPayloads.contains(key) else { continue }
            seenPayloads.insert(key)
            guard liveItems.count < OpticsRecognition.maximumResults else {
                postNotice(liveTruncatedNote)
                continue
            }
            let label = Self.symbologyLabel(code.symbology)
            let kind: OpticsScanItem.Kind = label.uppercased().contains("QR") ? .qrCode : .barcode
            liveItems.append(OpticsScanItem(kind: kind, payload: code.payload, detail: label))
        }
    }

    private var liveTruncatedNote: String {
        Locale.current.language.languageCode?.identifier == "zh"
            ? "结果已达上限，仅保留最近 \(OpticsRecognition.maximumResults) 条。"
            : "Result limit reached; keeping the most recent \(OpticsRecognition.maximumResults)."
    }

    static func symbologyLabel(_ rawValue: String) -> String {
        rawValue.replacingOccurrences(of: "org.iso.", with: "")
            .replacingOccurrences(of: "org.gs1.", with: "")
            .replacingOccurrences(of: "AVMetadataObjectType", with: "")
    }

    // MARK: - Image import recognition

    /// Single in-flight Vision pass: a second tap while recognizing is
    /// ignored, and a stale result is fenced out by the generation token.
    func recognizeImportedImage(using importImage: @escaping @MainActor () async throws -> Data?,
                                locale: Locale) async {
        guard !busy, recognitionTask == nil, documentLease == nil else { return }
        guard document.pages.count < OpticsScanExport.maximumPages else {
            postNoteFailure(ToolboxError.limit("pages"))
            return
        }
        let token = UUID()
        generation = token
        isRecognizing = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == token {
                    self.isRecognizing = false
                    self.recognitionTask = nil
                }
            }
            do {
                guard let data = try await importImage() else { return }
                try Task.checkCancellation()
                let recognition = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let decoded = try OpticsImageDecoder.decode(data, maximumPixels: 6 * 1024 * 1024)
                    let items = try OpticsRecognition.recognizeAll(decoded: decoded)
                    try Task.checkCancellation()
                    return (items: items, decoded: decoded)
                }
                let output = try await withTaskCancellationHandler {
                    try await recognition.value
                } onCancel: {
                    recognition.cancel()
                }
                try Task.checkCancellation()
                guard self.generation == token else { return }
                try self.document.append(output.decoded.image, items: output.items)
                self.selectedPageID = self.document.pages.last?.id
                let zh = locale.language.languageCode?.identifier == "zh"
                if output.items.isEmpty {
                    self.postNotice(zh ? "已添加图片，未识别到文字或条码。" : "Image added. No text or codes found.")
                } else {
                    self.postNotice(zh ? "已识别 \(output.items.count) 条内容。" : "Recognized \(output.items.count) items.")
                }
            } catch is CancellationError {
                // A cancelled import leaves previous results untouched.
            } catch {
                guard self.generation == token else { return }
                if case ToolboxError.limit("scan pages") = error {
                    self.postNoteFailure(error)
                } else {
                    self.postRecognizeFailure(error, locale: locale)
                }
            }
        }
        recognitionTask = task
        await task.value
    }

    private func postRecognizeFailure(_ error: Error, locale: Locale) {
        let detail: String
        if let toolboxError = error as? ToolboxError {
            switch toolboxError {
            case .limit(let field): detail = field
            case .invalid(let field): detail = field
            default: detail = "recognition"
            }
        } else {
            detail = "recognition"
        }
        postNotice(locale.language.languageCode?.identifier == "zh"
                   ? "识别失败（\(detail)）。"
                   : "Recognition failed (\(detail)).")
    }

    // MARK: - Document scanning

    func beginDocumentCapture() async -> UUID? {
        guard !busy, documentLease == nil else { return nil }
        stop()
        guard let newLease = service.acquire(.document) else {
            busyNotice = true
            return nil
        }
        busyNotice = false
        let token = UUID()
        documentLease = newLease
        documentCaptureToken = token
        let ready = await service.prepareDocumentCapture(lease: newLease)
        guard ready, documentCaptureToken == token else {
            if documentLease == newLease, !documentPresented { endDocumentCapture() }
            return nil
        }
        return token
    }

    func presentDocumentCapture(token: UUID) -> Bool {
        guard documentCaptureToken == token, service.owns(documentLease) else { return false }
        documentPresented = true
        return true
    }

    func cancelDocumentCapture(token: UUID) {
        guard documentCaptureToken == token, !documentPresented else { return }
        endDocumentCapture()
    }

    func endDocumentCapture() {
        documentCaptureToken = nil
        documentPresented = false
        if let documentLease { service.release(documentLease) }
        documentLease = nil
    }

    /// Stage the entire batch before replacing the visible document. A corrupt
    /// page, cancellation or admission failure leaves the previous draft intact.
    func commitDocumentScan(_ scan: VNDocumentCameraScan, captureToken: UUID) {
        guard documentCaptureToken == captureToken, documentPresented,
              service.owns(documentLease), !busy else { return }
        let count = scan.pageCount
        guard count > 0, count <= OpticsScanExport.maximumPages - document.pages.count else {
            postNoteFailure(ToolboxError.limit("pages"))
            return
        }
        let token = UUID()
        generation = token
        isProcessingDocument = true
        recognitionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == token {
                    self.isProcessingDocument = false
                    self.recognitionTask = nil
                }
            }
            var draft = self.document
            do {
                for index in 0..<count {
                    try Task.checkCancellation()
                    let image = try autoreleasepool {
                        try Self.normalized(scan.imageOfPage(at: index))
                    }
                    let pass = Task.detached(priority: .userInitiated) {
                        try Task.checkCancellation()
                        return try OpticsRecognition.recognizeText(imageData: OpticsScanExport.png(image))
                    }
                    let items = try await withTaskCancellationHandler {
                        try await pass.value
                    } onCancel: { pass.cancel() }
                    try Task.checkCancellation()
                    guard self.generation == token else { return }
                    try draft.append(image, items: items)
                }
                self.document = draft
                self.selectedPageID = draft.pages.last?.id
                let zh = Locale.current.language.languageCode?.identifier == "zh"
                self.postNotice(zh ? "已添加 \(count) 页。" : "Added \(count) pages.")
            } catch is CancellationError {
                return
            } catch {
                if self.generation == token { self.postNoteFailure(error) }
            }
        }
    }

    private static func normalized(_ page: UIImage) throws -> CGImage {
        let size = page.size
        guard page.scale.isFinite, page.scale > 0,
              size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1,
              let raw = page.cgImage, raw.width <= 8192, raw.height <= 8192,
              raw.width * raw.height <= OpticsImageDecoder.maximumPixels else {
            throw ToolboxError.limit("image")
        }
        let ratio = min(page.scale, 2048 / max(size.width, size.height))
        let target = CGSize(width: max(1, (size.width * ratio).rounded()),
                            height: max(1, (size.height * ratio).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let result = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            page.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let image = result.cgImage else { throw ToolboxError.invalid("image") }
        return image
    }

    func noteDocumentError(_ error: Error, captureToken: UUID) {
        guard documentCaptureToken == captureToken else { return }
        let zh = Locale.current.language.languageCode?.identifier == "zh"
        postNotice(zh ? "文档扫描失败，请重试。" : "Document scanning failed. Try again.")
    }

    // MARK: - Export & sharing

    var canExportPDF: Bool { !document.pages.isEmpty }
    var canExportPNG: Bool { selectedPageID != nil }
    var canExportTXT: Bool { aggregatedText != nil }

    func makePDF() async -> Data? {
        guard canExportPDF else { return nil }
        let draft = document
        return await render { try draft.pdf() }
    }

    func makePNG() async -> Data? {
        guard let image = document.pages.first(where: { $0.id == selectedPageID })?.image else { return nil }
        return await render { try OpticsScanExport.png(image) }
    }

    private func render(_ operation: @escaping @Sendable () throws -> Data) async -> Data? {
        guard !busy else { return nil }
        let token = generation, revision = document.revision
        rendering = true
        defer {
            if generation == token { rendering = false; exportJob = nil }
        }
        let job = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let data = try operation()
            try Task.checkCancellation()
            return data
        }
        exportJob = job
        do {
            let data = try await withTaskCancellationHandler {
                try await job.value
            } onCancel: { job.cancel() }
            guard !Task.isCancelled, token == generation, revision == document.revision else { return nil }
            return data
        } catch {
            if token == generation, !(error is CancellationError) { postNoteFailure(error) }
            return nil
        }
    }

    func makeTXT() -> Data? {
        guard let text = aggregatedText else { return nil }
        do {
            return try OpticsScanExport.text(text)
        } catch {
            postNoteFailure(error)
            return nil
        }
    }

    private var aggregatedText: String? {
        var parts: [String] = []
        if !liveItems.isEmpty {
            let lines = liveItems.enumerated().map { index, item in
                "\(index + 1). [\(item.detail)] \(item.payload)"
            }
            parts.append(lines.joined(separator: "\n"))
        }
        if let text = document.text {
            parts.append(text)
        } else if document.pages.contains(where: { !$0.items.isEmpty }) {
            return nil
        }
        let combined = parts.joined(separator: "\n\n")
        guard !combined.isEmpty, combined.utf8.count <= OpticsScanExport.maximumTextBytes else { return nil }
        return combined
    }

    func copyItem(_ item: OpticsScanItem) {
        UIPasteboard.general.string = item.payload
        postNotice(Locale.current.language.languageCode?.identifier == "zh"
                   ? "已复制。" : "Copied.")
    }

    func copyAll() {
        guard let text = aggregatedText else { return }
        UIPasteboard.general.string = text
        postNotice(Locale.current.language.languageCode?.identifier == "zh"
                   ? "已复制全部内容。" : "Copied everything.")
    }

    func saveToNotes(using saveNote: @escaping @MainActor (String) async throws -> Void, locale: Locale) {
        guard let text = aggregatedText, !isSavingNote else { return }
        isSavingNote = true
        let zh = locale.language.languageCode?.identifier == "zh"
        Task { [weak self] in
            guard let self else { return }
            do {
                try await saveNote(text)
                self.postNotice(zh ? "已保存到手记。" : "Saved to Notes.")
            } catch {
                self.postNoteFailure(error)
            }
            self.isSavingNote = false
        }
    }

    private func postNoteFailure(_ error: Error) {
        let zh = Locale.current.language.languageCode?.identifier == "zh"
        if let toolboxError = error as? ToolboxError, case .limit(let field) = toolboxError {
            if field == "pages" || field == "scan pages" {
                postNotice(zh ? "页数或图片大小超限，已有页面已保留。请分批导出。" : "Page or image limit reached. Existing pages kept. Export in batches.")
            } else {
                postNotice(zh ? "内容超出限制，请分批处理。" : "Content limit reached. Try smaller batches.")
            }
        } else {
            postNotice(zh ? "操作失败，请重试。" : "The operation failed. Try again.")
        }
    }

    private func postNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled else { return }
            self.notice = nil
        }
    }
}

// MARK: - Document camera

struct OpticsDocumentCamera: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let onResult: (VNDocumentCameraScan) -> Void
    let onError: (Error) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, @preconcurrency VNDocumentCameraViewControllerDelegate {
        let parent: OpticsDocumentCamera

        init(parent: OpticsDocumentCamera) {
            self.parent = parent
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController,
                                          didFinishWith scan: VNDocumentCameraScan) {
            controller.dismiss(animated: true)
            parent.isPresented = false
            parent.onResult(scan)
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            controller.dismiss(animated: true)
            parent.isPresented = false
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController,
                                          didFailWithError error: Error) {
            controller.dismiss(animated: true)
            parent.isPresented = false
            parent.onError(error)
        }
    }
}

// MARK: - Result row

struct OpticsResultRow: View {
    let item: OpticsScanItem
    let locale: Locale
    let onCopy: () -> Void

    private var icon: String {
        switch item.kind {
        case .qrCode: return "qrcode"
        case .barcode: return "barcode"
        case .text: return "textformat"
        }
    }

    private var kindTitle: String {
        switch item.kind {
        case .qrCode: return workbenchText("二维码", "QR Code", locale)
        case .barcode: return workbenchText("条码", "Barcode", locale)
        case .text: return workbenchText("文字", "Text", locale)
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(kindTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(item.detail)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    if OpticsPayloadPolicy.kind(of: item.payload) == .url {
                        Label(workbenchText("链接（不会自动打开）", "Link (never opened automatically)", locale),
                              systemImage: "link.badge.plus")
                            .font(.caption2)
                            .foregroundStyle(.tint)
                    }
                }
                Text(item.payload)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(4)
            }
            Spacer(minLength: 8)
            Button(action: onCopy) {
                Image(systemName: "doc.on.doc")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(workbenchText("复制", "Copy", locale))
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}

#else
@MainActor public struct ToolboxScannerView: View {
    private let importImage: @MainActor () async throws -> Data?
    private let exportArtifact: @MainActor (Data, String) -> Void
    private let saveNote: (@MainActor (String) async throws -> Void)?

    public init(importImage: @escaping @MainActor () async throws -> Data?,
                exportArtifact: @escaping @MainActor (Data, String) -> Void,
                saveNote: (@MainActor (String) async throws -> Void)? = nil) {
        self.importImage = importImage
        self.exportArtifact = exportArtifact
        self.saveNote = saveNote
    }

    @Environment(\.locale) private var locale

    public var body: some View {
        InstrumentUnavailableSurface(
            title: workbenchText("扫描与识别", "Scanner", locale),
            message: workbenchText("此平台不支持相机采集；扫描与识别需要在 iPhone 或 iPad 上使用。", "Camera capture is not supported on this platform; scanning requires an iPhone or iPad.", locale),
            systemImage: "qrcode.viewfinder"
        )
        .navigationTitle(workbenchText("扫描与识别", "Scanner", locale))
    }
}
#endif
