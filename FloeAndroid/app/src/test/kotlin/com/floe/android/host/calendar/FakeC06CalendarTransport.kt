// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.calendar

import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/**
 * In-memory `floe.calendar/13` peer for JVM tests. It exercises the real
 * [C06CalendarClient] JSON encoding/decoding, including second-granular
 * ISO-8601 output (matching Swift `C06CalendarDate.iso8601`) and an optional
 * "committed but replied mutationUnknown" fault to prove callers never
 * blindly re-create an uncertain write.
 */
internal class FakeC06CalendarTransport(
    private val reminders: TodoReminderTransport,
    private val nowMillis: () -> Long = System::currentTimeMillis,
) : C06CalendarTransport {
    val records = LinkedHashMap<String, TodoRecordUi>()
    var failSaveAfterCommitWithUnknown: Boolean = false
    var unavailable: Boolean = false
    var saveCalls: Int = 0
        private set

    override fun exchange(request: String): String {
        if (unavailable) throw IllegalStateException("simulated bridge offline")
        val root = JSONObject(request)
        val operation = root.getString("operation")
        return when (operation) {
            "c06.todo.save" -> {
                saveCalls += 1
                val action = root.getString("action")
                val due = root.optString("dueAt").takeIf { it.isNotBlank() }?.let { Instant.parse(it).toEpochMilli() }
                val reminderMinutes = if (root.has("reminderMinutesBefore") && !root.isNull("reminderMinutesBefore")) {
                    root.getInt("reminderMinutesBefore")
                } else {
                    null
                }
                val record = if (action == "create") {
                    TodoRecordUi(
                        id = UUID.randomUUID().toString(),
                        title = root.getString("title"),
                        notes = root.optString("notes", ""),
                        dueAtMillis = due,
                        dueTimeZone = root.optString("timezone", "UTC"),
                        allDay = root.optBoolean("allDay", false),
                        recurrence = root.optString("recurrence", "none"),
                        recurrenceInterval = root.optInt("recurrenceInterval", 1),
                        recurrenceUntilMillis = null,
                        reminderMinutesBefore = reminderMinutes,
                        completed = false,
                        revision = 1,
                    )
                } else {
                    val id = root.getString("id")
                    val existing = records[id]
                        ?: return failure("notFound", "todoNotFound")
                    if (existing.revision != root.getInt("expectedRevision")) {
                        return failure("revisionConflict", "staleRevision")
                    }
                    existing.copy(
                        title = root.getString("title"),
                        notes = root.optString("notes", ""),
                        dueAtMillis = due,
                        dueTimeZone = root.optString("timezone", "UTC"),
                        allDay = root.optBoolean("allDay", false),
                        recurrence = root.optString("recurrence", "none"),
                        recurrenceInterval = root.optInt("recurrenceInterval", 1),
                        reminderMinutesBefore = reminderMinutes,
                        revision = existing.revision + 1,
                    )
                }
                records[record.id] = record
                if (failSaveAfterCommitWithUnknown) {
                    failSaveAfterCommitWithUnknown = false
                    return failure("mutationUnknown", "simulatedTimeoutAfterCommit")
                }
                mutationReply(record)
            }
            "c06.todo.get" -> {
                val record = records[root.getString("id")] ?: return failure("notFound", "todoNotFound")
                JSONObject().put("ok", true).put("todo", todoJson(record)).toString()
            }
            "c06.todo.list" -> {
                val includeCompleted = root.optBoolean("includeCompleted", false)
                val offset = root.optInt("offset", 0)
                val limit = root.optInt("limit", 100)
                val filtered = records.values
                    .filter { includeCompleted || !it.completed }
                    .sortedWith(compareBy({ it.completed }, { it.dueAtMillis ?: Long.MAX_VALUE }))
                val page = filtered.drop(offset).take(limit)
                JSONObject().apply {
                    put("ok", true)
                    put("todos", JSONArray(page.map(::todoJson)))
                    put("total", filtered.size)
                }.toString()
            }
            "c06.todo.complete" -> {
                val id = root.getString("id")
                val existing = records[id] ?: return failure("notFound", "todoNotFound")
                if (existing.revision != root.getInt("expectedRevision")) {
                    return failure("revisionConflict", "staleRevision")
                }
                val updated = existing.copy(
                    completed = root.getBoolean("completed"),
                    revision = existing.revision + 1,
                )
                records[id] = updated
                mutationReply(updated)
            }
            "c06.todo.delete" -> {
                val id = root.getString("id")
                val existing = records[id] ?: return failure("notFound", "todoNotFound")
                if (existing.revision != root.getInt("expectedRevision")) {
                    return failure("revisionConflict", "staleRevision")
                }
                records.remove(id)
                reminders.disarm(id)
                JSONObject().put("ok", true).put("deleted", true).toString()
            }
            "c06.todo.reminderPlans" -> {
                val plans = records.values.mapNotNull { planFor(it) }
                JSONObject().apply {
                    put("ok", true)
                    put("plans", JSONArray(plans.map { planJson(it, records.getValue(it.todoID)) }))
                }.toString()
            }
            else -> failure("unsupportedOperation", operation)
        }
    }

    private fun mutationReply(record: TodoRecordUi): String {
        val plan = planFor(record)
        val arm = if (plan != null) {
            reminders.arm(
                todoID = plan.todoID,
                reminderAtMillis = plan.reminderAtMillis,
                dueAtMillis = plan.dueAtMillis,
                occurrenceKey = plan.occurrenceKey,
                allDay = plan.allDay,
                timeZone = plan.timeZone,
            )
        } else {
            reminders.disarm(record.id)
            TodoReminderArmUi(false, "none", null)
        }
        return JSONObject().apply {
            put("ok", true)
            put("todo", todoJson(record))
            put("plan", plan?.let { planJson(it, record) } ?: JSONObject.NULL)
            put(
                "reminder",
                JSONObject().apply {
                    put("scheduled", arm.scheduled)
                    put("state", arm.state)
                    arm.reason?.let { put("reason", it) }
                },
            )
        }.toString()
    }

    private fun planFor(record: TodoRecordUi): TodoPlanUi? {
        val due = record.dueAtMillis ?: return null
        val minutes = record.reminderMinutesBefore ?: return null
        if (record.completed) return null
        if (due - minutes * 60_000L <= nowMillis()) return null
        return TodoPlanUi(
            todoID = record.id,
            dueAtMillis = due,
            reminderAtMillis = due - minutes * 60_000L,
            occurrenceKey = "occ-${record.id}-${due / 1000}",
            allDay = record.allDay,
            timeZone = record.dueTimeZone,
        )
    }

    private fun todoJson(record: TodoRecordUi): JSONObject = JSONObject().apply {
        put("id", record.id)
        put("title", record.title)
        put("notes", record.notes)
        put("dueAt", record.dueAtMillis?.let { Instant.ofEpochMilli(it).truncatedTo(ChronoUnit.SECONDS).toString() } ?: "")
        put("dueTimeZone", record.dueTimeZone)
        put("allDay", record.allDay)
        put("recurrence", record.recurrence)
        put("recurrenceInterval", record.recurrenceInterval)
        put("recurrenceUntil", "")
        if (record.reminderMinutesBefore != null) {
            put("reminderMinutesBefore", record.reminderMinutesBefore)
        } else {
            put("reminderMinutesBefore", JSONObject.NULL)
        }
        put("completed", record.completed)
        put("revision", record.revision)
        put("remindersSuspended", record.remindersSuspended)
    }

    private fun planJson(plan: TodoPlanUi, record: TodoRecordUi): JSONObject = JSONObject().apply {
        put("todoID", plan.todoID)
        put("dueAt", Instant.ofEpochMilli(plan.dueAtMillis).truncatedTo(ChronoUnit.SECONDS).toString())
        put("reminderAt", Instant.ofEpochMilli(plan.reminderAtMillis).truncatedTo(ChronoUnit.SECONDS).toString())
        put("occurrenceKey", plan.occurrenceKey)
        put("allDay", record.allDay)
        put("timeZone", record.dueTimeZone)
    }

    private fun failure(code: String, reason: String): String = JSONObject().apply {
        put("ok", false)
        put("code", code)
        put("reason", reason)
        put("retryable", false)
    }.toString()
}

internal class RecordingReminderTransport : TodoReminderTransport {
    val armed = LinkedHashMap<String, TodoReminderArmUi>()
    val armCalls = ArrayList<String>()
    val disarmed = ArrayList<String>()
    var notificationsEnabled: Boolean = true
    var exactAllowed: Boolean = true

    override fun arm(
        todoID: String,
        reminderAtMillis: Long,
        dueAtMillis: Long,
        occurrenceKey: String,
        allDay: Boolean,
        timeZone: String,
    ): TodoReminderArmUi {
        armCalls.add(todoID)
        val result = when {
            !notificationsEnabled -> TodoReminderArmUi(false, "notificationsBlocked", "notificationsDisabled")
            !exactAllowed -> TodoReminderArmUi(true, "inexact", "exactAlarmPermissionMissing")
            else -> TodoReminderArmUi(true, "scheduled", null)
        }
        if (result.scheduled) armed[todoID] = result else armed.remove(todoID)
        return result
    }

    override fun disarm(todoID: String) {
        disarmed.add(todoID)
        armed.remove(todoID)
    }
}
