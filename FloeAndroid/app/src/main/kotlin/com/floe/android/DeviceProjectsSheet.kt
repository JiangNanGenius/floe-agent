// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.res.stringResource
import androidx.core.content.FileProvider
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.floe.android.core.devicelink.*
import com.floe.android.design.*
import com.floe.android.host.devicesync.*
import com.floe.android.host.entryflow.C07EntryContentClass
import com.floe.android.host.entryflow.C07SharePolicy
import com.floe.android.host.spacefiles.SpaceFilesNames
import java.io.File
import java.util.UUID
import kotlinx.coroutines.*

@Composable
internal fun DeviceProjectsSheet(host: DeviceHistorySyncHost, peer: DeviceHistoryPeer, dismiss: () -> Unit) {
    key(host, peer.id) { PairedProjects(host, peer, dismiss) }
}

@Composable
private fun projectCaption(code: String?): String = if (code == null) {
    stringResource(R.string.device_project_code_unavailable)
} else stringResource(R.string.device_project_code, code)

@Composable
private fun PairedProjects(host: DeviceHistorySyncHost, peer: DeviceHistoryPeer, dismiss: () -> Unit) {
    // Page-local only. A C1 denial can close its sheet, but never owns the ordinary composer.
    val drafts = remember { mutableMapOf<Pair<UUID, UUID>, MutableState<String>>() }
    var projects by remember { mutableStateOf(emptyList<DeviceProject>()) }
    var selected by remember { mutableStateOf<DeviceProject?>(null) }
    var refresh by remember { mutableIntStateOf(0) }
    var directoryRead by remember { mutableLongStateOf(0L) }
    var projectChanged by remember { mutableStateOf(false) }
    var notice by remember { mutableIntStateOf(R.string.device_v2_loading) }
    LaunchedEffect(peer.id, refresh) {
        while (isActive) {
            try {
                val available = host.projects(peer.id)
                ensureActive()
                projects = available
                directoryRead++
                if (selected != null && selected !in available) {
                    projectChanged = true
                    selected = null
                }
                notice = if (available.isEmpty()) R.string.device_v2_empty else 0
            } catch (e: Exception) {
                ensureActive()
                projects = emptyList()
                val reason = (e as? DeviceHistorySyncException)?.error
                if (reason == DeviceHistorySyncError.NOT_SHARED || reason == DeviceHistorySyncError.UNSUPPORTED_VERSION ||
                    !host.isPaired(peer.id)) {
                    selected = null
                }
                notice = when (reason) {
                    DeviceHistorySyncError.NOT_SHARED -> R.string.device_project_code_refresh
                    DeviceHistorySyncError.UNSUPPORTED_VERSION -> R.string.device_v2_legacy
                    DeviceHistorySyncError.UNAVAILABLE -> R.string.device_once_unavailable
                    else -> R.string.device_v2_error
                }
                if (reason == DeviceHistorySyncError.UNSUPPORTED_VERSION) break
            }
            delay(if (selected == null) 4500 else 8000)
        }
    }
    val codes = remember(projects) { DeviceProjectCodes(projects) }
    DeviceSyncSheet(peer.name, dismiss, showBeta = true) {
        if (notice != 0) SyncCaption(stringResource(notice))
        else if (projectChanged) SyncCaption(stringResource(R.string.device_once_changed))
        FloeSettingsSectionCard(stringResource(R.string.device_v2_projects)) {
            projects.forEach { project ->
                FloeSectionRow(
                    title = { FloeText(project.name) },
                    caption = projectCaption(codes.code(project)),
                    onClick = {
                        if (notice == 0 && project in projects) {
                            projectChanged = false
                            selected = project
                        }
                    },
                    enabled = notice == 0,
                )
            }
            FloeActionRow(stringResource(R.string.device_v2_refresh), { projectChanged = false; refresh++ })
        }
    }
    selected?.let { project ->
        key(peer.id, project) {
            val gateway = remember { host.projectTasks(peer.id, project) }
            val draft = remember { drafts.getOrPut(project.projectID to project.grantID) { mutableStateOf("") } }
            ProjectTasks(host, peer, gateway, draft, codes.code(project), notice == 0, directoryRead, onAccessLost = {
                if (selected == project) {
                    projects = emptyList()
                    projectChanged = true
                    selected = null
                    notice = R.string.device_v2_loading
                    refresh++
                }
            }) { if (selected == project) selected = null }
        }
    }
}

@Composable
private fun ProjectTasks(host: DeviceHistorySyncHost, peer: DeviceHistoryPeer, gateway: ProjectTaskGateway,
    draft: MutableState<String>, code: String?, current: Boolean, directoryRead: Long,
    onAccessLost: () -> Unit, dismiss: () -> Unit) {
    val caption = if (current) projectCaption(code) else stringResource(R.string.device_once_unavailable)
    val liveCode by rememberUpdatedState(code.takeIf { current })
    var text by draft
    var busy by remember { mutableStateOf(false) }
    var pending by remember { mutableStateOf(true) }
    var unknown by remember { mutableStateOf(false) }
    var waitingStop by remember { mutableStateOf<DeviceRemoteControlRequest.Stop?>(null) }
    var tasks by remember { mutableStateOf(listOf<UUID>()) }
    var selected by remember { mutableStateOf<UUID?>(null) }
    var confirmEnd by remember(waitingStop, selected, liveCode) { mutableStateOf(false) }
    val confirmingEnd by rememberUpdatedState(confirmEnd)
    var notice by remember { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()

    suspend fun update(create: String? = null, retry: Boolean = false,
                       endWait: DeviceRemoteControlRequest.Stop? = null) {
        if (busy) return
        busy = true
        var readingReceipt = false
        try {
            val prior = gateway.local()
            readingReceipt = prior.pending != null
            currentCoroutineContext().ensureActive()
            // A changed directory requires a new tap. Routing stays bound to the original gateway.
            if ((create != null || retry || endWait != null) && (code == null || liveCode != code)) return
            tasks = prior.tasks
            val stop = prior.pendingStop()
            waitingStop = stop
            val result = when {
                endWait != null -> {
                    if (stop != endWait || selected != null) throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
                    gateway.dismissStopWait(endWait)
                    null
                }
                prior.pending != null -> gateway.reconcile(retry, expected = prior.pending)
                create != null -> gateway.create(create)
                else -> null
            }
            val local = gateway.local()
            currentCoroutineContext().ensureActive()
            if (!gateway.isPaired(peer.id)) return
            tasks = local.tasks
            pending = local.pending != null
            waitingStop = local.pendingStop()
            unknown = result?.state == "unknown"
            val question = result?.questionResult(prior.pending)?.notice
            notice = question?.label ?: when {
                endWait != null -> R.string.device_remote_notice_unconfirmed_stop
                stop != null && (unknown || result?.state == "pending") ->
                    if (pending) R.string.device_remote_notice_unconfirmed_stop else R.string.device_v2_stop_round_ended
                unknown -> R.string.device_v2_unknown
                result?.state == "pending" -> R.string.device_v2_pending
                result?.state == "rejected" -> R.string.device_v2_reject
                else -> 0
            }
            if (result?.state == "accepted" && question == null && stop == null && (create != null || retry)) {
                val sentThisDraft = if (prior.pending == null) create == text.trim() else prior.matchesCreation(text)
                if (sentThisDraft) text = ""
                selected = result.conversationID
            }
        } catch (e: Exception) {
            currentCoroutineContext().ensureActive()
            pending = true
            unknown = false
            val reason = (e as? DeviceHistorySyncException)?.error
            notice = if (readingReceipt && reason == DeviceHistorySyncError.INVALID_RESPONSE) R.string.device_v2_pending
                else R.string.device_v2_error
            if (reason == DeviceHistorySyncError.NOT_SHARED) dismiss()
        } finally { busy = false }
    }

    LaunchedEffect(gateway, selected) {
        if (selected == null) {
            do {
                if (!confirmingEnd) update()
                delay(3500)
            } while (pending && !unknown)
        }
    }

    DeviceSyncSheet(gateway.project.name, dismiss, showBeta = true) {
        SyncCaption(peer.name)
        SyncCaption(caption)
        if (notice != 0 && (current || notice != R.string.device_v2_error)) SyncCaption(stringResource(notice))
        FloeSettingsSectionCard(null) {
            if (pending) {
                FloeActionRow(stringResource(R.string.device_v2_refresh), { scope.launch { update() } }, enabled = !busy)
                if (waitingStop != null) FloeActionRow(stringResource(R.string.device_v2_end_stop_wait),
                    { if (!busy) confirmEnd = true }, enabled = !busy && liveCode != null)
                else if (unknown) FloeActionRow(stringResource(R.string.device_v2_retry),
                    { scope.launch { update(retry = true) } }, enabled = !busy && liveCode != null)
            } else {
                FloeFormTextField(stringResource(R.string.device_v2_prompt), text,
                    { if (!busy && it.encodeToByteArray().size <= 65536) text = it },
                    singleLine = false, minLines = 3, maxLines = 7)
                FloeActionRow(stringResource(if (busy) R.string.device_v2_working else R.string.device_v2_submit),
                    { scope.launch { update(create = text.trim()) } }, enabled = !busy && liveCode != null && text.isNotBlank())
            }
        }
        if (current && code != null && gateway.project.supportsFollow) {
            key(gateway, code) {
                DeviceOnceFollowSection(host, peer, gateway.project, code, directoryRead, onAccessLost)
            }
        }
        if (tasks.isNotEmpty()) FloeSettingsSectionCard(stringResource(R.string.device_v2_recent)) {
            tasks.forEachIndexed { index, task ->
                FloeSectionRow(title = { FloeText(stringResource(R.string.device_v2_task, tasks.size - index)) },
                    onClick = { selected = task }, enabled = !busy && current)
            }
        }
    }
    selected?.let { id ->
        RemoteTaskDetailSheet(host, peer, id, gateway.project.name, { selected = null }, gateway,
            projectCaption = caption, projectCurrent = current)
    }
    waitingStop?.let { stop ->
        if (confirmEnd && selected == null && liveCode != null && pending) {
            val index = tasks.indexOf(stop.conversationID)
            val label = if (index < 0) gateway.project.name else stringResource(R.string.device_v2_task, tasks.size - index)
            FloeConfirmDialog(
                title = stringResource(R.string.device_v2_end_stop_wait),
                message = stringResource(R.string.device_v2_end_stop_message, label),
                confirmLabel = stringResource(R.string.device_v2_end_stop_wait),
                dismissLabel = stringResource(R.string.cancel),
                onConfirm = {
                    confirmEnd = false
                    scope.launch { update(endWait = stop) }
                },
                onDismiss = { confirmEnd = false },
            )
        }
    }
}

// The system document and the optional viewer copy have different lifetimes.
// A failed handoff can change the message, never the confirmed byte count.
private data class ResultNotice(val label: Int, val savedBytes: Long? = null)

internal fun deviceResultRetryLabel(isFinalReply: Boolean): Int =
    if (isFinalReply) R.string.device_result_retry_reply else R.string.device_result_retry_file

internal enum class DeviceResultSaveFeedback(val label: Int) {
    NONE(R.string.device_result_fetch_after_reconnect),
    UNCONFIRMED(R.string.device_result_save_unconfirmed),
    SAVED(R.string.device_result_saved_offline);

    // A provider may create the target before returning. Only plain cancellation is silent.
    fun afterPicker(code: Int, hasUri: Boolean) =
        if (code == Activity.RESULT_CANCELED && !hasUri) this else UNCONFIRMED
}

@Composable
internal fun DeviceTaskResults(host: DeviceHistorySyncHost, peerId: String, gateway: ProjectTaskGateway,
    task: UUID, run: UUID, enabled: Boolean, saveFeedback: MutableState<DeviceResultSaveFeedback>) = key(task, run, gateway) {
    // Do not detach the picker on pause. Its return independently verifies the round.
    val mayStart by rememberUpdatedState(enabled)
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var path by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var staged by remember { mutableStateOf<ProjectTaskGateway.StagedResult?>(null) }
    var awaitingPicker by remember { mutableStateOf(false) }
    var resultNotice by remember { mutableStateOf<ResultNotice?>(null) }
    var ready by remember { mutableStateOf<ProjectTaskGateway.StagedResult?>(null) }
    var previousCopy by remember { mutableStateOf(false) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var foreground by remember { mutableLongStateOf(0L) }

    fun clearCopy() {
        ready?.discard()
        ready = null
        previousCopy = false
        resultNotice = null
        saveFeedback.value = DeviceResultSaveFeedback.NONE
    }

    DisposableEffect(Unit) {
        onDispose { staged?.discard(); ready?.discard() }
    }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) foreground++
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val save = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (!awaitingPicker) return@rememberLauncherForActivityResult
        awaitingPicker = false
        val file = staged ?: return@rememberLauncherForActivityResult
        val uri = result.data?.data
        saveFeedback.value = saveFeedback.value.afterPicker(result.resultCode, uri != null)
        if (result.resultCode != Activity.RESULT_OK || uri == null) {
            if (!file.canSaveAs) {
                file.discard()
                staged = null
            }
            busy = false
            return@rememberLauncherForActivityResult
        }
        scope.launch {
            try {
                check(uri.scheme == "content" && gateway.isPaired(peerId))
                val keep = deviceResultViewType(file.displayName) != null
                val bytes = file.save(host::projects, keepPreview = keep,
                    destinationKey = deviceResultDocumentKey(uri)) {
                    checkNotNull(context.contentResolver.openOutputStream(uri, "wt"))
                }
                ensureActive()
                // Commit the replacement only after the new destination has closed successfully.
                ready?.discard()
                ready = file.takeIf { it.canView(peerId, task, run, path) }
                previousCopy = false
                val label = if (keep && ready == null) R.string.device_result_saved_without_preview
                    else R.string.device_v2_saved
                resultNotice = ResultNotice(label, bytes)
                saveFeedback.value = DeviceResultSaveFeedback.SAVED
            } catch (e: Exception) {
                ensureActive()
                // Keep UNCONFIRMED even if the provider wrote all bytes before close failed.
            } finally {
                if (!isActive || !file.canSaveAs) {
                    if (ready !== file) file.discard()
                    staged = null
                }
                busy = false
            }
        }
    }
    fun chooseDestination(file: ProjectTaskGateway.StagedResult) {
        check(staged === file && gateway.isPaired(peerId) &&
            lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))
        awaitingPicker = true
        try {
            save.launch(deviceResultDestination(file.displayName))
        } catch (error: Exception) {
            awaitingPicker = false
            throw error
        }
    }
    fun retrieve(relative: String?) {
        if (!mayStart || busy || staged != null) return
        busy = true
        // The same path may now resolve to different bytes. Do not retire a verified
        // preview on a failed fetch or a dismissed picker, or label it as the new file.
        if (ready?.canView(peerId, task, run, relative) == true) {
            previousCopy = true
            resultNotice = null
        } else clearCopy()
        val origin = foreground
        scope.launch {
            try {
                val file = gateway.stageResult(context.cacheDir, task, run, relative)
                staged = file
                ensureActive()
                check(origin == foreground)
                chooseDestination(file)
            } catch (e: Exception) {
                staged?.discard()
                staged = null
                busy = false
                ensureActive()
                if (ready?.canView(peerId, task, run, relative) != true) clearCopy()
                resultNotice = ResultNotice(R.string.device_v2_refused)
            }
        }
    }
    fun view(file: ProjectTaskGateway.StagedResult) {
        if (!mayStart || busy || file !== ready || !file.canView(peerId, task, run, path)) return
        val savedBytes = resultNotice?.savedBytes
        if (!previousCopy && savedBytes == null) return
        busy = true
        if (!previousCopy) resultNotice = ResultNotice(R.string.device_v2_saved, savedBytes)
        val origin = foreground
        scope.launch {
            try {
                file.view(host::projects) { copy ->
                    val chooser = deviceResultChooser(context, copy)
                    check(origin == foreground && file === ready && file.canView(peerId, task, run, path) &&
                        lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))
                    context.startActivity(chooser)
                }
            } catch (_: ActivityNotFoundException) {
                resultNotice = if (previousCopy) ResultNotice(R.string.device_result_previous_no_receiver)
                    else ResultNotice(R.string.device_result_saved_no_receiver, savedBytes)
            } catch (e: Exception) {
                ensureActive()
                if (!file.hasPreview) ready = null
                resultNotice = if (previousCopy) ResultNotice(R.string.device_result_previous_open_failed)
                    else ResultNotice(R.string.device_result_saved_open_failed, savedBytes)
            } finally { busy = false }
        }
    }
    if (!busy && saveFeedback.value == DeviceResultSaveFeedback.UNCONFIRMED) {
        SyncCaption(stringResource(saveFeedback.value.label))
    }
    FloeSettingsSectionCard(stringResource(R.string.device_v2_files)) {
        val retry = staged
        if (retry != null && !busy) {
            FloeActionRow(stringResource(deviceResultRetryLabel(retry.isFinalReply)), {
                if (busy || !mayStart || staged !== retry || !retry.canSaveAs) return@FloeActionRow
                busy = true
                try {
                    chooseDestination(retry)
                } catch (_: Exception) {
                    saveFeedback.value = DeviceResultSaveFeedback.UNCONFIRMED
                    busy = false
                }
            }, enabled = mayStart && retry.canSaveAs)
            FloeActionRow(stringResource(R.string.cancel), {
                if (!busy && staged === retry) {
                    retry.discard()
                    staged = null
                    resultNotice = null
                    if (!previousCopy) saveFeedback.value = DeviceResultSaveFeedback.NONE
                }
            })
        } else {
            FloeActionRow(stringResource(R.string.device_v2_save), { retrieve(null) }, enabled = mayStart && !busy)
        }
        if (gateway.project.files && retry == null) {
            FloeFormTextField(stringResource(R.string.device_result_relative_path), path, {
                if (!busy && staged == null && path != it) {
                    clearCopy()
                    path = it.take(4096)
                }
            }, enabled = mayStart && !busy)
            FloeActionRow(stringResource(R.string.device_result_save_current_file), { retrieve(path) },
                enabled = mayStart && !busy && DeviceWorkspacePath.collisionKey(path) != null)
            ready?.takeIf { it.canView(peerId, task, run, path) }?.let { file ->
                FloeActionRow(stringResource(if (previousCopy) R.string.device_result_open_previous
                    else R.string.message_attachment_open_with), { view(file) }, enabled = mayStart && !busy)
            }
        }
    }
    if (busy) SyncCaption(stringResource(R.string.device_v2_working))
    else resultNotice?.let { message ->
        val bytes = message.savedBytes
        SyncCaption(if (bytes == null) stringResource(message.label) else stringResource(message.label, bytes))
    }
    if (!busy && staged == null && ready?.canView(peerId, task, run, path) == true)
        SyncCaption(stringResource(if (previousCopy) R.string.device_result_previous_copy else R.string.device_result_view_copy))
}

// Use the same extension hints as the local entry flow. They are not a content
// attestation and never authorize import, editing, a second file, or a directory.
internal fun deviceResultViewType(name: String): String? {
    if (!SpaceFilesNames.isSafeSegment(name) || name.startsWith('.') ||
        name.substringAfterLast('.', "").firstOrNull()?.isWhitespace() == true) return null
    if (C07SharePolicy.extension(name) == "doc") return "application/msword"
    val format = C07SharePolicy.formatFor("", name) ?: return null
    return when (format.contentClass) {
        C07EntryContentClass.OFFICE, C07EntryContentClass.PDF -> format.mimeType
        C07EntryContentClass.CAD -> format.mimeType.takeUnless {
            it == "application/octet-stream" || it == "text/plain"
        }
        else -> null
    }
}

// Different tree paths and query parameters can refer to the same SAF document.
internal fun deviceResultDocumentKey(uri: android.net.Uri): String? {
    if (uri.scheme != "content") return null
    val authority = uri.authority?.takeIf { it.isNotBlank() } ?: return null
    val id = runCatching { android.provider.DocumentsContract.getDocumentId(uri) }
        .getOrNull()?.takeIf { it.isNotEmpty() } ?: return null
    return java.security.MessageDigest.getInstance("SHA-256")
        .digest("$authority\u0000$id".encodeToByteArray()).joinToString("") { "%02x".format(it) }
}

internal fun deviceResultDestination(name: String) = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
    addCategory(Intent.CATEGORY_OPENABLE)
    type = deviceResultViewType(name) ?: if (name == "reply.txt") "text/plain" else "application/octet-stream"
    putExtra(Intent.EXTRA_TITLE, name)
}

internal fun deviceResultChooser(context: Context, copy: File): Intent {
    // The same provider also serves edit copies. Those must never enter this route.
    val folder = checkNotNull(copy.parentFile)
    val root = File(context.cacheDir.canonicalFile, "message-attachment-previews")
    check(UUID.fromString(folder.name).toString() == folder.name &&
        copy.canonicalFile == File(File(root, folder.name), copy.name))
    val type = checkNotNull(deviceResultViewType(copy.name))
    val uri = FileProvider.getUriForFile(context, context.packageName + ".externaledits", copy)
    val view = Intent(Intent.ACTION_VIEW).apply {
        setDataAndType(uri, type)
        clipData = ClipData.newRawUri(copy.name, uri)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }
    return Intent.createChooser(view, null).apply {
        // Do not send the attachment back into Floe's own import flow.
        putExtra(Intent.EXTRA_EXCLUDE_COMPONENTS, arrayOf(ComponentName(context, MainActivity::class.java)))
    }
}
