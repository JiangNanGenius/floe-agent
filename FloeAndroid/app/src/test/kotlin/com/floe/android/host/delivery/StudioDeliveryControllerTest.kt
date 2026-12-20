// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import com.floe.android.host.spacefiles.FakeSpaceFilesBackend
import com.floe.android.safgateway.SafGatewayService
import com.floe.android.safgateway.SafGrantFlagBits
import java.io.File
import java.nio.file.Files
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class StudioDeliveryControllerTest {
    private lateinit var root: File
    private lateinit var backend: FakeSpaceFilesBackend
    private lateinit var service: SafGatewayService
    private lateinit var scope: CoroutineScope
    private lateinit var controller: StudioDeliveryController

    @Before
    fun setUp() {
        root = Files.createTempDirectory("delivery-controller-test").toFile()
        backend = FakeSpaceFilesBackend()
        service = SafGatewayService(backend)
        scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        controller = newController()
    }

    @After
    fun tearDown() {
        controller.close()
        service.close()
        scope.cancel()
        root.deleteRecursively()
    }

    private fun newController(): StudioDeliveryController = StudioDeliveryController(
        service = service,
        backend = backend,
        store = StudioDeliveryStore(File(root, "store"), clock = { 1_760_000_000_000L }),
        scope = scope,
        ioDispatcher = Dispatchers.IO,
        stagingRoot = File(root, "cache"),
        launchNamespace = "test-delivery",
    )

    @Test
    fun pickerAndSpaceFilesImportExportAndRestart() = runBlocking {
        val project = StudioDeliveryTestFixtures.projectId()
        val rev = StudioDeliveryTestFixtures.revision("saf")
        val files = StudioDeliveryTestFixtures.sampleFiles(StudioDeliveryArea.PCB)
        val pdf = StudioDeliveryTestFixtures.buildPdf(rev, project, false, "en")
        val manifest = StudioDeliveryTestFixtures.buildManifest("PCB", project, rev, false, files, pdf)
        val zipBytes = StudioDeliveryTestFixtures.buildDeliveryZip(
            File(root, "source.zip"), manifest, pdf, files,
        ).readBytes()

        controller.start()
        awaitState { it.loaded }

        // 1. System OPEN_DOCUMENT picker flow with exact returned flags.
        val doc = backend.addFile("doc-zip", "PCB-delivery.zip", zipBytes, "application/zip")
        controller.requestImport()
        val pick = awaitState { it.pick }
        assertNotNull(pick)
        controller.onPickerResult(
            pick!!.incarnation,
            doc.ref.uri.uriString,
            SafGrantFlagBits.GRANT_READ or SafGrantFlagBits.PERSISTABLE,
        )
        val imported = awaitState { it.notice as? StudioDeliveryNotice.Imported }
        assertEquals(1, controller.state.value.batches.size)
        assertEquals(StudioDeliveryArea.PCB, controller.state.value.batches.single().area)
        assertTrue(backend.takeCalls.contains("READ"))

        // 2. Direct Space → Files row import of a Source.floeeda snapshot.
        val edaProject = StudioDeliveryTestFixtures.projectId()
        val edaBytes = StudioDeliveryTestFixtures.buildEdaEnvelope(edaProject, "Board", 2, "4k7", vias = 1)
        val edaDoc = backend.addFile("doc-eda", "Source.floeeda", edaBytes, "application/json")
        controller.dismissNotice()
        controller.importDocument(edaDoc.ref)
        val restored = awaitState { it.notice as? StudioDeliveryNotice.SnapshotRestored }
        assertEquals(2, controller.state.value.batches.size)
        assertEquals(1, controller.state.value.restoredCopies.size)
        assertEquals("floeeda", controller.state.value.restoredCopies.single().format)

        // 3. Save a copy through ACTION_CREATE_DOCUMENT + destination read-back hash check.
        val batch = controller.state.value.batches.first { it.manifest != null }
        val report = batch.reportMember!!
        controller.requestExport(StudioDeliveryExportSource.Member(batch.id, report))
        val exportPick = awaitState { it.exportPick }
        backend.addFile("created-report", "Report.pdf", ByteArray(0), "application/pdf")
        val createdUri = "${backend.treeUri}/document/created-report"
        controller.dismissNotice()
        controller.onExportPickerResult(
            exportPick!!.incarnation,
            createdUri,
            SafGrantFlagBits.GRANT_READ or SafGrantFlagBits.GRANT_WRITE,
        )
        val exported = awaitState { it.notice as? StudioDeliveryNotice.Exported }
        assertTrue("destination read-back must be verified", exported!!.readbackVerified)
        assertEquals(pdf.toList(), backend.content[createdUri]!!.toList())

        // 4. Revoked grant fails closed without adding a batch.
        controller.dismissNotice()
        backend.probeGranted = false
        val badDoc = backend.addFile("doc-bad", "broken.zip", zipBytes.copyOf(20), "application/zip")
        controller.importDocument(badDoc.ref)
        val failed = awaitState { it.notice as? StudioDeliveryNotice.Failed }
        assertEquals(StudioDeliveryProblem.GRANT_REVOKED, failed!!.problem)
        assertEquals(2, controller.state.value.batches.size)
        backend.probeGranted = true

        // 5. Controller restart over the same store reloads history and restored copies.
        controller.close()
        controller = newController()
        controller.start()
        awaitState { it.loaded && it.batches.size == 2 && it.restoredCopies.size == 1 }
        assertTrue(controller.state.value.batches.all { it.manifest == null || it.manifest.schema == 1 })
    }

    @Test
    fun corruptProviderZipPublishesFailureAndKeepsHistoryClean() = runBlocking {
        controller.start()
        awaitState { it.loaded }
        val doc = backend.addFile("doc-corrupt", "corrupt.zip", byteArrayOf(80, 75, 3, 4, 0), "application/zip")
        controller.importDocument(doc.ref)
        val failed = awaitState { it.notice as? StudioDeliveryNotice.Failed }
        assertEquals(StudioDeliveryProblem.INVALID_ZIP, failed!!.problem)
        assertTrue(controller.state.value.batches.isEmpty())
    }

    private suspend fun <T> awaitState(
        timeoutMillis: Long = 10_000,
        selector: (StudioDeliveryUiState) -> T?,
    ): T {
        val deadline = System.currentTimeMillis() + timeoutMillis
        while (System.currentTimeMillis() < deadline) {
            val value = selector(controller.state.value)
            if (value != null) return value
            kotlinx.coroutines.delay(25L)
        }
        throw AssertionError("timed out waiting for controller state; last=${controller.state.value}")
    }
}
