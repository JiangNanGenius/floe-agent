package com.floe.android.host.balance

import android.content.SharedPreferences
import java.math.BigDecimal
import java.security.MessageDigest
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.serialization.json.*

private fun digest(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes)
    .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }

/** Only minted from the completed config.providers.list projection. Never accept a draft URL or key. */
internal data class BalanceAccount(
    val id: String, val name: String, val base: String, val enabled: Boolean, val revision: String,
) {
    val reference = "ref:v1:" + digest("floe-android-secret:v1\u001fkeychainAccount\u001fprovider.$id".toByteArray())
    val binding = digest("$base|$reference".toByteArray())

    companion object {
        fun from(value: JsonElement): List<BalanceAccount> {
            val rows = (value as? JsonObject)?.get("rows") as? JsonArray ?: return emptyList()
            return rows.mapNotNull { element ->
                val row = element as? JsonObject ?: return@mapNotNull null
                fun text(key: String) = (row[key] as? JsonPrimitive)?.contentOrNull
                val id = text("id")?.uppercase() ?: return@mapNotNull null
                if (runCatching { UUID.fromString(id).toString().uppercase() }.getOrNull() != id) return@mapNotNull null
                val secret = row["secret"] as? JsonObject ?: return@mapNotNull null
                if (secret["configured"] != JsonPrimitive(true)) return@mapNotNull null
                val base = text("baseURL") ?: return@mapNotNull null
                BalanceAccount(id, text("displayName")?.takeIf { it.isNotBlank() }
                    ?: runCatching { java.net.URI(base).host }.getOrNull() ?: text("kind").orEmpty(),
                    base, row["isEnabled"] == JsonPrimitive(true), text("syncRevision").orEmpty())
                    .takeIf { secret["opaqueReference"] == JsonPrimitive(it.reference) }
            }
        }
    }
}

internal data class BalanceRow(
    val account: BalanceAccount, val method: BalanceMethod? = null,
    val items: List<BalanceItem> = emptyList(), val checked: Long? = null,
    val problem: BalanceProblem? = null, val busy: Boolean = false,
    val last: Long? = null, val retryAt: Long = 0,
    val thresholds: Map<String, BigDecimal> = emptyMap(),
) {
    fun stale(now: Long) = problem != null || checked == null || now - checked >= 600_000
    fun next(manual: Boolean) = maxOf(retryAt, last?.plus(if (manual) 30_000L else 600_000L) ?: 0L)
    fun low(item: BalanceItem, now: Long): Boolean {
        val amount = item.remaining ?: return false
        if (stale(now)) return false
        return thresholds[item.unit]?.let { amount < it } == true ||
            item.total?.let { it.signum() > 0 && amount * BigDecimal(5) < it } == true
    }
}

internal data class BalanceState(val rows: Map<String, BalanceRow>, val hidden: Boolean)
internal enum class RefreshResult { SUCCESS, FAILED, SKIPPED }

internal class ProviderBalanceStore(
    private val secrets: suspend (BalanceAccount) -> ByteArray?,
    private val fetch: suspend (BalanceAccount, BalanceMethod, ByteArray) -> List<BalanceItem>,
    private val prefs: SharedPreferences? = null,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val data = MutableStateFlow(BalanceState(emptyMap(), prefs?.getBoolean("hidden", false) == true))
    val state = data.asStateFlow()
    private val active = mutableMapOf<String, Job>()
    private val fingerprints = mutableMapOf<String, String>()
    private val permits = Semaphore(3)

    @Synchronized fun hide(hidden: Boolean) {
        prefs?.edit()?.putBoolean("hidden", hidden)?.apply()
        data.value = data.value.copy(hidden = hidden)
    }

    private fun retire(id: String) {
        active.remove(id)?.cancel()
        fingerprints.remove(id)
    }

    @Synchronized fun invalidate(id: String, forget: Boolean = false) {
        val key = id.uppercase()
        retire(key)
        if (forget) prefs?.edit()?.remove(key)?.apply()
        data.value = data.value.copy(rows = data.value.rows - key)
    }

    @Synchronized fun stop() {
        active.keys.toList().forEach(::retire)
        fingerprints.clear()
        data.value = data.value.copy(rows = emptyMap())
    }

    @Synchronized fun reconcile(accounts: List<BalanceAccount>) {
        val old = data.value.rows
        val rows = accounts.associate { account ->
            val id = account.id
            val previous = old[id]
            id to if (previous?.account == account) previous else {
                retire(id)
                val saved = prefs?.getString(id, null)
                val method = BalanceMethod.entries.firstOrNull {
                    (saved == account.binding + "|" + it.name ||
                        previous?.account?.binding == account.binding && previous.method == it) &&
                        BalanceHttp.target(it, account.base) != null
                }
                if (saved != null && method == null) prefs?.edit()?.remove(id)?.apply()
                val prefix = "limit.$id."
                val limits = prefs?.all.orEmpty().mapNotNull { (key, value) ->
                    if (!key.startsWith(prefix)) null else (value as? String)?.toBigDecimalOrNull()?.let {
                        key.removePrefix(prefix) to it
                    }
                }.toMap()
                BalanceRow(account, method, thresholds = limits)
            }
        }
        (old.keys - rows.keys).forEach(::retire)
        prefs?.all?.keys?.forEach { key ->
            if (key != "hidden" && key.removePrefix("limit.").substringBefore('.') !in rows)
                prefs.edit().remove(key).apply()
        }
        data.value = data.value.copy(rows = rows)
    }

    private fun put(row: BalanceRow) {
        data.value = data.value.copy(rows = data.value.rows + (row.account.id to row))
    }

    @Synchronized fun set(account: BalanceAccount, method: BalanceMethod?) {
        val row = data.value.rows[account.id] ?: return
        if (row.account != account || row.method == method) return
        if (method != null && BalanceHttp.target(method, account.base) == null) return
        retire(account.id)
        prefs?.edit()?.putString(account.id, method?.let { account.binding + "|" + it.name })?.apply()
        put(BalanceRow(account, method, thresholds = row.thresholds))
    }

    @Synchronized fun threshold(account: BalanceAccount, unit: String, value: BigDecimal?) {
        val row = data.value.rows[account.id] ?: return
        if (account != row.account || row.items.none { it.unit == unit } || (value != null && value.signum() < 0)) return
        prefs?.edit()?.putString("limit.${account.id}.$unit", value?.toPlainString())?.apply()
        put(row.copy(thresholds = if (value == null) row.thresholds - unit else row.thresholds + (unit to value)))
    }

    private suspend fun read(account: BalanceAccount): ByteArray = try {
        secrets(account) ?: throw BalanceFailure(BalanceProblem.KEY)
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        throw BalanceFailure(BalanceProblem.KEY)
    }

    suspend fun refresh(account: BalanceAccount, manual: Boolean): RefreshResult = supervisorScope {
        val id = account.id
        val task = async(Dispatchers.IO, start = CoroutineStart.LAZY) {
            val job = currentCoroutineContext().job
            val method = synchronized(this@ProviderBalanceStore) {
                val row = data.value.rows[id]
                if (row?.account != account || !account.enabled || row.method == null ||
                    id in active || clock() < row.next(manual)) return@async RefreshResult.SKIPPED
                active[id] = job
                put(row.copy(busy = true))
                row.method
            }
            try {
                permits.withPermit {
                    val bytes = read(account)
                    val fingerprint = digest(bytes)
                    val result = try {
                        synchronized(this@ProviderBalanceStore) {
                            job.ensureActive()
                            val row = data.value.rows.getValue(id)
                            val same = fingerprints.put(id, fingerprint) == fingerprint
                            put(row.copy(last = clock(), items = if (same) row.items else emptyList(),
                                checked = if (same) row.checked else null))
                        }
                        fetch(account, method, bytes)
                    } finally { bytes.fill(0) }
                    val current = read(account)
                    try {
                        if (digest(current) != fingerprint) throw BalanceFailure(BalanceProblem.KEY)
                    } finally { current.fill(0) }
                    synchronized(this@ProviderBalanceStore) {
                        job.ensureActive()
                        put(data.value.rows.getValue(id).copy(items = result, problem = null, checked = clock(), retryAt = 0))
                    }
                    RefreshResult.SUCCESS
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                synchronized(this@ProviderBalanceStore) {
                    job.ensureActive()
                    val row = data.value.rows.getValue(id)
                    val failure = error as? BalanceFailure ?: BalanceFailure(BalanceProblem.NETWORK)
                    val clear = failure.problem == BalanceProblem.KEY || failure.problem == BalanceProblem.DENIED
                    put(row.copy(problem = failure.problem, last = clock(), retryAt = clock() + failure.delayMs,
                        items = if (clear) emptyList() else row.items, checked = if (clear) null else row.checked))
                }
                RefreshResult.FAILED
            } finally {
                synchronized(this@ProviderBalanceStore) {
                    if (active[id] === job) {
                        active.remove(id)
                        put(data.value.rows.getValue(id).copy(busy = false))
                    }
                }
            }
        }
        try { task.await() } catch (cancelled: CancellationException) {
            currentCoroutineContext().ensureActive()
            RefreshResult.SKIPPED
        }
    }
}
