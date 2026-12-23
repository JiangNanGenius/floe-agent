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
    data class State(val pending: String?, val tasks: List<UUID>)
    private fun folder(peer: String) = File(root, deviceNetworkID(peer))
    private fun file(peer: String, p: DeviceProject) = File(folder(peer), "${p.projectID}-${p.grantID}.json")

    @Synchronized fun retain(peer: String, projects: List<DeviceProject>) {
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

    @Synchronized fun finish(peer: String, p: DeviceProject, request: String, receipt: DeviceTaskReceipt) {
        val old = state(peer, p)
        if (old.pending != request) throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
        if (receipt.state !in setOf("accepted", "rejected")) return
        val task = receipt.conversationID?.takeIf { receipt.state == "accepted" }
        replace(peer, p, State(null, if (task == null) old.tasks else (listOf(task) + old.tasks).distinct()))
    }
}
