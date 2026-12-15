// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.meetingexchange

import com.floe.android.host.meeting.MeetingDetail
import com.floe.android.host.meeting.MeetingError
import com.floe.android.host.meeting.MeetingErrorCode
import com.floe.android.host.meeting.MeetingException
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicReference
import java.util.zip.ZipInputStream
import javax.xml.parsers.DocumentBuilderFactory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * Saved-notes Word export contract shared by the meeting assistant action:
 *
 *  1. prepare a DOCX snapshot pinned to the clean editor's `notesRevision`;
 *  2. accept only a picker result for the same meeting with a live grant;
 *  3. re-read durable storage immediately before saving (`revalidate`);
 *  4. stream + read back exact bytes and re-open the result as a Word file.
 */
class MeetingSavedNotesExportTest {
    private fun service(
        read: suspend (String) -> MeetingDetail,
    ): MeetingExportService = MeetingExportService(
        readMeeting = read,
        labels = MeetingExportTestFixtures.LABELS,
        zoneId = MeetingExportTestFixtures.UTC,
        renderDocument = { snapshot, format ->
            MeetingDocumentExport.render(
                snapshot,
                format,
                MeetingExportTestFixtures.LABELS,
                MeetingExportTestFixtures.UTC,
            )
        },
    )

    @Test
    fun `saved notes export prepares a pinned docx and reopens after a verified save`() = runBlocking {
        val saved = MeetingExportTestFixtures.detail(
            title = "Sprint review",
            segments = listOf(MeetingExportTestFixtures.segment(text = "Private transcript")),
            notes = "Decision: ship Friday\nOwner: Alex & Sam",
            notesRevision = 9L,
            revision = 12L,
        )
        val exporter = service { saved }
        val prepared = exporter.prepare(
            meetingId = saved.id,
            format = MeetingExportFormat.DOCX,
            expectedNotesRevision = 9L,
            requireNotes = true,
        )
        assertTrue(prepared is MeetingExportPreparationResult.Ready)
        val document = (prepared as MeetingExportPreparationResult.Ready).document
        assertEquals(MeetingExportFormat.DOCX, document.format)
        assertEquals(9L, document.notesRevision)
        assertEquals(12L, document.meetingRevision)
        assertTrue(document.suggestedFileName.endsWith(".docx"))
        assertTrue(document.hasNotes)

        val accepted = MeetingDocumentExchange.accept(
            request = MeetingDocumentExchange.request(document),
            resultOk = true,
            uri = "content://test.provider/document/word-1",
            hasWriteGrant = true,
            selectedMeetingId = saved.id,
        )
        assertTrue(accepted is MeetingDocumentDestinationResult.Ready)
        val target = (accepted as MeetingDocumentDestinationResult.Ready).target

        // Immediately before saving, the persisted meeting is unchanged.
        assertNull(exporter.revalidate(target.document))

        val destination = ByteArrayOutputStream()
        val root = Files.createTempDirectory("meeting-saved-notes-docx").toFile()
        try {
            val writer = MeetingDocumentWriter(MeetingExportStager(root))
            val written = writer.write(
                target = target,
                selectedMeetingId = saved.id,
                openOutput = { destination },
                openReadback = { ByteArrayInputStream(destination.toByteArray()) },
            )
            assertTrue(written is MeetingDocumentWriteResult.Written)
            val receipt = written as MeetingDocumentWriteResult.Written
            val expectedSha = MessageDigest.getInstance("SHA-256")
                .digest(document.payloadBytes())
                .joinToString("") { "%02x".format(it.toInt() and 0xff) }
            assertEquals(expectedSha, receipt.sha256)
            assertEquals(document.byteCount, receipt.bytes)

            // Re-open the saved bytes exactly as a word processor does.
            val parts = LinkedHashMap<String, ByteArray>()
            ZipInputStream(ByteArrayInputStream(destination.toByteArray())).use { zip ->
                while (true) {
                    val entry = zip.nextEntry ?: break
                    parts[entry.name] = zip.readBytes()
                    zip.closeEntry()
                }
            }
            assertTrue(parts.containsKey(MeetingDocumentOffice.CONTENT_TYPES))
            assertTrue(parts.containsKey(MeetingDocumentOffice.DOCUMENT))
            val factory = DocumentBuilderFactory.newInstance()
            factory.isNamespaceAware = false
            parts.values.forEach { xml ->
                val parsed = factory.newDocumentBuilder().parse(ByteArrayInputStream(xml))
                assertTrue(parsed.documentElement != null)
            }
            val documentXml = String(
                parts.getValue(MeetingDocumentOffice.DOCUMENT),
                Charsets.UTF_8,
            )
            assertTrue(documentXml.contains("Sprint review"))
            assertTrue(!document.hasTranscript)
            assertTrue(!documentXml.contains("Private transcript"))
            assertTrue(documentXml.contains("Decision: ship Friday"))
            assertTrue(documentXml.contains("Owner: Alex &amp; Sam"))
            assertTrue(root.listFiles().isNullOrEmpty())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun `a stale editor notes revision fails before a snapshot is rendered`() = runBlocking {
        val current = MeetingExportTestFixtures.detail(
            notes = "Newer saved notes",
            notesRevision = 5L,
            revision = 8L,
        )
        var rendered = false
        val exporter = MeetingExportService(
            readMeeting = { current },
            labels = MeetingExportTestFixtures.LABELS,
            zoneId = MeetingExportTestFixtures.UTC,
            renderDocument = { _, _ ->
                rendered = true
                throw AssertionError("must not render a stale revision")
            },
        )
        val result = exporter.prepare(
            meetingId = current.id,
            format = MeetingExportFormat.DOCX,
            expectedNotesRevision = 4L,
            requireNotes = true,
        )
        assertEquals(
            MeetingExportFailureCode.REVISION_CHANGED,
            (result as MeetingExportPreparationResult.Failed).failure.code,
        )
        assertFalse(rendered)
    }

    @Test
    fun `blank saved notes are refused when notes are required`() = runBlocking {
        val empty = MeetingExportTestFixtures.detail(notes = "   ", notesRevision = 2L)
        val result = service { empty }.prepare(
            meetingId = empty.id,
            format = MeetingExportFormat.DOCX,
            expectedNotesRevision = 2L,
            requireNotes = true,
        )
        assertEquals(
            MeetingExportFailureCode.NO_NOTES,
            (result as MeetingExportPreparationResult.Failed).failure.code,
        )
    }

    @Test
    fun `manual export without requireNotes still allows an empty-notes meeting`() = runBlocking {
        val empty = MeetingExportTestFixtures.detail(notes = "", notesRevision = 2L)
        val result = service { empty }.prepare(
            meetingId = empty.id,
            format = MeetingExportFormat.DOCX,
        )
        assertTrue(result is MeetingExportPreparationResult.Ready)
        assertFalse((result as MeetingExportPreparationResult.Ready).document.hasNotes)
    }

    @Test
    fun `editing notes while the picker is open refuses the save before opening the destination`() =
        runBlocking {
            val original = MeetingExportTestFixtures.detail(
                notes = "Original saved notes",
                notesRevision = 3L,
                revision = 4L,
            )
            val edited = original.copy(
                notes = "Changed in another editor",
                notesRevision = 4L,
                revision = 5L,
            )
            val stored = AtomicReference(original)
            val exporter = service { stored.get() }
            val document = (exporter.prepare(
                meetingId = original.id,
                format = MeetingExportFormat.DOCX,
                expectedNotesRevision = 3L,
                requireNotes = true,
            ) as MeetingExportPreparationResult.Ready).document

            // Another editor commits while the system picker is open.
            stored.set(edited)
            assertEquals(
                MeetingExportFailureCode.REVISION_CHANGED,
                exporter.revalidate(document)?.code,
            )

            val root = Files.createTempDirectory("meeting-stale-notes").toFile()
            try {
                val writer = MeetingDocumentWriter(MeetingExportStager(root))
                // MeetingExchange.writeDocument stops at revalidate and never
                // calls the writer; verify the writer itself would also refuse
                // a switched selection without opening any stream.
                val result = writer.write(
                    target = MeetingExportTestFixtures.target(document),
                    selectedMeetingId = MeetingExportTestFixtures.OTHER_MEETING_ID,
                    openOutput = { fail("destination opened"); ByteArrayOutputStream() },
                    openReadback = { fail("destination read"); null },
                )
                assertEquals(
                    MeetingExportFailureCode.MEETING_CHANGED,
                    (result as MeetingDocumentWriteResult.Failed).failure.code,
                )
            } finally {
                root.deleteRecursively()
            }
        }

    @Test
    fun `a title transcript or material change while the picker is open also fails revalidation`() =
        runBlocking {
            val original = MeetingExportTestFixtures.detail(
                title = "Before",
                notes = "Saved notes",
                notesRevision = 6L,
                revision = 10L,
            )
            val renamed = original.copy(title = "After", revision = 11L)
            val exporter = service { renamed }
            val document = (service { original }.prepare(
                meetingId = original.id,
                format = MeetingExportFormat.DOCX,
                expectedNotesRevision = 6L,
                requireNotes = true,
            ) as MeetingExportPreparationResult.Ready).document

            assertEquals(
                MeetingExportFailureCode.REVISION_CHANGED,
                exporter.revalidate(document)?.code,
            )
        }

    @Test
    fun `deleting the meeting while the picker is open fails revalidation as not found`() =
        runBlocking {
            val original = MeetingExportTestFixtures.detail(
                notes = "Saved notes",
                notesRevision = 1L,
                revision = 2L,
            )
            val document = (service { original }.prepare(
                meetingId = original.id,
                format = MeetingExportFormat.DOCX,
                expectedNotesRevision = 1L,
                requireNotes = true,
            ) as MeetingExportPreparationResult.Ready).document
            val deleted = service {
                throw MeetingException(
                    MeetingError(MeetingErrorCode.NOT_FOUND, "deleted", retryable = false),
                )
            }
            assertEquals(
                MeetingExportFailureCode.NOT_FOUND,
                deleted.revalidate(document)?.code,
            )
        }

    @Test
    fun `a reader returning another meeting fails revalidation closed`() = runBlocking {
        val original = MeetingExportTestFixtures.detail(
            id = MeetingExportTestFixtures.MEETING_ID,
            notes = "Saved notes",
            notesRevision = 1L,
            revision = 2L,
        )
        val other = MeetingExportTestFixtures.detail(
            id = MeetingExportTestFixtures.OTHER_MEETING_ID,
            notes = "Other notes",
            notesRevision = 1L,
            revision = 2L,
        )
        val document = (service { original }.prepare(
            meetingId = original.id,
            format = MeetingExportFormat.DOCX,
            expectedNotesRevision = 1L,
            requireNotes = true,
        ) as MeetingExportPreparationResult.Ready).document
        assertEquals(
            MeetingExportFailureCode.IDENTITY_MISMATCH,
            service { other }.revalidate(document)?.code,
        )
    }

    @Test
    fun `cancellation during pre-save revalidation propagates instead of becoming a receipt`() =
        runBlocking {
            val original = MeetingExportTestFixtures.detail(notes = "Saved notes")
            val document = (service { original }.prepare(
                meetingId = original.id,
                format = MeetingExportFormat.DOCX,
            ) as MeetingExportPreparationResult.Ready).document
            val cancelled = service { throw CancellationException("page closed") }
            try {
                cancelled.revalidate(document)
                fail("cancellation must propagate")
            } catch (_: CancellationException) {
                // Expected: a cancelled save is never a saved receipt.
            }
        }

    @Test
    fun `write read-back mismatch never yields a saved word receipt`() = runBlocking {
        val original = MeetingExportTestFixtures.detail(
            notes = "Exact saved notes",
            notesRevision = 3L,
            revision = 3L,
        )
        val exporter = service { original }
        val document = (exporter.prepare(
            meetingId = original.id,
            format = MeetingExportFormat.DOCX,
            expectedNotesRevision = 3L,
            requireNotes = true,
        ) as MeetingExportPreparationResult.Ready).document
        assertNull(exporter.revalidate(document))

        val root = Files.createTempDirectory("meeting-tampered-docx").toFile()
        try {
            val writer = MeetingDocumentWriter(MeetingExportStager(root))
            var reads = 0
            val result = writer.write(
                target = MeetingExportTestFixtures.target(document),
                selectedMeetingId = original.id,
                openOutput = { ByteArrayOutputStream() },
                openReadback = {
                    reads += 1
                    if (reads == 1) {
                        ByteArrayInputStream(ByteArray(0))
                    } else {
                        ByteArrayInputStream("corrupted".toByteArray())
                    }
                },
            )
            assertEquals(
                MeetingExportFailureCode.WRITE_FAILED,
                (result as MeetingDocumentWriteResult.Failed).failure.code,
            )
            assertTrue(root.listFiles().isNullOrEmpty())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun `docx payload is deterministic for the same saved notes revision`() = runBlocking {
        val detail = MeetingExportTestFixtures.detail(
            title = "Stable",
            notes = "Same 世界",
            notesRevision = 8L,
            revision = 8L,
        )
        val first = (service { detail }.prepare(
            meetingId = detail.id,
            format = MeetingExportFormat.DOCX,
            expectedNotesRevision = 8L,
            requireNotes = true,
        ) as MeetingExportPreparationResult.Ready).document
        val second = (service { detail }.prepare(
            meetingId = detail.id,
            format = MeetingExportFormat.DOCX,
            expectedNotesRevision = 8L,
            requireNotes = true,
        ) as MeetingExportPreparationResult.Ready).document
        assertArrayEquals(first.payloadBytes(), second.payloadBytes())
    }
}
