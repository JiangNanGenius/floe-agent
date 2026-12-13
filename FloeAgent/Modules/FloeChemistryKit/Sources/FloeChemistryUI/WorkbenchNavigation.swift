import Foundation
import FloeChemistryCore

/// Optional host localizer (installed by the App with FloeL10n.bilingual),
/// matching the other native workbenches so an in-app language switch applies
/// immediately without waiting for a process locale refresh.
public enum ChemistryUIStrings {
    private static let localizerLock = NSLock()
    nonisolated(unsafe) private static var installedLocalizer: (@Sendable (String, String) -> String)?
    /// Receives (chinese, english), matching FloeL10n.bilingual.
    public static var localizer: (@Sendable (String, String) -> String)? {
        get { localizerLock.withLock { installedLocalizer } }
        set { localizerLock.withLock { installedLocalizer = newValue } }
    }
    static func resolve(_ english: String, _ chinese: String, preferredLanguages: [String]) -> String {
        preferredLanguages.first?.hasPrefix("zh") == true ? chinese : english
    }
    static func text(_ english: String, _ chinese: String) -> String {
        if let localizer { return localizer(chinese, english) }
        return resolve(english, chinese, preferredLanguages: Locale.preferredLanguages)
    }
}

public func chemistryText(_ english: String, _ chinese: String) -> String {
    ChemistryUIStrings.text(english, chinese)
}
extension ChemicalKind {
    var displayTitle: String {
        switch self {
        case .molecule: chemistryText("Molecule", "分子")
        case .crystal: chemistryText("Crystal", "晶体")
        case .biomolecule: chemistryText("Biomolecular structure", "生物结构")
        case .reaction: chemistryText("Reaction", "反应")
        case .spectrum: chemistryText("Spectrum", "谱图")
        case .trajectory: chemistryText("Trajectory", "轨迹")
        case .note: chemistryText("Text", "文字")
        }
    }
}
extension ChemicalObject {
    var requiresPreparation: Bool { facts?["preparationRequired"] == .bool(true) }
    var displaySummary: String {
        requiresPreparation ? chemistryText("Awaiting processing", "待处理") : (facts?["formula"]?.string ?? kind.displayTitle)
    }
}
extension ChemistryRunStatus {
    var displayTitle: String {
        switch self {
        case .queued: chemistryText("Queued", "等待执行")
        case .running: chemistryText("Running", "计算中")
        case .succeeded: chemistryText("Completed", "已完成")
        case .failed: chemistryText("Failed", "失败")
        case .cancelled: chemistryText("Cancelled", "已停止")
        case .interrupted: chemistryText("Interrupted", "已中断")
        }
    }
}
func chemistryEnvironmentTitle(_ id: String) -> String { id == "native.local" ? chemistryText("On this device", "本机") : chemistryText("Configured environment", "已配置环境") }
func chemistryMethodTitle(_ id: String) -> String {
    switch id {
    case "uff.optimize": chemistryText("UFF · optimize geometry", "UFF · 几何优化")
    case "uff.energy": chemistryText("UFF · evaluate energy", "UFF · 能量计算")
    case "analyze": chemistryText("Structure analysis", "结构分析")
    case "measure": chemistryText("Distance, angle and dihedral", "距离、角度与二面角")
    case "trajectory.frame": chemistryText("Trajectory frame", "轨迹帧")
    case "crystal.supercell": chemistryText("Crystal supercell", "晶体超胞")
    case "rdkit.embed": chemistryText("3D structure generation", "三维结构生成")
    case "rdkit.conformers": chemistryText("Conformer search", "构象搜索")
    case "rdkit.describe": chemistryText("Molecular descriptors", "分子描述符")
    case "rdkit.similarity": chemistryText("Molecular similarity", "分子相似性")
    case "rdkit.substructure": chemistryText("Substructure search", "子结构检索")
    case "rdkit.reaction": chemistryText("Reaction rules", "反应规则")
    case "gemmi.crystal": chemistryText("Crystal structure", "晶体结构")
    case "gemmi.diffraction": chemistryText("X-ray diffraction", "X 射线衍射")
    case "gemmi.structure": chemistryText("Biomolecular structure analysis", "生物结构分析")
    case "openmm.lennardJones": chemistryText("Lennard-Jones particle dynamics", "Lennard-Jones 粒子动力学")
    case "openmm.system": chemistryText("OpenMM dynamics · supplied system", "OpenMM 动力学 · 指定体系")
    case "xtb.singlepoint": chemistryText("xTB single-point energy", "xTB 单点能")
    case "xtb.optimize": chemistryText("xTB geometry optimization", "xTB 几何优化")
    default: id
    }
}

/// Shared kind icon for the object sidebar, compact navigator and document outline.
func chemistryObjectSymbol(_ kind: ChemicalKind) -> String {
    switch kind {
    case .spectrum: "waveform.path"
    case .crystal: "cube"
    case .reaction: "arrow.right"
    case .note: "text.alignleft"
    case .trajectory: "point.3.connected.trianglepath.dotted"
    case .molecule, .biomolecule: "atom"
    }
}

/// Presentation-only object filter. It never mutates project order or data.
struct ChemistryObjectQuery: Equatable, Sendable {
    var text = ""
    var kind: ChemicalKind? = nil

    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isActive: Bool { kind != nil || !trimmedText.isEmpty }

    func filter(_ objects: [ChemicalObject]) -> [ChemicalObject] {
        let tokens = ChemistryDocumentOutline.tokens(trimmedText)
        return objects.filter { object in
            if let kind, object.kind != kind { return false }
            guard !tokens.isEmpty else { return true }
            return ChemistryDocumentOutline.matches(Self.haystack(for: object), tokens: tokens)
        }
    }

    /// Only kinds that actually occur in the project, in first-seen order.
    static func presentKinds(in objects: [ChemicalObject]) -> [ChemicalKind] {
        var seen = Set<ChemicalKind>()
        return objects.compactMap { seen.insert($0.kind).inserted ? $0.kind : nil }
    }

    private static func haystack(for object: ChemicalObject) -> String {
        var fields = [object.title, object.displaySummary, object.kind.displayTitle, object.format]
        if let original = object.originalFormat { fields.append(original) }
        if let smiles = object.sketchSMILES { fields.append(smiles) }
        // Text-like inputs help locate a note or reaction by its contents;
        // derived JSON/KET blobs are skipped and long sources are bounded.
        switch object.format.lowercased() {
        case "smi", "smiles", "xyz", "reaction.json", "text", "csv", "mol", "sdf", "pdb":
            fields.append(String(object.source.prefix(8192)))
        default:
            break
        }
        return fields.joined(separator: "\n")
    }
}

struct ChemistryDocumentSection: Equatable, Sendable, Identifiable {
    let id: UUID
    let objectID: UUID?
    let title: String
    let detail: String
    let preview: String
    let symbol: String
    let isObject: Bool
}

enum ChemistryDocumentOutline {
    static let previewLimit = 160

    static func sections(blocks: [ChemistryBlock], objects: [ChemicalObject], drafts: [UUID: String] = [:]) -> [ChemistryDocumentSection] {
        let byID = Dictionary(uniqueKeysWithValues: objects.map { ($0.id, $0) })
        var textIndex = 0
        return blocks.map { block in
            let text = drafts[block.id] ?? block.text
            if let objectID = block.objectID, let object = byID[objectID] {
                return ChemistryDocumentSection(
                    id: block.id, objectID: object.id,
                    title: object.title, detail: object.displaySummary,
                    preview: preview(of: text), symbol: chemistryObjectSymbol(object.kind), isObject: true)
            }
            textIndex += 1
            let lines = nonEmptyLines(text)
            let title = lines.first.map { truncate($0, limit: 60) }
                ?? chemistryText("Text section \(textIndex)", "文字段落 \(textIndex)")
            let rest = lines.dropFirst().joined(separator: " ")
            return ChemistryDocumentSection(
                id: block.id, objectID: nil,
                title: title, detail: chemistryText("Text", "文字"),
                preview: truncate(rest, limit: previewLimit), symbol: "text.alignleft", isObject: false)
        }
    }

    static func matching(_ sections: [ChemistryDocumentSection], query: String) -> [ChemistryDocumentSection] {
        let tokens = tokens(query)
        guard !tokens.isEmpty else { return sections }
        return sections.filter { ChemistryDocumentOutline.matches([$0.title, $0.detail, $0.preview].joined(separator: "\n"), tokens: tokens) }
    }

    static func sectionID(forObjectID objectID: UUID, in blocks: [ChemistryBlock]) -> UUID? {
        blocks.first(where: { $0.objectID == objectID })?.id
    }

    static func tokens(_ query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func matches(_ haystack: String, tokens: [String]) -> Bool {
        tokens.allSatisfy { haystack.range(of: $0, options: .caseInsensitive) != nil }
    }

    static func preview(of text: String) -> String {
        truncate(nonEmptyLines(text).joined(separator: " "), limit: previewLimit)
    }

    static func nonEmptyLines(_ text: String) -> [String] {
        String(text.prefix(4096)).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Bounded truncation: never scans a whole oversized block on the UI actor.
    static func truncate(_ value: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        var iterator = value.makeIterator()
        var result = ""
        result.reserveCapacity(limit)
        var count = 0
        while count < limit, let character = iterator.next() {
            result.append(character)
            count += 1
        }
        if iterator.next() != nil {
            if !result.isEmpty { result.removeLast() }
            result.append("…")
        }
        return result
    }
}

enum ChemistryRunTray {
    /// Opening an existing project keeps historical runs collapsed; live runs
    /// and newly started runs expand the tray so progress and Apply stay visible.
    static func shouldExpand(runs: [ChemistryRun], previousCount: Int?) -> Bool {
        if runs.contains(where: { [.queued, .running].contains($0.status) }) { return true }
        guard let previousCount else { return false }
        return runs.count > previousCount
    }

    static func statusSummary(runs: [ChemistryRun]) -> String? {
        guard let latest = runs.last else { return nil }
        let active = runs.filter { [.queued, .running].contains($0.status) }.count
        if active > 0 { return "\(active) " + chemistryText("active", "个进行中") }
        return latest.status.displayTitle
    }
}
