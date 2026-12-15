// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import com.floe.android.FloeApplication
import com.floe.android.host.G04WorkspaceBridgeClient
import com.floe.android.host.G04TerminalHostController
import com.floe.android.host.HostCommandRequest
import com.floe.android.host.HostOperationOutcome
import com.floe.android.host.HostScope
import com.floe.android.host.TerminalActionReply
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.put

/** Application-lifetime owner so an in-flight check/install survives sheet dismissal. */
internal object LinuxToolGroupServices {
    @Volatile private var instance: LinuxToolGroupService? = null
    private val serviceScope = kotlinx.coroutines.CoroutineScope(
        kotlinx.coroutines.SupervisorJob() + Dispatchers.Default,
    )

    fun forApp(app: FloeApplication): LinuxToolGroupService =
        instance ?: synchronized(this) {
            val prefs = app.getSharedPreferences("linux-tool-groups", android.content.Context.MODE_PRIVATE)
            instance ?: LinuxToolGroupService(
                AndroidLinuxToolBackend(app), serviceScope,
                initialSource = LinuxAptSource.stored(prefs.getString("apt-source", null)),
                persistSource = { prefs.edit().putString("apt-source", it.key).apply() },
            ).also { instance = it }
        }
}

/**
 * Production [LinuxToolBackend] over the ORIGINAL Android execution path:
 *
 *   Settings explicit task -> `conversation.list` (ordinary rows only)
 *   -> `G04WorkspaceBridgeClient.bindExisting` (real persisted workspace)
 *   -> `G04TerminalHostController.openTab(paneVisible = false,
 *      projectSoftware = true)` (Swift `G04TerminalStore` + `ShellSessionCenter`
 *      + `AndroidLinuxShellBackend` + `LinuxShellMailbox` + `LinuxShellPump`
 *      + `CoreWorkspaceGrant` + foreground lease)
 *   -> runtime-UID PRoot engine (`environmentScope = "project"`).
 *
 * No VNC/X11/desktop is started, no model tool is registered, no temporary
 * task or first-project fallback exists, and nothing ever executes on the
 * Android host. The hidden PTY is owned by the service operation and closed
 * through the real `closeTab` settlement path on exit, cancel or epoch fence.
 */
internal class AndroidLinuxToolBackend(
    private val app: FloeApplication,
) : LinuxToolBackend {

    override suspend fun listTargets(): List<LinuxToolTarget> = withContext(Dispatchers.IO) {
        val host = app.runtimeHost ?: throw LinuxToolBackendException("runtime_unavailable")
        val epoch = host.nativeRootEpoch()?.takeIf { it > 0L }
            ?: throw LinuxToolBackendException("runtime_unavailable")
        if (!host.readiness.value.storeReady) throw LinuxToolBackendException("runtime_unavailable")
        val generation = host.commandClient.generation()
        val deferred = CompletableDeferred<JsonObject?>()
        host.trackOperation(
            HostCommandRequest(
                command = "conversation.list",
                scope = HostScope.ApplicationConfiguration("conversations"),
                stateful = false,
                correlationID = host.commandClient.correlationID("linux-tools"),
                payload = buildJsonObject {
                    put("includeArchived", false)
                    put("limit", MAX_TARGETS)
                },
            ),
        ) { outcome ->
            val value = (outcome as? HostOperationOutcome.Completed)?.value as? JsonObject
            deferred.complete(value)
        }
        val reply = withTimeoutOrNull(TARGETS_TIMEOUT_MS) { deferred.await() }
            ?: throw LinuxToolBackendException("targets_unreadable")
        if (host.nativeRootEpoch() != epoch || host.commandClient.generation() != generation) {
            throw LinuxToolBackendException("superseded")
        }
        val rows = reply["rows"] as? JsonArray ?: return@withContext emptyList()
        rows.mapNotNull { element ->
            val row = element as? JsonObject ?: return@mapNotNull null
            val id = (row["conversationID"] as? JsonPrimitive)?.contentOrNull
                ?.let { raw -> runCatching { UUID.fromString(raw).toString() }.getOrNull() }
                ?: return@mapNotNull null
            val purpose = (row["purpose"] as? JsonPrimitive)?.contentOrNull
            if (purpose != null && purpose != "ordinary") return@mapNotNull null
            val archived = (row["archived"] as? JsonPrimitive)?.booleanOrNull ?: false
            if (archived) return@mapNotNull null
            val title = (row["title"] as? JsonPrimitive)?.contentOrNull
                ?.trim()?.take(80)?.ifEmpty { null } ?: id.take(8)
            LinuxToolTarget(taskID = id, title = title, workspaceID = null)
        }.distinctBy { it.taskID }
    }

    override suspend fun <T> withSession(
        target: LinuxToolTarget,
        block: suspend (LinuxToolCommandChannel) -> T,
    ): T = withContext(Dispatchers.IO) {
        val host = app.runtimeHost ?: throw LinuxToolBackendException("runtime_unavailable")
        val epoch = host.nativeRootEpoch()?.takeIf { it > 0L }
            ?: throw LinuxToolBackendException("runtime_unavailable")
        val terminal = host.workspaceTerminal ?: throw LinuxToolBackendException("engine_unbound")
        if (terminal.boundNativeEpoch != epoch || !terminal.availability().bound) {
            throw LinuxToolBackendException("engine_unbound")
        }
        fun live(): Boolean = host.nativeRootEpoch() == epoch && terminal.boundNativeEpoch == epoch
        if (!live()) throw LinuxToolBackendException("superseded")

        // Prove the EXISTING ordinary task + workspace binding; never create a
        // guessed project or pick the first workspace.
        val binding = try {
            G04WorkspaceBridgeClient.bindExisting(host, target.taskID) { live() }
        } catch (failure: G04WorkspaceBridgeClient.Failure) {
            throw LinuxToolBackendException(
                if (failure.code == "workspaceUnbound") "workspace_unbound" else "workspace_refused",
            )
        }
        if (!live()) throw LinuxToolBackendException("superseded")

        var refusal: TerminalActionReply.Refused? = null
        val tab = terminal.openTab(
            conversationID = target.taskID,
            workspaceID = binding.workspaceID,
            columns = 120,
            rows = 36,
            paneVisible = false,
            projectSoftware = true,
        ) { reply -> if (reply is TerminalActionReply.Refused) refusal = reply }
            ?: throw LinuxToolBackendException(mapOpenRefusal(refusal?.code))
        // `TerminalTabView.sessionID` is the adopted native sessionToken used
        // by every exact-token terminal API below (never the pending requestID).
        val token = tab.sessionID ?: throw LinuxToolBackendException("open_failed")

        var removeListener: (() -> Unit)? = null
        try {
            val metadata = withTimeoutOrNull(SESSION_READY_TIMEOUT_MS) {
                while (true) {
                    if (!live()) throw LinuxToolBackendException("superseded")
                    val snapshot = terminal.snapshotFor(token)
                    if (snapshot != null && snapshot.environmentID.isNotEmpty() &&
                        snapshot.runtimeGeneration.isNotEmpty()
                    ) return@withTimeoutOrNull snapshot
                    if (snapshot != null && snapshot.phase !in LIVE_SESSION_PHASES) {
                        throw LinuxToolBackendException("open_failed")
                    }
                    delay(100)
                }
                @Suppress("UNREACHABLE_CODE")
                error("unreachable")
            } ?: throw LinuxToolBackendException("open_timeout")
            if (!metadata.workspaceID.equals(binding.workspaceID, ignoreCase = true)) {
                throw LinuxToolBackendException("workspace_changed")
            }

            val channel = PtyLinuxToolCommandChannel(terminal, token, ::live)
            removeListener = terminal.addOutputListener(token) { bytes -> channel.onOutput(bytes) }
            channel.initialize()
            val result = block(channel)
            if (!live()) throw LinuxToolBackendException("superseded")
            result
        } finally {
            removeListener?.invoke()
            // Real stop + workspace export settlement; never a fabricated close.
            runCatching { terminal.closeTab(token) }
            runCatching { terminal.awaitTabSettled(token, CLOSE_SETTLE_TIMEOUT_MS) }
        }
    }

    private fun mapOpenRefusal(code: String?): String = when (code) {
        "saturated", "interactiveTerminalAlreadyOpen", "engineSlotBusy", "uiSessionsSaturated" -> "engine_busy"
        "engineUnqualified", "capabilityNotQualified" -> "engine_unqualified"
        "workspaceUnbound" -> "workspace_unbound"
        "purposeNotOrdinary", "invalidConversation" -> "workspace_refused"
        "retired", "generationMoved" -> "superseded"
        else -> "open_failed"
    }

    private companion object {
        val LIVE_SESSION_PHASES = setOf(
            com.floe.android.host.TerminalSessionPhase.STARTING,
            com.floe.android.host.TerminalSessionPhase.RUNNING,
            com.floe.android.host.TerminalSessionPhase.WAITING_OUTPUT,
        )
        const val MAX_TARGETS = 50
        const val TARGETS_TIMEOUT_MS = 10_000L
        const val SESSION_READY_TIMEOUT_MS = 165_000L
        const val CLOSE_SETTLE_TIMEOUT_MS = 20_000L
    }
}

/**
 * Runs fixed scripts inside the owned interactive PTY through a subshell so a
 * script's `exit` never kills the session shell. The completion sentinel's
 * format string is split (`'FLOE_TOOL_%s:%s:%s\n' 'DONE'`) so PTY command echo
 * can never be mistaken for a completed command, even before `stty -echo`.
 */
internal class PtyLinuxToolCommandChannel(
    private val terminal: G04TerminalHostController,
    private val token: String,
    private val isLive: () -> Boolean,
) : LinuxToolCommandChannel {
    override val workspaceID: String? get() = terminal.snapshotFor(token)?.workspaceID
    override val environmentID: String? get() = terminal.snapshotFor(token)?.environmentID?.takeIf { it.isNotEmpty() }

    private val writeLock = Mutex()
    private val output = LinuxPtyCommandProtocol.OutputBuffer()
    private val cancelRequested = AtomicBoolean(false)
    @Volatile private var pending: Pending? = null

    private class Pending(
        val nonce: String,
        val completion: CompletableDeferred<Int> = CompletableDeferred(),
    )

    override suspend fun run(
        command: String,
        timeoutMillis: Long,
        maxOutputBytes: Int,
    ): LinuxToolCommandResult = writeLock.withLock {
        if (!isLive()) throw LinuxToolBackendException("superseded")
        if (cancelRequested.get()) return cancelledResult()
        val nonce = UUID.randomUUID().toString().replace("-", "")
        val current = Pending(nonce)
        output.arm(nonce)
        pending = current
        val wrapped = LinuxPtyCommandProtocol.wrapCommand(command, nonce)
        try {
            synchronized(cancelRequested) {
                if (cancelRequested.get()) return cancelledResult()
                terminal.transportForTab(token).write(wrapped.toByteArray(Charsets.UTF_8))
            }
            var exit = withTimeoutOrNull(timeoutMillis) { current.completion.await() }
            var timedOut = false
            if (exit == null) {
                timedOut = true
                terminal.transportForTab(token).write(byteArrayOf(3)) // Ctrl-C to the foreground group
                exit = withTimeoutOrNull(INTERRUPT_GRACE_MS) { current.completion.await() }
            }
            if (cancelRequested.get()) return cancelledResult()
            // SIGINT can discard the trailer. Return the bounded output on
            // timeout; the service will close the tab and never reuse it.
            val cap = maxOutputBytes.coerceIn(1, 262_144)
            val text = output.snapshot(cap)
            return LinuxToolCommandResult(
                exitCode = exit ?: 124,
                output = LinuxToolGroupCatalog.safeDetails(text, cap),
                truncated = output.truncated || text.length >= cap,
                timedOut = timedOut,
            )
        } finally {
            output.disarm(nonce)
            if (pending === current) pending = null
        }
    }

    suspend fun initialize() {
        val nonce = UUID.randomUUID().toString().replace("-", "")
        val ready = Pending(nonce)
        output.arm(nonce, "READY")
        pending = ready
        try {
            terminal.transportForTab(token).write(
                LinuxPtyCommandProtocol.readyCommand(nonce).toByteArray(Charsets.UTF_8),
            )
            withTimeout(READY_TIMEOUT_MS) { ready.completion.await() }
        } finally {
            output.disarm(nonce)
            if (pending === ready) pending = null
        }
    }

    override fun requestCancel() {
        synchronized(cancelRequested) {
            if (!cancelRequested.compareAndSet(false, true)) return
            if (isLive()) runCatching { terminal.transportForTab(token).write(byteArrayOf(3)) }
            // SIGINT can discard the shell's remaining command line, including
            // the sentinel. Wake the waiter and let withSession close + settle
            // this exact tab. The cancelled flag supersedes any exit status.
            pending?.completion?.complete(130)
        }
    }

    fun onOutput(bytes: ByteArray) {
        if (bytes.isEmpty()) return
        val exit = output.accept(String(bytes, Charsets.UTF_8)) ?: return
        pending?.completion?.complete(exit)
    }

    private fun cancelledResult(): LinuxToolCommandResult = LinuxToolCommandResult(
        exitCode = 130,
        output = LinuxToolGroupCatalog.safeDetails(output.snapshot()),
        truncated = output.truncated,
        cancelled = true,
    )

    private companion object {
        const val READY_TIMEOUT_MS = 20_000L
        const val INTERRUPT_GRACE_MS = 5_000L
    }
}
