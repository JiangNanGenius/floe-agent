// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest

internal enum class ChecksumMatch { MATCH, DIFFERENT, INVALID, AMBIGUOUS, NOT_LISTED }

internal object ToolboxChecksum {
    private val raw = Regex("[a-fA-F0-9]{64}")
    private val gnu = Regex("""([a-fA-F0-9]{64}) [ *](.+)""")
    private val bsd = Regex("""SHA256 \((.+)\) = ([a-fA-F0-9]{64})""", RegexOption.IGNORE_CASE)

    fun compare(expected: String, fileName: String?, actual: String): ChecksumMatch {
        if (expected.length > ToolboxText.LIMIT || !raw.matches(actual)) return ChecksumMatch.INVALID
        fun match(digest: String) = if (digest.equals(actual, true)) ChecksumMatch.MATCH else ChecksumMatch.DIFFERENT
        val source = expected.removePrefix("\uFEFF")
        if (raw.matches(source.trim())) return match(source.trim())
        var found: String? = null
        var count = 0
        var hasEntry = false
        for (line in source.lineSequence()) {
            if (line.isBlank() || line.startsWith('#')) continue
            val entry = gnu.matchEntire(line)
            val (path, digest) = if (entry == null) {
                val tagged = bsd.matchEntire(line) ?: return ChecksumMatch.INVALID
                tagged.groupValues[1] to tagged.groupValues[2]
            } else entry.groupValues[2] to entry.groupValues[1]
            // Names are labels only. Never resolve or open other paths from a manifest.
            val name = path.substringAfterLast('/').substringAfterLast('\\')
            if (name.isBlank() || path.any { it.isISOControl() }) return ChecksumMatch.INVALID
            hasEntry = true
            if (name == fileName) {
                count++
                found = digest
            }
        }
        return when {
            !hasEntry -> ChecksumMatch.INVALID
            count > 1 -> ChecksumMatch.AMBIGUOUS
            found == null -> ChecksumMatch.NOT_LISTED
            else -> match(found)
        }
    }

    fun digest(input: InputStream, size: Long?, checkActive: () -> Unit, progress: (Long) -> Unit): String {
        val hash = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(65536)
        var read = 0L
        var last = 0L
        while (true) {
            checkActive()
            val n = input.read(buffer)
            checkActive()
            if (n == -1) break
            if (n !in 1..buffer.size) throw IOException()
            read = Math.addExact(read, n.toLong())
            if (size != null && read > size) throw IOException()
            hash.update(buffer, 0, n)
            if (read - last >= 1048576) {
                progress(read)
                last = read
            }
        }
        if (size != null && read != size) throw EOFException()
        progress(read)
        checkActive()
        return hash.digest().joinToString("") { "%02x".format(it.toInt() and 255) }
    }
}
