// SPDX-License-Identifier: MPL-2.0
package com.floe.android.linuxruntime.install

import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URI

/**
 * Seam between the installer and the network. Production uses
 * [HttpsByteFetch]; component checks inject an in-memory fake to exercise
 * digest, budget, cancellation and cache logic without any real request.
 * There is no credential or header injection anywhere on this path.
 */
interface ByteFetch {
    /** contentLength is -1 when the transport cannot know the size. */
    fun open(httpsUrl: String): FetchedStream
}

class FetchedStream(val contentLength: Long, val stream: InputStream)

class HttpsByteFetch(
    private val connectTimeoutMs: Int = 15_000,
    private val readTimeoutMs: Int = 60_000,
) : ByteFetch {

    override fun open(httpsUrl: String): FetchedStream {
        if (!httpsUrl.startsWith("https://")) {
            throw RootfsInstallException(
                InstallFailure.INVALID_CATALOG, "refusing non-HTTPS source",
            )
        }
        val connection = (URI.create(httpsUrl).toURL().openConnection() as? HttpURLConnection)
            ?: throw RootfsInstallException(
                InstallFailure.TRANSPORT_FAILED, "unsupported connection for $httpsUrl",
            )
        try {
            connection.requestMethod = "GET"
            connection.connectTimeout = connectTimeoutMs
            connection.readTimeout = readTimeoutMs
            connection.instanceFollowRedirects = true
            connection.useCaches = false
            if (httpsUrl == DEBIAN_ASSET_API) {
                connection.setRequestProperty("Accept", "application/octet-stream")
            }
            val code = connection.responseCode
            if (code != HttpURLConnection.HTTP_OK) {
                throw RootfsInstallException(
                    InstallFailure.TRANSPORT_FAILED, "HTTP $code from catalog source", httpStatus = code,
                )
            }
            // Every redirect hop must stay on HTTPS (URL's handler follows
            // same-protocol redirects only; re-check the final URL anyway).
            if (!connection.url.toString().startsWith("https://")) {
                throw RootfsInstallException(
                    InstallFailure.TRANSPORT_FAILED, "redirect left HTTPS scope",
                )
            }
            if (connection.contentType?.substringBefore(';')?.trim()?.endsWith("json", true) == true) {
                throw RootfsInstallException(InstallFailure.TRANSPORT_FAILED, "received metadata instead of an archive")
            }
            val length = connection.getHeaderFieldLong("Content-Length", -1L)
            return FetchedStream(length, connection.inputStream)
        } catch (e: RootfsInstallException) {
            connection.disconnect()
            throw e
        } catch (e: IOException) {
            connection.disconnect()
            throw RootfsInstallException(InstallFailure.TRANSPORT_FAILED, httpsUrl, e)
        }
    }
}

// Release v4.7.0 Debian arm64, same bytes as the catalog download. This
// identifier is never supplied by a model, server redirect, or manifest.
private const val DEBIAN_ASSET_API =
    "https://api.github.com/repos/termux/proot-distro/releases/assets/148933725"

internal fun ByteFetch.openCatalogArchive(entry: RootfsCatalogEntry, cancel: CancellationCheck?): FetchedStream {
    if (cancel?.isCancelled() == true) throw RootfsCancelledException("before download")
    return try {
        open(entry.httpsUrl)
    } catch (first: RootfsInstallException) {
        if (first.failure != InstallFailure.TRANSPORT_FAILED ||
            entry !== FloeRootfsCatalog.debianBookwormAarch64PdV470 ||
            (first.httpStatus != null && first.httpStatus !in 500..599)) throw first
        if (cancel?.isCancelled() == true) throw RootfsCancelledException("before alternate route")
        try {
            open(DEBIAN_ASSET_API)
        } catch (second: RootfsInstallException) {
            if (first !== second) first.addSuppressed(second)
            throw first
        }
    }
}
