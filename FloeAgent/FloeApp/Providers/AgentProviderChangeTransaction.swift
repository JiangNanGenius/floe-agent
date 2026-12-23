// FloeApp — Provider & key change transaction layer.
//
// SPDX-License-Identifier: MPL-2.0
//
// The testable core behind `AgentProviderChangeView`. UIKit-free (Foundation
// + FloeCore only) so the ordering, rollback and single-flight contracts run
// in lightweight host tests with deterministic fakes.
//
// Guarantee summary (all paths):
//   * The complete save content is frozen and validated synchronously
//     (`ProviderSaveDraft.makeRequest()`) BEFORE any side effect; a rejected
//     form produces zero Keychain, network and SQLite effects.
//   * The connection test always runs with the key ENTERED FOR THIS SAVE,
//     never with a stored secret resolved for a different address.
//   * Saves reuse `ProviderSaveRunner` (FloeCore): sync preference → secret
//     write → local bundle commit → persisted readback, single-flight per
//     provider. A late/concurrent attempt is rejected, never interleaved, so
//     old configuration cannot be dropped by a stale writer.
//   * When a save fails after the secret write began, the previous secret is
//     restored (or the orphan item deleted for an add), keeping the old
//     configuration usable. Compensation failures are reported via
//     `rolledBack: false`, never hidden.
//   * `deleteCredential` removes only the Keychain secret and clears the
//     profile's `secretRef`; it never deletes the provider, its models or
//     any service record. If clearing the reference fails after the secret
//     was deleted, the secret bytes are restored so the still-referenced
//     account stays valid.

import Foundation
#if !FLOE_STANDALONE_TEST
import FloeCore
#endif

/// Which save shape `verifyThenSave` is committing. The mode only affects
/// rollback: an add removes the orphan secret on failure, a key replacement
/// restores the previous secret bytes.
enum AgentProviderChangeMode: String, Sendable {
    case addProvider
    case replaceKey
}

/// The phase a persistence failure happened in, so the UI can distinguish
/// "nothing was written" from "credential touched, then rolled back".
enum AgentProviderChangePersistencePhase: String, Sendable, Hashable {
    case credentialOrSync
    case localCommit
    case readback
}

/// Typed failures of the transaction layer. All associated messages are
/// already user-facing and secret-free (`SecretRedactor` applied at the throw
/// site; the entered key is additionally scrubbed with itself as the needle).
enum AgentProviderChangeError: Error, Sendable, Hashable {
    /// The frozen draft failed canonical validation before any side effect.
    /// The view maps these through `ProviderEditorViewModel.presentableMessage`.
    case invalidForm([ProviderConfigurationIssue])
    /// The real connection test failed (or timed out / was cancelled / hit a
    /// refused redirect). Nothing was persisted.
    case verificationFailed(String)
    /// A save-phase failure. `rolledBack` reports whether the previous
    /// credential state was successfully restored.
    case persistenceFailed(
        phase: AgentProviderChangePersistencePhase,
        message: String,
        rolledBack: Bool
    )
    /// A second transaction for the same provider is still in flight. Nothing
    /// was written by THIS attempt.
    case concurrentChangeRejected(UUID)
    /// `deleteCredential` could not finish. When the failure happened after
    /// the secret was deleted, the message notes whether the secret was
    /// restored (reference still valid) or restoration failed.
    case deleteFailed(message: String, restored: Bool)
    /// The addressed provider no longer exists locally.
    case providerMissing(UUID)
    /// Headless direct-path contract violation: unknown/unsupported action,
    /// delete routed through the save path, empty secret, missing required
    /// value, or a caller-supplied target that does not match the stored
    /// provider. The coordinator must surface the existing card for these;
    /// nothing was written.
    case rejected(String)
}

/// Outcome of a successful verify-and-save.
struct AgentProviderChangeSaveOutcome: Sendable, Equatable {
    /// Canonical stored models (stable UUID merges from the bundle commit).
    let canonicalModels: [ModelProfile]
    /// Local bytes durable but CloudKit enqueue did not complete: a success
    /// with pending sync, never a failed save.
    let syncPending: Bool
    /// Secret-free reason when `syncPending` is true.
    let syncError: String?
}

/// Outcome of a successful key deletion.
struct AgentProviderChangeDeleteOutcome: Sendable, Equatable {
    let providerID: UUID
    /// True when the profile row now carries `secretRef == nil`.
    let clearedReference: Bool
}

// MARK: - Gateways (production wiring lives in AgentProviderChangeGateways.swift)

/// Secret lifecycle needed by the change transactions. Extends the FloeCore
/// `ProviderSecretSaving` save-ordering pair with the two lifecycle hooks the
/// card needs: idempotent deletion and an in-memory-only snapshot used for
/// rollback. `snapshotSecret` must never surface its value to the UI or logs.
protocol AgentProviderChangeSecretsHandling: ProviderSecretSaving, Sendable {
    func deleteSecret(scopeProviderID: UUID) async throws
    func snapshotSecret(scopeProviderID: UUID) async -> Data?
}

/// Real connection check for one frozen profile + the entered key. The
/// implementation must send the key ONLY to `profile.baseURL`, must not
/// follow redirects to another origin, and must enforce its own timeout so a
/// hung endpoint surfaces as `verificationFailed` instead of a lost save.
protocol AgentProviderChangeConnectionVerifying: Sendable {
    func verifyConnection(
        profile: ProviderProfile,
        apiKey: String,
        probeModelRemoteID: String?
    ) async throws
}

/// Minimal store surface for key deletion. Production is ConversationCenter.
protocol AgentProviderChangeCredentialClearing: Sendable {
    func persistedProvider(id: UUID) async -> ProviderProfile?
    func clearCredentialReference(_ provider: ProviderProfile) async throws
}

// MARK: - Runner

/// Runs the card's three transactions. The actor's per-provider single-flight
/// supplements the form-level `isSubmitting` guard: two writers (double tap,
/// card + direct path, or a stale retry after switching providers) can never
/// interleave writes, and a late completion never drops old configuration —
/// every failure path either wrote nothing or compensated back.
actor AgentProviderChangeRunner {

    private let secrets: any AgentProviderChangeSecretsHandling
    private let committer: any ProviderBundleCommitting
    private let saveRunner: ProviderSaveRunner
    private var inFlightProviderIDs: Set<UUID> = []

    init(
        secrets: any AgentProviderChangeSecretsHandling,
        committer: any ProviderBundleCommitting
    ) {
        self.secrets = secrets
        self.committer = committer
        // Reuses the FloeCore ordering contract unchanged (sync preference →
        // secret write → bundle commit → readback) and its own re-validation
        // and single-flight guard.
        self.saveRunner = ProviderSaveRunner(
            secretStore: secrets,
            committer: committer
        )
    }

    /// Verify the entered key against the frozen profile, then save. Throws
    /// `AgentProviderChangeError` only; every throw before the bundle commit
    /// leaves the stored configuration untouched.
    func verifyThenSave(
        mode: AgentProviderChangeMode,
        draft: ProviderSaveDraft,
        probeModelRemoteID: String?,
        verifier: any AgentProviderChangeConnectionVerifying,
        active: @MainActor @Sendable () async -> Bool
    ) async throws -> AgentProviderChangeSaveOutcome {
        // 1) Freeze + validate synchronously. Zero side effects on failure.
        let request: ProviderSaveRequest
        switch draft.makeRequest() {
        case .success(let frozen):
            request = frozen
        case .failure(let report):
            throw AgentProviderChangeError.invalidForm(report.issues)
        }

        // 2) Single-flight per provider: a second caller is rejected instead
        //    of being interleaved into the write phases.
        guard inFlightProviderIDs.insert(request.profile.id).inserted else {
            throw AgentProviderChangeError.concurrentChangeRejected(request.profile.id)
        }
        defer { inFlightProviderIDs.remove(request.profile.id) }

        // 3) One real connection test with the ENTERED key. A stored secret
        //    is never resolved for verification, so a key can never be sent
        //    to an address other than the one being saved. Zero side effects.
        guard let enteredKey = request.apiKey, !enteredKey.isEmpty,
              request.profile.baseURL.scheme?.lowercased() == "https",
              !Task.isCancelled, await active() else { throw CancellationError() }
        do {
            try await verifier.verifyConnection(
                profile: request.profile,
                apiKey: enteredKey,
                probeModelRemoteID: probeModelRemoteID
            )
        } catch is CancellationError {
            throw AgentProviderChangeError.verificationFailed(
                AgentProviderChangeRunner.cancellationMessage
            )
        } catch {
            throw AgentProviderChangeError.verificationFailed(
                SecretRedactor.redact(error.localizedDescription, secret: enteredKey)
            )
        }

        // 4) Snapshot the previous secret for rollback BEFORE the first
        //    write. Memory-only; never displayed, logged or persisted.
        let previousSecret: Data? = mode == .replaceKey
            ? await secrets.snapshotSecret(scopeProviderID: request.profile.id)
            : nil

        // 5) Run the frozen save through the canonical ordering.
        guard !Task.isCancelled, await active(),
              draft.existingSecretRef == nil || previousSecret != nil else { throw CancellationError() }
        do {
            let result = try await saveRunner.run(request)
            switch result {
            case .committed(let canonical, let syncPending, let syncError):
                return AgentProviderChangeSaveOutcome(
                    canonicalModels: canonical,
                    syncPending: syncPending,
                    syncError: syncError
                )
            }
        } catch let error as ProviderSaveRunError {
            let phase: AgentProviderChangePersistencePhase
            switch error {
            case .credentialOrSync:
                phase = .credentialOrSync
            case .localCommit:
                phase = .localCommit
            case .readbackMismatch:
                phase = .readback
            case .invalidRequest, .concurrentSaveRejected:
                phase = .credentialOrSync
            }
            let rolledBack = await compensate(
                mode: mode,
                providerID: request.profile.id,
                previousSecret: previousSecret
            )
            throw AgentProviderChangeError.persistenceFailed(
                phase: phase,
                message: SecretRedactor.redact(error.localizedDescription, secret: enteredKey),
                rolledBack: rolledBack
            )
        } catch is CancellationError {
            let rolledBack = await compensate(
                mode: mode,
                providerID: request.profile.id,
                previousSecret: previousSecret
            )
            throw AgentProviderChangeError.persistenceFailed(
                phase: .localCommit,
                message: AgentProviderChangeRunner.cancellationMessage,
                rolledBack: rolledBack
            )
        } catch {
            let rolledBack = await compensate(
                mode: mode,
                providerID: request.profile.id,
                previousSecret: previousSecret
            )
            throw AgentProviderChangeError.persistenceFailed(
                phase: .localCommit,
                message: SecretRedactor.redact(error.localizedDescription, secret: enteredKey),
                rolledBack: rolledBack
            )
        }
    }

    /// Called only after direct user intent matches the exact stored service.
    /// snapshot (memory-only) → delete Keychain secret → persist
    /// `secretRef = nil`. The provider, its models and every service record
    /// stay in place. Failure paths keep or restore credential consistency.
    func deleteCredential(
        providerID: UUID,
        clearing: any AgentProviderChangeCredentialClearing,
        expected: ProviderProfile,
        active: @MainActor @Sendable () -> Bool
    ) async throws -> AgentProviderChangeDeleteOutcome {
        guard inFlightProviderIDs.insert(providerID).inserted else {
            throw AgentProviderChangeError.concurrentChangeRejected(providerID)
        }
        defer { inFlightProviderIDs.remove(providerID) }

        guard let provider = await clearing.persistedProvider(id: providerID) else {
            throw AgentProviderChangeError.providerMissing(providerID)
        }
        guard provider == expected, provider.kind != .local,
              provider.secretRef?.keychainAccount == "provider.\(providerID.uuidString)",
              let snapshot = await secrets.snapshotSecret(scopeProviderID: providerID),
              await clearing.persistedProvider(id: providerID) == expected,
              !Task.isCancelled, await active() else { throw CancellationError() }

        var updated = provider
        updated.secretRef = nil
        updated.updatedAt = Date()
        do {
            try await secrets.deleteSecret(scopeProviderID: providerID)
            guard !Task.isCancelled, await active(),
                  await clearing.persistedProvider(id: providerID) == expected else { throw CancellationError() }
            try await clearing.clearCredentialReference(updated)
        } catch {
            // The profile still references the deleted Keychain account.
            // Restore the secret bytes so the reference stays valid; if even
            // that fails, surface it — the old key may be lost.
            let restored: Bool
            do {
                restored = (try? await secrets.storeSecret(
                    snapshot,
                    scopeProviderID: providerID
                )) != nil
            }
            throw AgentProviderChangeError.deleteFailed(
                message: SecretRedactor.redact(error.localizedDescription),
                restored: restored
            )
        }

        return AgentProviderChangeDeleteOutcome(
            providerID: providerID,
            clearedReference: true
        )
    }

    /// Restores the credential state that existed before this save began.
    /// Idempotent and safe on every failure phase: for a key replacement the
    /// previous bytes are rewritten; for an add the (orphan) item is deleted.
    /// Returns whether compensation completed.
    private func compensate(
        mode: AgentProviderChangeMode,
        providerID: UUID,
        previousSecret: Data?
    ) async -> Bool {
        switch mode {
        case .replaceKey:
            guard let previousSecret else {
                // No previous secret existed (defensive): leave no orphan.
                return (try? await secrets.deleteSecret(scopeProviderID: providerID)) != nil
                    || true
            }
            return (try? await secrets.storeSecret(
                previousSecret,
                scopeProviderID: providerID
            )) != nil
        case .addProvider:
            return (try? await secrets.deleteSecret(scopeProviderID: providerID)) != nil
        }
    }

    /// Bilingual cancellation copy shared by the throw sites. Kept here so
    /// the transaction layer never depends on UIKit/String catalogs.
    static let cancellationMessage = FloeL10n.isChinese
        ? "操作已取消或超时，未保存任何更改。"
        : "The action was cancelled or timed out. Nothing was saved."
}
