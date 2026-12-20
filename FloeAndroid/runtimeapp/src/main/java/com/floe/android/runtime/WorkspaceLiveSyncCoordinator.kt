// SPDX-License-Identifier: MPL-2.0
package com.floe.android.runtime

import com.floe.android.workspacebridge.WorkspaceBridgeException
import com.floe.android.workspacebridge.WorkspaceCancelSignal
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * P03 — per-workspace RUNNING bidirectional sync scheduler.
 *
 * Replaces the "wait for global runtime-UID quiescence" latency for
 * incremental file visibility: each project with a LIVE workspace owner gets
 * its own debounced/periodic delta lane while sibling projects (e.g. Project
 * A's long-running web server) keep running undisturbed.
 *
 * Isolation & lifecycle contract:
 *  * One lane per exact `projectID` + owner `leaseID`. [runner] receives the
 *    exact owner lease id (resolved by `LinuxRuntimeOperations` to that
 *    owner's `RuntimeWorkspaceSession.syncLiveChanges`). A pass re-proves the
 *    owner is still live BEFORE running and again before publishing its
 *    result; a rebound/stopped/revoked owner drops its lane without touching
 *    the new owner.
 *  * The scheduler NEVER takes `workspaceGate` across Binder/file IO, so a
 *    slow transfer in Project B never blocks `shell.start` or `finish()` in
 *    Project A. Session-level `@Synchronized` on `syncLiveChanges` vs
 *    `exportAfterQuiescence`/`close` provides the exit-reconciliation barrier.
 *  * Failures are honest: a failed pass records a bounded code and retries on
 *    the next tick; it NEVER deletes on error and NEVER fabricates `synced`.
 *  * JVM-testable: clock, debounce/periodic intervals and [runner] are injected.
 */
internal class WorkspaceLiveSyncCoordinator(
    private val runner: (ownerLeaseID: String, cancel: WorkspaceCancelSignal, dirty: Set<String>) -> LivePassResult,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
    private val periodicMillis: Long = DEFAULT_PERIODIC_MILLIS,
    private val debounceMillis: Long = DEFAULT_DEBOUNCE_MILLIS,
) : AutoCloseable {
    data class LivePassResult(
        val state: String,
        val uploaded: Int,
        val downloaded: Int,
        val trashed: Int,
        val waiting: List<String>,
        val conflicts: List<String>,
        val trashTotalBytes: Long,
    )

    private class Lane(
        val projectID: String,
        val ownerLeaseID: String,
        val isOwnerLive: () -> Boolean,
        val dirtyDraftPaths: () -> Set<String>,
    ) {
        val inFlight = AtomicBoolean(false)
        @Volatile var detached = false
        @Volatile var lastScheduledAtMs = 0L
        @Volatile var lastPassAtMs = 0L
        @Volatile var passes = 0L
        @Volatile var uploadedTotal = 0L
        @Volatile var downloadedTotal = 0L
        @Volatile var trashedTotal = 0L
        @Volatile var lastState = "idle"
        @Volatile var lastError: String? = null
        @Volatile var waiting: List<String> = emptyList()
        @Volatile var conflicts: List<String> = emptyList()
        @Volatile var trashBytes = 0L
        @Volatile var pendingDirtyDrafts: Set<String> = emptySet()
    }

    private val lock = Any()
    private val lanes = HashMap<String, Lane>()
    private val closed = AtomicBoolean(false)
    private val executor = Executors.newSingleThreadScheduledExecutor { work ->
        Thread(work, "floe-ws-live-sync").apply { isDaemon = true }
    }
    private val ticker: ScheduledFuture<*> = executor.scheduleWithFixedDelay(
        { runCatching { tick() } }, periodicMillis, periodicMillis, TimeUnit.MILLISECONDS)

    /** Registers (or replaces a settled predecessor's) live workspace lane. */
    fun attach(
        projectID: String,
        ownerLeaseID: String,
        isOwnerLive: () -> Boolean,
        dirtyDraftPaths: () -> Set<String> = { emptySet() },
        kickImmediately: Boolean = true,
    ) {
        if (closed.get()) return
        val lane = Lane(projectID, ownerLeaseID, isOwnerLive, dirtyDraftPaths)
        synchronized(lock) {
            lanes.put(projectID, lane)?.let { old -> old.detached = true }
        }
        if (kickImmediately) requestSync(projectID, ownerLeaseID)
    }

    /** Marks a lane detached so no NEW pass starts; any in-flight pass is
     *  serialized with `exportAfterQuiescence` by the session monitor. */
    fun detach(projectID: String, ownerLeaseID: String) {
        synchronized(lock) {
            val lane = lanes[projectID] ?: return
            if (lane.ownerLeaseID != ownerLeaseID) return
            lane.detached = true
            lanes.remove(projectID)
        }
    }

    /** Coalesces bursts of guest/Core writes into one debounced pass. */
    fun requestSync(projectID: String, ownerLeaseID: String, dirtyDrafts: Set<String> = emptySet()) {
        if (closed.get()) return
        val lane = synchronized(lock) {
            lanes[projectID]?.takeIf { it.ownerLeaseID == ownerLeaseID && !it.detached }
        } ?: return
        lane.pendingDirtyDrafts = lane.pendingDirtyDrafts + dirtyDrafts
        val now = nowMs()
        if (now - lane.lastScheduledAtMs < debounceMillis && lane.passes > 0) return
        lane.lastScheduledAtMs = now
        executor.execute { runLane(lane) }
    }

    private fun tick() {
        if (closed.get()) return
        val now = nowMs()
        val snapshot = synchronized(lock) { lanes.values.toList() }
        for (lane in snapshot) {
            if (lane.detached || now - lane.lastPassAtMs < periodicMillis) continue
            if (lane.inFlight.compareAndSet(false, true)) {
                lane.inFlight.set(false)
                executor.execute { runLane(lane) }
            }
        }
    }

    private fun runLane(lane: Lane) {
        if (closed.get() || lane.detached || !lane.inFlight.compareAndSet(false, true)) return
        try {
            if (!lane.isOwnerLive()) {
                detach(lane.projectID, lane.ownerLeaseID)
                return
            }
            val dirty = lane.dirtyDraftPaths() + lane.pendingDirtyDrafts
            lane.pendingDirtyDrafts = emptySet()
            val summary = runner(lane.ownerLeaseID, WorkspaceCancelSignal {
                closed.get() || lane.detached || !lane.isOwnerLive()
            }, dirty)
            // Re-prove ownership before publishing: a pass that finished
            // after a rebind/revoke must never overwrite the new lane's state.
            if (lane.detached || !lane.isOwnerLive()) return
            lane.passes += 1
            lane.lastPassAtMs = nowMs()
            lane.uploadedTotal += summary.uploaded
            lane.downloadedTotal += summary.downloaded
            lane.trashedTotal += summary.trashed
            lane.lastError = null
            lane.waiting = summary.waiting
            lane.conflicts = summary.conflicts
            lane.trashBytes = summary.trashTotalBytes
            // Publish `state` LAST so any reader observing the new state also
            // observes its matching error/waiting/conflict fields.
            lane.lastState = summary.state
        } catch (failure: Exception) {
            if (lane.detached || !lane.isOwnerLive()) return
            lane.lastPassAtMs = nowMs()
            lane.lastError = (failure as? WorkspaceBridgeException)?.code?.take(48) ?: "syncFailed"
            lane.lastState = "error"
        } finally {
            lane.inFlight.set(false)
        }
    }

    /** Records the outcome of an explicit `workspace.syncLive` IPC pass
     *  WITHOUT scheduling a duplicate pass. */
    fun recordPassResult(projectID: String, ownerLeaseID: String, result: LivePassResult) {
        val lane = synchronized(lock) {
            lanes[projectID]?.takeIf { it.ownerLeaseID == ownerLeaseID && !it.detached }
        } ?: return
        lane.passes += 1
        lane.lastPassAtMs = nowMs()
        lane.uploadedTotal += result.uploaded
        lane.downloadedTotal += result.downloaded
        lane.trashedTotal += result.trashed
        lane.lastState = result.state
        lane.lastError = null
        lane.waiting = result.waiting
        lane.conflicts = result.conflicts
        lane.trashBytes = result.trashTotalBytes
    }

    /** Read-only status for one exact project (or all live projects). */
    fun status(projectID: String): JSONObject {
        val lane = synchronized(lock) { lanes[projectID] }
            ?: return JSONObject().put("state", "idle").put("trashBytes", 0).put("trashCount", 0)
        return laneJSON(lane)
    }

    fun allStatuses(): JSONObject {
        val snapshot = synchronized(lock) { lanes.values.toList() }
        return JSONObject().put("projects", JSONArray().apply {
            snapshot.forEach { put(laneJSON(it).put("projectID", it.projectID)) }
        })
    }

    private fun laneJSON(lane: Lane): JSONObject = JSONObject()
        .put("state", lane.lastState)
        .put("passes", lane.passes)
        .put("uploaded", lane.uploadedTotal)
        .put("downloaded", lane.downloadedTotal)
        .put("trashed", lane.trashedTotal)
        .put("lastSyncAtMs", lane.lastPassAtMs)
        .put("inFlight", lane.inFlight.get())
        .put("waiting", JSONArray().apply { lane.waiting.take(16).forEach { put(it) } })
        .put("conflicts", JSONArray().apply { lane.conflicts.take(16).forEach { put(it) } })
        .put("trashBytes", lane.trashBytes)
        .put("trashCount", 0)
        .also { out -> lane.lastError?.let { out.put("error", it) } }

    override fun close() {
        closed.set(true)
        ticker.cancel(false)
        synchronized(lock) {
            lanes.values.forEach { it.detached = true }
            lanes.clear()
        }
        executor.shutdownNow()
    }

    companion object {
        const val DEFAULT_PERIODIC_MILLIS = 2_000L
        const val DEFAULT_DEBOUNCE_MILLIS = 600L
    }
}
