// SPDX-License-Identifier: MPL-2.0
import AppKit
import SwiftUI
import FloeCore
import FloeModels
import FloeTools
import FloeAgentRuntime
import FloeMacSelfCore
import FloePersistence

@MainActor
final class MacTemporaryChatModel: ObservableObject {
    typealias Writer = @MainActor (ConversationPromoter.Snapshot, [ConversationPromoter.ModelConfiguration],
                                   @escaping @Sendable () throws -> Void) async throws -> Void
    @Published private(set) var session: FloeMacTemporaryConversation?
    @Published var draft = ""
    @Published private(set) var messages: [PersistedMessage] = []
    @Published private(set) var answer = ""
    @Published private(set) var sending = false
    @Published private(set) var keeping = false
    @Published private(set) var approval: ApprovalRequestSnapshot?
    @Published private(set) var notice: String?
    private var sendTask: Task<Void, Never>?
    private var keepTask: Task<Void, Never>?

    /// Non-whitespace composer text not yet sent. It lives only in RAM until
    /// the user explicitly sends or keeps the chat; leaving the temporary
    /// surface must never flush it into the ordinary on-disk draft store.
    var hasUnsentDraft: Bool {
        MacComposerTextInput.hasText(draft)
    }

    func begin() {
        discard()
        session = FloeMacTemporaryConversation()
    }

    func discard() {
        let previous = session
        previous?.invalidate()
        session = nil
        sendTask?.cancel()
        keepTask?.cancel()
        sendTask = nil
        keepTask = nil
        draft = ""
        messages = []
        answer = ""
        sending = false
        keeping = false
        approval = nil
        notice = nil
        if let previous { Task { await previous.discard() } }
    }

    func send(provider: FloeMacSelfProviderBinding, search: MacSearchAccess? = nil) {
        let text = draft
        guard let origin = session, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sending, !keeping else { return }
        let priorCount = messages.count
        sending = true
        draft = ""
        notice = nil
        answer = ""
        sendTask = Task {
            do {
                let fetch = MacPublicWebFetch()
                var tools = [AnyAgentTool(descriptor: MacPublicWebFetch.descriptor, run: fetch.run)]
                if let search, search.isConfigured {
                    let web = MacSearchTool(access: search)
                    tools.append(AnyAgentTool(descriptor: MacSearchTool.descriptor, run: web.run))
                }
                try await origin.send(text, provider: provider, publicWeb: tools,
                    onPrepared: { [weak self] in await self?.refresh(from: origin) },
                    onEvent: { [weak self] event in await self?.receive(event, from: origin) })
            } catch {
                guard session === origin else { return }
                notice = MacPermissionsText.t("消息未能完成，请重试或检查模型设置。", "The message could not finish. Try again or check the model settings.")
                if draft.isEmpty, await origin.messages().count == priorCount, session === origin { draft = text }
            }
            await refresh(from: origin)
            guard session === origin else { return }
            answer = ""
            sending = false
            approval = nil
            sendTask = nil
        }
    }

    private func refresh(from origin: FloeMacTemporaryConversation) async {
        let stored = await origin.messages()
        if session === origin { messages = stored }
    }

    private func receive(_ event: HarnessEvent, from origin: FloeMacTemporaryConversation) {
        guard session === origin else { return }
        switch event {
        case .answerDelta(let delta): answer += delta.text
        case .approvalRequested(let request): approval = request
        case .approvalResolved(let id):
            if approval?.toolCall.id == id { approval = nil }
        case .terminal(.failed(let error, _)): notice = SecretRedactor.redact(error)
        default: break
        }
    }

    func resolve(_ request: ApprovalRequestSnapshot, allow: Bool) {
        guard let origin = session, approval?.id == request.id else { return }
        Task {
            if await origin.resolve(request, allow: allow), session === origin, approval?.id == request.id { approval = nil }
        }
    }

    func stop() {
        if let origin = session { Task { await origin.stop() } }
    }

    func keep(using save: @escaping Writer, didKeep: @escaping @MainActor (UUID) -> Void) {
        guard let origin = session, !keeping, !messages.isEmpty else { return }
        keeping = true
        let currentSend = sendTask
        keepTask = Task {
            // Let in-flight provider or approved reads settle in RAM. A route
            // change invalidates immediately even while this task is waiting.
            await currentSend?.value
            guard session === origin, !Task.isCancelled else { return }
            do {
                try await origin.keep { snapshot, profiles, fence in
                    try await save(snapshot, profiles, fence)
                }
                guard session === origin, !Task.isCancelled else { return }
                didKeep(origin.id)
                if session === origin { discard() }
            } catch {
                guard session === origin else { return }
                keeping = false
                keepTask = nil
                notice = MacPermissionsText.t("保存失败。临时聊天仍在这里，可以再次保存。", "Could not save. Your temporary chat is still here. Try saving again.")
            }
        }
    }
}

// The action can arrive after AppKit has already committed the marked range.
// Only the very same native event is suppressed. Never arm a future send.
enum MacTemporarySubmit {
    static func permitsPress(marked: Bool, event: AnyObject, endingEvent: AnyObject?, repeated: Bool) -> Bool {
        !marked && event !== endingEvent && !repeated
    }

    static func permitsAction(origin: UUID?, current: UUID?, marked: Bool,
                              visible: String, draft: String, sending: Bool, keeping: Bool) -> Bool {
        origin != nil && origin == current && !marked && !sending && !keeping &&
            visible.utf8.elementsEqual(draft.utf8)
    }
}

@MainActor
final class MacTemporaryInputGuard {
    weak var editor: NSTextView? {
        didSet { if editor !== oldValue { endingEvent = nil } }
    }
    private weak var endingEvent: NSEvent?

    func noteComposition(in view: NSTextView) {
        guard editor === view, view.hasMarkedText(), let event = NSApp.currentEvent,
              event.type == .leftMouseDown || event.type == .keyDown else { return }
        endingEvent = event
    }

    func suppressesCommandReturn(_ event: NSEvent) -> Bool {
        event.type == .keyDown && (event.keyCode == 36 || event.keyCode == 76) &&
            event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command &&
            !permitsPress(event)
    }

    func permitsPress(_ event: NSEvent) -> Bool {
        guard let editor, let window = editor.window, event.window === window else { return false }
        return MacTemporarySubmit.permitsPress(marked: editor.hasMarkedText(),
                                              event: event, endingEvent: endingEvent,
                                              repeated: event.type == .keyDown && event.isARepeat)
    }
}

private struct MacTemporarySendButton: NSViewRepresentable {
    let input: MacTemporaryInputGuard
    let send: () -> Void
    @Environment(\.isEnabled) private var enabled

    final class SendButton: NSButton {
        weak var input: MacTemporaryInputGuard?
        var send: (() -> Void)?

        override func mouseDown(with event: NSEvent) {
            guard isEnabled, input?.permitsPress(event) == true else { return }
            // Native button tracking decides whether a drag/release is a click.
            super.mouseDown(with: event)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if input?.suppressesCommandReturn(event) == true { return true }
            return super.performKeyEquivalent(with: event)
        }

        // Also used for accessibility activation, without a synthetic mouse click.
        @objc func activateSend(_ sender: NSButton) {
            guard isEnabled, window != nil, input?.editor?.window === window else { return }
            send?()
        }
    }

    func makeNSView(context: Context) -> SendButton {
        let button = SendButton(frame: .zero)
        button.bezelStyle = .rounded
        button.title = String(localized: "host.chat.send")
        button.keyEquivalent = "\r"
        button.keyEquivalentModifierMask = .command
        button.target = button
        button.action = #selector(SendButton.activateSend(_:))
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: SendButton, context: Context) {
        button.input = input
        button.send = send
        button.isEnabled = enabled
    }

    static func dismantleNSView(_ button: SendButton, coordinator: ()) {
        button.send = nil
        button.input = nil
        button.target = nil
    }
}

struct MacTemporaryChatView: View {
    @State private var input = MacTemporaryInputGuard()
    @Environment(\.floeHolidayTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: MacTemporaryChatModel
    let provider: HostAgentProvider?
    var search: MacSearchAccess? = nil
    let save: MacTemporaryChatModel.Writer
    let didKeep: @MainActor (UUID) -> Void
    /// Explicit End (iPad `chat.temporary.end` parity). The host routes this
    /// through the same unsent-draft gate as sidebar / New Task navigation.
    var onExit: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(MacPermissionsText.t("离开后清除。保留后可在任务列表中继续。", "Cleared when you leave. Keep it to continue from your task list."))
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(MacPermissionsText.t("保留为会话", "Keep as Saved Chat")) {
                    model.keep(using: save, didKeep: didKeep)
                }
                .disabled(model.messages.isEmpty || model.keeping)
                .accessibilityIdentifier("mac.temporary.keep")
                Button(MacPermissionsText.t("结束", "End"), role: .destructive, action: onExit)
                    .accessibilityIdentifier("mac.temporary.end")
            }
            Divider()
            ThreadTranscriptViewport(ready: model.session != nil, searchIsActive: false, jump: nil,
                updates: ThreadTranscriptUpdates(textBytes: model.answer.utf8.count, reasoningBytes: 0,
                    eventCount: 0, messageCount: model.messages.count, isRunning: model.sending),
                firstRowID: nil, hasEarlierMessages: false, loadingEarlierMessages: false, loadEarlier: { false }) { _ in
                ForEach(model.messages.filter { ["user", "assistant"].contains($0.role) }) { message in
                    Group {
                        if message.role == "user" {
                            UserMessageBubble(text: CredentialMessagePart.clipboardText(message.content)
                                ?? String(localized: "chat.user_message_bubble.secure_credentials"))
                        } else {
                            MarkdownRendererView(source: message.content)
                        }
                    }
                    .textSelection(.enabled)
                }
                if !model.answer.isEmpty { MarkdownRendererView(source: model.answer, isStreaming: true).textSelection(.enabled) }
            }
            if let approval = model.approval {
                let fields = (try? JSONSerialization.jsonObject(with: approval.toolCall.argumentsJSON)) as? [String: Any]
                let isSearch = approval.toolCall.toolName == MacSearchTool.name
                let target = isSearch ? fields?["query"] as? String : (fields?["url"] as? String).flatMap(URL.init(string:))?.host
                HStack {
                    Text(isSearch ? MacPermissionsText.t("搜索网页", "Search the web") : MacPermissionsText.t("读取公开网页", "Read public webpage"))
                    if let target { Text(verbatim: SecretRedactor.redact(target)).lineLimit(3).textSelection(.enabled) }
                    Spacer()
                    Button(MacPermissionsText.t("拒绝", "Decline")) { model.resolve(approval, allow: false) }
                    Button(MacPermissionsText.t("允许一次", "Allow Once")) { model.resolve(approval, allow: true) }
                }
            }
            if let notice = model.notice { Text(verbatim: notice).font(.callout).foregroundStyle(.secondary) }
            if provider == nil {
                Text(MacPermissionsText.t("请先在模型供应商设置中选择对话模型。", "Choose a chat model in model provider settings.")).foregroundStyle(.secondary)
            } else if let provider {
                Text(verbatim: provider.model.displayName).font(.caption).foregroundStyle(.secondary)
            }
            let origin = model.session?.id
            HStack(alignment: .bottom) {
                MacComposerTextInput(text: Binding(
                    get: { model.session?.id == origin ? model.draft : "" },
                    set: { if origin != nil, model.session?.id == origin { model.draft = $0 } }),
                    placeholder: String(localized: "host.chat.prompt"), isEditable: !model.keeping,
                    submit: { submit(for: origin) }, temporaryInput: input)
                    .overlay {
                        let border = RoundedRectangle(cornerRadius: 5)
                        if let theme {
                            border.strokeBorder(theme.accent(colorScheme).opacity(0.20)).allowsHitTesting(false)
                        } else {
                            border.strokeBorder(.quaternary)
                        }
                    }
                if model.sending {
                    Button("host.chat.stop", action: model.stop)
                } else {
                    MacTemporarySendButton(input: input, send: { submit(for: origin) })
                        .disabled(provider == nil || model.keeping || !MacComposerTextInput.hasText(model.draft))
                }
            }
            .id(origin)
            if model.keeping { ProgressView(MacPermissionsText.t("正在保留会话…", "Saving chat…")).controlSize(.small) }
        }
        .padding().frame(maxWidth: 800).frame(maxWidth: .infinity)
        .accessibilityIdentifier("mac.temporary.chat")
    }

    private func submit(for origin: UUID?) {
        guard let provider, let editor = input.editor, editor.window != nil, editor.isEditable,
              MacTemporarySubmit.permitsAction(origin: origin, current: model.session?.id,
                  marked: editor.hasMarkedText(), visible: editor.string, draft: model.draft,
                  sending: model.sending, keeping: model.keeping) else { return }
        model.send(provider: provider.binding(), search: search)
    }
}

#if FLOE_MAC_HOST_SMOKE
import FloeProviders

extension MacTemporaryChatModel {
    /// Isolated Agent smoke only. A fresh provider and model have never had
    /// an ordinary launch: Keep must repair their foreign keys atomically.
    static func verify(in workspace: HostAgentWorkspace) async -> Bool {
        guard workspace.isReady, let config = try? HostAgentProvider(displayName: "Temporary Fixture",
            endpoint: "https://fixture.invalid/v1", protocolKind: .openAIChatCompletions, modelID: "temporary-fixture", apiKey: "")
        else { return false }
        let binding = FloeMacSelfProviderBinding(provider: config.profile, model: config.model, adapter: FixtureProvider(), credentials: .init())
        let model = MacTemporaryChatModel()
        model.begin()
        guard let first = model.session else { return false }
        model.draft = "temporary message"
        model.send(provider: binding)
        await model.sendTask?.value
        guard model.messages.map(\.content) == ["temporary message", "temporary reply"],
              !workspace.conversations.contains(where: { $0.id == first.id }),
              (try? await workspace.transcript(conversationID: first.id))?.isEmpty != false else { return false }

        // Deliberately throw on the last in-transaction check. The whole
        // write must roll back and the same RAM conversation can be retried.
        let cancelAtCommit = FixtureCommitFailure()
        var navigated: UUID?
        model.keep(using: { snapshot, profiles, check in
            try await workspace.keepTemporaryConversation(snapshot, configuration: profiles, checkCancellation: {
                try check()
                try cancelAtCommit.check()
            })
        }, didKeep: { navigated = $0 })
        await model.keepTask?.value
        guard navigated == nil, model.session === first, !model.keeping,
              (try? await workspace.transcript(conversationID: first.id))?.isEmpty != false else { return false }
        model.keep(using: workspace.keepTemporaryConversation, didKeep: { navigated = $0 })
        await model.keepTask?.value
        guard navigated == first.id, let saved = workspace.conversations.first(where: { $0.id == first.id }),
              saved.purpose == .ordinary,
              (try? await workspace.transcript(conversationID: first.id))?.map(\.content) == ["temporary message", "temporary reply"]
        else { return false }
        guard await workspace.changeConversationMetadata(id: first.id, change: .delete) else { return false }

        model.begin()
        guard let discarded = model.session else { return false }
        model.draft = "leave before saving"
        model.send(provider: binding)
        await model.sendTask?.value
        guard !model.messages.isEmpty else { return false }
        var entered = false
        let proceed = AsyncStream<Void>.makeStream()
        model.keep(using: { snapshot, profiles, check in
            entered = true
            for await _ in proceed.stream { break }
            try await workspace.keepTemporaryConversation(snapshot, configuration: profiles, checkCancellation: check)
        }, didKeep: { _ in navigated = discarded.id })
        let operation = model.keepTask
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !entered, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        guard entered else {
            proceed.continuation.finish()
            model.discard()
            return false
        }
        model.begin()
        proceed.continuation.finish()
        await operation?.value
        guard model.session?.id != discarded.id, model.messages.isEmpty, model.draft.isEmpty,
              navigated != discarded.id, (try? await workspace.transcript(conversationID: discarded.id))?.isEmpty != false
        else { return false }
        model.discard()
        return true
    }

    private struct FixtureProvider: ProviderAdapter {
        let protocolKind: ModelProtocol = .openAIChatCompletions
        func stream(request: ProviderStreamRequest, credentials: ProviderCredentials) -> AsyncThrowingStream<AgentEvent, Error> {
            AsyncThrowingStream { stream in
                guard request.ephemeralTransport else {
                    stream.finish(throwing: FloeError.validationFailed("Expected ephemeral transport"))
                    return
                }
                stream.yield(.textDelta(.init(text: "temporary reply")))
                stream.yield(.completed(.init(stopReason: .endTurn)))
                stream.finish()
            }
        }
        func listModels(provider: ProviderProfile, credentials: ProviderCredentials) async throws -> [ModelProfile] { [] }
    }

    private final class FixtureCommitFailure: @unchecked Sendable {
        private let lock = NSLock()
        private var checks = 0
        func check() throws {
            try lock.withLock {
                checks += 1
                // Runtime admission, writer entry, and final commit decision.
                if checks == 3 { throw CancellationError() }
            }
        }
    }
}
#endif
