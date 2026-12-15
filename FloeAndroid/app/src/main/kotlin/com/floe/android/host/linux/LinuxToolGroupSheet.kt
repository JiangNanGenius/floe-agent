// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.floe.android.FloeApplication
import com.floe.android.R
import com.floe.android.design.Floe
import com.floe.android.design.FloeActionRow
import com.floe.android.design.FloeActivityIndicator
import com.floe.android.design.FloeCapsuleAction
import com.floe.android.design.FloeConfirmDialog
import com.floe.android.design.FloeIcons
import com.floe.android.design.FloeLayout
import com.floe.android.design.FloePageSheet
import com.floe.android.design.FloePrimaryAction
import com.floe.android.design.FloeSectionRow
import com.floe.android.design.FloeSettingsSectionCard
import com.floe.android.design.FloeSheetPlacement
import com.floe.android.design.FloeText
import com.floe.android.design.FloeValueRow
import com.floe.android.design.IconGlyph
import io.github.robinpcrd.cupertino.section.SectionItem
import io.github.robinpcrd.cupertino.section.SectionScope

@Composable
internal fun linuxToolsChinese(): Boolean =
    LocalConfiguration.current.locales[0].language.startsWith("zh", ignoreCase = true)

/**
 * Second-level Settings sheet for Linux tool groups and independent hardware/
 * software diagnostics. All state and async work live in the application-held
 * [LinuxToolGroupService]; dismissing this sheet never abandons an admitted
 * install or leaves a guest PTY unobserved.
 */
@Composable
internal fun LinuxToolGroupSheet(visible: Boolean, onDismiss: () -> Unit) {
    if (!visible) return
    val context = LocalContext.current
    val app = context.applicationContext as FloeApplication
    val service = remember(app) { LinuxToolGroupServices.forApp(app) }
    val state by service.state.collectAsState()
    val clipboard = LocalClipboardManager.current
    val zh = linuxToolsChinese()
    var choosingTask by rememberSaveable { mutableStateOf(false) }
    var showSources by rememberSaveable { mutableStateOf(false) }
    var confirmPlan by remember { mutableStateOf<LinuxToolPlan?>(null) }
    var diagnosticDetails by remember { mutableStateOf<LinuxDiagnosticReport?>(null) }

    LaunchedEffect(visible) {
        if (!service.state.value.busy && !service.state.value.loadingTargets) {
            service.refreshTargets()
        }
    }

    fun t(chinese: String, english: String) = if (zh) chinese else english

    val wide = LocalConfiguration.current.screenWidthDp >= 700
    FloePageSheet(
        visible = true,
        onDismiss = onDismiss,
        widthFraction = if (wide) 0.62f else 1f,
        heightFraction = if (wide) 0.88f else 0.92f,
        placement = if (wide) FloeSheetPlacement.CENTER else FloeSheetPlacement.BOTTOM,
        topInset = if (wide) 0.dp else FloeLayout.SettingsSheetTopInset,
    ) {
        Column(Modifier.fillMaxSize().padding(horizontal = if (wide) 24.dp else 16.dp)) {
            Row(
                Modifier.fillMaxWidth().padding(top = 12.dp, bottom = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                FloeText(
                    t("Linux 工具与诊断", "Linux tools & diagnostics"),
                    style = Floe.typography.title,
                    color = Floe.colors.label,
                    modifier = Modifier.weight(1f),
                )
                FloeCapsuleAction(label = stringResource(R.string.done), onClick = onDismiss)
            }
            Column(
                Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState())
                    .padding(bottom = 24.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                DestinationSection(
                    state = state,
                    zh = zh,
                    choosing = choosingTask,
                    onToggleChooser = { choosingTask = !choosingTask },
                    onSelect = { service.selectTarget(it); choosingTask = false },
                    onRefresh = { service.refreshTargets() },
                )

                FloeSettingsSectionCard(null) {
                    FloeValueRow(
                        title = t("软件源", "Package source"),
                        value = state.source.label(zh),
                        onClick = { showSources = true },
                    )
                }
                val selected = state.selectedTarget
                if (selected != null) {
                    OverviewSection(state = state, zh = zh, onCheck = { service.check() }, onCancel = { service.cancel() })
                    for (group in LinuxToolGroup.entries) {
                        LinuxToolGroupCard(
                            group = group,
                            state = state,
                            zh = zh,
                            onPrepare = { service.prepare(group) },
                            onInstall = { plan -> confirmPlan = plan },
                            onCancel = { service.cancel() },
                            onRetry = { service.prepare(group) },
                            onChooseSource = { showSources = true },
                        )
                    }
                    DiagnosticsSection(
                        state = state,
                        zh = zh,
                        onRun = { service.runDiagnostics() },
                        onCancel = { service.cancel() },
                        onRetry = { service.retry() },
                        onShowDetails = { diagnosticDetails = it },
                    )
                }
            }
        }
    }

    if (showSources) {
        FloePageSheet(
            visible = true, onDismiss = { showSources = false },
            widthFraction = if (wide) 0.52f else 1f, heightFraction = if (wide) 0.66f else 0.8f,
            placement = if (wide) FloeSheetPlacement.CENTER else FloeSheetPlacement.BOTTOM,
            topInset = if (wide) 0.dp else FloeLayout.SettingsSheetTopInset,
        ) {
            Column(Modifier.fillMaxSize().padding(16.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    FloeText(t("软件源", "Package source"), style = Floe.typography.title,
                        color = Floe.colors.label, modifier = Modifier.weight(1f))
                    FloeCapsuleAction(label = stringResource(R.string.done), onClick = { showSources = false })
                }
                FloeSettingsSectionCard(null) {
                    LinuxAptSource.entries.forEach { source ->
                        FloeSectionRow(
                            enabled = !state.busy,
                            onClick = { service.selectSource(source); showSources = false },
                            title = { FloeText(source.label(zh), style = Floe.typography.body, color = Floe.colors.label) },
                            trailing = if (source == state.source) {
                                { IconGlyph(FloeIcons.Checkmark, Floe.colors.accent, 16.dp) }
                            } else null,
                        )
                    }
                }
                FloeText(
                    if (state.busy) t("请先取消或等待当前操作完成。", "Cancel the current operation or wait for it to finish.")
                    else t("仅用于此设备的工具组，不修改终端的软件源。切换后请重新查看安装方案。",
                        "Applies to tool groups on this device. Terminal sources stay unchanged. Review your installation plan again after switching."),
                    style = Floe.typography.metadata, color = Floe.colors.secondaryLabel,
                )
            }
        }
    }

    confirmPlan?.let { plan ->
        val targetName = state.targets.firstOrNull { it.taskID == plan.targetTaskID }?.title
            ?: plan.targetTaskID.take(8)
        FloeConfirmDialog(
            title = t("确认联网安装？", "Download and install?"),
            message = buildString {
                appendLine("$targetName · ${plan.group.title(zh)}")
                appendLine(plan.source.label(zh))
                append(plan.missing.joinToString(", "))
                append("\n\n")
                append(t("软件将安装到该项目的 Linux 依赖层，安装期间请保持 Linux 运行。", "Packages install into this project's Linux dependency layer. Keep Linux running during installation."))
            },
            confirmLabel = t("确认安装", "Install"),
            dismissLabel = stringResource(R.string.cancel),
            onConfirm = { confirmPlan = null; service.confirmInstall(plan) },
            onDismiss = { confirmPlan = null },
        )
    }

    diagnosticDetails?.let { report ->
        FloeConfirmDialog(
            title = "${report.probe.title(zh)} · ${report.outcome.label(zh)}",
            message = report.details,
            confirmLabel = stringResource(R.string.linux_failure_copy),
            dismissLabel = stringResource(R.string.close),
            onConfirm = {
                clipboard.setText(AnnotatedString(report.details))
                diagnosticDetails = null
            },
            onDismiss = { diagnosticDetails = null },
        )
    }
}

@Composable
private fun DestinationSection(
    state: LinuxToolServiceState,
    zh: Boolean,
    choosing: Boolean,
    onToggleChooser: () -> Unit,
    onSelect: (String) -> Unit,
    onRefresh: () -> Unit,
) {
    fun t(chinese: String, english: String) = if (zh) chinese else english
    FloeSettingsSectionCard(
        title = t("安装位置", "Destination"),
        caption = {
            FloeText(
                t("请明确选择已有工作区的普通任务；软件安装到该项目的 Linux 依赖层，不影响其他任务。",
                    "Choose an ordinary task with a workspace. Packages install into that project's Linux layer without affecting other tasks."),
                style = Floe.typography.metadata,
                color = Floe.colors.secondaryLabel,
            )
        },
    ) {
        when {
            state.loadingTargets && state.targets.isEmpty() -> FloeSectionRow(title = {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    FloeActivityIndicator()
                    FloeText(t("正在读取任务…", "Loading tasks…"), color = Floe.colors.secondaryLabel)
                }
            })
            state.targetsError != null -> {
                FloeSectionRow(title = {
                    FloeText(errorCopy(state.targetsError, zh), style = Floe.typography.body, color = Floe.colors.destructive)
                })
                FloeActionRow(stringResource(R.string.retry), onClick = onRefresh, enabled = !state.busy)
            }
            state.targetsLoaded && state.targets.isEmpty() -> FloeSectionRow(title = {
                FloeText(
                    t("没有可用的普通任务。请先创建任务，并在该任务中打开一次终端完成工作区准备。",
                        "No ordinary tasks yet. Create a task and open its terminal once to prepare its workspace."),
                    color = Floe.colors.secondaryLabel,
                )
            })
            else -> {
                FloeValueRow(
                    title = t("任务", "Task"),
                    value = state.selectedTarget?.title ?: t("请选择", "Choose"),
                    onClick = onToggleChooser,
                )
                if (choosing || state.selectedTaskID == null) {
                    state.targets.forEach { target ->
                        val selected = target.taskID == state.selectedTaskID
                        FloeSectionRow(
                            onClick = { onSelect(target.taskID) },
                            enabled = !state.busy,
                            title = {
                                FloeText(
                                    target.title,
                                    style = Floe.typography.body,
                                    color = Floe.colors.label,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            },
                            trailing = if (selected) {
                                { IconGlyph(FloeIcons.Checkmark, Floe.colors.accent, 16.dp) }
                            } else null,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun OverviewSection(
    state: LinuxToolServiceState,
    zh: Boolean,
    onCheck: () -> Unit,
    onCancel: () -> Unit,
) {
    fun t(chinese: String, english: String) = if (zh) chinese else english
    val activeEntry = LinuxToolGroup.entries.firstOrNull { state.groups[it]?.phase != null }
    val activeStatus = activeEntry?.let { state.groups[it] }
    val checkNotice = state.groups[LinuxToolGroup.BASICS]?.takeIf { it.notice == LinuxToolNotice.CHECK_COMPLETE }
    FloeSettingsSectionCard(
        title = t("组件检查", "Component check"),
        caption = {
            FloeText(
                t("检查会按需启动所选任务的 Linux，只读取版本与占用；查看安装方案会联网更新软件源索引。",
                    "Checks start the selected task's Linux on demand and only read versions and sizes. Reviewing a plan refreshes package lists online."),
                style = Floe.typography.metadata,
                color = Floe.colors.secondaryLabel,
            )
        },
    ) {
        FloeActionRow(
            label = t("检查已安装版本", "Check installed versions"),
            onClick = onCheck,
            enabled = !state.busy,
            testTag = "linux.tools.check",
        )
        if (activeEntry != null && activeStatus != null) {
            ActivePhaseRow(phase = activeStatus.phase, zh = zh, canCancel = activeStatus.canCancel, onCancel = onCancel,
                detail = if (activeStatus.phase == LinuxToolPhase.REFRESHING_INDEX) state.source.label(zh) else null)
            val start = activeStatus.indexStartedNanos
            if (activeStatus.phase == LinuxToolPhase.REFRESHING_INDEX && start != null) {
                IndexProgressHint(start, zh)
            }
        }
        if (checkNotice != null && activeEntry == null) {
            FloeSectionRow(title = {
                FloeText(noticeCopy(checkNotice.notice!!, zh), style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
            })
        }
        val details = state.groups[LinuxToolGroup.BASICS]?.details.orEmpty()
        if (details.isNotEmpty() && activeEntry == null) {
            BoundedDetailsRow(details = details, zh = zh)
        }
    }
}

@Composable
private fun LinuxToolGroupCard(
    group: LinuxToolGroup,
    state: LinuxToolServiceState,
    zh: Boolean,
    onPrepare: () -> Unit,
    onInstall: (LinuxToolPlan) -> Unit,
    onCancel: () -> Unit,
    onRetry: () -> Unit,
    onChooseSource: () -> Unit,
) {
    fun t(chinese: String, english: String) = if (zh) chinese else english
    val status = state.groups[group] ?: LinuxToolGroupState()
    val installed = status.installed
    val missing = group.inventoryNames.filter { installed?.get(it) == null }
    val knownBytes = group.inventoryNames.mapNotNull { installed?.get(it)?.sizeBytes }
    val totalBytes = if (installed != null && knownBytes.isNotEmpty()) knownBytes.sum() else null
    var expanded by rememberSaveable(group.wire) { mutableStateOf(false) }
    var showDependencies by rememberSaveable(group.wire) { mutableStateOf(false) }
    val busy = state.busy

    FloeSettingsSectionCard(title = group.title(zh)) {
        FloeSectionRow(title = {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                FloeText(group.summary(zh), style = Floe.typography.body, color = Floe.colors.label)
                FloeText(
                    group.verifyCommands.joinToString(" · "),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                )
            }
        })
        if (installed != null) {
            val countLabel = "${group.inventoryNames.size - missing.size}/${group.inventoryNames.size}"
            val sizeLabel = totalBytes?.let { " · ${LinuxToolGroupCatalog.formatByteSize(it)}" }.orEmpty()
            FloeValueRow(
                title = t("已安装", "Installed"),
                value = countLabel + sizeLabel,
                onClick = { expanded = !expanded },
            )
            if (expanded) {
                group.inventoryNames.forEach { name ->
                    val info = installed[name]
                    val value = if (info == null) t("未安装", "Missing")
                    else info.version + (info.sizeBytes?.let { " · ${LinuxToolGroupCatalog.formatByteSize(it)}" }.orEmpty())
                    FloeValueRow(title = name, value = value)
                }
            }
        }
        if (status.phase != null) {
            ActivePhaseRow(phase = status.phase, zh = zh, canCancel = status.canCancel, onCancel = onCancel)
        }
        val plan = status.plan?.takeUnless { status.failed }
        if (plan != null && status.phase == null) {
            FloeValueRow(title = t("将安装", "To install"), value = plan.missing.joinToString(", "))
            FloeValueRow(
                title = t("预计下载", "Estimated download"),
                value = plan.downloadBytes?.let { LinuxToolGroupCatalog.formatByteSize(it) } ?: t("暂时无法估算", "Estimate unavailable"),
            )
            FloeValueRow(
                title = t("新增占用", "Additional storage"),
                value = plan.diskBytes?.let { LinuxToolGroupCatalog.formatByteSize(it) } ?: t("暂时无法估算", "Estimate unavailable"),
            )
            if (plan.dependencies.isNotEmpty()) {
                FloeValueRow(
                    title = t("新增与更新的依赖", "New & upgraded dependencies"),
                    value = t("${plan.dependencies.size} 项", "${plan.dependencies.size}"),
                    onClick = { showDependencies = !showDependencies },
                )
                if (showDependencies) {
                    FloeSectionRow(title = {
                        FloeText(plan.dependencies.joinToString(", "), style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                    })
                }
            }
            FloeSectionRow(title = {
                FloeText(
                    t("下载阶段可取消；解包配置阶段不可中断，请保持 Linux 运行。",
                        "Download can be cancelled; unpacking and configuration cannot be interrupted. Keep Linux running."),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                )
            })
            SectionItem(title = {
                FloePrimaryAction(
                    label = t("安装缺少的组件", "Install missing components"),
                    onClick = { onInstall(plan) },
                    modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
                    enabled = !busy,
                )
            })
        } else if (status.phase == null) {
            FloeActionRow(
                label = when {
                    installed == null -> t("检查并查看方案", "Check & review")
                    missing.isEmpty() -> t("验证组件", "Verify components")
                    else -> t("查看安装方案（缺少 ${missing.size} 项）", "Review installation (${missing.size} missing)")
                },
                onClick = onPrepare,
                enabled = !busy,
                testTag = "linux.tools.review.${group.wire}",
            )
        }
        if (status.notice != null && status.phase == null && plan == null && status.notice != LinuxToolNotice.CHECK_COMPLETE) {
            FloeSectionRow(title = {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    FloeText(
                        status.failureCode?.takeIf { it.startsWith("repo_") || it == "exit_100" }?.let { errorCopy(it, zh) }
                            ?: noticeCopy(status.notice, zh),
                        style = Floe.typography.metadata,
                        color = if (status.failed) Floe.colors.destructive else Floe.colors.secondaryLabel,
                    )
                    if (status.failed && (status.failureCode?.startsWith("repo_") == true || status.failureCode == "exit_100")) {
                        FloeCapsuleAction(label = t("切换软件源", "Switch package source"), onClick = onChooseSource, enabled = !busy)
                    }
                    if (status.failed) {
                        FloeCapsuleAction(label = stringResource(R.string.retry), onClick = onRetry, enabled = !busy)
                    }
                }
            })
        }
        if ((status.details.isNotEmpty() || status.failureCode != null) && status.phase == null) {
            BoundedDetailsRow(details = status.details, zh = zh, failureCode = status.failureCode)
        }
        if (group == LinuxToolGroup.GRAPHICS) {
            FloeSectionRow(title = {
                FloeText(
                    t("图形诊断工具不包含桌面或显示服务。", "Graphics diagnostics do not include a desktop or display server."),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                )
            })
        }
    }
}

@Composable
private fun DiagnosticsSection(
    state: LinuxToolServiceState,
    zh: Boolean,
    onRun: () -> Unit,
    onCancel: () -> Unit,
    onRetry: () -> Unit,
    onShowDetails: (LinuxDiagnosticReport) -> Unit,
) {
    fun t(chinese: String, english: String) = if (zh) chinese else english
    val diagnostics = state.diagnostics
    FloeSettingsSectionCard(
        title = t("性能与能力诊断", "Performance & diagnostics"),
        caption = {
            FloeText(
                t("CPU、内存和存储在设备上实测；图形与视频明确区分软件处理与硬件加速；计算区分 CPU 与 GPU。",
                    "CPU, memory and storage are measured on device. Graphics and video distinguish software from hardware; compute separates CPU from GPU."),
                style = Floe.typography.metadata,
                color = Floe.colors.secondaryLabel,
            )
        },
    ) {
        FloeActionRow(
            label = if (diagnostics.running) t("正在诊断…", "Running diagnostics…") else t("运行硬件与软件诊断", "Run hardware & software diagnostics"),
            onClick = onRun,
            enabled = !state.busy,
            testTag = "linux.tools.diagnostics",
            trailing = { if (diagnostics.running) FloeActivityIndicator() },
        )
        if (diagnostics.running) {
            ActivePhaseRow(
                phase = LinuxToolPhase.RUNNING_DIAGNOSTICS,
                detail = diagnostics.current?.title(zh),
                zh = zh,
                canCancel = diagnostics.canCancel,
                onCancel = onCancel,
            )
        }
        if (diagnostics.failed && !diagnostics.running) {
            FloeSectionRow(title = {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    FloeText(
                        t("诊断未完成。请检查 Linux 状态后重试。", "Diagnostics did not finish. Check Linux status and retry."),
                        style = Floe.typography.metadata,
                        color = Floe.colors.destructive,
                    )
                    FloeCapsuleAction(label = stringResource(R.string.retry), onClick = onRetry, enabled = !state.busy)
                }
            })
        }
        if (diagnostics.failed && !diagnostics.running && diagnostics.failureCode != null) {
            BoundedDetailsRow(details = diagnostics.failureCode, zh = zh)
        }
        LinuxDiagnosticProbe.entries.forEach { probe ->
            val report = diagnostics.reports[probe]
            FloeSectionRow(
                onClick = if (report != null && report.details.isNotEmpty()) ({ onShowDetails(report) }) else null,
                title = {
                    Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
                        FloeText(probe.title(zh), style = Floe.typography.body, color = Floe.colors.label)
                        FloeText(
                            report?.summary(zh) ?: t("未检查", "Not checked"),
                            style = Floe.typography.metadata,
                            color = Floe.colors.secondaryLabel,
                        )
                    }
                },
                trailing = if (report != null) {
                    {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            FloeText(
                                report.outcome.label(zh),
                                style = Floe.typography.metadata,
                                color = outcomeColor(report.outcome),
                            )
                            if (report.details.isNotEmpty()) {
                                IconGlyph(FloeIcons.ChevronForward, Floe.colors.tertiaryLabel, 14.dp)
                            }
                        }
                    }
                } else null,
            )
        }
    }
}

@Composable
private fun SectionScope.ActivePhaseRow(
    phase: LinuxToolPhase?,
    zh: Boolean,
    canCancel: Boolean,
    onCancel: () -> Unit,
    detail: String? = null,
) {
    FloeSectionRow(title = {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            FloeActivityIndicator()
            FloeText(
                listOfNotNull(phase?.let { phaseCopy(it, zh) }, detail).joinToString(" · "),
                style = Floe.typography.metadata,
                color = Floe.colors.label,
                modifier = Modifier.weight(1f),
            )
            if (canCancel) {
                FloeCapsuleAction(label = stringResource(R.string.cancel), onClick = onCancel)
            }
        }
    })
}

@Composable
private fun BoundedDetailsRow(details: String, zh: Boolean, failureCode: String? = null) {
    val clipboard = LocalClipboardManager.current
    var open by rememberSaveable(details.hashCode()) { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().padding(vertical = 4.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
            FloeCapsuleAction(
                label = stringResource(if (open) R.string.close else R.string.linux_failure_details),
                onClick = { open = !open },
            )
            if (open) {
                FloeCapsuleAction(
                    label = stringResource(R.string.linux_failure_copy),
                    onClick = { clipboard.setText(AnnotatedString(listOfNotNull(failureCode, details).joinToString("\n"))) },
                )
            }
        }
        if (open) {
            FloeText(
                listOfNotNull(failureCode, details).joinToString("\n"),
                style = Floe.typography.evidence,
                color = Floe.colors.secondaryLabel,
            )
        }
    }
}

@Composable
private fun outcomeColor(outcome: LinuxDiagnosticOutcome): Color = when (outcome) {
    LinuxDiagnosticOutcome.HARDWARE -> Floe.colors.accent
    LinuxDiagnosticOutcome.SOFTWARE,
    LinuxDiagnosticOutcome.ENUMERATED,
    LinuxDiagnosticOutcome.UNAVAILABLE,
    LinuxDiagnosticOutcome.MISSING -> Floe.colors.pending
    LinuxDiagnosticOutcome.FAILED -> Floe.colors.destructive
}

private fun phaseCopy(phase: LinuxToolPhase, zh: Boolean): String = when (phase) {
    LinuxToolPhase.CONNECTING -> if (zh) "正在启动所选 Linux…" else "Starting the selected Linux…"
    LinuxToolPhase.CHECKING -> if (zh) "正在检查版本…" else "Checking versions…"
    LinuxToolPhase.REFRESHING_INDEX -> if (zh) "正在更新软件源索引…" else "Refreshing package lists…"
    LinuxToolPhase.ESTIMATING -> if (zh) "正在估算依赖与空间…" else "Estimating dependencies and storage…"
    LinuxToolPhase.DOWNLOADING -> if (zh) "正在下载软件包…" else "Downloading packages…"
    LinuxToolPhase.INSTALLING -> if (zh) "正在安装，请保持 Linux 运行…" else "Installing. Keep Linux running…"
    LinuxToolPhase.VERIFYING -> if (zh) "正在验证组件…" else "Verifying components…"
    LinuxToolPhase.CANCELLING -> if (zh) "正在取消…" else "Cancelling…"
    LinuxToolPhase.RUNNING_DIAGNOSTICS -> if (zh) "正在实测…" else "Measuring…"
}

private fun noticeCopy(notice: LinuxToolNotice, zh: Boolean): String = when (notice) {
    LinuxToolNotice.CHECK_COMPLETE -> if (zh) "检查完成。" else "Check complete."
    LinuxToolNotice.REVIEW_PLAN -> if (zh) "请确认安装方案。" else "Review the installation plan."
    LinuxToolNotice.VERIFIED -> if (zh) "验证已完成，组件可用。" else "Verification complete. Components are usable."
    LinuxToolNotice.INSTALLED_VERIFIED -> if (zh) "安装和可用性验证已完成。" else "Installed and verified."
    LinuxToolNotice.CANCELLED -> if (zh) "已取消。可重新检查组件。" else "Cancelled. Check components again to refresh."
    LinuxToolNotice.COMPONENTS_CHANGED -> if (zh) "组件已变更，请重新检查。" else "Components changed. Check again."
    LinuxToolNotice.FAILED -> if (zh) "未完成。请查看详情，检查网络、软件源和剩余空间后重试。" else "Couldn’t finish. Check details, connection, package sources and free space, then retry."
}

private fun errorCopy(code: String, zh: Boolean): String = when (code) {
    "repo_timeout" -> if (zh) "连接软件源超时，请检查网络或切换软件源。" else "The package source timed out. Check your network or switch sources."
    "repo_index" -> if (zh) "软件源刷新失败，请检查网络或切换软件源。" else "Couldn’t refresh package lists. Check your network or switch sources."
    "repo_preview" -> if (zh) "当前软件源无法生成安装方案，请查看详情或切换软件源。" else "Couldn’t prepare an installation plan. Check details or switch sources."
    "exit_100" -> if (zh) "软件包操作失败，请查看详情或切换软件源。" else "Package operation failed. Check details or switch sources."
    "repo_unsupported" -> if (zh) "环境与镜像不匹配，请使用环境原有配置。" else "This mirror requires Debian 12. Use the environment’s own sources."
    "repo_signature", "repo_tls" -> if (zh) "无法验证软件源。请检查日期和网络，或切换软件源。" else "Can’t verify the package source. Check the date and network or switch sources."
    "repo_space" -> if (zh) "空间不足，请清理后重试。" else "Free up storage and try again."
    "runtime_unavailable" -> if (zh) "本地运行时尚未就绪，请稍后重试。" else "The local runtime is not ready yet. Try again shortly."
    "engine_unbound", "engine_unqualified" -> if (zh) "Linux 执行通道尚未就绪，请先在任务中打开一次终端。" else "The Linux execution lane is not ready. Open a terminal in a task once first."
    "workspace_unbound" -> if (zh) "该任务尚未准备工作区，请先在任务中打开一次终端。" else "This task has no prepared workspace yet. Open its terminal once first."
    "engine_busy" -> if (zh) "Linux 正有其他终端或任务在运行，请结束后再试。" else "Another terminal or task is using Linux. Close it and try again."
    "superseded" -> if (zh) "运行环境已变化，请重新检查。" else "The runtime changed. Check again."
    "workspace_refused", "workspace_changed" -> if (zh) "无法确认该任务的工作区归属。" else "Couldn’t verify this task’s workspace ownership."
    "targets_unreadable" -> if (zh) "无法读取任务列表，请重试。" else "Couldn’t read the task list. Try again."
    else -> if (zh) "操作未完成（$code）。" else "The operation did not finish ($code)."
}

@Composable
private fun SectionScope.IndexProgressHint(start: Long, zh: Boolean) {
    var seconds by remember(start) { mutableStateOf(0L) }
    LaunchedEffect(start) {
        while (true) {
            seconds = (System.nanoTime() - start).coerceAtLeast(0L) / 1_000_000_000L
            kotlinx.coroutines.delay(1_000)
        }
    }
    if (seconds >= 10L) {
        FloeSectionRow(title = {
            FloeText(
                if (zh) "已用 $seconds 秒。下载慢时可取消，切换软件源后重新查看方案。"
                else "Elapsed ${seconds}s. If the download is slow, cancel, switch package sources and review again.",
                style = Floe.typography.metadata, color = Floe.colors.secondaryLabel,
            )
        })
    }
}

private fun LinuxAptSource.label(zh: Boolean): String = when (this) {
    LinuxAptSource.ENVIRONMENT -> if (zh) "环境原有配置" else "Environment default"
    LinuxAptSource.DEBIAN -> if (zh) "Debian 官方" else "Debian official"
    LinuxAptSource.USTC -> if (zh) "中国科学技术大学" else "USTC"
    LinuxAptSource.TUNA -> if (zh) "清华大学" else "Tsinghua University"
    LinuxAptSource.ALIYUN -> if (zh) "阿里云" else "Alibaba Cloud"
}
