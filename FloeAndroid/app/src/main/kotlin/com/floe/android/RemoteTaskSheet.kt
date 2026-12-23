// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.floe.android.core.devicelink.DeviceRemoteApproval
import com.floe.android.core.devicelink.DeviceRemoteApprovalDecision
import com.floe.android.core.devicelink.DeviceRemoteFileGrantScope
import com.floe.android.core.devicelink.DeviceRemoteQuestion
import com.floe.android.core.devicelink.DeviceRemoteQuestionAnswer
import com.floe.android.core.devicelink.DeviceRemoteQuestionItem
import com.floe.android.core.devicelink.DeviceRemoteQuestionSelectionMode
import com.floe.android.core.devicelink.DeviceRemoteRunPhase
import com.floe.android.core.devicelink.DeviceRemoteRunSnapshot
import com.floe.android.core.devicelink.DeviceRemoteTaskDetail
import com.floe.android.core.devicelink.DeviceRemoteTaskSummary
import com.floe.android.core.devicelink.DeviceRemoteTerminalOutcome
import com.floe.android.core.devicelink.DeviceRemoteTerminalReceipt
import com.floe.android.core.devicelink.DeviceRemoteToolGrantScope
import com.floe.android.design.Floe
import com.floe.android.design.FloeActionRow
import com.floe.android.design.FloeActivityIndicator
import com.floe.android.design.FloeBadgePill
import com.floe.android.design.FloeBadgeTone
import com.floe.android.design.FloeChoiceChip
import com.floe.android.design.FloeConfirmDialog
import com.floe.android.design.FloeDivider
import com.floe.android.design.FloeFormTextField
import com.floe.android.design.FloeIcons
import com.floe.android.design.FloePageSheet
import com.floe.android.design.FloePrimaryAction
import com.floe.android.design.FloeSectionRow
import com.floe.android.design.FloeSettingsSectionCard
import com.floe.android.design.FloeStatusLine
import com.floe.android.design.FloeText
import com.floe.android.design.FloeToolbarIconButton
import com.floe.android.design.FloeUnavailableView
import com.floe.android.design.IconGlyph
import com.floe.android.host.devicesync.DeviceHistoryPeer
import com.floe.android.host.devicesync.DeviceHistorySyncHost
import com.floe.android.host.devicesync.DeviceRemoteAction
import com.floe.android.host.devicesync.DeviceRemoteListAvailability
import com.floe.android.host.devicesync.DeviceRemoteNotice
import com.floe.android.host.devicesync.DeviceRemoteTaskDetailController
import com.floe.android.host.devicesync.DeviceRemoteTaskListController
import io.github.robinpcrd.cupertino.section.SectionScope
import java.text.DateFormat
import java.util.Date
import java.util.UUID
import kotlinx.coroutines.launch

/**
 * Foreground-only remote task list for a paired Mac. Read-only refreshes run
 * while the sheet is visible and the app is resumed; legacy peers and peers
 * that have not granted remote control get distinct, honest empty states.
 */
@Composable
internal fun RemoteTaskListSheet(
    host: DeviceHistorySyncHost,
    peer: DeviceHistoryPeer,
    onDismiss: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val controller = remember(host, peer.id) {
        DeviceRemoteTaskListController(host, peer.id, scope)
    }
    val listState by controller.state.collectAsState()
    val hostState by host.state.collectAsState()
    val peerPaired = hostState.preferences.enabled && hostState.preferences.peers.any { it.id == peer.id }
    val lifecycleOwner = LocalLifecycleOwner.current
    val context = LocalContext.current

    LaunchedEffect(controller) { controller.setVisible(true) }
    LaunchedEffect(peerPaired) {
        if (!peerPaired) controller.invalidate()
    }
    DisposableEffect(controller, lifecycleOwner) {
        val app = context.applicationContext as? FloeApplication
        controller.setForeground(
            app?.isActivityInForeground() != false &&
                lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED),
        )
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> controller.setForeground(app?.isActivityInForeground() != false)
                Lifecycle.Event.ON_PAUSE -> controller.setForeground(false)
                else -> Unit
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            controller.setVisible(false)
            controller.setForeground(false)
        }
    }

    var selectedTask by remember(peer.id) { mutableStateOf<DeviceRemoteTaskSummary?>(null) }
    val listAvailability = listState.availability

    RemoteSheetFrame(
        title = peer.name,
        onDismiss = onDismiss,
        actions = {
            FloeToolbarIconButton(
                icon = FloeIcons.Refresh,
                contentDescription = stringResource(R.string.device_remote_tasks_refresh),
                onClick = { scope.launch { controller.refresh() } },
                enabled = listAvailability != DeviceRemoteListAvailability.LOADING,
            )
        },
    ) {
        when (listAvailability) {
            DeviceRemoteListAvailability.LOADING -> RemoteLoadingView(stringResource(R.string.device_remote_tasks_connecting))
            DeviceRemoteListAvailability.REQUIRES_PEER_UPDATE -> FloeUnavailableView(
                icon = FloeIcons.InfoCircle,
                title = stringResource(R.string.device_remote_tasks_update_title),
                description = stringResource(R.string.device_remote_tasks_update_hint),
            )
            DeviceRemoteListAvailability.REQUIRES_HOST_AUTHORIZATION -> FloeUnavailableView(
                icon = FloeIcons.ShieldAlert,
                title = stringResource(R.string.device_remote_tasks_auth_title),
                description = stringResource(R.string.device_remote_tasks_auth_hint),
            )
            DeviceRemoteListAvailability.UNPAIRED -> FloeUnavailableView(
                icon = FloeIcons.WarningTriangle,
                title = stringResource(R.string.device_remote_tasks_unpaired_title),
                description = stringResource(R.string.device_remote_tasks_unpaired_hint),
            )
            DeviceRemoteListAvailability.FAILED -> FloeUnavailableView(
                icon = FloeIcons.WarningTriangle,
                title = stringResource(R.string.device_remote_tasks_failed_title),
                description = stringResource(R.string.device_remote_tasks_failed_hint),
                action = {
                    FloePrimaryAction(
                        label = stringResource(R.string.retry),
                        onClick = { scope.launch { controller.refresh() } },
                        enabled = peerPaired,
                    )
                },
            )
            DeviceRemoteListAvailability.READY -> Column(
                Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp)
                    .testTag("deviceRemoteControl.taskList"),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                if (listState.connectionLost) {
                    FloeStatusLine(
                        icon = FloeIcons.WarningTriangle,
                        text = stringResource(R.string.device_remote_tasks_connection_lost),
                        color = Floe.colors.pending,
                    )
                }
                FloeSettingsSectionCard(
                    title = null,
                    caption = { RemoteCaption(stringResource(R.string.device_remote_tasks_footer)) },
                ) {
                    if (listState.tasks.isEmpty()) {
                        FloeSectionRow(
                            title = {
                                FloeText(
                                    stringResource(R.string.device_remote_tasks_empty),
                                    color = Floe.colors.secondaryLabel,
                                )
                            },
                        )
                    }
                    listState.tasks.forEach { task ->
                        FloeSectionRow(
                            modifier = Modifier.testTag("deviceRemoteControl.task.${task.id}"),
                            onClick = { selectedTask = task },
                            enabled = peerPaired,
                            title = {
                                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                    FloeText(task.title, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                    task.preview?.takeIf { it.isNotEmpty() }?.let { preview ->
                                        FloeText(
                                            preview,
                                            style = Floe.typography.metadata,
                                            color = Floe.colors.secondaryLabel,
                                            maxLines = 2,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                            },
                            trailing = {
                                RemoteTaskBadge(task)
                                androidx.compose.foundation.Image(
                                    imageVector = FloeIcons.ChevronForward,
                                    contentDescription = null,
                                    colorFilter = androidx.compose.ui.graphics.ColorFilter.tint(Floe.colors.tertiaryLabel),
                                    modifier = Modifier.height(14.dp),
                                )
                            },
                        )
                    }
                    if (listState.hasMore) {
                        FloeActionRow(
                            label = stringResource(R.string.device_remote_tasks_load_more, listState.totalCount),
                            onClick = { scope.launch { controller.loadMore() } },
                            enabled = !listState.isLoadingMore,
                            modifier = Modifier.testTag("deviceRemoteControl.loadMore"),
                            trailing = {
                                if (listState.isLoadingMore) FloeActivityIndicator()
                            },
                        )
                    }
                }
            }
        }
    }

    val canViewTask = peerPaired && listAvailability == DeviceRemoteListAvailability.READY
    LaunchedEffect(canViewTask) { if (!canViewTask) selectedTask = null }
    selectedTask?.takeIf { canViewTask }?.let { task ->
        RemoteTaskDetailSheet(
            host = host,
            peer = peer,
            taskId = task.id,
            title = task.title,
            onDismiss = { selectedTask = null },
        )
    }
}

/** Live detail sheet: status, approvals, questions, output, guidance and confirmed stop. */
@Composable
internal fun RemoteTaskDetailSheet(
    host: DeviceHistorySyncHost,
    peer: DeviceHistoryPeer,
    taskId: UUID,
    title: String,
    onDismiss: () -> Unit,
    gateway: com.floe.android.host.devicesync.DeviceRemoteTaskGateway = host,
) {
    val scope = rememberCoroutineScope()
    val controller = remember(gateway, peer.id, taskId) {
        DeviceRemoteTaskDetailController(gateway, peer.id, taskId, scope)
    }
    val detailState by controller.state.collectAsState()
    val hostState by host.state.collectAsState()
    val peerPaired = hostState.preferences.enabled && hostState.preferences.peers.any { it.id == peer.id }
    val lifecycleOwner = LocalLifecycleOwner.current
    val context = LocalContext.current

    LaunchedEffect(controller) { controller.setVisible(true) }
    LaunchedEffect(peerPaired) {
        if (!peerPaired) controller.invalidate()
    }
    DisposableEffect(controller, lifecycleOwner) {
        val app = context.applicationContext as? FloeApplication
        controller.setForeground(
            app?.isActivityInForeground() != false &&
                lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED),
        )
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> controller.setForeground(app?.isActivityInForeground() != false)
                Lifecycle.Event.ON_PAUSE -> controller.setForeground(false)
                else -> Unit
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            controller.setVisible(false)
            controller.setForeground(false)
        }
    }

    val detail = detailState.detail
    val runID = detail?.run?.runID
    var steerText by remember(controller, runID) { mutableStateOf("") }
    var confirmsStop by remember(controller, runID, detailState.connectionLost) { mutableStateOf(false) }

    RemoteSheetFrame(
        title = if (detailState.failed) stringResource(R.string.device_remote_detail_unavailable_title) else title,
        onDismiss = onDismiss,
        actions = {
            FloeToolbarIconButton(
                icon = FloeIcons.Refresh,
                contentDescription = stringResource(R.string.device_remote_tasks_refresh),
                onClick = { scope.launch { controller.refresh() } },
            )
        },
    ) {
        when {
            detail != null -> RemoteDetailContent(
                results = {
                    if (gateway is com.floe.android.host.devicesync.ProjectTaskGateway &&
                        !detail.isRunning && !detailState.connectionLost) {
                        (detail.lastTerminal?.runID ?: detail.run?.runID)?.let { run ->
                            DeviceTaskResults(host, peer.id, gateway, taskId, run)
                        }
                    }
                },
                detail = detail,
                isStopping = detailState.isStopping,
                actionInFlight = detailState.actionInFlight,
                connectionLost = detailState.connectionLost,
                notice = detailState.notice?.let { remoteNoticeText(it) },
                steerText = steerText,
                onSteerTextChange = { steerText = it },
                canInteract = detailState.canInteractWithRun && peerPaired,
                onResolveApproval = { approval, decision ->
                    scope.launch { controller.resolveApproval(approval, decision) }
                },
                onAnswerQuestion = { question, item, answer ->
                    scope.launch { controller.answerQuestion(question, item, answer) }
                },
                onCancelQuestion = { question ->
                    scope.launch { controller.cancelQuestion(question) }
                },
                onSendGuidance = {
                    val draft = steerText
                    scope.launch {
                        if (controller.steer(draft, runID) && steerText == draft) steerText = ""
                    }
                },
                onRequestStop = { confirmsStop = true },
            )
            detailState.failed -> FloeUnavailableView(
                icon = FloeIcons.WarningTriangle,
                title = stringResource(R.string.device_remote_detail_unavailable_title),
                description = stringResource(R.string.device_remote_detail_unavailable_hint),
            )
            else -> RemoteLoadingView(stringResource(R.string.device_remote_detail_loading))
        }
    }

    if (confirmsStop && detail != null && !detailState.failed) {
        FloeConfirmDialog(
            title = stringResource(R.string.device_remote_stop_confirm_title),
            message = detail.title,
            confirmLabel = stringResource(R.string.device_remote_stop_task),
            dismissLabel = stringResource(R.string.cancel),
            onConfirm = {
                confirmsStop = false
                scope.launch { controller.stopTask(runID) }
            },
            onDismiss = { confirmsStop = false },
        )
    }
}

@Composable
private fun RemoteSheetFrame(
    title: String,
    onDismiss: () -> Unit,
    actions: @Composable () -> Unit = {},
    content: @Composable () -> Unit,
) {
    FloePageSheet(
        visible = true,
        onDismiss = onDismiss,
        widthFraction = if (LocalConfiguration.current.screenWidthDp < 600) 1f else .76f,
        heightFraction = .88f,
    ) {
        Column(Modifier.fillMaxSize()) {
            Row(
                Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 16.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                FloeText(title, style = Floe.typography.title, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                DeviceLinkBetaBadge()
                actions()
                FloeToolbarIconButton(FloeIcons.ChevronDown, stringResource(R.string.done), onClick = onDismiss)
            }
            FloeDivider()
            Box(Modifier.weight(1f).fillMaxWidth()) { content() }
        }
    }
}

@Composable
private fun RemoteLoadingView(label: String) {
    Column(
        Modifier.fillMaxSize().testTag("deviceRemoteControl.loading"),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        FloeActivityIndicator()
        Spacer(Modifier.height(12.dp))
        FloeText(label, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
    }
}

@Composable
private fun RemoteCaption(text: String) {
    FloeText(text, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
}

@Composable
private fun RemoteTaskBadge(task: DeviceRemoteTaskSummary) {
    when {
        task.stopping -> FloeBadgePill(stringResource(R.string.device_remote_status_stopping), FloeBadgeTone.PENDING)
        task.hasPendingApproval -> FloeBadgePill(stringResource(R.string.device_remote_status_approval), FloeBadgeTone.PENDING)
        task.hasPendingQuestion -> FloeBadgePill(stringResource(R.string.device_remote_status_question), FloeBadgeTone.ACCENT)
        task.isRunning -> FloeBadgePill(stringResource(R.string.device_remote_status_running), FloeBadgeTone.SUCCESS)
    }
}

@Composable
private fun RemoteDetailContent(
    results: @Composable () -> Unit,
    detail: DeviceRemoteTaskDetail,
    isStopping: Boolean,
    actionInFlight: Boolean,
    connectionLost: Boolean,
    notice: String?,
    steerText: String,
    onSteerTextChange: (String) -> Unit,
    canInteract: Boolean,
    onResolveApproval: (DeviceRemoteApproval, DeviceRemoteApprovalDecision) -> Unit,
    onAnswerQuestion: (DeviceRemoteQuestion, DeviceRemoteQuestionItem, DeviceRemoteQuestionAnswer) -> Unit,
    onCancelQuestion: (DeviceRemoteQuestion) -> Unit,
    onSendGuidance: () -> Unit,
    onRequestStop: () -> Unit,
) {
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp)
            .testTag("deviceRemoteControl.taskDetail"),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (connectionLost) {
            FloeStatusLine(
                icon = FloeIcons.WarningTriangle,
                text = stringResource(R.string.device_remote_tasks_connection_lost),
                color = Floe.colors.pending,
            )
        }
        notice?.let {
            FloeSettingsSectionCard(null) {
                FloeSectionRow(
                    modifier = Modifier.testTag("deviceRemoteControl.notice"),
                    title = { FloeText(it, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel) },
                )
            }
        }
        RemoteStatusCard(detail, isStopping, actionInFlight)
        results()
        detail.pendingApproval?.let { approval ->
            key(approval.id) {
                RemoteApprovalCard(
                    approval = approval,
                    isBusy = actionInFlight || isStopping || connectionLost,
                    onResolve = { decision -> onResolveApproval(approval, decision) },
                )
            }
        }
        detail.pendingQuestion?.let { question ->
            question.currentQuestion?.let { item ->
                key(question.cardIdentity) {
                    RemoteQuestionCard(
                        question = question,
                        item = item,
                        isBusy = actionInFlight || isStopping || connectionLost,
                        onSubmit = { answer -> onAnswerQuestion(question, item, answer) },
                        onCancel = { onCancelQuestion(question) },
                    )
                }
            }
        }
        detail.run?.let { run ->
            RemoteOutputCard(run)
            if (run.isActive) {
                RemoteGuidanceCard(
                    steerText = steerText,
                    onSteerTextChange = onSteerTextChange,
                    enabled = canInteract,
                    onSend = onSendGuidance,
                )
                FloeSettingsSectionCard(null) {
                    FloeActionRow(
                        label = stringResource(R.string.device_remote_stop_task),
                        onClick = onRequestStop,
                        enabled = canInteract && !run.stopping,
                        modifier = Modifier.testTag("deviceRemoteControl.stop"),
                    )
                }
            }
        }
        if (detail.run == null && detail.lastTerminal == null) {
            FloeSettingsSectionCard(null) {
                FloeSectionRow(title = { FloeText(stringResource(R.string.device_remote_no_active_run), color = Floe.colors.secondaryLabel) })
            }
        }
    }
}

@Composable
private fun RemoteStatusCard(detail: DeviceRemoteTaskDetail, isStopping: Boolean, actionInFlight: Boolean) {
    val run = detail.run
    val terminal = detail.lastTerminal
    FloeSettingsSectionCard(stringResource(R.string.device_remote_section_status)) {
        when {
            run != null && run.isActive -> FloeSectionRow(
                title = {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        when {
                            isStopping || run.stopping -> {
                                FloeActivityIndicator(Modifier.testTag("deviceRemoteControl.stopping"))
                                FloeText(stringResource(R.string.device_remote_stopping_progress))
                            }
                            actionInFlight -> {
                                FloeActivityIndicator()
                                FloeText(stringResource(R.string.device_remote_working))
                            }
                            else -> FloeText(remotePhaseText(run))
                        }
                    }
                },
                trailing = {
                    FloeText(
                        DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(run.startedAtMillis)),
                        style = Floe.typography.metadata,
                        color = Floe.colors.secondaryLabel,
                    )
                },
            )
            terminal != null && terminal.confirmed -> FloeSectionRow(
                modifier = Modifier.testTag("deviceRemoteControl.stopped"),
                title = {
                    FloeStatusLine(
                        icon = FloeIcons.CheckCircle,
                        text = remoteTerminalText(terminal),
                        color = if (terminal.outcome == DeviceRemoteTerminalOutcome.COMPLETED) Floe.colors.success else Floe.colors.secondaryLabel,
                        style = Floe.typography.body,
                    )
                },
            )
            else -> FloeSectionRow(
                title = { FloeText(stringResource(R.string.device_remote_not_running), color = Floe.colors.secondaryLabel) },
            )
        }
    }
}

@Composable
private fun RemoteOutputCard(run: DeviceRemoteRunSnapshot) {
    var showReasoning by remember { mutableStateOf(false) }
    var showTools by remember { mutableStateOf(false) }
    var showQueued by remember { mutableStateOf(false) }
    FloeSettingsSectionCard(stringResource(R.string.device_remote_section_output)) {
        run.prompt?.takeIf { it.isNotEmpty() }?.let { prompt ->
            FloeSectionRow(
                title = {
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        FloeText(stringResource(R.string.device_remote_prompt), style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                        SelectionContainer {
                            FloeText(prompt, maxLines = 4, overflow = TextOverflow.Ellipsis)
                        }
                    }
                },
            )
        }
        FloeSectionRow(
            title = {
                if (run.answerText.isEmpty()) {
                    FloeText(
                        stringResource(if (run.awaitingModel) R.string.device_remote_waiting_output else R.string.device_remote_no_output),
                        color = Floe.colors.secondaryLabel,
                    )
                } else {
                    SelectionContainer {
                        FloeText(
                            run.answerText,
                            modifier = Modifier.heightIn(max = 260.dp).verticalScroll(rememberScrollState())
                                .testTag("deviceRemoteControl.output"),
                        )
                    }
                }
            },
        )
        if (run.answerTruncated || run.reasoningTruncated) {
            FloeSectionRow(
                title = {
                    FloeText(
                        stringResource(R.string.device_remote_truncated_hint),
                        style = Floe.typography.metadata,
                        color = Floe.colors.secondaryLabel,
                    )
                },
            )
        }
        if (run.reasoningText.isNotEmpty()) {
            FloeSectionRow(
                onClick = { showReasoning = !showReasoning },
                title = { FloeText(stringResource(R.string.device_remote_reasoning)) },
                trailing = {
                    IconGlyph(if (showReasoning) FloeIcons.ChevronDown else FloeIcons.ChevronForward, Floe.colors.secondaryLabel, 16.dp)
                },
            )
            if (showReasoning) {
                FloeSectionRow(
                    title = {
                        SelectionContainer {
                            FloeText(
                                run.reasoningText,
                                style = Floe.typography.evidence,
                                modifier = Modifier.heightIn(max = 160.dp).verticalScroll(rememberScrollState()),
                            )
                        }
                    },
                )
            }
        }
        if (run.toolActivities.isNotEmpty()) {
            FloeSectionRow(
                onClick = { showTools = !showTools },
                title = { FloeText(stringResource(R.string.device_remote_tool_activity, run.toolActivities.size)) },
                trailing = {
                    IconGlyph(if (showTools) FloeIcons.ChevronDown else FloeIcons.ChevronForward, Floe.colors.secondaryLabel, 16.dp)
                },
            )
            if (showTools) {
                run.toolActivities.forEach { activity ->
                    FloeSectionRow(
                        title = {
                            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    FloeText(activity.toolName, style = Floe.typography.metadata, modifier = Modifier.weight(1f))
                                    FloeText(activity.state, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                                }
                                activity.summary?.takeIf { it.isNotEmpty() }?.let {
                                    FloeText(it, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel, maxLines = 3, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        },
                    )
                }
            }
        }
        if (run.queuedInputs.isNotEmpty()) {
            FloeSectionRow(
                onClick = { showQueued = !showQueued },
                title = { FloeText(stringResource(R.string.device_remote_queued_input, run.queuedInputs.size)) },
                trailing = {
                    IconGlyph(if (showQueued) FloeIcons.ChevronDown else FloeIcons.ChevronForward, Floe.colors.secondaryLabel, 16.dp)
                },
            )
            if (showQueued) {
                run.queuedInputs.forEach { input ->
                    FloeSectionRow(
                        title = { FloeText(input.text, style = Floe.typography.metadata, maxLines = 3, overflow = TextOverflow.Ellipsis) },
                    )
                }
            }
        }
    }
}

@Composable
private fun RemoteGuidanceCard(
    steerText: String,
    onSteerTextChange: (String) -> Unit,
    enabled: Boolean,
    onSend: () -> Unit,
) {
    FloeSettingsSectionCard(
        stringResource(R.string.device_remote_section_guidance),
        caption = { RemoteCaption(stringResource(R.string.device_remote_guidance_hint)) },
    ) {
        FloeFormTextField(
            label = stringResource(R.string.device_remote_guidance_placeholder),
            value = steerText,
            onValueChange = { if (it.encodeToByteArray().size <= 16_384) onSteerTextChange(it) },
            enabled = enabled,
            singleLine = false,
            minLines = 2,
            maxLines = 5,
            modifier = Modifier.testTag("deviceRemoteControl.steerInput"),
        )
        FloeActionRow(
            label = stringResource(R.string.device_remote_send_guidance),
            onClick = onSend,
            enabled = enabled && steerText.isNotBlank(),
            modifier = Modifier.testTag("deviceRemoteControl.sendSteer"),
        )
    }
}

@Composable
private fun RemoteApprovalCard(
    approval: DeviceRemoteApproval,
    isBusy: Boolean,
    onResolve: (DeviceRemoteApprovalDecision) -> Unit,
) {
    var rememberFile by remember(approval.id) { mutableStateOf<DeviceRemoteFileGrantScope?>(null) }
    var rememberTool by remember(approval.id) { mutableStateOf<DeviceRemoteToolGrantScope?>(null) }
    var showDetails by remember(approval.id) { mutableStateOf(false) }

    FloeSettingsSectionCard(stringResource(R.string.device_remote_approval_required)) {
        FloeSectionRow(
            leading = { androidx.compose.foundation.Image(FloeIcons.HandRaised, null, colorFilter = androidx.compose.ui.graphics.ColorFilter.tint(Floe.colors.pending), modifier = Modifier.height(20.dp)) },
            title = {
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    FloeText(approval.actionTitle ?: remoteDefaultActionTitle(approval.toolName), style = Floe.typography.bodyEmphasized)
                    FloeText(approval.toolName, style = Floe.typography.evidence, color = Floe.colors.secondaryLabel)
                    if (approval.reason.isNotEmpty()) {
                        FloeText(approval.reason, color = Floe.colors.secondaryLabel)
                    }
                    approval.path?.takeIf { it.isNotEmpty() }?.let {
                        SelectionContainer { FloeText(it, style = Floe.typography.evidence) }
                    }
                }
            },
        )
        val previous = approval.previousText
        val replacement = approval.text
        if ((!previous.isNullOrEmpty() && replacement != null) || !replacement.isNullOrEmpty()) {
            FloeSectionRow(
                onClick = { showDetails = !showDetails },
                title = {
                    FloeText(
                        stringResource(
                            if (!previous.isNullOrEmpty() && replacement != null) R.string.device_remote_review_replacement
                            else R.string.device_remote_review_details,
                        ),
                    )
                },
                trailing = { IconGlyph(if (showDetails) FloeIcons.ChevronDown else FloeIcons.ChevronForward, Floe.colors.secondaryLabel, 16.dp) },
            )
            if (showDetails) {
                if (!previous.isNullOrEmpty() && replacement != null) {
                    RemotePreviewBlock(stringResource(R.string.device_remote_original), previous)
                    RemotePreviewBlock(stringResource(R.string.device_remote_replacement), replacement)
                } else if (!replacement.isNullOrEmpty()) {
                    RemotePreviewBlock(null, replacement)
                }
            }
        }
        if (approval.rememberFileScopes.isNotEmpty()) {
            FloeSectionRow(
                title = { FloeText(stringResource(R.string.device_remote_remember_file)) },
            )
            FloeSectionRow(
                modifier = Modifier.testTag("deviceRemoteControl.rememberFile"),
                title = {
                    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        RemoteScopeChip(stringResource(R.string.device_remote_just_once), rememberFile == null) { rememberFile = null }
                        if (DeviceRemoteFileGrantScope.TASK in approval.rememberFileScopes) {
                            RemoteScopeChip(stringResource(R.string.device_remote_scope_task), rememberFile == DeviceRemoteFileGrantScope.TASK) {
                                rememberFile = DeviceRemoteFileGrantScope.TASK
                            }
                        }
                        if (DeviceRemoteFileGrantScope.WORKSPACE in approval.rememberFileScopes) {
                            RemoteScopeChip(stringResource(R.string.device_remote_scope_project), rememberFile == DeviceRemoteFileGrantScope.WORKSPACE) {
                                rememberFile = DeviceRemoteFileGrantScope.WORKSPACE
                            }
                        }
                    }
                },
            )
        }
        if (approval.rememberToolScopes.isNotEmpty()) {
            FloeSectionRow(
                title = { FloeText(stringResource(R.string.device_remote_remember_tool)) },
            )
            FloeSectionRow(
                modifier = Modifier.testTag("deviceRemoteControl.rememberTool"),
                title = {
                    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        RemoteScopeChip(stringResource(R.string.device_remote_just_once), rememberTool == null) { rememberTool = null }
                        if (DeviceRemoteToolGrantScope.TASK in approval.rememberToolScopes) {
                            RemoteScopeChip(stringResource(R.string.device_remote_scope_task), rememberTool == DeviceRemoteToolGrantScope.TASK) {
                                rememberTool = DeviceRemoteToolGrantScope.TASK
                            }
                        }
                        if (DeviceRemoteToolGrantScope.PROJECT in approval.rememberToolScopes) {
                            RemoteScopeChip(stringResource(R.string.device_remote_scope_project), rememberTool == DeviceRemoteToolGrantScope.PROJECT) {
                                rememberTool = DeviceRemoteToolGrantScope.PROJECT
                            }
                        }
                        if (DeviceRemoteToolGrantScope.SESSION in approval.rememberToolScopes) {
                            RemoteScopeChip(stringResource(R.string.device_remote_scope_session), rememberTool == DeviceRemoteToolGrantScope.SESSION) {
                                rememberTool = DeviceRemoteToolGrantScope.SESSION
                            }
                        }
                    }
                },
            )
        }
        FloeSectionRow(
            title = {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    FloeText(
                        stringResource(R.string.device_remote_deny),
                        color = if (isBusy) Floe.colors.secondaryLabel else Floe.colors.destructive,
                        modifier = Modifier
                            .weight(1f)
                            .heightIn(min = 48.dp)
                            .clickable(enabled = !isBusy, role = Role.Button) { onResolve(DeviceRemoteApprovalDecision.DENY) }
                            .testTag("deviceRemoteControl.deny")
                            .padding(vertical = 12.dp),
                    )
                    Spacer(Modifier.weight(1f))
                    FloePrimaryAction(
                        label = stringResource(R.string.device_remote_allow),
                        onClick = { onResolve(DeviceRemoteApprovalDecision.allow(rememberFile, rememberTool)) },
                        enabled = !isBusy && approval.canAllow,
                        modifier = Modifier.testTag("deviceRemoteControl.allow"),
                    )
                }
            },
        )
    }
}

@Composable
private fun SectionScope.RemotePreviewBlock(title: String?, text: String) {
    FloeSectionRow(
        title = {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                title?.let { FloeText(it, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel) }
                SelectionContainer {
                    FloeText(
                        text.take(24_000),
                        style = Floe.typography.evidence,
                        modifier = Modifier.heightIn(max = 150.dp).verticalScroll(rememberScrollState()),
                    )
                }
            }
        },
    )
}

@Composable
private fun RemoteScopeChip(label: String, selected: Boolean, onClick: () -> Unit) {
    FloeChoiceChip(label = label, selected = selected, onClick = onClick)
}

@Composable
private fun RemoteQuestionCard(
    question: DeviceRemoteQuestion,
    item: DeviceRemoteQuestionItem,
    isBusy: Boolean,
    onSubmit: (DeviceRemoteQuestionAnswer) -> Unit,
    onCancel: () -> Unit,
) {
    var selected by remember(question.cardIdentity) { mutableStateOf<Set<String>>(emptySet()) }
    var customText by remember(question.cardIdentity) { mutableStateOf("") }
    var noteText by remember(question.cardIdentity) { mutableStateOf("") }

    val draftAnswer = remember(item.questionID, item.revision, selected, customText, noteText) {
        if (item.isTextOnly) {
            DeviceRemoteQuestionAnswer(freeText = noteText)
        } else {
            val custom = customText.trim { it.isWhitespace() }
            val ordered = item.options.map { it.id }.filter { it in selected }
            DeviceRemoteQuestionAnswer(
                selectedOptionIDs = if (custom.isEmpty()) ordered else if (item.selectionMode == DeviceRemoteQuestionSelectionMode.SINGLE) emptyList() else ordered,
                freeText = noteText,
                customText = custom.ifEmpty { null },
            )
        }
    }
    val isComplete = remember(draftAnswer, item.revision) {
        runCatching { item.validated(draftAnswer) }.isSuccess
    }

    FloeSettingsSectionCard(stringResource(R.string.device_remote_question_required)) {
        if (question.isCredentialQuestion) {
            FloeSectionRow(
                leading = { androidx.compose.foundation.Image(FloeIcons.Key, null, colorFilter = androidx.compose.ui.graphics.ColorFilter.tint(Floe.colors.pending), modifier = Modifier.height(18.dp)) },
                title = {
                    FloeText(
                        stringResource(R.string.device_remote_credential_warning),
                        style = Floe.typography.metadata,
                        color = Floe.colors.pending,
                    )
                },
            )
        }
        FloeSectionRow(title = { FloeText(item.text, style = Floe.typography.bodyEmphasized) })
        item.options.forEach { option ->
            val checked = option.id in selected
            FloeSectionRow(
                modifier = Modifier
                    .toggleable(
                        value = checked,
                        enabled = !isBusy,
                        role = if (item.selectionMode == DeviceRemoteQuestionSelectionMode.SINGLE) Role.RadioButton else Role.Checkbox,
                        onValueChange = {
                            selected = if (item.selectionMode == DeviceRemoteQuestionSelectionMode.SINGLE) {
                                if (checked) emptySet() else {
                                    customText = ""
                                    setOf(option.id)
                                }
                            } else {
                                if (checked) selected - option.id else selected + option.id
                            }
                        },
                    )
                    .testTag("deviceRemoteControl.option.${option.id}"),
                title = {
                    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        FloeText(if (checked) "✓  ${option.label}" else option.label)
                        option.detail?.takeIf { it.isNotEmpty() }?.let {
                            FloeText(it, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                        }
                    }
                },
            )
        }
        if (item.options.isNotEmpty()) {
            FloeFormTextField(
                label = stringResource(R.string.device_remote_custom_answer),
                value = customText,
                onValueChange = { customText = it.take(8_192) },
                enabled = !isBusy,
                modifier = Modifier.testTag("deviceRemoteControl.customAnswer"),
            )
        }
        if (item.isTextOnly || item.allowsFreeText) {
            FloeFormTextField(
                label = stringResource(if (item.isTextOnly) R.string.device_remote_type_answer else R.string.device_remote_optional_note),
                value = noteText,
                onValueChange = { noteText = it.take(8_192) },
                enabled = !isBusy,
                singleLine = false,
                minLines = 2,
                maxLines = 5,
                modifier = Modifier.testTag("deviceRemoteControl.answerText"),
            )
        }
        item.deadlineAtMillis?.let { deadline ->
            FloeSectionRow(
                title = {
                    FloeText(
                        stringResource(
                            R.string.device_remote_deadline,
                            DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(deadline)),
                        ),
                        style = Floe.typography.metadata,
                        color = Floe.colors.secondaryLabel,
                    )
                },
            )
        }
        FloeSectionRow(
            title = {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    FloeText(
                        stringResource(R.string.device_remote_decline),
                        color = if (isBusy) Floe.colors.secondaryLabel else Floe.colors.destructive,
                        modifier = Modifier
                            .heightIn(min = 48.dp)
                            .clickable(enabled = !isBusy, role = Role.Button, onClick = onCancel)
                            .padding(vertical = 12.dp),
                    )
                    Spacer(Modifier.weight(1f))
                    FloePrimaryAction(
                        label = stringResource(R.string.device_remote_submit_answer),
                        onClick = { onSubmit(draftAnswer) },
                        enabled = !isBusy && isComplete,
                        modifier = Modifier.testTag("deviceRemoteControl.submitAnswer"),
                    )
                }
            },
        )
    }
}

@Composable
private fun remoteDefaultActionTitle(toolName: String): String = stringResource(
    when (toolName) {
        "exec.shell", "exec_shell" -> R.string.device_remote_action_shell
        "workspace.createFile", "workspace_createFile" -> R.string.device_remote_action_create_file
        "workspace.replaceText", "workspace_replaceText" -> R.string.device_remote_action_replace_text
        "workspace.applyPatch", "workspace_applyPatch" -> R.string.device_remote_action_apply_patch
        "workspace.writeFile", "workspace_writeFile", "workspace.appendFile", "workspace_appendFile" -> R.string.device_remote_action_write_file
        "agent.delegate", "delegate" -> R.string.device_remote_action_delegate
        else -> R.string.device_remote_action_default
    },
)

@Composable
private fun remotePhaseText(run: DeviceRemoteRunSnapshot): String = stringResource(
    when {
        run.phase == DeviceRemoteRunPhase.CANCELLING -> R.string.device_remote_stopping_progress
        run.reconnectAttempt != null -> R.string.device_remote_reconnecting_model
        run.awaitingModel -> R.string.device_remote_waiting_model
        else -> R.string.device_remote_status_running
    },
)

@Composable
private fun remoteTerminalText(terminal: DeviceRemoteTerminalReceipt): String = stringResource(
    when (terminal.outcome) {
        DeviceRemoteTerminalOutcome.COMPLETED -> R.string.device_remote_terminal_completed
        DeviceRemoteTerminalOutcome.CANCELLED -> R.string.device_remote_terminal_cancelled
        DeviceRemoteTerminalOutcome.FAILED, DeviceRemoteTerminalOutcome.ABORTED_BEFORE_DISPATCH -> R.string.device_remote_terminal_failed
        DeviceRemoteTerminalOutcome.INTERRUPTED -> R.string.device_remote_terminal_interrupted
        DeviceRemoteTerminalOutcome.BLOCKED -> R.string.device_remote_terminal_blocked
        DeviceRemoteTerminalOutcome.PAUSED -> R.string.device_remote_terminal_paused
        DeviceRemoteTerminalOutcome.UNKNOWN -> R.string.device_remote_terminal_unknown
    },
)

@Composable
private fun remoteNoticeText(notice: DeviceRemoteNotice): String = when (notice) {
    DeviceRemoteNotice.Stopped -> stringResource(R.string.device_remote_notice_stopped)
    DeviceRemoteNotice.Revoked -> stringResource(R.string.device_remote_notice_revoked)
    DeviceRemoteNotice.RunEndedBeforeGuidance -> stringResource(R.string.device_remote_notice_run_ended)
    is DeviceRemoteNotice.Unconfirmed -> stringResource(
        when (notice.action) {
            DeviceRemoteAction.APPROVAL -> R.string.device_remote_notice_unconfirmed_approval
            DeviceRemoteAction.DENIAL -> R.string.device_remote_notice_unconfirmed_denial
            DeviceRemoteAction.ANSWER -> R.string.device_remote_notice_unconfirmed_answer
            DeviceRemoteAction.DECLINE -> R.string.device_remote_notice_unconfirmed_decline
            DeviceRemoteAction.GUIDANCE -> R.string.device_remote_notice_unconfirmed_guidance
            DeviceRemoteAction.STOP -> R.string.device_remote_notice_unconfirmed_stop
        },
    )
    is DeviceRemoteNotice.Failed -> stringResource(
        when (notice.action) {
            DeviceRemoteAction.APPROVAL -> R.string.device_remote_notice_failed_approval
            DeviceRemoteAction.DENIAL -> R.string.device_remote_notice_failed_denial
            DeviceRemoteAction.ANSWER -> R.string.device_remote_notice_failed_answer
            DeviceRemoteAction.DECLINE -> R.string.device_remote_notice_failed_decline
            DeviceRemoteAction.GUIDANCE -> R.string.device_remote_notice_failed_guidance
            DeviceRemoteAction.STOP -> R.string.device_remote_notice_failed_stop
        },
    )
}
