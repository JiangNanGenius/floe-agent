// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.util.Base64
import kotlinx.serialization.json.Json

internal enum class TextOperation(val zh: String, val en: String) {
    PRETTY("格式化","Format"), COMPACT("压缩","Compact"), SORT("按键名排序","Sort keys"),
    B64("Base64 编码","Base64 encode"), UNB64("Base64 解码","Base64 decode"),
    URL("URL 编码","URL encode"), UNURL("URL 解码","URL decode");

    val inverse: TextOperation get() = when (this) {
        B64 -> UNB64
        UNB64 -> B64
        URL -> UNURL
        UNURL -> URL
        else -> this
    }
}

internal class ToolLimit : IllegalArgumentException()
internal class JsonPosition(val line: Int, val column: Int) : IllegalArgumentException()

internal object ToolboxText {
    const val LIMIT = 65536
    private const val HEX = "0123456789ABCDEF"
    private val jsonNumber = Regex("""-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?""")

    fun transform(text: String, op: TextOperation): String {
        if (text.length > LIMIT) throw ToolLimit()
        require(text.isNotEmpty())
        val bytes = text.encodeToByteArray(throwOnInvalidSequence = true)
        val result = when (op) {
            TextOperation.B64 -> Base64.getEncoder().encodeToString(bytes)
            TextOperation.UNB64 -> Base64.getDecoder().decode(text).decodeToString(throwOnInvalidSequence = true)
            TextOperation.URL -> buildString {
                for (b in bytes) {
                    val n = b.toInt() and 255
                    val c = n.toChar()
                    if (c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c in "-._~") append(c)
                    else append('%').append(HEX[n shr 4]).append(HEX[n and 15])
                    if (length > LIMIT) throw ToolLimit()
                }
            }
            TextOperation.UNURL -> {
                // A URL component, not form data. Preserve literal plus and reject invalid UTF-8.
                var read = 0
                var write = 0
                while (read < bytes.size) {
                    val b = bytes[read++]
                    if (b == '%'.code.toByte()) {
                        require(read + 2 <= bytes.size)
                        fun digit() = bytes[read++].toInt().toChar().digitToInt(16)
                        bytes[write++] = (digit() * 16 + digit()).toByte()
                    } else bytes[write++] = b
                }
                bytes.decodeToString(0, write, throwOnInvalidSequence = true)
            }
            else -> Formatter(text, op).format()
        }
        if (result.length > LIMIT) throw ToolLimit()
        return result
    }

    // Retain numeric lexemes, escaped strings and duplicate keys. Only object keys and string
    // literals need decoding. Don't build a potentially lossy map of the user's document.
    private class Formatter(val source: String, val mode: TextOperation) {
        var index = 0
        var nodes = 0

        fun format(): String {
            val result = value(0)
            spaces()
            if (index != source.length) invalid()
            return result
        }

        private fun invalid(): Nothing {
            val before = source.substring(0, index.coerceAtMost(source.length))
                .replace("\r\n", "\n").replace('\r', '\n')
            throw JsonPosition(before.count { it == '\n' } + 1,
                before.codePointCount(before.lastIndexOf('\n') + 1, before.length) + 1)
        }

        private fun spaces() {
            while (index < source.length && source[index] in " \n\r\t") index++
        }

        private fun take(c: Char): Boolean {
            if (source.getOrNull(index) != c) return false
            index++
            return true
        }

        private fun quoted(): String {
            val start = index
            if (!take('"')) invalid()
            while (index < source.length) {
                if (take('"')) return source.substring(start, index)
                if (take('\\')) {
                    if (take('u')) {
                        repeat(4) {
                            if (index == source.length || source[index] !in "0123456789abcdefABCDEF") invalid()
                            index++
                        }
                    } else {
                        if (index == source.length || source[index] !in "\\\"/bfnrt") invalid()
                        index++
                    }
                } else {
                    if (source[index] < ' ') invalid()
                    index++
                }
            }
            invalid()
        }

        private fun value(depth: Int): String {
            if (depth > 40 || ++nodes > 12000) throw ToolLimit()
            spaces()
            return when (val first = source.getOrNull(index)) {
                '{','[' -> {
                    index++
                    container(depth, first == '{')
                }
                '"' -> quoted()
                't','f','n' -> {
                    val literal = when (first) { 't' -> "true"; 'f' -> "false"; else -> "null" }
                    for (c in literal) if (!take(c)) invalid()
                    literal
                }
                else -> {
                    val token = jsonNumber.matchAt(source, index) ?: invalid()
                    index += token.value.length
                    token.value
                }
            }
        }

        private fun container(depth: Int, obj: Boolean): String {
            val close = if (obj) '}' else ']'
            val pretty = mode == TextOperation.PRETTY
            val indent = if (pretty) "\n" + "  ".repeat(depth + 1) else ""
            spaces()
            if (take(close)) return if (obj) "{}" else "[]"
            val parts = mutableListOf<Pair<String, String>>()
            var size = 2
            do {
                spaces()
                val key = if (obj) quoted() else ""
                spaces()
                if (obj && !take(':')) invalid()
                val prefix = if (!obj) "" else key + if (pretty) ": " else ":"
                val content = prefix + value(depth + 1)
                size += content.length + indent.length + if (parts.isEmpty()) 0 else 1
                if (size > LIMIT) throw ToolLimit()
                val sortKey = if (obj && mode == TextOperation.SORT) Json.decodeFromString<String>(key) else ""
                parts.add(sortKey to content)
                spaces()
                if (take(close)) break
                if (!take(',')) invalid()
            } while (true)
            if (obj && mode == TextOperation.SORT) parts.sortBy { it.first }
            return buildString {
                append(if (obj) '{' else '[')
                parts.forEachIndexed { i, entry ->
                    if (i != 0) append(',')
                    append(indent).append(entry.second)
                }
                if (pretty) append('\n').append("  ".repeat(depth))
                append(close)
            }
        }
    }
}
