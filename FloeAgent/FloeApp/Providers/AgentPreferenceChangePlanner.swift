// FloeApp — Agent preference change card: pure decision core.
//
// SPDX-License-Identifier: MPL-2.0
//
// Foundation-only rules behind `AgentPreferenceChangeView`: strict request
// parsing against the settings whitelist, model-candidate validation against
// the live enabled-model list, confirm-time stale/concurrency verdicts, and
// the call-`finish`-exactly-once gate. Kept free of SwiftUI and
// ConversationCenter so the logic is directly testable; the view model in
// AgentPreferenceChangeView.swift is a thin MainActor adapter over these
// rules and performs the actual ConversationCenter / UserDefaults IO.

import Foundation

/// Actions the card understands. Anything else is rejected at parse time.
enum AgentPreferenceChangeAction: String, Sendable {
    /// Set the default Agent model for new conversations.
    case setDefault
    /// Set the auxiliary text model (nil modelID = follow the default).
    case setAuxiliary
    /// Flip one whitelisted, ordinary, non-sensitive setting.
    case setPreference
}

/// A fully validated request. No UI state exists until parsing produced one
/// of these, so invalid host input can only render an unavailable card.
enum AgentPreferenceChangeRequest: Equatable, Sendable {
    case setDefault(modelID: UUID)
    case setAuxiliary(modelID: UUID?)
    case setPreference(setting: AgentPreferenceChangeSetting, enabled: Bool)
}

/// What a finished apply means for the card.
enum AgentPreferenceChangeConfirmVerdict: Equatable, Sendable {
    /// Stored value verified — the card may call finish(true) and dismiss.
    case finish
    /// isCurrent() flipped or the staged model vanished while applying —
    /// show the stale state and offer a reload; never call finish.
    case treatAsObsolete
    /// Persistence or post-save verification failed — keep the staged draft,
    /// surface the error, and allow retry; never call finish.
    case treatAsFailed
}

enum AgentPreferenceChangePlanner {

    /// Strict parse from the host-supplied strings. Rejects: unknown actions,
    /// setDefault without a modelID, setAuxiliary modelID is allowed to be
    /// nil (follow default), setPreference without an explicit enabled value,
    /// and any setting name outside the whitelist (this is what guarantees an
    /// arbitrary key can never reach UserDefaults).
    static func parse(
        action: String?,
        modelID: UUID?,
        setting: String?,
        enabled: Bool?
    ) -> AgentPreferenceChangeRequest? {
        guard let action, let parsed = AgentPreferenceChangeAction(rawValue: action) else {
            return nil
        }
        switch parsed {
        case .setDefault:
            guard let modelID else { return nil }
            return .setDefault(modelID: modelID)
        case .setAuxiliary:
            return .setAuxiliary(modelID: modelID)
        case .setPreference:
            guard let setting,
                  let key = AgentPreferenceChangeSetting.setting(named: setting),
                  let enabled else {
                return nil
            }
            return .setPreference(setting: key, enabled: enabled)
        }
    }

    /// Validate the request against the live candidate model IDs taken from
    /// ConversationCenter at confirm time (not just load time), so a model
    /// that was disabled or deleted mid-flight is caught before writing.
    /// Preferences carry no model reference and are always valid here.
    static func validateSelection(
        _ request: AgentPreferenceChangeRequest,
        candidateModelIDs: Set<UUID>
    ) -> Bool {
        switch request {
        case .setDefault(let id):
            return candidateModelIDs.contains(id)
        case .setAuxiliary(let id):
            // nil explicitly means "follow the default agent model".
            guard let id else { return true }
            return candidateModelIDs.contains(id)
        case .setPreference:
            return true
        }
    }

    /// Decide the outcome after the async save finished. `externalChanged`
    /// compares the current isCurrent() with the snapshot captured when the
    /// card opened (the host uses it to flag "this row is no longer current").
    /// `stagedModelStillValid` re-checks the staged choice against the freshly
    /// reloaded candidate list. `storedMatchesStaged` re-reads the persisted
    /// value and compares it with what the card tried to save.
    static func verdict(
        externalChanged: Bool,
        stagedModelStillValid: Bool,
        storedMatchesStaged: Bool
    ) -> AgentPreferenceChangeConfirmVerdict {
        if externalChanged || !stagedModelStillValid { return .treatAsObsolete }
        if !storedMatchesStaged { return .treatAsFailed }
        return .finish
    }

    /// Guards the host `finish` callback so confirm/cancel/dismiss races can
    /// never deliver it twice. The first attempt wins; later attempts are
    /// dropped regardless of the success value.
    struct FinishGate: Sendable {
        private(set) var didFinish = false

        /// Returns true exactly once.
        mutating func markFinished() -> Bool {
            guard !didFinish else { return false }
            didFinish = true
            return true
        }
    }
}
