// SPDX-License-Identifier: MPL-2.0

import FloeCore
import SwiftUI

struct ThreadTranscriptLayout {
    let viewportFrame: CGRect
    let earlierActivityDemand: UInt64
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
    var readingChanged: (([String]?) -> Void)? = nil
    // Scroll geometry changes do not need to rebuild the entire timeline.
    private final class Visibility {
        var rows: [String] = []
        var interacted = false
    }
    @State private var visibility = Visibility()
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
                        rows(ThreadTranscriptLayout(viewportFrame: viewportFrame,
                                                    earlierActivityDemand: activityDemand))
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
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(latestFollow.followsLatest && !isUserScrolling && !searchIsActive ? .bottom : nil,
                                     for: .sizeChanges)
                #if FLOE_UNIFIED_MAC
                .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { ids in
                    visibility.rows = ids
                    if isUserScrolling && !latestFollow.followsLatest { readingChanged?(ids) }
                }
                #endif
                .onScrollPhaseChange { old, phase in
                    if phase == .interacting, old != .interacting { activityDemand &+= 1 }
                    isUserScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
                    #if FLOE_UNIFIED_MAC
                    if phase == .interacting { visibility.interacted = true }
                    if phase == .idle, visibility.interacted {
                        visibility.interacted = false
                        readingChanged?(latestFollow.followsLatest ? nil : visibility.rows)
                    }
                    #endif
                    if phase == .idle { followLatest(with: proxy) }
                }
                .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                    ScrollMetrics(offset: geometry.contentOffset.y,
                                  latestOffset: geometry.contentSize.height + geometry.contentInsets.bottom
                                    - geometry.containerSize.height)
                } action: { old, new in
                    var follow = latestFollow
                    follow.observe(previousOffset: old.offset, offset: new.offset, bottomDistance: new.bottomDistance,
                                   userScrolling: isUserScrolling)
                    if follow != latestFollow { latestFollow = follow }
                    showsReturnToLatest = latestFollow.isAwayFromLatest && !latestFollow.followsLatest
                    // A queue panel or a larger composer can shrink the viewport
                    // without changing the content height.
                    if old.latestOffset != new.latestOffset { followLatest(with: proxy) }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { viewportFrame = $0 }

                if showsReturnToLatest {
                    Button {
                        latestFollow.returnToLatest()
                        #if FLOE_UNIFIED_MAC
                        readingChanged?(nil)
                        #endif
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) {
                            proxy.scrollTo(latestAnchor, anchor: .bottom)
                        }
                        showsReturnToLatest = false
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .padding(.trailing, 14)
                    .padding(.bottom, 12)
                    .accessibilityLabel("chat.thread_detail_view.jump_to_latest")
                    .accessibilityHint("chat.thread_detail_view.scroll_to_the_latest_message_in")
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
                await Task.yield()
                guard !Task.isCancelled else { return }
                latestFollow.pauseFollowing()
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    proxy.scrollTo(jump.rowID, anchor: .center)
                }
                showsReturnToLatest = true
            }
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

    private func followLatest(with proxy: ScrollViewProxy) {
        guard ready, latestFollow.followsLatest, !isUserScrolling, !searchIsActive else { return }
        proxy.scrollTo(latestAnchor, anchor: .bottom)
    }
}
