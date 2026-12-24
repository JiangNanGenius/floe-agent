// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.io.File
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

internal class ThemeStore(private val directory: File) {
    private fun target(key: String): File {
        require(key.startsWith("user:"))
        val digest = MessageDigest.getInstance("SHA-256").digest(key.toByteArray())
        return File(directory, digest.joinToString("") { "%02x".format(it) } + ".json")
    }

    fun installed(): List<ThemePackage> = directory.listFiles().orEmpty().filter { it.extension == "json" }
        .mapNotNull { f ->
            try {
                f.inputStream().use { parseTheme(it.readTheme()) }.takeIf { target(it.style.key) == f }
            } catch (_: Exception) { null }
        }.sortedBy { it.style.key }

    fun exists(key: String) = target(key).isFile

    suspend fun publish(pack: ThemePackage, replace: Boolean) {
        val working = File(directory, ".${java.util.UUID.randomUUID()}.tmp")
        val target = target(pack.style.key)
        try {
            withContext(Dispatchers.IO) {
                require(directory.isDirectory || directory.mkdirs())
                working.outputStream().use { it.write(pack.source); it.fd.sync() }
            }
            currentCoroutineContext().ensureActive()
            synchronized(lock) {
                require(replace == target.isFile)
                check(working.renameTo(target))
            }
        } finally {
            working.delete()
        }
    }

    fun remove(key: String) = synchronized(lock) { check(target(key).delete()) }

    private companion object { val lock = Any() }
}

private val publicThemeClient by lazy {
    OkHttpClient.Builder().callTimeout(15, TimeUnit.SECONDS)
        .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
        .cookieJar(okhttp3.CookieJar.NO_COOKIES).build()
}

internal suspend fun fetchPublicTheme(address: String): ByteArray {
    val url = githubTheme(address)
    return suspendCancellableCoroutine { cont ->
        val call = publicThemeClient.newCall(Request.Builder().url(url).header("Accept-Encoding", "identity").build())
        cont.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) = cont.resumeWithException(e)
            override fun onResponse(call: Call, response: Response) {
                try {
                    val data = response.use {
                        require(it.code == 200 && it.priorResponse == null)
                        val body = requireNotNull(it.body)
                        require(body.contentLength() <= THEME_LIMIT)
                        body.byteStream().use { stream -> stream.readTheme() }
                    }
                    cont.resume(data)
                } catch (e: Exception) {
                    cont.resumeWithException(e)
                }
            }
        })
    }
}
