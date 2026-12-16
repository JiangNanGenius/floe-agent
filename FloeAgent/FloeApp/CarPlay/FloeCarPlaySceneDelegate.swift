// SPDX-License-Identifier: MPL-2.0
#if os(iOS) && canImport(CarPlay) && !targetEnvironment(macCatalyst)
import AVFAudio
import CarPlay
import Combine
import Speech
import UIKit

/// A car display only receives coarse voice states. Transcript, response,
/// attachment, navigation and conversation data never enter the templates.
enum CarPlayVoiceStatus: String, CaseIterable {
    case connecting, listening, thinking, speaking, muted

    enum Control: String {
        case end = "phone.down.fill"
        case mute = "mic.slash.fill"
        case unmute = "mic.fill"
        case interrupt = "stop.fill"
    }

    init?(voice: VoiceConversationState, muted: Bool) {
        switch voice {
        case .idle, .preparing, .requestingPermission: self = .connecting
        case .listening: self = muted ? .muted : .listening
        case .submitting, .waitingModel: self = muted ? .muted : .thinking
        case .answering: self = muted ? .muted : .speaking
        case .ending, .paused, .failed: return nil
        }
    }

    var controls: [Control] {
        switch self {
        case .connecting: [.end]
        case .listening: [.end, .mute]
        case .thinking, .speaking: [.end, .interrupt, .mute]
        case .muted: [.end, .unmute, .interrupt]
        }
    }
}

/// A successful presentation does not itself grant permission to capture.
/// Late template completions and stale button callbacks belong to the old ID.
struct CarPlayVoiceAttempt {
    private(set) var id: UUID?
    private(set) var visible = false

    mutating func begin(active: Bool, authorized: Bool, free: Bool) -> UUID? {
        guard id == nil, active, authorized, free else { return nil }
        let next = UUID()
        id = next
        return next
    }

    mutating func show(_ requested: UUID) -> Bool {
        guard id == requested, !visible else { return false }
        visible = true
        return true
    }

    func mayStart(_ requested: UUID, active: Bool, authorized: Bool, free: Bool) -> Bool {
        id == requested && visible && active && authorized && free
    }

    mutating func finish() { id = nil; visible = false }
}

@available(iOS 26.4, *)
@MainActor final class FloeCarPlaySceneDelegate: NSObject, CPTemplateApplicationSceneDelegate, CPInterfaceControllerDelegate {
    private weak var scene: CPTemplateApplicationScene?
    private weak var controller: CPInterfaceController?
    private var startItem: CPListItem?
    private var template: CPVoiceControlTemplate?
    private var session: ContinuousVoiceScreenSession?
    private var attempt = CarPlayVoiceAttempt()
    private var startup: Task<Void, Never>?
    private var controls: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect controller: CPInterfaceController) {
        guard scene.session.role == .carTemplateApplication else { return }
        disconnect()
        self.scene = scene
        self.controller = controller
        controller.delegate = self
        let item = CPListItem(text: IDELanguageRunText.t("开始语音对话", "Start voice conversation"), detailText: nil)
        item.handler = { [weak self, weak item] _, done in
            defer { done() }
            guard let self, self.startItem === item else { return }
            self.start()
        }
        startItem = item
        let root = CPListTemplate(title: "Floe Agent", sections: [CPListSection(items: [item])])
        controller.setRootTemplate(root, animated: false) { [weak self, weak controller] ok, _ in
            guard !ok, let self, self.controller === controller else { return }
            self.disconnect()
        }
    }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didDisconnectInterfaceController controller: CPInterfaceController) {
        if self.scene === scene, self.controller === controller { disconnect() }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        if self.scene === scene { disconnect() }
    }

    func sceneWillResignActive(_ scene: UIScene) {
        if self.scene === scene { finish() }
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        if self.scene === scene { finish() }
    }

    func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        if aTemplate === template { finish(dismiss: false) }
    }

    private var active: Bool {
        scene?.session.role == .carTemplateApplication && scene?.activationState == .foregroundActive
    }

    private var authorized: Bool {
        guard FloeUserAgreement.hasAccepted(UserDefaults.standard.string(forKey: FloeUserAgreement.storageKey) ?? ""),
              AVAudioApplication.shared.recordPermission == .granted else { return false }
        // Automatic recognition can fall back to Apple mid-turn. Never trigger
        // a first-use system permission sheet on an unattended phone.
        switch VoiceRecognitionPreferences.method {
        case .cloud, .enhanced: return true
        case .system, .automatic: return SFSpeechRecognizer.authorizationStatus() == .authorized
        }
    }

    private func available(_ environment: AppEnvironment) -> Bool {
        !environment.continuousVoicePresentation.isPresented &&
            !environment.voiceInput.state.hasSession && environment.voiceInput.state != .requestingPermission &&
            !NativeCreativeAudioSession.isRecording
    }

    private var setupHint: String {
        IDELanguageRunText.t("请停车后在 iPhone 上检查语音设置", "Check voice settings on iPhone when parked")
    }

    private func start() {
        guard active, let controller, controller.presentedTemplate == nil, attempt.id == nil else { return }
        guard authorized else { startItem?.setDetailText(setupHint); return }
        let environment = FloeAgentApp.liveEnvironment
        guard let token = attempt.begin(active: active, authorized: authorized, free: available(environment)) else {
            startItem?.setDetailText(IDELanguageRunText.t("麦克风正在使用", "Microphone in use"))
            return
        }
        startItem?.setDetailText(nil)
        let voice = makeTemplate(token)
        template = voice
        controller.presentTemplate(voice, animated: true) { [weak self, weak controller] ok, _ in
            guard let self, self.attempt.id == token else {
                // The scene might have resigned while presentation was in flight.
                if ok, controller?.presentedTemplate === voice {
                    controller?.dismissTemplate(animated: false) { _, _ in }
                }
                return
            }
            guard ok, self.active, self.attempt.show(token) else { self.finish(); return }
            self.startup = Task { @MainActor [weak self] in
                do {
                    try await environment.ensureReadyForExternalAutomation()
                    try Task.checkCancellation()
                } catch {
                    if let self, self.attempt.id == token { self.finish(message: self.setupHint) }
                    return
                }
                guard let self, self.attempt.id == token else { return }
                guard self.attempt.mayStart(token, active: self.active, authorized: self.authorized, free: self.available(environment)),
                      let scene = self.scene, let template = self.template, self.controller?.presentedTemplate === template,
                      let (_, model) = environment.conversationCenter.providerAndModel(modelID: nil) else {
                    self.finish(message: self.setupHint)
                    return
                }
                let request = ContinuousVoiceRequest(
                    windowID: scene.session.persistentIdentifier, conversationID: nil, modelID: model.id,
                    workspaceID: nil, attachments: [], onConversationCreated: { _ in },
                    preferredModeForNewConversation: .chat)
                let presentation = environment.continuousVoicePresentation
                guard presentation.present(request) else { self.finish(); return }
                let session = ContinuousVoiceScreenSession(request: request, presentation: presentation,
                                                            environment: environment, carPlay: true)
                self.session = session
                session.$state.combineLatest(session.$muted).sink { [weak self] state, muted in
                    // Avoid tearing down the session during an @Published willSet.
                    Task { @MainActor [weak self] in
                        guard let self, self.attempt.id == token else { return }
                        guard let status = CarPlayVoiceStatus(voice: state, muted: muted) else {
                            if case .failed = state { self.finish(message: self.setupHint) }
                            else { self.finish() }
                            return
                        }
                        self.template?.activateVoiceControlState(withIdentifier: status.rawValue)
                    }
                }.store(in: &self.subscriptions)
                session.$failureKey.sink { [weak self] failure in
                    guard failure != nil, failure != "voice.error.receipt" else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.attempt.id == token else { return }
                        self.finish(message: IDELanguageRunText.t("语音连接已中断，请重试", "Voice interrupted. Try again."))
                    }
                }.store(in: &self.subscriptions)
                presentation.$request.sink { [weak self] current in
                    guard current?.id != request.id else { return }
                    Task { @MainActor [weak self] in
                        if let self, self.attempt.id == token { self.finish() }
                    }
                }.store(in: &self.subscriptions)
                await session.start()
            }
        }
    }

    private func makeTemplate(_ token: UUID) -> CPVoiceControlTemplate {
        let states = CarPlayVoiceStatus.allCases.map { status in
            let label: String = switch status {
            case .connecting: IDELanguageRunText.t("正在连接", "Connecting")
            case .listening: IDELanguageRunText.t("正在听", "Listening")
            case .thinking: IDELanguageRunText.t("正在思考", "Thinking")
            case .speaking: IDELanguageRunText.t("正在回答", "Speaking")
            case .muted: IDELanguageRunText.t("麦克风已静音", "Microphone muted")
            }
            let state = CPVoiceControlState(identifier: status.rawValue, titleVariants: [label], image: nil, repeats: false)
            state.actionButtons = status.controls.prefix(CPVoiceControlState.maximumActionButtonCount).compactMap { action in
                guard let image = UIImage(systemName: action.rawValue) else { return nil }
                let button = CPButton(image: image) { [weak self] _ in self?.handle(action, token: token) }
                button.title = switch action {
                case .end: IDELanguageRunText.t("结束", "End")
                case .interrupt: IDELanguageRunText.t("打断", "Interrupt")
                case .mute: IDELanguageRunText.t("静音", "Mute")
                case .unmute: IDELanguageRunText.t("取消静音", "Unmute")
                }
                return button
            }
            return state
        }
        return CPVoiceControlTemplate(voiceControlStates: states)
    }

    private func handle(_ action: CarPlayVoiceStatus.Control, token: UUID) {
        guard attempt.id == token else { return }
        if action == .end { finish(); return }
        guard let session, session.isActive, active, authorized else { finish(); return }
        switch action {
        case .end: return
        case .interrupt: session.coordinator.interruptNow()
        case .mute, .unmute:
            guard controls == nil else { return }
            controls = Task { @MainActor [weak self] in
                guard let self, self.attempt.id == token, self.active, session.isActive else { return }
                await session.coordinator.setMuted(action == .mute)
                if self.attempt.id == token { self.controls = nil }
            }
        }
    }

    private func finish(message: String? = nil, dismiss: Bool = true) {
        attempt.finish()
        startup?.cancel()
        startup = nil
        controls?.cancel()
        controls = nil
        subscriptions.removeAll()
        let ending = session
        session = nil
        ending?.close()
        let old = template
        template = nil
        if let message { startItem?.setDetailText(message) }
        if dismiss, let old, controller?.presentedTemplate === old {
            controller?.dismissTemplate(animated: false) { _, _ in }
        }
    }

    private func disconnect() {
        finish(dismiss: false)
        controller?.delegate = nil
        startItem = nil
        controller = nil
        scene = nil
    }
}
#endif
