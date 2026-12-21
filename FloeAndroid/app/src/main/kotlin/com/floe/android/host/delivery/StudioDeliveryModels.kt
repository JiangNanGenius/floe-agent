// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.text.Normalizer
import java.util.Locale
import java.util.UUID

/**
 * Android reader/history model for iPadOS 436–437 Studio engineering deliveries.
 *
 * Format authority (read-only reference):
 *  - `FloeAgent/FloeApp/Space/StudioDeliveryPackage.swift` (`manifest.json` +
 *    `Report.pdf` + `files/<name>` inside the delivery ZIP; schema 1).
 *  - `FloeAgent/FloeApp/Space/StudioDeliveryCenter.swift` (`receipt.json`,
 *    `StudioDeliveryBatch`, `StudioDeliverySnapshotCodec`, comparison).
 *
 * Hard truth rules:
 *  - A delivery ZIP carries `manifest.json`, `Report.pdf` and `files/…` ONLY.
 *    It never contains a restorable source snapshot. Only an imported iPad
 *    batch directory (`receipt.json` + `snapshot/Source.floework|floeeda`) or
 *    an explicitly imported `Source.floework` / `Source.floeeda` may carry a
 *    verified snapshot. A plain ZIP is NEVER upgraded with a fabricated one.
 *  - All byte/count/name limits mirror iPadOS so a package accepted here is
 *    never silently broader than the producer's contract.
 */
internal object StudioDeliveryLimits {
    const val SCHEMA = 1
    const val MANIFEST_NAME = "manifest.json"
    const val REPORT_NAME = "Report.pdf"
    const val FILES_DIRECTORY = "files"
    const val PACKAGE_DIRECTORY = "package"
    const val RECEIPT_NAME = "receipt.json"
    const val SNAPSHOT_DIRECTORY = "snapshot"
    const val PORTABLE_SNAPSHOT_NAME = "Source.floework"
    const val ELECTRONICS_SNAPSHOT_NAME = "Source.floeeda"

    const val MAX_MANIFEST_BYTES = 2L * 1024 * 1024
    const val MAX_RECEIPT_BYTES = 8L * 1024 * 1024
    const val MAX_FINDINGS = 256
    const val MAX_REPAIRS = 64
    const val MAX_REPAIR_CHARS = 500
    const val MAX_TITLE_CHARS = 160
    const val MAX_REPORT_PAGES = 200
    const val MAX_NOTE_CHARS = 500
    const val MAX_DISPLAY_NAME_UTF8 = 255

    const val PER_FILE_BYTES = 256L * 1024 * 1024
    const val PER_RUN_BYTES = 1024L * 1024 * 1024
    const val PER_RUN_FILES = 32
    const val ARCHIVE_OVERHEAD_ALLOWANCE = 32L * 1024 * 1024
    const val MAX_ARCHIVE_BYTES = PER_RUN_BYTES + ARCHIVE_OVERHEAD_ALLOWANCE

    const val MAX_MEMBER_BYTES = 1024L * 1024 * 1024
    const val MAX_SNAPSHOT_BYTES = 256L * 1024 * 1024
    const val MAX_MEMBERS = 40
    const val MAX_PACKAGE_NODES = 16_384
    const val MAX_PACKAGE_UNCOMPRESSED_BYTES = 512L * 1024 * 1024
    const val MAX_PORTABLE_ENTRIES = 20_000
    const val MAX_PORTABLE_HEADER_BYTES = 8_192L

    /** iPadOS `EDAPortableAssets` / `EDBoard3DModelBudget` v1 envelope bounds. */
    const val MAX_EDA_ENVELOPE_BYTES = 192L * 1024 * 1024
    const val MAX_EDA_LEGACY_BYTES = 64L * 1024 * 1024
    const val MAX_EDA_MODELS = 48
    const val MAX_EDA_MODEL_BYTES = 64L * 1024 * 1024
    const val MAX_EDA_ASSET_TOTAL_BYTES = 128L * 1024 * 1024
    const val MAX_EDA_LIBRARY_SNAPSHOT_BYTES = 8L * 1024 * 1024

    const val TEXT_PREVIEW_LIMIT = 256 * 1024
    const val COMPARE_TEXT_LIMIT = 256 * 1024
    const val COMPARE_SECTION_LINE_LIMIT = 80
}

internal enum class StudioDeliveryArea(val wire: String) {
    CAD("cad"),
    CAM("cam"),
    PRINT("print"),
    PCB("pcb"),
    UNKNOWN("unknown"),
    ;

    companion object {
        fun fromWire(raw: String?): StudioDeliveryArea =
            entries.firstOrNull { it.wire == raw } ?: UNKNOWN

        /** Mirrors `StudioDeliveryArea.choices(_:)` for `PersonalContentKind`. */
        fun choices(kind: String?): List<StudioDeliveryArea> = when (kind) {
            "cad3D" -> listOf(CAD, PRINT, CAM)
            "cad2D" -> listOf(CAD)
            "electronics" -> listOf(PCB)
            "printing" -> listOf(PRINT)
            else -> emptyList()
        }
    }
}

internal enum class StudioDeliveryOrigin(val wire: String) {
    /** A standalone `.zip` with manifest + report + files (no snapshot). */
    ZIP_PACKAGE("zip"),

    /** An iPadOS `StudioDeliveries/<project>/<batch>` folder with receipt. */
    IPAD_BATCH("batch"),

    /** A user-picked `Source.floework` / `Source.floeeda` without a ZIP. */
    STANDALONE_SNAPSHOT("snapshot"),
    ;

    companion object {
        fun fromWire(raw: String?): StudioDeliveryOrigin =
            entries.firstOrNull { it.wire == raw } ?: ZIP_PACKAGE
    }
}

internal enum class StudioDeliverySeverity { BLOCKER, WARNING }

internal data class StudioDeliveryFinding(
    val code: String,
    val severity: StudioDeliverySeverity,
    val area: String,
    val objectId: String?,
    val zh: String,
    val en: String,
    val repair: String?,
    val targetLabel: String? = null,
    val targetSurface: String? = null,
) {
    fun localized(chinese: Boolean): String = when {
        chinese && zh.isNotBlank() -> zh
        !chinese && en.isNotBlank() -> en
        zh.isNotBlank() -> zh
        else -> en
    }
}

internal data class StudioDeliveryFileEntry(
    val name: String,
    val path: String,
    val bytes: Long,
    val sha256: String,
)

internal data class StudioDeliveryReportSummary(
    val file: String,
    val bytes: Long,
    val sha256: String,
    val pages: Int,
    val blockers: Int,
    val warnings: Int,
    val repairs: Int,
)

internal data class StudioDeliveryManifest(
    val schema: Int,
    val title: String,
    val projectId: String,
    val revision: String,
    val draft: Boolean,
    val createdAt: String,
    val language: String,
    val files: List<StudioDeliveryFileEntry>,
    val fileCount: Int,
    val totalFileBytes: Long,
    val report: StudioDeliveryReportSummary,
    val findings: List<StudioDeliveryFinding>,
    val repairs: List<String>,
) {
    val blockers: Int get() = findings.count { it.severity == StudioDeliverySeverity.BLOCKER }
    val warnings: Int get() = findings.size - blockers
}

internal enum class StudioDeliveryMemberKind(val wire: String) {
    FILE("file"),
    REPORT("report"),
    ARCHIVE("archive"),
    SNAPSHOT("snapshot"),
    ;

    companion object {
        fun fromWire(raw: String?): StudioDeliveryMemberKind? =
            entries.firstOrNull { it.wire == raw }
    }
}

internal data class StudioDeliveryMember(
    val kind: StudioDeliveryMemberKind,
    val name: String,
    val bytes: Long,
    val sha256: String,
) {
    val id: String get() = kind.wire + "/" + name
}

internal data class StudioDeliverySnapshot(
    val name: String,
    val format: String,
    val kind: String,
    val bytes: Long,
    val sha256: String,
    val projectId: String,
    val sourceId: String,
    val savedRevision: String,
    val includesUnsaved: Boolean,
)

internal data class StudioDeliveryBatch(
    val id: String,
    val importedAtMillis: Long,
    val sourceDisplayName: String,
    val origin: StudioDeliveryOrigin,
    val area: StudioDeliveryArea,
    val manifest: StudioDeliveryManifest?,
    val members: List<StudioDeliveryMember>,
    val archiveSha256: String?,
    val snapshot: StudioDeliverySnapshot? = null,
    val snapshotIssue: String? = null,
    val pinned: Boolean = false,
    val note: String? = null,
    /** Exact iPad receipt `date` when imported from a batch folder. */
    val receiptDateMillis: Long? = null,
    /** iPad `review.request` scope when a receipt was imported. */
    val receiptBoardId: String? = null,
    val receiptVariant: String? = null,
    /** iPad `review.request.area` when a receipt was imported (defaults to [area]). */
    val receiptArea: StudioDeliveryArea? = null,
) {
    val title: String get() = manifest?.title ?: snapshot?.let { sourceDisplayName } ?: sourceDisplayName
    val projectId: String? get() = manifest?.projectId ?: snapshot?.projectId
    val revision: String? get() = manifest?.revision ?: snapshot?.savedRevision
    val draft: Boolean get() = manifest?.draft ?: false
    val findings: List<StudioDeliveryFinding> get() = manifest?.findings.orEmpty()
    val repairs: List<String> get() = manifest?.repairs.orEmpty()
    val blockers: Int get() = manifest?.blockers ?: 0
    val warnings: Int get() = manifest?.warnings ?: 0

    /** True ONLY when a real, structurally verified source snapshot exists. */
    val hasRestorableSnapshot: Boolean get() = snapshot != null

    val sortDateMillis: Long get() = receiptDateMillis ?: importedAtMillis
    val reportMember: StudioDeliveryMember? get() = members.firstOrNull { it.kind == StudioDeliveryMemberKind.REPORT }
    val archiveMember: StudioDeliveryMember? get() = members.firstOrNull { it.kind == StudioDeliveryMemberKind.ARCHIVE }
    val fileMembers: List<StudioDeliveryMember> get() = members.filter { it.kind == StudioDeliveryMemberKind.FILE }
}

internal data class StudioDeliveryRestoredFile(
    val relativePath: String,
    val bytes: Long,
    val sha256: String,
)

/** Provenance recorded inside a restored independent copy; never an authorization token. */
internal data class StudioDeliveryCopyLineage(
    val copyProjectId: String,
    val sourceProjectId: String,
    val sourceTitle: String,
    val sourceRevision: String,
    val sourceSnapshotSha256: String,
    val sourceBatchId: String?,
)

/** An independent copy restored from a verified snapshot; never overwrites its source. */
internal data class StudioDeliveryRestoredCopy(
    val id: String,
    val sourceBatchId: String?,
    val originalProjectId: String,
    val sourceId: String,
    val title: String,
    val kind: String,
    val format: String,
    val archiveName: String,
    val archiveBytes: Long,
    val archiveSha256: String,
    val savedRevision: String,
    val restoredAtMillis: Long,
    val files: List<StudioDeliveryRestoredFile>,
    val lineage: StudioDeliveryCopyLineage? = null,
    val edaRevision: Long? = null,
    val modelReport: StudioDeliveryEdaModelReport? = null,
) {
    val hasVerifiedLineage: Boolean
        get() = lineage != null && lineage.copyProjectId == id && lineage.sourceProjectId != id
}

internal enum class StudioDeliveryProblem {
    UNSUPPORTED_FILE,
    INVALID_ZIP,
    UNSAFE_PATH,
    UNSUPPORTED_SCHEMA,
    INVALID_MANIFEST,
    REPORT_INVALID,
    DIGEST_MISMATCH,
    SOURCE_CHANGED,
    TOO_LARGE,
    STORAGE_UNAVAILABLE,
    DUPLICATE_OR_CONFLICT,
    SNAPSHOT_MISSING,
    SNAPSHOT_INVALID,
    SNAPSHOT_TOO_LARGE,
    FOREIGN_PROJECT,
    GRANT_REVOKED,
    CANCELLED,
    IO,
}

internal class StudioDeliveryException(
    val problem: StudioDeliveryProblem,
    val detail: String? = null,
    cause: Throwable? = null,
) : Exception(detail, cause)

internal data class StudioDeliveryComparison(
    val projectId: String?,
    val baseId: String,
    val targetId: String,
    val sections: List<Section>,
    val notes: List<String>,
) {
    val totalChanges: Int get() = sections.sumOf { it.totalChanges }

    data class Section(
        val category: Category,
        val lines: List<String>,
        val totalChanges: Int,
    )

    enum class Category { PARAMETERS, ASSETS, OPERATIONS, ISSUES, FILES }
}

/** Candidate detection + exact iPadOS 436 export naming → area mapping. */
internal object StudioDeliveryFileKinds {
    private val importExtensions = setOf("zip", "floework", "floeeda")

    fun extensionOf(name: String): String {
        val dot = name.lastIndexOf('.')
        if (dot < 0 || dot == name.length - 1) return ""
        return name.substring(dot + 1).lowercase(Locale.ROOT)
    }

    fun isSupportedImportName(name: String): Boolean =
        extensionOf(name) in importExtensions

    fun isSnapshotName(name: String): Boolean =
        extensionOf(name).let { it == "floework" || it == "floeeda" }

    fun mimeFor(name: String): String = when (extensionOf(name)) {
        "floeeda" -> "application/json"
        "floework", "zip" -> "application/zip"
        "pdf" -> "application/pdf"
        "json" -> "application/json"
        "md" -> "text/markdown"
        "csv" -> "text/csv"
        "svg" -> "image/svg+xml"
        "xml" -> "application/xml"
        "txt", "nc", "gcode", "dxf", "stl", "gbr", "drl", "ctb" -> "text/plain"
        else -> "application/octet-stream"
    }

    val pickerMimeTypes: List<String> = listOf(
        "application/zip",
        "application/x-zip-compressed",
        "application/json",
        "application/octet-stream",
    )

    /**
     * Maps the exact standalone filenames emitted by iPadOS 436
     * `StudioCADDelivery`, `StudioPrintDelivery`, `StudioPCBDelivery`.
     * Unknown names return `null` rather than guessing.
     */
    fun areaForExportName(rawName: String): StudioDeliveryArea {
        val name = rawName.removePrefix("Draft-")
        val lower = name.lowercase(Locale.ROOT)
        if (lower == "model.stl" || Regex("^sketch-\\d+\\.dxf$").matches(lower) ||
            Regex("^drawing-\\d+\\.dxf$").matches(lower)
        ) {
            return StudioDeliveryArea.CAD
        }
        if (Regex("^plate-\\d+\\.(gcode|ctb)$").matches(lower) || lower == "plates.json") {
            return StudioDeliveryArea.PRINT
        }
        if (lower == "cam-review.json" || lower == "cam-review.md" ||
            lower == "toolpath.json" || lower == "toolpath.nc"
        ) {
            return StudioDeliveryArea.CAM
        }
        if (lower == "pcbproduction.json" || lower == "manifest.json" ||
            lower == "gerber-manifest.json" || lower == "excellon-manifest.json" ||
            lower == "bom.csv" || lower == "positions.csv" || lower == "erc.json" ||
            lower == "drc.json" || lower == "outline.gbr" || lower == "board.svg" ||
            lower.startsWith("copper-l") && lower.endsWith(".gbr") ||
            lower.startsWith("drill-") && lower.endsWith(".drl") ||
            Regex("^(mask|paste|legend|assemblyoutline)-(top|bot)\\.gbr$").matches(lower) ||
            Regex("^sheet-[0-9a-f-]{36}\\.svg$").matches(lower)
        ) {
            return StudioDeliveryArea.PCB
        }
        return StudioDeliveryArea.UNKNOWN
    }

    /**
     * Resolves the area without inventing one: a receipt's explicit area wins;
     * otherwise all finding areas / recognized export filenames must agree.
     */
    fun resolveArea(
        receiptArea: StudioDeliveryArea?,
        findings: List<StudioDeliveryFinding>,
        fileNames: List<String>,
    ): StudioDeliveryArea {
        if (receiptArea != null && receiptArea != StudioDeliveryArea.UNKNOWN) return receiptArea
        val fromFindings = findings.map { fromWireOrNull(it.area) }.filterNotNull().toSet()
        if (fromFindings.size == 1) return fromFindings.single()
        if (fromFindings.size > 1) return StudioDeliveryArea.UNKNOWN
        val fromFiles = fileNames.map { areaForExportName(it) }.filter { it != StudioDeliveryArea.UNKNOWN }.toSet()
        return if (fromFiles.size == 1) fromFiles.single() else StudioDeliveryArea.UNKNOWN
    }

    private fun fromWireOrNull(raw: String): StudioDeliveryArea? =
        StudioDeliveryArea.entries.firstOrNull { it.wire == raw }
}

internal object StudioDeliveryNames {
    private val sha256Regex = Regex("^[0-9a-f]{64}$")
    private val revisionRegex = Regex("^[0-9a-f]{64}$")
    private val uuidRegex = Regex(
        "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$",
    )

    fun canonicalUuid(raw: String): String? {
        if (!uuidRegex.matches(raw)) return null
        return runCatching { UUID.fromString(raw).toString().lowercase(Locale.ROOT) }.getOrNull()
    }

    fun isSha256(value: String): Boolean = sha256Regex.matches(value)
    fun isRevision(value: String): Boolean = revisionRegex.matches(value)

    fun hasControlCharacters(value: String): Boolean =
        value.any { it.code < 0x20 || it.code == 0x7f }

    /** Mirrors `RunOutputFile.isValidDisplayName`. */
    fun isValidDisplayName(name: String): Boolean {
        if (name.isEmpty() || name.toByteArray(Charsets.UTF_8).size > StudioDeliveryLimits.MAX_DISPLAY_NAME_UTF8) {
            return false
        }
        if (name.startsWith(".") || name == "." || name == "..") return false
        return name.none { it == '/' || it == '\\' || it.code == 0 || it.code < 0x20 || it.code == 0x7f }
    }

    /** Mirrors `StudioDeliveryPackage.isValidMemberName`. */
    fun isValidMemberName(name: String): Boolean {
        if (!isValidDisplayName(name) || name.contains(":")) return false
        val key = canonicalKey(name)
        return key != StudioDeliveryLimits.MANIFEST_NAME && key != StudioDeliveryLimits.REPORT_NAME.lowercase(Locale.ROOT)
    }

    /** Mirrors `StudioDeliveryBatch.isMemberName`. */
    fun isValidBatchMemberName(name: String): Boolean =
        isValidDisplayName(name) && !name.contains(":") &&
            name !in listOf("", ".", "..", StudioDeliveryLimits.RECEIPT_NAME)

    /** NFC + lowercase canonical key used for duplicate/case-collision checks. */
    fun canonicalKey(name: String): String =
        Normalizer.normalize(name, Normalizer.Form.NFC).lowercase(Locale.ROOT)

    fun validatedTitle(raw: String): String {
        val value = raw.trim()
        if (value.isEmpty() || value.length > StudioDeliveryLimits.MAX_TITLE_CHARS ||
            value.toByteArray(Charsets.UTF_8).size > 600 || hasControlCharacters(value)
        ) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "invalid title")
        }
        return value
    }

    fun validatedNote(raw: String?): String? {
        if (raw == null) return null
        val clean = raw.trim()
        if (clean.isEmpty()) return null
        if (clean.length > StudioDeliveryLimits.MAX_NOTE_CHARS || hasControlCharacters(clean)) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "invalid note")
        }
        return clean
    }
}
