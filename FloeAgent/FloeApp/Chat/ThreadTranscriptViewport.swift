// SPDX-License-Identifier: MPL-2.0

import FloeCore
import SwiftUI

struct ThreadTranscriptLayout {
    let viewportFrame: CGRect
    let earlierActivityDemand: UInt64
    var pauseForReading: (@MainActor () -> Void)? = nil
    #if FLOE_UNIFIED_MAC
    /// Reports a realized row's global frame into the viewport's reference-only
    /// reading tracker. Storage-only: never rebuilds the timeline per frame.
    var readingRowFrame: ((String, CGRect) -> Void)? = nil
    #endif
}

/// A new token also makes a second jump to the same row actionable.
struct ThreadTranscriptJump: Equatable {
    var id = UUID()
    let rowID: String
}

struct ThreadTranscriptUpdates: Equatable {
    let textBytes: Int
    let reasoningBytes: Int
    let eventCount: Int
    let messageCount: Int
    let isRunning: Bool
    var latestRowID: String? = nil
}

#if FLOE_UNIFIED_MAC
/// Pixel-accurate Mac reading position inside one conversation. `rowOffset` is
/// the distance from the anchor row's top edge to the viewport's top edge
/// (positive when scrolled into a long row; negative inside row spacing).
/// `messageID` lets the host reload the right history window when the anchor
/// is older than the latest page.
struct ThreadTranscriptReadingAnchor: Equatable {
    var rowID: String
    var messageID: UUID?
    let rowOffset: CGFloat
    let contentOffsetY: CGFloat
}

enum ThreadTranscriptReadingTarget: Equatable {
    case latest
    case anchor(ThreadTranscriptReadingAnchor)
}

/// A new token makes returning to the same reading position actionable again.
struct ThreadTranscriptReadingRequest: Equatable {
    var id = UUID()
    let target: ThreadTranscriptReadingTarget
}

/// Lets the host read the live scroll anchor synchronously (e.g. before
/// disappearing or when entering in-chat find) without observing scroll frames.
@MainActor
final class ThreadTranscriptReadingCapture {
    var currentAnchor: (() -> ThreadTranscriptReadingAnchor?)?
    var isNearLatestEdge: (() -> Bool)?
    var hasUserScroll: (() -> Bool)?

    func anchor() -> ThreadTranscriptReadingAnchor? { currentAnchor?() ?? nil }
    func nearLatestEdge() -> Bool { isNearLatestEdge?() ?? false }
    func userScrolled() -> Bool { hasUserScroll?() ?? false }
}
#endif

/// Shared iPad and Mac message viewport. The host supplies rows and their
/// durable identity while the viewport owns paging and the reader's position.
struct ThreadTranscriptViewport<Rows: View>: View {
    let ready: Bool
    let searchIsActive: Bool
    let jump: ThreadTranscriptJump?
    let updates: ThreadTranscriptUpdates
    let firstRowID: String?
    let hasEarlierMessages: Bool
    let loadingEarlierMessages: Bool
    var maximumLineWidth: CGFloat? = nil
    #if FLOE_UNIFIED_MAC
    var hasEarlierActivityRows = true
    var readingAnchorChanged: ((ThreadTranscriptReadingAnchor?) -> Void)? = nil
    var readingRequest: ThreadTranscriptReadingRequest? = nil
    var readingCapture: ThreadTranscriptReadingCapture? = nil
    // Scroll geometry changes do not need to rebuild the entire timeline.
    private final class Visibility {
        var interacted = false
    }
    @State private var visibility = Visibility()
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    @State private var tracker = ReadingTracker()
    @State private var restoreGeneration = 0
    @State private var settleTask: Task<Void, Never>?
    #endif
    let loadEarlier: () async -> Bool
    @ViewBuilder let rows: (ThreadTranscriptLayout) -> Rows

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var latestFollow = LatestMessageFollowState()
    @State private var isUserScrolling = false
    @State private var viewportFrame = CGRect.zero
    @State private var activityDemand: UInt64 = 0
    @State private var earlierRequest: UUID?
    @State private var showsReturnToLatest = false

    private var latestAnchor: String { "thread-latest-anchor.\(updates.latestRowID ?? "empty")" }

    private struct ScrollMetrics: Equatable {
        let offset: Double
        let latestOffset: Double

        var bottomDistance: Double { latestOffset - offset }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if hasEarlierMessages { earlierButton }
                        rows(makeLayout())
                        Color.clear.frame(height: 1).id(latestAnchor)
                    }
                    #if FLOE_UNIFIED_MAC
                    .scrollTargetLayout()
                    #endif
                    .padding()
                    .frame(maxWidth: maximumLineWidth ?? .infinity)
                    .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("thread.messages.viewport")
                #if FLOE_UNIFIED_MAC
                .scrollPosition($scrollPosition)
                #endif
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(latestFollow.followsLatest && !isUserScrolling && !searchIsActive ? .bottom : nil,
                                     for: .sizeChanges)
                .onScrollPhaseChange { old, phase in
                    phaseChanged(from: old, to: phase, proxy: proxy)
                }
                .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                    ScrollMetrics(offset: geometry.contentOffset.y,
                                  latestOffset: geometry.contentSize.height + geometry.contentInsets.bottom
                                    - geometry.containerSize.height)
                } action: { old, new in
                    scrolled(from: old, to: new, proxy: proxy)
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    #if FLOE_UNIFIED_MAC
                    // Reading offsets need the current frame, but only earlier
                    // event rows need to invalidate the layout on resize.
                    tracker.viewportFrame = $0
                    if hasEarlierActivityRows { viewportFrame = $0 }
                    #else
                    viewportFrame = $0
                    #endif
                }

                if showsReturnToLatest {
                    Button {
                        latestFollow.returnToLatest()
                        #if FLOE_UNIFIED_MAC
                        restoreGeneration &+= 1
                        tracker.userScrolled = false
                        readingAnchorChanged?(nil)
                        #endif
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) {
                            proxy.scrollTo(latestAnchor, anchor: .bottom)
                        }
                        showsReturnToLatest = false
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.accentColor, in: Circle())
                            .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 14)
                    .padding(.bottom, 12)
                    .accessibilityLabel("chat.thread_detail_view.jump_to_latest")
                    .accessibilityHint("chat.thread_detail_view.scroll_to_the_latest_message_in")
                    .accessibilityIdentifier("thread.messages.returnToLatest")
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onChange(of: ready) { _, ready in
                guard ready else { return }
                latestFollow.returnToLatest()
                showsReturnToLatest = false
                followLatest(with: proxy)
            }
            .onChange(of: updates) { _, _ in followLatest(with: proxy) }
            .task(id: jump) {
                guard let jump else { return }
                #if FLOE_UNIFIED_MAC
                restoreGeneration &+= 1
                tracker.userScrolled = false
                #endif
                await Task.yield()
                guard !Task.isCancelled else { return }
                latestFollow.pauseFollowing()
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    proxy.scrollTo(jump.rowID, anchor: .center)
                }
                showsReturnToLatest = true
            }
            #if FLOE_UNIFIED_MAC
            .onChange(of: hasEarlierActivityRows) { _, needsFrame in
                if needsFrame { viewportFrame = tracker.viewportFrame }
            }
            .task(id: readingRequest) {
                guard let readingRequest else { return }
                restoreGeneration &+= 1
                let generation = restoreGeneration
                settleTask?.cancel()
                settleTask = nil
                switch readingRequest.target {
                case .latest:
                    tracker.userScrolled = false
                    latestFollow.returnToLatest()
                    showsReturnToLatest = false
                    await Task.yield()
                    guard !Task.isCancelled, generation == restoreGeneration else { return }
                    proxy.scrollTo(latestAnchor, anchor: .bottom)
                case .anchor(let anchor):
                    await restoreReading(anchor, generation: generation)
                }
            }
            .onChange(of: searchIsActive) { _, active in
                if active { restoreGeneration &+= 1 }
            }
            .onAppear {
                readingCapture?.currentAnchor = { [tracker] in tracker.currentAnchor() }
                readingCapture?.isNearLatestEdge = { [tracker] in (tracker.bottomDistance ?? 0) <= 48 }
                readingCapture?.hasUserScroll = { [tracker] in tracker.userScrolled }
            }
            .onDisappear {
                restoreGeneration &+= 1
                settleTask?.cancel()
                settleTask = nil
            }
            #endif
            .task(id: earlierRequest) {
                guard earlierRequest != nil else { return }
                let anchor = firstRowID
                latestFollow.pauseFollowing()
                let inserted = await loadEarlier()
                guard inserted, !Task.isCancelled, let anchor else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                proxy.scrollTo(anchor, anchor: .top)
            }
        }
    }

    private var earlierButton: some View {
        Button("chat.thread_detail_view.load_earlier_messages", systemImage: "arrow.up.circle") {
            earlierRequest = UUID()
        }
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity)
        .disabled(loadingEarlierMessages)
        .accessibilityIdentifier("thread.history.earlier")
        .accessibilityHint("chat.thread_detail_view.load_thirty_more_older_messages_each")
    }

    private func phaseChanged(from old: ScrollPhase, to phase: ScrollPhase, proxy: ScrollViewProxy) {
        if phase == .interacting, old != .interacting { activityDemand &+= 1 }
        isUserScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
        #if FLOE_UNIFIED_MAC
        if phase == .tracking || phase == .interacting {
            visibility.interacted = true
            tracker.userScrolled = true
            // Direct user input always wins over an in-flight restore.
            restoreGeneration &+= 1
        }
        if phase == .idle, visibility.interacted {
            visibility.interacted = false
            publishReadingAnchor()
        }
        if phase == .idle, old == .decelerating || old == .interacting {
            followLatest(with: proxy)
        }
        #else
        if phase == .idle { followLatest(with: proxy) }
        #endif
    }

    private func scrolled(from old: ScrollMetrics, to new: ScrollMetrics, proxy: ScrollViewProxy) {
        var follow = latestFollow
        follow.observe(previousOffset: old.offset, offset: new.offset, bottomDistance: new.bottomDistance,
                       userScrolling: isUserScrolling)
        if follow != latestFollow { latestFollow = follow }
        let show = follow.isAwayFromLatest && !follow.followsLatest
        if show != showsReturnToLatest { showsReturnToLatest = show }
        #if !FLOE_UNIFIED_MAC
        // A queue panel or a larger composer can shrink the viewport
        // without changing the content height.
        if old.latestOffset != new.latestOffset { followLatest(with: proxy) }
        #else
        // On Mac the sizeChanges anchor already tracks both text
        // growth and composer resizing. A second scrollTo here
        // would request layout again for every emitted paragraph.
        tracker.offset = new.offset
        tracker.bottomDistance = new.bottomDistance
        if scrollPosition.isPositionedByUser {
            tracker.userScrolled = true
            scheduleSettledPublish()
        }
        #endif
    }

    private func followLatest(with proxy: ScrollViewProxy) {
        guard ready, latestFollow.followsLatest, !isUserScrolling, !searchIsActive else { return }
        proxy.scrollTo(latestAnchor, anchor: .bottom)
    }

    private func makeLayout() -> ThreadTranscriptLayout {
        #if FLOE_UNIFIED_MAC
        return ThreadTranscriptLayout(viewportFrame: hasEarlierActivityRows ? viewportFrame : .zero,
                                      earlierActivityDemand: activityDemand,
                                      readingRowFrame: readingRowFrameHandler)
        #else
        return ThreadTranscriptLayout(viewportFrame: viewportFrame,
                                      earlierActivityDemand: activityDemand,
                                      pauseForReading: {
            guard ready, updates.isRunning, latestFollow.followsLatest,
                  !isUserScrolling, !searchIsActive else { return }
            latestFollow.pauseFollowing()
            showsReturnToLatest = true
        })
        #endif
    }

    #if FLOE_UNIFIED_MAC
    private var readingRowFrameHandler: ((String, CGRect) -> Void)? {
        guard readingAnchorChanged != nil || readingCapture != nil else { return nil }
        return { [tracker] id, frame in tracker.recordRow(id, frame: frame) }
    }

    private func publishReadingAnchor() {
        let anchor = tracker.currentAnchor(followingLatest: latestFollow.followsLatest)
        readingAnchorChanged?(anchor)
    }

    private func scheduleSettledPublish() {
        tracker.scrollSequence &+= 1
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor in
            var observed = tracker.scrollSequence
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(160))
                if Task.isCancelled || observed == tracker.scrollSequence { break }
                observed = tracker.scrollSequence
            }
            settleTask = nil
            guard !Task.isCancelled, !isUserScrolling else { return }
            publishReadingAnchor()
        }
    }

    /// Two-step exact restore: first realize the lazy row by identity, then
    /// correct the pixel offset from that row's measured top edge. Runs without
    /// animation and aborts immediately on user input, a newer request, or
    /// view teardown.
    private func restoreReading(_ anchor: ThreadTranscriptReadingAnchor, generation: Int) async {
        latestFollow.pauseFollowing()
        tracker.userScrolled = false
        for attempt in 0..<10 {
            guard !Task.isCancelled, generation == restoreGeneration else { return }
            if attempt == 0 || tracker.rowFrames[anchor.rowID] == nil {
                scrollPosition.scrollTo(id: anchor.rowID, anchor: .top)
            }
            await Task.yield()
            guard !Task.isCancelled, generation == restoreGeneration else { return }
            if let frame = tracker.rowFrames[anchor.rowID], frame.height > 0, tracker.viewportFrame.height > 0 {
                let delta = (frame.minY - tracker.viewportFrame.minY) + anchor.rowOffset
                if abs(delta) <= 0.5 {
                    showsReturnToLatest = (tracker.bottomDistance ?? 0) > 48
                    return
                }
                let beforeY = tracker.offset
                scrollPosition.scrollTo(y: beforeY + delta)
                try? await Task.sleep(for: .milliseconds(16))
                // Stop early when the scroll view clamps at a content boundary.
                if abs(tracker.offset - beforeY) < 0.5 { return }
            } else {
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    @MainActor
    private final class ReadingTracker {
        var viewportFrame: CGRect = .zero
        var offset: CGFloat = 0
        var bottomDistance: CGFloat?
        var rowFrames: [String: CGRect] = [:]
        var userScrolled = false
        var scrollSequence: UInt64 = 0

        func recordRow(_ id: String, frame: CGRect) {
            rowFrames[id] = frame
            if rowFrames.count > 96 {
                let lower = viewportFrame.minY - 2_000
                let upper = viewportFrame.maxY + 2_000
                rowFrames = rowFrames.filter { $0.value.maxY >= lower && $0.value.minY <= upper }
            }
        }

        func currentAnchor(followingLatest: Bool = false) -> ThreadTranscriptReadingAnchor? {
            guard !followingLatest, viewportFrame.height > 0 else { return nil }
            if let bottomDistance, bottomDistance <= 48 { return nil }
            let top = viewportFrame.minY
            // Topmost row intersecting the viewport below its top edge. When the
            // edge sits in inter-row spacing, the next row gets a small negative
            // offset so the exact gap is reproduced on restore.
            let candidate = rowFrames
                .filter { $0.value.height > 0 && $0.value.maxY > top + 1 }
                .min { $0.value.minY < $1.value.minY }
            guard let candidate else { return nil }
            return ThreadTranscriptReadingAnchor(
                rowID: candidate.key,
                messageID: nil,
                rowOffset: top - candidate.value.minY,
                contentOffsetY: offset
            )
        }
    }
    #endif
}
