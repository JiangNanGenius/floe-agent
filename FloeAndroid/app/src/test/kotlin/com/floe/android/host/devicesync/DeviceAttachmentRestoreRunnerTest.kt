// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** Deterministic JVM coverage for the v2 attachment restore pass. */
class DeviceAttachmentRestoreRunnerTest {
    private val epoch = 7L
    private val task = UUID.fromString("10000000-0000-0000-0000-000000000001")
    private val message = UUID.fromString("20000000-0000-0000-0000-000000000001")

    private fun payload(size: Int, seed: Int = 0): ByteArray =
        ByteArray(size) { ((it * 31 + seed) % 251).toByte() }

    private fun item(
        bytes: ByteArray,
        id: UUID = UUID.randomUUID(),
        byteCount: Int = bytes.size,
        digest: String = DeviceAttachmentRestoreRunner.sha256(bytes),
    ) = AndroidHostBridgeClient.PendingAttachment(id, message, "file", "note.txt", byteCount, digest)

    private open class FakeStore(
        var pending: List<AndroidHostBridgeClient.PendingAttachment> = emptyList(),
        val payloads: MutableMap<UUID, ByteArray> = mutableMapOf(),
    ) : DeviceHistoryAttachmentStore {
        val restored = LinkedHashMap<UUID, ByteArray>()
        val pulled = mutableListOf<UUID>()
        val restoredCallbacks = AtomicInteger()
        var pendingFailure: Exception? = null
        var restoreResult: (AndroidHostBridgeClient.PendingAttachment) -> Boolean = { true }

        override suspend fun attachmentOpen(epoch: Long, taskId: UUID, attachmentId: UUID): Long = 1L
        override suspend fun attachmentRead(ticket: Long, offset: Long, count: Int): ByteArray = ByteArray(count)
        override fun attachmentClose(ticket: Long) = Unit

        override suspend fun pendingAttachments(
            epoch: Long, taskId: UUID,
        ): List<AndroidHostBridgeClient.PendingAttachment> {
            pendingFailure?.let { throw it }
            return pending.filter { it.attachmentID !in restored }
        }

        override suspend fun restoreAttachment(
            epoch: Long,
            taskId: UUID,
            item: AndroidHostBridgeClient.PendingAttachment,
            bytes: ByteArray,
        ): Boolean {
            if (!restoreResult(item)) return false
            restored[item.attachmentID] = bytes.copyOf()
            return true
        }
    }

    private suspend fun runPass(
        store: FakeStore,
        runner: DeviceAttachmentRestoreRunner = DeviceAttachmentRestoreRunner(store),
        ensureActive: () -> Unit = {},
        onProgress: (DeviceAttachmentRestoreOutcome) -> Unit = {},
        pull: (suspend (UUID, Int, Int) -> ByteArray)? = null,
    ): DeviceAttachmentRestoreOutcome = runner.restorePending(
        epoch = epoch,
        taskId = task,
        ensureActive = ensureActive,
        pullChunk = pull ?: { id, offset, count ->
            store.pulled += id
            val bytes = checkNotNull(store.payloads[id]) { "missing payload" }
            bytes.copyOfRange(offset, offset + count)
        },
        onRestored = { store.restoredCallbacks.incrementAndGet() },
        onProgress = onProgress,
    )

    @Test
    fun pendingQueryExceptionIsReportedAsRetryableNotFullSuccess() = runBlocking {
        val store = FakeStore().apply { pendingFailure = IllegalStateException("malformed native reply") }
        val progress = mutableListOf<DeviceAttachmentRestoreOutcome>()
        val outcome = runPass(store, onProgress = { progress += it })
        assertTrue(outcome.queryFailed)
        assertTrue(outcome.hasUnresolved)
        assertEquals(0, outcome.restored)
        assertEquals(0, outcome.pending)
        assertEquals(listOf(outcome), progress)
        assertEquals(0, store.restoredCallbacks.get())
    }

    @Test
    fun pendingQueryLocalStoreFailurePropagates() = runBlocking {
        val store = FakeStore().apply {
            pendingFailure = DeviceHistoryLocalFailure(DeviceHistoryStatus.BUSY_TASK)
        }
        try {
            runPass(store)
            fail("Local store failure must propagate")
        } catch (failure: DeviceHistoryLocalFailure) {
            assertEquals(DeviceHistoryStatus.BUSY_TASK, failure.status)
        }
    }

    @Test
    fun pendingQueryCancellationIsNeverSwallowed() = runBlocking {
        val store = FakeStore().apply { pendingFailure = CancellationException("stop") }
        val progress = mutableListOf<DeviceAttachmentRestoreOutcome>()
        try {
            runPass(store, onProgress = { progress += it })
            fail("Cancellation must propagate")
        } catch (cancelled: CancellationException) {
            assertEquals("stop", cancelled.message)
        }
        assertEquals(1, progress.size)
        assertTrue(progress.single().interrupted)
        assertFalse(progress.single().queryFailed)
    }

    @Test
    fun invalidOversizedNonAsciiAndDuplicateItemsAreCountedFailed() = runBlocking {
        val goodBytes = payload(16, 1)
        val good = item(goodBytes)
        val invalid = listOf(
            item(ByteArray(0), byteCount = -1),
            item(ByteArray(0), byteCount = DeviceAttachmentRestoreRunner.MAXIMUM_ITEM_BYTES + 1),
            item(goodBytes, digest = "A".repeat(64)),
            item(goodBytes, digest = "a".repeat(63)),
            item(goodBytes, digest = "٠".repeat(64)),
            good.copy(), // duplicate attachment ID in one pending batch
        )
        val store = FakeStore(pending = listOf(good) + invalid, payloads = mutableMapOf(good.attachmentID to goodBytes))
        val outcome = runPass(store)
        assertEquals(1, outcome.restored)
        assertEquals(6, outcome.failed)
        assertEquals(0, outcome.deferred)
        assertEquals(invalid.size + 1, outcome.restored + outcome.failed + outcome.deferred)
        assertTrue(outcome.hasUnresolved)
        assertEquals(listOf(good.attachmentID), store.pulled)
        assertEquals(1, store.restoredCallbacks.get())
    }

    @Test
    fun itemCapDefersExcessAndRepeatedPullRestoresOnlyRemaining() = runBlocking {
        val emptyDigest = DeviceAttachmentRestoreRunner.sha256(ByteArray(0))
        val items = List(5) { AndroidHostBridgeClient.PendingAttachment(
            UUID.randomUUID(), message, "file", "empty-$it.txt", 0, emptyDigest,
        ) }
        val store = FakeStore(pending = items)
        val runner = DeviceAttachmentRestoreRunner(store, maximumItems = 3)

        val first = runPass(store, runner)
        assertEquals(3, first.restored)
        assertEquals(0, first.failed)
        assertEquals(2, first.deferred)
        assertEquals(5, first.restored + first.pending)
        assertTrue(first.hasUnresolved)
        assertEquals(1, store.restoredCallbacks.get())

        // Second pull only sees the two still-missing items; the first three
        // are not downloaded or counted again.
        val second = runPass(store, runner)
        assertEquals(2, second.restored)
        assertEquals(0, second.pending)
        assertFalse(second.hasUnresolved)
        assertEquals(5, store.restored.size)
        assertEquals(2, store.restoredCallbacks.get())
    }

    @Test
    fun byteBudgetDefersLargeItemButStillRestoresSmallerLaterItem() = runBlocking {
        val big = payload(80, 1)
        val tooBigForRemainder = payload(50, 2)
        val fits = payload(20, 3)
        val afterFull = payload(1, 4)
        val items = listOf(big, tooBigForRemainder, fits, afterFull).map { item(it) }
        val store = FakeStore(
            pending = items,
            payloads = listOf(big, tooBigForRemainder, fits, afterFull)
                .associateBy { it.size }.let { bySize ->
                    items.associate { it.attachmentID to bySize.getValue(it.byteCount) }.toMutableMap()
                },
        )
        val runner = DeviceAttachmentRestoreRunner(store, totalByteBudget = 100)
        val outcome = runPass(store, runner)
        assertEquals(2, outcome.restored)
        assertEquals(0, outcome.failed)
        assertEquals(2, outcome.deferred)
        assertEquals(4, outcome.restored + outcome.pending)
        assertEquals(listOf(items[0].attachmentID, items[2].attachmentID), store.pulled.toList())
        assertTrue(store.restored.containsKey(items[2].attachmentID))
        assertFalse(store.restored.containsKey(items[1].attachmentID))
    }

    @Test
    fun revocationStopsPullAndCountsCurrentAndRemainingAsDeferred() = runBlocking {
        val items = List(4) { item(payload(8, it)) }
        val store = FakeStore(
            pending = items,
            payloads = items.mapIndexed { index, pending -> pending.attachmentID to payload(8, index) }.toMap(mutableMapOf()),
        )
        val outcome = runPass(store) { id, offset, count ->
            store.pulled += id
            if (id == items[1].attachmentID) {
                throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
            }
            store.payloads.getValue(id).copyOfRange(offset, offset + count)
        }
        assertEquals(1, outcome.restored)
        assertEquals(0, outcome.failed)
        assertEquals(3, outcome.deferred)
        assertEquals(4, outcome.restored + outcome.pending)
        assertTrue(outcome.interrupted)
        assertTrue(outcome.revoked)
        assertEquals(listOf(items[0].attachmentID, items[1].attachmentID), store.pulled.toList())
        assertEquals(1, store.restoredCallbacks.get())
    }

    @Test
    fun disconnectStopsPullWithoutClaimingRevocationOrSuccess() = runBlocking {
        val items = List(3) { item(payload(8, it)) }
        val store = FakeStore(
            pending = items,
            payloads = items.mapIndexed { index, pending -> pending.attachmentID to payload(8, index) }.toMap(mutableMapOf()),
        )
        val outcome = runPass(store) { id, _, _ ->
            store.pulled += id
            throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
        }
        assertEquals(0, outcome.restored)
        assertEquals(0, outcome.failed)
        assertEquals(3, outcome.deferred)
        assertTrue(outcome.interrupted)
        assertFalse(outcome.revoked)
        assertTrue(outcome.hasUnresolved)
        assertEquals(1, store.pulled.size)
        assertEquals(0, store.restoredCallbacks.get())
    }

    @Test
    fun shortOrEmptyChunkFailsItemWithoutStalling() = runBlocking {
        val bytes = payload(10, 5)
        val pending = item(bytes)
        for (badSize in listOf(0, 4)) {
            val store = FakeStore(pending = listOf(pending), payloads = mutableMapOf(pending.attachmentID to bytes))
            val outcome = runPass(store) { _, _, _ -> ByteArray(badSize) }
            assertEquals(0, outcome.restored)
            assertEquals(1, outcome.failed)
            assertEquals(0, outcome.deferred)
            assertFalse(outcome.interrupted)
            assertTrue(store.restored.isEmpty())
        }
    }

    @Test
    fun digestMismatchFailsItemAndNeverBindsStore() = runBlocking {
        val bytes = payload(12, 6)
        val tampered = bytes.copyOf().also { it[0] = (it[0].toInt() xor 1).toByte() }
        val pending = item(bytes)
        val store = FakeStore(pending = listOf(pending), payloads = mutableMapOf(pending.attachmentID to tampered))
        val outcome = runPass(store)
        assertEquals(0, outcome.restored)
        assertEquals(1, outcome.failed)
        assertTrue(store.restored.isEmpty())
        assertEquals(0, store.restoredCallbacks.get())
    }

    @Test
    fun failedRestoreIsRetriedByNextPull() = runBlocking {
        val bytes = payload(12, 7)
        val pending = item(bytes)
        val store = FakeStore(pending = listOf(pending), payloads = mutableMapOf(pending.attachmentID to bytes))
        store.restoreResult = { false }
        val first = runPass(store)
        assertEquals(1, first.failed)
        assertEquals(0, first.restored)
        assertEquals(0, store.restoredCallbacks.get())

        store.restoreResult = { true }
        val second = runPass(store)
        assertEquals(1, second.restored)
        assertEquals(0, second.pending)
        assertFalse(second.hasUnresolved)
        assertArrayEquals(bytes, store.restored.getValue(pending.attachmentID))
    }

    @Test
    fun cancellationMidPullPropagatesAndStillPublishesAlreadyRestoredItems() = runBlocking {
        val items = List(3) { item(payload(8, it)) }
        val store = FakeStore(
            pending = items,
            payloads = items.mapIndexed { index, pending -> pending.attachmentID to payload(8, index) }.toMap(mutableMapOf()),
        )
        val progress = mutableListOf<DeviceAttachmentRestoreOutcome>()
        try {
            runPass(store, onProgress = { progress += it }) { id, offset, count ->
                if (id == items[1].attachmentID) throw CancellationException("user stop")
                store.payloads.getValue(id).copyOfRange(offset, offset + count)
            }
            fail("Cancellation must propagate")
        } catch (cancelled: CancellationException) {
            assertEquals("user stop", cancelled.message)
        }
        assertEquals(1, store.restored.size)
        assertEquals(1, store.restoredCallbacks.get())
        val last = progress.last()
        assertEquals(1, last.restored)
        assertEquals(2, last.deferred)
        assertTrue(last.interrupted)
    }

    @Test
    fun retiredEpochDuringPullAbortsInsteadOfCountingEveryItemFailed() = runBlocking {
        val items = List(4) { item(payload(8, it)) }
        val store = FakeStore(
            pending = items,
            payloads = items.mapIndexed { index, pending -> pending.attachmentID to payload(8, index) }.toMap(mutableMapOf()),
        )
        var live = true
        try {
            runPass(store, ensureActive = { if (!live) error("epoch retired") }) { id, offset, count ->
                store.pulled += id
                if (id == items[1].attachmentID) live = false
                store.payloads.getValue(id).copyOfRange(offset, offset + count)
            }
            fail("Retired epoch must abort the pass")
        } catch (failure: IllegalStateException) {
            assertEquals("epoch retired", failure.message)
        }
        assertEquals(2, store.pulled.size)
        assertEquals(1, store.restored.size)
        assertEquals(1, store.restoredCallbacks.get())
    }

    @Test
    fun multiChunkAssemblyChecksExactSizesAndZeroesChunks() = runBlocking {
        val size = DeviceAttachmentRestoreRunner.ATTACHMENT_CHUNK + 73
        val bytes = payload(size, 9)
        val pending = item(bytes)
        val store = FakeStore(pending = listOf(pending))
        val calls = mutableListOf<Pair<Int, Int>>()
        val handedOut = mutableListOf<ByteArray>()
        val outcome = runPass(store) { _, offset, count ->
            calls += offset to count
            bytes.copyOfRange(offset, offset + count).also { handedOut += it }
        }
        assertEquals(1, outcome.restored)
        assertEquals(
            listOf(0 to DeviceAttachmentRestoreRunner.ATTACHMENT_CHUNK, DeviceAttachmentRestoreRunner.ATTACHMENT_CHUNK to 73),
            calls,
        )
        assertTrue(handedOut.all { chunk -> chunk.all { it == 0.toByte() } })
        assertArrayEquals(bytes, store.restored.getValue(pending.attachmentID))
    }
}
