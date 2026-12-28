// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import java.io.File
import java.nio.file.Files
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.sync.Mutex
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class DeviceFollowReaderTest {
    private class Fixture(val root: File, val scope: CoroutineScope) {
        val peer = "b".repeat(64)
        val project = DeviceProject(UUID.randomUUID(), UUID.randomUUID(), "Lab", true, 1)
        val id = UUID.randomUUID()
        val intent = FollowIntent(id, "资料", DeviceFollowKind.QUOTE, false)
        var paired = true
        var current = project
        val journal = DeviceFollowJournal(root)
        val lane = Mutex()
        val calls = mutableListOf<String>()
        var state = "accepted"
        var cursor = "v1"
        var same = false
        var onDirectory: () -> Unit = {}
        var beforeStatus: suspend (JSONObject) -> Unit = {}
        var adjust: (JSONObject) -> Unit = {}
        var reviseReceipt: (JSONObject) -> Unit = {}
        val session = DeviceV2Session { bytes ->
            val req = JSONObject(bytes.decodeToString())
            val op = req.getString("operation")
            calls += op
            val reply = JSONObject().put("version", 2).put("operation", op)
            if (op != "directory") {
                assertEquals(project.projectID, UUID.fromString(req.getString("projectID")))
                assertEquals(project.grantID, UUID.fromString(req.getString("grantID")))
            }
            if (op == "directory") onDirectory()
            when (op) {
                "directory" -> reply.put("projects", JSONArray().put(JSONObject()
                    .put("projectID", current.projectID.toString()).put("grantID", current.grantID.toString())
                    .put("files", current.files).put("name", current.name).put("followVersion", current.followVersion)))
                "receipt" -> {
                    assertEquals(id, UUID.fromString(req.getString("operationID")))
                    assertEquals(5, req.length())
                    val row = JSONObject().put("operationID", id.toString()).put("state", state)
                    if (state == "accepted") row.put("planID", id.toString())
                    reviseReceipt(row)
                    reply.put("receipt", row)
                }
                "followStatus" -> {
                    assertEquals(id, UUID.fromString(req.getString("planID")))
                    beforeStatus(req)
                    reply.put("nextCursor", cursor).put("changed", !same)
                    if (!same) {
                        val plan = JSONObject().put("planID", id.toString()).put("folder", intent.folder)
                            .put("kind", "quote").put("revision", 1).put("state", "active").put("nextAt", 1800086400L)
                            .put("checks", JSONArray().put(JSONObject().put("at", 1800000000L)
                                .put("outcome", "draft").put("draft", "合成草稿")))
                        adjust(plan)
                        reply.put("plan", plan)
                    }
                }
                else -> error("Unexpected mutation or legacy call: $op")
            }
            reply.toString().encodeToByteArray()
        }

        fun reader(p: DeviceProject = project, store: DeviceFollowJournal = journal, owner: String = peer) =
            DeviceFollowReader(owner, p, store, { paired }, lane) { it(session) }

        suspend fun remember() {
            reader().rememberConfirmed(intent, true)
            assertEquals(listOf("directory"), calls)
            calls.clear()
        }

        suspend fun rejected(error: DeviceHistorySyncError, action: suspend () -> Unit) {
            try {
                action()
                fail("Expected $error")
            } catch (e: DeviceHistorySyncException) {
                assertEquals(error, e.error)
            }
        }
    }

    private fun scenario(body: suspend Fixture.() -> Unit) = runBlocking {
        val root = Files.createTempDirectory("known-follow-").toFile()
        try { withTimeout(10_000) { Fixture(root, this).body() } }
        finally { root.deleteRecursively() }
    }

    @Test fun neverDiscoversUnknownIDsOrFallsBackToOrdinaryTaskOrPairedDraft() = scenario {
        assertTrue(reader().restore().isEmpty())
        rejected(DeviceHistorySyncError.NOT_SHARED) { reader().rememberConfirmed(intent, false) }
        rejected(DeviceHistorySyncError.NOT_SHARED) { reader(project.copy(files = false)).rememberConfirmed(intent, true) }
        for (version in listOf(null, 0, 2)) {
            rejected(DeviceHistorySyncError.UNSUPPORTED_VERSION) {
                reader(project.copy(followVersion = version)).rememberConfirmed(intent, true)
            }
        }
        assertTrue(calls.isEmpty())
        remember()
        assertTrue(reader(owner = "c".repeat(64)).restore().isEmpty())
        assertTrue(reader(project.copy(projectID = UUID.randomUUID())).restore().isEmpty())
        assertTrue(reader(project.copy(grantID = UUID.randomUUID())).restore().isEmpty())
        assertTrue(calls.isEmpty())
        rejected(DeviceHistorySyncError.CONFLICT) { reader().rememberConfirmed(intent.copy(once = true), true) }
        assertEquals(listOf("directory"), calls)
    }

    @Test fun offlineAndUnknownDoNotResubmitAndReopenUsesOnlyOriginalReceipt() = scenario {
        remember()
        paired = false
        rejected(DeviceHistorySyncError.NOT_SHARED) { reader().restore() }
        assertTrue(calls.isEmpty())
        paired = true
        for (status in listOf(DeviceFollowReceipt.State.PENDING, DeviceFollowReceipt.State.UNKNOWN)) {
            state = status.wire
            val result = reader().restore().single()
            assertEquals(status, result.receipt)
            assertNull(result.plan)
            assertEquals(listOf("directory", "receipt"), calls)
            calls.clear()
        }
        state = "accepted"
        val first = reader().restore().single()
        assertEquals("合成草稿", first.plan?.checks?.single()?.draft)
        assertEquals(listOf("directory", "receipt", "followStatus"), calls)
        val saved = root.walkTopDown().single { it.isFile }.readText()
        assertFalse(saved.contains("合成草稿"))
        assertEquals(setOf("plan", "folder", "kind", "once", "revision", "ended", "rejected"), JSONObject(saved).keySet())
        calls.clear()
        beforeStatus = { assertFalse(it.has("after")) }
        assertEquals(first, reader(store = DeviceFollowJournal(root)).restore().single())
        assertEquals(listOf("directory", "receipt", "followStatus"), calls)
    }

    @Test fun rejectedCannotTurnIntoAnAcceptedPlanOnLaterReconnect() = scenario {
        remember()
        state = "rejected"
        assertEquals(DeviceFollowReceipt.State.REJECTED, reader().restore().single().receipt)
        calls.clear()
        state = "accepted"
        assertEquals(DeviceFollowReceipt.State.REJECTED, reader(store = DeviceFollowJournal(root)).restore().single().receipt)
        assertEquals(listOf("directory"), calls)
        current = project.copy(files = false)
        rejected(DeviceHistorySyncError.NOT_SHARED) { reader().restore() }
        assertFalse(root.walkTopDown().any { it.isFile })
    }

    @Test fun lostStatusResumesFromSameReceiptWithoutASecondStart() = scenario {
        remember()
        beforeStatus = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
        rejected(DeviceHistorySyncError.DISCONNECTED) { reader().restore() }
        beforeStatus = { assertFalse(it.has("after")) }
        assertEquals(id, reader(store = DeviceFollowJournal(root)).restore().single().plan?.planID)
        val read = listOf("directory", "receipt", "followStatus")
        assertEquals(read + read, calls)
    }

    @Test fun revokedWhileCheckingConfirmationCannotRegisterFromLateDirectory() = scenario {
        onDirectory = { journal.retain(peer, listOf(project.copy(grantID = UUID.randomUUID()))) }
        rejected(DeviceHistorySyncError.NOT_SHARED) { reader().rememberConfirmed(intent, true) }
        assertEquals(listOf("directory"), calls)
        assertFalse(root.walkTopDown().any { it.isFile })
    }

    @Test fun unchangedUsesCommittedSnapshotAndExpiredCursorOnlyRestartsStatus() = scenario {
        remember()
        val first = reader().restore()
        same = true
        beforeStatus = { assertEquals("v1", it.getString("after")) }
        assertEquals(first, reader().restore())
        calls.clear()
        same = false
        cursor = "v2"
        beforeStatus = {
            if (it.has("after")) throw DeviceHistorySyncException(DeviceHistorySyncError.CURSOR_EXPIRED)
        }
        adjust = { it.put("checks", JSONArray().put(JSONObject().put("at", 1800000001L).put("outcome", "failed"))) }
        val check = reader().restore().single().plan!!.checks.single()
        assertEquals(DeviceFollowCheck.Outcome.FAILED, check.outcome)
        assertNull(check.draft)
        assertEquals(listOf("directory", "receipt", "followStatus", "followStatus"), calls)
    }

    @Test fun grantOrFileLossClearsIntentAndDowngradeCannotRead() = scenario {
        remember()
        reader().restore()
        calls.clear()
        current = project.copy(followVersion = null)
        rejected(DeviceHistorySyncError.UNSUPPORTED_VERSION) { reader().restore() }
        assertEquals(listOf("directory"), calls)
        current = project.copy(name = "Updated")
        beforeStatus = { assertFalse(it.has("after")) }
        reader().restore()
        for (replacement in listOf(project.copy(files = false), project.copy(grantID = UUID.randomUUID()))) {
            current = replacement
            calls.clear()
            rejected(DeviceHistorySyncError.NOT_SHARED) { reader().restore() }
            assertEquals(listOf("directory"), calls)
            current = project
            calls.clear()
            assertTrue(reader(store = DeviceFollowJournal(root)).restore().isEmpty())
            assertTrue(calls.isEmpty())
            remember()
        }
    }

    @Test fun staleAnswerCannotReviveRevokedOrReissuedGrant() = scenario {
        remember()
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        beforeStatus = { entered.complete(Unit); release.await() }
        val old = scope.async { rejected(DeviceHistorySyncError.NOT_SHARED) { reader().restore() } }
        entered.await()
        current = project.copy(grantID = UUID.randomUUID())
        journal.retain(peer, listOf(current))
        release.complete(Unit)
        old.await()
        calls.clear()
        assertTrue(reader().restore().isEmpty())
        assertTrue(reader(current).restore().isEmpty())
        assertTrue(calls.isEmpty())
        assertFalse(root.walkTopDown().any { it.isFile })
    }

    @Test fun failedTaskDirectoryDropsLiveDraftButKeepsOriginalReceiptUntilRevalidated() = scenario {
        remember()
        reader().restore()
        val token = journal.epoch(peer)
        val other = "a".repeat(64)
        val independent = journal.epoch(other)
        assertNotNull(journal.cached(peer, project, id, token))
        journal.forgetLive(peer)
        rejected(DeviceHistorySyncError.NOT_SHARED) { journal.cached(peer, project, id, token) }
        assertNull(journal.cached(peer, project, id, journal.epoch(peer)))
        assertEquals(independent, journal.epoch(other))
        calls.clear()
        beforeStatus = { assertFalse(it.has("after")) }
        assertEquals(intent, reader().restore().single().intent)
        assertEquals(listOf("directory", "receipt", "followStatus"), calls)
    }

    @Test fun onlyConfirmedDirectoryOmissionPurgesTheAffectedGrant() = scenario {
        remember()
        val other = project.copy(projectID = UUID.randomUUID(), grantID = UUID.randomUUID())
        current = other
        val second = intent.copy(planID = UUID.randomUUID())
        reader(other).rememberConfirmed(second, true)
        current = project
        onDirectory = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        rejected(DeviceHistorySyncError.NOT_SHARED) { reader().restore() }
        assertEquals(intent, journal.known(peer, project, journal.epoch(peer)).single().intent)
        assertEquals(second, journal.known(peer, other, journal.epoch(peer)).single().intent)
        onDirectory = {}
        current = other
        rejected(DeviceHistorySyncError.NOT_SHARED) { reader().restore() }
        assertTrue(reader().restore().isEmpty())
        assertEquals(second, journal.known(peer, other, journal.epoch(peer)).single().intent)
        journal.retain(peer, emptyList())
        assertFalse(root.walkTopDown().any { it.isFile })
    }

    @Test fun planAndConversationReceiptsCannotBeSubstituted() = scenario {
        remember()
        val command = DeviceTaskCommand.create(project, "local test", id)
        rejected(DeviceHistorySyncError.INVALID_RESPONSE) { session.submit(project, command, lookup = true) }
        for (key in listOf("conversationID", "runID", "response", "operationID", "planID")) {
            reviseReceipt = { it.put(key, UUID.randomUUID().toString()) }
            rejected(DeviceHistorySyncError.INVALID_RESPONSE) { reader().restore() }
        }
        reviseReceipt = { it.remove("planID"); it.put("conversationID", UUID.randomUUID().toString()) }
        rejected(DeviceHistorySyncError.INVALID_RESPONSE) { reader().restore() }
        assertFalse("followStatus" in calls)
    }

    @Test fun malformedOrForeignSnapshotsNeverAdvanceCursor() = scenario {
        remember()
        val original = reader().restore()
        val bad = listOf<(JSONObject) -> Unit>(
            { it.put("planID", UUID.randomUUID().toString()) }, { it.put("folder", "other") },
            { it.put("kind", "brief") }, { it.put("once", true).put("state", "stopped").remove("nextAt") },
            { it.put("revision", 0) }, { it.put("revision", 2147483648L) },
            { it.remove("nextAt") }, { it.put("nextAt", -1) },
            { it.put("checks", JSONArray(List(8) { JSONObject().put("at", 3).put("outcome", "empty") })) },
            { it.getJSONArray("checks").getJSONObject(0).put("draft", "界".repeat(2731)) },
            { it.getJSONArray("checks").getJSONObject(0).put("outcome", "empty") },
            { it.getJSONArray("checks").put(JSONObject().put("at", 1).put("outcome", "unchanged")) },
        )
        for (change in bad) {
            cursor = "v2"
            beforeStatus = { assertEquals("v1", it.getString("after")) }
            adjust = change
            rejected(DeviceHistorySyncError.INVALID_RESPONSE) { reader().restore() }
            assertNull(journal.cached(peer, project, id, journal.epoch(peer)))
            beforeStatus = { assertFalse(it.has("after")) }
            same = true
            rejected(DeviceHistorySyncError.INVALID_RESPONSE) { reader().restore() }
            same = false
            cursor = "v1"
            adjust = {}
            assertEquals(original, reader().restore())
        }
    }

    @Test fun stoppedOnceCannotBecomeActiveAfterRestart() = scenario {
        reader().rememberConfirmed(intent.copy(once = true), true)
        adjust = { it.put("once", true).put("state", "stopped").remove("nextAt") }
        assertEquals(DeviceFollowPlan.State.STOPPED, reader().restore().single().plan?.state)
        adjust = { it.put("once", true).put("checks", JSONArray()) }
        rejected(DeviceHistorySyncError.INVALID_RESPONSE) { reader(store = DeviceFollowJournal(root)).restore() }
    }
}
