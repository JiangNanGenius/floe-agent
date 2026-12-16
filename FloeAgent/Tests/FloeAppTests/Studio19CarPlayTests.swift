// SPDX-License-Identifier: MPL-2.0
#if os(iOS) && canImport(CarPlay) && !targetEnvironment(macCatalyst)
import Foundation
import Testing
@testable import FloeApp

@MainActor @Suite(.serialized)
struct Studio19CarPlayTests {
    @Test func connectionAloneNeverStartsCapture() throws {
        var attempt = CarPlayVoiceAttempt()
        #expect(attempt.id == nil)
        let denied = attempt.begin(active: true, authorized: false, free: true)
        let background = attempt.begin(active: false, authorized: true, free: true)
        let occupied = attempt.begin(active: true, authorized: true, free: false)
        #expect(denied == nil && background == nil && occupied == nil)
        let initial = attempt.begin(active: true, authorized: true, free: true)
        let first = try #require(initial)
        #expect(!attempt.mayStart(first, active: true, authorized: true, free: true))
        let shown = attempt.show(first)
        #expect(shown)
        #expect(!attempt.mayStart(first, active: true, authorized: false, free: true))
        #expect(!attempt.mayStart(first, active: false, authorized: true, free: true))
        #expect(!attempt.mayStart(first, active: true, authorized: true, free: false))
        #expect(attempt.mayStart(first, active: true, authorized: true, free: true))
        attempt.finish()
        let next = attempt.begin(active: true, authorized: true, free: true)
        let second = try #require(next)
        let stale = attempt.show(first)
        #expect(!stale && first != second)
        #expect(!attempt.mayStart(first, active: true, authorized: true, free: true))
    }

    @Test func onlyVoiceStatesAndControlsReachTheCar() {
        #expect(CarPlayVoiceStatus.allCases.count <= 5)
        #expect(CarPlayVoiceStatus.allCases.allSatisfy { $0.controls.first == .end })
        #expect(CarPlayVoiceStatus(voice: .listening, muted: false) == .listening)
        #expect(CarPlayVoiceStatus(voice: .listening, muted: true) == .muted)
        #expect(CarPlayVoiceStatus(voice: .waitingModel, muted: false) == .thinking)
        #expect(CarPlayVoiceStatus(voice: .answering, muted: false) == .speaking)
        #expect(CarPlayVoiceStatus(voice: .answering, muted: true)?.controls.contains(.interrupt) == true)
        #expect(CarPlayVoiceStatus(voice: .paused, muted: false) == nil)
        #expect(CarPlayVoiceStatus(voice: .failed(.routeLost), muted: true) == nil)
    }

    @Test func spokenAnswerAndInterruptionReturnToListening() async throws {
        let rig = VoiceRig()
        await rig.coordinator.start()
        await rig.say("介绍一下苏州园林")
        rig.clock.advance(by: 0.95)
        await rig.settle()
        await rig.confirmFinal("苏州园林以小见大。")
        #expect(rig.log.units.map(\.text) == ["苏州园林以小见大。"])
        #expect(CarPlayVoiceStatus(voice: rig.coordinator.state, muted: false) == .speaking)
        await rig.playQueued()
        rig.coordinator.interruptNow()
        await rig.settle(40)
        #expect(rig.coordinator.state == .listening)
        rig.coordinator.end(releaseAudioImmediately: true)
        await rig.settle()
    }

    @Test func disconnectReleasesCaptureBeforeProviderCancellation() async throws {
        let rig = VoiceRig()
        await rig.coordinator.start()
        await rig.coordinator.setMuted(true)
        #expect(rig.stack.count("stopCapture") == 1)
        await rig.coordinator.setMuted(false)
        #expect(rig.stack.count("startCapture") == 2)
        await rig.say("介绍一下苏州园林")
        rig.clock.advance(by: 0.95)
        await rig.settle()
        let round = try #require(rig.coordinator.currentRound)
        rig.coordinator.end(releaseAudioImmediately: true)
        #expect(rig.stack.count("deactivate") == 1)
        #expect(rig.stack.count("stopCapture") >= 2)
        await rig.settle(50)
        #expect(rig.driving.cancelled.contains(round))
        #expect(rig.coordinator.state == .idle)
        #expect(rig.stack.count("deactivate") == 1)
    }

    @Test func oldCarSessionCannotDismissAnotherWindow() {
        let presentation = ContinuousVoicePresentation()
        func request(_ id: String) -> ContinuousVoiceRequest {
            .init(windowID: id, conversationID: nil, modelID: UUID(), workspaceID: nil,
                  attachments: [], onConversationCreated: { _ in })
        }
        let car = request("car"), phone = request("phone")
        #expect(presentation.present(car))
        #expect(!presentation.present(phone))
        presentation.dismiss(car.id)
        #expect(presentation.present(phone))
        presentation.dismiss(car.id)
        #expect(presentation.request?.id == phone.id)
    }
}
#endif
