// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.meetingassistant

import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure admission/commit policy for the assistant's model-free Word export of
 * the current saved notes. No model, provider, runtime, picker or device is
 * involved.
 */
class MeetingAssistantExportTest {
    private val meetingId = UUID.randomUUID().toString()
    private val otherMeetingId = UUID.randomUUID().toString()

    private fun admit(
        selectedMeetingId: String? = meetingId,
        detailMeetingId: String? = meetingId,
        detailHasSavedNotes: Boolean = true,
        notesRevision: Long = 7L,
        notesDirty: Boolean = false,
        notesConflict: Boolean = false,
        notesBusy: Boolean = false,
        exportBusy: Boolean = false,
    ): MeetingAssistantExportAdmission = MeetingAssistantExportPolicy.admit(
        selectedMeetingId = selectedMeetingId,
        detailMeetingId = detailMeetingId,
        detailHasSavedNotes = detailHasSavedNotes,
        notesRevision = notesRevision,
        notesDirty = notesDirty,
        notesConflict = notesConflict,
        notesBusy = notesBusy,
        exportBusy = exportBusy,
    )

    @Test
    fun `clean saved notes are admitted with their exact notes revision and no model input`() {
        val result = admit(notesRevision = 42L)
        assertEquals(
            MeetingAssistantExportAdmission.Ready(
                meetingId = meetingId,
                expectedNotesRevision = 42L,
            ),
            result,
        )
    }

    @Test
    fun `unsaved conflicted or saving notes are never exported as saved notes`() {
        assertEquals(
            MeetingAssistantExportAdmission.Blocked(MeetingAssistantExportBlock.UNSAVED_NOTES),
            admit(notesDirty = true),
        )
        assertEquals(
            MeetingAssistantExportAdmission.Blocked(MeetingAssistantExportBlock.UNSAVED_NOTES),
            admit(notesConflict = true),
        )
        assertEquals(
            MeetingAssistantExportAdmission.Blocked(MeetingAssistantExportBlock.BUSY),
            admit(notesBusy = true),
        )
    }

    @Test
    fun `a meeting without saved notes is refused instead of exporting a placeholder`() {
        assertEquals(
            MeetingAssistantExportAdmission.Blocked(MeetingAssistantExportBlock.NO_SAVED_NOTES),
            admit(detailHasSavedNotes = false),
        )
    }

    @Test
    fun `an in-flight export or missing selection blocks a second launch`() {
        assertEquals(
            MeetingAssistantExportAdmission.Blocked(MeetingAssistantExportBlock.BUSY),
            admit(exportBusy = true),
        )
        assertEquals(
            MeetingAssistantExportAdmission.Blocked(MeetingAssistantExportBlock.NO_MEETING),
            admit(selectedMeetingId = null, detailMeetingId = null),
        )
        assertEquals(
            MeetingAssistantExportAdmission.Blocked(MeetingAssistantExportBlock.NO_MEETING),
            admit(selectedMeetingId = "  ", detailMeetingId = "  "),
        )
    }

    @Test
    fun `a stale detail from another meeting is never paired with the editor revision`() {
        assertEquals(
            MeetingAssistantExportAdmission.Blocked(MeetingAssistantExportBlock.NO_MEETING),
            admit(selectedMeetingId = meetingId, detailMeetingId = otherMeetingId),
        )
        assertEquals(
            MeetingAssistantExportAdmission.Blocked(MeetingAssistantExportBlock.NO_MEETING),
            admit(selectedMeetingId = meetingId, detailMeetingId = null),
        )
    }

    @Test
    fun `picker commit requires the same meeting and a still-clean editor`() {
        assertTrue(
            MeetingAssistantExportPolicy.canCommitPickerResult(
                currentMeetingId = meetingId,
                requestMeetingId = meetingId,
                notesDirty = false,
                notesConflict = false,
                notesBusy = false,
            ),
        )
        assertFalse(
            MeetingAssistantExportPolicy.canCommitPickerResult(
                currentMeetingId = otherMeetingId,
                requestMeetingId = meetingId,
                notesDirty = false,
                notesConflict = false,
                notesBusy = false,
            ),
        )
        assertFalse(
            MeetingAssistantExportPolicy.canCommitPickerResult(
                currentMeetingId = null,
                requestMeetingId = meetingId,
                notesDirty = false,
                notesConflict = false,
                notesBusy = false,
            ),
        )
        assertFalse(
            MeetingAssistantExportPolicy.canCommitPickerResult(
                currentMeetingId = meetingId,
                requestMeetingId = meetingId,
                notesDirty = true,
                notesConflict = false,
                notesBusy = false,
            ),
        )
        assertFalse(
            MeetingAssistantExportPolicy.canCommitPickerResult(
                currentMeetingId = meetingId,
                requestMeetingId = meetingId,
                notesDirty = false,
                notesConflict = true,
                notesBusy = false,
            ),
        )
        assertFalse(
            MeetingAssistantExportPolicy.canCommitPickerResult(
                currentMeetingId = meetingId,
                requestMeetingId = meetingId,
                notesDirty = false,
                notesConflict = false,
                notesBusy = true,
            ),
        )
    }
}
