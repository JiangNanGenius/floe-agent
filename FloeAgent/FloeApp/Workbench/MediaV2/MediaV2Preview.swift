// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import AVKit
import SwiftUI
import UIKit
import FloeWorkbench

struct MediaV2Preview: View {
    @Bindable var session: MediaV2Session
    @AppStorage(MediaDrawingInputPolicy.preferenceKey) private var fingerDrawing = false
    @State private var points: [ImageFreehandStroke.Point] = []
    @State private var originalLayer: MediaPreparedLayer?
    @State private var strokeRevision: Int64?
    @State private var gestureStart: CGPoint?
    @State private var gestureMoved = false
    @State private var featherPreview: CGImage?
    @State private var featherPreviewTask: Task<Void,Never>?
    @State private var featherEpoch = UUID()
    @State private var strokeSelection: ImageSelection?
    var body: some View {
        GeometryReader { geometry in
            let canvas = session.document.canvas ?? .init(width: 1600, height: 1200)
            let fit = min(max(1, geometry.size.width - 28) / CGFloat(canvas.width), max(1, geometry.size.height - 28) / CGFloat(canvas.height))
            let size = CGSize(width: CGFloat(canvas.width) * fit, height: CGFloat(canvas.height) * fit)
            ZStack {
                Color(uiColor: .secondarySystemBackground)
                if session.project.kind == .image {
                    MediaV2CanvasViewport(canvasSize: size, zoom: $session.zoom,
                        resetID: session.viewportResetID,
                        fingerDrawing: MediaV2ImageToolLayout.reservesFingerForEditing(session.tool, fingerDrawing:fingerDrawing,pencilEditing:session.pencilEditing),
                        navigationOnly: !MediaV2ImageToolLayout.editsCanvas(session.tool),
                        onCanvasInput: { source in
                            session.pencilEditing = MediaV2CanvasInputMode.pencilEditing(after:source,current:session.pencilEditing,fingerDrawing:fingerDrawing)
                            if source == .pencil, session.tool == "view.pan" { session.tool = session.lastCanvasEditTool }
                        },
                        onNavigationBegan: cancelInteraction) {
                        canvasSurface(size: size, canvas: canvas)
                    }
                } else {
                    canvasSurface(size: size, canvas: canvas).scaleEffect(session.zoom)
                }
            }.clipped().overlay(alignment: .bottom) {
                if session.project.kind == .image, MediaV2Session.imageWarpToolIDs.contains(session.tool) { MediaV2ImageWarpActionBar(session: session) }
            }
        }
        .onChange(of:session.selectedLayerID) { _,_ in cancelInteraction(); session.cloneSourcePoint = nil;session.cloneDestinationOrigin = nil;session.clonePickSource = false }
        .onDisappear { cancelInteraction() }
        .onChange(of: session.tool) { _, tool in
            cancelInteraction()
            if !MediaV2Session.imageWarpToolIDs.contains(tool) {
                if session.hasUnappliedImageWarp {
                    session.diagnostic = session.unappliedImageWarpReason
                    session.tool = session.imageWarpDraft?.mode == .perspective ? "image.perspective" : "image.distort"
                } else {
                    session.discardImageWarpDraft()
                }
            }
        }
        .onChange(of: session.viewportResetID) { _, _ in cancelInteraction() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(WorkbenchText.t("画布", "Canvas"))
        .accessibilityIdentifier("media.v2.canvas")
    }
    private func canvasSurface(size: CGSize, canvas: MediaCanvas) -> some View {
        ZStack {
            checkerboard
            if let player = session.player { VideoPlayer(player: player) }
            else if let image = featherPreview ?? session.imageWarpPreview ?? (session.colorShowsOriginal ? session.preview : session.colorPreview ?? session.preview) {
                Image(decorative: image, scale: 1)
                    .allowedDynamicRange(session.project.kind == .video && session.document.canvas?.videoColorProfile?.isHDR == true ? .high : nil)
                    .resizable().aspectRatio(contentMode: .fit)
            } else if session.project.kind == .video {
                VStack(spacing: 12) {
                    Image(systemName: "film").font(.largeTitle)
                    Text(WorkbenchText.t("导入素材开始剪辑", "Import media to start editing")).font(.callout)
                }.foregroundStyle(.secondary)
            }
            if session.project.kind == .image {
                Group {
                    if MediaV2Session.imageWarpToolIDs.contains(session.tool) { MediaV2ImageWarpCanvasOverlay(session: session) }
                    else { interaction(size: size, canvas: canvas) }
                }.allowsHitTesting(!session.saving && !session.canvasLayoutInProgress && !session.processingTool && MediaV2ImageToolLayout.editsCanvas(session.tool))
            } else if session.tool == "video.motion-path" { MediaV2MotionPathOverlay(session: session) }
            if session.project.kind == .video, session.tool == "video.tracking" { MediaV2TrackingOverlay(session: session) }
        }
        .frame(width: size.width, height: size.height)
        .overlay { Rectangle().stroke(Color.secondary.opacity(0.25), lineWidth: 1).allowsHitTesting(false) }
    }
    private var checkerboard: some View {
        SwiftUI.Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            for row in 0...Int(size.height / 12) {
                for column in 0...Int(size.width / 12) where (row + column) % 2 == 0 {
                    context.fill(Path(CGRect(x: column * 12, y: row * 12, width: 12, height: 12)), with: .color(.black.opacity(0.07)))
                }
            }
        }.accessibilityHidden(true)
    }
    private func interaction(size: CGSize, canvas: MediaCanvas) -> some View {
        SwiftUI.Canvas { context, bounds in
            if session.showSelection, let selection = session.selection {
                for shape in selection.shapes {
                    let path = selectionPath(shape.kind, points: shape.points, size: bounds)
                    context.stroke(path, with: .color(.white), lineWidth: 2)
                    context.stroke(path, with: .color(.accentColor), style: .init(lineWidth: 1, dash: [5, 3]))
                }
            }
            if !session.polygonPoints.isEmpty {
                context.stroke(selectionPath(.lasso, points: session.polygonPoints, size: bounds, close: false),
                    with: .color(.accentColor), style: .init(lineWidth: 1.5, dash: [4, 3]))
                for point in session.polygonPoints {
                    context.fill(Path(ellipseIn: CGRect(x: point.x * bounds.width - 3, y: point.y * bounds.height - 3, width: 6, height: 6)), with: .color(.accentColor))
                }
            }
            if ["image.clone","image.heal"].contains(session.tool),let source = session.cloneSourcePoint {
                let origin = session.cloneDestinationOrigin ?? points.first
                let current = points.last
                let x = source.x + (session.cloneAligned ? (current?.x ?? origin?.x ?? 0)-(origin?.x ?? 0) : 0)
                let y = source.y + (session.cloneAligned ? (current?.y ?? origin?.y ?? 0)-(origin?.y ?? 0) : 0)
                var marker = Path();marker.move(to:.init(x:x*bounds.width-7,y:y*bounds.height));marker.addLine(to:.init(x:x*bounds.width+7,y:y*bounds.height))
                marker.move(to:.init(x:x*bounds.width,y:y*bounds.height-7));marker.addLine(to:.init(x:x*bounds.width,y:y*bounds.height+7))
                context.stroke(marker,with:.color(.white),lineWidth:3);context.stroke(marker,with:.color(.accentColor),lineWidth:1)
            }
            if !points.isEmpty {
                if session.tool == "image.patch",let first = points.first,let last = points.last,let selection = session.selection {
                    var ghost = context
                    ghost.translateBy(x:(last.x-first.x)*bounds.width,y:(last.y-first.y)*bounds.height)
                    for shape in selection.shapes {
                        ghost.stroke(selectionPath(shape.kind,points:shape.points,size:bounds),with:.color(.orange),style:.init(lineWidth:1.5,dash:[4,3]))
                    }
                } else if session.tool == "image.feather-brush", let current = points.last {
                    let diameter = session.featherDiameter * bounds.width / CGFloat(canvas.width)
                    let tip = Path(ellipseIn:CGRect(x:current.x*bounds.width-diameter/2,y:current.y*bounds.height-diameter/2,width:diameter,height:diameter))
                    context.stroke(tip,with:.color(.black.opacity(0.65)),lineWidth:2)
                    context.stroke(tip,with:.color(.white),lineWidth:1)
                } else if MediaV2Session.usesDirectStroke(session.tool) {
                    let displayed = session.tool == "image.gradient" ? [points.first!,points.last!] : points
                    let path = selectionPath(.lasso, points: displayed, size: bounds, close: false)
                    context.stroke(path, with: .color(session.tool == "image.eraser" ? .white.opacity(0.7) : .accentColor), style: .init(lineWidth: max(1, session.brushWidth * bounds.width / CGFloat(canvas.width)), lineCap: .round, lineJoin: .round))
                } else if session.tool == "move", let first = points.first, let last = points.last {
                    let start = CGPoint(x: first.x * bounds.width, y: first.y * bounds.height)
                    let end = CGPoint(x: last.x * bounds.width, y: last.y * bounds.height)
                    var guide = Path(); guide.move(to: start); guide.addLine(to: end)
                    context.stroke(guide, with: .color(.accentColor), style: .init(lineWidth: 1.5, dash: [5, 3]))
                    let dx = Int(((last.x - first.x) * Double(canvas.width)).rounded())
                    let dy = Int(((last.y - first.y) * Double(canvas.height)).rounded())
                    context.draw(Text("Δ \(dx), \(dy) px").font(.caption2).foregroundColor(.accentColor),
                                 at: end, anchor: .bottomLeading)
                } else {
                    context.stroke(selectionPath(session.tool == "image.ellipse" ? .ellipse : session.tool.contains("lasso") || session.tool.contains("polygon") ? .lasso : .rectangle, points: points, size: bounds), with: .color(.accentColor), style: .init(lineWidth: 1, dash: [5, 3]))
                }
            }
        }
        .contentShape(Rectangle())
        // Show the real coverage mask (including applied or previewed
        // feather) instead of drawing a second, unrelated outline.
        .overlay {
            if session.showSelection, let selection = session.selectionDisplay,
               selection.bitmap != nil || selection.feather > 0.0001 {
                MediaV2SelectionMaskOverlay(selection: selection, canvas: canvas,
                    maxEdge: 512, opacity: selection.bitmap == nil ? 0.18 : 0.3)
            }
        }
        .overlay {
            if session.tool == "image.patch",session.showSelection,let selection = session.selection,selection.bitmap != nil,
               let first = points.first,let last = points.last {
                MediaV2SelectionMaskOverlay(selection:selection,canvas:canvas,maxEdge:512,opacity:0.6)
                    .offset(x:(last.x-first.x)*size.width,y:(last.y-first.y)*size.height)
            }
        }
        // UIKit owns the touch sequence for every tool that edits the
        // artboard: pressure for ink, coalesced Pencil samples for selection,
        // move and crop, and taps for wand/polygon/eyedropper. A parent
        // SwiftUI drag recognizer would compete with the scroll view and could
        // commit a stray selection after a pinch begins.
        .overlay {
            if MediaV2Session.usesDirectStroke(session.tool) {
                WorkbenchPressureSurface(fingerDrawing: fingerDrawing, onChanged: { point, pressure in
                    if points.isEmpty { originalLayer = session.selectedLayer; strokeRevision = session.document.revision; strokeSelection = session.selection }
                    var sample = normalized(point, size: size)
                    sample.pressure = pressure
                    points.append(sample)
                    if points.count > 10_000 { points.removeSubrange(1..<100) }
                    if session.tool == "image.feather-brush" { startFeatherPreview() }
                }, onEnded: {
                    defer { resetCanvasEdit() }
                    guard !points.isEmpty, MediaV2Session.usesDirectStroke(session.tool) else { return }
                    submitToolPoints()
                }, onCancelled: cancelInteraction)
            } else if MediaV2ImageToolLayout.editsCanvas(session.tool) {
                MediaV2CanvasEditSurface(
                    allowsFinger: !session.pencilEditing || fingerDrawing,
                    onBegan: { beginCanvasEdit($0, size: size) },
                    onChanged: { continueCanvasEdit($0, size: size) },
                    onEnded: { finishCanvasEdit($0, size: size) },
                    onCancelled: cancelInteraction)
                    .accessibilityIdentifier("media.v2.canvas.edit")
            }
        }
    }
    private func beginCanvasEdit(_ location: CGPoint, size: CGSize) {
        guard !session.canvasLayoutInProgress else { return }
        gestureStart = location
        gestureMoved = false
        originalLayer = session.selectedLayer
        strokeRevision = session.document.revision
        points = MediaV2ImageToolLayout.tapTools.contains(session.tool) ? [] : [normalized(location, size: size)]
    }
    private func continueCanvasEdit(_ location: CGPoint, size: CGSize) {
        guard !session.canvasLayoutInProgress else { return }
        if movedBeyondTapSlop(location) { gestureMoved = true }
        guard !MediaV2ImageToolLayout.tapTools.contains(session.tool) else { return }
        let point = normalized(location, size: size)
        if let last = points.last {
            let dx = abs(point.x - last.x) * Double(size.width)
            let dy = abs(point.y - last.y) * Double(size.height)
            guard dx + dy > 0.5 else { return }
        }
        points.append(point)
        if points.count > 10_000 { points.removeSubrange(1..<100) }
    }
    private func finishCanvasEdit(_ location: CGPoint, size: CGSize) {
        defer { resetCanvasEdit() }
        guard !session.canvasLayoutInProgress else { return }
        if movedBeyondTapSlop(location) { gestureMoved = true }
        let point = normalized(location, size: size)
        if MediaV2ImageToolLayout.tapTools.contains(session.tool) {
            guard !gestureMoved else { return }
            handleCanvasTap(point)
            return
        }
        guard gestureMoved, !points.isEmpty else { return }
        if let last = points.last, last != point { points.append(point) }
        if session.tool == "move" {
            if let layer = originalLayer, let revision = strokeRevision,
               let first = points.first, let last = points.last {
                session.moveDisplayedLayer(layer, delta: .init(x: last.x - first.x, y: last.y - first.y), revision: revision)
            }
            return
        }
        submitToolPoints()
    }
    private func movedBeyondTapSlop(_ location: CGPoint) -> Bool {
        guard let start = gestureStart else { return false }
        return max(abs(location.x - start.x), abs(location.y - start.y)) > MediaV2ImageToolLayout.tapSlop
    }
    private func handleCanvasTap(_ point: ImageFreehandStroke.Point) {
        switch session.tool {
        case "image.wand":
            var input=MediaV2ToolInput();input.points=[point];input.number=session.wandTolerance;input.property=session.selectionMode.rawValue;input.expectedRevision=session.document.revision
            Task{do{_=try await session.performTool("image.wand",input:input)}catch{session.diagnostic=error.localizedDescription}}
        case "image.polygon":
            if session.polygonPoints.count < 2048 { session.polygonPoints.append(point) }
        case "image.eyedropper":
            var input = MediaV2ToolInput(); input.points = [point]
            Task { do { _ = try await session.performTool("image.eyedropper", input: input) } catch { session.diagnostic = error.localizedDescription } }
        default:
            break
        }
    }
    private func resetCanvasEdit() {
        featherEpoch = UUID()
        featherPreviewTask?.cancel(); featherPreviewTask = nil; featherPreview = nil; strokeSelection = nil
        points = []
        originalLayer = nil
        strokeRevision = nil
        gestureStart = nil
        gestureMoved = false
    }
    private func cancelInteraction() {
        resetCanvasEdit()
    }
    private func startFeatherPreview() {
        guard featherPreviewTask == nil, let layer = originalLayer, let revision = strokeRevision,
              let canvas = session.document.canvas else { return }
        let epoch = featherEpoch, selected = strokeSelection
        featherPreviewTask = Task { @MainActor in
            var lastSamples: [ImageFreehandStroke.Point] = []
            do {
                let assets = try session.resolvedAssets()
                while !Task.isCancelled, epoch == featherEpoch, session.tool == "image.feather-brush",
                      session.document.revision == revision, session.selection == selected {
                    let samples = points
                    if samples != lastSamples {
                        lastSamples = samples
                        var draft = session.document
                        guard let index = draft.layers.firstIndex(where:{ $0.id == layer.id }) else { return }
                        draft.layers[index].mask = try MediaNativeFeatherBrush.appending(to:layer,document:draft,points:samples,
                            diameter:session.featherDiameter,strength:session.featherStrength,selection:selected)
                        let image = try await session.imageRenderer.renderPrepared(draft,canvas:.init(width:canvas.width,height:canvas.height),
                            resolveAsset:{ assets[$0] },previewMaxEdge:768,outputMaxEdge:768)
                        guard !Task.isCancelled, epoch == featherEpoch, session.document.revision == revision else { return }
                        featherPreview = image
                    }
                    try await Task.sleep(for:.milliseconds(42))
                }
            } catch is CancellationError {} catch {
                if epoch == featherEpoch { session.diagnostic = error.localizedDescription }
            }
        }
    }
    private func submitToolPoints() {
        guard let first = points.first, let last = points.last else { return }
        if MediaV2Session.usesDirectStroke(session.tool),session.selectedLayerID != originalLayer?.id {
            session.diagnostic = MediaPreparedCoreError.documentChanged.localizedDescription;return
        }
        var input = MediaV2ToolInput(); input.expectedRevision = strokeRevision ?? session.document.revision
        if MediaV2Session.usesDirectStroke(session.tool) { input.objectID = originalLayer?.id }
        input.number = session.brushWidth; input.color = session.colorHex
        let tool = session.tool
        if tool == "image.feather-brush" {
            guard session.selection == strokeSelection else { return }
            input.number = session.featherDiameter; input.secondary = session.featherStrength
        }
        input.points = ["image.rectangle", "image.ellipse", "image.crop"].contains(tool) ? [first, last] : points
        if tool == "image.wand"{input.number=session.wandTolerance;input.property=session.selectionMode.rawValue}
        input.flag = session.tool == "image.eraser" ? session.eraserRestores : nil
        if ["image.clone","image.heal"].contains(tool) {
            if session.clonePickSource { session.cloneSourcePoint = first;session.cloneDestinationOrigin = nil;session.clonePickSource = false;return }
            guard var source = session.cloneSourcePoint else { session.diagnostic = WorkbenchText.t("请先设置取样点。", "Set a sample point first.");return }
            if session.cloneAligned {
                if let origin = session.cloneDestinationOrigin { source.x += first.x-origin.x;source.y += first.y-origin.y }
                else { session.cloneDestinationOrigin = first }
            }
            input.points = [source]+points;input.secondary = tool == "image.heal" ? session.repairStrength : session.sampleBrushStrength
        } else if tool == "image.patch" {
            guard hypot(last.x-first.x,last.y-first.y)>=0.001 else { return }
            input.points = [first,last];input.secondary = session.repairStrength
        } else if tool == "image.smudge" {
            guard points.count>=2 else { return };input.secondary = session.sampleBrushStrength
        } else if tool == "image.gradient" {
            guard points.count>=2 else { return }
            input.points = [first,last];input.number = session.brushOpacity;input.text = session.gradientLastHex;input.flag = session.gradientRadial
        } else if ["image.blur-brush","image.sharpen-brush"].contains(tool) { input.secondary = session.brushEffectAmount }
        if tool == "image.crop" { input.property = "canvas" }
        else if ["image.rectangle", "image.ellipse", "image.lasso"].contains(tool) { input.property = session.selectionMode.rawValue }
        Task { do { _ = try await session.performTool(tool, input: input) } catch { session.diagnostic = error.localizedDescription } }
    }
    private func normalized(_ point: CGPoint, size: CGSize) -> ImageFreehandStroke.Point {
        .init(x: min(1, max(0, Double(point.x / max(1, size.width)))), y: min(1, max(0, Double(point.y / max(1, size.height)))))
    }
    private func selectionPath(_ kind: ImageSelectionKind, points: [ImageFreehandStroke.Point], size: CGSize, close: Bool = true) -> Path {
        guard let first = points.first, let last = points.last else { return Path() }
        let a = CGPoint(x: first.x * size.width, y: first.y * size.height), b = CGPoint(x: last.x * size.width, y: last.y * size.height)
        let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        if kind == .ellipse { return Path(ellipseIn: rect) }
        if kind == .rectangle { return Path(rect) }
        return Path { path in path.move(to: a); for point in points.dropFirst() { path.addLine(to: CGPoint(x: point.x * size.width, y: point.y * size.height)) }; if close { path.closeSubpath() } }
    }
}

/// Admission rules for one direct-edit gesture on the artboard. Kept pure so
/// Pencil/finger ownership and cancellation are testable without synthesizing
/// UIKit touch sequences.
struct MediaV2CanvasTouchPolicy {
    enum Admission: Equatable { case begin, ignore, cancel }
    private(set) var source: UITouch.TouchType?
    var allowsFinger: Bool
    init(allowsFinger: Bool = true) { self.allowsFinger = allowsFinger }

    func allows(_ type: UITouch.TouchType) -> Bool {
        switch type {
        case .pencil, .indirect, .indirectPointer: return true
        case .direct: return allowsFinger
        @unknown default: return false
        }
    }
    /// A Pencil always owns the surface, even while a palm or previous finger
    /// touch is present. A second finger cancels the edit so the enclosing
    /// scroll view can take over pan/zoom.
    mutating func began(_ type: UITouch.TouchType, otherTouches: Int) -> Admission {
        if let source {
            if source == .pencil { return .ignore }
            if type == .pencil {
                // The Pencil replaces the in-progress finger draft. The view
                // discards that draft explicitly; the Pencil stays the source
                // so the eventual lift commits instead of cancelling.
                self.source = .pencil
                return .begin
            }
            self.source = nil
            return .cancel
        }
        guard allows(type) else { return .ignore }
        if type != .pencil, otherTouches > 1 { return .cancel }
        source = type
        return .begin
    }
    mutating func finished() -> Bool {
        defer { source = nil }
        return source != nil
    }
    mutating func cancel() { source = nil }
}

/// Native touch surface for selection, move, crop and tap tools. It reports
/// canvas-local points in the same coordinate space as the displayed artboard,
/// so pan and zoom remain owned by the enclosing scroll view.
struct MediaV2CanvasEditSurface: UIViewRepresentable {
    var allowsFinger = true
    var onBegan: (CGPoint) -> Void
    var onChanged: (CGPoint) -> Void
    var onEnded: (CGPoint) -> Void
    var onCancelled: () -> Void

    func makeUIView(context: Context) -> MediaV2CanvasTouchView {
        let view = MediaV2CanvasTouchView()
        configure(view)
        return view
    }
    func updateUIView(_ view: MediaV2CanvasTouchView, context: Context) { configure(view) }
    private func configure(_ view: MediaV2CanvasTouchView) {
        view.allowsFinger = allowsFinger
        view.onBegan = onBegan
        view.onChanged = onChanged
        view.onEnded = onEnded
        view.onCancelled = onCancelled
    }
}

final class MediaV2CanvasTouchView: UIView {
    var onBegan: ((CGPoint) -> Void)?
    var onChanged: ((CGPoint) -> Void)?
    var onEnded: ((CGPoint) -> Void)?
    var onCancelled: (() -> Void)?
    var allowsFinger = true {
        didSet {
            guard oldValue != allowsFinger else { return }
            policy.allowsFinger = allowsFinger
            if !allowsFinger, policy.source == .direct { cancelActive() }
        }
    }
    private var policy = MediaV2CanvasTouchPolicy()
    private var activeTouch: UITouch?
    private var hasActiveTouch = false
    var isEditing: Bool { hasActiveTouch }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        isOpaque = false
        isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let live = (event?.allTouches ?? touches).filter {
            $0.phase == .began || $0.phase == .moved || $0.phase == .stationary
        }.count
        let ordered = touches.sorted { rank($0.type) < rank($1.type) }
        guard let touch = ordered.first else { return }
        if admitBegan(touch.type, at: touch.location(in: self), otherTouches: max(1, live)) {
            activeTouch = touch
        }
    }
    /// Applies one admission decision to the callback sequence. Internal so
    /// tests can prove the finger→Pencil replacement and palm rejection
    /// without synthesizing hardware UITouch objects.
    @discardableResult
    func admitBegan(_ type: UITouch.TouchType, at point: CGPoint, otherTouches: Int) -> Bool {
        switch policy.began(type, otherTouches: otherTouches) {
        case .begin:
            if hasActiveTouch { onCancelled?() }
            hasActiveTouch = true
            onBegan?(point)
            return true
        case .cancel:
            cancelActive()
            return false
        case .ignore:
            return false
        }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        let samples = event?.coalescedTouches(for: touch) ?? [touch]
        for sample in samples { onChanged?(sample.location(in: self)) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        if let coalesced = event?.coalescedTouches(for: touch), !coalesced.isEmpty {
            for sample in coalesced { onChanged?(sample.location(in: self)) }
        }
        let point = touch.location(in: self)
        onChanged?(point)
        activeTouch = nil
        finishActiveEdit(at: point)
    }
    /// Ends the admitted edit exactly once; returns whether it committed.
    @discardableResult
    func finishActiveEdit(at point: CGPoint) -> Bool {
        let commits = policy.finished()
        hasActiveTouch = false
        if commits { onEnded?(point) } else { onCancelled?() }
        return commits
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        cancelActive()
    }
    private func cancelActive() {
        guard hasActiveTouch || policy.source != nil else { return }
        activeTouch = nil
        hasActiveTouch = false
        policy.cancel()
        onCancelled?()
    }
    private func rank(_ type: UITouch.TouchType) -> Int {
        switch type {
        case .pencil: 0
        case .indirect: 1
        case .indirectPointer: 2
        case .direct: 3
        @unknown default: 4
        }
    }
}

/// Observe the input source without recognizing a competing canvas gesture.
/// Finger taps, palms and two-finger navigation never switch away from Pencil.
enum MediaV2CanvasInputMode {
    static func pencilEditing(after input: UITouch.TouchType, current: Bool, fingerDrawing: Bool) -> Bool {
        switch input {
        case .pencil: MediaImageCanvasControls.pencilEditing(after:.pencil,current:current,fingerDrawing:fingerDrawing)
        case .indirect, .indirectPointer: MediaImageCanvasControls.pencilEditing(after:.pointer,current:current,fingerDrawing:fingerDrawing)
        case .direct: MediaImageCanvasControls.pencilEditing(after:.finger,current:current,fingerDrawing:fingerDrawing)
        @unknown default: current
        }
    }
    static func deliberateFingerDrag(from: CGPoint, to: CGPoint, multipleContacts: Bool) -> Bool {
        MediaImageCanvasControls.deliberateFingerDrag(distance:hypot(to.x-from.x,to.y-from.y),multipleContacts:multipleContacts)
    }
}

private final class MediaV2CanvasInputProbe: UIGestureRecognizer {
    var observe: ((UITouch.TouchType) -> Void)?
    var pencilContact: ((Bool) -> Void)?
    private var pencil: UITouch?
    private var finger: UITouch?
    private var origin = CGPoint.zero
    private var navigated = false
    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    override func touchesBegan(_ touches:Set<UITouch>,with event:UIEvent) {
        if let stylus = touches.first(where:{ $0.type == .pencil }) {
            pencil = stylus; pencilContact?(true); navigated = true; observe?(.pencil)
        }
        else if touches.contains(where:{ $0.type == .indirectPointer || $0.type == .indirect }) { observe?(.indirectPointer) }
        let direct = touches.filter { $0.type == .direct }
        if direct.count == 1, finger == nil, let first = direct.first {
            finger = first; origin = first.location(in:view)
        } else if !direct.isEmpty { navigated = true }
        if (event.allTouches ?? touches).count > 1 { navigated = true }
    }
    override func touchesEnded(_ touches:Set<UITouch>,with event:UIEvent) {
        if !navigated, let finger, touches.contains(finger) {
            let end = finger.location(in:view)
            if MediaV2CanvasInputMode.deliberateFingerDrag(from:origin,to:end,multipleContacts:navigated) { observe?(.direct) }
        }
        if let pencil, touches.contains(pencil) { self.pencil = nil; pencilContact?(false) }
        if !(event.allTouches ?? touches).contains(where:{ $0.phase == .began || $0.phase == .moved || $0.phase == .stationary }) {
            state = .failed
        }
    }
    override func touchesCancelled(_ touches:Set<UITouch>,with event:UIEvent) { state = .failed }
    override func reset() {
        super.reset()
        if pencil != nil { pencil = nil; pencilContact?(false) }
        finger = nil; navigated = false
    }
}

/// UIKit owns pinch and pan so Pencil/mouse edits retain their original
/// coordinate space. Finger drawing reserves a single finger for ink.
struct MediaV2CanvasViewport<Content: View>: UIViewControllerRepresentable {
    let canvasSize: CGSize
    @Binding var zoom: Double
    let resetID: UUID
    let fingerDrawing: Bool
    var navigationOnly = false
    var onCanvasInput: (UITouch.TouchType) -> Void = { _ in }
    var onNavigationBegan: () -> Void = {}
    @ViewBuilder let content: () -> Content

    func makeUIViewController(context: Context) -> MediaV2CanvasViewportController<Content> {
        MediaV2CanvasViewportController(content: content())
    }
    func updateUIViewController(_ controller: MediaV2CanvasViewportController<Content>, context: Context) {
        controller.onCanvasInput = onCanvasInput
        controller.update(content: content(), canvasSize: canvasSize, zoom: zoom,
            resetID: resetID, fingerDrawing: fingerDrawing, navigationOnly: navigationOnly, onNavigationBegan: onNavigationBegan) { zoom = $0 }
    }
}

@MainActor
final class MediaV2CanvasViewportController<Content: View>: UIViewController, UIScrollViewDelegate {
    var onCanvasInput: ((UITouch.TouchType) -> Void)?
    let scrollView = UIScrollView()
    private let host: UIHostingController<Content>
    private var canvasSize = CGSize(width: 1, height: 1)
    private var resetID: UUID?
    private var updating = false
    private var onZoom: ((Double) -> Void)?
    private var onNavigationBegan: (() -> Void)?
    private var viewportSize = CGSize.zero
    private var normalPanTouches = 1
    private var pencilContact = false

    init(content: Content) { host = UIHostingController(rootView: content); super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.minimumZoomScale = 0.25
        scrollView.maximumZoomScale = 4
        scrollView.bouncesZoom = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delaysContentTouches = false
        scrollView.delegate = self
        scrollView.panGestureRecognizer.allowedScrollTypesMask = .all
        let probe = MediaV2CanvasInputProbe(target:nil,action:nil)
        probe.cancelsTouchesInView = false
        probe.delaysTouchesBegan = false; probe.delaysTouchesEnded = false
        probe.observe = { [weak self] in self?.onCanvasInput?($0) }
        probe.pencilContact = { [weak self] down in
            guard let self else { return }
            pencilContact = down
            scrollView.panGestureRecognizer.minimumNumberOfTouches = down ? 2 : normalPanTouches
        }
        scrollView.addGestureRecognizer(probe)
        let pencilHover = UIHoverGestureRecognizer(target:self,action:#selector(observedPencilHover(_:)))
        pencilHover.allowedTouchTypes = [NSNumber(value:UITouch.TouchType.pencil.rawValue)]
        pencilHover.cancelsTouchesInView = false
        scrollView.addGestureRecognizer(pencilHover)
        // Pencil and pointer input go directly to the existing editing surface.
        scrollView.panGestureRecognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        view.addSubview(scrollView)
        addChild(host)
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        scrollView.addSubview(host.view)
        host.didMove(toParent: self)
    }
    @objc private func observedPencilHover(_ gesture: UIHoverGestureRecognizer) {
        if gesture.state == .began { onCanvasInput?(.pencil) }
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = scrollView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let previous = viewportSize
        let scale = max(0.25, scrollView.zoomScale)
        let center = previous == .zero ? CGPoint(x: 0.5, y: 0.5) : CGPoint(
            x: (scrollView.contentOffset.x + previous.width / 2) / scale / canvasSize.width,
            y: (scrollView.contentOffset.y + previous.height / 2) / scale / canvasSize.height)
        centerCanvas()
        if previous != size {
            viewportSize = size
            scrollView.setContentOffset(clampedOffset(CGPoint(
                x: center.x * canvasSize.width * scale - size.width / 2,
                y: center.y * canvasSize.height * scale - size.height / 2)), animated: false)
        }
    }
    func update(content: Content, canvasSize: CGSize, zoom: Double, resetID: UUID,
                fingerDrawing: Bool, navigationOnly: Bool = false, onNavigationBegan: @escaping () -> Void = {}, onZoom: @escaping (Double) -> Void) {
        loadViewIfNeeded()
        updating = true
        defer { updating = false }
        self.onZoom = onZoom
        self.onNavigationBegan = onNavigationBegan
        host.rootView = content
        normalPanTouches = navigationOnly ? 1 : fingerDrawing ? 2 : 1
        scrollView.panGestureRecognizer.minimumNumberOfTouches = pencilContact ? 2 : normalPanTouches
        scrollView.panGestureRecognizer.allowedTouchTypes = navigationOnly
            ? [UITouch.TouchType.direct, .pencil, .indirectPointer].map { NSNumber(value: $0.rawValue) }
            : [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        let oldScale = max(0.25, scrollView.zoomScale)
        let center = CGPoint(
            x: (scrollView.contentOffset.x + scrollView.bounds.width / 2) / oldScale / self.canvasSize.width,
            y: (scrollView.contentOffset.y + scrollView.bounds.height / 2) / oldScale / self.canvasSize.height)
        let resized = self.canvasSize != canvasSize
        if resized {
            scrollView.setZoomScale(1, animated: false)
            self.canvasSize = CGSize(width: max(1, canvasSize.width), height: max(1, canvasSize.height))
            host.view.frame = CGRect(origin: .zero, size: self.canvasSize)
            scrollView.contentSize = self.canvasSize
        }
        let scale = CGFloat(zoom.isFinite ? min(4, max(0.25, zoom)) : 1)
        if abs(scrollView.zoomScale - scale) > 0.001 { scrollView.setZoomScale(scale, animated: false) }
        centerCanvas()
        if self.resetID != resetID {
            scrollView.setContentOffset(CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top), animated: false)
        } else if resized {
            let offset = CGPoint(x: center.x * self.canvasSize.width * scale - scrollView.bounds.width / 2,
                                 y: center.y * self.canvasSize.height * scale - scrollView.bounds.height / 2)
            scrollView.setContentOffset(clampedOffset(offset), animated: false)
        }
        self.resetID = resetID
    }
    private func centerCanvas() {
        let horizontal = max(0, (scrollView.bounds.width - canvasSize.width * scrollView.zoomScale) / 2)
        let vertical = max(0, (scrollView.bounds.height - canvasSize.height * scrollView.zoomScale) / 2)
        let inset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        if scrollView.contentInset != inset { scrollView.contentInset = inset }
    }
    private func clampedOffset(_ offset: CGPoint) -> CGPoint {
        let inset = scrollView.contentInset
        return CGPoint(
            x: min(max(-inset.left, offset.x), max(-inset.left, scrollView.contentSize.width - scrollView.bounds.width + inset.right)),
            y: min(max(-inset.top, offset.y), max(-inset.top, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)))
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { host.view }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { if !updating { onNavigationBegan?() } }
    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) { if !updating { onNavigationBegan?() } }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerCanvas()
        if !updating { onZoom?(Double(scrollView.zoomScale)) }
    }
    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if !updating { onZoom?(Double(scale)) }
    }
}

struct MediaV2Timeline: View {
    @Bindable var session: MediaV2Session
    @State private var rulerOrigin:CGFloat=0
    @State private var headOrigin=0.0
    private var scale:CGFloat{MediaTimelineViewportMath.scale(zoom:session.timelineZoom)}
    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width - 110, CGFloat(max(20, session.duration + 3)) * scale)
            ScrollView(.vertical) {
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        Text(WorkbenchText.t("时间线", "Timeline")).font(.caption2.weight(.medium)).frame(height: 44)
                        ForEach(session.document.trackGraph.tracks) { track in
                            Button { session.select(track) } label: { Label(track.name, systemImage: track.kind == .audio ? "waveform" : track.kind == .caption ? "captions.bubble" : "film").font(.caption2).lineLimit(1).frame(width: 100, height: 54, alignment: .leading) }
                                .buttonStyle(.plain).padding(.leading, 8).background(session.selectedTrackID == track.id ? Color.accentColor.opacity(0.1) : .clear)
                        }
                    }.frame(width: 110)
                    Divider()
                    ScrollView(.horizontal) {
                        VStack(spacing: 0) {
                            ZStack(alignment:.topLeading){
                                SwiftUI.Canvas{context,_ in
                                    let step=[0.1,0.2,0.5,1,2,5,10,30,60,120,300].first{$0*Double(scale)>=80} ?? 300
                                    for seconds in stride(from:0.0,through:max(20,session.duration+3),by:step){
                                        let x=CGFloat(seconds)*scale
                                        context.draw(Text(MusicWorkbenchFormat.time(seconds)).font(.system(size:10)).foregroundColor(.secondary),at:.init(x:x+4,y:9),anchor:.topLeading)
                                        var tick=Path();tick.move(to:.init(x:x,y:31));tick.addLine(to:.init(x:x,y:44));context.stroke(tick,with:.color(.secondary.opacity(0.6)),lineWidth:1)
                                    }
                                }
                                MediaV2TimelineTouchSurface(mode:.ruler,identifier:"media.v2.timeline.ruler",onTap:{x in seek(x)},onBegin:{x in rulerOrigin=x;seek(x)},onChange:{dx in seek(rulerOrigin+dx)},onEnd:{dx in seek(rulerOrigin+dx)})
                                TimelineView(.periodic(from:.now,by:0.1)){_ in
                                    let current=session.player?.currentTime().seconds ?? session.playhead
                                    let time=current.isFinite ? max(0,current):0
                                    Image(systemName:"triangle.fill").rotationEffect(.degrees(180)).font(.system(size:14)).foregroundStyle(Color.accentColor)
                                        .frame(width:44,height:44,alignment:.bottom)
                                        .overlay{MediaV2TimelineTouchSurface(mode:.playhead,identifier:"media.v2.timeline.playhead",onBegin:{_ in headOrigin=time},onChange:{dx in session.scrub(headOrigin+Double(dx/scale))},onEnd:{dx in session.scrub(headOrigin+Double(dx/scale))})}
                                        .offset(x:CGFloat(time)*scale-22)
                                }
                            }.frame(height:44).accessibilityElement(children:.contain)
                                .accessibilityLabel(WorkbenchText.t("时间标尺", "Time ruler"))
                                .accessibilityAdjustableAction{direction in session.scrub(session.playhead+(direction == .increment ? 1:-1))}
                            ZStack(alignment: .topLeading) {
                                VStack(spacing: 0) {
                                    ForEach(session.document.trackGraph.tracks) { track in
                                        ZStack(alignment: .leading) {
                                            Rectangle().fill(Color.secondary.opacity(0.05))
                                            ForEach(track.clips) { clip in MediaV2TimelineClip(session: session, track: track, clip: clip, scale: scale).offset(x: CGFloat(clip.timelineRange.startSeconds) * scale) }
                                        }.frame(height: 54).overlay(alignment: .bottom) { Divider() }
                                    }
                                }
                                TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                                    let time = session.player?.currentTime().seconds ?? session.playhead
                                    Rectangle().fill(Color.accentColor).frame(width: 1.5).offset(x: CGFloat(time.isFinite ? time : 0) * scale).allowsHitTesting(false)
                                }
                            }.frame(height:max(54,CGFloat(session.document.trackGraph.tracks.count)*54))
                        }.frame(width:width)
                            .background{MediaV2TimelinePinchBridge(zoom:$session.timelineZoom).frame(width:1,height:1)}
                    }
                }
            }
        }.background(Color(uiColor: .secondarySystemBackground))
            .safeAreaInset(edge: .top, spacing: 0) { timelineToolbar }
            .accessibilityIdentifier("media.v2.timeline")
    }
    private func seek(_ x:CGFloat){session.scrub(MediaTimelineViewportMath.time(contentX:Double(x),zoom:session.timelineZoom,duration:session.duration))}
    private var timelineToolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button { command("video.split") } label: { Label(WorkbenchText.t("分割", "Split"), systemImage: "scissors").frame(minHeight: 44) }.disabled(session.selectedClip == nil)
                Button { session.timelineSnap.toggle() } label: { Image(systemName: session.timelineSnap ? "link.circle.fill" : "link").frame(width: 44, height: 44).background(session.timelineSnap ? Color.accentColor.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 5)) }.accessibilityLabel(WorkbenchText.t("时间线吸附", "Timeline snapping"))
                Toggle(WorkbenchText.t("本轨波纹", "Ripple track"), isOn: $session.rippleCurrentTrack).toggleStyle(.button).frame(minHeight: 44)
                Button { session.tool = "video.keyframes" } label: { Label(WorkbenchText.t("关键帧", "Keyframes"), systemImage: "diamond").frame(minHeight: 44) }
                Menu {
                    Button(WorkbenchText.t("视频轨", "Video track")) { session.addTrack(.visual) }
                    Button(WorkbenchText.t("音频轨", "Audio track")) { session.addTrack(.audio) }
                    Button(WorkbenchText.t("字幕轨", "Caption track")) { session.addTrack(.caption) }
                } label: { Image(systemName: "plus.rectangle.on.rectangle").frame(width: 44, height: 44) }
                Divider().frame(height: 24)
                Text(WorkbenchText.t("时间线缩放", "Timeline zoom")).font(.caption)
                Slider(value: $session.timelineZoom, in: 0.5...6).frame(width: 120, height: 44)
            }.font(.caption).padding(.horizontal, 8)
        }.background(Color(uiColor: .secondarySystemBackground)).overlay(alignment: .bottom) { Divider() }
    }
    private func command(_ id: String) {
        var input = MediaV2ToolInput(); input.expectedRevision = session.document.revision
        Task { do { _ = try await session.performTool(id, input: input) } catch { session.diagnostic = error.localizedDescription } }
    }
}

private struct MediaV2TimelineClip: View {
    @Bindable var session: MediaV2Session
    let track: MediaPreparedTrack
    let clip: MediaPreparedClip
    let scale: CGFloat
    @State private var delta: CGFloat = 0
    @State private var original: MediaPreparedClip?
    @State private var dragRevision:Int64?
    private var color: Color { track.kind == .audio ? .green : track.kind == .caption ? .purple : .blue }
    var body: some View {
        HStack(spacing: 5) {
            PersonalEditorAssetPreview(sourceID: "clip:\(session.id):\(session.document.revision):\(clip.id)",
                title: clip.motionTitle?.text ?? clip.captionText ?? WorkbenchText.t("片段", "Clip"), opensQuickPreview: false) { pixels in
                try await PersonalEditorPreviewRequests.mediaClip(session: session, track: track, clip: clip, pixels: pixels)
            }.frame(width: min(52, max(20, CGFloat(clip.timelineRange.durationSeconds) * scale * 0.3)), height: 30).allowsHitTesting(false)
            Text(clip.motionTitle?.text ?? clip.captionText ?? session.document.asset(clip.assetID ?? UUID())?.originalName ?? WorkbenchText.t("片段", "Clip")).lineLimit(1)
            Spacer(minLength: 0)
        }.font(.caption2).padding(.horizontal, 7).frame(width: max(44, CGFloat(clip.timelineRange.durationSeconds) * scale), height: 42)
            .background(color.opacity(0.22), in: RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).stroke((session.selectedClipID == clip.id || session.selectedClipIDs.contains(clip.id)) ? color : color.opacity(0.3), lineWidth: session.selectedClipID == clip.id ? 2 : 1) }
            .overlay(alignment: .bottomLeading) { keyframes.allowsHitTesting(false) }
            .overlay { MediaV2TimelineTouchSurface(mode:.clip,identifier:"media.v2.timeline.clip.\(clip.id)",onTap:tap,onBegin:{_ in beginMove()},onChange:move,onEnd:finishMove,onCancel:cancelMove) }
            .overlay(alignment:.leading){if session.selectedClipID==clip.id{MediaV2TrimHandle(session:session,track:track,clip:clip,leading:true,scale:scale)}}
            .overlay(alignment:.trailing){if session.selectedClipID==clip.id{MediaV2TrimHandle(session:session,track:track,clip:clip,leading:false,scale:scale)}}
            .offset(x: delta)
            .contextMenu {
                Button(session.selectedClipIDs.contains(clip.id) ? WorkbenchText.t("取消选择", "Deselect") : WorkbenchText.t("加入多选", "Add to selection")) { session.toggleCompoundSelection(clip,in:track) }
                if clip.compound != nil { Button(WorkbenchText.t("编辑内部片段", "Edit contents")) { Task { do { try await session.openCompound(clip.id) } catch { session.diagnostic=error.localizedDescription } } } }
                Button(WorkbenchText.t("复制", "Duplicate")) { session.duplicateTimelineClip(clip,in:track) }
                Button(WorkbenchText.t("删除", "Delete"), role: .destructive) { session.deleteTimelineClip(clip,in:track) }
            }
            .disabled(track.isLocked || session.saving || session.processingTool)
    }
    private func tap(_ x:CGFloat){
        session.select(track,clip:clip)
        let time=clip.timelineRange.startSeconds+min(clip.timelineRange.durationSeconds,max(0,Double(x/scale)))
        session.scrub(time)
        if session.tool=="video.split"{var input=MediaV2ToolInput();input.objectID=clip.id;input.start=time;input.expectedRevision=session.document.revision;Task{do{_=try await session.performTool("video.split",input:input)}catch{session.diagnostic=error.localizedDescription}}}
    }
    private func beginMove(){guard !track.isLocked,!session.saving,!session.multipleClipSelection else{return};original=clip;dragRevision=session.document.revision;session.select(track,clip:clip)}
    private func move(_ dx:CGFloat){guard let original else{return};let target=session.snapTime(MediaTimelineViewportMath.movedStart(original.timelineRange.startSeconds,translation:Double(dx),zoom:session.timelineZoom),excluding:clip.id);delta=CGFloat(target-original.timelineRange.startSeconds)*scale}
    private func finishMove(_ dx:CGFloat){
        defer{cancelMove()};guard var next=original,let revision=dragRevision else{return}
        let target=session.snapTime(MediaTimelineViewportMath.movedStart(next.timelineRange.startSeconds,translation:Double(dx),zoom:session.timelineZoom),excluding:clip.id)
        guard abs(target-next.timelineRange.startSeconds)>0.000_001 else{return}
        do{next.timelineRange=try MediaV2Session.range(start:target,duration:next.timelineRange.durationSeconds);session.commitTimelineGesture([.replaceClip(trackID:track.id,clipID:clip.id,expectedRevision:original!.revision,clip:next)],revision:revision)}catch{session.diagnostic=error.localizedDescription}
    }
    private func cancelMove(){original=nil;dragRevision=nil;delta=0}
    private var keyframes: some View {
        SwiftUI.Canvas { context, size in
            let times = Set(clip.keyframeTracks.flatMap { $0.keyframes.map { $0.time.seconds } }).sorted()
            for time in times {
                let x = CGFloat(time) * scale
                var path = Path(); path.move(to: CGPoint(x: x, y: size.height - 11))
                path.addLine(to: CGPoint(x: x + 4, y: size.height - 7)); path.addLine(to: CGPoint(x: x, y: size.height - 3))
                path.addLine(to: CGPoint(x: x - 4, y: size.height - 7)); path.closeSubpath()
                context.fill(path, with: .color(color))
            }
        }
    }
}
private struct MediaV2TrimHandle: View {
    @Bindable var session: MediaV2Session
    let track: MediaPreparedTrack
    let clip: MediaPreparedClip
    let leading: Bool
    let scale: CGFloat
    @State private var original: MediaPreparedClip?
    @State private var delta: CGFloat = 0
    @State private var dragRevision:Int64?
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.35)).frame(width: 3, height: 24)
            .frame(width: 22, height: 44).contentShape(Rectangle()).offset(x: delta)
            .overlay{MediaV2TimelineTouchSurface(mode:.edge,identifier:leading ? "media.v2.timeline.trim-in":"media.v2.timeline.trim-out",onBegin:{_ in original=clip;dragRevision=session.document.revision;session.select(track,clip:clip)},onChange:{dx in delta=clampedDelta(dx)},onEnd:{dx in
                defer{original=nil;dragRevision=nil;delta=0}
                guard let original,let revision=dragRevision else{return}
                let edge=leading ? original.timelineRange.startSeconds:original.timelineRange.endSeconds
                session.trimTimelineEdge(track:track,clip:original,leading:leading,to:edge+Double(clampedDelta(dx)/scale),expectedRevision:revision)
            },onCancel:{original=nil;dragRevision=nil;delta=0})}
            .accessibilityLabel(leading ? WorkbenchText.t("修剪入点", "Trim in") : WorkbenchText.t("修剪出点", "Trim out"))
    }
    private func clampedDelta(_ dx:CGFloat)->CGFloat{
        guard let original else{return 0}
        let edge=leading ? original.timelineRange.startSeconds:original.timelineRange.endSeconds
        let result=session.timelineTrimTarget(edge+Double(dx/scale),clip:original,leading:leading)
        return CGFloat(result-edge)*scale
    }

}
#endif
