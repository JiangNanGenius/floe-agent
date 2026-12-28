// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject

/** Local confirmation of a specific C1 start. Its operation ID is also the plan ID. */
internal data class FollowIntent(val planID: UUID, val folder: String, val kind: DeviceFollowKind, val once: Boolean)

internal data class OnceRecord(
    val intent: FollowIntent, val updatedAt: Long, val unresolved: Boolean, val acknowledged: Boolean,
) {
    fun pendingFor(folder: String, kind: DeviceFollowKind) =
        unresolved && intent.folder == folder && intent.kind == kind
}

internal data class FollowReading(
    val intent: FollowIntent,
    val receipt: DeviceFollowReceipt.State,
    val plan: DeviceFollowPlan? = null,
)

private fun denied(): Nothing = throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
private fun invalidFollow(): Nothing = throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
private fun superseded(): Nothing = throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)

/** Separate from ordinary conversation IDs and the legacy Mac quotation journal.
 * Only confirmed intent, receipt state, revision and terminal fence survive process death. */
internal class DeviceFollowJournal(private val root: File) {
    internal data class Known(
        val intent: FollowIntent, val revision: Int = 0, val ended: Boolean = false, val rejected: Boolean = false,
        val acknowledged: Boolean = false,
    )
    private val epochs = mutableMapOf<String, Long>()
    private val registering = mutableMapOf<File, Int>()
    private val snapshots = mutableMapOf<File, DeviceFollowProgress>()
    private fun dir(peer: String) = File(root, deviceNetworkID(peer))
    private fun entries(peer: String): List<File> {
        val folder = dir(peer)
        if (!folder.exists()) return emptyList()
        // Do not treat an unreadable journal as an empty one and allow a second operation.
        return checkNotNull(folder.listFiles()).toList()
    }

    private fun file(peer: String, project: DeviceProject, id: UUID) =
        File(dir(peer), "${project.projectID}-${project.grantID}-$id.json")

    @Synchronized fun register(peer: String, p: DeviceProject, id: UUID, adding: Boolean) {
        val key = file(peer, p, id)
        val n = (registering[key] ?: 0) + (if (adding) 1 else -1)
        if (n > 0) registering[key] = n else registering.remove(key)
    }

    @Synchronized fun forgetLive(peer: String) {
        val folder = dir(peer)
        epochs[deviceNetworkID(peer)] = epoch(peer) + 1
        snapshots.keys.removeAll { it.parentFile == folder }
    }

    @Synchronized fun forgetLive() {
        epochs.keys.toList().forEach { epochs[it] = epochs.getValue(it) + 1 }
        snapshots.clear()
    }

    @Synchronized fun epoch(peer: String): Long = epochs.getOrPut(deviceNetworkID(peer)) { 0L }

    @Synchronized fun checkEpoch(peer: String, expected: Long) {
        if (epoch(peer) != expected) denied()
    }

    private fun clear(peer: String, keep: (String) -> Boolean) {
        val folder = dir(peer)
        epochs[deviceNetworkID(peer)] = epoch(peer) + 1
        snapshots.keys.removeAll { it.parentFile == folder && !keep(it.name) }
        entries(peer).filterNot { keep(it.name) }.forEach { check(it.delete() || !it.exists()) }
    }

    // Caller holds the ordinary task journal monitor. Never skip C1 invalidation
    // because the other journal could not remove a file.
    fun retainWithTasks(peer: String, projects: List<DeviceProject>, retainTasks: () -> Unit) {
        try {
            retainTasks()
        } finally {
            retain(peer, projects)
        }
    }

    @Synchronized fun retain(peer: String, projects: List<DeviceProject>) {
        val allowed = projects.filter { it.files }.map { "${it.projectID}-${it.grantID}-" }
        val live = projects.filter { it.supportsFollow }.map { "${it.projectID}-${it.grantID}-" }
        val folder = dir(peer)
        // A downgraded peer can keep a local intent, never a live draft or a usable cursor.
        fun expired(f: File) = f.parentFile == folder && live.none { f.name.startsWith(it) }
        val interrupted = projects.isEmpty() || registering.keys.any(::expired) ||
            snapshots.keys.any(::expired) || entries(peer).any(::expired)
        if (interrupted) {
            snapshots.keys.removeAll(::expired)
            clear(peer) { name -> allowed.any { name.startsWith(it) } }
        }
    }

    @Synchronized fun dropLive(peer: String, p: DeviceProject, token: Long, offline: Boolean = false) {
        if (epoch(peer) != token) return
        // Losing a route invalidates cached text, not the confirmed operation or grant.
        if (!offline) epochs[deviceNetworkID(peer)] = token + 1
        snapshots.keys.removeAll { it.parentFile == dir(peer) && it.name.startsWith("${p.projectID}-${p.grantID}-") }
    }

    @Synchronized fun revoke(peer: String, p: DeviceProject, token: Long) {
        if (epoch(peer) == token) clear(peer) { !it.startsWith("${p.projectID}-${p.grantID}-") }
    }

    private fun write(file: File, item: Known) {
        val intent = item.intent
        val data = JSONObject().put("plan", intent.planID.toString()).put("folder", intent.folder)
            .put("kind", intent.kind.wire).put("once", intent.once)
            .put("revision", item.revision).put("ended", item.ended).put("rejected", item.rejected)
        // Older rows without this marker are still unresolved until the first snapshot.
        if (item.acknowledged) data.put("acknowledged", true)
        check(file.parentFile!!.mkdirs() || file.parentFile!!.isDirectory)
        val tmp = File.createTempFile("follow", ".part", file.parentFile)
        try {
            FileOutputStream(tmp).use { it.write(data.toString().encodeToByteArray()); it.fd.sync() }
            Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } finally { tmp.delete() }
    }

    private fun read(file: File): Known {
        val row = JSONObject(file.readText())
        val id = UUID.fromString(row.getString("plan"))
        val folder = row.getString("folder")
        val kind = DeviceFollowKind.entries.firstOrNull { it.wire == row.opt("kind") } ?: invalidFollow()
        if (!file.name.endsWith("-$id.json") || !DeviceFollowPlan.permitsFolder(folder)) invalidFollow()
        return Known(FollowIntent(id, folder, kind, row.opt("once") as? Boolean ?: invalidFollow()),
            (row.opt("revision") as? Int)?.takeIf { it >= 0 } ?: invalidFollow(),
            row.opt("ended") as? Boolean ?: invalidFollow(), row.opt("rejected") as? Boolean ?: invalidFollow(),
            if (!row.has("acknowledged")) false else row.opt("acknowledged") as? Boolean ?: invalidFollow())
    }

    @Synchronized fun remember(peer: String, p: DeviceProject, token: Long, intent: FollowIntent,
                               starting: Boolean = false): Boolean {
        checkEpoch(peer, token)
        if (!p.supportsFollow || !DeviceFollowPlan.permitsFolder(intent.folder)) denied()
        val target = file(peer, p, intent.planID)
        val prior = entries(peer).firstOrNull { it.name.endsWith("-${intent.planID}.json") }
        if (prior != null) {
            if (target != prior || read(prior).intent != intent)
                throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
            return false
        }
        // Even another sheet or a new process must reconcile an unresolved check first.
        if (starting && known(peer, p, token).any {
                !it.ended && !it.rejected && it.intent.once &&
                    it.intent.kind == intent.kind && it.intent.folder == intent.folder
            }) throw DeviceHistorySyncException(DeviceHistorySyncError.BUSY)
        write(target, Known(intent))
        return true
    }

    @Synchronized fun known(peer: String, p: DeviceProject, token: Long): List<Known> {
        checkEpoch(peer, token)
        if (!p.supportsFollow) denied()
        return entries(peer).filter {
            it.name.startsWith("${p.projectID}-${p.grantID}-") && it.name.endsWith(".json")
        }.map { entry ->
            read(entry).also { if (file(peer, p, it.intent.planID) != entry) invalidFollow() }
        }
    }

    @Synchronized fun onceRecords(peer: String, p: DeviceProject, token: Long): List<OnceRecord> =
        known(peer, p, token).filter { it.intent.once }.map {
            OnceRecord(it.intent, file(peer, p, it.intent.planID).lastModified(),
                unresolved = !it.ended && !it.rejected, acknowledged = it.acknowledged || it.revision > 0)
        }.sortedByDescending { it.updatedAt }

    @Synchronized fun cached(peer: String, p: DeviceProject, id: UUID, token: Long): DeviceFollowProgress? {
        checkEpoch(peer, token)
        return snapshots[file(peer, p, id)]
    }

    @Synchronized fun discardIfCurrent(peer: String, p: DeviceProject, id: UUID, token: Long,
                                       previous: DeviceFollowProgress) {
        val dest = file(peer, p, id)
        if (epoch(peer) == token && snapshots[dest] === previous) snapshots.remove(dest)
    }

    @Synchronized fun acknowledge(peer: String, p: DeviceProject, token: Long, item: Known): Known {
        checkEpoch(peer, token)
        if (!item.intent.once || item.acknowledged || item.revision > 0) return item
        val dest = file(peer, p, item.intent.planID)
        if (item.rejected || !dest.isFile || read(dest) != item) superseded()
        return item.copy(acknowledged = true).also { write(dest, it) }
    }

    @Synchronized fun reject(peer: String, p: DeviceProject, token: Long, item: Known) {
        checkEpoch(peer, token)
        val dest = file(peer, p, item.intent.planID)
        if (!dest.isFile || read(dest) != item) superseded()
        if (item.revision > 0 || item.acknowledged) invalidFollow()
        write(dest, item.copy(rejected = true))
        snapshots.remove(dest)
    }

    @Synchronized fun apply(peer: String, p: DeviceProject, token: Long, item: Known,
                            previous: DeviceFollowProgress?, update: DeviceFollowProgress): DeviceFollowPlan {
        checkEpoch(peer, token)
        val dest = file(peer, p, item.intent.planID)
        // A newer local read winning the race is not a host revocation.
        if (!dest.isFile || snapshots[dest] !== previous || read(dest) != item) superseded()
        val plan = update.plan ?: previous?.plan ?: invalidFollow()
        if (plan.planID != item.intent.planID || plan.kind != item.intent.kind || plan.folder != item.intent.folder ||
            plan.once != item.intent.once || plan.revision < item.revision ||
            (item.ended && plan.state != DeviceFollowPlan.State.STOPPED)) invalidFollow()
        val fresh = item.copy(revision = plan.revision, ended = plan.state == DeviceFollowPlan.State.STOPPED,
            acknowledged = false)
        if (item != fresh) write(dest, fresh)
        snapshots[dest] = DeviceFollowProgress(update.cursor, plan)
        return plan
    }
}

/** Only an explicit local confirmation may send a single start. Recovery never replays it. */
internal class DeviceFollowReader(
    private val peer: String,
    private val project: DeviceProject,
    private val journal: DeviceFollowJournal,
    private val valid: () -> Boolean,
    private val directoryLane: Mutex,
    private val connect: suspend (suspend (DeviceV2Session) -> Unit) -> Unit,
) {
    private val lock = Mutex()

    private fun checkOwner(token: Long) {
        if (!valid() || !project.files) denied()
        if (!project.supportsFollow) throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
        journal.checkEpoch(peer, token)
    }

    private suspend fun <T : Any> read(token: Long, reviewedCode: String? = null,
                                       block: suspend (DeviceV2Session) -> T): T {
        checkOwner(token)
        var value: T? = null
        // Same lane as host.projects. Acquire before dialing (a relay can hold
        // its own route lock), then release before any start, receipt or status.
        val owner = Any()
        directoryLane.lock(owner)
        try {
            currentCoroutineContext().ensureActive()
            checkOwner(token)
            connect { session ->
                checkOwner(token)
                val directory = session.directory()
                currentCoroutineContext().ensureActive()
                checkOwner(token)
                val current = directory.singleOrNull {
                    it.projectID == project.projectID && it.grantID == project.grantID && it.files
                } ?: run {
                    // Only a complete directory can confirm loss of this file grant.
                    journal.revoke(peer, project, token)
                    denied()
                }
                if (!current.supportsFollow) throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
                if (reviewedCode != null && (project != current || DeviceProjectCodes(directory).code(current) != reviewedCode))
                    throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
                currentCoroutineContext().ensureActive()
                checkOwner(token)
                directoryLane.unlock(owner)
                value = block(session)
            }
        } catch (e: DeviceHistorySyncException) {
            if (valid()) when (e.error) {
                // Even directory() may return NOT_SHARED while the host's list is changing.
                // Fence this grant's live data, keeping IDs for a fresh authorized read.
                DeviceHistorySyncError.NOT_SHARED, DeviceHistorySyncError.UNSUPPORTED_VERSION ->
                    journal.dropLive(peer, project, token)
                DeviceHistorySyncError.DISCONNECTED, DeviceHistorySyncError.UNAVAILABLE ->
                    journal.dropLive(peer, project, token, offline = true)
                else -> Unit
            }
            throw e
        } finally {
            if (directoryLane.holdsLock(owner)) directoryLane.unlock(owner)
        }
        currentCoroutineContext().ensureActive()
        checkOwner(token)
        return checkNotNull(value)
    }

    /** Called only with the local confirmation record of an already identified operation. */
    suspend fun rememberConfirmed(intent: FollowIntent, confirmed: Boolean) = withContext(Dispatchers.IO) {
        if (!confirmed || !DeviceFollowPlan.permitsFolder(intent.folder)) denied()
        lock.withLock {
            val token = journal.epoch(peer)
            journal.register(peer, project, intent.planID, true)
            try {
                read(token) { Unit }
                journal.remember(peer, project, token, intent)
                Unit
            } finally {
                journal.register(peer, project, intent.planID, false)
            }
        }
    }

    suspend fun onceHistory(): List<OnceRecord> = withContext(Dispatchers.IO) {
        lock.withLock {
            val token = journal.epoch(peer)
            checkOwner(token)
            val local = journal.onceRecords(peer, project, token)
            if (local.isNotEmpty()) read(token) { Unit }
            checkOwner(token)
            local
        }
    }

    /** No transport on the error path. Only an already committed intent can offer a receipt lookup. */
    suspend fun localRecord(intent: FollowIntent): OnceRecord? = withContext(Dispatchers.IO) {
        val token = journal.epoch(peer)
        checkOwner(token)
        journal.onceRecords(peer, project, token).singleOrNull { it.intent == intent }.also { checkOwner(token) }
    }

    suspend fun checkOnce(intent: FollowIntent, reviewedCode: String, confirmed: Boolean): FollowReading =
        withContext(Dispatchers.IO) {
            if (!confirmed || !intent.once || !DeviceFollowPlan.permitsFolder(intent.folder)) denied()
            if (!lock.tryLock()) throw DeviceHistorySyncException(DeviceHistorySyncError.BUSY)
            try {
                val token = journal.epoch(peer)
                checkOwner(token)
                journal.register(peer, project, intent.planID, true)
                try {
                    read(token, reviewedCode) { session ->
                        val fresh = journal.remember(peer, project, token, intent, starting = true)
                        val item = journal.known(peer, project, token).single { it.intent == intent }
                        resolve(session, token, item, fresh)
                    }
                } finally {
                    journal.register(peer, project, intent.planID, false)
                }
            } finally { lock.unlock() }
        }

    suspend fun readOnce(id: UUID): FollowReading = withContext(Dispatchers.IO) {
        lock.withLock {
            val token = journal.epoch(peer)
            checkOwner(token)
            val item = journal.known(peer, project, token).singleOrNull {
                it.intent.once && it.intent.planID == id
            } ?: denied()
            read(token) { resolve(it, token, item, fresh = false) }
        }
    }

    suspend fun restore(): List<FollowReading> = withContext(Dispatchers.IO) {
        lock.withLock {
            val token = journal.epoch(peer)
            checkOwner(token)
            val records = journal.known(peer, project, token)
            val results = records.map { item -> read(token) { resolve(it, token, item, fresh = false) } }
            checkOwner(token)
            results
        }
    }

    private suspend fun resolve(session: DeviceV2Session, token: Long, item: DeviceFollowJournal.Known,
                                fresh: Boolean): FollowReading {
        val intent = item.intent
        val id = intent.planID
        if (item.rejected) return FollowReading(intent, DeviceFollowReceipt.State.REJECTED)
        val previous = journal.cached(peer, project, id, token)
        try {
            return query(session, token, item, fresh, previous)
        } catch (failure: Exception) {
            // Never reuse text after a failed read, or erase a newer successful read.
            if (previous != null) journal.discardIfCurrent(peer, project, id, token, previous)
            throw failure
        }
    }

    private suspend fun query(session: DeviceV2Session, token: Long, item: DeviceFollowJournal.Known,
                              fresh: Boolean, previous: DeviceFollowProgress?): FollowReading {
        val intent = item.intent
        val id = intent.planID
        currentCoroutineContext().ensureActive()
        checkOwner(token)
        val receipt = if (fresh) {
            check(intent.once)
            try { session.followStartOnce(project, id, intent.folder, intent.kind) }
            catch (e: DeviceHistorySyncException) {
                if (e.error != DeviceHistorySyncError.CONFLICT) throw e
                currentCoroutineContext().ensureActive()
                checkOwner(token)
                journal.reject(peer, project, token, item)
                return FollowReading(intent, DeviceFollowReceipt.State.REJECTED)
            }
        } else session.followReceipt(project, id, id)
        currentCoroutineContext().ensureActive()
        checkOwner(token)
        if (intent.once && (item.acknowledged || item.revision > 0) &&
            receipt.state != DeviceFollowReceipt.State.ACCEPTED) invalidFollow()
        if (receipt.state == DeviceFollowReceipt.State.REJECTED) journal.reject(peer, project, token, item)
        if (receipt.state != DeviceFollowReceipt.State.ACCEPTED) return FollowReading(intent, receipt.state)
        val acknowledged = journal.acknowledge(peer, project, token, item)
        currentCoroutineContext().ensureActive()
        checkOwner(token)
        val update = try { session.followStatus(project, id, previous?.cursor) }
        catch (e: DeviceHistorySyncException) {
            if (previous == null || e.error != DeviceHistorySyncError.CURSOR_EXPIRED) throw e
            currentCoroutineContext().ensureActive()
            checkOwner(token)
            session.followStatus(project, id)
        }
        currentCoroutineContext().ensureActive()
        checkOwner(token)
        val plan = journal.apply(peer, project, token, acknowledged, previous, update)
        return FollowReading(intent, receipt.state, plan)
    }
}
