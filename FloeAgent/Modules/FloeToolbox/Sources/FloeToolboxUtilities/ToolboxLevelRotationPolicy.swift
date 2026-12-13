// SPDX-License-Identifier: MPL-2.0
/// Deterministic orientation lifecycle for the iPhone full-screen Level.
///
/// `ToolboxLevelPhonePresentation` executes the returned UIKit effects. Keeping
/// the transition table free of UIKit makes dismiss/reopen, page-switch and
/// denied-rotation races directly testable without a live window scene.
public struct ToolboxLevelRotationPolicy: Equatable, Sendable {
    public enum Orientation: Equatable, Sendable {
        case unknown, portrait, portraitUpsideDown, landscapeLeft, landscapeRight

        public var isLandscape: Bool { self == .landscapeLeft || self == .landscapeRight }
        public var isPortrait: Bool { self == .portrait || self == .portraitUpsideDown }
    }

    public enum Phase: Equatable, Sendable {
        case idle, requesting, landscape, portraitFallback, restoring
    }

    public enum Effect: Equatable, Sendable {
        case claimLandscapeMask
        case releaseMask
        case requestLandscape
        case restore(Orientation)
        case scheduleRequestFallback
        case scheduleRestoreCompletion
        case cancelRequestFallback
        case cancelRestoreCheck
    }

    public let allowsPortraitUpsideDown: Bool
    public private(set) var phase: Phase = .idle
    public private(set) var original: Orientation = .unknown
    public private(set) var coverVisible = false
    public private(set) var maskClaimed = false

    public init(allowsPortraitUpsideDown: Bool = false) {
        self.allowsPortraitUpsideDown = allowsPortraitUpsideDown
    }

    public var isWaiting: Bool { phase == .requesting }

    /// Restores the scene's pre-Level orientation within the host app's policy.
    /// iPhone excludes upside-down, so an unknown/upside-down origin returns to portrait.
    public var restoreTarget: Orientation {
        switch original {
        case .landscapeLeft, .landscapeRight: return original
        case .portraitUpsideDown where allowsPortraitUpsideDown: return .portraitUpsideDown
        default: return .portrait
        }
    }

    @discardableResult
    public mutating func prepare(original: Orientation) -> [Effect] {
        guard phase == .idle || phase == .restoring else { return [] }
        let effects: [Effect] = [.cancelRequestFallback, .cancelRestoreCheck]
        // A rapid close → reopen before the restore animation settles must keep
        // the true pre-Level orientation rather than adopting the transient landscape.
        self.original = phase == .restoring ? restoreTarget : original
        coverVisible = false
        maskClaimed = false
        phase = .requesting
        return effects
    }

    @discardableResult
    public mutating func coverAppeared() -> [Effect] {
        guard phase == .requesting || phase == .landscape || phase == .portraitFallback else { return [] }
        coverVisible = true
        return phase == .requesting ? [.scheduleRequestFallback] : []
    }

    @discardableResult
    public mutating func sceneUpdated(orientation: Orientation, isActive: Bool,
                                      supportsAutoLandscape: Bool = true) -> [Effect] {
        guard phase != .idle, phase != .restoring else { return [] }
        if original == .unknown, !maskClaimed, orientation != .unknown { original = orientation }
        if coverVisible, orientation.isLandscape {
            let changed = phase != .landscape || !maskClaimed
            phase = .landscape
            maskClaimed = true
            return changed ? [.cancelRequestFallback, .claimLandscapeMask] : [.cancelRequestFallback]
        }
        if phase == .landscape, orientation.isPortrait {
            phase = .portraitFallback
            let hadMask = maskClaimed
            maskClaimed = false
            return hadMask ? [.cancelRequestFallback, .releaseMask] : [.cancelRequestFallback]
        }
        guard phase == .requesting, coverVisible else { return [] }
        guard supportsAutoLandscape else {
            phase = .portraitFallback
            return [.cancelRequestFallback]
        }
        // `maskClaimed` is set synchronously before returning the effect, so a
        // re-entrant geometry/activation callback cannot issue a duplicate request.
        guard isActive, !maskClaimed else { return [] }
        maskClaimed = true
        return [.claimLandscapeMask, .requestLandscape]
    }

    @discardableResult
    public mutating func landscapeRequestSettled(current: Orientation) -> [Effect] {
        guard phase == .requesting else { return [] }
        if current.isLandscape {
            phase = .landscape
            maskClaimed = true
            return [.cancelRequestFallback, .claimLandscapeMask]
        }
        phase = .portraitFallback
        let hadMask = maskClaimed
        maskClaimed = false
        return hadMask ? [.cancelRequestFallback, .releaseMask] : [.cancelRequestFallback]
    }

    /// Idempotent across `onDisappear` (cover starts leaving) and `onDismiss`
    /// (cover is gone): the first call releases the landscape mask and starts
    /// restoration; later calls re-assert it on the unobstructed root hierarchy
    /// without cancelling the pending restore verification.
    @discardableResult
    public mutating func finish() -> [Effect] {
        guard phase != .idle else { return [] }
        let target = restoreTarget
        let hadMask = maskClaimed
        let firstCall = phase != .restoring
        phase = .restoring
        coverVisible = false
        maskClaimed = false
        var effects: [Effect] = [.cancelRequestFallback]
        if hadMask { effects.append(.releaseMask) }
        effects.append(.restore(target))
        if firstCall { effects.append(.scheduleRestoreCompletion) }
        return effects
    }

    @discardableResult
    public mutating func restoreCompletionFired(current: Orientation) -> [Effect] {
        guard phase == .restoring else { return [] }
        let target = restoreTarget
        guard current == target else { return [.restore(target), .scheduleRestoreCompletion] }
        phase = .idle
        original = .unknown
        return []
    }

    public mutating func restoreDidSettle() {
        guard phase == .restoring else { return }
        phase = .idle
        original = .unknown
    }
}
