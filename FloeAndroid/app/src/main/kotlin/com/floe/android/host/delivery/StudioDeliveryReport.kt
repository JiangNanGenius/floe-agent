// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.ByteArrayOutputStream
import java.nio.charset.Charset
import java.util.Locale
import java.util.zip.Inflater

internal data class PdfInspection(
    val pageCount: Int,
    val normalizedText: String,
)

/**
 * Pure-JVM PDF read-back verifier mirroring `StudioDeliveryPackage.inspectPDF`.
 *
 * Validates header/trailer, absence of encryption, page tree (1…200 pages),
 * MediaBox dimensions (>100×100 pt), per-page extractable text, and the
 * presence of the exact source revision, project UUID and draft/final marker.
 * Supports FlateDecode content/CMap streams, hex & literal strings, `Tj`/`TJ`/
 * `'`/`"` operators and `ToUnicode` `bfchar`/`bfrange` tables (as emitted by
 * CoreGraphics `UIGraphicsPDFRenderer`).
 */
internal object StudioDeliveryReport {
    private const val MAX_PDF_BYTES = StudioDeliveryLimits.PER_FILE_BYTES
    private const val MAX_TEXT_UTF8 = 1_000_000

    fun inspect(
        bytes: ByteArray,
        expectedRevision: String,
        projectId: String,
        draft: Boolean,
        language: String,
    ): PdfInspection {
        if (bytes.size < 16 || bytes.size > MAX_PDF_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "pdf size")
        }
        val header = bytes.copyOfRange(0, minOf(16, bytes.size)).toString(Charsets.ISO_8859_1)
        if (!header.startsWith("%PDF-")) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "pdf header")
        }
        val tailStart = maxOf(0, bytes.size - 2_048)
        val tail = bytes.copyOfRange(tailStart, bytes.size).toString(Charsets.ISO_8859_1)
        if (!tail.contains("%%EOF")) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "pdf eof")
        }
        if (Regex("/Encrypt\\b").containsMatchIn(tail)) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "encrypted pdf")
        }

        val objects = parseObjects(bytes)
        val catalog = objects.values.firstOrNull { it.dict?.name("/Type") == "Catalog" }
            ?: throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "catalog")
        val pagesRootRef = catalog.dict?.ref("/Pages")
            ?: throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "pages root")
        val pages = mutableListOf<PageNode>()
        collectPages(pagesRootRef, objects, pages, inherited = PageInherited(), depth = 0)
        if (pages.isEmpty() || pages.size > StudioDeliveryLimits.MAX_REPORT_PAGES) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "page count")
        }

        val fullText = StringBuilder()
        for (page in pages) {
            val mediaBox = page.inherited.mediaBox
                ?: throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "mediaBox")
            if (mediaBox.size != 4) throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "mediaBox")
            val width = mediaBox[2] - mediaBox[0]
            val height = mediaBox[3] - mediaBox[1]
            if (!(width > 100.0) || !(height > 100.0)) {
                throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "page bounds")
            }
            val fonts = resolveFonts(page.inherited.resources, objects)
            val content = pageContents(page.dict, objects)
            val pageText = extractText(content, fonts)
            if (pageText.trim().isEmpty()) {
                throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "empty page text")
            }
            if (fullText.length + pageText.length > MAX_TEXT_UTF8) {
                throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "text budget")
            }
            fullText.append(pageText).append('\n')
        }

        val compact = buildString(fullText.length) {
            for (ch in fullText) {
                if (!ch.isWhitespace()) append(ch.lowercaseChar())
            }
        }
        val revisionNeedle = expectedRevision.lowercase(Locale.ROOT)
        val idNeedle = projectId.lowercase(Locale.ROOT)
        if (!compact.contains(revisionNeedle) ||
            (!compact.contains(idNeedle) && !compact.contains(idNeedle.replace("-", "")))
        ) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "identity mismatch")
        }
        val primaryMarker = if (language == "zh-Hans") {
            if (draft) "草稿" else "成品"
        } else {
            if (draft) "draft" else "final"
        }
        val fallbackMarker = if (draft) {
            if (primaryMarker == "draft") "草稿" else "draft"
        } else {
            if (primaryMarker == "final") "成品" else "final"
        }
        if (!compact.contains(primaryMarker) && !compact.contains(fallbackMarker)) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "status marker")
        }
        return PdfInspection(pageCount = pages.size, normalizedText = compact)
    }

    fun inspectFile(
        file: java.io.File,
        expectedRevision: String,
        projectId: String,
        draft: Boolean,
        language: String,
    ): PdfInspection {
        if (!file.isFile || file.length() <= 0 || file.length() > MAX_PDF_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "pdf file")
        }
        return inspect(file.readBytes(), expectedRevision, projectId, draft, language)
    }

    // ------------------------------------------------------------------
    // Minimal, bounded PDF object/stream reader
    // ------------------------------------------------------------------

    private data class PdfObject(
        val number: Int,
        val dict: PdfDict?,
        val stream: ByteArray?,
        val array: List<PdfValue>? = null,
        val scalar: PdfValue? = null,
    )

    private data class PageInherited(
        val mediaBox: List<Double>? = null,
        val resources: PdfDict? = null,
    )

    private data class ResolvedFont(
        val cmap: Map<String, String>,
        val codeLengths: List<Int>,
        val singleByte: Boolean,
    )

    private sealed interface PdfValue {
        data class Num(val value: Double) : PdfValue
        data class Str(val value: String) : PdfValue
        data class Name(val value: String) : PdfValue
        data class Ref(val number: Int) : PdfValue
        data class Arr(val items: List<PdfValue>) : PdfValue
        data class Obj(val dict: PdfDict) : PdfValue
        data object Null : PdfValue
    }

    private class PdfDict(private val entries: Map<String, PdfValue>) {
        private fun lookup(key: String): PdfValue? = entries[key.removePrefix("/")]
        fun name(key: String): String? = (lookup(key) as? PdfValue.Name)?.value
        fun ref(key: String): Int? = (lookup(key) as? PdfValue.Ref)?.number
        fun dict(key: String): PdfDict? = (lookup(key) as? PdfValue.Obj)?.dict
        fun arr(key: String): List<PdfValue>? = (lookup(key) as? PdfValue.Arr)?.items
        fun raw(key: String): PdfValue? = lookup(key)
        fun keys(): Set<String> = entries.keys
    }

    private data class PageNode(
        val number: Int,
        val dict: PdfDict,
        val inherited: PageInherited,
    )

    private fun collectPages(
        number: Int,
        objects: Map<Int, PdfObject>,
        out: MutableList<PageNode>,
        inherited: PageInherited,
        depth: Int,
    ) {
        if (depth > 32 || out.size > StudioDeliveryLimits.MAX_REPORT_PAGES) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "page tree depth/count")
        }
        val node = objects[number] ?: throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "missing page node")
        val dict = node.dict ?: throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "page dict")
        val media = dict.arr("MediaBox")?.mapNotNull { (it as? PdfValue.Num)?.value }
            ?: inherited.mediaBox
        val resources = dict.dict("Resources")
            ?: dict.ref("Resources")?.let { objects[it]?.dict }
            ?: inherited.resources
        when (dict.name("/Type")) {
            "Pages" -> {
                val kids = dict.arr("Kids") ?: throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "kids")
                for (kid in kids) {
                    val ref = kid as? PdfValue.Ref ?: throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "kid ref")
                    collectPages(ref.number, objects, out, PageInherited(media, resources), depth + 1)
                }
            }
            "Page" -> out += PageNode(node.number, dict, PageInherited(media, resources))
            else -> throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "page type")
        }
    }

    private fun resolveFonts(resources: PdfDict?, objects: Map<Int, PdfObject>): Map<String, ResolvedFont> {
        if (resources == null) return emptyMap()
        val fontDict = resources.dict("Font")
            ?: resources.ref("Font")?.let { objects[it]?.dict }
            ?: return emptyMap()
        val result = HashMap<String, ResolvedFont>()
        for (key in fontDict.keys()) {
            val fontObj = when (val v = fontDict.raw(key)) {
                is PdfValue.Ref -> objects[v.number]
                is PdfValue.Obj -> PdfObject(-1, v.dict, null)
                else -> null
            } ?: continue
            val dict = fontObj.dict ?: continue
            val cmap = dict.ref("ToUnicode")?.let { objects[it]?.stream }?.let { parseToUnicode(it) }.orEmpty()
            val lengths = cmap.keys.map { it.length / 2 }.distinct().sorted()
            val encoding = dict.name("Encoding")
            val single = cmap.isEmpty() || lengths == listOf(1) ||
                encoding == "WinAnsiEncoding" || encoding == "MacRomanEncoding"
            result[key] = ResolvedFont(cmap, lengths.ifEmpty { listOf(1) }, single)
        }
        return result
    }

    private fun pageContents(dict: PdfDict, objects: Map<Int, PdfObject>): ByteArray {
        val raw = dict.raw("Contents") ?: return ByteArray(0)
        val out = ByteArrayOutputStream()
        fun appendStream(obj: PdfObject?) {
            val stream = obj?.stream ?: return
            if (out.size() + stream.size > 64 * 1024 * 1024) {
                throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "content stream budget")
            }
            out.write(stream)
            out.write('\n'.code)
        }
        when (raw) {
            is PdfValue.Ref -> appendStream(objects[raw.number])
            is PdfValue.Arr -> raw.items.forEach { item ->
                if (item is PdfValue.Ref) appendStream(objects[item.number])
            }
            else -> Unit
        }
        return out.toByteArray()
    }

    private fun parseObjects(bytes: ByteArray): Map<Int, PdfObject> {
        val latin = bytes.toString(Charsets.ISO_8859_1)
        val result = HashMap<Int, PdfObject>()
        val objRegex = Regex("(?m)(?<![0-9])(\\d+)\\s+(\\d+)\\s+obj\\b")
        var searchFrom = 0
        while (searchFrom < latin.length) {
            val m = objRegex.find(latin, searchFrom) ?: break
            val number = m.groupValues[1].toIntOrNull()
            var start = m.range.last + 1
            while (start < latin.length && latin[start].isWhitespace()) start++
            if (number == null || number <= 0) {
                searchFrom = start
                continue
            }
            val dictClose = if (latin.startsWith("<<", start)) {
                runCatching {
                    ValueParser(latin, start).let { parser ->
                        parser.parseValue()
                        parser.position
                    }
                }.getOrNull()
            } else {
                null
            }
            val headerSlice = dictClose?.let { latin.substring(start, minOf(it, start + 65_536)) }
            val streamPos = dictClose?.let { pos ->
                var cursor = pos
                while (cursor < latin.length && latin[cursor].isWhitespace()) cursor++
                if (latin.startsWith("stream", cursor)) cursor else -1
            } ?: -1
            val end = if (streamPos >= 0 && headerSlice != null) {
                val length = Regex("/Length\\s+(\\d+)\\b").find(headerSlice)
                    ?.groupValues?.get(1)?.toIntOrNull()
                var dataStart = streamPos + "stream".length
                if (dataStart < latin.length && latin[dataStart] == '\r') dataStart++
                if (dataStart < latin.length && latin[dataStart] == '\n') dataStart++
                val afterData = if (length != null && dataStart + length <= latin.length) {
                    dataStart + length
                } else {
                    latin.indexOf("endstream", dataStart).takeIf { it >= 0 }?.plus("endstream".length)
                }
                val searchEnd = afterData ?: latin.length
                latin.indexOf("endobj", searchEnd).takeIf { it >= 0 } ?: searchEnd
            } else {
                latin.indexOf("endobj", start).takeIf { it >= 0 } ?: latin.length
            }
            val body = latin.substring(start, minOf(end, start + 32 * 1024 * 1024))
            result[number] = parseObjectBody(number, body, bytes, start)
            searchFrom = (end + "endobj".length).coerceAtMost(latin.length)
        }
        return result
    }

    private fun parseObjectBody(number: Int, body: String, rawBytes: ByteArray, bodyStart: Int): PdfObject {
        val trimmed = body.trimStart()
        if (!trimmed.startsWith("<<")) {
            val parser = ValueParser(trimmed)
            val value = parser.parseValue()
            return when (value) {
                is PdfValue.Arr -> PdfObject(number, null, null, array = value.items)
                else -> PdfObject(number, null, null, scalar = value)
            }
        }
        val parser = ValueParser(body)
        val parsed = try {
            parser.parseValue() as? PdfValue.Obj
        } catch (e: StudioDeliveryException) {
            throw e
        } catch (e: Exception) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "dict parse", e)
        } ?: throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "expected dict")
        val dict = parsed.dict
        var keywordPos = parser.position
        while (keywordPos < body.length && body[keywordPos].isWhitespace()) keywordPos++
        if (!body.startsWith("stream", keywordPos)) return PdfObject(number, dict, null)

        var dataStart = keywordPos + "stream".length
        if (dataStart < body.length && body[dataStart] == '\r') dataStart++
        if (dataStart < body.length && body[dataStart] == '\n') dataStart++
        val lengthValue = dict.raw("Length")
        val declaredLength = (lengthValue as? PdfValue.Num)?.value?.toInt()
        val absoluteStart = bodyStart + dataStart
        var streamBytes: ByteArray? = null
        if (declaredLength != null && declaredLength >= 0 && absoluteStart + declaredLength <= rawBytes.size) {
            streamBytes = rawBytes.copyOfRange(absoluteStart, absoluteStart + declaredLength)
        } else {
            val endStream = body.indexOf("endstream", dataStart)
            if (endStream >= 0) {
                var stop = endStream
                while (stop > dataStart && (body[stop - 1] == '\n' || body[stop - 1] == '\r')) stop--
                streamBytes = rawBytes.copyOfRange(bodyStart + dataStart, bodyStart + stop)
            }
        }
        val decoded = streamBytes?.let { decodeFilters(it, dict) }
        return PdfObject(number, dict, decoded)
    }

    private fun decodeFilters(data: ByteArray, dict: PdfDict): ByteArray {
        val filters = when (val f = dict.raw("Filter")) {
            is PdfValue.Name -> listOf(f.value)
            is PdfValue.Arr -> f.items.mapNotNull { (it as? PdfValue.Name)?.value }
            else -> emptyList()
        }
        var current = data
        for (filter in filters) {
            current = when (filter) {
                "FlateDecode", "Fl" -> inflateBounded(current)
                "ASCIIHexDecode", "AHx" -> {
                    val hex = current.toString(Charsets.ISO_8859_1).substringBefore('>')
                        .filter { !it.isWhitespace() }
                    val padded = if (hex.length % 2 == 1) hex + "0" else hex
                    ByteArray(padded.length / 2) { i ->
                        padded.substring(i * 2, i * 2 + 2).toInt(16).toByte()
                    }
                }
                else -> throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "unsupported filter $filter")
            }
        }
        return current
    }

    private fun inflateBounded(data: ByteArray): ByteArray {
        val inflater = Inflater()
        return try {
            inflater.setInput(data)
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(16 * 1024)
            while (!inflater.finished()) {
                val count = try {
                    inflater.inflate(buffer)
                } catch (e: Exception) {
                    throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "flate", e)
                }
                if (count == 0) {
                    if (inflater.needsInput() || inflater.needsDictionary()) break
                } else {
                    if (out.size() + count > 64 * 1024 * 1024) {
                        throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "flate budget")
                    }
                    out.write(buffer, 0, count)
                }
            }
            out.toByteArray()
        } finally {
            inflater.end()
        }
    }

    // ------------------------------------------------------------------
    // ToUnicode CMap + text operators
    // ------------------------------------------------------------------

    private fun parseToUnicode(stream: ByteArray): Map<String, String> {
        val text = stream.toString(Charsets.ISO_8859_1)
        val map = HashMap<String, String>()
        val tokenRegex = Regex("<([0-9A-Fa-f\\s]+)>|\\[|\\]|beginbfchar|endbfchar|beginbfrange|endbfrange")
        val tokens = tokenRegex.findAll(text).map { it.value }.toList()
        var index = 0
        fun hexToken(i: Int): String? = tokens.getOrNull(i)?.takeIf { it.startsWith("<") }
            ?.removePrefix("<")?.removeSuffix(">")?.filter { !it.isWhitespace() }?.uppercase(Locale.ROOT)

        fun decodeUtf16Be(hex: String): String {
            val clean = if (hex.length % 4 == 0) hex else hex.padStart(((hex.length + 3) / 4) * 4, '0')
            val units = ArrayList<Char>(clean.length / 4)
            var i = 0
            while (i + 4 <= clean.length) {
                val code = clean.substring(i, i + 4).toIntOrNull(16) ?: return ""
                units += code.toChar()
                i += 4
            }
            return String(units.toCharArray())
        }

        while (index < tokens.size) {
            when (tokens[index]) {
                "beginbfchar" -> {
                    index++
                    while (index < tokens.size && tokens[index] != "endbfchar") {
                        val src = hexToken(index)
                        val dst = hexToken(index + 1)
                        if (src != null && dst != null) {
                            map[src] = decodeUtf16Be(dst)
                            index += 2
                        } else {
                            index++
                        }
                    }
                }
                "beginbfrange" -> {
                    index++
                    while (index < tokens.size && tokens[index] != "endbfrange") {
                        val low = hexToken(index)
                        val high = hexToken(index + 1)
                        if (low == null || high == null) {
                            index++
                            continue
                        }
                        val width = low.length
                        val start = low.toLongOrNull(16) ?: 0L
                        val end = high.toLongOrNull(16) ?: 0L
                        if (end < start || end - start > 65_536) {
                            index += 3
                            continue
                        }
                        val dstToken = tokens.getOrNull(index + 2)
                        if (dstToken == "[") {
                            var cursor = index + 3
                            var code = start
                            while (cursor < tokens.size && tokens[cursor] != "]" && code <= end) {
                                val item = hexToken(cursor)
                                if (item != null) {
                                    map[code.toString(16).uppercase(Locale.ROOT).padStart(width, '0')] = decodeUtf16Be(item)
                                    code++
                                }
                                cursor++
                            }
                            index = cursor + 1
                        } else {
                            val base = hexToken(index + 2)
                            if (base != null) {
                                val baseValue = base.toLongOrNull(16) ?: 0L
                                for (code in start..end) {
                                    val dstHex = (baseValue + (code - start)).toString(16)
                                        .uppercase(Locale.ROOT).padStart(base.length, '0')
                                    map[code.toString(16).uppercase(Locale.ROOT).padStart(width, '0')] = decodeUtf16Be(dstHex)
                                }
                            }
                            index += 3
                        }
                    }
                }
                else -> index++
            }
        }
        return map
    }

    private fun extractText(content: ByteArray, fonts: Map<String, ResolvedFont>): String {
        val text = content.toString(Charsets.ISO_8859_1)
        val out = StringBuilder()
        var inText = false
        var inArray = false
        var currentFont: ResolvedFont? = null
        var index = 0
        var pending: ByteArray? = null
        var lastTokenWasString = false

        fun emit(raw: ByteArray) {
            val font = currentFont
            val decoded = when {
                font == null -> decodeSingleByte(raw)
                font.cmap.isNotEmpty() -> decodeWithCmap(raw, font)
                else -> decodeSingleByte(raw)
            }
            out.append(decoded)
        }

        fun flushPending() {
            pending?.let { if (inText) emit(it) }
            pending = null
            lastTokenWasString = false
        }

        while (index < text.length) {
            val ch = text[index]
            when {
                ch == '%' -> {
                    flushPending()
                    while (index < text.length && text[index] != '\n' && text[index] != '\r') index++
                }
                ch == '<' && index + 1 < text.length && text[index + 1] == '<' -> {
                    flushPending()
                    index += 2
                }
                ch == '<' -> {
                    val close = text.indexOf('>', index + 1)
                    if (close < 0) break
                    val hex = text.substring(index + 1, close).filter { !it.isWhitespace() }
                    pending = hexToBytes(if (hex.length % 2 == 1) hex + "0" else hex)
                    lastTokenWasString = true
                    if (inArray) flushPending()
                    index = close + 1
                }
                ch == '(' -> {
                    val parsed = readLiteralString(text, index)
                    pending = parsed.first
                    lastTokenWasString = true
                    if (inArray) flushPending()
                    index = parsed.second
                }
                ch == '/' -> {
                    flushPending()
                    val end = readNameEnd(text, index + 1)
                    val name = text.substring(index + 1, end)
                    var cursor = end
                    while (cursor < text.length && text[cursor].isWhitespace()) cursor++
                    var numEnd = cursor
                    while (numEnd < text.length && (text[numEnd].isDigit() || text[numEnd] == '.' || text[numEnd] == '-')) numEnd++
                    var afterNum = numEnd
                    while (afterNum < text.length && text[afterNum].isWhitespace()) afterNum++
                    if (numEnd > cursor && afterNum + 2 <= text.length && text.startsWith("Tf", afterNum)) {
                        currentFont = fonts[name]
                        index = afterNum + 2
                    } else {
                        index = end
                    }
                }
                ch.isLetter() || ch == '\'' || ch == '"' -> {
                    val end = readOperatorEnd(text, index)
                    val op = text.substring(index, end)
                    if (op == "TJ" || op == "Tj" || op == "'" || op == "\"") {
                        flushPending()
                        if (inText && (op == "'" || op == "\"")) out.append('\n')
                    } else {
                        flushPending()
                        if (inText && (op == "Td" || op == "TD" || op == "T*" || op == "Tm")) {
                            if (out.isNotEmpty() && out.last() != '\n' && out.last() != ' ') out.append(' ')
                        }
                    }
                    if (op == "BT") {
                        inText = true
                        currentFont = null
                    } else if (op == "ET") {
                        inText = false
                        out.append('\n')
                    }
                    index = end
                }
                ch == '[' -> {
                    flushPending()
                    inArray = true
                    index++
                }
                ch == ']' -> {
                    flushPending()
                    inArray = false
                    index++
                }
                ch.isDigit() || ch == '-' || ch == '+' || ch == '.' -> {
                    // Numeric operand: in a TJ array a large negative adjustment is a word space.
                    val start = index
                    while (index < text.length &&
                        (text[index].isDigit() || text[index] in "+-.")
                    ) index++
                    if (inArray && lastTokenWasString) {
                        val adjustment = text.substring(start, index).toDoubleOrNull() ?: 0.0
                        if (adjustment <= -180.0 && out.isNotEmpty() && out.last() != ' ') out.append(' ')
                    }
                    lastTokenWasString = false
                }
                else -> {
                    if (!ch.isWhitespace()) lastTokenWasString = false
                    index++
                }
            }
        }
        return out.toString()
    }

    private fun decodeWithCmap(raw: ByteArray, font: ResolvedFont): String {
        if (font.cmap.isEmpty()) return decodeSingleByte(raw)
        val hex = with(StudioDeliveryZip) { raw.toHex() }.uppercase(Locale.ROOT)
        val out = StringBuilder()
        var pos = 0
        while (pos < hex.length) {
            var matched = false
            for (len in font.codeLengths.sortedDescending()) {
                if (pos + len * 2 <= hex.length) {
                    val piece = hex.substring(pos, pos + len * 2)
                    val mapped = font.cmap[piece]
                    if (mapped != null) {
                        out.append(mapped)
                        pos += len * 2
                        matched = true
                        break
                    }
                }
            }
            if (!matched) {
                // Unmapped glyph: skip its code unit rather than leaking glyph IDs.
                pos += (font.codeLengths.firstOrNull() ?: 1) * 2
            }
        }
        return out.toString()
    }

    private fun decodeSingleByte(raw: ByteArray): String {
        // WinAnsi overlaps ISO-8859-1 for ASCII/Latin-1; map the 0x80–0x9F CP1252 specials.
        val cp1252 = Charset.forName("windows-1252")
        return String(raw, cp1252)
    }

    private fun hexToBytes(hex: String): ByteArray {
        if (hex.isEmpty()) return ByteArray(0)
        if (!hex.all { it.isDigit() || it in 'a'..'f' || it in 'A'..'F' }) return ByteArray(0)
        return ByteArray(hex.length / 2) { i ->
            ((hex[i * 2].digitToInt(16) shl 4) or hex[i * 2 + 1].digitToInt(16)).toByte()
        }
    }

    private fun readLiteralString(text: String, start: Int): Pair<ByteArray, Int> {
        val out = ByteArrayOutputStream()
        var depth = 1
        var i = start + 1
        while (i < text.length && depth > 0) {
            val c = text[i]
            when (c) {
                '\\' -> {
                    i++
                    if (i >= text.length) break
                    when (val esc = text[i]) {
                        'n' -> out.write('\n'.code)
                        'r' -> out.write('\r'.code)
                        't' -> out.write('\t'.code)
                        'b' -> out.write(8)
                        'f' -> out.write(12)
                        '(', ')', '\\' -> out.write(esc.code)
                        '\r' -> {
                            if (i + 1 < text.length && text[i + 1] == '\n') i++
                        }
                        '\n' -> Unit
                        in '0'..'7' -> {
                            var value = esc.digitToInt(8)
                            var count = 1
                            while (count < 3 && i + 1 < text.length && text[i + 1] in '0'..'7') {
                                i++
                                value = (value shl 3) + text[i].digitToInt(8)
                                count++
                            }
                            out.write(value and 0xff)
                        }
                        else -> out.write(esc.code)
                    }
                }
                '(' -> {
                    depth++
                    out.write(c.code)
                }
                ')' -> {
                    depth--
                    if (depth > 0) out.write(c.code)
                }
                else -> out.write(c.code)
            }
            i++
        }
        return out.toByteArray() to i
    }

    private fun readNameEnd(text: String, start: Int): Int {
        var i = start
        while (i < text.length && !text[i].isWhitespace() && text[i] !in "()<>[]{}/%") i++
        return i
    }

    private fun readOperatorEnd(text: String, start: Int): Int {
        if (text[start] == '\'') return start + 1
        if (text[start] == '"') return start + 1
        var i = start
        while (i < text.length && (text[i].isLetter() || text[i] == '*' || text[i] == '\'' || text[i] == '"')) i++
        return i
    }

    private class ValueParser(private val text: String, initialPos: Int = 0) {
        private var pos = initialPos
        val position: Int get() = pos

        fun parseValue(depth: Int = 0): PdfValue {
            if (depth > MAX_VALUE_DEPTH) {
                throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "value nesting depth")
            }
            skipSpace()
            if (pos >= text.length) throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "unexpected end")
            return when {
                text.startsWith("<<", pos) -> {
                    pos += 2
                    val entries = HashMap<String, PdfValue>()
                    var closed = false
                    while (pos < text.length) {
                        skipSpace()
                        if (pos >= text.length) break
                        if (text.startsWith(">>", pos)) {
                            pos += 2
                            closed = true
                            break
                        }
                        if (text[pos] != '/' || entries.size >= MAX_DICT_ENTRIES) {
                            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "dict entry")
                        }
                        val before = pos
                        val key = parseName()
                        val value = parseValue(depth + 1)
                        if (pos <= before) {
                            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "dict no progress")
                        }
                        entries[key] = value
                    }
                    if (!closed) throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "unterminated dict")
                    PdfValue.Obj(PdfDict(entries))
                }
                text[pos] == '[' -> {
                    pos++
                    val items = ArrayList<PdfValue>()
                    var closed = false
                    while (pos < text.length) {
                        skipSpace()
                        if (pos >= text.length) break
                        if (text[pos] == ']') {
                            pos++
                            closed = true
                            break
                        }
                        if (items.size >= MAX_ARRAY_ITEMS) {
                            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "array cap")
                        }
                        val before = pos
                        items += parseValue(depth + 1)
                        if (pos <= before) {
                            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "array no progress")
                        }
                    }
                    if (!closed) throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "unterminated array")
                    PdfValue.Arr(items)
                }
                text[pos] == '/' -> PdfValue.Name(parseName())
                text[pos] == '(' -> {
                    val parsed = readLiteralString(text, pos)
                    if (parsed.second <= pos) throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "literal no progress")
                    pos = parsed.second
                    PdfValue.Str(String(parsed.first, Charsets.ISO_8859_1))
                }
                text[pos] == '<' && pos + 1 < text.length && text[pos + 1] != '<' -> {
                    val close = text.indexOf('>', pos + 1)
                    if (close < 0) {
                        throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "unterminated hex string")
                    } else {
                        val hex = text.substring(pos + 1, close).filter { !it.isWhitespace() }
                        pos = close + 1
                        PdfValue.Str(String(hexToBytes(if (hex.length % 2 == 1) hex + "0" else hex), Charsets.ISO_8859_1))
                    }
                }
                text.startsWith("null", pos) -> {
                    pos += 4
                    PdfValue.Null
                }
                else -> {
                    val refMatch = REF_REGEX.matchAt(text, pos)
                    if (refMatch != null) {
                        pos = refMatch.range.last + 1
                        PdfValue.Ref(refMatch.groupValues[1].toInt())
                    } else {
                        val numMatch = NUM_REGEX.matchAt(text, pos)
                        if (numMatch != null) {
                            pos = numMatch.range.last + 1
                            PdfValue.Num(numMatch.value.toDoubleOrNull() ?: 0.0)
                        } else {
                            val start = pos
                            while (pos < text.length && !text[pos].isWhitespace() && text[pos] !in "[]<>()") pos++
                            if (pos == start) {
                                throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "unexpected token")
                            }
                            PdfValue.Null
                        }
                    }
                }
            }
        }

        private fun parseName(): String {
            pos++ // skip '/'
            val start = pos
            while (pos < text.length && !text[pos].isWhitespace() && text[pos] !in "()<>[]{}/%") pos++
            if (pos == start) throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "empty name")
            return text.substring(start, pos)
        }

        private fun skipSpace() {
            while (pos < text.length) {
                if (text[pos].isWhitespace()) {
                    pos++
                } else if (text[pos] == '%') {
                    while (pos < text.length && text[pos] != '\n' && text[pos] != '\r') pos++
                } else {
                    break
                }
            }
        }
    }

    private const val MAX_VALUE_DEPTH = 32
    private const val MAX_DICT_ENTRIES = 4_096
    private const val MAX_ARRAY_ITEMS = 65_536
    private val REF_REGEX = Regex("(\\d+)\\s+(\\d+)\\s+R\\b")
    private val NUM_REGEX = Regex("[+-]?(?:\\d+\\.?\\d*|\\.\\d+)")
}
