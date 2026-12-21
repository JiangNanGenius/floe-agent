// SPDX-License-Identifier: MPL-2.0
//
// Compose surface for the Android AssistantAgendaPlanner.
//
// Used in both the existing Calendar destination and the Meeting detail so
// today's conflicts, the local one-hour slot and half-completed event +
// reminder pairs are reachable without adding any global menu. Reading the
// calendar never requests write access; write access is requested only when
// the user confirms a schedule/reminder write.

package com.floe.android.host.calendar

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.floe.android.R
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
import com.floe.android.design.FloePlainFormField
import com.floe.android.design.FloeSettingsSectionCard
import com.floe.android.design.FloeStatusLine
import com.floe.android.design.FloeText
import com.floe.android.feature.calendar.CalendarPermissionState
import com.floe.android.feature.calendar.CalendarScreenState
import io.github.robinpcrd.cupertino.CupertinoAlertDialog
import io.github.robinpcrd.cupertino.cancel
import io.github.robinpcrd.cupertino.default
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

@Composable
internal fun AssistantAgendaSection(
    agenda: AssistantAgendaSnapshot,
    calendarState: CalendarScreenState,
    onRefresh: () -> Unit,
    onRequestReadPermission: () -> Unit,
    onRequestWritePermission: () -> Unit,
    onOpenNotificationSettings: () -> Unit,
    onSchedule: (title: String, startMillis: Long, calendarID: Long?) -> Unit,
    onResume: (planID: String) -> Unit,
    onDelay: (planID: String) -> Unit,
    onConfirmNotCreated: (planID: String) -> Unit,
    onDismissIssue: () -> Unit,
    onPickStartTime: (currentMillis: Long, onPicked: (Long) -> Unit) -> Unit,
    modifier: Modifier = Modifier,
    showTodayEvents: Boolean = true,
) {
    var scheduleSlot by rememberSaveable { mutableStateOf<Long?>(null) }
    var confirmResetID by rememberSaveable { mutableStateOf<String?>(null) }
    val zoneId = ZoneId.systemDefault().id

    FloeSettingsSectionCard(
        title = stringResource(R.string.agenda_section_title),
        modifier = modifier,
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            when {
                !calendarState.providerAvailable -> FloeStatusLine(
                    icon = FloeIcons.InfoCircle,
                    text = stringResource(R.string.agenda_provider_absent),
                    color = Floe.colors.secondaryLabel,
                )
                calendarState.readPermission != CalendarPermissionState.GRANTED -> {
                    FloeText(
                        text = stringResource(R.string.agenda_read_permission_body),
                        style = Floe.typography.metadata,
                        color = Floe.colors.secondaryLabel,
                    )
                    FloeCapsuleAction(
                        label = stringResource(com.floe.android.feature.calendar.R.string.calendar_allow),
                        onClick = onRequestReadPermission,
                    )
                }
                else -> {
                    if (showTodayEvents) {
                        if (agenda.todayItems.isEmpty()) {
                            FloeText(
                                text = stringResource(R.string.agenda_today_empty),
                                style = Floe.typography.metadata,
                                color = Floe.colors.secondaryLabel,
                            )
                        } else {
                            agenda.todayItems.take(MAX_VISIBLE_TODAY).forEach { item ->
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    FloeText(
                                        text = formatAgendaTime(item.startMillis, zoneId),
                                        style = Floe.typography.metadata,
                                        color = Floe.colors.secondaryLabel,
                                        modifier = Modifier.width(46.dp),
                                    )
                                    FloeText(
                                        text = item.title,
                                        style = Floe.typography.body,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    if (item.id in agenda.conflicts) {
                                        FloeBadgePill(
                                            text = stringResource(R.string.agenda_conflict_badge),
                                            tone = FloeBadgeTone.PENDING,
                                        )
                                    }
                                }
                            }
                            if (agenda.todayItems.size > MAX_VISIBLE_TODAY) {
                                FloeText(
                                    text = stringResource(
                                        R.string.agenda_more_today,
                                        agenda.todayItems.size - MAX_VISIBLE_TODAY,
                                    ),
                                    style = Floe.typography.evidence,
                                    color = Floe.colors.tertiaryLabel,
                                )
                            }
                        }
                    }

                    val slot = agenda.freeSlotMillis
                    if (slot != null) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            FloeText(
                                text = stringResource(
                                    R.string.agenda_free_slot,
                                    formatAgendaTime(slot, zoneId),
                                    formatAgendaTime(slot + AGENDA_HOUR_MILLIS, zoneId),
                                ),
                                style = Floe.typography.metadata,
                                color = Floe.colors.label,
                                modifier = Modifier.weight(1f),
                            )
                            FloeCapsuleAction(
                                label = stringResource(R.string.agenda_schedule_hour),
                                onClick = { scheduleSlot = slot },
                                enabled = !agenda.busy,
                            )
                        }
                    } else {
                        FloeText(
                            text = stringResource(R.string.agenda_no_free_slot),
                            style = Floe.typography.metadata,
                            color = Floe.colors.secondaryLabel,
                        )
                    }
                }
            }

            if (agenda.entries.isNotEmpty()) {
                FloeDivider()
                agenda.entries.forEach { plan ->
                    AgendaPlanRow(
                        plan = plan,
                        busy = agenda.busy,
                        zoneId = zoneId,
                        onResume = { onResume(plan.id) },
                        onDelay = { onDelay(plan.id) },
                        onConfirmReset = { confirmResetID = plan.id },
                        onOpenNotificationSettings = onOpenNotificationSettings,
                    )
                }
            }

            agenda.calendarError?.let { code ->
                FloeStatusLine(
                    icon = FloeIcons.WarningTriangle,
                    text = stringResource(R.string.agenda_calendar_read_failed),
                    color = Floe.colors.pending,
                )
                FloeCapsuleAction(
                    label = stringResource(R.string.meeting_ui_retry),
                    onClick = onRefresh,
                )
            }

            agenda.issue?.let { issue ->
                FloeStatusLine(
                    icon = if (issue == AssistantAgendaErrorCode.NOTIFICATIONS_BLOCKED) {
                        FloeIcons.InfoCircle
                    } else {
                        FloeIcons.WarningTriangle
                    },
                    text = agendaIssueText(issue),
                    color = if (issue == AssistantAgendaErrorCode.NOTIFICATIONS_BLOCKED) {
                        Floe.colors.pending
                    } else {
                        Floe.colors.destructive
                    },
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (issue == AssistantAgendaErrorCode.NOTIFICATIONS_BLOCKED) {
                        FloeCapsuleAction(
                            label = stringResource(com.floe.android.feature.calendar.R.string.calendar_enable_notifications),
                            onClick = onOpenNotificationSettings,
                        )
                    }
                    FloeCapsuleAction(
                        label = stringResource(R.string.agenda_dismiss),
                        onClick = onDismissIssue,
                    )
                }
            }
            if (agenda.busy) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    val working = stringResource(R.string.agenda_working)
                    FloeActivityIndicator(description = working)
                    FloeText(working, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                }
            }
            FloeText(
                text = stringResource(R.string.agenda_privacy_note),
                style = Floe.typography.evidence,
                color = Floe.colors.tertiaryLabel,
            )
        }
    }

    scheduleSlot?.let { initialStart ->
        AgendaScheduleDialog(
            initialStartMillis = initialStart,
            calendarState = calendarState,
            busy = agenda.busy,
            onPickStartTime = onPickStartTime,
            onRequestWritePermission = onRequestWritePermission,
            onDismiss = { scheduleSlot = null },
            onConfirm = { title, start, calendarID ->
                scheduleSlot = null
                onSchedule(title, start, calendarID)
            },
        )
    }

    confirmResetID?.let { planID ->
        FloeConfirmDialog(
            title = stringResource(R.string.agenda_reset_title),
            message = stringResource(R.string.agenda_reset_body),
            confirmLabel = stringResource(R.string.agenda_reset_confirm),
            dismissLabel = stringResource(R.string.meeting_ui_cancel),
            onConfirm = {
                confirmResetID = null
                onConfirmNotCreated(planID)
            },
            onDismiss = { confirmResetID = null },
        )
    }
}

@Composable
private fun AgendaPlanRow(
    plan: AssistantAppointment,
    busy: Boolean,
    zoneId: String,
    onResume: () -> Unit,
    onDelay: () -> Unit,
    onConfirmReset: () -> Unit,
    onOpenNotificationSettings: () -> Unit,
) {
    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        FloeText(plan.title, style = Floe.typography.bodyEmphasized, maxLines = 2, overflow = TextOverflow.Ellipsis)
        FloeText(
            text = stringResource(
                R.string.agenda_plan_range,
                formatAgendaDateTime(plan.startMillis, zoneId),
                formatAgendaTime(plan.endMillis, zoneId),
            ),
            style = Floe.typography.metadata,
            color = Floe.colors.secondaryLabel,
        )
        when (plan.step) {
            AppointmentStep.DONE -> {
                when (plan.reminderState) {
                    "notificationsBlocked" -> FloeStatusLine(
                        icon = FloeIcons.InfoCircle,
                        text = stringResource(R.string.agenda_done_notifications_off),
                        color = Floe.colors.pending,
                    )
                    "inexact" -> FloeStatusLine(
                        icon = FloeIcons.Clock,
                        text = stringResource(R.string.agenda_done_inexact),
                        color = Floe.colors.secondaryLabel,
                    )
                    else -> FloeStatusLine(
                        icon = FloeIcons.CheckCircle,
                        text = stringResource(R.string.agenda_done_verified),
                        color = Floe.colors.success,
                    )
                }
                Row(
                    modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    if (plan.reminderState == "notificationsBlocked") {
                        FloeCapsuleAction(
                            label = stringResource(com.floe.android.feature.calendar.R.string.calendar_enable_notifications),
                            onClick = onOpenNotificationSettings,
                        )
                    }
                    FloeCapsuleAction(
                        label = stringResource(R.string.agenda_delay_hour),
                        onClick = onDelay,
                        enabled = !busy && plan.dueMillis > System.currentTimeMillis(),
                    )
                }
            }
            AppointmentStep.REMINDER -> {
                FloeStatusLine(
                    icon = FloeIcons.InfoCircle,
                    text = stringResource(R.string.agenda_step_reminder),
                    color = Floe.colors.pending,
                )
                FloeCapsuleAction(
                    label = stringResource(R.string.agenda_finish_reminder),
                    onClick = onResume,
                    enabled = !busy,
                )
            }
            AppointmentStep.WRITING_EVENT, AppointmentStep.WRITING_REMINDER -> {
                FloeStatusLine(
                    icon = FloeIcons.WarningTriangle,
                    text = stringResource(
                        if (plan.needsReview) R.string.agenda_needs_review else R.string.agenda_check_system,
                    ),
                    color = Floe.colors.pending,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (!plan.needsReview) {
                        FloeCapsuleAction(
                            label = stringResource(R.string.agenda_reconcile_resume),
                            onClick = onResume,
                            enabled = !busy,
                        )
                    } else if ((plan.step == AppointmentStep.WRITING_EVENT && plan.eventID == null) ||
                        (plan.step == AppointmentStep.WRITING_REMINDER && plan.todoID == null)
                    ) {
                        FloeCapsuleAction(
                            label = stringResource(R.string.agenda_checked_missing),
                            onClick = onConfirmReset,
                            enabled = !busy,
                        )
                    } else {
                        FloeCapsuleAction(
                            label = stringResource(R.string.agenda_reconcile_resume),
                            onClick = onResume,
                            enabled = !busy,
                        )
                    }
                }
            }
            AppointmentStep.EVENT -> {
                FloeStatusLine(
                    icon = FloeIcons.Clock,
                    text = stringResource(
                        if (plan.previousStartMillis != null) R.string.agenda_ready_delay else R.string.agenda_ready_create,
                    ),
                    color = Floe.colors.secondaryLabel,
                )
                FloeCapsuleAction(
                    label = stringResource(
                        if (plan.previousStartMillis != null) R.string.agenda_retry_delay else R.string.agenda_retry_create,
                    ),
                    onClick = onResume,
                    enabled = !busy,
                )
            }
        }
    }
}

@Composable
private fun AgendaScheduleDialog(
    initialStartMillis: Long,
    calendarState: CalendarScreenState,
    busy: Boolean,
    onPickStartTime: (currentMillis: Long, onPicked: (Long) -> Unit) -> Unit,
    onRequestWritePermission: () -> Unit,
    onDismiss: () -> Unit,
    onConfirm: (String, Long, Long?) -> Unit,
) {
    var title by rememberSaveable { mutableStateOf("") }
    var startMillis by rememberSaveable { mutableStateOf(initialStartMillis) }
    var calendarID by rememberSaveable {
        mutableStateOf(calendarState.selectedCalendar?.takeIf { it.writable }?.id)
    }
    var calendarMenu by remember { mutableStateOf(false) }
    val zoneId = ZoneId.systemDefault().id
    val canSave = !busy && title.isNotBlank() && calendarState.hasWriteAccess && calendarID != null

    CupertinoAlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { FloeText(stringResource(R.string.agenda_dialog_title), style = Floe.typography.section) },
        message = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                FloePlainFormField(
                    label = stringResource(R.string.agenda_event_title_hint),
                    value = title,
                    onValueChange = { title = it },
                    enabled = !busy,
                    singleLine = true,
                )
                FloeText(
                    text = stringResource(
                        R.string.agenda_dialog_range,
                        formatAgendaDateTime(startMillis, zoneId),
                        formatAgendaTime(startMillis + AGENDA_HOUR_MILLIS, zoneId),
                    ),
                    style = Floe.typography.metadata,
                    color = Floe.colors.label,
                )
                FloeCapsuleAction(
                    label = stringResource(R.string.agenda_change_start),
                    onClick = { onPickStartTime(startMillis) { startMillis = it } },
                    enabled = !busy,
                )
                Box {
                    FloeCapsuleAction(
                        label = calendarState.calendars.firstOrNull { it.id == calendarID }?.displayName
                            ?: stringResource(com.floe.android.feature.calendar.R.string.calendar_select_calendar),
                        onClick = { calendarMenu = true },
                        enabled = !busy && calendarState.hasWriteAccess,
                    )
                    FloeChoiceMenu(
                        expanded = calendarMenu,
                        onDismissRequest = { calendarMenu = false },
                        options = calendarState.writableCalendars.map {
                            FloeChoiceOption(it.id.toString(), it.displayName)
                        },
                        selectedKey = calendarID?.toString(),
                        onSelect = { key ->
                            calendarMenu = false
                            calendarID = key.toLongOrNull()
                        },
                    )
                }
                if (!calendarState.hasWriteAccess) {
                    FloeText(
                        text = stringResource(com.floe.android.feature.calendar.R.string.calendar_permission_write_body),
                        style = Floe.typography.metadata,
                        color = Floe.colors.secondaryLabel,
                    )
                    FloeCapsuleAction(
                        label = stringResource(com.floe.android.feature.calendar.R.string.calendar_allow_write),
                        onClick = onRequestWritePermission,
                    )
                } else if (calendarID == null) {
                    FloeText(
                        text = stringResource(com.floe.android.feature.calendar.R.string.calendar_choose_writable),
                        style = Floe.typography.evidence,
                        color = Floe.colors.pending,
                    )
                }
                FloeText(
                    text = stringResource(R.string.agenda_dialog_reminder_note),
                    style = Floe.typography.evidence,
                    color = Floe.colors.tertiaryLabel,
                )
            }
        },
        buttons = {
            cancel(onClick = { if (!busy) onDismiss() }) {
                FloeText(
                    stringResource(R.string.meeting_ui_cancel),
                    style = Floe.typography.bodyEmphasized,
                    color = Floe.colors.accent,
                )
            }
            default(
                onClick = {
                    if (canSave) onConfirm(title.trim(), startMillis, calendarID)
                },
            ) {
                FloeText(
                    stringResource(R.string.agenda_save_pair),
                    style = Floe.typography.bodyEmphasized,
                    color = if (canSave) Floe.colors.accent else Floe.colors.tertiaryLabel,
                )
            }
        },
    )
}

@Composable
private fun agendaIssueText(issue: AssistantAgendaErrorCode): String = stringResource(
    when (issue) {
        AssistantAgendaErrorCode.BUSY -> R.string.agenda_error_busy
        AssistantAgendaErrorCode.PERMISSION_DENIED -> R.string.agenda_error_read_permission
        AssistantAgendaErrorCode.WRITE_PERMISSION_DENIED -> R.string.agenda_error_write_permission
        AssistantAgendaErrorCode.PROVIDER_ABSENT -> R.string.agenda_provider_absent
        AssistantAgendaErrorCode.CALENDAR_REQUIRED -> R.string.agenda_error_calendar
        AssistantAgendaErrorCode.NOTIFICATIONS_BLOCKED -> R.string.agenda_error_notifications
        AssistantAgendaErrorCode.REMINDER_FAILED -> R.string.agenda_error_reminder
        AssistantAgendaErrorCode.INVALID_SELECTION -> R.string.agenda_error_invalid_slot
        AssistantAgendaErrorCode.CONFLICT -> R.string.agenda_error_conflict
        AssistantAgendaErrorCode.ID_CONFLICT -> R.string.agenda_error_id_conflict
        AssistantAgendaErrorCode.EVENT_CHANGED,
        AssistantAgendaErrorCode.TODO_CHANGED,
        -> R.string.agenda_error_changed
        AssistantAgendaErrorCode.UNCERTAIN_OUTCOME,
        AssistantAgendaErrorCode.NEEDS_REVIEW,
        -> R.string.agenda_error_uncertain
        AssistantAgendaErrorCode.RUNTIME_NOT_READY -> R.string.agenda_error_runtime
        AssistantAgendaErrorCode.STORAGE_FAILED -> R.string.agenda_error_storage
        AssistantAgendaErrorCode.PROVIDER_FAILED -> R.string.agenda_error_provider
    },
)

internal fun formatAgendaTime(millis: Long, zoneId: String): String {
    val zone = runCatching { ZoneId.of(zoneId) }.getOrElse { ZoneId.systemDefault() }
    return DateTimeFormatter.ofPattern("HH:mm", Locale.getDefault())
        .format(Instant.ofEpochMilli(millis).atZone(zone))
}

internal fun formatAgendaDateTime(millis: Long, zoneId: String): String {
    val zone = runCatching { ZoneId.of(zoneId) }.getOrElse { ZoneId.systemDefault() }
    return DateTimeFormatter.ofPattern("MMM d HH:mm", Locale.getDefault())
        .format(Instant.ofEpochMilli(millis).atZone(zone))
}

private const val MAX_VISIBLE_TODAY = 5
