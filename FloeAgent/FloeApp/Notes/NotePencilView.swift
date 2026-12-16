// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import PencilKit
import FloeNotes

import FloeCore
struct NotePencilView: UIViewRepresentable {
    let page: NotePage
    let drawing: Data?
    /// Generation tag of the current `drawing` bytes. The editor stamps it
    /// when it assigns the bytes: a verified page load proposes a fresh
    /// generation, a stroke report stamps the generation the canvas actually
    /// held when the gesture began. The coordinator never invents it.
    var drawingGeneration: UInt64 = 0
    /// Fired with the exact bytes the moment the canvas actually adopts a
    /// new `drawing` value, so provenance originates at real adoption rather
    /// than at the SwiftUI assignment (which `isUsingTool` may defer).
    var onDrawingAdopted: ((Data?, UInt64) -> Void)? = nil
    /// Bumped by the coordinator whenever a gesture begins or a report is
    /// emitted, so the editor can reject a page-load staging that raced with
    /// local canvas activity.
    var canvasMutation: UInt64 = 0
    var onCanvasMutated: ((UInt64) -> Void)? = nil
    let background: Data?
    var textSources: [String: String] = [:]
    let fingerDrawing: Bool
    let tool: PKTool
    let onDrawing: (Data) -> Void
    /// Optional provenance twin of `onDrawing`: data, the canvas generation
    /// the bytes derive from, and the per-canvas report sequence captured at
    /// origin. Existing call sites keep the original signature untouched.
    var onDrawingProvenance: ((Data, UInt64, UInt64) -> Void)? = nil
    var drawingBaseline: NoteDocument? = nil
    var onVersionedDrawing: ((Data, NoteDocument) -> Void)? = nil
    /// Optional provenance twin of `onVersionedDrawing`.
    var onVersionedDrawingProvenance: ((Data, NoteDocument, UInt64, UInt64) -> Void)? = nil
    var deleteSelectionRequest: UUID? = nil
    var onSelectionCount: (Int) -> Void = { _ in }
    var captureSelectionRequest: UUID? = nil
    var regionSelection = false
    var onSelectionCapture: (CGRect, Data) -> Void = { _, _ in }
    /// Read-only, explicit ink capture for the Notes-owned shape preview.
    var inkShapeRequest: NoteInkShapeRequest? = nil
    var onInkShapeCapture: (NoteInkShapeRequest, Result<NoteInkShapeCapture, NoteInkShapeError>) -> Void = { _, _ in }
    var elementImages: [UUID: Data] = [:]
    /// Optional owning document ID for scoping cross-page source focus.
    var documentID: UUID? = nil
    /// Cross-page reference focus and tap-to-open. Tapping a cited element's
    /// badge/area opens its exact target page/topic without disturbing ink.
    var sourceFocus: NotesSession.NoteSourceFocus? = nil
    var onSourceFocusApplied: (UUID) -> Void = { _ in }
    var onOpenSource: ((NoteSourceReference, String?) -> Void)? = nil
    // The anchor is normalized to the visible viewport, independent of paper zoom.
    var onPencilAction: (UIPencilPreferredAction, CGPoint) -> Void = { _, _ in }

    var initialViewport: NoteWorkspaceTabs.Viewport? = nil
    var onViewportChanged: (NoteWorkspaceTabs.Viewport) -> Void = { _ in }
    /// One-shot search focus: the editor passes the matched element so this
    /// page can centre it and draw a visible highlight without persisting the
    /// search viewport as the user's reading position.
    var focus: NotesSession.NoteSearchFocus? = nil
    /// Reports the requestID after the scroll/highlight was applied so the
    /// editor can drop the one-shot focus instead of re-jumping on page
    /// re-entry.
    var onFocusApplied: (UUID) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = NotesPKCanvasView()
        // Paper/PDF colors are authored pixels, independent of the app theme.
        // PencilKit otherwise adapts dark ink to the surrounding dark interface.
        canvas.overrideUserInterfaceStyle = .light
        canvas.pageSize = CGSize(width: page.width, height: page.height)
        canvas.initialViewport = initialViewport
        canvas.onViewportChanged = { [weak coordinator = context.coordinator] value in
            coordinator?.parent.onViewportChanged(value)
        }
        // The page backdrop owns paper/PDF pixels; PencilKit only draws the ink above it.
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        NativeDrawingInputPolicy.apply(to: canvas, fingerDrawing: fingerDrawing)
        canvas.maximumSupportedContentVersion = .latest
        canvas.tool = tool
        canvas.delegate = context.coordinator
        Coordinator.register(canvas, pageID: page.id, coordinator: context.coordinator)
        canvas.addInteraction(UIPencilInteraction(delegate: context.coordinator))
        canvas.minimumZoomScale = 0.1; canvas.maximumZoomScale = 5
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.contentSize = CGSize(width: page.width, height: page.height)
        canvas.accessibilityLabel = FloeL10n.l("notes.note_pencil_view.notes_writing_page")
        canvas.accessibilityIdentifier = "notes.pencil.page"
        let backdrop = UIImageView()
        backdrop.contentMode = .scaleToFill
        backdrop.isUserInteractionEnabled = false
        backdrop.frame = CGRect(x: 0, y: 0, width: page.width, height: page.height)
        canvas.insertSubview(backdrop, at: 0)
        context.coordinator.backdrop = backdrop
        canvas.pageBackdrop = backdrop
        let highlight = context.coordinator.focusHighlightLayer
        highlight.name = "notes.search.highlight"
        highlight.fillColor = UIColor.systemYellow.withAlphaComponent(0.28).cgColor
        highlight.strokeColor = UIColor.systemOrange.cgColor
        highlight.lineWidth = 2
        highlight.isHidden = true
        backdrop.layer.addSublayer(highlight)
        let selection = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.selectRegion(_:)))
        selection.maximumNumberOfTouches = 1
        selection.isEnabled = regionSelection
        canvas.addGestureRecognizer(selection)
        context.coordinator.regionGesture = selection
        let linkTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.openReferenceAtTap(_:)))
        linkTap.cancelsTouchesInView = false
        linkTap.delaysTouchesBegan = false
        linkTap.isEnabled = !fingerDrawing
        canvas.addGestureRecognizer(linkTap)
        context.coordinator.linkTapGesture = linkTap
        return canvas
    }
    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        Coordinator.updatePage(canvas, pageID: page.id)
        coordinator.regionGesture?.isEnabled = regionSelection
        coordinator.linkTapGesture?.isEnabled = !fingerDrawing
        if canvas.drawingGestureRecognizer.isEnabled == regionSelection {
            canvas.drawingGestureRecognizer.isEnabled = !regionSelection
        }
        NativeDrawingInputPolicy.apply(to: canvas, fingerDrawing: fingerDrawing)
        coordinator.applyToolIfChanged(tool, to: canvas)
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            if let request = deleteSelectionRequest, request != coordinator.handledDeleteRequest {
                coordinator.handledDeleteRequest = request
                // Defer delegate-driven SwiftUI state changes until this view update finishes.
                DispatchQueue.main.async { [weak canvas, weak coordinator] in
                    guard let canvas, let coordinator else { return }
                    let selected = canvas.selection
                    guard !selected.isEmpty else { return }
                    canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes.filter { !selected.contains($0.id) })
                    canvas.selection = []
                    coordinator.canvasViewDrawingDidChange(canvas)
                    coordinator.parent.onSelectionCount(0)
                }
            }
        }
        if #available(iOS 27.0, *), let request = captureSelectionRequest, request != coordinator.handledCaptureRequest {
            coordinator.handledCaptureRequest = request
            DispatchQueue.main.async { [weak canvas, weak coordinator] in
                guard let canvas, let coordinator else { return }
                let selected = canvas.drawing.strokes.filter { canvas.selection.contains($0.id) }
                guard !selected.isEmpty else { return }
                let pageBounds = CGRect(x: 0, y: 0, width: coordinator.parent.page.width, height: coordinator.parent.page.height)
                let bounds = selected.reduce(CGRect.null) { $0.union($1.renderBounds) }.insetBy(dx: -18, dy: -18).intersection(pageBounds)
                guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return }
                let format = UIGraphicsImageRendererFormat()
                format.scale = min(2, 2048 / max(bounds.width, bounds.height))
                let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { context in
                    context.cgContext.translateBy(x: -bounds.minX, y: -bounds.minY)
                    UIColor.white.setFill(); context.cgContext.fill(pageBounds)
                    coordinator.backdrop?.image?.draw(in: pageBounds)
                    canvas.drawing.image(from: bounds, scale: format.scale).draw(in: bounds)
                }
                if let data = image.pngData() { coordinator.parent.onSelectionCapture(bounds, data) }
            }
        }
        #endif
        coordinator.applyDrawingSnapshot(drawing, generation: drawingGeneration,
            baseline: drawingBaseline, mutation: canvasMutation, to: canvas)
        if let request = inkShapeRequest, request.id != coordinator.handledInkShapeRequest {
            coordinator.handledInkShapeRequest = request.id
            let reporter = self
            DispatchQueue.main.async { [weak canvas, weak coordinator] in
                guard let canvas, let coordinator,
                      reporter.page.id == request.pageID, coordinator.parent.page.id == request.pageID else {
                    reporter.onInkShapeCapture(request, .failure(.sourceChanged)); return
                }
                guard !coordinator.isUsingTool, coordinator.pendingDrawing == nil else {
                    reporter.onInkShapeCapture(request, .failure(.drawingInUse)); return
                }
                let indices: [Int]
                switch request.scope {
                case .page: indices = Array(canvas.drawing.strokes.indices)
                case .selection:
                    #if compiler(>=6.4)
                    if #available(iOS 27.0, *) {
                        indices = canvas.drawing.strokes.enumerated().compactMap { index, stroke in
                            canvas.selection.contains(stroke.id) ? index : nil
                        }
                    } else { reporter.onInkShapeCapture(request, .failure(.selectionUnavailable)); return }
                    #else
                    reporter.onInkShapeCapture(request, .failure(.selectionUnavailable)); return
                    #endif
                }
                guard !indices.isEmpty else { reporter.onInkShapeCapture(request, .failure(.emptySource)); return }
                guard indices.count <= NotesInkShapeRecognizer.maximumStrokes else {
                    reporter.onInkShapeCapture(request, .failure(.tooLarge)); return
                }
                reporter.onInkShapeCapture(request, .success(.init(request: request,
                    drawing: canvas.drawing.dataRepresentation(), sourceIndices: indices,
                    generation: coordinator.adoptedGeneration, mutation: coordinator.mutationCounter)))
            }
        }
        if coordinator.loadedBackground != background || coordinator.elements != page.elements || coordinator.paper != page.paper || coordinator.loadedImages != elementImages || coordinator.loadedTextSources != textSources {
            coordinator.loadedTextSources = textSources
            coordinator.loadedImages = elementImages
            coordinator.loadedBackground = background; coordinator.elements = page.elements; coordinator.paper = page.paper
            let size = CGSize(width: page.width, height: page.height)
            let format = UIGraphicsImageRendererFormat(); format.scale = min(2, 2048 / max(size.width, size.height))
            coordinator.backdrop?.image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                NotePageRenderer.draw(page, background: background.flatMap { UIImage(data: $0) }, images: elementImages.compactMapValues { UIImage(data: $0) }, textSources: textSources)
            }
        }
        if let focus, focus.pageID == page.id, coordinator.handledFocusRequest != focus.requestID {
            coordinator.handledFocusRequest = focus.requestID
            if let elementID = focus.elementID,
               let element = page.elements.first(where: { $0.id == elementID }) {
                let rect = CGRect(x: element.frame.x, y: element.frame.y, width: element.frame.width, height: element.frame.height)
                coordinator.showHighlight(rect, zoom: canvas.zoomScale)
                (canvas as? NotesPKCanvasView)?.applySearchFocus(pageRect: rect)
            } else {
                coordinator.clearHighlight()
                (canvas as? NotesPKCanvasView)?.applySearchFocus(pageRect: nil)
            }
            let requestID = focus.requestID
            DispatchQueue.main.async { [weak coordinator] in
                coordinator?.parent.onFocusApplied(requestID)
            }
        }
        if let sourceFocus, documentID == nil || sourceFocus.documentID == documentID,
           sourceFocus.pageID == page.id, coordinator.handledSourceFocus != sourceFocus.requestID {
            coordinator.handledSourceFocus = sourceFocus.requestID
            let rect = sourceFocus.region.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
            if let rect {
                coordinator.showHighlight(rect, zoom: canvas.zoomScale)
                (canvas as? NotesPKCanvasView)?.applySearchFocus(pageRect: rect)
            }
            let requestID = sourceFocus.requestID
            DispatchQueue.main.async { [weak coordinator] in
                coordinator?.parent.onSourceFocusApplied(requestID)
            }
        }
    }
    static func dismantleUIView(_ canvas: PKCanvasView, coordinator: Coordinator) {
        coordinator.flushPendingDrawing()
        Coordinator.unregister(canvas)
    }
    @MainActor final class Coordinator: NSObject, PKCanvasViewDelegate, UIPencilInteractionDelegate {
        private struct MountedCanvas {
            weak var canvas: PKCanvasView?
            weak var coordinator: Coordinator?
            var pageID: UUID
        }
        private static var mounted: [ObjectIdentifier: MountedCanvas] = [:]
        private var backgroundObserver: NSObjectProtocol?
        var linkTapGesture: UITapGestureRecognizer?
        var handledSourceFocus: UUID?

        @objc func openReferenceAtTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let canvas = gesture.view as? PKCanvasView,
                  let onOpenSource = parent.onOpenSource else { return }
            let point = gesture.location(in: canvas)
            // PKCanvasView hosts the page backdrop in its content coordinate
            // space (zoom is applied to the scroll view's content).
            let pagePoint = CGPoint(x: point.x / canvas.zoomScale, y: point.y / canvas.zoomScale)
            for element in parent.page.elements.reversed() {
                guard let source = element.source else { continue }
                let frame = CGRect(x: element.frame.x, y: element.frame.y,
                                   width: element.frame.width, height: element.frame.height).insetBy(dx: -6, dy: -6)
                guard frame.contains(pagePoint) else { continue }
                let excerpt = element.textSourceID.flatMap { parent.textSources[$0.uuidString] } ?? element.text
                onOpenSource(source, excerpt)
                return
            }
        }

        static func register(_ canvas: PKCanvasView, pageID: UUID, coordinator: Coordinator) {
            coordinator.observeBackground()
            mounted[ObjectIdentifier(canvas)] = MountedCanvas(canvas: canvas, coordinator: coordinator, pageID: pageID)
        }
        static func updatePage(_ canvas: PKCanvasView, pageID: UUID) {
            let key = ObjectIdentifier(canvas)
            guard var entry = mounted[key] else { return }
            entry.pageID = pageID
            mounted[key] = entry
        }
        static func unregister(_ canvas: PKCanvasView) {
            mounted.removeValue(forKey: ObjectIdentifier(canvas))?.coordinator?.stopObservingBackground()
        }
        /// Flushes any visible mid-gesture bytes for the given pages through
        /// each canvas's own frozen reporter before assistant reads/exports.
        static func flushPendingStrokes(pageIDs: Set<UUID>) {
            mounted = mounted.filter { $0.value.canvas != nil && $0.value.coordinator != nil }
            for entry in mounted.values where pageIDs.contains(entry.pageID) {
                entry.coordinator?.flushPendingDrawing()
            }
        }

        func observeBackground() {
            guard backgroundObserver == nil else { return }
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushPendingDrawing() }
            }
        }
        func stopObservingBackground() {
            if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
            backgroundObserver = nil
        }
        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
            guard squeeze.phase == .ended else { return }
            performPencilAction(UIPencilInteraction.preferredSqueezeAction, interaction: interaction, location: squeeze.hoverPose?.location)
        }
        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
            performPencilAction(UIPencilInteraction.preferredTapAction, interaction: interaction, location: tap.hoverPose?.location)
        }
        private func performPencilAction(_ action: UIPencilPreferredAction, interaction: UIPencilInteraction, location: CGPoint?) {
            guard action != .ignore, action != .runSystemShortcut, let view = interaction.view else { return }
            let point = location.map {
                CGPoint(x: min(0.95, max(0.05, ($0.x - view.bounds.minX) / max(1, view.bounds.width))),
                        y: min(0.95, max(0.05, ($0.y - view.bounds.minY) / max(1, view.bounds.height))))
            } ?? CGPoint(x: 0.5, y: 0.15)
            parent.onPencilAction(action, point)
        }
        var parent: NotePencilView
        /// Frozen at gesture begin: the reporter closures AND the page
        /// identity they route to, so a page switch mid-gesture can never
        /// deliver old-page ink through a new page's callback.
        private var gestureReporter: NotePencilView?
        weak var backdrop: UIImageView?
        var loadedDrawing: Data?
        var loadedBaseline: NoteDocument?
        var gestureBaseline: NoteDocument?
        /// Generation the canvas bytes actually displayed at gesture begin,
        /// captured here — never read from mutable view state at report time.
        var gestureGeneration: UInt64 = 0
        /// Generation the canvas has actually adopted (see updateUIView).
        var adoptedGeneration: UInt64 = 0
        /// Per-canvas report counter; each delegate report captures the next
        /// value at origin.
        var reportSequence: UInt64 = 0
        /// Bumped on every local mutation (gesture begin, report) so the
        /// editor can fence asynchronous page loads against local activity.
        var mutationCounter: UInt64 = 0

        private func bumpMutation() {
            mutationCounter &+= 1
            parent.onCanvasMutated?(mutationCounter)
        }
        var loadedBackground: Data?
        var loadedTextSources: [String: String] = [:]
        var loadedImages: [UUID: Data] = [:]
        var elements: [NoteElement] = []
        var paper: NotePage.Paper?
        var isApplying = false
        var handledDeleteRequest: UUID?
        var handledCaptureRequest: UUID?
        var handledInkShapeRequest: UUID?
        var handledFocusRequest: UUID?
        var focusHighlightRect: CGRect?
        let focusHighlightLayer = CAShapeLayer()
        var isUsingTool = false
        var pendingDrawing: Data?
        weak var regionGesture: UIPanGestureRecognizer?
        var selectionOrigin: CGPoint?
        let selectionLayer = CAShapeLayer()
        @objc func selectRegion(_ gesture: UIPanGestureRecognizer) {
            guard let canvas = gesture.view as? PKCanvasView else { return }
            let position = gesture.location(in: canvas)
            let point = CGPoint(x: position.x / canvas.zoomScale, y: position.y / canvas.zoomScale)
            if gesture.state == .began {
                selectionOrigin = point
                selectionLayer.fillColor = UIColor.systemBlue.withAlphaComponent(0.12).cgColor
                selectionLayer.strokeColor = UIColor.systemBlue.cgColor
                selectionLayer.lineWidth = 2
                canvas.layer.addSublayer(selectionLayer)
            }
            guard let origin = selectionOrigin else { return }
            let bounds = CGRect(x: min(origin.x, point.x), y: min(origin.y, point.y),
                                width: abs(origin.x - point.x), height: abs(origin.y - point.y))
                .intersection(CGRect(x: 0, y: 0, width: parent.page.width, height: parent.page.height))
            selectionLayer.path = UIBezierPath(rect: bounds.applying(CGAffineTransform(scaleX: canvas.zoomScale, y: canvas.zoomScale))).cgPath
            if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
                selectionLayer.removeFromSuperlayer(); selectionOrigin = nil
                guard gesture.state == .ended, !bounds.isNull, bounds.width >= 8, bounds.height >= 8 else { return }
                let format = UIGraphicsImageRendererFormat(); format.scale = min(2, 2048 / max(bounds.width, bounds.height))
                let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { context in
                    context.cgContext.translateBy(x: -bounds.minX, y: -bounds.minY)
                    backdrop?.image?.draw(in: CGRect(x: 0, y: 0, width: parent.page.width, height: parent.page.height))
                    canvas.drawing.image(from: bounds, scale: format.scale).draw(in: bounds)
                }
                if let data = image.pngData() { parent.onSelectionCapture(bounds, data) }
            }
        }
        func showHighlight(_ rect: CGRect, zoom: CGFloat) {
            focusHighlightRect = rect
            updateHighlightFrame(zoom: zoom)
            focusHighlightLayer.isHidden = false
        }
        func clearHighlight() {
            focusHighlightRect = nil
            focusHighlightLayer.path = nil
            focusHighlightLayer.isHidden = true
        }
        /// The highlight is a sublayer of the page backdrop, so it follows the
        /// same scroll/zoom transform as the rendered paper and the PDF.
        func updateHighlightFrame(zoom: CGFloat) {
            focusHighlightLayer.frame = backdrop?.bounds ?? .zero
            guard let rect = focusHighlightRect, zoom > 0 else { return }
            let scaled = rect.applying(CGAffineTransform(scaleX: zoom, y: zoom))
            focusHighlightLayer.path = UIBezierPath(roundedRect: scaled, cornerRadius: 6).cgPath
        }
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            (scrollView as? NotesPKCanvasView)?.rememberPagePosition()
        }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? NotesPKCanvasView)?.alignPageBackdrop()
            updateHighlightFrame(zoom: scrollView.zoomScale)
        }
        private var inkRevision: UInt64 = 0
        private var renderedInkRevision: UInt64 = 0
        private var requestedInkRevision: UInt64 = 0
        private var refreshScheduled = false
        private(set) var displayRefreshCount = 0

        @discardableResult
        func applyToolIfChanged(_ desired: PKTool, to canvas: PKCanvasView) -> Bool {
            switch (canvas.tool, desired) {
            case let (current as PKInkingTool, next as PKInkingTool) where current == next: return false
            case let (current as PKEraserTool, next as PKEraserTool) where current == next: return false
            case let (current as PKLassoTool, next as PKLassoTool) where current == next: return false
            default: canvas.tool = desired; return true
            }
        }

        /// Reconcile a verified view snapshot only while it is at least as
        /// recent as the actual canvas. A queued SwiftUI update must not
        /// rewind a stroke that finished after that update was prepared.
        func applyDrawingSnapshot(_ data: Data?, generation: UInt64, baseline: NoteDocument?,
                                  mutation: UInt64, to canvas: PKCanvasView) {
            guard !isUsingTool, mutation >= mutationCounter else { return }
            if loadedDrawing != data {
                isApplying = true
                loadedDrawing = data
                canvas.drawing = data.flatMap { try? PKDrawing(data: $0) } ?? PKDrawing()
                isApplying = false
                noteInkRevision()
                scheduleInkDisplayRefresh(canvas)
            }
            loadedBaseline = baseline
            // Register adoption before any next gesture can report this
            // generation, even for equal bytes or an initially empty page.
            // This callback only updates the session's ObservationIgnored
            // provenance map; it must not mutate SwiftUI view state.
            guard adoptedGeneration != generation else { return }
            adoptedGeneration = generation
            parent.onDrawingAdopted?(data, generation)
        }

        func noteInkRevision() { inkRevision &+= 1 }

        /// One request per completed, not-yet-rendered stroke batch. This
        /// never reassigns drawing or rebuilds paper, and never runs from
        /// layout/delegate rendering completion, preventing a refresh loop.
        func scheduleInkDisplayRefresh(_ canvas: PKCanvasView) {
            guard inkRevision != renderedInkRevision, inkRevision != requestedInkRevision, !refreshScheduled else { return }
            refreshScheduled = true
            DispatchQueue.main.async { [weak self, weak canvas] in
                guard let self else { return }
                self.refreshScheduled = false
                guard let canvas, !self.isUsingTool, self.inkRevision != self.renderedInkRevision,
                      self.inkRevision != self.requestedInkRevision else { return }
                self.requestedInkRevision = self.inkRevision
                self.displayRefreshCount += 1
                canvas.setNeedsLayout()
                canvas.setNeedsDisplay()
                canvas.layer.setNeedsDisplay()
            }
        }

        func canvasViewDidFinishRendering(_ canvasView: PKCanvasView) {
            renderedInkRevision = inkRevision
        }

        func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
            gestureBaseline = loadedBaseline
            gestureGeneration = adoptedGeneration
            // Freeze the reporter and its page identity now; the end-of-gesture
            // report must not read whatever `parent` happens to be later.
            gestureReporter = parent
            bumpMutation()
            isUsingTool = true
        }
        /// Single dispatch: when a provenance twin is installed it REPLACES
        /// the legacy callback (never both — a stroke must never produce two
        /// saves). Call sites without the twin keep the original behavior.
        private func reportDrawing(_ data: Data, baseline: NoteDocument?, generation: UInt64, reporter: NotePencilView) {
            reportSequence &+= 1
            let sequence = reportSequence
            bumpMutation()
            if let baseline {
                if let callback = reporter.onVersionedDrawingProvenance {
                    callback(data, baseline, generation, sequence)
                } else if let callback = reporter.onVersionedDrawing {
                    callback(data, baseline)
                } else if let callback = reporter.onDrawingProvenance {
                    callback(data, generation, sequence)
                } else {
                    reporter.onDrawing(data)
                }
            } else {
                if let callback = reporter.onDrawingProvenance {
                    callback(data, generation, sequence)
                } else {
                    reporter.onDrawing(data)
                }
            }
        }
        /// Reports the latest mid-gesture bytes at most once per change. Safe
        /// to call from tool-end, view teardown, backgrounding or an assistant
        /// flush: the gesture's frozen baseline, generation and page reporter
        /// are retained so a later end-of-gesture report only adds newer ink.
        func flushPendingDrawing() {
            guard let data = pendingDrawing else { return }
            pendingDrawing = nil
            let reporter = gestureReporter ?? parent
            reportDrawing(data, baseline: gestureBaseline ?? loadedBaseline, generation: gestureGeneration, reporter: reporter)
        }
        func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
            isUsingTool = false
            flushPendingDrawing()
            gestureReporter = nil
            gestureBaseline = nil
            scheduleInkDisplayRefresh(canvasView)
        }
        func canvasViewSelectionDidChange(_ canvasView: PKCanvasView) {
            #if compiler(>=6.4)
            if #available(iOS 27.0, *) {
                let count = canvasView.selection.count
                DispatchQueue.main.async { [weak self] in self?.parent.onSelectionCount(count) }
            }
            #endif
        }
        init(parent: NotePencilView) { self.parent = parent; mutationCounter = parent.canvasMutation }
        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard !isApplying else { return }
            let data = canvasView.drawing.dataRepresentation()
            guard data != loadedDrawing else { return }
            loadedDrawing = data
            noteInkRevision()
            if isUsingTool { pendingDrawing = data }
            else {
                reportDrawing(data, baseline: loadedBaseline, generation: adoptedGeneration, reporter: parent)
                scheduleInkDisplayRefresh(canvasView)
            }
        }
    }
}
/// Background subviews of a scroll view do not automatically participate in PencilKit's zoom view.
final class NotesPKCanvasView: PKCanvasView {
    var pageSize = CGSize.zero
    weak var pageBackdrop: UIImageView?
    var initialViewport: NoteWorkspaceTabs.Viewport?
    var onViewportChanged: (NoteWorkspaceTabs.Viewport) -> Void = { _ in }
    private var viewportSize = CGSize.zero
    private var pagePosition = CGPoint.zero
    private var lastReportedViewport: NoteWorkspaceTabs.Viewport?
    private var updatingViewport = false
    /// True while a search jump moves the viewport. The jump must not overwrite
    /// the user's remembered reading position with the search viewport.
    private(set) var isProgrammaticViewportUpdate = false
    private var hasPendingSearchFocus = false
    private var pendingSearchFocusRect: CGRect?
    func rememberPagePosition() {
        // UIKit adjusts offsets while rotating. Retain the last position from
        // the old viewport until layout has restored that page-space anchor.
        guard !updatingViewport, !isProgrammaticViewportUpdate, bounds.size == viewportSize, zoomScale > 0 else { return }
        pagePosition = CGPoint(x: max(0, contentOffset.x) / zoomScale,
                               y: max(0, contentOffset.y) / zoomScale)
        let viewport = NoteWorkspaceTabs.Viewport(x: pagePosition.x, y: pagePosition.y, zoom: zoomScale)
        guard viewport != lastReportedViewport else { return }
        lastReportedViewport = viewport
        onViewportChanged(viewport)
    }

    /// Centres `pageRect` (page coordinates) in the viewport, or scrolls to the
    /// page top when nil (flat text without per-run geometry). Zoom is never
    /// pushed above the user's own zoom, and never below a readable 1.0.
    /// Applied immediately when laid out, otherwise on the next layout pass.
    func applySearchFocus(pageRect: CGRect?) {
        hasPendingSearchFocus = true
        pendingSearchFocusRect = pageRect
        applyPendingSearchFocus()
    }

    private func applyPendingSearchFocus() {
        guard hasPendingSearchFocus else { return }
        guard pageSize.width > 0, pageSize.height > 0, bounds.width > 0, bounds.height > 0 else { return }
        hasPendingSearchFocus = false
        let pageRect = pendingSearchFocusRect
        pendingSearchFocusRect = nil
        let previous = isProgrammaticViewportUpdate
        isProgrammaticViewportUpdate = true
        defer { isProgrammaticViewportUpdate = previous }
        let zoom = min(max(zoomScale, 1), maximumZoomScale)
        if zoomScale != zoom { zoomScale = zoom }
        alignPageBackdrop()
        let horizontal = max(0, (bounds.width - pageSize.width * zoom) / 2)
        let vertical = max(0, (bounds.height - pageSize.height * zoom) / 2)
        let maximumX = max(0, pageSize.width * zoom - bounds.width)
        let maximumY = max(0, pageSize.height * zoom - bounds.height)
        var offset = contentOffset
        if horizontal > 0 {
            offset.x = -horizontal
        } else if let pageRect {
            offset.x = min(max(pageRect.midX * zoom - bounds.width / 2, 0), maximumX)
        } else { offset.x = 0 }
        if vertical > 0 {
            offset.y = -vertical
        } else if let pageRect {
            offset.y = min(max(pageRect.midY * zoom - bounds.height / 2, 0), maximumY)
        } else { offset.y = 0 }
        contentOffset = offset
    }
    override func layoutSubviews() {
        guard !updatingViewport else { super.layoutSubviews(); return }
        let resized = bounds.size != viewportSize && bounds.width > 0 && pageSize.width > 0
        let firstLayout = viewportSize == .zero
        updatingViewport = resized
        super.layoutSubviews()
        if resized {
            if firstLayout {
                if let initialViewport {
                    let safe = NoteWorkspaceTabs.Viewport(x: initialViewport.x, y: initialViewport.y, zoom: initialViewport.zoom)
                    zoomScale = safe.zoom
                    pagePosition = CGPoint(x: safe.x, y: safe.y)
                } else { zoomScale = min(1, bounds.width / pageSize.width) }
            }
            viewportSize = bounds.size
            alignPageBackdrop()
            let maximumX = max(0, pageSize.width * zoomScale - bounds.width)
            let maximumY = max(0, pageSize.height * zoomScale - bounds.height)
            contentOffset = CGPoint(x: contentInset.left > 0 ? -contentInset.left : min(maximumX, pagePosition.x * zoomScale),
                                    y: contentInset.top > 0 ? -contentInset.top : min(maximumY, pagePosition.y * zoomScale))
        }
        alignPageBackdrop()
        updatingViewport = false
        rememberPagePosition()
        applyPendingSearchFocus()
    }
    func alignPageBackdrop() {
        if let backdrop = pageBackdrop {
            let frame = CGRect(x: 0, y: 0, width: pageSize.width * zoomScale, height: pageSize.height * zoomScale)
            if backdrop.frame != frame { backdrop.frame = frame }
            // PencilKit may add its rendering subviews after our backdrop.
            // Maintain ordering through public UIView APIs, never by private
            // class names or by flattening/replacing the live drawing.
            if backdrop.superview === self, subviews.first !== backdrop { sendSubviewToBack(backdrop) }
        }
        // Center undersized paper using scroll insets, keeping the paper and
        // PencilKit drawing at the same unshifted page-space origin. Selection
        // coordinates therefore remain valid through zoom and rotation.
        let horizontal = max(0, (bounds.width - pageSize.width * zoomScale) / 2)
        let vertical = max(0, (bounds.height - pageSize.height * zoomScale) / 2)
        let insets = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        if contentInset != insets { contentInset = insets }
        var offset = contentOffset
        if horizontal > 0 { offset.x = -horizontal }
        if vertical > 0 { offset.y = -vertical }
        if contentOffset != offset { contentOffset = offset }
    }
}
#endif
