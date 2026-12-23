// FloeApp — Thread detail view model.
//
// SPDX-License-Identifier: MPL-2.0
//
// Binds one conversation: consumes the persisted run_events plus the live
// run snapshot from ConversationCenter, and drives send/cancel/retry/
// model-switch. Presentation state only; sockets, runtimes and stores stay
// behind the center.

#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import SwiftUI
import FloeTools
import Combine
import Darwin
import FloeCore
import FloeModels
import FloePersistence
import FloeSecurity
import FloeAgentRuntime

/// Aggregate load diagnostics only: no conversation identifiers or content.
@MainActor private final class ThreadLoadMetrics {
    private var sampler: Task<Void, Never>?
    private var peakFootprint: UInt64 = 0
    private var longestMainActorDelay: Duration = .zero
    private var finished = false

    init() {
        sampleMemory()
        sampler = Task { [weak self] in
            while !Task.isCancelled {
                let expected = ContinuousClock.now.advanced(by: .milliseconds(50))
                do { try await Task.sleep(until: expected, clock: .continuous) } catch { return }
                guard let self else { return }
                self.longestMainActorDelay = max(self.longestMainActorDelay, expected.duration(to: .now))
                self.sampleMemory()
            }
        }
    }

    private func sampleMemory() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if status == KERN_SUCCESS { peakFootprint = max(peakFootprint, info.phys_footprint) }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        sampler?.cancel(); sampler = nil
        sampleMemory()
        FloeLogger(category: .app).info("threadLoadMetrics sampledPeakBytes=\(peakFootprint) mainActorSchedulingDelay=\(longestMainActorDelay)")
    }
}

struct ImportantFileShortcut: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let action: String
}

/// Stable identity and single-flight latch for one queued-message edit sheet.
/// The sheet itself owns the live text; this token ensures a late completion
/// from a dismissed/replaced sheet can never dismiss a newer editor.
@MainActor
final class PendingInputEditModel: Identifiable {
    let id = UUID()
    let input: PendingUserInput
    fileprivate(set) var isSaving = false

    init(input: PendingUserInput) {
        self.input = input
    }
}

/// View model for the canonical foldable thread of one conversation.
@MainActor
final class ThreadDetailViewModel: ObservableObject {

    private let logger = FloeLogger(category: .app)

    // MARK: - Published presentation state

    /// Session presentation only, independent of lazily rebuilt timeline rows.
    /// Never persisted in the conversation database or shared across threads.
    @Published private var toolDetailExpansionChoices: [ToolCallDisclosureKey: Bool] = [:]

    func toolDetailExpansion(for event: RunEventRecord) -> Binding<Bool?> {
        let payload = ConversationCenter.decodePayload(event.payloadJSON)
        let key = ToolCallDisclosureKey(runID: event.runID,
            callID: payload["callID"] ?? payload["id"], eventID: event.id)
        return Binding(get: { self.toolDetailExpansionChoices[key] }, set: { value in
            self.toolDetailExpansionChoices[key] = value
        })
    }

    /// The conversation's runs, newest first.
    @Published private(set) var runs: [RunRecord] = [] { didSet { timelineRevision &+= 1 } }
    /// The run currently displayed (the one the user expanded / latest).
    @Published var selectedRunID: UUID? { didSet { if oldValue != selectedRunID { timelineRevision &+= 1 } } }
    /// Explicit Stop wins over queued deltas and presentation animation.
    /// A deliberate Continue/Retry reopens this same run's display boundary.
    private var locallyStoppedRunIDs = Set<UUID>()
    /// Persisted events of the selected run, in sequence order.
    @Published private(set) var events: [RunEventRecord] = [] {
        didSet { cachedImportantFiles = nil }
    }
    @Published private(set) var eventsByRun: [UUID: [RunEventRecord]] = [:] { didSet { timelineRevision &+= 1 } }
    #if canImport(AlarmKit)
    private var timerAssignmentsByRun: [UUID: InlineTimerBodyProjection.AnswerAssignments] = [:]
    #endif
    @Published private(set) var usageByRun: [UUID: [RunUsageRecord]] = [:]
    @Published private(set) var liveUsage = UsageSnapshot()
    @Published private(set) var latestUsage = UsageSnapshot()
    @Published private(set) var nativeToolDiagnostics: [String: [TaskDiagnosticProgress]] = [:]
    /// Executor returns are transient; the persisted result always wins once available.
    @Published private(set) var liveFinishedTools: [String: String] = [:]
    private var pendingToolPresentation: [String: UInt64] = [:]
    /// Live snapshot of the selected run, when the center owns it.
    @Published private(set) var liveStateName: String?
    @Published private(set) var approvalReviewSummary: String?
    @Published private(set) var liveReasoningText: String = ""
    /// Published mirror of StreamingTextAnimator.displayedText. SwiftUI
    /// observes this value, so every grapheme tick is actually rendered.
    @Published private(set) var liveStreamedText: String = ""
    @Published private(set) var hasProviderActivity = false
    /// Persisted messages of the conversation (user goals, final answers).
    private var messageRunIDs = Set<UUID>()
    @Published private(set) var messages: [PersistedMessage] = [] {
        didSet {
            timelineRevision &+= 1
            messageRunIDs = Set(messages.compactMap(\.runID))
        }
    }
    @Published private(set) var hasLoaded = false
    @Published private(set) var hasLoadedSpeechHistory = false
    @Published private(set) var earlierEventRunIDs = Set<UUID>() { didSet { if oldValue != earlierEventRunIDs { timelineRevision &+= 1 } } }
    @Published private(set) var loadingEventRunIDs = Set<UUID>()
    /// Runs whose latest earlier-events page fetch failed. The paged row stays
    /// actionable through an explicit retry; auto-paging pauses until either
    /// that retry or a conversation reload succeeds (never a silent storm).
    @Published private(set) var failedEarlierEventRunIDs = Set<UUID>()
    private var earlierEventFailureMessages: [UUID: String] = [:]
    private var earlierEventActionErrorOwner: UUID?
    @Published private(set) var loadingEarlierMessages = false
    /// Composer draft text. Every real change (typing, dictation, a send's
    /// own clear, a failure restore) advances `draftGeneration`; a successful
    /// send clears the field only while that generation is unchanged, so a
    /// user who edits A → B → A during the await keeps the new A.
    @Published var draft: String = "" {
        didSet {
            guard draft != oldValue else { return }
            draftGeneration &+= 1
        }
    }
    /// Monotonic identity of the live composer text. See `draft`.
    private(set) var draftGeneration = 0
    private var draftHandoffObserver: AnyCancellable?
    /// Durable draft revision this live editor last adopted, used ONLY as
    /// the external-import landing fence: an editor initialized from the
    /// store already contains every landing up to that revision, and a
    /// landing newer than it is folded into the field exactly once (stable
    /// landing id + revision comparison — never a text-containment guess).
    private var adoptedDraftRevision: Int?
    /// Id membership and page coverage live in the shared
    /// `ThreadHistoryPaging` extractor (the paging authority also used by the
    /// native Mac host); this view model mirrors the merged rows into its
    /// published projections below.
    private var paging = ThreadHistoryPaging()
    /// True only while launch acceptance is pending. The draft remains
    /// recoverable if launch fails; an accepted run consumes it immediately,
    /// independently of how long the provider continues running.
    @Published private(set) var isConsumingDraft = false
    @Published var selectedModelID: UUID?
    private var didRestoreConversationModel = false
    /// Workspace selected for the next run.
    @Published var selectedProjectID: UUID?
    /// Where the next run executes (local only until host tools land).
    @Published var executionTarget: AgentExecutionTarget = .local
    /// How the next run behaves (agent vs chat-only).
    @Published var agentMode: AgentExecutionMode = .agent
    /// A pending card already presented for this conversation. A later
    /// explicit Plan selection acknowledges that same card, so reloads and
    /// view reconstruction cannot mistake it for a newly generated plan.
    private var lastPresentedPlanRevision: String?
    @Published private(set) var isAcceptingPlan = false
    /// True when this view already resolved the conversation's remembered
    /// composer mode (first load) or the user selected one. Later transient
    /// reloads keep the current RAM selection instead of re-reading a write
    /// that may still be in flight.
    private var hasResolvedPreferredMode = false
    /// Monotonic identity of explicit selections: a slow first-load restore
    /// must never overwrite a newer user toggle.
    private var modeSelectionGeneration = 0
    /// Attachments staged in the composer.
    @Published var attachments: [AttachmentRef] = []
    /// Whether a run is currently non-terminal (drives Stop vs Send).
    @Published private(set) var isRunning = false
    @Published private(set) var isContinuing = false
    /// Honest error surface for the last failed action.
    @Published private(set) var actionError: String?
    /// The parent row may disappear through another scene or history clear.
    /// When true the composer is removed and no follow-up can launch.
    @Published private(set) var isConversationMissing = false
    @Published private(set) var latestPlan: PlanDraft?
    @Published private(set) var taskChecklist: TaskChecklist?
    @Published private(set) var activeGoal: ConversationGoal?
    @Published private(set) var isChangingGoal = false
    /// One setup attempt keeps its identity even if persistence succeeds but
    /// launching fails. Retrying the same form must not create another goal.
    private var pendingGoalSetupID: UUID?
    private var pendingGoalSetupModeSelection: Int?
    @Published private(set) var taskTitle: String = ""
    @Published private(set) var taskPolicy: TaskPolicy
    @Published private(set) var pendingInputs: [PendingUserInput] = []
    /// Active queued-message edit sheet, if any. Owned by the view model so
    /// live snapshot refreshes (consume/delete elsewhere) never drop its text.
    @Published private(set) var pendingInputEdit: PendingInputEditModel?
    /// Global default for sends while a run is active (steer vs queue). The
    /// value tracks `SettingsCenter` live — an already-open ordinary chat or
    /// file assistant follows a settings change immediately — until the user
    /// explicitly picks a mode for THIS thread (see
    /// `selectRunningInputMode`), which then wins for the thread's life.
    @Published var runningInputMode: RunningInputMode = .queue
    /// True once the user explicitly chose a per-thread mode in the composer
    /// chip; the global default stops overriding this thread's choice.
    private var runningInputModeOverridden = false
    private var runningInputModeSettingsObserver: AnyCancellable?

    let conversationID: UUID
    let center: ConversationCenter

    // MARK: - Temporary chat

    /// Whether this conversation is the active ephemeral session. All store
    /// reads above already route through the center's session-aware helpers.
    var isTemporary: Bool {
        center.isTemporaryConversation(conversationID)
    }

    /// Keep-as-saved progress for the toolbar control.
    @Published private(set) var temporaryKeepState: TemporaryKeepState = .idle
    enum TemporaryKeepState: Equatable {
        case idle
        case saving
        /// The durable save committed but the stream tail is still
        /// forwarding: retry completes the remainder (never a false
        /// "nothing saved").
        case partialRetry
        case failed(String)
    }

    /// True while a temporary toggle-off handed an unedited ephemeral draft
    /// back to the ordinary composer: the visible text stays, but it must not
    /// reach the durable draft store until the user edits it again.
    private(set) var temporaryDraftHandoffPending = false

    // MARK: - Delegated children (durable projection)

    /// Durable delegated-child records for this conversation, read from the
    /// lifecycle owner's store. This is a read-only projection for the
    /// in-thread delegate cards; the child-agents inspector reads the SAME
    /// store, so there is exactly one source of truth.
    @Published private(set) var childRunRecords: [ChildRunRecord] = []
    private var childRunPollTask: Task<Void, Never>?
    private var lastChildRunRefresh: ContinuousClock.Instant?

    /// Delegated child record created by `delegateCallID` inside exactly
    /// `parentRunID`.
    ///
    /// Raw provider call ids are NOT unique across runs (the app's approval
    /// cards scope by `runID + callID` for the same reason), so a delegate
    /// card may only resolve a child whose parent run is the run that rendered
    /// the call; within one run the newest child wins when a provider repeats
    /// an id.
    func childRun(delegateCallID: String, parentRunID: UUID) -> ChildRunRecord? {
        ThreadRunScopedResolution.child(
            callID: delegateCallID, parentRunID: parentRunID, in: childRunRecords)
    }

    /// True when the selected run is durably parked because required
    /// background jobs are still outstanding. `checkpointed` alone is not
    /// proof: the run's own terminal status event carries the exact reason
    /// (`awaiting.finite.job:<ids>`), so this never guesses.
    var selectedRunWaitingForJobs: Bool {
        guard selectedRun?.state == "checkpointed",
              let status = events.last(where: { $0.kind == .status }) else { return false }
        let reason = ConversationCenter.decodePayload(status.payloadJSON)["reason"] ?? ""
        return reason.hasPrefix(FloeAgentRuntime.dependencyWaitReasonPrefix)
    }

    var displayedRunState: String? {
        guard liveStateName == "completed", let id = selectedRunID,
              let terminal = eventsByRun[id]?.last(where: { $0.kind == .terminal }),
              let reason = ConversationCenter.decodePayload(terminal.payloadJSON)["stopReason"] else { return liveStateName }
        switch reason {
        case "noProgress", "budgetLimited": return reason
        case "maxTokens", "length": return "truncated"
        default: return liveStateName
        }
    }

    /// Available projects disappear in temporary mode (no workspace binding).
    var availableProjects: [ComposerProject] {
        guard !isTemporary else { return [] }
        return center.environment.workspaceCenter.projectWorkspaces.map(ComposerProject.init(record:))
    }

    /// Grapheme-ordered display coordinator for the live assistant tail.
    /// The network snapshot is the target; the view renders only
    /// `animator.displayedText`, so a terminal snapshot can never make a
    /// whole paragraph pop in at once.
    let animator: StreamingTextAnimator
    /// Reasoning uses the same grapheme-cluster presentation buffer as the
    /// final answer. Provider chunks therefore never replace a whole line.
    let reasoningAnimator: StreamingTextAnimator

    /// True while the animator is draining the remainder of a finished
    /// network stream. The run is logically terminal but the live tail
    /// must stay visible until the display catches up — no flicker, no
    /// gap before the persisted message takes over.
    @Published private(set) var isDraining = false
    @Published private(set) var hasEarlierMessages = false

    /// Plans genuinely linked to THIS conversation (trusted origin or an
    /// actual occurrence). Empty for temporary chats and unbound tasks.
    @Published private(set) var linkedScheduleSummaries: [TaskScheduleLinkedSummary] = []

    private var liveEventTask: Task<Void, Never>?
    /// Run whose concrete runtime service is currently being observed. A
    /// durable run exists before attachment/vision preprocessing finishes,
    /// so `selectedRunID` alone cannot tell us whether the live subscription
    /// has actually been attached yet.
    private var observedServiceRunID: UUID?
    private var sessionEventTask: Task<Void, Never>?
    private var sessionRevision = -1
    private let diagnostics: ThreadStreamingDiagnostics

    init(conversationID: UUID, center: ConversationCenter) {
        self.conversationID = conversationID
        self.center = center
        self.taskPolicy = TaskPolicy(conversationID: conversationID)
        // Restore an unsent draft (and staged attachments) synchronously so
        // the first layout already shows them; the store was loaded from
        // disk at shared-init time.
        let stored = ComposerDraftStore.shared.entry(for: conversationID)
        _draft = Published(initialValue: stored?.text ?? "")
        _attachments = Published(initialValue: stored?.attachments ?? [])
        // This view already contains everything the durable slot held at the
        // landing fence revision; only a strictly newer import landing may
        // fold into the field (see `adoptedDraftRevision`).
        adoptedDraftRevision = stored?.revision
        let diagnostics = ThreadStreamingDiagnostics()
        self.animator = StreamingTextAnimator(diagnostics: diagnostics)
        self.reasoningAnimator = StreamingTextAnimator(diagnostics: diagnostics)
        self.diagnostics = diagnostics
        self.animator.onDisplayedTextChange = { [weak self] text in
            self?.liveStreamedText = text
        }
        self.reasoningAnimator.onDisplayedTextChange = { [weak self] text in
            self?.liveReasoningText = text
        }
        draftHandoffObserver = ComposerDraftStore.shared.$sendHandoffUpdate.dropFirst().sink { [weak self] update in
            guard let self, let update, update.conversationID == self.conversationID,
                  self.draftGeneration == 0 else { return }
            // A freshly reconstructed editor follows launch reconciliation.
            // Any real edit, including typing then deleting, owns a newer epoch.
            self.draft = update.entry?.text ?? ""
            self.attachments = update.entry?.attachments ?? []
        }
        // Live owner registration: an already-open composer of THIS ordinary
        // task absorbs external import landings synchronously in the landing
        // turn (the durable commit itself never has to wait for this view),
        // and the same registry is the exact `hasLiveOwner` answer the import
        // destination seam reads. A temporary conversation registers nothing:
        // RAM-only ephemeral drafts are never durable import destinations.
        if !isTemporary {
            ComposerDraftStore.shared.registerLiveDraftOwner(self, for: conversationID)
        }
        // Follow the global steer/queue default live: ordinary chats and
        // every file assistant share one rule, and an already-open thread
        // must not keep a stale copy after the user changes the setting.
        runningInputModeSettingsObserver = center.environment.settingsCenter
            .$runningInputMode
            .sink { [weak self] mode in
                guard let self else { return }
                Task { @MainActor in
                    guard !self.runningInputModeOverridden else { return }
                    self.runningInputMode = mode
                }
            }
    }

    /// The composer chip's per-thread mode choice. Explicit user choice is
    /// preserved for this thread; until then the global default flows in.
    func selectRunningInputMode(_ mode: RunningInputMode) {
        runningInputModeOverridden = true
        runningInputMode = mode
    }

    // MARK: - External import landing

    /// Synchronous absorption of ONE proven external import landing for this
    /// conversation (render-before-ack). The fold reuses the exact durable
    /// merge rules (`ShareDraftMerger` through `ImportedDraftLiveFold`): the
    /// live text and the attachments the user staged while bytes were being
    /// staged or written are preserved, and only the imported delta (stable
    /// receipt/item identity plus a revision fence — never a content guess)
    /// is appended. A landing for another task, a temporary chat, or content
    /// this editor already adopted is refused here, so a replaced or stale
    /// view can neither double-append nor be written into.
    func acceptImportedDraftLanding(_ landing: ComposerDraftStore.ImportedDraftLanding) {
        guard landing.conversationID == conversationID, !isTemporary else { return }
        guard let folded = ImportedDraftLiveFold.fold(
            landing,
            intoText: draft,
            attachments: attachments,
            adoptedRevision: adoptedDraftRevision
        ) else { return }
        adoptedDraftRevision = landing.landedRevision
        ComposerDraftStore.shared.markImportLandingAbsorbed(landing.landingID)
        draft = folded.text
        attachments = folded.attachments
    }

    /// Explicit reconciliation entry point (route re-focus, foreground
    /// restore): if the durable slot advanced past what this editor shows,
    /// adopt the durable text and refs. Ordinary typing keeps its own
    /// last-writer semantics — this only closes the navigation gap where a
    /// route to the SAME conversation did not reconstruct the view.
    func refreshDraftFromDurableStore() {
        guard !isTemporary else { return }
        let stored = ComposerDraftStore.shared.entry(for: conversationID)
        let landedRevision = stored?.revision
        if let landedRevision, (adoptedDraftRevision ?? -1) < landedRevision {
            adoptedDraftRevision = landedRevision
            draft = stored?.text ?? ""
            attachments = stored?.attachments ?? []
        }
    }

    /// The currently selected run record, if any.
    var selectedRun: RunRecord? {
        if let selectedRunID, let run = runs.first(where: { $0.id == selectedRunID }) {
            return run
        }
        return runs.first
    }

    /// Files actually read or changed in the selected run, newest first.
    /// Directory listings and deleted paths are intentionally excluded: this
    /// strip is a focused working set, not a second file tree. The scan is
    /// computed once per `timelineRevision` (events/messages changes bump
    /// it) instead of per body evaluation — the strip was an O(events)
    /// decode on every render pass during streaming.
    var importantFiles: [ImportantFileShortcut] {
        if let cached = cachedImportantFiles { return cached }
        let value = computeImportantFiles()
        cachedImportantFiles = value
        return value
    }
    private var cachedImportantFiles: [ImportantFileShortcut]?

    private func computeImportantFiles() -> [ImportantFileShortcut] {
        let supportedTools: Set<String> = [
            "workspace.readFile", "workspace.inspectFileMetadata",
            "workspace.createFile", "workspace.writeFile", "workspace.applyPatch"
        ]
        var seen: Set<String> = []
        var result: [ImportantFileShortcut] = []
        for event in events.reversed() where event.kind == .toolResult {
            guard let data = event.payloadJSON.data(using: .utf8),
                  let payload = try? JSONDecoder().decode([String: String].self, from: data),
                  payload["status"] != "failed", payload["status"] != "error",
                  let tool = payload["tool"], supportedTools.contains(tool),
                  let summary = payload["summary"],
                  let path = Self.importantPath(from: summary),
                  !path.hasPrefix("/"),
                  !path.split(separator: "/").contains(".."),
                  seen.insert(path).inserted else { continue }
            let action: String
            if tool == "workspace.readFile" || tool == "workspace.inspectFileMetadata" { action = FloeL10n.l("chat.thread_detail_view_model.view") }
            else if tool == "workspace.createFile" { action = FloeL10n.l("chat.thread_detail_view_model.new") }
            else { action = FloeL10n.l("chat.thread_detail_view_model.edit") }
            result.append(.init(path: path, action: action))
            if result.count == 8 { break }
        }
        return result
    }

    static func importantPath(from summary: String) -> String? {
        let candidates = [
            ("path=", [" offset=", "\n"]),
            ("created=", [" bytes=", "\n"]),
            ("written=", [" bytes=", "\n"]),
            ("patched=", [" hunks=", "\n"])
        ]
        var fence: (marker: Character, length: Int)?
        for rawLine in summary.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let marker = line.first, marker == "`" || marker == "~" {
                let length = line.prefix(while: { $0 == marker }).count
                if length >= 3 {
                    if let open = fence {
                        if marker == open.marker, length >= open.length,
                           line.dropFirst(length).allSatisfy(\.isWhitespace) { fence = nil }
                    } else { fence = (marker, length) }
                    continue
                }
            }
            guard fence == nil else { continue }
            // The runtime prepends "resource artifacts: ... path=... mime=..."
            // before the workspace receipt. Those bindings and quoted diff
            // contents describe evidence, not workspace file shortcuts.
            // Only a native receipt's leading field supplies the target.
            for (marker, terminators) in candidates where line.hasPrefix(marker) {
                let tail = line.dropFirst(marker.count)
                let end = terminators.compactMap { tail.range(of: $0)?.lowerBound }.min() ?? tail.endIndex
                let value = tail[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    /// Pending approvals belonging to the selected run.
    var pendingApprovals: [PendingApproval] {
        guard let run = selectedRun else { return [] }
        return center.pendingApprovals.filter { $0.runID == run.id }
    }

    /// Whether the composer may send, queue or steer the current draft.
    /// Early-exit whitespace scan (no full trim/copy per keystroke).
    var canSend: Bool {
        !isConversationMissing
            && center.providerAndModel(modelID: selectedModelID) != nil
            && draft.contains(where: { !$0.isWhitespace })
    }

    var needsProvider: Bool {
        center.providerAndModel(modelID: selectedModelID) == nil
    }

    var availableModels: [ModelProfile] { center.availableAgentModels }

    var selectedModelName: String? {
        center.providerAndModel(modelID: selectedModelID)?.1.displayName
    }

    var usesLocalModel: Bool {
        center.providerAndModel(modelID: selectedModelID)?.0.kind == .local
    }

    /// True when the latest round's own durable terminal event proves the
    /// provider cut off its final answer at the output length limit. A run
    /// already resumed past that marker, parked on background work, failed,
    /// or superseded by a newer round never qualifies.
    var canContinueTruncatedAnswer: Bool {
        guard !isRunning, !isConversationMissing,
              let run = selectedRun, run.id == runs.first?.id,
              !selectedRunWaitingForJobs,
              !center.hasLiveOwner(runID: run.id) else { return false }
        return ConversationRunService.truncatedAnswerContinuation(run: run, events: events) != nil
    }

    var canContinue: Bool {
        if canContinueTruncatedAnswer { return true }
        guard !isRunning, let state = selectedRun?.state else { return false }
        // Continue resumes the exact round; long-term Goal Resume separately
        // controls whether subsequent automatic cycles are admitted.
        // A run parked on required background work is NOT finished: Continue
        // must not resume it without the dependency (a user message still
        // steers/resumes it intentionally). It becomes continuable again if
        // the dependency settles to a terminal failure.
        if selectedRunWaitingForJobs { return false }
        return !center.hasLiveOwner(runID: selectedRun?.id)
            && ["failed", "interrupted", "checkpointed"].contains(state)
    }

    var continueActionTitle: String {
        canContinueTruncatedAnswer
            ? IDELanguageRunText.t("继续回答", "Continue answer")
            : FloeL10n.l("chat.thread_detail_view.continue")
    }

    var continuationTitle: String {
        if canContinueTruncatedAnswer {
            return IDELanguageRunText.t("回答已达到长度上限", "Answer reached the length limit")
        }
        return switch selectedRun?.state {
        case "failed": FloeL10n.l("chat.thread_detail_view_model.task_failed_you_can_continue_from")
        case "interrupted": FloeL10n.l("chat.thread_detail_view_model.task_interrupted")
        default: FloeL10n.l("runtime.conversation_run_service.task_checkpoint_saved")
        }
    }

    var continuationModelDetail: String? {
        guard let model = center.providerAndModel(modelID: selectedModelID)?.1 else {
            return IDELanguageRunText.t(
                "所选模型不可用，请重新选择。", "The selected model is unavailable. Choose another model.")
        }
        guard model.id != selectedRun?.modelID else { return nil }
        return IDELanguageRunText.t("将使用 \(model.displayName) 继续。", "Continue with \(model.displayName).")
    }

    var continuationDetail: String {
        if canContinueTruncatedAnswer {
            return IDELanguageRunText.t(
                "从截断处接着回答，保留已有上下文。",
                "Continue from where the answer stopped, keeping the existing context.")
        }
        let reason = events.reversed().compactMap { event -> String? in
            guard event.kind == .status else { return nil }
            let payload = ConversationCenter.decodePayload(event.payloadJSON)
            return payload["reason"]?.isEmpty == false ? payload["reason"] : nil
        }.first
        let recovery = FloeL10n.l("chat.thread_detail_view_model.continues_the_original_task_and_message")
        return reason.map { "\($0)\n\(recovery)" } ?? recovery
    }

    /// The model's window is known before its first usage receipt arrives.
    /// Keep the toolbar available while waiting, without inventing token usage.
    var contextUsageSummary: ThreadUsageSummary? {
        if let usageSummary { return usageSummary }
        let modelID = selectedRun?.modelID ?? selectedModelID ?? center.modelPreferences.defaultAgentModelID
        let window = center.configuredModelProfile(modelID: modelID)?.limits.contextTokens ?? 0
        guard window > 0 else { return nil }
        return ThreadUsageSummary(
            inputTokens: 0, outputTokens: 0, contextTokens: 0,
            contextWindowTokens: window, isEstimatedLive: false
        )
    }

    var usageSummary: ThreadUsageSummary? {
        guard let run = selectedRun else { return nil }
        let records = usageByRun[run.id, default: []]
        let persistedInput = records.reduce(0) { $0 + $1.inputTokens }
        let persistedOutput = records.reduce(0) { $0 + $1.outputTokens }
        let persistedCacheRead = Self.sumReported(records.map(\.cacheReadTokens))
        let persistedCacheWrite = Self.sumReported(records.map(\.cacheWriteTokens))
        let persistedReasoning = Self.sumReported(records.map(\.reasoningTokens))
        let streamedEstimate = ComposerTokenEstimator.estimatedTokens(in: liveStreamedText)
        let currentOutput = max(liveUsage.outputTokens, streamedEstimate)
        let input = isRunning ? persistedInput + liveUsage.inputTokens : persistedInput
        let output = isRunning
            ? persistedOutput + currentOutput
            : persistedOutput
        guard input + output > 0 else { return nil }
        let modelID = run.modelID ?? selectedModelID
        let window = center.configuredModelProfile(modelID: modelID)?.limits.contextTokens ?? 0
        let currentContext = max(
            records.last.map {
                $0.inputTokens + $0.outputTokens
                    + ($0.cacheReadTokens ?? 0) + ($0.cacheWriteTokens ?? 0)
            } ?? 0,
            latestUsage.inputTokens + max(latestUsage.outputTokens, streamedEstimate)
                + (latestUsage.cacheReadTokens ?? 0) + (latestUsage.cacheWriteTokens ?? 0)
        )
        return ThreadUsageSummary(
            inputTokens: input,
            outputTokens: output,
            contextTokens: currentContext,
            contextWindowTokens: window,
            isEstimatedLive: isRunning && streamedEstimate > liveUsage.outputTokens,
            cacheReadTokens: Self.addReported(persistedCacheRead, isRunning ? liveUsage.cacheReadTokens : nil),
            cacheWriteTokens: Self.addReported(persistedCacheWrite, isRunning ? liveUsage.cacheWriteTokens : nil),
            reasoningTokens: Self.addReported(persistedReasoning, isRunning ? liveUsage.reasoningTokens : nil),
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

    private static func sumReported(_ values: [Int?]) -> Int? {
        let reported = values.compactMap { $0 }
        return reported.isEmpty ? nil : reported.reduce(0, +)
    }

    private static func addReported(_ lhs: Int?, _ rhs: Int?) -> Int? {
        guard lhs != nil || rhs != nil else { return nil }
        return (lhs ?? 0) + (rhs ?? 0)
    }

    // MARK: - Loading

    /// Inline tools notify the thread after inserting the durable message. A
    /// later paging or live snapshot can contain the same row.
    func presentCommittedMessage(_ message: PersistedMessage) {
        guard message.conversationID == conversationID, !isConversationMissing else { return }
        if paging.replaceMessages([message]) { messages = paging.messages }
    }

    func refreshImportedDeviceHistory() async {
        guard !isTemporary, !isConversationMissing else { return }
        let generation = loadGeneration
        let oldestLoaded = messages.first.map(Self.messageCursor)
        let store = center.conversationStore(for: conversationID)
        var before: ConversationMessageCursor?
        var pages: [ConversationMessagePage] = []
        repeat {
            guard !Task.isCancelled, let page = try? await store.messagePage(
                conversationID: conversationID, before: before, limit: 100
            ), !Task.isCancelled, generation == loadGeneration, !isConversationMissing else { return }
            pages.append(page)
            guard page.hasEarlier, let next = page.earlierCursor, let oldestLoaded, next > oldestLoaded else { break }
            before = next
        } while true

        // An import can insert rows before a previously exhausted timeline.
        paging.mergeRefreshedMessagePages(pages)
        if messages != paging.messages { messages = paging.messages }
        if hasEarlierMessages != paging.hasEarlierMessages { hasEarlierMessages = paging.hasEarlierMessages }
    }

    /// Loads persisted state, then subscribes to the selected run's bounded
    /// push stream while it is non-terminal.
    func refreshPresentedMessages() async {
        do {
            let values = try await center.conversationStore(for: conversationID).recentMessages(conversationID: conversationID, limit: 64)
            // Same-ID replacements land inside the shared paging state, never
            // only in the published mirror — otherwise a later "Load earlier"
            // or live refresh would restore the stale row from the pager.
            paging.replaceMessages(values)
            messages = paging.messages
        } catch { actionError = error.localizedDescription }
    }
    func load() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        let started = ContinuousClock.now
        let metrics = ThreadLoadMetrics()
        defer {
            metrics.finish()
            if generation == loadGeneration { hasLoaded = true }
        }
        actionError = nil
        // A reload re-arms auto-paging: a transient earlier-events failure
        // from the previous pass must not permanently keep history folded.
        failedEarlierEventRunIDs.removeAll()
        earlierEventFailureMessages.removeAll()
        earlierEventActionErrorOwner = nil
        var stage = "conversationRead"
        var preferredModeWarning: String?
        do {
            let loadedConversation = try await center.conversationStore(for: conversationID)
                .conversation(id: conversationID)
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }
            guard let conversation = loadedConversation else {
                isConversationMissing = true
                paging.reset()
                runs = []
                messages = []
                events = []
                eventsByRun = [:]
                earlierEventRunIDs = []
                hasEarlierMessages = false
                #if canImport(AlarmKit)
                timerAssignmentsByRun.removeAll()
                #endif
                stopLiveUpdates()
                return
            }
            isConversationMissing = false
            taskTitle = conversation.title
            if !isTemporary {
                // A temporary chat never binds the shared browser surface or
                // records an owner run: the browser GUI and its session
                // handoffs are outside the ephemeral tool ceiling.
                center.environment.browserCenter.bind(to: conversationID, prepareSession: false)
            }
            selectedProjectID = center.environment.workspaceCenter.projectWorkspaceID(for: conversationID)
            // Restore the conversation's remembered Chat/Agent/Plan/Goal
            // choice before the composer can send. `AgentExecutionMode.chat`
            // and `.agent` are indistinguishable in the durable conversation
            // record, so without this read a Home typed chat or a
            // voice-created chat would silently reopen as a task-capable
            // Agent on the next typed round.
            let messageStore = center.conversationStore(for: conversationID)
            let runStore = center.runStore(for: conversationID)
            async let messagePage = messageStore.messagePage(
                conversationID: conversationID, before: nil, limit: ThreadHistoryPager.latestMessageWindow)
            async let recentRuns = runStore.recentRuns(conversationID: conversationID, limit: ThreadHistoryPager.runHeaderWindow)
            stage = "preferredMode"
            preferredModeWarning = await restorePreferredExecutionMode(generation: generation)
            guard generation == loadGeneration else { return }
            stage = "runList"
            let loadedRuns = try await recentRuns
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }
            mergeRunHeaders(loadedRuns)
            if let latest = paging.runs.first {
                center.environment.browserCenter.recordOwnerRun(conversationID: conversationID, runID: latest.id)
            }
            stage = "messageList"
            let page = try await messagePage
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }
            paging.mergeMessagePage(page)
            messages = paging.messages
            hasEarlierMessages = paging.hasEarlierMessages
            hasLoadedSpeechHistory = true
            hasLoaded = true
            logger.info("threadFirstPage elapsed=\(started.duration(to: .now)) messages=\(page.messages.count)")
            // Publish recent history before unrelated configuration and plan reads.
            await center.loadPersistedModelsForThreadIfNeeded()
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }
            if !didRestoreConversationModel {
                // A temporary session opened from the launchpad preserves the
                // launchpad's model selection until its first run exists.
                let preserved = isTemporary ? center.temporarySession?.preferredModelID : nil
                let previousModelID = runs.first?.modelID ?? preserved
                selectedModelID = center.providerAndModel(modelID: previousModelID) != nil
                    ? previousModelID
                    : center.modelPreferences.defaultAgentModelID
                didRestoreConversationModel = true
            }
            await center.environment.settingsCenter.loadRunningInputMode()
            runningInputMode = center.environment.settingsCenter.runningInputMode
            let priorProjectID = selectedProjectID
            do {
                let projectID = try await center.environment.workspaceCenter.readProjectWorkspaceID(for: conversationID)
                try Task.checkCancellation()
                guard generation == loadGeneration else { return }
                if selectedProjectID == priorProjectID, selectedProjectID != projectID { selectedProjectID = projectID }
            } catch is CancellationError {
                return
            } catch {
                logger.warning("threadProjectBindingReadFailed")
            }
            stage = "visibleRunDetails"
            try await hydrateVisibleRunDetails()
            stage = "planLoad"
            if isTemporary {
                // Temporary conversations own no checklist/plan/goal records.
                taskChecklist = nil
                latestPlan = nil
            } else {
                taskChecklist = try await TaskChecklistStore(database: center.environment.database).latest(conversationID: conversationID)
                latestPlan = try await center.environment.intelligenceStore
                    .latestPlan(conversationID: conversationID)
            }
            // Finish Plan input once when a new pending card is presented.
            // This changes the next-input mode only, never starts execution.
            reconcilePlanComposerMode()
            stage = "goalLoad"
            activeGoal = isTemporary ? nil : Self.preferredGoal(
                try await center.environment.intelligenceStore.goals(conversationID: conversationID))
            stage = "pendingInputLoad"
            pendingInputs = try await center.runningInputStore(for: conversationID)
                .pending(conversationID: conversationID)
            // Preserve an explicit router/run selection. `runs` is newest
            // first, but unconditionally selecting its first item on every
            // refresh used to detach the UI from a just-launched run or from
            // the checkpoint the user explicitly opened.
            if selectedRunID.flatMap({ id in runs.first(where: { $0.id == id }) }) == nil {
                selectedRunID = runs.first?.id
            }
            stage = "latestRunDetails"
            try await loadSelectedRunDetails()
            await refreshChildRuns(force: true)
            stage = "linkedSchedules"
            await loadLinkedSchedules()
            startChildRunPollingIfNeeded()
            startSessionUpdates()
            // Publish the mode notice AFTER the run-detail load (which clears
            // the composer error for historical failures) so an unreadable or
            // unrestored saved mode is actually visible and actionable.
            if let preferredModeWarning, generation == loadGeneration {
                actionError = preferredModeWarning
            }
            startLiveUpdates()
        } catch is CancellationError {
            return
        } catch {
            guard generation == loadGeneration else { return }
            actionError = presentableError(error, stage: stage)
        }
    }

    /// Applies the conversation's remembered composer mode exactly once per
    /// view lifetime, before the composer can send. Temporary sessions never
    /// touch the durable snapshot. A stale load generation or a newer explicit
    /// selection is never overwritten; the returned notice is published only
    /// after the rest of the load so it is not cleared by run-detail loading.
    private func restorePreferredExecutionMode(generation: UInt64) async -> String? {
        guard !isTemporary, !hasResolvedPreferredMode else { return nil }
        let selectionAtEntry = modeSelectionGeneration
        let resolution = await center.preferredExecutionMode(for: conversationID)
        guard generation == loadGeneration, selectionAtEntry == modeSelectionGeneration else {
            return nil
        }
        hasResolvedPreferredMode = true
        agentMode = resolution.mode
        lastPresentedPlanRevision = resolution.lastPresentedPlanRevision
        guard resolution.needsRepair || resolution.readFailed else { return nil }
        return FloeL10n.l("chat.thread_detail_view_model.saved_mode_unreadable")
    }

    /// Selects a run and loads its persisted event thread.
    func selectRun(_ runID: UUID) async {
        selectedRunID = runID
        do {
            try await loadSelectedRunDetails()
        } catch {
            actionError = presentableError(error, stage: "selectRunEvents")
        }
        startLiveUpdates()
    }

    private func loadSelectedRunDetails() async throws {
        guard let runID = selectedRun?.id else {
            events = []
            return
        }
        async let selectedEvents = center.runStore(for: conversationID).recentEvents(
            runID: runID, limit: ThreadHistoryPager.eventWindow
        )
        async let selectedUsage = center.runStore(for: conversationID).usage(runID: runID)
        let (loadedEvents, loadedUsage) = try await (selectedEvents, selectedUsage)
        paging.mergeEventPage(loadedEvents, runID: runID)
        eventsByRun = paging.eventsByRun
        earlierEventRunIDs = paging.earlierEventRunIDs
        events = paging.eventsByRun[runID, default: []]
        usageByRun[runID] = loadedUsage
        // Historical failures already live in this run's ordered timeline.
        // Never resurrect one as a new composer error when it is selected.
        actionError = nil
    }

    /// Resolve headers only for the visible message window. Tool bodies stay
    /// lazy, including when the user pages beyond the recent run directory.
    private func hydrateVisibleRunDetails() async throws {
        var visibleRunIDs = messageRunIDs
        if let selectedRunID { visibleRunIDs.insert(selectedRunID) }
        let known = Set(runs.map(\.id))
        for id in visibleRunIDs.subtracting(known) {
            if let header = try await center.runStore(for: conversationID).run(id: id), header.conversationID == conversationID {
                mergeRunHeaders([header])
            }
        }
        // Historical messages are immediately readable; fetch their tool
        // chains only when requested, not for every run in the page.
        paging.markRunsWithEarlierEvents(visibleRunIDs)
        earlierEventRunIDs = paging.earlierEventRunIDs
    }

    /// Merges run headers through the shared paging state; the published
    /// mirror follows only when the visible header set actually changed so
    /// an unchanged republish does not bump the timeline revision.
    private func mergeRunHeaders(_ incoming: [RunRecord]) {
        guard paging.mergeRunHeaders(incoming) else { return }
        runs = paging.runs
    }

    func loadEarlierEvents(runID: UUID) async {
        guard loadingEventRunIDs.insert(runID).inserted else { return }
        defer { loadingEventRunIDs.remove(runID) }
        // Fence the page against a reload and against the boundary row's
        // own visibility task: a normal scroll-away cancellation or a newer
        // conversation load must never merge stale rows, surface an action
        // error, or arm the retry state. Only a current genuine fetch
        // failure keeps the row actionable.
        let generation = loadGeneration
        do {
            let before = paging.earlierEventCursor(runID: runID)
            let page = try await earlierEventPage(runID: runID, before: before)
            guard !Task.isCancelled, generation == loadGeneration else { return }
            paging.mergeEventPage(page, runID: runID, before: before)
            eventsByRun = paging.eventsByRun
            earlierEventRunIDs = paging.earlierEventRunIDs
            failedEarlierEventRunIDs.remove(runID)
            if let prior = earlierEventFailureMessages.removeValue(forKey: runID),
               earlierEventActionErrorOwner == runID, actionError == prior {
                actionError = nil
                earlierEventActionErrorOwner = nil
            }
            let selected = paging.eventsByRun[runID, default: []]
            if selectedRunID == runID, events != selected { events = selected }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            let message = presentableError(error, stage: "olderEvents")
            earlierEventFailureMessages[runID] = message
            earlierEventActionErrorOwner = runID
            failedEarlierEventRunIDs.insert(runID)
            actionError = message
        }
    }

    /// One bounded earlier-events fetch. The default path pages the
    /// conversation's run store; focused regressions may replace the fetch
    /// through `earlierEventPageOverride` to prove the per-run failure and
    /// retry bookkeeping without corrupting the shared store under test.
    private func earlierEventPage(runID: UUID, before: Int?) async throws -> [RunEventRecord] {
        if let earlierEventPageOverride {
            return try await earlierEventPageOverride(runID, before, 51)
        }
        let runStore = center.runStore(for: conversationID)
        if let before {
            return try await runStore.earlierEvents(runID: runID, beforeSequence: before, limit: ThreadHistoryPager.eventWindow)
        }
        return try await runStore.recentEvents(runID: runID, limit: ThreadHistoryPager.eventWindow)
    }

    /// Test seam for `earlierEventPage`; nil (production) uses the run store.
    var earlierEventPageOverride: ((_ runID: UUID, _ before: Int?, _ limit: Int) async throws -> [RunEventRecord])?

    func loadEarlierMessages() async {
        guard !loadingEarlierMessages, hasEarlierMessages,
              let earlierMessageCursor = paging.earlierMessageCursor else { return }
        loadingEarlierMessages = true
        defer { loadingEarlierMessages = false }
        do {
            let page = try await center.conversationStore(for: conversationID).messagePage(
                conversationID: conversationID, before: earlierMessageCursor, limit: ThreadHistoryPager.earlierMessageWindow
            )
            paging.mergeMessagePage(page, before: earlierMessageCursor)
            messages = paging.messages
            hasEarlierMessages = paging.hasEarlierMessages
            try await hydrateVisibleRunDetails()
        } catch {
            actionError = presentableError(error, stage: "olderMessages")
        }
    }

    // MARK: - In-chat find

    /// Hits for the current query. Loaded, in-memory messages are searched
    /// first (this is the whole search for a RAM-only temporary chat); durable
    /// rows add older history through the SAME conversation filters the store
    /// already owns. A durable hit never replaces a loaded document, so the
    /// visible-text match stays authoritative.
    func searchHits(for query: ConversationSearchQuery) async -> ThreadSearchResult {
        guard !query.isEmpty else {
            return ThreadSearchResult(hits: [], includesDurableHistory: false)
        }
        var byID: [UUID: ThreadSearchHit] = [:]
        for hit in ThreadSearchText.hits(
            in: messages.compactMap(ThreadSearchText.document(for:)),
            query: query
        ) {
            byID[hit.messageID] = hit
        }
        var includesDurableHistory = false
        if !isTemporary {
            let durable = try? await center.environment.intelligenceStore
                .conversationMessageMatches(
                    conversationID: conversationID,
                    rawQuery: query.raw,
                    limit: 200)
            guard !Task.isCancelled else {
                return ThreadSearchResult(hits: [], includesDurableHistory: false)
            }
            if let durable {
                includesDurableHistory = true
                for match in durable where byID[match.messageID] == nil {
                    byID[match.messageID] = ThreadSearchHit(
                        messageID: match.messageID,
                        role: match.role,
                        createdAt: match.createdAt,
                        snippet: match.snippet)
                }
            }
        }
        let hits = byID.values.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.messageID.uuidString < rhs.messageID.uuidString
        }
        return ThreadSearchResult(hits: hits, includesDurableHistory: includesDurableHistory)
    }

    /// Loads a BOUNDED window around one hit when it is not in the current
    /// page window. No whole-conversation load: the store returns the target
    /// plus a fixed number of neighbours. The merge deliberately does not
    /// claim page coverage (there can be a gap between this window and the
    /// recent page), so "Load earlier" keeps its real cursor.
    func revealSearchHit(_ hit: ThreadSearchHit) async -> Bool {
        // Durable SQL can see an internal notice template that the thread
        // renders as a different concise sentence. Such a row is not a body
        // hit and must never be revealed as one.
        if let existing = messages.first(where: { $0.id == hit.messageID }),
           ThreadSearchText.document(for: existing) == nil {
            return false
        }
        if !messages.contains(where: { $0.id == hit.messageID }) {
            guard !isTemporary else { return false }
            guard let rows = try? await center.environment.intelligenceStore
                .conversationMessageWindow(
                    conversationID: conversationID,
                    around: hit.messageID,
                    before: 40,
                    after: 4),
                  !rows.isEmpty,
                  rows.contains(where: { $0.id == hit.messageID }) else { return false }
            mergeSearchWindow(rows)
        }
        guard let revealedMessage = messages.first(where: { $0.id == hit.messageID }),
              ThreadSearchText.document(for: revealedMessage) != nil else { return false }
        if timelineID(forMessageID: hit.messageID) != nil { return true }
        // An assistant reply rendered from an assistantText event only gets
        // its timeline row after that run's events are loaded. Select the
        // message's real run and retry once; never fabricate a row.
        if let runID = revealedMessage.runID,
           runs.contains(where: { $0.id == runID }) {
            await selectRun(runID)
            return timelineID(forMessageID: hit.messageID) != nil
        }
        return false
    }

    private func mergeSearchWindow(_ rows: [PersistedMessage]) {
        paging.mergeSearchWindow(rows)
        messages = paging.messages
    }

    /// Highlight offsets for one visible message. They are recomputed from the
    /// CURRENT query and the SAME visible-text projection the thread renders,
    /// so Markdown source offsets and display offsets can never be mixed.
    func searchHighlightRanges(for messageID: UUID, query rawQuery: String) -> [Range<Int>] {
        guard !rawQuery.isEmpty,
              let message = messages.first(where: { $0.id == messageID }) else { return [] }
        let query = ConversationSearchQuery(raw: rawQuery)
        guard !query.isEmpty else { return [] }
        return query.ranges(in: searchVisibleText(for: message))
    }

    func searchVisibleText(for message: PersistedMessage) -> String {
        ConversationSearchText.visibleText(role: message.role, content: message.content)
    }

    /// Timeline row id for a persisted message, verified against the current
    /// projection. Nil means the row is not rendered (e.g. a suppressed
    /// internal notice), so the caller must not scroll to a fabricated id.
    func timelineID(forMessageID messageID: UUID) -> String? {
        ThreadTimelineMessageLocation.rowID(for: messageID, items: timeline,
            messages: messages, eventsByRun: eventsByRun)
    }

    /// Global-search jump: reveal the exact message and return the id when it
    /// is genuinely visible. A deleted/foreign id returns nil; nothing is
    /// guessed.
    func jumpToMessage(id: UUID) async -> UUID? {
        let revealed = await revealSearchHit(ThreadSearchHit(
            messageID: id,
            role: "",
            createdAt: Date(),
            snippet: ""))
        return revealed && messages.contains(where: { $0.id == id }) ? id : nil
    }

    func consumePendingSearchJump() async -> UUID? {
        guard let id = ThreadSearchJumpCenter.consume(conversationID: conversationID) else {
            return nil
        }
        return await jumpToMessage(id: id)
    }

    // MARK: - Linked schedules

    var linkedScheduleCapsule: TaskScheduleCapsuleState? {
        TaskSchedulePresentation.capsule(from: linkedScheduleSummaries, now: Date())
    }

    /// Reads the plans linked to this conversation and the ACTUAL started
    /// automatic count per plan (never a count over the latest N UI rows).
    func loadLinkedSchedules() async {
        guard !isTemporary else {
            linkedScheduleSummaries = []
            return
        }
        let store = SQLiteTaskScheduleStore(database: center.environment.database)
        guard let records = try? await store.schedulesLinked(to: conversationID) else {
            linkedScheduleSummaries = []
            return
        }
        var counts: [UUID: Int] = [:]
        for record in records {
            counts[record.id] = (try? await store.startedAutomaticOccurrenceCount(
                scheduleID: record.id)) ?? 0
        }
        guard !Task.isCancelled else { return }
        linkedScheduleSummaries = TaskSchedulePresentation.summaries(
            records: records, automaticStartedCounts: counts)
    }

    /// Record page coverage separately from row identity. Merging only row IDs
    /// loses the cursor for gaps after reconnecting to a bounded live snapshot.
    /// (Both merge implementations live in the shared `ThreadHistoryPaging`
    /// extractor; the view model mirrors the results into its published rows.)
    #if canImport(AlarmKit)
    func timerSources(runID: UUID, answerID: UUID? = nil, legacyAnswerID: UUID? = nil,
                      isStreaming: Bool = false) -> [InlineTimerCardSource] {
        guard let events = eventsByRun[runID], !events.isEmpty else { return [] }
        if timerAssignmentsByRun[runID] == nil {
            timerAssignmentsByRun[runID] = .init(events: events)
        }
        return timerAssignmentsByRun[runID]?.sources(
            answerID: answerID, legacyAnswerID: legacyAnswerID, isStreaming: isStreaming) ?? []
    }
    #endif

    private nonisolated static func messageCursor(_ message: PersistedMessage) -> ConversationMessageCursor {
        .init(createdAt: message.createdAt, messageID: message.id)
    }

    private func mergeMessagePage(_ page: ConversationMessagePage, before: ConversationMessageCursor? = nil) {
        if paging.mergeMessagePage(page, before: before) { messages = paging.messages }
        if hasEarlierMessages != paging.hasEarlierMessages { hasEarlierMessages = paging.hasEarlierMessages }
    }

    func dismissActionError() {
        actionError = nil
    }

    private var timelineRevision: UInt64 = 0
    private struct TimelineKey: Equatable {
        var revision: UInt64
        var running: Bool
        var hasText: Bool
        var hasReasoning: Bool
        var approvals: [PendingApproval]
    }
    private var cachedTimelineKey: TimelineKey?
    private var cachedTimeline: [ThreadTimelineItem] = []
    private var cachedTimelineIDs: [String] = []
    private var cachedDecisionAnnotations: [ToolDecisionAnnotation] = []
    private(set) var timelineBuildCount = 0
    private var loadGeneration: UInt64 = 0

    var timelineIDs: [String] {
        _ = timeline
        return cachedTimelineIDs
    }

    /// The unified, sequence-ordered timeline for the selected run.
    var timeline: [ThreadTimelineItem] {
        let approvals = pendingApprovals
        let key = TimelineKey(revision: timelineRevision, running: showsLiveTail,
            hasText: !liveStreamedText.isEmpty, hasReasoning: !liveReasoningText.isEmpty,
            approvals: approvals)
        if cachedTimelineKey == key { return cachedTimeline }
        let visibleRunIDs = messageRunIDs
            .union(selectedRunID.map { [$0] } ?? [])
        // Decision notices are projected from the same revision as the
        // timeline: a validated automatic tool decision becomes an annotation
        // on its tool step (standalone row suppressed even before the step's
        // event page loads), while a manual decision keeps its concise row.
        // Correlation is restricted to the runs this projection actually
        // renders, so a notice can never be suppressed by an event whose step
        // is not on screen.
        let notices = ProposalDecisionPresentation.notices(
            messages: messages,
            events: eventsByRun
                .filter { visibleRunIDs.contains($0.key) }
                .values
                .flatMap { $0 }
        )
        cachedDecisionAnnotations = notices.compactMap(\.annotation)
        cachedTimeline = ThreadTimelineBuilder.buildConversation(
            messages: messages,
            runs: runs.filter { visibleRunIDs.contains($0.id) },
            eventsByRun: eventsByRun,
            liveRunID: selectedRun?.id,
            isRunning: showsLiveTail,
            liveStreamedText: liveStreamedText,
            liveReasoningText: liveReasoningText,
            pendingApprovals: pendingApprovals,
            earlierEventRunIDs: earlierEventRunIDs,
            suppressedDecisionNoticeIDs: ProposalDecisionPresentation.standaloneSuppressionIDs(in: notices)
        )
        cachedTimelineKey = key
        cachedTimelineIDs = cachedTimeline.map(\.id)
        timelineBuildCount += 1
        return cachedTimeline
    }

    /// Decision records projected onto their tool calls for the current
    /// timeline revision. Filled by `timeline`, so a view that reads it from
    /// a rendered timeline row sees exactly that revision.
    var decisionAnnotations: [ToolDecisionAnnotation] { cachedDecisionAnnotations }

    /// The live tail stays mounted while the run is active OR while the
    /// animator drains a terminal remainder — the final bubble never
    /// flickers or disappears before the persisted reply takes over.
    var showsLiveTail: Bool {
        isRunning || isDraining
    }

    // MARK: - Actions

    /// A focused button represents an explicit request, not a replacement for
    /// the text or attachments the user may already have in this composer.
    func sendExplicitAssistantRequest(_ prompt: String) async {
        await send(goalOverride: prompt, executionModeOverride: .agent,
                   includeComposerAttachments: false, preserveUnsentGoal: true)
    }

    private func preserveExplicitAssistantRequest(_ goal: String) {
        guard !goal.isEmpty else { return }
        draft += (draft.isEmpty ? "" : "\n\n") + goal
    }

    /// Sends through the canonical conversation lifecycle. Canvas and future
    /// focused surfaces may supply a contextual goal while retaining the same
    /// run owner, queue/steer path, checkpoint recovery, and live projection.
    func send(
        localComposer: Bool = false,
        goalOverride: String? = nil,
        runSurface: AgentRunSurface = .ordinary,
        canvasContext: CanvasRunContextSeed? = nil,
        executionModeOverride: AgentExecutionMode? = nil,
        includeComposerAttachments: Bool = true,
        preserveUnsentGoal: Bool = false
    ) async {
        let goal = (goalOverride ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        reconcilePlanComposerMode()
        // Temporary conversations send the ordinary agent turn: tools stay
        // enabled and the immutable public-web ceiling in ConversationCenter
        // (TemporaryChatToolPolicy + descriptor projection) is the authority
        // that decides what the model may call.
        let executionMode = executionModeOverride ?? effectiveAgentMode
        let modeSelectionAtSend = modeSelectionGeneration
        guard !isConversationMissing, !goal.isEmpty,
              let (provider, model) = center.providerAndModel(modelID: selectedModelID) else {
            if preserveUnsentGoal {
                preserveExplicitAssistantRequest(goal)
                actionError = IDELanguageRunText.t("请选择可用的模型后发送。", "Choose an available model, then send.")
            }
            return
        }
        let projectIDAtSend = selectedProjectID
        let modelIDAtSend = selectedModelID
        let inputModeAtSend = runningInputMode
        // Build 283: the Office assistant no longer receives a MANDATORY
        // per-send viewport screenshot. A default send carries the user's
        // text, the task context and the selected-document grant exactly as
        // before; the assistant inspects specific document regions (visible
        // OR offscreen) deliberately through notes.read section=officeRegion,
        // whose real PNG artifacts reach the next provider request. Actual
        // user-staged attachments and every other mode are unchanged.
        let stagedAttachments = includeComposerAttachments ? attachments : []
        // Temporary chat is text-only: the launch carries no attachments
        // while the staged files stay in the composer (and the ordinary
        // draft) untouched — the center also refuses a nonempty temporary
        // attachment request before any store/provider effect.
        let launchAttachments = isTemporary ? [] : stagedAttachments
        // Send-origin identity, captured BEFORE the first await: a send that
        // belongs to a temporary session is bound to that exact session
        // incarnation. A late success/failure (the session was Ended, or a
        // replacement session reuses the same conversation id) must never
        // restore, save, clear or persist this send's draft into another
        // generation's bucket. Ordinary sends are never gated.
        let sendOrigin = SendOrigin(
            conversationID: conversationID,
            temporaryIncarnation: isTemporary ? center.temporarySession?.incarnation : nil
        )
        // The complete original draft is kept so a failure — including a
        // context-budget rejection — restores every character, never a
        // trimmed or truncated version.
        let originalDraft = draft
        // A Canvas/contextual goal owns its own prompt; only a send that
        // actually consumed the composer draft may clear or restore it.
        let consumesComposerDraft = goalOverride == nil
        isConsumingDraft = consumesComposerDraft
        defer { isConsumingDraft = false }
        actionError = nil
        // Identity of this send's claim on the field and on the stored
        // draft, captured at the entrypoint that consumed it. Text equality
        // is not identity: the user can edit A → B → A while the send is in
        // flight, and a success must never erase that new draft.
        func makeCommit() -> ComposerSendCommit? {
            guard consumesComposerDraft else { return nil }
            return ComposerSendCommit(
                draft: originalDraft,
                // Only user-staged files belong to the composer receipt.
                // A live Office page is context for this request and must
                // never be restored as a stale user-picked attachment.
                attachments: launchAttachments,
                editorGeneration: draftGeneration,
                conversationID: conversationID
            )
        }
        if case .runningInput(let mode) = RunningInputModePolicy.sendRoute(
            isRunActive: isRunning && selectedRun != nil,
            mode: inputModeAtSend
        ), let expectedRunID = selectedRun?.id {
            // The running-input path keeps the field until the submit lands,
            // so the identity is captured before the await.
            let commit = makeCommit()
            do {
                try await center.submitRunningInput(
                    content: goal,
                    in: conversationID,
                    expectedRunID: expectedRunID,
                    mode: mode,
                    selectedModelID: modelIDAtSend,
                    workspaceID: projectIDAtSend,
                    executionMode: executionMode,
                    attachments: launchAttachments
                )
                if executionMode == .goal {
                    finishExecutionComposerSetup(selection: modeSelectionAtSend)
                }
                if let commit, sendOriginAllowsDraftMutation(sendOrigin) {
                    consumeSentDraft(commit)
                }
                pendingInputs = try await center.runningInputStore(for: conversationID)
                    .pending(conversationID: conversationID)
            } catch {
                if preserveUnsentGoal { preserveExplicitAssistantRequest(goal) }
                actionError = presentableError(error, stage: "submitRunningInput")
            }
            return
        }
        if consumesComposerDraft { draft = "" }
        // Captured after the send's own clear: from here only user edits
        // advance the generation.
        let commit = makeCommit()
        commit?.beginLaunch()
        isConsumingDraft = false
        var launchAccepted = false
        do {
            let started = try await center.startRun(
                goal: goal,
                in: conversationID,
                provider: provider,
                model: model,
                workspaceID: projectIDAtSend,
                attachments: launchAttachments,
                executionMode: executionMode,
                runSurface: runSurface,
                canvasContext: canvasContext,
                localComposer: localComposer && goalOverride == nil && !isTemporary,
                startOrigin: .explicitUserAction
            )
            // The run now owns the submitted message. Clear its durable
            // draft before awaiting the provider, so leaving and returning
            // while it runs cannot restore an already-sent prompt.
            launchAccepted = true
            if executionMode == .goal {
                finishExecutionComposerSetup(selection: modeSelectionAtSend)
            }
            if let commit, sendOriginAllowsDraftMutation(sendOrigin) {
                commit.acceptLaunch()
                draft = commit.draftAfterSuccess(currentDraft: draft, currentGeneration: draftGeneration)
                attachments = commit.attachmentsAfterSuccess(current: attachments)
            }
            // From here, emptying a newly typed draft is a real user edit,
            // not the launch's programmatic clear. Persist it normally.
            isConsumingDraft = false
            // The atomic launch returns a durable run identity immediately.
            // Subscribe before awaiting the provider loop so the UI no longer
            // waits for the first token or races a very fast completion.
            mergeRunHeaders(try await center.runStore(for: conversationID).recentRuns(conversationID: conversationID, limit: ThreadHistoryPager.runHeaderWindow))
            locallyStoppedRunIDs.remove(started.runID)
            selectedRunID = started.runID
            try await loadSelectedRunDetails()
            startLiveUpdates()
            switch await started.result.value {
            case .success:
                break
            case .failure(let error):
                throw error
            }
            await load()
        } catch {
            // Once accepted, a failed provider turn is already visible in
            // history and must not put the sent text back into the composer.
            if !launchAccepted, let commit, sendOriginAllowsDraftMutation(sendOrigin) {
                let restored = commit.failLaunch(allowTextRecovery: commit.editorStillConsumed(currentGeneration: draftGeneration))
                if restored {
                    draft = ComposerDraftStore.shared.text(for: conversationID)
                    attachments = ComposerDraftStore.shared.attachments(for: conversationID)
                }

            }
            if !launchAccepted && preserveUnsentGoal && sendOriginAllowsDraftMutation(sendOrigin) {
                preserveExplicitAssistantRequest(goal)
            }
            actionError = presentableError(error, stage: "startOrCompleteRun")
        }
    }

    /// Clears exactly the draft content a successful send consumed. Text and
    /// attachments staged while the send was in flight stay bound to the
    /// conversation; the field and the draft store each compare the identity
    /// captured at send start, so a retyped A → B → A is never erased. The
    /// draft store keeps a revision floor so a stale async merge can never
    /// resurrect the cleared revision.
    private func consumeSentDraft(_ commit: ComposerSendCommit) {
        draft = commit.draftAfterSuccess(
            currentDraft: draft,
            currentGeneration: draftGeneration
        )
        attachments = commit.attachmentsAfterSuccess(current: attachments)
        commit.commitStore()
    }

    /// The composer's explicit mode selection. RAM changes immediately and,
    /// for a durable conversation, the choice is persisted atomically so a
    /// recreated view restores it instead of the historical Agent default.
    /// Temporary sessions stay RAM-only (the center refuses durable writes).
    func selectAgentMode(_ mode: AgentExecutionMode) {
        let presentedRevision = latestPlan.flatMap { plan in
            plan.conversationID == conversationID ? Self.presentedPlanRevision(plan) : nil
        } ?? lastPresentedPlanRevision
        let changed = agentMode != mode || presentedRevision != lastPresentedPlanRevision || !hasResolvedPreferredMode
        agentMode = mode
        lastPresentedPlanRevision = presentedRevision
        // Even reselecting the same mode is a newer explicit intent while a
        // confirmation/restore is suspended. Its handoff must not override it.
        modeSelectionGeneration &+= 1
        hasResolvedPreferredMode = true
        guard changed else { return }
        guard !isTemporary else { return }
        let conversationID = conversationID
        let selection = modeSelectionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.modeSelectionGeneration == selection,
                  self.agentMode == mode, self.lastPresentedPlanRevision == presentedRevision else { return }
            do {
                try await self.center.setPreferredExecutionMode(mode, for: conversationID,
                    lastPresentedPlanRevision: presentedRevision)
            } catch {
                // The visible choice is kept (the center also retains it in
                // RAM for the next restore). Only report while this exact
                // selection is still current: a rapid A→B toggle must never
                // surface A's stale error over B.
                guard self.modeSelectionGeneration == selection,
                      self.agentMode == mode else { return }
                self.actionError = FloeL10n.l("chat.thread_detail_view_model.mode_change_not_saved")
            }
        }
    }

    private func finishExecutionComposerSetup(selection: Int) {
        // Only the next-input selection changes. The accepted run keeps its
        // explicit Agent/Goal contract; a newer user selection always wins.
        guard selection == modeSelectionGeneration else { return }
        selectAgentMode(.agent)
    }

    private func finishPendingGoalSetup(goalID: UUID) {
        guard pendingGoalSetupID == goalID else { return }
        let selection = pendingGoalSetupModeSelection
        pendingGoalSetupID = nil
        pendingGoalSetupModeSelection = nil
        if let selection { finishExecutionComposerSetup(selection: selection) }
    }

    // MARK: - Temporary chat actions

    /// The temporary-session identity a send started from. A send that
    /// belongs to no temporary session (ordinary conversation) is never
    /// gated: ordinary failure recovery is unchanged.
    private struct SendOrigin {
        let conversationID: UUID
        let temporaryIncarnation: UUID?
    }

    /// True while a late send callback may still mutate this conversation's
    /// drafts. A temporary send may do so only while its exact session
    /// incarnation is still active — or after that same identity was
    /// successfully promoted, when the conversation is a normal saved chat
    /// and ordinary recovery applies. A destroyed session (End) or a
    /// same-id replacement generation must never restore, save or clear
    /// another generation's draft.
    private func sendOriginAllowsDraftMutation(_ origin: SendOrigin) -> Bool {
        guard let incarnation = origin.temporaryIncarnation else { return true }
        if let session = center.temporarySession,
           session.conversation.id == origin.conversationID {
            return session.incarnation == incarnation
        }
        return center.lastPromotedConversationID == origin.conversationID
    }

    /// Where the UI should navigate after a toggle, if anywhere.
    enum TemporaryNavigation: Equatable {
        case openConversation(UUID)
        case openNewTask
        var id: UUID {
            switch self {
            case .openConversation(let id): id
            case .openNewTask: UUID()
            }
        }
    }

    /// Toggles temporary mode for this conversation. The New Task launchpad
    /// (`home.temporary.toggle`) is the ONLY UI entry that starts a temporary
    /// chat; this programmatic toggle remains for an explicit in-thread
    /// conversion (empty conversations convert in place, populated ones spawn
    /// a separate session) and for the lifecycle tests. Returns the
    /// navigation target when the visible conversation changes.
    @discardableResult
    func toggleTemporaryChat() async -> TemporaryNavigation? {
        do {
            let outcome = try await center.toggleTemporaryChat(for: conversationID)
            switch outcome {
            case .temporaryActive(let id):
                if id != conversationID {
                    // Separate session: the caller swaps the visible thread.
                    return .openConversation(id)
                }
                // In-place conversion: the same view switches to ephemeral.
                temporaryDraftHandoffPending = false
                return nil
            case .restoredOrdinary(let id):
                if id != conversationID {
                    return .openConversation(id)
                }
                // Hand the RAM draft back without persisting it yet.
                temporaryDraftHandoffPending = !draft.isEmpty
                return nil
            case .requiresExplicitAction:
                // Messages exist: only End / Keep as saved may leave.
                return nil
            }
        } catch {
            actionError = presentableError(error, stage: "toggleTemporaryChat")
            return nil
        }
    }

    /// Ends the temporary chat: cancels owned runs and discards RAM content.
    /// A launchpad-direct session leaves no durable conversation, so the
    /// caller returns to the fresh-task surface. The action binds to THIS
    /// view's conversation identity: a late callback from an old view can
    /// never destroy a replacement session.
    @discardableResult
    func endTemporaryChat() async -> TemporaryNavigation? {
        guard isTemporary,
              let session = center.temporarySession,
              session.conversation.id == conversationID else {
            return nil
        }
        // Bind the destroy to the exact session epoch this view is showing:
        // a replacement session that reuses the same conversation id must
        // never be destroyed by this view's late callback.
        let boundID = conversationID
        let boundIncarnation = session.incarnation
        let target = await center.endTemporaryChat(
            expectedConversationID: boundID,
            expectedIncarnation: boundIncarnation
        )
        switch target {
        case .conversation(let id):
            temporaryKeepState = .idle
            temporaryDraftHandoffPending = false
            return .openConversation(id)
        case .newTask:
            temporaryKeepState = .idle
            temporaryDraftHandoffPending = false
            return .openNewTask
        case .unavailable:
            // The identity this view ended is no longer the active session
            // (a replacement already exists): a stale callback must not
            // mutate this view's Keep surface or navigate anywhere.
            return nil
        }
    }

    /// Keeps the temporary conversation as an ordinary saved chat. Atomic
    /// and idempotent; a failure leaves the RAM session fully recoverable.
    /// Binds to this view's conversation identity so a stale callback from
    /// an old view cannot promote a replacement session; every completion
    /// mutation is additionally gated on the center confirming THIS identity
    /// as the operation's outcome (a leave + replacement in the meantime
    /// must not be reflected here as success/retry).
    func keepTemporaryChat() async {
        guard temporaryKeepState != .saving else { return }
        guard isTemporary,
              let session = center.temporarySession,
              session.conversation.id == conversationID else {
            return
        }
        let boundID = conversationID
        // Epoch binding: a stale Keep from this view can never promote a
        // replacement generation that reuses the same conversation id.
        let boundIncarnation = session.incarnation
        temporaryKeepState = .saving
        actionError = nil
        do {
            _ = try await center.keepTemporaryChat(
                expectedConversationID: boundID,
                expectedIncarnation: boundIncarnation
            )
            // The save settled for this exact identity only if the center
            // recorded it as the promoted conversation. A session destroyed
            // while this save was in flight (leave + replacement) returns
            // committed truth without owning this view; do not flip state,
            // migrate drafts or reload on its behalf.
            guard center.lastPromotedConversationID == boundID else { return }
            temporaryKeepState = .idle
            temporaryDraftHandoffPending = false
            // Reload from the now-durable stores; identity is unchanged.
            await load()
        } catch ConversationCenter.TemporaryKeepError.tailPending {
            // Committed save, tail still syncing: the honest UI state — but
            // only while this identity is still the live temporary session.
            guard center.isTemporaryConversation(boundID) else { return }
            temporaryKeepState = .partialRetry
        } catch {
            guard center.isTemporaryConversation(boundID) else { return }
            let message = error.localizedDescription
            temporaryKeepState = .failed(message)
            actionError = presentableError(error, stage: "keepTemporaryChat")
        }
    }

    /// The mode a temporary conversation actually sends with. It must keep
    /// tools ENABLED: forcing `.chat` disabled tool execution entirely, which
    /// silently contradicted the audited read-only ceiling the temporary
    /// request is supposed to enforce. A temporary chat therefore runs the
    /// ordinary `.agent` turn (never plan/goal, whose durable records a
    /// temporary session never writes) and the immutable ceiling in
    /// ConversationCenter narrows the catalog to verified reads.
    var effectiveAgentMode: AgentExecutionMode {
        isTemporary ? .agent : agentMode
    }

    /// Draft-store write gate for the composer: after a temporary toggle-off,
    /// text typed during the ephemeral phase must not flush until the user
    /// edits it again (a real change re-arms ordinary persistence).
    var shouldPersistDraftEdits: Bool {
        !temporaryDraftHandoffPending
    }

    /// Called by the composer on every real draft change; the first edit
    /// after a handoff re-arms ordinary draft persistence.
    func noteDraftEditedByUser() {
        if temporaryDraftHandoffPending {
            temporaryDraftHandoffPending = false
        }
    }

    /// Explicit user reconciliation for this conversation's durable media jobs
    /// (submitted through `video.generate`). Polls every non-terminal job once
    /// and surfaces any user-presentable error through `actionError`. A job
    /// whose status query is temporarily unavailable keeps its prior durable
    /// state and is picked up by the next automatic or explicit reconcile; it
    /// never changes the overall task state.
    func refreshMediaJobs() async {
        let store = MediaGenerationJobStore(database: center.environment.database)
        guard let jobs = try? await store.jobs(owner: .conversation(conversationID)) else {
            actionError = FloeL10n.l("chat.thread_detail_view_model.media_task_status_is_temporarily_unavailable")
            return
        }
        var firstError: String?
        for job in jobs where !job.state.isTerminal {
            do {
                _ = try await center.environment.mediaGenerationService.refreshVideoJob(jobID: job.id)
            } catch {
                firstError = firstError ?? error.localizedDescription
            }
        }
        if let firstError {
            actionError = FloeL10n.l("chat.thread_detail_view_model.some_media_task_statuses_could_not", firstError)
        }
    }

    private static func presentedPlanRevision(_ plan: PlanDraft) -> String? {
        guard plan.status == .awaitingInput || plan.status == .ready else { return nil }
        return "\(plan.id.uuidString):\(plan.revision)"
    }

    private func reconcilePlanComposerMode() {
        guard !isTemporary, let plan = latestPlan, plan.conversationID == conversationID,
              let revision = Self.presentedPlanRevision(plan),
              lastPresentedPlanRevision != revision else { return }
        lastPresentedPlanRevision = revision
        // A new card completes Plan input, not the plan's authorization.
        // Chat/Goal choices (including fail-closed Chat) remain untouched.
        if agentMode == .plan { selectAgentMode(.agent) }
    }

    /// The top strip belongs to the current live round, never to historical
    /// conversation metadata. Retiring it does not complete or erase steps.
    var presentedTaskChecklist: TaskChecklist? {
        guard let checklist = taskChecklist, checklist.conversationID == conversationID,
              let run = selectedRun, checklist.runID == run.id,
              isRunning, center.hasLiveOwner(runID: run.id),
              !RunStateLocalizer.isTerminal(run.state), !checklist.isFinished else { return nil }
        return checklist
    }

    /// Cancels the selected run.
    func cancel() async {
        guard let run = selectedRun else { return }
        let runID = run.id
        locallyStoppedRunIDs.insert(runID)
        animator.cancel()
        reasoningAnimator.cancel()
        isDraining = false
        // Stop the composer immediately; persistence/live events will still
        // deliver the authoritative cancelled terminal state afterwards.
        isRunning = false
        actionError = nil
        do { try await center.stopRunFromComposer(run) }
        catch { actionError = error.localizedDescription }
    }

    /// Compact inline status for the selected live run (context compression)
    /// or a recoverable tool settlement. It is a status line, never a modal,
    /// and the spinner is reserved for real compaction work.
    @Published private(set) var compactionStatus: String?
    @Published private(set) var isCompacting = false

    private enum InlineStatusSource: Equatable {
        case none
        case compression
        case outcome
        case manual
    }

    /// Last typed compression snapshot applied for the observed live run.
    /// Kept so an identical re-read is a no-op and cannot overwrite a newer
    /// settlement note with stale wording.
    private var liveCompression: ContextCompressionSnapshot?
    /// Newest call-correlated outcome note already projected, if any.
    private var liveOutcomeCallID: String?
    private var inlineStatusSource: InlineStatusSource = .none
    /// Fence for typed live feedback. It advances whenever the observed live
    /// task is replaced or stopped, so a snapshot read that completes after
    /// the switch is discarded instead of overwriting the new run's status.
    private var liveFeedbackGeneration: UInt64 = 0

    func requestManualCompaction() {
        guard !isCompacting else { return }
        isCompacting = true
        inlineStatusSource = .manual
        compactionStatus = FloeL10n.l("chat.thread_detail_view_model.compacting_context")
        Task {
            defer { isCompacting = false }
            do {
                compactionStatus = try await center.requestManualCompaction(conversationID: conversationID, modelID: selectedModelID)
            } catch {
                compactionStatus = FloeL10n.l("chat.thread_detail_view_model.compaction_did_not_finish", error.localizedDescription)
            }
        }
    }

    /// The in-flight pre-switch history cleanup for the composer's model
    /// selection. A newer switch replaces (cancels) the older attempt; an
    /// in-flight pass for a left conversation or a superseded selection can
    /// never publish status over the newer state.
    private var modelSwitchHistoryTask: Task<Void, Never>?

    /// Recoverable history cleanup fired the moment the user's composer
    /// selection changes, BEFORE the smaller-window model ever receives a
    /// dispatch. The durable decision/commit rules live in
    /// ``ModelSwitchHistoryPreparer`` (FloeAgentRuntime); this glue only owns
    /// the task identity and the honest status surface. Fitting histories are
    /// a silent local no-op (no provider call, nothing rendered); a completed
    /// cleanup reuses the existing compaction status line; a failed or stale
    /// attempt leaves the original history, checkpoint and selection untouched
    /// and reports through the same status line. The next dispatch keeps its
    /// existing in-run compaction safety net either way, and answers always
    /// come from the model the user currently sees as selected.
    func handleModelSwitchForHistory(previousModelID: UUID?, incoming: ModelProfile) {
        guard !isTemporary, incoming.id != previousModelID else { return }
        let conversationID = self.conversationID
        let toolsEnabledForNextRun = effectiveAgentMode.toolsEnabled
        modelSwitchHistoryTask?.cancel()
        modelSwitchHistoryTask = Task { [weak self] in
            guard let self else { return }
            let outcome: ModelSwitchHistoryPreparer.Outcome
            do {
                outcome = try await self.center.prepareHistoryForIncomingModel(
                    conversationID: conversationID,
                    outgoingModelID: previousModelID,
                    incomingModelID: incoming.id,
                    toolsEnabledForNextRun: toolsEnabledForNextRun
                )
            } catch is CancellationError {
                return
            } catch {
                // Stale/failure paths persisted nothing: the durable history
                // and checkpoints are exactly as before the switch.
                guard !Task.isCancelled, self.conversationID == conversationID,
                      self.selectedModelID == incoming.id else { return }
                self.compactionStatus = FloeL10n.l(
                    "chat.thread_detail_view_model.compaction_did_not_finish",
                    error.localizedDescription
                )
                return
            }
            guard !Task.isCancelled, self.conversationID == conversationID,
                  self.selectedModelID == incoming.id else { return }
            switch outcome {
            case .compacted(let before, let after, _):
                self.compactionStatus = FloeL10n.l(
                    "remote.conversation_center.context_compacted_about_tokens_the_full",
                    before, after
                )
            case .noHistory, .fits, .busy, .stale:
                // Silent: nothing needed changing, a run owns the conversation,
                // or the durable state was left untouched by design. The user
                // can still run the explicit manual compaction at any time.
                break
            }
        }
    }

    // MARK: - Typed live feedback (context compression / tool settlement)

    /// Projects one real compression snapshot. Sizing is deliberately a
    /// non-spinning, non-chattering phase; compacting/overflow may spin;
    /// compacted/failed/schema-reduced keep their exact wording. An identical
    /// re-read is a no-op so a later event cannot overwrite a newer note with
    /// stale compaction text.
    private func applyLiveCompression(_ snapshot: ContextCompressionSnapshot?) {
        guard let snapshot else { return }
        guard snapshot != liveCompression else { return }
        liveCompression = snapshot
        guard let display = Self.compressionDisplay(snapshot) else {
            // A fast idle/sizing pass is not compaction. Never show a spinner
            // for it, and never replace a real compacted/failed result.
            if inlineStatusSource == .compression, isCompacting {
                compactionStatus = nil
                inlineStatusSource = .none
            }
            return
        }
        compactionStatus = display.text
        isCompacting = display.spins
        inlineStatusSource = .compression
    }

    /// The one mapping from a real phase to visible copy. `nil` means the
    /// phase is deliberately quiet (idle/sizing) and has no spinner.
    private static func compressionDisplay(
        _ snapshot: ContextCompressionSnapshot
    ) -> (text: String, spins: Bool)? {
        switch snapshot.phase {
        case .idle, .sizing:
            return nil
        case .compacting:
            return (FloeL10n.l("chat.thread_detail_view_model.auto_compacting_context"), true)
        case .compacted:
            return (compactedStatusText(snapshot), false)
        case .failed:
            return (
                ChatBilingualCatalog.localized(
                    key: "chat.thread_detail_view_model.context_compaction_failed_preserved",
                    en: "Context compaction failed; the original messages and tool evidence were preserved.",
                    zh: "上下文压缩失败，原始消息与工具证据均已保留。"
                ),
                false
            )
        case .overflowRecovery:
            return (
                ChatBilingualCatalog.localized(
                    key: "chat.thread_detail_view_model.context_overflow_recovery",
                    en: "The model reported a context overflow; compacting once and retrying.",
                    zh: "模型报告上下文溢出，正在压缩一次并重试。"
                ),
                true
            )
        case .schemasReduced:
            return (
                ChatBilingualCatalog.localized(
                    key: "chat.thread_detail_view_model.tool_schemas_reduced",
                    en: "Tool definitions were reduced to fit this model's context window.",
                    zh: "已精简工具定义以适配此模型的上下文窗口。"
                ),
                false
            )
        }
    }

    private static func compactedStatusText(_ snapshot: ContextCompressionSnapshot) -> String {
        guard let before = snapshot.beforeTokens, let after = snapshot.afterTokens else {
            return ChatBilingualCatalog.localized(
                key: "chat.thread_detail_view_model.context_compacted",
                en: "Context compacted.",
                zh: "上下文已压缩。"
            )
        }
        return FloeL10n.l(
            "chat.thread_detail_view_model.context_compacted_about_tokens",
            before,
            after
        )
    }

    /// Projects one settlement class for its exact call. Only outcomes that
    /// help the user understand a wait/recoverable/partial state are shown;
    /// completed, failed and cancelled already have their own truthful card
    /// and must never be restated as success here.
    private func applyToolOutcome(_ classification: ToolOutcomeClassification?) {
        guard let classification else { return }
        guard classification.callID != liveOutcomeCallID || inlineStatusSource != .outcome else {
            return
        }
        guard let note = Self.toolOutcomeNote(classification) else {
            // A silent class for a DIFFERENT call must not erase a real wait
            // note produced by another call in the same parallel batch. Only
            // the same call being reclassified can retire its own note.
            if inlineStatusSource == .outcome, liveOutcomeCallID == classification.callID {
                liveOutcomeCallID = nil
                compactionStatus = nil
                inlineStatusSource = .none
            }
            return
        }
        liveOutcomeCallID = classification.callID
        compactionStatus = note
        isCompacting = false
        inlineStatusSource = .outcome
    }

    private static func toolOutcomeNote(_ classification: ToolOutcomeClassification) -> String? {
        switch classification.kind {
        case .waitingForResource:
            return ChatBilingualCatalog.localized(
                key: "chat.thread_detail_view_model.tool_outcome_waiting_for_resource",
                en: "Background work is still running; other tools remain available.",
                zh: "后台作业仍在运行，其他工具仍可使用。"
            )
        case .waitingForUser:
            return ChatBilingualCatalog.localized(
                key: "chat.thread_detail_view_model.tool_outcome_waiting_for_user",
                en: "A call is waiting for your action before it can continue.",
                zh: "有调用等待你处理后才能继续。"
            )
        case .denied:
            return ChatBilingualCatalog.localized(
                key: "chat.thread_detail_view_model.tool_outcome_denied",
                en: "A call was not authorized; other tools remain available.",
                zh: "有调用未获授权，其他工具仍可使用。"
            )
        case .recoverableDesign:
            return ChatBilingualCatalog.localized(
                key: "chat.thread_detail_view_model.tool_outcome_recoverable_design",
                en: "A call needs a corrected target or arguments before it can be retried.",
                zh: "有调用需要修正目标或参数后才能重试。"
            )
        case .partial:
            return ChatBilingualCatalog.localized(
                key: "chat.thread_detail_view_model.tool_outcome_partial",
                en: "A call produced partial evidence; the retained result is still available.",
                zh: "有调用只产生了部分证据，已保留的结果仍可查看。"
            )
        case .noProgress:
            return ChatBilingualCatalog.localized(
                key: "chat.thread_detail_view_model.tool_outcome_no_progress",
                en: "The unchanged approach stopped making progress; a different approach is needed.",
                zh: "重复方式未取得进展，需要换一种方式。"
            )
        case .completed, .failed, .cancelled:
            return nil
        }
    }

    private func clearLiveOutcomeNote() {
        guard inlineStatusSource == .outcome else { return }
        liveOutcomeCallID = nil
        // Restore the last real compaction result instead of discarding a
        // preserved failure/compacted status with the transient note.
        if let snapshot = liveCompression, let display = Self.compressionDisplay(snapshot) {
            compactionStatus = display.text
            isCompacting = display.spins
            inlineStatusSource = .compression
        } else {
            compactionStatus = nil
            isCompacting = false
            inlineStatusSource = .none
        }
    }

    /// A snapshot read is only applied when it still belongs to the live task
    /// the caller started. A late read from a replaced run fails this fence.
    private func refreshLiveCompression(
        service: ConversationRunService,
        runID: UUID,
        generation: UInt64
    ) async {
        let snapshot = await service.snapshot()
        guard !Task.isCancelled,
              generation == liveFeedbackGeneration,
              selectedRunID == runID else { return }
        applyLiveCompression(snapshot.contextCompression)
    }

    /// Correlates the classified call exactly; a parallel batch may settle
    /// several calls before their result events are published.
    private func applyLatestToolOutcome(
        callID: String,
        service: ConversationRunService,
        runID: UUID,
        generation: UInt64
    ) async {
        let snapshot = await service.snapshot()
        guard !Task.isCancelled,
              generation == liveFeedbackGeneration,
              selectedRunID == runID,
              let classification = snapshot.toolOutcome(callID: callID) else { return }
        applyToolOutcome(classification)
    }

    /// Older runtimes publish compaction only through liveness/state. Keep the
    /// honest historical wording for that case; the typed path above owns
    /// every phase a current runtime reports.
    private func applyLegacyCompactionState(_ stateName: String) {
        if liveCompression == nil, stateName == "compacting" {
            compactionStatus = FloeL10n.l("chat.thread_detail_view_model.auto_compacting_context")
            isCompacting = true
            inlineStatusSource = .compression
            return
        }
        if stateName != "compacting", isCompacting, inlineStatusSource == .compression {
            compactionStatus = FloeL10n.l("chat.thread_detail_view_model.the_compaction_check_finished_without_replacing")
            isCompacting = false
        }
    }

    func exportStructuredConversation() async -> (url: URL, lease: ScratchLeaseToken)? {
        do { return try await center.exportStructuredConversation(conversationID: conversationID) }
        catch { actionError = FloeL10n.l("chat.thread_detail_view_model.export_did_not_finish", error.localizedDescription); return nil }
    }

    func editPendingInput(_ input: PendingUserInput, content: String) async {
        do {
            try await center.editPendingInput(id: input.id, content: content)
            await refreshPendingInputs()
        } catch {
            actionError = error.localizedDescription
            await refreshPendingInputs()
        }
    }

    // MARK: - Queued-message edit sheet

    func beginEditingPendingInput(_ input: PendingUserInput) {
        pendingInputEdit = PendingInputEditModel(input: input)
    }

    func dismissPendingInputEdit() {
        pendingInputEdit = nil
    }

    /// Persists the active edit sheet's text. Returns `.saved` only after the
    /// durable write committed; failures return a presentable message and
    /// whether retrying the same row is still meaningful. Re-entrant calls
    /// while a save is in flight return `.ignored` without a second write.
    @discardableResult
    func savePendingInputEdit(_ edit: PendingInputEditModel, text: String) async -> PendingInputSaveOutcome {
        guard pendingInputEdit?.id == edit.id, !edit.isSaving else { return .ignored }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let error = PendingInputEditError.empty
            return .failed(message: error.localizedDescription, canRetry: false)
        }
        if trimmed == edit.input.content {
            pendingInputEdit = nil
            return .saved
        }
        edit.isSaving = true
        do {
            try await center.editPendingInput(
                id: edit.input.id,
                content: trimmed,
                expectedUpdatedAt: edit.input.updatedAt
            )
        } catch {
            edit.isSaving = false
            guard pendingInputEdit?.id == edit.id else { return .ignored }
            if error is CancellationError { return .ignored }
            let mapped: PendingInputEditError
            if let editError = error as? PendingInputEditError {
                mapped = editError
            } else {
                mapped = .storageFailure(error.localizedDescription)
            }
            await refreshPendingInputs()
            return .failed(message: mapped.localizedDescription, canRetry: mapped.allowsRetry)
        }
        edit.isSaving = false
        // The write already committed; a follow-up read failure must not
        // report the save as failed or invite a duplicate submission.
        await refreshPendingInputs()
        if pendingInputEdit?.id == edit.id { pendingInputEdit = nil }
        return .saved
    }

    /// Moves a failed edit's text back into the ordinary composer without
    /// overwriting any unsent composer draft. The user reviews and sends it
    /// through the normal path.
    func restorePendingInputEditToComposer(_ edit: PendingInputEditModel, text: String) {
        guard pendingInputEdit?.id == edit.id,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft += (draft.isEmpty ? "" : "\n\n") + text
        pendingInputEdit = nil
    }

    private func refreshPendingInputs() async {
        if let rows = try? await center.runningInputStore(for: conversationID)
            .pending(conversationID: conversationID) {
            pendingInputs = rows
        }
    }

    func removePendingInput(_ input: PendingUserInput) async {
        do {
            try await center.removePendingInput(id: input.id)
            await refreshPendingInputs()
        } catch {
            actionError = error.localizedDescription
            await refreshPendingInputs()
        }
    }

    func movePendingInput(_ input: PendingUserInput, offset: Int) async {
        var queued = pendingInputs.filter { $0.status == .queued }
        guard let source = queued.firstIndex(where: { $0.id == input.id }) else { return }
        let destination = source + offset
        guard queued.indices.contains(destination) else { return }
        queued.swapAt(source, destination)
        do {
            try await center.reorderPendingInputs(
                conversationID: conversationID,
                orderedIDs: queued.map(\.id)
            )
            await refreshPendingInputs()
        } catch {
            actionError = error.localizedDescription
            await refreshPendingInputs()
        }
    }

    func promotePendingInput(_ input: PendingUserInput) async {
        guard let runID = selectedRun?.id, isRunning else { return }
        do {
            try await center.promoteToSteer(inputID: input.id, expectedRunID: runID)
            await refreshPendingInputs()
        } catch {
            actionError = error.localizedDescription
            await refreshPendingInputs()
        }
    }

    /// Three-dot "back to queue": withdraws a steer that the runtime has
    /// not consumed yet. A consumed steer throws at the center boundary and
    /// the row stays honest — sent content is never disguised as queued.
    func demotePendingInput(_ input: PendingUserInput) async {
        do {
            try await center.demoteSteerToQueued(id: input.id)
            await refreshPendingInputs()
        } catch {
            actionError = error.localizedDescription
            await refreshPendingInputs()
        }
    }

    /// Resumes the selected durable run without duplicating its user message.
    func retry() {
        if canContinueTruncatedAnswer {
            continueTruncatedAnswer()
            return
        }
        guard canContinue, !isContinuing, let runID = selectedRun?.id else { return }
        // Capture the model in the button action, before scheduling any
        // asynchronous preparation or allowing the picker to change again.
        guard let modelID = center.providerAndModel(modelID: selectedModelID)?.1.id else {
            actionError = ConversationCenter.resumeModelUnavailable.localizedDescription
            return
        }
        isContinuing = true
        actionError = nil
        Task { await resumeSelectedRun(runID: runID, modelID: modelID) }
    }

    /// One-tap continuation of a length-truncated final answer. Prefers the
    /// composer's selected model, never touches the draft or staged
    /// attachments, and latches `isContinuing` synchronously before any await.
    func continueTruncatedAnswer() {
        guard canContinueTruncatedAnswer, !isContinuing, let runID = selectedRun?.id else { return }
        let preferredID = selectedModelID ?? selectedRun?.modelID
        guard let modelID = center.providerAndModel(modelID: preferredID)?.1.id else {
            actionError = ConversationCenter.resumeModelUnavailable.localizedDescription
            return
        }
        isContinuing = true
        actionError = nil
        Task { await resumeTruncatedAnswer(runID: runID, modelID: modelID) }
    }

    private func resumeTruncatedAnswer(runID: UUID, modelID: UUID) async {
        defer { isContinuing = false }
        do {
            let started = try await center.continueTruncatedAnswer(
                runID: runID,
                startOrigin: .explicitUserAction,
                conversationID: conversationID,
                selectedModelID: modelID
            )
            mergeRunHeaders(try await center.runStore(for: conversationID).recentRuns(conversationID: conversationID, limit: ThreadHistoryPager.runHeaderWindow))
            locallyStoppedRunIDs.remove(started.runID)
            selectedRunID = started.runID
            try await loadSelectedRunDetails()
            await load()
            startLiveUpdates()
        } catch {
            actionError = presentableError(error, stage: "continueTruncatedAnswer")
        }
    }

    private func resumeSelectedRun(runID: UUID, modelID: UUID) async {
        defer { isContinuing = false }
        do {
            let started = try await center.retry(
                runID: runID,
                startOrigin: .explicitUserAction,
                conversationID: conversationID,
                selectedModelID: modelID
            )
            mergeRunHeaders(try await center.runStore(for: conversationID).recentRuns(conversationID: conversationID, limit: ThreadHistoryPager.runHeaderWindow))
            locallyStoppedRunIDs.remove(started.runID)
            selectedRunID = started.runID
            try await loadSelectedRunDetails()
            startLiveUpdates()
        } catch {
            actionError = presentableError(error, stage: "retryRun")
        }
    }

    /// Records the exact failing phase without leaking task text or file
    /// contents. Cocoa's generic code 259 is replaced with an actionable app
    /// message instead of the misleading system-wide "format incorrect" text.
    private func presentableError(_ error: Error, stage: String) -> String {
        let nsError = error as NSError
        let detail = String(
            error.localizedDescription
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(500)
        )
        logger.error(
            "threadActionFailed conversation=\(conversationID.uuidString) stage=\(stage) domain=\(nsError.domain) code=\(nsError.code) detail=\(detail)"
        )
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == CocoaError.fileReadCorruptFile.rawValue {
            return FloeL10n.l("chat.thread_detail_view_model.failed_to_read_task_data_choose", stage)
        }
        if let floeError = error as? FloeError,
           case .syncUnavailable(let reason) = floeError {
            if reason.localizedCaseInsensitiveContains("approval") {
                return FloeL10n.l("chat.thread_detail_view_model.the_auto_approval_model_is_temporarily")
            }
            return FloeL10n.l("chat.thread_detail_view_model.the_sync_service_is_temporarily_unavailable")
        }
        return error.localizedDescription
    }

    /// Resolves a pending approval on this thread.
    func resolve(_ approval: PendingApproval, decision: ApprovalDecision) async {
        await center.resolve(approval, decision: decision)
    }

    func acceptLatestPlan(as execution: PlanExecutionRecommendation? = nil) async {
        guard let latestPlan else { return }
        guard latestPlan.status == .ready, latestPlan.isDecisionComplete else {
            actionError = FloeL10n.l("chat.thread_detail_view_model.the_plan_still_needs_revision_and")
            return
        }
        guard !isAcceptingPlan,
              let (provider, model) = center.providerAndModel(modelID: selectedModelID) else {
            actionError = FloeL10n.l("chat.thread_detail_view_model.choose_an_available_model_first_and")
            return
        }
        isAcceptingPlan = true
        defer { isAcceptingPlan = false }
        let selectedExecution = execution ?? latestPlan.executionRecommendation ?? .normal
        let modeSelectionAtStart = modeSelectionGeneration
        do {
            try await center.withPlanExecutionHandoff(latestPlan, in: conversationID) { token in
                let receipt = try await self.center.confirmPlan(latestPlan, in: self.conversationID, execution: selectedExecution)
                self.latestPlan = receipt.snapshot.plan
                if let goal = receipt.goal { self.activeGoal = goal }
                await self.center.nativeConversationDidChange(self.conversationID)
                try await self.launchConfirmedPlan(receipt, provider: provider, model: model,
                    modeSelectionAtStart: modeSelectionAtStart, handoffID: token)
            }
        } catch {
            let message = error.localizedDescription
            // A failed confirmation transaction leaves the ready draft. A
            // failed first launch keeps the same explicit retry in history.
            await load()
            actionError = message
        }
    }

    func canRetryConfirmedPlan(_ message: PersistedMessage) -> Bool {
        guard !isAcceptingPlan, !isRunning, message.conversationID == conversationID,
              message.runID == nil, let snapshot = PlanConfirmationSnapshot.from(message: message),
              latestPlan == snapshot.plan else { return false }
        return !runs.contains { $0.id == snapshot.executionRunID }
    }

    /// Only an explicit history-card action retries a confirmation whose run
    /// was never inserted. Existing runs retain their ordinary Continue path.
    func retryConfirmedPlan(_ snapshot: PlanConfirmationSnapshot) async {
        guard snapshot.plan.conversationID == conversationID, !isAcceptingPlan else { return }
        guard let (provider, model) = center.providerAndModel(modelID: selectedModelID) else {
            actionError = FloeL10n.l("chat.thread_detail_view_model.choose_an_available_model_first_and")
            return
        }
        isAcceptingPlan = true
        defer { isAcceptingPlan = false }
        actionError = nil
        let modeSelectionAtStart = modeSelectionGeneration
        do {
            if let existing = try await center.runStore(for: conversationID).run(id: snapshot.executionRunID) {
                guard existing.conversationID == conversationID else { throw FloeError.unauthorized }
                selectedRunID = existing.id
                await load()
                return
            }
            let receipt = try await center.environment.intelligenceStore.planConfirmationForLaunch(
                snapshot, conversationID: conversationID)
            try await center.withPlanExecutionHandoff(receipt.snapshot.plan, in: conversationID) { token in
                try await self.launchConfirmedPlan(receipt, provider: provider, model: model,
                    modeSelectionAtStart: modeSelectionAtStart, handoffID: token)
            }
        } catch {
            let message = error.localizedDescription
            await load()
            actionError = message
        }
    }

    private func launchConfirmedPlan(
        _ receipt: PlanConfirmationReceipt, provider: ProviderProfile, model: ModelProfile,
        modeSelectionAtStart: Int, handoffID: UUID
    ) async throws {
        let confirmation = receipt.snapshot
        if let existing = try await center.runStore(for: conversationID).run(id: confirmation.executionRunID) {
            guard existing.conversationID == conversationID else { throw FloeError.unauthorized }
            selectedRunID = existing.id
            await load()
            return
        }
        let started = try await center.startRun(
            goal: confirmation.executionPrompt,
            in: conversationID,
            provider: provider,
            model: model,
            workspaceID: selectedProjectID,
            executionMode: confirmation.execution == .goal ? .goal : .agent,
            newRunID: confirmation.executionRunID,
            reusingUserMessageID: confirmation.messageID,
            expectedGoal: receipt.goal.map { (id: $0.id, revision: $0.revision ?? 1) },
            planExecutionHandoffID: handoffID,
            startOrigin: .explicitUserAction
        )
        finishExecutionComposerSetup(selection: modeSelectionAtStart)
        locallyStoppedRunIDs.remove(started.runID)
        selectedRunID = started.runID
        await load()
    }

    @discardableResult
    func createGoal(
        objective: String,
        criteria: [String],
        blockingConditions: [String],
        stoppingConditions: [String]
    ) async -> Bool {
        let cleanObjective = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanObjective.isEmpty else { return false }
        guard !isChangingGoal,
              let (provider, model) = center.providerAndModel(modelID: selectedModelID) else {
            actionError = FloeL10n.l("chat.thread_detail_view_model.choose_an_available_model_first_and")
            return false
        }
        isChangingGoal = true
        actionError = nil
        defer { isChangingGoal = false }
        let modeSelectionAtStart = modeSelectionGeneration
        let cleanCriteria = criteria.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let goalCriteria = cleanCriteria.isEmpty
            ? [FloeL10n.l("chat.thread_detail_view_model.the_goal_was_verified_with_inspectable")]
            : cleanCriteria
        var goal = ConversationGoal(
            id: pendingGoalSetupID ?? UUID(),
            conversationID: conversationID,
            objective: cleanObjective,
            blockingConditions: blockingConditions.filter { !$0.isEmpty },
            stoppingConditions: stoppingConditions.filter { !$0.isEmpty },
            acceptanceCriteria: goalCriteria.map { GoalCriterion(text: $0) },
            steps: [GoalStep(title: FloeL10n.l("chat.thread_detail_view_model.advance_goal"), status: .inProgress, order: 0)],
            status: .active,
            progress: GoalProgress(startedAt: Date())
        )
        if pendingGoalSetupID == nil { pendingGoalSetupModeSelection = modeSelectionAtStart }
        pendingGoalSetupID = goal.id
        do {
            if let running = runs.first, center.hasLiveOwner(runID: running.id), running.endedAt == nil,
               try await center.environment.intelligenceStore.goal(id: goal.id) == nil {
                let blockers = goal.blockingConditions?.joined(separator: "\n") ?? ""
                let stops = goal.stoppingConditions?.joined(separator: "\n") ?? ""
                try await center.submitRunningInput(content: "Goal: \(cleanObjective)\nBlocking conditions:\n\(blockers)\nStopping conditions:\n\(stops)",
                    in: conversationID, expectedRunID: running.id, mode: .queue,
                    selectedModelID: model.id, workspaceID: selectedProjectID,
                    executionMode: .goal, attachments: [], goalDefinition: goal)
                finishPendingGoalSetup(goalID: goal.id)
                await load()
                return true
            }
            if let saved = try await center.environment.intelligenceStore.goal(id: goal.id) {
                guard saved.conversationID == conversationID, saved.status == .active,
                      saved.objective == goal.objective,
                      saved.acceptanceCriteria.map(\.text) == goal.acceptanceCriteria.map(\.text),
                      saved.blockingConditions == goal.blockingConditions,
                      saved.stoppingConditions == goal.stoppingConditions else {
                    actionError = FloeL10n.l("goal.saved_setup_resume")
                    return false
                }
                goal = saved // Preserve its revision, progress and evidence.
            } else {
                try await center.environment.intelligenceStore.saveGoal(goal)
            }
            activeGoal = goal
            let blockers = blockingConditions.filter { !$0.isEmpty }.map { "- \($0)" }.joined(separator: "\n")
            let stops = stoppingConditions.filter { !$0.isEmpty }.map { "- \($0)" }.joined(separator: "\n")
            let started = try await center.startRun(
                goal: "Goal: \(cleanObjective)\nBlocking conditions:\n\(blockers)\nStopping conditions:\n\(stops)",
                in: conversationID,
                provider: provider,
                model: model,
                workspaceID: selectedProjectID,
                executionMode: .goal,
                expectedGoal: (goal.id, goal.revision ?? 1),
                startOrigin: .explicitUserAction
            )
            finishPendingGoalSetup(goalID: goal.id)
            locallyStoppedRunIDs.remove(started.runID)
            selectedRunID = started.runID
            await load()
            return true
        } catch {
            actionError = FloeL10n.l("goal.create_failed_preserved")
            return false
        }
    }

    var canPauseGoal: Bool {
        guard !isChangingGoal, let goal = activeGoal else { return false }
        return [GoalStatus.active, .waitingApproval, .waitingUser, .verifying].contains(goal.status)
    }

    var canResumeGoal: Bool {
        guard !isChangingGoal, let goal = activeGoal else { return false }
        if [GoalStatus.paused, .blocked, .interrupted, .waitingUser].contains(goal.status) { return true }
        guard !isRunning, !center.hasLiveOwner(runID: selectedRun?.id) else { return false }
        if goal.status == .verifying, !goal.acceptanceCriteria.contains(where: \.requiresUserConfirmation) {
            return runs.first?.goalID == goal.id && runs.first?.state == "completed"
        }
        return goal.status == .active
    }

    func goalStatusTitle(_ status: GoalStatus) -> String {
        FloeL10n.l("goal.status.\(status.rawValue)")
    }

    private static func preferredGoal(_ goals: [ConversationGoal]) -> ConversationGoal? {
        ConversationCenter.presentedGoal(goals)
    }

    @discardableResult
    func editGoal(_ expected: ConversationGoal, objective: String, criteria: [String],
        blockingConditions: [String], stoppingConditions: [String]) async -> Bool {
        guard !isChangingGoal, activeGoal?.id == expected.id else { return false }
        isChangingGoal = true; actionError = nil
        defer { isChangingGoal = false }
        do {
            let saved = try await center.editGoal(conversationID: conversationID,
                expectedGoalID: expected.id, expectedRevision: expected.revision ?? 1,
                expectedDefinition: expected,
                objective: objective, criteria: criteria,
                blockingConditions: blockingConditions, stoppingConditions: stoppingConditions)
            activeGoal = saved
            pendingGoalSetupID = nil; pendingGoalSetupModeSelection = nil
            await load()
            return true
        } catch { actionError = error.localizedDescription; return false }
    }

    func deleteGoal(_ expected: ConversationGoal) async {
        guard !isChangingGoal, activeGoal?.id == expected.id else { return }
        isChangingGoal = true; actionError = nil
        defer { isChangingGoal = false }
        do {
            try await center.deleteGoal(conversationID: conversationID,
                expectedGoalID: expected.id, expectedRevision: expected.revision ?? 1, expectedDefinition: expected)
            activeGoal = nil
            pendingGoalSetupID = nil; pendingGoalSetupModeSelection = nil
            if agentMode == .goal { selectAgentMode(.agent) }
            await load()
        } catch { actionError = error.localizedDescription }
    }

    func goalBlockedReason(_ goal: ConversationGoal) -> String? {
        center.goalBlockedReason(goal)
    }

    func pauseActiveGoal() async {
        guard canPauseGoal, let goal = activeGoal else { return }
        isChangingGoal = true
        actionError = nil
        defer { isChangingGoal = false }
        do {
            let updated = try await center.pauseGoal(conversationID: conversationID,
                expectedGoalID: goal.id, expectedRevision: goal.revision ?? 1)
            guard activeGoal?.id == goal.id else { return }
            activeGoal = updated
            await load()
        } catch {
            let message = error.localizedDescription
            await load()
            actionError = message
        }
    }

    func resumeActiveGoal() async {
        guard canResumeGoal, let goal = activeGoal else { return }
        guard let (provider, model) = center.providerAndModel(modelID: selectedModelID) else {
            actionError = FloeL10n.l("chat.thread_detail_view_model.choose_an_available_model_first_and")
            return
        }
        isChangingGoal = true
        actionError = nil
        defer { isChangingGoal = false }
        do {
            let started = try await center.resumeGoal(conversationID: conversationID,
                expectedGoalID: goal.id, expectedRevision: goal.revision ?? 1,
                provider: provider, model: model, workspaceID: selectedProjectID)
            guard activeGoal?.id == goal.id else { return }
            finishPendingGoalSetup(goalID: goal.id)
            if let runID = started.runID {
                if started.startedRun != nil { locallyStoppedRunIDs.remove(runID) }
                selectedRunID = runID
            }
            await load()
        } catch {
            let message = error.localizedDescription
            await load()
            actionError = message
        }
    }

    func confirmGoalCompletion() async {
        guard var goal = activeGoal, goal.status == .verifying else { return }
        let evidence = GoalEvidence(
            kind: .userConfirmation,
            reference: conversationID.uuidString,
            summary: "User confirmed the goal result"
        )
        goal.evidence.append(evidence)
        goal.acceptanceCriteria = goal.acceptanceCriteria.map { criterion in
            var copy = criterion
            if copy.requiresUserConfirmation {
                copy.isSatisfied = true
                copy.evidenceIDs.append(evidence.id)
            }
            return copy
        }
        let confirmedIDs = Set(
            goal.acceptanceCriteria
                .filter(\.requiresUserConfirmation)
                .map(\.id)
        )
        let proposal = GoalCompletionProposal(
            goalID: goal.id,
            criterionEvidence: Dictionary(uniqueKeysWithValues: goal.acceptanceCriteria.map {
                ($0.id, $0.evidenceIDs)
            }),
            reviewModelApproved: true
        )
        let verdict = GoalCompletionGate.evaluate(
            goal: goal,
            proposal: proposal,
            userConfirmedCriterionIDs: confirmedIDs
        )
        guard verdict.mayComplete else {
            actionError = FloeL10n.l("chat.thread_detail_view_model.steps_acceptance_evidence_or_checklist_items")
            return
        }
        goal.status = .completed
        goal.updatedAt = Date()
        do {
            let revision = goal.revision ?? 1
            guard try await center.environment.intelligenceStore.saveGoalIfRevisionMatches(goal, expectedRevision: revision) else {
                throw FloeError.validationFailed(IDELanguageRunText.t("目标已改变，请刷新后重试。", "The goal changed. Refresh and try again."))
            }
            goal.revision = revision + 1
            activeGoal = goal
        } catch { actionError = error.localizedDescription }
    }

    // MARK: - Delegated child refresh

    /// Refresh the durable child records behind the delegate cards. Throttled
    /// because the session push stream can tick many times per second; the
    /// bounded `childRunPollTask` below covers live states in between.
    private func refreshChildRuns(force: Bool = false) async {
        let now = ContinuousClock.now
        if !force, let last = lastChildRunRefresh, now - last < .seconds(1) { return }
        lastChildRunRefresh = now
        do {
            let records = try await SQLiteChildRunStore(database: center.environment.database)
                .children(conversationID: conversationID)
            if childRunRecords != records { childRunRecords = records }
        } catch {
            // Presentation projection only: keep the previous records rather
            // than blanking the cards on a transient read failure. The
            // inspector reports its own load errors explicitly.
        }
    }

    /// Bounded visible-thread polling while any loaded child is non-terminal,
    /// so a card never keeps showing "working" after the child finished (or
    /// "done" while it is still running when no change hook fires). Stops as
    /// soon as every child is terminal and when the thread view is left.
    private func startChildRunPollingIfNeeded() {
        guard childRunPollTask == nil else { return }
        guard childRunRecords.contains(where: { !$0.state.isTerminal }) else { return }
        childRunPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { return }
                await self.refreshChildRuns(force: true)
                if !self.childRunRecords.contains(where: { !$0.state.isTerminal }) {
                    self.childRunPollTask = nil
                    return
                }
            }
        }
    }

    // MARK: - Live push stream

    func toolCompletionsPresented(_ callIDs: Set<String>) {
        guard let runID = selectedRunID, !pendingToolPresentation.isEmpty else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        for id in callIDs {
            guard let emittedAt = pendingToolPresentation.removeValue(forKey: id), now >= emittedAt else { continue }
            logger.debug("toolFinishPresented run=\(runID.uuidString) elapsedMs=\((now - emittedAt) / 1_000_000)")
        }
    }

    /// The snapshot may contain the same bounded windows on every update.
    /// Publish each collection at most once, including consumed steer rows.
    func mergeLiveHistory(page: ConversationMessagePage, steers: [PersistedMessage],
                          headers: [RunRecord], pages: [UUID: [RunEventRecord]]) {
        let added = paging.mergeMessagePage(page)
        let addedSteers = paging.mergeSearchWindow(steers)
        if added || addedSteers { messages = paging.messages }
        if hasEarlierMessages != paging.hasEarlierMessages { hasEarlierMessages = paging.hasEarlierMessages }
        mergeRunHeaders(headers)
        let changedRuns = paging.mergeLiveEvents(pages)
        if !changedRuns.isEmpty {
            #if canImport(AlarmKit)
            for runID in changedRuns { timerAssignmentsByRun[runID] = nil }
            #endif
            eventsByRun = paging.eventsByRun
        }
        paging.markRunsWithEarlierEvents(messageRunIDs)
        if earlierEventRunIDs != paging.earlierEventRunIDs { earlierEventRunIDs = paging.earlierEventRunIDs }
    }

    private func startSessionUpdates() {
        sessionEventTask?.cancel()
        let stream = center.sessionEvents(conversationID: conversationID)
        sessionEventTask = Task { [weak self] in
            guard let self else { return }
            for await snapshot in stream {
                guard !Task.isCancelled, snapshot.revision >= self.sessionRevision else { continue }
                self.sessionRevision = snapshot.revision
                let previousRunID = self.selectedRunID
                let wasFollowingLatest = self.selectedRunID == self.runs.first?.id
                if self.taskTitle != snapshot.conversation.title { self.taskTitle = snapshot.conversation.title }
                self.mergeLiveHistory(page: .init(messages: snapshot.messages,
                    earlierCursor: snapshot.earlierMessageCursor, hasEarlier: snapshot.hasEarlierMessages),
                    steers: snapshot.consumedSteers, headers: snapshot.runs, pages: snapshot.eventsByRun)
                if wasFollowingLatest || self.selectedRunID.flatMap({ id in
                    self.runs.first(where: { $0.id == id })
                }) == nil {
                    if self.selectedRunID != snapshot.runs.first?.id {
                        self.selectedRunID = snapshot.runs.first?.id
                    }
                }
                let selectedEvents = self.selectedRunID.flatMap { self.eventsByRun[$0] } ?? []
                if self.events != selectedEvents {
                    self.events = selectedEvents
                }
                if self.latestPlan != snapshot.latestPlan { self.latestPlan = snapshot.latestPlan }
                if self.taskChecklist != snapshot.taskChecklist { self.taskChecklist = snapshot.taskChecklist }
                // Observe each pending card once; an old card cannot undo
                // a subsequent explicit Plan selection.
                self.reconcilePlanComposerMode()
                if self.activeGoal != snapshot.activeGoal { self.activeGoal = snapshot.activeGoal }
                if self.taskPolicy != snapshot.taskPolicy { self.taskPolicy = snapshot.taskPolicy }
                let pending = snapshot.pendingInputs.filter { !self.paging.containsMessage($0.id) || $0.mode != .steer }
                if self.pendingInputs != pending { self.pendingInputs = pending }
                await self.refreshChildRuns()
                self.startChildRunPollingIfNeeded()
                let serviceBecameAvailable = self.selectedRunID.flatMap {
                    center.service(for: $0) != nil && self.observedServiceRunID != $0
                } ?? false
                if previousRunID != self.selectedRunID || serviceBecameAvailable {
                    self.startLiveUpdates()
                } else if self.observedServiceRunID == nil, let run = self.selectedRun {
                    let running = !RunStateLocalizer.isTerminal(run.state)
                        && !RunStateLocalizer.isNonExecutingReady(run.state, hasLiveOwner: center.hasLiveOwner(runID: run.id))
                    if self.liveStateName != run.state { self.liveStateName = run.state }
                    if self.isRunning != running { self.isRunning = running }
                }
            }
        }
    }

    private func startLiveUpdates() {
        liveEventTask?.cancel()
        // A new observed task owns the inline feedback. Advancing the fence
        // makes any in-flight snapshot read from the previous task ineligible,
        // so a late old-run read can never overwrite this run's status.
        liveFeedbackGeneration &+= 1
        let feedbackGeneration = liveFeedbackGeneration
        observedServiceRunID = nil
        liveCompression = nil
        liveOutcomeCallID = nil
        // A manual compaction belongs to the conversation, not to the live
        // run being observed. Keep its in-flight indicator; every other
        // source is replaced by this generation.
        if inlineStatusSource != .manual || !isCompacting {
            inlineStatusSource = .none
            compactionStatus = nil
            isCompacting = false
        }
        liveStreamedText = ""
        liveStateName = selectedRun?.state
        liveReasoningText = ""
        hasProviderActivity = false
        isDraining = false
        animator.reset()
        reasoningAnimator.reset()
        liveUsage = UsageSnapshot()
        latestUsage = UsageSnapshot()
        nativeToolDiagnostics = [:]
        liveFinishedTools = [:]
        pendingToolPresentation = [:]
        guard let run = selectedRun else {
            isRunning = false
            return
        }
        liveEventTask = Task { [weak self, center] in
            guard let self else { return }
            guard let service = center.service(for: run.id) else {
                self.liveStateName = run.state
                // Atomic launch deliberately persists the run before
                // attachment/vision preparation creates its runtime service.
                // That gap is still a live task, not a pause/failure.
                self.isRunning = center.hasLiveOwner(runID: run.id)
                    || !RunStateLocalizer.isTerminal(run.state)
                if RunStateLocalizer.isNonExecutingReady(run.state, hasLiveOwner: center.hasLiveOwner(runID: run.id)) {
                    self.isRunning = false
                }
                self.isDraining = false
                return
            }
            self.observedServiceRunID = run.id

            let (snapshot, reasoningTail, stream) = await service.attachTranscript()
            guard self.selectedRunID == run.id,
                  feedbackGeneration == self.liveFeedbackGeneration else { return }
            // Reattach with the runtime's own typed projection instead of
            // inferring a phase from the state name.
            self.applyLiveCompression(snapshot.contextCompression)
            self.nativeToolDiagnostics = snapshot.nativeToolDiagnostics
            self.liveFinishedTools = snapshot.finishedToolExecutions.mapValues(\.rawValue)
            var answerTarget = snapshot.assistantTextTail
            if !self.locallyStoppedRunIDs.contains(run.id) {
                self.animator.update(target: answerTarget)
            }
            var reasoningTarget = reasoningTail
            if !self.locallyStoppedRunIDs.contains(run.id) {
                self.reasoningAnimator.update(target: reasoningTarget)
            }
            self.hasProviderActivity = snapshot.hasProviderActivity
            self.liveStateName = snapshot.stateName
            self.isRunning = !snapshot.isTerminal && !self.locallyStoppedRunIDs.contains(run.id)
            if snapshot.isTerminal {
                await self.finishLiveRun(runID: run.id, center: center, generation: feedbackGeneration)
                return
            }

            liveEvents: for await event in stream {
                // Same-run re-subscription is legitimate (a service can be
                // created after launch), so run identity alone is not enough:
                // an event delivered to the replaced task must stop at the
                // generation fence.
                guard !Task.isCancelled,
                      self.selectedRunID == run.id,
                      feedbackGeneration == self.liveFeedbackGeneration else { break liveEvents }
                switch event {
                case .answerDelta(let delta):
                    guard !self.locallyStoppedRunIDs.contains(run.id) else { continue liveEvents }
                    // The reasoning segment ended the instant the answer
                    // began; the service already persisted it. Drop the live
                    // reasoning buffer now so it never duplicates the
                    // persisted `.reasoning` row or piles the next turn's
                    // reasoning on top of this turn's text.
                    if !reasoningTarget.isEmpty {
                        reasoningTarget = ""
                        self.reasoningAnimator.reset()
                    }
                    answerTarget += delta.text
                    self.animator.update(target: answerTarget)
                    self.hasProviderActivity = true
                case .reasoningDelta(let delta):
                    guard !self.locallyStoppedRunIDs.contains(run.id) else { continue liveEvents }
                    // A fresh reasoning segment starts. The previous answer
                    // was already sealed at the last tool boundary; clear the
                    // live tail defensively so reasoning always renders after
                    // the answer that preceded it, never above it.
                    if !answerTarget.isEmpty {
                        answerTarget = ""
                        self.animator.reset()
                    }
                    reasoningTarget += delta.text
                    self.reasoningAnimator.update(target: reasoningTarget)
                    self.hasProviderActivity = true
                case .nativeToolDiagnostic(let callID, let observations):
                    guard !self.locallyStoppedRunIDs.contains(run.id), observations.count <= 31 else { continue liveEvents }
                    if self.nativeToolDiagnostics[callID] == nil, self.nativeToolDiagnostics.count >= 64 {
                        let current = await service.snapshot()
                        guard self.selectedRunID == run.id,
                              feedbackGeneration == self.liveFeedbackGeneration,
                              !self.locallyStoppedRunIDs.contains(run.id) else { continue liveEvents }
                        self.nativeToolDiagnostics = current.nativeToolDiagnostics
                    } else {
                        self.nativeToolDiagnostics[callID] = observations
                    }
                case .toolLifecycle(.requested(let call)):
                    self.liveFinishedTools.removeValue(forKey: call.id)
                    self.pendingToolPresentation.removeValue(forKey: call.id)
                    if self.liveStateName == "preparingToolCall" { self.liveStateName = "streamingModel" }
                    // A new call starts: the previous settlement note is no
                    // longer the current truth.
                    self.clearLiveOutcomeNote()
                    // Tool boundary: the answer segment is durable now. Clear
                    // both live buffers so their persisted rows — not a
                    // duplicate live reasoning block — take over.
                    if !answerTarget.isEmpty {
                        answerTarget = ""
                        self.animator.reset()
                    }
                    if !reasoningTarget.isEmpty {
                        reasoningTarget = ""
                        self.reasoningAnimator.reset()
                    }
                    self.hasProviderActivity = true
                case .toolLifecycle(.executionFinished(let callID, let status, let emittedAt)):
                    guard !self.locallyStoppedRunIDs.contains(run.id) else { continue liveEvents }
                    if let emittedAt {
                        if self.pendingToolPresentation.count < 128 { self.pendingToolPresentation[callID] = emittedAt }
                        let now = DispatchTime.now().uptimeNanoseconds
                        if now >= emittedAt, (now - emittedAt) / 1_000_000 >= 250 {
                            self.logger.info("toolFinishUIQueue run=\(run.id.uuidString) delayMs=\((now - emittedAt) / 1_000_000)")
                        }
                    }
                    self.liveFinishedTools[callID] = status.rawValue
                case .userInputConsumed(let receipt):
                    if receipt.runID == run.id,
                       let row = try? await center.conversationStore(for: self.conversationID)
                           .message(id: receipt.inputID, conversationID: self.conversationID),
                       row.role == "user", row.runID == receipt.runID,
                       !Task.isCancelled, self.selectedRunID == run.id,
                       feedbackGeneration == self.liveFeedbackGeneration {
                        self.presentCommittedMessage(row)
                        self.pendingInputs.removeAll { $0.id == receipt.inputID }
                    }
                    guard !Task.isCancelled, self.selectedRunID == run.id,
                          feedbackGeneration == self.liveFeedbackGeneration else { break liveEvents }
                    guard !self.locallyStoppedRunIDs.contains(run.id) else { continue liveEvents }
                    answerTarget = ""
                    reasoningTarget = ""
                    self.animator.reset()
                    self.reasoningAnimator.reset()
                    self.hasProviderActivity = false
                case .stateChanged(let state):
                    self.liveStateName = state.rawValue
                    self.isRunning = ![.completed, .cancelled, .failed, .interrupted].contains(state)
                        && !self.locallyStoppedRunIDs.contains(run.id)
                    await self.refreshLiveCompression(
                        service: service, runID: run.id, generation: feedbackGeneration)
                    guard !Task.isCancelled,
                          self.selectedRunID == run.id,
                          feedbackGeneration == self.liveFeedbackGeneration else { break liveEvents }
                    self.applyLegacyCompactionState(state.rawValue)
                case .contextCompacted(let record):
                    // The record is committed and already durable; show its
                    // exact numbers immediately. The typed `.compacted`
                    // snapshot follows on the next state read.
                    self.compactionStatus = FloeL10n.l("chat.thread_detail_view_model.context_compacted_about_tokens", record.beforeEstimatedTokens, record.afterEstimatedTokens)
                    self.isCompacting = false
                    self.inlineStatusSource = .compression
                case .livenessChanged(let snapshot):
                    if snapshot.isReconnecting {
                        self.liveStateName = "reconnecting"
                    } else if snapshot.phase == .preparingToolCall {
                        self.liveStateName = "preparingToolCall"
                    } else if self.liveStateName == "preparingToolCall" || self.liveStateName == "reconnecting" {
                        self.liveStateName = "streamingModel"
                    }
                    if snapshot.phase == .compacting {
                        self.liveStateName = "compacting"
                        await self.refreshLiveCompression(
                            service: service, runID: run.id, generation: feedbackGeneration)
                        guard !Task.isCancelled,
                              self.selectedRunID == run.id,
                              feedbackGeneration == self.liveFeedbackGeneration else { break liveEvents }
                        // The typed `.compacting` callback can trail the
                        // liveness signal by one actor hop. Until it arrives,
                        // keep the old honest wording instead of a silent gap.
                        if self.liveCompression?.phase != .compacting,
                           self.liveCompression?.phase != .overflowRecovery {
                            self.compactionStatus = FloeL10n.l("chat.thread_detail_view_model.auto_compacting_context")
                            self.isCompacting = true
                            self.inlineStatusSource = .compression
                        }
                    }
                case .providerAttemptChanged:
                    self.hasProviderActivity = true
                    await self.refreshLiveCompression(
                        service: service, runID: run.id, generation: feedbackGeneration)
                case .toolLifecycle(.finished(let result)):
                    // Classification settles before the result event is
                    // published, so the exact call is available here.
                    await self.applyLatestToolOutcome(
                        callID: result.callID,
                        service: service,
                        runID: run.id,
                        generation: feedbackGeneration
                    )
                case .approvalReviewChanged(let snapshot):
                    self.approvalReviewSummary = snapshot.isEvaluating
                        ? nil
                        : snapshot.outcomeSummary
                    self.liveStateName = snapshot.isEvaluating
                        ? "reviewingApproval"
                        : "streamingModel"
                    self.hasProviderActivity = true
                case .usageChanged(let usage):
                    self.latestUsage = usage
                    self.liveUsage.inputTokens += usage.inputTokens
                    self.liveUsage.outputTokens += usage.outputTokens
                    self.liveUsage.modelCalls += usage.modelCalls
                    self.liveUsage.cacheReadTokens = Self.addReported(
                        self.liveUsage.cacheReadTokens, usage.cacheReadTokens
                    )
                    self.liveUsage.cacheWriteTokens = Self.addReported(
                        self.liveUsage.cacheWriteTokens, usage.cacheWriteTokens
                    )
                    self.liveUsage.reasoningTokens = Self.addReported(
                        self.liveUsage.reasoningTokens, usage.reasoningTokens
                    )
                    self.liveUsage.totalDurationMs = usage.totalDurationMs
                    self.liveUsage.timeToFirstTokenMs = usage.timeToFirstTokenMs
                    self.liveUsage.tokensPerSecond = usage.tokensPerSecond
                    if let cost = usage.costEstimate {
                        self.liveUsage.costEstimate = (self.liveUsage.costEstimate ?? 0) + cost
                    }
                    self.hasProviderActivity = true
                case .terminal:
                    await self.finishLiveRun(runID: run.id, center: center, generation: feedbackGeneration)
                    return
                default:
                    self.hasProviderActivity = true
                }
            }
        }
    }

    private func finishLiveRun(runID: UUID, center: ConversationCenter, generation: UInt64) async {
        guard generation == liveFeedbackGeneration, selectedRunID == runID else { return }
        isRunning = false
        // A settlement note describes an intermediate call, not a finished
        // run. Keep a real compacted/failed outcome, but never leave an
        // in-progress compaction spinner or a mid-run wait note behind.
        liveOutcomeCallID = nil
        let compactionEndedText = ChatBilingualCatalog.localized(
            key: "chat.thread_detail_view_model.compaction_ended_with_run",
            en: "The run ended before context compaction finished.",
            zh: "任务结束前上下文压缩尚未完成。"
        )
        if inlineStatusSource == .outcome {
            // Restore the last real compaction result if one existed; a
            // settlement note must not erase a preserved history outcome.
            if let snapshot = liveCompression, let display = Self.compressionDisplay(snapshot) {
                compactionStatus = display.spins ? compactionEndedText : display.text
                inlineStatusSource = .compression
            } else {
                compactionStatus = nil
                inlineStatusSource = .none
            }
        } else if isCompacting, inlineStatusSource == .compression {
            compactionStatus = compactionEndedText
        }
        isCompacting = false
        isDraining = true
        if !locallyStoppedRunIDs.contains(runID) {
            await animator.drain(maximumDuration: .milliseconds(750))
            await reasoningAnimator.drain(maximumDuration: .milliseconds(500))
        }
        isDraining = false
        // Refresh persisted state even if the selection moved on during the
        // drain. A finished run must never strand the UI in a non-terminal
        // "thinking" state merely because historical runs were not prefetched.
        // Only the run-specific `liveStateName` below stays fenced by identity;
        // the message/run/event merges are conversation-wide and idempotent.
        guard !Task.isCancelled else { return }
        if let page = try? await center.conversationStore(for: conversationID).messagePage(
            conversationID: conversationID, before: nil, limit: ThreadHistoryPager.latestMessageWindow
        ) {
            mergeMessagePage(page)
        }
        if let latestRuns = try? await center.runStore(for: conversationID)
            .recentRuns(conversationID: conversationID, limit: ThreadHistoryPager.runHeaderWindow) {
            mergeRunHeaders(latestRuns)
        }
        // Refresh only the selected run. Other run details remain lazy and are
        // loaded by `selectRun`, so completion remains bounded on long tasks.
        try? await loadSelectedRunDetails()
        if selectedRunID == runID {
            liveStateName = runs.first(where: { $0.id == runID })?.state ?? liveStateName
        }
    }

    func stopLiveUpdates() {
        liveEventTask?.cancel()
        liveEventTask = nil
        liveFeedbackGeneration &+= 1
        liveCompression = nil
        liveOutcomeCallID = nil
        inlineStatusSource = .none
        compactionStatus = nil
        isCompacting = false
        observedServiceRunID = nil
        sessionEventTask?.cancel()
        sessionEventTask = nil
        childRunPollTask?.cancel()
        childRunPollTask = nil
        // Leaving the thread stops the animation immediately; the partial
        // display is discarded with the live tail, persisted rows reload
        // from the store on the next open.
        animator.cancel()
        reasoningAnimator.cancel()
        isDraining = false
        isRunning = false
    }
}

/// Live/durable import synchronization: `ComposerDraftStore.acceptImportedDraft`
/// addresses exactly the open composers registered here, in the landing's own
/// main-actor turn, and the registry is the import destination's `hasLiveOwner`
/// authority. A replaced view's released model drops out automatically.
extension ThreadDetailViewModel: ComposerDraftStore.ImportedDraftLiveAccepting {}

/// Forwards animator diagnostics into FloeLogger with the structured event
/// names. Only counts and flags — never transcript content.
private struct ThreadStreamingDiagnostics: StreamingTextAnimatorDiagnostics {
    private let logger = FloeLogger(category: .app)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var targetUpdates = 0

    func streamTargetAdvanced(pendingCharacters: Int) {
        let count = Self.lock.withLock {
            Self.targetUpdates += 1
            return Self.targetUpdates
        }
        if count == 1 || count.isMultiple(of: 60) {
            logger.debug("streamTargetAdvanced samples=\(count) pending=\(pendingCharacters)")
        }
    }

    func streamNonPrefixDetected() {
        logger.warning("streamNonPrefixDetected")
    }

    func streamDrainStarted(pendingCharacters: Int) {
        logger.info("streamDrainStarted pending=\(pendingCharacters)")
    }

    func streamDrainCompleted() {
        logger.info("streamDrainCompleted")
    }
}
#endif
