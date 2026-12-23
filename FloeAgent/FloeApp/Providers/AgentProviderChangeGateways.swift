// FloeApp — Production gateways for the provider & key change transactions.
//
// SPDX-License-Identifier: MPL-2.0
//
// Wires `AgentProviderChangeRunner` to the real services, reusing the exact
// storage semantics of the full provider editor:
//
//   * secrets  — `KeychainSecretStore` (same store, sync policy and scope as
//     `KeychainSecretGateway` in ProviderSaveGateways.swift), extended with
//     idempotent deletion and the in-memory-only snapshot used for rollback.
//   * bundle   — the existing `ConversationCenterProviderSaveGateway`
//     (ProviderSaveGateways.swift) unchanged, so the save ordering,
//     syncPending reporting and persisted readback are identical to the
//     editor's Save.
//   * verify   — subscription gateways and non-custom kinds reuse
//     `ProviderConnectionProbe.testConnection` (the existing connection
//     verification, including the paid-gateway minimal chat probe). Generic
//     custom OpenAI-compatible endpoints use a redirect-refusing `/models`
//     GET on an ephemeral session, so the entered key is never forwarded to
//     a redirected origin and a hung endpoint times out honestly.
//   * clearing — `ConversationCenter.saveProvider`, the same API the list's
//     enable toggle uses; deletion never touches run services, models or
//     third-party state.

#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import FloeCore
import FloeProviders
import FloeSync

/// Keychain-backed secret lifecycle for the change transactions.
struct AgentProviderChangeKeychainSecrets: AgentProviderChangeSecretsHandling {
    private let store: KeychainSecretStore

    init(store: KeychainSecretStore = KeychainSecretStore()) {
        self.store = store
    }

    func setSyncEnabled(_ enabled: Bool, for providerID: UUID) async throws {
        try await store.setSyncEnabled(enabled, for: providerID)
    }

    func storeSecret(_ secret: Data, scopeProviderID: UUID) async throws {
        try await store.storeSecret(secret, scope: .provider(scopeProviderID))
    }

    func deleteSecret(scopeProviderID: UUID) async throws {
        try await store.deleteSecret(scope: .provider(scopeProviderID))
    }

    /// In-memory snapshot for transaction rollback. The value is returned to
    /// the transaction layer only, never to the UI, logs or persistence.
    func snapshotSecret(scopeProviderID: UUID) async -> Data? {
        try? await store.readSecret(scope: .provider(scopeProviderID))
    }
}

/// ConversationCenter-backed credential clearing for key deletion: the
/// provider row keeps every field except `secretRef`, and the write goes
/// through the same local + sync path as an ordinary provider save.
@MainActor
final class AgentProviderChangeConversationClearing: AgentProviderChangeCredentialClearing {
    private weak var center: ConversationCenter?

    init(center: ConversationCenter) {
        self.center = center
    }

    nonisolated func persistedProvider(id: UUID) async -> ProviderProfile? {
        guard let center = await MainActor.run(body: { self.center }) else { return nil }
        return try? await center.environment.configurationStore.provider(id: id)
    }

    nonisolated func clearCredentialReference(_ provider: ProviderProfile) async throws {
        guard let center = await MainActor.run(body: { self.center }) else {
            throw FloeError.internalError("Conversation center unavailable")
        }
        // Same path as the list's enable toggle: local durable write + sync
        // propagation + reload. Run services and in-flight tasks are not
        // touched; models keep their rows.
        try await center.saveProvider(provider)
    }
}

/// One connection verifier for all change transactions. The entered key is
/// sent only to `profile.baseURL`; redirects to another origin are refused
/// for generic custom endpoints and never followed anywhere.
struct AgentProviderChangeConnectionVerifier: AgentProviderChangeConnectionVerifying {

    func verifyConnection(
        profile: ProviderProfile,
        apiKey: String,
        probeModelRemoteID: String?
    ) async throws {
        try await AgentProviderChangeHTTPEndpointProbe.verify(
            baseURL: profile.baseURL, apiKey: apiKey, kind: profile.kind)
    }
}

/// Redirect-refusing connectivity/auth probe for generic HTTPS
/// OpenAI-compatible endpoints. A single bounded `GET {base}/models` on an
/// ephemeral session: any 3xx is refused (the key must never follow a
/// redirect to an unreviewed origin), 401/403/429 map to the shared
/// `ProviderConnectionError` copy, and session timeouts surface as ordinary
/// network failures. A 2xx JSON document proves the endpoint really speaks
/// the listing contract, matching the shipped adapter's `testConnection`.
enum AgentProviderChangeHTTPEndpointProbe {
    private static let byteLimit = 256 * 1_024

    enum RedirectRefused: Error {
        /// HTTP status and the redirect target's origin (host only, so a
        /// signed query in a Location header can never leak into the UI).
        case status(Int, location: String?)
    }

    private final class RedirectRefuser: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Refusing the redirect delivers the 3xx response itself, which
            // `verify` maps to `RedirectRefused`.
            completionHandler(nil)
        }
    }

    static func verify(baseURL: URL, apiKey: String, kind: ProviderKind = .custom) async throws {
        guard baseURL.scheme?.lowercased() == "https", baseURL.host != nil,
              baseURL.user == nil, baseURL.password == nil, baseURL.query == nil,
              baseURL.fragment == nil, kind != .local else { throw FloeError.unauthorized }
        let delegate = RedirectRefuser()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let url = baseURL.appendingPathComponent("models")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch kind {
        case .anthropic:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .googleGemini:
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        default:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        // The change card deliberately sends no non-secret headers: add and
        // replace flows carry only the typed endpoint + key, so the probe does
        // too. Stored provider headers are preserved by saves but are not
        // part of this verification.

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await BoundedHTTP.data(
                for: request,
                session: session,
                maxBytes: byteLimit
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw error
        }

        guard let http = response as? HTTPURLResponse else {
            throw ProviderConnectionError.invalidResponse
        }
        if (300..<400).contains(http.statusCode) {
            let location = http.value(forHTTPHeaderField: "Location").flatMap(URL.init)
            let origin: String? = location.flatMap { url in
                guard let scheme = url.scheme, let host = url.host else { return nil }
                return "\(scheme)://\(host)"
            }
            throw RedirectRefused.status(http.statusCode, location: origin)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderConnectionError.httpStatus(http.statusCode)
        }
        // The OpenAI-compatible listing contract returns a JSON object; this
        // matches the shipped adapter probe (which only throws on transport
        // or parse failures, never on an empty model list).
        guard let object = try? JSONSerialization.jsonObject(with: data),
              object is [String: Any] else {
            throw ProviderConnectionError.invalidResponse
        }
    }
}

extension AgentProviderChangeHTTPEndpointProbe.RedirectRefused: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .status(let code, let location):
            if let location {
                return FloeL10n.isChinese
                    ? "端点返回重定向（HTTP \(code) → \(location)）。请直接输入最终的 HTTPS 地址；密钥不会被发送到重定向目标。"
                    : "The endpoint redirects (HTTP \(code) → \(location)). Enter the final HTTPS address; the key is never sent to the redirect target."
            }
            return FloeL10n.isChinese
                ? "端点返回重定向（HTTP \(code)）。请直接输入最终的 HTTPS 地址；密钥不会被发送到重定向目标。"
                : "The endpoint redirects (HTTP \(code)). Enter the final HTTPS address; the key is never sent to the redirect target."
        }
    }
}
#endif
