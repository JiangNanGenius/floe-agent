// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

/**
 * Coalesces high-frequency per-item progress emissions during attachment
 * restore so a 512-item pass does not recompose the settings UI on every item.
 *
 * Authorization loss (revocation), interruption, and query failures always
 * publish immediately, and [flush] guarantees the terminal pass outcome is
 * published before the pipeline advances to the next stage.
 */
internal class DeviceProgressRefreshGate(
    private val minIntervalMillis: Long = DEFAULT_INTERVAL_MILLIS,
    private val nowMillis: () -> Long = { System.nanoTime() / NANOS_PER_MILLI },
    private val emit: (DeviceAttachmentRestoreOutcome) -> Unit,
) {
    private var lastEmittedAt: Long? = null
    private var lastEmitted: DeviceAttachmentRestoreOutcome? = null

    fun onProgress(outcome: DeviceAttachmentRestoreOutcome) {
        val now = nowMillis()
        val previousAt = lastEmittedAt
        val urgent = outcome.revoked || outcome.interrupted || outcome.queryFailed
        if (urgent || previousAt == null || now - previousAt >= minIntervalMillis) {
            lastEmittedAt = now
            lastEmitted = outcome
            emit(outcome)
        }
    }

    fun flush(outcome: DeviceAttachmentRestoreOutcome) {
        if (outcome != lastEmitted) {
            lastEmittedAt = nowMillis()
            lastEmitted = outcome
            emit(outcome)
        }
    }

    companion object {
        const val DEFAULT_INTERVAL_MILLIS = 100L
        private const val NANOS_PER_MILLI = 1_000_000L
    }
}
