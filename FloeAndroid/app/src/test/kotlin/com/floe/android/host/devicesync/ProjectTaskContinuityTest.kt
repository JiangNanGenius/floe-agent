// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Only the peer exchange and document destination are synthetic. */
class ProjectTaskContinuityTest {
    private class Peer(val root: File, val scope: CoroutineScope) {
        val id = "a".repeat(64)
        val task = UUID.randomUUID()
        val run = UUID.randomUUID()
        val project = DeviceProject(UUID.randomUUID(), UUID.randomUUID(), "Quotes", true)
        val cache = File(root, "parts").apply { check(mkdir()) }
        val journal = File(root, "requests")
        // Unlike open() (process restart), bound() shares the host's live directory.
        val live = DeviceTaskJournal(journal)
        fun bound(p: DeviceProject = project) =
            ProjectTaskGateway(id, p, live, { paired }) { it(session) }
        val replacement = project.copy(grantID = UUID.randomUUID())
        val item = DeviceRemoteQuestionItem("q", "Name?")
        val question = DeviceRemoteQuestion("ask", task, run, "ask-call",
            questions = listOf(item), createdAtMillis = 0, updatedAtMillis = 0)
        val answer = DeviceRemoteQuestionAnswer(freeText = "A")
        val approval = DeviceRemoteApproval(task, run, project.projectID,
            callID = "call", toolName = "workspace.writeFile", argumentsJSON = "{}".encodeToByteArray())
        val deny = DeviceRemoteApprovalDecision(false)
        var expectedApproval = deny
        var onControl: suspend () -> Unit = {}
        var onQuestionReceipt: (JSONObject) -> Unit = {}
        var persistedQuestion: JSONObject? = null
        var stopResponse: (UUID) -> DeviceRemoteStopReceipt = { DeviceRemoteStopReceipt(it, true) }
        var stopEnvelope: (JSONObject) -> Unit = {}
        var persistedStop: JSONObject? = null
        val sentAnswers = mutableListOf<JSONObject>()
        var path = "报价/清单.csv"
        var finalReply = "完成".encodeToByteArray()
        // Split a UTF-8 character at the 384 KiB protocol boundary.
        val bytes = ("A".repeat(393215) + "单价,🌙\n").encodeToByteArray()
        val hash = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val operations = mutableListOf<String>()
        val offsets = mutableListOf<Long>()
        var authorized = true
        var files = true
        var paired = true
        var lostCreate = false
        var pending = false
        var operationID: String? = null
        var detail = DeviceRemoteTaskDetail(task, "Quotes", lastTerminal = DeviceRemoteTerminalReceipt(
            run, task, DeviceRemoteTerminalOutcome.COMPLETED, true,
        ))
        var onPage: suspend (Long, JSONObject) -> Unit = { _, _ -> }
        var onProgress: suspend (JSONObject) -> Unit = {}
        val session = DeviceV2Session { raw ->
            val req = JSONObject(raw.decodeToString())
            assertEquals(2, req.getInt("version"))
            val op = req.getString("operation")
            operations += op
            val reply = JSONObject().put("version", 2).put("operation", op)
            if (op != "directory") {
                assertEquals(project.projectID, UUID.fromString(req.getString("projectID")))
                assertEquals(project.grantID, UUID.fromString(req.getString("grantID")))
            }
            when (op) {
                "create", "receipt" -> {
                    if (op == "create") {
                        assertNull(operationID)
                        operationID = req.getString("operationID")
                        if (lostCreate) throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
                    } else {
                        assertFalse(req.has("text"))
                        assertEquals(operationID, req.getString("operationID"))
                    }
                    val saved = (persistedStop ?: persistedQuestion).takeIf { op == "receipt" }
                    if (saved != null) {
                        assertFalse(req.has("command"))
                        val adjust = if (persistedStop != null) stopEnvelope else onQuestionReceipt
                        reply.put("receipt", JSONObject(saved.toString()).also(adjust))
                    } else {
                        val receipt = JSONObject().put("operationID", operationID)
                        if (pending) receipt.put("state", "pending")
                        else receipt.put("state", "accepted").put("conversationID", task.toString()).put("runID", run.toString())
                        reply.put("receipt", receipt)
                    }
                }
                "control" -> {
                    val id = UUID.fromString(req.getString("operationID"))
                    val cmd = DeviceRemoteControlRequest.decode(req.getJSONObject("command").toString().encodeToByteArray())
                    assertEquals(task, cmd.conversationID)
                    assertEquals(run, cmd.runID)
                    assertEquals(id, cmd.operationID)
                    val response = when (cmd) {
                        is DeviceRemoteControlRequest.Stop -> DeviceRemoteControlResponse.Stop(stopResponse(id))
                        is DeviceRemoteControlRequest.ResolveApproval -> {
                            assertEquals(expectedApproval, cmd.decision)
                            assertEquals(detail.pendingApproval?.callID, cmd.callID)
                            DeviceRemoteControlResponse.Approval(
                                DeviceRemoteApprovalReceipt(id, DeviceRemoteApprovalResolution.ACCEPTED))
                        }
                        is DeviceRemoteControlRequest.AnswerQuestion -> {
                            assertEquals(question.target(item), cmd.target)
                            sentAnswers += req.getJSONObject("command").getJSONObject("answer")
                            DeviceRemoteControlResponse.Question(DeviceRemoteQuestionReceipt(id, true))
                        }
                        is DeviceRemoteControlRequest.CancelQuestion -> {
                            assertEquals(question.requestID, cmd.requestID)
                            DeviceRemoteControlResponse.Question(DeviceRemoteQuestionReceipt(id, true))
                        }
                        else -> error("Unexpected mutation")
                    }
                    val receipt = JSONObject().put("operationID", id.toString()).put("state", "accepted")
                        .put("conversationID", task.toString()).put("runID", run.toString())
                        .put("response", JSONObject(response.encode().decodeToString()))
                    if (response is DeviceRemoteControlResponse.Question) {
                        operationID = req.getString("operationID")
                        persistedQuestion = JSONObject(receipt.toString())
                        onQuestionReceipt(receipt)
                    }
                    if (response is DeviceRemoteControlResponse.Stop) {
                        operationID = req.getString("operationID")
                        persistedStop = JSONObject(receipt.toString())
                        stopEnvelope(receipt)
                    }
                    onControl()
                    reply.put("receipt", receipt)
                }
                "progress" -> {
                    assertEquals(task, UUID.fromString(req.getString("conversationID")))
                    onProgress(req)
                    reply.put("nextCursor", "c${operations.size}").put("changed", true).put("detail", detail.encode())
                }
                "result" -> {
                    assertEquals(task, UUID.fromString(req.getString("conversationID")))
                    assertEquals(run, UUID.fromString(req.getString("runID")))
                    if (req.has("path")) assertEquals(path, req.getString("path"))
                    val start = req.getLong("offset")
                    offsets += start
                    val data = if (req.has("path")) bytes else finalReply
                    val end = minOf(start.toInt() + 393216, data.size)
                    val digest = if (req.has("path")) hash else
                        MessageDigest.getInstance("SHA-256").digest(data).joinToString("") { "%02x".format(it) }
                    reply.put("size", data.size).put("offset", start).put("digest", digest)
                        .put("bytes", Base64.getEncoder().encodeToString(data.copyOfRange(start.toInt(), end)))
                        .put("hasMore", end < data.size)
                    onPage(start, reply)
                }
                "directory" -> {
                    val rows = JSONArray()
                    if (authorized) rows.put(JSONObject().put("projectID", project.projectID.toString())
                        .put("grantID", project.grantID.toString()).put("name", project.name).put("files", files))
                    reply.put("projects", rows)
                }
                else -> error("Unexpected operation: $op")
            }
            reply.toString().encodeToByteArray()
        }

        fun open(p: DeviceProject = project) = ProjectTaskGateway(id, p,
            DeviceTaskJournal(journal).apply { retain(id, listOf(p)) }, { paired }) { it(session) }
        fun screen(g: ProjectTaskGateway) = DeviceRemoteTaskDetailController(g, id, task, scope)
        suspend fun directory(owner: String): List<DeviceProject> {
            assertEquals(id, owner)
            return session.directory().also { DeviceTaskJournal(journal).retain(owner, it) }
        }
        suspend fun refused(reason: DeviceHistorySyncError, action: suspend () -> Unit) {
            try {
                action()
                fail("Expected $reason")
            } catch (e: DeviceHistorySyncException) {
                assertEquals(reason, e.error)
            }
            assertTrue(checkNotNull(cache.list()).isEmpty())
        }
    }

    private fun scenario(body: suspend Peer.() -> Unit) = runBlocking {
        val root = Files.createTempDirectory("project-task-").toFile()
        try {
            withTimeout(15_000) { Peer(root, this).body() }
        } finally { root.deleteRecursively() }
    }

    @Test fun completeFileReviewsKeepBothTailsAndAllowOnlyTheReviewedRequest() = scenario {
        val gateway = open()
        val controller = screen(gateway)
        val limit = DeviceRemoteControlLimits.MAXIMUM_APPROVAL_TEXT_BYTES
        val exact = "中".repeat((limit - 5) / 3) + "🌙!"
        assertEquals(limit, exact.encodeToByteArray().size)
        val tail = "x".repeat(23_999) + "🌙中文末尾"
        val samples = listOf("x".repeat(23_999) + "A", "x".repeat(24_000) + "B", tail, exact)
        for ((i, value) in samples.withIndex()) {
            val original = samples[(i + 1) % samples.size]
            detail = DeviceRemoteTaskDetail(task, "Review", run = DeviceRemoteRunSnapshot(run, 0),
                pendingApproval = approval.copy(path = "报价.txt", previousText = original, text = value))
            controller.refresh()
            val card = checkNotNull(controller.state.value.detail?.pendingApproval)
            assertEquals(original, card.previousText)
            assertEquals(value, card.text)
            assertFalse(card.previewTruncated)
            assertTrue(card.canAllow)
            assertEquals(card.reviewKey, checkNotNull(detail.pendingApproval).reviewKey)
        }
        val card = checkNotNull(controller.state.value.detail?.pendingApproval)
        expectedApproval = DeviceRemoteApprovalDecision.allow()
        controller.resolveApproval(card, expectedApproval)
        assertEquals(1, operations.count { it == "control" })
    }

    @Test fun clippingEitherFileBodyOrPathBlocksAllowButPreservesDenial() {
        for (side in listOf("original", "replacement", "path", "host")) scenario {
            val limit = DeviceRemoteControlLimits.MAXIMUM_APPROVAL_TEXT_BYTES
            val prefix = "x".repeat(limit - 3)
            val tooLong = prefix + "🌙"
            assertEquals(limit + 1, tooLong.encodeToByteArray().size)
            val raw = approval.copy(
                previousText = if (side == "original") tooLong else "旧文",
                text = if (side == "replacement") tooLong else "新文",
                path = if (side == "path") "a".repeat(1025) else "报价.txt",
                canAllow = side != "host",
                rememberFileScopes = if (side == "host") emptyList() else listOf(DeviceRemoteFileGrantScope.TASK),
                rememberToolScopes = if (side == "host") emptyList() else listOf(DeviceRemoteToolGrantScope.PROJECT),
            )
            detail = DeviceRemoteTaskDetail(task, "Review", run = DeviceRemoteRunSnapshot(run, 0), pendingApproval = raw)
            val gateway = open()
            val controller = screen(gateway)
            controller.refresh()
            val card = checkNotNull(controller.state.value.detail?.pendingApproval)
            assertEquals(side != "host", card.previewTruncated)
            assertFalse(card.canAllow)
            assertTrue(card.rememberFileScopes.isEmpty() && card.rememberToolScopes.isEmpty())
            assertEquals(if (side == "original") prefix else "旧文", card.previousText)
            assertEquals(if (side == "replacement") prefix else "新文", card.text)
            assertEquals(card, card.validated())
            assertFalse(card.encode().has("previewTruncated"))
            assertFalse(DeviceRemoteApproval.decode(card.encode()).validated().canAllow)
            refused(DeviceHistorySyncError.INVALID_RESPONSE) {
                controller.resolveApproval(card, DeviceRemoteApprovalDecision.allow())
            }
            refused(DeviceHistorySyncError.INVALID_RESPONSE) {
                gateway.resolveRemoteApproval(id, raw, DeviceRemoteApprovalDecision.allow())
            }
            assertNull(gateway.local().pending)
            assertFalse("control" in operations)
            controller.resolveApproval(card, deny)
            assertEquals(1, operations.count { it == "control" })
        }
    }

    @Test fun replacementReviewRejectsLateActionsEvenWhenCallIDIsReused() = scenario {
        val gateway = open()
        val controller = screen(gateway)
        val prefix = "x".repeat(24_000)
        val initial = approval.copy(path = "a.txt", previousText = "旧文", text = prefix + "A")
        detail = DeviceRemoteTaskDetail(task, "Review", run = DeviceRemoteRunSnapshot(run, 0), pendingApproval = initial)
        controller.refresh()
        val first = checkNotNull(controller.state.value.detail?.pendingApproval)
        controller.refresh()
        val unchanged = checkNotNull(controller.state.value.detail?.pendingApproval)
        assertNotSame(first.argumentsJSON, unchanged.argumentsJSON)
        assertEquals(first.reviewKey, unchanged.reviewKey)
        for (next in listOf(initial.copy(text = prefix + "B"), initial.copy(previousText = "别的原文"),
            initial.copy(callID = "call-2"), initial.copy(canAllow = false),
            initial.copy(argumentsJSON = """{"change":1}""".encodeToByteArray()))) {
            detail = detail.copy(pendingApproval = next)
            controller.refresh()
            val current = checkNotNull(controller.state.value.detail?.pendingApproval)
            assertNotEquals(first.reviewKey, current.reviewKey)
            controller.resolveApproval(first, DeviceRemoteApprovalDecision.allow())
            controller.resolveApproval(first, deny)
            refused(DeviceHistorySyncError.CONFLICT) {
                gateway.resolveRemoteApproval(id, first, DeviceRemoteApprovalDecision.allow())
            }
            assertNull(gateway.local().pending)
            assertFalse("control" in operations)
        }
        controller.resolveApproval(checkNotNull(controller.state.value.detail?.pendingApproval), deny)
        assertEquals(1, operations.count { it == "control" })
    }

    @Test fun busyStopKeepsThePendingApprovalAndDoesNotBlockCompletedOutput() = scenario {
        val gateway = open()
        val completed = detail
        detail = DeviceRemoteTaskDetail(task, "Quotes", run = DeviceRemoteRunSnapshot(run, 0), pendingApproval = approval)
        val controller = screen(gateway)
        controller.refresh()
        onControl = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
        controller.resolveApproval(approval, deny)
        val original = checkNotNull(gateway.local().pending)
        assertEquals("resolveApproval", JSONObject(original).getJSONObject("command").getString("operation"))
        controller.stopTask(run)
        controller.refresh()
        with(controller.state.value) {
            assertFalse(isStopping)
            assertFalse(actionInFlight)
            assertNull(stoppingRunID)
            assertEquals(DeviceRemoteNotice.Failed(DeviceRemoteAction.STOP), notice)
        }
        assertEquals(original, gateway.local().pending)
        detail = completed
        controller.refresh()
        assertNull(controller.state.value.notice)
        assertEquals(run, controller.state.value.resultRunID)
        assertEquals(1, operations.count { it == "control" })
    }

    @Test fun rejectedStopAndHostFailureDoNotLatchTheRound() {
        for (mode in listOf("inner", "outer", "busy", "conflict", "io")) scenario {
            val gateway = open()
            detail = DeviceRemoteTaskDetail(task, "Quotes", run = DeviceRemoteRunSnapshot(run, 0))
            val controller = screen(gateway)
            controller.refresh()
            stopResponse = { DeviceRemoteStopReceipt(it, mode != "inner") }
            stopEnvelope = { if (mode == "outer") it.put("state", "rejected") }
            onControl = {
                when (mode) {
                    "busy" -> throw DeviceHistorySyncException(DeviceHistorySyncError.BUSY)
                    "conflict" -> throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
                    "io" -> throw java.io.IOException("lost reply")
                    else -> Unit
                }
            }
            controller.stopTask(run)
            controller.refresh()
            val expected = if (mode == "io") DeviceRemoteNotice.Unconfirmed(DeviceRemoteAction.STOP)
                else DeviceRemoteNotice.Failed(DeviceRemoteAction.STOP)
            assertEquals(expected, controller.state.value.notice)
            assertTrue(controller.state.value.canInteractWithRun)
            assertNull(controller.state.value.stoppingRunID)
            assertEquals(mode in listOf("busy", "conflict", "io"), gateway.local().pending != null)
            detail = detail.copy(run = DeviceRemoteRunSnapshot(UUID.randomUUID(), 1))
            controller.refresh()
            assertNull(controller.state.value.notice)
            assertTrue(controller.state.value.canInteractWithRun)
            assertEquals(1, operations.count { it == "control" })
        }
    }

    @Test fun pendingUnknownAndIncompleteStopReopenOnlyByOriginalReceipt() {
        for (mode in listOf("pending", "unknown", "missing", "lost")) scenario {
            val gateway = open()
            detail = DeviceRemoteTaskDetail(task, "Quotes", run = DeviceRemoteRunSnapshot(run, 0))
            val controller = screen(gateway)
            controller.refresh()
            stopEnvelope = { row ->
                row.remove("response")
                if (mode == "pending" || mode == "unknown") row.put("state", mode)
            }
            if (mode == "lost") onControl = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
            controller.stopTask(run)
            assertEquals(DeviceRemoteNotice.Unconfirmed(DeviceRemoteAction.STOP), controller.state.value.notice)
            assertFalse(controller.state.value.isStopping)
            val original = checkNotNull(gateway.local().pending)
            assertEquals(operationID, JSONObject(original).getString("operationID"))
            val reopened = open()
            if (mode == "missing" || mode == "lost") {
                refused(DeviceHistorySyncError.INVALID_RESPONSE) { reopened.reconcile() }
            } else assertEquals(mode, reopened.reconcile().state)
            assertEquals(original, reopened.local().pending)
            stopEnvelope = {}
            assertEquals("accepted", reopened.reconcile().state)
            assertNull(reopened.local().pending)
            assertEquals(2, operations.count { it == "receipt" })
            assertEquals(1, operations.count { it == "control" })
        }
    }

    private suspend fun Peer.loseStopReceipt(state: String): DeviceRemoteControlRequest.Stop {
        val gateway = open()
        gateway.create("Original task")
        detail = DeviceRemoteTaskDetail(task, "Quotes", run = DeviceRemoteRunSnapshot(run, 0))
        val controller = screen(gateway)
        controller.refresh()
        onControl = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
        controller.stopTask(run)
        onControl = {}
        stopEnvelope = { row ->
            row.put("state", state)
            row.remove("response")
            row.remove("conversationID")
            row.remove("runID")
        }
        return checkNotNull(gateway.local().pendingStop()).also {
            assertEquals(DeviceRemoteControlRequest.Stop(UUID.fromString(checkNotNull(operationID)), task, run), it)
        }
    }

    @Test fun lostStopRechecksOriginalRoundAndReleasesOnlyConfirmedTerminals() {
        for (state in listOf("pending", "unknown")) for (outcome in listOf(
            DeviceRemoteTerminalOutcome.COMPLETED, DeviceRemoteTerminalOutcome.FAILED,
            DeviceRemoteTerminalOutcome.CANCELLED,
        )) scenario {
            val end = checkNotNull(detail.lastTerminal).copy(outcome = outcome)
            val stop = loseStopReceipt(state)
            detail = detail.copy(run = null, lastTerminal = end)
            val reopened = open()
            val original = checkNotNull(reopened.local().pending)
            val before = operations.size
            onProgress = { assertFalse(it.has("after")) }
            assertEquals(state, reopened.reconcile(retry = true, expected = original).state)
            assertEquals(listOf("receipt", "progress"), operations.drop(before))
            assertEquals(listOf(task), reopened.local().tasks)
            assertNull(reopened.local().pending)
            val next = open()
            val controller = screen(next)
            controller.refresh()
            assertEquals(outcome, controller.state.value.visibleTerminal?.outcome)
            assertNull(controller.state.value.notice)
            if (outcome == DeviceRemoteTerminalOutcome.COMPLETED) {
                assertEquals(run, controller.state.value.resultRunID)
                val saved = ByteArrayOutputStream()
                next.stageResult(cache, task, run, null).save(this::directory) { saved }
                assertArrayEquals(finalReply, saved.toByteArray())
            } else {
                assertNull(controller.state.value.resultRunID)
                refused(DeviceHistorySyncError.NOT_SHARED) { next.stageResult(cache, task, run, null) }
                assertFalse("result" in operations)
            }
            operationID = null
            assertEquals("accepted", next.create("Another explicit task").state)
            assertNotEquals(stop.operationID, UUID.fromString(checkNotNull(operationID)))
            assertEquals(2, operations.count { it == "create" })
            assertEquals(1, operations.count { it == "control" })
        }
    }

    @Test fun uncertainStopNeverReplaysAndOnlyItsExactLocalWaitCanBeDismissed() = scenario {
        val end = checkNotNull(detail.lastTerminal)
        val stop = loseStopReceipt("unknown")
        val reopened = open()
        val original = checkNotNull(reopened.local().pending)
        for (snapshot in listOf(detail,
            detail.copy(run = null, lastTerminal = end.copy(confirmed = false)),
            detail.copy(run = null, lastTerminal = end.copy(runID = UUID.randomUUID())),
            detail.copy(run = null, lastTerminal = end.copy(outcome = DeviceRemoteTerminalOutcome.PAUSED)))) {
            detail = snapshot
            assertEquals("unknown", reopened.reconcile(retry = true).state)
            assertEquals(original, reopened.local().pending)
        }
        onProgress = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        assertEquals("unknown", reopened.reconcile().state)
        assertEquals("directory", operations.last())
        val before = operations.toList()
        refused(DeviceHistorySyncError.BUSY) { reopened.create("Do not send") }
        refused(DeviceHistorySyncError.CONFLICT) { reopened.dismissStopWait(stop.copy(operationID = UUID.randomUUID())) }
        assertEquals(original, reopened.local().pending)
        reopened.dismissStopWait(stop)
        assertEquals(before, operations)
        assertNull(open().local().pending)
        assertEquals(listOf(task), reopened.local().tasks)
        assertEquals(1, operations.count { it == "control" })
        operationID = null
        pending = true
        assertEquals("pending", reopened.create("New request").state)
        val newRequest = checkNotNull(reopened.local().pending)
        refused(DeviceHistorySyncError.CONFLICT) { reopened.dismissStopWait(stop) }
        refused(DeviceHistorySyncError.CONFLICT) { reopened.reconcile(retry = true, expected = original) }
        assertEquals(newRequest, reopened.local().pending)
        assertEquals(before + "create", operations)
    }

    @Test fun lateStopTerminalCannotRetireANewerRequestOrAnotherGrant() {
        for (regrant in listOf(false, true)) scenario {
            val completed = detail
            val stop = loseStopReceipt("pending")
            live.retain(id, listOf(project))
            val gateway = bound()
            val next = if (regrant) replacement else project
            val other = DeviceTaskCommand.create(next, "B")
            detail = completed
            onProgress = {
                if (regrant) live.retain(id, listOf(replacement))
                else live.endStopWait(id, project, stop)
                live.begin(id, next, other)
            }
            val reason = if (regrant) DeviceHistorySyncError.NOT_SHARED else DeviceHistorySyncError.CONFLICT
            refused(reason) { gateway.reconcile() }
            refused(reason) { gateway.dismissStopWait(stop) }
            assertEquals(other, bound(next).local().pending)
            assertEquals(1, operations.count { it == "control" })
        }
    }

    @Test fun stopRacingCompletionUsesTheConfirmedOutcomeEvenIfStopWasDeclined() {
        for (accepted in listOf(false, true)) for (outcome in listOf(
            DeviceRemoteTerminalOutcome.COMPLETED, DeviceRemoteTerminalOutcome.FAILED,
            DeviceRemoteTerminalOutcome.CANCELLED,
        )) scenario {
            val gateway = open()
            val end = checkNotNull(detail.lastTerminal).copy(outcome = outcome)
            detail = DeviceRemoteTaskDetail(task, "Quotes", run = DeviceRemoteRunSnapshot(run, 0))
            val controller = screen(gateway)
            controller.refresh()
            stopResponse = { DeviceRemoteStopReceipt(it, accepted, if (accepted) null else end) }
            onControl = { detail = detail.copy(run = null, lastTerminal = end) }
            controller.stopTask(run)
            controller.refresh()
            with(controller.state.value) {
                assertFalse(isStopping)
                assertEquals(outcome, visibleTerminal?.outcome)
                assertEquals(if (accepted && outcome == DeviceRemoteTerminalOutcome.CANCELLED)
                    DeviceRemoteNotice.Stopped else null, notice)
                assertEquals(if (outcome == DeviceRemoteTerminalOutcome.COMPLETED) run else null, resultRunID)
            }
            assertNull(gateway.local().pending)
            assertEquals(1, operations.count { it == "control" })
        }
    }

    @Test fun stopDoesNotMaskAnotherRoundsTerminalWithoutALiveRun() = scenario {
        val gateway = open()
        val next = UUID.randomUUID()
        val end = detail.copy(lastTerminal = checkNotNull(detail.lastTerminal).copy(runID = next))
        detail = DeviceRemoteTaskDetail(task, "Quotes", run = DeviceRemoteRunSnapshot(run, 0))
        val controller = screen(gateway)
        controller.refresh()
        controller.stopTask(run)
        assertTrue(controller.state.value.isStopping)
        controller.stopTask(run)
        detail = end
        controller.refresh()
        with(controller.state.value) {
            assertFalse(isStopping)
            assertNull(stoppingRunID)
            assertNull(notice)
            assertEquals(next, resultRunID)
        }
        assertEquals(1, operations.count { it == "control" })
    }

    @Test fun pendingStopUsesHostCancellationProgressAndOnlyReadsTheOldOperation() = scenario {
        val gateway = open()
        val controller = screen(gateway)
        val terminal = checkNotNull(detail.lastTerminal).copy(outcome = DeviceRemoteTerminalOutcome.CANCELLED)
        detail = DeviceRemoteTaskDetail(task, "Quotes", run = DeviceRemoteRunSnapshot(run, 0))
        controller.refresh()
        stopEnvelope = { row -> row.put("state", "pending"); row.remove("response") }
        controller.stopTask(run)
        assertFalse(controller.state.value.isStopping)
        assertNotNull(gateway.local().pending)
        detail = detail.copy(run = DeviceRemoteRunSnapshot(run, 0, phase = DeviceRemoteRunPhase.CANCELLING))
        controller.refresh()
        assertTrue(controller.state.value.isStopping)
        assertNull(controller.state.value.notice)
        controller.stopTask(run)
        detail = detail.copy(run = null, lastTerminal = terminal)
        controller.refresh()
        assertFalse(controller.state.value.isStopping)
        assertEquals(DeviceRemoteTerminalOutcome.CANCELLED, controller.state.value.visibleTerminal?.outcome)
        assertNotNull(gateway.local().pending)
        stopEnvelope = { row -> row.getJSONObject("response").getJSONObject("stop").put("terminal", terminal.encode()) }
        assertEquals("accepted", gateway.reconcile().state)
        assertNull(gateway.local().pending)
        assertEquals(1, operations.count { it == "receipt" })
        assertEquals(1, operations.count { it == "control" })
    }

    @Test fun cancelledStopAwaitReleasesTheActionButKeepsTheJournal() = scenario {
        val gateway = open()
        val controller = screen(gateway)
        detail = DeviceRemoteTaskDetail(task, "Quotes", run = DeviceRemoteRunSnapshot(run, 0))
        controller.refresh()
        val sent = CompletableDeferred<Unit>()
        onControl = { sent.complete(Unit); kotlinx.coroutines.awaitCancellation() }
        val stop = scope.async { controller.stopTask(run) }
        sent.await()
        stop.cancelAndJoin()
        assertFalse(controller.state.value.actionInFlight)
        assertFalse(controller.state.value.isStopping)
        val original = checkNotNull(gateway.local().pending)
        controller.refresh()
        assertEquals(original, gateway.local().pending)
        assertEquals("accepted", gateway.reconcile().state)
        assertNull(gateway.local().pending)
        assertEquals(1, operations.count { it == "control" })
    }

    @Test fun lateStopAfterResumeCannotLatchOrLabelANewerRun() {
        for (accepted in listOf(false, true)) scenario {
            val gateway = open()
            val next = UUID.randomUUID()
            val held = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            val delayed = object : DeviceRemoteTaskGateway by gateway {
                override suspend fun stopRemoteTask(peerId: String, taskId: UUID, runID: UUID): DeviceRemoteStopReceipt {
                    val receipt = gateway.stopRemoteTask(peerId, taskId, runID)
                    held.complete(Unit)
                    release.await()
                    return receipt
                }
            }
            stopResponse = { DeviceRemoteStopReceipt(it, accepted) }
            detail = DeviceRemoteTaskDetail(task, "Quotes", run = DeviceRemoteRunSnapshot(run, 0))
            val controller = DeviceRemoteTaskDetailController(delayed, id, task, scope, 60_000L)
            controller.setVisible(true)
            try {
                controller.setForeground(true)
                controller.state.first { it.canInteractWithRun }
                val stop = scope.async { controller.stopTask(run) }
                held.await()
                assertTrue(controller.state.value.actionInFlight)
                assertFalse(controller.state.value.isStopping)
                controller.stopTask(run)
                controller.setForeground(false)
                detail = detail.copy(run = DeviceRemoteRunSnapshot(next, 1))
                controller.setForeground(true)
                controller.state.first { !it.rechecking && it.detail?.run?.runID == next }
                release.complete(Unit)
                stop.await()
                controller.state.first { it.canInteractWithRun }
                assertNull(controller.state.value.notice)
                assertNull(controller.state.value.stoppingRunID)
                controller.stopTask(run)
                assertEquals(1, operations.count { it == "control" })
            } finally {
                release.complete(Unit)
                controller.setVisible(false)
            }
        }
    }

    @Test fun lateStopAndSameRoundRefreshKeepSaveAsUntilTheGrantChanges() = scenario {
        live.retain(id, listOf(project))
        val gateway = bound()
        val completed = detail
        detail = DeviceRemoteTaskDetail(task, "Quotes", run = DeviceRemoteRunSnapshot(run, 0))
        val received = CompletableDeferred<Unit>()
        val deliver = CompletableDeferred<Unit>()
        // Delay delivery to the controller only. The real gateway must have
        // released its request mutex before a progress read can overtake it.
        val delayed = object : DeviceRemoteTaskGateway by gateway {
            override suspend fun stopRemoteTask(peerId: String, taskId: UUID, runID: UUID): DeviceRemoteStopReceipt {
                val receipt = gateway.stopRemoteTask(peerId, taskId, runID)
                received.complete(Unit)
                deliver.await()
                return receipt
            }
        }
        val controller = DeviceRemoteTaskDetailController(delayed, id, task, scope)
        controller.refresh()
        val stop = scope.async { controller.stopTask(run) }
        try {
            received.await()
            detail = completed
            controller.refresh()
            with(controller.state.value) {
                assertEquals(DeviceRemoteTerminalOutcome.COMPLETED, visibleTerminal?.outcome)
                assertTrue(actionInFlight)
                assertNull(resultRunID)
            }
        } finally { deliver.complete(Unit) }
        stop.await()
        assertEquals(run, controller.state.value.resultRunID)
        assertFalse(controller.state.value.isStopping)
        assertNull(controller.state.value.notice)

        path = "资料/交付.pdf"
        val previous = gateway.stageResult(cache, task, run, path)
        val saved = ByteArrayOutputStream()
        previous.save(this::directory, keepPreview = true) { saved }
        onPage = { _, _ -> throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        try {
            gateway.stageResult(cache, task, run, path)
            fail("Missing path")
        } catch (e: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.NOT_SHARED, e.error)
        }
        onPage = { _, _ -> }
        val retry = gateway.stageResult(cache, task, run, path)
        try {
            retry.save(this::directory, destinationKey = "first") { throw java.io.IOException("provider") }
            fail("Destination rejected")
        } catch (_: java.io.IOException) {
            assertTrue(retry.canSaveAs)
        }
        val before = operations.toList()
        controller.stopTask(run) // A stale confirmation cannot operate on a completed round.
        controller.refresh()
        assertEquals(before + "progress", operations)
        assertEquals(run, controller.state.value.resultRunID)
        assertNull(controller.state.value.notice)
        assertTrue(previous.canView(id, task, run, path))
        assertTrue(retry.canSaveAs)

        live.retain(id, listOf(replacement))
        controller.refresh()
        assertEquals(DeviceRemoteNotice.Revoked, controller.state.value.notice)
        assertNull(controller.state.value.resultRunID)
        assertFalse(previous.canView(id, task, run, path))
        assertFalse(retry.canSaveAs)
        try {
            retry.save(this::directory, destinationKey = "second") { error("Old grant opened a document") }
            fail("Old grant saved")
        } catch (e: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.NOT_SHARED, e.error)
        }
        previous.discard()
        assertFalse(cache.walkTopDown().any { it.isFile })
        assertArrayEquals(bytes, saved.toByteArray())
        assertEquals(before + "progress", operations)
        assertEquals(1, operations.count { it == "control" })
    }

    @Test fun saveOriginalRunAcrossChunksThenRevokeKeepsUsersCopy() = scenario {
        val gateway = open()
        gateway.create("Read the quote")
        val controller = screen(gateway)
        controller.refresh()
        assertEquals(run, controller.state.value.resultRunID)
        val destination = File(root, "saved.csv")
        val transfer = gateway.stageResult(cache, task, run, path)
        assertEquals(listOf(0L, 393216L), offsets)
        assertEquals(bytes.size.toLong(), transfer.save(this::directory) { destination.outputStream() })
        assertArrayEquals(bytes, destination.readBytes())
        authorized = false
        directory(id)
        onProgress = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        controller.refresh()
        assertNull(controller.state.value.detail)
        assertNull(controller.state.value.resultRunID)
        assertTrue(open().local().tasks.isEmpty())
        assertTrue(checkNotNull(cache.list()).isEmpty())
        assertArrayEquals(bytes, destination.readBytes())
    }

    @Test fun viewingUsesOnlySavedRoundBytesAndNeverHandsOffTheUserDestination() = scenario {
        path = "图纸/报价 版本二.DOCX"
        val gateway = open()
        screen(gateway).refresh()
        val user = File(root, "renamed.docx")
        val result = gateway.stageResult(cache, task, run, path)
        assertEquals("报价 版本二.DOCX", result.displayName)
        result.save(this::directory, keepPreview = true) { user.outputStream() }
        assertArrayEquals(bytes, user.readBytes())
        user.writeText("user edits")
        val before = operations.toList()
        var copy: File? = null
        result.view(this::directory) {
            copy = it
            assertEquals(result.displayName, it.name)
            assertEquals(File(cache, "message-attachment-previews"), it.parentFile!!.parentFile)
            assertArrayEquals(bytes, it.readBytes())
        }
        assertEquals(before + listOf("directory", "progress"), operations)
        // No viewer result is a completion receipt. Reopening is an explicit second tap.
        assertTrue(result.hasPreview)
        result.discard()
        assertFalse(checkNotNull(copy).exists())
        assertEquals("user edits", user.readText())
        assertEquals(listOf(0L, 393216L), offsets)
    }

    private fun Peer.recordSiblingApproval(sibling: UUID): DeviceTaskJournal.State {
        for (t in listOf(sibling, task)) {
            val create = DeviceTaskCommand.create(project, "A")
            live.begin(id, project, create)
            live.finish(id, project, create, DeviceTaskReceipt("accepted", t, UUID.randomUUID(), null))
        }
        val pendingControl = DeviceTaskCommand.control(project, DeviceRemoteControlRequest.ResolveApproval(
            UUID.randomUUID(), sibling, UUID.randomUUID(), approval.callID, deny))
        live.begin(id, project, pendingControl)
        return DeviceTaskJournal.State(pendingControl, listOf(task, sibling))
    }

    @Test fun missingResultPathKeepsSiblingReceiptAndOnlyTheMatchingVerifiedCopy() = scenario {
        live.retain(id, listOf(project))
        val gateway = bound()
        val sibling = UUID.randomUUID()
        val expected = recordSiblingApproval(sibling)
        screen(gateway).refresh()
        path = "报价/同名.pdf"
        val original = gateway.stageResult(cache, task, run, path)
        original.save(this::directory, keepPreview = true) { ByteArrayOutputStream() }
        assertTrue(original.canView(id, task, run, path))
        assertFalse(original.canView("b".repeat(64), task, run, path))
        assertFalse(original.canView(id, task, run, null))
        assertFalse(original.canView(id, task, run, "旧版/同名.pdf"))
        assertFalse(original.canView(id, sibling, run, path))
        assertFalse(original.canView(id, task, UUID.randomUUID(), path))
        val before = operations.toList()
        onPage = { _, _ -> throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        try {
            gateway.stageResult(cache, task, run, path)
            fail("Missing path")
        } catch (e: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.NOT_SHARED, e.error)
        }
        assertEquals(expected, gateway.local())
        assertTrue(original.canView(id, task, run, path))
        val viewed = original.viewBytes(this::directory)
        assertArrayEquals(bytes, viewed)
        assertEquals(before + listOf("result", "directory", "progress"), operations)
        assertEquals(expected, gateway.local())
        original.discard()
        assertFalse(cache.walkTopDown().any { it.isFile })
    }

    private suspend fun ProjectTaskGateway.StagedResult.viewBytes(
        directory: suspend (String) -> List<DeviceProject>,
    ): ByteArray {
        var viewed: ByteArray? = null
        view(directory) { viewed = it.readBytes() }
        return checkNotNull(viewed)
    }

    @Test fun sameLengthRefetchFailureOrCancellationKeepsOldBytesUntilReplacement() = scenario {
        val gateway = open()
        screen(gateway).refresh()
        path = "报价/同名.pdf"
        val original = gateway.stageResult(cache, task, run, path)
        val user = File(root, "kept.pdf")
        original.save(this::directory, keepPreview = true) { user.outputStream() }
        val changed = bytes.copyOf().apply { this[0] = 66 }
        val digest = MessageDigest.getInstance("SHA-256").digest(changed).joinToString("") { "%02x".format(it) }
        val waiting = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        var fault = "digest"
        onPage = { offset, row ->
            val start = offset.toInt()
            val page = changed.copyOfRange(start, minOf(start + 393216, changed.size))
            row.put("bytes", Base64.getEncoder().encodeToString(page))
                .put("digest", if (offset > 0 && fault == "digest") hash else digest)
            if (offset > 0 && fault == "cancel") {
                waiting.complete(Unit)
                release.await()
            }
        }
        try {
            gateway.stageResult(cache, task, run, path)
            fail("Mixed digest")
        } catch (e: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.INVALID_RESPONSE, e.error)
        }
        assertTrue(original.canView(id, task, run, path))
        fault = "cancel"
        val job = scope.async { gateway.stageResult(cache, task, run, path) }
        waiting.await()
        job.cancelAndJoin()
        assertTrue(original.canView(id, task, run, path))
        fault = "valid"
        val dismissed = gateway.stageResult(cache, task, run, path)
        dismissed.discard() // Picker dismissed before opening a destination.
        assertEquals(1, cache.walkTopDown().count { it.isFile })
        assertArrayEquals(bytes, original.viewBytes(this::directory))
        val replacement = gateway.stageResult(cache, task, run, path)
        try {
            replacement.save(this::directory, keepPreview = true, destinationKey = "failed") {
                throw java.io.IOException("provider refused")
            }
            fail("Failed destination")
        } catch (_: java.io.IOException) {
            assertTrue(replacement.canSaveAs)
        }
        assertArrayEquals(bytes, original.viewBytes(this::directory))
        val other = ByteArrayOutputStream()
        replacement.save(this::directory, keepPreview = true, destinationKey = "other") { other }
        original.discard()
        assertFalse(original.canView(id, task, run, path))
        assertTrue(replacement.canView(id, task, run, path))
        assertArrayEquals(changed, other.toByteArray())
        assertArrayEquals(changed, replacement.viewBytes(this::directory))
        assertArrayEquals(bytes, user.readBytes())
        assertEquals(List(5) { listOf(0L, 393216L) }.flatten(), offsets)
        replacement.discard()
        assertFalse(cache.walkTopDown().any { it.isFile })
    }

    @Test fun regrantDuringRefetchFencesEvenTheLastSavedPreview() = scenario {
        live.retain(id, listOf(project))
        val gateway = bound()
        screen(gateway).refresh()
        path = "报价/同名.pdf"
        val original = gateway.stageResult(cache, task, run, path)
        val user = File(root, "kept.pdf")
        original.save(this::directory, keepPreview = true) { user.outputStream() }
        onPage = { offset, _ -> if (offset > 0) live.retain(id, listOf(replacement)) }
        try {
            gateway.stageResult(cache, task, run, path)
            fail("Replaced grant")
        } catch (e: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.NOT_SHARED, e.error)
        }
        assertFalse(original.canView(id, task, run, path))
        live.retain(id, listOf(project))
        assertFalse(original.canView(id, task, run, path))
        val before = operations.toList()
        try {
            original.view(this::directory) { fail("Old preview dispatched") }
            fail("Stale gateway")
        } catch (e: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.NOT_SHARED, e.error)
        }
        assertEquals(before, operations)
        assertFalse(original.hasPreview)
        assertFalse(cache.walkTopDown().any { it.isFile })
        assertArrayEquals(bytes, user.readBytes())
    }

    @Test fun noViewAfterRevocationRegrantOrRunReplacementDuringLookup() = scenario {
        val original = detail
        path = "图纸/外壳.step"
        for (fault in listOf("denied", "grant", "run")) {
            live.retain(id, listOf(project))
            detail = original
            onProgress = {}
            val gateway = bound()
            screen(gateway).refresh()
            val result = gateway.stageResult(cache, task, run, path)
            val user = ByteArrayOutputStream()
            result.save(this::directory, keepPreview = true) { user }
            onProgress = {
                when (fault) {
                    "denied" -> throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
                    "grant" -> live.retain(id, listOf(replacement))
                    "run" -> detail = original.copy(run = DeviceRemoteRunSnapshot(UUID.randomUUID(), 0))
                }
            }
            try {
                result.view(this::directory) { fail("Old viewer dispatch") }
                fail("Expected stale attachment refusal")
            } catch (e: DeviceHistorySyncException) {
                assertEquals(DeviceHistorySyncError.NOT_SHARED, e.error)
            }
            assertFalse(result.hasPreview)
            assertArrayEquals(bytes, user.toByteArray())
            assertFalse(cache.walkTopDown().any { it.isFile })
        }
    }

    @Test fun cancelledLateViewAndMissingReceiverKeepTheOriginalTaskAndSavedFile() = scenario {
        path = "报价/样本.pdf"
        val gateway = open()
        gateway.create("Read the quote")
        screen(gateway).refresh()
        val saved = ByteArrayOutputStream()
        val result = gateway.stageResult(cache, task, run, path)
        result.save(this::directory, keepPreview = true) { saved }
        try {
            result.view(this::directory) { throw UnsupportedOperationException("no receiver") }
            fail("Expected failure from the viewer boundary")
        } catch (_: UnsupportedOperationException) { /* no launch receipt */ }
        assertTrue(result.hasPreview)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onProgress = { entered.complete(Unit); release.await() }
        val late = scope.async {
            try {
                result.view(this@scenario::directory) { fail("Late viewer dispatch") }
                fail("Expected discarded preview")
            } catch (_: IllegalStateException) { /* screen was dismissed */ }
        }
        entered.await()
        result.discard()
        release.complete(Unit)
        late.await()
        assertEquals(listOf(task), gateway.local().tasks.toList())
        assertArrayEquals(bytes, saved.toByteArray())
        assertFalse(cache.walkTopDown().any { it.isFile })
        assertEquals(listOf(0L, 393216L), offsets)
    }

    @Test fun misleadingDisplayNamesAndReplyOnlySavesNeverBecomeViewerCopies() = scenario {
        val gateway = open()
        screen(gateway).refresh()
        for (relative in listOf("报价/.docx", "报价/清单\u202Efdp.doc", "报价/样本.pdf ", null)) {
            if (relative != null) path = relative
            val result = gateway.stageResult(cache, task, run, relative)
            assertEquals(if (relative == null) "reply.txt" else "attachment", result.displayName)
            result.save(this::directory, keepPreview = true) { ByteArrayOutputStream() }
            assertFalse(result.hasPreview)
            assertFalse(cache.walkTopDown().any { it.isFile })
        }
    }

    @Test fun wrongDigestChangingDigestAndMissingChunkLeaveNoStage() = scenario {
        val gateway = open()
        screen(gateway).refresh()
        for (fault in listOf("wrong", "changed", "gap", "lost")) {
            onPage = { offset, reply ->
                when {
                    fault == "wrong" -> reply.put("digest", "0".repeat(64))
                    offset == 0L -> Unit
                    fault == "changed" -> reply.put("digest", "1".repeat(64))
                    fault == "gap" -> reply.put("offset", offset + 1)
                    else -> throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
                }
            }
            refused(if (fault == "lost") DeviceHistorySyncError.DISCONNECTED else DeviceHistorySyncError.INVALID_RESPONSE) {
                gateway.stageResult(cache, task, run, path)
            }
        }
        assertEquals(List(4) { listOf(0L, 393216L) }.flatten(), offsets)
    }

    @Test fun samePathAndLengthWithAnotherLastPageCannotPublishMixedBytes() = scenario {
        val gateway = open()
        screen(gateway).refresh()
        path = "报价/同名.pdf"
        val replacementBytes = bytes.copyOf().apply {
            this[0] = 66
            this[lastIndex] = 67
        }
        val replacementHash = MessageDigest.getInstance("SHA-256").digest(replacementBytes)
            .joinToString("") { "%02x".format(it) }
        assertNotEquals(hash, replacementHash)
        for (declared in listOf(replacementHash, hash)) {
            onPage = { offset, reply ->
                if (offset > 0) {
                    val tail = replacementBytes.copyOfRange(offset.toInt(), replacementBytes.size)
                    reply.put("bytes", Base64.getEncoder().encodeToString(tail)).put("digest", declared)
                }
            }
            refused(DeviceHistorySyncError.INVALID_RESPONSE) {
                gateway.stageResult(cache, task, run, path)
            }
        }
        assertEquals(listOf(0L, 393216L, 0L, 393216L), offsets)
        assertEquals(listOf("progress") + List(4) { "result" }, operations)

        // A change after capture must not silently refresh the verified file at save time.
        onPage = { _, _ -> }
        val verified = gateway.stageResult(cache, task, run, path)
        val before = operations.toList()
        onPage = { offset, reply ->
            val end = minOf(offset.toInt() + 393216, replacementBytes.size)
            val page = replacementBytes.copyOfRange(offset.toInt(), end)
            reply.put("digest", replacementHash).put("bytes", Base64.getEncoder().encodeToString(page))
        }
        val saved = ByteArrayOutputStream()
        verified.save(this::directory) { saved }
        assertArrayEquals(bytes, saved.toByteArray())
        assertEquals(before + listOf("directory", "progress"), operations)
    }

    @Test fun pickerReturnUsesFreshProofBeforeOpeningEitherKindOfDestination() = scenario {
        val original = detail
        val receipt = original.lastTerminal!!
        val saved = File(root, "existing.pdf").apply { writeText("keep") }
        for (relative in listOf(path, null)) {
            for (reason in listOf("next", "unknown", "lost", "grant")) {
                detail = original
                onProgress = {}
                live.retain(id, listOf(project))
                val gateway = bound()
                screen(gateway).refresh()
                val file = gateway.stageResult(cache, task, run, relative)
                val before = operations.toList()
                // No controller refresh while the system picker covers the screen.
                onProgress = { request ->
                    assertFalse(request.has("after"))
                    when (reason) {
                        "next" -> detail = original.copy(run = DeviceRemoteRunSnapshot(UUID.randomUUID(), 0))
                        "unknown" -> detail = original.copy(lastTerminal = receipt.copy(confirmed = false))
                        "lost" -> throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
                        "grant" -> live.retain(id, listOf(replacement))
                        else -> error("Unexpected picker case")
                    }
                }
                val expected = if (reason == "lost") DeviceHistorySyncError.DISCONNECTED
                    else DeviceHistorySyncError.NOT_SHARED
                var opened = false
                refused(expected) {
                    file.save(this::directory, keepPreview = true) {
                        opened = true
                        saved.outputStream()
                    }
                }
                assertFalse(opened)
                assertEquals(before + listOf("directory", "progress"), operations)
                assertEquals("keep", saved.readText())
                assertFalse(file.hasPreview)
            }
        }
    }

    @Test fun leavingTheTaskAfterTheLastPageFencesAPickerAlreadyCheckingProgress() = scenario {
        val gateway = open()
        screen(gateway).refresh()
        val file = gateway.stageResult(cache, task, run, path)
        val before = operations.toList()
        val waiting = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onProgress = { waiting.complete(Unit); release.await() }
        val late = scope.async {
            try {
                file.save(this@scenario::directory, keepPreview = true) {
                    fail("Switched task opened the old destination")
                    ByteArrayOutputStream()
                }
                fail("Late save was reported")
            } catch (_: IllegalStateException) { /* disposed by the original task */ }
        }
        waiting.await()
        file.discard()
        release.complete(Unit)
        late.await()
        assertFalse(file.hasPreview)
        assertTrue(checkNotNull(cache.list()).isEmpty())
        assertEquals(before + listOf("directory", "progress"), operations)
    }

    @Test fun cancelledPickerCheckDoesNotPublishEvenIfTransportReturnsSuccess() = scenario {
        val gateway = open()
        screen(gateway).refresh()
        val file = gateway.stageResult(cache, task, run, null)
        val before = operations.toList()
        val waiting = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onProgress = {
            kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) {
                waiting.complete(Unit)
                withTimeout(5_000) { release.await() }
            }
        }
        var opened = false
        val late = scope.async {
            file.save(this@scenario::directory) {
                opened = true
                ByteArrayOutputStream()
            }
        }
        waiting.await()
        late.cancel()
        release.complete(Unit)
        late.join()
        assertTrue(late.isCancelled)
        assertFalse(opened)
        assertTrue(checkNotNull(cache.list()).isEmpty())
        assertEquals(before + listOf("directory", "progress"), operations)
    }

    @Test fun lateLastChunkCannotPassFinalGrantCheck() = scenario {
        val gateway = open()
        screen(gateway).refresh()
        val waiting = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onPage = { offset, _ -> if (offset > 0) { waiting.complete(Unit); release.await() } }
        val done = scope.async {
            refused(DeviceHistorySyncError.NOT_SHARED) { gateway.stageResult(cache, task, run, path) }
        }
        waiting.await()
        authorized = false
        release.complete(Unit)
        done.await()
        assertFalse(gateway.isPaired(id))
        refused(DeviceHistorySyncError.NOT_SHARED) { gateway.create("stale") }
        assertEquals(listOf("progress", "result", "result", "directory"), operations)
    }

    @Test fun latePickerCannotPublishAfterRegrantRunChangeOrUnpairing() = scenario {
        val gateway = open()
        val controller = screen(gateway)
        controller.refresh()
        val original = detail
        val first = gateway.stageResult(cache, task, run, path)
        refused(DeviceHistorySyncError.NOT_SHARED) {
            first.save({ listOf(project.copy(grantID = UUID.randomUUID())) }) { error("Opened after regrant") }
        }
        val second = gateway.stageResult(cache, task, run, path)
        detail = original.copy(run = DeviceRemoteRunSnapshot(UUID.randomUUID(), 0))
        controller.refresh()
        assertNull(controller.state.value.resultRunID)
        refused(DeviceHistorySyncError.NOT_SHARED) {
            second.save(this::directory) { error("Opened for wrong run") }
        }
        detail = original
        controller.refresh()
        assertNull(controller.state.value.resultRunID)
        refused(DeviceHistorySyncError.NOT_SHARED) { gateway.stageResult(cache, task, run, path) }
        // Isolate the unpairing case from the intentional rollback above.
        val fresh = open()
        screen(fresh).refresh()
        val third = fresh.stageResult(cache, task, run, path)
        paired = false
        refused(DeviceHistorySyncError.NOT_SHARED) {
            third.save(this::directory) { error("Opened after unpairing") }
        }
    }

    @Test fun shortenedProgressCannotSupplyOrReplaceAChunkOfTheFinalReply() = scenario {
        val gateway = open()
        val controller = screen(gateway)
        val completed = detail.lastTerminal
        // Both the local preview limit and the result chunk boundary fall inside a character.
        val text = "中".repeat(87381) + "文" + "x".repeat(131069) + "结尾🌙"
        finalReply = text.encodeToByteArray()
        val active = DeviceRemoteRunSnapshot(run, 0, answerText = text)
        detail = detail.copy(run = active, lastTerminal = null)
        controller.refresh()
        val shown = checkNotNull(controller.state.value.detail?.run)
        assertTrue(shown.answerTruncated)
        assertNotEquals(text, shown.answerText)
        assertNull(controller.state.value.resultRunID)
        refused(DeviceHistorySyncError.NOT_SHARED) { gateway.stageResult(cache, task, run, null) }
        assertTrue(offsets.isEmpty())

        // Some hosts close the run without returning any preview at all.
        detail = detail.copy(run = null, lastTerminal = completed)
        controller.refresh()
        assertEquals(run, controller.state.value.resultRunID)
        onPage = { offset, _ ->
            if (offset > 0) throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
        }
        refused(DeviceHistorySyncError.DISCONNECTED) { gateway.stageResult(cache, task, run, null) }
        onPage = { _, _ -> }
        val verified = gateway.stageResult(cache, task, run, null)
        assertTrue(verified.isFinalReply)
        val output = ByteArrayOutputStream()
        verified.save(this::directory) { output }
        assertArrayEquals(finalReply, output.toByteArray())
        assertEquals(text, output.toByteArray().decodeToString(throwOnInvalidSequence = true))
        assertEquals(listOf(0L, 393216L, 0L, 393216L), offsets)
        assertFalse(operations.any { it == "create" || it == "control" })
    }

    @Test fun retryKnowsTheSourceEvenWhenTheProjectFileIsNamedReplyTxt() = scenario {
        val gateway = open()
        path = "资料/reply.txt"
        detail = detail.copy(run = DeviceRemoteRunSnapshot(run, 0, DeviceRemoteRunPhase.ENDED,
            answerText = "节选", answerTruncated = true))
        screen(gateway).refresh()
        for (relative in listOf(null, path)) {
            val file = gateway.stageResult(cache, task, run, relative)
            assertEquals("reply.txt", file.displayName)
            try {
                file.save(this::directory, destinationKey = "first") { throw java.io.IOException("provider") }
                fail("Destination rejected")
            } catch (_: java.io.IOException) {
                assertTrue(file.canSaveAs)
                assertEquals(relative == null, file.isFinalReply)
            }
            val before = operations.toList()
            val output = ByteArrayOutputStream()
            file.save(this::directory, destinationKey = "second") { output }
            assertArrayEquals(if (relative == null) finalReply else bytes, output.toByteArray())
            assertEquals(before + listOf("directory", "progress"), operations)
        }
    }

    @Test fun fileScopeIsSeparateFromReplyAndDoesNotAllowOtherRunsOrUnsafePaths() = scenario {
        files = false
        val restricted = open(project.copy(files = false))
        screen(restricted).refresh()
        refused(DeviceHistorySyncError.NOT_SHARED) { restricted.stageResult(cache, task, run, path) }
        assertTrue(offsets.isEmpty())
        val saved = ByteArrayOutputStream()
        restricted.stageResult(cache, task, run, null).save(this::directory) { saved }
        assertEquals("完成", saved.toByteArray().decodeToString())
        assertEquals(listOf(0L), offsets)
        files = true
        val gateway = open()
        screen(gateway).refresh()
        refused(DeviceHistorySyncError.NOT_SHARED) { gateway.stageResult(cache, task, run, "../a") }
        refused(DeviceHistorySyncError.NOT_SHARED) { gateway.stageResult(cache, task, UUID.randomUUID(), path) }
        refused(DeviceHistorySyncError.NOT_SHARED) { gateway.stageResult(cache, UUID.randomUUID(), run, path) }
        assertEquals(listOf(0L), offsets)
    }

    @Test fun lostReceiptRestartAndFailedReopenNeverRepost() = scenario {
        lostCreate = true
        refused(DeviceHistorySyncError.DISCONNECTED) { open().create("Read the quote") }
        val lookup = open()
        assertNotNull(lookup.local().pending)
        assertEquals(task, lookup.reconcile().conversationID)
        val reopened = open()
        assertEquals(listOf(task), reopened.local().tasks)
        assertNull(reopened.local().pending)
        detail = detail.copy(run = DeviceRemoteRunSnapshot(run, 0, DeviceRemoteRunPhase.ENDED,
            answerText = "无法读取报价表"), lastTerminal = detail.lastTerminal!!.copy(outcome = DeviceRemoteTerminalOutcome.FAILED))
        onProgress = { assertFalse(it.has("after")) }
        val controller = screen(reopened)
        controller.refresh()
        with(controller.state.value) {
            assertEquals("无法读取报价表", detail?.run?.answerText)
            assertFalse(failed)
            assertFalse(failedWithoutOutput)
            assertNull(resultRunID)
        }
        refused(DeviceHistorySyncError.NOT_SHARED) { reopened.stageResult(cache, task, run, path) }
        detail = detail.copy(run = null)
        val another = screen(open())
        another.refresh()
        assertTrue(another.state.value.failedWithoutOutput)
        assertNull(another.state.value.resultRunID)
        assertEquals(listOf("create", "receipt", "progress", "progress"), operations)
    }

    @Test fun pendingReceiptWaitsEvenOnExplicitRetryAndCursorExpiryOnlyReads() = scenario {
        pending = true
        assertEquals("pending", open().create("Read the quote").state)
        assertEquals("pending", open().reconcile(retry = true).state)
        assertTrue(open().local().tasks.isEmpty())
        pending = false
        val gateway = open()
        assertEquals(task, gateway.reconcile().conversationID)
        val controller = screen(gateway)
        controller.refresh()
        val cursors = mutableListOf<String?>()
        onProgress = {
            if (it.has("after")) {
                cursors += it.getString("after")
                throw DeviceHistorySyncException(DeviceHistorySyncError.CURSOR_EXPIRED)
            }
            cursors.add(null)
        }
        controller.refresh()
        assertEquals(listOf("c4", null), cursors)
        assertEquals(run, controller.state.value.resultRunID)
        assertEquals(listOf("create", "receipt", "receipt", "progress", "progress", "progress"), operations)
    }

    @Test fun cancelledTransferOrDismissedPickerDiscardsOnlyThePart() = scenario {
        val gateway = open()
        screen(gateway).refresh()
        val waiting = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        onPage = { offset, _ -> if (offset > 0) { waiting.complete(Unit); release.await() } }
        val transfer = scope.async { gateway.stageResult(cache, task, run, path) }
        waiting.await()
        transfer.cancelAndJoin()
        assertTrue(checkNotNull(cache.list()).isEmpty())
        onPage = { _, _ -> }
        gateway.stageResult(cache, task, run, path).discard()
        assertTrue(checkNotNull(cache.list()).isEmpty())
    }

    @Test fun disconnectedProgressResumesAtCursorAndRevocationDropsCachedSnapshot() = scenario {
        val gateway = open()
        val controller = screen(gateway)
        controller.refresh()
        val staged = gateway.stageResult(cache, task, run, path)
        onProgress = {
            assertEquals("c1", it.getString("after"))
            throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
        }
        controller.refresh()
        assertTrue(controller.state.value.connectionLost)
        assertNull(controller.state.value.resultRunID)
        onProgress = { assertEquals("c1", it.getString("after")) }
        controller.refresh()
        assertEquals(run, controller.state.value.resultRunID)
        onProgress = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        controller.refresh()
        assertNull(controller.state.value.detail)
        refused(DeviceHistorySyncError.NOT_SHARED) {
            staged.save(this::directory) { error("Stale result opened a destination") }
        }
        assertEquals(4, operations.count { it == "progress" })
        assertFalse(operations.any { it == "create" || it == "control" })
    }

    @Test fun aPartialAnswerIsNeverEvidenceOfSuccessOrAFailureReason() = scenario {
        val original = detail.lastTerminal!!
        val controller = screen(open())
        val partial = DeviceRemoteRunSnapshot(run, 0, DeviceRemoteRunPhase.ENDED,
            answerText = "完成", awaitingModel = true, answerTruncated = true)
        for (outcome in listOf(DeviceRemoteTerminalOutcome.FAILED, DeviceRemoteTerminalOutcome.INTERRUPTED)) {
            detail = detail.copy(run = partial, lastTerminal = original.copy(outcome = outcome))
            controller.refresh()
            with(controller.state.value) {
                assertEquals(outcome, visibleTerminal?.outcome)
                assertTrue(showIncompleteOutput)
                assertFalse(failedWithoutOutput)
                assertEquals("完成", detail?.run?.answerText)
                assertNull(resultRunID)
            }
        }
        for (snapshot in listOf(
            detail.copy(lastTerminal = original.copy(confirmed = false)),
            detail.copy(lastTerminal = original.copy(unconfirmedReason = "not durable")),
            detail.copy(lastTerminal = original, run = partial.copy(phase = DeviceRemoteRunPhase.START_FAILED)),
            detail.copy(lastTerminal = original, run = partial.copy(stopping = true)),
        )) {
            detail = snapshot
            controller.refresh()
            assertFalse(controller.state.value.connectionLost)
            assertNull(controller.state.value.visibleTerminal)
            assertNull(controller.state.value.resultRunID)
        }
        assertEquals(List(6) { "progress" }, operations)
    }

    @Test fun aLateSuccessCannotReplaceANewerFailedReadOfTheSameTask() = scenario {
        val gateway = open()
        val arrived = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val delayed = object : DeviceRemoteTaskGateway by gateway {
            var first = true
            override suspend fun remoteTaskDetail(peerId: String, taskId: UUID): DeviceRemoteTaskDetail {
                val result = gateway.remoteTaskDetail(peerId, taskId)
                if (first) {
                    first = false
                    arrived.complete(Unit)
                    release.await()
                }
                return result
            }
        }
        val controller = DeviceRemoteTaskDetailController(delayed, id, task, scope)
        val pendingRead = scope.async { controller.refresh() }
        arrived.await()
        try {
            val current = UUID.randomUUID()
            detail = detail.copy(run = DeviceRemoteRunSnapshot(current, 0, DeviceRemoteRunPhase.ENDED,
                answerText = "部分输出"), lastTerminal = detail.lastTerminal!!.copy(
                    runID = current, outcome = DeviceRemoteTerminalOutcome.FAILED))
            controller.refresh()
        } finally { release.complete(Unit) }
        pendingRead.await()
        assertEquals(DeviceRemoteTerminalOutcome.FAILED, controller.state.value.visibleTerminal?.outcome)
        assertTrue(controller.state.value.showIncompleteOutput)
        assertNull(controller.state.value.resultRunID)
        refused(DeviceHistorySyncError.NOT_SHARED) { gateway.stageResult(cache, task, run, path) }
        assertEquals(listOf("progress", "progress"), operations)
    }

    @Test fun openingSavedResultRechecksTerminalAndNeverResubmitsOrReplacesTheUserCopy() = scenario {
        val original = detail
        val receipt = original.lastTerminal!!
        path = "报告/报价.pdf"
        for (terminal in listOf(
            receipt.copy(outcome = DeviceRemoteTerminalOutcome.FAILED),
            receipt.copy(outcome = DeviceRemoteTerminalOutcome.INTERRUPTED),
            receipt.copy(confirmed = false),
            receipt.copy(runID = UUID.randomUUID()),
        )) {
            detail = original
            val gateway = open()
            screen(gateway).refresh()
            val transfer = gateway.stageResult(cache, task, run, path)
            val saved = ByteArrayOutputStream()
            transfer.save(this::directory, keepPreview = true) { saved }
            assertTrue(transfer.hasPreview)
            val before = operations.toList()
            detail = original.copy(lastTerminal = terminal)
            try {
                transfer.view(this::directory) { fail("Dispatch after round change or lost confirmation") }
                fail("Stale result not rejected")
            } catch (e: DeviceHistorySyncException) {
                assertEquals(DeviceHistorySyncError.NOT_SHARED, e.error)
            }
            assertFalse(transfer.hasPreview)
            assertArrayEquals(bytes, saved.toByteArray())
            assertEquals(before + listOf("directory", "progress"), operations)
        }
    }

    @Test fun previousRunUnconfirmedOrForeignTerminalNeverEnablesSave() = scenario {
        val gateway = open()
        val controller = screen(gateway)
        val terminal = detail.lastTerminal!!
        for (outcome in DeviceRemoteTerminalOutcome.entries) {
            detail = detail.copy(lastTerminal = terminal.copy(outcome = outcome))
            controller.refresh()
            assertEquals(if (outcome == DeviceRemoteTerminalOutcome.COMPLETED) run else null, controller.state.value.resultRunID)
        }
        detail = detail.copy(lastTerminal = terminal.copy(confirmed = false))
        controller.refresh()
        assertNull(controller.state.value.resultRunID)
        detail = detail.copy(lastTerminal = terminal.copy(conversationID = UUID.randomUUID()))
        refused(DeviceHistorySyncError.INVALID_RESPONSE) { gateway.remoteTaskDetail(id, task) }
        detail = detail.copy(lastTerminal = terminal, run = DeviceRemoteRunSnapshot(UUID.randomUUID(), 0, DeviceRemoteRunPhase.ENDED))
        refused(DeviceHistorySyncError.INVALID_RESPONSE) { gateway.remoteTaskDetail(id, task) }
        assertTrue(offsets.isEmpty())
    }

    @Test fun deniedCardAndUnsettledDirectoryDoNotEraseSiblingHistoryOrReplay() = scenario {
        live.retain(id, listOf(project))
        val gateway = bound()
        val expected = recordSiblingApproval(UUID.randomUUID())
        val controller = screen(gateway)
        detail = DeviceRemoteTaskDetail(task, "A", pendingQuestion = question)
        controller.refresh()
        assertNotNull(controller.state.value.detail?.pendingQuestion)
        onProgress = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        controller.refresh()
        assertNull(controller.state.value.detail)
        controller.answerQuestion(question, item, answer)
        assertEquals(expected, gateway.local())

        // A failed directory read must block even the old gateway, without losing B.
        live.invalidate(id)
        refused(DeviceHistorySyncError.NOT_SHARED) { gateway.local() }
        live.retain(id, listOf(project))
        assertFalse(gateway.isPaired(id))
        assertEquals(expected, bound().local())
        live.retain(id, emptyList())
        assertEquals(DeviceTaskJournal.State(null, emptyList()), live.state(id, project))
        assertEquals(listOf("progress", "progress"), operations)
    }

    @Test fun directoryReorderAndOtherPeersCannotReviveAnOldGrant() = scenario {
        val cold = bound()
        val other = project.copy(projectID = UUID.randomUUID(), grantID = UUID.randomUUID())
        live.retain(id, listOf(project, other))
        assertFalse(cold.isPaired(id))
        val old = bound()
        val neighbor = bound(other)
        val otherPeer = "b".repeat(64)
        live.retain(otherPeer, listOf(project))
        val separate = live.bind(otherPeer, project)
        live.retain(id, listOf(other, project))
        assertTrue(old.isPaired(id))
        assertFalse(old.isPaired(otherPeer))
        assertFalse(bound(project.copy(projectID = other.projectID)).isPaired(id))
        live.retain(id, listOf(other, replacement))
        assertTrue(neighbor.isPaired(id))
        assertTrue(separate())
        val fresh = bound(replacement)
        assertTrue(fresh.isPaired(id))
        assertFalse(bound().isPaired(id))
        refused(DeviceHistorySyncError.NOT_SHARED) { old.create("old draft") }
        refused(DeviceHistorySyncError.NOT_SHARED) { old.reconcile(retry = true) }
        assertTrue(fresh.local().tasks.isEmpty())
        assertNull(fresh.local().pending)
        live.retain(id, emptyList())
        live.retain(id, listOf(project))
        assertFalse(old.isPaired(id))
        assertFalse(fresh.isPaired(id))
        assertTrue(bound().isPaired(id))
        assertTrue(operations.isEmpty())
    }

    @Test fun regrantFencesBothCardsAndProgressWithoutSending() = scenario {
        live.retain(id, listOf(project))
        val old = bound()
        val controller = screen(old)
        detail = DeviceRemoteTaskDetail(task, "A", pendingQuestion = question)
        controller.refresh()
        assertNotNull(controller.state.value.detail?.pendingQuestion)
        onProgress = { live.retain(id, listOf(replacement)) }
        detail = DeviceRemoteTaskDetail(task, "B", pendingApproval = approval)
        controller.refresh()
        assertNull(controller.state.value.detail)
        assertEquals(DeviceRemoteNotice.Revoked, controller.state.value.notice)
        refused(DeviceHistorySyncError.NOT_SHARED) { old.answerRemoteQuestion(id, question, item, answer) }
        refused(DeviceHistorySyncError.NOT_SHARED) { old.cancelRemoteQuestion(id, question) }
        refused(DeviceHistorySyncError.NOT_SHARED) { old.resolveRemoteApproval(id, approval, deny) }
        refused(DeviceHistorySyncError.NOT_SHARED) { old.stopRemoteTask(id, task, run) }
        refused(DeviceHistorySyncError.NOT_SHARED) { old.steerRemoteTask(id, task, run, "B") }
        assertEquals(listOf("progress", "progress"), operations)
        assertNull(bound(replacement).local().pending)
    }

    @Test fun reusedRequestOrCallChecksRunRevisionAndContentBeforeJournaling() = scenario {
        live.retain(id, listOf(project))
        val g = bound()
        detail = DeviceRemoteTaskDetail(task, "Q", pendingQuestion = question)
        g.remoteTaskDetail(id, task)
        val wrongRun = question.copy(runID = UUID.randomUUID())
        assertEquals(question.cardIdentity, wrongRun.cardIdentity)
        refused(DeviceHistorySyncError.CONFLICT) { g.cancelRemoteQuestion(id, wrongRun) }
        refused(DeviceHistorySyncError.CONFLICT) { g.answerRemoteQuestion(id, wrongRun, item, answer) }
        refused(DeviceHistorySyncError.CONFLICT) {
            g.answerRemoteQuestion(id, question.copy(conversationID = UUID.randomUUID()), item, answer)
        }
        refused(DeviceHistorySyncError.CONFLICT) { g.answerRemoteQuestion(id, question, item.copy(revision = 2), answer) }
        refused(DeviceHistorySyncError.CONFLICT) { g.cancelRemoteQuestion(id, question.copy(toolCallID = "other")) }
        assertNull(g.local().pending)
        assertTrue(g.answerRemoteQuestion(id, question, item, answer).accepted)
        detail = DeviceRemoteTaskDetail(task, "A", pendingApproval = approval)
        g.remoteTaskDetail(id, task)
        refused(DeviceHistorySyncError.CONFLICT) { g.cancelRemoteQuestion(id, question) }
        for (stale in listOf(approval.copy(workspaceID = UUID.randomUUID()),
            approval.copy(conversationID = UUID.randomUUID()), approval.copy(runID = UUID.randomUUID()),
            approval.copy(argumentsJSON = "{\"change\":true}".encodeToByteArray()))) {
            refused(DeviceHistorySyncError.CONFLICT) { g.resolveRemoteApproval(id, stale, deny) }
        }
        assertNull(g.local().pending)
        assertTrue(g.resolveRemoteApproval(id, approval, deny).accepted)
        assertEquals(listOf("progress", "control", "progress", "control"), operations)
    }

    @Test fun closedQuestionDoesNotAcceptThePhonesAnswerOrCancellation() {
        for (decline in listOf(false, true)) scenario {
            val g = open()
            detail = DeviceRemoteTaskDetail(task, "Q", pendingQuestion = question)
            val c = screen(g)
            c.refresh()
            onQuestionReceipt = { row ->
                row.getJSONObject("response").getJSONObject("question")
                    .put("accepted", false).put("alreadySettled", true)
            }
            if (decline) c.cancelQuestion(question) else c.answerQuestion(question, item, answer)
            val notice = c.state.value.notice as DeviceRemoteNotice.QuestionResult
            assertEquals(if (decline) DeviceRemoteAction.DECLINE else DeviceRemoteAction.ANSWER, notice.action)
            assertFalse(notice.applied)
            assertTrue(notice.closed)
            // Even a stale progress snapshot cannot offer this card again.
            assertNull(c.state.value.detail?.pendingQuestion)
            c.answerQuestion(question, item, answer)
            c.cancelQuestion(question)
            assertNull(g.local().pending)
            assertEquals(1, operations.count { it == "control" })
        }
    }

    @Test fun lostQuestionReceiptIsNotResolvedByDisappearanceOrRotation() {
        for (decline in listOf(false, true)) for (accepted in listOf(false, true)) scenario {
            live.retain(id, listOf(project))
            val g = bound()
            detail = DeviceRemoteTaskDetail(task, "Q", pendingQuestion = question)
            val c = screen(g)
            c.refresh()
            val binding = 1L to checkNotNull(live.grantIdentity(id, project))
            val slot = RemoteAnswerRotationSlot()
            val card = checkNotNull(RemoteAnswerCard.from(id, binding, task, detail))
            onControl = {
                if (decline) detail = detail.copy(pendingQuestion = null)
                throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
            }
            if (decline) c.cancelQuestion(question) else c.answerQuestion(question, item, answer)
            val action = if (decline) DeviceRemoteAction.DECLINE else DeviceRemoteAction.ANSWER
            assertEquals(DeviceRemoteNotice.Unconfirmed(action), c.state.value.notice)
            val visible = RemoteAnswerCard.from(id, binding, task, c.state.value.detail)
            if (visible != null) slot.keep(visible, answer)
            assertEquals(if (decline) null else answer, slot.matching(card))
            val rotated = bound()
            val original = checkNotNull(rotated.local().pending)
            for (state in listOf("pending", "unknown")) {
                onQuestionReceipt = { row -> row.put("state", state); row.remove("response") }
                val result = rotated.reconcile()
                assertNull(result.questionResult(original))
                assertEquals(original, rotated.local().pending)
            }
            onQuestionReceipt = { row ->
                row.getJSONObject("response").getJSONObject("question")
                    .put("accepted", accepted).put("alreadySettled", !accepted)
            }
            val result = rotated.reconcile()
            assertEquals("accepted", result.state)
            val notice = checkNotNull(result.questionResult(original)).notice
            assertEquals(action, notice.action)
            assertEquals(accepted, notice.applied)
            assertNull(rotated.local().pending)
            val refreshed = rotated.remoteTaskDetail(id, task)
            assertNull(slot.matching(RemoteAnswerCard.from(id, binding, task, refreshed)))
            detail = detail.copy(pendingQuestion = question.copy(requestID = "different"))
            assertNotNull(rotated.remoteTaskDetail(id, task).pendingQuestion)
            assertEquals(3, operations.count { it == "receipt" })
            assertEquals(1, operations.count { it == "control" })
        }
    }

    @Test fun neitherAnOuterRejectionNorAnUnsettledRefusalAcceptsTheDraft() {
        for (outer in listOf("accepted", "rejected")) scenario {
            val g = open()
            detail = DeviceRemoteTaskDetail(task, "Q", pendingQuestion = question)
            val c = screen(g)
            c.refresh()
            onQuestionReceipt = { row ->
                row.put("state", outer)
                row.getJSONObject("response").getJSONObject("question").put("accepted", outer == "rejected")
            }
            c.answerQuestion(question, item, answer)
            val notice = c.state.value.notice
            if (outer == "accepted") {
                val result = notice as DeviceRemoteNotice.QuestionResult
                assertFalse(result.applied)
                assertFalse(result.closed)
            } else assertEquals(DeviceRemoteNotice.Failed(DeviceRemoteAction.ANSWER), notice)
            assertEquals(question.requestID, c.state.value.detail?.pendingQuestion?.requestID)
            assertNull(g.local().pending)
            assertEquals(1, operations.count { it == "control" })
        }
    }

    @Test fun wrongQuestionEvidenceCannotRetirePendingOrMoveItToANewGrant() = scenario {
        live.retain(id, listOf(project))
        val g = bound()
        detail = DeviceRemoteTaskDetail(task, "Q", pendingQuestion = question)
        g.remoteTaskDetail(id, task)
        onControl = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
        refused(DeviceHistorySyncError.DISCONNECTED) { g.answerRemoteQuestion(id, question, item, answer) }
        val original = checkNotNull(g.local().pending)
        for (bad in listOf("outer", "inner", "task", "run", "noRun", "kind", "missing")) {
            onQuestionReceipt = { row ->
                val other = UUID.randomUUID().toString()
                val response = row.getJSONObject("response")
                when (bad) {
                    "outer" -> row.put("operationID", other)
                    "inner" -> response.getJSONObject("question").put("operationID", other)
                    "task" -> row.put("conversationID", other)
                    "run" -> row.put("runID", other)
                    "noRun" -> row.remove("runID")
                    "kind" -> row.put("response", JSONObject(DeviceRemoteControlResponse.Approval(
                        DeviceRemoteApprovalReceipt(UUID.fromString(checkNotNull(operationID)), DeviceRemoteApprovalResolution.ACCEPTED))
                        .encode().decodeToString()))
                    else -> row.remove("response")
                }
            }
            refused(DeviceHistorySyncError.INVALID_RESPONSE) { g.reconcile() }
            assertEquals(original, g.local().pending)
        }
        onQuestionReceipt = { live.retain(id, listOf(replacement)) }
        refused(DeviceHistorySyncError.NOT_SHARED) { g.reconcile() }
        assertEquals(DeviceTaskJournal.State(null, emptyList()), bound(replacement).local())
        assertEquals(1, operations.count { it == "control" })
    }

    @Test fun otherAnswerSurvivesPresetAndRotationButOnlyActiveFieldsReachTheWire() {
        for (route in listOf("preset", "other", "multiple")) scenario {
            val multiple = route == "multiple"
            val prompt = item.copy(options = listOf(
                DeviceRemoteQuestionOption("a", "A"), DeviceRemoteQuestionOption("b", "B")),
                allowsFreeText = true, selectionMode = if (multiple) DeviceRemoteQuestionSelectionMode.MULTIPLE
                    else DeviceRemoteQuestionSelectionMode.SINGLE)
            val q = question.copy(questions = listOf(prompt))
            detail = DeviceRemoteTaskDetail(task, "Q", pendingQuestion = q)
            val controller = screen(open())
            controller.refresh()
            val card = checkNotNull(RemoteAnswerCard.from(id, 1L to Any(), task, detail))
            val slot = RemoteAnswerRotationSlot()
            val entered = "  其他🌙  "
            val first = prompt.togglePreset(DeviceRemoteQuestionAnswer(freeText = "  备注 "), "b")
            val custom = prompt.editOther(first, entered)
            assertEquals(multiple, "b" in custom.selectedOptionIDs)
            val switched = prompt.togglePreset(custom, "a")
            assertEquals(!multiple, prompt.hasInactiveOther(switched))
            slot.keep(card, switched)
            val restored = checkNotNull(slot.matching(card))
            assertEquals(entered, restored.customText)
            assertEquals(switched, restored)
            val finalDraft = when (route) {
                "other" -> prompt.editOther(restored, checkNotNull(restored.customText))
                "multiple" -> prompt.togglePreset(prompt.togglePreset(restored, "a"), "a")
                else -> restored
            }
            assertTrue(sentAnswers.isEmpty())
            controller.answerQuestion(q, prompt, prompt.submission(finalDraft))
            val wire = sentAnswers.single()
            val ids = wire.getJSONArray("selectedOptionIDs")
            val expected = when (route) {
                "other" -> emptyList()
                "multiple" -> listOf("a", "b")
                else -> listOf("a")
            }
            assertEquals(expected, List(ids.length()) { ids.getString(it) })
            assertEquals("备注", wire.getString("freeText"))
            if (route == "preset") assertFalse(wire.has("customText"))
            else assertEquals("其他🌙", wire.getString("customText"))
            assertEquals(1, operations.count { it == "control" })
        }
    }

    @Test fun answerRotationRequiresTheSameLiveCardEvenWhenTextMatches() = scenario {
        live.retain(id, listOf(project))
        val binding = 1L to checkNotNull(live.grantIdentity(id, project))
        fun card(q: DeviceRemoteQuestion) = checkNotNull(RemoteAnswerCard.from(id, binding, task,
            DeviceRemoteTaskDetail(task, "Q", pendingQuestion = q)))
        val slot = RemoteAnswerRotationSlot()
        assertNull(RemoteAnswerCard.from(id, binding, task, DeviceRemoteTaskDetail(task, "Q",
            pendingQuestion = question.copy(state = DeviceRemoteQuestionRequestState.CANCELLED))))
        slot.keep(card(question), answer)
        assertEquals(answer, slot.matching(card(question.copy(updatedAtMillis = 99))))
        assertNull(slot.matching(card(question.copy(requestID = "other"))))
        assertNull(slot.matching(card(question.copy(runID = UUID.randomUUID()))))
        assertNull(slot.matching(card(question.copy(questions = listOf(item.copy(revision = 2))))))
        assertNull(slot.matching(card(question.copy(questions = listOf(item.copy(text = "Other"))))))
        assertNull(slot.matching(card(question).copy(peer = "b".repeat(64))))
        val credential = card(question.copy(questions = listOf(
            item.copy(answerSensitivity = DeviceRemoteQuestionSensitivity.CREDENTIAL))))
        slot.keep(credential, answer)
        assertNull(slot.matching(credential))
        assertTrue(operations.isEmpty())
    }

    @Test fun answerRotationDoesNotSurviveGrantOrSessionReplacement() = scenario {
        live.retain(id, listOf(project))
        fun card(p: DeviceProject) = checkNotNull(RemoteAnswerCard.from(id,
            1L to checkNotNull(live.grantIdentity(id, p)), task,
            DeviceRemoteTaskDetail(task, "Q", pendingQuestion = question)))
        val slot = RemoteAnswerRotationSlot()
        val first = card(project)
        slot.keep(first, answer)
        live.retain(id, listOf(project))
        assertEquals(answer, slot.matching(card(project)))
        assertNull(slot.matching(first.copy(scope = 2L to checkNotNull(live.grantIdentity(id, project)))))
        live.retain(id, listOf(replacement))
        assertNull(slot.matching(card(replacement)))
        live.retain(id, listOf(project))
        assertNull(slot.matching(card(project)))
        slot.keep(first.copy(scope = null), answer)
        assertNull(slot.matching(first.copy(scope = null)))
        assertTrue(operations.isEmpty())
    }

    @Test fun answerRotationCanBeAbandonedWithoutSendingAnAnswerOrDecline() = scenario {
        val slot = RemoteAnswerRotationSlot()
        val card = checkNotNull(RemoteAnswerCard.from(id, 1L to Any(), task,
            DeviceRemoteTaskDetail(task, "Q", pendingQuestion = question)))
        val raw = DeviceRemoteQuestionAnswer(listOf("A"), "  草稿\n", "Other ")
        slot.keep(card, raw)
        assertEquals(raw, slot.matching(card))
        slot.clear()
        assertNull(slot.matching(card))
        assertTrue(operations.isEmpty())
    }

    @Test fun returningToTheTaskWaitsForFreshProgressBeforeUsingOldControls() = scenario {
        val gateway = open()
        detail = DeviceRemoteTaskDetail(task, "Q", run = DeviceRemoteRunSnapshot(run, 0), pendingQuestion = question)
        val controller = DeviceRemoteTaskDetailController(gateway, id, task, scope, 60_000L)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        controller.setVisible(true)
        try {
            controller.setForeground(true)
            controller.state.first { it.canInteractWithRun }
            controller.setForeground(false)
            assertTrue(controller.state.value.rechecking)
            assertFalse(controller.steer("old"))
            controller.stopTask()
            controller.answerQuestion(question, item, answer)
            assertEquals(listOf("progress"), operations)
            val newer = item.copy(revision = 2)
            detail = detail.copy(pendingQuestion = question.copy(questions = listOf(newer)))
            onProgress = { entered.complete(Unit); release.await() }
            controller.setForeground(true)
            entered.await()
            assertFalse(controller.state.value.canInteractWithRun)
            controller.answerQuestion(question, item, answer)
            controller.cancelQuestion(question)
            release.complete(Unit)
            controller.state.first { it.canInteractWithRun }
            assertEquals(newer, controller.state.value.detail?.pendingQuestion?.currentQuestion)
            controller.answerQuestion(question, item, answer)
            assertEquals(listOf("progress", "progress"), operations)
            assertNull(gateway.local().pending)
        } finally {
            release.complete(Unit)
            controller.setVisible(false)
        }
    }

    @Test fun aLateDecisionAfterResumeUnlocksOnlyItsOwnerAndNeverResends() = scenario {
        val gateway = open()
        val accepted = CompletableDeferred<Unit>()
        val deliver = CompletableDeferred<Unit>()
        val delayed = object : DeviceRemoteTaskGateway by gateway {
            override suspend fun resolveRemoteApproval(
                peerId: String, approval: DeviceRemoteApproval, decision: DeviceRemoteApprovalDecision,
            ): DeviceRemoteApprovalReceipt {
                val receipt = gateway.resolveRemoteApproval(peerId, approval, decision)
                accepted.complete(Unit)
                deliver.await()
                return receipt
            }
        }
        val original = detail
        detail = DeviceRemoteTaskDetail(task, "Approval", run = DeviceRemoteRunSnapshot(run, 0), pendingApproval = approval)
        val controller = DeviceRemoteTaskDetailController(delayed, id, task, scope, 60_000L)
        controller.setVisible(true)
        try {
            controller.setForeground(true)
            controller.state.first { it.canInteractWithRun }
            val oldEpoch = controller.state.value.decisionEpoch
            val decision = scope.async { controller.resolveApproval(approval, deny) }
            accepted.await()
            controller.setForeground(false)
            assertTrue(controller.state.value.actionInFlight)
            detail = original
            controller.setForeground(true)
            controller.state.first { !it.rechecking && it.detail?.lastTerminal != null }
            assertNotEquals(oldEpoch, controller.state.value.decisionEpoch)
            assertNull(controller.state.value.resultRunID)
            deliver.complete(Unit)
            decision.await()
            controller.state.first { !it.actionInFlight && !it.rechecking }
            assertEquals(run, controller.state.value.resultRunID)
            assertNull(controller.state.value.notice)
            controller.resolveApproval(approval, deny)
            assertNull(gateway.local().pending)
            assertEquals(listOf("progress", "control", "progress", "progress"), operations)
        } finally {
            deliver.complete(Unit)
            controller.setVisible(false)
        }
    }

    @Test fun systemPickerPauseKeepsTheOriginalRoundButSaveRequiresItsOwnRead() = scenario {
        val gateway = open()
        val controller = DeviceRemoteTaskDetailController(gateway, id, task, scope, 60_000L)
        controller.setVisible(true)
        try {
            controller.setForeground(true)
            controller.state.first { it.resultRunID == run }
            val file = gateway.stageResult(cache, task, run, null)
            controller.setForeground(false)
            assertTrue(controller.state.value.rechecking)
            assertEquals(run, controller.state.value.resultRunID)
            val before = operations.toList()
            val saved = ByteArrayOutputStream()
            file.save(this::directory) { saved }
            assertEquals(before + listOf("directory", "progress"), operations)
            assertEquals("完成", saved.toByteArray().decodeToString())
            controller.setForeground(true)
            controller.state.first { !it.rechecking }
            assertEquals(before + listOf("directory", "progress", "progress"), operations)
        } finally { controller.setVisible(false) }
    }

    @Test fun refreshWinsAgainstQueuedCardAndMismatchedQuestion() = scenario {
        live.retain(id, listOf(project))
        val g = bound()
        val active = DeviceRemoteRunSnapshot(run, 0)
        detail = DeviceRemoteTaskDetail(task, "Q", run = active, pendingQuestion = question)
        g.remoteTaskDetail(id, task)
        val entered = CompletableDeferred<Unit>()
        val resume = CompletableDeferred<Unit>()
        onProgress = { entered.complete(Unit); resume.await() }
        detail = detail.copy(pendingQuestion = question.copy(questions = listOf(item.copy(revision = 2))))
        val progress = scope.async { g.remoteTaskDetail(id, task) }
        entered.await()
        val queued = scope.async(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) {
            refused(DeviceHistorySyncError.CONFLICT) { g.answerRemoteQuestion(id, question, item, answer) }
        }
        resume.complete(Unit)
        progress.await()
        queued.await()
        val previousRun = UUID.randomUUID()
        refused(DeviceHistorySyncError.CONFLICT) { g.stopRemoteTask(id, task, previousRun) }
        refused(DeviceHistorySyncError.CONFLICT) { g.steerRemoteTask(id, task, previousRun, "A") }
        detail = detail.copy(run = DeviceRemoteRunSnapshot(previousRun, 0))
        refused(DeviceHistorySyncError.INVALID_RESPONSE) { g.remoteTaskDetail(id, task) }
        refused(DeviceHistorySyncError.CONFLICT) { g.cancelRemoteQuestion(id, question) }
        assertEquals(listOf("progress", "progress", "progress"), operations)
        assertNull(g.local().pending)
    }

    @Test fun lateControlReceiptCannotFillTheReplacementOrClearOrdinaryInput() = scenario {
        live.retain(id, listOf(project))
        val old = bound()
        detail = DeviceRemoteTaskDetail(task, "A", pendingApproval = approval)
        old.remoteTaskDetail(id, task)
        onControl = {
            val state = live.state(id, project)
            assertNotNull(state.pending)
            assertFalse(state.matchesCreation("ordinary draft"))
            live.retain(id, listOf(replacement))
        }
        refused(DeviceHistorySyncError.NOT_SHARED) { old.resolveRemoteApproval(id, approval, deny) }
        assertNull(live.state(id, project).pending)
        assertNull(bound(replacement).local().pending)
        assertTrue(bound(replacement).local().tasks.isEmpty())
        assertEquals(listOf("progress", "control"), operations)
        val draft = DeviceTaskJournal.State(DeviceTaskCommand.create(project, "A"), emptyList())
        assertFalse(draft.matchesCreation("B"))
        assertTrue(draft.matchesCreation(" A "))
    }

    @Test fun regrantAtFirstPageStopsBeforeSecondChunkAndPicker() = scenario {
        live.retain(id, listOf(project))
        val old = bound()
        old.remoteTaskDetail(id, task)
        onPage = { _, _ -> live.retain(id, listOf(replacement)) }
        refused(DeviceHistorySyncError.NOT_SHARED) { old.stageResult(cache, task, run, path) }
        assertEquals(listOf(0L), offsets)
        assertEquals(listOf("progress", "result"), operations)
    }

    @Test fun providerFailureOffersOnlyAnExplicitNewDestinationForTheSameBytes() = scenario {
        val gateway = open()
        screen(gateway).refresh()
        path = "报价/清单.pdf"
        for (fault in listOf("open", "write", "close")) {
            val file = gateway.stageResult(cache, task, run, path)
            val before = operations.toList()
            val first = object : ByteArrayOutputStream() {
                override fun write(buffer: ByteArray, offset: Int, length: Int) {
                    super.write(buffer, offset, length)
                    if (fault == "write") throw java.io.IOException("provider write")
                }
                override fun close() {
                    super.close()
                    if (fault == "close") throw java.io.IOException("provider close")
                }
            }
            try {
                file.save(this::directory, keepPreview = true, destinationKey = "first") {
                    if (fault == "open") throw java.io.IOException("provider open")
                    first
                }
                fail("unconfirmed save reported as complete")
            } catch (_: java.io.IOException) { }
            assertTrue(file.canSaveAs)
            assertFalse(file.hasPreview)
            assertEquals(before + listOf("directory", "progress"), operations)
            when (fault) {
                "open" -> assertEquals(0, first.size())
                "write" -> assertTrue(first.size() in 1 until bytes.size)
                "close" -> assertEquals(bytes.size, first.size())
            }
            val leftBehind = first.toByteArray()
            for (key in listOf("first", null)) {
                try {
                    file.save(this::directory, destinationKey = key) {
                        fail("old or ambiguous document reopened")
                        first
                    }
                    fail("duplicate target accepted")
                } catch (_: IllegalStateException) { }
                assertTrue(file.canSaveAs)
            }
            val other = ByteArrayOutputStream()
            val written = file.save(this::directory, keepPreview = true, destinationKey = "other") { other }
            assertEquals(bytes.size.toLong(), written)
            assertArrayEquals(bytes, other.toByteArray())
            assertArrayEquals(leftBehind, first.toByteArray())
            assertTrue(file.hasPreview)
            assertFalse(file.canSaveAs)
            assertTrue(operations.drop(before.size).all { it == "directory" || it == "progress" })
            file.discard()
        }
    }

    @Test fun leavingDuringWriteAndRegrantBeforeSaveAsCannotReuseTheStage() = scenario {
        live.retain(id, listOf(project))
        val gateway = bound()
        screen(gateway).refresh()
        for (leave in listOf(true, false)) {
            val file = gateway.stageResult(cache, task, run, path)
            val partial = object : ByteArrayOutputStream() {
                override fun write(buffer: ByteArray, offset: Int, length: Int) {
                    super.write(buffer, offset, length)
                    if (leave) file.discard() else throw java.io.IOException("cancelled by provider")
                }
            }
            try {
                file.save(this::directory, destinationKey = "first") { partial }
                fail("unexpected success")
            } catch (failure: Exception) {
                if (leave) assertTrue(failure is IllegalStateException)
                else assertTrue(failure is java.io.IOException)
            }
            assertTrue(partial.size() in 1 until bytes.size)
            val leftBehind = partial.toByteArray()
            if (!leave) {
                assertTrue(file.canSaveAs)
                live.retain(id, listOf(replacement))
                refused(DeviceHistorySyncError.NOT_SHARED) {
                    file.save(this::directory, destinationKey = "second") { error("reopened after regrant") }
                }
            }
            assertFalse(file.canSaveAs)
            assertFalse(file.hasPreview)
            assertTrue(checkNotNull(cache.list()).isEmpty())
            assertArrayEquals(leftBehind, partial.toByteArray())
        }
    }

    @Test fun cancellationDuringProviderWriteDoesNotRetryOrPublishAPreview() = scenario {
        val gateway = open()
        screen(gateway).refresh()
        val file = gateway.stageResult(cache, task, run, path)
        val before = operations.toList()
        lateinit var job: kotlinx.coroutines.Job
        var opens = 0
        val partial = object : ByteArrayOutputStream() {
            override fun write(buffer: ByteArray, offset: Int, length: Int) {
                super.write(buffer, offset, length)
                job.cancel()
            }
        }
        job = scope.async(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            file.save(this@scenario::directory, keepPreview = true, destinationKey = "first") {
                opens++
                partial
            }
        }
        job.start()
        job.join()
        assertTrue(job.isCancelled)
        assertEquals(1, opens)
        assertTrue(partial.size() in 1 until bytes.size)
        assertArrayEquals(bytes.copyOf(partial.size()), partial.toByteArray())
        assertFalse(file.hasPreview)
        assertFalse(file.canSaveAs)
        assertTrue(checkNotNull(cache.list()).isEmpty())
        assertEquals(before + listOf("directory", "progress"), operations)
    }

    @Test fun aPartialProviderWriteCannotBecomeAResultForTheReplacementGrant() = scenario {
        live.retain(id, listOf(project))
        val old = bound()
        screen(old).refresh()
        path = "报价/清单.pdf"
        val file = old.stageResult(cache, task, run, path)
        val before = operations.toList()
        val target = object : ByteArrayOutputStream() {
            override fun write(buffer: ByteArray, offset: Int, length: Int) {
                super.write(buffer, offset, length)
                live.retain(id, listOf(replacement))
            }
        }
        refused(DeviceHistorySyncError.NOT_SHARED) {
            file.save(this::directory, keepPreview = true) { target }
        }
        assertTrue(target.size() in 1 until bytes.size)
        assertArrayEquals(bytes.copyOf(target.size()), target.toByteArray())
        assertFalse(file.hasPreview)
        assertFalse(old.isPaired(id))
        val next = bound(replacement)
        assertTrue(next.isPaired(id))
        refused(DeviceHistorySyncError.NOT_SHARED) { next.stageResult(cache, task, run, path) }
        assertEquals(before + listOf("directory", "progress"), operations)
    }

    @Test fun expiredPickerAndClosingDestinationNeverReportNewGrantSuccess() = scenario {
        live.retain(id, listOf(project))
        val g = bound()
        g.remoteTaskDetail(id, task)
        val first = g.stageResult(cache, task, run, path)
        val saved = object : ByteArrayOutputStream() {
            override fun close() {
                super.close()
                live.retain(id, listOf(replacement))
            }
        }
        refused(DeviceHistorySyncError.NOT_SHARED) { first.save({ listOf(project) }) { saved } }
        assertArrayEquals(bytes, saved.toByteArray())
        live.retain(id, listOf(project))
        val next = bound()
        next.remoteTaskDetail(id, task)
        val second = next.stageResult(cache, task, run, path)
        live.retain(id, listOf(project.copy(files = false)))
        refused(DeviceHistorySyncError.NOT_SHARED) {
            second.save({ error("Expired picker queried the directory") }) { error("Opened a destination") }
        }
        assertArrayEquals(bytes, saved.toByteArray())
    }
}
