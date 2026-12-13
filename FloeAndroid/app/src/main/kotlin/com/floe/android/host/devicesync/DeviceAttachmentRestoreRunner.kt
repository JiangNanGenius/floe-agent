// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import java.security.MessageDigest
import java.util.UUID
import kotlinx.coroutines.CancellationException

/**
 * App-owned attachment lane used by [DeviceHistorySyncHost] and
 * [AttachmentTicketSession]. [AndroidNativeDeviceHistoryStore] implements it
 * in production; tests supply an in-memory store without loading JNI.
 */
internal interface DeviceHistoryAttachmentStore {
    suspend fun attachmentOpen(epoch: Long, taskId: UUID, attachmentId: UUID): Long
    suspend fun attachmentRead(ticket: Long, offset: Long, count: Int): ByteArray
    fun attachmentClose(ticket: Long)
    suspend fun pendingAttachments(epoch: Long, taskId: UUID): List<AndroidHostBridgeClient.PendingAttachment>
    suspend fun restoreAttachment(
        epoch: Long,
        taskId: UUID,
        item: AndroidHostBridgeClient.PendingAttachment,
        bytes: ByteArray,
    ): Boolean
}

/**
 * Honest per-pass attachment result. Every item returned by the local pending
 * query lands in exactly one bucket: [restored], [failed] (rejected or failed
 * in this pass), or [deferred] (valid but not attempted because of the item
 * cap, the byte budget, or a mid-phase stop). When [queryFailed] is true the
 * local pending query itself failed, so counts are unknown and a retry is
 * required rather than reporting full success.
 */
internal data class DeviceAttachmentRestoreOutcome(
    val restored: Int = 0,
    val failed: Int = 0,
    val deferred: Int = 0,
    val interrupted: Boolean = false,
    val revoked: Boolean = false,
    val queryFailed: Boolean = false,
) {
    val pending: Int get() = failed + deferred
    val hasUnresolved: Boolean get() = pending > 0 || interrupted || queryFailed
}

/**
 * Pulls and restores the missing original user attachments declared by an
 * imported v2 history archive. Cancellation is never swallowed; already
 * restored items are published through `onRestored` even when a later item
 * fails or the pass is cancelled.
 */
internal class DeviceAttachmentRestoreRunner(
    private val store: DeviceHistoryAttachmentStore,
    private val maximumItems: Int = MAXIMUM_ITEMS,
    private val maximumItemBytes: Int = MAXIMUM_ITEM_BYTES,
    private val totalByteBudget: Long = MAXIMUM_TOTAL_BYTES,
) {
    suspend fun restorePending(
        epoch: Long,
        taskId: UUID,
        ensureActive: () -> Unit,
        pullChunk: suspend (attachmentId: UUID, offset: Int, count: Int) -> ByteArray,
        onRestored: () -> Unit,
        onProgress: (DeviceAttachmentRestoreOutcome) -> Unit = {},
    ): DeviceAttachmentRestoreOutcome {
        val items = try {
            ensureActive()
            store.pendingAttachments(epoch, taskId)
        } catch (cancelled: CancellationException) {
            onProgress(DeviceAttachmentRestoreOutcome(interrupted = true))
            throw cancelled
        } catch (failure: DeviceHistoryLocalFailure) {
            // A retired epoch or local store refusal must not be hidden as a
            // successful receive; propagate it to the host's status mapping.
            throw failure
        } catch (_: Exception) {
            ensureActive()
            val failed = DeviceAttachmentRestoreOutcome(queryFailed = true)
            onProgress(failed)
            return failed
        }

        var restored = 0
        var failed = 0
        var deferred = 0
        var budget = totalByteBudget
        var eligible = 0
        val seen = HashSet<UUID>()

        fun snapshot(interrupted: Boolean = false, revoked: Boolean = false) =
            DeviceAttachmentRestoreOutcome(restored, failed, deferred, interrupted, revoked)

        try {
            for (index in items.indices) {
                val item = items[index]
                try {
                    ensureActive()
                } catch (cancelled: CancellationException) {
                    deferred += items.size - index
                    onProgress(snapshot(interrupted = true))
                    throw cancelled
                }
                val duplicate = !seen.add(item.attachmentID)
                if (duplicate || !isValid(item)) {
                    failed += 1
                    onProgress(snapshot())
                    continue
                }
                if (eligible >= maximumItems) {
                    deferred += 1
                    onProgress(snapshot())
                    continue
                }
                eligible += 1
                if (item.byteCount.toLong() > budget) {
                    // Keep scanning: a smaller later attachment can still fit
                    // the remaining byte budget.
                    deferred += 1
                    onProgress(snapshot())
                    continue
                }
                val result = try {
                    attemptItem(epoch, taskId, item, ensureActive, pullChunk)
                } catch (cancelled: CancellationException) {
                    deferred += items.size - index
                    onProgress(snapshot(interrupted = true))
                    throw cancelled
                }
                when (result) {
                    ItemResult.Restored -> {
                        restored += 1
                        budget -= item.byteCount.toLong()
                        onProgress(snapshot())
                    }
                    ItemResult.Failed -> {
                        failed += 1
                        onProgress(snapshot())
                    }
                    is ItemResult.Stopped -> {
                        deferred += items.size - index
                        val stopped = snapshot(interrupted = true, revoked = result.revoked)
                        onProgress(stopped)
                        return stopped
                    }
                }
            }
            return snapshot()
        } finally {
            if (restored > 0) onRestored()
        }
    }

    private sealed interface ItemResult {
        data object Restored : ItemResult
        data object Failed : ItemResult
        data class Stopped(val revoked: Boolean) : ItemResult
    }

    private suspend fun attemptItem(
        epoch: Long,
        taskId: UUID,
        item: AndroidHostBridgeClient.PendingAttachment,
        ensureActive: () -> Unit,
        pullChunk: suspend (attachmentId: UUID, offset: Int, count: Int) -> ByteArray,
    ): ItemResult {
        val bytes = try {
            assemble(taskId, item, ensureActive, pullChunk)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: DeviceHistorySyncException) {
            if (failure.error == DeviceHistorySyncError.NOT_SHARED ||
                failure.error == DeviceHistorySyncError.DISCONNECTED
            ) {
                return ItemResult.Stopped(revoked = failure.error == DeviceHistorySyncError.NOT_SHARED)
            }
            ensureActive()
            return ItemResult.Failed
        } catch (failure: DeviceHistoryLocalFailure) {
            throw failure
        } catch (_: Exception) {
            ensureActive()
            return ItemResult.Failed
        }
        return try {
            ensureActive()
            if (store.restoreAttachment(epoch, taskId, item, bytes)) {
                ItemResult.Restored
            } else {
                ItemResult.Failed
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: DeviceHistorySyncException) {
            if (failure.error == DeviceHistorySyncError.NOT_SHARED ||
                failure.error == DeviceHistorySyncError.DISCONNECTED
            ) {
                ItemResult.Stopped(revoked = failure.error == DeviceHistorySyncError.NOT_SHARED)
            } else {
                ensureActive()
                ItemResult.Failed
            }
        } catch (failure: DeviceHistoryLocalFailure) {
            throw failure
        } catch (_: Exception) {
            ensureActive()
            ItemResult.Failed
        } finally {
            bytes.fill(0)
        }
    }

    private suspend fun assemble(
        taskId: UUID,
        item: AndroidHostBridgeClient.PendingAttachment,
        ensureActive: () -> Unit,
        pullChunk: suspend (attachmentId: UUID, offset: Int, count: Int) -> ByteArray,
    ): ByteArray {
        val assembled = ByteArray(item.byteCount)
        try {
            var offset = 0
            while (offset < item.byteCount) {
                ensureActive()
                val count = minOf(ATTACHMENT_CHUNK, item.byteCount - offset)
                val chunk = pullChunk(item.attachmentID, offset, count)
                try {
                    if (chunk.size != count) {
                        throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
                    }
                    chunk.copyInto(assembled, destinationOffset = offset)
                    offset += count
                } finally {
                    chunk.fill(0)
                }
            }
            if (sha256(assembled) != item.digest) {
                throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
            }
            return assembled
        } catch (failure: Throwable) {
            assembled.fill(0)
            throw failure
        }
    }

    private fun isValid(item: AndroidHostBridgeClient.PendingAttachment): Boolean =
        item.byteCount in 0..maximumItemBytes && isLowerHexDigest(item.digest)

    companion object {
        /** Per-conversation restore cap for one receive pass (frozen limit). */
        const val MAXIMUM_ITEMS = 512
        /** One attachment never exceeds this many bytes (frozen limit). */
        const val MAXIMUM_ITEM_BYTES = 32 * 1024 * 1024
        /** Total byte budget for one receive pass (frozen limit). */
        const val MAXIMUM_TOTAL_BYTES = 2L shl 30
        /** The wire segment used for attachment reads (384 KiB). */
        const val ATTACHMENT_CHUNK = 384 * 1024

        fun isLowerHexDigest(value: String): Boolean =
            value.length == 64 && value.all { it in '0'..'9' || it in 'a'..'f' }

        fun sha256(bytes: ByteArray): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            val digits = "0123456789abcdef"
            return buildString(digest.size * 2) {
                digest.forEach { byte ->
                    val value = byte.toInt()
                    append(digits[(value ushr 4) and 0x0f])
                    append(digits[value and 0x0f])
                }
            }
        }
    }
}
