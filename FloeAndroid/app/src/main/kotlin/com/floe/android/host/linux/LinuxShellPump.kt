// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import android.content.Context
import android.os.IBinder
import com.floe.android.runtimeipc.RuntimeExecutionTrace
import com.floe.android.runtimeipc.ShellStopReason
import com.floe.android.runtimeipc.ShellStopReasonLatch
import com.floe.android.runtimeipc.RuntimeExecutionTrace.Stage
import com.floe.android.host.RunForegroundBinding
import com.floe.android.host.services.C01ManagedServiceOwner
import com.floe.android.bridge.LinuxShellNative
import com.floe.android.runlifecycle.ForegroundLease
import com.floe.android.runlifecycle.OperationKind
import com.floe.android.runlifecycle.RunForegroundController
import com.floe.android.runlifecycle.RunStopHandler
import com.floe.android.runtimeipc.RuntimeConnection
import com.floe.android.runtimeipc.RuntimePeerProof
import com.floe.android.workspacebridge.CoreWorkspaceGrant
import com.floe.android.workspacebridge.WorkspaceOwnershipProbe
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/** App-owned transient transport. Original Swift services remain job/run authority. */
class LinuxShellPump(context: Context, private val scope: CoroutineScope) {
    internal class AdmissionRefused(val code: String = "runtime_not_started") : IllegalStateException("Runtime refused admission")
    private val context = context.applicationContext
    private val foreground = RunForegroundController.forApplication(context)
    /**
     * Application-owned binding that holds the REAL agent-run foreground
     * leases. Wired by FloeApplication once the host exists; null means no
     * real protection can be claimed, so an automatic parent resume is
     * refused instead of dispatching unprotected provider/tool work.
     */
    @Volatile
    internal var runForeground: (() -> RunForegroundBinding?)? = null
    /** UI-only lifecycle handoff; identities come from the native-minted grant. */
    @Volatile
    internal var onBackgroundWorkStarted: ((Long, UUID, UUID) -> Unit)? = null
    private val epoch = AtomicLong()
    private val starts = Mutex()
    private val admissionClosed = AtomicBoolean()
    private class TerminalReceipt(
        val epoch: Long, val runID: String, val toolCallID: String?, val sessionID: String?, val proof: String,
    ) {
        /** True while the runtime's own read index still serves this released
         *  session. A typed refusal for a session the runtime no longer holds
         *  flips it ONCE; every later poll then answers from the recorded REAL
         *  terminal without any IPC — never a fresh bind/death-link per poll
         *  (the Full 13 JNI global-reference overflow). */
        @Volatile var runtimeServesSession = true
    }
    private val terminals = LinkedHashMap<String, TerminalReceipt>()
    private val slots = Semaphore(4)
    private var reader: Job? = null
    /** ONE read-only runtime channel (status / released-session pages /
     *  capability) reused for this pump generation. Opened lazily and closed
     *  on the epoch fence; it must never be one `bindService` per poll. */
    private var readChannel: LinuxRuntimeChannelLease? = null
    /** Count-only boundedness evidence: how many authenticated channels this
     *  pump opened in total. A healthy generation opens ONE per live session,
     *  ONE read-only channel and one per preflight/sync — never one per poll. */
    private val channelOpens = AtomicLong()
    private val work = ConcurrentHashMap<String, OwnedSession>()
    private class OwnedJobForeground(val epoch: Long) {
        val ended = AtomicBoolean()
        @Volatile var lease: ForegroundLease? = null
    }
    private val jobForeground = ConcurrentHashMap<String, OwnedJobForeground>()
    /** R3 first-use NON-EXECUTING workspace preflights (one per real run, and
     *  since G05-R3 one per explicit RUN-LESS terminal action). */
    private val preflights = ConcurrentHashMap<String, OwnedPreflight>()
    /** App-owned live readiness controller. Set by Application BEFORE
     *  [start]; a null controller means no preflight can ever qualify
     *  (fail closed), never a boolean bypass. */
    @Volatile var readiness: LinuxRuntimeReadinessController? = null
    val boundNativeEpoch: Long get() = epoch.get()

    /** Ask only an already mounted owner. The UI cannot select a runtime,
     * mint a grant, open a shell, or supply a project path. A sibling shell
     * may share a mount, so only an explicit identity refusal permits looking
     * for the actual owner. Never replay an ambiguous transport failure. */
    suspend fun requestWorkspaceSync(taskID: String, workspaceID: String, expectedEpoch: Long): String =
        withContext(Dispatchers.IO) {
            if (boundNativeEpoch != expectedEpoch || admissionClosed.get()) return@withContext "unavailable"
            for (owner in work.values) {
                val grant = owner.workspaceGrant ?: continue
                if (owner.nativeEpoch != expectedEpoch || grant.rootEpoch != expectedEpoch ||
                    !grant.workspaceID.equals(workspaceID, true) || !grant.conversationID.equals(taskID, true) ||
                    owner.stop.get() || owner.lease.isClosed || work[owner.controlID] !== owner) continue
                val reply = try {
                    owner.exchange("workspace.syncLive", JSONObject().put("projectID", grant.projectID)
                        .put("runID", grant.runID).put("dirtyPaths", org.json.JSONArray()))
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    return@withContext "unavailable"
                }
                if (boundNativeEpoch != expectedEpoch || owner.workspaceGrant !== grant ||
                    work[owner.controlID] !== owner) return@withContext "unavailable"
                when (val state = reply.optString("state")) {
                    "waiting", "conflict", "synced" -> return@withContext state
                    "refused" -> when (reply.optString("code")) {
                        "workspaceIdentityChanged", "workspaceNotLive" -> continue
                        "runtimeBusy" -> return@withContext "waiting"
                        else -> return@withContext "unavailable"
                    }
                    else -> return@withContext "unavailable"
                }
            }
            "idle"
        }

    /**
     * Bounded READ-ONLY diagnostic for the Diagnostics & About surface: the
     * MOST RECENT host-side terminal composition ([LinuxTerminalLatency]) as a
     * closed `hostLatency v1 ...` string, or null before the first terminal.
     * Stage names and integer durations only — no command, path, payload or
     * identifier — and reading it mutates nothing. Main may render it next to
     * the runtime's own `status.lastTerminalPhases`; this pump never fabricates
     * the engine half it cannot measure.
     */
    fun lastTerminalLatency(): String? = LinuxTerminalLatency.lastSummary()

    fun requestSessionStop(sessionID: String) {
        val owner = work.values.firstOrNull { it.sessionID == sessionID } ?: return
        scope.launch(Dispatchers.IO) { owner.requestStop() }
    }

    /** Counters are the ORIGINAL restore pass's SUCCESSFUL reverse file
     *  operations; planned or post-hoc actions are never counted here. */
    internal data class FailedStartEvidence(val failureCode: String, val recovery: JsonObject)

    /** The runtime engine's OWN bounded start-failure token (a closed
     *  lowercase snake_case `code`, plus an optional bounded numeric errno).
     *  It rides the SAME kernel failed terminal as the workspace addenda but
     *  needs no recovery object and no session-key echo: the exact-request
     *  origin at capture plus the epoch re-check at completion are its whole
     *  binding. */
    internal data class RuntimeStartFailure(val code: String, val errno: Int?, val detail: String? = null)
    private data class StartFailureCapture(
        val workspace: FailedStartEvidence?, val runtime: RuntimeStartFailure?)

    private inner class OwnedSession(val controlID: String, val nativeEpoch: Long, val runID: String,
                                     val toolCallID: String?, val stdio: Boolean = false) {
        /** G07.1 terminal04: bounded host-side phase composition for THIS
         *  dispatch (diagnostic only; admission/lease rules are untouched).
         *  Published exactly once from whichever observer sees the terminal. */
        val latency = LinuxTerminalLatency.begin()
        lateinit var lease: ForegroundLease
        /** ONE authenticated channel for this session's ACTUAL lifetime.
         *  Routine `ok=false` refusals are replies and never drop it; a real
         *  transport loss reopens it once on the next call. finish()/finishDeferred()
         *  close it exactly once. */
        val channel = LinuxRuntimeChannelLease("session-$controlID") {
            openRuntimeChannel(lease.runtimePermit, workspaceGrant)
        }
        /** Bounded fatal-refusal latch: after repeated typed poll refusals the
         *  runtime no longer holds this session's in-memory receipt, so later
         *  polls answer the SAME typed refusal without IPC instead of a 50 ms
         *  bind/link loop. Never a terminal release, never a retry. */
        @Volatile private var refusedPollCode: String? = null
        private val refusedPollCount = java.util.concurrent.atomic.AtomicInteger()
        @Volatile var workspaceGrant: CoreWorkspaceGrant? = null
        /** The Core grant's session key captured at mint time (before finish
         *  nulls the grant). ONE failed-start receipt handoff re-binds its
         *  identity against this exact value; it is never re-derived from
         *  the exception or any later object. */
        @Volatile var grantSessionKey: String? = null
        /** The kernel's own failed terminal for EXACTLY this control request,
         *  captured BEFORE the throw (the first real failed terminal wins;
         *  queued/running/unknown/completed states capture nothing). Held
         *  ONLY until the original failed-start claim is completed after the
         *  REAL drain/quiescence AND the original grant/CoreIO close inside
         *  [finish]. A captured-but-unbound receipt is never published. */
        private val startFailure = AtomicReference<StartFailureCapture?>()
        fun recordStartFailure(value: JSONObject) {
            val text = value.toString()
            startFailure.compareAndSet(null, StartFailureCapture(
                sanitizeFailedStartReceipt(text, controlID),
                sanitizeStartFailureCode(text, controlID)))
        }
        fun failedStartEvidenceOrNull(): FailedStartEvidence? = startFailure.get()?.workspace
        fun runtimeStartFailureOrNull(): RuntimeStartFailure? = startFailure.get()?.runtime
        /** True once a repeated typed poll refusal latched this session: later
         *  polls answer it without IPC (never a fresh bind per poll). */
        fun pollRefusalLatched(): Boolean = refusedPollCode != null
        val settlementLock = Mutex()
        private var settledProof: String? = null
        suspend fun hasSettledProof(): Boolean = settlementLock.withLock { settledProof != null }
        val stop = AtomicBoolean()
        private val stopCause = ShellStopReasonLatch()
        private val tracedStopTargets = ConcurrentHashMap.newKeySet<Stage>()
        @Volatile var sessionID: String? = null
        /** The runtime PROCESS boot token that admitted this exact session
         *  (from the real start reply). A later status read with a different
         *  token proves a new component process: this lease can no longer be
         *  addressed, so it must not keep a foreground grant forever. */
        @Volatile var runtimeGeneration: String? = null
        /** G07.3A: a workspace export retained after this session stopped
         *  while another owned session still mounted the same workspace. The
         *  grant/lease/connection are held ONLY until the runtime reports the
         *  shared export settled (never by elapsed time, never fabricated). */
        @Volatile var deferredWorkspaceKey: String? = null
        @Volatile var deferredClosed = false
        @Volatile var deferredOutcome: String? = null

        suspend fun exchange(operation: String, payload: JSONObject = JSONObject(), requestID: String = UUID.randomUUID().toString()): JSONObject {
            val latched = refusedPollCode
            if (latched != null && operation in POLLED_OPERATIONS) throw AdmissionRefused(latched)
            val envelope = channel.exchange(operation, payload, requestID)
            try {
                val reply = result(envelope)
                if (operation in POLLED_OPERATIONS) refusedPollCount.set(0)
                return reply
            } catch (failure: AdmissionRefused) {
                // A well-formed refusal crossed the wire: the binder is healthy
                // and is REUSED (reopening per refusal was the leak + churn).
                // Only a repeated "runtime no longer holds this session" answer
                // latches the session, and still only as a typed refusal.
                if (operation in POLLED_OPERATIONS && failure.code in FINAL_POLL_REFUSALS &&
                    refusedPollCount.incrementAndGet() >= POLL_REFUSAL_LATCH_AFTER
                ) refusedPollCode = failure.code
                throw failure
            }
        }

        suspend fun poll(payload: JSONObject): JSONObject = pollWithSettlement(
            settlement = settlementLock,
            isSettled = { settledProof != null },
            live = { exchange("shell.poll", payload) },
            retired = { readTerminalPoll(payload, JSONObject(checkNotNull(settledProof))) },
        )

        suspend fun requestStop(reason: ShellStopReason = ShellStopReason.USER_STOP) {
            if (reason == ShellStopReason.TIMEOUT) {
                check(sessionID != null) { "A command deadline cannot precede execution admission" }
            }
            val acceptedCause = stopCause.capture(reason)
            val stopStage = if (sessionID == null) Stage.PUMP_STOP_REQUEST else Stage.PUMP_STOP_SESSION
            if (tracedStopTargets.add(stopStage)) RuntimeExecutionTrace.mark(stopStage)
            stop.set(true)
            val target = sessionID?.let { JSONObject().put("sessionID", it) }
                ?: JSONObject().put("requestID", controlID)
            if (acceptedCause == ShellStopReason.TIMEOUT) {
                target.put("stopReason", acceptedCause.wireValue)
            }
            try { exchange("shell.cancel", target) } catch (_: Exception) { /* receipt/watch retains ownership */ }
        }

        suspend fun finish(proof: JSONObject) = settlementLock.withLock {
            settledProof?.let { return@withLock JSONObject(it) }
            // G07.3A DEFERRED WORKSPACE EXPORT: the runtime proved this
            // process's terminal, but another owned session still mounts the
            // same guest workspace. Exporting now would race its live files,
            // so the Core grant, the foreground lease and this ownership entry
            // stay held until the LAST session's real export is reported. No
            // timer, no forced close, no second pipeline.
            val deferredKey = proof.optString("workspaceKey")
                .takeIf {
                    proof.optString("workspaceStatus") == "deferred" &&
                        proof.optBoolean("workspaceOwner", true) &&
                        it.isNotEmpty()
                }
            if (deferredKey != null) {
                deferredWorkspaceKey = deferredKey
                proof.put("workspaceKey", deferredKey)
                synchronized(terminals) {
                    terminals[controlID] = TerminalReceipt(nativeEpoch, runID, toolCallID, sessionID, proof.toString())
                    while (terminals.size > 128) terminals.remove(terminals.keys.first())
                }
                settledProof = proof.toString()
                scope.launch(Dispatchers.IO) { awaitDeferredExport(deferredKey) }
                return@withLock JSONObject(proof.toString())
            }
            // The runtime's terminal page is the AUTHORITATIVE workspace
            // outcome for THIS session: it is present for an owner that
            // exported, a deferred owner, a participant whose shared export
            // was serviced by the last global session, and the honest
            // unknown/failure paths. The Core grant receipt is the proof for
            // the OWNER's own export and supplies recovery evidence; it must
            // not overwrite a participant/deferred runtime status with
            // "unknown" (its grant never ran an export).
            val runtimeStatus = proof.optString("workspaceStatus")
                .takeIf { it.isNotEmpty() && it != "unknown" }
            val runtimeRecoveryRef = proof.optString("workspaceRecoveryRef")
                .takeIf { it.isNotEmpty() }
            // Drain Core file callbacks before publishing any terminal proof,
            // completing the native waiter, or releasing original Root work.
            val grant = workspaceGrant
            grant?.close()
            // Only an ACTUAL Core-owned export reply can prove saved files.
            val saved = grant?.exportReceipt()?.let { bytes -> runCatching { objectBytes(bytes) }.getOrNull() }
            proof.remove("workspaceStatus"); proof.remove("workspaceRecoveryRef")
            val recovery = saved?.optJSONObject("recovery")
            val sameSession = grant != null && recovery?.optString("sessionKey") == grant.sessionKey
            val receiptStatus = saved?.optString("result")?.takeIf {
                sameSession && saved?.optBoolean("ok") == true && it in setOf("synced", "conflict", "aborted")
            }
            val status = runtimeStatus ?: receiptStatus ?: "unknown"
            proof.put("workspaceStatus", status)
            if (status != "synced") {
                val recoveryRef = runtimeRecoveryRef ?: grant?.sessionKey
                if (recoveryRef != null) proof.put("workspaceRecoveryRef", recoveryRef)
            }
            // Additive OPTIONAL recovery projection: the runtime's own import
            // facts (kept ONLY when the exact session/run identity matches)
            // merged with the ACTUAL Core-side EXPORT_FINISH reply when this
            // grant captured one. Missing/unbound → the field stays absent;
            // nothing is zeroed or fabricated.
            val pageRecovery = proof.optJSONObject("workspaceRecovery")
            proof.remove("workspaceRecovery")
            val merged = runCatching {
                mergeWorkspaceRecovery(
                    pageRecovery?.let { kotlinx.serialization.json.Json.parseToJsonElement(it.toString())
                        as? kotlinx.serialization.json.JsonObject },
                    saved?.let { kotlinx.serialization.json.Json.parseToJsonElement(it.toString())
                        as? kotlinx.serialization.json.JsonObject },
                    grant?.sessionKey,
                    runID,
                )
            }.getOrNull()?.toString()
            if (merged != null) proof.put("workspaceRecovery", JSONObject(merged))
            workspaceGrant = null
            proof.put("epoch", nativeEpoch)
            synchronized(terminals) {
                terminals[controlID] = TerminalReceipt(nativeEpoch, runID, toolCallID, sessionID, proof.toString())
                while (terminals.size > 128) terminals.remove(terminals.keys.first())
            }
            channel.close()
            lease.close()
            work.remove(controlID, this)
            settledProof = proof.toString()
            JSONObject(proof.toString())
        }

        /** The POSITIVE pre-admission terminal: the runtime refused this exact
         *  start before any command could be admitted. Unlike [finish] this
         *  records no workspace/terminal fields (none were ever observed),
         *  closes only what THIS claim really holds, and keeps the proof
         *  minimal so it can never be mistaken for a released lease. */
        suspend fun finishNotStarted(reason: String?) = settlementLock.withLock {
            settledProof?.let { return@withLock JSONObject(it) }
            workspaceGrant?.close()
            workspaceGrant = null
            channel.close()
            if (this::lease.isInitialized) lease.close()
            work.remove(controlID, this)
            val proof = notStartedProof(reason)
            synchronized(terminals) {
                terminals[controlID] = TerminalReceipt(nativeEpoch, runID, toolCallID, null, proof.toString())
                while (terminals.size > 128) terminals.remove(terminals.keys.first())
            }
            settledProof = proof.toString()
            JSONObject(proof.toString())
        }

        /** Proof-only variant for a failure that happened BEFORE this claim
         *  registered its lease/grant (nothing is left to close). */
        fun publishUnstartedProof(reason: String?) {
            val proof = notStartedProof(reason)
            synchronized(terminals) {
                terminals[controlID] = TerminalReceipt(nativeEpoch, runID, toolCallID, null, proof.toString())
                while (terminals.size > 128) terminals.remove(terminals.keys.first())
            }
        }

        private fun notStartedProof(reason: String?): JSONObject =
            JSONObject().put("state", "not_started").put("requestID", controlID)
                .put("epoch", nativeEpoch).also { proof ->
                    reason?.takeIf { REFUSAL_TOKEN.matches(it) }
                        ?.let { token -> proof.put("reason", token) }
                }

    }

    /** Polls the runtime's REAL shared-export status, then closes the
     *  retained grant/lease exactly once. A fenced/unavailable transport means
     *  the export did NOT settle: the entry is still closed (ownership cannot
     *  outlive the generation) and the outcome stays honestly non-synced. */
    private suspend fun OwnedSession.awaitDeferredExport(key: String) {
        var outcome = "unknown"
        var consecutiveFailures = 0
        while (true) {
            val reply = runCatching {
                exchange("workspace.exportStatus", JSONObject().put("workspaceKey", key))
            }.getOrNull()
            if (reply == null) {
                // A fenced/absent transport can never prove the shared export;
                // close the retained ownership honestly after a bounded
                // failure run (a HEALTHY pending export is never timed out).
                if (++consecutiveFailures >= 20) break
                delay(500)
                continue
            }
            consecutiveFailures = 0
            val status = reply.optString("workspaceStatus").orEmpty()
            if (status.isNotEmpty() && status != "pending" && status != "unknown") {
                outcome = status
                break
            }
            delay(500)
        }
        finishDeferred(outcome)
    }

    private suspend fun OwnedSession.finishDeferred(outcome: String) = settlementLock.withLock {
        if (deferredClosed) return@withLock
        deferredClosed = true
        deferredOutcome = outcome
        workspaceGrant?.close()
        workspaceGrant = null
        channel.close()
        lease.close()
        work.remove(controlID, this)
    }

    /** Caller passes the ACTUAL accepted native epoch, off Main. No guessed generation. */
    suspend fun start(acceptedEpoch: Long) = starts.withLock {
        if (epoch.get() == acceptedEpoch) return@withLock
        check(acceptedEpoch > 0 && epoch.get() == 0L && work.isEmpty())
        check(LinuxShellNative.bindEpoch(acceptedEpoch) == 0)
        epoch.set(acceptedEpoch)
        admissionClosed.set(false)
        reader = scope.launch(Dispatchers.IO) {
            while (isActive && epoch.get() == acceptedEpoch) {
                slots.acquire()
                val claim = LinuxShellNative.next(1_000)
                if (claim <= 0) { slots.release(); if (claim < 0) break; continue }
                scope.launch(Dispatchers.IO) {
                    try { handle(claim, acceptedEpoch) } finally { slots.release() }
                }
            }
        }
    }

    /** Fence NEW execution, retain the proof/poll channel for owned cleanup. */
    suspend fun stop(expectedEpoch: Long) = starts.withLock {
        if (expectedEpoch <= 0 || epoch.get() != expectedEpoch) return@withLock
        admissionClosed.set(true)
        LinuxShellNative.suspendAdmission(expectedEpoch)
        work.values.forEach { owned -> scope.launch(Dispatchers.IO) { owned.requestStop() } }
        // Target-scoped: cancels ONLY this host's own preflight requests.
        // Unrelated shell/job work on the runtime side is never touched.
        preflights.values.forEach { owned -> scope.launch(Dispatchers.IO) { owned.requestCancel() } }
    }

    suspend fun stopAndDrain(expectedEpoch: Long, budgetMillis: Long = 15_000): Boolean {
        stop(expectedEpoch)
        val drained = withTimeoutOrNull(budgetMillis) {
            while (work.isNotEmpty() || preflights.isNotEmpty()) delay(100)
            // Job/shell processors must consume real release proofs before
            // their mailbox is fenced and the original root can close.
            com.floe.android.bridge.JobsNative.drain(10_000) == 1 && LinuxShellNative.drain(10_000) == 1
        } ?: false
        if (!drained) return false
        // Best-effort owned stale payload pruning; unknown/active entries
        // are retained by the original Core run proof, never assumed done.
        runCatching { com.floe.android.bridge.LinuxWorkspaceNative.sweep(
            System.currentTimeMillis() / 1000, 24L * 60 * 60) }
        starts.withLock {
            if (expectedEpoch > 0 && epoch.compareAndSet(expectedEpoch, 0)) {
                LinuxShellNative.fenceEpoch(expectedEpoch)
                reader?.cancelAndJoin(); reader = null
                // The read-only channel dies WITH the epoch: a new generation
                // opens its own single channel on first use.
                synchronized(this@LinuxShellPump) {
                    readChannel?.close()
                    readChannel = null
                }
                // Counts only (no ids, no operations): lets the next device
                // case prove at a glance that polls did not open channels.
                runCatching { android.util.Log.i("FloeLinuxStart",
                    "PUMP_CHANNEL_ACCOUNT opened=${channelOpens.get()}") }
            }
        }
        return true
    }

    private suspend fun handle(claim: Long, acceptedEpoch: Long) {
        var observedOperation = "unknown"
        try {
            check(epoch.get() == acceptedEpoch && LinuxShellNative.isLive(claim) == 1)
            val descriptor = objectBytes(checkNotNull(LinuxShellNative.describe(claim)))
            val payload = objectBytes(checkNotNull(LinuxShellNative.payload(claim)))
            val operation = descriptor.getString("operation")
            observedOperation = when (operation) {
                "shell.start", "shell.poll", "shell.input", "shell.resize", "shell.cancel" -> operation
                else -> "other"
            }
            if (operation == "host.jobOwnership") {
                complete(claim, 0, jobOwnership(claim, payload, acceptedEpoch)); return
            }
            if (operation == "host.runOwnership") {
                // Trusted-host foreground admission for an AUTOMATIC
                // (UI-less) parent-run resume. It reuses the ORIGINAL
                // RunForegroundBinding/RunForegroundController AGENT_RUN
                // lease and the exact run identity; it starts no run, no
                // provider call and no tool, and it never acquires from
                // counts. Handled BEFORE the guest/runtime IPC gates.
                complete(claim, 0, runOwnership(claim, payload, acceptedEpoch)); return
            }
            if (operation == "host.environmentControl") {
                // C01 truthful environment lifecycle. The owner reports the
                // REAL LocalRuntimeSetupHost phase and runtime status, and a
                // stop only through Main's existing root stop/drain gate.
                // No install/start/stop is invented here.
                complete(claim, 0, C01LinuxEnvironmentOwner.handle(payload)); return
            }
            if (operation == "host.serviceCapability") {
                // Capability probe of the ACTUAL peer generation. v3 is the
                // only contract that adds the two service roles and the owned
                // readiness operation; an older helper stays exec-compatible
                // but services are honestly unavailable.
                complete(claim, 0, serviceCapability()); return
            }
            if (operation == "host.servicePortProbe") {
                complete(claim, 0, servicePortProbe(payload)); return
            }
            if (operation == "host.serviceReadiness") {
                val sessionID = payload.optString("sessionID")
                val port = payload.optInt("port", 0)
                val owner = work.values.firstOrNull { it.sessionID == sessionID }
                if (owner == null || port !in 1024..65535) {
                    complete(claim, 0, JSONObject().put("state", "starting").put("port", port)
                        .put("owned", false).put("detail", "sessionNotLive")); return
                }
                val reply = owner.exchange("service.readiness",
                    JSONObject().put("sessionID", sessionID).put("port", port))
                complete(claim, 0, reply); return
            }
            if (operation == "host.stdioStart") {
                check(!admissionClosed.get())
                // The caller's accepted epoch is part of the trusted open
                // request only. It is re-proved here and stripped before the
                // runtime payload (whose closed field set has no epoch).
                require(payload.getLong("epoch") == acceptedEpoch)
                payload.remove("epoch")
                startSession(claim, payload, acceptedEpoch, stdio = true); return
            }
            if (operation == "host.stdioPoll" || operation == "host.stdioWrite" ||
                operation == "host.stdioStdinEof" || operation == "host.stdioClose"
            ) {
                handleStdio(claim, operation, payload, acceptedEpoch); return
            }
            if (operation == "host.shellSettlement") {
                complete(claim, 0, settlement(payload, acceptedEpoch)); return
            }
            if (operation == "host.workspacePreflight") {
                // R3 first-use NON-EXECUTING preflight (Main amendment
                // r3-first-use-blocking-makeService-hook-v1). Handled BEFORE
                // the shell admission gates: it never starts a shell and no
                // command can cross this session.
                preflight(claim, payload, acceptedEpoch); return
            }
            if (operation == PREFLIGHT_OWNERSHIP_OPERATION) {
                // G05-R3 pure READ of this pump's OWN first-use ownership
                // table: how Core learns that a RETAINED claim's real IO
                // finished after an uncertain reply, a released waiter or a
                // generation fence. No IPC, no grant, no lease, no runtime
                // call, no qualification and no stop happen here.
                complete(claim, 0, preflightOwnership(payload, acceptedEpoch)); return
            }
            if (operation == TERMINAL_PREFLIGHT_OPERATION) {
                // G05-R3 RUN-LESS first use for an EXPLICIT human terminal
                // action (job-e2e7d046b63744cc): the SAME non-executing
                // producer, minted against the trusted UI operation lease
                // instead of a persisted model run row. Also handled BEFORE
                // the shell admission gates: it starts no shell and no command
                // can cross this session.
                terminalPreflight(claim, payload, acceptedEpoch); return
            }
            if (operation == "status") {
                // READ-ONLY runtime process identity, never a workload
                // admission: this needs no foreground permit, grant, lease
                // or command. It exists so the Swift owner can prove a
                // retained session belongs to a retired runtime process
                // instead of guessing a release from an error string.
                complete(claim, 0, result(readOnlyChannel().exchange("status")))
                return
            }
            if (operation == "shell.start") {
                check(!admissionClosed.get())
                startSession(claim, payload, acceptedEpoch); return
            }
            if (operation == "workspace.files.tree" || operation == "workspace.files.read") {
                // G07.3A bounded READ-ONLY live guest snapshot. Routed over the
                // OWNING session's authenticated connection (its lease permit
                // and workspace grant) so the runtime can re-prove the exact
                // session; nothing is exported, closed or written.
                val sessionID = payload.getString("sessionID")
                val owner = work.values.firstOrNull { it.sessionID == sessionID }
                checkNotNull(owner) { "live file read addresses no owned session" }
                // Files are queued RuntimeKernel execute() receipts, unlike
                // shell.poll's synchronous memory snapshot. Decode the REAL
                // completed result through the SAME request.status receipt
                // path the other controls use; the Core live-file mailbox
                // accepts only a completed ok/retry/refused result and would
                // classify a forwarded queued control receipt as malformed.
                // The wait is READ-ONLY and bounded: a timeout is a typed
                // retry and NEVER cancels or closes the addressed terminal.
                val first = owner.exchange(operation, payload)
                val response = awaitLiveFileReceipt(
                    first = first,
                    poll = { requestID ->
                        owner.exchange("request.status", JSONObject().put("requestID", requestID))
                    },
                    onWaiting = {
                        check(epoch.get() == acceptedEpoch &&
                            LinuxShellNative.isLive(claim) == 1 &&
                            !admissionClosed.get()) { "live file receipt fenced" }
                    },
                )
                complete(claim, 0, response)
                return
            }
            if (operation == "workspace.exportStatus") {
                // Deferred shared-workspace export status: answered over the
                // retained owner's authenticated connection. This never
                // triggers an export; the last live session already owns it.
                val key = payload.getString("workspaceKey")
                val holder = work.values.firstOrNull { it.deferredWorkspaceKey == key }
                checkNotNull(holder) { "no deferred export owns this workspace" }
                complete(claim, 0, holder.exchange(operation, payload))
                return
            }
            if (operation == "workspace.syncInputs") {
                // N07 R1 repair: hot-publish newly staged Core inputs into the
                // LIVE runtime-UID task workspace. A NON-EXECUTING, bounded,
                // grant-bearing workspace transfer — never a shell, never a
                // second GUI, never stdin injection. The grant mints against
                // the ORIGINAL run row; the runtime re-proves the live
                // workspace and the grant identity echo before any byte
                // moves; the read-side probe stays the visibility authority.
                syncWorkspaceInputs(claim, payload, acceptedEpoch); return
            }
            require(operation in setOf("shell.poll", "shell.input", "shell.resize", "shell.cancel"))
            val sessionID = payload.getString("sessionID")
            val owner = work.values.firstOrNull { it.sessionID == sessionID }
            if (owner == null && operation == "shell.poll") {
                val terminal = synchronized(terminals) { terminals.values.firstOrNull { it.epoch == acceptedEpoch && it.sessionID == sessionID } }
                checkNotNull(terminal)
                complete(claim, 0, readTerminalPoll(payload, JSONObject(terminal.proof)))
                return
            }
            if (owner == null && operation == "shell.input" &&
                payload.keys().asSequence().toSet() == setOf("sessionID", "inputBase64") &&
                isEofInputPage(payload.getString("inputBase64"))
            ) {
                // G03-R3 fast-exit stdin contract: the trusted one-shot
                // backend ALWAYS commands exactly one trailing EMPTY
                // shell.input EOF page after the start reply, including nil
                // stdin. A fast command can settle and retire the session
                // BEFORE that page is claimed (candidate 06's ~2s lifecycle).
                // The write-end close then already belongs to the REAL
                // terminal lifecycle, so the honest answer is the SAME
                // REJECTED EOF the running engine reports — bound to the
                // recorded actual terminal — never a fabricated accepted
                // delivery, and NEVER any data written to a finished
                // session. A NON-empty input page here stays refused exactly
                // as before (checkNotNull(owner) below).
                val terminal = synchronized(terminals) { terminals.values.lastOrNull { it.epoch == acceptedEpoch && it.sessionID == sessionID } }
                checkNotNull(terminal)
                val proof = JSONObject(terminal.proof)
                val ack = JSONObject().put("sessionID", sessionID).put("acceptedBytes", 0)
                    .put("stdinEof", "rejected").put("reason", "sessionReleased")
                for (key in listOf("leaseReleased", "cancelled", "stopReason", "exitCode", "termSig", "waitErrno")) {
                    if (proof.has(key)) ack.put(key, proof.get(key))
                }
                complete(claim, 0, ack)
                return
            }
            checkNotNull(owner)
            val response = if (operation == "shell.poll") {
                // The watcher may settle this owner after the map lookup.
                // Share its settlement lock before selecting a connection.
                owner.poll(payload)
            } else if (operation == "shell.cancel") {
                val reason = if (payload.has("stopReason")) {
                    require(payload.opt("stopReason") is String)
                    requireNotNull(ShellStopReason.fromWire(payload.getString("stopReason")))
                } else ShellStopReason.USER_STOP
                owner.requestStop(reason); JSONObject().put("state", "stop_requested")
            } else {
                val first = owner.exchange(operation, payload)
                // Poll is an immediate memory snapshot; input/resize are
                // queued controls. Route by the operation, never by a
                // process state that overlaps the receipt vocabulary.
                if (requiresControlReceipt(operation)) awaitReceipt(owner, first) else first
            }
            if (operation == "shell.poll" && response.optBoolean("leaseReleased")) {
                // G07.1 terminal04: the release wait for THIS dispatch ended.
                owner.latency.mark(LinuxTerminalLatency.Phase.SETTLE)
                owner.latency.publish(
                    if (response.optBoolean("cancelled")) LinuxTerminalLatency.TERMINAL_CANCELLED
                    else LinuxTerminalLatency.TERMINAL_EXITED)
                val proof = owner.finish(terminalProof(response))
                copyWorkspaceProof(response, proof)
            }
            complete(claim, 0, response)
        } catch (failure: Exception) {
            // A well-formed runtime refusal already crossed the wire and names
            // its own bounded code (for example runtime_not_ready); reporting it
            // as the generic runtime_unavailable is what made the Full 13
            // refusals undiagnosable. Cancellation stays a typed cancelled and
            // is never a transport failure. Only real transport/local failures
            // keep the historical generic code.
            val cancelled = failure is kotlinx.coroutines.CancellationException
            val code = controlFailureCode(failure)
            // Closed operation, exception class and bounded code only; never
            // payloads, commands, paths, IDs or exception messages.
            runCatching { android.util.Log.i("FloeLinuxStart",
                "PUMP_CONTROL_REFUSED op=$observedOperation type=${failure.javaClass.simpleName.take(80)} code=$code") }
            complete(claim, 1, JSONObject().put("code", code))
            if (cancelled) throw failure
        }
    }

    /**
     * One page for an ALREADY-SETTLED session over the pump's ONE retained
     * read-only channel (never a fresh bind per poll).
     *
     * The runtime keeps released output readable only while its bounded
     * in-memory read index still holds the session. Once it answers with the
     * typed "not held" refusal, that answer is remembered on THIS terminal
     * receipt and every later poll is served from the recorded REAL terminal
     * (no IPC, no bind, no death-link). The recorded proof is produced only by
     * an actual `leaseReleased` terminal (see [terminalProof]/[finish]); this
     * is not a fabricated release and it never re-sends a command.
     */
    private suspend fun readTerminalPoll(payload: JSONObject, proof: JSONObject): JSONObject {
        val sessionID = payload.getString("sessionID")
        require(proof.getString("sessionID") == sessionID)
        val receipt = terminalReceipt(sessionID, proof.optLong("epoch", 0L))
        if (receipt != null && !receipt.runtimeServesSession) {
            return recordedTerminalPage(payload, proof)
        }
        val envelope = readOnlyChannel().exchange("shell.poll", payload)
        if (!envelope.optBoolean("ok")) {
            val code = envelope.optString("code")
            if (code in FINAL_POLL_REFUSALS) {
                // The runtime proved it no longer holds this released session:
                // never ask again for the lifetime of this staged terminal.
                receipt?.runtimeServesSession = false
                return recordedTerminalPage(payload, proof)
            }
            throw AdmissionRefused(code)
        }
        val response = envelope.getJSONObject("result")
        require(response.getString("sessionID") == sessionID)
        copyWorkspaceProof(response, proof)
        return response
    }

    /** The staged terminal receipt for exactly this session/epoch, if any. */
    private fun terminalReceipt(sessionID: String, epoch: Long): TerminalReceipt? = synchronized(terminals) {
        terminals.values.lastOrNull {
            it.sessionID == sessionID && (epoch <= 0 || it.epoch == epoch)
        }
    }

    /**
     * The ONE read-only channel shared by status, released-session pages and
     * capability probes for the current pump generation.
     */
    private fun readOnlyChannel(): LinuxRuntimeChannelLease = synchronized(this) {
        readChannel ?: LinuxRuntimeChannelLease("runtime-read") {
            openRuntimeChannel(null, null)
        }.also { readChannel = it }
    }

    /** The ONE place a pump-owned runtime channel is constructed. */
    private fun openRuntimeChannel(permit: IBinder?, grant: IBinder?): LinuxRuntimeChannel {
        channelOpens.incrementAndGet()
        return RuntimeIpcChannel(RuntimeConnection(context, permit, grant))
    }

    /**
     * C01 separated-stdio transport operations for ONE owned session.
     *
     * The session is addressed by the engine lease id returned by
     * `stdio.start`; ownership stays in [work] until the runtime's REAL
     * `leaseReleased` terminal, so a late write/read can never address a
     * different session. When the session is already terminal, a recorded
     * terminal receipt answers read-only with an explicit closed envelope;
     * no bytes, no fake EOF and no replay are fabricated.
     */
    private suspend fun handleStdio(claim: Long, operation: String, payload: JSONObject,
                                    acceptedEpoch: Long) {
        val sessionID = payload.optString("sessionID")
        require(sessionID.isNotEmpty()) { "stdio session address missing" }
        val owner = work.values.firstOrNull { it.sessionID == sessionID }
        if (owner == null) {
            val terminal = synchronized(terminals) {
                terminals.values.lastOrNull {
                    it.epoch == acceptedEpoch && it.sessionID == sessionID
                }
            }
            checkNotNull(terminal) { "unknown stdio session" }
            val proof = JSONObject(terminal.proof)
            val reply = JSONObject().put("sessionID", sessionID).put("state", "released")
                .put("leaseReleased", true)
            for (key in listOf("cancelled", "stopReason", "exitCode", "termSig", "waitErrno",
                               "workspaceStatus", "workspaceKey", "workspaceOwner",
                               "workspaceRecoveryRef", "workspaceRecovery")) {
                if (proof.has(key)) reply.put(key, proof.get(key))
            }
            when (operation) {
                "host.stdioPoll" -> reply
                    .put("stdoutBase64", "").put("stdoutCursor", 0L).put("stdoutGapBytes", 0L)
                    .put("stdoutMore", false).put("stdoutDroppedBytes", 0L).put("stdoutEof", true)
                    .put("stderrBase64", "").put("stderrCursor", 0L).put("stderrGapBytes", 0L)
                    .put("stderrMore", false).put("stderrDroppedBytes", 0L).put("stderrEof", true)
                "host.stdioWrite" -> reply.put("acceptedBytes", 0).put("partial", false)
                    .put("errno", 9 /* EBADF: the owned pipe is gone */)
                "host.stdioStdinEof" -> reply.put("acceptedBytes", 0)
                    .put("stdinEof", "rejected").put("reason", "sessionReleased")
                else -> reply // close: nothing left to stop
            }
            complete(claim, 0, reply)
            return
        }
        when (operation) {
            "host.stdioPoll" -> {
                val response = owner.exchange("stdio.poll", payload)
                if (response.optBoolean("leaseReleased")) {
                    owner.latency.mark(LinuxTerminalLatency.Phase.SETTLE)
                    owner.latency.publish(
                        if (response.optBoolean("cancelled")) LinuxTerminalLatency.TERMINAL_CANCELLED
                        else LinuxTerminalLatency.TERMINAL_EXITED)
                    val proof = owner.finish(terminalProof(response))
                    copyWorkspaceProof(response, proof)
                    // The engine's real terminal page is authoritative; keep
                    // the terminal EOF facts the channel uses to distinguish
                    // EOF from a timeout.
                    response.put("stdoutEof", true).put("stderrEof", true)
                }
                complete(claim, 0, response)
            }
            "host.stdioWrite" -> {
                val first = owner.exchange("stdio.write", payload)
                complete(claim, 0, awaitReceipt(owner, first))
            }
            "host.stdioStdinEof" -> {
                val first = owner.exchange("stdio.stdinEof", payload)
                complete(claim, 0, awaitReceipt(owner, first))
            }
            "host.stdioClose" -> {
                // A stop is a REQUEST: the owner keeps its lease/foreground
                // until the runtime proves the real release.
                owner.requestStop()
                complete(claim, 0, JSONObject().put("state", "stop_requested"))
            }
            else -> error("Invalid stdio operation")
        }
    }

    /** C01 capability probe: exact live peer contract, never a cached host flag. */
    private suspend fun serviceCapability(): JSONObject {
        val current = epoch.get()
        if (current <= 0) return JSONObject().put("contractVersion", "")
            .put("serviceRoleAvailable", false).put("detail", "engineUnbound")
        return try {
            val status = result(readOnlyChannel().exchange("status"))
            val contract = status.optString("workloadContractVersion")
            val available = C01ManagedServiceOwner.contractSupportsServices(contract)
            val stdio = status.optString("stdioContractVersion")
            val stdioAvailable = C01ManagedServiceOwner.contractSupportsStdio(stdio)
            JSONObject()
                .put("contractVersion", contract.take(64))
                .put("serviceRoleAvailable", available)
                .put("stdioContractVersion", stdio.take(64))
                .put("stdioRoleAvailable", stdioAvailable)
                .put("detail", when {
                    available && stdioAvailable -> "v3 service roles and separated stdio advertised"
                    available -> "v3 service roles advertised; separated stdio unavailable"
                    else -> "service roles unavailable in this component"
                })
        } catch (_: Exception) {
            JSONObject().put("contractVersion", "")
                .put("serviceRoleAvailable", false).put("detail", "capabilityUnreachable")
        }
    }

    /**
     * Pre-start loopback probe. It does not prove ownership (the post-start
     * `service.readiness` does); it only refuses a port that already answers
     * or cannot be bound. Fail-closed on any exception.
     */
    private fun servicePortProbe(payload: JSONObject): JSONObject {
        val port = payload.optInt("port", 0)
        if (port !in 1024..65535) return JSONObject().put("inUse", true).put("detail", "invalidPort")
        val (inUse, detail) = C01ManagedServiceOwner.probeLoopback(port)
        return JSONObject().put("inUse", inUse).put("detail", detail)
    }

    /**
     * N07 R1 repair — the trusted-host half of the hot resource publish.
     * One bounded, NON-EXECUTING workspace transfer per claim: foreground
     * ownership is registered BEFORE any IPC, the per-run grant mints from
     * the accepted Root + the ORIGINAL run/conversation/workspace rows (a
     * terminal/unknown run mints NOTHING — an honest refusal, never a
     * synthetic session), the runtime re-proves the live workspace and the
     * grant identity echo, and the transfer rides the EXISTING participant
     * new-inputs import. The answer is the runtime's own bounded receipt;
     * an await expiry or transport loss is honestly `unconfirmed` (the
     * read-side probe re-answers visibility), never a fabricated state.
     *
     * N07 R2 repair — the honest `unconfirmed` carries a bounded, same-request
     * `phase` token naming the boundary that produced it (acquire/grant/
     * identity/connect/exchange/receipt). The token is typed only, rides the
     * SAME claim's outcome object (one request, one epoch), and is ABSENT from
     * every definitive outcome (ok/refused/cancelled keep their exact frozen
     * shape). It never widens privileges, invents a result or relaxes the
     * probe's visibility authority; it only lets one fresh device case
     * discriminate the failing boundary instead of collapsing everything into
     * a generic `transport`.
     */
    private suspend fun syncWorkspaceInputs(claim: Long, payload: JSONObject, acceptedEpoch: Long) {
        fun refused(code: String): JSONObject =
            JSONObject().put("state", "refused").put("code", code.take(48))
        val request = syncInputsRequest(payload, acceptedEpoch)
        if (request == null) {
            complete(claim, 0, refused("requestInvalid")); return
        }
        if (admissionClosed.get() || LinuxShellNative.shouldStop(claim) != 0) {
            complete(claim, 0, refused("cancelled")); return
        }
        val syncID = UUID.randomUUID().toString()
        val stopSync = AtomicBoolean()
        val settled = AtomicBoolean()
        var lease: ForegroundLease? = null
        var grant: CoreWorkspaceGrant? = null
        var client: LinuxRuntimeChannel? = null
        // The boundary currently being crossed; threaded into the honest
        // `unconfirmed` answer so the caller can discriminate acquire/grant/
        // identity/connect/exchange/receipt. Typed lowercase token only.
        var phase = "acquire"
        try {
            val acquired = foreground.acquireOperation(syncID, OperationKind.LOCAL_EXECUTION,
                RunStopHandler { stopSync.set(true) })
            lease = acquired
            phase = "grant"
            val minted = CoreWorkspaceGrant.create(context, acceptedEpoch, request.second,
                trustedCallID = null, trustedOperationID = null,
                isOwned = WorkspaceOwnershipProbe {
                    // Cleanup/writeback remains owned during a stop request;
                    // the probe dies with THIS transient operation's exact
                    // settlement, the accepted epoch or the lease.
                    epoch.get() == acceptedEpoch && !settled.get() && !acquired.isClosed
                }, authority = CoreWorkspaceNativeAuthority())
                ?: run {
                    complete(claim, 0, refused("workspaceUnresolved")); return
                }
            grant = minted
            phase = "identity"
            if (minted.projectID != request.first) {
                complete(claim, 0, refused("identityMismatch")); return
            }
            if (stopSync.get() || LinuxShellNative.shouldStop(claim) != 0) {
                complete(claim, 0, refused("cancelled")); return
            }
            phase = "connect"
            // Keep the channel referenced BEFORE connecting so the finally
            // still closes (unlinks/unbinds) it when the handshake refuses.
            val connection = openRuntimeChannel(acquired.runtimePermit, minted)
            client = connection
            connection.connect(15_000L)
            phase = "exchange"
            val first = result(connection.exchange("workspace.syncInputs", payload, syncID))
            phase = "receipt"
            // The kernel queues this control on its single executor (it can
            // wait behind an admitted start) and then runs the transfer. The
            // bounded await NEVER re-dispatches: the same request id makes a
            // retry a receipt read, and a timeout is the honest unconfirmed.
            val outcome = withTimeoutOrNull(RESOURCE_SYNC_RECEIPT_BUDGET_MILLIS) {
                awaitControlReceipt(first, poll = { id ->
                    result(connection.exchange("request.status", JSONObject().put("requestID", id)))
                }, onWaiting = {
                    if (stopSync.get() || LinuxShellNative.shouldStop(claim) != 0) throw SyncAwaitStopped()
                })
            }
            when {
                outcome == null ->
                    complete(claim, 0, JSONObject().put("state", "unconfirmed")
                        .put("code", "awaitBudgetExpired").put("phase", phase))
                stopSync.get() || LinuxShellNative.shouldStop(claim) != 0 ->
                    complete(claim, 0, refused("cancelled"))
                else -> complete(claim, 0, outcome)
            }
        } catch (_: SyncAwaitStopped) {
            complete(claim, 0, refused("cancelled"))
        } catch (_: AdmissionRefused) {
            complete(claim, 0, refused("runtimeBusy"))
        } catch (failure: Exception) {
            // Transport loss / connect failure / a failed kernel receipt:
            // the transfer may or may not have crossed the wire. Never a
            // fabricated refusal reason — the read-side probe re-answers.
            complete(claim, 0, JSONObject().put("state", "unconfirmed")
                .put("code", "transportUnavailable").put("phase", phase))
            if (failure is kotlinx.coroutines.CancellationException) throw failure
        } finally {
            // Settlement order: stop owning first (the isOwned probe dies),
            // then close the authenticated connection, then the DRAINED
            // grant close — an in-flight transfer is aborted at its next
            // frame boundary and already-created entries stay adopted.
            settled.set(true)
            runCatching { client?.close() }
            runCatching { grant?.close() }
            runCatching { lease?.close() }
        }
    }

    /** The await loop's cooperative stop: never a settlement claim. */
    private class SyncAwaitStopped : IllegalStateException("sync await stopped")

    private suspend fun startSession(claim: Long, payload: JSONObject, acceptedEpoch: Long,
                                     stdio: Boolean = false) {
        val runID = UUID.fromString(payload.getString("runID")).toString()
        val host = payload.remove("host") as? JSONObject
        val callID = host?.optString("toolCallID")?.takeIf { it.isNotEmpty() }
        require(callID == null || callID.length <= 256)
        // G04-R2 UI operation lease identity: trusted host metadata from the
        // same private `host` object (already stripped before the runtime
        // wire). A durable/parent claim and a UI operation lease are mutually
        // exclusive at the pump; a malformed shape refuses before minting,
        // exactly like the existing callID length require (outside the try).
        val operationID = host?.optString("operationID")?.takeIf { it.isNotEmpty() }
        require(operationID == null || operationID.length <= 64)
        require(callID == null || operationID == null)
        val owned = OwnedSession(UUID.randomUUID().toString(), acceptedEpoch, runID, callID, stdio)
        var possiblyAdmitted = false
        var handedToWatcher = false
        var publishedPreAdmission = false
        var refusalCode: String? = null
        try {
            // Ownership is registered BEFORE any IPC may start a process.
            RuntimeExecutionTrace.mark(Stage.PUMP_REGISTER)
            owned.latency.mark(LinuxTerminalLatency.Phase.CLAIM)
            owned.lease = foreground.acquireOperation(owned.controlID, OperationKind.LOCAL_EXECUTION,
                RunStopHandler { scope.launch(Dispatchers.IO) { owned.requestStop() } })
            owned.latency.mark(LinuxTerminalLatency.Phase.FOREGROUND)
            work[owned.controlID] = owned
            RuntimeExecutionTrace.mark(Stage.PUMP_OWNED)
            if (admissionClosed.get() || owned.stop.get() || LinuxShellNative.shouldStop(claim) != 0) error("Caller stopped before admission")
            RuntimeExecutionTrace.mark(Stage.PUMP_GRANT)
            val grant = CoreWorkspaceGrant.create(context, acceptedEpoch, payload.getString("runID"),
                trustedCallID = callID?.takeIf { it.startsWith("jobs.") },
                trustedOperationID = operationID,
                isOwned = WorkspaceOwnershipProbe {
                    // Cleanup/writeback remains owned during a stop request.
                    // Current real FGS protection separately gates process execution.
                    epoch.get() == acceptedEpoch && work[owned.controlID] === owned && !owned.lease.isClosed
                }, authority = CoreWorkspaceNativeAuthority(),
                refusalObserver = { token ->
                    android.util.Log.i("FloeLinuxStart", "WORKSPACE_REFUSAL:$token")
                }) ?: error("Owned workspace unavailable")
            owned.workspaceGrant = grant
            // Failed-start receipt binding identity, captured at mint (the
            // grant object itself is nulled by finish before the claim is
            // completed; the key must survive that close ordering).
            owned.grantSessionKey = grant.sessionKey
            check(grant.projectID == payload.getString("projectID"))
            if (epoch.get() == acceptedEpoch) {
                grant.conversationID?.let { taskID ->
                    runCatching {
                        onBackgroundWorkStarted?.invoke(acceptedEpoch,
                            UUID.fromString(taskID), UUID.fromString(grant.runID))
                    }
                }
            }
            owned.latency.mark(LinuxTerminalLatency.Phase.GRANT)
            RuntimeExecutionTrace.mark(Stage.PUMP_GRANT_READY)
            // A transport failure may follow accepted dispatch. Never replay it.
            possiblyAdmitted = true
            RuntimeExecutionTrace.mark(Stage.PUMP_DISPATCH)
            val response = owned.exchange(if (stdio) "stdio.start" else "shell.start",
                payload, owned.controlID)
            owned.latency.mark(LinuxTerminalLatency.Phase.DISPATCH)
            RuntimeExecutionTrace.mark(Stage.PUMP_REQUEST_ACCEPTED)
            val started = awaitReceipt(owned, response) {
                if (LinuxShellNative.shouldStop(claim) != 0) owned.requestStop()
            }
            owned.latency.mark(LinuxTerminalLatency.Phase.RECEIPT)
            RuntimeExecutionTrace.mark(Stage.PUMP_RECEIPT_RETURNED)
            if (stdio &&
                started.optString("stdioContractVersion") != C01ManagedServiceOwner.STDIO_CONTRACT
            ) {
                // The peer admitted a start but did not attest the exact
                // separated-stdio contract: never hand this back as a channel.
                owned.requestStop()
                handedToWatcher = true
                scope.launch(Dispatchers.IO) { watch(owned, failedStartClaim = claim) }
                return
            }
            owned.runtimeGeneration = started.optString("runtimeGeneration")
                .takeIf { it.isNotEmpty() && it.length <= 128 }
            owned.sessionID = started.getString("sessionID")
            owned.latency.mark(LinuxTerminalLatency.Phase.READY)
            RuntimeExecutionTrace.mark(Stage.PUMP_SESSION_READY)
            if (owned.stop.get() || LinuxShellNative.shouldStop(claim) != 0) {
                owned.requestStop()
                handedToWatcher = true
                scope.launch(Dispatchers.IO) { watch(owned, failedStartClaim = claim) }
                return // keep the claimed receipt until real release
            }
            complete(claim, 0, started)
            handedToWatcher = true
            scope.launch(Dispatchers.IO) { watch(owned) }
        } catch (failure: Exception) {
            RuntimeExecutionTrace.mark(if (failure is AdmissionRefused) Stage.PUMP_ADMISSION_REFUSED else Stage.PUMP_START_EXCEPTION)
            // A refusal after dispatch is ambiguous, including a named typed
            // refusal: IDs can be reused and existing receipts can be evicted.
            // Only a failure before dispatch can prove this claim not started.
            val admission = failure as? AdmissionRefused
            refusalCode = admission?.code?.takeIf { it in ADMISSION_REFUSAL_CODES } ?: "runtime_not_started"
            if (admission != null && !admissionFailureIsPreAdmission(admission)) {
                possiblyAdmitted = true
            }
            // Diagnostic only: a start that provably crossed no wire to a live
            // workload ends here with the phases it actually reached. A
            // possibly-admitted start keeps ownership and is published by its
            // real terminal observer instead (never a fabricated terminal).
            if (!possiblyAdmitted) {
                owned.latency.publish(LinuxTerminalLatency.TERMINAL_FAILED)
                // Publish the POSITIVE not-started proof BEFORE completing the
                // claim, so a host settlement query can never race it.
                if (work.containsKey(owned.controlID)) {
                    owned.finishNotStarted(refusalCode)
                } else {
                    owned.publishUnstartedProof(refusalCode)
                }
                publishedPreAdmission = true
                complete(claim, 1, JSONObject().put("code", refusalCode ?: "runtime_not_started"))
            }
        } finally {
            if (!handedToWatcher && !publishedPreAdmission) {
                if (possiblyAdmitted) {
                    owned.stop.set(true)
                    scope.launch(Dispatchers.IO) { watch(owned, failedStartClaim = claim) }
                } else if (work.containsKey(owned.controlID)) {
                    // Defensive: a pre-admission failure outside the catch path
                    // still gets the same positive proof, never quiescence.
                    owned.finishNotStarted(refusalCode)
                } else {
                    owned.publishUnstartedProof(refusalCode)
                }
            }
        }
    }

    /**
     * Retire LOCAL ownership for one session ONLY when the runtime reports a
     * different measured process boot token than the one that admitted it.
     * A new component process already ran the original recover/census before
     * admitting anything, so the old lease cannot be addressed anymore. This
     * still does NOT invent a terminal, exit or saved workspace: the recorded
     * proof is `workspaceStatus=unknown`, and the pending failed-start claim
     * (if any) is completed as interrupted, never as success.
     */
    private suspend fun finishIfRuntimeGenerationRetired(
        owned: OwnedSession,
        failedStartClaim: Long?,
        status: JSONObject? = null,
    ): Boolean {
        if (owned.runtimeGeneration == null) return false
        val observed = status ?: try {
            // The bare status operation intentionally returns before a
            // successor's LinuxRuntimeOperations exists. Use the EXISTING
            // authorized metadata/recovery path first: its receipt is
            // produced only after the original init (including
            // recoverBeforeAdmission whole-UID census) completed.
            awaitReceipt(owned, owned.exchange("install.status"))
            owned.exchange("status")
        } catch (_: Exception) {
            return false
        }
        // The awaited receipt may have let another observer finish this exact
        // session. Never close a second time; ending the watcher is enough.
        if (owned.hasSettledProof() || work[owned.controlID] !== owned) return true
        val admitted = owned.runtimeGeneration ?: return false
        val current = observed.optString("runtimeBootToken").takeIf { it.isNotEmpty() }
        if (!canRetireByGeneration(admitted, current,
                observed.optBoolean("runtimeRecoveryProven", false))) return false
        val proof = JSONObject().put("state", "released")
            .put("workspaceStatus", "unknown")
            .put("generationRetired", true)
        owned.sessionID?.let { proof.put("sessionID", it) }
        owned.finish(proof)
        RuntimeExecutionTrace.mark(Stage.PUMP_FINISHED)
        failedStartClaim?.let {
            complete(it, 1, failedStartProof(owned, "runtime_start_interrupted"))
        }
        return true
    }

    private suspend fun watch(owned: OwnedSession, failedStartClaim: Long? = null) {
        // This service-owned reconciliation outlives views and native waiters.
        withContext(NonCancellable) {
            RuntimeExecutionTrace.mark(Stage.PUMP_WATCH_ENTER)
            val emittedStages = mutableSetOf<Stage>()
            var consecutiveFailures = 0
            var iteration = 0L
            while (true) {
                var failed = false
                try {
                    if (owned.stop.get()) owned.requestStop()
                    if (owned.sessionID == null) {
                        val receipt = owned.exchange("request.status", JSONObject().put("requestID", owned.controlID))
                        // The SAME control request's real failed terminal is
                        // the only origin for the bounded evidence (a generic
                        // quiescence, an unknown record or another request
                        // never qualifies — see sanitizeFailedStartReceipt).
                        owned.recordStartFailure(receipt)
                        val stage = when (receipt.optString("state")) {
                            "completed" -> Stage.PUMP_WATCH_COMPLETED
                            "failed" -> Stage.PUMP_WATCH_FAILED
                            "queued", "running" -> Stage.PUMP_WATCH_WAITING
                            else -> Stage.PUMP_WATCH_UNKNOWN
                        }
                        if (emittedStages.add(stage)) RuntimeExecutionTrace.mark(stage)
                        val failedReceiptState = if (failedStartClaim != null)
                            releasedFailedStartSettlement(receipt.toString(), owned.controlID) else null
                        if (failedStartClaim != null && failedReceiptState != null) {
                            // This exact failed request has released its owned
                            // resources. That does not prove it never ran or
                            // had side effects; record drained/quiescent rather
                            // than the stronger not-started assertion.
                            owned.latency.mark(LinuxTerminalLatency.Phase.SETTLE)
                            owned.latency.publish(LinuxTerminalLatency.TERMINAL_FAILED)
                            owned.finish(JSONObject().put("state", failedReceiptState))
                            complete(failedStartClaim, 1, failedStartProof(owned, "runtime_start_failed"))
                            RuntimeExecutionTrace.mark(Stage.PUMP_FINISHED)
                            return@withContext
                        }
                        if (receipt.optString("state") == "completed") {
                            val completed = receipt.getJSONObject("result")
                            owned.runtimeGeneration = completed.optString("runtimeGeneration")
                                .takeIf { it.isNotEmpty() && it.length <= 128 }
                            owned.sessionID = completed.getString("sessionID")
                        }
                    }
                    val session = owned.sessionID
                    if (session != null) {
                        val page = if (owned.stdio) {
                            owned.exchange("stdio.poll", JSONObject().put("sessionID", session)
                                .put("stdoutCursor", 0).put("stderrCursor", 0).put("maxBytes", 1))
                        } else {
                            owned.exchange("shell.poll", JSONObject().put("sessionID", session)
                                .put("cursor", 0).put("maxBytes", 1))
                        }
                        if (page.getBoolean("leaseReleased")) {
                            owned.latency.mark(LinuxTerminalLatency.Phase.SETTLE)
                            owned.latency.publish(
                                if (page.optBoolean("cancelled")) LinuxTerminalLatency.TERMINAL_CANCELLED
                                else LinuxTerminalLatency.TERMINAL_EXITED)
                            owned.finish(terminalProof(page))
                            RuntimeExecutionTrace.mark(Stage.PUMP_FINISHED)
                            failedStartClaim?.let { complete(it, 1, failedStartProof(owned, "runtime_start_stopped")) }
                            return@withContext
                        }
                    }
                    // A new component process has no old receipt. Initializing
                    // its metadata performs runtime-UID quiescence recovery;
                    // status alone (before recovery) is never proof. This
                    // generation probe is bounded (not 2 IPC every second for
                    // the whole session) and a real poll failure probes at
                    // once, so retirement detection is not delayed.
                    iteration += 1
                    if (iteration % WATCH_GENERATION_PROBE_EVERY == 0L) {
                        awaitReceipt(owned, owned.exchange("install.status"))
                        val status = owned.exchange("status")
                        if (finishIfRuntimeGenerationRetired(owned, failedStartClaim, status)) {
                            return@withContext
                        }
                        if (!status.getBoolean("active")) {
                            owned.finish(JSONObject().put("state", "quiescent"))
                            RuntimeExecutionTrace.mark(Stage.PUMP_FINISHED)
                            failedStartClaim?.let { complete(it, 1, failedStartProof(owned, "runtime_start_interrupted")) }
                            return@withContext
                        }
                    }
                } catch (failure: Exception) {
                    failed = true
                    if (emittedStages.add(Stage.PUMP_WATCH_EXCEPTION)) RuntimeExecutionTrace.mark(Stage.PUMP_WATCH_EXCEPTION)
                    // A failing poll for an owned session is exactly the
                    // symptom of a replaced runtime process (the new process
                    // has no such session). Ask the READ-ONLY status once and
                    // retire the local ownership only on two real, differing
                    // measured boot tokens. Any other failure keeps the
                    // original retention (never replay, never timer release).
                    try {
                        val status = if (failure is AdmissionRefused &&
                            owned.pollRefusalLatched() && !owned.hasSettledProof()
                        ) runCatching { owned.exchange("status") }.getOrNull() else null
                        if (status != null) {
                            // The runtime no longer holds this session at all
                            // (typed latch) and reports no owned work: the
                            // existing honest non-terminal settlement, which
                            // keeps workspaceStatus=unknown and never replays.
                            if (finishIfRuntimeGenerationRetired(owned, failedStartClaim, status)) {
                                return@withContext
                            }
                            if (!status.getBoolean("active")) {
                                owned.finish(JSONObject().put("state", "quiescent"))
                                RuntimeExecutionTrace.mark(Stage.PUMP_FINISHED)
                                failedStartClaim?.let { complete(it, 1, failedStartProof(owned, "runtime_start_interrupted")) }
                                return@withContext
                            }
                        } else if (finishIfRuntimeGenerationRetired(owned, failedStartClaim)) {
                            return@withContext
                        }
                    } catch (_: Exception) {
                        // A failed local close/native drain is not a release:
                        // keep the exact session and retry on the next loop.
                    }
                }
                if (failed) {
                    consecutiveFailures += 1
                    delay(watchBackoffMillis(consecutiveFailures))
                } else {
                    consecutiveFailures = 0
                    delay(WATCH_POLL_INTERVAL_MILLIS)
                }
            }
        }
    }

    // MARK: - R3 first-use NON-EXECUTING workspace preflight
    // (Main amendment r3-first-use-blocking-makeService-hook-v1; the frozen
    // Core sequence 1-9 with the real grant/lease/index evidence.)

    private class PreflightUncertain(val reason: String) : IllegalStateException(reason)

    private inner class OwnedPreflight(
        val controlID: String, val nativeEpoch: Long, val runID: String,
        val conversationID: String, val environmentID: String?,
        /** G05-R3 run-less lane ONLY: the trusted UI operation-lease identity
         *  this preflight was minted against. Null for the model-run lane, so a
         *  terminal ownership query can never match a run entry. It is the
         *  exact-owner key of the pure ownership read. */
        val operationID: String? = null,
    ) {
        lateinit var lease: ForegroundLease
        /** ONE authenticated channel for this preflight round trip, reused for
         *  the dispatch and every receipt poll and closed exactly once by
         *  settle(). A routine refusal never drops it. */
        val channel = LinuxRuntimeChannelLease("preflight-$controlID") {
            openRuntimeChannel(lease.runtimePermit, workspaceGrant)
        }
        var workspaceGrant: CoreWorkspaceGrant? = null
        val stop = AtomicBoolean()
        /** True once a request may have crossed the wire. Uncertain claims
         *  are retired ONLY by an authenticated same-request terminal or a
         *  proven peer-generation retirement — never by a time budget. */
        val dispatchedRemote = AtomicBoolean()
        private val grantClosed = AtomicBoolean()
        val reconcileStarted = AtomicBoolean()
        /** The runtime PROCESS generation this claim was actually dispatched
         *  to (measured anchored identity). Reconciliation compares against
         *  it; it never trusts an unmeasured string. */
        @Volatile var dispatchedPeerToken: String? = null

        suspend fun exchange(operation: String, payload: JSONObject, requestID: String = controlID): JSONObject =
            result(channel.exchange(operation, payload, requestID))

        /** Target-scoped cancel for THIS preflight request only (the original
         *  control UUID travels as the wire request id). It never stops an
         *  unrelated shell/job workload A. A cancel REQUEST is never treated
         *  as settlement: the owned reconciliation still has to observe the
         *  same request's real terminal (or proven retirement) before any
         *  ownership release. */
        suspend fun requestCancel() {
            stop.set(true)
            try { exchange("workspace.preflight.cancel", JSONObject().put("requestID", controlID)) }
            catch (_: Exception) { /* receipt/watch retains ownership */ }
        }

        /** Close proof channels in Main's order: authenticated connection,
         *  then the drained Core-side grant close, then the foreground lease.
         *  Only a FAILED drained GRANT close RETAINS ownership (returns false;
         *  the grant and map entry stay exactly as claimed) so a swallowed
         *  close can never be followed by an ingest. Callers retry through
         *  the owned reconciliation. Idempotent: already-closed channels are
         *  not re-run.
         *
         *  ACTUAL ForegroundLease contract (Main API review, core/runlifecycle
         *  ForegroundLease.kt): close() returns whether THIS close removed the
         *  registration from the refcounted owned set (last lease) — NOT a
         *  per-holder success flag; false is also normal for an already-closed
         *  lease, another holder or a newer same-id registration, and the
         *  service stops itself when the set empties. A stale object can never
         *  touch a newer registration (the registry generation check owns
         *  that). So this lease's discharge is proven by its own idempotent
         *  CAS `isClosed`, NEVER by the refcount boolean: close this lease
         *  exactly once and never retain the claimed map entry on a false
         *  return that already discharged our contribution. */
        suspend fun settle(): Boolean {
            channel.close()
            val grant = workspaceGrant
            if (grant != null && !grantClosed.get()) {
                if (!runCatching { grant.close() }.isSuccess) return false
                grantClosed.set(true)
                workspaceGrant = null
            }
            if (::lease.isInitialized && !lease.isClosed) lease.close()
            preflights.remove(controlID, this)
            return true
        }
    }

    /**
     * Owned, cancellable reconciliation for a CLAIMED preflight round trip
     * whose settlement is still uncertain (unknown receipt, transport loss,
     * caller cancellation). Reuses the pump's existing OwnedSession `watch`
     * ownership pattern: a service-owned job that outlives the caller and
     * the mailbox claim, makes bounded individual polls, and releases
     * ownership ONLY on an authenticated SAME-request terminal or a PROVEN
     * peer/process retirement. It never ingests, activates, re-qualifies
     * (the claim was already answered honestly unavailable/cancelled or is
     * lost), and never fabricates a terminal from a budget. A failed channel
     * close is retried on the next bounded poll; until then the ORIGINAL
     * grant + foreground lease + mailbox claim stay retained.
     */
    private fun reconcilePreflightOwnership(owned: OwnedPreflight) {
        if (!owned.reconcileStarted.compareAndSet(false, true)) return
        scope.launch(Dispatchers.IO) {
            var quiet = 0
            while (preflights[owned.controlID] === owned) {
                if (!owned.dispatchedRemote.get()) {
                    // Nothing crossed the wire: only the LOCAL channel close
                    // remains; a failed close keeps the entry claimed.
                    owned.settle()
                } else {
                    var state: String? = null
                    var identity: String? = null
                    try {
                        state = owned.exchange("request.status", JSONObject().put("requestID", owned.controlID)).optString("state")
                        if (state == "unknown" && owned.dispatchedPeerToken != null) {
                            // Kernel receipts are in-memory per process: a
                            // SUCCESSFUL exchange answering "unknown" for a
                            // token we stamped is itself a new-generation
                            // signal. Compare the measured identity — only a
                            // DIFFERENT generation proves the original peer/
                            // process retired (and its successor ran the
                            // ORIGINAL recover()/census at service init).
                            identity = runCatching {
                                LinuxRuntimeReadinessController.processIdentity(
                                    owned.exchange("status", JSONObject()))
                            }.getOrNull()
                        }
                    } catch (_: Exception) {
                        // Transport loss alone proves nothing; only a
                        // DIFFERENT measured generation on a fresh
                        // authenticated connection proves the original peer
                        // is retired (and its successor ran the ORIGINAL
                        // recover()/census at init).
                        runCatching {
                            identity = LinuxRuntimeReadinessController.processIdentity(
                                owned.exchange("status", JSONObject()))
                        }
                    }
                    if (isPreflightTerminalReceipt(state) || isPeerRetirementProven(owned.dispatchedPeerToken, identity)) {
                        if (isPeerRetirementProven(owned.dispatchedPeerToken, identity))
                            runCatching { readiness?.invalidateForEpoch(owned.nativeEpoch, "preflight_peer_retired") }
                        owned.settle() // false: channels retained; retried next bounded poll
                    } else if (owned.stop.get()) {
                        runCatching { owned.requestCancel() } // ONLY the matching control cancel
                    }
                    if (state == null || state == "unknown") quiet += 1 else quiet = 0
                }
                delay(reconcileBackoffMillis(quiet))
            }
        }
    }

    /** The two first-use preflight identities (G05-R3). [Run] is the ORIGINAL
     *  model-run lane: a persisted run row mints the grant and the reply
     *  echoes `runID`. [TerminalOperation] is the RUN-LESS lane for one
     *  EXPLICIT human terminal action: the grant mints against the trusted UI
     *  operation lease the Swift host registered in-process, and the reply
     *  echoes `operationID` + `uiRunID` and NEVER a `runID` key, so a
     *  native-issued UI identity can not be mistaken for a model run. */
    internal sealed class PreflightIdentity {
        abstract val conversationID: String
        data class Run(val runID: String, override val conversationID: String) : PreflightIdentity()
        data class TerminalOperation(
            val operationID: String, val uiRunID: String,
            override val conversationID: String,
        ) : PreflightIdentity()

        /** The identity the runtime-side NON-EXECUTING preflight is dispatched
         *  with. The runtime validates UUID grammar only (it holds no run
         *  store and no authority of its own): ownership is decided by the
         *  grant, exactly as for `shell.start`. */
        val dispatchRunID: String get() = when (this) {
            is Run -> runID
            is TerminalOperation -> uiRunID
        }

        /** The closed per-lane identity echo of a reply. */
        fun echo(into: JSONObject): JSONObject = when (this) {
            is Run -> into.put("runID", runID).put("conversationID", conversationID)
            is TerminalOperation -> into.put("operationID", operationID)
                .put("uiRunID", uiRunID).put("conversationID", conversationID)
        }
    }

    /** One validated run-less terminal preflight request (pure value). */
    internal data class TerminalPreflightRequest(
        val operationID: String, val uiRunID: String, val conversationID: String)

    /** One validated ownership read: the exact entry identity plus the ENTRY's
     *  epoch (which may be an older, fenced generation). */
    internal data class PreflightOwnershipQuery(
        val operationID: String, val uiRunID: String, val conversationID: String,
        val queryEpoch: Long)

    /** The ONE preflight reply builder both first-use lanes share: status, the
     *  pump's OWN accepted epoch (untrusted request strings are never
     *  reflected back) and the exact identity echo. Every non-ready answer
     *  also rides the EXISTING bounded diagnostic recording (Main steers
     *  2026-10-23): the typed stage token enters the readiness controller's
     *  closed refusal vocabulary so a real device failure is observable
     *  without logs, tagged with THIS pump's captured accepted epoch so a late
     *  callback from an old Root can never surface under a newer generation.
     *  Recording qualifies nothing. */
    private fun preflightReply(
        controller: LinuxRuntimeReadinessController?, acceptedEpoch: Long,
        identity: PreflightIdentity, status: String, reason: String?,
        ownershipReleased: Boolean? = null,
    ): JSONObject =
        JSONObject().put("status", status).put("rootEpoch", acceptedEpoch)
            .also { identity.echo(it) }
            .also {
                if (status != "ready") {
                    it.put("reason", (reason ?: status).take(32))
                    controller?.recordPreflightStage(acceptedEpoch, reason ?: status)
                }
                // G05-R3: ONLY the run-less lane asserts its own physical
                // settlement, because only that lane's caller holds a Core-side
                // operation lease across the claim. Fail closed — an
                // unasserted fact publishes `false`, so Core retains. The
                // model-run lane's reply key set stays byte-identical.
                if (identity is PreflightIdentity.TerminalOperation) {
                    it.put("ownershipReleased", ownershipReleased == true)
                }
            }

    private suspend fun preflight(claim: Long, request: JSONObject, acceptedEpoch: Long) {
        val runID = request.optString("runID")
        val conversationID = request.optString("conversationID")
        val environmentID = request.optString("environmentID").takeIf { it.isNotEmpty() }
        val allowedKeys = setOf("runID", "conversationID", "rootEpoch") +
            if (environmentID != null) setOf("environmentID") else emptySet()
        val controller = readiness
        // Exact canonical identities, closed request shape, epoch match.
        // Anything else is a typed unavailable — a malformed request can
        // never be retried into qualification. The refusal echoes ONLY the
        // pump's own accepted epoch (untrusted request strings are never
        // reflected back).
        if (acceptedEpoch <= 0 || controller == null ||
            request.keys().asSequence().toSet() != allowedKeys ||
            request.optLong("rootEpoch") != acceptedEpoch ||
            !isCanonicalUUID(runID) || !isCanonicalUUID(conversationID) ||
            (environmentID != null && !ENVIRONMENT_ID.matches(environmentID))
        ) {
            readiness?.recordPreflightStage(acceptedEpoch, "request_invalid")
            complete(claim, 0, JSONObject().put("status", "unavailable")
                .put("rootEpoch", acceptedEpoch).put("reason", "request_invalid")); return
        }
        val identity = PreflightIdentity.Run(runID, conversationID)
        if (admissionClosed.get() || LinuxShellNative.shouldStop(claim) != 0) {
            complete(claim, 0, preflightReply(controller, acceptedEpoch, identity,
                "cancelled", "run_or_epoch_stopped")); return
        }
        if (controller.boundEpoch != acceptedEpoch || !controller.prerequisitesLive(acceptedEpoch)) {
            // Fast typed skip for an unconfigured/unproven peer: the Core
            // hook continues with ordinary non-Linux tools; no failed user
            // call and no bootstrap attempt.
            complete(claim, 0, preflightReply(controller, acceptedEpoch, identity,
                "unavailable", "prerequisites_unverified")); return
        }
        preflightRoundTrip(claim, controller, acceptedEpoch, identity, environmentID) { owned, refusalObserver ->
            // The ORIGINAL grant ABI mints from the accepted Root + the
            // ORIGINAL run/conversation/workspace ownership rows. A run that
            // is not actually active/owned yields NO grant (null) — a typed
            // unavailable, never a synthetic session.
            CoreWorkspaceGrant.create(context, acceptedEpoch, runID, trustedCallID = null,
                isOwned = WorkspaceOwnershipProbe {
                    epoch.get() == acceptedEpoch && preflights[owned.controlID] === owned && !owned.lease.isClosed
                }, authority = CoreWorkspaceNativeAuthority(),
                refusalObserver = refusalObserver)
        }
    }

    /** G05-R3 RUN-LESS first use for one EXPLICIT human terminal action
     *  (job-e2e7d046b63744cc). The two receipt-backed workspace facts were
     *  previously produced only by the first ordinary MODEL run's preflight,
     *  so a fresh generation with no configured provider could never open a
     *  terminal. This lane is the SAME non-executing producer over the SAME
     *  original ownership/lifecycle: one trusted UI operation lease, the SAME
     *  foreground/work registration, the SAME runtime `workspace.preflight`
     *  control, the SAME receipt await, ingest, activation and reconciliation.
     *  It starts no shell, executes nothing, mints no run and never widens a
     *  grant; a model, provider or run is not a prerequisite. */
    private suspend fun terminalPreflight(claim: Long, request: JSONObject, acceptedEpoch: Long) {
        val controller = readiness
        val parsed = terminalPreflightRequest(request, acceptedEpoch)
        // Same closed-shape discipline as the run lane: a malformed request is
        // a typed unavailable and can never be retried into qualification.
        // Nothing was owned yet, so the physical-settlement fact is true.
        if (parsed == null || controller == null) {
            readiness?.recordPreflightStage(acceptedEpoch, "request_invalid")
            complete(claim, 0, JSONObject().put("status", "unavailable")
                .put("rootEpoch", acceptedEpoch).put("reason", "request_invalid")
                .put("ownershipReleased", true)); return
        }
        val identity = PreflightIdentity.TerminalOperation(
            parsed.operationID, parsed.uiRunID, parsed.conversationID)
        if (admissionClosed.get() || LinuxShellNative.shouldStop(claim) != 0) {
            complete(claim, 0, preflightReply(controller, acceptedEpoch, identity,
                "cancelled", "run_or_epoch_stopped", ownershipReleased = true)); return
        }
        if (controller.boundEpoch != acceptedEpoch || !controller.prerequisitesLive(acceptedEpoch)) {
            // Same fast typed skip as the run lane: an unconfigured/unproven
            // peer answers honestly and the pane keeps its real setup guidance
            // instead of pretending a terminal is one tap away.
            complete(claim, 0, preflightReply(controller, acceptedEpoch, identity,
                "unavailable", "prerequisites_unverified", ownershipReleased = true)); return
        }
        preflightRoundTrip(claim, controller, acceptedEpoch, identity, environmentID = null) { owned, refusalObserver ->
            // The grant mints against the TRUSTED UI operation lease the Swift
            // host registered in-process for THIS explicit action — the same
            // G04-R2 operation-scoped path the terminal's own `shell.start`
            // already uses. Never a durable-job claim (the two are mutually
            // exclusive and the factory fails closed if both are present) and
            // never a persisted run row: a run that does not exist mints
            // nothing here either.
            CoreWorkspaceGrant.create(context, acceptedEpoch, parsed.uiRunID,
                trustedCallID = null, trustedOperationID = parsed.operationID,
                isOwned = WorkspaceOwnershipProbe {
                    epoch.get() == acceptedEpoch && preflights[owned.controlID] === owned && !owned.lease.isClosed
                }, authority = CoreWorkspaceNativeAuthority(),
                refusalObserver = refusalObserver)
        }
    }

    /** Pure read of this pump's OWN first-use ownership table for ONE exact
     *  identity (operation lease + native-issued UI identity + conversation +
     *  the ENTRY's epoch, which need not be the live one — a fenced generation
     *  must still be observable until its real IO ends). This deliberately
     *  remains usable after stop() closes EXECUTION admission, exactly like
     *  host.shellSettlement / host.jobOwnership: it starts no command, grant,
     *  IO or qualification and cannot reopen admission.
     *
     *  Registration happens BEFORE any runtime/file IO and settle() removes
     *  the entry only after its drained grant close, connection close and
     *  foreground discharge. `owned` echoes pump-held values. `released` also
     *  carries the exact query identity, but Core accepts that absence only
     *  with the original claim's sticky host-settled fact or after an exact
     *  `owned` observation; a pre-registration empty table therefore cannot
     *  detach the receipt. Nothing here qualifies, ingests, stops, cancels,
     *  mints or touches IO. */
    private fun preflightOwnership(request: JSONObject, acceptedEpoch: Long): JSONObject {
        val parsed = preflightOwnershipRequest(request)
        if (parsed == null) {
            return JSONObject().put("status", "unavailable").put("rootEpoch", acceptedEpoch)
                .put("reason", "request_invalid")
        }
        val owned = preflights.values.firstOrNull {
            it.nativeEpoch == parsed.queryEpoch && it.operationID == parsed.operationID &&
                it.runID == parsed.uiRunID && it.conversationID == parsed.conversationID
        }
        val observed = owned?.let {
            PreflightOwnershipQuery(checkNotNull(it.operationID), it.runID,
                it.conversationID, it.nativeEpoch)
        }
        return preflightOwnershipReply(parsed, observed, acceptedEpoch)
    }

    /** The ONE owned, cancellable first-use round trip both lanes share:
     *  foreground/work ownership registered BEFORE any IPC or file IO, the
     *  lane's own grant mint, the SAME runtime control, the SAME receipt
     *  await and the SAME verify -> settle path. Admission, cancellation,
     *  retention and reconciliation are identical for both identities; only
     *  the grant scope and the reply echo differ. */
    private suspend fun preflightRoundTrip(
        claim: Long, controller: LinuxRuntimeReadinessController, acceptedEpoch: Long,
        identity: PreflightIdentity, environmentID: String?,
        mintGrant: (OwnedPreflight, (String) -> Unit) -> CoreWorkspaceGrant?,
    ) {
        // The host's OWN physical-settlement fact for this request. Fail-closed
        // false: it becomes true ONLY where a real drained settlement happened
        // (or where nothing was ever owned), and the reply builder publishes it
        // for the run-less lane only.
        var ownershipReleased = false
        fun reply(status: String, reason: String?): JSONObject =
            preflightReply(controller, acceptedEpoch, identity, status, reason, ownershipReleased)
        val owned = OwnedPreflight(UUID.randomUUID().toString(), acceptedEpoch,
            identity.dispatchRunID, identity.conversationID, environmentID,
            (identity as? PreflightIdentity.TerminalOperation)?.operationID)
        var registered = false
        var dispatched = false
        try {
            // Foreground/work ownership is registered BEFORE any IPC or file IO.
            owned.lease = foreground.acquireOperation(owned.controlID, OperationKind.LOCAL_EXECUTION,
                RunStopHandler { scope.launch(Dispatchers.IO) { owned.requestCancel() } })
            preflights[owned.controlID] = owned
            registered = true
            if (admissionClosed.get() || owned.stop.get() || LinuxShellNative.shouldStop(claim) != 0)
                error("caller_stopped")
            // Closed-token refusal discriminator (G03-R3 grant refusal
            // observation): create() reports EXACTLY ONE fixed closed token
            // naming the actual null branch (or the flat native reply
            // code) through the run-owned observer; it rides the EXISTING
            // bounded stage recording below, replacing the single collapsed
            // "workspace_unresolved" observation with the precise branch
            // evidence. The historical token stays the fallback when null
            // came back without a report. Recording qualifies nothing; the
            // admission, ownership, cancellation and drain semantics of
            // this lane are unchanged. WHICH grant scope mints is the only
            // per-lane difference and is supplied by the caller: the ordinary
            // run row, or the trusted UI operation lease for the run-less
            // terminal lane.
            var grantRefusal: String? = null
            val grant = mintGrant(owned) { token -> grantRefusal = token }
                ?: error(grantRefusal ?: "workspace_unresolved")
            owned.workspaceGrant = grant
            // Stamp the claim with the ACTUAL anchored generation it is being
            // dispatched to; reconciliation later proves retirement ONLY by
            // a different measured generation, never by an elapsed budget.
            owned.dispatchedPeerToken = controller.anchoredProcessToken(acceptedEpoch)
            val payload = JSONObject().put("projectID", grant.projectID)
                .put("runID", identity.dispatchRunID)
                .put("conversationID", identity.conversationID)
                .also { if (environmentID != null) it.put("environmentID", environmentID) }
            // Explicit pre-queue refusals (busy) are retryable with the SAME
            // control UUID; a transport loss is uncertain, and the kernel's
            // per-request dedupe makes a same-ID re-send a receipt read, not
            // a blind side-effect replay. No different-ID replay ever occurs.
            var first: JSONObject? = null
            var attempt = 0
            while (first == null && attempt < 6) {
                attempt += 1
                if (owned.stop.get() || LinuxShellNative.shouldStop(claim) != 0)
                    error("caller_stopped")
                try {
                    first = owned.exchange("workspace.preflight", payload)
                    dispatched = true; owned.dispatchedRemote.set(true)
                } catch (failure: AdmissionRefused) {
                    if (attempt >= 6) error("runtime_busy") else delay(1_000)
                } catch (failure: Exception) {
                    dispatched = true; owned.dispatchedRemote.set(true)
                    if (attempt >= 6) throw failure else delay(500)
                }
            }
            val outcome = awaitPreflightReceipt(owned, checkNotNull(first)) {
                if (LinuxShellNative.shouldStop(claim) != 0) owned.requestCancel()
            }
            settlePreflight(claim, owned, controller, outcome, acceptedEpoch, identity)
        } catch (failure: PreflightUncertain) {
            // Timeout, cancellation, transport loss and an unknown receipt
            // are NOT actual retirement of the claimed remote IO. Answer THIS
            // claim honestly ONCE (a late terminal releases ownership only
            // and never re-qualifies), then retain the ORIGINAL grant +
            // foreground + mailbox claim and hand the entry to its own
            // cancellable reconciliation until the SAME request settles on
            // the peer or peer/process retirement is actually proven.
            val code = boundedToken(failure.reason)
            // Uncertain: the claimed remote IO is NOT proven finished, so the
            // ownership fact stays false and Core keeps its lease attached.
            ownershipReleased = false
            if (LinuxShellNative.isLive(claim) == 1 && LinuxShellNative.shouldStop(claim) == 0)
                complete(claim, 0, reply(if (code in CANCEL_CODES) "cancelled" else "unavailable", code))
            if (code !in CANCEL_CODES && registered) controller.invalidateForEpoch(acceptedEpoch, "preflight_$code".take(48))
            reconcilePreflightOwnership(owned)
        } catch (failure: Exception) {
            // Uncertain or aborted round trip: KEEP ownership (grant, lease,
            // receipt) until the original request actually settles on the
            // peer; then settle channels and report honestly.
            val cancelled = failure is kotlinx.coroutines.CancellationException
            if (dispatched) {
                // Claimed remote IO may still run: never drop it on budget,
                // transport loss or caller cancellation.
                val code = if (cancelled) "caller_stopped" else boundedCode(failure)
                // Claimed remote IO may still run: never assert a release.
                ownershipReleased = false
                if (LinuxShellNative.isLive(claim) == 1 && LinuxShellNative.shouldStop(claim) == 0)
                    complete(claim, 0, reply(
                        if (cancelled || code in CANCEL_CODES) "cancelled" else "unavailable", code))
                // An explicit never-accepted busy refusal does NOT invalidate
                // facts (nothing broke); everything else fences the
                // generation until a fresh full re-ingest.
                if (code != "runtime_busy" && code !in CANCEL_CODES && registered)
                    controller.invalidateForEpoch(acceptedEpoch, "preflight_$code".take(48))
                reconcilePreflightOwnership(owned)
            } else {
                // Nothing crossed the wire: only local channel closure can
                // remain, and a FAILED close still retains ownership.
                ownershipReleased = owned.settle()
                if (!ownershipReleased) reconcilePreflightOwnership(owned)
                val code = boundedCode(failure)
                if (code != "runtime_busy" && code !in CANCEL_CODES && registered)
                    controller.invalidateForEpoch(acceptedEpoch, "preflight_$code".take(48))
                complete(claim, 0, reply(if (code in CANCEL_CODES) "cancelled" else "unavailable", code))
            }
            if (cancelled) throw failure
        }
    }

    /** Verify → ingest → activate → typed complete. Called ONLY with an
     *  authenticated SAME-request terminal receipt (never a fabricated
     *  unknown/budget outcome). Each branch either closes the owned channels
     *  for real (a failed drained close RETAINS them for the owned
     *  reconciliation) or hands them to reconciliation; only REAL evidence
     *  from the grant's captured Core-side EXPORT_FINISH receipt plus the
     *  runtime's original lease proof can produce a "ready" reply. A lost or
     *  already-answered claim NEVER re-qualifies (late success is settled for
     *  ownership release only and discarded for readiness). */
    private suspend fun settlePreflight(
        claim: Long, owned: OwnedPreflight,
        controller: LinuxRuntimeReadinessController, outcome: JSONObject,
        acceptedEpoch: Long, identity: PreflightIdentity,
    ) {
        // The host's OWN physical-settlement fact, published for the run-less
        // lane only: true ONLY after `owned.settle()` really closed the drained
        // grant, the connection and the foreground lease and dropped the entry.
        var ownershipReleased = false
        // Same bounded diagnostic recording as the dispatch lane's reply
        // builder (closed tokens only, tagged with this claim's captured
        // accepted epoch), and the same per-lane identity echo.
        fun reply(status: String, reason: String?): JSONObject =
            preflightReply(controller, acceptedEpoch, identity, status, reason, ownershipReleased)
        if (owned.stop.get() || LinuxShellNative.shouldStop(claim) != 0) {
            // The cancel was already proven settled (this call carries the
            // real same-request outcome); a failed channel close still keeps
            // the entry claimed for the owned reconciliation to retry.
            ownershipReleased = owned.settle()
            if (!ownershipReleased) reconcilePreflightOwnership(owned)
            complete(claim, 0, reply("cancelled", "preflight_cancelled")); return
        }
        if (outcome.optString("status") != "ready") {
            val reason = boundedToken(outcome.optString("reason", "preflight_aborted"))
            ownershipReleased = owned.settle()
            if (!ownershipReleased) reconcilePreflightOwnership(owned)
            // A target-scoped CANCELLATION of this own preflight is not a
            // generation failure: ordinary facts stay live and unrelated
            // conversations keep their qualification.
            if (reason !in CANCEL_CODES) controller.invalidateForEpoch(acceptedEpoch, "preflight_$reason".take(48))
            complete(claim, 0, reply(if (reason in CANCEL_CODES) "cancelled" else "unavailable", reason))
            return
        }
        val leaseProofDigest = outcome.optString("leaseProofDigest")
        val sessionToken = LinuxRuntimeReadinessController.processIdentity(outcome)
        val peerProof = runCatching { owned.channel.currentPeerProof() }.getOrNull()
        // The ONLY accepted file-sync evidence: the actual Core-owned
        // terminal EXPORT_FINISH reply captured by THIS grant (result
        // "synced", terminal marker, this session key, current epoch).
        val receiptBytes = owned.workspaceGrant?.exportReceipt()
        val sessionKey = owned.workspaceGrant?.sessionKey
        // Drained grant close precedes ingest (session_close ordering). A
        // FAILED close RETAINS ownership: never swallow it and still ingest
        // this round trip; the owned reconciliation retries the close while
        // the caller stays honestly unqualified.
        ownershipReleased = owned.settle()
        if (!ownershipReleased) {
            controller.invalidateForEpoch(acceptedEpoch, "preflight_close_retained")
            reconcilePreflightOwnership(owned)
            complete(claim, 0, reply("unavailable", "close_retained")); return
        }
        // From here the drained grant close, the connection close and the
        // foreground-lease discharge really happened, so every remaining reply
        // of this round trip (including the ingest/activation refusals) can
        // truthfully assert the release.
        val indexDigest = mappingIndexDigest(receiptBytes, sessionKey)
        if (indexDigest == null) {
            controller.invalidateForEpoch(acceptedEpoch, "preflight_mapping")
            complete(claim, 0, reply("unavailable", "mapping_unsynced")); return
        }
        if (peerProof == null || sessionToken == null ||
            !RuntimePeerProof.isHex64(leaseProofDigest)
        ) {
            controller.invalidateForEpoch(acceptedEpoch, "preflight_evidence")
            complete(claim, 0, reply("unavailable", "evidence_incomplete")); return
        }
        val ingressed = controller.ingestMappingAndLease(acceptedEpoch, indexDigest, leaseProofDigest,
            sessionToken, peerProof.peerUid, peerProof.certificateDigest, peerProof.packageVersion)
        if (ingressed.state == LinuxRuntimeReadinessController.Activation.REFUSED) {
            controller.invalidateForEpoch(acceptedEpoch, "preflight_${ingressed.code}".take(48))
            complete(claim, 0, reply("unavailable", boundedToken(ingressed.code))); return
        }
        val activated = controller.activateAndVerify(acceptedEpoch)
        if (activated.state != LinuxRuntimeReadinessController.Activation.READY) {
            controller.invalidateForEpoch(acceptedEpoch, "preflight_${activated.code}".take(48))
            complete(claim, 0, reply("unavailable", boundedToken(activated.code))); return
        }
        // All seven live facts + activation were re-read from Core's own
        // status authority above; the reply echoes ONLY the measured digests.
        complete(claim, 0, reply("ready", null)
            .put("workspaceIndexDigest", indexDigest)
            .put("leaseProofDigest", leaseProofDigest)
            .put("shellRegistered", true))
    }

    /**
     * A `completed` or `failed` receipt for THIS control UUID is an actual
     * authenticated same-request terminal and settles normally. An `unknown`
     * receipt (no kernel record) and a caller stop are NOT settlements: they
     * raise [PreflightUncertain], which keeps the ORIGINAL grant + foreground
     * + claim owned and hands them to [reconcilePreflightOwnership]. A cancel
     * REQUEST is never settlement — only the same request's later real
     * terminal (or proven retirement) releases it.
     */
    private suspend fun awaitPreflightReceipt(owned: OwnedPreflight, first: JSONObject,
                                             onWaiting: suspend () -> Unit): JSONObject {
        when (first.optString("state")) {
            "completed" -> return first.getJSONObject("result")
            "failed" -> return JSONObject().put("status", "aborted")
                .put("reason", boundedToken(first.optString("code", "preflight_failed")))
            "unknown" -> throw PreflightUncertain("dispatch_unknown")
            "queued", "running" -> Unit
            else -> return first
        }
        val id = first.getString("requestID")
        while (true) {
            if (owned.stop.get()) throw PreflightUncertain("preflight_cancelled")
            val value = owned.exchange("request.status", JSONObject().put("requestID", id))
            when (value.getString("state")) {
                "completed" -> return value.getJSONObject("result")
                "failed" -> return JSONObject().put("status", "aborted")
                    .put("reason", boundedToken(value.optString("code", "preflight_failed")))
                "unknown" -> throw PreflightUncertain("dispatch_unknown")
            }
            onWaiting(); delay(250)
        }
    }

    /** Parse the grant's captured native EXPORT_FINISH reply (companion so
     *  the decision is unit-testable with boundary fixtures). Honest ONLY
     *  for result=="synced", the same sessionKey, a terminal recovery block
     *  and a well-formed index digest. Anything else is no proof. */
    internal fun mappingIndexDigest(receiptBytes: ByteArray?, sessionKey: String?): String? {
        if (receiptBytes == null || sessionKey == null) return null
        val reply = runCatching {
            JSONObject(Charsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(receiptBytes)).toString())
        }.getOrNull() ?: return null
        if (reply.optBoolean("ok") != true || reply.optString("result") != "synced") return null
        val recovery = reply.optJSONObject("recovery") ?: return null
        if (recovery.optString("sessionKey") != sessionKey) return null
        val digest = recovery.optString("indexDigest")
        return digest.takeIf { RuntimePeerProof.isHex64(it) }
    }

    companion object {
        internal val ENVIRONMENT_ID = Regex("^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$")

        /** Core live-file reads use the SAME bounded request budget as their
         *  mailbox call (8 s). The pump's own wait is deliberately no longer:
         *  it is a READ-ONLY control receipt and a late answer is harmless,
         *  while a timeout must NEVER stop or close the addressed terminal. */
        internal const val LIVE_FILE_RECEIPT_BUDGET_MILLIS = 8_000L

        /** Resolve a live-file kernel receipt to its REAL completed result.
         *  The immediate reply for these operations is a queued/running
         *  control receipt; forwarding it to the Core live-file mailbox would
         *  be classified as a malformed reply even though the engine request
         *  is valid. On timeout the typed retry answer is returned without
         *  touching any session, lease or terminal. */
        internal suspend fun awaitLiveFileReceipt(
            first: JSONObject,
            poll: suspend (String) -> JSONObject,
            budgetMillis: Long = LIVE_FILE_RECEIPT_BUDGET_MILLIS,
            onWaiting: suspend () -> Unit = {},
        ): JSONObject = withTimeoutOrNull(budgetMillis) {
            awaitControlReceipt(first, poll, onWaiting)
        } ?: JSONObject().put("state", "retry").put("code", "awaitBudgetExpired")

        /** The ONE receipt resolver shared by shell controls and live-file
         *  reads: queued/running receipts are polled by their exact requestID
         *  until the kernel's completed result or a typed failure. */
        internal suspend fun awaitControlReceipt(
            first: JSONObject,
            poll: suspend (String) -> JSONObject,
            onWaiting: suspend () -> Unit = {},
            onFailed: (JSONObject) -> Unit = {},
        ): JSONObject {
            when (first.optString("state")) {
                "completed" -> return first.getJSONObject("result")
                "failed", "unknown" -> {
                    onFailed(first)
                    error("Runtime operation failed")
                }
                "queued", "running" -> Unit
                else -> return first // progress may contain a historical requestID
            }
            val id = first.getString("requestID")
            while (true) {
                val value = poll(id)
                when (value.getString("state")) {
                    "completed" -> return value.getJSONObject("result")
                    "failed", "unknown" -> {
                        onFailed(value)
                        error("Runtime operation did not settle successfully")
                    }
                }
                onWaiting(); delay(100)
            }
        }

        /** G05-R3 RUN-LESS first use: the trusted INTERNAL host operation an
         *  EXPLICIT human terminal action submits through the ORIGINAL
         *  `LinuxShellMailbox` when its task's workspace facts do not exist
         *  yet. Not a model route, not a new Core ABI entry, not a tool. */
        internal const val TERMINAL_PREFLIGHT_OPERATION = "host.terminalWorkspacePreflight"
        internal const val MANAGED_SERVICE_CONTRACT = "floe-multi-workload-v3"

        /** G05-R3: the pure READ of this pump's own first-use ownership table,
         *  over the SAME original mailbox. It exists because a completed claim
         *  is not physical settlement: the pump answers uncertain/cancelled/
         *  `close_retained` while its reconciliation may still own real IO, and
         *  a mailbox fence drops claimed tickets without ending owned workers. */
        internal const val PREFLIGHT_OWNERSHIP_OPERATION = "host.terminalPreflightOwnership"

        /** Its CLOSED request shape: exactly these four keys. There is
         *  deliberately NO `environmentID` (the terminal resolves its layer
         *  from the ORIGINAL persisted workspace binding, so this lane never
         *  guesses one), no command, no path and no model/provider field. */
        internal val TERMINAL_PREFLIGHT_KEYS =
            setOf("operationID", "uiRunID", "conversationID", "rootEpoch")

        /** Pure validation of one run-less terminal preflight request: the
         *  closed key set, the pump's OWN accepted epoch and three canonical
         *  UPPER-CASE Core UUIDs (the trusted UI operation lease, the
         *  native-issued UI interaction identity and the real conversation).
         *  Null is a typed `request_invalid` that can never be retried into
         *  qualification. No run row is required or consulted: this lane exists
         *  precisely because no model run happened. */
        internal fun terminalPreflightRequest(
            request: JSONObject, acceptedEpoch: Long,
        ): TerminalPreflightRequest? {
            if (acceptedEpoch <= 0) return null
            if (request.keys().asSequence().toSet() != TERMINAL_PREFLIGHT_KEYS) return null
            if (request.optLong("rootEpoch") != acceptedEpoch) return null
            val operationID = request.optString("operationID")
            val uiRunID = request.optString("uiRunID")
            val conversationID = request.optString("conversationID")
            if (!isCanonicalUUID(operationID) || !isCanonicalUUID(uiRunID) ||
                !isCanonicalUUID(conversationID)
            ) return null
            return TerminalPreflightRequest(operationID, uiRunID, conversationID)
        }

        /** Pure validation of one ownership read. The closed key set is the
         *  same four-key shape, but `rootEpoch` is the ENTRY's epoch (the
         *  identity being asked about), so it is NOT required to equal the
         *  claim's accepted epoch — that is exactly what makes a fenced
         *  generation's retained claim observable. */
        internal fun preflightOwnershipRequest(request: JSONObject): PreflightOwnershipQuery? {
            if (request.keys().asSequence().toSet() != TERMINAL_PREFLIGHT_KEYS) return null
            val queryEpoch = request.optLong("rootEpoch")
            if (queryEpoch <= 0) return null
            val operationID = request.optString("operationID")
            val uiRunID = request.optString("uiRunID")
            val conversationID = request.optString("conversationID")
            if (!isCanonicalUUID(operationID) || !isCanonicalUUID(uiRunID) ||
                !isCanonicalUUID(conversationID)
            ) return null
            return PreflightOwnershipQuery(operationID, uiRunID, conversationID, queryEpoch)
        }

        /** Pure ownership reply with exact identity correlation. This helper
         *  has NO execution-admission input by design: stop() cannot disable
         *  the proof channel that its own drain still needs. `owned` values
         *  are constructed from the pump-held entry; a released answer echoes
         *  the already validated query and is still gated by Core's sticky
         *  host-settled / prior-owned proof before it may release a receipt. */
        internal fun preflightOwnershipReply(
            query: PreflightOwnershipQuery,
            owned: PreflightOwnershipQuery?,
            acceptedEpoch: Long,
        ): JSONObject {
            val observed = owned ?: query
            return JSONObject().put("status", if (owned == null) "released" else "owned")
                .put("rootEpoch", acceptedEpoch)
                .put("queryEpoch", observed.queryEpoch)
                .put("operationID", observed.operationID)
                .put("uiRunID", observed.uiRunID)
                .put("conversationID", observed.conversationID)
        }

        /** The ONLY terminal-refusal names that prove the runtime no longer
         *  holds a released session's in-memory receipt (its `matching()` /
         *  stopping fence). A transient transport failure is NOT one. */
        internal val FINAL_POLL_REFUSALS = setOf("runtime_not_ready", "runtime_not_started")

        /** Operations whose repeated polling created the recorded leak. */
        internal val POLLED_OPERATIONS = setOf("shell.poll", "stdio.poll")

        /** Consecutive typed refusals tolerated before a session latches the
         *  refusal: a single transient answer is never treated as final. */
        internal const val POLL_REFUSAL_LATCH_AFTER = 3

        /** Refusal codes carry diagnostic detail, not proof of non-admission. */
        internal val ADMISSION_REFUSAL_CODES = setOf(
            "environment_transaction_busy",
            "environment_transaction_requires_idle",
            "environment_transaction_requires_oneshot",
            "runtime_foreground_inactive",
            "runtime_foreground_required",
            "runtime_workspace_grant_missing",
            "runtime_stopping",
            "runtime_storage_maintenance",
            "runtime_already_owns_work",
            "runtime_exclusive_lane",
            "runtime_control_busy",
            "runtime_control_queue_full",
            "invalid_request",
            "runtime_not_ready", "runtime_not_started",
        )

        /** Wire refusal codes, including typed codes from a newer helper, do
         * not bind the attempted admission to a fresh request ID. */
        internal fun admissionFailureIsPreAdmission(@Suppress("UNUSED_PARAMETER") failure: Exception): Boolean = false

        internal val REFUSAL_TOKEN = Regex("^[a-z][a-z0-9_]{0,47}$")

        /**
         * The ONE typed mapping from a pump control failure to the bounded code
         * the mailbox settles. A well-formed runtime refusal keeps ITS OWN
         * reviewed code; cancellation is `cancelled`; everything else (real
         * transport loss, local decode/state failure) keeps the historical
         * generic `runtime_unavailable`. Untrusted/odd refusal text can never
         * reach the tool surface.
         */
        internal fun controlFailureCode(failure: Exception): String = when {
            failure is kotlinx.coroutines.CancellationException -> "cancelled"
            failure is AdmissionRefused && REFUSAL_TOKEN.matches(failure.code) -> failure.code
            else -> "runtime_unavailable"
        }

        internal const val WATCH_POLL_INTERVAL_MILLIS = 1_000L
        internal const val WATCH_GENERATION_PROBE_EVERY = 15L
        internal const val WATCH_FAILURE_BACKOFF_MAX_MILLIS = 30_000L

        /** Bounded exponential backoff for the owned watch/preflight loops:
         *  a fatal or stale refusal must not become a busy loop (and must
         *  never be retried into a different side effect). */
        internal fun watchBackoffMillis(consecutiveFailures: Int): Long {
            if (consecutiveFailures <= 0) return WATCH_POLL_INTERVAL_MILLIS
            var value = WATCH_POLL_INTERVAL_MILLIS
            repeat((consecutiveFailures - 1).coerceAtMost(5)) {
                value = (value * 2).coerceAtMost(WATCH_FAILURE_BACKOFF_MAX_MILLIS)
            }
            return value.coerceAtMost(WATCH_FAILURE_BACKOFF_MAX_MILLIS)
        }

        internal fun reconcileBackoffMillis(quietIterations: Int): Long =
            if (quietIterations <= 0) WATCH_POLL_INTERVAL_MILLIS
            else watchBackoffMillis(quietIterations)

        /**
         * The page served for a released session the runtime no longer holds.
         * Every field is copied from the RECORDED terminal proof produced by a
         * real `leaseReleased` page (see [terminalProof]/[OwnedSession.finish]);
         * the page itself carries no new bytes and does not claim any. This is
         * NOT a fabricated release: it is the same real terminal re-projected
         * after the runtime's bounded read index stopped serving it, so late
         * polls never reopen a binding or re-ask forever.
         */
        internal fun recordedTerminalPage(payload: JSONObject, proof: JSONObject): JSONObject {
            require(proof.optString("state") == "released") { "No recorded terminal release" }
            require(proof.getString("sessionID") == payload.getString("sessionID"))
            val page = JSONObject()
                .put("sessionID", payload.getString("sessionID"))
                // The runtime's own released page reports its real job state
                // ("terminated"); the recorded terminal is the same real
                // terminal, so it keeps that vocabulary (the Swift decoder
                // recognizes `terminated` as terminal-quiescent) and never
                // invents a new state name.
                .put("state", "terminated")
                .put("outputBase64", "")
                .put("cursor", payload.optLong("cursor", 0L))
                .put("gapBytes", 0L).put("more", false).put("droppedBytes", 0L)
                // This is proof of exit only. The live output page is gone.
                .put("capturedOutputTruncated", true)
                .put("leaseReleased", true)
                .put("cancelled", proof.optBoolean("cancelled", false))
            for (key in listOf("stopReason", "exitCode", "termSig", "waitErrno")) {
                if (proof.has(key)) page.put(key, proof.get(key))
            }
            copyWorkspaceProof(page, proof)
            return page
        }

        internal fun copyWorkspaceProof(target: JSONObject, proof: JSONObject) {
            target.remove("workspaceStatus"); target.remove("workspaceRecoveryRef")
            target.remove("workspaceRecovery"); target.remove("workspaceKey"); target.remove("workspaceOwner")
            target.put("workspaceStatus", proof.optString("workspaceStatus", "unknown"))
            if (proof.has("workspaceKey")) target.put("workspaceKey", proof.getString("workspaceKey"))
            if (proof.has("workspaceOwner")) target.put("workspaceOwner", proof.getBoolean("workspaceOwner"))
            if (proof.has("workspaceRecoveryRef")) target.put("workspaceRecoveryRef", proof.getString("workspaceRecoveryRef"))
            // The OPTIONAL merged recovery projection rides the same terminal
            // proof channel (never a second registry); absence is preserved.
            proof.optJSONObject("workspaceRecovery")?.let { target.put("workspaceRecovery", it) }
            target.remove("environmentTransaction")
            sanitizeEnvironmentTransactionReceipt(proof.optJSONObject("environmentTransaction"))
                ?.let { target.put("environmentTransaction", it) }
        }

        internal fun requiresControlReceipt(operation: String): Boolean {
            require(operation in setOf("shell.poll", "shell.input", "shell.resize"))
            return operation != "shell.poll"
        }

        /** The canonical one-shot pipe EOF command page: EMPTY base64 stdin.
         * Only this shape may receive the terminal-bound rejected EOF ack
         * after a fast session retires; any other input page to an unknown
         * owner stays refused exactly as before. */
        internal fun isEofInputPage(inputBase64: String): Boolean = inputBase64.isEmpty()

        /** Own-request cancellations: settle + typed "cancelled"; they do NOT
         *  invalidate the generation's other facts or unrelated work. */
        internal val CANCEL_CODES = setOf("cancelled", "preflight_cancelled", "caller_stopped")

        /**
         * The ACTUAL canonical Core identity grammar: Swift `UUID.uuidString`
         * and the CoreWorkspaceGrant exact echoes are UPPER-CASE 8-4-4-4-12
         * hex. The previous `UUID.fromString(text).toString() == text` Java
         * idiom accepted ONLY lowercase and rejected every real Core run
         * containing A-F (a digit-only fixture passes both grammars and
         * therefore misses the bug; meaningful fixtures use hex letters).
         * Java-generated lowercase runtime CONTROL request IDs are a separate
         * grammar that RuntimeWire itself validates — untouched here. Core
         * run/conversation bytes are echoed back exactly as received.
         */
        internal fun isCanonicalUUID(text: String): Boolean = try {
            java.util.UUID.fromString(text).toString().uppercase() == text
        } catch (_: IllegalArgumentException) { false }

        /** N07 hot-publish receipt wait. Deliberately SHORTER than the Core
         *  mailbox's `resourceSyncBudgetMillis` (45 s): the pump always
         *  answers the claim (a typed unconfirmed on expiry) before the
         *  Core-side bounded wait can expire, so the read never classifies
         *  a still-owned pump as a transport failure. */
        internal const val RESOURCE_SYNC_RECEIPT_BUDGET_MILLIS = 40_000L

        /** The CLOSED `workspace.syncInputs` request shape: exactly
         *  `{projectID, runID}`, both UPPER-CASE canonical Core UUIDs. Null
         *  is the typed `requestInvalid` — a malformed request can never
         *  reach a grant mint or the runtime wire. */
        internal fun syncInputsRequest(
            payload: JSONObject, acceptedEpoch: Long,
        ): Pair<String, String>? {
            if (acceptedEpoch <= 0) return null
            if (payload.keys().asSequence().toSet() != setOf("projectID", "runID")) return null
            val projectID = payload.optString("projectID")
            val runID = payload.optString("runID")
            if (!isCanonicalUUID(projectID) || !isCanonicalUUID(runID)) return null
            return projectID to runID
        }

        /** Only the SAME request's real kernel terminal settles a claimed
         *  preflight. `unknown`, `queued`, `running`, missing replies and
         *  elapsed budgets are explicitly NOT retirement. */
        internal fun isPreflightTerminalReceipt(state: String?): Boolean =
            state == "completed" || state == "failed"

        /** Peer/process retirement is PROVEN only by a DIFFERENT measured
         *  runtime process generation than the one the request was actually
         *  dispatched to (the new generation performed its own ORIGINAL
         *  recover()/census sweep at init). A missing or equal identity
         *  proves nothing and must retain the claim. */
        internal fun isPeerRetirementProven(dispatchedToken: String?, currentIdentity: String?): Boolean =
            dispatchedToken != null && currentIdentity != null && currentIdentity != dispatchedToken

        // ---- OPTIONAL per-execution recovery projection (merge authority) ----
        // Bounds are diagnostic ceilings ONLY; they never widen the real
        // workspace budgets and never truncate a status/identity skeleton.
        private const val RECOVERY_MAX_JSON_BYTES = 8_192
        private const val RECOVERY_MAX_PATH_BYTES = 256
        private val RECOVERY_INDEX_DIGEST = Regex("^[0-9a-f]{64}$")
        private val RECOVERY_TOKEN = Regex("^[!-~]{1,48}$")

        /**
         * Merge the runtime page's recovery projection with THIS grant's
         * ACTUAL Core-side EXPORT_FINISH reply. Strict identity binding:
         * the page must echo the exact grant sessionKey and this run's
         * runID — a foreign or unbound projection is DROPPED, never
         * attached to another run/conversation. When no matching Core
         * terminal reply exists, the runtime's own typed view is retained
         * as-is. Missing metadata stays missing; nothing is zeroed or
         * cleared. A merged envelope over the diagnostic budget falls back
         * to the (already bounded) runtime view.
         */
        internal fun mergeWorkspaceRecovery(page: JsonObject?, coreReply: JsonObject?,
                                            sessionKey: String?, runID: String): JsonObject? {
            if (page == null || sessionKey == null) return null
            if (page.stringValue("sessionKey") != sessionKey) return null
            // The page echoes the CORE canonical (UPPER-case) run UUID while
            // this pump stores Java-normalised lower-case; compare the SAME
            // UUID identity exactly, never a case-sensitive string accident.
            val pageRun = page.stringValue("runID") ?: return null
            try { if (UUID.fromString(pageRun) != UUID.fromString(runID)) return null }
            catch (_: IllegalArgumentException) { return null }
            val merged = LinkedHashMap<String, JsonElement>(page.toMap())
            coreExportSection(coreReply, sessionKey)?.let { authoritative ->
                merged["export"] = authoritative
            }
            val candidate = JsonObject(merged)
            return if (candidate.toString().toByteArray(Charsets.UTF_8).size <= RECOVERY_MAX_JSON_BYTES)
                candidate else page
        }

        /** The Core-side authority section: built ONLY from a terminal
         *  EXPORT_FINISH reply whose recovery block names THIS session.
         *  Relative paths, kinds, bounded counters and hex digests only. */
        private fun coreExportSection(reply: JsonObject?, sessionKey: String): JsonObject? {
            if (reply == null) return null
            if (reply["ok"] ?.let { (it as? JsonPrimitive)?.contentOrNull?.toBooleanStrictOrNull() } != true) return null
            val result = reply.stringValue("result") ?: return null
            if (result !in setOf("synced", "conflict", "aborted")) return null
            val recovery = reply["recovery"] as? JsonObject ?: return null
            if (recovery.stringValue("sessionKey") != sessionKey) return null
            val out = LinkedHashMap<String, JsonElement>()
            out["source"] = JsonPrimitive("core-export-finish")
            out["result"] = JsonPrimitive(result)
            (reply["applied"] as? JsonObject)?.let { applied ->
                val counters = LinkedHashMap<String, JsonElement>()
                for (key in listOf("created", "replaced", "directories", "deleted", "links")) {
                    applied.longValue(key)?.takeIf { it >= 0 }?.let { counters[key] = JsonPrimitive(it) }
                }
                if (counters.isNotEmpty()) out["applied"] = JsonObject(counters)
            }
            (reply["counts"] as? JsonObject)?.let { counts ->
                counts.longValue("failed")?.takeIf { it >= 0 }?.let { out["failed"] = JsonPrimitive(it) }
                counts.longValue("stagedRefusals")?.takeIf { it >= 0 }?.let { out["stagedRefusals"] = JsonPrimitive(it) }
            }
            (reply["preview"] as? JsonObject)?.let { preview ->
                val conflicts = preview["conflicts"] as? JsonArray
                val shown = conflicts?.mapNotNull { element ->
                    val item = element as? JsonObject ?: return@mapNotNull null
                    val path = item.stringValue("path")?.takeIf {
                        it.toByteArray(Charsets.UTF_8).size <= RECOVERY_MAX_PATH_BYTES
                    } ?: return@mapNotNull null
                    val kind = item.stringValue("kind")?.takeIf { RECOVERY_TOKEN.matches(it) } ?: return@mapNotNull null
                    val artifact = item["artifact"]?.let { (it as? JsonPrimitive)?.contentOrNull?.toBooleanStrictOrNull() } == true
                    JsonObject(linkedMapOf<String, JsonElement>("path" to JsonPrimitive(path),
                                                               "kind" to JsonPrimitive(kind),
                                                               "artifact" to JsonPrimitive(artifact)))
                }?.take(16)
                if (!shown.isNullOrEmpty()) {
                    out["conflicts"] = JsonArray(shown)
                    if ((conflicts?.size ?: 0) > 16 ||
                        preview["truncated"]?.let { (it as? JsonPrimitive)?.contentOrNull?.toBooleanStrictOrNull() } == true
                    ) out["conflictsTruncated"] = JsonPrimitive(true)
                }
            }
            reply.stringValue("planDigest")?.takeIf { RECOVERY_INDEX_DIGEST.matches(it) }
                ?.let { out["planDigest"] = JsonPrimitive(it) }
            recovery.stringValue("indexDigest")?.takeIf { RECOVERY_INDEX_DIGEST.matches(it) }
                ?.let { out["indexDigest"] = JsonPrimitive(it) }
            return JsonObject(out)
        }

        private fun JsonObject.stringValue(key: String): String? =
            (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull

        private fun JsonObject.longValue(key: String): Long? =
            (this[key] as? JsonPrimitive)?.takeIf { !it.isString }?.contentOrNull?.toLongOrNull()

        // ---- G03-R3 failed-start receipt handoff (job-150dee8e1ed14ba1) ----
        // The ORIGINAL import transaction's own journal-measured reverse
        // restore (RuntimeWorkspaceSession's WorkspaceBridgeException.recovery)
        // rides the kernel's failed terminal as `failureCode` + `recovery`.
        // The pump captures it ONLY for the same control request's REAL
        // failed state, re-binds it to the original grant session key, this
        // run's exact UUID identity and the current native epoch at the
        // actual claim completion — which happens only after the real
        // drain/quiescence AND the grant/CoreIO close inside finish(). A
        // foreign, unbound, stale, unknown-state or malformed object is
        // dropped outright: absence stays absence, nothing is zeroed or
        // fabricated, and every legacy failure keeps its old value bytes.

        private val FAILED_START_TOKEN = Regex("^[!-~]{1,48}$")
        private val FAILED_START_SESSION_KEY = Regex("^[0-9a-f]{32}$")
        // The runtime engine's own token is a CLOSED lowercase snake_case
        // vocabulary (stage/type families like rootfs_copy_io); anything
        // else on the receipt is dropped, never partially forwarded.
        private val RUNTIME_START_FAILURE_CODE = Regex("^[a-z0-9_]{1,32}$")
        private const val RUNTIME_START_FAILURE_ERRNO_MAX = 4095
        // IPC vocabulary only: the host intentionally does not link the
        // separate-UID runtime engine or its filesystem implementation.
        private val ROOTFS_START_FAILURE_CODES = setOf(
            "rootfs_copy_io", "rootfs_copy_unsupported_entry", "rootfs_copy_symlink_refused",
            "rootfs_copy_entry_budget", "rootfs_copy_byte_budget", "rootfs_marker_mismatch",
            "rootfs_barrier_io", "rootfs_publish_io", "rootfs_snapshot_unsupported", "rootfs_source_busy",
            // N02 (job-46036bc8e99f4602): the environment-transaction prepare
            // stages, including the reviewed35-character verify token; each names one stage
            // on the SAME rootfs start-failure channel (no new authority).
            "transaction_journal_present", "transaction_insufficient_space", "transaction_image_io",
            "transaction_snapshot_copy_io", "transaction_snapshot_verify_changed",
            "transaction_identity_changed", "transaction_publish_io")
        private val FAILED_START_RUN =
            Regex("^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")
        private val FAILED_START_CLOSED_FIELDS = setOf(
            "record", "sessionKey", "runID", "trigger",
            "restoredPriorChanges", "revertedNewEntries", "retainedFailures",
        )
        private const val FAILED_START_MAX_EVIDENCE_BYTES = 4_096

        /** A genuine same-request failed terminal AND its runtime-owned
         * retirement bit are required; an old peer, unknown receipt, string
         * "true", another id or a still-retained start cannot release work. */
        internal fun isReleasedFailedStartReceipt(receiptJson: String, controlID: String): Boolean {
            val value = runCatching {
                kotlinx.serialization.json.Json.parseToJsonElement(receiptJson) as? JsonObject
            }.getOrNull() ?: return false
            return value.stringValue("state") == "failed" &&
                value.stringValue("requestID") == controlID &&
                (value["requestReleased"] as? JsonPrimitive)?.let { !it.isString && it.content == "true" } == true
        }

        /** A drained failed request proves only that its own resources have
         * released, not that no command or side effect ever occurred. */
        internal fun releasedFailedStartSettlement(receiptJson: String, controlID: String): String? =
            if (isReleasedFailedStartReceipt(receiptJson, controlID)) "quiescent" else null

        /** Strict closed-grammar capture of the kernel failed terminal for
         *  exactly [controlID]. Returns null for ANY violation (wrong state,
         *  foreign requestID, unbounded code, unknown/missing field names,
         *  bad grammar, Bool/fraction/negative/overflow counters, oversized
         *  envelope): the caller keeps the legacy settlement untouched. */
        internal fun sanitizeFailedStartReceipt(receiptJson: String, controlID: String): FailedStartEvidence? {
            val value = runCatching {
                kotlinx.serialization.json.Json.parseToJsonElement(receiptJson) as? JsonObject
            }.getOrNull() ?: return null
            if (value.stringValue("state") != "failed") return null
            if (value.stringValue("requestID") != controlID) return null
            val failureCode = value.stringValue("failureCode")?.takeIf { FAILED_START_TOKEN.matches(it) } ?: return null
            val recovery = value["recovery"] as? JsonObject ?: return null
            if (recovery.keys.toSet() != FAILED_START_CLOSED_FIELDS) return null
            if (recovery.stringValue("record") != "importRestore") return null
            val sessionKey = recovery.stringValue("sessionKey")?.takeIf { FAILED_START_SESSION_KEY.matches(it) }
                ?: return null
            val runText = recovery.stringValue("runID")?.takeIf { FAILED_START_RUN.matches(it) } ?: return null
            runCatching { UUID.fromString(runText) }.getOrNull() ?: return null
            val trigger = recovery.stringValue("trigger")?.takeIf { FAILED_START_TOKEN.matches(it) } ?: return null
            // Exact non-negative integers: strings and booleans are not
            // numbers, fractional/truncated values are refused (never
            // rounded), overflow beyond Long is refused.
            fun counter(key: String): Long? {
                val raw = recovery[key] as? JsonPrimitive ?: return null
                if (raw.isString) return null
                if (raw.contentOrNull?.toBooleanStrictOrNull() != null) return null
                val parsed = raw.contentOrNull?.toLongOrNull() ?: return null
                return parsed.takeIf { it >= 0 }
            }
            val restored = counter("restoredPriorChanges") ?: return null
            val reverted = counter("revertedNewEntries") ?: return null
            val retained = counter("retainedFailures") ?: return null
            val clean = JsonObject(linkedMapOf<String, JsonElement>(
                "record" to JsonPrimitive("importRestore"),
                "sessionKey" to JsonPrimitive(sessionKey),
                "runID" to JsonPrimitive(runText),
                "trigger" to JsonPrimitive(trigger),
                "restoredPriorChanges" to JsonPrimitive(restored),
                "revertedNewEntries" to JsonPrimitive(reverted),
                "retainedFailures" to JsonPrimitive(retained),
            ))
            return if (clean.toString().toByteArray(Charsets.UTF_8).size <= FAILED_START_MAX_EVIDENCE_BYTES)
                FailedStartEvidence(failureCode, clean)
            else null
        }

        /** Completion-time re-bind: the evidence belongs to THIS original
         *  grant session, THIS run (exact canonical UUID identity, never a
         *  case accident — Core echoes UPPER-case while the pump stores
         *  Java-normalised lower-case), and the CURRENT native generation.
         *  A stale epoch drops the addendum; the generic settlement code and
         *  every ownership rule stay untouched either way. */
        internal fun bindsFailedStartEvidence(evidence: FailedStartEvidence, grantSessionKey: String?,
                                              runID: String, epochMatches: Boolean): Boolean {
            if (!epochMatches || grantSessionKey == null) return false
            if (evidence.recovery.stringValue("sessionKey") != grantSessionKey) return false
            val echoed = evidence.recovery.stringValue("runID") ?: return false
            return runCatching { UUID.fromString(echoed) == UUID.fromString(runID) }.getOrDefault(false)
        }

        /** True ONLY for two real, non-empty measured process identities that
         *  differ. An absent token (legacy/unknown) never proves retirement,
         *  so a transient transport failure can never release ownership. */
        internal fun runtimeGenerationRetired(admitted: String?, current: String?): Boolean =
            admitted != null && current != null && admitted.isNotEmpty() &&
                current.isNotEmpty() && admitted != current

        /** A process-token change is necessary but NOT sufficient: the
         *  successor must also have completed its real whole-UID recovery/
         *  census. Absent/malformed proof retains the old ownership. */
        internal fun canRetireByGeneration(
            admitted: String?,
            current: String?,
            recoveryProven: Boolean?,
        ): Boolean = recoveryProven == true && runtimeGenerationRetired(admitted, current)

        internal fun boundedCode(failure: Exception): String =
            failure.message?.takeIf { it.isNotEmpty() && it.length <= 32 &&
                it.all { c -> c.code in 0x21..0x7e } } ?: "preflight_failed"

        internal fun boundedToken(text: String): String =
            text.takeIf { it.isNotEmpty() && it.length <= 32 && it.all { c -> c.code in 0x21..0x7e } }
                ?: "preflight_failed"

        /** The runtime engine's own bounded start-failure token for exactly
         *  [controlID]: accepted ONLY as a genuine same-request failed terminal
         *  carrying a closed-vocabulary `startFailureCode`, with an optional
         *  exact integer `startFailureErrno` in 1..4095 and an optional bounded
         *  snake_case `startFailureDetail` divergence axis (N02). Any violation
         *  (wrong state, foreign id, bad grammar, fractional/negative/overflow
         *  errno, string/bool errno, malformed detail) returns null: absence
         *  stays absence and the legacy settlement keeps its exact legacy bytes. */
        internal fun sanitizeStartFailureCode(receiptJson: String, controlID: String): RuntimeStartFailure? {
            val value = runCatching {
                kotlinx.serialization.json.Json.parseToJsonElement(receiptJson) as? JsonObject
            }.getOrNull() ?: return null
            if (value.stringValue("state") != "failed") return null
            if (value.stringValue("requestID") != controlID) return null
            val code = value.stringValue("startFailureCode")
                ?.takeIf { RUNTIME_START_FAILURE_CODE.matches(it) || it in ROOTFS_START_FAILURE_CODES } ?: return null
            val errno = value["startFailureErrno"]?.let { raw ->
                (raw as? JsonPrimitive)?.takeIf { !it.isString }
                    ?.contentOrNull?.toIntOrNull()
                    ?.takeIf { it in 1..RUNTIME_START_FAILURE_ERRNO_MAX } ?: return null
            }
            val detail = value["startFailureDetail"]?.let { raw ->
                (raw as? JsonPrimitive)?.takeIf { it.isString }
                    ?.contentOrNull
                    ?.takeIf { RUNTIME_START_FAILURE_CODE.matches(it) } ?: return null
            }
            return RuntimeStartFailure(code, errno, detail)
        }

        /** Completion-time binding for [RuntimeStartFailure]: the capture was
         *  already exact-request; at publication the claim must still belong
         *  to the current native generation and to a really-dispatched grant.
         *  The token carries no identity fields of its own, so the re-check
         *  is deliberately NOT weaker than the workspace addenda's. */
        internal fun bindsRuntimeStartFailure(runtime: RuntimeStartFailure, grantSessionKey: String?,
                                              epochMatches: Boolean): Boolean =
            epochMatches && grantSessionKey != null

        // The native transport already renders its bounded `code` field in
        // tool/terminal errors. Promote only a reviewed rootfs-stage token;
        // legacy/foreign/arbitrary values retain their generic code.
        internal fun reportedStartFailureCode(generic: String, runtime: RuntimeStartFailure): String =
            if (runtime.code in ROOTFS_START_FAILURE_CODES)
                runtime.code else generic
    }

    /**
     * `host.runOwnership` {epoch, runID, conversationID, action} ->
     * {accepted, epoch, state}.
     *
     * `acquire` asks the ORIGINAL [RunForegroundBinding.agentRunStarted] for
     * the real AGENT_RUN lease of this EXACT run (the same authoritative
     * admission a user-launched run gets, including its notification Stop
     * route back to `run.cancel`). `release` closes exactly the lease of an
     * admission that was abandoned BEFORE its runtime handoff.
     *
     * The run UUID is forwarded in the caller's canonical form (identity is
     * never rewritten at this boundary); only its shape is validated.
     */
    private suspend fun runOwnership(claim: Long, query: JSONObject, acceptedEpoch: Long): JSONObject {
        require(query.getLong("epoch") == acceptedEpoch)
        val runID = query.getString("runID")
        require(UUID.fromString(runID).toString().equals(runID, ignoreCase = true))
        val binding = runForeground?.invoke()
            ?: return JSONObject().put("accepted", false)
                .put("epoch", acceptedEpoch).put("state", "unbound")
        return when (query.getString("action")) {
            "release" -> {
                // Never cancels work: it only drops the foreground lease of a
                // resume that never handed a service off.
                binding.agentRunResumeAbandoned(runID)
                JSONObject().put("accepted", true)
                    .put("epoch", acceptedEpoch).put("state", "released")
            }
            "acquire" -> {
                val conversationID = query.getString("conversationID")
                require(UUID.fromString(conversationID).toString().equals(conversationID, ignoreCase = true))
                fun stillCurrent(): Boolean = epoch.get() == acceptedEpoch &&
                    !admissionClosed.get() && LinuxShellNative.isLive(claim) == 1 &&
                    LinuxShellNative.shouldStop(claim) == 0
                val operationID = UUID.randomUUID().toString()
                var handedOff = false
                try {
                    if (!stillCurrent()) {
                        JSONObject().put("accepted", false).put("epoch", acceptedEpoch).put("state", "fenced")
                    } else if (!binding.reserveAgentRunResume(operationID, conversationID, runID)) {
                        JSONObject().put("accepted", false).put("epoch", acceptedEpoch).put("state", "refused")
                    } else if (!stillCurrent()) {
                        JSONObject().put("accepted", false).put("epoch", acceptedEpoch).put("state", "fenced")
                    } else {
                        val admitted = binding.agentLaunchAdmitted(operationID, conversationID, runID)
                        handedOff = admitted && stillCurrent()
                        JSONObject().put("accepted", handedOff).put("epoch", acceptedEpoch)
                            .put("state", if (handedOff) "admitted" else "fenced")
                    }
                } finally {
                    // A cancelled/timed-out request can finish acquiring after
                    // Core stopped waiting. Retire THIS reservation only; a
                    // later admission for the same run remains protected.
                    if (!handedOff) {
                        binding.agentLaunchDefinitelyNotAdmitted(operationID)
                        binding.agentRunResumeAbandoned(runID)
                    }
                }
            }
            else -> error("Invalid run ownership action")
        }
    }

    private suspend fun jobOwnership(claim: Long, query: JSONObject, acceptedEpoch: Long): JSONObject {
        require(query.getLong("epoch") == acceptedEpoch)
        val jobID = UUID.fromString(query.getString("jobID")).toString()
        val accepted = when (query.getString("action")) {
            "release" -> {
                val held = jobForeground[jobID]
                if (held != null && held.epoch == acceptedEpoch) {
                    held.ended.set(true)
                    held.lease?.close()
                    jobForeground.remove(jobID, held)
                }
                true // idempotent actual terminal, never a stop request
            }
            "acquire" -> {
                check(!admissionClosed.get() && LinuxShellNative.shouldStop(claim) == 0)
                val held = OwnedJobForeground(acceptedEpoch)
                val existing = jobForeground.putIfAbsent(jobID, held)
                if (existing != null) existing.epoch == acceptedEpoch && existing.lease?.isActiveNow() == true
                else try {
                    val lease = foreground.acquireOperation(jobID, OperationKind.DURABLE_JOB, RunStopHandler {
                        scope.launch(Dispatchers.IO) { com.floe.android.bridge.JobsNative.cancelJob(acceptedEpoch, jobID) }
                    })
                    held.lease = lease
                    if (held.ended.get() || admissionClosed.get() || LinuxShellNative.shouldStop(claim) != 0) {
                        lease.close(); jobForeground.remove(jobID, held); false
                    } else true
                } catch (_: Exception) {
                    held.lease?.close(); jobForeground.remove(jobID, held); false
                }
            }
            else -> error("Invalid job ownership action")
        }
        return JSONObject().put("accepted", accepted).put("epoch", acceptedEpoch)
    }

    /** The status-1 failed-start settlement skeleton: the generic code stays
     *  EXACTLY as before; only the kernel's own failed terminal for this
     *  control request (captured BEFORE the throw) may add the original
     *  `failureCode` + `recovery` evidence, and only after every binding
     *  re-checks at completion time. Any absent/unbound/stale/malformed
     *  evidence keeps the legacy value byte-identical — never fake zeros. */
    private fun failedStartProof(owned: OwnedSession, genericCode: String): JSONObject {
        val value = JSONObject().put("code", genericCode)
        // Reviewed rootfs failures use the existing native code surface;
        // optional errno remains diagnostic data. Legacy failures keep the
        // original generic code when the exact bound token is absent.
        owned.runtimeStartFailureOrNull()?.let { runtime ->
            if (bindsRuntimeStartFailure(runtime, owned.grantSessionKey,
                    epoch.get() == owned.nativeEpoch)) {
                value.put("code", reportedStartFailureCode(genericCode, runtime))
                value.put("startFailureCode", runtime.code)
                runtime.errno?.let { value.put("startFailureErrno", it) }
                // Bounded divergence axis rides the same bound channel; the
                // strict capture grammar already dropped malformed values.
                runtime.detail?.let { value.put("startFailureDetail", it) }
            }
        }
        val evidence = owned.failedStartEvidenceOrNull() ?: return value
        if (!bindsFailedStartEvidence(evidence, owned.grantSessionKey, owned.runID,
                                      epoch.get() == owned.nativeEpoch)) return value
        value.put("failureCode", evidence.failureCode)
        value.put("recovery", JSONObject(evidence.recovery.toString()))
        return value
    }


    private fun terminalProof(page: JSONObject): JSONObject = JSONObject().put("state", "released").also { proof ->
        for (key in listOf("sessionID", "cancelled", "stopReason", "exitCode", "termSig", "waitErrno",
                           "workspaceStatus", "workspaceKey", "workspaceOwner",
                           "workspaceRecoveryRef", "workspaceRecovery")) {
            if (page.has(key)) proof.put(key, page.get(key))
        }
        sanitizeEnvironmentTransactionReceipt(page.optJSONObject("environmentTransaction"))
            ?.let { proof.put("environmentTransaction", it) }
    }

    private fun matches(runID: String, callID: String?, sessionID: String?, query: JSONObject): Boolean {
        if (UUID.fromString(query.getString("runID")).toString() != runID) return false
        val hintedSession = query.optString("sessionID").takeIf { it.isNotEmpty() }
        if (hintedSession != null && hintedSession != sessionID) return false
        val requestedJob = query.optString("jobID").takeIf { it.isNotEmpty() }
        if (requestedJob != null) {
            if (callID == null || !callID.startsWith("jobs.")) return false
            return try { UUID.fromString(callID.removePrefix("jobs.")) == UUID.fromString(requestedJob) }
            catch (_: IllegalArgumentException) { false }
        }
        val requestedCall = query.optString("toolCallID").takeIf { it.isNotEmpty() } ?: return false
        return callID == requestedCall
    }

    private suspend fun settlement(query: JSONObject, acceptedEpoch: Long): JSONObject {
        require(query.getLong("epoch") == acceptedEpoch)
        val active = work.values.firstOrNull {
            it.nativeEpoch == acceptedEpoch && matches(it.runID, it.toolCallID, it.sessionID, query)
        }
        if (active != null) {
            if (query.optBoolean("cancellationRequested")) active.requestStop()
            return JSONObject().put("epoch", acceptedEpoch).put("state", "unconfirmed")
        }
        val terminal = synchronized(terminals) { terminals.values.lastOrNull {
            it.epoch == acceptedEpoch && matches(it.runID, it.toolCallID, it.sessionID, query)
        } }
        if (terminal != null) return JSONObject(terminal.proof)
        // No matching recorded proof is not proof of quiescence. A claimed
        // start can still be awaiting foreground admission. Keep it pending.
        return JSONObject().put("epoch", acceptedEpoch).put("state", "unconfirmed")
    }

    private suspend fun awaitReceipt(
        owned: OwnedSession,
        first: JSONObject,
        onWaiting: suspend () -> Unit = {},
    ): JSONObject = awaitControlReceipt(
        first = first,
        poll = { id ->
            owned.latency.noteReceiptPoll()
            owned.exchange("request.status", JSONObject().put("requestID", id))
        },
        onWaiting = onWaiting,
        // Capture BEFORE the throw (no-op unless the terminal is a REAL
        // failed receipt bound to this exact control request), so the
        // failed-start claim can later carry the original bounded evidence
        // after the real drain and grant close.
        onFailed = { owned.recordStartFailure(it) },
    )

    private fun complete(claim: Long, status: Int, value: JSONObject) {
        LinuxShellNative.complete(claim, status, value.toString().toByteArray(Charsets.UTF_8))
    }
    private fun objectBytes(bytes: ByteArray): JSONObject {
        require(bytes.size <= 65_536)
        return JSONObject(Charsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(bytes)).toString())
    }
    private fun result(envelope: JSONObject): JSONObject {
        if (!envelope.getBoolean("ok")) throw AdmissionRefused(envelope.optString("code", "runtime_not_started"))
        return envelope.getJSONObject("result")
    }
}
