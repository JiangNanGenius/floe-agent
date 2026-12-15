package com.floe.android.host.balance

import java.math.BigDecimal
import kotlinx.coroutines.*
import kotlinx.serialization.json.Json
import okhttp3.*
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class ProviderBalanceStoreTest {
    private val profile = BalanceAccount("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", "Test",
        "https://api.deepseek.com/v1", true, "1")
    private val method = BalanceMethod.deepSeek
    private val sample = listOf(BalanceItem("CNY", "CNY", BigDecimal("12.34")))
    private var now = 1000L

    @Test fun onlyConfiguredProviderOwnedReferencesAreEligible() {
        fun rows(ref: String) = BalanceAccount.from(Json.parseToJsonElement("""
            {"rows":[{"id":"${profile.id}","displayName":"Test","baseURL":"${profile.base}",
            "syncRevision":1,"isEnabled":true,"secret":{"configured":true,"opaqueReference":"$ref"}}]}"""))
        assertEquals(listOf(profile), rows(profile.reference))
        assertTrue(rows("ref:v1:" + "f".repeat(64)).isEmpty())
    }

    @Test fun optInThrottlingMaskAndStaleData() = runBlocking {
        var reads = 0
        var problem: BalanceFailure? = null
        val store = ProviderBalanceStore({ reads++; byteArrayOf(1) }, { _,_,_ -> problem?.let { throw it }; sample }, clock = { now })
        fun row() = store.state.value.rows.getValue(profile.id)
        store.reconcile(listOf(profile))
        assertEquals(RefreshResult.SKIPPED, store.refresh(profile, true))
        assertEquals(0, reads)
        store.set(profile, method)
        assertEquals(RefreshResult.SUCCESS, store.refresh(profile, false))
        store.threshold(profile, "CNY", BigDecimal("13"))
        assertTrue(row().low(sample.single(), now))
        store.hide(true)
        assertFalse(row().summary(store.state.value.hidden, now)!!.contains("12"))
        assertEquals(RefreshResult.SKIPPED, store.refresh(profile, true))
        now += 30_000
        assertEquals(RefreshResult.SKIPPED, store.refresh(profile, false))
        problem = BalanceFailure(BalanceProblem.LIMITED, 70_000)
        assertEquals(RefreshResult.FAILED, store.refresh(profile, true))
        assertTrue(row().stale(now))
        assertEquals(sample, row().items)
        assertFalse(row().low(sample.single(), now))
        now += 31_000
        assertEquals(RefreshResult.SKIPPED, store.refresh(profile, true))
        now += 40_000
        problem = BalanceFailure(BalanceProblem.DENIED)
        assertEquals(RefreshResult.FAILED, store.refresh(profile, true))
        assertTrue(row().items.isEmpty())
        store.set(profile, null)
        assertNull(row().method)
    }

    @Test fun cancelAndFenceOnRebind() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val store = ProviderBalanceStore({ byteArrayOf(1) }, { _,_,_ ->
            started.complete(Unit)
            awaitCancellation()
        })
        store.reconcile(listOf(profile))
        store.set(profile, method)
        val first = async { store.refresh(profile, true) }
        withTimeout(5000) { started.await() }
        assertEquals(RefreshResult.SKIPPED, store.refresh(profile, true))
        store.reconcile(listOf(profile.copy(base = "https://relay.example/v1")))
        assertEquals(RefreshResult.SKIPPED, withTimeout(5000) { first.await() })
        assertNull(store.state.value.rows[profile.id]!!.method)
        store.set(profile, method)
        assertEquals(RefreshResult.SKIPPED, store.refresh(profile, true))
        store.reconcile(emptyList())
        assertTrue(store.state.value.rows.isEmpty())
    }

    @Test fun keyRotatedDuringQuery() = runBlocking {
        var key = 1
        val store = ProviderBalanceStore({ byteArrayOf(key.toByte()) }, { _,_,_ -> key++; sample })
        store.reconcile(listOf(profile))
        store.set(profile, method)
        assertEquals(RefreshResult.FAILED, store.refresh(profile, true))
        assertTrue(store.state.value.rows[profile.id]!!.items.isEmpty())
    }

    @Test fun scopedHttpAndBoundedPayload() = runBlocking {
        var status = 200
        var body = """{"balance_infos":[{"currency":"CNY","total_balance":"12.34"}]}"""
        val calls = mutableListOf<Request>()
        val client = BalanceHttp.newClient().newBuilder().addInterceptor {
            calls.add(it.request())
            Response.Builder().request(it.request()).protocol(Protocol.HTTP_1_1).code(status).message("")
                .header("Location", "https://other.example").header("Retry-After","40")
                .body(body.toResponseBody()).build()
        }.build()
        assertFalse(client.followRedirects)
        val http = BalanceHttp(client)
        suspend fun query() = http.fetch(profile, method, "fixture".toByteArray())
        assertEquals(sample, query())
        assertEquals("Bearer fixture", calls.single().header("Authorization"))
        assertEquals("https://api.deepseek.com/user/balance", calls.single().url.toString())
        suspend fun issue() = runCatching { query() }.exceptionOrNull() as BalanceFailure
        status = 302
        assertEquals(BalanceProblem.FORMAT, issue().problem)
        status = 429
        assertEquals(40_000L, issue().delayMs)
        status = 403
        assertEquals(BalanceProblem.DENIED, issue().problem)
        status = 200
        body += " ".repeat(262144)
        assertEquals(BalanceProblem.FORMAT, issue().problem)
        assertEquals(5, calls.size)
        assertNull(BalanceHttp.target(method, "https://invalid.example"))
        assertEquals(300_000L, BalanceHttp.retryDelay("bad", now))
        assertEquals(30_000L, BalanceHttp.retryDelay("1", now))
    }
}
