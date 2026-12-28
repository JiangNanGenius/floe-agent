// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import java.nio.file.Files
import java.util.UUID
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ProjectTaskGatewayTest {
    private val target = "a".repeat(64)
    private val project = DeviceProject(UUID.randomUUID(), UUID.randomUUID(), "QA", false)

    @Test fun uncertainDeliverySurvivesRestartAndKeepsOriginalIdentity() = runBlocking {
        val dir = Files.createTempDirectory("v2-task").toFile()
        val task = UUID.randomUUID()
        val seen = mutableListOf<String>()
        val session = DeviceV2Session { bytes ->
            val body = JSONObject(bytes.decodeToString())
            val op = body.getString("operation")
            val id = body.getString("operationID")
            seen.add("$op:$id")
            if (seen.size == 1) throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
            val result = JSONObject().put("operationID", id)
            if (op == "create") result.put("state","accepted").put("conversationID",task.toString())
            else result.put("state","unknown")
            JSONObject().put("version",2).put("operation",op).put("receipt",result).toString().toByteArray()
        }
        fun open() = ProjectTaskGateway(target, project,
            DeviceTaskJournal(dir).apply { retain(target, listOf(project)) }, { true }) { it(session) }
        try {
            assertTrue(runCatching { open().create("original") }.isFailure)
            assertTrue(runCatching { open().create("different") }.isFailure)
            val gateway = open()
            assertEquals("unknown", gateway.reconcile().state)
            assertEquals("accepted", gateway.reconcile(retry = true).state)
            assertEquals(listOf("create","receipt","receipt","create"), seen.map { it.substringBefore(':') })
            assertEquals(1, seen.map { it.substringAfter(':') }.distinct().size)
            assertEquals(listOf(task), open().local().tasks)
            DeviceTaskJournal(dir).retain(target, listOf(project.copy(grantID=UUID.randomUUID())))
            assertEquals(emptyList<UUID>(), open().local().tasks)
        } finally { dir.deleteRecursively() }
    }

    @Test fun twentySimulatedRouteSwitchesNeverReplayMutation() = runBlocking {
        val direct = FloeDeviceLinkAddress(target)
        val primary = FloeDeviceLinkAddress("b".repeat(64))
        val backup = FloeDeviceLinkAddress("c".repeat(64))
        val channel = DeviceV2Session { error("no payload") }
        repeat(20) { index ->
            var calls = 0
            val chosen = if (index % 2 == 0) primary else backup
            routeBeforeRequest(direct, listOf(primary, backup), { calls++; Unit }) { hint, request ->
                if (hint != chosen) throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
                request(channel)
            }
            assertEquals(1, calls)
        }
        for (code in listOf(DeviceHistorySyncError.NOT_SHARED, DeviceHistorySyncError.DISCONNECTED)) {
            var attempts = 0
            runCatching {
                routeBeforeRequest<Unit>(direct, listOf(primary, backup),
                    { throw DeviceHistorySyncException(code) }) { _, request ->
                    attempts++
                    if (code == DeviceHistorySyncError.NOT_SHARED) throw DeviceHistorySyncException(code)
                    request(channel)
                }
            }.onSuccess { fail() }
            assertEquals(1, attempts)
        }
    }
}
