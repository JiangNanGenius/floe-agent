// SPDX-License-Identifier: MPL-2.0
package com.floe.android.core.devicelink

import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONArray
import org.json.JSONObject

data class DeviceProject(
    val projectID: UUID, val grantID: UUID, val name: String, val files: Boolean, val followVersion: Int? = null,
) {
    val supportsFollow: Boolean get() = files && followVersion == 1
}
data class DeviceTaskReceipt(val state: String, val conversationID: UUID?, val runID: UUID?,
    val response: DeviceRemoteControlResponse?)
data class DeviceProgress(val cursor: String, val snapshot: DeviceRemoteTaskDetail?)

internal fun invalidV2(): Nothing = throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
internal fun verifyV2(ok: Boolean) { if (!ok) invalidV2() }
internal fun JSONObject.text(key: String, limit: Int): String =
    (opt(key) as? String ?: invalidV2()).also {
        verifyV2(it.isNotBlank() && it.encodeToByteArray(throwOnInvalidSequence = true).size <= limit)
    }
internal fun JSONObject.flag(key: String) = opt(key) as? Boolean ?: invalidV2()
internal fun JSONObject.id(key: String): UUID {
    val value = text(key, 36)
    return UUID.fromString(value).also { verifyV2(it.toString().equals(value, true)) }
}
internal fun JSONObject.long(key: String): Long = when (val n = opt(key)) {
    is Int -> n.toLong()
    is Long -> n
    else -> invalidV2()
}
internal fun JSONObject.array(key: String, limit: Int): JSONArray =
    (optJSONArray(key) ?: invalidV2()).also { verifyV2(it.length() <= limit) }
internal fun JSONObject.binary(limit: Int): ByteArray {
    val value = opt("bytes") as? String ?: invalidV2()
    verifyV2(value.length <= ((limit + 2) / 3) * 4)
    return Base64.getDecoder().decode(value).also {
        verifyV2(it.size <= limit && Base64.getEncoder().encodeToString(it) == value)
    }
}
internal fun v2(op: String) = JSONObject().put("version", 2).put("operation", op)
private fun DeviceProject.scope(op: String) = v2(op)
    .put("projectID", projectID.toString().uppercase()).put("grantID", grantID.toString().uppercase())

/** The exact immutable mutation is journaled before transport and reused on an explicit retry. */
object DeviceTaskCommand {
    fun create(project: DeviceProject, text: String, id: UUID = UUID.randomUUID()): String {
        require(text.isNotBlank() && text.encodeToByteArray(throwOnInvalidSequence = true).size <= 65536)
        return project.scope("create").put("operationID", id.toString().uppercase()).put("text", text).toString()
    }

    fun control(project: DeviceProject, command: DeviceRemoteControlRequest): String {
        require(command.isMutation)
        val body = JSONObject(command.validated().encode().decodeToString())
        return project.scope("control").put("operationID", requireNotNull(command.operationID).toString().uppercase())
            .put("command", body).toString()
    }
}

class DeviceV2Session(private val exchange: suspend (ByteArray) -> ByteArray) {
    internal suspend fun send(request: JSONObject): JSONObject {
        val body = request.toString().encodeToByteArray(throwOnInvalidSequence = true)
        if (body.size > 720 * 1024) throw DeviceHistorySyncException(DeviceHistorySyncError.TOO_LARGE)
        val reply = exchange(body)
        if (reply.size > 720 * 1024) throw DeviceHistorySyncException(DeviceHistorySyncError.TOO_LARGE)
        return JSONObject(reply.decodeToString(throwOnInvalidSequence = true)).also {
            verifyV2(it.opt("version") == 2 && it.opt("operation") == request.getString("operation"))
            verifyV2(it.isNull("plan") || it.opt("operation") == "followStatus")
        }
    }

    suspend fun directory(): List<DeviceProject> {
        val projects = send(v2("directory")).array("projects", 512)
        val seen = hashSetOf<UUID>()
        return List(projects.length()) { index ->
            val p = projects.getJSONObject(index)
            val id = p.id("projectID")
            val name = p.text("name", 1024)
            verifyV2(seen.add(id) && name.none { it.isISOControl() || it == '/' || it == '\\' })
            DeviceProject(id, p.id("grantID"), name, p.flag("files"), p.opt("followVersion") as? Int)
        }
    }

    suspend fun submit(project: DeviceProject, original: String, lookup: Boolean): DeviceTaskReceipt {
        val body = JSONObject(original)
        val id = body.id("operationID")
        verifyV2(body.opt("version") == 2 && body.id("projectID") == project.projectID && body.id("grantID") == project.grantID)
        val command = when (body.getString("operation")) {
            "create" -> { body.text("text", 65536); null }
            "control" -> DeviceRemoteControlRequest.decode(body.getJSONObject("command").toString().encodeToByteArray())
                .validated().also { verifyV2(it.isMutation && it.operationID == id) }
            else -> invalidV2()
        }
        val request = if (lookup) project.scope("receipt").put("operationID", id.toString().uppercase()) else body
        val receipt = send(request).getJSONObject("receipt")
        verifyV2(receipt.isNull("planID"))
        val state = receipt.text("state", 12)
        verifyV2(receipt.id("operationID") == id && state in setOf("unknown", "pending", "accepted", "rejected"))
        val conversation = if (receipt.has("conversationID")) receipt.id("conversationID") else null
        val run = if (receipt.has("runID")) receipt.id("runID") else null
        if (state == "accepted") verifyV2(conversation != null)
        if (command != null) {
            verifyV2(conversation == null || conversation == command.conversationID)
            verifyV2(run == null || run == command.runID)
        }
        val response = if (receipt.has("response")) {
            if (command == null) invalidV2()
            DeviceRemoteControlResponse.decode(receipt.getJSONObject("response").toString().encodeToByteArray())
                .validatedFor(command)
        } else null
        return DeviceTaskReceipt(state, conversation, run, response)
    }

    private fun followScope(project: DeviceProject, operation: String): JSONObject {
        if (!project.files) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
        if (!project.supportsFollow) throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
        return project.scope(operation)
    }

    /** Only the explicit once variant. Omitting once would enable a daily schedule. */
    suspend fun followStartOnce(project: DeviceProject, operationID: UUID, folder: String,
                                kind: DeviceFollowKind): DeviceFollowReceipt {
        val request = followScope(project, "followStart")
        verifyV2(DeviceFollowPlan.permitsFolder(folder))
        request.put("operationID", operationID.toString().uppercase())
            .put("folder", folder).put("kind", kind.wire).put("once", true)
        val row = send(request).optJSONObject("receipt") ?: invalidV2()
        return DeviceFollowReceipt.decode(row, operationID, operationID)
    }

    suspend fun followReceipt(project: DeviceProject, operationID: UUID, planID: UUID): DeviceFollowReceipt {
        val request = followScope(project, "receipt").put("operationID", operationID.toString().uppercase())
        val row = send(request).optJSONObject("receipt") ?: invalidV2()
        return DeviceFollowReceipt.decode(row, operationID, planID)
    }

    suspend fun followStatus(project: DeviceProject, planID: UUID, after: String? = null): DeviceFollowProgress {
        val request = followScope(project, "followStatus").put("planID", planID.toString().uppercase())
        if (after != null) {
            verifyV2(after.isNotBlank() && after.encodeToByteArray(throwOnInvalidSequence = true).size <= 160)
            request.put("after", after)
        }
        val reply = send(request)
        val next = reply.text("nextCursor", 160)
        val changed = reply.flag("changed")
        verifyV2(changed == !reply.isNull("plan") && changed == (next != after))
        val plan = if (!changed) null else DeviceFollowPlan.decode(reply.optJSONObject("plan") ?: invalidV2(), planID)
        return DeviceFollowProgress(next, plan)
    }

    suspend fun progress(project: DeviceProject, conversation: UUID, after: String?): DeviceProgress {
        require(after == null || after.isNotBlank() && after.encodeToByteArray().size <= 160)
        val reply = send(project.scope("progress").put("conversationID", conversation.toString().uppercase()).put("after", after))
        val next = reply.text("nextCursor", 160)
        val detail = if (reply.flag("changed")) {
            DeviceRemoteTaskDetail.decode(reply.getJSONObject("detail")).bounded().also {
                verifyV2(it.conversationID == conversation)
            }
        } else {
            verifyV2(after != null && next == after && !reply.has("detail"))
            null
        }
        return DeviceProgress(next, detail)
    }

    /** Write to a private staging sink only. Publish after the entire digest and final grant check. */
    suspend fun result(project: DeviceProject, conversation: UUID, run: UUID, path: String?,
        write: (ByteArray) -> Unit): Long {
        if (path != null && (!project.files || DeviceWorkspacePath.collisionKey(path) == null))
            throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
        val request = project.scope("result").put("conversationID", conversation.toString().uppercase())
            .put("runID", run.toString().uppercase()).put("path", path)
        var position = 0L
        var expected: String? = null
        var size = -1L
        val digest = MessageDigest.getInstance("SHA-256")
        do {
            currentCoroutineContext().ensureActive()
            val row = send(request.put("offset", position))
            val chunk = row.binary(393216)
            val total = row.long("size")
            val hash = row.text("digest", 64)
            verifyV2(row.long("offset") == position && total >= 0 && total - position >= chunk.size &&
                hash.matches(Regex("[a-f0-9]{64}")) && (expected == null || expected == hash && total == size))
            expected = hash
            size = total
            position += chunk.size
            verifyV2((chunk.isNotEmpty() || total == 0L) && row.flag("hasMore") == (position < size))
            digest.update(chunk)
            write(chunk)
        } while (position < size)
        verifyV2(digest.digest().joinToString("") { "%02x".format(it) } == expected)
        return position
    }
}
