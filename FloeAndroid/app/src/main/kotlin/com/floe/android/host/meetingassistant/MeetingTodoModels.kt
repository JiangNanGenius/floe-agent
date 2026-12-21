// SPDX-License-Identifier: MPL-2.0
//
// Per-meeting follow-up to-dos for Android Space.
//
// Counterpart of iPadOS 437 FloeMeetings.TodoItem + MeetingTodoSection:
// * AI-extracted candidates stay proposals until the user explicitly saves
//   each one. Dismissed proposal ids are durable so they do not reappear.
// * Identity dedups on normalized text. Once the user edits text or status
//   (`userModified`), later assistant proposals never overwrite user edits.
// * Dismissing is a durable status, not a destructive delete.
// * A reminder is a real App-local C06 todo + AlarmManager receipt. Its
//   PREPARING -> UNCONFIRMED journal prevents blind duplicate creation.
//
// Pure Kotlin (no Android framework imports) for direct JVM verification.

package com.floe.android.host.meetingassistant

internal enum class MeetingTodoStatus { OPEN, DONE, DISMISSED }

internal enum class MeetingTodoOrigin { USER, AI_PROPOSED }

internal enum class MeetingReminderPhase { PREPARING, UNCONFIRMED, SAVED, FAILED }

/** Recording/notes anchor traced back to the exact meeting material. */
internal data class MeetingTodoSource(
    val materialId: String? = null,
    val startMillis: Long? = null,
    val endMillis: Long? = null,
    val entryId: String? = null,
    val referenceLabel: String? = null,
) {
    val hasPlaybackAnchor: Boolean
        get() = materialId != null && startMillis != null

    companion object {
        val NONE = MeetingTodoSource()
    }
}

internal data class MeetingTodoItem(
    val id: String,
    val meetingId: String,
    val text: String,
    val normalizedText: String,
    val status: MeetingTodoStatus,
    val origin: MeetingTodoOrigin,
    val userModified: Boolean,
    val source: MeetingTodoSource,
    val c06TodoId: String? = null,
    val c06TodoRevision: Int? = null,
    val reminderPhase: MeetingReminderPhase? = null,
    val reminderDueMillis: Long? = null,
    val reminderMinutesBefore: Int? = null,
    val reminderState: String? = null,
    val createdAtMillis: Long,
    val updatedAtMillis: Long,
    val reminderTitle: String? = null,
    val reminderNotes: String? = null,
) {
    val reminderSaved: Boolean
        get() = reminderPhase == MeetingReminderPhase.SAVED && c06TodoId != null

    /** 437 `applyUserEdit`: protects text and status from later AI proposals. */
    fun applyUserEdit(
        newText: String? = null,
        newStatus: MeetingTodoStatus? = null,
        atMillis: Long,
    ): MeetingTodoItem {
        val trimmed = newText?.trim()
        return copy(
            text = trimmed ?: text,
            normalizedText = trimmed?.let(MeetingTodoRules::normalized) ?: normalizedText,
            status = newStatus ?: status,
            userModified = true,
            updatedAtMillis = atMillis,
        )
    }

    /** 437 `applyProposal`: only unmodified rows refresh text/source. */
    fun applyProposal(proposedText: String, newSource: MeetingTodoSource, atMillis: Long): MeetingTodoItem {
        if (userModified) return this
        return copy(text = proposedText, source = newSource, updatedAtMillis = atMillis)
    }

    /** 437 `applyUserReadd`: attaches a missing anchor and reopens dismissed. */
    fun applyUserReadd(newSource: MeetingTodoSource, atMillis: Long): MeetingTodoItem = copy(
        source = if (newSource.hasPlaybackAnchor || newSource.referenceLabel != null) newSource else source,
        status = if (status == MeetingTodoStatus.DISMISSED) MeetingTodoStatus.OPEN else status,
        userModified = true,
        updatedAtMillis = atMillis,
    )
}

/** One unconfirmed assistant-extracted candidate awaiting user review. */
internal data class MeetingTodoProposal(
    val id: String,
    val meetingId: String,
    val entryId: String,
    val text: String,
    val normalizedText: String,
    val source: MeetingTodoSource,
    val createdAtMillis: Long,
)

internal enum class MeetingTodoError {
    RUNTIME_NOT_READY,
    INVALID_TEXT,
    NOT_FOUND,
    CONFLICT,
    STORE_FAILED,
    UNCONFIRMED_EXISTS,
    NOTIFICATIONS_BLOCKED,
    REMINDER_FAILED,
    REVISION_CONFLICT,
}

internal enum class MeetingTodoNotice {
    TODO_SAVED,
    PROPOSAL_SAVED,
    REMINDER_SAVED,
    REMINDER_INEXACT,
}

internal data class MeetingTodoState(
    val meetingId: String? = null,
    val todos: List<MeetingTodoItem> = emptyList(),
    val proposals: List<MeetingTodoProposal> = emptyList(),
    val busyTodoIds: Set<String> = emptySet(),
    val busyProposalIds: Set<String> = emptySet(),
    val error: MeetingTodoError? = null,
    val notice: MeetingTodoNotice? = null,
    val unreadable: Boolean = false,
) {
    fun count(status: MeetingTodoStatus): Int = todos.count { it.status == status }

    fun visible(status: MeetingTodoStatus): List<MeetingTodoItem> =
        todos.filter { it.status == status }.sortedWith(
            compareBy<MeetingTodoItem> { it.reminderDueMillis ?: Long.MAX_VALUE }
                .thenBy { it.createdAtMillis }
                .thenBy { it.id },
        )
}

internal object MeetingTodoRules {
    const val MAX_TEXT_BYTES = 1_000
    const val MAX_TODOS_PER_MEETING = 500

    /**
     * Exact port of 437 `TodoItem.normalized`: lowercases and collapses
     * whitespace, omitting the separator only between two CJK ideographs so
     * “re sign” and “resign” stay distinct while “待 办” and “待办” match.
     */
    fun normalized(text: String): String {
        val words = text.lowercase().split(Regex("\\s+")).filter { it.isNotEmpty() }
        val key = StringBuilder()
        for (word in words) {
            val lastCodePoint = if (key.isEmpty()) null else key.codePointBefore(key.length)
            val firstCodePoint = word.codePointAt(0)
            if (lastCodePoint != null && !(isIdeographic(lastCodePoint) && isIdeographic(firstCodePoint))) {
                key.append(' ')
            }
            key.append(word)
        }
        return key.toString()
    }

    private fun isIdeographic(codePoint: Int): Boolean = when (Character.UnicodeBlock.of(codePoint)) {
        Character.UnicodeBlock.CJK_UNIFIED_IDEOGRAPHS,
        Character.UnicodeBlock.CJK_UNIFIED_IDEOGRAPHS_EXTENSION_A,
        Character.UnicodeBlock.CJK_UNIFIED_IDEOGRAPHS_EXTENSION_B,
        Character.UnicodeBlock.CJK_COMPATIBILITY_IDEOGRAPHS,
        -> true
        else -> false
    }

    fun boundedText(raw: String): String? {
        val cleaned = raw
            .map { if (it.isISOControl() && it != '\n') ' ' else it }
            .joinToString("")
            .trim()
        if (cleaned.isEmpty() || cleaned.toByteArray(Charsets.UTF_8).size > MAX_TEXT_BYTES) return null
        return cleaned
    }

    fun sourceLabel(source: MeetingTodoSource): String? {
        source.startMillis?.let { return formatOffset(it) }
        return source.referenceLabel?.takeIf { it.isNotBlank() }
    }

    fun formatOffset(millis: Long): String {
        val totalSeconds = millis.coerceAtLeast(0L) / 1_000L
        val seconds = totalSeconds % 60
        val minutes = (totalSeconds / 60) % 60
        val hours = totalSeconds / 3_600
        return if (hours > 0) {
            "%d:%02d:%02d".format(hours, minutes, seconds)
        } else {
            "%d:%02d".format(minutes, seconds)
        }
    }
}
