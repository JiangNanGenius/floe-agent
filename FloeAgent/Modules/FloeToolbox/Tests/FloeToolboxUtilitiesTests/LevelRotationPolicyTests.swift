// SPDX-License-Identifier: MPL-2.0
import Testing
import FloeToolboxUtilities

struct LevelRotationPolicyTests {
    typealias Policy = ToolboxLevelRotationPolicy

    @Test(arguments: [Policy.Orientation.landscapeLeft, .landscapeRight])
    func bothDismissalCallbacksRestorePortrait(_ edge: Policy.Orientation) {
        var state = Policy()
        state.prepare(original: .portrait)
        state.coverAppeared()
        let request = state.sceneUpdated(orientation: .portrait, isActive: true)
        #expect(request == [.claimLandscapeMask, .requestLandscape])
        state.sceneUpdated(orientation: edge, isActive: true)
        let leaving = state.finish()
        #expect(leaving.contains(.releaseMask))
        #expect(leaving.contains(.restore(.portrait)))
        #expect(!state.maskClaimed)
        let dismissed = state.finish()
        #expect(dismissed.contains(.restore(.portrait)))
        #expect(!dismissed.contains(.cancelRestoreCheck))
        let retry = state.restoreCompletionFired(current: edge)
        #expect(retry == [.restore(.portrait), .scheduleRestoreCompletion])
        state.restoreCompletionFired(current: .portrait)
        #expect(state.phase == .idle)
        let again = state.finish()
        #expect(again.isEmpty)
    }

    @Test func delayedLandscapeDoesNotReplaceUnknownOriginOrSurviveClose() {
        var state = Policy()
        state.prepare(original: .unknown)
        state.coverAppeared()
        state.sceneUpdated(orientation: .unknown, isActive: true)
        state.sceneUpdated(orientation: .landscapeLeft, isActive: true)
        #expect(state.restoreTarget == .portrait)
        state.finish()
        let lateResult = state.landscapeRequestSettled(current: .landscapeLeft)
        #expect(lateResult.isEmpty)
        #expect(!state.maskClaimed)
        state.prepare(original: .landscapeLeft)
        #expect(state.restoreTarget == .portrait)
        let staleCheck = state.restoreCompletionFired(current: .portrait)
        #expect(staleCheck.isEmpty)
        #expect(state.phase == .requesting)
    }

    @Test func rejectionReleasesMaskAndPreservesExistingLandscape() {
        var state = Policy()
        state.prepare(original: .portrait)
        state.coverAppeared()
        state.sceneUpdated(orientation: .portrait, isActive: true)
        let denied = state.landscapeRequestSettled(current: .portrait)
        #expect(denied.contains(.releaseMask))
        #expect(state.phase == .portraitFallback)
        #expect(!state.maskClaimed)
        state.finish()
        state.restoreCompletionFired(current: .portrait)
        state.prepare(original: .landscapeRight)
        state.coverAppeared()
        state.sceneUpdated(orientation: .landscapeRight, isActive: true)
        let closing = state.finish()
        #expect(closing.contains(.restore(.landscapeRight)))
    }
}
