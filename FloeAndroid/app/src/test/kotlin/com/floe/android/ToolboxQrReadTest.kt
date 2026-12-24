// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class ToolboxQrReadTest {
    private suspend fun read(code: ToolboxQr.Symbol): List<String> =
        ToolboxQrRead.read(code.side, code.side) { y, row ->
            code.pixels.copyInto(row, 0, y * code.side, (y + 1) * code.side)
        }

    @Test fun roundTripsAllLevels() = runBlocking {
        for (level in ToolboxQr.Level.entries) {
            for (scale in listOf(4, 8, 12, 16)) {
                for (text in listOf("Floe", "中文+\n🙂", "000987654321", "https://example.invalid/")) {
                    assertEquals(listOf(text), read(ToolboxQr.encode(text, level, scale)))
                }
            }
        }
    }

    @Test fun blankAndInvisiblePixelsCannotSupplyContent() = runBlocking {
        val code = ToolboxQr.encode("hidden")
        val invisible = ToolboxQr.Symbol(code.side, code.pixels.map { it and 0xffffff }.toIntArray())
        assertTrue(read(invisible).isEmpty())
        assertTrue(ToolboxQrRead.read(120, 80) { _, row -> row.fill(-1) }.isEmpty())
        assertTrue(ToolboxQrRead.read(1, 1) { _, row -> row[0] = -1 }.isEmpty())
    }

    @Test fun invalidSizesRefusedBeforeAllocation() {
        for ((w, h) in listOf(-1 to 1, 1 to 0, 1601 to 1, 1600 to Int.MAX_VALUE)) {
            assertThrows(IllegalArgumentException::class.java) {
                runBlocking { ToolboxQrRead.read(w, h) { _, _ -> fail("unexpected pixel read") } }
            }
        }
        for ((w, h) in listOf(0 to 20, Int.MAX_VALUE to Int.MAX_VALUE, 16384 to 16384, 1 to 1200)) {
            assertThrows(IllegalArgumentException::class.java) { LocalImageBounds.target(w, h) }
        }
        assertEquals(1600 to 1200, LocalImageBounds.target(8000, 6000))
    }

    @Test fun cancellationStopsRowReadAndReleasesDecoder() = runBlocking {
        var rows = 0
        val job = launch {
            val owner = coroutineContext.job
            ToolboxQrRead.read(400, 400) { _, _ ->
                if (++rows == 3) owner.cancel()
            }
            fail("cancelled read returned")
        }
        job.join()
        assertTrue(job.isCancelled)
        assertEquals(3, rows)
        assertEquals(listOf("next"), read(ToolboxQr.encode("next")))
    }

    @Test fun replacingImageOrLeavingDropsLateSuccessAndError() = runBlocking {
        val run = ToolboxRun()
        val delivered = mutableListOf<String>()
        val gate = CompletableDeferred<Unit>()
        fun late(value: String) {
            run.start(this, {
                val text = read(ToolboxQr.encode(value))
                withContext(NonCancellable) { gate.await() }
                if (value == "bad") throw IllegalArgumentException()
                text
            }, { delivered.add("failed") }) { delivered.addAll(it) }
        }
        late("previous")
        yield()
        late("bad")
        yield()
        run.start(this, { read(ToolboxQr.encode("current")) }, { fail() }) { delivered.addAll(it) }
        yield()
        late("leaving")
        yield()
        run.cancel()
        gate.complete(Unit)
        coroutineContext.job.children.toList().joinAll()
        assertEquals(listOf("current"), delivered)
    }
}
