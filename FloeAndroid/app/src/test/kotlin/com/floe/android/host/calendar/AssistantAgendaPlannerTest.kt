// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.calendar

import com.floe.android.core.calendar.CalendarCreateRequest
import com.floe.android.core.calendar.CalendarDeleteRequest
import com.floe.android.core.calendar.CalendarEventPageRow
import com.floe.android.core.calendar.CalendarEventRow
import com.floe.android.core.calendar.CalendarPatch
import com.floe.android.core.calendar.CalendarProviderBackend
import com.floe.android.core.calendar.CalendarProviderFailure
import com.floe.android.core.calendar.CalendarProviderFailureCode
import com.floe.android.core.calendar.CalendarReceiptRow
import com.floe.android.core.calendar.CalendarSnapshotRow
import com.floe.android.core.calendar.CalendarSummaryRow
import com.floe.android.core.calendar.CalendarUpdateRequest
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.time.ZonedDateTime
import java.util.UUID
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AssistantAgendaPlannerTest {
    private val zone = ZoneId.of("Australia/Sydney")
    private val zoneId = zone.id
    private val day: LocalDate = LocalDate.of(2026, 12, 21)
    private val now: Long = at(8, 0)

    private fun at(hour: Int, minute: Int): Long =
        ZonedDateTime.of(day, LocalTime.of(hour, minute), zone).toInstant().toEpochMilli()

    private fun item(id: String, start: Long, end: Long) = AgendaItem(id, id, start, end)

    @Test
    fun overlappingDetectsNestedConflictsAndIgnoresTouchingBoundaries() {
        val items = listOf(
            item("series@10", at(10, 0), at(11, 0)),
            item("nested", at(10, 15), at(10, 30)),
            item("touching", at(11, 30), at(12, 0)),
            item("late", at(10, 45), at(11, 30)),
            item("invalid", at(12, 0), at(12, 0)),
        )
        assertEquals(setOf("series@10", "nested", "late"), AssistantAgendaRules.overlapping(items))
    }

    @Test
    fun freeHourAlignsToQuarterHourSkipsInProgressAndHonorsWorkingDayEnd() {
        // 08:50 + 30 min lead = 09:20 -> rounds up to 09:30, but an in-progress
        // 09:10–10:10 event pushes the candidate to 10:15 before a 10:30 event.
        val busy = listOf(
            item("inProgress", at(9, 10), at(10, 10)),
            item("next", at(10, 30), at(11, 30)),
        )
        assertEquals(
            at(11, 30),
            AssistantAgendaRules.freeHour(at(9, 0), at(18, 0), at(9, 20), busy, zoneId),
        )
        // Window ending at 12:29 cannot fit a full hour after 11:30.
        assertNull(
            AssistantAgendaRules.freeHour(at(9, 0), at(12, 29), at(9, 20), busy, zoneId),
        )
        // Exact quarter-hour cursor is preserved.
        assertEquals(
            at(11, 45),
            AssistantAgendaRules.freeHour(at(9, 0), at(18, 0), at(11, 45), busy, zoneId),
        )
    }

    @Test
    fun scheduleCreatesEventThenReminderAndVerifiesBothReceipts() = runBlocking {
        val backend = FakeCalendarBackend()
        val reminders = RecordingReminderTransport()
        val transport = FakeC06CalendarTransport(reminders) { now }
        val planner = planner(backend, transport, reminders)

        val snapshot = planner.newAppointment("Design review", at(10, 0), calendarID = 7L, zoneId = zoneId)

        assertNull(snapshot.issue)
        assertEquals(1, backend.events.size)
        assertEquals(1, transport.records.size)
        val plan = snapshot.entries.single()
        assertEquals(AppointmentStep.DONE, plan.step)
        assertEquals(1L, plan.eventID)
        assertEquals(at(9, 30), plan.todoDueMillis)
        assertEquals("scheduled", plan.reminderState)
        assertEquals(1, backend.createCalls)
        assertEquals(1, transport.saveCalls)
        assertEquals(1, reminders.armCalls.size)
    }

    @Test
    fun scheduleRefusesTimeConflictWithoutWritingAnything() = runBlocking {
        val backend = FakeCalendarBackend()
        backend.seedEvent(11L, "Standup", at(10, 30), at(11, 0))
        val reminders = RecordingReminderTransport()
        val transport = FakeC06CalendarTransport(reminders) { now }
        val planner = planner(backend, transport, reminders)

        val snapshot = planner.newAppointment("Deep work", at(10, 0), calendarID = 7L, zoneId = zoneId)

        assertEquals(AssistantAgendaErrorCode.CONFLICT, snapshot.issue)
        assertEquals(0, backend.createCalls)
        assertEquals(0, transport.saveCalls)
        assertTrue(snapshot.entries.isEmpty())
        assertEquals(1, backend.events.size)
    }

    @Test
    fun delayMovesVerifiedEventAndReminderTogetherAndSkipsSelfConflict() = runBlocking {
        val backend = FakeCalendarBackend()
        val reminders = RecordingReminderTransport()
        val transport = FakeC06CalendarTransport(reminders) { now }
        val planner = planner(backend, transport, reminders)
        val created = planner.newAppointment("Design review", at(10, 0), calendarID = 7L, zoneId = zoneId)
        val id = created.entries.single().id

        val delayed = planner.delay(id, zoneId)

        assertNull(delayed.issue)
        val plan = delayed.entries.single()
        assertEquals(AppointmentStep.DONE, plan.step)
        assertEquals(at(11, 0), plan.startMillis)
        assertNull(plan.previousStartMillis)
        assertEquals(at(11, 0), backend.events.getValue(1L).startMillis)
        assertEquals(at(12, 0), backend.events.getValue(1L).endMillis)
        assertEquals(at(10, 30), transport.records.values.single().dueAtMillis)
        assertEquals(1, backend.events.size)
        assertEquals(1, transport.records.size)
        assertEquals(1, backend.createCalls)
        assertEquals(1, backend.updateCalls)
        assertEquals(2, transport.saveCalls)
    }

    @Test
    fun delayRefusesWhenTargetHourCollidesWithAnotherEvent() = runBlocking {
        val backend = FakeCalendarBackend()
        val reminders = RecordingReminderTransport()
        val transport = FakeC06CalendarTransport(reminders) { now }
        val planner = planner(backend, transport, reminders)
        val created = planner.newAppointment("Design review", at(10, 0), calendarID = 7L, zoneId = zoneId)
        val id = created.entries.single().id
        backend.seedEvent(99L, "Lunch", at(11, 0), at(12, 0))

        val delayed = planner.delay(id, zoneId)

        assertEquals(AssistantAgendaErrorCode.CONFLICT, delayed.issue)
        assertEquals(created.entries.single(), delayed.entries.single())
        assertEquals(0, backend.updateCalls)
        assertEquals(at(10, 0), backend.events.getValue(1L).startMillis)
        assertEquals(at(9, 30), transport.records.values.single().dueAtMillis)
    }

    @Test
    fun eventSavedReminderFailureResumesOnlyReminderWithoutDuplicateEvent() = runBlocking {
        val backend = FakeCalendarBackend()
        val reminders = RecordingReminderTransport()
        val transport = FakeC06CalendarTransport(reminders) { now }
        val planner = planner(backend, transport, reminders)
        transport.unavailable = true

        val partial = planner.newAppointment("Design review", at(10, 0), calendarID = 7L, zoneId = zoneId)

        assertEquals(AssistantAgendaErrorCode.PROVIDER_FAILED, partial.issue)
        val saved = partial.entries.single()
        assertEquals(AppointmentStep.REMINDER, saved.step)
        assertEquals(1L, saved.eventID)
        assertEquals(1, backend.createCalls)

        // Session recovers; resuming finishes ONLY the missing reminder.
        transport.unavailable = false
        val resumed = planner.resume(saved.id, zoneId)

        assertNull(resumed.issue)
        assertEquals(AppointmentStep.DONE, resumed.entries.single().step)
        assertEquals(1, backend.createCalls)
        assertEquals(1, backend.events.size)
        assertEquals(1, transport.records.size)
    }

    @Test
    fun processDeathDuringWritingEventReconcilesReadOnlyWithoutDuplicateCreate() = runBlocking {
        val backend = FakeCalendarBackend()
        val reminders = RecordingReminderTransport()
        val transport = FakeC06CalendarTransport(reminders) { now }
        val store = InMemoryAgendaStore()
        val firstPlanner = planner(backend, transport, reminders, store)

        // Simulate process exit after the provider insert committed while the
        // journal was still WRITING_EVENT (no eventID recorded yet).
        backend.commitThenThrow = true
        val crashed = firstPlanner.newAppointment("Design review", at(10, 0), calendarID = 7L, zoneId = zoneId)
        assertEquals(AppointmentStep.WRITING_EVENT, store.items.single().step)
        assertEquals(1, backend.events.size)

        // A fresh planner instance (new process) reconciles from the real
        // provider rows and finishes the reminder without a second insert.
        val reborn = planner(backend, transport, reminders, store)
        val refreshed = reborn.refresh(zoneId)

        assertEquals(AppointmentStep.REMINDER, refreshed.entries.single().step)
        assertEquals(1L, refreshed.entries.single().eventID)
        val done = reborn.resume(refreshed.entries.single().id, zoneId)
        assertEquals(AppointmentStep.DONE, done.entries.single().step)
        assertEquals(1, backend.createCalls)
        assertEquals(1, backend.events.size)
        assertEquals(1, transport.records.size)
    }

    @Test
    fun processDeathDuringWritingReminderReconcilesReadOnlyWithoutDuplicateTodo() = runBlocking {
        val backend = FakeCalendarBackend()
        val reminders = RecordingReminderTransport()
        val transport = FakeC06CalendarTransport(reminders) { now }
        val store = InMemoryAgendaStore()
        val planner = planner(backend, transport, reminders, store)

        // Swift commits the todo row, then its 20s bridge semaphore times out
        // and reports mutationUnknown. The journal stays WRITING_REMINDER.
        transport.failSaveAfterCommitWithUnknown = true
        val uncertain = planner.newAppointment("Design review", at(10, 0), calendarID = 7L, zoneId = zoneId)

        assertEquals(AssistantAgendaErrorCode.UNCERTAIN_OUTCOME, uncertain.issue)
        assertEquals(AppointmentStep.WRITING_REMINDER, uncertain.entries.single().step)
        assertEquals(1, transport.records.size)

        val refreshed = planner.refresh(zoneId)
        assertEquals(AppointmentStep.DONE, refreshed.entries.single().step)
        assertNotNull(refreshed.entries.single().todoID)
        assertEquals(1, transport.saveCalls)
        assertEquals(1, transport.records.size)
    }

    @Test
    fun uncertainReminderWriteWithNoMatchRequiresExplicitConfirmation() = runBlocking {
        val backend = FakeCalendarBackend()
        val reminders = RecordingReminderTransport()
        val transport = FakeC06CalendarTransport(reminders) { now }
        val store = InMemoryAgendaStore()
        store.items.add(
            AssistantAppointment(
                id = UUID.randomUUID().toString(),
                title = "Ghost reminder",
                startMillis = at(10, 0),
                calendarID = 7L,
                eventID = 1L,
                step = AppointmentStep.WRITING_REMINDER,
            ),
        )
        backend.seedEvent(1L, "Ghost reminder", at(10, 0), at(11, 0))
        val planner = planner(backend, transport, reminders, store)

        val refreshed = planner.refresh(zoneId)
        val entry = refreshed.entries.single()
        assertTrue(entry.needsReview)

        // Blind resume is refused while unconfirmed.
        val refused = planner.resume(entry.id, zoneId)
        assertEquals(AssistantAgendaErrorCode.UNCERTAIN_OUTCOME, refused.issue)
        assertEquals(0, transport.saveCalls)

        // Only after explicit user confirmation is it reset to REMINDER.
        planner.confirmNotCreated(entry.id, zoneId)
        assertEquals(AppointmentStep.REMINDER, store.items.single().step)
        assertFalse(store.items.single().needsReview)
        assertEquals(0, transport.saveCalls)
    }

    @Test
    fun permissionRevocationBlocksCreateAndDelayWithoutMutatingProvider() = runBlocking {
        val backend = FakeCalendarBackend()
        val reminders = RecordingReminderTransport()
        val transport = FakeC06CalendarTransport(reminders) { now }
        val planner = planner(backend, transport, reminders)
        val created = planner.newAppointment("Design review", at(10, 0), calendarID = 7L, zoneId = zoneId)
        val id = created.entries.single().id

        backend.writeGranted = false
        val deniedDelay = planner.delay(id, zoneId)
        assertEquals(AssistantAgendaErrorCode.WRITE_PERMISSION_DENIED, deniedDelay.issue)
        assertEquals(0, backend.updateCalls)
        assertEquals(at(10, 0), backend.events.getValue(1L).startMillis)

        backend.writeGranted = true
        backend.readGranted = false
        val deniedCreate = planner.newAppointment("Another", at(14, 0), calendarID = 7L, zoneId = zoneId)
        assertEquals(AssistantAgendaErrorCode.PERMISSION_DENIED, deniedCreate.issue)
        assertEquals(1, backend.createCalls)
        assertEquals(1, transport.saveCalls)
    }

    @Test
    fun blockedNotificationsStillSavePairAndReportHonestIssue() = runBlocking {
        val backend = FakeCalendarBackend()
        val reminders = RecordingReminderTransport().apply { notificationsEnabled = false }
        val transport = FakeC06CalendarTransport(reminders) { now }
        val planner = planner(backend, transport, reminders)

        val snapshot = planner.newAppointment("Design review", at(10, 0), calendarID = 7L, zoneId = zoneId)

        assertEquals(AssistantAgendaErrorCode.NOTIFICATIONS_BLOCKED, snapshot.issue)
        val plan = snapshot.entries.single()
        assertEquals(AppointmentStep.DONE, plan.step)
        assertEquals("notificationsBlocked", plan.reminderState)
        assertTrue(reminders.armed.isEmpty())
        assertEquals(1, transport.records.size)
    }

    private fun planner(
        backend: FakeCalendarBackend,
        transport: FakeC06CalendarTransport,
        reminders: RecordingReminderTransport,
        store: InMemoryAgendaStore = InMemoryAgendaStore(),
    ) = AssistantAgendaPlanner(
        backend = backend,
        client = C06CalendarClient(transport),
        reminders = reminders,
        notificationsUsable = { reminders.notificationsEnabled },
        owner = { C06CalendarOwnerRef("owner-token-1234", nativeEpoch = 1L) },
        store = store,
        clock = { now },
    )

    private class InMemoryAgendaStore : AssistantAgendaStore {
        val items = ArrayList<AssistantAppointment>()
        override fun load(): List<AssistantAppointment> = items.toList()
        override fun saveAll(items: List<AssistantAppointment>) {
            this.items.clear()
            this.items.addAll(items)
        }
    }

    private class FakeCalendarBackend : CalendarProviderBackend {
        val calendars = listOf(
            CalendarSummaryRow(
                id = 7L,
                displayName = "Work",
                accountName = "user@example.com",
                accountType = "com.google",
                ownerAccount = "user@example.com",
                timeZone = "Australia/Sydney",
                color = 0,
                accessLevel = 700,
                writable = true,
                visible = true,
                isPrimary = true,
            ),
        )
        val events = LinkedHashMap<Long, CalendarEventRow>()
        var readGranted = true
        var writeGranted = true
        var createCalls = 0
        var updateCalls = 0
        var commitThenThrow = false
        private var nextID = 1L

        fun seedEvent(id: Long, title: String, start: Long, end: Long) {
            events[id] = CalendarEventRow(
                eventID = id,
                calendarID = 7L,
                calendarName = "Work",
                title = title,
                startMillis = start,
                endMillis = end,
                allDay = false,
                timeZone = "Australia/Sydney",
                location = null,
                notes = null,
                recurrence = null,
                originalInstanceTimeMillis = null,
                status = 1,
            )
            nextID = maxOf(nextID, id + 1)
        }

        override fun snapshot(): CalendarSnapshotRow = CalendarSnapshotRow(
            providerAvailable = true,
            readGranted = readGranted,
            writeGranted = writeGranted,
            calendars = calendars,
            revision = 1L,
        )

        override fun instances(
            startMillis: Long,
            endMillis: Long,
            calendarID: Long?,
            query: String?,
            limit: Int,
            offset: Int,
        ): CalendarEventPageRow {
            if (!readGranted) {
                throw CalendarProviderFailure(CalendarProviderFailureCode.PERMISSION_DENIED, "read denied")
            }
            val rows = events.values
                .filter {
                    it.status != 2 && !it.deleted && it.startMillis < endMillis && it.endMillis > startMillis &&
                        (calendarID == null || it.calendarID == calendarID)
                }
                .sortedBy { it.startMillis }
            return CalendarEventPageRow(rows.drop(offset).take(limit), offset + limit < rows.size, rows.size)
        }

        override fun event(eventID: Long): CalendarEventRow {
            if (!readGranted) {
                throw CalendarProviderFailure(CalendarProviderFailureCode.PERMISSION_DENIED, "read denied")
            }
            return events[eventID]
                ?: throw CalendarProviderFailure(CalendarProviderFailureCode.EVENT_NOT_FOUND, "missing")
        }

        override fun create(request: CalendarCreateRequest): CalendarReceiptRow {
            if (!writeGranted) {
                throw CalendarProviderFailure(CalendarProviderFailureCode.WRITE_PERMISSION_DENIED, "write denied")
            }
            createCalls += 1
            val id = nextID++
            seedEvent(id, request.title, request.startMillis, request.endMillis)
            if (commitThenThrow) {
                commitThenThrow = false
                throw CalendarProviderFailure(CalendarProviderFailureCode.MUTATION_UNKNOWN, "simulated crash")
            }
            return CalendarReceiptRow("create", id, 7L, request.startMillis, false, true, "targetOccurrence", listOf("id"))
        }

        override fun update(request: CalendarUpdateRequest): CalendarReceiptRow {
            if (!writeGranted) {
                throw CalendarProviderFailure(CalendarProviderFailureCode.WRITE_PERMISSION_DENIED, "write denied")
            }
            updateCalls += 1
            val existing = events[request.eventID]
                ?: throw CalendarProviderFailure(CalendarProviderFailureCode.EVENT_NOT_FOUND, "missing")
            val patch: CalendarPatch = request.patch
            val updated = existing.copy(
                title = patch.title ?: existing.title,
                startMillis = patch.startMillis ?: existing.startMillis,
                endMillis = patch.endMillis ?: existing.endMillis,
            )
            events[request.eventID] = updated
            return CalendarReceiptRow("update", existing.eventID, 7L, updated.startMillis, false, true, "targetOccurrence", listOf("id"))
        }

        override fun delete(request: CalendarDeleteRequest): CalendarReceiptRow {
            events.remove(request.eventID)
            return CalendarReceiptRow("delete", request.eventID, 7L, null, true, true, "targetOccurrence", listOf("id"))
        }
    }
}
