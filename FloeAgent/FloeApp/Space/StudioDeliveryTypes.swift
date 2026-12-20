// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation

/// Optional structured location carried by a delivery finding.
///
/// It holds only identities, container links and a short display label — never
/// geometry bytes or file paths. Resolving it against a live editor grants no
/// editing authority: the editor re-validates the project, board/plate and
/// object identity before moving any selection or viewport.
nonisolated struct StudioDeliveryTarget: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case project, board, sheet, symbol, component, footprint, pad, track, via, zone, keepout, hole, net
        case part, sketch, sketchEntity, feature, assemblyInstance, drawingPage
        case plate, printObject
        case operation, tool, stock, postSettings
    }

    var kind: Kind
    /// Explicit owning project. A mismatch with the review request refuses navigation.
    var projectID: UUID?
    /// Primary object UUID (body, sketch, entity, feature, instance, page, plate, object, component...).
    var id: UUID?
    /// Non-UUID stable identity, such as a CAM operation id or electronics net id.
    var key: String?
    /// Owning board, sheet, sketch or plate UUID.
    var containerID: UUID?
    /// Logical component or secondary string container identity.
    var containerKey: String?
    /// Related objects involved in the same issue (interference pair, overlap pair, net copper).
    var linkedIDs: [UUID]
    /// Related string identities (for example every net id touched by a DRC/ERC issue).
    var linkedKeys: [String]
    var label: String?
    /// Editor surface hint (`cad2D`, `cad3D`, `electronics`, `printing`, `manufacturing`).
    var surface: String?
    /// Source revision observed when the finding was produced, when available.
    var revision: String?

    init(kind: Kind, projectID: UUID? = nil, id: UUID? = nil, key: String? = nil,
         containerID: UUID? = nil, containerKey: String? = nil,
         linkedIDs: [UUID] = [], linkedKeys: [String] = [], label: String? = nil,
         surface: String? = nil, revision: String? = nil) {
        self.kind = kind
        self.projectID = projectID
        self.id = id
        self.key = key
        self.containerID = containerID
        self.containerKey = containerKey
        self.linkedIDs = Array(linkedIDs.prefix(64))
        self.linkedKeys = Array(linkedKeys.prefix(32))
        self.label = label.map { String($0.prefix(160)) }
        self.surface = surface
        self.revision = revision
    }

    private enum CodingKeys: String, CodingKey {
        case kind, projectID, id, key, containerID, containerKey
        case linkedIDs, linkedKeys, label, surface, revision
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decodeIfPresent(Kind.self, forKey: .kind) ?? .project
        projectID = try values.decodeIfPresent(UUID.self, forKey: .projectID)
        id = try values.decodeIfPresent(UUID.self, forKey: .id)
        key = try values.decodeIfPresent(String.self, forKey: .key)
        containerID = try values.decodeIfPresent(UUID.self, forKey: .containerID)
        containerKey = try values.decodeIfPresent(String.self, forKey: .containerKey)
        linkedIDs = Array((try values.decodeIfPresent([UUID].self, forKey: .linkedIDs) ?? []).prefix(64))
        linkedKeys = Array((try values.decodeIfPresent([String].self, forKey: .linkedKeys) ?? []).prefix(32))
        label = try values.decodeIfPresent(String.self, forKey: .label)
        surface = try values.decodeIfPresent(String.self, forKey: .surface)
        revision = try values.decodeIfPresent(String.self, forKey: .revision)
    }

    /// Best-effort interpretation of a legacy finding that only stored `objectID`.
    static func legacy(area: String, objectID: UUID?, boardID: UUID? = nil) -> StudioDeliveryTarget? {
        guard let objectID else { return nil }
        let kind: Kind
        switch area {
        case "cad": kind = .part
        case "cam": kind = .operation
        case "print": kind = .plate
        case "pcb": kind = .component
        default: kind = .project
        }
        let container: UUID?
        switch area {
        case "pcb": container = boardID
        case "print": container = objectID
        default: container = nil
        }
        return StudioDeliveryTarget(kind: kind, id: objectID, containerID: container,
                                     surface: area == "cam" ? "manufacturing" : nil)
    }
}

nonisolated struct StudioDeliveryFinding: Codable, Hashable, Sendable, Identifiable {
    enum Severity: String, Codable, Sendable { case blocker, warning }
    let code: String
    let severity: Severity
    let area: String
    let objectID: UUID?
    let zh: String
    let en: String
    let repair: String?
    let target: StudioDeliveryTarget?

    init(_ code: String, _ severity: Severity, _ area: String, _ objectID: UUID?, _ zh: String, _ en: String,
         repair: String? = nil, target: StudioDeliveryTarget? = nil) {
        self.code = code
        self.severity = severity
        self.area = area
        self.objectID = objectID
        self.zh = String(zh.prefix(320))
        self.en = String(en.prefix(320))
        self.repair = repair
        self.target = target
    }

    private enum CodingKeys: String, CodingKey {
        case code, severity, area, objectID, zh, en, repair, target
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        code = try values.decode(String.self, forKey: .code)
        severity = try values.decodeIfPresent(Severity.self, forKey: .severity) ?? .warning
        area = try values.decode(String.self, forKey: .area)
        objectID = try values.decodeIfPresent(UUID.self, forKey: .objectID)
        zh = String((try values.decodeIfPresent(String.self, forKey: .zh) ?? "").prefix(320))
        en = String((try values.decodeIfPresent(String.self, forKey: .en) ?? "").prefix(320))
        repair = try values.decodeIfPresent(String.self, forKey: .repair)
        target = try values.decodeIfPresent(StudioDeliveryTarget.self, forKey: .target)
    }

    var id: String {
        [area, code, objectID?.uuidString ?? "", target?.key ?? "", zh, en].joined(separator: "/")
    }

    /// Structured target when present, otherwise a conservative legacy fallback.
    func resolvedTarget(boardID: UUID? = nil) -> StudioDeliveryTarget? {
        if let target { return target }
        return StudioDeliveryTarget.legacy(area: area, objectID: objectID, boardID: boardID)
    }
}
#endif
