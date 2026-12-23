// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.update

import java.io.IOException
import java.io.File
import java.security.MessageDigest
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** A source can transport checked bytes. It never supplies a version or its own digest. */
internal object UpdateRoutes {
    data class Route(val url: String, val source: UpdateDownloadSource, val alias: Boolean = false)

    private fun candidates(asset: ReleaseAsset, preferred: UpdateDownloadSource, bytes: Boolean): List<Route> {
        val primary = Route(asset.downloadUrl, UpdateDownloadSource.GITHUB)
        val official = listOfNotNull(primary, OfficialAssetRoute.validatedApiUrl(asset.apiUrl)?.let {
            Route(it, UpdateDownloadSource.GITHUB, alias = true)
        })
        if (!bytes) return official
        // assetUrl only accepts our exact public, versioned package URLs.
        val mirrors = listOf(UpdateDownloadSource.GH_PROXY, UpdateDownloadSource.GHFAST).mapNotNull {
            try { Route(it.assetUrl(asset.downloadUrl), it) } catch (_: IOException) { null }
        }
        return (official + mirrors).sortedBy { it.source != preferred }.distinctBy { it.url }
    }

    /** Encompass the response body and integrity checks, not just the HTTP handshake. */
    suspend fun <T> transfer(
        asset: ReleaseAsset,
        preferred: UpdateDownloadSource = UpdateDownloadSource.GITHUB,
        bytes: Boolean = false,
        resumeApi: Boolean = false,
        attempt: suspend (Route) -> T,
    ): T {
        var failure: IOException? = null
        val routes = candidates(asset, preferred, bytes)
        val aliasFirst = resumeApi && preferred == UpdateDownloadSource.GITHUB
        for (route in if (aliasFirst) routes.sortedBy { !it.alias } else routes) {
            currentCoroutineContext().ensureActive()
            try {
                return attempt(route)
            } catch (e: IOException) {
                currentCoroutineContext().ensureActive()
                if (e is DownloadStatusException && e.requiresAuthentication) throw e
                failure = e
            }
        }
        throw checkNotNull(failure)
    }

    fun checked(response: DownloadResponse, binary: Boolean, partial: Boolean = false): DownloadResponse {
        val type = response.contentType.orEmpty()
        if (response.code != 200 && !(partial && response.code == 206)) {
            runCatching { response.stream.close() }
            throw DownloadStatusException(response.code)
        }
        if (type.contains("html", true) || (binary && type.contains("json", true))) {
            runCatching { response.stream.close() }
            throw IOException("unexpected-asset-body")
        }
        return response
    }

    suspend fun checksums(
        sums: ReleaseAsset,
        target: ReleaseAsset,
        open: (Route) -> DownloadResponse,
    ): Map<String, String> {
        val trusted = target.sha256
        return try {
            transfer(sums) { route ->
                val response = checked(open(route), binary = false)
                val text = response.stream.use { input ->
                    UpdateTextReader.read(input, AndroidReleaseFeed.MAX_CHECKSUMS_BYTES) {
                        throw IOException("checksums-too-large")
                    }
                }
                if (sums.sha256 != null && digest(text.toByteArray()) != sums.sha256) {
                    throw IOException("checksum-file-mismatch")
                }
                if (text.trimStart().startsWith("<")) throw IOException("unexpected-checksum-body")
                val hashes = Sha256Sums.parse(text)
                val expected = hashes[target.name] ?: throw IOException("missing-asset-checksum")
                if (trusted != null && expected != trusted) throw IOException("unexpected-asset-checksum")
                hashes
            }
        } catch (e: IOException) {
            currentCoroutineContext().ensureActive()
            // Published GitHub API digests are authoritative for this exact asset.
            // Without the full checksum list the delta is skipped.
            if (trusted == null || e is DownloadStatusException && e.requiresAuthentication) throw e
            mapOf(target.name to trusted)
        }
    }

    private fun digest(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).toHexString()

    /** Each component attempt overwrites staging. Only the caller may commit the verified result. */
    suspend fun component(
        asset: ReleaseAsset,
        preferred: UpdateDownloadSource,
        expected: String,
        part: File,
        open: (Route) -> DownloadResponse,
        progress: (Long) -> Unit,
    ) = transfer(asset, preferred, bytes = true) { route ->
        val digest = MessageDigest.getInstance("SHA-256")
        var bytes = 0L
        val context = currentCoroutineContext()
        checked(open(route), binary = true).stream.use { input ->
            part.outputStream().use { output ->
                val buffer = ByteArray(65_536)
                while (true) {
                    context.ensureActive()
                    val count = input.read(buffer)
                    context.ensureActive()
                    if (count < 0) break
                    bytes += count
                    if (bytes > asset.sizeBytes) throw IOException("overlong-component")
                    digest.update(buffer, 0, count)
                    output.write(buffer, 0, count)
                    progress(bytes)
                }
                output.fd.sync()
            }
        }
        context.ensureActive()
        if (bytes != asset.sizeBytes || digest.digest().toHexString() != expected) {
            throw IOException("invalid-component")
        }
    }
}
