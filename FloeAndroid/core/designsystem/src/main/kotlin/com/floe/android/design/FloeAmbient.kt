// SPDX-License-Identifier: MPL-2.0
package com.floe.android.design

import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.*
import androidx.compose.ui.graphics.drawscope.*
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import kotlin.math.*

class FloeAmbient(val kind: String, val density: Int, val speed: Int, val wind: Int, val dark: Boolean)
val LocalFloeAmbient = compositionLocalOf<FloeAmbient?> { null }

/** Background only. Reading lanes draw into the outer margin; no input or layout nodes. */
@Composable
fun Modifier.floeAmbient(
    effect: FloeAmbient? = LocalFloeAmbient.current,
    gutter: Float = 0f,
    preview: Boolean = false,
): Modifier {
    if (effect == null || effect.kind == "none" || !LocalWindowInfo.current.isWindowFocused) return this
    val clock = produceState(0f, effect) {
        val start = withFrameNanos { it }
        while (true) {
            delay(36)
            value = withFrameNanos { (it - start) / 1e9f }
        }
    }
    return drawWithCache {
        val scale = if (preview) 0.58f else 1f
        val unit = scale * density
        val padding = gutter.dp.toPx()
        val count = if (padding > 0) effect.density * 8 else
            ((size.width / unit / 14).toInt().coerceIn(18, 44) * effect.density)
        val dots = List(count) { i -> Flake(i) }
        val ink = if (effect.dark) Color.White else Color(0xff5078a8)
        val edge = if (effect.dark) Color(0xffb6dfff) else Color(0xff466d99)
        val star = Path().apply {
            for (arm in 0..5) {
                val a = arm * PI / 3
                val x = cos(a).toFloat()
                val y = sin(a).toFloat()
                moveTo(0f, 0f); lineTo(x, y)
                for (sign in listOf(-.24f, .24f)) {
                    moveTo(x*.52f,y*.52f); lineTo(x*.78f-y*sign,y*.78f+x*sign)
                }
            }
        }
        val heart = Path().apply {
            moveTo(0f, 1f)
            cubicTo(-2f,-.25f,-.5f,-1.5f,0f,-.4f)
            cubicTo(.5f,-1.5f,2f,-.25f,0f,1f)
        }
        onDrawBehind {
            val seconds = clock.value * (effect.speed / 100f)
            if (size.minDimension <= 0f) return@onDrawBehind
            fun DrawScope.render() {
                if (effect.kind == "fireworks") {
                    bursts(seconds, unit, effect.density, padding)
                    return
                }
                for (f in dots) {
                    val t = seconds * f.speed
                    val phase = (f.start + t * unit / (size.height + 20*unit)) % 1f
                    val shooting = effect.kind == "meteors"
                    val flight = (seconds*.23f + f.start) % 1f
                    if (shooting && flight >= .16f) continue
                    val y = (if (shooting) flight/.16f else phase) * (size.height + 20*unit) - 10*unit
                    val drift = t * effect.wind * .004f + f.wave * sin(seconds * .9f + f.start * 20)
                    val x = if (padding > 0f) {
                        val d = padding * (.49f + .25f * sin(seconds * .63f + f.seed))
                        if (f.left) d else size.width - d
                    } else {
                        val w = size.width + 20*unit
                        val px = f.x * w + drift * unit - (if (shooting) y*.76f else 0f)
                        (px % w + w) % w - 10*unit
                    }
                    // Fade into the reading area rather than cutting flakes off at a hard boundary.
                    val weight = when {
                        padding > 0f -> (1f - min(x, size.width-x) / padding).coerceIn(0f,1f)
                        preview -> 1f
                        else -> {
                            val side = abs(x / size.width - .5f)
                            val depth = abs(y / size.height - .5f)
                            val rim = ((side-.16f)/.26f).coerceIn(0f,1f)
                            val clear = ((max(side,depth)-.13f)/.15f).coerceIn(0f,1f)
                            clear * (.61f + .39f * rim)
                        }
                    }
                    if (weight <= 0f) continue
                    val alpha = f.alpha * weight
                    val pos = Offset(x,y)
                    val r = f.radius * unit
                    when (effect.kind) {
                        "snow" -> if (f.crystal) {
                            translate(x,y) {
                                rotate(20f*seconds + f.seed, Offset.Zero) {
                                    scale(unit*5.5f, unit*5.5f, Offset.Zero) {
                                        drawPath(star, edge, alpha = alpha, style = Stroke(.15f, cap=StrokeCap.Round))
                                    }
                                }
                            }
                        } else {
                            drawCircle(edge, r*1.85f, pos, alpha*.18f)
                            drawCircle(ink, r, pos, alpha)
                        }
                        "fireflies" -> {
                            val p = Offset(x, size.height-y)
                            val light = alpha * (.55f + .42f*sin(seconds*1.85f+f.seed))
                            val c = if (effect.dark) Color(0xffffdd78) else Color(0xffbe8113)
                            drawCircle(c, r*4, p, light*.18f)
                            drawCircle(c, r, p, light)
                        }
                        "meteors" -> {
                            val tail = Offset(if (padding > 0f) 0f else 5.5f*unit, -7.25f*unit)
                            for (part in 0..3) {
                                drawLine(Color(0xffb189ef), pos+tail*part.toFloat(), pos+tail*(part+1f),
                                    unit, alpha=alpha*(4-part)/4)
                            }
                            drawCircle(ink,r,pos,alpha)
                        }
                        "hearts" -> translate(x, size.height-y) {
                            scale(r*2,r*2,Offset.Zero) { drawPath(heart,Color(0xffef618e),alpha) }
                        }
                        else -> rotate(f.seed + seconds * 64f, pos) {
                            val c = when (effect.kind) {
                                "petals" -> Color(0xfff080aa)
                                "leaves" -> if (f.left) Color(0xffcf7519) else Color(0xffb2a33e)
                                else -> if (f.left) Color(0xfff09827) else Color(0xff59ada9)
                            }
                            val start = pos-Offset(2*r,r)
                            if (effect.kind == "confetti") drawRect(c,start,Size(4*r,2*r),alpha)
                            else drawOval(c,start,Size(4*r,2*r),alpha)
                        }
                    }
                }
            }
            if (padding > 0f) {
                clipRect(right=padding) { render() }
                clipRect(left=size.width-padding) { render() }
            } else clipRect { render() }
        }
    }
}

private class Flake(i: Int) {
    val seed = i*71.7f
    val left = i%2 == 0
    val start = (i*.618034f+.13f)%1f
    val x = (i*.41421356f+.063f)%1f
    val speed = 19f + i%3 * 16f + (i*13%11)
    val radius = .72f + (i%3)*.58f
    val wave = 7f + (i%5)*3
    val alpha = .23f + i%3*.15f
    val crystal = i%11==2
}

private fun DrawScope.bursts(seconds: Float, unit: Float, density: Int, edge: Float) {
    for (i in 0..density) {
        val phase = (seconds + i*1.35f + .47f) / 4.8f
        val t = (phase % 1f) * 2.65f
        if (t >= 1f) continue
        val x = if (edge > 0) edge*.5f else size.width*(.1f + (phase.toInt()%3)*.04f)
        val origin = Offset(if (i%2 == 0) x else size.width-x, size.height * (.16f + i*.19f))
        val radius = min(size.minDimension * .19f, unit*72f)
        for (j in 0..15) {
            val angle = j * PI / 8 + i + phase.toInt()
            val v = Offset(cos(angle).toFloat(),sin(angle).toFloat()) * radius * (if (j%2 == 0) 1f else .69f)
            fun at(u: Float) = origin + v*(u*(2-u)) + Offset(0f,u*u*radius*.46f)
            val color = if (j%3==0) Color(0xffec5441) else Color(0xffffb22e)
            val opacity = sin(t*PI).toFloat()*.74f
            for (k in 1..4) {
                drawLine(color, at(max(0f,t-k*.04f)), at(max(0f,t-(k-1)*.04f)), unit*1.2f,
                    alpha=opacity*(5-k)/5f)
            }
            drawCircle(color,unit*1.6f,at(t),opacity)
        }
    }
}
