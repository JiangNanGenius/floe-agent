// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.ResultPointCallback
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.multi.qrcode.QRCodeMultiReader
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Decode the luminance of the visible image only. Text never becomes a URL or command. */
internal object ToolboxQrRead {
    private val decoder = Mutex()

    suspend fun read(width: Int, height: Int, row: (Int, IntArray) -> Unit): List<String> = decoder.withLock {
        require(width in 1..LocalImageBounds.MAX_SIDE && height in 1..LocalImageBounds.MAX_SIDE)
        val job = currentCoroutineContext()
        val yPlane = ByteArray(width * height)
        val pixels = IntArray(width)
        for (y in 0 until height) {
            job.ensureActive()
            row(y, pixels)
            for (x in pixels.indices) {
                val color = pixels[x]
                val alpha = color ushr 24
                val gray = ((color ushr 16 and 255) + 2 * (color ushr 8 and 255) + (color and 255)) / 4
                yPlane[y * width + x] = (255 - ((255 - gray) * alpha + 127) / 255).toByte()
            }
        }
        val source = PlanarYUVLuminanceSource(yPlane, width, height, 0, 0, width, height, false)
        val bitmap = BinaryBitmap(HybridBinarizer(source))
        // Bound finder combinations before multi-detection builds a list of candidate triples.
        var candidates = 0
        val hints = mapOf(
            DecodeHintType.TRY_HARDER to true,
            DecodeHintType.NEED_RESULT_POINT_CALLBACK to ResultPointCallback {
                job.ensureActive()
                if (++candidates > 40) throw ToolLimit()
            }
        )
        job.ensureActive()
        val codes = try {
            QRCodeMultiReader().decodeMultiple(bitmap, hints)
        } catch (_: ReaderException) {
            emptyArray()
        }
        job.ensureActive()
        val texts = LinkedHashSet<String>()
        for (code in codes) {
            val text = code.text ?: continue
            if (text.isBlank() || text.any { it.isISOControl() && it !in "\t\r\n" }) continue
            if (text.length > 4096) throw ToolLimit()
            texts.add(text)
            if (texts.size > 8) throw ToolLimit()
        }
        texts.toList()
    }
}
