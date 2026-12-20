// SPDX-License-Identifier: MPL-2.0
//
// RB-4 RunDomain REPAIR (job-047bee7a3eff4941) — the REAL native run-service
// assembly factory, owned tool/child exact-token accounting, and the
// non-blocking owned P8 maintenance-feed dispatch. This is the production
// assembly used by Android task runs.
//
// What this file REPAIRS against the frozen parent (runtime-runs-approvals-
// source, pure archive 6c36124e…): Main review RUN-S1/RUN-S3 found the
// parent CALLED `makeService` (parent RuntimeFacadeRuns.swift:868/:1173) with
// NO declaration anywhere, never inserted into `liveServices`, never called
// `runAdapter(for:)` or `tools.registerDelegate(_:for:)`, and Awaited the P8
// message feed inline before the service handoff (blocking the launch on the
// feed) plus the terminal feed inline on the producer path. This file
// supplies the real bounded implementations:
//
// * `makeService` constructs the ORIGINAL `ConversationRunService` against
//   the CURRENT live constructor (ConversationRunService.swift:260-282) with
//   the ORIGINAL `FloeAgentRuntime.Configuration` (AgentRuntime.swift:349+),
//   the ORIGINAL adapter from `ProviderAdapterFactory` (or the host/test
//   factory override), the ORIGINAL `CatalogToolExecutor`
//   (AgentRuntime.swift:223), the ORIGINAL `HybridContextEngine` default, the
//   reviewed gate corpus loader result, the per-run immutable
//   `RunPersistenceBundle` stores, the persisted task policy read through
//   the ORIGINAL `SQLiteWorkspaceStore.taskPolicy(conversationID:)`, and the
//   real `RunCredentialArgumentNormalizing.normalized(call:runOwner:)`
//   bound through the service's `toolCallNormalizer` closure BEFORE tool
//   arguments can reach approval, audit, persistence or the executor.
//   The iOS ConversationCenter construction (ConversationCenter.swift
//   :2864/:3156-3177/:3220-3282) is the ORDERING reference only; no UIKit/
//   MainActor/CloudKit/Keychain coupling is copied and there is no iOS
//   execution fallback.
// * The per-run `SubagentRunner` (SubagentRunner.swift:186-198) is
//   registered through `RunToolAssembly.registerDelegate(runner:for:)`
//   (which performs the ORIGINAL `registerDelegateTool(registry:runners:)`
//   + runner binding) and retired ONLY at the real terminal through the
//   existing `tools.retireDelegate(runID:)`.
// * Tool/child exact tokens attach at the REAL lifecycle boundaries
//   (.tool at toolLifecycle .requested/.started, detach at .finished;
//   .childRun at non-terminal child frames, detach at terminal) and detach
//   ONLY at real completion — mid-run registry saturation degrades
//   conservatively so a later delete can never under-count quiescence.
// * The P8 maintenance feeds are dispatched as REAL owned Tasks: the
//   root+per-conversation lease is ACQUIRED (registry attach under the
//   CURRENT epoch, map insert, drain evidence) BEFORE the dispatching await
//   returns — never a check-then-await-only boolean fence — the delete drain
//   and root retirement see the exact token from that moment, and the lease
//   is released only after the handler really returns. Bookkeeping is
//   bounded and pruned after the trusted terminal (no unbounded
//   per-completed-run/every-message retained sets).
import Foundation
import FloeCore
import FloeModels
import FloeProviders
import FloeTools
import FloePersistence
import FloeAgentRuntime
import FloeSecurity

// MARK: - Platform execution guidance (capability hints, never authorization)

enum AndroidExecutionGuidance {
    static let commandLine = "Prefer exec.shell and command-line tools in the task's resolved Linux environment for model work: dependency installation, file editing/conversion, analysis, background services and checking saved outputs. The Linux graphical desktop is primarily for the user to operate professional applications manually. Do not make starting or keeping a desktop open a prerequisite for ordinary model tasks. When the user requests a graphical application, prepare its dependencies and files and launch it for user handoff. Preserve lightweight in-App editing and native Android application handoff. Existing task/environment ownership, permissions and approval rules remain authoritative; explicit device or remote-UI requests keep their own authorized tool paths. Preserve source files and requested materials. Verify all requested results before optional cleanup; never batch optional deletion ahead of required work. If cleanup needs approval, retain the files and disclose the pending cleanup separately instead of making it a prerequisite for the requested outputs. For engineering comparisons, conversions and reports, inspect the inputs and available ARM64 tools in this task's Linux environment. Choose and install missing utilities through the configured sources as needed. Preserve originals, verify outputs by reopening them, and report actual file paths or the specific blocked step."
    static let device = "Android device UI (phone or tablet) uses device.observe / device.act / device.screenshot, not VNC or a Linux desktop. Discover exact device schemas when offered. Observation and execution are separate choices: first use the available structured UI tree. Before asking a vision model, exhaust relevant retained pages and the App-provided real labels, hints, parent/row relationships, actions and bounds; a truncated digest is not a missing control. Use another authorized structured backend only when it is actually offered. Only if the needed information remains absent should you request an image, preferring the smallest authorized window and bounded resolution supported by the current schema. Do not send a full screenshot on every step, invent controls or assume that ADB requires image reasoning. An authorized ADB execution backend may be used when the operation cannot be performed semantically; an unknown action result requires observation, not an automatic second dispatch. If device tools are absent, read system.access.status and explain the missing Settings > Device setup (accessibility and selected target apps), then wait for the user. For automated external-file editing, establish device.observe and resolve screen handover BEFORE workspace.externalEdit open; then observe the opened editor. An approval or question answered in Floe can replace the external page. Never reuse its old node refs, guess a public path for the private edit copy, or use an app launcher as proof that the file editor was restored. Keep its session and report a missing handover. After any user handoff, approval wait, or other intervening UI change, take a fresh device.observe before proposing the next device.act; a stale observation is a stop, never the basis for the next action. After an actual device failure, follow the task's stop/retry policy and do not automatically replay the failed action. VNC is a distinct remote/Linux desktop; never substitute it for the device screen or switch targets to evade a missing grant. Existing task, app, approval and screen-consent checks remain authoritative."
    static let artifactHandoff = "A task-owned artifact (video, image, PDF, audio, text or calendar .ics) can be shown in an installed, user-approved Android app with workspace.artifactHandoff. Call targets first, then open with the exact source (workspace path or this run's outputID) and an exact target component when more than one is permitted; never use a Downloads export, shell path, raw storage permission or Android chooser. open only stages verified read-only bytes and requests ACTION_VIEW; it does not mean the viewer displayed the file, an edit saved, or a calendar event was imported. When this task is visible, open uses the ordinary foreground route. When Floe is backgrounded (for example a viewer is already foreground), open uses this task's already-armed device authorization for the same typed read-only VIEW. If open returns deviceArmRequired, call device.observe for this task (or explain the missing Settings > Device setup) and retry open with the returned sessionID; never create broader grants. Respect stoppedByUser, humanTakeover, deviceLocked and devicePausedByUser. foregroundRequired means this task is not the visible Floe conversation: bring it forward and retry. launchUnconfirmed means the OS launch outcome is unknown: observe the target, never repeat open, and use status/finish/cancel. After the target opens, observe its real page with device.observe/device.act under the existing device grants, read back the saved item, then call status and finish. If it returns targetRequired, choose one returned component; if noPermittedTarget, report the missing Settings > Device target selection instead of widening storage or authorizing the android resolver."

    static func workspaceNotes(temporary: Bool, isNotes: Bool,
                               availableTools: Set<String>) -> [String] {
        guard !temporary && !isNotes else { return [] }
        var notes: [String] = []
        if availableTools.contains("exec.shell") {
            notes.append(commandLine)
        }
        if availableTools.contains("workspace.importOutput") {
            notes.append("Use workspace.importOutput only when requested to add a saved output to the current project. Use the exact source runID and outputID, choose a new relative filename and keep the source.")
        }
        if availableTools.contains("system.access.status") { notes.append(device) }
        if availableTools.contains("workspace.artifactHandoff") { notes.append(artifactHandoff) }
        return notes
    }
}

// MARK: - Production credential-argument normalizer adapter (S1)

/// The REAL `RunCredentialArgumentNormalizing` implementation (Main decision
/// 2026-10-20): it is a thin, stateless adapter over the already-qualified
/// `CredentialArgumentNormalizer.normalize(argumentsJSON:toolName:targetScope:
/// vault:owner:authority:)` implementation compiled into this module, taking
/// the SAME-ROOT `CredentialCapturing` actor (the qualified
/// `AndroidCredentialVault`, never `vault.records`, which is the metadata
/// `CredentialStore`).
///
/// * Identity: the ORIGINAL `ToolCall` is returned with ONLY
///   `argumentsJSON` replaced by the normalized JSON — id, tool name,
///   scope and idempotency key stay untouched.
/// * Ownership: `RunCredentialOwner.Scope.conversation(id)` maps to
///   `CredentialOwner.conversation(id)` and `.workspace(id)` to
///   `.workspace(id)` (the exact original mapping; no `.vault` substitution).
/// * Authority: an optional original `RunCredentialAuthority` is forwarded
///   unchanged; nil keeps the reviewed capture behavior (the original port's
///   default) rather than inventing a grant.
/// * Temporary runs never receive this adapter (the assembly binds nil for
///   `.temporary`), so temporary raw arguments stay in RAM and are never
///   captured.
public struct RunCredentialArgumentNormalizerAdapter:
    RunCredentialArgumentNormalizing, Sendable {
    public let vault: any CredentialCapturing
    public let authority: RunCredentialAuthority?

    public init(vault: any CredentialCapturing,
                authority: RunCredentialAuthority? = nil) {
        self.vault = vault
        self.authority = authority
    }

    /// Composition factory used by the facade assembly input
    /// (`RunDomainComponents.credentialNormalizer`) and by the final App,
    /// which supplies its SAME-ROOT `AndroidCredentialVault` instance.
    public static func make(
        vault: any CredentialCapturing,
        authority: RunCredentialAuthority? = nil
    ) -> RunCredentialArgumentNormalizerAdapter {
        RunCredentialArgumentNormalizerAdapter(vault: vault, authority: authority)
    }

    public func normalized(call: ToolCall,
                           runOwner: RunCredentialOwner) async throws -> ToolCall {
        let owner: CredentialOwner
        switch runOwner.scope {
        case .conversation(let id): owner = .conversation(id)
        case .workspace(let id): owner = .workspace(id)
        }
        let normalizedJSON = try await CredentialArgumentNormalizer.normalize(
            call.argumentsJSON,
            toolName: call.toolName,
            targetScope: call.scope,
            vault: vault,
            owner: owner,
            authority: authority)
        guard normalizedJSON != call.argumentsJSON else { return call }
        var normalized = call
        normalized.argumentsJSON = normalizedJSON
        return normalized
    }
}

// MARK: - REAL P8 personalization feed binding (RUN-S3)

/// Trusted `PersonalizationEventOwnedLeaseProviding` over the SAME Run-owned
/// lease map/registry/epoch: the memory/P8 handler asks THIS seam immediately
/// before its first mutation, and it re-checks the live domain state (epoch,
/// delete guard, global admission fence, generation retirement) plus the
/// exact registry-attached conversation lease token. A missing/stale/fenced
/// lease fails CLOSED; an unbound provider also fails closed.
public struct RunPersonalizationLeaseValidator:
    PersonalizationEventOwnedLeaseProviding, Sendable {
    private let domainProvider: @Sendable () -> FacadeRunDomain?

    public init(domain: FacadeRunDomain) {
        self.domainProvider = { domain }
    }

    public init(domainProvider: @escaping @Sendable () -> FacadeRunDomain?) {
        self.domainProvider = domainProvider
    }

    public func isEventOperationLeaseValid(
        _ lease: PersonalizationEventOperationLease) async -> Bool {
        guard let domain = domainProvider() else { return false }
        return await domain.validatePersonalizationEventLease(lease)
    }
}

/// The REAL `RunIntelligencePostCommitFeeding` adapter to the qualified
/// memory/P8 processor (Main S3 decision 2026-10-20): each method AWAITS the
/// actual `FacadePersonalizationEvents` handler DIRECTLY inside the Run
/// domain's already-owned maintenance Task — no second detached Task, no
/// cancel-and-forget bridge, no timer — and passes the EXACT
/// `PersonalizationEventOperationLease` so the handler validates the same Run
/// lease before writing. The Run domain releases the lease only after this
/// method (and therefore the handler/write terminal) returns. Before binding
/// the events instance the adapter drops (no mutation) instead of inventing a
/// handler.
public struct RunPersonalizationFeedAdapter:
    RunIntelligencePostCommitFeeding, Sendable {
    private let eventsProvider: @Sendable () -> FacadePersonalizationEvents?

    public init(events: FacadePersonalizationEvents) {
        self.eventsProvider = { events }
    }

    public init(eventsProvider: @escaping @Sendable () -> FacadePersonalizationEvents?) {
        self.eventsProvider = eventsProvider
    }

    public func ordinaryUserMessageCommitted(_ event: RunIntelligenceEvent,
                                             feedToken: String) async {
        guard let events = eventsProvider() else { return }
        _ = await events.handleOrdinaryUserMessage(
            PersonalizationOrdinaryUserMessageEvent(
                messageID: event.messageID,
                conversationID: event.conversationID,
                rootEpoch: event.rootEpoch,
                temporaryAtStart: event.temporaryAtStart,
                temporaryAtCommit: event.temporaryAtCommit,
                operationLease: PersonalizationEventOperationLease(
                    token: feedToken,
                    conversationID: event.conversationID,
                    rootEpoch: event.rootEpoch)))
    }

    public func ordinaryRunCompleted(_ event: RunIntelligenceCompletionEvent,
                                      feedToken: String) async {
        guard let events = eventsProvider() else { return }
        _ = await events.handleOrdinaryRunCompleted(
            PersonalizationOrdinaryRunCompletedEvent(
                runID: event.runID,
                conversationID: event.conversationID,
                rootEpoch: event.rootEpoch,
                temporaryAtStart: event.temporaryAtStart,
                frozenTemporaryRun: event.frozenTemporaryRun,
                ordinarySurface: event.ordinarySurface,
                succeeded: event.succeeded,
                operationLease: PersonalizationEventOperationLease(
                    token: feedToken,
                    conversationID: event.conversationID,
                    rootEpoch: event.rootEpoch)))
    }
}

/// Composition binder for the REAL lifetime binding. Construction order is
/// genuinely cyclic — the events actor takes the Run-owned lease validator
/// while the Run domain takes the feed adapter — so the final graph:
///   1. creates this binder,
///   2. builds `FacadePersonalizationEvents(ownedLeases: binder.leaseValidator)`,
///   3. builds `RunDomainComponents(intelligenceFeed: binder.feed)`,
///   4. calls `binder.bind(domain:events:)`.
/// Until step 4 both sides fail CLOSED (validator false, feed drops) — never
/// a boolean-ready flag or a substitute bridge. This replaces (never reuses)
/// the rejected detached G02 feed bridge.
public final class RunPersonalizationFeedBinder: @unchecked Sendable {
    private let lock = NSLock()
    private var domain: FacadeRunDomain?
    private var events: FacadePersonalizationEvents?

    public init() {}

    private func withState<T>(_ body: (inout FacadeRunDomain?,
                                      inout FacadePersonalizationEvents?) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&domain, &events)
    }

    public var leaseValidator: any PersonalizationEventOwnedLeaseProviding {
        RunPersonalizationLeaseValidator(domainProvider: { [weak self] in
            self?.withState { domain, _ in domain }
        })
    }

    public var feed: any RunIntelligencePostCommitFeeding {
        RunPersonalizationFeedAdapter(eventsProvider: { [weak self] in
            self?.withState { _, events in events }
        })
    }

    public func bind(domain: FacadeRunDomain, events: FacadePersonalizationEvents) {
        withState { currentDomain, currentEvents in
            currentDomain = domain
            currentEvents = events
        }
    }
}

// MARK: - Bounded Linux route admission for one prepared run

/// The typed outcome of THIS run's execution-target admission. It exists so an
/// ordinary run never silently collapses a real target refusal into "no
/// Linux": a definitive absence, a transient catalog read and a host refusal
/// stay distinguishable in the run context and in focused regressions.
///
/// It never widens authority. There is no optimistic/lazy shell route: a run
/// whose admission is not `.resolved` keeps the six-name shell subtraction, so
/// `exec.shell`, `jobs.submit` and the four interactive `shell.*` names are
/// still not offered. Execution-time guards (the C02 shell bridge pin check and
/// the backend readiness gate) remain authoritative regardless.
enum LinuxRouteAdmission: Sendable, Equatable {
    /// Temporary/Notes runs and compositions without a target domain: the
    /// legacy ceiling is used unchanged (temporary/Notes already narrow it).
    case notAttempted
    /// The exact task target was adopted (or an existing pin re-validated).
    case resolved(C02ResolvedExecutionTarget)
    /// The runtime authoritatively listed no environment this task may adopt.
    case noAdoptableEnvironment
    /// The read/validation itself failed. `reason` is a bounded,
    /// secret-free closed token (never a path, payload or host prose).
    case unavailable(String)

    var target: C02ResolvedExecutionTarget? {
        if case .resolved(let value) = self { return value }
        return nil
    }

    /// Bounded diagnostic token for the run context. Nil means "no route
    /// statement" (temporary/Notes runs and pre-Linux compositions).
    var contextToken: String? {
        switch self {
        case .notAttempted: return nil
        case .resolved: return nil
        case .noAdoptableEnvironment: return "unavailable:noEnvironment"
        case .unavailable(let reason): return "unavailable:" + reason
        }
    }
}

extension FacadeRunDomain {
    /// Bounded retry spacing before the ONE re-read of a transient admission.
    static let linuxRouteRetryDelay = Duration.milliseconds(150)

    /// Resolve THIS run's execution target with a bounded retry. A transient
    /// catalog read immediately after the first-use preflight is retried once
    /// (the preflight has already produced/committed the task environment);
    /// everything else is returned as a typed admission. No target is created
    /// here that the domain would not itself adopt from an existing,
    /// task/project-owned qualified environment.
    static func linuxRoute(
        attempts: Int = 2,
        sleep: @Sendable (Duration) async -> Void = { delay in
            try? await Task.sleep(for: delay)
        },
        resolve: @Sendable () async throws -> C02ResolvedExecutionTarget?
    ) async -> LinuxRouteAdmission {
        let rounds = max(1, min(attempts, 3))
        var lastReason = "targetUnavailable"
        for round in 1...rounds {
            if Task.isCancelled { return .unavailable("cancelled") }
            let attemptStarted = ContinuousClock.now
            do {
                if let resolved = try await resolve() {
                    return .resolved(resolved)
                }
                // An authoritative empty/ambiguous catalog result: retry once
                // because the preflight may have just committed this task's
                // environment and the host listing can lag the commit.
                lastReason = "noEnvironment"
            } catch let error as C02ExecutionTargetError {
                // ONLY the catalog read is retryable (and only when it failed
                // FAST, below). Ownership, purpose, epoch, migration, cancel
                // and pin refusals are DETERMINISTIC facts about this task;
                // retrying them would add latency and imply a different
                // authority. They are returned immediately with their typed
                // code.
                switch error {
                case .environmentCatalogUnavailable(let reason):
                    lastReason = Self.routeReason(reason, prefix: "catalog")
                    if reason == "timeout" {
                        return .unavailable(lastReason)
                    }
                case .rootEpochUnavailable:
                    return .unavailable("rootEpochUnavailable")
                case .temporaryTaskRefused:
                    return .unavailable("temporaryTaskRefused")
                case .workspaceOwnershipUnresolved(let reason):
                    return .unavailable(Self.routeReason(reason, prefix: "ownership"))
                case .workspaceOwnershipMismatch:
                    return .unavailable("workspaceOwnershipMismatch")
                case .migrationAlreadyActive:
                    return .unavailable("migrationAlreadyActive")
                default:
                    return .unavailable(Self.routeReason(error.code, prefix: "target"))
                }
            } catch {
                return .unavailable("targetUnavailable")
            }
            // Only a FAST transient is retried. A real bounded-wait timeout
            // already spent the whole budget, and retrying it would stall the
            // first provider request for no new evidence.
            let elapsed = ContinuousClock.now - attemptStarted
            if round < rounds, elapsed < .seconds(2) {
                await sleep(Self.linuxRouteRetryDelay)
            } else {
                break
            }
        }
        if lastReason == "noEnvironment" { return .noAdoptableEnvironment }
        return .unavailable(lastReason)
    }

    /// The exact per-run ceiling narrowing. This is the ONLY place the six
    /// shell names are removed, and the decision is made from the typed
    /// admission above:
    ///  * `.resolved(.ssh)` keeps `exec.shell` (the remote router owns it) and
    ///    removes the local interactive `shell.*` sessions, exactly as before;
    ///  * `.resolved(.localLinux)` keeps the legacy ceiling unchanged;
    ///  * every non-resolved ordinary admission removes the shared
    ///    execution names, including the transient refusals (a real route was
    ///    not proven, so no shell may be offered).
    /// Temporary/Notes runs and compositions without a target domain are
    /// byte-identical to the previous behavior.
    static func narrowedToolCeiling(
        _ ceiling: Set<String>?,
        universe: Set<String>,
        admission: LinuxRouteAdmission,
        hasTargetDomain: Bool,
        temporary: Bool,
        isNotes: Bool
    ) -> Set<String>? {
        guard !temporary, !isNotes, hasTargetDomain else { return ceiling }
        let executableNames: Set<String> = ["exec.shell", "jobs.submit",
            "shell.open", "shell.exchange", "shell.signal", "shell.close"]
        let localSessions: Set<String> = ["shell.open", "shell.exchange",
            "shell.signal", "shell.close"]
        switch admission {
        case .resolved(let resolved) where resolved.target.kind == .ssh:
            return (ceiling ?? universe).subtracting(localSessions)
        case .resolved:
            return ceiling
        case .notAttempted, .noAdoptableEnvironment, .unavailable:
            return (ceiling ?? universe).subtracting(executableNames)
        }
    }

    /// Bounded, secret-free reason token for the run context / diagnostics.
    /// Keeps only a short closed-vocabulary suffix so a host string can never
    /// carry a path, payload or command into the model context.
    static func routeReason(_ raw: String, prefix: String) -> String {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = token.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
        }
        guard !token.isEmpty, token.utf8.count <= 40, allowed else {
            return prefix + ":unavailable"
        }
        return prefix + ":" + token
    }
}

// MARK: - Exact runtime configuration for one prepared service

extension FacadeRunDomain {
    /// Builds the ORIGINAL `FloeAgentRuntime.Configuration` for one run. The
    /// admitted `environmentID` is carried EXACTLY (nil only when the host
    /// requested none). `localLinuxGuestEnvironment` remains the actual
    /// resolved truth for this platform: G02 has no Linux-guest resolution,
    /// so it is false and never forced true. Temporary runs keep the frozen
    /// RAM-only/public-web-only narrowing.
    ///
    /// `localLinuxShellTarget` is a SEPARATE, additive route fact for the
    /// optional-cleanup corrective path AND the trusted package-review
    /// environment class: true only when the app resolved this run's
    /// execution target to the local Linux PRoot guest. It does not change
    /// `localLinuxGuestEnvironment` or enable any deterministic local-guest
    /// allow carve-out; an SSH target, no target, a temporary/Notes run and
    /// every native backend stay false. The runtime uses it only for a real
    /// direct `exec.shell` or an exact `jobs.submit`→`exec.shell` wrapper, so
    /// native/remote/unknown and malformed calls keep their existing class.
    static func runtimeConfiguration(conversationID: UUID,
                                     provider: ProviderProfile,
                                     model: ModelProfile,
                                     mode: ConversationMode,
                                     ceiling: Set<String>?,
                                     toolsEnabled: Bool,
                                     temporary: Bool,
                                     environmentID: String?,
                                     localLinuxShellTarget: Bool = false,
                                     explicitExecutionMode: ExplicitExecutionMode? = nil)
        -> FloeAgentRuntime.Configuration {
        FloeAgentRuntime.Configuration(
            conversationID: conversationID,
            provider: provider,
            model: model,
            conversationMode: mode,
            allowedToolNames: ceiling,
            toolsEnabled: toolsEnabled,
            ephemeralTransport: temporary,
            publicWebOnly: temporary,
            temporaryReadOnly: temporary,
            environmentID: environmentID,
            localLinuxGuestEnvironment: false,
            localLinuxShellTarget: localLinuxShellTarget,
            explicitExecutionMode: explicitExecutionMode)
    }
}

// MARK: - The real native service assembly (RUN-S1 repair)

extension FacadeRunDomain {

    /// Join an already-running Android installation only for a run with a
    /// saved local target. Hold no guest grants while waiting for maintenance.
    /// Returning true means the original target still owns this launch and
    /// the real install has supplied the prerequisites for workspace proof.
    func awaitLocalLinuxPreparation(runID: UUID, target: C02ExecutionTarget,
                                    park: RunDependencyParkMarker? = nil) async throws -> Bool {
        let liveEpoch = epoch
        guard let targets = components.executionTargets?.domain,
              LinuxReadinessIngress.liveAcceptedEpoch() == liveEpoch,
              RuntimeFacadeLinuxBindings.shared.boundNativeEpoch == liveEpoch else { return false }
        let launch = owners[runID]
        guard park != nil || launch?.conversationID == target.taskID else { return false }
        let host = C01LinuxEnvironmentMailboxHost(epoch: { liveEpoch })
        var phase = await host.preparationPhase()
        guard park != nil || phase == .pending || phase == .installing else { return false }

        func verifyLaunch() async throws {
            if let park, await durableParkMarker(runID: runID) != park {
                throw RunDomainError(.sessionFenced, .epochFenced)
            }
            guard !Task.isCancelled,
                  !retirementFenced, globalFence == nil, deleteGuards[target.taskID] == nil,
                  LinuxReadinessIngress.liveAcceptedEpoch() == liveEpoch else {
                throw RunDomainError(.sessionFenced, .epochFenced)
            }
            if park != nil {
                guard owners[runID] == nil, !stoppingDependencyRuns.contains(runID),
                      !hasOtherLiveConversationRun(conversationID: target.taskID, excluding: runID) else {
                    throw RunDomainError(.sessionFenced, .epochFenced)
                }
            } else {
                guard let owner = owners[runID], owner.launchToken == launch?.launchToken,
                      !owner.cancelRequested, fenceIsValid(owner.launchToken) else {
                    throw RunDomainError(.sessionFenced, .epochFenced)
                }
            }
        }

        try await verifyLaunch()
        func notice(_ code: String, _ text: String) async {
            _ = try? await durable.runs.appendEvent(runID: runID, kind: .notice,
                payloadJSON: Self.jsonString(["reason": code, "message": text]))
        }
        await notice("waitingForLinuxPreparation", "Waiting for the Linux environment to finish preparing.")
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(600))
        var installedAt: ContinuousClock.Instant?
        while clock.now < deadline {
            try await verifyLaunch()
            let current: C02ExecutionTarget?
            do {
                current = try await targets.executionTarget(taskID: target.taskID)
            } catch {
                throw RunDomainError(.persistenceUnavailable, .storeReadFailed)
            }
            try await verifyLaunch()
            guard current == target else {
                await noteResumeRefusedExecutionTargetChanged(runID: runID)
                throw RunDomainError(.capabilityNotUsable, .environmentRoleUnresolvable)
            }
            if phase == .installed || phase == .ready {
                if Self.linuxPreflightPrerequisitesAreLive(LinuxReadinessIngress.shared.derivedFields()) {
                    return true
                }
                let firstInstalled = installedAt ?? clock.now
                installedAt = firstInstalled
                if firstInstalled.duration(to: clock.now) >= .seconds(30) { break }
            } else if phase != .installing && phase != .pending {
                break
            }
            try? await Task.sleep(for: .seconds(1))
            phase = await host.preparationPhase()
        }
        try await verifyLaunch()
        await noteLinuxPreparationInterrupted(runID: runID)
        throw RunDomainError(.capabilityNotUsable, .environmentRoleUnresolvable)
    }

    func noteLinuxPreparationInterrupted(runID: UUID) async {
        _ = try? await durable.runs.appendEvent(runID: runID, kind: .notice,
            payloadJSON: Self.jsonString([
                "reason": "linuxPreparationInterrupted",
                "message": "Linux preparation stopped or could not be verified. Check the local environment and continue this task.",
            ]))
    }

    static func linuxPreflightPrerequisitesAreLive(_ fields: LinuxShellQualificationFields) -> Bool {
        fields.runtimeUidBoundaryVerified && fields.engineConnected &&
            fields.mailboxEpochBound && fields.rootfsQualified && fields.singleWorkloadContractAcknowledged
    }

    /// G03-R3 FIRST-USE await (Main amendment FIRST_USE_HOST_OPERATION_CONTRACT
    /// v1). Trusted INTERNAL host work over the ORIGINAL `LinuxShellMailbox`
    /// (no new Core ABI, no model route, no parallel mailbox): operation
    /// `host.workspacePreflight` carries the REAL active run/conversation
    /// identity, the accepted root epoch and the admitted environment id
    /// (OMITTED when nil, never null). The host performs the NON-EXECUTING
    /// import/faithful-mirror export preflight on the ORIGINAL grant/lease
    /// authorities, ingests the real mapping + lease facts, calls
    /// `floe_linux_readiness_activate_registration`, and answers
    /// `{status: ready|unavailable|cancelled, rootEpoch, runID,
    ///  conversationID, workspaceIndexDigest?, leaseProofDigest?,
    ///  shellRegistered?, reason?}`.
    /// Core accepts `ready` ONLY after re-reading its OWN live state (mapping
    /// + lease derived true, `isCapabilityQualified` true, the exec.shell
    /// descriptor actually registered) — never from reply strings alone.
    /// Preconditions are the FIVE transport/rootfs/workload facts (mapping +
    /// lease are what preflight PRODUCES, so they must not gate it); with no
    /// configured/verified peer this returns instantly so ordinary non-Linux
    /// chat is never delayed, and temporary contexts never reach here.
    /// A claimed-but-unsettled request keeps its mailbox ticket owned (the
    /// existing expireWaiter discipline: timeout/cancellation never detaches
    /// claimed IO and never fabricates drain); every refusal, malformed or
    /// unverified outcome is INERT and RETAINED — the next ordinary run
    /// re-issues its own bounded request. No blind replay, no global cancel,
    /// no fake run, no first-project/temp-root guessing.
    func linuxWorkspaceFirstUsePreflight(runID: UUID, conversationID: UUID,
                                         environmentID: String?) async {
        let bindings = RuntimeFacadeLinuxBindings.shared
        guard bindings.components != nil,
              let epoch = LinuxReadinessIngress.liveAcceptedEpoch(),
              bindings.boundNativeEpoch == epoch else { return }
        let before = LinuxReadinessIngress.shared.derivedFields()
        guard Self.linuxPreflightPrerequisitesAreLive(before) else { return }
        if before.workspaceMappingSynced && before.leaseAuthorityQualified,
           let targets = components.executionTargets,
           (try? await targets.domain.hasUsableLocalEnvironment(taskID: conversationID)) == true {
            return
        }
        var request: [String: Any] = [
            "runID": runID.uuidString,
            "conversationID": conversationID.uuidString,
            "rootEpoch": epoch,
        ]
        if let environmentID, !environmentID.isEmpty {
            request["environmentID"] = environmentID
        }
        guard JSONSerialization.isValidJSONObject(request),
              let payload = try? JSONSerialization.data(withJSONObject: request,
                                                        options: [.sortedKeys]) else { return }
        let reply: Data
        do {
            reply = try await LinuxShellMailbox.shared.submit(
                operation: "host.workspacePreflight", payload: payload,
                timeoutMillis: LinuxShellMailboxLimits.startBudgetMillis)
        } catch {
            return // notBound/hostFenced/budget/cancelled: ticket retained, unqualified
        }
        guard reply.count <= LinuxShellMailboxLimits.maximumFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              (object["status"] as? String) == "ready",
              (object["rootEpoch"] as? NSNumber)?.uint64Value == epoch,
              (object["runID"] as? String) == runID.uuidString,
              (object["conversationID"] as? String) == conversationID.uuidString,
              let indexDigest = object["workspaceIndexDigest"] as? String,
              indexDigest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              let leaseDigest = object["leaseProofDigest"] as? String,
              leaseDigest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              (object["shellRegistered"] as? Bool) == true else {
            return // unavailable / cancelled / malformed: inert, retained
        }
        // NO echo success: verify Core's OWN live qualification + registration.
        let after = LinuxReadinessIngress.shared.derivedFields()
        guard after.workspaceMappingSynced, after.leaseAuthorityQualified,
              bindings.isCapabilityQualified,
              ToolRunnerRegistry.shared.descriptor(named: "exec.shell") != nil else {
            return
        }
    }

    /// Constructs the ORIGINAL `ConversationRunService` for one prepared
    /// run. Every store argument comes from the run's IMMUTABLE operational
    /// bundle (ordinary = the owner durable bundle; temporary = RB5's
    /// ephemeral bundle) — the ordinary store singleton is NEVER a fallback
    /// for a supplied temporary bundle, and no second DB/schema/execution
    /// mode exists. Throws typed `RunDomainError` only; every failure lands
    /// before the durable C1 window closes so an abandoned launch is marked
    /// through the ORIGINAL run-store state CAS by the caller.
    func makeService(
        runID: UUID,
        conversationID: UUID,
        goal: String,
        mode: ConversationMode,
        launch: RunModelAssembly.ResolvedPair,
        history: [ConversationMessage],
        images: [ConversationImagePart],
        bundle: RunPersistenceBundle,
        draftPolicy: DraftTaskPolicy?,
        gate: CatastrophicActionGate?,
        workspaceName: String?,
        hostToolCeiling: [String]?,
        environmentID: String?,
        notes: NotesRunBinding? = nil,
        retryWorkspaceReadOnly: Bool = false,
        explicitExecutionMode: ExplicitExecutionMode? = nil,
        reasoningIngress: AutomaticReasoningEffortIngress = .continuation,
        reasoningAttachments: [AttachmentRef] = [],
        chatReasoning: ChatReasoningPreference? = nil
    ) async throws -> ConversationRunService {
        let temporary = bundle.identity == .temporary
        let isNotes = bundle.identity == .notes
        if isNotes, notes == nil {
            // A Notes bundle without its exact document binding can never be
            // assembled: there would be no scoped tools and no document
            // authority.
            throw RunDomainError(.needsConfiguration, .notesRuntimeUnbound)
        }
        // G06 Notes: the ONLY tool surface for this run. The registry is
        // isolated (never `.shared`), so ordinary discovery/execution can
        // neither see nor run these tools.
        // The port supplies the closed tool registry + document policy. An
        // unbound port at this point means the composition is inconsistent
        // (startNotes already proved it), so the run refuses rather than
        // running behind the ordinary ceiling.
        var notesRegistry: ToolRunnerRegistry?
        if let notes {
            guard let provider = components.notesRuntime else {
                throw RunDomainError(.needsConfiguration, .notesRuntimeUnbound)
            }
            guard provider.closedToolNames == NotesAssistantToolNames.closed else {
                throw RunDomainError(.capabilityNotUsable, .notesRuntimeUnbound)
            }
            notesRegistry = provider.makeToolRegistry(
                epoch: epoch, binding: notes, runID: runID,
                environmentID: environmentID)
        }
        let toolAssembly = notesRegistry.map { RunToolAssembly(registry: $0) } ?? tools
        // G03-R3 FIRST-USE boundary: the ORDINARY run awaits the trusted host
        // workspace preflight BEFORE the configuration, tool-ceiling and
        // service snapshots below, so ordinary route discovery reads the REAL
        // post-preflight qualification state instead of racing the App
        // `prepared` effect (Main amendment FIRST_USE_HOST_OPERATION_CONTRACT
        // v1). Temporary sessions skip entirely (frozen RAM-only public-web
        // ceiling); an unconfigured peer or an already qualified mapping+lease
        // pair returns instantly, so non-Linux chat is never delayed and a
        // refused/unsettled preflight simply keeps this run's Linux discovery
        // honestly unqualified — never a failed run, never assumed success.
        var savedTargetReadFailure: String?
        let savedExecutionTarget: C02ExecutionTarget?
        if !temporary, !isNotes, let targets = components.executionTargets {
            do {
                savedExecutionTarget = try await targets.domain.executionTarget(
                    taskID: conversationID)
            } catch {
                // A durable read failure is retained as typed evidence instead
                // of being indistinguishable from "no target". It never
                // selects a first-project or temporary fallback.
                savedExecutionTarget = nil
                savedTargetReadFailure = Self.routeReason(
                    (error as? C02ExecutionTargetError)?.code ?? "unreadable",
                    prefix: "targetRead")
            }
        } else {
            savedExecutionTarget = nil
        }
        var joinedLinuxPreparation = false
        if !temporary, !isNotes, savedExecutionTarget?.kind != .ssh {
            if let target = savedExecutionTarget, target.kind == .localLinux,
               !Self.linuxPreflightPrerequisitesAreLive(LinuxReadinessIngress.shared.derivedFields()) {
                joinedLinuxPreparation = try await awaitLocalLinuxPreparation(runID: runID, target: target)
            }
            await linuxWorkspaceFirstUsePreflight(runID: runID,
                                                  conversationID: conversationID,
                                                  environmentID: savedExecutionTarget?.kind == .localLinux
                                                    ? savedExecutionTarget?.environmentID : environmentID)
        }
        // Bind only an existing, verified task environment. The admission is
        // TYPED and bounded: a transient host/catalog read is retried once
        // (the first-use preflight above may have just committed this task's
        // environment) instead of being silently collapsed into "no Linux".
        // A non-resolved admission still narrows the ceiling below, so this
        // never offers a shell route that was not actually proven.
        let routeAdmission: LinuxRouteAdmission
        if !temporary, !isNotes, let targets = components.executionTargets,
           savedExecutionTarget != nil || RuntimeFacadeLinuxBindings.shared.isCapabilityQualified {
            routeAdmission = await Self.linuxRoute {
                try await targets.domain.resolveUsingExistingEnvironment(
                    taskID: conversationID, runID: runID,
                    preferredEnvironmentID: environmentID)
            }
        } else {
            routeAdmission = savedTargetReadFailure.map {
                LinuxRouteAdmission.unavailable($0)
            } ?? .notAttempted
        }
        if joinedLinuxPreparation {
            if let resolved = routeAdmission.target, resolved.target != savedExecutionTarget {
                await noteResumeRefusedExecutionTargetChanged(runID: runID)
                throw RunDomainError(.capabilityNotUsable, .environmentRoleUnresolvable)
            }
            guard routeAdmission.target != nil, RuntimeFacadeLinuxBindings.shared.isCapabilityQualified else {
                await noteLinuxPreparationInterrupted(runID: runID)
                throw RunDomainError(.capabilityNotUsable, .environmentRoleUnresolvable)
            }
        }
        let resolvedExecutionTarget = routeAdmission.target
        if let resolved = resolvedExecutionTarget,
           resolved.target.taskID == conversationID,
           resolved.pin.taskID == conversationID, resolved.pin.runID == runID,
           resolved.pin.rootEpoch == epoch, resolved.pin.matches(resolved.target),
           var owner = owners[runID], owner.conversationID == conversationID,
           owner.epoch == epoch, !owner.cancelRequested,
           G02NativeRootEpoch.readback() == epoch, fenceIsValid(owner.launchToken) {
            owner.shellApprovalTarget = resolved
            register(owner)
        }
        // The persisted task policy row was committed by the ORIGINAL
        // prepare (or an earlier turn); the service policy is rebuilt from
        // THAT truth, never from envelope/model text. A TEMPORARY session
        // owns NO durable rows (RB5 RAM-only contract): its policy value is
        // synthesized in-RAM from the launch draft — the durable workspace
        // store is never read for a temporary identity (that would be a
        // durable fallback read the frozen session cannot satisfy).
        let taskPolicy: TaskPolicy
        if temporary {
            let draft = draftPolicy ?? DraftTaskPolicy()
            taskPolicy = TaskPolicy(
                conversationID: conversationID,
                approvalMode: draft.approvalMode.rawValue,
                recoveryPolicy: draft.recoveryPolicy,
                notificationPolicy: draft.notificationPolicy)
        } else {
            do {
                taskPolicy = try await components.workspaceStore.taskPolicy(
                    conversationID: conversationID)
            } catch {
                throw RunDomainError(.persistenceUnavailable, .storeReadFailed)
            }
        }
        // The exact per-run tool ceiling: persisted policy ∩ host ceiling
        // ∩ compiled/availability projection, plan-narrowed by the ORIGINAL
        // PlanToolPolicy, temporary-narrowed by the frozen public-web
        // allowlist (RunToolAssembly owns the intersection; the runtime
        // STILL re-validates every main/child call for temporary runs).
        let modeRaw = RunLaunchMode(rawValue: mode.rawValue) ?? .chat
        var ceiling = toolAssembly.allowedToolNames(
            taskPolicy: taskPolicy,
            hostCeiling: hostToolCeiling,
            mode: modeRaw,
            temporary: temporary)
        // Every shell route needs the same proven execution target. The typed
        // admission (never a swallowed `try?`) decides the exact narrowing:
        // a definitive no-environment, a transient refusal and an SSH route
        // stay distinguishable while the offered names remain conservative.
        ceiling = Self.narrowedToolCeiling(
            ceiling,
            universe: Set(components.registry.allDescriptors.map(\.name)),
            admission: routeAdmission,
            hasTargetDomain: components.executionTargets != nil,
            temporary: temporary,
            isNotes: isNotes)
        if !temporary, !isNotes,
           let installed = G02RuntimeComposition.shared.installedComposition, installed.epoch == epoch {
            let root = await LinuxWorkspaceAuthority.trustedWorkspaceRoot(
                runID: runID, conversationID: conversationID)
            let hidden = await installed.mcpDomain.prepareStdioForRun(
                taskID: conversationID, runID: runID, workspaceRoot: root,
                allowStart: modeRaw != .plan && ceiling?.isEmpty != true &&
                    RuntimeFacadeLinuxBindings.shared.isCapabilityQualified)
            if !hidden.isEmpty {
                let offered = ceiling ?? Set(components.registry.allDescriptors.map(\.name))
                ceiling = Set(offered.filter { name in !hidden.contains(where: { name.hasPrefix($0) }) })
            }
        }
        let toolsEnabled = ceiling.map { !$0.isEmpty } ?? true
        // The ORIGINAL provider adapter: the host/test factory override when
        // injected, otherwise the ORIGINAL ProviderAdapterFactory coverage
        // of every cloud wire protocol (no parallel adapter path).
        let adapter = runAdapter(for: launch.provider)
        // Required-auth secrets resolve through the registered gateway; the
        // bytes stay inside this path and never cross JNI/JSON/logs.
        let credentials: ProviderCredentials
        do {
            credentials = try await ingress.credentials(for: launch.provider)
        } catch let error as RunDomainError {
            throw error
        } catch {
            throw RunDomainError(.credentialUnavailable, .secretInvalidated)
        }
        // The ORIGINAL policy family for the persisted task policy. The
        // service wraps it in the ORIGINAL DynamicApprovalPolicy, so
        // `run.policy.update` mutates the SAME live service policy.
        let policy: any ApprovalPolicy
        if let notes, let provider = components.notesRuntime {
            // Document-assistant policy: the exact live Notes read/edit grant
            // decides the three closed tools deterministically; everything
            // else (which cannot appear under the closed ceiling) keeps the
            // ordinary human policy. Never a model-authored approval.
            policy = DynamicApprovalPolicy(provider.approvalPolicy(
                epoch: epoch, binding: notes, runID: runID,
                environmentID: environmentID))
        } else {
            policy = try await assembly.approvalPolicy(for: taskPolicy,
                                                       primaryModel: launch.model)
        }
        // The vault-backed credential-argument normalizer bound BEFORE any
        // tool argument reaches approval/audit/persistence/execution. nil
        // ONLY for a temporary run (the ORIGINAL RAM-only contract — raw
        // arguments stay in RAM through the public-web ceiling); an
        // ordinary run can never reach this point with an unbound
        // normalizer (admission refuses pre-effect).
        let normalizer: (@Sendable (ToolCall) async throws -> ToolCall)?
        if temporary {
            normalizer = nil
        } else {
            guard let credentialNormalizer = components.credentialNormalizer else {
                throw RunDomainError(.needsConfiguration, .normalizerUnbound)
            }
            let owner = RunCredentialOwner(scope: .conversation(conversationID))
            normalizer = { call in
                try await credentialNormalizer.normalized(call: call, runOwner: owner)
            }
        }
        // Frozen execution identity of this run and its delegated children.
        // The ADMITTED environment identity (proven before any effect) is an
        // immutable part of this service — never dropped. `localLinuxGuest`
        // stays the ACTUAL resolved truth: G02 resolves NO Linux guest, so it
        // is false; the ORIGINAL runtime child-binding guard still runs from
        // the bound id (AgentRuntime.swift:3336-3351). The separate
        // `localLinuxShellTarget` records whether THIS run's execution target
        // resolved to `.localLinux`; it gates the optional-cleanup corrective
        // path and the trusted PRoot package-review class for real shell
        // calls, never a deterministic allow or a `.linuxVM` guest claim.
        let model: ModelProfile
        let reasoningPolicy: ProviderReasoningPolicy
        let usesTools = toolsEnabled && (launch.model.explicitCapabilities ?? launch.model.capabilities).contains(.tools)
        if isNotes || temporary {
            model = launch.model
            reasoningPolicy = .modelDefault
        } else if explicitExecutionMode == .chat {
            (model, reasoningPolicy) = try await resolvedChatReasoningModel(
                runID: runID, launch: launch, goal: goal, attachments: reasoningAttachments,
                bundle: bundle, ingress: reasoningIngress, usesTools: usesTools, preferred: chatReasoning)
        } else {
            model = try await resolvedRunReasoningModel(
                runID: runID, launch: launch, goal: goal, attachments: reasoningAttachments,
                bundle: bundle, reasoningIngress: reasoningIngress,
                usesTools: usesTools)
            reasoningPolicy = .modelDefault
        }
        var configuration = Self.runtimeConfiguration(
            conversationID: conversationID,
            provider: launch.provider,
            model: model,
            mode: mode,
            ceiling: ceiling,
            toolsEnabled: toolsEnabled,
            temporary: temporary,
            environmentID: resolvedExecutionTarget?.target.kind == .localLinux
                ? resolvedExecutionTarget?.target.environmentID : environmentID,
            localLinuxShellTarget: resolvedExecutionTarget?.target.kind == .localLinux,
            explicitExecutionMode: explicitExecutionMode)
        configuration.reasoningPolicy = reasoningPolicy
        if var owner = owners[runID], owner.conversationID == conversationID,
           owner.epoch == epoch, !owner.cancelRequested, G02NativeRootEpoch.readback() == epoch,
           fenceIsValid(owner.launchToken) {
            owner.scheduleApprovalEnvironmentID = configuration.environmentID
            owner.scheduleApprovalContextCaptured = true
            register(owner)
        }
        if !temporary, !isNotes {
            configuration.userQuestionRecovery = UserQuestionHostAPI.shared.current(epoch: epoch)
            // Original persisted conversation/workspace ownership selects this
            // root. No App-root, first-project or temporary-directory fallback.
            // A Notes run is chat-only: it gets no Linux workspace root and no
            // job dependency probe (no Linux/environment/job role).
            let selectedBinding: (workspaceID: UUID, conversationID: UUID, rootURL: URL)?
            if retryWorkspaceReadOnly {
                selectedBinding = await LinuxWorkspaceAuthority.retryWorkspaceRootReadOnly(
                    runID: runID, conversationID: conversationID)
            } else {
                selectedBinding = await LinuxWorkspaceAuthority.trustedWorkspaceBinding(
                    runID: runID, conversationID: conversationID)
            }
            configuration.workspaceRootURL = selectedBinding?.rootURL
            // Capture the ACTUAL root passed into this service, without an
            // intervening suspension. A candidate is not approval authority:
            // normal starts promote it only with an active-run readback;
            // retry can promote it only after the resume transaction commits.
            if let configured = configuration.workspaceRootURL, let selected = selectedBinding,
               selected.conversationID == conversationID,
               selected.rootURL.standardizedFileURL == configured.standardizedFileURL,
               let rootHandle = WorkspaceApprovalRootHandle(root: configured),
               var owner = owners[runID], owner.conversationID == conversationID,
               owner.epoch == epoch, !owner.cancelRequested,
               G02NativeRootEpoch.readback() == epoch, fenceIsValid(owner.launchToken) {
                // Both fresh and resumed candidates freeze the ID and URL
                // that were selected together for the actual service.
                let candidate = WorkspaceApprovalLaunchCandidate(
                    workspaceID: selected.workspaceID, rootURL: configured,
                    allowedPaths: configuration.allowedWorkspacePaths, rootHandle: rootHandle)
                owner.workspaceApprovalCandidate = candidate
                register(owner)
                // Retry is NEVER promoted until its own C1 commit succeeds.
                if !retryWorkspaceReadOnly {
                    let resolved = await LinuxWorkspaceAuthority.approvalWorkspaceReadOnly(runID: runID)
                    if var current = owners[runID], current.conversationID == conversationID,
                       current.epoch == epoch, !current.cancelRequested,
                       current.launchToken == owner.launchToken, fenceIsValid(current.launchToken),
                       G02NativeRootEpoch.readback() == epoch,
                       current.workspaceApprovalCandidate == candidate,
                       let proof = candidate.promote(current: resolved, conversationID: conversationID) {
                        current.workspaceApprovalProof = proof
                        current.workspaceApprovalCandidate = nil
                        register(current)
                    }
                }
            }
            // PRoot is not a VM; retain the conservative approval class.
            configuration.outstandingDependencies = {
                await RuntimeFacadeJobBindings.shared.outstandingRunDependencies(runID: runID)
            }
        }
        if !temporary, !isNotes, let checklist = bundle.taskChecklist {
            // Same original provider used by iOS. Temporary runs never
            // receive a durable checklist or inherit one from the owner.
            configuration.planChecklistProvider = {
                try? await checklist.latest(conversationID: conversationID)
            }
        }
        if !temporary, !isNotes {
            // RB4 ordinary-run skill composition caller (the declared
            // "SkillsDomain.runtimeSelection ⇄ FloeAgentRuntime.Configuration"
            // port): enabled-guide ROUTING METADATA only. The selection is
            // computed from the CURRENT stores for this exact runID and binds
            // activeSkillIDs/relatedSkillIDsByTool — the same two fields the
            // iOS ConversationCenter binds. It is NEVER a replacement tool
            // ceiling: allowedToolNames from the selection is deliberately
            // NOT applied (guides never replace the conversation's tool
            // universe), no grant is invented, and a missing/retired domain
            // simply leaves the runtime defaults (empty metadata) instead of
            // failing the launch. Pinning of per-run validated bytes stays
            // lazy at the exact skill.read seam (SkillManaging.read(id:runID:)).
            if let installed = G02RuntimeComposition.shared.installedComposition,
               installed.epoch == epoch {
                if let selection = try? await installed.skillsDomain
                    .runtimeSelection(runID: runID) {
                    configuration.activeSkillIDs = selection.activeSkillIDs
                    configuration.relatedSkillIDsByTool = selection.relatedSkillIDsByTool
                }
            }
        }
        // The ORIGINAL executor over the run-scoped registry; availability
        // and descriptor authority stay the registry's truth.
        let executor = CatalogToolExecutor(runners: notesRegistry ?? components.registry)
        // Temporary runs never write recovery checkpoints or intelligence /
        // discovery rows (RAM-only retention; goal mode already refused at
        // admission without an intelligence store). Ordinary runs use the
        // generation's reviewed checkpoint store and the bundle's own
        // intelligence/discovery stores.
        let checkpointStore: (any CheckpointStore)? =
            (temporary || isNotes) ? nil : components.checkpoints
        let intelligenceStore = (temporary || isNotes) ? nil : bundle.intelligence
        let discoveryStore = (temporary || isNotes) ? nil : bundle.discovery
        let personalizationProvider =
            (temporary || isNotes) ? nil : components.personalizationProvider
        // G09-R2 model context: the media projects the user explicitly
        // connected to THIS task, read from the durable native association.
        // Reference data only — the native binding/runtime authority still
        // authorizes every call. Temporary/Notes runs never receive it, and an
        // unbound provider or read failure simply yields no note.
        let mediaTaskContext: [String]
        if temporary || isNotes {
            mediaTaskContext = []
        } else if let provider = components.mediaTaskContext {
            mediaTaskContext = await provider(conversationID)
        } else {
            mediaTaskContext = []
        }
        let service = ConversationRunService(
            configuration: configuration,
            adapter: adapter,
            policy: policy,
            executor: executor,
            credentials: credentials,
            gate: temporary ? nil : gate,
            checkpointStore: checkpointStore,
            contextEngine: HybridContextEngine(),
            toolCallNormalizer: normalizer,
            intelligenceStore: intelligenceStore,
            discoveryStore: discoveryStore,
            conversationStore: bundle.conversations,
            runStore: bundle.runs,
            runningInputStore: bundle.runningInputs,
            runID: runID,
            conversationHistory: history,
            currentUserImages: images,
            runContext: ConversationRunService.RunContext(
                // A Notes run receives the app-generated navigation context as
                // skill instructions (data + workflow guidance; it grants
                // nothing) and nothing else: no workspace, plan, goal, memory,
                // profile, listing or project instructions.
                workspaceName: (temporary || isNotes) ? nil : workspaceName,
                executionTarget: resolvedExecutionTarget.map {
                    "\($0.target.kind.rawValue):\($0.target.environmentID) revision=\($0.target.revision)"
                } ?? routeAdmission.contextToken,
                availableToolNames: ceiling,
                skillInstructions: isNotes ? notes?.contextText : nil,
                taskResources: mediaTaskContext,
                // Ordinary Full/Play tasks receive only guidance for capabilities
                // actually offered. Notes/temporary contexts retain their ceilings.
                workspaceNotes: AndroidExecutionGuidance.workspaceNotes(
                    temporary: temporary, isNotes: isNotes,
                    availableTools: ceiling ?? Set(components.registry.allDescriptors.map(\.name)))),
            personalizationProvider: personalizationProvider,
            resourceAccessCleanup: nil,
            artifactRootURL: components.artifactRootURL)
        // The REAL per-run delegate/subagent wiring: the ORIGINAL
        // registerDelegateTool + SubagentRunner bound to this exact runID
        // (DelegateTool.swift:209-217 + SubagentRunner.swift:186-198). The
        // durable child store rides the SAME bundle; the state-change hook
        // feeds the facade's existing child accounting path (exact-token
        // attach/detach + durable cross-check) — observation only, never a
        // permission channel. Retired ONLY at the real terminal via
        // `tools.retireDelegate(runID:)` in `retire`.
        let childStore: (any ChildRunStoring)? = (temporary || isNotes) ? nil : bundle.childRuns
        let runner = SubagentRunner(
            provider: launch.provider,
            model: model,
            adapter: adapter,
            credentials: credentials,
            executor: executor,
            childRunStore: childStore,
            onChildStateChange: { [weak self] snapshot in
                guard let self else { return }
                await self.handleTracked(event: .childRunChanged(snapshot),
                                         runID: runID)
            })
        if !isNotes {
            // A Notes run never delegates: its ceiling has no delegate tool and
            // its bundle has no child store. Registering the delegate runner
            // would also add its descriptor to the isolated registry.
            await tools.registerDelegate(runner: runner, for: runID)
        }
        // G09-R2 agent generation relaunch resume (job-6b686caa5ffe4761):
        // launching a real conversation run is the conversation-scoped pump
        // that re-attaches the task to the runtime. Restart bounded poll
        // workers for THIS conversation's retained durable video jobs and
        // classify single-shot image jobs that lost their process unknown —
        // through the SAME shared generation worker table/root-stop fence,
        // never a second engine. Non-blocking: the launch proceeds while the
        // bounded workers settle; a root stop cancels and drains them.
        if !temporary && !isNotes {
            Task { [epoch] in
                await G09R2AgentGenerationService.shared.resumeStaleJobs(
                    epoch: epoch, conversationID: conversationID)
            }
        }
        return service
    }
}

// MARK: - Owned tool/child exact-token accounting (RUN-S1 repair)

extension FacadeRunDomain {
    /// Attaches the `.tool` exact token for one live provider call. Called
    /// at the REAL toolLifecycle .requested/.started boundary; the token
    /// detaches ONLY at the matching .finished (or run retirement after the
    /// final writes). Registry saturation degrades conservatively
    /// (`degradedToolAccounting`) so a later delete drain never
    /// under-counts quiescence.
    func attachTool(runID: UUID, callID: String) {
        guard var ownership = owners[runID], ownership.epoch == epoch else { return }
        let key = RuntimeOwnedWorkKind.tool.rawValue + ":" + callID
        guard ownership.ownedTokens[key] == nil else { return }
        switch RuntimeOwnedWorkRegistry.shared.attach(
            epoch: epoch, kind: .tool,
            ownerID: runID.uuidString + ":tool:" + callID) {
        case .attached(let token):
            ownership.ownedTokens[key] = token
            register(ownership)
            recordDrainEvidence(conversationID: ownership.conversationID, token: token)
        case .rejected, .invalidIdentity:
            ownership.degradedToolAccounting = true
            register(ownership)
        }
    }

    /// Detaches the `.tool` exact token at the REAL .finished boundary.
    /// A late/duplicate finish for an unknown call is a no-op, never a
    /// resurrection.
    func detachTool(runID: UUID, callID: String) {
        guard var ownership = owners[runID] else { return }
        let key = RuntimeOwnedWorkKind.tool.rawValue + ":" + callID
        guard let token = ownership.ownedTokens.removeValue(forKey: key) else { return }
        RuntimeOwnedWorkRegistry.shared.detach(token)
        register(ownership)
    }

    /// Attaches the `.childRun` exact token when the durable/live graph
    /// first shows a child non-terminal; also tracks it in
    /// `pendingChildRunIDs` for the drain report.
    func attachChild(runID: UUID, childRunID: UUID) {
        guard var ownership = owners[runID], ownership.epoch == epoch else { return }
        let key = RuntimeOwnedWorkKind.childRun.rawValue + ":" + childRunID.uuidString
        guard ownership.ownedTokens[key] == nil else { return }
        switch RuntimeOwnedWorkRegistry.shared.attach(
            epoch: epoch, kind: .childRun, ownerID: childRunID.uuidString) {
        case .attached(let token):
            ownership.ownedTokens[key] = token
            ownership.pendingChildRunIDs.insert(childRunID)
            register(ownership)
            recordDrainEvidence(conversationID: ownership.conversationID, token: token)
        case .rejected, .invalidIdentity:
            ownership.degradedToolAccounting = true
            register(ownership)
        }
    }

    /// Detaches the `.childRun` exact token at the child's durable/live
    /// terminal; the child leaves the pending set exactly once.
    func detachChild(runID: UUID, childRunID: UUID) {
        guard var ownership = owners[runID] else { return }
        let key = RuntimeOwnedWorkKind.childRun.rawValue + ":" + childRunID.uuidString
        ownership.pendingChildRunIDs.remove(childRunID)
        guard let token = ownership.ownedTokens.removeValue(forKey: key) else {
            register(ownership)
            return
        }
        RuntimeOwnedWorkRegistry.shared.detach(token)
        register(ownership)
    }
}

// MARK: - Owned P8 maintenance feed dispatch (RUN-S3 repair)

extension FacadeRunDomain {
    /// The exact source identity of one feed delivery: the stable durable
    /// identity (message id for the user-message commit, run id for the
    /// terminal truth) — never a per-message retained set, never a replay
    /// counter.
    enum FeedDelivery: Sendable {
        case userMessage(RunIntelligenceEvent)
        case terminal(RunIntelligenceCompletionEvent)

        var tag: String {
            switch self {
            case .userMessage(let event):
                return "msg-" + event.messageID.uuidString
            case .terminal(let event):
                return "term-" + event.runID.uuidString
            }
        }

        var conversationID: UUID {
            switch self {
            case .userMessage(let event): return event.conversationID
            case .terminal(let event): return event.conversationID
            }
        }

        var isTerminal: Bool {
            if case .terminal = self { return true }
            return false
        }
    }

    /// ACQUIRE-then-deliver, made structural (Main P8 correction): the
    /// owned-root registry attach runs UNDER THE CURRENT EPOCH at the call
    /// site — BEFORE this function returns and therefore before any feed
    /// await — and the per-conversation lease map entry + drain evidence
    /// land in the SAME actor step, so the delete drain / root retirement
    /// see the exact token from the moment the launch pipeline dispatches.
    /// Fenced states refuse the FEED (typed counters), never fake a
    /// delivery; a feed NEVER fires from a temporary identity (callers gate
    /// on `bundle.identity` before dispatching).
    func acquireFeedLease(conversationID: UUID, tag: String)
        -> RuntimeOwnedWorkToken? {
        guard !retirementFenced, globalFence == nil,
              deleteGuards[conversationID] == nil else {
            feedStats.fenceSkipped += 1
            return nil
        }
        let ownerID = conversationID.uuidString + ":p8:" + tag
        switch RuntimeOwnedWorkRegistry.shared.attach(epoch: epoch, kind: .conversation,
                                                      ownerID: ownerID) {
        case .attached(let token):
            feedLeases[conversationID, default: [:]][token.receipt] = token
            recordFeedEvidence(conversationID: conversationID, token: token)
            return token
        case .rejected, .invalidIdentity:
            feedStats.saturatedSkipped += 1
            return nil
        }
    }

    /// Releases the lease after the handler REALLY returned (or was
    /// refused). Drains keep waiting on the map entry until this runs.
    func releaseFeedLease(conversationID: UUID, token: RuntimeOwnedWorkToken) {
        RuntimeOwnedWorkRegistry.shared.detach(token)
        feedLeases[conversationID]?.removeValue(forKey: token.receipt)
        if feedLeases[conversationID]?.isEmpty == true {
            feedLeases[conversationID] = nil
        }
        feedStats.delivered += 1
        feedDeliveredObserved[conversationID, default: 0] += 1
    }

    /// Dispatches ONE real owned maintenance Task for a committed-source
    /// feed. The launch/retire path is NEVER blocked on the handler: the
    /// ordinary chat/terminal proceeds while a stalled source-index /
    /// organize / generation feed holds only its exact lease — which the
    /// per-conversation delete drain and the root shutdown wait for. No
    /// timeout detach, no unowned Task, exactly-once per stable source
    /// identity (the caller's flag/set guards duplication).
    func dispatchIntelligenceFeed(runID: UUID, _ delivery: FeedDelivery) {
        guard let feed = components.intelligenceFeed else { return }
        let conversationID = delivery.conversationID
        guard let token = acquireFeedLease(conversationID: conversationID,
                                           tag: delivery.tag) else { return }
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            switch delivery {
            case .userMessage(let event):
                await feed.ordinaryUserMessageCommitted(event, feedToken: token.receipt)
            case .terminal(let event):
                await feed.ordinaryRunCompleted(event, feedToken: token.receipt)
            }
            await self.feedTaskFinished(runID: runID, taskID: taskID,
                                        conversationID: conversationID,
                                        token: token,
                                        terminal: delivery.isTerminal,
                                        tag: delivery.tag)
        }
        feedMaintenanceTasks[runID, default: [:]][taskID] = task
    }

    /// Completion bookkeeping for one feed Task: release the exact lease,
    /// drop the Task handle, prune terminal exactly-once state and bound
    /// the evidence windows once the trusted terminal settled and no delete
    /// guard needs the drain proof.
    private func feedTaskFinished(runID: UUID, taskID: UUID, conversationID: UUID,
                                  token: RuntimeOwnedWorkToken, terminal: Bool,
                                  tag: String) {
        releaseFeedLease(conversationID: conversationID, token: token)
        feedMaintenanceTasks[runID]?.removeValue(forKey: taskID)
        if feedMaintenanceTasks[runID]?.isEmpty == true {
            feedMaintenanceTasks[runID] = nil
        }
        if terminal {
            // The trusted terminal for this run is fed; its exactly-once
            // guard entry can go. Sibling runs of the same conversation
            // carry their own identities.
            feedTerminalsDone.remove(runID)
        }
        pruneFeedBookkeeping(conversationID: conversationID)
        _ = tag
    }

    /// Bounded live bookkeeping (Main RUN-S3 correction): evidence arrays
    /// keep only the most recent window per conversation and the delivered
    /// observation counter is reset at the trusted terminal — while a
    /// delete guard is open the proof is PRESERVED untouched (the drain
    /// cross-checks exact tokens live, so nothing here may erase its
    /// window). No unbounded per-completed-run or every-message retention.
    private func pruneFeedBookkeeping(conversationID: UUID) {
        guard deleteGuards[conversationID] == nil else { return }
        let bound = Self.feedEvidenceWindowBound
        if let evidence = feedEvidence[conversationID], evidence.count > bound {
            feedEvidence[conversationID] = Array(evidence.suffix(bound))
        }
        if let evidence = drainEvidence[conversationID], evidence.count > bound {
            drainEvidence[conversationID] = Array(evidence.suffix(bound))
        }
        feedDeliveredObserved[conversationID] = nil
    }

    /// Per-conversation retained evidence window (live/fence bookkeeping
    /// bound; the durable thread and registry remain the authorities).
    static let feedEvidenceWindowBound = 64
}
