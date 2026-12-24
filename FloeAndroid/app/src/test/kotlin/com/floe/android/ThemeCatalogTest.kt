// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.io.File
import java.nio.file.Files
import kotlinx.coroutines.runBlocking
import org.junit.Test
import org.junit.Assert.*

class ThemeCatalogTest {
    private val simple = """{"format":"floe-theme","version":1,"id":"studio.harbor","name":"深海","light":"#15546A","dark":"#8DDBEC","primary":"#176587","secondary":"#58CFA4"}"""
    private val layer = """{"kind":"spark","x":68,"y":32,"dx":2,"dy":-8,"size":14,"delay":20,"color":"#FFCE61"}"""
    private fun themed(extra: String) = simple.dropLast(1) + "," + extra + "}"
    private fun parse(text: String) = parseTheme(text.toByteArray())

    @Test fun stableKeysAndHolidayIsolation() {
        val rows = parseStyles(File("src/main/assets/holidays/colors.csv").readText())
        val daily = rows.filterNot { it.seasonal }
        assertEquals(listOf("ocean", "pine", "amber", "iris"), daily.map { it.key })
        assertNull(currentStyle(rows, "spring_festival", true, null))
        assertNull(currentStyle(rows, "unknown", false, 1))
        assertEquals("pine", currentStyle(rows, "pine", false, 3)?.key)
        assertEquals("spring_festival", currentStyle(rows, "pine", true, 3)?.key)
        assertEquals("pine", currentStyle(rows, "pine", true, null)?.key)
        assertEquals("none", rows[7].motion)
        assertEquals("user:studio.harbor", parse(simple).style.key)
    }

    @Test fun ambientHonoursQuietDaysAndExplicitChoice() {
        val rows = parseStyles(File("src/main/assets/holidays/colors.csv").readText())
        assertEquals("snow", ambientFor(null, "snow", true))
        assertEquals("none", ambientFor(null, "auto", true))
        assertEquals("fireworks", ambientFor(rows[3], "snow", true))
        assertEquals("none", ambientFor(rows[3], "none", true))
        for (key in ambientKeys) {
            assertEquals("none", ambientFor(rows[7], key, true))
            for (row in rows) assertEquals("none", ambientFor(row, key, false))
        }
        for (slot in 20..22) assertEquals("snow", ambientFor(rows[slot], "auto", true))
        val custom = parse(themed(""""ambient":"snow","speed":150,"wind":-100,"density":3""")).style
        assertEquals("snow", ambientFor(custom, "auto", true))
        assertEquals("none", ambientFor(custom, "none", true))
        assertEquals("hearts", ambientFor(custom, "hearts", true))
        assertEquals(150, custom.speed)
        assertEquals(-100, custom.wind)
        assertEquals(3, custom.density)
    }

    @Test fun boundedLayerGrammar() {
        val good = themed(""""motion":"sway","wash":0,"durationMs":2400,"layers":[$layer],"corners":"compact","surface":"outline","interaction":"glow"""")
        val style = parse(good).style
        assertTrue(style.glow && style.compact && style.outline)
        assertEquals(-8, style.layers.single().dy)
        for (text in listOf(
            themed(""""layers":[$layer]"""), good.replace(layer, List(9) { layer }.joinToString(",")),
            good.replace("2400", "2401"), good.replace("2400", "800.0"), good.replace("2400", "\"800\""),
            good.replace("68", "481"), good.replace("-8", "-37"), good.replace("spark", "script"),
            good.replace("20,", "71,"), good.replace("14,", "1,"), good.replace("\"x\":", "\"x\":1,\"x\":"),
            themed(""""motion":"pulse","layers":[[]]"""), themed(""""script":"invalid""""), themed(""""wash":13"""),
            themed(""""wash":true"""), themed(""""wash":01"""), themed(""""i\u0064":"another.id""""),
            simple.replace("深海", "<a>"), simple.replace("深海", "\\u202E"), simple.replace("深海", "中".repeat(33)),
            simple.replace("studio.", "builtin."), simple.replace("studio.", "floe."), simple.replace("#15546A","#ffffff"),
            simple.replace("#8DDBEC","#111111"), themed(""""badgePNG":"AAAA""""), themed(""""texturePNG":"data:image""""),
        )) assertTrue(runCatching { parse(text) }.isFailure)
        assertTrue(runCatching { parseTheme(byteArrayOf(-1)) }.isFailure)
        assertTrue(runCatching { ByteArray(THEME_LIMIT + 1).inputStream().readTheme() }.isFailure)
    }

    @Test fun approvedGitHubInputsOnly() {
        val repo = "https://github.com/a/b"
        val raw = "https://raw.githubusercontent.com/a/b"
        assertEquals("$raw/HEAD/floe-theme.json", githubTheme("$repo/"))
        assertEquals("$raw/main/c/a.floeTheme", githubTheme("$repo/blob/main/c/a.floeTheme"))
        assertEquals("$raw/x/test.json", githubTheme("$raw/x/test.json"))
        for (url in listOf("$repo//", "$repo?query", "$repo#x", "$raw/a/../a.json", "$repo/blob/x/%41.json",
            "https://github.com:443/a/b", "https://github.com.invalid/a/b", "https://t@github.com/a/b",
            "http://github.com/a/b", "$raw/main/a.zip", "$raw/test.json", "$repo\\\\test", "$repo ")) {
            assertTrue(runCatching { githubTheme(url) }.isFailure)
        }
    }

    @Test fun applyReadBackReplaceAndRemove() = runBlocking {
        val dir = Files.createTempDirectory("themes").toFile()
        try {
            val store = ThemeStore(dir)
            val original = parse(simple)
            val update = parse(simple.replace("深海", "A"))
            store.publish(original, false)
            assertTrue(runCatching { store.publish(update, false) }.isFailure)
            assertArrayEquals(original.source, ThemeStore(dir).installed().single().source)
            store.publish(update, true)
            assertArrayEquals(update.source, ThemeStore(dir).installed().single().source)
            store.remove(update.style.key)
            assertTrue(dir.listFiles()!!.isEmpty())
        } finally {
            dir.deleteRecursively()
        }
    }
}
