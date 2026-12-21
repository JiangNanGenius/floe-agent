// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.File
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

class StudioDeliveryStoreAndSnapshotTest {
    private lateinit var root: File
    private lateinit var store: StudioDeliveryStore

    @Before
    fun setUp() {
        root = Files.createTempDirectory("delivery-store-test").toFile()
        store = StudioDeliveryStore(root, clock = { 1_760_000_000_000L })
    }

    @After
    fun tearDown() {
        root.deleteRecursively()
    }

    @Test
    fun identicalArchiveDeduplicatesAndSameNameDifferentBytesKeepsBothVersions() {
        val project = StudioDeliveryTestFixtures.projectId()
        val rev = StudioDeliveryTestFixtures.revision("same-name")
        val filesV1 = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.CAD, marker = "v1")
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("Bracket", project, rev, false, filesV1, pdf)
        val zipV1 = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "Bracket.zip"), manifest, pdf, filesV1)

        val first = store.importZip(zipV1, "Bracket.zip")
        assertFalse(first.deduplicated)
        assertFalse(first.keptAlongsideExisting)

        val second = store.importZip(zipV1, "Bracket.zip")
        assertTrue(second.deduplicated)
        assertEquals(first.batch.id, second.batch.id)
        assertEquals(1, store.listBatches().size)

        // Same display name + same project/revision, different deliverable bytes.
        val filesV2 = listOf("Model.stl" to "solid changed\nendsolid changed\n".toByteArray(), filesV1[1])
        val manifestV2 = StudioDeliveryTestFixtures.buildManifest("Bracket", project, rev, false, filesV2, pdf)
        val zipV2 = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "Bracket-v2.zip"), manifestV2, pdf, filesV2)
        val third = store.importZip(zipV2, "Bracket.zip")
        assertFalse(third.deduplicated)
        assertTrue(third.keptAlongsideExisting)
        assertNotEquals(first.batch.id, third.batch.id)
        assertEquals(2, store.listBatches().size)
        assertEquals(filesV1[0].second.toList(), store.verifiedMemberFile(
            first.batch.id,
            first.batch.fileMembers.first { it.name == "Model.stl" },
        ).readBytes().toList())
        assertNoStagingLeft("batches")
    }

    @Test
    fun restartPreservesHistoryPinAndNotes() {
        val project = StudioDeliveryTestFixtures.projectId()
        val rev = StudioDeliveryTestFixtures.revision("restart")
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.PRINT)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("Print", project, rev, false, files, pdf)
        val zip = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "print.zip"), manifest, pdf, files)
        val batch = store.importZip(zip, "print.zip").batch
        store.setPinned(batch.id, pinned = true, note = "基准版本")

        // Simulate process death: a brand-new store instance over the same root.
        val restarted = StudioDeliveryStore(root, clock = { 1_760_000_999_000L })
        val restored = restarted.listBatches().single()
        assertEquals(batch.id, restored.id)
        assertTrue(restored.pinned)
        assertEquals("基准版本", restored.note)
        assertEquals(manifest, restored.manifest)
        restarted.verifyAll(restored.id)

        val unpinned = restarted.setPinned(restored.id, pinned = false)
        assertFalse(unpinned.pinned)
        assertEquals("基准版本", unpinned.note)
        assertFalse(StudioDeliveryStore(root).loadBatch(restored.id).pinned)
    }

    @Test
    fun ipadBatchSnapshotRestoresIndependentCopyAndTamperIsRefused() {
        val project = StudioDeliveryTestFixtures.projectId()
        val rev = StudioDeliveryTestFixtures.revision("cad-v1")
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.CAD)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("支架", project, rev, false, files, pdf)
        val zip = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "Bracket-$rev.zip"), manifest, pdf, files)
        val floework = StudioDeliveryTestFixtures.buildFloework(
            File(root, "Source.floework"),
            sourceId = project,
            title = "支架",
            kind = "cad3D",
            entries = StudioDeliveryTestFixtures.cadPackageEntries(
                distance = 8.0,
                wall = null,
                storeRevision = 1,
                extraBlobs = mapOf("blobs/mat.bin" to byteArrayOf(1, 2, 3, 4)),
            ) + mapOf(
                "Manufacturing/draft.json" to StudioDeliveryTestFixtures.camDraftJson(8.0, 200.0),
                "Printing/print.json" to StudioDeliveryTestFixtures.printJson(0.2, project, 1L),
            ),
        )
        val ipadFolder = StudioDeliveryTestFixtures.buildIpadBatchFolder(
            folder = File(root, "ipad-inbox/$project/${java.util.UUID.randomUUID()}"),
            zipFile = zip,
            manifest = manifest,
            files = files,
            area = StudioDeliveryArea.CAD,
            draft = false,
            snapshotFile = floework,
            snapshotKind = "cad3D",
            pinned = true,
            note = "v1 基准",
        )
        val imported = store.importIpadBatchFolder(ipadFolder).batch
        assertEquals(StudioDeliveryOrigin.IPAD_BATCH, imported.origin)
        assertTrue(imported.hasRestorableSnapshot)
        assertTrue(imported.pinned)
        assertEquals("v1 基准", imported.note)
        assertEquals(StudioDeliveryArea.CAD, imported.area)

        val copy = store.restoreSnapshot(imported.id, title = "恢复的支架")
        assertNotEquals(project, copy.id)
        assertEquals(project, copy.originalProjectId)
        assertEquals("恢复的支架", copy.title)
        assertEquals("cad3D", copy.kind)
        val restoredDoc = store.restoredContentFile(copy.id, "Document.floecad/document.json")
        assertTrue(String(restoredDoc.readBytes()).contains("\"distance\":8.0"))
        assertTrue(store.restoredArchiveFile(copy.id).isFile)

        // Original snapshot bytes on disk are untouched; tampering refuses restore.
        val tamperedSnapshot = File(File(File(root, "batches"), imported.id), "snapshot/Source.floework")
        val originalBytes = tamperedSnapshot.readBytes()
        tamperedSnapshot.writeBytes(byteArrayOf(1, 2, 3))
        val beforeCount = store.listRestoredCopies().size
        val error = try {
            store.restoreSnapshot(imported.id)
            throw AssertionError("expected refusal")
        } catch (e: StudioDeliveryException) {
            e
        }
        assertEquals(StudioDeliveryProblem.DIGEST_MISMATCH, error.problem)
        assertEquals(beforeCount, store.listRestoredCopies().size)
        tamperedSnapshot.writeBytes(originalBytes)
        store.verifyAll(imported.id)
        assertNoStagingLeft("restored")
    }

    @Test
    fun standaloneFloeworkAndFloeedaImportRestoreCopiesWithoutFabricatingReports() {
        val project = StudioDeliveryTestFixtures.projectId()
        val floework = StudioDeliveryTestFixtures.buildFloework(
            File(root, "Source.floework"),
            sourceId = project,
            title = "Solo CAD",
            kind = "cad2D",
            entries = StudioDeliveryTestFixtures.cadPackageEntries(5.0, 1.0),
        )
        val cadResult = store.importStandaloneSnapshot(floework, "Source.floework")
        assertEquals(StudioDeliveryOrigin.STANDALONE_SNAPSHOT, cadResult.batch.origin)
        assertEquals(StudioDeliveryArea.CAD, cadResult.batch.area)
        assertEquals(null, cadResult.batch.manifest)
        assertNotEquals(project, cadResult.restoredCopy.id)
        assertEquals("Solo CAD", cadResult.restoredCopy.title)

        val edaProject = StudioDeliveryTestFixtures.projectId()
        val floeeda = File(root, "Source.floeeda").apply {
            writeBytes(StudioDeliveryTestFixtures.buildEdaEnvelope(edaProject, "电源板", revision = 3, vias = 2))
        }
        val edaResult = store.importStandaloneSnapshot(floeeda, "Source.floeeda")
        assertEquals(StudioDeliveryArea.PCB, edaResult.batch.area)
        assertEquals("electronics", edaResult.restoredCopy.kind)
        assertTrue(store.restoredContentFile(edaResult.restoredCopy.id, "Electronics/project.json").isFile)

        // Restart retains standalone snapshot history and deduplicates re-import.
        val restarted = StudioDeliveryStore(root)
        assertEquals(2, restarted.listBatches().size)
        val again = restarted.importStandaloneSnapshot(floeeda, "Source.floeeda")
        assertTrue(again.deduplicated)
        assertEquals(2, restarted.listBatches().size)

        // Malformed envelope is refused without touching existing history.
        val badEda = File(root, "bad.floeeda").apply { writeText("{\"format\":\"other\",\"version\":1}") }
        try {
            restarted.importStandaloneSnapshot(badEda, "bad.floeeda")
            throw AssertionError("expected refusal")
        } catch (e: StudioDeliveryException) {
            assertEquals(StudioDeliveryProblem.SNAPSHOT_INVALID, e.problem)
        }
        assertEquals(2, restarted.listBatches().size)
        assertNoStagingLeft("batches")
        assertNoStagingLeft("restored")
    }

    /**
     * Optional real Swift schema-1 + CoreGraphics PDF vectors produced by Main.
     * Set FLOE_STUDIO_TEST_VECTORS to a directory holding QA145-0.zip … QA145-4.zip
     * (Drawing-1.dxf, Toolpath.nc, Plate-1.gcode, BOM.csv two versions). Skipped when unset;
     * no private path is ever probed unless the environment variable is set.
     */
    @Test
    fun realSwiftQa145VectorsVerifyCompareAndSurviveRestart() {
        val dirPath = System.getenv("FLOE_STUDIO_TEST_VECTORS")
        assumeTrue("FLOE_STUDIO_TEST_VECTORS not set", !dirPath.isNullOrBlank())
        val vectorDir = File(dirPath)
        assumeTrue("FLOE_STUDIO_TEST_VECTORS is not a directory", vectorDir.isDirectory)

        val batches = (0..4).map { index ->
            val file = File(vectorDir, "QA145-$index.zip")
            assertTrue("missing vector ${file.name}", file.isFile)
            val result = store.importZip(file, file.name)
            val batch = result.batch
            assertEquals(1, batch.manifest?.schema)
            assertFalse(batch.hasRestorableSnapshot)
            assertTrue(batch.fileMembers.isNotEmpty())
            store.verifyAll(batch.id)
            batch
        }
        assertEquals(5, store.listBatches().size)

        val recognized = batches.flatMap { it.fileMembers.map { m -> StudioDeliveryFileKinds.areaForExportName(m.name) } }
        assertTrue(recognized.any { it == StudioDeliveryArea.CAD || it == StudioDeliveryArea.PRINT })
        val expected = listOf("Drawing-1.dxf", "Toolpath.nc", "Plate-1.gcode", "BOM.csv", "BOM.csv")
        batches.forEachIndexed { index, b ->
            assertEquals(listOf(expected[index]), b.fileMembers.map { it.name.removePrefix("Draft-") })
        }
        assertEquals(batches[3].projectId, batches[4].projectId)

        val comparator = StudioDeliveryComparator(store)
        for ((_, group) in batches.filter { it.projectId != null }.groupBy { it.projectId }) {
            if (group.size >= 2) {
                val sorted = group.sortedWith(compareBy({ it.sortDateMillis }, { it.id }))
                val report = comparator.compare(sorted.first().id, sorted.last().id, chinese = false)
                assertEquals(sorted.first().id, report.baseId)
                assertTrue(report.sections.any { it.category == StudioDeliveryComparison.Category.FILES })
            }
        }

        val restarted = StudioDeliveryStore(root)
        assertEquals(5, restarted.listBatches().size)
        restarted.listBatches().forEach { restarted.verifyAll(it.id) }
        assertNoStagingLeft("batches")
    }

    private fun assertNoStagingLeft(child: String) {
        val leftovers = File(root, child).listFiles { f -> f.name.startsWith(".staging-") }.orEmpty()
        assertEquals(0, leftovers.size)
    }
}
