// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.time.Instant
import java.time.OffsetDateTime
import java.util.Locale
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

internal data class FloeworkHeader(
    val schema: Int,
    val kind: String,
    val sourceId: String,
    val contentId: String,
    val title: String,
)

internal data class EdaProjectSummary(
    val projectId: String,
    val title: String,
    val revision: Long,
    val componentCount: Int,
    val boardCount: Int,
    val sheetCount: Int,
    val variants: List<String>,
    /** SHA-256 of the exact canonical `project` value bytes (`ElectronicsSavedSnapshot.digest`). */
    val canonicalProjectSha256: String? = null,
    val rawProjectSha256: String? = null,
    val rawProjectSize: Long? = null,
    val modelReport: StudioDeliveryEdaModelReport = StudioDeliveryEdaModelReport.EMPTY,
)

internal data class IpadReceiptData(
    val id: String,
    val dateMillis: Long,
    val projectId: String,
    val area: StudioDeliveryArea,
    val boardId: String?,
    val variant: String?,
    val revision: String,
    val draft: Boolean,
    val findings: List<StudioDeliveryFinding>,
    val repairs: List<String>,
    val members: List<StudioDeliveryMember>,
    val operationKey: String?,
    val inputRevision: String?,
    val pinned: Boolean,
    val note: String?,
    val snapshot: StudioDeliverySnapshot?,
    val snapshotIssue: String?,
)

/**
 * Strict tree decoders/encoders for the iPadOS 436 delivery JSON formats and
 * Android's own durable receipt. No reflection/serialization plugin required.
 */
internal object StudioDeliveryJson {
    private val json = Json {
        ignoreUnknownKeys = false
        isLenient = false
        allowTrailingComma = false
    }

    // ------------------------------------------------------------------
    // manifest.json (StudioDeliveryPackage.Manifest)
    // ------------------------------------------------------------------

    fun decodeManifest(bytes: ByteArray): StudioDeliveryManifest {
        if (bytes.isEmpty() || bytes.size > StudioDeliveryLimits.MAX_MANIFEST_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "manifest size")
        }
        val root = parseObject(bytes, StudioDeliveryProblem.INVALID_MANIFEST)
        val schema = root.reqInt("schema")
        if (schema != StudioDeliveryLimits.SCHEMA) {
            throw StudioDeliveryException(StudioDeliveryProblem.UNSUPPORTED_SCHEMA, "schema=$schema")
        }
        val title = StudioDeliveryNames.validatedTitle(root.reqString("title", 4_096))
        val projectId = root.reqUuid("projectID")
        val revision = root.reqString("revision", 128)
        val draft = root.reqBool("draft")
        val createdAt = root.reqString("createdAt", 128)
        parseIsoInstant(createdAt) ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "createdAt")
        val language = root.reqString("language", 32)
        if (language != "zh-Hans" && language != "en") {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "language")
        }
        val findings = decodeFindings(root.reqArray("findings", StudioDeliveryLimits.MAX_FINDINGS))
        val repairs = decodeRepairs(root.reqArray("repairs", StudioDeliveryLimits.MAX_REPAIRS))
        validateReview(draft, findings, repairs)

        val filesArray = root.reqArray("files", StudioDeliveryLimits.PER_RUN_FILES)
        if (filesArray.isEmpty()) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "empty files")
        val names = HashSet<String>()
        val paths = HashSet<String>()
        var total = 0L
        val files = filesArray.map { element ->
            val obj = element.asObject(StudioDeliveryProblem.INVALID_MANIFEST)
            val name = obj.reqString("name", 1_024)
            val path = obj.reqString("path", 1_280)
            val bytesValue = obj.reqLong("bytes")
            val sha = obj.reqString("sha256", 64)
            if (!StudioDeliveryNames.isValidMemberName(name) || !names.add(StudioDeliveryNames.canonicalKey(name))) {
                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "member name")
            }
            if (path != "${StudioDeliveryLimits.FILES_DIRECTORY}/$name" || !paths.add(path)) {
                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "member path")
            }
            if (!StudioDeliveryNames.isSha256(sha) || bytesValue <= 0 || bytesValue > StudioDeliveryLimits.PER_FILE_BYTES) {
                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "member digest/size")
            }
            if (bytesValue > StudioDeliveryLimits.PER_RUN_BYTES - total) {
                throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, "run bytes")
            }
            total += bytesValue
            StudioDeliveryFileEntry(name, path, bytesValue, sha)
        }
        val fileCount = root.reqInt("fileCount")
        val totalFileBytes = root.reqLong("totalFileBytes")
        if (fileCount != files.size || totalFileBytes != total) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "file totals")
        }

        val reportObj = root.reqObj("report")
        val reportFile = reportObj.reqString("file", 64)
        val reportBytes = reportObj.reqLong("bytes")
        val reportSha = reportObj.reqString("sha256", 64)
        val pages = reportObj.reqInt("pages")
        val blockers = reportObj.reqInt("blockers")
        val warnings = reportObj.reqInt("warnings")
        val reportRepairs = reportObj.reqInt("repairs")
        if (reportFile != StudioDeliveryLimits.REPORT_NAME || reportBytes <= 0 ||
            reportBytes > StudioDeliveryLimits.PER_FILE_BYTES ||
            totalFileBytes > StudioDeliveryLimits.PER_RUN_BYTES - reportBytes ||
            !StudioDeliveryNames.isSha256(reportSha) ||
            pages !in 1..StudioDeliveryLimits.MAX_REPORT_PAGES
        ) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "report summary")
        }
        val actualBlockers = findings.count { it.severity == StudioDeliverySeverity.BLOCKER }
        if (blockers != actualBlockers || warnings != findings.size - actualBlockers || reportRepairs != repairs.size) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "report counts")
        }
        return StudioDeliveryManifest(
            schema = schema,
            title = title,
            projectId = projectId,
            revision = revision,
            draft = draft,
            createdAt = createdAt,
            language = language,
            files = files,
            fileCount = fileCount,
            totalFileBytes = totalFileBytes,
            report = StudioDeliveryReportSummary(
                file = reportFile,
                bytes = reportBytes,
                sha256 = reportSha,
                pages = pages,
                blockers = blockers,
                warnings = warnings,
                repairs = reportRepairs,
            ),
            findings = findings,
            repairs = repairs,
        )
    }

    fun encodeManifest(manifest: StudioDeliveryManifest): JsonObject = buildJsonObject {
        put("schema", manifest.schema)
        put("title", manifest.title)
        put("projectID", manifest.projectId)
        put("revision", manifest.revision)
        put("draft", manifest.draft)
        put("createdAt", manifest.createdAt)
        put("language", manifest.language)
        put("files", buildJsonArray {
            manifest.files.forEach { f ->
                add(buildJsonObject {
                    put("name", f.name)
                    put("path", f.path)
                    put("bytes", f.bytes)
                    put("sha256", f.sha256)
                })
            }
        })
        put("fileCount", manifest.fileCount)
        put("totalFileBytes", manifest.totalFileBytes)
        put("report", buildJsonObject {
            put("file", manifest.report.file)
            put("bytes", manifest.report.bytes)
            put("sha256", manifest.report.sha256)
            put("pages", manifest.report.pages)
            put("blockers", manifest.report.blockers)
            put("warnings", manifest.report.warnings)
            put("repairs", manifest.report.repairs)
        })
        put("findings", encodeFindings(manifest.findings))
        put("repairs", buildJsonArray { manifest.repairs.forEach { add(JsonPrimitive(it)) } })
    }

    // ------------------------------------------------------------------
    // iPad receipt.json (StudioDeliveryBatch)
    // ------------------------------------------------------------------

    fun decodeIpadReceipt(bytes: ByteArray): IpadReceiptData {
        if (bytes.isEmpty() || bytes.size > StudioDeliveryLimits.MAX_RECEIPT_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "receipt size")
        }
        val root = parseObject(bytes, StudioDeliveryProblem.INVALID_MANIFEST)
        val id = root.reqUuid("id")
        val dateMillis = root.reqIsoMillis("date")
        val review = root.reqObj("review")
        val request = review.reqObj("request")
        val projectId = request.reqUuid("projectID")
        val area = StudioDeliveryArea.fromWire(request.reqString("area", 32))
        if (area == StudioDeliveryArea.UNKNOWN) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "receipt area")
        }
        val boardId = request.optUuid("boardID")
        val variant = request.optString("variant", 128)
        if (area != StudioDeliveryArea.PCB && (boardId != null || variant != null)) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "non-PCB scope")
        }
        val revision = review.reqString("revision", 256)
        if (revision.isEmpty()) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "revision")
        val findings = decodeFindings(review.reqArray("findings", StudioDeliveryLimits.MAX_FINDINGS))
        val repairs = review.optArray("repairs", StudioDeliveryLimits.MAX_REPAIRS)?.let { decodeRepairs(it) }.orEmpty()
        val draft = root.reqBool("draft")
        validateReview(draft, findings, repairs)

        val membersArray = root.reqArray("members", StudioDeliveryLimits.MAX_MEMBERS)
        val seenIds = HashSet<String>()
        var total = 0L
        val members = membersArray.map { element ->
            val obj = element.asObject(StudioDeliveryProblem.INVALID_MANIFEST)
            val kind = StudioDeliveryMemberKind.fromWire(obj.reqString("kind", 32))
                ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "member kind")
            if (kind == StudioDeliveryMemberKind.SNAPSHOT) {
                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "unexpected snapshot member")
            }
            val name = obj.reqString("name", 1_024)
            val memberBytes = obj.reqLong("bytes")
            val sha = obj.reqString("sha256", 64)
            if (!StudioDeliveryNames.isValidBatchMemberName(name) ||
                memberBytes <= 0 || memberBytes > StudioDeliveryLimits.MAX_MEMBER_BYTES ||
                !StudioDeliveryNames.isSha256(sha) ||
                memberBytes > StudioDeliveryLimits.MAX_MEMBER_BYTES + 64L * 1024 * 1024 - total
            ) {
                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "receipt member")
            }
            total += memberBytes
            StudioDeliveryMember(kind, name, memberBytes, sha).also {
                if (!seenIds.add(it.id)) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "duplicate member")
            }
        }
        val archives = members.count { it.kind == StudioDeliveryMemberKind.ARCHIVE }
        val reports = members.count { it.kind == StudioDeliveryMemberKind.REPORT }
        if (archives != reports || archives > 1 ||
            (members.none { it.kind == StudioDeliveryMemberKind.FILE } && root.optObj("snapshot") == null)
        ) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "member shape")
        }
        val operationKey = root.optString("operationKey", 256)
        val inputRevision = root.optString("inputRevision", 256)
        val pinned = root.optBool("pinned") ?: false
        val note = root.optString("note", 4_096)?.let { StudioDeliveryNames.validatedNote(it) }
        val snapshotIssue = root.optString("snapshotIssue", 64)
        if (snapshotIssue != null && snapshotIssue !in setOf("overLimit", "unsavedChanges", "expired")) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "snapshotIssue")
        }
        val snapshotObj = root.optObj("snapshot")
        if (snapshotObj != null && snapshotIssue != null) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "snapshot conflict")
        }
        val snapshot = snapshotObj?.let { decodeSnapshot(it, projectId, area) }
        return IpadReceiptData(
            id = id,
            dateMillis = dateMillis,
            projectId = projectId,
            area = area,
            boardId = boardId,
            variant = variant,
            revision = revision,
            draft = draft,
            findings = findings,
            repairs = repairs,
            members = members,
            operationKey = operationKey,
            inputRevision = inputRevision,
            pinned = pinned,
            note = note,
            snapshot = snapshot,
            snapshotIssue = snapshotIssue,
        )
    }

    private fun decodeSnapshot(obj: JsonObject, projectId: String, area: StudioDeliveryArea): StudioDeliverySnapshot {
        val name = obj.reqString("name", 1_024)
        val format = obj.reqString("format", 32).lowercase(Locale.ROOT)
        val kind = obj.reqString("kind", 64)
        val bytes = obj.reqLong("bytes")
        val sha = obj.reqString("sha256", 64)
        val snapshotProject = obj.reqUuid("projectID")
        val sourceId = obj.reqUuid("sourceID")
        val savedRevision = obj.reqString("savedRevision", 256)
        val includesUnsaved = obj.reqBool("includesUnsaved")
        val ext = name.substringAfterLast('.', "").lowercase(Locale.ROOT)
        val validKind = when (area) {
            StudioDeliveryArea.PCB -> kind == "electronics" && format == "floeeda"
            StudioDeliveryArea.CAD -> (kind == "cad2D" || kind == "cad3D") && format == "floework"
            StudioDeliveryArea.CAM -> kind == "cad3D" && format == "floework"
            StudioDeliveryArea.PRINT -> (kind == "printing" || kind == "cad3D") && format == "floework"
            StudioDeliveryArea.UNKNOWN -> false
        }
        if (!StudioDeliveryNames.isValidBatchMemberName(name) || name != "Source.$format" ||
            ext != format || !validKind || bytes <= 0 || bytes > StudioDeliveryLimits.MAX_SNAPSHOT_BYTES ||
            !StudioDeliveryNames.isSha256(sha) || savedRevision.isEmpty() || snapshotProject != projectId
        ) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "snapshot receipt")
        }
        return StudioDeliverySnapshot(
            name = name,
            format = format,
            kind = kind,
            bytes = bytes,
            sha256 = sha,
            projectId = snapshotProject,
            sourceId = sourceId,
            savedRevision = savedRevision,
            includesUnsaved = includesUnsaved,
        )
    }

    // ------------------------------------------------------------------
    // Android durable batch receipt
    // ------------------------------------------------------------------

    fun encodeBatch(batch: StudioDeliveryBatch): ByteArray = buildJsonObject {
        put("schema", 1)
        put("id", batch.id)
        put("importedAtMillis", batch.importedAtMillis)
        put("sourceDisplayName", batch.sourceDisplayName)
        put("origin", batch.origin.wire)
        put("area", batch.area.wire)
        put("manifest", batch.manifest?.let { encodeManifest(it) } ?: JsonNull)
        put("members", buildJsonArray {
            batch.members.forEach { m ->
                add(buildJsonObject {
                    put("kind", m.kind.wire)
                    put("name", m.name)
                    put("bytes", m.bytes)
                    put("sha256", m.sha256)
                })
            }
        })
        put("archiveSha256", batch.archiveSha256?.let { JsonPrimitive(it) } ?: JsonNull)
        put("snapshot", batch.snapshot?.let { s ->
            buildJsonObject {
                put("name", s.name)
                put("format", s.format)
                put("kind", s.kind)
                put("bytes", s.bytes)
                put("sha256", s.sha256)
                put("projectID", s.projectId)
                put("sourceID", s.sourceId)
                put("savedRevision", s.savedRevision)
                put("includesUnsaved", s.includesUnsaved)
            }
        } ?: JsonNull)
        put("snapshotIssue", batch.snapshotIssue?.let { JsonPrimitive(it) } ?: JsonNull)
        put("pinned", batch.pinned)
        put("note", batch.note?.let { JsonPrimitive(it) } ?: JsonNull)
        put("receiptDateMillis", batch.receiptDateMillis?.let { JsonPrimitive(it) } ?: JsonNull)
        put("receiptBoardId", batch.receiptBoardId?.let { JsonPrimitive(it) } ?: JsonNull)
        put("receiptVariant", batch.receiptVariant?.let { JsonPrimitive(it) } ?: JsonNull)
        put("receiptArea", batch.receiptArea?.wire?.let { JsonPrimitive(it) } ?: JsonNull)
    }.toString().toByteArray(Charsets.UTF_8)

    fun decodeBatch(bytes: ByteArray): StudioDeliveryBatch {
        if (bytes.isEmpty() || bytes.size > StudioDeliveryLimits.MAX_RECEIPT_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "batch receipt size")
        }
        val root = parseObject(bytes, StudioDeliveryProblem.INVALID_MANIFEST)
        if (root.reqInt("schema") != 1) throw StudioDeliveryException(StudioDeliveryProblem.UNSUPPORTED_SCHEMA)
        val manifest = root.optObj("manifest")?.let { decodeManifest(it.toString().toByteArray(Charsets.UTF_8)) }
        val members = root.reqArray("members", StudioDeliveryLimits.MAX_MEMBERS).map { el ->
            val obj = el.asObject(StudioDeliveryProblem.INVALID_MANIFEST)
            StudioDeliveryMember(
                kind = StudioDeliveryMemberKind.fromWire(obj.reqString("kind", 32))
                    ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST),
                name = obj.reqString("name", 1_024),
                bytes = obj.reqLong("bytes"),
                sha256 = obj.reqString("sha256", 64),
            )
        }
        val snapshot = root.optObj("snapshot")?.let { s ->
            StudioDeliverySnapshot(
                name = s.reqString("name", 1_024),
                format = s.reqString("format", 32),
                kind = s.reqString("kind", 64),
                bytes = s.reqLong("bytes"),
                sha256 = s.reqString("sha256", 64),
                projectId = s.reqUuid("projectID"),
                sourceId = s.reqUuid("sourceID"),
                savedRevision = s.reqString("savedRevision", 256),
                includesUnsaved = s.reqBool("includesUnsaved"),
            )
        }
        val origin = StudioDeliveryOrigin.fromWire(root.reqString("origin", 32))
        if (origin == StudioDeliveryOrigin.ZIP_PACKAGE && snapshot != null) {
            // A plain ZIP can never legitimately acquire a snapshot in storage.
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "zip snapshot")
        }
        return StudioDeliveryBatch(
            id = root.reqUuid("id"),
            importedAtMillis = root.reqLong("importedAtMillis"),
            sourceDisplayName = root.reqString("sourceDisplayName", 1_024),
            origin = origin,
            area = StudioDeliveryArea.fromWire(root.reqString("area", 32)),
            manifest = manifest,
            members = members,
            archiveSha256 = root.optString("archiveSha256", 64),
            snapshot = snapshot,
            snapshotIssue = root.optString("snapshotIssue", 64),
            pinned = root.optBool("pinned") ?: false,
            note = root.optString("note", 4_096)?.let { StudioDeliveryNames.validatedNote(it) },
            receiptDateMillis = root.optLong("receiptDateMillis"),
            receiptBoardId = root.optUuid("receiptBoardId"),
            receiptVariant = root.optString("receiptVariant", 128),
            receiptArea = root.optString("receiptArea", 32)?.let { StudioDeliveryArea.fromWire(it) },
        )
    }

    // ------------------------------------------------------------------
    // PortableWorkArchive Project.json + EDAExchange envelope
    // ------------------------------------------------------------------

    fun decodeFloeworkHeader(bytes: ByteArray): FloeworkHeader {
        if (bytes.isEmpty() || bytes.size > StudioDeliveryLimits.MAX_PORTABLE_HEADER_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "Project.json size")
        }
        val root = parseSnapshotObject(bytes)
        val schema = root.snapshotInt("schema")
        val kind = root.snapshotString("kind", 64)
        if (schema != 1 || kind !in PERSONAL_CONTENT_KINDS) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "Project.json header")
        }
        val title = root.snapshotString("title", 4_096)
        if (title.isEmpty() || title.toByteArray(Charsets.UTF_8).size > 1_024 || StudioDeliveryNames.hasControlCharacters(title)) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "Project.json title")
        }
        return FloeworkHeader(
            schema = schema,
            kind = kind,
            sourceId = root.snapshotUuid("sourceID"),
            contentId = root.snapshotUuid("contentID"),
            title = title,
        )
    }

    /** Parses untrusted snapshot JSON, failing with [StudioDeliveryProblem.SNAPSHOT_INVALID]. */
    fun parseSnapshotObject(bytes: ByteArray): JsonObject = try {
        json.parseToJsonElement(bytes.toString(Charsets.UTF_8)) as? JsonObject
            ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "expected object")
    } catch (e: StudioDeliveryException) {
        throw e
    } catch (e: Exception) {
        throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "malformed snapshot JSON", e)
    }

    private fun JsonObject.snapshotString(key: String, maxChars: Int): String {
        val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
        if (!p.isString || p.content.length > maxChars) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
        return p.content
    }

    private fun JsonObject.snapshotUuid(key: String): String =
        StudioDeliveryNames.canonicalUuid(snapshotString(key, 64))
            ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)

    private fun JsonObject.snapshotInt(key: String): Int {
        val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
        if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
        return p.intOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    }

    fun decodeEdaEnvelope(bytes: ByteArray, expectedSourceId: String? = null): EdaProjectSummary =
        StudioDeliveryEda.decodeEnvelope(bytes, expectedSourceId).summary

    fun encodeRestoredCopy(copy: StudioDeliveryRestoredCopy): ByteArray = buildJsonObject {
        put("schema", 1)
        put("id", copy.id)
        put("sourceBatchId", copy.sourceBatchId?.let { JsonPrimitive(it) } ?: JsonNull)
        put("originalProjectId", copy.originalProjectId)
        put("sourceId", copy.sourceId)
        put("title", copy.title)
        put("kind", copy.kind)
        put("format", copy.format)
        put("archiveName", copy.archiveName)
        put("archiveBytes", copy.archiveBytes)
        put("archiveSha256", copy.archiveSha256)
        put("savedRevision", copy.savedRevision)
        put("restoredAtMillis", copy.restoredAtMillis)
        put("files", buildJsonArray {
            copy.files.forEach { f ->
                add(buildJsonObject {
                    put("relativePath", f.relativePath)
                    put("bytes", f.bytes)
                    put("sha256", f.sha256)
                })
            }
        })
        copy.lineage?.let { lineage ->
            put("lineage", buildJsonObject {
                put("copyProjectId", lineage.copyProjectId)
                put("sourceProjectId", lineage.sourceProjectId)
                put("sourceTitle", lineage.sourceTitle)
                put("sourceRevision", lineage.sourceRevision)
                put("sourceSnapshotSha256", lineage.sourceSnapshotSha256)
                put("sourceBatchId", lineage.sourceBatchId?.let { JsonPrimitive(it) } ?: JsonNull)
            })
        }
        copy.edaRevision?.let { put("edaRevision", it) }
        copy.modelReport?.let { report ->
            put("modelReport", buildJsonObject {
                put("referencedCount", report.referencedCount)
                put("embeddedCount", report.embeddedCount)
                put("missingCount", report.missingCount)
                put("unpinnedCount", report.unpinnedCount)
                put("embeddedBytes", report.embeddedBytes)
                put("models", buildJsonArray {
                    report.models.forEach { model ->
                        add(buildJsonObject {
                            put("fileName", model.fileName)
                            put("format", model.format)
                            put("state", model.state.name)
                            model.byteCount?.let { put("byteCount", it) } ?: put("byteCount", JsonNull)
                            put("usedBy", buildJsonArray { model.usedBy.forEach { add(JsonPrimitive(it)) } })
                        })
                    }
                })
            })
        }
    }.toString().toByteArray(Charsets.UTF_8)

    private fun decodeLineage(obj: JsonObject): StudioDeliveryCopyLineage = StudioDeliveryCopyLineage(
        copyProjectId = obj.snapshotUuid("copyProjectId"),
        sourceProjectId = obj.snapshotUuid("sourceProjectId"),
        sourceTitle = obj.snapshotString("sourceTitle", 4_096),
        sourceRevision = obj.snapshotString("sourceRevision", 256),
        sourceSnapshotSha256 = obj.snapshotString("sourceSnapshotSha256", 64),
        sourceBatchId = obj.optSnapshotString("sourceBatchId", 64)?.let { obj.snapshotUuid("sourceBatchId") },
    )

    private fun decodeModelReport(obj: JsonObject): StudioDeliveryEdaModelReport {
        fun reqInt(key: String) = (obj[key] as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull
            ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
        val modelsEl = obj["models"] as? JsonArray ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "models")
        val models = modelsEl.take(StudioDeliveryLimits.MAX_EDA_MODELS * 4).mapNotNull { el ->
            val m = el as? JsonObject ?: return@mapNotNull null
            val state = runCatching {
                StudioDeliveryEdaModelState.valueOf((m["state"] as? JsonPrimitive)?.content.orEmpty())
            }.getOrNull() ?: return@mapNotNull null
            StudioDeliveryEdaModel(
                fileName = m.snapshotString("fileName", 1_024),
                format = m.snapshotString("format", 32),
                state = state,
                byteCount = (m["byteCount"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull,
                usedBy = (m["usedBy"] as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content }.orEmpty(),
            )
        }
        return StudioDeliveryEdaModelReport(
            referencedCount = reqInt("referencedCount"),
            embeddedCount = reqInt("embeddedCount"),
            missingCount = reqInt("missingCount"),
            unpinnedCount = reqInt("unpinnedCount"),
            embeddedBytes = (obj["embeddedBytes"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull ?: 0L,
            models = models,
        )
    }

    private fun JsonObject.optSnapshotString(key: String, maxChars: Int): String? {
        val el = this[key] ?: return null
        if (el is JsonNull) return null
        val p = el as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
        if (!p.isString || p.content.length > maxChars) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
        return p.content
    }

    fun decodeRestoredCopy(bytes: ByteArray): StudioDeliveryRestoredCopy {
        val root = parseSnapshotObject(bytes)
        if (root.snapshotInt("schema") != 1) throw StudioDeliveryException(StudioDeliveryProblem.UNSUPPORTED_SCHEMA)
        val filesEl = root["files"] as? JsonArray
            ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "files")
        if (filesEl.size > StudioDeliveryLimits.MAX_PORTABLE_ENTRIES) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "files")
        }
        val files = filesEl.map { el ->
            val obj = el as? JsonObject ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "file")
            StudioDeliveryRestoredFile(
                relativePath = obj.snapshotString("relativePath", 2_048),
                bytes = (obj["bytes"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
                    ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "bytes"),
                sha256 = obj.snapshotString("sha256", 64),
            )
        }
        return StudioDeliveryRestoredCopy(
            id = root.snapshotUuid("id"),
            sourceBatchId = root.optSnapshotString("sourceBatchId", 64)?.let { root.snapshotUuid("sourceBatchId") },
            originalProjectId = root.snapshotUuid("originalProjectId"),
            sourceId = root.snapshotUuid("sourceId"),
            title = root.snapshotString("title", 4_096),
            kind = root.snapshotString("kind", 64),
            format = root.snapshotString("format", 32),
            archiveName = root.snapshotString("archiveName", 1_024),
            archiveBytes = (root["archiveBytes"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
                ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "archiveBytes"),
            archiveSha256 = root.snapshotString("archiveSha256", 64),
            savedRevision = root.snapshotString("savedRevision", 256),
            restoredAtMillis = (root["restoredAtMillis"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
                ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "restoredAtMillis"),
            files = files,
            lineage = (root["lineage"] as? JsonObject)?.let { decodeLineage(it) },
            edaRevision = (root["edaRevision"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull,
            modelReport = (root["modelReport"] as? JsonObject)?.let { decodeModelReport(it) },
        )
    }

    // ------------------------------------------------------------------
    // Shared validation + strict primitives
    // ------------------------------------------------------------------

    private val PERSONAL_CONTENT_KINDS = setOf(
        "canvas", "diagram", "image", "drawing", "video", "music", "meeting", "chemistry", "biology",
        "latex", "electronics", "building", "cad2D", "cad3D", "printing", "manufacturing", "document",
        "geography", "game",
    )

    private fun validateReview(draft: Boolean, findings: List<StudioDeliveryFinding>, repairs: List<String>) {
        if (!draft && findings.any { it.severity == StudioDeliverySeverity.BLOCKER }) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "formal delivery has blockers")
        }
        for (repair in repairs) {
            if (repair.trim().isEmpty() || repair.length > StudioDeliveryLimits.MAX_REPAIR_CHARS ||
                StudioDeliveryNames.hasControlCharacters(repair)
            ) {
                throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "repair")
            }
        }
    }

    private fun decodeFindings(array: JsonArray): List<StudioDeliveryFinding> = array.map { el ->
        val obj = el.asObject(StudioDeliveryProblem.INVALID_MANIFEST)
        val code = obj.reqString("code", 512)
        val area = obj.reqString("area", 256)
        val severity = when (obj.optString("severity", 32) ?: "warning") {
            "blocker" -> StudioDeliverySeverity.BLOCKER
            "warning" -> StudioDeliverySeverity.WARNING
            else -> throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "severity")
        }
        if (code.isEmpty() || code.toByteArray(Charsets.UTF_8).size > 128 ||
            area.isEmpty() || area.toByteArray(Charsets.UTF_8).size > 64 ||
            StudioDeliveryNames.hasControlCharacters(code) || StudioDeliveryNames.hasControlCharacters(area)
        ) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "finding code/area")
        }
        val zh = (obj.optString("zh", 4_096) ?: "").take(320)
        val en = (obj.optString("en", 4_096) ?: "").take(320)
        if (StudioDeliveryNames.hasControlCharacters(zh) || StudioDeliveryNames.hasControlCharacters(en)) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "finding text")
        }
        val target = obj.optObj("target")
        StudioDeliveryFinding(
            code = code,
            severity = severity,
            area = area,
            objectId = obj.optUuid("objectID"),
            zh = zh,
            en = en,
            repair = obj.optString("repair", 2_048),
            targetLabel = target?.optString("label", 640),
            targetSurface = target?.optString("surface", 64),
        )
    }

    private fun encodeFindings(findings: List<StudioDeliveryFinding>): JsonArray = buildJsonArray {
        findings.forEach { f ->
            add(buildJsonObject {
                put("code", f.code)
                put("severity", if (f.severity == StudioDeliverySeverity.BLOCKER) "blocker" else "warning")
                put("area", f.area)
                put("objectID", f.objectId?.let { JsonPrimitive(it) } ?: JsonNull)
                put("zh", f.zh)
                put("en", f.en)
                put("repair", f.repair?.let { JsonPrimitive(it) } ?: JsonNull)
            })
        }
    }

    private fun decodeRepairs(array: JsonArray): List<String> = array.map { el ->
        val p = el as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST)
        if (!p.isString) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST)
        p.content
    }

    internal fun parseIsoInstant(raw: String): Instant? = runCatching { Instant.parse(raw) }.getOrElse {
        runCatching { OffsetDateTime.parse(raw).toInstant() }.getOrNull()
    }

    private fun parseObject(bytes: ByteArray, problem: StudioDeliveryProblem): JsonObject = try {
        json.parseToJsonElement(bytes.toString(Charsets.UTF_8)).asObject(problem)
    } catch (e: StudioDeliveryException) {
        throw e
    } catch (e: Exception) {
        throw StudioDeliveryException(problem, "malformed JSON", e)
    }

    private fun JsonElement.asObject(problem: StudioDeliveryProblem): JsonObject =
        this as? JsonObject ?: throw StudioDeliveryException(problem, "expected object")

    private fun JsonObject.reqString(key: String, maxChars: Int): String {
        val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        if (!p.isString || p.content.length > maxChars) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        }
        return p.content
    }

    private fun JsonObject.optString(key: String, maxChars: Int): String? {
        val el = this[key] ?: return null
        if (el is JsonNull) return null
        val p = el as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        if (!p.isString || p.content.length > maxChars) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        }
        return p.content
    }

    private fun JsonObject.reqUuid(key: String): String =
        StudioDeliveryNames.canonicalUuid(reqString(key, 64))
            ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)

    private fun JsonObject.optUuid(key: String): String? =
        optString(key, 64)?.let {
            StudioDeliveryNames.canonicalUuid(it)
                ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        }

    private fun JsonObject.reqInt(key: String): Int {
        val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        return p.intOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
    }

    private fun JsonObject.reqLong(key: String): Long {
        val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        return p.longOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
    }

    private fun JsonObject.optInt(key: String): Int? {
        val el = this[key] ?: return null
        if (el is JsonNull) return null
        val p = el as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        return p.intOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
    }

    private fun JsonObject.optLong(key: String): Long? {
        val el = this[key] ?: return null
        if (el is JsonNull) return null
        val p = el as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        return p.longOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
    }

    private fun JsonObject.reqBool(key: String): Boolean {
        val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        return p.booleanOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
    }

    private fun JsonObject.optBool(key: String): Boolean? {
        val el = this[key] ?: return null
        if (el is JsonNull) return null
        val p = el as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        return p.booleanOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
    }

    private fun JsonObject.reqObj(key: String): JsonObject =
        this[key] as? JsonObject ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)

    private fun JsonObject.optObj(key: String): JsonObject? {
        val el = this[key] ?: return null
        if (el is JsonNull) return null
        return el as? JsonObject ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
    }

    private fun JsonObject.reqArray(key: String, maxItems: Int): JsonArray {
        val arr = this[key] as? JsonArray ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        if (arr.size > maxItems) throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, key)
        return arr
    }

    private fun JsonObject.optArray(key: String, maxItems: Int): JsonArray? {
        val el = this[key] ?: return null
        if (el is JsonNull) return null
        val arr = el as? JsonArray ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
        if (arr.size > maxItems) throw StudioDeliveryException(StudioDeliveryProblem.TOO_LARGE, key)
        return arr
    }

    private fun JsonObject.reqIsoMillis(key: String): Long {
        val raw = reqString(key, 128)
        return parseIsoInstant(raw)?.toEpochMilli()
            ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, key)
    }
}
