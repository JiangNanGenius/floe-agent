// SPDX-License-Identifier: MPL-2.0
#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import FloeCore
import FloeProviders
import FloeSync
import FloeSyncCore

@MainActor
final class AgentProviderChangeViewModel: ObservableObject {

    /// Where the card currently is. `.busy` covers both the connection test
    /// and the save; the single primary action is disabled while busy so a
    /// double tap can never start a second transaction.
    enum Status: Equatable {
        case idle
        case busy
        case succeeded
        case failed(message: String)
    }

    /// What happened after a key deletion: exactly what was affected, what
    /// was repaired, and whether any usable model remains (the recovery
    /// panel builds on this).
    let center: ConversationCenter
    let isCurrent: @MainActor () -> Bool

    // MARK: Editable state (add / replace)

    @Published var providerName: String
    @Published var baseURLString: String
    @Published var modelIDString: String
    /// The key being entered. Prefilled exactly once from `initialSecret`
    /// (masked SecureField content); editable afterwards. Never seeded from
    /// a stored Keychain item.
    @Published var apiKey: String = ""

    // MARK: Published status

    @Published var status: Status = .idle
    var action: AgentProviderChangeAction?
    /// The provider addressed by replace/delete.
    private(set) var requestedProviderID: UUID?
    /// Raw caller-supplied endpoint string, kept only so the direct path can
    /// refuse a caller whose address does not match the stored provider
    /// (the display string may legitimately differ from this value for
    /// replace/delete, where stored truth wins).
    private let callerBaseURL: String?
    /// Stored provider for replace/delete targets, resolved at init.
    private(set) var storedProvider: ProviderProfile?

    private let runner: AgentProviderChangeRunner
    private let secrets: AgentProviderChangeSecretsHandling
    private let verifier: any AgentProviderChangeConnectionVerifying
    private let clearing: any AgentProviderChangeCredentialClearing

    init(
        center: ConversationCenter,
        action: AgentProviderChangeAction?,
        providerID: UUID?,
        providerName: String?,
        baseURL: String?,
        modelID: String?,
        initialSecret: String?,
        isCurrent: @escaping @MainActor () -> Bool,
        secrets: AgentProviderChangeSecretsHandling = AgentProviderChangeKeychainSecrets(),
        verifier: (any AgentProviderChangeConnectionVerifying)? = nil,
        clearing: (any AgentProviderChangeCredentialClearing)? = nil
    ) {
        self.center = center
        self.action = action
        self.requestedProviderID = providerID
        self.callerBaseURL = baseURL
        self.isCurrent = isCurrent
        self.secrets = secrets
        self.verifier = verifier ?? AgentProviderChangeConnectionVerifier()
        let resolvedClearing = clearing ?? AgentProviderChangeConversationClearing(center: center)
        self.clearing = resolvedClearing
        self.runner = AgentProviderChangeRunner(
            secrets: secrets,
            committer: ConversationCenterProviderSaveGateway(center: center)
        )

        let stored = providerID.flatMap { id in
            center.configuredProviders.first { $0.id == id }
        }
        self.storedProvider = stored

        switch action {
        case .addProvider:
            // Honest prefill from the outer layer; everything editable.
            self.providerName = providerName ?? ""
            self.baseURLString = baseURL ?? ""
            self.modelIDString = modelID ?? ""
        case .replaceKey, .deleteKey:
            // The real target is the stored provider; supplied strings are
            // display fallbacks only and never override stored truth.
            self.providerName = stored?.displayName ?? providerName ?? ""
            self.baseURLString = stored?.baseURL.absoluteString ?? baseURL ?? ""
            self.modelIDString = modelID ?? ""
        case nil:
            self.providerName = providerName ?? ""
            self.baseURLString = baseURL ?? ""
            self.modelIDString = modelID ?? ""
        }

        // One-shot masked prefill for the fresh key the user handed to the
        // outer layer this round. Never applied to deleteKey; never read
        // back from Keychain.
        if action == .addProvider || action == .replaceKey,
           let initialSecret, !initialSecret.isEmpty {
            apiKey = initialSecret
        }
    }

    // MARK: - Derived presentation

    var isBusy: Bool { status == .busy }

    /// Models affected by replace/delete (real target + impact listing).
    var affectedModels: [ModelProfile] {
        guard let id = requestedProviderID else { return [] }
        return center.configuredModelsByProvider[id] ?? []
    }

    var hasStoredKey: Bool { storedProvider?.secretRef != nil }

    var targetTitle: String {
        if let name = storedProvider?.displayName,
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        let fallback = providerName.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? AgentProviderChangeCopy.unnamedProvider : fallback
    }

    /// True while the address/name shown is the editable add flow.
    var isAddFlow: Bool { action == .addProvider }

    // MARK: - Sensitive input lifecycle

    /// Wipes the entered key. Called on cancel, view disappear and scene
    /// background so the sensitive value never outlives the card.
    func clearSensitiveInput() {
        apiKey = ""
    }

    // MARK: - Card actions

    /// The single primary action. For delete it raises the one explicit
    /// confirmation; the actual deletion runs from `confirmDelete()`.
    func submit() async {
        guard !isBusy, action == .replaceKey || action == .addProvider else { return }
        do {
            try await submitDirect(mode: isAddFlow ? .addProvider : .replaceKey)
        } catch {
            status = .failed(message: "")
        }
    }

    func performDeleteTransaction() async throws -> Bool {
        guard isCurrent(), !isBusy, action == .deleteKey, let providerID = requestedProviderID,
              let storedProvider, storedProvider.kind != .local else { throw CancellationError() }
        status = .busy
        defer { status = .idle }
        let outcome = try await runner.deleteCredential(providerID: providerID, clearing: clearing,
            expected: storedProvider, active: isCurrent)
        return outcome.clearedReference
    }

    func submitDirect(mode: AgentProviderChangeMode) async throws {
        guard !isBusy else {
            throw AgentProviderChangeError.concurrentChangeRejected(
                requestedProviderID ?? UUID()
            )
        }
        switch mode {
        case .addProvider:
            let issues = preflight(mode: .addProvider)
            guard issues.isEmpty else {
                throw AgentProviderChangeError.rejected(
                    issues.map(\.message).joined(separator: "\n")
                )
            }
        case .replaceKey:
            guard storedProvider != nil else {
                throw AgentProviderChangeError.providerMissing(
                    requestedProviderID ?? UUID()
                )
            }
            if let callerBase = callerBaseURL?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !callerBase.isEmpty,
               let stored = storedProvider,
               stored.baseURL.absoluteString != callerBase {
                // Never auto-write to a different target than the stored one.
                throw AgentProviderChangeError.rejected(
                    AgentProviderChangeCopy.targetMismatch(caller: callerBase)
                )
            }
            let issues = preflight(mode: .replaceKey)
            guard issues.isEmpty else {
                throw AgentProviderChangeError.rejected(
                    issues.map(\.message).joined(separator: "\n")
                )
            }
        }
        guard isCurrent(), !Task.isCancelled, let draft = makeDraft(mode: mode),
              !apiKey.isEmpty, apiKey.utf8.count <= 4096, apiKey.rangeOfCharacter(from: .controlCharacters) == nil,
              storedProvider?.kind != .local else { throw CancellationError() }
        status = .busy
        defer { if isBusy { status = .idle } }
        let owner = center
        let frozen = storedProvider
        let originalModels = requestedProviderID.flatMap { owner.configuredModelsByProvider[$0] }
        let active = isCurrent
        _ = try await runner.verifyThenSave(
            mode: mode, draft: draft, probeModelRemoteID: nil, verifier: verifier,
            active: {
                guard active(), !Task.isCancelled else { return false }
                guard let frozen else { return true }
                guard let actual = try? await owner.environment.configurationStore.provider(id: frozen.id),
                      actual == frozen, owner.configuredModelsByProvider[frozen.id] == originalModels else { return false }
                return active()
            })
        clearSensitiveInput()
        status = .succeeded
    }

    private func preflight(mode: AgentProviderChangeMode) -> [AgentProviderChangeFormIssue] {
        switch mode {
        case .addProvider:
            return AgentProviderChangeFormPreflight.addProviderIssues(
                providerName: providerName,
                baseURL: baseURLString,
                apiKey: apiKey,
                modelID: modelIDString,
                httpsOnlyMessage: AgentProviderChangeCopy.httpsOnly,
                nameRequiredMessage: AgentProviderChangeCopy.nameRequired,
                endpointRequiredMessage: AgentProviderChangeCopy.endpointRequired,
                keyRequiredMessage: AgentProviderChangeCopy.keyRequired,
                modelRequiredMessage: AgentProviderChangeCopy.modelRequired
            )
        case .replaceKey:
            guard storedProvider != nil else {
                return [AgentProviderChangeFormIssue(
                    field: .provider,
                    message: AgentProviderChangeCopy.providerNotFound
                )]
            }
            return AgentProviderChangeFormPreflight.replaceKeyIssues(
                apiKey: apiKey,
                keyRequiredMessage: AgentProviderChangeCopy.keyRequired
            )
        }
    }

    // MARK: - Draft construction (frozen synchronously)

    private func makeDraft(mode: AgentProviderChangeMode) -> ProviderSaveDraft? {
        switch mode {
        case .addProvider:
            let providerID = UUID()
            let trimmedName = providerName.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedEndpoint = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedModel = modelIDString.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = ModelProfile(
                providerID: providerID,
                remoteModelID: trimmedModel,
                displayName: trimmedModel,
                limits: ModelLimits(contextTokens: 128_000, maxOutputTokens: 0),
                capabilities: ModelCapabilities.defaultTextModel(for: .openAIChatCompletions),
                useSurfaces: [.chatAgent, .approval]
            )
            return ProviderSaveDraft(
                providerID: providerID,
                kind: .custom,
                wireProtocol: .openAIChatCompletions,
                baseURLString: trimmedEndpoint,
                displayName: trimmedName,
                presetID: nil,
                existingSecretRef: nil,
                nonSecretHeaders: [:],
                isEnabled: true,
                allowsPlainHTTP: false,
                toolNameCompatibility: false,
                syncEnabled: false,
                enteredAPIKey: apiKey,
                selectedModels: [model],
                managedCapabilities: ProviderServiceRole.conversation.managedCapabilities,
                serviceRoleIsConversation: true,
                defaultModelID: nil,
                existingCreatedAt: nil,
                existingSyncRevision: 0
            )
        case .replaceKey:
            guard let stored = storedProvider,
                  let providerID = requestedProviderID else { return nil }
            let models = center.configuredModelsByProvider[providerID] ?? []
            var managed = ModelCapabilities()
            if models.contains(where: \.supportsChatAgentSurface) {
                managed.formUnion(ProviderServiceRole.conversation.managedCapabilities)
            }
            if models.contains(where: \.supportsImageGenerationSurface) {
                managed.formUnion(ProviderServiceRole.image.managedCapabilities)
            }
            if models.contains(where: \.supportsVideoGenerationSurface) {
                managed.formUnion(ProviderServiceRole.video.managedCapabilities)
            }
            if managed.isEmpty { managed = ProviderServiceRole.conversation.managedCapabilities }
            let storedDefault = center.modelPreferences.defaultAgentModelID
            let defaultID = models.contains(where: { $0.id == storedDefault })
                ? storedDefault
                : nil
            return ProviderSaveDraft(
                providerID: providerID,
                kind: stored.kind,
                wireProtocol: stored.wireProtocol,
                baseURLString: stored.baseURL.absoluteString,
                displayName: stored.displayName ?? "",
                presetID: stored.presetID,
                existingSecretRef: stored.secretRef,
                nonSecretHeaders: stored.nonSecretHeaders,
                isEnabled: stored.isEnabled,
                allowsPlainHTTP: stored.allowsPlainHTTP,
                toolNameCompatibility: stored.toolNameCompatibility,
                syncEnabled: stored.secretRef?.synchronizable ?? false,
                enteredAPIKey: apiKey,
                selectedModels: models,
                managedCapabilities: managed,
                serviceRoleIsConversation: models.contains(where: \.supportsChatAgentSurface),
                defaultModelID: defaultID,
                existingCreatedAt: stored.createdAt,
                existingSyncRevision: stored.syncRevision,
                existingBaseURL: stored.baseURL,
                existingKind: stored.kind,
                region: stored.region
            )
        }
    }

}

private enum AgentProviderChangeCopy {
    static let unnamedProvider = "Provider"
    static let httpsOnly = "HTTPS required"
    static let nameRequired = "Provider name required"
    static let endpointRequired = "Base URL required"
    static let keyRequired = "Credential required"
    static let modelRequired = "Model required"
    static let providerNotFound = "Provider unavailable"
    static func targetMismatch(caller: String) -> String { "Destination changed" }
}
#endif
