// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.meetingassistant

import com.floe.android.host.calendar.C06CalendarOwnerRef
import com.floe.android.host.calendar.FakeC06CalendarTransport
import com.floe.android.host.calendar.RecordingReminderTransport
import com.floe.android.host.meeting.MeetingDetail
import com.floe.android.host.meeting.MeetingMaterial
import com.floe.android.host.meeting.MeetingMaterialKind
import com.floe.android.host.meeting.MeetingMaterialStatus
import com.floe.android.host.meeting.MeetingTranscriptSegment
import com.floe.android.host.meeting.MeetingTranscription
import java.io.File
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class MeetingTodoControllerTest {
    @get:Rule
    val temporary = TemporaryFolder()

    private val now = 1_792_000_000_000L

    private inner class Fixture {
        val store = MeetingTodoStore.forTest(File(temporary.root, "todos"), { now })
        val reminders = RecordingReminderTransport()
        val transport = FakeC06CalendarTransport(reminders) { now }
        val scope = CoroutineScope(Dispatchers.Unconfined + SupervisorJob())
        var epoch: Long? = 1L
        val controller = MeetingTodoController(
            store = store,
            scope = scope,
            ioDispatcher = Dispatchers.Unconfined,
            owner = { epoch?.let { C06CalendarOwnerRef("owner-token-1234", it) } },
            client = com.floe.android.host.calendar.C06CalendarClient(transport),
            reminders = reminders,
            clock = { now },
        )
    }

    @Test
    fun parserExtractsActionableBulletsWithRealRecordingAnchors() {
        val meetingId = UUID.randomUUID().toString()
        val materialId = UUID.randomUUID().toString()
        val detail = detail(meetingId, materialId)
        val entry = todosEntry(
            meetingId,
            """
            - Draft the quarterly report [02:15]
            1. Send budget to Alice (10:05)
            - 待 办：整理纪要 [1:02:03]
            - Not stated
            - 暂无
            """.trimIndent(),
        )

        val proposals = MeetingTodoParser.proposalsForEntry(entry, detail)

        assertEquals(3, proposals.size)
        assertEquals("Draft the quarterly report", proposals[0].text)
        assertEquals(materialId, proposals[0].source.materialId)
        assertEquals(135_000L, proposals[0].source.startMillis)

        assertEquals("Send budget to Alice", proposals[1].text)
        assertEquals(605_000L, proposals[1].source.startMillis)

        assertEquals("待 办：整理纪要", proposals[2].text)
        assertEquals(3_723_000L, proposals[2].source.startMillis)

        // Notes-only / non-playable material never fabricates a playable anchor.
        val notesOnly = detail(meetingId, boundMaterialId = null, playable = false)
        val noPlayback = MeetingTodoParser.proposalsForEntry(entry, notesOnly)
        assertTrue(noPlayback.all { it.source.materialId == null })

        // Other actions and other meetings are never parsed into this meeting.
        assertTrue(MeetingTodoParser.proposalsForEntry(entry.copy(action = MeetingAssistantAction.MINUTES), detail).isEmpty())
        assertTrue(MeetingTodoParser.proposalsForEntry(entry, detail(UUID.randomUUID().toString(), materialId)).isEmpty())
    }

    @Test
    fun normalizationPreservesWordBoundariesAndCollapsesIdeographSpaces() {
        assertEquals("re sign", MeetingTodoRules.normalized("Re   Sign"))
        assertNotEquals(MeetingTodoRules.normalized("re sign"), MeetingTodoRules.normalized("resign"))
        assertEquals("待办：整理纪要", MeetingTodoRules.normalized("待 办：整理 纪要"))
    }

    @Test
    fun repeatedConfirmationNeverRecreatesAndUserEditsAreProtected() {
        val f = Fixture()
        val meetingId = UUID.randomUUID().toString()
        val materialId = UUID.randomUUID().toString()
        val detail = detail(meetingId, materialId)
        val entry = todosEntry(meetingId, "- Draft the quarterly report [02:15]")
        f.controller.selectMeeting(meetingId, listOf(entry), detail)

        val proposal = f.controller.state.value.proposals.single()
        f.controller.confirmProposal(proposal.id)
        f.controller.confirmProposal(proposal.id)

        val saved = f.controller.state.value.todos.single()
        assertEquals(MeetingTodoStatus.OPEN, saved.status)
        assertEquals(MeetingTodoOrigin.AI_PROPOSED, saved.origin)
        assertFalse(saved.userModified)
        assertTrue(f.controller.state.value.proposals.isEmpty())
        assertEquals(1, f.store.load(meetingId).todos.size)

        // User edits text and completes the row -> protected from later AI turns.
        f.controller.updateTodoText(saved.id, "Draft board deck")
        f.controller.setTodoStatus(saved.id, MeetingTodoStatus.DONE)
        val secondTurn = todosEntry(meetingId, "- draft  the quarterly report [03:00]")
        f.controller.syncAssistantEntries(meetingId, listOf(entry, secondTurn), detail)

        val afterProposal = f.store.load(meetingId).todos.single()
        assertEquals(saved.id, afterProposal.id)
        assertEquals("Draft board deck", afterProposal.text)
        assertEquals(MeetingTodoStatus.DONE, afterProposal.status)
        assertTrue(f.controller.state.value.proposals.isEmpty())
    }

    @Test
    fun dismissedProposalDoesNotReappearAfterReload() {
        val f = Fixture()
        val meetingId = UUID.randomUUID().toString()
        val detail = detail(meetingId, UUID.randomUUID().toString())
        val entry = todosEntry(meetingId, "- First task\n- Second task")
        f.controller.selectMeeting(meetingId, listOf(entry), detail)
        val proposals = f.controller.state.value.proposals
        assertEquals(2, proposals.size)

        f.controller.dismissProposal(proposals[0].id)
        f.controller.confirmProposal(proposals[1].id)

        val reloaded = Fixture()
        reloaded.controller.selectMeeting(meetingId, listOf(entry), detail)
        assertTrue(reloaded.controller.state.value.proposals.isEmpty())
        assertEquals(listOf("Second task"), reloaded.controller.state.value.todos.map { it.text })
    }

    @Test
    fun switchingMeetingsIsolatesRowsAndFencesLateCallbacksAndDeletion() {
        val f = Fixture()
        val first = UUID.randomUUID().toString()
        val second = UUID.randomUUID().toString()
        val materialId = UUID.randomUUID().toString()
        val firstDetail = detail(first, materialId)
        val secondDetail = detail(second, materialId)
        val firstEntry = todosEntry(first, "- First meeting action")
        val secondEntry = todosEntry(second, "- Second meeting action")

        f.controller.selectMeeting(first, listOf(firstEntry), firstDetail)
        f.controller.confirmProposal(f.controller.state.value.proposals.single().id)
        val firstTodo = f.controller.state.value.todos.single()

        f.controller.selectMeeting(second, listOf(secondEntry), secondDetail)
        assertTrue(f.controller.state.value.todos.isEmpty())
        assertEquals(listOf("Second meeting action"), f.controller.state.value.proposals.map { it.text })

        // A late assistant emission for meeting A while B is selected is fenced.
        f.controller.syncAssistantEntries(first, listOf(firstEntry), firstDetail)
        assertEquals(second, f.controller.state.value.meetingId)
        assertTrue(f.controller.state.value.todos.isEmpty())

        // A late confirmation for A's proposal id while B is selected is a no-op.
        f.controller.confirmProposal("$first:entry#0")
        assertTrue(f.store.load(second).todos.isEmpty())

        // Deleting A clears only A and tombstones late callbacks for A.
        f.controller.selectMeeting(first, listOf(firstEntry), firstDetail)
        assertEquals(listOf(firstTodo.id), f.controller.state.value.todos.map { it.id })
        kotlinx.coroutines.runBlocking { f.controller.onMeetingDeleted(first) }
        assertTrue(f.store.load(first).todos.isEmpty())
        f.controller.confirmProposal("$first:entry#0")
        assertTrue(f.store.load(first).todos.isEmpty())

        f.controller.selectMeeting(second, listOf(secondEntry), secondDetail)
        assertTrue(f.controller.state.value.todos.isEmpty())
        assertEquals(listOf("Second meeting action"), f.controller.state.value.proposals.map { it.text })
    }

    @Test
    fun reminderLifecycleCreatesRealC06TodoAndSyncsCompletionOnStatusChange() {
        val f = Fixture()
        val meetingId = UUID.randomUUID().toString()
        val materialId = UUID.randomUUID().toString()
        f.controller.selectMeeting(meetingId, emptyList(), detail(meetingId, materialId))
        f.controller.addTodo(
            "Send budget to Alice",
            MeetingTodoSource(materialId = materialId, startMillis = 605_000L),
        )
        val item = f.controller.state.value.todos.single()
        assertEquals(materialId, item.source.materialId)
        assertEquals(605_000L, item.source.startMillis)

        val due = now + 7_200_000L
        f.controller.saveReminder(item.id, "Send budget to Alice", "Sync · 10:05", due, 15)

        val reminded = f.controller.state.value.todos.single()
        assertEquals(MeetingReminderPhase.SAVED, reminded.reminderPhase)
        assertNotNull(reminded.c06TodoId)
        assertEquals(15, reminded.reminderMinutesBefore)
        assertEquals(1, f.transport.records.size)
        assertTrue(f.reminders.armed.containsKey(reminded.c06TodoId))

        // Duplicate create on an already-saved row is refused.
        f.controller.saveReminder(item.id, "Send budget to Alice", "Sync · 10:05", due, 15)
        assertEquals(MeetingTodoError.UNCONFIRMED_EXISTS, f.controller.state.value.error)
        assertEquals(1, f.transport.saveCalls)

        // Completing/dismissing the meeting to-do completes the C06 reminder.
        f.controller.setTodoStatus(item.id, MeetingTodoStatus.DONE)
        assertTrue(f.transport.records.getValue(reminded.c06TodoId!!).completed)
        assertFalse(f.reminders.armed.containsKey(reminded.c06TodoId))

        // Reopening re-arms the still-future reminder.
        f.controller.setTodoStatus(item.id, MeetingTodoStatus.OPEN)
        assertFalse(f.transport.records.getValue(reminded.c06TodoId).completed)
        assertTrue(f.reminders.armed.containsKey(reminded.c06TodoId))
    }

    @Test
    fun uncertainReminderWriteBlocksBlindRetryUntilChecked() {
        val f = Fixture()
        val meetingId = UUID.randomUUID().toString()
        val detail = detail(meetingId, UUID.randomUUID().toString())
        f.controller.selectMeeting(meetingId, emptyList(), detail)
        f.controller.addTodo("Original meeting task", MeetingTodoSource.NONE)
        val item = f.controller.state.value.todos.single()
        val due = now + 3_600_000L

        f.transport.failSaveAfterCommitWithUnknown = true
        f.controller.saveReminder(item.id, "Prepare slides", "", due, 0)

        val uncertain = f.controller.state.value.todos.single()
        assertEquals(MeetingReminderPhase.UNCONFIRMED, uncertain.reminderPhase)
        assertEquals(MeetingTodoError.UNCONFIRMED_EXISTS, f.controller.state.value.error)
        assertEquals(1, f.transport.saveCalls)

        // Blind retry is refused; the explicit check links the real committed row.
        f.controller.saveReminder(item.id, "Prepare slides", "", due, 0)
        assertEquals(1, f.transport.saveCalls)
        f.controller.confirmUnconfirmedMissing(item.id)
        val linked = f.controller.state.value.todos.single()
        assertEquals(MeetingReminderPhase.SAVED, linked.reminderPhase)
        assertEquals(f.transport.records.keys.single(), linked.c06TodoId)
        assertEquals(1, f.transport.saveCalls)
        assertEquals("Prepare slides", linked.reminderTitle)
        assertEquals(null, linked.reminderState)
    }

    @Test
    fun processDeathDuringPreparingReloadsAsUnconfirmedAndResetsOnlyWhenAbsent() {
        val f = Fixture()
        val meetingId = UUID.randomUUID().toString()
        val detail = detail(meetingId, UUID.randomUUID().toString())
        f.controller.selectMeeting(meetingId, emptyList(), detail)
        f.controller.addTodo("Call vendor", MeetingTodoSource.NONE)
        val item = f.controller.state.value.todos.single()

        // Simulate a journal file left in PREPARING by a killed process.
        val root = File(temporary.root, "todos")
        val file = File(root, "meeting-todos.json")
        val json = JSONObject(file.readText())
        val todos = json.getJSONArray("meetings").getJSONObject(0).getJSONArray("todos")
        for (i in 0 until todos.length()) {
            if (todos.getJSONObject(i).getString("id") == item.id) {
                todos.getJSONObject(i).put("reminderPhase", "PREPARING")
            }
        }
        file.writeText(json.toString())

        val reborn = Fixture()
        reborn.controller.selectMeeting(meetingId, emptyList(), detail)
        val recovered = reborn.controller.state.value.todos.single()
        assertEquals(MeetingReminderPhase.UNCONFIRMED, recovered.reminderPhase)

        // No matching C06 row exists: explicit confirmation clears the marker
        // without creating anything, then the user may explicitly create once.
        reborn.controller.confirmUnconfirmedMissing(item.id)
        assertNull(reborn.controller.state.value.todos.single().reminderPhase)
        assertEquals(0, reborn.transport.saveCalls)

        reborn.controller.saveReminder(item.id, "Call vendor", "", now + 3_600_000L, 0)
        assertEquals(MeetingReminderPhase.SAVED, reborn.controller.state.value.todos.single().reminderPhase)
        assertEquals(1, reborn.transport.saveCalls)
    }

    private fun detail(
        meetingId: String,
        boundMaterialId: String?,
        playable: Boolean = true,
    ): MeetingDetail {
        val materials = boundMaterialId?.let { id ->
            listOf(
                MeetingMaterial(
                    id = id,
                    meetingId = meetingId,
                    kind = MeetingMaterialKind.RECORDING,
                    displayName = "take.m4a",
                    order = 0L,
                    createdAtMillis = now,
                    durationMillis = 3_900_000L,
                    sizeBytes = 1024L,
                    status = MeetingMaterialStatus.COMPLETED,
                    isPlayable = playable,
                    mimeType = "audio/mp4",
                    incompleteReason = null,
                ),
            )
        }.orEmpty()
        return MeetingDetail(
            id = meetingId,
            title = "Weekly sync",
            createdAtMillis = now,
            updatedAtMillis = now,
            notes = "Notes",
            notesRevision = 1L,
            revision = 2L,
            transcription = MeetingTranscription(
                revision = 3L,
                materialId = boundMaterialId,
                segments = listOf(MeetingTranscriptSegment("s1", 0L, 10_000L, "Let's review", "Alice")),
            ),
            materials = materials,
            recordings = materials,
            imports = emptyList(),
        )
    }

    private fun todosEntry(meetingId: String, answer: String): MeetingAssistantEntry = MeetingAssistantEntry(
        id = "$meetingId:entry",
        action = MeetingAssistantAction.TODOS,
        question = "",
        status = MeetingAssistantEntryStatus.ANSWERED,
        answer = answer,
        createdAtMillis = now,
        notesRevision = 1L,
        transcriptRevision = 3L,
        conversationId = UUID.randomUUID().toString(),
        runId = UUID.randomUUID().toString(),
        assistantMessageId = UUID.randomUUID().toString(),
    )
}
