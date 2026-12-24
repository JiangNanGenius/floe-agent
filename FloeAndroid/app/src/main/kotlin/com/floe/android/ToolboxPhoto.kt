// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.io.OutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlin.math.*

internal data class PhotoPoint(val x: Double, val y: Double) {
    init { require(x.isFinite() && y.isFinite() && x >= 0 && y >= 0) }
    fun distance(b: PhotoPoint) = hypot(x - b.x, y - b.y)
}

internal enum class PhotoMode(val count: Int) { LENGTH(2), AREA(3), ANGLE(3) }

/** Coordinates are in the orientation-corrected working image, independent of screen size. */
internal class PhotoReading(
    val width: Int, val height: Int, val mode: PhotoMode, val reference: Double, val unit: String,
    points: List<PhotoPoint>,
) {
    val points = points.toList()
    val referencePixels: Double
    val result: Double
    val resultUnit: String
    val referenceText: String
    val resultText: String
    init {
        require(width in 1..2048 && height in 1..2048 && points.size == 2 + mode.count)
        require(points.all { it.x <= width && it.y <= height })
        require(reference.isFinite() && reference in 1e-6..1e7 && unit in units)
        referencePixels = points[0].distance(points[1])
        require(referencePixels >= 1)
        val scale = reference / referencePixels
        val a = points[2]
        val b = points[3]
        require(a.distance(b) >= 1)
        result = if (mode == PhotoMode.LENGTH) {
            a.distance(b) * scale
        } else {
            val c = points[4]
            require(b.distance(c) >= 1)
            val cross = abs((a.x - b.x) * (c.y - b.y) - (a.y - b.y) * (c.x - b.x))
            when (mode) {
                PhotoMode.AREA -> {
                    require(cross >= 1)
                    cross * scale * scale / 2
                }
                else -> {
                    val dot = (a.x - b.x) * (c.x - b.x) + (a.y - b.y) * (c.y - b.y)
                    Math.toDegrees(atan2(cross,dot))
                }
            }
        }
        resultUnit = when (mode) {
            PhotoMode.LENGTH -> unit
            PhotoMode.AREA -> unit + "²"
            PhotoMode.ANGLE -> "°"
        }
        referenceText = format(referencePixels) + " px = " + format(reference) + " " + unit
        resultText = format(result) + " " + resultUnit
    }

    fun csv(): ByteArray = buildString {
        append("Mode,Value,Unit,Reference,ReferenceUnit,ReferencePixels,ImageWidth,ImageHeight,PointsPx\r\n")
        append(mode.name).append(',').append(format(result)).append(',').append(resultUnit).append(',')
        append(format(reference)).append(',').append(unit).append(',').append(format(referencePixels))
        append(',').append(width).append(',').append(height).append(',')
        append(toolboxCsvText(points.joinToString("; ") { format(it.x) + " " + format(it.y) })).append("\r\n")
    }.encodeToByteArray()

    // Both entries are derived from this single immutable measurement. No user paths or EXIF.
    fun export(destination: OutputStream, renderPng: (PhotoReading, OutputStream) -> Unit) {
        ZipOutputStream(destination).use { zip ->
            zip.putNextEntry(ZipEntry("measurement.png"))
            renderPng(this, zip)
            zip.closeEntry()
            zip.putNextEntry(ZipEntry("measurement.csv"))
            zip.write(csv())
            zip.closeEntry()
        }
    }

    companion object {
        val units = listOf("mm","cm","m","in")
        fun format(value: Double): String =
            java.math.BigDecimal.valueOf(value).round(java.math.MathContext(10)).stripTrailingZeros().toPlainString()
    }
}

internal object LocalImageBounds {
    const val INPUT = 16 * 1024 * 1024
    const val MAX_SIDE = 1600
    fun target(width: Int, height: Int): Pair<Int, Int> {
        require(width in 1..16384 && height in 1..16384 && width.toLong() * height <= 64000000)
        require(max(width,height) <= 32 * min(width,height))
        val factor = min(1.0, MAX_SIDE.toDouble() / max(width,height))
        return max(1,(width * factor).roundToInt()) to max(1,(height * factor).roundToInt())
    }
}
