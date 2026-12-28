// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** One outstanding mutation per grant. A crash before replacing the receipt
 * leaves the original request pending, never a reason to issue a new ID. */
internal class DeviceTaskJournal(private val root: File) {
    data class State(val pending: String?, val tasks: List<UUID>) {
        fun pendingStop(): DeviceRemoteControlRequest.Stop? {
            val request = JSONObject(pending ?: return null)
            if (request.opt("operation") != "control") return null
            val command = request.getJSONObject("command")
            if (command.opt("operation") != "stop") return null
            val stop = DeviceRemoteControlRequest.decode(command.toString().encodeToByteArray())
                .validated() as DeviceRemoteControlRequest.Stop
            if (!stop.operationID.toString().equals(request.getString("operationID"), true))
                throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
            return stop
        }

        // Receipt recovery also covers approvals and answers, which never own a composer draft.
        fun matchesCreation(draft: String): Boolean {
            val request = JSONObject(pending ?: return false)
            return request.opt("operation") == "create" && request.opt("text") == draft.trim()
        }
    }
    private fun folder(peer: String) = File(root, deviceNetworkID(peer))
    private fun file(peer: String, p: DeviceProject) = File(folder(peer), "${p.projectID}-${p.grantID}.json")

    // Only the live, authenticated directory grants a binding. The on-disk journal
    // is recovery data, never authority. A removed binding cannot become live again.
    private data class Scope(val project: UUID, val grant: UUID, val files: Boolean)
    private fun DeviceProject.scope() = Scope(projectID, grantID, files)
    @Volatile private var live = emptyMap<String, Map<Scope, Any>>()

    // Comparison only. Never persist or transmit this live directory identity.
    fun grantIdentity(peer: String, project: DeviceProject): Any? =
        live[deviceNetworkID(peer)]?.get(project.scope())

    fun bind(peer: String, project: DeviceProject): () -> Boolean {
        val id = deviceNetworkID(peer)
        val scope = project.scope()
        val token = live[id]?.get(scope)
        return { token != null && live[id]?.get(scope) === token }
    }

    // A result download can observe a revocation before the next directory poll.
    // Drop only that binding. A stale response must never install a different grant.
    @Synchronized fun invalidate(peer: String, project: DeviceProject) {
        val id = deviceNetworkID(peer)
        live = live + (id to (live[id].orEmpty() - project.scope()))
    }

    // No directory snapshot: retire bindings, but do not infer which grants disappeared.
    @Synchronized fun invalidate(peer: String) {
        live = live - deviceNetworkID(peer)
    }

    @Synchronized fun retain(peer: String, projects: List<DeviceProject>) {
        val id = deviceNetworkID(peer)
        val prior = live[id].orEmpty()
        live = if (projects.isEmpty()) live - id else live + (id to
            projects.associate { it.scope() to (prior[it.scope()] ?: Any()) })

        val active = projects.map { file(peer, it).name }.toSet()
        folder(peer).listFiles()?.filter { it.name !in active }?.forEach { check(it.delete()) }
    }

    @Synchronized fun state(peer: String, p: DeviceProject): State {
        val path = file(peer, p)
        if (!path.exists()) return State(null, emptyList())
        val json = JSONObject(path.readText())
        val tasks = json.getJSONArray("tasks")
        return State(if (json.has("pending")) json.getString("pending") else null,
            List(tasks.length()) { UUID.fromString(tasks.getString(it)) })
    }

    private fun replace(peer: String, p: DeviceProject, state: State) {
        val dest = file(peer, p)
        val dir = folder(peer)
        check(dir.mkdirs() || dir.isDirectory)
        val tmp = File.createTempFile("mutation", ".part", dir)
        try {
            val data = JSONObject().put("pending", state.pending)
                .put("tasks", JSONArray(state.tasks.map { it.toString() })).toString()
            FileOutputStream(tmp).use { it.write(data.toByteArray()); it.fd.sync() }
            Files.move(tmp.toPath(), dest.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } finally { tmp.delete() }
    }

    @Synchronized fun begin(peer: String, p: DeviceProject, request: String) {
        val old = state(peer, p)
        if (old.pending != null) throw DeviceHistorySyncException(DeviceHistorySyncError.BUSY)
        replace(peer, p, old.copy(pending = request))
    }

    // Only a confirmed terminal for this round or a local, explicit dismissal
    // can retire this wait. Neither is a receipt or changes the task order.
    @Synchronized fun endStopWait(peer: String, p: DeviceProject, expected: DeviceRemoteControlRequest.Stop) {
        val old = state(peer, p)
        if (old.pendingStop() != expected) throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
        replace(peer, p, old.copy(pending = null))
    }

    @Synchronized fun finish(peer: String, p: DeviceProject, request: String, receipt: DeviceTaskReceipt) {
        val old = state(peer, p)
        if (old.pending != request) throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
        if (receipt.state !in setOf("accepted", "rejected")) return
        val task = receipt.conversationID?.takeIf { receipt.state == "accepted" }
        replace(peer, p, State(null, if (task == null) old.tasks else (listOf(task) + old.tasks).distinct()))
    }
}
