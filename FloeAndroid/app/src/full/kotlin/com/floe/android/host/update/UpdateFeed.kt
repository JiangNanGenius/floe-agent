// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.update

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.IOException
import java.io.InputStream
import java.io.FilterInputStream
import java.net.HttpURLConnection
import java.net.URI
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Public, credential-free GitHub release feed access.
 *
 * The updater reads the Releases API and, on transport failure, the repository's
 * bounded Android listing. Both routes use the same release and APK validation.
 * No token, cookie, header dump, prompt content or credential is ever read or
 * logged here; requests are anonymous and bounded.
 */
internal sealed class FeedFailure(message: String) : Exception(message) {
    class Transport(detail: String) : FeedFailure(detail)
    class RateLimited : FeedFailure("github-rate-limited")
}

internal data class FeedPage(val body: String, val nextPage: Int?)

internal interface ReleaseFeed {
    fun fetchPage(page: Int): FeedPage
}

private fun AndroidRelease.hasOfficialAssets(): Boolean {
    val root = "https://github.com/${UpdateConfig.REPOSITORY_OWNER}/${UpdateConfig.REPOSITORY_NAME}" +
        "/releases/download/$tag/"
    return (assets.values + apk + checksums).all { it.downloadUrl == root + it.name }
}

internal fun validateFeedBody(body: String, page: Int) {
    val array = runCatching { Json.parseToJsonElement(body) }.getOrNull() as? JsonArray
        ?: throw FeedFailure.Transport("invalid-feed-body")
    val tags = array.mapNotNull { ((it as? JsonObject)?.get("tag_name") as? JsonPrimitive)?.content }
    if ((page == 1 && array.isEmpty()) || tags.size != array.size) throw FeedFailure.Transport("invalid-feed-page")
    if (tags.any { it.startsWith("android/v") }) {
        val releases = AndroidReleaseFeed.parsePage(body)
        if (releases.isEmpty() || releases.any { !it.hasOfficialAssets() }) {
            throw FeedFailure.Transport("invalid-release-assets")
        }
    }
}

/** Never use a mirror as an authority. Preserve the original error on a broken fallback. */
internal fun withAndroidListing(primary: () -> FeedPage, backup: () -> String): FeedPage {
    try {
        return primary()
    } catch (first: FeedFailure) {
        val raw = try { backup() } catch (_: FeedFailure) { throw first }
        val release = AndroidReleaseFeed.parsePage(raw).singleOrNull() ?: throw first
        if (!release.hasOfficialAssets()) throw first
        return FeedPage(raw, null)
    }
}

internal class GitHubAndroidReleaseFeed(
    owner: String,
    repo: String,
    private val connectTimeoutMs: Int = 20_000,
    private val readTimeoutMs: Int = 30_000,
    private val maxPageBytes: Long = 2L * 1024L * 1024L,
    private val onConnection: (HttpURLConnection) -> Unit = {},
) : ReleaseFeed {

    private val base = "https://api.github.com/repos/$owner/$repo/releases"

    private val listing = "https://raw.githubusercontent.com/$owner/$repo/main/FloeAndroid/update-feed.json"

    override fun fetchPage(page: Int): FeedPage = withAndroidListing(
        primary = { fetch(page, false) },
        backup = { fetch(1, true).body },
    )

    private fun fetch(page: Int, backup: Boolean): FeedPage {
        if (page < 1 || page > MAX_PAGES) throw FeedFailure.Transport("page-out-of-range")
        val connection = try {
            (URI.create(if (backup) listing else "$base?per_page=30&page=$page").toURL().openConnection() as? HttpURLConnection)
        } catch (failure: IOException) {
            throw FeedFailure.Transport("connection-open-failed")
        } ?: throw FeedFailure.Transport("unsupported-connection")
        try {
            connection.requestMethod = "GET"
            connection.connectTimeout = connectTimeoutMs
            connection.readTimeout = readTimeoutMs
            connection.instanceFollowRedirects = false
            connection.useCaches = false
            connection.setRequestProperty("Accept", if (backup) "application/json" else "application/vnd.github+json")
            connection.setRequestProperty("X-GitHub-Api-Version", "2022-11-28")
            // GitHub requires a User-Agent; this identifies the app only.
            connection.setRequestProperty("User-Agent", "floe-android-update")
            onConnection(connection)
            val code = connection.responseCode
            if (code == HttpURLConnection.HTTP_FORBIDDEN || code == 429) {
                if (connection.getHeaderField("X-RateLimit-Remaining") == "0" || code == 429) {
                    throw FeedFailure.RateLimited()
                }
                throw FeedFailure.Transport("http-$code")
            }
            if (code != HttpURLConnection.HTTP_OK) throw FeedFailure.Transport("http-$code")
            if (!connection.url.toString().startsWith("https://")) {
                throw FeedFailure.Transport("redirect-left-https")
            }
            val body = connection.inputStream.use { readBounded(it, if (backup) 128L * 1024 else maxPageBytes) }
            validateFeedBody(body, page)
            val nextPage = GitHubLinkHeader.nextPage(connection.getHeaderField("Link"), MAX_PAGES)
            return FeedPage(body = body, nextPage = nextPage)
        } catch (failure: IOException) {
            throw FeedFailure.Transport("io")
        } finally {
            connection.disconnect()
        }
    }

    private fun readBounded(input: InputStream, limit: Long): String {
        return UpdateTextReader.read(input, limit) { throw FeedFailure.Transport("feed-oversized") }
    }

    companion object {
        /** Bounded pagination: 3 pages cover the current Android release history. */
        const val MAX_PAGES = 3
    }
}

internal class DownloadStatusException(val statusCode: Int) : IOException("http-$statusCode") {
    val requiresAuthentication: Boolean get() = statusCode == 401 || statusCode == 407
}

internal fun permittedAssetDestination(origin: String, destination: URI): Boolean {
    if (destination.scheme != "https" || destination.rawUserInfo != null || destination.port !in listOf(-1, 443)) {
        return false
    }
    if (origin !in setOf("github.com", "api.github.com", "gh-proxy.com", "ghfast.top")) return false
    return destination.host == origin || destination.host in setOf(
        "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com",
        "github-releases.githubusercontent.com",
    )
}


/**
 * Redirect-aware HTTPS GET for the downloadable artifacts (APK and its
 * SHA256SUMS). Resume sends `Range` plus `If-Range` so the server decides
 * whether the staged prefix still belongs to the same artifact.
 */
internal data class DownloadResponse(
    val code: Int,
    val contentLength: Long,
    val contentRangeStart: Long?,
    val contentRangeTotal: Long?,
    val etag: String?,
    val stream: InputStream,
    /** Response Content-Type; byte routes use it to refuse JSON metadata bodies. */
    val contentType: String? = null,
)

internal interface DownloadTransport {
    fun open(url: String, rangeFrom: Long?, ifRangeEtag: String?): DownloadResponse

    /** A single writer-owned request. Legacy test transports need no connection implementation. */
    fun newCall(url: String, rangeFrom: Long?, ifRangeEtag: String?): DownloadCall = object : DownloadCall {
        private val cancelled = AtomicBoolean(false)
        private val stream = AtomicReference<InputStream?>()
        override fun execute(): DownloadResponse {
            if (cancelled.get()) throw IOException("download-cancelled")
            val response = open(url, rangeFrom, ifRangeEtag)
            stream.set(response.stream)
            if (cancelled.get()) {
                response.stream.close()
                throw IOException("download-cancelled")
            }
            return response
        }
        override fun cancel() {
            cancelled.set(true)
            runCatching { stream.get()?.close() }
        }
    }
}

internal interface DownloadCall {
    fun execute(): DownloadResponse
    fun cancel()
}

internal class HttpsDownloadTransport(
    private val connectTimeoutMs: Int = 30_000,
    private val readTimeoutMs: Int = 60_000,
    private val onConnection: (HttpURLConnection) -> Unit = {},
) : DownloadTransport {

    override fun open(url: String, rangeFrom: Long?, ifRangeEtag: String?): DownloadResponse =
        newCall(url, rangeFrom, ifRangeEtag).execute()

    override fun newCall(url: String, rangeFrom: Long?, ifRangeEtag: String?): DownloadCall = object : DownloadCall {
        private val cancelled = AtomicBoolean(false)
        private val active = AtomicReference<HttpURLConnection?>()

        override fun cancel() {
            cancelled.set(true)
            runCatching { active.get()?.disconnect() }
        }

        override fun execute(): DownloadResponse {
            val endpoint = URI.create(url)
            if (!permittedAssetDestination(endpoint.host.orEmpty(), endpoint)) throw IOException("invalid-asset-host")
            if (cancelled.get()) throw IOException("download-cancelled")
            val connection = try {
                (URI.create(url).toURL().openConnection() as? HttpURLConnection)
            } catch (failure: IOException) {
                throw IOException("connection-open-failed", failure)
            } ?: throw IOException("unsupported-connection")
            active.set(connection)
            if (cancelled.get()) {
                connection.disconnect()
                throw IOException("download-cancelled")
            }
            try {
                connection.requestMethod = "GET"
                connection.connectTimeout = connectTimeoutMs
                connection.readTimeout = readTimeoutMs
                connection.instanceFollowRedirects = true
                connection.useCaches = false
                connection.setRequestProperty("Accept", "application/octet-stream")
                connection.setRequestProperty("User-Agent", "floe-android-update")
                if (rangeFrom != null && rangeFrom > 0L) {
                    connection.setRequestProperty("Range", "bytes=$rangeFrom-")
                    if (!ifRangeEtag.isNullOrEmpty()) connection.setRequestProperty("If-Range", ifRangeEtag)
                }
                onConnection(connection)
                if (cancelled.get()) throw IOException("download-cancelled")
                val code = connection.responseCode
                if (code != HttpURLConnection.HTTP_OK && code != 206) {
                    throw DownloadStatusException(code)
                }
                if (!permittedAssetDestination(endpoint.host, connection.url.toURI())) {
                    throw IOException("invalid-asset-redirect")
                }
                val contentRange = connection.getHeaderField("Content-Range")
                val (rangeStart, rangeTotal) = parseContentRange(contentRange)
                return DownloadResponse(
                    code = code,
                    contentLength = connection.getHeaderFieldLong("Content-Length", -1L),
                    contentRangeStart = rangeStart,
                    contentRangeTotal = rangeTotal,
                    etag = connection.getHeaderField("ETag"),
                    stream = object : FilterInputStream(connection.inputStream) {
                        override fun close() {
                            try { super.close() } finally { connection.disconnect() }
                        }
                    },
                    contentType = connection.contentType,
                )
            } catch (failure: IOException) {
                connection.disconnect()
                throw failure
            }
        }
    }

    /** `bytes <start>-<end>/<total>`; both numbers absent for `*` totals. */
    private fun parseContentRange(header: String?): Pair<Long?, Long?> {
        if (header.isNullOrBlank()) return null to null
        val match = CONTENT_RANGE.matchEntire(header.trim()) ?: return null to null
        val start = match.groupValues[1].toLongOrNull()
        val end = match.groupValues[2].toLongOrNull()
        val total = match.groupValues[3].toLongOrNull()
        // An unknown total cannot prove safe continuation of the staged APK.
        if (start == null || end == null || end < start || (total != null && end >= total)) return null to null
        return start to total
    }

    private companion object {
        val CONTENT_RANGE = Regex("^bytes\\s+(\\d{1,12})-(\\d{1,12})/(\\d{1,12}|\\*)$")
    }
}
