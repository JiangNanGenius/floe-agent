// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.content.res.AssetManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.compose.runtime.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import com.floe.android.design.FloeScene
import com.floe.android.design.SceneLayer
import java.time.LocalDate

internal class ThemeArt(
    val style: ThemeStyle,
    val ribbon: ImageBitmap?,
    val badge: ImageBitmap? = null,
    val texture: ImageBitmap? = null,
) {
    fun chrome(dark: Boolean, time: State<Float>): FloeScene = with(style) {
        FloeScene(Color(if (dark) this.dark else light), if (dark) Color(0xFF14161A) else Color.White,
            Color(primary), Color(secondary), wash / 100f, outline, compact, glow, ribbon, texture,
            particles(), time)
    }
}

internal fun ThemePackage.decode(): ThemeArt {
    fun image(bytes: ByteArray, w: Int, h: Int): ImageBitmap {
        val bitmap = requireNotNull(BitmapFactory.decodeByteArray(bytes, 0, bytes.size))
        require(bitmap.width == w && bitmap.height == h)
        return bitmap.asImageBitmap()
    }
    return ThemeArt(style, ribbon?.let { image(it, 480, 72) }, badge?.let { image(it, 128, 128) },
        texture?.let { image(it, 256, 256) })
}

internal class ThemeLibrary(
    val daily: List<ThemeArt>, val holiday: ThemeArt?, val date: LocalDate,
)

internal fun AssetManager.readLibrary(date: LocalDate, store: ThemeStore): ThemeLibrary {
    fun csv(name: String) = open("holidays/$name.csv").bufferedReader().use { it.readText() }
    fun sheet(name: String, width: Int, height: Int): Bitmap {
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        fun read() = open("holidays/$name.png").use { BitmapFactory.decodeStream(it, null, opts) }
        read()
        require(opts.outWidth == width && opts.outHeight == height && opts.outMimeType == "image/png")
        opts.inJustDecodeBounds = false
        return requireNotNull(read()).also { require(it.hasAlpha()) }
    }
    val rows = parseStyles(csv("colors"))
    val today = HolidayCalendar(csv("dates"), csv("fixed")).index(date)
    val ribbons = sheet("ribbons", 480, rows.size * 72)
    val builtIn = try {
        rows.filter { !it.seasonal || it.slot == today }.map { style ->
            val slot = requireNotNull(style.slot)
            val ribbon = Bitmap.createBitmap(ribbons, 0, slot * 72, 480, 72).asImageBitmap()
            val badge = if (slot == today) {
                val effect = HolidayEffect(date, slot)
                val atlas = sheet("ornaments", 640, 640)
                try { Bitmap.createBitmap(atlas, effect.tileX, effect.tileY, 128, 128).asImageBitmap() }
                finally { atlas.recycle() }
            } else null
            ThemeArt(style, ribbon, badge)
        }
    } finally { ribbons.recycle() }
    val custom = store.installed().mapNotNull { try { it.decode() } catch (_: Exception) { null } }
    return ThemeLibrary(builtIn.filterNot { it.style.seasonal } + custom, builtIn.find { it.style.seasonal }, date)
}

private fun ThemeStyle.particles(): List<SceneLayer> {
    if (motion == "none") return emptyList()
    if (layers.isNotEmpty()) return layers.map {
        SceneLayer(it.kind, it.x, it.y, it.dx, it.dy, it.size, it.delay, Color(it.color))
    }
    val honey = Color(0xFFFFDA77)
    val snow = Color(0xFFFFFCF0)
    val petal = Color(secondary)
    return buildList {
        fun light(x: Int, y: Int, delay: Int, radius: Int = 25) {
            add(SceneLayer("glow", x, y, 0, -2, radius, delay, honey))
            add(SceneLayer("spark", x, y + 3, 2, -8, 11, delay, snow))
        }
        when (key) {
            "spring_festival", "lunar_eve", "lantern" -> {
                light(86, 34, 0, 43); light(37, 41, 12); light(129, 39, 26); light(445, 35, 40)
                add(SceneLayer("petal", 409, 13, -18, 27, 10, 32, petal))
                add(SceneLayer("spark", 377, 46, 9, -18, 18, 45, honey))
            }
            "christmas_eve", "christmas" -> {
                if (key == "christmas_eve") {
                    for ((i, pair) in listOf(97 to 41, 120 to 42, 143 to 34, 342 to 30, 363 to 38,
                        392 to 44, 422 to 38, 456 to 23).withIndex()) light(pair.first, pair.second, i * 9, 19)
                    add(SceneLayer("spark", 50, 49, 2, -1, 12, 3, honey))
                    add(SceneLayer("spark", 76, 48, -2, -1, 10, 15, honey))
                } else {
                    light(44, 30, 0); light(95, 39, 15); light(377, 30, 28); light(433, 31, 45)
                }
                for (i in 0..4) add(SceneLayer("snow", listOf(26, 74, 145, 339, 410)[i], 7,
                    -9, 42, 4 + i % 3, i * 7, snow))
            }
            "mid_autumn" -> {
                add(SceneLayer("glow", 54, 35, 0, 0, 64, 0, honey))
                add(SceneLayer("cloud", 24, 43, 69, -8, 60, 5, snow))
                add(SceneLayer("cloud", 21, 53, 58, -4, 40, 20, snow))
                light(126, 16, 27); light(419, 22, 46)
            }
            "dragon_boat" -> for (i in 0..5) add(SceneLayer("wave", if (i < 3) 30+i*31 else 300+i*23,
                44+i%3*6, 32, -6, 42, i*8, if (i % 2 == 0) snow else petal))
            else -> {
                val shape = when (key) {
                    "valentine", "qixi", "mothers_day" -> "heart"
                    "womens_day", "double_ninth", "teachers_day", "fathers_day" -> "petal"
                    "winter_solstice" -> "snow"
                    else -> "spark"
                }
                for (i in 0..5) add(SceneLayer(shape, listOf(28, 434, 104, 365, 65, 405)[i],
                    if (shape == "snow") 12 else 44, if (i % 2 == 0) 9 else -12,
                    if (shape == "snow") 34 else -26, 7+i, i*9, if (i % 2 == 0) petal else honey))
            }
        }
    }
}
