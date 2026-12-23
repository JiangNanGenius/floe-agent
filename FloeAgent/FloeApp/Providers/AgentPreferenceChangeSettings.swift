// FloeApp — Agent preference change card: explicit non-sensitive settings whitelist.
//
// SPDX-License-Identifier: MPL-2.0
//
// The `setPreference` lane of `AgentPreferenceChangeView` may only touch the
// ordinary, non-sensitive UserDefaults switches enumerated here. The keys are
// exactly the ones the existing Settings ▸ General page already exposes; none
// of them gates permissions, privacy, sync, network, memory, model
// capability, cost, or credentials. Unknown strings are rejected before any
// defaults access, so an arbitrary key can never reach UserDefaults.

import Foundation

/// Explicit whitelist of ordinary, non-sensitive settings the Agent
/// preference card may read and write.
///
/// Raw values are the stable public names the host passes via
/// `AgentPreferenceChangeView(setting:)`. Defaults keys stay private and are
/// never derived from caller input.
enum AgentPreferenceChangeSetting: String, CaseIterable, Sendable {

    /// Settings ▸ General ▸ Files ▸ "Use Trash".
    /// When off, deleting from the file list removes items permanently.
    case useTrash

    /// Settings ▸ General ▸ Hardware Keyboard ▸ Return key behavior.
    /// `true` means Return sends the message; `false` inserts a newline.
    /// Backed by the persisted enum raw value ("send" / "newline").
    case hardwareReturnSends

    /// Settings ▸ General ▸ foldable adaptation (shown only on foldable
    /// hardware). Adapts the layout around the device hinge.
    case foldableAdaptation

    /// The exact UserDefaults key backing this setting. Private so no caller
    /// can inject or construct a key.
    var defaultsKey: String {
        switch self {
        case .useTrash:
            return "space.personalFiles.trashEnabled"
        case .hardwareReturnSends:
            return "floe.settings.hardwareReturnBehavior"
        case .foldableAdaptation:
            return "floe.layout.foldableAdaptationEnabled"
        }
    }

    /// Current persisted value. Reads use the same default semantics as the
    /// existing Settings controls (missing key == factory default).
    func currentValue(in defaults: UserDefaults = .standard) -> Bool {
        switch self {
        case .useTrash, .foldableAdaptation:
            // Matches PersonalLibraryDeletionPreferences.usesTrash and
            // LayoutPreferences: an absent key means enabled.
            return defaults.object(forKey: defaultsKey) as? Bool ?? true
        case .hardwareReturnSends:
            // ComposerHardwareReturnBehavior persists its rawValue; "send"
            // means Return sends. Missing key means .newline.
            return defaults.string(forKey: defaultsKey) == "send"
        }
    }

    /// Persist a new value using the exact encoding the Settings page uses,
    /// so the card and Settings stay byte-compatible.
    func setValue(_ value: Bool, in defaults: UserDefaults = .standard) {
        switch self {
        case .useTrash, .foldableAdaptation:
            defaults.set(value, forKey: defaultsKey)
        case .hardwareReturnSends:
            defaults.set(value ? "send" : "newline", forKey: defaultsKey)
        }
    }

    /// Bilingual one-line purpose, Chinese.
    var purposeChinese: String {
        switch self {
        case .useTrash:
            return "删除文件时先移入回收站，可在回收站内恢复或清理；关闭后删除将永久移除。"
        case .hardwareReturnSends:
            return "硬件键盘 Return 键的行为：开启后直接发送消息，关闭时插入换行。"
        case .foldableAdaptation:
            return "在折叠屏设备上围绕铰链自动调整布局；仅在折叠硬件上显示。"
        }
    }

    /// Bilingual one-line purpose, English.
    var purposeEnglish: String {
        switch self {
        case .useTrash:
            return "Deleted files move to Trash first and can be restored or removed there; turning this off deletes permanently."
        case .hardwareReturnSends:
            return "Hardware Return key behavior: when on, Return sends the message; when off, it inserts a newline."
        case .foldableAdaptation:
            return "Adapts the layout around the hinge on foldable devices; shown only on foldable hardware."
        }
    }

    /// Stable card-facing title, Chinese.
    var titleChinese: String {
        switch self {
        case .useTrash: return "使用回收站"
        case .hardwareReturnSends: return "Return 键发送消息"
        case .foldableAdaptation: return "折叠屏布局自适应"
        }
    }

    /// Stable card-facing title, English.
    var titleEnglish: String {
        switch self {
        case .useTrash: return "Use Trash"
        case .hardwareReturnSends: return "Return Key Sends"
        case .foldableAdaptation: return "Foldable Layout Adaptation"
        }
    }

    /// Look up a whitelist member by its stable public name. Unknown names
    /// return nil and therefore never reach UserDefaults.
    static func setting(named rawValue: String) -> AgentPreferenceChangeSetting? {
        allCases.first { $0.rawValue == rawValue }
    }

    /// Host-facing snapshot of every whitelisted setting's current value,
    /// keyed by the stable public name. Read-only by construction.
    static var supportedSettings: [String: Bool] {
        supportedSettings(in: .standard)
    }

    /// Injectable form so tests can pin the snapshot against an isolated
    /// defaults suite instead of the process-standard one.
    static func supportedSettings(in defaults: UserDefaults = .standard) -> [String: Bool] {
        Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0.currentValue(in: defaults)) })
    }
}
