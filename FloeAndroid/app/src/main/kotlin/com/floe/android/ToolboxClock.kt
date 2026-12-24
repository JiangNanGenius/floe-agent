// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.io.*
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.Locale
import java.util.zip.CRC32

/** Work only in elapsed milliseconds. UTC is a fallback when the device has restarted. */
internal data class ToolMoment(val elapsed: Long, val utc: Long, val boot: Int) {
    init { require(elapsed >= 0 && utc >= 0) }
    fun since(start: ToolMoment): Long {
        val continuous = if (boot >= 0 && start.boot >= 0) boot == start.boot
            else kotlin.math.abs((utc - start.utc).toDouble() - (elapsed - start.elapsed)) <= 5000
        return if (continuous && elapsed >= start.elapsed) elapsed - start.elapsed
            else (utc - start.utc).coerceAtLeast(0)
    }
}

internal fun toolboxCsvText(input: String): String {
    val clean = input.map { if (it.isISOControl()) ' ' else it }.joinToString("")
    val first = clean.firstOrNull { !it.isWhitespace() && it.category != CharCategory.FORMAT }
    val guard = if (first != null && first in "=+-@＝＋－＠") "'" else ""
    return "\"" + guard + clean.replace("\"","\"\"") + "\""
}

internal data class ToolTimer(
    val name: String,
    val duration: Long,
    val retained: Long = duration,
    val start: ToolMoment? = null,
) {
    init {
        require(name.isNotBlank() && name.length <= 64 && duration in 1000..359999000L)
        require(retained in 0..duration)
    }
    fun left(now: ToolMoment) = (retained - (start?.let { now.since(it) } ?: 0L)).coerceAtLeast(0L)
    fun toggle(now: ToolMoment): ToolTimer = when {
        left(now) == 0L -> copy(retained = duration, start = now)
        start == null -> copy(start = now)
        else -> copy(retained = left(now), start = null)
    }
}

internal data class ToolClock(
    val accumulated: Long = 0,
    val started: ToolMoment? = null,
    val laps: List<Long> = emptyList(),
    val timers: List<ToolTimer> = emptyList(),
) {
    init {
        require(accumulated in 0..MAX && laps.size <= 200 && timers.size <= 8)
        require(laps.all { it in 0..MAX } && laps.zipWithNext().all { it.first <= it.second })
        if (started == null) require((laps.lastOrNull() ?: 0) <= accumulated)
    }
    fun elapsed(now: ToolMoment): Long {
        val extra = started?.let { now.since(it).coerceAtMost(MAX) } ?: 0
        return (accumulated + extra).coerceIn(laps.lastOrNull() ?: 0L, MAX)
    }
    fun toggle(now: ToolMoment) = if (started == null) copy(started = now)
        else copy(accumulated = elapsed(now), started = null)
    fun split(now: ToolMoment): ToolClock {
        require(started != null && laps.size < 200)
        return copy(laps = laps + elapsed(now))
    }
    fun splitTime(i: Int) = laps[i] - (laps.getOrNull(i-1) ?: 0L)

    fun csv(now: ToolMoment): ByteArray = buildString {
        append("Kind,Name,SplitSeconds,ElapsedSeconds,DurationSeconds,RemainingSeconds,State\r\n")
        append("Stopwatch,,,").append(seconds(elapsed(now))).append(",,,")
        append(if (started == null) "paused" else "running").append("\r\n")
        laps.forEachIndexed { i, value ->
            append("Lap,").append(i + 1).append(',').append(seconds(splitTime(i))).append(',')
                .append(seconds(value)).append(",,,\r\n")
        }
        for (timer in timers) {
            val left = timer.left(now)
            val phase = when {
                left == 0L -> "finished"
                timer.start == null -> "paused"
                else -> "running"
            }
            append("Timer,").append(toolboxCsvText(timer.name)).append(",,,")
                .append(seconds(timer.duration)).append(',').append(seconds(left)).append(',')
                .append(phase).append("\r\n")
        }
    }.encodeToByteArray()

    companion object {
        const val MAX = 366L * 86400000
        fun seconds(ms: Long) = (ms / 1000).toString() + "." + (ms % 1000).toString().padStart(3,'0')
        fun display(ms: Long): String = String.format(Locale.ROOT,"%02d:%02d:%02d.%02d",
            ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000 / 10)
        fun parseDuration(text: String): Long? {
            if (text.length !in 1..8) return null
            val parts = text.split(':')
            if (parts.size !in 1..3 || parts.any { it.length !in 1..2 || !it.all { c -> c in '0'..'9' } }) return null
            val values = parts.map { it.toLong() }
            if (values.drop(1).any { it >= 60 }) return null
            return (values.fold(0L) { a, v -> a * 60 + v } * 1000).takeIf { it > 0 }
        }
    }
}

/** Private app storage, never an imported filename. Compare before writing, including on re-entry. */
internal object ToolClockArchive {
    private const val MAGIC = 0x54434c01
    @Synchronized fun load(file: File): ToolClock {
        if (Files.notExists(file.toPath())) return ToolClock()
        val length = file.length()
        require(length in 16..16384)
        val bytes = ByteArray(length.toInt())
        DataInputStream(file.inputStream()).use {
            it.readFully(bytes)
            require(it.read() == -1)
        }
        return DataInputStream(bytes.inputStream()).use { input ->
            require(input.readInt() == MAGIC)
            require(input.readLong() == CRC32().apply { update(bytes,12,bytes.size - 12) }.value)
            fun stamp() = if (input.readBoolean()) ToolMoment(input.readLong(),input.readLong(),input.readInt()) else null
            val elapsed = input.readLong()
            val start = stamp()
            val laps = List(input.readInt().also { require(it in 0..200) }) { input.readLong() }
            val timers = List(input.readInt().also { require(it in 0..8) }) {
                ToolTimer(input.readUTF(),input.readLong(),input.readLong(),stamp())
            }
            require(input.read() == -1)
            ToolClock(elapsed,start,laps,timers)
        }
    }

    @Synchronized fun commit(file: File, expected: ToolClock, update: ToolClock) {
        check(load(file) == expected)
        val memory = ByteArrayOutputStream()
        DataOutputStream(memory).use { out ->
            fun stamp(time: ToolMoment?) {
                out.writeBoolean(time != null)
                if (time != null) {
                    out.writeLong(time.elapsed)
                    out.writeLong(time.utc)
                    out.writeInt(time.boot)
                }
            }
            out.writeLong(update.accumulated)
            stamp(update.started)
            out.writeInt(update.laps.size)
            update.laps.forEach(out::writeLong)
            out.writeInt(update.timers.size)
            for (timer in update.timers) {
                out.writeUTF(timer.name)
                out.writeLong(timer.duration)
                out.writeLong(timer.retained)
                stamp(timer.start)
            }
        }
        val content = memory.toByteArray()
        val temp = File.createTempFile("clock-", ".part", requireNotNull(file.parentFile))
        try {
            temp.outputStream().use { raw ->
                val out = DataOutputStream(raw)
                out.writeInt(MAGIC)
                out.writeLong(CRC32().apply { update(content) }.value)
                out.write(content)
                raw.fd.sync()
            }
            check(load(temp) == update)
            Files.move(temp.toPath(),file.toPath(),StandardCopyOption.ATOMIC_MOVE,StandardCopyOption.REPLACE_EXISTING)
        } finally {
            temp.delete()
        }
    }
}
