// SPDX-License-Identifier: MPL-2.0
#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import FloePersistence
import FloeSecurity
import FloeSync

extension AgentSecretInput {

    /// Returns the single unambiguous locally-provided credential candidate
    /// for the CURRENT turn of the CURRENT main-session run, or nil.
    ///
    /// Source limitation: only the current turn's single local user message
    /// (latest user-authored transcript row bound to this exact run) is
    /// consulted. Never old history, task restore/replay, tools, web, system
    /// or model content. Model-supplied raw keys or reference IDs are never
    /// accepted — this function takes only (center, runID, conversationID).
    ///
    /// Route 1 (preferred): ⟨credential:UUID⟩ references already bound by the
    /// project's ingress (origin chat-ingress / user-question-ingress:* with
    /// conversation/workspace/vault ownership) are resolved through the same
    /// vault the run hydration uses.
    /// Route 2 (fallback): an explicit fragment proactively provided in this
    /// turn's local text, seen by the conservative SecretIngressScanner.
    /// Exactly one distinct value -> returned; otherwise nil.
    ///
    /// The returned value is IN-MEMORY plaintext: the caller must hand it
    /// only to the native secure transaction and must not log/persist it.
    @MainActor
    static func candidate(
        center: ConversationCenter,
        runID: UUID,
        conversationID: UUID
    ) async throws -> String? {
        guard let source = try await currentTurnMessage(
            center: center, runID: runID, conversationID: conversationID
        ) else { return nil }

        // Route 1 — existing credential references and bindings.
        var placeholderValues: [UUID: String] = [:]
        for id in ModelUserInputProjection.credentialIDs(in: source.text) {
            guard let record = try await center.environment.credentialStore.record(id: id),
                  Self.allowsOrigin(record.origin),
                  Self.allowsOwner(
                      boundOwner(record.owner),
                      conversationID: conversationID,
                      workspaceID: source.workspaceID
                  )
            else { continue }
            let vault = center.launchTestHooks.ingressCredentialVault ?? center.environment.credentialVault
            guard let bytes = try? await vault.resolveForApprovedUse(CredentialHandle(id: id)),
                  let value = String(data: bytes, encoding: .utf8) else { continue }
            placeholderValues[id] = value
        }

        // Route 2 — explicit fragment proactively provided in this turn.
        let scanned = SecretIngressScanner.scan(source.text)
        let fragmentValues = scanned.captures.compactMap { String(data: $0.value, encoding: .utf8) }

        return Self.decide(CandidateFacts(
            placeholderValues: placeholderValues,
            fragmentValues: fragmentValues
        ))
    }

    /// Returns this turn's SAFE directive text: the current-turn local user
    /// message text, defensively re-sanitized so it may contain credential
    /// placeholders but NEVER key plaintext visible to the conservative
    /// ingress scanner. The host matches this text — and only this text —
    /// locally against the user's explicit action plus the exact service
    /// name or a real complete URL. It never reads attachments, external
    /// content, history, replay or model output; any uncertainty is nil.
    ///
    /// This also serves keyless current-turn delete directives: a message
    /// such as "删除 Anthropic 的密钥" with no fragment at all still yields
    /// its (unchanged) text here.
    ///
    /// The persisted turn text is already placeholder-safe for everything
    /// ingress captured; scanning again is idempotent for those placeholders
    /// (the scanner skips values containing ⟨credential:⟩) and replaces any
    /// scanner-visible raw fragment with an inert placeholder. The inert
    /// placeholder has no vault record, so it can never be resolved later.
    @MainActor
    static func directive(
        center: ConversationCenter,
        runID: UUID,
        conversationID: UUID
    ) async throws -> String? {
        guard let source = try await currentTurnMessage(
            center: center, runID: runID, conversationID: conversationID
        ) else { return nil }
        return directiveText(from: source.text)
    }

    /// Anti-leak transform applied to the selected turn text: the persisted
    /// text is already placeholder-safe for everything ingress captured, and
    /// scanning again is idempotent for those placeholders (the scanner skips
    /// values containing ⟨credential:⟩) while replacing any scanner-visible
    /// raw fragment with an inert placeholder that has no vault record and
    /// can never be resolved later. Pure and nonisolated so FloeAppTests can
    /// pin the guarantee directly.
    static func directiveText(from raw: String) -> String? {
        let safe = SecretIngressScanner.scan(raw).sanitizedText
        let trimmed = safe.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Shared source selection: temporary chats never supply candidates
    /// (RAM-only ceiling, no durable vault binding), the run must really
    /// exist and belong to this conversation, and the current turn's single
    /// local user message must be the latest user-authored row bound to this
    /// exact run.
    @MainActor
    private static func currentTurnMessage(
        center: ConversationCenter,
        runID: UUID,
        conversationID: UUID
    ) async throws -> (text: String, workspaceID: UUID?)? {
        guard !center.isTemporaryConversation(conversationID) else { return nil }
        let runStore = center.runStore(for: conversationID)
        guard let run = try await runStore.run(id: runID),
              run.conversationID == conversationID else { return nil }
        let conversationStore = center.conversationStore(for: conversationID)
        guard try await conversationStore.conversation(id: conversationID) != nil else { return nil }
        let messages = try await conversationStore.recentMessages(conversationID: conversationID, limit: 64)
        let entries = messages.map {
            TranscriptEntry(id: $0.id, createdAt: $0.createdAt, role: $0.role, runID: $0.runID)
        }
        guard let selected = Self.currentTurnUserEntry(entries, runID: runID),
              let text = messages.first(where: { $0.id == selected.id })?.content,
              center.settingRequests.matches(runID: runID, messageID: selected.id, text: text) else { return nil }
        let workspaceID = center.environment.workspaceCenter.workspaceID(for: conversationID)
        return (text, workspaceID)
    }

    private static func boundOwner(_ owner: CredentialOwner) -> BoundOwner {
        switch owner {
        case .conversation(let id): .conversation(id)
        case .workspace(let id): .workspace(id)
        case .vault: .vault
        }
    }
}
#endif
