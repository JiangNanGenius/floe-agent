// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.reporting

/** Only code identifiers and bounded numeric fields can cross the crash-report boundary. */
internal object CrashSummary {
    const val RETENTION = 7L * 24 * 60 * 60 * 1000
    private val symbol = Regex("""(?:com\.floe\.|android\.|androidx\.|java\.|kotlin\.|kotlinx\.|dalvik\.|org\.json\.)[A-Za-z0-9_.$]{1,160}""")
    private val method = Regex("""[A-Za-z0-9_$-]{1,80}|<init>|<clinit>""")

    fun managed(error: Throwable): String = buildString {
        append(error.javaClass.name.takeIf { symbol.matches(it) } ?: "JVM")
        for (frame in error.stackTrace.take(32)) {
            if (length > 2100) break
            if (symbol.matches(frame.className) && method.matches(frame.methodName)) {
                append('\n').append(frame.className).append('.').append(frame.methodName)
                append(':').append(frame.lineNumber.coerceIn(-1, 999999))
            }
        }
    }

    // Never read the original trace, descriptions, stack arguments or tombstone text.
    fun exit(reason: Int, status: Int, importance: Int, pss: Long, rss: Long): String? {
        val kind = when (reason) {
            4 -> "JVM"
            5 -> "native"
            6 -> "ANR"
            else -> return null
        }
        return "process_exit type=$kind status=$status importance=$importance pssKiB=$pss rssKiB=$rss"
    }

    data class Snapshot(val timestamp: Long, val summary: String)

    fun latest(now: Long, managed: Snapshot?, history: List<Snapshot>): Snapshot? {
        val cutoff = now - RETENTION
        val java = managed?.takeIf { it.timestamp in cutoff..now }
        val last = history.filter { it.timestamp in cutoff..now }.maxByOrNull { it.timestamp }
        // ExitInfo is recorded after the handler. Prefer the useful stack for that exit.
        if (last == null || (java != null && (java.timestamp >= last.timestamp ||
            last.summary.startsWith("process_exit type=JVM ") && last.timestamp - java.timestamp <= 5000))) return java
        return last
    }

    fun selected(note: String, selected: Snapshot?, latest: Snapshot?): String {
        if (selected == null) return note
        require(selected == latest && selected.summary.isNotBlank() && selected.summary.length <= 2600) { "fault_changed" }
        return "${selected.summary}\n\n$note"
    }
}
