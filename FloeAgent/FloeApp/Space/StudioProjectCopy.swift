// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Pure, Foundation-only copy/merge/delivery-reuse contracts. Kept free of
/// UIKit and app singletons so the exact production rules can be compiled and
/// exercised by lightweight standalone checks as well as FloeAppTests.
nonisolated enum StudioCopyText {
    static var isChinese: Bool {
        switch UserDefaults.standard.string(forKey: "floe.settings.language") {
        case "zhHans": return true
        case "en": return false
        default: return Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") ?? false
        }
    }

    static func t(_ zh: String, _ en: String) -> String { isChinese ? zh : en }
}

nonisolated enum StudioCopyError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedKind
    case notIndependentCopy
    case unsavedChanges
    case staleRevision
    case missingCommonBase
    case baseMismatch
    case unsupportedChanges(count: Int)
    case invalidResolutions(String)
    case invalidTitle
    case sourceChanged
    case busy

    var errorDescription: String? {
        switch self {
        case .invalidTitle:
            return StudioCopyText.t(
                "请输入 1–160 个字符的有效副本名称，不能包含 /、\\、: 或控制字符。",
                "Enter a valid copy name of 1–160 characters without /, \\, :, or control characters.")
        case .unsupportedKind:
            return StudioCopyText.t(
                "此工程类型暂不支持工程副本与并行合并，可在编辑器中导出副本。",
                "This project type doesn't support engineering copies and parallel merge yet. Export a copy from its editor instead.")
        case .notIndependentCopy:
            return StudioCopyText.t(
                "自动同步重新切片与 CAM 仅适用于独立副本，原件需先确认修改。",
                "Automatic re-slicing and CAM sync are only available inside an independent copy. Confirm edits on the original first.")
        case .unsavedChanges:
            return StudioCopyText.t(
                "请先保存或放弃编辑器中的未保存修改，再创建副本或合并。",
                "Save or discard unsaved editor changes before creating a copy or merging.")
        case .staleRevision:
            return StudioCopyText.t(
                "工程版本已变化，请重新检查后重试；旧结果未被覆盖。",
                "The project revision changed. Check again before retrying; earlier results were not overwritten.")
        case .missingCommonBase:
            return StudioCopyText.t(
                "找不到共同基线版本，请先从同一设计版本创建副本。",
                "No shared baseline version was found. Create copies from the same design version first.")
        case .baseMismatch:
            return StudioCopyText.t(
                "两个副本不属于同一共同基线，未合并。",
                "These copies do not share the same baseline and were not merged.")
        case .unsupportedChanges(let count):
            return StudioCopyText.t(
                "有 \(count) 项修改暂不支持自动合并（如草图、变量或外观变更），两份副本均已保留。",
                "\(count) change(s) can't be merged automatically yet (such as sketch, variable or appearance edits). Both copies were kept.")
        case .invalidResolutions(let reason):
            switch reason {
            case "unknownRow":
                return StudioCopyText.t("冲突裁决包含未知项目，未合并。", "Conflict resolutions name an unknown item. Nothing was merged.")
            case "invalidChoice":
                return StudioCopyText.t("每项冲突只能选择保留当前副本或采用另一副本。", "Choose either the current copy or the incoming copy for each conflict.")
            default:
                return StudioCopyText.t("请为每一项真实冲突选择保留哪个版本后再合并。", "Choose which version to keep for every real conflict before merging.")
            }
        case .sourceChanged:
            return StudioCopyText.t(
                "副本在操作期间被修改，已停止且未覆盖任何文件。",
                "A copy changed while the operation was running. Stopped without overwriting any file.")
        case .busy:
            return StudioCopyText.t("此工程正在处理中，请稍后重试。", "This project is busy. Try again shortly.")
        }
    }
}

/// Durable lineage written only inside a newly created independent copy's
/// staging directory before the library publishes it. It is a provenance
/// record, never an authorization token: callers still prove live task
/// binding, mutation grant and exact revision CAS separately.
nonisolated struct StudioCopyLineage: Codable, Sendable, Equatable {
    static let fileName = "StudioCopyLineage.json"
    static let currentSchema = 1
    static let maximumBytes = 16 * 1_024
    static let maximumTitleCharacters = 160

    let schema: Int
    let copyProjectID: UUID
    let sourceProjectID: UUID
    let sourceTitle: String
    let sourceRevision: String
    let baseVersionID: UUID?
    let baseContentSHA256: String?
    let baseModelSHA256: String?
    let createdAt: Date

    init(copyProjectID: UUID, sourceProjectID: UUID, sourceTitle: String,
         sourceRevision: String, baseVersionID: UUID? = nil,
         baseContentSHA256: String? = nil, baseModelSHA256: String? = nil,
         createdAt: Date = Date()) {
        self.schema = Self.currentSchema
        self.copyProjectID = copyProjectID
        self.sourceProjectID = sourceProjectID
        self.sourceTitle = String(sourceTitle.prefix(Self.maximumTitleCharacters))
        self.sourceRevision = sourceRevision
        self.baseVersionID = baseVersionID
        self.baseContentSHA256 = baseContentSHA256
        self.baseModelSHA256 = baseModelSHA256
        self.createdAt = createdAt
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validatedTitle(_ raw: String) throws -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...maximumTitleCharacters).contains(clean.count), clean.utf8.count <= 480,
              clean != ".", clean != "..", !clean.hasPrefix("."),
              !clean.lowercased().hasSuffix(".floeproject"),
              clean.rangeOfCharacter(from: .controlCharacters) == nil,
              clean.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil else {
            throw StudioCopyError.invalidTitle
        }
        return clean
    }

    /// Bounded display title for a new copy; never used as an unchecked path.
    static func suggestedTitle(basedOn sourceTitle: String, suffix: String) -> String {
        var stem = sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        for ext in [".floeproject", ".floecad", ".floeeda"] where stem.lowercased().hasSuffix(ext) {
            stem = String(stem.dropLast(ext.count))
        }
        let tag = StudioCopyText.t("副本", "Copy") + " " + suffix
        let separator = " · "
        let budget = maximumTitleCharacters - tag.count - separator.count
        if budget < 1 { return String(tag.prefix(maximumTitleCharacters)) }
        while stem.count > budget { stem.removeLast() }
        stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? String(tag.prefix(maximumTitleCharacters)) : stem + separator + tag
    }

    func validated(for projectID: UUID) throws -> StudioCopyLineage {
        guard schema == Self.currentSchema, schema > 0,
              copyProjectID == projectID, sourceProjectID != copyProjectID,
              !sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              sourceTitle.count <= Self.maximumTitleCharacters,
              sourceTitle.rangeOfCharacter(from: .controlCharacters) == nil,
              !sourceRevision.isEmpty, sourceRevision.utf8.count <= 256,
              (baseVersionID == nil) == (baseContentSHA256 == nil),
              baseContentSHA256.map(Self.isDigest) ?? true,
              baseModelSHA256.map(Self.isDigest) ?? true else {
            throw StudioCopyError.sourceChanged
        }
        return self
    }
}

/// Pure validation for three-way CAD merge conflict choices. Actual feature
/// selection and OCCT rebuild stay in `CADTwoCopyMergeCore` / `DocumentSession`.
nonisolated enum StudioCopyMergePlanner {
    static let maximumResolutions = 256
    static let maximumRows = 120

    struct Row: Codable, Sendable, Equatable, Identifiable {
        let id: String
        let name: String
        let status: String
        let current: String
        let incoming: String
    }

    static func missingResolutions(_ resolutions: [String: String]?, conflictIDs: [String]) -> [String] {
        conflictIDs.filter { resolutions?[$0] == nil }
    }

    static func hasUnsupported(_ statuses: [String]) -> Bool {
        statuses.contains("unsupported")
    }

    static func validateResolutions(_ resolutions: [String: String], conflictIDs: [String]) throws {
        guard resolutions.count <= maximumResolutions, conflictIDs.count <= maximumResolutions else {
            throw StudioCopyError.invalidResolutions("unresolved")
        }
        let conflicts = Set(conflictIDs)
        guard Set(resolutions.keys).isSubset(of: conflicts) else {
            throw StudioCopyError.invalidResolutions("unknownRow")
        }
        guard resolutions.values.allSatisfy({ $0 == "current" || $0 == "incoming" }) else {
            throw StudioCopyError.invalidResolutions("invalidChoice")
        }
        guard missingResolutions(resolutions, conflictIDs: conflictIDs).isEmpty else {
            throw StudioCopyError.invalidResolutions("unresolved")
        }
    }
}

/// Decides whether a previously committed, fully verified batch can satisfy a
/// repeated same-version delivery instead of minting a duplicate package.
nonisolated enum StudioDeliveryReuse {
    static func canReuse(candidateDraft: Bool, candidateBlocked: Bool,
                         candidateRequestMatches: Bool, candidateRevision: String,
                         candidateFindingIDs: [String], candidateRepairs: [String],
                         requestedDraft: Bool, revision: String,
                         findingIDs: [String], repairs: [String]) -> Bool {
        guard candidateRequestMatches, candidateRevision == revision,
              candidateDraft == requestedDraft,
              candidateFindingIDs.count == findingIDs.count,
              Set(candidateFindingIDs) == Set(findingIDs),
              candidateRepairs == repairs else { return false }
        // A formal handoff can never reuse a draft or a blocked package.
        return requestedDraft || (!candidateDraft && !candidateBlocked)
    }
}
