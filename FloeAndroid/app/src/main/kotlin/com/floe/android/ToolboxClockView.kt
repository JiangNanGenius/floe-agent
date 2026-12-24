// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.os.SystemClock
import android.provider.Settings
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.floe.android.design.*
import kotlinx.coroutines.*
import java.io.File

@Composable
internal fun ClockPanel() {
    val context = LocalContext.current.applicationContext
    val file = remember(context) { File(context.noBackupFilesDir, "toolbox-clock-v1") }
    val scope = rememberCoroutineScope()
    val run = rememberToolRun()
    var boot by remember { mutableIntStateOf(-1) }
    var loaded by remember { mutableStateOf<ToolClock?>(null) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    fun now() = ToolMoment(SystemClock.elapsedRealtime(),System.currentTimeMillis(),boot)
    fun load() {
        busy = true
        failed = false
        run.start(scope, {
            withContext(Dispatchers.IO) {
                val count = runCatching {
                    Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT, -1)
                }.getOrDefault(-1)
                count to ToolClockArchive.load(file)
            }
        }, { busy = false; failed = true }) { (count, clock) ->
            boot = count
            loaded = clock
            busy = false
        }
    }
    LaunchedEffect(file) { load() }
    if (failed) {
        ToolStatus(toolText("无法读写计时记录。","Can’t access timer history."))
        FloeCapsuleButton(toolText("重新读取","Reload"), { load() }, enabled = !busy)
        return
    }
    val clock = loaded ?: return
    fun change(next: ToolClock) {
        if (busy || loaded !== clock) return
        busy = true
        run.start(scope, {
            withContext(Dispatchers.IO) {
                ensureActive()
                ToolClockArchive.commit(file,clock,next)
            }
        }, { busy = false; failed = true }) {
            loaded = next
            busy = false
        }
    }
    val sample by produceState(now(),clock) {
        do {
            value = now()
            if (clock.started == null && clock.timers.none { it.start != null && it.left(value) > 0 }) break
            delay(if (clock.started != null) 100L else 250L)
        } while (isActive)
    }
    val pause = toolText("暂停","Pause")
    val start = toolText("开始","Start")
    val resume = toolText("继续","Resume")
    val reset = toolText("重置","Reset")
    val running = clock.started != null
    FloeText(toolText("秒表","Stopwatch"),style = Floe.typography.bodyEmphasized)
    FloeText(ToolClock.display(clock.elapsed(sample)),style = Floe.typography.title)
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        FloeCapsuleButton(if (running) pause else if (clock.accumulated > 0) resume else start,
            { change(clock.toggle(now())) }, Modifier.weight(1f),
            enabled = !busy && (running || clock.accumulated < ToolClock.MAX), prominent = true, maxLines = 2)
        if (running) {
            FloeCapsuleButton(toolText("分段","Lap"), { change(clock.split(now())) },
                Modifier.weight(1f), enabled = !busy && clock.laps.size < 200)
        } else {
            FloeCapsuleButton(reset, { change(ToolClock(timers = clock.timers)) },
                Modifier.weight(1f), enabled = !busy && (clock.accumulated > 0 || clock.laps.isNotEmpty()))
        }
    }
    if (clock.laps.isNotEmpty()) {
        var showAll by remember { mutableStateOf(false) }
        val rows = if (showAll) clock.laps.indices.reversed().toList() else clock.laps.indices.reversed().take(3)
        FloeText(rows.joinToString("\n") { i ->
            "#" + (i+1) + "  +" + ToolClock.seconds(clock.splitTime(i)) + " s · " + ToolClock.display(clock.laps[i])
        },style = Floe.typography.evidence)
        if (clock.laps.size > 3) FloeCapsuleButton(
            if (showAll) toolText("收起","Show less") else toolText("全部分段","All laps"), { showAll = !showAll })
    }
    ToolExport(toolText("导出计时 CSV","Export times as CSV"),"text/csv","Floe-Timers.csv",clock,
        enabled = !busy) { it.write(clock.csv(now())) }
    FloeDivider()
    FloeText(toolText("倒计时","Countdowns"),style = Floe.typography.bodyEmphasized)
    clock.timers.forEachIndexed { index, timer ->
        val remaining = timer.left(sample)
        FloeText(timer.name)
        FloeText(if (remaining == 0L) toolText("计时结束","Finished") else ToolClock.display(remaining),
            style = Floe.typography.evidence)
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            val label = when {
                remaining == 0L -> toolText("重新开始","Restart")
                timer.start != null -> pause
                timer.retained == timer.duration -> start
                else -> resume
            }
            FloeCapsuleButton(label, {
                change(clock.copy(timers = clock.timers.toMutableList().apply { set(index,timer.toggle(now())) }))
            }, Modifier.weight(1f), enabled = !busy, maxLines = 2)
            if (timer.start == null || remaining == 0L) {
                FloeCapsuleButton(toolText("删除","Delete"), {
                    change(clock.copy(timers = clock.timers.toMutableList().apply { removeAt(index) }))
                }, Modifier.weight(1f), enabled = !busy)
            } else {
                FloeCapsuleButton(reset, {
                    change(clock.copy(timers = clock.timers.toMutableList().apply {
                        set(index,ToolTimer(timer.name,timer.duration))
                    }))
                }, Modifier.weight(1f), enabled = !busy)
            }
        }
    }
    if (clock.timers.size < 8) {
        var name by remember { mutableStateOf("") }
        var duration by remember { mutableStateOf("05:00") }
        val defaultTitle = toolText("倒计时","Timer") + " " + (clock.timers.size + 1)
        ToolInput(toolText("名称（可选）","Name (optional)"),name,{ name = it },64)
        ToolInput(toolText("时:分:秒","hh:mm:ss"),duration,{ duration = it },8)
        val ms = ToolClock.parseDuration(duration)
        if (ms == null) ToolStatus(toolText("请输入有效时长，例如 05:00。","Enter a duration such as 05:00."))
        FloeCapsuleButton(toolText("添加并开始","Add and start"), {
            if (ms != null && !busy) {
                val timer = ToolTimer(name.trim().ifBlank { defaultTitle },ms,start = now())
                change(clock.copy(timers = clock.timers + timer))
            }
        }, enabled = !busy && ms != null, prominent = true)
    }
}
