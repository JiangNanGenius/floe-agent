// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import android.content.Context
import com.floe.android.core.devicelink.DeviceHistoryAttachmentSource
import com.floe.android.core.devicelink.DeviceHistoryCatalog
import com.floe.android.core.devicelink.DeviceHistoryOffer
import com.floe.android.core.devicelink.DeviceHistoryPage
import com.floe.android.core.devicelink.DeviceHistoryPagedSource
import com.floe.android.core.devicelink.DeviceHistoryPairingTicket
import com.floe.android.core.devicelink.DeviceHistorySync
import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import com.floe.android.core.devicelink.DeviceWorkspaceConvergence
import com.floe.android.core.devicelink.DeviceWorkspaceReceipt
import com.floe.android.core.devicelink.FloeDeviceLink
import com.floe.android.core.devicelink.FloeDeviceLinkIdentity
import com.floe.android.core.devicelink.FloeDeviceLinkRelay
import com.floe.android.credentials.AndroidKeystoreCredentialStore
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
    BUSY_TASK, INCOMPATIBLE, INVALID_RELAY, RELAY_PENDING, IMPORT_UNCONFIRMED,
    CURSOR_EXPIRED, NO_LONGER_SHARED, RECEIVED, RECEIVE_PAUSED, ATTACHMENTS_PENDING,
    WORKSPACE_RECEIVED, WORKSPACE_PAUSED, WORKSPACE_UNAVAILABLE, WORKSPACE_TOO_LARGE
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
    private val onImport: (Long, UUID) -> Unit,
) {
    private val context = context.applicationContext
    private val settings = DeviceHistoryPreferenceStore(this.context)
    private val workspaces = AndroidDeviceWorkspaceStore(this.context)
    private val keys = AndroidKeystoreCredentialStore(this.context, "device-history")
    private val bridge = AndroidHostBridgeClient()
    private val requestedEpoch = AtomicLong()
    private val action = AtomicReference<Job?>()
    private val serial = Mutex()
    private val mutable = MutableStateFlow(DeviceHistorySyncState())
    val state = mutable.asStateFlow()

    private data class Active(
        val epoch: Long,
        val link: FloeDeviceLink,
        val sync: DeviceHistorySync,
        val usesRelay: Boolean,
    )
    private var preferences: DeviceHistoryPreferences? = null
    private var active: Active? = null
    /** Ledger of the in-flight receive; only touched under [serial]. */
    private var receiveTracker: DeviceHistoryReceiveTracker? = null
    /** Closed on every stop; one attachment ticket cache per serving build. */
    private var attachmentSession: AttachmentTicketSession? = null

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

    fun refreshAddress() = run {
        readAddress(requireActive())
    }

    fun pair(ticket: DeviceHistoryPairingTicket, name: String) = run {
        val current = requireActive()
        val previous = requirePreferences()
        val label = name.trim().take(100)
        val id = ticket.address.endpointId
        require(label.isNotEmpty() && id != current.link.address().endpointId)
        val saved = previous.peers.firstOrNull { it.id == id }
        replacePeers(previous, previous.peers.filterNot { it.id == id } +
            DeviceHistoryPeer(
                label, ticket.address, saved?.sharedConversations.orEmpty(),
                saved?.workspaceShares.orEmpty(), saved?.workspaceSyncVersions.orEmpty(),
            ))
    }

    fun remove(peerId: String) = run {
        val previous = requirePreferences()
        replacePeers(previous, previous.peers.filterNot { it.id == peerId })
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
        val catalog = withTimeout(30_000) { current.sync.catalog(peer.address) }
        ensureEpoch(current.epoch)
        mutable.update {
            if (it.viewedPeer == peerId) it.copy(
                remoteOffers = catalog.offers,
                remoteHistoryPages = catalog.historyPages,
                remoteAttachmentTransfer = catalog.attachmentTransfer,
            ) else it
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
        workspaceSyncStep("session") {
            current.sync.receiveFrom(peer.address) { session ->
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
            onProgress = { progress ->
                tracker.recordAttachments(progress)
                publish(tracker)
            },
        )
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
            if (!serial.tryLock()) return@launch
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
            } catch (_: TimeoutCancellationException) {
                show(DeviceHistoryStatus.TRANSFER_FAILED)
            } catch (cancelled: CancellationException) {
                val tracker = receiveTracker
                if (tracker != null && active?.epoch == requestedEpoch.get()) {
                    mutable.update { tracker.applyTo(it).copy(status = tracker.cancelledStatus()) }
                }
                throw cancelled
            } catch (failure: DeviceHistoryLocalFailure) {
                show(failure.status)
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
        preferences = null
        try {
            preferences = settings.read()
            mutable.update { it.copy(preferences = requirePreferences()) }
        } catch (_: Exception) {
            throw DeviceHistoryLocalFailure(DeviceHistoryStatus.SETTINGS_FAILED)
        }
    }

    private fun save(value: DeviceHistoryPreferences) {
        try {
            settings.write(value)
        } catch (_: Exception) {
            throw DeviceHistoryLocalFailure(DeviceHistoryStatus.SETTINGS_FAILED)
        }
        preferences = value
        mutable.update { it.copy(preferences = value) }
    }

    private suspend fun replacePeers(previous: DeviceHistoryPreferences, peers: List<DeviceHistoryPeer>) {
        val next = previous.copy(peers = peers)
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

    private fun requireActive(): Active = checkNotNull(active).also { ensureEpoch(it.epoch) }

    private fun ensureEpoch(epoch: Long) {
        check(epoch > 0 && requestedEpoch.get() == epoch)
    }

    private suspend fun stop() {
        val previous = active
        active = null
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
        val identity = loadIdentity()
        val relay = config.customRelay?.let { FloeDeviceLinkRelay.Custom(it) }
            ?: if (config.publicRelay) FloeDeviceLinkRelay.PUBLIC_IROH else FloeDeviceLinkRelay.DISABLED
        val peers = config.shares().keys
        val link = try {
            FloeDeviceLink.bind(context, identity, peers, relay, bindAddress = config.port?.let { "0.0.0.0:$it" })
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (config.port == null) throw failure
            FloeDeviceLink.bind(context, identity, peers, relay)
        }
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
            val sync = DeviceHistorySync(
                link,
                config.shares(),
                source,
                workspaceSource,
                attachmentSource,
                config.workspaceShares(),
                config.workspaceVersions(),
                workspaceProtocolVersion = 2,
            )
            sync.start(scope)
            val bound = Active(epoch, link, sync, relay != FloeDeviceLinkRelay.DISABLED)
            active = bound
            show(DeviceHistoryStatus.READY)
            readAddress(bound)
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

    private suspend fun readAddress(current: Active) {
        ensureEpoch(current.epoch)
        var address = current.link.address()
        for (attempt in 1..15) {
            val ready = if (current.usesRelay) address.relayUrl != null else address.directAddresses.isNotEmpty()
            if (ready) break
            delay(150)
            ensureEpoch(current.epoch)
            address = current.link.address()
        }
        val available = address.directAddresses.isNotEmpty() || address.relayUrl != null
        mutable.update { it.copy(fingerprint = address.endpointId,
            pairingCode = if (available) DeviceHistoryPairingTicket(address).code() else null,
            status = if (current.usesRelay && address.relayUrl == null) DeviceHistoryStatus.RELAY_PENDING
            else DeviceHistoryStatus.READY) }
    }

    private fun show(status: DeviceHistoryStatus) {
        mutable.update { it.copy(status = status) }
    }
}
