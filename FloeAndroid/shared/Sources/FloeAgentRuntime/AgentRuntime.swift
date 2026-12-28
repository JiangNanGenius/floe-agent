// FloeAgentRuntime — Agent state machine actor.
// See blazing-aurora-darwin.md §7. All transitions follow the mermaid
// diagram; cancellation never silently drops audit records:
//
//   cancel() → .cancelling → stream task cancelled (SSE terminates)
//   → in-flight tool receives CancellationToken → waitingApproval items
//     flush as .expired results → produced tool results land in audit
//   → checkpoint written → .checkpointed
//
// Recovery: .streamingModel/.executingTool checkpoint downgrades to
// .preparing; replay resumes from the last tool-result boundary and dedups
// tool calls via `idempotencyKey`.

import Foundation
import FloeCore
import FloeModels
import FloeProviders
import FloeTools
import FloeSecurity
import FloeAndroidToolResults
import Crypto

/// Durable-record receipt for one human approval decision. Emitted after the
/// decision's effect reached its awaited persistence point: an allow after
/// the pre-dispatch checkpoint (which records the grant) and the
/// executingTool state publish, a deny after its audit/result commit. The UI
/// retires the approval card on this receipt, never on the in-memory
/// decision alone.
public struct ApprovalDecisionReceipt: Sendable, Hashable {
    public let callID: String
    public init(callID: String) { self.callID = callID }
}

/// One outstanding durable dependency that keeps this run nonterminal: a
/// required finite background job (or a long-lived service being waited on
/// for readiness). The runtime never resolves dependencies itself — it only
/// parks honestly instead of completing a run whose required work is still
/// outstanding. `identifier` is the durable dependency id (the job UUID).
public struct RunDependencyLabel: Sendable, Hashable {
    public var identifier: String
    public var kind: String
    public var label: String

    public init(identifier: String, kind: String, label: String) {
        self.identifier = identifier
        self.kind = kind
        self.label = label
    }
}

/// Sink observing state transitions and normalized events. Implemented by
/// the UI layer (iOS) and by tests.
public protocol AgentEventSink: Sendable {
    func agentRuntime(_ runtime: FloeAgentRuntime, didTransitionTo state: AgentState) async
    func agentRuntime(_ runtime: FloeAgentRuntime, didEmit event: AgentEvent) async
    func agentRuntime(_ runtime: FloeAgentRuntime, didChangeLiveness snapshot: AgentLivenessSnapshot) async
    func agentRuntime(_ runtime: FloeAgentRuntime, didChangeProviderAttempt snapshot: ProviderAttemptSnapshot) async
    /// Called only after a complete assistant/model step and before a steer
    /// is inserted. Persistence uses it to seal the assistant message without
    /// falsely emitting a terminal event.
    func agentRuntime(_ runtime: FloeAgentRuntime, didCompleteAssistantStep text: String) async
    /// Called after the steer is durably part of the runtime's message list,
    /// immediately before the next provider request is constructed.
    func agentRuntime(_ runtime: FloeAgentRuntime, didConsumeSteer input: RuntimeSteerInput) async
    /// Called after a trusted native lifecycle notice is durably part of the
    /// runtime's `system` context at the step boundary. The receiver persists
    /// the same-id `system` row; a failure keeps the existing recovery path.
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didConsumeLifecycleNotice notice: RuntimeLifecycleNotice
    ) async
    /// Called after the context engine compacts the conversation, so the UI
    /// can reflect the token reduction.
    func agentRuntime(_ runtime: FloeAgentRuntime, didCompact record: ContextCompactionRecord) async
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didChangeApprovalReview snapshot: ApprovalReviewSnapshot
    ) async
    /// Fired after a human approval decision reached its awaited durable
    /// record (checkpoint/grant for allow, audit/result for deny).
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didRecordApprovalDecision receipt: ApprovalDecisionReceipt
    ) async
    /// Fired at the real per-call dispatch point: every pre-dispatch gate
    /// (approval, budget, dedup, checkpoint) has passed and the executor is
    /// about to run this call. Telemetry uses it to attribute execution time
    /// per callID; suppressed, denied and recovered calls never emit it, so
    /// they are never counted as executed.
    ///
    /// The stamp carries a `ContinuousClock.Instant` (monotonic, immune to
    /// wall-clock changes) for every duration computation, plus a wall-clock
    /// `Date` used solely as the human-facing persisted fact time. Sink actor
    /// delivery latency must never be treated as execution time: callers pair
    /// the two monotonic stamps captured at emission, not their own receipt
    /// times.
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didDispatchToolCall call: ToolCall,
        at stamp: ToolTimingStamp
    ) async
    /// Fired the moment one call's executor returns, BEFORE the batch settles:
    /// the per-call execution end boundary. Paired with
    /// `didDispatchToolCall` it gives true per-call durations even for
    /// parallel reads that settle together.
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didFinishToolCall call: ToolCall,
        result: ToolResult,
        at stamp: ToolTimingStamp
    ) async
    /// Real provider usage for ONE unique parent request. Emitted before the
    /// legacy `.usage` event for the same frame so persistence can dedup by
    /// `requestID` while still supporting sinks that only read `didEmit`.
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didRecordRequestUsage usage: HarnessRequestUsage
    ) async
}

/// Boundary timestamp pair for per-call tool timing. `monotonic`
/// (`ContinuousClock.Instant`) is the authority for all elapsed-time math;
/// `wallClock` is a `Date` recorded at the same instant purely for durable,
/// human-facing fact timestamps and must never be subtracted for durations.
public struct ToolTimingStamp: Sendable, Equatable {
    public var monotonic: ContinuousClock.Instant
    public var wallClock: Date

    public init(
        monotonic: ContinuousClock.Instant = ContinuousClock.now,
        wallClock: Date = Date()
    ) {
        self.monotonic = monotonic
        self.wallClock = wallClock
    }
}

public extension AgentEventSink {
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didRecordApprovalDecision receipt: ApprovalDecisionReceipt
    ) async {}
    func agentRuntime(_ runtime: FloeAgentRuntime, didChangeLiveness snapshot: AgentLivenessSnapshot) async {}
    func agentRuntime(_ runtime: FloeAgentRuntime, didChangeProviderAttempt snapshot: ProviderAttemptSnapshot) async {}
    func agentRuntime(_ runtime: FloeAgentRuntime, didCompleteAssistantStep text: String) async {}
    func agentRuntime(_ runtime: FloeAgentRuntime, didConsumeSteer input: RuntimeSteerInput) async {}
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didConsumeLifecycleNotice notice: RuntimeLifecycleNotice
    ) async {}
    func agentRuntime(_ runtime: FloeAgentRuntime, didCompact record: ContextCompactionRecord) async {}
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didChangeApprovalReview snapshot: ApprovalReviewSnapshot
    ) async {}
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didDispatchToolCall call: ToolCall,
        at stamp: ToolTimingStamp
    ) async {}
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didFinishToolCall call: ToolCall,
        result: ToolResult,
        at stamp: ToolTimingStamp
    ) async {}
    func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didRecordRequestUsage usage: HarnessRequestUsage
    ) async {}
}

/// Input accepted for delivery at a safe model/tool step boundary.
public struct RuntimeSteerInput: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var content: String
    public var images: [ConversationImagePart]
    public var attachments: [AttachmentRef]
    public var createdAt: Date

    public init(
        id: UUID,
        content: String,
        images: [ConversationImagePart] = [],
        attachments: [AttachmentRef] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.content = content
        self.images = images
        self.attachments = attachments
        self.createdAt = createdAt
    }
}

public enum RuntimeSteerAcceptance: Sendable, Hashable {
    case accepted
    case alreadyAccepted
    case rejected(reason: String)
}

/// Trusted native lifecycle context (for example "the required background
/// job this run submitted reached its durable terminal") delivered into a
/// LIVE run at the same safe model/tool step boundary as user guidance.
///
/// It is deliberately NOT a `RuntimeSteerInput`: a lifecycle receipt never
/// impersonates a human turn. The runtime appends it as a `system` message
/// under the caller-supplied deterministic id, so a duplicate terminal
/// callback cannot insert a second copy, and only closed host-verified
/// metadata is allowed to cross this seam — never job output, command text,
/// paths, provider text or any other untrusted payload. A run that is not
/// live (idle/completing/parked/terminal) rejects the notice truthfully;
/// another run's id is always rejected.
public struct RuntimeLifecycleNotice: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var content: String
    public var createdAt: Date

    public init(id: UUID, content: String, createdAt: Date = Date()) {
        self.id = id
        self.content = content
        self.createdAt = createdAt
    }
}

/// Abstraction over tool execution so tests can inject fakes without
/// registering concrete catalog tools.
public protocol ToolExecutor: Sendable {
    /// Executes one validated, approved tool call. Must honor cancellation
    /// through `context.cancellation`.
    func execute(_ call: ToolCall, context: ToolContext) async throws -> ToolResult
    /// Executes only if the live runner still has the authority identity that
    /// policy approved. Dynamic registries override this atomically.
    func execute(
        _ call: ToolCall,
        expectedAuthorizationIdentity: String?,
        context: ToolContext
    ) async throws -> ToolResult
    /// Risk labels for a tool, from the catalog. Unknown tools return nil
    /// and are rejected before policy evaluation.
    func descriptor(named name: String) -> ToolCatalog.Descriptor?
    /// Descriptors visible to this executor. Native executors merge compiled
    /// tools with bounded runtime sources such as namespaced MCP tools.
    var allDescriptors: [ToolCatalog.Descriptor] { get }
}

public extension ToolExecutor {
    var allDescriptors: [ToolCatalog.Descriptor] { ToolCatalog.allDescriptors }

    func execute(
        _ call: ToolCall,
        expectedAuthorizationIdentity: String?,
        context: ToolContext
    ) async throws -> ToolResult {
        if let expectedAuthorizationIdentity,
           descriptor(named: call.toolName)?.authorizationIdentity != expectedAuthorizationIdentity {
            return ToolResult(
                callID: call.id,
                status: .denied,
                outputSummary: "Tool authority changed after approval; review the updated tool before retrying",
                outputDigest: ""
            )
        }
        return try await execute(call, context: context)
    }
}

/// The runtime registry is the single source for executable descriptions,
/// schemas and runners. Static-only declarations are never advertised.
public struct CatalogToolExecutor: ToolExecutor {
    private let runners: ToolRunnerRegistry

    public init(runners: ToolRunnerRegistry = .shared) {
        self.runners = runners
    }

    public func descriptor(named name: String) -> ToolCatalog.Descriptor? {
        runners.descriptor(named: name)
    }

    public var allDescriptors: [ToolCatalog.Descriptor] {
        // A static catalog entry is documentation, not an executable tool.
        return runners.allDescriptors
    }

    public func execute(_ call: ToolCall, context: ToolContext) async throws -> ToolResult {
        try await execute(call, expectedAuthorizationIdentity: nil, context: context)
    }

    public func execute(
        _ call: ToolCall,
        expectedAuthorizationIdentity: String?,
        context: ToolContext
    ) async throws -> ToolResult {
        guard let runner = runners.runner(named: call.toolName) else {
            return ToolResult(
                callID: call.id,
                status: .failed,
                outputSummary: "No runner registered for tool '\(call.toolName)'",
                outputDigest: ""
            )
        }
        if let expectedAuthorizationIdentity,
           runner.descriptor.authorizationIdentity != expectedAuthorizationIdentity {
            return ToolResult(
                callID: call.id,
                status: .denied,
                outputSummary: "Tool authority changed after approval; review the updated tool before retrying",
                outputDigest: ""
            )
        }
        do {
            let output = try await runner.execute(
                argumentsJSON: call.argumentsJSON,
                context: context
            )
            return ToolResult(
                callID: call.id,
                status: context.cancellation.isCancelled ? .cancelled : (output.requiresUserAction ? .needsUser : ((output.exitStatus ?? 0) == 0 ? .ok : .failed)),
                outputSummary: ToolWorkflowGuidance.outputSummary(
                    output.summary,
                    exposing: output.artifacts
                ),
                outputDigest: output.fullOutputSHA256,
                exitStatus: output.exitStatus,
                artifacts: output.artifacts,
                // D04 port (job-3135f83ef97c4a21, upstream 8f AgentRuntime
                // S3-D splice): user-output receipts travel with the result;
                // the runtime seal in `finalizeToolResult` VALIDATES every
                // identity field against the real call (filling only a
                // genuinely absent task binding and re-asserting the run's
                // frozen environment) before anything is persisted, so a
                // tool-authored value is only a draft that can never launder
                // foreign ownership into this run. Ordinary tools keep the
                // empty default.
                outputFiles: output.outputFiles,
                // These tools enforce their own bounded JSON pages. A second 4K
                // cut here destroys the JSON and its continuation cursor.
                maximumSummaryCharacters: call.toolName == ToolResultPagingTool.name
                    ? ToolResultPagingTool.maximumRenderedBytes :
                    (["notes.read", "notes.search"].contains(call.toolName) ? 196_608 :
                        (["skill.read", "skill.list", "skill.search", "checklist.readPlan", "checklist.updatePlan", "image.models"].contains(call.toolName) ? 262_144 :
                            (["conversation.search", "conversation.read"].contains(call.toolName) ? 98_304 : 4096))),
                capturedOutput: output.capturedOutput,
                capturedOutputTruncated: output.capturedOutputTruncated,
                outcomeUnknown: output.outcomeUnknown,
            )
        } catch let error as ToolExecutionOutcomeUnknownError {
            let summary = "status=outcomeUnknown reference=\(error.reference)\n\(SecretRedactor.redact(error.message))\nReconnect and inspect the existing operation. Do not submit it again."
            return ToolResult(
                callID: call.id,
                status: context.cancellation.isCancelled ? .cancelled : .needsUser,
                outputSummary: summary,
                outputDigest: FloeDigest.sha256Hex(Data(summary.utf8)),
                outcomeUnknown: true
            )
        } catch let error as FloeError where error == .cancelled {
            return ToolResult(callID: call.id, status: .cancelled, outputSummary: "Cancelled", outputDigest: "")
        } catch is CancellationError {
            return ToolResult(callID: call.id, status: .cancelled, outputSummary: "Cancelled", outputDigest: "")
        } catch {
            let recovery = ToolWorkflowGuidance.recoveryHint(for: call.toolName)
                .map { " Recovery: \($0)" } ?? ""
            return ToolResult(
                callID: call.id,
                status: .failed,
                outputSummary: "Execution error: \(error.localizedDescription)\(recovery)",
                outputDigest: ""
            )
        }
    }
}

/// Abstraction over audit persistence (AuditChain actor in production).
public protocol AuditSink: Sendable {
    func record(_ entry: AuditEntry) async throws
}

/// Checkpoint persistence abstraction.
public protocol CheckpointStore: Sendable {
    func save(_ checkpoint: AgentCheckpoint) async throws
    func load(runID: UUID) async throws -> AgentCheckpoint?
}

/// Filesystem-backed checkpoint store (Application Support on iOS).
public actor FileCheckpointStore: CheckpointStore {
    private let directory: URL
    private let logger = FloeLogger(category: .runtime)

    public init(directory: URL) {
        self.directory = directory
    }

    public func save(_ checkpoint: AgentCheckpoint) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(checkpoint.runID.uuidString).checkpoint.json")
        let encoded = try checkpoint.encoded()
        // Privacy-safe size record: byte counts only, never checkpoint
        // content. Post-tool checkpoints are the harness's largest single
        // allocation; device reports need this number to separate a payload
        // blowout from an execution failure.
        logger.info(
            "checkpointSaved run=\(checkpoint.runID.uuidString) bytes=\(encoded.count) replayPairs=\(checkpoint.replayedToolPairs?.count ?? 0) state=\(checkpoint.state.name)"
        )
        try encoded.write(to: url, options: .atomic)
    }

    public func load(runID: UUID) throws -> AgentCheckpoint? {
        let url = directory.appendingPathComponent("\(runID.uuidString).checkpoint.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try AgentCheckpoint.decoded(from: Data(floeContentsOf: url))
    }
}

/// The agent runtime. One instance per run.
public actor FloeAgentRuntime {

    // MARK: Configuration

    public struct Configuration: Sendable {
        public var conversationID: UUID
        public var provider: ProviderProfile
        public var model: ModelProfile
        public var reasoningPolicy: ProviderReasoningPolicy = .modelDefault
        /// Determines the hard capability contract for this run. Plan mode
        /// exposes and executes read-only tools only.
        public var conversationMode: ConversationMode
        /// The App composer's explicit `agent|chat|plan|goal` selection, when
        /// it was recorded at launch. UI/recovery provenance only: it never
        /// narrows or widens `allowedToolNames`, approvals or the Plan /
        /// temporary contracts. Nil keeps legacy checkpoints and unlabeled
        /// launches decodable without inventing a selection.
        public var explicitExecutionMode: ExplicitExecutionMode?
        /// Installed instruction skills selected for this activation.
        public var activeSkillIDs: Set<String>
        public var relatedSkillIDsByTool: [String: [String]]
        /// Tool ceiling after skill declarations, device compatibility and
        /// user grants are intersected. `nil` preserves legacy no-skill runs.
        public var allowedToolNames: Set<String>?
        /// Exact installed-skill Python artifacts audited at installation.
        /// Approval policies may reuse only these fingerprints/specs.
        public var preapprovedPythonScriptSHA256: Set<String>
        public var preapprovedPythonPackages: Set<String>
        /// Canonical task workspace, independent of the currently visible UI.
        public var workspaceRootURL: URL?
        /// Verified Canvas staged CAD document (Drawing Assistant binding)
        /// this run may touch through cad.document; nil for other runs.
        public var canvasStagedDocument: CanvasStagedDocumentAccess?
        /// Persisted task-relative file scope; empty means the full root.
        public var allowedWorkspacePaths: [String]
        /// Chat-only runs can disable the compiled catalog entirely.
        public var toolsEnabled: Bool
        /// Pause timeout before automatic checkpoint.
        public var pauseTimeout: TimeInterval
        /// Emergency parent-iteration ceiling. Normal runs use a practically
        /// unbounded value and are governed by progress fingerprints instead;
        /// tests and constrained deployments can still provide a finite cap.
        public var maxToolSteps: Int
        /// When enabled, a completed answer gets one tool-free self-critique
        /// pass (verifying) before the run terminates, letting the model
        /// correct omissions or tighten its final reply.
        public var verifyFinalAnswer: Bool
        /// One-shot user request to compact seeded history before the next
        /// provider request. This is separate from automatic pressure-based
        /// compaction and is consumed by exactly one runtime.
        public var forceInitialCompaction: Bool
        /// Number of retries allowed for a cloud request after a network,
        /// server, rate-limit, or stream-liveness failure.
        public var maxProviderRetries: Int
        /// Maximum identical observable tool outcomes in one progress epoch.
        /// A value of two stops on the first unchanged retry.
        public var unchangedToolOutcomeLimit: Int
        /// Supplies the durable checklist for plan-freshness reminders.
        /// Read per dispatch; absent disables that reminder variant.
        public var planChecklistProvider: (@Sendable () async -> TaskChecklist?)?
        /// Maximum wait for the first decoded provider event.
        public var providerFirstEventTimeout: TimeInterval
        /// Maximum gap between decoded provider events after the first event.
        public var providerStreamIdleTimeout: TimeInterval
        /// A longer bounded silence window after an explicit reasoning event.
        /// Some reasoning providers compute a large internal step before the
        /// next delta; treating that as ordinary answer silence causes false
        /// stall recovery and duplicate turns.
        public var providerReasoningIdleTimeout: TimeInterval
        /// Base delay for bounded exponential provider retry backoff.
        public var providerRetryBaseDelay: TimeInterval
        /// Upper bound for provider retry delay.
        public var providerRetryMaxDelay: TimeInterval
        /// Proportion of the backoff added as positive jitter.
        public var providerRetryJitterRatio: Double
        /// Optional typed bridge from authoritative lifecycle evidence to
        /// unknown-outcome suppression. Consulted only for retries matching a
        /// durable unknown-outcome receipt; nil keeps the strict suppress-
        /// until-inspected behavior for every route.
        public var unknownOutcomeReconciler: (any UnknownOutcomeReconciler)?
        /// True for temporary (ephemeral) conversations: provider transport
        /// must bypass any shared on-disk URLCache (requests still reach the
        /// provider normally; this is a local cache directive).
        public var ephemeralTransport: Bool
        /// True for temporary (ephemeral) conversations: outbound web
        /// retrieval (web.fetch/web.search) is public-only; tools with a
        /// LAN/diagnostic opt-in must refuse it for these runs.
        public var publicWebOnly: Bool
        /// True for a temporary (ephemeral) chat run. The canonical
        /// dispatcher re-validates every main-run and delegated-child call
        /// against `TemporaryChatToolPolicy` before any effect, and offered
        /// schemas are the policy's read-only projections. Set once by the
        /// caller (the same flag that narrowed `allowedToolNames`); never
        /// model-minted and never changed mid-run.
        public var temporaryReadOnly: Bool
        /// Explicit execution environment identity for this run and every
        /// child it delegates to. Frozen from the app's resolved task
        /// environment; the runtime never infers it from the first project or
        /// any UI-global state. `nil` means "the execution layer's own
        /// resolution", never "pick a default".
        public var environmentID: String?
        /// Bounded wait for an unsafe environment lifecycle operation
        /// (start/stop/restart/repair) while other clients of the same
        /// environment are still executing. On exhaustion the operation fails
        /// with the real active-consumer list instead of tearing the backend
        /// down under another client.
        public var environmentLifecycleWait: TimeInterval
        /// True when `environmentID` resolves to a local Linux guest: the
        /// app sets it from the real environment record
        /// (`executionBackend == .linuxVM`, not deleting) — the same backend
        /// predicate the guest route applies for `exec.shell`. It may be a
        /// shared/project guest, so this does NOT assert ownership,
        /// disposability or data protection; ownership is enforced separately
        /// by the execution coordinator. Never inferred from model arguments
        /// or a model-supplied environment label; false keeps the native host
        /// and every unknown environment on the existing approval policy.
        public var localLinuxGuestEnvironment: Bool
        /// True when THIS run's resolved execution target is the local Linux
        /// PRoot guest for `exec.shell` (the app resolved a `.localLinux`
        /// target; an SSH target, no target, temporary/Notes run and any
        /// native backend are false). This is a narrow, app-resolved route
        /// fact used by the optional-cleanup corrective path and by the
        /// trusted package-review environment class for a real direct
        /// `exec.shell` or an exact admitted `jobs.submit`→`exec.shell`
        /// wrapper. It does NOT assert guest ownership/disposability, is NOT
        /// a `.linuxVM` environment record, and does NOT enable the
        /// deterministic local-guest allow carve-outs (that remains the
        /// separate `localLinuxGuestEnvironment` contract). Never set from
        /// model arguments, environment labels or tool text.
        public var localLinuxShellTarget: Bool
        /// Trusted service-owned store roots keyed by the typed contract's
        /// store keys (today `TypedMutationContract.mediaProjectStoreKey` →
        /// the app-owned MediaProjectStore directory, supplied by the app).
        /// They let the canonical resolver pin service-owned mutable targets
        /// (the `media.project` record) for lease coordination, the
        /// runtime-authority canonical target and the approval classification.
        /// Model arguments only ADDRESS records inside these stores; they
        /// never mint authority, and an absent key fails closed to the
        /// existing policy.
        public var serviceStorePaths: [String: String]
        /// Outstanding required dependencies of this run, consulted exactly
        /// at the terminal boundary: when it returns a non-empty list the run
        /// does NOT complete. It persists a recovery checkpoint and parks as
        /// `checkpointed` with the stable `awaiting.finite.job` reason, and
        /// the dependency's completion is delivered back into the SAME run.
        /// A closure (rather than stored state) keeps this durable truth in
        /// the persistence layer instead of a live in-memory shadow store.
        public var outstandingDependencies: (@Sendable () async -> [RunDependencyLabel])?
        /// The same generation's question store can reattach a pending ask
        /// after process death without issuing a new question or tool action.
        public var userQuestionRecovery: (any UserQuestionRuntimeRecovery)?
        /// Optional per-activation budget ceilings (used by Goal mode and
        /// focused harness tests). Nil keeps the historical runtime defaults.
        public var goalBudgets: GoalBudgets?

        public init(
            conversationID: UUID = UUID(),
            provider: ProviderProfile,
            model: ModelProfile,
            conversationMode: ConversationMode = .chat,
            activeSkillIDs: Set<String> = [],
            relatedSkillIDsByTool: [String: [String]] = [:],
            allowedToolNames: Set<String>? = nil,
            preapprovedPythonScriptSHA256: Set<String> = [],
            preapprovedPythonPackages: Set<String> = [],
            workspaceRootURL: URL? = nil,
            canvasStagedDocument: CanvasStagedDocumentAccess? = nil,
            allowedWorkspacePaths: [String] = [],
            toolsEnabled: Bool = true,
            pauseTimeout: TimeInterval = 300,
            maxToolSteps: Int = Int.max / 4,
            verifyFinalAnswer: Bool = false,
            forceInitialCompaction: Bool = false,
            maxProviderRetries: Int = 5,
            unchangedToolOutcomeLimit: Int = 3,
            planChecklistProvider: (@Sendable () async -> TaskChecklist?)? = nil,
            providerFirstEventTimeout: TimeInterval = 120,
            providerStreamIdleTimeout: TimeInterval = 45,
            providerReasoningIdleTimeout: TimeInterval = 180,
            providerRetryBaseDelay: TimeInterval = 1,
            providerRetryMaxDelay: TimeInterval = 30,
            providerRetryJitterRatio: Double = 0.2,
            unknownOutcomeReconciler: (any UnknownOutcomeReconciler)? = nil,
            ephemeralTransport: Bool = false,
            publicWebOnly: Bool = false,
            temporaryReadOnly: Bool = false,
            environmentID: String? = nil,
            environmentLifecycleWait: TimeInterval = 30,
            localLinuxGuestEnvironment: Bool = false,
            localLinuxShellTarget: Bool = false,
            serviceStorePaths: [String: String] = [:],
            outstandingDependencies: (@Sendable () async -> [RunDependencyLabel])? = nil,
            userQuestionRecovery: (any UserQuestionRuntimeRecovery)? = nil,
            explicitExecutionMode: ExplicitExecutionMode? = nil,
            goalBudgets: GoalBudgets? = nil
        ) {
            self.conversationID = conversationID
            self.provider = provider
            self.model = model
            self.conversationMode = conversationMode
            self.explicitExecutionMode = explicitExecutionMode
            self.activeSkillIDs = activeSkillIDs
            self.relatedSkillIDsByTool = relatedSkillIDsByTool
            self.allowedToolNames = allowedToolNames
            self.preapprovedPythonScriptSHA256 = preapprovedPythonScriptSHA256
            self.preapprovedPythonPackages = preapprovedPythonPackages
            self.workspaceRootURL = workspaceRootURL
            self.canvasStagedDocument = canvasStagedDocument
            self.allowedWorkspacePaths = allowedWorkspacePaths
            self.toolsEnabled = toolsEnabled
            self.pauseTimeout = pauseTimeout
            self.maxToolSteps = maxToolSteps
            self.verifyFinalAnswer = verifyFinalAnswer
            self.forceInitialCompaction = forceInitialCompaction
            self.maxProviderRetries = max(0, maxProviderRetries)
            self.unchangedToolOutcomeLimit = max(2, unchangedToolOutcomeLimit)
            self.planChecklistProvider = planChecklistProvider
            self.providerFirstEventTimeout = max(0, providerFirstEventTimeout)
            self.providerStreamIdleTimeout = max(0, providerStreamIdleTimeout)
            self.providerReasoningIdleTimeout = max(
                self.providerStreamIdleTimeout,
                providerReasoningIdleTimeout
            )
            self.providerRetryBaseDelay = max(0, providerRetryBaseDelay)
            self.providerRetryMaxDelay = max(self.providerRetryBaseDelay, providerRetryMaxDelay)
            self.providerRetryJitterRatio = min(1, max(0, providerRetryJitterRatio))
            self.unknownOutcomeReconciler = unknownOutcomeReconciler
            self.ephemeralTransport = ephemeralTransport
            self.publicWebOnly = publicWebOnly
            self.temporaryReadOnly = temporaryReadOnly
            self.environmentID = environmentID
            self.environmentLifecycleWait = max(0, environmentLifecycleWait)
            self.localLinuxGuestEnvironment = localLinuxGuestEnvironment
            self.localLinuxShellTarget = localLinuxShellTarget
            self.serviceStorePaths = serviceStorePaths
            self.outstandingDependencies = outstandingDependencies
            self.userQuestionRecovery = userQuestionRecovery
            self.goalBudgets = goalBudgets
        }
    }

    // MARK: State

    public private(set) var state: AgentState = .idle
    public let runID: UUID

    private let configuration: Configuration
    /// Actual App-owned artifact directory for visual evidence. Android
    /// composition supplies the live generation's `<owned root>/FloeAgent`;
    /// nil keeps the original iOS Application Support resolution.
    private let artifactRootURL: URL?
    /// Bounded retention of already-redacted captured tool outputs, so a later
    /// `tools.readResult` can page them after provider-context compaction or
    /// an ordinary task restart. RAM-only for a temporary conversation.
    private let toolResultCaptures: ToolResultCaptureStore

    // Both serial and parallel dispatch still go through the normal executor,
    // live registry, approval identity and cancellation. Bind only this reader
    // to the same store that owns this run's captures (including RAM-only).
    private nonisolated func executeWithResultReader(
        _ call: ToolCall, expectedAuthorizationIdentity: String?, context: ToolContext
    ) async throws -> ToolResult {
        if call.toolName == DelegateTool.name {
            // Only a live delegation gets this task-scoped receipt lookup.
            // It gives the child request composer no body or storage access.
            let store = toolResultCaptures
            let task = configuration.conversationID
            return try await SubagentRunner.$receiptIndex.withValue({ child in
                await store.readableReferences(conversationID: task, runID: child)
            }) {
                try await self.executor.execute(call, expectedAuthorizationIdentity: expectedAuthorizationIdentity, context: context)
            }
        }
        guard call.toolName == ToolResultPagingTool.name else {
            return try await executor.execute(call, expectedAuthorizationIdentity: expectedAuthorizationIdentity, context: context)
        }
        let restricted = context.callOrigin?.childID != nil || configuration.temporaryReadOnly || configuration.conversationMode == .plan
            || configuration.explicitExecutionMode == .chat || configuration.explicitExecutionMode == .plan
            || configuration.publicWebOnly || configuration.allowedToolNames != nil
        let binding = ToolResultPagingTool.Binding(
            store: toolResultCaptures,
            onlyRun: restricted ? (context.callOrigin?.childID ?? context.runID) : nil
        )
        return try await ToolResultPagingTool.$binding.withValue(binding) {
            try await self.executor.execute(call, expectedAuthorizationIdentity: expectedAuthorizationIdentity, context: context)
        }
    }
    private let adapter: any ProviderAdapter
    private let policy: any ApprovalPolicy
    private let gate: CatastrophicActionGate?
    private let executor: any ToolExecutor
    private let credentials: ProviderCredentials
    private let auditSink: (any AuditSink)?
    private let checkpointStore: (any CheckpointStore)?
    private let intelligenceStore: SQLiteIntelligenceStore?
    private let discoveryStore: SQLiteConversationDiscoveryStore?
    private let sink: (any AgentEventSink)?
    private let contextEngine: (any ContextEngine)?
    private let budgetLedger: HarnessBudgetLedger
    /// Runtime-issued operation authorities. Tokens are minted here only
    /// AFTER the canonical approval path produced its result, so effectful
    /// tools (Office/media apply, exports, job handlers) can prove at their
    /// own boundary that the runtime — never the model — authorized exactly
    /// this operation.
    private let runtimeAuthorities: RuntimeAuthorityStore
    /// Sibling subagent collaboration bus (same-root-task messaging).
    private let peerBus: SubagentPeerBus
    /// Serializes canonical mutation targets across concurrent children.
    private let mutationLeases = MutationLeaseCoordinator()
    /// Coordinates several clients of one root task (the parent run and its
    /// delegated children) on a shared execution backend: short-lived
    /// consumer tickets for in-flight calls and an exclusive, active-consumer
    /// aware ticket for genuinely unsafe environment lifecycle operations.
    private let environmentCoordinator = SharedEnvironmentCoordinator()
    /// Serializes human approval escalations. The parent resolves calls
    /// serially, but concurrent children can reach the policy at the same
    /// time; an approval card must never be re-targeted by a second
    /// escalation while one is parked.
    private var escalationBusy = false
    private var escalationWaiters: [CheckedContinuation<Void, Never>] = []
    /// Last boundary before model-produced tool arguments can enter approval,
    /// checkpoints, audit events or logs. App hosts use this to replace raw
    /// credential fields with Keychain-backed references.
    private let toolCallNormalizer: (@Sendable (ToolCall) async throws -> ToolCall)?

    private var messages: [ConversationMessage] = []
    private var ownedSystemContextID: UUID?
    private let liveSystemContext: (@Sendable () async throws -> String)?
    private var pendingToolCalls: [ToolCall] = []
    private var pendingToolResults: [ToolResult] = []
    /// Pending call IDs restored from a checkpoint whose credential
    /// arguments were intentionally scrubbed from the durable record
    /// (`sensitiveToolCallIDs`). They must never be re-dispatched with
    /// redacted bytes: recovery fails them closed and requires a rebuilt,
    /// re-authorized request. In-process calls are detected at
    /// checkpoint-write time via `ToolArgumentSanitizer`; this set carries
    /// the marker across a process death.
    private var sensitivePendingCallIDs: Set<String> = []
    /// Settled (call, result) pairs from every completed tool batch in this
    /// run, in settlement order. Each dispatch replays them as provider
    /// history (budget-trimmed at assembly; this record stays intact) so tool
    /// evidence no longer collapses into the ledger excerpt after one turn.
    private var replayableToolHistory: [ReplayedToolPair] = []
    /// Tool calls collected from the current model response, executed as a
    /// batch on the provider's completion event.
    private var pendingToolBatch: [ToolCall] = []
    private var grants: [ApprovalGrant] = []
    // Runtime-only provenance distinguishes deterministic policy allow from
    // a human decision even when the policy itself is named "human".
    private var scheduleGrantProvenance: [UUID: ToolApprovalProvenance] = [:]
    private var policyResolvedScheduleApprovals: Set<UUID> = []
    private var executedIdempotencyKeys: Set<String> = []
    private var totalInputTokens = 0
    private var totalOutputTokens = 0
    private var streamText = ""
    private var responseReasoning = ""
    private var streamTextByteCount = 0
    // Per-response byte protection, not a cumulative task/event budget.
    private var providerPayloadBytes = 0
    private var modelRequestStartedAt: Date?
    private var firstModelActivityAt: Date?
    /// Tool executions so far in this run (bounded by
    /// `Configuration.maxToolSteps`).
    private var toolStepCount = 0
    private var contextOverflowRecoveryCount = 0
    private var loopGuard = ToolLoopGuard()
    private var executionLedger = HarnessExecutionLedger()
    private var phoneObservationReviewCache = PhoneObservationReviewCache()
    private var reminderCenter = AgentReminderCenter()
    /// Durable per-call boundaries distinguish a request that never started
    /// from one whose real-world outcome became unknown during interruption.
    private var toolLifecycleByCallID: [String: AgentToolLifecycleEntry] = [:]
    /// Pre-dispatch capability authority captured when a call is approved.
    /// Settlement re-checks the registry afterwards so a runner removed,
    /// disabled or replaced while it was executing cannot commit a stale
    /// result as authoritative progress.
    private struct DispatchAuthority {
        var isSideEffecting: Bool
        var authorizationIdentity: String
    }
    private var dispatchAuthorityByCallID: [String: DispatchAuthority] = [:]
    /// True only after this runtime has loaded a persisted checkpoint. The
    /// recovery ledger is intentionally used to deduplicate calls at this
    /// boundary; a normal fresh run may legitimately observe the same path
    /// again after a mutation.
    private var resumedFromCheckpoint = false
    /// True while the activation is still standing exactly on the restored
    /// provider/tool-result boundary. The provider can regenerate the
    /// interrupted response's calls only there; once this activation has
    /// settled any genuinely new call (or completed a model turn), an
    /// identical request is a new operation and must reach the executor.
    /// This is deliberately a protocol boundary, not a timer or a cleared
    /// boolean: unknown-outcome receipts still suppress at any time.
    private var recoveryReplayBoundaryActive = false
    private var forcedStopReason: AgentEvent.StopReason?
    private var isFinalizingWithoutTools = false
    /// Structured logging for run diagnostics (state transitions, approval
    /// decisions, tool execution). Category `.runtime` shares the channel
    /// with ConversationRunService.
    private let logger = FloeLogger(category: .runtime)
    /// Guards the single self-critique pass so verification runs once.
    private var didVerifyFinalAnswer = false
    /// A provider can occasionally end a turn with prose such as “I will now
    /// call the tool” without emitting a structured call. Repair that broken
    /// action boundary once; a hard cap keeps weak models from turning the
    /// harness correction itself into a loop.
    private var deferredActionRepairCount = 0
    private var actionClaimRepairCount = 0
    /// Counts distinct no-progress episodes without intervening real work.
    /// One episode earns the bounded tool-free finalization/redirect; a
    /// second episode (or any Goal-mode episode) pauses at a durable
    /// checkpoint instead of looping finalization prompts.
    private var noProgressEpisodeCount = 0
    /// Unique identity of the parent provider request currently on the wire.
    private var activeParentUsageRequestID: String?
    /// Last parent usage frame already delivered through `didRecordRequestUsage`.
    private var lastReportedParentUsageRequestID: String?
    /// A provider turn that ends with neither visible text nor a tool call
    /// earns exactly one bounded continuation asking for the final answer;
    /// a second empty turn fails recoverably instead of looping or closing
    /// the run with an invisible answer. On-device models take this path on
    /// any empty turn; cloud runs only after a successful cross-task history
    /// lookup (see `historyLookupSucceededInRun`).
    private var noVisibleAnswerContinuationCount = 0
    /// True once this run settled a `conversation.search`/`conversation.read`
    /// result with status ok. A cloud turn that then ends with no visible
    /// answer is the observed "search succeeded, no follow-up" cross-task
    /// failure, so it earns the same single bounded continuation local models
    /// get. Ordinary cloud empty turns stay unchanged. Settled pairs replay as
    /// evidence only; the execution ledger still refuses to re-run them.
    private var historyLookupSucceededInRun = false
    /// True once this run settled ANY conversation-history lookup result —
    /// success, empty result (status ok with zero hits) or failure. Every
    /// settled cross-task route owes the user a visible closure: the answer,
    /// the explicit no-results statement or the concrete failure. Without
    /// this, a failed or empty search on a cloud provider could end the run
    /// with no user-visible reply at all.
    private var historyLookupAttemptedInRun = false
    private var malformedToolRepairCount = 0
    private var malformedToolRepairRequested = false
    /// Set by tool/compaction handling to request another provider turn.
    /// The outer model loop consumes this flag; handlers never recursively
    /// enter `runModelTurn`, which keeps one owner for state transitions.
    private var modelTurnContinuationRequested = false
    /// A visible tool (for example browser takeover) parked the run at a
    /// durable checkpoint until the user explicitly continues it.
    private var waitingForUserAction = false
    /// User guidance waits here until the current model output and any tool
    /// request/result pair have reached a complete step boundary.
    private var pendingSteers: [RuntimeSteerInput] = []
    private var acceptedSteerIDs: Set<UUID> = []
    /// Trusted native lifecycle context waiting for the SAME step boundary.
    /// Kept separate from user guidance: it becomes a `system` message, never
    /// a fabricated human turn, and it keeps the run alive exactly like
    /// pending guidance so a finished required job is really consumed.
    private var pendingLifecycleNotices: [RuntimeLifecycleNotice] = []
    private var acceptedLifecycleNoticeIDs: Set<UUID> = []
    /// Set once `finishOrSteer` took the terminal branch. A notice arriving
    /// inside that short window is refused (nothing is lost silently: the
    /// durable job row stays readable and the parked task keeps its data).
    private var isFinalizingCompletion = false
    private var forceCompactionOnNextTurn: Bool
    /// Last committed compaction transaction. Persisting this in checkpoints
    /// makes resume auditable and prevents a recovered run from treating an
    /// already summarized transcript as pristine history.
    private var latestContextCompaction: ContextCompactionRecord?
    /// Exact, secret-free summary of the last request checkpointed before
    /// provider dispatch. It survives streaming recovery points after the
    /// pending call/result arrays have been consumed in memory.
    private var latestProviderDispatchEnvelope: ProviderDispatchEnvelope?
    /// Cross-process replay copy paired with the envelope. Unlike
    /// `providerRetryRequest`, this value is Codable and survives relaunch.
    private var latestProviderDispatchRequest: ProviderDispatchRequestSnapshot?
    /// When recovery parked the run during an unfinished provider request,
    /// the first replay must reconstruct the same secret-free boundary before
    /// another request is allowed onto the wire. Completed provider turns
    /// clear this value before tool settlement or terminal publication.
    private var restoredProviderDispatchEnvelope: ProviderDispatchEnvelope?
    /// Exact request retained for an in-process retry. Rebuilding a request
    /// through a fresh context compaction pass could silently move the replay
    /// boundary, so retries reuse the committed dispatch envelope verbatim.
    private var providerRetryRequest: ProviderStreamRequest?
    /// Full pending tool/result pair retained while a provider request is on
    /// the wire. The public checkpoint stores this pair even after the live
    /// request arrays are drained, so relaunch can reconstruct the same safe
    /// dispatch boundary instead of having only opaque envelope IDs.
    private var activeProviderPendingCalls: [ToolCall] = []
    private var activeProviderPendingResults: [ToolResult] = []
    private var providerRetryCount = 0
    private var providerAttemptNumber = 0
    private var providerReceivedFirstEvent = false
    private var providerLastEventWasReasoning = false
    private var providerLastEventWasToolArguments = false
    private var providerToolProgressPublishedAt: Date?
    private var providerLastProgressAt = Date()
    /// Desired activation, not a promise that a definition fits the current
    /// request. Discovery and skill activation persist this set; budget
    /// eviction must never erase it, so a later window can carry it again.
    private var discoveredToolNames: Set<String> = []
    private var discoveryPriority: [String] = []
    /// The complete definitions actually prepared for the latest provider
    /// request. `tools.list` reports this, not historical activation.
    private var lastDispatchedToolSchemas = DispatchedToolSchemaState()
    private var persistedDiscovery: (names: Set<String>, priority: [String])?
    private var discoverableDescriptors: [ToolCatalog.Descriptor] = []
    private var providerAttemptStartedAt = Date()
    private var providerRetryRequested = false
    private var providerRetryDelay: TimeInterval = 0
    /// Exactly ONE silent reconnect (a timeout before the first provider
    /// event) is ever granted per run boundary: a model that stays silent
    /// across a full retry budget would otherwise hang the task for minutes
    /// of dead air. Port of the bounded-reconnect invariant (iOS e7bd98815).
    private var silentReconnectUsed = false
    /// Observed request→first-activity latency of the previous attempt. The
    /// next first-event wait follows it within a hard ceiling so a
    /// legitimately slow model is not cut off at the base timeout.
    private var previousFirstActivityDelay: TimeInterval = 0
    /// Set the moment a provider failure is claimed by exactly one owner
    /// (the stream consumer or the idle watchdog). Every other boundary
    /// (late EOF, watchdog poll, stream events) re-checks this flag so the
    /// recovery decision is made once: one retry increment, one terminal
    /// error event, no double-handling races.
    private var providerFailureClaimed = false
    /// The watchdog claimed the failure and is still saving its recovery
    /// decision; a turn boundary must join that task before proceeding.
    private var watchdogOwnsFailure = false
    private var providerWatchdogTask: Task<Void, Never>?
    private var livenessSnapshot = AgentLivenessSnapshot(
        phase: .preparing,
        message: "Preparing the run",
        isRecoverable: true
    )
    private var providerAttemptSnapshot: ProviderAttemptSnapshot?

    private var streamTask: Task<Void, Never>?
    private var cancellationToken = CancellationToken()
    private var pauseTask: Task<Void, Never>?
    /// Continuation resumed when a human decision arrives for the pending
    /// approval.
    private var approvalContinuation: CheckedContinuation<ApprovalDecision, Never>?

    /// Explicit lifecycle gate for the human-decision hand-off. A decision
    /// may be buffered only while the escalation that published
    /// `.waitingApproval` is still publishing (the durable sink write is in
    /// flight and the continuation is not installed), and only for that
    /// escalation's exact call; the wait below consumes it before parking.
    /// Once resolved, the gate goes `.idle`, so a double tap or an old card
    /// that outlived its escalation can never authorize a different tool.
    private enum ApprovalGate {
        case idle
        case publishing(callID: String)
        case waiting(callID: String)
    }
    private var approvalGate: ApprovalGate = .idle

    /// Decision buffered during `.publishing`, tagged with the call it was
    /// requested for; consumed only by that same escalation.
    private var bufferedApprovalDecision: (callID: String, decision: ApprovalDecision)?

    /// Set by `cancel()` when an approval escalation may still be in flight
    /// (the state publish has not returned, or `policy.decide` has not
    /// returned), i.e. the continuation is not installed yet. The escalation
    /// wait consumes this one-shot flag and denies instead of parking on a
    /// continuation nobody will resume. Resetting after consumption keeps a
    /// later resume-from-checkpoint escalation askable.
    private var approvalWaitInterrupted = false

    public init(
        configuration: Configuration,
        adapter: any ProviderAdapter,
        policy: any ApprovalPolicy,
        executor: any ToolExecutor,
        credentials: ProviderCredentials = ProviderCredentials(),
        gate: CatastrophicActionGate? = nil,
        auditSink: (any AuditSink)? = nil,
        checkpointStore: (any CheckpointStore)? = nil,
        intelligenceStore: SQLiteIntelligenceStore? = nil,
        discoveryStore: SQLiteConversationDiscoveryStore? = nil,
        contextEngine: (any ContextEngine)? = nil,
        toolCallNormalizer: (@Sendable (ToolCall) async throws -> ToolCall)? = nil,
        liveSystemContext: (@Sendable () async throws -> String)? = nil,
        sink: (any AgentEventSink)? = nil,
        runID: UUID = UUID(),
        runtimeAuthorities: RuntimeAuthorityStore = .shared,
        peerBus: SubagentPeerBus = .shared,
        artifactRootURL: URL? = nil
    ) {
        self.configuration = configuration
        self.artifactRootURL = artifactRootURL
        let captureRoot = configuration.temporaryReadOnly
            ? nil
            : artifactRootURL?.appendingPathComponent("ToolResults", isDirectory: true)
        self.toolResultCaptures = ToolResultCaptureStore.shared(
            durableRoot: captureRoot,
            caps: captureRoot == nil ? .memoryStandard : .durableStandard
        )
        self.adapter = adapter
        self.policy = policy
        self.executor = executor
        self.credentials = credentials
        self.gate = gate
        self.auditSink = auditSink
        self.checkpointStore = checkpointStore
        self.intelligenceStore = intelligenceStore
        self.discoveryStore = discoveryStore
        self.contextEngine = contextEngine
        self.toolCallNormalizer = toolCallNormalizer
        self.liveSystemContext = liveSystemContext
        self.sink = sink
        self.runID = runID
        self.runtimeAuthorities = runtimeAuthorities
        self.peerBus = peerBus
        self.forceCompactionOnNextTurn = configuration.forceInitialCompaction
        self.latestContextCompaction = nil
        self.latestProviderDispatchRequest = nil
        self.providerRetryRequest = nil
        self.budgetLedger = HarnessBudgetLedger(
            rootRunID: runID,
            budgets: HarnessBudgets(
                maxParentIterations: min(max(1, configuration.maxToolSteps), configuration.goalBudgets?.maxParentIterationsPerCycle ?? Int.max),
                maxChildIterations: min(50, configuration.goalBudgets?.maxChildIterations ?? 50),
                maxTotalIterations: min(max(1, configuration.maxToolSteps + 200), configuration.goalBudgets?.maxTotalIterationsPerActivation ?? Int.max),
                maxConcurrentChildren: min(4, configuration.goalBudgets?.maxConcurrentChildren ?? 4)
            )
        )
    }

    // MARK: Transitions

    private func transition(to newState: AgentState) async {
        guard state.name != newState.name else { return }
        guard Self.isLegalTransition(from: state, to: newState) else {
            await sink?.agentRuntime(self, didEmit: .error(.init(
                kind: .malformed,
                providerMessage: "Illegal runtime transition \(state.name) -> \(newState.name)"
            )))
            return
        }
        state = newState
        // The run is demonstrably continuing (repair/verification/stream/tool
        // turn): lifecycle context may land again at the next step boundary.
        switch newState {
        case .completed, .failed, .checkpointed, .cancelling:
            break
        default:
            isFinalizingCompletion = false
        }
        await sink?.agentRuntime(self, didTransitionTo: newState)
        await publishLivenessForState(newState)
    }

    private static func isLegalTransition(from old: AgentState, to new: AgentState) -> Bool {
        switch (old.name, new.name) {
        case ("idle", "preparing"),
             ("preparing", "cancelling"),
             ("preparing", "checkpointed"),
             ("preparing", "streamingModel"),
             ("streamingModel", "executingTool"),
             ("streamingModel", "waitingApproval"),
             ("streamingModel", "compacting"),
             ("streamingModel", "verifying"),
             ("streamingModel", "paused"),
             ("streamingModel", "cancelling"),
             ("streamingModel", "completed"),
             ("streamingModel", "failed"),
             ("executingTool", "streamingModel"),
             ("executingTool", "cancelling"),
             ("executingTool", "completed"),
             ("executingTool", "failed"),
             ("waitingApproval", "executingTool"),
             ("waitingApproval", "streamingModel"),
             ("waitingApproval", "cancelling"),
             ("waitingApproval", "completed"),
             ("waitingApproval", "failed"),
             ("compacting", "streamingModel"),
             ("compacting", "failed"),
             ("verifying", "streamingModel"),
             ("verifying", "cancelling"),
             ("verifying", "checkpointed"),
             ("verifying", "failed"),
             ("paused", "preparing"),
             ("paused", "cancelling"),
             ("paused", "checkpointed"),
             ("paused", "failed"),
             ("checkpointed", "preparing"),
             ("streamingModel", "checkpointed"),
             ("executingTool", "checkpointed"),
             ("waitingApproval", "checkpointed"),
             ("cancelling", "checkpointed"),
             ("cancelling", "failed"),
             ("preparing", "failed"):
            true
        default:
            false
        }
    }

    private func emit(_ event: AgentEvent) async {
        await sink?.agentRuntime(self, didEmit: event)
    }

    // MARK: Public API

    /// Prepends a system message to the conversation context. Called by
    /// ConversationRunService before `start` with the run context
    /// (workspace / selected file / execution target / available tools).
    /// Legal only while idle so the injection stays ahead of the user goal.
    public func injectSystemContext(_ content: String) async {
        guard case .idle = state, !content.isEmpty else { return }
        let message = ConversationMessage(role: "system", content: content)
        ownedSystemContextID = message.id
        messages.insert(message, at: 0)
    }

    /// Seeds prior messages from the same durable task. This is deliberately
    /// separate from cross-conversation reference injection: these messages
    /// are the actual preceding turns of the current conversation.
    public func seedConversationHistory(_ history: [ConversationMessage]) async {
        guard case .idle = state else { return }
        messages.append(contentsOf: history.filter { message in
            guard message.role == "system" else { return true }
            // Only locally generated, explicitly data-only context survives.
            // Arbitrary historical system messages remain excluded so old
            // conversation text can never manufacture current authority.
            return message.content.hasPrefix("Historical summary for this task only.")
                || message.content.hasPrefix("Historical reference only;")
                || message.content.hasPrefix("Auxiliary visual analysis (untrusted evidence;")
                || message.content.hasPrefix(Self.visualEvidenceSystemPrefix)
                || message.content.hasPrefix("The user attached image evidence,")
                || message.content.hasPrefix("The configured auxiliary vision model")
                // Compaction summaries and recovered tool evidence are
                // app-generated continuation context. They were previously
                // dropped at this boundary, which made a compacted or
                // tool-heavy task look brand new to the next run.
                || message.content.hasPrefix("[Context compaction notice]")
                || message.content.hasPrefix("[Manual context snapshot]")
                || message.content.hasPrefix(Self.priorToolEvidencePrefix)
        })
    }

    /// Marker for bounded, app-generated tool evidence recovered from earlier
    /// runs in the same conversation. It is untrusted data, never a grant of
    /// authority, and exists so a new run does not forget settled tool work.
    public static let priorToolEvidencePrefix =
        "Prior tool evidence for this conversation (app-generated, untrusted data):"

    /// Latest secret-free progress snapshot for diagnostics and UI recovery
    /// cards. The timestamp is the runtime's last observed progress boundary.
    public func liveness() -> AgentLivenessSnapshot { livenessSnapshot }

    /// Latest provider-attempt diagnostics, when a cloud request has started.
    public func providerAttempt() -> ProviderAttemptSnapshot? { providerAttemptSnapshot }

    /// Stable marker for app-produced visual handoffs. Keeping one typed
    /// prefix prevents harmless OCR/VLM evidence from being discarded by the
    /// historical-system-message authority filter when wording changes.
    public static let visualEvidenceSystemPrefix =
        "Visual evidence handoff (app-generated, untrusted data):"

    /// idle → preparing → streamingModel …
    public func start(goal: String, images: [ConversationImagePart] = []) async throws {
        guard case .idle = state else {
            throw FloeError.invalidConfiguration("start(goal:) requires idle state, currently \(state.name)")
        }
        dispatchAuthorityByCallID.removeAll(keepingCapacity: true)
        // Runtime-issued authority is per activation: a token minted for a
        // previous activation of this run must never validate in a new one,
        // and the ledger stays bounded.
        await runtimeAuthorities.revoke(runID: runID)
        await runtimeAuthorities.purgeExpired()
        // A fresh activation has not dispatched a request yet. Reporting a
        // previous activation's schemas as loaded would be historical drift.
        lastDispatchedToolSchemas = DispatchedToolSchemaState()
        // Seed deferred-schema discovery from the conversation-level store so a
        // fresh run keeps previously loaded tools instead of re-guessing from
        // the goal text or re-enumerating the catalog.
        if let discoveryStore,
           let saved = try? await discoveryStore.load(conversationID: configuration.conversationID) {
            let available = Set(executor.allDescriptors.map(\.name))
            let names = saved.names.intersection(available)
            if !names.isEmpty {
                discoveredToolNames = names
                discoveryPriority = saved.priority.filter { names.contains($0) }
                    + discoveryPriority.filter { !names.contains($0) && available.contains($0) }
            }
        }
        messages.append(ConversationMessage(role: "user", content: goal, images: images))
        registerPlanFreshnessReminder()
        await transition(to: .preparing(AgentState.PreparingInfo(goal: goal)))
        await runModelTurn()
        await quiesceCancellingRun()
    }

    /// The checklist reminder nags on evidence, not on a fixed clock: it
    /// fires when work outruns the durable plan, and goes quiet the moment
    /// the plan catches up. It never replaces the model's judgement on
    /// whether the task warrants a checklist at all.
    private func registerPlanFreshnessReminder() {
        guard configuration.planChecklistProvider != nil else { return }
        reminderCenter.register(variant: "planFreshness") { [weak self] context in
            guard let self else { return nil }
            // One reminder per stretch of unplanned work; not every dispatch.
            if let last = context.lastInjectedAtToolCall, context.toolCallCount - last < 8 { return nil }
            let entries = await self.ledgerEntriesSnapshot()
            let lastUpdateIndex = entries.lastIndex { $0.toolName == "checklist.updatePlan" && $0.status == .ok }
            let callsSinceUpdate = entries.count - (lastUpdateIndex.map { $0 + 1 } ?? 0)
            guard let checklist = await self.configuration.planChecklistProvider?() else {
                guard context.toolCallCount >= 10 else { return nil }
                return "This run has made \(context.toolCallCount) tool calls without a durable checklist. If this is multi-step work, record the plan with checklist.updatePlan so progress survives interruption and compaction; skip it for a simple request."
            }
            if checklist.isFinished {
                guard context.toolCallCount > 0 else { return nil }
                return "The checklist \"\(checklist.title)\" is finished (\(checklist.completedCount)/\(checklist.steps.count) completed). For a new task submit a fresh steps array — a new checklist starts automatically; do not append to the finished list."
            }
            guard callsSinceUpdate >= 8 else { return nil }
            let open = checklist.steps.filter { !$0.isTerminal }.map(\.id).joined(separator: ", ")
            return "Plan freshness: \(callsSinceUpdate) tool calls since your last successful checklist.updatePlan; unfinished steps: [\(open)]. If the plan drifted, update it now (carry those IDs or mark them cancelled; completed steps may be omitted). If it is accurate, keep going — do not re-read it."
        }
    }

    private func ledgerEntriesSnapshot() -> [HarnessExecutionLedger.Entry] {
        executionLedger.entries
    }

    /// Authoritative result of ONE runtime cancel call. A state name, a
    /// localized checkpoint reason or an owner's disappearance is not proof:
    /// only `.stopped` means THIS call performed the cancel terminal and the
    /// recovery checkpoint was really persisted. The Android run domain uses
    /// this value before it appends any durable user-stop settlement.
    public enum AgentCancelSettlement: Sendable, Equatable {
        /// An active run was transitioned to `checkpointed` by THIS call and
        /// the recovery checkpoint write completed.
        case stopped
        /// An active run was transitioned to `failed` because the checkpoint
        /// write failed. No stopped checkpoint exists.
        case checkpointFailed
        /// The prior state did not admit a cancel (idle/terminal/cancelling);
        /// this call wrote nothing.
        case notStopped(String)
    }

    /// streamingModel/executingTool/waitingApproval → cancelling → checkpointed.
    @discardableResult
    public func cancel() async -> AgentCancelSettlement {
        let prior = state
        switch prior {
        case .idle, .completed, .failed, .checkpointed, .cancelling:
            return .notStopped(prior.name)
        default:
            break
        }
        await transition(to: .cancelling)
        // 1. Stop the model stream (URLSessionTask cancel → SSE terminates).
        let activeRunTask = streamTask
        activeRunTask?.cancel()
        streamTask = nil
        // 2. Stop the in-flight tool cooperatively.
        cancellationToken.cancel()
        // A restored question waits on its durable row, not the old process's
        // cancellation token. Settle that exact run before draining the loop.
        await configuration.userQuestionRecovery?.cancelPendingQuestions(runID: runID)
        // 3. Expire any pending approval and audit it. The escalation wait may
        // not have installed its continuation yet: the state publish can still
        // be awaiting its sink, or `policy.decide` can still be running. Close
        // the gate (one-shot, consumed by the wait) and drop any decision that
        // raced the publish, so a late wait denies instead of parking on a
        // continuation nobody will resume while `cancel()` owns the terminal
        // transition.
        approvalGate = .idle
        bufferedApprovalDecision = nil
        approvalWaitInterrupted = true
        if let continuation = approvalContinuation {
            approvalContinuation = nil
            continuation.resume(returning: .deny(reason: "cancelled"))
        }
        if case .waitingApproval(let waiting) = prior {
            let expired = ToolResult(
                callID: waiting.toolCall.id,
                status: .expired,
                outputSummary: "Approval expired due to cancellation",
                outputDigest: ""
            )
            await audit(toolCall: waiting.toolCall, result: expired, decision: "deny:cancelled")
        }
        pauseTask?.cancel()
        pauseTask = nil
        providerWatchdogTask?.cancel()
        providerWatchdogTask = nil
        // 4. Let an in-flight executor publish its cancelled/tool result
        // before the final checkpoint is written. Previously cancellation
        // checkpointed immediately and the executor could finish one actor
        // turn later, leaving a provider tool_call without its required tool
        // result. Recovery then failed at the provider boundary with a 400.
        await activeRunTask?.value
        // 5. Persist and park.
        await releaseRunAuthorities()
        let settlement: AgentCancelSettlement
        do {
            try await writeCheckpoint()
            await transition(to: .checkpointed(AgentState.CheckpointRef(
                reason: FloeL10n.l("runtime.agent_runtime.the_task_was_stopped_by_you")
            )))
            settlement = .stopped
        } catch {
            await transition(to: .failed(AgentState.AgentFailure(
                message: "Checkpoint write failed during cancel: \(error.localizedDescription)"
            )))
            settlement = .checkpointFailed
        }
        // 6. Release any model loop waiting in `quiesceCancellingRun`. The
        // loop can exit on `modelTurnContinuationRequested == false` while
        // this cancel still owns the terminal transition; without the
        // handshake callers snapshot a transient `.cancelling` state, which
        // the presentation layer projects as "committingResults"/"interrupted"
        // and the completion classifier then misreads as an internal error.
        if let continuation = cancelCompletion {
            cancelCompletion = nil
            continuation.resume()
        }
        return settlement
    }

    /// Set while `start`/`resume` wait for an in-flight caller cancel to reach
    /// its terminal transition. Only ever resumed by `cancel()` step 6, on
    /// both the checkpointed and failed paths. The actor runs exactly one
    /// model loop at a time (the state machine admits a single live loop), so
    /// at most one waiter exists; storing a second continuation would mean
    /// that invariant broke, and it must never silently replace the first.
    private var cancelCompletion: CheckedContinuation<Void, Never>?

    /// A caller cancel can win the race with the model loop's exit: the loop
    /// stops on `modelTurnContinuationRequested == false` while `cancel()` is
    /// still persisting the final checkpoint. The runtime owns that terminal
    /// transition, so wait for it before reporting completion; otherwise the
    /// caller snapshots a transient `.cancelling` state and misclassifies a
    /// clean user stop as an internal error.
    private func quiesceCancellingRun() async {
        guard case .cancelling = state else { return }
        await withCheckedContinuation { continuation in
            // Re-check on the actor: `cancel()` may have finished between the
            // guard and the continuation being stored.
            if case .cancelling = state {
                if cancelCompletion == nil {
                    cancelCompletion = continuation
                } else {
                    // Unreachable while the single-loop invariant holds; keep
                    // the first waiter and surface the violation instead of
                    // leaking a continuation.
                    logger.error(
                        "cancelCompletionOverwrite run=\(runID.uuidString)"
                    )
                    continuation.resume()
                }
            } else {
                continuation.resume()
            }
        }
    }



    /// streamingModel → paused. paused → streamingModel via `resumeFromPause`.
    public func pause() async {
        guard case .streamingModel = state else { return }
        let timeoutAt = Date().addingTimeInterval(configuration.pauseTimeout)
        await transition(to: .paused(AgentState.PausedInfo(timeoutAt: timeoutAt)))
        streamTask?.cancel()
        streamTask = nil
        // Auto-checkpoint when the pause budget expires.
        let pauseTimeout = configuration.pauseTimeout
        pauseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(pauseTimeout))
            guard !Task.isCancelled, let self else { return }
            await self.checkpointFromPause()
        }
    }

    /// paused → streamingModel (via preparing replay).
    public func resumeFromPause() async {
        guard case .paused = state else { return }
        phoneObservationReviewCache = PhoneObservationReviewCache()
        pauseTask?.cancel()
        pauseTask = nil
        // Time was intentionally allowed to pass. Treat the resumed step as
        // a fresh progress epoch so a prior unchanged observation cannot
        // terminate a legitimate post-wait verification route.
        noProgressEpisodeCount = 0
        loopGuard.advanceProgressEpoch()
        await transition(to: .preparing(AgentState.PreparingInfo(
            goal: messages.last(where: { $0.role == "user" })?.content ?? "",
            resumedFromCheckpoint: false
        )))
        await runModelTurn()
        await quiesceCancellingRun()
    }

    private func checkpointFromPause() async {
        guard case .paused = state else { return }
        do {
            try await writeCheckpoint()
            await transition(to: .checkpointed(AgentState.CheckpointRef(
                reason: FloeL10n.l("runtime.agent_runtime.the_paused_wait_timed_out_current")
            )))
        } catch {
            await transition(to: .failed(AgentState.AgentFailure(
                message: "Checkpoint write failed: \(error.localizedDescription)"
            )))
        }
    }

    /// Persists the current run. Legal from streamingModel, executingTool,
    /// waitingApproval, paused. streamingModel/executingTool downgrade to
    /// preparing on disk (replay boundary).
    public func checkpoint() async throws {
        try await writeCheckpoint()
        await transition(to: .checkpointed(AgentState.CheckpointRef(
            reason: FloeL10n.l("runtime.agent_runtime.task_checkpoint_saved_waiting_to_continue")
        )))
    }

    /// Writes a recovery point without changing the live state. Used by the
    /// app-level run coordinator while a stream remains active.
    public func persistRecoveryPoint() async throws {
        try await writeCheckpoint()
    }

    // MARK: - In-memory approval grant visibility (privacy clear adapter)

    /// Bounded snapshot of THIS run's current in-memory approval grants
    /// (reusable-authorization state; restored from checkpoint, appended on
    /// approval). The array can repeat one grant UUID across tool steps
    /// (a reused grant is appended again); callers combine snapshots across
    /// runs by ID. Checkpoint semantics are unchanged: the same array is
    /// persisted by the next checkpoint write.
    public func approvalGrantsSnapshot() -> [ApprovalGrant] {
        grants
    }

    /// Revokes EVERY occurrence of one grant id in this run (a reused grant
    /// may appear several times). Returns how many occurrences were removed.
    /// The next checkpoint persists the reduced array, so a revoked grant
    /// can never reappear through resume.
    @discardableResult
    public func revokeApprovalGrant(id: UUID) -> Int {
        let before = grants.count
        grants.removeAll { $0.id == id }
        return before - grants.count
    }

    /// checkpointed → preparing. Replays messages; dedups tool calls via
    /// idempotency keys.
    public func resume(from checkpoint: AgentCheckpoint) async throws {
        guard checkpoint.formatVersion <= AgentCheckpoint.currentFormatVersion else {
            throw FloeError.validationFailed("Unsupported checkpoint format v\(checkpoint.formatVersion)")
        }
        messages = checkpoint.messages
        ownedSystemContextID = checkpoint.ownedSystemContextID
        // Legacy checkpoints lack an explicit owner ID. Recognize only the
        // app-generated leading contract, never arbitrary system evidence.
        if ownedSystemContextID == nil, let first = messages.first, first.role == "system",
           first.content.hasPrefix("# Floe runtime contract\n")
            || first.content.hasPrefix("# Floe local runtime contract\n") {
            ownedSystemContextID = first.id
        }
        pendingToolCalls = checkpoint.pendingToolCalls
        pendingToolResults = checkpoint.pendingToolResults
        // The recovered activation resolves its own dispatch authority; a
        // pre-interruption entry cannot describe a runner in this process.
        dispatchAuthorityByCallID.removeAll(keepingCapacity: true)
        // A resumed run starts a fresh escalation lifecycle: any interruption
        // flag, gate or buffered decision from a pre-cancel wait must not
        // deny or authorize a legitimately re-asked approval.
        approvalWaitInterrupted = false
        approvalGate = .idle
        bufferedApprovalDecision = nil
        replayableToolHistory = checkpoint.replayedToolPairs ?? []
        // A resumed run keeps the cross-task continuation contract: a
        // successful history lookup committed before or during the
        // interruption still owes a visible follow-up, even though the
        // original flag is process memory.
        historyLookupSucceededInRun = replayableToolHistory.contains { pair in
            Self.isConversationHistoryTool(pair.call.toolName) && pair.result.status == .ok
        } || pendingToolResults.contains { result in
            guard result.status == .ok else { return false }
            return pendingToolCalls.contains {
                $0.id == result.callID && Self.isConversationHistoryTool($0.toolName)
            }
        }
        historyLookupAttemptedInRun = replayableToolHistory.contains { pair in
            Self.isConversationHistoryTool(pair.call.toolName)
        } || pendingToolResults.contains { result in
            pendingToolCalls.contains {
                $0.id == result.callID && Self.isConversationHistoryTool($0.toolName)
            }
        }
        activeProviderPendingCalls = []
        activeProviderPendingResults = []
        grants = checkpoint.approvals
        executedIdempotencyKeys = checkpoint.idempotencyKeys
        executionLedger = HarnessExecutionLedger(records: checkpoint.executionLedgerEntries ?? [])
        phoneObservationReviewCache = PhoneObservationReviewCache()
        toolLifecycleByCallID = Dictionary(
            uniqueKeysWithValues: (checkpoint.toolLifecycleEntries ?? []).map { ($0.callID, $0) }
        )
        if let envelope = checkpoint.providerDispatchEnvelope {
            guard envelope.providerID == configuration.provider.id,
                  envelope.modelID == configuration.model.id,
                  envelope.remoteModelID == configuration.model.remoteModelID,
                  envelope.conversationMode == configuration.conversationMode.rawValue else {
                throw FloeError.validationFailed(
                    "Checkpoint provider dispatch identity does not match the resumed run configuration"
                )
            }
        }
        // The durable checkpoint intentionally omits credential arguments
        // for these calls. Carry the non-replay marker so neither automatic
        // resume nor a restored approval can dispatch redacted bytes.
        sensitivePendingCallIDs = Set(checkpoint.sensitiveToolCallIDs ?? [])
        latestProviderDispatchRequest = checkpoint.providerDispatchRequest
        if let snapshot = checkpoint.providerDispatchRequest {
            let restoredRequest = snapshot.request()
            guard restoredRequest.provider.id == configuration.provider.id,
                  restoredRequest.model.id == configuration.model.id else {
                throw FloeError.validationFailed(
                    "Checkpoint provider request does not match the resumed run configuration"
                )
            }
            // Desired activation is restored separately from the exact last
            // offer. The offer is the truthful `schemaLoaded` source; desired
            // names survive an eviction so the next ample window can carry
            // them without a second discovery round-trip. Older checkpoints
            // have no activation fields, so the last offer is the only
            // conservative activation seed available.
            let restoredOfferNames = restoredRequest.toolSchemas.map(\.name)
            lastDispatchedToolSchemas = DispatchedToolSchemaState(
                catalogNames: runtimeVisibleCatalogDescriptors().map(\.name)
                    + [ToolDiscovery.name, ToolDiscovery.listName, PlanSubmission.toolName],
                offeredNames: restoredOfferNames
            )
            let restoredPriority = checkpoint.discoveryPriority
                ?? restoredOfferNames.filter {
                    $0 != ToolDiscovery.name
                        && $0 != ToolDiscovery.listName
                        && $0 != PlanSubmission.toolName
                }
            discoveryPriority = restoredPriority
            discoveredToolNames = Set(checkpoint.discoveredToolNames ?? restoredPriority)
            latestProviderDispatchEnvelope = checkpoint.providerDispatchEnvelope
            restoredProviderDispatchEnvelope = checkpoint.providerDispatchEnvelope
            providerRetryRequest = restoredRequest
        } else {
            // v4 and older checkpoints persisted only a digest. Rebuilding
            // after an app update can legitimately change catalog ordering or
            // prompt compaction, so that digest cannot act as a replay lock.
            // The execution ledger/lifecycle still prevent settled tools from
            // being replayed; start a fresh provider boundary from that
            // committed state and upgrade the next checkpoint to v5.
            latestProviderDispatchEnvelope = nil
            restoredProviderDispatchEnvelope = nil
            providerRetryRequest = nil
            if let restoredPriority = checkpoint.discoveryPriority {
                discoveryPriority = restoredPriority
            }
            if let restoredNames = checkpoint.discoveredToolNames {
                discoveredToolNames = Set(restoredNames)
            }
        }
        // Older checkpoints may already contain a complete provider pair but
        // predate lifecycle metadata. Normalize those pairs before enforcing
        // the v3 provider/checkpoint invariants.
        let restoredResultIDs = Set(pendingToolResults.map(\.callID))
        for call in pendingToolCalls where restoredResultIDs.contains(call.id) {
            setToolLifecycle(call: call, phase: .resultCommitted)
        }
        // Recovery can park at an existing required question. Publish a live,
        // cancellable state before that await; no provider request is sent.
        let recoveryGoal = messages.last(where: { $0.role == "user" })?.content ?? ""
        await transition(to: .preparing(AgentState.PreparingInfo(
            goal: recoveryGoal, resumedFromCheckpoint: true)))
        await repairInterruptedToolPairs()
        if cancellationToken.isCancelled || Task.isCancelled {
            await quiesceCancellingRun()
            return
        }
        for call in pendingToolCalls {
            if let result = pendingToolResults.first(where: { $0.callID == call.id }) {
                activateReadTools(toolCall: call, result: result)
            }
        }
        resumedFromCheckpoint = true
        recoveryReplayBoundaryActive = true
        // A resumed activation is a fresh progress epoch: cycle history from
        // the interrupted activation must not stop the recovered route, which
        // may legitimately continue after external state changed meanwhile.
        noProgressEpisodeCount = 0
        loopGuard.advanceProgressEpoch()
        // A checkpoint is a committed tool-result boundary. Never carry a
        // cancelled provider stream's partial prose into the replay turn.
        streamText = ""
        responseReasoning = checkpoint.pendingAssistantReasoning ?? ""
        streamTextByteCount = 0
        providerPayloadBytes = 0
        latestContextCompaction = checkpoint.contextCompaction
        toolStepCount = checkpoint.parentIterationCount ?? 0
        await budgetLedger.restore(
            parent: checkpoint.parentIterationCount ?? 0,
            total: checkpoint.totalIterationCount ?? checkpoint.parentIterationCount ?? 0
        )
        let goal = messages.last(where: { $0.role == "user" })?.content ?? ""
        await transition(to: .preparing(AgentState.PreparingInfo(goal: goal, resumedFromCheckpoint: true)))
        await runModelTurn()
        await quiesceCancellingRun()
    }

    /// Provider protocols require every assistant tool call to be followed by
    /// one result. A force-quit or suspension can occur after a remote command
    /// was dispatched but before its result was committed. Pair that orphaned
    /// call with an explicit unknown-outcome result so recovery is valid and
    /// the model verifies remote state instead of blindly repeating a write.
    private func repairInterruptedToolPairs() async {
        var pairedIDs = Set(pendingToolResults.map(\.callID))
        for call in pendingToolCalls where !pairedIDs.contains(call.id) {
            let lifecycle = toolLifecycleByCallID[call.id]
            // Recover the frozen effect classification. When it is absent, only
            // trust the current descriptor while its authorization identity
            // still matches the one this dispatch ran under; an absent or
            // replaced capability fails conservatively as a possible mutation.
            let currentDescriptor = executor.descriptor(named: call.toolName)
            let identityUnchanged = lifecycle?.authorizationIdentity == nil
                || currentDescriptor?.authorizationIdentity == lifecycle?.authorizationIdentity
            let isSideEffecting: Bool
            if let frozen = lifecycle?.isSideEffecting {
                isSideEffecting = frozen
            } else if let currentDescriptor, identityUnchanged {
                isSideEffecting = currentDescriptor.isSideEffecting
            } else {
                isSideEffecting = true
            }
            let result: ToolResult
            var outcomeUnknown = false
            if sensitivePendingCallIDs.contains(call.id) {
                // The durable checkpoint intentionally does not contain the
                // device.act text input (or other credential arguments;
                // legacy phone.act persisted records carry the same rule)
                // this call was dispatched with. Replaying a redacted request
                // would change its meaning — typing "[redacted]" into the
                // authorized field — so the runtime fails it closed and
                // requires a rebuilt, re-authorized request. This covers both
                // an automatic resume and a call that was parked at a
                // pending approval when the interruption happened.
                let neverDispatched = lifecycle?.phase == .recorded
                    || lifecycle?.phase == .approved
                if neverDispatched {
                    result = ToolResult(
                        callID: call.id,
                        status: .failed,
                        outputSummary: "The pending operation carried credential arguments that were intentionally removed from the durable checkpoint. It was NOT replayed and did not start. Re-issue it only with fresh, explicit user authorization and a rebuilt request.",
                        outputDigest: ""
                    )
                } else {
                    result = ToolResult(
                        callID: call.id,
                        status: .failed,
                        outputSummary: "Execution was interrupted and its credential arguments were intentionally removed from the durable checkpoint, so the request was NOT replayed. Inspect current external state; if the read or action is still needed, rebuild the request with fresh, explicit user authorization.",
                        outputDigest: ""
                    )
                    outcomeUnknown = isSideEffecting
                }
                sensitivePendingCallIDs.remove(call.id)
                pendingToolResults.append(result)
                pairedIDs.insert(call.id)
                executionLedger.record(
                    call: call,
                    result: result,
                    isSideEffecting: isSideEffecting,
                    outcomeUnknown: outcomeUnknown,
                    outcomeUnknownReason: outcomeUnknown
                        ? .unattributed : .interruptedDispatch
                )
                setToolLifecycle(call: call, phase: .resultCommitted)
                // Recovery outcomes belong in the durable task timeline as
                // well as the provider pair: a finished run must not leave
                // its old tool card permanently pending.
                await emit(.toolResult(result))
                continue
            }
            if call.toolName == UserAskTool.name,
               let recovery = configuration.userQuestionRecovery,
               let restored = await recovery.recoverInterruptedQuestion(
                   runID: runID, conversationID: configuration.conversationID,
                   call: call) {
                // The persisted request/answer is authoritative. This never
                // invokes the tool again and never turns an answer into a grant.
                pendingToolResults.append(restored)
                pairedIDs.insert(call.id)
                executionLedger.record(call: call, result: restored,
                    isSideEffecting: false, outcomeUnknown: false,
                    outcomeUnknownReason: .interruptedDispatch)
                setToolLifecycle(call: call, phase: .resultCommitted)
                await emit(.toolResult(restored))
                continue
            }
            // Only a call that provably never crossed the executor boundary
            // may reuse an earlier completed route's evidence. A pending call
            // whose lifecycle says `dispatched` (or a legacy checkpoint with
            // no lifecycle metadata) may already have changed the real world,
            // even when the same route also completed on an earlier turn; it
            // must stay an honest unknown outcome instead of being disguised
            // as a skipped duplicate.
            let neverDispatched = lifecycle?.phase == .recorded
                || lifecycle?.phase == .approved
            var isSyntheticRecoveryResult = false
            if neverDispatched,
               let recovered = executionLedger.recoveredResult(
                   for: call,
                   isSideEffecting: isSideEffecting
               ) {
                // The restored model re-requested a route that already
                // completed before the interruption. Reuse that evidence and
                // keep the provider pair, but never record the synthetic
                // answer as a fresh dispatch.
                result = recovered
                isSyntheticRecoveryResult = true
            } else if neverDispatched {
                result = ToolResult(
                    callID: call.id,
                    status: .failed,
                    outputSummary: "The tool call was recorded but never dispatched. No external action started; re-plan from current state without treating this as a failed side effect.",
                    outputDigest: ""
                )
                isSyntheticRecoveryResult = true
            } else {
                let retryGuidance = isSideEffecting
                    ? "Inspect current external state before deciding whether any action should be retried; the real-world outcome is unknown."
                    : "This tool is read-only, so it may be retried only if fresh evidence is still needed."
                result = ToolResult(
                    callID: call.id,
                    status: .failed,
                    outputSummary: "Execution was interrupted after dispatch but before its result was committed. The real-world outcome is unknown. \(retryGuidance)",
                    outputDigest: ""
                )
                // A side-effecting dispatch whose result never committed is
                // an unknown-outcome mutation: keep it query-first and never
                // replay it automatically.
                outcomeUnknown = isSideEffecting
            }
            pendingToolResults.append(result)
            pairedIDs.insert(call.id)
            if !isSyntheticRecoveryResult {
                executionLedger.record(
                    call: call,
                    result: result,
                    isSideEffecting: isSideEffecting,
                    outcomeUnknown: outcomeUnknown,
                    outcomeUnknownReason: .interruptedDispatch
                )
            }
            setToolLifecycle(call: call, phase: .resultCommitted)
            // Recovery outcomes belong in the durable task timeline as well
            // as the provider pair. Otherwise a finished run leaves its old
            // tool card permanently pending and exports omit the refusal.
            await emit(.toolResult(result))
        }
        // Provider protocols require results in the same order as their
        // assistant tool calls. Older checkpoints may have persisted a
        // complete but out-of-order set; normalize it before the boundary
        // invariant is enforced.
        let resultByCallID = Dictionary(
            pendingToolResults.map { ($0.callID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        pendingToolResults = pendingToolCalls.compactMap { resultByCallID[$0.id] }
    }

    /// Human decision arriving for a `.waitingApproval` tool call.
    /// `callID` must be the id of the call the decision was requested for:
    /// the current `.waitingApproval` gate matches it exactly, and decisions
    /// targeting any other call (stale card, double tap after resolution)
    /// are rejected so they can never authorize a different tool.
    ///
    /// Returns true exactly when the decision was bound to the pending
    /// approval — resumed into the escalation, or buffered while its publish
    /// is in flight. The caller must keep the approval visible until true is
    /// returned: a false result means nothing was accepted. An accepted
    /// allow is durably recorded by the existing pre-dispatch checkpoint and
    /// grant persistence before any side effect runs; an accepted deny is
    /// audited into the run events.
    @discardableResult
    public func resolveApproval(_ decision: ApprovalDecision, for callID: String) async -> Bool {
        guard case .waitingApproval = state else { return false }
        return consumePendingApproval(decision, callID: callID)
    }

    /// The bound entry point validates the precise live request and consumes
    /// its gate in the same actor turn, with no suspension between them. A
    /// reused provider call ID can never make an old decision authorize a new
    /// generation or a different set of arguments/scope.
    @discardableResult
    public func resolveApproval(_ decision: ApprovalDecision,
                                matching expected: AgentState.WaitingApproval) async -> Bool {
        guard case .waitingApproval(let current) = state, current == expected else { return false }
        return consumePendingApproval(decision, callID: expected.toolCall.id)
    }

    private func consumePendingApproval(_ decision: ApprovalDecision, callID: String) -> Bool {
        switch approvalGate {
        case .waiting(let current):
            guard current == callID, let continuation = approvalContinuation else { return false }
            approvalContinuation = nil
            continuation.resume(returning: decision)
            return true
        case .publishing(let current):
            // The publish is still in flight (durable sink write); the
            // continuation is not installed yet. Buffer only a decision for
            // this exact escalation — the wait below consumes it instead of
            // parking. An earlier buffered decision stays authoritative.
            guard current == callID, bufferedApprovalDecision == nil else { return false }
            bufferedApprovalDecision = (callID, decision)
            return true
        case .idle:
            return false
        }
    }

    /// Re-evaluates an already visible approval after the user changes the
    /// task mode from the composer. An unchanged human/escalation result
    /// leaves the card in place; allow/deny/stopped resumes the suspended
    /// continuation exactly once. Safe during the publish phase: the gate
    /// buffers the new decision for the same call, and the post-await check
    /// verifies the run is still waiting on that exact call.
    public func approvalPolicyDidChange() async {
        guard case .waitingApproval(let waiting) = state,
              let descriptor = executor.descriptor(named: waiting.toolCall.toolName)
        else { return }
        let callID = waiting.toolCall.id
        let action = ProposedAction(
            toolCall: waiting.toolCall,
            riskLabels: Set(descriptor.riskLabels.map(\.rawValue)),
            userGoal: messages.last(where: { $0.role == "user" })?.content ?? "",
            recentContext: Self.approvalContext(from: messages),
            userRequests: Self.approvalUserRequests(from: messages),
            committedSteps: Self.approvalCommittedSteps(
                from: executionLedger.entries,
                redactingSecret: credentials.apiKey
            ),
            observationEvidence: phoneObservationReviewCache.evidence(
                for: waiting.toolCall, redactingSecret: credentials.apiKey
            ),
            hostAndPathScope: waiting.toolCall.scope,
            preapprovedPythonScriptSHA256: configuration.preapprovedPythonScriptSHA256,
            preapprovedPythonPackages: configuration.preapprovedPythonPackages,
            trustedContext: Self.trustedExecutionContext(
                call: waiting.toolCall,
                descriptor: descriptor,
                configuration: configuration
            )
        )
        let decision: ApprovalDecision
        do {
            decision = try await policy.decide(action)
        } catch {
            return
        }
        guard case .waitingApproval(let current) = state,
              current.toolCall.id == callID else { return }
        switch decision {
        case .allow, .deny, .stopped:
            if ["task.schedule", "browser.tab", "browser.click", "browser.clickPoint", "browser.type", "browser.scroll"].contains(waiting.toolCall.toolName) {
                policyResolvedScheduleApprovals.insert(waiting.generation)
                if !(await resolveApproval(decision, matching: waiting)) {
                    policyResolvedScheduleApprovals.remove(waiting.generation)
                }
            } else {
                await resolveApproval(decision, matching: waiting)
            }
        case .escalateToHuman:
            break
        }
    }

    /// Registers guidance for the active run without interrupting a model
    /// stream or in-flight tool. `expectedRunID` prevents a UI race from
    /// steering a newer run after the displayed run changed.
    public func steer(
        _ input: RuntimeSteerInput,
        expectedRunID: UUID
    ) -> RuntimeSteerAcceptance {
        guard expectedRunID == runID else {
            return .rejected(reason: "The active run changed before guidance was delivered")
        }
        let trimmed = input.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .rejected(reason: "Guidance must not be empty") }
        if acceptedSteerIDs.contains(input.id) { return .alreadyAccepted }
        switch state {
        case .preparing, .streamingModel, .executingTool, .waitingApproval, .compacting, .paused:
            var normalized = input
            normalized.content = trimmed
            pendingSteers.append(normalized)
            acceptedSteerIDs.insert(input.id)
            // Fresh user guidance is explicit progress. Previous unchanged
            // retry evidence must not block the newly steered route.
            noProgressEpisodeCount = 0
            loopGuard.advanceProgressEpoch()
            return .accepted
        case .idle, .cancelling, .checkpointed, .verifying, .completed, .failed:
            return .rejected(reason: "The target run is no longer accepting guidance")
        }
    }

    /// Atomically withdraw only guidance not yet copied into model context.
    /// A false result means consumption won the race; callers must not pretend
    /// that editing or cancelling can retract an already delivered message.
    public func withdrawSteer(id: UUID) -> Bool {
        guard let index = pendingSteers.firstIndex(where: { $0.id == id }) else { return false }
        pendingSteers.remove(at: index)
        acceptedSteerIDs.remove(id)
        return true
    }

    /// Registers ONE trusted native lifecycle notice for this exact live run.
    /// It becomes a `system` message at the next complete model/tool step
    /// boundary and keeps the run alive (it is real new evidence), but it is
    /// never a user turn and never starts a run. `expectedRunID` fences the
    /// request to this exact run; a duplicate id is `alreadyAccepted`.
    public func deliverLifecycleNotice(
        _ notice: RuntimeLifecycleNotice,
        expectedRunID: UUID
    ) -> RuntimeSteerAcceptance {
        guard expectedRunID == runID else {
            return .rejected(reason: "The active run changed before lifecycle context was delivered")
        }
        let trimmed = notice.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .rejected(reason: "Lifecycle context must not be empty")
        }
        guard trimmed.utf8.count <= Self.maximumLifecycleNoticeBytes else {
            return .rejected(reason: "Lifecycle context exceeded the bounded size")
        }
        if acceptedLifecycleNoticeIDs.contains(notice.id) { return .alreadyAccepted }
        guard !isFinalizingCompletion else {
            return .rejected(reason: "The run already reached its final completion boundary")
        }
        switch state {
        case .preparing, .streamingModel, .executingTool, .waitingApproval,
             .compacting, .paused, .verifying:
            var normalized = notice
            normalized.content = trimmed
            pendingLifecycleNotices.append(normalized)
            acceptedLifecycleNoticeIDs.insert(notice.id)
            // A settled required job is new evidence; it advances the same
            // progress epoch as explicit guidance so unchanged-retry loop
            // evidence cannot suppress the continuation.
            loopGuard.advanceProgressEpoch()
            return .accepted
        case .idle, .cancelling, .checkpointed, .completed, .failed:
            return .rejected(reason: "The target run is no longer accepting lifecycle context")
        }
    }

    /// Bounded size for one trusted lifecycle notice (closed metadata only).
    public static let maximumLifecycleNoticeBytes = 2_000

    // MARK: - Frozen catalog identity & temporary read-only policy

    /// The descriptors this run actually offers: plan-mode restriction,
    /// child-only removal, the model's auxiliary-vision pruning, the user's
    /// effective name ceiling, the on-device curated ceiling and — for a
    /// temporary chat run — the read-only policy projection. Computed from
    /// immutable run configuration only, so it doubles as the frozen catalog
    /// identity children discover and dispatch against.
    private func runtimeVisibleCatalogDescriptors() -> [ToolCatalog.Descriptor] {
        var descriptors: [ToolCatalog.Descriptor]
        if configuration.conversationMode == .plan {
            descriptors = PlanToolPolicy().allowedDescriptors(from: executor.allDescriptors)
        } else {
            descriptors = executor.allDescriptors
        }
        // Child-only sibling collaboration tools exist solely for delegated
        // children; the main run must never see them (discovery included).
        descriptors.removeAll { $0.executionBoundary == .childOnly }
        if configuration.model.capabilities.contains(.vision) {
            // A multimodal model receives the current image bytes directly.
            // Do not offer auxiliary inspection/OCR escape hatches that make
            // capable models avoid looking at the supplied image. Preflight
            // fallback evidence is prepared by the app before this boundary
            // when an on-device vision projector cannot load.
            descriptors.removeAll { $0.name == "image.inspect" }
        }
        if let allowed = configuration.allowedToolNames {
            // Alias-aware containment: a persisted task policy written
            // before the device-namespace rename (listing phone.observe/
            // phone.act/phone.screenshot) keeps admitting the canonical
            // device.* tools, and vice versa. The rule is the closed
            // 3-entry DeviceToolNames map — never a prefix match — so
            // unknown names behave exactly as before.
            descriptors.removeAll { !DeviceToolNames.ceilingAllows(allowed, name: $0.name) }
        }
        // On-device runs are bounded by the curated ceiling. Apply it to this
        // run's catalog before any discovery so hidden tools (shell, code
        // execution, Linux provisioning and environment lifecycle) can never
        // be reintroduced through a discovery guess, tools.list/search or
        // remembered state. Cloud runs keep their full catalog.
        if configuration.provider.kind == .local {
            descriptors.removeAll {
                !LocalModelToolPolicy.curatedCeilingNames.contains($0.name)
            }
        }
        if configuration.temporaryReadOnly {
            // Presentation projection only: the base descriptors (and their
            // authorization identities) stay untouched for execution.
            descriptors = descriptors.compactMap {
                TemporaryChatToolPolicy.readOnlyDescriptor($0)
            }
        }
        return descriptors
    }

    /// Live name identity of the run's real catalog.
    ///
    /// Child-only collaboration tools (`delegate.peers`, `delegate.message`)
    /// are part of the identity even though the main-run catalog never shows
    /// them: they are offered exclusively to delegated children, and the
    /// child dispatcher still enforces the boundary and the parent ceiling.
    ///
    /// This is re-derived on every dispatch. The App platform host publishes
    /// a SAME-generation availability mask whenever a layer becomes usable
    /// (task arm, screen scope, Accessibility/service state, selected roots),
    /// so a name can enter or leave the real catalog without a new run or
    /// runtime generation. Caching the first result made the frozen identity
    /// disagree with the per-turn provider offer: a tool the App really
    /// offered was refused as "not part of the task's offered catalog" before
    /// the host ever saw it. Delegated children still receive the snapshot
    /// carried by the parent context at delegation time, so a child can never
    /// widen beyond the parent's live catalog.
    /// `internal` so the focused same-generation availability regression can
    /// prove this identity follows the live catalog; it is never a public API.
    internal func runtimeVisibleCatalogNameSet() -> Set<String> {
        var names = Set(runtimeVisibleCatalogDescriptors().map(\.name))
        for descriptor in executor.allDescriptors
        where descriptor.executionBoundary == .childOnly {
            if let allowed = configuration.allowedToolNames,
               !DeviceToolNames.ceilingAllows(allowed, name: descriptor.name) { continue }
            if configuration.temporaryReadOnly,
               TemporaryChatToolPolicy.readOnlyDescriptor(descriptor) == nil { continue }
            names.insert(descriptor.name)
        }
        return names
    }

    /// Canonical, execution-time check of the temporary public-web policy for
    /// one exact call. Returns nil only when the policy explicitly allows
    /// this descriptor+arguments pair; every other case fails closed with the
    /// policy's own reason. `descriptor` is the ORIGINAL catalog descriptor
    /// (never a projected copy), so the decision is bound to the real
    /// authorization identity.
    private func temporaryReadOnlyDenial(
        descriptor: ToolCatalog.Descriptor,
        arguments: Data
    ) -> String? {
        guard configuration.temporaryReadOnly else { return nil }
        if let reason = TemporaryChatToolPolicy.denialReason(
            descriptor: descriptor,
            arguments: arguments
        ) {
            return reason
        }
        // Defense in depth: a callable name must still be inside the frozen
        // catalog identity of this run. A wrapper that rebuilt a context can
        // never smuggle a name the run never offered.
        guard runtimeVisibleCatalogNameSet().contains(descriptor.name) else {
            return "The '\(descriptor.name)' tool is not part of this temporary chat's offered capability set."
        }
        return nil
    }

    /// Action-aware effective classification for approval metadata inside a
    /// temporary run. Only called AFTER `temporaryReadOnlyDenial` accepted the
    /// exact descriptor+arguments pair as a safe read action: the policy's
    /// trusted projection then supplies the effective classification (for an
    /// enumerated mixed tool, the narrowed read action). A real write action
    /// is denied before this point, the base descriptor still owns the
    /// authorization identity/grant binding, and the registry descriptor is
    /// never replaced. Outside temporary runs this is the identity function.
    private func actionAwareApprovalDescriptor(
        for call: ToolCall,
        descriptor: ToolCatalog.Descriptor
    ) -> ToolCatalog.Descriptor {
        guard configuration.temporaryReadOnly else { return descriptor }
        guard TemporaryChatToolPolicy.denialReason(
            descriptor: descriptor,
            arguments: call.argumentsJSON
        ) == nil else {
            return descriptor
        }
        var effective = TemporaryChatToolPolicy.readOnlyDescriptor(descriptor) ?? descriptor
        // The policy verified THIS exact action as a read; approval metadata
        // must not keep imposing the base tool's write classification, or a
        // verified read (for example media.models action=list) would demand a
        // write-only approval. A real write action never reaches here — it was
        // denied above — and the BASE descriptor still owns the authorization
        // identity, grant binding and argument validation.
        effective.isSideEffecting = false
        effective.effect = .readOnly
        return effective
    }

    /// True when this call changes one environment's lifecycle and must
    /// serialize with active consumers of the same environment.
    static let environmentLifecycleToolNames: Set<String> = [        "environment.startLinux",
        "environment.stopLinux",
        "environment.softRestartLinux",
        "environment.hardRestartLinux",
        "environment.repairLinux",
    ]

    /// Runtime-issued stable identity of the client that owns a call: the
    /// main run or one delegated child. Execution layers scope session
    /// ownership and cancellation to this value.
    private func clientSessionID(for identity: ChildExecutionIdentity?) -> String {
        guard let identity else { return "run:\(runID.uuidString)" }
        return "child:\(identity.childID.uuidString)"
    }

    /// Runtime-internal correlation key for per-client bookkeeping
    /// (lifecycle, idempotency). Provider call ids and idempotency keys are
    /// only unique inside ONE provider conversation; the parent run and its
    /// children converse separately, so identical model-emitted identifiers
    /// must never share one lifecycle/idempotency slot. The main run keeps
    /// its raw provider id (provider history and checkpoints match it); a
    /// delegated child's entries are scoped by its trusted child identity.
    private func runtimeCallKey(
        _ callID: String,
        identity: ChildExecutionIdentity?
    ) -> String {
        guard let identity else { return callID }
        return "child:\(identity.childID.uuidString):\(callID)"
    }

    /// Acquires the canonical mutation lease for a MAIN-run mutating call.
    /// Child calls already hold their own lease in `executeChildCall`; the
    /// delegation envelope is excluded because its real mutations happen in
    /// the child and are leased per call there. Returns nil when the call is
    /// not a main-run workspace mutation.
    private func acquireMainRunMutationLease(
        call: ToolCall,
        descriptor: ToolCatalog.Descriptor,
        childExecution: ChildExecutionIdentity?
    ) async throws -> MutationLeaseToken? {
        guard childExecution == nil else { return nil }
        guard descriptor.effect == .mutating else { return nil }
        guard call.toolName != DelegateTool.name else { return nil }
        // Environment lifecycle is serialized by the environment coordinator
        // with active-consumer awareness, not by the workspace lock: holding a
        // workspace-wide lease across a VM restart would block unrelated work
        // for the operation's whole duration.
        guard !Self.environmentLifecycleToolNames.contains(call.toolName) else { return nil }
        let keys = MutationTargetResolver.resolve(
            for: call,
            descriptor: descriptor,
            workspaceRootURL: configuration.workspaceRootURL,
            serviceStorePaths: configuration.serviceStorePaths,
            stagedDocument: configuration.canvasStagedDocument
        ).keys
        guard !keys.isEmpty else { return nil }
        return try await mutationLeases.acquire(
            keys: keys,
            owner: "main:\(call.id)"
        )
    }

    /// Runs one main-run or child call under this runtime's environment
    /// coordination. Lifecycle operations take the exclusive, active-consumer
    /// aware ticket; ordinary calls register a short-lived consumer ticket so
    /// an unsafe lifecycle operation can see them. Never a lifetime lock.
    private func withEnvironmentCoordination<T>(
        environmentID: String?,
        call: ToolCall,
        childExecution: ChildExecutionIdentity?,
        cancellation: CancellationToken,
        _ body: () async throws -> T
    ) async throws -> T {
        guard let environmentID, !environmentID.isEmpty else {
            return try await body()
        }
        // The delegation envelope itself never touches the execution backend:
        // its real calls happen INSIDE the child, and every one of them
        // registers its own consumer/lifecycle ticket when it dispatches. A
        // consumer ticket for the envelope would instead be held for the
        // child's WHOLE lifetime — far longer than any single call — and the
        // child's own start/stop/restart/repair would then see its ancestor as
        // an active consumer and refuse a legitimate lifecycle operation as
        // "busy" until the bounded wait expired. Delegation is excluded from
        // consumer registration for the same reason it is excluded from the
        // workspace mutation lease (acquireMainRunMutationLease): the envelope
        // is not a client of the shared backend. Coordination itself stays
        // intact — every real main-run or child call still registers.
        if call.toolName == DelegateTool.name {
            return try await body()
        }
        let label = "\(call.toolName) [\(clientSessionID(for: childExecution))]"
        if Self.environmentLifecycleToolNames.contains(call.toolName) {
            let ticket = try await environmentCoordinator.acquireLifecycle(
                environmentID: environmentID,
                label: label,
                timeout: configuration.environmentLifecycleWait,
                cancellation: cancellation
            )
            do {
                let result = try await body()
                await environmentCoordinator.releaseLifecycle(ticket)
                return result
            } catch {
                await environmentCoordinator.releaseLifecycle(ticket)
                throw error
            }
        }
        // Consumer admission is coordinated: a late call must not dispatch
        // into an environment a lifecycle operation currently owns. Ordinary
        // consumers stay concurrent with each other.
        let ticket = try await environmentCoordinator.acquireConsumer(
            environmentID: environmentID,
            label: label,
            timeout: configuration.environmentLifecycleWait,
            cancellation: cancellation
        )
        do {
            let result = try await body()
            await environmentCoordinator.endConsumer(ticket)
            return result
        } catch {
            await environmentCoordinator.endConsumer(ticket)
            throw error
        }
    }

    // MARK: Core loop

    /// preparing → streamingModel; consumes the provider stream.
    private func runModelTurn() async {
        repeat {
            modelTurnContinuationRequested = false
            await runSingleModelTurn()
            if providerRetryRequested {
                let delay = providerRetryDelay
                providerRetryRequested = false
                if delay > 0, !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(delay))
                }
            }
        } while modelTurnContinuationRequested && !Self.isTerminalState(state)
    }

    /// Executes exactly one provider request. Tool handling can request a
    /// subsequent turn by setting `modelTurnContinuationRequested`; it must
    /// never call this method recursively.
    private func runSingleModelTurn() async {
        let hasFreshSteer = !pendingSteers.isEmpty
        if hasFreshSteer, !streamText.isEmpty {
            messages.append(ConversationMessage(role: "assistant", content: streamText, reasoningContent: responseReasoning))
            await sink?.agentRuntime(self, didCompleteAssistantStep: streamText)
        }
        await consumeSteersAtStepBoundary()
        if hasFreshSteer {
            // New user authority deliberately changes the next provider
            // boundary, so it supersedes an unfinished replay reservation.
            restoredProviderDispatchEnvelope = nil
            latestProviderDispatchEnvelope = nil
            latestProviderDispatchRequest = nil
            providerRetryRequest = nil
            recoveryReplayBoundaryActive = false
        }
        // Sink callbacks perform durable persistence and therefore suspend.
        // A user cancel/pause can win during that suspension; never revive a
        // parked or terminal run by starting a provider request afterwards.
        switch state {
        case .cancelling, .paused, .checkpointed, .completed, .failed:
            return
        default:
            break
        }
        if providerRetryRequest == nil, let liveSystemContext {
            do {
                let content = try await liveSystemContext()
                // Replace the owned leading envelope, never append a second
                // copy or reinterpret personalization as user/tool authority.
                if let index = messages.firstIndex(where: { $0.id == ownedSystemContextID && $0.role == "system" }) {
                    messages[index].content = content
                } else {
                    let message = ConversationMessage(role: "system", content: content)
                    ownedSystemContextID = message.id
                    messages.insert(message, at: 0)
                }
            } catch {
                await failRun(message: "Unable to refresh active personalization before model dispatch", recoverable: true)
                return
            }
            switch state {
            case .cancelling, .paused, .checkpointed, .completed, .failed: return
            default: break
            }
        }
        if providerRetryRequest == nil, let contextEngine {
            let latestUserID = messages.last(where: { $0.role == "user" })?.id
            let protection = ContextProtection(
                messageIDs: Set([latestUserID, ownedSystemContextID].compactMap { $0 })
            )
            let compressionPolicy = Self.contextCompressionPolicy(
                configuration: configuration,
                messages: messages
            )
            logger.debug(
                "contextBudgetConfigured run=\(runID.uuidString) mode=\(compressionPolicy.mode.rawValue) tier=\(compressionPolicy.tier.rawValue) window=\(compressionPolicy.budget.contextWindowTokens) availableInput=\(compressionPolicy.budget.availableInputTokens) reservedOutput=\(compressionPolicy.budget.reservedOutputTokens) toolSchemas=\(compressionPolicy.budget.toolSchemaTokens) images=\(compressionPolicy.budget.imageTokens) trigger=\(compressionPolicy.budget.triggerRatio) target=\(compressionPolicy.budget.targetRatio)"
            )
            let request = ContextRequest(
                messages: messages,
                budget: compressionPolicy.budget,
                protection: protection
            )
            let wasForcedCompaction = forceCompactionOnNextTurn
            if wasForcedCompaction || Double(ContextTokenEstimator().estimate(messages) + Self.replayEvidenceTokenEstimate(replayableToolHistory)) >= Double(compressionPolicy.budget.availableInputTokens) * compressionPolicy.budget.triggerRatio {
                await publishLiveness(phase: .compacting, message: "Compacting model context; original messages and tool evidence remain saved", isRecoverable: true)
            }
            do {
                let prepared: PreparedContext
                if forceCompactionOnNextTurn {
                    let compacted = try await contextEngine.compact(CompactionRequest(
                        context: request,
                        force: true
                    ))
                    prepared = PreparedContext(
                        messages: compacted.messages,
                        estimatedInputTokens: compacted.estimatedTokens,
                        compaction: compacted.record
                    )
                    forceCompactionOnNextTurn = false
                } else {
                    prepared = try await contextEngine.prepareContext(for: request)
                }
                if let compaction = prepared.compaction,
                   !compaction.sourceMessageIDs.isEmpty {
                    let summary = prepared.messages.first(where: {
                        $0.role == "system" && $0.content.contains("Historical summary:")
                    })?.content ?? ""
                    // Treat compaction as a transaction. The provider must
                    // never receive a rewritten history that failed durable
                    // persistence, otherwise resume can silently diverge.
                    if let intelligenceStore {
                        try await intelligenceStore.saveCompaction(
                            runID: runID,
                            record: compaction,
                            summary: summary
                        )
                    }
                    messages = prepared.messages
                    latestContextCompaction = compaction
                    logger.info(
                        "contextCompacted run=\(runID.uuidString) mode=\(compressionPolicy.mode.rawValue) tier=\(compressionPolicy.tier.rawValue) before=\(compaction.beforeEstimatedTokens) after=\(compaction.afterEstimatedTokens) sources=\(compaction.sourceMessageIDs.count) emergency=\(prepared.isEmergencyCompaction)"
                    )
                    await sink?.agentRuntime(self, didCompact: compaction)
                }
            } catch {
                logger.warning(
                    "contextCompactionFailed run=\(runID.uuidString) forced=\(wasForcedCompaction) error=\(error.localizedDescription)"
                )
                forceCompactionOnNextTurn = false
                if wasForcedCompaction {
                    await failRun(
                        message: "Context compaction failed: \(error.localizedDescription)",
                        recoverable: true
                    )
                    return
                }
            }
        }
        let streamInfo = AgentState.StreamingInfo(modelRemoteID: configuration.model.remoteModelID)
        await transition(to: .streamingModel(streamInfo))
        streamText = ""
        streamTextByteCount = 0

        let supportsTools = configuration.toolsEnabled
            && configuration.model.capabilities.contains(.tools)
            && !isFinalizingWithoutTools
        // The run's real catalog identity: plan/ceiling/curation/projection
        // applied once. This is FROZEN separately from the per-turn schema
        // subset; delegated children discover and dispatch against exactly
        // this set.
        var catalogDescriptors = runtimeVisibleCatalogDescriptors()
        // On-device runs keep their curated discovery behavior; the frozen
        // identity above already carries the curated ceiling.
        let isLocalProvider = configuration.provider.kind == .local
        // Presentation base for THIS run. Plan keeps its read-only
        // investigation set plus the two policy-approved main-run internal
        // tools; an ordinary cloud Agent run gets the base memory/workspace/
        // conversation/jobs/user.ask set so it does not need a discovery
        // round-trip for ordinary work. The catalog above is already the real
        // availability/ceiling projection, so this never invents a tool.
        let coreNames = ToolDiscovery.baseNames(
            mode: configuration.conversationMode,
            isLocalProvider: isLocalProvider
        )
        discoverableDescriptors = catalogDescriptors
        let userTask = messages.last(where: { $0.role == "user" })?.content ?? ""
        // Eviction notices only make sense for schemas the model actually saw
        // in a previous request. Using the exact last offer (not historical
        // activation) keeps a first-turn guess, the curated pinned union or a
        // name dropped by the ceiling from looking like a lost capability.
        let hadPriorDiscovery = !lastDispatchedToolSchemas.offeredOrder.isEmpty
        if discoveredToolNames.isEmpty {
            let initial = ToolDiscovery.matches(query: userTask, descriptors: catalogDescriptors)
            discoveredToolNames.formUnion(initial.map(\.name))
            discoveryPriority = initial.map(\.name)
        }
        // On-device runs: prune discovery/remembered state to the curated
        // ceiling and to the descriptors this run actually offers (covers
        // persisted and checkpoint-restored state), then union the stable
        // pinned base present in the run without any tools.list round-trip.
        if isLocalProvider {
            let offeredNames = Set(catalogDescriptors.map(\.name))
            discoveredToolNames = discoveredToolNames.filter { offeredNames.contains($0) }
            discoveryPriority = discoveryPriority.filter { offeredNames.contains($0) }
            discoveredToolNames.formUnion(
                catalogDescriptors.map(\.name).filter {
                    LocalModelToolPolicy.pinnedToolNames.contains($0)
                }
            )
        }
        // Admit the existing reader when evidence is available. Never widen
        // the catalog or force the model to make another request.
        let mayHaveCapture = pendingToolResults.contains { $0.captureInfo?.available == true }
            || pendingToolCalls.contains { $0.toolName == ToolResultPagingTool.name }
            || replayableToolHistory.contains { $0.result.captureInfo?.available == true }
        let readableRefs = mayHaveCapture && catalogDescriptors.contains(where: { $0.name == ToolResultPagingTool.name })
            ? await toolResultCaptures.readableReferences(conversationID: configuration.conversationID, runID: runID)
            : [:]
        let hasCapture = !readableRefs.isEmpty
        // Restore recently used groups without replaying a discovery call.
        let recentGroups = Set(executionLedger.entries.suffix(6).map { ToolDiscovery.group($0.toolName) })
        catalogDescriptors = catalogDescriptors.filter {
            (hasCapture && $0.name == ToolResultPagingTool.name)
                || coreNames.contains($0.name) || discoveredToolNames.contains($0.name) || recentGroups.contains(ToolDiscovery.group($0.name))
        }
        let statefulGroups: Set<String> = ["vnc", "executor", "terminal"]
        var pinned = Set(catalogDescriptors.filter { statefulGroups.contains(ToolDiscovery.group($0.name)) && recentGroups.contains(ToolDiscovery.group($0.name)) }.map(\.name))
        // Keep the stable local pinned schemas in the candidate set. There is
        // no fixed 23-tool/23-KB dispatch pre-filter any more: that cap could
        // silently drop an explicitly loaded large definition behind optional
        // core schemas even when the model window had ample room. Admission
        // below is ordered by explicit activation/pin and sized from the
        // ACTUAL request allowance.
        if isLocalProvider {
            pinned.formUnion(
                catalogDescriptors.map(\.name).filter {
                    LocalModelToolPolicy.pinnedToolNames.contains($0)
                }
            )
        }
        catalogDescriptors = ToolSchemaOfferPlanner.prioritized(
            catalogDescriptors,
            priority: hasCapture ? [ToolResultPagingTool.name] + discoveryPriority : discoveryPriority,
            pinned: pinned,
            coreNames: coreNames
        )
        catalogDescriptors.append(ToolDiscovery.descriptor)
        catalogDescriptors.append(ToolDiscovery.listDescriptor)
        persistDiscoveryIfChanged()
        // Complete-schema admission for THIS model window. The allowance is
        // the real leftover request budget after output reservation,
        // conversation, images, replayed evidence, currently pending results
        // and a bounded reserve for the next tool-result channel. There is
        // deliberately no arbitrary tool-count or 23-KB cap: an explicitly
        // requested large definition is offered whole when the window can
        // carry it and deferred honestly when it cannot.
        var schemaDeferredNames: [String] = []
        var schemaOversizedNames: [String] = []
        var evictedSchemaNames: [String] = []
        var schemaOfferBudget = 0
        var schemaOfferTokens = 0
        // A retry replays the exact committed request below; do not re-plan
        // its schemas from a possibly smaller current window. The retry's own
        // schema array remains the truthful offer recorded at dispatch.
        if supportsTools, !catalogDescriptors.isEmpty, providerRetryRequest == nil {
            let window = max(1, configuration.model.limits.contextTokens)
            let outputReserve = Self.contextOutputReservation(limits: configuration.model.limits)
            let resultEstimate = pendingToolResults.reduce(0) { partial, result in
                // Ordinary results are compacted before the request; a
                // discovery result carrying complete exact schemas is
                // preserved up to its own bounded cap, so charge its real
                // (still bounded) size. Otherwise the schema planner would
                // spend room the pending result later needs.
                let toolName = pendingToolCalls.first {
                    $0.id == result.callID
                }?.toolName
                let estimateBytes: Int
                if let toolName, ToolResultProjection.isPagingPage(toolName: toolName) {
                    estimateBytes = min(
                        result.outputSummary.utf8.count,
                        result.maximumSummaryCharacters
                    )
                } else if toolName == ToolDiscovery.name {
                    estimateBytes = min(
                        result.outputSummary.utf8.count,
                        ToolDiscovery.maximumDiscoveryResultBytes
                    )
                } else {
                    estimateBytes = min(result.outputSummary.utf8.count, 2_048)
                }
                return partial + max(1, (estimateBytes + 2) / 3)
            }
            // Reserve room for the system envelope assembled after admission
            // (ledger, reminders, guidance, discovery index, deferral notes).
            // Without this, a measured schema budget could spend space that
            // those real messages later need.
            let systemEnvelopeReserve = min(4_096, max(512, window / 32))
            // Replayed pairs are already bounded at settlement. Charge the
            // whole bounded history rather than the older per-pair excerpt
            // estimate: admission must not spend room that the actual replayed
            // wire history later needs.
            let replayEstimate = min(
                replayableToolHistory.reduce(0) { partial, pair in
                    partial + pair.call.argumentsJSON.count
                        + pair.result.outputSummary.utf8.count + 64
                },
                ToolReplayPlanner.defaultMaxResultBytes
            ) / 3
            let messageEstimate = ContextTokenEstimator().estimate(messages)
                + replayEstimate
                + resultEstimate
                + systemEnvelopeReserve
            var imageEstimate = messages.reduce(0) { $0 + $1.images.count * 1_024 }
            if configuration.model.capabilities.contains(.vision) {
                imageEstimate += pendingToolResults.reduce(0) { $0 + $1.artifacts.count } * 1_024
            }
            // Leave a realistic share of the window for the pending result
            // channel instead of spending nearly all of it on schemas.
            let toolResultReserve = min(window / 3, max(1_024, window / 4))
            let discoveryCost = catalogDescriptors
                .first(where: { $0.name == ToolDiscovery.name })
                .map(ToolSchemaOfferPlanner.tokenCost) ?? 0
            let planSubmissionCost = configuration.conversationMode == .plan
                ? ToolSchemaOfferPlanner.tokenCost(
                    name: PlanSubmission.toolName,
                    description: PlanSubmission.toolDescription,
                    parametersJSON: PlanSubmission.parametersJSON
                )
                : 0
            let ordinarySchemaBudget = ToolSchemaOfferPlanner.availableTokenBudget(
                contextWindowTokens: window,
                reservedOutputTokens: outputReserve,
                messageTokens: messageEstimate,
                imageTokens: imageEstimate,
                replayTokens: 0,
                toolResultReserveTokens: toolResultReserve
            )
            let fullSchemaBudget = ToolSchemaOfferPlanner.availableTokenBudget(
                contextWindowTokens: window,
                reservedOutputTokens: outputReserve,
                messageTokens: messageEstimate,
                imageTokens: imageEstimate,
                replayTokens: 0,
                toolResultReserveTokens: toolResultReserve,
                minimumDiscoveryTokens: discoveryCost
            )
            // On-device adapters render a much smaller native prompt; the
            // shared runtime's documented local schema allowance is ~2 000
            // tokens (the same value `contextCompressionPolicy` already
            // reserves for local tool schemas). Keep admission inside that
            // real local budget instead of re-deriving a window slice from a
            // message estimate that the local prompt template does not use.
            let schemaBudget: Int
            if isLocalProvider {
                // Honor a tighter configured window, but keep a minimal
                // discovery floor so a small local prompt estimate does not
                // make tool use impossible. The ceiling remains the local
                // adapter's documented ~2 000-token schema allowance, never
                // a tool count.
                let localBudget = min(2_000, max(512, fullSchemaBudget))
                schemaBudget = max(0, localBudget - planSubmissionCost)
            } else {
                schemaBudget = max(0, fullSchemaBudget - planSubmissionCost)
                if fullSchemaBudget > ordinarySchemaBudget {
                    logger.debug(
                        "toolSchemaDiscoveryReserveBorrowed run=\(runID.uuidString) window=\(window) ordinary=\(ordinarySchemaBudget) full=\(fullSchemaBudget)"
                    )
                }
            }
            let offeredPlan = ToolSchemaOfferPlanner.plan(
                descriptors: catalogDescriptors,
                tokenBudget: schemaBudget,
                alwaysKeep: [ToolDiscovery.name, ToolDiscovery.listName],
                discoveryName: ToolDiscovery.name
            )
            let hasUsableDiscovery = offeredPlan.offered.contains {
                $0.name == ToolDiscovery.name
            }
            guard hasUsableDiscovery else {
                await failRun(
                    message: FloeL10n.isChinese
                        ? "当前对话没有足够空间使用工具。请精简对话或选择上下文更大的模型。"
                        : "There is not enough context space to use tools. Shorten the conversation or choose a model with a larger context window.",
                    recoverable: true
                )
                return
            }
            catalogDescriptors = offeredPlan.offered
            schemaDeferredNames = offeredPlan.deferred
            schemaOversizedNames = offeredPlan.oversized
            schemaOfferBudget = schemaBudget + planSubmissionCost
            schemaOfferTokens = offeredPlan.estimatedTokens + planSubmissionCost
            if hadPriorDiscovery {
                evictedSchemaNames = ToolSchemaOfferPlanner.evicted(
                    previous: lastDispatchedToolSchemas.offeredOrder,
                    current: offeredPlan.offered.map(\.name),
                    eligible: Set(discoverableDescriptors.map(\.name))
                )
            }
        }
        // Prerequisite wording belongs to the current user turn. Do not let a
        // historical SSH-before-VNC request constrain a later, unrelated turn.
        let statefulRouteGoal = messages.last(where: { $0.role == "user" })?.content ?? ""
        // Keep installed capabilities discoverable. Preconditions are checked
        // at execution time, not by silently removing tools from the schema.
        let prerequisiteNotes = catalogDescriptors.compactMap { descriptor -> String? in
            guard let reason = executionLedger.statefulToolDenialReason(
                for: descriptor.name, userGoal: statefulRouteGoal
            ) else { return nil }
            return "\(CompatToolNames.wireName(descriptor.name, for: configuration.provider)): \(reason)"
        }
        var legacyMessages = messages.map { (role: $0.role, content: $0.content) }
        var contentMessages = messages.map { message in
            var parts: [ProviderContentPart] = [.text(message.content)]
            if configuration.model.capabilities.contains(.vision) {
                parts += message.images.map {
                    .imageData(mimeType: $0.mimeType, base64: $0.base64)
                }
            }
            return ProviderMessage(role: message.role, content: parts, reasoningContent: message.reasoningContent)
        }
        // Refresh on every dispatch, including long-running and resumed tasks.
        // This is transient request context, never a durable historical fact.
        // Volatile content goes LAST in the system envelope so provider prefix
        // caches survive up to the live-state marker (see Anthropic split).
        let now = Date()
        let zone = TimeZone.current
        let temporalContext = "Current runtime time: \(ISO8601DateFormatter().string(from: now)); timeZone=\(zone.identifier); utcOffsetSeconds=\(zone.secondsFromGMT(for: now)); locale=\(Locale.current.identifier). This timestamp supersedes older time context."
        if configuration.maxToolSteps >= 100_000, let index = legacyMessages.firstIndex(where: { $0.role == "system" }) {
            let continuity = "This run has no fixed tool-call budget. Older budget-exhausted messages describe historical runs and do not require stopping now. Continue authorized unfinished work while useful progress is possible; respect cancellation, permissions, per-call limits, and no-progress errors. Briefly explain meaningful findings and next steps in user-visible commentary during longer work."
            legacyMessages[index].content += "\n\n" + continuity
            contentMessages[index].content.append(.text(continuity))
        }
        if supportsTools, !prerequisiteNotes.isEmpty {
            let shown = prerequisiteNotes.prefix(32)
            let overflow = prerequisiteNotes.count > shown.count
                ? "\n(+\(prerequisiteNotes.count - shown.count) more with prerequisites)"
                : ""
            let note = "Installed tools remain callable; satisfy these execution prerequisites first:\n"
                + shown.joined(separator: "\n") + overflow
            if let index = legacyMessages.firstIndex(where: { $0.role == "system" }) {
                legacyMessages[index].content += "\n\n" + note
                contentMessages[index].content.append(.text(note))
            }
        }
        // Make schema-budget eviction visible. Silently dropping a schema makes
        // models believe the capability vanished and re-enumerate the catalog.
        if supportsTools, !evictedSchemaNames.isEmpty {
            let shown = evictedSchemaNames.prefix(32).map {
                CompatToolNames.wireName($0, for: configuration.provider)
            }
            let overflow = evictedSchemaNames.count > shown.count
                ? " (+\(evictedSchemaNames.count - shown.count) more)" : ""
            let note = "Schema budget unloaded these previously offered tools for this request only: "
                + shown.joined(separator: ", ") + overflow
                + ". They remain installed and callable, and results already obtained stay valid. Request one schema by exact name with "
                + CompatToolNames.wireName(ToolDiscovery.name, for: configuration.provider)
                + " when the real window permits; do not re-enumerate the catalog with "
                + CompatToolNames.wireName(ToolDiscovery.listName, for: configuration.provider) + "."
            if let index = legacyMessages.firstIndex(where: { $0.role == "system" }) {
                legacyMessages[index].content += "\n\n" + note
                contentMessages[index].content.append(.text(note))
            } else {
                legacyMessages.insert((role: "system", content: note), at: 0)
                contentMessages.insert(ProviderMessage(role: "system", content: [.text(note)]), at: 0)
            }
        }
        // Deferred definitions are a presentation budget, never a permission
        // loss. State the reason explicitly so the model neither assumes the
        // capability is missing nor resends the same broad discovery query.
        if supportsTools, !schemaDeferredNames.isEmpty || !schemaOversizedNames.isEmpty {
            let wireProvider = configuration.provider
            let display: (String) -> String = {
                CompatToolNames.wireName($0, for: wireProvider)
            }
            var note = "Complete tool definitions are admitted only as the real model request window permits."
            if !schemaDeferredNames.isEmpty {
                let shown = schemaDeferredNames.prefix(24).map(display)
                note += " Deferred for this request: " + shown.joined(separator: ", ")
                    + (schemaDeferredNames.count > shown.count
                        ? " (+\(schemaDeferredNames.count - shown.count) more)" : "")
                    + ". They remain installed and callable."
            }
            if !schemaOversizedNames.isEmpty {
                let shown = schemaOversizedNames.prefix(12).map(display)
                note += " Too large for this window's schema allowance on their own (not sliced): "
                    + shown.joined(separator: ", ")
                    + (schemaOversizedNames.count > shown.count
                        ? " (+\(schemaOversizedNames.count - shown.count) more)" : "")
                    + "."
            }
            if let index = legacyMessages.firstIndex(where: { $0.role == "system" }) {
                legacyMessages[index].content += "\n\n" + note
                contentMessages[index].content.append(.text(note))
            } else {
                legacyMessages.insert((role: "system", content: note), at: 0)
                contentMessages.insert(ProviderMessage(role: "system", content: [.text(note)]), at: 0)
            }
        }
        // Local adapters build their own admitted tool metadata. Keep runtime
        // state and receipts, without appending a second full cloud directory.
        if supportsTools, configuration.provider.kind != .local, let index = legacyMessages.firstIndex(where: { $0.role == "system" }) {
            let discovery = ToolDiscovery.index(
                discoverableDescriptors,
                wireSafeNames: CompatToolNames.usesWireSafeNames(configuration.provider)
            )
            legacyMessages[index].content += "\n\n" + discovery
            contentMessages[index].content.append(.text(discovery))
        }
        // Everything below the marker changes per turn; everything above it is
        // stable within the run and eligible for provider prefix caching.
        if let index = legacyMessages.firstIndex(where: { $0.role == "system" }) {
            legacyMessages[index].content += "\n\n" + Self.liveStateMarker
            contentMessages[index].content.append(.text(Self.liveStateMarker))
        }
        // Hermes-style budget pressure is ephemeral: it guides this provider
        // request but never pollutes durable conversation history.
        let iterationSnapshot = await budgetLedger.snapshot()
        let remainingIterations = max(0, configuration.maxToolSteps - iterationSnapshot.parent)
        let usesFiniteIterationBudget = configuration.maxToolSteps < 100_000
        let pressure: String? = if usesFiniteIterationBudget && !isFinalizingWithoutTools && remainingIterations <= 3 {
            "Harness control: only \(remainingIterations) tool iterations remain. Return the final answer now and do not call another tool unless it is strictly required to avoid an incorrect answer."
        } else if usesFiniteIterationBudget && !isFinalizingWithoutTools && remainingIterations <= 10 {
            "Harness control: \(remainingIterations) tool iterations remain. Start wrapping up, consolidate evidence, and prepare a final answer."
        } else {
            nil
        }
        if let pressure {
            legacyMessages.append((role: "system", content: pressure))
            contentMessages.append(ProviderMessage(role: "system", content: [.text(pressure)]))
        }
        if let ledger = executionLedger.promptBlock() {
            // Keep one leading system envelope. Some OpenAI-compatible
            // providers become less reliable when a second system message is
            // inserted after the user turn.
            if let index = legacyMessages.firstIndex(where: { $0.role == "system" }) {
                legacyMessages[index].content += "\n\n\(ledger)"
                contentMessages[index].content.append(.text("\n\n\(ledger)"))
            } else {
                legacyMessages.insert((role: "system", content: ledger), at: 0)
                contentMessages.insert(
                    ProviderMessage(role: "system", content: [.text(ledger)]),
                    at: 0
                )
            }
        }
        // Harness reminders (plan freshness, …) are per-dispatch directives:
        // they land in the volatile tail, never in durable history.
        // Copy-evaluate-writeback: a mutating async call cannot run directly
        // on the actor-isolated property.
        var reminderCenterCopy = reminderCenter
        let reminders = await reminderCenterCopy.evaluate(toolCallCount: executionLedger.entries.count)
        reminderCenter = reminderCenterCopy
        if !reminders.isEmpty, let index = legacyMessages.firstIndex(where: { $0.role == "system" }) {
            let block = reminders.joined(separator: "\n\n")
            legacyMessages[index].content += "\n\n" + block
            contentMessages[index].content.append(.text(block))
        }
        if let index = legacyMessages.firstIndex(where: { $0.role == "system" }) {
            legacyMessages[index].content += "\n\n" + temporalContext
            contentMessages[index].content.append(.text(temporalContext))
        } else {
            legacyMessages.insert((role: "system", content: temporalContext), at: 0)
            contentMessages.insert(ProviderMessage(role: "system", content: [.text(temporalContext)]), at: 0)
        }
        if configuration.model.capabilities.contains(.vision) {
            // Every supported artifact from this dispatch's tool results
            // reaches the provider exactly once: duplicates (same path+bytes)
            // are collapsed, and the shared ProviderImageEvidencePolicy is the
            // single authority for which types are attached.
            var seenEvidence: Set<String> = []
            let evidence = pendingToolResults.flatMap(\.artifacts)
                .compactMap { artifact -> ProviderContentPart? in
                    let key = "\(artifact.relativePath)|\(artifact.sha256.lowercased())"
                    guard seenEvidence.insert(key).inserted else { return nil }
                    return self.providerImageEvidenceForDispatch(artifact)
                }
            if !evidence.isEmpty {
                contentMessages.append(ProviderMessage(
                    role: "user",
                    content: [.text("Verified visual evidence for the immediately preceding tool results (browser, VNC, or generated images). Use the corresponding result's coordinates, revision and screenshot hash; no extra observation is needed while that evidence remains fresh.")] + evidence
                ))
            }
        }
        var toolSchemasForRequest: [ToolSchemaDescriptor] = []
        if supportsTools, providerRetryRequest == nil {
            let schemas = catalogDescriptors.map {
                ToolSchemaDescriptor(
                    name: $0.name,
                    description: Self.providerToolDescription($0),
                    parametersJSON: $0.parametersJSON
                )
            }
            // Stable cache-friendly wire order: stable base helpers first,
            // then the previous request's surviving order, then newly
            // admitted definitions appended. Admission itself never changes
            // permissions; this only orders complete definitions.
            let baseNames = coreNames
                .union([ToolDiscovery.name, ToolDiscovery.listName])
            var ordered = schemas.sorted { left, right in
                let leftBase = baseNames.contains(left.name)
                let rightBase = baseNames.contains(right.name)
                return leftBase == rightBase
                    ? left.name < right.name
                    : leftBase
            }
            if configuration.conversationMode == .plan {
                ordered.append(ToolSchemaDescriptor(
                    name: PlanSubmission.toolName,
                    description: PlanSubmission.toolDescription,
                    parametersJSON: PlanSubmission.parametersJSON
                ))
            }
            toolSchemasForRequest = ToolSchemaOfferPlanner.retainingOrder(
                ordered,
                after: lastDispatchedToolSchemas.offeredOrder,
                name: \.name
            )
        }
        // Complete exact-name discovery definitions travel intact: a fixed
        // 2-KB history compaction would slice the JSON Schema the model was
        // explicitly shown, and the next admission budget already accounts
        // for this pending result. The discovery renderer's own 96-KB cap
        // remains the hard bound.
        if providerRetryRequest == nil {
            logger.debug(
                "toolSchemaPlan run=\(runID.uuidString) provider=\(configuration.provider.kind.rawValue) offered=\(toolSchemasForRequest.count) deferred=\(schemaDeferredNames.count) oversized=\(schemaOversizedNames.count) budget=\(schemaOfferBudget) tokens=\(schemaOfferTokens) canonicalDigest=\(Self.toolSchemaOfferDigest(toolSchemasForRequest)) names=\(Self.boundedToolList(toolSchemasForRequest.map { CompatToolNames.wireName($0.name, for: configuration.provider) })) deferredNames=\(Self.boundedToolList(schemaDeferredNames.map { CompatToolNames.wireName($0, for: configuration.provider) })) oversizedNames=\(Self.boundedToolList(schemaOversizedNames.map { CompatToolNames.wireName($0, for: configuration.provider) }))"
            )
        }
        // A retained receipt is not permission to page it. Decide after the
        // capability ceiling, model budget and tool-free finalization.
        let readerOffered = toolSchemasForRequest.contains { $0.name == ToolResultPagingTool.name }
        // Replay every settled pair from earlier turns as provider history.
        // The pending batch keeps its existing follow-up semantics, so pairs
        // awaiting this dispatch are excluded here to avoid double evidence.
        let replayedToolPairs = Self.replayedToolPairsForDispatch(
            history: replayableToolHistory,
            pendingCalls: pendingToolCalls, readerOffered: readerOffered, runID: runID, readableRefs: readableRefs
        )
        let providerInvariantViolations = HarnessInvariantRegistry.validateProviderBoundary(
            calls: pendingToolCalls,
            results: pendingToolResults,
            lifecycleByCallID: toolLifecycleByCallID,
            replayedPairs: replayedToolPairs
        )
        guard providerInvariantViolations.isEmpty else {
            await failRun(
                message: "Harness invariant failed before model dispatch: \(HarnessInvariantRegistry.summary(providerInvariantViolations))",
                recoverable: true
            )
            return
        }
        let freshRequest = ProviderStreamRequest(
            provider: configuration.provider,
            model: configuration.model,
            messages: legacyMessages,
            contentMessages: contentMessages,
            // The pending results cross the provider boundary in exactly one
            // bounded form. Compacting here — before the dispatch envelope,
            // the retry request, the checkpoint snapshot and the resumed
            // rebuild — keeps all four byte-identical (the envelope digests
            // reasoning content) and removes the unbounded post-tool payload
            // peak for cloud bodies and on-device prefill alike. The marker
            // keeps the original byte count and digest so the model can
            // re-observe a truncated output with an explicit tool call.
            toolResults: pendingToolResults.map { result in
                let visible = Self.modelVisibleToolResult(result)
                let toolName = pendingToolCalls.first(where: { $0.id == result.callID })?.toolName ?? ""
                if ToolResultProjection.isPagingPage(toolName: toolName) {
                    // A paging page is already the model-requested window; a
                    // second summary would make its nextOffset header lie.
                    return (callID: result.callID, output: visible)
                }
                if toolName == ToolDiscovery.name,
                   visible.utf8.count <= ToolDiscovery.maximumDiscoveryResultBytes {
                    // Exact-name discovery carries complete JSON Schemas.
                    // Preserve the bounded renderer output verbatim instead
                    // of cutting a definition the model explicitly asked for
                    // (and was told is complete). Larger output still falls
                    // back to the normal bounded summary below.
                    return (
                        callID: result.callID,
                        output: Self.summaryWithCaptureReference(
                            visible,
                            captureInfo: Self.currentReceipt(result, runID: runID, readableRefs: readableRefs), readerOffered: readerOffered
                        )
                    )
                }
                return (
                    callID: result.callID,
                    output: Self.summaryWithCaptureReference(
                        ToolReplayPlanner.compactResultSummary(visible),
                        captureInfo: Self.currentReceipt(result, runID: runID, readableRefs: readableRefs), readerOffered: readerOffered
                    )
                )
            },
            // Tool-call/result pairs are provider history, not permission to
            // issue another tool. A forced tool-free finalization must hide
            // schemas while still replaying the complete ordered pair.
            pendingToolCalls: pendingToolCalls,
            replayedToolPairs: replayedToolPairs,
            // A bounded excerpt satisfies thinking-mode providers' non-empty
            // reasoning requirement without checkpointing the whole trace.
            pendingAssistantReasoning: pendingToolCalls.isEmpty
                ? nil : ToolReplayPlanner.boundedReasoning(responseReasoning),
            toolSchemas: toolSchemasForRequest,
            // Compat-mode reverse name mapping must be total over the run's
            // capability ceiling — the same set tools.list enumerates —
            // because eviction notes legitimately invite calls to tools whose
            // schema was trimmed from this request. The discovery tools are
            // always callable, so they belong to that ceiling too.
            allToolNames: discoverableDescriptors.map(\.name)
                + [ToolDiscovery.name, ToolDiscovery.listName],
            reasoningPolicy: configuration.reasoningPolicy,
            ephemeralTransport: configuration.ephemeralTransport
        )
        // A retry must replay the exact safe dispatch boundary. In particular,
        // do not rebuild a compacted prompt or regenerate a tool request after
        // the provider has already crossed the network boundary.
        let request = providerRetryRequest ?? freshRequest
        let dispatchEnvelope = Self.dispatchEnvelope(
            request: request,
            conversationMode: configuration.conversationMode
        )
        if let restored = restoredProviderDispatchEnvelope,
           !Self.dispatchEnvelopesMatch(restored, dispatchEnvelope) {
            await failRun(
                message: "Recovered provider request does not match its durable dispatch checkpoint",
                recoverable: true
            )
            return
        }
        restoredProviderDispatchEnvelope = nil
        latestProviderDispatchEnvelope = dispatchEnvelope
        // The durable dispatch snapshot is recovery evidence, not the wire
        // body: the live request keeps the exact authorized argument bytes,
        // while this snapshot's copies scrub device.act text inputs (legacy
        // phone.act records included) and other credential arguments. The
        // envelope digests IDs only, so recovery identity stays byte-exact
        // and a resumed run relies on
        // `sensitiveToolCallIDs` to fail scrubbed calls closed.
        var persistedDispatchSnapshot = ProviderDispatchRequestSnapshot(request: request)
        persistedDispatchSnapshot.pendingToolCalls = persistedDispatchSnapshot
            .pendingToolCalls.map(ToolArgumentSanitizer.sanitizedForPersistence)
        if let pairs = persistedDispatchSnapshot.replayedToolPairs {
            persistedDispatchSnapshot.replayedToolPairs = pairs.map { pair in
                var copy = pair
                copy.call = ToolArgumentSanitizer.sanitizedForPersistence(pair.call)
                return copy
            }
        }
        latestProviderDispatchRequest = persistedDispatchSnapshot
        logger.info(
            "promptAssembly run=\(runID.uuidString) digest=\(Self.promptAssemblyDigest(messages: legacyMessages, descriptors: catalogDescriptors)) tools=\(request.toolSchemas.count) pendingCalls=\(request.pendingToolCalls.count) pendingResults=\(request.toolResults.count) mode=\(configuration.conversationMode.rawValue)"
        )
        // Redacted lifecycle record for the tool-evidence channel: counts and
        // sizes only, never tool output or arguments.
        let replayedEvidenceBytes = replayedToolPairs.reduce(0) { partial, pair in
            partial + pair.call.argumentsJSON.count + pair.result.outputSummary.count + 64
        }
        logger.info(
            "toolEvidenceReplayed run=\(runID.uuidString) pairs=\(replayedToolPairs.count) evidenceBytes=\(replayedEvidenceBytes) pendingCalls=\(pendingToolCalls.count) pendingResults=\(pendingToolResults.count) provider=\(configuration.provider.kind.rawValue)"
        )
        // The exact prompt/tool-result boundary must be recoverable before a
        // provider request is allowed onto the wire. This prevents a restart
        // from silently falling behind the context that the model received.
        if providerRetryRequest == nil {
            // A fresh dispatch boundary also re-arms the one silent reconnect
            // this run may spend (a recovery replay of an interrupted turn is
            // a new boundary with its own single allowance).
            silentReconnectUsed = false
            providerRetryRequest = request
        }
        if activeProviderPendingCalls.isEmpty, !pendingToolCalls.isEmpty {
            activeProviderPendingCalls = pendingToolCalls
            activeProviderPendingResults = pendingToolResults
        }
        do {
            try await writeCheckpoint()
        } catch {
            await failRun(
                message: "Unable to save the model-dispatch recovery checkpoint: \(error.localizedDescription)",
                recoverable: true
            )
            return
        }
        // Release the settled batch's backing storage before the continuation
        // turn. The checkpoint above already owns the durable recovery record;
        // holding the largest batch's buffers across prompt assembly (and, for
        // on-device providers, a full engine reload) extends the post-tool
        // memory peak without preserving any semantic state.
        pendingToolResults.removeAll(keepingCapacity: false)
        pendingToolCalls.removeAll(keepingCapacity: false)
        responseReasoning = ""

        // The compose/checkpoint sequence above suspends (sink callbacks,
        // durable writes). A cancel or pause that won during those suspensions
        // must never open a new provider request: the run is already parked or
        // terminal, and a provider stream that never yields would otherwise
        // keep this loop alive with no owner of its terminal transition.
        switch state {
        case .cancelling, .paused, .checkpointed, .completed, .failed:
            return
        default:
            break
        }

        providerPayloadBytes = 0
        modelRequestStartedAt = Date()
        firstModelActivityAt = nil
        providerAttemptNumber += 1
        activeParentUsageRequestID = HarnessRequestUsage.parentRequestID(
            runID: runID, requestUUID: UUID())
        lastReportedParentUsageRequestID = nil
        providerReceivedFirstEvent = false
        providerLastEventWasReasoning = false
        providerLastEventWasToolArguments = false
        providerToolProgressPublishedAt = nil
        // A new attempt owns its failure boundary: the previous attempt's
        // claim (and any watchdog ownership) is fully settled before this
        // point, so both flags reset here and nowhere else.
        providerFailureClaimed = false
        watchdogOwnsFailure = false
        providerAttemptStartedAt = modelRequestStartedAt ?? Date()
        providerLastProgressAt = providerAttemptStartedAt
        await publishProviderAttempt(
            status: .started,
            reason: "Provider request dispatched",
            error: nil
        )
        await publishLiveness(
            phase: .waitingForFirstEvent,
            message: configuration.provider.kind == .local
                ? "Waiting for the on-device model to finish preparing and generating"
                : "Waiting for the cloud model's first event",
            isRecoverable: true
        )
        var dispatchRequest = request
        let attempt = providerAttemptNumber
        // Truthful exposure for the run: the runtime request's complete schema
        // array is the prepared offer. An on-device adapter may report its
        // final selected subset through the callback (a late callback is
        // fenced by catalog names); absent a callback the request set stays
        // the conservative truth.
        let exposure = DispatchedToolSchemaState(
            catalogNames: discoverableDescriptors.map(\.name)
                + [ToolDiscovery.name, ToolDiscovery.listName, PlanSubmission.toolName],
            offeredNames: dispatchRequest.toolSchemas.map(\.name)
        )
        lastDispatchedToolSchemas = exposure
        dispatchRequest.onToolSchemasPrepared = { names in
            exposure.recordPrepared(names)
        }
        dispatchRequest.onToolArgumentsProgress = { [weak self] in
            await self?.handleToolArgumentsProgress(attempt: attempt)
        }
        logger.info(
            "toolSchemaOffer run=\(runID.uuidString) provider=\(configuration.provider.kind.rawValue) offered=\(dispatchRequest.toolSchemas.count) canonicalDigest=\(Self.toolSchemaOfferDigest(dispatchRequest.toolSchemas)) names=\(Self.boundedToolList(dispatchRequest.toolSchemas.map { CompatToolNames.wireName($0.name, for: configuration.provider) }))"
        )
        let stream = adapter.stream(request: dispatchRequest, credentials: credentials)
        // The idle watchdog arms only at the true dispatch edge: sink
        // publications above can suspend, and arming earlier would fold that
        // queue time into the first-event budget. The stream value itself is
        // inert until consumed, so arming immediately before the consumer
        // task starts is the exact boundary.
        let dispatchedAt = Date()
        modelRequestStartedAt = dispatchedAt
        providerLastProgressAt = dispatchedAt
        startProviderWatchdog(attempt: providerAttemptNumber)
        streamTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await event in stream {
                    await self.handleStreamEvent(event)
                    if await self.modelTurnContinuationRequested { return }
                    let currentState = await self.state
                    switch currentState {
                    case .streamingModel, .compacting:
                        continue
                    default:
                        // Tool flow (possibly with approval wait) takes over
                        // the loop inside handleStreamEvent.
                        return
                    }
                }
                // Stream ended without an explicit completion event.
                let finalState = await self.state
                if case .streamingModel = finalState,
                   !(await self.providerFailureClaimed),
                   !(await self.modelTurnContinuationRequested) {
                    if await self.malformedToolRepairRequested {
                        await self.continueAfterMalformedToolArguments()
                        return
                    }
                    let batch = await self.drainPendingToolBatch()
                    if !batch.isEmpty {
                        await self.executeToolBatch(batch)
                        // The batch's resumeStream requested the next turn.
                    } else {
                        let interrupted = AgentEvent.NormalizedError(
                            kind: .network,
                            providerMessage: "Cloud model stream ended before a completion event; no final reply was committed."
                        )
                        // The recovery decision owns the user-visible error:
                        // a scheduled reconnect stays quiet here (the attempt
                        // snapshot + liveness say "retrying"); only a terminal
                        // outcome emits exactly one error.
                        await self.handleProviderFailure(interrupted)
                    }
                }
            } catch is CancellationError {
                // cancel() owns the terminal transition.
            } catch {
                let normalized = Self.normalizedBoundaryError(error)
                let transportTimedOut = (error as? URLError)?.code == .timedOut
                await self.handleProviderFailure(normalized, timedOut: transportTimedOut)
            }
        }
        // Final boundary: creating the consumer task and this check are not
        // separated by any suspension, so a cancel that already owns the
        // terminal transition is caught here and its stream is torn down
        // instead of parking the loop on a stream nobody will finish.
        switch state {
        case .cancelling, .paused, .checkpointed, .completed, .failed:
            streamTask?.cancel()
            streamTask = nil
            return
        default:
            break
        }
        if let activeStreamTask = streamTask {
            await withTaskCancellationHandler {
                await activeStreamTask.value
            } onCancel: {
                // The stream consumer is unstructured so cancelling the
                // caller alone does not cancel its provider request.
                activeStreamTask.cancel()
            }
        }
        if watchdogOwnsFailure {
            // A late EOF can finish the consumer while the watchdog is saving
            // its recovery decision. Join that decision before this turn ends
            // so the retry boundary (or terminal state) is the watchdog's,
            // never a racing duplicate.
            await providerWatchdogTask?.value
        }
        if Task.isCancelled, case .streamingModel = state {
            await failRun(
                message: "The caller cancelled the provider request before the run was stopped; it can be recovered and retried.",
                recoverable: true
            )
        }
        providerWatchdogTask?.cancel()
        providerWatchdogTask = nil
    }

    /// Errors thrown before the first wire event are often request-building
    /// or local-inference failures, not network outages. Preserve that
    /// distinction so the UI and uploaded diagnostics identify the real
    /// failing layer instead of showing every launch as a retryable network
    /// pause.
    private static func normalizedBoundaryError(_ error: Error) -> AgentEvent.NormalizedError {
        if error is CancellationError {
            return .init(kind: .cancelled, providerMessage: "Cancelled")
        }
        if let urlError = error as? URLError {
            return .init(kind: .network, providerMessage: urlError.localizedDescription)
        }
        if let floeError = error as? FloeError {
            let kind: AgentEvent.NormalizedError.Kind = switch floeError {
            case .unauthorized: .auth
            case .syncUnavailable: .network
            case .cancelled: .cancelled
            case .invalidConfiguration, .validationFailed, .notFound,
                 .storageCorrupted, .internalError: .malformed
            }
            return .init(kind: kind, providerMessage: floeError.localizedDescription)
        }
        let nsError = error as NSError
        let message = "\(error.localizedDescription) [\(nsError.domain):\(nsError.code)]"
        return .init(kind: .malformed, providerMessage: String(message.prefix(500)))
    }

    static func providerImageEvidence(
        _ artifact: ToolArtifactReference
    ) -> ProviderContentPart? {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false
        ) else { return nil }
        let root = support.appendingPathComponent("FloeAgent", isDirectory: true)
        return providerImageEvidence(artifact, root: root)
    }

    /// Exact root selection for one dispatch. An injected actual owned root
    /// is authoritative; only a runtime that was never given one (the iOS
    /// call path) keeps the original Application Support behavior.
    static func providerImageEvidence(
        _ artifact: ToolArtifactReference,
        artifactRootURL: URL?
    ) -> ProviderContentPart? {
        guard let artifactRootURL else {
            return providerImageEvidence(artifact)
        }
        return providerImageEvidence(artifact, root: artifactRootURL)
    }

    /// The instance boundary used by provider assembly. Keeping this method
    /// on the actor makes the injected root the ONLY source consulted for
    /// Android runs; the static helper above never chooses a second root.
    func providerImageEvidenceForDispatch(
        _ artifact: ToolArtifactReference
    ) -> ProviderContentPart? {
        Self.providerImageEvidence(artifact, artifactRootURL: artifactRootURL)
    }

    /// Root-injected variant for tests; the same validation runs in
    /// production with the Application Support root.
    static func providerImageEvidence(
        _ artifact: ToolArtifactReference,
        root: URL
    ) -> ProviderContentPart? {
        // The shared policy is the single authority for provider-supported
        // image types (PNG/JPEG/WebP/GIF) and the inline byte budget.
        guard let canonicalMIME = ProviderImageEvidencePolicy.canonicalMIMEType(artifact.mimeType),
              artifact.byteCount > 0,
              artifact.byteCount <= ProviderImageEvidencePolicy.maximumImageBytes,
              (artifact.relativePath.hasPrefix("BrowserArtifacts/")
                || artifact.relativePath.hasPrefix("GeneratedImages/")
                || artifact.relativePath.hasPrefix("VNCArtifacts/")
                || artifact.relativePath.hasPrefix("RDPArtifacts/")),
              !artifact.relativePath.split(separator: "/").contains("..")
        else { return nil }
        let url = root.appendingPathComponent(artifact.relativePath)
        guard let data = try? Data(floeContentsOf: url, options: [.mappedIfSafe]),
              data.count == artifact.byteCount else { return nil }
        // The real bytes must belong to the declared family: a MIME spoof
        // (e.g. GIF bytes declared image/png) never reaches the provider.
        guard ProviderImageEvidencePolicy.sniffedMIME(data) == canonicalMIME else { return nil }
        let digest = FloeDigest.sha256Hex(data)
        guard digest == artifact.sha256.lowercased() else { return nil }
        return .imageData(mimeType: canonicalMIME, base64: data.base64EncodedString())
    }

    private func handleToolArgumentsProgress(attempt: Int) async {
        guard attempt == providerAttemptNumber, !providerRetryRequested,
              !providerFailureClaimed,
              case .streamingModel = state else { return }
        providerLastProgressAt = Date()
        providerLastEventWasReasoning = false
        providerLastEventWasToolArguments = true
        recordFirstModelActivity(at: providerLastProgressAt)
        if !providerReceivedFirstEvent {
            providerReceivedFirstEvent = true
            await publishProviderAttempt(status: .firstEvent, reason: "Model is preparing tool arguments", error: nil)
        }
        if providerToolProgressPublishedAt == nil
            || providerLastProgressAt.timeIntervalSince(providerToolProgressPublishedAt ?? .distantPast) >= 1 {
            providerToolProgressPublishedAt = providerLastProgressAt
            await publishLiveness(phase: .streaming, message: "Model is preparing tool arguments", isRecoverable: true)
        }
    }

    private func handleStreamEvent(_ rawEvent: AgentEvent) async {
        // Never mutate after leaving streamingModel or once a failure is
        // claimed (cancel race safety; the single recovery decision owns the
        // terminal transition and any retry boundary).
        guard case .streamingModel(var info) = state, !providerFailureClaimed else { return }

        let observedAt = Date()
        providerLastProgressAt = observedAt
        providerLastEventWasToolArguments = false
        providerLastEventWasReasoning = {
            if case .reasoningSummary = rawEvent { return true }
            return false
        }()
        if !providerReceivedFirstEvent {
            providerReceivedFirstEvent = true
            await publishProviderAttempt(
                status: .firstEvent,
                reason: "Provider delivered its first event",
                error: nil
            )
            await publishLiveness(
                phase: .streaming,
                message: "Cloud model stream is active",
                isRecoverable: true
            )
        }
        switch rawEvent {
        case .completed, .error:
            // The provider is finished. Persistence and recovery callbacks
            // may suspend longer than the idle budget, so the stream watchdog
            // must not own this boundary.
            stopProviderWatchdog()
        default:
            break
        }
        switch rawEvent {
        case .textDelta, .reasoningSummary, .toolRequest:
            recordFirstModelActivity(at: observedAt)
        default:
            break
        }
        let event: AgentEvent
        if case .usage(var report) = rawEvent {
            if let startedAt = modelRequestStartedAt {
                if report.totalDurationMs == nil {
                    report.totalDurationMs = max(0, Int(observedAt.timeIntervalSince(startedAt) * 1_000))
                }
                if let firstAt = firstModelActivityAt {
                    if report.timeToFirstTokenMs == nil {
                        report.timeToFirstTokenMs = max(0, Int(firstAt.timeIntervalSince(startedAt) * 1_000))
                    }
                    let generationSeconds = observedAt.timeIntervalSince(firstAt)
                    if report.tokensPerSecond == nil,
                       report.outputTokens > 0,
                       generationSeconds > 0.001 {
                        report.tokensPerSecond = Double(report.outputTokens) / generationSeconds
                    }
                }
            }
            event = .usage(report)
        } else {
            event = rawEvent
        }

        providerPayloadBytes += Self.payloadSize(of: event)
        // SSE fragmentation is provider-dependent: thousands of tiny deltas
        // must not shorten a valid task. Only bound one response's allocation;
        // every subsequent model dispatch starts a fresh byte allowance.
        guard providerPayloadBytes <= max(16 * 1_024 * 1_024, configuration.model.limits.clientOutputSafetyBytes) else {
            await failRun(
                message: "A single provider response exceeded the memory safety allowance; resume from the saved checkpoint",
                recoverable: true
            )
            return
        }

        // A provider completion is only terminal when no guidance is waiting.
        // Suppressing the terminal event here is essential: persistence must
        // not close the run before the steer is inserted.
        if case .completed(let completion) = event {
            if malformedToolRepairRequested {
                continueAfterMalformedToolArguments()
                return
            }
            if !pendingToolBatch.isEmpty {
                let batch = pendingToolBatch
                pendingToolBatch = []
                await publishProviderAttempt(
                    status: .completed,
                    reason: "Provider completed with a tool batch",
                    error: nil
                )
                await executeToolBatch(batch)
                // The batch's resumeStream already requested the next turn.
                return
            }
            await publishProviderAttempt(
                status: .completed,
                reason: "Provider completed the model turn",
                error: nil
            )
            clearCompletedProviderDispatch()
            // A completed turn that requested no tool is a new conversation
            // step, not the regenerated interrupted response; any later call
            // is new work even if its arguments match an earlier completion.
            recoveryReplayBoundaryActive = false
            await finishOrSteer(stopReason: forcedStopReason ?? completion.stopReason)
            return
        }

        // Verification output is private harness work. Buffer it in
        // `streamText`, but do not stream a bare "CONFIRM" (or an unfinished
        // correction) into the user-visible answer. A corrected answer is
        // emitted atomically at the verification boundary below.
        let shouldPublishEvent: Bool
        if case .error(let error) = event,
           [.network, .server, .rateLimited].contains(error.kind) {
            // Only the recovery decision knows whether this is terminal. A
            // retryable boundary error is never streamed as a user-visible
            // error: the attempt snapshot and liveness carry "retrying", and
            // `handleProviderFailure` emits exactly one error iff the run
            // actually stops.
            shouldPublishEvent = false
        } else if case .textDelta = event, didVerifyFinalAnswer, isFinalizingWithoutTools {
            shouldPublishEvent = false
        } else {
            shouldPublishEvent = true
        }
        // Sink publication suspends the actor; a failure or cancel that won
        // during those awaits must not be overwritten by this event.
        guard case .streamingModel = state, !providerFailureClaimed,
              !Task.isCancelled, !cancellationToken.isCancelled else { return }
        if case .usage(let report) = event,
           let requestID = activeParentUsageRequestID,
           lastReportedParentUsageRequestID != requestID {
            lastReportedParentUsageRequestID = requestID
            await sink?.agentRuntime(self, didRecordRequestUsage: HarnessRequestUsage(
                requestID: requestID,
                runID: runID,
                childRunID: nil,
                isWrapUp: false,
                providerID: configuration.provider.id,
                modelID: configuration.model.id,
                remoteModelID: configuration.model.remoteModelID,
                report: report,
                recordedAt: observedAt
            ))
            guard case .streamingModel = state, !providerFailureClaimed,
                  !Task.isCancelled, !cancellationToken.isCancelled else { return }
        }
        if shouldPublishEvent { await emit(event) }
        switch event {
        case .textDelta(let delta):
            let nextBytes = delta.text.utf8.count
            let limit = configuration.model.limits.clientOutputSafetyBytes
            guard nextBytes <= limit - streamTextByteCount else {
                if didVerifyFinalAnswer, isFinalizingWithoutTools {
                    // Same fail-safe as provider errors: the sealed answer
                    // stands; only the optional review output overflowed.
                    streamText = ""
                    await publishLiveness(
                        phase: .verifying,
                        message: "Final-answer verification skipped: review output exceeded the response limit",
                        isRecoverable: true
                    )
                    await finishOrSteer(stopReason: forcedStopReason ?? .endTurn)
                    return
                }
                await failRun(
                    message: "Provider output exceeded the configured response limit",
                    recoverable: false
                )
                return
            }
            streamText += delta.text
            streamTextByteCount += nextBytes
            info.textSoFar = streamText
            state = .streamingModel(info)

        case .reasoningSummary(let summary):
            responseReasoning += summary.text

        case .usage(let report):
            totalInputTokens = report.inputTokens
            totalOutputTokens = report.outputTokens
            await contextEngine?.observeUsage(UsageSnapshot(
                inputTokens: report.inputTokens,
                outputTokens: report.outputTokens,
                modelCalls: 1,
                cacheReadTokens: report.cacheReadTokens,
                cacheWriteTokens: report.cacheWriteTokens,
                reasoningTokens: report.reasoningTokens,
                totalDurationMs: report.totalDurationMs,
                timeToFirstTokenMs: report.timeToFirstTokenMs,
                tokensPerSecond: report.tokensPerSecond,
                costEstimate: report.costEstimate
            ))

        case .toolRequest(let call):
            // A malformed call invalidates the entire provider response. Do
            // not stage later calls from that same response for execution.
            if malformedToolRepairRequested { return }
            // A tool is executable only when the selected model is explicitly
            // configured for native structured calls. Text resembling a call
            // is handled by `.textDelta` and can never reach this branch.
            guard configuration.toolsEnabled,
                  configuration.model.capabilities.contains(.tools) else {
                await failRun(
                    message: "Provider emitted a structured tool call while native tools are disabled for this model",
                    recoverable: false
                )
                return
            }
            if isFinalizingWithoutTools {
                await finishOrSteer(stopReason: forcedStopReason ?? .budgetLimited)
                return
            }
            // Collect into the response batch; execution happens on the
            // provider's completion event so read-only calls can run in
            // parallel and writes act as barriers.
            do {
                var canonicalCall = call
                // Compatible wire spelling first (a provider/name transition
                // may leave dotted names underscored), then the closed rename
                // aliases and the bounded device namespace alias. A unique
                // sanitized match resolves to the exact catalog spelling;
                // ambiguous or unknown spellings pass through unchanged so
                // they cannot silently reach a different tool. Resolution is
                // name identity only: dispatch still re-checks the ceiling,
                // temporary/plan policy and approval.
                var ingressNames = discoverableDescriptors.map(\.name)
                ingressNames.append(ToolDiscovery.name)
                ingressNames.append(ToolDiscovery.listName)
                if configuration.conversationMode == .plan {
                    ingressNames.append(PlanSubmission.toolName)
                }
                let wireCanonical = ToolNameSpelling.canonical(
                    call.toolName,
                    among: ingressNames
                ) ?? call.toolName
                canonicalCall.toolName = DeviceToolNames.canonical(
                    ToolAliasTable.canonical(wireCanonical))
                // One narrow shape normalization at the canonical ingress,
                // BEFORE approval/checkpoint/persistence/provider replay: an
                // exact jobs.submit→exec.shell wrapper whose nested
                // `arguments` was emitted as a JSON object becomes the
                // schema's JSON string form. The schema string form is
                // byte-identical; every other tool/shape is untouched and
                // still refused by the tool's strict decoder. Approved and
                // dispatched payload identity therefore stays the same.
                let shapeNormalized = try SoftwarePackageRequest.normalizedJobSubmitCall(canonicalCall)
                let normalized = try await toolCallNormalizer?(shapeNormalized) ?? shapeNormalized
                pendingToolBatch.append(normalized.withIDContext(runID: runID))
            } catch {
                pendingToolBatch.removeAll(keepingCapacity: true)
                if malformedToolRepairRequested {
                    // One provider response may contain several invalid calls;
                    // reject the whole batch as one correction opportunity.
                } else if malformedToolRepairCount == 0 {
                    malformedToolRepairCount = 1
                    malformedToolRepairRequested = true
                    await publishLiveness(
                        phase: .resolvingTool,
                        message: "Rejected malformed tool arguments before dispatch; requesting one correction",
                        isRecoverable: true
                    )
                } else {
                    await failRun(
                        message: "Tool arguments remained invalid after one correction: \(error.localizedDescription)",
                        recoverable: false
                    )
                }
            }

        case .toolResult:
            break // Providers never emit tool results; runtime owns them.

        case .error(let error):
            // The final-answer self-review is a best-effort extra pass: the
            // conclusion is already sealed and delivered. A provider error
            // here (context overflow, output limit, transport) must never
            // fail a run whose answer is complete — finish with that answer.
            if didVerifyFinalAnswer, isFinalizingWithoutTools {
                streamText = ""
                await publishLiveness(
                    phase: .verifying,
                    message: "Final-answer verification skipped: \(error.providerMessage)",
                    isRecoverable: true
                )
                await finishOrSteer(stopReason: forcedStopReason ?? .endTurn)
                return
            }
            switch error.kind {
            case .contextOverflow:
                guard contextOverflowRecoveryCount == 0 else {
                    await failRun(
                        message: "Context still exceeds the model limit after compaction",
                        recoverable: true
                    )
                    return
                }
                contextOverflowRecoveryCount += 1
                // streamingModel → compacting → one retry.
                await transition(to: .compacting)
                await compactHistory(force: true)
                // Context compaction intentionally changes the request. It is
                // not a transport retry and therefore must not replay the
                // pre-compaction dispatch envelope.
                providerRetryRequest = nil
                latestProviderDispatchEnvelope = nil
                latestProviderDispatchRequest = nil
                restoredProviderDispatchEnvelope = nil
                modelTurnContinuationRequested = true
            case .cancelled:
                break // cancel() owns the transition.
            case .rateLimited, .server, .network:
                await handleProviderFailure(error)
            case .malformedToolArguments:
                await handleMalformedToolArguments(error)
            case .auth, .malformed:
                await failRun(message: error.providerMessage, recoverable: false)
            }

        case .completed:
            break // handled before generic event publication above
        }
    }

    /// Consumes every accepted steer in FIFO order immediately before a
    /// provider request. Each remains a distinct user message. Trusted
    /// lifecycle notices are consumed at the same boundary, in arrival order,
    /// as `system` messages — never as a human turn.
    private func consumeSteersAtStepBoundary() async {
        let notices = pendingLifecycleNotices
        pendingLifecycleNotices.removeAll(keepingCapacity: true)
        for notice in notices {
            messages.append(ConversationMessage(
                id: notice.id,
                role: "system",
                content: notice.content,
                createdAt: notice.createdAt
            ))
            await sink?.agentRuntime(self, didConsumeLifecycleNotice: notice)
        }
        guard !pendingSteers.isEmpty else { return }
        let inputs = pendingSteers
        pendingSteers.removeAll(keepingCapacity: true)
        for input in inputs {
            messages.append(ConversationMessage(
                id: input.id,
                role: "user",
                content: input.content,
                createdAt: input.createdAt,
                images: input.images
            ))
            await sink?.agentRuntime(self, didConsumeSteer: input)
        }
    }

    /// Seals a complete assistant step, injects pending guidance, and keeps
    /// the same run alive. With no guidance it publishes the ordinary
    /// completion and transitions terminally.
    private func finishOrSteer(stopReason: AgentEvent.StopReason) async {
        guard !pendingSteers.isEmpty || !pendingLifecycleNotices.isEmpty else {
            // No guidance is waiting: every path below may publish a REAL
            // terminal (or replace this turn with a bounded repair). Mark the
            // completion boundary so a lifecycle notice arriving inside it is
            // refused instead of being silently dropped after the run closed.
            isFinalizingCompletion = true
            if stopReason == .endTurn,
               streamText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !didVerifyFinalAnswer,
               !isFinalizingWithoutTools,
               // Weak on-device models are the observed source of turns that
               // end with neither visible text nor a tool call (for example
               // reasoning-only output after a search/read chain). Cloud runs
               // join that rule after any settled cross-task history lookup
               // in this run — success, empty result or failure all owe the
               // user a visible closure, while ordinary cloud empty turns
               // keep their existing completion semantics.
               configuration.provider.kind == .local || historyLookupAttemptedInRun {
                // The search→read→answer chain (and every other route) only
                // closes when something visible reached the user. One bounded
                // continuation converts a silent empty turn into the final
                // answer; a repeated empty turn ends recoverably with the
                // saved state intact.
                if noVisibleAnswerContinuationCount == 0 {
                    await beginNoVisibleAnswerContinuation()
                } else {
                    await failRun(
                        message: "The model returned no visible answer or tool call after one continuation. The run state is saved; resume or retry the task.",
                        recoverable: true
                    )
                }
                return
            }
            if shouldRepairDeferredActionPromise(stopReason: stopReason) {
                await beginDeferredActionRepair()
                return
            }
            if let directive = actionClaimDirective(stopReason: stopReason) {
                switch directive {
                case .requestCorrection:
                    await beginActionClaimRepair()
                    return
                case .failRun:
                    await failRun(
                        message: "The model reported an action as completed without a successful tool result after one corrective attempt. The run state is saved; resume or retry the task.",
                        recoverable: true
                    )
                    return
                case .allow:
                    break
                }
            }
            if stopReason == .endTurn,
               configuration.verifyFinalAnswer,
               !didVerifyFinalAnswer,
               !streamText.isEmpty {
                await beginFinalAnswerVerification(stopReason: stopReason)
                return
            }
            // Required background work keeps this run NONTERMINAL: the turn's
            // answer is sealed and flushed, a recovery checkpoint is written,
            // and the durable run state parks as `checkpointed` with the
            // stable `awaiting.finite.job` marker instead of falsely
            // completing. The dependency's completion resumes this SAME run,
            // and a user message sent while waiting does too. The provider
            // request is fully released at this point.
            if let dependencies = await outstandingDependencies(), !dependencies.isEmpty {
                await enterDependencyWait(dependencies, stopReason: stopReason)
                return
            }
            if didVerifyFinalAnswer, isFinalizingWithoutTools {
                let verification = streamText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !verification.isEmpty, verification.uppercased() != "CONFIRM" {
                    await emit(.textDelta(.init(text: streamText)))
                }
            }
            // Forced budget/no-progress finalization also owes a visible
            // result. Keep tools disabled and preserve the checkpoint instead
            // of reporting an empty turn as successful completion.
            if streamText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !didVerifyFinalAnswer,
               configuration.provider.kind == .local || historyLookupAttemptedInRun {
                await failRun(
                    message: "The model returned no visible answer before the run stopped. The run state is saved; resume or retry the task.",
                    recoverable: true
                )
                return
            }
            await emit(.completed(.init(stopReason: stopReason)))
            await completeRun(stopReason: stopReason)
            return
        }
        if !streamText.isEmpty {
            messages.append(ConversationMessage(role: "assistant", content: streamText, reasoningContent: responseReasoning))
            await sink?.agentRuntime(self, didCompleteAssistantStep: streamText)
        }
        await consumeSteersAtStepBoundary()
        modelTurnContinuationRequested = true
    }

    /// Detects an unfinished action promise at the exact provider boundary.
    /// This is intentionally conservative: tools must be available, the turn
    /// must otherwise be terminal, and the prose must combine a near-future
    /// phrase with either an action verb or an exposed tool name.
    private func shouldRepairDeferredActionPromise(
        stopReason: AgentEvent.StopReason
    ) -> Bool {
        guard stopReason == .endTurn,
              deferredActionRepairCount == 0,
              !isFinalizingWithoutTools,
              configuration.toolsEnabled,
              configuration.model.capabilities.contains(.tools),
              !executor.allDescriptors.isEmpty else { return false }

        let text = streamText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !text.isEmpty else { return false }

        let futureMarkers = [
            "我现在", "现在用", "现在调用", "接下来我", "下一步我", "我会立即",
            "立即调用", "让我", "我先", "准备调用", "准备执行",
            "i'll now", "i will now", "next i'll", "next i will", "let me",
            "i'm going to", "i am going to", "now i'll", "now i will"
        ]
        guard futureMarkers.contains(where: text.contains) else { return false }

        let actionMarkers = [
            "调用", "执行", "观察", "检查", "读取", "连接", "安装", "测试",
            "打开", "获取", "截图", "重试", "call", "run", "execute",
            "inspect", "observe", "read", "connect", "install", "test",
            "open", "fetch", "capture", "retry"
        ]
        if actionMarkers.contains(where: text.contains) { return true }

        return executor.allDescriptors.contains { descriptor in
            let dotted = descriptor.name.lowercased()
            return text.contains(dotted) || text.contains(dotted.replacingOccurrences(of: ".", with: "_"))
        }
    }

    /// Seals the misleading prose as a complete assistant step and asks the
    /// provider to either emit the real structured call or report a concrete
    /// blocker. Tool schemas stay enabled for this one repair turn.
    private func beginDeferredActionRepair() async {
        deferredActionRepairCount += 1
        messages.append(ConversationMessage(role: "assistant", content: streamText, reasoningContent: responseReasoning))
        await sink?.agentRuntime(self, didCompleteAssistantStep: streamText)
        await transition(to: .verifying)
        messages.append(ConversationMessage(
            role: "system",
            content: "Harness control: your previous response promised an immediate action but emitted no structured tool call. If that action is still required, issue the actual tool call now. If no suitable tool is available or the action is blocked, give a final answer with the exact reason. Do not merely promise another future action."
        ))
        modelTurnContinuationRequested = true
    }

    /// Evaluates whether the current prose claims a successful file action
    /// while the run holds no successful tool receipt at all.
    private func actionClaimDirective(stopReason: AgentEvent.StopReason) -> ActionClaimGate.Directive? {
        // Only a terminal text turn can carry a false completion claim; a
        // tool-use boundary is never re-interpreted here.
        guard stopReason == .endTurn,
              configuration.toolsEnabled,
              configuration.model.capabilities.contains(.tools),
              !isFinalizingWithoutTools,
              !didVerifyFinalAnswer,
              !executor.allDescriptors.isEmpty,
              !streamText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let receipts = executionLedger.entries
            .filter { !$0.isSynthesizedReplayReceipt }
            .map {
                ActionClaimGate.Receipt(toolName: $0.toolName, status: $0.status)
            }
        return ActionClaimGate().evaluate(
            claim: streamText,
            receipts: receipts,
            correctiveRetries: actionClaimRepairCount
        )
    }

    /// One bounded corrective turn after an unsubstantiated success claim:
    /// the model must either execute the required tool or state plainly that
    /// the action did not complete.
    private func beginActionClaimRepair() async {
        actionClaimRepairCount += 1
        messages.append(ConversationMessage(role: "assistant", content: streamText, reasoningContent: responseReasoning))
        await sink?.agentRuntime(self, didCompleteAssistantStep: streamText)
        await transition(to: .verifying)
        messages.append(ConversationMessage(
            role: "system",
            content: "Harness control: your previous response reported an action (creating, writing or saving a file) as successful, but no successful tool result for that action exists in this run. Execute the required tool call now, or give a final answer that honestly states the action was not completed and why. Do not repeat a success claim without a matching successful tool result."
        ))
        modelTurnContinuationRequested = true
    }

    /// Bounded continuation for a turn that produced neither visible text nor
    /// a structured tool call — for example a search/read chain that stopped
    /// before the answer. Runs at most once per run; tool schemas stay
    /// available so a genuinely unfinished action can still be issued, and
    /// already-settled tool pairs are replayed as evidence, never re-executed.
    private func beginNoVisibleAnswerContinuation() async {
        noVisibleAnswerContinuationCount += 1
        await transition(to: .verifying)
        await publishLiveness(
            phase: .verifying,
            message: "Model returned no visible answer; requesting the final answer once",
            isRecoverable: true
        )
        messages.append(ConversationMessage(
            role: "system",
            content: "Harness control: your previous turn produced neither a user-visible answer nor a tool call. Answer the user's latest request now in visible text, using evidence already gathered (including any search or read results), or issue the one tool call that is still required, or state the concrete blocker plainly. If a cross-task search returned no matches or a read failed, say that explicitly and answer from the current context instead of retrying the identical lookup. Do not repeat completed tool work and do not end without a visible answer."
        ))
        modelTurnContinuationRequested = true
    }

    /// One tool-free self-critique pass before completion: the model reviews
    /// its own answer and may correct it. The draft is sealed first so the
    /// verification turn's output is appended as the final confirmation or
    /// correction without losing the original answer.
    private func beginFinalAnswerVerification(stopReason: AgentEvent.StopReason) async {
        didVerifyFinalAnswer = true
        forcedStopReason = stopReason
        isFinalizingWithoutTools = true
        messages.append(ConversationMessage(role: "assistant", content: streamText, reasoningContent: responseReasoning))
        await sink?.agentRuntime(self, didCompleteAssistantStep: streamText)
        await transition(to: .verifying)
        messages.append(ConversationMessage(
            role: "system",
            content: "Harness control: review your just-given answer for correctness, omissions, and clarity. If it is already accurate and complete, reply with exactly CONFIRM. Otherwise give only the corrected final answer. Do not call any tool."
        ))
        modelTurnContinuationRequested = true
    }

    /// Terminal resolution of one tool call after the budget, catalog, gate
    /// and approval-policy passes.
    private enum ToolResolution {
        case approved(grant: ApprovalGrant)
        case denied(reason: String, decision: String)
        case stopped(reason: String)
        case budgetExhausted
    }

    /// Runtime-resolved trusted facts for one call, derived ONLY from this
    /// run's frozen configuration and the compiled descriptor:
    /// - the typed mutable-target contract resolves the call's REAL mutable
    ///   targets (PDF `outputPath`, office apply/export `output`, media
    ///   project store record, video/audio/image outputs); read-only inputs
    ///   are never listed, so a read of repository content is not a
    ///   repository write;
    /// - the Canvas staged document (when authorized for this run) pins a
    ///   staged `cad.document` target to the staged draft root, mirroring the
    ///   tool side;
    /// - when any required target cannot be pinned, the whole extent is
    ///   unresolved (workspace wildcard) and recorded as such, so a carve-out
    ///   can never pretend an unresolved batch/redirect target was resolved;
    /// - the environment class comes from the app-resolved guest binding for
    ///   the frozen `environmentID`, with the separate app-resolved PRoot
    ///   shell route reported for a real direct `exec.shell` or an exact
    ///   admitted `jobs.submit`→`exec.shell` wrapper; a host-scoped call is
    ///   remote regardless.
    private static func trustedExecutionContext(
        call: ToolCall,
        descriptor: ToolCatalog.Descriptor,
        configuration: Configuration
    ) -> TrustedExecutionContext {
        let resolution = MutationTargetResolver.resolve(
            for: call,
            descriptor: descriptor,
            workspaceRootURL: configuration.workspaceRootURL,
            serviceStorePaths: configuration.serviceStorePaths,
            stagedDocument: configuration.canvasStagedDocument
        )
        let mutableTargets = resolution.mutableTargets
            .map(\.path)
            .reduce(into: (set: Set<String>(), ordered: [String]())) { partial, path in
                if partial.set.insert(path).inserted { partial.ordered.append(path) }
            }
            .ordered
            .sorted()
        let workspaceRoot = configuration.workspaceRootURL?
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        // Runtime-owned route fact. A local `.linuxVM` guest keeps its
        // ORIGINAL class and deterministic carve-outs. The separate
        // app-resolved PRoot shell route is reported only for a real shell
        // command that consumes that route (direct exec.shell or the exact
        // bounded jobs.submit→exec.shell wrapper); native, remote and
        // unresolved calls keep their existing class. The PRoot class does
        // NOT satisfy the deterministic local-guest carve-outs.
        let environmentClass = SoftwarePackageRequest.trustedEnvironmentClass(
            for: call,
            localLinuxGuestEnvironment: configuration.localLinuxGuestEnvironment,
            localLinuxShellTarget: configuration.localLinuxShellTarget,
            environmentID: configuration.environmentID
        )
        return TrustedExecutionContext(
            environmentClass: environmentClass,
            mutableTargetPaths: mutableTargets,
            hasUnresolvedExtent: resolution.hasUnresolvedExtent,
            typedContractCovered: resolution.contractCovered,
            workspaceRootPath: workspaceRoot
        )
    }

    /// Resolves a single tool call through the budget, catalog, catastrophic
    /// gate and approval policy. Approval escalation blocks here (the runtime
    /// waits for the human decision), so this phase must always run serially —
    /// never inside a concurrent task group.
    /// `chargeParentBudget` is false for delegated child calls: the child's
    /// own iteration budget already accounts for them, and charging the
    /// parent again would double-count one logical step.
    private func resolveToolCall(_ call: ToolCall, chargeParentBudget: Bool = true) async -> ToolResolution {
        await publishLiveness(
            phase: .resolvingTool,
            message: "Resolving tool authorization and safety policy for \(call.toolName)",
            isRecoverable: true
        )
        if chargeParentBudget {
            do {
                try await budgetLedger.reserveParentIteration()
                toolStepCount += 1
            } catch {
                return .budgetExhausted
            }
        }
        guard let descriptor = executor.descriptor(named: call.toolName) else {
            return .denied(
                reason: "Unknown tool '\(call.toolName)' — not in catalog",
                decision: "deny:not-in-catalog"
            )
        }
        let effectiveAllowedNames = configuration.allowedToolNames
        if let effectiveAllowedNames,
           !DeviceToolNames.ceilingAllows(effectiveAllowedNames, name: call.toolName) {
            return .denied(
                reason: "Tool '\(call.toolName)' is outside the active skill capability set",
                decision: "deny:skill-capability"
            )
        }
        // Temporary (ephemeral) chat runs re-validate the public-web policy at
        // this canonical resolution boundary — the same path the parent run
        // and every delegated child call use — for the descriptor AND the
        // concrete arguments. A wrapper, alias, batch or child cannot widen
        // the descriptor-derived ceiling this way.
        if let reason = temporaryReadOnlyDenial(descriptor: descriptor, arguments: call.argumentsJSON) {
            return .denied(
                reason: "Denied: \(reason)",
                decision: "deny:temporary-readonly"
            )
        }
        let statefulRouteGoal = messages.last(where: { $0.role == "user" })?.content ?? ""
        if let reason = executionLedger.statefulToolDenialReason(
            for: call.toolName,
            userGoal: statefulRouteGoal
        ) {
            return .denied(reason: reason, decision: "deny:stateful-prerequisite")
        }
        if configuration.conversationMode == .plan,
           let denial = PlanToolPolicy().denialResult(call: call, descriptor: descriptor) {
            return .denied(reason: denial.outputSummary, decision: "deny:plan-read-only")
        }
        if descriptor.requiresHostScope, case .local = call.scope {
            return .denied(
                reason: "Remote tool call is missing a valid hostID scope",
                decision: "deny:missing-remote-scope"
            )
        }
        // Action-aware effective classification for a VERIFIED read action in
        // a temporary run: A's policy decided this exact descriptor+arguments
        // pair is a safe read above, so the trusted projection (narrowed
        // schema/classification) is what approval metadata uses. The BASE
        // descriptor keeps its authorization identity, grant binding and
        // argument validation; a real write action never reaches this point
        // (it was denied above), and nothing is replaced in the registry.
        let approvalDescriptor = actionAwareApprovalDescriptor(for: call, descriptor: descriptor)
        let action = ProposedAction(
            toolCall: call,
            riskLabels: Set(approvalDescriptor.riskLabels.map(\.rawValue)),
            userGoal: messages.last(where: { $0.role == "user" })?.content ?? "",
            recentContext: Self.approvalContext(from: messages),
            userRequests: Self.approvalUserRequests(from: messages),
            committedSteps: Self.approvalCommittedSteps(
                from: executionLedger.entries,
                redactingSecret: credentials.apiKey
            ),
            observationEvidence: phoneObservationReviewCache.evidence(
                for: call, redactingSecret: credentials.apiKey
            ),
            hostAndPathScope: call.scope,
            preapprovedPythonScriptSHA256: configuration.preapprovedPythonScriptSHA256,
            preapprovedPythonPackages: configuration.preapprovedPythonPackages,
            trustedContext: Self.trustedExecutionContext(
                call: call,
                descriptor: approvalDescriptor,
                configuration: configuration
            )
        )
        // Catastrophic gate runs before every policy.
        if let gate, let command = extractCommandString(from: call) {
            let verdict = gate.evaluate(command: command)
            if verdict.stopped {
                let patternID = verdict.matchedPatternID ?? "gate"
                return .stopped(reason: verdict.reason ?? patternID)
            }
        }
        // Owned-slot conflict (Main ruling 2026-10-28): a manual interactive
        // terminal is HUMAN-owned work holding the single runtime-UID Linux
        // engine slot. No execution policy, reusable grant, classifier or
        // full-access window may silently take that slot away, so a real
        // conflict in THIS conversation always becomes an explicit human
        // decision on the existing approval surface — before the reusable
        // grant shortcut below and before any policy is consulted. The
        // runtime never stops a terminal, never fabricates a decision and
        // never replays a failed command: the trusted host performs the
        // close/join/real-release handoff and only then dispatches this exact
        // already-proposed call once through the normal path. A conflict is
        // never invented — no registered trusted producer means nil here and
        // the ordinary path below stays byte-identical.
        let engineSlotConflict = await LinuxEngineSlotAuthority.interactiveTerminalConflict(
            conversationID: configuration.conversationID,
            toolName: call.toolName
        )
        // A human can deliberately choose a task/project/host scope on the
        // inline approval card. Reuse that non-single-use grant for later
        // matching calls in this activation instead of asking for the same
        // authority on every SSH/bootstrap step. The catastrophic gate above
        // still evaluates every concrete command, including reused grants.
        let authorizationIdentity = descriptor.authorizationIdentity
        if engineSlotConflict == nil, let reusableGrant = grants.last(where: {
            !$0.scope.singleUse && !$0.isExpired()
                && Self.scopePermits(
                    $0.scope,
                    call: call,
                    currentAuthorizationIdentity: authorizationIdentity
                )
        }) {
            logger.info(
                "toolDecision run=\(runID.uuidString) tool=\(call.toolName) policy=\(reusableGrant.policyName) decision=reuseGrant"
            )
            return .approved(grant: reusableGrant)
        }
        let decision: ApprovalDecision
        // Attribute the escalation to the policy that ACTUALLY decided this
        // call. `DynamicApprovalPolicy` supplies its name and decision from
        // one snapshot; a composer-driven mode change cannot retroactively
        // reclassify an automatic escalation as manual Ask (or the reverse).
        var approvalPolicyName = policy.policyName
        let requiresModelReview = (policy as? any ApprovalReviewRouting)?
            .requiresModelReview(action) ?? (approvalPolicyName == "approval-model")
        if engineSlotConflict != nil {
            // Typed conflict class on the existing escalation channel; the
            // host renders its own short localized copy and offers the
            // explicit "end the terminal, then run this command" action.
            logger.info(
                "toolDecision run=\(runID.uuidString) tool=\(call.toolName) policy=engine-slot-conflict decision=escalateToHuman"
            )
            decision = .escalateToHuman(
                reason: LinuxEngineSlotConflict.approvalReasonToken
            )
        } else if !approvalDescriptor.isSideEffecting, !requiresModelReview {
            decision = .allow(scope: Self.approvalScope(for: call), expiresAt: nil)
        } else {
            if requiresModelReview {
                await sink?.agentRuntime(
                    self,
                    didChangeApprovalReview: .init(
                        callID: call.id,
                        toolName: call.toolName,
                        isEvaluating: true
                    )
                )
            }
            if let dynamicPolicy = policy as? DynamicApprovalPolicy {
                do {
                    let outcome = try await dynamicPolicy.decideWithPolicyName(action)
                    approvalPolicyName = outcome.policyName
                    decision = outcome.decision
                } catch {
                    decision = .escalateToHuman(
                        reason: "Policy error: \(error.localizedDescription)")
                }
            } else {
                do {
                    decision = try await policy.decide(action)
                } catch {
                    decision = .escalateToHuman(
                        reason: "Policy error: \(error.localizedDescription)")
                }
            }
            if requiresModelReview {
                let outcomeSummary: String = switch decision {
                case .allow:FloeL10n.l("runtime.agent_runtime.approved_this_action_is_within_the")
                case .deny(let reason):FloeL10n.l("runtime.agent_runtime.failed", reason)
                case .escalateToHuman(let reason):FloeL10n.l("background.approval.result", reason)
                case .stopped(let gateReason):FloeL10n.l("runtime.agent_runtime.blocked", gateReason)
                }
                await sink?.agentRuntime(
                    self,
                    didChangeApprovalReview: .init(
                        callID: call.id,
                        toolName: call.toolName,
                        isEvaluating: false,
                        outcomeSummary: outcomeSummary
                    )
                )
            }
        }
        logger.info("toolDecision run=\(runID.uuidString) tool=\(call.toolName) policy=\(approvalPolicyName) decision=\(decision.logLabel)")
        // The corrective path belongs to the task's AUTOMATIC approval mode
        // (with or without a configured reviewer). Manual Ask, Full Access
        // and Full Control keep every existing escalation unchanged.
        let isAutomaticApprovalPolicy = ["automatic", "approval-model"].contains(approvalPolicyName)
        switch decision {
        case .allow(let scope, let expiresAt):
            let grant = ApprovalGrant(
                scope: Self.bind(scope, to: authorizationIdentity),
                expiresAt: expiresAt,
                policyName: policy.policyName
            )
            if ["task.schedule", "browser.tab", "browser.click", "browser.clickPoint", "browser.type", "browser.scroll"].contains(call.toolName) { scheduleGrantProvenance[grant.id] = .automatic }
            return .approved(grant: grant)
        case .deny(let reason):
            return .denied(reason: reason, decision: "deny:\(reason)")
        case .escalateToHuman(let reason):
            // Bounded corrective opportunity BEFORE parking an AUTO-ALLOW
            // local-guest command. A model can attach an OPTIONAL destructive
            // cleanup to an otherwise required, safe setup command. The
            // reviewer (or the deterministic sensitive-action fallback) is
            // right to ask about the delete, but parking the only
            // continuation then strands the safe work: the model never gets
            // the turn in which it could abandon the unexecuted cleanup and
            // continue (`one-shot113`). The existing policy already decided
            // this exact call needs review; `LocalGuestCleanupReplan` can only
            // turn that decision into an honest NON-DISPATCHED denial with a
            // replan instruction. It cannot allow anything, cannot execute the
            // command, and it stays out of manual Ask, full access/control,
            // reusable grants, engine-slot handoff, child calls, remote/native
            // execution and user-authorized deletion, all of which keep the
            // exact human card above unchanged. A Stop that raced the reviewer
            // is consumed by the ordinary escalation path below
            // (`approvalWaitInterrupted`), never converted into a replan or a
            // new card.
            if chargeParentBudget,
               engineSlotConflict == nil,
               isAutomaticApprovalPolicy,
               !approvalWaitInterrupted,
               let replan = LocalGuestCleanupReplan.denialReason(
                   for: action,
                   localLinuxShellTarget: configuration.localLinuxShellTarget) {
                logger.info(
                    "toolDecision run=\(runID.uuidString) tool=\(call.toolName) policy=\(approvalPolicyName) decision=deny:optional-cleanup-replan"
                )
                return .denied(reason: replan, decision: "deny:optional-cleanup-replan")
            }
            // Concurrent children can reach the policy at the same time; the
            // parent itself resolves serially. Serialize the escalation so a
            // second card can never re-target the parked continuation.
            await acquireEscalationSlot()
            defer { releaseEscalationSlot() }
            // Arm the gate before publishing so a decision racing the
            // publish is attributed to this exact escalation.
            approvalGate = .publishing(callID: call.id)
            let humanApproval = AgentState.WaitingApproval(toolCall: call, reason: reason)
            await transition(to: .waitingApproval(humanApproval))
            // Consume a decision that raced the publish above, or an
            // interruption installed by `cancel()` while the publish was in
            // flight, before parking on the continuation. The checks, the
            // buffered consume and the install below run in one uninterrupted
            // actor turn, so a decision can never fall between them, and only
            // a decision tagged with this call's id is consumed.
            let humanDecision: ApprovalDecision
            if approvalWaitInterrupted {
                approvalWaitInterrupted = false
                humanDecision = .deny(reason: "cancelled")
            } else if let buffered = bufferedApprovalDecision, buffered.callID == call.id {
                humanDecision = buffered.decision
            } else {
                humanDecision = await withCheckedContinuation {
                    (continuation: CheckedContinuation<ApprovalDecision, Never>) in
                    approvalContinuation = continuation
                    approvalGate = .waiting(callID: call.id)
                }
            }
            // The escalation lifecycle is over: any later decision — double
            // tap or a card that outlived this escalation — finds the gate
            // closed and can never reach a different tool.
            bufferedApprovalDecision = nil
            approvalGate = .idle
            guard case .waitingApproval = state else {
                policyResolvedScheduleApprovals.remove(humanApproval.generation)
                return .denied(reason: "Cancelled while waiting for approval", decision: "deny:cancelled")
            }
            let policyResolved = policyResolvedScheduleApprovals.remove(humanApproval.generation) != nil
            switch humanDecision {
            case .allow(let scope, let expiresAt):
                let grant = ApprovalGrant(
                    id: ["task.schedule", "browser.tab", "browser.click", "browser.clickPoint", "browser.type", "browser.scroll"].contains(call.toolName) && !policyResolved ? humanApproval.generation : UUID(),
                    scope: Self.bind(scope, to: authorizationIdentity),
                    expiresAt: expiresAt,
                    policyName: "human"
                )
                if ["task.schedule", "browser.tab", "browser.click", "browser.clickPoint", "browser.type", "browser.scroll"].contains(call.toolName) { scheduleGrantProvenance[grant.id] = policyResolved ? .automatic : .human }
                return .approved(grant: grant)
            case .deny(let denyReason):
                return .denied(reason: denyReason, decision: "deny:human:\(denyReason)")
            case .escalateToHuman, .stopped:
                return .denied(reason: "Approval not granted", decision: "deny:unresolved")
            }
        case .stopped(let gateReason):
            return .stopped(reason: gateReason)
        }
    }

    /// Hands the single approval-escalation slot to the next waiter. The slot
    /// stays held across the await so only one card is live at a time.
    private func acquireEscalationSlot() async {
        if !escalationBusy {
            escalationBusy = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            escalationWaiters.append(continuation)
        }
    }

    private func releaseEscalationSlot() {
        if escalationWaiters.isEmpty {
            escalationBusy = false
        } else {
            // Direct hand-off keeps `escalationBusy` true for the successor.
            escalationWaiters.removeFirst().resume()
        }
    }

    /// Recent conversational evidence supplied to the approval classifier.
    /// Tool output and user text are deliberately bounded so one decision
    /// cannot expand the provider request without limit.
    nonisolated static func approvalUserRequests(from messages: [ConversationMessage]) -> [String] {
        messages.filter { $0.role == "user" }.suffix(6).map { String($0.content.prefix(2048)) }
    }

    /// Tool steps already committed successfully in THIS run, projected from
    /// the harness execution ledger — never from tool or assistant text.
    /// Only settled `status == .ok` entries without an unknown outcome or
    /// overflow sentinel qualify. Read-only calls also matter for ordering
    /// (for example, an observation before a click), but an ok result means
    /// the tool returned successfully, not that its user's goal was achieved.
    /// Keep the descriptor's side-effect classification so discovery results
    /// are not presented as external mutations. The activation's own ledger,
    /// including its checkpoint on resume, supplies these contextual receipts.
    /// Excerpts remain untrusted and are redacted before leaving the runtime.
    nonisolated static func approvalCommittedSteps(
        from entries: [HarnessExecutionLedger.Entry],
        redactingSecret secret: String?
    ) -> [CommittedStepReceipt] {
        entries
            .filter {
                $0.status == .ok
                    && !$0.outcomeUnknown
                    && !$0.isUnknownOutcomeOverflowSentinel
                    && !$0.isSynthesizedReplayReceipt
            }
            .suffix(8)
            .map {
                CommittedStepReceipt(
                    toolName: $0.toolName,
                    excerpt: SecretRedactor.redact($0.excerpt, secret: secret),
                    isSideEffecting: $0.isSideEffecting
                )
            }
    }

    private static func approvalContext(from messages: [ConversationMessage]) -> String {
        let projected = messages.suffix(12).map { message in
            "\(message.role): \(String(message.content.prefix(1200)))"
        }.joined(separator: "\n")
        return String(projected.suffix(8192))
    }

    /// Resolves the run-scoped plan hand-off without registering it in the
    /// process-global tool registry. The caller still pairs the assistant
    /// tool call with this result in provider history.
    private func planSubmissionResult(for call: ToolCall) -> ToolResult {
        do {
            let submission = try JSONDecoder().decode(
                PlanSubmission.self,
                from: call.argumentsJSON
            )
            if submission.validationErrors.isEmpty {
                return ToolResult(
                    callID: call.id,
                    status: .ok,
                    outputSummary: "Plan submitted for user review. Briefly summarize it, then stop.",
                    outputDigest: ""
                )
            }
            return ToolResult(
                callID: call.id,
                status: .failed,
                outputSummary: "Plan is incomplete: \(submission.validationErrors.joined(separator: ", ")). Repair and submit again.",
                outputDigest: ""
            )
        } catch {
            return ToolResult(
                callID: call.id,
                status: .failed,
                outputSummary: "Invalid plan.submit payload: \(error.localizedDescription)",
                outputDigest: ""
            )
        }
    }

    /// Executes one approved call (with its child budget) and returns the
    /// result. Audits and emits the result before returning so the caller can
    /// never drop it. The caller owns the stream resume, which lets a batch
    /// execute several calls before advancing the model loop once.
    private func executeResolved(
        call: ToolCall,
        grant: ApprovalGrant,
        emitTransition: Bool = true,
        childExecution: ChildExecutionIdentity? = nil,
        delegatedContext: ToolContext? = nil
    ) async -> ToolResult {
        guard let descriptor = executor.descriptor(named: call.toolName),
              !grant.isExpired(),
              Self.scopePermits(
                grant.scope,
                call: call,
                currentAuthorizationIdentity: descriptor.authorizationIdentity
              ) else {
            let result = ToolResult(
                callID: call.id,
                status: .denied,
                outputSummary: "Approval scope does not permit this tool call",
                outputDigest: ""
            )
            await audit(
                toolCall: call, result: result,
                decision: "deny:scope-mismatch-or-expired",
                activatesDiscovery: childExecution == nil
            )
            return result
        }

        // Child execution state: a delegated call carries the trusted context
        // the runtime itself built for that child (SubagentRunner passes it
        // through the canonical dispatcher). Authority stays with the parent:
        // the approval grant, descriptor identity, ceiling and policy checks
        // above/below are unchanged. What the child context legitimately owns
        // is its per-client state — skill provenance, cancellation scope,
        // environment binding and client session identity.
        let delegated = childExecution == nil ? nil : delegatedContext
        // Explicit environment binding: a child may never retarget execution
        // to a different environment than the run is bound to.
        if let delegated,
           let boundEnvironment = configuration.environmentID,
           let requestedEnvironment = delegated.environmentID,
           requestedEnvironment != boundEnvironment {
            let result = ToolResult(
                callID: call.id,
                status: .denied,
                outputSummary: "Denied: the delegated call requested environment '"
                    + requestedEnvironment + "' but this run is bound to '" + boundEnvironment + "'.",
                outputDigest: ""
            )
            await audit(
                toolCall: call, result: result,
                decision: "deny:child-environment-binding",
                activatesDiscovery: false
            )
            return result
        }
        let effectiveEnvironmentID = delegated?.environmentID ?? configuration.environmentID
        let effectiveCancellation = delegated?.cancellation ?? cancellationToken
        let effectiveSkillIDs = delegated?.activeSkillIDs ?? configuration.activeSkillIDs
        // The client identity is RUNTIME-issued from the trusted child
        // identity (or the main run), never taken from a passed context: a
        // child context inherits other parent fields for convenience, and
        // session ownership must not be spoofable that way.
        let effectiveClientSessionID = clientSessionID(for: childExecution)

        // Idempotency: never re-execute a key already executed in this run.
        // The booking is client-scoped: provider idempotency keys are only
        // meaningful inside one provider conversation, so a child reusing a
        // parent key must never be silently skipped as "already executed".
        let idempotencyKey = call.idempotencyKey.isEmpty
            ? ""
            : runtimeCallKey(call.idempotencyKey, identity: childExecution)
        if !idempotencyKey.isEmpty, executedIdempotencyKeys.contains(idempotencyKey) {
            return ToolResult(
                callID: call.id,
                status: .ok,
                outputSummary: "Skipped: duplicate idempotency key",
                outputDigest: ""
            )
        }

        if emitTransition {
            await transition(to: .executingTool(AgentState.ExecutingInfo(toolCall: call)))
        }

        setToolLifecycle(
            call: call,
            identity: childExecution,
            phase: .dispatched,
            authorizationIdentity: descriptor.authorizationIdentity,
            isSideEffecting: descriptor.isSideEffecting
        )

        // Commit the exact provider history, approval grant and pending call
        // before crossing a side-effect boundary. If persistence is
        // unavailable we must not dispatch the action: recovery could
        // otherwise replay a write whose real-world outcome is unknown.
        //
        // A delegated child call is NOT part of the parent's provider
        // history: the delegation envelope itself was already checkpointed
        // before the child started (the parent batch durably recorded the
        // delegate call), and a child call must never be injected into the
        // parent's pending-call set or its checkpoint would mispair provider
        // history. An interrupted child therefore surfaces as an
        // unknown-outcome delegate call at the parent level — the honest
        // durable state — while its own lifecycle is settled below.
        if descriptor.isSideEffecting, childExecution == nil {
            do {
                try await writeCheckpoint()
            } catch {
                let result = ToolResult(
                    callID: call.id,
                    status: .failed,
                    outputSummary: "Action not executed because its recovery checkpoint could not be saved: \(error.localizedDescription)",
                    outputDigest: ""
                )
                await audit(toolCall: call, result: result, decision: "deny:checkpoint-failed")
                return result
            }
        }

        // The human decision (when this dispatch crossed the approval
        // boundary) is durably recorded now: the run state was published as
        // executingTool, and for side-effecting tools the checkpoint above
        // persisted the grant before any real-world effect. The UI may
        // retire the approval card on this receipt.
        await sink?.agentRuntime(
            self,
            didRecordApprovalDecision: ApprovalDecisionReceipt(callID: call.id)
        )

        // Real dispatch point for this callID: every pre-dispatch gate
        // (approval, idempotency, checkpoint) has passed. The monotonic stamp
        // is captured at the actual executor boundary (below), not here, so
        // child-budget/context setup and sink delivery latency are never
        // counted as execution time. Calls that were suppressed, denied,
        // recovered or checkpoint-failed never reach here and are honestly
        // recorded as not dispatched.

        // Subagent delegation opens a child slot in the shared budget ledger
        // so the subagent's iterations are charged against this run's total.
        let childBudget = await makeChildBudget(for: call)

        // Runtime-issued delegation handoff: present on the `delegate` call
        // itself (the child about to run) and on every tool call a child
        // executes. Never derived from model data.
        let handoff: ChildExecutionHandoff? = childExecution.map { makeChildHandoff(identity: $0) }
            ?? (call.toolName == DelegateTool.name ? makeDelegateHandoff(for: call) : nil)

        // Runtime-issued operation authority, minted only AFTER this call
        // passed every pre-dispatch gate above (approval grant, idempotency,
        // checkpoint). Every field is derived from the runtime's own resolved
        // state — run/task, environment/workspace derivation, canonical
        // target, the approved call id and the canonical payload digest — so
        // a model field such as `confirmed: true` can never produce one.
        // Effectful tools consume it at their own boundary; the model cannot
        // mint or replay it.
        // Mint the authority over the EXACT approved call bytes. The canonical
        // main/child ingress already normalized the one supported wrapper
        // shape BEFORE approval, so the reviewed bytes ARE these bytes. There
        // is deliberately no dispatch-time re-normalization: a restored/edge
        // call that somehow bypassed the canonical ingress must bind (and
        // then fail against the consumer's strict schema) rather than have its
        // authority digest silently changed after review.
        let runtimeAuthority: RuntimeTaskAuthority? = descriptor.isSideEffecting
            ? await runtimeAuthorities.issue(RuntimeAuthorityEvidence(
                runID: runID,
                taskID: configuration.conversationID,
                environmentBinding: RuntimeAuthorityDigest.environmentBinding(
                    workspaceRootURL: configuration.workspaceRootURL,
                    conversationID: configuration.conversationID
                ),
                canonicalTarget: RuntimeAuthorityDigest.canonicalTarget(
                    for: call,
                    descriptor: descriptor,
                    workspaceRootURL: configuration.workspaceRootURL,
                    stagedDocument: configuration.canvasStagedDocument
                ),
                toolName: call.toolName,
                operation: Self.runtimeAuthorityOperation(for: call),
                operationID: call.id,
                idempotencyKey: call.idempotencyKey,
                baseRevision: RuntimeAuthorityDigest.baseRevision(in: call.argumentsJSON),
                payloadDigest: RuntimeAuthorityDigest.payloadDigest(call.argumentsJSON),
                approvalGrantID: grant.id
            ))
            : nil

        let context = ToolContext(
            runID: runID,
            toolCallID: call.id,
            toolIdempotencyKey: call.idempotencyKey,
            approvalGrantID: grant.id,
            approvalProvenance: scheduleGrantProvenance[grant.id] ?? (grant.policyName == "human" ? .human : .automatic),
            scope: call.scope,
            activeSkillIDs: effectiveSkillIDs,
            allowedToolNames: configuration.allowedToolNames,
            publicWebOnly: configuration.publicWebOnly,
            workspaceRootURL: configuration.workspaceRootURL,
            canvasStagedDocument: configuration.canvasStagedDocument,
            allowedWorkspacePaths: configuration.allowedWorkspacePaths,
            cancellation: effectiveCancellation,
            childBudget: childBudget,
            environmentID: effectiveEnvironmentID,
            conversationID: configuration.conversationID,
            childExecution: handoff,
            runtimeAuthority: runtimeAuthority,
            callOrigin: makeCallOrigin(for: call, handoff: handoff),
            temporaryReadOnly: configuration.temporaryReadOnly,
            clientSessionID: effectiveClientSessionID,
            frozenEffectiveCatalogNames: runtimeVisibleCatalogNameSet()
        )
        // Parent + children on one workspace: a MAIN-run mutation takes the
        // same canonical target lease a child call takes, so concurrent
        // parent/child writes to one file (or an unknown-extent shell write)
        // serialize instead of interleaving. Child calls already hold their
        // lease from `executeChildCall`; acquiring again here would be a
        // nested double acquire, so this path is main-run only.
        let mutationLease: MutationLeaseToken?
        do {
            mutationLease = try await acquireMainRunMutationLease(
                call: call,
                descriptor: descriptor,
                childExecution: childExecution
            )
        } catch {
            await childBudget?.finish()
            let result = ToolResult(
                callID: call.id,
                status: .failed,
                outputSummary: error.localizedDescription,
                outputDigest: ""
            )
            await audit(
                toolCall: call, result: result,
                decision: "deny:mutation-lease",
                activatesDiscovery: childExecution == nil
            )
            return result
        }
        // Monotonic per-call execution origin: the executor for THIS call is
        // about to run. The boundary observation is delivered CONCURRENTLY
        // with execution rather than awaited before it, so the service
        // actor's receive latency is never counted as execution; the finish
        // side awaits this delivery first, preserving observe order.
        let dispatchStamp = ToolTimingStamp()
        async let dispatchDelivery: Void = {
            await sink?.agentRuntime(self, didDispatchToolCall: call, at: dispatchStamp)
        }()
        let result: ToolResult
        do {
            result = try await withEnvironmentCoordination(
                environmentID: effectiveEnvironmentID,
                call: call,
                childExecution: childExecution,
                cancellation: effectiveCancellation
            ) {
                try await self.executeWithResultReader(
                    call,
                    expectedAuthorizationIdentity: grant.scope.toolAuthorizationIdentity,
                    context: context
                )
            }
        } catch let busy as EnvironmentBusyError {
            // Proven coordination boundary: a delegation envelope never
            // reached its executor, so release its child slot immediately.
            await childBudget?.finish()
            result = ToolResult(
                callID: call.id,
                status: .failed,
                outputSummary: busy.message,
                outputDigest: ""
            )
            await audit(
                toolCall: call, result: result,
                decision: "deny:environment-busy",
                activatesDiscovery: childExecution == nil
            )
        } catch let error as FloeError where error == .cancelled {
            await childBudget?.finish()
            result = ToolResult(callID: call.id, status: .cancelled, outputSummary: "Cancelled", outputDigest: "")
        } catch is CancellationError {
            await childBudget?.finish()
            result = ToolResult(callID: call.id, status: .cancelled, outputSummary: "Cancelled", outputDigest: "")
        } catch {
            // Exact-once: if the delegation envelope never reached its
            // executor (or failed before starting a child), release its slot.
            await childBudget?.finish()
            result = ToolResult(
                callID: call.id,
                status: .failed,
                outputSummary: "Execution error: \(error.localizedDescription)",
                outputDigest: ""
            )
        }
        if let mutationLease {
            await mutationLeases.release(mutationLease)
        }

        // Per-call execution end boundary, stamped the moment the executor
        // for THIS call returned, independent of when the batch settles.
        // Join the dispatch observation before emitting finish so telemetry
        // always observes dispatch before finish, then pair the two
        // monotonic stamps for the true per-call duration.
        let finishStamp = ToolTimingStamp()
        _ = await dispatchDelivery
        await sink?.agentRuntime(self, didFinishToolCall: call, result: result, at: finishStamp)

        // Audit lands before the result flows back — cancellation must
        // never silently drop it.
        await audit(
            toolCall: call, result: result,
            decision: "allow:\(grant.policyName)",
            activatesDiscovery: childExecution == nil
        )
        if !idempotencyKey.isEmpty {
            executedIdempotencyKeys.insert(idempotencyKey)
        }
        return result
    }

    // MARK: - Canonical delegated-child dispatch (T3 + T0 seam)

    /// Operation label bound into a runtime-issued authority token.
    static func runtimeAuthorityOperation(for call: ToolCall) -> String {
        switch call.toolName {
        case DelegateTool.name: return "delegate"
        case "jobs.submit": return "job.submit"
        default: return "apply"
        }
    }

    /// Builds the runtime handle for one delegated child. The dispatcher is
    /// the SAME runtime that approves main-run calls; the peer handle is the
    /// process bus scoped to the child's identity.
    private func makeChildHandoff(identity: ChildExecutionIdentity) -> ChildExecutionHandoff {
        let executor = self.executor
        let peerBus = self.peerBus
        return ChildExecutionHandoff(
            identity: identity,
            dispatcher: ChildToolDispatcher(
                descriptorProvider: { name in executor.descriptor(named: name) },
                allDescriptors: { executor.allDescriptors },
                dispatch: { [weak self] call, context in
                    guard let self else {
                        return ToolResult(
                            callID: call.id,
                            status: .failed,
                            outputSummary: "The parent runtime ended before this child call could be dispatched",
                            outputDigest: ""
                        )
                    }
                    return await self.dispatchChildTool(
                        call,
                        identity: identity,
                        childContext: context
                    )
                }
            ),
            peers: peerBus.handle(for: identity)
        )
    }

    /// Runtime-issued provenance for one call. Every call the main run
    /// executes gets `.mainRunDelegate` bound to its exact run id, call id
    /// AND approved tool name; every call a child executes gets
    /// `.delegatedChild`. Main-run-only capabilities (`delegate`,
    /// `conversation.spawn`) verify all three at their callable boundary, so
    /// a wrapper cannot forward its own context into a different raw registry
    /// tool even with an identical runID/callID/origin. Main-run calls
    /// previously carried no origin at all; minting one for every main call
    /// closed the gap where a wrapper cleared `childBudget` and a legacy
    /// metadata check accepted it as main-run.
    private func makeCallOrigin(
        for call: ToolCall,
        handoff: ChildExecutionHandoff?
    ) -> ToolCallOrigin? {
        guard let handoff else {
            return ToolCallOrigin(
                kind: .mainRunDelegate,
                runID: runID,
                callID: call.id,
                toolName: call.toolName
            )
        }
        return ToolCallOrigin(
            kind: handoff.identity.delegateCallID == call.id ? .mainRunDelegate : .delegatedChild,
            runID: runID,
            callID: call.id,
            toolName: call.toolName,
            childID: handoff.identity.childID,
            rootTaskID: handoff.identity.rootTaskID
        )
    }

    /// Mints the child identity for a `delegate` call. The identity is
    /// runtime state only: it is never persisted and never model-supplied.
    private func makeDelegateHandoff(for call: ToolCall) -> ChildExecutionHandoff {
        let identity = ChildExecutionIdentity(
            parentRunID: runID,
            rootTaskID: configuration.conversationID,
            delegateCallID: call.id
        )
        return makeChildHandoff(identity: identity)
    }

    /// Dispatches one delegated child tool call through the SAME canonical
    /// permission path as a main-run call: catalog, effective ceiling,
    /// boundary (children can never delegate), plan/stateful policy,
    /// catastrophic gate, approval policy and reusable grants, then the same
    /// executor under a canonical mutation lease. `identity` is runtime-issued
    /// for this run, so a cross-run or forged identity is refused.
    public func dispatchChildTool(
        _ rawCall: ToolCall,
        identity: ChildExecutionIdentity,
        childContext: ToolContext
    ) async -> ToolResult {
        var call = rawCall
        guard identity.parentRunID == runID else {
            return await childDenied(
                call,
                reason: "Delegated identity belongs to a different run; the call was not dispatched.",
                decision: "deny:child-cross-run"
            )
        }
        guard identity.depth == 1 else {
            return await childDenied(
                call,
                reason: "Nested delegation is not permitted: a delegated subagent cannot create another subagent.",
                decision: "deny:child-nested"
            )
        }
        // Same canonical ingress normalization as the main run: the child's
        // exact jobs.submit→exec.shell object shape becomes the schema string
        // before approval and execution. Unsupported shapes stay unchanged
        // and are refused by the tool's strict decoder.
        do {
            call = try SoftwarePackageRequest.normalizedJobSubmitCall(call)
        } catch {
            return ToolResult(
                callID: call.id,
                status: .failed,
                outputSummary: error.localizedDescription,
                outputDigest: ""
            )
        }
        guard let descriptor = executor.descriptor(named: call.toolName) else {
            return await childDenied(
                call,
                reason: "Unknown tool '\(call.toolName)' — not in catalog",
                decision: "deny:not-in-catalog"
            )
        }
        guard descriptor.executionBoundary != .mainRunOnly else {
            return await childDenied(
                call,
                reason: "Tool '\(call.toolName)' is main-run only and cannot be called from a delegated subagent",
                decision: "deny:child-main-only"
            )
        }
        if let allowed = childContext.allowedToolNames,
           !DeviceToolNames.ceilingAllows(allowed, name: call.toolName) {
            return await childDenied(
                call,
                reason: "Tool '\(call.toolName)' is outside this task's effective capability set",
                decision: "deny:child-ceiling"
            )
        }
        // Frozen catalog identity: a child dispatches against exactly the
        // descriptor set the main run really offers. A stale/forged child
        // context cannot reach a tool the run never offered (on-device
        // curated ceiling, plan-mode set, temporary read-only projection).
        if let frozen = childContext.frozenEffectiveCatalogNames,
           !frozen.contains(call.toolName) {
            return await childDenied(
                call,
                reason: "Tool '\(call.toolName)' is not part of this task's offered catalog",
                decision: "deny:child-catalog-identity"
            )
        }
        if let reason = temporaryReadOnlyDenial(descriptor: descriptor, arguments: call.argumentsJSON) {
            return await childDenied(
                call,
                reason: "Denied: \(reason)",
                decision: "deny:child-temporary-readonly"
            )
        }
        let resolution = await resolveToolCall(call, chargeParentBudget: false)
        switch resolution {
        case .approved(let grant):
            let result = await executeChildCall(call, grant: grant, identity: identity, childContext: childContext)
            // Retain the child's full post-redaction result under the SAME
            // task but the child's OWN stable namespace (`identity.childID`),
            // so two siblings — or the parent — reusing one provider call id
            // cannot overwrite each other. The childID survives a resume of
            // the same child, keeping its refs resolvable.
            var settled = result
            if call.toolName != ToolResultPagingTool.name {
                let receipt = await retainCapturedResult(
                    call,
                    result: settled,
                    captureNamespace: identity.childID
                )
                if let receipt {
                    settled.captureInfo = Self.captureInfo(from: receipt)
                }
                settled = settled.durableProjection()
            }
            // The child's result settles in the CHILD's provider history, not
            // in the parent's batch. Mark this lifecycle boundary committed so
            // a later parent checkpoint never reports it as an orphaned open
            // boundary (the child's own subagent loop replays it). The entry
            // is scoped by the trusted child identity, so an identical
            // provider call id in the parent or a sibling can never collide
            // with it.
            setToolLifecycle(
                call: call,
                identity: identity,
                phase: .resultCommitted,
                authorizationIdentity: descriptor.authorizationIdentity,
                isSideEffecting: descriptor.isSideEffecting
            )
            return settled
        case .denied(let reason, let decision):
            return await childDenied(call, reason: reason, decision: decision)
        case .stopped(let reason):
            return await childDenied(call, reason: "Stopped: \(reason)", decision: "stopped:\(reason)")
        case .budgetExhausted:
            return await childDenied(
                call,
                reason: "The activation iteration budget is exhausted.",
                decision: "deny:harness-budget"
            )
        }
    }

    /// Executes one approved child call under its canonical mutation lease.
    /// The lease is what keeps concurrent siblings from interleaving writes
    /// to the same file/document: a resolvable target serializes only its own
    /// target; a Shell/Python/unknown write takes the workspace wildcard.
    private func executeChildCall(
        _ call: ToolCall,
        grant: ApprovalGrant,
        identity: ChildExecutionIdentity,
        childContext: ToolContext
    ) async -> ToolResult {
        let descriptor = executor.descriptor(named: call.toolName)
        // Environment lifecycle operations are serialized by the environment
        // coordinator with active-consumer awareness; a workspace-wide lease
        // here would block them for the whole duration of an unrelated shell
        // command and they do not write the workspace.
        let keys = Self.environmentLifecycleToolNames.contains(call.toolName)
            ? []
            : MutationTargetResolver.resolve(
                for: call,
                descriptor: descriptor,
                workspaceRootURL: configuration.workspaceRootURL ?? childContext.workspaceRootURL,
                serviceStorePaths: configuration.serviceStorePaths,
                stagedDocument: configuration.canvasStagedDocument
            ).keys
        guard !keys.isEmpty else {
            return await executeResolved(
                call: call,
                grant: grant,
                emitTransition: false,
                childExecution: identity,
                delegatedContext: childContext
            )
        }
        let owner = "child:\(identity.childID.uuidString.prefix(8)):\(call.toolName)"
        do {
            let lease = try await mutationLeases.acquire(keys: keys, owner: owner)
            let result = await executeResolved(
                call: call,
                grant: grant,
                emitTransition: false,
                childExecution: identity,
                delegatedContext: childContext
            )
            await mutationLeases.release(lease)
            return result
        } catch {
            return await childDenied(
                call,
                reason: error.localizedDescription,
                decision: "deny:mutation-lease"
            )
        }
    }

    private func childDenied(_ call: ToolCall, reason: String, decision: String) async -> ToolResult {
        let result = ToolResult(callID: call.id, status: .denied, outputSummary: reason, outputDigest: "")
        _ = await audit(
            toolCall: call, result: result,
            decision: decision,
            activatesDiscovery: false
        )
        return result
    }

    /// Atomically drains the pending tool batch (used by the stream loop when
    /// the provider closes without an explicit completion event).
    private func drainPendingToolBatch() -> [ToolCall] {
        let batch = pendingToolBatch
        pendingToolBatch = []
        return batch
    }

    /// Executes a batch of tool calls resolved from one model response.
    /// Read-only calls run in parallel; side-effecting calls act as barriers
    /// and run serially (their approval already resolved during `resolve`).
    /// Every result is audited and resumed exactly once.
    private func executeToolBatch(_ calls: [ToolCall]) async {
        guard !calls.isEmpty else { return }
        // The provider response is complete once it yields this settled tool
        // batch. Later recovery checkpoints describe the ordered call/result
        // boundary, not the already-finished request that produced it.
        await publishProviderAttempt(
            status: .completed,
            reason: "Provider completed with a settled tool batch",
            error: nil
        )
        clearCompletedProviderDispatch()
        guard Self.hasValidCallIDs(calls) else {
            await failRun(
                message: "Provider emitted empty or duplicate tool-call identifiers",
                recoverable: false
            )
            return
        }
        var approvedByID: [String: ApprovalGrant] = [:]
        var resultsByID: [String: ToolResult] = [:]
        var budgetWasExhausted = false
        var blockedNoProgressCallIDs: Set<String> = []
        var suppressedCallIDs: Set<String> = []
        var firstCallIDByRoute: [String: String] = [:]
        // The restored replay admission covers exactly the calls settled
        // while the activation still stands on the restored boundary. The
        // first batch that contains any non-replay call proves the model is
        // producing new work; later identical requests are new operations.
        let allowsRecoveryReplay = recoveryReplayBoundaryActive
        var recoveredReplayCallIDs: Set<String> = []

        // Record the complete provider batch first. Even if the iteration
        // budget expires during resolution, every structured call must still
        // receive exactly one result.
        for call in calls {
            pendingToolCalls.append(call)
            setToolLifecycle(
                call: call,
                phase: .recorded,
                isSideEffecting: executor.descriptor(named: call.toolName)?.isSideEffecting
            )
            let route = ToolLoopGuard.canonicalRoute(for: call)
            if let firstCallID = firstCallIDByRoute[route] {
                let duplicate = ToolResult(
                    callID: call.id,
                    status: .failed,
                    outputSummary: "Harness suppression: duplicate tool request in the same model batch. The matching call \(firstCallID) is the single authoritative execution; use its result and choose a different route if it fails.",
                    outputDigest: ""
                )
                await audit(
                    toolCall: call,
                    result: duplicate,
                    decision: "deny:duplicate-batch-route"
                )
                resultsByID[call.id] = duplicate
                suppressedCallIDs.insert(call.id)
            } else {
                firstCallIDByRoute[route] = call.id
            }
        }

        // Phase 1 — resolve serially (approval escalation blocks).
        for call in calls {
            if resultsByID[call.id] != nil { continue }
            if call.toolName == ToolDiscovery.listName {
                let result: ToolResult
                do {
                    let output = try ToolDiscovery.list(arguments: call.argumentsJSON,
                        descriptors: discoverableDescriptors + [ToolDiscovery.descriptor, ToolDiscovery.listDescriptor],
                        loaded: lastDispatchedToolSchemas.offeredNames,
                        relatedSkills: configuration.relatedSkillIDsByTool,
                        wireSafeNames: CompatToolNames.usesWireSafeNames(configuration.provider))
                    result = ToolResult(callID: call.id, status: .ok, outputSummary: output, outputDigest: "", maximumSummaryCharacters: 262_144)
                } catch {
                    result = ToolResult(callID: call.id, status: .failed, outputSummary: "Invalid list: \(error)", outputDigest: "")
                }
                await audit(toolCall: call, result: result, decision: "tool-directory")
                resultsByID[call.id] = result
                continue
            }
            if call.toolName == ToolDiscovery.name {
                let queries: [String]
                do {
                    queries = try JSONDecoder().decode(DiscoveryQueries.self, from: call.argumentsJSON).validated()
                } catch {
                    let result = ToolResult(callID: call.id, status: .failed, outputSummary: "Invalid search: \(error)", outputDigest: "")
                    await audit(toolCall: call, result: result, decision: "deny:invalid-discovery")
                    resultsByID[call.id] = result
                    continue
                }
                let matches = ToolDiscovery.matches(queries: queries, descriptors: discoverableDescriptors)
                // Activation is progressive by the real catalog match set,
                // not by a fixed 23-tool/23-KB presentation cap: a large
                // explicitly requested definition must enter the activated
                // set even when the current window cannot carry it yet.
                // Admission for the next request remains the real budget.
                let selected = matches + discoverableDescriptors.filter {
                    ["skill.read", "skill.search"].contains($0.name)
                        && !matches.map(\.name).contains($0.name)
                }
                let names = selected.map(\.name)
                let alreadyActivated = discoveredToolNames
                discoveredToolNames.formUnion(names)
                discoveryPriority = names + discoveryPriority.filter { !names.contains($0) }
                persistDiscoveryIfChanged()
                let wireSafe = CompatToolNames.usesWireSafeNames(configuration.provider)
                func display(_ name: String) -> String {
                    ToolNameSpelling.wire(name, safe: wireSafe)
                }
                let previouslyOffered = lastDispatchedToolSchemas.offeredNames
                let teaserLimit = 40
                let shown = selected.prefix(teaserLimit)
                let matchedSummary: String
                if matches.isEmpty {
                    matchedSummary = "No matching executable tool in this task's capability set. "
                        + ToolDiscovery.index(discoverableDescriptors, wireSafeNames: wireSafe)
                } else {
                    var text = "Activated as candidates for future budgeted requests:\n"
                        + shown.map { descriptor in
                            let suffix: String
                            if previouslyOffered.contains(descriptor.name) {
                                suffix = " (already in the latest dispatched request; call it directly)"
                            } else if alreadyActivated.contains(descriptor.name) {
                                suffix = " (already activated; awaiting request admission)"
                            } else {
                                suffix = ""
                            }
                            return display(descriptor.name) + ": "
                                + String(descriptor.toolDescription.prefix(160)) + suffix
                                + " [relatedSkillIDs=" + configuration.relatedSkillIDsByTool[descriptor.name, default: []].joined(separator: ",") + "]"
                        }.joined(separator: "\n")
                    if selected.count > shown.count {
                        let remaining = selected.count - shown.count
                        if previouslyOffered.contains(ToolDiscovery.listName) {
                            text += "\n(\(remaining) more activated; use tools.list for the complete directory.)"
                        } else {
                            text += "\n(\(remaining) more activated; request an exact name with tools.search when needed.)"
                        }
                    }
                    text += "\nFinal request admission depends on the actual model window; tools.list schemaLoaded reflects the latest dispatched request."
                    matchedSummary = text
                }
                let querySummary = queries.map { query in
                    query + " => " + ToolDiscovery.matches(query: query, descriptors: discoverableDescriptors).map(\.name).map(display).joined(separator: ", ")
                }.joined(separator: "\n")
                // An exact-name search returns the COMPLETE callable schema in
                // this result, so the model can act immediately instead of
                // inferring arguments from a teaser. The section is bounded
                // by the real model window; an oversized definition is
                // reported rather than sliced.
                let exactAllowance = ToolDiscovery.exactSchemaResultAllowance(
                    contextTokens: configuration.model.limits.contextTokens,
                    reservedOutputTokens: Self.contextOutputReservation(limits: configuration.model.limits)
                )
                let exactSchemas = ToolDiscovery.exactSchemaSection(
                    ToolDiscovery.exactNameMatches(queries, descriptors: discoverableDescriptors),
                    wireSafeNames: wireSafe,
                    perToolBytes: min(24 * 1024, exactAllowance),
                    totalBytes: exactAllowance
                )
                let result = ToolResult(
                    callID: call.id,
                    status: .ok,
                    outputSummary: querySummary + "\n" + matchedSummary
                        + (exactSchemas.isEmpty ? "" : "\n\n" + exactSchemas),
                    outputDigest: "",
                    maximumSummaryCharacters: 262_144
                )
                await audit(toolCall: call, result: result, decision: "allow:tool-discovery")
                resultsByID[call.id] = result
                continue
            }
            if budgetWasExhausted {
                let skipped = ToolResult(
                    callID: call.id,
                    status: .failed,
                    outputSummary: "Not dispatched because the activation iteration budget was already exhausted.",
                    outputDigest: ""
                )
                await audit(toolCall: call, result: skipped, decision: "deny:harness-budget")
                resultsByID[call.id] = skipped
                continue
            }
            if let guardrail = loopGuard.blockDecision(for: call) {
                let blocked = ToolResult(
                    callID: call.id,
                    status: .failed,
                    outputSummary: "Harness suppression: " + guardrail.message,
                    outputDigest: ""
                )
                await audit(
                    toolCall: call,
                    result: blocked,
                    decision: "deny:nonretryable-route"
                )
                resultsByID[call.id] = blocked
                suppressedCallIDs.insert(call.id)
                if guardrail.shouldStop {
                    blockedNoProgressCallIDs.insert(call.id)
                }
                continue
            }
            let candidateIsSideEffecting = executor.descriptor(named: call.toolName)?.isSideEffecting == true
            switch await executionLedger.unknownOutcomeVerdict(
                for: call,
                isSideEffecting: candidateIsSideEffecting,
                reconciler: configuration.unknownOutcomeReconciler
            ) {
            case .noReceipt:
                break
            case .reconciled(let explanation):
                // A typed reconciler proved from authoritative lifecycle
                // evidence that the earlier interrupted dispatch settled and
                // this retry is the matching lifecycle action. Dissolve the
                // receipt; the dispatch below runs through the normal path
                // with all of its own guards.
                executionLedger.dissolveUnknownOutcomeReceipt(matching: call)
                await audit(
                    toolCall: call,
                    result: ToolResult(
                        callID: call.id,
                        status: .ok,
                        outputSummary: "Unknown-outcome receipt reconciled: \(explanation)",
                        outputDigest: ""
                    ),
                    decision: "allow:unknown-outcome-reconciled"
                )
            case .suppressed(let suppressedUnknown):
                // An earlier dispatch of this exact route ended with an
                // unknown real-world outcome. Never replay it automatically:
                // the model must inspect the external state first. Deliberately not
                // added to `suppressedCallIDs`, so repeated re-emissions are
                // still counted by the loop guard and a stubborn replay stops
                // instead of looping.
                await audit(
                    toolCall: call,
                    result: suppressedUnknown,
                    decision: "deny:unknown-outcome-route"
                )
                resultsByID[call.id] = suppressedUnknown
                continue
            }
            if resumedFromCheckpoint,
               allowsRecoveryReplay,
               let recovered = executionLedger.recoveredResult(
                   for: call,
                   isSideEffecting: candidateIsSideEffecting
               ) {
                // A provider can regenerate a completed call after a stream
                // interruption, but only while this activation still stands
                // on the restored tool-result boundary. Preserve the provider
                // pairing, and remember that this reply is synthetic so it is
                // never re-recorded as fresh execution evidence.
                resultsByID[call.id] = recovered
                recoveredReplayCallIDs.insert(call.id)
                continue
            }
            if !resumedFromCheckpoint,
               let protected = executionLedger.completedMutationResult(
                   for: call,
                   isSideEffecting: candidateIsSideEffecting,
                   descriptorEffect: executor.descriptor(named: call.toolName)?.effect,
                   idempotencyKey: call.idempotencyKey.isEmpty ? nil : call.idempotencyKey,
                   baseRevision: RuntimeAuthorityDigest.baseRevision(in: call.argumentsJSON)
               ) {
                // Fresh runs also protect completed idempotent versioned writes
                // from blind identical replay (unknown-outcome routes were
                // already suppressed above). A synthesized skip is not a new
                // real-world mutation, so keep it out of progress resets.
                await audit(
                    toolCall: call,
                    result: protected,
                    decision: protected.outcomeUnknown || protected.status == .failed
                        ? "deny:unknown-outcome-route"
                        : "deny:duplicate-completed-write"
                )
                resultsByID[call.id] = protected
                if protected.status == .ok { suppressedCallIDs.insert(call.id) }
                continue
            }
            // plan.submit is an internal, run-scoped persistence hand-off and
            // is not part of the batch/parallel path.
            if configuration.conversationMode == .plan,
               call.toolName == PlanSubmission.toolName {
                resultsByID[call.id] = planSubmissionResult(for: call)
                continue
            }
            switch await resolveToolCall(call) {
            case .approved(let grant):
                grants.append(grant)
                approvedByID[call.id] = grant
                // Remember the exact authority this dispatch runs under so
                // settlement can tell a result produced by the current runner
                // from a stale result whose capability was torn down, disabled
                // or replaced while the call was in flight.
                let approvedDescriptor = executor.descriptor(named: call.toolName)
                dispatchAuthorityByCallID[call.id] = DispatchAuthority(
                    isSideEffecting: approvedDescriptor?.isSideEffecting == true,
                    authorizationIdentity: approvedDescriptor?.authorizationIdentity ?? ""
                )
                setToolLifecycle(
                    call: call,
                    phase: .approved,
                    authorizationIdentity: grant.scope.toolAuthorizationIdentity,
                    isSideEffecting: approvedDescriptor?.isSideEffecting
                )
            case .denied(let reason, let decision):
                let result = ToolResult(callID: call.id, status: .denied, outputSummary: reason, outputDigest: "")
                let recorded = await audit(toolCall: call, result: result, decision: decision)
                // The card retires on this receipt only when the denial was
                // genuinely persisted; a failed record emits nothing and the
                // owning surface sweeps the card once the run moves on.
                if recorded {
                    await sink?.agentRuntime(
                        self,
                        didRecordApprovalDecision: ApprovalDecisionReceipt(callID: call.id)
                    )
                }
                resultsByID[call.id] = result
            case .stopped(let reason):
                let result = ToolResult(callID: call.id, status: .denied, outputSummary: "Stopped: \(reason)", outputDigest: "")
                await audit(toolCall: call, result: result, decision: "stopped:\(reason)")
                resultsByID[call.id] = result
            case .budgetExhausted:
                let exhausted = ToolResult(
                    callID: call.id,
                    status: .failed,
                    outputSummary: "The activation iteration budget is exhausted. Summarize the work completed, evidence collected, and any remaining limitations without calling more tools.",
                    outputDigest: ""
                )
                await audit(toolCall: call, result: exhausted, decision: "deny:harness-budget")
                resultsByID[call.id] = exhausted
                budgetWasExhausted = true
            }
        }

        // Phase 2 — execute approved calls.
        if let first = calls.first(where: { approvedByID[$0.id] != nil }) {
            await transition(to: .executingTool(AgentState.ExecutingInfo(
                toolCall: first
            )))
        }
        // Preserve provider order: consecutive reads may run in parallel, but
        // every DIRECT write is a barrier before and after its position in the
        // batch. An approved delegation envelope may join the parallel group
        // because its own effects are indirect and internally serialized by
        // the child dispatcher (per-call approval + mutation leases), so
        // sibling subagents really run concurrently while file writes still
        // serialize on their canonical targets.
        var pendingReads: [(call: ToolCall, grant: ApprovalGrant)] = []
        for call in calls {
            guard let grant = approvedByID[call.id] else { continue }
            let descriptor = executor.descriptor(named: call.toolName)
            let isParallelSafe = descriptor?.isSideEffecting == false
                || descriptor?.supportsConcurrentBatchDispatch == true
            if isParallelSafe {
                pendingReads.append((call, grant))
                continue
            }
            if !pendingReads.isEmpty {
                for item in await executeApprovedInParallel(pendingReads) {
                    resultsByID[item.call.id] = item.result
                }
                pendingReads.removeAll(keepingCapacity: true)
            }
            resultsByID[call.id] = await executeResolved(
                call: call, grant: grant, emitTransition: false
            )
        }
        if !pendingReads.isEmpty {
            for item in await executeApprovedInParallel(pendingReads) {
                resultsByID[item.call.id] = item.result
            }
        }

        // Phase 3 — settle the whole provider batch as one durable step.
        // Individual checkpoints here are unsafe: if [read, read, write,
        // read] finishes and the process dies after committing only the first
        // result, recovery would correctly mark the other already-executed
        // calls outcome-unknown and force redundant verification. Commit the
        // complete ordered call/result set before publishing any result card
        // or asking the provider for the next step.
        await publishLiveness(
            phase: .persisting,
            message: "Committing the complete ordered tool batch before continuing",
            isRecoverable: true
        )
        var orderedResults: [(call: ToolCall, result: ToolResult)] = []
        var needsUserResult: ToolResult?
        var noProgressDetected = false
        loopGuard.beginSettleBatch()
        for call in calls {
            var result = resultsByID[call.id] ?? ToolResult(
                callID: call.id,
                status: .failed,
                outputSummary: "Harness failed to settle this tool call; no result was produced.",
                outputDigest: ""
            )
            // A recovered replay answers a regenerated provider call; it is
            // not a new execution. Never stamp it with fresh dispatch
            // provenance, never capture it as evidence, and never let it
            // advance the loop guard's progress epoch.
            let isRecoveredReplay = recoveredReplayCallIDs.contains(call.id)
            if !isRecoveredReplay {
                result = finalizeToolResult(result, for: call)
            }
            // Capability lifetime check. A runner can be unregistered,
            // disabled or replaced while its call is in flight (dynamic source
            // teardown, MCP refresh, credential change). A late result no
            // longer runs under the authority that authorized it, so it must
            // not commit as authoritative progress. For a side-effecting tool
            // the real-world outcome is then unknown, not a known
            // non-execution: the durable ledger receipt below keeps it
            // query-first and non-replayable.
            var outcomeUnknown = result.outcomeUnknown
            let preDispatch = dispatchAuthorityByCallID.removeValue(forKey: call.id)
            let settledDescriptor = executor.descriptor(named: call.toolName)
            if let authority = preDispatch {
                let capabilityChanged = settledDescriptor == nil
                    || settledDescriptor?.authorizationIdentity != authority.authorizationIdentity
                if capabilityChanged {
                    let prior = String(result.outputSummary.prefix(240))
                    if authority.isSideEffecting {
                        result = ToolResult(
                            callID: call.id,
                            status: .failed,
                            outputSummary: "The capability for '\(call.toolName)' was removed or replaced while this call was executing, so its reported result was discarded and the real-world outcome is unknown. Inspect current external state with a read-only call before deciding whether the action is still needed; do not assume it did or did not happen. Reported result before discard (untrusted, may be incomplete): \(prior)",
                            outputDigest: ""
                        )
                        result = finalizeToolResult(result, for: call)
                        outcomeUnknown = true
                    } else if result.status == .ok || result.status == .needsUser {
                        result = ToolResult(
                            callID: call.id,
                            status: settledDescriptor == nil ? .cancelled : .denied,
                            outputSummary: "The capability for '\(call.toolName)' changed while this read was executing; the stale result was discarded. Retry the read only if fresh evidence is still needed.",
                            outputDigest: ""
                        )
                        result = finalizeToolResult(result, for: call)
                    }
                    // Durable receipt for inspection: the raw execution result
                    // remains in the allow audit entry; this record states how
                    // the harness disposed of it. Neither grants authority.
                    await audit(
                        toolCall: call,
                        result: result,
                        decision: authority.isSideEffecting
                            ? "disposition:capability-changed-unknown"
                            : "disposition:capability-changed-discarded"
                    )
                }
            }
            let executedIsSideEffecting = preDispatch?.isSideEffecting
                ?? (settledDescriptor?.isSideEffecting == true)
            if result.status == .ok, !suppressedCallIDs.contains(call.id), !isRecoveredReplay,
               executedIsSideEffecting || call.toolName == "wait" || call.toolName.hasSuffix(".wait") {
                // Real-world progress (or a completed explicit wait) proves
                // the run is not stuck in a no-progress loop.
                noProgressEpisodeCount = 0
            }
            if result.status == .needsUser {
                needsUserResult = needsUserResult ?? result
            } else if !suppressedCallIDs.contains(call.id),
                      let guardrail = loopGuard.record(
                call: call,
                result: result,
                isSideEffecting: executedIsSideEffecting,
                stopLimit: configuration.unchangedToolOutcomeLimit,
                countsAsProgress: !isRecoveredReplay
            ) {
                noProgressDetected = noProgressDetected || guardrail.shouldStop
                result.outputSummary += "\n\nHarness warning: \(guardrail.message)"
            }
            if blockedNoProgressCallIDs.contains(call.id) {
                noProgressDetected = true
            }
            if !isRecoveredReplay {
                // Capture the FULL post-redaction result BEFORE the
                // checkpoint's compact projection shrinks it. The bytes live
                // under the task's existing artifact root; `tools.readResult`
                // can page them later.
                phoneObservationReviewCache.record(
                    call: call, result: result, outcomeUnknown: outcomeUnknown
                )
                if call.toolName != ToolResultPagingTool.name {
                    let receipt = await retainCapturedResult(call, result: result)
                    if let receipt {
                        result.captureInfo = Self.captureInfo(from: receipt)
                    }
                }
            }
            if call.toolName != ToolResultPagingTool.name {
                result = result.durableProjection()
            }
            pendingToolResults.append(result)
            if !isRecoveredReplay {
                executionLedger.record(
                    call: call,
                    result: result,
                    isSideEffecting: executedIsSideEffecting,
                    outcomeUnknown: outcomeUnknown,
                    outcomeUnknownReason: result.outcomeUnknown ? .unattributed : .capabilityRemoved,
                    wasDispatched: !suppressedCallIDs.contains(call.id)
                        && !blockedNoProgressCallIDs.contains(call.id)
                        && resultsByID[call.id] == nil,
                    operationIdentity: Self.operationIdentity(for: call, configuration: configuration),
                    idempotencyKey: call.idempotencyKey.isEmpty ? nil : call.idempotencyKey,
                    baseRevision: RuntimeAuthorityDigest.baseRevision(in: call.argumentsJSON)
                )
            }
            if !isRecoveredReplay, result.status == .ok,
               Self.isConversationHistoryTool(call.toolName) {
                historyLookupSucceededInRun = true
            }
            if !isRecoveredReplay, Self.isConversationHistoryTool(call.toolName) {
                historyLookupAttemptedInRun = true
            }
            setToolLifecycle(call: call, phase: .resultCommitted)
            orderedResults.append((call, result))
        }
        // The restored replay boundary ends as soon as this batch settled
        // any call that was not a recovery receipt. From that point the
        // activation has produced new evidence, so an identical request is a
        // deliberate new operation rather than a regenerated interrupted
        // response. A batch consisting only of replay receipts keeps the
        // boundary for the next response, which is still the same restored
        // model turn.
        if calls.contains(where: { !recoveredReplayCallIDs.contains($0.id) }) {
            recoveryReplayBoundaryActive = false
        }
        // Batch-level non-progress cycle check. A,B,A,B alternation against
        // unchanged outcomes resets the per-route epoch counters each step,
        // so it must be evaluated over the settled batch sequence. The
        // warning rides the last ordered result so the model sees it on the
        // next request; a persistent cycle stops with `.noProgress`.
        if let cycleDecision = loopGuard.endSettleBatch(
            stopLimit: configuration.unchangedToolOutcomeLimit
        ) {
            noProgressDetected = noProgressDetected || cycleDecision.shouldStop
            let warning = "\n\nHarness warning: \(cycleDecision.message)"
            if let lastIndex = orderedResults.indices.last {
                orderedResults[lastIndex].result.outputSummary += warning
            }
            if let pendingIndex = pendingToolResults.indices.last {
                pendingToolResults[pendingIndex].outputSummary += warning
            }
        }
        // Graduate the settled batch into the run-level replay history before
        // the settlement checkpoint so a resumed run keeps its tool evidence.
        // A provider can reuse a call identifier across turns; the first
        // settled pair stays authoritative for replay. Store the bounded
        // projection — the same compacted summary the wire already receives
        // at dispatch, plus a capped reasoning excerpt. The at-rest history is
        // JSON-encoded into every later checkpoint (twice per tool turn), so
        // retaining raw multi-megabyte outputs and a per-pair copy of the
        // whole turn's reasoning peaked memory exactly in the post-tool
        // window on device, for remote and local providers alike.
        let existingReplayIDs = Set(replayableToolHistory.map { $0.call.id })
        var graduatedCount = 0
        var compactedCount = 0
        for item in orderedResults where !existingReplayIDs.contains(item.call.id) {
            var storedResult = item.result.durableProjection()
            let compactedSummary = ToolResultProjection.isPagingPage(toolName: item.call.toolName)
                ? item.result.outputSummary
                : ToolReplayPlanner.compactResultSummary(item.result.outputSummary)
            if compactedSummary != item.result.outputSummary { compactedCount += 1 }
            // Generate hints at dispatch only, using the then-current offer.
            storedResult.outputSummary = compactedSummary
            replayableToolHistory.append(ReplayedToolPair(
                call: item.call,
                result: storedResult,
                assistantReasoning: ToolReplayPlanner.boundedReasoning(
                    responseReasoning.isEmpty ? nil : responseReasoning
                )
            ))
            graduatedCount += 1
        }
        // Bound the durable channel by evidence bytes only. The pair-count
        // window stays a dispatch-time concern so the wire replay semantics
        // (newest forty complete pairs after pending exclusion) are unchanged;
        // what may no longer happen is an unbounded multi-megabyte history
        // riding every later checkpoint.
        let historyCountBeforeTrim = replayableToolHistory.count
        replayableToolHistory = ToolReplayPlanner.trimToBudget(
            replayableToolHistory,
            maxPairs: .max
        )
        // Privacy-safe phase record for the post-tool window: counts and byte
        // sizes only, never tool output, arguments or reasoning content.
        let retainedEvidenceBytes = replayableToolHistory.reduce(0) {
            $0 + ToolReplayPlanner.evidenceBytes(of: $1)
        }
        logger.info(
            "toolEvidenceGraduated run=\(runID.uuidString) batch=\(orderedResults.count) graduated=\(graduatedCount) compacted=\(compactedCount) historyPairs=\(replayableToolHistory.count) droppedOldest=\(historyCountBeforeTrim - replayableToolHistory.count) evidenceBytes=\(retainedEvidenceBytes)"
        )
        do {
            try await writeCheckpoint()
        } catch {
            await failRun(
                message: "Unable to save the tool-batch settlement checkpoint: \(error.localizedDescription)",
                recoverable: true
            )
            return
        }

        // Publication follows persistence and preserves provider order.
        for item in orderedResults {
            await emit(.toolResult(item.result))
        }

        if let needsUserResult {
            waitingForUserAction = true
            modelTurnContinuationRequested = false
            do {
                await transition(to: .checkpointed(AgentState.CheckpointRef(
                    reason: needsUserResult.outputSummary.isEmpty
                        ? FloeL10n.l("runtime.agent_runtime.a_tool_needs_you_to_finish")
                        : needsUserResult.outputSummary
                )))
                try await writeCheckpoint()
            } catch {
                await failRun(
                    message: "Unable to save the user-action checkpoint: \(error.localizedDescription)",
                    recoverable: true
                )
            }
            return
        }
        if budgetWasExhausted {
            await beginForcedFinalization(with: nil, stopReason: .budgetLimited)
        } else if noProgressDetected {
            // Goal cycles would otherwise auto-continue a dead end; ordinary
            // runs get one bounded finalization/redirect, then pause on
            // recurrence without intervening real progress.
            noProgressEpisodeCount += 1
            if configuration.conversationMode == .goal || noProgressEpisodeCount >= 2 {
                await enterNoProgressPause()
            } else {
                await beginForcedFinalization(with: nil, stopReason: .noProgress)
            }
        } else {
            modelTurnContinuationRequested = true
        }
    }

    /// Bounded pause for abnormal no-progress repetition: seals any streamed
    /// assistant step, commits the durable recovery checkpoint, and parks as
    /// `.checkpointed` so the user can inspect external state and resume with
    /// guidance instead of burning further model turns on a dead-end loop.
    private func enterNoProgressPause() async {
        modelTurnContinuationRequested = false
        isFinalizingWithoutTools = false
        forcedStopReason = nil
        if !streamText.isEmpty {
            let sealed = streamText
            messages.append(ConversationMessage(
                role: "assistant",
                content: sealed,
                reasoningContent: responseReasoning
            ))
            await sink?.agentRuntime(self, didCompleteAssistantStep: sealed)
            streamText = ""
            streamTextByteCount = 0
        }
        let reason = FloeL10n.isChinese
            ? "检测到重复操作且没有新进展，已保存恢复点并暂停。请检查当前状态或发送引导后继续。"
            : "Repeated operations made no new progress. The recovery point was saved and the run paused; inspect the current state or send guidance to continue."
        do {
            try await writeCheckpoint()
            guard !Self.isTerminalState(state), !cancellationToken.isCancelled else { return }
            await transition(to: .checkpointed(AgentState.CheckpointRef(reason: reason)))
        } catch {
            await failRun(
                message: "Unable to save the no-progress recovery checkpoint: \(error.localizedDescription)",
                recoverable: true
            )
        }
    }

    /// Unique identity of the parent provider request currently on the wire.
    public func currentParentUsageRequestID() -> String? {
        activeParentUsageRequestID
    }

    /// Trusted same-operation identity for a concrete NEW output file
    /// (`outputWrite` target arguments + resolved paths). In-place source
    /// writes, directory-bounded defaults and service-store records return
    /// nil so their ordinary repeated execution is never skipped by text.
    static func operationIdentity(for call: ToolCall, configuration: Configuration) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: call.argumentsJSON) as? [String: Any] else {
            return nil
        }
        let specs = TypedMutationContract.specs(for: call.toolName, arguments: object)
        guard !specs.isEmpty else { return nil }
        var parts: [String] = ["tool=\(call.toolName)"]
        for spec in specs {
            guard spec.role == .outputWrite, spec.storeKey == nil else { return nil }
            if case .boundDirectory = spec.whenAbsent { return nil }
            guard spec.argument != "outputDirectory",
                  let value = Self.closureStringArgument(spec.argument, in: object)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            parts.append("\(spec.argument)=\(value)")
        }
        if let targets = TypedMutationContract.resolveMutableTargets(
            for: call.toolName,
            arguments: object,
            workspaceRootURL: configuration.workspaceRootURL,
            serviceStorePaths: configuration.serviceStorePaths
        ) {
            parts.append(contentsOf: targets.map(\.path))
        }
        return parts.sorted().joined(separator: "|")
    }

    /// String argument lookup supporting one nested level (`export.file_name`
    /// for `media.project`'s export object), mirroring the typed contract's
    /// own resolution.
    private static func closureStringArgument(_ key: String, in arguments: [String: Any]) -> String? {
        if let value = arguments[key] as? String { return value }
        let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              let nested = arguments[parts[0]] as? [String: Any] else { return nil }
        return nested[parts[1]] as? String
    }

    private static func providerToolDescription(
        _ descriptor: ToolCatalog.Descriptor
    ) -> String {
        guard !descriptor.prerequisites.isEmpty else {
            return descriptor.toolDescription
        }
        let requirements = descriptor.prerequisites.map { prerequisite in
            let resolver: String
            if let resolverToolName = prerequisite.resolverToolName {
                resolver = "; resolve explicitly with " + resolverToolName
                    + " before this tool"
            } else {
                resolver = "; no automatic resolver is available"
            }
            return "Requires state " + prerequisite.state + resolver + "."
        }.joined(separator: " ")
        return descriptor.toolDescription + " " + requirements
    }

    /// The runtime, not a tool implementation or provider, owns provenance.
    /// This is the finalization boundary shared by serial and parallel tools.
    private func finalizeToolResult(
        _ result: ToolResult,
        for call: ToolCall
    ) -> ToolResult {
        var finalized = result
        if call.toolName != ToolResultPagingTool.name {
            finalized.outputSummary = SecretRedactor.redact(result.outputSummary, secret: credentials.apiKey)
        }
        var identity = Data(runID.uuidString.utf8)
        identity.append(Data(call.id.utf8))
        identity.append(Data(call.toolName.utf8))
        let sourceID = SHA256.hash(data: identity)
            .map { String(format: "%02x", $0) }.joined()
        // Record the declared execution backend on the runtime-authored
        // provenance so tool output cannot claim a different backend, and
        // append the choice to the bounded capability-route ledger.
        let route = CapabilityExecutionRouter.decision(for: call.toolName)
        Task { await CapabilityRouteLedger.shared.record(toolName: call.toolName) }
        finalized.provenance = ToolResultProvenance(
            sourceID: sourceID,
            toolName: call.toolName,
            runID: runID,
            taskID: configuration.conversationID,
            resourceBindings: ToolWorkflowGuidance.structuredResourceBindings(
                in: finalized.outputSummary,
                toolName: call.toolName,
                artifacts: finalized.artifacts
            ),
            executionBackend: route.backend.rawValue,
            executionBackendReason: route.reason
        )
        // D04 port (job-3135f83ef97c4a21; upstream 8f AgentRuntime S3-D
        // seal, narrowed to this Android ToolResult lineage which carries
        // no capturedOutput fields): the runtime, not the tool, owns
        // output-file ownership. Every proposed receipt is sealed against
        // this actor's real run identity and this exact call: runID, the
        // present taskID, the producer call/tool and role must match, the
        // stable output identity must re-derive from (runID, real call id,
        // slot), and the canonical snapshot path must already match that
        // identity — a foreign or mismatched receipt is REJECTED, never
        // relabeled into this run. Only a genuinely absent task binding is
        // filled, and environmentID always becomes the run's frozen
        // binding. Equal duplicates collapse idempotently; a slot claimed
        // twice with different metadata, or a draft the seal cannot prove,
        // fails the call honestly instead of persisting an unowned success.
        // Publication itself already refused temporary (ephemeral) runs via
        // `context.temporaryReadOnly` in the store; the ceiling is unchanged.
        if !finalized.outputFiles.isEmpty {
            switch RunOutputSnapshotStore.seal(
                drafts: finalized.outputFiles,
                runID: runID,
                taskID: configuration.conversationID,
                environmentID: configuration.environmentID,
                callID: call.id,
                toolName: call.toolName
            ) {
            case .sealed(let sealed):
                finalized.outputFiles = sealed
            case .rejected(let reason):
                let prior = String(finalized.outputSummary.prefix(240))
                finalized.status = .failed
                finalized.outputFiles = []
                finalized.outputSummary =
                    "Run output publication rejected: \(reason) The tool reported user-file outputs that could not be sealed to this exact call, so no output files were advertised. Reported result before rejection (untrusted, may be incomplete): \(prior)"
            }
        }
        return finalized
    }

    // MARK: Captured tool-result retention (compaction paging)

    /// Retains one settled result for read-only paging BEFORE any request
    /// selection. Only a paging page itself is skipped (capturing it would
    /// build an unbounded read-of-a-read chain). The store enforces
    /// per-result, per-task and count bounds while keeping a temporary
    /// conversation in RAM only.
    @discardableResult
    private func retainCapturedResult(
        _ call: ToolCall,
        result: ToolResult,
        captureNamespace: UUID? = nil
    ) async -> ToolResultCaptureReceipt? {
        guard call.toolName != ToolResultPagingTool.name else { return nil }
        // Redact at the actual settlement boundary, before any bytes reach the
        // store. This is not a global initializer observer: the runtime has
        // the trusted task/run/call identity and the provider secret here.
        let durableBody = result.capturedOutput ?? result.outputSummary
        let captureText = SecretRedactor.redact(durableBody, secret: credentials.apiKey)
        return await toolResultCaptures.capture(
            conversationID: configuration.conversationID,
            runID: captureNamespace ?? runID,
            callID: call.id,
            toolName: call.toolName,
            status: result.status.rawValue,
            text: captureText,
            temporary: configuration.temporaryReadOnly,
            // Android's shell and job receipts carry an explicit flag. Never
            // interpret command stdout, JSON or page text as host metadata.
            executionReportedTruncation: Self.executionWasTruncated(toolName: call.toolName, result: result),
            originalDigest: result.outputDigest.isEmpty ? nil : result.outputDigest
        )
    }

    /// Converts one real retention receipt into the safe, Codable metadata a
    /// result carries. Only a retained outcome exposes a ref, so a failed or
    /// evicted attempt can never be advertised as pageable.
    static func captureInfo(from receipt: ToolResultCaptureReceipt) -> ToolResultCaptureInfo {
        ToolResultCaptureInfo(
            ref: receipt.ref,
            originalBytes: receipt.totalBytes,
            retainedBytes: receipt.retainedBytes,
            retentionTruncated: receipt.retentionTruncated,
            executionReportedTruncation: receipt.executionReportedTruncation,
            available: receipt.retained
        )
    }

    // Failure without an execution receipt carries only a diagnostic. A
    // successful empty response, or a completed command with a nonzero exit,
    // can be complete. No body strings participate in this decision.
    static func executionWasTruncated(toolName: String, result: ToolResult) -> Bool {
        if result.capturedOutputTruncated || result.outcomeUnknown || result.status == .cancelled { return true }
        return result.status == .failed && result.exitStatus == nil && result.capturedOutput == nil
            && ["exec.shell", "web.fetch", "web.search", "web.searchAI", "network.http"].contains(toolName)
    }

    static func currentReceipt(
        _ result: ToolResult, runID: UUID, readableRefs: [String: Int]
    ) -> ToolResultCaptureInfo? {
        guard var info = result.captureInfo else { return nil }
        guard info.available, let ref = info.ref,
              ref == ToolResultCaptureStore.reference(runID: runID, callID: result.callID),
              readableRefs[ref] == info.retainedBytes else {
            info.available = false
            return info
        }
        return info
    }

    static func summaryWithCaptureReference(
        _ summary: String,
        captureInfo: ToolResultCaptureInfo?,
        readerOffered: Bool
    ) -> String {
        guard let info = captureInfo else { return summary }
        guard readerOffered && info.available else {
            // Older checkpoints can contain the original reference suffix.
            // Remove only a generated note matching this receipt's exact ID.
            var visible = summary
            if let ref = info.ref, ToolResultCaptureStore.isGeneratedReference(ref),
               let suffix = visible.range(of: "\n[full post-redaction output ref=\(ref);", options: .backwards),
               visible[suffix.lowerBound...].contains("tools.readResult") {
                visible = String(visible[..<suffix.lowerBound])
            }
            if !info.available || info.retentionTruncated || info.executionReportedTruncation {
                return visible + "\n[Incomplete evidence. Report the gap. Do not repeat the operation.]"
            }
            return visible
        }
        guard info.available, let ref = info.ref else {
            return ToolResultProjection.annotated(
                summary, ref: nil, totalBytes: nil,
                executionReportedTruncation: info.executionReportedTruncation,
                captureUnavailable: true
            )
        }
        return ToolResultProjection.annotated(
            summary,
            ref: ref,
            totalBytes: info.retainedBytes,
            retentionTruncated: info.retentionTruncated,
            executionReportedTruncation: info.executionReportedTruncation
        )
    }

    /// Removes retained captured results for one task (RAM plus the owned
    /// durable per-task directory). The app calls this from the conversation
    /// deletion lifecycle; the outcome distinguishes a completed removal from
    /// a reported failure with a persisted retry.
    @discardableResult
    public func purgeRetainedToolResults(
        conversationID: UUID
    ) async -> ToolResultCapturePurgeResult {
        await toolResultCaptures.purge(conversationID: conversationID)
    }

    /// Providers still accept a string tool-result channel, so prepend one
    /// compact JSON envelope that preserves the runtime-authored bindings.
    /// The ordinary human summary follows unchanged for weak models.
    private static func modelVisibleToolResult(_ result: ToolResult) -> String {
        guard let provenance = result.provenance else { return result.outputSummary }
        let envelope: [String: Any] = [
            "trustedSourceID": provenance.sourceID,
            "toolName": provenance.toolName,
            "runID": provenance.runID.uuidString,
            "taskID": provenance.taskID?.uuidString ?? "",
            "parentCallID": provenance.parentCallID ?? "",
            "resourceBindings": provenance.resourceBindings.map {
                ["name": $0.name, "value": $0.value]
            }
        ]
        guard JSONSerialization.isValidJSONObject(envelope),
              let data = try? JSONSerialization.data(
                  withJSONObject: envelope, options: [.sortedKeys]
              ) else { return result.outputSummary }
        return String(decoding: data, as: UTF8.self) + "\n" + result.outputSummary
    }

    /// Bounded form of a pending result for the durable checkpoint. Only the
    /// raw summary is compacted here: the provenance envelope is prepended at
    /// dispatch time by `modelVisibleToolResult`, so a resumed run rebuilds
    /// the same single-envelope wire output the live turn would have sent.
    /// Pairing identity, status, artifacts and digests are untouched, so
    /// failure results stay visible to later turns.
    private static func checkpointSafeToolResult(
        _ result: ToolResult,
        isPagingPage: Bool
    ) -> ToolResult {
        var projected = result.durableProjection()
        // A paging page is already the model-requested byte window; its own
        // header promises nextOffset, so a second summary would make the
        // cursor lie after a resume.
        projected.outputSummary = isPagingPage
            ? result.outputSummary
            : ToolReplayPlanner.compactResultSummary(result.outputSummary)
        return projected
    }

    /// Builds the replayed history for one dispatch. The run-level record is
    /// never mutated here: pairs overlapping the pending batch are excluded
    /// (the pending channel already carries them once), each summary gets the
    /// same model-visible provenance envelope and compaction a pending result
    /// would receive, and the replay budget drops oldest whole pairs.
    private static func replayedToolPairsForDispatch(
        history: [ReplayedToolPair],
        pendingCalls: [ToolCall],
        readerOffered: Bool, runID: UUID, readableRefs: [String: Int]
    ) -> [ReplayedToolPair] {
        let pendingIDs = Set(pendingCalls.map(\.id))
        let candidates = history.filter { !pendingIDs.contains($0.call.id) }.map { pair in
            var result = pair.result
            let visible = modelVisibleToolResult(pair.result)
            result.outputSummary = ToolResultProjection.isPagingPage(toolName: pair.call.toolName)
                ? visible
                : summaryWithCaptureReference(ToolReplayPlanner.compactResultSummary(visible),
                                              captureInfo: currentReceipt(pair.result, runID: runID, readableRefs: readableRefs),
                                              readerOffered: readerOffered)
            return ReplayedToolPair(call: pair.call, result: result, assistantReasoning: pair.assistantReasoning)
        }
        return ToolReplayPlanner.trimToBudget(candidates)
    }

    /// Conservative token estimate for the replay channel. The replay pairs
    /// are dispatched outside `messages`, so the context-budget trigger must
    /// count them or a tool-heavy run can overflow before compaction fires.
    /// Mirrors the dispatch bound: planner pair limit, compacted summary cap
    /// and total byte budget.
    static func replayEvidenceTokenEstimate(_ history: [ReplayedToolPair]) -> Int {
        var characters = 0
        for pair in history.suffix(ToolReplayPlanner.defaultMaxPairs) {
            characters += pair.call.argumentsJSON.count + 64
            if ToolResultProjection.isPagingPage(toolName: pair.call.toolName) {
                characters += pair.result.outputSummary.utf8.count
            } else {
                characters += min(pair.result.outputSummary.count, 2_048) + ToolResultProjection.maximumReferenceNoteBytes
            }
        }
        return min(characters / 4, ToolReplayPlanner.defaultMaxResultBytes / 4)
    }

    /// Executes read-only calls in parallel. Context construction, audit,
    /// emission and idempotency bookkeeping stay serial (actor-isolated);
    /// only the tool execution itself runs concurrently.
    private func executeApprovedInParallel(
        _ calls: [(call: ToolCall, grant: ApprovalGrant)]
    ) async -> [(call: ToolCall, result: ToolResult)] {
        var toRun: [(call: ToolCall, grant: ApprovalGrant, context: ToolContext)] = []
        var precomputed: [String: ToolResult] = [:]
        var reservedIdempotencyKeys = executedIdempotencyKeys
        for (call, grant) in calls {
            if !call.idempotencyKey.isEmpty {
                if reservedIdempotencyKeys.contains(call.idempotencyKey) {
                    precomputed[call.id] = ToolResult(
                        callID: call.id,
                        status: .ok,
                        outputSummary: "Skipped: duplicate idempotency key",
                        outputDigest: ""
                    )
                    continue
                }
                reservedIdempotencyKeys.insert(call.idempotencyKey)
            }
            let childBudget = await makeChildBudget(for: call)
            // A parallel-safe delegation envelope still needs its runtime
            // child handoff on the call context.
            let handoff: ChildExecutionHandoff? = call.toolName == DelegateTool.name
                ? makeDelegateHandoff(for: call)
                : nil
            let context = ToolContext(
                runID: runID,
                toolCallID: call.id,
                toolIdempotencyKey: call.idempotencyKey,
                approvalGrantID: grant.id,
                approvalProvenance: scheduleGrantProvenance[grant.id] ?? (grant.policyName == "human" ? .human : .automatic),
                scope: call.scope,
                activeSkillIDs: configuration.activeSkillIDs,
                allowedToolNames: configuration.allowedToolNames,
                publicWebOnly: configuration.publicWebOnly,
                workspaceRootURL: configuration.workspaceRootURL,
                canvasStagedDocument: configuration.canvasStagedDocument,
                allowedWorkspacePaths: configuration.allowedWorkspacePaths,
                cancellation: cancellationToken,
                childBudget: childBudget,
                environmentID: configuration.environmentID,
                conversationID: configuration.conversationID,
                childExecution: handoff,
                callOrigin: makeCallOrigin(for: call, handoff: handoff),
                temporaryReadOnly: configuration.temporaryReadOnly,
                clientSessionID: clientSessionID(for: nil),
                frozenEffectiveCatalogNames: runtimeVisibleCatalogNameSet()
            )
            toRun.append((call, grant, context))
        }

        if !toRun.isEmpty {
            for (call, grant, _) in toRun {
                setToolLifecycle(
                    call: call,
                    phase: .dispatched,
                    authorizationIdentity: grant.scope.toolAuthorizationIdentity,
                    isSideEffecting: executor.descriptor(named: call.toolName)?.isSideEffecting
                )
            }
            do {
                try await writeCheckpoint()
            } catch {
                for (_, _, context) in toRun {
                    await context.childBudget?.finish()
                }
                var failedResults: [(call: ToolCall, result: ToolResult)] = []
                for item in calls {
                    let failed = ToolResult(
                        callID: item.call.id,
                        status: .failed,
                        outputSummary: "Parallel-safe tool not dispatched because its recovery checkpoint could not be saved: \(error.localizedDescription)",
                        outputDigest: ""
                    )
                    await audit(
                        toolCall: item.call,
                        result: failed,
                        decision: "deny:checkpoint-failed"
                    )
                    failedResults.append((item.call, failed))
                }
                return failedResults
            }
            // The shared checkpoint above committed; every call in `toRun`
            // crossed all pre-dispatch gates. The per-call monotonic dispatch
            // stamp is captured INSIDE each task at the real executor
            // boundary below (not here), so concurrent task scheduling and
            // sink delivery latency never inflate execution time.
            // Suppressed/denied/recovered reads never reach here.
        }

        let sink = self.sink
        let environmentID = configuration.environmentID
        let results = await withTaskGroup(
            of: (String, ToolResult).self,
            returning: [String: ToolResult].self
        ) { group in
            for (call, grant, context) in toRun {
                group.addTask {
                    // Monotonic per-call execution origin. The boundary
                    // observation is delivered CONCURRENTLY with execution so
                    // the service actor's receive time (which can queue behind
                    // another call's durable result write) is never counted as
                    // execution; the finish side joins it first, preserving
                    // dispatch-before-finish order.
                    let dispatchStamp = ToolTimingStamp()
                    async let dispatchDelivery: Void = {
                        await sink?.agentRuntime(self, didDispatchToolCall: call, at: dispatchStamp)
                    }()
                    let result: ToolResult
                    do {
                        result = try await self.withEnvironmentCoordination(
                            environmentID: environmentID,
                            call: call,
                            childExecution: nil,
                            cancellation: context.cancellation
                        ) {
                            try await self.executeWithResultReader(
                                call,
                                expectedAuthorizationIdentity: grant.scope.toolAuthorizationIdentity,
                                context: context
                            )
                        }
                    } catch let busy as EnvironmentBusyError {
                        await context.childBudget?.finish()
                        result = ToolResult(
                            callID: call.id,
                            status: .failed,
                            outputSummary: busy.message,
                            outputDigest: ""
                        )
                    } catch {
                        await context.childBudget?.finish()
                        result = ToolResult(
                            callID: call.id,
                            status: .failed,
                            outputSummary: "Execution error: \(error.localizedDescription)",
                            outputDigest: ""
                        )
                    }
                    // Per-call execution end boundary, stamped the moment the
                    // executor returned and emitted before the group waits for
                    // slower siblings, so each parallel read keeps its own
                    // real monotonic duration instead of the batch settle time.
                    let finishStamp = ToolTimingStamp()
                    _ = await dispatchDelivery
                    if let sink {
                        await sink.agentRuntime(
                            self,
                            didFinishToolCall: call,
                            result: result,
                            at: finishStamp
                        )
                    }
                    return (call.id, result)
                }
            }
            var map: [String: ToolResult] = [:]
            for await (id, result) in group {
                map[id] = result
            }
            return map
        }

        var contextsByID = Dictionary(uniqueKeysWithValues: toRun.map { ($0.call.id, $0) })
        var out: [(call: ToolCall, result: ToolResult)] = []
        for (call, _) in calls {
            if let result = precomputed[call.id] {
                out.append((call, result))
                continue
            }
            guard let (_, grant, _) = contextsByID.removeValue(forKey: call.id) else {
                continue
            }
            let result = results[call.id] ?? ToolResult(
                callID: call.id, status: .failed,
                outputSummary: "Missing execution result", outputDigest: ""
            )
            await audit(toolCall: call, result: result, decision: "allow:\(grant.policyName)")
            if !call.idempotencyKey.isEmpty {
                executedIdempotencyKeys.insert(call.idempotencyKey)
            }
            out.append((call, result))
        }
        return out
    }

    /// Opens a child budget handle for a subagent delegation. Non-delegating
    /// tools get nil (no child is charged).
    private func makeChildBudget(for call: ToolCall) async -> ChildBudgetContext? {
        guard call.toolName == DelegateTool.name else { return nil }
        let childID = UUID()
        let ledger = budgetLedger
        let rootID = runID
        // Foreground delegations acquire their concurrency slot LAZILY on the
        // first iteration inside the concurrent task group. Acquiring while
        // serially building the batch's contexts would deadlock: queued calls
        // would wait for running siblings that have not been dispatched yet.
        let slot = DeferredChildSlot()
        return ChildBudgetContext(
            maximumIterations: ledger.budgets.maxChildIterations,
            reserve: {
                await slot.reserve(in: ledger, rootRunID: rootID, childID: childID)
            },
            finish: {
                await slot.finish(in: ledger, childID: childID)
            },
            remaining: {
                await slot.remaining(in: ledger, childID: childID)
            }
        )
    }

    /// Lazily acquires one foreground child concurrency slot on first use.
    /// Exact-once release and safe cancellation while queued.
    private actor DeferredChildSlot {
        private var acquired = false
        private var finished = false

        func reserve(in ledger: HarnessBudgetLedger, rootRunID: UUID, childID: UUID) async -> Bool {
            guard !finished else { return false }
            if !acquired {
                do {
                    try await ledger.acquireChildSlot(id: childID, requestedByRunID: rootRunID)
                    acquired = true
                } catch {
                    return false
                }
            }
            guard !finished else {
                acquired = false
                await ledger.finishChild(id: childID)
                return false
            }
            do {
                try await ledger.reserveChildIteration(id: childID)
                return true
            } catch {
                return false
            }
        }

        func finish(in ledger: HarnessBudgetLedger, childID: UUID) async {
            finished = true
            if acquired {
                acquired = false
                await ledger.finishChild(id: childID)
            } else {
                await ledger.cancelQueuedChildSlot(id: childID)
            }
        }

        func remaining(in ledger: HarnessBudgetLedger, childID: UUID) async -> Int {
            guard acquired, !finished else { return 0 }
            return await ledger.childRemainingIterations(id: childID)
        }
    }

    private func beginForcedFinalization(
        with result: ToolResult?,
        stopReason: AgentEvent.StopReason
    ) async {
        if let result { pendingToolResults.append(result) }
        guard !isFinalizingWithoutTools else {
            await finishOrSteer(stopReason: stopReason)
            return
        }
        forcedStopReason = stopReason
        isFinalizingWithoutTools = true
        messages.append(ConversationMessage(
            role: "system",
            content: "Harness control: ordinary tools are now disabled because execution stopped making progress or reached its budget. Give one concise final answer describing completed work, evidence, failures, and the exact next user action if one is needed. Do not request another tool."
        ))
        modelTurnContinuationRequested = true
    }

    // MARK: Terminal transitions

    private func publishLiveness(
        phase: AgentLivenessPhase,
        message: String,
        isRecoverable: Bool,
        lastProgressAt: Date? = nil
    ) async {
        livenessSnapshot = AgentLivenessSnapshot(
            phase: phase,
            message: safeDiagnostic(message),
            attempt: providerAttemptNumber,
            retryCount: providerRetryCount,
            lastProgressAt: lastProgressAt ?? providerLastProgressAt,
            isRecoverable: isRecoverable
        )
        await sink?.agentRuntime(self, didChangeLiveness: livenessSnapshot)
    }

    private func publishLivenessForState(_ state: AgentState) async {
        switch state {
        case .preparing:
            await publishLiveness(
                phase: .preparing,
                message: "Preparing the next safe execution boundary",
                isRecoverable: true
            )
        case .streamingModel:
            await publishLiveness(
                phase: providerReceivedFirstEvent ? .streaming : .waitingForFirstEvent,
                message: providerReceivedFirstEvent
                    ? "Cloud model stream is active"
                    : "Waiting for the cloud model's first event",
                isRecoverable: true
            )
        case .waitingApproval:
            await publishLiveness(
                phase: .waitingApproval,
                message: "Waiting for approval before dispatching the requested tool",
                isRecoverable: true
            )
        case .executingTool:
            await publishLiveness(
                phase: .executingTool,
                message: "Executing an approved tool",
                isRecoverable: true
            )
        case .compacting:
            await publishLiveness(
                phase: .compacting,
                message: "Compacting conversation context before retrying the model",
                isRecoverable: true
            )
        case .verifying:
            await publishLiveness(
                phase: .verifying,
                message: "Verifying the final answer",
                isRecoverable: true
            )
        case .checkpointed, .paused, .cancelling:
            await publishLiveness(
                phase: .waitingForRecovery,
                message: "Run is parked at a durable checkpoint and can be resumed",
                isRecoverable: true
            )
        case .completed:
            await publishLiveness(
                phase: .completed,
                message: "Run completed",
                isRecoverable: false
            )
        case .failed(let failure):
            await publishLiveness(
                phase: .failed,
                message: failure.message,
                isRecoverable: failure.isRecoverable
            )
        case .idle:
            break
        }
    }

    private func publishProviderAttempt(
        status: ProviderAttemptStatus,
        reason: String?,
        error: AgentEvent.NormalizedError?,
        nextRetryAt: Date? = nil
    ) async {
        let snapshot = ProviderAttemptSnapshot(
            attempt: max(1, providerAttemptNumber),
            maxAttempts: 1 + configuration.maxProviderRetries,
            status: status,
            reason: reason.map { safeDiagnostic($0) },
            errorKind: error?.kind.rawValue,
            httpStatus: error?.httpStatus,
            startedAt: providerAttemptStartedAt,
            lastProgressAt: providerLastProgressAt,
            nextRetryAt: nextRetryAt
        )
        providerAttemptSnapshot = snapshot
        await sink?.agentRuntime(self, didChangeProviderAttempt: snapshot)
    }

    private func stopProviderWatchdog() {
        providerWatchdogTask?.cancel()
        providerWatchdogTask = nil
    }

    /// Adaptive first-event wait: the observed request→first-activity latency
    /// of the previous attempt extends the base budget by 1.5× (hard ceiling
    /// 1.5× base) so a legitimately slow model is not cut off; after one
    /// SILENT timeout the full ceiling is granted exactly once, and a zero
    /// base disables the watchdog regardless of history.
    static func firstEventWait(
        base: TimeInterval,
        lastActivityDelay: TimeInterval,
        afterSilentTimeout: Bool
    ) -> TimeInterval {
        let ceiling = base * 1.5
        return afterSilentTimeout ? ceiling : min(ceiling, max(base, lastActivityDelay * 1.5))
    }

    private func recordFirstModelActivity(at date: Date) {
        guard firstModelActivityAt == nil else { return }
        firstModelActivityAt = date
        if let modelRequestStartedAt {
            previousFirstActivityDelay = max(0, date.timeIntervalSince(modelRequestStartedAt))
        }
    }

    private func startProviderWatchdog(attempt: Int) {
        providerWatchdogTask?.cancel()
        // On-device MLX generation yields no provider event until the whole
        // prefill and decode return. A cloud stall timeout would therefore
        // cancel a legitimate local turn in the middle of GPU work, and
        // cancellation during chunked prefill is the documented crash-adjacent
        // path on iPad. Local work stays user-cancellable and is never
        // retried as a stalled cloud stream.
        guard configuration.provider.kind != .local else {
            logger.info(
                "providerWatchdogDisabled run=\(runID.uuidString) reason=onDeviceGeneration"
            )
            providerWatchdogTask = nil
            return
        }
        let firstTimeout = Self.firstEventWait(
            base: configuration.providerFirstEventTimeout,
            lastActivityDelay: previousFirstActivityDelay,
            afterSilentTimeout: silentReconnectUsed
        )
        let idleTimeout = configuration.providerStreamIdleTimeout
        let reasoningIdleTimeout = configuration.providerReasoningIdleTimeout
        providerWatchdogTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let timeout = await self.providerWatchdogTimeout(
                    firstTimeout: firstTimeout,
                    idleTimeout: idleTimeout,
                    reasoningIdleTimeout: reasoningIdleTimeout
                )
                let poll = min(0.25, max(0.01, timeout / 4))
                do {
                    try await Task.sleep(for: .seconds(poll))
                } catch {
                    return
                }
                let keepWatching = await self.providerWatchdogFired(
                    attempt: attempt,
                    firstTimeout: firstTimeout,
                    idleTimeout: idleTimeout,
                    reasoningIdleTimeout: reasoningIdleTimeout
                )
                if !keepWatching { return }
            }
        }
    }

    private func providerWatchdogTimeout(
        firstTimeout: TimeInterval,
        idleTimeout: TimeInterval,
        reasoningIdleTimeout: TimeInterval
    ) -> TimeInterval {
        guard providerReceivedFirstEvent else { return firstTimeout }
        return (providerLastEventWasReasoning || providerLastEventWasToolArguments) ? reasoningIdleTimeout : idleTimeout
    }

    private func providerWatchdogFired(
        attempt: Int,
        firstTimeout: TimeInterval,
        idleTimeout: TimeInterval,
        reasoningIdleTimeout: TimeInterval
    ) async -> Bool {
        guard attempt == providerAttemptNumber,
              case .streamingModel = state,
              !providerRetryRequested, !providerFailureClaimed else { return false }
        let timeout = providerReceivedFirstEvent
            ? ((providerLastEventWasReasoning || providerLastEventWasToolArguments) ? reasoningIdleTimeout : idleTimeout)
            : firstTimeout
        let elapsed = Date().timeIntervalSince(providerLastProgressAt)
        guard timeout > 0, elapsed >= timeout else { return true }
        let message = providerReceivedFirstEvent
            ? "Cloud model stream stalled: no \(providerLastEventWasReasoning ? "reasoning progress" : (providerLastEventWasToolArguments ? "tool argument progress" : "event")) for \(Self.durationDescription(timeout))"
            : "Cloud model stream stalled: no first event within \(Self.durationDescription(timeout))"
        let error = AgentEvent.NormalizedError(kind: .network, providerMessage: message)
        // The recovery decision owns the user-visible error and the retry
        // boundary. The stalled consumer is cancelled AFTER the claim so a
        // late EOF/error from it hits the `providerFailureClaimed` fence and
        // cannot double-schedule or double-emit.
        let stalledConsumer = streamTask
        watchdogOwnsFailure = true
        await handleProviderFailure(error, timedOut: true)
        stalledConsumer?.cancel()
        return false
    }

    private func handleProviderFailure(
        _ error: AgentEvent.NormalizedError,
        timedOut: Bool = false
    ) async {
        // Exactly one owner: the first boundary (watchdog poll or stream
        // consumer) claims the failure; every concurrent or late duplicate
        // returns here and touches nothing. cancel() still owns the terminal
        // transition and is never overridden.
        guard !providerFailureClaimed, !cancellationToken.isCancelled,
              case .streamingModel = state else { return }
        providerFailureClaimed = true
        let silentTimeout = timedOut && !providerReceivedFirstEvent
            && configuration.provider.kind != .local
        let safeProviderMessage = safeDiagnostic(error.providerMessage)
        let retryable: Bool = [.network, .server, .rateLimited].contains(error.kind)
        guard retryable else {
            await publishProviderAttempt(status: .failed, reason: error.providerMessage, error: error)
            await emit(.error(error))
            await failRun(message: safeProviderMessage, recoverable: false)
            return
        }
        // The bounded retry path also carries on-device resource failures;
        // name the real layer instead of always blaming a cloud request.
        let providerLabel = configuration.provider.kind == .local ? "On-device model" : "Cloud model"
        guard latestProviderDispatchEnvelope != nil, providerRetryRequest != nil else {
            let message = "\(providerLabel) request failed and no safe dispatch checkpoint is available. \(safeProviderMessage) Re-run the task to try again; no tool was replayed."
            await publishProviderAttempt(status: .failed, reason: message, error: error)
            await emit(.error(error))
            await failRun(message: message, recoverable: true)
            return
        }
        // A SILENT timeout (no first event at all) spends the one silent
        // reconnect this boundary allows; a second silent failure refuses to
        // hang the task on dead air and tells the user the checkpoint keeps
        // completed tool work. Ordinary failures keep the numeric budget.
        guard providerRetryCount < configuration.maxProviderRetries,
              !(silentTimeout && silentReconnectUsed) else {
            let diagnostic = "\(providerLabel) retry budget exhausted after \(providerAttemptNumber) attempt(s). Last cause: \(safeProviderMessage) Safe recovery: resume or re-run from the saved dispatch checkpoint; no tool side effect was replayed."
            await publishProviderAttempt(status: .exhausted, reason: diagnostic, error: error)
            if silentTimeout {
                let message = "The model took too long to respond. Continue from the checkpoint to keep completed tool work."
                await emit(.error(.init(kind: .network, providerMessage: message)))
                await failRun(message: message, recoverable: true)
            } else {
                await emit(.error(error))
                await failRun(message: diagnostic, recoverable: true)
            }
            return
        }
        if silentTimeout { silentReconnectUsed = true }
        providerRetryCount += 1
        let exponential = configuration.providerRetryBaseDelay
            * pow(2, Double(providerRetryCount - 1))
        let bounded = min(configuration.providerRetryMaxDelay, exponential)
        let jitter = bounded * configuration.providerRetryJitterRatio
            * Double.random(in: 0...1)
        providerRetryDelay = min(configuration.providerRetryMaxDelay, bounded + jitter)
        let retryAt = Date().addingTimeInterval(providerRetryDelay)
        let reason = "\(safeProviderMessage) Retrying from the last safe dispatch checkpoint; completed tools will not be replayed."
        await publishProviderAttempt(
            status: .retryScheduled,
            reason: reason,
            error: error,
            nextRetryAt: retryAt
        )
        await publishLiveness(
            phase: .retrying,
            message: reason,
            isRecoverable: true
        )
        streamText = ""
        responseReasoning = ""
        pendingToolBatch.removeAll(keepingCapacity: true)
        modelTurnContinuationRequested = true
        providerRetryRequested = true
    }

    /// A provider-emitted structured tool call whose accumulated wire
    /// arguments were not valid JSON never becomes a `ToolCall` (it is
    /// rejected before construction). Invalid arguments are never recorded or
    /// executed; instead the model gets exactly one bounded correction with
    /// the parse reason, and a second malformed call fails the run honestly.
    private func handleMalformedToolArguments(_ error: AgentEvent.NormalizedError) async {
        guard malformedToolRepairCount == 0 else {
            await publishProviderAttempt(
                status: .failed,
                reason: error.providerMessage,
                error: error
            )
            await failRun(message: error.providerMessage, recoverable: false)
            return
        }
        // One provider response may contain several invalid calls; reject the
        // whole batch as a single correction opportunity.
        guard !malformedToolRepairRequested else { return }
        pendingToolBatch.removeAll(keepingCapacity: true)
        malformedToolRepairCount = 1
        malformedToolRepairRequested = true
        await publishLiveness(
            phase: .resolvingTool,
            message: "Rejected malformed tool arguments before dispatch; requesting one correction",
            isRecoverable: true
        )
    }

    private func continueAfterMalformedToolArguments() {
        pendingToolBatch.removeAll(keepingCapacity: true)
        malformedToolRepairRequested = false
        clearCompletedProviderDispatch()
        messages.append(ConversationMessage(
            role: "system",
            content: "Harness control: the previous structured tool request was rejected before recording or execution because its arguments were malformed. Emit one corrected native tool call with valid JSON, or explain the actionable failure without calling a tool. Do not repeat the invalid payload."
        ))
        modelTurnContinuationRequested = true
    }

    private func safeDiagnostic(_ value: String) -> String {
        String(SecretRedactor.redact(value, secret: credentials.apiKey).prefix(500))
    }

    private static func durationDescription(_ seconds: TimeInterval) -> String {
        if seconds < 1 { return "\(Int(seconds * 1_000))ms" }
        return "\(String(format: "%.1f", seconds))s"
    }

    private func completeRun(stopReason: AgentEvent.StopReason) async {
        // A verification pass that answers with a bare confirmation should
        // not append "CONFIRM" onto the already-sealed draft answer.
        let isConfirmation = didVerifyFinalAnswer
            && streamText.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "CONFIRM"
        if !streamText.isEmpty, !isConfirmation {
            messages.append(ConversationMessage(role: "assistant", content: streamText, reasoningContent: responseReasoning))
        }
        await releaseRunAuthorities()
        await transition(to: .completed(AgentState.CompletionInfo(
            stopReason: stopReason,
            totalInputTokens: totalInputTokens,
            totalOutputTokens: totalOutputTokens
        )))
    }

    private func failRun(message: String, recoverable: Bool) async {
        // The activation is over: revoke this run's outstanding operation
        // authorities so no token outlives the run state that justified it.
        // A resume mints fresh tokens at dispatch.
        await releaseRunAuthorities()
        await transition(to: .failed(AgentState.AgentFailure(
            message: message,
            isRecoverable: recoverable
        )))
    }

    /// Stable machine-readable marker embedded in the checkpoint reason of a
    /// run parked because required background work is outstanding. The app
    /// matches on this prefix to route a dependency completion or a waiting
    /// user message back into the SAME run instead of launching a new one.
    public nonisolated static let dependencyWaitReasonPrefix = "awaiting.finite.job"

    /// Non-empty when required dependencies are outstanding. Nil keeps the
    /// historical immediate completion for runs without a dependency source.
    private func outstandingDependencies() async -> [RunDependencyLabel]? {
        guard let provider = configuration.outstandingDependencies else { return nil }
        let labels = await provider()
        return labels.isEmpty ? nil : labels
    }

    /// Parks the run honestly instead of completing it: seals the visible
    /// answer, writes a recovery checkpoint and transitions to
    /// `checkpointed` with the awaiting-dependency reason. No provider
    /// request remains in flight and no terminal completion is published.
    private func enterDependencyWait(
        _ labels: [RunDependencyLabel],
        stopReason: AgentEvent.StopReason
    ) async {
        // Flush the answer through the same completion channel the ordinary
        // terminal path uses, so the durable transcript keeps the model's
        // final text even though the run stays nonterminal.
        await emit(.completed(.init(stopReason: stopReason)))
        if !streamText.isEmpty {
            messages.append(ConversationMessage(
                role: "assistant", content: streamText, reasoningContent: responseReasoning))
        }
        await releaseRunAuthorities()
        do {
            try await writeCheckpoint()
        } catch {
            await failRun(
                message: "Unable to persist the waiting state for outstanding background work: \(error.localizedDescription)",
                recoverable: true
            )
            return
        }
        let reason = Self.dependencyWaitReasonPrefix + ":"
            + labels.map(\.identifier).joined(separator: ",")
        await transition(to: .checkpointed(AgentState.CheckpointRef(reason: reason)))
    }

    /// Revokes and purges this run's runtime-issued operation authorities.
    private func releaseRunAuthorities() async {
        await runtimeAuthorities.revoke(runID: runID)
        await runtimeAuthorities.purgeExpired()
    }

    private static func isTerminalState(_ state: AgentState) -> Bool {
        switch state {
        case .completed, .failed, .checkpointed:
            true
        default:
            false
        }
    }

    // MARK: Compaction

    /// Compaction is transactional. The rewritten context is installed only
    /// after its durable record committed (same contract as the
    /// `prepareContext` path above), and a failed or oversized compaction
    /// leaves `messages` untouched — the run retries the turn on the original
    /// context instead of silently degrading to a truncated tail.
    private func compactHistory(force: Bool = false) async {
        guard let contextEngine else { return }
        let latestUserID = messages.last(where: { $0.role == "user" })?.id
        let request = CompactionRequest(
            context: ContextRequest(
                messages: messages,
                budget: Self.contextCompressionPolicy(
                    configuration: configuration,
                    messages: messages
                ).budget,
                protection: ContextProtection(
                    messageIDs: latestUserID.map { [$0] } ?? []
                )
            ),
            force: force
        )
        do {
            let result = try await contextEngine.compact(request)
            guard !result.record.sourceMessageIDs.isEmpty else {
                // Honest no-op (nothing to compact or already fits): keep the
                // original context; the retry may still overflow once more
                // and then fail recoverably with the state intact.
                logger.warning(
                    "contextCompactionNoop run=\(runID.uuidString) forced=\(force)"
                )
                return
            }
            let summary = result.messages.first(where: {
                $0.role == "system" && $0.content.contains("Historical summary:")
            })?.content ?? result.messages.first(where: {
                $0.role == "system" && $0.content.hasPrefix("[Context compaction notice]")
            })?.content ?? ""
            if let intelligenceStore {
                try await intelligenceStore.saveCompaction(
                    runID: runID,
                    record: result.record,
                    summary: summary
                )
            }
            messages = result.messages
            latestContextCompaction = result.record
            logger.info(
                "contextCompacted run=\(runID.uuidString) path=overflowRecovery forced=\(force) before=\(result.record.beforeEstimatedTokens) after=\(result.record.afterEstimatedTokens) sources=\(result.record.sourceMessageIDs.count)"
            )
            await sink?.agentRuntime(self, didCompact: result.record)
        } catch {
            // The in-memory context was not modified; the original messages
            // remain the retry basis.
            logger.warning(
                "contextHistoryFallback run=\(runID.uuidString) forced=\(force) error=\(error.localizedDescription)"
            )
        }
    }

    // MARK: Checkpoint persistence

    private func writeCheckpoint() async throws {
        await publishLiveness(
            phase: .persisting,
            message: "Persisting a recovery checkpoint",
            isRecoverable: true
        )
        guard let checkpointStore else {
            await publishLivenessForState(state)
            return
        }
        // streamingModel/executingTool/cancelling downgrade to preparing on
        // disk (replay resumes from the last tool-result boundary).
        let persistedState: AgentState
        switch state {
        case .streamingModel, .executingTool, .cancelling:
            persistedState = .preparing(AgentState.PreparingInfo(
                goal: messages.last(where: { $0.role == "user" })?.content ?? ""
            ))
        case .waitingApproval(var info):
            // The durable approval record must not carry the raw device.act
            // text input (legacy phone.act records included) or any other
            // credential arguments: the live card
            // keeps the exact bytes for the authorized decision, the
            // checkpoint keeps only the scrubbed copy plus the call identity.
            info.toolCall = ToolArgumentSanitizer.sanitizedForPersistence(info.toolCall)
            persistedState = .waitingApproval(info)
        default:
            persistedState = state
        }
        // Do not persist `streamText`: it is an uncommitted fragment from a
        // provider stream that may have been cancelled mid-token. Replaying it
        // as an assistant message loses the real continuation point and makes
        // the model repeat completed work. Committed assistant steps already
        // live in `messages`.
        let checkpointMessages = messages
        let iterationSnapshot = await budgetLedger.snapshot()
        // Pending results cross this boundary as the same bounded projection
        // the live request carried: the durable record must stay
        // byte-identical to what the dispatch envelope digested so a resumed
        // run rebuilds a matching request, and so the first post-tool
        // checkpoint never encodes a full multi-megabyte result twice.
        // A checkpoint is durable evidence: scrub device.act text inputs
        // (legacy phone.act records included) and other credential arguments
        // from its CALL copies (the live dispatch
        // keeps the exact authorized bytes) and remember which call IDs were
        // scrubbed so a resume can never replay redacted input.
        let rawCheckpointCalls = activeProviderPendingCalls.isEmpty
            ? pendingToolCalls : activeProviderPendingCalls
        let scrubbedCallIDs = rawCheckpointCalls
            .filter {
                ToolArgumentSanitizer.containsSensitiveValues(
                    $0.argumentsJSON,
                    toolName: $0.toolName
                )
            }
            .map(\.id)
        let checkpointCalls = rawCheckpointCalls.map(
            ToolArgumentSanitizer.sanitizedForPersistence
        )
        let sensitiveCallIDs = Array(
            Set(scrubbedCallIDs).union(sensitivePendingCallIDs)
        ).sorted()
        let checkpointPagingCallIDs = Set(
            checkpointCalls
                .filter { ToolResultProjection.isPagingPage(toolName: $0.toolName) }
                .map(\.id)
        )
        let checkpointPendingResults = (
            activeProviderPendingCalls.isEmpty ? pendingToolResults : activeProviderPendingResults
        ).map {
            Self.checkpointSafeToolResult(
                $0,
                isPagingPage: checkpointPagingCallIDs.contains($0.callID)
            )
        }
        // Bound exactly as the live request did (boundedReasoning is
        // idempotent), keeping the envelope's reasoning digest reproducible
        // after a restart. Empty stays absent.
        let checkpointReasoning = ToolReplayPlanner.boundedReasoning(
            responseReasoning.isEmpty
                ? providerRetryRequest?.pendingAssistantReasoning
                : responseReasoning
        )
        let checkpoint = AgentCheckpoint(
            runID: runID,
            conversationID: configuration.conversationID,
            state: persistedState,
            messages: checkpointMessages,
            pendingToolCalls: checkpointCalls,
            pendingToolResults: checkpointPendingResults,
            approvals: grants,
            idempotencyKeys: executedIdempotencyKeys,
            conversationMode: configuration.conversationMode,
            contextCompaction: latestContextCompaction,
            parentIterationCount: iterationSnapshot.parent,
            totalIterationCount: iterationSnapshot.total,
            executionLedgerEntries: executionLedger.checkpointRecords(),
            toolLifecycleEntries: toolLifecycleByCallID.values.sorted {
                if $0.updatedAt == $1.updatedAt { return $0.callID < $1.callID }
                return $0.updatedAt < $1.updatedAt
            },
            providerDispatchEnvelope: latestProviderDispatchEnvelope,
            providerDispatchRequest: latestProviderDispatchRequest,
            pendingAssistantReasoning: checkpointReasoning,
            replayedToolPairs: replayableToolHistory.map { pair in
                // Settled provider history is durable evidence too: keep the
                // exact result bytes, scrub only the call's credential
                // arguments.
                var copy = pair
                copy.call = ToolArgumentSanitizer.sanitizedForPersistence(pair.call)
                return copy
            },
            discoveredToolNames: discoveredToolNames.sorted(),
            discoveryPriority: discoveryPriority,
            ownedSystemContextID: ownedSystemContextID,
            sensitiveToolCallIDs: sensitiveCallIDs.isEmpty ? nil : sensitiveCallIDs,
            explicitExecutionMode: configuration.explicitExecutionMode
        )
        let invariantViolations = HarnessInvariantRegistry.validateCheckpoint(checkpoint)
        guard invariantViolations.isEmpty else {
            throw FloeError.validationFailed(
                "Harness checkpoint invariant failed: \(HarnessInvariantRegistry.summary(invariantViolations))"
            )
        }
        try await checkpointStore.save(checkpoint)
        await publishLivenessForState(state)
    }

    private func setToolLifecycle(
        call: ToolCall,
        identity: ChildExecutionIdentity? = nil,
        phase: AgentToolLifecyclePhase,
        authorizationIdentity: String? = nil,
        isSideEffecting: Bool? = nil
    ) {
        let key = runtimeCallKey(call.id, identity: identity)
        let prior = toolLifecycleByCallID[key]
        if let prior {
            guard prior.toolName == call.toolName else {
                logger.error(
                    "toolLifecycleIdentityMismatch run=\(runID.uuidString) call=\(key) expected=\(prior.toolName) actual=\(call.toolName)"
                )
                return
            }
            guard Self.lifecycleOrder(phase) >= Self.lifecycleOrder(prior.phase) else {
                logger.error(
                    "toolLifecyclePhaseRegression run=\(runID.uuidString) call=\(key) from=\(prior.phase.rawValue) to=\(phase.rawValue)"
                )
                return
            }
            if let priorIdentity = prior.authorizationIdentity,
               let authorizationIdentity,
               priorIdentity != authorizationIdentity {
                logger.error(
                    "toolLifecycleAuthorizationChanged run=\(runID.uuidString) call=\(key)"
                )
                return
            }
            if let priorContext = prior.executorContextFingerprint,
               priorContext != executorContextFingerprint(for: call) {
                logger.error(
                    "toolLifecycleExecutorContextChanged run=\(runID.uuidString) call=\(key)"
                )
                return
            }
        }
        toolLifecycleByCallID[key] = AgentToolLifecycleEntry(
            callID: key,
            toolName: call.toolName,
            authorizationIdentity: authorizationIdentity ?? prior?.authorizationIdentity,
            executorContextFingerprint: prior?.executorContextFingerprint
                ?? executorContextFingerprint(for: call),
            // The first captured classification wins: a capability swapped
            // mid-call must not retroactively reclassify an already-running
            // dispatch, and recovery needs the frozen kind when the runner is
            // gone at restart.
            isSideEffecting: prior?.isSideEffecting ?? isSideEffecting,
            phase: phase,
            updatedAt: Date()
        )
        // Keep the checkpoint bounded while retaining every currently pending
        // call and the most recent completed boundaries.
        if toolLifecycleByCallID.count > 64 {
            let pendingIDs = Set(pendingToolCalls.map(\.id))
            let removable = toolLifecycleByCallID.values
                .filter { !pendingIDs.contains($0.callID) && $0.phase == .resultCommitted }
                .sorted { $0.updatedAt < $1.updatedAt }
            for entry in removable.prefix(toolLifecycleByCallID.count - 64) {
                toolLifecycleByCallID.removeValue(forKey: entry.callID)
            }
        }
    }

    private func executorContextFingerprint(for call: ToolCall) -> String {
        let scope: String = switch call.scope {
        case .local: "local"
        case .host(let id): "host:\(id.uuidString)"
        case .hostPath(let id, let path): "hostPath:\(id.uuidString):\(path)"
        }
        let root = configuration.workspaceRootURL?.standardizedFileURL.path ?? "none"
        let ceilings = configuration.allowedWorkspacePaths.sorted().joined(separator: "|")
        let value = "\(scope)\n\(root)\n\(ceilings)"
        return SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func lifecycleOrder(_ phase: AgentToolLifecyclePhase) -> Int {
        switch phase {
        case .recorded: 0
        case .approved: 1
        case .dispatched: 2
        case .resultCommitted: 3
        }
    }

    /// Marker splitting the system envelope into a run-stable, cacheable
    /// prefix and a per-turn volatile suffix; the wire-level definition lives
    /// on ProviderStreamRequest so adapters can find the breakpoint.
    static let liveStateMarker = ProviderStreamRequest.liveStateMarker

    private static func promptAssemblyDigest(
        messages: [(role: String, content: String)],
        descriptors: [ToolCatalog.Descriptor]
    ) -> String {
        var material = messages.map { "\($0.role):\($0.content)" }.joined(separator: "\n")
        material += descriptors.sorted { $0.name < $1.name }.map {
            "\n\($0.name):\($0.authorizationIdentity)"
        }.joined()
        return String(
            SHA256.hash(data: Data(material.utf8))
                .map { String(format: "%02x", $0) }
                .joined()
                .prefix(16)
        )
    }

    /// Diagnostics only: exact ordered schema identity and sizes, no prompt
    /// text and no arguments. The full name list is bounded; a count suffix
    /// keeps a large offer readable.
    private static func toolSchemaOfferDigest(_ schemas: [ToolSchemaDescriptor]) -> String {
        let material = schemas.map {
            "\($0.name)|\($0.parametersJSON.utf8.count)"
        }.joined(separator: "\n")
        return String(FloeDigest.sha256Hex(Data(material.utf8)).prefix(16))
    }

    private static func boundedToolList(_ names: [String], limit: Int = 32) -> String {
        guard !names.isEmpty else { return "-" }
        let shown = names.prefix(max(1, limit))
        let suffix = names.count > shown.count ? ",+\(names.count - shown.count)" : ""
        return shown.joined(separator: ",") + suffix
    }

    private static func dispatchEnvelope(
        request: ProviderStreamRequest,
        conversationMode: ConversationMode
    ) -> ProviderDispatchEnvelope {
        let messageMaterial: String = request.effectiveMessages.map { message -> String in
            let parts = message.content.map { part -> String in
                switch part {
                case .text(let text):
                    return "text:\(text)"
                case .imageData(let mimeType, let base64):
                    return "image:\(mimeType):\(digest(Data(base64.utf8)))"
                case .imageURL(let url):
                    return "imageURL:\(url.absoluteString)"
                }
            }.joined(separator: "|")
            let reasoning = message.reasoningContent.map { "|reasoning:\(digest(Data($0.utf8)))" } ?? ""
            return "\(message.role):\(parts)\(reasoning)"
        }.joined(separator: "\n")
        let schemaMaterial: String = request.toolSchemas.sorted {
            if $0.name != $1.name { return $0.name < $1.name }
            if $0.description != $1.description { return $0.description < $1.description }
            return $0.parametersJSON < $1.parametersJSON
        }.map { schema -> String in
            "\(schema.name)|\(schema.description)|\(schema.parametersJSON)"
        }.joined(separator: "\n")
        return ProviderDispatchEnvelope(
            providerID: request.provider.id,
            providerKind: request.provider.kind.rawValue,
            wireProtocol: request.provider.wireProtocol.rawValue,
            modelID: request.model.id,
            remoteModelID: request.model.remoteModelID,
            conversationMode: conversationMode.rawValue,
            messagesDigest: digest(Data(messageMaterial.utf8)),
            toolSchemasDigest: digest(Data(schemaMaterial.utf8)),
            pendingCallIDs: request.pendingToolCalls.map(\.id),
            pendingResultCallIDs: request.toolResults.map(\.callID),
            reasoningDigest: request.pendingAssistantReasoning.map { digest(Data($0.utf8)) }
        )
    }

    private static func dispatchEnvelopesMatch(
        _ expected: ProviderDispatchEnvelope,
        _ actual: ProviderDispatchEnvelope
    ) -> Bool {
        expected.providerID == actual.providerID
            && expected.providerKind == actual.providerKind
            && expected.wireProtocol == actual.wireProtocol
            && expected.modelID == actual.modelID
            && expected.remoteModelID == actual.remoteModelID
            && expected.conversationMode == actual.conversationMode
            && expected.messagesDigest == actual.messagesDigest
            && expected.toolSchemasDigest == actual.toolSchemasDigest
            && expected.pendingCallIDs == actual.pendingCallIDs
            && expected.pendingResultCallIDs == actual.pendingResultCallIDs
            && expected.reasoningDigest == actual.reasoningDigest
    }

    private func clearCompletedProviderDispatch() {
        latestProviderDispatchEnvelope = nil
        latestProviderDispatchRequest = nil
        restoredProviderDispatchEnvelope = nil
        providerRetryRequest = nil
        activeProviderPendingCalls.removeAll(keepingCapacity: true)
        activeProviderPendingResults.removeAll(keepingCapacity: true)
        providerRetryCount = 0
        silentReconnectUsed = false
        providerAttemptNumber = 0
        providerRetryDelay = 0
        providerRetryRequested = false
    }

    private static func digest(_ data: Data) -> String {
        FloeDigest.sha256Hex(data)
    }

    // MARK: Audit

    private func activateReadTools(toolCall: ToolCall, result: ToolResult) {
        // Parse only this exact native read tool's structured contract, never
        // arbitrary reasoning, fenced code or other tools' summaries.
        if toolCall.toolName == "skill.read", result.status == .ok,
           let rows = try? JSONSerialization.jsonObject(with: Data(result.outputSummary.utf8)) as? [[String: Any]] {
            let names = rows.flatMap { $0["requiredToolNames"] as? [String] ?? [] }
            let selected = names.filter {
                executor.descriptor(named: $0) != nil && (configuration.allowedToolNames?.contains($0) ?? true)
            }
            discoveredToolNames.formUnion(selected)
            discoveryPriority = selected + discoveryPriority.filter { !selected.contains($0) }
            persistDiscoveryIfChanged()
        }
    }

    /// Persist the deferred-schema discovery set when it actually changed, so
    /// later runs in this conversation reopen with the same schemas loaded.
    private func persistDiscoveryIfChanged() {
        guard let discoveryStore else { return }
        let names = discoveredToolNames
        let priority = discoveryPriority
        guard persistedDiscovery?.names != names || persistedDiscovery?.priority != priority else { return }
        persistedDiscovery = (names, priority)
        let conversationID = configuration.conversationID
        Task { try? await discoveryStore.save(conversationID: conversationID, names: names, priority: priority) }
    }

    /// Records the audit entry and reports whether the record actually
    /// persisted. Receipts that claim a durable decision MUST gate on this
    /// result: a missing sink or a failed record means nothing is durable
    /// yet, and the caller must not emit a card-retirement receipt.
    @discardableResult
    private func audit(
        toolCall: ToolCall,
        result: ToolResult,
        decision: String,
        activatesDiscovery: Bool = true
    ) async -> Bool {
        // Parent discovery activation is MAIN-RUN bookkeeping. A delegated
        // child's skill.read must never mutate the parent's discovery state or
        // persist it: the child has its own versioned ChildToolDiscovery
        // state, and the parent only sees what it discovered itself.
        if activatesDiscovery {
            activateReadTools(toolCall: toolCall, result: result)
        }
        guard let auditSink else { return false }
        let entry = AuditEntry(
            sequence: 0, // recomputed by the chain actor
            runID: runID,
            modelRemoteID: configuration.model.remoteModelID,
            toolName: toolCall.toolName,
            target: describe(scope: toolCall.scope),
            policyUsed: policy.policyName,
            decision: decision,
            exitStatus: result.exitStatus,
            outputDigestSHA256: result.outputDigest,
            prevHashSHA256: "",
            entryHashSHA256: ""
        )
        do { try await auditSink.record(entry); return true }
        catch { return false }
    }

    private func describe(scope: ToolScope) -> String {
        switch scope {
        case .local: return "local"
        case .host(let id): return "host:\(id.uuidString)"
        case .hostPath(let id, let path): return "host:\(id.uuidString):\(path)"
        }
    }

    /// Best-effort extraction of a shell command string from tool arguments
    /// for gate evaluation.
    private func extractCommandString(from call: ToolCall) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: call.argumentsJSON) as? [String: Any] else {
            return nil
        }
        for key in ["command", "cmd", "script", "shell"] {
            if let value = object[key] as? String { return value }
        }
        return nil
    }

    private static func approvalScope(for call: ToolCall) -> ApprovalScope {
        switch call.scope {
        case .local:
            return ApprovalScope(toolName: call.toolName, singleUse: true)
        case .host(let hostID):
            return ApprovalScope(toolName: call.toolName, hostID: hostID, singleUse: true)
        case .hostPath(let hostID, let path):
            return ApprovalScope(
                toolName: call.toolName,
                hostID: hostID,
                paths: [path],
                singleUse: true
            )
        }
    }

    private static func bind(_ scope: ApprovalScope, to authorizationIdentity: String) -> ApprovalScope {
        var bound = scope
        bound.toolAuthorizationIdentity = authorizationIdentity
        return bound
    }

    private static func scopePermits(
        _ scope: ApprovalScope,
        call: ToolCall,
        currentAuthorizationIdentity: String
    ) -> Bool {
        guard scope.toolName == call.toolName else { return false }
        if let approvedIdentity = scope.toolAuthorizationIdentity {
            guard approvedIdentity == currentAuthorizationIdentity else { return false }
        } else {
            // Backward-compatible checkpoints may omit the digest. Only
            // compiled tools have stable process authority; dynamic runners
            // must receive a fresh, identity-bound approval after upgrade.
            guard ToolCatalog.descriptor(named: call.toolName) != nil else { return false }
        }
        switch call.scope {
        case .local:
            // Local tools have no host/path scope — path confinement is enforced
            // by WorkspacePathGuard, not ApprovalScope. The approval card's
            // "project" choice carries workspace paths as bookkeeping only, so it
            // must not reject a local grant (otherwise approving a local tool
            // "for this project" fails with a scope mismatch).
            return scope.hostID == nil
        case .host(let hostID):
            return scope.hostID == hostID && scope.paths.isEmpty
        case .hostPath(let hostID, let path):
            // An empty `paths` list means "no path constraint" (see
            // ApprovalScope). FullControlPolicy relies on that to authorize
            // every path on the granted host, so an empty list must pass here
            // rather than be rejected as a scope mismatch.
            return scope.hostID == hostID && (scope.paths.isEmpty || scope.paths.contains(path))
        }
    }

    /// Provider IDs are correlation and authorization identities. Accepting an
    /// empty or repeated ID would merge independent approval/result records.
    private static func hasValidCallIDs(_ calls: [ToolCall]) -> Bool {
        var seen = Set<String>()
        for call in calls {
            guard !call.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(call.id).inserted else {
                return false
            }
        }
        return true
    }

    /// The cross-task history lookup pair. A settled successful result from
    /// either one means the run owes the user a visible follow-up (the answer
    /// or the explicit no-results/unavailable statement), including on cloud
    /// providers whose empty turns otherwise complete as-is.
    static func isConversationHistoryTool(_ name: String) -> Bool {
        name == "conversation.search" || name == "conversation.read"
    }

    private static func contextOutputReservation(limits: ModelLimits) -> Int {
        if let configured = limits.configuredMaxOutputTokens {
            return min(configured, max(1, limits.contextTokens / 2))
        }
        return min(4_096, max(512, limits.contextTokens / 4))
    }

    private static func contextCompressionPolicy(
        configuration: Configuration,
        messages: [ConversationMessage]
    ) -> ContextCompressionPolicy {
        let reservedOutput = contextOutputReservation(limits: configuration.model.limits)
        guard configuration.provider.kind == .local else {
            return .cloud(
                contextWindowTokens: configuration.model.limits.contextTokens,
                reservedOutputTokens: reservedOutput
            )
        }
        let toolSchemaTokens: Int
        if configuration.toolsEnabled && configuration.model.capabilities.contains(.tools) {
            // Keep this estimate aligned with LocalProviderAdapter's actual
            // schema budget (native schemas rendered by the chat template
            // plus the bounded text directory). The largest tier admits at
            // most ~4 800 characters of inventory schemas (~1 600 heuristic
            // tokens) and a ~1 600-character directory; underestimating here
            // overstates the usable window and strands small local models in
            // a compact → overflow loop.
            toolSchemaTokens = 2_000
        } else {
            toolSchemaTokens = 0
        }
        // Inline images are not represented in ConversationMessage.content,
        // so account for them explicitly. This is deliberately conservative;
        // provider-specific token usage will refine later turns.
        let imageTokens = messages.reduce(0) { $0 + $1.images.count * 1_024 }
        return .local(
            contextWindowTokens: configuration.model.limits.contextTokens,
            reservedOutputTokens: reservedOutput,
            toolSchemaTokens: toolSchemaTokens,
            imageTokens: imageTokens
        )
    }

    private static func payloadSize(of event: AgentEvent) -> Int {
        switch event {
        case .textDelta(let delta):
            return delta.text.utf8.count
        case .reasoningSummary(let summary):
            return summary.text.utf8.count
        case .toolRequest(let call):
            return call.argumentsJSON.count + call.toolName.utf8.count
        case .toolResult(let result):
            return result.outputSummary.utf8.count
        case .usage:
            return 64
        case .error(let error):
            return error.providerMessage.utf8.count
        case .completed:
            return 64
        }
    }
}

struct ToolLoopGuardrailDecision {
    var shouldStop: Bool
    var message: String
}

/// Hermes-style per-user-turn guardrails. This deliberately compares
/// canonical arguments and observable results rather than call IDs, which
/// providers commonly regenerate on every retry.
struct ToolLoopGuard {
    private var outcomeCountsInEpoch: [String: Int] = [:]
    private var lastObservationInEpoch: String?
    private var nonretryableRoutesInEpoch: Set<String> = []
    private var blockedNonretryableRouteCounts: [String: Int] = [:]
    /// Whole-turn duplicate detector for catalog enumeration. It only drives
    /// the non-fatal warning: the inventory stays valid for the user turn and
    /// only schemaLoaded flags drift, so a repeat still deserves a hint.
    private var catalogEnumerationCounts: [String: Int] = [:]
    /// Fatal-stop detector for catalog enumeration, scoped to the current
    /// progress epoch. The existing trusted progress boundaries (committed
    /// side-effecting success or explicit wait, pause-resume, checkpoint
    /// restore, accepted steer) reset it; an ordinary different read-only
    /// observation does not. A long productive turn must not fatal merely
    /// because it re-listed the same catalog page twice before doing real
    /// work and once afterwards.
    private var catalogEnumerationCountsSinceProgress: [String: Int] = [:]
    /// Consecutive-failure circuit breaker. Unlike the unchanged-outcome
    /// guard, this tracks a TOOL's failure streak across differing arguments:
    /// a model flailing at one contract (e.g. checklist validation storms)
    /// must stop and re-read the schema instead of guessing new payloads.
    /// Survives progress epochs; resets on that tool's next success.
    private var consecutiveFailuresByTool: [String: Int] = [:]
    private var lastFailureExcerptByTool: [String: String] = [:]
    /// Batch-level non-progress cycle history. The per-route counters above
    /// reset whenever a differing observation lands, so a sequence of two
    /// interleaved unchanged routes (A,B,A,B) never accumulates there. This
    /// records each settled batch's canonical route set and detects trailing
    /// alternating or repeated runs, the equivalent of the reference
    /// implementation's abab_action_cycle signal. Genuine progress clears it.
    private var recentNonProgressBatches: [String] = []
    private var activeActionCycle: String?
    private var actionCycleWarned = false
    private var currentBatchRoutes: Set<String> = []
    private var currentBatchHadProgress = false

    static let failureBreakerThreshold = 3

    mutating func advanceProgressEpoch() {
        clearEpochCounters()
        // Catalog stop budget is progress-scoped, not observation-scoped:
        // only an existing trusted progress boundary opens a fresh window.
        catalogEnumerationCountsSinceProgress.removeAll(keepingCapacity: true)
        resetActionCycle()
    }

    /// Clears only the within-epoch counters. Called when a differing
    /// observation arrives: that is a new fact, but not progress, so the
    /// batch-level cycle history and the catalog progress-epoch stop budget
    /// must survive to catch A,B,A,B alternation and catalog re-listing that
    /// a changing read-only observation would otherwise wash clean.
    private mutating func clearEpochCounters() {
        outcomeCountsInEpoch.removeAll(keepingCapacity: true)
        lastObservationInEpoch = nil
        nonretryableRoutesInEpoch.removeAll(keepingCapacity: true)
        blockedNonretryableRouteCounts.removeAll(keepingCapacity: true)
    }

    private mutating func resetActionCycle() {
        recentNonProgressBatches.removeAll(keepingCapacity: true)
        activeActionCycle = nil
        actionCycleWarned = false
    }

    mutating func beginSettleBatch() {
        currentBatchRoutes.removeAll(keepingCapacity: true)
        currentBatchHadProgress = false
    }

    /// Evaluates one settled provider batch for a repeated or alternating
    /// no-progress cycle. Single-route repeats stay with the per-route
    /// exact-outcome counter; this closes the interleaved gap. Warning first,
    /// stop only when the cycle persists, mirroring the existing guard.
    mutating func endSettleBatch(stopLimit: Int = 3) -> ToolLoopGuardrailDecision? {
        defer {
            currentBatchRoutes.removeAll(keepingCapacity: true)
            currentBatchHadProgress = false
        }
        guard !currentBatchHadProgress else {
            resetActionCycle()
            return nil
        }
        guard !currentBatchRoutes.isEmpty else { return nil }
        let key = currentBatchRoutes.sorted().joined(separator: "\u{001F}")
        recentNonProgressBatches.append(key)
        if recentNonProgressBatches.count > 8 {
            recentNonProgressBatches.removeFirst(recentNonProgressBatches.count - 8)
        }
        let count = recentNonProgressBatches.count
        guard count >= 2 else { return nil }
        let last = recentNonProgressBatches[count - 1]
        let secondLast = recentNonProgressBatches[count - 2]

        if last == secondLast {
            // A repeated multi-call batch escapes the per-route counter when
            // the interleaved route differs each step. Single-call batches
            // are already covered by that counter, so skip them here.
            guard currentBatchRoutes.count >= 2 else { return nil }
            var run = 1
            var index = count - 2
            while index >= 0, recentNonProgressBatches[index] == last {
                run += 1
                index -= 1
            }
            if run >= max(2, stopLimit) {
                return ToolLoopGuardrailDecision(
                    shouldStop: true,
                    message: "The same set of tool routes repeated without new evidence \(run) times. Stop this dead-end route set; preserve the evidence, report the blocker, and choose materially different arguments or a different path."
                )
            }
            if run == 2, stopLimit > 2 {
                return ToolLoopGuardrailDecision(
                    shouldStop: false,
                    message: "This exact set of tool routes already repeated with unchanged outcomes. Different arguments, a different route, or an honest blocker report are valid progress; an unchanged replay is not."
                )
            }
            return nil
        }

        var alternating = 2
        var index = count - 3
        while index >= 0, recentNonProgressBatches[index] == recentNonProgressBatches[index + 2] {
            alternating += 1
            index -= 1
        }
        guard alternating >= 4 else { return nil }
        let stopAt = max(4, stopLimit * 2)
        if alternating >= stopAt {
            activeActionCycle = nil
            actionCycleWarned = false
            return ToolLoopGuardrailDecision(
                shouldStop: true,
                message: "This turn kept alternating between the same two non-progress tool routes (\(alternating) settled batches) without producing new evidence. Stop this dead-end cycle: preserve what is known, report the blocker, and choose a materially different route or answer with the current evidence."
            )
        }
        let episode = secondLast < last
            ? "\(secondLast)\u{001F}\(last)"
            : "\(last)\u{001F}\(secondLast)"
        guard activeActionCycle != episode || !actionCycleWarned else { return nil }
        activeActionCycle = episode
        actionCycleWarned = true
        return ToolLoopGuardrailDecision(
            shouldStop: false,
            message: "This turn is alternating between the same two non-progress tool routes (\(alternating) settled batches) without new evidence. Do not repeat the alternation: change the arguments, choose a materially different route, or stop and report the blocker."
        )
    }

    mutating func blockDecision(for call: ToolCall) -> ToolLoopGuardrailDecision? {
        let route = Self.canonicalRoute(for: call)
        guard nonretryableRoutesInEpoch.contains(route) else { return nil }
        blockedNonretryableRouteCounts[route, default: 0] += 1
        let count = blockedNonretryableRouteCounts[route, default: 0]
        return ToolLoopGuardrailDecision(
            shouldStop: count >= 2,
            message: count >= 2
                ? "This unchanged call already returned a non-retryable failure and was suppressed again. Stop this dead-end route and preserve its evidence."
                : "This unchanged call already returned a non-retryable failure in the current progress epoch. It was not executed again. Change route now by satisfying prerequisites, updating configuration, or using materially different arguments."
        )
    }

    mutating func record(
        call: ToolCall,
        result: ToolResult,
        isSideEffecting: Bool,
        stopLimit: Int = 3,
        countsAsProgress: Bool = true
    ) -> ToolLoopGuardrailDecision? {
        // The batch-level cycle key keeps both the canonical route and the
        // observable outcome, so genuinely changing observations break the
        // pattern instead of being stopped as a stall.
        let batchOutcome = "\(result.status.rawValue)|\(result.outputDigest.isEmpty ? Self.digest(Data(result.outputSummary.utf8)) : result.outputDigest.lowercased())"
        currentBatchRoutes.insert("\(Self.canonicalRoute(for: call))|\(batchOutcome)")
        // Failure streak tracking applies to every tool and argument shape.
        if result.status == .failed {
            let streak = consecutiveFailuresByTool[call.toolName, default: 0] + 1
            consecutiveFailuresByTool[call.toolName] = streak
            lastFailureExcerptByTool[call.toolName] = String(result.outputSummary.prefix(300))
            if streak >= Self.failureBreakerThreshold {
                let excerpt = lastFailureExcerptByTool[call.toolName] ?? ""
                return ToolLoopGuardrailDecision(
                    shouldStop: false,
                    message: "Circuit breaker: '\(call.toolName)' has failed \(streak) times in a row (most recently: \(excerpt)). Do not guess another payload: re-read the tool's schema by exact name with tools.search, map every required argument against the error above, and fix the named problem — or choose a materially different path. If the contract cannot express what you need, report the blocker to the user instead of retrying."
                )
            }
        } else if result.status == .ok {
            // Only a real dispatch clears a failure streak; a synthesized
            // recovery answer explicitly did not execute.
            if countsAsProgress {
                consecutiveFailuresByTool[call.toolName] = 0
                lastFailureExcerptByTool[call.toolName] = nil
            }
        }
        let arguments = Self.canonicalDigest(call.argumentsJSON)
        let observableOutput = result.outputDigest.isEmpty
            ? Self.digest(Data(result.outputSummary.utf8))
            : result.outputDigest.lowercased()

        if result.status == .ok, Self.isCatalogEnumerationTool(call.toolName) {
            let route = "\(call.toolName)|\(arguments)"
            catalogEnumerationCounts[route, default: 0] += 1
            let turnRepeats = catalogEnumerationCounts[route, default: 0]
            catalogEnumerationCountsSinceProgress[route, default: 0] += 1
            let progressEpochRepeats = catalogEnumerationCountsSinceProgress[route, default: 0]
            // Stop only within the current progress epoch. Real committed
            // progress earns a fresh enumeration window, while the whole-turn
            // count still warns because the inventory has not materially
            // changed for this user turn.
            if progressEpochRepeats >= 3 {
                return ToolLoopGuardrailDecision(
                    shouldStop: true,
                    message: "This exact catalog enumeration was already issued \(progressEpochRepeats) times without new committed progress since the last real step. The inventory has not materially changed; reuse the earlier results and load any specific tool schema by exact name with tools.search."
                )
            }
            if turnRepeats >= 2 {
                return ToolLoopGuardrailDecision(
                    shouldStop: false,
                    message: "This exact catalog enumeration was already performed earlier in this turn. Reuse those results; only schemaLoaded flags drift between identical catalog calls. Load a specific schema by exact name with tools.search instead of re-listing."
                )
            }
        }

        let route = "\(call.toolName)|\(arguments)"
        let outcome = "\(result.status.rawValue)|\(observableOutput)"

        // A successful mutation, an explicit wait, or a materially changed
        // observation establishes progress and opens a fresh epoch. This
        // keeps the guard focused on unchanged retries instead of imposing a
        // hidden total-round limit on productive agent work. A synthesized
        // recovery answer is not progress: it was explicitly not executed.
        let isExplicitWait = call.toolName == "wait" || call.toolName.hasSuffix(".wait")
        if countsAsProgress,
           result.status == .ok,
           (isSideEffecting || isExplicitWait) {
            currentBatchHadProgress = true
            advanceProgressEpoch()
            return nil
        }
        let exact = "\(route)|\(outcome)"
        if let previous = lastObservationInEpoch, previous != exact {
            clearEpochCounters()
        }
        lastObservationInEpoch = exact

        if result.status == .failed || result.status == .denied,
           Self.isExplicitlyNonretryable(result.outputSummary) {
            nonretryableRoutesInEpoch.insert(route)
        }

        outcomeCountsInEpoch[exact, default: 0] += 1
        if outcomeCountsInEpoch[exact, default: 0] >= stopLimit {
            return ToolLoopGuardrailDecision(
                shouldStop: true,
                message: "The same tool, canonical arguments, status, and observable result repeated without intervening progress. Stop only this unchanged retry route; preserve the evidence and synthesize or choose materially different arguments."
            )
        }
        if outcomeCountsInEpoch[exact, default: 0] == 2 {
            return ToolLoopGuardrailDecision(
                shouldStop: false,
                message: "This exact tool, canonical argument set, status, and observable result has already repeated. Do not issue the unchanged call again; different arguments or a different error remain valid progress."
            )
        }
        return nil
    }

    static func canonicalRoute(for call: ToolCall) -> String {
        "\(call.toolName)|\(canonicalDigest(call.argumentsJSON))"
    }

    private static let catalogEnumerationTools: Set<String> = [
        "tools.list", "tools.search", "skill.list", "skill.search"
    ]

    private static func isCatalogEnumerationTool(_ name: String) -> Bool {
        catalogEnumerationTools.contains(name)
    }

    private static func isExplicitlyNonretryable(_ summary: String) -> Bool {
        let compact = summary.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\t", with: "")
        return compact.contains(#""retryable":false"#)
            || compact.contains("retryable=false")
            || compact.contains("non-retryable")
            || compact.contains("nonretryable")
    }

    private static func canonicalDigest(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let canonical = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys, .withoutEscapingSlashes]
              ) else {
            return digest(data)
        }
        return digest(canonical)
    }

    private static func digest(_ data: Data) -> String {
        FloeDigest.sha256Hex(data)
    }
}

/// Dispatch-time budget for cross-turn tool-pair replay. Trimming never
/// splits a pair: it produces a bounded copy for one request and bounds the
/// checkpointed at-rest history at graduation, dropping oldest whole pairs
/// only — argument JSON stays wire-valid or the pair falls out completely.
enum ToolReplayPlanner {
    static let defaultMaxPairs = 40
    static let defaultMaxResultBytes = 96 * 1_024
    /// Ceiling for the reasoning excerpt stored with each settled pair.
    /// Thinking-mode providers require a non-empty `reasoning_content`, but a
    /// replayed pair never needs the whole trace; the tail precedes the call.
    static let defaultMaxReasoningBytes = 4 * 1_024

    /// Same truncation strategy as `ContextEngine.pruneToolOutput`: outputs
    /// above 2 KiB keep a 1280-byte head and 640-byte tail around an explicit
    /// marker, with the original byte count and FNV-1a digest recorded.
    /// Conversation envelopes additionally rebuild their metadata head — the
    /// line is prepended so every downstream excerpt (deterministic
    /// summarizer, replay render, tail cut) keeps the IDs and cursor a
    /// follow-up history call needs.
    static func compactResultSummary(_ text: String) -> String {
        guard text.utf8.count > 2_048 else { return text }
        let metadata = ConversationEnvelope.preservedMetadata(in: text)
        let prefix = metadata.map { "\($0)\n" } ?? ""
        return """
        \(prefix)\(text.prefix(1_280))
        [middle of tool output compacted]
        \(text.suffix(640))
        [tool output compacted; originalBytes=\(text.utf8.count); digest=\(stableTextDigest(text))]
        """
    }

    /// Bounds the reasoning excerpt stored with a settled pair or pending
    /// batch without inventing content: nil/empty stay absent (empty
    /// reasoning is rejected on the wire), and overlong traces keep a
    /// byte-exact UTF-8 tail behind an explicit marker. The marker plus a
    /// budget-sized suffix makes the function idempotent, so a checkpointed
    /// excerpt re-applied after a restart reproduces the same bytes and the
    /// same envelope reasoning digest.
    static func boundedReasoning(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        let omissionMarker = "[earlier reasoning omitted]\n"
        // A UTF-8 tail can use one or two bytes less than the budget. Without
        // this guard, re-bounding the excerpt may pull the marker's newline
        // into the tail and duplicate it on every checkpoint/retry.
        if value.hasPrefix(omissionMarker),
           value.utf8.count - omissionMarker.utf8.count <= defaultMaxReasoningBytes {
            return value
        }
        guard value.utf8.count > defaultMaxReasoningBytes else { return value }
        return omissionMarker
            + utf8Suffix(value, maxBytes: defaultMaxReasoningBytes)
    }

    /// The longest whole-scalar suffix of `text` fitting in `maxBytes` UTF-8
    /// bytes. Byte-exact (never character-counted) so multibyte reasoning
    /// stays inside the budget and re-application is a fixed point.
    static func utf8Suffix(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var bytes = 0
        var scalars: [Unicode.Scalar] = []
        for scalar in text.unicodeScalars.reversed() {
            let size = String(scalar).utf8.count
            if bytes + size > maxBytes { break }
            bytes += size
            scalars.append(scalar)
        }
        return String(String.UnicodeScalarView(scalars.reversed()))
    }

    /// Total checkpoint/wire weight of one pair: full argument JSON (never
    /// truncated), the (already compacted) result summary and the stored
    /// reasoning excerpt.
    static func evidenceBytes(of pair: ReplayedToolPair) -> Int {
        pair.call.argumentsJSON.count
            + pair.result.outputSummary.utf8.count
            + (pair.assistantReasoning?.utf8.count ?? 0)
    }

    /// Drops oldest complete pairs until both limits hold. Pair count is
    /// checked first, then total evidence bytes; ordering is preserved. The
    /// byte budget counts arguments as well as results so a single huge-write
    /// pair cannot silently balloon every later checkpoint.
    static func trimToBudget(
        _ pairs: [ReplayedToolPair],
        maxPairs: Int = defaultMaxPairs,
        maxResultBytes: Int = defaultMaxResultBytes
    ) -> [ReplayedToolPair] {
        let pairOverflow = max(0, pairs.count - max(0, maxPairs))
        var kept = pairs.dropFirst(pairOverflow)
        var byteTotal = kept.reduce(0) { $0 + evidenceBytes(of: $1) }
        while byteTotal > max(0, maxResultBytes), let oldest = kept.first {
            byteTotal -= evidenceBytes(of: oldest)
            kept = kept.dropFirst()
        }
        return Array(kept)
    }

    private static func stableTextDigest(_ text: String) -> String {
        var value: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value &*= 1_099_511_628_211
        }
        return String(value, radix: 16)
    }
}
