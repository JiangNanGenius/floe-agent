// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.File
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.util.EnumMap
import java.util.Locale
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull

/**
 * Verified version comparison mirroring `StudioDeliveryCenter.compare` and
 * `StudioConflictComparator` (parameters, assets, operations, findings, files).
 *
 * Both batches are fully re-verified from disk before any diff is computed.
 * Plain ZIPs without a snapshot compare findings + deliverable files and state
 * explicitly that no itemized source snapshot comparison is available.
 */
internal class StudioDeliveryComparator(
    private val store: StudioDeliveryStore,
) {
    fun compare(
        baseId: String,
        targetId: String,
        chinese: Boolean,
        checkCancelled: () -> Unit = {},
    ): StudioDeliveryComparison {
        val base = store.verifyAll(baseId, checkCancelled)
        val target = store.verifyAll(targetId, checkCancelled)
        val baseProject = base.projectId
        val targetProject = target.projectId
        if (baseProject != null && targetProject != null && baseProject != targetProject) {
            throw StudioDeliveryException(StudioDeliveryProblem.FOREIGN_PROJECT, "different projects")
        }
        val (first, second) = if (base.sortDateMillis < target.sortDateMillis ||
            (base.sortDateMillis == target.sortDateMillis && base.id <= target.id)
        ) {
            base to target
        } else {
            target to base
        }

        val sections = ArrayList<StudioDeliveryComparison.Section>()
        val notes = ArrayList<String>()
        val internalFileLines = ArrayList<String>()
        var internalFileTotal = 0
        val aSnap = first.snapshot
        val bSnap = second.snapshot
        if (aSnap != null && bSnap != null) {
            if (aSnap.sha256 == bSnap.sha256) {
                sections += emptySnapshotSections()
            } else if (aSnap.format != bSnap.format) {
                notes += t(
                    chinese,
                    "两个版本的工程快照格式不同，无法逐项比较。",
                    "The two versions use different snapshot formats and can't be compared item by item.",
                )
                sections += emptySnapshotSections()
            } else {
                val aFile = store.verifiedMemberFile(
                    first.id,
                    StudioDeliveryMember(StudioDeliveryMemberKind.SNAPSHOT, aSnap.name, aSnap.bytes, aSnap.sha256),
                )
                val bFile = store.verifiedMemberFile(
                    second.id,
                    StudioDeliveryMember(StudioDeliveryMemberKind.SNAPSHOT, bSnap.name, bSnap.bytes, bSnap.sha256),
                )
                when (aSnap.format) {
                    "floework" -> comparePortableSnapshots(
                        aFile, bFile, first, second, chinese, sections, notes, internalFileLines, checkCancelled,
                    )
                    "floeeda" -> compareEdaSnapshots(aFile, bFile, chinese, sections, notes)
                    else -> sections += emptySnapshotSections()
                }
                internalFileTotal = sections.firstOrNull { it.category == StudioDeliveryComparison.Category.FILES }?.totalChanges ?: 0
                sections.removeAll { it.category == StudioDeliveryComparison.Category.FILES }
            }
        } else {
            if (aSnap == null && bSnap == null) {
                notes += t(
                    chinese,
                    "交付包未包含工程快照，仅比较检查问题与交付文件；含快照的 iPad 批次或 Source 快照可逐项比较。",
                    "No project snapshot is attached, so only findings and deliverable files are compared. Import an iPad batch or Source snapshot for itemized comparison.",
                )
            } else {
                notes += t(
                    chinese,
                    "其中一个版本未包含工程快照，仅比较检查问题与交付文件。",
                    "One version has no project snapshot, so only findings and deliverable files are compared.",
                )
            }
            sections += emptySnapshotSections()
        }

        sections += compareFindings(first, second, chinese)
        val deliverableFiles = compareFiles(first, second, chinese)
        val mergedFileLines = internalFileLines + deliverableFiles.lines
        sections += StudioDeliveryComparison.Section(
            category = StudioDeliveryComparison.Category.FILES,
            lines = mergedFileLines,
            totalChanges = internalFileTotal + deliverableFiles.totalChanges,
        )
        return StudioDeliveryComparison(
            projectId = second.projectId ?: first.projectId,
            baseId = first.id,
            targetId = second.id,
            sections = sections,
            notes = notes,
        )
    }

    private fun emptySnapshotSections() = listOf(
        StudioDeliveryComparison.Section(StudioDeliveryComparison.Category.PARAMETERS, emptyList(), 0),
        StudioDeliveryComparison.Section(StudioDeliveryComparison.Category.ASSETS, emptyList(), 0),
        StudioDeliveryComparison.Section(StudioDeliveryComparison.Category.OPERATIONS, emptyList(), 0),
    )

    // ------------------------------------------------------------------
    // Findings & deliverable files (StudioDeliveryCenter.compareFindings/Files)
    // ------------------------------------------------------------------

    private data class FindingKey(val area: String, val code: String, val objectId: String?)

    private fun compareFindings(
        first: StudioDeliveryBatch,
        second: StudioDeliveryBatch,
        chinese: Boolean,
    ): StudioDeliveryComparison.Section {
        fun key(f: StudioDeliveryFinding) = FindingKey(f.area, f.code, f.objectId)
        fun describe(f: StudioDeliveryFinding): String {
            val tag = if (f.severity == StudioDeliverySeverity.BLOCKER) t(chinese, "阻碍", "Blocker")
                else t(chinese, "提醒", "Warning")
            return "[$tag] ${f.localized(chinese)}"
        }
        val old = LinkedHashMap<FindingKey, StudioDeliveryFinding>()
        first.findings.forEach { old.putIfAbsent(key(it), it) }
        val new = LinkedHashMap<FindingKey, StudioDeliveryFinding>()
        second.findings.forEach { new.putIfAbsent(key(it), it) }

        val lines = ArrayList<String>()
        for ((k, item) in new) if (old[k] == null) lines += "+ " + describe(item)
        for ((k, item) in old) if (new[k] == null) lines += "− " + describe(item)
        for ((k, item) in new) {
            val prior = old[k]
            if (prior != null && prior.severity != item.severity) lines += "∆ " + describe(item)
        }
        val oldRepairs = first.repairs.toSet()
        for (repair in second.repairs) {
            if (repair !in oldRepairs) lines += "+ " + t(chinese, "已修复：", "Repaired: ") + repair
        }
        return StudioDeliveryComparison.Section(StudioDeliveryComparison.Category.ISSUES, lines, lines.size)
    }

    private fun compareFiles(
        first: StudioDeliveryBatch,
        second: StudioDeliveryBatch,
        chinese: Boolean,
    ): StudioDeliveryComparison.Section {
        val old = first.fileMembers.associateBy { it.name }
        val new = second.fileMembers.associateBy { it.name }
        val lines = ArrayList<String>()
        for (name in (old.keys + new.keys).sorted()) {
            val x = old[name]
            val y = new[name]
            val oldSize = x?.let { formatBytes(it.bytes) } ?: "–"
            val newSize = y?.let { formatBytes(it.bytes) } ?: "–"
            when {
                x == null && y != null -> lines += "+ $name ($newSize)"
                x != null && y == null -> lines += "− $name ($oldSize)"
                x != null && y != null && (x.sha256 != y.sha256 || x.bytes != y.bytes) ->
                    lines += "∆ $name ($oldSize → $newSize)"
            }
        }
        if (first.snapshot?.sha256 != second.snapshot?.sha256) {
            val label = t(chinese, "工程快照", "Project snapshot")
            when {
                first.snapshot == null -> lines += "+ $label"
                second.snapshot == null -> lines += "− $label"
                else -> lines += "∆ $label"
            }
        }
        return StudioDeliveryComparison.Section(StudioDeliveryComparison.Category.FILES, lines, lines.size)
    }

    // ------------------------------------------------------------------
    // PortableWorkArchive (.floework) comparison
    // ------------------------------------------------------------------

    private data class PortableEntry(
        val size: Long,
        val sha256: String,
        val text: String?,
        val json: JsonElement?,
    )

    private fun comparePortableSnapshots(
        aFile: File,
        bFile: File,
        first: StudioDeliveryBatch,
        second: StudioDeliveryBatch,
        chinese: Boolean,
        sections: MutableList<StudioDeliveryComparison.Section>,
        notes: MutableList<String>,
        internalFileLines: MutableList<String>,
        checkCancelled: () -> Unit,
    ) {
        val oldEntries = try {
            readPortableForCompare(aFile, checkCancelled)
        } catch (e: StudioDeliveryException) {
            notes += t(chinese, "较早的工程包无法安全读取或超过比较上限，未逐项比较。", "The earlier project archive couldn't be read safely or exceeds the comparison limit.")
            sections += emptySnapshotSections()
            return
        }
        val newEntries = try {
            readPortableForCompare(bFile, checkCancelled)
        } catch (e: StudioDeliveryException) {
            notes += t(chinese, "较新的工程包无法安全读取或超过比较上限，未逐项比较。", "The newer project archive couldn't be read safely or exceeds the comparison limit.")
            sections += emptySnapshotSections()
            return
        }

        val categorized = linkedMapOf(
            StudioDeliveryComparison.Category.PARAMETERS to mutableListOf<String>(),
            StudioDeliveryComparison.Category.ASSETS to mutableListOf<String>(),
            StudioDeliveryComparison.Category.OPERATIONS to mutableListOf<String>(),
            StudioDeliveryComparison.Category.FILES to mutableListOf<String>(),
        )
        val totals = EnumMapCounter()
        var binaryChanges = 0
        var opaqueCadExtensions = false

        fun emit(category: StudioDeliveryComparison.Category, line: String) {
            totals.increment(category)
            val bucket = categorized.getOrPut(category) { ArrayList() }
            if (bucket.size < StudioDeliveryLimits.COMPARE_SECTION_LINE_LIMIT * 2) bucket += line
        }

        compareArchiveHeader(oldEntries["Project.json"], newEntries["Project.json"], chinese) { emit(StudioDeliveryComparison.Category.FILES, it) }

        val area = if (second.area != StudioDeliveryArea.UNKNOWN) second.area else first.area
        if (area == StudioDeliveryArea.CAD || area == StudioDeliveryArea.CAM || area == StudioDeliveryArea.PRINT ||
            oldEntries.containsKey("Document.floecad/document.json") || newEntries.containsKey("Document.floecad/document.json")
        ) {
            val cadNote = compareCadDocuments(
                oldEntries["Document.floecad/document.json"],
                newEntries["Document.floecad/document.json"],
                chinese,
            ) { emit(StudioDeliveryComparison.Category.PARAMETERS, it) }
            if (cadNote != null) {
                notes += cadNote
                opaqueCadExtensions = true
            }
        }

        for (name in (oldEntries.keys + newEntries.keys).sorted()) {
            checkCancelled()
            if (name == "Document.floecad/document.json" || name == "LibraryCopy.json" || name == "Project.json") continue
            val a = oldEntries[name]
            val b = newEntries[name]
            if (name.startsWith("Document.floecad/blobs/")) {
                if (a?.sha256 != b?.sha256) {
                    binaryChanges++
                    emit(StudioDeliveryComparison.Category.ASSETS, "∆ ${name.take(90)}")
                }
                continue
            }
            if (a == null && b != null) {
                emit(if (b.text != null) StudioDeliveryComparison.Category.FILES else StudioDeliveryComparison.Category.ASSETS, "+ ${name.take(100)} (${formatBytes(b.size)})")
                if (b.text == null) binaryChanges++
                continue
            }
            if (a != null && b == null) {
                emit(if (a.text != null) StudioDeliveryComparison.Category.FILES else StudioDeliveryComparison.Category.ASSETS, "− ${name.take(100)}")
                if (a.text == null) binaryChanges++
                continue
            }
            if (a == null || b == null || a.sha256 == b.sha256) continue
            when {
                name == "Printing/print.json" || name == "Printing/manifest.json" -> {
                    comparePrintJson(a.json, b.json, name, chinese) { emit(StudioDeliveryComparison.Category.OPERATIONS, it) }
                }
                name == "Manufacturing/draft.json" || name.endsWith("/draft.json") -> {
                    compareCamJson(a.json, b.json, name, chinese) { emit(StudioDeliveryComparison.Category.OPERATIONS, it) }
                }
                a.text != null && b.text != null -> {
                    appendTextDiff(name, a.text, b.text, chinese) { emit(StudioDeliveryComparison.Category.FILES, it) }
                }
                else -> {
                    emit(
                        if (a.text != null && b.text != null) StudioDeliveryComparison.Category.FILES else StudioDeliveryComparison.Category.ASSETS,
                        "∆ ${name.take(90)} (${formatBytes(a.size)} → ${formatBytes(b.size)})",
                    )
                    binaryChanges++
                }
            }
        }
        if (binaryChanges > 0) {
            notes += t(
                chinese,
                "$binaryChanges 项二进制素材/几何缓存仅按内容摘要与大小比对，不支持内部结构逐项比较。",
                "$binaryChanges binary asset/geometry change(s) compared by digest and size only; internal structure comparison is unsupported.",
            )
        }
        if (opaqueCadExtensions) {
            notes += t(
                chinese,
                "部分网格/曲面/装配/工程图扩展记录暂不支持逐项比较。",
                "Some mesh/surface/assembly/drawing extension records can't be expanded item by item.",
            )
        }
        for (category in listOf(
            StudioDeliveryComparison.Category.PARAMETERS,
            StudioDeliveryComparison.Category.ASSETS,
            StudioDeliveryComparison.Category.OPERATIONS,
        )) {
            sections += StudioDeliveryComparison.Section(
                category = category,
                lines = categorized[category].orEmpty(),
                totalChanges = totals[category],
            )
        }
        categorized[StudioDeliveryComparison.Category.FILES]?.let { fileLines ->
            internalFileLines += fileLines
            if (fileLines.isNotEmpty()) {
                sections += StudioDeliveryComparison.Section(
                    StudioDeliveryComparison.Category.FILES,
                    fileLines,
                    totals[StudioDeliveryComparison.Category.FILES],
                )
            }
        }
    }

    private fun readPortableForCompare(file: File, checkCancelled: () -> Unit): Map<String, PortableEntry> {
        val audits = StudioDeliverySnapshotCodec.inspectPortable(file, null, checkCancelled).audits
        val result = HashMap<String, PortableEntry>()
        var remaining = StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES
        for (audit in audits) {
            checkCancelled()
            if (audit.isDirectory) continue
            if (result.size >= 2_048 || audit.uncompressedSize > remaining) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "compare budget")
            }
            remaining -= audit.uncompressedSize
            val retain = audit.uncompressedSize <= 16L * 1024 * 1024
            val buffer = java.io.ByteArrayOutputStream(if (retain) audit.uncompressedSize.toInt().coerceAtMost(1 shl 20) else 16)
            val digest = StudioDeliveryZip.extract(file, audit, StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES, checkCancelled) { bytes, count ->
                if (retain) buffer.write(bytes, 0, count)
            }
            val name = if (audit.path == "Project.json") "Project.json" else audit.path.removePrefix("Content/")
            if (result.put(name, PortableEntry(digest.bytes, digest.sha256, null, null)) != null) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "duplicate entry")
            }
            if (retain) {
                val bytes = buffer.toByteArray()
                val text = decodeBoundedText(bytes)
                val parsed = if (text != null && (name.endsWith(".json"))) {
                    runCatching { Json.parseToJsonElement(text) }.getOrNull()
                } else {
                    null
                }
                result[name] = PortableEntry(digest.bytes, digest.sha256, text, parsed)
            }
        }
        return result
    }

    private fun compareArchiveHeader(
        old: PortableEntry?,
        new: PortableEntry?,
        chinese: Boolean,
        emit: (String) -> Unit,
    ) {
        if (old?.sha256 == new?.sha256) return
        val a = old?.json as? JsonObject
        val b = new?.json as? JsonObject
        if (a == null || b == null) {
            emit(t(chinese, "∆ 工程包元数据已更改", "∆ Archive metadata changed"))
            return
        }
        val oldTitle = (a["title"] as? JsonPrimitive)?.contentOrNullSafe()
        val newTitle = (b["title"] as? JsonPrimitive)?.contentOrNullSafe()
        if (oldTitle != newTitle) {
            emit(t(chinese, "∆ 工程名称：${oldTitle ?: "–"} → ${newTitle ?: "–"}", "∆ Project title: ${oldTitle ?: "–"} → ${newTitle ?: "–"}"))
        }
        val oldKind = (a["kind"] as? JsonPrimitive)?.contentOrNullSafe()
        val newKind = (b["kind"] as? JsonPrimitive)?.contentOrNullSafe()
        if (oldKind != newKind) {
            emit(t(chinese, "∆ 工程类型：${oldKind ?: "–"} → ${newKind ?: "–"}", "∆ Project kind: ${oldKind ?: "–"} → ${newKind ?: "–"}"))
        }
    }

    private fun compareCadDocuments(
        old: PortableEntry?,
        new: PortableEntry?,
        chinese: Boolean,
        emit: (String) -> Unit,
    ): String? {
        if (old == null && new == null) return null
        val a = old?.json as? JsonObject
        val b = new?.json as? JsonObject
        if (a == null || b == null) {
            emit(t(chinese, "∆ CAD 文档已创建、移除或元数据过大未逐项比较", "∆ CAD document added, removed, or too large for parameter comparison"))
            return null
        }
        // Variables
        val oldVars = rowsById(a["variables"] as? JsonArray, "variableID")
        val newVars = rowsById(b["variables"] as? JsonArray, "variableID")
        for ((id, x) in oldVars) {
            if (newVars[id] == null) {
                val name = x.str("name") ?: id
                emit(t(chinese, "− CAD 变量 $name", "− CAD variable $name"))
            }
        }
        for ((id, y) in newVars) {
            val x = oldVars[id]
            val name = y.str("name") ?: id
            val yExpr = y.str("expression") ?: ""
            val yVal = y.num("value")
            if (x == null) {
                emit(t(chinese, "+ CAD 变量 $name = ${formatScalar(yExpr, yVal)}", "+ CAD variable $name = ${formatScalar(yExpr, yVal)}"))
            } else if (x.str("name") != y.str("name") || x.str("expression") != y.str("expression") || x.num("value") != y.num("value")) {
                val left = formatScalar(x.str("expression") ?: "", x.num("value"))
                emit(t(chinese, "∆ CAD 变量 $name：$left → ${formatScalar(yExpr, yVal)}", "∆ CAD variable $name: $left → ${formatScalar(yExpr, yVal)}"))
            }
        }
        // Features
        val oldFeatures = rowsById(a["features"] as? JsonArray, "featureID")
        val newFeatures = rowsById(b["features"] as? JsonArray, "featureID")
        val oldOrder = orderedIds(a["features"] as? JsonArray, "orderIndex", "featureID")
        val newOrder = orderedIds(b["features"] as? JsonArray, "orderIndex", "featureID")
        if (oldOrder != newOrder && oldOrder.toSet() == newOrder.toSet()) {
            emit(t(chinese, "∆ CAD 特征历史顺序已调整", "∆ CAD feature history order changed"))
        }
        for ((id, x) in oldFeatures) {
            if (newFeatures[id] == null) emit("− ${t(chinese, "特征", "Feature")} ${x.str("name") ?: id}")
        }
        var opaque = false
        for ((id, y) in newFeatures) {
            val name = y.str("name") ?: id
            val x = oldFeatures[id]
            if (x == null) {
                val params = featureScalars(y["kind"])
                if (params == null) opaque = true
                val summary = params?.entries?.filter { it.key != "kind" }?.take(6)?.joinToString(", ") { "${it.key}=${it.value}" }
                emit("+ ${t(chinese, "特征", "Feature")} $name${if (summary.isNullOrEmpty()) "" else " ($summary)"}")
                continue
            }
            if (x.str("name") != y.str("name")) {
                emit(t(chinese, "∆ 特征重命名：${x.str("name")} → $name", "∆ Feature renamed: ${x.str("name")} → $name"))
            }
            if (x.bool("suppressed") != y.bool("suppressed")) {
                val l = if (x.bool("suppressed") == true) t(chinese, "已抑制", "suppressed") else t(chinese, "已启用", "active")
                val r = if (y.bool("suppressed") == true) t(chinese, "已抑制", "suppressed") else t(chinese, "已启用", "active")
                emit(t(chinese, "∆ 特征 $name：$l → $r", "∆ Feature $name: $l → $r"))
            }
            val leftKind = x["kind"]
            val rightKind = y["kind"]
            if (leftKind != rightKind) {
                val left = featureScalars(leftKind)
                val right = featureScalars(rightKind)
                if (left != null && right != null) {
                    val kindName = right["kind"] ?: left["kind"] ?: ""
                    for (key in (left.keys + right.keys).sorted()) {
                        if (key != "kind" && left[key] != right[key]) {
                            val suffix = if (kindName.isEmpty()) "" else " ($kindName)"
                            emit("∆ ${t(chinese, "特征", "Feature")} $name$suffix · $key：${left[key] ?: "–"} → ${right[key] ?: "–"}")
                        }
                    }
                } else {
                    opaque = true
                    emit("∆ ${t(chinese, "特征", "Feature")} $name")
                }
            }
        }
        // Bodies
        val oldBodies = rowsById(a["bodies"] as? JsonArray, "bodyID")
        val newBodies = rowsById(b["bodies"] as? JsonArray, "bodyID")
        for ((id, y) in newBodies) {
            val name = y.str("name") ?: id
            val x = oldBodies[id]
            if (x == null) {
                emit(t(chinese, "+ 实体 $name", "+ Body $name"))
            } else {
                if (x.str("name") != y.str("name") || x.bool("isHidden") != y.bool("isHidden")) {
                    emit(t(chinese, "∆ 实体 $name 名称或可见性已更改", "∆ Body $name name or visibility changed"))
                }
                if (x.str("meshSHA256") != y.str("meshSHA256") || x.str("brepSHA256") != y.str("brepSHA256")) {
                    emit(t(chinese, "∆ 实体 $name 几何已更改", "∆ Body $name geometry changed"))
                }
            }
        }
        for ((id, x) in oldBodies) {
            if (newBodies[id] == null) emit(t(chinese, "− 实体 ${x.str("name") ?: id}", "− Body ${x.str("name") ?: id}"))
        }
        if (a["planes"] != b["planes"] || a["axes"] != b["axes"] || a["datumPoints"] != b["datumPoints"]) {
            emit(t(chinese, "∆ 基准面/轴/点已更改", "∆ Datum planes/axes/points changed"))
        }
        if (a["images"] != b["images"]) {
            emit(t(chinese, "∆ CAD 参考图片已更改", "∆ CAD reference images changed"))
        }
        return if (listOf("assembly", "drawings", "scripts", "materials", "animation", "building").any { a[it] != b[it] }) {
            "cad-extensions"
        } else {
            null
        }
    }

    private fun featureScalars(element: JsonElement?): Map<String, String>? {
        val root = element as? JsonObject ?: return null
        if (root.size != 1) return null
        val kind = root.keys.first()
        if (kind in setOf("hybrid", "polygonCage", "voxelRemesh", "surface")) return null
        val payload = root[kind] as? JsonObject ?: return null
        val result = linkedMapOf("kind" to kind)
        collectCadScalars(payload, "", 0, result)
        return result
    }

    private fun collectCadScalars(value: JsonElement, path: String, depth: Int, into: MutableMap<String, String>) {
        if (depth > 4 || into.size >= 40) return
        val leaf = path.substringAfterLast('.')
        if (leaf.endsWith("ID") || leaf.endsWith("Id") || leaf == "id" || leaf == "uuid") return
        when (value) {
            is JsonPrimitive -> {
                if (value.isString) {
                    if (leaf in setOf("formula", "mode", "kind", "hand", "ends", "representation", "op", "end")) {
                        into[path] = value.content.take(60)
                    }
                } else if (value.booleanOrNull != null) {
                    if (leaf in setOf("symmetric", "flipped", "keepOriginal", "locked", "reverse", "reversed")) {
                        into[path] = value.booleanOrNull.toString()
                    }
                } else {
                    value.doubleOrNull?.let { into[path] = trimNumber(it) }
                }
            }
            is JsonArray -> {
                if (leaf in setOf("points", "translation", "originMM", "axis", "delta", "minUVMM", "maxUVMM") &&
                    value.size <= 8 && value.all { it is JsonPrimitive && !it.isString && it.doubleOrNull != null }
                ) {
                    into[path] = "[" + value.joinToString(", ") { trimNumber((it as JsonPrimitive).doubleOrNull ?: 0.0) } + "]"
                }
            }
            is JsonObject -> {
                for ((k, v) in value.entries.sortedBy { it.key }) {
                    collectCadScalars(v, if (path.isEmpty()) k else "$path.$k", depth + 1, into)
                }
            }
            JsonNull -> Unit
        }
    }

    private fun comparePrintJson(
        a: JsonElement?,
        b: JsonElement?,
        name: String,
        chinese: Boolean,
        emit: (String) -> Unit,
    ) {
        val left = a as? JsonObject
        val right = b as? JsonObject
        if (left == null || right == null) {
            emit("∆ ${name.take(90)}")
            return
        }
        val label = t(chinese, "打印", "Print")
        for (key in listOf("layerHeight", "preset", "cadAttached")) {
            if (left[key] != right[key]) {
                emit("∆ $label · $key: ${scalarText(left[key])} → ${scalarText(right[key])}")
            }
        }
        val oldSettings = left["processSettings"] as? JsonObject ?: JsonObject(emptyMap())
        val newSettings = right["processSettings"] as? JsonObject ?: JsonObject(emptyMap())
        for (key in (oldSettings.keys + newSettings.keys).sorted()) {
            if (oldSettings[key] != newSettings[key]) {
                emit("∆ $label · $key: ${scalarText(oldSettings[key])} → ${scalarText(newSettings[key])}")
            }
        }
        if (left["machine"] != right["machine"]) {
            emit(t(chinese, "∆ 打印机或热床配置已更改", "∆ Printer or bed configuration changed"))
        }
        val oldPlates = rowsById(left["plates"] as? JsonArray, "id")
        val newPlates = rowsById(right["plates"] as? JsonArray, "id")
        for ((id, plate) in newPlates) {
            if (oldPlates[id] == null) emit(t(chinese, "+ 打印盘 ${plate.str("name") ?: id}", "+ Print plate ${plate.str("name") ?: id}"))
        }
        for ((id, plate) in oldPlates) {
            if (newPlates[id] == null) emit(t(chinese, "− 打印盘 ${plate.str("name") ?: id}", "− Print plate ${plate.str("name") ?: id}"))
        }
        for ((id, plate) in newPlates) {
            val prior = oldPlates[id] ?: continue
            val plateName = plate.str("name") ?: prior.str("name") ?: id
            if (prior.str("name") != plate.str("name")) {
                emit(t(chinese, "∆ 打印盘重命名：${prior.str("name") ?: id} → $plateName", "∆ Plate renamed: ${prior.str("name") ?: id} → $plateName"))
            }
            if (prior["settings"] != plate["settings"]) {
                emit(t(chinese, "∆ 打印盘 $plateName 工艺参数已更改", "∆ Plate $plateName process settings changed"))
            }
        }
        val oldObjects = rowsById(left["objects"] as? JsonArray, "id")
        val newObjects = rowsById(right["objects"] as? JsonArray, "id")
        for ((id, obj) in newObjects) {
            val objName = obj.str("name") ?: id
            val prior = oldObjects[id]
            if (prior == null) {
                emit(t(chinese, "+ 打印对象 $objName", "+ Print object $objName"))
            } else {
                for (key in listOf("name", "toolID", "plateID", "meshAsset")) {
                    if (prior[key] != obj[key]) {
                        emit("∆ ${t(chinese, "打印对象", "Object")} $objName · $key: ${scalarText(prior[key])} → ${scalarText(obj[key])}")
                    }
                }
                if (prior["cadPlacement"] != obj["cadPlacement"]) {
                    emit(t(chinese, "∆ 打印对象 $objName 位置/朝向/缩放已更改", "∆ Print object $objName placement/orientation/scale changed"))
                }
            }
        }
        for ((id, obj) in oldObjects) {
            if (newObjects[id] == null) emit(t(chinese, "− 打印对象 ${obj.str("name") ?: id}", "− Print object ${obj.str("name") ?: id}"))
        }
    }

    private fun compareCamJson(
        a: JsonElement?,
        b: JsonElement?,
        name: String,
        chinese: Boolean,
        emit: (String) -> Unit,
    ) {
        val left = a as? JsonObject
        val right = b as? JsonObject
        if (left == null || right == null) {
            emit("∆ ${name.take(90)}")
            return
        }
        if (left.str("name") != right.str("name")) {
            emit(t(chinese, "∆ 加工任务名称：${left.str("name") ?: "–"} → ${right.str("name") ?: "–"}", "∆ Machining study: ${left.str("name") ?: "–"} → ${right.str("name") ?: "–"}"))
        }
        for (key in listOf("stock", "turning", "milling", "machineSetup", "turningSetup", "acMotion", "parameters")) {
            val lObj = left[key] as? JsonObject
            val rObj = right[key] as? JsonObject
            if (lObj == null && rObj == null) continue
            val lScalars = HashMap<String, String>()
            val rScalars = HashMap<String, String>()
            lObj?.let { collectAllScalars(it, "", 0, lScalars) }
            rObj?.let { collectAllScalars(it, "", 0, rScalars) }
            var emitted = false
            for (field in (lScalars.keys + rScalars.keys).sorted()) {
                if (lScalars[field] != rScalars[field]) {
                    val title = if (key == "stock") t(chinese, "毛坯", "Stock") else key
                    emit("∆ $title · $field: ${lScalars[field] ?: "–"} → ${rScalars[field] ?: "–"}")
                    emitted = true
                }
            }
            if (!emitted && lObj != rObj) {
                emit(t(chinese, "∆ 加工设置 $key 已更改", "∆ Machining setup $key changed"))
            }
        }
        val oldCam = left["cam"] as? JsonObject ?: JsonObject(emptyMap())
        val newCam = right["cam"] as? JsonObject ?: JsonObject(emptyMap())
        val oldTools = rowsById(oldCam["tools"] as? JsonArray, "id")
        val newTools = rowsById(newCam["tools"] as? JsonArray, "id")
        for ((id, tool) in newTools) if (oldTools[id] == null) emit(t(chinese, "+ 刀具 ${tool.str("name") ?: id}", "+ Tool ${tool.str("name") ?: id}"))
        for ((id, tool) in oldTools) if (newTools[id] == null) emit(t(chinese, "− 刀具 ${tool.str("name") ?: id}", "− Tool ${tool.str("name") ?: id}"))
        for ((id, tool) in newTools) {
            val prior = oldTools[id] ?: continue
            val toolName = tool.str("name") ?: prior.str("name") ?: id
            for (key in listOf("name", "kind", "diameterMM", "cuttingLengthMM", "tipAngleDegrees", "flutes")) {
                if (prior[key] != tool[key]) {
                    emit("∆ ${t(chinese, "刀具", "Tool")} $toolName · $key: ${scalarText(prior[key])} → ${scalarText(tool[key])}")
                }
            }
        }
        val oldOpsList = oldCam["operations"] as? JsonArray
        val newOpsList = newCam["operations"] as? JsonArray
        val oldOps = rowsById(oldOpsList, "id")
        val newOps = rowsById(newOpsList, "id")
        val oldOrder = oldOpsList?.mapNotNull { (it as? JsonObject)?.str("id") }
        val newOrder = newOpsList?.mapNotNull { (it as? JsonObject)?.str("id") }
        if (oldOrder != newOrder && oldOps.keys == newOps.keys && oldOps.isNotEmpty()) {
            emit(t(chinese, "∆ 加工工序顺序已调整", "∆ Machining operation order changed"))
        }
        for ((id, op) in newOps) {
            if (oldOps[id] == null) {
                val opName = op.str("name") ?: id
                val strategy = op.str("strategy") ?: ""
                emit(t(chinese, "+ 工序 $opName${if (strategy.isEmpty()) "" else " ($strategy)"}", "+ Operation $opName${if (strategy.isEmpty()) "" else " ($strategy)"}"))
            }
        }
        for ((id, op) in oldOps) if (newOps[id] == null) emit(t(chinese, "− 工序 ${op.str("name") ?: id}", "− Operation ${op.str("name") ?: id}"))
        val processFields = listOf(
            "name", "enabled", "strategy", "toolID", "depthMM", "stepDownMM", "stepOverMM",
            "wallStockMM", "floorStockMM", "breakThroughMM", "clearanceMM", "feedMMPerMinute",
            "plungeFeedMMPerMinute", "rapidMMPerMinute", "dwellSeconds", "cycle", "peckDepthMM",
            "climb", "springPasses", "frame", "minUVMM", "maxUVMM", "centerUVMM", "radiusMM",
        )
        for ((id, op) in newOps) {
            val prior = oldOps[id] ?: continue
            val opName = op.str("name") ?: prior.str("name") ?: id
            for (key in processFields) {
                if (prior[key] != op[key]) {
                    emit("∆ ${t(chinese, "工序", "Operation")} $opName · $key: ${scalarText(prior[key])} → ${scalarText(op[key])}")
                }
            }
            for (key in listOf("contourUVMM", "holesUVMM", "cutting", "parameters")) {
                if (prior[key] != op[key]) {
                    emit(t(chinese, "∆ 工序 $opName · $key 已更改", "∆ Operation $opName · $key changed"))
                }
            }
        }
    }

    // ------------------------------------------------------------------
    // EDAExchange (.floeeda) comparison
    // ------------------------------------------------------------------

    private fun compareEdaSnapshots(
        aFile: File,
        bFile: File,
        chinese: Boolean,
        sections: MutableList<StudioDeliveryComparison.Section>,
        notes: MutableList<String>,
    ) {
        val aRoot = runCatching { Json.parseToJsonElement(aFile.readText(Charsets.UTF_8)) as? JsonObject }.getOrNull()
        val bRoot = runCatching { Json.parseToJsonElement(bFile.readText(Charsets.UTF_8)) as? JsonObject }.getOrNull()
        val oldProject = aRoot?.get("project") as? JsonObject
        val newProject = bRoot?.get("project") as? JsonObject
        if (oldProject == null || newProject == null) {
            notes += t(chinese, "电路工程格式不受支持或校验失败，无法逐项比较。", "The electronics project format is unsupported or failed validation.")
            sections += emptySnapshotSections()
            return
        }
        val categorized = linkedMapOf(
            StudioDeliveryComparison.Category.PARAMETERS to ArrayList<String>(),
            StudioDeliveryComparison.Category.ASSETS to ArrayList<String>(),
            StudioDeliveryComparison.Category.OPERATIONS to ArrayList<String>(),
        )
        val totals = EnumMapCounter()
        fun emit(category: StudioDeliveryComparison.Category, line: String) {
            totals.increment(category)
            val bucket = categorized.getOrPut(category) { ArrayList() }
            if (bucket.size < StudioDeliveryLimits.COMPARE_SECTION_LINE_LIMIT * 3) bucket += line
        }
        fun param(line: String) = emit(StudioDeliveryComparison.Category.PARAMETERS, line)

        if (oldProject.str("title") != newProject.str("title")) {
            param(t(chinese, "∆ 工程名称：${oldProject.str("title")} → ${newProject.str("title")}", "∆ Project title: ${oldProject.str("title")} → ${newProject.str("title")}"))
        }
        val oldFootprints = rowsById(oldProject["footprints"] as? JsonArray, "id")
        val newFootprints = rowsById(newProject["footprints"] as? JsonArray, "id")
        fun describePart(part: JsonObject, footprints: Map<String, JsonObject>): String {
            val fp = part.str("footprintID")?.let { footprints[it]?.str("name") } ?: "–"
            var text = "${part.str("value") ?: "–"} · $fp"
            val fields = part["fields"] as? JsonObject
            if (fields != null && fields.isNotEmpty()) {
                text += " · " + fields.entries.sortedBy { it.key }.joinToString(", ") { "${it.key}=${scalarText(it.value).take(40)}" }.take(80)
            }
            return text.take(140)
        }
        val oldParts = uniqueRowsBy(oldProject["components"] as? JsonArray, "reference")
        val newParts = uniqueRowsBy(newProject["components"] as? JsonArray, "reference")
        for (ref in (oldParts.keys + newParts.keys).sorted()) {
            val a = oldParts[ref]
            val b = newParts[ref]
            when {
                a == null && b != null -> param("+ $ref  ${describePart(b, newFootprints)}")
                a != null && b == null -> param("− $ref  ${describePart(a, oldFootprints)}")
                a != null && b != null && a != b -> param("∆ $ref  ${describePart(a, oldFootprints)} → ${describePart(b, newFootprints)}")
            }
        }

        val oldBoards = uniqueRowsBy(oldProject["boards"] as? JsonArray, "name")
        val newBoards = uniqueRowsBy(newProject["boards"] as? JsonArray, "name")
        for (name in (oldBoards.keys + newBoards.keys).sorted()) {
            val a = oldBoards[name]
            val b = newBoards[name]
            when {
                a == null && b != null -> param("+ ${t(chinese, "电路板", "Board")} $name")
                a != null && b == null -> param("− ${t(chinese, "电路板", "Board")} $name")
                a != null && b != null -> compareEdaBoard(a, b, chinese, ::param)
            }
        }

        val oldSheets = uniqueRowsBy(oldProject["sheets"] as? JsonArray, "name")
        val newSheets = uniqueRowsBy(newProject["sheets"] as? JsonArray, "name")
        for (name in (oldSheets.keys + newSheets.keys).sorted()) {
            val a = oldSheets[name]
            val b = newSheets[name]
            when {
                a == null && b != null -> param("+ ${t(chinese, "原理图", "Sheet")} $name")
                a != null && b == null -> param("− ${t(chinese, "原理图", "Sheet")} $name")
                a != null && b != null -> {
                    val aw = (a["wires"] as? JsonArray)?.size ?: 0
                    val bw = (b["wires"] as? JsonArray)?.size ?: 0
                    if (aw != bw) param(t(chinese, "∆ 原理图 $name 导线：$aw → $bw", "∆ Sheet $name wires: $aw → $bw"))
                    val al = labelSet(a["labels"] as? JsonArray)
                    val bl = labelSet(b["labels"] as? JsonArray)
                    for (label in (bl - al).sorted()) param(t(chinese, "+ 网络标签 $label（$name）", "+ Net label $label ($name)"))
                    for (label in (al - bl).sorted()) param(t(chinese, "− 网络标签 $label（$name）", "− Net label $label ($name)"))
                    if (a["children"] != b["children"]) param(t(chinese, "∆ 原理图 $name 子图引用已更改", "∆ Sheet $name child-sheet links changed"))
                }
            }
        }
        if (oldProject["variants"] != newProject["variants"]) {
            param(t(chinese, "∆ 装配变体：${scalarText(oldProject["variants"])} → ${scalarText(newProject["variants"])}", "∆ Variants: ${scalarText(oldProject["variants"])} → ${scalarText(newProject["variants"])}"))
        }
        if (oldProject["simulations"] != newProject["simulations"]) {
            param(t(chinese, "∆ 仿真设置已更改", "∆ Simulation setups changed"))
        }

        val oldDefs = uniqueRowsBy(oldProject["footprints"] as? JsonArray, "name")
        val newDefs = uniqueRowsBy(newProject["footprints"] as? JsonArray, "name")
        for (name in (oldDefs.keys + newDefs.keys).sorted()) {
            val a = oldDefs[name]
            val b = newDefs[name]
            when {
                a == null && b != null -> param(t(chinese, "+ 封装定义 $name", "+ Footprint definition $name"))
                a != null && b == null -> param(t(chinese, "− 封装定义 $name", "− Footprint definition $name"))
                a != null && b != null && a != b -> {
                    if (a["pads"] != b["pads"]) {
                        param(t(chinese, "∆ 封装 $name 焊盘定义已更改", "∆ Footprint $name pad definitions changed"))
                    }
                    if (a["modelReferences"] != b["modelReferences"]) {
                        val oldModels = (a["modelReferences"] as? JsonArray)?.size ?: 0
                        val newModels = (b["modelReferences"] as? JsonArray)?.size ?: 0
                        param(t(
                            chinese,
                            "∆ 封装 $name 三维模型引用已更改（$oldModels → $newModels）",
                            "∆ Footprint $name 3D model references changed ($oldModels → $newModels)",
                        ))
                    }
                    if (a["graphics"] != b["graphics"] || a["fields"] != b["fields"]) {
                        param(t(chinese, "∆ 封装 $name 图形或属性已更改", "∆ Footprint $name graphics or fields changed"))
                    }
                }
            }
        }

        val oldAssets = uniqueRowsBy(aRoot["assets"] as? JsonArray, "sha256")
        val newAssets = uniqueRowsBy(bRoot["assets"] as? JsonArray, "sha256")
        for (key in (oldAssets.keys + newAssets.keys).sorted()) {
            val a = oldAssets[key]
            val b = newAssets[key]
            val file = (b ?: a)?.str("fileName") ?: key.take(12)
            val size = formatBytes(
                (b?.get("byteCount") as? JsonPrimitive)?.doubleOrNull?.toLong()
                    ?: (a?.get("byteCount") as? JsonPrimitive)?.doubleOrNull?.toLong() ?: 0L,
            )
            when {
                a == null -> emit(StudioDeliveryComparison.Category.ASSETS, t(chinese, "+ 3D 模型 $file（$size）", "+ 3D model $file ($size)"))
                b == null -> emit(StudioDeliveryComparison.Category.ASSETS, t(chinese, "− 3D 模型 $file", "− 3D model $file"))
                a != b -> emit(StudioDeliveryComparison.Category.ASSETS, t(chinese, "∆ 3D 模型 $file 内容或许可信息已更改", "∆ 3D model $file content or license changed"))
            }
        }
        for (category in listOf(
            StudioDeliveryComparison.Category.PARAMETERS,
            StudioDeliveryComparison.Category.ASSETS,
            StudioDeliveryComparison.Category.OPERATIONS,
        )) {
            sections += StudioDeliveryComparison.Section(category, categorized[category].orEmpty(), totals[category])
        }
    }

    private fun compareEdaBoard(a: JsonObject, b: JsonObject, chinese: Boolean, emit: (String) -> Unit) {
        val name = a.str("name") ?: ""
        if (a["outline"] != b["outline"] || a["cutouts"] != b["cutouts"]) {
            emit(t(chinese, "∆ $name 板框或开槽已更改", "∆ $name outline or cutouts changed"))
        }
        if (a["layers"] != b["layers"]) emit(t(chinese, "∆ $name 层叠结构已更改", "∆ $name layer stackup changed"))
        if (a["boardEdgeClearance"] != b["boardEdgeClearance"] || a["edgePlated"] != b["edgePlated"] || a["drcConstraints"] != b["drcConstraints"]) {
            emit(t(chinese, "∆ $name 板边间距或 DRC 约束已更改", "∆ $name edge clearance or DRC constraints changed"))
        }
        val oldFp = uniqueRowsBy(a["footprints"] as? JsonArray, "reference")
        val newFp = uniqueRowsBy(b["footprints"] as? JsonArray, "reference")
        for (ref in (oldFp.keys + newFp.keys).sorted()) {
            val x = oldFp[ref]
            val y = newFp[ref]
            when {
                x == null -> emit("+ $ref @ $name")
                y == null -> emit("− $ref @ $name")
                x != y -> {
                    fun placement(fp: JsonObject): String {
                        val pos = fp["position"] as? JsonObject
                        return "(${trimNumber(pos?.num("x") ?: 0.0)}, ${trimNumber(pos?.num("y") ?: 0.0)}) ${trimNumber(fp.num("angle") ?: 0.0)}° ${fp.str("side") ?: "–"}"
                    }
                    if (x["position"] != y["position"] || x["angle"] != y["angle"] || x["side"] != y["side"]) {
                        emit(t(chinese, "∆ $ref 位置/朝向：${placement(x)} → ${placement(y)}", "∆ $ref placement: ${placement(x)} → ${placement(y)}"))
                    } else {
                        emit("∆ $ref @ $name")
                    }
                }
            }
        }
        val oldTracks = (a["tracks"] as? JsonArray).orEmptyObjects()
        val newTracks = (b["tracks"] as? JsonArray).orEmptyObjects()
        if (oldTracks != newTracks) {
            emit(t(chinese, "∆ $name 走线：${oldTracks.size} → ${newTracks.size} 段", "∆ $name tracks: ${oldTracks.size} → ${newTracks.size} segments"))
        }
        val oldVias = (a["vias"] as? JsonArray).orEmptyObjects()
        val newVias = (b["vias"] as? JsonArray).orEmptyObjects()
        if (oldVias != newVias) {
            emit(t(chinese, "∆ $name 过孔：${oldVias.size} → ${newVias.size} 个", "∆ $name vias: ${oldVias.size} → ${newVias.size}"))
        }
        val oldZones = (a["zones"] as? JsonArray).orEmptyObjects()
        val newZones = (b["zones"] as? JsonArray).orEmptyObjects()
        if (oldZones != newZones) {
            emit(t(chinese, "∆ $name 铺铜区：${oldZones.size} → ${newZones.size} 个", "∆ $name copper zones: ${oldZones.size} → ${newZones.size}"))
        }
        if (a["keepouts"] != b["keepouts"]) {
            val l = (a["keepouts"] as? JsonArray)?.size ?: 0
            val r = (b["keepouts"] as? JsonArray)?.size ?: 0
            emit(t(chinese, "∆ $name 禁布区：$l → $r", "∆ $name keepouts: $l → $r"))
        }
        if (a["holes"] != b["holes"]) {
            val l = (a["holes"] as? JsonArray)?.size ?: 0
            val r = (b["holes"] as? JsonArray)?.size ?: 0
            emit(t(chinese, "∆ $name 安装孔/槽孔：$l → $r", "∆ $name holes/slots: $l → $r"))
        }
        if (a["graphics"] != b["graphics"]) {
            emit(t(chinese, "∆ $name 丝印/装配图形已更改", "∆ $name silkscreen/fabrication graphics changed"))
        }
        val oldNc = uniqueRowsBy(a["netClasses"] as? JsonArray, "name")
        val newNc = uniqueRowsBy(b["netClasses"] as? JsonArray, "name")
        for (nc in (oldNc.keys + newNc.keys).sorted()) {
            val x = oldNc[nc]
            val y = newNc[nc]
            if (x != y) {
                if (x != null && y != null) {
                    emit(t(
                        chinese,
                        "∆ 网络类 $nc：间距 ${trimNumber(x.num("clearance") ?: 0.0)}→${trimNumber(y.num("clearance") ?: 0.0)} mm，线宽 ${trimNumber(x.num("trackWidth") ?: 0.0)}→${trimNumber(y.num("trackWidth") ?: 0.0)} mm",
                        "∆ Net class $nc: clearance ${trimNumber(x.num("clearance") ?: 0.0)}→${trimNumber(y.num("clearance") ?: 0.0)} mm, width ${trimNumber(x.num("trackWidth") ?: 0.0)}→${trimNumber(y.num("trackWidth") ?: 0.0)} mm",
                    ))
                } else {
                    emit(t(chinese, "∆ 电路板 $name · $nc", "∆ Board $name · $nc"))
                }
            }
        }
    }

    // ------------------------------------------------------------------
    // Shared helpers
    // ------------------------------------------------------------------

    private class EnumMapCounter {
        private val counts = EnumMap<StudioDeliveryComparison.Category, Int>(StudioDeliveryComparison.Category::class.java)
        fun increment(category: StudioDeliveryComparison.Category) {
            counts[category] = (counts[category] ?: 0) + 1
        }
        operator fun get(category: StudioDeliveryComparison.Category): Int = counts[category] ?: 0
    }

    private fun appendTextDiff(name: String, old: String, new: String, chinese: Boolean, emit: (String) -> Unit) {
        val a = old.split('\n')
        val b = new.split('\n')
        var prefix = 0
        while (prefix < a.size && prefix < b.size && a[prefix] == b[prefix]) prefix++
        var suffix = 0
        while (suffix < a.size - prefix && suffix < b.size - prefix &&
            a[a.size - 1 - suffix] == b[b.size - 1 - suffix]
        ) suffix++
        val removed = a.size - suffix - prefix
        val added = b.size - suffix - prefix
        val label = name.take(70)
        for (index in prefix until (prefix + minOf(removed, 20))) {
            emit("− $label:${index + 1}  ${a[index].take(110)}")
        }
        for (index in prefix until (prefix + minOf(added, 20))) {
            emit("+ $label:${index + 1}  ${b[index].take(110)}")
        }
        if (removed > 1 || added > 1) {
            emit(t(chinese, "∆ $label：+$added / −$removed 行", "∆ $label: +$added / −$removed lines"))
        }
    }

    private fun decodeBoundedText(bytes: ByteArray): String? {
        if (bytes.size > StudioDeliveryLimits.COMPARE_TEXT_LIMIT || bytes.any { it == 0.toByte() }) return null
        val text = try {
            Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes))
                .toString()
        } catch (_: Exception) {
            return null
        }
        if (text.any { it.code < 32 && it != '\t' && it != '\n' && it != '\u000C' && it != '\r' }) return null
        return text
    }

    private fun rowsById(array: JsonArray?, idKey: String): LinkedHashMap<String, JsonObject> {
        val result = LinkedHashMap<String, JsonObject>()
        array?.forEachIndexed { index, el ->
            val obj = el as? JsonObject ?: return@forEachIndexed
            val key = obj.str(idKey) ?: obj.str("name") ?: "#$index"
            result.putIfAbsent(key, obj)
        }
        return result
    }

    private fun uniqueRowsBy(array: JsonArray?, key: String): Map<String, JsonObject> {
        val grouped = (array.orEmptyObjects()).groupBy { it.str(key) ?: "" }
        return grouped.filterKeys { it.isNotEmpty() }.mapValues { (_, list) -> list.first() }
    }

    private fun orderedIds(array: JsonArray?, orderKey: String, idKey: String): List<String> =
        array.orEmptyObjects().sortedBy { it.num(orderKey) ?: 0.0 }.mapNotNull { it.str(idKey) }

    private fun labelSet(array: JsonArray?): Set<String> =
        array.orEmptyObjects().mapNotNull { it.str("name") }.toSet()

    private fun JsonArray?.orEmptyObjects(): List<JsonObject> =
        this?.mapNotNull { it as? JsonObject }.orEmpty()

    private fun JsonObject.str(key: String): String? =
        (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content

    private fun JsonObject.num(key: String): Double? =
        (this[key] as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull

    private fun JsonObject.bool(key: String): Boolean? =
        (this[key] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull

    private fun JsonPrimitive.contentOrNullSafe(): String? = if (isString) content else null

    private fun collectAllScalars(value: JsonElement, path: String, depth: Int, into: MutableMap<String, String>) {
        if (depth > 6 || into.size >= 200) return
        when (value) {
            is JsonObject -> value.entries.sortedBy { it.key }.forEach { (k, v) ->
                collectAllScalars(v, if (path.isEmpty()) k else "$path.$k", depth + 1, into)
            }
            else -> into[path] = scalarText(value)
        }
    }

    private fun scalarText(value: JsonElement?): String = when (value) {
        null, JsonNull -> "–"
        is JsonPrimitive -> when {
            value.isString -> value.content.take(60)
            value.booleanOrNull != null -> value.booleanOrNull.toString()
            value.doubleOrNull != null -> trimNumber(value.doubleOrNull!!)
            else -> value.content.take(60)
        }
        is JsonArray -> if (value.size <= 8 && value.all { it is JsonPrimitive && !it.isString && it.doubleOrNull != null }) {
            "[" + value.joinToString(", ") { trimNumber((it as JsonPrimitive).doubleOrNull!!) } + "]"
        } else {
            value.toString().take(60)
        }
        is JsonObject -> value.toString().take(60)
    }

    private fun formatScalar(expression: String, value: Double?): String {
        val number = value?.let { trimNumber(it) } ?: "–"
        val trimmed = expression.trim()
        return if (trimmed.isEmpty() || trimmed == number) number else "$number (${trimmed.take(40)})"
    }

    private fun trimNumber(value: Double): String {
        if (!value.isFinite()) return value.toString()
        if (value == kotlin.math.floor(value) && kotlin.math.abs(value) < 1e15) return value.toLong().toString()
        return String.format(Locale.ROOT, "%.6f", value).trimEnd('0').trimEnd('.')
    }

    private fun formatBytes(bytes: Long): String = when {
        bytes < 1024 -> "$bytes B"
        bytes < 1024 * 1024 -> String.format(Locale.ROOT, "%.1f KB", bytes / 1024.0)
        bytes < 1024L * 1024 * 1024 -> String.format(Locale.ROOT, "%.1f MB", bytes / (1024.0 * 1024))
        else -> String.format(Locale.ROOT, "%.2f GB", bytes / (1024.0 * 1024 * 1024))
    }

    private fun t(chinese: Boolean, zh: String, en: String): String = if (chinese) zh else en
}
