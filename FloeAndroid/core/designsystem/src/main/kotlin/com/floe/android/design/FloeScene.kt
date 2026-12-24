// SPDX-License-Identifier: MPL-2.0
package com.floe.android.design

import androidx.compose.runtime.Composable
import androidx.compose.runtime.State
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.unit.dp
import kotlin.math.PI
import kotlin.math.sin

/** Optional decoration for the app frame. Never a replacement semantic color scheme. */
class FloeScene(
    val accent: Color, val onAccent: Color, val primary: Color, val secondary: Color,
    val wash: Float, val outline: Boolean, val compact: Boolean, val glow: Boolean,
    val ribbon: ImageBitmap?, val texture: ImageBitmap?, val layers: List<SceneLayer>,
    val time: State<Float>,
)

class SceneLayer(val kind: String, val x: Int, val y: Int, val dx: Int, val dy: Int,
    val size: Int, val delay: Int, val color: Color)

val LocalFloeScene = compositionLocalOf<FloeScene?> { null }

data class SceneWings(val start: Float, val titleStart: Float, val titleEnd: Float, val end: Float)

@Composable
fun Modifier.floeSceneHeader(
    wings: State<SceneWings?>? = null,
    scene: FloeScene? = LocalFloeScene.current,
    intensity: Float = 0.48f,
    center: Boolean = true,
): Modifier {
    scene ?: return this
    return drawWithCache {
        val wash = Brush.horizontalGradient(listOf(scene.primary.copy(alpha = scene.wash),
            scene.secondary.copy(alpha = scene.wash * 0.42f), scene.primary.copy(alpha = scene.wash)))
        val zoom = minOf(0.5.dp.toPx(), size.height / 72f, size.width / 480f)
        val left = if (center) (size.width - 480f * zoom) / 2 else size.width - 480f * zoom
        val top = (size.height - 72f * zoom) / 2
        onDrawBehind {
            if (zoom <= 0f) return@onDrawBehind
            drawRect(wash)
            clipRect {
                scene.texture?.let { texture ->
                    val step = 128.dp.toPx().toInt().coerceAtLeast(1)
                    for (x in 0 until size.width.toInt() step step) {
                        drawImage(texture, dstOffset = androidx.compose.ui.unit.IntOffset(x, 0),
                            dstSize = androidx.compose.ui.unit.IntSize(step, step), alpha = 0.075f)
                    }
                }
                val gaps = wings?.value
                if (gaps != null) {
                    // Translate the two original wings independently into the measured gaps.
                    // Neither the title nor the hit targets move. In a packed bar use the top edge.
                    fun wing(start: Float, end: Float, source: Float) {
                        val room = end - start
                        val packed = room < 54.dp.toPx()
                        val w = if (packed) minOf(size.width / 4, 54.dp.toPx()) else minOf(room, 96.dp.toPx())
                        val factor = minOf(w / 165f, (size.height - 2.dp.toPx()) / 72f)
                        val x = if (packed) {
                            if (source == 0f) 0f else size.width - factor * 165f
                        } else start + (room - factor * 165f) / 2f
                        if (factor <= 0f) return
                        translate(x - source * factor, if (packed) -24f * factor else (size.height - 72f * factor) / 2f) {
                            scale(factor, factor, Offset.Zero) {
                                clipRect(source, 0f, source + 165f, if (packed) 45f else 72f) {
                                    artwork(scene, if (packed) .20f else .92f)
                                }
                            }
                        }
                    }
                    wing(gaps.start, gaps.titleStart, 0f)
                    wing(gaps.titleEnd, gaps.end, 315f)
                } else translate(left, top) {
                    scale(zoom, zoom, Offset.Zero) {
                        // Keep the title safe even for a package with an opaque centre.
                        if (center && intensity < 1f) {
                            clipRect(0f, 0f, 165f, 72f) { artwork(scene, intensity) }
                            clipRect(315f, 0f, 480f, 72f) { artwork(scene, intensity) }
                        } else clipRect(0f, 0f, 480f, 72f) { artwork(scene, intensity) }
                    }
                }
            }
        }
    }
}

private fun DrawScope.artwork(scene: FloeScene, intensity: Float) {
    scene.ribbon?.let { drawImage(it, alpha = intensity) }
    val t = scene.time.value
    if (t > 0f && t < 1f) for (layer in scene.layers) particle(layer, t)
}

private fun DrawScope.particle(layer: SceneLayer, time: Float) = with(layer) {
    val t = (time * 100 - delay) / (100 - delay)
    if (t <= 0f || t >= 1f) return@with
    val phase = sin(PI * t).toFloat()
    val p = t * (2 - t)
    val x1 = x + dx * p
    val y1 = y + dy * p
    val point = Offset(x1, y1)
    val r = size * (0.35f + 0.15f * phase)
    val ink = color.copy(alpha = 0.86f * phase)
    when (kind) {
        "glow" -> drawCircle(Brush.radialGradient(listOf(ink, color.copy(alpha = 0f)), point, r), r, point)
        "snow" -> drawCircle(ink, r, point)
        "cloud" -> {
            for (i in -1..1) drawCircle(ink.copy(alpha = phase * 0.45f), r * if (i == 0) .36f else .26f,
                Offset(x1 + r * .45f * i, y1 + if (i == 0) 0f else .12f * r))
        }
        "wave" -> drawArc(ink, 10f, 160f, false, Offset(x1-r, y1-r*.38f),
            androidx.compose.ui.geometry.Size(2*r, r*.76f), style = androidx.compose.ui.graphics.drawscope.Stroke(2f))
        "heart" -> drawPath(Path().apply {
            moveTo(x1, y1+r)
            cubicTo(x1-2*r,y1-r*.25f,x1-r*.5f,y1-r*1.5f,x1,y1-r*.4f)
            cubicTo(x1+r*.5f,y1-r*1.5f,x1+2*r,y1-r*.25f,x1,y1+r)
        }, ink)
        "petal" -> drawOval(ink, Offset(x1-r, y1-r*.48f), androidx.compose.ui.geometry.Size(2*r, r*.96f))
        else -> drawPath(Path().apply {
            moveTo(x1, y1-r)
            quadraticTo(x1, y1, x1+r, y1)
            quadraticTo(x1, y1, x1, y1+r)
            quadraticTo(x1, y1, x1-r, y1)
            quadraticTo(x1, y1, x1, y1-r)
        }, ink)
    }
}
