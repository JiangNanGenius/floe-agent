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
