// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import kotlinx.coroutines.runBlocking
import java.io.File
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class DeviceV2Test {
    private fun vectors(group: String): List<JSONObject> {
        val data = generateSequence(File("").absoluteFile) { it.parentFile }
            .map { File(it, "docs/vectors/device-network-v2/$group.json") }.first { it.isFile }
        val rows = JSONObject(data.readText()).getJSONArray("cases")
        return List(rows.length()) { rows.getJSONObject(it) }
    }

    private suspend fun exercise(row: JSONObject, action: suspend (DeviceV2Session) -> Unit) {
        val request = row.getJSONObject("wireRequest")
        val wire = DeviceHistorySync.decodeRequest(request.toString().toByteArray())
        var sent = false
        val session = DeviceV2Session { bytes ->
            assertFalse(sent)
            sent = true
            val expected = JSONObject(wire.remotePayload!!.decodeToString())
            assertTrue(expected.similar(row.getJSONObject("request")))
            assertTrue(row.getString("name"), expected.similar(JSONObject(bytes.decodeToString())))
            val payload = DeviceHistorySync.decodeReply(row.getJSONObject("wireResponse").toString().toByteArray()).remotePayload!!
            assertTrue(row.getJSONObject("response").similar(JSONObject(payload.decodeToString())))
            payload
        }
        try {
            action(session)
            assertFalse(row.has("failure"))
        } catch (e: DeviceHistorySyncException) {
            assertEquals(row.getString("name"), row.optString("failure"), e.error.wire)
        }
        assertTrue(row.getString("name"), sent)
    }

    @Test fun taskVectors() = runBlocking {
        val cases = vectors("tasks")
        assertEquals(12, cases.size)
        val project = DeviceProject(UUID.fromString("11111111-1111-4111-8111-111111111111"),
            UUID.fromString("22222222-2222-4222-8222-222222222222"), "示例项目", false)
        val conversation = UUID.fromString("44444444-4444-4444-8444-444444444444")
        val run = UUID.fromString("55555555-5555-4555-8555-555555555555")
        val create = cases.first { it.getString("name") == "create" }.getJSONObject("request").toString()
        val stop = cases.first { it.getString("name") == "stop" }.getJSONObject("request").toString()
        for (row in cases) exercise(row) { s ->
            val r = row.getJSONObject("request")
            when (row.getString("name")) {
                "catalog" -> assertEquals(listOf(project), s.directory())
                "create", "repeat", "differentText" -> s.submit(project,
                    DeviceTaskCommand.create(project, r.getString("text"), UUID.fromString(r.getString("operationID"))), false)
                "recover", "revoked" -> s.submit(project, create, true)
                "unknown" -> s.submit(project, stop, true)
                "stop" -> s.submit(project, DeviceTaskCommand.control(project, DeviceRemoteControlRequest.Stop(
                    UUID.fromString(r.getString("operationID")), conversation, run)), false)
                "snapshot", "unchanged" -> s.progress(project, conversation, if (r.has("after")) r.getString("after") else null)
                "output" -> assertEquals(6L, s.result(project, conversation, run, null) { assertEquals("完成", it.decodeToString()) })
                "fileDenied" -> s.result(project.copy(files = true), conversation, run, "report.md") { fail() }
                else -> fail()
            }
        }
    }

    @Test fun followVectors() = runBlocking {
        val cases = vectors("follow")
        assertEquals(17, cases.size)
        val project = DeviceProject(UUID.fromString("11111111-1111-4111-8111-111111111111"),
            UUID.fromString("22222222-2222-4222-8222-222222222222"), "报价", true, 1)
        for (row in cases) {
            val r = row.getJSONObject("request")
            val op = r.getString("operation")
            if (op == "followStart" || op == "followControl") {
                // Decode captured mutation responses only. This read client never sends mutations.
                val wire = DeviceHistorySync.decodeRequest(row.getJSONObject("wireRequest").toString().toByteArray())
                assertTrue(JSONObject(wire.remotePayload!!.decodeToString()).similar(r))
                val id = UUID.fromString(r.getString("operationID"))
                val plan = if (op == "followStart") id else UUID.fromString(r.getString("planID"))
                try {
                    val reply = DeviceHistorySync.decodeReply(row.getJSONObject("wireResponse").toString().toByteArray())
                    assertFalse(row.has("failure"))
                    val body = JSONObject(reply.remotePayload!!.decodeToString())
                    assertTrue(body.similar(row.getJSONObject("response")))
                    assertEquals(op, body.getString("operation"))
                    assertEquals(DeviceFollowReceipt(id, DeviceFollowReceipt.State.ACCEPTED, plan),
                        DeviceFollowReceipt.decode(body.getJSONObject("receipt"), id, plan))
                } catch (e: DeviceHistorySyncException) {
                    assertEquals(row.getString("failure"), e.error.wire)
                }
                continue
            }
            exercise(row) { session ->
                when (op) {
                    "directory" -> assertEquals(listOf(project), session.directory())
                    "receipt" -> {
                        val id = UUID.fromString(r.getString("operationID"))
                        assertEquals(DeviceFollowReceipt(id, DeviceFollowReceipt.State.ACCEPTED, id),
                            session.followReceipt(project, id, id))
                    }
                    "followStatus" -> {
                        val id = UUID.fromString(r.getString("planID"))
                        val status = session.followStatus(project, id, if (r.has("after")) r.getString("after") else null)
                        val response = row.getJSONObject("response")
                        assertEquals(response.getString("nextCursor"), status.cursor)
                        assertEquals(response.getBoolean("changed"), status.plan != null)
                        status.plan?.let { plan ->
                            val expected = response.getJSONObject("plan")
                            assertEquals(id, plan.planID)
                            assertEquals(expected.getString("state"), plan.state.wire)
                            assertEquals(expected.optBoolean("once", false), plan.once)
                            assertEquals(expected.getInt("revision"), plan.revision)
                            assertEquals(expected.getString("kind"), plan.kind.wire)
                            assertEquals(expected.getString("folder"), plan.folder)
                            assertEquals(if (expected.has("nextAt")) expected.getLong("nextAt") else null, plan.nextAt)
                            val check = expected.getJSONArray("checks").getJSONObject(0)
                            assertEquals(check.getLong("at"), plan.checks.single().at)
                            assertEquals(check.getString("outcome"), plan.checks.single().outcome.wire)
                            assertEquals(check.opt("draft"), plan.checks.single().draft)
                        }
                    }
                    else -> fail(op)
                }
            }
        }
    }

    @Test fun networkVectors() = runBlocking {
        val cases = vectors("network")
        assertEquals(6, cases.size)
        assertEquals("0".repeat(64), deviceNetworkID("a".repeat(52)))
        for (row in cases) exercise(row) { channel ->
            val api = DeviceNetworkSession(channel)
            when (row.getString("name")) {
                "roles" -> api.roles()
                "register" -> api.register(DeviceMember(FloeDeviceLinkAddress("a".repeat(64),
                    directAddresses = listOf("192.0.2.1:17001")), "Mac", DeviceRoles(false, true, false)))
                "members" -> assertEquals(1, api.members("c".repeat(64), emptySet()).size)
                "send" -> api.exchange(listOf(DevicePacket("b".repeat(64), byteArrayOf(1,2,3,4))))
                "receive", "denied" -> api.exchange(emptyList())
                else -> fail()
            }
        }
    }
}
