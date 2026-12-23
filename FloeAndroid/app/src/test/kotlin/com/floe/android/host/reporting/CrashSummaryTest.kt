// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.reporting

import org.junit.Assert.*
import org.junit.Test

class CrashSummaryTest {
    @Test fun onlyCodeLocationsLeaveDevice() {
        val fault = IllegalStateException("do-not-send").apply {
            stackTrace = arrayOf(
                StackTraceElement("com.floe.android.View", "render", "private-path", 42),
                StackTraceElement("unknown.Name", "doNotSend", "private-path", 77),
                StackTraceElement("android.Bad", "secret/path", "file", 1)
            )
        }
        assertEquals("java.lang.IllegalStateException\ncom.floe.android.View.render:42", CrashSummary.managed(fault))
    }

    @Test fun noUnknownOrForceStoppedAndOnlyNewestWithinRetention() {
        for (code in listOf(0, 1, 2, 3, 9, 10, 11, 21)) assertNull(CrashSummary.exit(code, 0, 0, 0, 0))
        fun row(n: Int, time: Long) = CrashSummary.Snapshot(time, CrashSummary.exit(n, 4, 5, 6, 7)!!)
        val jvm = CrashSummary.Snapshot(10, "JVM")
        assertEquals(jvm, CrashSummary.latest(20, jvm, listOf(row(4, 11))))
        assertEquals(row(5, 12), CrashSummary.latest(20, jvm, listOf(row(5, 12), row(4, 11))))
        assertEquals(row(6, 18), CrashSummary.latest(20, jvm, listOf(row(6, 18), row(5, 12))))
        assertNull(CrashSummary.latest(CrashSummary.RETENTION + 30, jvm, listOf(row(5, 12))))
    }

    @Test fun consentCannotCarryToNewerOrMissingRecord() {
        val record = CrashSummary.Snapshot(2, "JVM")
        assertEquals("feedback", CrashSummary.selected("feedback", null, record))
        assertEquals("JVM\n\nfeedback", CrashSummary.selected("feedback", record, record))
        for (replacement in listOf(null, record.copy(timestamp = 3))) {
            assertThrows(IllegalArgumentException::class.java) { CrashSummary.selected("feedback", record, replacement) }
        }
    }
}
