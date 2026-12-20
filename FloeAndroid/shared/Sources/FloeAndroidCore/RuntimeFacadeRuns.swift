// SPDX-License-Identifier: MPL-2.0
//
// RB-4 RunDomain — ordinary run lifecycle owner + operation-owned delete
// guard + the v3 binder composition (private source candidate; NOT
// compiled, NOT executed, NOT registered).
//
// REPAIR SUCCESSOR (job-047bee7a3eff4941) of the frozen parent lane
// runtime-runs-approvals-source (job-f6772d4de1584403, pure archive
// 6c36124e7860433430c8fc898b19cbc69f6e57a02544c0524e04eda691b1b443,
// 11 files/60 authored tests — archived parent bytes stay immutable).
// Main review MAIN_SOURCE_REVIEW_20261019.json found four finite defects,
// repaired HERE in bounded form (no broad audit, no frozen matrix change):
//   RUN-S1 — the parent CALLED makeService with no declaration anywhere,
//     never inserted into liveServices, never called runAdapter(for:) or
//     tools.registerDelegate(_:for:), and never invoked the bound
//     credential normalizer. The REAL factory now lives in
//     RuntimeFacadeRunAssembly.swift (original ConversationRunService /
//     FloeAgentRuntime construction, original adapter/credentials/policy/
//     gate/executor/context engine, real toolCallNormalizer binding, real
//     SubagentRunner registration), liveServices is populated BEFORE the
//     control-visible handoff (and the unsafe nonisolated exposure is
//     removed: the map is plain actor state), and the missing owned
//     tool/child exact-token accounting (attachTool/detachTool/
//     attachChild/detachChild) is implemented there as well.
//   RUN-S2 — the parent froze bundleOverride but prepared through
//     durable.launches and read history/existence/markings through the
//     ordinary singleton. ONE immutable operational bundle now rides
//     RunOwnership from before the first await through the ORIGINAL
//     prepare, history load, service construction, track projection and
//     every cancel/stop/retire/final write; the ordinary wire refuses a
//     temporary identity structurally; the create-intent post-commit remap
//     keeps the exact owned evidence; temporary launches reuse the hosted
//     identity for the ORIGINAL EphemeralRunLaunchStore validation (RB5
//     T1) and touch no durable table or filesystem location.
//   RUN-S3 — the parent awaited the P8 message feed inline before
//     makeService/launchTaskAttach and the terminal feed inline on the
//     producer path. Both feeds are now dispatched as REAL owned
//     maintenance Tasks with the root+per-conversation lease ACQUIRED
//     before the dispatching await returns (RuntimeFacadeRunAssembly.swift);
//     the delete drain and root retirement wait the exact tokens; live
//     bookkeeping is bounded and pruned at the trusted terminal.
//   RUN-S4 — the parent consumed RunStagedAttachmentAuthority.resolve only
//     and refused every image. The launch path now reserves an exact owned
//     lease per staged handle (typed double-launch refusal), commits the
//     acknowledgement exactly once AFTER the ORIGINAL atomic prepare binds
//     the real message/conversation ids, releases the reservation on any
//     pre-commit failure while PRESERVING the staged bytes, and loads
//     ORIGINAL ConversationImagePart values through the trusted bounded
//     image-loader port (honest typed refusal while unbound; temporary
//     denies images before any IO). See RuntimeFacadeRunIngress.swift for
//     the proposed lease/loader seam handed to Main for reconciliation
//     with job-0f62537568df4d87's final staging authority API.
//
// This is the REAL engine adapter, not a port sketch: every command binds
// the ORIGINAL `ConversationRunService` / `FloeAgentRuntime` /
// `SQLiteRunLaunchStore.prepare` / `SQLiteRunningInputStore` /
// `SQLiteRunStore` durable pages / `SQLiteChildRunStore` /
// `FileCheckpointStore` / `SQLiteWorkspaceStore` task-policy objects. No
// Kotlin agent loop, no new business DB, no manually synthesized
// answerDelta/toolRequest, no fake streamed engine, no invented IDs.
// ConversationCenter is an ORDERING reference only (startRun :3657-3825,
// deferred pipeline :4986-5242/:5351-5461, submitRunningInput :4548-4582,
// promoteToSteer, retry/resume :6196-6295, approval resolve :6510-6545,
// policy update :5995/:7203-7217, track :7296-7366, launchFence
// :1101/:3704/:3726, delete fence :1976/:5926/:5942/:6070,
// stopRunsAndDelete :6106-6176, waitForLaunches :7498-7516 — its 15-second
// timer is NOT mirrored: destructive deletes require REAL quiescence per
// the RB3 admission and Main's CH-R2 correction).
//
// Ownership model (Main RB1/RB3/RB4 rulings):
// * A run is owned by the trusted root/epoch + conversation/run, NEVER by
//   an Activity/Compose/destination lifetime. Ordinary navigation, archive
//   and background do NOT cancel a run; only explicit run.cancel,
//   conversation delete (through `RunDomainDeletionLifecycle`) or real
//   generation retirement close owned producers.
// * Real `Task` wrappers own the work: one launch Task (blocking
//   `startPrepared`/`resumePrepared`) plus one per-run track Task
//   (`events()` subscription + bounded durable-window refresh + live-pump
//   ingest) — implemented in RuntimeFacadeRunEvents.swift. Cancellation
//   closes the ACTUAL producer through the runtime cancel cascade
//   (children/tools included), never merely a UI poller.
// * `RuntimeOwnedWorkRegistry` is the real drain gate. `.run`
//   (ownerID=runID) attaches BEFORE the first await of actual work;
//   `.tool` (ownerID=provider callID) attaches at the runtime's
//   toolLifecycle .requested and detaches at .finished; `.childRun`
//   (ownerID=childRunID) attaches when the graph first shows the child
//   non-terminal and detaches at its terminal. Detach happens ONLY at real
//   completion / final writes — never on caller cancellation, UI teardown
//   or a timeout. A registry refusal (saturation/epoch fence) is handled
//   CONSERVATIVELY (launch refused pre-effect; mid-run tool saturation
//   raises a degraded block that keeps a later delete from under-counting).
//   The `.conversation` kind belongs to the vault/RB3 composition, not to
//   the drain itself (the delete job already occupies a real mailbox slot;
//   root retirement keeps the GLOBAL counts gate — reviewed RB1).
// * Deletion quiescence implements Main CH-R2/CH-R3 exactly: REAL
//   per-conversation owned-token mapping with exact-token
//   `RuntimeOwnedWorkRegistry.isAttached(_:)` proof and an explicit
//   conversationID+epoch report; unrelated conversation B's live work never
//   blocks deletion A and is never cancelled by it; the deleting guard is
//   operation-owned (fence issue/validate + finish/abort/commit release at
//   every exit); an old abort cannot clear a newer guard; after an abort
//   the surviving conversation becomes launchable again once the aborted
//   operation's real work settled.
// * C0/C1 cancellation windows are truthful:
//     C0 (before the atomic prepare commits): provable no-effect — no
//        durable row; typed refusal; nothing detached early;
//     C1 (after the commit, before/after service handoff): the
//        conversation/run/user-message rows ARE durable; the failed launch
//        stage is marked through the ORIGINAL runStore state CAS plus
//        durable status/terminal events, remains observable through
//        snapshot/event.poll, and owned tokens detach only after those
//        final writes. A lost process boundary is never claimed
//        failed/no-effect; the durable rows are reconciled via run.retry.
// * Native process death: the reviewed RB1 bootstrap recovery already
//   marks durable interrupted runs/children/transient inputs through the
//   ORIGINAL store APIs. This package resurrects NO old Task: after
//   restart the ownership maps are empty, the durable thread tells the
//   truth, and run.retry reopens the ORIGINAL run through the checkpoint
//   identity check + bounded durable-history fallback.
//
// Temporary seam (RB5 job-21ee86c6798b4e20): `start(query:…bundleOverride:)`
// accepts an EXPLICIT immutable `RunPersistenceBundle` (the ORIGINAL
// Ephemeral* stores) plus the frozen temporary identity BEFORE the first
// await; RB5's temp.start pipeline composes this same actor through its
// lifecycle ports. The WIRE handlers for run.start/run.startTask carry the
// durable ordinary bundle only: a temporary presentation through the
// ordinary wire surface is structurally impossible, and goal mode without
// an intelligence store, vault normalizer rules per the ORIGINAL
// temporary policy (nil normalizer ONLY for temporary — ordinary never
// launches without the bound vault-backed normalizer), and the
// intelligence feed hooks NEVER fire from a temporary bundle.
import Foundation
import FloeBrowser
import GRDB
import FloeCore
import FloeModels
import FloeProviders
import FloeTools
import FloePersistence
import FloeAgentRuntime
import FloeSecurity

// MARK: - Conversation revision port (RB3-owned digest authority)

/// Host-bound full-row revision reader. The trusted host glue binds this to
/// `ConversationRowRevision.digest(db:conversationID:)` (floe.conversation-
/// row.v1, Main settled) over the ONE owner `DatabaseManager` — the same
/// injection point through which the RB3 domain already receives
/// `database:` (Main integration/API reconciliation note). This package
/// never re-implements the canonical digest and never reads a second DB.
public protocol RunConversationRevisionReading: Sendable {
    /// The opaque full-row digest, or nil when the row is absent.
    func digest(conversationID: UUID) async throws -> String?
    /// True when the row exists AND is an ordinary (non-Notes,
    /// non-temporary-persistent — purpose 'ordinary') conversation. Purpose
    /// violations answer exactly like absence (RB3 indistinguishability).
    func ordinaryExists(conversationID: UUID) async throws -> Bool
    /// G06 Notes (additive, defaulted): the row's REAL durable purpose, or nil
    /// when the row is absent. Only the purpose-aware Notes launch uses this;
    /// the ordinary wire keeps proving `ordinaryExists` exactly as before.
    func purpose(of conversationID: UUID) async throws -> ConversationPurpose?
}

public extension RunConversationRevisionReading {
    /// Honest default for a reader that predates the Notes purpose port: an
    /// unknown purpose can never authorize a Notes launch.
    func purpose(of conversationID: UUID) async throws -> ConversationPurpose? { nil }
}

// MARK: - Components

/// Everything one generation's run domain composes: the trusted ingress
/// context, the ORIGINAL durable store bundle, the original checkpoint
/// store, the reviewed RB1 pumps, and the honest dependency ports. An
/// unregistered port is never a silent noop — the typed admission rules
/// refuse the affected command family before any effect.
public struct RunDomainComponents: Sendable {
    public var context: RunIngressContext
    public var durable: RunPersistenceBundle
    public var checkpoints: any CheckpointStore
    public var modelStore: ModelConfigurationStore
    public var workspaceStore: SQLiteWorkspaceStore
    /// Effects channel (reviewed `FacadeEffectPump`, per generation).
    /// prepared/started are the NON-terminal live stages appended BEFORE
    /// the command's single terminal; terminal results ride the SAME
    /// `effect.poll` route (no parallel receipt store).
    public var effects: FacadeEffectPump
    /// Reviewed `FacadeEventPump`. The `event.poll` binder key stays owned
    /// by RB1; this package feeds its durable windows and live consumers.
    public var events: FacadeEventPump
    /// Reviewed `FacadeContentReader`, per generation, for oversized
    /// snapshot text continuation handles.
    public var content: FacadeContentReader
    public var conversationRevisions: any RunConversationRevisionReading
    /// Ordinary vault-backed credential-argument normalizer. Composition
    /// target: vault-07 `AndroidCredentialVault.joinRuntimeOwnership(
    /// database:identity:ownedWork:gateway:now:)` + the overlay mirror
    /// `CredentialArgumentNormalizer` (constructor names consumed for
    /// compatible handoff; the MAIN-QUALIFIED body wins — this source stage
    /// never marks the real normalizer ready). Unbound => ordinary launches
    /// refuse with needsConfiguration{normalizerUnbound} BEFORE effects.
    public var credentialNormalizer: (any RunCredentialArgumentNormalizing)?
    /// Attachment lane (job-0f62537568df4d87): exact owned staged-lease
    /// resolution consumed ONLY through the original atomic prepare (the
    /// sole atomic attachment insertion/normalization with real
    /// message/conversation ids stays inside
    /// `SQLiteRunLaunchStore.prepare`). Unbound => any staged handle in a
    /// launch payload is refused pre-prepare; unknown lease typed; never
    /// auto-send, never binary JSON, never a fabricated AttachmentRef.
    public var stagedAttachments: (any RunStagedAttachmentAuthority)?
    /// RUN-S4 repair: trusted bounded image loader (the attachment lane
    /// owns the staged bytes and the app-private IO). Unbound => image
    /// handles are refused BEFORE any staged IO; bound => ORIGINAL
    /// ConversationImagePart values are loaded from validated bounded
    /// staged data for the selected model's effective vision route.
    public var stagedImages: (any RunStagedImageLoading)?
    /// RB6 skill/MCP registry binding for `run.skillcancel`.
    public var toolCancellation: (any RunOwnedToolCancellation)?
    /// Trusted ownership proof for OPTIONAL environment/job roles.
    public var environmentProof: (any RunEnvironmentOwnershipProving)?
    /// RB3b personalization/memory processor (P8 hooks, exact-once at the
    /// real sites below).
    public var intelligenceFeed: (any RunIntelligencePostCommitFeeding)?
    /// Optional ORIGINAL live-personalization seam (P8). nil keeps the
    /// service's own no-personalization semantics (a constructor default,
    /// not a fabricated ready state).
    public var personalizationProvider:
        (@Sendable () async throws -> LivePersonalizationSnapshot)?
    /// Test/qualification seam: the ORIGINAL `ProviderAdapterFactory` is the
    /// production adapter source; a host may inject a controlled stream
    /// factory for behavior tests (NEVER a production fallback path).
    public var adapterFactoryOverride:
        (@Sendable (ProviderProfile) -> any ProviderAdapter)?
    /// Run-scoped tool registry. `.shared` in production; isolated
    /// instances in tests so registrations never leak across cases.
    public var registry: ToolRunnerRegistry
    /// goal-core batch (additive, default nil): the ORIGINAL shared
    /// `app_settings` store, read ONLY for the `agent.semanticContextCompaction`
    /// key by the manual `conversation.compact` lane (original default TRUE;
    /// unbound/unreadable keeps the original default — never a fabricated
    /// off-switch or a parallel settings source).
    public var settings: (any SettingsStore)?
    /// G06 Notes (additive, default nil): the Notes assistant runtime port.
    /// Bound by the composition root to the ONE process-wide
    /// `NotesAssistantDomain`. Unbound => a Notes launch refuses
    /// `needsConfiguration{notesRuntimeUnbound}` BEFORE any effect; ordinary
    /// and temporary launches never consult it.
    public var notesRuntime: (any NotesRunRuntimeProviding)?
    /// G07.3B (additive, default nil): the scheduling service's terminal
    /// hook. Retirement calls it exactly once per real top-level ordinary run
    /// so the durable occurrence ledger settles and `.afterSuccess`
    /// dependents are enqueued only for a clean successful upstream run.
    /// Unbound leaves every previous behavior byte-identical.
    public var scheduleCompletion: (any G073ScheduleCompletionRecording)?
    /// The ACTUAL generation-owned artifact directory
    /// (`<owned root>/FloeAgent`) that visual evidence must be read from.
    /// Android composition binds it from the live `G02OwnedStoreCluster`
    /// identity; nil keeps the original iOS Application Support behavior for
    /// hosts that never supply an owned root. It is never model-supplied and
    /// never a temporary/HOME fallback.
    public var artifactRootURL: URL?
    /// G09-R2 (additive, default nil): resolves the READ-ONLY task-context
    /// notes for the run's system message — the media projects the user
    /// explicitly connected to this exact task. The notes are reference data,
    /// never permission: the ceiling, runtime authority and native binding
    /// CAS are unchanged. nil keeps every previous launch byte-identical.
    public var mediaTaskContext: (@Sendable (UUID) async -> [String])?
    /// The generation's original execution target domain, shared with settings and shell routing.
    public var executionTargets: C02ExecutionTargetProduction.Components?
    /// G03-R4 (additive, default nil): the durable required-dependency edges
    /// for a run. The parked-dependency continuation reads ONLY these rows —
    /// the checkpoint's own state is a replay boundary (often `preparing`),
    /// never the dependency truth. Unbound keeps every pre-existing behavior
    /// byte-identical and makes an automatic resume refuse as unverified.
    public var runDependencyEdges: (any RunDependencyEdgeReading)?
    /// G03-R4 (additive, default nil): CAS commit for the explicit Stop of a
    /// PARKED run. It transitions `runs.state` checkpointed→cancelled only if
    /// the row still belongs to the conversation and still holds the expected
    /// state, so a Stop can never overwrite a resume that committed first.
    public var commitParkedRunStop: (@Sendable (UUID, UUID, String) async -> Bool)?
    /// Additive typed variant (default nil): the SAME parked-stop writer, but
    /// in one transaction it re-proves the captured run incarnation and
    /// appends the self-checking stop settlement row. Production binds it to
    /// `G02ParkedRunStopCommitter.commitTyped`; when nil, the legacy closure
    /// above preserves the old plain-row behavior (and no typed proof).
    public var commitParkedRunStopSettlement:
        (@Sendable (UUID, UUID, String, RunIncarnation?, Int?) async
            -> RunStopSettlementCommitResult)?
    /// G03-R4 (additive, default nil): cooperative cancellation of the exact
    /// pending dependency jobs of THIS run after its explicit Stop. The third
    /// argument is the durable pending-edge job set (never "every job of the
    /// run"). Requests only: the original service keeps each job nonterminal
    /// until its processor acknowledges. nil leaves jobs untouched.
    public var cancelParkedRunJobs: (@Sendable (UUID, UUID, [UUID]) async -> [UUID])?
    /// G03-R4 (additive, default nil): REAL App-host foreground admission for
    /// the AUTOMATIC resume of a parked run. An automatic resume dispatches
    /// provider/tool work with no UI action, so it must first obtain the
    /// ORIGINAL RunForegroundController lease through the trusted host lane.
    /// Unbound refuses honestly (`.foregroundUnavailable`): the run stays
    /// parked with its data and an explicit Continue may retry.
    public var runForegroundAdmission: (any RunForegroundAdmissionPort)?

    public init(context: RunIngressContext,
                durable: RunPersistenceBundle,
                checkpoints: any CheckpointStore,
                modelStore: ModelConfigurationStore,
                workspaceStore: SQLiteWorkspaceStore,
                effects: FacadeEffectPump,
                events: FacadeEventPump,
                content: FacadeContentReader,
                conversationRevisions: any RunConversationRevisionReading,
                credentialNormalizer: (any RunCredentialArgumentNormalizing)?,
                stagedAttachments: (any RunStagedAttachmentAuthority)?,
                stagedImages: (any RunStagedImageLoading)? = nil,
                toolCancellation: (any RunOwnedToolCancellation)?,
                environmentProof: (any RunEnvironmentOwnershipProving)?,
                intelligenceFeed: (any RunIntelligencePostCommitFeeding)?,
                personalizationProvider:
                    (@Sendable () async throws -> LivePersonalizationSnapshot)?,
                adapterFactoryOverride:
                    (@Sendable (ProviderProfile) -> any ProviderAdapter)? = nil,
                registry: ToolRunnerRegistry = .shared,
                settings: (any SettingsStore)? = nil,
                notesRuntime: (any NotesRunRuntimeProviding)? = nil,
                scheduleCompletion: (any G073ScheduleCompletionRecording)? = nil,
                artifactRootURL: URL? = nil,
                mediaTaskContext: (@Sendable (UUID) async -> [String])? = nil,
                executionTargets: C02ExecutionTargetProduction.Components? = nil,
                runDependencyEdges: (any RunDependencyEdgeReading)? = nil,
                commitParkedRunStop: (@Sendable (UUID, UUID, String) async -> Bool)? = nil,
                commitParkedRunStopSettlement:
                    (@Sendable (UUID, UUID, String, RunIncarnation?, Int?) async
                        -> RunStopSettlementCommitResult)? = nil,
                cancelParkedRunJobs: (@Sendable (UUID, UUID, [UUID]) async -> [UUID])? = nil,
                runForegroundAdmission: (any RunForegroundAdmissionPort)? = nil) {
        self.context = context
        self.durable = durable
        self.checkpoints = checkpoints
        self.modelStore = modelStore
        self.workspaceStore = workspaceStore
        self.effects = effects
        self.events = events
        self.content = content
        self.conversationRevisions = conversationRevisions
        self.credentialNormalizer = credentialNormalizer
        self.stagedAttachments = stagedAttachments
        self.stagedImages = stagedImages
        self.toolCancellation = toolCancellation
        self.environmentProof = environmentProof
        self.intelligenceFeed = intelligenceFeed
        self.personalizationProvider = personalizationProvider
        self.adapterFactoryOverride = adapterFactoryOverride
        self.registry = registry
        self.settings = settings
        self.notesRuntime = notesRuntime
        self.scheduleCompletion = scheduleCompletion
        self.artifactRootURL = artifactRootURL
        self.mediaTaskContext = mediaTaskContext
        self.executionTargets = executionTargets
        self.runDependencyEdges = runDependencyEdges
        self.commitParkedRunStop = commitParkedRunStop
        self.commitParkedRunStopSettlement = commitParkedRunStopSettlement
        self.cancelParkedRunJobs = cancelParkedRunJobs
        self.runForegroundAdmission = runForegroundAdmission
    }
}

// MARK: - Ownership records

public enum RunLaunchPhase: String, Sendable, Equatable {
    case admitting        // ingress/fence stage; no durable row yet (C0)
    case prepared         // original prepare committed (C1 begins)
    case handedOff        // service + launch/track Tasks live; producer running
    case terminating      // real close requested; awaiting actual settlement
    case retired          // final writes done; every exact token detached
}

/// One facade-owned run projection. Mutable ONLY through the domain actor;
/// the Task/actor references live in the parallel `liveServices` map so the
/// struct itself stays value-typed.
struct WorkspaceApprovalLaunchProof: Sendable, Equatable {
    let workspaceID: UUID
    let rootURL: URL
    let allowedPaths: [String]
    let rootHandle: WorkspaceApprovalRootHandle

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspaceID == rhs.workspaceID && lhs.rootURL == rhs.rootURL &&
            lhs.allowedPaths == rhs.allowedPaths && lhs.rootHandle === rhs.rootHandle
    }
}

/// The exact runtime-configured root retained during service assembly. This
/// is not approval authority: retry remains terminal until C1 commits and an
/// independent active-run workspace readback promotes it to a proof.
struct WorkspaceApprovalLaunchCandidate: Sendable, Equatable {
    let workspaceID: UUID
    let rootURL: URL
    let allowedPaths: [String]
    let rootHandle: WorkspaceApprovalRootHandle

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspaceID == rhs.workspaceID && lhs.rootURL == rhs.rootURL &&
            lhs.allowedPaths == rhs.allowedPaths && lhs.rootHandle === rhs.rootHandle
    }

    func promote(current: (workspaceID: UUID, conversationID: UUID, rootURL: URL)?,
                 conversationID: UUID) -> WorkspaceApprovalLaunchProof? {
        guard let current, current.conversationID == conversationID, current.workspaceID == workspaceID,
              current.rootURL.standardizedFileURL == rootURL.standardizedFileURL,
              rootHandle.matches(root: current.rootURL) else { return nil }
        return WorkspaceApprovalLaunchProof(workspaceID: current.workspaceID, rootURL: rootURL,
                                            allowedPaths: allowedPaths, rootHandle: rootHandle)
    }
}

public struct RunOwnership: Sendable, Equatable {
    /// Unlike a scoped launch fence, this identifies one admission instance.
    let instanceID: UUID
    public var conversationID: UUID
    public var runID: UUID
    public var epoch: UInt64
    public var identity: RunExecutionIdentity
    public var phase: RunLaunchPhase
    /// The IMMUTABLE operational bundle this run executes against (store
    /// protocols + identity), frozen BEFORE the first await and carried
    /// through every stage — the ordinary singleton is never a fallback
    /// for a supplied temporary bundle (RUN-S2 repair).
    public var bundle: RunPersistenceBundle
    /// The scoped launch fence token frozen before the first await. A
    /// failed stage after invalidation must stay observable and NEVER
    /// resurrect the old route.
    public var launchToken: LaunchEpochFence.Token
    /// Durable activation proof of THIS incarnation (launch marker or the
    /// committed `userResume` marker). `run.cancel` compares it with the
    /// incarnation captured from the same authority so an old cancel can
    /// never mark or close a newer incarnation of the same run id. Nil is
    /// honest for a RAM-only temporary launch and for legacy runs with no
    /// activation marker; such a run can still be stopped, but no typed
    /// settlement is minted.
    public var incarnation: RunIncarnation?
    /// The command receipt whose stream carries this launch's
    /// prepared/started stages (appended BEFORE the command terminal).
    public var commandReceipt: String?
    public var preparedEffectEmitted: Bool
    public var startedEffectEmitted: Bool
    public var cancelRequested: Bool
    /// Owned-work exact tokens, keyed by kind raw value (+ ":" + provider
    /// call identity for tool/child entries).
    public var ownedTokens: [String: RuntimeOwnedWorkToken]
    /// Children observed non-terminal; pending their durable terminal.
    public var pendingChildRunIDs: Set<UUID>
    /// The live projection consumer attached for this run (RB1 pump token).
    public var consumerToken: RuntimeLiveConsumerToken?
    /// Tool/child attach saturation: conservative delete/drain blocking
    /// until the run REALLY retires (never an under-counted quiescence).
    public var degradedToolAccounting: Bool
    public var intelligenceUserMessageFed: Bool
    public var intelligenceTerminalFed: Bool
    /// The EXACT admitted environment identity for this launch (nil when the
    /// host requested none). Kept immutable through handoff/cancel/retire and
    /// forwarded to the ORIGINAL runtime Configuration — an accepted proof is
    /// never silently dropped to nil/default.
    public var environmentID: String?
    /// The EXACT admitted job identity (nil when not requested).
    public var jobID: String?
    // Display proof only, captured from the actual runtime configuration;
    // never a grant or a replacement for the workspace guard.
    var workspaceApprovalProof: WorkspaceApprovalLaunchProof?
    var workspaceApprovalCandidate: WorkspaceApprovalLaunchCandidate?
    // Exact target+run pin resolved for this service, never a model label.
    var shellApprovalTarget: C02ResolvedExecutionTarget?
    var scheduleApprovalEnvironmentID: String?
    var scheduleApprovalContextCaptured: Bool

    public init(conversationID: UUID, runID: UUID, epoch: UInt64,
                identity: RunExecutionIdentity,
                launchToken: LaunchEpochFence.Token,
                bundle: RunPersistenceBundle) {
        self.instanceID = UUID()
        self.conversationID = conversationID
        self.runID = runID
        self.epoch = epoch
        self.identity = identity
        self.phase = .admitting
        self.launchToken = launchToken
        self.incarnation = nil
        self.commandReceipt = nil
        self.preparedEffectEmitted = false
        self.startedEffectEmitted = false
        self.cancelRequested = false
        self.ownedTokens = [:]
        self.pendingChildRunIDs = []
        self.consumerToken = nil
        self.degradedToolAccounting = false
        self.intelligenceUserMessageFed = false
        self.intelligenceTerminalFed = false
        self.environmentID = nil
        self.jobID = nil
        self.workspaceApprovalProof = nil
        self.workspaceApprovalCandidate = nil
        self.shellApprovalTarget = nil
        self.scheduleApprovalEnvironmentID = nil
        self.scheduleApprovalContextCaptured = false
        self.bundle = bundle
    }

    /// Value equality covers the owned projection only; the operational
    /// bundle is implied by (runID, epoch) identity — the stores are
    /// reference-typed protocols and are never compared.
    public static func == (lhs: RunOwnership, rhs: RunOwnership) -> Bool {
        lhs.instanceID == rhs.instanceID
            && lhs.conversationID == rhs.conversationID
            && lhs.runID == rhs.runID
            && lhs.epoch == rhs.epoch
            && lhs.identity == rhs.identity
            && lhs.phase == rhs.phase
            && lhs.launchToken == rhs.launchToken
            && lhs.incarnation == rhs.incarnation
            && lhs.commandReceipt == rhs.commandReceipt
            && lhs.preparedEffectEmitted == rhs.preparedEffectEmitted
            && lhs.startedEffectEmitted == rhs.startedEffectEmitted
            && lhs.cancelRequested == rhs.cancelRequested
            && lhs.ownedTokens == rhs.ownedTokens
            && lhs.pendingChildRunIDs == rhs.pendingChildRunIDs
            && lhs.consumerToken == rhs.consumerToken
            && lhs.degradedToolAccounting == rhs.degradedToolAccounting
            && lhs.intelligenceUserMessageFed == rhs.intelligenceUserMessageFed
            && lhs.intelligenceTerminalFed == rhs.intelligenceTerminalFed
            && lhs.environmentID == rhs.environmentID
            && lhs.jobID == rhs.jobID
            && lhs.workspaceApprovalProof == rhs.workspaceApprovalProof
            && lhs.workspaceApprovalCandidate == rhs.workspaceApprovalCandidate
            && lhs.shellApprovalTarget == rhs.shellApprovalTarget
            && lhs.scheduleApprovalEnvironmentID == rhs.scheduleApprovalEnvironmentID
            && lhs.scheduleApprovalContextCaptured == rhs.scheduleApprovalContextCaptured
    }
}

/// Operation-owned global admission-fence identity (privacy-clear port).
public struct GlobalAdmissionFenceToken: Sendable, Equatable {
    public var epoch: UInt64
    public var generation: UInt64
    public init(epoch: UInt64, generation: UInt64) {
        self.epoch = epoch
        self.generation = generation
    }
}

/// Operation-owned deleting-guard registration (RB3-repair CH-R3 exact
/// API). The authorityReceipt is a REAL reviewed RB1 owned-work receipt
/// (`work:v1:` …) minted at begin and detached only at settlement; the
/// deletion drain never waits on or reports its own fence receipt (no
/// self-count deadlock).
struct DeleteGuardState: Sendable {
    let fence: ConversationDeletionFence
    let generation: UInt64
    let authorityToken: RuntimeOwnedWorkToken
}

// MARK: - Parsed envelope

/// The re-read of an ALREADY-validated v3 envelope inside an async
/// processor. BridgeV3 owns structural validation; this only extracts the
/// stable identity fields, never re-parsing authority.
public struct RunCommandEnvelope: Sendable {
    public var taskID: UUID?
    public var runID: UUID?
    public var environmentID: UUID?
    public var jobID: UUID?
    public var revision: (resourceID: String, version: String)?
    public var grantID: String?
    public var payloadValue: SettingsDomainV1.JSONValue?

    public init(object: [String: Any]) {
        if let owner = object["owner"] as? [String: Any] {
            taskID = (owner["taskID"] as? String).flatMap(UUID.init(uuidString:))
            runID = (owner["runID"] as? String).flatMap(UUID.init(uuidString:))
            environmentID = (owner["environmentID"] as? String).flatMap(UUID.init(uuidString:))
            jobID = (owner["jobID"] as? String).flatMap(UUID.init(uuidString:))
        }
        if let revisionObject = object["revision"] as? [String: Any],
           let resourceID = revisionObject["resourceID"] as? String,
           let version = revisionObject["version"] as? String {
            revision = (resourceID, version)
        }
        grantID = object["grantID"] as? String
        if let payload = object["payload"],
           JSONSerialization.isValidJSONObject(payload),
           let data = try? JSONSerialization.data(withJSONObject: payload) {
            payloadValue = SettingsDomainV1.JSONValue.decode(data)
        }
    }

    public enum ExtractionError: Error { case shape }

    public func requireTask() throws -> UUID {
        guard let taskID else { throw RunDomainError(.invalidState, .payloadInvalid) }
        return taskID
    }

    public func requireTaskAndRun() throws -> OwnerIdentity {
        guard let taskID, let runID else {
            throw RunDomainError(.invalidState, .payloadInvalid)
        }
        return OwnerIdentity(taskID: taskID, runID: runID,
                             environmentID: environmentID, jobID: jobID)
    }

    /// Revision CAS against the CURRENTLY computed opaque version. The
    /// envelope grammar already proved both members non-blank.
    public func revisionMatches(resourceID expectedResource: String,
                                version expectedVersion: String) throws {
        guard let revision else {
            throw RunDomainError(.staleRevision, .revisionAbsent)
        }
        guard revision.resourceID == expectedResource,
              revision.version == expectedVersion else {
            throw RunDomainError(.staleRevision, .revisionMismatch)
        }
    }
}

// MARK: - The run domain actor

/// One instance per accepted generation epoch (NOT MainActor, NOT an
/// Android Looper). Synchronous JNI threads never call it directly; the
/// reviewed mailbox dispatches processor Tasks onto the cooperative pool.
public actor FacadeRunDomain {
    /// States that may legally be cancelled/retried (the ORIGINAL durable
    /// AgentState.name vocabulary).
    public static let activeRunStates: Set<String> = [
        "preparing", "streamingModel", "waitingApproval", "executingTool",
        "compacting", "paused", "interrupted", "verifying", "cancelling",
    ]
    static let terminalRunStates: Set<String> = [
        "completed", "failed", "checkpointed", "idle",
    ]
    /// Canonical durable cause of a user-stopped PARKED run. It is the same
    /// key the runtime uses for an ordinary stop and the App localizer maps it
    /// to "Stopped". A stopped run stays `checkpointed` (Android has no
    /// `cancelled` run state); this reason is the durable fence that keeps
    /// late dependency callbacks from resuming it automatically.
    public nonisolated static let parkedUserStopReason =
        "runtime.agent_runtime.the_task_was_stopped_by_you"

    // Short-lived ordinary wire admission, not a service-lifetime lock.
    // A second start is allowed once the first start returns, even while
    // its service is still live (the original parallel-run contract).
    // goal-core batch: internal (was private) so the same-actor control
    // lanes (`plan.accept` admission, `goal.confirm` / `conversation.compact`
    // quiescence proofs) can observe it; nothing widens its mutation sites.
    internal var ordinaryWireAdmissions: Set<UUID> = []

    /// G06 Notes: short-lived per-conversation launch admission so one
    /// assistant turn cannot interleave with another. Same lifetime discipline
    /// as the ordinary reservation (released when the launch pipeline returns,
    /// never held for a service lifetime), and it participates in NO ordinary
    /// wire command.
    internal var notesAdmissions: Set<UUID> = []

    // MARK: goal-core batch state (2026-10-21, job-7efd60bb51d14f02)

    /// ONE shared per-conversation manual-compaction reservation, mirrored
    /// from the ORIGINAL `ConversationCenter.compactingConversations` and
    /// participating in EVERY real run launch admission (`start(query:)`
    /// step 1 + the step-6 pre-commit re-check): a launch never commits past
    /// an in-flight compaction and a compaction never starts against a
    /// quiescent-but-launching thread. Actor-synchronous insert/remove at
    /// the guarded boundaries; the durable writer transaction re-proves the
    /// live-launch + timeline assertions on commit.
    internal var compactingConversations: Set<UUID> = []
    /// Ordinary goal-mode runs THIS generation handed off — the dispatch
    /// gate for the original post-run evidence review/continuation lane
    /// (temporary/chat/plan runs never enter; pruned at retirement).
    internal var goalModeRuns: Set<UUID> = []
    /// The RUN-FROZEN provider/model assembly per handed-off ordinary run.
    /// The post-run review + continuation use THIS identity — never a
    /// silently later default/config. Cleared at real retirement
    /// (process-bounded, matching the original in-memory lifecycle; durable
    /// goals survive and the user re-launches instead of an auto-resume —
    /// original restart semantics preserved).
    internal var frozenRoutes: [UUID: RunModelAssembly.ResolvedPair] = [:]
    /// The ORIGINAL single-flight map for the post-run lane
    /// (`goalContinuationReservations`, ConversationCenter:1085): one live
    /// review/continuation per goal identity in this generation. A late or
    /// parallel settle cannot double-commit or double-launch; the durable
    /// re-read + CAS back the proof.
    internal var goalContinuationReservations: [UUID: GoalContinuationReservation] = [:]
    /// Real owned review/maintenance Task handles keyed by conversation
    /// (delete drain + root retirement reach them; dropped exactly at real
    /// handler return).
    internal var goalReviewTasks: [UUID: [UUID: Task<Void, Never>]] = [:]
    /// Exact `.conversation`-kind registry leases for the goal-review lane
    /// (receipt-keyed per conversation, like `feedLeases` for P8; the drain
    /// waits these to real completion — no detach-on-cancel false quiescence).
    internal var goalReviewLeases: [UUID: [String: RuntimeOwnedWorkToken]] = [:]
    /// post-run stop wiring (Main review 2026-10-21): exact work handle per
    /// COMPLETED run whose review is live, so the existing `run.cancel`
    /// reaches it after the service lifetime retired (the review is a
    /// separate conversation-owned Task).
    internal var goalReviewWorkByRun: [UUID: GoalReviewWorkHandle] = [:]
    /// Synchronously-set invalidation permits: once the user's explicit
    /// Stop marks a review run, the lane refuses at every post-await
    /// boundary (CAS + continuation admission + the continuation launch's
    /// own step-1/step-6 fence re-checks) instead of racing the Stop.
    /// Cleared only at REAL review settlement.
    internal var goalReviewStops: Set<UUID> = []
    /// Exact `.conversation`-kind registry leases for the queued-input
    /// drain lane (G04R2 queue-input repair; receipt-keyed per conversation
    /// like `goalReviewLeases` — the delete drain and root shutdown wait
    /// these to real completion, never a timer).
    internal var queueDrainLeases: [UUID: [String: RuntimeOwnedWorkToken]] = [:]
    /// Conversations with an IN-FLIGHT drain lane (actor-synchronous
    /// single-flight — the registry itself mints a fresh token per attach
    /// and does NOT dedupe by ownerID). A terminal that arrives while the
    /// lane is mid-await coalesces into [queueDrainRecheck] instead of
    /// dispatching a second lane.
    internal var queueDrainActive: Set<UUID> = []
    /// Coalesced pending wakeups: a real terminal dispatched the drain
    /// while this conversation's lane was in flight. The lane consumes the
    /// flag AFTER a successful launch+receipt (continuing under the SAME
    /// lease) and re-checks sibling liveness before claiming the next row.
    /// C05 repair (the captured queued-message retirement failure): every
    /// OTHER lane exit (refusal-restored, live-sibling deferral, store
    /// failure, no-rows, bound) HONORS a parked flag by re-dispatching ONE
    /// bounded follow-up lane through the original dispatch gate instead of
    /// dropping it — dropping stranded the queue forever when the parked
    /// terminal belonged to the conversation's last run (the fast loopback
    /// follow-up settled while the lane was mid-await, the lane then exited
    /// on a refusal and the coalesced wakeup was silently removed).
    internal var queueDrainRecheck: Set<UUID> = []
    /// C09 QREV-01/02 — coalesced-park settle-duty anchor per conversation
    /// (Main lifecycle correction: ONLY an actual active-lane park is ever
    /// written, so the entries are bounded by live owned lanes; nil-anchor
    /// behavior stays byte-identical to the frozen baseline). The park
    /// records the parking terminal's anchor so the honoring re-dispatch
    /// publishes the settle fact where the host's CURRENT watch reads; a
    /// direct attach SUBSUMES the stale duty (its own chain covers the
    /// conversation from then on). Lease-rejection paths write NOTHING here
    /// (no consuming lane could exist — the counters are the honest record,
    /// no IO is invented after a rejected lease, the host watch ends
    /// through its existing lifecycle and the next real chain self-heals).
    /// Lifecycle metadata ONLY — never queue authority (the authoritative
    /// pages stay the truth) and never a second execution or user turn.
    internal var queueDrainDuties: [UUID: UUID] = [:]
    /// C09 QREV-03c — honesty-floor counters for the settle publication
    /// (asserted by regressions N4–N6). NOT the recovery path: recovery is
    /// the degraded-window → `resyncRequired` → host authoritative reconcile.
    internal var queueSettleStats = QueueSettleStats()
    /// The stateless invalidation vocabulary word. MUST stay byte-equal to
    /// the Kotlin host's `QUEUE_SETTLE_REASON`. Never a `state` member —
    /// this fact renders nothing and never transitions run state.
    internal static let queueSettleReason = "queueSettled"
    /// Generous PROGRESS cap for the settle-window materialization (64
    /// pages = 12,800 events): a valid multi-page terminal-tail backlog
    /// pages through while the watermark advances. This is headroom, NOT a
    /// correctness bound; exhaustion degrades honestly into the same host
    /// resync path, never a timer.
    internal static let queueSettleMaterializationPageBound = 64
    /// C05 repair — committed-run proof for the queued-input drain. The
    /// ORIGINAL launch pipeline refuses AFTER the atomic prepare in closed
    /// landings (`cancelledBeforeStart` after the post-prepare cancel/fence
    /// re-check, `serviceAssemblyFailed` after the step-8 construction
    /// throw); BOTH keep the committed user turn durable and mark the run
    /// failed. The drain must retire its claimed row against that real
    /// committed run identity instead of restoring the row (restoring
    /// strands a row whose exact text is ALREADY persisted and re-persists
    /// the SAME user turn on the next drain — the observed
    /// persisted-as-user-but-row-queued device state). Keyed ONLY by the
    /// internal `queuedInputProofID` the drain passes for its claimed row
    /// (default nil keeps the wire grammar and every historical in-process
    /// caller byte-unchanged; same trusted-internal precedent as
    /// `capturedLaunch`/`preResolvedAttachments`); written ONLY in the
    /// post-prepare landings, removed by the lane on read. A pre-prepare
    /// refusal never writes here (provable C0 no-effect), so an entry is
    /// the durable proof that the row's content became a user turn.
    internal var postCommitRefusedLaunches: [UUID: UUID] = [:]

    public let epoch: UInt64
    internal let components: RunDomainComponents
    internal let ingress: RunCredentialResolver
    internal let assembly: RunModelAssembly
    internal let tools: RunToolAssembly
    internal let automaticReasoningEffortCoordinator = AutomaticReasoningEffortCoordinator()

    internal var owners: [UUID: RunOwnership] = [:]
    // Global generation avoids unbounded per-run tombstones and ABA after an
    // owner is removed. Exhaustion permanently disables snapshot proof.
    private var stopOwnershipGeneration: UInt64 = 0
    private var stopOwnershipGenerationExhausted = false

    func bumpStopOwnershipStamp() {
        guard !stopOwnershipGenerationExhausted else { return }
        if stopOwnershipGeneration == UInt64.max {
            stopOwnershipGenerationExhausted = true
        } else {
            stopOwnershipGeneration += 1
        }
    }

    func stopOwnershipStamp(runID: UUID) -> UInt64? {
        guard !stopOwnershipGenerationExhausted else { return nil }
        return stopOwnershipGeneration
    }
    private var workspaceApprovalReceipts = WorkspaceApprovalReceiptStore()
    internal var conversationRuns: [UUID: Set<UUID>] = [:]
    internal var deleteGuards: [UUID: DeleteGuardState] = [:]
    internal var guardCounter: UInt64 = 0
    internal var globalFence: GlobalAdmissionFenceToken?
    internal var globalFenceCounter: UInt64 = 0
    /// True after `beginGenerationRetirement`: new admissions refuse,
    /// already-owned producers settle through the real drain.
    internal var retirementFenced = false
    /// The scoped launch fence — RB4-owned runtime state reached by the
    /// conversation lane ONLY through `RunDomainDeletionLifecycle`.
    internal var launchFence = LaunchEpochFence()
    /// The LIVE original service per facade-owned run, populated BEFORE the
    /// control-visible handoff and cleared at retirement. Plain actor
    /// state: every access runs on the domain actor (the unsafe
    /// nonisolated exposure of the parent is removed — RUN-S1 repair).
    internal var liveServices: [UUID: ConversationRunService] = [:]
    /// Snapshot continuation handles owned by (run, conversation, epoch).
    internal var contentHandles: [String: (runID: UUID, conversationID: UUID,
                                           epoch: UInt64, snapshotRequestID: UUID?)] = [:]
    internal var contentHandleOrder: [String] = []
    internal var lastObservedState: [UUID: String] = [:]
    /// P8 feed operation leases: per-conversation exact tokens held until
    /// the REAL handler returns (Main P8 correction). Kind is the registry's
    /// `.conversation`; the per-conversation delete drain includes these.
    internal var feedLeases: [UUID: [String: RuntimeOwnedWorkToken]] = [:]
    // G04 non-run file/editor operations share the ORIGINAL conversation
    // fence and owned-work registry, while retaining their own cancellation.
    internal var workspaceOperationLeases: [UUID: [String: G04WorkspaceOwnedOperation]] = [:]
    // Snapshot only at a deletion fence, never one history entry per read
    // chunk/keystroke. Cleared at exact fence settlement.
    internal var workspaceDrainEvidence: [UUID: [RuntimeOwnedWorkToken]] = [:]
    internal var feedTerminalsDone: Set<UUID> = []
    /// Run ids THIS domain retired in the current generation (bounded
    /// bookkeeping so a late cancel for a just-retired run answers
    /// `alreadyRequested` instead of a misleading `runMissing`).
    internal var retiredRuns: [UUID] = []
    internal var retiredRunSet: Set<UUID> = []
    /// Bounded per-conversation evidence windows drained by delete guards
    /// and the root drain (RUN-S3 repair; pruned by `pruneFeedBookkeeping`).
    internal var feedEvidence: [UUID: [RuntimeOwnedWorkToken]] = [:]
    internal var drainEvidence: [UUID: [RuntimeOwnedWorkToken]] = [:]
    internal var feedStats = (delivered: 0, fenceSkipped: 0, saturatedSkipped: 0)
    /// In-flight owned feed maintenance Tasks keyed by run (RUN-S3 repair):
    /// handles are dropped by the completion hook; the delete drain and
    /// root shutdown wait the exact LEASE tokens in `feedLeases`, never a
    /// timer, and a caller cancel never detaches them.
    internal var feedMaintenanceTasks: [UUID: [UUID: Task<Void, Never>]] = [:]
    /// G03-R4 parked-dependency continuations. A trusted dependency callback
    /// and the user's explicit Stop are mutually exclusive per run: both the
    /// resume admission and the stop CAS check these sets around every
    /// suspension, so a late/duplicate callback can never revive a stopped
    /// run and a Stop can never clobber a resume that already committed.
    internal var resumingDependencyRuns: Set<UUID> = []
    internal var stoppingDependencyRuns: Set<UUID> = []
    internal var dependencyRunsWaitingForLinux: Set<UUID> = []

    public init(components: RunDomainComponents) {
        self.epoch = components.context.epoch
        self.components = components
        self.ingress = RunCredentialResolver()
        self.assembly = RunModelAssembly(configurationStore: components.modelStore,
                                         credentials: ingress)
        self.tools = RunToolAssembly(registry: components.registry,
                                     runners: SubagentRunnerRegistry())
    }

    func runAdapter(for provider: ProviderProfile) -> any ProviderAdapter {
        components.adapterFactoryOverride?(provider)
            ?? ProviderAdapterFactory().adapter(for: provider)
    }

    internal var durable: RunPersistenceBundle { components.durable }

    // MARK: Guard/fence helpers

    func requireNoGuard(conversationID: UUID) throws {
        if retirementFenced {
            throw RunDomainError(.sessionFenced, .generationRetired)
        }
        if globalFence != nil {
            throw RunDomainError(.sessionFenced, .deletingGuarded)
        }
        if deleteGuards[conversationID] != nil {
            throw RunDomainError(.sessionFenced, .deletingGuarded)
        }
    }

    /// CH-R3 (successor API): registering a guard bumps a per-conversation
    /// guard generation and invalidates the conversation's launch scope, so
    /// NEW launches are refused and every in-flight launch re-checks its
    /// token at its own boundaries (native :3726/:5010/:5045 parity).
    /// BEGIN IS ATOMIC: either the exact operation guard registers (with a
    /// REAL RB1 authority receipt) or nothing happens — a rejection never
    /// leaves a half-registered guard.
    func beginDeleteGuard(conversationID: UUID, epoch expectedEpoch: UInt64,
                          operationID: UUID) async throws
        -> ConversationDeletionFence {
        guard expectedEpoch == epoch else {
            throw ConversationDeletionLifecycleFailure.epochMismatch
        }
        guard deleteGuards[conversationID] == nil else {
            throw ConversationDeletionLifecycleFailure.fenceHeld
        }
        let ownerID = conversationID.uuidString + ":delete:" + operationID.uuidString
        guard case .attached(let authorityToken) = RuntimeOwnedWorkRegistry.shared.attach(
            epoch: epoch, kind: .conversation, ownerID: ownerID) else {
            throw ConversationDeletionLifecycleFailure.ownerUnavailable("admissionFenced")
        }
        let fence = ConversationDeletionFence(conversationID: conversationID,
                                              epoch: epoch,
                                              operationID: operationID,
                                              authorityReceipt: authorityToken.receipt)
        guardCounter &+= 1
        deleteGuards[conversationID] = DeleteGuardState(
            fence: fence, generation: guardCounter, authorityToken: authorityToken)
        workspaceDrainEvidence[conversationID] = workspaceOperationLeases[conversationID]?
            .values.map(\.token) ?? []
        cancelG04WorkspaceOperations(conversationID: conversationID)
        launchFence.invalidate(scope: conversationID)
        return fence
    }

    /// Settlement shared by abort/commit. ONLY the exact current fence's
    /// guard clears; old or foreign tokens answer `.alreadySettled` /
    /// `.refusedForeignToken` and can NEVER clear a newer guard. The fence
    /// authority token itself detaches at settlement (the operation is
    /// over); target owned-work tokens detach only at REAL completion —
    /// settlement here never releases outstanding I/O.
    private func settleFence(_ fence: ConversationDeletionFence,
                             committed: Bool) -> ConversationDeletionFenceSettlement {
        guard let state = deleteGuards[fence.conversationID] else {
            if retirementFenced {
                // The owning generation retired (shutdown/restart): the
                // authority is unavailable in THIS process. Durable queues
                // remain recoverable; never pretend a settlement.
                return .unavailable("generationRetired")
            }
            return .alreadySettled
        }
        guard state.fence == fence else {
            return .refusedForeignToken
        }
        deleteGuards[fence.conversationID] = nil
        workspaceDrainEvidence[fence.conversationID] = nil
        RuntimeOwnedWorkRegistry.shared.detach(state.authorityToken)
        if committed {
            // Post-DB-commit cleanup for the removed conversation: any
            // residual bookkeeping maps must not outlive the row.
            for runID in conversationRuns[fence.conversationID] ?? [] {
                bumpStopOwnershipStamp()
                owners[runID] = nil
                lastObservedState[runID] = nil
            }
            conversationRuns[fence.conversationID] = nil
            feedEvidence[fence.conversationID] = nil
            drainEvidence[fence.conversationID] = nil
        }
        return .released
    }

    func abortDeleteGuard(_ fence: ConversationDeletionFence)
        -> ConversationDeletionFenceSettlement {
        settleFence(fence, committed: false)
    }

    func commitDeleteGuard(_ fence: ConversationDeletionFence)
        -> ConversationDeletionFenceSettlement {
        settleFence(fence, committed: true)
    }

    func fenceGuardState(_ conversationID: UUID) -> DeleteGuardState? {
        deleteGuards[conversationID]
    }

    // MARK: Global launch admission fence (privacy.history.clear port)

    /// Operation/conversation-free GLOBAL fence for the privacy-clear lane
    /// (job-c61a08d0162544ce): fences NEW launches (start/retry/steer-
    /// promote paths) while an enumerated history clear snapshots and
    /// recounts. Identity is the same generation-counter discipline as the
    /// per-conversation guard: a stale finish/abort can never clear a newer
    /// fence, refusal paths leave FUTURE ordinary launches usable once the
    /// real pending work settled, and there is NO timeout detach — pending
    /// in-flight launches are AWAITED to their real C0/C1 settlements first.
    /// Unrelated conversations' live runs are never cancelled by this fence
    /// (only the enumerated targets go through `RunDomainDeletionLifecycle`).
    /// BEGIN IS EXCLUSIVE (Main privacy-lane correction): while ANY fence is
    /// held a second begin refuses typed `duplicateInFlight` and the
    /// existing owner's token is left untouched — never replaced or
    /// invalidated across two facades.
    func beginGlobalAdmissionFence(expectedEpoch: UInt64) throws
        -> GlobalAdmissionFenceToken {
        guard expectedEpoch == epoch else {
            throw RunDomainError(.sessionFenced, .generationRetired)
        }
        // The retirement global block is DISTINCT and stays fenced: a new
        // operation fence never begins under a retired generation.
        guard !retirementFenced else {
            throw RunDomainError(.sessionFenced, .generationRetired)
        }
        guard globalFence == nil else {
            throw RunDomainError(.duplicateInFlight, .launchAlreadyInFlight)
        }
        globalFenceCounter &+= 1
        let token = GlobalAdmissionFenceToken(epoch: epoch,
                                              generation: globalFenceCounter)
        globalFence = token
        cancelG04WorkspaceOperations()
        return token
    }

    /// True only for the CURRENT holder. Abort/commit of an old token is a
    /// classified false — it can never clear a newer fence (same rule as
    /// CH-R3 conversation guards, elevated to the global scope).
    @discardableResult
    func finishGlobalAdmissionFence(_ token: GlobalAdmissionFenceToken,
                                    committed: Bool) -> Bool {
        guard globalFence == token else { return false }
        globalFence = nil
        _ = committed // both exits release admission; commit/clear differ
                      // in the CALLER's durable steps, not in fence state.
        return true
    }

    func isGlobalAdmissionFencedNow() -> Bool { globalFence != nil }

    /// Real pending-launch quiescence for the fenced admission: launches in
    /// `.admitting`/`.prepared` (no live service yet) must reach their
    /// honest C0 refusal or C1 durable settlement BEFORE a privacy snapshot
    /// claims the run set is stable. Live `.handedOff` runs keep running
    /// unless individually drained — this function never cancels anything.
    /// No timer release: cancellation of the waiting caller keeps ownership
    /// intact and the fence stays held for the caller to finish/abort.
    func awaitPendingLaunchesSettled(expectedEpoch: UInt64) async throws {
        guard expectedEpoch == epoch else {
            throw RunDomainError(.sessionFenced, .generationRetired)
        }
        while true {
            let pending = owners.values.filter {
                $0.phase == .admitting || $0.phase == .prepared
            }
            if pending.isEmpty { return }
            if Task.isCancelled {
                throw RunDomainError(.sessionFenced, .generationRetired)
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Count of facade-owned live runs EXCLUDING the enumerated drain set —
    /// the privacy lane reports this honestly (it does NOT cancel unrelated
    /// ordinary runs for modelConfiguration.clear or history.clear).
    func liveRunCount(excluding conversationIDs: Set<UUID>) -> Int {
        owners.values.filter {
            ($0.phase == .handedOff || $0.phase == .terminating)
                && !conversationIDs.contains($0.conversationID)
        }.count
    }

    func issueFence(_ conversationID: UUID) -> LaunchEpochFence.Token {
        launchFence.issue(scope: conversationID)
    }

    func fenceIsValid(_ token: LaunchEpochFence.Token) -> Bool {
        launchFence.isValid(token)
    }

    // MARK: Ownership helpers

    func register(_ ownership: RunOwnership) {
        bumpStopOwnershipStamp()
        owners[ownership.runID] = ownership
        conversationRuns[ownership.conversationID, default: []].insert(ownership.runID)
        if retiredRunSet.remove(ownership.runID) != nil {
            retiredRuns.removeAll { $0 == ownership.runID }
        }
    }

    func unregister(_ ownership: RunOwnership) {
        workspaceApprovalReceipts.retire(runID: ownership.runID)
        G073ScheduleApprovalGate.shared.retire(run: ownership.runID)
        G04BrowserTabApprovalGate.shared.retire(run: ownership.runID)
        G04BrowserInteractionApprovalGate.shared.retire(run: ownership.runID)
        bumpStopOwnershipStamp()
        owners[ownership.runID] = nil
        conversationRuns[ownership.conversationID]?.remove(ownership.runID)
        liveServices[ownership.runID] = nil
    }

    func ownership(runID: UUID) -> RunOwnership? { owners[runID] }

    /// Capture before suspension: a scoped launch token alone can be reused.
    enum StopOwnerCapture: Sendable, Equatable {
        case absent(stamp: UInt64)
        case owner(instance: UUID, epoch: UInt64, token: LaunchEpochFence.Token)
        case unavailable
    }

    func captureStopOwner(runID: UUID) -> StopOwnerCapture {
        guard !retirementFenced else { return .unavailable }
        if let owner = owners[runID] {
            return .owner(instance: owner.instanceID, epoch: owner.epoch,
                          token: owner.launchToken)
        }
        guard let stamp = stopOwnershipStamp(runID: runID) else { return .unavailable }
        return .absent(stamp: stamp)
    }

    func stopOwnerMatches(_ capture: StopOwnerCapture, runID: UUID) -> Bool {
        guard !retirementFenced else { return false }
        switch (capture, owners[runID]) {
        case (.absent(let stamp), nil):
            return stopOwnershipStamp(runID: runID) == stamp
        case (.owner(let instance, let expectedEpoch, let token), .some(let owner)):
            return owner.instanceID == instance && owner.epoch == expectedEpoch
                && expectedEpoch == epoch && owner.launchToken == token
        default:
            return false
        }
    }

    func owners(conversationID: UUID) -> [RunOwnership] {
        (conversationRuns[conversationID] ?? []).compactMap { owners[$0] }
    }

    func liveService(_ runID: UUID) -> ConversationRunService? { liveServices[runID] }

    // MARK: - Actual in-memory approval grant ownership (privacy adapter)

    /// Bounded snapshot of the ACTUAL in-memory approval grants across every
    /// live run service THIS domain owns. There is no second grant store:
    /// the runtimes' arrays are the only truth. Repeated uses of one reusable
    /// grant appear several times per runtime; the ownership combiner
    /// collapses them to ONE canonical record per id (the frozen
    /// ApprovalGrantStore semantics) and fails typed when one id carries
    /// conflicting metadata, so counts and canonical streams are never
    /// inflated and conflicting owners are never silently chosen.
    func approvalGrantsSnapshot() async throws -> [ApprovalGrant] {
        var owners: [(ownerID: String, grants: [ApprovalGrant])] = []
        owners.reserveCapacity(liveServices.count)
        for (runID, service) in liveServices {
            owners.append((ownerID: runID.uuidString,
                           grants: await service.approvalGrantsSnapshot()))
        }
        return try PrivacyRuntimeGrantOwnership.combine(owners: owners)
    }

    /// Revokes EVERY occurrence of one grant id across this domain's live
    /// runtimes (a reused grant can sit in one runtime several times). Runs
    /// that finished between the privacy snapshot and this revocation no
    /// longer own the grant — the state is already gone, which the port
    /// reports as a plain miss. Returns total occurrences removed.
    func revokeApprovalGrant(id: UUID) async -> Int {
        var removed = 0
        for (_, service) in liveServices {
            removed += await service.revokeApprovalGrant(id: id)
        }
        return removed
    }

    // MARK: - Temporary lane (RB5 successor) explicit owned-run dispatch
    // (narrow additive surface; ordinary wire behavior is untouched)

    /// The temporary session's explicit cancel dispatch for ONE owned run
    /// launched through `start(query:…bundleOverride:)` (RB5 T5). It
    /// dispatches the ORIGINAL `ConversationRunService.cancel()` for a live
    /// service, or marks the queued launch honestly; the run owner detaches
    /// its RB1 owned-work tokens ONLY after its REAL final writes — never
    /// here, never on a timeout, never for a foreign identity.
    public func dispatchTemporaryRunCancel(runID: UUID) async {
        if let service = liveServices[runID] {
            await service.cancel()
        } else {
            _ = await markLaunchCancelRequested(runID)
        }
    }

    /// Honest live-ownership observation for one temporary run id (status
    /// only — never a fence; the synchronous navigation gate is).
    public func hasLiveTemporaryRun(runID: UUID) -> Bool {
        liveServices[runID] != nil
    }

    /// Trusted ordinary wire-launch CAS, executed inside the original
    /// launch writer before configuration or launch effects. This does not
    /// prohibit multiple live services on an already established task.
    static func verifyExistingLaunchRow(db: Database, row: Row?,
                                        conversationID: UUID,
                                        expectedRevision: String,
                                        expectedActivationProof: String? = nil,
                                        expectedPurpose: String = "ordinary") throws {
        // The ORIGINAL ordinary entry keeps the exact `purpose == 'ordinary'`
        // proof (default argument). A Notes launch passes its own exact
        // purpose; a row of any other purpose answers exactly like absence and
        // is never retagged.
        guard let row, (row["purpose"] as String?) == expectedPurpose else {
            throw RunDomainError(.notFound, .conversationMissing)
        }
        guard ConversationRowRevision.digest(of: row) == expectedRevision else {
            throw RunDomainError(.staleRevision, .revisionMismatch)
        }
        if let expectedActivationProof {
            guard try RunActivationIdentity.current(db: db, conversationID: conversationID)
                == expectedActivationProof else {
                throw RunDomainError(.staleRevision, .revisionMismatch)
            }
        }
    }

    // MARK: - run.start / run.startTask

    /// The single launch pipeline. `conversationTitle` is used only by the
    /// create-intent path (run.startTask). `bundleOverride` is the RB5
    /// temporary seam; the wire handlers never pass it.
    /// goal-core batch internal threading (defaults preserve EVERY existing
    /// launch call site byte-for-byte):
    /// * `messageRole` — the ORIGINAL `RunLaunchStore` role vocabulary
    ///   (`user` | `goalContinuation`). Only the trusted in-process goal
    ///   continuation task passes `goalContinuation`; wire handlers never
    ///   accept a role from the envelope (the launch grammar is unchanged).
    /// * `atomicIntelligence` — the C1 post-digest-CAS commit hook
    ///   (`plan.accept` accepted plan + optional goal; structured
    ///   `goalDefinition` goal row). Requires the ordinary bundle, an
    ///   existing conversation with the digest CAS, and the durable
    ///   `AtomicIntelligenceRunLaunchStore`; anything else refuses BEFORE any
    ///   effect (no knowingly non-atomic approximation, temporary launches
    ///   structurally cannot carry durable intelligence).
    /// * `capturedLaunch` — the RUN-FROZEN assembly pair for the in-process
    ///   goal continuation. The frozen identity is used as-is (never a
    ///   silently re-resolved later default/config); every durable
    ///   is_enabled/FK proof still re-runs inside the original prepare.
    /// * `continuationStopPermit` — ONLY the in-process goal continuation
    ///   passes its parent completed run id: the user's explicit Stop for
    ///   that parent (post-run stop wiring) sets a synchronous stop permit
    ///   that revokes the continuation admission. The pipeline re-checks the
    ///   permit at the step-1 fence admission AND at the step-6 FINAL
    ///   pre-prepare boundary, so a Stop that lands while the continuation
    ///   was between awaits refuses before any durable effect; a Stop that
    ///   lands AFTER the prepare committed simply loses the race honestly
    ///   (the continuation is then a real same-activation run — never
    ///   silently killed, and its parent's completed history is never
    ///   rewritten). Wire handlers never pass this parameter.
    /// * `queuedInputProofID` — ONLY the in-process queued-input drain
    ///   passes its claimed row id (C05 queue-retirement repair; default
    ///   nil keeps every wire and historical in-process call site
    ///   byte-unchanged). When the pipeline refuses AFTER the atomic
    ///   prepare committed — the `cancelledBeforeStart` landing and the two
    ///   step-8 `serviceAssemblyFailed` landings, which keep the committed
    ///   user turn durable and mark the run failed — the committed run id
    ///   is recorded under this key so the drain retires the row against
    ///   that real abandoned run instead of re-queuing persisted content.
    public func start(query: RunStartQuery,
                      conversationTitle: String = "",
                      receipt: String?,
                      conversationID: UUID?,
                      bundleOverride: RunPersistenceBundle? = nil,
                      expectedConversationRevision: String? = nil,
                      messageRole: String = "user",
                      atomicIntelligence: (@Sendable (Database) throws -> Void)? = nil,
                      capturedLaunch: RunModelAssembly.ResolvedPair? = nil,
                      continuationStopPermit: UUID? = nil,
                      expectedActivationProof: String? = nil,
                      preResolvedAttachments: [AttachmentRef]? = nil,
                      queuedInputProofID: UUID? = nil,
                      notesBinding: NotesRunBinding? = nil,
                      scheduledLaunch: RunScheduledLaunchIdentity? = nil) async
        -> RunDomainReply {
        let bundle = bundleOverride ?? durable
        let isCreateIntent = conversationID == nil
        // Explicit-mode provenance is proven BEFORE any durable effect. The
        // wire parser already enforces this for public launches; internal
        // lanes (queue drain, continuation) get the same boundary so a bad
        // caller can never persist a contradictory pair. nil stays nil.
        if let explicit = query.explicitExecutionMode {
            guard let parsed = ExplicitExecutionMode(rawValue: explicit),
                  parsed.launchMode.rawValue == query.mode.rawValue else {
                return RunDomainReply(.rejected(RunDomainError(
                    .invalidState, .payloadInvalid)))
            }
        }
        // G07.3B: a scheduled launch is ALWAYS a create intent against the
        // deterministic occurrence identities and the frozen project
        // workspace. It is an internal in-process launch only (the ordinary
        // wire grammar cannot carry it) and never a temporary/Notes path.
        if let scheduledLaunch {
            guard isCreateIntent, bundle.identity == .ordinary,
                  query.conversationID == scheduledLaunch.conversationID else {
                return RunDomainReply(.rejected(RunDomainError(
                    .invalidState, .payloadInvalid)))
            }
        }
        // C0 window: nothing before the atomic prepare has a durable effect.
        let effectiveConversation = conversationID
            ?? scheduledLaunch?.conversationID ?? query.conversationID
        let runID = scheduledLaunch?.runID ?? UUID()
        // C02 task continuity: a storage-paused task admits no new work
        // unless the trusted continuity coordinator authorized this exact
        // resume (retry only). No coordinator installed => unchanged path.
        if let decision = await C02TaskContinuityRuntimeHost.admissionDecision(
            taskID: effectiveConversation,
            runID: scheduledLaunch?.runID,
            operation: .launch) {
            switch decision {
            case .paused:
                return RunDomainReply(.rejected(RunDomainError(
                    .persistenceUnavailable, .storeReadFailed)))
            case .resumeAuthorized:
                break
            }
        }
        // Frozen BEFORE the first await: execution identity (bundle),
        // conversation scope, minted runID, scoped fence token.
        let launchToken = issueFence(effectiveConversation)
        switch RuntimeOwnedWorkRegistry.shared.attach(epoch: epoch, kind: .run,
                                                      ownerID: runID.uuidString) {
        case .attached(let token):
            var ownership = RunOwnership(conversationID: effectiveConversation,
                                         runID: runID, epoch: epoch,
                                         identity: bundle.identity,
                                         launchToken: launchToken,
                                         bundle: bundle)
            ownership.commandReceipt = receipt
            ownership.ownedTokens[RuntimeOwnedWorkKind.run.rawValue] = token
            register(ownership)
            recordDrainEvidence(conversationID: effectiveConversation, token: token)
        case .rejected(let code):
            let mapped: RunDomainError
            switch code {
            case .receiptSaturated: mapped = RunDomainError(.duplicateInFlight, .internal)
            default: mapped = RunDomainError(.sessionFenced, .generationRetired)
            }
            return RunDomainReply(.rejected(mapped))
        case .invalidIdentity:
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }

        // goal-core batch (2026-10-21): a structured `goalDefinition` on an
        // ORDINARY goal-mode `run.start` mints its durable goal identity
        // EXACTLY ONCE here, before the first await, and commits through the
        // SAME C1 writer transaction as run/message/launch (below). A replay
        // cannot duplicate it: the launch's conversation-row digest CAS plus
        // the store-side identity conflict are durable proofs (never a
        // process-only idempotency table).
        let intelligenceCommit: (@Sendable (Database) throws -> Void)?
        if let definition = query.goalDefinition {
            let goal = Self.structuredGoal(conversationID: effectiveConversation,
                                           definition: definition)
            intelligenceCommit = { db in
                do {
                    try SQLiteIntelligenceStore.commitStructuredGoalAtLaunch(goal, db: db)
                } catch let refusal as IntelligenceAtomicCommitRefusal {
                    // Closed typed landing (the whole transaction rolls
                    // back; a colliding fresh identity is an internal
                    // invariant, never a silent overwrite).
                    throw Self.mapAtomicRefusal(refusal)
                }
            }
        } else {
            intelligenceCommit = atomicIntelligence
        }

        // 1. Guard/fence admission + C0 cancel check (per-conversation
        //    delete guard AND the operation-owned global admission fence).
        do {
            if isGlobalAdmissionFencedNow() {
                throw RunDomainError(.sessionFenced, .deletingGuarded)
            }
            if !isCreateIntent { try requireNoGuard(conversationID: effectiveConversation) }
            // ONE shared conversation reservation participates in EVERY real
            // launch admission: a manual compaction in flight for this
            // conversation refuses the launch before any effect (and the
            // durable writer re-proves the reciprocal window at compaction
            // commit).
            if !isCreateIntent, compactingConversations.contains(effectiveConversation) {
                throw RunDomainError(.invalidState, .conversationActive)
            }
            // goal-core stop wiring: a continuation admitted under a parent
            // permit refuses synchronously once the user's explicit Stop
            // revoked it (no durable effect, no lease left behind).
            if let permit = continuationStopPermit, goalReviewStops.contains(permit) {
                throw RunDomainError(.sessionFenced, .continuationStopped)
            }
            // Internal role vocabulary: the ONLY non-default role is the
            // trusted in-process goal continuation; the wire never supplies
            // a role (grammar unchanged) and a create-intent launch is never
            // a continuation.
            if messageRole != "user" {
                guard messageRole == "goalContinuation", !isCreateIntent else {
                    throw RunDomainError(.invalidState, .payloadInvalid)
                }
            }
            // Atomic intelligence commits are structurally ordinary-only and
            // require the durable digest CAS + the capability-providing
            // store. Anything else refuses BEFORE the first durable effect
            // — never a knowingly non-atomic approximation.
            if intelligenceCommit != nil {
                guard bundle.identity == .ordinary, !isCreateIntent,
                      expectedConversationRevision != nil else {
                    throw RunDomainError(.invalidState, .payloadInvalid)
                }
                guard bundle.launches is AtomicIntelligenceRunLaunchStore else {
                    throw RunDomainError(.capabilityNotUsable, .intelligenceStoreUnbound)
                }
            }
        } catch let error as RunDomainError {
            return refuseLaunch(runID: runID, error: error)
        } catch {
            return refuseLaunch(runID: runID,
                                error: RunDomainError(.internalError, .internal))
        }
        if shouldAbortBeforeEffects(runID) || !fenceIsValid(launchToken) {
            return refuseLaunch(runID: runID,
                                error: RunDomainError(.sessionFenced, .deletingGuarded))
        }

        // 1b. G06 Notes identity admission (trusted-internal only).
        //     A Notes launch is chat-only, has no goal/plan/P8/discovery/
        //     Linux/environment/job role, no structured goal, no staged
        //     attachment and no create intent. Its bundle must be the SAME
        //     durable stores under the `.notes` identity and its document
        //     binding must address this exact conversation. Anything else
        //     refuses BEFORE any durable effect; an ordinary/temporary
        //     launch can never present this identity, and a Notes bundle can
        //     never take the ordinary entry.
        if bundle.identity == .notes {
            guard let notesBinding,
                  notesBinding.conversationID == effectiveConversation,
                  !isCreateIntent,
                  query.mode == .chat,
                  query.goalDefinition == nil,
                  query.requestedEnvironmentID == nil,
                  query.requestedJobID == nil,
                  query.stagedAttachmentHandles.isEmpty,
                  bundle.launches is ExistingConversationRunLaunchStore else {
                return refuseLaunch(runID: runID,
                                    error: RunDomainError(.invalidState, .payloadInvalid))
            }
            guard components.notesRuntime != nil else {
                return refuseLaunch(runID: runID,
                                    error: RunDomainError(.needsConfiguration,
                                                          .notesRuntimeUnbound))
            }
            guard expectedConversationRevision != nil else {
                return refuseLaunch(runID: runID,
                                    error: RunDomainError(.staleRevision,
                                                          .revisionAbsent))
            }
        } else if notesBinding != nil {
            // A document binding on a non-Notes identity is a misroute.
            return refuseLaunch(runID: runID,
                                error: RunDomainError(.invalidState, .payloadInvalid))
        }

        // 2. Ingress scan (ORIGINAL scanner first). Captured raw secrets
        //    without the bound vault normalizer are refused BEFORE effects.
        let scanned = RunIngressScan.scan(query.goal)
        guard !scanned.isBlank else {
            return refuseLaunch(runID: runID,
                                error: RunDomainError(.invalidState, .payloadInvalid))
        }
        if scanned.captureCount > 0, components.credentialNormalizer == nil,
           bundle.identity != .temporary {
            return refuseLaunch(runID: runID,
                                error: RunDomainError(.needsConfiguration, .normalizerUnbound))
        }

        // 3. Existing-conversation proof + full-row revision CAS (pre-effect
        //    rejection; the original transaction still proves FK existence
        //    atomically inside prepare). The durable ordinary proof is
        //    skipped ONLY for the RB5 temporary presentation, whose hosted
        //    identity the ORIGINAL EphemeralRunLaunchStore validates inside
        //    prepare (RB5 T1). The ordinary wire never carries a temporary
        //    bundle, so the durable singleton is never a fallback here.
        if !isCreateIntent, bundle.identity == .ordinary || bundle.identity == .notes {
            do {
                if bundle.identity == .notes {
                    // Exact durable purpose proof for the Notes identity: the
                    // SAME purpose reader, and a purpose violation answers
                    // exactly like absence (never a staleRevision leak).
                    guard try await components.conversationRevisions
                        .purpose(of: effectiveConversation) == .notes else {
                        throw RunDomainError(.notFound, .conversationMissing)
                    }
                } else {
                    guard try await components.conversationRevisions
                        .ordinaryExists(conversationID: effectiveConversation) else {
                        throw RunDomainError(.notFound, .conversationMissing)
                    }
                }
            } catch let error as RunDomainError {
                return refuseLaunch(runID: runID,
                                    error: error.addingPhase(.conversationProof))
            } catch {
                return refuseLaunch(runID: runID, error: RunDomainError(
                    .persistenceUnavailable, .storeReadFailed,
                    phase: .conversationProof,
                    storePrimaryCode: Self.storePrimaryCode(of: error),
                    storeExtendedCode: Self.storeExtendedCode(of: error)))
            }
        }

        // 4. Model/auth/gate/transport admission BEFORE effects. The
        //    validated gate instance is kept for the service assembly —
        //    never re-loaded, never an empty fake gate.
        let launch: RunModelAssembly.ResolvedPair
        let gate: CatastrophicActionGate?
        // Admission-proven role identities (set ONLY after the trusted proof
        // answered YES; forwarded below into ownership AND the runtime).
        var provenEnvironmentID: String?
        var provenJobID: String?
        // Bounded localization phase for the storeOpenFailed/storeReadFailed
        // diagnosis: advanced before each admission step so the refusal
        // carries WHICH step failed (closed static enum; default nil
        // preserves every existing exact error).
        var admissionPhase: RunDomainError.Phase? = nil
        do {
            admissionPhase = .modelResolution
            if bundle.identity == .ordinary, components.credentialNormalizer == nil {
                throw RunDomainError(.needsConfiguration, .normalizerUnbound)
            }
            if let frozen = capturedLaunch {
                // goal-core batch: the in-process goal continuation carries
                // the RUN-FROZEN assembly pair — the same provider/model/
                // adapter identity the parent launch admitted. Nothing is
                // re-resolved from later defaults/config; the durable
                // is_enabled + FK proofs still re-run inside the original
                // prepare transaction, so a genuinely lost route refuses
                // honestly instead of silently swapping models.
                launch = frozen
            } else {
                launch = try await assembly.resolveSelected(providerID: query.providerID,
                                                            modelID: query.modelID)
            }
            admissionPhase = .credentialResolution
            switch await ingress.resolve(provider: launch.provider) {
            case .resolved, .explicitNoAuth: break
            case .gatewayUnregistered:
                throw RunDomainError(.credentialUnavailable, .gatewayUnregistered)
            case .secretMissing:
                throw RunDomainError(.credentialUnavailable, .secretMissing)
            case .secretInvalidated:
                throw RunDomainError(.credentialUnavailable, .secretInvalidated)
            }
            admissionPhase = .gateAdmission
            switch RunGateAdmission.admit(context: components.context) {
            case .usable(let admittedGate):
                gate = admittedGate
            case .needsCorpus:
                throw RunDomainError(.needsConfiguration, .corpusAbsent)
            }
            admissionPhase = .transportAdmission
            if !components.context.isTransportQualified {
                // Provider dispatch would fail at the socket; refusing
                // BEFORE the durable commit keeps C0 honest and never
                // leaves an orphan preparing row.
                throw RunDomainError(.transportUnavailable, .transportNotQualified)
            }
            admissionPhase = .capabilityAdmission
            if query.mode == .goal, bundle.intelligence == nil {
                throw RunDomainError(.invalidState, .goalModeUnsupportedStore)
            }
            if let env = query.requestedEnvironmentID {
                admissionPhase = .environmentProof
                if let scheduledLaunch {
                    // A NEW scheduled conversation can only prove a PROJECT
                    // environment owned by its frozen workspace. Session
                    // containers owned by an older conversation, a different
                    // owner and any unproven backend refuse; nothing is
                    // substituted.
                    guard let workspaceID = scheduledLaunch.workspaceID,
                          let scheduledProof = components.environmentProof
                            as? any RunScheduledEnvironmentOwnershipProving,
                          await scheduledProof.proveScheduledEnvironment(
                            env,
                            workspaceID: workspaceID,
                            metadata: scheduledLaunch.environmentMetadata,
                            epoch: epoch) else {
                        throw RunDomainError(.unsupportedRole,
                                             .environmentRoleUnresolvable)
                    }
                } else {
                    guard let proof = components.environmentProof,
                          await proof.proveEnvironment(env,
                                                       conversationID: effectiveConversation,
                                                       epoch: epoch) else {
                        throw RunDomainError(.unsupportedRole, .environmentRoleUnresolvable)
                    }
                }
                provenEnvironmentID = env
            }
            if let job = query.requestedJobID {
                admissionPhase = .environmentProof
                guard let proof = components.environmentProof,
                      await proof.proveJob(job, runID: runID, epoch: epoch) else {
                    throw RunDomainError(.unsupportedRole, .jobRoleUnresolvable)
                }
                provenJobID = job
            }
            admissionPhase = nil
        } catch let error as RunDomainError {
            return refuseLaunch(runID: runID,
                                error: error.addingPhase(admissionPhase))
        } catch {
            return refuseLaunch(runID: runID, error: RunDomainError(
                .persistenceUnavailable, .storeReadFailed,
                phase: admissionPhase,
                storePrimaryCode: Self.storePrimaryCode(of: error),
                storeExtendedCode: Self.storeExtendedCode(of: error)))
        }

        // 4b. The accepted identities are ADMISSION truth: keep them on the
        //     immutable run ownership from here on (never accept-then-drop).
        if provenEnvironmentID != nil || provenJobID != nil,
           var admitted = owners[runID] {
            admitted.environmentID = provenEnvironmentID
            admitted.jobID = provenJobID
            register(admitted)
        }

        // 4b. G04R2 queue-input repair — trusted INTERNAL pre-resolved
        //     attachments (the queued-row terminal drain). These are
        //     durable `AttachmentRef`s the ORIGINAL `run.queue` ingress
        //     already resolved, validated and committed to the row
        //     (queue-time document consumption); their exclusive launch
        //     right is the row claim CAS, so no staging-handle lease
        //     exists or is needed. This in-process-only parameter (default
        //     nil; the wire grammar is unchanged) rides the SAME atomic
        //     prepare binding, the SAME image/capability admission and the
        //     SAME C1 transaction as lease refs. Provenance is re-proved
        //     here with the ORIGINAL storage rules and the durable
        //     conversation binding before anything is reserved — never a
        //     model-supplied bypass, never a parallel permission.
        let preResolved = preResolvedAttachments ?? []
        if !preResolved.isEmpty, !query.stagedAttachmentHandles.isEmpty {
            return refuseLaunch(runID: runID, error: RunDomainError(
                .invalidState, .payloadInvalid, phase: .stagedReservation))
        }
        for ref in preResolved {
            switch ref.storage {
            case .securityScopedBookmark:
                return refuseLaunch(runID: runID, error: RunDomainError(
                    .unsupportedRole, .payloadInvalid, phase: .stagedReservation))
            case .none, .applicationSupport:
                break
            }
            // A ref already bound to a DIFFERENT conversation is foreign
            // provenance; an unbound ref is prepared exactly like a fresh
            // lease ref (the transaction binds the real ids).
            if let bound = ref.conversationID, bound != effectiveConversation {
                return refuseLaunch(runID: runID, error: RunDomainError(
                    .invalidState, .payloadInvalid, phase: .stagedReservation))
            }
        }

        // 5. Staged attachment LEASES before the transaction (RUN-S4
        //    repair): each handle is RESERVED for this exact launch owner
        //    (typed double-launch refusal); the ORIGINAL prepare stays the
        //    sole atomic attachment insertion/normalization with real
        //    message/conversation ids. A reservation is released on any
        //    pre-commit failure (staged bytes preserved); after the commit
        //    it is acknowledged exactly once and never discarded.
        let leases: [RunAttachmentLease]
        do {
            leases = try await reserveStagedHandles(
                query.stagedAttachmentHandles,
                conversationID: isCreateIntent ? nil : effectiveConversation,
                runID: runID)
        } catch let error as RunDomainError {
            return refuseLaunch(runID: runID,
                                error: error.addingPhase(.stagedReservation))
        } catch {
            return refuseLaunch(runID: runID, error: RunDomainError(
                .persistenceUnavailable, .storeReadFailed,
                phase: .stagedReservation,
                storePrimaryCode: Self.storePrimaryCode(of: error),
                storeExtendedCode: Self.storeExtendedCode(of: error)))
        }
        // The launch's REAL attachment set: reserved lease refs plus the
        // trusted pre-resolved row refs (image/capability admission and the
        // atomic prepare see the combined truth).
        let launchAttachments = leases.map(\.ref) + preResolved
        let hasImages = launchAttachments.contains { $0.kind == .image }
        if hasImages, bundle.identity == .temporary {
            // Temporary denies images BEFORE any staged IO (RAM-only
            // contract; nothing binary crosses the temporary path).
            await releaseReservations(leases)
            return refuseLaunch(runID: runID,
                                error: RunDomainError(.capabilityNotUsable,
                                                      .imageLoaderUnbound))
        }
        if hasImages, components.stagedImages == nil {
            // The trusted bounded image loader is unbound: honest typed
            // refusal BEFORE any loader IO and before the transaction.
            await releaseReservations(leases)
            return refuseLaunch(runID: runID,
                                error: RunDomainError(.capabilityNotUsable,
                                                      .imageLoaderUnbound))
        }
        // Mode/capability admission now sees the REAL image presence: the
        // primary model must carry .vision or the ORIGINAL preferences must
        // provide an enabled text+vision auxiliary route.
        do {
            try await assembly.admit(mode: query.mode, model: launch.model,
                                     hasImages: hasImages)
        } catch let error as RunDomainError {
            await releaseReservations(leases)
            return refuseLaunch(runID: runID,
                                error: error.addingPhase(.capabilityAdmission))
        } catch {
            await releaseReservations(leases)
            return refuseLaunch(runID: runID, error: RunDomainError(
                .persistenceUnavailable, .storeReadFailed,
                phase: .capabilityAdmission,
                storePrimaryCode: Self.storePrimaryCode(of: error),
                storeExtendedCode: Self.storeExtendedCode(of: error)))
        }

        // 6. Final pre-commit window re-check (concurrent cancel/fence/
        //    delete/steer interleave honestly). A refusal here releases the
        //    staged leases: the launch never happened, so nothing may keep
        //    an exclusive claim — while the staged bytes stay untouched.
        //    The shared manual-compaction reservation is re-proved at this
        //    last pre-prepare boundary too (the durable writer assertion at
        //    the compaction commit closes whatever window a flip between the
        //    two actor steps would otherwise leave).
        if shouldAbortBeforeEffects(runID) || !fenceIsValid(launchToken) {
            await releaseReservations(leases)
            return refuseLaunch(runID: runID,
                                error: RunDomainError(.sessionFenced, .deletingGuarded))
        }
        if !isCreateIntent, compactingConversations.contains(effectiveConversation) {
            await releaseReservations(leases)
            return refuseLaunch(runID: runID,
                                error: RunDomainError(.invalidState, .conversationActive))
        }
        // Continuation stop-permit: the FINAL synchronous pre-prepare
        // boundary. An explicit user Stop for the parent completed run
        // revoked this continuation's admission; refuse HERE (no durable
        // effect) rather than racing the user's Stop into a new cycle.
        if let permit = continuationStopPermit, goalReviewStops.contains(permit) {
            await releaseReservations(leases)
            return refuseLaunch(runID: runID,
                                error: RunDomainError(.sessionFenced, .continuationStopped))
        }

        // 7. The ORIGINAL atomic launch commit against the RUN'S OWN bundle
        //    (RUN-S2 repair): ordinary → SQLiteRunLaunchStore.prepare in the
        //    one writer transaction; temporary → the ORIGINAL
        //    EphemeralRunLaunchStore RAM mirror with hosted-identity
        //    validation. No real ID exists until this returns; a throw
        //    rolls the WHOLE launch back (provable C0 no-effect) and
        //    releases the staged reservations (bytes preserved).
        //    A temporary create-intent reuses the HOSTED identity frozen in
        //    the query (RB5 T1); an ordinary create-intent mints fresh.
        //    G02 first activation: an ORDINARY launch against an existing
        //    header opts in so a genuinely empty header created through the
        //    conversation domain (no ownership yet) establishes its own
        //    canonical workspace + policy in the SAME transaction; every
        //    non-ordinary caller and every nonempty/header-ineligible case
        //    keeps the exact original refusal.
        var request = RunLaunchRequest(
            conversationID: isCreateIntent ? nil : effectiveConversation,
            newConversationID: isCreateIntent
                ? (bundle.identity == .temporary
                    ? effectiveConversation
                    : (scheduledLaunch?.conversationID ?? UUID()))
                : nil,
            conversationTitle: isCreateIntent
                ? (scheduledLaunch?.conversationTitle ?? conversationTitle)
                : "",
            runID: runID,
            goal: scanned.sanitizedText
                .trimmingCharacters(in: .whitespacesAndNewlines),
            initialState: "preparing",
            workspaceID: scheduledLaunch?.workspaceID,
            // c04-native repair B (G04R2 queue-input closure): the atomic
            // prepare is the ORIGINAL sole attachment binder, so the
            // request must carry the REAL combined set — reserved lease
            // refs PLUS the trusted pre-resolved row refs. This is the
            // seam's own documented contract above (1214-1247: preResolved
            // refs "ride the SAME atomic prepare binding … same C1
            // transaction as lease refs"). Passing only the lease refs
            // dropped the queued row's attachments BEFORE the binder even
            // saw them: the drain launch committed a TEXT-ONLY user turn
            // (no attachments-table rows, no file parts), so the drained
            // row lost ownership of its documents while the assertion's
            // durable ref binding could never exist. A plain wire
            // `run.start` passes no preResolved refs, so `launchAttachments
            // == leases.map(\.ref)` there — the ordinary path is
            // byte-unchanged; only the drain seam gains its intended
            // FULL row ownership.
            attachments: launchAttachments,
            conversationMode: query.mode.rawValue,
            initialPolicy: query.policy,
            // goal-core batch: the ORIGINAL frozen role vocabulary
            // (user | goalContinuation — validated by the store itself).
            // Wire handlers keep the default "user"; only the trusted
            // in-process goal continuation passes "goalContinuation".
            messageRole: messageRole,
            providerID: launch.provider.id,
            modelID: launch.model.id,
            providerName: launch.provider.displayName,
            modelName: launch.model.displayName,
            providerProfile: launch.provider,
            modelProfile: launch.model,
            // Presence-based explicit composer provenance (nil = never
            // recorded). Stored in the SAME atomic launch transaction as the
            // immutable conversation_mode; it cannot change tools/approvals.
            explicitExecutionMode: query.explicitExecutionMode)
        request.activatesEmptyOrdinaryHeader = bundle.identity == .ordinary
        request.explicitInitialApprovalMode = query.explicitInitialApprovalMode
        if bundle.identity == .ordinary, query.explicitExecutionMode == ExplicitExecutionMode.chat.rawValue {
            request.chatReasoning = ChatReasoningSupport.decision(
                query.chatReasoning ?? .defaultValue, provider: launch.provider, model: launch.model)
        }
        let prepared: PreparedRun
        do {
            if bundle.identity == .ordinary || bundle.identity == .notes,
               !isCreateIntent, let expectedConversationRevision {
                if let intelligenceCommit {
                    // C1 atomic intelligence commit: the accepted plan (+
                    // optional goal) / structured goal row commits inside
                    // the SAME original writer transaction, after the
                    // row-digest CAS and before the first durable write.
                    // A throw rolls the WHOLE launch back (provable C0).
                    guard let atomic = bundle.launches as? any AtomicIntelligenceRunLaunchStore else {
                        throw RunDomainError(.capabilityNotUsable, .intelligenceStoreUnbound)
                    }
                    prepared = try await atomic.prepare(request, expectedRow: { db, row in
                        try Self.verifyExistingLaunchRow(
                            db: db, row: row, conversationID: effectiveConversation,
                            expectedRevision: expectedConversationRevision,
                            expectedActivationProof: expectedActivationProof,
                            expectedPurpose: bundle.identity.launchRowPurpose)
                    }, atomicIntelligence: intelligenceCommit)
                } else {
                    guard let validating = bundle.launches as? any ExistingConversationRunLaunchStore else {
                        throw RunDomainError(.persistenceUnavailable, .storeReadFailed)
                    }
                    prepared = try await validating.prepare(request, expectedRow: { db, row in
                        try Self.verifyExistingLaunchRow(
                            db: db, row: row, conversationID: effectiveConversation,
                            expectedRevision: expectedConversationRevision,
                            expectedActivationProof: expectedActivationProof,
                            expectedPurpose: bundle.identity.launchRowPurpose)
                    })
                }
            } else {
                // New identity and temporary RAM launches preserve the
                // original preparation protocol and lifetime exactly.
                prepared = try await bundle.launches.prepare(request)
            }
        } catch {
            await releaseReservations(leases)
            return refuseLaunch(runID: runID,
                                error: mapPrepareError(error, phase: .launchPrepare))
        }
        // The ORIGINAL prepare committed: acknowledge every staged lease
        // EXACTLY ONCE with the REAL committed ids. From here the staged
        // bytes belong to the committed message — after commit no discard
        // ever happens, including the C1-abandon path below.
        for lease in leases {
            await commitReservation(lease, conversationID: prepared.conversation.id,
                                    messageID: prepared.userMessage.id)
        }
        // Identity publication timing (settled): REAL conversation/run IDs
        // appear for the FIRST time now, in the async prepared effect —
        // never in the queue receipt. The exact owned evidence (ownership
        // maps, bundle, scoped token) remaps from the pre-commit identity
        // to the committed one in this single register step.
        var current = owners[runID] ?? RunOwnership(
            conversationID: prepared.conversation.id, runID: runID, epoch: epoch,
            identity: bundle.identity, launchToken: launchToken, bundle: bundle)
        unregister(current)
        current.conversationID = prepared.conversation.id
        current.phase = .prepared
        if let receipt {
            current.preparedEffectEmitted = components.effects.append(
                receipt: receipt, kind: .prepared,
                detail: [
                    "conversationID": prepared.conversation.id.uuidString,
                    "runID": prepared.run.id.uuidString,
                    "resourceID": RunWireRevision.runResourceID(prepared.run.id),
                    "version": RunWireRevision.runVersion(state: prepared.run.state),
                ])
        }
        register(current)
        // Bind the EXACT durable incarnation (activation event + derived
        // proof) this launch committed. The read happens after the committed
        // prepare and re-reads the CURRENT owner so a Stop that interleaved
        // during the read keeps its flags (never resurrect a retired owner).
        if let launchIncarnation = (await runStopIdentity(
            runID: prepared.run.id,
            conversationID: prepared.conversation.id))?.incarnation,
           var refreshed = owners[prepared.run.id] {
            refreshed.incarnation = launchIncarnation
            register(refreshed)
            current = refreshed
        }
        // goal-core batch: freeze the RUN identity for the original post-run
        // goal review/continuation lane (ordinary goal-mode launches only;
        // temporary and chat/plan runs never register, so they can never
        // enter). Both maps clear at real retirement.
        if bundle.identity == .ordinary, query.mode == .goal {
            goalModeRuns.insert(prepared.run.id)
            frozenRoutes[prepared.run.id] = launch
        }

        // Intelligence hook #1: PERSISTED ORDINARY user-message commit,
        // once per real commit, only for ordinary identity. The feed is
        // dispatched as a REAL owned maintenance Task whose exact lease is
        // acquired BEFORE this pipeline continues — the launch NEVER waits
        // on a stalled source-index/organize/generation feed (RUN-S3
        // repair), and a temporary identity never feeds anything (T4).
        if bundle.identity == .ordinary, components.intelligenceFeed != nil,
           !current.intelligenceUserMessageFed {
            current.intelligenceUserMessageFed = true
            register(current)
            dispatchIntelligenceFeed(
                runID: prepared.run.id,
                .userMessage(RunIntelligenceEvent(
                    rootEpoch: epoch, conversationID: prepared.conversation.id,
                    runID: prepared.run.id, messageID: prepared.userMessage.id)))
        }

        // C1 cancel: a cancel/fence that arrived during prepare must fail
        // the COMMITTED launch truthfully (durable rows exist and stay;
        // staged attachments were committed above and are never discarded).
        if shouldAbortBeforeEffects(runID) || !fenceIsValid(launchToken) {
            await abandonPreparedLaunch(current, reason: "cancelledBeforeStart")
            if let queuedInputProofID {
                postCommitRefusedLaunches[queuedInputProofID] = prepared.run.id
            }
            return RunDomainReply(.rejected(RunDomainError(.sessionFenced, .deletingGuarded)))
        }

        // 8. Build the ORIGINAL service (embedded runtime + harness channel)
        //    against the RUN'S OWN bundle and hand execution to REAL owned
        //    Tasks. The command slot ends with the accepted terminal; the
        //    run keeps living under this service owner independent of any
        //    view.
        let service: ConversationRunService
        var notesTaskInputs: C08NotesTaskLaunchCommittedResult?
        var assemblyPhase: RunDomainError.Phase? = .historyLoad
        do {
            if bundle.identity == .ordinary,
               prepared.run.goal.contains("Attached from Notes (selection "),
               let root = AndroidRuntimeBootstrap.notesBinding(epoch: epoch, ownerToken: nil),
               try C08NotesTaskLaunchFileReceiptStore().pending(
                   forConversation: prepared.conversation.id,
                   receiptRoot: C08NotesTaskLaunch.receiptRoot(for: root.artifactStoreURL),
                   now: Date()) != nil {
                guard let lease = owners[runID]?.ownedTokens[RuntimeOwnedWorkKind.run.rawValue] else {
                    throw C08NotesTaskLaunchError(.ownerAdmissionRefused).runError
                }
                do {
                    notesTaskInputs = try await C08NotesTaskLaunch.stagePendingCommittedLaunch(
                        conversationID: prepared.conversation.id,
                        runID: prepared.run.id,
                        goal: prepared.run.goal,
                        ownerLease: lease,
                        cancellation: C08NotesTaskLaunchCancellation { [weak self] in
                            guard let self else { return true }
                            return await self.notesTaskLaunchCancelled(runID, launchToken)
                        })
                } catch let error as C08NotesTaskLaunchError {
                    throw error.runError
                }
            }
            let history = try await loadRunHistory(
                conversationID: prepared.conversation.id,
                excludingRun: prepared.run.id,
                bundle: bundle)
            assemblyPhase = .imageLoad
            let images = try await loadLaunchImages(leases)
            assemblyPhase = .serviceAssembly
            service = try await makeService(
                runID: prepared.run.id,
                conversationID: prepared.conversation.id,
                goal: prepared.run.goal,
                mode: ConversationMode(rawValue: prepared.run.conversationMode ?? "chat")
                    ?? .chat,
                launch: launch,
                history: history,
                images: images,
                bundle: bundle,
                draftPolicy: query.policy,
                gate: gate,
                workspaceName: prepared.workspace.name,
                hostToolCeiling: query.hostToolCeiling,
                environmentID: provenEnvironmentID,
                notes: notesBinding,
                // The durable row is the authority (it was written in this
                // same launch transaction); the query value is identical but
                // never re-derived here.
                explicitExecutionMode: prepared.run.explicitExecutionMode
                    .flatMap(ExplicitExecutionMode.init(rawValue:)),
                reasoningIngress: .freshRound,
                reasoningAttachments: launchAttachments,
                chatReasoning: request.chatReasoning?.preference)
            assemblyPhase = nil
        } catch let error as RunDomainError {
            await abandonPreparedLaunch(current, reason: "serviceAssemblyFailed")
            if let queuedInputProofID {
                postCommitRefusedLaunches[queuedInputProofID] = prepared.run.id
            }
            return RunDomainReply(.rejected(error.addingPhase(assemblyPhase)))
        } catch {
            await abandonPreparedLaunch(current, reason: "serviceAssemblyFailed")
            if let queuedInputProofID {
                postCommitRefusedLaunches[queuedInputProofID] = prepared.run.id
            }
            return RunDomainReply(.rejected(RunDomainError(
                .persistenceUnavailable, .storeWriteFailed,
                phase: assemblyPhase,
                storePrimaryCode: Self.storePrimaryCode(of: error),
                storeExtendedCode: Self.storeExtendedCode(of: error))))
        }
        // The REAL service registry is populated BEFORE the control-visible
        // handoff (RUN-S1 repair): cancel/steer/policy/snapshot reach the
        // live producer from this point; removal happens ONLY at retirement
        // under actor state.
        guard var handed = owners[runID], handed.instanceID == current.instanceID,
              !handed.cancelRequested, !retirementFenced, fenceIsValid(handed.launchToken) else {
            await abandonPreparedLaunch(current, reason: "launchFencedBeforeHandoff")
            if let queuedInputProofID {
                postCommitRefusedLaunches[queuedInputProofID] = prepared.run.id
            }
            return RunDomainReply(.rejected(RunDomainError(.sessionFenced, .epochFenced)))
        }
        liveServices[prepared.run.id] = service
        handed.phase = .handedOff
        if let receipt, !handed.startedEffectEmitted {
            // `started` = the owned producer Tasks are dispatched and the
            // ORIGINAL service is live-backed. The long run then releases
            // the command slot; the run lifecycle is owned separately (the
            // track Task), never by mailbox continuation slots.
            handed.startedEffectEmitted = components.effects.append(
                receipt: receipt, kind: .started,
                detail: ["runID": prepared.run.id.uuidString])
        }
        register(handed)
        launchTaskAttach(prepared: prepared, service: service, domain: self)
        if let notesTaskInputs {
            _ = C08NotesTaskLaunch.completeCommittedLaunch(
                receiptID: notesTaskInputs.receiptID, notesEpoch: epoch)
        }
        return RunDomainReply(.mutationAccepted(detail: [
            "launched": "true",
            "runID": prepared.run.id.uuidString,
        ]))
    }

    /// Wire surface for `run.start` (existing conversation, createIntent
    /// FORBIDDEN by the frozen matrix; revision CAS against the settled
    /// floe.conversation-row.v1 full-row digest).
    public func start(envelope: RunCommandEnvelope, receipt: String,
                      correlation: String) async -> RunDomainReply {
        let query: RunStartQuery
        let conversationID: UUID
        var admittedConversation: UUID?
        defer {
            if let admittedConversation { ordinaryWireAdmissions.remove(admittedConversation) }
        }
        do {
            conversationID = try envelope.requireTask()
            if envelope.runID != nil {
                // A launch envelope carrying a run role can only be a
                // misroute; the grammar rejects it, defense-in-depth here.
                throw RunDomainError(.invalidState, .payloadInvalid)
            }
            query = try RunStartQuery.parse(payload: envelope.payloadValue,
                                            conversationID: conversationID)
            // LIVE TEMPORARY SESSION: the App addresses a temporary thread
            // through the SAME ordinary `run.start` contract. The canonical
            // `conversation.get` reply carries the session revision
            // (`session.<hosted>/<incarnation>`), so this branch proves that
            // exact revision against the LIVE session and launches through
            // the RB5 port with the SAME original ephemeral bundle and the
            // create-intent shape (the port's real hosted-identity check
            // lives in EphemeralRunLaunchStore). No durable conversation
            // proof exists — and none is substituted — for a RAM-only id.
            if let tempRoute = await TemporaryLiveRouting.route(
                epoch: epoch, conversationID: conversationID) {
                guard envelope.revision?.resourceID == tempRoute.revisionResourceID,
                      envelope.revision?.version == tempRoute.revisionVersion else {
                    throw RunDomainError(.staleRevision, .revisionMismatch)
                }
                guard ordinaryWireAdmissions.insert(conversationID).inserted else {
                    throw RunDomainError(.duplicateInFlight, .launchAlreadyInFlight)
                }
                admittedConversation = conversationID
                return await launchTemporaryRun(query: query, route: tempRoute,
                                                receipt: receipt,
                                                correlation: correlation)
            }
            // Reserve before the FIRST await. This fences only overlapping
            // admission of two ordinary wire sends. The defer releases on
            // every success/refusal; it never holds for service lifetime.
            if durable.identity == .ordinary {
                guard ordinaryWireAdmissions.insert(conversationID).inserted else {
                    throw RunDomainError(.duplicateInFlight, .launchAlreadyInFlight)
                }
                admittedConversation = conversationID
            }
            // Ineligible (non-ordinary/invisible) conversations answer
            // exactly like absence BEFORE any revision proof (RB3
            // indistinguishability): a Notes row must never leak a
            // staleRevision for a chat-only envelope.
            guard try await components.conversationRevisions
                .ordinaryExists(conversationID: conversationID) else {
                throw RunDomainError(.notFound, .conversationMissing)
            }
            let digest = try await components.conversationRevisions
                .digest(conversationID: conversationID) ?? ""
            try envelope.revisionMatches(
                resourceID: ConversationRowRevision.resourceID(conversationID: conversationID),
                version: digest)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error.addingPhase(.conversationProof)))
        } catch {
            return RunDomainReply(.rejected(
                RunDomainError(.persistenceUnavailable, .storeReadFailed,
                               phase: .conversationProof,
                               storePrimaryCode: Self.storePrimaryCode(of: error),
                               storeExtendedCode: Self.storeExtendedCode(of: error))))
        }
        return await start(query: query, receipt: receipt,
                           conversationID: conversationID,
                           expectedConversationRevision: envelope.revision?.version)
    }

    /// Launch a LIVE temporary session through the ONE production RB5 port.
    /// The port appends its prepared/started stages to the SAME receipt and
    /// returns the REAL run id minted by the run domain; this method only
    /// maps the port's typed refusal back into the run vocabulary (never a
    /// fake accepted, never an ordinary fallback).
    private func launchTemporaryRun(query: RunStartQuery,
                                    route: TemporaryLiveRoute,
                                    receipt: String?,
                                    correlation: String) async -> RunDomainReply {
        guard let domain = TemporaryDomainFacade.current(epoch: epoch) else {
            return RunDomainReply(.rejected(RunDomainError(
                .needsConfiguration, .temporaryDomainUnbound)))
        }
        let reply = await domain.temporaryLaunch(
            conversationID: route.conversationID,
            incarnation: route.incarnation,
            correlation: correlation,
            receipt: receipt,
            goal: query.goal,
            mode: query.mode.rawValue,
            preferredModelID: query.modelID,
            attachmentCount: query.stagedAttachmentHandles.count,
            stagedAttachmentHandles: query.stagedAttachmentHandles.count)
        switch reply {
        case .launched(let runID):
            return RunDomainReply(.mutationAccepted(detail: [
                "launched": "true",
                "runID": runID.uuidString,
            ]))
        case .refused(let error):
            return RunDomainReply(.rejected(Self.mapTemporaryLaunchError(error)))
        }
    }

    /// Closed mapping of the temporary port's typed refusal into the run
    /// domain's vocabulary. The App already received the operation receipt;
    /// this is the terminal classification. Nothing is widened and no
    /// refusal becomes a success.
    static func mapTemporaryLaunchError(_ error: TemporaryDomainError)
        -> RunDomainError
    {
        switch error.code {
        case .notFound:
            return RunDomainError(.notFound, .conversationMissing)
        case .staleRevision:
            return RunDomainError(.staleRevision, .revisionMismatch)
        case .duplicateInFlight:
            return RunDomainError(.duplicateInFlight, .launchAlreadyInFlight)
        case .invalidState:
            return RunDomainError(.invalidState,
                                  error.reason == .goalModeUnsupportedStore
                                      ? .goalModeUnsupportedStore
                                      : .payloadInvalid)
        case .sessionDiscarded:
            return RunDomainError(.sessionFenced, .generationRetired)
        case .persistenceUnavailable:
            return RunDomainError(.persistenceUnavailable, .storeWriteFailed)
        case .needsConfiguration:
            return RunDomainError(.needsConfiguration, .temporaryDomainUnbound)
        case .capabilityUnavailable:
            return RunDomainError(.capabilityNotUsable, .temporaryDomainUnbound)
        case .payloadTooLarge:
            return RunDomainError(.payloadTooLarge, .payloadTooLarge)
        case .internalError:
            return RunDomainError(.internalError, .internal)
        }
    }

    /// Wire surface for `run.startTask` (explicit create intent, NO owner
    /// and NO revision per the frozen grammar). The minted conversation
    /// identity exists ONLY after the atomic commit; the probe identity is
    /// never exposed or persisted.
    public func startTask(envelope: RunCommandEnvelope, receipt: String,
                          correlation: String) async -> RunDomainReply {
        let query: RunStartTaskQuery
        do {
            if envelope.taskID != nil {
                throw RunDomainError(.invalidState, .payloadInvalid)
            }
            query = try RunStartTaskQuery.parse(payload: envelope.payloadValue)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        return await start(query: query.inner,
                           conversationTitle: query.conversationTitle,
                           receipt: receipt, conversationID: nil)
    }

    // MARK: - G07.3B internal scheduled launch

    /// The ONLY entry a scheduled occurrence uses. It reuses the ordinary
    /// create-intent pipeline above (same atomic prepare, model/gate/transport
    /// admission, service assembly and owned-work lifecycle) with three
    /// explicit differences, all internal to the trusted App process:
    ///
    ///   * deterministic conversation/run identities derived from the
    ///     durable occurrence id;
    ///   * the actual frozen project workspace (a new independent private
    ///     workspace is minted by the transaction when the schedule chose
    ///     that mode);
    ///   * a project-environment ownership proof bound to that workspace.
    ///
    /// The caller-chosen arbitrary identities used by tests never traverse
    /// the wire: the ordinary `run.startTask` grammar is unchanged and this
    /// method is not registered as a command.
    public func startScheduled(_ request: G073ScheduledLaunchRequest,
                               receipt: String? = nil) async -> RunDomainReply {
        guard request.conversationID
                == G073ScheduleIdentity.conversationID(occurrenceID: request.occurrenceID),
              request.runID
                == G073ScheduleIdentity.runID(occurrenceID: request.occurrenceID) else {
            return RunDomainReply(.rejected(RunDomainError(
                .invalidState, .payloadInvalid)))
        }
        let query = RunStartQuery(
            conversationID: request.conversationID,
            goal: request.prompt,
            mode: .chat,
            providerID: request.providerID,
            modelID: request.modelID,
            policy: request.policy,
            requestedEnvironmentID: request.environmentID)
        let identity = RunScheduledLaunchIdentity(
            occurrenceID: request.occurrenceID,
            conversationID: request.conversationID,
            runID: request.runID,
            workspaceID: request.workspaceID,
            conversationTitle: request.title,
            environmentMetadata: request.environmentMetadata)
        return await start(query: query,
                           conversationTitle: request.title,
                           receipt: receipt,
                           conversationID: nil,
                           scheduledLaunch: identity)
    }

    // MARK: - run.cancel

    /// Explicit user Stop of ONE run. The accepted detail now carries a TYPED
    /// settlement fact in addition to the historical `cancel` vocabulary:
    ///
    ///   * `settled = "true"` ONLY when a valid durable settlement row exists
    ///     for the CURRENT incarnation and no live producer owns the run;
    ///   * `cancel = "requested"/"stopping"/"pendingC0"/"appliedC1"` never
    ///     proves a stop — the host must keep waiting/refresh;
    ///   * `cancel = "alreadySettled"` is a cold/hot read-back of that same
    ///     proof, never the old `alreadyRequested` inference;
    ///   * localized checkpoint reasons and `null` fields are never used.
    ///
    /// Incarnation seal: the command captures the run's durable incarnation and
    /// re-proves the row state in one read before any mutation. An old cancel
    /// that races a native retry sees the newer incarnation and refuses stale
    /// instead of marking/cancelling the newer owner.
    public func cancel(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let stopAttemptID = UUID()
        let owner: OwnerIdentity
        let query: RunCancelQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try RunCancelQuery.parse(payload: envelope.payloadValue, owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        let stopOwner = captureStopOwner(runID: query.runID)
        let record: RunRecord
        do {
            // The run's OWN record. Temporary runs live in the session RAM
            // store; a terminal temporary run still reads that store while
            // the session is live (ownership may already have retired).
            // Ordinary/unowned runs keep the exact durable read.
            record = try await controlRunRecord(query.runID,
                                                conversationID: query.conversationID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        guard query.expectedState == record.state else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }
        do {
            try envelope.revisionMatches(
                resourceID: RunWireRevision.runResourceID(query.runID),
                version: record.state)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionAbsent)))
        }
        // Re-prove state + capture the durable incarnation in ONE read before
        // any mutation. This closes the window where a retry commits between
        // the record read above and the owner mutation below. An unreadable
        // extra proof read never blocks the user's physical Stop; it only
        // means no typed settlement can be claimed.
        let settlementStore = await runStopSettlementStore(
            runID: query.runID, conversationID: query.conversationID)
        var expectedIncarnation: RunIncarnation?
        var expectedStopStatusSequence: Int?
        if let settlementStore {
            do {
                guard let identity = try await settlementStore.stopIdentity(
                    runID: query.runID,
                    conversationID: query.conversationID) else {
                    return RunDomainReply(.rejected(
                        RunDomainError(.notFound, .runMissing)))
                }
                guard identity.state == record.state else {
                    return RunDomainReply(.rejected(
                        RunDomainError(.staleRevision, .revisionMismatch)))
                }
                expectedIncarnation = identity.incarnation
                expectedStopStatusSequence = identity.latestStatusSequence
            } catch {
                // Keep stopping; the reply explicitly reports no typed proof.
                expectedIncarnation = nil
            }
        }

        func reply(_ presentation: RunCancelPresentation) -> RunDomainReply {
            RunDomainReply(.mutationAccepted(detail: presentation.detail(
                runID: query.runID,
                ownerPhase: runCancelOwnerPhase(runID: query.runID),
                liveProducer: runCancelLiveProducer(runID: query.runID))))
        }
        guard stopOwnerMatches(stopOwner, runID: query.runID) else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }

        // Cold durable proof FIRST: an already-settled run answered from the
        // append-only settlement row (never from a localized reason or the
        // small "recent events" tail).
        if owners[query.runID] == nil, record.state == "checkpointed",
           let readback = await runStopReadback(
            runID: query.runID, conversationID: query.conversationID),
           readback.isSettled, let settlement = readback.settlement {
            guard stopOwnerMatches(stopOwner, runID: query.runID) else {
                return RunDomainReply(.rejected(
                    RunDomainError(.staleRevision, .revisionMismatch)))
            }
            return reply(RunCancelPresentation(
                cancel: "alreadySettled", settled: true,
                settlement: settlement, reason: nil, pendingJobs: nil,
                durableState: readback.runState, attemptID: stopAttemptID))
        }

        // G03-R4: a PARKED awaiting-dependency run has no live service owner,
        // yet the user's explicit Stop must really stop it. The CAS commits
        // checkpointed→checkpointed only when no resume won the race; the
        // typed settlement row is written in the SAME transaction as the row
        // CAS and the exact incarnation re-proof. A resume that committed
        // first falls through to the live-owner branch below (the user's Stop
        // still wins when the newer incarnation is the one being addressed).
        // An admission that is STILL in flight (a `.admitting` owner) is also
        // routed here: the parked Stop marks that exact admission
        // synchronously so it can never dispatch a provider/tool turn after
        // the user's Stop.
        if record.state == "checkpointed",
           owners[query.runID] == nil || owners[query.runID]?.phase == .admitting,
           await isAwaitingDependency(runID: query.runID) {
            // An unreadable identity cannot be rebound to a later run while
            // trying to stop a parked task.
            if settlementStore != nil && expectedStopStatusSequence == nil {
                return reply(RunCancelPresentation(
                    cancel: "unverified", settled: false, settlement: nil,
                    reason: "incarnationUnbound", pendingJobs: nil,
                    durableState: record.state, attemptID: stopAttemptID))
            }
            switch await stopAwaitingDependencyBound(
                runID: query.runID, conversationID: query.conversationID,
                expectedIncarnation: expectedIncarnation,
                expectedStatusSequence: expectedStopStatusSequence,
                expectedOwner: stopOwner) {
            case .settled(let jobs, let settlement):
                return reply(RunCancelPresentation(
                    cancel: "settled", settled: true,
                    settlement: settlement, reason: nil,
                    pendingJobs: jobs.count,
                    durableState: "checkpointed", attemptID: stopAttemptID))
            case .alreadySettled(let settlement):
                return reply(RunCancelPresentation(
                    cancel: "alreadySettled", settled: true,
                    settlement: settlement, reason: nil, pendingJobs: nil,
                    durableState: "checkpointed", attemptID: stopAttemptID))
            case .stopped(let jobs):
                return reply(RunCancelPresentation(
                    cancel: "stoppedAwaitingDependency", settled: false,
                    settlement: nil, reason: "incarnationUnbound",
                    pendingJobs: jobs.count,
                    durableState: "checkpointed", attemptID: stopAttemptID))
            case .staleIncarnation:
                return RunDomainReply(.rejected(
                    RunDomainError(.staleRevision, .revisionMismatch)))
            case .alreadyStarted(let state):
                if let readback = await runStopReadback(
                    runID: query.runID,
                    conversationID: query.conversationID),
                   readback.isSettled, let settlement = readback.settlement {
                    return reply(RunCancelPresentation(
                        cancel: "alreadySettled", settled: true,
                        settlement: settlement, reason: nil,
                        pendingJobs: nil, durableState: readback.runState,
                        attemptID: stopAttemptID))
                }
                if state != record.state, state != "checkpointed" {
                    // A newer activation/terminal won while this old cancel
                    // was in flight. Never fall through and touch it.
                    return RunDomainReply(.rejected(
                        RunDomainError(.staleRevision, .revisionMismatch)))
                }
                // Still checkpointed for a non-dependency cause: continue to
                // the ordinary branches below.
            case .busy:
                return reply(RunCancelPresentation(
                    cancel: "alreadyRequested", settled: false,
                    settlement: nil, reason: "stopInFlight",
                    pendingJobs: nil, durableState: record.state,
                    attemptID: stopAttemptID))
            case .refused(let code, _):
                let mapped: RunDomainError
                switch code {
                case RunDomainError.Code.sessionFenced.rawValue:
                    mapped = RunDomainError(.sessionFenced, .deletingGuarded)
                case RunDomainError.Code.persistenceUnavailable.rawValue:
                    mapped = RunDomainError(.persistenceUnavailable,
                                            .storeWriteFailed)
                default:
                    mapped = RunDomainError(.invalidState, .runNotRetryable)
                }
                return RunDomainReply(.rejected(mapped))
            }
        }
        // A parked run already stopped by the user keeps its checkpointed row
        // with the canonical stop cause. If the durable settlement is not
        // present/current, this is a LEGACY stop: answer truthfully without a
        // typed success claim (the old `alreadyRequested` alone is not proof).
        if record.state == "checkpointed", owners[query.runID] == nil,
           await durableCheckpointReason(runID: query.runID)
                == Self.parkedUserStopReason {
            return reply(RunCancelPresentation(
                cancel: "unverified", settled: false,
                settlement: nil, reason: "legacyStopWithoutTypedSettlement",
                pendingJobs: nil, durableState: record.state,
                attemptID: stopAttemptID))
        }
        guard stopOwnerMatches(stopOwner, runID: query.runID) else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }
        // Native maintenance work has a real durable header and the same
        // conversation-owned operation lease as other native workspace work.
        // The authoritative owner/state/revision checks above still apply.
        if owners[query.runID] == nil,
           requestG04NativeRunStop(runID: query.runID, conversationID: query.conversationID) {
            return reply(RunCancelPresentation(
                cancel: "stopping", settled: false, settlement: nil,
                reason: "nativeMaintenanceStopping", pendingJobs: nil,
                durableState: record.state, attemptID: stopAttemptID))
        }
        // post-run stop wiring (Main review 2026-10-21): for an ordinary
        // COMPLETED goal-mode run, the ORIGINAL post-run review/continuation
        // lane is REAL owned work that outlives the service retirement as a
        // separate conversation-leased Task. The existing `run.cancel` —
        // AFTER the authoritative durable record/owner/state/revision proof
        // above and BEFORE the retired/terminal fast paths — reaches that
        // exact work: invalidates the continuation admission synchronously
        // (stop permit + reservation removal), cancels the actual Task
        // (transport unwinds cooperatively) and keeps the registry lease
        // attached until the handler REALLY returns (drain semantics
        // unchanged; no detach-on-cancel false quiescence). The completed
        // run's durable history is never rewritten as cancelled and no
        // unrelated or replacement run is touched — invalidating this review
        // cannot fence or kill a newer user activation (which is addressed
        // only through its own run identity).
        if owners[query.runID] == nil,
           requestGoalReviewStop(runID: query.runID, conversationID: query.conversationID) {
            // Honest ACK: STOPPING, never "settled"/"alreadyRequested" while
            // the review can still act. The `run.snapshot` goalReview field
            // reads back the real settlement (stopping -> none only after
            // the actual owner returned).
            return reply(RunCancelPresentation(
                cancel: "reviewStopping", settled: false, settlement: nil,
                reason: "goalReviewStopping", pendingJobs: nil,
                durableState: record.state, attemptID: stopAttemptID))
        }
        if owners[query.runID] == nil, retiredRunSet.contains(query.runID) {
            // THIS domain retired this run: the only truthful answer now is
            // the durable settlement (read above). Without a current typed
            // settlement, do not claim the historical `alreadyRequested` as
            // proof.
            return reply(RunCancelPresentation(
                cancel: "unverified", settled: false, settlement: nil,
                reason: "retiredWithoutCurrentSettlement", pendingJobs: nil,
                durableState: record.state, attemptID: stopAttemptID))
        }
        if Self.terminalRunStates.contains(record.state), owners[query.runID] == nil {
            // Already durable-terminal and unowned: nothing to cancel and
            // NO fake "cancelled"/settled claim.
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .runNotRetryable)))
        }
        guard var ownership = owners[query.runID] else {
            // Non-terminal durable row without a facade owner: either a
            // crashed generation's leftover (bootstrap marked it
            // interrupted — then it IS terminal vocabulary) or another
            // process's work this facade must not pretend to own.
            return RunDomainReply(.rejected(RunDomainError(.notFound, .runMissing)))
        }
        // INCARNATION SEAL: an owner that already committed a newer
        // incarnation must never be marked/cancelled by this command. Nil
        // owner incarnations are uncommitted admissions (a Stop during
        // admission is the documented winner) or legacy RAM launches.
        if let expectedIncarnation, let ownerIncarnation = ownership.incarnation,
           ownerIncarnation.proof != expectedIncarnation.proof {
            return RunDomainReply(.rejected(
                RunDomainError(.staleRevision, .revisionMismatch)))
        }
        _ = requestG04NativeRunStop(runID: query.runID, conversationID: query.conversationID)
        switch ownership.phase {
        case .admitting:
            // C0: the launch re-checks this flag before prepare; provable
            // no-effect.
            ownership.cancelRequested = true
            register(ownership)
            return reply(RunCancelPresentation(
                cancel: "pendingC0", settled: false, settlement: nil,
                reason: "startAdmission", pendingJobs: nil,
                durableState: record.state, attemptID: stopAttemptID))
        case .prepared:
            // C1 before handoff: the committed launch fails truthfully.
            // The run's own bundle performs the marking (the ordinary
            // singleton is never a fallback for a supplied bundle).
            ownership.cancelRequested = true
            ownership.phase = .terminating
            let bundle = ownership.bundle
            register(ownership)
            await automaticReasoningEffortCoordinator.cancelPending(runID: query.runID)
            await markCommittedLaunchAbandoned(runID: query.runID,
                                               reason: "cancelledDuringPrepare",
                                               bundle: bundle)
            await retire(runID: query.runID, terminalSucceeded: false, feedTerminal: false)
            let durableState = (try? await durable.runs.run(id: query.runID))?.state
                ?? record.state
            return reply(RunCancelPresentation(
                cancel: "appliedC1", settled: false, settlement: nil,
                reason: "launchAbortedBeforeHandoff", pendingJobs: nil,
                durableState: durableState, attemptID: stopAttemptID))
        case .handedOff:
            guard let service = liveServices[query.runID] else {
                // A handedOff owner without the live producer is an
                // inconsistent authority state, NOT a successful request.
                return reply(RunCancelPresentation(
                    cancel: "unverified", settled: false, settlement: nil,
                    reason: "liveProducerMissing", pendingJobs: nil,
                    durableState: record.state, attemptID: stopAttemptID))
            }
            ownership.cancelRequested = true
            ownership.phase = .terminating
            register(ownership)
            // The runtime returns the AUTHORITATIVE local fact: only
            // `.stopped` means this exact call produced the stopped
            // checkpoint. The localized reason is never consulted.
            let runtimeOutcome = await service.cancel()
            switch runtimeOutcome {
            case .stopped:
                guard let settlementStore, let expectedIncarnation else {
                    return reply(RunCancelPresentation(
                        cancel: "requested", settled: false,
                        settlement: nil, reason: "incarnationUnbound",
                        pendingJobs: nil, durableState: "checkpointed",
                        attemptID: stopAttemptID))
                }
                do {
                    guard let identity = try await settlementStore.stopIdentity(
                        runID: query.runID,
                        conversationID: query.conversationID),
                          identity.state == "checkpointed",
                          identity.incarnation?.proof
                            == expectedIncarnation.proof else {
                        return reply(RunCancelPresentation(
                            cancel: "unverified", settled: false,
                            settlement: nil,
                            reason: "durableTerminalUnproven",
                            pendingJobs: nil,
                            durableState: (try? await settlementStore
                                .stopIdentity(runID: query.runID,
                                              conversationID: query.conversationID))?
                                .state ?? record.state,
                            attemptID: stopAttemptID))
                    }
                    let commit = try await settlementStore.commitRuntimeUserStop(
                        runID: query.runID,
                        conversationID: query.conversationID,
                        expectedIncarnation: expectedIncarnation)
                    switch commit {
                    case .settled(let settlement):
                        return reply(RunCancelPresentation(
                            cancel: "settled", settled: true,
                            settlement: settlement, reason: nil,
                            pendingJobs: nil, durableState: "checkpointed",
                            attemptID: stopAttemptID))
                    case .alreadySettled(let settlement):
                        return reply(RunCancelPresentation(
                            cancel: "alreadySettled", settled: true,
                            settlement: settlement, reason: nil,
                            pendingJobs: nil, durableState: "checkpointed",
                            attemptID: stopAttemptID))
                    case .staleIncarnation:
                        return reply(RunCancelPresentation(
                            cancel: "unverified", settled: false,
                            settlement: nil, reason: "incarnationChanged",
                            pendingJobs: nil,
                            durableState: identity.state,
                            attemptID: stopAttemptID))
                    case .notStopped(let state):
                        return reply(RunCancelPresentation(
                            cancel: "unverified", settled: false,
                            settlement: nil, reason: "runtimeStateUnproven",
                            pendingJobs: nil, durableState: state,
                            attemptID: stopAttemptID))
                    case .unboundStopped:
                        return reply(RunCancelPresentation(
                            cancel: "requested", settled: false,
                            settlement: nil, reason: "incarnationUnbound",
                            pendingJobs: nil, durableState: identity.state,
                            attemptID: stopAttemptID))
                    case .unreadable:
                        return reply(RunCancelPresentation(
                            cancel: "unverified", settled: false,
                            settlement: nil,
                            reason: "settlementStoreUnavailable",
                            pendingJobs: nil, durableState: identity.state,
                            attemptID: stopAttemptID))
                    }
                } catch {
                    return reply(RunCancelPresentation(
                        cancel: "unverified", settled: false,
                        settlement: nil,
                        reason: "settlementStoreUnavailable",
                        pendingJobs: nil, durableState: "checkpointed",
                        attemptID: stopAttemptID))
                }
            case .checkpointFailed:
                return reply(RunCancelPresentation(
                    cancel: "unverified", settled: false, settlement: nil,
                    reason: "checkpointFailed", pendingJobs: nil,
                    durableState: (try? await durable.runs.run(id: query.runID))?
                        .state ?? "failed",
                    attemptID: stopAttemptID))
            case .notStopped(let state):
                return reply(RunCancelPresentation(
                    cancel: "notStopped", settled: false, settlement: nil,
                    reason: "runtimeAlreadyStoppable", pendingJobs: nil,
                    durableState: state, attemptID: stopAttemptID))
            }
        case .terminating, .retired:
            if let readback = await runStopReadback(
                runID: query.runID, conversationID: query.conversationID),
               readback.isSettled, let settlement = readback.settlement {
                return reply(RunCancelPresentation(
                    cancel: "alreadySettled", settled: true,
                    settlement: settlement, reason: nil, pendingJobs: nil,
                    durableState: readback.runState,
                    attemptID: stopAttemptID))
            }
            return reply(RunCancelPresentation(
                cancel: ownership.phase == .terminating ? "stopping" : "unverified",
                settled: false, settlement: nil,
                reason: ownership.phase == .terminating
                    ? "stopInFlight" : "retiredWithoutCurrentSettlement",
                pendingJobs: nil, durableState: record.state,
                attemptID: stopAttemptID))
        }
    }

    // MARK: - run.retry

    public func retry(envelope: RunCommandEnvelope, receipt: String) async -> RunDomainReply {
        if isGlobalAdmissionFencedNow() {
            return RunDomainReply(.rejected(RunDomainError(.sessionFenced, .deletingGuarded)))
        }
        let owner: OwnerIdentity
        let query: RunRetryQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try RunRetryQuery.parse(payload: envelope.payloadValue, owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        // A LIVE temporary session retries the SAME run id from its OWN RAM
        // history (never the durable run/checkpoint cluster). The App's
        // retry revision is run.<id>/<state>; the route proves the session
        // incarnation/epoch bound to that conversation.
        if let route = await TemporaryLiveRouting.route(
            epoch: epoch, conversationID: query.conversationID) {
            guard !query.continueTruncatedAnswer else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .runNotRetryable)))
            }
            return await retryTemporary(query: query, route: route,
                                        receipt: receipt, envelope: envelope)
        }
        // C02 task continuity: while a storage pause is active, only an
        // explicit continuity resume may pass this gate. A plain Continue
        // click is refused before any model/provider work so the UI shows
        // the pause state instead of silently spending a new turn.
        if let decision = await C02TaskContinuityRuntimeHost.admissionDecision(
            taskID: query.conversationID,
            runID: query.runID,
            operation: .resume) {
            switch decision {
            case .paused:
                return RunDomainReply(.rejected(RunDomainError(
                    .persistenceUnavailable, .storeReadFailed)))
            case .resumeAuthorized:
                break
            }
        }
        // A per-conversation delete guard refuses EVERY new run admission
        // (retry included) BEFORE the live-owner duplicate check: the fence
        // verdict is the operation truth for the guarded conversation.
        do {
            try requireNoGuard(conversationID: query.conversationID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        guard owners[query.runID] == nil,
              !stoppingDependencyRuns.contains(query.runID) else {
            return RunDomainReply(.rejected(RunDomainError(.duplicateInFlight,
                                                           .launchAlreadyInFlight)))
        }
        // C0 admission owner (start parity, Main review 2026-10-21): the
        // exact `.run` token and the scoped launch fence attach BEFORE the
        // first admission await, and the owner stays `.admitting` (never
        // `.prepared`) until the REAL atomic resume commit below. A Stop that
        // lands anywhere in admission is therefore classified `pendingC0`
        // (synchronous cancelRequested), and every later stage re-proves this
        // EXACT identity — no absent-owner force unwrap and no late handoff.
        let launchToken = issueFence(query.conversationID)
        switch RuntimeOwnedWorkRegistry.shared.attach(epoch: epoch, kind: .run,
                                                      ownerID: query.runID.uuidString) {
        case .attached(let token):
            var ownership = RunOwnership(conversationID: query.conversationID,
                                         runID: query.runID, epoch: epoch,
                                         identity: .ordinary,
                                         launchToken: launchToken, bundle: durable)
            ownership.commandReceipt = receipt
            ownership.phase = .admitting
            ownership.ownedTokens[RuntimeOwnedWorkKind.run.rawValue] = token
            register(ownership)
            recordDrainEvidence(conversationID: query.conversationID, token: token)
        case .rejected:
            return RunDomainReply(.rejected(RunDomainError(.sessionFenced,
                                                           .generationRetired)))
        case .invalidIdentity:
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        let record: RunRecord
        do {
            record = try await durableRecord(query.runID, conversationID: query.conversationID)
            if record.state != query.expectedState {
                throw RunDomainError(.staleRevision, .revisionMismatch)
            }
            try envelope.revisionMatches(
                resourceID: RunWireRevision.runResourceID(query.runID),
                version: record.state)
        } catch let error as RunDomainError {
            return refuseLaunch(runID: query.runID, error: error)
        } catch {
            return refuseLaunch(runID: query.runID,
                                error: RunDomainError(.persistenceUnavailable,
                                                      .storeReadFailed))
        }
        guard query.continueTruncatedAnswer ? record.state == "completed" :
                (Self.activeRunStates.contains(record.state)
                || record.state == "failed" || record.state == "interrupted"
                || record.state == "checkpointed") else {
            // completed is FINAL; retrying success would fabricate a new
            // answer turn on a closed thread. checkpointed is the ORIGINAL
            // recoverable resume source (cancel/pause park), never final.
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.invalidState, .runNotRetryable))
        }
        // Capture the SOURCE incarnation in one authority read. A moved row
        // makes this retry stale, and the SAME proof is handed to the atomic
        // resume writer so it refuses if a newer Stop/incarnation won.
        guard let retryIdentity = await runStopIdentity(
            runID: record.id, conversationID: record.conversationID) else {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.persistenceUnavailable,
                                                      .storeReadFailed))
        }
        if retryIdentity.state != record.state {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.staleRevision,
                                                      .revisionMismatch))
        }
        if var owner = owners[record.id] {
            owner.incarnation = retryIdentity.incarnation
            register(owner)
        }
        let resumeSourceIncarnation = retryIdentity.incarnation?.proof
        // A parked awaiting-dependency run is NOT finished while a required
        // edge is still pending: refuse Continue exactly like the native
        // guard, because its resumption belongs to the exact job callback.
        // Once every required edge is durably terminal the run is recoverable
        // by an EXPLICIT user Continue (the automatic callback may have been
        // fenced by storage continuity or refused by admission); the original
        // checkpoint resume then continues the same run without a new turn.
        if await isAwaitingDependency(runID: record.id) {
            var allSettled = false
            if let reason = await durableCheckpointReason(runID: record.id) {
                let (shape, observations) = await dependencyObservations(
                    runID: record.id, reason: reason)
                if case .resume = RunDependencyResumeGate.decide(
                    shape: shape, observations: observations,
                    allowMissing: true, allowUncertain: true) {
                    allSettled = true
                }
            }
            if !allSettled {
                return refuseLaunch(runID: record.id,
                                    error: RunDomainError(.invalidState,
                                                          .runAwaitingDependency))
            }
        }
        do {
            try requireNoGuard(conversationID: record.conversationID)
        } catch let error as RunDomainError {
            return refuseLaunch(runID: record.id, error: error)
        } catch {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.internalError, .internal))
        }
        // Preserve native retry identity: the ORIGINAL durable provider/
        // model row first; missing identity columns are a typed refusal
        // (never an inferred first provider).
        let launch: RunModelAssembly.ResolvedPair
        do {
            guard let modelID = record.modelID, let providerID = record.providerID else {
                throw RunDomainError(.needsConfiguration, .modelDisabled)
            }
            launch = try await assembly.resolveSelected(providerID: providerID, modelID: modelID)
        } catch let error as RunDomainError {
            return refuseLaunch(runID: record.id, error: error)
        } catch {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.needsConfiguration,
                                                      .providerDisabled))
        }
        // Checkpoint identity check FIRST (native :6270-6295): foreign or
        // unreadable checkpoint files are IGNORED (bounded warning class)
        // and the durable-history fallback resumes the SAME run. No blind
        // stale resume; the model never chooses a file path.
        let loaded = try? await components.checkpoints.load(runID: record.id)
        var checkpoint: AgentCheckpoint?
        if let loaded, loaded.runID == record.id,
           loaded.conversationID == record.conversationID {
            checkpoint = loaded
        } else {
            checkpoint = nil
        }
        // Post-await admission re-proof (C0, start parity): the exact owner
        // must still be THIS admission, the user must not have stopped it,
        // and the generation/global/delete fences must still admit.
        if retirementFenced || globalFence != nil
            || deleteGuards[record.conversationID] != nil
            || !fenceIsValid(launchToken)
            || (owners[record.id]?.cancelRequested ?? true) {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.sessionFenced, .deletingGuarded))
        }
        // A resume is a REAL new dispatch: the same admission truths as a
        // launch (corpus gate, transport qualification, vault normalizer)
        // must hold BEFORE the engine resumes — never a silent downgrade.
        let gate: CatastrophicActionGate
        do {
            if components.credentialNormalizer == nil {
                throw RunDomainError(.needsConfiguration, .normalizerUnbound)
            }
            switch RunGateAdmission.admit(context: components.context) {
            case .usable(let admittedGate):
                gate = admittedGate
            case .needsCorpus:
                throw RunDomainError(.needsConfiguration, .corpusAbsent)
            }
            if !components.context.isTransportQualified {
                throw RunDomainError(.transportUnavailable, .transportNotQualified)
            }
        } catch let error as RunDomainError {
            // Main review 2026-10-21: a gate refusal after the owner attach
            // must release its EXACT owner/token (the old catch returned with
            // the registry lease still attached).
            return refuseLaunch(runID: record.id, error: error)
        } catch {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.persistenceUnavailable,
                                                      .storeReadFailed))
        }
        let history: [ConversationMessage]
        do {
            history = try await loadRunHistory(
                conversationID: record.conversationID,
                excludingRun: record.id,
                bundle: durable)
        } catch let error as RunDomainError {
            return refuseLaunch(runID: record.id, error: error)
        } catch {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.persistenceUnavailable,
                                                      .storeReadFailed))
        }
        guard let mode = ConversationMode(rawValue: record.conversationMode ?? "chat") else {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.invalidState, .payloadInvalid))
        }
        let service: ConversationRunService
        do {
            service = try await makeService(
                runID: record.id, conversationID: record.conversationID,
                goal: record.goal, mode: mode, launch: launch,
                history: history, images: [], bundle: durable,
                draftPolicy: nil,   // ordinary retry: durable policy row
                gate: gate, workspaceName: nil, hostToolCeiling: nil,
                // The retry envelope carries no requested environment/job
                // role; there is no accepted binding to forward here (the
                // original launch's admission was not durable state).
                environmentID: nil, retryWorkspaceReadOnly: true,
                // Restart/resume keeps the mode recorded by the immutable run
                // row. A checkpoint written before the row could carry it is
                // only a fallback when the row has no value; neither source is
                // ever defaulted to Agent.
                explicitExecutionMode: Self.resumedExplicitExecutionMode(
                    record: record, checkpoint: checkpoint))
        } catch let error as RunDomainError {
            // C0: nothing durable was committed for this resume yet (the
            // failed/checkpointed row is untouched), so the exact owner is
            // released without inventing a failure state.
            return refuseLaunch(runID: record.id, error: error)
        } catch {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.persistenceUnavailable,
                                                      .storeWriteFailed))
        }
        var lengthStop: Int?
        if query.continueTruncatedAnswer {
            do {
                let prepared = try await service.prepareTruncatedAnswerContinuation()
                checkpoint = prepared.checkpoint
                lengthStop = prepared.terminalSequence
            } catch {
                return refuseLaunch(runID: record.id,
                                    error: RunDomainError(.invalidState, .runNotRetryable))
            }
        }
        // C0 FINAL re-proof immediately before the atomic commit: still the
        // EXACT admission owner, no Stop, and every fence admits. Anything
        // else refuses with provable no durable effect.
        guard let preCommit = owners[record.id],
              preCommit.launchToken == launchToken,
              preCommit.epoch == epoch,
              !preCommit.cancelRequested,
              !retirementFenced,
              globalFence == nil,
              deleteGuards[record.conversationID] == nil,
              fenceIsValid(launchToken) else {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.sessionFenced, .deletingGuarded))
        }
        // C1 — the ONE committed resume admission (goal-core batch, Main
        // review 2026-10-21). The narrow Android RunStore mirror re-proves
        // this run's durable conversation identity AND expected state inside
        // the writer, COMMITS the original `preparing` transition, then
        // writes the NATIVE `userResume` status marker whose own event id
        // enters the ORIGINAL activation fold (insert marker -> compute
        // proof -> update that marker). A foreign/advanced row returns nil
        // and writes NOTHING; nothing is inferred from untrusted content, no
        // synthetic user message is written. Only a verified length stop
        // may reopen a completed run through its separate writer.
        let resumedIncarnation: RunIncarnation
        do {
            guard let resumable = durable.runs as? any ResumeActivationRunStore else {
                throw RunDomainError(.capabilityNotUsable, .intelligenceStoreUnbound)
            }
            let candidate: RunIncarnation?
            if let lengthStop {
                guard let store = durable.runs as? SQLiteRunStore else {
                    throw RunDomainError(.invalidState, .runNotRetryable)
                }
                candidate = try await store.beginLengthContinuation(
                    runID: record.id, conversationID: record.conversationID,
                    terminalSequence: lengthStop, expectedIncarnation: resumeSourceIncarnation,
                    observedSettlementSequence: retryIdentity.latestSettlementSequence,
                    expectedStatusSequence: retryIdentity.latestStatusSequence)
            } else {
                candidate = try await resumable.beginVerifiedUserResume(
                    runID: record.id,
                    conversationID: record.conversationID,
                    expectedState: record.state,
                    expectedIncarnation: resumeSourceIncarnation,
                    observedSettlementSequence:
                        retryIdentity.latestSettlementSequence,
                    expectedStatusSequence: retryIdentity.latestStatusSequence)
            }
            guard let committed = candidate else {
                throw RunDomainError(.staleRevision, .revisionMismatch)
            }
            resumedIncarnation = committed
        } catch let error as RunDomainError {
            return refuseLaunch(runID: record.id, error: error)
        } catch {
            return refuseLaunch(runID: record.id,
                                error: RunDomainError(.persistenceUnavailable,
                                                      .storeWriteFailed))
        }
        // The committed `userResume` marker's DERIVED incarnation is returned
        // by the same transaction. Publish it on the current ownership
        // SYNCHRONOUSLY (no await) so an old cancel that captured the parked
        // incarnation refuses stale instead of marking the new admission.
        if var committed = owners[record.id] {
            committed.incarnation = resumedIncarnation
            register(committed)
        }
        // C1 is durable now. Only now can the read-only resolver treat this
        // run as active; the retained candidate names the root that was
        // actually supplied to the already-assembled service. A terminal,
        // missing, replaced or unreadable directory yields no proof and does
        // not create or recreate it.
        let retryCandidate = owners[record.id]?.workspaceApprovalCandidate
        let retryWorkspace = retryCandidate == nil ? nil :
            await LinuxWorkspaceAuthority.approvalWorkspaceReadOnly(runID: record.id)
        // C1 landed. Re-prove that the owner is STILL this exact admission
        // before touching anything: if a cancel/retire or a newer resume
        // replaced it while the writer awaited, this admission owns nothing
        // and must never mark, abandon or hand off a service.
        guard var committedOwnership = owners[record.id],
              committedOwnership.launchToken == launchToken,
              committedOwnership.epoch == epoch else {
            return RunDomainReply(.rejected(RunDomainError(.sessionFenced,
                                                           .deletingGuarded)))
        }
        // C1 cancel/fence window (start parity): a Stop or a root/global/
        // delete fence that landed while the commit was in flight fails the
        // committed resume truthfully. This runs while the owner is still
        // `.admitting`, so no replacement resume can exist for the SAME run
        // id (retry requires `owners[runID] == nil`); the original
        // `markCommittedLaunchAbandoned` state CAS therefore cannot clobber a
        // newer admission of the same identity.
        if committedOwnership.cancelRequested || !fenceIsValid(launchToken)
            || retirementFenced || globalFence != nil
            || deleteGuards[record.conversationID] != nil {
            await markCommittedLaunchAbandoned(runID: record.id,
                                               reason: "cancelledDuringResume",
                                               bundle: durable)
            await retire(runID: record.id, terminalSucceeded: false, feedTerminal: false)
            return RunDomainReply(.rejected(RunDomainError(.sessionFenced,
                                                           .deletingGuarded)))
        }
        if let candidate = retryCandidate,
           committedOwnership.workspaceApprovalCandidate == candidate,
           G02NativeRootEpoch.readback() == epoch,
           let proof = candidate.promote(current: retryWorkspace, conversationID: record.conversationID) {
            committedOwnership.workspaceApprovalProof = proof
        }
        committedOwnership.workspaceApprovalCandidate = nil
        // Handoff in ONE actor step (no await between the prepared flip and
        // the live-service publication), so a Stop can no longer observe a
        // half-prepared resume owner.
        committedOwnership.phase = .prepared
        register(committedOwnership)
        // EXACT parity with a fresh ordinary goal-mode launch (`start`):
        // freeze the ACTUAL admitted durable provider/model/adapter pair and
        // register the postrun lane, so a resumed Goal really reaches the
        // original evidenceReview / completion / budgets / continuation
        // lifecycle with the SAME route the run was admitted with (never a
        // first-usable/default/late reroute). Temporary sessions never take
        // this branch (their retry is the RAM-only path above).
        if mode == .goal {
            goalModeRuns.insert(record.id)
            frozenRoutes[record.id] = launch
        }
        // Retry re-owns the SAME run id: the live registry must answer
        // cancel/steer/policy/snapshot for it exactly like a fresh launch.
        liveServices[record.id] = service
        committedOwnership.phase = .handedOff
        committedOwnership.startedEffectEmitted = components.effects.append(
            receipt: receipt, kind: .started,
            detail: ["runID": record.id.uuidString,
                     "resumed": checkpoint != nil ? "checkpoint" : "history"])
        register(committedOwnership)
        ownedLaunchTasks(preparedRunID: record.id, service: service,
                         goal: record.goal, resumeFrom: checkpoint)
        return RunDomainReply(.mutationAccepted(detail: [
            "resumed": "true",
            "source": checkpoint != nil ? "checkpoint" : "history",
        ]))
    }

    // MARK: - run.steer / run.queue

    public func queue(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        let query: RunQueueQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try RunQueueQuery.parse(payload: envelope.payloadValue, owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        guard query.mode == .queue else {
            // steer-mode submission flows through run.steer against the
            // durable row; a direct steer payload here is a shape error.
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        if let route = await TemporaryLiveRouting.route(
            epoch: epoch, conversationID: query.conversationID) {
            return await queueTemporary(query: query, route: route,
                                        envelope: envelope)
        }
        do {
            let digest = try await components.conversationRevisions
                .digest(conversationID: query.conversationID) ?? ""
            try envelope.revisionMatches(
                resourceID: ConversationRowRevision.resourceID(conversationID: query.conversationID),
                version: digest)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        let scanned = RunIngressScan.scan(query.content)
        guard !scanned.isBlank else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        if scanned.captureCount > 0, components.credentialNormalizer == nil {
            return RunDomainReply(.rejected(RunDomainError(.needsConfiguration,
                                                           .normalizerUnbound)))
        }
        do {
            try requireNoGuard(conversationID: query.conversationID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        }
        catch {
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        let attachments: [AttachmentRef]
        do {
            attachments = try await resolveStagedHandles(
                query.stagedAttachmentHandles, conversationID: nil)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        do {
            let stored = try await durable.runningInputs.enqueue(PendingUserInput(
                conversationID: query.conversationID,
                // c04-native repair A (G04R2 queue-input closure): the
                // durable `run.queue` lane is identity-only — the envelope
                // run token is a scope identity, NEVER a committed-run
                // liveness proof (the same documented grammar the accepted
                // `run.input.edit`/`run.input.remove` lanes already use).
                // Persisting it into `target_run_id` (FK
                // `REFERENCES runs(id)` with PRAGMA foreign_keys = ON)
                // made every queue whose envelope named a not-yet-committed
                // run fail the INSERT with an opaque storeWriteFailed.
                // A queue-mode row is conversation-owned until the terminal
                // drain claims it: the ORIGINAL store semantics keep
                // `target_run_id` NULL for queue rows (restoreQueued and
                // recoverTransientInputs both NULL it), the steer CAS
                // (`beginSteerPromotion`) is what binds a real target later,
                // and `consumed_run_id` remains the exactly-once launch
                // receipt. The LIVE temporary lane keeps its original
                // `targetRunID: query.runID` (its run liveness is proven
                // above that write and the RAM store carries no FK).
                targetRunID: nil,
                content: scanned.sanitizedText
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                mode: .queue,
                attachments: attachments,
                selectedModelID: query.selectedModelID,
                workspaceID: nil,
                // G04R2 queue-input repair: persist the composer's REAL
                // execution mode (iOS parity) so the terminal drain
                // launches exactly the mode the user queued under.
                executionMode: query.executionMode),
                // Presence-based provenance: the key's presence is the
                // caller's real selection; an old envelope stays NULL.
                explicitExecutionMode: query.explicitExecutionMode)
            // Queue accepted is NOT approval resolved, NOT secret committed
            // and NOT a started run; the durable row + position are the
            // truth, and consumption stays the service's exactly-once
            // receipt (consumedRunID).
            return RunDomainReply(.mutationAccepted(detail: [
                "inputID": stored.id.uuidString,
                "position": String(stored.position),
                "status": stored.status.rawValue,
                "inputVersion": RunWireRevision.inputVersion(updatedAt: stored.updatedAt),
            ]))
        } catch {
            let detail = (error as? FloeError).map { "\($0)" } ?? ""
            if detail.contains("queue is full") {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .queueFull)))
            }
            if detail.contains("empty") {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
            }
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeWriteFailed)))
        }
    }

    public func steer(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        let query: RunSteerQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try RunSteerQuery.parse(payload: envelope.payloadValue, owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        if let route = await TemporaryLiveRouting.route(
            epoch: epoch, conversationID: query.conversationID) {
            return await steerTemporary(query: query, route: route,
                                        envelope: envelope)
        }
        do {
            try requireNoGuard(conversationID: query.conversationID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        }
        catch {
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        let liveService = (owners[query.runID]?.phase == .handedOff
                            || owners[query.runID]?.phase == .terminating)
            ? liveServices[query.runID] : nil
        guard let service = liveService else {
            // Native steerTargetEndedQueued parity: keep the durable row
            // queued; NEVER fabricate a promotion and never auto-launch.
            let row = try? await durable.runningInputs.input(id: query.inputID)
            if row == nil {
                return RunDomainReply(.rejected(RunDomainError(.notFound, .inputMissing)))
            }
            return RunDomainReply(.mutationAccepted(detail: [
                "promoted": "false", "reason": "steerTargetEndedQueued",
            ]))
        }
        let promoted: PendingUserInput?
        do {
            promoted = try await durable.runningInputs.beginSteerPromotion(
                id: query.inputID, expectedRunID: query.runID)
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeWriteFailed)))
        }
        guard let input = promoted else {
            // The row is not `queued`: when THIS run already holds the steer
            // (steerPending/promoting), the ORIGINAL service's ledger owns
            // the exactly-once truth — a same-id replay surfaces
            // alreadyAccepted from the REAL runtime instead of a misleading
            // staleRevision.
            if let existing = try? await durable.runningInputs.input(id: query.inputID),
               existing.targetRunID == query.runID,
               (existing.status == .steerPending || existing.status == .promoting),
               let service = liveService {
                let replay = await service.steer(RuntimeSteerInput(
                    id: existing.id,
                    content: existing.content,
                    images: ConversationHistoryAssembler.inlineImages(existing.attachments),
                    attachments: existing.attachments,
                    createdAt: existing.createdAt),
                    expectedRunID: query.runID)
                if case .alreadyAccepted = replay {
                    return RunDomainReply(.mutationAccepted(detail: [
                        "accepted": "true", "alreadyAccepted": "true",
                        "inputID": existing.id.uuidString]))
                }
            }
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }
        guard input.conversationID == query.conversationID else {
            try? await durable.runningInputs.restoreQueued(id: input.id)
            return RunDomainReply(.rejected(RunDomainError(.notFound, .inputMissing)))
        }
        let record: RunRecord?
        do {
            record = try await durable.runs.run(id: query.runID)
        } catch {
            try? await durable.runningInputs.restoreQueued(id: input.id)
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        guard let record else {
            try? await durable.runningInputs.restoreQueued(id: input.id)
            return RunDomainReply(.rejected(RunDomainError(.notFound, .runMissing)))
        }
        guard query.expectedState == record.state else {
            try? await durable.runningInputs.restoreQueued(id: input.id)
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }
        do {
            try envelope.revisionMatches(
                resourceID: RunWireRevision.runResourceID(query.runID),
                version: record.state)
        } catch let error as RunDomainError {
            try? await durable.runningInputs.restoreQueued(id: input.id)
            return RunDomainReply(.rejected(error))
        } catch {
            try? await durable.runningInputs.restoreQueued(id: input.id)
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionAbsent)))
        }
        let steerImages = ConversationHistoryAssembler.inlineImages(input.attachments)
        let acceptance = await service.steer(RuntimeSteerInput(
            id: input.id,
            content: input.content,
            images: steerImages,
            attachments: input.attachments,
            createdAt: input.createdAt),
            expectedRunID: query.runID)
        switch acceptance {
        case .accepted:
            do {
                try await durable.runningInputs.markSteerAccepted(id: input.id,
                                                                  runID: query.runID)
            } catch {
                // Durable status write failed after the runtime accepted:
                // withdraw the in-memory steer and restore the row. The
                // consumed exactly-once receipt (consumedRunID) is written
                // ONLY by the original service path, never here.
                _ = await service.withdrawSteer(id: input.id)
                try? await durable.runningInputs.restoreQueued(id: input.id)
                return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                               .storeWriteFailed)))
            }
            return RunDomainReply(.mutationAccepted(detail: [
                "accepted": "true", "inputID": input.id.uuidString]))
        case .alreadyAccepted:
            return RunDomainReply(.mutationAccepted(detail: [
                "accepted": "true", "alreadyAccepted": "true",
                "inputID": input.id.uuidString]))
        case .rejected(let reason):
            try? await durable.runningInputs.restoreQueued(id: input.id)
            let closed = reason.contains("no longer accepting")
            return RunDomainReply(.rejected(RunDomainError(
                .invalidState, closed ? .steerAlreadyConsumed : .steerRaceConsumed)))
        }
    }

    // MARK: - run.input.edit / remove / reorder

    public func inputEdit(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        let query: RunInputEditQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try RunInputEditQuery.parse(payload: envelope.payloadValue, owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        if let route = await TemporaryLiveRouting.route(
            epoch: epoch, conversationID: query.conversationID) {
            return await mutateTemporaryInput(
                query: query, route: route, envelope: envelope,
                editText: query.content)
        }
        // G04R2 queue-input repair: the DURABLE edit envelope CAS is the
        // pending-input row revision (`pendingInput.<UPPER uuid>/<input
        // version>`), proven inside `mutateInput` against the re-read
        // durable row — the exact pair the detail read publishes and the
        // App dispatch carries. The former conversation-row digest check
        // demanded a SECOND, mutually exclusive resource from the SAME
        // single envelope revision, so no envelope could ever satisfy both
        // and every durable `run.input.edit` was rejected before
        // `updateContent` (the real queued-Save no-op). The row-level
        // version equality inside `mutateInput` remains the authoritative
        // freshness proof; `requireNoGuard` stays enforced there.
        let scanned = RunIngressScan.scan(query.content)
        guard !scanned.isBlank else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        return await mutateInput(conversationID: query.conversationID, inputID: query.inputID,
                                 expectedVersion: query.expectedInputVersion,
                                 envelope: envelope) { [weak self] in
            guard let self else { return .failure(.internal) }
            let row = $0
            if row.status == .steerPending {
                guard await self.withdrawSteerIfPossible(row) else {
                    return .failure(.steerAlreadyConsumed)
                }
            }
            do {
                let current: PendingUserInput
                if row.status == .steerPending {
                    guard let restored = try await self.durable.runningInputs.input(id: row.id),
                          restored.status == .queued, restored.content == row.content else {
                        throw FloeError.validationFailed("Pending input changed")
                    }
                    current = restored
                } else {
                    current = row
                }
                try await self.durable.runningInputs.updateContent(
                    id: row.id, content: scanned.sanitizedText.trimmingCharacters(in: .whitespacesAndNewlines),
                    expectedUpdatedAt: current.updatedAt)
                return .success(())
            } catch {
                return .failure(.inputNotQueued)
            }
        }
    }

    public func inputRemove(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        let query: RunInputRemoveQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try RunInputRemoveQuery.parse(payload: envelope.payloadValue, owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        if let route = await TemporaryLiveRouting.route(
            epoch: epoch, conversationID: query.conversationID) {
            return await mutateTemporaryInput(
                query: query, route: route, envelope: envelope,
                editText: nil)
        }
        return await mutateInput(conversationID: query.conversationID, inputID: query.inputID,
                                 expectedVersion: query.expectedInputVersion,
                                 envelope: envelope) { [weak self] in
            guard let self else { return .failure(.internal) }
            if $0.status == .steerPending {
                guard await self.withdrawSteerIfPossible($0) else {
                    return .failure(.steerAlreadyConsumed)
                }
            }
            do {
                try await self.durable.runningInputs.cancel(id: $0.id)
                return .success(())
            } catch {
                return .failure(.inputNotQueued)
            }
        }
    }

    public func inputReorder(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        let query: RunInputReorderQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try RunInputReorderQuery.parse(payload: envelope.payloadValue, owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        if let route = await TemporaryLiveRouting.route(
            epoch: epoch, conversationID: query.conversationID) {
            return await reorderTemporaryInputs(query: query, route: route,
                                                envelope: envelope)
        }
        do {
            try requireNoGuard(conversationID: query.conversationID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        }
        catch {
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        let pending: [PendingUserInput]
        do {
            pending = try await durable.runningInputs.pending(
                conversationID: query.conversationID)
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        let currentOrder = pending.filter { $0.status == .queued }.map(\.id)
        guard Set(currentOrder) == Set(query.orderedIDs),
              currentOrder.count == query.orderedIDs.count,
              RunWireRevision.queueVersion(orderedIDs: currentOrder)
                == query.expectedQueueVersion else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }
        do {
            try envelope.revisionMatches(
                resourceID: RunWireRevision.pendingQueueResourceID(query.conversationID),
                version: query.expectedQueueVersion)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionAbsent)))
        }
        do {
            try await durable.runningInputs.reorder(conversationID: query.conversationID,
                                                    orderedIDs: query.orderedIDs)
            return RunDomainReply(.mutationAccepted(detail: [
                "reordered": "true",
                "queueVersion": RunWireRevision.queueVersion(orderedIDs: query.orderedIDs)]))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }
    }

    private func mutateInput(
        conversationID: UUID, inputID: UUID, expectedVersion: String,
        envelope: RunCommandEnvelope,
        body: @escaping @Sendable (PendingUserInput) async -> Result<Void, RunDomainError.Reason>
    ) async -> RunDomainReply {
        do {
            try requireNoGuard(conversationID: conversationID)
            try envelope.revisionMatches(
                resourceID: RunWireRevision.pendingInputResourceID(inputID),
                version: expectedVersion)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionAbsent)))
        }
        let row: PendingUserInput?
        do {
            row = try await durable.runningInputs.input(id: inputID)
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        guard let row, row.conversationID == conversationID else {
            return RunDomainReply(.rejected(RunDomainError(.notFound, .inputMissing)))
        }
        guard RunWireRevision.inputVersion(updatedAt: row.updatedAt) == expectedVersion else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }
        let result = await body(row)
        switch result {
        case .success:
            return RunDomainReply(.mutationAccepted(detail: [
                "inputID": inputID.uuidString, "mutated": "true"]))
        case .failure(let reason):
            return RunDomainReply(.rejected(RunDomainError(.invalidState, reason)))
        }
    }

    /// The ORIGINAL withdrawPendingGuidance ordering rule: a steerPending
    /// row must retract the live runtime steer BEFORE any edit/remove; a
    /// consumed steer can NEVER be rewound (consumedRunID is the durable
    /// exactly-once proof). Restoring `queued` preserves the content first.
    private func withdrawSteerIfPossible(_ row: PendingUserInput) async -> Bool {
        guard row.status == .steerPending else { return true }
        guard row.consumedRunID == nil else { return false }
        let service = row.targetRunID.flatMap { liveServices[$0] }
        if let service {
            guard await service.withdrawSteer(id: row.id) else {
                return false   // consumption won the race — never pretend
            }
        }
        do {
            try await durable.runningInputs.restoreQueued(id: row.id)
            return true
        } catch {
            return false
        }
    }

    // MARK: - LIVE temporary session: ordinary run control over RAM

    /// `run.queue` for the LIVE temporary session: the SAME session-revision
    /// CAS, ingress scan and queue semantics as the ordinary lane, but the
    /// row is enqueued into the run's OWN `EphemeralRunningInputStore` (the
    /// one the service is attached to). No durable queue/input row exists.
    private func queueTemporary(query: RunQueueQuery,
                                route: TemporaryLiveRoute,
                                envelope: RunCommandEnvelope) async
        -> RunDomainReply
    {
        do {
            try envelope.revisionMatches(resourceID: route.revisionResourceID,
                                         version: route.revisionVersion)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision,
                                                           .revisionAbsent)))
        }
        guard query.stagedAttachmentHandles.isEmpty else {
            // Temporary is text-only by policy. Never resolve/stage handles.
            return RunDomainReply(.rejected(RunDomainError(
                .capabilityNotUsable, .payloadInvalid)))
        }
        let scanned = RunIngressScan.scan(query.content)
        guard !scanned.isBlank else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState,
                                                           .payloadInvalid)))
        }
        do {
            try requireNoGuard(conversationID: query.conversationID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        // Queue targets the ACTIVE run; a stale/ended target is a typed
        // refusal (the App restores the draft), never a stranded RAM row.
        guard let ownership = owners[query.runID],
              ownership.conversationID == query.conversationID,
              liveServices[query.runID] != nil else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState,
                                                           .runNotRetryable)))
        }
        do {
            let stored = try await ownership.bundle.runningInputs.enqueue(
                PendingUserInput(
                    conversationID: query.conversationID,
                    targetRunID: query.runID,
                    content: scanned.sanitizedText
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    mode: .queue,
                    attachments: [],
                    selectedModelID: query.selectedModelID,
                    workspaceID: nil,
                    // G04R2 queue-input repair: the LIVE temporary row
                    // carries the same REAL execution-mode vocabulary.
                    executionMode: query.executionMode),
                explicitExecutionMode: query.explicitExecutionMode)
            return RunDomainReply(.mutationAccepted(detail: [
                "inputID": stored.id.uuidString,
                "position": String(stored.position),
                "status": stored.status.rawValue,
                "inputVersion": RunWireRevision.inputVersion(updatedAt: stored.updatedAt),
            ]))
        } catch {
            let detail = (error as? FloeError).map { "\($0)" } ?? ""
            if detail.contains("queue is full") {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .queueFull)))
            }
            if detail.contains("empty") {
                return RunDomainReply(.rejected(RunDomainError(.invalidState,
                                                               .payloadInvalid)))
            }
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeWriteFailed)))
        }
    }

    /// `run.steer` for the LIVE temporary session. Uses the SAME live
    /// `ConversationRunService.steer` and the SAME exactly-once steer-status
    /// transitions, but all rows live in the run's ephemeral bundle.
    private func steerTemporary(query: RunSteerQuery,
                                route: TemporaryLiveRoute,
                                envelope: RunCommandEnvelope) async
        -> RunDomainReply
    {
        let bundle = route.runBundle
        do {
            try requireNoGuard(conversationID: query.conversationID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        let liveService = (owners[query.runID]?.phase == .handedOff
                            || owners[query.runID]?.phase == .terminating)
            ? liveServices[query.runID] : nil
        guard let service = liveService else {
            // Native steerTargetEndedQueued parity: keep the RAM row queued;
            // NEVER fabricate a promotion and never auto-launch.
            let row = try? await bundle.runningInputs.input(id: query.inputID)
            if row == nil {
                return RunDomainReply(.rejected(RunDomainError(.notFound,
                                                               .inputMissing)))
            }
            return RunDomainReply(.mutationAccepted(detail: [
                "promoted": "false", "reason": "steerTargetEndedQueued",
            ]))
        }
        let record: RunRecord?
        do {
            record = try await bundle.runs.run(id: query.runID)
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        guard let record, record.conversationID == query.conversationID else {
            return RunDomainReply(.rejected(RunDomainError(.notFound, .runMissing)))
        }
        guard query.expectedState == record.state else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision,
                                                           .revisionMismatch)))
        }
        do {
            try envelope.revisionMatches(
                resourceID: RunWireRevision.runResourceID(query.runID),
                version: record.state)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision,
                                                           .revisionAbsent)))
        }
        let promoted: PendingUserInput?
        do {
            promoted = try await bundle.runningInputs.beginSteerPromotion(
                id: query.inputID, expectedRunID: query.runID)
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeWriteFailed)))
        }
        guard let input = promoted else {
            if let existing = try? await bundle.runningInputs.input(id: query.inputID),
               existing.targetRunID == query.runID,
               (existing.status == .steerPending || existing.status == .promoting) {
                let replay = await service.steer(RuntimeSteerInput(
                    id: existing.id,
                    content: existing.content,
                    images: ConversationHistoryAssembler.inlineImages(existing.attachments),
                    attachments: existing.attachments,
                    createdAt: existing.createdAt),
                    expectedRunID: query.runID)
                if case .alreadyAccepted = replay {
                    return RunDomainReply(.mutationAccepted(detail: [
                        "accepted": "true", "alreadyAccepted": "true",
                        "inputID": existing.id.uuidString]))
                }
            }
            return RunDomainReply(.rejected(RunDomainError(.staleRevision,
                                                           .revisionMismatch)))
        }
        guard input.conversationID == query.conversationID else {
            try? await bundle.runningInputs.restoreQueued(id: input.id)
            return RunDomainReply(.rejected(RunDomainError(.notFound, .inputMissing)))
        }
        let steerImages = ConversationHistoryAssembler.inlineImages(input.attachments)
        let acceptance = await service.steer(RuntimeSteerInput(
            id: input.id,
            content: input.content,
            images: steerImages,
            attachments: input.attachments,
            createdAt: input.createdAt),
            expectedRunID: query.runID)
        switch acceptance {
        case .accepted:
            do {
                try await bundle.runningInputs.markSteerAccepted(
                    id: input.id, runID: query.runID)
            } catch {
                _ = await service.withdrawSteer(id: input.id)
                try? await bundle.runningInputs.restoreQueued(id: input.id)
                return RunDomainReply(.rejected(RunDomainError(
                    .persistenceUnavailable, .storeWriteFailed)))
            }
            return RunDomainReply(.mutationAccepted(detail: [
                "accepted": "true", "inputID": input.id.uuidString]))
        case .alreadyAccepted:
            return RunDomainReply(.mutationAccepted(detail: [
                "accepted": "true", "alreadyAccepted": "true",
                "inputID": input.id.uuidString]))
        case .rejected(let reason):
            try? await bundle.runningInputs.restoreQueued(id: input.id)
            let closed = reason.contains("no longer accepting")
            return RunDomainReply(.rejected(RunDomainError(
                .invalidState, closed ? .steerAlreadyConsumed : .steerRaceConsumed)))
        }
    }

    /// `run.input.edit`/`run.input.remove` for the LIVE temporary session.
    /// The App sends the SESSION revision plus the row's
    /// `expectedInputVersion`; both are proven here. A steerPending row
    /// withdraws its live steer first (ORIGINAL ordering).
    private func mutateTemporaryInput(query: RunInputEditQuery,
                                      route: TemporaryLiveRoute,
                                      envelope: RunCommandEnvelope,
                                      editText: String?) async -> RunDomainReply
    {
        await mutateTemporaryInput(
            conversationID: query.conversationID, inputID: query.inputID,
            expectedVersion: query.expectedInputVersion,
            route: route, envelope: envelope, editText: editText)
    }

    private func mutateTemporaryInput(query: RunInputRemoveQuery,
                                      route: TemporaryLiveRoute,
                                      envelope: RunCommandEnvelope,
                                      editText: String?) async -> RunDomainReply
    {
        await mutateTemporaryInput(
            conversationID: query.conversationID, inputID: query.inputID,
            expectedVersion: query.expectedInputVersion,
            route: route, envelope: envelope, editText: editText)
    }

    private func mutateTemporaryInput(conversationID: UUID, inputID: UUID,
                                      expectedVersion: String,
                                      route: TemporaryLiveRoute,
                                      envelope: RunCommandEnvelope,
                                      editText: String?) async -> RunDomainReply
    {
        let bundle = route.runBundle
        do {
            try requireNoGuard(conversationID: conversationID)
            // The App's real pending-input envelope revision is the session
            // revision; the ROW CAS is the payload's expectedInputVersion.
            try envelope.revisionMatches(resourceID: route.revisionResourceID,
                                         version: route.revisionVersion)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision,
                                                           .revisionAbsent)))
        }
        let row: PendingUserInput?
        do {
            row = try await bundle.runningInputs.input(id: inputID)
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        guard let row, row.conversationID == conversationID else {
            return RunDomainReply(.rejected(RunDomainError(.notFound, .inputMissing)))
        }
        guard RunWireRevision.inputVersion(updatedAt: row.updatedAt)
                == expectedVersion else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision,
                                                           .revisionMismatch)))
        }
        if row.status == .steerPending {
            guard await withdrawTemporarySteer(row, bundle: bundle) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState,
                                                               .steerAlreadyConsumed)))
            }
        }
        do {
            if let editText {
                let scanned = RunIngressScan.scan(editText)
                guard !scanned.isBlank else {
                    return RunDomainReply(.rejected(RunDomainError(
                        .invalidState, .payloadInvalid)))
                }
                let current: PendingUserInput
                if row.status == .steerPending {
                    guard let restored = try await bundle.runningInputs.input(id: row.id),
                          restored.status == .queued, restored.content == row.content else {
                        throw FloeError.validationFailed("Pending input changed")
                    }
                    current = restored
                } else {
                    current = row
                }
                try await bundle.runningInputs.updateContent(
                    id: row.id, content: scanned.sanitizedText.trimmingCharacters(in: .whitespacesAndNewlines),
                    expectedUpdatedAt: current.updatedAt)
            } else {
                try await bundle.runningInputs.cancel(id: row.id)
            }
            return RunDomainReply(.mutationAccepted(detail: [
                "inputID": inputID.uuidString, "mutated": "true"]))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState,
                                                           .inputNotQueued)))
        }
    }

    /// `run.input.reorder` for the LIVE temporary session. The queue order
    /// and its digest are recomputed from the RAM rows; the envelope CAS is
    /// the SAME `pendingQueue.<conversation>/<version>` contract.
    private func reorderTemporaryInputs(query: RunInputReorderQuery,
                                        route: TemporaryLiveRoute,
                                        envelope: RunCommandEnvelope) async
        -> RunDomainReply
    {
        do {
            try requireNoGuard(conversationID: query.conversationID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        let pending: [PendingUserInput]
        do {
            pending = try await route.stores.runningInputs.pending(
                conversationID: query.conversationID)
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        let currentOrder = pending.filter { $0.status == .queued }.map(\.id)
        guard Set(currentOrder) == Set(query.orderedIDs),
              currentOrder.count == query.orderedIDs.count,
              RunWireRevision.queueVersion(orderedIDs: currentOrder)
                == query.expectedQueueVersion else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision,
                                                           .revisionMismatch)))
        }
        do {
            try envelope.revisionMatches(
                resourceID: RunWireRevision.pendingQueueResourceID(
                    query.conversationID),
                version: query.expectedQueueVersion)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision,
                                                           .revisionAbsent)))
        }
        do {
            try await route.stores.runningInputs.reorder(
                conversationID: query.conversationID,
                orderedIDs: query.orderedIDs)
            return RunDomainReply(.mutationAccepted(detail: [
                "reordered": "true",
                "queueVersion": RunWireRevision.queueVersion(
                    orderedIDs: query.orderedIDs)]))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision,
                                                           .revisionMismatch)))
        }
    }

    /// Temporary counterpart of the ORIGINAL steer-withdraw ordering: retract
    /// the live runtime steer BEFORE restoring the RAM row to queued.
    private func withdrawTemporarySteer(_ row: PendingUserInput,
                                        bundle: RunPersistenceBundle) async -> Bool {
        guard row.status == .steerPending else { return true }
        guard row.consumedRunID == nil else { return false }
        if let service = row.targetRunID.flatMap({ liveServices[$0] }) {
            guard await service.withdrawSteer(id: row.id) else { return false }
        }
        do {
            try await bundle.runningInputs.restoreQueued(id: row.id)
            return true
        } catch {
            return false
        }
    }

    /// `run.retry` for the LIVE temporary session: re-own the SAME run id
    /// over the SAME ephemeral bundle and resume from its RAM history (no
    /// durable checkpoint is read or written). The App's `run.<id>/<state>`
    /// revision CAS is preserved exactly.
    private func retryTemporary(query: RunRetryQuery,
                                route: TemporaryLiveRoute,
                                receipt: String,
                                envelope: RunCommandEnvelope) async
        -> RunDomainReply
    {
        if isGlobalAdmissionFencedNow() {
            return RunDomainReply(.rejected(RunDomainError(.sessionFenced,
                                                           .deletingGuarded)))
        }
        do {
            try requireNoGuard(conversationID: query.conversationID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        guard owners[query.runID] == nil else {
            return RunDomainReply(.rejected(RunDomainError(.duplicateInFlight,
                                                           .launchAlreadyInFlight)))
        }
        let record: RunRecord
        do {
            guard let found = try await route.stores.runs.run(id: query.runID),
                  found.conversationID == query.conversationID else {
                throw RunDomainError(.notFound, .runMissing)
            }
            record = found
            if record.state != query.expectedState {
                throw RunDomainError(.staleRevision, .revisionMismatch)
            }
            try envelope.revisionMatches(
                resourceID: RunWireRevision.runResourceID(query.runID),
                version: record.state)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        guard Self.activeRunStates.contains(record.state)
                || record.state == "failed" || record.state == "interrupted"
                || record.state == "checkpointed" else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState,
                                                           .runNotRetryable)))
        }
        let launch: RunModelAssembly.ResolvedPair
        do {
            guard let modelID = record.modelID, let providerID = record.providerID else {
                throw RunDomainError(.needsConfiguration, .modelDisabled)
            }
            launch = try await assembly.resolveSelected(providerID: providerID,
                                                        modelID: modelID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.needsConfiguration,
                                                           .providerDisabled)))
        }
        switch RuntimeOwnedWorkRegistry.shared.attach(epoch: epoch, kind: .run,
                                                      ownerID: record.id.uuidString) {
        case .attached(let token):
            var ownership = RunOwnership(conversationID: record.conversationID,
                                         runID: record.id, epoch: epoch,
                                         identity: .temporary,
                                         launchToken: issueFence(record.conversationID),
                                         bundle: route.runBundle)
            ownership.commandReceipt = receipt
            ownership.phase = .prepared
            ownership.ownedTokens[RuntimeOwnedWorkKind.run.rawValue] = token
            register(ownership)
            recordDrainEvidence(conversationID: record.conversationID, token: token)
            if retirementFenced || globalFence != nil
                || deleteGuards[record.conversationID] != nil {
                await retire(runID: record.id, terminalSucceeded: false,
                             feedTerminal: false)
                return RunDomainReply(.rejected(
                    RunDomainError(.sessionFenced, .deletingGuarded)))
            }
        case .rejected:
            return RunDomainReply(.rejected(RunDomainError(.sessionFenced,
                                                           .generationRetired)))
        case .invalidIdentity:
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        let gate: CatastrophicActionGate
        do {
            switch RunGateAdmission.admit(context: components.context) {
            case .usable(let admittedGate):
                gate = admittedGate
            case .needsCorpus:
                throw RunDomainError(.needsConfiguration, .corpusAbsent)
            }
            if !components.context.isTransportQualified {
                throw RunDomainError(.transportUnavailable, .transportNotQualified)
            }
        } catch let error as RunDomainError {
            return await failTemporaryRetry(runID: record.id, error: error,
                                            bundle: route.runBundle)
        } catch {
            return await failTemporaryRetry(
                runID: record.id,
                error: RunDomainError(.persistenceUnavailable, .storeReadFailed),
                bundle: route.runBundle)
        }
        let history: [ConversationMessage]
        do {
            history = try await loadRunHistory(
                conversationID: record.conversationID,
                excludingRun: record.id,
                bundle: route.runBundle)
        } catch let error as RunDomainError {
            return await failTemporaryRetry(runID: record.id, error: error,
                                            bundle: route.runBundle)
        } catch {
            return await failTemporaryRetry(
                runID: record.id,
                error: RunDomainError(.persistenceUnavailable, .storeReadFailed),
                bundle: route.runBundle)
        }
        guard let mode = ConversationMode(rawValue: record.conversationMode ?? "chat") else {
            return await failTemporaryRetry(
                runID: record.id,
                error: RunDomainError(.invalidState, .payloadInvalid),
                bundle: route.runBundle)
        }
        let service: ConversationRunService
        do {
            service = try await makeService(
                runID: record.id, conversationID: record.conversationID,
                goal: record.goal, mode: mode, launch: launch,
                history: history, images: [], bundle: route.runBundle,
                draftPolicy: nil,
                gate: gate, workspaceName: nil,
                hostToolCeiling: route.frozenToolCeiling.sorted(by: <),
                environmentID: nil,
                explicitExecutionMode: record.explicitExecutionMode
                    .flatMap(ExplicitExecutionMode.init(rawValue:)))
        } catch let error as RunDomainError {
            return await failTemporaryRetry(runID: record.id, error: error,
                                            bundle: route.runBundle)
        } catch {
            return await failTemporaryRetry(
                runID: record.id,
                error: RunDomainError(.persistenceUnavailable, .storeWriteFailed),
                bundle: route.runBundle)
        }
        liveServices[record.id] = service
        guard var handed = owners[record.id] else {
            return RunDomainReply(.rejected(RunDomainError(.internalError, .internal)))
        }
        handed.phase = .handedOff
        handed.startedEffectEmitted = components.effects.append(
            receipt: receipt, kind: .started,
            detail: ["runID": record.id.uuidString,
                     "resumed": "history"])
        register(handed)
        if let temporary = TemporaryDomainFacade.current(epoch: epoch) {
            await temporary.noteTemporaryRunStarted(
                conversationID: route.conversationID,
                incarnation: route.incarnation,
                runID: record.id)
        }
        // Re-opening the SAME run id is a real new stream incarnation: the
        // previous terminal record must be reset to the non-terminal
        // preparing state BEFORE the service starts. Without this the
        // service's own launch-failure classifier sees the old terminal
        // record and would truthfully do nothing, hiding a real start error.
        var retryRecord = record
        retryRecord.state = "preparing"
        retryRecord.endedAt = nil
        do {
            try await route.stores.runs.saveRun(retryRecord)
        } catch {
            return await failTemporaryRetry(
                runID: record.id,
                error: RunDomainError(.persistenceUnavailable, .storeWriteFailed),
                bundle: route.runBundle)
        }
        ownedLaunchTasks(preparedRunID: record.id, service: service,
                         goal: record.goal, resumeFrom: nil)
        return RunDomainReply(.mutationAccepted(detail: [
            "resumed": "true", "source": "history",
        ]))
    }

    private func failTemporaryRetry(runID: UUID, error: RunDomainError,
                                    bundle: RunPersistenceBundle) async
        -> RunDomainReply
    {
        await markCommittedLaunchAbandoned(runID: runID,
                                           reason: "temporaryRetryFailed",
                                           bundle: bundle)
        await retire(runID: runID, terminalSucceeded: false, feedTerminal: false)
        return RunDomainReply(.rejected(error))
    }

    // MARK: - run.approval.resolve

    /// Read-only proof of the exact local target captured at service assembly.
    /// The executor's existing live routing, policy and workspace checks stay
    /// authoritative after approval; this is only a presentation precondition.
    private func localShellApprovalDetails(waiting: AgentState.WaitingApproval,
        taskID: UUID, runID: UUID, service: ConversationRunService,
        proof: WorkspaceApprovalLaunchProof) async -> ([String: SettingsDomainV1.JSONValue], C02ResolvedExecutionTarget)? {
        guard let owner = owners[runID], owner.conversationID == taskID,
              let frozen = owner.shellApprovalTarget, proof.allowedPaths.isEmpty,
              frozen.target.kind == .localLinux, frozen.target.taskID == taskID,
              frozen.target.workspaceID == proof.workspaceID,
              frozen.pin.runID == runID, frozen.pin.taskID == taskID,
              frozen.pin.rootEpoch == epoch, G02NativeRootEpoch.readback() == epoch,
              let targets = components.executionTargets?.domain else { return nil }
        guard let current = try? await targets.localShellApprovalReadback(taskID: taskID, runID: runID),
              LocalShellApprovalPresentation.samePinnedTarget(frozen, current) else { return nil }
        let currentWorkspace = await LinuxWorkspaceAuthority.approvalWorkspaceReadOnly(runID: runID)
        let latest = await service.snapshot().pendingApproval
        guard ownsLiveService(service, runID: runID, conversationID: taskID),
              owners[runID]?.workspaceApprovalProof == proof,
              owners[runID]?.shellApprovalTarget == frozen,
              G02NativeRootEpoch.readback() == epoch, latest == waiting,
              let currentWorkspace, currentWorkspace.conversationID == taskID,
              currentWorkspace.workspaceID == proof.workspaceID,
              currentWorkspace.rootURL.standardizedFileURL == proof.rootURL.standardizedFileURL else { return nil }
        if WorkspaceApprovalPresentation.isManagedService(waiting.toolCall) {
            guard let details = WorkspaceApprovalPresentation.details(waiting: waiting, launch: proof,
                current: currentWorkspace, conversationID: taskID) else { return nil }
            return (details, frozen)
        }
        guard let shell = RuntimeFacadeLinuxBindings.shared.components?.service,
              let details = LocalShellApprovalPresentation.details(waiting: waiting, target: frozen,
                                                                   workspace: proof, shell: shell) else { return nil }
        return (details, frozen)
    }

    private func scheduleApprovalDetails(waiting: AgentState.WaitingApproval, taskID: UUID,
        runID: UUID, service: ConversationRunService) async -> [String: SettingsDomainV1.JSONValue]? {
        // Fail closed until the actual runtime grant is bound to this exact
        // approval generation and verified by the schedule executor.
        guard G073ScheduleApproval.grantBound else { return nil }
        guard waiting.toolCall.toolName == "task.schedule", case .local = waiting.toolCall.scope,
              let owner = owners[runID], owner.conversationID == taskID,
              owner.epoch == epoch, owner.scheduleApprovalContextCaptured, !owner.cancelRequested,
              fenceIsValid(owner.launchToken), G02NativeRootEpoch.readback() == epoch,
              let resolver = G073TaskScheduleFacade.currentApprovalResolver(epoch: epoch),
              let args = G073ScheduleApproval.arguments(waiting.toolCall.argumentsJSON) else { return nil }
        let context = ToolContext(runID: runID, toolCallID: waiting.toolCall.id,
            scope: waiting.toolCall.scope, cancellation: CancellationToken(),
            environmentID: owner.scheduleApprovalEnvironmentID, conversationID: taskID)
        guard let binding = await resolver(context),
              let details = G073ScheduleApproval.details(args: args, binding: binding),
              await service.snapshot().pendingApproval == waiting,
              ownsLiveService(service, runID: runID, conversationID: taskID),
              let latest = owners[runID], latest.conversationID == taskID, latest.epoch == epoch,
              !latest.cancelRequested, latest.scheduleApprovalContextCaptured,
              latest.scheduleApprovalEnvironmentID == owner.scheduleApprovalEnvironmentID,
              latest.launchToken == owner.launchToken, fenceIsValid(latest.launchToken),
              G02NativeRootEpoch.readback() == epoch else { return nil }
        return details
    }

    private func browserTabApprovalDetails(waiting: AgentState.WaitingApproval, taskID: UUID,
        runID: UUID, service: ConversationRunService, prepareSession: Bool) async -> ([String: SettingsDomainV1.JSONValue], BrowserTabApprovalProof)? {
        guard let args = G04BrowserTabApprovalPresentation.arguments(waiting),
              let owner = owners[runID], owner.conversationID == taskID, owner.epoch == epoch,
              !owner.cancelRequested, fenceIsValid(owner.launchToken),
              let routing = G04BrowserHostRegistry.shared.currentRouting, routing.epoch == epoch, routing.isLive(),
              let browserOwner = try? await routing.ladder.ownerVerified(taskID: taskID),
              // Only "create" may prepare a blank session. Activate/close must
              // review an already existing session; a stale or forged target
              // never causes a browser session (or a release fence) to appear.
              let session = try? await routing.center.approvalSession(for: browserOwner,
                    preparingIfNeeded: prepareSession && args.action == "create"),
              let checked = try? await session.approvalTabProof(action: args.action, tabID: args.tabID),
              checked.owner == browserOwner, checked.sessionID == (await session.sessionID),
              let details = G04BrowserTabApprovalPresentation.details(for: args, proof: checked),
              let currentOwner = try? await routing.ladder.ownerVerified(taskID: taskID), currentOwner == browserOwner,
              await routing.center.existingSession(for: browserOwner) === session,
              await service.snapshot().pendingApproval == waiting,
              ownsLiveService(service, runID: runID, conversationID: taskID),
              let latest = owners[runID], latest.conversationID == taskID, latest.epoch == epoch,
              !latest.cancelRequested, latest.launchToken == owner.launchToken, fenceIsValid(latest.launchToken),
              G02NativeRootEpoch.readback() == epoch, routing.isLive() else { return nil }
        return (details, checked)
    }

    private func browserInteractionApprovalDetails(waiting: AgentState.WaitingApproval, taskID: UUID,
        runID: UUID, service: ConversationRunService) async -> ([String: SettingsDomainV1.JSONValue], BrowserInteractionApprovalProof)? {
        guard let (action, tabID, visualSHA256, visualReason, visualDocument) = G04BrowserInteractionApprovalPresentation.arguments(waiting),
              let owner = owners[runID], owner.conversationID == taskID, owner.epoch == epoch,
              !owner.cancelRequested, fenceIsValid(owner.launchToken),
              let routing = G04BrowserHostRegistry.shared.currentRouting, routing.epoch == epoch, routing.isLive(),
              let browserOwner = try? await routing.ladder.ownerVerified(taskID: taskID),
              let session = await routing.center.existingSession(for: browserOwner),
              let checked = try? await session.approvalInteractionProof(action: action, tabID: tabID, visualSHA256: visualSHA256, visualReason: visualReason, visualDocument: visualDocument),
              checked.owner == browserOwner, checked.sessionID == (await session.sessionID),
              let details = G04BrowserInteractionApprovalPresentation.details(checked),
              let currentOwner = try? await routing.ladder.ownerVerified(taskID: taskID), currentOwner == browserOwner,
              await routing.center.existingSession(for: browserOwner) === session,
              await service.snapshot().pendingApproval == waiting,
              ownsLiveService(service, runID: runID, conversationID: taskID),
              let latest = owners[runID], latest.conversationID == taskID, latest.epoch == epoch,
              !latest.cancelRequested, latest.launchToken == owner.launchToken, fenceIsValid(latest.launchToken),
              G02NativeRootEpoch.readback() == epoch, routing.isLive() else { return nil }
        return (details, checked)
    }

    /// Ephemeral, App-host-only human approval details. No event, diagnostic,
    /// model tool or durable row receives the returned page or file paths.
    public func approvalPresentation(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        let callID: String
        let generation: UUID
        let descriptorID: String
        let deviceTargetDigest: String?
        let shellChunkOffset: Int64?
        let shellChunkToken: String?
        do {
            owner = try envelope.requireTaskAndRun()
            let payload = try RunPayloadReader.Object(envelope.payloadValue ?? .object([:]),
                allowed: ["approvalSchema", "callID", "generation", "expectedDescriptorIdentity", "canonicalTargetDigest", "shellChunkOffset", "presentationToken"])
            guard try payload.string("approvalSchema", maxBytes: 32) == "generation-v1" else {
                throw RunDomainError(.invalidState, .payloadInvalid)
            }
            callID = try payload.string("callID", maxBytes: 128)
            let rawGeneration = try payload.string("generation", maxBytes: 36)
            guard let parsed = UUID(uuidString: rawGeneration),
                  parsed.uuidString.lowercased() == rawGeneration else {
                throw RunDomainError(.invalidState, .payloadInvalid)
            }
            generation = parsed
            descriptorID = try payload.string("expectedDescriptorIdentity", maxBytes: 64)
            deviceTargetDigest = try payload.optionalString("canonicalTargetDigest", maxBytes: 64)
            shellChunkOffset = try payload.optionalInteger("shellChunkOffset", min: 0, max: 2 * 1024 * 1024)
            shellChunkToken = try payload.optionalString("presentationToken", maxBytes: 36)
            guard (shellChunkOffset == nil) == (shellChunkToken == nil),
                  shellChunkOffset == nil || deviceTargetDigest == nil else {
                throw RunDomainError(.invalidState, .payloadInvalid)
            }
            if let digest = deviceTargetDigest {
                guard digest.utf8.count == 64,
                      digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw RunDomainError(.invalidState, .payloadInvalid)
                }
            }
            guard descriptorID.utf8.count == 64,
                  descriptorID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw RunDomainError(.invalidState, .payloadInvalid)
            }
            try envelope.revisionMatches(resourceID: RunWireRevision.approvalResourceID(callID: callID),
                version: RunWireRevision.approvalVersion(generation: generation))
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        guard let ownership = owners[owner.runID], ownership.conversationID == owner.taskID,
              ownership.epoch == epoch, G02NativeRootEpoch.readback() == epoch,
              let service = liveServices[owner.runID], service.conversationID == owner.taskID else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
        }
        guard let waiting = await service.snapshot().pendingApproval,
              waiting.toolCall.id == callID, waiting.generation == generation,
              (WorkspaceApprovalPresentation.toolNames.contains(waiting.toolCall.toolName) ||
               WorkspaceApprovalPresentation.isManagedService(waiting.toolCall) ||
               waiting.toolCall.toolName == "exec.shell" || waiting.toolCall.toolName == "device.act" ||
               waiting.toolCall.toolName == "task.schedule" || waiting.toolCall.toolName == "browser.tab" ||
               G04BrowserInteractionApprovalPresentation.names.contains(waiting.toolCall.toolName)),
              let descriptor = tools.registry.descriptor(named: waiting.toolCall.toolName),
              descriptor.authorizationIdentity == descriptorID else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
        }
        if shellChunkOffset != nil && waiting.toolCall.toolName != "exec.shell" {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        let details: [String: SettingsDomainV1.JSONValue]
        let shellTarget: C02ResolvedExecutionTarget?
        let proof = ownership.workspaceApprovalProof
        let deviceAction = waiting.toolCall.toolName == "device.act"
        let scheduleAction = waiting.toolCall.toolName == "task.schedule"
        let browserTabAction = waiting.toolCall.toolName == "browser.tab"
        let browserInteractionAction = G04BrowserInteractionApprovalPresentation.names.contains(waiting.toolCall.toolName)
        var browserTabProof: BrowserTabApprovalProof?
        var browserInteractionProof: BrowserInteractionApprovalProof?
        if browserInteractionAction {
            guard deviceTargetDigest == nil,
                  let (projected, checked) = await browserInteractionApprovalDetails(waiting: waiting,
                    taskID: owner.taskID, runID: owner.runID, service: service) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
            details = projected; browserInteractionProof = checked; shellTarget = nil
        } else if browserTabAction {
            guard deviceTargetDigest == nil,
                  let (projected, checked) = await browserTabApprovalDetails(waiting: waiting,
                    taskID: owner.taskID, runID: owner.runID, service: service, prepareSession: true) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
            details = projected
            browserTabProof = checked
            shellTarget = nil
        } else if scheduleAction {
            guard deviceTargetDigest == nil,
                  let projected = await scheduleApprovalDetails(waiting: waiting, taskID: owner.taskID,
                    runID: owner.runID, service: service) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
            details = projected
            shellTarget = nil
        } else if deviceAction {
            guard var projected = DeviceActionApprovalPresentation.details(waiting: waiting) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
            projected["canonicalTargetDigest"] = deviceTargetDigest.map { .string($0) } ?? .null
            details = projected
            shellTarget = nil
        } else if waiting.toolCall.toolName == "exec.shell" || WorkspaceApprovalPresentation.isManagedService(waiting.toolCall) {
            guard let proof, deviceTargetDigest == nil else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
            }
            guard let checked = await localShellApprovalDetails(waiting: waiting, taskID: owner.taskID,
                runID: owner.runID, service: service, proof: proof) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
            }
            (details, shellTarget) = checked
        } else {
            guard let proof, deviceTargetDigest == nil else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
            }
            let current = await LinuxWorkspaceAuthority.approvalWorkspaceReadOnly(runID: owner.runID)
            let latestWaiting = await service.snapshot().pendingApproval
            guard latestWaiting == waiting,
                  let checked = WorkspaceApprovalPresentation.details(waiting: waiting, launch: proof,
                      current: current, conversationID: owner.taskID) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
            }
            details = checked
            shellTarget = nil
        }
        guard ownsLiveService(service, runID: owner.runID, conversationID: owner.taskID),
              (deviceAction || scheduleAction || browserTabAction || browserInteractionAction || owners[owner.runID]?.workspaceApprovalProof == proof),
              G02NativeRootEpoch.readback() == epoch,
              tools.registry.descriptor(named: waiting.toolCall.toolName)?.authorizationIdentity == descriptorID,
              let digest = WorkspaceApprovalPresentation.bindingDigest(waiting: waiting, details: details) else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
        }
        if deviceAction && deviceTargetDigest == nil {
            let page: SettingsDomainV1.JSONValue = .object([
                "schema": .string("floe.approval-presentation/1"),
                "conversationID": .string(owner.taskID.uuidString), "runID": .string(owner.runID.uuidString),
                "callID": .string(callID), "generation": .string(generation.uuidString.lowercased()),
                "presentationToken": .null, "canonicalTargetDigest": .null,
                "presentation": RunSnapshotWireBuilder.approvalPresentation(waiting, descriptor: descriptor,
                    workspaceDetails: details, workspaceVerified: false),
            ])
            let bytes = FacadeFrameBudget.serializedBytes(Self.unwrap(page))
            return RunDomainReply(.completedPage(page: RunTypedPage(object: page, pageBytes: bytes), nextCursor: nil))
        }
        let binding = WorkspaceApprovalReceiptStore.Binding(
            epoch: epoch, taskID: owner.taskID, runID: owner.runID, callID: callID,
            generation: generation, descriptorIdentity: descriptorID, workspaceProof: (deviceAction || scheduleAction || browserTabAction || browserInteractionAction) ? nil : proof, digest: digest,
            shellTarget: shellTarget, deviceTargetDigest: deviceTargetDigest, browserTabProof: browserTabProof,
            browserInteractionProof: browserInteractionProof)
        if let offset = shellChunkOffset, let token = shellChunkToken {
            guard waiting.toolCall.toolName == "exec.shell", shellTarget != nil,
                  workspaceApprovalReceipts.matches(token, binding: binding, now: ProcessInfo.processInfo.systemUptime),
                  let data = LocalShellApprovalPresentation.privatePayload(waiting: waiting),
                  let slice = LocalShellApprovalPresentation.privateChunk(data, offset: Int(offset)) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
            let chunk: SettingsDomainV1.JSONValue = .object([
                "schema": .string("floe.shell-approval-chunk/1"),
                "conversationID": .string(owner.taskID.uuidString), "runID": .string(owner.runID.uuidString),
                "callID": .string(callID), "generation": .string(generation.uuidString.lowercased()),
                "offset": .integer(offset), "totalBytes": .integer(Int64(data.count)),
                "sha256": .string(RunWireDigest.sha256Hex(data)),
                "dataBase64": .string(slice.data.base64EncodedString()),
                "nextOffset": slice.nextOffset.map { .integer(Int64($0)) } ?? .null,
            ])
            let bytes = FacadeFrameBudget.serializedBytes(Self.unwrap(chunk))
            guard bytes <= 40_000 else {
                return RunDomainReply(.rejected(RunDomainError(.payloadTooLarge, .payloadTooLarge)))
            }
            return RunDomainReply(.completedPage(page: RunTypedPage(object: chunk, pageBytes: bytes), nextCursor: nil))
        }
        guard let token = workspaceApprovalReceipts.issue(binding, now: ProcessInfo.processInfo.systemUptime) else {
            return RunDomainReply(.rejected(RunDomainError(.capabilityNotUsable, .internal)))
        }
        let page: SettingsDomainV1.JSONValue = .object([
            "schema": .string("floe.approval-presentation/1"),
            "conversationID": .string(owner.taskID.uuidString),
            "runID": .string(owner.runID.uuidString),
            "callID": .string(callID),
            "generation": .string(generation.uuidString.lowercased()),
            "presentationToken": .string(token),
            "presentation": RunSnapshotWireBuilder.approvalPresentation(waiting, descriptor: descriptor,
                    workspaceDetails: details, workspaceVerified: (deviceAction || scheduleAction || browserTabAction || browserInteractionAction) ? false : nil),
        ])
        var finalPage = page
        if deviceAction, let deviceTargetDigest, case .object(var fields) = page {
            fields["canonicalTargetDigest"] = .string(deviceTargetDigest)
            finalPage = .object(fields)
        }
        let bytes = FacadeFrameBudget.serializedBytes(Self.unwrap(finalPage))
        guard bytes <= 40_000 else {
            _ = workspaceApprovalReceipts.consume(token, matching: binding, now: ProcessInfo.processInfo.systemUptime)
            return RunDomainReply(.rejected(RunDomainError(.payloadTooLarge, .payloadTooLarge)))
        }
        return RunDomainReply(.completedPage(page: RunTypedPage(object: finalPage, pageBytes: bytes), nextCursor: nil))
    }

    public func resolveApproval(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        let query: RunApprovalResolveQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try RunApprovalResolveQuery.parse(payload: envelope.payloadValue,
                                                      owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        guard owners[query.runID] != nil, let service = liveServices[query.runID],
              service.conversationID == query.conversationID else {
            return RunDomainReply(.rejected(RunDomainError(.notFound, .runMissing)))
        }
        let snapshot = await service.snapshot()
        guard let waiting = snapshot.pendingApproval else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalNotPending)))
        }
        guard waiting.toolCall.id == query.callID else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState,
                                                           .approvalGenerationMismatch)))
        }
        guard let descriptor = tools.registry.descriptor(named: waiting.toolCall.toolName),
              descriptor.authorizationIdentity == query.expectedDescriptorIdentity else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
        }
        guard RunWireRevision.approvalVersion(generation: waiting.generation)
                == query.expectedApprovalVersion else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }
        do {
            try envelope.revisionMatches(
                resourceID: RunWireRevision.approvalResourceID(callID: waiting.toolCall.id),
                version: query.expectedApprovalVersion)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionAbsent)))
        }
        let fileTools = WorkspaceApprovalPresentation.toolNames
        let managedService = WorkspaceApprovalPresentation.isManagedService(waiting.toolCall)
        // A positively pinned SSH target keeps its existing remote approval
        // path. An unknown target cannot be relabelled as local or remote.
        let localShell: Bool
        if case .allow = query.branch, waiting.toolCall.toolName == "exec.shell" || managedService {
            guard let pinned = owners[query.runID]?.shellApprovalTarget,
                  pinned.target.taskID == query.conversationID,
                  pinned.pin.runID == query.runID, pinned.pin.rootEpoch == epoch,
                  !managedService || pinned.target.kind == .localLinux else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
            localShell = pinned.target.kind == .localLinux
        } else {
            localShell = false
        }
        // Existing navigation/launch approval remains unchanged. Node actions
        // need the separate host-verified target and a one-use receipt.
        let deviceActionNeedsPresentation: Bool = {
            guard waiting.toolCall.toolName == "device.act",
                  let raw = try? JSONSerialization.jsonObject(with: waiting.toolCall.argumentsJSON) as? [String: Any],
                  let action = raw["action"] as? String else { return waiting.toolCall.toolName == "device.act" }
            return !["back", "home", "launch"].contains(action)
        }()
        let scheduleAction = waiting.toolCall.toolName == "task.schedule"
        let browserTabAction = waiting.toolCall.toolName == "browser.tab"
        let browserInteractionAction = G04BrowserInteractionApprovalPresentation.names.contains(waiting.toolCall.toolName)
        let needsPresentation = fileTools.contains(waiting.toolCall.toolName) || localShell || deviceActionNeedsPresentation || scheduleAction || browserTabAction || browserInteractionAction
        var workspaceClaim: WorkspaceApprovalReceiptStore.Claim?
        var expectedScheduleDigest: String?
        var expectedBrowserTabProof: BrowserTabApprovalProof?
        var expectedBrowserInteractionProof: BrowserInteractionApprovalProof?
        if case .allow = query.branch, needsPresentation {
            guard let token = query.presentationToken,
                  let tokenUUID = UUID(uuidString: token), tokenUUID.uuidString.lowercased() == token,
                  let claim = workspaceApprovalReceipts.take(token, now: ProcessInfo.processInfo.systemUptime) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
            workspaceClaim = claim
        }
        // Grant scope is re-DERIVED from the LIVE request (call-bound +
        // descriptor identity); the payload never carries scope/host/paths.
        let decision: ApprovalDecision
        switch query.branch {
        case .deny:
            decision = .deny(reason: query.denyReason ?? "User denied the action")
        case .allow:
            let ownershipChanged = await workspaceOwnershipChanged(
                conversationID: query.conversationID,
                toolName: waiting.toolCall.toolName)
            if ownershipChanged {
                // An unverifiable workspace grant NEVER becomes an allow.
                decision = .deny(reason: "task workspace ownership changed after approval was requested")
            } else {
                decision = .allow(
                    scope: RunApprovalScopeBinding.scope(
                        for: waiting.toolCall,
                        descriptorLookup: { _ in descriptor }),
                    expiresAt: nil)
            }
        }
        if case .allow = query.branch,
           needsPresentation {
            guard let owner = owners[query.runID], owner.conversationID == query.conversationID,
                  G02NativeRootEpoch.readback() == owner.epoch else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
            }
            let proof = owner.workspaceApprovalProof
            let details: [String: SettingsDomainV1.JSONValue]
            let shellTarget: C02ResolvedExecutionTarget?
            if browserInteractionAction {
                guard query.canonicalTargetDigest == nil,
                      let (projected, checked) = await browserInteractionApprovalDetails(waiting: waiting,
                        taskID: query.conversationID, runID: query.runID, service: service) else {
                    return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
                }
                details = projected; shellTarget = nil; expectedBrowserInteractionProof = checked
            } else if browserTabAction {
                guard query.canonicalTargetDigest == nil,
                      let (projected, checked) = await browserTabApprovalDetails(waiting: waiting,
                        taskID: query.conversationID, runID: query.runID, service: service, prepareSession: false) else {
                    return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
                }
                details = projected
                shellTarget = nil
                expectedBrowserTabProof = checked
            } else if scheduleAction {
                guard query.canonicalTargetDigest == nil,
                      let projected = await scheduleApprovalDetails(waiting: waiting, taskID: query.conversationID,
                        runID: query.runID, service: service),
                      let digest = G073ScheduleApproval.digest(projected) else {
                    return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
                }
                details = projected
                shellTarget = nil
                expectedScheduleDigest = digest
            } else if deviceActionNeedsPresentation {
                guard let targetDigest = query.canonicalTargetDigest, targetDigest.utf8.count == 64,
                      targetDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      var projected = DeviceActionApprovalPresentation.details(waiting: waiting) else {
                    return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
                }
                projected["canonicalTargetDigest"] = .string(targetDigest)
                details = projected
                shellTarget = nil
            } else if waiting.toolCall.toolName == "exec.shell" || managedService {
                guard let proof, query.canonicalTargetDigest == nil else {
                    return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
                }
                guard let checked = await localShellApprovalDetails(waiting: waiting, taskID: query.conversationID,
                    runID: query.runID, service: service, proof: proof) else {
                    return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
                }
                (details, shellTarget) = checked
            } else {
                guard let proof, query.canonicalTargetDigest == nil else {
                    return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
                }
                let current = await LinuxWorkspaceAuthority.approvalWorkspaceReadOnly(runID: query.runID)
                guard let checked = WorkspaceApprovalPresentation.details(waiting: waiting, launch: proof,
                    current: current, conversationID: query.conversationID) else {
                    return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
                }
                details = checked
                shellTarget = nil
            }
            guard ownsLiveService(service, runID: query.runID, conversationID: query.conversationID),
                  (deviceActionNeedsPresentation || scheduleAction || browserTabAction || browserInteractionAction || owners[query.runID]?.workspaceApprovalProof == proof),
                  G02NativeRootEpoch.readback() == owner.epoch,
                  let digest = WorkspaceApprovalPresentation.bindingDigest(waiting: waiting, details: details),
                  let claim = workspaceClaim else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalWorkspaceOwnershipChanged)))
            }
            let binding = WorkspaceApprovalReceiptStore.Binding(
                epoch: owner.epoch, taskID: query.conversationID, runID: query.runID,
                callID: waiting.toolCall.id, generation: waiting.generation,
                descriptorIdentity: query.expectedDescriptorIdentity,
                workspaceProof: (deviceActionNeedsPresentation || scheduleAction || browserTabAction || browserInteractionAction) ? nil : proof, digest: digest,
                shellTarget: shellTarget, deviceTargetDigest: query.canonicalTargetDigest, browserTabProof: expectedBrowserTabProof,
                browserInteractionProof: expectedBrowserInteractionProof)
            guard claim.expiresAt > ProcessInfo.processInfo.systemUptime, claim.binding == binding else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
        }
        guard tools.registry.descriptor(named: waiting.toolCall.toolName)?.authorizationIdentity ==
                query.expectedDescriptorIdentity else {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
        }
        if let expectedScheduleDigest {
            guard G073ScheduleApprovalGate.shared.stage(run: query.runID, call: waiting.toolCall.id,
                                                         grant: waiting.generation,
                                                         digest: expectedScheduleDigest) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
        }
        if let expectedBrowserTabProof {
            guard G04BrowserTabApprovalGate.shared.stage(run: query.runID, call: waiting.toolCall.id,
                grant: waiting.generation, proof: expectedBrowserTabProof) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
        }
        if let expectedBrowserInteractionProof {
            guard G04BrowserInteractionApprovalGate.shared.stage(run: query.runID, call: waiting.toolCall.id,
                grant: waiting.generation, proof: expectedBrowserInteractionProof) else {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalGenerationMismatch)))
            }
        }
        let accepted = await service.resolveApproval(decision, matching: waiting)
        guard accepted else {
            if expectedScheduleDigest != nil {
                G073ScheduleApprovalGate.shared.discard(run: query.runID, call: waiting.toolCall.id, grant: waiting.generation)
            }
            if expectedBrowserTabProof != nil {
                G04BrowserTabApprovalGate.shared.discard(run: query.runID, call: waiting.toolCall.id, grant: waiting.generation)
            }
            if expectedBrowserInteractionProof != nil {
                G04BrowserInteractionApprovalGate.shared.discard(run: query.runID, call: waiting.toolCall.id, grant: waiting.generation)
            }
            let still = await service.snapshot().pendingApproval?.toolCall.id
            if still != waiting.toolCall.id {
                return RunDomainReply(.rejected(RunDomainError(.invalidState, .approvalNotPending)))
            }
            return RunDomainReply(.rejected(RunDomainError(.invalidState,
                                                           .approvalGenerationMismatch)))
        }
        // TRUE exactly when accepted into the run. Card retirement happens
        // ONLY on the durable/live approvalResolved receipt for this same
        // run+call (event.poll); this reply never claims that record
        // already exists.
        return RunDomainReply(.mutationAccepted(detail: [
            "bound": "true", "awaitReceipt": "approvalResolved",
            "callID": waiting.toolCall.id]))
    }

    private func workspaceOwnershipChanged(conversationID: UUID, toolName: String) async -> Bool {
        guard toolName.hasPrefix("workspace.") else { return false }
        // Canonical ownership proof through the ORIGINAL workspace store:
        // missing owner row (or store failure) counts as CHANGED (fail
        // closed — an unverifiable ownership grant is never honored).
        do {
            _ = try await components.workspaceStore.taskPolicy(conversationID: conversationID)
            return false
        } catch {
            return true
        }
    }

    // MARK: - run.policy.update

    public func policyUpdate(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        let query: RunPolicyUpdateQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try RunPolicyUpdateQuery.parse(payload: envelope.payloadValue, owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        let current: TaskPolicy
        do {
            current = try await components.workspaceStore.taskPolicy(
                conversationID: query.conversationID)
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        guard RunWireRevision.taskPolicyVersion(updatedAt: current.updatedAt)
                == query.expectedPolicyVersion else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }
        do {
            try envelope.revisionMatches(
                resourceID: RunWireRevision.taskPolicyResourceID(query.conversationID),
                version: query.expectedPolicyVersion)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionAbsent)))
        }
        var updated = current
        updated.approvalMode = query.approvalMode.rawValue
        updated.networkAllowed = query.networkAllowed ?? current.networkAllowed
        updated.uploadAllowed = query.uploadAllowed ?? current.uploadAllowed
        updated.credentialsAllowed = query.credentialsAllowed ?? current.credentialsAllowed
        updated.remoteExecutionAllowed = query.remoteExecutionAllowed ?? current.remoteExecutionAllowed
        updated.browserControlAllowed = query.browserControlAllowed ?? current.browserControlAllowed
        updated.updatedAt = Date()
        do {
            try await components.workspaceStore.saveTaskPolicy(updated)
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeWriteFailed)))
        }
        var applied = "false"
        if let service = liveServices[query.runID],
           service.conversationID == query.conversationID {
            let policy = await assembly.approvalPolicy(for: updated,
                                                       primaryModel: service.primaryModel)
            await service.updateApprovalPolicy(policy)
            applied = "true"
        }
        return RunDomainReply(.mutationAccepted(detail: [
            "appliedToLiveRun": applied,
            "policyVersion": RunWireRevision.taskPolicyVersion(updatedAt: updated.updatedAt)]))
    }

    // MARK: - run.skillcancel

    public func skillCancel(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        let query: RunSkillCancelQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try RunSkillCancelQuery.parse(payload: envelope.payloadValue, owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        guard owners[query.runID] != nil else {
            return RunDomainReply(.rejected(RunDomainError(.notFound, .runMissing)))
        }
        guard let port = components.toolCancellation else {
            // RB6 registry binding pending: an honest typed refusal — never
            // an invented Linux job id, never a silent success.
            return RunDomainReply(.rejected(RunDomainError(.capabilityNotUsable,
                                                           .skillCancellationUnbound)))
        }
        let record: RunRecord
        do {
            record = try await durableRecord(query.runID, conversationID: query.conversationID)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.persistenceUnavailable,
                                                           .storeReadFailed)))
        }
        guard query.expectedState == record.state else {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionMismatch)))
        }
        do {
            try envelope.revisionMatches(
                resourceID: RunWireRevision.runResourceID(query.runID),
                version: record.state)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.staleRevision, .revisionAbsent)))
        }
        let cancelled = await port.cancelOwnedTool(runID: query.runID,
                                                   callID: query.callID,
                                                   epoch: epoch)
        guard cancelled else {
            return RunDomainReply(.rejected(RunDomainError(.notFound, .childMissing)))
        }
        return RunDomainReply(.mutationAccepted(detail: ["cancelled": "true"]))
    }

    // MARK: - reads

    public func snapshot(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        do {
            owner = try envelope.requireTaskAndRun()
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        // Reads use the RUN'S OWN bundle: an owned run already carries its
        // immutable identity; a terminal live-temporary run whose ownership
        // retired still reads the SAME session RAM store while the session
        // is live. No durable singleton is ever substituted for a known
        // temporary run (and no RAM store is used for an ordinary one).
        var readBundle: RunPersistenceBundle? = owners[owner.runID]?.bundle
        if readBundle == nil,
           let route = await TemporaryLiveRouting.route(
            epoch: epoch, conversationID: owner.taskID) {
            readBundle = route.runBundle
        }
        let metadataOnly: Bool
        do {
            let supplied = envelope.payloadValue ?? .object([:])
            let value: SettingsDomainV1.JSONValue
            if case .null = supplied { value = .object([:]) }
            else { value = supplied }
            let payload = try RunPayloadReader.Object(value,
                allowed: ["metadataOnly", "releaseTextHandles"])
            metadataOnly = try payload.optionalBool("metadataOnly") ?? false
            let values = try payload.optionalArray("releaseTextHandles", maxItems: 32) ?? []
            let handles = try values.map { value -> String in
                guard case .string(let handle) = value,
                      handle.hasPrefix(FacadeContentReader.Limits.handlePrefix),
                      handle.utf8.count == FacadeContentReader.Limits.handlePrefix.utf8.count
                        + FacadeContentReader.Limits.handleHexLength else {
                    throw RunDomainError(.invalidState, .payloadInvalid)
                }
                return handle
            }
            // Validate the ENTIRE acknowledgement before releasing any blob.
            for handle in handles {
                if let claimed = contentHandles[handle],
                   claimed.runID != owner.runID || claimed.conversationID != owner.taskID
                    || claimed.epoch != epoch {
                    throw RunDomainError(.invalidState, .payloadInvalid)
                }
            }
            for handle in handles where contentHandles[handle] != nil {
                components.content.release(handle: handle)
                contentHandles.removeValue(forKey: handle)
            }
            contentHandleOrder.removeAll { contentHandles[$0] == nil }
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        let requestID = UUID()
        let registry = tools.registry
        let reply = await RunSnapshotWireBuilder.build(
            domain: self, components: components,
            query: SnapshotQuery(conversationID: owner.taskID, runID: owner.runID),
            ownership: owners[owner.runID],
            liveService: liveServices[owner.runID],
            readBundle: readBundle, metadataOnly: metadataOnly,
            snapshotRequestID: requestID,
            descriptorLookup: { registry.descriptor(named: $0) })
        if case .completedPage = reply.outcome { return reply }
        // Failed page construction must not strand handles never delivered
        // to a client. The request token isolates concurrent reads/owners.
        let abandoned = contentHandles.keys.filter {
            contentHandles[$0]?.snapshotRequestID == requestID
        }
        for handle in abandoned {
            components.content.release(handle: handle)
            contentHandles.removeValue(forKey: handle)
        }
        contentHandleOrder.removeAll { contentHandles[$0] == nil }
        return reply
    }

    func ownsLiveService(_ service: ConversationRunService?, runID: UUID,
                         conversationID: UUID) -> Bool {
        guard let service, let current = liveServices[runID], current === service,
              let owner = owners[runID], owner.epoch == epoch,
              owner.conversationID == conversationID else { return false }
        return true
    }

    public func childList(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        do {
            owner = try envelope.requireTaskAndRun()
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        return await RunSnapshotWireBuilder.childList(
            domain: self, components: components,
            query: ChildListQuery(conversationID: owner.taskID, parentRunID: owner.runID))
    }

    public func childEntries(envelope: RunCommandEnvelope) async -> RunDomainReply {
        let owner: OwnerIdentity
        let query: ChildEntriesQuery
        do {
            owner = try envelope.requireTaskAndRun()
            query = try ChildEntriesQuery.parse(payload: envelope.payloadValue, owner: owner)
        } catch let error as RunDomainError {
            return RunDomainReply(.rejected(error))
        } catch {
            return RunDomainReply(.rejected(RunDomainError(.invalidState, .payloadInvalid)))
        }
        return await RunSnapshotWireBuilder.childEntries(domain: self,
                                                         components: components,
                                                         query: query)
    }

    /// Run-scoped continuation reads (snapshot handles). Validation is
    /// owner-bound: a foreign/retired handle is a typed notFound, and the
    /// content itself came from the ORIGINAL stores (never model-staged bytes).
    public func readRunContent(handle: String, offset: Int, maxBytes: Int,
                               runID: UUID, conversationID: UUID) async
        -> FacadeContentReader.ReadOutcome {
        guard let owner = contentHandles[handle],
              owner.runID == runID, owner.conversationID == conversationID,
              owner.epoch == epoch else { return .notFound }
        return components.content.read(handle: handle, offset: offset, maxBytes: maxBytes)
    }

    /// The conversation-scoped content channel also serves that task's run
    /// snapshots. The opaque handle resolves its native run identity; the
    /// caller cannot supply another run, path or epoch as authority.
    public func readOwnedRunContent(handle: String, offset: Int, maxBytes: Int,
                                    conversationID: UUID) async
        -> FacadeContentReader.ReadOutcome {
        guard let owner = contentHandles[handle],
              owner.conversationID == conversationID,
              owner.epoch == epoch else { return .notFound }
        return await readRunContent(handle: handle, offset: offset, maxBytes: maxBytes,
                                    runID: owner.runID, conversationID: conversationID)
    }

    // MARK: - Shared internals (used by RunTrack + lifecycle)

    private func shouldAbortBeforeEffects(_ runID: UUID) -> Bool {
        guard let ownership = owners[runID] else { return true }
        return ownership.cancelRequested
    }

    private func notesTaskLaunchCancelled(_ runID: UUID, _ token: LaunchEpochFence.Token) -> Bool {
        shouldAbortBeforeEffects(runID) || !fenceIsValid(token)
    }

    /// Restart/resume provenance: the immutable run row is authoritative; an
    /// older checkpoint is only a fallback when the row has no recorded value
    /// (a checkpoint written before the row column existed). Absence stays nil
    /// on both sides and is NEVER defaulted to `agent`.
    static func resumedExplicitExecutionMode(record: RunRecord,
                                             checkpoint: AgentCheckpoint?)
        -> ExplicitExecutionMode? {
        if let raw = record.explicitExecutionMode,
           let value = ExplicitExecutionMode(rawValue: raw) {
            return value
        }
        return checkpoint?.explicitExecutionMode
    }

    private func refuseLaunch(runID: UUID, error: RunDomainError) -> RunDomainReply {
        // C02 task continuity: a proven store refusal records a durable,
        // nonsecret pause marker before the owner is released. The original
        // error/reply bytes are unchanged. Best-effort only: this path must
        // never block or mask the real refusal.
        if error.code == .persistenceUnavailable {
            let taskID = owners[runID]?.conversationID
            Task { @Sendable in
                _ = await C02TaskContinuityRuntimeHost.notePersistenceUnavailable(
                    taskID: taskID, runID: runID)
            }
        }
        if var ownership = owners[runID] {
            if let token = ownership.ownedTokens.removeValue(
                forKey: RuntimeOwnedWorkKind.run.rawValue) {
                RuntimeOwnedWorkRegistry.shared.detach(token)
            }
            unregister(ownership)
        }
        return RunDomainReply(.rejected(error))
    }

    /// A stop during service assembly may already own termination.
    private func abandonPreparedLaunch(_ expected: RunOwnership, reason: String) async {
        let runID = expected.runID
        guard var owner = owners[runID], owner.instanceID == expected.instanceID,
              owner.phase == .prepared else { return }
        owner.phase = .terminating
        register(owner)
        await markCommittedLaunchAbandoned(runID: runID, reason: reason, bundle: owner.bundle)
        await retire(runID: runID, terminalSucceeded: false, feedTerminal: false)
    }

    /// C1: durable marking of an abandoned committed launch through the
    /// RUN'S OWN bundle (ordinary → SQLite store; temporary → the RAM
    /// store, which is the authority there), using ONLY the original APIs
    /// and a `preparing`-scoped state CAS (never overwriting a real
    /// terminal the runtime already published). The failed stage stays
    /// observable through the run's own event thread.
    func markCommittedLaunchAbandoned(runID: UUID, reason: String,
                                      bundle: RunPersistenceBundle) async {
        do {
            guard let record = try await bundle.runs.run(id: runID),
                  record.state == "preparing" else { return }
            try await bundle.runs.updateRunState(id: runID, state: "failed", endedAt: Date())
            _ = try await bundle.runs.appendEvent(
                runID: runID, kind: .status,
                payloadJSON: Self.jsonString(["state": "failed", "reason": reason]))
            _ = try await bundle.runs.appendEvent(
                runID: runID, kind: .terminal,
                payloadJSON: Self.jsonString(["terminal": "failed", "recoverable": "true"]))
            lastObservedState[runID] = "failed"
        } catch {
            // Marking failed: the state remains `preparing`; the retry path
            // and the bootstrap recovery (next open) handle it honestly.
        }
    }

    /// The single retirement path. The caller runs AFTER the final durable
    /// writes are visible. Detaches exact tokens LAST, retires the delegate
    /// registry and consumer, feeds the P8 terminal-success hook exactly
    /// once, and clears ownership. A late callback for a retired/foreign
    /// epoch re-registers nothing.
    func retire(runID: UUID, terminalSucceeded: Bool, feedTerminal: Bool) async {
        guard let ownership = owners[runID] else { return }
        _ = requestG04NativeRunStop(runID: runID, conversationID: ownership.conversationID)
        await automaticReasoningEffortCoordinator.cancelAndForget(runID: runID)
        await tools.retireDelegate(runID: runID)
        guard owners[runID]?.instanceID == ownership.instanceID else { return }
        if let token = ownership.consumerToken {
            components.events.detachConsumer(token)
        }
        // Release every continuation handle owned by this run.
        for handle in contentHandleOrder where contentHandles[handle]?.runID == runID {
            components.content.release(handle: handle)
            contentHandles[handle] = nil
        }
        contentHandleOrder.removeAll { contentHandles[$0] == nil }
        // Detach the remaining exact owned tokens (tool/child/run) — the
        // final writes above already landed, so this is real completion.
        for token in ownership.ownedTokens.values {
            RuntimeOwnedWorkRegistry.shared.detach(token)
        }
        unregister(ownership)
        // A temporary run's REAL terminal is also reflected in the RB5
        // session's owned-run ledger (status/temp.end cancel dispatch only;
        // the RB1 tokens above are already detached at real completion).
        if ownership.identity == .temporary,
           let temporary = TemporaryDomainFacade.current(epoch: epoch),
           let route = await temporary.liveRoute(
            conversationID: ownership.conversationID) {
            await temporary.noteTemporaryRunRetired(
                conversationID: ownership.conversationID,
                incarnation: route.incarnation,
                runID: ownership.runID)
        }
        // Honest late-cancel bookkeeping (bounded): remember the id this
        // generation retired so a cancel arriving after retirement answers
        // alreadyRequested rather than runMissing.
        if !retiredRunSet.contains(runID) {
            retiredRunSet.insert(runID)
            retiredRuns.append(runID)
            if retiredRuns.count > 8_192 {
                let evicted = retiredRuns.removeFirst()
                retiredRunSet.remove(evicted)
            }
        }
        RunTaskBox.clear(runID: runID)
        lastObservedState[runID] = nil
        // G07.3B scheduled-occurrence settlement: called exactly once per
        // REAL top-level ordinary run retirement (the ownership entry above
        // is already removed, so no later duplicate can reach it). The
        // service settles the bound occurrence and enqueues `.afterSuccess`
        // dependents only when the durable terminal is a clean success.
        if ownership.identity == .ordinary,
           let scheduleCompletion = components.scheduleCompletion {
            await scheduleCompletion.runTerminal(
                runID: runID, succeeded: terminalSucceeded,
                cancelled: false, summary: nil, at: Date())
        }
        // Intelligence hook #2: the ACTUAL terminal truth for an ORDINARY
        // run, exactly once per run identity (restart never re-feeds an
        // old epoch). The feed is DISPATCHED as a real owned maintenance
        // Task (lease acquired now, released when the handler returns) —
        // retirement itself NEVER blocks on a stalled source-index /
        // organize / generation feed, so the terminal is visible and the
        // ownership tokens settle immediately (RUN-S3 repair). A temporary
        // identity never feeds anything.
        if feedTerminal, ownership.identity == .ordinary,
           !feedTerminalsDone.contains(runID),
           components.intelligenceFeed != nil {
            feedTerminalsDone.insert(runID)
            dispatchIntelligenceFeed(
                runID: runID,
                .terminal(RunIntelligenceCompletionEvent(
                    rootEpoch: epoch, runID: runID, conversationID: ownership.conversationID,
                    temporaryAtStart: false, frozenTemporaryRun: false,
                    ordinarySurface: true, succeeded: terminalSucceeded)))
        }
        // goal-core batch: the ORIGINAL post-run goal lane dispatches ONLY
        // from the REAL completed terminal of an ordinary goal-mode run
        // (exact-settle sites pass feedTerminal && terminalSucceeded; the
        // abandoned-launch and non-completed paths never do). Temporary runs
        // never registered and cannot enter. The frozen identity and the
        // registration clear at this real retirement — the in-process lane
        // dies with the generation exactly like the original; recovery
        // stays user-launched goal mode / checkpoint resume (no startup or
        // timer resurrection, no WorkManager).
        if ownership.identity == .ordinary {
            if feedTerminal, terminalSucceeded, goalModeRuns.contains(runID),
               let route = frozenRoutes[runID], !retirementFenced {
                dispatchGoalReview(runID: runID,
                                   conversationID: ownership.conversationID,
                                   frozen: route,
                                   bundle: ownership.bundle)
            }
            goalModeRuns.remove(runID)
            frozenRoutes[runID] = nil
            // G04R2 queue-input repair — iOS parity
            // (ConversationCenter.swift:5456): a REAL completed/failed
            // ordinary terminal launches the next queued user input. The
            // drain is ONE bounded owned maintenance task (registry lease,
            // delete/shutdown-waited); every refusal restores the durable
            // row to `queued` — never a fake launch, never a dropped row.
            // Sibling live runs skip here and re-drain at their own real
            // terminal (the run this call retired is already unregistered).
            if feedTerminal {
                // C09 QREV-01: the REAL terminal being retired is the settle-
                // publication anchor — the host arms its queue watch exactly
                // on this terminal's close, so the lane's durable fact lands
                // where that watch reads (delivered through the binder at any
                // attach timing, or typed-degraded via the existing
                // `resyncRequired`). Nil-anchor callers keep the frozen
                // baseline behavior.
                dispatchQueuedInputDrain(conversationID: ownership.conversationID,
                                         bundle: ownership.bundle,
                                         anchorRunID: runID)
            }
        }
    }

    /// Launch-call failure landing after the durable commit: the blocking
    /// service call threw. If the runtime already reached its own terminal
    /// (the track task observes it), this defers to that retirement. The
    /// run's OWN bundle performs the marking and record read.
    func launchCallFailed(runID: UUID, error: Error) async {
        guard let ownership = owners[runID] else { return }
        let bundle = ownership.bundle
        let record = try? await bundle.runs.run(id: runID)
        if let record, !Self.activeRunStates.contains(record.state) {
            return   // terminal already durable; track task retires
        }
        await markCommittedLaunchAbandoned(
            runID: runID,
            reason: error is CancellationError ? "cancelledDuringStart" : "startCallFailed",
            bundle: bundle)
        await retire(runID: runID, terminalSucceeded: false, feedTerminal: false)
    }

    /// Live P8 feed leases for one conversation (the delete drain waits
    /// for this to reach zero — the REAL completion proof, never a timer).
    /// The acquire/release pair lives in RuntimeFacadeRunAssembly.swift
    /// (RUN-S3 repair: lease acquired before the dispatching await, held
    /// by a real owned maintenance Task until the handler returns).
    /// goal-core batch: the post-run goal review lane leases the SAME kind
    /// of exact `.conversation` tokens (separate map, same drain gate) — a
    /// conversation delete therefore waits an in-flight review/continuation
    /// to its REAL completion too, never a detach-on-cancel false quiescence.
    /// G04 also holds independent conversation IO leases under this existing
    /// drain gate; they do not increment P8 delivery statistics.
    func feedLeaseCount(conversationID: UUID) -> Int {
        (feedLeases[conversationID]?.count ?? 0)
            + (goalReviewLeases[conversationID]?.count ?? 0)
            + (workspaceOperationLeases[conversationID]?.count ?? 0)
    }

    /// Feed leases that THIS drain watched through to real handler return.
    /// The release hook removed each entry when the handler returned; a
    /// monotonic per-conversation counter records how many were observed
    /// (pruned at the trusted terminal when no guard is open).
    func drainCompletedFeedLeaseCount(conversationID: UUID) -> Int {
        feedDeliveredObserved[conversationID] ?? 0
    }

    internal var feedDeliveredObserved: [UUID: Int] = [:]

    /// Run-scoped CONTROL read over the run's OWN bundle. An owned run
    /// already carries its immutable bundle; a terminal temporary run whose
    /// ownership retired still reads the live session's RAM store. An
    /// ordinary unowned run falls back to the exact durable read. A known
    /// temporary conversation never reads the durable singleton.
    func controlRunRecord(_ runID: UUID, conversationID: UUID) async throws
        -> RunRecord
    {
        let store: any RunStore
        if let bundle = owners[runID]?.bundle {
            store = bundle.runs
        } else if let route = await TemporaryLiveRouting.route(
            epoch: epoch, conversationID: conversationID) {
            store = route.stores.runs
        } else {
            store = durable.runs
        }
        let record: RunRecord?
        do {
            record = try await store.run(id: runID)
        } catch {
            throw RunDomainError(.persistenceUnavailable, .storeReadFailed)
        }
        guard let record, record.conversationID == conversationID else {
            throw RunDomainError(.notFound, .runMissing)
        }
        return record
    }

    func durableRecord(_ runID: UUID, conversationID: UUID) async throws -> RunRecord {
        // Wire control paths (cancel/retry/skillcancel) are ordinary-only:
        // a temporary run is cancelled through the RB5 port's injected
        // closure (T5), never through these wire handlers.
        let record: RunRecord?
        do { record = try await durable.runs.run(id: runID) }
        catch { throw RunDomainError(.persistenceUnavailable, .storeReadFailed) }
        guard let record, record.conversationID == conversationID else {
            throw RunDomainError(.notFound, .runMissing)
        }
        return record
    }

    /// Durable park truth (see RuntimeFacadeJobResume.swift): the run's latest
    /// `checkpointed` status reason, never the recovery checkpoint state.
    func isAwaitingDependency(record: RunRecord) async -> Bool {
        guard record.state == "checkpointed" else { return false }
        return await isAwaitingDependency(runID: record.id)
    }

    /// Conversation history for one run read from the RUN'S OWN bundle
    /// (RUN-S2 repair): ordinary → the durable conversation store with the
    /// bundle's compaction intelligence; temporary → the session's RAM
    /// store with no compaction projection (no memory feed exists there).
    func loadRunHistory(conversationID: UUID, excludingRun runID: UUID,
                        bundle: RunPersistenceBundle) async throws
        -> [ConversationMessage] {
        let messages: [PersistedMessage]
        do {
            messages = try await bundle.conversations.messages(conversationID: conversationID)
        } catch {
            throw RunDomainError(.persistenceUnavailable, .storeReadFailed)
        }
        // The CURRENT run's user turn was already committed by the original
        // prepare; seeding it again would double the turn.
        var history = messages
            .filter { $0.runID != runID }
            .map { message in
                ConversationMessage(id: message.id, role: message.role,
                                    content: message.content,
                                    createdAt: message.createdAt,
                                    images: [],
                                    reasoningContent: nil)
            }
        if let intelligence = bundle.intelligence {
            history = (try? await intelligence.applyingCompactions(
                history, conversationID: conversationID)) ?? history
        }
        return history
    }

    /// Trusted bounded image parts for the launch's reserved image leases:
    /// bytes come ONLY from the validated app-private staged data through
    /// the bound loader port — never a wire binary, a URI authority or a
    /// model-chosen path. Unbound callers are refused BEFORE any IO at the
    /// reservation stage, so this only ever sees a bound loader.
    func loadLaunchImages(_ leases: [RunAttachmentLease]) async throws
        -> [ConversationImagePart] {
        // No image handle in this launch: the loader is irrelevant and its
        // absence must NOT refuse an ordinary text-only launch (the typed
        // unbound refusal stays for launches that really carry images).
        guard leases.contains(where: { $0.ref.kind == .image }) else { return [] }
        guard let loader = components.stagedImages else {
            // Defensive: reservation admission already refuses unbound.
            throw RunDomainError(.capabilityNotUsable, .imageLoaderUnbound)
        }
        var parts: [ConversationImagePart] = []
        for lease in leases where lease.ref.kind == .image {
            do {
                parts.append(try await loader.imagePart(
                    for: lease, maxBytes: Self.maximumImagePartBytes))
            } catch let error as RunDomainError {
                throw error
            } catch {
                throw RunDomainError(.capabilityNotUsable, .imageLoaderUnbound)
            }
        }
        return parts
    }

    /// Bounded image payload ceiling for one staged image (the loader
    /// enforces it; the wire/model never sees the raw path).
    static let maximumImagePartBytes = 8 * 1024 * 1024

    /// RESERVE one exact owned lease per staged handle for THIS launch
    /// (RUN-S4 repair). A handle already reserved for another in-flight
    /// launch is a typed duplicateInFlight refusal — never a silent merge.
    /// iOS-only bookmark storage is not an Android ingress authority;
    /// validated app-private refs only.
    private func reserveStagedHandles(_ handles: [String],
                                      conversationID: UUID?,
                                      runID: UUID) async throws
        -> [RunAttachmentLease] {
        guard !handles.isEmpty else { return [] }
        guard let authority = components.stagedAttachments else {
            // Staging authority unbound: refuse ANY staged handle before
            // the transaction. Staged files themselves stay untouched.
            throw RunDomainError(.capabilityNotUsable, .payloadInvalid)
        }
        var leases: [RunAttachmentLease] = []
        leases.reserveCapacity(handles.count)
        do {
            for handle in handles {
                let lease = try await authority.reserve(
                    handle: handle, conversationID: conversationID,
                    runID: runID, epoch: epoch)
                // The ORIGINAL ref shape is the only durable form; a ref
                // claiming iOS security-scoped bookmarks is refused here —
                // Android consumes app-private relativePath refs only.
                switch lease.ref.storage {
                case .securityScopedBookmark:
                    throw RunDomainError(.unsupportedRole, .payloadInvalid)
                case .none, .applicationSupport:
                    break
                }
                leases.append(lease)
            }
        } catch let error as RunDomainError {
            // Admission interleave failed: this launch owns nothing; drop
            // every lease it DID acquire (staged bytes preserved).
            await releaseReservations(leases)
            throw error
        } catch let error as RunStagingError {
            await releaseReservations(leases)
            throw Self.mapStagingError(error)
        } catch {
            await releaseReservations(leases)
            throw RunDomainError(.persistenceUnavailable, .storeReadFailed)
        }
        return leases
    }

    /// Release reservations for a launch that failed BEFORE the atomic
    /// commit. The staged BYTES are preserved for the compose surface —
    /// only the launch's exclusive claim is dropped; after a real commit
    /// this is never called (commitAcknowledged owns the bytes instead).
    private func releaseReservations(_ leases: [RunAttachmentLease]) async {
        guard let authority = components.stagedAttachments else { return }
        for lease in leases {
            await authority.releaseReservation(lease, epoch: epoch)
        }
    }

    /// Acknowledge the ORIGINAL atomic commit exactly once per lease with
    /// the REAL committed ids. After this call the staged bytes belong to
    /// the committed message; the authority must never discard them.
    private func commitReservation(_ lease: RunAttachmentLease,
                                   conversationID: UUID,
                                   messageID: UUID) async {
        guard let authority = components.stagedAttachments else { return }
        await authority.commitAcknowledged(lease, conversationID: conversationID,
                                           messageID: messageID, epoch: epoch)
    }

    /// Closed mapping of the staging authority's typed errors.
    static func mapStagingError(_ error: RunStagingError) -> RunDomainError {
        switch error {
        case .unbound:
            return RunDomainError(.capabilityNotUsable, .payloadInvalid)
        case .handleUnknown:
            return RunDomainError(.notFound, .payloadInvalid)
        case .generationFenced:
            return RunDomainError(.sessionFenced, .generationRetired)
        case .handleAlreadyReserved:
            return RunDomainError(.duplicateInFlight, .launchAlreadyInFlight)
        }
    }

    /// Queue-time document resolution (the durable queue row carries the
    /// ORIGINAL ref; consumption stays the service's exactly-once path).
    /// Image handles on the QUEUE surface wait for the attachment owner's
    /// consumption-time loader semantics (typed refusal, never a silent
    /// binary into a durable row); the LAUNCH surface carries the real
    /// image seam above.
    private func resolveStagedHandles(_ handles: [String],
                                      conversationID: UUID?) async throws
        -> [AttachmentRef] {
        guard !handles.isEmpty else { return [] }
        guard let authority = components.stagedAttachments else {
            throw RunDomainError(.capabilityNotUsable, .payloadInvalid)
        }
        var resolved: [AttachmentRef] = []
        resolved.reserveCapacity(handles.count)
        for handle in handles {
            do {
                let ref = try await authority.resolve(handle: handle,
                                                      conversationID: conversationID,
                                                      epoch: epoch)
                switch ref.storage {
                case .securityScopedBookmark:
                    throw RunDomainError(.unsupportedRole, .payloadInvalid)
                case .none, .applicationSupport:
                    break
                }
                if ref.kind == .image {
                    throw RunDomainError(.capabilityNotUsable, .payloadInvalid)
                }
                resolved.append(ref)
            } catch let error as RunDomainError {
                throw error
            } catch let error as RunStagingError {
                throw Self.mapStagingError(error)
            }
        }
        return resolved
    }

    /// Typed SQLite primary result code for a GRDB DatabaseError, else nil.
    /// Numeric codes ONLY — never message/sql/args (Main cloud-diagnosis
    /// contract).
    static func storePrimaryCode(of error: Error) -> Int32? {
        guard let databaseError = error as? DatabaseError else { return nil }
        return databaseError.resultCode.rawValue
    }

    /// Typed SQLite extended result code for a GRDB DatabaseError, else nil.
    static func storeExtendedCode(of error: Error) -> Int32? {
        guard let databaseError = error as? DatabaseError else { return nil }
        return databaseError.extendedResultCode.rawValue
    }

    private func mapPrepareError(_ error: Error,
                                 phase: RunDomainError.Phase? = nil) -> RunDomainError {
        func withStoreCodes(_ domain: RunDomainError) -> RunDomainError {
            RunDomainError(domain.code, domain.reason, phase: phase ?? domain.phase,
                           storePrimaryCode: Self.storePrimaryCode(of: error),
                           storeExtendedCode: Self.storeExtendedCode(of: error))
        }
        if let domain = error as? RunDomainError {
            return domain.addingPhase(phase)
        }
        if let floe = error as? FloeError {
            switch floe {
            case .notFound(let what):
                return withStoreCodes(RunDomainError(.notFound, what.contains("conversation")
                                        ? .conversationMissing : .runMissing))
            case .validationFailed(let detail):
                if detail.contains("queue") { return withStoreCodes(RunDomainError(.invalidState, .queueFull)) }
                return withStoreCodes(RunDomainError(.invalidState, .payloadInvalid))
            case .invalidConfiguration:
                return withStoreCodes(RunDomainError(.needsConfiguration, .providerDisabled))
            case .storageCorrupted:
                return withStoreCodes(RunDomainError(.persistenceUnavailable, .storeReadFailed))
            default:
                return withStoreCodes(RunDomainError(.persistenceUnavailable, .storeWriteFailed))
            }
        }
        return withStoreCodes(RunDomainError(.persistenceUnavailable, .storeWriteFailed))
    }

    /// JSONValue → JSONSerialization-compatible tree (measurement and
    /// future carrier encoding share this exact conversion).
    static func unwrap(_ value: SettingsDomainV1.JSONValue) -> Any {
        switch value {
        case .object(let object):
            return object.mapValues { unwrap($0) }
        case .array(let array):
            return array.map { unwrap($0) }
        case .string(let text): return text
        case .integer(let number): return number
        case .fractional(let number): return number
        case .boolean(let flag): return flag
        case .null: return NSNull()
        }
    }

    /// Bounded durable child summary — the wire identity for `child.list`
    /// and snapshot children arrays (durable graph; never UI-emulated).
    static func childJSON(_ child: ChildRunRecord) -> [String: SettingsDomainV1.JSONValue] {
        [
            "childRunID": .string(child.id.uuidString),
            "parentRunID": .string(child.parentRunID.uuidString),
            "rootRunID": .string(child.rootRunID.uuidString),
            "kind": .string(child.kind),
            "taskSummary": .string(child.taskSummary),
            "state": .string(child.state.rawValue),
            "terminal": .boolean(child.state.isTerminal),
            "iterationCount": .integer(Int64(child.iterationCount)),
            "startedAt": .string(RunWireDate.encode(child.startedAt)),
            "endedAt": child.endedAt.map { .string(RunWireDate.encode($0)) } ?? .null,
            "resultSummary": child.resultSummary.map { .string(boundText($0, 512)) } ?? .null,
        ]
    }

    /// Bounded UTF-8 text prefix.
    ///
    /// BODY CORRECTION (goal-core batch 2026-10-21, Main-integrity review):
    /// the previous loop stripped trailing continuation bytes but KEPT an
    /// orphan lead byte, and `String(decoding:as:UTF8.self)` then inserted
    /// U+FFFD (counterexamples: `boundText("中中", 3)` yielded a single
    /// 0xE4 byte, and `boundText("aa中中", 3)` returned aa+lead = 5 UTF-8
    /// bytes, exceeding the promise). A Swift String's utf8 is ALWAYS valid
    /// UTF-8, so a lead byte determines its sequence width exactly; this
    /// walks full sequences and stops before one that does not fully fit.
    /// Result is a genuinely valid UTF-8 prefix of at most `maxBytes` bytes
    /// (zero boundary => ""), byte-identical to the old behavior for pure
    /// ASCII within budget. Frame/page budgets measured by
    /// `FacadeFrameBudget.serializedBytes` are unaffected (replacement
    /// characters only ever made the old output LARGER).
    static func boundText(_ value: String, _ maxBytes: Int) -> String {
        let bytes = Array(value.utf8)
        guard maxBytes > 0 else { return "" }
        guard bytes.count > maxBytes else { return value }
        var kept = 0
        var index = 0
        while index < bytes.count {
            let lead = bytes[index]
            let width: Int
            switch lead {
            case 0x00...0x7F: width = 1
            case 0xC0...0xDF: width = 2
            case 0xE0...0xEF: width = 3
            case 0xF0...0xF4: width = 4
            // Impossible inside a valid Swift String's UTF-8; a defensive
            // 1-byte step keeps the walk terminating.
            default: width = 1
            }
            guard kept + width <= maxBytes else { break }
            kept += width
            index += width
        }
        return String(decoding: bytes.prefix(kept), as: UTF8.self)
    }

    static func jsonString(_ object: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

}

// MARK: - Owned Task dispatch (launch + track wiring)

extension FacadeRunDomain {
    /// Dispatches the two REAL owned Tasks for one prepared run. The launch
    /// Task performs the blocking original start/resume call; the track
    /// Task owns the live projection + durable-window refresh and closes
    /// ownership at real settlement.
    func launchTaskAttach(prepared: PreparedRun, service: ConversationRunService,
                          domain: FacadeRunDomain) {
        let runID = prepared.run.id
        // History excludes this already-committed user message. Carry its
        // native-owned attachment names on the initial model turn as well,
        // matching ConversationHistoryAssembler without rewriting user text
        // or treating file metadata as permission authority.
        let attachmentNames = prepared.userMessage.parts.compactMap { part -> String? in
            guard part.kind == .file || part.kind == .image,
                  let name = part.metadata["name"], !name.isEmpty else { return nil }
            return "[Attachment: \(name)]"
        }
        let goal = ([prepared.run.goal] + attachmentNames).joined(separator: "\n")
        // The run's OWN bundle (never the durable singleton as fallback) is
        // frozen into the track; a vanished ownership means the launch was
        // already settled and nothing dispatches.
        guard let bundle = owners[runID]?.bundle else { return }
        let task = Task { [weak domain, service] in
            do {
                try await service.startPrepared(goal: goal)
            } catch {
                await domain?.launchCallFailed(runID: runID, error: error)
            }
        }
        if var ownership = owners[runID] {
            ownership.launchTaskRef(task)
            register(ownership)
        }
        ownershipStartTrack(domain: domain, service: service, runID: runID,
                            conversationID: prepared.conversation.id, bundle: bundle)
    }

    func ownedLaunchTasks(preparedRunID runID: UUID, service: ConversationRunService,
                          goal: String, resumeFrom checkpoint: AgentCheckpoint?,
                          resumption: RuntimeSteerInput? = nil) {
        let conversationID = (owners[runID]?.conversationID) ?? service.conversationID
        guard let bundle = owners[runID]?.bundle else { return }
        let task = Task { [weak self, service] in
            do {
                if let checkpoint {
                    try await service.resumePrepared(from: checkpoint,
                                                     resumption: resumption)
                } else {
                    // Bounded durable-history fallback: the ORIGINAL run is
                    // continued WITHOUT a second user turn.
                    try await service.startPrepared(goal: goal)
                }
            } catch {
                await self?.launchCallFailed(runID: runID, error: error)
            }
        }
        if var ownership = owners[runID] {
            ownership.launchTaskRef(task)
            register(ownership)
        }
        ownershipStartTrack(domain: self, service: service, runID: runID,
                            conversationID: conversationID, bundle: bundle)
    }

    func ownershipStartTrack(domain: FacadeRunDomain, service: ConversationRunService,
                             runID: UUID, conversationID: UUID,
                             bundle: RunPersistenceBundle) {
        let track = RunTrack.start(domain: domain, service: service, runID: runID,
                                   conversationID: conversationID, epoch: epoch,
                                   bundle: bundle, components: components)
        if var ownership = owners[runID] {
            ownership.trackTaskRef(track)
            register(ownership)
        }
    }
}

extension RunOwnership {
    // Task handles live OUTSIDE the value struct's identity checks (in the
    // process-bounded RunTaskBox below), so RunOwnership stays a comparable
    // value type while the drain still reaches the REAL owned Tasks.
    mutating func launchTaskRef(_ task: Task<Void, Never>) {
        RunTaskBox.put(runID: runID, value: task)
    }
    mutating func trackTaskRef(_ task: Task<Void, Never>) {
        RunTaskBox.putTrack(runID: runID, value: task)
    }
    var ownedTaskHandles: (launch: Task<Void, Never>?, track: Task<Void, Never>?) {
        (RunTaskBox.take(runID: runID), RunTaskBox.track(runID: runID))
    }
}

/// Process-bounded Task box keyed by runID, so `RunOwnership` remains a
/// comparable value type (Equatable) while the drain still reaches the
/// REAL owned Tasks. Entries clear at retirement; a foreign/late write is
/// epoch-checked by the caller.
enum RunTaskBox {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var launches: [UUID: Task<Void, Never>] = [:]
    nonisolated(unsafe) private static var tracks: [UUID: Task<Void, Never>] = [:]

    static func put(runID: UUID, value: Task<Void, Never>?) {
        lock.lock(); launches[runID] = value; lock.unlock()
    }
    static func take(runID: UUID) -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }; return launches[runID]
    }
    static func putTrack(runID: UUID, value: Task<Void, Never>?) {
        lock.lock(); tracks[runID] = value; lock.unlock()
    }
    static func track(runID: UUID) -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }; return tracks[runID]
    }
    static func clear(runID: UUID) {
        lock.lock(); launches[runID] = nil; tracks[runID] = nil; lock.unlock()
    }
}

// MARK: - The concrete conversation-delete lifecycle adapter (CH-R2/R3)

/// The REAL implementation of the RB3-repair `ConversationDeletionLifecycle`
/// port (successor API job-aed8622f70a54f02; Main-verified source, not
/// compiled proof), composed with the reviewed RB1 owned-work registry.
/// Exact semantics:
/// * `beginDeletionFence` is atomic — register the operation guard (scoped
///   launch epoch invalidated + deleting guard keyed by operationID, NEW
///   launches refused) with a REAL nonblank `work:v1:` authority receipt,
///   or throw with NO guard; a second live guard throws `.fenceHeld`; an
///   old receipt is never reused.
/// * `drainOwnedWork(fence:)` validates the EXACT fence, waits for the
///   TARGET conversation's committed pending launches to settle,
///   cancels/awaits ONLY its owned run/childRun/tool/final-write work plus
///   the real P8 maintenance leases (never conversation B, never the
///   deletion fence's own receipt), and returns exact tokens + the real
///   `isAttached` truth. Failure/timeout retains ownership and throws;
///   nothing detaches on caller cancel.
/// * `abortDeletionFence`/`commitDeletionFence` settle ONLY the exact
///   current fence: old/already-settled → `.alreadySettled`, foreign →
///   `.refusedForeignToken`. Abort releases only the guard; target owned
///   work detaches only at REAL completion. Commit runs only after the
///   original DB commit and clears residual bookkeeping; unavailable
///   authority answers `.unavailable` honestly.
/// * `endCountsByKind` carries the GLOBAL epoch registry snapshot as
///   diagnostics only (root retirement keeps that gate, reviewed RB1); the
///   per-conversation blocking truth is `targetOwnedWork` +
///   `pendingLaunchCount == 0` with `RuntimeOwnedWorkRegistry
///   .shared.isAttached(_:)` cross-checked per exact token.
public actor RunDomainDeletionLifecycle: ConversationDeletionLifecycle {
    private let domain: FacadeRunDomain
    private let registry = RuntimeOwnedWorkRegistry.shared

    public init(domain: FacadeRunDomain) {
        self.domain = domain
    }

    public func beginDeletionFence(conversationID: UUID, epoch: UInt64,
                                   operationID: UUID) async throws
        -> ConversationDeletionFence {
        try await domain.beginDeleteGuard(conversationID: conversationID,
                                          epoch: epoch, operationID: operationID)
    }

    public func drainOwnedWork(fence: ConversationDeletionFence) async throws
        -> ConversationQuiescenceReport {
        // Validate the EXACT fence first (a foreign token must never drive
        // another operation's drain).
        guard let state = await domain.fenceGuardState(fence.conversationID),
              state.fence == fence else {
            throw ConversationDeletionLifecycleFailure.fenceTokenRefused
        }
        // Snapshot target ownership BEFORE cancellation so every exact
        // token that gets detached during the window is reportable.
        let owned = await domain.owners(conversationID: fence.conversationID)
        let jobs = G03JobLifecycle.current.flatMap { $0.epoch == fence.epoch ? $0 : nil }
        var jobEvidence = Set(await jobs?.tokensForConversation(fence.conversationID) ?? [])
        // G03-R2 deletion-lifetime contract (coordinator steer 20261022): a
        // detached exec.shell whose parent run already went terminal lives
        // in the shell ledger, NOT in `owned`. Its REAL registry receipt and
        // exact conversation binding (captured from the ORIGINAL
        // ToolContext at dispatch admission) are authoritative remaining
        // work: deletion must not erase the workspace while a retained
        // shell/Core export callback is still running. Target-only: the
        // ledger's other conversations never enter this view.
        let shell = RuntimeFacadeLinuxBindings.shared
        var shellEvidence = Set(shell.tokensForConversation(fence.conversationID,
                                                            epoch: fence.epoch))
        var cancelled = 0
        for ownership in owned {
            if ownership.phase == .handedOff,
               let service = await domain.liveService(ownership.runID) {
                await service.cancel()
                cancelled += 1
            } else {
                _ = await domain.markLaunchCancelRequested(ownership.runID)
            }
        }
        let childReconciled = owned.reduce(0) { $0 + $1.pendingChildRunIDs.count }
        var drained = owned.reduce(0) { $0 + $1.ownedTokens.count }
        drained += await domain.g04WorkspaceDrainEvidenceCount(conversationID: fence.conversationID)
        let launchesAwaited = owned.count
        // Await REAL settlement only: exact tokens for THIS conversation
        // must report isAttached false, and pending launches must reach
        // their honest C0/C1 outcomes. No timer release; caller
        // cancellation is NOT quiescence (ownership stays attached and the
        // guard survives for the caller to abort).
        while true {
            let remaining = await domain.owners(conversationID: fence.conversationID)
            let liveTokensPending = remaining.contains { ownership in
                ownership.ownedTokens.values.contains { registry.isAttached($0) }
            }
            let feedsPending = await domain.feedLeaseCount(
                conversationID: fence.conversationID) > 0
            let pendingLaunches = remaining.contains {
                $0.phase == .admitting || $0.phase == .prepared
            }
            if let jobs {
                jobEvidence.formUnion(await jobs.tokensForConversation(fence.conversationID))
            }
            shellEvidence.formUnion(shell.tokensForConversation(fence.conversationID,
                                                                epoch: fence.epoch))
            let jobsDrained = await jobs?.drainConversationTick(fence.conversationID) ?? true
            let shellDrained = await shell.drainConversationTick(conversationID: fence.conversationID,
                                                                 epoch: fence.epoch)
            if !liveTokensPending, !feedsPending, !pendingLaunches, remaining.isEmpty,
               jobsDrained, shellDrained {
                break
            }
            if Task.isCancelled {
                throw ConversationDeletionLifecycleFailure.drainUnavailable("callerCancelled")
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        // Exact per-conversation evidence: all tokens observed for the
        // target during this drain, cross-checked live. The deletion
        // fence's OWN receipt is excluded by construction (it is tracked
        // in the guard state, never in ownership/feed maps).
        let evidenceTokens = await domain.drainEvidenceTokens(
            conversationID: fence.conversationID)
        var observations: [ConversationOwnedWorkObservation] = []
        for token in Set(evidenceTokens).union(jobEvidence).union(shellEvidence) {
            observations.append(ConversationOwnedWorkObservation(
                conversationID: fence.conversationID,
                token: token,
                stillAttached: registry.isAttached(token)))
        }
        guard observations.allSatisfy({ !$0.stillAttached }) else {
            throw ConversationDeletionLifecycleFailure.reportUnavailable("attachedEvidence")
        }
        let pendingLaunchCount = await domain.owners(conversationID: fence.conversationID)
            .filter { $0.phase == .admitting || $0.phase == .prepared }
            .count
        guard pendingLaunchCount == 0 else {
            throw ConversationDeletionLifecycleFailure.reportUnavailable("pendingLaunches")
        }
        // Global counts: diagnostics ONLY (never a per-conversation block).
        let global = registry.countsByKind(for: fence.epoch)
        return ConversationQuiescenceReport(
            conversationID: fence.conversationID,
            launchesFenced: true,
            inFlightLaunchesAwaited: launchesAwaited,
            runServicesCancelled: cancelled,
            ownedTasksDrained: drained,
            childRunsReconciled: childReconciled,
            endCountsByKind: global,
            countsEpoch: fence.epoch,
            targetOwnedWork: observations,
            pendingLaunchCount: pendingLaunchCount)
    }

    public func abortDeletionFence(_ fence: ConversationDeletionFence) async
        -> ConversationDeletionFenceSettlement {
        await domain.abortDeleteGuard(fence)
    }

    public func commitDeletionFence(_ fence: ConversationDeletionFence) async
        -> ConversationDeletionFenceSettlement {
        await domain.commitDeleteGuard(fence)
    }
}

extension FacadeRunDomain {
    func markLaunchCancelRequested(_ runID: UUID) async -> Bool {
        guard var ownership = owners[runID] else { return false }
        ownership.cancelRequested = true
        register(ownership)
        await automaticReasoningEffortCoordinator.cancelPending(runID: runID)
        return true
    }

    /// Every exact token observed for a conversation across launches,
    /// tools, children and P8 maintenance during the delete window
    /// (evidence source for the quiescence report; entries are pruned at
    /// fence commit).
    func drainEvidenceTokens(conversationID: UUID) -> [RuntimeOwnedWorkToken] {
        var seen = Set<String>()
        var out: [RuntimeOwnedWorkToken] = []
        for token in (drainEvidence[conversationID] ?? []) + (feedEvidence[conversationID] ?? [])
                + (workspaceDrainEvidence[conversationID] ?? [])
                + owners(conversationID: conversationID).flatMap(\.ownedTokens.values) {
            if seen.insert(token.receipt).inserted { out.append(token) }
        }
        return out
    }

    func recordDrainEvidence(conversationID: UUID, token: RuntimeOwnedWorkToken) {
        drainEvidence[conversationID, default: []].append(token)
    }

    func recordFeedEvidence(conversationID: UUID, token: RuntimeOwnedWorkToken) {
        feedEvidence[conversationID, default: []].append(token)
    }

    /// TRUSTED validation of one delivered P8 lease (MEM-P8-LIFETIME): the
    /// exact token must still be the SAME conversation lease held by THIS
    /// generation, registry-attached, with no delete guard, no global
    /// admission fence and no retirement. Used by the real personalization
    /// handler immediately before its first mutation; never a boolean-only
    /// pre-await proxy (the handler re-queries live Run state).
    func validatePersonalizationEventLease(
        _ lease: PersonalizationEventOperationLease) -> Bool {
        guard lease.rootEpoch == epoch, !retirementFenced,
              globalFence == nil,
              deleteGuards[lease.conversationID] == nil,
              let token = feedLeases[lease.conversationID]?[lease.token],
              token.receipt == lease.token,
              token.kind == .conversation,
              token.epoch == epoch,
              RuntimeOwnedWorkRegistry.shared.isAttached(token) else {
            return false
        }
        return true
    }
}

// MARK: - Runtime grant ownership combiner (privacy in-memory grant layer)

/// Combines per-run in-memory approval grant snapshots into the ONE
/// canonical in-memory grant layer the privacy domain digests and clears.
///
/// Frozen identity semantics (one grant per id, matching the original
/// ApprovalGrantStore):
///   * repeated occurrences of one id INSIDE one owner are the normal
///     reusable-grant execution fact (`resolveToolCall` appends the same
///     grant again per approved step); they must be byte-identical and
///     collapse to a single canonical record — counts and canonical digest
///     streams are never inflated by reuse;
///   * one id appearing in SEVERAL owners with identical metadata is still
///     one canonical grant (e.g. a parent/child replaying the same approved
///     authority);
///   * one id with CONFLICTING metadata anywhere is never silently resolved:
///     the combine fails typed so the privacy capture refuses rather than
///     choosing an owner arbitrarily.
enum PrivacyRuntimeGrantOwnership {
    static func combine(
        owners: [(ownerID: String, grants: [ApprovalGrant])]
    ) throws -> [ApprovalGrant] {
        var canonical: [UUID: ApprovalGrant] = [:]
        for (ownerID, grants) in owners {
            var seenInOwner: [UUID: ApprovalGrant] = [:]
            for grant in grants {
                if let first = seenInOwner[grant.id] {
                    guard first == grant else {
                        throw PrivacyDomainError.persistenceUnavailable(
                            "grantIdentityCorrupt")
                    }
                    continue
                }
                seenInOwner[grant.id] = grant
                if let existing = canonical[grant.id] {
                    guard existing == grant else {
                        throw PrivacyDomainError.persistenceUnavailable(
                            "grantOwnershipConflict")
                    }
                    continue
                }
                canonical[grant.id] = grant
            }
            _ = ownerID // owner identity scopes the corrupt/conflict source
        }
        // Deterministic order matching the original ApprovalGrantStore:
        // decidedAt, tie-broken by id for cross-owner stability.
        return canonical.values.sorted {
            $0.decidedAt == $1.decidedAt
                ? $0.id.uuidString < $1.id.uuidString
                : $0.decidedAt < $1.decidedAt
        }
    }
}
