// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.Locale
import java.util.UUID

internal sealed interface StudioDeliveryImportResult {
    data class PackageImported(
        val batch: StudioDeliveryBatch,
        /** Exact same verified archive was already in history; reused as-is. */
        val deduplicated: Boolean,
        /** A same-name or same-revision package with different bytes was kept separately. */
        val keptAlongsideExisting: Boolean,
    ) : StudioDeliveryImportResult

    data class SnapshotImported(
        val batch: StudioDeliveryBatch,
        val restoredCopy: StudioDeliveryRestoredCopy,
        val deduplicated: Boolean,
    ) : StudioDeliveryImportResult
}

/**
 * Durable, restart-safe delivery history and independent snapshot copies.
 *
 * Layout under [rootDir] (`filesDir/studio-deliveries` in the App):
 *  - `batches/<batchUUID>/receipt.json` + `manifest.json` + `Report.pdf`
 *    + `files/<name>` + `package/<archive.zip>` + optional `snapshot/Source.*`
 *  - `restored/<copyUUID>/restored.json` + unpacked `Content/…` (or
 *    `Electronics/project.json`) + the exact verified `Source.floework|floeeda`
 *
 * Commit protocol: every import/restore writes and verifies a private
 * `.staging-<uuid>` directory first, fsyncs metadata, then atomically renames
 * it to a fresh UUID directory. Existing batches and originals are NEVER
 * overwritten; a plain delivery ZIP never gains a fabricated snapshot.
 */
internal class StudioDeliveryStore(
    rootDir: File,
    private val clock: () -> Long = System::currentTimeMillis,
    private val idGenerator: () -> String = { UUID.randomUUID().toString().lowercase(Locale.ROOT) },
) {
    val rootDir: File = rootDir.canonicalFile
    private val batchesDir = File(this.rootDir, "batches")
    private val restoredDir = File(this.rootDir, "restored")

    init {
        require(!Files.isSymbolicLink(this.rootDir.toPath())) { "delivery root must not be a symlink" }
        if (!this.rootDir.isDirectory && !this.rootDir.mkdirs()) {
            throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, "root")
        }
        ensureDirectory(batchesDir)
        ensureDirectory(restoredDir)
    }

    // ------------------------------------------------------------------
    // History (survives process death / restart)
    // ------------------------------------------------------------------

    fun listBatches(): List<StudioDeliveryBatch> {
        cleanupStaleStaging(batchesDir)
        val dirs = batchesDir.listFiles { f -> f.isDirectory && !f.name.startsWith(".") }.orEmpty()
        val found = ArrayList<StudioDeliveryBatch>(dirs.size)
        for (dir in dirs) {
            val id = StudioDeliveryNames.canonicalUuid(dir.name) ?: continue
            val batch = runCatching { loadBatch(id) }.getOrNull() ?: continue
            found += batch
        }
        return found.sortedWith(
            compareByDescending<StudioDeliveryBatch> { it.sortDateMillis }.thenByDescending { it.id },
        )
    }

    fun loadBatch(id: String): StudioDeliveryBatch {
        val canonical = StudioDeliveryNames.canonicalUuid(id)
            ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "batch id")
        val dir = batchDir(canonical)
        val receipt = safeChild(dir, StudioDeliveryLimits.RECEIPT_NAME)
        if (!receipt.isFile || Files.isSymbolicLink(receipt.toPath()) ||
            receipt.length() !in 1..StudioDeliveryLimits.MAX_RECEIPT_BYTES
        ) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, "missing receipt")
        }
        val batch = StudioDeliveryJson.decodeBatch(receipt.readBytes())
        if (batch.id != canonical) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, "receipt id mismatch")
        }
        return batch
    }

    fun listRestoredCopies(): List<StudioDeliveryRestoredCopy> {
        cleanupStaleStaging(restoredDir)
        val dirs = restoredDir.listFiles { f -> f.isDirectory && !f.name.startsWith(".") }.orEmpty()
        return dirs.mapNotNull { dir ->
            val id = StudioDeliveryNames.canonicalUuid(dir.name) ?: return@mapNotNull null
            val file = File(dir, RESTORED_METADATA)
            if (!file.isFile || Files.isSymbolicLink(file.toPath()) ||
                file.length() !in 1..StudioDeliveryLimits.MAX_RECEIPT_BYTES
            ) return@mapNotNull null
            val copy = runCatching { StudioDeliveryJson.decodeRestoredCopy(file.readBytes()) }.getOrNull()
                ?: return@mapNotNull null
            if (copy.id != id) return@mapNotNull null
            copy
        }.sortedWith(compareByDescending<StudioDeliveryRestoredCopy> { it.restoredAtMillis }.thenByDescending { it.id })
    }

    fun loadRestoredCopy(id: String): StudioDeliveryRestoredCopy {
        val canonical = StudioDeliveryNames.canonicalUuid(id)
            ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "copy id")
        val file = safeChild(restoredCopyDir(canonical), RESTORED_METADATA)
        if (!file.isFile || Files.isSymbolicLink(file.toPath())) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, "missing restored copy")
        }
        val copy = StudioDeliveryJson.decodeRestoredCopy(file.readBytes())
        if (copy.id != canonical || copy.id == copy.originalProjectId) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, "copy id")
        }
        return copy
    }

    // ------------------------------------------------------------------
    // Import: delivery ZIP (manifest + Report.pdf + files; NO snapshot)
    // ------------------------------------------------------------------

    fun importZip(
        zipFile: File,
        displayName: String,
        checkCancelled: () -> Unit = {},
    ): StudioDeliveryImportResult.PackageImported {
        checkCancelled()
        if (!zipFile.isFile || Files.isSymbolicLink(zipFile.toPath())) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, "zip")
        }
        val safeDisplay = displayName.take(255).ifBlank { "Delivery.zip" }
        val archiveSize = zipFile.length()
        if (archiveSize <= 0 || archiveSize > StudioDeliveryLimits.MAX_ARCHIVE_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, "archive")
        }
        val archiveSha = StudioDeliveryZip.sha256File(zipFile, StudioDeliveryLimits.MAX_ARCHIVE_BYTES, checkCancelled).second
        val existing = listBatches()
        val duplicate = existing.firstOrNull {
            it.origin == StudioDeliveryOrigin.ZIP_PACKAGE && it.archiveSha256 == archiveSha
        }
        if (duplicate != null) {
            val verified = runCatching { verifyAll(duplicate.id, checkCancelled) }.getOrNull()
            if (verified != null) {
                return StudioDeliveryImportResult.PackageImported(verified, deduplicated = true, keptAlongsideExisting = false)
            }
        }

        val staging = newStagingDir(batchesDir)
        try {
            val verified = verifyZipIntoStaging(zipFile, staging, checkCancelled)
            val manifest = verified.manifest
            val zipName = safeZipMemberName(safeDisplay)
            val finalZip = File(staging, "${StudioDeliveryLimits.PACKAGE_DIRECTORY}/$zipName")
            StudioDeliveryZip.copyVerified(
                source = zipFile,
                destination = finalZip,
                expectedBytes = archiveSize,
                expectedSha256 = archiveSha,
                maxBytes = StudioDeliveryLimits.MAX_ARCHIVE_BYTES,
                checkCancelled = checkCancelled,
            )
            writeBytesDurably(File(staging, StudioDeliveryLimits.MANIFEST_NAME), verified.manifestBytes)

            val sameNameOrRevision = existing.any {
                it.sourceDisplayName.equals(safeDisplay, ignoreCase = true) ||
                    (it.projectId == manifest.projectId && it.revision == manifest.revision)
            }
            val batch = StudioDeliveryBatch(
                id = newUniqueId(batchesDir),
                importedAtMillis = clock(),
                sourceDisplayName = safeDisplay,
                origin = StudioDeliveryOrigin.ZIP_PACKAGE,
                area = StudioDeliveryFileKinds.resolveArea(null, manifest.findings, manifest.files.map { it.name }),
                manifest = manifest,
                members = listOf(
                    StudioDeliveryMember(StudioDeliveryMemberKind.ARCHIVE, zipName, archiveSize, archiveSha),
                    StudioDeliveryMember(
                        StudioDeliveryMemberKind.REPORT,
                        StudioDeliveryLimits.REPORT_NAME,
                        manifest.report.bytes,
                        manifest.report.sha256,
                    ),
                ) + manifest.files.map { f ->
                    StudioDeliveryMember(StudioDeliveryMemberKind.FILE, f.name, f.bytes, f.sha256)
                },
                archiveSha256 = archiveSha,
                // A plain ZIP has NO source snapshot. Never fabricate one.
                snapshot = null,
                snapshotIssue = "notIncluded",
                pinned = false,
                note = null,
            )
            writeBatchReceipt(staging, batch)
            checkCancelled()
            publishStaging(staging, batchDir(batch.id))
            return StudioDeliveryImportResult.PackageImported(batch, deduplicated = false, keptAlongsideExisting = sameNameOrRevision)
        } catch (e: Throwable) {
            staging.deleteRecursively()
            throw e
        }
    }

    // ------------------------------------------------------------------
    // Import: full iPad batch directory (receipt.json + files/package/snapshot)
    // ------------------------------------------------------------------

    fun importIpadBatchFolder(
        folder: File,
        checkCancelled: () -> Unit = {},
    ): StudioDeliveryImportResult.PackageImported {
        checkCancelled()
        if (!folder.isDirectory || Files.isSymbolicLink(folder.toPath())) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, "batch folder")
        }
        val receiptFile = safeChild(folder, StudioDeliveryLimits.RECEIPT_NAME)
        if (!receiptFile.isFile || Files.isSymbolicLink(receiptFile.toPath()) ||
            receiptFile.length() !in 1..StudioDeliveryLimits.MAX_RECEIPT_BYTES
        ) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "receipt.json")
        }
        val receipt = StudioDeliveryJson.decodeIpadReceipt(receiptFile.readBytes())
        val folderUuid = StudioDeliveryNames.canonicalUuid(folder.name)
        if (folderUuid != null && folderUuid != receipt.id) {
            throw StudioDeliveryException(StudioDeliveryProblem.FOREIGN_PROJECT, "folder id != receipt id")
        }

        val archiveMember = receipt.members.firstOrNull { it.kind == StudioDeliveryMemberKind.ARCHIVE }
        val reportMember = receipt.members.firstOrNull { it.kind == StudioDeliveryMemberKind.REPORT }
        if ((archiveMember == null) != (reportMember == null)) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "archive/report pairing")
        }

        // Verify all provider/disk bytes BEFORE publishing anything.
        val existing = loadBatchOrNull(receipt.id)
        if (existing != null) {
            if (existing.origin != StudioDeliveryOrigin.IPAD_BATCH) {
                throw StudioDeliveryException(StudioDeliveryProblem.DUPLICATE_OR_CONFLICT, "batch id collision")
            }
            val verifiedExisting = verifyAll(receipt.id, checkCancelled)
            if (verifiedExisting.members == receipt.members &&
                verifiedExisting.snapshot?.sha256 == receipt.snapshot?.sha256 &&
                verifiedExisting.revision == receipt.revision
            ) {
                return StudioDeliveryImportResult.PackageImported(verifiedExisting, deduplicated = true, keptAlongsideExisting = false)
            }
            throw StudioDeliveryException(StudioDeliveryProblem.DUPLICATE_OR_CONFLICT, "batch id reused with different bytes")
        }

        val staging = newStagingDir(batchesDir)
        try {
            var manifest: StudioDeliveryManifest? = null
            var archiveSha: String? = null
            if (archiveMember != null && reportMember != null) {
                val zipSource = safeChild(safeChild(folder, StudioDeliveryLimits.PACKAGE_DIRECTORY), archiveMember.name)
                requireRegularMember(zipSource, archiveMember, StudioDeliveryLimits.MAX_ARCHIVE_BYTES)
                archiveSha = StudioDeliveryZip.sha256File(zipSource, StudioDeliveryLimits.MAX_ARCHIVE_BYTES, checkCancelled).second
                val verified = verifyZipIntoStaging(zipSource, staging, checkCancelled)
                manifest = verified.manifest
                if (manifest.projectId != receipt.projectId || manifest.revision != receipt.revision ||
                    manifest.draft != receipt.draft || manifest.findings != receipt.findings ||
                    manifest.repairs != receipt.repairs ||
                    manifest.files.size != receipt.members.count { it.kind == StudioDeliveryMemberKind.FILE }
                ) {
                    throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "receipt vs manifest")
                }
                val byName = receipt.members.filter { it.kind == StudioDeliveryMemberKind.FILE }.associateBy { it.name }
                for (entry in manifest.files) {
                    val member = byName[entry.name]
                        ?: throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, entry.name)
                    if (member.bytes != entry.bytes || member.sha256 != entry.sha256) {
                        throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, entry.name)
                    }
                }
                if (reportMember.bytes != manifest.report.bytes || reportMember.sha256 != manifest.report.sha256) {
                    throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, reportMember.name)
                }
                StudioDeliveryZip.copyVerified(
                    source = zipSource,
                    destination = File(staging, "${StudioDeliveryLimits.PACKAGE_DIRECTORY}/${archiveMember.name}"),
                    expectedBytes = archiveMember.bytes,
                    expectedSha256 = archiveMember.sha256,
                    maxBytes = StudioDeliveryLimits.MAX_ARCHIVE_BYTES,
                    checkCancelled = checkCancelled,
                )
                writeBytesDurably(File(staging, StudioDeliveryLimits.MANIFEST_NAME), verified.manifestBytes)
            }

            for (member in receipt.members.filter { it.kind == StudioDeliveryMemberKind.FILE }) {
                val source = safeChild(safeChild(folder, StudioDeliveryLimits.FILES_DIRECTORY), member.name)
                requireRegularMember(source, member, StudioDeliveryLimits.MAX_MEMBER_BYTES)
                // When an archive was verified above, its already-extracted and
                // hash-verified `files/<name>` is byte-identical to the loose
                // member (checked against the same receipt digest); never
                // re-create an existing staging target.
                if (archiveMember == null) {
                    StudioDeliveryZip.copyVerified(
                        source = source,
                        destination = File(staging, "${StudioDeliveryLimits.FILES_DIRECTORY}/${member.name}"),
                        expectedBytes = member.bytes,
                        expectedSha256 = member.sha256,
                        maxBytes = StudioDeliveryLimits.MAX_MEMBER_BYTES,
                        checkCancelled = checkCancelled,
                    )
                }
            }

            if (receipt.snapshot != null) {
                val source = safeChild(safeChild(folder, StudioDeliveryLimits.SNAPSHOT_DIRECTORY), receipt.snapshot.name)
                requireRegularMember(source, receipt.snapshot.bytes, receipt.snapshot.sha256, StudioDeliveryLimits.MAX_SNAPSHOT_BYTES)
                StudioDeliverySnapshotCodec.verify(source, receipt.snapshot, checkCancelled)
                StudioDeliveryZip.copyVerified(
                    source = source,
                    destination = File(staging, "${StudioDeliveryLimits.SNAPSHOT_DIRECTORY}/${receipt.snapshot.name}"),
                    expectedBytes = receipt.snapshot.bytes,
                    expectedSha256 = receipt.snapshot.sha256,
                    maxBytes = StudioDeliveryLimits.MAX_SNAPSHOT_BYTES,
                    checkCancelled = checkCancelled,
                )
            }

            val batch = StudioDeliveryBatch(
                id = receipt.id,
                importedAtMillis = clock(),
                sourceDisplayName = folder.name,
                origin = StudioDeliveryOrigin.IPAD_BATCH,
                area = receipt.area,
                manifest = manifest,
                members = receipt.members,
                archiveSha256 = archiveSha,
                snapshot = receipt.snapshot,
                snapshotIssue = receipt.snapshotIssue,
                pinned = receipt.pinned,
                note = receipt.note,
                receiptDateMillis = receipt.dateMillis,
                receiptBoardId = receipt.boardId,
                receiptVariant = receipt.variant,
                receiptArea = receipt.area,
            )
            writeBatchReceipt(staging, batch)
            checkCancelled()
            publishStaging(staging, batchDir(batch.id))
            return StudioDeliveryImportResult.PackageImported(batch, deduplicated = false, keptAlongsideExisting = false)
        } catch (e: Throwable) {
            staging.deleteRecursively()
            throw e
        }
    }

    // ------------------------------------------------------------------
    // Import: standalone Source.floework / Source.floeeda → restore copy
    // ------------------------------------------------------------------

    fun importStandaloneSnapshot(
        snapshotFile: File,
        displayName: String,
        checkCancelled: () -> Unit = {},
    ): StudioDeliveryImportResult.SnapshotImported {
        checkCancelled()
        if (!snapshotFile.isFile || Files.isSymbolicLink(snapshotFile.toPath())) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, displayName)
        }
        val payload = StudioDeliverySnapshotCodec.inspectStandalone(snapshotFile, displayName, checkCancelled)
        val snapshot = payload.snapshot
        val sourceTitle = (payload.header?.title ?: payload.eda?.title)?.let(StudioDeliveryNames::validatedTitle)
        val existing = listBatches().firstOrNull {
            it.origin == StudioDeliveryOrigin.STANDALONE_SNAPSHOT && it.snapshot?.sha256 == snapshot.sha256
        }
        if (existing != null) {
            verifyAll(existing.id, checkCancelled)
            val existingCopy = listRestoredCopies().firstOrNull { it.sourceBatchId == existing.id }
                ?: restoreSnapshot(existing.id, title = sourceTitle, checkCancelled = checkCancelled)
            return StudioDeliveryImportResult.SnapshotImported(existing, existingCopy, deduplicated = true)
        }

        val batchId = newUniqueId(batchesDir)
        val staging = newStagingDir(batchesDir)
        try {
            StudioDeliveryZip.copyVerified(
                source = snapshotFile,
                destination = File(staging, "${StudioDeliveryLimits.SNAPSHOT_DIRECTORY}/${snapshot.name}"),
                expectedBytes = snapshot.bytes,
                expectedSha256 = snapshot.sha256,
                maxBytes = StudioDeliveryLimits.MAX_SNAPSHOT_BYTES,
                checkCancelled = checkCancelled,
            )
            val batch = StudioDeliveryBatch(
                id = batchId,
                importedAtMillis = clock(),
                sourceDisplayName = displayName.take(255).ifBlank { snapshot.name },
                origin = StudioDeliveryOrigin.STANDALONE_SNAPSHOT,
                area = StudioDeliveryArea.choices(snapshot.kind).firstOrNull() ?: StudioDeliveryArea.UNKNOWN,
                manifest = null,
                members = listOf(StudioDeliveryMember(StudioDeliveryMemberKind.SNAPSHOT, snapshot.name, snapshot.bytes, snapshot.sha256)),
                archiveSha256 = null,
                snapshot = snapshot,
                snapshotIssue = null,
                pinned = true,
                note = null,
            )
            writeBatchReceipt(staging, batch)
            publishStaging(staging, batchDir(batchId))
        } catch (e: Throwable) {
            staging.deleteRecursively()
            throw e
        }
        val copy = restoreSnapshot(batchId, title = sourceTitle, checkCancelled = checkCancelled)
        return StudioDeliveryImportResult.SnapshotImported(loadBatch(batchId), copy, deduplicated = false)
    }

    // ------------------------------------------------------------------
    // Pin / note (durable)
    // ------------------------------------------------------------------

    fun setPinned(batchId: String, pinned: Boolean, note: String? = null): StudioDeliveryBatch {
        val current = verifyAll(batchId)
        val updated = current.copy(pinned = pinned, note = StudioDeliveryNames.validatedNote(note ?: current.note))
        writeBatchReceipt(batchDir(updated.id), updated, replace = true)
        return updated
    }

    // ------------------------------------------------------------------
    // Full re-verification + independent snapshot restore
    // ------------------------------------------------------------------

    fun verifyAll(batchId: String, checkCancelled: () -> Unit = {}): StudioDeliveryBatch {
        val batch = loadBatch(batchId)
        checkCancelled()
        val dir = batchDir(batch.id)
        requireRealDirectory(dir)
        for (member in batch.members) {
            checkCancelled()
            val file = memberFile(dir, member)
            if (!file.isFile || Files.isSymbolicLink(file.toPath()) || file.length() != member.bytes) {
                throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, member.name)
            }
            val (size, sha) = StudioDeliveryZip.sha256File(file, StudioDeliveryLimits.MAX_MEMBER_BYTES, checkCancelled)
            if (size != member.bytes || sha != member.sha256) {
                throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, member.name)
            }
        }
        if (batch.manifest != null) {
            val archive = batch.archiveMember
            if (archive != null) {
                val zip = memberFile(dir, archive)
                val audits = StudioDeliveryZip.auditDeliveryZip(zip, checkCancelled)
                val manifestAudit = audits.firstOrNull { it.path == StudioDeliveryLimits.MANIFEST_NAME }
                    ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST)
                val manifest = StudioDeliveryJson.decodeManifest(
                    StudioDeliveryZip.readBytes(zip, manifestAudit, StudioDeliveryLimits.MAX_MANIFEST_BYTES, checkCancelled),
                )
                if (manifest != batch.manifest) {
                    throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, "manifest drift")
                }
            } else if (batch.origin != StudioDeliveryOrigin.IPAD_BATCH) {
                throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, "missing archive")
            }
        }
        val snapshot = batch.snapshot
        val verifiedSnapshot = if (snapshot != null) {
            val file = safeChild(safeChild(dir, StudioDeliveryLimits.SNAPSHOT_DIRECTORY), snapshot.name)
            StudioDeliverySnapshotCodec.verify(file, snapshot, checkCancelled)
        } else {
            null
        }
        if (batch.area == StudioDeliveryArea.PCB && batch.manifest != null) {
            val productionMember = batch.fileMembers.firstOrNull {
                it.name == "PCBProduction.json" || it.name == "Draft-Manifest.json"
            }
            if (productionMember != null) {
                val productionFile = memberFile(dir, productionMember)
                if (productionFile.length() > StudioDeliveryLimits.MAX_MANIFEST_BYTES) {
                    throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, productionMember.name)
                }
                val production = StudioDeliveryEda.decodePcbProductionManifest(productionFile.readBytes())
                if (production != null) {
                    StudioDeliveryEda.verifyPcbProductionConsistency(
                        production = production,
                        projectId = batch.manifest.projectId,
                        draft = batch.manifest.draft,
                        snapshot = snapshot,
                        eda = verifiedSnapshot?.eda,
                    )
                }
            }
        }
        return batch
    }

    /**
     * Restores the verified snapshot of [batchId] into a brand-new independent
     * copy. A plain ZIP (`snapshot == null`) fails closed with SNAPSHOT_MISSING.
     */
    fun restoreSnapshot(
        batchId: String,
        title: String? = null,
        checkCancelled: () -> Unit = {},
    ): StudioDeliveryRestoredCopy {
        val batch = verifyAll(batchId, checkCancelled)
        val snapshot = batch.snapshot
            ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_MISSING, "plain ZIP has no snapshot")
        val source = safeChild(safeChild(batchDir(batch.id), StudioDeliveryLimits.SNAPSHOT_DIRECTORY), snapshot.name)
        var copyId = newUniqueId(restoredDir)
        while (copyId == snapshot.projectId) copyId = newUniqueId(restoredDir)
        val requestedTitle = title?.let { StudioDeliveryNames.validatedTitle(it) }

        val now = clock()
        val copyTitle = requestedTitle ?: batch.title
        val staging = newStagingDir(restoredDir)
        try {
            val payload = StudioDeliverySnapshotCodec.restoreInto(
                source = source,
                snapshot = snapshot,
                stagingDir = staging,
                copyId = copyId,
                copyTitle = copyTitle,
                sourceBatchId = batch.id,
                nowMillis = now,
                checkCancelled = checkCancelled,
            )
            val copy = StudioDeliveryRestoredCopy(
                id = copyId,
                sourceBatchId = batch.id,
                originalProjectId = snapshot.projectId,
                sourceId = snapshot.sourceId,
                title = copyTitle,
                kind = snapshot.kind,
                format = snapshot.format,
                archiveName = snapshot.name,
                archiveBytes = snapshot.bytes,
                archiveSha256 = snapshot.sha256,
                savedRevision = snapshot.savedRevision,
                restoredAtMillis = now,
                files = payload.unpackedFiles,
                lineage = StudioDeliveryCopyLineage(
                    copyProjectId = copyId,
                    sourceProjectId = snapshot.projectId,
                    sourceTitle = payload.header?.title ?: payload.eda?.title ?: batch.title,
                    sourceRevision = snapshot.savedRevision,
                    sourceSnapshotSha256 = snapshot.sha256,
                    sourceBatchId = batch.id,
                ),
                edaRevision = payload.eda?.revision,
                modelReport = payload.eda?.modelReport,
            )
            if (copy.id == copy.originalProjectId || !copy.hasVerifiedLineage) {
                throw StudioDeliveryException(StudioDeliveryProblem.FOREIGN_PROJECT, "copy id equals original")
            }
            writeBytesDurably(File(staging, RESTORED_METADATA), StudioDeliveryJson.encodeRestoredCopy(copy))
            checkCancelled()
            publishStaging(staging, restoredCopyDir(copyId))
            return copy
        } catch (e: Throwable) {
            staging.deleteRecursively()
            throw e
        }
    }

    // ------------------------------------------------------------------
    // Safe file resolution for preview / share / host handoff
    // ------------------------------------------------------------------

    fun verifiedMemberFile(batchId: String, member: StudioDeliveryMember): File {
        val batch = loadBatch(batchId)
        // iPad receipts record the optional source separately from the export members.
        val recorded = if (member.kind == StudioDeliveryMemberKind.SNAPSHOT) {
            batch.snapshot?.let { StudioDeliveryMember(StudioDeliveryMemberKind.SNAPSHOT, it.name, it.bytes, it.sha256) }
        } else batch.members.firstOrNull { it.id == member.id }
        if (recorded == null || recorded.kind != member.kind || recorded.name != member.name ||
            recorded.sha256 != member.sha256 || recorded.bytes != member.bytes) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, member.name)
        }
        val file = memberFile(batchDir(batch.id), recorded)
        if (!file.isFile || Files.isSymbolicLink(file.toPath())) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, recorded.name)
        }
        val (size, sha) = StudioDeliveryZip.sha256File(file, StudioDeliveryLimits.MAX_MEMBER_BYTES)
        if (size != recorded.bytes || sha != recorded.sha256) {
            throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, recorded.name)
        }
        return file
    }

    fun restoredArchiveFile(copyId: String): File {
        val copy = loadRestoredCopy(copyId)
        val file = safeChild(restoredCopyDir(copy.id), copy.archiveName)
        if (!file.isFile || Files.isSymbolicLink(file.toPath())) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, copy.archiveName)
        }
        val (size, sha) = StudioDeliveryZip.sha256File(file, StudioDeliveryLimits.MAX_SNAPSHOT_BYTES)
        if (size != copy.archiveBytes || sha != copy.archiveSha256) {
            throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, copy.archiveName)
        }
        return file
    }

    fun restoredContentFile(copyId: String, relativePath: String): File {
        val copy = loadRestoredCopy(copyId)
        val recorded = copy.files.firstOrNull { it.relativePath == relativePath }
            ?: throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, relativePath)
        if (relativePath.split('/').any { it.isEmpty() || it == "." || it == ".." || it.contains('\\') || it.contains(':') }) {
            throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, relativePath)
        }
        val base = restoredCopyDir(copy.id)
        requireRealDirectory(base)
        var file = if (copy.format == "floework") safeChild(base, "Content") else base
        for (part in relativePath.split('/')) {
            requireRealDirectory(file)
            file = safeChild(file, part)
        }
        if (!file.isFile || Files.isSymbolicLink(file.toPath())) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, relativePath)
        }
        val (size, sha) = StudioDeliveryZip.sha256File(file, StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES)
        if (size != recorded.bytes || sha != recorded.sha256) {
            throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, relativePath)
        }
        return file
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    private data class VerifiedZip(
        val manifest: StudioDeliveryManifest,
        val manifestBytes: ByteArray,
    )

    private fun verifyZipIntoStaging(
        zipFile: File,
        staging: File,
        checkCancelled: () -> Unit,
    ): VerifiedZip {
        val audits = StudioDeliveryZip.auditDeliveryZip(zipFile, checkCancelled)
        val byPath = audits.associateBy { it.path }
        val manifestAudit = byPath[StudioDeliveryLimits.MANIFEST_NAME]
            ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "manifest missing")
        val manifestBytes = StudioDeliveryZip.readBytes(zipFile, manifestAudit, StudioDeliveryLimits.MAX_MANIFEST_BYTES, checkCancelled)
        val manifest = StudioDeliveryJson.decodeManifest(manifestBytes)
        val expectedPaths = setOf(StudioDeliveryLimits.MANIFEST_NAME, StudioDeliveryLimits.REPORT_NAME) +
            manifest.files.map { it.path }
        if (byPath.keys != expectedPaths || audits.size != manifest.files.size + 2) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "entry set mismatch")
        }

        val reportAudit = byPath[StudioDeliveryLimits.REPORT_NAME]
            ?: throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID)
        if (reportAudit.uncompressedSize != manifest.report.bytes) {
            throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, "report size")
        }
        val reportFile = File(staging, StudioDeliveryLimits.REPORT_NAME)
        val reportDigest = StudioDeliveryZip.extractToFile(
            file = zipFile,
            member = reportAudit,
            destination = reportFile,
            maxBytes = StudioDeliveryLimits.PER_FILE_BYTES,
            checkCancelled = checkCancelled,
        )
        if (reportDigest.bytes != manifest.report.bytes || reportDigest.sha256 != manifest.report.sha256) {
            throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, "report sha256")
        }
        val inspection = StudioDeliveryReport.inspectFile(
            file = reportFile,
            expectedRevision = manifest.revision,
            projectId = manifest.projectId,
            draft = manifest.draft,
            language = manifest.language,
        )
        if (inspection.pageCount != manifest.report.pages) {
            throw StudioDeliveryException(StudioDeliveryProblem.REPORT_INVALID, "page count mismatch")
        }

        for (entry in manifest.files) {
            checkCancelled()
            val audit = byPath[entry.path]
                ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, entry.path)
            if (audit.uncompressedSize != entry.bytes) {
                throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, entry.name)
            }
            val target = File(staging, "${StudioDeliveryLimits.FILES_DIRECTORY}/${entry.name}")
            val digest = StudioDeliveryZip.extractToFile(
                file = zipFile,
                member = audit,
                destination = target,
                maxBytes = StudioDeliveryLimits.PER_FILE_BYTES,
                checkCancelled = checkCancelled,
            )
            if (digest.bytes != entry.bytes || digest.sha256 != entry.sha256) {
                throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, entry.name)
            }
        }
        return VerifiedZip(manifest, manifestBytes)
    }

    private fun memberFile(batchDir: File, member: StudioDeliveryMember): File = when (member.kind) {
        StudioDeliveryMemberKind.REPORT -> safeChild(batchDir, StudioDeliveryLimits.REPORT_NAME)
        StudioDeliveryMemberKind.ARCHIVE -> safeChild(safeChild(batchDir, StudioDeliveryLimits.PACKAGE_DIRECTORY), member.name)
        StudioDeliveryMemberKind.FILE -> safeChild(safeChild(batchDir, StudioDeliveryLimits.FILES_DIRECTORY), member.name)
        StudioDeliveryMemberKind.SNAPSHOT -> safeChild(safeChild(batchDir, StudioDeliveryLimits.SNAPSHOT_DIRECTORY), member.name)
    }

    private fun requireRegularMember(file: File, member: StudioDeliveryMember, maxBytes: Long) =
        requireRegularMember(file, member.bytes, member.sha256, maxBytes)

    private fun requireRegularMember(file: File, bytes: Long, sha256: String, maxBytes: Long) {
        if (!file.isFile || Files.isSymbolicLink(file.toPath()) || file.length() != bytes) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, file.name)
        }
        val (size, digest) = StudioDeliveryZip.sha256File(file, maxBytes)
        if (size != bytes || digest != sha256) {
            throw StudioDeliveryException(StudioDeliveryProblem.DIGEST_MISMATCH, file.name)
        }
    }

    private fun safeZipMemberName(displayName: String): String {
        val cleaned = displayName.replace('\\', '-').replace('/', '-')
        return if (StudioDeliveryNames.isValidBatchMemberName(cleaned) && cleaned.endsWith(".zip", ignoreCase = true)) {
            cleaned
        } else {
            "Delivery-${UUID.randomUUID().toString().take(8)}.zip"
        }
    }

    private fun loadBatchOrNull(id: String): StudioDeliveryBatch? = runCatching { loadBatch(id) }.getOrNull()

    private fun batchDir(id: String): File = safeChild(batchesDir, id)
    private fun restoredCopyDir(id: String): File = safeChild(restoredDir, id)

    private fun newUniqueId(parent: File): String {
        repeat(32) {
            val candidate = StudioDeliveryNames.canonicalUuid(idGenerator())
                ?: throw StudioDeliveryException(StudioDeliveryProblem.IO, "id generator")
            if (!File(parent, candidate).exists()) return candidate
        }
        throw StudioDeliveryException(StudioDeliveryProblem.IO, "id collision")
    }

    private fun newStagingDir(parent: File): File {
        val dir = File(parent, ".staging-${UUID.randomUUID()}")
        if (!dir.mkdirs()) throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, "staging")
        return dir
    }

    private fun publishStaging(staging: File, destination: File) {
        if (destination.exists()) throw StudioDeliveryException(StudioDeliveryProblem.DUPLICATE_OR_CONFLICT)
        try {
            Files.move(staging.toPath(), destination.toPath(), StandardCopyOption.ATOMIC_MOVE)
        } catch (e: java.nio.file.AtomicMoveNotSupportedException) {
            Files.move(staging.toPath(), destination.toPath())
        } catch (e: java.io.IOException) {
            throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, e.message, e)
        }
    }

    private fun writeBatchReceipt(dir: File, batch: StudioDeliveryBatch, replace: Boolean = false) {
        val bytes = StudioDeliveryJson.encodeBatch(batch)
        if (bytes.size > StudioDeliveryLimits.MAX_RECEIPT_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, "receipt")
        }
        val target = File(dir, StudioDeliveryLimits.RECEIPT_NAME)
        if (!replace && target.exists()) throw StudioDeliveryException(StudioDeliveryProblem.DUPLICATE_OR_CONFLICT)
        val part = File(dir, ".${UUID.randomUUID()}.part")
        try {
            writeBytesDurably(part, bytes)
            if (replace) {
                try {
                    Files.move(part.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                } catch (_: java.nio.file.AtomicMoveNotSupportedException) {
                    Files.move(part.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
                }
            } else {
                Files.move(part.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
            }
        } finally {
            part.delete()
        }
    }

    private fun writeBytesDurably(file: File, bytes: ByteArray) {
        file.parentFile?.let { ensureDirectory(it) }
        if (file.exists()) throw StudioDeliveryException(StudioDeliveryProblem.DUPLICATE_OR_CONFLICT, file.name)
        FileOutputStream(file).use { output ->
            output.write(bytes)
            output.fd.sync()
        }
    }

    private fun cleanupStaleStaging(parent: File) {
        val cutoff = clock() - STAGING_STALE_MILLIS
        parent.listFiles { f -> f.isDirectory && f.name.startsWith(".staging-") }?.forEach { dir ->
            if (dir.lastModified() < cutoff) dir.deleteRecursively()
        }
    }

    private fun ensureDirectory(dir: File) {
        if (Files.isSymbolicLink(dir.toPath())) {
            throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, dir.name)
        }
        if (!dir.isDirectory && !dir.mkdirs()) {
            throw StudioDeliveryException(StudioDeliveryProblem.STORAGE_UNAVAILABLE, dir.name)
        }
    }

    private fun requireRealDirectory(dir: File) {
        if (!dir.isDirectory || Files.isSymbolicLink(dir.toPath())) {
            throw StudioDeliveryException(StudioDeliveryProblem.SOURCE_CHANGED, dir.name)
        }
        val canonical = dir.canonicalFile
        if (!canonical.path.startsWith(rootDir.path + File.separator) && canonical != rootDir) {
            throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, dir.name)
        }
    }

    private fun safeChild(parent: File, name: String): File {
        if (name.isEmpty() || name == "." || name == ".." || name.contains('/') || name.contains('\\') || name.contains(':')) {
            throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, name)
        }
        val child = File(parent, name)
        val parentCanonical = parent.canonicalFile
        val childCanonical = child.canonicalFile
        if (childCanonical.parentFile != parentCanonical) {
            throw StudioDeliveryException(StudioDeliveryProblem.UNSAFE_PATH, name)
        }
        return child
    }

    companion object {
        private const val RESTORED_METADATA = "restored.json"
        private const val STAGING_STALE_MILLIS = 60L * 60 * 1000
    }
}
