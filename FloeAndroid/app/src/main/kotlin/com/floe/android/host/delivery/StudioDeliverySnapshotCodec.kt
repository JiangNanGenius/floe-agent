// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.File

internal data class VerifiedSnapshotPayload(
    val snapshot: StudioDeliverySnapshot,
    val header: FloeworkHeader?,
    val eda: EdaProjectSummary?,
    val unpackedFiles: List<StudioDeliveryRestoredFile>,
)

/**
 * Bounded structural verification and independent-copy restoration for
 * `Source.floework` (`PortableWorkArchive`) and `Source.floeeda`
 * (`EDAExchange` v1 envelope), mirroring `StudioDeliverySnapshotCodec`.
 */
internal object StudioDeliverySnapshotCodec {

    fun inspectPortable(
        file: File,
        expected: StudioDeliverySnapshot? = null,
        checkCancelled: () -> Unit = {},
    ): Pair<FloeworkHeader, List<ZipMemberAudit>> {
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
        val hasContent = audits.any { it.path == "Content" && it.isDirectory } ||
            audits.any { !it.isDirectory && it.path.startsWith("Content/") }
        if (!hasContent) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "Content missing")
        return header to audits
    }

    fun inspectEda(
        file: File,
        expected: StudioDeliverySnapshot? = null,
    ): EdaProjectSummary {
        if (!file.isFile || file.length() <= 0 || file.length() > StudioDeliveryLimits.MAX_SNAPSHOT_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "floeeda size")
        }
        return StudioDeliveryJson.decodeEdaEnvelope(file.readBytes(), expected?.sourceId)
    }

    /** Verifies an existing snapshot described by an iPad receipt. */
    fun verify(
        file: File,
        snapshot: StudioDeliverySnapshot,
        checkCancelled: () -> Unit = {},
    ) {
        val (size, digest) = StudioDeliveryZip.sha256File(file, StudioDeliveryLimits.MAX_SNAPSHOT_BYTES, checkCancelled)
        if (size != snapshot.bytes || digest != snapshot.sha256) {
            throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, snapshot.name)
        }
        when (snapshot.format) {
            "floework" -> inspectPortable(file, snapshot, checkCancelled)
            "floeeda" -> inspectEda(file, snapshot)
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
                val (header, audits) = inspectPortable(file, null, checkCancelled)
                val unpacked = readPortableEntries(file, audits, checkCancelled)
                VerifiedSnapshotPayload(
                    snapshot = StudioDeliverySnapshot(
                        name = StudioDeliveryLimits.PORTABLE_SNAPSHOT_NAME,
                        format = "floework",
                        kind = header.kind,
                        bytes = size,
                        sha256 = digest,
                        projectId = header.sourceId,
                        sourceId = header.sourceId,
                        savedRevision = digest,
                        includesUnsaved = true,
                    ),
                    header = header,
                    eda = null,
                    unpackedFiles = unpacked,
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
                        savedRevision = digest,
                        includesUnsaved = true,
                    ),
                    header = null,
                    eda = eda,
                    unpackedFiles = listOf(
                        StudioDeliveryRestoredFile(
                            relativePath = "Electronics/project.json",
                            bytes = size,
                            sha256 = digest,
                        ),
                    ),
                )
            }
            else -> throw StudioDeliveryException(StudioDeliveryProblem.UNSUPPORTED_FILE, displayName)
        }
    }

    /**
     * Verifies [source] against [snapshot] and materializes an independent
     * copy under [stagingDir]. The caller atomically renames [stagingDir] to a
     * fresh copy UUID; nothing outside [stagingDir] is touched.
     */
    fun restoreInto(
        source: File,
        snapshot: StudioDeliverySnapshot,
        stagingDir: File,
        checkCancelled: () -> Unit = {},
    ): VerifiedSnapshotPayload {
        verify(source, snapshot, checkCancelled)
        val payload = when (snapshot.format) {
            "floework" -> {
                val (header, audits) = inspectPortable(source, snapshot, checkCancelled)
                val unpacked = unpackPortable(source, audits, File(stagingDir, "Content"), checkCancelled)
                VerifiedSnapshotPayload(snapshot, header, null, unpacked)
            }
            "floeeda" -> {
                val eda = inspectEda(source, snapshot)
                val target = File(stagingDir, "Electronics/project.json")
                StudioDeliveryZip.copyVerified(
                    source = source,
                    destination = target,
                    expectedBytes = snapshot.bytes,
                    expectedSha256 = snapshot.sha256,
                    maxBytes = StudioDeliveryLimits.MAX_SNAPSHOT_BYTES,
                    checkCancelled = checkCancelled,
                )
                VerifiedSnapshotPayload(
                    snapshot = snapshot,
                    header = null,
                    eda = eda,
                    unpackedFiles = listOf(StudioDeliveryRestoredFile("Electronics/project.json", snapshot.bytes, snapshot.sha256)),
                )
            }
            else -> throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "format")
        }
        // Retain the exact verified portable archive alongside the unpacked tree.
        StudioDeliveryZip.copyVerified(
            source = source,
            destination = File(stagingDir, snapshot.name),
            expectedBytes = snapshot.bytes,
            expectedSha256 = snapshot.sha256,
            maxBytes = StudioDeliveryLimits.MAX_SNAPSHOT_BYTES,
            checkCancelled = checkCancelled,
        )
        return payload
    }

    /** Reads `Content/` entries (hash + bounded text) without writing to disk. */
    fun readPortableEntries(
        file: File,
        audits: List<ZipMemberAudit>,
        checkCancelled: () -> Unit = {},
    ): List<StudioDeliveryRestoredFile> {
        val result = ArrayList<StudioDeliveryRestoredFile>()
        var nodes = 0
        for (audit in audits) {
            checkCancelled()
            if (audit.isDirectory) continue
            if (++nodes > StudioDeliveryLimits.MAX_PACKAGE_NODES) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "nodes")
            }
            val digest = StudioDeliveryZip.extract(file, audit, StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES, checkCancelled) { _, _ -> }
            val relative = if (audit.path == "Project.json") "Project.json" else audit.path.removePrefix("Content/")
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
        for (audit in audits) {
            checkCancelled()
            if (audit.path == "Project.json" || (audit.isDirectory && audit.path == "Content/")) continue
            if (++nodes > StudioDeliveryLimits.MAX_PACKAGE_NODES) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "nodes")
            }
            val relative = audit.path.removePrefix("Content/")
            val target = File(contentRoot, relative)
            if (!target.canonicalFile.path.startsWith(canonicalRoot.path + File.separator)) {
                throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, audit.path)
            }
            if (audit.isDirectory) {
                if (!target.isDirectory && !target.mkdirs()) {
                    throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, relative)
                }
                continue
            }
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
}
