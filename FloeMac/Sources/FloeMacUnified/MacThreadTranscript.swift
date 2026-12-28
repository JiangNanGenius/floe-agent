// SPDX-License-Identifier: MPL-2.0

import AppKit
import FloeAgentRuntime
import FloeCore
import FloeMarkdown
import FloeModels
import FloePersistence
import SwiftUI

/// Connects the shared iPad transcript to the native Mac workspace and its
/// attachment picker, permissions, and composer draft.
struct MacThreadTranscript: View {
    @ObservedObject var workspace: HostAgentWorkspace
    let conversationID: UUID?
    let searchText: String
    let searchIsActive: Bool
    let focusedMessageID: UUID?
    let requestedMessageID: UUID?
    let openAttachment: (PersistedMessage, AttachmentChipItem) -> Void
    let hasDraft: () -> Bool
    let reuseMessage: (String) -> Void
    let retryPlan: (PlanConfirmationSnapshot) -> (() -> Void)?
    let handleSearchResult: ((UUID, UUID) -> Void)?
    #if FLOE_UNIFIED_MAC
    var truncatedAnswers: MacTruncatedAnswerContinuationModel? = nil
    var continueTruncatedAnswer: (@MainActor (UUID, UUID?) async throws -> Bool)? = nil
    #endif

    @State private var childRoute: ChildRoute?
    private struct ChildRoute: Identifiable {
        let id = UUID()
        let owner: UUID
        let recordID: UUID?
    }
    @State private var childRecords: [ChildRunRecord] = []
    private func relatedChild(_ event: RunEventRecord) -> ChildRunRecord? {
        guard !childRecords.isEmpty else { return nil }
        let payload = ThreadEventPayload.decode(event.payloadJSON)
        return ThreadRunScopedResolution.child(callID: payload["callID"] ?? payload["id"],
                                               parentRunID: event.runID, in: childRecords)
    }
    private func openChild(_ child: ChildRunRecord?) {
        guard let conversationID, conversationID == workspace.selectedID,
              child == nil || child?.conversationID == conversationID else { return }
        childRoute = ChildRoute(owner: conversationID, recordID: child?.id)
    }

    @State private var jump: ThreadTranscriptJump?
    @State private var unavailableResult = false
    // Reuse settled projections only after comparing the complete, current
    // persisted inputs. Never retain a window, view, draft, or approval callback.
    @MainActor final class RecentProjections {
        private var entries: [(UUID,ProjectionCache)] = []
        func keep(_ ids:Set<UUID>) { entries.removeAll { !ids.contains($0.0) } }
        func forOwner(_ id:UUID?) -> ProjectionCache {
            guard let id else { return ProjectionCache() }
            if entries.last?.0 == id, let value = entries.last { return value.1 }
            let result: ProjectionCache
            if let existing = entries.firstIndex(where: { $0.0 == id }) {
                result = entries.remove(at:existing).1
            } else { result = ProjectionCache() }
            entries.removeAll { !$0.1.cacheable }
            if entries.count >= 4 { entries.removeFirst() }
            entries.append((id,result))
            return result
        }
    }
    private var projection: ProjectionCache { workspace.recentTranscripts.forOwner(conversationID) }
    #if FLOE_UNIFIED_MAC
    @State private var readingRequest: ThreadTranscriptReadingRequest?
    @State private var readingCapture = ThreadTranscriptReadingCapture()
    @State private var preSearchAnchor: ThreadTranscriptReadingAnchor?
    @State private var restoreTask: Task<Void, Never>?
    #endif

    private var query: ConversationSearchQuery { .init(raw: searchIsActive ? searchText : "") }

    var body: some View {
        let snapshot = projection.read(workspace)
        Group {
            if snapshot.items.isEmpty, workspace.pendingPrompt == nil, !workspace.isSending,
               workspace.isReady, !workspace.isLoadingHistory, !workspace.hasEarlierMessages, !searchIsActive {
                emptyContent
            } else {
                transcript(items: snapshot.items, rowIDs: snapshot.rowIDs, decisions: snapshot.decisions)
            }
        }
        .environment(\.macReadingCache, workspace.readingCache)
        .modifier(MacAnswerPlaybackLifecycle(workspace: workspace, owner: conversationID))
        .onReceive(workspace.childSubagents.$presentedChildren) { _ in
            let records = workspace.childSubagents.presentedRecords.filter { $0.conversationID == conversationID }
            if records != childRecords { childRecords = records }
        }
        .onChange(of: conversationID) { childRoute = nil; childRecords = [] }
        .sheet(item: $childRoute) { route in
            if route.owner == workspace.selectedID, route.owner == conversationID {
                MacChildTranscriptSheet(controller: workspace.childSubagents, owner: route.owner, recordID: route.recordID)
            }
        }
        .task(id: workspace.isLoadingHistory) {
            #if FLOE_UNIFIED_MAC
            guard !workspace.isLoadingHistory, !searchIsActive, requestedMessageID == nil, focusedMessageID == nil,
                  let conversationID, workspace.selectedID == conversationID else { return }
            let selection = workspace.draftSelectionID
            restoreTask?.cancel()
            restoreTask = Task { @MainActor in
                await restoreSavedReading(in: conversationID, selection: selection)
            }
            #else
            guard !workspace.isLoadingHistory, !searchIsActive, requestedMessageID == nil, focusedMessageID == nil,
                  let conversationID, workspace.selectedID == conversationID,
                  let anchor = workspace.readingPosition(in: conversationID) else { return }
            let selection = workspace.draftSelectionID
            await Task.yield()
            guard !Task.isCancelled, workspace.draftSelectionID == selection else { return }
            _ = moveToMessage(anchor)
            #endif
        }
        .safeAreaInset(edge: .bottom, spacing: 4) {
            if let approval = workspace.pendingApproval {
                MacWorkspaceApprovalView(workspace: workspace, approval: approval)
                    .frame(maxWidth: 720)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .background(FloeTheme.readingSurface)
            }
        }
        .task(id: workspace.isLoadingHistory ? nil : requestedMessageID) {
            #if FLOE_UNIFIED_MAC
            if requestedMessageID != nil { restoreTask?.cancel() }
            #endif
            guard !workspace.isLoadingHistory, let requestedMessageID, let conversationID else { return }
            unavailableResult = false
            let visible = await workspace.revealMessage(requestedMessageID, in: conversationID)
            guard !Task.isCancelled, workspace.selectedID == conversationID else { return }
            if visible && moveToMessage(requestedMessageID) {
                handleSearchResult?(conversationID, requestedMessageID)
            } else {
                unavailableResult = true
            }
        }
        .onChange(of: focusedMessageID) { _, id in
            #if FLOE_UNIFIED_MAC
            if id != nil { restoreTask?.cancel() }
            #endif
            guard let id else { return }
            unavailableResult = false
            _ = moveToMessage(id)
        }
        #if FLOE_UNIFIED_MAC
        .onChange(of: searchIsActive) { wasActive, isActive in
            restoreTask?.cancel()
            if isActive, !wasActive {
                // Explicit search wins: snapshot the exact pre-search viewport
                // before any hit jump moves the scroll view.
                guard let conversationID, workspace.selectedID == conversationID, !workspace.isLoadingHistory else {
                    preSearchAnchor = nil
                    return
                }
                if let live = readingCapture.anchor() {
                    let resolved = resolveMessage(in: live)
                    preSearchAnchor = resolved
                    workspace.rememberReadingAnchor(resolved, in: conversationID, selection: workspace.draftSelectionID)
                } else {
                    preSearchAnchor = nil
                }
            } else if wasActive, !isActive {
                // Exiting find returns to the exact pre-search viewport rather
                // than staying on the last hit or jumping to the latest reply.
                guard let conversationID, workspace.selectedID == conversationID, !workspace.isLoadingHistory else { return }
                if var anchor = preSearchAnchor {
                    anchor.rowID = relocateRowID(for: anchor)
                    readingRequest = ThreadTranscriptReadingRequest(target: .anchor(anchor))
                } else {
                    readingRequest = ThreadTranscriptReadingRequest(target: .latest)
                }
            }
        }
        .onDisappear {
            restoreTask?.cancel()
            flushReadingPosition()
        }
        #endif
        .overlay(alignment: .top) {
            if unavailableResult, let requestedMessageID, let conversationID {
                HStack {
                    Text("mac.workspace.searchResultUnavailable")
                    Button {
                        unavailableResult = false
                        handleSearchResult?(conversationID, requestedMessageID)
                    } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel(Text("mac.workspace.dismissSearchNotice"))
                }
                .font(.caption).padding(6).background(.regularMaterial, in: Capsule())
            }
        }
    }

    private func transcript(items: [ThreadTimelineItem], rowIDs: [String], decisions: [ToolDecisionAnnotation]) -> some View {
        let liveRun = workspace.transcriptRuns.first { $0.id == workspace.transcriptLiveRunID }
        // The shared viewport follows size changes and preserves user scroll.
        // Request a structural scroll only when a live row appears/disappears.
        let updates = ThreadTranscriptUpdates(textBytes: workspace.hasLiveAnswer ? 1 : 0,
            reasoningBytes: workspace.hasLiveReasoning ? 1 : 0,
            eventCount: workspace.transcriptEventsByRun.values.reduce(0) { $0 + $1.count },
            messageCount: workspace.messages.count, isRunning: workspace.isSending)
        #if FLOE_UNIFIED_MAC
        return ThreadTranscriptViewport(
            ready: !workspace.isLoadingHistory, searchIsActive: searchIsActive, jump: jump,
            updates: updates, firstRowID: items.first?.id, hasEarlierMessages: workspace.hasEarlierMessages,
            loadingEarlierMessages: workspace.isLoadingEarlierMessages || workspace.isTerminating,
            maximumLineWidth: 824,
            hasEarlierActivityRows: items.contains { if case .earlierEvents = $0 { true } else { false } },
            readingAnchorChanged: { [selection = workspace.draftSelectionID] anchor in
                guard let conversationID, !searchIsActive, requestedMessageID == nil, focusedMessageID == nil else { return }
                workspace.rememberReadingAnchor(anchor.map { resolveMessage(in: $0) },
                                                in: conversationID, selection: selection)
            },
            readingRequest: readingRequest,
            readingCapture: readingCapture,
            loadEarlier: loadEarlierPage
        ) { layout in
            viewportRows(items: items, rowIDs: rowIDs, decisions: decisions, liveRun: liveRun, layout: layout)
        }
        #else
        return ThreadTranscriptViewport(
            ready: !workspace.isLoadingHistory, searchIsActive: searchIsActive, jump: jump,
            updates: updates, firstRowID: items.first?.id, hasEarlierMessages: workspace.hasEarlierMessages,
            loadingEarlierMessages: workspace.isLoadingEarlierMessages || workspace.isTerminating,
            maximumLineWidth: 824,
            readingChanged: { [selection = workspace.draftSelectionID] visible in
                guard let conversationID, !searchIsActive, requestedMessageID == nil else { return }
                var position: UUID?
                if let visible {
                    let ids = Set(visible)
                    for item in items where ids.contains(item.id) {
                        switch item {
                        case .userMessage(let message): position = message.id
                        case .assistantMessage(_, let suffix, _): position = projection.savedMessage(suffix)?.id
                        default: break
                        }
                        if position != nil { break }
                    }
                    guard position != nil else { return }
                }
                workspace.rememberReadingPosition(position, in: conversationID, selection: selection)
            },
            loadEarlier: loadEarlierPage
        ) { layout in
            viewportRows(items: items, rowIDs: rowIDs, decisions: decisions, liveRun: liveRun, layout: layout)
        }
        #endif
    }

    private func loadEarlierPage() async -> Bool {
        let first = workspace.messages.first?.id
        await workspace.loadEarlierMessages()
        return workspace.selectedID == conversationID && workspace.messages.first?.id != first
    }

    @ViewBuilder private func viewportRows(items: [ThreadTimelineItem], rowIDs: [String],
                                          decisions: [ToolDecisionAnnotation], liveRun: RunRecord?,
                                          layout: ThreadTranscriptLayout) -> some View {
        ThreadTimelineRows(items: items, rowIDs: rowIDs, isRunning: workspace.isSending) { item in
            row(item, layout: layout, decisions: decisions, liveRun: liveRun)
        }
        if let prompt = workspace.pendingPrompt { UserMessageBubble(text: prompt) }
        if workspace.isSending && liveRun == nil {
            if workspace.hasLiveReasoning { LiveReasoning(workspace: workspace) }
            if workspace.hasLiveAnswer { LiveAnswer(workspace: workspace, owner: conversationID) }
            else if workspace.pendingApproval == nil { ModelResponseWaitingView() }
        }
    }

    private func moveToMessage(_ id: UUID) -> Bool {
        guard let rowID = ThreadTimelineMessageLocation.rowID(for: id, items: projection.read(workspace).items,
            messages: workspace.messages, eventsByRun: workspace.transcriptEventsByRun) else { return false }
        jump = ThreadTranscriptJump(rowID: rowID)
        #if FLOE_MAC_HOST_SMOKE
        HostAgentWorkspaceView.smokeLocatedMessageID = id
        #endif
        return true
    }

    #if FLOE_UNIFIED_MAC
    private func restoreSavedReading(in conversationID: UUID, selection: UUID) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && workspace.draftSelectionID == selection
                && workspace.selectedID == conversationID && !workspace.isLoadingHistory
                && !searchIsActive && requestedMessageID == nil && focusedMessageID == nil
        }
        guard isCurrent() else { return }
        if var saved = workspace.readingAnchor(in: conversationID), !saved.rowID.isEmpty {
            if let messageID = saved.messageID, !workspace.messages.contains(where: { $0.id == messageID }) {
                _ = await workspace.revealMessage(messageID, in: conversationID)
                guard isCurrent() else { return }
            }
            saved.rowID = relocateRowID(for: saved)
            #if FLOE_MAC_HOST_SMOKE
            if let messageID = saved.messageID {
                HostAgentWorkspaceView.smokeLocatedMessageID = messageID
            }
            #endif
            readingRequest = ThreadTranscriptReadingRequest(target: .anchor(saved))
        } else if let legacyID = workspace.readingPosition(in: conversationID) {
            // Legacy ID-only anchors (including smoke-seeded positions) keep
            // the original centered jump.
            await Task.yield()
            guard isCurrent() else { return }
            _ = moveToMessage(legacyID)
        }
    }

    private func relocateRowID(for anchor: ThreadTranscriptReadingAnchor) -> String {
        let items = projection.read(workspace).items
        if items.contains(where: { $0.id == anchor.rowID }) { return anchor.rowID }
        guard let messageID = anchor.messageID else { return anchor.rowID }
        // A reply still streaming when the reader left is projected from its
        // persisted assistant message once the run finishes.
        if anchor.rowID == "live.tail",
           let origin = workspace.messages.first(where: { $0.id == messageID }),
           let runID = origin.runID,
           let reply = workspace.messages.last(where: { $0.runID == runID && $0.role == "assistant" }),
           let rowID = ThreadTimelineMessageLocation.rowID(for: reply.id, items: items,
               messages: workspace.messages, eventsByRun: workspace.transcriptEventsByRun) {
            return rowID
        }
        return ThreadTimelineMessageLocation.rowID(for: messageID, items: items,
            messages: workspace.messages, eventsByRun: workspace.transcriptEventsByRun) ?? anchor.rowID
    }

    private func resolveMessage(in anchor: ThreadTranscriptReadingAnchor) -> ThreadTranscriptReadingAnchor {
        var resolved = anchor
        resolved.messageID = projection.messageID(forRowID: anchor.rowID)
        return resolved
    }

    private func flushReadingPosition() {
        guard let conversationID, workspace.selectedID == conversationID, !workspace.isLoadingHistory,
              !searchIsActive, requestedMessageID == nil, focusedMessageID == nil,
              readingCapture.userScrolled() else { return }
        let selection = workspace.draftSelectionID
        if let live = readingCapture.anchor() {
            workspace.rememberReadingAnchor(resolveMessage(in: live), in: conversationID, selection: selection)
        } else if readingCapture.nearLatestEdge() {
            workspace.rememberReadingAnchor(nil, in: conversationID, selection: selection)
        }
    }
    #endif

    private var emptyContent: some View {
        Group {
            if conversationID == nil {
                ViewThatFits(in: .vertical) {
                    FloeWorkbenchWelcomeHeader(
                        icon: Image(nsImage: NSImage(named: "FloeBrand") ?? NSApp.applicationIconImage),
                        showsHoliday: true
                    ) {
                        Text(workspace.composerMode.prompt)
                    }
                    Text(workspace.composerMode.prompt).font(FloeTheme.Typography.title)
                    Color.clear.accessibilityHidden(true)
                }
            } else {
                ViewThatFits(in: .vertical) {
                    ContentUnavailableView {
                        Label("thread.empty", systemImage: "text.bubble")
                    } description: {
                        Text("thread.empty.hint")
                    }
                    Text("thread.empty").font(FloeTheme.Typography.title)
                    Color.clear.accessibilityHidden(true)
                }
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier(conversationID == nil ? "thread.newTask.welcome" : "thread.saved.empty")
    }

    @ViewBuilder private func row(_ item: ThreadTimelineItem, layout: ThreadTranscriptLayout,
                                 decisions: [ToolDecisionAnnotation], liveRun: RunRecord?) -> some View {
        rowContent(item, layout: layout, decisions: decisions, liveRun: liveRun)
            #if FLOE_UNIFIED_MAC
            .background {
                // `rowContent` is the top edge of `ThreadTimelineRows.datedRow`
                // (message footers sit below it), so this frame matches the
                // scroll target's top edge without wrapping or resizing rows.
                Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    layout.readingRowFrame?(item.id, frame)
                }
            }
            #endif
    }

    @ViewBuilder private func rowContent(_ item: ThreadTimelineItem, layout: ThreadTranscriptLayout,
                                        decisions: [ToolDecisionAnnotation], liveRun: RunRecord?) -> some View {
        switch item {
        case .earlierEvents(let runID):
            ThreadEarlierActivityRow(runID: runID, viewportFrame: layout.viewportFrame,
                scrollDemand: layout.earlierActivityDemand,
                hasMore: workspace.earlierEventRunIDs.contains(runID),
                loading: workspace.loadingEventRunIDs.contains(runID),
                failed: workspace.failedEarlierEventRunIDs.contains(runID),
                loadEarlier: { id in await workspace.loadEarlierEvents(runID: id) })
        case .userMessage(let message):
            userMessage(message)
        case .assistantMessage(let text, let suffix, _):
            let saved = projection.savedMessage(suffix)
            let visible = query.isEmpty ? "" : ConversationSearchText.visibleText(markdown: text)
            let ranges = query.ranges(in: visible)
            if !ranges.isEmpty {
                ThreadSearchHighlightedAssistantMessage(text: visible, ranges: ranges)
            } else {
                AssistantMessageView(text: text, allowsReadAloud: saved != nil, speechOwnerID: saved?.id,
                    attachments: saved.map { AttachmentChipItem.items(in: $0.parts) } ?? [],
                    onOpenAttachment: { item in if let saved { openAttachment(saved, item) } })
            }
            if let conversationID, projection.incompleteReplyOwners[suffix] == conversationID {
                Label(MacPermissionsText.t("回答未完成", "Answer incomplete"), systemImage: "exclamationmark.circle")
                    .font(FloeTheme.Typography.metadata)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("mac.thread.incompleteReply")
            } else if let conversationID, let saved, saved.conversationID == conversationID,
                      saved.role == "assistant", let runID = saved.runID,
                      projection.unloadedEndOwners[runID] == conversationID {
                Label(MacPermissionsText.t("本轮结束详情尚未载入。当前仅显示已保存的文字，完整性待确认。",
                    "End details haven’t loaded. The saved text shown here may be incomplete."),
                    systemImage: "info.circle")
                    .font(FloeTheme.Typography.metadata)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("mac.thread.unloadedEnd")
            }
            if let saved { syncedToolResults(saved) }
        case .event(let event):
            #if FLOE_UNIFIED_MAC
            ThreadEventView(event: event, isLive: event.runID == liveRun?.id && workspace.isSending,
                hasError: workspace.transcriptEventsByRun[event.runID, default: []].contains { $0.kind == .error },
                onRetry: retryRun(event.runID),
                onContinueAnswer: continueAnswerAction(for: event.runID),
                isContinuingAnswer: truncatedAnswers?.isContinuing(event.runID) == true,
                childRun: relatedChild(event), onOpenChild: openChild,
                conversationID: conversationID)
            #else
            ThreadEventView(event: event, isLive: event.runID == liveRun?.id && workspace.isSending,
                hasError: workspace.transcriptEventsByRun[event.runID, default: []].contains { $0.kind == .error },
                onRetry: retryRun(event.runID),
                childRun: relatedChild(event), onOpenChild: openChild,
                conversationID: conversationID)
            #endif
            if event.kind == .toolResult { outputLinks(for: [event]) }
        case .stepGroup(let events, let isLatest):
            StepGroupView(events: events, isLatest: isLatest,
                isLive: events.first?.runID == liveRun?.id && workspace.isSending,
                hasError: events.contains { $0.kind == .error },
                liveFinishedTools: settledQuestionStatuses(runID: events.first?.runID),
                pendingApprovals: workspace.pendingApproval.map { [$0.cardRequest] } ?? [],
                decisions: decisions, childRunRecords: childRecords, onOpenChild: openChild,
                conversationID: conversationID,
                approvalPresentation: { _ in nil })
            outputLinks(for: events)
        case .terminal(let event):
            #if FLOE_UNIFIED_MAC
            TerminalEventRow(event: event,
                onContinueAnswer: continueAnswerAction(for: event.runID),
                isContinuingAnswer: truncatedAnswers?.isContinuing(event.runID) == true)
            #else
            TerminalEventRow(event: event)
            #endif
        case .missingFinalMessage:
            MissingFinalMessageRow()
        case .liveReasoning:
            LiveReasoning(workspace: workspace)
        case .liveAssistantTail:
            LiveAnswer(workspace: workspace, owner: conversationID)
        case .liveThinking:
            ModelResponseWaitingView(title: RunStateLocalizer.responseWaitingTitle(for: liveRun?.state))
        case .approval:
            EmptyView() // The review stays above the composer on Mac.
        }
    }

    @ViewBuilder private func syncedToolResults(_ message: PersistedMessage) -> some View {
        let results = message.parts.filter { $0.metadata["deviceHistory.tool"] != nil }
        if !results.isEmpty {
            DisclosureGroup("mac.deviceSync.toolResults") {
                ForEach(results) { result in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: result.metadata["deviceHistory.tool"] ?? "")
                            .font(.subheadline.weight(.medium))
                        Text(verbatim: result.text ?? "")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                }
            }
            .font(.subheadline)
            .accessibilityIdentifier("thread.syncedToolResults")
        }
    }

    private func settledQuestionStatuses(runID: UUID?) -> [String: String] {
        guard let runID else { return [:] }
        return workspace.settledQuestions[runID, default: []].reduce(into: [:]) { statuses, request in
            if request.state == .settled { statuses[request.toolCallID] = "ok" }
            if request.state == .cancelled { statuses[request.toolCallID] = "cancelled" }
        }
    }

    @ViewBuilder private func userMessage(_ message: PersistedMessage) -> some View {
        if let confirmation = PlanConfirmationSnapshot.from(message: message) {
            ConfirmedPlanMessageCard(snapshot: confirmation, onRetryStart: retryPlan(confirmation))
        } else {
            let visible = query.isEmpty ? "" : ConversationSearchText.visibleText(role: "user", content: message.content)
            let ranges = query.ranges(in: visible)
            Group {
                if ranges.isEmpty {
                    UserMessageBubble(text: message.content, attachments: AttachmentChipItem.items(in: message.parts),
                        onOpenAttachment: { item in openAttachment(message, item) })
                } else {
                    ThreadSearchHighlightedUserMessage(text: visible, ranges: ranges)
                }
            }
            .contextMenu {
                if let text = CredentialMessagePart.clipboardText(message.content) {
                    Button("action.copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                    Button(LocalizedStringKey(hasDraft() ? "mac.workspace.appendMessage" : "mac.workspace.reuseMessage")) { reuseMessage(text) }
                        .disabled(workspace.isSending || workspace.isTerminating)
                }
            }
        }
        syncedToolResults(message)
        if let runID = message.runID, workspace.messages.first(where: { $0.role == "user" && $0.runID == runID })?.id == message.id,
           let questions = workspace.settledQuestions[runID], !questions.isEmpty {
            MacQuestionHistoryView(requests: questions)
        }
    }

    private func retryRun(_ id: UUID) -> (() -> Void)? {
        guard let run = workspace.continuableRun, run.id == id else { return nil }
        return { workspace.requestContinuation(run) }
    }

    #if FLOE_UNIFIED_MAC
    /// One-tap continuation of a provider-length-truncated final answer.
    /// Eligibility is re-proven from the run's durable terminal event on every
    /// render and again inside the model before the resume starts; the draft
    /// and staged attachments are deliberately never captured or mutated.
    private func continueAnswerAction(for runID: UUID) -> (() -> Void)? {
        guard let truncatedAnswers, let continueTruncatedAnswer,
              truncatedAnswers.proof(for: runID, in: conversationID, workspace: workspace) != nil else { return nil }
        return {
            truncatedAnswers.continueAnswer(runID: runID, conversationID: conversationID,
                                            workspace: workspace, resume: continueTruncatedAnswer)
        }
    }
    #endif

    @ViewBuilder private func outputLinks(for events: [RunEventRecord]) -> some View {
        if let runID = events.first?.runID, let conversationID {
            let callIDs = Set(events.compactMap { event -> String? in
                guard event.kind == .toolResult else { return nil }
                let payload = ThreadEventPayload.decode(event.payloadJSON)
                return payload["callID"] ?? payload["id"]
            })
            if let run = workspace.transcriptRuns.first(where: { $0.id == runID && $0.conversationID == conversationID }),
               events.contains(where: { $0.kind == .toolResult && $0.payloadJSON.contains("summary") }) {
                MacThreadChangeRows(workspace: workspace, run: run, events: events)
            }
            if events.contains(where: { $0.kind == .toolResult && $0.payloadJSON.contains("github.com/") }) {
                MacGitHubThreadLinks(owner: conversationID, events: events)
            }
            if !callIDs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(workspace.runToolActivity[runID, default: []]) { step in
                        if callIDs.contains(step.id), step.outputWorkspaceID == workspace.selectedConversationWorkspace?.id {
                            if let path = step.outputPath {
                                Button(path, systemImage: "doc") {
                                    workspace.withOutputFile(step) { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
                                }.help("mac.run.revealFile")
                            }
                            ForEach(step.mediaArtifacts) { artifact in
                                Button((artifact.relativePath as NSString).lastPathComponent,
                                       systemImage: artifact.mimeType.hasPrefix("video/") ? "film" : "photo") {
                                    Task {
                                        await workspace.withOutputFile(step, artifact: artifact) {
                                            NSWorkspace.shared.activateFileViewerSelecting([$0])
                                        }
                                    }
                                }
                                .help("mac.run.revealFile")
                                .accessibilityIdentifier("mac.run.artifact." + artifact.id.uuidString)
                            }
                        }
                    }
                }
                .task(id: runID) { await workspace.loadVisibleToolActivity(runID: runID, conversationID: conversationID) }
            }
        }
    }

    struct LiveAnswer: View {
        let workspace: HostAgentWorkspace
        let owner: UUID?
        var resuming = false

        /// Match the renderer's Character window, not the provider's byte budget.
        static func showsExcerpt(_ text: String) -> Bool {
            let limit = MarkdownBlockParser.maximumStreamingCharacters
            guard text.utf8.count > limit else { return false }
            return text.suffix(limit).startIndex != text.startIndex
        }

        var body: some View {
            let text = workspace.selectedID == owner ? workspace.streamedText : ""
            VStack(alignment: .leading, spacing: 4) {
                if resuming {
                    // Keep showing the latest output during the store read.
                    // Avoid creating a second Markdown renderer and scroll view.
                    Text(verbatim: String(text.suffix(640)))
                        .lineLimit(8)
                        .truncationMode(.head)
                        .accessibilityIdentifier("thread.stream.resume")
                } else {
                    AssistantMessageView(text: text, isStreaming: true, allowsReadAloud: false)
                }
                if !text.isEmpty, resuming || Self.showsExcerpt(text) {
                    Label(resuming
                        ? MacPermissionsText.t("正在载入对话，暂时预览最新内容", "Loading conversation · Latest text preview")
                        : MacPermissionsText.t("正在生成，仅预览回答末段", "Generating · Showing only the latest part"),
                        systemImage: "text.alignleft")
                        .font(FloeTheme.Typography.metadata)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("mac.thread.livePreview")
                }
            }
                #if FLOE_MAC_HOST_SMOKE
                .onChange(of: text.utf8.count, initial: true) { _, bytes in
                    if CommandLine.arguments.contains("--workbench-performance-only"),
                       workspace.selectedID == owner {
                        workspace.smokeRenderedStream = (owner, bytes)
                    }
                }
                #endif
        }
    }

    private struct LiveReasoning: View {
        let workspace: HostAgentWorkspace

        var body: some View {
            ReasoningBlockView(text: workspace.liveReasoning, isStreaming: true)
        }
    }

    @MainActor final class ProjectionCache {
        var cacheable: Bool {
            guard let key, !key.running, key.approvals.isEmpty, key.messages.count <= 96,
                  key.events.values.reduce(0, { $0 + $1.count }) <= 100 else { return false }
            return key.messages.reduce(0) { $0 + $1.content.utf8.count } <= 2 * 1024 * 1024
        }
        private struct Key: Equatable {
            let messages: [PersistedMessage]
            let runs: [RunRecord]
            let events: [UUID: [RunEventRecord]]
            let earlier: Set<UUID>
            let liveRunID: UUID?
            let running: Bool
            let hasText: Bool
            let hasReasoning: Bool
            let approvals: [PendingApproval]
        }

        private var key: Key?
        private var messageIndex: [UUID: Int] = [:]
        private(set) var incompleteReplyOwners: [String: UUID] = [:]
        private(set) var unloadedEndOwners: [UUID: UUID] = [:]

        /// A completed header alone carries neither stopReason nor a safety
        /// notice. An older cursor on an already loaded page is not this case.
        static func unloadedEnds(runs: [RunRecord], earlier: Set<UUID>,
                                 events: [UUID: [RunEventRecord]]) -> [UUID: UUID] {
            guard !earlier.isEmpty else { return [:] }
            var owners: [UUID: UUID] = [:]
            for run in runs where run.state == "completed" && run.endedAt != nil &&
                earlier.contains(run.id) && events[run.id] == nil {
                owners[run.id] = run.conversationID
            }
            return owners
        }

        /// Only annotate a visible tail with a proven run link. An error card
        /// after the text already explains the failure. Never match by time/text.
        static func incompleteReplies(_ items: [ThreadTimelineItem], runs: [RunRecord],
                                      messages: [PersistedMessage], events: [UUID: [RunEventRecord]]) -> [String: UUID] {
            var owners: [UUID: UUID] = [:]
            for run in runs where run.endedAt != nil &&
                (run.state == "failed" || run.state == "interrupted") {
                owners[run.id] = run.conversationID
            }
            guard !owners.isEmpty else { return [:] }
            var links: [UUID: UUID] = [:]
            var ambiguous = Set<UUID>()
            for (run, records) in events where owners[run] != nil {
                for event in records where event.kind == .assistantText && event.runID == run {
                    if links.updateValue(run, forKey: event.id) != nil { ambiguous.insert(event.id) }
                }
            }
            for message in messages where message.role == "assistant" {
                guard let run = message.runID, owners[run] == message.conversationID,
                      !message.parts.contains(where: { $0.kind == .interactive }) else {
                    if links[message.id] != nil { ambiguous.insert(message.id) }
                    continue
                }
                if let other = links.updateValue(run, forKey: message.id), other != run { ambiguous.insert(message.id) }
            }
            var result: [String: UUID] = [:]
            for item in items.reversed() {
                switch item {
                case .event(let event) where event.kind == .error:
                    owners[event.runID] = nil
                case .terminal(let event):
                    owners[event.runID] = nil
                case .assistantMessage(let text, let suffix, _):
                    guard !text.isEmpty, let id = UUID(uuidString: suffix), !ambiguous.contains(id),
                          let run = links[id], let owner = owners.removeValue(forKey: run) else { continue }
                    result[suffix] = owner
                default: continue
                }
                if owners.isEmpty { break }
            }
            return result
        }

        func savedMessage(_ suffix: String) -> PersistedMessage? {
            guard let id = UUID(uuidString: suffix), let index = messageIndex[id] else { return nil }
            return key?.messages[index]
        }

        #if FLOE_UNIFIED_MAC
        private var rowMessageIDs: [String: UUID] = [:]

        func messageID(forRowID rowID: String) -> UUID? {
            if rowMessageIDs.isEmpty, let key {
                rebuildRowMessageIndex(messages: key.messages, eventsByRun: key.events)
            }
            return rowMessageIDs[rowID]
        }
        #endif

        private var items: [ThreadTimelineItem] = []
        private var rowIDs: [String] = []
        private var decisions: [ToolDecisionAnnotation] = []

        func read(_ workspace: HostAgentWorkspace) -> (items: [ThreadTimelineItem], rowIDs: [String], decisions: [ToolDecisionAnnotation]) {
            let next = Key(messages: workspace.messages, runs: workspace.transcriptRuns, events: workspace.transcriptEventsByRun,
                earlier: workspace.earlierEventRunIDs, liveRunID: workspace.transcriptLiveRunID,
                running: workspace.isSending, hasText: workspace.hasLiveAnswer,
                hasReasoning: workspace.hasLiveReasoning, approvals: workspace.pendingApproval.map { [$0.cardRequest] } ?? [])
            if key != next {
                if key?.messages != next.messages {
                    messageIndex.removeAll(keepingCapacity: true)
                    for (offset, message) in next.messages.enumerated() {
                        messageIndex[message.id] = offset
                    }
                }
                key = next
                let notices = ProposalDecisionPresentation.notices(messages: next.messages, events: next.events.values.flatMap { $0 })
                decisions = notices.compactMap(\.annotation)
                items = ThreadTimelineBuilder.buildConversation(messages: next.messages, runs: next.runs,
                    eventsByRun: next.events, liveRunID: next.liveRunID, isRunning: next.running,
                    liveStreamedText: workspace.streamedText, liveReasoningText: workspace.liveReasoning,
                    pendingApprovals: next.approvals, earlierEventRunIDs: next.earlier,
                    suppressedDecisionNoticeIDs: ProposalDecisionPresentation.standaloneSuppressionIDs(in: notices))
                rowIDs = items.map(\.id)
                incompleteReplyOwners = Self.incompleteReplies(items, runs: next.runs,
                                                                messages: next.messages, events: next.events)
                unloadedEndOwners = Self.unloadedEnds(runs: next.runs, earlier: next.earlier, events: next.events)
                #if FLOE_UNIFIED_MAC
                // Tail-following and live text updates need no reverse lookup.
                rowMessageIDs.removeAll(keepingCapacity: true)
                #endif
            }
            return (items, rowIDs, decisions)
        }

        #if FLOE_UNIFIED_MAC
        /// Maps every timeline row back to its persisted message using the
        /// canonical `ThreadTimelineMessageLocation` matcher. Event-projected
        /// assistant replies use `event.id` as their row suffix, so looking up
        /// `message.id` directly misses the normal long-reply case. Non-message
        /// rows (step groups, terminal markers) inherit the preceding message
        /// so `HostAgentWorkspace.select` can page in their history window.
        private func rebuildRowMessageIndex(messages: [PersistedMessage], eventsByRun: [UUID: [RunEventRecord]]) {
            rowMessageIDs.removeAll(keepingCapacity: true)
            for message in messages where message.role == "assistant" {
                guard let rowID = ThreadTimelineMessageLocation.rowID(
                    for: message.id, items: items, messages: messages, eventsByRun: eventsByRun
                ), rowMessageIDs[rowID] == nil else { continue }
                rowMessageIDs[rowID] = message.id
            }
            var lastMessageID: UUID?
            for item in items {
                if case .userMessage(let message) = item {
                    lastMessageID = message.id
                    rowMessageIDs[item.id] = message.id
                } else if let id = rowMessageIDs[item.id] {
                    lastMessageID = id
                } else {
                    rowMessageIDs[item.id] = lastMessageID
                }
            }
        }
        #endif
    }
}

/// One speaker per window. Only controls observe playback state, never the
/// timeline or Markdown rows. A disappearing task invalidates pending audio.
@MainActor final class MacAnswerPlayback: ObservableObject {
    static let preference = "floe.mac.readCompletedReplies"
    @Published private(set) var message: UUID?
    @Published private(set) var paused = false
    @Published private(set) var failed: UUID?
    @Published var blocked = false
    var locale = Locale.current
    private let speaker = MacVoiceSpeaker()
    private var work: Task<Void, Never>?

    func stop() {
        work?.cancel()
        work = nil
        speaker.stop()
        message = nil
        paused = false
        failed = nil
    }

    func togglePause() {
        if paused ? speaker.resumeReading() : speaker.pauseReading() { paused.toggle() }
    }

    func play(id: UUID, text: String) {
        guard !blocked else { return }
        stop()
        message = id
        work = Task { [weak self] in
            let plain = await Task.detached(priority: .userInitiated) {
                ConversationSearchText.visibleText(markdown: text)
            }.value
            guard !Task.isCancelled, let self, self.message == id else { return }
            let ok = await speaker.speak(plain, locale: locale)
            guard !Task.isCancelled, message == id else { return }
            if !ok { failed = id }
            message = nil
            paused = false
            work = nil
        }
    }
}

struct MacAnswerReadControls: View {
    @EnvironmentObject private var playback: MacAnswerPlayback
    @AppStorage(MacAnswerPlayback.preference) private var automatic = false
    let id: UUID
    let text: String

    var body: some View {
        let active = playback.message == id
        let title = active ? MacPermissionsText.t("停止朗读", "Stop reading") :
            (playback.failed == id ? MacPermissionsText.t("重试朗读", "Retry reading") : MacPermissionsText.t("朗读", "Read aloud"))
        HStack(spacing: 8) {
            Button(title, systemImage: active ? "stop.circle.fill" : "speaker.wave.2") {
                if active { playback.stop() } else { playback.play(id: id, text: text) }
            }.help(title).accessibilityIdentifier("mac.message.readAloud")
            if active {
                Button(playback.paused ? MacPermissionsText.t("继续", "Resume") : MacPermissionsText.t("暂停", "Pause"),
                       systemImage: playback.paused ? "play.fill" : "pause.fill") { playback.togglePause() }
            }
            Button(MacPermissionsText.t("自动朗读新回复", "Read new replies aloud"),
                   systemImage: automatic ? "waveform.circle.fill" : "waveform.circle") {
                automatic.toggle()
            }
            .help(automatic ? MacPermissionsText.t("关闭自动朗读", "Turn off automatic reading") :
                              MacPermissionsText.t("自动朗读新回复", "Read new replies aloud"))
            .foregroundStyle(automatic ? Color.accentColor : Color.secondary)
            .accessibilityValue(automatic ? MacPermissionsText.t("开", "On") : MacPermissionsText.t("关", "Off"))
        }
        .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
        .disabled(playback.blocked)
    }
}

private struct MacAnswerPlaybackLifecycle: ViewModifier {
    let workspace: HostAgentWorkspace
    let owner: UUID?
    @StateObject private var playback = MacAnswerPlayback()
    @State private var watching: UUID?
    @State private var activeOwner: UUID?

    func body(content: Content) -> some View {
        content.environmentObject(playback)
            .onReceive(workspace.voiceSession.$phase) { phase in
                let blocked = phase != .idle
                if blocked != playback.blocked {
                    playback.blocked = blocked
                    if blocked { playback.stop(); watching = nil }
                }
            }
            .onChange(of: owner, initial: true) {
                playback.stop()
                playback.locale = workspace.voiceLocale
                activeOwner = owner
                watching = nil
            }
            .onChange(of: workspace.transcriptLiveRunID) { previous, next in
                guard let owner, workspace.selectedID == owner, activeOwner == owner,
                      !playback.blocked, !workspace.isLoadingHistory else { watching = nil; return }
                defer { watching = next }
                guard let previous, watching == previous, next == nil,
                      UserDefaults.standard.bool(forKey: MacAnswerPlayback.preference),
                      let last = workspace.messages.last, last.runID == previous,
                      last.role == "assistant", !last.content.isEmpty else { return }
                playback.play(id: last.id, text: last.content)
            }
            .onDisappear { watching = nil; playback.stop() }
    }
}

/// The browser result is untrusted. Accept only successful, structured
/// navigation receipts and construct a clean URL from the validated parts.
struct MacGitHubThreadLink: Hashable, Identifiable, Sendable {
    let url: URL
    let label: String
    var id: URL { url }
    private struct Receipt: Decodable {
        struct Page: Decodable { let url: String }
        let status: String
        let page: Page
    }
    static func resolve(tool: String, status: String, summary: String) -> Self? {
        guard ["browser.navigate", "browser.observe"].contains(tool), status == "ok",
              summary.utf8.count <= 512 * 1024,
              let page = try? JSONDecoder().decode(Receipt.self, from: Data(summary.utf8)), page.status == "ok",
              let parts = URLComponents(string: page.page.url), parts.scheme == "https",
              parts.host == "github.com", parts.port == nil, parts.user == nil, parts.password == nil else { return nil }
        let segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 5, segments[0].isEmpty, ["issues","pull"].contains(segments[3]),
              let number = UInt64(segments[4]), number > 0 else { return nil }
        for name in segments[1...2] {
            guard (1...100).contains(name.utf8.count), name != "..", name != ".",
                  name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }) else { return nil }
        }
        let repo = "\(segments[1])/\(segments[2])"
        guard let url = URL(string: "https://github.com/\(repo)/\(segments[3])/\(number)") else { return nil }
        return Self(url: url, label: "\(repo)  \(segments[3] == "pull" ? "PR" : "Issue") #\(number)")
    }
}

extension EnvironmentValues {
    @Entry var macStartSourceDraft: (@MainActor (UUID, MacGitHubThreadLink) -> Void)? = nil
}

private struct MacGitHubThreadLinks: View {
    @Environment(\.macStartSourceDraft) private var startDraft
    let owner: UUID
    let events: [RunEventRecord]
    @State private var links: [MacGitHubThreadLink] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(links) { link in
                HStack {
                    Link(destination: link.url) { Label(link.label, systemImage: "link") }
                    if let startDraft {
                        Button(MacPermissionsText.t("在新任务中继续", "Continue in a new task")) { startDraft(owner, link) }
                    }
                }.accessibilityIdentifier("mac.thread.githubSource")
            }
        }
        .task(id: events.map(\.id)) {
            let values = await Task.detached(priority: .utility) { [events] in
                var seen = Set<URL>()
                return events.compactMap { event -> MacGitHubThreadLink? in
                    guard event.kind == .toolResult, event.payloadJSON.contains("github.com/") else { return nil }
                    let fields = ThreadEventPayload.decode(event.payloadJSON)
                    guard let link = MacGitHubThreadLink.resolve(tool: fields["tool"] ?? "",
                        status: fields["status"] ?? "", summary: fields["summary"] ?? ""),
                        seen.insert(link.url).inserted else { return nil }
                    return link
                }
            }.value
            if !Task.isCancelled { links = values }
        }
    }
}
