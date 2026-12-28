// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import java.io.File
import java.nio.file.Files
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** No real peer. Only the byte exchange and the currently paired identity are supplied here. */
class DeviceOnceFollowTest {
    private class Fixture(val root: File, val scope: CoroutineScope) {
        val peer = "a".repeat(64)
        val project = DeviceProject(UUID.fromString("11111111-1111-4111-8111-111111111111"),
            UUID.fromString("22222222-2222-4222-8222-222222222222"), "报价", true, 1)
        val code = "11111111"
        val intent = FollowIntent(UUID.fromString("77777777-7777-4777-8777-777777777777"), ".", DeviceFollowKind.BRIEF, true)
        val journal = DeviceFollowJournal(root)
        val lane = Mutex()
        var paired = true
        var projects = listOf(project)
        var currentIntent = intent
        val operations = mutableListOf<String>()
        val statusAfter = mutableListOf<Boolean>()
        var onStart: suspend () -> Unit = {}
        var onDirectory: suspend () -> Unit = {}
        var onStatus: suspend () -> Unit = {}
        var onReceipt: () -> Unit = {}
        var draftText = "本机合成结果"
        var receiptState = "accepted"
        var wrongPlan = false
        var sendDaily = false
        var emptyChecks = false
        var cursor = "c"
        val session = DeviceV2Session { bytes ->
            val req = JSONObject(bytes.decodeToString())
            val op = req.getString("operation")
            operations += op
            val reply = JSONObject().put("version", 2).put("operation", op)
            if (op != "directory") {
                assertEquals(project.projectID, UUID.fromString(req.getString("projectID")))
                assertEquals(project.grantID, UUID.fromString(req.getString("grantID")))
            }
            when (op) {
                "directory" -> {
                    val rows = JSONArray()
                    projects.forEach { p ->
                        rows.put(JSONObject().put("projectID", p.projectID.toString()).put("grantID", p.grantID.toString())
                            .put("name", p.name).put("files", p.files).put("followVersion", p.followVersion))
                    }
                    onDirectory()
                    reply.put("projects", rows)
                }
                "followStart", "receipt" -> {
                    val id = UUID.fromString(req.getString("operationID"))
                    assertEquals(currentIntent.planID, id)
                    if (op == "followStart") {
                        assertEquals(true, req.opt("once"))
                        assertEquals(currentIntent.folder, req.getString("folder"))
                        assertEquals(currentIntent.kind.wire, req.getString("kind"))
                        assertEquals(8, req.length())
                        assertTrue(root.walkTopDown().any { it.isFile && it.name.endsWith("-$id.json") })
                        onStart()
                    } else {
                        assertEquals(5, req.length())
                        onReceipt()
                    }
                    val receipt = JSONObject().put("operationID", id.toString()).put("state", receiptState)
                    if (receiptState == "accepted")
                        receipt.put("planID", (if (wrongPlan) UUID.randomUUID() else id).toString())
                    reply.put("receipt", receipt)
                }
                "followStatus" -> {
                    assertEquals(currentIntent.planID, UUID.fromString(req.getString("planID")))
                    statusAfter += req.has("after")
                    val next = cursor
                    val changed = next != req.optString("after")
                    onStatus()
                    reply.put("nextCursor", next).put("changed", changed)
                    if (changed) reply.put("plan", JSONObject()
                        .put("planID", currentIntent.planID.toString()).put("revision", 1)
                        .put("folder", currentIntent.folder).put("kind", currentIntent.kind.wire)
                        .put("state", "stopped").apply { if (!sendDaily) put("once", true) }
                        .put("checks", if (emptyChecks) JSONArray() else JSONArray()
                            .put(JSONObject().put("at", 1L).put("outcome", "draft").put("draft", draftText))))
                }
                else -> error("Unexpected fallback or mutation: $op")
            }
            reply.toString().encodeToByteArray()
        }

        fun reader(store: DeviceFollowJournal = journal, p: DeviceProject = project) =
            DeviceFollowReader(peer, p, store, { paired }, lane) { it(session) }

        suspend fun expect(error: DeviceHistorySyncError, body: suspend () -> Unit) {
            try { body(); fail("Expected $error") }
            catch (e: DeviceHistorySyncException) { assertEquals(error, e.error) }
        }
    }

    private fun scenario(body: suspend Fixture.() -> Unit) = runBlocking<Unit> {
        val root = Files.createTempDirectory("follow-once-").toFile()
        try { withTimeout(10_000) { Fixture(root, this).body() } }
        finally { root.deleteRecursively() }
    }

    @Test fun frozenOnceRequestAndStatusUseExistingWire() = scenario {
        val file = generateSequence(File("").absoluteFile) { it.parentFile }
            .map { File(it, "docs/vectors/device-network-v2/follow.json") }.first { it.isFile }
        val rows = JSONObject(file.readText()).getJSONArray("cases")
        val pending = ArrayDeque(listOf("enabled", "once", "onceStopped"))
        val channel = DeviceV2Session { data ->
            val name = pending.removeFirst()
            val row = (0 until rows.length()).map { rows.getJSONObject(it) }.single { it.getString("name") == name }
            val wire = DeviceHistorySync.decodeRequest(row.getJSONObject("wireRequest").toString().encodeToByteArray())
            assertTrue(JSONObject(wire.remotePayload!!.decodeToString()).similar(JSONObject(data.decodeToString())))
            DeviceHistorySync.decodeReply(row.getJSONObject("wireResponse").toString().encodeToByteArray()).remotePayload!!
        }
        val source = DeviceFollowReader(peer, project, journal, { true }, lane) { it(channel) }
        val result = source.checkOnce(intent, code, true)
        assertTrue(pending.isEmpty())
        assertEquals(DeviceFollowCheck.Outcome.EMPTY, result.plan!!.checks.single().outcome)
        assertTrue(result.plan!!.once)
    }

    @Test fun noConfirmationNoUnknownDiscoveryAndNoDailyFallback() = scenario {
        val source = reader()
        assertTrue(source.onceHistory().isEmpty())
        expect(DeviceHistorySyncError.NOT_SHARED) { source.checkOnce(intent, code, false) }
        expect(DeviceHistorySyncError.NOT_SHARED) { source.checkOnce(intent.copy(once = false), code, true) }
        expect(DeviceHistorySyncError.NOT_SHARED) { source.checkOnce(intent.copy(folder = "../x"), code, true) }
        expect(DeviceHistorySyncError.NOT_SHARED) { source.readOnce(intent.planID) }
        expect(DeviceHistorySyncError.NOT_SHARED) {
            reader(p = project.copy(files = false)).checkOnce(intent, code, true)
        }
        expect(DeviceHistorySyncError.UNSUPPORTED_VERSION) {
            reader(p = project.copy(followVersion = null)).checkOnce(intent, code, true)
        }
        paired = false
        expect(DeviceHistorySyncError.NOT_SHARED) { source.checkOnce(intent, code, true) }
        assertTrue(operations.isEmpty())
        assertFalse(root.walkTopDown().any { it.isFile })
    }

    @Test fun changeWhileReviewingRequiresNewConfirmationBeforeAnyStart() = scenario {
        val source = reader()
        val other = project.copy(projectID = UUID.fromString("11111111-2222-4111-8111-111111111111"),
            grantID = UUID.randomUUID())
        projects = listOf(other, project)
        expect(DeviceHistorySyncError.CONFLICT) { source.checkOnce(intent, code, true) }
        projects = listOf(project.copy(name = "Other"))
        expect(DeviceHistorySyncError.CONFLICT) { source.checkOnce(intent, code, true) }
        projects = listOf(project.copy(followVersion = null))
        expect(DeviceHistorySyncError.UNSUPPORTED_VERSION) { source.checkOnce(intent, code, true) }
        for (replacement in listOf(project.copy(files = false), project.copy(grantID = UUID.randomUUID()))) {
            projects = listOf(replacement)
            expect(DeviceHistorySyncError.NOT_SHARED) { source.checkOnce(intent, code, true) }
        }
        projects = listOf(project)
        onDirectory = { journal.retain(peer, emptyList()) }
        expect(DeviceHistorySyncError.NOT_SHARED) { source.checkOnce(intent, code, true) }
        assertEquals(List(6) { "directory" }, operations)
        assertFalse(root.walkTopDown().any { it.isFile })
    }

    @Test fun disconnectedAfterDispatchOnlyQueriesSameIdAcrossRestart() = scenario {
        currentIntent = intent.copy(folder = "项目/报价", kind = DeviceFollowKind.QUOTE)
        onStart = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
        expect(DeviceHistorySyncError.DISCONNECTED) { reader().checkOnce(currentIntent, code, true) }
        val restarted = reader(DeviceFollowJournal(root))
        assertEquals(currentIntent, restarted.onceHistory().single().intent)
        for (state in listOf("unknown", "pending")) {
            receiptState = state
            assertEquals(state, restarted.readOnce(intent.planID).receipt.wire)
        }
        expect(DeviceHistorySyncError.BUSY) {
            restarted.checkOnce(currentIntent.copy(planID = UUID.randomUUID()), code, true)
        }
        assertFalse(restarted.localRecord(currentIntent)!!.acknowledged)
        receiptState = "accepted"
        onStatus = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
        expect(DeviceHistorySyncError.DISCONNECTED) { restarted.readOnce(intent.planID) }
        val accepted = restarted.localRecord(currentIntent)!!
        assertTrue(accepted.acknowledged && accepted.unresolved)
        val reopened = reader(DeviceFollowJournal(root))
        assertEquals(accepted, reopened.onceHistory().single())
        onStatus = {}
        receiptState = "unknown"
        expect(DeviceHistorySyncError.INVALID_RESPONSE) { reopened.readOnce(intent.planID) }
        assertEquals(accepted, reopened.localRecord(currentIntent))
        assertEquals(accepted, reopened.onceHistory().single())
        receiptState = "accepted"
        val recovered = reopened.readOnce(intent.planID)
        assertEquals("本机合成结果", recovered.plan!!.checks.single().draft)
        assertEquals(recovered, reopened.checkOnce(currentIntent, code, true))
        assertEquals(listOf("followStart", "receipt", "receipt", "receipt", "followStatus",
            "receipt", "receipt", "followStatus", "receipt", "followStatus"),
            operations.filterNot { it == "directory" })
        assertFalse(root.walkTopDown().filter { it.isFile }.any { it.readText().contains("本机合成结果") })
    }

    @Test fun busyAndSameGrantAcrossTwoReadersCannotDuplicateAStart() = scenario {
        val arrived = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onStart = { arrived.complete(Unit); release.await() }
        val source = reader()
        val first = scope.async { source.checkOnce(intent, code, true) }
        arrived.await()
        try {
            expect(DeviceHistorySyncError.BUSY) { source.checkOnce(intent, code, true) }
            expect(DeviceHistorySyncError.BUSY) { reader().checkOnce(intent.copy(planID = UUID.randomUUID()), code, true) }
        } finally { release.complete(Unit) }
        assertEquals(DeviceFollowPlan.State.STOPPED, first.await().plan?.state)
        assertEquals(1, operations.count { it == "followStart" })
    }

    @Test fun lateStartAndLateDraftDoNotRepopulateRevokedRecords() = scenario {
        for (lateStart in listOf(true, false)) {
            val revoke: suspend () -> Unit = { journal.retain(peer, listOf(project.copy(grantID = UUID.randomUUID()))) }
            onStart = { if (lateStart) revoke() }
            onStatus = { if (!lateStart) revoke() }
            currentIntent = intent.copy(planID = UUID.randomUUID())
            expect(DeviceHistorySyncError.NOT_SHARED) { reader().checkOnce(currentIntent, code, true) }
            assertTrue(reader().onceHistory().isEmpty())
            assertFalse(root.walkTopDown().any { it.isFile })
        }
        assertEquals(1, operations.count { it == "followStatus" })
    }

    @Test fun wrongReceiptAndMissingOnceFlagNeverProduceAReadableDraft() = scenario {
        wrongPlan = true
        expect(DeviceHistorySyncError.INVALID_RESPONSE) { reader().checkOnce(intent, code, true) }
        assertFalse("followStatus" in operations)
        wrongPlan = false
        sendDaily = true
        expect(DeviceHistorySyncError.INVALID_RESPONSE) { reader().readOnce(intent.planID) }
        sendDaily = false
        assertTrue(reader().readOnce(intent.planID).plan!!.once)
        assertEquals(1, operations.count { it == "followStart" })
    }

    @Test fun cancellationBeforePersistenceAndAfterDispatchAreDistinct() = scenario {
        val first = CompletableDeferred<Unit>()
        onDirectory = { first.complete(Unit); awaitCancellation() }
        val before = scope.launch { reader().checkOnce(intent, code, true) }
        first.await()
        before.cancelAndJoin()
        assertTrue(reader().onceHistory().isEmpty())
        assertEquals(listOf("directory"), operations)
        onDirectory = {}
        val sent = CompletableDeferred<Unit>()
        onStart = { sent.complete(Unit); awaitCancellation() }
        val after = scope.launch { reader().checkOnce(intent, code, true) }
        sent.await()
        after.cancelAndJoin()
        val reopened = reader(DeviceFollowJournal(root))
        assertEquals(intent, reopened.onceHistory().single().intent)
        assertEquals(intent, reopened.readOnce(intent.planID).intent)
        assertEquals(1, operations.count { it == "followStart" })
        assertEquals(1, operations.count { it == "receipt" })
    }

    @Test fun failedDurableWriteSendsNoStart() = scenario {
        val file = File(root, "blocked").apply { writeText("A") }
        val store = DeviceFollowJournal(file)
        val failure = runCatching { reader(store).checkOnce(intent, code, true) }.exceptionOrNull()
        assertTrue(failure is IllegalStateException || failure is java.io.IOException)
        assertEquals(listOf("directory"), operations)
        assertEquals("A", file.readText())
    }

    @Test fun persistedBeforeTransportIsVisibleAndNeverResent() = scenario {
        // The production journal has synced the intent. No transport call happened before process loss.
        assertTrue(journal.remember(peer, project, journal.epoch(peer), intent, starting = true))
        val source = reader(DeviceFollowJournal(root))
        val row = source.onceHistory().single()
        assertTrue(row.pendingFor(intent.folder, intent.kind))
        assertFalse(row.acknowledged)
        assertFalse(row.pendingFor("Other", intent.kind))
        assertFalse(row.pendingFor(intent.folder, DeviceFollowKind.QUOTE))
        assertEquals(listOf("directory"), operations)
        receiptState = "unknown"
        assertEquals(DeviceFollowReceipt.State.UNKNOWN, source.readOnce(row.intent.planID).receipt)
        expect(DeviceHistorySyncError.BUSY) {
            source.checkOnce(intent.copy(planID = UUID.randomUUID()), code, true)
        }
        assertTrue(source.localRecord(intent)!!.unresolved)
        assertEquals(listOf("directory", "directory", "receipt", "directory"), operations)
    }

    @Test fun acceptedBeforeStatusLossSurvivesRestartWithoutAnotherStart() = scenario {
        onStatus = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
        expect(DeviceHistorySyncError.DISCONNECTED) { reader().checkOnce(intent, code, true) }
        val calls = operations.toList()
        val local = reader().localRecord(intent)!!
        assertTrue(local.acknowledged && local.unresolved)
        assertEquals(calls, operations)
        val fresh = reader(DeviceFollowJournal(root))
        val row = fresh.onceHistory().single()
        assertTrue(row.acknowledged && row.pendingFor(intent.folder, intent.kind))
        onStatus = {}
        val done = fresh.readOnce(row.intent.planID)
        assertEquals("本机合成结果", done.plan!!.checks.single().draft)
        assertFalse(fresh.onceHistory().single().unresolved)
        assertEquals(listOf("followStart", "followStatus", "receipt", "followStatus"),
            operations.filterNot { it == "directory" })
    }

    @Test fun unavailableIsNotStoppedAndOnlyAnAuthoritativeEmptyStopSettlesTheCheck() = scenario {
        val source = reader()
        onStatus = { throw DeviceHistorySyncException(DeviceHistorySyncError.UNAVAILABLE) }
        expect(DeviceHistorySyncError.UNAVAILABLE) { source.checkOnce(intent, code, true) }
        val original = source.localRecord(intent)!!
        assertTrue(original.unresolved && original.acknowledged)
        onDirectory = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
        expect(DeviceHistorySyncError.DISCONNECTED) { source.onceHistory() }
        assertEquals(original, source.localRecord(intent))
        onDirectory = {}
        onStatus = {}
        emptyChecks = true
        val reopened = reader(DeviceFollowJournal(root))
        val stopped = reopened.readOnce(intent.planID)
        assertEquals(DeviceFollowReceipt.State.ACCEPTED, stopped.receipt)
        assertEquals(DeviceFollowPlan.State.STOPPED, stopped.plan!!.state)
        assertTrue(stopped.plan!!.checks.isEmpty())
        assertFalse(reopened.localRecord(intent)!!.unresolved)
        assertEquals(listOf("directory", "followStart", "followStatus", "directory",
            "directory", "receipt", "followStatus"), operations)
    }

    @Test fun emptyAuthorizedDirectoryDropsTheLocalCardWithoutInferringAStop() = scenario {
        val source = reader()
        receiptState = "pending"
        val result = source.checkOnce(intent, code, true)
        assertEquals(DeviceFollowReceipt.State.PENDING, result.receipt)
        assertNull(result.plan)
        projects = emptyList()
        expect(DeviceHistorySyncError.NOT_SHARED) { source.readOnce(intent.planID) }
        assertNull(source.localRecord(intent))
        assertTrue(reader(DeviceFollowJournal(root)).onceHistory().isEmpty())
        assertEquals(listOf("directory", "followStart", "directory"), operations)
    }

    @Test fun subfolderDeniedDespiteUnchangedDirectoryFencesEvenALateUnchangedReply() = scenario {
        currentIntent = intent.copy(folder = "报价")
        val id = currentIntent.planID
        assertEquals("本机合成结果", reader().checkOnce(currentIntent, code, true).plan!!.checks.single().draft)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onStatus = { entered.complete(Unit); release.await() }
        val late = scope.async { expect(DeviceHistorySyncError.NOT_SHARED) { reader().readOnce(id) } }
        entered.await()
        try {
            onStatus = {
                DeviceHistorySync.decodeReply(JSONObject().put("version", 1).put("failure", "notShared")
                    .toString().encodeToByteArray())
                fail("A denied status cannot reuse a cached draft")
            }
            expect(DeviceHistorySyncError.NOT_SHARED) { reader().readOnce(id) }
        } finally { release.complete(Unit) }
        late.await()
        assertNull(journal.cached(peer, project, id, journal.epoch(peer)))
        val reopened = reader(DeviceFollowJournal(root))
        assertTrue(reopened.localRecord(currentIntent)!!.acknowledged)
        expect(DeviceHistorySyncError.NOT_SHARED) { reopened.readOnce(id) }
        assertEquals(listOf(false, true, true, false), statusAfter)
        assertEquals(listOf("followStart", "followStatus") + List(3) { listOf("receipt", "followStatus") }.flatten(),
            operations.filterNot { it == "directory" })
    }

    @Test fun deniedDirectoryHidesDraftAndPreservesUnconfirmedSiblingWithoutReplay() = scenario {
        val a = intent.copy(folder = "A")
        val b = intent.copy(folder = "B", planID = UUID.randomUUID())
        val source = reader()
        currentIntent = a
        assertNotNull(source.checkOnce(a, code, true).plan!!.checks.single().draft)
        currentIntent = b
        receiptState = "pending"
        source.checkOnce(b, code, true)
        val token = journal.epoch(peer)
        assertNotNull(journal.cached(peer, project, a.planID, token))

        operations.clear()
        onDirectory = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        expect(DeviceHistorySyncError.NOT_SHARED) { source.onceHistory() }
        expect(DeviceHistorySyncError.NOT_SHARED) { journal.checkEpoch(peer, token) }
        assertNull(journal.cached(peer, project, a.planID, journal.epoch(peer)))
        assertEquals(listOf("directory"), operations)

        onDirectory = {}
        val reopened = reader(DeviceFollowJournal(root))
        assertEquals(setOf(a, b), reopened.onceHistory().map { it.intent }.toSet())
        receiptState = "unknown"
        assertEquals(DeviceFollowReceipt.State.UNKNOWN, reopened.readOnce(b.planID).receipt)
        assertTrue(reopened.localRecord(b)!!.pendingFor(b.folder, b.kind))
        expect(DeviceHistorySyncError.BUSY) {
            reopened.checkOnce(b.copy(planID = UUID.randomUUID()), code, true)
        }
        currentIntent = a
        receiptState = "accepted"
        emptyChecks = true
        assertTrue(reopened.readOnce(a.planID).plan!!.checks.isEmpty())
        assertEquals(listOf(false, false), statusAfter)
        assertEquals(listOf("directory", "directory", "directory", "receipt", "directory",
            "directory", "receipt", "followStatus"), operations)
    }

    @Test fun oneDeniedStatusPreservesBothIdsButRequiresFreshSiblingContent() = scenario {
        val a = intent.copy(folder = "A")
        val b = intent.copy(folder = "B", planID = UUID.randomUUID())
        val source = reader()
        for (item in listOf(a, b)) {
            currentIntent = item
            draftText = "old " + item.folder
            assertEquals(draftText, source.checkOnce(item, code, true).plan!!.checks.single().draft)
        }
        currentIntent = a
        onStatus = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        expect(DeviceHistorySyncError.NOT_SHARED) { source.readOnce(a.planID) }
        for (item in listOf(a, b)) {
            assertNull(journal.cached(peer, project, item.planID, journal.epoch(peer)))
        }
        assertEquals(setOf(a, b), source.onceHistory().map { it.intent }.toSet())
        currentIntent = b
        onStatus = {}
        draftText = "fresh B"
        assertEquals(draftText, source.readOnce(b.planID).plan!!.checks.single().draft)
        assertEquals(listOf(false, false, true, false), statusAfter)
        assertEquals(listOf("directory", "receipt", "followStatus"), operations.takeLast(3))
        assertEquals(2, operations.count { it == "followStart" })
        journal.retain(peer, listOf(project.copy(grantID = UUID.randomUUID())))
        assertNull(source.localRecord(a))
        assertNull(source.localRecord(b))
        assertNull(journal.cached(peer, project, b.planID, journal.epoch(peer)))
    }

    @Test fun acceptedButNotReadableCannotBeStartedAgainAfterReopen() = scenario {
        onStatus = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        expect(DeviceHistorySyncError.NOT_SHARED) { reader().checkOnce(intent, code, true) }
        val reopened = reader(DeviceFollowJournal(root))
        val record = reopened.onceHistory().single()
        assertTrue(record.acknowledged && record.pendingFor(intent.folder, intent.kind))
        onReceipt = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        expect(DeviceHistorySyncError.NOT_SHARED) { reopened.checkOnce(intent, code, true) }
        assertEquals(listOf("directory", "receipt"), operations.takeLast(2))
        assertEquals(record, reopened.localRecord(intent))
        expect(DeviceHistorySyncError.BUSY) {
            reopened.checkOnce(intent.copy(planID = UUID.randomUUID()), code, true)
        }
        onReceipt = {}
        onStatus = {}
        assertEquals(intent, reopened.readOnce(intent.planID).intent)
        assertEquals(listOf("followStart", "followStatus", "receipt", "receipt", "followStatus"),
            operations.filterNot { it == "directory" })
    }

    // mac-c1-folder-vectors-01 #15. Empty before and after still requires the new cursor.
    @Test fun distinctEmptySnapshotsCommitEachNewCursorWithoutInventingAnOutcome() = scenario {
        emptyChecks = true
        cursor = "visible-empty"
        val source = reader()
        val original = source.checkOnce(intent, code, true).plan!!
        assertTrue(original.checks.isEmpty())
        for (next in listOf("masked-empty", "visible-empty")) {
            cursor = next
            assertEquals(original, source.readOnce(intent.planID).plan)
            assertEquals(next, journal.cached(peer, project, intent.planID, journal.epoch(peer))!!.cursor)
        }
        assertEquals(listOf(false, true, true), statusAfter)
        assertEquals(1, operations.count { it == "followStart" })
    }

    // #16, #18. The older unchanged response must lose the race to the replacement.
    @Test fun emptyReplacementDropsOldDraftEvenWhenRevisionAndTerminalStateAreUnchanged() = scenario {
        val id = intent.planID
        val source = reader()
        val original = source.checkOnce(intent, code, true).plan!!
        assertNotNull(original.checks.single().draft)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onStatus = { entered.complete(Unit); release.await() }
        val late = scope.async { expect(DeviceHistorySyncError.CONFLICT) { reader().readOnce(id) } }
        entered.await()
        try {
            cursor = "hidden"
            emptyChecks = true
            onStatus = {}
            val redacted = original.copy(checks = emptyList())
            assertEquals(redacted, source.readOnce(id).plan)
            assertEquals(redacted, journal.cached(peer, project, id, journal.epoch(peer))!!.plan)
        } finally { release.complete(Unit) }
        late.await()
        assertTrue(source.readOnce(id).plan!!.checks.isEmpty())
        assertTrue(reader(DeviceFollowJournal(root)).readOnce(id).plan!!.checks.isEmpty())
        assertEquals(listOf(false, true, true, true, false), statusAfter)
        assertEquals(1, operations.count { it == "followStart" })
    }

    // #06, #16, #20 adapted to two explicitly confirmed one-shot requests.
    @Test fun maskedOnceReopensWithoutSiblingHistoryLossOrReexecution() = scenario {
        val a = intent.copy(folder = "notes")
        val b = intent.copy(planID = UUID.randomUUID(), kind = DeviceFollowKind.QUOTE)
        val source = reader()
        currentIntent = a
        cursor = "vA"
        draftText = "交期周五"
        val original = source.checkOnce(a, code, true).plan!!
        currentIntent = b
        cursor = "vB"
        draftText = "支架，3×14，小计 42"
        val sibling = source.checkOnce(b, code, true).plan!!
        currentIntent = a
        cursor = "mA"
        emptyChecks = true
        val hidden = original.copy(checks = emptyList())
        assertEquals(hidden, source.readOnce(a.planID).plan)
        assertEquals(sibling, journal.cached(peer, project, b.planID, journal.epoch(peer))!!.plan)
        currentIntent = b
        cursor = "vB"
        emptyChecks = false
        assertEquals(sibling, source.readOnce(b.planID).plan)
        val reopened = reader(DeviceFollowJournal(root))
        assertEquals(setOf(a, b), reopened.onceHistory().map { it.intent }.toSet())
        currentIntent = a
        cursor = "mA"
        emptyChecks = true
        assertEquals(hidden, reopened.readOnce(a.planID).plan)
        currentIntent = b
        cursor = "vB"
        emptyChecks = false
        assertEquals(sibling, reopened.readOnce(b.planID).plan)
        assertEquals(listOf(false, false, true, true, false, false), statusAfter)
        assertEquals(2, operations.count { it == "followStart" })
        assertEquals(4, operations.count { it == "receipt" })
    }

    @Test fun interruptedVisibleDraftDropsCursorButKeepsTheSameAcceptedOperation() = scenario {
        val id = intent.planID
        val source = reader()
        source.checkOnce(intent, code, true)
        val original = source.localRecord(intent)!!
        assertTrue(original.acknowledged && !original.unresolved)
        assertNotNull(journal.cached(peer, project, id, journal.epoch(peer)))
        onStatus = {
            DeviceHistorySync.decodeReply(JSONObject().put("version", 1).put("failure", "unavailable")
                .toString().encodeToByteArray())
            fail("An unavailable status is not a stop")
        }
        expect(DeviceHistorySyncError.UNAVAILABLE) { source.readOnce(id) }
        assertNull(journal.cached(peer, project, id, journal.epoch(peer)))
        onStatus = {}
        for (state in listOf("unknown", "pending", "rejected")) {
            receiptState = state
            expect(DeviceHistorySyncError.INVALID_RESPONSE) { source.readOnce(id) }
            assertEquals(original, source.localRecord(intent))
        }
        receiptState = "accepted"
        assertEquals("本机合成结果", source.readOnce(id).plan!!.checks.single().draft)
        assertEquals(listOf(false, true, false), statusAfter)
        assertEquals(1, operations.count { it == "followStart" })
        assertEquals(5, operations.count { it == "receipt" })
    }

    @Test fun supersededReadIsNotAnAuthoritativeRevocation() = scenario {
        val id = intent.planID
        reader().checkOnce(intent, code, true)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onStatus = { entered.complete(Unit); release.await() }
        val late = scope.async { expect(DeviceHistorySyncError.CONFLICT) { reader().readOnce(id) } }
        entered.await()
        try {
            onStatus = {}
            assertEquals("本机合成结果", reader().readOnce(id).plan!!.checks.single().draft)
        } finally { release.complete(Unit) }
        late.await()
        assertTrue(reader().localRecord(intent)!!.acknowledged)
        assertNotNull(journal.cached(peer, project, id, journal.epoch(peer)))
        assertEquals("本机合成结果", reader(DeviceFollowJournal(root)).readOnce(id).plan!!.checks.single().draft)
        assertEquals(1, operations.count { it == "followStart" })
    }

    @Test fun directoryFencePrecedesNewGrantAndReleasesBeforeMessages() = scenario {
        for (reply in listOf("empty", "prior", "notShared")) {
            val a = intent.copy(planID = UUID.randomUUID())
            currentIntent = a
            projects = listOf(project)
            onStatus = {}
            reader().checkOnce(a, code, true)
            val published = CompletableDeferred<Unit>()
            onStatus = { published.await() }
            val entered = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            projects = if (reply == "empty") emptyList() else listOf(project)
            onDirectory = {
                entered.complete(Unit)
                release.await()
                if (reply == "notShared") throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
            }
            val prior = scope.async {
                expect(DeviceHistorySyncError.NOT_SHARED) { reader().readOnce(a.planID) }
            }
            entered.await()
            val g2 = project.copy(grantID = UUID.randomUUID())
            val b = a.copy(planID = UUID.randomUUID(), folder = "B")
            // Same order as the host. Hold back the new directory until the old
            // validation has either failed closed or released its directory lane.
            val regrant = scope.async(start = CoroutineStart.UNDISPATCHED) {
                lane.withLock {
                    journal.retain(peer, listOf(g2))
                    assertTrue(journal.remember(peer, g2, journal.epoch(peer), b, starting = true))
                }
                published.complete(Unit)
            }
            try { assertFalse(regrant.isCompleted) } finally { release.complete(Unit) }
            regrant.await()
            prior.await()
            onDirectory = {}
            projects = listOf(g2)
            assertNull(reader().localRecord(a))
            assertEquals(b, reader(p = g2).onceHistory().single().intent)
            journal.retain(peer, emptyList())
        }
    }

    @Test fun newSiblingUnderSameGrantWaitsForEarlierDirectoryBeforeStarting() = scenario {
        val a = intent.copy(folder = "A")
        currentIntent = a
        reader().checkOnce(a, code, true)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onDirectory = {
            entered.complete(Unit)
            release.await()
            throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
        }
        val prior = scope.async { expect(DeviceHistorySyncError.NOT_SHARED) { reader().readOnce(a.planID) } }
        entered.await()
        val b = intent.copy(folder = "B", planID = UUID.randomUUID())
        val registered = CompletableDeferred<Unit>()
        val queued = DeviceFollowReader(peer, project, journal, {
            registered.complete(Unit)
            paired
        }, lane) { error("Queued intent outlived its validation") }
        val waiting = scope.async {
            expect(DeviceHistorySyncError.NOT_SHARED) { queued.checkOnce(b, code, true) }
        }
        try {
            registered.await()
            assertTrue(lane.isLocked)
            assertFalse(waiting.isCompleted)
        } finally { release.complete(Unit) }
        prior.await()
        waiting.await()
        assertNull(reader().localRecord(b))
        assertEquals(1, operations.count { it == "followStart" })
        onDirectory = {}
        onStart = { assertFalse(lane.isLocked) }
        onReceipt = { assertFalse(lane.isLocked) }
        onStatus = { assertFalse(lane.isLocked) }
        currentIntent = b
        reader().checkOnce(b, code, true)
        assertEquals(b, reader(DeviceFollowJournal(root)).readOnce(b.planID).intent)
        assertEquals(2, operations.count { it == "followStart" })
    }

    @Test fun failedOrdinaryCleanupCannotLeaveC1ContentOrAllowALateResult() = scenario {
        val source = reader()
        source.checkOnce(intent, code, true)
        val token = journal.epoch(peer)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onStatus = { entered.complete(Unit); release.await() }
        val late = scope.async { expect(DeviceHistorySyncError.NOT_SHARED) { source.readOnce(intent.planID) } }
        entered.await()
        try {
            val failure = runCatching {
                journal.retainWithTasks(peer, emptyList()) { throw java.io.IOException("synthetic cleanup failure") }
            }.exceptionOrNull()
            assertTrue(failure is java.io.IOException)
            assertNotEquals(token, journal.epoch(peer))
            assertNull(journal.cached(peer, project, intent.planID, journal.epoch(peer)))
        } finally { release.complete(Unit) }
        late.await()
        assertNull(source.localRecord(intent))
        assertEquals(1, operations.count { it == "followStart" })
    }

    @Test fun downgradeDropsLiveTextBeforeUnrelatedFileDeletionFails() = scenario {
        val source = reader()
        source.checkOnce(intent, code, true)
        val token = journal.epoch(peer)
        val entry = root.walkTopDown().single { it.isFile }
        val blocker = File(entry.parentFile, "old").apply { check(mkdir()) }
        File(blocker, "occupied").writeText("test")
        val failure = runCatching {
            journal.retain(peer, listOf(project.copy(followVersion = null)))
        }.exceptionOrNull()
        assertTrue(failure is IllegalStateException)
        assertNotEquals(token, journal.epoch(peer))
        assertNull(journal.cached(peer, project, intent.planID, journal.epoch(peer)))
        assertTrue(entry.isFile)
    }

    @Test fun conflictIsTerminalAndCannotTurnIntoAStart() = scenario {
        onStart = { throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT) }
        assertEquals(DeviceFollowReceipt.State.REJECTED, reader().checkOnce(intent, code, true).receipt)
        assertEquals(DeviceFollowReceipt.State.REJECTED, reader(DeviceFollowJournal(root)).readOnce(intent.planID).receipt)
        assertEquals(listOf("directory", "followStart", "directory"), operations)
    }
}
