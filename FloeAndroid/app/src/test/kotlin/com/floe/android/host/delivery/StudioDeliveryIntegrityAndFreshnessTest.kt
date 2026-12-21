// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import com.floe.android.host.spacefiles.FakeSpaceFilesBackend
import com.floe.android.safgateway.SafGatewayService
import com.floe.android.safgateway.SafGrantFlagBits
import java.io.File
import java.nio.file.Files
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

class StudioDeliveryIntegrityAndFreshnessTest {
    private lateinit var root: File
    private lateinit var store: StudioDeliveryStore
    private lateinit var inspector: StudioDeliveryFreshnessInspector

    @Before
    fun setUp() {
        root = Files.createTempDirectory("delivery-integrity-test").toFile()
        store = StudioDeliveryStore(root, clock = { 1_760_000_000_000L })
        inspector = StudioDeliveryFreshnessInspector(store)
    }

    @After
    fun tearDown() {
        root.deleteRecursively()
    }

    // ------------------------------------------------------------------
    // 1. Real iPadOS v1.9.9 Swift JSON vector + embedded model verification
    // ------------------------------------------------------------------

    @Test
    fun realSwift437FloeedaVectorVerifiesExactProjectDigestAndModelReferences() {
        val bytes = StudioDeliveryRealEda437Vector.envelopeJson.toByteArray(Charsets.UTF_8)
        assertEquals(StudioDeliveryRealEda437Vector.ENVELOPE_SHA256, StudioDeliveryTestFixtures.sha(bytes))

        val summary = StudioDeliveryJson.decodeEdaEnvelope(bytes, StudioDeliveryRealEda437Vector.PROJECT_ID)
        assertEquals(StudioDeliveryRealEda437Vector.EDA_REVISION, summary.revision)
        assertEquals(StudioDeliveryRealEda437Vector.PROJECT_SHA256, summary.canonicalProjectSha256)
        assertEquals(1, summary.modelReport.embeddedCount)
        assertEquals(1, summary.modelReport.missingCount)
        assertEquals(0, summary.modelReport.unpinnedCount)
        assertEquals(2, summary.modelReport.referencedCount)
        assertFalse(summary.modelReport.hasBlockingAmbiguity)
        assertEquals("C_0603_1608Metric.wrl", summary.modelReport.models.first { it.state == StudioDeliveryEdaModelState.MISSING }.fileName)

        // Tampered embedded model bytes fail SHA-256 / Git blob verification.
        val tampered = StudioDeliveryRealEda437Vector.envelopeJson.replace(
            "SVNPLTEwMzAzLTIxOwpIRUFERVI7CkVORFNFQzsKRU5ELUlTTy0xMDMwMy0yMTsK",
            "SVNPLTEwMzAzLTIxOwpIRUFERVI7CkVORFNFQzsKRU5ELUlTTy0xMDMwMy0yMTsL",
        )
        assertEquals(StudioDeliveryProblem.SNAPSHOT_INVALID, expectError { StudioDeliveryJson.decodeEdaEnvelope(tampered.toByteArray()) }.problem)

        // An embedded asset that is not referenced by any footprint is refused.
        val orphan = StudioDeliveryRealEda437Vector.envelopeJson.replace(
            "\"modelReferences\":[",
            "\"modelReferences\":[] ,\"unused\":[",
        )
        // Removing the reference while keeping `assets` must fail closed.
        val noRefs = JsonObject(
            (Json.parseToJsonElement(StudioDeliveryRealEda437Vector.envelopeJson) as JsonObject).toMutableMap(),
        )
        val projectObj = noRefs["project"] as JsonObject
        val fp = (projectObj["footprints"] as kotlinx.serialization.json.JsonArray)[0] as JsonObject
        val strippedProject = JsonObject(projectObj.toMutableMap().apply {
            put("footprints", kotlinx.serialization.json.JsonArray(listOf(JsonObject(fp.toMutableMap().apply { remove("modelReferences") }))))
        })
        val orphanEnvelope = buildJsonObject {
            put("format", JsonPrimitive("org.floe.electronics.project"))
            put("version", JsonPrimitive(1))
            put("project", strippedProject)
            put("assets", noRefs["assets"]!!)
        }
        assertEquals(
            StudioDeliveryProblem.SNAPSHOT_INVALID,
            expectError { StudioDeliveryJson.decodeEdaEnvelope(orphanEnvelope.toString().toByteArray()) }.problem,
        )
        assertTrue(orphan.isNotEmpty())
    }

    @Test
    fun missingProjectReferencesAndLibrarySnapshotsAreRefused() {
        val base = Json.parseToJsonElement(StudioDeliveryRealEda437Vector.envelopeJson) as JsonObject
        val project = base["project"] as JsonObject

        // Component points to a deleted symbol definition.
        val badSymbolProject = JsonObject(project.toMutableMap().apply {
            put("symbols", kotlinx.serialization.json.JsonArray(emptyList()))
        })
        assertEquals(
            StudioDeliveryProblem.SNAPSHOT_INVALID,
            expectError { StudioDeliveryEda.decodeEnvelope(envelopeWithProject(base, badSymbolProject)) }.problem,
        )

        // Component references a library snapshot absent from preservedSource.
        val comp = (project["components"] as kotlinx.serialization.json.JsonArray)[0] as JsonObject
        val badLibProject = JsonObject(project.toMutableMap().apply {
            put(
                "components",
                kotlinx.serialization.json.JsonArray(
                    listOf(
                        JsonObject(comp.toMutableMap().apply {
                            put("fields", buildJsonObject { put("FloeLibrarySnapshotSHA256", "a".repeat(64)) })
                        }),
                    ),
                ),
            )
        })
        assertEquals(
            StudioDeliveryProblem.SNAPSHOT_INVALID,
            expectError { StudioDeliveryEda.decodeEnvelope(envelopeWithProject(base, badLibProject)) }.problem,
        )

        // Sheet child link points to a nonexistent sheet.
        val sheet = (project["sheets"] as kotlinx.serialization.json.JsonArray)[0] as JsonObject
        val badSheetProject = JsonObject(project.toMutableMap().apply {
            put(
                "sheets",
                kotlinx.serialization.json.JsonArray(
                    listOf(
                        JsonObject(sheet.toMutableMap().apply {
                            put("children", buildJsonObjectList(listOf(buildJsonObject {
                                put("id", "aaaaaaaa-0000-4000-8000-000000000099")
                                put("childSheetID", "aaaaaaaa-0000-4000-8000-000000000098")
                                put("name", "Missing")
                                put("ports", kotlinx.serialization.json.JsonArray(emptyList()))
                            })))
                        }),
                    ),
                ),
            )
        })
        assertEquals(
            StudioDeliveryProblem.SNAPSHOT_INVALID,
            expectError { StudioDeliveryEda.decodeEnvelope(envelopeWithProject(base, badSheetProject)) }.problem,
        )
    }

    // ------------------------------------------------------------------
    // 2. Freshness: consistent / stale / unverifiable
    // ------------------------------------------------------------------

    @Test
    fun plainPcbZipWithProductionManifestComparesConsistentStaleAndUnverifiable() {
        val project = StudioDeliveryRealEda437Vector.PROJECT_ID
        val v7Bytes = StudioDeliveryRealEda437Vector.envelopeJson.toByteArray()
        val v7Source = inspector.inspectSourceFile(writeTemp("Source.floeeda", v7Bytes), "Source.floeeda")
        val zipBatch = importPlainPcbZip(project, v7Bytes, edaRevision = 7L)

        assertFalse(zipBatch.hasRestorableSnapshot)
        assertEquals(StudioDeliveryProblem.SNAPSHOT_MISSING, expectError { store.restoreSnapshot(zipBatch.id) }.problem)

        // Report and exported files remain readable even with no snapshot.
        val reportFile = store.verifiedMemberFile(zipBatch.id, zipBatch.reportMember!!)
        assertTrue(reportFile.isFile)
        assertTrue(store.verifiedMemberFile(zipBatch.id, zipBatch.fileMembers.first { it.name == "BOM.csv" }).isFile)

        val target = inspector.inspectBatch(zipBatch).target!!
        assertEquals(StudioDeliveryFreshnessStatus.UNVERIFIABLE, StudioDeliveryFreshness.evaluate(target, null).status)

        val consistent = StudioDeliveryFreshness.evaluate(target, v7Source)
        assertEquals(StudioDeliveryFreshnessStatus.CONSISTENT, consistent.status)

        val v8Bytes = StudioDeliveryTestFixtures.buildEdaEnvelope(project, "电源板 / Power \"A\"", 8L, "22k", 0, embedModel = true, includeMissingModel = true)
        val v8Source = inspector.inspectSourceFile(writeTemp("Source-v8.floeeda", v8Bytes), "Source-v8.floeeda")
        val stale = StudioDeliveryFreshness.evaluate(target, v8Source)
        assertEquals(StudioDeliveryFreshnessStatus.STALE, stale.status)
        assertEquals(StudioDeliveryFreshnessReason.EDA_NEWER_REVISION, stale.reason)

        val olderBytes = StudioDeliveryTestFixtures.buildEdaEnvelope(project, "电源板 / Power \"A\"", 6L, "4k7")
        val older = StudioDeliveryFreshness.evaluate(target, inspector.inspectSourceFile(writeTemp("Source-v6.floeeda", olderBytes), "Source-v6.floeeda"))
        assertEquals(StudioDeliveryFreshnessStatus.UNVERIFIABLE, older.status)
        assertEquals(StudioDeliveryFreshnessReason.EDA_OLDER_SOURCE, older.reason)

        val sameCounterBytes = StudioDeliveryTestFixtures.buildEdaEnvelope(project, "电源板 / Power \"A\"", 7L, "22k")
        val sameCounter = StudioDeliveryFreshness.evaluate(target, inspector.inspectSourceFile(writeTemp("Source-fork.floeeda", sameCounterBytes), "Source-fork.floeeda"))
        assertEquals(StudioDeliveryFreshnessStatus.UNVERIFIABLE, sameCounter.status)
        assertEquals(StudioDeliveryFreshnessReason.EDA_SAME_COUNTER_DIFFERENT_CONTENT, sameCounter.reason)

        val foreign = StudioDeliveryTestFixtures.buildEdaEnvelope(UUID.randomUUID().toString(), "Other", 9L)
        assertEquals(
            StudioDeliveryFreshnessStatus.UNVERIFIABLE,
            StudioDeliveryFreshness.evaluate(target, inspector.inspectSourceFile(writeTemp("Other.floeeda", foreign), "Other.floeeda")).status,
        )
    }

    @Test
    fun plainCadZipWithoutContentDigestIsUnverifiableAgainstSourceFile() {
        val project = StudioDeliveryTestFixtures.projectId()
        val rev = StudioDeliveryTestFixtures.revision("cad-zip")
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.CAD)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("Bracket", project, rev, false, files, pdf)
        val zipBatch = store.importZip(
            StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "Bracket.zip"), manifest, pdf, files),
            "Bracket.zip",
        ).batch
        val floework = writeTemp(
            "Source.floework",
            StudioDeliveryTestFixtures.buildFloework(
                File(root, "tmp.floework"), project, "Bracket", "cad3D",
                StudioDeliveryTestFixtures.cadPackageEntries(8.0, null),
            ).readBytes(),
        )
        val target = inspector.inspectBatch(zipBatch).target!!
        val source = inspector.inspectSourceFile(floework, "Source.floework")
        val result = StudioDeliveryFreshness.evaluate(target, source)
        assertEquals(StudioDeliveryFreshnessStatus.UNVERIFIABLE, result.status)
        assertTrue(store.verifiedMemberFile(zipBatch.id, zipBatch.reportMember!!).isFile)
    }

    @Test
    fun embeddedCadPackageVerifiesCommittedDigestAndDetectsStaleStoreRevision() {
        val project = StudioDeliveryTestFixtures.projectId()
        val v1Entries = StudioDeliveryTestFixtures.cadPackageEntries(8.0, null, storeRevision = 1)
        val v2Entries = StudioDeliveryTestFixtures.cadPackageEntries(14.0, 2.0, storeRevision = 2)
        val v1 = importPortableBatch(project, "c1", v1Entries, dateMillis = 1_000L)
        val v2 = importPortableBatch(project, "c2", v2Entries, dateMillis = 2_000L)

        val t1 = inspector.inspectBatch(v1).target!!
        val t2 = inspector.inspectBatch(v2).target!!
        assertEquals(1, t1.cadStoreRevision)
        assertEquals(2, t2.cadStoreRevision)
        assertEquals(StudioDeliveryFreshnessStatus.CONSISTENT, StudioDeliveryFreshness.evaluate(t2, inspector.inspectBatch(v2).ownSource).status)

        val v2File = store.verifiedMemberFile(v2.id, StudioDeliveryMember(StudioDeliveryMemberKind.SNAPSHOT, "Source.floework", v2.snapshot!!.bytes, v2.snapshot.sha256))
        val v2Source = inspector.inspectSourceFile(v2File, "Source-v2.floework")
        val stale = StudioDeliveryFreshness.evaluate(t1, v2Source)
        assertEquals(StudioDeliveryFreshnessStatus.STALE, stale.status)
        assertEquals(StudioDeliveryFreshnessReason.CAD_NEWER_STORE_REVISION, stale.reason)

        // Tampered CAD content digest inside manifest.json is refused.
        val badEntries = v1Entries + ("Document.floecad/manifest.json" to v1Entries["Document.floecad/manifest.json"]!!
            .toString(Charsets.UTF_8).replace("\"revision\":1", "\"revision\":2").toByteArray())
        // Revision alone does not alter contentSHA256, so bumping revision is valid; corrupting document bytes is not.
        val corruptEntries = badEntries + ("Document.floecad/document.json" to v1Entries["Document.floecad/document.json"]!!
            .toString(Charsets.UTF_8).replace("\"distance\":8.0", "\"distance\":9.0").toByteArray())
        val corrupt = StudioDeliveryTestFixtures.buildFloework(File(root, "corrupt.floework"), project, "Part", "cad3D", corruptEntries)
        assertEquals(StudioDeliveryProblem.SNAPSHOT_INVALID, expectError { inspector.inspectSourceFile(corrupt, "corrupt.floework") }.problem)
    }

    // ------------------------------------------------------------------
    // 3. Cross-version independent restore + controller integration
    // ------------------------------------------------------------------

    @Test
    fun crossVersionPcbRestoresAreIndependentRealProjectsAndNeverOverwriteOriginals() {
        val project = StudioDeliveryRealEda437Vector.PROJECT_ID
        val v7Bytes = StudioDeliveryRealEda437Vector.envelopeJson.toByteArray()
        val v8Bytes = StudioDeliveryTestFixtures.buildEdaEnvelope(project, "电源板 / Power \"A\"", 8L, "22k", 2, embedModel = true, includeMissingModel = true)
        val b7 = importPcbBatch(project, "b7", v7Bytes, edaRevision = 7L, dateMillis = 1_000L)
        val b8 = importPcbBatch(project, "b8", v8Bytes, edaRevision = 8L, dateMillis = 2_000L)

        val originalV7 = File(File(File(root, "batches"), b7.id), "snapshot/Source.floeeda").readBytes()
        val originalV8 = File(File(File(root, "batches"), b8.id), "snapshot/Source.floeeda").readBytes()

        // Restore newer v8 first, then older v7 (cross-version restore).
        val copy8 = store.restoreSnapshot(b8.id, title = "Power v8 Copy")
        val copy7 = store.restoreSnapshot(b7.id, title = "Power v7 Copy")

        assertNotEquals(copy7.id, copy8.id)
        assertNotEquals(project, copy7.id)
        assertNotEquals(project, copy8.id)
        assertTrue(copy7.hasVerifiedLineage && copy8.hasVerifiedLineage)
        assertEquals(7L, copy7.edaRevision)
        assertEquals(8L, copy8.edaRevision)

        // Electronics/project.json is a real bare EDAProject bound to the NEW copy ID, not an envelope.
        val project7File = store.restoredContentFile(copy7.id, "Electronics/project.json")
        val project7 = StudioDeliveryJson.parseSnapshotObject(project7File.readBytes())
        assertNull(project7["format"])
        assertEquals(copy7.id.uppercase(), (project7["id"] as JsonPrimitive).content)
        assertEquals(0L, (project7["revision"] as JsonPrimitive).content.toLong())
        assertEquals("Power v7 Copy", (project7["title"] as JsonPrimitive).content)

        // Exact original envelope is preserved under Electronics/Imported/Original.floeeda + Import.json.
        assertTrue(
            v7Bytes.contentEquals(store.restoredContentFile(copy7.id, "Electronics/Imported/Original.floeeda").readBytes()),
        )
        assertTrue(
            v8Bytes.contentEquals(store.restoredContentFile(copy8.id, "Electronics/Imported/Original.floeeda").readBytes()),
        )
        val import7 = StudioDeliveryJson.parseSnapshotObject(
            store.restoredContentFile(copy7.id, "Electronics/Imported/Import.json").readBytes(),
        )
        assertEquals(copy7.id.uppercase(), (import7["importedProjectID"] as JsonPrimitive).content)
        assertEquals(project.uppercase(), (import7["sourceProjectID"] as JsonPrimitive).content)

        // Originals and the newer copy are completely untouched after restoring the older version.
        assertTrue(originalV7.contentEquals(File(File(File(root, "batches"), b7.id), "snapshot/Source.floeeda").readBytes()))
        assertTrue(originalV8.contentEquals(File(File(File(root, "batches"), b8.id), "snapshot/Source.floeeda").readBytes()))
        store.verifyAll(b7.id)
        store.verifyAll(b8.id)
        assertEquals(2, store.listRestoredCopies().size)
    }

    @Test
    fun incompleteOrTamperedSnapshotsNeverRestore() {
        val project = StudioDeliveryRealEda437Vector.PROJECT_ID
        val badBytes = StudioDeliveryTestFixtures.buildEdaEnvelope(project, "Bad", 1L).toString(Charsets.UTF_8)
            .replace("\"symbolID\":\"AAAAAAAA-0000-4000-8000-000000000002\"", "\"symbolID\":\"AAAAAAAA-0000-4000-8000-0000000000FF\"")
            .toByteArray()
        val badFile = writeTemp("bad.floeeda", badBytes)
        assertEquals(StudioDeliveryProblem.SNAPSHOT_INVALID, expectError { store.importStandaloneSnapshot(badFile, "bad.floeeda") }.problem)
        assertTrue(store.listBatches().isEmpty())
        assertTrue(store.listRestoredCopies().isEmpty())
    }

    @Test
    fun controllerPublishesLocalFreshnessAndVerifiesPickedSourceWithoutMutatingHistory() = runBlocking {
        val backend = FakeSpaceFilesBackend()
        val service = SafGatewayService(backend)
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val controller = StudioDeliveryController(
            service = service,
            backend = backend,
            store = store,
            scope = scope,
            ioDispatcher = Dispatchers.IO,
            stagingRoot = File(root, "cache"),
            launchNamespace = "test-freshness",
        )
        activeController = controller
        try {
            controller.start()
            awaitState { it.takeIf { state -> state.loaded } }
            val project = StudioDeliveryRealEda437Vector.PROJECT_ID
            val v7Bytes = StudioDeliveryRealEda437Vector.envelopeJson.toByteArray()
            val zipBatch = importPlainPcbZip(project, v7Bytes, edaRevision = 7L)
            controller.refresh()
            awaitState { it.freshness[zipBatch.id] }
            assertEquals(StudioDeliveryFreshnessStatus.UNVERIFIABLE, controller.state.value.freshness[zipBatch.id]?.status)

            // Pick a newer Source.floeeda (rev 8) to check against; history stays at 1 batch / 0 copies.
            val v8Bytes = StudioDeliveryTestFixtures.buildEdaEnvelope(project, "电源板 / Power \"A\"", 8L, "22k")
            val doc = backend.addFile("picked-v8", "Source.floeeda", v8Bytes, "application/json")
            controller.requestSourceCheck(zipBatch.id)
            val pick = awaitState { it.sourceCheckPick }
            controller.onSourceCheckPickerResult(
                pick!!.incarnation,
                doc.ref.uri.uriString,
                SafGrantFlagBits.GRANT_READ or SafGrantFlagBits.PERSISTABLE,
            )
            val checked = awaitState { it.sourceCheckResult }
            assertEquals(StudioDeliveryFreshnessStatus.STALE, checked!!.result.status)
            assertEquals(1, controller.state.value.batches.size)
            assertTrue(controller.state.value.restoredCopies.isEmpty())

            // Picking a different project's source fails closed with FOREIGN_PROJECT.
            controller.dismissSourceCheckResult()
            val foreignDoc = backend.addFile(
                "picked-foreign", "Foreign.floeeda",
                StudioDeliveryTestFixtures.buildEdaEnvelope(UUID.randomUUID().toString(), "Foreign", 9L),
                "application/json",
            )
            controller.requestSourceCheck(zipBatch.id)
            val pick2 = awaitState { it.sourceCheckPick }
            controller.onSourceCheckPickerResult(
                pick2!!.incarnation,
                foreignDoc.ref.uri.uriString,
                SafGrantFlagBits.GRANT_READ,
            )
            val failed = awaitState { it.notice as? StudioDeliveryNotice.Failed }
            assertEquals(StudioDeliveryProblem.FOREIGN_PROJECT, failed!!.problem)
            assertNull(controller.state.value.sourceCheckResult)
            assertEquals(1, controller.state.value.batches.size)
        } finally {
            activeController = null
            controller.close()
            service.close()
            scope.cancel()
        }
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    private fun envelopeWithProject(base: JsonObject, project: JsonObject): ByteArray =
        StudioDeliveryEda.encodeSwiftSortedJson(JsonObject(base.toMutableMap().apply { put("project", project) })).toByteArray()

    private fun buildJsonObjectList(items: List<JsonObject>) = kotlinx.serialization.json.JsonArray(items)

    private fun writeTemp(name: String, bytes: ByteArray): File = File(root, name).apply { writeBytes(bytes) }

    private fun importPlainPcbZip(project: String, edaBytes: ByteArray, edaRevision: Long): StudioDeliveryBatch {
        val rev = StudioDeliveryTestFixtures.revision("pcb-zip-$edaRevision-${edaBytes.size}")
        val production = StudioDeliveryTestFixtures.pcbProductionJson(
            project, edaRevision, StudioDeliveryTestFixtures.edaProjectSha256(edaBytes), draft = false,
        )
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.PCB) + ("PCBProduction.json" to production)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("电源板", project, rev, false, files, pdf)
        return store.importZip(
            StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "pcb-$edaRevision.zip"), manifest, pdf, files),
            "pcb-$edaRevision.zip",
        ).batch
    }

    private fun importPcbBatch(
        project: String,
        seed: String,
        edaBytes: ByteArray,
        edaRevision: Long,
        dateMillis: Long,
    ): StudioDeliveryBatch {
        val rev = StudioDeliveryTestFixtures.revision(seed)
        val production = StudioDeliveryTestFixtures.pcbProductionJson(
            project, edaRevision, StudioDeliveryTestFixtures.edaProjectSha256(edaBytes), draft = false,
        )
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.PCB) + ("PCBProduction.json" to production)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("电源板", project, rev, false, files, pdf)
        val zip = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "$seed.zip"), manifest, pdf, files)
        val snap = writeTemp("$seed.floeeda", edaBytes)
        val folder = StudioDeliveryTestFixtures.buildIpadBatchFolder(
            folder = File(root, "inbox-$seed/$project/${UUID.randomUUID()}"),
            zipFile = zip,
            manifest = manifest,
            files = files,
            area = StudioDeliveryArea.PCB,
            draft = false,
            snapshotFile = snap,
            snapshotKind = "electronics",
        )
        val receiptFile = File(folder, "receipt.json")
        val json = Json.parseToJsonElement(receiptFile.readText()) as JsonObject
        receiptFile.writeText(
            JsonObject(json.toMutableMap().apply {
                put("date", JsonPrimitive(java.time.Instant.ofEpochMilli(1_760_000_000_000L + dateMillis).toString()))
            }).toString(),
        )
        return StudioDeliveryStore(root, clock = { 1_760_000_000_000L + dateMillis }).importIpadBatchFolder(folder).batch
    }

    private fun importPortableBatch(
        project: String,
        seed: String,
        entries: Map<String, ByteArray>,
        dateMillis: Long,
    ): StudioDeliveryBatch {
        val rev = StudioDeliveryTestFixtures.revision(seed)
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.CAD, marker = seed)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("Part", project, rev, false, files, pdf)
        val zip = StudioDeliveryTestFixtures.buildDeliveryZip(File(root, "$seed.zip"), manifest, pdf, files)
        val snap = StudioDeliveryTestFixtures.buildFloework(File(root, "$seed.floework"), project, "Part", "cad3D", entries)
        val folder = StudioDeliveryTestFixtures.buildIpadBatchFolder(
            folder = File(root, "inbox-$seed/$project/${UUID.randomUUID()}"),
            zipFile = zip,
            manifest = manifest,
            files = files,
            area = StudioDeliveryArea.CAD,
            draft = false,
            snapshotFile = snap,
            snapshotKind = "cad3D",
        )
        val receiptFile = File(folder, "receipt.json")
        val json = Json.parseToJsonElement(receiptFile.readText()) as JsonObject
        receiptFile.writeText(
            JsonObject(json.toMutableMap().apply {
                put("date", JsonPrimitive(java.time.Instant.ofEpochMilli(1_760_000_000_000L + dateMillis).toString()))
            }).toString(),
        )
        return StudioDeliveryStore(root, clock = { 1_760_000_000_000L + dateMillis }).importIpadBatchFolder(folder).batch
    }

    private fun expectError(block: () -> Unit): StudioDeliveryException {
        try {
            block()
            fail("expected StudioDeliveryException")
        } catch (e: StudioDeliveryException) {
            return e
        }
        error("unreachable")
    }

    private suspend fun <T> awaitState(selector: (StudioDeliveryUiState) -> T?): T {
        val deadline = System.currentTimeMillis() + 10_000
        while (System.currentTimeMillis() < deadline) {
            selector(controllerStateSnapshot())?.let { return it }
            delay(25L)
        }
        throw AssertionError("timed out waiting for state")
    }

    private var activeController: StudioDeliveryController? = null
    private fun controllerStateSnapshot(): StudioDeliveryUiState =
        activeController?.state?.value ?: error("no active controller")
}
