// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.CodingErrorAction
import java.security.MessageDigest
import java.util.zip.CRC32
import java.util.zip.DataFormatException
import java.util.zip.Inflater

internal data class ZipMemberAudit(
    val path: String,
    val isDirectory: Boolean,
    val crc32: Long,
    val compressedSize: Long,
    val uncompressedSize: Long,
    val compressionMethod: Int,
    val localHeaderOffset: Long,
    val dataOffset: Long,
    val usesDataDescriptor: Boolean,
)

internal data class ZipMemberDigest(
    val bytes: Long,
    val crc32: Long,
    val sha256: String,
)

/**
 * Independent ZIP central-directory + local-header auditor and bounded
 * streaming extractor, mirroring `StudioDeliveryPackage.auditStructure`.
 *
 * Runs before any byte is inflated and rejects encrypted entries, symlinks,
 * directory entries in delivery ZIPs, zip-slip, duplicate canonical names,
 * overlapping/trailing ranges, local-vs-central spoofing and over-cap sizes.
 */
internal object StudioDeliveryZip {
    private const val EOCD_SIG = 0x06054b50L
    private const val ZIP64_LOCATOR_SIG = 0x07064b50L
    private const val ZIP64_EOCD_SIG = 0x06064b50L
    private const val CENTRAL_SIG = 0x02014b50L
    private const val LOCAL_SIG = 0x04034b50L
    private const val CHUNK = 64 * 1024

    fun auditDeliveryZip(file: File, checkCancelled: () -> Unit = {}): List<ZipMemberAudit> =
        audit(
            file = file,
            maxArchiveBytes = StudioDeliveryLimits.MAX_ARCHIVE_BYTES,
            maxEntryCount = StudioDeliveryLimits.PER_RUN_FILES + 2,
            minEntryCount = 3,
            maxEntryBytes = StudioDeliveryLimits.PER_FILE_BYTES,
            maxTotalUncompressed = StudioDeliveryLimits.PER_RUN_BYTES,
            maxCentralDirectoryBytes = StudioDeliveryLimits.MAX_MANIFEST_BYTES,
            allowDirectories = false,
            checkCancelled = checkCancelled,
        ) { path, isDir ->
            if (isDir) throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, "directory entry")
            validateDeliveryPath(path)
        }

    /** `PortableWorkArchive` allows `Project.json` + `Content/…` (and dir rows). */
    fun auditPortableWorkZip(file: File, checkCancelled: () -> Unit = {}): List<ZipMemberAudit> =
        audit(
            file = file,
            maxArchiveBytes = StudioDeliveryLimits.MAX_SNAPSHOT_BYTES,
            maxEntryCount = StudioDeliveryLimits.MAX_PORTABLE_ENTRIES,
            minEntryCount = 1,
            maxEntryBytes = StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES,
            maxTotalUncompressed = StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES,
            maxCentralDirectoryBytes = 16L * 1024 * 1024,
            allowDirectories = true,
            checkCancelled = checkCancelled,
        ) { path, isDir ->
            validatePortablePath(path, isDir)
        }

    fun validateDeliveryPath(path: String) {
        validateCommonPath(path, allowTrailingSlash = false)
        val components = path.split("/")
        if (components.size == 1) {
            if (path != StudioDeliveryLimits.MANIFEST_NAME && path != StudioDeliveryLimits.REPORT_NAME) {
                throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, path)
            }
        } else {
            if (components.size != 2 || components[0] != StudioDeliveryLimits.FILES_DIRECTORY ||
                !StudioDeliveryNames.isValidMemberName(components[1])
            ) {
                throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, path)
            }
        }
    }

    fun validatePortablePath(path: String, isDirectory: Boolean) {
        val clean = if (isDirectory && path.endsWith("/")) path.dropLast(1) else path
        validateCommonPath(clean, allowTrailingSlash = false)
        val components = clean.split("/")
        if (components.size > 48) throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, path)
        if (components.size == 1) {
            if (if (isDirectory) clean != "Content" else clean != "Project.json") {
                throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, path)
            }
        } else if (components.first() != "Content") {
            throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, path)
        }
    }

    private fun validateCommonPath(path: String, allowTrailingSlash: Boolean) {
        if (path.isEmpty() || path.startsWith("/") || (!allowTrailingSlash && path.endsWith("/")) ||
            path.toByteArray(Charsets.UTF_8).size > 2_048 ||
            path.any { it.code < 0x20 || it.code == 0x7f || it == '\\' || it == ':' }
        ) {
            throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, path)
        }
        val parts = path.split("/")
        for (part in parts) {
            if (part.isEmpty() || part == "." || part == ".." ||
                part.toByteArray(Charsets.UTF_8).size > StudioDeliveryLimits.MAX_DISPLAY_NAME_UTF8
            ) {
                throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, path)
            }
        }
    }

    private fun audit(
        file: File,
        maxArchiveBytes: Long,
        maxEntryCount: Int,
        minEntryCount: Int,
        maxEntryBytes: Long,
        maxTotalUncompressed: Long,
        maxCentralDirectoryBytes: Long,
        allowDirectories: Boolean,
        checkCancelled: () -> Unit,
        pathValidator: (String, Boolean) -> Unit,
    ): List<ZipMemberAudit> {
        checkCancelled()
        if (!file.isFile || file.length() > maxArchiveBytes) {
            throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, "archive size")
        }
        val fileSize = file.length()
        if (fileSize < 22) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "truncated")

        RandomAccessFile(file, "r").use { raf ->
            val tailCount = minOf(fileSize, 65_579L).toInt()
            val tailOffset = fileSize - tailCount
            val tail = readExact(raf, tailOffset, tailCount, checkCancelled)
            var eocdIndex = -1
            var cursor = tailCount - 22
            while (cursor >= 0) {
                if (u32(tail, cursor) == EOCD_SIG && tailCount - (cursor + 22) == u16(tail, cursor + 20).toInt()) {
                    eocdIndex = cursor
                    break
                }
                cursor--
            }
            if (eocdIndex < 0) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "EOCD missing")
            val eocdOffset = tailOffset + eocdIndex
            if (u16(tail, eocdIndex + 4) != 0 || u16(tail, eocdIndex + 6) != 0 ||
                u16(tail, eocdIndex + 8) != u16(tail, eocdIndex + 10)
            ) {
                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "multi-disk")
            }
            var entryCount = u16(tail, eocdIndex + 10).toLong()
            var cdSize = u32(tail, eocdIndex + 12)
            var cdOffset = u32(tail, eocdIndex + 16)
            var cdEnd = eocdOffset

            if (eocdOffset >= 20) {
                val locator = readExact(raf, eocdOffset - 20, 20, checkCancelled)
                if (u32(locator, 0) == ZIP64_LOCATOR_SIG) {
                    val locatorOffset = eocdOffset - 20
                    if (u32(locator, 4) != 0L || u32(locator, 16) != 1L || locatorOffset < 56) {
                        throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "zip64 locator")
                    }
                    val zip64Offset = u64(locator, 8)
                    if (zip64Offset > locatorOffset - 56 || locatorOffset - zip64Offset != 56L) {
                        throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "zip64 offset")
                    }
                    val record = readExact(raf, zip64Offset, 56, checkCancelled)
                    val recordSize = u64(record, 4)
                    val available = locatorOffset - zip64Offset - 12
                    if (u32(record, 0) != ZIP64_EOCD_SIG || recordSize < 44 || recordSize != available ||
                        u32(record, 16) != 0L || u32(record, 20) != 0L || u64(record, 24) != u64(record, 32)
                    ) {
                        throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "zip64 record")
                    }
                    entryCount = u64(record, 32)
                    cdSize = u64(record, 40)
                    cdOffset = u64(record, 48)
                    cdEnd = zip64Offset
                    if (u16(tail, eocdIndex + 10) != 0xFFFF && u16(tail, eocdIndex + 10).toLong() != entryCount) {
                        throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "zip64 count mismatch")
                    }
                    if (u32(tail, eocdIndex + 12) != 0xFFFFFFFFL && u32(tail, eocdIndex + 12) != cdSize) {
                        throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "zip64 cdSize mismatch")
                    }
                    if (u32(tail, eocdIndex + 16) != 0xFFFFFFFFL && u32(tail, eocdIndex + 16) != cdOffset) {
                        throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "zip64 cdOffset mismatch")
                    }
                }
            }

            if (entryCount < minEntryCount || entryCount > maxEntryCount ||
                cdSize <= 0 || cdSize > maxCentralDirectoryBytes ||
                cdOffset >= cdEnd || cdSize != cdEnd - cdOffset || cdEnd > fileSize
            ) {
                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "central directory bounds")
            }

            val directory = readExact(raf, cdOffset, cdSize.toInt(), checkCancelled)
            val audits = ArrayList<ZipMemberAudit>(entryCount.toInt())
            val seen = HashSet<String>()
            var position = 0
            var totalUncompressed = 0L

            repeat(entryCount.toInt()) {
                checkCancelled()
                if (position + 46 > directory.size || u32(directory, position) != CENTRAL_SIG) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "central signature")
                }
                val flags = u16(directory, position + 8)
                val method = u16(directory, position + 10)
                val crc = u32(directory, position + 16)
                val comp32 = u32(directory, position + 20)
                val uncomp32 = u32(directory, position + 24)
                val nameLen = u16(directory, position + 28).toInt()
                val extraLen = u16(directory, position + 30).toInt()
                val commentLen = u16(directory, position + 32).toInt()
                val diskStart = u16(directory, position + 34)
                val externalAttributes = u32(directory, position + 38)
                val local32 = u32(directory, position + 42)
                val end = position + 46 + nameLen + extraLen + commentLen
                if (nameLen <= 0 || end > directory.size || (flags and 0x0041) != 0 ||
                    (method != 0 && method != 8) || (diskStart != 0 && diskStart != 0xFFFF)
                ) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "central flags/method")
                }
                val centralName = directory.copyOfRange(position + 46, position + 46 + nameLen)
                val path = decodeUtf8Strict(centralName)
                val unixMode = (externalAttributes ushr 16) and 0xF000L
                val isDirectory = unixMode == 0x4000L || path.endsWith("/")
                if (unixMode == 0xA000L || (!allowDirectories && isDirectory)) {
                    throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, "link/dir entry")
                }
                pathValidator(path, isDirectory)
                if (!seen.add(StudioDeliveryNames.canonicalKey(path.removeSuffix("/")))) {
                    throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, "duplicate name")
                }

                val extra = directory.copyOfRange(position + 46 + nameLen, position + 46 + nameLen + extraLen)
                val zip64 = readZip64Extra(
                    extra = extra,
                    needsUncomp = uncomp32 == 0xFFFFFFFFL,
                    needsComp = comp32 == 0xFFFFFFFFL,
                    needsOffset = local32 == 0xFFFFFFFFL,
                    needsDisk = diskStart == 0xFFFF,
                )
                if (zip64.disk != null && zip64.disk != 0) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "zip64 disk")
                }
                val uncompressed = zip64.uncomp ?: uncomp32
                val compressed = zip64.comp ?: comp32
                val localOffset = zip64.offset ?: local32
                if (isDirectory) {
                    // ZipOutputStream represents the empty DEFLATE stream as 03 00.
                    if (uncompressed != 0L || crc != 0L || compressed != (if (method == 8) 2L else 0L)) {
                        throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "non-empty directory")
                    }
                } else {
                    if (uncompressed <= 0 || uncompressed > maxEntryBytes ||
                        compressed > maxArchiveBytes ||
                        (method == 0 && compressed != uncompressed) ||
                        uncompressed > maxTotalUncompressed - totalUncompressed
                    ) {
                        throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, "entry size")
                    }
                    totalUncompressed += uncompressed
                }

                if (cdOffset < 30 || localOffset > cdOffset - 30) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "local offset")
                }
                val local = readExact(raf, localOffset, 30, checkCancelled)
                if (u32(local, 0) != LOCAL_SIG || u16(local, 6) != flags || u16(local, 8) != method ||
                    u16(local, 26).toInt() != nameLen
                ) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "local header")
                }
                val headerLength = 30L + nameLen + u16(local, 28)
                if (headerLength > cdOffset - localOffset) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "local header bounds")
                }
                val dataOffset = localOffset + headerLength
                if (compressed > cdOffset - dataOffset) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "payload bounds")
                }
                if (isDirectory && method == 8 &&
                    !readExact(raf, dataOffset, 2, checkCancelled).contentEquals(byteArrayOf(3, 0))
                ) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "directory payload")
                val localName = readExact(raf, localOffset + 30, nameLen, checkCancelled)
                if (!localName.contentEquals(centralName)) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "name mismatch")
                }
                val usesDescriptor = (flags and 0x0008) != 0
                if (!usesDescriptor &&
                    (u32(local, 14) != crc || u32(local, 18) != comp32 || u32(local, 22) != uncomp32)
                ) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "local crc/size mismatch")
                }
                audits += ZipMemberAudit(
                    path = path,
                    isDirectory = isDirectory,
                    crc32 = crc,
                    compressedSize = compressed,
                    uncompressedSize = uncompressed,
                    compressionMethod = method,
                    localHeaderOffset = localOffset,
                    dataOffset = dataOffset,
                    usesDataDescriptor = usesDescriptor,
                )
                position = end
            }
            if (position != directory.size) {
                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "trailing central bytes")
            }

            val ordered = audits.sortedBy { it.localHeaderOffset }
            var expectedOffset = 0L
            for (index in ordered.indices) {
                checkCancelled()
                val member = ordered[index]
                if (member.localHeaderOffset != expectedOffset) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "overlapping/gap range")
                }
                val payloadEnd = member.dataOffset + member.compressedSize
                if (member.usesDataDescriptor) {
                    val gap = ordered.getOrNull(index + 1)?.localHeaderOffset ?: cdOffset
                    if (gap < payloadEnd || gap - payloadEnd > 24) {
                        throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "descriptor bounds")
                    }
                    expectedOffset = gap
                } else {
                    expectedOffset = payloadEnd
                }
            }
            if (expectedOffset != cdOffset) {
                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "unaccounted payload")
            }
            return audits
        }
    }

    fun extract(
        file: File,
        member: ZipMemberAudit,
        maxBytes: Long,
        checkCancelled: () -> Unit = {},
        sink: (ByteArray, Int) -> Unit,
    ): ZipMemberDigest {
        checkCancelled()
        if (member.isDirectory || member.uncompressedSize > maxBytes) {
            throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, member.path)
        }
        val crc = CRC32()
        val sha = MessageDigest.getInstance("SHA-256")
        var written = 0L
        val outBuffer = ByteArray(CHUNK)

        fun consume(bytes: ByteArray, count: Int) {
            if (count <= 0) return
            written += count
            if (written > member.uncompressedSize || written > maxBytes) {
                throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, member.path)
            }
            crc.update(bytes, 0, count)
            sha.update(bytes, 0, count)
            sink(bytes, count)
        }

        RandomAccessFile(file, "r").use { raf ->
            raf.seek(member.dataOffset)
            if (member.compressionMethod == 0) {
                var remaining = member.compressedSize
                val buffer = ByteArray(CHUNK)
                while (remaining > 0) {
                    checkCancelled()
                    val step = minOf(remaining, buffer.size.toLong()).toInt()
                    raf.readFully(buffer, 0, step)
                    consume(buffer, step)
                    remaining -= step
                }
            } else {
                val inflater = Inflater(true)
                try {
                    var compressedRemaining = member.compressedSize
                    var inputDone = false
                    val inBuffer = ByteArray(CHUNK)
                    while (!inflater.finished()) {
                        checkCancelled()
                        if (inflater.needsInput()) {
                            if (compressedRemaining <= 0 || inputDone) {
                                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "truncated deflate")
                            }
                            val step = minOf(compressedRemaining, inBuffer.size.toLong()).toInt()
                            raf.readFully(inBuffer, 0, step)
                            inflater.setInput(inBuffer, 0, step)
                            compressedRemaining -= step
                            if (compressedRemaining == 0L) inputDone = true
                        }
                        val produced = try {
                            inflater.inflate(outBuffer)
                        } catch (e: DataFormatException) {
                            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "bad deflate", e)
                        }
                        if (produced == 0) {
                            if (inflater.needsDictionary() || (inputDone && !inflater.finished())) {
                                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "incomplete deflate")
                            }
                        } else {
                            consume(outBuffer, produced)
                        }
                    }
                    if (inflater.bytesRead != member.compressedSize) {
                        throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "trailing deflate bytes")
                    }
                } finally {
                    inflater.end()
                }
            }
        }
        if (written != member.uncompressedSize || crc.value != member.crc32) {
            throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, member.path)
        }
        return ZipMemberDigest(written, crc.value, sha.digest().toHex())
    }

    fun extractToFile(
        file: File,
        member: ZipMemberAudit,
        destination: File,
        maxBytes: Long,
        checkCancelled: () -> Unit = {},
    ): ZipMemberDigest {
        require(!destination.exists()) { "destination must not exist" }
        destination.parentFile?.let { parent ->
            if (!parent.isDirectory && !parent.mkdirs()) {
                throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, parent.path)
            }
        }
        try {
            val digest = java.io.FileOutputStream(destination).use { output ->
                val result = extract(file, member, maxBytes, checkCancelled) { bytes, count ->
                    output.write(bytes, 0, count)
                }
                output.fd.sync()
                result
            }
            if (destination.length() != digest.bytes) {
                throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, destination.name)
            }
            return digest
        } catch (e: Throwable) {
            destination.delete()
            throw e
        }
    }

    fun readBytes(
        file: File,
        member: ZipMemberAudit,
        maxBytes: Long,
        checkCancelled: () -> Unit = {},
    ): ByteArray {
        if (member.uncompressedSize > maxBytes || member.uncompressedSize > Int.MAX_VALUE) {
            throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, member.path)
        }
        val out = java.io.ByteArrayOutputStream(member.uncompressedSize.toInt().coerceAtMost(1 shl 20))
        extract(file, member, maxBytes, checkCancelled) { bytes, count -> out.write(bytes, 0, count) }
        return out.toByteArray()
    }

    /** Writes a brand-new file durably inside a private staging directory; never overwrites. */
    fun writeNewFile(destination: File, bytes: ByteArray) {
        require(!destination.exists()) { "destination must not exist" }
        destination.parentFile?.let { parent ->
            if (!parent.isDirectory && !parent.mkdirs()) {
                throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, parent.path)
            }
        }
        try {
            java.io.FileOutputStream(destination).use { output ->
                output.write(bytes)
                output.fd.sync()
            }
            if (destination.length() != bytes.size.toLong()) {
                throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, destination.name)
            }
        } catch (e: Throwable) {
            destination.delete()
            throw e
        }
    }

    fun sha256File(file: File, maxBytes: Long, checkCancelled: () -> Unit = {}): Pair<Long, String> {
        checkCancelled()
        if (!file.isFile || file.length() <= 0 || file.length() > maxBytes) {
            throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, file.name)
        }
        val sha = MessageDigest.getInstance("SHA-256")
        var total = 0L
        file.inputStream().buffered(CHUNK).use { input ->
            val buffer = ByteArray(CHUNK)
            while (true) {
                checkCancelled()
                val count = input.read(buffer)
                if (count < 0) break
                if (count == 0) continue
                total += count
                if (total > maxBytes) throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, file.name)
                sha.update(buffer, 0, count)
            }
        }
        if (total != file.length()) throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, file.name)
        return total to sha.digest().toHex()
    }

    fun copyVerified(
        source: File,
        destination: File,
        expectedBytes: Long,
        expectedSha256: String,
        maxBytes: Long,
        checkCancelled: () -> Unit = {},
    ) {
        if (!source.isFile || source.length() != expectedBytes || expectedBytes <= 0 || expectedBytes > maxBytes) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, source.name)
        }
        require(!destination.exists()) { "destination must not exist" }
        destination.parentFile?.let { parent ->
            if (!parent.isDirectory && !parent.mkdirs()) {
                throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, parent.path)
            }
        }
        val sha = MessageDigest.getInstance("SHA-256")
        var written = 0L
        try {
            source.inputStream().buffered(CHUNK).use { input ->
                java.io.FileOutputStream(destination).use { output ->
                    val buffer = ByteArray(CHUNK)
                    while (true) {
                        checkCancelled()
                        val count = input.read(buffer)
                        if (count < 0) break
                        if (count == 0) continue
                        written += count
                        if (written > expectedBytes) throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED)
                        sha.update(buffer, 0, count)
                        output.write(buffer, 0, count)
                    }
                    output.fd.sync()
                }
            }
            val digest = sha.digest().toHex()
            if (written != expectedBytes || digest != expectedSha256) {
                throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, source.name)
            }
        } catch (e: Throwable) {
            destination.delete()
            throw e
        }
    }

    fun ByteArray.toHex(): String {
        val chars = CharArray(size * 2)
        val alphabet = "0123456789abcdef"
        for (i in indices) {
            val v = this[i].toInt() and 0xff
            chars[i * 2] = alphabet[v ushr 4]
            chars[i * 2 + 1] = alphabet[v and 0x0f]
        }
        return String(chars)
    }

    fun ByteArray.sha256Hex(): String = MessageDigest.getInstance("SHA-256").digest(this).toHex()

    private fun readExact(raf: RandomAccessFile, offset: Long, count: Int, checkCancelled: () -> Unit): ByteArray {
        checkCancelled()
        if (offset < 0 || count < 0 || offset + count > raf.length()) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "short read")
        }
        val data = ByteArray(count)
        raf.seek(offset)
        raf.readFully(data)
        return data
    }

    private fun decodeUtf8Strict(bytes: ByteArray): String = try {
        Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
            .decode(ByteBuffer.wrap(bytes))
            .toString()
    } catch (e: Exception) {
        throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, "invalid UTF-8 name", e)
    }

    private data class Zip64Values(
        val uncomp: Long?,
        val comp: Long?,
        val offset: Long?,
        val disk: Int?,
    )

    private fun readZip64Extra(
        extra: ByteArray,
        needsUncomp: Boolean,
        needsComp: Boolean,
        needsOffset: Boolean,
        needsDisk: Boolean,
    ): Zip64Values {
        var cursor = 0
        while (cursor + 4 <= extra.size) {
            val tag = u16(extra, cursor)
            val size = u16(extra, cursor + 2).toInt()
            cursor += 4
            if (cursor + size > extra.size) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "extra bounds")
            if (tag == 0x0001) {
                val field = extra.copyOfRange(cursor, cursor + size)
                var offset = 0
                fun take64(needed: Boolean): Long? {
                    if (!needed) return null
                    if (offset + 8 > field.size) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "zip64 field")
                    val value = u64(field, offset)
                    offset += 8
                    return value
                }
                val uncomp = take64(needsUncomp)
                val comp = take64(needsComp)
                val local = take64(needsOffset)
                var disk: Int? = null
                if (needsDisk) {
                    if (offset + 4 > field.size) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "zip64 disk")
                    disk = u32(field, offset).toInt()
                }
                return Zip64Values(uncomp, comp, local, disk)
            }
            cursor += size
        }
        if (needsUncomp || needsComp || needsOffset || needsDisk) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_ZIP, "missing zip64 extra")
        }
        return Zip64Values(null, null, null, null)
    }

    private fun u16(data: ByteArray, offset: Int): Int =
        ByteBuffer.wrap(data, offset, 2).order(ByteOrder.LITTLE_ENDIAN).short.toInt() and 0xFFFF

    private fun u32(data: ByteArray, offset: Int): Long =
        ByteBuffer.wrap(data, offset, 4).order(ByteOrder.LITTLE_ENDIAN).int.toLong() and 0xFFFFFFFFL

    private fun u64(data: ByteArray, offset: Int): Long =
        ByteBuffer.wrap(data, offset, 8).order(ByteOrder.LITTLE_ENDIAN).long
}
