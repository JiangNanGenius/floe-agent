// SPDX-License-Identifier: MPL-2.0
package com.floe.android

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
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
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
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.floe.android.design.Floe
import com.floe.android.design.FloeActionRow
import com.floe.android.design.FloeActivityIndicator
import com.floe.android.design.FloeBadgePill
import com.floe.android.design.FloeBadgeTone
import com.floe.android.design.FloeCapsuleButton
import com.floe.android.design.FloeChoiceChip
import com.floe.android.design.FloeConfirmDialog
import com.floe.android.design.FloeDivider
import com.floe.android.design.FloeIcons
import com.floe.android.design.FloePageSheet
import com.floe.android.design.FloePrimaryAction
import com.floe.android.design.FloeSectionRow
import com.floe.android.design.FloeSettingsSectionCard
import com.floe.android.design.FloeStatusLine
import com.floe.android.design.FloeSwitchRow
import com.floe.android.design.FloeText
import com.floe.android.design.FloeToolbarIconButton
import com.floe.android.design.FloeUnavailableView
import com.floe.android.design.IconGlyph
import com.floe.android.host.devicesync.DeviceHistoryPeer
import com.floe.android.host.paireddraft.PairedDraftAuthorization
import com.floe.android.host.paireddraft.PairedDraftAvailability
import com.floe.android.host.paireddraft.PairedDraftController
import com.floe.android.host.paireddraft.PairedDraftFailure
import com.floe.android.host.paireddraft.PairedDraftNotice
import com.floe.android.host.paireddraft.PairedDraftRoute
import com.floe.android.host.paireddraft.PairedDraftTask
import com.floe.android.host.paireddraft.PairedDraftTaskState
import com.floe.android.host.paireddraft.PairedDraftWire
import io.github.robinpcrd.cupertino.CupertinoAlertDialog
import io.github.robinpcrd.cupertino.cancel
import io.github.robinpcrd.cupertino.default
import io.github.robinpcrd.cupertino.section.SectionScope
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.launch

/**
 * Project-detail entry for handing a local Markdown checklist to an explicitly
 * chosen paired Mac. Call from `ProjectDetailPage` when `rootState == "available"`:
 * `PairedDraftEntry(projectId = projectId, projectName = detail.project.name)`.
 */
@Composable
internal fun PairedDraftEntry(projectId: String, projectName: String) {
    val app = LocalContext.current.applicationContext as? FloeApplication ?: return
    val canonicalId = remember(projectId) { PairedDraftWire.canonicalUuid(projectId) } ?: return
    var visible by remember(projectId) { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().padding(top = 8.dp)) {
        FloeCapsuleButton(
            label = stringResource(R.string.paired_draft_entry),
            onClick = { visible = true },
            modifier = Modifier.testTag("pairedDraft.entry"),
        )
    }
    if (visible) {
        PairedDraftSheet(
            app = app,
            projectId = canonicalId,
            projectName = projectName,
            onDismiss = { visible = false },
        )
    }
}

@Composable
private fun PairedDraftSheet(
    app: FloeApplication,
    projectId: String,
    projectName: String,
    onDismiss: () -> Unit,
) {
    val syncHost = app.deviceHistorySync
    val syncState by syncHost.state.collectAsState()
    var selectedPeer by remember(projectId) { mutableStateOf<DeviceHistoryPeer?>(null) }
    val peers = syncState.preferences.peers
    val currentPeer = selectedPeer?.let { chosen -> peers.firstOrNull { it.id == chosen.id } }

    PairedDraftFrame(
        title = currentPeer?.let { stringResource(R.string.paired_draft_title) + " · " + it.name }
            ?: stringResource(R.string.paired_draft_title),
        onDismiss = onDismiss,
        navigation = if (currentPeer != null) {
            {
                FloeToolbarIconButton(
                    icon = FloeIcons.ChevronBack,
                    contentDescription = stringResource(R.string.paired_draft_switch_mac),
                    onClick = { selectedPeer = null },
                )
            }
        } else null,
    ) {
        when {
            !syncState.preferences.enabled -> FloeUnavailableView(
                icon = FloeIcons.WarningTriangle,
                title = stringResource(R.string.paired_draft_sync_off_title),
                description = stringResource(R.string.paired_draft_sync_off_hint),
            )
            peers.isEmpty() -> FloeUnavailableView(
                icon = FloeIcons.DeviceLocal,
                title = stringResource(R.string.paired_draft_no_macs_title),
                description = stringResource(R.string.paired_draft_no_macs_hint),
            )
            currentPeer == null -> PairedDraftPeerPicker(
                projectName = projectName,
                peers = peers,
                onSelect = { selectedPeer = it },
            )
            else -> PairedDraftPeerWorkspace(
                app = app,
                projectId = projectId,
                projectName = projectName,
                peer = currentPeer,
            )
        }
    }
}

@Composable
private fun PairedDraftPeerPicker(
    projectName: String,
    peers: List<DeviceHistoryPeer>,
    onSelect: (DeviceHistoryPeer) -> Unit,
) {
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp)
            .testTag("pairedDraft.peerPicker"),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        FloeSettingsSectionCard(
            title = projectName,
            caption = { PairedDraftCaption(stringResource(R.string.paired_draft_choose_mac_hint)) },
        ) {
            peers.forEach { peer ->
                FloeSectionRow(
                    modifier = Modifier.testTag("pairedDraft.peer.${peer.id}"),
                    onClick = { onSelect(peer) },
                    leading = {
                        androidx.compose.foundation.Image(
                            imageVector = FloeIcons.DeviceLocal,
                            contentDescription = null,
                            colorFilter = ColorFilter.tint(Floe.colors.accent),
                            modifier = Modifier.height(20.dp),
                        )
                    },
                    title = { FloeText(peer.name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    trailing = {
                        IconGlyph(FloeIcons.ChevronForward, Floe.colors.tertiaryLabel, 14.dp)
                    },
                )
            }
        }
    }
}

@Composable
private fun PairedDraftPeerWorkspace(
    app: FloeApplication,
    projectId: String,
    projectName: String,
    peer: DeviceHistoryPeer,
) {
    val syncHost = app.deviceHistorySync
    val followUpHost = app.followUp
    val syncState by syncHost.state.collectAsState()
    val localFingerprint = syncState.fingerprint
    val peerPaired = syncState.preferences.enabled && syncState.preferences.peers.any { it.id == peer.id }
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current
    val context = LocalContext.current

    if (localFingerprint == null) {
        LaunchedEffect(peer.id) { syncHost.refreshAddress() }
        FloeUnavailableView(
            icon = FloeIcons.DeviceLocal,
            title = stringResource(R.string.paired_draft_connecting, peer.name),
            description = stringResource(R.string.paired_draft_failed_hint),
            action = {
                FloePrimaryAction(
                    label = stringResource(R.string.paired_draft_refresh),
                    onClick = { syncHost.refreshAddress() },
                    enabled = peerPaired,
                )
            },
        )
        return
    }

    val controller = remember(syncHost, projectId, localFingerprint, peer.id) {
        PairedDraftController(
            gateway = syncHost,
            store = syncHost.pairedDraftStore(),
            route = PairedDraftRoute(projectId, localFingerprint, peer.id),
            projectName = projectName,
            scope = scope,
        )
    }
    val uiState by controller.state.collectAsState()

    LaunchedEffect(controller) { controller.setVisible(true) }
    LaunchedEffect(peerPaired, localFingerprint) {
        if (!peerPaired) controller.invalidate()
    }
    DisposableEffect(controller, lifecycleOwner) {
        val appContext = context.applicationContext as? FloeApplication
        controller.setForeground(
            appContext?.isActivityInForeground() != false &&
                lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED),
        )
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> controller.setForeground(appContext?.isActivityInForeground() != false)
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

    var pickingFile by remember(controller) { mutableStateOf(false) }
    var confirmSendPath by remember(controller) { mutableStateOf<String?>(null) }
    var confirmAuto by remember(controller) { mutableStateOf(false) }
    var confirmRevoke by remember(controller) { mutableStateOf<PairedDraftAuthorization?>(null) }

    // Derive safe watch-folder candidates from the project's real Markdown files.
    LaunchedEffect(controller, uiState.autoEnabled) {
        if (uiState.autoEnabled && uiState.sources == null) {
            controller.loadSources { path -> followUpHost.pairedSources(path) }
        }
    }

    Box(Modifier.fillMaxSize()) {
        when (uiState.availability) {
            PairedDraftAvailability.LOADING -> PairedDraftLoading(stringResource(R.string.paired_draft_connecting, peer.name))
            PairedDraftAvailability.SUPPORT_UNCONFIRMED,
            PairedDraftAvailability.REQUIRES_PEER_UPDATE,
            PairedDraftAvailability.REQUIRES_HOST_AUTHORIZATION -> {
                val (title, hint) = when (uiState.availability) {
                    PairedDraftAvailability.SUPPORT_UNCONFIRMED ->
                        R.string.paired_draft_probe_title to R.string.paired_draft_probe_hint
                    PairedDraftAvailability.REQUIRES_PEER_UPDATE ->
                        R.string.paired_draft_update_title to R.string.paired_draft_update_hint
                    else -> R.string.paired_draft_auth_title to R.string.paired_draft_auth_hint
                }
                FloeUnavailableView(
                    icon = if (uiState.availability == PairedDraftAvailability.REQUIRES_HOST_AUTHORIZATION) {
                        FloeIcons.ShieldAlert
                    } else FloeIcons.InfoCircle,
                    title = stringResource(title),
                    description = stringResource(hint),
                    action = {
                        FloePrimaryAction(
                            label = stringResource(R.string.paired_draft_refresh),
                            onClick = { scope.launch { controller.refresh() } },
                            enabled = peerPaired && !uiState.busy,
                        )
                    },
                )
            }
            PairedDraftAvailability.PREVIOUS_COMPUTER_ACTIVE -> FloeUnavailableView(
                icon = FloeIcons.WarningTriangle,
                title = stringResource(R.string.paired_draft_previous_mac_title),
                description = stringResource(R.string.paired_draft_previous_mac_hint),
            )
            PairedDraftAvailability.UNPAIRED -> FloeUnavailableView(
                icon = FloeIcons.WarningTriangle,
                title = stringResource(R.string.paired_draft_unpaired_title),
                description = stringResource(R.string.paired_draft_unpaired_hint),
            )
            PairedDraftAvailability.FAILED -> FloeUnavailableView(
                icon = FloeIcons.WarningTriangle,
                title = stringResource(R.string.paired_draft_failed_title),
                description = stringResource(R.string.paired_draft_failed_hint),
                action = {
                    FloePrimaryAction(
                        label = stringResource(R.string.retry),
                        onClick = { scope.launch { controller.refresh() } },
                        enabled = peerPaired && !uiState.busy,
                    )
                },
            )
            PairedDraftAvailability.READY -> PairedDraftReadyContent(
                controller = controller,
                projectId = projectId,
                peerName = peer.name,
                pickingFile = pickingFile,
                onPickingFileChange = { pickingFile = it },
                onRequestSend = { confirmSendPath = it },
                onRequestAuthorizeAuto = { confirmAuto = true },
                onRequestRevoke = { confirmRevoke = it },
            )
        }
        if (uiState.busy) {
            Box(
                Modifier.fillMaxWidth().align(Alignment.TopCenter).padding(top = 8.dp),
                contentAlignment = Alignment.Center,
            ) {
                FloeActivityIndicator(Modifier.testTag("pairedDraft.busy"))
            }
        }
    }

    if (!peerPaired || uiState.availability != PairedDraftAvailability.READY) {
        LaunchedEffect(controller, uiState.availability) {
            pickingFile = false
            confirmSendPath = null
            confirmAuto = false
            confirmRevoke = null
        }
        return
    }
    confirmSendPath?.let { path ->
        CupertinoAlertDialog(
            onDismissRequest = { if (!uiState.busy) confirmSendPath = null },
            title = { FloeText(stringResource(R.string.paired_draft_confirm_send_title, peer.name), style = Floe.typography.section) },
            message = {
                FloeText(
                    stringResource(R.string.paired_draft_confirm_send_message, path, peer.name),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                )
            },
            buttons = {
                cancel(onClick = { if (!uiState.busy) confirmSendPath = null }) {
                    FloeText(stringResource(R.string.cancel), style = Floe.typography.bodyEmphasized, color = Floe.colors.accent)
                }
                default(
                    onClick = {
                        if (!uiState.busy) {
                            confirmSendPath = null
                            pickingFile = false
                            scope.launch {
                                controller.sendNote(path, followUpHost::pairedRead)
                            }
                        }
                    },
                ) {
                    FloeText(
                        stringResource(R.string.paired_draft_send_action),
                        style = Floe.typography.bodyEmphasized,
                        color = if (uiState.busy) Floe.colors.tertiaryLabel else Floe.colors.accent,
                    )
                }
            },
        )
    }

    if (confirmAuto) {
        PairedDraftAutoAuthorizeDialog(
            peerName = peer.name,
            projectName = projectName,
            sources = uiState.sources,
            busy = uiState.busy,
            onDismiss = { confirmAuto = false },
            onConfirm = { folder, intervalSeconds, expiresAtMillis ->
                confirmAuto = false
                scope.launch { controller.authorizeAuto(folder, intervalSeconds, expiresAtMillis) }
            },
        )
    }

    confirmRevoke?.let { rule ->
        FloeConfirmDialog(
            title = stringResource(R.string.paired_draft_revoke_confirm_title),
            message = stringResource(R.string.paired_draft_revoke_confirm_message),
            confirmLabel = stringResource(R.string.paired_draft_revoke_rule),
            dismissLabel = stringResource(R.string.cancel),
            onConfirm = {
                confirmRevoke = null
                scope.launch { controller.revokeRule(rule) }
            },
            onDismiss = { confirmRevoke = null },
        )
    }
}

@Composable
private fun PairedDraftReadyContent(
    controller: PairedDraftController,
    projectId: String,
    peerName: String,
    pickingFile: Boolean,
    onPickingFileChange: (Boolean) -> Unit,
    onRequestSend: (String) -> Unit,
    onRequestAuthorizeAuto: () -> Unit,
    onRequestRevoke: (PairedDraftAuthorization) -> Unit,
) {
    val app = LocalContext.current.applicationContext as? FloeApplication ?: return
    val scope = rememberCoroutineScope()
    val uiState by controller.state.collectAsState()
    val canInteract = !uiState.busy
    val now = System.currentTimeMillis()

    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp)
            .testTag("pairedDraft.workspace"),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        uiState.notice?.let { notice ->
            FloeSettingsSectionCard(null) {
                FloeSectionRow(
                    modifier = Modifier.testTag("pairedDraft.notice"),
                    title = {
                        FloeText(
                            pairedDraftNoticeText(notice),
                            style = Floe.typography.metadata,
                            color = if (notice is PairedDraftNotice.Failed) Floe.colors.destructive else Floe.colors.secondaryLabel,
                        )
                    },
                )
            }
        }
        if (uiState.pendingRevocationCount > 0) {
            FloeStatusLine(
                icon = FloeIcons.WarningTriangle,
                text = stringResource(R.string.paired_draft_pending_revocations, uiState.pendingRevocationCount),
                color = Floe.colors.pending,
            )
        }

        if (pickingFile) {
            FloeSettingsSectionCard(
                title = stringResource(R.string.paired_draft_send_section),
                caption = { PairedDraftCaption(stringResource(R.string.paired_draft_send_hint)) },
            ) {
                when (val sources = uiState.sources) {
                    null -> FloeSectionRow(
                        title = {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                FloeActivityIndicator()
                                FloeText(stringResource(R.string.paired_draft_connecting, peerName))
                            }
                        },
                    )
                    else -> {
                        if (sources.isEmpty()) {
                            FloeSectionRow(title = { FloeText(stringResource(R.string.paired_draft_no_files), color = Floe.colors.secondaryLabel) })
                        }
                        sources.forEach { path ->
                            FloeSectionRow(
                                modifier = Modifier.testTag("pairedDraft.source.$path"),
                                onClick = { onRequestSend(path) },
                                enabled = canInteract,
                                leading = { IconGlyph(FloeIcons.Document, Floe.colors.accent, 18.dp) },
                                title = { FloeText(path, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                            )
                        }
                    }
                }
                FloeActionRow(
                    label = stringResource(R.string.cancel),
                    onClick = { onPickingFileChange(false) },
                    enabled = canInteract,
                )
            }
        } else {
            FloeSettingsSectionCard(
                title = stringResource(R.string.paired_draft_send_section),
                caption = { PairedDraftCaption(stringResource(R.string.paired_draft_send_hint)) },
            ) {
                FloeActionRow(
                    label = stringResource(R.string.paired_draft_choose_file),
                    onClick = {
                        onPickingFileChange(true)
                        scope.launch { controller.loadSources { path -> app.followUp.pairedSources(path) } }
                    },
                    enabled = canInteract,
                    modifier = Modifier.testTag("pairedDraft.chooseFile"),
                )
            }
        }

        if (uiState.outstanding.isNotEmpty()) {
            FloeSettingsSectionCard(
                title = stringResource(R.string.paired_draft_outstanding_section),
                caption = { PairedDraftCaption(stringResource(R.string.paired_draft_outstanding_hint)) },
            ) {
                uiState.outstanding.forEach { record ->
                    key(record.taskId) {
                        FloeSectionRow(
                            title = {
                                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                    FloeText(record.title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    FloeText(record.sourcePath, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                                }
                            },
                            trailing = {
                                FloeBadgePill(stringResource(R.string.paired_draft_check_progress), FloeBadgeTone.PENDING)
                            },
                            onClick = { scope.launch { controller.resume(record) } },
                            enabled = canInteract,
                            modifier = Modifier.testTag("pairedDraft.outstanding.${record.taskId}"),
                        )
                    }
                }
            }
        }

        val visibleTasks = uiState.tasks.filter {
            it.projectId == projectId && it.workspaceId == projectId &&
                (uiState.autoEnabled || !it.source.isProactive)
        }
        FloeSettingsSectionCard(title = stringResource(R.string.paired_draft_tasks_section)) {
            if (visibleTasks.isEmpty()) {
                FloeSectionRow(title = { FloeText(stringResource(R.string.paired_draft_no_tasks), color = Floe.colors.secondaryLabel) })
            }
            visibleTasks.forEach { task ->
                key(task.id) {
                    PairedDraftTaskRows(
                        task = task,
                        autoEnabled = uiState.autoEnabled,
                        enabled = canInteract,
                        onConfirm = { scope.launch { controller.confirmTask(task.id) } },
                        onCancel = { scope.launch { controller.cancelTask(task.id) } },
                        onSave = {
                            scope.launch {
                                controller.saveDraft(
                                    taskId = task.id,
                                    authorized = {
                                        app.deviceHistorySync.isPaired(controller.route.remotePeerId) &&
                                            app.runtimeHost?.projects?.state?.value?.selected?.project?.id?.equals(projectId, ignoreCase = true) == true
                                    },
                                    save = { project, id, digest, body, check ->
                                        app.followUp.pairedSave(project, id, digest, body, check)
                                    },
                                )
                                app.runtimeHost?.projects?.open(projectId)
                            }
                        },
                    )
                }
            }
        }

        FloeSettingsSectionCard(
            title = stringResource(R.string.paired_draft_auto_section),
            caption = { PairedDraftCaption(stringResource(R.string.paired_draft_auto_hint)) },
        ) {
            FloeSwitchRow(
                title = stringResource(R.string.paired_draft_auto_toggle),
                checked = uiState.autoEnabled,
                onCheckedChange = { enabled -> scope.launch { controller.setAutoEnabled(enabled) } },
            )
            if (!uiState.autoEnabled) {
                FloeSectionRow(title = { FloeText(stringResource(R.string.paired_draft_auto_off_hint), color = Floe.colors.secondaryLabel) })
            } else {
                val currentRule = uiState.rules.firstOrNull { !it.isRevoked }
                if (currentRule != null) {
                    PairedDraftRuleRows(
                        rule = currentRule,
                        nowMillis = now,
                        enabled = canInteract,
                        onPauseToggle = { scope.launch { controller.setRulePaused(currentRule, !currentRule.isPaused) } },
                        onRevoke = { onRequestRevoke(currentRule) },
                    )
                } else {
                    FloeActionRow(
                        label = stringResource(R.string.paired_draft_authorize_auto),
                        onClick = {
                            if (uiState.sources == null) {
                                scope.launch { controller.loadSources { path -> app.followUp.pairedSources(path) } }
                            }
                            onRequestAuthorizeAuto()
                        },
                        enabled = canInteract,
                        modifier = Modifier.testTag("pairedDraft.authorizeAuto"),
                    )
                }
            }
        }
    }
}

@Composable
private fun SectionScope.PairedDraftTaskRows(
    task: PairedDraftTask,
    autoEnabled: Boolean,
    enabled: Boolean,
    onConfirm: () -> Unit,
    onCancel: () -> Unit,
    onSave: () -> Unit,
) {
    FloeSectionRow(
        title = {
            Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    FloeText(task.title, modifier = Modifier.weight(1f, fill = false), maxLines = 2, overflow = TextOverflow.Ellipsis)
                    if (task.source.isProactive) {
                        FloeBadgePill(stringResource(R.string.paired_draft_proactive_badge), FloeBadgeTone.ACCENT)
                    }
                }
                FloeText(task.sourcePath, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel, maxLines = 1, overflow = TextOverflow.Ellipsis)
                FloeBadgePill(
                    text = stringResource(
                        when (task.state) {
                            PairedDraftTaskState.PENDING_CONFIRMATION -> R.string.paired_draft_state_pending
                            PairedDraftTaskState.COMPLETED -> R.string.paired_draft_state_ready
                            PairedDraftTaskState.CANCELLED -> R.string.paired_draft_state_cancelled
                            PairedDraftTaskState.FAILED -> R.string.paired_draft_state_failed
                        },
                    ),
                    tone = when (task.state) {
                        PairedDraftTaskState.PENDING_CONFIRMATION -> FloeBadgeTone.PENDING
                        PairedDraftTaskState.COMPLETED -> FloeBadgeTone.SUCCESS
                        PairedDraftTaskState.FAILED -> FloeBadgeTone.DESTRUCTIVE
                        PairedDraftTaskState.CANCELLED -> FloeBadgeTone.SECONDARY
                    },
                )
            }
        },
    )
    if (task.requiresConfirmation && (!task.source.isProactive || autoEnabled)) {
        FloeActionRow(
            label = stringResource(R.string.paired_draft_confirm_task),
            onClick = onConfirm,
            enabled = enabled,
            modifier = Modifier.testTag("pairedDraft.confirm.${task.id}"),
        )
        FloeActionRow(
            label = stringResource(R.string.paired_draft_cancel_task),
            onClick = onCancel,
            enabled = enabled,
            modifier = Modifier.testTag("pairedDraft.cancel.${task.id}"),
        )
    }
    if (task.draftSha256 != null && (!task.source.isProactive || autoEnabled)) {
        FloeActionRow(
            label = stringResource(R.string.paired_draft_save_task),
            onClick = onSave,
            enabled = enabled,
            modifier = Modifier.testTag("pairedDraft.save.${task.id}"),
        )
    }
}

@Composable
private fun SectionScope.PairedDraftRuleRows(
    rule: PairedDraftAuthorization,
    nowMillis: Long,
    enabled: Boolean,
    onPauseToggle: () -> Unit,
    onRevoke: () -> Unit,
) {
    val expired = rule.expiresAtMillis <= nowMillis
    val dateText = DateFormat.getDateInstance(DateFormat.MEDIUM).format(Date(rule.expiresAtMillis))
    val status = when {
        rule.pendingRevocation -> stringResource(R.string.paired_draft_rule_pending_revoke)
        expired -> stringResource(R.string.paired_draft_rule_expired)
        rule.isPaused -> stringResource(R.string.paired_draft_rule_paused)
        else -> stringResource(R.string.paired_draft_rule_active, dateText)
    }
    FloeSectionRow(
        title = {
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                FloeText(if (rule.watchPath == ".") stringResource(R.string.paired_draft_root_folder) else rule.watchPath)
                FloeText(status, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
            }
        },
    )
    if (!expired && !rule.pendingRevocation) {
        FloeActionRow(
            label = stringResource(if (rule.isPaused) R.string.paired_draft_resume_rule else R.string.paired_draft_pause_rule),
            onClick = onPauseToggle,
            enabled = enabled,
            modifier = Modifier.testTag("pairedDraft.pauseRule"),
        )
    }
    FloeActionRow(
        label = stringResource(R.string.paired_draft_revoke_rule),
        onClick = onRevoke,
        enabled = enabled && !rule.pendingRevocation,
        modifier = Modifier.testTag("pairedDraft.revokeRule"),
    )
}

@Composable
private fun PairedDraftAutoAuthorizeDialog(
    peerName: String,
    projectName: String,
    sources: List<String>?,
    busy: Boolean,
    onDismiss: () -> Unit,
    onConfirm: (folder: String, intervalSeconds: Long, expiresAtMillis: Long) -> Unit,
) {
    val folders = remember(sources) {
        val result = sortedSetOf(".")
        sources.orEmpty().forEach { path ->
            var index = path.indexOf('/')
            while (index > 0) {
                val candidate = path.substring(0, index)
                if (PairedDraftWire.isSafeWatchPath(candidate)) result.add(candidate)
                index = path.indexOf('/', index + 1)
            }
        }
        result.toList()
    }
    val intervals = listOf(5L to 300L, 15L to 900L, 1L to 3_600L, 1L to 86_400L)
    val expiries = listOf(7L, 30L, 90L)
    var folder by remember { mutableStateOf(".") }
    var intervalSeconds by remember { mutableStateOf(900L) }
    var expiryDays by remember { mutableStateOf(30L) }
    val expiryMillis = System.currentTimeMillis() + expiryDays * 86_400_000L
    val folderLabel = if (folder == ".") stringResource(R.string.paired_draft_root_folder) else folder
    val intervalLabel = when (intervalSeconds) {
        3_600L -> stringResource(R.string.paired_draft_interval_hours, 1)
        86_400L -> stringResource(R.string.paired_draft_interval_hours, 24)
        else -> stringResource(R.string.paired_draft_interval_minutes, (intervalSeconds / 60L).toInt())
    }
    val expiryLabel = DateFormat.getDateInstance(DateFormat.MEDIUM).format(Date(expiryMillis))

    CupertinoAlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { FloeText(stringResource(R.string.paired_draft_confirm_auto_title), style = Floe.typography.section) },
        message = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                FloeText(
                    stringResource(
                        R.string.paired_draft_confirm_auto_message,
                        peerName, folderLabel, projectName, intervalLabel, expiryLabel,
                    ),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                )
                FloeText(stringResource(R.string.paired_draft_watch_folder), style = Floe.typography.metadata)
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    folders.take(24).forEach { candidate ->
                        FloeChoiceChip(
                            label = if (candidate == ".") stringResource(R.string.paired_draft_root_folder) else candidate,
                            selected = folder == candidate,
                            onClick = { folder = candidate },
                            enabled = !busy,
                        )
                    }
                }
                FloeText(stringResource(R.string.paired_draft_interval), style = Floe.typography.metadata)
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    intervals.forEach { (count, seconds) ->
                        val label = if (seconds >= 3_600L) {
                            stringResource(R.string.paired_draft_interval_hours, count.toInt())
                        } else {
                            stringResource(R.string.paired_draft_interval_minutes, count.toInt())
                        }
                        FloeChoiceChip(
                            label = label,
                            selected = intervalSeconds == seconds,
                            onClick = { intervalSeconds = seconds },
                            enabled = !busy,
                        )
                    }
                }
                FloeText(stringResource(R.string.paired_draft_expiry), style = Floe.typography.metadata)
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    expiries.forEach { days ->
                        FloeChoiceChip(
                            label = stringResource(R.string.paired_draft_expiry_days, days.toInt()),
                            selected = expiryDays == days,
                            onClick = { expiryDays = days },
                            enabled = !busy,
                        )
                    }
                }
            }
        },
        buttons = {
            cancel(onClick = { if (!busy) onDismiss() }) {
                FloeText(stringResource(R.string.cancel), style = Floe.typography.bodyEmphasized, color = Floe.colors.accent)
            }
            default(onClick = { if (!busy) onConfirm(folder, intervalSeconds, expiryMillis) }) {
                FloeText(
                    stringResource(R.string.paired_draft_authorize_auto),
                    style = Floe.typography.bodyEmphasized,
                    color = if (busy) Floe.colors.tertiaryLabel else Floe.colors.accent,
                )
            }
        },
    )
}

@Composable
private fun PairedDraftFrame(
    title: String,
    onDismiss: () -> Unit,
    navigation: (@Composable () -> Unit)? = null,
    content: @Composable () -> Unit,
) {
    FloePageSheet(
        visible = true,
        onDismiss = onDismiss,
        widthFraction = if (LocalConfiguration.current.screenWidthDp < 600) 1f else .76f,
        heightFraction = .9f,
    ) {
        Column(Modifier.fillMaxSize()) {
            Row(
                Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 16.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (navigation != null) {
                    navigation()
                    Spacer(Modifier.width(4.dp))
                }
                FloeText(
                    title,
                    style = Floe.typography.title,
                    modifier = Modifier.weight(1f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                FloeToolbarIconButton(FloeIcons.ChevronDown, stringResource(R.string.done), onClick = onDismiss)
            }
            FloeDivider()
            Box(Modifier.weight(1f).fillMaxWidth()) { content() }
        }
    }
}

@Composable
private fun PairedDraftLoading(label: String) {
    Column(
        Modifier.fillMaxSize().testTag("pairedDraft.loading"),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        FloeActivityIndicator()
        Spacer(Modifier.height(12.dp))
        FloeText(label, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
    }
}

@Composable
private fun PairedDraftCaption(text: String) {
    FloeText(text, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
}

@Composable
private fun pairedDraftNoticeText(notice: PairedDraftNotice): String = when (notice) {
    PairedDraftNotice.Sent -> stringResource(R.string.paired_draft_notice_sent)
    PairedDraftNotice.UnconfirmedSubmit -> stringResource(R.string.paired_draft_notice_unconfirmed)
    PairedDraftNotice.Confirmed -> stringResource(R.string.paired_draft_notice_confirmed)
    PairedDraftNotice.Cancelled -> stringResource(R.string.paired_draft_notice_cancelled)
    is PairedDraftNotice.Saved -> stringResource(R.string.paired_draft_notice_saved, notice.fileName)
    PairedDraftNotice.RuleSaved -> stringResource(R.string.paired_draft_notice_rule_saved)
    PairedDraftNotice.RevocationSettled -> stringResource(R.string.paired_draft_notice_revoked)
    PairedDraftNotice.RevocationPending -> stringResource(R.string.paired_draft_notice_revoke_pending)
    is PairedDraftNotice.Failed -> pairedDraftFailureText(notice.failure)
}

@Composable
private fun pairedDraftFailureText(failure: PairedDraftFailure): String = when (failure) {
    PairedDraftFailure.Denied -> stringResource(R.string.paired_draft_error_denied)
    PairedDraftFailure.OldVersion -> stringResource(R.string.paired_draft_error_old_version)
    PairedDraftFailure.Disconnected -> stringResource(R.string.paired_draft_error_disconnected)
    PairedDraftFailure.Invalid -> stringResource(R.string.paired_draft_error_invalid)
    PairedDraftFailure.UnsafePath -> stringResource(R.string.paired_draft_error_unsafe_path)
    PairedDraftFailure.SourceChanged -> stringResource(R.string.paired_draft_error_source_changed)
    PairedDraftFailure.ProactiveDisabled, PairedDraftFailure.ProjectConfirmationRequired ->
        stringResource(R.string.paired_draft_error_proactive_off)
    PairedDraftFailure.PreviousComputerActive -> stringResource(R.string.paired_draft_previous_mac_hint)
    PairedDraftFailure.PersistenceFailed -> stringResource(R.string.paired_draft_error_persistence)
    is PairedDraftFailure.Remote -> stringResource(
        when (failure.detail) {
            "scheduleConflict" -> R.string.paired_draft_error_schedule_conflict
            "pendingRevocation" -> R.string.paired_draft_error_pending_revoke
            else -> R.string.paired_draft_error_remote
        },
    )
}
