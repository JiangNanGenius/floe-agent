// SPDX-License-Identifier: MPL-2.0
//
// Mac context usage ring: independent current-run observer, throttled live
// projection, and detailed usage popover aligned with iPad
// `ThreadDetailViewModel.usageSummary`. State lives entirely inside the small
// toolbar control so live usage ticks and cancellation never re-render
// `MacWorkspaceRootView` or touch another conversation's session.

import Combine
import FloeAgentRuntime
import FloeCore
import FloeModels
import Foundation
import SwiftUI

// MARK: - Pure usage projection (self-testable without SwiftUI or SQLite)

enum MacContextUsageMath {
    static func sumReported(_ values: [Int?]) -> Int? {
        let reported = values.compactMap { $0 }
        return reported.isEmpty ? nil : reported.reduce(0, +)
    }

    static func addReported(_ lhs: Int?, _ rhs: Int?) -> Int? {
        guard lhs != nil || rhs != nil else { return nil }
        return (lhs ?? 0) + (rhs ?? 0)
    }

    /// Same estimate as iPad `ComposerTokenEstimator`: CJK scalars ≈ 1 token,
    /// everything else ≈ 4 scalars per token. Always labelled as an estimate.
    static func estimateStreamedTokens(in text: String) -> Int {
        var cjkCount = 0
        var otherCount = 0
        for scalar in text.unicodeScalars {
            if (0x3400...0x9FFF).contains(scalar.value) { cjkCount += 1 }
            else { otherCount += 1 }
        }
        return cjkCount + (otherCount + 3) / 4
    }

    /// Mirrors iPad `ThreadDetailViewModel`'s `.usageChanged` accumulation.
    static func accumulate(_ usage: UsageSnapshot, into live: inout UsageSnapshot) {
        live.inputTokens += usage.inputTokens
        live.outputTokens += usage.outputTokens
        live.modelCalls += usage.modelCalls
        live.cacheReadTokens = addReported(live.cacheReadTokens, usage.cacheReadTokens)
        live.cacheWriteTokens = addReported(live.cacheWriteTokens, usage.cacheWriteTokens)
        live.reasoningTokens = addReported(live.reasoningTokens, usage.reasoningTokens)
        live.totalDurationMs = usage.totalDurationMs
        live.timeToFirstTokenMs = usage.timeToFirstTokenMs
        live.tokensPerSecond = usage.tokensPerSecond
        if let cost = usage.costEstimate {
            live.costEstimate = (live.costEstimate ?? 0) + cost
        }
    }

    /// Exact field equality between a live `.usageChanged` snapshot and the
    /// `RunUsageRecord` persisted from the same provider usage report.
    static func usage(_ usage: UsageSnapshot, matches record: RunUsageRecord) -> Bool {
        let speedMatches: Bool
        switch (usage.tokensPerSecond, record.tokensPerSecond) {
        case (nil, nil): speedMatches = true
        case (let lhs?, let rhs?): speedMatches = lhs == rhs || (lhs.isNaN && rhs.isNaN)
        default: speedMatches = false
        }
        return usage.inputTokens == record.inputTokens
            && usage.outputTokens == record.outputTokens
            && usage.cacheReadTokens == record.cacheReadTokens
            && usage.cacheWriteTokens == record.cacheWriteTokens
            && usage.reasoningTokens == record.reasoningTokens
            && usage.totalDurationMs == record.totalDurationMs
            && usage.timeToFirstTokenMs == record.timeToFirstTokenMs
            && speedMatches
    }

    /// iPad `ThreadDetailViewModel.usageSummary` semantics over existing
    /// `RunUsageRecord` rows plus the in-flight live snapshot.
    ///
    /// - While `isRunning == true`, `records` is the baseline read before the
    ///   observed events and `liveUsage` holds post-baseline calls only.
    /// - When `isRunning == false`, `records` is the authoritative final store
    ///   read and live accumulators are ignored (never double counted).
    /// - With a known window and no usage yet, returns a zero-token summary so
    ///   the ring renders an empty track instead of waiting for a click.
    static func summary(
        contextWindowTokens: Int,
        records: [RunUsageRecord],
        isRunning: Bool,
        liveUsage: UsageSnapshot = UsageSnapshot(),
        latestUsage: UsageSnapshot = UsageSnapshot(),
        streamedText: String = ""
    ) -> ThreadUsageSummary? {
        guard contextWindowTokens > 0 else { return nil }
        let persistedInput = records.reduce(0) { $0 + $1.inputTokens }
        let persistedOutput = records.reduce(0) { $0 + $1.outputTokens }
        let persistedCacheRead = sumReported(records.map(\.cacheReadTokens))
        let persistedCacheWrite = sumReported(records.map(\.cacheWriteTokens))
        let persistedReasoning = sumReported(records.map(\.reasoningTokens))
        let streamedEstimate = estimateStreamedTokens(in: streamedText)
        let currentOutput = max(liveUsage.outputTokens, streamedEstimate)
        let input = isRunning ? persistedInput + liveUsage.inputTokens : persistedInput
        let output = isRunning ? persistedOutput + currentOutput : persistedOutput
        guard input + output > 0 || !records.isEmpty else {
            return ThreadUsageSummary(
                inputTokens: 0, outputTokens: 0, contextTokens: 0,
                contextWindowTokens: contextWindowTokens, isEstimatedLive: false
            )
        }
        let currentContext = max(
            records.last.map {
                $0.inputTokens + $0.outputTokens
                    + ($0.cacheReadTokens ?? 0) + ($0.cacheWriteTokens ?? 0)
            } ?? 0,
            isRunning
                ? latestUsage.inputTokens + max(latestUsage.outputTokens, streamedEstimate)
                    + (latestUsage.cacheReadTokens ?? 0) + (latestUsage.cacheWriteTokens ?? 0)
                : 0
        )
        return ThreadUsageSummary(
            inputTokens: input,
            outputTokens: output,
            contextTokens: currentContext,
            contextWindowTokens: contextWindowTokens,
            isEstimatedLive: isRunning && streamedEstimate > liveUsage.outputTokens,
            cacheReadTokens: addReported(persistedCacheRead, isRunning ? liveUsage.cacheReadTokens : nil),
            cacheWriteTokens: addReported(persistedCacheWrite, isRunning ? liveUsage.cacheWriteTokens : nil),
            reasoningTokens: addReported(persistedReasoning, isRunning ? liveUsage.reasoningTokens : nil),
            tokensPerSecond: isRunning
                ? latestUsage.tokensPerSecond
                : records.compactMap(\.tokensPerSecond).last,
            timeToFirstTokenMs: isRunning
                ? latestUsage.timeToFirstTokenMs
                : records.compactMap(\.timeToFirstTokenMs).last,
            totalDurationMs: isRunning
                ? latestUsage.totalDurationMs
                : records.compactMap(\.totalDurationMs).last
        )
    }
}

/// Reconciles `.usageChanged` events buffered between `handle.events()`
/// subscription and the initial `runUsage` SQLite read.
///
/// `ConversationRunService` yields `.usageChanged` immediately before writing
/// the matching `RunUsageRecord` (`recordedAt = Date()`). Subscribing first and
/// capturing `subscribedAt` before `handle.events()` guarantees that any record
/// persisted before subscription (`recordedAt < subscribedAt`) cannot have an
/// event in our stream, while any record written after subscription has both a
/// row and a buffered event. Matching one row per event (multiset semantics)
/// counts every model call exactly once across the attach boundary.
struct MacUsageBoundaryReconciler: Sendable {
    private var pending: [RunUsageRecord]

    init(records: [RunUsageRecord], subscribedAt: Date) {
        self.pending = records.filter { $0.recordedAt >= subscribedAt }
    }

    /// `true` means the event is already included in the baseline rows;
    /// `false` means it is a new post-baseline call and must be accumulated.
    mutating func isDuplicate(_ usage: UsageSnapshot) -> Bool {
        guard let index = pending.firstIndex(where: { MacContextUsageMath.usage(usage, matches: $0) }) else {
            return false
        }
        pending.remove(at: index)
        return true
    }
}

/// Trailing-edge live publish gate. Stream deltas only mark state dirty; at
/// most one snapshot refresh + `@Published` update runs per `interval`.
struct MacContextUsageThrottle: Sendable {
    let interval: Duration
    private(set) var lastPublishedAt: ContinuousClock.Instant?
    private(set) var needsSnapshot = false
    private(set) var isScheduled = false

    init(interval: Duration = .milliseconds(250)) {
        self.interval = interval
    }

    /// Marks live state dirty. Returns the timer delay when a new flush must
    /// be armed, or `nil` when a pending flush will already consume the flag.
    mutating func markDirty(needsSnapshot: Bool, at now: ContinuousClock.Instant) -> Duration? {
        self.needsSnapshot = self.needsSnapshot || needsSnapshot
        guard !isScheduled else { return nil }
        isScheduled = true
        guard let lastPublishedAt else { return .zero }
        let elapsed = lastPublishedAt.duration(to: now)
        return elapsed >= interval ? .zero : interval - elapsed
    }

    /// Consumes the pending flags when the timer fires. Returns whether a
    /// runtime snapshot read is needed before publishing.
    mutating func beginFlush() -> Bool {
        isScheduled = false
        defer { needsSnapshot = false }
        return needsSnapshot
    }

    mutating func recordPublished(at now: ContinuousClock.Instant) {
        lastPublishedAt = now
    }

    mutating func reset() {
        lastPublishedAt = nil
        needsSnapshot = false
        isScheduled = false
    }
}

// MARK: - Independent current-run observer

@MainActor
final class MacContextUsageModel: ObservableObject {
    @Published private(set) var summary: ThreadUsageSummary?
    @Published private(set) var isRunning = false
    @Published private(set) var isSettledEstimate = false
    @Published private(set) var modelName: String?

    private var generation: UInt64 = 0
    private var publishTask: Task<Void, Never>?
    private var throttle = MacContextUsageThrottle()
    private var activeConversationID: UUID?
    private var activeTarget: HostAgentWorkspace.ContextUsageTarget?
    private var didSettleCurrentRun = false
    private var lastSettled: (target: HostAgentWorkspace.ContextUsageTarget, summary: ThreadUsageSummary, isEstimate: Bool)?

    private var baselineRecords: [RunUsageRecord] = []
    private var reconciler = MacUsageBoundaryReconciler(records: [], subscribedAt: .distantFuture)
    private var liveUsage = UsageSnapshot()
    private var latestUsage = UsageSnapshot()
    private var streamedTail = ""

    deinit {
        publishTask?.cancel()
    }

    /// Binds to the conversation's current run. Cancels and fences every
    /// in-flight read or throttled flush from a previously observed run.
    func observe(workspace: HostAgentWorkspace, conversationID: UUID) async {
        let switchingConversation = activeConversationID != conversationID
        stop()
        if switchingConversation { lastSettled = nil }
        activeConversationID = conversationID
        let token = generation
        summary = nil
        guard !Task.isCancelled,
              let session = workspace.contextUsageSession(for: conversationID) else {
            modelName = nil
            return
        }
        activeTarget = session.target
        modelName = session.target.modelName

        // `liveRuns` teardown republishes `isSending == false` right after
        // `.terminal`; skip a duplicate SQLite read only when this exact run
        // already completed a successful final read in this same selection.
        if !session.target.isRunning, let lastSettled, lastSettled.target == session.target {
            summary = lastSettled.summary
            isRunning = false
            isSettledEstimate = lastSettled.isEstimate
            return
        }

        await runObservation(session: session, workspace: workspace, generation: token)
    }

    /// Cancels timers and invalidates late callbacks without publishing to
    /// `HostAgentWorkspace` or any ancestor view.
    func stop() {
        generation &+= 1
        publishTask?.cancel()
        publishTask = nil
        throttle.reset()
        activeTarget = nil
        didSettleCurrentRun = false
        baselineRecords = []
        reconciler = MacUsageBoundaryReconciler(records: [], subscribedAt: .distantFuture)
        liveUsage = UsageSnapshot()
        latestUsage = UsageSnapshot()
        streamedTail = ""
        isRunning = false
        isSettledEstimate = false
    }

    private func isCurrent(_ token: UInt64, target: HostAgentWorkspace.ContextUsageTarget) -> Bool {
        !Task.isCancelled && token == generation && activeTarget == target
    }

    private func runObservation(
        session: HostAgentWorkspace.ContextUsageSession,
        workspace: HostAgentWorkspace,
        generation token: UInt64
    ) async {
        let target = session.target
        guard let handle = session.handle, target.isRunning else {
            let records = await workspace.readPersistedContextUsage(for: target)
            guard isCurrent(token, target: target) else { return }
            baselineRecords = records ?? []
            didSettleCurrentRun = records != nil
            publishNow(running: false)
            return
        }

        // Subscribe before reading the snapshot and persisted baseline so an
        // event arriving at the attach boundary is buffered, never lost.
        let subscribedAt = Date()
        let stream = handle.events()
        let initialSnapshot = await handle.snapshot()
        guard isCurrent(token, target: target) else { return }
        let records = await workspace.readPersistedContextUsage(for: target)
        guard isCurrent(token, target: target) else { return }

        baselineRecords = records ?? []
        reconciler = MacUsageBoundaryReconciler(records: baselineRecords, subscribedAt: subscribedAt)
        streamedTail = initialSnapshot?.assistantTextTail ?? ""
        if initialSnapshot?.isTerminal == true {
            isRunning = true
            await finishObservation(session: session, workspace: workspace, generation: token)
            return
        }

        didSettleCurrentRun = false
        publishNow(running: true)

        for await event in stream {
            guard isCurrent(token, target: target) else { return }
            switch event {
            case .harness(.usageChanged(let usage)):
                if !reconciler.isDuplicate(usage) {
                    MacContextUsageMath.accumulate(usage, into: &liveUsage)
                }
                latestUsage = usage
                schedulePublish(session: session, workspace: workspace, generation: token, needsSnapshot: false)
            case .harness(.answerDelta), .harness(.reasoningDelta),
                 .harness(.stateChanged), .harness(.livenessChanged),
                 .harness(.toolLifecycle), .harness(.userInputConsumed):
                schedulePublish(session: session, workspace: workspace, generation: token, needsSnapshot: true)
            case .harness(.terminal), .ended, .startFailed:
                await finishObservation(session: session, workspace: workspace, generation: token)
                return
            default:
                continue
            }
        }
        // Multicast channel closed without a terminal event: reconcile once
        // from durable storage rather than treating stream end as success.
        if isCurrent(token, target: target) {
            await finishObservation(session: session, workspace: workspace, generation: token)
        }
    }

    private func finishObservation(
        session: HostAgentWorkspace.ContextUsageSession,
        workspace: HostAgentWorkspace,
        generation token: UInt64
    ) async {
        guard !didSettleCurrentRun else { return }
        didSettleCurrentRun = true
        publishTask?.cancel()
        publishTask = nil
        throttle.reset()
        let records = await workspace.readPersistedContextUsage(for: session.target)
        guard isCurrent(token, target: session.target) else { return }
        if let records {
            baselineRecords = records
            liveUsage = UsageSnapshot()
            latestUsage = UsageSnapshot()
            streamedTail = ""
            publishNow(running: false)
        } else {
            // Transient final-read failure: keep the live totals already
            // received rather than dropping the last call from the display.
            summary = MacContextUsageMath.summary(
                contextWindowTokens: session.target.contextWindowTokens,
                records: baselineRecords,
                isRunning: true,
                liveUsage: liveUsage,
                latestUsage: latestUsage,
                streamedText: streamedTail
            )
            isRunning = false
            isSettledEstimate = baselineRecords.last?.isEstimated ?? false
        }
    }

    private func schedulePublish(
        session: HostAgentWorkspace.ContextUsageSession,
        workspace: HostAgentWorkspace,
        generation token: UInt64,
        needsSnapshot: Bool
    ) {
        guard !didSettleCurrentRun,
              let delay = throttle.markDirty(needsSnapshot: needsSnapshot, at: .now) else { return }
        publishTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, self.isCurrent(token, target: session.target) else { return }
            await self.flush(session: session, workspace: workspace, generation: token)
        }
    }

    private func flush(
        session: HostAgentWorkspace.ContextUsageSession,
        workspace: HostAgentWorkspace,
        generation token: UInt64
    ) async {
        let wantsSnapshot = throttle.beginFlush()
        if wantsSnapshot, let handle = session.handle {
            let snapshot = await handle.snapshot()
            guard isCurrent(token, target: session.target) else { return }
            if let snapshot {
                streamedTail = snapshot.assistantTextTail
                if snapshot.isTerminal {
                    await finishObservation(session: session, workspace: workspace, generation: token)
                    return
                }
            }
        }
        guard !didSettleCurrentRun else { return }
        publishNow(running: true)
    }

    private func publishNow(running: Bool) {
        summary = MacContextUsageMath.summary(
            contextWindowTokens: activeTarget?.contextWindowTokens ?? 0,
            records: baselineRecords,
            isRunning: running,
            liveUsage: liveUsage,
            latestUsage: latestUsage,
            streamedText: streamedTail
        )
        isRunning = running
        isSettledEstimate = !running && (baselineRecords.last?.isEstimated ?? false)
        throttle.recordPublished(at: .now)
        if !running, didSettleCurrentRun, let summary, let activeTarget {
            lastSettled = (activeTarget, summary, isSettledEstimate)
        }
    }
}

// MARK: - Toolbar ring + detailed popover

/// Self-contained context usage control for `MacWorkspaceRootView.headerActions`.
/// Owns its observer, popover state and dismissal fencing; the root view only
/// supplies the workspace and destination conversation ID.
struct MacContextUsageView: View {
    @ObservedObject var workspace: HostAgentWorkspace
    let conversationID: UUID

    @StateObject private var model = MacContextUsageModel()
    @State private var showsDetails = false
    @State private var presentedConversationID: UUID?

    /// Lifecycle-only identity. None of these fields change on token deltas,
    /// so `.task(id:)` fires only on navigation, hydration, run start and run
    /// settlement — never on streaming chunks.
    private struct ObservationKey: Equatable {
        let conversationID: UUID
        let selectedID: UUID?
        let liveRunID: UUID?
        let runID: UUID?
        let selection: UUID
        let isLoadingHistory: Bool
        let isSending: Bool
    }

    private var observationKey: ObservationKey {
        ObservationKey(
            conversationID: conversationID,
            selectedID: workspace.selectedID,
            liveRunID: workspace.transcriptLiveRunID,
            runID: workspace.contextUsageSession(for: conversationID)?.target.runID,
            selection: workspace.draftSelectionID,
            isLoadingHistory: workspace.isLoadingHistory,
            isSending: workspace.isSending
        )
    }

    private var detailsPresented: Binding<Bool> {
        Binding(
            get: { showsDetails && presentedConversationID == conversationID },
            set: { newValue in
                showsDetails = newValue
                if newValue { presentedConversationID = conversationID }
            }
        )
    }

    var body: some View {
        Button {
            if !showsDetails { presentedConversationID = conversationID }
            showsDetails.toggle()
        } label: {
            ContextUsageRing(fraction: model.summary?.contextFraction ?? 0)
                .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(MacContextUsageText.t("上下文用量", "Context Usage"))
        .accessibilityValue(accessibilityValue)
        .help(MacContextUsageText.t("上下文用量", "Context Usage"))
        .accessibilityIdentifier("workspace.contextUsage.ring")
        .popover(isPresented: detailsPresented, arrowEdge: .bottom) {
            MacContextUsageDetailsView(
                summary: model.summary,
                isRunning: model.isRunning,
                isSettledEstimate: model.isSettledEstimate,
                modelName: model.modelName
            )
        }
        .task(id: observationKey) {
            await model.observe(workspace: workspace, conversationID: conversationID)
        }
        .onChange(of: conversationID) { _, _ in
            showsDetails = false
            presentedConversationID = nil
        }
        .onChange(of: workspace.selectedID) { _, selected in
            if selected != conversationID {
                showsDetails = false
                presentedConversationID = nil
            }
        }
        .onDisappear {
            showsDetails = false
            presentedConversationID = nil
            model.stop()
        }
    }

    private var accessibilityValue: String {
        guard let usage = model.summary else {
            return MacContextUsageText.t("正在读取", "Loading")
        }
        guard usage.contextTokens > 0 else {
            return MacContextUsageText.t("等待首次响应", "Waiting for first response")
        }
        return "\(TokenUnitFormatter.string(usage.contextTokens)) / \(TokenUnitFormatter.string(usage.contextWindowTokens))"
    }
}

private struct MacContextUsageDetailsView: View {
    let summary: ThreadUsageSummary?
    let isRunning: Bool
    let isSettledEstimate: Bool
    let modelName: String?

    private let columns = [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Label(MacContextUsageText.t("上下文窗口", "Context Window"), systemImage: "circle.dotted")
                    .font(.headline)
                if let modelName, !modelName.isEmpty {
                    Text(verbatim: modelName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if let summary {
                Text("\(summary.contextTokens > 0 ? TokenUnitFormatter.string(summary.contextTokens) : "—") / \(TokenUnitFormatter.string(summary.contextWindowTokens))")
                    .font(.title3.monospacedDigit().weight(.semibold))
                if summary.contextTokens > 0 {
                    ProgressView(value: summary.contextFraction)
                        .tint(summary.contextFraction > 0.85 ? FloeTheme.pending : FloeTheme.primary)
                    HStack(spacing: 6) {
                        Text(MacContextUsageText.t(
                            "本轮输入 \(TokenUnitFormatter.string(summary.inputTokens)) · 输出 \(TokenUnitFormatter.string(summary.outputTokens))",
                            "This turn: \(TokenUnitFormatter.string(summary.inputTokens)) in · \(TokenUnitFormatter.string(summary.outputTokens)) out"
                        ))
                        if summary.isEstimatedLive {
                            Text(MacContextUsageText.t("实时估算", "Live estimate"))
                                .foregroundStyle(.tertiary)
                        } else if isSettledEstimate {
                            Text(MacContextUsageText.t("估算", "Estimated"))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .font(FloeTheme.Typography.metadata)
                    .foregroundStyle(.secondary)

                    Divider()
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                        metric(
                            title: MacContextUsageText.t("缓存命中率", "Cache Hit Rate"),
                            value: percent(summary.cacheHitRate),
                            detail: cacheDetail(summary)
                        )
                        metric(
                            title: MacContextUsageText.t("推理 Tokens", "Reasoning Tokens"),
                            value: reported(summary.reasoningTokens)
                        )
                        metric(
                            title: MacContextUsageText.t("生成速度", "Generation Speed"),
                            value: speed(summary.tokensPerSecond)
                        )
                        metric(
                            title: MacContextUsageText.t("首字延迟", "First Token"),
                            value: duration(summary.timeToFirstTokenMs)
                        )
                        metric(
                            title: MacContextUsageText.t("总耗时", "Total Duration"),
                            value: duration(summary.totalDurationMs)
                        )
                        metric(
                            title: MacContextUsageText.t("累计 Tokens", "Total Tokens"),
                            value: TokenUnitFormatter.string(summary.totalTokens)
                        )
                    }
                } else {
                    Text(isRunning
                         ? MacContextUsageText.t("正在生成，等待模型返回用量…", "Generating; waiting for model usage…")
                         : MacContextUsageText.t("首次模型响应后显示缓存、推理与速度。", "Cache, reasoning and speed appear after the first model response."))
                        .font(FloeTheme.Typography.metadata)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(MacContextUsageText.t("正在读取用量…", "Loading usage…"))
                        .font(FloeTheme.Typography.metadata)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.contextUsage.details")
    }

    private func metric(title: String, value: String, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.callout.monospacedDigit().weight(.medium))
                .lineLimit(1)
            if let detail {
                Text(verbatim: detail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private func reported(_ value: Int?) -> String {
        value.map { TokenUnitFormatter.string($0) } ?? FloeL10n.l("settings.usage_statistics_view.not_reported")
    }

    private func percent(_ value: Double?) -> String {
        value.map { $0.formatted(.percent.precision(.fractionLength(1))) }
            ?? FloeL10n.l("settings.usage_statistics_view.not_reported")
    }

    private func speed(_ value: Double?) -> String {
        value.map {
            FloeL10n.plural(
                "settings.usage_statistics_view.fragments_sec",
                count: Int($0.rounded()),
                $0.formatted(.number.precision(.fractionLength(1)))
            )
        } ?? FloeL10n.l("settings.usage_statistics_view.not_reported")
    }

    private func duration(_ value: Int?) -> String {
        value.map {
            "\((Double($0) / 1_000).formatted(.number.precision(.fractionLength(2))))s"
        } ?? FloeL10n.l("settings.usage_statistics_view.not_reported")
    }

    private func cacheDetail(_ summary: ThreadUsageSummary) -> String? {
        guard summary.cacheReadTokens != nil || summary.cacheWriteTokens != nil else { return nil }
        let read = summary.cacheReadTokens.map { TokenUnitFormatter.string($0) } ?? "—"
        let write = summary.cacheWriteTokens.map { TokenUnitFormatter.string($0) } ?? "—"
        return MacContextUsageText.t("读 \(read) · 写 \(write)", "Read \(read) · Write \(write)")
    }
}

/// EN / zh-CN inline strings following the Mac host `MacPermissionsText`
/// convention (also honours an in-app `FloeL10n` language override).
private enum MacContextUsageText {
    static func t(_ zh: String, _ en: String) -> String {
        FloeL10n.isChinese ? zh : en
    }
}
