// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.io.File
import java.util.zip.ZipInputStream
import org.junit.Assert.*
import org.junit.Test

class ToolboxClockPhotoTest {
    private fun time(ms: Long) = ToolMoment(ms,1000000+ms,7)
    private fun disk(test: (File) -> Unit) {
        val dir = java.nio.file.Files.createTempDirectory("clock-fixture").toFile()
        try { test(File(dir,"archive")) } finally { dir.deleteRecursively() }
    }

    @Test fun pauseAndReopenDoesNotDoubleCount() = disk { file ->
        val watch = ToolClock().toggle(time(100)).split(time(1100)).split(time(3100)).toggle(time(3600))
        val timer = ToolTimer("Tea",60000,start = time(0)).toggle(time(5000))
        val paused = watch.copy(timers = listOf(timer))
        ToolClockArchive.commit(file,ToolClock(),paused)
        val old = ToolClockArchive.load(file)
        assertEquals(3500L,old.elapsed(time(8000)))
        assertEquals(55000L,old.timers.first().left(time(8000)))
        val next = old.toggle(time(8000)).copy(timers = listOf(timer.toggle(time(8000))))
        ToolClockArchive.commit(file,old,next)
        val loaded = ToolClockArchive.load(file)
        assertEquals(4500L,loaded.elapsed(time(9000)))
        assertEquals(54000L,loaded.timers.first().left(time(9000)))
        assertArrayEquals(next.csv(time(9000)),loaded.csv(time(9000)))
        val csv = loaded.csv(time(9000)).decodeToString()
        assertTrue(csv.contains("Lap,1,1.000,1.000,,,"))
        assertTrue(csv.contains("Lap,2,2.000,3.000,,,"))
        assertTrue(csv.contains("60.000,54.000,running"))
        assertTrue(loaded.csv(time(999999)).decodeToString().contains("60.000,0.000,finished"))
    }

    @Test fun clockRollbackAndReboot() {
        val start = time(1000)
        assertEquals(2000L,ToolMoment(3000,3,7).since(start))
        assertEquals(0L,ToolMoment(30,5,8).since(start))
        assertEquals(9000L,ToolMoment(30,1010000,8).since(start))
        assertEquals(300000L,ToolClock.parseDuration("05:00"))
        assertEquals(3723000L,ToolClock.parseDuration("01:02:03"))
        listOf("0",":","-1","abc","00:60","00:60:00","100:00:00").forEach { assertNull(ToolClock.parseDuration(it)) }
    }

    @Test fun badArchiveAndStaleWritesFailClosed() = disk { file ->
        val start = ToolClock().toggle(time(500))
        ToolClockArchive.commit(file,ToolClock(),start)
        assertThrows(IllegalStateException::class.java) { ToolClockArchive.commit(file,ToolClock(),ToolClock()) }
        assertEquals(start,ToolClockArchive.load(file))
        file.writeBytes(file.readBytes().dropLast(1).toByteArray())
        val corrupt = file.readBytes()
        assertThrows(Exception::class.java) { ToolClockArchive.load(file) }
        assertArrayEquals(corrupt,file.readBytes())
    }

    @Test fun formulaAndQuoteHandling() {
        for (c in "=+-@＝＋－＠") assertTrue(toolboxCsvText("\uFEFF \t"+c+"X").startsWith("\"'"))
        val row = ToolClock(timers = listOf(ToolTimer("a,\"b\"\r\n=x",3000))).csv(time(1)).decodeToString()
        assertTrue(row.contains("\"a,\"\"b\"\"  =x\""))
        assertEquals(3,row.lineSequence().count { it.isNotBlank() })
    }

    private val points = listOf(PhotoPoint(0.0,0.0),PhotoPoint(100.0,0.0),PhotoPoint(0.0,5.0),PhotoPoint(50.0,5.0))
    private fun length(n: Double) = PhotoReading(120,80,PhotoMode.LENGTH,n,"cm",points)

    @Test fun measureRecalibrateAndZipUsesOneReading() {
        assertEquals(5.0,length(10.0).result,0.0)
        val updated = length(20.0)
        assertEquals("10 cm",updated.resultText)
        assertEquals("100 px = 20 cm",updated.referenceText)
        val bytes = java.io.ByteArrayOutputStream()
        updated.export(bytes) { snapshot,out -> out.write(snapshot.resultText.encodeToByteArray()) }
        ZipInputStream(bytes.toByteArray().inputStream()).use {
            assertEquals("measurement.png",it.nextEntry.name)
            assertEquals("10 cm",it.readBytes().decodeToString())
            assertEquals("measurement.csv",it.nextEntry.name)
            assertTrue(it.readBytes().decodeToString().contains("LENGTH,10,cm,20,cm,100,120,80"))
            assertNull(it.nextEntry)
        }
    }

    @Test fun triangleAndAngle() {
        val p = points + PhotoPoint(50.0,55.0)
        assertEquals(12.5,PhotoReading(120,80,PhotoMode.AREA,10.0,"cm",p).result,1e-9)
        assertEquals(90.0,PhotoReading(120,80,PhotoMode.ANGLE,10.0,"cm",p).result,1e-9)
    }

    @Test fun rejectsBadGeometryAndHeaders() {
        for (v in listOf(0.0,-1.0,Double.NaN,Double.MAX_VALUE)) {
            assertThrows(IllegalArgumentException::class.java) { length(v) }
        }
        assertThrows(IllegalArgumentException::class.java) {
            PhotoReading(120,80,PhotoMode.LENGTH,1.0,"m",points.toMutableList().apply { set(1,points[0]) })
        }
        assertThrows(IllegalArgumentException::class.java) { PhotoReading(20,10,PhotoMode.LENGTH,10.0,"cm",points) }
        assertThrows(IllegalArgumentException::class.java) { LocalImageBounds.target(0,0) }
        assertThrows(IllegalArgumentException::class.java) { LocalImageBounds.target(Int.MAX_VALUE,Int.MAX_VALUE) }
        assertThrows(IllegalArgumentException::class.java) { LocalImageBounds.target(10000,10000) }
        assertEquals(1600 to 800,LocalImageBounds.target(4000,2000))
    }
}
