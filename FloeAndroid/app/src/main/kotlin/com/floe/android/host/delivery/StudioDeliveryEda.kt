// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.net.URI
import java.security.MessageDigest
import java.util.Base64
import java.util.Locale
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

internal enum class StudioDeliveryEdaModelState { EMBEDDED, MISSING, UNPINNED, AMBIGUOUS }

internal data class StudioDeliveryEdaModel(
    val fileName: String,
    val format: String,
    val state: StudioDeliveryEdaModelState,
    val byteCount: Long?,
    val usedBy: List<String>,
)

internal data class StudioDeliveryEdaModelReport(
    val referencedCount: Int,
    val embeddedCount: Int,
    val missingCount: Int,
    val unpinnedCount: Int,
    val embeddedBytes: Long,
    val models: List<StudioDeliveryEdaModel>,
) {
    val hasBlockingAmbiguity: Boolean get() = models.any { it.state == StudioDeliveryEdaModelState.AMBIGUOUS }

    companion object {
        val EMPTY = StudioDeliveryEdaModelReport(0, 0, 0, 0, 0L, emptyList())
    }
}

internal data class EdaModelReference(
    val modelID: String?,
    val sourceID: String?,
    val sourcePath: String,
    val fileName: String,
    val format: String,
    val repository: String?,
    val revision: String?,
    val gitBlobSHA1: String?,
    val sha256: String?,
    val byteCount: Long?,
) {
    val renderKey: String
        get() = if (gitBlobSHA1 != null && modelID != null) "$modelID:$gitBlobSHA1"
        else "${sourceID.orEmpty()}:$sourcePath:$format"
}

internal data class EdaEmbeddedAsset(
    val sha256: String,
    val gitBlobSHA1: String?,
    val byteCount: Long,
    val fileName: String,
    val format: String,
    val sourcePath: String,
    val repository: String?,
    val revision: String?,
    val licenseID: String,
    val licenseAttribution: String,
    val data: ByteArray,
) {
    /** Mirrors `EDAProjectAsset.matches(_:)`: at least one hash must be pinned. */
    fun matches(reference: EdaModelReference): Boolean {
        if (reference.fileName != fileName || reference.format.lowercase(Locale.ROOT) != format) return false
        if (reference.gitBlobSHA1 == null && reference.sha256 == null) return false
        if (reference.gitBlobSHA1 != null && reference.gitBlobSHA1 != gitBlobSHA1) return false
        if (reference.sha256 != null && reference.sha256 != sha256) return false
        if (reference.byteCount != null && reference.byteCount != byteCount) return false
        if (reference.revision != null && reference.revision != revision) return false
        if (reference.repository != null && repository != null) {
            val lhs = StudioDeliveryEda.normalizeRepository(reference.repository) ?: return false
            val rhs = StudioDeliveryEda.normalizeRepository(repository) ?: return false
            if (lhs != rhs) return false
        }
        return true
    }
}

/** `StudioPCBDelivery.Manifest` (`PCBProduction.json` / `Draft-Manifest.json`). */
internal data class StudioDeliveryPcbManifest(
    val projectId: String,
    val revision: Long,
    val sourceSha256: String,
    val draft: Boolean,
    val boardId: String?,
    val variant: String,
)

internal data class EdaDecodedProject(
    val summary: EdaProjectSummary,
    val projectObject: JsonObject,
    /** Exact bytes of the top-level `"project"` value from the `.floeeda` envelope. */
    val rawProjectBytes: ByteArray,
    val assets: List<EdaEmbeddedAsset>,
)

/**
 * iPadOS v1.9.9 `EDAExchange` v1 envelope, `EDAValidation`, `EDAPortableAssets`
 * and `EDALibraryProject` reference validator.
 *
 * Fail-closed rules mirror `EDAExchange.decodeEnvelope`:
 *  - Exact envelope/project fields and bounds (192 MiB with assets, 64 MiB without).
 *  - Embedded 3D assets must match their SHA-256, Git blob SHA-1, byte count,
 *    license metadata and supported format, must be unique, and every embedded
 *    asset must be referenced by the project.
 *  - Project identity/reference graph (components, symbols, footprints, sheets,
 *    boards, library snapshots and pin maps) must be complete and consistent.
 *  - Unembedded/unpinned lazy model references remain readable (as on iPadOS)
 *    and are reported explicitly in [StudioDeliveryEdaModelReport].
 */
internal object StudioDeliveryEda {
    val SUPPORTED_FORMATS = setOf("step", "stp", "stpz", "wrl", "wrz", "glb", "gltf", "obj", "stl", "iges", "igs")
    const val LIBRARY_SNAPSHOT_FIELD = "FloeLibrarySnapshotSHA256"
    const val LIBRARY_PIN_MAP_FIELD = "FloeLibraryPinMap"

    private val PROJECT_KEYS = setOf(
        "schemaVersion", "id", "title", "revision", "createdAt", "modifiedAt", "sheets",
        "components", "symbols", "footprints", "boards", "simulations", "variants", "preservedSource",
    )
    private val ENVELOPE_KEYS = setOf("format", "version", "project", "assets")
    private val ASSET_KEYS = setOf(
        "sha256", "gitBlobSHA1", "byteCount", "fileName", "format", "sourcePath", "repository",
        "revision", "modelID", "sourceID", "licenseID", "licenseAttribution", "licenseURL", "modifications", "data",
    )
    private val REFERENCE_KEYS = setOf(
        "modelID", "sourceID", "sourcePath", "fileName", "format", "repository", "revision",
        "gitBlobSHA1", "sha256", "byteCount", "offsetMillimetres", "rotationDegrees", "scale",
        "licenseSourceID", "licenseAttribution",
    )

    fun decodeEnvelope(bytes: ByteArray, expectedSourceId: String? = null): EdaDecodedProject {
        if (bytes.isEmpty() || bytes.size > StudioDeliveryLimits.MAX_EDA_ENVELOPE_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "floeeda envelope limit")
        }
        val root = StudioDeliveryJson.parseSnapshotObject(bytes)
        root.requireOnlyKeys(ENVELOPE_KEYS, "envelope")
        root.reqSnapshotString("format", 128).let {
            if (it != "org.floe.electronics.project") throw invalid("floeeda format")
        }
        if (root.reqSnapshotInt("version") != 1) throw invalid("floeeda version")

        val projectObj = root.reqSnapshotObj("project")
        val rawProject = extractRawMember(bytes, "project")
            ?: throw invalid("floeeda project slice")
        val rawProjectSha = with(StudioDeliveryZip) { rawProject.sha256Hex() }

        val assetsArray = root.optSnapshotArray("assets", StudioDeliveryLimits.MAX_EDA_MODELS)
        if (assetsArray == null && bytes.size > StudioDeliveryLimits.MAX_EDA_LEGACY_BYTES) {
            throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, "floeeda legacy byte limit")
        }

        val project = validateProject(projectObj, expectedSourceId)
        val references = allReferences(projectObj)
        val assets = decodeAssets(assetsArray, references)
        val report = inspectModels(references, assets, projectObj)

        val summary = project.copy(
            rawProjectSha256 = rawProjectSha,
            // iPadOS `EDAProjectStore` writes `.sortedKeys`; a canonical export
            // embeds that exact byte slice under `"project"`.
            canonicalProjectSha256 = rawProjectSha,
            rawProjectSize = rawProject.size.toLong(),
            modelReport = report,
        )
        return EdaDecodedProject(summary, projectObj, rawProject, assets)
    }

    private fun validateProject(project: JsonObject, expectedSourceId: String?): EdaProjectSummary {
        project.requireOnlyKeys(PROJECT_KEYS, "project")
        val schemaVersion = project.reqSnapshotInt("schemaVersion")
        val id = project.reqSnapshotUuid("id")
        if (expectedSourceId != null && id != expectedSourceId) throw invalid("floeeda sourceID")
        val title = project.reqSnapshotString("title", 4_096)
        if (title.isBlank() || title.toByteArray(Charsets.UTF_8).size > 4_096 || StudioDeliveryNames.hasControlCharacters(title)) {
            throw invalid("floeeda title")
        }
        val revision = project.reqSnapshotLong("revision")
        if (schemaVersion != 1 || revision < 0) throw invalid("floeeda schema/revision")
        project.reqAppleDate("createdAt")
        project.reqAppleDate("modifiedAt")

        val sheets = project.reqSnapshotArray("sheets", 1_000)
        val components = project.reqSnapshotArray("components", 100_000)
        val symbols = project.reqSnapshotArray("symbols", 100_000)
        val footprints = project.reqSnapshotArray("footprints", 100_000)
        val boards = project.reqSnapshotArray("boards", 100)
        val simulations = project.reqSnapshotArray("simulations", 10_000)
        if (sheets.isEmpty()) throw invalid("floeeda sheets")
        val variants = project.reqSnapshotArray("variants", 10_000).map { el ->
            val text = (el as? JsonPrimitive)?.takeIf { it.isString }?.content ?: throw invalid("floeeda variant")
            if (text.isEmpty() || text.toByteArray(Charsets.UTF_8).size > 128 || StudioDeliveryNames.hasControlCharacters(text)) {
                throw invalid("floeeda variant")
            }
            text
        }
        if (variants.isEmpty() || variants.toSet().size != variants.size) throw invalid("floeeda variants")

        val preserved = project.reqSnapshotObj("preservedSource")
        var preservedBytes = 0L
        for ((key, value) in preserved.entries) {
            if (!isSafeRelativePath(key) && !Regex("^library/snapshots/[0-9a-f]{64}$").matches(key)) {
                throw invalid("preservedSource key")
            }
            val text = (value as? JsonPrimitive)?.takeIf { it.isString }?.content ?: throw invalid("preservedSource value")
            preservedBytes += text.toByteArray(Charsets.UTF_8).size
            if (preservedBytes > StudioDeliveryLimits.MAX_EDA_LIBRARY_SNAPSHOT_BYTES * 4) throw invalid("preservedSource budget")
        }

        val symbolIds = HashSet<String>()
        val footprintIds = HashSet<String>()
        val componentIds = HashSet<String>()
        val sheetIds = HashSet<String>()
        val boardIds = HashSet<String>()

        for (el in symbols) {
            val obj = el.asSnapshotObject()
            obj.requireOnlyKeys(setOf("id", "name", "referencePrefix", "pins", "graphics", "fields", "graphicUnits"), "symbol")
            val sid = obj.reqSnapshotUuid("id")
            if (!symbolIds.add(sid)) throw invalid("duplicate symbol id")
            obj.reqSnapshotString("name", 4_096)
            obj.reqSnapshotString("referencePrefix", 64)
            val pins = obj.reqSnapshotArray("pins", 100_000)
            val pinIds = HashSet<String>()
            val pinNumbers = HashSet<String>()
            for (p in pins) {
                val pin = p.asSnapshotObject()
                pin.requireOnlyKeys(setOf("id", "number", "name", "position", "type", "unit"), "symbol pin")
                if (!pinIds.add(pin.reqSnapshotUuid("id"))) throw invalid("duplicate pin id")
                val number = pin.reqSnapshotString("number", 128)
                val unit = pin.reqSnapshotInt("unit")
                if (number.isEmpty() || unit < 0 || !pinNumbers.add("$unit:$number")) throw invalid("symbol pin")
                pin.reqSnapshotPoint("position")
                val type = pin.reqSnapshotString("type", 32)
                if (type !in PIN_TYPES) throw invalid("symbol pin type")
            }
            validateGraphics(obj.reqSnapshotArray("graphics", 200_000))
            obj.optSnapshotArray("graphicUnits", 200_000)?.let { units ->
                if (units.size != pins.size || units.any { (it as? JsonPrimitive)?.intOrNull !in 0..1_000 }) {
                    throw invalid("symbol graphicUnits")
                }
            }
            validateStringMap(obj.reqSnapshotObj("fields"))
        }

        var polygonWork = 0L
        for (el in footprints) {
            val obj = el.asSnapshotObject()
            obj.requireOnlyKeys(
                setOf("id", "name", "pads", "graphics", "graphicLayers", "fields", "modelReference", "modelReferences"),
                "footprint",
            )
            val fid = obj.reqSnapshotUuid("id")
            if (!footprintIds.add(fid)) throw invalid("duplicate footprint id")
            obj.reqSnapshotString("name", 4_096)
            val pads = obj.reqSnapshotArray("pads", 100_000)
            val padIds = HashSet<String>()
            for (p in pads) {
                val pad = p.asSnapshotObject()
                pad.requireOnlyKeys(
                    setOf("id", "number", "position", "size", "angle", "shape", "polygon", "roundRectangleRadius", "drill", "drillPlated", "layers"),
                    "pad",
                )
                if (!padIds.add(pad.reqSnapshotUuid("id"))) throw invalid("duplicate pad id")
                pad.reqSnapshotString("number", 128)
                pad.reqSnapshotPoint("position")
                val size = pad.reqSnapshotPoint("size")
                if (size.first <= 0 || size.second <= 0) throw invalid("pad size")
                pad.reqFiniteDouble("angle")
                if (pad.reqSnapshotString("shape", 32) !in PAD_SHAPES) throw invalid("pad shape")
                if (pad.optSnapshotArray("layers", 256)?.isEmpty() != false) throw invalid("pad layers")
                pad.optSnapshotDouble("drill")?.let { if (it <= 0 || it > 100_000) throw invalid("pad drill") }
                if (pad["drill"] is JsonNull && pad["drillPlated"] != null && pad["drillPlated"] !is JsonNull) {
                    throw invalid("pad plating without drill")
                }
                pad.optSnapshotArray("polygon", 256)?.let { poly ->
                    polygonWork += poly.size.toLong() * poly.size
                    if (polygonWork > 20_000_000L) throw invalid("polygon pad budget")
                }
            }
            validateGraphics(obj.reqSnapshotArray("graphics", 200_000))
            obj.optSnapshotArray("graphicLayers", 200_000)?.let {
                if (it.size != obj.reqSnapshotArray("graphics", 200_000).size) throw invalid("footprint graphicLayers")
            }
            validateStringMap(obj.reqSnapshotObj("fields"))
            obj.optSnapshotString("modelReference", 4_096)
            obj.optSnapshotArray("modelReferences", 1_024)?.forEach { decodeReference(it.asSnapshotObject()) }
        }

        val checkedSnapshots = HashSet<String>()
        for (el in components) {
            val obj = el.asSnapshotObject()
            obj.requireOnlyKeys(setOf("id", "symbolID", "footprintID", "reference", "value", "fields", "excludedVariants"), "component")
            val cid = obj.reqSnapshotUuid("id")
            if (!componentIds.add(cid)) throw invalid("duplicate component id")
            val symbolId = obj.reqSnapshotUuid("symbolID")
            if (symbolId !in symbolIds) throw invalid("component missing symbol")
            obj.optSnapshotUuid("footprintID")?.let { if (it !in footprintIds) throw invalid("component missing footprint") }
            obj.reqSnapshotString("reference", 256)
            obj.reqSnapshotString("value", 1_024)
            val fields = obj.reqSnapshotObj("fields")
            validateStringMap(fields)
            val excluded = obj.reqSnapshotArray("excludedVariants", 10_000).map {
                (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content ?: throw invalid("excludedVariants")
            }
            if (excluded.any { it !in variants }) throw invalid("excludedVariants unknown variant")
            fields.optStringValue(LIBRARY_SNAPSHOT_FIELD)?.let { hash ->
                if (!StudioDeliveryNames.isSha256(hash)) throw invalid("library snapshot hash")
                if (checkedSnapshots.add(hash)) validateLibrarySnapshot(hash, preserved)
            }
            fields.optStringValue(LIBRARY_PIN_MAP_FIELD)?.let { text ->
                if (text.toByteArray(Charsets.UTF_8).size > 1_048_576) throw invalid("pin map size")
                val mapObj = StudioDeliveryJson.parseSnapshotObject(text.toByteArray(Charsets.UTF_8))
                mapObj.requireOnlyKeys(setOf("pinToPads", "unconnectedPads"), "pinMap")
                val pinToPads = mapObj.reqSnapshotObj("pinToPads")
                val unconnected = mapObj.optSnapshotArray("unconnectedPads", 10_000).orEmpty()
                val symbolObj = symbols.first { (it as JsonObject).reqSnapshotUuid("id") == symbolId }
                val fpId = obj.optSnapshotUuid("footprintID")
                if (fpId == null) throw invalid("mapped component without footprint")
                val fpObj = footprints.first { (it as JsonObject).reqSnapshotUuid("id") == fpId }
                validatePinMap(pinToPads, unconnected, symbolObj as JsonObject, fpObj as JsonObject)
            }
        }

        val parent = HashMap<String, String>()
        val globalBusEntries = HashSet<String>()
        for (el in sheets) {
            val obj = el.asSnapshotObject()
            obj.requireOnlyKeys(
                setOf("id", "name", "symbols", "wires", "junctions", "labels", "noConnects", "buses", "children", "graphics"),
                "sheet",
            )
            val sid = obj.reqSnapshotUuid("id")
            if (!sheetIds.add(sid)) throw invalid("duplicate sheet id")
            obj.reqSnapshotString("name", 4_096)
            val sheetObjectIds = HashSet<String>()
            val placements = obj.reqSnapshotArray("symbols", 200_000)
            val wires = obj.reqSnapshotArray("wires", 200_000)
            val junctions = obj.reqSnapshotArray("junctions", 200_000)
            val labels = obj.reqSnapshotArray("labels", 200_000)
            val noConnects = obj.reqSnapshotArray("noConnects", 200_000)
            val buses = obj.reqSnapshotArray("buses", 200_000)
            val children = obj.reqSnapshotArray("children", 10_000)
            if (placements.size + wires.size + junctions.size + labels.size + noConnects.size + buses.size + children.size > 200_000) {
                throw invalid("sheet object budget")
            }
            fun addSheetId(value: String) {
                if (!sheetObjectIds.add(value)) throw invalid("duplicate sheet object id")
            }
            for (p in placements) {
                val pl = p.asSnapshotObject()
                pl.requireOnlyKeys(setOf("id", "componentID", "unit", "position", "angle", "mirrored"), "placement")
                addSheetId(pl.reqSnapshotUuid("id"))
                if (pl.reqSnapshotUuid("componentID") !in componentIds) throw invalid("placement missing component")
                if (pl.reqSnapshotInt("unit") <= 0) throw invalid("placement unit")
                pl.reqSnapshotPoint("position")
                pl.reqFiniteDouble("angle")
                pl.reqSnapshotBool("mirrored")
            }
            for (w in wires) {
                val wire = w.asSnapshotObject()
                wire.requireOnlyKeys(setOf("id", "points"), "wire")
                addSheetId(wire.reqSnapshotUuid("id"))
                wire.reqSnapshotPoints("points", min = 2)
            }
            for (j in junctions + noConnects) {
                val jn = j.asSnapshotObject()
                jn.requireOnlyKeys(setOf("id", "position"), "junction")
                addSheetId(jn.reqSnapshotUuid("id"))
                jn.reqSnapshotPoint("position")
            }
            for (l in labels) {
                val lb = l.asSnapshotObject()
                lb.requireOnlyKeys(setOf("id", "name", "position", "scope"), "label")
                addSheetId(lb.reqSnapshotUuid("id"))
                val name = lb.reqSnapshotString("name", 4_096)
                if (name.isEmpty()) throw invalid("empty net label")
                lb.reqSnapshotPoint("position")
                if (lb.reqSnapshotString("scope", 32) !in LABEL_SCOPES) throw invalid("label scope")
            }
            for (b in buses) {
                val bus = b.asSnapshotObject()
                bus.requireOnlyKeys(setOf("id", "name", "members", "points", "entries"), "bus")
                addSheetId(bus.reqSnapshotUuid("id"))
                bus.reqSnapshotString("name", 4_096)
                bus.reqSnapshotPoints("points", min = 2)
                bus.optSnapshotArray("entries", 20_000)?.forEach { entry ->
                    val en = entry.asSnapshotObject()
                    en.requireOnlyKeys(setOf("id", "busPosition", "wirePosition"), "bus entry")
                    val eid = en.reqSnapshotUuid("id")
                    addSheetId(eid)
                    if (!globalBusEntries.add(eid)) throw invalid("duplicate global bus entry")
                    val bp = en.reqSnapshotPoint("busPosition")
                    val wp = en.reqSnapshotPoint("wirePosition")
                    if (bp == wp) throw invalid("zero-length bus entry")
                }
            }
            for (c in children) {
                val ch = c.asSnapshotObject()
                ch.requireOnlyKeys(setOf("id", "childSheetID", "name", "ports"), "sheet child")
                addSheetId(ch.reqSnapshotUuid("id"))
                val childId = ch.reqSnapshotUuid("childSheetID")
                if (childId == sid || parent.put(childId, sid) != null) throw invalid("sheet hierarchy")
                ch.reqSnapshotString("name", 4_096)
                val portNames = HashSet<String>()
                ch.reqSnapshotArray("ports", 10_000).forEach { port ->
                    val po = port.asSnapshotObject()
                    po.requireOnlyKeys(setOf("id", "name", "position"), "sheet port")
                    po.reqSnapshotUuid("id")
                    if (!portNames.add(po.reqSnapshotString("name", 256))) throw invalid("duplicate sheet port")
                    po.reqSnapshotPoint("position")
                }
            }
            validateGraphics(obj.reqSnapshotArray("graphics", 200_000))
        }
        for (el in childrenIds(sheets)) {
            if (el !in sheetIds) throw invalid("missing child sheet")
        }
        for (start in sheetIds) {
            val seen = HashSet<String>()
            var cursor: String? = start
            while (cursor != null) {
                if (!seen.add(cursor)) throw invalid("cyclic sheets")
                cursor = parent[cursor]
            }
        }

        for (el in boards) {
            val obj = el.asSnapshotObject()
            obj.requireOnlyKeys(
                setOf(
                    "id", "name", "layers", "outline", "cutouts", "holes", "footprints", "tracks", "vias",
                    "zones", "keepouts", "graphics", "graphicLayers", "netClasses", "boardEdgeClearance",
                    "edgePlated", "drcConstraints",
                ),
                "board",
            )
            val bid = obj.reqSnapshotUuid("id")
            if (!boardIds.add(bid)) throw invalid("duplicate board id")
            obj.reqSnapshotString("name", 4_096)
            val layers = obj.reqSnapshotArray("layers", 1_000)
            val layerIds = HashSet<String>()
            val copperLayers = HashSet<String>()
            for (l in layers) {
                val layer = l.asSnapshotObject()
                layer.requireOnlyKeys(setOf("id", "kind", "thickness", "material"), "layer")
                val lid = layer.reqSnapshotString("id", 64)
                if (!layerIds.add(lid)) throw invalid("duplicate layer")
                val kind = layer.reqSnapshotString("kind", 32)
                if (kind !in LAYER_KINDS) throw invalid("layer kind")
                if (kind == "copper") copperLayers.add(lid)
                val thickness = layer.reqFiniteDouble("thickness")
                if (thickness < 0 || thickness > 1_000_000) throw invalid("layer thickness")
                layer.reqSnapshotString("material", 256)
            }
            if (copperLayers.isEmpty()) throw invalid("board missing copper layer")
            obj.reqSnapshotPoints("outline", min = 3)
            obj.reqSnapshotArray("cutouts", 10_000).forEach { (it as? JsonArray)?.let { pts -> validatePoints(pts, 3) } ?: throw invalid("cutout") }
            val boardObjectIds = HashSet<String>()
            fun addBoardId(value: String) {
                if (!boardObjectIds.add(value)) throw invalid("duplicate board object id")
            }
            obj.reqSnapshotArray("holes", 100_000).forEach { h ->
                val hole = h.asSnapshotObject()
                hole.requireOnlyKeys(setOf("id", "position", "diameter", "plated", "endPosition"), "hole")
                addBoardId(hole.reqSnapshotUuid("id"))
                hole.reqSnapshotPoint("position")
                val d = hole.reqFiniteDouble("diameter")
                if (d <= 0 || d > 100_000) throw invalid("hole diameter")
                hole.reqSnapshotBool("plated")
            }
            obj.reqSnapshotArray("footprints", 100_000).forEach { f ->
                val fp = f.asSnapshotObject()
                fp.requireOnlyKeys(
                    setOf("id", "definitionID", "componentID", "reference", "value", "position", "angle", "side", "padNets", "locked"),
                    "board footprint",
                )
                addBoardId(fp.reqSnapshotUuid("id"))
                if (fp.reqSnapshotUuid("definitionID") !in footprintIds) throw invalid("board footprint missing definition")
                fp.optSnapshotUuid("componentID")?.let { if (it !in componentIds) throw invalid("board footprint missing component") }
                fp.reqSnapshotPoint("position")
                fp.reqFiniteDouble("angle")
                if (fp.reqSnapshotString("side", 16) !in setOf("F.Cu", "B.Cu")) throw invalid("footprint side")
                validateStringMap(fp.reqSnapshotObj("padNets"))
                fp.reqSnapshotBool("locked")
            }
            obj.reqSnapshotArray("tracks", 200_000).forEach { t ->
                val track = t.asSnapshotObject()
                track.requireOnlyKeys(setOf("id", "netID", "layer", "width", "points", "locked"), "track")
                addBoardId(track.reqSnapshotUuid("id"))
                track.reqSnapshotString("netID", 256)
                if (track.reqSnapshotString("layer", 64) !in copperLayers) throw invalid("track layer")
                val width = track.reqFiniteDouble("width")
                if (width <= 0 || width > 100_000) throw invalid("track width")
                track.reqSnapshotPoints("points", min = 2)
                track.reqSnapshotBool("locked")
            }
            obj.reqSnapshotArray("vias", 100_000).forEach { v ->
                val via = v.asSnapshotObject()
                via.requireOnlyKeys(setOf("id", "netID", "position", "diameter", "drill", "startLayer", "endLayer", "maskLayers"), "via")
                addBoardId(via.reqSnapshotUuid("id"))
                via.reqSnapshotPoint("position")
                val diameter = via.reqFiniteDouble("diameter")
                val drill = via.reqFiniteDouble("drill")
                if (diameter <= 0 || drill <= 0 || drill >= diameter) throw invalid("via geometry")
                val start = via.reqSnapshotString("startLayer", 64)
                val end = via.reqSnapshotString("endLayer", 64)
                if (start !in copperLayers || end !in copperLayers || start == end) throw invalid("via layers")
            }
            obj.reqSnapshotArray("zones", 100_000).forEach { z ->
                val zone = z.asSnapshotObject()
                zone.requireOnlyKeys(
                    setOf("id", "netID", "layer", "outline", "priority", "clearance", "thermal", "thermalRelief", "filledPolygons", "fillRevision", "fillState"),
                    "zone",
                )
                addBoardId(zone.reqSnapshotUuid("id"))
                zone.reqSnapshotString("netID", 256)
                if (zone.reqSnapshotString("layer", 64) !in copperLayers) throw invalid("zone layer")
                zone.reqSnapshotPoints("outline", min = 3)
                zone.reqSnapshotInt("priority")
                if (zone.reqFiniteDouble("clearance") <= 0) throw invalid("zone clearance")
                zone.reqSnapshotBool("thermal")
                val filled = zone.reqSnapshotArray("filledPolygons", 100_000)
                filled.forEach { poly -> validatePoints(poly as? JsonArray ?: throw invalid("zone fill"), 3) }
                val fillState = zone.optSnapshotString("fillState", 32)
                if (fillState != null) {
                    if (fillState !in setOf("filled", "empty") || zone["fillRevision"] == null || zone["fillRevision"] is JsonNull) {
                        throw invalid("zone fill state")
                    }
                    if ((fillState == "empty") != filled.isEmpty()) throw invalid("zone fill mismatch")
                }
            }
            obj.reqSnapshotArray("keepouts", 100_000).forEach { k ->
                val ko = k.asSnapshotObject()
                ko.requireOnlyKeys(setOf("id", "outline", "layers", "tracks", "vias", "copper"), "keepout")
                addBoardId(ko.reqSnapshotUuid("id"))
                ko.reqSnapshotPoints("outline", min = 3)
            }
            validateGraphics(obj.reqSnapshotArray("graphics", 200_000))
            if (obj.reqFiniteDouble("boardEdgeClearance") <= 0) throw invalid("boardEdgeClearance")
            obj.reqSnapshotArray("netClasses", 10_000).forEach { nc ->
                val rule = nc.asSnapshotObject()
                rule.requireOnlyKeys(
                    setOf("id", "name", "netNames", "clearance", "trackWidth", "viaDiameter", "viaDrill", "differentialGap", "targetLength", "maxSkew"),
                    "netClass",
                )
                rule.reqSnapshotUuid("id")
                rule.reqSnapshotString("name", 256)
                val clearance = rule.reqFiniteDouble("clearance")
                val trackWidth = rule.reqFiniteDouble("trackWidth")
                val viaDiameter = rule.reqFiniteDouble("viaDiameter")
                val viaDrill = rule.reqFiniteDouble("viaDrill")
                if (clearance <= 0 || trackWidth <= 0 || viaDiameter <= 0 || viaDrill <= 0 || viaDrill >= viaDiameter) {
                    throw invalid("netClass sizes")
                }
            }
        }

        for (el in simulations) {
            val sim = el.asSnapshotObject()
            sim.requireOnlyKeys(setOf("id", "name", "analysis", "parameters", "models"), "simulation")
            sim.reqSnapshotUuid("id")
            sim.reqSnapshotString("name", 256)
            sim.reqSnapshotString("analysis", 64)
            validateStringMap(sim.reqSnapshotObj("parameters"))
            validateStringMap(sim.reqSnapshotObj("models"))
        }

        return EdaProjectSummary(
            projectId = id,
            title = title,
            revision = revision,
            componentCount = components.size,
            boardCount = boards.size,
            sheetCount = sheets.size,
            variants = variants,
        )
    }

    private fun childrenIds(sheets: JsonArray): List<String> = sheets.flatMap { sheet ->
        (sheet as JsonObject).reqSnapshotArray("children", 10_000).map { (it as JsonObject).reqSnapshotUuid("childSheetID") }
    }

    private fun validateLibrarySnapshot(hash: String, preserved: JsonObject) {
        val text = preserved.optStringValue("library/snapshots/$hash") ?: throw invalid("missing library snapshot")
        val bytes = text.toByteArray(Charsets.UTF_8)
        if (bytes.size > StudioDeliveryLimits.MAX_EDA_LIBRARY_SNAPSHOT_BYTES || with(StudioDeliveryZip) { bytes.sha256Hex() } != hash) {
            throw invalid("library snapshot checksum")
        }
        val snapshot = StudioDeliveryJson.parseSnapshotObject(bytes)
        val part = snapshot.reqSnapshotObj("part")
        val footprint = part.optSnapshotObj("footprint")
        if (footprint != null) {
            footprint.optSnapshotArray("modelReferences", 1_024)?.forEach { decodeReference(it.asSnapshotObject()) }
        }
    }

    private fun validatePinMap(
        pinToPads: JsonObject,
        unconnected: List<JsonElement>,
        symbol: JsonObject,
        footprint: JsonObject,
    ) {
        val pins = symbol.reqSnapshotArray("pins", 100_000).map { (it as JsonObject).reqSnapshotString("number", 128) }.toSet()
        val pads = footprint.reqSnapshotArray("pads", 100_000)
            .mapNotNull { (it as JsonObject).reqSnapshotString("number", 128).takeIf { n -> n.isNotEmpty() } }.toSet()
        if (pinToPads.keys != pins) throw invalid("pin map keys")
        val unconnectedSet = unconnected.map {
            (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content ?: throw invalid("unconnectedPads")
        }.toSet()
        if (!pads.containsAll(unconnectedSet)) throw invalid("unconnectedPads unknown pad")
        val mapped = HashSet<String>()
        for ((_, value) in pinToPads.entries) {
            val list = value as? JsonArray ?: throw invalid("pinToPads value")
            val names = list.map { (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content ?: throw invalid("pad name") }
            if (names.toSet().size != names.size || !pads.containsAll(names)) throw invalid("unknown or repeated pad")
            mapped.addAll(names)
        }
        if (mapped.intersect(unconnectedSet).isNotEmpty() || mapped + unconnectedSet != pads) {
            throw invalid("unaccounted footprint pads")
        }
    }

    private fun allReferences(project: JsonObject): List<EdaModelReference> {
        val definitions = ArrayList<JsonObject>()
        project.reqSnapshotArray("footprints", 100_000).forEach { definitions += it.asSnapshotObject() }
        val preserved = project.reqSnapshotObj("preservedSource")
        for ((key, value) in preserved.entries.sortedBy { it.key }) {
            if (!key.startsWith("library/snapshots/")) continue
            val text = (value as? JsonPrimitive)?.takeIf { it.isString }?.content ?: continue
            val snapshot = runCatching { StudioDeliveryJson.parseSnapshotObject(text.toByteArray(Charsets.UTF_8)) }.getOrNull() ?: continue
            val footprint = snapshot.optSnapshotObj("part")?.optSnapshotObj("footprint") ?: continue
            definitions += footprint
        }
        val seen = HashSet<String>()
        val result = ArrayList<EdaModelReference>()
        for (def in definitions.sortedBy { it.reqSnapshotUuid("id") }) {
            def.optSnapshotArray("modelReferences", 1_024)?.forEach { el ->
                val ref = decodeReference(el.asSnapshotObject())
                if (seen.add(ref.renderKey)) result += ref
            }
        }
        return result
    }

    private fun decodeReference(obj: JsonObject): EdaModelReference {
        obj.requireOnlyKeys(REFERENCE_KEYS, "modelReference")
        val sourcePath = obj.reqSnapshotString("sourcePath", 4_096)
        val fileName = obj.reqSnapshotString("fileName", 1_024)
        val format = obj.reqSnapshotString("format", 16)
        val ref = EdaModelReference(
            modelID = obj.optSnapshotString("modelID", 1_024),
            sourceID = obj.optSnapshotString("sourceID", 96),
            sourcePath = sourcePath,
            fileName = fileName,
            format = format,
            repository = obj.optSnapshotString("repository", 2_048),
            revision = obj.optSnapshotString("revision", 64),
            gitBlobSHA1 = obj.optSnapshotString("gitBlobSHA1", 64),
            sha256 = obj.optSnapshotString("sha256", 64),
            byteCount = obj.optSnapshotLong("byteCount"),
        )
        if (!isSafeAssetName(fileName) || !isSafeRelativePath(sourcePath) || format.isEmpty()) throw invalid("model reference path")
        ref.gitBlobSHA1?.let { if (!isGitObjectHash(it)) throw invalid("model reference gitBlobSHA1") }
        ref.sha256?.let { if (!StudioDeliveryNames.isSha256(it)) throw invalid("model reference sha256") }
        ref.byteCount?.let { if (it !in 1..StudioDeliveryLimits.MAX_EDA_MODEL_BYTES) throw invalid("model reference byteCount") }
        for (key in listOf("offsetMillimetres", "rotationDegrees", "scale")) {
            obj.optSnapshotArray(key, 3)?.let { vec ->
                if (vec.size != 3 || vec.any { (it as? JsonPrimitive)?.takeIf { p -> !p.isString }?.doubleOrNull?.isFinite() != true }) {
                    throw invalid("model reference $key")
                }
            }
        }
        return ref
    }

    private fun decodeAssets(array: JsonArray?, references: List<EdaModelReference>): List<EdaEmbeddedAsset> {
        if (array == null || array.isEmpty()) return emptyList()
        if (array.size > StudioDeliveryLimits.MAX_EDA_MODELS) throw invalid("portable asset count limit")
        val seenSha = HashSet<String>()
        val seenRender = HashSet<String>()
        var total = 0L
        val result = ArrayList<EdaEmbeddedAsset>(array.size)
        for (el in array) {
            val obj = el.asSnapshotObject()
            obj.requireOnlyKeys(ASSET_KEYS, "asset")
            val sha = obj.reqSnapshotString("sha256", 64)
            val gitBlob = obj.optSnapshotString("gitBlobSHA1", 64)
            val byteCount = obj.reqSnapshotLong("byteCount")
            val fileName = obj.reqSnapshotString("fileName", 1_024)
            val format = obj.reqSnapshotString("format", 32)
            val sourcePath = obj.reqSnapshotString("sourcePath", 4_096)
            val repository = obj.optSnapshotString("repository", 2_048)
            val revision = obj.optSnapshotString("revision", 64)
            val modelID = obj.optSnapshotString("modelID", 1_024)
            val sourceID = obj.optSnapshotString("sourceID", 96)
            val licenseID = obj.reqSnapshotString("licenseID", 256)
            val licenseAttribution = obj.reqSnapshotString("licenseAttribution", 16_384)
            val licenseURL = obj.optSnapshotString("licenseURL", 2_048)
            val modifications = obj.optSnapshotString("modifications", 65_536)
            val base64 = obj.reqSnapshotString("data", (StudioDeliveryLimits.MAX_EDA_MODEL_BYTES * 2).toInt())
            val data = try {
                Base64.getDecoder().decode(base64)
            } catch (e: IllegalArgumentException) {
                throw invalid("asset base64")
            }
            if (!StudioDeliveryNames.isSha256(sha) || byteCount !in 1..StudioDeliveryLimits.MAX_EDA_MODEL_BYTES ||
                data.size.toLong() != byteCount || with(StudioDeliveryZip) { data.sha256Hex() } != sha
            ) {
                throw invalid("portable asset checksum or byte count")
            }
            if (gitBlob != null) {
                if (!isGitObjectHash(gitBlob) || gitBlobSha1(data) != gitBlob) throw invalid("portable asset Git object")
            }
            val ext = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
            if (!isSafeAssetName(fileName) || format !in SUPPORTED_FORMATS || format != ext || !isSafeRelativePath(sourcePath) ||
                licenseID.isEmpty() || licenseAttribution.isEmpty() ||
                (modifications != null && modifications.toByteArray(Charsets.UTF_8).size > 65_536) ||
                (sourceID != null && !isSafeSourceID(sourceID))
            ) {
                throw invalid("portable asset identity, format or license")
            }
            if (licenseURL != null && !isSafeHttpUrl(licenseURL)) throw invalid("portable asset license URL")
            if (repository != null) {
                if (revision == null || !isGitObjectHash(revision) || normalizeRepository(repository) == null) {
                    throw invalid("portable asset source repository")
                }
            } else if (revision != null) {
                throw invalid("portable asset revision without repository")
            }
            if (!seenSha.add(sha) || !seenRender.add((gitBlob ?: sha) + "/" + fileName)) {
                throw invalid("duplicate portable asset")
            }
            if (byteCount > StudioDeliveryLimits.MAX_EDA_ASSET_TOTAL_BYTES - total) throw invalid("portable asset total byte limit")
            total += byteCount
            val asset = EdaEmbeddedAsset(
                sha256 = sha, gitBlobSHA1 = gitBlob, byteCount = byteCount, fileName = fileName,
                format = format, sourcePath = sourcePath, repository = repository, revision = revision,
                licenseID = licenseID, licenseAttribution = licenseAttribution, data = data,
            )
            if (references.none { asset.matches(it) }) throw invalid("portable asset is not referenced by this project")
            result += asset
        }
        return result.sortedBy { it.sha256 }
    }

    private fun inspectModels(
        references: List<EdaModelReference>,
        assets: List<EdaEmbeddedAsset>,
        project: JsonObject,
    ): StudioDeliveryEdaModelReport {
        if (references.isEmpty()) return StudioDeliveryEdaModelReport.EMPTY
        val usage = usageByRenderKey(project)
        val models = ArrayList<StudioDeliveryEdaModel>()
        var embedded = 0
        var missing = 0
        var unpinned = 0
        var bytes = 0L
        for (ref in references) {
            val users = usage[ref.renderKey].orEmpty()
            if (users.isEmpty()) continue
            val matched = assets.filter { it.matches(ref) }
            when {
                matched.size > 1 -> models += StudioDeliveryEdaModel(ref.fileName, ref.format, StudioDeliveryEdaModelState.AMBIGUOUS, ref.byteCount, users)
                matched.size == 1 -> {
                    embedded++
                    bytes += matched[0].byteCount
                    models += StudioDeliveryEdaModel(ref.fileName, ref.format, StudioDeliveryEdaModelState.EMBEDDED, matched[0].byteCount, users)
                }
                ref.gitBlobSHA1 == null && ref.sha256 == null -> {
                    unpinned++
                    models += StudioDeliveryEdaModel(ref.fileName, ref.format, StudioDeliveryEdaModelState.UNPINNED, ref.byteCount, users)
                }
                else -> {
                    missing++
                    models += StudioDeliveryEdaModel(ref.fileName, ref.format, StudioDeliveryEdaModelState.MISSING, ref.byteCount, users)
                }
            }
        }
        return StudioDeliveryEdaModelReport(
            referencedCount = embedded + missing + unpinned + models.count { it.state == StudioDeliveryEdaModelState.AMBIGUOUS },
            embeddedCount = embedded,
            missingCount = missing,
            unpinnedCount = unpinned,
            embeddedBytes = bytes,
            models = models,
        )
    }

    private fun usageByRenderKey(project: JsonObject): Map<String, List<String>> {
        val result = HashMap<String, MutableList<String>>()
        val components = project.reqSnapshotArray("components", 100_000).associate {
            val obj = it.asSnapshotObject()
            obj.reqSnapshotUuid("id") to obj.reqSnapshotString("reference", 256)
        }
        val boards = project.reqSnapshotArray("boards", 100).map { it.asSnapshotObject() }
        for (el in project.reqSnapshotArray("footprints", 100_000)) {
            val fp = el.asSnapshotObject()
            val defId = fp.reqSnapshotUuid("id")
            val refs = fp.optSnapshotArray("modelReferences", 1_024) ?: continue
            val labels = ArrayList<String>()
            for (board in boards) {
                for (placed in board.reqSnapshotArray("footprints", 100_000)) {
                    val inst = placed.asSnapshotObject()
                    if (inst.reqSnapshotUuid("definitionID") != defId) continue
                    val compRef = inst.optSnapshotUuid("componentID")?.let { components[it] }
                    val label = compRef ?: inst.reqSnapshotString("reference", 256).ifEmpty { fp.reqSnapshotString("name", 4_096) }
                    if (label !in labels) labels += label
                }
            }
            for (comp in project.reqSnapshotArray("components", 100_000)) {
                val obj = comp.asSnapshotObject()
                if (obj.optSnapshotUuid("footprintID") == defId) {
                    val ref = obj.reqSnapshotString("reference", 256)
                    if (ref !in labels) labels += ref
                }
            }
            if (labels.isEmpty()) labels += fp.reqSnapshotString("name", 4_096)
            for (r in refs) {
                val ref = decodeReference(r.asSnapshotObject())
                result.getOrPut(ref.renderKey) { ArrayList() }.addAll(labels)
            }
        }
        return result
    }

    /**
     * Builds the independent copy's `Electronics/project.json` bytes, mirroring
     * `ElectronicsProjectImport` / `StudioProjectCopyService`: fresh project
     * UUID, `revision = 0`, cleared derived copper fills, Swift sorted-key JSON.
     */
    fun buildIndependentProjectJson(
        project: JsonObject,
        newProjectId: String,
        title: String,
        nowAppleSeconds: Double,
    ): ByteArray {
        val canonicalUuid = StudioDeliveryNames.canonicalUuid(newProjectId) ?: throw invalid("copy id")
        val boards = project.reqSnapshotArray("boards", 100).map { boardEl ->
            val board = boardEl.asSnapshotObject()
            val zones = board.reqSnapshotArray("zones", 100_000).map { zoneEl ->
                val zone = zoneEl.asSnapshotObject().toMutableMap()
                zone["filledPolygons"] = JsonArray(emptyList())
                zone.remove("fillRevision")
                zone.remove("fillState")
                JsonObject(zone)
            }
            JsonObject(board.toMutableMap().apply { put("zones", JsonArray(zones)) })
        }
        val updated = JsonObject(project.toMutableMap().apply {
            put("id", JsonPrimitive(canonicalUuid.uppercase(Locale.ROOT)))
            put("title", JsonPrimitive(title))
            put("revision", JsonPrimitive(0))
            put("createdAt", JsonPrimitive(nowAppleSeconds))
            put("modifiedAt", JsonPrimitive(nowAppleSeconds))
            put("boards", JsonArray(boards))
        })
        return encodeSwiftSortedJson(updated).toByteArray(Charsets.UTF_8)
    }

    /** Compact sorted-key JSON matching Foundation `JSONEncoder` (escapes `/` as `\/`). */
    fun encodeSwiftSortedJson(element: JsonElement): String = buildString {
        fun writeString(raw: String) {
            append('"')
            for (ch in raw) {
                when (ch) {
                    '"' -> append("\\\"")
                    '\\' -> append("\\\\")
                    '/' -> append("\\/")
                    '\n' -> append("\\n")
                    '\r' -> append("\\r")
                    '\t' -> append("\\t")
                    '\u0008' -> append("\\b")
                    '\u000C' -> append("\\f")
                    else -> if (ch.code < 0x20) append("\\u%04x".format(Locale.ROOT, ch.code)) else append(ch)
                }
            }
            append('"')
        }
        fun write(el: JsonElement) {
            when (el) {
                is JsonNull -> append("null")
                is JsonPrimitive -> if (el.isString) writeString(el.content) else append(el.content)
                is JsonArray -> {
                    append('[')
                    el.forEachIndexed { i, item -> if (i > 0) append(','); write(item) }
                    append(']')
                }
                is JsonObject -> {
                    append('{')
                    el.entries.sortedBy { it.key }.forEachIndexed { i, (k, v) ->
                        if (i > 0) append(',')
                        writeString(k)
                        append(':')
                        write(v)
                    }
                    append('}')
                }
            }
        }
        write(element)
    }

    /**
     * Returns the exact UTF-8 byte slice of a top-level object member without
     * re-serializing it, preserving Swift's key order, number formatting and
     * escaped slashes so `SHA-256` equals `ElectronicsSavedSnapshot.digest`.
     */
    fun extractRawMember(bytes: ByteArray, memberName: String): ByteArray? {
        var i = 0
        fun skipWs() {
            while (i < bytes.size && (bytes[i] == ' '.code.toByte() || bytes[i] == '\n'.code.toByte() ||
                    bytes[i] == '\r'.code.toByte() || bytes[i] == '\t'.code.toByte())) i++
        }
        fun skipString(): String? {
            if (i >= bytes.size || bytes[i] != '"'.code.toByte()) return null
            val start = i++
            while (i < bytes.size) {
                val b = bytes[i]
                if (b == '\\'.code.toByte()) {
                    i += 2
                } else if (b == '"'.code.toByte()) {
                    i++
                    return runCatching {
                        kotlinx.serialization.json.Json.parseToJsonElement(bytes.copyOfRange(start, i).toString(Charsets.UTF_8))
                            .let { (it as JsonPrimitive).content }
                    }.getOrNull()
                } else {
                    i++
                }
            }
            return null
        }
        fun skipValue(): Boolean {
            skipWs()
            if (i >= bytes.size) return false
            return when (bytes[i]) {
                '"'.code.toByte() -> skipString() != null
                '{'.code.toByte(), '['.code.toByte() -> {
                    val open = bytes[i]
                    val close = if (open == '{'.code.toByte()) '}'.code.toByte() else ']'.code.toByte()
                    var depth = 0
                    while (i < bytes.size) {
                        when (bytes[i]) {
                            '"'.code.toByte() -> if (skipString() == null) return false else continue
                            open -> depth++
                            close -> {
                                depth--
                                i++
                                if (depth == 0) return true
                                continue
                            }
                        }
                        i++
                    }
                    false
                }
                else -> {
                    val start = i
                    while (i < bytes.size && bytes[i] != ','.code.toByte() && bytes[i] != '}'.code.toByte() &&
                        bytes[i] != ']'.code.toByte() && bytes[i] != ' '.code.toByte() && bytes[i] != '\n'.code.toByte() &&
                        bytes[i] != '\r'.code.toByte() && bytes[i] != '\t'.code.toByte()
                    ) i++
                    i > start
                }
            }
        }

        skipWs()
        if (i >= bytes.size || bytes[i] != '{'.code.toByte()) return null
        i++
        while (true) {
            skipWs()
            if (i >= bytes.size || bytes[i] == '}'.code.toByte()) return null
            val key = skipString() ?: return null
            skipWs()
            if (i >= bytes.size || bytes[i] != ':'.code.toByte()) return null
            i++
            skipWs()
            val valueStart = i
            if (!skipValue()) return null
            if (key == memberName) return bytes.copyOfRange(valueStart, i)
            skipWs()
            if (i < bytes.size && bytes[i] == ','.code.toByte()) {
                i++
                continue
            }
            return null
        }
    }

    /** Decodes `StudioPCBDelivery.Manifest` only when its format/version marker matches. */
    fun decodePcbProductionManifest(bytes: ByteArray): StudioDeliveryPcbManifest? {
        val root = runCatching { StudioDeliveryJson.parseSnapshotObject(bytes) }.getOrNull() ?: return null
        if ((root["format"] as? JsonPrimitive)?.takeIf { it.isString }?.content != "org.floe.electronics.delivery") return null
        if ((root["version"] as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull != 1) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "PCBProduction version")
        }
        val projectId = (root["projectID"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            ?.let { StudioDeliveryNames.canonicalUuid(it) }
            ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "PCBProduction projectID")
        val revision = (root["revision"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
            ?.takeIf { it >= 0 } ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "PCBProduction revision")
        val sourceSha = (root["sourceSHA256"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            ?.takeIf { StudioDeliveryNames.isSha256(it) }
            ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "PCBProduction sourceSHA256")
        val draft = (root["draft"] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull
            ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "PCBProduction draft")
        val boardId = (root["boardID"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            ?.let { StudioDeliveryNames.canonicalUuid(it) }
        val variant = (root["variant"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            ?.takeIf { it.isNotEmpty() && it.length <= 128 }
            ?: throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "PCBProduction variant")
        return StudioDeliveryPcbManifest(projectId, revision, sourceSha, draft, boardId, variant)
    }

    /** Verifies a PCB production manifest against its batch receipt and optional snapshot. */
    fun verifyPcbProductionConsistency(
        production: StudioDeliveryPcbManifest,
        projectId: String,
        draft: Boolean,
        snapshot: StudioDeliverySnapshot?,
        eda: EdaProjectSummary?,
    ) {
        if (production.projectId != projectId || production.draft != draft) {
            throw StudioDeliveryException(StudioDeliveryProblem.INVALID_MANIFEST, "PCBProduction identity")
        }
        if (snapshot != null && eda != null) {
            if (eda.canonicalProjectSha256 != production.sourceSha256 || eda.revision != production.revision) {
                throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "PCBProduction vs Source.floeeda")
            }
        }
    }

    fun normalizeRepository(value: String): String? {
        val uri = runCatching { URI(value) }.getOrNull() ?: return null
        if (uri.scheme != "https" || uri.rawUserInfo != null || uri.port != -1 || uri.rawQuery != null || uri.rawFragment != null) return null
        val host = uri.host?.lowercase(Locale.ROOT) ?: return null
        if (host != "github.com" && host != "gitlab.com") return null
        var path = uri.rawPath ?: return null
        if (path.endsWith("/")) path = path.dropLast(1)
        if (path.endsWith(".git")) path = path.dropLast(4)
        if (!path.startsWith("/") || path.endsWith("/")) return null
        val parts = path.drop(1).split("/")
        if (parts.size < 2 || parts.any { it.isEmpty() || it == "." || it == ".." || !it.all { c -> c.isLetterOrDigit() || c in "-_.~" } }) return null
        if (host == "gitlab.com" && path != "/kicad/libraries/kicad-packages3D") return null
        if (host == "github.com" && parts.size != 2) return null
        return "https://$host$path"
    }

    fun isSafeAssetName(value: String): Boolean =
        value.isNotEmpty() && value.toByteArray(Charsets.UTF_8).size <= 255 && value != "." && value != ".." &&
            !value.contains('/') && !value.contains('\\') && !StudioDeliveryNames.hasControlCharacters(value)

    fun isSafeRelativePath(value: String): Boolean =
        value.isNotEmpty() && value.toByteArray(Charsets.UTF_8).size <= 4_096 && !value.startsWith("/") &&
            !value.contains('\\') && !StudioDeliveryNames.hasControlCharacters(value) &&
            value.split('/').all { it.isNotEmpty() && it != "." && it != ".." }

    fun isSafeSourceID(value: String): Boolean =
        value.isNotEmpty() && value.toByteArray(Charsets.UTF_8).size <= 96 &&
            value.first().let { it in 'a'..'z' || it in '0'..'9' } &&
            value.all { it in 'a'..'z' || it in '0'..'9' || it == '-' }

    fun isGitObjectHash(value: String): Boolean = Regex("^[0-9a-f]{40}$").matches(value)

    fun gitBlobSha1(data: ByteArray): String {
        val md = MessageDigest.getInstance("SHA-1")
        md.update("blob ${data.size}\u0000".toByteArray(Charsets.UTF_8))
        md.update(data)
        return with(StudioDeliveryZip) { md.digest().toHex() }
    }

    private fun isSafeHttpUrl(value: String): Boolean {
        val uri = runCatching { URI(value) }.getOrNull() ?: return false
        return (uri.scheme == "https" || uri.scheme == "http") && uri.userInfo == null && !uri.host.isNullOrEmpty()
    }

    private fun validateStringMap(obj: JsonObject) {
        for ((_, v) in obj.entries) {
            val p = v as? JsonPrimitive ?: throw invalid("expected string map")
            if (!p.isString) throw invalid("expected string map value")
        }
    }

    private fun validateGraphics(array: JsonArray) {
        if (array.size > 200_000) throw invalid("graphic limits")
        for (el in array) {
            val obj = el.asSnapshotObject()
            if (obj.size != 1) throw invalid("graphic case")
            val kind = obj.keys.first()
            val payload = obj[kind] as? JsonObject ?: throw invalid("graphic payload")
            when (kind) {
                "line", "rectangle" -> {
                    payload.reqSnapshotPoint("_0"); payload.reqSnapshotPoint("_1")
                    if (payload.reqFiniteDouble("width") <= 0) throw invalid("graphic width")
                }
                "circle" -> {
                    payload.reqSnapshotPoint("center")
                    if (payload.reqFiniteDouble("radius") <= 0 || payload.reqFiniteDouble("width") <= 0) throw invalid("circle")
                }
                "arc" -> {
                    payload.reqSnapshotPoint("center")
                    if (payload.reqFiniteDouble("radius") <= 0 || payload.reqFiniteDouble("width") <= 0) throw invalid("arc")
                    val sweep = payload.reqFiniteDouble("sweep")
                    payload.reqFiniteDouble("start")
                    if (kotlin.math.abs(sweep) > 360) throw invalid("arc sweep")
                }
                "text" -> {
                    payload.reqSnapshotString("_0", 1_048_576)
                    payload.reqSnapshotPoint("position")
                    if (payload.reqFiniteDouble("height") <= 0) throw invalid("text height")
                    payload.reqFiniteDouble("angle")
                }
                "dimension" -> {
                    payload.reqSnapshotPoint("_0"); payload.reqSnapshotPoint("_1"); payload.reqFiniteDouble("offset")
                }
                else -> throw invalid("graphic kind")
            }
        }
    }

    private fun validatePoints(array: JsonArray, min: Int) {
        if (array.size < min || array.size > 200_000) throw invalid("points count")
        array.forEach { el ->
            val obj = el as? JsonObject ?: throw invalid("point")
            obj.requireOnlyKeys(setOf("x", "y"), "point")
            val x = obj.reqFiniteDouble("x")
            val y = obj.reqFiniteDouble("y")
            if (kotlin.math.abs(x) > 100_000 || kotlin.math.abs(y) > 100_000) throw invalid("point range")
        }
    }

    private fun JsonObject.reqSnapshotPoint(key: String): Pair<Double, Double> {
        val obj = this[key] as? JsonObject ?: throw invalid("point $key")
        obj.requireOnlyKeys(setOf("x", "y"), "point")
        return obj.reqFiniteDouble("x") to obj.reqFiniteDouble("y")
    }

    private fun JsonObject.reqSnapshotPoints(key: String, min: Int) = validatePoints(reqSnapshotArray(key, 200_000), min)

    private fun invalid(detail: String): StudioDeliveryException =
        StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, detail)

    private val PIN_TYPES = setOf(
        "input", "output", "bidirectional", "triState", "passive", "powerInput", "powerOutput",
        "openCollector", "openEmitter", "noConnect", "unspecified",
    )
    private val PAD_SHAPES = setOf("circle", "rectangle", "oval", "roundRectangle", "polygon")
    private val LABEL_SCOPES = setOf("local", "global", "hierarchical")
    private val LAYER_KINDS = setOf("copper", "dielectric", "mask", "paste", "silkscreen", "courtyard", "fabrication")
}

// ---- Snapshot-scoped strict JSON helpers (report SNAPSHOT_INVALID, never INVALID_MANIFEST) ----

private fun JsonElement.asSnapshotObject(): JsonObject =
    this as? JsonObject ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "expected object")

private fun JsonObject.requireOnlyKeys(allowed: Set<String>, label: String) {
    for (key in keys) {
        if (key !in allowed) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "$label.$key")
    }
}

private fun JsonObject.reqSnapshotString(key: String, maxChars: Int): String {
    val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    if (!p.isString || p.content.length > maxChars) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    return p.content
}

private fun JsonObject.optSnapshotString(key: String, maxChars: Int): String? {
    val el = this[key] ?: return null
    if (el is JsonNull) return null
    val p = el as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    if (!p.isString || p.content.length > maxChars) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    return p.content
}

private fun JsonObject.optStringValue(key: String): String? = (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content

private fun JsonObject.reqSnapshotUuid(key: String): String =
    StudioDeliveryNames.canonicalUuid(reqSnapshotString(key, 64))
        ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)

private fun JsonObject.optSnapshotUuid(key: String): String? =
    optSnapshotString(key, 64)?.let {
        StudioDeliveryNames.canonicalUuid(it) ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    }

private fun JsonObject.reqSnapshotInt(key: String): Int {
    val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    return p.intOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
}

private fun JsonObject.reqSnapshotLong(key: String): Long {
    val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    return p.longOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
}

private fun JsonObject.optSnapshotLong(key: String): Long? {
    val el = this[key] ?: return null
    if (el is JsonNull) return null
    val p = el as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    return p.longOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
}

private fun JsonObject.optSnapshotDouble(key: String): Double? {
    val el = this[key] ?: return null
    if (el is JsonNull) return null
    return reqFiniteDouble(key)
}

private fun JsonObject.reqFiniteDouble(key: String): Double {
    val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    val value = p.doubleOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    if (!value.isFinite() || kotlin.math.abs(value) > 1_000_000_000_000.0) {
        throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    }
    return value
}

private fun JsonObject.reqAppleDate(key: String) {
    // Foundation's default `.deferredToDate` encodes `Date` as finite seconds since 2001-01-01 UTC.
    reqFiniteDouble(key)
}

private fun JsonObject.reqSnapshotBool(key: String): Boolean {
    val p = this[key] as? JsonPrimitive ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    if (p.isString) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    return p.booleanOrNull ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
}

private fun JsonObject.reqSnapshotObj(key: String): JsonObject =
    this[key] as? JsonObject ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)

private fun JsonObject.optSnapshotObj(key: String): JsonObject? {
    val el = this[key] ?: return null
    if (el is JsonNull) return null
    return el as? JsonObject ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
}

private fun JsonObject.reqSnapshotArray(key: String, maxItems: Int): JsonArray {
    val arr = this[key] as? JsonArray ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    if (arr.size > maxItems) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, key)
    return arr
}

private fun JsonObject.optSnapshotArray(key: String, maxItems: Int): JsonArray? {
    val el = this[key] ?: return null
    if (el is JsonNull) return null
    val arr = el as? JsonArray ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, key)
    if (arr.size > maxItems) throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_TOO_LARGE, key)
    return arr
}
