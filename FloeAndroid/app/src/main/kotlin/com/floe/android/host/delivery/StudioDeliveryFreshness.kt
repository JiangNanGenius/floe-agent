// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.File

internal enum class StudioDeliveryFreshnessStatus { CONSISTENT, STALE, UNVERIFIABLE }

internal enum class StudioDeliveryFreshnessReason {
    NO_LOCAL_SOURCE,
    EXACT_SNAPSHOT,
    MATCHING_CONTENT,
    MATCHING_REVIEW_TOKEN,
    EDA_NEWER_REVISION,
    EDA_OLDER_SOURCE,
    EDA_SAME_COUNTER_DIFFERENT_CONTENT,
    CAD_NEWER_STORE_REVISION,
    CAD_OLDER_SOURCE,
    PRINT_NEWER_REVISION,
    NEWER_IPAD_BATCH,
    OLDER_SOURCE_BATCH,
    DIFFERENT_CONTENT_NO_ORDER,
    FOREIGN_PROJECT,
    UNTRUSTED_REVISION,
}

internal data class StudioDeliveryFreshnessResult(
    val status: StudioDeliveryFreshnessStatus,
    val reason: StudioDeliveryFreshnessReason,
    val zh: String,
    val en: String,
    val sourceLabel: String? = null,
    val deliveryRevisionLabel: String? = null,
    val sourceRevisionLabel: String? = null,
) {
    fun localized(chinese: Boolean): String = if (chinese) zh else en
}

/** Real saved revisions recorded by a verified delivery batch. */
internal data class StudioDeliveryTargetRevision(
    val batchId: String,
    val projectId: String,
    val area: StudioDeliveryArea,
    val reviewRevision: String?,
    val hasSnapshot: Boolean,
    val snapshotFileSha256: String?,
    val savedRevision: String?,
    val cadContentSha256: String?,
    val edaRevision: Long?,
    val cadStoreRevision: Int?,
    val printRevision: Long?,
    val boardId: String?,
    val variant: String?,
    val receiptDateMillis: Long?,
    val modelReport: StudioDeliveryEdaModelReport?,
)

/** Real saved revisions of a verified independent design source. */
internal data class StudioDeliverySourceRevision(
    val projectId: String,
    val format: String,
    val fileSha256: String,
    val savedRevision: String?,
    val cadContentSha256: String?,
    val edaRevision: Long?,
    val cadStoreRevision: Int?,
    val printRevision: Long?,
    val reviewRevision: String?,
    val boardId: String?,
    val variant: String?,
    val receiptDateMillis: Long?,
    val sourceBatchId: String?,
    val label: String,
    val modelReport: StudioDeliveryEdaModelReport?,
)

internal data class StudioDeliveryBatchInspection(
    val batch: StudioDeliveryBatch,
    val target: StudioDeliveryTargetRevision?,
    val ownSource: StudioDeliverySourceRevision?,
)

/**
 * Design-source vs delivery consistency evaluator (iPadOS 437 alignment).
 *
 * Truth rules:
 *  - Only verified snapshots, verified restored copies, verified iPad batch
 *    receipts and user-picked source files with the SAME project UUID are
 *    compared. Android task-workspace timestamps are NEVER design revisions.
 *  - `CONSISTENT` requires byte-identical snapshots, identical real saved
 *    content digests (EDA canonical project JSON / CAD committed content), or
 *    an identical iPadOS review token.
 *  - `STALE` requires a trusted strictly-newer counter on the source: EDA
 *    `project.revision`, CAD `Document.floecad/manifest.json` `revision`,
 *    `Printing/print.json` `revision`, or a newer verified iPad batch of the
 *    exact same review scope with a different review token.
 *  - Everything else is `UNVERIFIABLE` — never guessed from filenames or
 *    untrusted filesystem modification times.
 */
internal object StudioDeliveryFreshness {
    fun evaluate(
        target: StudioDeliveryTargetRevision,
        source: StudioDeliverySourceRevision?,
    ): StudioDeliveryFreshnessResult {
        val deliveryLabel = revisionLabel(target.savedRevision, target.edaRevision, target.cadStoreRevision, target.reviewRevision)
        if (source == null) {
            return StudioDeliveryFreshnessResult(
                status = StudioDeliveryFreshnessStatus.UNVERIFIABLE,
                reason = StudioDeliveryFreshnessReason.NO_LOCAL_SOURCE,
                zh = "本机没有独立的当前设计源可核对；可选取同工程 ID 的 Source.floework / Source.floeeda 文件核对。",
                en = "No independent current design source is on this device. Choose a Source.floework / Source.floeeda file with the same project ID to check.",
                deliveryRevisionLabel = deliveryLabel,
            )
        }
        val sourceLabel = revisionLabel(source.savedRevision, source.edaRevision, source.cadStoreRevision, source.reviewRevision)
        fun result(
            status: StudioDeliveryFreshnessStatus,
            reason: StudioDeliveryFreshnessReason,
            zh: String,
            en: String,
        ) = StudioDeliveryFreshnessResult(status, reason, zh, en, source.label, deliveryLabel, sourceLabel)

        if (source.projectId != target.projectId) {
            return result(
                StudioDeliveryFreshnessStatus.UNVERIFIABLE,
                StudioDeliveryFreshnessReason.FOREIGN_PROJECT,
                "所选源文件属于其他工程（${source.projectId.take(8)}…），不能与本交付物核对。",
                "The selected source belongs to a different project (${source.projectId.take(8)}…).",
            )
        }
        if (target.hasSnapshot && target.snapshotFileSha256 != null && target.snapshotFileSha256 == source.fileSha256) {
            return result(
                StudioDeliveryFreshnessStatus.CONSISTENT,
                StudioDeliveryFreshnessReason.EXACT_SNAPSHOT,
                "交付物内嵌快照与 ${source.label} 字节完全一致。",
                "The delivery's embedded snapshot is byte-identical to ${source.label}.",
            )
        }

        val bothEda = target.area == StudioDeliveryArea.PCB &&
            (target.edaRevision != null || target.savedRevision != null) &&
            source.format == "floeeda"
        if (bothEda) {
            if (target.savedRevision != null && target.savedRevision == source.savedRevision) {
                return result(
                    StudioDeliveryFreshnessStatus.CONSISTENT,
                    StudioDeliveryFreshnessReason.MATCHING_CONTENT,
                    "交付物对应的设计内容与 ${source.label} 的已保存修订一致。",
                    "The delivered design content matches the saved revision of ${source.label}.",
                )
            }
            val dRev = target.edaRevision
            val sRev = source.edaRevision
            if (dRev != null && sRev != null) {
                if (sRev > dRev) {
                    return result(
                        StudioDeliveryFreshnessStatus.STALE,
                        StudioDeliveryFreshnessReason.EDA_NEWER_REVISION,
                        "当前设计已保存到第 $sRev 版，此交付物导出自第 $dRev 版，已过期。",
                        "The current design is saved at revision $sRev, but this delivery was exported from revision $dRev.",
                    )
                }
                if (sRev < dRev) {
                    return result(
                        StudioDeliveryFreshnessStatus.UNVERIFIABLE,
                        StudioDeliveryFreshnessReason.EDA_OLDER_SOURCE,
                        "所选源文件为第 $sRev 版，早于本交付物的第 $dRev 版，不能作为更新依据。",
                        "The selected source is at revision $sRev, which is older than this delivery's revision $dRev.",
                    )
                }
                return result(
                    StudioDeliveryFreshnessStatus.UNVERIFIABLE,
                    StudioDeliveryFreshnessReason.EDA_SAME_COUNTER_DIFFERENT_CONTENT,
                    "源文件与交付物同为第 $dRev 版但内容摘要不同，无法确认先后关系。",
                    "The source and this delivery are both at revision $dRev but have different content digests.",
                )
            }
        }

        val dCad = target.cadContentSha256 ?: target.savedRevision?.take(64)?.takeIf { StudioDeliveryNames.isSha256(it) }
        val sCad = source.cadContentSha256 ?: source.savedRevision?.take(64)?.takeIf { StudioDeliveryNames.isSha256(it) }
        if (dCad != null && sCad != null) {
            if (dCad == sCad) {
                val dPrint = target.printRevision
                val sPrint = source.printRevision
                when {
                    dPrint == sPrint -> return result(
                        StudioDeliveryFreshnessStatus.CONSISTENT,
                        StudioDeliveryFreshnessReason.MATCHING_CONTENT,
                        "交付物的 CAD 内容与 ${source.label} 的已保存内容摘要一致。",
                        "The delivered CAD content matches the saved content digest of ${source.label}.",
                    )
                    dPrint != null && sPrint != null && sPrint > dPrint -> return result(
                        StudioDeliveryFreshnessStatus.STALE,
                        StudioDeliveryFreshnessReason.PRINT_NEWER_REVISION,
                        "CAD 内容一致，但打印排版已更新到第 $sPrint 版（交付物为第 $dPrint 版）。",
                        "CAD content matches, but the print layout advanced to revision $sPrint (delivery has $dPrint).",
                    )
                    dPrint != null && sPrint != null && sPrint < dPrint -> return result(
                        StudioDeliveryFreshnessStatus.UNVERIFIABLE,
                        StudioDeliveryFreshnessReason.OLDER_SOURCE_BATCH,
                        "CAD 内容一致，但所选源文件的打印排版（第 $sPrint 版）早于交付物（第 $dPrint 版）。",
                        "CAD content matches, but the selected source's print layout ($sPrint) is older than the delivery's ($dPrint).",
                    )
                    else -> return result(
                        StudioDeliveryFreshnessStatus.UNVERIFIABLE,
                        StudioDeliveryFreshnessReason.DIFFERENT_CONTENT_NO_ORDER,
                        "CAD 内容一致，但一侧缺少打印排版修订号，无法核对排版版本。",
                        "CAD content matches, but one side lacks a print revision so the layout version can't be verified.",
                    )
                }
            }
            val dStore = target.cadStoreRevision
            val sStore = source.cadStoreRevision
            if (dStore != null && sStore != null) {
                if (sStore > dStore) {
                    return result(
                        StudioDeliveryFreshnessStatus.STALE,
                        StudioDeliveryFreshnessReason.CAD_NEWER_STORE_REVISION,
                        "当前 CAD 文档已保存到第 $sStore 次提交，此交付物对应第 $dStore 次提交，已过期。",
                        "The current CAD document is at commit $sStore, but this delivery was exported from commit $dStore.",
                    )
                }
                if (sStore < dStore) {
                    return result(
                        StudioDeliveryFreshnessStatus.UNVERIFIABLE,
                        StudioDeliveryFreshnessReason.CAD_OLDER_SOURCE,
                        "所选源文件的 CAD 提交（第 $sStore 次）早于本交付物（第 $dStore 次）。",
                        "The selected source's CAD commit ($sStore) is older than this delivery's ($dStore).",
                    )
                }
            }
        }

        // Plain ZIPs (or cross-batch checks) can still match an exact iPadOS review token,
        // or be ordered by two verified iPad receipts of the identical review scope.
        if (target.reviewRevision != null && target.reviewRevision == source.reviewRevision) {
            return result(
                StudioDeliveryFreshnessStatus.CONSISTENT,
                StudioDeliveryFreshnessReason.MATCHING_REVIEW_TOKEN,
                "交付物与 ${source.label} 的 iPad 检查修订标识完全一致。",
                "The delivery and ${source.label} share the exact iPadOS review revision token.",
            )
        }
        val sameScope = (target.boardId == null || source.boardId == null || target.boardId == source.boardId) &&
            (target.variant == null || source.variant == null || target.variant == source.variant)
        val dDate = target.receiptDateMillis
        val sDate = source.receiptDateMillis
        if (sameScope && dDate != null && sDate != null &&
            target.reviewRevision != null && source.reviewRevision != null &&
            target.reviewRevision != source.reviewRevision
        ) {
            if (sDate > dDate) {
                return result(
                    StudioDeliveryFreshnessStatus.STALE,
                    StudioDeliveryFreshnessReason.NEWER_IPAD_BATCH,
                    "${source.label} 是同一工程更晚的 iPad 交付版本，且检查修订不同，本交付物已过期。",
                    "${source.label} is a newer iPad delivery of the same project with a different review revision.",
                )
            }
            if (sDate < dDate) {
                return result(
                    StudioDeliveryFreshnessStatus.UNVERIFIABLE,
                    StudioDeliveryFreshnessReason.OLDER_SOURCE_BATCH,
                    "${source.label} 早于本交付物，不是更新版本。",
                    "${source.label} is older than this delivery.",
                )
            }
        }

        val hasTrustedTarget = target.savedRevision != null || target.reviewRevision != null
        val hasTrustedSource = source.savedRevision != null || source.reviewRevision != null
        return if (!hasTrustedTarget || !hasTrustedSource) {
            result(
                StudioDeliveryFreshnessStatus.UNVERIFIABLE,
                StudioDeliveryFreshnessReason.UNTRUSTED_REVISION,
                "一侧缺少可验证的真实保存修订，无法核对设计版本。",
                "One side lacks a verifiable saved revision, so the design version can't be checked.",
            )
        } else {
            result(
                StudioDeliveryFreshnessStatus.UNVERIFIABLE,
                StudioDeliveryFreshnessReason.DIFFERENT_CONTENT_NO_ORDER,
                "交付物与 ${source.label} 的内容不同，且没有可信的递增修订号可判定先后。",
                "The content differs from ${source.label}, and no trusted monotonic revision establishes which is newer.",
            )
        }
    }

    private fun revisionLabel(
        saved: String?,
        edaRevision: Long?,
        cadStoreRevision: Int?,
        reviewRevision: String?,
    ): String? = when {
        edaRevision != null && saved != null -> "r$edaRevision · ${saved.take(10)}…"
        edaRevision != null -> "r$edaRevision"
        cadStoreRevision != null && saved != null -> "c$cadStoreRevision · ${saved.take(10)}…"
        saved != null -> if (saved.length > 16) "${saved.take(12)}…" else saved
        reviewRevision != null -> "${reviewRevision.take(12)}…"
        else -> null
    }
}

/**
 * Extracts verified target/source revisions from disk through [StudioDeliveryStore].
 * Every file is hash-checked before its revision is trusted.
 */
internal class StudioDeliveryFreshnessInspector(
    private val store: StudioDeliveryStore,
) {
    fun inspectBatch(batch: StudioDeliveryBatch, checkCancelled: () -> Unit = {}): StudioDeliveryBatchInspection {
        store.verifyAll(batch.id, checkCancelled)
        val projectId = batch.projectId ?: return StudioDeliveryBatchInspection(batch, null, null)
        val snapshot = batch.snapshot
        if (snapshot != null) {
            val snapshotFile = store.verifiedMemberFile(
                batch.id,
                StudioDeliveryMember(StudioDeliveryMemberKind.SNAPSHOT, snapshot.name, snapshot.bytes, snapshot.sha256),
            )
            return when (snapshot.format) {
                "floeeda" -> {
                    val eda = StudioDeliverySnapshotCodec.inspectEda(snapshotFile, snapshot)
                    val target = StudioDeliveryTargetRevision(
                        batchId = batch.id,
                        projectId = projectId,
                        area = batch.area,
                        reviewRevision = batch.revision,
                        hasSnapshot = true,
                        snapshotFileSha256 = snapshot.sha256,
                        savedRevision = eda.canonicalProjectSha256 ?: snapshot.savedRevision,
                        cadContentSha256 = null,
                        edaRevision = eda.revision,
                        cadStoreRevision = null,
                        printRevision = null,
                        boardId = batch.receiptBoardId,
                        variant = batch.receiptVariant,
                        receiptDateMillis = batch.receiptDateMillis,
                        modelReport = eda.modelReport,
                    )
                    val source = StudioDeliverySourceRevision(
                        projectId = projectId,
                        format = "floeeda",
                        fileSha256 = snapshot.sha256,
                        savedRevision = eda.canonicalProjectSha256 ?: snapshot.savedRevision,
                        cadContentSha256 = null,
                        edaRevision = eda.revision,
                        cadStoreRevision = null,
                        printRevision = null,
                        reviewRevision = if (batch.origin == StudioDeliveryOrigin.IPAD_BATCH) batch.revision else null,
                        boardId = batch.receiptBoardId,
                        variant = batch.receiptVariant,
                        receiptDateMillis = batch.receiptDateMillis,
                        sourceBatchId = batch.id,
                        label = batch.sourceDisplayName,
                        modelReport = eda.modelReport,
                    )
                    StudioDeliveryBatchInspection(batch, target, source)
                }
                "floework" -> {
                    val portable = StudioDeliverySnapshotCodec.inspectPortable(snapshotFile, snapshot, checkCancelled)
                    val cadSha = portable.revision.cadContentSha256
                    val target = StudioDeliveryTargetRevision(
                        batchId = batch.id,
                        projectId = projectId,
                        area = batch.area,
                        reviewRevision = batch.revision,
                        hasSnapshot = true,
                        snapshotFileSha256 = snapshot.sha256,
                        savedRevision = snapshot.savedRevision,
                        cadContentSha256 = cadSha,
                        edaRevision = null,
                        cadStoreRevision = portable.revision.cadStoreRevision,
                        printRevision = portable.revision.printRevision,
                        boardId = batch.receiptBoardId,
                        variant = batch.receiptVariant,
                        receiptDateMillis = batch.receiptDateMillis,
                        modelReport = null,
                    )
                    val source = StudioDeliverySourceRevision(
                        projectId = projectId,
                        format = "floework",
                        fileSha256 = snapshot.sha256,
                        savedRevision = snapshot.savedRevision,
                        cadContentSha256 = cadSha,
                        edaRevision = null,
                        cadStoreRevision = portable.revision.cadStoreRevision,
                        printRevision = portable.revision.printRevision,
                        reviewRevision = if (batch.origin == StudioDeliveryOrigin.IPAD_BATCH) batch.revision else null,
                        boardId = batch.receiptBoardId,
                        variant = batch.receiptVariant,
                        receiptDateMillis = batch.receiptDateMillis,
                        sourceBatchId = batch.id,
                        label = batch.sourceDisplayName,
                        modelReport = null,
                    )
                    StudioDeliveryBatchInspection(batch, target, source)
                }
                else -> StudioDeliveryBatchInspection(batch, null, null)
            }
        }

        // Plain delivery ZIP: PCB packages carry StudioPCBDelivery.Manifest with the
        // exact `Electronics/project.json` SHA-256 and monotonic EDA revision.
        val production = readPcbProduction(batch, checkCancelled)
        val target = StudioDeliveryTargetRevision(
            batchId = batch.id,
            projectId = projectId,
            area = batch.area,
            reviewRevision = batch.revision,
            hasSnapshot = false,
            snapshotFileSha256 = null,
            savedRevision = production?.sourceSha256,
            cadContentSha256 = null,
            edaRevision = production?.revision,
            cadStoreRevision = null,
            printRevision = null,
            boardId = production?.boardId ?: batch.receiptBoardId,
            variant = production?.variant ?: batch.receiptVariant,
            receiptDateMillis = batch.receiptDateMillis,
            modelReport = null,
        )
        val source = if (batch.origin == StudioDeliveryOrigin.IPAD_BATCH) {
            StudioDeliverySourceRevision(
                projectId = projectId,
                format = "",
                fileSha256 = batch.archiveSha256.orEmpty(),
                savedRevision = production?.sourceSha256,
                cadContentSha256 = null,
                edaRevision = production?.revision,
                cadStoreRevision = null,
                printRevision = null,
                reviewRevision = batch.revision,
                boardId = target.boardId,
                variant = target.variant,
                receiptDateMillis = batch.receiptDateMillis,
                sourceBatchId = batch.id,
                label = batch.sourceDisplayName,
                modelReport = null,
            )
        } else {
            null
        }
        return StudioDeliveryBatchInspection(batch, target, source)
    }

    /** Verifies a user-picked `Source.floework` / `Source.floeeda` file without mutating history. */
    fun inspectSourceFile(file: File, displayName: String, checkCancelled: () -> Unit = {}): StudioDeliverySourceRevision {
        val payload = StudioDeliverySnapshotCodec.inspectStandalone(file, displayName, checkCancelled)
        val snap = payload.snapshot
        val eda = payload.eda
        val cad = payload.portableRevision
        return StudioDeliverySourceRevision(
            projectId = snap.projectId,
            format = snap.format,
            fileSha256 = snap.sha256,
            savedRevision = snap.savedRevision,
            cadContentSha256 = cad?.cadContentSha256,
            edaRevision = eda?.revision,
            cadStoreRevision = cad?.cadStoreRevision,
            printRevision = cad?.printRevision,
            reviewRevision = null,
            boardId = null,
            variant = null,
            receiptDateMillis = null,
            sourceBatchId = null,
            label = displayName,
            modelReport = eda?.modelReport,
        )
    }

    /** Re-verifies a restored independent copy on disk before using it as a local source. */
    fun inspectRestoredCopy(copy: StudioDeliveryRestoredCopy, checkCancelled: () -> Unit = {}): StudioDeliverySourceRevision? {
        if (copy.id == copy.originalProjectId) return null
        val archive = store.restoredArchiveFile(copy.id)
        val snapshot = StudioDeliverySnapshot(
            name = copy.archiveName,
            format = copy.format,
            kind = copy.kind,
            bytes = copy.archiveBytes,
            sha256 = copy.archiveSha256,
            projectId = copy.originalProjectId,
            sourceId = copy.sourceId,
            savedRevision = copy.savedRevision,
            includesUnsaved = true,
        )
        StudioDeliverySnapshotCodec.verify(archive, snapshot, checkCancelled)
        return when (copy.format) {
            "floeeda" -> {
                val eda = StudioDeliverySnapshotCodec.inspectEda(archive, snapshot)
                StudioDeliverySourceRevision(
                    projectId = copy.originalProjectId,
                    format = "floeeda",
                    fileSha256 = copy.archiveSha256,
                    savedRevision = eda.canonicalProjectSha256 ?: copy.savedRevision,
                    cadContentSha256 = null,
                    edaRevision = eda.revision,
                    cadStoreRevision = null,
                    printRevision = null,
                    reviewRevision = null,
                    boardId = null,
                    variant = null,
                    receiptDateMillis = null,
                    sourceBatchId = copy.sourceBatchId,
                    label = copy.title,
                    modelReport = eda.modelReport,
                )
            }
            "floework" -> {
                val portable = StudioDeliverySnapshotCodec.inspectPortable(archive, snapshot, checkCancelled)
                StudioDeliverySourceRevision(
                    projectId = copy.originalProjectId,
                    format = "floework",
                    fileSha256 = copy.archiveSha256,
                    savedRevision = copy.savedRevision,
                    cadContentSha256 = portable.revision.cadContentSha256,
                    edaRevision = null,
                    cadStoreRevision = portable.revision.cadStoreRevision,
                    printRevision = portable.revision.printRevision,
                    reviewRevision = null,
                    boardId = null,
                    variant = null,
                    receiptDateMillis = null,
                    sourceBatchId = copy.sourceBatchId,
                    label = copy.title,
                    modelReport = null,
                )
            }
            else -> null
        }
    }

    /**
     * Chooses the most informative verified local source for [target]:
     * a source that proves the delivery is stale wins over a matching or
     * unverifiable one; copies restored from the target batch itself are
     * excluded so a delivery never vouches for itself.
     */
    fun bestLocalFreshness(
        target: StudioDeliveryTargetRevision,
        candidates: List<StudioDeliverySourceRevision>,
    ): Pair<StudioDeliverySourceRevision?, StudioDeliveryFreshnessResult> {
        val independent = candidates.filter { it.sourceBatchId != target.batchId && it.projectId == target.projectId }
        var fallback: Pair<StudioDeliverySourceRevision?, StudioDeliveryFreshnessResult>? = null
        for (candidate in independent) {
            val result = StudioDeliveryFreshness.evaluate(target, candidate)
            if (result.status == StudioDeliveryFreshnessStatus.STALE) return candidate to result
            if (fallback == null || (result.status == StudioDeliveryFreshnessStatus.CONSISTENT &&
                    fallback.second.status == StudioDeliveryFreshnessStatus.UNVERIFIABLE)
            ) {
                fallback = candidate to result
            }
        }
        return fallback ?: (null to StudioDeliveryFreshness.evaluate(target, null))
    }

    private fun readPcbProduction(batch: StudioDeliveryBatch, checkCancelled: () -> Unit): StudioDeliveryPcbManifest? {
        if (batch.area != StudioDeliveryArea.PCB || batch.manifest == null) return null
        val member = batch.fileMembers.firstOrNull {
            it.name == "PCBProduction.json" || it.name == "Draft-Manifest.json"
        } ?: return null
        val file = store.verifiedMemberFile(batch.id, member)
        checkCancelled()
        if (file.length() > StudioDeliveryLimits.MAX_MANIFEST_BYTES) return null
        val production = StudioDeliveryEda.decodePcbProductionManifest(file.readBytes()) ?: return null
        StudioDeliveryEda.verifyPcbProductionConsistency(production, batch.manifest.projectId, batch.manifest.draft, null, null)
        return production
    }
}
