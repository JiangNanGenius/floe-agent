// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeSecurity
import FloeModels

/// A decision here admits only a call to the native request handler. It
/// cannot authorize credential use. That requires a fresh user-bound input
/// matching the exact target, or a local foreground interaction.
struct LocalSettingsRouting: ApprovalPolicy, ApprovalReviewRouting {
    let base: any ApprovalPolicy
    var policyName: String { base.policyName }
    private func proposal(_ action: ProposedAction) -> Bool {
        guard case .local = action.toolCall.scope else { return false }
        return action.toolCall.toolName == LocalSettingsTool.name &&
            action.riskLabels == ["persistsPersonalData"]
    }
    func requiresModelReview(_ action: ProposedAction) -> Bool {
        if proposal(action) { return false }
        return (base as? any ApprovalReviewRouting)?.requiresModelReview(action) ?? true
    }
    func decide(_ action: ProposedAction) async throws -> ApprovalDecision {
        if proposal(action) { return .allow(scope: ApprovalScope(toolName: LocalSettingsTool.name, singleUse: true), expiresAt: nil) }
        return try await base.decide(action)
    }
}
#endif
