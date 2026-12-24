// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.content.SharedPreferences
import java.io.File
import java.lang.reflect.Proxy
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import org.junit.Assert.*
import org.junit.Test

class HolidayCalendarTest {
    private val assets = File("src/main/assets/holidays")
    private val dates = assets.resolve("dates.csv").readText()
    private val fixed = assets.resolve("fixed.csv").readText()
    private val calendar = HolidayCalendar(dates, fixed)
    private fun testDay(value: String) = LocalDate.parse(value, DateTimeFormatter.BASIC_ISO_DATE)

    @Test fun allLocalDatesAndOrdinaryDays() {
        val table = dates.trimEnd().lines().associate { it.substringBefore(',') to it.substringAfter(',').toInt() }
        assertEquals(690, table.size)
        var d = LocalDate.of(2025, 1, 1)
        while (d.year <= 2050) {
            assertEquals(d.toString(), table[d.format(DateTimeFormatter.BASIC_ISO_DATE)], calendar.index(d))
            d = d.plusDays(1)
        }
        assertEquals(null, calendar.index(testDay("20261223")))
        assertEquals(21, calendar.index(testDay("20281224")))
        assertEquals(22, calendar.index(testDay("20281225")))
        assertEquals(21, calendar.index(testDay("20241224")))
        assertEquals(22, calendar.index(testDay("20511225")))
        assertNull(calendar.index(testDay("20510201")))
    }

    @Test fun skipsLeapMonthsAndPreservesResolvedConflicts() {
        for (eve in listOf("20260216", "20270205")) {
            val day = testDay(eve)
            assertEquals(2, calendar.index(day))
            for (delta in 1L..3L) assertEquals(3, calendar.index(day.plusDays(delta)))
        }
        assertEquals(12, calendar.index(testDay("20280528")))
        for (skip in listOf("20280627","20390626","20440829","20470627")) assertNull(calendar.index(testDay(skip)))
        for ((date, index) in listOf("20260405" to 7, "20290214" to 3, "20310101" to 1,
            "20311001" to 15, "20330214" to 4, "20330601" to 12, "20331001" to 17,
            "20370214" to 2, "20400214" to 3, "20410910" to 15, "20480214" to 3, "20500101" to 1)) {
            assertEquals(index, calendar.index(testDay(date)))
        }
    }

    @Test fun tracksMidnightTimeZonesAndDaylightSaving() {
        val now = Instant.parse("2026-12-24T15:59:59.997Z")
        val zone = ZoneId.of("Asia/Shanghai")
        val day = HolidayDay.at(now, zone)
        assertEquals(3L, day.untilMidnightMillis)
        assertEquals(21, calendar.index(day.date))
        assertEquals(22, calendar.index(HolidayDay.at(now.plusMillis(3), zone).date))
        assertEquals(22, calendar.index(HolidayDay.at(now, ZoneId.of("Asia/Tokyo")).date))
        val west = ZoneId.of("America/Los_Angeles")
        assertEquals(23L*3600000, HolidayDay.at(Instant.parse("2026-03-08T08:00:00Z"), west).untilMidnightMillis)
        assertEquals(25L*3600000, HolidayDay.at(Instant.parse("2026-11-01T07:00:00Z"), west).untilMidnightMillis)
    }

    @Test fun noInvalidTileOrUnresolvedRows() {
        for (bad in listOf("", "20250230,2\n", "20250101,25\n", "20250101,-1\n", "20250101,1\r\n",
            "20250101,0\n20250101,1\n", "20250101,1", "not-a-date,1\n")) {
            assertTrue(runCatching { HolidayCalendar(bad, "0101,0\n") }.isFailure)
        }
        assertTrue(runCatching { HolidayCalendar(dates, "022,1\n") }.isFailure)
    }

    @Test fun motionOffAndQingmingAreStatic() {
        for (i in 0..24) {
            val e = HolidayEffect(testDay("20260405"), i)
            assertFalse(e.canPlay(false))
            assertEquals(i != 7, e.canPlay(true))
            assertEquals(i, (e.tileY / 128) * 5 + (e.tileX / 128))
        }
        assertTrue(HOLIDAY_DURATION_NS in 800000000L..1400000000L)
        val lantern = HolidayEffect(testDay("20260217"), 3)
        fun holidaySwing(t: Long) = lantern.pose(t).degrees
        assertEquals(0f, holidaySwing(0), 0f)
        assertTrue(holidaySwing(HOLIDAY_DURATION_NS/8) > 0f)
        assertTrue(holidaySwing(HOLIDAY_DURATION_NS*3/8) < 0f)
        assertEquals(0f, holidaySwing(HOLIDAY_DURATION_NS), 0f)
        assertEquals(0f, holidaySwing(HOLIDAY_DURATION_NS*2), 0f)
    }

    @Test fun replayReturnsToRestAndDoesNotLoop() {
        for (index in 0..24) {
            val effect = HolidayEffect(testDay("20261224"), index)
            val first = (0L..1080L step 10L).map { effect.pose(it * 1000000) }
            assertEquals(HolidayPose(), first.first())
            assertEquals(HolidayPose(), first.last())
            assertEquals(index != 7, first.any { it != HolidayPose() })
            assertEquals(HolidayPose(), effect.pose(2 * HOLIDAY_DURATION_NS))
            assertEquals(first, (0L..1080L step 10L).map { effect.pose(it * 1000000) })
            for (pose in first) {
                val angle = Math.toRadians(kotlin.math.abs(pose.degrees.toDouble()))
                val peak = (kotlin.math.sin(angle) + kotlin.math.cos(angle)) / 2 + pose.lift
                assertTrue(peak <= 0.62)
            }
        }
    }

    @Test fun preferenceRestartAndDateRoundTrip() {
        val disk = mutableMapOf<String, Any?>()
        fun settings(): HolidaySettings {
            val editor = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) {
                proxy, method, args ->
                when (method.name) {
                    "putBoolean", "putString" -> { disk[args[0] as String] = args[1]; proxy }
                    "apply" -> null
                    else -> error(method.name)
                }
            }
            val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) {
                _, method, args ->
                when (method.name) {
                    "getBoolean", "getString" -> disk[args[0]] ?: args[1]
                    "edit" -> editor
                    else -> error(method.name)
                }
            }
            return HolidaySettings(prefs as SharedPreferences)
        }
        val d = testDay("20261224")
        assertTrue(settings().enabled)
        assertTrue(settings().claimFirstPlay(d))
        assertFalse(settings().claimFirstPlay(d))
        settings().setEnabled(false)
        assertFalse(settings().enabled)
        assertFalse(settings().claimFirstPlay(d.plusDays(1)))
        settings().setEnabled(true)
        assertFalse(settings().claimFirstPlay(d))
        assertTrue(settings().claimFirstPlay(d.plusDays(1)))
        assertFalse(settings().claimFirstPlay(d))
        assertEquals(setOf("holiday_effects", "holiday_plays"), disk.keys)
        settings().ambient = "snow"
        assertEquals("snow", settings().ambient)
        settings().ambient = "none"
        assertEquals("none", settings().ambient)
        settings().select("pine", false)
        assertEquals("pine", settings().daily)
        assertTrue(settings().enabled)
        settings().select("user:studio.harbor", true)
        assertFalse(settings().enabled)
        assertEquals("user:studio.harbor", settings().daily)
        settings().setEnabled(true)
        assertEquals("user:studio.harbor", settings().daily)
    }
}
