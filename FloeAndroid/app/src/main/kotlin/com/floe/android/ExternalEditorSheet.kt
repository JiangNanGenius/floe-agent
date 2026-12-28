// SPDX-License-Identifier: MPL-2.0
@file:OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
package com.floe.android

import android.app.Activity
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import java.util.concurrent.atomic.AtomicReference
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.floe.android.design.*
import com.floe.android.host.RuntimeHost
import com.floe.android.host.externaledit.ExternalEditController
import com.floe.android.host.externaledit.ExternalEditOwner
import com.floe.android.host.externaledit.ExternalEditPhase
import com.floe.android.host.externaledit.ExternalEditRecord

@Composable
internal fun ExternalEditorSheet(host: RuntimeHost, taskID: String, workspaceID: String,
    suggestedPath: String, visible: Boolean, onOpenLinux: (String) -> Unit, onDismiss: () -> Unit,
    requestIsCurrent: () -> Boolean = { true }) {
    if (!visible) return
    // The service may finish staging after dismissal, a task switch or pause.
    // Only the foreground presentation that received this tap can launch it.
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val foreground = remember(lifecycle, taskID, workspaceID, suggestedPath) { AtomicReference<Any?>(null) }
    DisposableEffect(foreground) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> foreground.set(Any())
                Lifecycle.Event.ON_PAUSE -> foreground.set(null)
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        onDispose {
            foreground.set(null)
            lifecycle.removeObserver(observer)
        }
    }
    fun admission(): () -> Boolean {
        // A newer manual view supersedes an editor still staging its copy.
        if (foreground.get() == null || !requestIsCurrent()) return { false }
        val origin = Any()
        foreground.set(origin)
        return { origin === foreground.get() && requestIsCurrent() }
    }
    fun closeEditor() {
        foreground.set(null)
        onDismiss()
    }
    val service = host.externalEdits
    val state by service.state.collectAsState()
    val activity = LocalContext.current as? Activity
    val wide = LocalConfiguration.current.screenWidthDp >= 700
    var path by remember(taskID, workspaceID, suggestedPath) { mutableStateOf(suggestedPath) }
    val owner = remember(taskID, workspaceID) { ExternalEditOwner(taskID, workspaceID) }
    val rows = state.records.filter { it.owner.taskID.equals(taskID, true) &&
        it.owner.workspaceID.equals(workspaceID, true) }
    val selected = rows.firstOrNull { it.logicalPath == path && it.phase != ExternalEditPhase.FINISHED }
    val selectedBusy = selected?.id?.let { it in state.busy } == true
    var opened by rememberSaveable(taskID, workspaceID, suggestedPath) { mutableStateOf(false) }
    var showHistory by remember(taskID, workspaceID) { mutableStateOf(false) }
    val completed = rows.filter { it.phase == ExternalEditPhase.FINISHED && it.pendingSHA256 == null }
    // Unconfirmed finishes remain visible even when ordinary completed history is collapsed.
    val displayed = rows.filter { it.phase != ExternalEditPhase.FINISHED || it.pendingSHA256 != null || showHistory }
    LaunchedEffect(activity, taskID, workspaceID, suggestedPath) {
        if (!opened && activity != null && suggestedPath.isNotBlank()) {
            opened = true
            val existing = rows.firstOrNull { it.logicalPath == suggestedPath && it.linuxWorkingPath == null &&
                it.phase in setOf(ExternalEditPhase.EDITING, ExternalEditPhase.SAVED, ExternalEditPhase.PAUSED) }
            // suggestedPath now comes from the user's explicit file-tree selection.
            // Resume/rotation does not relaunch this service-owned handoff.
            service.openAndroid(activity, owner, suggestedPath, existing?.id,
                forceChooser = false, allowed = admission())
        }
    }
    FloeSettingsContentDensity(compact = !wide) {
        FloePageSheet(visible = true, onDismiss = ::closeEditor,
            widthFraction = if (wide) 0.62f else 1f, heightFraction = 0.78f,
            placement = if (wide) FloeSheetPlacement.CENTER else FloeSheetPlacement.BOTTOM,
            topInset = if (wide) 0.dp else FloeLayout.SettingsSheetTopInset) {
            Column(Modifier.fillMaxSize().padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                    FloeText(stringResource(R.string.external_edit_title), style = Floe.typography.title,
                        modifier = Modifier.weight(1f))
                    FloeCapsuleAction(label = stringResource(R.string.external_edit_done), onClick = ::closeEditor)
                }
                Column(Modifier.fillMaxWidth().weight(1f).verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    FloeText(stringResource(R.string.external_edit_description), style = Floe.typography.metadata,
                        color = Floe.colors.secondaryLabel)
                    FloeText(path, style = Floe.typography.evidence)
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        FloeCapsuleAction(label = stringResource(if (state.preparing) R.string.external_edit_preparing else R.string.external_edit_open),
                            enabled = activity != null && path.isNotBlank() && !state.preparing && !selectedBusy,
                            onClick = { activity?.let { service.openAndroid(it, owner, path, allowed = admission()) } })
                        FloeCapsuleAction(label = stringResource(R.string.external_edit_choose_app),
                            enabled = activity != null && path.isNotBlank() && !state.preparing && !selectedBusy,
                            onClick = { activity?.let {
                                val existing = rows.firstOrNull { row -> row.logicalPath == path && row.linuxWorkingPath == null &&
                                    row.phase in setOf(ExternalEditPhase.EDITING, ExternalEditPhase.SAVED, ExternalEditPhase.PAUSED) }
                                service.openAndroid(it, owner, path, existing?.id, forceChooser = true, allowed = admission())
                            } })
                        FloeCapsuleAction(label = stringResource(R.string.external_edit_linux),
                            enabled = path.isNotBlank() && !state.preparing && !selectedBusy,
                            onClick = {
                                if (foreground.get() != null && requestIsCurrent()) {
                                    foreground.set(null)
                                    onOpenLinux(path)
                                }
                            })
                    }
                    state.failure?.let { code ->
                        FloeText(stringResource(when (code) {
                            "noEditor" -> R.string.external_edit_no_handler
                            "editorAlreadyOpen" -> R.string.external_edit_already_open
                            else -> if (selected == null) R.string.external_edit_open_error else R.string.external_edit_retry_error
                        }), style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                        var details by remember(code) { mutableStateOf(false) }
                        FloeCapsuleAction(label = stringResource(R.string.external_edit_details), onClick = { details = !details })
                        if (details) FloeText(code.takeIf { it.matches(Regex("[A-Za-z0-9_:-]{1,80}")) }
                            ?: "operationFailed", style = Floe.typography.evidence)
                    }
                    if (completed.isNotEmpty()) FloeCapsuleAction(
                        label = if (showHistory) stringResource(R.string.external_edit_history_hide)
                            else stringResource(R.string.external_edit_history_show, completed.size),
                        onClick = { showHistory = !showHistory })
                    displayed.forEach { row ->
                        FloeSectionHeader(row.displayName)
                        val label = when (row.phase) {
                            ExternalEditPhase.EDITING -> R.string.external_edit_waiting
                            ExternalEditPhase.COMMITTING -> R.string.external_edit_saving
                            ExternalEditPhase.SAVED -> R.string.external_edit_saved
                            ExternalEditPhase.CONFLICT -> R.string.external_edit_conflict
                            ExternalEditPhase.SOURCE_PENDING -> R.string.external_edit_source_pending
                            ExternalEditPhase.PAUSED -> R.string.external_edit_retry_error
                            ExternalEditPhase.FINISHED -> if (row.pendingSHA256 != null)
                                R.string.external_edit_unconfirmed else R.string.external_edit_finished
                        }
                        FloeText(stringResource(label), style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                        if (row.errorCode == "noEditor") FloeText(stringResource(R.string.external_edit_no_handler))
                        val busy = row.id in state.busy
                        if (row.linuxWorkingPath == null && row.phase in setOf(
                                ExternalEditPhase.EDITING, ExternalEditPhase.SAVED, ExternalEditPhase.PAUSED)) {
                            FloeCapsuleAction(label = stringResource(R.string.external_edit_open),
                                enabled = activity != null && !busy && !state.preparing,
                                onClick = {
                                    path = row.logicalPath
                                    activity?.let { service.openAndroid(it, owner, row.logicalPath, row.id, allowed = admission()) }
                                })
                        }
                        var viewerFailed by remember(owner, row.id) { mutableStateOf(false) }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            FloeCapsuleAction(label = stringResource(R.string.external_edit_view_copy), enabled = activity != null,
                                onClick = {
                                    if (admission().invoke()) activity?.let { viewerFailed = !service.viewCopy(it, row.id) }
                                })
                            FloeCapsuleAction(label = stringResource(R.string.external_edit_view_original), enabled = activity != null,
                                onClick = {
                                    if (admission().invoke()) activity?.let { viewerFailed = !service.viewOriginal(it, row.id) }
                                })
                        }
                        if (viewerFailed) FloeText(
                            stringResource(R.string.message_attachment_external_unavailable),
                            style = Floe.typography.metadata,
                        )
                        if (row.phase == ExternalEditPhase.CONFLICT) FloeText(
                            stringResource(R.string.external_edit_conflict_description), style = Floe.typography.metadata)
                        if (row.id != selected?.id) ExternalEditActions(service, row, busy)
                    }
                }
                // The selected edit's finish/conflict actions never scroll out
                // beneath an unbounded list of previous edits or the keyboard.
                selected?.let { ExternalEditActions(service, it, it.id in state.busy) }
            }
        }
    }
}

@Composable
private fun ExternalEditActions(service: ExternalEditController, row: ExternalEditRecord, busy: Boolean) {
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (row.phase == ExternalEditPhase.CONFLICT) {
            FloeCapsuleAction(label = stringResource(R.string.external_edit_use_copy), enabled = !busy,
                onClick = { service.resolve(row.id, true, row.editedSHA256, row.conflictSHA256) })
            FloeCapsuleAction(label = stringResource(R.string.external_edit_keep_current), enabled = !busy,
                onClick = { service.resolve(row.id, false, row.editedSHA256, row.conflictSHA256) })
        } else if (row.phase != ExternalEditPhase.FINISHED) {
            FloeCapsuleAction(label = stringResource(R.string.external_edit_check), enabled = !busy,
                onClick = { service.retry(row.id) })
            FloeCapsuleAction(label = stringResource(R.string.external_edit_finish), enabled = !busy,
                onClick = { service.finish(row.id) })
        }
    }
}
