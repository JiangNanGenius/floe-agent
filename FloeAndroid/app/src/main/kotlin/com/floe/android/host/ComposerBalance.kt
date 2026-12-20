// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host

import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import com.floe.android.feature.conversation.ComposerBalanceBadgeKind
import com.floe.android.feature.conversation.ComposerBalanceBadgeUi
import com.floe.android.feature.conversation.ComposerBalanceDetailsUi
import com.floe.android.feature.conversation.ComposerBalanceItemUi
import com.floe.android.feature.conversation.ComposerBalanceUi
import com.floe.android.host.balance.BalanceItem
import com.floe.android.host.balance.BalanceRow
import com.floe.android.host.balance.ProviderBalanceStore
import java.math.BigDecimal
import java.math.MathContext
import java.text.DateFormat
import java.text.NumberFormat
import java.util.Date
import java.util.Locale
import java.util.UUID
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/**
 * Pure trailing-chip summary (⇄ iPadOS 436 `ComposerBalanceSummary`).
 * Reuses the 1.0.35 [BalanceRow] opt-in state verbatim: no query method or a
 * disabled account never fetches, a hidden mask never reveals amounts, and a
 * stale read is explicitly marked as the last result rather than current.
 */
internal object ComposerBalanceProjection {
    private val ZERO = BigDecimal.ZERO
    private val TINY = BigDecimal("0.000001")

    private val BalanceItem.fraction: BigDecimal?
        get() = total?.takeIf { it.signum() > 0 }
            ?.let { remaining?.divide(it, MathContext.DECIMAL64) }

    private fun amount(item: BalanceItem, value: BigDecimal, locale: Locale): String {
        val text = NumberFormat.getNumberInstance(locale).apply {
            maximumFractionDigits = 8
        }.format(value)
        return when (item.unit) {
            "percent" -> "$text%"
            "count" -> text
            else -> "${item.unit} $text"
        }
    }

    fun formatHeadline(item: BalanceItem, hidden: Boolean, locale: Locale): String = when {
        hidden -> "••••"
        item.unlimited -> ""
        item.remaining != null -> amount(item, item.remaining, locale)
        item.total != null -> amount(item, item.total, locale)
        else -> ""
    }

    fun badge(row: BalanceRow?, hidden: Boolean, now: Long, locale: Locale = Locale.getDefault()): ComposerBalanceBadgeUi {
        if (row == null) {
            return ComposerBalanceBadgeUi(kind = ComposerBalanceBadgeKind.PLAIN, enabled = false)
        }
        val enabled = row.method != null && row.account.enabled
        if (!enabled) {
            return ComposerBalanceBadgeUi(kind = ComposerBalanceBadgeKind.PLAIN, enabled = false)
        }
        val stale = row.stale(now)
        val valid = row.items.filter { it.resetAt == null || it.resetAt > now }
        val candidates = (if (valid.isEmpty()) row.items else valid)
            .sortedBy { it.fraction ?: BigDecimal(2) }
        val low = candidates.firstOrNull { item ->
            if (stale || item.unlimited) return@firstOrNull false
            val left = item.remaining ?: return@firstOrNull false
            row.thresholds[item.unit]?.let { left < it } == true ||
                left <= ZERO || (item.fraction ?: BigDecimal.ONE) < BigDecimal("0.2")
        }
        val item = low ?: candidates.firstOrNull { it.remaining != null } ?: candidates.firstOrNull()
        val warning = !hidden && (low != null || row.problem != null)
        if (hidden) {
            return ComposerBalanceBadgeUi(
                kind = ComposerBalanceBadgeKind.HIDDEN,
                value = "••••",
                prefixLast = stale && item != null,
                warning = warning,
                busy = row.busy,
                enabled = true,
            )
        }
        if (item != null) {
            val fraction = item.fraction
            val badge = when {
                item.unlimited -> ComposerBalanceBadgeUi(
                    kind = ComposerBalanceBadgeKind.UNLIMITED, prefixLast = stale,
                )
                item.remaining != null && (item.unit == "CNY" || item.unit == "USD") -> {
                    val amount = item.remaining
                    val formatted = if (amount.compareTo(ZERO) != 0 && amount.abs() < TINY) {
                        amount.stripTrailingZeros().toPlainString()
                    } else {
                        NumberFormat.getNumberInstance(locale).apply {
                            minimumFractionDigits = 2
                            maximumFractionDigits = 6
                        }.format(amount)
                    }
                    ComposerBalanceBadgeUi(
                        kind = ComposerBalanceBadgeKind.AMOUNT,
                        value = (if (item.unit == "CNY") "¥" else "$") + formatted,
                        prefixLast = stale,
                    )
                }
                item.unit == "count" && fraction != null -> {
                    val value = if (fraction > ZERO && fraction < BigDecimal("0.0001")) {
                        "<0.01%"
                    } else {
                        NumberFormat.getPercentInstance(locale).apply {
                            minimumFractionDigits = 0
                            maximumFractionDigits = 2
                        }.format(fraction)
                    }
                    ComposerBalanceBadgeUi(
                        kind = ComposerBalanceBadgeKind.PERCENT,
                        value = value,
                        prefixLast = stale,
                    )
                }
                else -> ComposerBalanceBadgeUi(
                    kind = ComposerBalanceBadgeKind.TEXT,
                    value = formatHeadline(item, hidden = false, locale = locale),
                    prefixLast = stale,
                )
            }
            return badge.copy(warning = warning, busy = row.busy, enabled = true)
        }
        return when {
            row.problem != null -> ComposerBalanceBadgeUi(
                kind = ComposerBalanceBadgeKind.FAILED, warning = true, busy = row.busy, enabled = true)
            row.busy -> ComposerBalanceBadgeUi(
                kind = ComposerBalanceBadgeKind.CHECKING, busy = true, enabled = true)
            else -> ComposerBalanceBadgeUi(
                kind = ComposerBalanceBadgeKind.PLAIN, enabled = true)
        }
    }

    fun details(row: BalanceRow, hidden: Boolean, now: Long, locale: Locale = Locale.getDefault()): ComposerBalanceDetailsUi {
        val enabled = row.method != null && row.account.enabled
        val stale = row.stale(now)
        val dateFormat = DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT, locale)
        val items = row.items.map { item ->
            ComposerBalanceItemUi(
                label = item.label,
                headline = if (item.unlimited && !hidden) "" else formatHeadline(item, hidden, locale),
                fraction = item.fraction?.toFloat()?.coerceIn(0f, 1f),
                isLow = !stale && row.low(item, now),
                resetAtLabel = item.resetAt?.let { dateFormat.format(Date(it)) },
            )
        }
        return ComposerBalanceDetailsUi(
            enabled = enabled,
            busy = row.busy,
            cooldownSeconds = ((row.next(true) - now + 999L) / 1000L).coerceAtLeast(0L).toInt(),
            problemRaw = row.problem?.name,
            isLow = !hidden && !stale && row.items.any { row.low(it, now) },
            isEmpty = items.isEmpty(),
            items = items,
            checkedAtLabel = row.checked?.let { dateFormat.format(Date(it)) },
            stale = stale,
        )
    }
}

/**
 * Device-local bounded history of successfully selected cloud model profile
 * IDs (⇄ iPadOS 436 `ComposerModelUsage`, key `composer.model.choices.v1`).
 * Stores an ordered JSON array (never an unordered string-set) and keeps the
 * newest 30 selections so frequency counts reflect recent real usage.
 */
internal object ComposerModelUsage {
    const val PREFS_NAME = "composer_model_usage_v1"
    const val KEY = "composer.model.choices.v1"
    const val MAX_ENTRIES = 30

    private fun canonical(id: String): String? =
        runCatching { UUID.fromString(id).toString().uppercase(Locale.ROOT) }.getOrNull()

    fun record(id: String, previous: List<String>): List<String> {
        val key = canonical(id) ?: return previous
        return (listOf(key) + previous).take(MAX_ENTRIES)
    }

    fun shortcuts(eligible: Set<String>, history: List<String>): List<String> {
        val allowed = eligible.mapNotNull(::canonical).toSet()
        val choices = history.mapNotNull(::canonical).filter { it in allowed }
        val counts = choices.groupingBy { it }.eachCount()
        val recent = choices.distinct()
        val frequent = recent.filter { (counts[it] ?: 0) > 1 }
            .sortedByDescending { counts[it] ?: 0 }
            .take(2)
        return (frequent + recent.filter { it !in frequent }).take(4)
    }

    fun read(prefs: SharedPreferences?): List<String> {
        val raw = prefs?.getString(KEY, null) ?: return emptyList()
        return runCatching {
            (Json.parseToJsonElement(raw) as? JsonArray).orEmpty()
                .mapNotNull { (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.contentOrNull }
        }.getOrDefault(emptyList())
    }

    fun record(id: String, prefs: SharedPreferences?) {
        val store = prefs ?: return
        val next = record(id, read(store))
        store.edit().putString(KEY, JsonArray(next.map { JsonPrimitive(it) }).toString()).apply()
    }

    fun shortcuts(eligible: Set<String>, prefs: SharedPreferences?): List<String> =
        shortcuts(eligible, read(prefs))
}

/**
 * App-host bridge for the conversation feature's trailing composer balance
 * chip and inline details card. Keeps all credential/network/refresh ownership
 * in [ProviderBalanceStore]; the feature module receives display facts only.
 */
@Composable
internal fun rememberComposerBalanceSlot(
    store: ProviderBalanceStore?,
    onManage: (String) -> Unit,
): (@Composable (String) -> ComposerBalanceUi?)? {
    if (store == null) return null
    return { providerId ->
        val data by store.state.collectAsState()
        val row = data.rows[providerId.uppercase(Locale.ROOT)]
        if (row == null) {
            null
        } else {
            val scope = rememberCoroutineScope()
            // A provider switch collapses the panel so the previous account's
            // balance is never shown under a newly selected provider.
            var expanded by rememberSaveable(row.account.id) { mutableStateOf(false) }
            var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
            LaunchedEffect(row.account.id, row.account.enabled, row.method) {
                if (row.account.enabled && row.method != null) {
                    while (true) {
                        store.refresh(row.account, manual = false)
                        delay(30_000L)
                    }
                }
            }
            LaunchedEffect(row.account.id, row.last, row.retryAt, row.busy) {
                while (true) {
                    now = System.currentTimeMillis()
                    if (!row.busy && row.next(true) <= now) break
                    delay(500L)
                }
            }
            val locale = Locale.getDefault()
            val currentRow = row
            ComposerBalanceUi(
                providerId = currentRow.account.id,
                providerName = currentRow.account.name,
                badge = ComposerBalanceProjection.badge(currentRow, data.hidden, now, locale),
                expanded = expanded,
                details = ComposerBalanceProjection.details(currentRow, data.hidden, now, locale),
                onToggle = { expanded = !expanded },
                onRefresh = {
                    scope.launch { store.refresh(currentRow.account, manual = true) }
                },
                onManage = { onManage(currentRow.account.id) },
                onCollapse = { expanded = false },
            )
        }
    }
}
