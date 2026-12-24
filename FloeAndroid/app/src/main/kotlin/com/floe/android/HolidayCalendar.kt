// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.time.Duration
import java.time.Instant
import java.time.LocalDate
import java.time.MonthDay
import java.time.ZoneId
import java.time.format.DateTimeFormatter

/** The shared table has already resolved lunar dates, leap months and conflicts. */
internal class HolidayCalendar(dates: String, fixed: String) {
    private val days = parse(dates, 8) { LocalDate.parse(it, DateTimeFormatter.BASIC_ISO_DATE) }
    private val annual = parse(fixed, 4) { MonthDay.of(it.take(2).toInt(), it.takeLast(2).toInt()) }
    private val years = days.keys.first().year..days.keys.last().year

    init {
        require(years.last - years.first < 500)
        require(years.all { year -> annual.keys.all { date -> date.atYear(year) in days } })
    }

    fun index(date: LocalDate): Int? =
        if (date.year in years) days[date] else annual[MonthDay.from(date)]

    private fun <K> parse(data: String, width: Int, key: (String) -> K): Map<K, Int> {
        require(data.length in 1..65536 && data.endsWith('\n'))
        val entries = linkedMapOf<K, Int>()
        var previous = ""
        for (row in data.dropLast(1).split('\n')) {
            require(row.length in (width + 2)..(width + 3) && row[width] == ',')
            val digits = row.take(width)
            require(digits.all { it in '0'..'9' } && digits > previous)
            previous = digits
            val tile = row.substring(width + 1)
            val index = tile.toInt()
            require(index in 0..24 && tile == index.toString())
            entries[key(digits)] = index
        }
        return entries
    }
}

internal data class HolidayDay(val date: LocalDate, val untilMidnightMillis: Long) {
    companion object {
        fun at(now: Instant, zone: ZoneId): HolidayDay {
            val date = now.atZone(zone).toLocalDate()
            val next = date.plusDays(1).atStartOfDay(zone).toInstant()
            return HolidayDay(date, Duration.between(now, next).toMillis().coerceAtLeast(1L))
        }
    }
}

internal data class HolidayEffect(val date: LocalDate, val index: Int) {
    val tileX get() = (index % 5) * 128
    val tileY get() = (index / 5) * 128
    fun canPlay(motionEnabled: Boolean) = index != 7 && motionEnabled
}

internal const val HOLIDAY_DURATION_NS = 1_080_000_000L

/** A single damped gesture. Lift is expressed as a fraction of tile height. */
internal data class HolidayPose(val degrees: Float = 0f, val lift: Float = 0f)

internal fun HolidayEffect.pose(elapsedNanos: Long): HolidayPose {
    if (index == 7 || elapsedNanos !in 1 until HOLIDAY_DURATION_NS) return HolidayPose()
    val t = elapsedNanos.toDouble() / HOLIDAY_DURATION_NS
    return scenePose(when (index) {
        5, 11, 22 -> "pulse"
        12, 15 -> "drift"
        else -> "sway"
    }, t.toFloat())
}

internal fun scenePose(motion: String, progress: Float): HolidayPose {
    if (motion == "none" || progress <= 0f || progress >= 1f) return HolidayPose()
    val t = progress.toDouble()
    val wave = kotlin.math.sin(Math.PI * t)
    return when (motion) {
        "pulse" -> {
            val hop = kotlin.math.sin(2 * Math.PI * t)
            HolidayPose(lift = (0.14 * hop * hop * (1 - t)).toFloat())
        }
        "drift" -> HolidayPose(lift = (0.085 * wave * wave).toFloat())
        else -> HolidayPose(degrees = (13 * kotlin.math.sin(4 * Math.PI * t) * (1 - t) * (1 - t)).toFloat())
    }
}
