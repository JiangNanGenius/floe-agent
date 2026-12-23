// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeCore

@MainActor
struct LocalSettingsPresenter: ViewModifier {
    let center: ConversationCenter
    @ObservedObject var requests: LocalSettingsRequests
    let conversationID: UUID
    @EnvironmentObject private var router: AppRouter
    @Environment(\.scenePhase) private var phase
    @State private var surface = UUID()
    @State private var displayed: LocalSettingsRequests.Request?

    func body(content: Content) -> some View {
        content
            .onChange(of: requests.pending?.id, initial: true) { _, _ in update() }
            .onChange(of: router.selectedConversationID) { _, _ in update() }
            .onChange(of: conversationID) { _, _ in update() }
            .onChange(of: phase) { _, _ in update() }
            .onAppear { update() }
            .onDisappear { requests.present(surface, owner: nil); cancel() }
            .sheet(item: $displayed) { request in
                LocalSettingsCard(center: center, request: request,
                                  active: { current(request) },
                                  finish: { requests.finish(request, saved: $0) })
                    .id(request.id)
                    .onDisappear { requests.finish(request, saved: false) }
            }
    }

    private func current(_ request: LocalSettingsRequests.Request) -> Bool {
        phase == .active && request.conversationID == conversationID &&
            router.selectedConversationID == conversationID && requests.current(request)
    }
    private func update() {
        requests.present(surface, owner: phase == .active && router.selectedConversationID == conversationID ? conversationID : nil)
        if let displayed, !current(displayed) { cancel() }
        if let candidate = requests.pending, current(candidate) { displayed = candidate }
    }
    private func cancel() {
        if let displayed { requests.finish(displayed, saved: false) }
        displayed = nil
    }
}

@MainActor
private struct LocalSettingsCard: View {
    let center: ConversationCenter
    let request: LocalSettingsRequests.Request
    let active: @MainActor () -> Bool
    let finish: @MainActor (Bool) -> Void
    private var args: LocalSettingsTool.Arguments { request.args }

    var body: some View {
        Group {
            switch args.action {
            case .addProvider, .replaceKey:
                AgentProviderChangeView(center: center, action: args.action.rawValue,
                                        providerID: args.providerID, providerName: args.providerName,
                                        baseURL: args.baseURL, modelID: args.remoteModel,
                                        initialSecret: nil, isCurrent: active, finish: finish)
            case .setDefault, .setAuxiliary, .setPreference:
                AgentPreferenceChangeView(center: center, action: args.action.rawValue,
                                          modelID: args.modelID, setting: args.setting, enabled: args.enabled,
                                          isCurrent: active, finish: finish)
            case .summary, .deleteKey:
                Color.clear.onAppear { finish(false) }
            }
        }
        .privacySensitive()
    }
}
#endif
