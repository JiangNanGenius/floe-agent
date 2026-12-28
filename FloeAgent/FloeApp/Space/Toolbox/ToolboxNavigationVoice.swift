// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MapKit)
import AVFoundation
import Combine
import FloeCore
import FloeProviders
import Foundation
import UIKit

/// Offline speech prepared in the foreground. No recording or network is
/// needed to play this buffer in an active navigation session.
struct ToolboxSpokenAudio: Sendable {
    static let sampleRate = 24_000
    static let format = TTSAudioFormat.pcm24k
    let pcm: Data

    static func render(_ text: String, locale: Locale, maximumSeconds: Int) async throws -> Self? {
        let provider = AppleSystemSpeechAdapter()
        let request = TTSSynthesisRequest(provider: .apple, billingRoute: .payAsYouGo, modelID: "", voiceID: "",
                                          text: text, format: format, language: locale.identifier.replacingOccurrences(of: "_", with: "-"))
        let stream = provider.synthesize(request, credential: "")
        let limit = min(40, max(1, maximumSeconds)) * sampleRate * 2
        var pcm = Data()
        var exceeded = false
        for try await chunk in stream {
            try Task.checkCancellation()
            guard !exceeded, chunk.sampleRate == sampleRate, chunk.pcm.count.isMultiple(of: 2),
                  pcm.count + chunk.pcm.count <= limit else { exceeded = true; continue }
            pcm.append(chunk.pcm)
        }
        return exceeded || pcm.isEmpty ? nil : Self(pcm: pcm)
    }

    var wav: Data {
        var wave = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ field: T) {
            var value = field.littleEndian
            withUnsafeBytes(of: &value) { wave.append(contentsOf: $0) }
        }
        append(UInt32(pcm.count + 36))
        wave.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(Self.sampleRate))
        append(UInt32(Self.sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        wave.append(contentsOf: "data".utf8)
        append(UInt32(pcm.count))
        wave.append(pcm)
        return wave
    }
}

/// Navigation owns priority; the active voice engine owns its audio category.
/// Without a voice session, prepared prompts play through the usual shared
/// audio-session lease and can continue with the screen locked.
@MainActor
final class ToolboxNavigationVoice: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    static let shared = ToolboxNavigationVoice(center: .default)

    private enum Kind { case turn, guide }
    private let ownership = UUID()
    private let synthesizer = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var utterance: ObjectIdentifier?
    private weak var voiceSession: VoiceConversationCoordinator?
    private weak var playingThrough: VoiceConversationCoordinator?
    private var identifier: UUID?
    private var kind: Kind?
    private var rendering: Task<Void, Never>?
    private var onComplete: (() -> Void)?
    private var observations = Set<AnyCancellable>()
    private(set) var interrupted = false

    init(center: NotificationCenter) {
        super.init()
        synthesizer.delegate = self
        // Route notifications may arrive off the main actor. Read scalar
        // values on the posting thread and isolate only the playback work.
        center.publisher(for: AVAudioSession.interruptionNotification)
            .sink { @Sendable [weak self] notification in
                guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.interrupted = type == AVAudioSession.InterruptionType.began.rawValue
                    if self.interrupted { self.stop() }
                }
            }.store(in: &observations)
        center.publisher(for: AVAudioSession.routeChangeNotification)
            .sink { @Sendable [weak self] notification in
                guard notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                    == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                Task { @MainActor [weak self] in self?.stop() }
            }.store(in: &observations)
    }

    func attach(_ session: VoiceConversationCoordinator) {
        if voiceSession !== session { stop(); voiceSession = session }
    }

    func detach(_ session: VoiceConversationCoordinator) {
        guard voiceSession === session else { return }
        if playingThrough === session { stop() }
        voiceSession = nil
    }

    func say(_ text: String, locale: Locale, completion: (() -> Void)? = nil) {
        stop()
        guard !interrupted else { return }
        let id = UUID()
        identifier = id
        kind = .turn
        onComplete = completion
        // Preserve the existing on-device navigation speech path when the
        // microphone graph is not owning the shared audio session.
        guard voiceSession?.hasNavigationAudioSession == true else {
            if !speakDirectly(text, locale: locale) { finish(id, played: false) }
            return
        }
        rendering = Task { [weak self] in
            let audio = try? await ToolboxSpokenAudio.render(text, locale: locale, maximumSeconds: 16)
            guard let self, !Task.isCancelled, self.identifier == id else { return }
            self.rendering = nil
            if let audio, self.start(audio, id: id, interruptReply: true) { return }
            if self.voiceSession?.hasNavigationAudioSession == true || !self.speakDirectly(text, locale: locale) {
                self.finish(id, played: false)
            }
        }
    }

    func playGuide(_ audio: ToolboxSpokenAudio, manual: Bool) -> Bool {
        guard !interrupted, identifier == nil, !manual || UIApplication.shared.applicationState == .active else { return false }
        let id = UUID()
        identifier = id
        kind = .guide
        guard start(audio, id: id, interruptReply: manual) else {
            finish(id, played: false)
            return false
        }
        return true
    }

    func stopGuide() { if kind == .guide { stop() } }

    func stop() {
        rendering?.cancel()
        rendering = nil
        guard let id = identifier else { return }
        identifier = nil
        onComplete = nil
        kind = nil
        playingThrough?.stopNavigationAudio(id)
        playingThrough = nil
        let held = player != nil || utterance != nil
        player?.stop()
        player = nil
        utterance = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        if held { release() }
    }

    private func start(_ audio: ToolboxSpokenAudio, id: UUID, interruptReply: Bool) -> Bool {
        if let session = voiceSession, session.hasNavigationAudioSession {
            guard session.playNavigationAudio(audio.pcm, id: id, interruptReply: interruptReply, completion: { [weak self] played in
                self?.finish(id, played: played)
            }) else { return false }
            playingThrough = session
            return true
        }
        guard let player = try? AVAudioPlayer(data: audio.wav), acquire() else { return false }
        self.player = player
        player.delegate = self
        if player.play() { return true }
        self.player = nil
        release()
        return false
    }

    private func speakDirectly(_ text: String, locale: Locale) -> Bool {
        guard acquire() else { return false }
        let speech = AVSpeechUtterance(string: text)
        speech.voice = AVSpeechSynthesisVoice(language: locale.identifier.replacingOccurrences(of: "_", with: "-"))
        utterance = ObjectIdentifier(speech)
        synthesizer.speak(speech)
        return true
    }

    private func acquire() -> Bool {
        guard FloeAudioSessionOwnership.claim(ownership) == 0 else {
            _ = FloeAudioSessionOwnership.release(ownership)
            return false
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            try session.setActive(true)
            return true
        } catch {
            _ = FloeAudioSessionOwnership.release(ownership)
            return false
        }
    }

    private func release() {
        FloeAudioSessionOwnership.releaseAndDeactivateLast(ownership) {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func finish(_ id: UUID, played: Bool) {
        guard identifier == id else { return }
        let completion = onComplete
        onComplete = nil
        stop()
        if played { completion?() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        completed(player: ObjectIdentifier(player), played: flag)
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        completed(player: ObjectIdentifier(player), played: false)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        completed(utterance: ObjectIdentifier(utterance), played: true)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        completed(utterance: ObjectIdentifier(utterance), played: false)
    }

    private nonisolated func completed(player: ObjectIdentifier? = nil, utterance: ObjectIdentifier? = nil, played: Bool) {
        Task { @MainActor [weak self] in
            guard let self, let id = self.identifier else { return }
            if let player, self.player.map(ObjectIdentifier.init) != player { return }
            if let utterance, self.utterance != utterance { return }
            self.finish(id, played: played)
        }
    }
}
#endif
