// SPDX-License-Identifier: MPL-2.0
//
// Durable per-meeting follow-up to-do store.
//
// Never touches `meeting.json`, notes, transcripts or recordings. Stores only
// confirmed to-dos and dismissed proposal ids under the meeting-assistant
// directory. Every write is fsynced and atomically renamed. A successful
// clear keeps a bounded in-process tombstone so a late assistant/permission
// callback can never rebuild a deleted meeting.
//
// Pure JVM (java.io / org.json) so all isolation and dedup rules are tested
// without an Android runtime.

package com.floe.android.host.meetingassistant

import java.io.File
import java.io.FileOutputStream
import java.nio.channels.FileChannel
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

internal data class MeetingTodoBinding(
    val todos: List<MeetingTodoItem> = emptyList(),
    val dismissedProposalIds: Set<String> = emptySet(),
    val unreadable: Boolean = false,
)

internal class MeetingTodoStore private constructor(
    private val root: File,
    private val clock: () -> Long,
) {
    private data class MeetingDoc(
        val todos: MutableList<MeetingTodoItem> = ArrayList(),
        val dismissedProposalIds: LinkedHashSet<String> = LinkedHashSet(),
    )

    private val lock = Any()
    private val docs = LinkedHashMap<String, MeetingDoc>()
    private val clearedMeetingIds = LinkedHashSet<String>()
    private var loaded = false
    private var fileUnreadable = false

    fun load(meetingId: String): MeetingTodoBinding {
        if (!isIdentifier(meetingId)) return MeetingTodoBinding()
        return synchronized(lock) {
            ensureLoadedLocked()
            val doc = docs[meetingId]
            MeetingTodoBinding(
                todos = doc?.todos?.toList().orEmpty(),
                dismissedProposalIds = doc?.dismissedProposalIds?.toSet().orEmpty(),
                unreadable = fileUnreadable,
            )
        }
    }

    /**
     * Explicit user confirmation of one assistant proposal.
     *
     * Idempotent by normalized text: confirming the same proposal twice (or a
     * second assistant turn proposing the same action) attaches to the single
     * existing row and never overwrites a user-modified row.
     */
    fun saveProposal(meetingId: String, proposal: MeetingTodoProposal, now: Long): MeetingTodoItem? {
        if (!isIdentifier(meetingId) || proposal.meetingId != meetingId) return null
        val text = MeetingTodoRules.boundedText(proposal.text) ?: return null
        val normalized = MeetingTodoRules.normalized(text)
        if (normalized.isEmpty()) return null
        return synchronized(lock) {
            ensureLoadedLocked()
            if (meetingId in clearedMeetingIds) return@synchronized null
            val doc = docs.getOrPut(meetingId) { MeetingDoc() }
            doc.dismissedProposalIds.add(proposal.id)
            trimDismissedLocked(doc)
            val existingIndex = doc.todos.indexOfFirst { it.normalizedText == normalized }
            if (existingIndex >= 0) {
                val existing = doc.todos[existingIndex]
                val updated = existing.applyProposal(text, proposal.source, now)
                if (updated != existing) {
                    doc.todos[existingIndex] = updated
                    if (!persistLocked()) {
                        doc.todos[existingIndex] = existing
                        return@synchronized null
                    }
                } else if (!persistLocked()) {
                    return@synchronized null
                }
                updated
            } else {
                if (doc.todos.size >= MeetingTodoRules.MAX_TODOS_PER_MEETING) return@synchronized null
                val created = MeetingTodoItem(
                    id = UUID.randomUUID().toString(),
                    meetingId = meetingId,
                    text = text,
                    normalizedText = normalized,
                    status = MeetingTodoStatus.OPEN,
                    origin = MeetingTodoOrigin.AI_PROPOSED,
                    userModified = false,
                    source = proposal.source,
                    createdAtMillis = now,
                    updatedAtMillis = now,
                )
                doc.todos.add(created)
                if (persistLocked()) created else {
                    doc.todos.removeAll { it.id == created.id }
                    null
                }
            }
        }
    }

    fun dismissProposal(meetingId: String, proposalId: String): Boolean {
        if (!isIdentifier(meetingId) || proposalId.isBlank()) return false
        return synchronized(lock) {
            ensureLoadedLocked()
            if (meetingId in clearedMeetingIds) return@synchronized false
            val doc = docs.getOrPut(meetingId) { MeetingDoc() }
            if (!doc.dismissedProposalIds.add(proposalId)) return@synchronized true
            trimDismissedLocked(doc)
            persistLocked()
        }
    }

    /** Manual user entry; dedups by normalized text and attaches the anchor. */
    fun addUserTodo(meetingId: String, text: String, source: MeetingTodoSource, now: Long): MeetingTodoItem? {
        if (!isIdentifier(meetingId)) return null
        val cleaned = MeetingTodoRules.boundedText(text) ?: return null
        val normalized = MeetingTodoRules.normalized(cleaned)
        return synchronized(lock) {
            ensureLoadedLocked()
            if (meetingId in clearedMeetingIds) return@synchronized null
            val doc = docs.getOrPut(meetingId) { MeetingDoc() }
            val existingIndex = doc.todos.indexOfFirst { it.normalizedText == normalized }
            if (existingIndex >= 0) {
                val existing = doc.todos[existingIndex]
                val updated = existing.applyUserReadd(source, now)
                doc.todos[existingIndex] = updated
                if (persistLocked()) updated else {
                    doc.todos[existingIndex] = existing
                    null
                }
            } else {
                if (doc.todos.size >= MeetingTodoRules.MAX_TODOS_PER_MEETING) return@synchronized null
                val created = MeetingTodoItem(
                    id = UUID.randomUUID().toString(),
                    meetingId = meetingId,
                    text = cleaned,
                    normalizedText = normalized,
                    status = MeetingTodoStatus.OPEN,
                    origin = MeetingTodoOrigin.USER,
                    userModified = true,
                    source = source,
                    createdAtMillis = now,
                    updatedAtMillis = now,
                )
                doc.todos.add(created)
                if (persistLocked()) created else {
                    doc.todos.removeAll { it.id == created.id }
                    null
                }
            }
        }
    }

    /**
     * Compare-and-swap update keyed by the exact [expectedUpdatedAtMillis]
     * read by the caller. A stale row never silently overwrites a newer edit.
     */
    fun updateTodo(
        meetingId: String,
        todoId: String,
        expectedUpdatedAtMillis: Long,
        transform: (MeetingTodoItem) -> MeetingTodoItem,
    ): MeetingTodoItem? {
        if (!isIdentifier(meetingId) || !isIdentifier(todoId)) return null
        return synchronized(lock) {
            ensureLoadedLocked()
            if (meetingId in clearedMeetingIds) return@synchronized null
            val doc = docs[meetingId] ?: return@synchronized null
            val index = doc.todos.indexOfFirst { it.id == todoId && it.meetingId == meetingId }
            if (index < 0) return@synchronized null
            val existing = doc.todos[index]
            if (existing.updatedAtMillis != expectedUpdatedAtMillis) return@synchronized null
            val updated = transform(existing).copy(id = existing.id, meetingId = meetingId)
            doc.todos[index] = updated
            if (persistLocked()) updated else {
                doc.todos[index] = existing
                null
            }
        }
    }

    fun clearMeeting(meetingId: String): Boolean {
        if (!isIdentifier(meetingId)) return false
        return synchronized(lock) {
            ensureLoadedLocked()
            if (!docs.containsKey(meetingId)) {
                rememberClearedLocked(meetingId)
                return@synchronized true
            }
            val snapshot = docs[meetingId]?.let {
                MeetingDoc(ArrayList(it.todos), LinkedHashSet(it.dismissedProposalIds))
            }
            docs.remove(meetingId)
            if (persistLocked()) {
                rememberClearedLocked(meetingId)
                true
            } else {
                if (snapshot != null) docs[meetingId] = snapshot
                false
            }
        }
    }

    private fun rememberClearedLocked(meetingId: String) {
        clearedMeetingIds.add(meetingId)
        while (clearedMeetingIds.size > MAX_CLEARED_MEETINGS) {
            clearedMeetingIds.remove(clearedMeetingIds.first())
        }
    }

    private fun trimDismissedLocked(doc: MeetingDoc) {
        while (doc.dismissedProposalIds.size > MAX_DISMISSED_PROPOSALS) {
            doc.dismissedProposalIds.remove(doc.dismissedProposalIds.first())
        }
    }

    private fun ensureLoadedLocked() {
        if (loaded) return
        loaded = true
        val file = File(root, FILE_NAME)
        if (!file.exists()) return
        val parsed = runCatching {
            if (file.length() > MAX_FILE_BYTES) throw IllegalStateException("todosTooLarge")
            decode(file.readText(Charsets.UTF_8))
        }.getOrElse {
            fileUnreadable = true
            runCatching {
                Files.move(
                    file.toPath(),
                    File(root, "$FILE_NAME.corrupt-${clock()}").toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                )
            }
            return
        }
        docs.clear()
        docs.putAll(parsed)
    }

    private fun persistLocked(): Boolean {
        docs.entries.removeAll { (_, doc) -> doc.todos.isEmpty() && doc.dismissedProposalIds.isEmpty() }
        val encoded = encodeLocked().toByteArray(Charsets.UTF_8)
        if (encoded.size > MAX_FILE_BYTES) return false
        if (!root.exists() && !root.mkdirs()) return false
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
            return false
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
            return false
        }
        runCatching {
            FileChannel.open(root.toPath(), StandardOpenOption.READ).use { it.force(true) }
        }
        fileUnreadable = false
        return true
    }

    private fun encodeLocked(): String {
        val meetings = JSONArray()
        docs.forEach { (meetingId, doc) ->
            val todos = JSONArray()
            doc.todos.forEach { item ->
                todos.put(
                    JSONObject().apply {
                        put("id", item.id)
                        put("text", item.text)
                        put("status", item.status.name)
                        put("origin", item.origin.name)
                        put("userModified", item.userModified)
                        item.source.materialId?.let { put("materialId", it) }
                        item.source.startMillis?.let { put("sourceStartMillis", it) }
                        item.source.endMillis?.let { put("sourceEndMillis", it) }
                        item.source.entryId?.let { put("entryId", it) }
                        item.source.referenceLabel?.let { put("referenceLabel", it) }
                        item.c06TodoId?.let { put("c06TodoId", it) }
                        item.c06TodoRevision?.let { put("c06TodoRevision", it) }
                        item.reminderPhase?.let { put("reminderPhase", it.name) }
                        item.reminderNotes?.let { put("reminderNotes", it) }
                        item.reminderTitle?.let { put("reminderTitle", it) }
                        item.reminderDueMillis?.let { put("reminderDueMillis", it) }
                        item.reminderMinutesBefore?.let { put("reminderMinutesBefore", it) }
                        item.reminderState?.let { put("reminderState", it) }
                        put("createdAtMillis", item.createdAtMillis)
                        put("updatedAtMillis", item.updatedAtMillis)
                    },
                )
            }
            meetings.put(
                JSONObject().apply {
                    put("meetingId", meetingId)
                    put("todos", todos)
                    put("dismissed", JSONArray(doc.dismissedProposalIds.toList()))
                },
            )
        }
        return JSONObject().put("version", 1).put("meetings", meetings).toString()
    }

    private fun decode(text: String): Map<String, MeetingDoc> {
        val rootObject = JSONObject(text)
        if (rootObject.optInt("version", -1) != 1) throw IllegalArgumentException("version")
        val meetings = rootObject.optJSONArray("meetings") ?: return emptyMap()
        val decoded = LinkedHashMap<String, MeetingDoc>()
        for (index in 0 until meetings.length()) {
            val obj = meetings.optJSONObject(index) ?: continue
            val meetingId = obj.optString("meetingId").takeIf(::isIdentifier) ?: continue
            val dismissed = LinkedHashSet<String>()
            obj.optJSONArray("dismissed")?.let { array ->
                for (i in 0 until array.length()) {
                    array.optString(i).takeIf { it.isNotBlank() && it.length <= 256 }?.let(dismissed::add)
                }
            }
            val todos = ArrayList<MeetingTodoItem>()
            obj.optJSONArray("todos")?.let { array ->
                for (i in 0 until array.length()) {
                    decodeTodo(array.optJSONObject(i) ?: continue, meetingId)?.let(todos::add)
                }
            }
            decoded[meetingId] = MeetingDoc(todos, dismissed)
        }
        return decoded
    }

    private fun decodeTodo(obj: JSONObject, meetingId: String): MeetingTodoItem? {
        val id = obj.optString("id").takeIf(::isIdentifier) ?: return null
        val text = MeetingTodoRules.boundedText(obj.optString("text")) ?: return null
        val status = runCatching { MeetingTodoStatus.valueOf(obj.optString("status")) }.getOrNull() ?: return null
        val origin = runCatching { MeetingTodoOrigin.valueOf(obj.optString("origin")) }.getOrNull() ?: return null
        var phase = obj.optString("reminderPhase")
            .takeIf { it.isNotBlank() }
            ?.let { runCatching { MeetingReminderPhase.valueOf(it) }.getOrNull() }
        // A process exit while PREPARING means the bridge outcome was never
        // recorded. Surface UNCONFIRMED so the user checks before any retry.
        if (phase == MeetingReminderPhase.PREPARING) phase = MeetingReminderPhase.UNCONFIRMED
        val c06TodoId = obj.optString("c06TodoId").takeIf(::isIdentifier)
        val materialId = obj.optString("materialId").takeIf(::isIdentifier)
        return MeetingTodoItem(
            id = id,
            meetingId = meetingId,
            text = text,
            normalizedText = MeetingTodoRules.normalized(text),
            status = status,
            origin = origin,
            userModified = obj.optBoolean("userModified", false),
            source = MeetingTodoSource(
                materialId = materialId,
                startMillis = if (obj.has("sourceStartMillis") && !obj.isNull("sourceStartMillis")) {
                    obj.optLong("sourceStartMillis")
                } else {
                    null
                },
                endMillis = if (obj.has("sourceEndMillis") && !obj.isNull("sourceEndMillis")) {
                    obj.optLong("sourceEndMillis")
                } else {
                    null
                },
                entryId = obj.optString("entryId").takeIf { it.isNotBlank() },
                referenceLabel = obj.optString("referenceLabel").takeIf { it.isNotBlank() },
            ),
            c06TodoId = c06TodoId,
            c06TodoRevision = if (c06TodoId != null && obj.has("c06TodoRevision")) obj.optInt("c06TodoRevision") else null,
            reminderPhase = if (c06TodoId != null || phase == MeetingReminderPhase.UNCONFIRMED || phase == MeetingReminderPhase.FAILED) {
                phase ?: if (c06TodoId != null) MeetingReminderPhase.SAVED else null
            } else {
                null
            },
            reminderNotes = if (obj.has("reminderNotes")) obj.optString("reminderNotes") else null,
            reminderTitle = obj.optString("reminderTitle").takeIf { it.isNotBlank() },
            reminderDueMillis = if (obj.has("reminderDueMillis") && !obj.isNull("reminderDueMillis")) {
                obj.optLong("reminderDueMillis")
            } else {
                null
            },
            reminderMinutesBefore = if (obj.has("reminderMinutesBefore") && !obj.isNull("reminderMinutesBefore")) {
                obj.optInt("reminderMinutesBefore")
            } else {
                null
            },
            reminderState = obj.optString("reminderState").takeIf { it.isNotBlank() },
            createdAtMillis = obj.optLong("createdAtMillis", 0L),
            updatedAtMillis = obj.optLong("updatedAtMillis", 0L),
        )
    }

    companion object {
        private const val FILE_NAME = "meeting-todos.json"
        private const val MAX_FILE_BYTES = 4 * 1024 * 1024
        private const val MAX_DISMISSED_PROPOSALS = 512
        private const val MAX_CLEARED_MEETINGS = 512
        private val instances = HashMap<String, MeetingTodoStore>()

        fun instance(root: File): MeetingTodoStore = synchronized(instances) {
            instances.getOrPut(root.absolutePath) { MeetingTodoStore(root, System::currentTimeMillis) }
        }

        internal fun forTest(root: File, clock: () -> Long = System::currentTimeMillis): MeetingTodoStore =
            MeetingTodoStore(root, clock)
    }
}
