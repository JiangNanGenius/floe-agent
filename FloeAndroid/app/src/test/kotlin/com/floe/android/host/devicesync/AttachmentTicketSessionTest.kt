// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class AttachmentTicketSessionTest {
    private val epoch = 3L
    private val taskA = UUID.fromString("10000000-0000-0000-0000-00000000000a")
    private val taskB = UUID.fromString("10000000-0000-0000-0000-00000000000b")
    private val attachmentA = UUID.fromString("40000000-0000-0000-0000-00000000000a")
    private val attachmentB = UUID.fromString("40000000-0000-0000-0000-00000000000b")

    private class TicketStore : DeviceHistoryAttachmentStore {
        private val lock = Any()
        private val next = AtomicLong(10)
        private val live = HashMap<Long, Pair<UUID, UUID>>()
        var opens = 0
            private set
        var closes = 0
            private set
        var failNextRead: DeviceHistorySyncException? = null

        fun liveCount(): Int = synchronized(lock) { live.size }

        override suspend fun attachmentOpen(epoch: Long, taskId: UUID, attachmentId: UUID): Long =
            synchronized(lock) {
                opens += 1
                val ticket = next.incrementAndGet()
                live[ticket] = taskId to attachmentId
                ticket
            }

        override suspend fun attachmentRead(ticket: Long, offset: Long, count: Int): ByteArray {
            val owner = synchronized(lock) { live[ticket] }
                ?: throw AssertionError("read on closed/unknown ticket $ticket")
            // Widen the interleaving window so a concurrent peer switching the
            // single-slot cache would close this ticket mid-read if unguarded.
            delay(15)
            synchronized(lock) {
                if (live[ticket] != owner) throw AssertionError("ticket $ticket closed during read")
                failNextRead?.let {
                    failNextRead = null
                    throw it
                }
            }
            return ByteArray(count) { (ticket % 256).toByte() }
        }

        override fun attachmentClose(ticket: Long) {
            synchronized(lock) {
                if (live.remove(ticket) != null) closes += 1
            }
        }

        override suspend fun pendingAttachments(
            epoch: Long, taskId: UUID,
        ): List<AndroidHostBridgeClient.PendingAttachment> = emptyList()

        override suspend fun restoreAttachment(
            epoch: Long, taskId: UUID, item: AndroidHostBridgeClient.PendingAttachment, bytes: ByteArray,
        ): Boolean = false
    }

    @Test
    fun concurrentPeersNeverCloseTicketUnderActiveRead() = runBlocking {
        val store = TicketStore()
        val session = AttachmentTicketSession(store, epoch)
        try {
            coroutineScope {
                (0 until 12).map { index ->
                    async(Dispatchers.Default) {
                        val useA = index % 2 == 0
                        val task = if (useA) taskA else taskB
                        val attachment = if (useA) attachmentA else attachmentB
                        val bytes = session.read(task, attachment, 0, 32)
                        assertEquals(32, bytes.size)
                        // Every byte of a segment must come from one live
                        // ticket, never a ticket closed by another peer.
                        assertTrue(bytes.all { it == bytes[0] })
                        assertTrue(bytes[0].toInt() in 11..22)
                    }
                }.awaitAll()
            }
        } finally {
            session.close()
        }
        assertEquals(0, store.liveCount())
        assertEquals(store.opens, store.closes)
    }

    @Test
    fun failedReadDropsAndClosesTicketSoNextReadReopens() = runBlocking {
        val store = TicketStore()
        val session = AttachmentTicketSession(store, epoch)
        store.failNextRead = DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
        try {
            session.read(taskA, attachmentA, 0, 16)
            fail("Expected notShared")
        } catch (failure: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.NOT_SHARED, failure.error)
        }
        assertEquals(0, store.liveCount())
        assertEquals(1, store.closes)

        val bytes = session.read(taskA, attachmentA, 0, 16)
        assertEquals(16, bytes.size)
        assertEquals(2, store.opens)
        session.close()
        assertEquals(store.opens, store.closes)
    }

    @Test
    fun sameAttachmentReusesTicketAndSwitchClosesPrevious() = runBlocking {
        val store = TicketStore()
        val session = AttachmentTicketSession(store, epoch)
        session.read(taskA, attachmentA, 0, 8)
        session.read(taskA, attachmentA, 8, 8)
        assertEquals(1, store.opens)
        session.read(taskB, attachmentB, 0, 8)
        assertEquals(2, store.opens)
        assertEquals(1, store.closes)
        session.close()
        assertEquals(2, store.closes)
    }

    @Test
    fun closeFencesFurtherReads() = runBlocking {
        val store = TicketStore()
        val session = AttachmentTicketSession(store, epoch)
        session.read(taskA, attachmentA, 0, 8)
        session.close()
        try {
            session.read(taskA, attachmentA, 0, 8)
            fail("Closed session must refuse reads")
        } catch (failure: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.DISCONNECTED, failure.error)
        }
        assertEquals(1, store.opens)
        assertEquals(1, store.closes)
    }

    @Test
    fun invalidSegmentRangeRejectedBeforeOpening() = runBlocking {
        val store = TicketStore()
        val session = AttachmentTicketSession(store, epoch)
        for (range in listOf(-1L to 8, 0L to 0, 0L to (384 * 1024 + 1))) {
            try {
                session.read(taskA, attachmentA, range.first, range.second)
                fail("Expected invalidResponse for $range")
            } catch (failure: DeviceHistorySyncException) {
                assertEquals(DeviceHistorySyncError.INVALID_RESPONSE, failure.error)
            }
        }
        assertEquals(0, store.opens)
        assertTrue(store.liveCount() == 0)
    }
}
