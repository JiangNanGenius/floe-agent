// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import java.nio.file.Files
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class DeviceProjectCodesTest {
    private data class Row(val group: String, val peer: String, val name: String, val id: String, val expected: String)

    private fun vectors(): List<Row> {
        val file = requireNotNull(javaClass.getResourceAsStream("/devicesync/project-codes.tsv"))
        return file.bufferedReader().use { it.readLines() }.drop(1).map {
            val (group, peer, name, id, expected) = it.split('\t')
            Row(group, peer, name, id, expected)
        }.also { assertEquals(17, it.size) }
    }

    private suspend fun directory(rows: List<Row>): List<DeviceProject> = DeviceV2Session { bytes ->
        assertEquals("directory", JSONObject(bytes.decodeToString()).getString("operation"))
        val projects = JSONArray()
        rows.forEachIndexed { index, row ->
            val grant = if (row.group == "equal-to-grant") row.id else UUID(77, index.toLong()).toString()
            projects.put(JSONObject().put("projectID", row.id).put("name", row.name)
                .put("grantID", grant).put("files", index % 2 == 0))
        }
        JSONObject().put("version", 2).put("operation", "directory").put("projects", projects)
            .toString().encodeToByteArray()
    }.directory()

    @Test fun sharedVectorsUseTheUnfilteredAuthenticatedDirectory() = runBlocking<Unit> {
        for (rows in vectors().groupBy { it.group to it.peer }.values) {
            if (rows.first().group in setOf("bad", "duplicate")) {
                // Invalid UUIDs are rejected before they can acquire a caption.
                val failure = runCatching { directory(rows) }.exceptionOrNull()
                assertTrue(failure is IllegalArgumentException ||
                    failure is DeviceHistorySyncException && failure.error == DeviceHistorySyncError.INVALID_RESPONSE)
                continue
            }
            val projects = directory(rows)
            val codes = DeviceProjectCodes(projects)
            projects.zip(rows).forEach { (project, row) ->
                assertEquals(row.expected, codes.code(project) ?: "unavailable")
                assertEquals(codes.code(project), DeviceProjectCodes(projects.reversed()).code(project))
                assertNull(codes.code(project.copy(grantID = UUID.randomUUID())))
            }
        }
    }

    @Test fun fourPairedScopeChangesAndOtherGrants() = runBlocking<Unit> {
        val (x, y, z) = directory(vectors().filter { it.group == "collision" && it.peer == "A" })
        val all = DeviceProjectCodes(listOf(x, y, z))
        val first = DeviceProjectCodes(listOf(x))
        assertEquals("1234ABCD", first.code(x))
        assertEquals("1234ABCD-1000-4000", all.code(x))
        assertNull(first.code(y))
        assertNull(first.code(z))
        val two = DeviceProjectCodes(listOf(x, z))
        assertEquals("1234ABCD-1000", two.code(x))
        assertEquals("1234ABCD-2000", two.code(z))
        val three = DeviceProjectCodes(listOf(x, y))
        assertEquals("1234ABCD-1000-4000", three.code(x))
        assertEquals("1234ABCD-1000-4001", three.code(y))
        assertEquals("1234ABCD", first.code(x))
        val revoked = DeviceProjectCodes(listOf(y))
        assertNull(revoked.code(x))
        assertEquals(first.code(x), revoked.code(y))
        assertNull(DeviceProjectCodes(listOf(x, z.copy(grantID = x.projectID))).code(x))
        val renamed = y.copy(name = "LAB")
        assertEquals(three.code(y), DeviceProjectCodes(listOf(x, renamed)).code(renamed))
    }

    @Test fun sameAndNewIdRegrantsCannotAdoptALateReceipt() = runBlocking<Unit> {
        withTimeout(10_000) {
            val rows = vectors()
            val peer = "a".repeat(64)
            val original = directory(rows.filter { it.group == "distinct" }).first()
            for (group in listOf("regrant-same", "regrant-new")) {
                val newer = directory(rows.filter { it.group == group }).single().copy(grantID = UUID.randomUUID())
                val root = Files.createTempDirectory("project-code-test").toFile()
                val gate = CompletableDeferred<Unit>()
                try {
                    val received = CompletableDeferred<Unit>()
                    val journal = DeviceTaskJournal(root).apply { retain(peer, listOf(original)) }
                    var sends = 0
                    val session = DeviceV2Session { bytes ->
                        sends++
                        val req = JSONObject(bytes.decodeToString())
                        assertEquals(setOf("version", "operation", "projectID", "grantID", "operationID", "text"),
                            req.keySet())
                        assertEquals(original.projectID, UUID.fromString(req.getString("projectID")))
                        assertEquals(original.grantID, UUID.fromString(req.getString("grantID")))
                        received.complete(Unit)
                        gate.await()
                        val receipt = JSONObject().put("operationID", req.getString("operationID"))
                            .put("state", "accepted").put("conversationID", UUID.randomUUID().toString())
                        JSONObject().put("version", 2).put("operation", "create").put("receipt", receipt)
                            .toString().encodeToByteArray()
                    }
                    val old = ProjectTaskGateway(peer, original, journal, { true }) { it(session) }
                    val request = async {
                        try {
                            old.create("A")
                            fail("Late reply must not be accepted")
                        } catch (e: DeviceHistorySyncException) {
                            assertEquals(DeviceHistorySyncError.NOT_SHARED, e.error)
                        }
                    }
                    received.await()
                    journal.retain(peer, listOf(newer))
                    assertNull(DeviceProjectCodes(listOf(newer)).code(original))
                    gate.complete(Unit)
                    request.await()
                    assertTrue(journal.state(peer, original).tasks.isEmpty())
                    assertTrue(journal.state(peer, newer).tasks.isEmpty())
                    assertNull(journal.state(peer, newer).pending)
                    assertEquals(1, sends)
                } finally {
                    gate.complete(Unit)
                    root.deleteRecursively()
                }
            }
        }
    }
}
