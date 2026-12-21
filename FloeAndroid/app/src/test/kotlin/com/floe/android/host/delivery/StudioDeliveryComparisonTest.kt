// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.File
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class StudioDeliveryComparisonTest {
    private lateinit var root: File
    private lateinit var store: StudioDeliveryStore
    private lateinit var comparator: StudioDeliveryComparator

    @Before
    fun setUp() {
        root = Files.createTempDirectory("delivery-compare-test").toFile()
        store = StudioDeliveryStore(root, clock = { 1_760_000_000_000L })
        comparator = StudioDeliveryComparator(store)
    }

    @After
    fun tearDown() {
        root.deleteRecursively()
    }

    @Test
    fun portableSnapshotsItemizeCadCamPrintAssetsAndFiles() {
        val project = StudioDeliveryTestFixtures.projectId()
        val first = importPortableBatch(
            project = project,
            seed = "v1",
            dateMillis = 1_000L,
            cad = StudioDeliveryTestFixtures.cadDocumentJson(8.0, null),
            cam = StudioDeliveryTestFixtures.camDraftJson(8.0, 200.0),
            print = StudioDeliveryTestFixtures.printJson(0.2),
            blob = "material-v1".toByteArray(),
            warning = false,
        )
        val second = importPortableBatch(
            project = project,
            seed = "v2",
            dateMillis = 2_000L,
            cad = StudioDeliveryTestFixtures.cadDocumentJson(14.0, 2.0),
            cam = StudioDeliveryTestFixtures.camDraftJson(14.0, 350.0),
            print = StudioDeliveryTestFixtures.printJson(0.12),
            blob = "material-v2".toByteArray(),
            warning = true,
        )

        val report = comparator.compare(first.id, second.id, chinese = false)
        assertEquals(first.id, report.baseId)
        assertEquals(second.id, report.targetId)
        assertTrue(report.totalChanges > 0)

        val parameters = report.sections.first { it.category == StudioDeliveryComparison.Category.PARAMETERS }
        val paramText = parameters.lines.joinToString("\n")
        assertTrue(parameters.totalChanges > 0)
        assertTrue(paramText.contains("wall"))
        assertTrue(paramText.contains("distance"))
        assertTrue(paramText.contains("8"))
        assertTrue(paramText.contains("14"))

        val assets = report.sections.first { it.category == StudioDeliveryComparison.Category.ASSETS }
        assertTrue(assets.totalChanges > 0)
        assertTrue(assets.lines.joinToString("\n").contains("Document.floecad/blobs/mat.bin"))

        val operations = report.sections.first { it.category == StudioDeliveryComparison.Category.OPERATIONS }
        val opText = operations.lines.joinToString("\n")
        assertTrue(opText.contains("depthMM"))
        assertTrue(opText.contains("feedMMPerMinute"))
        assertTrue(opText.contains("350"))
        assertTrue(opText.contains("layerHeight"))
        assertTrue(opText.contains("0.12"))

        val issues = report.sections.first { it.category == StudioDeliveryComparison.Category.ISSUES }
        assertTrue(issues.lines.joinToString("\n").contains("+ [Warning] Warning v2"))

        assertTrue(report.sections.any { it.category == StudioDeliveryComparison.Category.FILES })

        val identical = comparator.compare(first.id, first.id, chinese = false)
        assertEquals(0, identical.totalChanges)
    }

    @Test
    fun edaSnapshotsItemizeComponentAndBoardChanges() {
        val project = StudioDeliveryTestFixtures.projectId()
        val a = importEdaBatch(project, "eda-v1", 1_000L, "10k", vias = 1)
        val b = importEdaBatch(project, "eda-v2", 2_000L, "22k", vias = 3)
        val report = comparator.compare(a.id, b.id, chinese = true)
        val params = report.sections.first { it.category == StudioDeliveryComparison.Category.PARAMETERS }
        val text = params.lines.joinToString("\n")
        assertTrue(params.totalChanges >= 2)
        assertTrue(text.contains("R1"))
        assertTrue(text.contains("10k"))
        assertTrue(text.contains("22k"))
        assertTrue(text.contains("过孔"))
    }

    @Test
    fun plainZipsCompareFindingsAndFilesWithoutInventingParameters() {
        val project = StudioDeliveryTestFixtures.projectId()
        val rev1 = StudioDeliveryTestFixtures.revision("zip-v1")
        val rev2 = StudioDeliveryTestFixtures.revision("zip-v2")
        val files1 = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.CAM, marker = "v1")
        val pdf1 = StudioDeliveryTestFixtures.buildPdf(rev1, project, true, "en")
        val m1 = StudioDeliveryTestFixtures.buildManifest("CAM", project, rev1, true, files1, pdf1)
        val b1 = store.importZip(
            StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "c1.zip"), m1, pdf1, files1),
            "c1.zip",
        ).batch

        val files2 = files1.filterNot { it.first.endsWith(".nc") } +
            ("Toolpath-extra.json" to "{\"extra\":true}".toByteArray())
        val pdf2 = StudioDeliveryTestFixtures.buildPdf(rev2, project, true, "en")
        val warning = StudioDeliveryFinding("stale", StudioDeliverySeverity.WARNING, "cam", null, "刀路待更新", "Toolpath stale", null)
        val m2 = StudioDeliveryTestFixtures.buildManifest("CAM", project, rev2, true, files2, pdf2, findings = listOf(warning))
        val b2 = store.importZip(
            StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "c2.zip"), m2, pdf2, files2),
            "c2.zip",
        ).batch

        val report = comparator.compare(b1.id, b2.id, chinese = false)
        assertTrue(report.notes.any { it.contains("No project snapshot") })
        assertEquals(0, report.sections.first { it.category == StudioDeliveryComparison.Category.PARAMETERS }.totalChanges)
        val files = report.sections.first { it.category == StudioDeliveryComparison.Category.FILES }
        assertTrue(files.lines.any { it.startsWith("− Toolpath.nc") || it.startsWith("− Toolpath.json") || it.contains("Toolpath.nc") })
        assertTrue(files.lines.any { it.contains("Toolpath-extra.json") })
        val issues = report.sections.first { it.category == StudioDeliveryComparison.Category.ISSUES }
        assertTrue(issues.lines.any { it.contains("Toolpath stale") })

        val foreign = StudioDeliveryTestFixtures.revision("foreign")
        val foreignId = StudioDeliveryTestFixtures.projectId()
        val foreignPdf = StudioDeliveryTestFixtures.buildPdf(foreign, foreignId, false, "en")
        val foreignFiles = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.CAD)
        val foreignManifest = StudioDeliveryTestFixtures.buildManifest(
            "Other", foreignId, foreign, false, foreignFiles, foreignPdf,
        )
        val other = store.importZip(
            StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "other.zip"), foreignManifest, foreignPdf, foreignFiles),
            "other.zip",
        ).batch
        try {
            comparator.compare(b1.id, other.id, chinese = false)
            org.junit.Assert.fail("expected foreign project refusal")
        } catch (e: StudioDeliveryException) {
            assertEquals(StudioDeliveryProblem.FOREIGN_PROJECT, e.problem)
        }
    }

    private fun importPortableBatch(
        project: String,
        seed: String,
        dateMillis: Long,
        cad: ByteArray,
        cam: ByteArray,
        print: ByteArray,
        blob: ByteArray,
        warning: Boolean,
    ): StudioDeliveryBatch {
        val timedStore = StudioDeliveryStore(root, clock = { dateMillis })
        val rev = StudioDeliveryTestFixtures.revision(seed)
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.CAD, marker = seed)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val findings = if (warning) {
            listOf(StudioDeliveryFinding("w-$seed", StudioDeliverySeverity.WARNING, "cad", null, "提醒 $seed", "Warning $seed", null))
        } else {
            emptyList()
        }
        val manifest = StudioDeliveryTestFixtures.buildManifest("Part", project, rev, false, files, pdf, findings = findings)
        val zip = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "pkg-$seed.zip"), manifest, pdf, files)
        val storeRevision = if (seed == "v1") 1 else 2
        val printRevision = if (seed == "v1") 1L else 2L
        val floework = StudioDeliveryTestFixtures.buildFloework(
            File(root, "Source-$seed.floework"),
            sourceId = project,
            title = "Part",
            kind = "cad3D",
            entries = mapOf(
                "Document.floecad/document.json" to cad,
                "Document.floecad/manifest.json" to StudioDeliveryTestFixtures.cadManifestJson(
                    cad,
                    mapOf("blobs/body.mesh" to StudioDeliveryTestFixtures.cadMeshBytes(if (seed == "v1") 8.0 else 14.0), "blobs/mat.bin" to blob),
                    storeRevision,
                ),
                "Document.floecad/blobs/body.mesh" to StudioDeliveryTestFixtures.cadMeshBytes(if (seed == "v1") 8.0 else 14.0),
                "Document.floecad/blobs/mat.bin" to blob,
                "Manufacturing/draft.json" to cam,
                "Printing/print.json" to StudioDeliveryTestFixtures.printJson(if (seed == "v1") 0.2 else 0.12, project, printRevision),
            ),
        )
        val folder = StudioDeliveryTestFixtures.buildIpadBatchFolder(
            folder = File(root, "inbox-$seed/$project/${java.util.UUID.randomUUID()}"),
            zipFile = zip,
            manifest = manifest,
            files = files,
            area = StudioDeliveryArea.CAD,
            draft = false,
            snapshotFile = floework,
            snapshotKind = "cad3D",
        )
        // Rewrite receipt date so older/newer ordering is deterministic.
        val receiptFile = File(folder, "receipt.json")
        val json = kotlinx.serialization.json.Json.parseToJsonElement(receiptFile.readText()) as kotlinx.serialization.json.JsonObject
        val mutable = json.toMutableMap()
        mutable["date"] = kotlinx.serialization.json.JsonPrimitive(
            java.time.Instant.ofEpochMilli(1_760_000_000_000L + dateMillis).toString(),
        )
        receiptFile.writeText(kotlinx.serialization.json.JsonObject(mutable).toString())
        return timedStore.importIpadBatchFolder(folder).batch
    }

    private fun importEdaBatch(
        project: String,
        seed: String,
        dateMillis: Long,
        resistor: String,
        vias: Int,
    ): StudioDeliveryBatch {
        val timedStore = StudioDeliveryStore(root, clock = { dateMillis })
        val rev = StudioDeliveryTestFixtures.revision(seed)
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.PCB)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("PCB", project, rev, false, files, pdf)
        val zip = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "$seed.zip"), manifest, pdf, files)
        val floeeda = File(root, "Source-$seed.floeeda").apply {
            writeBytes(
                StudioDeliveryTestFixtures.buildEdaEnvelope(
                    project, "Board", if (seed == "eda-v1") 1L else 2L, resistor, vias,
                ),
            )
        }
        val folder = StudioDeliveryTestFixtures.buildIpadBatchFolder(
            folder = File(root, "inbox-$seed/$project/${java.util.UUID.randomUUID()}"),
            zipFile = zip,
            manifest = manifest,
            files = files,
            area = StudioDeliveryArea.PCB,
            draft = false,
            snapshotFile = floeeda,
            snapshotKind = "electronics",
        )
        val receiptFile = File(folder, "receipt.json")
        val json = kotlinx.serialization.json.Json.parseToJsonElement(receiptFile.readText()) as kotlinx.serialization.json.JsonObject
        val mutable = json.toMutableMap()
        mutable["date"] = kotlinx.serialization.json.JsonPrimitive(
            java.time.Instant.ofEpochMilli(1_760_000_000_000L + dateMillis).toString(),
        )
        receiptFile.writeText(kotlinx.serialization.json.JsonObject(mutable).toString())
        return timedStore.importIpadBatchFolder(folder).batch
    }
}
