// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.io.InputStream
import java.nio.ByteBuffer
import java.util.Base64
import java.util.zip.CRC32
import kotlin.math.pow
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonPrimitive

internal const val THEME_LIMIT = 256 * 1024
internal const val ORIGINAL = "floe"

internal val ambientKeys = listOf("auto", "none", "snow", "petals", "leaves", "fireflies",
    "confetti", "fireworks", "meteors", "hearts")

private val holidayWeather = listOf(
    "fireworks", "snow", "fireworks", "fireworks", "fireflies", "hearts", "petals", "none",
    "petals", "confetti", "petals", "confetti", "confetti", "fireflies", "meteors", "fireflies",
    "fireworks", "leaves", "fireflies", "leaves", "snow", "snow", "snow", "fireworks", "petals",
)

internal fun ambientFor(style: ThemeStyle?, preference: String, motionAllowed: Boolean): String = when {
    !motionAllowed || style?.slot == 7 || preference == "none" -> "none"
    style?.seasonal == true || preference == "auto" -> style?.ambient ?: "none"
    preference in ambientKeys -> preference
    else -> "none"
}

internal data class ThemeStyle(
    val key: String, val name: String, val english: String,
    val light: Int, val dark: Int, val primary: Int, val secondary: Int,
    val slot: Int? = null, val motion: String = "none", val author: String? = null,
    val ambient: String = "none", val density: Int = 2, val speed: Int = 100, val wind: Int = 15,
    val wash: Int = 6, val outline: Boolean = false, val compact: Boolean = false,
    val glow: Boolean = false, val durationMs: Int = 1600, val layers: List<ThemeLayer> = emptyList(),
) {
    val seasonal get() = slot != null && slot < 25
    fun title(zh: Boolean) = if (zh) name else english
}

private fun rgb(value: String): Int {
    require(value.matches(Regex("[0-9a-fA-F]{6}")))
    return value.toInt(16) or 0xff000000.toInt()
}

private fun luminance(color: Int): Double {
    fun channel(shift: Int): Double {
        val c = ((color shr shift) and 255) / 255.0
        return if (c <= .04045) c / 12.92 else ((c + .055) / 1.055).pow(2.4)
    }
    return .2126 * channel(16) + .7152 * channel(8) + .0722 * channel(0)
}

internal fun parseStyles(csv: String): List<ThemeStyle> {
    require(csv.endsWith('\n') && '\r' !in csv)
    val rows = csv.dropLast(1).split('\n').mapIndexed { slot, row ->
        val c = row.split(',')
        require(c.size == 9 && c[0] == slot.toString() && c[1].matches(Regex("[a-z][a-z_]*")))
        require(c[6] in setOf("sway", "pulse", "drift", "none"))
        require((c[6] == "none") == (slot == 7 || slot >= 25))
        ThemeStyle(c[1], c[7], c[8], rgb(c[2]), rgb(c[3]), rgb(c[4]), rgb(c[5]), slot, c[6],
            ambient = holidayWeather.getOrNull(slot) ?: "none",
            durationMs = when (c[1]) {
                "spring_festival" -> 1900
                "christmas_eve" -> 2100
                "mid_autumn" -> 2250
                else -> 1600
            })
    }
    require(rows.size == 29 && rows.map { it.key }.toSet().size == rows.size)
    require(rows.drop(25).map { it.key } == listOf("ocean", "pine", "amber", "iris"))
    return rows
}

internal fun currentStyle(rows: List<ThemeStyle>, daily: String, automatic: Boolean, holiday: Int?): ThemeStyle? {
    if (automatic && holiday != null) return rows.firstOrNull { it.seasonal && it.slot == holiday }
    return rows.firstOrNull { !it.seasonal && it.key == daily }
}

internal fun InputStream.readTheme(): ByteArray {
    val buffer = ByteArray(THEME_LIMIT + 1)
    var count = 0
    while (count < buffer.size) {
        val n = read(buffer, count, buffer.size - count)
        if (n == -1) break
        require(n > 0)
        count += n
    }
    require(count in 1..THEME_LIMIT)
    return buffer.copyOf(count)
}

internal fun themeFile(name: String) = name.endsWith(".floeTheme") || name.endsWith(".json")

internal fun githubTheme(input: String): String {
    val url = input
    require(url.length in 1..2048)
    val web = "https://github.com/"
    val raw = "https://raw.githubusercontent.com/"
    val pretty = url.startsWith(web)
    require(pretty || url.startsWith(raw))
    val path = url.removePrefix(if (pretty) web else raw)
    val segments = path.split('/')
    val repo = pretty && (segments.size == 2 || segments.size == 3 && segments.last().isEmpty())
    val parts = if (repo) segments.take(2) else segments
    require(parts.all { it != "." && it != ".." && it.matches(Regex("[a-zA-Z0-9._-]+")) })
    if (repo) return raw + parts.joinToString("/") + "/HEAD/floe-theme.json"
    require(themeFile(parts.last()))
    if (!pretty) {
        require(parts.size >= 4)
        return url
    }
    require(parts.size >= 5 && parts[2] == "blob")
    return raw + (parts.take(2) + parts.drop(3)).joinToString("/")
}

internal data class ThemeLayer(val kind: String, val x: Int, val y: Int, val dx: Int, val dy: Int,
    val size: Int, val delay: Int, val color: Int)

internal class ThemePackage(val style: ThemeStyle, val source: ByteArray, val ribbon: ByteArray?,
    val badge: ByteArray?, val texture: ByteArray?)

// Parse the flat grammar before converting to a map. Escaped keys must not bypass duplicate checks.
private class ThemeObject(val raw: String) {
    var offset = 0
    private fun eat(c: Char): Boolean {
        while (raw.getOrNull(offset)?.let { it in " \t\r\n" } == true) offset++
        if (raw.getOrNull(offset) != c) return false
        offset++
        return true
    }

    private fun string(): String {
        require(eat('"'))
        val start = offset - 1
        while (offset < raw.length) {
            when (val c = raw[offset++]) {
                '\\' -> offset++
                '"' -> return Json.parseToJsonElement(raw.substring(start, offset)).jsonPrimitive.content
                else -> require(c >= ' ')
            }
        }
        error("Unclosed string")
    }

    val layers = mutableListOf<ThemeLayer>()

    private fun number(): String {
        val start = offset
        eat('-')
        // eat also skips whitespace before a token, never inside it.
        val digits = offset
        while (offset < raw.length && raw[offset] in '0'..'9') offset++
        require(offset > digits && (offset - digits == 1 || raw[digits] != '0'))
        return raw.substring(start, offset).trimStart().also { it.toInt() }
    }

    private fun layer(): ThemeLayer {
        require(eat('{'))
        val m = mutableMapOf<String, String>()
        do {
            val key = string()
            require(key in setOf("kind", "x", "y", "dx", "dy", "size", "delay", "color") && key !in m && eat(':'))
            m[key] = if (key == "kind" || key == "color") string() else number()
        } while (eat(','))
        require(eat('}') && m.size == 8)
        fun n(key: String, range: IntRange) = m.getValue(key).toInt().also { require(it in range) }
        val kind = m.getValue("kind")
        require(kind in setOf("spark","glow","snow","cloud"))
        val color = m.getValue("color")
        require(color.startsWith("#"))
        return ThemeLayer(kind, n("x", 0..480), n("y", 0..72), n("dx", -80..80), n("dy", -36..36),
            n("size", 2..64), n("delay", 0..70), rgb(color.drop(1)))
    }

    fun decode(): Map<String, String> {
        require(eat('{'))
        val fields = mutableMapOf<String, String>()
        do {
            val key = string()
            require(key !in fields && eat(':'))
            fields[key] = when (key) {
                "version","durationMs","wash","density","speed","wind" -> number()
                "format","id","name","nameEn","author","light","dark","primary","secondary",
                "ambient","ribbonPNG","badgePNG","texturePNG","surface","corners","motion","interaction" -> string()
                "layers" -> {
                    require(eat('['))
                    if (!eat(']')) {
                        do {
                            require(layers.size < 8)
                            layers += layer()
                        } while (eat(','))
                        require(eat(']'))
                    }
                    ""
                }
                else -> error("Unknown key")
            }
        } while (eat(','))
        require(eat('}') && raw.substring(offset).all { it in " \t\r\n" })
        return fields
    }
}

internal fun parseTheme(bytes: ByteArray): ThemePackage {
    require(bytes.size in 1..THEME_LIMIT)
    val reader = ThemeObject(bytes.decodeToString(throwOnInvalidSequence = true))
    val fields = reader.decode()
    require(fields["format"] == "floe-theme" && fields["version"] == "1")
    val id = fields.getValue("id")
    require(id.length <= 64 && id.matches(Regex("[a-z][a-z0-9_-]*(\\.[a-z][a-z0-9_-]*)+")))
    require(!id.startsWith("floe.") && !id.startsWith("builtin."))
    fun label(raw: String): String {
        require(raw.none { it.isISOControl() || it in '\u2028'..'\u2029' || it in "<>" || it in '\u202a'..'\u202e' ||
            it in '\u2066'..'\u2069' || it == '\u061c' || it in '\u200e'..'\u200f' })
        val clean = raw.trim()
        require(clean.encodeToByteArray(throwOnInvalidSequence = true).size in 1..96)
        require(!clean.contains("://") && !Regex("(javascript|data|file|vbscript):", RegexOption.IGNORE_CASE).containsMatchIn(clean))
        return clean
    }
    fun color(key: String): Int {
        val v = fields.getValue(key)
        require(v.startsWith("#"))
        return rgb(v.drop(1))
    }
    val name = label(fields.getValue("name"))
    fun choice(key: String, vararg choices: String) = (fields[key] ?: choices.first()).also { require(it in choices) }
    val motion = choice("motion", "none", "sway", "pulse", "drift")
    require(reader.layers.isEmpty() || motion != "none")
    val style = ThemeStyle("user:" + id, name, fields["nameEn"]?.let(::label) ?: name,
        color("light"), color("dark"), color("primary"), color("secondary"),
        author = fields["author"]?.let(::label), motion = motion, layers = reader.layers,
        ambient = (fields["ambient"] ?: "none").also { require(it != "auto" && it in ambientKeys) },
        density = (fields["density"]?.toInt() ?: 2).also { require(it in 1..3) },
        speed = (fields["speed"]?.toInt() ?: 100).also { require(it in 50..150) },
        wind = (fields["wind"]?.toInt() ?: 15).also { require(it in -100..100) },
        durationMs = (fields["durationMs"]?.toInt() ?: 1600).also { require(it in 800..2400) },
        wash = (fields["wash"]?.toInt() ?: 6).also { require(it in 0..12) },
        compact = choice("corners", "round", "compact") == "compact",
        outline = choice("surface", "soft", "outline") == "outline",
        glow = choice("interaction", "none", "glow") == "glow")
    require(1.05 / (luminance(style.light) + .05) >= 4.5)
    require((luminance(style.dark) + .05) / (luminance(0x14161a) + .05) >= 4.5)
    return ThemePackage(style, bytes, fields["ribbonPNG"]?.let { staticPng(it, 480, 72) },
        fields["badgePNG"]?.let { staticPng(it, 128, 128) }, fields["texturePNG"]?.let { staticPng(it, 256, 256) })
}

// Bound the decoder before handing the image to BitmapFactory. No remote resources or animation.
private fun staticPng(value: String, width: Int, height: Int): ByteArray {
    val bytes = Base64.getDecoder().decode(value)
    require(Base64.getEncoder().encodeToString(bytes) == value)
    val buf = ByteBuffer.wrap(bytes)
    require(buf.long == 0x89504E470D0A1A0AuL.toLong())
    val data = java.io.ByteArrayOutputStream()
    var previous = ""
    var palette = false
    while (buf.remaining() >= 12) {
        val first = buf.position() == 8
        val length = buf.int
        require(length in 0..buf.remaining() - 8)
        val pos = buf.position()
        val kind = String(bytes, pos, 4, Charsets.US_ASCII)
        require(kind.all { it in 'a'..'z' || it in 'A'..'Z' })
        val crc = CRC32().apply { update(bytes, pos, length + 4) }.value.toInt()
        buf.position(pos + 4 + length)
        require(buf.int == crc)
        if (first) require(kind == "IHDR")
        when (kind) {
            "IHDR" -> require(first && length == 13 && buf.getInt(pos + 4) == width &&
                buf.getInt(pos + 8) == height && buf.getInt(pos + 12) == 0x08060000 && bytes[pos + 16] == 0.toByte())
            "acTL", "fcTL", "fdAT", "tRNS" -> error("Animated image")
            "PLTE" -> {
                require(!palette && length in 1..768 && length % 3 == 0 && data.size() == 0)
                palette = true
            }
            "IDAT" -> {
                require(data.size() == 0 || previous == kind)
                data.write(bytes, pos + 4, length)
            }
            "IEND" -> {
                require(length == 0 && !buf.hasRemaining())
                val stride = width * 4 + 1
                val raw = ByteArray(stride * height + 1)
                val stream = java.util.zip.Inflater()
                try {
                    stream.setInput(data.toByteArray())
                    require(stream.inflate(raw) == raw.size - 1 && stream.finished() && stream.remaining == 0)
                    require((0 until height).all { raw[it * stride].toInt() in 0..4 })
                } finally {
                    stream.end()
                }
                return bytes
            }
            else -> require(kind.first().isLowerCase())
        }
        previous = kind
    }
    error("Incomplete image")
}
