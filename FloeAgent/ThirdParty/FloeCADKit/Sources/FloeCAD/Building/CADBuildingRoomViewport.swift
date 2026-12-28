// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MetalKit)
import SwiftUI
import MetalKit
import simd
import OCCTShim

/// The host owns placements, validation, undo and saving. This adapter only
/// projects the document, owns a camera and emits a single terminal edit.
public struct CADBuildingRoomViewport: UIViewRepresentable {
    public enum Scope: Equatable, Sendable {
        case document                 // preserve existing callers
        case editing(UUID)
        case overview                 // camera only
    }

    let scope: Scope
    public enum Event {
        case select(UUID?)
        case preview(UUID, SIMD2<Double>)
        case finish(UUID, SIMD2<Double>)
        case copyTarget(SIMD2<Double>)
        case cancel
    }

    let document: FloeCADDocument
    let generation: Int
    let revision: Int
    let palette: CADBuildingPalette
    let items: [CADRoomItem]
    let selected: UUID?
    let reset: Int
    let wallMode: CADRoomVisibility
    let ceilingMode: CADRoomVisibility
    let nearWall: CADRoomNearWall?
    let acceptsTouches: Bool
    let copyFloor: Double?
    let copyTarget: SIMD2<Double>?
    let action: @MainActor (Event) -> SIMD2<Double>?

    public init(document: FloeCADDocument, generation: Int, revision: Int, palette: CADBuildingPalette,
                items: [CADRoomItem], selected: UUID?, reset: Int, wallMode: CADRoomVisibility,
                ceilingMode: CADRoomVisibility, nearWall: CADRoomNearWall? = nil,
                acceptsTouches: Bool, copyFloor: Double?, copyTarget: SIMD2<Double>?,
                scope: Scope = .document,
                action: @escaping @MainActor (Event) -> SIMD2<Double>?) {
        self.scope = scope
        self.document = document
        self.generation = generation
        self.revision = revision
        self.palette = palette
        self.items = items
        self.selected = scope == .overview ? nil : selected
        self.reset = reset
        self.wallMode = wallMode
        self.ceilingMode = ceilingMode
        self.nearWall = nearWall
        self.acceptsTouches = acceptsTouches
        self.copyFloor = scope == .overview ? nil : copyFloor
        self.copyTarget = scope == .overview ? nil : copyTarget
        self.action = action
    }

    public func makeUIView(context: Context) -> MTKView {
        let surface = RoomSurface(frame: .zero, device: nil)
        surface.isMultipleTouchEnabled = true
        if let engine = RenderContext() {
            engine.configure(view: surface)
            surface.renderer = Renderer(context: engine)
            surface.renderer?.showsOrientationCube = false
            surface.delegate = surface.renderer
        } else {
            let label = UILabel()
            label.text = CADViewportStartupError.message
            label.numberOfLines = 0
            label.frame = surface.bounds
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            surface.addSubview(label)
        }
        return surface
    }

    public func updateUIView(_ view: MTKView, context: Context) {
        (view as? RoomSurface)?.apply(self)
    }

    public static func dismantleUIView(_ view: MTKView, coordinator: ()) {
        (view as? RoomSurface)?.detach()
    }

    // A release can commit a new native generation synchronously, before
    // updateUIView supplies its corresponding occurrence transforms.
    var canPresent: Bool { !document.isClosed && document.buildingChangeCount == generation }

    func frame(from layer: CADRoomLayer, grabbedID: UUID?, delta: SIMD2<Double>) -> ViewportScene? {
        guard canPresent else { return nil }
        guard let id = grabbedID ?? selected else { return layer.scene }
        return layer.preview(item: id, delta: delta, state: SelectionStateSelected.rawValue)
    }

    /// Rebuild from persisted geometry, never from the generic workbench's
    /// rubber bands, tools, selection, exploded preview or isolated bodies.
    func layer() -> CADRoomLayer {
        let empty = CADRoomLayer(ViewportScene(), liveSources: [:], items: [])
        guard canPresent else { return empty }
        let model = document.viewModel()
        let data = document.session.document
        let building = try? document.building()
        let walls = Set(building?.elements.filter { $0.kind == .wall }.map(\.bodyID) ?? [])
        let source = Dictionary(data.bodies.map { ($0.id.raw, $0) }, uniquingKeysWith: { a,_ in a })
        var raw = ViewportScene()
        raw.showsGrid = false
        var links = [UUID: UUID]()
        for body in data.bodies where !body.isHidden {
            raw.bodies.append(BodyDrawable(id: body.id, renderMesh: body.render,
                edges: walls.contains(body.id.raw) ? nil : body.edges, meshRevision: body.meshRevision,
                modelMatrix: body.transform.matrixFloat, baseColor: SIMD4(0.72,0.74,0.78,1),
                material: model.renderMaterial(for: body), faceMaterials: model.faceRenderGroups(for: body)))
        }
        if let assembly = try? CADAssembly.decode(from: data.assemblyData) {
            for row in assembly.occurrences(includeHidden: false) {
                guard row.isDrawablePart, let key = row.effectiveBodyID, let part = source[key],
                      row.worldTransform.isPlaceable else { continue }
                let id = row.instance.id
                let t = row.worldTransform.placement3D().composed(onto: part.transform)
                if row.parentInstanceID == nil, row.sourceReferenceID == nil,
                   row.instance.copiedBodyID == nil, row.instance.bodyID == key {
                    links[id] = key
                }
                raw.bodies.append(BodyDrawable(id: BodyID(raw: id), renderMesh: part.render,
                    edges: part.edges, meshRevision: part.meshRevision, modelMatrix: t.matrixFloat,
                    baseColor: SIMD4(0.72,0.74,0.78,1), material: model.renderMaterial(for: part),
                    faceMaterials: model.faceRenderGroups(for: part), assemblyInstanceID: id))
            }
        }
        if let building {
            raw = palette.decorate(raw, model: building)
            for room in building.elements where room.kind == .space {
                guard let level = building.storeys.first(where: { $0.id == room.storeyID }) else { continue }
                let y = level.elevationMM + room.baseOffsetMM + room.clearHeight(on: level)
                let center = SIMD4<Float>(Float((room.a[0]+room.b[0])/2), Float(y+0.25),
                                          -Float((room.a[1]+room.b[1])/2),1)
                let matrix = simd_float4x4(columns: (SIMD4(Float(abs(room.a[0]-room.b[0])),0,0,0),
                    SIMD4(0,0.5,0,0),SIMD4(0,0,Float(abs(room.a[1]-room.b[1])),0),center))
                raw.bodies.append(BodyDrawable(id: BodyID(raw: CADBuildingIdentity.uuid(room.id,"display-ceiling")),
                    renderMesh: CADBuildingPalette.block, edges: nil, meshRevision: 1, modelMatrix: matrix,
                    baseColor: SIMD4(0.96,0.95,0.92,1)))
            }
        }
        let windows = Set(building?.elements.filter { $0.kind == .window }.map(\.bodyID) ?? [])
        let panes = Set(raw.bodies.filter {
            windows.contains($0.id.raw) && $0.assemblyInstanceID == nil && $0.faceMaterials.isEmpty
                && ($0.material?.opacity ?? 1) < 0.999 && $0.material?.map(.opacity) == nil
        }.map { $0.id.raw })
        let floors = Set(building?.elements.filter { $0.kind == .space }.map {
            CADBuildingIdentity.uuid($0.id, "display-floor")
        } ?? [])
        var editingStorey: UUID?
        if case .editing(let id) = scope, let building, building.storeys.contains(where: { $0.id == id }) {
            editingStorey = id
            // Keep authored, unrelated geometry. Filter only known building
            // bodies and the display pieces derived from a specific element.
            let other = Self.outsideStorey(id, in: building)
            raw.bodies.removeAll { $0.assemblyInstanceID == nil && other.contains($0.id.raw) }
        }
        return CADRoomLayer(raw, liveSources: links, items: items,
                            transparentPanes: panes, floorOverlays: floors,
                            editingStorey: editingStorey, overview: scope == .overview)
    }

    static func outsideStorey(_ floor: UUID, in building: CADBuildingDocument) -> Set<UUID> {
        let known = Set(building.storeys.map(\.id))
        guard known.contains(floor) else { return [] }
        var result = Set<UUID>()
        for element in building.elements where element.storeyID != floor && known.contains(element.storeyID) {
            result.formUnion(element.bodyIDs)
            let pieces: [String]
            switch element.kind {
            case .space: pieces = ["floor", "ceiling"]
            case .door: pieces = ["left", "right", "head"]
            case .window: pieces = ["left", "right", "head", "sill", "mullion"]
            default: continue
            }
            for piece in pieces {
                result.insert(CADBuildingIdentity.uuid(element.id, "display-" + piece))
            }
        }
        return result
    }
}

@MainActor
private final class RoomSurface: MTKView {
    typealias Request = CADBuildingRoomViewport
    var renderer: Renderer?
    private var request: Request?
    private var displayed: CADRoomLayer?
    private var cutaway: CADRoomCutaway?
    private var visible: CADRoomLayer?
    private func updateCutaway() {
        guard let renderer, let request, let displayed else { return }
        let view = cutaway?.project(displayed.scene, eye: SIMD3<Double>(renderer.camera.position),
            walls: request.wallMode, ceilings: request.ceilingMode,
            near: request.nearWall, target: SIMD3<Double>(renderer.camera.target)) ?? displayed.scene
        visible = displayed.presenting(view)
        redraw()
    }
    private var editCamera: TurntableCamera?
    private var fitPending = true
    private var single: UITouch?
    private var first = CGPoint.zero
    private var last = CGPoint.zero
    private var contact = CADRoomContact()
    private var grabbed: (id: UUID, point: SIMD3<Float>)?
    private var fingers = Set<UITouch>()
    private var pair: (center: CGPoint, span: CGFloat)?
    private var multi = false
    private var invalidated = false
    private lazy var marker: UIImageView = {
        let mark = UIImageView(image: UIImage(systemName: "plus.circle.fill"))
        mark.bounds.size = CGSize(width: 28, height: 28)
        mark.tintColor = .systemBlue
        mark.backgroundColor = .white
        mark.layer.cornerRadius = 14
        mark.isHidden = true
        mark.isUserInteractionEnabled = false
        addSubview(mark)
        return mark
    }()

    private func projectTarget() {
        marker.isHidden = true
        guard !fitPending, fingers.isEmpty, request?.canPresent == true, let target = request?.copyTarget, let height = request?.copyFloor, let renderer,
              bounds.width > 1, bounds.height > 1 else { return }
        let vp = renderer.camera.viewProjection(aspect: Float(bounds.width / bounds.height),
                                                centerOffset: renderer.centerOffset)
        let clip = vp * SIMD4<Float>(Float(target.x), Float(height), -Float(target.y), 1)
        guard clip.w > 0, abs(clip.x) <= clip.w, abs(clip.y) <= clip.w else { return }
        marker.center = CGPoint(x: bounds.width * CGFloat(1 + clip.x/clip.w) / 2,
                                y: bounds.height * CGFloat(1 - clip.y/clip.w) / 2)
        marker.isHidden = false
    }

    private var previousSize = CGSize.zero

    func apply(_ next: Request) {
        let changed = request?.scope != next.scope || request?.document !== next.document || request?.generation != next.generation
            || request?.revision != next.revision || request?.palette != next.palette
            || request?.items != next.items || request?.wallMode != next.wallMode
            || request?.ceilingMode != next.ceilingMode || request?.nearWall != next.nearWall
        let reset = request?.reset != next.reset
        let newSelection = request?.selected != next.selected
        if changed || reset || !next.acceptsTouches || request?.copyFloor != next.copyFloor || (newSelection && single != nil && grabbed?.id != next.selected) {
            invalidateDrag(notify: false)
        }
        if request?.document !== next.document {
            editCamera = nil
            fitPending = true
        } else if next.scope == .overview, request?.scope != .overview {
            editCamera = fitPending ? nil : renderer?.camera
            fitPending = true
        } else if request?.scope == .overview, next.scope != .overview {
            if let editCamera, !reset { renderer?.camera = editCamera; fitPending = false }
            else { fitPending = true }
            editCamera = nil
        } else if reset { fitPending = true }
        request = next
        if changed {
            displayed = next.layer()
            cutaway = (try? next.document.building()).map { CADRoomCutaway($0) }
            updateCutaway()
        } else if reset || newSelection { redraw() }
        projectTarget()
        if fitPending { setNeedsLayout() }
    }

    func detach() {
        invalidateDrag(notify: false)
        request = nil
        displayed = nil
        visible = nil
        cutaway = nil
        delegate = nil
        renderer = nil
        fingers.removeAll()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if previousSize != bounds.size {
            previousSize = bounds.size
            if single != nil { invalidateDrag(notify: true) }
        }
        guard let renderer, fitPending, bounds.width > 1, bounds.height > 1,
              let box = displayed?.scene.worldBounds else { return }
        renderer.camera = TurntableCamera()
        renderer.camera.elevation = .pi * 0.38
        renderer.camera.fit(boundsMin: box.min, boundsMax: box.max, aspect: Float(bounds.width / bounds.height))
        fitPending = false
        updateCutaway()
        projectTarget()
        setNeedsDisplay()
    }

    private func ray(_ p: CGPoint) -> Ray? {
        guard let renderer, bounds.width > 1, bounds.height > 1, bounds.contains(p) else { return nil }
        return renderer.camera.ray(through: p, viewportSize: bounds.size, centerOffset: renderer.centerOffset)
    }

    private func redraw(delta: SIMD2<Double> = .zero) {
        guard let renderer, let visible, let request else { return }
        guard let frame = request.frame(from: visible, grabbedID: grabbed?.id, delta: delta) else {
            // Drop a pending preview, but do not schedule an obsolete frame.
            marker.isHidden = true
            renderer.scene = ViewportScene()
            return
        }
        renderer.scene = frame
        setNeedsDisplay()
    }

    private func invalidateDrag(notify: Bool) {
        let wasDragging = grabbed != nil
        if request?.copyFloor != nil { marker.isHidden = true }
        invalidated = !fingers.isEmpty
        contact.cancel()
        single = nil
        grabbed = nil
        pair = nil
        if (wasDragging || request?.copyFloor != nil) && notify { _ = request?.action(.cancel) }
        redraw()
    }

    private func two() -> (center: CGPoint, span: CGFloat)? {
        guard fingers.count == 2 else { return nil }
        let p = fingers.map { $0.location(in: self) }
        return (CGPoint(x:(p[0].x+p[1].x)/2, y:(p[0].y+p[1].y)/2),
                hypot(p[0].x-p[1].x, p[0].y-p[1].y))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if fingers.isEmpty { invalidated = false; multi = false }
        fingers.formUnion(touches)
        guard !fitPending, request?.acceptsTouches == true, request?.canPresent == true else {
            invalidateDrag(notify: false)
            return
        }
        if fingers.count > 1 || multi {
            multi = true
            invalidateDrag(notify: true)
            pair = two()
            return
        }
        guard let finger = touches.first, !invalidated, let request, request.acceptsTouches else { return }
        contact.begin(generation: request.generation, revision: request.revision)
        single = finger
        first = finger.location(in: self)
        last = first
        if request.copyFloor != nil {
            // Revoke before the next tap or orbit, even if SwiftUI has not
            // yet rendered the previous tap. Only a fresh tap can re-arm it.
            marker.isHidden = true
            _ = request.action(.cancel)
        } else if let ray = ray(first), let hit = visible?.hit(ray) {
            grabbed = hit
            _ = request.action(.select(hit.id))
            redraw()
        }
    }

    @discardableResult
    private func track(_ p: CGPoint, final: Bool) -> CADRoomContact.Action {
        guard !invalidated, let request, request.acceptsTouches, let renderer, !request.document.isClosed,
              request.document.buildingChangeCount == request.generation else {
            invalidateDrag(notify: true)
            return .none
        }
        let step = contact.update(generation: request.generation, revision: request.revision,
                                  distance: hypot(p.x-first.x,p.y-first.y), ending: final)
        guard step == .preview || step == .finish else { return step }
        if let grabbed {
            guard let ray = ray(p), let delta = CADRoomLayer.offset(ray: ray, grab: grabbed.point) else {
                invalidateDrag(notify: true)
                return .none
            }
            let result = request.action(final ? .finish(grabbed.id, delta) : .preview(grabbed.id, delta))
            // Never draw a second mesh or leave an illegal pose on screen.
            if !final { redraw(delta: result ?? .zero) }
        } else {
            renderer.camera.navigateDrag(deltaPixels: .init(width: p.x-last.x, height: p.y-last.y),
                                         viewportSize: bounds.size, planar: false)
            updateCutaway()
        }
        if request.copyFloor != nil { marker.isHidden = true }
        else { projectTarget() }
        last = p
        return step
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if multi {
            guard let request, request.acceptsTouches, !request.document.isClosed,
                  request.generation == request.document.buildingChangeCount,
                  let current = two(), let old = pair, let renderer else { return }
            renderer.camera.pan(deltaPixels: .init(width: current.center.x-old.center.x,
                                                   height: current.center.y-old.center.y), viewportSize: bounds.size)
            if old.span > 1, current.span > 1 { renderer.camera.zoom(scale: Float(current.span/old.span)) }
            projectTarget()
            pair = current
            updateCutaway()
        } else if let single, touches.contains(single) {
            track(single.location(in: self), final: false)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        defer {
            fingers.subtract(touches)
            pair = two()
            if fingers.isEmpty { single = nil; grabbed = nil; redraw() }
        }
        guard !multi, !invalidated, let single, touches.contains(single) else { return }
        let step = track(single.location(in: self), final: true)
        if !invalidated && step == .tap && grabbed == nil && request?.scope != .overview {
            if let floor = request?.copyFloor {
                guard let aim = ray(first), let point = visible?.visibleFloor(aim, elevation: floor) else {
                    _ = request?.action(.cancel)
                    return
                }
                _ = request?.action(.copyTarget(point))
            } else { _ = request?.action(.select(nil)) }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingers.subtract(touches)
        invalidateDrag(notify: true)
    }
}
#endif
