// SPDX-License-Identifier: MPL-2.0
//
// Preparation reads exactly one meeting through the existing MeetingManager
// facade. It never lists the catalog and never accepts a caller-supplied path.
package com.floe.android.host.meetingexchange

import com.floe.android.host.meeting.MeetingDetail
import com.floe.android.host.meeting.MeetingErrorCode
import com.floe.android.host.meeting.MeetingException
import com.floe.android.host.meeting.MeetingIds
import java.time.ZoneId
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal class MeetingExportService(
    private val readMeeting: suspend (String) -> MeetingDetail,
    private val labels: MeetingExportLabels,
    private val zoneId: ZoneId = ZoneId.systemDefault(),
    private val dispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val renderDocument: (MeetingExportSnapshot, MeetingExportFormat) -> MeetingExportDocument =
        { _, _ -> throw MeetingExportSizeException() },
) {
    /**
     * Renders one persisted meeting snapshot. When [expectedNotesRevision] is
     * supplied (for example from the notes editor's clean base revision), the
     * read must still be at that exact notes revision; otherwise preparation
     * fails with [MeetingExportFailureCode.REVISION_CHANGED] before rendering.
     * [requireNotes] refuses a meeting with no saved notes instead of
     * exporting a placeholder.
     */
    suspend fun prepare(
        meetingId: String,
        format: MeetingExportFormat,
        expectedNotesRevision: Long? = null,
        requireNotes: Boolean = false,
    ): MeetingExportPreparationResult {
        val id = try {
            MeetingIds.require(meetingId)
        } catch (_: MeetingException) {
            return MeetingExportPreparationResult.Failed(
                MeetingExportFailure(MeetingExportFailureCode.INVALID_IDENTIFIER),
            )
        }
        return withContext(dispatcher) {
            val detail = try {
                readMeeting(id)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: MeetingException) {
                return@withContext MeetingExportPreparationResult.Failed(readFailure(error))
            } catch (_: Exception) {
                return@withContext MeetingExportPreparationResult.Failed(
                    MeetingExportFailure(MeetingExportFailureCode.READ_FAILED, retryable = true),
                )
            }
            if (detail.id != id) {
                return@withContext MeetingExportPreparationResult.Failed(
                    MeetingExportFailure(MeetingExportFailureCode.IDENTITY_MISMATCH),
                )
            }
            if (expectedNotesRevision != null && detail.notesRevision != expectedNotesRevision) {
                return@withContext MeetingExportPreparationResult.Failed(
                    MeetingExportFailure(MeetingExportFailureCode.REVISION_CHANGED),
                )
            }
            if (requireNotes && detail.notes.isBlank()) {
                return@withContext MeetingExportPreparationResult.Failed(
                    MeetingExportFailure(MeetingExportFailureCode.NO_NOTES),
                )
            }
            try {
                val snapshot = MeetingExportSnapshot.from(
                    detail, notesOnly = requireNotes && format == MeetingExportFormat.DOCX,
                )
                MeetingExportPreparationResult.Ready(
                    if (format.isText) {
                        MeetingExportFormatter.format(
                            snapshot = snapshot,
                            format = format,
                            labels = labels,
                            zoneId = zoneId,
                        )
                    } else {
                        renderDocument(snapshot, format)
                    },
                )
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: MeetingExportSizeException) {
                MeetingExportPreparationResult.Failed(
                    MeetingExportFailure(MeetingExportFailureCode.TOO_LARGE),
                )
            } catch (_: Exception) {
                MeetingExportPreparationResult.Failed(
                    MeetingExportFailure(MeetingExportFailureCode.READ_FAILED, retryable = true),
                )
            }
        }
    }

    /**
     * Re-reads durable storage immediately before a user-selected destination
     * is written. Returns `null` only when the meeting still exists under the
     * same identity and both its meeting and notes revisions match the exact
     * snapshot rendered into [document]. A deleted meeting, an identity
     * mismatch or a concurrent edit returns a typed failure so stale bytes are
     * never written and never reported as a saved receipt.
     */
    suspend fun revalidate(document: MeetingExportDocument): MeetingExportFailure? {
        val id = try {
            MeetingIds.require(document.meetingId)
        } catch (_: MeetingException) {
            return MeetingExportFailure(MeetingExportFailureCode.INVALID_IDENTIFIER)
        }
        return withContext(dispatcher) {
            val detail = try {
                readMeeting(id)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: MeetingException) {
                return@withContext readFailure(error)
            } catch (_: Exception) {
                return@withContext MeetingExportFailure(
                    MeetingExportFailureCode.READ_FAILED,
                    retryable = true,
                )
            }
            when {
                detail.id != id ->
                    MeetingExportFailure(MeetingExportFailureCode.IDENTITY_MISMATCH)
                detail.notesRevision != document.notesRevision ||
                    detail.revision != document.meetingRevision ||
                    (document.hasNotes && detail.notes.isBlank()) ->
                    MeetingExportFailure(MeetingExportFailureCode.REVISION_CHANGED)
                else -> null
            }
        }
    }

    private fun readFailure(error: MeetingException): MeetingExportFailure = when (error.code) {
        MeetingErrorCode.INVALID_IDENTIFIER ->
            MeetingExportFailure(MeetingExportFailureCode.INVALID_IDENTIFIER)
        MeetingErrorCode.NOT_FOUND ->
            MeetingExportFailure(MeetingExportFailureCode.NOT_FOUND)
        MeetingErrorCode.TOO_LARGE ->
            MeetingExportFailure(MeetingExportFailureCode.TOO_LARGE)
        else -> MeetingExportFailure(
            MeetingExportFailureCode.READ_FAILED,
            retryable = error.error.retryable,
        )
    }
}
