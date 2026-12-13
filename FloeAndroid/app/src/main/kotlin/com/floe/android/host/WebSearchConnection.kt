// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host

import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

// These rules also apply when the native service constructs the request path.
private val vertexID = Regex("[A-Za-z0-9_-]+")
internal fun validVertexOptions(options: Map<String, String>): Boolean =
    vertexID.matches(options["projectId"].orEmpty().trim()) &&
        vertexID.matches(options["appId"].orEmpty().trim()) &&
        vertexHost(options["location"]) != null

private fun vertexHost(location: String?): String? = when (location.orEmpty().trim()) {
    "", "global" -> "discoveryengine.googleapis.com"
    "eu" -> "eu-discoveryengine.googleapis.com"
    "us" -> "us-discoveryengine.googleapis.com"
    else -> null
}

// Probe only known preset hosts. Never send an HTTP request, query, cookie or secret.
internal fun searchPresetHost(kind: WebSearchProviderKind, endpoint: String, location: String?): String? {
    if (endpoint.isNotBlank()) return null
    return when (kind) {
        WebSearchProviderKind.GOOGLE_VERTEX_AI_SEARCH -> vertexHost(location)
        WebSearchProviderKind.GOOGLE_PROGRAMMABLE -> "customsearch.googleapis.com"
        WebSearchProviderKind.JINA -> "s.jina.ai"
        WebSearchProviderKind.BOCHA_WEB, WebSearchProviderKind.BOCHA_AI -> "api.bochaai.com"
        WebSearchProviderKind.TENCENT_WSA -> "wsa.tencentcloudapi.com"
        WebSearchProviderKind.BRAVE -> "api.search.brave.com"
        WebSearchProviderKind.TAVILY -> "api.tavily.com"
        WebSearchProviderKind.EXA -> "api.exa.ai"
        else -> null
    }
}

internal suspend fun searchPresetConnects(host: String): Boolean = withContext(Dispatchers.IO) {
    try {
        Socket().use { socket ->
            socket.connect(InetSocketAddress(host, 443), 4000)
            socket.soTimeout = 4000
            val factory = SSLSocketFactory.getDefault() as SSLSocketFactory
            (factory.createSocket(socket, host, 443, true) as SSLSocket).use { tls ->
                tls.soTimeout = 4000
                tls.sslParameters = tls.sslParameters.apply { endpointIdentificationAlgorithm = "HTTPS" }
                tls.startHandshake()
            }
        }
        true
    } catch (_: IOException) {
        false
    } catch (_: SecurityException) {
        false
    }
}
