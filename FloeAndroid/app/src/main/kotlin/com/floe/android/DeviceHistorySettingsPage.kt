// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.content.ClipData
import android.content.ClipboardManager
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.floe.android.core.devicelink.DeviceHistoryPairingTicket
import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import com.floe.android.core.devicelink.DeviceWorkspaceReceipt
import com.floe.android.design.Floe
import com.floe.android.design.FloeActionRow
import com.floe.android.design.FloeActivityIndicator
import com.floe.android.design.FloeBadgePill
import com.floe.android.design.FloeConfirmDialog
import com.floe.android.design.FloeDivider
import com.floe.android.design.FloeFormTextField
import com.floe.android.design.FloeIcons
import com.floe.android.design.FloeInlineSwitch
import com.floe.android.design.FloePageSheet
import com.floe.android.design.FloeSectionRow
import com.floe.android.design.FloeSettingsSectionCard
import com.floe.android.design.FloeText
import com.floe.android.design.FloeToolbarIconButton
import com.floe.android.design.IconGlyph
import com.floe.android.host.LocalNetworkAccessBroker
import com.floe.android.host.devicesync.DeviceHistoryPeer
import com.floe.android.host.devicesync.DeviceHistoryReceiveStage
import com.floe.android.host.devicesync.DeviceHistoryStatus
import com.floe.android.host.devicesync.DeviceHistorySyncCopy
import com.floe.android.host.devicesync.DeviceHistorySyncHost
import com.floe.android.host.devicesync.DeviceHistorySyncState
import io.github.robinpcrd.cupertino.section.SectionScope
import java.net.URI
import java.util.Locale
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

@Composable
internal fun DeviceHistorySettingsPage(localNetwork: LocalNetworkAccessBroker?) {
    val context = LocalContext.current
    val host = (context.applicationContext as FloeApplication).deviceHistorySync
    val state by host.state.collectAsState()
    val preferences = state.preferences
    val centers by host.members.collectAsState()
    var reviewing by remember { mutableStateOf<com.floe.android.core.devicelink.DeviceMember?>(null) }
    val settingsAvailable = state.storeReady && !state.busy && state.status != DeviceHistoryStatus.SETTINGS_FAILED
    val connected = settingsAvailable && state.fingerprint != null
    var editingRelay by remember { mutableStateOf(false) }
    var addingPeer by remember { mutableStateOf(false) }
    var selectedPeerId by remember { mutableStateOf<String?>(null) }
    var needsLocalAccess by remember { mutableStateOf(false) }
    val owner = remember { "device-sync:" + UUID.randomUUID() }
    val visible = remember { AtomicBoolean(true) }
    val pairingLabel = stringResource(R.string.device_history_pairing_info)
    DisposableEffect(visible) {
        visible.set(true)
        onDispose { visible.set(false) }
    }
    LaunchedEffect(localNetwork, preferences.enabled) {
        if (preferences.enabled) {
            localNetwork?.refreshCheck()
            needsLocalAccess = when (localNetwork?.state) {
                LocalNetworkAccessBroker.PermissionState.Denied,
                LocalNetworkAccessBroker.PermissionState.DeniedForever -> true
                else -> false
            }
        }
    }

    Column(
        Modifier.fillMaxWidth().testTag("deviceHistorySync.settings").padding(horizontal = 16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        FloeSettingsSectionCard(null, caption = { SyncCaption(stringResource(R.string.device_history_summary)) }) {
            SyncToggleRow(stringResource(R.string.device_history_enable), preferences.enabled,
                settingsAvailable, host::setEnabled)
            if (preferences.enabled) {
                SyncToggleRow(stringResource(R.string.device_history_public_relay), preferences.publicRelay,
                    settingsAvailable, host::setPublicRelay)
                FloeSectionRow(
                    title = { FloeText(stringResource(R.string.device_history_custom_relay)) },
                    trailing = { FloeText(preferences.customRelay?.let { URI(it).host }.orEmpty(),
                        style = Floe.typography.metadata, color = Floe.colors.secondaryLabel) },
                    onClick = { editingRelay = true }, enabled = settingsAvailable,
                )
                if (needsLocalAccess && localNetwork != null) {
                    FloeActionRow(stringResource(R.string.device_history_allow_lan), {
                        localNetwork.runExplicitAction(
                            ownerID = owner, endpoint = "https://localhost",
                            isCurrent = visible::get, onDenied = { needsLocalAccess = true },
                            dispatch = {
                                needsLocalAccess = false
                                if (host.state.value.fingerprint != null) host.refreshAddress() else host.retry()
                            },
                        )
                    }, enabled = settingsAvailable)
                }
            }
        }
        if (preferences.enabled) SyncCaption(stringResource(R.string.device_v2_relay))
        SyncStatus(state)
        if (state.status == DeviceHistoryStatus.START_FAILED || state.status == DeviceHistoryStatus.SETTINGS_FAILED) {
            FloeSettingsSectionCard(null) {
                FloeActionRow(stringResource(R.string.retry), host::retry, enabled = !state.busy && state.storeReady)
            }
        }
        if (preferences.enabled) {
            FloeSettingsSectionCard(stringResource(R.string.device_history_this_device)) {
                state.fingerprint?.let { fingerprint ->
                    FloeSectionRow(title = { Fingerprint(fingerprint) })
                }
                FloeActionRow(stringResource(R.string.device_history_copy_pairing), {
                    state.pairingCode?.let { code ->
                        context.getSystemService(ClipboardManager::class.java)
                            ?.setPrimaryClip(ClipData.newPlainText(pairingLabel, code))
                    }
                }, enabled = connected && state.pairingCode != null)
                FloeActionRow(stringResource(R.string.device_history_refresh_address), host::refreshAddress,
                    enabled = connected)
            }
            val discoveries = centers.values.flatMap { it.members }.distinctBy { it.address.endpointId }
                .filter { m -> preferences.peers.none { com.floe.android.core.devicelink.deviceNetworkID(it.id) == m.address.endpointId } }
            if (discoveries.isNotEmpty()) {
                FloeSettingsSectionCard(stringResource(R.string.device_v2_members)) {
                    discoveries.forEach { member ->
                        FloeSectionRow(title = { FloeText(member.name) }, onClick = { reviewing = member }, enabled = connected)
                    }
                }
                reviewing?.takeIf { it in discoveries }?.let { member ->
                    DeviceSyncSheet(stringResource(R.string.device_history_verify_fingerprint), { reviewing = null }) {
                        SyncCaption(stringResource(R.string.device_history_fingerprint_hint))
                        Fingerprint(member.address.endpointId)
                        FloeSettingsSectionCard(null) {
                            FloeActionRow(stringResource(R.string.device_history_confirm_pair), {
                                host.pair(DeviceHistoryPairingTicket(member.address), member.name)
                                reviewing = null
                            }, enabled = connected)
                        }
                    }
                }
            }
            FloeSettingsSectionCard(stringResource(R.string.device_history_peers)) {
                preferences.peers.forEach { peer ->
                    FloeSectionRow(
                        title = { FloeText(peer.name) },
                        caption = stringResource(R.string.device_history_shared_count, peer.sharedConversations.size),
                        onClick = { selectedPeerId = peer.id }, enabled = settingsAvailable,
                    )
                }
                FloeActionRow(stringResource(R.string.device_history_add_peer), { addingPeer = true },
                    enabled = connected)
            }
        }
    }
    if (editingRelay) {
        RelaySheet(preferences.customRelay.orEmpty(), onDismiss = { editingRelay = false }) { relay ->
            host.setCustomRelay(relay)
            editingRelay = false
        }
    }
    if (addingPeer) {
        PairingSheet(onDismiss = { addingPeer = false }) { ticket, name ->
            host.pair(ticket, name)
            addingPeer = false
        }
    }
    preferences.peers.firstOrNull { it.id == selectedPeerId }?.let { peer ->
        PeerSheet(host, state, peer) { selectedPeerId = null }
    }
}

@Composable
private fun SectionScope.SyncToggleRow(
    label: String, checked: Boolean, enabled: Boolean, onChange: (Boolean) -> Unit,
) {
    FloeSectionRow(
        modifier = Modifier.toggleable(checked, enabled = enabled, role = Role.Switch, onValueChange = onChange),
        title = { FloeText(label) },
        trailing = { FloeInlineSwitch(checked, onChange, label,
            modifier = Modifier.clearAndSetSemantics { }, enabled = enabled) },
    )
}

@Composable
private fun PairingSheet(onDismiss: () -> Unit, confirm: (DeviceHistoryPairingTicket, String) -> Unit) {
    var name by remember { mutableStateOf("") }
    var code by remember { mutableStateOf("") }
    var proposed by remember { mutableStateOf<DeviceHistoryPairingTicket?>(null) }
    var pairingError by remember { mutableStateOf<Int?>(null) }
    DeviceSyncSheet(stringResource(R.string.device_history_add_peer), onDismiss) {
        FloeSettingsSectionCard(null) {
            FloeFormTextField(stringResource(R.string.device_history_peer_name), name, { name = it.take(100) })
            FloeFormTextField(stringResource(R.string.device_history_paste_pairing), code, {
                code = it.take(8193)
                proposed = null
                pairingError = null
            }, singleLine = false, minLines = 3, maxLines = 5, isError = pairingError != null, monospaced = true)
            if (proposed == null) {
                FloeActionRow(stringResource(R.string.device_history_verify_peer), {
                    try {
                        proposed = DeviceHistoryPairingTicket.parse(code)
                        pairingError = null
                    } catch (failure: DeviceHistorySyncException) {
                        pairingError = if (failure.error == DeviceHistorySyncError.UNSUPPORTED_VERSION) {
                            R.string.device_history_incompatible
                        } else {
                            R.string.device_history_bad_pairing
                        }
                    }
                }, enabled = code.isNotBlank() && name.isNotBlank())
            }
        }
        pairingError?.let { SyncCaption(stringResource(it)) }
        proposed?.let { ticket ->
            FloeSettingsSectionCard(
                stringResource(R.string.device_history_verify_fingerprint),
                caption = { SyncCaption(stringResource(R.string.device_history_fingerprint_hint)) },
            ) {
                FloeSectionRow(title = { Fingerprint(ticket.address.endpointId) })
                FloeActionRow(stringResource(R.string.device_history_confirm_pair),
                    { confirm(ticket, name) }, enabled = name.isNotBlank())
            }
        }
    }
}

@Composable
private fun RelaySheet(address: String, onDismiss: () -> Unit, save: (String) -> Unit) {
    var value by remember(address) { mutableStateOf(address) }
    DeviceSyncSheet(stringResource(R.string.device_history_custom_relay), onDismiss) {
        FloeSettingsSectionCard(null, caption = { SyncCaption(stringResource(R.string.device_history_relay_hint)) }) {
            FloeFormTextField("https://", value, { value = it.take(513) },
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
            FloeActionRow(stringResource(R.string.device_history_save_relay), { save(value) })
        }
    }
}

@Composable
private fun PeerSheet(host: DeviceHistorySyncHost, state: DeviceHistorySyncState,
                      peer: DeviceHistoryPeer, onDismiss: () -> Unit) {
    val copy = deviceSyncCopy()
    val projected = state.viewedPeer == peer.id
    val canManage = state.storeReady && !state.busy && state.status != DeviceHistoryStatus.SETTINGS_FAILED
    val canReceive = canManage && state.fingerprint != null
    var confirmingRemove by remember(peer.id) { mutableStateOf(false) }
    var refreshingAddress by remember(peer.id) { mutableStateOf(false) }
    var projectTasks by remember(peer.id) { mutableStateOf(false) }
    val centers by host.members.collectAsState()
    var showingRemoteTasks by remember(peer.id) { mutableStateOf(false) }
    LaunchedEffect(peer.id) { host.showLocalOffers(peer.id) }
    DeviceSyncSheet(peer.name, onDismiss, showBeta = true) {
        SyncStatus(state)
        FloeSettingsSectionCard(null, caption = { SyncCaption(stringResource(R.string.device_v2_access)) }) {
            FloeActionRow(stringResource(R.string.device_v2_projects), { projectTasks = true }, enabled = canReceive)
        }
        if (state.receiving) {
            FloeSettingsSectionCard(null) {
                FloeActionRow(stringResource(R.string.device_history_workspace_stop), host::cancelWorkspaceTransfer)
            }
        }
        FloeSettingsSectionCard(
            stringResource(R.string.device_history_receive_section),
            caption = { SyncCaption(stringResource(R.string.device_history_receive_hint)) },
        ) {
            FloeActionRow(stringResource(R.string.device_history_list_remote), { host.fetch(peer.id) }, enabled = canReceive)
            if (state.status == DeviceHistoryStatus.TRANSFER_FAILED ||
                state.status == DeviceHistoryStatus.RELAY_REQUIRED
            ) {
                SyncCaption(copy.transferRecoveryHint)
            }
            if (projected) {
                val offers = state.remoteOffers
                if (offers?.isEmpty() == true) {
                    FloeSectionRow(title = { SyncCaption(stringResource(R.string.device_history_no_remote)) })
                }
                offers.orEmpty().forEach { offer ->
                    FloeSectionRow(title = { FloeText(offer.title) },
                        trailing = { SyncCaption(stringResource(R.string.device_history_receive)) },
                        onClick = { host.receive(peer.id, offer.id) }, enabled = canReceive)
                    if (offer.workspaceFiles) {
                        FloeActionRow(stringResource(R.string.device_history_workspace_receive),
                            { host.receive(peer.id, offer.id, includeWorkspace = true) }, enabled = canReceive)
                    }
                }
            }
        }
        FloeSettingsSectionCard(
            stringResource(R.string.device_history_share_section),
            caption = { SyncCaption(stringResource(R.string.device_history_workspace_share_hint)) },
        ) {
            if (projected) {
                state.localOffers.forEach { task ->
                    val shared = task.id in peer.sharedConversations
                    SyncToggleRow(task.title, shared, canManage) {
                        host.share(peer.id, task.id, it)
                    }
                    if (shared) {
                        SyncToggleRow(
                            stringResource(R.string.device_history_workspace_share),
                            task.id in peer.workspaceShares,
                            canManage,
                        ) { enabled ->
                            host.shareWorkspace(peer.id, task.id, enabled)
                        }
                        if (task.id in peer.workspaceShares) {
                            // Explicit per-conversation opt-in; both devices
                            // must grant it before either converges renames
                            // and deletions against the confirmed baseline.
                            SyncToggleRow(
                                stringResource(R.string.device_history_workspace_propagate),
                                peer.convergesWorkspace(task.id),
                                canManage,
                            ) { enabled ->
                                host.shareWorkspace(peer.id, task.id, enabled = true, propagateChanges = enabled)
                            }
                        }
                    }
                }
            }
            if (state.localOffers.isEmpty()) {
                FloeActionRow(stringResource(R.string.device_history_load_local),
                    { host.showLocalOffers(peer.id) }, enabled = canManage)
            }
        }
        FloeSettingsSectionCard(stringResource(R.string.device_v2_network),
            caption = { SyncCaption(stringResource(R.string.device_v2_centernote)) }) {
            SyncToggleRow(stringResource(R.string.device_v2_primary), state.preferences.primary == peer.id,
                canReceive) { host.setCenter(peer.id, true, it) }
            SyncToggleRow(stringResource(R.string.device_v2_backup), state.preferences.backup == peer.id,
                canReceive) { host.setCenter(peer.id, false, it) }
            if (state.preferences.primary == peer.id || state.preferences.backup == peer.id) {
                FloeSectionRow(title = { SyncCaption(stringResource(if (peer.id in centers)
                    R.string.device_v2_online else R.string.device_v2_waiting)) })
            }
        }
        // Android is a remote-control client only (no Mac host toggle here):
        // history and workspace shares above stay completely independent.
        FloeSettingsSectionCard(
            stringResource(R.string.device_remote_tasks_title),
            caption = { SyncCaption(stringResource(R.string.device_remote_tasks_entry_hint)) },
        ) {
            FloeSectionRow(
                modifier = Modifier.testTag("deviceHistorySync.remoteTasks.${peer.id}"),
                title = { FloeText(stringResource(R.string.device_remote_tasks_title)) },
                trailing = { IconGlyph(FloeIcons.ChevronForward, Floe.colors.tertiaryLabel, 14.dp) },
                onClick = { showingRemoteTasks = true },
                enabled = canReceive,
            )
        }
        FloeSettingsSectionCard(
            copy.refreshPeerAddressTitle,
            caption = { SyncCaption(copy.refreshPeerAddressHint) },
        ) {
            FloeSectionRow(
                title = {
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        SyncCaption(copy.peerFingerprint)
                        Fingerprint(peer.id)
                    }
                },
            )
            FloeActionRow(copy.refreshPeerAddress, { refreshingAddress = true }, enabled = canManage)
        }
        FloeSettingsSectionCard(null) {
            FloeSectionRow(
                title = { FloeText(stringResource(R.string.device_history_remove), color = Floe.colors.destructive) },
                onClick = { confirmingRemove = true }, enabled = canManage,
            )
        }
    }
    if (refreshingAddress) {
        PeerAddressRefreshSheet(
            peer = peer,
            busy = state.busy,
            onDismiss = { refreshingAddress = false },
            onSubmit = { ticket, connectAfter ->
                refreshingAddress = false
                host.refreshPeerAddress(peer.id, ticket, connectAfter)
            },
        )
    }
    if (projectTasks) DeviceProjectsSheet(host, peer) { projectTasks = false }
    if (showingRemoteTasks) {
        RemoteTaskListSheet(host, peer) { showingRemoteTasks = false }
    }
    if (confirmingRemove) {
        FloeConfirmDialog(
            title = stringResource(R.string.device_history_remove),
            message = stringResource(R.string.device_history_remove_hint, peer.name),
            confirmLabel = stringResource(R.string.device_history_remove),
            dismissLabel = stringResource(R.string.cancel),
            onConfirm = {
                confirmingRemove = false
                host.remove(peer.id)
                onDismiss()
            },
            onDismiss = { confirmingRemove = false },
        )
    }
}

@Composable
private fun PeerAddressRefreshSheet(
    peer: DeviceHistoryPeer,
    busy: Boolean,
    onDismiss: () -> Unit,
    onSubmit: (DeviceHistoryPairingTicket, Boolean) -> Unit,
) {
    val copy = deviceSyncCopy()
    val badPairing = stringResource(R.string.device_history_bad_pairing)
    val incompatible = stringResource(R.string.device_history_incompatible)
    var code by remember(peer.id) { mutableStateOf("") }
    var error by remember(peer.id) { mutableStateOf<String?>(null) }

    fun submit(connectAfter: Boolean) {
        val ticket = try {
            DeviceHistoryPairingTicket.parse(code)
        } catch (failure: DeviceHistorySyncException) {
            error = if (failure.error == DeviceHistorySyncError.UNSUPPORTED_VERSION) incompatible else badPairing
            return
        }
        if (ticket.address.endpointId != peer.id) {
            error = copy.peerIdentityMismatch
            return
        }
        if (ticket.address.directAddresses.isEmpty() && ticket.address.relayUrl == null) {
            error = copy.peerAddressMissing
            return
        }
        error = null
        onSubmit(ticket, connectAfter)
    }

    DeviceSyncSheet(copy.refreshPeerAddressTitle, onDismiss) {
        FloeSettingsSectionCard(null, caption = { SyncCaption(copy.refreshPeerAddressHint) }) {
            FloeSectionRow(
                title = {
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        SyncCaption(copy.peerFingerprint)
                        Fingerprint(peer.id)
                    }
                },
            )
            FloeFormTextField(
                copy.pasteLatestPairing, code, {
                    code = it.take(8193)
                    error = null
                },
                singleLine = false, minLines = 3, maxLines = 5,
                isError = error != null, monospaced = true,
            )
            FloeActionRow(copy.updateAndConnect, { submit(true) }, enabled = code.isNotBlank() && !busy)
            FloeActionRow(copy.updateAddressOnly, { submit(false) }, enabled = code.isNotBlank() && !busy)
        }
        error?.let { SyncCaption(it) }
    }
}

@Composable
private fun deviceSyncCopy(): DeviceHistorySyncCopy {
    val locales = LocalConfiguration.current.locales
    val languageTag = if (locales.isEmpty) Locale.getDefault().toLanguageTag() else locales[0].toLanguageTag()
    return remember(languageTag) { DeviceHistorySyncCopy.forLanguage(languageTag) }
}

@Composable
internal fun DeviceLinkBetaBadge() {
    FloeBadgePill(stringResource(R.string.device_link_beta))
}

@Composable
internal fun DeviceSyncSheet(
    title: String,
    onDismiss: () -> Unit,
    showBeta: Boolean = false,
    content: @Composable () -> Unit,
) {
    FloePageSheet(visible = true, onDismiss = onDismiss,
        widthFraction = if (LocalConfiguration.current.screenWidthDp < 600) 1f else .76f,
        heightFraction = .88f) {
        Column(Modifier.fillMaxSize()) {
            Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 16.dp),
                verticalAlignment = Alignment.CenterVertically) {
                FloeText(title, style = Floe.typography.title, modifier = Modifier.weight(1f),
                    maxLines = if (showBeta) 2 else Int.MAX_VALUE,
                    overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis)
                if (showBeta) DeviceLinkBetaBadge()
                FloeToolbarIconButton(FloeIcons.ChevronDown, stringResource(R.string.done), onClick = onDismiss)
            }
            FloeDivider()
            Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                content()
            }
        }
    }
}

@Composable
private fun Fingerprint(value: String) {
    SelectionContainer {
        FloeText(value, style = Floe.typography.evidence, color = Floe.colors.secondaryLabel)
    }
}

@Composable
private fun workspaceReceiptText(receipt: DeviceWorkspaceReceipt): String = when {
    receipt.moved > 0 || receipt.deleted > 0 || receipt.preserved > 0 ->
        stringResource(
            R.string.device_history_workspace_received_converged,
            receipt.files, receipt.moved, receipt.deleted, receipt.preserved,
        )
    receipt.conflicts > 0 ->
        stringResource(R.string.device_history_workspace_received_conflicts, receipt.files, receipt.conflicts)
    else -> stringResource(R.string.device_history_workspace_received, receipt.files, receipt.directories)
}

@Composable
private fun attachmentResultText(state: DeviceHistorySyncState): String? {
    val pending = state.failedAttachments + state.deferredAttachments
    return when {
        state.attachmentQueryFailed -> stringResource(R.string.device_history_attachments_query_failed)
        state.attachmentsRevoked ->
            stringResource(R.string.device_history_attachments_revoked, state.restoredAttachments, pending)
        state.attachmentsInterrupted && pending > 0 ->
            stringResource(R.string.device_history_attachments_interrupted, state.restoredAttachments, pending)
        state.failedAttachments > 0 || state.deferredAttachments > 0 ->
            stringResource(
                R.string.device_history_attachments_partial,
                state.restoredAttachments, state.failedAttachments, state.deferredAttachments,
            )
        state.restoredAttachments > 0 ->
            stringResource(R.string.device_history_attachments_restored_only, state.restoredAttachments)
        else -> null
    }
}

@Composable
private fun SyncStatus(state: DeviceHistorySyncState) {
    if (state.busy) {
        FloeActivityIndicator()
        if (state.receiving) {
            when (state.receiveStage) {
                DeviceHistoryReceiveStage.HISTORY -> if (state.importedPages > 0) {
                    SyncCaption(stringResource(R.string.device_history_received_pages, state.importedPages))
                } else {
                    SyncCaption(stringResource(R.string.device_history_receive_stage_history))
                }
                DeviceHistoryReceiveStage.ATTACHMENTS -> if (state.restoredAttachments > 0) {
                    SyncCaption(
                        stringResource(R.string.device_history_attachments_restored_only, state.restoredAttachments),
                    )
                } else {
                    SyncCaption(stringResource(R.string.device_history_receive_stage_attachments))
                }
                DeviceHistoryReceiveStage.WORKSPACE ->
                    SyncCaption(stringResource(R.string.device_history_workspace_transferring))
                DeviceHistoryReceiveStage.NONE -> Unit
            }
        } else if (state.importedPages > 0) {
            SyncCaption(stringResource(R.string.device_history_received_pages, state.importedPages))
        }
        return
    }
    if (state.status == DeviceHistoryStatus.READY) return
    if (state.status == DeviceHistoryStatus.IDLE && (!state.preferences.enabled || state.storeReady)) return

    val copy = deviceSyncCopy()
    val workspaceText = state.workspaceReceipt?.let { workspaceReceiptText(it) }
    val attachmentText = if (state.attachmentPhaseRan) attachmentResultText(state) else null
    val text = when (state.status) {
        DeviceHistoryStatus.IDLE -> stringResource(R.string.device_history_wait_store)
        DeviceHistoryStatus.READY -> return
        DeviceHistoryStatus.START_FAILED -> stringResource(R.string.device_history_start_failed)
        DeviceHistoryStatus.SETTINGS_FAILED -> stringResource(R.string.device_history_settings_failed)
        DeviceHistoryStatus.TRANSFER_FAILED -> stringResource(R.string.device_history_transfer_failed)
        DeviceHistoryStatus.CONFLICT -> stringResource(R.string.device_history_conflict)
        DeviceHistoryStatus.BUSY_TASK -> stringResource(R.string.device_history_task_busy)
        DeviceHistoryStatus.INCOMPATIBLE -> stringResource(R.string.device_history_incompatible)
        DeviceHistoryStatus.INVALID_RELAY -> stringResource(R.string.device_history_bad_relay)
        DeviceHistoryStatus.RELAY_PENDING -> stringResource(R.string.device_history_relay_pending)
        DeviceHistoryStatus.RELAY_REQUIRED -> copy.relayRequired
        DeviceHistoryStatus.IMPORT_UNCONFIRMED -> stringResource(R.string.device_history_import_unconfirmed)
        DeviceHistoryStatus.CURSOR_EXPIRED -> stringResource(R.string.device_history_cursor_expired)
        DeviceHistoryStatus.NO_LONGER_SHARED -> stringResource(R.string.device_history_no_longer_shared)
        DeviceHistoryStatus.RECEIVED -> stringResource(R.string.device_history_received, state.importedMessages)
        DeviceHistoryStatus.RECEIVE_PAUSED -> stringResource(R.string.device_history_receive_paused)
        DeviceHistoryStatus.ATTACHMENTS_PENDING ->
            stringResource(R.string.device_history_attachments_pending_summary)
        DeviceHistoryStatus.WORKSPACE_UNAVAILABLE -> stringResource(R.string.device_history_workspace_unavailable)
        DeviceHistoryStatus.WORKSPACE_TOO_LARGE -> stringResource(R.string.device_history_workspace_too_large)
        DeviceHistoryStatus.WORKSPACE_PAUSED -> stringResource(R.string.device_history_workspace_paused)
        DeviceHistoryStatus.WORKSPACE_RECEIVED -> workspaceText ?: return
        DeviceHistoryStatus.PEER_ADDRESS_UPDATED -> copy.peerAddressUpdated
        DeviceHistoryStatus.PEER_ADDRESS_UNCHANGED -> copy.peerAddressUnchanged
        DeviceHistoryStatus.PEER_IDENTITY_MISMATCH -> copy.peerIdentityMismatch
        DeviceHistoryStatus.PEER_ADDRESS_MISSING -> copy.peerAddressMissing
    }
    // Committed stage details stay visible beside partial, failed, revoked or
    // cancelled outcomes so saved work is never hidden or double-claimed.
    if (state.historyReceived && state.status != DeviceHistoryStatus.RECEIVED) {
        when {
            state.importedPages > 0 && state.importedMessages > 0 -> SyncCaption(
                stringResource(
                    R.string.device_history_receive_committed_pages,
                    state.importedPages, state.importedMessages,
                ),
            )
            state.importedPages > 0 -> SyncCaption(
                stringResource(R.string.device_history_received_pages, state.importedPages),
            )
            state.importedMessages > 0 -> SyncCaption(
                stringResource(R.string.device_history_receive_committed, state.importedMessages),
            )
        }
    }
    if (workspaceText != null && state.status != DeviceHistoryStatus.WORKSPACE_RECEIVED) {
        SyncCaption(workspaceText)
    }
    if (attachmentText != null) {
        SyncCaption(attachmentText)
    }
    if (state.workspaceHistoryReceived && workspaceText == null) {
        SyncCaption(stringResource(R.string.device_history_workspace_partial))
    }
    SyncCaption(text)
}

@Composable
internal fun SyncCaption(text: String) {
    FloeText(text, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
}
