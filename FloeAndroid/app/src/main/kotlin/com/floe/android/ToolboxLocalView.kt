// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.Alignment
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.dp
import com.floe.android.design.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.Locale

internal enum class LocalUtility(
    val icon: ImageVector, val zh: String, val en: String, val hintZh: String, val hintEn: String,
) {
    CALC(FloeIcons.Gauge, "计算与换算","Calculator and converter","科学计算与九类单位换算","Scientific calculator and nine unit categories"),
    JSON(FloeIcons.Document, "JSON 格式化","JSON formatter","格式化、压缩与排序","Format, compact and sort"),
    TEXT(FloeIcons.Terminal, "文本编码","Text encoding","Base64 与 URL 编解码","Base64 and URL components"),
    FILE(FloeIcons.ShieldCheck, "文件校验","File checksum","计算并比较 SHA-256","Calculate and compare SHA-256"),
    QR(FloeIcons.Photo, "二维码","QR code","从图片识别或生成二维码","Read from an image or generate a QR code"),
    TIMER(FloeIcons.Clock,"秒表与倒计时","Stopwatch and timers","分段、倒计时与导出","Record laps and export times"),
    MEASURE(FloeIcons.Photo,"图片比例测量","Photo measure","参照标定与读数","Measure with a known length"),
    SCANNER(FloeIcons.Document,"多页文稿","Multi-page document","将多张图片整理为 PDF","Arrange images into a PDF");

    @Composable fun title() = toolText(zh, en)
    @Composable fun caption() = toolText(hintZh, hintEn)
}

@Composable
internal fun toolText(zh: String, en: String): String {
    val locales = LocalConfiguration.current.locales
    return if ((locales[0] ?: Locale.getDefault()).language == "zh") zh else en
}

@Composable
internal fun LocalUtilityPage(tool: LocalUtility) {
    Column(Modifier.fillMaxWidth().imePadding(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        when (tool) {
            LocalUtility.CALC -> CalculatorPanel()
            LocalUtility.JSON, LocalUtility.TEXT -> key(tool) { TransformPanel(tool == LocalUtility.JSON) }
            LocalUtility.FILE -> ChecksumPanel()
            LocalUtility.QR -> QrPanel()
            LocalUtility.TIMER -> ClockPanel()
            LocalUtility.MEASURE -> PhotoPanel()
            LocalUtility.SCANNER -> ScanPanel()
        }
    }
}

@Composable
internal fun rememberToolRun(): ToolboxRun {
    val run = remember { ToolboxRun() }
    DisposableEffect(run) { onDispose { run.cancel() } }
    return run
}

@Composable
internal fun ToolStatus(label: String) {
    FloeText(label, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
}

@Composable
internal fun ToolInput(
    label: String, value: String, change: (String) -> Unit, limit: Int = ToolboxText.LIMIT,
    enabled: Boolean = true, lines: Int = 1, monospaced: Boolean = false,
) {
    var oversized by remember { mutableStateOf(false) }
    FloePlainFormField(label, value, { candidate ->
        oversized = candidate.length > limit
        // Never process a truncated paste. Keep only the prior draft, clearing its old output.
        change(if (oversized) value else candidate)
    },
        enabled = enabled, singleLine = lines == 1, minLines = minOf(3, lines),
        maxLines = lines, isError = oversized, monospaced = monospaced)
    if (oversized) ToolStatus(toolText("内容过长，已保留原输入。","Too long. The previous input was kept."))
}

@Composable
internal fun ToolChoices(label: String, choices: List<String>, selection: Int, select: (Int) -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        FloeText(label, style = Floe.typography.bodyEmphasized)
        Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())
            .semantics { contentDescription = label }, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            choices.forEachIndexed { index, value ->
                FloeChoiceChip(value, index == selection, { select(index) })
            }
        }
    }
}

@Suppress("DEPRECATION")
@Composable
internal fun ToolOutput(text: String) {
    val clipboard = LocalClipboardManager.current
    var copied by remember(text) { mutableStateOf<Boolean?>(null) }
    SelectionContainer {
        FloeText(text, Modifier.fillMaxWidth().heightIn(max = 240.dp).verticalScroll(rememberScrollState()),
            style = Floe.typography.evidence)
    }
    FloeCapsuleButton(when (copied) {
        true -> toolText("已复制","Copied")
        false -> toolText("复制失败，重试","Copy failed. Retry")
        null -> toolText("复制结果","Copy result")
    }, { copied = runCatching { clipboard.setText(AnnotatedString(text)) }.isSuccess })
}

@Composable
private fun CalculatorKeys(expression: String, update: (String) -> Unit) {
    val focus = LocalFocusManager.current
    val rows = listOf(
        listOf("AC","⌫","(",")","^"),
        listOf("sin","cos","tan","√","π"),
        listOf("ln","log","x²","e","±"),
        listOf("7","8","9","÷","×"),
        listOf("4","5","6","+","−"),
        listOf("1","2","3","0","."),
    )
    BoxWithConstraints(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
        val minKey = 54f * LocalDensity.current.fontScale.coerceAtLeast(1f)
        val columns = (maxWidth.value / minKey).toInt().coerceIn(1,5)
        Column(Modifier.widthIn(max = 540.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            rows.flatten().chunked(columns).forEach { keys ->
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    keys.forEach { symbol ->
                        val name = when (symbol) {
                            "AC" -> toolText("清空","Clear")
                            "⌫" -> toolText("退格","Backspace")
                            "±" -> toolText("切换正负","Toggle sign")
                            "√" -> toolText("平方根","Square root")
                            "x²" -> toolText("平方","Square")
                            else -> symbol
                        }
                        Box(
                            Modifier.weight(1f).heightIn(min = 48.dp)
                                .background(Floe.colors.fillTertiary, FloeLayout.SidebarSelectionShape)
                                .clickable(role = Role.Button) {
                                    focus.clearFocus()
                                    update(ToolboxMath.press(expression, symbol))
                                }.semantics { contentDescription = name },
                            contentAlignment = Alignment.Center,
                        ) { FloeText(symbol) }
                    }
                }
            }
        }
    }
}

@Composable
private fun CalculatorPanel() {
    var conversion by remember { mutableStateOf(false) }
    var expression by remember { mutableStateOf("") }
    var radians by remember { mutableStateOf(false) }
    var number by remember { mutableStateOf("") }
    var category by remember { mutableStateOf(ToolboxMath.Quantity.LENGTH) }

    ToolChoices(toolText("模式","Mode"), listOf(toolText("计算","Calculate"),toolText("换算","Convert")),
        if (conversion) 1 else 0) { conversion = it == 1 }
    if (!conversion) {
        var result by remember(expression, radians) { mutableStateOf<Result<Double>?>(null) }
        ToolInput(toolText("算式","Expression"), expression, { result = null; expression = it }, 512, monospaced = true)
        ToolChoices(toolText("角度","Angles"), listOf(toolText("角度制","Degrees"),toolText("弧度制","Radians")),
            if (radians) 1 else 0) { radians = it == 1 }
        if (result?.isFailure == true) ToolStatus(toolText("请检查算式或数值范围。","Check the expression or numeric range."))
        result?.getOrNull()?.let { value ->
            val text = ToolboxMath.display(value)
            ToolOutput(text)
            FloeCapsuleButton(toolText("带入换算","Use in converter"), { number = text; conversion = true })
        }
        val focus = LocalFocusManager.current
        FloeCapsuleButton(toolText("计算","Calculate"), {
            focus.clearFocus()
            result = runCatching { ToolboxMath.evaluate(expression, radians) }
        }, enabled = expression.isNotBlank(), prominent = true)
        CalculatorKeys(expression) { expression = it }
    } else {
        val categories = ToolboxMath.Quantity.entries
        ToolChoices(toolText("类型","Category"), categories.map { toolText(it.zh,it.en) }, category.ordinal) {
            category = categories[it]
        }
        ToolInput(toolText("数值","Value"), number, { number = it }, 128)
        key(category) {
            var from by remember { mutableIntStateOf(0) }
            var to by remember { mutableIntStateOf(1) }
            val units = category.symbols
            ToolChoices(toolText("从","From"),units,from) { from = it }
            ToolChoices(toolText("换算为","To"),units,to) { to = it }
            if (number.isNotBlank()) {
                val value = runCatching {
                    require(number.length <= 128)
                    category.convert(number.trim().toDouble(),units[from],units[to])
                }.getOrNull()
                if (value != null) ToolOutput(ToolboxMath.display(value) + " " + units[to])
                else ToolStatus(toolText("请检查数值。","Check the value."))
            }
        }
    }
}

@Composable
private fun TransformPanel(json: Boolean) {
    val choices = if (json) TextOperation.entries.take(3) else TextOperation.entries.drop(3)
    var draft by remember { mutableStateOf(TransformDraft("", choices.first())) }
    var error by remember { mutableStateOf<Exception?>(null) }
    var busy by remember { mutableStateOf(false) }
    val run = rememberToolRun()
    val scope = rememberCoroutineScope()
    fun update(next: TransformDraft) {
        run.cancel()
        busy = false
        error = null
        draft = next
    }
    ToolInput(toolText("输入","Input"), draft.input, {
        update(draft.edit(it))
    }, lines = 8, monospaced = true)
    ToolChoices(toolText("转换方式","Conversion"), choices.map { toolText(it.zh,it.en) },
        choices.indexOf(draft.operation)) { update(draft.change(choices[it])) }
    FloeCapsuleButton(if (busy) toolText("取消","Cancel") else toolText("转换","Convert"), {
        val cancelOnly = busy
        update(draft.copy(output = null))
        if (cancelOnly) return@FloeCapsuleButton
        val snapshot = draft
        busy = true
        run.start(scope, {
            withContext(Dispatchers.Default) { ToolboxText.transform(snapshot.input, snapshot.operation) }
        }, { busy = false; error = it }) {
            draft = snapshot.copy(output = it)
            busy = false
        }
    }, enabled = draft.input.isNotEmpty(), prominent = true)
    when (val problem = error) {
        null -> Unit
        is JsonPosition -> ToolStatus(toolText("第 " + problem.line + " 行，第 " + problem.column + " 列有误",
            "Invalid JSON at line " + problem.line + ", column " + problem.column))
        is ToolLimit -> ToolStatus(toolText("内容过长或嵌套过深。","Text too long or nested too deeply."))
        else -> ToolStatus(toolText("请检查输入格式和 UTF-8 编码。","Check the format and UTF-8 encoding."))
    }
    draft.output?.let { result ->
        ToolOutput(result)
        FloeCapsuleButton(toolText("用作输入","Use as input"), { update(draft.reuse()) })
    }
    draft.undo?.let { previous ->
        FloeCapsuleButton(toolText("还原输入","Restore input"), { update(previous) })
    }
}
