// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import java.io.File
import java.security.MessageDigest
import java.util.Base64
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull

internal data class PortableRevisionInfo(
    val cadContentSha256: String?,
    val cadStoreRevision: Int?,
    val printRevision: Long?,
)

/**
 * Verifies `Document.floecad` packages embedded in a `PortableWorkArchive`
 * (`.floework`) against `FileCADDocumentStore`'s committed identity rules:
 *
 *  `contentSHA256 = SHA256(document.json bytes
 *      + Σ sorted(blobs/<path> UTF-8 + blob SHA-256 hex UTF-8)
 *      + optional thumbnail.img SHA-256 hex UTF-8)`
 *
 * Also verifies declared body mesh/B-rep/image blob digests, inline sketch /
 * plane / axis / symbol / datum-point record digests, `Printing/print.json`
 * ownership, and the snapshot receipt's real `savedRevision` token.
 */
internal object StudioDeliveryPortable {
    private const val CAD_ROOT = "Content/Document.floecad/"
    private const val MAX_DOCUMENT_BYTES = 64L * 1024 * 1024
    private const val MAX_MANIFEST_BYTES = 256 * 1024L

    fun verify(
        file: File,
        audits: List<ZipMemberAudit>,
        snapshot: StudioDeliverySnapshot?,
        checkCancelled: () -> Unit = {},
    ): PortableRevisionInfo {
        val byPath = audits.filter { !it.isDirectory }.associateBy { it.path }
        val manifestAudit = byPath[CAD_ROOT + "manifest.json"]
        if (manifestAudit == null) {
            if (snapshot != null && snapshot.savedRevision.take(64).let { StudioDeliveryNames.isSha256(it) }) {
                throw invalid("snapshot missing Document.floecad")
            }
            return PortableRevisionInfo(null, null, null)
        }
        if (manifestAudit.uncompressedSize > MAX_MANIFEST_BYTES) throw invalid("CAD manifest too large")
        val manifest = StudioDeliveryJson.parseSnapshotObject(
            StudioDeliveryZip.readBytes(file, manifestAudit, MAX_MANIFEST_BYTES, checkCancelled),
        )
        val expectedContentSha = manifest.reqHex64("contentSHA256")
        val storeRevision = (manifest["revision"] as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull
            ?: throw invalid("CAD manifest revision")
        if (storeRevision < 0) throw invalid("CAD manifest revision")
        val thumbnailSha = (manifest["thumbnailSHA256"] as? JsonPrimitive)?.takeIf { it.isString }?.content
        if (thumbnailSha != null && !StudioDeliveryNames.isSha256(thumbnailSha)) throw invalid("thumbnailSHA256")

        val documentAudit = byPath[CAD_ROOT + "document.json"] ?: throw invalid("missing CAD document.json")
        if (documentAudit.uncompressedSize > MAX_DOCUMENT_BYTES) throw invalid("CAD document too large")
        val documentBytes = StudioDeliveryZip.readBytes(file, documentAudit, MAX_DOCUMENT_BYTES, checkCancelled)
        val document = StudioDeliveryJson.parseSnapshotObject(documentBytes)

        val blobAudits = byPath.entries
            .filter { it.key.startsWith(CAD_ROOT + "blobs/") }
            .associate { (path, audit) -> path.removePrefix(CAD_ROOT) to audit }
        val blobDigests = HashMap<String, String>()

        fun checkBlob(path: String?, digest: String?, label: String) {
            if (path == null) {
                if (digest != null) throw invalid("$label digest without blob")
                return
            }
            if (!path.startsWith("blobs/") || path.split('/').any { it == ".." || it.isEmpty() }) {
                throw invalid("$label unsafe blob path")
            }
            val audit = blobAudits[path] ?: throw invalid("$label missing blob")
            if (digest != null && !StudioDeliveryNames.isSha256(digest)) throw invalid("$label digest")
            val actual = blobDigests.getOrPut(path) { shaOf(file, audit, checkCancelled) }
            if (digest != null && actual != digest) throw invalid("$label blob digest mismatch")
        }

        document.optArray("bodies")?.forEach { el ->
            val body = el as? JsonObject ?: throw invalid("CAD body")
            checkBlob(body.optString("meshBlob"), body.optString("meshSHA256"), "body mesh")
            checkBlob(body.optString("brepBlob"), body.optString("brepSHA256"), "body B-rep")
        }
        document.optArray("images")?.forEach { el ->
            val image = el as? JsonObject ?: throw invalid("CAD image")
            checkBlob(image.optString("imageBlob"), image.optString("imageSHA256"), "image")
        }
        for (key in listOf("sketches", "planes", "axes", "symbols", "datumPoints")) {
            document.optArray(key)?.forEach { el ->
                val row = el as? JsonObject ?: throw invalid("CAD $key record")
                val declared = row.optString("sha256") ?: throw invalid("CAD $key missing sha256")
                val base64 = row.optString("data") ?: throw invalid("CAD $key missing data")
                val bytes = try {
                    Base64.getDecoder().decode(base64)
                } catch (e: IllegalArgumentException) {
                    throw invalid("CAD $key data")
                }
                if (with(StudioDeliveryZip) { bytes.sha256Hex() } != declared) throw invalid("CAD $key inline digest")
            }
        }

        val hasher = MessageDigest.getInstance("SHA-256")
        hasher.update(documentBytes)
        for ((path, audit) in blobAudits.entries.sortedBy { it.key }) {
            if (path == "blobs/thumbnail.img") continue
            checkCancelled()
            val digest = blobDigests.getOrPut(path) { shaOf(file, audit, checkCancelled) }
            hasher.update(path.toByteArray(Charsets.UTF_8))
            hasher.update(digest.toByteArray(Charsets.UTF_8))
        }
        if (thumbnailSha != null) {
            val thumbAudit = blobAudits["blobs/thumbnail.img"] ?: throw invalid("declared preview missing")
            val actual = blobDigests.getOrPut("blobs/thumbnail.img") { shaOf(file, thumbAudit, checkCancelled) }
            if (actual != thumbnailSha) throw invalid("preview digest mismatch")
            hasher.update(actual.toByteArray(Charsets.UTF_8))
        }
        val actualContentSha = with(StudioDeliveryZip) { hasher.digest().toHex() }
        if (actualContentSha != expectedContentSha) throw invalid("CAD committed content digest mismatch")

        var printRevision: Long? = null
        val printAudit = byPath["Content/Printing/print.json"]
        if (printAudit != null) {
            if (printAudit.uncompressedSize > MAX_DOCUMENT_BYTES) throw invalid("print.json too large")
            val printObj = StudioDeliveryJson.parseSnapshotObject(
                StudioDeliveryZip.readBytes(file, printAudit, MAX_DOCUMENT_BYTES, checkCancelled),
            )
            val printProject = printObj.optString("projectID")?.let { StudioDeliveryNames.canonicalUuid(it) }
            if (snapshot != null && printProject != snapshot.projectId) throw invalid("print projectID mismatch")
            printRevision = (printObj["revision"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
                ?: throw invalid("print revision")
            if (printRevision < 0) throw invalid("print revision")
        }

        if (snapshot != null) {
            val saved = snapshot.savedRevision
            val leading = saved.take(64)
            if (StudioDeliveryNames.isSha256(leading)) {
                if (leading != actualContentSha) throw invalid("snapshot savedRevision does not match CAD content")
                val suffix = saved.drop(64)
                val printMatch = Regex("^:print:(\\d+)$").matchEntire(suffix)
                    ?: Regex("^:(\\d+)--$").matchEntire(suffix)
                if (printMatch != null) {
                    val declaredPrint = printMatch.groupValues[1].toLongOrNull() ?: throw invalid("savedRevision print")
                    if (printRevision != null && printRevision != declaredPrint) throw invalid("savedRevision print mismatch")
                } else if (suffix.isNotEmpty()) {
                    throw invalid("savedRevision suffix")
                }
            }
        }

        return PortableRevisionInfo(actualContentSha, storeRevision, printRevision)
    }

    private fun shaOf(file: File, audit: ZipMemberAudit, checkCancelled: () -> Unit): String =
        StudioDeliveryZip.extract(file, audit, StudioDeliveryLimits.MAX_PACKAGE_UNCOMPRESSED_BYTES, checkCancelled) { _, _ -> }.sha256

    private fun invalid(detail: String) = StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, detail)

    private fun JsonObject.optString(key: String): String? =
        (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content

    private fun JsonObject.optArray(key: String): JsonArray? = when (val el = this[key]) {
        null, kotlinx.serialization.json.JsonNull -> null
        is JsonArray -> el
        else -> throw invalid("expected array $key")
    }

    private fun JsonObject.reqHex64(key: String): String {
        val value = optString(key) ?: throw invalid(key)
        if (!StudioDeliveryNames.isSha256(value)) throw invalid(key)
        return value
    }
}
