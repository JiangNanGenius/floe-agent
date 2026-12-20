// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

class StudioDeliveryPackageVerificationTest {
    private lateinit var root: File
    private lateinit var store: StudioDeliveryStore

    @Before
    fun setUp() {
        root = Files.createTempDirectory("delivery-pkg-test").toFile()
        store = StudioDeliveryStore(root, clock = { 1_760_000_000_000L })
    }

    @After
    fun tearDown() {
        root.deleteRecursively()
    }

    @Test
    fun allFourAreasImportWithVerifiedReportAndNoFabricatedSnapshot() {
        for (area in listOf(StudioDeliveryArea.CAD, StudioDeliveryArea.PRINT, StudioDeliveryArea.CAM, StudioDeliveryArea.PCB)) {
            val project = StudioDeliveryTestFixtures.projectId()
            val rev = StudioDeliveryTestFixtures.revision("rev-$area")
            val files = StudioDeliveryTestFixtures.sampleFiles(area)
            val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, draft = false, language = "en")
            val manifest = StudioDeliveryTestFixtures.buildManifest("Bracket $area", project, rev, false, files, pdf)
            val zip = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "$area.zip"), manifest, pdf, files)

            val result = store.importZip(zip, "$area.zip")
            val batch = result.batch
            assertEquals(area, batch.area)
            assertEquals(manifest, batch.manifest)
            assertFalse(batch.hasRestorableSnapshot)
            assertNull(batch.snapshot)
            assertEquals("notIncluded", batch.snapshotIssue)
            assertTrue(store.verifyAll(batch.id).members.isNotEmpty())

            // A plain delivery ZIP must never fabricate a restorable snapshot.
            val error = expectDeliveryError { store.restoreSnapshot(batch.id) }
            assertEquals(StudioDeliveryProblem.SNAPSHOT_MISSING, error.problem)
        }
        assertEquals(4, store.listBatches().size)
        assertTrue(store.listRestoredCopies().isEmpty())
        assertNoStagingLeft()
    }

    @Test
    fun chineseCmapPdfAndDraftRulesMatchIpadContract() {
        val project = StudioDeliveryTestFixtures.projectId()
        val rev = StudioDeliveryTestFixtures.revision("zh-rev")
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.PCB, draft = true)
        val blocker = StudioDeliveryFinding(
            code = "missingModel",
            severity = StudioDeliverySeverity.BLOCKER,
            area = "pcb",
            objectId = null,
            zh = "缺少三维模型",
            en = "Missing 3D model",
            repair = "restoreModel",
        )
        val zhPdf = StudioDeliveryTestFixtures.buildPdf(rev, project, draft = true, language = "zh-Hans")
        val draftManifest = StudioDeliveryTestFixtures.buildManifest(
            "电源板", project, rev, true, files, zhPdf, language = "zh-Hans",
            findings = listOf(blocker), repairs = listOf("已重新导出"),
        )
        val draftZip = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "draft.zip"), draftManifest, zhPdf, files)
        val imported = store.importZip(draftZip, "draft.zip").batch
        assertTrue(imported.draft)
        assertEquals(1, imported.blockers)
        assertEquals(StudioDeliveryArea.PCB, imported.area)

        // The same blocker in a formal (non-draft) package must be refused.
        val formalPdf = StudioDeliveryTestFixtures.buildPdf(rev, project, draft = false, language = "zh-Hans")
        val formalManifest = draftManifest.copy(draft = false, report = draftManifest.report.copy(
            bytes = formalPdf.size.toLong(),
            sha256 = StudioDeliveryTestFixtures.sha(formalPdf),
        ))
        val formalZip = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "formal.zip"), formalManifest, formalPdf, files)
        val error = expectDeliveryError { store.importZip(formalZip, "formal.zip") }
        assertEquals(StudioDeliveryProblem.INVALID_MANIFEST, error.problem)
        assertNoStagingLeft()
    }

    @Test
    fun truncatedAndCorruptedArchivesAreRefusedWithoutPartialBatches() {
        val project = StudioDeliveryTestFixtures.projectId()
        val rev = StudioDeliveryTestFixtures.revision("bad")
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.CAD)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("CAD", project, rev, false, files, pdf)
        val zip = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "valid.zip"), manifest, pdf, files, stored = true)
        val bytes = zip.readBytes()

        val shortFile = File(root, "short.zip").apply { writeBytes(bytes.copyOf(12)) }
        assertEquals(StudioDeliveryProblem.INVALID_ZIP, expectDeliveryError { store.importZip(shortFile, "short.zip") }.problem)

        val truncated = File(root, "truncated.zip").apply { writeBytes(bytes.copyOf(bytes.size - 10)) }
        assertEquals(StudioDeliveryProblem.INVALID_ZIP, expectDeliveryError { store.importZip(truncated, "truncated.zip") }.problem)

        // Flip a byte inside the first file's payload: ZIP audit or CRC/SHA gate must refuse it.
        val corrupted = bytes.copyOf()
        val marker = "solid v1".toByteArray()
        val payloadIndex = corrupted.indexOfSubSequence(marker)
        assertTrue(payloadIndex > 0)
        corrupted[payloadIndex + 6] = 'X'.code.toByte()
        val tampered = File(root, "tampered.zip").apply { writeBytes(corrupted) }
        val tamperError = expectDeliveryError { store.importZip(tampered, "tampered.zip") }
        assertTrue(
            tamperError.problem == StudioDeliveryProblem.DIGEST_MISMATCH ||
                tamperError.problem == StudioDeliveryProblem.INVALID_ZIP,
        )
        assertTrue(store.listBatches().isEmpty())
        assertNoStagingLeft()
    }

    @Test
    fun zipSlipSymlinkDuplicateAndUnexpectedEntriesAreRefused() {
        val project = StudioDeliveryTestFixtures.projectId()
        val rev = StudioDeliveryTestFixtures.revision("paths")
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.CAD)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("CAD", project, rev, false, files, pdf)

        val slip = StudioDeliveryTestFixtures.buildDeliveryZip(
            File(root, "slip.zip"), manifest, pdf, files,
            extraEntries = mapOf("../evil.txt" to "x".toByteArray()),
        )
        assertEquals(StudioDeliveryProblem.UNSAFE_PATH, expectDeliveryError { store.importZip(slip, "slip.zip") }.problem)

        val absolute = StudioDeliveryTestFixtures.buildDeliveryZip(
            File(root, "abs.zip"), manifest, pdf, files,
            extraEntries = mapOf("/tmp/evil.txt" to "x".toByteArray()),
        )
        assertEquals(StudioDeliveryProblem.UNSAFE_PATH, expectDeliveryError { store.importZip(absolute, "abs.zip") }.problem)

        val extra = StudioDeliveryTestFixtures.buildDeliveryZip(
            File(root, "extra.zip"), manifest, pdf, files,
            extraEntries = mapOf("files/unlisted.txt" to "x".toByteArray()),
        )
        assertEquals(StudioDeliveryProblem.INVALID_MANIFEST, expectDeliveryError { store.importZip(extra, "extra.zip") }.problem)

        val symlink = File(root, "symlink.zip")
        ZipOutputStream(symlink.outputStream()).use { out ->
            val entry = ZipEntry("manifest.json")
            // Inject Unix symlink mode (0xA000) into external attributes via reflection-free ZipOutputStream
            // is not supported on all JDKs; write a minimal symlink central directory manually below instead.
            out.putNextEntry(ZipEntry("a"))
            out.write(1)
            out.closeEntry()
        }
        val symlinkBytes = buildSymlinkZip()
        symlink.writeBytes(symlinkBytes)
        assertEquals(StudioDeliveryProblem.UNSAFE_PATH, expectDeliveryError { store.importZip(symlink, "symlink.zip") }.problem)

        val duplicate = buildDuplicateCaseZip(manifest, pdf, files)
        assertEquals(StudioDeliveryProblem.UNSAFE_PATH, expectDeliveryError { store.importZip(duplicate, "dup.zip") }.problem)
        assertTrue(store.listBatches().isEmpty())
        assertNoStagingLeft()
    }

    @Test
    fun reportIdentityPageCountAndSchemaAreEnforced() {
        val project = StudioDeliveryTestFixtures.projectId()
        val rev = StudioDeliveryTestFixtures.revision("report-check")
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.CAM)

        // PDF contains a different revision than manifest.json.
        val wrongPdf = StudioDeliveryTestFixtures.buildPdf(StudioDeliveryTestFixtures.revision("other"), project, false, "en")
        val manifest1 = StudioDeliveryTestFixtures.buildManifest("CAM", project, rev, false, files, wrongPdf)
        val zip1 = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "wrong-rev.zip"), manifest1, wrongPdf, files)
        assertEquals(StudioDeliveryProblem.REPORT_INVALID, expectDeliveryError { store.importZip(zip1, "wrong-rev.zip") }.problem)

        // Manifest claims 2 pages while PDF has 1.
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en", pages = 1)
        val manifest2 = StudioDeliveryTestFixtures.buildManifest("CAM", project, rev, false, files, pdf, pages = 2)
        val zip2 = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "pages.zip"), manifest2, pdf, files)
        assertEquals(StudioDeliveryProblem.REPORT_INVALID, expectDeliveryError { store.importZip(zip2, "pages.zip") }.problem)

        // Unsupported manifest schema 2.
        val goodPdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest3 = StudioDeliveryTestFixtures.buildManifest("CAM", project, rev, false, files, goodPdf).copy(schema = 2)
        val zip3 = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "schema2.zip"), manifest3, goodPdf, files)
        assertEquals(StudioDeliveryProblem.UNSUPPORTED_SCHEMA, expectDeliveryError { store.importZip(zip3, "schema2.zip") }.problem)
        assertTrue(store.listBatches().isEmpty())
        assertNoStagingLeft()
    }

    private fun expectDeliveryError(block: () -> Unit): StudioDeliveryException {
        try {
            block()
            fail("expected StudioDeliveryException")
        } catch (e: StudioDeliveryException) {
            return e
        }
        error("unreachable")
    }

    private fun assertNoStagingLeft() {
        val leftovers = File(root, "batches").listFiles { f -> f.name.startsWith(".staging-") }.orEmpty()
        assertEquals(0, leftovers.size)
    }

    private fun ByteArray.indexOfSubSequence(needle: ByteArray): Int {
        outer@ for (i in 0..(size - needle.size)) {
            for (j in needle.indices) if (this[i + j] != needle[j]) continue@outer
            return i
        }
        return -1
    }

    /** Hand-built 3-entry ZIP whose first entry is a Unix symlink (S_IFLNK). */
    private fun buildSymlinkZip(): ByteArray {
        // 3 entries so it reaches per-entry path/mode validation.
        val names = listOf("manifest.json", "Report.pdf", "files/a.txt")
        val out = java.io.ByteArrayOutputStream()
        val central = ArrayList<ByteArray>()
        for ((index, name) in names.withIndex()) {
            val nameBytes = name.toByteArray()
            val localOffset = out.size()
            val local = ByteBuffer.allocate(30 + nameBytes.size).order(ByteOrder.LITTLE_ENDIAN)
            local.putInt(0x04034b50).putShort(20).putShort(0).putShort(0).putShort(0).putShort(0)
                .putInt(0).putInt(1).putInt(1).putShort(nameBytes.size.toShort()).putShort(0)
            local.put(nameBytes)
            out.write(local.array())
            out.write(120) // 'x'

            val extAttr = if (index == 0) (0xA000L shl 16) or 0x1B6L else 0x20L
            val cd = ByteBuffer.allocate(46 + nameBytes.size).order(ByteOrder.LITTLE_ENDIAN)
            cd.putInt(0x02014b50).putShort(0x0314).putShort(20).putShort(0).putShort(0).putShort(0).putShort(0)
                .putInt(0).putInt(1).putInt(1).putShort(nameBytes.size.toShort()).putShort(0).putShort(0)
                .putShort(0).putShort(0).putInt(extAttr.toInt()).putInt(localOffset.toInt())
            cd.put(nameBytes)
            central += cd.array()
        }
        val cdOffset = out.size()
        central.forEach { out.write(it) }
        val cdSize = central.sumOf { it.size }
        val eocd = ByteBuffer.allocate(22).order(ByteOrder.LITTLE_ENDIAN)
        eocd.putInt(0x06054b50).putShort(0).putShort(0).putShort(3).putShort(3)
            .putInt(cdSize).putInt(cdOffset).putShort(0)
        out.write(eocd.array())
        return out.toByteArray()
    }

    private fun buildDuplicateCaseZip(
        manifest: StudioDeliveryManifest,
        pdf: ByteArray,
        files: List<Pair<String, ByteArray>>,
    ): File {
        // Craft a raw ZIP with both files/Model.stl and files/model.stl.
        val target = File(root, "dup.zip")
        val entries = listOf(
            "manifest.json" to StudioDeliveryJson.encodeManifest(manifest).toString().toByteArray(),
            "Report.pdf" to pdf,
            "files/Model.stl" to files[0].second,
            "files/model.stl" to files[0].second,
        )
        val out = java.io.ByteArrayOutputStream()
        val cd = ArrayList<ByteArray>()
        for ((name, bytes) in entries) {
            val nb = name.toByteArray()
            val crc = java.util.zip.CRC32().apply { update(bytes) }.value
            val offset = out.size()
            val local = ByteBuffer.allocate(30 + nb.size).order(ByteOrder.LITTLE_ENDIAN)
            local.putInt(0x04034b50).putShort(20).putShort(0).putShort(0).putShort(0).putShort(0)
                .putInt(crc.toInt()).putInt(bytes.size).putInt(bytes.size).putShort(nb.size.toShort()).putShort(0)
            local.put(nb)
            out.write(local.array()); out.write(bytes)
            val c = ByteBuffer.allocate(46 + nb.size).order(ByteOrder.LITTLE_ENDIAN)
            c.putInt(0x02014b50).putShort(20).putShort(20).putShort(0).putShort(0).putShort(0).putShort(0)
                .putInt(crc.toInt()).putInt(bytes.size).putInt(bytes.size).putShort(nb.size.toShort())
                .putShort(0).putShort(0).putShort(0).putShort(0).putInt(0x20).putInt(offset)
            c.put(nb)
            cd += c.array()
        }
        val cdOffset = out.size()
        cd.forEach { out.write(it) }
        val eocd = ByteBuffer.allocate(22).order(ByteOrder.LITTLE_ENDIAN)
        eocd.putInt(0x06054b50).putShort(0).putShort(0).putShort(entries.size.toShort()).putShort(entries.size.toShort())
            .putInt(cd.sumOf { it.size }).putInt(cdOffset).putShort(0)
        out.write(eocd.array())
        target.writeBytes(out.toByteArray())
        return target
    }
}
