// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import com.floe.android.core.devicelink.DeviceHistoryAttachmentSource
import com.floe.android.core.devicelink.DeviceHistoryCatalog
import com.floe.android.core.devicelink.DeviceHistoryOffer
import com.floe.android.core.devicelink.DeviceHistoryPage
import com.floe.android.core.devicelink.DeviceHistoryPagedSource
import com.floe.android.core.devicelink.DeviceHistoryPairingTicket
import com.floe.android.core.devicelink.DeviceHistorySync
import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import com.floe.android.core.devicelink.DeviceLinkAddressRecovery
import com.floe.android.core.devicelink.DeviceRemoteApproval
import com.floe.android.core.devicelink.DeviceRemoteApprovalDecision
import com.floe.android.core.devicelink.DeviceRemoteApprovalReceipt
import com.floe.android.core.devicelink.DeviceRemoteControlClient
import com.floe.android.core.devicelink.DeviceRemoteControlRequest
import com.floe.android.core.devicelink.DeviceRemoteControlResponse
import com.floe.android.core.devicelink.DeviceRemoteQuestion
import com.floe.android.core.devicelink.DeviceRemoteQuestionAnswer
import com.floe.android.core.devicelink.DeviceRemoteQuestionItem
import com.floe.android.core.devicelink.DeviceRemoteQuestionReceipt
import com.floe.android.core.devicelink.DeviceRemoteSteerReceipt
import com.floe.android.core.devicelink.DeviceRemoteStopReceipt
import com.floe.android.core.devicelink.DeviceRemoteTaskDetail
import com.floe.android.core.devicelink.DeviceRemoteTaskPage
import com.floe.android.core.devicelink.DeviceWorkspaceConvergence
import com.floe.android.core.devicelink.DeviceWorkspaceReceipt
import com.floe.android.core.devicelink.FloeDeviceLink
import com.floe.android.core.devicelink.FloeDeviceLinkAddress
import com.floe.android.core.devicelink.FloeDeviceLinkException
import com.floe.android.core.devicelink.FloeDeviceLinkIdentity
import com.floe.android.core.devicelink.FloeDeviceLinkRelay
import com.floe.android.credentials.AndroidKeystoreCredentialStore
import com.floe.android.host.paireddraft.FilePairedDraftStore
import com.floe.android.host.paireddraft.PairedDraftGateway
import com.floe.android.host.paireddraft.PairedDraftStore
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout

internal interface DeviceHistoryLocalStore {
    suspend fun localOffers(epoch: Long): List<DeviceHistoryOffer>
    suspend fun exportHistory(epoch: Long, taskId: UUID, version: Int): ByteArray
    suspend fun importHistory(epoch: Long, taskId: UUID, bytes: ByteArray, version: Int): Int
    suspend fun storedCursor(epoch: Long, peerId: String, taskId: UUID): String?
    suspend fun exportPage(epoch: Long, taskId: UUID, after: String?, through: Long?, version: Int): DeviceHistoryPage
    suspend fun importPage(epoch: Long, peerId: String, taskId: UUID, page: DeviceHistoryPage, version: Int): Int
}

internal enum class DeviceHistoryStatus {
    IDLE, READY, START_FAILED, SETTINGS_FAILED, TRANSFER_FAILED, CONFLICT,
    BUSY_TASK, INCOMPATIBLE, INVALID_RELAY, RELAY_PENDING, RELAY_REQUIRED, IMPORT_UNCONFIRMED,
    CURSOR_EXPIRED, NO_LONGER_SHARED, RECEIVED, RECEIVE_PAUSED, ATTACHMENTS_PENDING,
    WORKSPACE_RECEIVED, WORKSPACE_PAUSED, WORKSPACE_UNAVAILABLE, WORKSPACE_TOO_LARGE,
    PEER_ADDRESS_UPDATED, PEER_ADDRESS_UNCHANGED, PEER_IDENTITY_MISMATCH, PEER_ADDRESS_MISSING
}

internal class DeviceHistoryLocalFailure(val status: DeviceHistoryStatus) : IllegalStateException()

internal data class DeviceHistorySyncState(
    val preferences: DeviceHistoryPreferences = DeviceHistoryPreferences(),
    val storeReady: Boolean = false,
    val busy: Boolean = false,
    val status: DeviceHistoryStatus = DeviceHistoryStatus.IDLE,
    val fingerprint: String? = null,
    val pairingCode: String? = null,
    val viewedPeer: String? = null,
    val localOffers: List<DeviceHistoryOffer> = emptyList(),
    val remoteOffers: List<DeviceHistoryOffer>? = null,
    val remoteHistoryPages: Boolean = false,
    /** Whether the viewed peer serves verified attachment bytes. */
    val remoteAttachmentTransfer: Boolean = false,
    val historyReceived: Boolean = false,
    val importedMessages: Int = 0,
    val importedPages: Int = 0,
    /** Whether the v2 attachment phase ran in this receive. */
    val attachmentPhaseRan: Boolean = false,
    /** Original user attachments verified, stored, and bound in this receive. */
    val restoredAttachments: Int = 0,
    /** Attachments rejected or failed in this receive; a later receive retries them. */
    val failedAttachments: Int = 0,
    /** Valid attachments not attempted in this pass (item cap, byte budget, or mid-phase stop). */
    val deferredAttachments: Int = 0,
    /** The local pending-attachment query failed; the user can sync again to retry. */
    val attachmentQueryFailed: Boolean = false,
    /** The peer stopped sharing attachments mid-phase (notShared). */
    val attachmentsRevoked: Boolean = false,
    /** The attachment phase stopped early because authorization vanished or the peer disconnected. */
    val attachmentsInterrupted: Boolean = false,
    val receivingWorkspace: Boolean = false,
    val receiveStage: DeviceHistoryReceiveStage = DeviceHistoryReceiveStage.NONE,
    val workspaceHistoryReceived: Boolean = false,
    val workspaceReceipt: DeviceWorkspaceReceipt? = null,
) {
    /** True when any active receive (text-only or combined) can be stopped by the user. */
    val receiving: Boolean get() = receiveStage != DeviceHistoryReceiveStage.NONE

    /** True when the attachment phase left missing, failed, deferred or unqueried items. */
    val attachmentsUnresolved: Boolean
        get() = attachmentPhaseRan && (attachmentQueryFailed || attachmentsInterrupted ||
            failedAttachments > 0 || deferredAttachments > 0)
}

/**
 * One open attachment byte ticket per authenticated serving session and
 * attachment. The wire reads 384 KiB segments; reopening the verified ticket
 * per segment would reload and re-verify up to 32 MiB each time. The ticket
 * stays open for the session, is replaced on (epoch, task, attachment)
 * mismatch, and is closed on revocation failures and every terminal path.
 * Ticket lookup, read and close share one lock because the serving session is
 * shared by concurrent peer connections; a ticket can never be closed by a
 * second peer while the first peer is reading it.
 */
internal class AttachmentTicketSession(
    private val store: DeviceHistoryAttachmentStore,
    private val epoch: Long,
) {
    private data class Held(val task: UUID, val attachment: UUID, val ticket: Long)

    private val lock = Mutex()
    private var held: Held? = null
    private var closed = false

    suspend fun read(task: UUID, attachment: UUID, offset: Long, count: Int): ByteArray {
        if (offset < 0 || count <= 0 || count > SEGMENT) {
            throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
        }
        return lock.withLock {
            if (closed) throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
            try {
                val current = held
                val ticket = if (current == null || current.task != task || current.attachment != attachment) {
                    current?.let { store.attachmentClose(it.ticket) }
                    val opened = store.attachmentOpen(epoch, task, attachment)
                    Held(task, attachment, opened).also { held = it }.ticket
                } else {
                    current.ticket
                }
                store.attachmentRead(ticket, offset, count)
            } catch (failure: Exception) {
                // Revocation or I/O failure: drop and close the cached ticket
                // so the next segment re-opens (and re-authorizes) instead of
                // reusing stale bytes.
                held?.let { store.attachmentClose(it.ticket) }
                held = null
                throw failure
            }
        }
    }

    suspend fun close() {
        lock.withLock {
            closed = true
            held?.let { store.attachmentClose(it.ticket) }
            held = null
        }
    }

    private companion object {
        const val SEGMENT = 384 * 1024
    }
}

/** App-process owner. A view can close without retiring the negotiated listener. */
internal class DeviceHistorySyncHost(
    context: Context,
    private val scope: CoroutineScope,
    private val local: DeviceHistoryLocalStore,
    editors: () -> com.floe.android.host.G04WorkspaceEditorController?,
    private val onImport: (Long, UUID) -> Unit,
) : DeviceRemoteTaskGateway, PairedDraftGateway {
    private val context = context.applicationContext
    private val settings = DeviceHistoryPreferenceStore(this.context)
    private val draftJournal: PairedDraftStore by lazy {
        FilePairedDraftStore(java.io.File(this.context.noBackupFilesDir, "paired-drafts"))
    }
    private val workspaces = AndroidDeviceWorkspaceStore(this.context, editors)
    private val keys = AndroidKeystoreCredentialStore(this.context, "device-history")
    private val bridge = AndroidHostBridgeClient()
    private val requestedEpoch = AtomicLong()
    private val action = AtomicReference<Job?>()
    private val serial = Mutex()
    private val mutable = MutableStateFlow(DeviceHistorySyncState())
    val state = mutable.asStateFlow()

    private data class Active(
        val epoch: Long,
        val generation: Long,
        val link: FloeDeviceLink,
        val sync: DeviceHistorySync,
        val usesRelay: Boolean,
    )
    @Volatile private var preferences: DeviceHistoryPreferences? = null
    @Volatile private var active: Active? = null
    @Volatile private var generation = 0L
    /** Serializes AtomicFile writes with background same-identity hint persistence. */
    private val preferenceWriteLock = Any()
    /** Peer currently serving an interactive fetch/receive; background probes skip it. */
    private val interactivePeerLock = Any()
    private var interactivePeer: String? = null
    private var directPathJob: Job? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    @Volatile private var networkLostSinceProbe = false
    @Volatile private var lastNetworkHosts: Set<String>? = null
    /** Ledger of the in-flight receive; only touched under [serial]. */
    private var receiveTracker: DeviceHistoryReceiveTracker? = null
    /** Closed on every stop; one attachment ticket cache per serving build. */
    private var attachmentSession: AttachmentTicketSession? = null

    private data class RemoteClientEntry(
        val epoch: Long,
        val generation: Long,
        val address: FloeDeviceLinkAddress,
        val token: Long,
        val client: DeviceRemoteControlClient,
    )
    /** Per-peer live remote-control clients, fenced by store epoch, endpoint generation and token. */
    private val remoteClientLock = Any()
    private val remoteClients = HashMap<String, RemoteClientEntry>()
    private var remoteClientTokenCounter = 0L

    /**
     * Proactively dials paired peers (v1 `offers` only) after restart or a
     * network change so remote peers can pull back immediately without a
     * relay. Never imports, mutates grants or blocks the interactive mutex.
     */
    private val peerRecovery = DevicePeerPathRecovery(
        scope = scope,
        dispatcher = Dispatchers.IO,
        targets = { targetGeneration ->
            val current = active
            val config = preferences
            if (current == null || current.generation != targetGeneration ||
                config == null || !config.enabled || requestedEpoch.get() != current.epoch
            ) {
                emptyList()
            } else {
                config.peers.map { it.address }
            }
        },
        isPeerBusy = { peerId ->
            synchronized(interactivePeerLock) { interactivePeer == peerId }
        },
        probe = { targetGeneration, savedAddress ->
            val current = active
            val config = preferences
            if (current == null || current.generation != targetGeneration ||
                requestedEpoch.get() != current.epoch
            ) {
                throw CancellationException("Device sync generation retired")
            }
            if (config?.enabled != true) {
                throw CancellationException("Device sync disabled")
            }
            // Never fall back to the pass snapshot when the peer was removed
            // after the snapshot was taken: a revoked pairing is not dialed and
            // is never reported as a reached path.
            val latest = config.peers.firstOrNull { it.id == savedAddress.endpointId }?.address
                ?: throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
            current.sync.probe(latest)
        },
        onPass = { pass ->
            android.util.Log.i(
                "FloeDeviceSync",
                "pathRecovery attempted=${pass.attempted} reached=${pass.reached} " +
                    "transient=${pass.transientFailures} skipped=${pass.skipped} retry=${pass.willRetry}",
            )
        },
    )

    fun storeChanged(epoch: Long?) {
        val target = epoch?.takeIf { it > 0 } ?: 0L
        if (requestedEpoch.getAndSet(target) == target) return
        action.get()?.cancel()
        scope.launch(Dispatchers.IO) {
            serial.withLock {
                if (requestedEpoch.get() != target) return@withLock
                mutable.update { it.copy(storeReady = target > 0, busy = true) }
                try {
                    stop()
                    reload()
                    restart()
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: DeviceHistoryLocalFailure) {
                    show(failure.status)
                } catch (_: LinkageError) {
                    show(DeviceHistoryStatus.START_FAILED)
                } catch (_: Exception) {
                    show(DeviceHistoryStatus.START_FAILED)
                } finally {
                    mutable.update { it.copy(busy = false) }
                }
            }
        }
    }

    fun setEnabled(enabled: Boolean) = run {
        stop()
        save(requirePreferences().copy(enabled = enabled))
        restart()
    }

    private val routes = DeviceNetworkRoutes({ preferences }, ::isPaired)
    val members get() = routes.listings
    private val followJournal = DeviceFollowJournal(java.io.File(this.context.noBackupFilesDir, "remote-follow-plans"))
    private val taskJournal = DeviceTaskJournal(java.io.File(this.context.noBackupFilesDir, "remote-project-tasks"))

    fun setCenter(peerId: String, primary: Boolean, on: Boolean) = run {
        val current = requireActive()
        requiredPeer(peerId)
        val config = requirePreferences()
        val selected = peerId.takeIf { on }
        save(if (primary) config.copy(primary = selected, backup = config.backup?.takeUnless { it == selected })
            else config.copy(backup = selected, primary = config.primary?.takeUnless { it == selected }))
        routes.start(scope, current.link, current.sync)
    }

    private suspend fun <T> taskRequest(peerId: String,
        block: suspend (com.floe.android.core.devicelink.DeviceV2Session) -> T): T = withContext(Dispatchers.IO) {
        val current = requireActive()
        val peer = requiredPeer(peerId)
        withInteractivePeer(peerId) {
            routes.task(current.sync, current.link, peer.address,
                { active === current && isPaired(peerId) }, block)
        }
    }

    // Polling and a returning document picker must not apply directories out of order.
    private val projectReads = java.util.concurrent.ConcurrentHashMap<String, Mutex>()

    suspend fun projects(peerId: String) = withContext(Dispatchers.IO) {
        val current = requireActive()
        val id = com.floe.android.core.devicelink.deviceNetworkID(peerId)
        val lane = projectReads.getOrPut(id) { Mutex() }
        fun currentPeer() = active === current && isPaired(peerId) && projectReads[id] === lane
        fun retain(projects: List<com.floe.android.core.devicelink.DeviceProject>) = synchronized(taskJournal) {
            check(currentPeer())
            followJournal.retainWithTasks(peerId, projects) { taskJournal.retain(peerId, projects) }
        }
        lane.withLock {
            check(currentPeer())
            val available = try { taskRequest(peerId) { it.directory() } }
            catch (e: DeviceHistorySyncException) {
                // A directory change during the request can also yield NOT_SHARED.
                // Fence the old cards now. Only a confirmed list or unpair may prune IDs.
                if (e.error == DeviceHistorySyncError.NOT_SHARED) synchronized(taskJournal) {
                    if (currentPeer()) {
                        taskJournal.invalidate(peerId)
                        followJournal.forgetLive(peerId)
                    }
                }
                throw e
            }
            retain(available)
            check(currentPeer())
            available
        }
    }

    fun followReader(peerId: String, project: com.floe.android.core.devicelink.DeviceProject): DeviceFollowReader {
        val bound = active
        val id = com.floe.android.core.devicelink.deviceNetworkID(peerId)
        val lane = projectReads.getOrPut(id) { Mutex() }
        return DeviceFollowReader(peerId, project, followJournal,
            { active === bound && projectReads[id] === lane && isPaired(peerId) }, lane,
            { operation -> taskRequest(peerId, operation) })
    }

    // No client creation or I/O. Project and legacy task sheets must never share a draft.
    fun answerDraftScope(peerId: String, project: com.floe.android.core.devicelink.DeviceProject?): Pair<Long, Any>? {
        val current = active ?: return null
        if (!isPaired(peerId)) return null
        val binding = if (project != null) taskJournal.grantIdentity(peerId, project)
        else synchronized(remoteClientLock) {
            remoteClients[peerId]?.takeIf { it.generation == current.generation && it.epoch == current.epoch }?.token
        }
        return if (binding != null && active === current) current.generation to binding else null
    }

    fun projectTasks(peerId: String, project: com.floe.android.core.devicelink.DeviceProject): ProjectTaskGateway {
        val bound = active
        return ProjectTaskGateway(peerId, project, taskJournal,
            { active === bound && isPaired(peerId) }, { operation -> taskRequest(peerId, operation) })
    }

    fun setPublicRelay(enabled: Boolean) = run {
        val previous = requirePreferences()
        stop()
        save(previous.copy(publicRelay = enabled, customRelay = if (enabled) null else previous.customRelay))
        restart()
    }

    fun setCustomRelay(text: String) = run {
        val relay = try {
            DeviceHistoryPreferenceStore.validatedRelay(text)
        } catch (_: Exception) {
            throw DeviceHistoryLocalFailure(DeviceHistoryStatus.INVALID_RELAY)
        }
        stop()
        save(requirePreferences().copy(publicRelay = false, customRelay = relay))
        restart()
    }

    fun retry() = run {
        stop()
        reload()
        restart()
    }

    /**
     * Re-reads this device's pairing address without queueing behind a long
     * receive or silently dropping the tap on a busy mutex. A late result from
     * a retired endpoint is discarded by identity check in [readAddress].
     */
    fun refreshAddress() {
        val current = active
        if (current == null) {
            retry()
            return
        }
        scope.launch(Dispatchers.IO) {
            try {
                readAddress(current)
                if (active === current) peerRecovery.trigger(current.generation)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                if (active === current && !mutable.value.busy) {
                    show(DeviceHistoryStatus.TRANSFER_FAILED)
                }
            }
        }
    }

    /**
     * Updates only the reachability hints of an already-paired device from a
     * freshly copied same-identity ticket. Name and every conversation,
     * workspace and convergence grant stay intact; a mismatched fingerprint is
     * refused. When [connectAfter] is set, immediately lists remote offers to
     * confirm the refreshed route in the same serialized action.
     */
    fun refreshPeerAddress(
        peerId: String,
        ticket: DeviceHistoryPairingTicket,
        connectAfter: Boolean = false,
    ) = run {
        val current = requireActive()
        val previous = requirePreferences()
        val (next, result) = previous.refreshPeerAddress(peerId, ticket.address)
        when (result) {
            DevicePeerAddressRefresh.IDENTITY_MISMATCH ->
                throw DeviceHistoryLocalFailure(DeviceHistoryStatus.PEER_IDENTITY_MISMATCH)
            DevicePeerAddressRefresh.MISSING_ADDRESS ->
                throw DeviceHistoryLocalFailure(DeviceHistoryStatus.PEER_ADDRESS_MISSING)
            DevicePeerAddressRefresh.UNKNOWN_PEER ->
                throw DeviceHistoryLocalFailure(DeviceHistoryStatus.NO_LONGER_SHARED)
            DevicePeerAddressRefresh.UNCHANGED -> show(DeviceHistoryStatus.PEER_ADDRESS_UNCHANGED)
            DevicePeerAddressRefresh.UPDATED -> {
                replacePeers(previous, next.peers)
                show(DeviceHistoryStatus.PEER_ADDRESS_UPDATED)
            }
        }
        if (connectAfter) {
            val peer = requiredPeer(peerId)
            val catalog = withInteractivePeer(peerId) {
                withTimeout(FETCH_TIMEOUT_MILLIS) { current.sync.catalog(peer.address) }
            }
            ensureEpoch(current.epoch)
            mutable.update {
                if (it.viewedPeer == peerId) it.copy(
                    remoteOffers = catalog.offers,
                    remoteHistoryPages = catalog.historyPages,
                    remoteAttachmentTransfer = catalog.attachmentTransfer,
                    status = DeviceHistoryStatus.READY,
                ) else it
            }
        }
    }

    fun pair(ticket: DeviceHistoryPairingTicket, name: String) = run {
        val current = requireActive()
        val previous = requirePreferences()
        val label = name.trim().take(100)
        val id = ticket.address.endpointId
        require(label.isNotEmpty() && id != current.link.address().endpointId)
        // Re-pairing revokes the previous remote-control session immediately.
        closeRemoteClient(id)
        val saved = previous.peers.firstOrNull { it.id == id }
        replacePeers(previous, previous.peers.filterNot { it.id == id } +
            DeviceHistoryPeer(
                label, ticket.address, saved?.sharedConversations.orEmpty(),
                saved?.workspaceShares.orEmpty(), saved?.workspaceSyncVersions.orEmpty(),
            ))
        active?.let { peerRecovery.trigger(it.generation) }
    }

    fun remove(peerId: String) = run {
        peerRecovery.cancelPeer(peerId)
        closeRemoteClient(peerId)
        val previous = requirePreferences()
        replacePeers(previous, previous.peers.filterNot { it.id == peerId })
        synchronized(taskJournal) {
            projectReads.remove(com.floe.android.core.devicelink.deviceNetworkID(peerId))
            followJournal.retainWithTasks(peerId, emptyList()) { taskJournal.retain(peerId, emptyList()) }
        }
        active?.let { routes.start(scope, it.link, it.sync) }
        workspaces.forget(peerId)
        if (mutable.value.viewedPeer == peerId) {
            mutable.update {
                it.copy(
                    viewedPeer = null, localOffers = emptyList(), remoteOffers = null,
                    remoteHistoryPages = false, remoteAttachmentTransfer = false,
                )
            }
        }
    }

    fun showLocalOffers(peerId: String) {
        mutable.update {
            if (it.viewedPeer == peerId) it else {
                it.copy(
                    viewedPeer = peerId, localOffers = emptyList(), remoteOffers = null,
                    remoteHistoryPages = false, remoteAttachmentTransfer = false,
                )
            }
        }
        run {
            requiredPeer(peerId)
            val epoch = requestedEpoch.get()
            ensureEpoch(epoch)
            val offers = local.localOffers(epoch)
            ensureEpoch(epoch)
            mutable.update { if (it.viewedPeer == peerId) it.copy(localOffers = offers) else it }
        }
    }

    fun share(peerId: String, taskId: UUID, enabled: Boolean) = run {
        val previous = requirePreferences()
        val peer = requiredPeer(peerId)
        if (enabled) {
            require(mutable.value.viewedPeer == peerId && mutable.value.localOffers.any { it.id == taskId })
        }
        val shared = if (enabled) peer.sharedConversations + taskId else peer.sharedConversations - taskId
        require(shared.size <= DeviceHistoryPreferenceStore.MAX_SHARED_CONVERSATIONS)
        val workspace = if (enabled) peer.workspaceShares else peer.workspaceShares - taskId
        val versions = if (enabled) peer.workspaceSyncVersions else peer.workspaceSyncVersions - taskId
        replacePeers(previous, previous.peers.map {
            if (it.id == peerId) it.copy(sharedConversations = shared, workspaceShares = workspace, workspaceSyncVersions = versions) else it
        })
        if (!enabled && taskId in peer.workspaceShares) workspaces.forget(peerId, taskId)
    }

    /**
     * Shares or stops sharing this conversation's workspace files with the
     * peer. [propagateChanges] explicitly opts the conversation into v2
     * rename/delete convergence (both devices must grant it before either
     * converges). Enabling without propagation clears a prior grant, exactly
     * like the frozen Apple center.
     */
    fun shareWorkspace(peerId: String, taskId: UUID, enabled: Boolean, propagateChanges: Boolean = false) = run {
        val previous = requirePreferences()
        val peer = requiredPeer(peerId)
        val grants: Map<UUID, String>
        val versions: Map<UUID, Int>
        if (enabled) {
            require(taskId in peer.sharedConversations && mutable.value.viewedPeer == peerId &&
                mutable.value.localOffers.any { it.id == taskId })
            val epoch = requestedEpoch.get()
            ensureEpoch(epoch)
            val bound = try {
                workspaces.scope(epoch, taskId)
            } catch (failure: DeviceHistorySyncException) {
                if (failure.error != DeviceHistorySyncError.NOT_SHARED) throw failure
                throw DeviceHistoryLocalFailure(DeviceHistoryStatus.WORKSPACE_UNAVAILABLE)
            }
            ensureEpoch(epoch)
            grants = peer.workspaceShares + (taskId to bound)
            versions = if (propagateChanges) peer.workspaceSyncVersions + (taskId to 2)
                else peer.workspaceSyncVersions - taskId
        } else {
            grants = peer.workspaceShares - taskId
            versions = peer.workspaceSyncVersions - taskId
        }
        replacePeers(previous, previous.peers.map {
            if (it.id == peerId) it.copy(workspaceShares = grants, workspaceSyncVersions = versions) else it
        })
        if (!enabled && taskId in peer.workspaceShares) workspaces.forget(peerId, taskId)
    }

    fun fetch(peerId: String) = run {
        val current = requireActive()
        val peer = requiredPeer(peerId)
        mutable.update {
            if (it.viewedPeer == peerId) {
                it.copy(remoteOffers = null, remoteHistoryPages = false, remoteAttachmentTransfer = false)
            } else it
        }
        val target = peer.address
        val catalog = withInteractivePeer(peerId) {
            withTimeout(FETCH_TIMEOUT_MILLIS) { current.sync.catalog(target) }
        }
        ensureEpoch(current.epoch)
        mutable.update {
            if (it.viewedPeer == peerId) it.copy(
                remoteOffers = catalog.offers,
                remoteHistoryPages = catalog.historyPages,
                remoteAttachmentTransfer = catalog.attachmentTransfer,
                status = DeviceHistoryStatus.READY,
            ) else it
        }
    }

    private suspend fun <T> withInteractivePeer(peerId: String, block: suspend () -> T): T {
        synchronized(interactivePeerLock) { interactivePeer = peerId }
        // Preempt any background probe to the same peer so the user's tap
        // never waits on or duplicates an automatic dial.
        peerRecovery.cancelPeer(peerId)
        return try {
            block()
        } finally {
            synchronized(interactivePeerLock) {
                if (interactivePeer == peerId) interactivePeer = null
            }
        }
    }

    /**
     * The local authority record for this build: attachment restore is real
     * only when the installed native library exports the v2 ABI and the
     * store is live. Never advertised otherwise.
     */
    private fun authority(epoch: Long): DeviceSyncAuthority =
        DeviceSyncAuthority(
            attachmentRestore = epoch > 0 && bridge.historyV2Available(),
            workspaceConvergence = true,
        )

    private fun remoteCatalog(state: DeviceHistorySyncState, peerId: String): DeviceHistoryCatalog? {
        if (state.viewedPeer != peerId) return null
        val offers = state.remoteOffers ?: return null
        return DeviceHistoryCatalog(offers, state.remoteHistoryPages, state.remoteAttachmentTransfer)
    }

    fun receive(peerId: String, taskId: UUID, includeWorkspace: Boolean = false) = run {
        val current = requireActive()
        val peer = requiredPeer(peerId)
        val selection = mutable.value
        val offer = selection.remoteOffers.orEmpty().firstOrNull { it.id == taskId }
        require(selection.viewedPeer == peerId && offer != null && (!includeWorkspace || offer.workspaceFiles))
        val tracker = DeviceHistoryReceiveTracker(includeWorkspace).also {
            receiveTracker = it
            publish(it)
        }
        val target = peer.address
        withInteractivePeer(peerId) {
            workspaceSyncStep("session") {
                current.sync.receiveFrom(target) { session ->
                    val catalog = remoteCatalog(selection, peerId)
                    val typedHistory = AndroidHostScopeContract.importsAttachments(
                        authority(current.epoch), includeWorkspace, catalog, taskId,
                    )
                    val version = if (typedHistory) 2 else 1
                    // A prior text-only cursor must not skip old attachment-bearing
                    // messages when the user first opts into files.
                    val cursorPeer = AndroidHostScopeContract.cursorPeer(peer.id, typedHistory)
                    workspaceSyncStep("history") {
                        receiveHistory(current, tracker, peer, taskId, selection.remoteHistoryPages, session, version, cursorPeer)
                    }
                    if (typedHistory) {
                        tracker.beginAttachments()
                        publish(tracker)
                        workspaceSyncStep("attachments") {
                            receiveAttachments(current, tracker, taskId, session)
                        }
                    }
                    if (includeWorkspace) {
                        tracker.beginWorkspace()
                        publish(tracker)
                        ensureEpoch(current.epoch)
                        val convergence = if (AndroidHostScopeContract.convergesWorkspace(
                                authority(current.epoch), peer, taskId, offer,
                            )
                        ) {
                            DeviceWorkspaceConvergence.V2
                        } else {
                            DeviceWorkspaceConvergence.V1
                        }
                        val receiver = workspaceSyncStep("bind") { workspaces.receiver(current.epoch, peer.id, taskId) }
                        val receipt = receiver.use {
                            workspaceSyncStep("transfer") { session.workspace(taskId, it, convergence) }
                        }
                        ensureEpoch(current.epoch)
                        tracker.recordWorkspace(receipt)
                        publish(tracker)
                    }
                    ensureEpoch(current.epoch)
                    mutable.update { it.copy(status = tracker.completedStatus()) }
                }
            }
            val refreshed = try {
                local.localOffers(current.epoch)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                null
            }
            ensureEpoch(current.epoch)
            if (refreshed != null) mutable.update {
                if (it.viewedPeer == peerId) it.copy(localOffers = refreshed) else it
            }
        }
    }

    private fun publish(tracker: DeviceHistoryReceiveTracker) {
        mutable.update { tracker.applyTo(it) }
    }

    private suspend fun <T> workspaceSyncStep(stage: String, operation: suspend () -> T): T {
        try {
            return operation()
        } catch (timeout: TimeoutCancellationException) {
            android.util.Log.w("FloeWorkspaceSync", "stage=$stage error=timeout")
            throw timeout
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            val classification = (failure as? DeviceHistorySyncException)?.error?.name ?: failure.javaClass.simpleName
            android.util.Log.w("FloeWorkspaceSync", "stage=$stage error=$classification")
            throw failure
        }
    }

    fun cancelWorkspaceTransfer() {
        if (mutable.value.receiving) action.get()?.cancel()
    }

    private suspend fun receiveHistory(
        current: Active,
        tracker: DeviceHistoryReceiveTracker,
        peer: DeviceHistoryPeer,
        taskId: UUID,
        pages: Boolean,
        session: DeviceHistorySync.ReceiveSession,
        version: Int,
        cursorPeer: String,
    ) {
        if (pages && receivePages(current, tracker, taskId, session, version, cursorPeer)) return

        val data = withTimeout(60_000) { session.history(taskId, version) }
        try {
            currentCoroutineContext().ensureActive()
            ensureEpoch(current.epoch)
            val added = local.importHistory(current.epoch, taskId, data, version)
            ensureEpoch(current.epoch)
            tracker.recordHistoryCommit(added, paged = false)
            publish(tracker)
            onImport(current.epoch, taskId)
        } finally {
            data.fill(0)
        }
    }

    /**
     * Restores missing original user attachments declared by the imported v2
     * history (including attachments of already-committed pages from an
     * earlier interrupted receive). Query failures, invalid/oversized items,
     * item/byte caps, revocation and disconnects are all accounted for
     * explicitly instead of being silently dropped or reported as success.
     */
    private suspend fun receiveAttachments(
        current: Active,
        tracker: DeviceHistoryReceiveTracker,
        taskId: UUID,
        session: DeviceHistorySync.ReceiveSession,
    ) {
        val epoch = current.epoch
        val attachmentStore = local as? DeviceHistoryAttachmentStore
        if (attachmentStore == null) {
            tracker.recordAttachments(DeviceAttachmentRestoreOutcome(queryFailed = true))
            publish(tracker)
            return
        }
        val receiveContext = currentCoroutineContext()
        val runner = DeviceAttachmentRestoreRunner(attachmentStore)
        // Coalesce per-item bursts (up to 512 items) into bounded UI updates;
        // revocation, interruption and the terminal outcome still publish at once.
        val progressGate = DeviceProgressRefreshGate { progress ->
            tracker.recordAttachments(progress)
            publish(tracker)
        }
        val outcome = runner.restorePending(
            epoch = epoch,
            taskId = taskId,
            ensureActive = {
                receiveContext.ensureActive()
                ensureEpoch(epoch)
            },
            pullChunk = { attachmentId, offset, count ->
                workspaceSyncStep("attachmentBytes") {
                    session.attachmentChunk(taskId, attachmentId, offset, count)
                }
            },
            onRestored = {
                if (requestedEpoch.get() == epoch) onImport(epoch, taskId)
            },
            onProgress = progressGate::onProgress,
        )
        progressGate.flush(outcome)
        tracker.recordAttachments(outcome)
        publish(tracker)
    }

    private suspend fun receivePages(
        current: Active,
        tracker: DeviceHistoryReceiveTracker,
        taskId: UUID,
        session: DeviceHistorySync.ReceiveSession,
        version: Int,
        cursorPeer: String,
    ): Boolean {
        val epoch = current.epoch
        val after = local.storedCursor(epoch, cursorPeer, taskId)
        ensureEpoch(epoch)
        var committedPages = 0
        suspend fun commit(page: DeviceHistoryPage) {
            try {
                currentCoroutineContext().ensureActive()
                ensureEpoch(epoch)
                val added = local.importPage(epoch, cursorPeer, taskId, page, version)
                ensureEpoch(epoch)
                committedPages += 1
                tracker.recordHistoryCommit(added, paged = true)
                publish(tracker)
            } finally {
                page.bytes.fill(0)
            }
        }
        return try {
            val paged = try {
                session.historyPages(taskId, after, ::commit, version)
            } catch (failure: DeviceHistorySyncException) {
                if (after == null || committedPages != 0 || !failure.restartableCursor) throw failure
                // The first request refused the old cursor. Replay once
                // from the start and advance only with an actual commit.
                session.historyPages(taskId, null, ::commit, version)
            }
            if (paged) show(DeviceHistoryStatus.RECEIVED)
            paged
        } finally {
            if (committedPages > 0 && requestedEpoch.get() == epoch) onImport(epoch, taskId)
        }
    }

    private fun run(operation: suspend () -> Unit) {
        scope.launch(Dispatchers.IO) {
            // Queue behind an in-flight action instead of silently dropping the
            // user's tap; storeChanged still cancels [action] to preempt waiters.
            serial.lock()
            val job = currentCoroutineContext()[Job]
            action.set(job)
            receiveTracker = null
            mutable.update { it.copy(
                busy = true, importedPages = 0, importedMessages = 0, workspaceReceipt = null,
                historyReceived = false, attachmentPhaseRan = false,
                restoredAttachments = 0, failedAttachments = 0, deferredAttachments = 0,
                attachmentQueryFailed = false, attachmentsRevoked = false, attachmentsInterrupted = false,
                workspaceHistoryReceived = false, receiveStage = DeviceHistoryReceiveStage.NONE,
                status = if (active == null) DeviceHistoryStatus.IDLE else DeviceHistoryStatus.READY,
            ) }
            try {
                operation()
            } catch (timeout: TimeoutCancellationException) {
                if (!currentCoroutineContext().isActive) throw timeout
                show(DeviceHistoryStatus.TRANSFER_FAILED)
            } catch (cancelled: CancellationException) {
                val tracker = receiveTracker
                if (tracker != null && active?.epoch == requestedEpoch.get()) {
                    mutable.update { tracker.applyTo(it).copy(status = tracker.cancelledStatus()) }
                }
                throw cancelled
            } catch (failure: DeviceHistoryLocalFailure) {
                show(failure.status)
            } catch (failure: FloeDeviceLinkException) {
                show(
                    if (failure.reason == FloeDeviceLinkException.Reason.RELAY_NOT_ALLOWED) {
                        DeviceHistoryStatus.RELAY_REQUIRED
                    } else if (active == null) {
                        DeviceHistoryStatus.START_FAILED
                    } else {
                        DeviceHistoryStatus.TRANSFER_FAILED
                    },
                )
            } catch (failure: DeviceHistorySyncException) {
                show(when (failure.error) {
                    DeviceHistorySyncError.UNSUPPORTED_VERSION -> DeviceHistoryStatus.INCOMPATIBLE
                    DeviceHistorySyncError.CONFLICT -> DeviceHistoryStatus.CONFLICT
                    DeviceHistorySyncError.CURSOR_EXPIRED -> DeviceHistoryStatus.CURSOR_EXPIRED
                    DeviceHistorySyncError.NOT_SHARED -> DeviceHistoryStatus.NO_LONGER_SHARED
                    DeviceHistorySyncError.TOO_LARGE ->
                        if (receiveTracker?.stage == DeviceHistoryReceiveStage.WORKSPACE) {
                            DeviceHistoryStatus.WORKSPACE_TOO_LARGE
                        } else DeviceHistoryStatus.TRANSFER_FAILED
                    DeviceHistorySyncError.BUSY -> DeviceHistoryStatus.BUSY_TASK
                    else -> DeviceHistoryStatus.TRANSFER_FAILED
                })
            } catch (_: LinkageError) {
                show(DeviceHistoryStatus.START_FAILED)
            } catch (_: Exception) {
                show(if (active == null) DeviceHistoryStatus.START_FAILED else DeviceHistoryStatus.TRANSFER_FAILED)
            } finally {
                receiveTracker = null
                action.compareAndSet(job, null)
                mutable.update {
                    it.copy(
                        busy = false, receivingWorkspace = false,
                        receiveStage = DeviceHistoryReceiveStage.NONE,
                    )
                }
                serial.unlock()
            }
        }
    }

    private fun requirePreferences() = preferences ?: throw DeviceHistoryLocalFailure(DeviceHistoryStatus.SETTINGS_FAILED)

    private fun reload() {
        try {
            val loaded = settings.read()
            synchronized(preferenceWriteLock) {
                preferences = loaded
                mutable.update { it.copy(preferences = loaded) }
            }
        } catch (_: Exception) {
            synchronized(preferenceWriteLock) { preferences = null }
            throw DeviceHistoryLocalFailure(DeviceHistoryStatus.SETTINGS_FAILED)
        }
    }

    private fun save(value: DeviceHistoryPreferences) {
        synchronized(preferenceWriteLock) {
            try {
                settings.write(value)
            } catch (_: Exception) {
                throw DeviceHistoryLocalFailure(DeviceHistoryStatus.SETTINGS_FAILED)
            }
            preferences = value
            mutable.update { it.copy(preferences = value) }
        }
    }

    private suspend fun replacePeers(previous: DeviceHistoryPreferences, peers: List<DeviceHistoryPeer>) {
        val next = previous.copy(peers = peers,
            primary = previous.primary?.takeIf { id -> peers.any { it.id == id } },
            backup = previous.backup?.takeIf { id -> peers.any { it.id == id } })
        // Unpaired or re-addressed peers must never reuse an older live session.
        val nextById = peers.associateBy { it.id }
        for (old in previous.peers) {
            val updated = nextById[old.id]
            if (updated == null || updated.address != old.address) closeRemoteClient(old.id)
        }
        save(next)
        val current = active ?: return
        try {
            current.sync.replaceShares(next.shares(), next.workspaceShares(), next.workspaceVersions())
            ensureEpoch(current.epoch)
        } catch (failure: Exception) {
            stop()
            throw failure
        }
    }

    private fun requiredPeer(peerId: String): DeviceHistoryPeer =
        requireNotNull(requirePreferences().peers.firstOrNull { it.id == peerId })

    /**
     * Persists only same-identity reachability hints from a live authenticated
     * dial. Serialized with [save] so a concurrent disable, removal or rebind
     * can never be overwritten by a late callback from a retired generation.
     * Shares, workspace scopes and convergence consents are never altered.
     */
    private fun persistRecoveredPeerAddress(
        epoch: Long,
        sourceGeneration: Long,
        source: DeviceHistorySync,
        peerId: String,
        address: FloeDeviceLinkAddress,
    ) {
        synchronized(preferenceWriteLock) {
            val current = active ?: return
            if (current.sync !== source || current.link.isClosed) return
            val next = preferences.recoveredPeerAddressUpdate(
                peerId = peerId,
                next = address,
                callbackEpoch = epoch,
                callbackGeneration = sourceGeneration,
                activeEpoch = current.epoch,
                activeGeneration = current.generation,
                requestedEpoch = requestedEpoch.get(),
            ) ?: return
            try {
                settings.write(next)
            } catch (_: Exception) {
                // A live route still serves this pull even if persisting hints fails.
                return
            }
            preferences = next
            mutable.update { state ->
                if (active === current && requestedEpoch.get() == epoch) state.copy(preferences = next) else state
            }
        }
    }

    // MARK: - Remote task control & project drafts (independent of history shares)

    override fun isPaired(peerId: String): Boolean {
        val current = active ?: return false
        if (requestedEpoch.get() != current.epoch) return false
        val config = preferences ?: return false
        return config.enabled && config.peers.any { it.id == peerId }
    }

    private fun remoteControlClient(peerId: String): DeviceRemoteControlClient {
        val current = requireActive()
        val peer = requiredPeer(peerId)
        synchronized(remoteClientLock) {
            val existing = remoteClients[peerId]
            if (existing != null && existing.epoch == current.epoch &&
                existing.generation == current.generation && existing.address == peer.address
            ) {
                return existing.client
            }
            remoteClients.remove(peerId)?.let { runCatching { it.client.close() } }
            val token = ++remoteClientTokenCounter
            val client = DeviceRemoteControlClient(
                sync = current.sync,
                peer = peer.address,
                isStillPaired = { isRemoteSessionValid(peerId, current, token) },
            )
            remoteClients[peerId] = RemoteClientEntry(
                epoch = current.epoch,
                generation = current.generation,
                address = peer.address,
                token = token,
                client = client,
            )
            return client
        }
    }

    private fun isRemoteSessionValid(peerId: String, expected: Active, token: Long): Boolean {
        val live = active ?: return false
        if (live !== expected || live.generation != expected.generation ||
            requestedEpoch.get() != expected.epoch
        ) {
            return false
        }
        val config = preferences ?: return false
        if (!config.enabled || config.peers.none { it.id == peerId }) return false
        return synchronized(remoteClientLock) {
            val entry = remoteClients[peerId]
            entry != null && entry.token == token &&
                entry.epoch == expected.epoch && entry.generation == expected.generation
        }
    }

    private fun closeRemoteClient(peerId: String) {
        val removed = synchronized(remoteClientLock) { remoteClients.remove(peerId) }
        removed?.let { runCatching { it.client.close() } }
    }

    private fun closeAllRemoteClients() {
        val removed = synchronized(remoteClientLock) {
            val values = remoteClients.values.toList()
            remoteClients.clear()
            values
        }
        removed.forEach { runCatching { it.client.close() } }
    }

    override suspend fun remoteTaskPage(peerId: String, offset: Int): DeviceRemoteTaskPage {
        val client = remoteControlClient(peerId)
        return withInteractivePeer(peerId) { client.listTaskPage(offset) }
    }

    override suspend fun remoteTaskDetail(peerId: String, taskId: UUID): DeviceRemoteTaskDetail {
        val client = remoteControlClient(peerId)
        return withInteractivePeer(peerId) { client.taskDetail(taskId) }
    }

    override suspend fun resolveRemoteApproval(
        peerId: String,
        approval: DeviceRemoteApproval,
        decision: DeviceRemoteApprovalDecision,
    ): DeviceRemoteApprovalReceipt {
        val validated = decision.validated(approval)
        val client = remoteControlClient(peerId)
        val response = withInteractivePeer(peerId) {
            client.perform(
                DeviceRemoteControlRequest.ResolveApproval(
                    operationID = UUID.randomUUID(),
                    conversationID = approval.conversationID,
                    runID = approval.runID,
                    callID = approval.callID,
                    decision = validated,
                ),
            )
        }
        return (response as? DeviceRemoteControlResponse.Approval)?.approval
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    override suspend fun answerRemoteQuestion(
        peerId: String,
        question: DeviceRemoteQuestion,
        item: DeviceRemoteQuestionItem,
        answer: DeviceRemoteQuestionAnswer,
    ): DeviceRemoteQuestionReceipt {
        val validated = item.validated(answer)
        val client = remoteControlClient(peerId)
        val response = withInteractivePeer(peerId) {
            client.perform(
                DeviceRemoteControlRequest.AnswerQuestion(
                    operationID = UUID.randomUUID(),
                    target = question.target(item),
                    answer = validated,
                ),
            )
        }
        return (response as? DeviceRemoteControlResponse.Question)?.question
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    override suspend fun cancelRemoteQuestion(peerId: String, question: DeviceRemoteQuestion): DeviceRemoteQuestionReceipt {
        val client = remoteControlClient(peerId)
        val response = withInteractivePeer(peerId) {
            client.perform(
                DeviceRemoteControlRequest.CancelQuestion(
                    operationID = UUID.randomUUID(),
                    conversationID = question.conversationID,
                    runID = question.runID,
                    requestID = question.requestID,
                ),
            )
        }
        return (response as? DeviceRemoteControlResponse.Question)?.question
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    override suspend fun steerRemoteTask(peerId: String, taskId: UUID, runID: UUID, text: String): DeviceRemoteSteerReceipt {
        val client = remoteControlClient(peerId)
        val response = withInteractivePeer(peerId) {
            client.perform(DeviceRemoteControlRequest.Steer(UUID.randomUUID(), taskId, runID, text))
        }
        return (response as? DeviceRemoteControlResponse.Steer)?.steer
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    override suspend fun stopRemoteTask(peerId: String, taskId: UUID, runID: UUID): DeviceRemoteStopReceipt {
        val client = remoteControlClient(peerId)
        val response = withInteractivePeer(peerId) {
            client.perform(DeviceRemoteControlRequest.Stop(UUID.randomUUID(), taskId, runID))
        }
        return (response as? DeviceRemoteControlResponse.Stop)?.stop
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    /** Pairing-scoped durable journal for quote-draft handoffs and revocations. */
    fun pairedDraftStore(): PairedDraftStore = draftJournal

    /**
     * Wire entry for the follow-up project-draft package: sends one opaque
     * `projectDraft` payload to [peerId] over the authenticated Iroh link and
     * returns the verified reply bytes. Never retried automatically; disabled
     * sync, an unpaired peer or a stopped endpoint fail with typed wire errors.
     */
    override suspend fun requestProjectDraft(peerId: String, payload: ByteArray): ByteArray {
        if (payload.size > DeviceHistorySync.MAXIMUM_PROJECT_DRAFT_REQUEST_BYTES) {
            throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
        }
        if (!isPaired(peerId)) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
        val current = active ?: throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
        ensureEpoch(current.epoch)
        val peer = requiredPeer(peerId)
        val bytes = withInteractivePeer(peerId) {
            current.sync.requestProjectDraft(peer.address, payload)
        }
        ensureEpoch(current.epoch)
        if (!isPaired(peerId)) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
        return bytes
    }

    private fun requireActive(): Active = checkNotNull(active).also { ensureEpoch(it.epoch) }

    private fun ensureEpoch(epoch: Long) {
        check(epoch > 0 && requestedEpoch.get() == epoch)
    }

    private suspend fun stop() {
        routes.stop()
        directPathJob?.cancel()
        directPathJob = null
        peerRecovery.stop()
        unregisterNetworkCallback()
        closeAllRemoteClients()
        val previous = active
        active = null
        followJournal.forgetLive()
        generation += 1
        synchronized(interactivePeerLock) { interactivePeer = null }
        attachmentSession?.close()
        attachmentSession = null
        mutable.update { it.copy(
            fingerprint = null, pairingCode = null, localOffers = emptyList(),
            remoteOffers = null, remoteHistoryPages = false, remoteAttachmentTransfer = false,
        ) }
        if (previous != null) withContext(NonCancellable) { previous.sync.stop() }
    }

    private suspend fun restart() {
        stop()
        val config = requirePreferences()
        val epoch = requestedEpoch.get()
        if (!config.enabled || epoch <= 0) {
            show(DeviceHistoryStatus.IDLE)
            return
        }
        val boundGeneration = generation
        val identity = loadIdentity()
        val relay = config.customRelay?.let { FloeDeviceLinkRelay.Custom(it) }
            ?: if (config.publicRelay) FloeDeviceLinkRelay.PUBLIC_IROH else FloeDeviceLinkRelay.DISABLED
        val peers = config.shares().keys
        val link = bindKeepingPort(identity, peers, relay, config.port, epoch)
        try {
            ensureEpoch(epoch)
            val port = link.listeningPort
            if (port != null && port != config.port) save(config.copy(port = port))
            val source = object : DeviceHistoryPagedSource {
                override suspend fun offers(allowed: Set<UUID>): List<DeviceHistoryOffer> {
                    ensureEpoch(epoch)
                    val offers = local.localOffers(epoch).filter { it.id in allowed }
                    ensureEpoch(epoch)
                    return offers
                }
                override suspend fun export(taskId: UUID, version: Int): ByteArray {
                    ensureEpoch(epoch)
                    val data = local.exportHistory(epoch, taskId, version)
                    ensureEpoch(epoch)
                    return data
                }
                override suspend fun historyPage(
                    taskId: UUID, after: String?, through: Long?, version: Int,
                ): DeviceHistoryPage {
                    ensureEpoch(epoch)
                    val page = local.exportPage(epoch, taskId, after, through, version)
                    ensureEpoch(epoch)
                    return page
                }
            }
            val workspaceSource = workspaces.source(epoch) { peer, task ->
                val current = mutable.value.preferences
                if (requestedEpoch.get() != epoch || !current.enabled) null
                else current.peers.firstOrNull { it.id == peer && task in it.sharedConversations }
                    ?.workspaceShares?.get(task)
            }
            // The serving attachment source is only registered when the local
            // authority is real; the wire keeps the capability omitted
            // otherwise, so a stale library can never advertise bytes it
            // cannot serve. The ticket session dies with this serving build.
            val syncAuthority = authority(epoch)
            val servingStore = local as? DeviceHistoryAttachmentStore
            val attachmentSession = if (syncAuthority.attachmentRestore && servingStore != null) {
                AttachmentTicketSession(servingStore, epoch)
            } else {
                null
            }
            this.attachmentSession = attachmentSession
            val attachmentSource = attachmentSession?.let { session ->
                object : DeviceHistoryAttachmentSource {
                    override suspend fun attachment(taskId: UUID, attachmentId: UUID, offset: Long, count: Int): ByteArray =
                        session.read(taskId, attachmentId, offset, count)
                }
            }
            var syncOwner: DeviceHistorySync? = null
            val sync = DeviceHistorySync(
                link,
                config.shares(),
                source,
                workspaceSource,
                attachmentSource,
                config.workspaceShares(),
                config.workspaceVersions(),
                workspaceProtocolVersion = 2,
                onPeerAddressResolved = { recovered ->
                    syncOwner?.let { owner ->
                        persistRecoveredPeerAddress(epoch, boundGeneration, owner, recovered.endpointId, recovered)
                    }
                },
            )
            syncOwner = sync
            sync.start(scope)
            val bound = Active(epoch, boundGeneration, link, sync, relay != FloeDeviceLinkRelay.DISABLED)
            active = bound
            routes.start(scope, bound.link, sync)
            show(DeviceHistoryStatus.READY)
            readAddress(bound)
            if (active === bound) startPeerPathRecovery(bound)
        } catch (failure: Throwable) {
            if (active?.link === link) stop() else link.close()
            throw failure
        }
    }

    private suspend fun loadIdentity(): FloeDeviceLinkIdentity {
        val existing = keys.read("identity-v1")
        if (existing != null) {
            return try { FloeDeviceLinkIdentity(existing) } finally { existing.fill(0) }
        }
        val identity = FloeDeviceLinkIdentity.generate()
        val bytes = identity.privateKeyBytes()
        try {
            keys.write("identity-v1", bytes)
        } finally {
            bytes.fill(0)
        }
        return identity
    }

    /**
     * Retries the previously bound port briefly before negotiating a new one,
     * so a quick restart (e.g. app upgrade or root-generation rebind) does not
     * abandon the address already paired on the peer.
     */
    private suspend fun bindKeepingPort(
        identity: FloeDeviceLinkIdentity,
        peers: Set<String>,
        relay: FloeDeviceLinkRelay,
        savedPort: Int?,
        epoch: Long,
    ): FloeDeviceLink {
        if (savedPort == null) return FloeDeviceLink.bind(context, identity, peers, relay)
        val bindAddress = "0.0.0.0:$savedPort"
        repeat(PORT_BIND_ATTEMPTS - 1) { attempt ->
            try {
                return FloeDeviceLink.bind(context, identity, peers, relay, bindAddress = bindAddress)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                ensureEpoch(epoch)
                delay(PORT_BIND_RETRY_MILLIS * (attempt + 1))
                ensureEpoch(epoch)
            }
        }
        try {
            return FloeDeviceLink.bind(context, identity, peers, relay, bindAddress = bindAddress)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return FloeDeviceLink.bind(context, identity, peers, relay)
        }
    }

    private suspend fun readAddress(current: Active) {
        ensureEpoch(current.epoch)
        var address = current.link.awaitReachableAddress(RELAY_WAIT_MILLIS)
        for (attempt in 1..DIRECT_ADDRESS_POLLS) {
            if (active !== current) return
            val ready = if (current.usesRelay) address.relayUrl != null else address.directAddresses.isNotEmpty()
            if (ready) break
            delay(DIRECT_ADDRESS_POLL_MILLIS)
            ensureEpoch(current.epoch)
            address = current.link.address()
        }
        if (active !== current) return
        val available = address.directAddresses.isNotEmpty() || address.relayUrl != null
        mutable.update { state ->
            if (active !== current) state else state.copy(
                fingerprint = address.endpointId,
                // Keep the last valid same-identity ticket during a brief network
                // transition rather than disabling copy while interfaces settle.
                pairingCode = if (available) DeviceHistoryPairingTicket(address).code() else state.pairingCode,
                status = when {
                    state.busy -> state.status
                    current.usesRelay && address.relayUrl == null -> DeviceHistoryStatus.RELAY_PENDING
                    state.status == DeviceHistoryStatus.RELAY_PENDING -> DeviceHistoryStatus.READY
                    else -> state.status
                },
            )
        }
    }

    private fun startPeerPathRecovery(current: Active) {
        peerRecovery.start(current.generation)
        registerNetworkCallback(current)
        if (!current.usesRelay) {
            // The emulator and some routers expire idle UDP mappings. Keep only
            // proven, explicitly shared direct routes warm while Floe is visible.
            directPathJob = scope.launch(Dispatchers.IO) {
                while (isActive && active === current) {
                    delay(25_000L)
                    if (active !== current || requestedEpoch.get() != current.epoch) break
                    if (!(context as com.floe.android.FloeApplication).isActivityInForeground()) continue
                    val paired = preferences?.takeIf { it.enabled }?.peers ?: break
                    peerRecovery.maintain(current.generation, paired.filter {
                        it.sharedConversations.isNotEmpty()
                    }.mapTo(mutableSetOf()) { it.id })
                }
            }
        }
    }

    /**
     * Observes the OS default network while sync is active. Callbacks arrive
     * on a binder thread and only update volatile flags / signal the
     * non-blocking recovery coordinator; all dials run on [Dispatchers.IO].
     * Routine signal/bandwidth capability updates with unchanged local IPs are
     * ignored so they never turn into a dial loop.
     */
    private fun registerNetworkCallback(current: Active) {
        if (networkCallback != null) return
        val manager = context.getSystemService(ConnectivityManager::class.java) ?: return
        lastNetworkHosts = currentLocalHosts(current)
        networkLostSinceProbe = false
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                networkLostSinceProbe = false
                val live = active ?: return
                lastNetworkHosts = currentLocalHosts(live)
                peerRecovery.trigger(live.generation)
            }

            override fun onLost(network: Network) {
                // Default-network loss means no replacement route is active;
                // the next onAvailable/onCapabilitiesChanged re-establishes paths.
                networkLostSinceProbe = true
                lastNetworkHosts = emptySet()
            }

            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                if (!capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) return
                val live = active ?: return
                val hosts = currentLocalHosts(live) ?: return
                if (networkLostSinceProbe || hosts != lastNetworkHosts) {
                    lastNetworkHosts = hosts
                    networkLostSinceProbe = false
                    peerRecovery.trigger(live.generation)
                }
            }
        }
        try {
            manager.registerDefaultNetworkCallback(callback)
            networkCallback = callback
        } catch (_: Exception) {
            // Network observation is best-effort; startup/manual recovery still runs.
        }
    }

    private fun unregisterNetworkCallback() {
        val callback = networkCallback ?: return
        networkCallback = null
        lastNetworkHosts = null
        networkLostSinceProbe = false
        runCatching {
            context.getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(callback)
        }
    }

    private fun currentLocalHosts(current: Active): Set<String>? = runCatching {
        if (active !== current || current.link.isClosed) null
        else DeviceLinkAddressRecovery.localHostKey(current.link.address().directAddresses)
    }.getOrNull()

    private fun show(status: DeviceHistoryStatus) {
        mutable.update { it.copy(status = status) }
    }

    private companion object {
        const val FETCH_TIMEOUT_MILLIS = 30_000L
        const val RELAY_WAIT_MILLIS = 5_000L
        const val DIRECT_ADDRESS_POLLS = 10
        const val DIRECT_ADDRESS_POLL_MILLIS = 150L
        const val PORT_BIND_ATTEMPTS = 4
        const val PORT_BIND_RETRY_MILLIS = 120L
    }
}
