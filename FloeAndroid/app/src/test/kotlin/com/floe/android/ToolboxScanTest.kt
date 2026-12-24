// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.io.ByteArrayOutputStream
import java.util.concurrent.CancellationException
import org.junit.Assert.*
import org.junit.Test

class ToolboxScanTest {
    private fun page(n: Int, length: Int = 6) = ScanPage(80,60,ByteArray(length).also {
        it[0] = (-1).toByte()
        it[1] = 0xd8.toByte()
        it[2] = n.toByte()
        it[length-2] = (-1).toByte()
        it[length-1] = 0xd9.toByte()
    })

    @Test fun immutableAppendDeleteAndMove() {
        val pages = ScanPages().append(page(1)).append(page(2)).append(page(3))
        val next = pages.remove(1).move(1,0)
        assertEquals(listOf(3,1), next.items.map { it.jpeg[2].toInt() })
        assertEquals(listOf(1,2,3), pages.items.map { it.jpeg[2].toInt() })
        assertThrows(IllegalArgumentException::class.java) { ScanPages().pdf(ByteArrayOutputStream()) }
    }

    @Test fun budgetsAndMalformedImages() {
        val full = ScanPages(List(12) { page(it) })
        assertThrows(IllegalArgumentException::class.java) { full.append(page(13)) }
        val large = page(1,3 shl 20)
        assertThrows(IllegalArgumentException::class.java) { ScanPages(List(5) { large }) }
        assertThrows(IllegalArgumentException::class.java) { ScanPage(2,1,ByteArray(40)) }
        assertThrows(IllegalArgumentException::class.java) { LocalImageBounds.target(1600,1) }
        assertThrows(IllegalArgumentException::class.java) { LocalImageBounds.target(-10,100) }
    }

    @Test fun cancelAndRetry() {
        val pages = ScanPages(listOf(page(1),page(3)))
        var count = 0
        assertThrows(CancellationException::class.java) {
            pages.pdf(ByteArrayOutputStream()) { if (++count == 5) throw CancellationException() }
        }
        val out = ByteArrayOutputStream()
        pages.pdf(out)
        assertTrue(out.toString("US-ASCII").endsWith("%%EOF\n"))
    }
}
