// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import android.graphics.Bitmap
import com.floe.android.runtimeipc.RuntimeConnection
import android.os.SystemClock
import com.floe.android.feature.remote.RemoteVncUi
import com.floe.android.host.G04WorkspaceBridgeClient
import com.floe.android.host.RuntimeHost
import com.floe.android.host.TerminalActionReply
import com.floe.android.host.remote.*
import java.nio.ByteBuffer
import java.security.SecureRandom
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import com.floe.android.host.externaledit.ExternalEditOwner
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

internal data class LinuxSoftwarePackage(val application: String, val installed: Boolean, val packageBytes: Long?)

internal data class LinuxDesktopState(val phase: String = "idle", val taskID: String? = null,
    val workspaceID: String? = null, val environmentID: String? = null,
    val desktop: Boolean = false, val vnc: RemoteVncUi? = null, val failure: String? = null,
    val software: List<LinuxSoftwarePackage> = emptyList(), val softwareOperation: String? = null,
    val runtimeGeneration: String? = null, val failureStage: String? = null, val failureCode: String? = null,
    val packages: LinuxDesktopPackages.Progress? = null,
    val recoveredDownload: Boolean = false,
    val lastStartedApplication: String? = null)

/** A graphical session is an owned native PTY plus a real authenticated loopback VNC client.
 * No host interpreter, guessed temporary environment, or view-owned process is used. */
internal class LinuxDesktopHost(private val host: RuntimeHost) {
    private class CommandFailure(val code: String) : Exception(code)
    private val serial = Mutex()
    private val scope = host.scope
    private val mutable = MutableStateFlow(LinuxDesktopState())
    val state = mutable.asStateFlow()
    private val vncClient = C05VNCClient()
    private val profiles = C05RemoteClient()
    private var task: Job? = null
    @Volatile private var runtime: RuntimeConnection? = null

    // A replacement Binder can be ready before the first terminal poll. Do
    // not let it complete a handshake or a package action for the former PTY.
    private suspend fun watchRuntime() {
        val startup = currentCoroutineContext().job
        val owned = RuntimeConnection(host.appContext, interactive = true)
        runtime = owned
        owned.onPeerLost = {
            if (runtime === owned) {
                // The startup owns serial until the handshake finishes. Wake
                // it now, rather than waiting for its 20-minute install timer.
                startup.cancel(DesktopRuntimeLost())
                scope.launch(Dispatchers.IO) {
                    serial.withLock {
                        if (runtime === owned && !stopped) finishLostRuntime()
                    }
                }
            }
        }
        owned.connect().get(10, java.util.concurrent.TimeUnit.SECONDS)
        currentCoroutineContext().ensureActive()
    }

    private class DesktopRuntimeLost : CancellationException("desktop_runtime_lost")

    private suspend fun finishLostRuntime() {
        stopped = true
        if (cleanup()) mutable.value = state.value.copy(phase = "failed", vnc = null,
            failure = "runtime_lost", failureStage = "guest_components", failureCode = "runtime_lost",
            packages = null, recoveredDownload = false, softwareOperation = null, lastStartedApplication = null)
    }
    private var frames: Job? = null
    private var inputJob: Job? = null
    private var input: C05VNCInputLane? = null
    @Volatile private var stopped = false
    @Volatile private var terminalID: String? = null
    private var vncID: String? = null
    private var profileID: String? = null
    private var endpointID: String? = null
    private var credential: C05VncPasswordRef? = null
    private var remoteOwner: C05RemoteOwner? = null
    private var outputClose: (() -> Unit)? = null
    private val editAcks = ConcurrentHashMap<String, CompletableDeferred<Boolean>>()
    private val controlAcks = ConcurrentHashMap<String, CompletableDeferred<String>>()
    private val editWatchers = ConcurrentHashMap<String, Job>()
    private val editReaders = ConcurrentHashMap<String, suspend (java.io.File) -> String>()
    private val fileOpens = ConcurrentHashMap<String, Job>()
    @Volatile private var visible = false
    private val reconnecting = java.util.concurrent.atomic.AtomicBoolean(false)
    @Volatile private var epoch = 0L
    @Volatile private var displayNumber: Int? = null
    @Volatile private var inventoryNonce: String? = null
    @Volatile private var softwareNonce: String? = null

    private fun aptSource(): LinuxAptSource = LinuxAptSource.stored(
        host.appContextOrNull?.getSharedPreferences("linux-tool-groups", android.content.Context.MODE_PRIVATE)
            ?.getString("apt-source", null)
    )

    fun start(taskID: String, workspaceID: String, desktop: Boolean, install: Boolean,
        initialApplication: String = "pcmanfm") {
        require(initialApplication in LinuxDesktopCommands.applications)
        if (task?.isActive == true) return
        if (live() && terminalID != null &&
            state.value.workspaceID.equals(workspaceID, ignoreCase = true) &&
            state.value.phase == "running" && state.value.desktop == desktop) {
            // Reopening the same owned session never tears it down. Workspace
            // identity compares case-insensitively exactly like every other
            // ownership check in this host, so a differently-cased reopen of
            // the same project cannot destroy a live display and its CLI
            // context. setVisible also re-arms a proven viewer reconnect.
            setVisible(true); return
        }
        task = scope.launch(Dispatchers.IO) { serial.withLock {
            stopped = true
            if (!cleanup()) return@withLock
            stopped = false
            epoch = host.nativeRootEpoch() ?: return@withLock
            mutable.value = LinuxDesktopState("starting", taskID, workspaceID, desktop = desktop)
            var stage = "workspace"
            try {
                val binding = G04WorkspaceBridgeClient.bindExisting(host, taskID) { live() }
                check(binding.workspaceID.equals(workspaceID, ignoreCase = true))
                val terminal = checkNotNull(host.workspaceTerminal)
                stage = "runtime_connection"
                watchRuntime()
                stage = "terminal"
                var refusal: TerminalActionReply? = null
                val tab = terminal.openTab(taskID, workspaceID, 120, 36,
                    paneVisible = false, projectSoftware = true) { refusal = it }
                    .also {
                        (refusal as? TerminalActionReply.Refused)?.let { reply ->
                            throw G04WorkspaceBridgeClient.Failure(reply.code)
                        }
                    }
                    ?: error("terminal_unavailable")
                val token = checkNotNull(tab.sessionID)
                terminalID = token
                stage = "terminal_metadata"
                val metadata = withTimeout(15_000) {
                    while (true) {
                        checkLive()
                        val value = terminal.snapshotFor(token)
                        if (value != null && value.environmentID.isNotEmpty() && value.runtimeGeneration.isNotEmpty()) return@withTimeout value
                        delay(100)
                    }
                    error("unreachable")
                }
                check(metadata.workspaceID.equals(workspaceID, ignoreCase = true))
                mutable.value = state.value.copy(environmentID = metadata.environmentID,
                    runtimeGeneration = metadata.runtimeGeneration,
                    phase = if (install) "installing" else "starting")
                val owner = C05RemoteOwner(UUID.randomUUID().toString(), epoch, taskID)
                remoteOwner = owner
                val nonce = UUID.randomUUID().toString().replace("-", "")
                val random = SecureRandom()
                val password = ByteArray(8) { "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"[random.nextInt(32)].code.toByte() }
                try {
                    stage = "vnc_credential"
                    credential = vncClient.credentialSave("floe.vnc.local-desktop.$nonce", false, password, owner)
                    val read = CompletableDeferred<Unit>()
                    val ready = CompletableDeferred<Unit>()
                    val received = StringBuilder()
                    outputClose = terminal.addOutputListener(token) { bytes ->
                        synchronized(received) {
                            if (!live() || terminalID != token) return@synchronized
                            received.append(String(bytes, Charsets.UTF_8))
                            if (received.length > 65_536) received.delete(0, received.length - 32_768)
                            val packageToken = if (!ready.isCompleted) nonce else softwareNonce
                            if (packageToken != null && live() && terminalID == token) {
                                LinuxDesktopPackages.progress(received, packageToken)?.let { progress ->
                                    mutable.value = state.value.copy(packages = progress,
                                        recoveredDownload = state.value.recoveredDownload || progress.switched)
                                }
                            }
                            if (!ready.isCompleted) LinuxDesktopStartupProtocol.failure(received, nonce)?.let { failure ->
                                read.completeExceptionally(failure)
                                ready.completeExceptionally(failure)
                            }
                            if (received.contains("FLOE_READ:$nonce")) read.complete(Unit)
                            if (received.contains("FLOE_READY:$nonce")) ready.complete(Unit)
                            editAcks.forEach { (id, ack) ->
                                if (received.contains("FLOE_EDIT_CREATED:$id")) ack.complete(true)
                                else if (received.contains("FLOE_EDIT_REUSED:$id")) ack.complete(false)
                            }
                            controlAcks.forEach { (id, ack) ->
                                if (received.contains("FLOE_PONG:$id")) ack.complete("pong")
                                if (received.contains("FLOE_PING_FAILED:$id")) ack.complete("unavailable")
                                if (received.contains("FLOE_APP_STARTED:$id")) ack.complete("started")
                                Regex("FLOE_APP_FAILED:$id:(missing|exit|file|startup)[\\r\\n]")
                                    .find(received)?.let { ack.complete(it.groupValues[1]) }
                            }
                            inventoryNonce?.let { query ->
                                val rows = Regex("FLOE_SOFTWARE:$query:([a-z0-9]+):(missing|[0-9]+)")
                                    .findAll(received).mapNotNull { match ->
                                        val app = match.groupValues[1]
                                        if (app !in LinuxDesktopCommands.applications) null else LinuxSoftwarePackage(
                                            app, match.groupValues[2] != "missing", match.groupValues[2].toLongOrNull())
                                    }.associateBy { it.application }.values.toList()
                                if (rows.isNotEmpty()) mutable.value = state.value.copy(software = rows)
                            }
                            val completion = when {
                                received.contains("FLOE_INSTALLED:$softwareNonce") -> "installed"
                                received.contains("FLOE_REMOVED:$softwareNonce") -> "removed"
                                received.contains("FLOE_CACHE_CLEANED:$softwareNonce") -> "cache-cleaned"
                                else -> null
                            }
                            if (completion != null && state.value.softwareOperation != null) {
                                mutable.value = state.value.copy(softwareOperation = null)
                            }
                            if (received.contains("FLOE_REMOVE_FAILED:$softwareNonce") || received.contains("FLOE_CACHE_FAILED:$softwareNonce") || received.contains("FLOE_INSTALL_FAILED:$softwareNonce"))
                                mutable.value = state.value.copy(softwareOperation = null, failure = "software_operation_failed")
                            Regex("FLOE_MISSING:([a-z0-9]+)[\r\n]").find(received)?.let { missing ->
                                mutable.value = state.value.copy(failure = "software_unavailable")
                                received.delete(missing.range.first, missing.range.last + 1)
                            }
                        }
                    }
                    val display = random.nextInt(200) + 10
                    displayNumber = display
                    val port = 5900 + display
                    terminal.transportForTab(token).write(LinuxDesktopCommands.launch(nonce, display,
                        if (desktop) 1600 else 960, if (desktop) 1000 else 1280, install, desktop, aptSource()).toByteArray())
                    stage = "guest_components"
                    withTimeout(if (install) 20 * 60_000L else 30_000L) { read.await() }
                    checkLive()
                    terminal.transportForTab(token).write(password + byteArrayOf(10))
                    stage = "guest_display"
                    withTimeout(30_000) { ready.await() }
                    checkLive()
                    // Reuse the existing Android local-network permission broker.
                    val network = CompletableDeferred<Unit>()
                    stage = "local_network"
                    withContext(Dispatchers.Main) {
                        host.integrations.localNetwork.runExplicitAction(
                            ownerID = "linux-desktop-$nonce", endpoint = "vnc://127.0.0.1:$port",
                            isCurrent = { live() }, onDenied = { network.completeExceptionally(IllegalStateException("network_permission")) },
                            dispatch = { network.complete(Unit) })
                    }
                    withTimeout(120_000) { network.await() }
                    checkLive()
                    stage = "vnc_profile"
                    val detail = vncClient.profileSaveVNCOnly(C05VncProfileDraft(null, "Linux", "linux",
                        listOf(C05VncEndpointDraft(null, "Linux", "direct", "127.0.0.1", port, credential))), owner)
                    profileID = detail.summary.id
                    endpointID = detail.vncEndpoints.firstOrNull()?.id
                    stage = "vnc_connect"
                    val session = vncClient.connect(detail.summary.id, detail.vncEndpoints.firstOrNull()?.id, null, owner)
                    vncID = session.id
                    // Viewer visibility is owned exclusively by the viewer attach
                    // lifecycle (setVisible). The sheet already marked itself visible
                    // before Start was pressed; if it was dismissed while this start
                    // was in flight, forcing visible=true here would keep streaming
                    // frames and input for a background GUI nobody is watching.
                    val lane = C05VNCInputLane(
                        sink = { events ->
                            try { checkLive(); vncClient.input(session.id, events, owner) }
                            catch (_: Exception) { mutable.value = state.value.copy(failure = "input_failed") }
                            Unit
                        },
                        onIssue = { mutable.value = state.value.copy(failure = "input_failed") })
                    input = lane
                    inputJob = scope.launch(Dispatchers.IO) { lane.run() }
                    mutable.value = state.value.copy(phase = "running", vnc = presentation(session, null), failure = null)
                    frames = viewerFramesLane(session.id, owner)
                    refreshSoftware()
                    // Launch only for this new owned session, after its control
                    // channel is ready. Reopening a view never launches again.
                    application(initialApplication, false)
                } finally { password.fill(0) }
            } catch (timeout: TimeoutCancellationException) {
                android.util.Log.w("FloeLinuxDesktop", "start_failed stage=$stage code=timeout")
                if (!cleanup()) return@withLock
                mutable.value = state.value.copy(phase = "failed", vnc = null, failure = "desktop_start_failed",
                    failureStage = stage, failureCode = "timeout")
            } catch (cancelled: CancellationException) {
                if (!stopped) {
                    if (cancelled is DesktopRuntimeLost) finishLostRuntime() else cleanup()
                }
                throw cancelled
            }
            catch (failure: Exception) {
                // Codes and the fixed stage are safe diagnostics; exception messages,
                // guest output, paths and credentials must never enter Android logs.
                val code = when (failure) {
                    is LinuxDesktopStartupProtocol.Failure -> "guest_exit_${failure.exitCode}"
                    is G04WorkspaceBridgeClient.Failure -> failure.code
                    is C05RemoteFailure -> failure.code
                    else -> failure.javaClass.simpleName
                }.takeIf { it.matches(Regex("[A-Za-z0-9_]{1,80}")) } ?: "unknown"
                val failedStage = (failure as? LinuxDesktopStartupProtocol.Failure)?.stage ?: stage
                android.util.Log.w("FloeLinuxDesktop", "start_failed stage=$failedStage code=$code")
                if (!cleanup()) return@withLock
                mutable.value = state.value.copy(phase = "failed", vnc = null, failure = "desktop_start_failed",
                    failureStage = failedStage, failureCode = code)
            }
        } }
    }

    private fun live() = !stopped && host.nativeRootEpoch() == epoch
    private fun checkLive() { check(live()) }
    /** Read-only facts for the exact environment already resolved by Core.
     * Publishing DISPLAY never grants authority to a different workspace.
     * The context remains available while the viewer lane is merely hidden or
     * in the proven viewer_disconnected state (the guest control channel still
     * answers); it is withdrawn only for a session the host could not prove. */
    fun environmentMetadata(environmentID: String): org.json.JSONObject? {
        val current = state.value
        if (!live() || current.phase != "running" ||
            current.environmentID != environmentID) return null
        val session = terminalID?.let { host.workspaceTerminal?.snapshotFor(it) } ?: return null
        if (session.environmentID != environmentID ||
            !session.workspaceID.equals(current.workspaceID, ignoreCase = true)) return null
        val display = displayNumber ?: return null
        return org.json.JSONObject().put("display", ":$display")
            .put("mode", if (current.desktop) "desktop" else "singleApplication")
            .put("width", if (current.desktop) 1600 else 960)
            .put("height", if (current.desktop) 1000 else 1280)
            .put("workspaceID", session.workspaceID)
            .put("runtimeGeneration", session.runtimeGeneration)
    }
    fun setVisible(value: Boolean) {
        visible = value
        if (!value) releaseInput() else requestViewerReconnect()
    }
    fun input(event: C05VncInput) { if (live() && state.value.phase == "running") input?.offer(event) }
    fun releaseInput() {
        val id = vncID ?: return
        val owner = remoteOwner ?: return
        scope.launch(Dispatchers.IO) { runCatching { vncClient.releaseAll(id, owner) } }
    }
    fun refreshSoftware() {
        if (!live() || state.value.phase != "running") return
        val token = terminalID ?: return
        val nonce = UUID.randomUUID().toString().replace("-", "")
        inventoryNonce = nonce
        host.workspaceTerminal?.transportForTab(token)?.write("inventory:$nonce\n".toByteArray())
    }
    fun application(name: String, install: Boolean) {
        if (!live() || state.value.phase != "running" || state.value.softwareOperation != null) return
        val token = terminalID ?: return
        val nonce = UUID.randomUUID().toString().replace("-", "")
        val admittedEpoch = epoch
        softwareNonce = if (install) nonce else null
        mutable.value = state.value.copy(failure = null, packages = null, recoveredDownload = false)
        mutable.value = state.value.copy(softwareOperation = "${if (install) "install" else "launch"}:$name")
        val operationID = UUID.randomUUID().toString()
        val operation = scope.launch(Dispatchers.IO, start = CoroutineStart.LAZY) {
            try {
                awaitControl(token)
                if (install) {
                    checkNotNull(host.workspaceTerminal).transportForTab(token)
                        .write(LinuxDesktopCommands.application(name, true, nonce, aptSource()))
                    refreshSoftware()
                } else {
                    val answer = commandReply(token, nonce,
                        LinuxDesktopCommands.application(name, false, nonce))
                    requireStarted(answer)
                    if (live() && epoch == admittedEpoch && terminalID == token)
                        mutable.value = state.value.copy(softwareOperation = null, lastStartedApplication = name)
                }
            } catch (timeout: TimeoutCancellationException) {
                if (epoch == admittedEpoch && terminalID == token)
                    mutable.value = state.value.copy(softwareOperation = null, failure = "software_operation_failed")
                reportOperationFailure("application", timeout)
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (live() && epoch == admittedEpoch && terminalID == token) {
                    val missing = failure is CommandFailure && failure.code == "application_missing"
                    mutable.value = state.value.copy(softwareOperation = null,
                        failure = if (missing) "software_unavailable" else "software_operation_failed")
                }
                reportOperationFailure("application", failure)
            } finally { fileOpens.remove(operationID) }
        }
        fileOpens[operationID] = operation
        operation.start()
    }

    private suspend fun commandReply(token: String, nonce: String, bytes: ByteArray,
        replyTimeoutMillis: Long = 15_000): String {
        val admittedEpoch = epoch
        check(live() && terminalID == token)
        val ack = CompletableDeferred<String>()
        controlAcks[nonce] = ack
        try {
            checkNotNull(host.workspaceTerminal).transportForTab(token).write(bytes)
            val answer = withTimeout(replyTimeoutMillis) { ack.await() }
            check(live() && epoch == admittedEpoch && terminalID == token)
            return answer
        } finally { controlAcks.remove(nonce) }
    }

    /**
     * Authoritative guest-life proof: the SAME fenced control channel already
     * used for launches and pings. The retained launcher answers PONG only
     * while its display server and window manager children remain alive.
     */
    private suspend fun controlSessionAlive(token: String): Boolean {
        val nonce = UUID.randomUUID().toString().replace("-", "")
        return try {
            commandReply(token, nonce, "ping:$nonce\n".toByteArray(), replyTimeoutMillis = 5_000) == "pong"
        } catch (_: TimeoutCancellationException) { false }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { false }
    }

    /**
     * One closed classification for every viewer-lane loss (status closed/failed
     * or a transport exception). A proven guest keeps the running session, its
     * DISPLAY context for CLI work and all running-gated operations; the viewer
     * lane alone is marked failed. Without proof the existing session failure
     * and its recovery (explicit stop/Start) stay exactly as before.
     */
    private suspend fun handleViewerLoss(sessionID: String, stage: String, code: String, laneState: String) {
        if (LinuxDesktopViewerRecovery.onViewerLoss(live(), vncID == sessionID,
                state.value.phase, controlProvedAlive = false) == LinuxDesktopViewerRecovery.Loss.ignore) return
        val token = terminalID ?: return
        val proved = try { controlSessionAlive(token) } catch (_: CancellationException) { return }
        // The probe suspended: a stop, a root regeneration or a newer lane may
        // have taken ownership in the meantime. Re-fence before writing.
        val disposition = LinuxDesktopViewerRecovery.onViewerLoss(live(), vncID == sessionID,
            state.value.phase, proved)
        if (disposition != LinuxDesktopViewerRecovery.Loss.ignore) {
            android.util.Log.w("FloeLinuxDesktop", "viewer_loss stage=$stage code=$code proved=$proved")
        }
        when (disposition) {
            LinuxDesktopViewerRecovery.Loss.ignore -> return
            LinuxDesktopViewerRecovery.Loss.viewerDisconnected -> {
                // The lane is gone: stop offering input against a dead session so
                // a stray input failure cannot overwrite the bounded diagnostic.
                input?.close(); input = null
                inputJob?.cancel(); inputJob = null
                mutable.value = state.value.copy(vnc = state.value.vnc?.copy(state = laneState),
                    failure = LinuxDesktopViewerRecovery.viewerFailure,
                    failureStage = stage, failureCode = code)
                // Retry only on an explicit viewer reopen/foreground edge.
                // A repeatedly failing new lane must not create a retry loop.
            }
            LinuxDesktopViewerRecovery.Loss.sessionFailed -> {
                mutable.value = state.value.copy(phase = "failed",
                    vnc = state.value.vnc?.copy(state = laneState),
                    failure = LinuxDesktopViewerRecovery.sessionFailure,
                    failureStage = stage, failureCode = code)
            }
        }
    }

    private fun viewerFramesLane(sessionID: String, owner: C05RemoteOwner): Job =
        scope.launch(Dispatchers.IO) {
            try { readFrames(sessionID, owner) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) { handleViewerLoss(sessionID, "frames", diagnosticCode(failure), "failed") }
        }

    /** Single-flight bounded reattachment of the viewer to the SAME live display. */
    private fun requestViewerReconnect() {
        if (!LinuxDesktopViewerRecovery.shouldReconnect(visible, state.value.phase, state.value.failure)) return
        if (!reconnecting.compareAndSet(false, true)) return
        scope.launch(Dispatchers.IO) {
            try { serial.withLock { reconnectViewerLocked() } }
            finally { reconnecting.set(false) }
        }
    }

    /**
     * Reconnect never creates a second environment, terminal tab, profile or
     * credential: it retires only the dead client session and reconnects the
     * existing owned profile to the same loopback display under the same
     * epoch/task fence. A failed attempt keeps the honest viewer_disconnected
     * state for the next reopen edge; nothing is claimed as reconnected.
     */
    private suspend fun reconnectViewerLocked() {
        val owner = remoteOwner ?: return
        val profile = profileID ?: return
        if (!live() || state.value.phase != "running" ||
            state.value.failure != LinuxDesktopViewerRecovery.viewerFailure) return
        val old = vncID
        val admittedEpoch = epoch
        runCatching { old?.let { vncClient.close(it, owner) } }
        val session = try { vncClient.connect(profile, endpointID, null, owner) }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            if (live() && vncID == old) mutable.value = state.value.copy(
                failure = LinuxDesktopViewerRecovery.viewerFailure,
                failureStage = "reconnect", failureCode = diagnosticCode(failure))
            return
        }
        if (!live() || epoch != admittedEpoch || vncID != old) {
            // Ownership moved while connecting: retire the unadopted session and
            // leave the retained (or newer) lane untouched.
            runCatching { vncClient.close(session.id, owner) }
            return
        }
        vncID = session.id
        val lane = C05VNCInputLane(
            sink = { events ->
                try { checkLive(); vncClient.input(session.id, events, owner) }
                catch (_: Exception) { mutable.value = state.value.copy(failure = "input_failed") }
                Unit
            },
            onIssue = { mutable.value = state.value.copy(failure = "input_failed") })
        input?.close()
        input = lane
        inputJob?.cancel()
        inputJob = scope.launch(Dispatchers.IO) { lane.run() }
        mutable.value = state.value.copy(vnc = presentation(session, null), failure = null,
            failureStage = null, failureCode = null)
        frames?.cancel()
        frames = viewerFramesLane(session.id, owner)
    }

    private fun diagnosticCode(failure: Exception): String =
        when (failure) {
            is CommandFailure -> failure.code
            is LinuxDesktopFileBridge.Failure -> failure.code
            is G04WorkspaceBridgeClient.Failure -> failure.code
            is C05RemoteFailure -> failure.code
            else -> failure.javaClass.simpleName
        }.takeIf { it.matches(Regex("[A-Za-z0-9_]{1,80}")) } ?: "unknown"

    private suspend fun awaitControl(token: String) {
        val nonce = UUID.randomUUID().toString().replace("-", "")
        try {
            check(commandReply(token, nonce, "ping:$nonce\n".toByteArray()) == "pong")
        } catch (_: TimeoutCancellationException) { throw CommandFailure("control_timeout") }
    }

    private fun requireStarted(answer: String) {
        if (answer != "started") throw CommandFailure("application_$answer")
    }
    fun uninstallSoftware(name: String) {
        require(name in LinuxDesktopCommands.applications)
        if (!live() || state.value.phase != "running" || state.value.softwareOperation != null) return
        val token = terminalID ?: return
        val nonce = UUID.randomUUID().toString().replace("-", "")
        softwareNonce = nonce
        mutable.value = state.value.copy(softwareOperation = "remove:$name", packages = null, failure = null)
        host.workspaceTerminal?.transportForTab(token)?.write("uninstall:$name:$nonce\n".toByteArray())
        refreshSoftware()
    }
    fun cleanSoftwareCache() {
        if (!live() || state.value.phase != "running" || state.value.softwareOperation != null) return
        val token = terminalID ?: return
        val nonce = UUID.randomUUID().toString().replace("-", "")
        softwareNonce = nonce
        mutable.value = state.value.copy(softwareOperation = "clean-cache", packages = null, failure = null)
        host.workspaceTerminal?.transportForTab(token)?.write("clean-cache:$nonce\n".toByteArray())
        refreshSoftware()
    }
    fun openFile(application: String, logicalPath: String, taskID: String, workspaceID: String) {
        require(application in LinuxDesktopCommands.applications)
        require(com.floe.android.host.externaledit.ExternalEditPolicy.validPath(logicalPath))
        if (fileOpens.isNotEmpty() || state.value.softwareOperation != null) return
        check(live() && state.value.phase == "running")
        check(state.value.workspaceID.equals(workspaceID, ignoreCase = true))
        check(state.value.softwareOperation == null)
        val token = terminalID ?: return
        val ownerTask = state.value.taskID ?: return
        val workspace = state.value.workspaceID ?: return
        val terminal = host.workspaceTerminal ?: return
        val admittedEpoch = epoch
        val operationID = UUID.randomUUID().toString()
        val opening = scope.launch(Dispatchers.IO, start = CoroutineStart.LAZY) {
            try {
                awaitControl(token)
                val caller = G04WorkspaceBridgeClient.bindExisting(host, taskID) {
                    live() && epoch == admittedEpoch && terminalID == token
                }
                check(caller.workspaceID.equals(workspaceID, ignoreCase = true))
                // The display may be reused by another task in this project.
                // File authority belongs to this caller; guest reads keep the
                // original PTY owner and its real session/generation fence.
                val row = host.externalEdits.prepareLinux(ExternalEditOwner(taskID, workspace), logicalPath)
                val path = checkNotNull(row.linuxWorkingPath)
                val nonce = UUID.randomUUID().toString().replace("-", "")
                fun encoded(value: String) = java.util.Base64.getEncoder().encodeToString(value.toByteArray(Charsets.UTF_8))
                val ack = CompletableDeferred<Boolean>()
                editAcks[nonce] = ack
                val created = try {
                    terminal.transportForTab(token).write("edit:$application:${encoded(logicalPath)}:${encoded(path)}:$nonce\n".toByteArray())
                    withTimeout(15_000) { ack.await() }
                } finally { editAcks.remove(nonce) }
                check(live() && epoch == admittedEpoch && terminalID == token)
                val metadata = checkNotNull(terminal.snapshotFor(token))
                val bridge = LinuxDesktopFileBridge(terminal, ownerTask, token, metadata.runtimeGeneration) {
                    host.nativeRootEpoch() == admittedEpoch && epoch == admittedEpoch && terminalID == token
                }
                var revision: String? = null
                if (created) {
                    // Verify the new guest working copy against the retained original
                    // before accepting its first revision as an editable baseline.
                    check(host.externalEdits.receiveLinuxSnapshot(row.id) { destination ->
                        revision = bridge.copy(path, destination, row.baselineSHA256)
                    })
                }
                check(live() && epoch == admittedEpoch && terminalID == token)
                editReaders[row.id] = { destination -> bridge.copy(path, destination) }
                val launchNonce = UUID.randomUUID().toString().replace("-", "")
                requireStarted(commandReply(token, launchNonce,
                    "open:$application:${encoded(path)}:$launchNonce\n".toByteArray()))
                mutable.value = state.value.copy(lastStartedApplication = application)
                editWatchers.remove(row.id)?.cancelAndJoin()
                editWatchers[row.id] = scope.launch(Dispatchers.IO) {
                    while (isActive && live() && epoch == admittedEpoch && terminalID == token) {
                        try {
                            val next = bridge.probe(path)
                            if (next.fileRevision != revision) {
                                var copied: String? = null
                                val accepted = host.externalEdits.receiveLinuxSnapshot(row.id) { destination ->
                                    copied = bridge.copy(path, destination)
                                }
                                if (accepted) revision = copied
                                else mutable.value = state.value.copy(failure = "save_conflict")
                            }
                        } catch (cancelled: CancellationException) { throw cancelled }
                        catch (failure: Exception) {
                            reportOperationFailure("watch", failure)
                            mutable.value = state.value.copy(failure = "file_return_failed")
                        }
                        delay(2_000)
                    }
                }
            } catch (timeout: TimeoutCancellationException) {
                reportOperationFailure("open", timeout)
                if (epoch == admittedEpoch && terminalID == token)
                    mutable.value = state.value.copy(failure = "file_return_failed")
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                reportOperationFailure("open", failure)
                mutable.value = state.value.copy(failure = "file_return_failed")
            }
            finally { fileOpens.remove(operationID) }
        }
        fileOpens[operationID] = opening
        opening.start()
    }
    fun stop() {
        val stoppingTask = task
        stopped = true
        stoppingTask?.cancel()
        scope.launch(Dispatchers.IO) { serial.withLock {
            // A later start performs its own old-session drain. A queued stop
            // from the previous request must not close that new session.
            if (task !== stoppingTask) return@withLock
            if (cleanup()) mutable.value = LinuxDesktopState()
        } }
    }
    suspend fun stopAndJoin(): Boolean {
        stopped = true
        task?.cancelAndJoin()
        return serial.withLock {
            val closed = cleanup()
            if (closed) mutable.value = LinuxDesktopState()
            closed
        }
    }

    private suspend fun cleanup(): Boolean = withContext(NonCancellable + Dispatchers.IO) {
        val previous = runtime
        runtime = null
        previous?.onPeerLost = null
        previous?.close()
        val opening = fileOpens.values.toList()
        fileOpens.clear()
        opening.forEach { it.cancel() }; opening.forEach { it.join() }
        val watching = editWatchers.values.toList()
        editWatchers.clear()
        watching.forEach { it.cancel() }; watching.forEach { it.join() }
        // Persist the latest actually saved editor bytes before closing its PTY.
        // A failed transfer keeps the real session/recovery files instead of
        // claiming success and destroying the only newest copy.
        try {
            withTimeout(120_000) {
                for ((id, reader) in editReaders) {
                    // On a retry after successful PTY closure, only the durable
                    // settlement remains; its live file API is already gone.
                    if (terminalID == null) break
                    if (!host.externalEdits.hasActiveLinuxEdit(id)) continue
                    check(host.externalEdits.receiveLinuxSnapshot(id) { reader(it) })
                }
            }
        } catch (failure: Exception) {
            reportOperationFailure("stop", failure)
            mutable.value = state.value.copy(phase = "save_pending", failure = "file_return_failed")
            return@withContext false
        }
        inventoryNonce = null
        softwareNonce = null
        frames?.cancelAndJoin(); frames = null
        editAcks.values.forEach { it.cancel() }; editAcks.clear()
        controlAcks.values.forEach { it.cancel() }; controlAcks.clear()
        input?.close(); input = null
        inputJob?.cancelAndJoin(); inputJob = null
        outputClose?.invoke(); outputClose = null
        var closeStage = "vnc"
        try {
            val owner = remoteOwner
            if (owner != null) {
                vncID?.let { id ->
                    // Native close releases held input and is idempotent even
                    // after the session has already disappeared. A separate
                    // releaseAll refuses a retired session and blocks cleanup.
                    check(vncClient.close(id, owner).complete)
                    vncID = null
                    endpointID = null
                }
                closeStage = "profile"
                profileID?.let { id ->
                    val deleted = runCatching { profiles.profileDelete(id, owner).deleted }.getOrDefault(false)
                    check(deleted || profiles.profileList(owner).none { it.id == id })
                    profileID = null
                }
                closeStage = "credential"
                credential?.let { vncClient.credentialDelete(it, owner); credential = null }
            }
            remoteOwner = null
            closeStage = "terminal"
            terminalID?.let { token ->
                check(host.workspaceTerminal?.closeTab(token) is TerminalActionReply.Success)
                terminalID = null
            }
            closeStage = "edits"
            for (id in editReaders.keys) host.externalEdits.finishLinuxAfterStop(id)
            editReaders.clear()
            true
        } catch (failure: Exception) {
            reportOperationFailure("close_$closeStage", failure)
            mutable.value = state.value.copy(phase = "close_pending", failure = "desktop_stop_pending")
            false
        }
    }

    private fun reportOperationFailure(stage: String, failure: Exception) {
        val code = diagnosticCode(failure)
        mutable.value = state.value.copy(failureStage = stage, failureCode = code)
        android.util.Log.w("FloeLinuxDesktop", "operation_failed stage=$stage code=$code")
    }

    private suspend fun readFrames(sessionID: String, owner: C05RemoteOwner) {
        while (currentCoroutineContext().isActive && live() && vncID == sessionID) {
            if (!visible) { delay(250); continue }
            val session = vncClient.status(sessionID, owner)
            if (!live() || vncID != sessionID) return
            if (session.state in setOf("closed", "failed")) {
                val safeCode = Regex("[A-Za-z0-9_]{1,80}")
                handleViewerLoss(sessionID,
                    session.failure?.stage?.takeIf { it.matches(safeCode) } ?: "frame_status",
                    session.failure?.code?.takeIf { it.matches(safeCode) } ?: "session_${session.state}",
                    session.state)
                return
            }
            val meta = C05VNCVideoNative.acquireFrame(epoch, owner.token, sessionID)
            if (meta == null) { delay(40); continue }
            try {
                if (meta.revision == state.value.vnc?.revision && state.value.vnc?.bitmap != null) { delay(40); continue }
                val bytes = ByteArray(meta.byteCount)
                var offset = 0
                while (offset < bytes.size) {
                    checkLive()
                    val read = C05VNCVideoNative.read(epoch, meta.leaseID, offset.toLong(), bytes, offset,
                        minOf(C05_VNC_MAX_PAGE_BYTES, bytes.size - offset))
                    check(read > 0); offset += read
                }
                withContext(Dispatchers.Main) {
                    if (!live() || vncID != sessionID) return@withContext
                    val bitmap = state.value.vnc?.bitmap?.takeIf {
                        !it.isRecycled && it.width == meta.width && it.height == meta.height
                    } ?: Bitmap.createBitmap(meta.width, meta.height, Bitmap.Config.ARGB_8888)
                    bitmap.copyPixelsFromBuffer(ByteBuffer.wrap(bytes))
                    mutable.value = state.value.copy(vnc = presentation(session, bitmap).copy(revision = meta.revision))
                }
            } finally { C05VNCVideoNative.releaseQuietly(epoch, meta.leaseID) }
            delay(40)
        }
    }

    private fun presentation(s: C05VncSession, bitmap: Bitmap?) = RemoteVncUi(s.id, s.profileID, s.endpointID,
        "Linux", s.host, s.port, s.transport, s.state, s.width, s.height, s.frameRevision, s.frameBytes,
        bitmap, null, null, 0.0, s.sshSessionID, s.tunnelID)
}
