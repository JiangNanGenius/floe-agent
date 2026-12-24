// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.net.Uri
import androidx.compose.foundation.Image
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.floe.android.design.FloeCapsuleButton
import com.floe.android.design.FloeText
import java.io.OutputStream

private class MeasurementPhoto(val uri: Uri, val picture: Bitmap)

private fun drawMarkers(canvas: Canvas, points: List<PhotoPoint>, mode: PhotoMode, factor: Float) {
    val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        strokeCap = Paint.Cap.ROUND
        strokeWidth = factor
    }
    fun line(a: PhotoPoint, b: PhotoPoint) {
        canvas.drawLine(a.x.toFloat(),a.y.toFloat(),b.x.toFloat(),b.y.toFloat(),paint)
    }
    for ((index, point) in points.withIndex()) {
        paint.color = if (index < 2) Color.rgb(0,130,255) else Color.rgb(245,105,15)
        if (index != 0 && index != 2) line(points[index-1],point)
        if (index == 4 && mode == PhotoMode.AREA) line(point,points[2])
        canvas.drawCircle(point.x.toFloat(),point.y.toFloat(),2.1f*factor,paint)
        paint.color = Color.WHITE
        canvas.drawCircle(point.x.toFloat(),point.y.toFloat(),factor,paint)
    }
}

private fun saveMeasurement(source: Bitmap, reading: PhotoReading, sink: OutputStream) {
    val width = maxOf(640,source.width)
    val image = Bitmap.createBitmap(width, source.height + 100, Bitmap.Config.ARGB_8888)
    try {
        val canvas = Canvas(image)
        canvas.drawColor(Color.WHITE)
        canvas.drawBitmap(source,0f,0f,Paint())
        drawMarkers(canvas,reading.points,reading.mode,(minOf(source.width,source.height)/180f).coerceIn(1f,7f))
        val ink = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.BLACK; textSize = 26f }
        fun caption(text: String, baseline: Float) {
            ink.textSize = 26f
            ink.textSize = minOf(26f,26f*(width - 30f)/ink.measureText(text))
            canvas.drawText(text,14f,baseline,ink)
        }
        caption("R   " + reading.referenceText,source.height + 38f)
        caption(reading.mode.name + "   " + reading.resultText,source.height + 80f)
        check(image.compress(Bitmap.CompressFormat.PNG,100,sink))
    } finally { image.recycle() }
}

@Composable
internal fun PhotoPanel() {
    var photo by remember { mutableStateOf<MeasurementPhoto?>(null) }
    val current = photo
    ImageImport(toolText("选择照片","Choose photo"),false,1,current ?: Unit,{ resolver, list ->
        val uri = list.single()
        MeasurementPhoto(uri,decodeToolImage(resolver,uri))
    }) { photo = it }
    if (current == null) return
    key(current) {
        val image = current.picture
        var unit by remember { mutableStateOf("cm") }
        var reference by remember { mutableStateOf("") }
        var mode by remember { mutableStateOf(PhotoMode.LENGTH) }
        var points by remember { mutableStateOf<List<PhotoPoint>>(emptyList()) }
        ToolChoices(toolText("测量","Measure"),listOf(toolText("长度","Length"),
            toolText("三角形面积","Triangle area"),toolText("角度","Angle")),mode.ordinal) {
            if (mode != PhotoMode.entries[it]) {
                mode = PhotoMode.entries[it]
                points = points.take(2)
            }
        }
        ToolChoices(toolText("参照单位","Reference unit"),PhotoReading.units,PhotoReading.units.indexOf(unit)) {
            unit = PhotoReading.units[it]
        }
        ToolInput(toolText("参照物实际长度","Known length"),reference,{ reference = it },32)
        val total = mode.count + 2
        val hint = when {
            points.size < 2 -> toolText("在同一平面点选参照物两端","Tap both ends of a reference in the same plane")
            points.size == total -> toolText("已选取全部点","All points selected")
            mode == PhotoMode.ANGLE -> toolText("依次点选三点，第二点为顶点","Tap three points with the vertex second")
            mode == PhotoMode.AREA -> toolText("点选三角形的三个顶点","Tap the three corners")
            else -> toolText("点选待测线段两端","Tap both ends of the line")
        } + " · " + points.size + "/" + total
        ToolStatus(hint)
        // The viewport and pointer conversion use the same centered fit, including letterboxing.
        Image(image.asImageBitmap(),null,Modifier.fillMaxWidth().height(310.dp)
            .semantics { contentDescription = hint }
            .pointerInput(current,mode) {
                detectTapGestures { tap ->
                    val scale = minOf(size.width.toDouble()/image.width,size.height.toDouble()/image.height)
                    if (scale <= 0 || points.size >= total) return@detectTapGestures
                    val x = (tap.x - size.width/2.0)/scale + image.width/2.0
                    val y = (tap.y - size.height/2.0)/scale + image.height/2.0
                    if (x in 0.0..image.width.toDouble() && y in 0.0..image.height.toDouble()) {
                        points = points + PhotoPoint(x,y)
                    }
                }
            }.drawWithContent {
                drawContent()
                val scale = minOf(size.width/image.width,size.height/image.height)
                if (scale > 0f) drawIntoCanvas {
                    val canvas = it.nativeCanvas
                    val state = canvas.save()
                    try {
                        canvas.translate((size.width - image.width * scale)/2f,(size.height - image.height * scale)/2f)
                        canvas.scale(scale,scale)
                        drawMarkers(canvas,points,mode,2.dp.toPx()/scale)
                    } finally { canvas.restoreToCount(state) }
                }
            })
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            FloeCapsuleButton(toolText("撤销一点","Undo point"),{ points = points.dropLast(1) },
                Modifier.weight(1f), enabled = points.isNotEmpty(), maxLines = 2)
            FloeCapsuleButton(toolText("重新标定","Recalibrate"),{ points = emptyList() },
                Modifier.weight(1f),enabled = points.isNotEmpty(),maxLines = 2)
        }
        val reading = remember(points,reference,mode,unit) {
            runCatching { PhotoReading(image.width,image.height,mode,reference.trim().toDouble(),unit,points) }.getOrNull()
        }
        if (reading != null) {
            FloeText(reading.resultText)
            ToolStatus(reading.referenceText)
            ToolExport(toolText("另存标注图和读数表（ZIP）","Save image and readings (ZIP)"),
                "application/zip","Floe-Measurement.zip",reading,setOf(current.uri)) { output ->
                reading.export(output) { snapshot, stream -> saveMeasurement(image,snapshot,stream) }
            }
        } else if (points.size == total) {
            ToolStatus(toolText("请检查参照长度和选点。","Check the reference length and points."))
        }
    }
}
