// SPDX-License-Identifier: MPL-2.0
//
// App-owned per-meeting follow-up controller.
//
// * Reads/writes only the selected meeting's [MeetingTodoStore] partition.
//   Switching meetings increments [selectionEpoch] and clears the visible
//   projection immediately; a late load or reminder receipt from another
//   meeting never publishes into the newly selected meeting.
// * Assistant candidates are saved one by one only on explicit confirmation.
// * Reminders are real C06 todos. A PREPARING record is persisted before the
//   bridge call; an unknown/timed-out outcome becomes UNCONFIRMED and must be
//   checked/reset explicitly before another create is allowed.

package com.floe.android.host.meetingassistant

import com.floe.android.host.calendar.C06CalendarClient
import com.floe.android.host.calendar.C06CalendarClientFailure
import com.floe.android.host.calendar.C06CalendarOwnerRef
import com.floe.android.host.calendar.TodoReminderTransport
import java.time.ZoneId
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal class MeetingTodoController(
    private val store: MeetingTodoStore,
    private val scope: CoroutineScope,
    private val ioDispatcher: CoroutineDispatcher,
    private val owner: () -> C06CalendarOwnerRef?,
    private val client: C06CalendarClient,
    private val reminders: TodoReminderTransport,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val lock = Any()
    private val _state = MutableStateFlow(MeetingTodoState())
    val state: StateFlow<MeetingTodoState> = _state.asStateFlow()

    private var selectionEpoch = 0L
    private var selectedMeetingId: String? = null
    private var latestEntries: List<MeetingAssistantEntry> = emptyList()
    private var latestDetail: com.floe.android.host.meeting.MeetingDetail? = null
    private val deletedMeetingIds = LinkedHashSet<String>()

    fun selectMeeting(
        meetingId: String?,
        entries: List<MeetingAssistantEntry> = emptyList(),
        detail: com.floe.android.host.meeting.MeetingDetail? = null,
    ) {
        val epoch: Long
        synchronized(lock) {
            selectionEpoch += 1
            epoch = selectionEpoch
            selectedMeetingId = meetingId?.takeIf(::isIdentifier)
            latestEntries = entries
            latestDetail = detail?.takeIf { it.id == selectedMeetingId }
            currentDismissedIds = emptySet()
            _state.value = MeetingTodoState(meetingId = selectedMeetingId)
        }
        val target = selectedMeetingId ?: return
        scope.launch {
            val binding = withContext(ioDispatcher) { store.load(target) }
            synchronized(lock) {
                if (selectionEpoch != epoch || selectedMeetingId != target || target in deletedMeetingIds) {
                    return@launch
                }
                currentDismissedIds = binding.dismissedProposalIds
                _state.value = MeetingTodoState(
                    meetingId = target,
                    todos = binding.todos,
                    proposals = computeProposals(target, binding.todos, binding.dismissedProposalIds),
                    unreadable = binding.unreadable,
                )
            }
        }
    }

    /** Keeps parsed proposals in sync with the real durable assistant rows. */
    fun syncAssistantEntries(
        meetingId: String,
        entries: List<MeetingAssistantEntry>,
        detail: com.floe.android.host.meeting.MeetingDetail?,
    ) {
        synchronized(lock) {
            if (selectedMeetingId != meetingId || meetingId in deletedMeetingIds) return
            latestEntries = entries
            latestDetail = detail?.takeIf { it.id == meetingId }
            val current = _state.value
            if (current.meetingId != meetingId) return
            _state.value = current.copy(
                proposals = computeProposals(meetingId, current.todos, currentDismissedIds),
            )
        }
    }

    private var currentDismissedIds: Set<String> = emptySet()

    private fun computeProposals(
        meetingId: String,
        todos: List<MeetingTodoItem>,
        dismissedIds: Set<String>,
    ): List<MeetingTodoProposal> {
        val detail = latestDetail?.takeIf { it.id == meetingId } ?: return emptyList()
        val existingKeys = todos.mapTo(HashSet()) { it.normalizedText }
        return latestEntries
            .asSequence()
            .filter { it.action == MeetingAssistantAction.TODOS }
            .sortedByDescending { it.createdAtMillis }
            .flatMap { MeetingTodoParser.proposalsForEntry(it, detail).asSequence() }
            .filter { it.id !in dismissedIds && it.normalizedText !in existingKeys }
            .distinctBy { it.normalizedText }
            .toList()
    }

    fun confirmProposal(proposalId: String) {
        val (meetingId, proposal) = synchronized(lock) {
            val id = selectedMeetingId ?: return
            if (proposalId in _state.value.busyProposalIds || id in deletedMeetingIds) return
            val candidate = _state.value.proposals.firstOrNull { it.id == proposalId } ?: return
            _state.update { it.copy(busyProposalIds = it.busyProposalIds + proposalId, error = null, notice = null) }
            id to candidate
        }
        scope.launch {
            val saved = withContext(ioDispatcher) { store.saveProposal(meetingId, proposal, clock()) }
            val binding = withContext(ioDispatcher) { store.load(meetingId) }
            synchronized(lock) {
                if (selectedMeetingId != meetingId || meetingId in deletedMeetingIds) return@launch
                currentDismissedIds = binding.dismissedProposalIds
                _state.update {
                    it.copy(
                        todos = binding.todos,
                        proposals = computeProposals(meetingId, binding.todos, binding.dismissedProposalIds),
                        busyProposalIds = it.busyProposalIds - proposalId,
                        error = if (saved == null) MeetingTodoError.STORE_FAILED else null,
                        notice = if (saved != null) MeetingTodoNotice.PROPOSAL_SAVED else null,
                    )
                }
            }
        }
    }

    fun dismissProposal(proposalId: String) {
        val meetingId = synchronized(lock) {
            val id = selectedMeetingId ?: return
            if (id in deletedMeetingIds) return
            _state.update {
                it.copy(
                    proposals = it.proposals.filterNot { p -> p.id == proposalId },
                    error = null,
                    notice = null,
                )
            }
            id
        }
        scope.launch {
            withContext(ioDispatcher) { store.dismissProposal(meetingId, proposalId) }
        }
    }

    fun addTodo(text: String, source: MeetingTodoSource) {
        val cleaned = MeetingTodoRules.boundedText(text) ?: run {
            _state.update { it.copy(error = MeetingTodoError.INVALID_TEXT, notice = null) }
            return
        }
        val meetingId = synchronized(lock) {
            val id = selectedMeetingId ?: return
            if (id in deletedMeetingIds) return
            id
        }
        scope.launch {
            val created = withContext(ioDispatcher) { store.addUserTodo(meetingId, cleaned, source, clock()) }
            val binding = withContext(ioDispatcher) { store.load(meetingId) }
            synchronized(lock) {
                if (selectedMeetingId != meetingId || meetingId in deletedMeetingIds) return@launch
                currentDismissedIds = binding.dismissedProposalIds
                _state.update {
                    it.copy(
                        todos = binding.todos,
                        proposals = computeProposals(meetingId, binding.todos, binding.dismissedProposalIds),
                        error = if (created == null) MeetingTodoError.STORE_FAILED else null,
                        notice = if (created != null) MeetingTodoNotice.TODO_SAVED else null,
                    )
                }
            }
        }
    }

    fun setTodoStatus(todoId: String, status: MeetingTodoStatus) {
        val (meetingId, item) = beginTodoAction(todoId) ?: return
        scope.launch {
            try {
                val updated = withContext(ioDispatcher) {
                    store.updateTodo(meetingId, todoId, item.updatedAtMillis) { current ->
                        current.applyUserEdit(newStatus = status, atMillis = clock())
                    }
                }
                if (updated == null) {
                    publishError(meetingId, todoId, MeetingTodoError.CONFLICT)
                    return@launch
                }
                // Keep the real C06 reminder in sync: completing or dismissing
                // a meeting to-do completes its linked C06 todo so no stale
                // alarm fires; reopening re-arms it when still in the future.
                val activeOwner = owner()
                val c06Id = updated.c06TodoId
                if (activeOwner != null && c06Id != null) {
                    val shouldComplete = status != MeetingTodoStatus.OPEN
                    runCatching {
                        setC06Completed(activeOwner, c06Id, shouldComplete)
                    }.onSuccess { newRevision ->
                        if (newRevision != null) {
                            withContext(ioDispatcher) {
                                store.updateTodo(meetingId, todoId, updated.updatedAtMillis) { current ->
                                    current.copy(c06TodoRevision = newRevision)
                                }
                            }
                        }
                    }
                }
                reloadIfSelected(meetingId)
            } finally {
                endTodoAction(meetingId, todoId)
            }
        }
    }

    fun updateTodoText(todoId: String, newText: String) {
        val cleaned = MeetingTodoRules.boundedText(newText) ?: run {
            _state.update { it.copy(error = MeetingTodoError.INVALID_TEXT, notice = null) }
            return
        }
        val (meetingId, item) = beginTodoAction(todoId) ?: return
        scope.launch {
            try {
                val updated = withContext(ioDispatcher) {
                    store.updateTodo(meetingId, todoId, item.updatedAtMillis) { current ->
                        current.applyUserEdit(newText = cleaned, atMillis = clock())
                    }
                }
                if (updated == null) {
                    publishError(meetingId, todoId, MeetingTodoError.CONFLICT)
                    return@launch
                }
                val activeOwner = owner()
                val c06Id = updated.c06TodoId
                if (activeOwner != null && c06Id != null && updated.reminderSaved) {
                    runCatching {
                        val remote = client.todoGet(activeOwner, c06Id)
                        val mutation = client.todoSave(
                            owner = activeOwner,
                            action = "update",
                            id = remote.id,
                            expectedRevision = remote.revision,
                            title = cleaned,
                            notes = remote.notes,
                            dueAtMillis = remote.dueAtMillis,
                            allDay = remote.allDay,
                            timeZone = remote.dueTimeZone,
                            recurrence = remote.recurrence,
                            recurrenceInterval = remote.recurrenceInterval,
                            recurrenceUntilMillis = remote.recurrenceUntilMillis,
                            reminderMinutesBefore = remote.reminderMinutesBefore,
                        )
                        withContext(ioDispatcher) {
                            store.updateTodo(meetingId, todoId, updated.updatedAtMillis) { current ->
                                current.copy(c06TodoRevision = mutation.todo.revision)
                            }
                        }
                    }
                }
                reloadIfSelected(meetingId, MeetingTodoNotice.TODO_SAVED)
            } finally {
                endTodoAction(meetingId, todoId)
            }
        }
    }

    // ------------------------------------------------------------- reminders

    fun saveReminder(
        todoId: String,
        title: String,
        notes: String,
        dueMillis: Long?,
        reminderMinutesBefore: Int?,
    ) {
        val cleanedTitle = title.trim()
        if (cleanedTitle.isEmpty() || cleanedTitle.toByteArray(Charsets.UTF_8).size > 512 ||
            (reminderMinutesBefore != null && dueMillis == null)
        ) {
            _state.update { it.copy(error = MeetingTodoError.INVALID_TEXT, notice = null) }
            return
        }
        val (meetingId, item) = beginTodoAction(todoId) ?: return
        if (item.reminderPhase == MeetingReminderPhase.SAVED ||
            item.reminderPhase == MeetingReminderPhase.UNCONFIRMED ||
            item.reminderPhase == MeetingReminderPhase.PREPARING
        ) {
            endTodoAction(meetingId, todoId)
            _state.update { it.copy(error = MeetingTodoError.UNCONFIRMED_EXISTS) }
            return
        }
        scope.launch {
            try {
                val preparing = withContext(ioDispatcher) {
                    store.updateTodo(meetingId, todoId, item.updatedAtMillis) { current ->
                        current.copy(
                            reminderPhase = MeetingReminderPhase.PREPARING,
                            reminderTitle = cleanedTitle,
                            reminderNotes = notes,
                            reminderDueMillis = dueMillis,
                            reminderMinutesBefore = reminderMinutesBefore,
                            updatedAtMillis = clock(),
                        )
                    }
                }
                if (preparing == null) {
                    publishError(meetingId, todoId, MeetingTodoError.CONFLICT)
                    return@launch
                }
                val activeOwner = owner()
                if (activeOwner == null) {
                    markReminderPhase(meetingId, todoId, preparing.updatedAtMillis, MeetingReminderPhase.FAILED)
                    publishError(meetingId, todoId, MeetingTodoError.RUNTIME_NOT_READY)
                    return@launch
                }
                try {
                    val result = client.todoSave(
                        owner = activeOwner,
                        action = "create",
                        id = null,
                        expectedRevision = null,
                        title = cleanedTitle,
                        notes = notes,
                        dueAtMillis = dueMillis,
                        allDay = false,
                        timeZone = ZoneId.systemDefault().id,
                        recurrence = "none",
                        recurrenceInterval = 1,
                        recurrenceUntilMillis = null,
                        reminderMinutesBefore = reminderMinutesBefore,
                    )
                    if (result.todo.completed ||
                        (dueMillis != null && !sameSecond(result.todo.dueAtMillis, dueMillis))
                    ) {
                        markReminderPhase(
                            meetingId,
                            todoId,
                            preparing.updatedAtMillis,
                            MeetingReminderPhase.UNCONFIRMED,
                        )
                        publishError(meetingId, todoId, MeetingTodoError.UNCONFIRMED_EXISTS)
                        return@launch
                    }
                    persistReminderReceipt(
                        meetingId = meetingId,
                        todoId = todoId,
                        expectedUpdatedAt = preparing.updatedAtMillis,
                        phase = MeetingReminderPhase.SAVED,
                        c06TodoId = result.todo.id,
                        c06TodoRevision = result.todo.revision,
                        receipt = result.todo,
                        dueMillis = result.todo.dueAtMillis,
                        reminderMinutesBefore = reminderMinutesBefore,
                        reminderState = result.reminderState,
                    )
                    reloadIfSelected(
                        meetingId,
                        notice = when (result.reminderState) {
                            "scheduled" -> MeetingTodoNotice.REMINDER_SAVED
                            "inexact" -> MeetingTodoNotice.REMINDER_INEXACT
                            else -> null
                        },
                        error = when (result.reminderState) {
                            "notificationsBlocked" -> MeetingTodoError.NOTIFICATIONS_BLOCKED
                            "armFailed", "exactUnavailable" -> MeetingTodoError.REMINDER_FAILED
                            else -> null
                        },
                    )
                } catch (failure: C06CalendarClientFailure) {
                    val uncertain = failure.code in setOf("mutationUnknown", "timedOut", "coreUnavailable", "invalidResponse")
                    markReminderPhase(
                        meetingId,
                        todoId,
                        preparing.updatedAtMillis,
                        if (uncertain) MeetingReminderPhase.UNCONFIRMED else MeetingReminderPhase.FAILED,
                    )
                    publishError(
                        meetingId,
                        todoId,
                        if (uncertain) MeetingTodoError.UNCONFIRMED_EXISTS else MeetingTodoError.REMINDER_FAILED,
                    )
                }
            } finally {
                endTodoAction(meetingId, todoId)
            }
        }
    }

    fun updateReminder(
        todoId: String,
        title: String,
        notes: String,
        dueMillis: Long?,
        reminderMinutesBefore: Int?,
    ) {
        val cleanedTitle = title.trim()
        if (cleanedTitle.isEmpty() || (reminderMinutesBefore != null && dueMillis == null)) {
            _state.update { it.copy(error = MeetingTodoError.INVALID_TEXT, notice = null) }
            return
        }
        val (meetingId, item) = beginTodoAction(todoId) ?: return
        val c06Id = item.c06TodoId
        if (item.reminderPhase != MeetingReminderPhase.SAVED || c06Id == null) {
            endTodoAction(meetingId, todoId)
            _state.update { it.copy(error = MeetingTodoError.NOT_FOUND) }
            return
        }
        scope.launch {
            try {
                val activeOwner = owner()
                if (activeOwner == null) {
                    publishError(meetingId, todoId, MeetingTodoError.RUNTIME_NOT_READY)
                    return@launch
                }
                val remote = try {
                    client.todoGet(activeOwner, c06Id)
                } catch (failure: C06CalendarClientFailure) {
                    publishError(
                        meetingId,
                        todoId,
                        if (failure.code == "notFound") MeetingTodoError.NOT_FOUND else MeetingTodoError.REMINDER_FAILED,
                    )
                    return@launch
                }
                val result = try {
                    client.todoSave(
                        owner = activeOwner,
                        action = "update",
                        id = remote.id,
                        expectedRevision = remote.revision,
                        title = cleanedTitle,
                        notes = notes,
                        dueAtMillis = dueMillis,
                        allDay = false,
                        timeZone = ZoneId.systemDefault().id,
                        recurrence = "none",
                        recurrenceInterval = 1,
                        recurrenceUntilMillis = null,
                        reminderMinutesBefore = reminderMinutesBefore,
                    )
                } catch (failure: C06CalendarClientFailure) {
                    if (failure.code == "revisionConflict") {
                        publishError(meetingId, todoId, MeetingTodoError.REVISION_CONFLICT)
                        return@launch
                    }
                    throw failure
                }
                persistReminderReceipt(
                    meetingId = meetingId,
                    todoId = todoId,
                    expectedUpdatedAt = item.updatedAtMillis,
                    phase = MeetingReminderPhase.SAVED,
                    c06TodoId = result.todo.id,
                    c06TodoRevision = result.todo.revision,
                    receipt = result.todo,
                    dueMillis = result.todo.dueAtMillis,
                    reminderMinutesBefore = reminderMinutesBefore,
                    reminderState = result.reminderState,
                )
                reloadIfSelected(
                    meetingId,
                    notice = when (result.reminderState) {
                        "scheduled" -> MeetingTodoNotice.REMINDER_SAVED
                        "inexact" -> MeetingTodoNotice.REMINDER_INEXACT
                        else -> null
                    },
                    error = when (result.reminderState) {
                        "notificationsBlocked" -> MeetingTodoError.NOTIFICATIONS_BLOCKED
                        "armFailed", "exactUnavailable" -> MeetingTodoError.REMINDER_FAILED
                        else -> null
                    },
                )
            } catch (_: C06CalendarClientFailure) {
                publishError(meetingId, todoId, MeetingTodoError.REMINDER_FAILED)
            } finally {
                endTodoAction(meetingId, todoId)
            }
        }
    }

    fun removeReminder(todoId: String) {
        val (meetingId, item) = beginTodoAction(todoId) ?: return
        val c06Id = item.c06TodoId
        if (c06Id == null) {
            endTodoAction(meetingId, todoId)
            return
        }
        scope.launch {
            try {
                val activeOwner = owner()
                if (activeOwner == null) {
                    publishError(meetingId, todoId, MeetingTodoError.RUNTIME_NOT_READY)
                    return@launch
                }
                runCatching { client.todoDelete(activeOwner, c06Id, item.c06TodoRevision ?: 1) }
                reminders.disarm(c06Id)
                withContext(ioDispatcher) {
                    store.updateTodo(meetingId, todoId, item.updatedAtMillis) { current ->
                        current.copy(
                            c06TodoId = null,
                            c06TodoRevision = null,
                            reminderPhase = null,
                            reminderNotes = null,
                            reminderTitle = null,
                            reminderDueMillis = null,
                            reminderMinutesBefore = null,
                            reminderState = null,
                            updatedAtMillis = clock(),
                        )
                    }
                }
                reloadIfSelected(meetingId)
            } finally {
                endTodoAction(meetingId, todoId)
            }
        }
    }

    /**
     * Explicit user action after checking the Todos list for an UNCONFIRMED
     * reminder: links a unique exact match, or clears the marker only when no
     * matching C06 todo exists. Never creates a todo itself.
     */
    fun confirmUnconfirmedMissing(todoId: String) {
        val (meetingId, item) = beginTodoAction(todoId) ?: return
        if (item.reminderPhase != MeetingReminderPhase.UNCONFIRMED) {
            endTodoAction(meetingId, todoId)
            return
        }
        scope.launch {
            try {
                val activeOwner = owner()
                if (activeOwner == null) {
                    publishError(meetingId, todoId, MeetingTodoError.RUNTIME_NOT_READY)
                    return@launch
                }
                val matches = ArrayList<com.floe.android.host.calendar.TodoRecordUi>()
                var offset = 0
                while (offset < 500) {
                    val (rows, total) = client.todoList(activeOwner, includeCompleted = false, limit = 100, offset = offset)
                    rows.forEach { row ->
                        if (row.title == (item.reminderTitle ?: item.text) && !row.completed && !row.allDay &&
                            row.reminderMinutesBefore == item.reminderMinutesBefore &&
                            sameSecond(row.dueAtMillis, item.reminderDueMillis)
                        ) {
                            matches.add(row)
                        }
                    }
                    offset += rows.size
                    if (offset >= total) break
                    if (rows.isEmpty() || offset >= 500) {
                        publishError(meetingId, todoId, MeetingTodoError.UNCONFIRMED_EXISTS)
                        return@launch
                    }
                }
                when (matches.size) {
                    1 -> {
                        val match = matches.single()
                        persistReminderReceipt(
                            meetingId = meetingId,
                            todoId = todoId,
                            expectedUpdatedAt = item.updatedAtMillis,
                            phase = MeetingReminderPhase.SAVED,
                            c06TodoId = match.id,
                            c06TodoRevision = match.revision,
                            receipt = match,
                            dueMillis = match.dueAtMillis,
                            reminderMinutesBefore = match.reminderMinutesBefore,
                            reminderState = null, // A matching row does not prove notification delivery.
                        )
                    }
                    0 -> withContext(ioDispatcher) {
                        store.updateTodo(meetingId, todoId, item.updatedAtMillis) { current ->
                            current.copy(reminderPhase = null, updatedAtMillis = clock())
                        }
                    }
                    else -> {
                        publishError(meetingId, todoId, MeetingTodoError.CONFLICT)
                        return@launch
                    }
                }
                reloadIfSelected(meetingId)
            } catch (_: C06CalendarClientFailure) {
                publishError(meetingId, todoId, MeetingTodoError.REMINDER_FAILED)
            } finally {
                endTodoAction(meetingId, todoId)
            }
        }
    }

    suspend fun onMeetingDeleted(meetingId: String): Boolean {
        if (!isIdentifier(meetingId)) return true
        synchronized(lock) {
            deletedMeetingIds.add(meetingId)
            while (deletedMeetingIds.size > 512) deletedMeetingIds.remove(deletedMeetingIds.first())
            if (selectedMeetingId == meetingId) {
                selectionEpoch += 1
                _state.value = MeetingTodoState(meetingId = meetingId)
            }
        }
        return withContext(ioDispatcher) { store.clearMeeting(meetingId) }
    }

    fun clearError() {
        _state.update { it.copy(error = null, notice = null) }
    }

    // ------------------------------------------------------------- internals

    private fun sameSecond(lhs: Long?, rhs: Long?): Boolean {
        if (lhs == null || rhs == null) return lhs == rhs
        return Math.floorDiv(lhs, 1_000L) == Math.floorDiv(rhs, 1_000L)
    }

    private fun beginTodoAction(todoId: String): Pair<String, MeetingTodoItem>? = synchronized(lock) {
        val meetingId = selectedMeetingId ?: return null
        if (meetingId in deletedMeetingIds || todoId in _state.value.busyTodoIds) return null
        val item = _state.value.todos.firstOrNull { it.id == todoId && it.meetingId == meetingId } ?: return null
        _state.update {
            it.copy(busyTodoIds = it.busyTodoIds + todoId, error = null, notice = null)
        }
        meetingId to item
    }

    private fun endTodoAction(meetingId: String, todoId: String) {
        synchronized(lock) {
            if (selectedMeetingId != meetingId) return
            _state.update { it.copy(busyTodoIds = it.busyTodoIds - todoId) }
        }
    }

    private suspend fun reloadIfSelected(
        meetingId: String,
        notice: MeetingTodoNotice? = null,
        error: MeetingTodoError? = null,
    ) {
        val binding = withContext(ioDispatcher) { store.load(meetingId) }
        synchronized(lock) {
            if (selectedMeetingId != meetingId || meetingId in deletedMeetingIds) return
            currentDismissedIds = binding.dismissedProposalIds
            _state.update {
                it.copy(
                    todos = binding.todos,
                    proposals = computeProposals(meetingId, binding.todos, binding.dismissedProposalIds),
                    unreadable = binding.unreadable,
                    notice = notice,
                    error = error,
                )
            }
        }
    }

    private fun publishError(meetingId: String, todoId: String, error: MeetingTodoError) {
        synchronized(lock) {
            if (selectedMeetingId != meetingId || meetingId in deletedMeetingIds) return
            _state.update { it.copy(error = error, notice = null) }
        }
    }

    private suspend fun markReminderPhase(
        meetingId: String,
        todoId: String,
        expectedUpdatedAt: Long,
        phase: MeetingReminderPhase,
    ) {
        withContext(ioDispatcher) {
            store.updateTodo(meetingId, todoId, expectedUpdatedAt) { current ->
                if (current.reminderPhase == MeetingReminderPhase.PREPARING ||
                    current.reminderPhase == MeetingReminderPhase.UNCONFIRMED
                ) {
                    current.copy(reminderPhase = phase, updatedAtMillis = clock())
                } else {
                    current
                }
            }
        }
        reloadIfSelected(meetingId)
    }

    private suspend fun persistReminderReceipt(
        meetingId: String,
        todoId: String,
        expectedUpdatedAt: Long,
        phase: MeetingReminderPhase,
        c06TodoId: String,
        c06TodoRevision: Int,
        receipt: com.floe.android.host.calendar.TodoRecordUi,
        dueMillis: Long?,
        reminderMinutesBefore: Int?,
        reminderState: String?,
    ) {
        withContext(ioDispatcher) {
            store.updateTodo(meetingId, todoId, expectedUpdatedAt) { current ->
                current.copy(
                    reminderPhase = phase,
                    c06TodoId = c06TodoId,
                    c06TodoRevision = c06TodoRevision,
                    reminderTitle = receipt.title,
                    reminderNotes = receipt.notes,
                    reminderDueMillis = dueMillis,
                    reminderMinutesBefore = reminderMinutesBefore,
                    reminderState = reminderState,
                    updatedAtMillis = clock(),
                )
            }
        }
    }

    private suspend fun setC06Completed(
        activeOwner: C06CalendarOwnerRef,
        c06Id: String,
        completed: Boolean,
    ): Int? {
        val current = try {
            client.todoGet(activeOwner, c06Id)
        } catch (_: C06CalendarClientFailure) {
            return null
        }
        if (current.completed == completed) {
            if (completed) reminders.disarm(c06Id)
            return current.revision
        }
        val result = client.todoComplete(activeOwner, c06Id, current.revision, completed)
        if (completed) reminders.disarm(c06Id)
        return result.todo.revision
    }
}
