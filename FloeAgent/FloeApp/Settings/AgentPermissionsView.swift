// FloeApp — Agent & permissions settings section.
//
// SPDX-License-Identifier: MPL-2.0
//
// See docs/ARCHITECTURE_SETTINGS.md §5 row 4: default approval mode
// (honest fail-closed note), full-control explanation, saved grant
// management (list + revoke) and the catastrophic-gate status. The gate
// state is shown read-only; nothing here weakens it.

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import LocalAuthentication
import FloeCore
import FloePersistence

struct AgentPermissionsView: View {
    @ObservedObject var center: SettingsCenter
    @ObservedObject private var conversationCenter: ConversationCenter
    @State private var isConfirmingFullAccess = false
    @State private var authenticationError: String?
    @State private var approvalSaveError: String?

    init(center: SettingsCenter) {
        self.center = center
        self.conversationCenter = center.environment.conversationCenter
    }

    var body: some View {
        Form {
            Section {
                Picker("settings.permissions.default_mode", selection: Binding(
                    get: { center.defaultAgentMode },
                    set: { newValue in
                        if newValue == .fullControl {
                            isConfirmingFullAccess = true
                        } else {
                            Task { await center.setDefaultAgentMode(newValue) }
                        }
                    }
                )) {
                    Text("settings.agent_permissions_view.ask").tag(AgentMode.human)
                    Text("settings.agent_permissions_view.auto_approve").tag(AgentMode.approvalModel)
                    Text("settings.agent_permissions_view.full_access").tag(AgentMode.fullControl)
                }
                .frame(minHeight: FloeTheme.minimumTarget)
                .pickerStyle(.segmented)
            } header: {
                Text("settings.section.permissions")
            } footer: {
                Text("settings.general.agent_mode.footer")
            }

            Section {
                Picker("settings.agent_permissions_view.approval_model", selection: approvalModelBinding) {
                    Text("settings.agent_permissions_view.not_configured_asks_on_medium_risk").tag(UUID?.none)
                    ForEach(conversationCenter.approvalModels) { model in
                        Text(model.displayName).tag(UUID?.some(model.id))
                    }
                }
                .accessibilityIdentifier("settings.approvalModel")
                Toggle("settings.approval.thinking", isOn: Binding(
                    get: { center.approvalModelThinkingEnabled },
                    set: { center.setApprovalModelThinkingEnabled($0) }
                ))
                .accessibilityIdentifier("settings.approvalThinking")
                if let approvalSaveError {
                    Text(approvalSaveError).font(.footnote).foregroundStyle(FloeTheme.destructive)
                }
            } header: {
                Text("settings.agent_permissions_view.auto_approval_model")
            } footer: {
                Text("settings.approval.thinking.footer")
            }

            Section {
                Label("settings.permissions.full_control.info", systemImage: "info.circle")
                    .font(FloeTheme.Typography.metadata)
                    .foregroundStyle(.secondary)
            } header: {
                Text("settings.permissions.full_control")
            }

            if let authenticationError {
                Section { Text(authenticationError).foregroundStyle(FloeTheme.destructive) }
            }

            Section {
                if center.gateIsFailClosed {
                    Label("settings.permissions.gate.fail_closed", systemImage: "shield.slash")
                        .foregroundStyle(FloeTheme.destructive)
                } else {
                    Label("settings.permissions.gate.armed", systemImage: "shield.checkered")
                        .foregroundStyle(FloeTheme.success)
                }
            } header: {
                Text("settings.permissions.gate")
            } footer: {
                Text("settings.permissions.gate.footer")
            }

            Section {
                if center.savedGrants.isEmpty && center.memoryGrants.isEmpty {
                    Text("settings.permissions.grants.empty")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(center.savedGrants) { grant in
                        grantRow(
                            title: grant.toolName,
                            scope: describe(workspaceID: grant.workspaceID, hostID: grant.hostID, paths: grant.paths),
                            detail: grant.policyName.hasPrefix("ios.task.") ? String(localized: "approval.scope.task") :
                                (grant.policyName == "ios.project" ? String(localized: "approval.scope.project") : grant.policyName),
                            date: grant.decidedAt,
                            id: grant.id
                        )
                    }
                    ForEach(center.memoryGrants) { grant in
                        grantRow(
                            title: grant.scope.toolName,
                            scope: describe(hostID: grant.scope.hostID, paths: grant.scope.paths),
                            detail: String(localized: "settings.permissions.grants.session"),
                            date: grant.decidedAt,
                            id: grant.id
                        )
                    }
                }
            } header: {
                Text("settings.permissions.grants")
            } footer: {
                Text("settings.permissions.grants.footer")
            }
        }
        .navigationTitle(FloeL10n.l("settings.section.permissions"))
        .task { await center.load() }
        .alert("settings.agent_permissions_view.set_full_access_as_the_default", isPresented: $isConfirmingFullAccess) {
            Button("workspace.workspace_canvas_view.cancel", role: .cancel) {}
            Button("settings.agent_permissions_view.continue_and_verify_identity", role: .destructive) {
                Task { await authenticateFullAccess() }
            }
        } message: {
            Text("settings.agent_permissions_view.this_setting_affects_only_tasks_created")
        }
    }

    private func authenticateFullAccess() async {
        do {
            guard try await DeviceOwnerAuthenticator.authenticate(
                reason: FloeL10n.l("settings.agent_permissions_view.confirm_full_access_as_the_default")
            ) else { return }
            await center.setDefaultAgentMode(.fullControl)
            authenticationError = nil
        } catch {
            authenticationError = error.localizedDescription
        }
    }

    private var approvalModelBinding: Binding<UUID?> {
        Binding(
            get: { conversationCenter.modelPreferences.approvalModelID },
            set: { value in
                Task {
                    var preferences = conversationCenter.modelPreferences
                    preferences.approvalModelID = value
                    do {
                        try await conversationCenter.saveModelPreferences(preferences)
                        approvalSaveError = nil
                    } catch {
                        approvalSaveError = FloeL10n.l("settings.agent_permissions_view.the_approval_model_setting_was_not", error.localizedDescription)
                    }
                }
            }
        )
    }

    private func grantRow(
        title: String,
        scope: String,
        detail: String,
        date: Date,
        id: UUID
    ) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(FloeTheme.Typography.body)
                Text(scope)
                    .font(FloeTheme.Typography.metadata)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Text(detail)
                    Text("·")
                    Text(date, style: .relative)
                }
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button(role: .destructive) {
                Task { await center.revokeGrant(id: id) }
            } label: {
                Text("settings.permissions.grants.revoke")
            }
            .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
        }
        .frame(minHeight: FloeTheme.minimumTarget)
    }

    private func describe(workspaceID: UUID? = nil, hostID: UUID?, paths: [String]) -> String {
        var parts: [String] = []
        if let workspaceID {
            parts.append(String(localized: "settings.permissions.scope.project") + " " + workspaceID.uuidString.prefix(8))
        }
        if let hostID {
            parts.append(String(localized: "settings.permissions.scope.host") + " " + hostID.uuidString.prefix(8))
        }
        if !paths.isEmpty {
            parts.append(paths.joined(separator: ", "))
        }
        return parts.isEmpty ? String(localized: "settings.permissions.scope.global") : parts.joined(separator: " · ")
    }
}
#endif
