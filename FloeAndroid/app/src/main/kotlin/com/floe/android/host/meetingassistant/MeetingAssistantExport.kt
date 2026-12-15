// SPDX-License-Identifier: MPL-2.0
//
// Model-free admission for exporting the current meeting's saved notes to
// Word from inside the meeting assistant.
//
// This is deliberately NOT a [MeetingAssistantAction]: it starts no task,
// needs no configured provider or text model, and never exports an unsaved
// editor draft. The action binds to the exact `notesRevision` of a clean
// notes editor; `MeetingExchange` then re-reads durable storage before any
// destination write to prove the meeting and notes have not changed.
package com.floe.android.host.meetingassistant

internal enum class MeetingAssistantExportBlock {
    NO_MEETING,
    BUSY,
    UNSAVED_NOTES,
    NO_SAVED_NOTES,
}

internal sealed interface MeetingAssistantExportAdmission {
    data class Ready(
        val meetingId: String,
        val expectedNotesRevision: Long,
    ) : MeetingAssistantExportAdmission

    data class Blocked(val reason: MeetingAssistantExportBlock) : MeetingAssistantExportAdmission
}

internal object MeetingAssistantExportPolicy {
    /**
     * Admits one assistant Word export only when the selected meeting's loaded
     * detail matches the selection, the notes editor is clean (not dirty,
     * conflicted or saving), at least one export is not already in flight, and
     * non-blank saved notes actually exist.
     */
    fun admit(
        selectedMeetingId: String?,
        detailMeetingId: String?,
        detailHasSavedNotes: Boolean,
        notesRevision: Long,
        notesDirty: Boolean,
        notesConflict: Boolean,
        notesBusy: Boolean,
        exportBusy: Boolean,
    ): MeetingAssistantExportAdmission {
        val id = selectedMeetingId?.takeIf { it.isNotBlank() }
            ?: return MeetingAssistantExportAdmission.Blocked(
                MeetingAssistantExportBlock.NO_MEETING,
            )
        if (exportBusy || notesBusy) {
            return MeetingAssistantExportAdmission.Blocked(MeetingAssistantExportBlock.BUSY)
        }
        if (notesDirty || notesConflict) {
            return MeetingAssistantExportAdmission.Blocked(
                MeetingAssistantExportBlock.UNSAVED_NOTES,
            )
        }
        if (detailMeetingId != id) {
            // The detail read has not caught up with this selection yet; never
            // pair a meeting id with another meeting's editor revision.
            return MeetingAssistantExportAdmission.Blocked(
                MeetingAssistantExportBlock.NO_MEETING,
            )
        }
        if (!detailHasSavedNotes) {
            return MeetingAssistantExportAdmission.Blocked(
                MeetingAssistantExportBlock.NO_SAVED_NOTES,
            )
        }
        return MeetingAssistantExportAdmission.Ready(
            meetingId = id,
            expectedNotesRevision = notesRevision,
        )
    }

    /**
     * Checks the live page state when the system picker returns for an
     * assistant export. Switching meetings, clearing the selection or editing
     * the notes while the picker was open refuses the commit. Durable storage
     * revisions are verified separately by `MeetingExchange.writeDocument`.
     */
    fun canCommitPickerResult(
        currentMeetingId: String?,
        requestMeetingId: String,
        notesDirty: Boolean,
        notesConflict: Boolean,
        notesBusy: Boolean,
    ): Boolean = currentMeetingId != null &&
        currentMeetingId == requestMeetingId &&
        !notesDirty &&
        !notesConflict &&
        !notesBusy
}
