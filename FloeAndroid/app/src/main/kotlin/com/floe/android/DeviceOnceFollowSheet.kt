// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.floe.android.core.devicelink.*
import com.floe.android.design.*
import com.floe.android.host.devicesync.*
import java.text.DateFormat
import java.util.Date
import java.util.UUID
import kotlinx.coroutines.*

/** Only mounted from a live project directory, never from an ordinary task or a legacy Mac draft. */
@Composable
internal fun DeviceOnceFollowSection(
    host: DeviceHistorySyncHost, peer: DeviceHistoryPeer, project: DeviceProject, code: String,
    directoryRead: Long, onLost: () -> Unit,
) {
    val state by host.state.collectAsState()
    if (!project.supportsFollow || !state.preferences.enabled || state.preferences.peers.none { it.id == peer.id } ||
        !host.isPaired(peer.id)) return
    var open by remember { mutableStateOf(false) }
    FloeSettingsSectionCard(null) {
        FloeActionRow(stringResource(R.string.device_once_title), { open = true })
    }
    if (open) {
        val reader = remember(host, peer.id, project) { host.followReader(peer.id, project) }
        DeviceOnceFollowSheet(reader, peer.name, project.name, code, directoryRead, { open = false }, onLost)
    }
}

@Composable
private fun DeviceOnceFollowSheet(
    reader: DeviceFollowReader, computer: String, project: String, code: String, directoryRead: Long,
    dismiss: () -> Unit, onLost: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    var folder by remember { mutableStateOf("") }
    var kind by remember { mutableStateOf(DeviceFollowKind.QUOTE) }
    var history by remember { mutableStateOf<List<OnceRecord>?>(null) }
    var selected by remember { mutableStateOf<FollowIntent?>(null) }
    var reading by remember { mutableStateOf<FollowReading?>(null) }
    var lookup by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var message by remember { mutableIntStateOf(0) }
    var unavailable by remember { mutableStateOf(false) }

    // No separate timer. Only revalidate a visible draft on an existing successful
    // directory refresh. A directory alone cannot prove that its subfolder still exists.
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var presentation by remember { mutableLongStateOf(0L) }

    fun hideDraft() {
        reading = null
        lookup = true
        message = R.string.device_once_result_unknown
    }

    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) {
                presentation++
                if (reading?.plan?.checks?.singleOrNull()?.draft != null) hideDraft()
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }

    fun perform(intent: FollowIntent?, reviewing: Boolean = false, action: suspend () -> FollowReading?) {
        if (busy) return
        val shown = presentation
        busy = true
        message = 0
        unavailable = false
        selected = intent
        if (!reviewing) reading = null
        lookup = false
        scope.launch {
            try {
                val result = action()
                ensureActive()
                if (result?.plan?.checks?.singleOrNull()?.draft != null &&
                    (shown != presentation || !lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))) {
                    hideDraft()
                } else reading = result
            } catch (e: Exception) {
                ensureActive()
                reading = null
                when (val cause = (e as? DeviceHistorySyncException)?.error) {
                    DeviceHistorySyncError.NOT_SHARED, DeviceHistorySyncError.UNSUPPORTED_VERSION -> {
                        history = null
                        selected = null
                        lookup = false
                        onLost()
                    }
                    else -> {
                        val record = try { intent?.let { reader.localRecord(it) } }
                        catch (_: Exception) { ensureActive(); null }
                        ensureActive()
                        lookup = record != null
                        unavailable = cause == DeviceHistorySyncError.UNAVAILABLE ||
                            cause == DeviceHistorySyncError.DISCONNECTED
                        message = when {
                            record?.acknowledged == true -> R.string.device_once_result_unknown
                            record != null -> R.string.device_once_unknown
                            unavailable -> 0
                            cause == DeviceHistorySyncError.BUSY -> R.string.device_once_busy
                            cause == DeviceHistorySyncError.CONFLICT -> R.string.device_once_changed
                            else -> R.string.device_once_unconfirmed
                        }
                    }
                }
            } finally { busy = false }
        }
    }

    fun load() {
        if (busy) return
        history = null
        perform(null) {
            val records = reader.onceHistory()
            currentCoroutineContext().ensureActive()
            history = records
            null
        }
    }

    fun show(intent: FollowIntent) = perform(intent) { reader.readOnce(intent.planID) }
    LaunchedEffect(reader) { load() }
    LaunchedEffect(reader, directoryRead) {
        val visible = reading ?: return@LaunchedEffect
        if (visible.plan?.checks?.singleOrNull()?.draft != null && visible.intent == selected &&
            lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
            perform(visible.intent, reviewing = true) { reader.readOnce(visible.intent.planID) }
        }
    }
    val intent = selected
    val result = reading
    val location = folder.ifEmpty { "." }
    val valid = DeviceFollowPlan.permitsFolder(location)
    DeviceSyncSheet(stringResource(R.string.device_once_title), dismiss, showBeta = true) {
        FloeText(stringResource(R.string.device_once_computer, computer))
        FloeText(stringResource(R.string.device_once_project, project))
        SyncCaption(stringResource(R.string.device_project_code, code))
        if (busy && result == null) SyncCaption(stringResource(R.string.device_v2_loading))
        if (unavailable) SyncCaption(stringResource(R.string.device_once_unavailable))
        if (message != 0) SyncCaption(stringResource(message))
        if (intent != null) {
            FloeText(stringResource(onceKind(intent.kind)))
            SyncCaption(if (intent.folder == ".") stringResource(R.string.device_once_root) else intent.folder)
            if (result != null) {
                SyncCaption(stringResource(onceState(result)))
                result.plan?.checks?.singleOrNull()?.draft?.let { draft ->
                    SelectionContainer { FloeText(draft) }
                }
            }
            FloeSettingsSectionCard(null) {
                if (lookup || (result != null && result.plan?.state != DeviceFollowPlan.State.STOPPED &&
                    result.receipt != DeviceFollowReceipt.State.REJECTED)) {
                    FloeActionRow(stringResource(R.string.device_once_view), { show(intent) }, enabled = !busy)
                }
                FloeActionRow(stringResource(R.string.device_once_back), { load() }, enabled = !busy)
            }
        } else if (history == null) {
            if (!busy) FloeSettingsSectionCard(null) {
                FloeActionRow(stringResource(R.string.device_v2_refresh), { load() })
            }
        } else {
            val records = history.orEmpty()
            val (waiting, finished) = records.partition { it.unresolved }
            OnceRecordRows(waiting, busy) { show(it) }
            FloeSettingsSectionCard(null) {
                FloeFormTextField(stringResource(R.string.device_once_folder), folder,
                    { folder = it.take(1025) }, enabled = !busy, isError = !valid)
            }
            if (!valid) SyncCaption(stringResource(R.string.device_once_invalid))
            FloeSegmented(DeviceFollowKind.entries.map { stringResource(onceKind(it)) }, kind.ordinal,
                { index -> if (!busy) kind = DeviceFollowKind.entries[index] })
            SyncCaption(stringResource(R.string.device_once_scope))
            if (waiting.none { it.pendingFor(location, kind) }) FloeSettingsSectionCard(null) {
                FloeActionRow(stringResource(R.string.device_once_submit), {
                    if (!busy && valid) {
                        val fresh = FollowIntent(UUID.randomUUID(), location, kind, once = true)
                        perform(fresh) { reader.checkOnce(fresh, code, confirmed = true) }
                    }
                }, enabled = !busy && valid, testTag = "deviceFollow.confirmOnce")
            }
            OnceRecordRows(finished, busy) { show(it) }
        }
    }
}

@Composable
private fun OnceRecordRows(records: List<OnceRecord>, busy: Boolean, show: (FollowIntent) -> Unit) {
    if (records.isEmpty()) return
    val title = if (records.first().unresolved) null else stringResource(R.string.device_once_history)
    FloeSettingsSectionCard(title) {
        records.forEach { record ->
            val item = record.intent
            val name = if (item.folder == ".") stringResource(R.string.device_once_root) else item.folder
            val time = DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.MEDIUM).format(Date(record.updatedAt))
            FloeSectionRow(
                title = { FloeText(stringResource(onceKind(item.kind)) + " · " + name) },
                caption = if (record.unresolved)
                    stringResource(oncePending(record)) + " " + stringResource(R.string.device_once_view) + " · " + time
                else time,
                onClick = { show(item) }, enabled = !busy,
            )
        }
    }
}

private fun oncePending(record: OnceRecord) =
    if (record.acknowledged) R.string.device_once_result_unknown else R.string.device_once_unknown

private fun onceKind(kind: DeviceFollowKind) = when (kind) {
    DeviceFollowKind.QUOTE -> R.string.device_once_quote
    DeviceFollowKind.BRIEF -> R.string.device_once_brief
}

private fun onceState(reading: FollowReading): Int = when (reading.receipt) {
    DeviceFollowReceipt.State.REJECTED -> R.string.device_once_rejected
    DeviceFollowReceipt.State.UNKNOWN -> R.string.device_once_receipt_missing
    DeviceFollowReceipt.State.PENDING -> R.string.device_once_pending
    DeviceFollowReceipt.State.ACCEPTED -> when (reading.plan?.checks?.singleOrNull()?.outcome) {
        DeviceFollowCheck.Outcome.DRAFT -> R.string.device_once_draft
        DeviceFollowCheck.Outcome.UNCHANGED -> R.string.device_once_unchanged
        DeviceFollowCheck.Outcome.EMPTY -> R.string.device_once_empty
        DeviceFollowCheck.Outcome.FAILED -> R.string.device_once_failed
        null -> when (reading.plan?.state) {
            DeviceFollowPlan.State.ACTIVE -> R.string.device_once_accepted
            DeviceFollowPlan.State.STOPPED -> R.string.device_once_stopped
            else -> R.string.device_once_result_unknown
        }
    }
}
