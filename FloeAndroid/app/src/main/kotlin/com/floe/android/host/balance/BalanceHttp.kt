package com.floe.android.host.balance

import java.io.IOException
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.*
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

internal enum class BalanceProblem { KEY, DENIED, FORMAT, NETWORK, LIMITED }
internal class BalanceFailure(val problem: BalanceProblem, val delayMs: Long = 0) : Exception()

/** Dedicated, read-only transport. Never inherit inference headers, redirects or retry policy. */
internal class BalanceHttp(private val client: OkHttpClient = newClient()) {
    companion object {
        private const val MAX = 262144L
        fun newClient() = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
            .retryOnConnectionFailure(false).connectTimeout(12, TimeUnit.SECONDS)
            .readTimeout(12, TimeUnit.SECONDS).callTimeout(20, TimeUnit.SECONDS).build()

        fun target(method: BalanceMethod, base: String): HttpUrl? {
            val origin = base.toHttpUrlOrNull() ?: return null
            if (!origin.isHttps || origin.username.isNotEmpty() || origin.password.isNotEmpty() ||
                origin.query != null || origin.fragment != null) return null
            val endpoint = method.endpoint(base)?.toHttpUrlOrNull() ?: return null
            return endpoint.takeIf {
                it.isHttps && it.host == origin.host && it.port == origin.port &&
                    it.username.isEmpty() && it.password.isEmpty() && it.fragment == null
            }
        }

        fun retryDelay(value: String?, now: Long): Long {
            val seconds = value?.trim()?.toLongOrNull()
            val delay = seconds?.coerceIn(0, Long.MAX_VALUE / 2000)?.times(1000) ?: runCatching {
                ZonedDateTime.parse(value.orEmpty(), DateTimeFormatter.RFC_1123_DATE_TIME)
                    .toInstant().toEpochMilli() - now
            }.getOrDefault(300_000L)
            return maxOf(30_000L, delay)
        }
    }

    suspend fun fetch(account: BalanceAccount, method: BalanceMethod, secret: ByteArray): List<BalanceItem> {
        val url = target(method, account.base) ?: throw BalanceFailure(BalanceProblem.FORMAT)
        val key = secret.decodeToString().trim()
        if (key.isEmpty() || key.any { it.code !in 33..126 }) throw BalanceFailure(BalanceProblem.KEY)
        val request = Request.Builder().url(url).header("Accept", "application/json")
            .header("Authorization", if (method.rawAuthorization) key else "Bearer $key").build()
        return suspendCancellableCoroutine { continuation ->
            val call = client.newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    continuation.resumeWithException(BalanceFailure(BalanceProblem.NETWORK))
                }
                override fun onResponse(call: Call, response: Response) {
                    try {
                        continuation.resume(response.use { decode(it, method, account.base) })
                    } catch (error: Exception) {
                        continuation.resumeWithException(when (error) {
                            is BalanceFailure -> error
                            is BalanceRejected -> BalanceFailure(BalanceProblem.DENIED)
                            is IOException -> BalanceFailure(BalanceProblem.NETWORK)
                            else -> BalanceFailure(BalanceProblem.FORMAT)
                        })
                    }
                }
            })
        }
    }

    private fun decode(response: Response, method: BalanceMethod, base: String): List<BalanceItem> {
        when (response.code) {
            401, 403 -> throw BalanceFailure(BalanceProblem.DENIED)
            429, 503 -> throw BalanceFailure(BalanceProblem.LIMITED,
                retryDelay(response.header("Retry-After"), System.currentTimeMillis()))
            200 -> Unit
            in 500..599 -> throw BalanceFailure(BalanceProblem.NETWORK)
            else -> throw BalanceFailure(BalanceProblem.FORMAT)
        }
        val body = requireNotNull(response.body)
        require(body.contentLength() <= MAX)
        val input = body.source()
        require(!input.request(MAX + 1))
        val data = input.readByteArray()
        data.decodeToString(throwOnInvalidSequence = true)
        return method.parse(data, base).also { require(it.isNotEmpty()) }
    }
}
