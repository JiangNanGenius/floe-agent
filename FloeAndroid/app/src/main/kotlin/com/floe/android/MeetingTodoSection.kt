// SPDX-License-Identifier: MPL-2.0
//
// Android counterpart of iPadOS 437 MeetingTodoSection + MeetingFollowupView.
//
// * Assistant-extracted candidates are listed separately and saved ONE BY ONE
//   only after an explicit tap. Dismissing a candidate is durable.
// * Confirmed rows filter by Open / Done / Dismissed, toggle status, edit
//   text (protected from later AI overwrites), play back the exact recording
//   anchor and create/update an App-local C06 reminder.
// * Manually adding a row while a recording is loaded attaches the exact
//   playback position as its source anchor.

package com.floe.android

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.floe.android.design.Floe
import com.floe.android.design.FloeActivityIndicator
import com.floe.android.design.FloeBadgePill
import com.floe.android.design.FloeBadgeTone
import com.floe.android.design.FloeCapsuleAction
import com.floe.android.design.FloeChoiceMenu
import com.floe.android.design.FloeChoiceOption
import com.floe.android.design.FloeConfirmDialog
import com.floe.android.design.FloeDivider
import com.floe.android.design.FloeIcons
import com.floe.android.design.FloeInlineSwitch
import com.floe.android.design.FloePageSheet
import com.floe.android.design.FloePlainFormField
import com.floe.android.design.FloePrimaryAction
import com.floe.android.design.FloeSelectionSlot
import com.floe.android.design.FloeSettingsSectionCard
import com.floe.android.design.FloeSheetPlacement
import com.floe.android.design.FloeStatusLine
import com.floe.android.design.FloeText
import com.floe.android.host.calendar.formatAgendaDateTime
import com.floe.android.host.meeting.MeetingMaterial
import com.floe.android.host.meetingassistant.MeetingReminderPhase
import com.floe.android.host.meetingassistant.MeetingTodoError
import com.floe.android.host.meetingassistant.MeetingTodoItem
import com.floe.android.host.meetingassistant.MeetingTodoNotice
import com.floe.android.host.meetingassistant.MeetingTodoOrigin
import com.floe.android.host.meetingassistant.MeetingTodoRules
import com.floe.android.host.meetingassistant.MeetingTodoSource
import com.floe.android.host.meetingassistant.MeetingTodoState
import com.floe.android.host.meetingassistant.MeetingTodoStatus
import io.github.robinpcrd.cupertino.CupertinoAlertDialog
import io.github.robinpcrd.cupertino.cancel
import io.github.robinpcrd.cupertino.default
import java.time.ZoneId

@Composable
internal fun MeetingTodoSection(
    meetingId: String,
    meetingTitle: String,
    state: MeetingTodoState,
    materials: List<MeetingMaterial>,
    defaultMaterialId: String?,
    recordingActive: Boolean,
    currentPlaybackPositionMillis: () -> Long?,
    onConfirmProposal: (String) -> Unit,
    onDismissProposal: (String) -> Unit,
    onAddTodo: (String, MeetingTodoSource) -> Unit,
    onSetStatus: (MeetingTodoItem, MeetingTodoStatus) -> Unit,
    onEditText: (MeetingTodoItem, String) -> Unit,
    onPlaySource: (materialId: String, startMillis: Long) -> Unit,
    onSaveReminder: (MeetingTodoItem, String, String, Long?, Int?) -> Unit,
    onUpdateReminder: (MeetingTodoItem, String, String, Long?, Int?) -> Unit,
    onRemoveReminder: (MeetingTodoItem) -> Unit,
    onConfirmUnconfirmedMissing: (MeetingTodoItem) -> Unit,
    onOpenCalendar: () -> Unit,
    onPickReminderTime: (currentMillis: Long, onPicked: (Long) -> Unit) -> Unit,
    onOpenNotificationSettings: () -> Unit,
    onClearMessage: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var filterName by rememberSaveable(meetingId) { mutableStateOf(MeetingTodoStatus.OPEN.name) }
    val filter = runCatching { MeetingTodoStatus.valueOf(filterName) }.getOrDefault(MeetingTodoStatus.OPEN)
    var filterMenu by remember { mutableStateOf(false) }
    var draft by rememberSaveable(meetingId) { mutableStateOf("") }
    var editingItem by remember(meetingId) { mutableStateOf<MeetingTodoItem?>(null) }
    var followupItem by remember(meetingId) { mutableStateOf<MeetingTodoItem?>(null) }
    var removeReminderItem by remember(meetingId) { mutableStateOf<MeetingTodoItem?>(null) }

    FloeSettingsSectionCard(
        title = stringResource(R.string.meeting_todos_title),
        modifier = modifier,
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                FloeText(
                    text = stringResource(R.string.meeting_todos_filter_label),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                    modifier = Modifier.weight(1f),
                )
                Box {
                    FloeCapsuleAction(
                        label = "${todoStatusLabel(filter)} ${state.count(filter)}",
                        onClick = { filterMenu = true },
                    )
                    FloeChoiceMenu(
                        expanded = filterMenu,
                        onDismissRequest = { filterMenu = false },
                        options = MeetingTodoStatus.entries.map { status ->
                            FloeChoiceOption(status.name, "${todoStatusLabel(status)} ${state.count(status)}")
                        },
                        selectedKey = filter.name,
                        onSelect = { key ->
                            filterMenu = false
                            filterName = key
                        },
                    )
                }
            }

            if (state.proposals.isNotEmpty()) {
                FloeText(
                    text = stringResource(R.string.meeting_todos_proposals_header, state.proposals.size),
                    style = Floe.typography.metadata,
                    color = Floe.colors.accent,
                )
                state.proposals.forEach { proposal ->
                    val busy = proposal.id in state.busyProposalIds
                    Column(
                        modifier = Modifier.fillMaxWidth(),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Row(
                            verticalAlignment = Alignment.Top,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            FloeBadgePill(
                                text = stringResource(R.string.meeting_todos_ai_badge),
                                tone = FloeBadgeTone.ACCENT,
                            )
                            FloeText(
                                text = proposal.text,
                                style = Floe.typography.body,
                                modifier = Modifier.weight(1f),
                            )
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            MeetingTodoSourceLabel(
                                source = proposal.source,
                                materials = materials,
                                recordingActive = recordingActive,
                                onPlaySource = onPlaySource,
                                modifier = Modifier.weight(1f),
                            )
                            if (busy) {
                                FloeActivityIndicator(description = stringResource(R.string.meeting_todos_saving))
                            } else {
                                FloeCapsuleAction(
                                    label = stringResource(R.string.meeting_todos_dismiss_proposal),
                                    onClick = { onDismissProposal(proposal.id) },
                                )
                                FloeCapsuleAction(
                                    label = stringResource(R.string.meeting_todos_save_proposal),
                                    onClick = { onConfirmProposal(proposal.id) },
                                    tint = Floe.colors.accent,
                                )
                            }
                        }
                    }
                    FloeDivider()
                }
            }

            val visible = state.visible(filter)
            if (visible.isEmpty()) {
                FloeText(
                    text = stringResource(
                        when (filter) {
                            MeetingTodoStatus.OPEN -> R.string.meeting_todos_empty_open
                            MeetingTodoStatus.DONE -> R.string.meeting_todos_empty_done
                            MeetingTodoStatus.DISMISSED -> R.string.meeting_todos_empty_dismissed
                        },
                    ),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                )
            } else {
                visible.forEach { item ->
                    MeetingTodoRow(
                        item = item,
                        busy = item.id in state.busyTodoIds,
                        materials = materials,
                        recordingActive = recordingActive,
                        onToggleDone = { done ->
                            onSetStatus(item, if (done) MeetingTodoStatus.DONE else MeetingTodoStatus.OPEN)
                        },
                        onEdit = { editingItem = item },
                        onSetStatus = { status -> onSetStatus(item, status) },
                        onFollowUp = { followupItem = item },
                        onRemoveReminder = { removeReminderItem = item },
                        onConfirmUnconfirmed = { onConfirmUnconfirmedMissing(item) },
                        onPlaySource = onPlaySource,
                    )
                    FloeDivider()
                }
            }

            FloePlainFormField(
                label = stringResource(R.string.meeting_todos_add_hint),
                value = draft,
                onValueChange = { draft = it },
                singleLine = false,
                minLines = 1,
                maxLines = 4,
            )
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                val position = currentPlaybackPositionMillis()
                val playableDefault = defaultMaterialId?.let { id ->
                    materials.firstOrNull { it.id == id && it.isPlayable }
                } ?: materials.firstOrNull { it.isPlayable }
                FloeText(
                    text = if (position != null && playableDefault != null) {
                        stringResource(
                            R.string.meeting_todos_attach_anchor,
                            MeetingTodoRules.formatOffset(position),
                        )
                    } else {
                        stringResource(R.string.meeting_todos_no_anchor)
                    },
                    style = Floe.typography.evidence,
                    color = Floe.colors.tertiaryLabel,
                    modifier = Modifier.weight(1f),
                )
                FloeCapsuleAction(
                    label = stringResource(R.string.meeting_todos_add),
                    onClick = {
                        val anchor = if (playableDefault != null) position else null
                        onAddTodo(
                            draft,
                            MeetingTodoSource(
                                materialId = playableDefault?.takeIf { anchor != null }?.id,
                                startMillis = anchor,
                                referenceLabel = anchor?.let(MeetingTodoRules::formatOffset),
                            ),
                        )
                        draft = ""
                    },
                    enabled = draft.isNotBlank(),
                    tint = Floe.colors.accent,
                )
            }

            state.error?.let { error ->
                FloeStatusLine(
                    icon = FloeIcons.WarningTriangle,
                    text = todoErrorText(error),
                    color = Floe.colors.destructive,
                )
                FloeCapsuleAction(
                    label = stringResource(R.string.agenda_dismiss),
                    onClick = onClearMessage,
                )
            }
            state.notice?.let { notice ->
                FloeStatusLine(
                    icon = FloeIcons.CheckCircle,
                    text = stringResource(
                        when (notice) {
                            MeetingTodoNotice.TODO_SAVED -> R.string.meeting_todos_saved
                            MeetingTodoNotice.PROPOSAL_SAVED -> R.string.meeting_todos_proposal_saved
                            MeetingTodoNotice.REMINDER_SAVED -> R.string.meeting_todos_reminder_saved
                            MeetingTodoNotice.REMINDER_INEXACT -> R.string.meeting_todos_reminder_inexact
                        },
                    ),
                    color = Floe.colors.success,
                )
            }
            state.error?.let { error ->
                if (error == MeetingTodoError.NOTIFICATIONS_BLOCKED || error == MeetingTodoError.REMINDER_FAILED) {
                    FloeCapsuleAction(
                        label = stringResource(com.floe.android.feature.calendar.R.string.calendar_enable_notifications),
                        onClick = onOpenNotificationSettings,
                    )
                }
            }

            FloeCapsuleAction(
                label = stringResource(R.string.meeting_todos_open_calendar),
                onClick = onOpenCalendar,
            )
        }
    }

    editingItem?.let { item ->
        MeetingTodoEditDialog(
            item = item,
            busy = item.id in state.busyTodoIds,
            onDismiss = { editingItem = null },
            onSave = { text ->
                editingItem = null
                onEditText(item, text)
            },
        )
    }

    followupItem?.let { item ->
        MeetingTodoFollowupSheet(
            item = item,
            meetingTitle = meetingTitle,
            busy = item.id in state.busyTodoIds,
            onPickTime = onPickReminderTime,
            onDismiss = { followupItem = null },
            onSubmit = { title, notes, due, lead ->
                followupItem = null
                if (item.reminderSaved) {
                    onUpdateReminder(item, title, notes, due, lead)
                } else {
                    onSaveReminder(item, title, notes, due, lead)
                }
            },
        )
    }

    removeReminderItem?.let { item ->
        FloeConfirmDialog(
            title = stringResource(R.string.meeting_todos_remove_reminder_title),
            message = stringResource(R.string.meeting_todos_remove_reminder_body, item.text),
            confirmLabel = stringResource(R.string.meeting_todos_remove_reminder_confirm),
            dismissLabel = stringResource(R.string.meeting_ui_cancel),
            onConfirm = {
                removeReminderItem = null
                onRemoveReminder(item)
            },
            onDismiss = { removeReminderItem = null },
        )
    }
}

@Composable
private fun MeetingTodoRow(
    item: MeetingTodoItem,
    busy: Boolean,
    materials: List<MeetingMaterial>,
    recordingActive: Boolean,
    onToggleDone: (Boolean) -> Unit,
    onEdit: () -> Unit,
    onSetStatus: (MeetingTodoStatus) -> Unit,
    onFollowUp: () -> Unit,
    onRemoveReminder: () -> Unit,
    onConfirmUnconfirmed: () -> Unit,
    onPlaySource: (materialId: String, startMillis: Long) -> Unit,
) {
    var actionsMenu by remember { mutableStateOf(false) }
    val zoneId = ZoneId.systemDefault().id
    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Row(
            verticalAlignment = Alignment.Top,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            FloeSelectionSlot(
                checked = item.status == MeetingTodoStatus.DONE,
                onCheckedChange = onToggleDone,
                description = item.text,
            )
            Column(Modifier.weight(1f)) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    FloeText(
                        text = item.text,
                        style = if (item.status == MeetingTodoStatus.DONE) {
                            Floe.typography.body.copy(textDecoration = TextDecoration.LineThrough)
                        } else {
                            Floe.typography.body
                        },
                        color = if (item.status == MeetingTodoStatus.DISMISSED) {
                            Floe.colors.secondaryLabel
                        } else {
                            Floe.colors.label
                        },
                        modifier = Modifier.weight(1f),
                    )
                    if (item.origin == MeetingTodoOrigin.AI_PROPOSED && !item.userModified) {
                        FloeBadgePill(
                            text = stringResource(R.string.meeting_todos_ai_badge),
                            tone = FloeBadgeTone.SECONDARY,
                        )
                    }
                }
            }
            if (busy) {
                FloeActivityIndicator(description = stringResource(R.string.meeting_todos_saving))
            } else {
                Box {
                    FloeCapsuleAction(
                        label = stringResource(R.string.meeting_todos_actions),
                        onClick = { actionsMenu = true },
                    )
                    FloeChoiceMenu(
                        expanded = actionsMenu,
                        onDismissRequest = { actionsMenu = false },
                        options = buildList {
                            add(FloeChoiceOption("edit", stringResource(R.string.meeting_todos_action_edit)))
                            if (item.status != MeetingTodoStatus.OPEN) {
                                add(FloeChoiceOption("open", stringResource(R.string.meeting_todos_action_reopen)))
                            }
                            if (item.status != MeetingTodoStatus.DISMISSED) {
                                add(FloeChoiceOption("dismiss", stringResource(R.string.meeting_todos_action_dismiss)))
                            }
                            if (item.reminderSaved) {
                                add(FloeChoiceOption("removeReminder", stringResource(R.string.meeting_todos_action_remove_reminder)))
                            }
                        },
                        selectedKey = null,
                        onSelect = { key ->
                            actionsMenu = false
                            when (key) {
                                "edit" -> onEdit()
                                "open" -> onSetStatus(MeetingTodoStatus.OPEN)
                                "dismiss" -> onSetStatus(MeetingTodoStatus.DISMISSED)
                                "removeReminder" -> onRemoveReminder()
                            }
                        },
                    )
                }
            }
        }

        Row(
            modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            MeetingTodoSourceLabel(
                source = item.source,
                materials = materials,
                recordingActive = recordingActive,
                onPlaySource = onPlaySource,
            )
            when (item.reminderPhase) {
                MeetingReminderPhase.SAVED -> {
                    val due = item.reminderDueMillis?.let { formatAgendaDateTime(it, zoneId) }
                    val armed = item.reminderState in setOf("scheduled", "inexact")
                    FloeBadgePill(
                        text = when {
                            item.reminderMinutesBefore == null -> stringResource(R.string.meeting_todos_saved_only)
                            item.reminderState == "notificationsBlocked" -> stringResource(R.string.meeting_todos_saved_notifications_off)
                            item.reminderState == null -> stringResource(R.string.meeting_todos_alarm_unverified)
                            !armed -> stringResource(R.string.meeting_todos_reminder_failed)
                            due != null -> stringResource(R.string.meeting_todos_reminded_at, due)
                            else -> stringResource(R.string.meeting_todos_reminded)
                        },
                        tone = if (armed || item.reminderMinutesBefore == null) FloeBadgeTone.SUCCESS else FloeBadgeTone.PENDING,
                    )
                }
                MeetingReminderPhase.PREPARING -> FloeBadgePill(
                    text = stringResource(R.string.meeting_todos_reminder_preparing),
                    tone = FloeBadgeTone.PENDING,
                )
                MeetingReminderPhase.UNCONFIRMED -> FloeBadgePill(
                    text = stringResource(R.string.meeting_todos_reminder_unconfirmed),
                    tone = FloeBadgeTone.PENDING,
                )
                MeetingReminderPhase.FAILED -> FloeBadgePill(
                    text = stringResource(R.string.meeting_todos_reminder_failed),
                    tone = FloeBadgeTone.DESTRUCTIVE,
                )
                null -> Unit
            }
            if (item.status == MeetingTodoStatus.OPEN && !busy) {
                FloeCapsuleAction(
                    label = stringResource(
                        if (item.reminderSaved) R.string.meeting_todos_edit_reminder else R.string.meeting_todos_follow_up,
                    ),
                    onClick = onFollowUp,
                    tint = Floe.colors.accent,
                )
            }
            if (item.reminderPhase == MeetingReminderPhase.UNCONFIRMED && !busy) {
                FloeCapsuleAction(
                    label = stringResource(R.string.meeting_todos_check_unconfirmed),
                    onClick = onConfirmUnconfirmed,
                )
            }
        }
    }
}

@Composable
private fun MeetingTodoSourceLabel(
    source: MeetingTodoSource,
    materials: List<MeetingMaterial>,
    recordingActive: Boolean,
    onPlaySource: (materialId: String, startMillis: Long) -> Unit,
    modifier: Modifier = Modifier,
) {
    val label = MeetingTodoRules.sourceLabel(source) ?: return
    val materialId = source.materialId
    val startMillis = source.startMillis
    val playable = materialId != null && startMillis != null &&
        materials.any { it.id == materialId && it.isPlayable }
    if (playable && materialId != null && startMillis != null) {
        FloeCapsuleAction(
            label = stringResource(R.string.meeting_todos_play_source, label),
            onClick = { onPlaySource(materialId, startMillis) },
            enabled = !recordingActive,
            modifier = modifier,
        )
    } else {
        FloeText(
            text = stringResource(R.string.meeting_todos_source_label, label),
            style = Floe.typography.metadata,
            color = Floe.colors.secondaryLabel,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = modifier,
        )
    }
}

@Composable
private fun MeetingTodoEditDialog(
    item: MeetingTodoItem,
    busy: Boolean,
    onDismiss: () -> Unit,
    onSave: (String) -> Unit,
) {
    var text by rememberSaveable(item.id) { mutableStateOf(item.text) }
    val canSave = !busy && text.isNotBlank()
    CupertinoAlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { FloeText(stringResource(R.string.meeting_todos_edit_title), style = Floe.typography.section) },
        message = {
            FloePlainFormField(
                label = stringResource(R.string.meeting_todos_edit_hint),
                value = text,
                onValueChange = { text = it },
                enabled = !busy,
                singleLine = false,
                minLines = 2,
                maxLines = 6,
            )
        },
        buttons = {
            cancel(onClick = { if (!busy) onDismiss() }) {
                FloeText(
                    stringResource(R.string.meeting_ui_cancel),
                    style = Floe.typography.bodyEmphasized,
                    color = Floe.colors.accent,
                )
            }
            default(onClick = { if (canSave) onSave(text.trim()) }) {
                FloeText(
                    stringResource(com.floe.android.feature.calendar.R.string.calendar_save),
                    style = Floe.typography.bodyEmphasized,
                    color = if (canSave) Floe.colors.accent else Floe.colors.tertiaryLabel,
                )
            }
        },
    )
}

@Composable
private fun MeetingTodoFollowupSheet(
    item: MeetingTodoItem,
    meetingTitle: String,
    busy: Boolean,
    onPickTime: (currentMillis: Long, onPicked: (Long) -> Unit) -> Unit,
    onDismiss: () -> Unit,
    onSubmit: (title: String, notes: String, dueMillis: Long?, reminderMinutesBefore: Int?) -> Unit,
) {
    val zoneId = ZoneId.systemDefault().id
    val sourceLabel = MeetingTodoRules.sourceLabel(item.source)
    var title by rememberSaveable(item.id) { mutableStateOf(item.reminderTitle ?: item.text) }
    var notes by rememberSaveable(item.id) {
        mutableStateOf(item.reminderNotes ?: listOf(meetingTitle, sourceLabel).filterNotNull().joinToString("\n"))
    }
    var hasDue by rememberSaveable(item.id) { mutableStateOf(item.reminderDueMillis != null) }
    var dueMillis by rememberSaveable(item.id) {
        mutableStateOf(item.reminderDueMillis ?: (System.currentTimeMillis() + 3_600_000L))
    }
    var leadMinutes by rememberSaveable(item.id) { mutableStateOf(item.reminderMinutesBefore ?: 0) }
    var leadMenu by remember { mutableStateOf(false) }
    val editable = !busy && item.reminderPhase != MeetingReminderPhase.UNCONFIRMED &&
        item.reminderPhase != MeetingReminderPhase.PREPARING

    FloePageSheet(
        visible = true,
        onDismiss = { if (!busy) onDismiss() },
        widthFraction = 0.92f,
        heightFraction = 0.88f,
        placement = FloeSheetPlacement.CENTER,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(20.dp)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            FloeText(stringResource(R.string.meeting_todos_followup_title), style = Floe.typography.toolbarTitle)
            FloePlainFormField(
                label = stringResource(R.string.meeting_todos_followup_name),
                value = title,
                onValueChange = { title = it },
                enabled = editable,
                singleLine = false,
                minLines = 1,
                maxLines = 4,
            )
            FloePlainFormField(
                label = stringResource(R.string.meeting_todos_followup_notes),
                value = notes,
                onValueChange = { notes = it },
                enabled = editable,
                singleLine = false,
                minLines = 2,
                maxLines = 5,
            )
            Row(
                modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                FloeText(
                    text = stringResource(R.string.meeting_todos_followup_set_time),
                    style = Floe.typography.body,
                    modifier = Modifier.weight(1f),
                )
                FloeInlineSwitch(
                    checked = hasDue,
                    onCheckedChange = { hasDue = it },
                    description = stringResource(R.string.meeting_todos_followup_set_time),
                    enabled = editable,
                )
            }
            if (hasDue) {
                FloeCapsuleAction(
                    label = formatAgendaDateTime(dueMillis, zoneId),
                    onClick = { onPickTime(dueMillis) { dueMillis = it } },
                    enabled = editable,
                )
                Box {
                    FloeCapsuleAction(
                        label = reminderLeadLabel(leadMinutes),
                        onClick = { leadMenu = true },
                        enabled = editable,
                    )
                    FloeChoiceMenu(
                        expanded = leadMenu,
                        onDismissRequest = { leadMenu = false },
                        options = listOf(0, 5, 15, 30, 60, 1440).map {
                            FloeChoiceOption(it.toString(), reminderLeadLabel(it))
                        },
                        selectedKey = leadMinutes.toString(),
                        onSelect = { key ->
                            leadMenu = false
                            leadMinutes = key.toIntOrNull() ?: 0
                        },
                    )
                }
            }
            FloeText(
                text = stringResource(R.string.meeting_todos_followup_note),
                style = Floe.typography.evidence,
                color = Floe.colors.tertiaryLabel,
            )
            FloePrimaryAction(
                label = stringResource(
                    if (busy) R.string.meeting_todos_saving
                    else if (item.reminderSaved) R.string.meeting_todos_update_reminder
                    else R.string.meeting_todos_create_reminder,
                ),
                onClick = {
                    onSubmit(title.trim(), notes.trim(), if (hasDue) dueMillis else null, if (hasDue) leadMinutes else null)
                },
                enabled = editable && title.isNotBlank(),
                modifier = Modifier.fillMaxWidth(),
            )
            FloeCapsuleAction(
                label = stringResource(R.string.meeting_ui_cancel),
                onClick = onDismiss,
                enabled = !busy,
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
}

@Composable
private fun todoStatusLabel(status: MeetingTodoStatus): String = stringResource(
    when (status) {
        MeetingTodoStatus.OPEN -> R.string.meeting_todos_filter_open
        MeetingTodoStatus.DONE -> R.string.meeting_todos_filter_done
        MeetingTodoStatus.DISMISSED -> R.string.meeting_todos_filter_dismissed
    },
)

@Composable
private fun reminderLeadLabel(minutes: Int): String = when (minutes) {
    0 -> stringResource(com.floe.android.feature.calendar.R.string.calendar_todo_reminder_at_due)
    5 -> stringResource(com.floe.android.feature.calendar.R.string.calendar_todo_reminder_5)
    15 -> stringResource(com.floe.android.feature.calendar.R.string.calendar_todo_reminder_15)
    30 -> stringResource(com.floe.android.feature.calendar.R.string.calendar_todo_reminder_30)
    60 -> stringResource(com.floe.android.feature.calendar.R.string.calendar_todo_reminder_60)
    1440 -> stringResource(com.floe.android.feature.calendar.R.string.calendar_todo_reminder_1440)
    else -> "$minutes min"
}

@Composable
private fun todoErrorText(error: MeetingTodoError): String = stringResource(
    when (error) {
        MeetingTodoError.RUNTIME_NOT_READY -> R.string.meeting_todos_error_runtime
        MeetingTodoError.INVALID_TEXT -> R.string.meeting_todos_error_invalid
        MeetingTodoError.NOT_FOUND -> R.string.meeting_todos_error_not_found
        MeetingTodoError.CONFLICT -> R.string.meeting_todos_error_conflict
        MeetingTodoError.STORE_FAILED -> R.string.meeting_todos_error_store
        MeetingTodoError.UNCONFIRMED_EXISTS -> R.string.meeting_todos_error_unconfirmed
        MeetingTodoError.NOTIFICATIONS_BLOCKED -> R.string.meeting_todos_error_notifications
        MeetingTodoError.REMINDER_FAILED -> R.string.meeting_todos_error_reminder
        MeetingTodoError.REVISION_CONFLICT -> R.string.meeting_todos_error_revision
    },
)
