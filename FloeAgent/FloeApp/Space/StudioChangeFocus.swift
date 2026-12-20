// SPDX-License-Identifier: MPL-2.0
import Foundation
#if canImport(FloeCore)
import FloeCore
#endif

/// Transient navigation hint extracted from a committed `studio.edit` state pair.
///
/// Holds only object identities, container links, display labels and viewport
/// geometry — never project content bytes. Opening a focus checks the live
/// editor model again and grants no tool, file or editing authority.
struct StudioChangeFocus: Codable, Sendable, Equatable, Identifiable {
    static let maximumStateBytes = 32 * 1_024 * 1_024
    static let maximumListedTargets = 32

    enum SurfaceKind: String, Codable, Sendable, CaseIterable {
        case electronics, canvas, video, image, drawing, diagram, music
        case cad2D, cad3D, text, office, document, meeting, printing
        case chemistry, biology, geography, latex, manufacturing, other
    }

    enum ChangeKind: String, Codable, Sendable {
        case added, changed, deleted
    }

    enum ObjectRole: String, Codable, Sendable {
        case board, footprint, track, via, zone, hole, keepout, component, net
        case sheet, symbol, wire, label, junction, bus, pin, pad
        case canvasPage, canvasNode, canvasConnection, canvasRegion, canvasGroup, canvasStroke
        case videoTrack, videoClip, caption, imageLayer
        case diagramPage, diagramElement, diagramConnection, diagramTask
        case musicTrack, musicClip
        case cadBody, cadSketch, cadSketchEntity, cadFeature, cadAssemblyInstance, cadDrawingPage
        case printPlate, printObject
        case camOperation, camTool, camStock, camPostSettings
        case textHeading, textDocument, officeField, officeSheet, generic
    }

    /// Localized delivery-issue context carried alongside a navigation focus.
    struct DeliveryHint: Codable, Sendable, Equatable {
        var code: String
        var isBlocker: Bool
        var zh: String
        var en: String
        var repair: String?

        init(code: String, isBlocker: Bool, zh: String, en: String, repair: String? = nil) {
            self.code = code
            self.isBlocker = isBlocker
            self.zh = String(zh.prefix(320))
            self.en = String(en.prefix(320))
            self.repair = repair
        }

        #if canImport(UIKit)
        init(issue: StudioDeliveryFinding) {
            self.init(code: issue.code, isBlocker: issue.severity == .blocker,
                      zh: issue.zh, en: issue.en, repair: issue.repair)
        }
        #endif

        func text(chinese: Bool) -> String { chinese ? zh : en }
    }

    struct Point: Codable, Sendable, Equatable {
        var x: Double
        var y: Double

        var isFinite: Bool { x.isFinite && y.isFinite }
    }

    struct Bounds: Codable, Sendable, Equatable {
        var min: Point
        var max: Point

        var isValid: Bool {
            min.isFinite && max.isFinite && max.x >= min.x && max.y >= min.y
        }

        var center: Point {
            Point(x: (min.x + max.x) * 0.5, y: (min.y + max.y) * 0.5)
        }

        func union(_ other: Bounds) -> Bounds {
            Bounds(min: Point(x: Swift.min(min.x, other.min.x), y: Swift.min(min.y, other.min.y)),
                   max: Point(x: Swift.max(max.x, other.max.x), y: Swift.max(max.y, other.max.y)))
        }

        func padded(_ amount: Double) -> Bounds {
            Bounds(min: Point(x: min.x - amount, y: min.y - amount),
                   max: Point(x: max.x + amount, y: max.y + amount))
        }

        static func around(_ points: [Point], minimumHalfExtent: Double = 0) -> Bounds? {
            let valid = points.filter(\.isFinite)
            guard let first = valid.first else { return nil }
            var lo = first, hi = first
            for point in valid.dropFirst() {
                lo.x = Swift.min(lo.x, point.x); lo.y = Swift.min(lo.y, point.y)
                hi.x = Swift.max(hi.x, point.x); hi.y = Swift.max(hi.y, point.y)
            }
            let halfX = Swift.max(minimumHalfExtent, (hi.x - lo.x) * 0.5)
            let halfY = Swift.max(minimumHalfExtent, (hi.y - lo.y) * 0.5)
            let center = Point(x: (lo.x + hi.x) * 0.5, y: (lo.y + hi.y) * 0.5)
            return Bounds(min: Point(x: center.x - halfX, y: center.y - halfY),
                          max: Point(x: center.x + halfX, y: center.y + halfY))
        }
    }

    struct Target: Codable, Sendable, Equatable, Identifiable {
        var id: UUID
        /// Non-UUID stable identity (for example a MusicTrackID/MusicClipID rawValue or Office field id).
        var key: String?
        var role: ObjectRole
        var change: ChangeKind
        /// Owning board, sheet, page or track UUID when the surface has one.
        var containerID: UUID?
        /// Owning track/page string identity when the surface does not use bare UUIDs.
        var containerKey: String?
        /// Logical electronics component, used only to re-find the same component on the same board/sheet.
        var componentID: UUID?
        /// Related selectable objects (for example a canvas connection's endpoint nodes).
        var linkedIDs: [UUID]
        var title: String?
        var center: Point?
        var bounds: Bounds?
        var startSeconds: Double?
        var durationSeconds: Double?
        var sampleOffset: Int64?

        init(id: UUID, key: String? = nil, role: ObjectRole, change: ChangeKind,
             containerID: UUID? = nil, containerKey: String? = nil, componentID: UUID? = nil,
             linkedIDs: [UUID] = [], title: String? = nil, center: Point? = nil,
             bounds: Bounds? = nil, startSeconds: Double? = nil,
             durationSeconds: Double? = nil, sampleOffset: Int64? = nil) {
            self.id = id
            self.key = key
            self.role = role
            self.change = change
            self.containerID = containerID
            self.containerKey = containerKey
            self.componentID = componentID
            self.linkedIDs = linkedIDs
            self.title = title
            self.center = center
            self.bounds = bounds
            self.startSeconds = startSeconds
            self.durationSeconds = durationSeconds
            self.sampleOffset = sampleOffset
        }

        private enum CodingKeys: String, CodingKey {
            case id, key, role, change, containerID, containerKey, componentID
            case linkedIDs, title, center, bounds, startSeconds, durationSeconds, sampleOffset
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            key = try values.decodeIfPresent(String.self, forKey: .key)
            role = try values.decodeIfPresent(ObjectRole.self, forKey: .role) ?? .generic
            change = try values.decodeIfPresent(ChangeKind.self, forKey: .change) ?? .changed
            containerID = try values.decodeIfPresent(UUID.self, forKey: .containerID)
            containerKey = try values.decodeIfPresent(String.self, forKey: .containerKey)
            componentID = try values.decodeIfPresent(UUID.self, forKey: .componentID)
            linkedIDs = try values.decodeIfPresent([UUID].self, forKey: .linkedIDs) ?? []
            title = try values.decodeIfPresent(String.self, forKey: .title)
            center = try values.decodeIfPresent(Point.self, forKey: .center)
            bounds = try values.decodeIfPresent(Bounds.self, forKey: .bounds)
            startSeconds = try values.decodeIfPresent(Double.self, forKey: .startSeconds)
            durationSeconds = try values.decodeIfPresent(Double.self, forKey: .durationSeconds)
            sampleOffset = try values.decodeIfPresent(Int64.self, forKey: .sampleOffset)
        }
    }

    let projectID: UUID
    let surface: SurfaceKind
    let baseRevision: String?
    let revision: String?
    let addedCount: Int
    let changedCount: Int
    let deletedCount: Int
    /// Surviving added/changed targets only. Deleted objects are never placed here.
    let targets: [Target]
    let deletedTargets: [Target]
    /// True when a summary-only surface committed a change without itemized objects.
    let documentChanged: Bool
    /// Optional delivery-review issue that requested this focus.
    let hint: DeliveryHint?

    var id: String {
        let live = targets.map(\.id.uuidString).joined(separator: ",")
        let gone = deletedTargets.map(\.id.uuidString).joined(separator: ",")
        let issue = hint.map { "\($0.code):\($0.isBlocker)" } ?? ""
        return "\(projectID.uuidString):\(surface.rawValue):\(baseRevision ?? "")>\(revision ?? ""):\(live)|\(gone)|\(issue)"
    }

    var primaryTarget: Target? { targets.first }
    var hasChanges: Bool { documentChanged || hint != nil || addedCount > 0 || changedCount > 0 || deletedCount > 0 }

    init(projectID: UUID, surface: SurfaceKind, baseRevision: String? = nil, revision: String? = nil,
         addedCount: Int = 0, changedCount: Int = 0, deletedCount: Int = 0,
         targets: [Target] = [], deletedTargets: [Target] = [], documentChanged: Bool = false,
         hint: DeliveryHint? = nil) {
        self.projectID = projectID
        self.surface = surface
        self.baseRevision = baseRevision
        self.revision = revision
        self.addedCount = addedCount
        self.changedCount = changedCount
        self.deletedCount = deletedCount
        self.targets = Array(targets.prefix(Self.maximumListedTargets))
        self.deletedTargets = Array(deletedTargets.prefix(Self.maximumListedTargets))
        self.documentChanged = documentChanged
        self.hint = hint
    }

    private enum CodingKeys: String, CodingKey {
        case projectID, surface, baseRevision, revision, addedCount, changedCount, deletedCount
        case targets, deletedTargets, documentChanged, summaryText, hint
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        projectID = try values.decode(UUID.self, forKey: .projectID)
        surface = try values.decodeIfPresent(SurfaceKind.self, forKey: .surface) ?? .other
        baseRevision = try values.decodeIfPresent(String.self, forKey: .baseRevision)
        revision = try values.decodeIfPresent(String.self, forKey: .revision)
        addedCount = try values.decodeIfPresent(Int.self, forKey: .addedCount) ?? 0
        changedCount = try values.decodeIfPresent(Int.self, forKey: .changedCount) ?? 0
        deletedCount = try values.decodeIfPresent(Int.self, forKey: .deletedCount) ?? 0
        targets = Array((try values.decodeIfPresent([Target].self, forKey: .targets) ?? []).prefix(Self.maximumListedTargets))
        deletedTargets = Array((try values.decodeIfPresent([Target].self, forKey: .deletedTargets) ?? []).prefix(Self.maximumListedTargets))
        documentChanged = try values.decodeIfPresent(Bool.self, forKey: .documentChanged) ?? false
        hint = try values.decodeIfPresent(DeliveryHint.self, forKey: .hint)
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(projectID, forKey: .projectID)
        try values.encode(surface, forKey: .surface)
        try values.encodeIfPresent(baseRevision, forKey: .baseRevision)
        try values.encodeIfPresent(revision, forKey: .revision)
        try values.encode(addedCount, forKey: .addedCount)
        try values.encode(changedCount, forKey: .changedCount)
        try values.encode(deletedCount, forKey: .deletedCount)
        try values.encode(targets, forKey: .targets)
        try values.encode(deletedTargets, forKey: .deletedTargets)
        try values.encode(documentChanged, forKey: .documentChanged)
        try values.encodeIfPresent(hint, forKey: .hint)
        try values.encode(summaryText, forKey: .summaryText)
    }

    func matches(projectID: UUID) -> Bool { self.projectID == projectID && hasChanges }

    // MARK: - Delivery review focus

    #if canImport(UIKit)
    /// Builds a transient navigation focus from a delivery finding and its review.
    ///
    /// The returned hint carries no authority: editors re-validate the live
    /// project, board/plate and object identity before selecting anything.
    /// Cross-project, cross-area and cross-board mismatches fail closed.
    static func delivery(issue: StudioDeliveryFinding, review: StudioDeliveryReview) -> StudioChangeFocus? {
        let request = review.request
        guard issue.area == request.area.rawValue else { return nil }
        let projectID = request.projectID
        let target = issue.resolvedTarget(boardID: request.boardID)
        if let owner = target?.projectID, owner != projectID { return nil }
        let hint = DeliveryHint(issue: issue)

        func summaryOnly(_ surface: SurfaceKind) -> StudioChangeFocus {
            StudioChangeFocus(projectID: projectID, surface: surface, revision: review.revision,
                              documentChanged: true, hint: hint)
        }

        switch request.area {
        case .cad:
            let surface = target?.surface.flatMap { SurfaceKind(rawValue: $0) }
            let resolvedSurface: SurfaceKind = (surface == .cad2D || surface == .cad3D) ? surface! : .cad3D
            let kind = target?.kind ?? .part
            let role: ObjectRole
            switch kind {
            case .part, .project: role = .cadBody
            case .sketch: role = .cadSketch
            case .sketchEntity: role = .cadSketchEntity
            case .feature: role = .cadFeature
            case .assemblyInstance: role = .cadAssemblyInstance
            case .drawingPage: role = .cadDrawingPage
            default: return nil
            }
            if let id = target?.id ?? issue.objectID {
                let item = Target(id: id, role: role, change: .changed, containerID: target?.containerID,
                                  linkedIDs: target?.linkedIDs ?? [], title: target?.label)
                return StudioChangeFocus(projectID: projectID, surface: resolvedSurface,
                                         revision: review.revision, changedCount: 1, targets: [item], hint: hint)
            }
            return summaryOnly(resolvedSurface)

        case .cam:
            switch target?.kind ?? .operation {
            case .operation:
                let opKey = target?.key?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let id = target?.id ?? issue.objectID ?? opKey.flatMap({ raw in
                    raw.isEmpty ? nil : deterministicUUID("cam-operation:\(projectID.uuidString):\(raw)")
                }) else { return summaryOnly(.manufacturing) }
                let item = Target(id: id, key: opKey, role: .camOperation, change: .changed,
                                  linkedIDs: target?.linkedIDs ?? [], title: target?.label)
                return StudioChangeFocus(projectID: projectID, surface: .manufacturing,
                                         revision: review.revision, changedCount: 1, targets: [item], hint: hint)
            case .tool:
                guard let id = target?.id ?? issue.objectID else { return summaryOnly(.manufacturing) }
                let item = Target(id: id, key: target?.key, role: .camTool, change: .changed, title: target?.label)
                return StudioChangeFocus(projectID: projectID, surface: .manufacturing,
                                         revision: review.revision, changedCount: 1, targets: [item], hint: hint)
            case .postSettings:
                let id = target?.id ?? deterministicUUID("cam-post:\(projectID.uuidString)")
                let item = Target(id: id, role: .camPostSettings, change: .changed, title: target?.label)
                return StudioChangeFocus(projectID: projectID, surface: .manufacturing,
                                         revision: review.revision, changedCount: 1, targets: [item], hint: hint)
            default:
                return summaryOnly(.manufacturing)
            }

        case .print:
            switch target?.kind ?? .plate {
            case .plate:
                guard let id = target?.id ?? issue.objectID else { return summaryOnly(.printing) }
                let item = Target(id: id, role: .printPlate, change: .changed, containerID: id,
                                  linkedIDs: target?.linkedIDs ?? [], title: target?.label)
                return StudioChangeFocus(projectID: projectID, surface: .printing,
                                         revision: review.revision, changedCount: 1, targets: [item], hint: hint)
            case .printObject:
                guard let id = target?.id ?? issue.objectID,
                      let plateID = target?.containerID else { return summaryOnly(.printing) }
                var linked = target?.linkedIDs ?? []
                if !linked.contains(id) { linked.insert(id, at: 0) }
                let item = Target(id: id, role: .printObject, change: .changed, containerID: plateID,
                                  linkedIDs: linked, title: target?.label)
                return StudioChangeFocus(projectID: projectID, surface: .printing,
                                         revision: review.revision, changedCount: 1, targets: [item], hint: hint)
            default:
                return summaryOnly(.printing)
            }

        case .pcb:
            let kind = target?.kind ?? .component
            let boardScoped: Bool
            let role: ObjectRole
            switch kind {
            case .board: role = .board; boardScoped = true
            case .sheet: role = .sheet; boardScoped = false
            case .symbol: role = .symbol; boardScoped = false
            case .component: role = .component; boardScoped = false
            case .footprint: role = .footprint; boardScoped = true
            case .pad: role = .pad; boardScoped = true
            case .track: role = .track; boardScoped = true
            case .via: role = .via; boardScoped = true
            case .zone: role = .zone; boardScoped = true
            case .keepout: role = .keepout; boardScoped = true
            case .hole: role = .hole; boardScoped = true
            case .net: role = .net; boardScoped = true
            case .project: return summaryOnly(.electronics)
            default: return nil
            }
            let containerID = boardScoped ? (target?.containerID ?? request.boardID) : target?.containerID
            if let requested = request.boardID, boardScoped, let containerID, requested != containerID {
                return nil
            }
            if boardScoped, containerID == nil { return summaryOnly(.electronics) }
            let componentID = target?.containerKey.flatMap { UUID(uuidString: $0) }
                ?? (role == .component ? (target?.id ?? issue.objectID) : nil)
            let netKey = role == .net ? target?.key : nil
            guard let id = target?.id ?? issue.objectID ?? netKey.flatMap({ raw in
                deterministicUUID("pcb-net:\(projectID.uuidString):\(containerID?.uuidString ?? ""):\(raw)")
            }) else { return summaryOnly(.electronics) }
            let item = Target(id: id, key: netKey, role: role, change: .changed,
                              containerID: role == .board || role == .sheet ? id : containerID,
                              componentID: componentID, linkedIDs: target?.linkedIDs ?? [],
                              title: target?.label)
            return StudioChangeFocus(projectID: projectID, surface: .electronics,
                                     revision: review.revision, changedCount: 1, targets: [item], hint: hint)
        }
    }
    #endif

    // MARK: - Localized copy

    var summaryText: String {
        #if canImport(FloeCore)
        summaryText(chinese: FloeL10n.isChinese)
        #else
        summaryText(chinese: Locale.preferredLanguages.first?.hasPrefix("zh") == true)
        #endif
    }

    func summaryText(chinese: Bool) -> String {
        guard hasChanges else { return chinese ? "内容未变化" : "No content changes" }
        if let hint {
            let text = hint.text(chinese: chinese).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        let scope = surfaceTitle(chinese: chinese)
        if targets.isEmpty, deletedCount > 0, addedCount == 0, changedCount == 0 {
            return chinese
                ? "\(scope)：已删除 \(deletedCount) 项，请刷新查看"
                : "\(scope): \(deletedCount) deleted. Refresh to review"
        }
        if addedCount + changedCount + deletedCount == 1, let target = targets.first {
            return singleTargetSummary(target, chinese: chinese)
        }
        var parts: [String] = []
        if addedCount > 0 { parts.append(chinese ? "新增 \(addedCount) 项" : "\(addedCount) added") }
        if changedCount > 0 { parts.append(chinese ? "更新 \(changedCount) 项" : "\(changedCount) updated") }
        if deletedCount > 0 { parts.append(chinese ? "删除 \(deletedCount) 项" : "\(deletedCount) deleted") }
        if parts.isEmpty {
            return chinese ? "\(scope)内容已更新" : "\(scope) content updated"
        }
        return scope + (chinese ? "：" : ": ") + parts.joined(separator: chinese ? "，" : ", ")
    }

    static func deletedRefreshText(chinese: Bool, partial: Bool = false) -> String {
        if partial {
            return chinese ? "部分目标对象已被删除，已定位仍存在的对象"
                           : "Some target objects were deleted; showing those that remain"
        }
        return chinese ? "目标对象已被删除，未定位到其他对象。请刷新查看"
                       : "The target object was deleted. Nothing else was selected; refresh to review"
    }

    private func surfaceTitle(chinese: Bool) -> String {
        switch surface {
        case .electronics:
            let schematicOnly = primaryTarget.map { target in
                switch target.role {
                case .symbol, .pin, .wire, .label, .junction, .bus, .sheet: true
                default: false
                }
            } ?? false
            return schematicOnly ? (chinese ? "原理图" : "Schematic") : "PCB"
        case .canvas: return chinese ? "画布" : "Canvas"
        case .video: return chinese ? "视频" : "Video"
        case .image: return chinese ? "图片" : "Image"
        case .drawing: return chinese ? "绘图" : "Drawing"
        case .diagram: return chinese ? "图表" : "Diagram"
        case .music: return chinese ? "音乐" : "Music"
        case .cad2D, .cad3D: return "CAD"
        case .text: return chinese ? "文档" : "Document"
        case .office: return chinese ? "Office 文档" : "Office document"
        case .meeting: return chinese ? "会议" : "Meeting"
        case .printing: return chinese ? "打印" : "Print"
        case .chemistry: return chinese ? "化学" : "Chemistry"
        case .biology: return chinese ? "生物" : "Biology"
        case .geography: return chinese ? "地理" : "GIS"
        case .latex: return "LaTeX"
        case .manufacturing: return chinese ? "制造" : "Manufacturing"
        case .document, .other: return chinese ? "作品" : "Work"
        }
    }

    private func singleTargetSummary(_ target: Target, chinese: Bool) -> String {
        let label = target.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let named = (label?.isEmpty == false) ? " \(label!)" : ""
        switch (target.change, target.role) {
        case (.added, .footprint), (.added, .component):
            return chinese ? "已添加 PCB 元件\(named)" : "Added\(named) on PCB"
        case (.changed, .footprint), (.changed, .component):
            return chinese ? "已更新 PCB 元件\(named)" : "Updated\(named) on PCB"
        case (.added, .canvasNode): return chinese ? "已添加画布卡片\(named)" : "Added canvas card\(named)"
        case (.changed, .canvasNode): return chinese ? "已更新画布卡片\(named)" : "Updated canvas card\(named)"
        case (.added, .caption): return chinese ? "已添加字幕片段\(named)" : "Added caption\(named)"
        case (.changed, .caption): return chinese ? "已更新字幕片段\(named)" : "Updated caption\(named)"
        case (.added, .videoClip): return chinese ? "已添加视频片段\(named)" : "Added video clip\(named)"
        case (.changed, .videoClip):
            if let start = target.startSeconds {
                let seconds = String(format: "%.1f", start)
                return chinese ? "已更新 \(seconds) 秒处的视频片段" : "Updated video clip at \(seconds)s"
            }
            return chinese ? "已更新视频片段\(named)" : "Updated video clip\(named)"
        case (.added, .imageLayer): return chinese ? "已添加图层\(named)" : "Added layer\(named)"
        case (.changed, .imageLayer): return chinese ? "已更新图层\(named)" : "Updated layer\(named)"
        case (.added, .diagramElement): return chinese ? "已添加图表节点\(named)" : "Added diagram topic\(named)"
        case (.changed, .diagramElement): return chinese ? "已更新图表节点\(named)" : "Updated diagram topic\(named)"
        case (.added, .musicClip): return chinese ? "已添加音乐片段\(named)" : "Added music clip\(named)"
        case (.changed, .musicClip): return chinese ? "已更新音乐片段\(named)" : "Updated music clip\(named)"
        case (.added, .cadBody): return chinese ? "已添加模型\(named)" : "Added body\(named)"
        case (.changed, .cadBody): return chinese ? "已更新模型\(named)" : "Updated body\(named)"
        default:
            let verb = chinese
                ? (target.change == .added ? "已新增" : target.change == .deleted ? "已删除" : "已更新")
                : (target.change == .added ? "Added an item" : target.change == .deleted ? "Deleted an item" : "Updated an item")
            return chinese ? "\(surfaceTitle(chinese: true))：\(verb)\(named)" : "\(surfaceTitle(chinese: false)): \(verb)\(named)"
        }
    }
}

// MARK: - State extraction

extension StudioChangeFocus {
    /// Extracts a structured change focus from the exact `Data` blobs produced by
    /// `StudioCoordinator.state`. Returns nil when nothing meaningful changed,
    /// the project identities differ, or either payload is invalid/oversized.
    static func make(projectID: UUID, before: Data, after: Data) -> StudioChangeFocus? {
        guard !before.isEmpty, !after.isEmpty,
              before.count <= maximumStateBytes, after.count <= maximumStateBytes else { return nil }
        let decoder = JSONDecoder()
        if let afterEnvelope = try? decoder.decode(MediaEnvelopeProbe.self, from: after),
           let beforeEnvelope = try? decoder.decode(MediaEnvelopeProbe.self, from: before) {
            guard beforeEnvelope.project.id == projectID, afterEnvelope.project.id == projectID else { return nil }
            return diffMedia(projectID: projectID, before: beforeEnvelope.project, after: afterEnvelope.project)
        }
        if let afterEDA = try? decoder.decode(EDAStateProbe.self, from: after),
           let beforeEDA = try? decoder.decode(EDAStateProbe.self, from: before) {
            guard beforeEDA.id == projectID, afterEDA.id == projectID else { return nil }
            return diffElectronics(projectID: projectID, before: beforeEDA, after: afterEDA)
        }
        if let afterCanvas = try? decoder.decode(CanvasStateProbe.self, from: after),
           let beforeCanvas = try? decoder.decode(CanvasStateProbe.self, from: before) {
            guard beforeCanvas.id == projectID, afterCanvas.id == projectID else { return nil }
            return diffCanvas(projectID: projectID, before: beforeCanvas, after: afterCanvas)
        }
        if let afterDiagram = try? decoder.decode(DiagramStateProbe.self, from: after),
           let beforeDiagram = try? decoder.decode(DiagramStateProbe.self, from: before) {
            guard beforeDiagram.id == projectID, afterDiagram.id == projectID else { return nil }
            return diffDiagram(projectID: projectID, before: beforeDiagram, after: afterDiagram)
        }
        if let afterMusic = try? decoder.decode(MusicStateProbe.self, from: after),
           let beforeMusic = try? decoder.decode(MusicStateProbe.self, from: before) {
            guard UUID(uuidString: beforeMusic.id.rawValue) == projectID,
                  UUID(uuidString: afterMusic.id.rawValue) == projectID else { return nil }
            return diffMusic(projectID: projectID, before: beforeMusic, after: afterMusic)
        }
        if let afterCAD = try? decoder.decode(CADStateProbe.self, from: after),
           let beforeCAD = try? decoder.decode(CADStateProbe.self, from: before),
           afterCAD.nativeCAD != nil, beforeCAD.nativeCAD != nil {
            return diffCAD(projectID: projectID, before: beforeCAD, after: afterCAD)
        }
        if let afterOffice = try? decoder.decode(OfficeStateProbe.self, from: after),
           let beforeOffice = try? decoder.decode(OfficeStateProbe.self, from: before),
           afterOffice.revision != nil, beforeOffice.revision != nil {
            return diffOffice(projectID: projectID, before: beforeOffice, after: afterOffice)
        }
        if let afterText = try? decoder.decode(TextStateProbe.self, from: after),
           let beforeText = try? decoder.decode(TextStateProbe.self, from: before),
           afterText.text != nil, beforeText.text != nil {
            return diffText(projectID: projectID, before: beforeText, after: afterText)
        }
        return diffSummaryOnly(projectID: projectID, before: before, after: after)
    }

    /// Shared diff accumulator: `targets` only ever receives surviving objects.
    private struct Collector {
        var added: [Target] = []
        var changed: [Target] = []
        var deleted: [Target] = []
        var documentChanged = false

        mutating func compare<Item: Equatable, Key: Hashable>(
            _ before: [Item], _ after: [Item],
            key: (Item) -> Key,
            target: (Item, ChangeKind) -> Target?
        ) {
            let old = Dictionary(before.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
            let new = Dictionary(after.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
            for (id, value) in new where old[id] == nil {
                if let made = target(value, .added) { added.append(made) }
            }
            for (id, value) in new {
                if let previous = old[id], !same(previous, value), let made = target(value, .changed) {
                    changed.append(made)
                }
            }
            for (id, value) in old where new[id] == nil {
                if let made = target(value, .deleted) { deleted.append(made) }
            }
        }

        func finish(projectID: UUID, surface: SurfaceKind, baseRevision: String?, revision: String?,
                    priority: (Target) -> Int) -> StudioChangeFocus? {
            guard !added.isEmpty || !changed.isEmpty || !deleted.isEmpty || documentChanged else { return nil }
            let rank: (ChangeKind) -> Int = { $0 == .deleted ? 2 : ($0 == .added ? 0 : 1) }
            let ordered = (added + changed).sorted {
                let lhs = (priority($0), rank($0.change), $0.id.uuidString)
                let rhs = (priority($1), rank($1.change), $1.id.uuidString)
                return lhs < rhs
            }
            let gone = deleted.sorted {
                let lhs = (priority($0), $0.id.uuidString)
                let rhs = (priority($1), $1.id.uuidString)
                return lhs < rhs
            }
            return StudioChangeFocus(projectID: projectID, surface: surface,
                baseRevision: baseRevision, revision: revision,
                addedCount: added.count, changedCount: changed.count, deletedCount: deleted.count,
                targets: ordered, deletedTargets: gone, documentChanged: documentChanged)
        }
    }

    private static func same<T: Equatable>(_ lhs: T, _ rhs: T) -> Bool { lhs == rhs }

    private static func deterministicUUID(_ raw: String) -> UUID {
        if let exact = UUID(uuidString: raw) { return exact }
        var a: UInt64 = 0xcbf29ce484222325, b: UInt64 = 0x9e3779b97f4a7c15
        for byte in raw.utf8 {
            a = (a ^ UInt64(byte)) &* 0x100000001b3
            b = (b &+ UInt64(byte)) &* 0xbf58476d1ce4e5b9
        }
        var bytes = withUnsafeBytes(of: a.bigEndian, Array.init) + withUnsafeBytes(of: b.bigEndian, Array.init)
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private static func bounds(of points: [PointProbe]?, padding: Double = 4) -> Bounds? {
        Bounds.around((points ?? []).map { Point(x: $0.x, y: $0.y) }, minimumHalfExtent: padding)
    }

    private static func midpoints(_ points: [PointProbe]?) -> Point? {
        bounds(of: points, padding: 0)?.center
    }
}

// MARK: - Electronics

private struct EDAStateProbe: Decodable {
    let id: UUID
    let revision: UInt64?
    let sheets: [SheetProbe]
    let components: [ComponentProbe]
    let symbols: [SymbolDefProbe]
    let footprints: [FootprintDefProbe]
    let boards: [BoardProbe]
}
private struct PointProbe: Decodable, Equatable {
    let x: Double
    let y: Double
}
private struct ComponentProbe: Decodable, Equatable {
    let id: UUID
    let symbolID: UUID?
    let footprintID: UUID?
    let reference: String?
    let value: String?
    let excludedVariants: Set<String>?
}
private struct SymbolDefProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let pins: [PinProbe]?
    /// Child pins are diffed separately; never double-count the definition.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name
    }
}
private struct PinProbe: Decodable, Equatable {
    let id: UUID
    let number: String?
    let name: String?
    let position: PointProbe?
    let unit: Int?
}
private struct FootprintDefProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let pads: [PadProbe]?
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name
    }
}
private struct PadProbe: Decodable, Equatable {
    let id: UUID
    let number: String?
    let position: PointProbe?
    let size: PointProbe?
    let angle: Double?
}
private struct SheetProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let symbols: [SymbolPlacementProbe]
    let wires: [PolylineProbe]
    let junctions: [PointObjectProbe]
    let labels: [LabelProbe]
    let noConnects: [PointObjectProbe]?
    let buses: [PolylineProbe]
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name
    }
}
private struct SymbolPlacementProbe: Decodable, Equatable {
    let id: UUID
    let componentID: UUID?
    let unit: Int?
    let position: PointProbe?
    let angle: Double?
    let mirrored: Bool?
}
private struct PolylineProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let points: [PointProbe]?
}
private struct PointObjectProbe: Decodable, Equatable {
    let id: UUID
    let position: PointProbe?
}
private struct LabelProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let position: PointProbe?
}
private struct BoardProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let outline: [PointProbe]?
    let footprints: [PlacedFootprintProbe]
    let tracks: [TrackProbe]
    let vias: [ViaProbe]
    let zones: [ZoneProbe]
    let keepouts: [KeepoutProbe]
    let holes: [HoleProbe]
    /// Only board-level metadata; placed children are diffed individually.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.outline == rhs.outline
    }
}
private struct PlacedFootprintProbe: Decodable, Equatable {
    let id: UUID
    let definitionID: UUID?
    let componentID: UUID?
    let reference: String?
    let value: String?
    let position: PointProbe?
    let angle: Double?
    let side: String?
    let locked: Bool?
}
private struct TrackProbe: Decodable, Equatable {
    let id: UUID
    let netID: String?
    let layer: String?
    let width: Double?
    let points: [PointProbe]?
    let locked: Bool?
}
private struct ViaProbe: Decodable, Equatable {
    let id: UUID
    let netID: String?
    let position: PointProbe?
    let diameter: Double?
    let drill: Double?
}
private struct ZoneProbe: Decodable, Equatable {
    let id: UUID
    let netID: String?
    let layer: String?
    let outline: [PointProbe]?
    let fillRevision: UInt64?
    let fillState: String?
}
private struct KeepoutProbe: Decodable, Equatable {
    let id: UUID
    let outline: [PointProbe]?
    let layers: Set<String>?
    let tracks: Bool?
    let vias: Bool?
    let copper: Bool?
}
private struct HoleProbe: Decodable, Equatable {
    let id: UUID
    let position: PointProbe?
    let diameter: Double?
    let plated: Bool?
}

private extension StudioChangeFocus {
    static func diffElectronics(projectID: UUID, before: EDAStateProbe, after: EDAStateProbe) -> StudioChangeFocus? {
        var bag = Collector()
        let defs = Dictionary((before.footprints + after.footprints).map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let components = Dictionary((before.components + after.components).map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })

        func placedBounds(_ fp: PlacedFootprintProbe) -> Bounds? {
            let origin = fp.position.map { Point(x: $0.x, y: $0.y) } ?? Point(x: 0, y: 0)
            var half: Double = 4
            if let def = fp.definitionID.flatMap({ defs[$0] }), let pads = def.pads, !pads.isEmpty {
                for pad in pads {
                    if let size = pad.size { half = Swift.max(half, max(size.x, size.y)) }
                }
            }
            return Bounds(min: Point(x: origin.x - half, y: origin.y - half),
                          max: Point(x: origin.x + half, y: origin.y + half))
        }
        func footprintTarget(_ fp: PlacedFootprintProbe, _ boardID: UUID, _ change: ChangeKind) -> Target {
            Target(id: fp.id, role: .footprint, change: change, containerID: boardID,
                   componentID: fp.componentID, title: fp.reference ?? fp.value,
                   center: fp.position.map { Point(x: $0.x, y: $0.y) }, bounds: placedBounds(fp))
        }
        func flatMapBoards<U>(_ state: EDAStateProbe, _ body: (BoardProbe) -> [U]) -> [U] {
            state.boards.flatMap(body)
        }

        bag.compare(before.boards, after.boards, key: \.id) { board, change in
            Target(id: board.id, role: .board, change: change, containerID: board.id,
                   title: board.name, center: bounds(of: board.outline)?.center, bounds: bounds(of: board.outline, padding: 2))
        }
        bag.compare(flatMapBoards(before) { $0.footprints }, flatMapBoards(after) { $0.footprints },
                    key: \.id) { fp, change in
            let boardID = (change == .deleted ? before : after).boards.first { b in b.footprints.contains { $0.id == fp.id } }?.id
            return boardID.map { footprintTarget(fp, $0, change) }
        }
        bag.compare(flatMapBoards(before) { $0.tracks }, flatMapBoards(after) { $0.tracks },
                    key: \.id) { track, change in
            let boardID = (change == .deleted ? before : after).boards.first { b in b.tracks.contains { $0.id == track.id } }?.id
            let box = bounds(of: track.points, padding: Swift.max(2, track.width ?? 0.25))
            return Target(id: track.id, role: .track, change: change, containerID: boardID,
                          title: track.netID, center: box?.center, bounds: box)
        }
        bag.compare(flatMapBoards(before) { $0.vias }, flatMapBoards(after) { $0.vias },
                    key: \.id) { via, change in
            let boardID = (change == .deleted ? before : after).boards.first { b in b.vias.contains { $0.id == via.id } }?.id
            let center = via.position.map { Point(x: $0.x, y: $0.y) }
            return Target(id: via.id, role: .via, change: change, containerID: boardID, title: via.netID,
                          center: center, bounds: center.flatMap { Bounds.around([$0], minimumHalfExtent: Swift.max(2, via.diameter ?? 0.6)) })
        }
        bag.compare(flatMapBoards(before) { $0.zones }, flatMapBoards(after) { $0.zones },
                    key: \.id) { zone, change in
            let boardID = (change == .deleted ? before : after).boards.first { b in b.zones.contains { $0.id == zone.id } }?.id
            let box = bounds(of: zone.outline, padding: 2)
            return Target(id: zone.id, role: .zone, change: change, containerID: boardID,
                          title: zone.netID, center: box?.center, bounds: box)
        }
        bag.compare(flatMapBoards(before) { $0.keepouts }, flatMapBoards(after) { $0.keepouts },
                    key: \.id) { keepout, change in
            let boardID = (change == .deleted ? before : after).boards.first { b in b.keepouts.contains { $0.id == keepout.id } }?.id
            let box = bounds(of: keepout.outline, padding: 2)
            return Target(id: keepout.id, role: .keepout, change: change, containerID: boardID, center: box?.center, bounds: box)
        }
        bag.compare(flatMapBoards(before) { $0.holes }, flatMapBoards(after) { $0.holes },
                    key: \.id) { hole, change in
            let boardID = (change == .deleted ? before : after).boards.first { b in b.holes.contains { $0.id == hole.id } }?.id
            let center = hole.position.map { Point(x: $0.x, y: $0.y) }
            return Target(id: hole.id, role: .hole, change: change, containerID: boardID,
                          center: center, bounds: center.flatMap { Bounds.around([$0], minimumHalfExtent: Swift.max(2, hole.diameter ?? 1)) })
        }

        bag.compare(before.sheets, after.sheets, key: \.id) { sheet, change in
            Target(id: sheet.id, role: .sheet, change: change, containerID: sheet.id, title: sheet.name)
        }
        func flatMapSheets<U>(_ state: EDAStateProbe, _ body: (SheetProbe) -> [U]) -> [U] {
            state.sheets.flatMap(body)
        }
        bag.compare(flatMapSheets(before) { $0.symbols }, flatMapSheets(after) { $0.symbols },
                    key: \.id) { symbol, change in
            let sheetID = (change == .deleted ? before : after).sheets.first { s in s.symbols.contains { $0.id == symbol.id } }?.id
            let center = symbol.position.map { Point(x: $0.x, y: $0.y) }
            let ref = symbol.componentID.flatMap { components[$0] }?.reference
            return Target(id: symbol.id, role: .symbol, change: change, containerID: sheetID,
                          componentID: symbol.componentID, title: ref, center: center,
                          bounds: center.flatMap { Bounds.around([$0], minimumHalfExtent: 5) })
        }
        bag.compare(flatMapSheets(before) { $0.wires }, flatMapSheets(after) { $0.wires },
                    key: \.id) { wire, change in
            let sheetID = (change == .deleted ? before : after).sheets.first { s in s.wires.contains { $0.id == wire.id } }?.id
            let box = bounds(of: wire.points, padding: 4)
            return Target(id: wire.id, role: .wire, change: change, containerID: sheetID, center: box?.center, bounds: box)
        }
        bag.compare(flatMapSheets(before) { $0.buses }, flatMapSheets(after) { $0.buses },
                    key: \.id) { bus, change in
            let sheetID = (change == .deleted ? before : after).sheets.first { s in s.buses.contains { $0.id == bus.id } }?.id
            let box = bounds(of: bus.points, padding: 4)
            return Target(id: bus.id, role: .bus, change: change, containerID: sheetID,
                          title: bus.name, center: box?.center, bounds: box)
        }
        bag.compare(flatMapSheets(before) { $0.labels }, flatMapSheets(after) { $0.labels },
                    key: \.id) { label, change in
            let sheetID = (change == .deleted ? before : after).sheets.first { s in s.labels.contains { $0.id == label.id } }?.id
            let center = label.position.map { Point(x: $0.x, y: $0.y) }
            return Target(id: label.id, role: .label, change: change, containerID: sheetID,
                          title: label.name, center: center, bounds: center.flatMap { Bounds.around([$0], minimumHalfExtent: 4) })
        }
        bag.compare(flatMapSheets(before) { $0.junctions + ($0.noConnects ?? []) },
                    flatMapSheets(after) { $0.junctions + ($0.noConnects ?? []) },
                    key: \.id) { junction, change in
            let sheetID = (change == .deleted ? before : after).sheets.first {
                s in s.junctions.contains { $0.id == junction.id } || s.noConnects?.contains { $0.id == junction.id } == true
            }?.id
            let center = junction.position.map { Point(x: $0.x, y: $0.y) }
            return Target(id: junction.id, role: .junction, change: change, containerID: sheetID,
                          center: center, bounds: center.flatMap { Bounds.around([$0], minimumHalfExtent: 3) })
        }

        // Logical components: resolve to a placed PCB footprint first, then a schematic symbol.
        bag.compare(before.components, after.components, key: \.id) { component, change in
            let state = change == .deleted ? before : after
            let onBoard = state.boards.lazy.compactMap { board -> (UUID, PlacedFootprintProbe)? in
                guard let fp = board.footprints.first(where: { $0.componentID == component.id }) else { return nil }
                return (board.id, fp)
            }.first
            if let (boardID, fp) = onBoard {
                return Target(id: component.id, role: .component, change: change, containerID: boardID,
                              componentID: component.id, linkedIDs: [fp.id],
                              title: component.reference ?? component.value,
                              center: fp.position.map { Point(x: $0.x, y: $0.y) }, bounds: placedBounds(fp))
            }
            let onSheet = state.sheets.lazy.compactMap { sheet -> (UUID, SymbolPlacementProbe)? in
                guard let sym = sheet.symbols.first(where: { $0.componentID == component.id }) else { return nil }
                return (sheet.id, sym)
            }.first
            let center = onSheet?.1.position.map { Point(x: $0.x, y: $0.y) }
            return Target(id: component.id, role: .component, change: change, containerID: onSheet?.0,
                          componentID: component.id, linkedIDs: onSheet.map { [$0.1.id] } ?? [],
                          title: component.reference ?? component.value, center: center,
                          bounds: center.flatMap { Bounds.around([$0], minimumHalfExtent: 5) })
        }

        // Library definition edits resolve to placed instances, never unselectable definition IDs.
        bag.compare(before.footprints, after.footprints, key: \.id) { def, change in
            let state = change == .deleted ? before : after
            guard let hit = state.boards.lazy.compactMap({ board -> (UUID, PlacedFootprintProbe)? in
                guard let fp = board.footprints.first(where: {
                    $0.definitionID == def.id || ($0.componentID.flatMap { components[$0] }?.footprintID == def.id)
                }) else { return nil }
                return (board.id, fp)
            }).first else { return nil }
            return Target(id: def.id, role: .pad, change: change, containerID: hit.0,
                          componentID: hit.1.componentID, linkedIDs: [hit.1.id], title: hit.1.reference,
                          center: hit.1.position.map { Point(x: $0.x, y: $0.y) }, bounds: placedBounds(hit.1))
        }
        struct PadPlacement: Equatable {
            let fp: PlacedFootprintProbe
            let pad: PadProbe
        }
        func padPairs(in state: EDAStateProbe) -> [PadPlacement] {
            let definitions = Dictionary(state.footprints.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return state.boards.flatMap { board in
                board.footprints.flatMap { fp -> [PadPlacement] in
                    guard let definitionID = fp.definitionID, let pads = definitions[definitionID]?.pads else { return [] }
                    return pads.map { pad in PadPlacement(fp: fp, pad: pad) }
                }
            }
        }
        bag.compare(padPairs(in: before), padPairs(in: after),
                    key: { [$0.fp.id, $0.pad.id] }) { pair, change in
            let (fp, pad) = (pair.fp, pair.pad)
            let state = change == .deleted ? before : after
            let boardID = state.boards.first { $0.footprints.contains { $0.id == fp.id } }?.id
            return Target(id: pad.id, role: .pad, change: change, containerID: boardID,
                          componentID: fp.componentID, linkedIDs: [fp.id],
                          title: fp.reference.map { $0 + "." + (pad.number ?? "") } ?? pad.number,
                          center: fp.position.map { Point(x: $0.x, y: $0.y) }, bounds: placedBounds(fp))
        }
        bag.compare(before.symbols, after.symbols, key: \.id) { def, change in
            let state = change == .deleted ? before : after
            guard let hit = state.sheets.lazy.compactMap({ sheet -> (UUID, SymbolPlacementProbe)? in
                guard let sym = sheet.symbols.first(where: {
                    $0.componentID.flatMap { components[$0] }?.symbolID == def.id
                }) else { return nil }
                return (sheet.id, sym)
            }).first else { return nil }
            let center = hit.1.position.map { Point(x: $0.x, y: $0.y) }
            return Target(id: def.id, role: .pin, change: change, containerID: hit.0,
                          componentID: hit.1.componentID, linkedIDs: [hit.1.id], title: def.name,
                          center: center, bounds: center.flatMap { Bounds.around([$0], minimumHalfExtent: 5) })
        }

        if bag.added.isEmpty, bag.changed.isEmpty, bag.deleted.isEmpty,
           before.revision != after.revision {
            bag.documentChanged = true
        }
        return bag.finish(projectID: projectID, surface: .electronics,
                          baseRevision: before.revision.map(String.init), revision: after.revision.map(String.init),
                          priority: electronicsPriority)
    }

    private static func electronicsPriority(_ target: Target) -> Int {
        switch target.role {
        case .footprint, .component: 0
        case .track, .via, .pad: 1
        case .zone, .hole, .keepout, .board: 2
        case .symbol, .pin: 3
        case .wire, .bus, .label, .junction: 4
        case .sheet: 5
        default: 6
        }
    }
}

// MARK: - Canvas

private struct CanvasStateProbe: Decodable {
    let id: UUID
    let selectedPageID: UUID
    let revision: Int64?
    let pages: [CanvasPageProbe]
}
private struct CanvasPageProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let background: String?
    let nodes: [CanvasNodeProbe]
    let connections: [CanvasConnectionProbe]
    let strokes: [CanvasStrokeProbe]?
    let groups: [CanvasGroupProbe]?
    let regions: [CanvasRegionProbe]?
    let scenes: [CanvasSceneProbe]?
    let flowGraphs: [CanvasFlowProbe]?
    let hasPencilDrawing: Bool

    private enum CodingKeys: String, CodingKey {
        case id, name, background, nodes, connections, strokes, groups, regions, scenes, flowGraphs, pencilDrawingData
    }
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        background = try values.decodeIfPresent(String.self, forKey: .background)
        nodes = try values.decodeIfPresent([CanvasNodeProbe].self, forKey: .nodes) ?? []
        connections = try values.decodeIfPresent([CanvasConnectionProbe].self, forKey: .connections) ?? []
        strokes = try values.decodeIfPresent([CanvasStrokeProbe].self, forKey: .strokes)
        groups = try values.decodeIfPresent([CanvasGroupProbe].self, forKey: .groups)
        regions = try values.decodeIfPresent([CanvasRegionProbe].self, forKey: .regions)
        scenes = try values.decodeIfPresent([CanvasSceneProbe].self, forKey: .scenes)
        flowGraphs = try values.decodeIfPresent([CanvasFlowProbe].self, forKey: .flowGraphs)
        // Skip the multi-megabyte base64 payload while still noticing drawing add/remove.
        if values.contains(.pencilDrawingData) {
            hasPencilDrawing = try !values.decodeNil(forKey: .pencilDrawingData)
        } else {
            hasPencilDrawing = false
        }
    }
    /// Page chrome only; child nodes/edges/strokes/regions are diffed individually.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.background == rhs.background
            && lhs.hasPencilDrawing == rhs.hasPencilDrawing
    }
}
private struct CanvasFrameProbe: Decodable, Equatable {
    let center: PointProbe
    let size: SizeProbe
    var bounds: StudioChangeFocus.Bounds {
        StudioChangeFocus.Bounds(
            min: StudioChangeFocus.Point(x: center.x - size.width * 0.5, y: center.y - size.height * 0.5),
            max: StudioChangeFocus.Point(x: center.x + size.width * 0.5, y: center.y + size.height * 0.5))
    }
}
private struct SizeProbe: Decodable, Equatable {
    let width: Double
    let height: Double
}
private struct CanvasNodeProbe: Decodable, Equatable {
    let id: UUID
    let kind: String?
    let title: String?
    let content: JSONFingerprint?
    let frame: CanvasFrameProbe?
    let rotationDegrees: Double?
    let zIndex: Int?
    let isLocked: Bool?
    let groupID: UUID?
    let regionID: UUID?
    let metadata: [String: String]?
}
private struct CanvasConnectionProbe: Decodable, Equatable {
    let id: UUID
    let sourceNodeID: UUID
    let destinationNodeID: UUID
    let kind: String?
    let label: String?
}
private struct CanvasStrokeProbe: Decodable, Equatable {
    let id: UUID
    let points: [PointProbe]?
}
private struct CanvasGroupProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let memberNodeIDs: [UUID]?
}
private struct CanvasRegionProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let frame: CanvasFrameProbe?
    let isCollapsed: Bool?
}
private struct CanvasSceneProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let focusedNodeIDs: [UUID]?
}
private struct CanvasFlowProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let revision: Int64?
}

private extension StudioChangeFocus {
    static func diffCanvas(projectID: UUID, before: CanvasStateProbe, after: CanvasStateProbe) -> StudioChangeFocus? {
        var bag = Collector()
        let allNodes = Dictionary((before.pages + after.pages).flatMap(\.nodes).map { ($0.id, $0) },
                                  uniquingKeysWith: { _, last in last })
        func nodeBox(_ id: UUID) -> Bounds? { allNodes[id]?.frame?.bounds.padded(12) }
        func pageID(ofNode id: UUID, in state: CanvasStateProbe) -> UUID? {
            state.pages.first { page in page.nodes.contains { $0.id == id } }?.id
        }
        func pageID(ofConnection id: UUID, in state: CanvasStateProbe) -> UUID? {
            state.pages.first { page in page.connections.contains { $0.id == id } }?.id
        }

        bag.compare(before.pages, after.pages, key: \.id) { page, change in
            Target(id: page.id, role: .canvasPage, change: change, containerID: page.id, title: page.name)
        }
        bag.compare(before.pages.flatMap(\.nodes), after.pages.flatMap(\.nodes), key: \.id) { node, change in
            let owner = change == .deleted ? pageID(ofNode: node.id, in: before) : pageID(ofNode: node.id, in: after)
            let box = node.frame?.bounds.padded(12)
            let fallbackTitle = node.title ?? (node.content?.plainTextPreview).flatMap { $0.isEmpty ? nil : String($0.prefix(60)) }
            return Target(id: node.id, role: .canvasNode, change: change, containerID: owner,
                          title: fallbackTitle, center: box?.center, bounds: box)
        }
        bag.compare(before.pages.flatMap(\.connections), after.pages.flatMap(\.connections), key: \.id) { edge, change in
            let owner = change == .deleted ? pageID(ofConnection: edge.id, in: before) : pageID(ofConnection: edge.id, in: after)
            let boxes = [edge.sourceNodeID, edge.destinationNodeID].compactMap(nodeBox)
            let union = boxes.dropFirst().reduce(boxes.first) { $0?.union($1) ?? $1 }
            return Target(id: edge.id, role: .canvasConnection, change: change, containerID: owner,
                          linkedIDs: [edge.sourceNodeID, edge.destinationNodeID], title: edge.label,
                          center: union?.center, bounds: union)
        }
        func flatPages(_ state: CanvasStateProbe, _ body: (CanvasPageProbe) -> [UUID: Bounds?]) -> [(UUID, UUID, Bounds?)] {
            state.pages.flatMap { page in body(page).map { (page.id, $0.key, $0.value) } }
        }
        let beforeRegions = flatPages(before) { page in Dictionary(uniqueKeysWithValues: (page.regions ?? []).map { ($0.id, $0.frame?.bounds.padded(24)) }) }
        let afterRegions = flatPages(after) { page in Dictionary(uniqueKeysWithValues: (page.regions ?? []).map { ($0.id, $0.frame?.bounds.padded(24)) }) }
        bag.compare(beforeRegions.map { $0.1 }, afterRegions.map { $0.1 }, key: { $0 }) { id, change in
            let source = change == .deleted ? beforeRegions : afterRegions
            guard let hit = source.first(where: { $0.1 == id }) else { return nil }
            return Target(id: id, role: .canvasRegion, change: change, containerID: hit.0, center: hit.2?.center, bounds: hit.2)
        }
        let beforeGroups = flatPages(before) { page in Dictionary(uniqueKeysWithValues: (page.groups ?? []).map { group in
            let boxes = (group.memberNodeIDs ?? []).compactMap(nodeBox)
            return (group.id, boxes.dropFirst().reduce(boxes.first) { $0?.union($1) ?? $1 })
        }) }
        let afterGroups = flatPages(after) { page in Dictionary(uniqueKeysWithValues: (page.groups ?? []).map { group in
            let boxes = (group.memberNodeIDs ?? []).compactMap(nodeBox)
            return (group.id, boxes.dropFirst().reduce(boxes.first) { $0?.union($1) ?? $1 })
        }) }
        bag.compare(beforeGroups.map { $0.1 }, afterGroups.map { $0.1 }, key: { $0 }) { id, change in
            let source = change == .deleted ? beforeGroups : afterGroups
            guard let hit = source.first(where: { $0.1 == id }) else { return nil }
            return Target(id: id, role: .canvasGroup, change: change, containerID: hit.0, center: hit.2?.center, bounds: hit.2)
        }
        bag.compare(before.pages.flatMap { $0.strokes ?? [] }, after.pages.flatMap { $0.strokes ?? [] },
                    key: \.id) { stroke, change in
            let owner = (change == .deleted ? before : after).pages.first { p in p.strokes?.contains { $0.id == stroke.id } == true }?.id
            let box = bounds(of: stroke.points, padding: 12)
            return Target(id: stroke.id, role: .canvasStroke, change: change, containerID: owner, center: box?.center, bounds: box)
        }
        bag.compare(before.pages.flatMap { $0.flowGraphs ?? [] }, after.pages.flatMap { $0.flowGraphs ?? [] },
                    key: \.id) { graph, change in
            let owner = (change == .deleted ? before : after).pages.first { p in p.flowGraphs?.contains { $0.id == graph.id } == true }?.id
            return Target(id: graph.id, role: .canvasNode, change: change, containerID: owner, title: graph.name)
        }
        if bag.added.isEmpty, bag.changed.isEmpty, bag.deleted.isEmpty {
            let beforeDrawing = before.pages.map(\.hasPencilDrawing)
            let afterDrawing = after.pages.map(\.hasPencilDrawing)
            let beforeInk = before.pages.map { $0.scenes?.count ?? 0 }
            let afterInk = after.pages.map { $0.scenes?.count ?? 0 }
            if beforeDrawing != afterDrawing || beforeInk != afterInk { bag.documentChanged = true }
        }
        return bag.finish(projectID: projectID, surface: .canvas,
                          baseRevision: before.revision.map(String.init), revision: after.revision.map(String.init),
                          priority: canvasPriority)
    }

    private static func canvasPriority(_ target: Target) -> Int {
        switch target.role {
        case .canvasNode: 0
        case .canvasConnection: 1
        case .canvasRegion, .canvasGroup: 2
        case .canvasStroke: 3
        case .canvasPage: 4
        default: 5
        }
    }
}

// MARK: - Media (video / image / drawing)

private struct MediaEnvelopeProbe: Decodable {
    let project: MediaProjectProbe
}
private struct MediaProjectProbe: Decodable {
    let id: UUID
    let kind: String?
    let revision: Int64?
    let prepared: MediaPreparedProbe?
}
private struct MediaPreparedProbe: Decodable, Equatable {
    let id: UUID
    let revision: Int64?
    let layers: [MediaLayerProbe]
    let trackGraph: MediaTrackGraphProbe
}
private struct MediaLayerProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let isVisible: Bool?
    let isLocked: Bool?
    let opacity: Double?
    let revision: UInt64?
    let transform: JSONFingerprint?
    let adjustment: JSONFingerprint?
    let content: JSONFingerprint?
}
private struct MediaTrackGraphProbe: Decodable, Equatable {
    let tracks: [MediaTrackProbe]
    let captionStyleRevision: UInt64?
    let masterVolume: Double?
    let masterMuted: Bool?
}
private struct MediaTrackProbe: Decodable, Equatable {
    let id: UUID
    let kind: String?
    let name: String?
    let isMuted: Bool?
    let isLocked: Bool?
    let volume: Double?
    let revision: UInt64?
    let clips: [MediaClipProbe]
    /// Track revision also advances on clip insert/remove/update; compare track flags only.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.name == rhs.name
            && lhs.isMuted == rhs.isMuted && lhs.isLocked == rhs.isLocked && lhs.volume == rhs.volume
    }
}
private struct MediaClipProbe: Decodable, Equatable {
    let id: UUID
    let assetID: UUID?
    let timelineRange: MediaRangeProbe?
    let speed: Double?
    let isMuted: Bool?
    let volume: Double?
    let captionText: String?
    let revision: UInt64?
}
private struct MediaRangeProbe: Decodable, Equatable {
    let start: MediaTimeProbe?
    let duration: MediaTimeProbe?
}
private struct MediaTimeProbe: Decodable, Equatable {
    let value: Int64
    let timescale: Int32
    var seconds: Double { timescale > 0 ? Double(value) / Double(timescale) : 0 }
}

private extension StudioChangeFocus {
    static func diffMedia(projectID: UUID, before: MediaProjectProbe, after: MediaProjectProbe) -> StudioChangeFocus? {
        var bag = Collector()
        let surface: SurfaceKind = switch after.kind ?? before.kind ?? "" {
        case "video": .video
        case "drawing": .drawing
        default: .image
        }
        if let oldDoc = before.prepared, let newDoc = after.prepared {
            bag.compare(oldDoc.layers, newDoc.layers, key: \.id) { layer, change in
                Target(id: layer.id, role: .imageLayer, change: change, title: layer.name)
            }
            func flatTracks(_ doc: MediaPreparedProbe) -> [MediaTrackProbe] { doc.trackGraph.tracks }
            bag.compare(flatTracks(oldDoc), flatTracks(newDoc), key: \.id) { track, change in
                Target(id: track.id, role: .videoTrack, change: change, containerID: track.id,
                       title: track.name, startSeconds: track.clips.first?.timelineRange?.start?.seconds)
            }
            bag.compare(oldDoc.trackGraph.tracks.flatMap(\.clips), newDoc.trackGraph.tracks.flatMap(\.clips),
                        key: \.id) { clip, change in
                let source = change == .deleted ? oldDoc : newDoc
                let owner = source.trackGraph.tracks.first { track in track.clips.contains { $0.id == clip.id } }
                let role: ObjectRole = owner?.kind == "caption" ? .caption : .videoClip
                let label = clip.captionText.map { String($0.prefix(60)) } ?? owner?.name
                return Target(id: clip.id, role: role, change: change, containerID: owner?.id,
                              title: label, startSeconds: clip.timelineRange?.start?.seconds,
                              durationSeconds: clip.timelineRange?.duration?.seconds)
            }
            let oldMeta = oldDoc.trackGraph
            let newMeta = newDoc.trackGraph
            if oldMeta.captionStyleRevision != newMeta.captionStyleRevision
                || oldMeta.masterVolume != newMeta.masterVolume || oldMeta.masterMuted != newMeta.masterMuted {
                bag.documentChanged = true
            }
        } else if before.revision != after.revision || before.kind != after.kind {
            bag.documentChanged = true
        }
        return bag.finish(projectID: projectID, surface: surface,
                          baseRevision: before.revision.map(String.init), revision: after.revision.map(String.init),
                          priority: mediaPriority)
    }

    private static func mediaPriority(_ target: Target) -> Int {
        switch target.role {
        case .videoClip: 0
        case .caption: 1
        case .imageLayer: 2
        case .videoTrack: 3
        default: 4
        }
    }
}

// MARK: - Diagram, Music, CAD, Text, Office

private struct DiagramStateProbe: Decodable {
    let id: UUID
    let revision: Int?
    let pages: [DiagramPageProbe]
    let tasks: [DiagramTaskProbe]?
}
private struct DiagramPageProbe: Decodable, Equatable {
    let id: UUID
    let title: String?
    let elements: [DiagramElementProbe]
    let connections: [DiagramConnectionProbe]
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title
    }
}
private struct DiagramElementProbe: Decodable, Equatable {
    let id: UUID
    let title: String?
    let kind: String?
    let frame: RectProbe?
    let content: JSONFingerprint?
    let style: JSONFingerprint?
    let collapsed: Bool?
    let isLocked: Bool?
}
private struct RectProbe: Decodable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    var bounds: StudioChangeFocus.Bounds {
        StudioChangeFocus.Bounds(min: .init(x: x, y: y), max: .init(x: x + width, y: y + height))
    }
}
private struct DiagramConnectionProbe: Decodable, Equatable {
    let id: UUID
    let from: UUID
    let to: UUID
    let label: String?
    let waypoints: [PointProbe]?
}
private struct DiagramTaskProbe: Decodable, Equatable {
    let id: UUID
    let title: String?
}

private struct MusicIDProbe: Decodable, Equatable {
    let rawValue: String
}
private struct MusicOffsetProbe: Decodable, Equatable {
    let value: Int64
}
private struct MusicStateProbe: Decodable {
    let id: MusicIDProbe
    let revision: Int64?
    let tracks: [MusicTrackProbe]
    let tempoMap: JSONFingerprint?
}
private struct MusicTrackProbe: Decodable, Equatable {
    let id: MusicIDProbe
    let name: String?
    let kind: String?
    let clips: [MusicClipProbe]
    let strip: JSONFingerprint?
    let instrument: JSONFingerprint?
    let effects: JSONFingerprint?
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.kind == rhs.kind
            && lhs.strip == rhs.strip && lhs.instrument == rhs.instrument && lhs.effects == rhs.effects
    }
}
private struct MusicClipProbe: Decodable, Equatable {
    let id: MusicIDProbe
    let name: String?
    let trackID: MusicIDProbe?
    let offset: MusicOffsetProbe?
    let body: JSONFingerprint?
}

private struct CADStateProbe: Decodable {
    let bodies: [CADBodyProbe]?
    let sketchCount: Int?
    let featureCount: Int?
    let nativeCAD: CADNativeProbe?
}
private struct CADNativeProbe: Decodable {
    let kind: String?
    let savedRevision: Int?
    let sketches: [CADSketchProbe]?
    let sketchesComplete: Bool?
}
private struct CADBodyProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
    let hidden: Bool?
    let volumeMM3: Double?
    let brep: Bool?
    let bounds: [[Double]]?
}
private struct CADSketchProbe: Decodable, Equatable {
    let id: UUID
    let name: String?
}

private struct HeadingProbe: Decodable, Equatable {
    let id: Int
    let level: Int
    let title: String
    let line: Int
}
private struct TextStateProbe: Decodable {
    let title: String?
    let text: String?
    let outline: [HeadingProbe]?
    let historyCount: Int?
}
private struct OfficeFieldProbe: Decodable, Equatable {
    let id: String
    let section: String?
    let label: String?
    let text: String?
}
private struct OfficeSheetProbe: Decodable, Equatable {
    let name: String
    let part: String
}
private struct OfficeStateProbe: Decodable {
    let fileName: String?
    let revision: String?
    let fields: [OfficeFieldProbe]?
    let sheets: [OfficeSheetProbe]?
}

private extension StudioChangeFocus {
    static func diffDiagram(projectID: UUID, before: DiagramStateProbe, after: DiagramStateProbe) -> StudioChangeFocus? {
        var bag = Collector()
        bag.compare(before.pages, after.pages, key: \.id) { page, change in
            Target(id: page.id, role: .diagramPage, change: change, containerID: page.id, title: page.title)
        }
        bag.compare(before.pages.flatMap(\.elements), after.pages.flatMap(\.elements), key: \.id) { element, change in
            let owner = (change == .deleted ? before : after).pages.first { p in p.elements.contains { $0.id == element.id } }?.id
            let box = element.frame?.bounds.padded(16)
            return Target(id: element.id, role: .diagramElement, change: change, containerID: owner,
                          title: element.title, center: box?.center, bounds: box)
        }
        bag.compare(before.pages.flatMap(\.connections), after.pages.flatMap(\.connections), key: \.id) { edge, change in
            let owner = (change == .deleted ? before : after).pages.first { p in p.connections.contains { $0.id == edge.id } }?.id
            return Target(id: edge.id, role: .diagramConnection, change: change, containerID: owner,
                          linkedIDs: [edge.from, edge.to], title: edge.label)
        }
        bag.compare(before.tasks ?? [], after.tasks ?? [], key: \.id) { task, change in
            Target(id: task.id, role: .diagramTask, change: change, title: task.title)
        }
        if bag.added.isEmpty, bag.changed.isEmpty, bag.deleted.isEmpty, before.revision != after.revision {
            bag.documentChanged = true
        }
        return bag.finish(projectID: projectID, surface: .diagram,
                          baseRevision: before.revision.map(String.init), revision: after.revision.map(String.init),
                          priority: { $0.role == .diagramElement ? 0 : ($0.role == .diagramConnection ? 1 : 2) })
    }

    static func diffMusic(projectID: UUID, before: MusicStateProbe, after: MusicStateProbe) -> StudioChangeFocus? {
        var bag = Collector()
        bag.compare(before.tracks, after.tracks, key: { $0.id.rawValue }) { track, change in
            Target(id: deterministicUUID(track.id.rawValue), key: track.id.rawValue, role: .musicTrack,
                   change: change, containerKey: track.id.rawValue, title: track.name)
        }
        bag.compare(before.tracks.flatMap(\.clips), after.tracks.flatMap(\.clips), key: { $0.id.rawValue }) { clip, change in
            let ownerKey = clip.trackID?.rawValue
                ?? (change == .deleted ? before : after).tracks.first { t in t.clips.contains { $0.id == clip.id } }?.id.rawValue
            return Target(id: deterministicUUID(clip.id.rawValue), key: clip.id.rawValue, role: .musicClip,
                          change: change, containerKey: ownerKey, title: clip.name, sampleOffset: clip.offset?.value)
        }
        if bag.added.isEmpty, bag.changed.isEmpty, bag.deleted.isEmpty,
           before.revision != after.revision || before.tempoMap != after.tempoMap {
            bag.documentChanged = true
        }
        return bag.finish(projectID: projectID, surface: .music,
                          baseRevision: before.revision.map(String.init), revision: after.revision.map(String.init),
                          priority: { $0.role == .musicClip ? 0 : 1 })
    }

    static func diffCAD(projectID: UUID, before: CADStateProbe, after: CADStateProbe) -> StudioChangeFocus? {
        var bag = Collector()
        bag.compare(before.bodies ?? [], after.bodies ?? [], key: \.id) { body, change in
            Target(id: body.id, role: .cadBody, change: change, title: body.name)
        }
        // Only a complete sketch page may prove deletion; a sliding first page must not.
        if before.nativeCAD?.sketchesComplete == true, after.nativeCAD?.sketchesComplete == true {
            bag.compare(before.nativeCAD?.sketches ?? [], after.nativeCAD?.sketches ?? [], key: \.id) { sketch, change in
                Target(id: sketch.id, role: .cadSketch, change: change, title: sketch.name)
            }
        }
        if bag.added.isEmpty, bag.changed.isEmpty, bag.deleted.isEmpty,
           before.sketchCount != after.sketchCount || before.featureCount != after.featureCount
            || before.nativeCAD?.savedRevision != after.nativeCAD?.savedRevision {
            bag.documentChanged = true
        }
        let surface: SurfaceKind = after.nativeCAD?.kind == "cad2D" ? .cad2D : .cad3D
        return bag.finish(projectID: projectID, surface: surface,
                          baseRevision: before.nativeCAD?.savedRevision.map(String.init),
                          revision: after.nativeCAD?.savedRevision.map(String.init),
                          priority: { $0.role == .cadBody ? 0 : 1 })
    }

    static func diffText(projectID: UUID, before: TextStateProbe, after: TextStateProbe) -> StudioChangeFocus? {
        var bag = Collector()
        bag.compare(before.outline ?? [], after.outline ?? [], key: { "\($0.level):\($0.title)" }) { heading, change in
            Target(id: deterministicUUID("text-heading:\(heading.level):\(heading.title)"),
                   key: String(heading.id), role: .textHeading, change: change, title: heading.title)
        }
        if bag.added.isEmpty, bag.changed.isEmpty, bag.deleted.isEmpty, before.text != after.text {
            bag.documentChanged = true
        }
        return bag.finish(projectID: projectID, surface: .text, baseRevision: nil, revision: nil,
                          priority: { _ in 0 })
    }

    static func diffOffice(projectID: UUID, before: OfficeStateProbe, after: OfficeStateProbe) -> StudioChangeFocus? {
        var bag = Collector()
        bag.compare(before.fields ?? [], after.fields ?? [], key: \.id) { field, change in
            Target(id: deterministicUUID("office-field:\(field.id)"), key: field.id,
                   role: .officeField, change: change, title: field.label)
        }
        if bag.added.isEmpty, bag.changed.isEmpty, bag.deleted.isEmpty, before.revision != after.revision {
            bag.documentChanged = true
        }
        return bag.finish(projectID: projectID, surface: .office,
                          baseRevision: before.revision, revision: after.revision, priority: { _ in 0 })
    }

    static func diffSummaryOnly(projectID: UUID, before: Data, after: Data) -> StudioChangeFocus? {
        guard before != after,
              (try? JSONSerialization.jsonObject(with: before)) is [String: Any],
              let afterObject = try? JSONSerialization.jsonObject(with: after) as? [String: Any] else { return nil }
        let surface: SurfaceKind
        if afterObject["meeting"] != nil { surface = .meeting }
        else if let raw = afterObject["kind"] as? String, let known = SurfaceKind(rawValue: raw) { surface = known }
        else { surface = .other }
        func revisionString(_ data: Data) -> String? {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            if let text = object["revision"] as? String { return text }
            if let number = object["revision"] as? NSNumber { return number.stringValue }
            if let project = object["project"] as? [String: Any] {
                if let text = project["revision"] as? String { return text }
                if let number = project["revision"] as? NSNumber { return number.stringValue }
            }
            return nil
        }
        let base = revisionString(before), next = revisionString(after)
        if base != nil, base == next, surface != .meeting { return nil }
        return StudioChangeFocus(projectID: projectID, surface: surface, baseRevision: base, revision: next,
                                 documentChanged: true)
    }
}

// MARK: - Canonical JSON fingerprint

/// Decodes only the subtree being compared so unchanged large blobs (such as
/// page PencilKit data or media journals) never participate in object diffs.
private enum JSONFingerprint: Decodable, Equatable {
    case null, bool(Bool), number(Double), string(String), array([JSONFingerprint]), object([String: JSONFingerprint])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONFingerprint].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONFingerprint].self)) }
    }

    var plainTextPreview: String? {
        switch self {
        case .string(let value): return value
        case .array(let items): return items.compactMap(\.plainTextPreview).joined(separator: " ")
        case .object(let fields):
            for key in ["text", "markdown", "plainText", "code", "formula"] {
                if let value = fields[key]?.plainTextPreview { return value }
            }
            return nil
        default: return nil
        }
    }
}

// MARK: - Live surface resolvers (UIKit app)

#if canImport(UIKit)
import FloeWorkbench
import FloeDiagramCore
import FloeMusicCore

/// Read-only live check for video/image/drawing sessions.
enum StudioMediaFocus: Equatable, Sendable {
    case clip(trackID: UUID, clipID: UUID, startSeconds: Double)
    case track(trackID: UUID, startSeconds: Double?)
    case layer(layerID: UUID)
    case deleted
    case mismatch
    case summaryOnly

    static func resolve(focus: StudioChangeFocus, projectID: UUID, in document: MediaPreparedDocument) -> StudioMediaFocus {
        guard focus.projectID == projectID, document.id == projectID else { return .mismatch }
        guard !focus.targets.isEmpty else { return focus.deletedCount > 0 ? .deleted : .summaryOnly }
        // The change card names one primary object. If it disappeared, do
        // not redirect the next edit to a different clip, caption or layer.
        if let target = focus.targets.first {
            switch target.role {
            case .videoClip, .caption:
                if let hit = document.trackGraph.clip(id: target.id) {
                    return .clip(trackID: hit.track.id, clipID: hit.clip.id, startSeconds: hit.clip.timelineRange.startSeconds)
                }
            case .videoTrack:
                if let track = document.trackGraph.track(target.id) {
                    return .track(trackID: track.id, startSeconds: track.clips.first?.timelineRange.startSeconds)
                }
            case .imageLayer:
                if document.layers.contains(where: { $0.id == target.id }) {
                    return .layer(layerID: target.id)
                }
            default: return .summaryOnly
            }
        }
        return .deleted
    }
}

enum StudioDiagramFocus: Equatable, Sendable {
    case element(pageID: UUID, elementID: UUID)
    case page(pageID: UUID)
    case deleted
    case mismatch
    case summaryOnly

    static func resolve(focus: StudioChangeFocus, projectID: UUID, in document: DiagramDocument) -> StudioDiagramFocus {
        guard focus.projectID == projectID, document.id == projectID else { return .mismatch }
        guard !focus.targets.isEmpty else { return focus.deletedCount > 0 ? .deleted : .summaryOnly }
        for target in focus.targets {
            switch target.role {
            case .diagramElement:
                if let page = document.pages.first(where: { page in page.elements.contains { $0.id == target.id } }) {
                    return .element(pageID: page.id, elementID: target.id)
                }
            case .diagramConnection:
                if let page = document.pages.first(where: { page in page.connections.contains { $0.id == target.id } }),
                   let edge = page.connections.first(where: { $0.id == target.id }),
                   page.elements.contains(where: { $0.id == edge.from }) {
                    return .element(pageID: page.id, elementID: edge.from)
                }
            case .diagramPage:
                if document.pages.contains(where: { $0.id == target.id }) {
                    return .page(pageID: target.id)
                }
            default: continue
            }
        }
        return .deleted
    }
}

enum StudioMusicFocus: Equatable, Sendable {
    case clip(trackID: MusicTrackID, clipID: MusicClipID, sampleOffset: Int64?)
    case track(trackID: MusicTrackID)
    case deleted
    case mismatch
    case summaryOnly

    static func resolve(focus: StudioChangeFocus, projectID: UUID, in document: MusicDocument) -> StudioMusicFocus {
        guard focus.projectID == projectID, UUID(uuidString: document.id.rawValue) == projectID else { return .mismatch }
        guard !focus.targets.isEmpty else { return focus.deletedCount > 0 ? .deleted : .summaryOnly }
        for target in focus.targets {
            switch target.role {
            case .musicClip:
                if let raw = target.key {
                    let wanted = MusicClipID(rawValue: raw)
                    if let track = document.tracks.first(where: { t in t.clips.contains { $0.id == wanted } }),
                       let clip = track.clips.first(where: { $0.id == wanted }) {
                        return .clip(trackID: track.id, clipID: clip.id, sampleOffset: clip.offset.value)
                    }
                }
            case .musicTrack:
                if let raw = target.key ?? target.containerKey {
                    let wanted = MusicTrackID(rawValue: raw)
                    if document.tracks.contains(where: { $0.id == wanted }) { return .track(trackID: wanted) }
                }
            default: continue
            }
        }
        return .deleted
    }
}

// MARK: - Delivery surface resolvers

import FloeCAD
import FloeManufacturingCore

enum StudioCADFocusResolution: Equatable, Sendable {
    case body(id: UUID, name: String, hidden: Bool)
    case sketch(id: UUID, name: String, entityID: UUID?)
    case feature(id: UUID, name: String, outputBodyIDs: [UUID])
    case instance(id: UUID, name: String, bodyID: UUID?, hidden: Bool)
    case drawingPage(id: UUID, name: String)
    case deleted
    case summaryOnly
    case mismatch

    var isDeleted: Bool { self == .deleted }
}

/// Read-only live check for a CAD delivery focus. It never mutates geometry,
/// selection or cameras; a paged-out entity is reported honestly as unresolved
/// rather than guessed or misreported as deleted.
@MainActor enum StudioCADFocus {
    static func resolve(focus: StudioChangeFocus, projectID: UUID,
                        in document: FloeCADDocument) -> StudioCADFocusResolution {
        guard focus.projectID == projectID, document.url.isFileURL,
              focus.surface == .cad2D || focus.surface == .cad3D else { return .mismatch }
        guard !document.isClosed else { return .mismatch }
        guard let target = focus.targets.first else {
            return focus.deletedCount > 0 ? .deleted : .summaryOnly
        }
        switch target.role {
        case .cadBody:
            guard let rows = queryRows(document, scope: "bodies", extra: ["limit": 500]) else { return .mismatch }
            guard let row = rows.first(where: { uuid($0["id"]) == target.id }) else { return .deleted }
            return .body(id: target.id, name: row["name"] as? String ?? target.title ?? "",
                         hidden: row["hidden"] as? Bool ?? false)
        case .cadSketch:
            guard let row = sketchRow(document, sketchID: target.id, entityLimit: 1) else { return .deleted }
            return .sketch(id: target.id, name: row["name"] as? String ?? target.title ?? "", entityID: nil)
        case .cadSketchEntity:
            guard let sketchID = target.containerID else { return .summaryOnly }
            guard let sketch = sketchRow(document, sketchID: sketchID, entityLimit: 1) else { return .deleted }
            if let rows = queryRows(document, scope: "constraints", extra: ["sketchID": sketchID.uuidString, "limit": 500]),
               rows.contains(where: { uuid($0["id"]) == target.id }) {
                return .sketch(id: sketchID, name: sketch["name"] as? String ?? "", entityID: target.id)
            }
            var offset = 0
            for _ in 0..<8 {
                let reply = document.nativeQueryJSON([
                    "scope": "sketches", "sketchID": sketchID.uuidString, "sketchOffset": 0, "sketchLimit": 1,
                    "entityOffset": offset, "entityLimit": 512,
                ])
                guard let object = jsonObject(reply), let row = (object["rows"] as? [[String: Any]])?.first else {
                    return .summaryOnly
                }
                let entities = row["entityRows"] as? [[String: Any]] ?? []
                if entities.contains(where: { uuid($0["id"]) == target.id }) {
                    return .sketch(id: sketchID, name: sketch["name"] as? String ?? "", entityID: target.id)
                }
                guard row["entityRowsTruncated"] as? Bool == true,
                      let next = row["nextEntityOffset"] as? Int, next > offset, !entities.isEmpty else {
                    return .deleted
                }
                offset = next
            }
            // Beyond the bounded entity scan: open the owning sketch without guessing.
            return .sketch(id: sketchID, name: sketch["name"] as? String ?? "", entityID: nil)
        case .cadFeature:
            let reply = CADParameterService(document: document).handle(action: "list", args: [:])
            guard reply["ok"] as? Bool == true, let features = reply["features"] as? [[String: Any]] else { return .mismatch }
            guard let row = features.first(where: { uuid($0["id"]) == target.id }) else { return .deleted }
            let outputs = (row["output_body_ids"] as? [String] ?? row["outputBodyIDs"] as? [String] ?? []).compactMap { UUID(uuidString: $0) }
            return .feature(id: target.id, name: row["name"] as? String ?? target.title ?? "", outputBodyIDs: outputs)
        case .cadAssemblyInstance:
            let reply = CADAssemblyService(document: document).handle(action: "instances", args: [:])
            guard reply["ok"] as? Bool == true, let rows = reply["instances"] as? [[String: Any]] else { return .mismatch }
            guard let row = rows.first(where: { uuid($0["id"]) == target.id }) else { return .deleted }
            let bodyID = uuid(row["effectiveBodyID"]) ?? uuid(row["bodyID"])
            return .instance(id: target.id, name: row["name"] as? String ?? target.title ?? "",
                             bodyID: bodyID, hidden: row["hidden"] as? Bool ?? false)
        case .cadDrawingPage:
            let reply = CADDrawingService(document: document).handle(action: "pages", args: [:])
            guard reply["ok"] as? Bool == true, let pages = reply["pages"] as? [[String: Any]] else { return .mismatch }
            guard let row = pages.first(where: { uuid($0["id"]) == target.id }) else { return .deleted }
            return .drawingPage(id: target.id, name: row["name"] as? String ?? target.title ?? "")
        default:
            return .summaryOnly
        }
    }

    private static func uuid(_ value: Any?) -> UUID? {
        if let id = value as? UUID { return id }
        if let raw = value as? String { return UUID(uuidString: raw) }
        return nil
    }

    private static func jsonObject(_ reply: CADCommandOutcome) -> [String: Any]? {
        guard reply.isOK else { return nil }
        return try? JSONSerialization.jsonObject(with: reply.payload) as? [String: Any]
    }

    private static func queryRows(_ document: FloeCADDocument, scope: String,
                                  extra: [String: Any] = [:]) -> [[String: Any]]? {
        var payload: [String: Any] = ["scope": scope]
        payload.merge(extra) { _, new in new }
        return jsonObject(document.nativeQueryJSON(payload))?["rows"] as? [[String: Any]]
    }

    private static func sketchRow(_ document: FloeCADDocument, sketchID: UUID,
                                  entityLimit: Int) -> [String: Any]? {
        queryRows(document, scope: "sketches", extra: [
            "sketchID": sketchID.uuidString, "sketchOffset": 0, "sketchLimit": 1,
            "entityOffset": 0, "entityLimit": entityLimit,
        ])?.first
    }
}

enum StudioPrintFocusResolution: Equatable, Sendable {
    case plate(plateID: UUID, objectIDs: [UUID], selectedObjectID: UUID?)
    case project
    case deleted
    case mismatch

    var isDeleted: Bool { self == .deleted }
}

enum StudioPrintFocus {
    static func resolve(focus: StudioChangeFocus, projectID: UUID,
                        in document: PrintProjectDocument) -> StudioPrintFocusResolution {
        guard focus.projectID == projectID, document.projectID == projectID,
              focus.surface == .printing else { return .mismatch }
        guard let target = focus.targets.first else {
            return focus.deletedCount > 0 ? .deleted : .project
        }
        let plates = document.plates ?? [PrintPlateDocument(id: document.plateID, name: "Plate 1")]
        let objects = document.objects ?? []
        switch target.role {
        case .printPlate:
            guard plates.contains(where: { $0.id == target.id }) else { return .deleted }
            let valid = Set(objects.filter { $0.plateID == target.id }.map(\.id))
            let linked = target.linkedIDs.filter { valid.contains($0) }
            return .plate(plateID: target.id, objectIDs: linked, selectedObjectID: linked.first)
        case .printObject:
            guard let plateID = target.containerID, plates.contains(where: { $0.id == plateID }) else { return .deleted }
            let valid = Set(objects.filter { $0.plateID == plateID }.map(\.id))
            guard valid.contains(target.id) else { return .deleted }
            var ordered: [UUID] = []
            for id in [target.id] + target.linkedIDs where valid.contains(id) && !ordered.contains(id) {
                ordered.append(id)
            }
            return .plate(plateID: plateID, objectIDs: ordered, selectedObjectID: target.id)
        default:
            return .project
        }
    }
}

enum StudioCAMFocusResolution: Equatable, Sendable {
    case operation(id: String, name: String, enabled: Bool)
    case tool(id: String, name: String)
    case setup
    case deleted
    case mismatch

    var isDeleted: Bool { self == .deleted }
}

enum StudioCAMFocus {
    static func resolve(focus: StudioChangeFocus, projectID: UUID,
                        in study: ManufacturingStudy) -> StudioCAMFocusResolution {
        guard focus.projectID == projectID, focus.surface == .manufacturing else { return .mismatch }
        guard let target = focus.targets.first else {
            return focus.deletedCount > 0 ? .deleted : .setup
        }
        switch target.role {
        case .camOperation:
            let wanted = target.key ?? target.id.uuidString
            if let op = study.cam?.operations.first(where: {
                $0.id == wanted || $0.id.caseInsensitiveCompare(wanted) == .orderedSame
            }) {
                return .operation(id: op.id, name: op.name, enabled: op.enabled)
            }
            return .deleted
        case .camTool:
            let wanted = target.key ?? target.id.uuidString
            if let tool = study.cam?.tools.first(where: { $0.id == wanted }) {
                return .tool(id: tool.id, name: tool.name)
            }
            return .deleted
        case .camStock, .camPostSettings:
            return .setup
        default:
            return .setup
        }
    }
}
#endif
