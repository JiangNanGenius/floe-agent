// SPDX-License-Identifier: MPL-2.0
#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import FloeCore
import FloeProviders

struct AgentProviderChangeView: View {

    @StateObject private var viewModel: AgentProviderChangeViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    private let finish: @MainActor (Bool) -> Void

    init(
        center: ConversationCenter,
        action: String,
        providerID: UUID?,
        providerName: String?,
        baseURL: String?,
        modelID: String?,
        initialSecret: String? = nil,
        isCurrent: @escaping @MainActor () -> Bool,
        finish: @escaping @MainActor (Bool) -> Void
    ) {
        self._viewModel = StateObject(wrappedValue: AgentProviderChangeViewModel(
            center: center,
            action: AgentProviderChangeAction(wireValue: action),
            providerID: providerID,
            providerName: providerName,
            baseURL: baseURL,
            modelID: modelID,
            initialSecret: initialSecret,
            isCurrent: isCurrent
        ))
        self.finish = finish
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(viewModel.targetTitle)
                    Text(viewModel.baseURLString).font(.footnote).foregroundStyle(.secondary)
                    if !viewModel.modelIDString.isEmpty { Text(viewModel.modelIDString) }
                }
                Section {
                    SecureField(FloeL10n.isChinese ? "输入密钥" : "Enter API key", text: $viewModel.apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                        .accessibilityIdentifier("providerChange.secret")
                        .disabled(viewModel.isBusy)
                    if case .failed = viewModel.status {
                        Text(FloeL10n.isChinese ? "无法保存，请检查服务地址、密钥和网络连接。" : "Couldn't save. Check the address, key and connection.")
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text(FloeL10n.isChinese ? "密钥只用于此服务，不会加入聊天。" : "The key is used only for this service and stays out of chat.")
                }
            }
            .navigationTitle(FloeL10n.isChinese ? "服务密钥" : "Service key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FloeL10n.isChinese ? "取消" : "Cancel") { viewModel.clearSensitiveInput(); finish(false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if viewModel.isBusy { ProgressView() }
                    else {
                        Button(FloeL10n.isChinese ? "保存" : "Save") {
                            Task {
                                await viewModel.submit()
                                if viewModel.status == .succeeded { finish(true) }
                            }
                        }
                        .disabled(viewModel.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .onDisappear { viewModel.clearSensitiveInput() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { viewModel.clearSensitiveInput(); finish(false) }
        }
    }

    @MainActor
    static func applyDirect(
        center: ConversationCenter,
        action: String,
        providerID: UUID?,
        providerName: String?,
        baseURL: String?,
        modelID: String?,
        secret: String,
        isCurrent: @escaping @MainActor () -> Bool
    ) async throws -> Bool {
        guard let parsed = AgentProviderChangeAction(wireValue: action) else {
            throw AgentProviderChangeError.rejected(
                "Unknown action")
        }
        guard parsed == .addProvider || parsed == .replaceKey else {
            throw AgentProviderChangeError.rejected(
                "Invalid action")
        }
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSecret.isEmpty else {
            throw AgentProviderChangeError.rejected("Missing credential")
        }
        let viewModel = AgentProviderChangeViewModel(
            center: center,
            action: parsed,
            providerID: providerID,
            providerName: providerName,
            baseURL: baseURL,
            modelID: modelID,
            initialSecret: trimmedSecret,
            isCurrent: isCurrent
        )
        let mode: AgentProviderChangeMode = parsed == .addProvider ? .addProvider : .replaceKey
        defer { viewModel.clearSensitiveInput() }
        try await viewModel.submitDirect(mode: mode)
        return true
    }

    @MainActor
    static func deleteDirect(
        center: ConversationCenter,
        providerID: UUID,
        isCurrent: @escaping @MainActor () -> Bool
    ) async throws -> Bool {
        let viewModel = AgentProviderChangeViewModel(
            center: center,
            action: .deleteKey,
            providerID: providerID,
            providerName: nil,
            baseURL: nil,
            modelID: nil,
            initialSecret: nil,
            isCurrent: isCurrent
        )
        return try await viewModel.performDeleteTransaction()
    }
}
#endif
