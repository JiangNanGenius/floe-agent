// SPDX-License-Identifier: MPL-2.0
import Foundation

/// One verified, playable transcript stop on an original recording timeline.
/// Analysis/chunk sessions are mapped back to their original capture session
/// so navigation always plays the user's original recording, never a temp chunk.
public struct MeetingPlaybackStop: Sendable, Equatable, Identifiable {
    public let segmentID: TranscriptSegmentID
    public let originalSessionID: CaptureSessionID
    public let range: MediaTimeRange
    public let text: String
    public let speakerID: SpeakerID?
    public let ordinal: Int

    public var id: TranscriptSegmentID { segmentID }
    public var start: Double { range.start }
    public var end: Double { range.end }

    public init(segmentID: TranscriptSegmentID, originalSessionID: CaptureSessionID,
                range: MediaTimeRange, text: String, speakerID: SpeakerID?, ordinal: Int) {
        self.segmentID = segmentID
        self.originalSessionID = originalSessionID
        self.range = range
        self.text = text
        self.speakerID = speakerID
        self.ordinal = ordinal
    }
}

public enum MeetingAudioNavigationDirection: Sendable, Equatable {
    case previous
    case next
}

/// Pure navigation over canonical transcript rows. Never fabricates timings,
/// never includes partial/unfinalized drafts, and preserves stable ordering
/// across original sessions.
public enum MeetingAudioNavigation {
    /// Builds the ordered playable stops for a meeting transcript.
    /// - Parameters:
    ///   - segments: Canonical durable transcript rows.
    ///   - originalSession: Resolves an analysis/chunk session to its original recording.
    ///   - isPlayableSession: Excludes sessions whose original media is unavailable.
    public static func stops(
        segments: [TranscriptSegment],
        originalSession: (CaptureSessionID) -> CaptureSessionID,
        sessionOrder: [CaptureSessionID] = [],
        isPlayableSession: (CaptureSessionID) -> Bool = { _ in true }
    ) -> [MeetingPlaybackStop] {
        let orderIndex = Dictionary(uniqueKeysWithValues: sessionOrder.enumerated().map { ($0.element, $0.offset) })
        func sessionRank(_ id: CaptureSessionID) -> Int { orderIndex[id] ?? Int.max }
        return segments.compactMap { segment in
            let original = originalSession(segment.sessionID)
            guard isPlayableSession(original),
                  segment.range.start.isFinite, segment.range.end.isFinite,
                  segment.range.start >= 0, segment.range.end > segment.range.start,
                  segment.range.end < 1_000_000_000,
                  !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return MeetingPlaybackStop(segmentID: segment.id, originalSessionID: original,
                                       range: segment.range, text: segment.text,
                                       speakerID: segment.speakerID, ordinal: segment.ordinal)
        }.sorted { lhs, rhs in
            let leftRank = sessionRank(lhs.originalSessionID), rightRank = sessionRank(rhs.originalSessionID)
            if leftRank != rightRank { return leftRank < rightRank }
            if lhs.originalSessionID != rhs.originalSessionID {
                if lhs.start != rhs.start { return lhs.start < rhs.start }
                return lhs.originalSessionID.description < rhs.originalSessionID.description
            }
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            if lhs.end != rhs.end { return lhs.end < rhs.end }
            return lhs.ordinal < rhs.ordinal
        }
    }

    /// Finds the stop playing at `time` within `session`. When `time` falls in
    /// a gap between two stops, returns the most recent stop that already
    /// started (so the transcript highlight follows the nearest preceding speech).
    public static func activeStop(
        in stops: [MeetingPlaybackStop],
        session: CaptureSessionID,
        at time: Double
    ) -> MeetingPlaybackStop? {
        guard time.isFinite, time >= 0 else { return nil }
        var candidate: MeetingPlaybackStop?
        for stop in stops where stop.originalSessionID == session {
            guard stop.start <= time else { break }
            if time < stop.end { return stop }
            candidate = stop
        }
        return candidate
    }

    /// Resolves the stop to play for a previous/next action.
    /// - If `current` is nil, `.next` starts at the first stop and `.previous`
    ///   starts at the last stop.
    /// - At the first/last boundary, returns nil unless `wrap` is true.
    public static func adjacentStop(
        in stops: [MeetingPlaybackStop],
        from current: TranscriptSegmentID?,
        direction: MeetingAudioNavigationDirection,
        wrap: Bool = false
    ) -> MeetingPlaybackStop? {
        guard !stops.isEmpty else { return nil }
        guard let current, let index = stops.firstIndex(where: { $0.segmentID == current }) else {
            return direction == .next ? stops.first : stops.last
        }
        switch direction {
        case .next:
            if index + 1 < stops.count { return stops[index + 1] }
            return wrap ? stops.first : nil
        case .previous:
            if index > 0 { return stops[index - 1] }
            return wrap ? stops.last : nil
        }
    }

    /// Whether a stop can step in the given direction without wrapping.
    public static func canStep(
        in stops: [MeetingPlaybackStop],
        from current: TranscriptSegmentID?,
        direction: MeetingAudioNavigationDirection
    ) -> Bool {
        adjacentStop(in: stops, from: current, direction: direction, wrap: false) != nil
    }

    /// Clamps a seek request into the stop's own verified range, used when a
    /// user taps a timestamp inside an already-playing bubble.
    public static func clampedSeekTime(_ requested: Double, in stop: MeetingPlaybackStop) -> Double {
        guard requested.isFinite else { return stop.start }
        return min(stop.end, max(stop.start, requested))
    }
}
