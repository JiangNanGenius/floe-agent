// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.text.format.Formatter
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.floe.android.design.Floe
import com.floe.android.design.FloeActionSheet
import com.floe.android.design.FloeActivityIndicator
import com.floe.android.design.FloeCapsuleButton
import com.floe.android.design.FloeDivider
import com.floe.android.design.FloePlainFormField
import com.floe.android.design.FloeText
import com.floe.android.host.G04WorkspaceBridgeClient
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.util.Date

/**
 * P03 — Recoverable workspace Trash sheet.
 *
 * Real entry: `WorkspaceFilesPane` More menu -> Trash. Talks ONLY to the
 * bound task's [G04WorkspaceBridgeClient] (which revalidates the exact
 * workspaceID + nativeEpoch on every call). Retention defaults to 7 days and
 * never applies to unresolved conflict copies or unsaved drafts.
 */
@Composable
internal fun WorkspaceTrashSheet(
    client: G04WorkspaceBridgeClient,
    visible: Boolean,
    onDismiss: () -> Unit,
    onOpenFile: (String) -> Unit,
    onTreeChanged: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var snapshot by remember(client) { mutableStateOf<G04WorkspaceBridgeClient.TrashSnapshot?>(null) }
    var busy by remember(client) { mutableStateOf(false) }
    var failure by remember(client) { mutableStateOf<String?>(null) }
    var notice by remember(client) { mutableStateOf<String?>(null) }
    var confirmPurge by remember(client) { mutableStateOf(false) }
    var restoring by remember(client) { mutableStateOf<G04WorkspaceBridgeClient.TrashItem?>(null) }
    var restoreName by remember(client) { mutableStateOf("") }

    val failedText = stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_failed)
    val restoredTemplate = stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_restored)

    suspend fun refresh() {
        snapshot = client.trashList()
    }

    LaunchedEffect(client, visible) {
        if (!visible) return@LaunchedEffect
        busy = true; failure = null; notice = null; confirmPurge = false; restoring = null
        try {
            refresh()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            failure = failedText
        } finally {
            busy = false
        }
    }

    FloeActionSheet(visible = visible, onDismiss = { if (!busy) onDismiss() }, maxCardWidth = 640.dp) {
        Column(
            Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            FloeText(stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_title),
                style = Floe.typography.toolbarTitle)
            FloeText(stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_caption),
                style = Floe.typography.body, color = Floe.colors.secondaryLabel)
            val current = snapshot
            if (current != null) {
                FloeText(
                    stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_space,
                        Formatter.formatShortFileSize(context, current.totalBytes)) +
                        " · " + stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_count,
                            current.items.size),
                    style = Floe.typography.metadata,
                )
                FloeText(stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_retention),
                    style = Floe.typography.bodyEmphasized)
                Row(
                    Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    listOf(1, 3, 7, 14, 30).forEach { days ->
                        FloeCapsuleButton(
                            label = stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_days, days),
                            prominent = current.retentionDays == days,
                            enabled = !busy,
                            modifier = Modifier.weight(1f),
                            onClick = {
                                if (current.retentionDays == days) return@FloeCapsuleButton
                                busy = true; failure = null; notice = null
                                scope.launch {
                                    try {
                                        snapshot = client.trashSetRetention(days)
                                    } catch (cancelled: CancellationException) {
                                        throw cancelled
                                    } catch (_: Exception) {
                                        failure = failedText
                                    } finally {
                                        busy = false
                                    }
                                }
                            },
                        )
                    }
                }
            }
            if (busy) FloeActivityIndicator()
            failure?.let { FloeText(it, color = Floe.colors.secondaryLabel) }
            notice?.let { FloeText(it, color = Floe.colors.accent) }
            FloeDivider()
            if (current != null && current.items.isEmpty()) {
                FloeText(stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_empty),
                    color = Floe.colors.secondaryLabel)
            }
            current?.items?.forEach { item ->
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    FloeText(item.relativePath, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    FloeText(
                        Formatter.formatShortFileSize(context, item.size) + " · " +
                            stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_expires,
                                DateFormat.getDateInstance(DateFormat.MEDIUM).format(Date(item.expiresAtMs))),
                        style = Floe.typography.metadata, color = Floe.colors.secondaryLabel,
                    )
                    FloeCapsuleButton(
                        label = stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_restore),
                        enabled = !busy,
                        onClick = {
                            busy = true; failure = null; notice = null
                            scope.launch {
                                try {
                                    val reply = client.trashRestore(item.trashID)
                                    val restoredPath = (reply["restoredPath"] as? kotlinx.serialization.json.JsonPrimitive)
                                        ?.content
                                    restoring = null
                                    refresh()
                                    onTreeChanged()
                                    if (restoredPath != null) {
                                        notice = String.format(restoredTemplate, restoredPath)
                                    }
                                } catch (cancelled: CancellationException) {
                                    throw cancelled
                                } catch (error: Exception) {
                                    val code = (error as? G04WorkspaceBridgeClient.Failure)?.code
                                    if (code == "restoreConflict") {
                                        restoring = item
                                        restoreName = item.relativePath
                                    } else {
                                        failure = failedText
                                    }
                                } finally {
                                    busy = false
                                }
                            }
                        },
                    )
                }
                FloeDivider()
            }
            if (current != null && current.items.isNotEmpty()) {
                FloeCapsuleButton(
                    label = stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_purge),
                    enabled = !busy,
                    onClick = { confirmPurge = true },
                )
            }
        }
    }

    // Restore-as sheet when the original path is occupied (never overwrites).
    FloeActionSheet(visible = visible && restoring != null, onDismiss = { if (!busy) restoring = null }) {
        val item = restoring ?: return@FloeActionSheet
        Column(Modifier.fillMaxWidth().padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            FloeText(stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_restore_as),
                style = Floe.typography.toolbarTitle)
            FloeText(stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_restore_as_hint),
                color = Floe.colors.secondaryLabel)
            FloePlainFormField(
                label = stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_restore_as),
                value = restoreName, onValueChange = { restoreName = it }, enabled = !busy, monospaced = true)
            FloeCapsuleButton(
                label = stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_restore),
                prominent = true, enabled = !busy && restoreName.isNotBlank(),
                onClick = {
                    busy = true; failure = null
                    scope.launch {
                        try {
                            val reply = client.trashRestore(item.trashID, restoreName.trim())
                            val restoredPath = (reply["restoredPath"] as? kotlinx.serialization.json.JsonPrimitive)?.content
                            restoring = null
                            refresh(); onTreeChanged()
                            if (restoredPath != null) notice = String.format(restoredTemplate, restoredPath)
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (_: Exception) {
                            failure = failedText
                        } finally {
                            busy = false
                        }
                    }
                },
            )
            FloeCapsuleButton(label = stringResource(R.string.cancel), enabled = !busy, onClick = { restoring = null })
        }
    }

    // Explicit confirmation before permanently emptying the Trash.
    FloeActionSheet(visible = visible && confirmPurge, onDismiss = { if (!busy) confirmPurge = false }) {
        Column(Modifier.fillMaxWidth().padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            FloeText(stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_purge),
                style = Floe.typography.toolbarTitle)
            FloeText(stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_purge_confirm),
                color = Floe.colors.secondaryLabel)
            FloeCapsuleButton(
                label = stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_purge),
                prominent = true, enabled = !busy,
                onClick = {
                    busy = true; failure = null
                    scope.launch {
                        try {
                            client.trashPurge(confirmed = true)
                            confirmPurge = false
                            refresh(); onTreeChanged()
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (_: Exception) {
                            failure = failedText
                        } finally {
                            busy = false
                        }
                    }
                },
            )
            FloeCapsuleButton(label = stringResource(R.string.cancel), enabled = !busy, onClick = { confirmPurge = false })
        }
    }
}
