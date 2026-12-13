// SPDX-License-Identifier: MPL-2.0
package com.floe.android.core.devicelink

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith

/** Loopback v2 authorization, revocation, v1 fallback and convergence-receipt tests. */
@RunWith(AndroidJUnit4::class)
class DeviceHistorySyncV2Test {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val task = UUID.fromString("70a79f52-6fa4-4b52-9d0c-1c4a9b1d2e3f")
    private val attachment = UUID.fromString("40000000-0000-0000-0000-000000000001")
    private val workspaceScope = "floe.workspace.v1.${"0a".repeat(32)}"

    @Test
    fun attachmentChunksRequireLiveWorkspaceScopeAndKeepV1AfterRevocation() = runBlocking {
        val payload = ByteArray(DeviceWorkspaceManifest.CHUNK_SIZE + 73) { (it % 251).toByte() }
        val fixture = openFixture(this, payload = payload, initiallySharedWorkspace = false)
        try {
            // Conversation shared, workspace share not granted yet.
            fixture.clientSync.receiveFrom(fixture.serverAddress) { session ->
                val catalog = session.catalog()
                assertTrue(catalog.attachmentTransfer)
                assertFalse(catalog.offers.single().workspaceFiles)
                assertNull(catalog.offers.single().attachmentTransfer)
                assertSyncError(DeviceHistorySyncError.NOT_SHARED) {
                    session.attachmentChunk(task, attachment, 0, 16)
                }
                assertSyncError(DeviceHistorySyncError.NOT_SHARED) { session.history(task, 2) }
                assertArrayEquals(V1_BYTES, session.history(task, 1))
            }

            fixture.serverSync.replaceShares(
                mapOf(fixture.clientId to setOf(task)),
                mapOf(fixture.clientId to mapOf(task to workspaceScope)),
                mapOf(fixture.clientId to mapOf(task to 2)),
            )
            fixture.clientSync.receiveFrom(fixture.serverAddress) { session ->
                val catalog = session.catalog()
                assertEquals(true, catalog.offers.single().attachmentTransfer)
                assertEquals(2, catalog.offers.single().workspaceSyncVersion)
                assertArrayEquals(V2_BYTES, session.history(task, 2))
                val first = session.attachmentChunk(task, attachment, 0, DeviceWorkspaceManifest.CHUNK_SIZE)
                val second = session.attachmentChunk(
                    task, attachment, DeviceWorkspaceManifest.CHUNK_SIZE, 73,
                )
                assertArrayEquals(payload, first + second)

                // Revoking the workspace share ends attachment and v2 access
                // on the already-open connection while v1 stays readable.
                fixture.serverSync.replaceShares(mapOf(fixture.clientId to setOf(task)))
                val afterRevoke = session.catalog().offers.single()
                assertFalse(afterRevoke.workspaceFiles)
                assertNull(afterRevoke.attachmentTransfer)
                assertSyncError(DeviceHistorySyncError.NOT_SHARED) {
                    session.attachmentChunk(task, attachment, 0, 1)
                }
                assertSyncError(DeviceHistorySyncError.NOT_SHARED) { session.history(task, 2) }
                assertArrayEquals(V1_BYTES, session.history(task, 1))
            }
        } finally {
            fixture.close()
        }
    }

    @Test
    fun revocationDuringAttachmentReadFailsSegmentWithNotShared() = runBlocking {
        val payload = ByteArray(128) { 7 }
        val fixture = openFixture(this, payload = payload)
        try {
            fixture.onAttachmentRead = {
                fixture.serverSync.replaceShares(mapOf(fixture.clientId to setOf(task)))
            }
            fixture.clientSync.receiveFrom(fixture.serverAddress) { session ->
                assertSyncError(DeviceHistorySyncError.NOT_SHARED) {
                    session.attachmentChunk(task, attachment, 0, 16)
                }
            }
        } finally {
            fixture.close()
        }
    }

    @Test
    fun v2ArchiveChunkAfterWorkspaceRevocationFailsWithNotShared() = runBlocking {
        val fixture = openFixture(this, payload = ByteArray(64) { 3 })
        try {
            fixture.clientLinkConnect { connection ->
                val prepare = DeviceHistorySync.SyncRequest(
                    DeviceHistorySync.Operation.PREPARE, taskID = task, historyVersion = 2,
                )
                val manifest = DeviceHistorySync.decodeReply(connection.request(DeviceHistorySync.encodeRequest(prepare)))
                assertEquals(V2_BYTES.size, manifest.size)
                fixture.serverSync.replaceShares(mapOf(fixture.clientId to setOf(task)))
                val chunk = DeviceHistorySync.SyncRequest(
                    DeviceHistorySync.Operation.CHUNK, taskID = task, offset = 0L,
                )
                assertReplyFailure(
                    connection.request(DeviceHistorySync.encodeRequest(chunk)),
                    DeviceHistorySyncError.NOT_SHARED,
                )
            }
            // A fresh connection still serves the legacy v1 archive.
            assertArrayEquals(V1_BYTES, fixture.clientSync.history(task, fixture.serverAddress))
        } finally {
            fixture.close()
        }
    }

    @Test
    fun copyOnlyShareRejectsRenameDeleteReceiptUntilV2Consent() = runBlocking {
        val fixture = openFixture(this, payload = ByteArray(32) { 1 }, convergenceVersion = null)
        try {
            fixture.clientSync.receiveFrom(fixture.serverAddress) { session ->
                assertSyncError(DeviceHistorySyncError.INVALID_RESPONSE) {
                    session.workspace(
                        task,
                        ConvergingReceiver(retiredKey = "retired.txt"),
                        DeviceWorkspaceConvergence.V2,
                    )
                }
                assertTrue(fixture.confirmedRemovals.isEmpty())
                val receipt = session.workspace(
                    task, ConvergingReceiver(), DeviceWorkspaceConvergence.V1,
                )
                assertEquals(1, receipt.files)
            }
            fixture.serverSync.replaceShares(
                mapOf(fixture.clientId to setOf(task)),
                mapOf(fixture.clientId to mapOf(task to workspaceScope)),
                mapOf(fixture.clientId to mapOf(task to 2)),
            )
            fixture.clientSync.receiveFrom(fixture.serverAddress) { session ->
                session.workspace(
                    task, ConvergingReceiver(retiredKey = "retired.txt"), DeviceWorkspaceConvergence.V2,
                )
                assertEquals(listOf("retired.txt"), fixture.confirmedRemovals)
            }
        } finally {
            fixture.close()
        }
    }

    @Test
    fun revocationDuringWorkspaceConfirmReturnsNotShared() = runBlocking {
        val fixture = openFixture(this, payload = ByteArray(32) { 1 })
        try {
            fixture.onConfirm = {
                fixture.serverSync.replaceShares(mapOf(fixture.clientId to setOf(task)))
            }
            fixture.clientSync.receiveFrom(fixture.serverAddress) { session ->
                assertSyncError(DeviceHistorySyncError.NOT_SHARED) {
                    session.workspace(task, ConvergingReceiver(), DeviceWorkspaceConvergence.V1)
                }
            }
        } finally {
            fixture.close()
        }
    }

    @Test
    fun attachmentFileValidatesRangeAndRejectsForeignFields() = runBlocking {
        val fixture = openFixture(this, payload = ByteArray(64) { 5 })
        try {
            fixture.clientLinkConnect { connection ->
                suspend fun expectInvalid(request: DeviceHistorySync.SyncRequest) {
                    assertReplyFailure(
                        connection.request(DeviceHistorySync.encodeRequest(request)),
                        DeviceHistorySyncError.INVALID_RESPONSE,
                    )
                }
                expectInvalid(DeviceHistorySync.SyncRequest(
                    DeviceHistorySync.Operation.ATTACHMENT_FILE, taskID = task,
                    attachmentID = attachment, offset = -1L, count = 4,
                ))
                expectInvalid(DeviceHistorySync.SyncRequest(
                    DeviceHistorySync.Operation.ATTACHMENT_FILE, taskID = task,
                    attachmentID = attachment, offset = 0L, count = 0,
                ))
                expectInvalid(DeviceHistorySync.SyncRequest(
                    DeviceHistorySync.Operation.ATTACHMENT_FILE, taskID = task,
                    attachmentID = attachment, offset = 0L, count = DeviceWorkspaceManifest.CHUNK_SIZE + 1,
                ))
                expectInvalid(DeviceHistorySync.SyncRequest(
                    DeviceHistorySync.Operation.ATTACHMENT_FILE, taskID = task,
                    attachmentID = attachment, offset = 0L, count = 4, index = 0,
                ))
                expectInvalid(DeviceHistorySync.SyncRequest(
                    DeviceHistorySync.Operation.ATTACHMENT_FILE, taskID = task,
                    attachmentID = attachment, offset = 0L, count = 4, after = "cursor",
                ))
                expectInvalid(DeviceHistorySync.SyncRequest(
                    DeviceHistorySync.Operation.ATTACHMENT_FILE, taskID = task,
                    attachmentID = attachment, offset = 0L, count = 4, historyVersion = 2,
                ))
            }
        } finally {
            fixture.close()
        }
    }

    @Test
    fun missingAttachmentAuthorityAdvertisesNothingAndRefusesV2() = runBlocking {
        val fixture = openFixture(this, payload = ByteArray(16), withAttachmentSource = false)
        try {
            val catalog = fixture.clientSync.catalog(fixture.serverAddress)
            assertFalse(catalog.attachmentTransfer)
            assertNull(catalog.offers.single().attachmentTransfer)
            fixture.clientSync.receiveFrom(fixture.serverAddress) { session ->
                assertSyncError(DeviceHistorySyncError.NOT_SHARED) { session.history(task, 2) }
                assertSyncError(DeviceHistorySyncError.UNSUPPORTED_VERSION) {
                    session.attachmentChunk(task, attachment, 0, 1)
                }
                assertArrayEquals(V1_BYTES, session.history(task, 1))
            }
        } finally {
            fixture.close()
        }
    }

    private suspend fun openFixture(
        coroutineScope: CoroutineScope,
        payload: ByteArray,
        convergenceVersion: Int? = 2,
        withAttachmentSource: Boolean = true,
        initiallySharedWorkspace: Boolean = true,
    ): Fixture {
        val serverIdentity = FloeDeviceLinkIdentity.generate()
        val clientIdentity = FloeDeviceLinkIdentity.generate()
        val clientId: String = clientIdentity.endpointId
        val serverLink = FloeDeviceLink.bind(
            context, serverIdentity, setOf(clientId), FloeDeviceLinkRelay.DISABLED, "127.0.0.1:0",
        )
        val clientLink = FloeDeviceLink.bind(
            context, clientIdentity, setOf(serverIdentity.endpointId),
            FloeDeviceLinkRelay.DISABLED, "127.0.0.1:0",
        )
        return Fixture(coroutineScope, payload, convergenceVersion, withAttachmentSource,
            initiallySharedWorkspace, clientId, serverLink, clientLink, serverIdentity)
    }

    private inner class Fixture(
        coroutineScope: CoroutineScope,
        payload: ByteArray,
        convergenceVersion: Int?,
        withAttachmentSource: Boolean,
        initiallySharedWorkspace: Boolean,
        val clientId: String,
        private val serverLink: FloeDeviceLink,
        private val clientLink: FloeDeviceLink,
        serverIdentity: FloeDeviceLinkIdentity,
    ) {
        val serverAddress = FloeDeviceLinkAddress(
            serverIdentity.endpointId,
            directAddresses = listOf("127.0.0.1:${serverLink.listeningPort}"),
        )
        private val workspaceLive = AtomicBoolean(true)
        var onAttachmentRead: (suspend () -> Unit)? = null
        var onConfirm: (suspend () -> Unit)? = null
        val confirmedRemovals = mutableListOf<String>()

        private val workspaceSource = object : DeviceWorkspaceSource {
            override suspend fun available(peer: String, task: UUID): Boolean =
                workspaceLive.get() && peer == clientId && task == this@DeviceHistorySyncV2Test.task

            override suspend fun shareScope(peer: String, task: UUID): String {
                if (!available(peer, task)) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
                return workspaceScope
            }

            override suspend fun prepare(peer: String, task: UUID): DeviceWorkspaceSnapshot {
                shareScope(peer, task)
                return object : DeviceWorkspaceSnapshot {
                    override val entries = listOf(
                        DeviceWorkspaceEntry("docs/a.txt", DeviceWorkspaceEntry.Kind.FILE, 4, DIGEST_ABCD),
                    )
                    override suspend fun checkPermission() {
                        shareScope(peer, task)
                    }
                    override suspend fun read(index: Int, offset: Long, length: Int): ByteArray {
                        shareScope(peer, task)
                        return "abcd".encodeToByteArray().copyOfRange(offset.toInt(), offset.toInt() + length)
                    }
                    override suspend fun confirm(
                        indexes: List<Int>, removals: List<String>, renames: List<DeviceWorkspaceMove>,
                    ) {
                        onConfirm?.invoke()
                        shareScope(peer, task)
                        confirmedRemovals += removals
                    }
                    override fun close() = Unit
                }
            }
        }

        private val historySource = object : DeviceHistoryPagedSource {
            override suspend fun offers(allowed: Set<UUID>): List<DeviceHistoryOffer> =
                if (task in allowed) listOf(DeviceHistoryOffer(task, "v2 fixture")) else emptyList()
            override suspend fun export(taskId: UUID, version: Int): ByteArray =
                (if (version == 2) V2_BYTES else V1_BYTES).copyOf()
            override suspend fun historyPage(
                taskId: UUID, after: String?, through: Long?, version: Int,
            ): DeviceHistoryPage = DeviceHistoryPage(
                bytes = export(taskId, version), nextCursor = "end-$version", through = 2L, hasMore = false,
            )
        }

        private val attachmentSource: DeviceHistoryAttachmentSource? = if (withAttachmentSource) {
            object : DeviceHistoryAttachmentSource {
                override suspend fun attachment(
                    taskId: UUID, attachmentId: UUID, offset: Long, count: Int,
                ): ByteArray {
                    if (attachmentId != attachment || offset < 0 || offset + count > payload.size) {
                        throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
                    }
                    onAttachmentRead?.invoke()
                    return payload.copyOfRange(offset.toInt(), offset.toInt() + count)
                }
            }
        } else {
            null
        }

        val serverSync = DeviceHistorySync(
            serverLink,
            mapOf(clientId to setOf(task)),
            historySource,
            workspaceSource,
            attachmentSource,
            initialWorkspaceShares = if (initiallySharedWorkspace) {
                mapOf(clientId to mapOf(task to workspaceScope))
            } else {
                emptyMap()
            },
            initialWorkspaceVersions = if (initiallySharedWorkspace) {
                convergenceVersion?.let { mapOf(clientId to mapOf(task to it)) }.orEmpty()
            } else {
                emptyMap()
            },
        )
        val clientSync = DeviceHistorySync(clientLink, emptyMap(), historySource)

        init {
            serverSync.start(coroutineScope)
            clientSync.start(coroutineScope)
        }

        suspend fun clientLinkConnect(block: suspend (FloeDeviceLinkConnection) -> Unit) {
            clientLink.connect(serverAddress).use { block(it) }
        }

        suspend fun close() {
            clientSync.stop()
            serverSync.stop()
        }
    }

    private class ConvergingReceiver(
        private val retiredKey: String? = null,
    ) : DeviceWorkspaceReceiver {
        override suspend fun accept(
            entry: DeviceWorkspaceEntry, download: DeviceWorkspaceDownload?,
        ): DeviceWorkspaceReceiver.Result {
            if (entry.kind == DeviceWorkspaceEntry.Kind.DIRECTORY) return DeviceWorkspaceReceiver.Result.DIRECTORY
            download?.to { bytes -> assertArrayEquals("abcd".encodeToByteArray(), bytes) }
            return DeviceWorkspaceReceiver.Result.AGREED
        }

        override suspend fun confirmed(entries: List<DeviceWorkspaceEntry>) = Unit

        override suspend fun baseline(): Map<String, DeviceWorkspaceBaseline> =
            retiredKey?.let { mapOf(it to DeviceWorkspaceBaseline(RETIRED_DIGEST, "retired.txt")) }.orEmpty()

        override suspend fun convergeTrash(key: String, digest: String, pathHint: String?): Boolean = true
    }

    private suspend fun assertSyncError(error: DeviceHistorySyncError, block: suspend () -> Unit) {
        try {
            block()
            fail("Expected $error")
        } catch (failure: DeviceHistorySyncException) {
            assertEquals(error, failure.error)
        }
    }

    private fun assertReplyFailure(payload: ByteArray, error: DeviceHistorySyncError) {
        try {
            DeviceHistorySync.decodeReply(payload)
            fail("Expected $error")
        } catch (failure: DeviceHistorySyncException) {
            assertEquals(error, failure.error)
        }
    }

    private companion object {
        val V1_BYTES = "v1-history".encodeToByteArray()
        val V2_BYTES = "v2-history-with-tools".encodeToByteArray()
        val DIGEST_ABCD = DeviceWorkspaceManifest.digest("abcd".encodeToByteArray())
        val RETIRED_DIGEST = "11".repeat(32)
    }
}
