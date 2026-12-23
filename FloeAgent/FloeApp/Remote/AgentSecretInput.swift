// SPDX-License-Identifier: MPL-2.0
import Foundation

enum AgentSecretInput {

    /// Minimal transcript-row shape the source-selection policy needs.
    struct TranscriptEntry: Sendable, Equatable, Identifiable {
        let id: UUID
        let createdAt: Date
        let role: String
        let runID: UUID?

        init(id: UUID, createdAt: Date, role: String, runID: UUID?) {
            self.id = id
            self.createdAt = createdAt
            self.role = role
            self.runID = runID
        }
    }

    /// Credential-owner binding in the shape the policy needs. Mirrors
    /// FloePersistence.CredentialOwner's three production cases exactly.
    enum BoundOwner: Sendable, Equatable {
        case conversation(UUID)
        case workspace(UUID)
        case vault
    }

    /// Everything collected from the single current-turn message.
    struct CandidateFacts: Sendable, Equatable {
        /// Route 1: vault-resolved exact values keyed by credential id for
        /// ⟨credential:ID⟩ references that passed origin + ownership checks.
        var placeholderValues: [UUID: String]
        /// Route 2: explicit fragments still visible in this turn's local
        /// text (caller already applied the conservative ingress scanner).
        var fragmentValues: [String]

        init(placeholderValues: [UUID: String] = [:], fragmentValues: [String] = []) {
            self.placeholderValues = placeholderValues
            self.fragmentValues = fragmentValues
        }
    }

    /// Only durable local user ingress binds a credential to this flow —
    /// the same origin set ConversationCenter.hydrateModelUserInputs trusts.
    static func allowsOrigin(_ origin: String?) -> Bool {
        origin == "chat-ingress"
            || origin?.hasPrefix("user-question-ingress:") == true
    }

    /// Same ownership rule as hydrateModelUserInputs: the record must belong
    /// to this conversation, to this conversation's workspace, or be an
    /// explicit vault reference appearing in the native user message.
    static func allowsOwner(
        _ owner: BoundOwner,
        conversationID: UUID,
        workspaceID: UUID?
    ) -> Bool {
        switch owner {
        case .conversation(let id):
            return id == conversationID
        case .workspace(let id):
            return workspaceID.map { id == $0 } ?? false
        case .vault:
            return true
        }
    }

    /// Picks the current turn's single local user message.
    ///
    /// "Current turn" is defined strictly: the latest user-authored row in
    /// the transcript must carry exactly this runID. A newer user message
    /// bound to a different run, a legacy row without a run binding, or a
    /// transcript whose user rows are only historical all fail closed to nil,
    /// so a restored/replayed/stale run can never read another turn's input.
    /// System rows (browser-return mirrors, proposal decisions, evidence
    /// notices) are never user-authored input and are ignored.
    static func currentTurnUserEntry(
        _ entries: [TranscriptEntry],
        runID: UUID
    ) -> TranscriptEntry? {
        let userRows = entries.filter { $0.role == userRole }
        guard let latest = userRows.max(
            by: { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        ) else { return nil }
        guard latest.runID == runID else { return nil }
        return latest
    }

    /// Upper bound for one candidate value (PEM blocks included). Matches the
    /// projection's bounded-disclosure posture without duplicating its cap.
    static let maximumValueBytes = 16_384

    /// Ambiguity rule: exactly one distinct value across both routes -> it;
    /// otherwise nil. Values are trimmed of surrounding whitespace before
    /// comparison so the same key with accidental padding still counts as
    /// one candidate. An empty or oversized value is dropped, never returned.
    static func decide(_ facts: CandidateFacts) -> String? {
        var distinct = Set<String>()
        for value in facts.placeholderValues.values { insertDistinctValue(value, into: &distinct) }
        for value in facts.fragmentValues { insertDistinctValue(value, into: &distinct) }
        guard distinct.count == 1, let only = distinct.first else { return nil }
        return only
    }

    static let userRole = "user"

    private static func insertDistinctValue(_ raw: String, into set: inout Set<String>) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= maximumValueBytes else { return }
        set.insert(value)
    }
}
