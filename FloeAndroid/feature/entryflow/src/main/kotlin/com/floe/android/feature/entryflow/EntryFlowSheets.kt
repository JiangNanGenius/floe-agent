// SPDX-License-Identifier: MPL-2.0
@file:OptIn(io.github.robinpcrd.cupertino.ExperimentalCupertinoApi::class)

package com.floe.android.feature.entryflow

import android.text.format.Formatter
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.floe.android.design.Floe
import com.floe.android.design.FloeActionSheet
import com.floe.android.design.FloeCapsuleAction
import com.floe.android.design.FloeCapsuleButton
import com.floe.android.design.FloeDivider
import com.floe.android.design.FloeIcons
import com.floe.android.design.FloeLayout
import com.floe.android.design.FloePageSheet
import com.floe.android.design.FloePrimaryAction
import com.floe.android.design.FloeText
import com.floe.android.design.IconGlyph
import io.github.robinpcrd.cupertino.CupertinoActivityIndicator

/**
 * Share/open arrival chooser. Presentation only: the App host has already
 * checked types, bounded sizes and grants; this surface only asks the person
 * where the bytes should land. Nothing is sent or run by arriving here.
 */
@Composable
public fun EntryShareSheet(
    visible: Boolean,
    state: EntryShareUi,
    onDismiss: () -> Unit,
    onChooseTask: () -> Unit,
    onChooseNotes: () -> Unit,
    onChooseReview: () -> Unit,
    onOpenReview: () -> Unit,
    onDiscard: () -> Unit,
    onOpenNotes: () -> Unit,
) {
    val colors = Floe.colors
    val context = LocalContext.current
    FloeActionSheet(visible = visible, onDismiss = onDismiss, maxCardWidth = 560.dp) {
        Column(
            Modifier
                .fillMaxWidth()
                .heightIn(max = 640.dp)
                .padding(horizontal = 20.dp, vertical = 16.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                FloeText(
                    stringResource(R.string.entry_share_title),
                    style = Floe.typography.title,
                    modifier = Modifier.weight(1f),
                )
                if (state.phase != EntrySharePhase.COMPLETE) {
                    FloeCapsuleAction(
                        label = stringResource(R.string.entry_share_cancel),
                        onClick = onDiscard,
                        enabled = state.phase != EntrySharePhase.WORKING,
                    )
                }
            }
            Spacer(Modifier.height(6.dp))
            FloeText(
                stringResource(
                    R.string.entry_share_body,
                    if (state.items.isEmpty()) state.totalCount else state.itemCount,
                ),
                style = Floe.typography.metadata,
                color = colors.secondaryLabel,
            )
            Spacer(Modifier.height(10.dp))
            FloeDivider()
            Column(
                Modifier
                    .fillMaxWidth()
                    .heightIn(max = 280.dp)
                    .verticalScroll(rememberScrollState()),
            ) {
                state.items.forEach { item ->
                    Row(
                        Modifier.fillMaxWidth().padding(vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        FloeText(
                            if (item.isText) {
                                stringResource(R.string.entry_share_item_text)
                            } else {
                                item.displayName
                            },
                            style = Floe.typography.body,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f),
                        )
                        if (!item.isText) {
                            Spacer(Modifier.width(8.dp))
                            FloeText(
                                Formatter.formatShortFileSize(context, item.byteCount),
                                style = Floe.typography.metadata,
                                color = colors.secondaryLabel,
                            )
                        }
                    }
                }
                state.textPreview?.let { preview ->
                    FloeText(
                        preview,
                        style = Floe.typography.metadata,
                        color = colors.secondaryLabel,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.padding(top = 4.dp, bottom = 8.dp),
                    )
                }
            }
            FloeDivider()
            Spacer(Modifier.height(12.dp))
            when (state.phase) {
                EntrySharePhase.PREPARING -> Row(
                    Modifier.fillMaxWidth().padding(vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    CupertinoActivityIndicator(color = colors.secondaryLabel)
                    FloeText(
                        if (state.checkedCount > 0) {
                            stringResource(
                                R.string.entry_share_checking,
                                state.checkedCount,
                                state.totalCount,
                            )
                        } else {
                            stringResource(R.string.entry_share_preparing)
                        },
                        style = Floe.typography.metadata,
                        color = colors.secondaryLabel,
                    )
                }

                EntrySharePhase.WORKING -> Row(
                    Modifier.fillMaxWidth().padding(vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    CupertinoActivityIndicator(color = colors.secondaryLabel)
                    FloeText(
                        stringResource(
                            if (state.destination == EntryShareDestination.REVIEW) {
                                R.string.entry_share_opening_review
                            } else {
                                R.string.entry_share_saving_notes
                            },
                        ),
                        style = Floe.typography.metadata,
                        color = colors.secondaryLabel,
                    )
                }

                EntrySharePhase.COMPLETE -> {
                    FloeText(
                        when {
                            state.savedNotes > 0 ->
                                stringResource(R.string.entry_share_saved_notes, state.savedNotes)
                            state.destination == EntryShareDestination.REVIEW ->
                                stringResource(R.string.entry_share_review_ready)
                            else -> stringResource(R.string.entry_share_added_task)
                        },
                        style = Floe.typography.body,
                    )
                    Spacer(Modifier.height(10.dp))
                    if (state.canOpenNotes) {
                        FloePrimaryAction(
                            label = stringResource(R.string.entry_share_open_notes),
                            onClick = onOpenNotes,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Spacer(Modifier.height(8.dp))
                    }
                    if (state.openReviewAvailable) {
                        FloePrimaryAction(
                            label = stringResource(R.string.entry_share_open_review),
                            onClick = onOpenReview,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Spacer(Modifier.height(8.dp))
                    }
                    FloeCapsuleButton(
                        label = stringResource(R.string.entry_action_done),
                        onClick = onDismiss,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }

                EntrySharePhase.FAILED -> {
                    FloeText(
                        stringResource(shareErrorText(state.error)),
                        style = Floe.typography.body,
                        color = colors.destructive,
                    )
                    Spacer(Modifier.height(10.dp))
                    destinationActions(
                        state = state,
                        onChooseTask = onChooseTask,
                        onChooseNotes = onChooseNotes,
                        onChooseReview = onChooseReview,
                    )
                    Spacer(Modifier.height(8.dp))
                    FloeCapsuleAction(
                        label = stringResource(R.string.entry_share_cancel),
                        onClick = onDiscard,
                    )
                }

                EntrySharePhase.READY -> {
                    destinationActions(
                        state = state,
                        onChooseTask = onChooseTask,
                        onChooseNotes = onChooseNotes,
                        onChooseReview = onChooseReview,
                    )
                    Spacer(Modifier.height(10.dp))
                    FloeText(
                        stringResource(R.string.entry_share_nothing_sent),
                        style = Floe.typography.metadata,
                        color = colors.secondaryLabel,
                    )
                }
            }
        }
    }
}

/**
 * The destination list follows the ACTUAL admitted items. A Floe package has
 * one inspection/review owner and never appears under the generic Task/Notes
 * destinations; a missing owner or a missing directory import is shown as
 * missing wiring with the precise reason, not as an unsupported file type.
 */
@Composable
private fun destinationActions(
    state: EntryShareUi,
    onChooseTask: () -> Unit,
    onChooseNotes: () -> Unit,
    onChooseReview: () -> Unit,
) {
    val colors = Floe.colors
    if (state.reviewAvailability != EntryReviewAvailability.NOT_APPLICABLE) {
        when (state.reviewAvailability) {
            EntryReviewAvailability.AVAILABLE -> FloeCapsuleButton(
                label = stringResource(R.string.entry_share_review),
                onClick = onChooseReview,
                modifier = Modifier.fillMaxWidth(),
                prominent = true,
            )
            EntryReviewAvailability.MISSING_OWNER -> {
                FloeCapsuleButton(
                    label = stringResource(R.string.entry_share_review),
                    onClick = {},
                    enabled = false,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(Modifier.height(6.dp))
                FloeText(
                    stringResource(R.string.entry_share_review_unavailable),
                    style = Floe.typography.metadata,
                    color = colors.secondaryLabel,
                )
            }
            EntryReviewAvailability.DIRECTORY_UNAVAILABLE -> {
                FloeCapsuleButton(
                    label = stringResource(R.string.entry_share_review),
                    onClick = {},
                    enabled = false,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(Modifier.height(6.dp))
                FloeText(
                    stringResource(R.string.entry_share_folder_unavailable),
                    style = Floe.typography.metadata,
                    color = colors.secondaryLabel,
                )
            }
            EntryReviewAvailability.NOT_APPLICABLE -> Unit
        }
        return
    }
    if (state.canChooseTask) {
        FloeCapsuleButton(
            label = stringResource(R.string.entry_share_task),
            onClick = onChooseTask,
            modifier = Modifier.fillMaxWidth(),
            prominent = true,
        )
        Spacer(Modifier.height(8.dp))
    }
    if (state.canChooseNotes) {
        FloeCapsuleButton(
            label = stringResource(R.string.entry_share_notes),
            onClick = onChooseNotes,
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

@Composable
private fun shareErrorText(error: EntryShareError?): Int = when (error) {
    EntryShareError.EMPTY -> R.string.entry_share_empty
    EntryShareError.STALE -> R.string.entry_share_stale
    EntryShareError.BUSY -> R.string.entry_share_busy
    EntryShareError.TEMP_REFUSED -> R.string.entry_share_temp_refused
    EntryShareError.GRANT_REVOKED -> R.string.entry_share_grant_revoked
    EntryShareError.TOO_LARGE -> R.string.entry_share_item_too_large
    EntryShareError.ITEM_LIMIT -> R.string.entry_share_item_limit
    EntryShareError.UNSUPPORTED -> R.string.entry_share_unsupported
    EntryShareError.PACKAGE_MIXED -> R.string.entry_share_package_mixed
    EntryShareError.UNREADABLE -> R.string.entry_share_unreadable
    EntryShareError.NOTES_UNAVAILABLE -> R.string.entry_share_notes_unavailable
    EntryShareError.STAGING_UNAVAILABLE -> R.string.entry_share_staging_unavailable
    EntryShareError.REVIEW_UNAVAILABLE -> R.string.entry_share_review_unavailable
    EntryShareError.FOLDER_UNAVAILABLE -> R.string.entry_share_folder_unavailable
    EntryShareError.FAILED, null -> R.string.entry_share_failed
}

/**
 * Lightweight, skippable setup wizard. Every step shows the REAL observed host
 * status and links to the REAL existing settings owner for it (providers,
 * voice, folder access, system notifications, the local Linux environment and
 * — only where actually registered — phone/ADB/Root). The final page lists a
 * live summary with direct links to each item and a "Start first task" action
 * that only switches to New Task (no send, existing draft preserved).
 *
 * Header and bottom navigation stay fixed on compact phones while long status
 * text scrolls in between; tablets cap the reading width instead of stretching
 * lines edge-to-edge. Nothing is enabled silently and nothing gates App use.
 */
@Composable
public fun EntrySetupGuideSheet(
    state: EntrySetupUi,
    onNext: () -> Unit,
    onBack: () -> Unit,
    onSkip: () -> Unit,
    onFinish: () -> Unit,
    onAction: () -> Unit,
    onDismiss: () -> Unit,
    notificationAction: EntryNotificationAction = EntryNotificationAction.OPEN_SETTINGS,
    deviceSettingsReady: Boolean = false,
    onSecondaryAction: (() -> Unit)? = null,
    onOpenSummaryItem: (EntrySetupStep) -> Unit = {},
    onStartFirstTask: () -> Unit = {},
) {
    val colors = Floe.colors
    val step = state.step
    FloePageSheet(
        visible = state.visible,
        onDismiss = onDismiss,
        widthFraction = 1f,
        heightFraction = 1f,
    ) {
        BoxWithConstraints(Modifier.fillMaxSize()) {
            val configuration = LocalConfiguration.current
            val compact = FloeLayout.usesCompactNavigation(
                maxWidth.value,
                configuration.smallestScreenWidthDp.toFloat(),
            )
            val contentWidth = if (compact) maxWidth else minOf(maxWidth, 680.dp)
            val horizontalPadding = if (compact) 16.dp else 28.dp

            Column(
                Modifier.fillMaxSize(),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Column(
                    Modifier
                        .width(contentWidth)
                        .padding(horizontal = horizontalPadding, vertical = 12.dp),
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        FloeText(
                            stringResource(R.string.entryflow_setup_title),
                            style = Floe.typography.title,
                            modifier = Modifier.weight(1f),
                        )
                        if (!state.isLast) {
                            FloeCapsuleAction(
                                label = stringResource(R.string.entry_setup_skip),
                                onClick = onSkip,
                            )
                        }
                    }
                    Spacer(Modifier.height(4.dp))
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        FloeText(
                            stringResource(R.string.entry_setup_progress, state.index + 1, state.total),
                            style = Floe.typography.metadata,
                            color = colors.secondaryLabel,
                            modifier = Modifier.weight(1f),
                        )
                        stepReadiness(state)?.let { ReadinessBadge(it) }
                    }
                    Spacer(Modifier.height(8.dp))
                    SetupProgressBar(
                        fraction = (state.index + 1).toFloat() / state.total.coerceAtLeast(1),
                    )
                }
                FloeDivider(Modifier.width(contentWidth))

                Column(
                    Modifier
                        .width(contentWidth)
                        .weight(1f)
                        .verticalScroll(rememberScrollState())
                        .padding(horizontal = horizontalPadding, vertical = 16.dp),
                ) {
                    FloeText(stringResource(setupTitle(step)), style = Floe.typography.section)
                    Spacer(Modifier.height(6.dp))
                    FloeText(
                        stringResource(setupBody(step)),
                        style = Floe.typography.body,
                        color = colors.secondaryLabel,
                    )
                    Spacer(Modifier.height(14.dp))
                    SetupStepStatusPanel(
                        state = state,
                        onOpenSummaryItem = onOpenSummaryItem,
                    )
                    setupActionLabel(step, notificationAction)?.let { label ->
                        val enabled = step != EntrySetupStep.DEVICE || deviceSettingsReady
                        Spacer(Modifier.height(16.dp))
                        FloePrimaryAction(
                            label = stringResource(if (enabled) label else R.string.entryflow_unavailable),
                            onClick = onAction,
                            enabled = enabled,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        val secondary = setupSecondaryActionLabel(step)
                        if (secondary != null && onSecondaryAction != null) {
                            Spacer(Modifier.height(8.dp))
                            FloeCapsuleButton(
                                label = stringResource(secondary),
                                onClick = onSecondaryAction,
                                modifier = Modifier.fillMaxWidth(),
                                maxLines = 2,
                            )
                        }
                    }
                }

                FloeDivider(Modifier.width(contentWidth))
                Column(
                    Modifier
                        .width(contentWidth)
                        .padding(horizontal = horizontalPadding, vertical = 10.dp),
                ) {
                    if (state.isLast) {
                        FloePrimaryAction(
                            label = stringResource(R.string.entry_setup_start_first_task),
                            onClick = onStartFirstTask,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Spacer(Modifier.height(4.dp))
                        FloeText(
                            stringResource(R.string.entry_setup_start_first_task_hint),
                            style = Floe.typography.metadata,
                            color = colors.secondaryLabel,
                        )
                        Spacer(Modifier.height(8.dp))
                        Row(
                            Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            if (state.canGoBack) {
                                FloeCapsuleAction(
                                    label = stringResource(R.string.entry_setup_back),
                                    onClick = onBack,
                                )
                            }
                            FloeCapsuleButton(
                                label = stringResource(R.string.entry_setup_finish),
                                onClick = onFinish,
                                modifier = Modifier.weight(1f),
                            )
                        }
                    } else {
                        Row(
                            Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            if (state.canGoBack) {
                                FloeCapsuleAction(
                                    label = stringResource(R.string.entry_setup_back),
                                    onClick = onBack,
                                )
                            }
                            Spacer(Modifier.weight(1f))
                            FloePrimaryAction(
                                label = stringResource(R.string.entry_setup_next),
                                onClick = onNext,
                                modifier = Modifier.widthIn(min = 132.dp),
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SetupStepStatusPanel(
    state: EntrySetupUi,
    onOpenSummaryItem: (EntrySetupStep) -> Unit,
) {
    val colors = Floe.colors
    when (state.step) {
        EntrySetupStep.WELCOME -> Unit
        EntrySetupStep.MODELS -> SetupStatusCard {
            StatusTextLine(modelStatusText(state.models), state.models.readiness)
            if (state.models.readiness == EntrySetupReadiness.READY && state.models.totalModelCount > 0) {
                Spacer(Modifier.height(4.dp))
                FloeText(
                    stringResource(
                        R.string.entry_setup_models_status_counts,
                        state.models.usableModelCount,
                        state.models.totalModelCount,
                        state.models.configuredProviderCount,
                        state.models.totalProviderCount,
                    ),
                    style = Floe.typography.metadata,
                    color = colors.secondaryLabel,
                )
            }
        }
        EntrySetupStep.VOICE -> SetupStatusCard {
            StatusRow(
                label = stringResource(R.string.entry_setup_voice_input_label),
                value = voiceInputText(state.voice),
                readiness = state.voice.inputReadiness,
            )
            Spacer(Modifier.height(8.dp))
            StatusRow(
                label = stringResource(R.string.entry_setup_voice_output_label),
                value = voiceOutputText(state.voice),
                readiness = state.voice.outputReadiness,
            )
            if (state.voice.settingsUnreadable) {
                Spacer(Modifier.height(8.dp))
                FloeText(
                    stringResource(R.string.entry_setup_voice_settings_unreadable),
                    style = Floe.typography.metadata,
                    color = colors.pending,
                )
            }
        }
        EntrySetupStep.FILES -> SetupStatusCard {
            StatusTextLine(filesStatusText(state.files), state.files.readiness)
            if (state.files.revokedNames.isNotEmpty()) {
                Spacer(Modifier.height(4.dp))
                FloeText(
                    stringResource(
                        R.string.entry_setup_files_status_revoked_only,
                        state.files.revokedNames.joinToString(", "),
                    ),
                    style = Floe.typography.metadata,
                    color = colors.pending,
                )
            }
        }
        EntrySetupStep.NOTIFICATIONS -> SetupStatusCard {
            StatusTextLine(
                text = stringResource(
                    when (state.notificationStatus) {
                        EntryNotificationStatus.ENABLED -> R.string.entry_setup_notifications_status_on
                        EntryNotificationStatus.DISABLED -> R.string.entry_setup_notifications_status_off
                        EntryNotificationStatus.UNKNOWN -> R.string.entry_setup_notifications_status_unknown
                    },
                ),
                readiness = notificationReadiness(state.notificationStatus),
            )
        }
        EntrySetupStep.LINUX -> LinuxStatusPanel(state.linux)
        EntrySetupStep.DEVICE -> DeviceStatusPanel(state.device)
        EntrySetupStep.DONE -> SetupSummaryList(state, onOpenSummaryItem)
    }
}

@Composable
private fun LinuxStatusPanel(status: EntryLinuxSetupStatus) {
    val colors = Floe.colors
    val context = LocalContext.current
    SetupStatusCard {
        StatusTextLine(stringResource(linuxPhaseText(status)), status.readiness)
        if (status.readiness == EntrySetupReadiness.IN_PROGRESS && status.stage != EntryLinuxStage.NONE) {
            Spacer(Modifier.height(6.dp))
            val percent = status.progressPercent
            FloeText(
                if (percent != null) {
                    stringResource(R.string.entry_setup_linux_progress, linuxStageText(status.stage), percent)
                } else {
                    linuxStageText(status.stage)
                },
                style = Floe.typography.metadata,
                color = colors.label,
            )
            if (percent != null) {
                Spacer(Modifier.height(6.dp))
                Box(
                    Modifier
                        .fillMaxWidth()
                        .height(4.dp)
                        .clip(RoundedCornerShape(2.dp))
                        .background(colors.fillTertiary),
                ) {
                    Box(
                        Modifier
                            .fillMaxHeight()
                            .fillMaxWidth(percent / 100f)
                            .background(colors.accent),
                    )
                }
            }
            if (status.stage == EntryLinuxStage.DOWNLOAD || status.stage == EntryLinuxStage.COMPONENT_FILE) {
                Spacer(Modifier.height(4.dp))
                val sizeText = if (status.total > 0L) {
                    stringResource(
                        R.string.entry_setup_linux_progress_bytes,
                        Formatter.formatShortFileSize(context, status.bytes),
                        Formatter.formatShortFileSize(context, status.total),
                    )
                } else {
                    Formatter.formatShortFileSize(context, status.bytes)
                }
                val speed = status.bytesPerSecond?.let {
                    stringResource(R.string.entry_setup_linux_speed, Formatter.formatShortFileSize(context, it))
                }
                FloeText(
                    listOfNotNull(sizeText, speed).joinToString(" · "),
                    style = Floe.typography.metadata,
                    color = colors.secondaryLabel,
                )
            }
        }
        status.failureCategory?.let { category ->
            Spacer(Modifier.height(4.dp))
            FloeText(
                stringResource(R.string.entry_setup_linux_failure, linuxFailureText(category)),
                style = Floe.typography.metadata,
                color = colors.destructive,
            )
        }
        if (status.freeDiskBytes > 0L) {
            Spacer(Modifier.height(6.dp))
            FloeText(
                if (status.requiredDiskBytes > 0L) {
                    stringResource(
                        R.string.entry_setup_linux_disk_needed,
                        Formatter.formatShortFileSize(context, status.freeDiskBytes),
                        Formatter.formatShortFileSize(context, status.requiredDiskBytes),
                    )
                } else {
                    stringResource(
                        R.string.entry_setup_linux_disk_free,
                        Formatter.formatShortFileSize(context, status.freeDiskBytes),
                    )
                },
                style = Floe.typography.metadata,
                color = colors.secondaryLabel,
            )
        }
    }
}

@Composable
private fun DeviceStatusPanel(status: EntryDeviceSetupStatus) {
    if (!status.wired) {
        SetupStatusCard {
            StatusTextLine(
                stringResource(R.string.entry_setup_device_unavailable),
                EntrySetupReadiness.UNAVAILABLE,
            )
        }
        return
    }
    SetupStatusCard {
        StatusRow(
            label = stringResource(R.string.entry_setup_device_accessibility),
            value = deviceAccessibilityText(status),
            readiness = tierToReadiness(status.accessibility),
        )
        Spacer(Modifier.height(8.dp))
        StatusRow(
            label = stringResource(R.string.entry_setup_device_adb),
            value = deviceAdbText(status),
            readiness = tierToReadiness(status.adb),
        )
        Spacer(Modifier.height(8.dp))
        StatusRow(
            label = stringResource(R.string.entry_setup_device_root),
            value = deviceRootText(status),
            readiness = tierToReadiness(status.root),
        )
    }
}

@Composable
private fun SetupSummaryList(
    state: EntrySetupUi,
    onOpenSummaryItem: (EntrySetupStep) -> Unit,
) {
    val colors = Floe.colors
    val steps = EntrySetupStep.entries.filter {
        it != EntrySetupStep.WELCOME && it != EntrySetupStep.DONE &&
            (it != EntrySetupStep.DEVICE || state.deviceStepVisible)
    }
    FloeText(
        stringResource(R.string.entry_setup_summary_title),
        style = Floe.typography.bodyEmphasized,
        color = colors.label,
    )
    Spacer(Modifier.height(8.dp))
    Column(
        Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(colors.groupedSurface),
    ) {
        steps.forEachIndexed { index, itemStep ->
            if (index > 0) FloeDivider(Modifier.padding(start = 12.dp))
            val readiness = summaryReadiness(itemStep, state)
            Row(
                Modifier
                    .fillMaxWidth()
                    .heightIn(min = 48.dp)
                    .clickable(
                        enabled = readiness != EntrySetupReadiness.UNAVAILABLE,
                        role = Role.Button,
                        onClick = { onOpenSummaryItem(itemStep) },
                    )
                    .padding(horizontal = 12.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                ReadinessDot(readiness)
                Spacer(Modifier.width(10.dp))
                Column(Modifier.weight(1f)) {
                    FloeText(
                        stringResource(setupTitle(itemStep)),
                        style = Floe.typography.body,
                        color = colors.label,
                    )
                    FloeText(
                        summaryDetail(itemStep, state),
                        style = Floe.typography.metadata,
                        color = colors.secondaryLabel,
                    )
                }
                if (readiness != EntrySetupReadiness.UNAVAILABLE) {
                    Spacer(Modifier.width(8.dp))
                    IconGlyph(FloeIcons.ChevronForward, colors.tertiaryLabel, 14.dp)
                }
            }
        }
    }
}

@Composable
private fun SetupStatusCard(content: @Composable ColumnScope.() -> Unit) {
    Column(
        Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(Floe.colors.groupedSurface)
            .padding(12.dp),
        content = content,
    )
}

@Composable
private fun StatusRow(label: String, value: String, readiness: EntrySetupReadiness) {
    val colors = Floe.colors
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Top) {
        FloeText(
            label,
            style = Floe.typography.metadata,
            color = colors.secondaryLabel,
            modifier = Modifier.width(76.dp),
        )
        Spacer(Modifier.width(8.dp))
        Column(Modifier.weight(1f)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                ReadinessDot(readiness)
                Spacer(Modifier.width(6.dp))
                FloeText(value, style = Floe.typography.body, color = colors.label)
            }
        }
    }
}

@Composable
private fun StatusTextLine(text: String, readiness: EntrySetupReadiness) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        ReadinessDot(readiness)
        Spacer(Modifier.width(8.dp))
        FloeText(text, style = Floe.typography.body, color = Floe.colors.label)
    }
}

@Composable
private fun ReadinessBadge(readiness: EntrySetupReadiness) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        ReadinessDot(readiness)
        Spacer(Modifier.width(5.dp))
        FloeText(
            stringResource(readinessLabel(readiness)),
            style = Floe.typography.metadata,
            color = readinessColor(readiness),
        )
    }
}

@Composable
private fun ReadinessDot(readiness: EntrySetupReadiness) {
    Box(
        Modifier
            .size(8.dp)
            .background(readinessColor(readiness), CircleShape),
    )
}

@Composable
private fun SetupProgressBar(fraction: Float) {
    Box(
        Modifier
            .fillMaxWidth()
            .height(3.dp)
            .clip(RoundedCornerShape(2.dp))
            .background(Floe.colors.fillTertiary),
    ) {
        Box(
            Modifier
                .fillMaxHeight()
                .fillMaxWidth(fraction.coerceIn(0f, 1f))
                .background(Floe.colors.accent),
        )
    }
}

@Composable
private fun readinessColor(readiness: EntrySetupReadiness): Color = when (readiness) {
    EntrySetupReadiness.READY -> Floe.colors.success
    EntrySetupReadiness.IN_PROGRESS -> Floe.colors.accent
    EntrySetupReadiness.NEEDS_SETUP -> Floe.colors.pending
    EntrySetupReadiness.UNAVAILABLE -> Floe.colors.tertiaryLabel
    EntrySetupReadiness.UNKNOWN -> Floe.colors.secondaryLabel
}

private fun readinessLabel(readiness: EntrySetupReadiness): Int = when (readiness) {
    EntrySetupReadiness.READY -> R.string.entry_setup_readiness_ready
    EntrySetupReadiness.IN_PROGRESS -> R.string.entry_setup_readiness_in_progress
    EntrySetupReadiness.NEEDS_SETUP -> R.string.entry_setup_readiness_needs_setup
    EntrySetupReadiness.UNAVAILABLE -> R.string.entry_setup_readiness_unavailable
    EntrySetupReadiness.UNKNOWN -> R.string.entry_setup_readiness_unknown
}

private fun notificationReadiness(status: EntryNotificationStatus): EntrySetupReadiness = when (status) {
    EntryNotificationStatus.ENABLED -> EntrySetupReadiness.READY
    EntryNotificationStatus.DISABLED -> EntrySetupReadiness.NEEDS_SETUP
    EntryNotificationStatus.UNKNOWN -> EntrySetupReadiness.UNKNOWN
}

private fun tierToReadiness(tier: EntryDeviceTierReadiness): EntrySetupReadiness = when (tier) {
    EntryDeviceTierReadiness.READY -> EntrySetupReadiness.READY
    EntryDeviceTierReadiness.PAIRED_NOT_RUNNING,
    EntryDeviceTierReadiness.NEEDS_SETUP,
    EntryDeviceTierReadiness.RESTRICTED,
    EntryDeviceTierReadiness.FAILED,
    EntryDeviceTierReadiness.OFF -> EntrySetupReadiness.NEEDS_SETUP
    EntryDeviceTierReadiness.UNAVAILABLE -> EntrySetupReadiness.UNAVAILABLE
}

private fun stepReadiness(state: EntrySetupUi): EntrySetupReadiness? = when (state.step) {
    EntrySetupStep.WELCOME, EntrySetupStep.DONE -> null
    EntrySetupStep.MODELS -> state.models.readiness
    EntrySetupStep.VOICE -> combinedReadiness(state.voice.inputReadiness, state.voice.outputReadiness)
    EntrySetupStep.FILES -> state.files.readiness
    EntrySetupStep.NOTIFICATIONS -> notificationReadiness(state.notificationStatus)
    EntrySetupStep.LINUX -> state.linux.readiness
    EntrySetupStep.DEVICE -> deviceReadiness(state.device)
}

private fun combinedReadiness(a: EntrySetupReadiness, b: EntrySetupReadiness): EntrySetupReadiness = when {
    a == EntrySetupReadiness.READY && b == EntrySetupReadiness.READY -> EntrySetupReadiness.READY
    a == EntrySetupReadiness.UNAVAILABLE && b == EntrySetupReadiness.UNAVAILABLE -> EntrySetupReadiness.UNAVAILABLE
    a == EntrySetupReadiness.UNKNOWN || b == EntrySetupReadiness.UNKNOWN -> EntrySetupReadiness.UNKNOWN
    else -> EntrySetupReadiness.NEEDS_SETUP
}

private fun deviceReadiness(device: EntryDeviceSetupStatus): EntrySetupReadiness = when {
    !device.wired -> EntrySetupReadiness.UNAVAILABLE
    device.anyControlReady -> EntrySetupReadiness.READY
    device.accessibility == EntryDeviceTierReadiness.UNAVAILABLE -> EntrySetupReadiness.UNKNOWN
    else -> EntrySetupReadiness.NEEDS_SETUP
}

private fun summaryReadiness(step: EntrySetupStep, state: EntrySetupUi): EntrySetupReadiness =
    stepReadiness(state.copy(step = step)) ?: EntrySetupReadiness.UNKNOWN

@Composable
private fun modelStatusText(status: EntryModelSetupStatus): String = when (status.readiness) {
    EntrySetupReadiness.READY -> {
        val provider = status.providerName.orEmpty()
        val model = status.selectedModelName.orEmpty()
        if (provider.isNotEmpty() && model.isNotEmpty()) {
            stringResource(R.string.entry_setup_models_status_ready, provider, model)
        } else {
            model.ifEmpty { provider }
        }
    }
    EntrySetupReadiness.NEEDS_SETUP -> stringResource(R.string.entry_setup_models_status_empty)
    EntrySetupReadiness.UNAVAILABLE -> stringResource(R.string.entry_setup_models_status_unavailable)
    EntrySetupReadiness.UNKNOWN, EntrySetupReadiness.IN_PROGRESS ->
        stringResource(R.string.entry_setup_models_status_loading)
}

@Composable
private fun voiceInputText(status: EntryVoiceSetupStatus): String = when (status.inputEngine) {
    EntryVoiceEngine.SYSTEM -> when {
        status.inputReadiness == EntrySetupReadiness.READY ->
            stringResource(R.string.entry_setup_voice_system_engine) + " · " +
                stringResource(R.string.entry_setup_readiness_ready)
        !status.recognizerAvailable -> stringResource(R.string.entry_setup_voice_system_no_recognizer)
        !status.microphoneGranted -> stringResource(R.string.entry_setup_voice_system_no_mic)
        else -> stringResource(R.string.entry_setup_voice_system_engine)
    }
    EntryVoiceEngine.CLOUD -> cloudVoiceText(
        configured = status.cloudInputConfigured,
        label = status.cloudInputLabel,
        ready = status.inputReadiness == EntrySetupReadiness.READY,
        microphoneMissing = !status.microphoneGranted,
    )
}

@Composable
private fun voiceOutputText(status: EntryVoiceSetupStatus): String = when (status.outputEngine) {
    EntryVoiceEngine.SYSTEM -> when {
        status.outputReadiness == EntrySetupReadiness.READY ->
            stringResource(R.string.entry_setup_voice_system_engine) + " · " +
                stringResource(R.string.entry_setup_readiness_ready)
        else -> stringResource(R.string.entry_setup_voice_system_tts_missing)
    }
    EntryVoiceEngine.CLOUD -> cloudVoiceText(
        configured = status.cloudOutputConfigured,
        label = status.cloudOutputLabel,
        ready = status.outputReadiness == EntrySetupReadiness.READY,
        microphoneMissing = false,
    )
}

@Composable
private fun cloudVoiceText(
    configured: Boolean,
    label: String?,
    ready: Boolean,
    microphoneMissing: Boolean,
): String = when {
    ready -> stringResource(R.string.entry_setup_voice_cloud_ready, label.orEmpty())
    !configured -> stringResource(R.string.entry_setup_voice_cloud_missing)
    label == null -> stringResource(R.string.entry_setup_voice_cloud_runtime_pending)
    microphoneMissing -> stringResource(R.string.entry_setup_voice_cloud_no_mic, label)
    else -> stringResource(R.string.entry_setup_voice_cloud_no_key, label)
}

@Composable
private fun filesStatusText(status: EntryFilesSetupStatus): String = when {
    !status.catalogLoaded -> stringResource(R.string.entry_setup_files_status_checking)
    status.totalCount == 0 -> stringResource(R.string.entry_setup_files_status_empty)
    status.revokedCount > 0 && status.revokedNames.isNotEmpty() -> stringResource(
        R.string.entry_setup_files_status_revoked,
        status.revokedCount,
        status.revokedNames.joinToString(", "),
    )
    status.revokedCount > 0 -> stringResource(
        R.string.entry_setup_files_status_revoked_generic,
        status.revokedCount,
    )
    status.readOnlyCount > 0 -> stringResource(
        R.string.entry_setup_files_status_mixed,
        status.readWriteCount,
        status.readOnlyCount,
    )
    else -> stringResource(R.string.entry_setup_files_status_rw, status.readWriteCount)
}

private fun linuxPhaseText(status: EntryLinuxSetupStatus): Int = when (status.phase) {
    EntryLinuxPhase.UNKNOWN -> R.string.entry_setup_linux_phase_unknown
    EntryLinuxPhase.COMPONENT_REQUIRED -> R.string.entry_setup_linux_phase_component_required
    EntryLinuxPhase.COMPONENT_INSTALLING -> R.string.entry_setup_linux_phase_component_installing
    EntryLinuxPhase.SETUP_REQUIRED -> R.string.entry_setup_linux_phase_setup_required
    EntryLinuxPhase.INSTALL_REQUIRED -> R.string.entry_setup_linux_phase_install_required
    EntryLinuxPhase.INSTALLING -> R.string.entry_setup_linux_phase_installing
    EntryLinuxPhase.INSTALLED -> R.string.entry_setup_linux_phase_installed
    EntryLinuxPhase.STOPPING -> R.string.entry_setup_linux_phase_stopping
    EntryLinuxPhase.FAILED -> R.string.entry_setup_linux_phase_failed
}

@Composable
private fun linuxStageText(stage: EntryLinuxStage): String = stringResource(
    when (stage) {
        EntryLinuxStage.COMPONENT_FILE, EntryLinuxStage.COMPONENT_INSTALL ->
            R.string.entry_setup_linux_stage_component
        EntryLinuxStage.PREFLIGHT, EntryLinuxStage.NONE -> R.string.entry_setup_linux_stage_preflight
        EntryLinuxStage.DOWNLOAD -> R.string.entry_setup_linux_stage_download
        EntryLinuxStage.VERIFY -> R.string.entry_setup_linux_stage_verify
        EntryLinuxStage.EXTRACT -> R.string.entry_setup_linux_stage_extract
        EntryLinuxStage.PUBLISH -> R.string.entry_setup_linux_stage_publish
        EntryLinuxStage.CONFIGURE -> R.string.entry_setup_linux_stage_configure
    },
)

@Composable
private fun linuxFailureText(category: String): String = stringResource(
    when (category) {
        "storage" -> R.string.entry_setup_linux_failure_storage
        "dns" -> R.string.entry_setup_linux_failure_dns
        "timeout" -> R.string.entry_setup_linux_failure_timeout
        "tls" -> R.string.entry_setup_linux_failure_tls
        "network" -> R.string.entry_setup_linux_failure_network
        "server" -> R.string.entry_setup_linux_failure_server
        "archive" -> R.string.entry_setup_linux_failure_archive
        "permission" -> R.string.entry_setup_linux_failure_permission
        "cancelled" -> R.string.entry_setup_linux_failure_cancelled
        "compatibility" -> R.string.entry_setup_linux_failure_compatibility
        "busy" -> R.string.entry_setup_linux_failure_busy
        "runtime" -> R.string.entry_setup_linux_failure_runtime
        "component" -> R.string.entry_setup_linux_failure_component
        else -> R.string.entry_setup_linux_failure_unknown
    },
)

@Composable
private fun deviceAccessibilityText(status: EntryDeviceSetupStatus): String = stringResource(
    when (status.accessibility) {
        EntryDeviceTierReadiness.READY -> R.string.entry_setup_device_access_ready
        EntryDeviceTierReadiness.RESTRICTED -> R.string.entry_setup_device_access_restricted
        EntryDeviceTierReadiness.UNAVAILABLE -> R.string.entry_setup_readiness_unavailable
        else -> R.string.entry_setup_device_access_off
    },
)

@Composable
private fun deviceAdbText(status: EntryDeviceSetupStatus): String = stringResource(
    when (status.adb) {
        EntryDeviceTierReadiness.READY -> R.string.entry_setup_device_adb_running
        EntryDeviceTierReadiness.PAIRED_NOT_RUNNING -> R.string.entry_setup_device_adb_paired
        EntryDeviceTierReadiness.FAILED -> R.string.entry_setup_device_adb_failed
        EntryDeviceTierReadiness.OFF -> R.string.entry_setup_device_adb_off
        EntryDeviceTierReadiness.UNAVAILABLE -> R.string.entry_setup_readiness_unavailable
        EntryDeviceTierReadiness.NEEDS_SETUP, EntryDeviceTierReadiness.RESTRICTED ->
            if (status.snapshot.adbPairingSupported) {
                R.string.entry_setup_device_adb_pair_required
            } else {
                R.string.entry_setup_device_adb_usb_required
            }
    },
)

@Composable
private fun deviceRootText(status: EntryDeviceSetupStatus): String = stringResource(
    when (status.root) {
        EntryDeviceTierReadiness.READY -> R.string.entry_setup_device_root_active
        EntryDeviceTierReadiness.NEEDS_SETUP -> R.string.entry_setup_device_root_found
        EntryDeviceTierReadiness.FAILED, EntryDeviceTierReadiness.RESTRICTED ->
            R.string.entry_setup_device_root_failed
        EntryDeviceTierReadiness.UNAVAILABLE -> R.string.entry_setup_readiness_unavailable
        else -> R.string.entry_setup_device_root_off
    },
)

@Composable
private fun summaryDetail(step: EntrySetupStep, state: EntrySetupUi): String {
    val context = LocalContext.current
    return when (step) {
        EntrySetupStep.MODELS -> {
            val status = state.models
            when (status.readiness) {
                EntrySetupReadiness.READY -> modelStatusText(status)
                EntrySetupReadiness.NEEDS_SETUP ->
                    stringResource(R.string.entry_setup_summary_models_empty)
                EntrySetupReadiness.UNAVAILABLE ->
                    stringResource(R.string.entry_setup_models_status_unavailable)
                EntrySetupReadiness.UNKNOWN, EntrySetupReadiness.IN_PROGRESS ->
                    stringResource(R.string.entry_setup_models_status_loading)
            }
        }
        EntrySetupStep.VOICE -> stringResource(
            R.string.entry_setup_summary_voice,
            stringResource(
                if (state.voice.inputReadiness == EntrySetupReadiness.READY) {
                    R.string.entry_setup_summary_voice_ready
                } else {
                    R.string.entry_setup_summary_voice_partial
                },
            ),
            stringResource(
                if (state.voice.outputReadiness == EntrySetupReadiness.READY) {
                    R.string.entry_setup_summary_voice_ready
                } else {
                    R.string.entry_setup_summary_voice_partial
                },
            ),
        )
        EntrySetupStep.FILES -> {
            val status = state.files
            when {
                !status.catalogLoaded ->
                    stringResource(R.string.entry_setup_files_status_checking)
                status.totalCount == 0 ->
                    stringResource(R.string.entry_setup_summary_files_empty)
                status.revokedCount > 0 -> stringResource(
                    R.string.entry_setup_summary_files_revoked,
                    status.readWriteCount + status.readOnlyCount,
                    status.revokedCount,
                )
                else -> stringResource(
                    R.string.entry_setup_summary_files_ok,
                    status.readWriteCount + status.readOnlyCount,
                )
            }
        }
        EntrySetupStep.NOTIFICATIONS -> stringResource(
            when (state.notificationStatus) {
                EntryNotificationStatus.ENABLED -> R.string.entry_setup_summary_notifications_on
                EntryNotificationStatus.DISABLED -> R.string.entry_setup_summary_notifications_off
                EntryNotificationStatus.UNKNOWN -> R.string.entry_setup_readiness_unknown
            },
        )
        EntrySetupStep.LINUX -> {
            val status = state.linux
            when (status.phase) {
                EntryLinuxPhase.INSTALLED -> stringResource(
                    R.string.entry_setup_summary_linux_ready,
                    Formatter.formatShortFileSize(context, status.freeDiskBytes),
                )
                EntryLinuxPhase.FAILED -> stringResource(
                    R.string.entry_setup_summary_linux_failed,
                    linuxFailureText(status.failureCategory.orEmpty()),
                )
                EntryLinuxPhase.INSTALLING, EntryLinuxPhase.COMPONENT_INSTALLING -> {
                    val percent = status.progressPercent
                    if (percent != null) {
                        stringResource(R.string.entry_setup_summary_linux_progress, percent)
                    } else {
                        linuxStageText(status.stage)
                    }
                }
                else -> stringResource(R.string.entry_setup_summary_linux_not_installed)
            }
        }
        EntrySetupStep.DEVICE -> stringResource(
            when {
                !state.device.wired -> R.string.entry_setup_readiness_unavailable
                state.device.anyControlReady -> R.string.entry_setup_summary_device_ready
                state.device.adb == EntryDeviceTierReadiness.PAIRED_NOT_RUNNING ->
                    R.string.entry_setup_summary_device_paired
                else -> R.string.entry_setup_summary_device_off
            },
        )
        EntrySetupStep.WELCOME, EntrySetupStep.DONE -> ""
    }
}

private fun setupTitle(step: EntrySetupStep): Int = when (step) {
    EntrySetupStep.WELCOME -> R.string.entry_setup_welcome_title
    EntrySetupStep.MODELS -> R.string.entry_setup_models_title
    EntrySetupStep.VOICE -> R.string.entry_setup_voice_title
    EntrySetupStep.FILES -> R.string.entry_setup_files_title
    EntrySetupStep.NOTIFICATIONS -> R.string.entry_setup_notifications_title
    EntrySetupStep.LINUX -> R.string.entry_setup_linux_title
    EntrySetupStep.DEVICE -> R.string.entry_setup_device_title
    EntrySetupStep.DONE -> R.string.entry_setup_done_title
}

private fun setupBody(step: EntrySetupStep): Int = when (step) {
    EntrySetupStep.WELCOME -> R.string.entry_setup_welcome_body
    EntrySetupStep.MODELS -> R.string.entry_setup_models_body
    EntrySetupStep.VOICE -> R.string.entry_setup_voice_body
    EntrySetupStep.FILES -> R.string.entry_setup_files_body
    EntrySetupStep.NOTIFICATIONS -> R.string.entry_setup_notifications_body
    EntrySetupStep.LINUX -> R.string.entry_setup_linux_body
    EntrySetupStep.DEVICE -> R.string.entry_setup_device_body
    EntrySetupStep.DONE -> R.string.entry_setup_done_body
}

private fun setupActionLabel(
    step: EntrySetupStep,
    notificationAction: EntryNotificationAction,
): Int? = when (step) {
    EntrySetupStep.MODELS -> R.string.entry_setup_models_action
    EntrySetupStep.VOICE -> R.string.entry_setup_voice_input_action
    EntrySetupStep.FILES -> R.string.entry_setup_files_action
    EntrySetupStep.NOTIFICATIONS -> when (notificationAction) {
        EntryNotificationAction.REQUEST_PERMISSION ->
            R.string.entry_setup_notifications_action_request
        EntryNotificationAction.OPEN_SETTINGS ->
            R.string.entry_setup_notifications_action_settings
    }
    EntrySetupStep.LINUX -> R.string.entry_setup_linux_action
    EntrySetupStep.DEVICE -> R.string.entry_setup_device_action
    EntrySetupStep.WELCOME, EntrySetupStep.DONE -> null
}

/** Optional second destination for steps whose capability has two real
 * settings pages (voice input vs read aloud). */
private fun setupSecondaryActionLabel(step: EntrySetupStep): Int? = when (step) {
    EntrySetupStep.VOICE -> R.string.entry_setup_voice_output_action
    else -> null
}

/** Non-modal, dismissible notice used by the shell for honest route outcomes. */
@Composable
public fun EntryNoticeCard(
    kind: EntryNoticeKind?,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
) {
    if (kind == null) return
    val colors = Floe.colors
    Box(
        modifier
            .widthIn(max = 560.dp)
            .background(colors.chromeSurface, RoundedCornerShape(14.dp))
            .clickable(onClick = onDismiss)
            .padding(horizontal = 16.dp, vertical = 12.dp),
    ) {
        FloeText(
            stringResource(noticeText(kind)),
            style = Floe.typography.body,
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

private fun noticeText(kind: EntryNoticeKind): Int = when (kind) {
    EntryNoticeKind.INVALID_LINK -> R.string.entry_notice_invalid_link
    EntryNoticeKind.TASK_UNAVAILABLE -> R.string.entry_notice_task_unavailable
    EntryNoticeKind.SCHEDULE_UNAVAILABLE -> R.string.entry_notice_schedule_unavailable
    EntryNoticeKind.SHARE_UNAVAILABLE -> R.string.entry_notice_share_unavailable
    EntryNoticeKind.BUSY -> R.string.entry_notice_busy
    EntryNoticeKind.ALREADY_HANDLED -> R.string.entry_notice_already_handled
    EntryNoticeKind.DISCARDED -> R.string.entry_notice_discarded
    EntryNoticeKind.OPEN_FAILED -> R.string.entry_notice_open_failed
    EntryNoticeKind.TEMP_REFUSED -> R.string.entry_notice_temp_refused
    EntryNoticeKind.TOO_LARGE -> R.string.entry_notice_too_large
    EntryNoticeKind.ITEM_LIMIT -> R.string.entry_notice_item_limit
    EntryNoticeKind.UNSUPPORTED -> R.string.entry_notice_unsupported
    EntryNoticeKind.CONTENT_MISMATCH -> R.string.entry_notice_content_mismatch
    EntryNoticeKind.PACKAGE_MIXED -> R.string.entry_notice_package_mixed
    EntryNoticeKind.GRANT_REVOKED -> R.string.entry_notice_grant_revoked
    EntryNoticeKind.UNREADABLE -> R.string.entry_notice_unreadable
    EntryNoticeKind.NOTES_UNAVAILABLE -> R.string.entry_notice_notes_unavailable
    EntryNoticeKind.STAGING_UNAVAILABLE -> R.string.entry_notice_staging_unavailable
    EntryNoticeKind.UNAVAILABLE -> R.string.entry_notice_unavailable
}
