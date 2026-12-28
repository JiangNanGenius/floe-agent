// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.content.Context
import android.graphics.Typeface
import android.text.Layout
import android.util.TypedValue
import android.view.ViewGroup
import android.widget.ScrollView
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.activity.compose.LocalActivity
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
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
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
import com.floe.android.host.devicesync.ProjectTaskGateway
import com.floe.android.host.devicesync.RemoteAnswerCard
import com.floe.android.host.devicesync.RemoteAnswerRotationSlot
import com.floe.android.host.devicesync.completedResultRun
import com.floe.android.host.devicesync.editOther
import com.floe.android.host.devicesync.hasInactiveOther
import com.floe.android.host.devicesync.reviewKey
import com.floe.android.host.devicesync.submission
import com.floe.android.host.devicesync.togglePreset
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

internal class RemoteAnswerRotation : ViewModel() {
    val slot = RemoteAnswerRotationSlot()
    override fun onCleared() = slot.clear()
}

private class QuestionEdits(source: DeviceRemoteQuestionAnswer?) {
    var draft by mutableStateOf(source ?: DeviceRemoteQuestionAnswer())
    var abandoned = false
    val dirty get() = draft.selectedOptionIDs.isNotEmpty() || !draft.customText.isNullOrEmpty() || !draft.freeText.isNullOrEmpty()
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
    projectCaption: String? = null,
    projectCurrent: Boolean = true,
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
    // Keep only the outcome hint while the result card is offline.
    val saveFeedback = remember(controller, peerPaired, detail?.completedResultRun) {
        mutableStateOf(DeviceResultSaveFeedback.NONE)
    }
    val activity = LocalActivity.current as? ComponentActivity
    val rotation = remember(activity) {
        activity?.let { ViewModelProvider(it)[RemoteAnswerRotation::class.java].slot }
    }
    val project = (gateway as? ProjectTaskGateway)?.project
    fun currentCard(snapshot: DeviceRemoteTaskDetail?): RemoteAnswerCard? {
        if (snapshot?.pendingQuestion == null || !peerPaired || !gateway.isPaired(peer.id)) return null
        return RemoteAnswerCard.from(peer.id, host.answerDraftScope(peer.id, project), taskId, snapshot)
    }
    val card = currentCard(detail)
    val edits = remember(controller, card) { QuestionEdits(rotation?.matching(card)) }
    var confirmLeave by remember(controller, card) { mutableStateOf(false) }
    DisposableEffect(controller, card, detail != null, detailState.failed, rotation) {
        // Wait for real task progress before consuming the one retained answer.
        if (detail != null || detailState.failed) rotation?.clear()
        onDispose {
            if (activity?.isChangingConfigurations == true && card != null && edits.dirty && !edits.abandoned) {
                val live = controller.state.value
                if (!live.actionInFlight && !live.failed && currentCard(live.detail) == card) {
                    rotation?.keep(card, edits.draft)
                }
            }
        }
    }
    var steerText by remember(controller, runID) { mutableStateOf("") }
    var confirmsStop by remember(controller, runID, detailState.connectionLost, detailState.decisionEpoch, projectCurrent) { mutableStateOf(false) }

    RemoteSheetFrame(
        subtitle = when {
            projectCaption == null || detailState.failed -> null
            !projectCurrent || !peerPaired || detailState.connectionLost ->
                stringResource(R.string.device_project_code_refresh)
            else -> projectCaption
        },
        title = if (detailState.failed) stringResource(R.string.device_remote_detail_unavailable_title) else title,
        onDismiss = {
            if (card != null && edits.dirty) confirmLeave = true
            else {
                rotation?.clear()
                onDismiss()
            }
        },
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
                questionEdits = edits.takeIf { card != null },
                results = results@{
                    if (gateway is com.floe.android.host.devicesync.ProjectTaskGateway && peerPaired) {
                        if (!projectCurrent || detailState.connectionLost) {
                            if (detail.completedResultRun != null) {
                                SyncCaption(stringResource(saveFeedback.value.label))
                            }
                            return@results
                        }
                        if (detailState.failedWithoutOutput) {
                            SyncCaption(stringResource(R.string.device_remote_failure_no_detail))
                        } else if (detailState.showIncompleteOutput) {
                            SyncCaption(stringResource(R.string.device_remote_incomplete_output))
                        }
                        detailState.resultRunID?.let { run ->
                            DeviceTaskResults(host, peer.id, gateway, taskId, run,
                                enabled = !detailState.rechecking, saveFeedback = saveFeedback)
                        }
                    }
                },
                detail = detail,
                terminal = detailState.visibleTerminal.takeIf { projectCurrent && peerPaired && !detailState.rechecking },
                isStopping = detailState.isStopping,
                actionInFlight = detailState.actionInFlight,
                rechecking = detailState.rechecking,
                decisionEpoch = detailState.decisionEpoch,
                connectionLost = detailState.connectionLost || !projectCurrent,
                notice = detailState.notice?.let { stringResource(remoteNoticeLabel(it)) },
                steerText = steerText,
                onSteerTextChange = { steerText = it },
                canInteract = detailState.canInteractWithRun && peerPaired && projectCurrent,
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
                description = stringResource(
                    if (gateway is com.floe.android.host.devicesync.ProjectTaskGateway) {
                        if (detailState.connectionLost) R.string.device_v2_error else R.string.device_project_code_refresh
                    } else R.string.device_remote_detail_unavailable_hint,
                ),
            )
            else -> RemoteLoadingView(stringResource(R.string.device_remote_detail_loading))
        }
    }

    if (confirmLeave && card != null && edits.dirty) {
        FloeConfirmDialog(
            title = stringResource(R.string.device_remote_discard_answer_title),
            message = stringResource(R.string.device_remote_discard_answer_message),
            confirmLabel = stringResource(R.string.device_remote_discard_answer),
            dismissLabel = stringResource(R.string.device_remote_keep_answer),
            onConfirm = {
                confirmLeave = false
                if (currentCard(controller.state.value.detail) == card) {
                    edits.abandoned = true
                    rotation?.clear()
                    onDismiss()
                }
            },
            onDismiss = { confirmLeave = false },
        )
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
    subtitle: String? = null,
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
            subtitle?.let {
                FloeText(it, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel,
                    modifier = Modifier.padding(start = 16.dp, end = 16.dp, bottom = 8.dp))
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
    questionEdits: QuestionEdits?,
    results: @Composable () -> Unit,
    detail: DeviceRemoteTaskDetail,
    terminal: DeviceRemoteTerminalReceipt?,
    isStopping: Boolean,
    actionInFlight: Boolean,
    rechecking: Boolean,
    decisionEpoch: Long,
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
        RemoteStatusCard(detail, terminal, isStopping, actionInFlight || rechecking)
        results()
        // Discard any remembered approval scope while the previous card is stale.
        detail.pendingApproval?.takeUnless { rechecking || connectionLost }?.let { approval ->
            key(decisionEpoch, approval.reviewKey) {
                RemoteApprovalCard(
                    approval = approval,
                    isBusy = actionInFlight || isStopping || connectionLost,
                    onResolve = { decision -> onResolveApproval(approval, decision) },
                )
            }
        }
        if (questionEdits != null) detail.pendingQuestion?.let { question ->
            question.currentQuestion?.let { item ->
                key(question.conversationID, question.runID, question.toolCallID, question.cardIdentity, item) {
                    RemoteQuestionCard(
                        edits = questionEdits,
                        question = question,
                        item = item,
                        isBusy = actionInFlight || rechecking || isStopping || connectionLost,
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
private fun RemoteStatusCard(
    detail: DeviceRemoteTaskDetail,
    terminal: DeviceRemoteTerminalReceipt?,
    isStopping: Boolean,
    actionInFlight: Boolean,
) {
    val run = detail.run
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
            terminal != null -> FloeSectionRow(
                modifier = Modifier.testTag("deviceRemoteControl.stopped"),
                title = {
                    FloeStatusLine(
                        icon = when (terminal.outcome) {
                            DeviceRemoteTerminalOutcome.COMPLETED -> FloeIcons.CheckCircle
                            DeviceRemoteTerminalOutcome.FAILED, DeviceRemoteTerminalOutcome.INTERRUPTED -> FloeIcons.WarningTriangle
                            else -> FloeIcons.InfoCircle
                        },
                        text = stringResource(remoteTerminalLabel(terminal)),
                        color = if (terminal.outcome == DeviceRemoteTerminalOutcome.COMPLETED) Floe.colors.success else Floe.colors.secondaryLabel,
                        style = Floe.typography.body,
                    )
                },
            )
            else -> FloeSectionRow(
                title = {
                    val label = if (detail.lastTerminal != null || run != null || isStopping)
                        R.string.device_remote_result_unconfirmed else R.string.device_remote_not_running
                    FloeText(stringResource(label), color = Floe.colors.secondaryLabel)
                },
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
                        stringResource(if (run.isActive && run.awaitingModel) R.string.device_remote_waiting_output else R.string.device_remote_no_output),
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

internal fun approvalLimitNotice(approval: DeviceRemoteApproval): Int? = when {
    approval.previewTruncated -> R.string.device_remote_review_clipped
    !approval.canAllow -> R.string.device_remote_review_denied
    else -> null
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
        if (previous != null || replacement != null) {
            FloeSectionRow(
                onClick = { showDetails = !showDetails },
                title = {
                    FloeText(
                        stringResource(
                            if (previous != null && replacement != null) R.string.device_remote_review_replacement
                            else R.string.device_remote_review_details,
                        ),
                    )
                },
                trailing = { IconGlyph(if (showDetails) FloeIcons.ChevronDown else FloeIcons.ChevronForward, Floe.colors.secondaryLabel, 16.dp) },
            )
            if (showDetails) {
                if (previous != null) RemotePreviewBlock(stringResource(R.string.device_remote_original), previous)
                if (replacement != null) RemotePreviewBlock(
                    if (previous != null) stringResource(R.string.device_remote_replacement) else null,
                    replacement,
                )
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
        val restriction = approvalLimitNotice(approval)
        if (restriction != null) {
            FloeSectionRow(
                modifier = Modifier.testTag("deviceRemoteControl.reviewLimit"),
                title = { FloeText(stringResource(restriction), color = Floe.colors.secondaryLabel) },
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
                        enabled = !isBusy && restriction == null,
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
                if (text.isEmpty()) {
                    FloeText(stringResource(R.string.device_remote_review_empty), color = Floe.colors.secondaryLabel)
                } else {
                    val color = Floe.colors.label.toArgb()
                    val size = Floe.typography.evidence.fontSize.value
                    AndroidView(
                        factory = { RemoteApprovalPreview(it) },
                        modifier = Modifier.fillMaxWidth().heightIn(max = 150.dp),
                        update = { it.bind(text, color, size) },
                    )
                }
            }
        },
    )
}

// Keep the viewport bounded even for thousands of line breaks. The selectable
// native layout holds every received character; no markup or link interpretation.
internal class RemoteApprovalPreview(context: Context) : ScrollView(context) {
    private val body = TextView(context).apply {
        typeface = Typeface.MONOSPACE
        breakStrategy = Layout.BREAK_STRATEGY_SIMPLE
        hyphenationFrequency = Layout.HYPHENATION_FREQUENCY_NONE
        setTextIsSelectable(true)
        setHorizontallyScrolling(false)
        autoLinkMask = 0
        maxLines = Int.MAX_VALUE
        ellipsize = null
        isSaveEnabled = false
    }

    init {
        isSaveEnabled = false
        addView(body, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
    }

    fun bind(value: String, color: Int, sizeSp: Float) {
        body.setTextColor(color)
        body.setTextSize(TypedValue.COMPLEX_UNIT_SP, sizeSp)
        if (!value.contentEquals(body.text)) {
            body.text = value
            scrollTo(0, 0)
        }
    }
}

@Composable
private fun RemoteScopeChip(label: String, selected: Boolean, onClick: () -> Unit) {
    FloeChoiceChip(label = label, selected = selected, onClick = onClick)
}

@Composable
private fun RemoteQuestionCard(
    edits: QuestionEdits,
    question: DeviceRemoteQuestion,
    item: DeviceRemoteQuestionItem,
    isBusy: Boolean,
    onSubmit: (DeviceRemoteQuestionAnswer) -> Unit,
    onCancel: () -> Unit,
) = with(edits) {
    val isComplete = remember(item, draft) { runCatching { item.submission(draft) }.isSuccess }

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
            val checked = option.id in draft.selectedOptionIDs
            FloeSectionRow(
                modifier = Modifier
                    .toggleable(
                        value = checked,
                        enabled = !isBusy,
                        role = if (item.selectionMode == DeviceRemoteQuestionSelectionMode.SINGLE) Role.RadioButton else Role.Checkbox,
                        onValueChange = { draft = item.togglePreset(draft, option.id) },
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
        if (item.hasInactiveOther(draft)) {
            FloeActionRow(
                label = stringResource(R.string.device_remote_use_other_answer),
                onClick = { draft = item.editOther(draft, draft.customText.orEmpty()) },
                enabled = !isBusy,
                testTag = "deviceRemoteControl.useOtherAnswer",
            )
        } else if (item.options.isNotEmpty()) {
            FloeFormTextField(
                label = stringResource(R.string.device_remote_custom_answer),
                value = draft.customText.orEmpty(),
                onValueChange = { if (!item.hasInactiveOther(draft)) draft = item.editOther(draft, it) },
                enabled = !isBusy,
                modifier = Modifier.testTag("deviceRemoteControl.customAnswer"),
            )
        }
        if (item.isTextOnly || item.allowsFreeText) {
            FloeFormTextField(
                label = stringResource(if (item.isTextOnly) R.string.device_remote_type_answer else R.string.device_remote_optional_note),
                value = draft.freeText.orEmpty(),
                onValueChange = { draft = draft.copy(freeText = it.take(8_192)) },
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
                        onClick = { runCatching { item.submission(draft) }.getOrNull()?.let(onSubmit) },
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

internal fun remoteTerminalLabel(terminal: DeviceRemoteTerminalReceipt): Int =
    when (terminal.outcome) {
        DeviceRemoteTerminalOutcome.COMPLETED -> R.string.device_remote_terminal_completed
        DeviceRemoteTerminalOutcome.CANCELLED -> R.string.device_remote_terminal_cancelled
        DeviceRemoteTerminalOutcome.FAILED -> R.string.device_remote_terminal_failed
        DeviceRemoteTerminalOutcome.ABORTED_BEFORE_DISPATCH -> R.string.device_remote_terminal_not_started
        DeviceRemoteTerminalOutcome.INTERRUPTED -> R.string.device_remote_terminal_interrupted
        DeviceRemoteTerminalOutcome.BLOCKED -> R.string.device_remote_terminal_blocked
        DeviceRemoteTerminalOutcome.PAUSED -> R.string.device_remote_terminal_paused
        DeviceRemoteTerminalOutcome.UNKNOWN -> R.string.device_remote_terminal_unknown
    }

internal val DeviceRemoteNotice.QuestionResult.label: Int
    get() = when {
        receipt.accepted && receipt.alreadySettled -> if (action == DeviceRemoteAction.ANSWER)
            R.string.device_remote_notice_unconfirmed_answer else R.string.device_remote_notice_unconfirmed_decline
        receipt.alreadySettled -> if (action == DeviceRemoteAction.ANSWER)
            R.string.device_remote_answer_closed else R.string.device_remote_decline_closed
        applied -> if (action == DeviceRemoteAction.ANSWER)
            R.string.device_remote_answer_applied else R.string.device_remote_decline_applied
        action == DeviceRemoteAction.ANSWER -> R.string.device_remote_notice_failed_answer
        else -> R.string.device_remote_notice_failed_decline
    }

internal fun remoteNoticeLabel(notice: DeviceRemoteNotice): Int = when (notice) {
    is DeviceRemoteNotice.QuestionResult -> notice.label
    DeviceRemoteNotice.Stopped -> R.string.device_remote_notice_stopped
    DeviceRemoteNotice.Revoked -> R.string.device_remote_notice_revoked
    DeviceRemoteNotice.RunEndedBeforeGuidance -> R.string.device_remote_notice_run_ended
    is DeviceRemoteNotice.Unconfirmed ->
        when (notice.action) {
            DeviceRemoteAction.APPROVAL -> R.string.device_remote_notice_unconfirmed_approval
            DeviceRemoteAction.DENIAL -> R.string.device_remote_notice_unconfirmed_denial
            DeviceRemoteAction.ANSWER -> R.string.device_remote_notice_unconfirmed_answer
            DeviceRemoteAction.DECLINE -> R.string.device_remote_notice_unconfirmed_decline
            DeviceRemoteAction.GUIDANCE -> R.string.device_remote_notice_unconfirmed_guidance
            DeviceRemoteAction.STOP -> R.string.device_remote_notice_unconfirmed_stop
        }
    is DeviceRemoteNotice.Failed ->
        when (notice.action) {
            DeviceRemoteAction.APPROVAL -> R.string.device_remote_notice_failed_approval
            DeviceRemoteAction.DENIAL -> R.string.device_remote_notice_failed_denial
            DeviceRemoteAction.ANSWER -> R.string.device_remote_notice_failed_answer
            DeviceRemoteAction.DECLINE -> R.string.device_remote_notice_failed_decline
            DeviceRemoteAction.GUIDANCE -> R.string.device_remote_notice_failed_guidance
            DeviceRemoteAction.STOP -> R.string.device_remote_notice_failed_stop
        }
}
