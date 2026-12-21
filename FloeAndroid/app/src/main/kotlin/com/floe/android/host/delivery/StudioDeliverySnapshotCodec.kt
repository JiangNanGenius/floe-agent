// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.File
import java.time.Instant
import java.util.Locale
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

internal data class PortableInspection(
    val header: FloeworkHeader,
    val audits: List<ZipMemberAudit>,
    val revision: PortableRevisionInfo,
)

internal data class VerifiedSnapshotPayload(
    val snapshot: StudioDeliverySnapshot,
    val header: FloeworkHeader?,
    val eda: EdaProjectSummary?,
    val unpackedFiles: List<StudioDeliveryRestoredFile>,
    val portableRevision: PortableRevisionInfo? = null,
)

/**
 * Bounded structural verification and independent-copy restoration for
 * `Source.floework` (`PortableWorkArchive`) and `Source.floeeda`
 * (`EDAExchange` v1 envelope), mirroring `StudioDeliverySnapshotCodec`,
 * `PortableWorkOriginal.restore`, `ElectronicsProjectImport` and 437's
 * `StudioProjectCopyService`.
 */
internal object StudioDeliverySnapshotCodec {
    const val LINEAGE_FILE = "StudioCopyLineage.json"

    fun inspectPortable(
        file: File,
        expected: StudioDeliverySnapshot? = null,
        checkCancelled: () -> Unit = {},
    ): PortableInspection {
        if (!file.isFile || file.length() <= 0 || file.length() > StudioDeliveryLimits.MAX_SNAPSHOT_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "floework size")
        }
        val audits = try {
            StudioDeliveryZip.auditPortableWorkZip(file, checkCancelled)
        } catch (e: StudioDeliveryException) {
            if (e.problem == StudioDeliveryProblem.TOO_LARGE) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, e.detail, e)
            }
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, e.detail, e)
        }
        val headerAudit = audits.firstOrNull { it.path == "Project.json" && !it.isDirectory }
            ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "Project.json missing")
        if (headerAudit.uncompressedSize > StudioDeliveryLimits.MAX_PORTABLE_HEADER_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "Project.json too large")
        }
        val header = StudioDeliveryJson.decodeFloeworkHeader(
            StudioDeliveryZip.readBytes(file, headerAudit, StudioDeliveryLimits.MAX_PORTABLE_HEADER_BYTES, checkCancelled),
        )
        if (expected != null) {
            val expectedKind = if (expected.kind == "printing") "cad3D" else expected.kind
            if (header.sourceId != expected.sourceId || header.kind != expectedKind) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "floework identity")
            }
        }
        val hasContent = audits.any { !it.isDirectory && it.path.startsWith("Content/") }
        if (!hasContent) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "Content missing")
        val revision = try {
            StudioDeliveryPortable.verify(file, audits, expected, checkCancelled)
        } catch (e: StudioDeliveryException) {
            if (e.problem == StudioDeliveryProblem.TOO_LARGE) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, e.detail, e)
            }
            throw e
        }
        return PortableInspection(header, audits, revision)
    }

    fun inspectEda(
        file: File,
        expected: StudioDeliverySnapshot? = null,
    ): EdaProjectSummary {
        if (!file.isFile || file.length() <= 0 || file.length() > StudioDeliveryLimits.MAX_EDA_ENVELOPE_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "floeeda size")
        }
        val summary = StudioDeliveryJson.decodeEdaEnvelope(file.readBytes(), expected?.sourceId)
        if (expected != null) {
            val declared = expected.savedRevision
            if (StudioDeliveryNames.isSha256(declared) && summary.canonicalProjectSha256 != declared) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "floeeda savedRevision mismatch")
            }
        }
        return summary
    }

    /** Verifies an existing snapshot described by an iPad receipt. */
    fun verify(
        file: File,
        snapshot: StudioDeliverySnapshot,
        checkCancelled: () -> Unit = {},
    ): VerifiedSnapshotPayload {
        val (size, digest) = StudioDeliveryZip.sha256File(file, StudioDeliveryLimits.MAX_SNAPSHOT_BYTES, checkCancelled)
        if (size != snapshot.bytes || digest != snapshot.sha256) {
            throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, snapshot.name)
        }
        return when (snapshot.format) {
            "floework" -> {
                val inspection = inspectPortable(file, snapshot, checkCancelled)
                VerifiedSnapshotPayload(
                    snapshot = snapshot,
                    header = inspection.header,
                    eda = null,
                    unpackedFiles = emptyList(),
                    portableRevision = inspection.revision,
                )
            }
            "floeeda" -> VerifiedSnapshotPayload(
                snapshot = snapshot,
                header = null,
                eda = inspectEda(file, snapshot),
                unpackedFiles = emptyList(),
            )
            else -> throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "format")
        }
    }

    /**
     * Imports a standalone `Source.floework` / `Source.floeeda` picked by the
     * user. No receipt, findings or delivery ZIP is fabricated.
     */
    fun inspectStandalone(
        file: File,
        displayName: String,
        checkCancelled: () -> Unit = {},
    ): VerifiedSnapshotPayload {
        val (size, digest) = StudioDeliveryZip.sha256File(file, StudioDeliveryLimits.MAX_SNAPSHOT_BYTES, checkCancelled)
        return when (StudioDeliveryFileKinds.extensionOf(displayName)) {
            "floework" -> {
                val inspection = inspectPortable(file, null, checkCancelled)
                val unpacked = readPortableEntries(file, inspection.audits, checkCancelled)
                val header = inspection.header
                VerifiedSnapshotPayload(
                    snapshot = StudioDeliverySnapshot(
                        name = StudioDeliveryLimits.PORTABLE_SNAPSHOT_NAME,
                        format = "floework",
                        kind = header.kind,
                        bytes = size,
                        sha256 = digest,
                        projectId = header.sourceId,
                        sourceId = header.sourceId,
                        savedRevision = inspection.revision.cadContentSha256 ?: digest,
                        includesUnsaved = true,
                    ),
                    header = header,
                    eda = null,
                    unpackedFiles = unpacked,
                    portableRevision = inspection.revision,
                )
            }
            "floeeda" -> {
                val eda = inspectEda(file, null)
                VerifiedSnapshotPayload(
                    snapshot = StudioDeliverySnapshot(
                        name = StudioDeliveryLimits.ELECTRONICS_SNAPSHOT_NAME,
                        format = "floeeda",
                        kind = "electronics",
                        bytes = size,
                        sha256 = digest,
                        projectId = eda.projectId,
                        sourceId = eda.projectId,
                        savedRevision = eda.canonicalProjectSha256 ?: digest,
                        includesUnsaved = true,
                    ),
                    header = null,
                    eda = eda,
                    unpackedFiles = listOf(
                        StudioDeliveryRestoredFile(
                            relativePath = "Electronics/project.json",
                            bytes = eda.rawProjectSize ?: size,
                            sha256 = eda.canonicalProjectSha256 ?: digest,
                        ),
                    ),
                )
            }
            else -> throw StudioDeliveryException(StudioDeliveryProblem.UNSUPPORTED_FILE, displayName)
        }
    }

    /**
     * Verifies [source] against [snapshot] and materializes a brand-new
     * independent copy under [stagingDir]. The caller atomically renames
     * [stagingDir] to a fresh copy UUID; nothing outside [stagingDir] is
     * touched and the original project/snapshot is never overwritten.
     */
    fun restoreInto(
        source: File,
        snapshot: StudioDeliverySnapshot,
        stagingDir: File,
        copyId: String,
        copyTitle: String,
        sourceBatchId: String?,
        nowMillis: Long = System.currentTimeMillis(),
        checkCancelled: () -> Unit = {},
    ): VerifiedSnapshotPayload {
        val canonicalCopyId = StudioDeliveryNames.canonicalUuid(copyId)
            ?: throw StudioDeliveryException(StudioDeliveryProblem.FOREIGN_PROJECT, "copy id")
        if (canonicalCopyId == snapshot.projectId) {
            throw StudioDeliveryException(StudioDeliveryProblem.FOREIGN_PROJECT, "copy id equals original")
        }
        val verified = verify(source, snapshot, checkCancelled)
        val payload = when (snapshot.format) {
            "floework" -> {
                val inspection = inspectPortable(source, snapshot, checkCancelled)
                val unpacked = unpackPortable(source, inspection.audits, File(stagingDir, "Content"), checkCancelled)
                VerifiedSnapshotPayload(snapshot, inspection.header, null, unpacked, inspection.revision)
            }
            "floeeda" -> {
                val bytes = source.readBytes()
                val decoded = StudioDeliveryEda.decodeEnvelope(bytes, snapshot.sourceId)
                val nowSeconds = (nowMillis - APPLE_EPOCH_OFFSET_MILLIS) / 1000.0
                val projectJson = StudioDeliveryEda.buildIndependentProjectJson(
                    project = decoded.projectObject,
                    newProjectId = canonicalCopyId,
                    title = copyTitle,
                    nowAppleSeconds = nowSeconds,
                )
                val projectTarget = File(stagingDir, "Electronics/project.json")
                StudioDeliveryZip.writeNewFile(projectTarget, projectJson)
                val importReceipt = buildJsonObject {
                    put("sourceProjectID", snapshot.sourceId.uppercase(Locale.ROOT))
                    put("importedProjectID", canonicalCopyId.uppercase(Locale.ROOT))
                    put("sourceRevision", decoded.summary.revision)
                    put("sourceSHA256", snapshot.sha256)
                }.toString().toByteArray(Charsets.UTF_8)
                val receiptTarget = File(stagingDir, "Electronics/Imported/Import.json")
                StudioDeliveryZip.writeNewFile(receiptTarget, importReceipt)
                val originalTarget = File(stagingDir, "Electronics/Imported/Original.floeeda")
                StudioDeliveryZip.copyVerified(
                    source = source,
                    destination = originalTarget,
                    expectedBytes = snapshot.bytes,
                    expectedSha256 = snapshot.sha256,
                    maxBytes = StudioDeliveryLimits.MAX_SNAPSHOT_BYTES,
                    checkCancelled = checkCancelled,
                )
                VerifiedSnapshotPayload(
                    snapshot = snapshot,
                    header = null,
                    eda = decoded.summary,
                    unpackedFiles = listOf(
                        StudioDeliveryRestoredFile(
                            "Electronics/project.json",
                            projectJson.size.toLong(),
                            with(StudioDeliveryZip) { projectJson.sha256Hex() },
                        ),
                        StudioDeliveryRestoredFile(
                            "Electronics/Imported/Import.json",
                            importReceipt.size.toLong(),
                            with(StudioDeliveryZip) { importReceipt.sha256Hex() },
                        ),
                        StudioDeliveryRestoredFile(
                            "Electronics/Imported/Original.floeeda",
                            snapshot.bytes,
                            snapshot.sha256,
                        ),
                    ),
                )
            }
            else -> throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "format")
        }
        // Retain the exact verified portable archive alongside the independent copy.
        StudioDeliveryZip.copyVerified(
            source = source,
            destination = File(stagingDir, snapshot.name),
            expectedBytes = snapshot.bytes,
            expectedSha256 = snapshot.sha256,
            maxBytes = StudioDeliveryLimits.MAX_SNAPSHOT_BYTES,
            checkCancelled = checkCancelled,
        )
        val lineage = buildJsonObject {
            put("schema", 1)
            put("copyProjectID", canonicalCopyId)
            put("sourceProjectID", snapshot.projectId)
            put("sourceTitle", verified.header?.title ?: verified.eda?.title.orEmpty())
            put("sourceRevision", snapshot.savedRevision)
            put("sourceSnapshotSHA256", snapshot.sha256)
            put("sourceBatchID", sourceBatchId?.let { JsonPrimitive(it) } ?: kotlinx.serialization.json.JsonNull)
            put("createdAt", Instant.ofEpochMilli(nowMillis).toString())
        }.toString().toByteArray(Charsets.UTF_8)
        StudioDeliveryZip.writeNewFile(File(stagingDir, LINEAGE_FILE), lineage)
        return payload
    }

    /** Reads `Content/` entries (hash + bounded streaming) without writing to disk. */
    fun readPortableEntries(
        file: File,
        audits: List<ZipMemberAudit>,
        checkCancelled: () -> Unit = {},
    ): List<StudioDeliveryRestoredFile> {
        val result = ArrayList<StudioDeliveryRestoredFile>()
        var nodes = 0
        var total = 0L
        for (audit in audits) {
            checkCancelled()
            if (audit.isDirectory || audit.path == "Project.json") continue
            if (++nodes > StudioDeliveryLimits.MAX_PACKAGE_NODES) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "nodes")
            }
            if (audit.uncompressedSize > StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES - total) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "bytes")
            }
            total += audit.uncompressedSize
            val digest = StudioDeliveryZip.extract(file, audit, StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES, checkCancelled) { _, _ -> }
            val relative = audit.path.removePrefix("Content/")
            result += StudioDeliveryRestoredFile(relative, digest.bytes, digest.sha256)
        }
        return result
    }

    private fun unpackPortable(
        file: File,
        audits: List<ZipMemberAudit>,
        contentRoot: File,
        checkCancelled: () -> Unit,
    ): List<StudioDeliveryRestoredFile> {
        if (!contentRoot.mkdirs() && !contentRoot.isDirectory) {
            throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, "Content")
        }
        val canonicalRoot = contentRoot.canonicalFile
        val result = ArrayList<StudioDeliveryRestoredFile>()
        var nodes = 0
        var total = 0L
        for (audit in audits) {
            checkCancelled()
            val cleanPath = audit.path.removeSuffix("/")
            if (cleanPath == "Project.json" || cleanPath == "Content") continue
            if (!cleanPath.startsWith("Content/")) throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, audit.path)
            if (++nodes > StudioDeliveryLimits.MAX_PACKAGE_NODES) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "nodes")
            }
            val relative = cleanPath.removePrefix("Content/")
            val target = File(contentRoot, relative)
            if (target.canonicalFile == canonicalRoot ||
                !target.canonicalFile.path.startsWith(canonicalRoot.path + File.separator)
            ) {
                throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, audit.path)
            }
            if (audit.isDirectory) {
                if (!target.isDirectory && !target.mkdirs()) {
                    throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, relative)
                }
                continue
            }
            if (audit.uncompressedSize > StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES - total) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "bytes")
            }
            total += audit.uncompressedSize
            val digest = StudioDeliveryZip.extractToFile(
                file = file,
                member = audit,
                destination = target,
                maxBytes = StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES,
                checkCancelled = checkCancelled,
            )
            result += StudioDeliveryRestoredFile(relative, digest.bytes, digest.sha256)
        }
        return result
    }

    private const val APPLE_EPOCH_OFFSET_MILLIS = 978_307_200_000L
}
