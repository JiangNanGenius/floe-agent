// SPDX-License-Identifier: MPL-2.0
//
// Android counterpart of iPadOS 437 AssistantAgendaPlanner / AssistantAgenda.
//
// * Today’s overlap set and the next local quarter-hour one-hour slot are
//   computed on-device from real CalendarContract instances. Event titles and
//   times never enter a model prompt, follow-up database or notification
//   payload.
// * A pair (one 1-hour calendar event + one App-local C06 todo reminder 30
//   minutes before it) advances through a durable journal. The intent is
//   persisted BEFORE each provider/todo write and verified against the real
//   system receipt afterwards. An interrupted or uncertain write is
//   reconciled read-only first and is never blindly re-created.
// * Only user-created pairs in this journal are delayed or edited. Inferred
//   calendar rows are never mutated, and Android never silently picks a
//   default calendar: a new event requires an explicit writable calendar.
//
// This file is deliberately free of Android framework imports so every rule
// and recovery path runs in plain JVM unit tests.

package com.floe.android.host.calendar

import com.floe.android.core.calendar.CalendarCreateRequest
import com.floe.android.core.calendar.CalendarEventRow
import com.floe.android.core.calendar.CalendarPatch
import com.floe.android.core.calendar.CalendarProviderBackend
import com.floe.android.core.calendar.CalendarProviderFailure
import com.floe.android.core.calendar.CalendarProviderFailureCode
import com.floe.android.core.calendar.CalendarProviderRules
import com.floe.android.core.calendar.CalendarUpdateRequest
import java.io.File
import java.io.FileOutputStream
import java.nio.channels.FileChannel
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.time.ZonedDateTime
import java.util.UUID
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject

internal const val AGENDA_HOUR_MILLIS = 3_600_000L
internal const val AGENDA_REMINDER_LEAD_MILLIS = 1_800_000L
private const val CALENDAR_STATUS_CANCELED = 2

/** Transient calendar projection. Never persisted or sent to a model. */
internal data class AgendaItem(
    val id: String,
    val title: String,
    val startMillis: Long,
    val endMillis: Long,
)

internal object AssistantAgendaRules {
    /** Exact port of 437 `AssistantAgendaItem.overlapping`. */
    fun overlapping(items: List<AgendaItem>): Set<String> {
        val valid = items.filter { it.endMillis > it.startMillis }.sortedBy { it.startMillis }
        val seen = HashSet<String>()
        var latest: AgendaItem? = null
        val result = HashSet<String>()
        for (item in valid) {
            if (!seen.add(item.id)) continue
            val currentLatest = latest
            if (currentLatest != null && item.startMillis < currentLatest.endMillis) {
                result.add(currentLatest.id)
                result.add(item.id)
            }
            if (currentLatest == null || item.endMillis > currentLatest.endMillis) {
                latest = item
            }
        }
        return result
    }

    /**
     * Exact port of 437 `AssistantAgendaItem.freeHour(in:after:busy:calendar:)`.
     * Finds a full elapsed hour starting on a local quarter hour. Includes
     * events already in progress and never crosses the supplied window.
     */
    fun freeHour(
        windowStartMillis: Long,
        windowEndMillis: Long,
        afterMillis: Long,
        busy: List<AgendaItem>,
        zoneId: String,
    ): Long? {
        val zone = runCatching { ZoneId.of(zoneId) }.getOrElse { ZoneId.systemDefault() }
        val lower = maxOf(windowStartMillis, afterMillis)
        if (lower >= windowEndMillis) return null
        val sorted = busy
            .filter { it.endMillis > lower && it.startMillis < windowEndMillis && it.endMillis > it.startMillis }
            .sortedBy { it.startMillis }
        var cursor = lower
        for (item in sorted) {
            if (item.endMillis <= cursor) continue
            val candidate = roundUpQuarterHour(cursor, zone) ?: return null
            if (candidate + AGENDA_HOUR_MILLIS <= item.startMillis) return candidate
            cursor = maxOf(cursor, item.endMillis)
        }
        val candidate = roundUpQuarterHour(cursor, zone) ?: return null
        return if (candidate + AGENDA_HOUR_MILLIS <= windowEndMillis) candidate else null
    }

    /** Round up to the next local 15-minute boundary unless already exact. */
    fun roundUpQuarterHour(millis: Long, zone: ZoneId): Long? {
        val zoned = Instant.ofEpochMilli(millis).atZone(zone)
        val minuteStart = zoned.withSecond(0).withNano(0)
        val remainder = minuteStart.minute % 15
        val advance = if (remainder == 0 && minuteStart == zoned) 0L else (15L - remainder).toLong()
        return minuteStart.plusMinutes(advance).toInstant().toEpochMilli()
    }

    fun dayBounds(nowMillis: Long, zoneId: String): Pair<Long, Long> {
        val zone = runCatching { ZoneId.of(zoneId) }.getOrElse { ZoneId.systemDefault() }
        val date = Instant.ofEpochMilli(nowMillis).atZone(zone).toLocalDate()
        val start = date.atStartOfDay(zone).toInstant().toEpochMilli()
        val end = date.plusDays(1).atStartOfDay(zone).toInstant().toEpochMilli()
        return start to end
    }

    /** 09:00–18:00 local on the same civil day as [nowMillis]. */
    fun workingDayBounds(nowMillis: Long, zoneId: String): Pair<Long, Long> {
        val zone = runCatching { ZoneId.of(zoneId) }.getOrElse { ZoneId.systemDefault() }
        val date: LocalDate = Instant.ofEpochMilli(nowMillis).atZone(zone).toLocalDate()
        val start = ZonedDateTime.of(date, LocalTime.of(9, 0), zone).toInstant().toEpochMilli()
        val end = ZonedDateTime.of(date, LocalTime.of(18, 0), zone).toInstant().toEpochMilli()
        return start to end
    }

    fun isBusyEvent(row: CalendarEventRow, excludeEventID: Long? = null): Boolean =
        !row.allDay &&
            !row.deleted &&
            row.status != CALENDAR_STATUS_CANCELED &&
            row.eventID != excludeEventID &&
            row.endMillis > row.startMillis

    fun overlaps(startMillis: Long, endMillis: Long, rows: List<CalendarEventRow>, excludeEventID: Long? = null): Boolean =
        rows.any {
            isBusyEvent(it, excludeEventID) && it.startMillis < endMillis && it.endMillis > startMillis
        }

    fun sameMinute(lhs: Long, rhs: Long): Boolean =
        Math.floorDiv(lhs, 60_000L) == Math.floorDiv(rhs, 60_000L)
}

internal enum class AppointmentStep {
    EVENT,
    WRITING_EVENT,
    REMINDER,
    WRITING_REMINDER,
    DONE,
}

internal enum class AssistantAgendaErrorCode {
    BUSY,
    PERMISSION_DENIED,
    WRITE_PERMISSION_DENIED,
    PROVIDER_ABSENT,
    CALENDAR_REQUIRED,
    NOTIFICATIONS_BLOCKED,
    REMINDER_FAILED,
    INVALID_SELECTION,
    CONFLICT,
    ID_CONFLICT,
    EVENT_CHANGED,
    TODO_CHANGED,
    UNCERTAIN_OUTCOME,
    NEEDS_REVIEW,
    RUNTIME_NOT_READY,
    STORAGE_FAILED,
    PROVIDER_FAILED,
}

internal class AssistantAgendaException(
    val code: AssistantAgendaErrorCode,
    val detail: String? = null,
) : Exception(detail ?: code.name)

/**
 * Durable operation state for one user-confirmed event + reminder pair.
 *
 * [eventID]/[todoID] are only ever populated from real system receipts (or an
 * exact read-only reconciliation match), never from inferred calendar rows.
 */
internal data class AssistantAppointment(
    val id: String,
    val title: String,
    val startMillis: Long,
    val previousStartMillis: Long? = null,
    val calendarID: Long? = null,
    val eventID: Long? = null,
    val todoID: String? = null,
    val todoRevision: Int? = null,
    val todoDueMillis: Long? = null,
    val reminderState: String? = null,
    val step: AppointmentStep = AppointmentStep.EVENT,
    val needsReview: Boolean = false,
) {
    val endMillis: Long get() = startMillis + AGENDA_HOUR_MILLIS
    val dueMillis: Long get() = startMillis - AGENDA_REMINDER_LEAD_MILLIS

    init {
        require(id.isNotBlank())
    }

    fun begin(): AssistantAppointment = when (step) {
        AppointmentStep.EVENT -> copy(step = AppointmentStep.WRITING_EVENT, needsReview = false)
        AppointmentStep.REMINDER -> copy(step = AppointmentStep.WRITING_REMINDER, needsReview = false)
        else -> throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "begin from $step")
    }

    fun verifiedEvent(eventID: Long, startMillis: Long): AssistantAppointment {
        if (eventID <= 0L || step != AppointmentStep.WRITING_EVENT ||
            !AssistantAgendaRules.sameMinute(startMillis, this.startMillis)
        ) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "event receipt mismatch")
        }
        return copy(eventID = eventID, step = AppointmentStep.REMINDER, needsReview = false)
    }

    fun verifiedReminder(todoID: String, revision: Int, dueMillis: Long, reminderState: String?): AssistantAppointment {
        if (todoID.isBlank() || step != AppointmentStep.WRITING_REMINDER ||
            !AssistantAgendaRules.sameMinute(dueMillis, this.dueMillis)
        ) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "reminder receipt mismatch")
        }
        return copy(
            todoID = todoID,
            todoRevision = revision,
            todoDueMillis = dueMillis,
            reminderState = reminderState,
            step = AppointmentStep.DONE,
            previousStartMillis = null,
            needsReview = false,
        )
    }

    fun delayHour(nowMillis: Long): AssistantAppointment {
        if (step != AppointmentStep.DONE || eventID == null || todoID == null || needsReview) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "delay requires a verified pair")
        }
        if (dueMillis <= nowMillis) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.INVALID_SELECTION, "pair already due")
        }
        return copy(
            previousStartMillis = startMillis,
            startMillis = endMillis,
            step = AppointmentStep.EVENT,
            needsReview = false,
        )
    }

    /** Explicit user confirmation that no orphan write exists after review. */
    fun resetAfterReview(): AssistantAppointment {
        if (!needsReview) throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "not under review")
        return when (step) {
            AppointmentStep.WRITING_EVENT -> copy(
                step = AppointmentStep.EVENT,
                eventID = null,
                needsReview = false,
            )
            AppointmentStep.WRITING_REMINDER -> copy(
                step = AppointmentStep.REMINDER,
                todoID = null,
                todoRevision = null,
                todoDueMillis = null,
                reminderState = null,
                needsReview = false,
            )
            else -> throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "nothing to reset")
        }
    }
}

internal interface AssistantAgendaStore {
    fun load(): List<AssistantAppointment>
    fun saveAll(items: List<AssistantAppointment>)
}

/** Atomic, bounded JSON journal. Corrupt files are quarantined, never deleted. */
internal class FileAssistantAgendaStore(
    private val root: File,
    private val clock: () -> Long = System::currentTimeMillis,
) : AssistantAgendaStore {
    private val lock = Any()

    override fun load(): List<AssistantAppointment> = synchronized(lock) {
        val file = File(root, FILE_NAME)
        if (!file.exists()) return emptyList()
        val text = runCatching {
            if (file.length() > MAX_FILE_BYTES) throw IllegalStateException("agendaTooLarge")
            file.readText(Charsets.UTF_8)
        }.getOrElse {
            quarantine(file)
            return emptyList()
        }
        return runCatching { decode(text) }.getOrElse {
            quarantine(file)
            emptyList()
        }
    }

    override fun saveAll(items: List<AssistantAppointment>) {
        synchronized(lock) {
            val bounded = items.takeLast(MAX_ENTRIES)
            val encoded = encode(bounded).toByteArray(Charsets.UTF_8)
            if (encoded.size > MAX_FILE_BYTES) {
                throw AssistantAgendaException(AssistantAgendaErrorCode.STORAGE_FAILED, "agendaTooLarge")
            }
            if (!root.exists() && !root.mkdirs()) {
                throw AssistantAgendaException(AssistantAgendaErrorCode.STORAGE_FAILED, "mkdirFailed")
            }
            val target = File(root, FILE_NAME)
            val temp = File(root, "$FILE_NAME.tmp")
            val written = runCatching {
                FileOutputStream(temp).use { output ->
                    output.write(encoded)
                    output.flush()
                    output.fd.sync()
                }
            }.isSuccess
            if (!written) {
                temp.delete()
                throw AssistantAgendaException(AssistantAgendaErrorCode.STORAGE_FAILED, "writeFailed")
            }
            val moved = runCatching {
                try {
                    Files.move(
                        temp.toPath(),
                        target.toPath(),
                        StandardCopyOption.ATOMIC_MOVE,
                        StandardCopyOption.REPLACE_EXISTING,
                    )
                } catch (_: AtomicMoveNotSupportedException) {
                    Files.move(temp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
                }
            }.isSuccess
            if (!moved) {
                temp.delete()
                throw AssistantAgendaException(AssistantAgendaErrorCode.STORAGE_FAILED, "renameFailed")
            }
            runCatching {
                FileChannel.open(root.toPath(), StandardOpenOption.READ).use { it.force(true) }
            }
        }
    }

    private fun quarantine(file: File) {
        runCatching {
            Files.move(
                file.toPath(),
                File(root, "$FILE_NAME.corrupt-${clock()}").toPath(),
                StandardCopyOption.REPLACE_EXISTING,
            )
        }
    }

    private fun encode(items: List<AssistantAppointment>): String {
        val array = JSONArray()
        items.forEach { item ->
            array.put(
                JSONObject().apply {
                    put("id", item.id)
                    put("title", item.title)
                    put("startMillis", item.startMillis)
                    item.previousStartMillis?.let { put("previousStartMillis", it) }
                    item.calendarID?.let { put("calendarID", it) }
                    item.eventID?.let { put("eventID", it) }
                    item.todoID?.let { put("todoID", it) }
                    item.todoRevision?.let { put("todoRevision", it) }
                    item.todoDueMillis?.let { put("todoDueMillis", it) }
                    item.reminderState?.let { put("reminderState", it) }
                    put("step", item.step.name)
                    if (item.needsReview) put("needsReview", true)
                },
            )
        }
        return JSONObject().put("version", 1).put("items", array).toString()
    }

    private fun decode(text: String): List<AssistantAppointment> {
        val rootObject = JSONObject(text)
        if (rootObject.optInt("version", -1) != 1) throw IllegalArgumentException("version")
        val array = rootObject.optJSONArray("items") ?: return emptyList()
        return (0 until array.length()).mapNotNull { index ->
            val obj = array.optJSONObject(index) ?: return@mapNotNull null
            val id = obj.optString("id").takeIf { runCatching { UUID.fromString(it) }.isSuccess }
                ?: return@mapNotNull null
            val title = obj.optString("title")
            if (title.isBlank() || title.toByteArray(Charsets.UTF_8).size > MAX_TITLE_BYTES) return@mapNotNull null
            val step = runCatching { AppointmentStep.valueOf(obj.optString("step")) }.getOrNull()
                ?: return@mapNotNull null
            val start = obj.optLong("startMillis", Long.MIN_VALUE)
            if (start == Long.MIN_VALUE) return@mapNotNull null
            AssistantAppointment(
                id = id,
                title = title,
                startMillis = start,
                previousStartMillis = obj.nullableLong("previousStartMillis"),
                calendarID = obj.nullableLong("calendarID")?.takeIf { it > 0L },
                eventID = obj.nullableLong("eventID")?.takeIf { it > 0L },
                todoID = obj.optString("todoID").takeIf { it.isNotBlank() },
                todoRevision = if (obj.has("todoRevision") && !obj.isNull("todoRevision")) {
                    obj.optInt("todoRevision")
                } else {
                    null
                },
                todoDueMillis = obj.nullableLong("todoDueMillis"),
                reminderState = obj.optString("reminderState").takeIf { it.isNotBlank() },
                step = step,
                needsReview = obj.optBoolean("needsReview", false),
            )
        }
    }

    private fun JSONObject.nullableLong(key: String): Long? =
        if (has(key) && !isNull(key)) optLong(key) else null

    private companion object {
        const val FILE_NAME = "agenda-pairs.json"
        const val MAX_FILE_BYTES = 1_048_576
        const val MAX_ENTRIES = 256
        const val MAX_TITLE_BYTES = 512
    }
}

internal data class AssistantAgendaSnapshot(
    val entries: List<AssistantAppointment> = emptyList(),
    val todayItems: List<AgendaItem> = emptyList(),
    val conflicts: Set<String> = emptySet(),
    val freeSlotMillis: Long? = null,
    val busy: Boolean = false,
    val issue: AssistantAgendaErrorCode? = null,
    val calendarError: String? = null,
)

/**
 * Coordinates one event + App reminder pair over the existing C06 backend,
 * Swift todo client and local reminder transport.
 */
internal class AssistantAgendaPlanner(
    private val backend: CalendarProviderBackend,
    private val client: C06CalendarClient,
    private val reminders: TodoReminderTransport,
    private val notificationsUsable: () -> Boolean,
    private val owner: () -> C06CalendarOwnerRef?,
    private val store: AssistantAgendaStore,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val mutex = Mutex()

    suspend fun refresh(zoneId: String = ZoneId.systemDefault().id): AssistantAgendaSnapshot = mutex.withLock {
        val now = clock()
        val persisted = runCatching { store.load() }.getOrElse {
            return@withLock AssistantAgendaSnapshot(issue = AssistantAgendaErrorCode.STORAGE_FAILED)
        }
        val active = persisted.filter { it.endMillis > now || it.step != AppointmentStep.DONE }
        val reconciled = reconcileInterrupted(active)
        val today = readToday(now, zoneId)
        AssistantAgendaSnapshot(
            entries = reconciled,
            todayItems = today.items,
            conflicts = AssistantAgendaRules.overlapping(today.items),
            freeSlotMillis = today.freeSlotMillis,
            issue = null,
            calendarError = today.errorCode,
        )
    }

    suspend fun newAppointment(
        title: String,
        startMillis: Long,
        calendarID: Long?,
        zoneId: String = ZoneId.systemDefault().id,
    ): AssistantAgendaSnapshot = mutex.withLock {
        val cleaned = title.trim()
        if (cleaned.isEmpty() || cleaned.toByteArray(Charsets.UTF_8).size > MAX_TITLE_BYTES) {
            return@withLock failureSnapshot(AssistantAgendaErrorCode.INVALID_SELECTION, zoneId)
        }
        val plan = AssistantAppointment(
            id = UUID.randomUUID().toString(),
            title = cleaned,
            startMillis = startMillis,
            calendarID = calendarID,
        )
        runSchedule(plan, zoneId)
    }

    suspend fun resume(planID: String, zoneId: String = ZoneId.systemDefault().id): AssistantAgendaSnapshot =
        mutex.withLock {
            val saved = store.load().firstOrNull { it.id == planID }
                ?: return@withLock failureSnapshot(AssistantAgendaErrorCode.ID_CONFLICT, zoneId)
            if (saved.needsReview || saved.step == AppointmentStep.WRITING_EVENT ||
                saved.step == AppointmentStep.WRITING_REMINDER
            ) {
                val reconciled = reconcileOne(saved)
                persist(reconciled, replacing = saved)
                if (reconciled.needsReview || reconciled.step == AppointmentStep.WRITING_EVENT ||
                    reconciled.step == AppointmentStep.WRITING_REMINDER
                ) {
                    return@withLock failureSnapshot(AssistantAgendaErrorCode.UNCERTAIN_OUTCOME, zoneId)
                }
                if (reconciled.step == AppointmentStep.DONE) {
                    return@withLock refreshLocked(zoneId)
                }
                return@withLock runSchedule(reconciled, zoneId)
            }
            runSchedule(saved, zoneId)
        }

    suspend fun delay(planID: String, zoneId: String = ZoneId.systemDefault().id): AssistantAgendaSnapshot =
        mutex.withLock {
            val saved = store.load().firstOrNull { it.id == planID }
                ?: return@withLock failureSnapshot(AssistantAgendaErrorCode.ID_CONFLICT, zoneId)
            val delayed = try {
                saved.delayHour(clock())
            } catch (failure: AssistantAgendaException) {
                return@withLock failureSnapshot(failure.code, zoneId)
            }
            runSchedule(delayed, zoneId, replacing = saved)
        }

    /** Called only after the user explicitly confirmed no matching row exists. */
    suspend fun confirmNotCreated(planID: String, zoneId: String = ZoneId.systemDefault().id): AssistantAgendaSnapshot =
        mutex.withLock {
            val saved = store.load().firstOrNull { it.id == planID }
                ?: return@withLock failureSnapshot(AssistantAgendaErrorCode.ID_CONFLICT, zoneId)
            if (!saved.needsReview) {
                return@withLock failureSnapshot(AssistantAgendaErrorCode.ID_CONFLICT, zoneId)
            }
            val stillPresent = when (saved.step) {
                AppointmentStep.WRITING_EVENT -> findMatchingEvents(saved).isNotEmpty()
                AppointmentStep.WRITING_REMINDER -> findMatchingTodos(saved).isNotEmpty()
                else -> false
            }
            if (stillPresent) {
                return@withLock failureSnapshot(AssistantAgendaErrorCode.NEEDS_REVIEW, zoneId)
            }
            persist(saved.resetAfterReview(), replacing = saved)
            refreshLocked(zoneId)
        }

    private suspend fun runSchedule(
        initial: AssistantAppointment,
        zoneId: String,
        replacing: AssistantAppointment? = null,
    ): AssistantAgendaSnapshot {
        val now = clock()
        val saved = store.load().firstOrNull { it.id == initial.id }
        if (saved != (replacing ?: initial) && (saved != null || replacing != null)) {
            return failureSnapshot(AssistantAgendaErrorCode.ID_CONFLICT, zoneId)
        }
        var plan = initial
        try {
            if (plan.dueMillis <= now || plan.title.isBlank() ||
                plan.title.toByteArray(Charsets.UTF_8).size > MAX_TITLE_BYTES
            ) {
                throw AssistantAgendaException(AssistantAgendaErrorCode.INVALID_SELECTION, "invalidSlot")
            }
            if (plan.step == AppointmentStep.EVENT) {
                plan = writeEventStep(plan, zoneId, saved)
            }
            if (plan.step == AppointmentStep.REMINDER) {
                plan = writeReminderStep(plan, zoneId)
            }
            if (plan.step != AppointmentStep.DONE) {
                throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "unexpectedStep")
            }
            val reminderIssue = when (plan.reminderState) {
                "scheduled", "inexact", "none" -> null
                "notificationsBlocked" -> AssistantAgendaErrorCode.NOTIFICATIONS_BLOCKED
                else -> AssistantAgendaErrorCode.REMINDER_FAILED
            }
            return refreshLocked(zoneId).copy(issue = reminderIssue)
        } catch (failure: AssistantAgendaException) {
            return failureSnapshot(failure.code, zoneId)
        } catch (failure: CalendarProviderFailure) {
            return failureSnapshot(failure.toAgendaCode(), zoneId)
        } catch (failure: C06CalendarClientFailure) {
            val code = when (failure.code) {
                "mutationUnknown", "timedOut" -> AssistantAgendaErrorCode.UNCERTAIN_OUTCOME
                "runtimeNotInstalled", "staleEpoch", "runtimeNotReady" ->
                    AssistantAgendaErrorCode.RUNTIME_NOT_READY
                else -> AssistantAgendaErrorCode.PROVIDER_FAILED
            }
            return failureSnapshot(code, zoneId)
        }
    }

    private suspend fun writeEventStep(
        input: AssistantAppointment,
        zoneId: String,
        previousRecord: AssistantAppointment?,
    ): AssistantAppointment {
        val snapshot = backend.snapshot()
        if (!snapshot.providerAvailable) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.PROVIDER_ABSENT)
        }
        if (!snapshot.readGranted) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.PERMISSION_DENIED)
        }
        if (!snapshot.writeGranted) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.WRITE_PERMISSION_DENIED)
        }
        val previous = input.previousStartMillis
        val existingEventID = input.eventID
        if (previous != null) {
            if (existingEventID == null || input.todoID == null) {
                throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "missingPairIdentity")
            }
            val current = readEventOrNull(existingEventID)
                ?: throw AssistantAgendaException(AssistantAgendaErrorCode.EVENT_CHANGED, "eventMissing")
            if (!matchesPairEvent(current, input.title, previous)) {
                throw AssistantAgendaException(AssistantAgendaErrorCode.EVENT_CHANGED, "eventEdited")
            }
        } else {
            val targetID = input.calendarID
                ?: throw AssistantAgendaException(AssistantAgendaErrorCode.CALENDAR_REQUIRED, "calendarRequired")
            val target = snapshot.calendars.firstOrNull { it.id == targetID && it.writable }
                ?: throw AssistantAgendaException(AssistantAgendaErrorCode.CALENDAR_REQUIRED, "calendarNotWritable")
            if (target.id <= 0L) {
                throw AssistantAgendaException(AssistantAgendaErrorCode.CALENDAR_REQUIRED, "calendarMissing")
            }
        }

        val dayRows = readInstances(input.startMillis, input.endMillis)
        val conflict = AssistantAgendaRules.overlaps(
            input.startMillis,
            input.endMillis,
            dayRows,
            excludeEventID = existingEventID?.takeIf { previous != null },
        )
        if (conflict) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.CONFLICT, "slotOccupied")
        }

        val writing = input.begin()
        // A new appointment has no journal row yet. A delay must leave
        // the previous pair untouched until permissions and times pass.
        persist(writing, replacing = previousRecord)
        val receipt = if (previous == null) {
            backend.create(
                CalendarCreateRequest(
                    calendarID = requireNotNull(input.calendarID),
                    title = input.title,
                    startMillis = input.startMillis,
                    endMillis = input.endMillis,
                    allDay = false,
                    timeZone = zoneId,
                    notes = null,
                    location = null,
                    recurrence = null,
                ),
            )
        } else {
            backend.update(
                CalendarUpdateRequest(
                    eventID = requireNotNull(existingEventID),
                    occurrenceStartMillis = previous,
                    span = "thisEvent",
                    patch = CalendarPatch(
                        startMillis = input.startMillis,
                        endMillis = input.endMillis,
                    ),
                ),
            )
        }
        if (!receipt.readbackVerified) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.UNCERTAIN_OUTCOME, "eventUnverified")
        }
        val verified = readEventOrNull(receipt.eventID)
            ?: throw AssistantAgendaException(AssistantAgendaErrorCode.UNCERTAIN_OUTCOME, "eventReadbackMissing")
        if (!matchesPairEvent(verified, input.title, input.startMillis) ||
            !AssistantAgendaRules.sameMinute(verified.endMillis, input.endMillis)
        ) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.UNCERTAIN_OUTCOME, "eventReadbackMismatch")
        }
        val next = writing.verifiedEvent(receipt.eventID, verified.startMillis)
        persist(next, replacing = writing)
        return next
    }

    private suspend fun writeReminderStep(input: AssistantAppointment, zoneId: String): AssistantAppointment {
        val activeOwner = owner()
            ?: throw AssistantAgendaException(AssistantAgendaErrorCode.RUNTIME_NOT_READY, "runtimeNotReady")
        val eventID = input.eventID
            ?: throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "missingEvent")
        val event = readEventOrNull(eventID)
            ?: throw AssistantAgendaException(AssistantAgendaErrorCode.EVENT_CHANGED, "eventMissing")
        if (!matchesPairEvent(event, input.title, input.startMillis)) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.EVENT_CHANGED, "eventMoved")
        }

        val previous = input.previousStartMillis
        val existingTodoID = input.todoID
        val existingTodo = if (previous != null) {
            if (existingTodoID == null) {
                throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "missingTodo")
            }
            val current = try {
                client.todoGet(activeOwner, existingTodoID)
            } catch (failure: C06CalendarClientFailure) {
                if (failure.code == "notFound") {
                    throw AssistantAgendaException(AssistantAgendaErrorCode.TODO_CHANGED, "todoMissing")
                }
                throw failure
            }
            if (current.title != input.title || current.completed ||
                current.dueAtMillis?.let { !AssistantAgendaRules.sameMinute(it, previous - AGENDA_REMINDER_LEAD_MILLIS) } != false
            ) {
                throw AssistantAgendaException(AssistantAgendaErrorCode.TODO_CHANGED, "todoEdited")
            }
            current
        } else {
            // A failed readiness read means no write was dispatched. Only a lost
            // receipt after the journal transition needs reconciliation.
            client.todoList(activeOwner, includeCompleted = false, limit = 1, offset = 0)
            null
        }

        val writing = input.begin()
        persist(writing, replacing = input)
        val result = client.todoSave(
            owner = activeOwner,
            action = if (existingTodo == null) "create" else "update",
            id = existingTodo?.id,
            expectedRevision = existingTodo?.revision,
            title = input.title,
            notes = existingTodo?.notes.orEmpty(),
            dueAtMillis = input.dueMillis,
            allDay = false,
            timeZone = zoneId,
            recurrence = "none",
            recurrenceInterval = 1,
            recurrenceUntilMillis = null,
            reminderMinutesBefore = 0,
        )
        val savedTodo = result.todo
        val savedDue = savedTodo.dueAtMillis
        if (savedDue == null || !AssistantAgendaRules.sameMinute(savedDue, input.dueMillis) ||
            savedTodo.reminderMinutesBefore != 0 || savedTodo.completed || savedTodo.allDay
        ) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.UNCERTAIN_OUTCOME, "todoReadbackMismatch")
        }
        // Verify the real system alarm receipt when notifications are usable.
        // A blocked/failed alarm is reported honestly on the saved todo rather
        // than silently claiming an exact system schedule.
        var reminderState = result.reminderState
        if (notificationsUsable() && result.reminderScheduled) {
            val plans = runCatching { client.reminderPlans(activeOwner) }.getOrDefault(emptyList())
            val armed = plans.firstOrNull { it.todoID.equals(savedTodo.id, ignoreCase = true) }
            if (armed == null || !AssistantAgendaRules.sameMinute(armed.dueAtMillis, input.dueMillis) ||
                !AssistantAgendaRules.sameMinute(armed.reminderAtMillis, input.dueMillis)
            ) {
                reminderState = "armFailed"
            }
        }
        val done = writing.verifiedReminder(savedTodo.id, savedTodo.revision, savedDue, reminderState)
        persist(done, replacing = writing)
        return done
    }

    /** Read-only reconciliation after process death or an uncertain write. */
    private suspend fun reconcileOne(input: AssistantAppointment): AssistantAppointment {
        if (input.needsReview) return input
        return when (input.step) {
            AppointmentStep.WRITING_EVENT -> {
                val eventID = input.eventID
                if (eventID != null) {
                    val current = readEventOrNull(eventID) ?: return input.copy(needsReview = true)
                    when {
                        matchesPairEvent(current, input.title, input.startMillis) &&
                            AssistantAgendaRules.sameMinute(current.endMillis, input.endMillis) ->
                            input.verifiedEvent(eventID, current.startMillis)
                        input.previousStartMillis != null &&
                            matchesPairEvent(current, input.title, input.previousStartMillis) ->
                            input.copy(step = AppointmentStep.EVENT, needsReview = false)
                        else -> input.copy(needsReview = true)
                    }
                } else {
                    val matches = runCatching { findMatchingEvents(input) }.getOrNull()
                        ?: return input.copy(needsReview = true)
                    when (matches.size) {
                        1 -> input.verifiedEvent(matches.single().eventID, matches.single().startMillis)
                        0 -> input.copy(needsReview = true)
                        else -> input.copy(needsReview = true)
                    }
                }
            }
            AppointmentStep.WRITING_REMINDER -> {
                val activeOwner = owner() ?: return input
                val todoID = input.todoID
                if (todoID != null) {
                    val current = try {
                        client.todoGet(activeOwner, todoID)
                    } catch (_: C06CalendarClientFailure) {
                        return input.copy(needsReview = true)
                    }
                    when {
                        current.title == input.title && !current.completed &&
                            current.dueAtMillis?.let { AssistantAgendaRules.sameMinute(it, input.dueMillis) } == true ->
                            input.verifiedReminder(
                                current.id,
                                current.revision,
                                requireNotNull(current.dueAtMillis),
                                "scheduled",
                            )
                        input.previousStartMillis != null && current.title == input.title &&
                            current.dueAtMillis?.let {
                                AssistantAgendaRules.sameMinute(it, input.previousStartMillis - AGENDA_REMINDER_LEAD_MILLIS)
                            } == true ->
                            input.copy(step = AppointmentStep.REMINDER, needsReview = false)
                        else -> input.copy(needsReview = true)
                    }
                } else {
                    val matches = runCatching { findMatchingTodos(input) }.getOrNull()
                        ?: return input
                    if (matches.size == 1) {
                        val match = matches.single()
                        // Ensure the adopted todo really owns an armed plan when
                        // notifications are usable; never create a second todo.
                        if (notificationsUsable() && match.reminderMinutesBefore != null) {
                            val adopted: AssistantAppointment? = runCatching {
                                val plan = client.reminderPlans(activeOwner)
                                    .firstOrNull { it.todoID.equals(match.id, ignoreCase = true) }
                                if (plan != null) {
                                    val armed = reminders.arm(
                                        todoID = plan.todoID,
                                        reminderAtMillis = plan.reminderAtMillis,
                                        dueAtMillis = plan.dueAtMillis,
                                        occurrenceKey = plan.occurrenceKey,
                                        allDay = plan.allDay,
                                        timeZone = plan.timeZone,
                                    )
                                    input.verifiedReminder(
                                        match.id,
                                        match.revision,
                                        requireNotNull(match.dueAtMillis),
                                        armed.state,
                                    )
                                } else {
                                    null
                                }
                            }.getOrNull()
                            if (adopted != null) return adopted
                        }
                        input.verifiedReminder(
                            match.id,
                            match.revision,
                            requireNotNull(match.dueAtMillis),
                            if (notificationsUsable()) "scheduled" else "notificationsBlocked",
                        )
                    } else {
                        input.copy(needsReview = true)
                    }
                }
            }
            else -> input
        }
    }

    private suspend fun reconcileInterrupted(
        entries: List<AssistantAppointment>,
    ): List<AssistantAppointment> {
        val pending = entries.filter {
            (it.step == AppointmentStep.WRITING_EVENT || it.step == AppointmentStep.WRITING_REMINDER) &&
                !it.needsReview
        }
        if (pending.isEmpty()) return entries
        return entries.map { entry ->
            if (pending.none { it.id == entry.id }) {
                entry
            } else {
                val resolved = runCatching { reconcileOne(entry) }.getOrElse { entry.copy(needsReview = true) }
                if (resolved != entry) {
                    runCatching { persist(resolved, replacing = entry) }
                }
                resolved
            }
        }
    }

    private suspend fun findMatchingEvents(plan: AssistantAppointment): List<CalendarEventRow> =
        readInstances(plan.startMillis - 1_000L, plan.endMillis + 1_000L).filter {
            it.title == plan.title && !it.allDay && !it.recurring && !it.detached &&
                it.deleted.not() && it.status != CALENDAR_STATUS_CANCELED &&
                AssistantAgendaRules.sameMinute(it.startMillis, plan.startMillis) &&
                AssistantAgendaRules.sameMinute(it.endMillis, plan.endMillis)
        }

    private suspend fun findMatchingTodos(plan: AssistantAppointment): List<TodoRecordUi> {
        val activeOwner = owner() ?: return emptyList()
        val matches = ArrayList<TodoRecordUi>()
        var offset = 0
        while (offset < MAX_RECONCILE_TODOS) {
            val (rows, total) = client.todoList(activeOwner, includeCompleted = false, limit = 100, offset = offset)
            rows.forEach { row ->
                if (row.title == plan.title && !row.completed && !row.allDay &&
                    row.reminderMinutesBefore == 0 &&
                    row.dueAtMillis?.let { AssistantAgendaRules.sameMinute(it, plan.dueMillis) } == true
                ) {
                    matches.add(row)
                }
            }
            offset += rows.size
            if (rows.isEmpty() || offset >= total) break
        }
        return matches
    }

    private fun matchesPairEvent(row: CalendarEventRow, title: String, startMillis: Long): Boolean =
        row.title == title &&
            !row.allDay &&
            !row.recurring &&
            !row.detached &&
            !row.deleted &&
            row.status != CALENDAR_STATUS_CANCELED &&
            AssistantAgendaRules.sameMinute(row.startMillis, startMillis) &&
            AssistantAgendaRules.sameMinute(row.endMillis, startMillis + AGENDA_HOUR_MILLIS)

    private fun readEventOrNull(eventID: Long): CalendarEventRow? = try {
        backend.event(eventID)
    } catch (failure: CalendarProviderFailure) {
        if (failure.code == CalendarProviderFailureCode.EVENT_NOT_FOUND) null else throw failure
    }

    private suspend fun readInstances(startMillis: Long, endMillis: Long): List<CalendarEventRow> {
        val rows = ArrayList<CalendarEventRow>()
        var offset = 0
        while (offset < MAX_SCAN_EVENTS) {
            val page = backend.instances(
                startMillis = startMillis,
                endMillis = endMillis,
                calendarID = null,
                query = null,
                limit = 200,
                offset = offset,
            )
            rows.addAll(page.rows)
            offset += page.rows.size
            if (!page.hasMore || page.rows.isEmpty()) break
        }
        return rows
    }

    private data class TodayRead(
        val items: List<AgendaItem>,
        val freeSlotMillis: Long?,
        val errorCode: String?,
    )

    private suspend fun readToday(now: Long, zoneId: String): TodayRead {
        val snapshot = try {
            backend.snapshot()
        } catch (failure: CalendarProviderFailure) {
            return TodayRead(emptyList(), null, failure.wireReason())
        }
        if (!snapshot.providerAvailable || !snapshot.readGranted) {
            return TodayRead(emptyList(), null, null)
        }
        return try {
            val (dayStart, dayEnd) = AssistantAgendaRules.dayBounds(now, zoneId)
            val rows = readInstances(dayStart, dayEnd)
            val items = rows
                .filter { AssistantAgendaRules.isBusyEvent(it) && it.endMillis > now }
                .map {
                    AgendaItem(
                        id = CalendarProviderRules.occurrenceToken(it.eventID, it.startMillis),
                        title = it.title,
                        startMillis = it.startMillis,
                        endMillis = it.endMillis,
                    )
                }
                .distinctBy { it.id }
                .sortedBy { it.startMillis }
            val (workStart, workEnd) = AssistantAgendaRules.workingDayBounds(now, zoneId)
            val slot = AssistantAgendaRules.freeHour(
                windowStartMillis = workStart,
                windowEndMillis = workEnd,
                afterMillis = now + AGENDA_REMINDER_LEAD_MILLIS,
                busy = items,
                zoneId = zoneId,
            )
            TodayRead(items, slot, null)
        } catch (failure: CalendarProviderFailure) {
            TodayRead(emptyList(), null, failure.wireReason())
        }
    }

    private suspend fun refreshLocked(zoneId: String): AssistantAgendaSnapshot {
        val now = clock()
        val persisted = store.load()
        val active = persisted.filter { it.endMillis > now || it.step != AppointmentStep.DONE }
        val today = readToday(now, zoneId)
        return AssistantAgendaSnapshot(
            entries = active,
            todayItems = today.items,
            conflicts = AssistantAgendaRules.overlapping(today.items),
            freeSlotMillis = today.freeSlotMillis,
            issue = null,
            calendarError = today.errorCode,
        )
    }

    private suspend fun failureSnapshot(
        code: AssistantAgendaErrorCode,
        zoneId: String,
    ): AssistantAgendaSnapshot = try {
        refreshLocked(zoneId).copy(issue = code)
    } catch (_: Throwable) {
        AssistantAgendaSnapshot(issue = code)
    }

    private fun persist(plan: AssistantAppointment, replacing: AssistantAppointment?) {
        val list = store.load()
        val existing = list.firstOrNull { it.id == plan.id }
        if (existing != replacing) {
            throw AssistantAgendaException(AssistantAgendaErrorCode.ID_CONFLICT, "journalChanged")
        }
        val next = list.filterNot { it.id == plan.id || (it.step == AppointmentStep.DONE && it.endMillis <= clock()) } + plan
        store.saveAll(next)
    }

    private fun CalendarProviderFailure.toAgendaCode(): AssistantAgendaErrorCode = when (code) {
        CalendarProviderFailureCode.PERMISSION_DENIED -> AssistantAgendaErrorCode.PERMISSION_DENIED
        CalendarProviderFailureCode.WRITE_PERMISSION_DENIED -> AssistantAgendaErrorCode.WRITE_PERMISSION_DENIED
        CalendarProviderFailureCode.PROVIDER_ABSENT -> AssistantAgendaErrorCode.PROVIDER_ABSENT
        CalendarProviderFailureCode.CALENDAR_MISSING,
        CalendarProviderFailureCode.CALENDAR_NOT_WRITABLE,
        CalendarProviderFailureCode.NO_WRITABLE_CALENDAR,
        -> AssistantAgendaErrorCode.CALENDAR_REQUIRED
        CalendarProviderFailureCode.READBACK_MISMATCH,
        CalendarProviderFailureCode.MUTATION_UNKNOWN,
        -> AssistantAgendaErrorCode.UNCERTAIN_OUTCOME
        else -> AssistantAgendaErrorCode.PROVIDER_FAILED
    }

    private fun CalendarProviderFailure.wireReason(): String = when (code) {
        CalendarProviderFailureCode.PERMISSION_DENIED -> "permissionDenied"
        CalendarProviderFailureCode.WRITE_PERMISSION_DENIED -> "writePermissionDenied"
        CalendarProviderFailureCode.PROVIDER_ABSENT -> "providerAbsent"
        else -> "providerUnavailable"
    }

    private companion object {
        const val MAX_TITLE_BYTES = 512
        const val MAX_SCAN_EVENTS = 1_000
        const val MAX_RECONCILE_TODOS = 500
    }
}
