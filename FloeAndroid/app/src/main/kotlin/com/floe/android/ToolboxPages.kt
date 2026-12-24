// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.io.OutputStream

/** Only app-rendered RGB JPEGs enter the page list. Never embed picked source bytes or metadata. */
internal class ScanPage(val width: Int, val height: Int, val jpeg: ByteArray) {
    init {
        require(LocalImageBounds.target(width,height) == (width to height))
        require(jpeg.size in 4..(3 shl 20))
        require(jpeg[0] == (-1).toByte() && jpeg[1] == 0xd8.toByte())
        require(jpeg[jpeg.lastIndex - 1] == (-1).toByte() && jpeg.last() == 0xd9.toByte())
    }
}

internal class ScanPages(pages: List<ScanPage> = emptyList()) {
    val items = pages.toList()
    val size = items.sumOf { it.jpeg.size.toLong() }
    init {
        require(items.size <= MAX_PAGES && size <= MAX_BYTES)
    }
    fun append(page: ScanPage) = ScanPages(items + page)
    fun remove(index: Int) = ScanPages(items.toMutableList().apply { removeAt(index) })
    fun move(from: Int, to: Int) = ScanPages(items.toMutableList().apply { add(to, removeAt(from)) })

    /** Fixed image-only PDF 1.4. Stream one page at a time without holding full bitmaps for every page.
     * Nothing in the object graph is taken from filenames, text or external PDF objects.
     */
    fun pdf(output: OutputStream, checkActive: () -> Unit = {}) {
        require(items.isNotEmpty())
        val offsets = mutableListOf<Int>()
        var count = 0
        fun bytes(data: ByteArray) {
            checkActive()
            output.write(data)
            count += data.size
        }
        fun text(value: String) = bytes(value.toByteArray(Charsets.US_ASCII))
        fun obj(content: String) {
            offsets.add(count)
            text(offsets.size.toString() + " 0 obj\n" + content + "\nendobj\n")
        }
        text("%PDF-1.4\n")
        bytes(byteArrayOf(37,-31,-31,-31,-31,10))
        obj("<< /Type /Catalog /Pages 2 0 R >>")
        val children = items.indices.joinToString(" ") { (it*3+3).toString() + " 0 R" }
        obj("<< /Type /Pages /Count " + items.size + " /Kids [" + children + "] >>")
        items.forEachIndexed { index, page ->
            val w = page.width
            val h = page.height
            val imageId = 5 + index * 3
            obj("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 " + w + " " + h +
                "] /Resources << /XObject << /Im " + imageId + " 0 R >> >> /Contents " + (imageId-1) + " 0 R >>")
            val commands = "q\n" + w + " 0 0 " + h + " 0 0 cm\n/Im Do\nQ\n"
            obj("<< /Length " + commands.length + " >>\nstream\n" + commands + "endstream")
            offsets.add(count)
            text(imageId.toString() + " 0 obj\n<< /Type /XObject /Subtype /Image /Width " + w +
                " /Height " + h + " /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length " +
                page.jpeg.size + " >>\nstream\n")
            bytes(page.jpeg)
            text("\nendstream\nendobj\n")
        }
        val start = count
        val size = offsets.size + 1
        text("xref\n0 " + size + "\n0000000000 65535 f \n")
        offsets.forEach { text(it.toString().padStart(10,'0') + " 00000 n \n") }
        text("trailer\n<< /Size " + size + " /Root 1 0 R >>\nstartxref\n" + start + "\n%%EOF\n")
    }

    companion object {
        const val MAX_PAGES = 12
        const val MAX_BYTES = 12 shl 20
    }
}
