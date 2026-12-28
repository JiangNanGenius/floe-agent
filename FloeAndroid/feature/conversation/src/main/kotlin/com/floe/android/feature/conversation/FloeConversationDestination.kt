// SPDX-License-Identifier: MPL-2.0
//
// Root presentation destination for one conversation thread (⇄
// ThreadDetailView.body + stateToolbar + sheet hosts). The host embeds this
// inside the EXISTING stable split-view detail column (the module returns
// feature content with stable chrome/hit targets; it never owns the
// app-level scaffold, nav rail, navigation routes, inspector visibility or
// any backend). Wide (regular) vs compact (phone) adaptation follows the
// iOS idiom: the timeline fills the detail pane exactly like
// ThreadDetailView.threadScroll (LazyVStack leading + padding, NO per-row
// reading cap — Main's 2026-10-19 source-proven correction); chips/attachments
// scroll horizontally; the composer keeps its own separately reviewed centred
// chrome and stays pinned above the IME/safe area via the design-system
// composer insets.
//
// Visual honesty: layout is SOURCE-DERIVED (current Swift composition +
// G01 iPad captures). There are NO conversation-feature iPad captures in
// the ios-reference manifest yet (it is provider-flow evidence); exact
// missing captures are listed in the lane handoff for the next UI
// qualification. This stage therefore does not claim finished visual parity.

package com.floe.android.feature.conversation

import com.floe.android.design.floeAmbient
import com.floe.android.design.dismissComposerImeOnTap

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.collectIsDraggedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.floe.android.design.Floe
import com.floe.android.design.FloeActivityIndicator
import com.floe.android.design.FloeChipMenu
import com.floe.android.design.FloeCircleButton
import com.floe.android.design.CupertinoMenuEntry
import com.floe.android.design.FloeDivider
import com.floe.android.design.FloePlainFormField
import com.floe.android.design.FloeIcons
import com.floe.android.design.FloeLayout
import com.floe.android.design.FloeMaterialLevel
import com.floe.android.design.FloeToolbarIconButton
import com.floe.android.design.LocalFloeMaterial
import com.floe.android.design.floeMaterialSource
import com.floe.android.design.FloePageSheet
import com.floe.android.design.FloePopoverCard
import com.floe.android.design.FloePrimaryAction
import com.floe.android.design.FloeText
import com.floe.android.design.FloeToolbar
import com.floe.android.design.FloeUnavailableView
import com.floe.android.design.IconGlyph

/**
 * The canonical thread destination. The host supplies and retains the
 * [holder] in RAM across configuration changes and publishes immutable
 * [ThreadUiState] projections into it; this composable reads only holder
 * state and calls holder actions (which translate to host effects).
 *
 * [paneGeometry] is the explicit G02 opt-in for a real split-view detail
 * pane. The default `null` keeps the G01/window-based behaviour for component
 * previews and any host that has not measured a pane yet;
 * [FloeConversationPaneHost] supplies the real measured values.
 */
@Composable
fun FloeConversationDestination(
    holder: ConversationFlowHolder,
    modifier: Modifier = Modifier,
    onBack: (() -> Unit)? = null,
    paneGeometry: ConversationPaneGeometry? = null,
    /**
     * Generic App callback for the optional Design action on a PERSISTED
     * private attachment. The feature emits the real conversation/message/
     * attachment identity only; it has no App/design dependency and adds no
     * route. Temporary sessions never receive this action.
     */
    onAttachmentDesign: ((AttachmentDesignRequest) -> Unit)? = null,
    onOpenExecutionTarget: (() -> Unit)? = null,
    statusContent: (@Composable () -> Unit)? = null,
) {
    val state = holder.snapshot.value
    var composerFocused by remember(holder, holder.session) { mutableStateOf(false) }
    // Timeline density follows the ACTUAL pane when the host measured one;
    // a narrow split column inside a wide window must not keep tablet layout
    // just because the window is wide. The window fallback is only evaluated
    // for G01/component hosts that have not measured a pane.
    val isWide = paneGeometry?.let { it.width >= FloeLayout.PersistentTwoColumnMinWidth }
        ?: (LocalConfiguration.current.screenWidthDp.dp >= FloeLayout.PersistentTwoColumnMinWidth)

    Column(modifier = modifier.fillMaxSize().background(Floe.colors.readingSurface)) {
        ThreadTopBar(holder, onBack, onOpenExecutionTarget)
        FloeDivider()
        statusContent?.invoke()
        if (holder.threadSearchVisible) {
            ThreadSearchBar(holder)
        }

        if (state == null) {
            // Honest first-frame loading state (⇄ ProgressView while the
            // view model's load has not produced anything yet).
            Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                FloeActivityIndicator(description = stringResource(R.string.loading_cd))
            }
        } else {
            // ⇄ body order: checklist, intelligence strip, divider,
            // important-files strip, divider, timeline, compaction, error
            // banner, continuation bar, composer.
            state.checklist?.let { ThreadChecklistSection(holder) }
            if (state.plan != null || state.goal != null ||
                state.planAvailabilityRaw == "trimmed" || state.goalAvailabilityRaw == "trimmed"
            ) ThreadIntelligenceSection(holder)
            FloeDivider()
            if (state.importantFiles.isNotEmpty()) {
                ImportantFilesStrip(
                    files = state.importantFiles,
                    // EXACTLY ONE effect per tap: the host's guarded
                    // workspace-file preview, carrying the actual projected
                    // path under the current session identity (never a dummy
                    // message/attachment id, never a placeholder open).
                    onOpenFile = { file -> holder.openImportantFile(file) },
                    onOpenAll = { holder.requestWorkspaceFilesInspector() },
                )
                FloeDivider()
            }
            ThreadTimeline(
                holder = holder,
                composerFocused = composerFocused,
                isWide = isWide,
                modifier = Modifier.weight(1f),
                onAttachmentDesign = if (state.isTemporary) null else onAttachmentDesign,
            )
            BackgroundJobsWaitingBar(holder, isWide = isWide)
            ThreadCompactionStatus(holder)
            ThreadErrorBanner(holder)
            ThreadContinuationBar(holder)
            UserQuestionWaitingBar(holder)
            if (state.isConversationMissing) {
                ConversationMissingPlaceholder()
            } else {
                ConversationComposerSection(
                    holder = holder,
                    onSend = { holder.send() },
                    onFieldFocusChanged = { composerFocused = it },
                    onStop = { holder.cancel() },
                    paneGeometry = paneGeometry,
                    onOpenExecutionTarget = onOpenExecutionTarget,
                )
            }
        }
    }

    // Sheet hosts (same surfaces the iOS view presents over the thread):
    GoalBuilderSheet(holder)
    BackgroundJobsSheet(holder, isWide = isWide)
    PendingInputEditorSheet(holder)
    TemporaryChatAboutSheet(holder)
    ChildRunDetailSheet(holder)
    UsageDetailsPopover(holder)
    UserQuestionSheet(holder)
    // ⇄ ThreadComposerView `.sheet(isPresented: $isFullEditorPresented)`:
    // the expand destination over the SAME retained draft. Back/Done dismiss
    // only; the guarded send runs the holder's canonical send and closes the
    // sheet when the send actually started.
    ComposerFullEditorSheet(holder)
}

/* ---------------------------------- top bar ---------------------------------- */

@Composable
private fun ThreadTopBar(
    holder: ConversationFlowHolder,
    onBack: (() -> Unit)?,
    onOpenExecutionTarget: (() -> Unit)?,
) {
    val state = holder.snapshot.value
    val title = state?.taskTitle?.takeIf { it.isNotEmpty() } ?: stringResource(R.string.thread_title_default)
    var menuExpanded by remember(state?.session) { mutableStateOf(false) }
    FloeToolbar(
        title = title,
        navigation = onBack?.let { back ->
            {
                FloeToolbarIconButton(
                    icon = FloeIcons.ChevronBack,
                    contentDescription = stringResource(R.string.action_back),
                    onClick = back,
                )
            }
        },
        actions = {
            if (state?.isTemporary == true) {
                TemporaryChatBadgeMenu(holder)
            }
            if (state != null) {
                val searchLabel = stringResource(R.string.thread_search_placeholder)
                FloeToolbarIconButton(
                    icon = FloeIcons.Magnifier,
                    contentDescription = searchLabel,
                    onClick = holder::beginThreadSearch,
                )
            }
            // Context usage ring (only when the window is known — never an
            // invented token count).
            val context = state?.contextUsage
            if (context != null && context.contextWindowTokens > 0) {
                val ringCd = stringResource(R.string.usage_view_context)
                Box(
                    modifier = Modifier
                        .heightIn(min = FloeLayout.MinimumTarget)
                        .clickable { holder.openUsageDetails(context) }
                        .semantics { contentDescription = ringCd },
                    contentAlignment = Alignment.Center,
                ) { ContextUsageRing(fraction = context.contextFraction) }
            }
            // Run state text.
            state?.let { s ->
                when {
                    s.selectedRunWaitingForJobs -> FloeText(
                        stringResource(R.string.state_waiting_background_work),
                        style = Floe.typography.metadata,
                        color = Floe.colors.pending,
                    )
                    s.liveStateName != null -> FloeText(
                        runStateTitle(s.liveStateName),
                        style = Floe.typography.metadata,
                        color = floeStatusColor(FloeRunStateLocalizer.colorRole(s.liveStateName)),
                    )
                }
            }
            // Stop / Continue toolbar controls (⇄ stateToolbar).
            state?.let { s ->
                // A checkpointed run waiting on required finite jobs is NOT
                // finished: it keeps a real Stop (run.cancel commits the
                // parked stop CAS and cancels exactly its pending jobs).
                if (s.isRunning || s.selectedRunWaitingForJobs) {
                    val stopCd = stringResource(R.string.action_stop)
                    Box(
                        modifier = Modifier
                            .heightIn(min = FloeLayout.MinimumTarget)
                            .clickable { holder.cancel() }
                            .padding(horizontal = 8.dp)
                            .semantics { contentDescription = stopCd },
                        contentAlignment = Alignment.Center,
                    ) {
                        Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
                            IconGlyph(FloeIcons.StopSquare, Floe.colors.destructive, 15.dp)
                            FloeText(stopCd, style = Floe.typography.metadata, color = Floe.colors.destructive)
                        }
                    }
                } else if (s.canContinue) {
                    val continueCd = stringResource(
                        if (s.canContinueTruncatedAnswer) R.string.action_continue_answer
                        else R.string.action_continue)
                    val continueEnabled = !s.needsProvider && !s.isContinuingAnswer
                    Box(
                        modifier = Modifier
                            .heightIn(min = FloeLayout.MinimumTarget)
                            .clickable(enabled = continueEnabled) { holder.retry() }
                            .padding(horizontal = 8.dp)
                            .semantics { contentDescription = continueCd },
                        contentAlignment = Alignment.Center,
                    ) {
                        FloeText(
                            continueCd,
                            style = Floe.typography.metadata,
                            color = if (continueEnabled) Floe.colors.accent else Floe.colors.tertiaryLabel,
                        )
                    }
                }
            }
            // Overflow menu (⇄ inspectorButton set; temporary sessions only
            // get Progress — they bind no workspace/browser/terminal/change
            // resources, and the UI never shows bindings it never made).
            Box {
                val menuCd = stringResource(R.string.thread_inspector_menu)
                // ⇄ inspectorButton: iOS chart.bar (temporary Progress)
                // and sidebar.right (ordinary inspector menu). Compact glyph,
                // full 48dp target.
                FloeToolbarIconButton(
                    icon = if (state?.isTemporary == true) FloeIcons.ChartBar else FloeIcons.SidebarTrailing,
                    contentDescription = menuCd,
                    onClick = { menuExpanded = true },
                )
                FloeChipMenu(expanded = menuExpanded, onDismiss = { menuExpanded = false }) {
                    if (state != null && !state.isTemporary) {
                        if (onOpenExecutionTarget != null) {
                            CupertinoMenuEntry(
                                title = stringResource(R.string.menu_execution_target),
                                selected = false,
                                onClick = { menuExpanded = false; onOpenExecutionTarget() },
                            )
                        }
                        CupertinoMenuEntry(
                            title = stringResource(if (holder.mediaRefreshInFlight) R.string.menu_refreshing_media else R.string.menu_refresh_media),
                            selected = false,
                            onClick = { menuExpanded = false; holder.refreshMediaJobs() },
                        )
                        CupertinoMenuEntry(
                            title = stringResource(R.string.menu_background_jobs),
                            selected = false,
                            onClick = { menuExpanded = false; holder.openBackgroundJobs() },
                        )
                        CupertinoMenuEntry(
                            title = stringResource(R.string.menu_set_goal),
                            selected = false,
                            onClick = { menuExpanded = false; holder.openGoalBuilder() },
                        )
                        // The approved manual compaction control: ONE
                        // explicit human gesture over `conversation.compact`
                        // with the ACTUAL selected usable model (absent key
                        // = native persisted default). The real status line
                        // below the composer carries progress; the in-flight
                        // latch refuses a second request.
                        CupertinoMenuEntry(
                            title = stringResource(
                                if (holder.isCompacting) R.string.menu_compacting else R.string.menu_compact_now
                            ),
                            selected = false,
                            onClick = { menuExpanded = false; holder.requestManualCompaction() },
                        )
                        val exportUnavailableMessage = stringResource(R.string.menu_export_unavailable)
                        CupertinoMenuEntry(
                            title = stringResource(if (holder.exportInFlight) R.string.menu_exporting else R.string.menu_export_structured),
                            selected = false,
                            onClick = { menuExpanded = false; holder.exportStructured(exportUnavailableMessage) },
                        )
                        CupertinoMenuEntry(
                            title = stringResource(R.string.menu_export_text),
                            selected = false,
                            onClick = { menuExpanded = false; holder.shareText(asMarkdown = false) },
                        )
                        CupertinoMenuEntry(
                            title = stringResource(R.string.menu_export_markdown),
                            selected = false,
                            onClick = { menuExpanded = false; holder.shareText(asMarkdown = true) },
                        )
                        CupertinoMenuEntry(
                            title = stringResource(R.string.inspector_changes),
                            selected = false,
                            onClick = { menuExpanded = false; holder.snapshot.value?.let { holder.requestInspector(InspectorRouteUi.CHANGES) } },
                        )
                        CupertinoMenuEntry(
                            title = stringResource(R.string.inspector_files),
                            selected = false,
                            onClick = { menuExpanded = false; holder.requestWorkspaceFilesInspector() },
                        )
                        CupertinoMenuEntry(
                            title = stringResource(R.string.inspector_browser),
                            selected = false,
                            onClick = { menuExpanded = false; holder.requestInspector(InspectorRouteUi.BROWSER) },
                        )
                        CupertinoMenuEntry(
                            title = stringResource(R.string.inspector_terminal),
                            selected = false,
                            onClick = { menuExpanded = false; holder.requestInspector(InspectorRouteUi.TERMINAL) },
                        )
                        CupertinoMenuEntry(
                            title = stringResource(R.string.inspector_subagents),
                            selected = false,
                            onClick = { menuExpanded = false; holder.requestChildAgentsList() },
                        )
                    }
                    CupertinoMenuEntry(
                        title = stringResource(R.string.inspector_progress),
                        selected = false,
                        onClick = { menuExpanded = false; holder.requestInspector(InspectorRouteUi.PROGRESS) },
                    )
                }
            }
        },
    )
}

/* --------------------------------- timeline --------------------------------- */

@Composable
private fun ThreadTimeline(
    holder: ConversationFlowHolder,
    composerFocused: Boolean,
    isWide: Boolean,
    modifier: Modifier = Modifier,
    onAttachmentDesign: ((AttachmentDesignRequest) -> Unit)? = null,
) {
    val state = holder.snapshot.value ?: return
    val search = holder.threadSearch
    val listState = rememberLazyListState()
    val material = LocalFloeMaterial.current
    // ⇄ latest-follow: scroll to the bottom when the user follows latest and
    // content/length ticks changed; an intentional scroll-away is respected
    // (content growth is not a user scroll).
    val contentTick = remember(
        state.rows.size,
        state.liveAssistantText.length,
        state.liveReasoningText.length,
        state.liveTextRevision,
        state.isRunning,
    ) {
        state.rows.size.toString() + ":" + state.liveAssistantText.length + ":" +
            state.liveReasoningText.length + ":" + state.liveTextRevision + ":" + state.isRunning
    }
    LaunchedEffect(holder.session, contentTick, holder.latestScrollRequest,
        state.hasLoaded, search.focusedMessageId, state.usage != null) {
        if (state.hasLoaded && holder.followState.followsLatest &&
            search.focusedMessageId == null && state.rows.isNotEmpty()
        ) {
            // Scroll to an actual tail anchor. The last assistant row can be
            // much taller than the viewport, so its top is not the live end.
            listState.scrollToItem(state.rows.size + if (state.usage != null) 1 else 0)
        }
    }
    // Search reveal: scroll ONLY to the selected hit. The token changes on a
    // deliberate prev/next or after a bounded older-window load, so new rows
    // arriving for other reasons never move the reader.
    LaunchedEffect(
        search.focusRowToken,
        search.focusedMessageId,
        if (search.focusedMessageId != null) state.rows else null,
    ) {
        val messageId = search.focusedMessageId ?: return@LaunchedEffect
        val index = state.rows.indexOfFirst { row ->
            when (row) {
                is TimelineRowUi.UserMessage -> row.message.id == messageId
                is TimelineRowUi.AssistantMessage -> row.attachedMessageId == messageId
                else -> false
            }
        }
        if (index >= 0) listState.scrollToItem(index)
    }
    // Only an actual drag changes follow intent. Layout changes and our own
    // scrollToItem are not user gestures. Encode index/positive scroll offset
    // lexicographically for direction; visible tail determines bottom distance.
    val dragged by listState.interactionSource.collectIsDraggedAsState()
    LaunchedEffect(holder.session, listState) {
        androidx.compose.runtime.snapshotFlow {
            val info = listState.layoutInfo
            val atBottom = info.visibleItemsInfo.lastOrNull()?.index == info.totalItemsCount - 1
            Triple(
                listState.firstVisibleItemIndex.toDouble() * (Int.MAX_VALUE.toDouble() + 1) +
                    listState.firstVisibleItemScrollOffset,
                if (atBottom) 0.0 else 100.0,
                dragged,
            )
        }.collect { (offset, bottomDistance, scrolling) ->
            holder.observeScroll(offset = offset, bottomDistance = bottomDistance, userScrolling = scrolling)
        }
    }

    // One weighted child owns the whole timeline region. The previous code
    // passed the caller's weight modifier to BOTH the LazyColumn and the
    // return-to-latest Box, so Compose split the remaining height between
    // them and left a blank half-pane below the list (Samsung c02-model-*
    // evidence: viewport 0..1115 with a blank gap after the keyboard closed).
    Box(modifier = modifier.fillMaxWidth().floeAmbient(gutter = if (isWide) 22f else 10f)) {
        // The timeline is the actual moving scene. The effect surfaces below
        // are siblings (never children) so Haze can blur the real rows under
        // the floating control without recursive self-sampling.
        Box(
            modifier = Modifier
                .fillMaxSize()
                .floeMaterialSource(material),
        ) {
        LazyColumn(
            state = listState,
            modifier = Modifier.fillMaxSize().dismissComposerImeOnTap(composerFocused),
            contentPadding = PaddingValues(
                horizontal = if (isWide) 24.dp else 12.dp,
                vertical = 12.dp,
            ),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            items(state.rows, key = { it.id }) { row ->
                // ⇄ ThreadDetailView.threadScroll (385-435): the LazyVStack fills
                // the ENTIRE detail pane (alignment .leading + .padding()) with
                // NO per-row reading cap — user bubbles align trailing and the
                // assistant reads leading inside their own rows. The composer's
                // centred 720dp chrome is a separate, separately reviewed G01
                // geometry; no captured-iPad justification exists for capping
                // timeline rows, so none is applied here.
                val messageId = when (row) {
                    is TimelineRowUi.UserMessage -> row.message.id
                    is TimelineRowUi.AssistantMessage -> row.attachedMessageId
                    else -> null
                }
                val searchQuery = search.takeIf {
                    messageId != null && it.focusedMessageId == messageId
                }?.query
                Box(modifier = Modifier.fillMaxWidth()) {
                    ConversationTimelineRow(
                        row = row,
                        holder = holder,
                        searchHighlightQuery = searchQuery,
                        onAttachmentDesign = onAttachmentDesign,
                    )
                }
            }
            if (state.usage != null) {
                item(key = "usage-footer") { ThreadUsageFooter(state.usage) }
            }
            if (!state.isConversationMissing && state.rows.isEmpty() && state.hasLoaded) {
                // ⇄ ContentUnavailableView(thread.empty): honest empty surface,
                // never a fabricated history.
                item(key = "thread-empty") {
                    FloeUnavailableView(
                        icon = FloeIcons.Bubble,
                        title = stringResource(R.string.thread_empty_title),
                        description = stringResource(R.string.thread_empty_hint),
                    )
                }
            }
            item(key = "thread-latest-anchor") { Spacer(Modifier.height(1.dp)) }
        }
        }

        // ⇄ return-to-latest floating button. It is an OVERLAY inside the one
        // weighted timeline slot (iOS ZStack alignment .bottomTrailing), not a
        // second weighted column child. Real Haze chrome over the rows.
        if (holder.showsReturnToLatest) {
            val jumpCd = stringResource(R.string.jump_to_latest)
            FloeCircleButton(
                icon = FloeIcons.ChevronDown,
                contentDescription = jumpCd,
                onClick = holder::returnToLatest,
                visualSize = FloeLayout.ToolbarCompactVisualSize,
                iconSize = 18.dp,
                materialLevel = FloeMaterialLevel.CHROME,
                modifier = Modifier
                    .align(Alignment.BottomEnd)
                    .padding(end = 14.dp, bottom = 12.dp),
            )
        }
    }
}



/* --------------------------------- sheets ----------------------------------- */

/** ⇄ GoalBuilderSheet: objective + one-per-line criteria/blockers/stops. */
@Composable
private fun GoalBuilderSheet(holder: ConversationFlowHolder) {
    var objective by remember { mutableStateOf(TextFieldValue("")) }
    var criteria by remember { mutableStateOf(TextFieldValue("")) }
    var blockers by remember { mutableStateOf(TextFieldValue("")) }
    var stops by remember { mutableStateOf(TextFieldValue("")) }
    FloePageSheet(visible = holder.showingGoalBuilder, onDismiss = holder::dismissGoalBuilder) {
        Column(modifier = Modifier.fillMaxWidth()) {
            val cancelLabel = stringResource(R.string.action_cancel)
            val createLabel = stringResource(R.string.goal_create_start)
            val titleText = stringResource(R.string.goal_set_title)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 20.dp, vertical = 12.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Box(
                    modifier = Modifier
                        .heightIn(min = FloeLayout.MinimumTarget)
                        .clickable(onClick = holder::dismissGoalBuilder)
                        .semantics { contentDescription = cancelLabel },
                    contentAlignment = Alignment.CenterStart,
                ) { FloeText(cancelLabel, style = Floe.typography.bodyEmphasized, color = Floe.colors.label) }
                Box(
                    modifier = Modifier
                        .heightIn(min = FloeLayout.MinimumTarget)
                        .clickable(enabled = objective.text.isNotBlank()) {
                            holder.createGoal(
                                objective = objective.text,
                                criteria = splitGoalLines(criteria.text),
                                blockers = splitGoalLines(blockers.text),
                                stops = splitGoalLines(stops.text),
                            )
                            objective = TextFieldValue("")
                            criteria = TextFieldValue("")
                            blockers = TextFieldValue("")
                            stops = TextFieldValue("")
                        }
                        .semantics { contentDescription = createLabel },
                    contentAlignment = Alignment.CenterEnd,
                ) {
                    FloeText(
                        createLabel,
                        style = Floe.typography.bodyEmphasized,
                        color = if (objective.text.isBlank()) Floe.colors.tertiaryLabel else Floe.colors.accent,
                    )
                }
            }
            Column(modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                FloeText(titleText, style = Floe.typography.title, color = Floe.colors.label)
                FloePlainFormField(
                    label = stringResource(R.string.goal_objective_field),
                    value = objective.text,
                    onValueChange = { objective = TextFieldValue(it) },
                    singleLine = false,
                    maxLines = 4,
                )
                FloePlainFormField(
                    label = stringResource(R.string.goal_criteria_field),
                    value = criteria.text,
                    onValueChange = { criteria = TextFieldValue(it) },
                    singleLine = false,
                    maxLines = 4,
                )
                FloePlainFormField(
                    label = stringResource(R.string.goal_blockers_field),
                    value = blockers.text,
                    onValueChange = { blockers = TextFieldValue(it) },
                    singleLine = false,
                    maxLines = 3,
                )
                FloePlainFormField(
                    label = stringResource(R.string.goal_stops_field),
                    value = stops.text,
                    onValueChange = { stops = TextFieldValue(it) },
                    singleLine = false,
                    maxLines = 3,
                )
                Spacer(Modifier.height(16.dp))
            }
        }
    }
}

/** ⇄ PendingInputEditor sheet.
 *
 * Safe complete-content editing (G04R2): the editable field binds ONLY a
 * PROVEN body — the published full text from the bounded pending-input
 * detail read, or a row the native snapshot proved to travel complete.
 * While the full body is not yet proven the sheet keeps the original
 * read-only (an explicitly labelled preview when one exists, otherwise a
 * loading/typed-failure notice) and Save is disabled: a blank or bounded
 * preview can NEVER replace the unread original. Cancel always preserves
 * the row (unchanged existing behaviour). */
@Composable
private fun PendingInputEditorSheet(holder: ConversationFlowHolder) {
    val inputId = holder.editingPendingInputId.value
    val liveState = holder.snapshot.value
    // Observe the LIVE row: a concurrent queue edit/consumption updates the
    // CAS version while the sheet is open instead of leaving a stale capture.
    val input = inputId?.let { id -> liveState?.pendingInputs?.firstOrNull { it.id == id } }
    val body = inputId?.let { liveState?.pendingInputBodies?.get(it) }
    // The editor text is the proven body ONLY: Ready (detail read) or a
    // COMPLETE projection slot. PREVIEW/NOT_READ never seed the field.
    val provenText = when {
        body is PendingInputBodyUi.Ready -> body.text
        input?.bodyState == PendingInputBodyStateUi.COMPLETE -> input.content
        else -> null
    }
    val provenVersion = (body as? PendingInputBodyUi.Ready)?.inputVersion ?: input?.inputVersion
    var text by androidx.compose.runtime.saveable.rememberSaveable(
        inputId, stateSaver = TextFieldValue.Saver,
    ) { mutableStateOf(TextFieldValue(provenText ?: "")) }
    var openedVersion by remember(inputId) { mutableStateOf(provenVersion) }
    var seeded by remember(inputId) { mutableStateOf(provenText != null) }
    // Seed exactly once when the read publishes while the sheet is open (an
    // already-typed edit is NEVER clobbered by a late hydration or a row
    // version change). Re-seeding after a conflict requires the explicit
    // "Discard edits & load latest" gesture below.
    LaunchedEffect(inputId, provenText, provenVersion) {
        if (!seeded && provenText != null) {
            text = TextFieldValue(provenText)
            openedVersion = provenVersion
            seeded = true
        } else if (openedVersion == null && provenVersion != null) {
            openedVersion = provenVersion
        }
    }
    val liveVersion = input?.inputVersion
    val conflict = PendingInputQueueLogic.hasVersionConflict(openedVersion, liveVersion)
    val bodyPending = !seeded
    val canSave = input != null && PendingInputQueueLogic.canSaveEditedBody(
        openedVersion = openedVersion,
        currentVersion = liveVersion,
        bodyProven = seeded && provenText != null,
        text = text.text,
    )
    val previewText = if (bodyPending && input?.bodyState == PendingInputBodyStateUi.PREVIEW) {
        input.content + stringResource(R.string.queue_content_preview_suffix)
    } else {
        null
    }
    val phone = FloeLayout.usesCompactNavigation(
        LocalConfiguration.current.screenWidthDp.toFloat(),
        LocalConfiguration.current.smallestScreenWidthDp.toFloat(),
    )
    FloePageSheet(
        visible = inputId != null,
        onDismiss = holder::closePendingInputEditor,
        heightFraction = 0.5f,
        widthFraction = if (phone) 1f else 0.9f,
        placement = if (phone) com.floe.android.design.FloeSheetPlacement.BOTTOM else null,
    ) {
        Column(modifier = Modifier.fillMaxWidth().padding(20.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
            val cancelLabel = stringResource(R.string.action_cancel)
            val saveLabel = stringResource(R.string.action_save)
            Row(horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                Box(
                    modifier = Modifier
                        .heightIn(min = FloeLayout.MinimumTarget)
                        .clickable(onClick = holder::closePendingInputEditor)
                        .semantics { contentDescription = cancelLabel },
                ) { FloeText(cancelLabel, style = Floe.typography.bodyEmphasized, color = Floe.colors.label) }
                Box(
                    modifier = Modifier
                        .heightIn(min = FloeLayout.MinimumTarget)
                        .clickable(enabled = canSave) {
                            input?.let { holder.editPendingInput(it.id, text.text, expectedVersion = openedVersion) }
                        }
                        .semantics { contentDescription = saveLabel },
                ) { FloeText(saveLabel, style = Floe.typography.bodyEmphasized, color = if (canSave) Floe.colors.accent else Floe.colors.tertiaryLabel) }
            }
            FloeText(stringResource(R.string.queue_edit_title), style = Floe.typography.section, color = Floe.colors.label)
            if (conflict) {
                // Version-conflict protection: NEVER overwrite the newer row
                // and NEVER discard the user's typed edit. Offer explicit
                // recovery into the composer draft or an explicit reload.
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    FloeText(
                        stringResource(R.string.queue_edit_conflict),
                        style = Floe.typography.metadata,
                        color = Floe.colors.pending,
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                        FloeText(
                            stringResource(R.string.queue_edit_restore_composer),
                            modifier = Modifier
                                .heightIn(min = FloeLayout.MinimumTarget)
                                .clickable(enabled = text.text.isNotBlank()) {
                                    holder.restorePendingInputToComposer(text.text)
                                }
                                .padding(vertical = 8.dp),
                            style = Floe.typography.metadata,
                            color = if (text.text.isNotBlank()) Floe.colors.accent else Floe.colors.tertiaryLabel,
                        )
                        FloeText(
                            stringResource(R.string.queue_edit_reload_latest),
                            modifier = Modifier
                                .heightIn(min = FloeLayout.MinimumTarget)
                                .clickable {
                                    if (provenText != null) {
                                        text = TextFieldValue(provenText)
                                        openedVersion = provenVersion
                                        seeded = true
                                    } else if (inputId != null) {
                                        seeded = false
                                        holder.reloadPendingInputBody(inputId)
                                    }
                                }
                                .padding(vertical = 8.dp),
                            style = Floe.typography.metadata,
                            color = Floe.colors.accent,
                        )
                    }
                }
            }
            if (bodyPending) {
                // Honest non-editable state while the full body is unread.
                val notice = when (
                    PendingInputQueueLogic.editorNoticeKey(body, previewText != null)
                ) {
                    PendingInputQueueLogic.EditorNoticeKey.PREVIEW -> previewText!!
                    PendingInputQueueLogic.EditorNoticeKey.LOADING ->
                        stringResource(R.string.queue_body_loading)
                    PendingInputQueueLogic.EditorNoticeKey.UNREAD ->
                        stringResource(R.string.queue_body_unread)
                }
                FloeText(
                    notice,
                    style = Floe.typography.body,
                    color = Floe.colors.secondaryLabel,
                    maxLines = 6,
                    overflow = TextOverflow.Ellipsis,
                )
            } else {
                FloePlainFormField(
                    label = stringResource(R.string.queue_message_field),
                    value = text.text,
                    onValueChange = { text = TextFieldValue(it) },
                    singleLine = false,
                    maxLines = 10,
                )
            }
        }
    }
}

/** ⇄ presentedChild sheet: the SAME durable transcript view over the
 * lifecycle owner's store (one source of truth, no second registry). */
@Composable
private fun ChildRunDetailSheet(holder: ConversationFlowHolder) {
    val childRunId = holder.openChildRunId.value
    val state = holder.snapshot.value
    val detail = childRunId?.let { state?.childDetails?.get(it) }
    FloePageSheet(
        visible = childRunId != null,
        onDismiss = holder::closeChildRun,
        widthFraction = if (FloeLayout.usesCompactNavigation(
                LocalConfiguration.current.screenWidthDp.toFloat(),
                LocalConfiguration.current.smallestScreenWidthDp.toFloat(),
            )
        ) 1f else 0.7f,
        heightFraction = 0.86f,
        placement = if (FloeLayout.usesCompactNavigation(
                LocalConfiguration.current.screenWidthDp.toFloat(),
                LocalConfiguration.current.smallestScreenWidthDp.toFloat(),
            )
        ) com.floe.android.design.FloeSheetPlacement.BOTTOM else null,
    ) {
        Column(modifier = Modifier.fillMaxWidth()) {
            val doneLabel = stringResource(R.string.action_done)
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                IconGlyph(FloeIcons.Puzzle, Floe.colors.label, 16.dp)
                FloeText(
                    detail?.title ?: stringResource(R.string.subagents_title),
                    style = Floe.typography.toolbarTitle,
                    color = Floe.colors.label,
                    modifier = Modifier.weight(1f),
                )
                Box(
                    modifier = Modifier
                        .heightIn(min = FloeLayout.MinimumTarget)
                        .clickable(onClick = holder::closeChildRun)
                        .semantics { contentDescription = doneLabel },
                    contentAlignment = Alignment.Center,
                ) { FloeText(doneLabel, style = Floe.typography.bodyEmphasized, color = Floe.colors.accent) }
            }
            FloeDivider()
            if (detail == null) {
                Box(modifier = Modifier.fillMaxWidth().height(200.dp), contentAlignment = Alignment.Center) {
                    FloeActivityIndicator(description = stringResource(R.string.loading_cd))
                }
            } else {
                LazyColumn(
                    modifier = Modifier.fillMaxWidth(),
                    contentPadding = PaddingValues(16.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    items(detail.rows, key = { it.id }) { row ->
                        ConversationTimelineRow(row = row, holder = holder)
                    }
                }
            }
        }
    }
}

/** ⇄ usage popover host: the last-captured snapshot is retained while the
 * presentation transition is in flight, and availability loss closes it. */
@Composable
private fun UsageDetailsPopover(holder: ConversationFlowHolder) {
    val usage = holder.presentedUsage ?: return
    FloePopoverCard(visible = true, onDismiss = holder::closeUsageDetails, widthDp = 300.dp, heightDp = 260.dp) {
        ContextUsageDetails(usage)
    }
}


