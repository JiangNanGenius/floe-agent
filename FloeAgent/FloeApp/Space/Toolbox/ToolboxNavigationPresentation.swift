// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MapKit)
import SwiftUI
import MapKit
import FloeToolboxUtilities

private struct ToolboxNavigationPresentationKey: EnvironmentKey {
    static let defaultValue: ToolboxNavigationPresentation? = nil
}

private struct OpenToolboxNavigationKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
    var toolboxNavigationPresentation: ToolboxNavigationPresentation? {
        get { self[ToolboxNavigationPresentationKey.self] }
        set { self[ToolboxNavigationPresentationKey.self] = newValue }
    }

    var openToolboxNavigation: @MainActor () -> Void {
        get { self[OpenToolboxNavigationKey.self] }
        set { self[OpenToolboxNavigationKey.self] = newValue }
    }
}

@MainActor
final class ToolboxNavigationPresentation: ObservableObject {
    struct Replacement: Identifiable {
        let id = UUID()
        let draft: ToolboxTripDraft
        let modelID: UUID?
    }

    @Published private(set) var showing = false
    @Published var replacement: Replacement?
    @Published var routeUnavailable = false
    @Published var voiceUnavailable = false
    var voiceAction: ((UUID?, UUID?) -> Bool)?
    var conversationAction: ((UUID) -> Bool)?
    private var modelID: UUID?

    func open() { showing = true }

    func close() { showing = false }

    func open(_ draft: ToolboxTripDraft, modelID: UUID?, conversationID: UUID?, routeID: UUID? = nil) {
        guard draft.isValid, AppleCapabilityPreferences.isEnabled(.maps) else { return }
        let session = ToolboxNavigationSession.shared
        if session.active {
            if draft.baseRevision == nil, routeID == session.routeID { open(); return }
            guard draft.baseRevision != nil, routeID == nil || routeID == session.routeID else { routeUnavailable = true; return }
            guard let change = session.replacementDraft(draft) else { routeUnavailable = true; return }
            replacement = .init(draft: change, modelID: modelID)
        } else {
            guard draft.baseRevision == nil else { routeUnavailable = true; return }
            self.modelID = modelID
            session.prepare(draft, modelID: modelID, routeID: routeID ?? UUID(), conversationID: conversationID)
        }
        open()
    }

    func open(_ reference: ToolboxMapResult.Route, modelID: UUID?, conversationID: UUID?) async {
        guard let conversationID, AppleCapabilityPreferences.isEnabled(.maps) else { routeUnavailable = true; return }
        let archive = ToolboxRouteLibrary.archive
        do {
            if !reference.replacement, let route = try await archive.preferredRoute(reference.routeID, conversationID: conversationID) {
                open(route)
            } else if let proposal = try await archive.displayedProposal(reference.proposalID, conversationID: conversationID),
                      proposal.routeID == reference.routeID {
                open(proposal.draft, modelID: modelID, conversationID: conversationID, routeID: proposal.routeID)
            } else {
                routeUnavailable = true
            }
        } catch { routeUnavailable = true }
    }

    func open(_ saved: ToolboxSavedRoute) {
        let session = ToolboxNavigationSession.shared
        if session.active {
            if saved.routeID == session.routeID { open() }
            else { routeUnavailable = true }
        } else {
            modelID = nil
            session.prepare(saved.draft, routeID: saved.routeID, conversationID: saved.conversationID,
                            revision: saved.id, name: saved.name)
            open()
        }
    }

    func returnToConversation() {
        guard let id = ToolboxNavigationSession.shared.linkedConversationID, conversationAction?(id) == true else {
            routeUnavailable = true
            return
        }
        close()
    }

    func didReplace(_ value: Replacement) {
        modelID = value.modelID ?? modelID
        replacement = nil
    }

    func openVoice() {
        guard voiceAction?(ToolboxNavigationSession.shared.linkedConversationID, modelID) == true else { voiceUnavailable = true; return }
    }
}

/// Mount a navigation surface as an overlay, so an existing voice host and
/// the underlying split view retain their identities when covered by the map.
struct ToolboxNavigationSurface<Content: View>: View {
    @ObservedObject var presentation: ToolboxNavigationPresentation
    @ObservedObject var session: ToolboxNavigationSession
    @Environment(\.locale) private var locale
    let enabled: Bool
    @ViewBuilder let content: Content

    var body: some View {
        let showing = enabled && presentation.showing
        content
            .accessibilityHidden(showing)
            .allowsHitTesting(!showing)
            .safeAreaInset(edge: .top, spacing: 0) {
                if enabled && (session.active || session.resumeCheckpoint != nil) && !showing { banner }
            }
            .overlay {
                if showing {
                    NavigationStack { ToolboxRouteNavigationView(session: session) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.background)
                        .sheet(item: $presentation.replacement) { change in
                            ToolboxReplacementPreview(change: change, presentation: presentation, session: session)
                        }
                }
            }
            .alert(navigationText("无法打开这条路线", "Couldn't open this route", locale),
                   isPresented: Binding(get: { enabled && presentation.routeUnavailable },
                                        set: { if enabled { presentation.routeUnavailable = $0 } })) {
                Button(navigationText("好", "OK", locale), role: .cancel) {}
            } message: {
                Text(navigationText("可从原会话重新打开路线，或先结束正在使用的行程。", "Open the route from its conversation, or end the current trip first.", locale))
            }
            .alert(navigationText("语音聊天暂不可用", "Voice chat is unavailable", locale),
                   isPresented: Binding(get: { enabled && presentation.voiceUnavailable },
                                        set: { if enabled { presentation.voiceUnavailable = $0 } })) {
                Button(navigationText("好", "OK", locale), role: .cancel) {}
            } message: {
                Text(navigationText("请在聊天里选择一个可用模型。", "Choose an available model in chat.", locale))
            }
    }

    private var banner: some View {
        Button { presentation.open() } label: {
            HStack {
                Label(session.resumeCheckpoint?.draft.stops.last?.place.name ?? session.finalTitle, systemImage: "location.fill").lineLimit(1)
                Spacer(minLength: 8)
                Text(session.active ? navigationText("返回导航", "Return to navigation", locale)
                     : navigationText("继续行程", "Resume trip", locale))
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(.regularMaterial)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("toolbox.navigation.resume")
    }
}

struct ToolboxNavigationPresenter: ViewModifier {
    @StateObject private var presentation = ToolboxNavigationPresentation()
    @ObservedObject var voice: ContinuousVoicePresentation
    var windowID: String
    let openVoice: (UUID?, UUID?) -> Bool
    let openConversation: (UUID) -> Bool

    func body(content: Content) -> some View {
        ToolboxNavigationSurface(presentation: presentation, session: .shared,
                                 enabled: voice.request?.windowID != windowID) { content }
            .environment(\.toolboxNavigationPresentation, presentation)
            .environment(\.openToolboxNavigation, { presentation.open() })
            .onAppear {
                presentation.voiceAction = openVoice
                presentation.conversationAction = openConversation
            }
            .task { await ToolboxNavigationSession.shared.loadRecovery() }
    }
}

private struct ToolboxReplacementPreview: View {
    let change: ToolboxNavigationPresentation.Replacement
    @ObservedObject var presentation: ToolboxNavigationPresentation
    @ObservedObject var session: ToolboxNavigationSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var preview: [ToolboxNavigationRoute] = []
    @State private var failed = false
    @State private var busy = true
    @State private var applying = false
    @State private var task: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            List {
                ToolboxStopList(stops: change.draft.stops, origin: nil, completed: 0)
                if !preview.isEmpty {
                    ToolboxLegTotals(legs: preview.map { .init(distanceMeters: $0.distance, durationSeconds: $0.duration) })
                }
                if busy || applying { ProgressView(navigationText("正在规划路线…", "Calculating routes…", locale)) }
                if failed {
                    Text(navigationText("路线暂不可用，正在使用原路线。", "The proposed route is unavailable. Your original route continues.", locale))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(navigationText("路线变更", "Route change", locale))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(navigationText("取消", "Cancel", locale)) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(navigationText("替换当前路线", "Replace route", locale)) { apply() }
                        .disabled(applying || busy || failed || (change.draft.mode != .transit && preview.isEmpty))
                        .accessibilityIdentifier("toolbox.navigation.applyReplacement")
                }
            }
        }
        .task {
            do { preview = try await session.previewReplacement(change.draft) }
            catch { if !Task.isCancelled { failed = true } }
            busy = false
        }
        .onDisappear { task?.cancel() }
    }

    private func apply() {
        guard !applying else { return }
        applying = true
        task = Task {
            do {
                try await session.replaceRemaining(change.draft, preview: preview, modelID: change.modelID)
                presentation.didReplace(change)
            } catch { if !Task.isCancelled { failed = true } }
            applying = false
        }
    }
}
#endif
