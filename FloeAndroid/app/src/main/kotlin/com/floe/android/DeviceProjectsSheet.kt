// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import com.floe.android.core.devicelink.*
import com.floe.android.design.*
import com.floe.android.host.devicesync.*
import java.io.File
import java.util.UUID
import kotlinx.coroutines.*

@Composable
internal fun DeviceProjectsSheet(host: DeviceHistorySyncHost, peer: DeviceHistoryPeer, dismiss: () -> Unit) {
    var projects by remember { mutableStateOf(emptyList<DeviceProject>()) }
    var selected by remember { mutableStateOf<DeviceProject?>(null) }
    var refresh by remember { mutableIntStateOf(0) }
    var notice by remember { mutableIntStateOf(R.string.device_v2_loading) }
    LaunchedEffect(peer.id, refresh) {
        while (isActive) {
            try {
                val available = host.projects(peer.id)
                ensureActive()
                projects = available
                if (selected !in available) selected = null
                notice = if (available.isEmpty()) R.string.device_v2_empty else 0
            } catch (e: Exception) {
                ensureActive()
                val reason = (e as? DeviceHistorySyncException)?.error
                if (reason == DeviceHistorySyncError.NOT_SHARED || reason == DeviceHistorySyncError.UNSUPPORTED_VERSION ||
                    !host.isPaired(peer.id)) {
                    projects = emptyList()
                    selected = null
                }
                notice = when (reason) {
                    DeviceHistorySyncError.NOT_SHARED -> R.string.device_v2_empty
                    DeviceHistorySyncError.UNSUPPORTED_VERSION -> R.string.device_v2_legacy
                    else -> R.string.device_v2_error
                }
                if (reason == DeviceHistorySyncError.UNSUPPORTED_VERSION) break
            }
            delay(if (selected == null) 4500 else 8000)
        }
    }
    DeviceSyncSheet(peer.name, dismiss, showBeta = true) {
        if (notice != 0) SyncCaption(stringResource(notice))
        FloeSettingsSectionCard(stringResource(R.string.device_v2_projects)) {
            projects.forEach { project ->
                FloeSectionRow(title = { FloeText(project.name) }, onClick = { selected = project }, enabled = notice == 0)
            }
            FloeActionRow(stringResource(R.string.device_v2_refresh), { refresh++ })
        }
    }
    selected?.let { project ->
        key(peer.id, project) {
            val gateway = remember { host.projectTasks(peer.id, project) }
            ProjectTasks(host, peer, gateway) { selected = null }
        }
    }
}

@Composable
private fun ProjectTasks(host: DeviceHistorySyncHost, peer: DeviceHistoryPeer, gateway: ProjectTaskGateway,
    dismiss: () -> Unit) {
    var text by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var pending by remember { mutableStateOf(true) }
    var unknown by remember { mutableStateOf(false) }
    var tasks by remember { mutableStateOf(listOf<UUID>()) }
    var selected by remember { mutableStateOf<UUID?>(null) }
    var notice by remember { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()

    suspend fun update(create: String? = null, retry: Boolean = false) {
        if (busy) return
        busy = true
        try {
            val prior = gateway.local()
            tasks = prior.tasks
            val result = when {
                prior.pending != null -> gateway.reconcile(retry)
                create != null -> gateway.create(create)
                else -> null
            }
            val local = gateway.local()
            tasks = local.tasks
            pending = local.pending != null
            unknown = result?.state == "unknown"
            notice = when (result?.state) {
                "unknown" -> R.string.device_v2_unknown
                "pending" -> R.string.device_v2_pending
                "rejected" -> R.string.device_v2_reject
                else -> 0
            }
            if (result?.state == "accepted" && (create != null || retry)) {
                text = ""
                selected = result.conversationID
            }
        } catch (e: Exception) {
            currentCoroutineContext().ensureActive()
            pending = true
            unknown = false
            notice = R.string.device_v2_error
            if ((e as? DeviceHistorySyncException)?.error == DeviceHistorySyncError.NOT_SHARED) dismiss()
        } finally { busy = false }
    }

    LaunchedEffect(gateway, selected) {
        if (selected == null) {
            do {
                update()
                delay(3500)
            } while (pending && !unknown)
        }
    }

    DeviceSyncSheet(gateway.project.name, dismiss, showBeta = true) {
        SyncCaption(peer.name)
        if (notice != 0) SyncCaption(stringResource(notice))
        FloeSettingsSectionCard(null) {
            if (pending) {
                FloeActionRow(stringResource(R.string.device_v2_refresh), { scope.launch { update() } }, enabled = !busy)
                if (unknown) FloeActionRow(stringResource(R.string.device_v2_retry),
                    { scope.launch { update(retry = true) } }, enabled = !busy)
            } else {
                FloeFormTextField(stringResource(R.string.device_v2_prompt), text,
                    { if (!busy && it.encodeToByteArray().size <= 65536) text = it },
                    singleLine = false, minLines = 3, maxLines = 7)
                FloeActionRow(stringResource(if (busy) R.string.device_v2_working else R.string.device_v2_submit),
                    { scope.launch { update(create = text.trim()) } }, enabled = !busy && text.isNotBlank())
            }
        }
        if (tasks.isNotEmpty()) FloeSettingsSectionCard(stringResource(R.string.device_v2_recent)) {
            tasks.forEachIndexed { index, task ->
                FloeSectionRow(title = { FloeText(stringResource(R.string.device_v2_task, tasks.size - index)) },
                    onClick = { selected = task }, enabled = !busy)
            }
        }
    }
    selected?.let { id ->
        RemoteTaskDetailSheet(host, peer, id, gateway.project.name, { selected = null }, gateway)
    }
}

@Composable
internal fun DeviceTaskResults(host: DeviceHistorySyncHost, peerId: String, gateway: ProjectTaskGateway,
    task: UUID, run: UUID) = key(task, run, gateway) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var path by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var staged by remember { mutableStateOf<File?>(null) }
    var size by remember { mutableStateOf<Long?>(null) }
    var error by remember { mutableStateOf(false) }
    DisposableEffect(Unit) { onDispose { staged?.delete() } }
    val save = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri ->
        val file = staged ?: return@rememberLauncherForActivityResult
        scope.launch {
            try {
                if (uri != null) {
                    check(gateway.project in host.projects(peerId))
                    size = withContext(Dispatchers.IO) {
                        check(gateway.isPaired(peerId))
                        val count = checkNotNull(context.contentResolver.openOutputStream(uri, "wt")).use { out ->
                            file.inputStream().use { it.copyTo(out) }
                        }
                        check(count == file.length())
                        count
                    }
                }
            } catch (e: Exception) {
                ensureActive()
                error = true
            } finally { file.delete(); staged = null; busy = false }
        }
    }
    fun retrieve(relative: String?) {
        if (busy) return
        busy = true
        size = null
        error = false
        scope.launch {
            var temp: File? = null
            try {
                val verified = withContext(Dispatchers.IO) {
                    val file = File.createTempFile("remote-result-", ".part", context.cacheDir)
                    temp = file
                    val count = file.outputStream().buffered().use { out ->
                        gateway.result(task, run, relative) { out.write(it) }
                    }
                    check(file.length() == count)
                    file
                }
                staged = verified
                save.launch(relative?.substringAfterLast('/') ?: "reply.txt")
            } catch (e: Exception) {
                temp?.delete()
                staged = null
                busy = false
                ensureActive()
                error = true
            }
        }
    }
    FloeSettingsSectionCard(stringResource(R.string.device_v2_files)) {
        FloeActionRow(stringResource(R.string.device_v2_save), { retrieve(null) }, enabled = !busy)
        if (gateway.project.files) {
            FloeFormTextField(stringResource(R.string.device_v2_path), path, { path = it.take(4096) })
            FloeActionRow(stringResource(R.string.device_v2_savefile), { retrieve(path) },
                enabled = !busy && DeviceWorkspacePath.collisionKey(path) != null)
        }
    }
    if (busy) SyncCaption(stringResource(R.string.device_v2_working))
    if (error) SyncCaption(stringResource(R.string.device_v2_refused))
    size?.let { SyncCaption(stringResource(R.string.device_v2_saved, it)) }
}
