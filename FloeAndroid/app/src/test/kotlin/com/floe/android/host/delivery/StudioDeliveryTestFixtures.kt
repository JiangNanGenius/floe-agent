// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.ByteArrayOutputStream
import java.io.File
import java.time.Instant
import java.util.UUID
import java.util.zip.DeflaterOutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** Deterministic JVM fixtures matching the iPadOS 436 delivery/snapshot formats. */
internal object StudioDeliveryTestFixtures {
    fun projectId(): String = UUID.randomUUID().toString()

    fun revision(seed: String): String = with(StudioDeliveryZip) { seed.toByteArray().sha256Hex() }

    fun sha(bytes: ByteArray): String = with(StudioDeliveryZip) { bytes.sha256Hex() }

    fun sampleFiles(area: StudioDeliveryArea, draft: Boolean = false, marker: String = "v1"): List<Pair<String, ByteArray>> {
        val prefix = if (draft) "Draft-" else ""
        return when (area) {
            StudioDeliveryArea.CAD -> listOf(
                "${prefix}Model.stl" to "solid $marker\nendsolid $marker\n".toByteArray(),
                "${prefix}Drawing-1.dxf" to "0\nSECTION\n2\nENTITIES\n0\nENDSEC\n0\nEOF\n$marker\n".toByteArray(),
            )
            StudioDeliveryArea.PRINT -> listOf(
                "${prefix}Plate-1.gcode" to "; $marker\nG28\nG1 X10 Y10 E1.2\n".toByteArray(),
                "${prefix}Plates.json" to """{"draft":$draft,"plates":[{"name":"Plate 1","status":"current","filamentMM":1200}]}""".toByteArray(),
            )
            StudioDeliveryArea.CAM -> listOf(
                "${prefix}CAM-Review.json" to """{"study":"$marker","validity":"ok"}""".toByteArray(),
                "${prefix}CAM-Review.md" to "# CAM Review $marker\n".toByteArray(),
                "${prefix}Toolpath.json" to """{"points":[[0,0,0],[10,0,-2]]}""".toByteArray(),
                "${prefix}Toolpath.nc" to "G21 G90\n($marker)\nG0 Z5\nM30\n".toByteArray(),
            )
            StudioDeliveryArea.PCB -> listOf(
                "${prefix}Copper-L1.gbr" to "G04 $marker*\n%FSLAX46Y46*%\nM02*\n".toByteArray(),
                "${prefix}Outline.gbr" to "G04 Outline*\nM02*\n".toByteArray(),
                "${prefix}Drill-PTH.drl" to "M48\n; $marker\nM30\n".toByteArray(),
                "${prefix}Gerber-manifest.json" to """{"output":"gerber"}""".toByteArray(),
                "${prefix}BOM.csv" to "\"Reference\",\"Value\"\n\"R1\",\"10k $marker\"\n".toByteArray(),
                "${prefix}Positions.csv" to "\"Reference\",\"X_mm\"\n\"R1\",\"5.0\"\n".toByteArray(),
            )
            StudioDeliveryArea.UNKNOWN -> error("no sample for UNKNOWN")
        }
    }

    /**
     * Builds a valid PDF 1.4 with exact xref offsets. English uses WinAnsi
     * literal strings; Chinese uses a 2-byte CID font + FlateDecode ToUnicode
     * CMap (`bfchar`), exercising the same decoding path as CoreGraphics.
     */
    fun buildPdf(
        revision: String,
        projectId: String,
        draft: Boolean,
        language: String,
        pages: Int = 1,
        extraLines: List<String> = emptyList(),
    ): ByteArray {
        val chinese = language == "zh-Hans"
        val marker = if (chinese) {
            if (draft) "草稿" else "成品"
        } else {
            if (draft) "Draft · Not for production" else "Final"
        }
        val objects = ArrayList<ByteArray>()
        fun add(body: String): Int {
            objects += body.toByteArray(Charsets.ISO_8859_1)
            return objects.size
        }
        fun addStream(dict: String, raw: ByteArray): Int {
            val prefix = (dict.dropLast(2) + " /Length ${raw.size} >>\nstream\n").toByteArray(Charsets.ISO_8859_1)
            val suffix = "\nendstream".toByteArray(Charsets.ISO_8859_1)
            objects += prefix + raw + suffix
            return objects.size
        }

        add("<< /Type /Catalog /Pages 2 0 R >>") // 1
        val pageIds = (1..pages).map { 3 + (it - 1) * 2 }
        val fontBase = 3 + pages * 2
        add("<< /Type /Pages /Kids [${pageIds.joinToString(" ") { "$it 0 R" }}] /Count $pages >>") // 2
        for (pageIndex in 0 until pages) {
            val contentId = pageIds[pageIndex] + 1
            val lines = if (pageIndex == 0) {
                listOf(
                    "Delivery Review Report",
                    "Project ID: $projectId",
                    "Source revision: $revision",
                    marker,
                ) + extraLines
            } else {
                listOf("Page ${pageIndex + 1}", "Revision $revision")
            }
            val content = if (chinese) {
                // <0001> = marker ("草稿" or "成品"); ASCII lines use 1-byte WinAnsi font F2.
                val sb = StringBuilder("BT /F2 11 Tf 42 780 Td (${pdfEscape(lines[0])}) Tj ")
                lines.drop(1).forEach { line ->
                    if (line == marker) {
                        sb.append("0 -22 Td /F1 14 Tf <0001> Tj /F2 11 Tf ")
                    } else {
                        sb.append("0 -18 Td (${pdfEscape(line)}) Tj ")
                    }
                }
                sb.append("ET").toString()
            } else {
                buildString {
                    append("BT /F1 11 Tf 42 780 Td ")
                    lines.forEachIndexed { index, line ->
                        if (index > 0) append("0 -18 Td ")
                        append("(${pdfEscape(line)}) Tj ")
                    }
                    append("ET")
                }
            }
            val compressed = deflate(content.toByteArray(Charsets.ISO_8859_1))
            val fontResource = if (chinese) "<< /F1 $fontBase 0 R /F2 ${fontBase + 4} 0 R >>" else "<< /F1 $fontBase 0 R >>"
            add(
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595.2 841.8] " +
                    "/Resources << /Font $fontResource >> /Contents $contentId 0 R >>",
            )
            addStream("<< /Filter /FlateDecode >>", compressed)
        }

        if (chinese) {
            val cmap = buildString {
                append("/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n")
                append("/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n")
                append("1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n")
                append("1 beginbfchar\n<0001> <${marker.toByteArray(Charsets.UTF_16BE).joinToString("") { "%02X".format(it) }}>\nendbfchar\n")
                append("endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend")
            }
            val cmapStream = deflate(cmap.toByteArray(Charsets.ISO_8859_1))
            add("<< /Type /Font /Subtype /Type0 /BaseFont /FloeCJK /Encoding /Identity-H /DescendantFonts [${fontBase + 2} 0 R] /ToUnicode ${fontBase + 1} 0 R >>")
            addStream("<< /Filter /FlateDecode >>", cmapStream)
            add("<< /Type /Font /Subtype /CIDFontType2 /BaseFont /FloeCJK /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor ${fontBase + 3} 0 R /DW 1000 >>")
            add("<< /Type /FontDescriptor /FontName /FloeCJK /Flags 4 /FontBBox [0 -200 1000 900] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>")
            add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
        } else {
            add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
        }

        val out = ByteArrayOutputStream()
        fun writeAscii(text: String) = out.write(text.toByteArray(Charsets.ISO_8859_1))
        writeAscii("%PDF-1.4\n%âãÏÓ\n")
        val offsets = IntArray(objects.size + 1)
        objects.forEachIndexed { index, bytes ->
            offsets[index + 1] = out.size()
            writeAscii("${index + 1} 0 obj\n")
            out.write(bytes)
            writeAscii("\nendobj\n")
        }
        val xrefPos = out.size()
        writeAscii("xref\n0 ${objects.size + 1}\n")
        writeAscii("0000000000 65535 f \n")
        for (id in 1..objects.size) {
            writeAscii("%010d 00000 n \n".format(offsets[id]))
        }
        writeAscii("trailer\n<< /Size ${objects.size + 1} /Root 1 0 R >>\nstartxref\n$xrefPos\n%%EOF\n")
        return out.toByteArray()
    }

    private fun pdfEscape(text: String): String =
        text.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")

    private fun deflate(bytes: ByteArray): ByteArray {
        val out = ByteArrayOutputStream()
        DeflaterOutputStream(out).use { it.write(bytes) }
        return out.toByteArray()
    }

    fun buildManifest(
        title: String,
        projectId: String,
        revision: String,
        draft: Boolean,
        files: List<Pair<String, ByteArray>>,
        pdf: ByteArray,
        language: String = "en",
        findings: List<StudioDeliveryFinding> = emptyList(),
        repairs: List<String> = emptyList(),
        pages: Int = 1,
    ): StudioDeliveryManifest {
        val entries = files.map { (name, bytes) ->
            StudioDeliveryFileEntry(name, "files/$name", bytes.size.toLong(), sha(bytes))
        }
        val blockers = findings.count { it.severity == StudioDeliverySeverity.BLOCKER }
        return StudioDeliveryManifest(
            schema = 1,
            title = title,
            projectId = projectId,
            revision = revision,
            draft = draft,
            createdAt = Instant.ofEpochMilli(1_760_000_000_000L).toString(),
            language = language,
            files = entries,
            fileCount = entries.size,
            totalFileBytes = entries.sumOf { it.bytes },
            report = StudioDeliveryReportSummary(
                file = "Report.pdf",
                bytes = pdf.size.toLong(),
                sha256 = sha(pdf),
                pages = pages,
                blockers = blockers,
                warnings = findings.size - blockers,
                repairs = repairs.size,
            ),
            findings = findings,
            repairs = repairs,
        )
    }

    fun buildDeliveryZip(
        target: File,
        manifest: StudioDeliveryManifest,
        pdf: ByteArray,
        files: List<Pair<String, ByteArray>>,
        extraEntries: Map<String, ByteArray> = emptyMap(),
        stored: Boolean = false,
    ): File {
        ZipOutputStream(target.outputStream()).use { zip ->
            if (stored) zip.setMethod(ZipOutputStream.STORED)
            fun put(name: String, bytes: ByteArray) {
                val entry = ZipEntry(name)
                if (stored) {
                    entry.method = ZipEntry.STORED
                    entry.size = bytes.size.toLong()
                    entry.compressedSize = bytes.size.toLong()
                    entry.crc = java.util.zip.CRC32().apply { update(bytes) }.value
                }
                zip.putNextEntry(entry)
                zip.write(bytes)
                zip.closeEntry()
            }
            put("manifest.json", StudioDeliveryJson.encodeManifest(manifest).toString().toByteArray(Charsets.UTF_8))
            put("Report.pdf", pdf)
            for ((name, bytes) in files) put("files/$name", bytes)
            for ((name, bytes) in extraEntries) put(name, bytes)
        }
        return target
    }

    fun buildFloework(
        target: File,
        sourceId: String,
        title: String,
        kind: String = "cad3D",
        entries: Map<String, ByteArray>,
    ): File {
        val header = buildJsonObject {
            put("schema", 1)
            put("kind", kind)
            put("sourceID", sourceId)
            put("contentID", projectId())
            put("title", title)
        }.toString().toByteArray(Charsets.UTF_8)
        ZipOutputStream(target.outputStream()).use { zip ->
            fun put(name: String, bytes: ByteArray) {
                zip.putNextEntry(ZipEntry(name))
                zip.write(bytes)
                zip.closeEntry()
            }
            put("Project.json", header)
            val directories = mutableSetOf("Content")
            zip.putNextEntry(ZipEntry("Content/"))
            zip.closeEntry()
            for ((path, bytes) in entries) {
                val full = "Content/$path"
                val parent = full.substringBeforeLast('/', "")
                if (parent.isNotEmpty() && directories.add(parent)) {
                    zip.putNextEntry(ZipEntry("$parent/"))
                    zip.closeEntry()
                }
                put(full, bytes)
            }
        }
        return target
    }

    fun cadMeshBytes(distance: Double): ByteArray = "mesh-for-distance-$distance".toByteArray()

    fun cadDocumentJson(distance: Double, wall: Double?): ByteArray {
        val variables = if (wall == null) {
            "[]"
        } else {
            """[{"variableID":"11111111-1111-1111-1111-111111111111","orderIndex":0,"name":"wall","expression":"$wall","value":$wall}]"""
        }
        val meshSha = sha(cadMeshBytes(distance))
        return """
            {
              "variables": $variables,
              "features": [
                {"featureID":"22222222-2222-2222-2222-222222222222","orderIndex":0,"name":"Extrude","suppressed":false,
                 "kind":{"extrude":{"kind":"extrude","distance":$distance,"symmetric":false}}}
              ],
              "bodies": [
                {"bodyID":"33333333-3333-3333-3333-333333333333","name":"Body","isHidden":false,
                 "meshBlob":"blobs/body.mesh","meshSHA256":"$meshSha"}
              ],
              "sketches": [], "planes": [], "axes": [], "images": [], "symbols": []
            }
        """.trimIndent().toByteArray()
    }

    /** Complete verified `Document.floecad/` entries for a `.floework` fixture. */
    fun cadPackageEntries(
        distance: Double,
        wall: Double?,
        storeRevision: Int = 1,
        extraBlobs: Map<String, ByteArray> = emptyMap(),
    ): Map<String, ByteArray> {
        val doc = cadDocumentJson(distance, wall)
        val blobs = mapOf("blobs/body.mesh" to cadMeshBytes(distance)) + extraBlobs
        return mapOf(
            "Document.floecad/document.json" to doc,
            "Document.floecad/manifest.json" to cadManifestJson(doc, blobs, storeRevision),
        ) + blobs.mapKeys { "Document.floecad/" + it.key }
    }

    fun camDraftJson(depth: Double, feed: Double): ByteArray = """
        {
          "name": "Bracket CAM",
          "stock": {"radiusMM": 12, "zMaxMM": 40},
          "cam": {
            "tools": [{"id":"mill","name":"End mill","kind":"flatEndMill","diameterMM":2,"cuttingLengthMM":8}],
            "operations": [{"id":"op-1","name":"Pocket","strategy":"pocket","toolID":"mill","depthMM":$depth,"feedMMPerMinute":$feed}]
          }
        }
    """.trimIndent().toByteArray()

    fun printJson(layerHeight: Double, projectId: String = "11111111-2222-3333-4444-555555555555", revision: Long = 1): ByteArray = """
        {"projectID":"$projectId","revision":$revision,"layerHeight":$layerHeight,"preset":"genericMarlinPLA","processSettings":{"nozzleTemperature":210}}
    """.trimIndent().toByteArray()

    /**
     * Builds `Document.floecad/manifest.json` using `FileCADDocumentStore`'s
     * exact `contentSHA256` formula over `document.json` + sorted blobs.
     */
    fun cadManifestJson(
        documentBytes: ByteArray,
        blobs: Map<String, ByteArray>,
        revision: Int = 1,
        thumbnail: ByteArray? = null,
    ): ByteArray {
        val hasher = java.security.MessageDigest.getInstance("SHA-256")
        hasher.update(documentBytes)
        for ((path, bytes) in blobs.entries.sortedBy { it.key }) {
            if (path == "blobs/thumbnail.img") continue
            hasher.update(path.toByteArray(Charsets.UTF_8))
            hasher.update(sha(bytes).toByteArray(Charsets.UTF_8))
        }
        if (thumbnail != null) hasher.update(sha(thumbnail).toByteArray(Charsets.UTF_8))
        val contentSha = with(StudioDeliveryZip) { hasher.digest().toHex() }
        return buildJsonObject {
            put("schemaVersion", 1)
            put("revision", revision)
            put("name", "Fixture")
            put("createdAt", 819_514_143.5)
            put("modifiedAt", 819_514_143.5)
            put("unit", "mm")
            put("tolerance", 0.001)
            put("contentSHA256", contentSha)
            if (thumbnail != null) put("thumbnailSHA256", sha(thumbnail))
            put("appBuild", "437")
            put("counts", buildJsonObject {})
        }.toString().toByteArray(Charsets.UTF_8)
    }

    fun cadContentSha256(documentBytes: ByteArray, blobs: Map<String, ByteArray>, thumbnail: ByteArray? = null): String {
        val manifest = StudioDeliveryJson.parseSnapshotObject(cadManifestJson(documentBytes, blobs, 1, thumbnail))
        return manifest["contentSHA256"]!!.toString().trim('"')
    }

    /**
     * Real iPadOS v1.9.9 `EDAExchange` v1 envelope encoded with Swift sorted-key
     * JSON (uppercase UUIDs, escaped slashes, Apple reference-date seconds).
     */
    fun buildEdaEnvelope(
        projectId: String,
        title: String = "Power Board",
        revision: Long = 1,
        resistorValue: String = "10k",
        vias: Int = 0,
        embedModel: Boolean = false,
        includeMissingModel: Boolean = false,
    ): ByteArray {
        val symbolId = "aaaaaaaa-0000-4000-8000-000000000002"
        val footprintId = "aaaaaaaa-0000-4000-8000-000000000003"
        val componentId = "aaaaaaaa-0000-4000-8000-000000000004"
        val boardId = "aaaaaaaa-0000-4000-8000-000000000005"
        val sheetId = "aaaaaaaa-0000-4000-8000-000000000001"
        val modelBytes = "ISO-10303-21;\nHEADER;\nENDSEC;\nEND-ISO-10303-21;\n".toByteArray()
        val refs = buildJsonArray {
            if (embedModel || includeMissingModel) {
                add(buildJsonObject {
                    put("modelID", "model:kicad-packages3d:Resistor_SMD.3dshapes/R_0603_1608Metric.step")
                    put("sourceID", "kicad-packages3d")
                    put("sourcePath", "Resistor_SMD.3dshapes/R_0603_1608Metric.step")
                    put("fileName", "R_0603_1608Metric.step")
                    put("format", "step")
                    put("repository", "https://gitlab.com/kicad/libraries/kicad-packages3D")
                    put("revision", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
                    put("gitBlobSHA1", StudioDeliveryEda.gitBlobSha1(modelBytes))
                    put("sha256", sha(modelBytes))
                    put("byteCount", modelBytes.size)
                    put("licenseSourceID", "kicad-footprints")
                    put("licenseAttribution", "KiCad library contributors")
                })
            }
            if (includeMissingModel) {
                add(buildJsonObject {
                    put("modelID", "model:kicad-packages3d:Capacitor_SMD.3dshapes/C_0603_1608Metric.wrl")
                    put("sourceID", "kicad-packages3d")
                    put("sourcePath", "Capacitor_SMD.3dshapes/C_0603_1608Metric.wrl")
                    put("fileName", "C_0603_1608Metric.wrl")
                    put("format", "wrl")
                    put("gitBlobSHA1", "cccccccccccccccccccccccccccccccccccccccc")
                    put("sha256", "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd")
                    put("byteCount", 1234)
                })
            }
        }
        val projectObj = buildJsonObject {
            put("schemaVersion", 1)
            put("id", projectId.uppercase())
            put("title", title)
            put("revision", revision)
            put("createdAt", 819_514_143.5)
            put("modifiedAt", 819_514_143.5 + revision)
            put("sheets", buildJsonArray {
                add(buildJsonObject {
                    put("id", sheetId.uppercase())
                    put("name", "Main")
                    put("symbols", buildJsonArray {
                        add(buildJsonObject {
                            put("id", "aaaaaaaa-0000-4000-8000-000000000006".uppercase())
                            put("componentID", componentId.uppercase())
                            put("unit", 1)
                            put("position", buildJsonObject { put("x", 20); put("y", 20) })
                            put("angle", 0)
                            put("mirrored", false)
                        })
                    })
                    put("wires", buildJsonArray {})
                    put("junctions", buildJsonArray {})
                    put("labels", buildJsonArray {})
                    put("noConnects", buildJsonArray {})
                    put("buses", buildJsonArray {})
                    put("children", buildJsonArray {})
                    put("graphics", buildJsonArray {})
                })
            })
            put("components", buildJsonArray {
                add(buildJsonObject {
                    put("id", componentId.uppercase())
                    put("symbolID", symbolId.uppercase())
                    put("footprintID", footprintId.uppercase())
                    put("reference", "R1")
                    put("value", resistorValue)
                    put("fields", buildJsonObject {})
                    put("excludedVariants", buildJsonArray {})
                })
            })
            put("symbols", buildJsonArray {
                add(buildJsonObject {
                    put("id", symbolId.uppercase())
                    put("name", "R")
                    put("referencePrefix", "R")
                    put("pins", buildJsonArray {
                        add(buildJsonObject {
                            put("id", "aaaaaaaa-0000-4000-8000-000000000009".uppercase())
                            put("number", "1"); put("name", "")
                            put("position", buildJsonObject { put("x", -5.08); put("y", 0) })
                            put("type", "passive"); put("unit", 1)
                        })
                        add(buildJsonObject {
                            put("id", "aaaaaaaa-0000-4000-8000-00000000000A".uppercase())
                            put("number", "2"); put("name", "")
                            put("position", buildJsonObject { put("x", 5.08); put("y", 0) })
                            put("type", "passive"); put("unit", 1)
                        })
                    })
                    put("graphics", buildJsonArray {})
                    put("fields", buildJsonObject {})
                })
            })
            put("footprints", buildJsonArray {
                add(buildJsonObject {
                    put("id", footprintId.uppercase())
                    put("name", "R_0603")
                    put("pads", buildJsonArray {
                        add(buildJsonObject {
                            put("id", "aaaaaaaa-0000-4000-8000-000000000008".uppercase())
                            put("number", "1")
                            put("position", buildJsonObject { put("x", -0.8); put("y", 0) })
                            put("size", buildJsonObject { put("x", 0.8); put("y", 0.9) })
                            put("angle", 0); put("shape", "rectangle")
                            put("layers", buildJsonArray { add(JsonPrimitive("F.Cu")); add(JsonPrimitive("F.Mask")) })
                        })
                    })
                    put("graphics", buildJsonArray {})
                    put("fields", buildJsonObject {})
                    if (embedModel || includeMissingModel) put("modelReferences", refs)
                })
            })
            put("boards", buildJsonArray {
                add(buildJsonObject {
                    put("id", boardId.uppercase())
                    put("name", "Main")
                    put("layers", buildJsonArray {
                        add(buildJsonObject { put("id", "F.Cu"); put("kind", "copper"); put("thickness", 0.035); put("material", "") })
                        add(buildJsonObject { put("id", "core"); put("kind", "dielectric"); put("thickness", 1.53); put("material", "FR4") })
                        add(buildJsonObject { put("id", "B.Cu"); put("kind", "copper"); put("thickness", 0.035); put("material", "") })
                    })
                    put("outline", buildJsonArray {
                        add(buildJsonObject { put("x", 0); put("y", 0) })
                        add(buildJsonObject { put("x", 100); put("y", 0) })
                        add(buildJsonObject { put("x", 100); put("y", 80) })
                        add(buildJsonObject { put("x", 0); put("y", 80) })
                    })
                    put("cutouts", buildJsonArray {})
                    put("holes", buildJsonArray {})
                    put("footprints", buildJsonArray {
                        add(buildJsonObject {
                            put("id", "aaaaaaaa-0000-4000-8000-000000000007".uppercase())
                            put("definitionID", footprintId.uppercase())
                            put("componentID", componentId.uppercase())
                            put("reference", "R1"); put("value", resistorValue)
                            put("position", buildJsonObject { put("x", 30); put("y", 30) })
                            put("angle", 0); put("side", "F.Cu")
                            put("padNets", buildJsonObject {}); put("locked", false)
                        })
                    })
                    put("tracks", buildJsonArray {})
                    put("vias", buildJsonArray {
                        repeat(vias) { index ->
                            add(buildJsonObject {
                                put("id", "bbbbbbbb-0000-4000-8000-${index.toString().padStart(12, '0')}".uppercase())
                                put("netID", "GND")
                                put("position", buildJsonObject { put("x", 5 + index); put("y", 5) })
                                put("diameter", 0.6); put("drill", 0.3)
                                put("startLayer", "F.Cu"); put("endLayer", "B.Cu")
                            })
                        }
                    })
                    put("zones", buildJsonArray {})
                    put("keepouts", buildJsonArray {})
                    put("graphics", buildJsonArray {})
                    put("netClasses", buildJsonArray {
                        add(buildJsonObject {
                            put("id", "aaaaaaaa-0000-4000-8000-00000000000B".uppercase())
                            put("name", "Default"); put("netNames", buildJsonArray {})
                            put("clearance", 0.2); put("trackWidth", 0.25)
                            put("viaDiameter", 0.6); put("viaDrill", 0.3); put("differentialGap", 0.2)
                        })
                    })
                    put("boardEdgeClearance", 0.25)
                })
            })
            put("simulations", buildJsonArray {})
            put("variants", buildJsonArray { add(JsonPrimitive("Default")) })
            put("preservedSource", buildJsonObject {})
        }
        val envelope = buildJsonObject {
            if (embedModel) {
                put("assets", buildJsonArray {
                    add(buildJsonObject {
                        put("sha256", sha(modelBytes))
                        put("gitBlobSHA1", StudioDeliveryEda.gitBlobSha1(modelBytes))
                        put("byteCount", modelBytes.size)
                        put("fileName", "R_0603_1608Metric.step")
                        put("format", "step")
                        put("sourcePath", "Resistor_SMD.3dshapes/R_0603_1608Metric.step")
                        put("repository", "https://gitlab.com/kicad/libraries/kicad-packages3D")
                        put("revision", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
                        put("modelID", "model:kicad-packages3d:Resistor_SMD.3dshapes/R_0603_1608Metric.step")
                        put("sourceID", "kicad-packages3d")
                        put("licenseID", "CC-BY-SA-4.0")
                        put("licenseAttribution", "KiCad library contributors")
                        put("licenseURL", "https://www.kicad.org/libraries/license/")
                        put("data", java.util.Base64.getEncoder().encodeToString(modelBytes))
                    })
                })
            }
            put("format", JsonPrimitive("org.floe.electronics.project"))
            put("project", projectObj)
            put("version", JsonPrimitive(1))
        }
        return StudioDeliveryEda.encodeSwiftSortedJson(envelope).toByteArray(Charsets.UTF_8)
    }

    fun edaProjectSha256(envelopeBytes: ByteArray): String {
        val raw = StudioDeliveryEda.extractRawMember(envelopeBytes, "project")!!
        return sha(raw)
    }

    fun pcbProductionJson(
        projectId: String,
        edaRevision: Long,
        sourceSha256: String,
        draft: Boolean,
        boardId: String = "aaaaaaaa-0000-4000-8000-000000000005",
        variant: String = "Default",
    ): ByteArray = buildJsonObject {
        put("format", "org.floe.electronics.delivery")
        put("version", 1)
        put("draft", draft)
        put("projectID", projectId.uppercase())
        put("revision", edaRevision)
        put("sourceSHA256", sourceSha256)
        put("boardID", boardId.uppercase())
        put("boardName", "Main")
        put("variant", variant)
        put("ercIssueCount", 0)
        put("ercErrorCount", 0)
        put("files", buildJsonArray {})
        put("skipped", buildJsonArray {})
        put("limitations", buildJsonArray {})
    }.toString().toByteArray(Charsets.UTF_8)

    /** Writes an iPadOS 436 `StudioDeliveries/<project>/<batch>` folder. */
    fun buildIpadBatchFolder(
        folder: File,
        zipFile: File,
        manifest: StudioDeliveryManifest,
        files: List<Pair<String, ByteArray>>,
        area: StudioDeliveryArea,
        draft: Boolean,
        snapshotFile: File?,
        snapshotKind: String? = null,
        pinned: Boolean = false,
        note: String? = null,
        snapshotIssue: String? = null,
    ): File {
        folder.mkdirs()
        val batchId = UUID.fromString(folder.name).toString()
        val fileMembers = files.map { (name, bytes) ->
            File(folder, "files/$name").apply { parentFile?.mkdirs(); writeBytes(bytes) }
            buildJsonObject {
                put("kind", "file")
                put("name", name)
                put("bytes", bytes.size)
                put("sha256", sha(bytes))
            }
        }
        val members = mutableListOf<JsonObject>()
        if (snapshotFile == null || !draft || files.isNotEmpty()) {
            File(folder, "package").mkdirs()
            File(folder, "package/${zipFile.name}").writeBytes(zipFile.readBytes())
            File(folder, "package/Report.pdf").writeBytes(File(folder, "package/${zipFile.name}").let {
                // Report.pdf extracted from the ZIP for iPad batch layout.
                java.util.zip.ZipFile(zipFile).use { zf ->
                    zf.getInputStream(zf.getEntry("Report.pdf")).readBytes()
                }
            })
            members += buildJsonObject {
                put("kind", "archive")
                put("name", zipFile.name)
                put("bytes", zipFile.length())
                put("sha256", sha(zipFile.readBytes()))
            }
            members += buildJsonObject {
                put("kind", "report")
                put("name", "Report.pdf")
                put("bytes", manifest.report.bytes)
                put("sha256", manifest.report.sha256)
            }
            members += fileMembers
        }
        val snapshotJson = snapshotFile?.let { snap ->
            val format = snap.extension.lowercase()
            val bytes = snap.readBytes()
            File(folder, "snapshot/Source.$format").apply { parentFile?.mkdirs(); writeBytes(bytes) }
            val realSavedRevision = when (format) {
                "floeeda" -> edaProjectSha256(bytes)
                "floework" -> {
                    val info = StudioDeliverySnapshotCodec.inspectPortable(snap, null).revision
                    val cad = info.cadContentSha256 ?: sha(bytes)
                    if (info.printRevision != null) "$cad:print:${info.printRevision}" else cad
                }
                else -> manifest.revision
            }
            buildJsonObject {
                put("name", "Source.$format")
                put("format", format)
                put("kind", snapshotKind ?: if (format == "floeeda") "electronics" else "cad3D")
                put("bytes", bytes.size)
                put("sha256", sha(bytes))
                put("projectID", manifest.projectId)
                put("sourceID", manifest.projectId)
                put("savedRevision", realSavedRevision)
                put("includesUnsaved", true)
            }
        }
        val receipt = buildJsonObject {
            put("id", batchId)
            put("date", Instant.ofEpochMilli(1_760_000_100_000L).toString())
            put("review", buildJsonObject {
                put("request", buildJsonObject {
                    put("projectID", manifest.projectId)
                    put("area", area.wire)
                })
                put("revision", manifest.revision)
                put("findings", StudioDeliveryJson.encodeManifest(manifest)["findings"]!!)
                put("repairs", buildJsonArray { manifest.repairs.forEach { add(kotlinx.serialization.json.JsonPrimitive(it)) } })
            })
            put("draft", draft)
            put("members", buildJsonArray { members.forEach { add(it) } })
            if (pinned) put("pinned", true)
            note?.let { put("note", it) }
            snapshotJson?.let { put("snapshot", it) }
            snapshotIssue?.let { put("snapshotIssue", it) }
        }
        File(folder, "receipt.json").writeText(receipt.toString())
        return folder
    }
}
