// FloeApp — Provider & key change card: action and form types.
//
// SPDX-License-Identifier: MPL-2.0
//
// Shared, UIKit-free types for `AgentProviderChangeView`:
//
//   * `AgentProviderChangeAction` — the three supported intents. The outer
//     layer passes the action as a plain `String` ("addProvider" /
//     "replaceKey" / "deleteKey"); parsing is deliberately strict so a
//     mistyped action fails closed instead of opening an empty card.
//   * `AgentProviderChangeFormIssue` + `AgentProviderChangeFormPreflight` —
//     pure, zero-side-effect form validation (HTTPS-only endpoints, no
//     embedded userinfo, no query/fragment, non-empty key/model/name). The
//     canonical FloeCore validation still runs afterwards on the frozen
//     save draft inside the transaction layer; this preflight only catches
//     card-level mistakes before anything is frozen or sent.

import Foundation

/// Intent of one provider/change card. Raw values are the wire strings the
/// outer layer passes to `AgentProviderChangeView.init(action:)`.
enum AgentProviderChangeAction: String, Sendable, CaseIterable {
    /// Add a brand-new HTTPS OpenAI-compatible provider plus one model.
    case addProvider
    /// Replace the stored API key of one existing provider (by UUID).
    case replaceKey
    /// Delete the stored API key of one existing provider (by UUID). The
    /// provider itself, its models and its service records stay untouched.
    case deleteKey

    init?(wireValue: String) {
        self.init(rawValue: wireValue.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// One editable field of the change card. Issues are bound to a field so the
/// view can mark the offending row without exposing the rejected raw value.
enum AgentProviderChangeField: String, Sendable, Hashable {
    case providerName
    case baseURL
    case apiKey
    case modelID
    case provider
}

/// One card-level preflight finding. `message` is already localized by the
/// caller; the raw input is never carried here.
struct AgentProviderChangeFormIssue: Sendable, Hashable {
    let field: AgentProviderChangeField
    let message: String
}

/// Pure form validation for the change card. Everything here is synchronous
/// and free of side effects: it runs before the transaction layer freezes a
/// `ProviderSaveDraft`, so a rejected form never reaches Keychain, the
/// network or SQLite.
enum AgentProviderChangeFormPreflight {

    /// Validates the add-provider form. HTTPS-only: this card deliberately
    /// does not offer the plain-HTTP acknowledgement flow of the full
    /// editor, so `http://` endpoints are rejected here with a clear reason
    /// instead of failing later in canonical validation.
    static func addProviderIssues(
        providerName: String,
        baseURL: String,
        apiKey: String,
        modelID: String,
        httpsOnlyMessage: String,
        nameRequiredMessage: String,
        endpointRequiredMessage: String,
        keyRequiredMessage: String,
        modelRequiredMessage: String
    ) -> [AgentProviderChangeFormIssue] {
        var issues: [AgentProviderChangeFormIssue] = []
        if providerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(AgentProviderChangeFormIssue(
                field: .providerName, message: nameRequiredMessage))
        }
        let endpoint = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: endpoint),
              let scheme = url.scheme?.lowercased(),
              !endpoint.isEmpty else {
            issues.append(AgentProviderChangeFormIssue(
                field: .baseURL, message: endpointRequiredMessage))
            return finish(issues: issues, apiKey: apiKey, modelID: modelID,
                          keyRequiredMessage: keyRequiredMessage,
                          modelRequiredMessage: modelRequiredMessage)
        }
        guard scheme == "https" else {
            issues.append(AgentProviderChangeFormIssue(
                field: .baseURL, message: httpsOnlyMessage))
            return finish(issues: issues, apiKey: apiKey, modelID: modelID,
                          keyRequiredMessage: keyRequiredMessage,
                          modelRequiredMessage: modelRequiredMessage)
        }
        guard url.host?.isEmpty == false else {
            issues.append(AgentProviderChangeFormIssue(
                field: .baseURL, message: endpointRequiredMessage))
            return finish(issues: issues, apiKey: apiKey, modelID: modelID,
                          keyRequiredMessage: keyRequiredMessage,
                          modelRequiredMessage: modelRequiredMessage)
        }
        // Credentials embedded in the URL would be silently dropped by the
        // wire layer; the key field is the only supported credential input.
        if url.user != nil || url.password != nil {
            issues.append(AgentProviderChangeFormIssue(
                field: .baseURL, message: endpointRequiredMessage))
        }
        // A query/fragment on the base URL would corrupt derived request
        // paths; ask for the clean API root instead.
        if url.query != nil || url.fragment != nil {
            issues.append(AgentProviderChangeFormIssue(
                field: .baseURL, message: endpointRequiredMessage))
        }
        return finish(issues: issues, apiKey: apiKey, modelID: modelID,
                      keyRequiredMessage: keyRequiredMessage,
                      modelRequiredMessage: modelRequiredMessage)
    }

    /// Validates the replace-key form: the new key is the only editable
    /// value; the endpoint/name are display-only and therefore not validated.
    static func replaceKeyIssues(
        apiKey: String,
        keyRequiredMessage: String
    ) -> [AgentProviderChangeFormIssue] {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? [AgentProviderChangeFormIssue(field: .apiKey, message: keyRequiredMessage)]
            : []
    }

    private static func finish(
        issues: [AgentProviderChangeFormIssue],
        apiKey: String,
        modelID: String,
        keyRequiredMessage: String,
        modelRequiredMessage: String
    ) -> [AgentProviderChangeFormIssue] {
        var issues = issues
        if apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(AgentProviderChangeFormIssue(
                field: .apiKey, message: keyRequiredMessage))
        }
        if modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(AgentProviderChangeFormIssue(
                field: .modelID, message: modelRequiredMessage))
        }
        return issues
    }
}
