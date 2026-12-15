package com.floe.android.host.balance

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.floe.android.design.*
import java.math.BigDecimal
import java.math.MathContext
import java.text.DateFormat
import java.text.NumberFormat
import java.util.Date
import java.util.Locale
import kotlinx.coroutines.*

private fun bt(zh: String, en: String) = if (Locale.getDefault().language == "zh") zh else en
private val heading get() = bt("余额与额度", "Balances & limits")
private val BalanceMethod.section get() = when (this) {
    BalanceMethod.openRouter, BalanceMethod.newAPI -> bt("密钥额度", "Key limit")
    BalanceMethod.kimiCode, BalanceMethod.zhipu, BalanceMethod.miniMax -> bt("套餐", "Plan")
    BalanceMethod.sub2API -> bt("站点额度", "Service quota")
    else -> bt("账户余额", "Account balance")
}

private val BalanceMethod.title get() = when (this) {
    BalanceMethod.deepSeek -> "DeepSeek"
    BalanceMethod.moonshot -> "Moonshot"
    BalanceMethod.stepFun -> "StepFun"
    BalanceMethod.mimo -> "MiMo"
    BalanceMethod.openRouter -> "OpenRouter"
    BalanceMethod.newAPI -> "New API"
    BalanceMethod.sub2API -> "Sub2API"
    BalanceMethod.kimiCode -> "Kimi Code"
    BalanceMethod.zhipu -> "GLM Coding Plan"
    BalanceMethod.miniMax -> "MiniMax Token Plan"
}

private val BalanceProblem.message get() = when (this) {
    BalanceProblem.KEY -> bt("请检查已保存的密钥", "Check your saved key")
    BalanceProblem.DENIED -> bt("供应商拒绝查询，请检查密钥和权限", "Access denied. Check your key and permissions.")
    BalanceProblem.FORMAT -> bt("无法读取额度，请检查查询方式", "Could not read the balance. Check the query method.")
    BalanceProblem.NETWORK -> bt("暂时无法连接，请稍后重试", "Could not connect. Try again later.")
    BalanceProblem.LIMITED -> bt("供应商限制了查询频率，请稍后重试", "Rate limited. Try again later.")
}

private fun BalanceItem.amount(value: BigDecimal): String {
    val text = NumberFormat.getNumberInstance().apply { maximumFractionDigits = 8 }.format(value)
    return when (unit) {
        "points" -> bt("$text 点", "$text points")
        "percent" -> "$text%"
        "count" -> text
        else -> "$unit $text"
    }
}

private fun BalanceItem.headline(hidden: Boolean) = when {
    hidden -> "••••"
    unlimited -> bt("未设上限", "No limit")
    remaining != null -> amount(remaining)
    total != null -> bt("上限 ", "Limit ") + amount(total)
    else -> bt("暂时查不到", "Unavailable")
}

private val BalanceItem.fraction get() = total?.takeIf { it.signum() > 0 }
    ?.let { remaining?.divide(it, MathContext.DECIMAL64) }

internal fun BalanceRow.summary(hidden: Boolean, now: Long = System.currentTimeMillis()): String? {
    if (method == null || !account.enabled) return null
    val item = items.filter { it.fraction != null }.minByOrNull { it.fraction!! } ?: items.firstOrNull()
        ?: return if (busy) bt("查询中…", "Checking…") else problem?.message ?: bt("待查询", "Not checked")
    val label = when {
        stale(now) -> bt("上次结果", "Last result")
        !hidden && items.any { low(it, now) } -> bt("余额偏低", "Running low")
        else -> method.section
    }
    return label + " · " + item.headline(hidden)
}

internal fun balanceSlots(store: ProviderBalanceStore) = ProviderBalanceSlots(
    summary = { id ->
        val data by store.state.collectAsState()
        data.rows[id.uppercase()]?.summary(data.hidden)
    },
    entry = { id -> BalanceEntry(store, id?.uppercase()) },
)

@Composable
private fun BalanceEntry(store: ProviderBalanceStore, id: String?) {
    val data by store.state.collectAsState()
    val row = data.rows[id]
    if (id != null && row == null) return
    var open by remember(id) { mutableStateOf(false) }
    FloeSettingsSectionCard(title = null) {
        FloeSectionRow(onClick = { open = true }, title = { FloeText(heading) },
            caption = row?.summary(data.hidden) ?: if (row == null) bt("按供应商查看", "View by provider")
                else bt("使用已保存的账户设置", "Uses saved account settings"))
    }
    if (open) BalanceSheet(store, data, id) { open = false }
}

@Composable
private fun BalanceSheet(store: ProviderBalanceStore, data: BalanceState, id: String?, close: () -> Unit) {
    val owner = LocalLifecycleOwner.current
    val accounts = data.rows.values.filter { id == null || it.account.id == id }
    var selected by remember { mutableStateOf(id) }
    var report by remember { mutableStateOf<String?>(null) }
    var refreshing by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    suspend fun refresh(manual: Boolean) = coroutineScope {
        val results = store.state.value.rows.values.filter { id == null || it.account.id == id }.chunked(3).flatMap { batch ->
            batch.map { (account) -> async { store.refresh(account, manual) } }.awaitAll()
        }
        if (manual) {
            val ok = results.count { it == RefreshResult.SUCCESS }
            val failed = results.count { it == RefreshResult.FAILED }
            val skipped = results.size - ok - failed
            report = bt("更新 $ok 项，失败 $failed 项，跳过 $skipped 项", "Updated $ok, failed $failed, skipped $skipped")
        }
    }
    LaunchedEffect(owner, id) {
        owner.lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            while (isActive) {
                refresh(false)
                delay(600_000)
            }
        }
    }
    val wide = LocalConfiguration.current.screenWidthDp >= 720 && id == null
    val active = data.rows[selected] ?: if (wide) accounts.firstOrNull() else null
    val showList = wide || active == null
    val back = { if (id == null && !wide && active != null) selected = null else close() }
    FloePageSheet(visible = true, onDismiss = back,
        widthFraction = if (wide) .88f else if (LocalConfiguration.current.screenWidthDp >= 720) .6f else 1f,
        heightFraction = .9f) {
        Column(Modifier.fillMaxSize().background(Floe.colors.groupedSurface).imePadding().padding(horizontal = 12.dp)) {
            Row(Modifier.fillMaxWidth().padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                FloeText(if (showList) heading else active!!.account.name, Modifier.weight(1f),
                    style = Floe.typography.section, maxLines = 1, overflow = TextOverflow.Ellipsis)
                FloeCapsuleAction(if (data.hidden) bt("显示金额", "Reveal") else bt("隐藏金额", "Hide"),
                    onClick = { store.hide(!data.hidden) })
                FloeCapsuleAction(if (id == null && !showList) bt("返回", "Back") else bt("完成", "Done"), onClick = back)
            }
            Row(Modifier.fillMaxSize(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                if (showList) LazyColumn(Modifier.weight(1f)) {
                    if (accounts.isEmpty()) item {
                        Note(bt("请先在模型供应商设置中保存密钥。", "Save a key in provider settings first."))
                    } else {
                        item {
                            FloeCapsuleAction(bt("全部刷新", "Refresh all"), onClick = {
                                refreshing = true
                                scope.launch {
                                    try { refresh(true) } finally { refreshing = false }
                                }
                            }, enabled = !refreshing && accounts.any { it.method != null && it.account.enabled })
                            Note(report ?: bt("不同账户和币种分别显示。", "Accounts and currencies are shown separately."))
                        }
                        items(accounts, key = { it.account.id }) { row ->
                            FloeSettingsSectionCard(title = null) {
                                FloeSectionRow(onClick = { selected = row.account.id }, title = {
                                    FloeText(row.account.name, color = if (row == active) Floe.colors.accent else Floe.colors.label)
                                }, caption = row.summary(data.hidden) ?: if (row.account.enabled)
                                    bt("未开启查询", "Checks off") else bt("账户已停用", "Account disabled"))
                            }
                        }
                    }
                }
                if (active != null) key(active.account) {
                    Column(Modifier.weight(if (wide) 1.5f else 1f).verticalScroll(rememberScrollState())
                        .padding(bottom = 28.dp)) {
                        Detail(store, active, data.hidden)
                    }
                }
            }
        }
    }
}

@Composable
private fun Note(text: String, warning: Boolean = false) {
    FloeText(text, Modifier.padding(vertical = 5.dp), style = Floe.typography.metadata,
        color = if (warning) Floe.colors.destructive else Floe.colors.secondaryLabel)
}

private fun date(millis: Long) = DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT).format(Date(millis))

@Composable
private fun Detail(store: ProviderBalanceStore, row: BalanceRow, hidden: Boolean) {
    val account = row.account
    val method = row.method
    val suggested = remember(account) { BalanceMethod.suggested(account.base) }
    val choices = remember(account) {
        when {
            suggested != null -> listOf(suggested)
            runCatching { java.net.URI(account.base).host }.getOrNull().equals("api.siliconflow.cn", true) -> emptyList()
            else -> listOf(BalanceMethod.newAPI, BalanceMethod.sub2API).filter { BalanceHttp.target(it, account.base) != null }
        }
    }
    var candidate by remember(account, method) { mutableStateOf(method ?: suggested?.takeIf { it in choices }) }
    val scope = rememberCoroutineScope()
    if (!account.enabled) Note(bt("账户已停用", "Account disabled"))
    if (method != null && account.enabled) {
        var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
        LaunchedEffect(row.last, row.retryAt) {
            do { now = System.currentTimeMillis(); delay(1000) } while (now < row.next(true))
        }
        row.problem?.let { Note(it.message, true) }
        row.items.forEach { item ->
            FloeSettingsSectionCard(title = method.section + " · " + item.label) {
                FloeSectionRow(title = {
                    Column(Modifier.fillMaxWidth()) {
                        FloeText(item.headline(hidden), style = Floe.typography.title)
                        if (!hidden) {
                            if (row.low(item, now)) Note(bt("余额偏低", "Running low"), true)
                            item.total?.let { Note(bt("上限 ", "Limit ") + item.amount(it)) }
                            item.fraction?.let { fraction ->
                                Box(Modifier.fillMaxWidth().height(4.dp).background(Floe.colors.separator)) {
                                    Box(Modifier.fillMaxWidth(fraction.toFloat().coerceIn(0f, 1f)).fillMaxHeight()
                                        .background(if (row.low(item, now)) Floe.colors.pending else Floe.colors.accent))
                                }
                            }
                            item.toppedUp?.let { Note(bt("充值余额 ", "Paid balance ") + item.amount(it)) }
                            item.granted?.let { Note(bt("赠送余额 ", "Granted balance ") + item.amount(it)) }
                        }
                        item.resetAt?.let { Note(bt("重置时间 ", "Resets ") + date(it)) }
                    }
                })
            }
        }
        if (!hidden && method in listOf(BalanceMethod.deepSeek, BalanceMethod.stepFun, BalanceMethod.moonshot, BalanceMethod.mimo)) {
            row.items.map { it.unit }.distinct().forEach { unit ->
                var limit by remember(account, unit) { mutableStateOf(row.thresholds[unit]?.toPlainString().orEmpty()) }
                FloeSettingsSectionCard(title = null) {
                    FloeFormTextField(label = bt("低余额提醒（$unit）", "Low balance ($unit)"), value = limit,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Decimal),
                        onValueChange = { input ->
                            val normalized = input.replace(',', '.')
                            if (normalized.isEmpty() || normalized.matches(Regex("[0-9]{1,15}(\\.[0-9]{0,8})?"))) {
                                limit = normalized
                                store.threshold(account, unit, limit.toBigDecimalOrNull())
                            }
                        })
                }
            }
        }
        row.checked?.let { Note((if (row.stale(now)) bt("上次成功 ", "Last success ") else bt("更新于 ", "Updated ")) + date(it)) }
        val seconds = ((row.next(true) - now + 999) / 1000).coerceAtLeast(0)
        FloeCapsuleAction(when {
            row.busy -> bt("查询中…", "Checking…")
            seconds > 0 -> bt("$seconds 秒后可刷新", "Refresh in ${seconds}s")
            else -> bt("刷新", "Refresh")
        }, onClick = { scope.launch { store.refresh(account, true) } }, enabled = !row.busy && seconds == 0L)
    }
    val host = runCatching { java.net.URI(account.base).host }.getOrNull()
    if (host == "api.siliconflow.cn" || suggested == BalanceMethod.openRouter) {
        val uri = LocalUriHandler.current
        var linkFailed by remember { mutableStateOf(false) }
        val router = suggested == BalanceMethod.openRouter
        Note(if (router) bt("密钥额度与账户余额分别计算。", "The key limit is separate from account credits.")
             else bt("请在硅基流动官网查看余额。", "Check your balance on SiliconFlow."))
        FloeCapsuleAction(bt("前往官网", "Open dashboard"), onClick = {
            linkFailed = runCatching { uri.openUri(if (router) "https://openrouter.ai/settings/credits" else "https://cloud.siliconflow.cn") }.isFailure
        })
        if (linkFailed) Note(bt("无法打开浏览器", "Could not open browser"), true)
    }
    FloeSettingsSectionCard(title = bt("查询设置", "Query settings")) {
        if (method == null && suggested == null) {
            choices.forEach { option ->
                FloeSectionRow(onClick = { candidate = option }, title = {
                    FloeText(option.title, color = if (candidate == option) Floe.colors.accent else Floe.colors.label)
                }, trailing = { if (candidate == option) FloeText("✓", color = Floe.colors.accent) })
            }
        }
        candidate?.let { option ->
            FloeSectionRow(title = { FloeText(option.title) }, caption = option.endpoint(account.base))
            if (method == null) {
                FloeActionRow(label = bt("启用并测试查询", "Enable and test"), enabled = account.enabled,
                    onClick = { store.set(account, option); scope.launch { store.refresh(account, true) } })
            }
        }
        if (method != null) FloeActionRow(label = bt("关闭查询", "Disable checks"), onClick = { store.set(account, null) })
        else if (choices.isEmpty() && host != "api.siliconflow.cn") FloeSectionRow(title = { FloeText(bt("此地址不支持查询", "Checks unavailable for this URL")) })
    }
    Note(bt("仅使用此账户已保存的密钥。开启后，查看余额时每 10 分钟自动更新。",
        "Uses only the saved key for this account. Updates every 10 minutes while viewing balances."))
}
