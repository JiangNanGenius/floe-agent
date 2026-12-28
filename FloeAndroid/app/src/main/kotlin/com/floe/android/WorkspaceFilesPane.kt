// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.floe.android.design.*
import com.floe.android.feature.conversation.RunFileChangeUi
import com.floe.android.feature.conversation.ThreadUiState
import com.floe.android.feature.conversation.TimelineRowUi
import com.floe.android.feature.ide.FloeIdeExpandGlyph
import com.floe.android.feature.ide.FloeIdeWorkspace
import com.floe.android.feature.ide.IdeBottomAccessory
import com.floe.android.feature.ide.IdeCompactLevel
import com.floe.android.feature.ide.IdeWorkspacePresentation
import com.floe.android.host.G04WorkspaceEditorController
import com.floe.android.host.G04WorkspaceBridgeClient
import com.floe.android.host.MessageAttachmentPreviewController
import com.floe.android.host.RuntimeHost
import com.floe.android.host.WorkspaceOfficeSnapshotStager
import com.floe.android.host.WorkspaceReadOnlyCopy
import com.floe.android.host.RuntimeHostReadiness
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.isActive
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

private class WorkspaceFilePick(val edit: Boolean)

private class WorkspacePaneOwner {
    val live = AtomicBoolean(true)
}

/**
 * Minimal observable write-back signal derived from the owning task's trusted
 * [ThreadUiState]. [eventWatermark] is the newest recorded event sequence of
 * the run that owns the latest verified file-change receipts, so a second
 * write to the SAME path still advances the signal. [paths] carries the exact
 * workspace-relative paths from genuine receipts (never display names), and
 * [settled] marks the run's non-running state.
 */
internal data class WorkspaceWritebackSignal(
    val sessionKey: String,
    val runId: String?,
    val eventWatermark: Int,
    val paths: Set<String>?,
    val settled: Boolean,
)

internal fun workspaceWritebackSignal(state: ThreadUiState?): WorkspaceWritebackSignal? {
    if (state == null || state.isTemporary) return null
    val changes = state.rows.filterIsInstance<TimelineRowUi.RunFileChanges>().lastOrNull()
    val runId = changes?.runId ?: state.selectedRunId
    val watermark = if (runId == null) 0 else state.rows.maxOfOrNull { row ->
        when (row) {
            is TimelineRowUi.StepGroup -> row.events.asSequence()
            is TimelineRowUi.Event -> sequenceOf(row.event)
            is TimelineRowUi.Terminal -> sequenceOf(row.event)
            else -> emptySequence()
        }.filter { it.runId == runId }.maxOfOrNull { it.sequence } ?: 0
    } ?: 0
    val paths = changes?.changes
        ?.filter { it.actionRaw != RunFileChangeUi.ACTION_DELIVERED }
        ?.mapTo(LinkedHashSet()) { it.path }
    return WorkspaceWritebackSignal(
        sessionKey = "${state.session.conversationId}:${state.session.sessionEpoch}:${state.temporaryIncarnationId}",
        runId = runId,
        eventWatermark = watermark,
        paths = paths,
        settled = !state.isRunning,
    )
}

private typealias WorkspacePaneBinding = G04WorkspaceEditorController.Binding
private enum class WorkspaceAction(val label: Int) {
    FILE(R.string.workspace_new_file), DIRECTORY(R.string.workspace_new_folder),
    MOVE(R.string.workspace_move), COPY(R.string.workspace_copy), DELETE(R.string.workspace_delete),
}
private enum class WorkspaceToolbarMenu { NEW, MORE }

/** Visible ordinary-task entry only. Opening the pane may bind that task's
 * real workspace; composition elsewhere never creates one or starts a Run.
 * The service owns drafts after this presentation is dismissed.
 *
 * Header ownership (Main aesthetics correction 2026-10-25, per the user
 * objection to the six oversized pills): this pane renders the ONE header row
 * — title, New (+), More (…), close — in every state while [title] comes from
 * the inspector and Close stays always visible. FloeInspector skips its
 * generic header only for this tab; the shared chrome, geometry and divider
 * are reproduced exactly (ToolbarHeight + 4 row, 10dp side padding, 34dp
 * circles inside 48dp targets), and the New/More command controls appear
 * only while the workspace is actually bound. 430dp has room for the title
 * (~120dp of its own, weighted with ellipsis on compact) plus three 48dp
 * targets; no second mostly-empty strip is ever added.
 */
@Composable
internal fun WorkspaceFilesPane(
    host: RuntimeHost?,
    taskID: String?,
    title: String,
    onDismiss: () -> Unit,
    /** Opens the inspector's EXISTING local runtime setup surface for a
     * not-ready embedded terminal. Null keeps the pane inert (previews). */
    onOpenEnvironment: (() -> Unit)? = null,
) {
    val uiContext = LocalContext.current
    val context = uiContext.applicationContext
    val entry = taskID?.let { host?.conversations?.entryFor(it) }
    if (host == null || taskID == null || entry == null || entry.isTemporary) {
        Column(Modifier.fillMaxSize()) {
            WorkspacePaneHeader(title = title, onDismiss = onDismiss)
            FloeUnavailableView(icon = FloeIcons.Folder, title = stringResource(R.string.inspector_files),
                description = stringResource(if (entry?.isTemporary == true) R.string.workspace_temporary_unavailable else R.string.root_detail_absent),
                modifier = Modifier.weight(1f))
        }
        return
    }
    val readiness by host.readiness.collectAsState()
    val domain = readiness.domains["workspaceDomain"] as? RuntimeHostReadiness.DomainReadiness.Available
    val owner = remember(host, taskID, entry, domain?.generation) { WorkspacePaneOwner() }
    var binding by remember(owner) { mutableStateOf<WorkspacePaneBinding?>(null) }
    var failure by remember(owner) { mutableStateOf<String?>(null) }
    var retry by remember(owner) { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()
    val errorText: (String) -> String = { code ->
        context.getString(when (code) {
            "staleRevision", "conflict", "dirtyDocument" -> R.string.workspace_conflict_error
            "secretFile", "escapesRoot", "notAdmitted" -> R.string.workspace_access_error
            "contentTooLarge", "bufferLimit" -> R.string.workspace_size_error
            "languageServerUnavailable" -> R.string.workspace_language_unavailable
            "runtimeBusy" -> R.string.workspace_runtime_slot_busy
            "operationPending" -> R.string.workspace_run_pending
            // createFile/createDirectory refuse an existing target with this
            // native code. "Operation could not be completed" hid the only
            // actionable fact: the name is already taken.
            "alreadyExists", "alreadyExistsOverwritable" ->
                com.floe.android.feature.ide.R.string.ide_workspace_name_exists
            "externalFileMissing" -> com.floe.android.feature.ide.R.string.ide_external_file_missing
            "ownerChanged", "ownerUnavailable", "retired", "epochMismatch" -> R.string.workspace_owner_error
            else -> R.string.workspace_operation_error
        })
    }
    DisposableEffect(owner) {
        onDispose { owner.live.set(false) }
    }
    LaunchedEffect(owner, retry, readiness.storeReady) {
        binding = null; failure = null
        if (domain == null || !readiness.storeReady) {
            failure = context.getString(R.string.inspector_runtime_pending)
            return@LaunchedEffect
        }
        try {
            val retained = withContext(host.ioDispatcher) { host.workspaceEditors.acquire(taskID, errorText, owner.live) }
            if (owner.live.get() && retained.isCurrent()) binding = retained
        } catch (error: Exception) {
            if (error is CancellationException) throw error
            if (owner.live.get()) failure = errorText((error as? G04WorkspaceBridgeClient.Failure)?.code ?: "internalError")
        }
    }
    val bound = binding
    if (bound == null) {
        Column(Modifier.fillMaxSize()) {
            WorkspacePaneHeader(title = title, onDismiss = onDismiss)
            Column(Modifier.weight(1f).padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (failure == null) FloeActivityIndicator() else {
                    FloeText(failure!!, style = Floe.typography.body, color = Floe.colors.secondaryLabel)
                    FloeCapsuleButton(stringResource(R.string.workspace_retry), onClick = { retry++ })
                }
            }
        }
        return
    }
    val presenter = bound.presenter
    // Only the active DOCUMENT PATH drives this pane's chrome (the tablet
    // expand entry). Selecting it as a flow avoids recomposing the whole pane
    // on every keystroke/caret update inside the editor subtree.
    val activeDocumentPath by remember(presenter) {
        presenter.state.map { it.snapshot?.relativePath }.distinctUntilChanged()
    }.collectAsState(initial = presenter.state.value.snapshot?.relativePath)
    // Files re-entry: a retained presenter can keep showing a listing (and
    // clean open buffers) that an external writer (the assistant, the owned
    // terminal, a provider sync, a returning editor/task) changed outside this
    // pane. Re-read the visible tree AND re-check open clean documents through
    // native `open`, once per real entry, keeping dirty drafts, tab order,
    // focus, selections, undo lineage and recovery rows. Both reads coalesce
    // while in flight and are fenced by the owner.
    LaunchedEffect(owner, presenter) {
        if (bound.isCurrent()) presenter.refreshForExternalChanges()
    }
    // A separate Activity editor (the owned Office viewer or an external
    // target app) pauses this Activity; returning to it is a real Files
    // re-entry even though this composition never left. Only ON_RESUME is
    // observed: no timer, no composition-loop refresh, and the same
    // coalesced/owner-fenced document + tree read.
    val lifecycleOwner = uiContext as? androidx.activity.ComponentActivity
    DisposableEffect(lifecycleOwner, presenter, owner) {
        if (lifecycleOwner == null) return@DisposableEffect onDispose { }
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
            if (event == androidx.lifecycle.Lifecycle.Event.ON_RESUME && bound.isCurrent()) {
                presenter.refreshForExternalChanges()
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }
    // Current-task assistant write-back: verified workspace tool receipts and
    // the run's live→settled transition are trusted host events on the
    // Application-owned conversation holder. snapshotFlow + distinctUntilChanged
    // observes ONLY this small signal (never recomposing the pane per streamed
    // token and never polling). Matching clean tabs refresh on each verified
    // write; run settlement checks all open tabs for shell/Linux writes.
    LaunchedEffect(bound, entry) {
        var previous: WorkspaceWritebackSignal? = null
        snapshotFlow { entry.holder.snapshot.value?.let(::workspaceWritebackSignal) }
            .distinctUntilChanged()
            .collect { signal ->
                val old = previous
                previous = signal
                if (signal == null || old == null || old.sessionKey != signal.sessionKey ||
                    !bound.isCurrent()) return@collect
                when {
                    !old.settled && signal.settled -> bound.ide.refreshWorkspace()
                    signal.runId != old.runId ||
                        (signal.eventWatermark > old.eventWatermark && !signal.paths.isNullOrEmpty()) ->
                        bound.ide.refreshOpenDocuments(signal.paths)
                }
            }
    }
    val compactLevel by remember(presenter) {
        presenter.state.map { it.compactLevel }.distinctUntilChanged()
    }.collectAsState(initial = presenter.state.value.compactLevel)
    var previousCompactLevel by remember(owner, presenter) { mutableStateOf(compactLevel) }
    LaunchedEffect(compactLevel) {
        val previous = previousCompactLevel
        previousCompactLevel = compactLevel
        if (previous == IdeCompactLevel.EDITOR && compactLevel == IdeCompactLevel.FILE_LIST &&
            bound.isCurrent()) {
            presenter.refreshForExternalChanges()
        }
    }
    // The explicit full-window document presentation (G07.1). This is
    // NAVIGATION state only: the owning task/workspace/path plus a token. The
    // editor, drafts, undo lineage and Office/workspace authority stay in the
    // presenter/host. Saved across a configuration change (rotation keeps the
    // document focused); dropped with this pane, so a task switch can never
    // launch the previous task's document.
    var documentTaskID by rememberSaveable(owner) { mutableStateOf<String?>(null) }
    var documentWorkspaceID by rememberSaveable(owner) { mutableStateOf<String?>(null) }
    var documentPath by rememberSaveable(owner) { mutableStateOf<String?>(null) }
    var documentSurfaceName by rememberSaveable(owner) { mutableStateOf<String?>(null) }
    var documentToken by rememberSaveable(owner) { mutableStateOf(0L) }
    val documentRequest = remember(documentTaskID, documentWorkspaceID, documentPath, documentSurfaceName, documentToken) {
        val surface = documentSurfaceName?.let { name ->
            runCatching { WorkspaceDocumentSurface.valueOf(name) }.getOrNull()
        }
        val task = documentTaskID
        val workspace = documentWorkspaceID
        val path = documentPath
        if (task != null && workspace != null && path != null && surface != null) {
            WorkspaceDocumentRequest(task, workspace, path, surface, documentToken)
        } else {
            null
        }
    }
    fun closeDocument() {
        (context as? FloeApplication)?.componentDocumentReturns?.clear()
        documentTaskID = null
        documentWorkspaceID = null
        documentPath = null
        documentSurfaceName = null
        // Leaving the document level closes its attached bottom slot; the
        // service-owned terminal session itself is untouched.
        presenter.toggleBottomPane(false)
        // The document/editor may have been one of the external writers (or a
        // task may have produced files while it was open). Re-read the visible
        // listing and re-check open clean documents on the return to Files;
        // drafts/tabs/undo stay in the presenter.
        if (bound.isCurrent()) presenter.refreshForExternalChanges()
    }
    fun raiseDocument(path: String, surface: WorkspaceDocumentSurface) {
        documentToken += 1
        documentTaskID = bound.client.taskID
        documentWorkspaceID = bound.client.workspaceID
        documentPath = path
        documentSurfaceName = surface.name
    }
    /**
     * Safe escape for a malformed/directory package: close the typed viewer
     * and reveal its OWN containing folder in the present file tree. This is
     * a read-only tree expansion, never a second file authority, path
     * resolution or workspace write.
     */
    fun openEnclosingFolder(path: String) {
        val separator = path.lastIndexOf('/')
        val parent = if (separator > 0) path.substring(0, separator) else ""
        closeDocument()
        if (parent.isEmpty()) return
        val alreadyExpanded = presenter.state.value.tree.rows.any {
            it.file.relativePath == parent && it.expanded
        }
        if (!alreadyExpanded) presenter.toggleTreeExpansion(parent)
    }
    // Phone list-first is a property of the actual window, not of this pane's
    // measured width: the 430dp inspector column on a tablet window keeps its
    // existing compact editor root. The configuration width is the live
    // window width (multi-window included), so a 360dp phone and a 1280dp
    // tablet resolve differently even though both render a narrow child.
    val windowConfiguration = LocalConfiguration.current
    val windowWidthDp = windowConfiguration.screenWidthDp.toFloat()
    val minimumWindowWidthDp = windowConfiguration.smallestScreenWidthDp.toFloat()
    val phoneWindow = IdeWorkspacePresentation.isPhoneWindow(windowWidthDp, minimumWindowWidthDp)
    // Whichever way the pane leaves (Close, scrim, inspector route switch,
    // task switch), the next open on a phone starts at the file list. This
    // only resets navigation chrome: the presenter keeps active tabs, dirty
    // buffers, undo lineage and recovery rows.
    if (phoneWindow) {
        DisposableEffect(owner, presenter) {
            onDispose {
                // Activity reconstruction is not navigation. Keep the editor
                // level through rotation/configuration changes; real pane
                // dismissal still returns the next entry to its file list.
                if ((uiContext as? android.app.Activity)?.isChangingConfigurations != true) {
                    presenter.showCompactFileList()
                }
            }
        }
    }
    val sourceLane = remember(bound, host) {
        host.nativeRootEpoch()?.let { epoch ->
            host.workspaceSourceHost?.laneFor(
                taskID = bound.client.taskID, workspaceID = bound.client.workspaceID,
                nativeEpoch = epoch, hostGeneration = host.commandClient.generation(),
                isCurrentOwner = bound.isCurrent,
            )
        }
    }
    var sourcesVisible by remember(owner) { mutableStateOf(false) }
    // Capture the exact gesture, never read a later view/edit mode from a stale click.
    var pick by remember(owner, bound) { mutableStateOf<WorkspaceFilePick?>(null) }
    val picking = pick
    var externalEditorPath by remember(owner, bound) { mutableStateOf<String?>(null) }
    var viewCopy by remember(owner, bound) { mutableStateOf<WorkspaceReadOnlyCopy?>(null) }
    var linuxDesktopVisible by remember(owner) { mutableStateOf(false) }
    var linuxDesktopPath by remember(owner) { mutableStateOf("") }
    fun paneCurrent() = owner.live.get() && bound.isCurrent() &&
        host.conversations.entryFor(taskID) === entry &&
        host.conversations.currentVisibleConversationId() == taskID && !host.uiModalSurfaceOwned
    var recoveryVisible by remember(owner) { mutableStateOf(false) }
    var trashVisible by remember(owner) { mutableStateOf(false) }
    var networkVisible by remember(owner) { mutableStateOf(false) }
    // P03 running bidirectional sync: unconfirmed editor paths are NEVER
    // deleted or overwritten by live sync, and drive the pane's sync banner.
    val dirtyDraftPaths by remember(presenter) {
        presenter.state.map { state ->
            state.tabs.filter { it.descriptor.dirty }.mapTo(LinkedHashSet()) { it.descriptor.relativePath }
        }.distinctUntilChanged()
    }.collectAsState(initial = emptySet())
    var liveSync by remember(owner) { mutableStateOf<G04WorkspaceBridgeClient.LiveSyncStatus?>(null) }
    var syncBusy by remember(owner) { mutableStateOf(false) }
    var syncTick by remember(owner) { mutableIntStateOf(0) }
    LaunchedEffect(bound, owner, syncTick) {
        if (!bound.isCurrent()) return@LaunchedEffect
        // Immediate pass on entry (does not wait for other projects' global
        // idle), then bounded status polling while this pane is alive.
        try {
            val initial = bound.client.syncLive()
            if (bound.isCurrent()) liveSync = initial
            if (initial.state == "synced" && bound.isCurrent()) {
                bound.ide.refreshWorkspace()
                presenter.refreshTreeKeepingExpansion()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            if (bound.isCurrent()) liveSync = runCatching { bound.client.liveSyncStatus() }.getOrNull()
        }
        while (bound.isCurrent()) {
            kotlinx.coroutines.delay(3_000)
            if (!bound.isCurrent()) break
            val next = runCatching { bound.client.liveSyncStatus() }.getOrNull() ?: continue
            val previous = liveSync
            liveSync = next
            if (next.state == "synced" && previous?.lastSyncAtMs != next.lastSyncAtMs) {
                bound.ide.refreshWorkspace()
                presenter.refreshTreeKeepingExpansion()
            }
        }
    }
    var action by remember(owner) { mutableStateOf<WorkspaceAction?>(null) }
    var toolbarMenu by remember(owner) { mutableStateOf<WorkspaceToolbarMenu?>(null) }
    var newTriggerBounds by remember(owner) { mutableStateOf<Rect?>(null) }
    var moreTriggerBounds by remember(owner) { mutableStateOf<Rect?>(null) }
    val liveController = host.workspaceTerminal
    var liveTabs by remember(owner) { mutableStateOf(emptyList<com.floe.android.host.terminalsessions.TerminalTabView>()) }
    var livePreviewSession by remember(owner) { mutableStateOf<String?>(null) }
    DisposableEffect(owner, liveController) {
        fun updateLiveTabs() { liveTabs = liveController?.tabs(bound.client.taskID).orEmpty() }
        updateLiveTabs()
        val detach = liveController?.watchTabs(bound.client.taskID) { updateLiveTabs() }
        onDispose { detach?.invoke() }
    }
    val selectedLiveSession = liveTabs.firstOrNull { it.selected && it.isLive }?.sessionID
    var source by remember(owner) { mutableStateOf("") }
    var destination by remember(owner) { mutableStateOf("") }
    var operationError by remember(owner) { mutableStateOf<String?>(null) }
    var busy by remember(owner) { mutableStateOf(false) }
    val office = (context as? FloeApplication)?.officePreviews
    fun openOffice(path: String): Boolean {
        if (!com.floe.android.host.OfficePreviewController.supports(path)) return false
        val epoch = host.nativeRootEpoch()
        if (office == null || epoch == null || epoch <= 0 || !bound.isCurrent()) {
            office?.reportSourceUnavailable()
            return true
        }
        val generation = host.commandClient.generation()
        val sourceOwner = com.floe.android.host.WorkspaceOfficeSnapshotStager.Owner(
            bound.client.taskID, bound.client.workspaceID, epoch, generation)
        office.openWorkspace(sourceOwner, path) {
            // After the explicit click, the request belongs to the service,
            // not this pane's composition. Native egress revalidates its exact
            // workspace authority; rotation must not retire an input read.
            host.nativeRootEpoch() == epoch && host.commandClient.generation() == generation &&
                host.conversations.entryFor(sourceOwner.taskID)?.isTemporary == false
        }
        return true
    }
    /**
     * Type-aware document open (the Android mapping of iOS
     * `WorkspaceFileRouter.allowsCodeEditor` + FileInspectorView's preview
     * header policy):
     * - Office -> the owned standalone Office viewer (already full screen);
     *   the text workbench never receives an Office path.
     * - text/code on a phone -> the full-window document editor, keeping the
     *   pane rooted at its file list.
     * - text/code in the tablet inspector -> the accepted in-pane editor
     *   (explicit "open full window" is offered by the panel header).
     * - PDF/image/media/CAD/archive/binary -> the typed full-window document
     *   surface; bytes are never decoded as text.
     *
     * Returns true when this call took ownership of the open, mirroring
     * `FloeIdeWorkspace.onOpenDocument` (true means the host accepted the
     * request, not that rendering succeeded).
     */
    fun openDocument(path: String): Boolean {
        (context as? FloeApplication)?.componentDocumentReturns?.clear()
        val surface = WorkspaceDocumentRouter.surfaceFor(path)
        if (surface == WorkspaceDocumentSurface.OFFICE) {
            if (openOffice(path)) return true
            // The Office engine cannot take this format (for example .doc): it
            // must never fall through to the UTF-8 text workbench. The typed
            // surface states the honest limitation instead.
            raiseDocument(path, surface)
            return true
        }
        return if (WorkspaceDocumentPresentation.presentsFullWindow(windowWidthDp, surface, minimumWindowWidthDp)) {
            // The cover itself issues the one open intent (without claiming
            // the pane's level), so a rotation during loading and the first
            // composition cannot dispatch the same open twice.
            raiseDocument(path, surface)
            true
        } else {
            // Tablet/wide inspector: the existing in-pane editor. Never opens
            // twice from FloeIdeWorkspace's own fallback.
            presenter.openFile(path)
            true
        }
    }
    fun openFromPanel(path: String) { openDocument(path) }
    val componentReturns = (context as? FloeApplication)?.componentDocumentReturns
    val returningDocument by componentReturns?.restoring?.collectAsState()
        ?: remember { mutableStateOf(null) }
    LaunchedEffect(bound, returningDocument?.id) {
        val returning = returningDocument ?: return@LaunchedEffect
        if (bound.isCurrent() && componentReturns?.consume(
                returning, bound.client.taskID, bound.client.workspaceID) == true) {
            openDocument(returning.path)
        }
    }
    // The attached terminal slot is composed by whichever surface currently
    // owns the editor. Its content is the conversation's REAL owned session
    // (Application-owned controller); dismissing either surface never closes
    // the session. One slot owner at a time avoids a second attachment for the
    // same session while the full-window cover is up.
    val terminalAccessory = IdeBottomAccessory(
        id = "terminal",
        label = stringResource(R.string.inspector_terminal),
        content = {
            WorkspaceTerminalPane(
                host.workspaceTerminal,
                bound.client.taskID,
                onOpenEnvironment = onOpenEnvironment,
                onSessionSettled = {
                    if (bound.isCurrent()) {
                        bound.ide.refreshWorkspace()
                        presenter.refreshTreeKeepingExpansion()
                    }
                },
            )
        },
    )
    val expandableDocumentPath = activeDocumentPath?.takeIf { path ->
        WorkspaceDocumentPresentation.offersExplicitFullWindow(
            windowWidthDp, WorkspaceDocumentRouter.surfaceFor(path), minimumWindowWidthDp,
        )
    }
    Column(Modifier.fillMaxSize()) {
        // One header row: title + (expand when a document is open on a
        // tablet) + New (+) + More (…) + close. The six REAL actions are
        // unchanged and simply regroup the way the iPad files toolbar groups
        // them — (+) opens New file / New folder, (…) opens File actions /
        // Provider files / Network storage / Recover edits — each popup
        // anchored to its measured trigger inside the live window (never a
        // full-screen dialog). System Back / outside tap dismiss the menu
        // first; the secondary forms then open normally on the next explicit
        // selection, exactly like the previous pills did.
        WorkspacePaneHeader(
            title = when {
                picking?.edit == false -> stringResource(R.string.workspace_view_select)
                picking?.edit == true -> stringResource(R.string.external_edit_select_file)
                else -> title
            },
            onDismiss = onDismiss,
        ) {
            if (picking != null) {
                FloeCapsuleAction(label = stringResource(R.string.cancel), onClick = {
                    if (pick === picking) pick = null
                })
            } else {
                // Explicit full-window entry for the tablet inspector (iOS
                // FileInspectorView's expand control, L142-146/L256-287): the
                // pane keeps its preview-sized editor and only the user's tap
                // promotes the same document to the full-window cover. Phones
                // open the cover directly, so this control is absent there.
                if (expandableDocumentPath != null) {
                    FloeCircleButton(
                        icon = FloeIdeExpandGlyph,
                        contentDescription = stringResource(R.string.workspace_document_open_full_window),
                        onClick = { raiseDocument(expandableDocumentPath, WorkspaceDocumentSurface.CODE_EDITOR) },
                        visualSize = 34.dp,
                        iconSize = 16.dp,
                        modifier = Modifier.testTag("workspace.documentExpand"),
                    )
                }
                FloeCircleButton(
                    icon = FloeIcons.Plus,
                    contentDescription = stringResource(R.string.workspace_new_menu),
                    onClick = { toolbarMenu = if (toolbarMenu == WorkspaceToolbarMenu.NEW) null else WorkspaceToolbarMenu.NEW },
                    enabled = !busy,
                    visualSize = 34.dp,
                    iconSize = 16.dp,
                    modifier = Modifier.testTag("workspace.newMenuTrigger")
                        .onGloballyPositioned { coordinates -> newTriggerBounds = coordinates.boundsInWindow() },
                )
                FloeCircleButton(
                    icon = FloeIcons.Ellipsis,
                    contentDescription = stringResource(R.string.workspace_more_menu),
                    onClick = { toolbarMenu = if (toolbarMenu == WorkspaceToolbarMenu.MORE) null else WorkspaceToolbarMenu.MORE },
                    enabled = !busy,
                    visualSize = 34.dp,
                    iconSize = 16.dp,
                    modifier = Modifier.testTag("workspace.moreMenuTrigger")
                        .onGloballyPositioned { coordinates -> moreTriggerBounds = coordinates.boundsInWindow() },
                )
            }
        }
        // Host-supplied attached-pane accessory (2026-10-25 device evidence:
        // the toolbar toggle advertised a slot no content ever filled). The
        // content is the conversation's REAL owned terminal — the same
        // Application-owned G04TerminalHostController + WorkspaceTerminalPane
        // the inspector TERMINAL tab uses, with its explicit start-on-show,
        // single-slot busy refusal and honest availability copy unchanged.
        // The controller is read live inside the content lambda so the slot
        // never pins a stale (or null) controller from an older composition.
        // Slot visibility alone never mints a second PTY: an already-live
        // session is attached, not restarted; dismissing this presentation
        // never closes the owned session (service-owned lifecycle).
        if (documentRequest == null) {
            // P03 concise running-sync status + explicit Sync now entry.
            val status = liveSync
            if (status != null && status.state != "idle") {
                Row(
                    Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    val label = when (status.state) {
                        "synced" -> com.floe.android.workspacebridge.R.string.workspace_p03_sync_synced
                        "waiting" -> com.floe.android.workspacebridge.R.string.workspace_p03_sync_waiting
                        "conflict" -> com.floe.android.workspacebridge.R.string.workspace_p03_sync_conflict
                        else -> com.floe.android.workspacebridge.R.string.workspace_p03_sync_unavailable
                    }
                    FloeText(
                        stringResource(label),
                        style = Floe.typography.metadata,
                        color = if (status.state == "conflict") Floe.colors.accent else Floe.colors.secondaryLabel,
                        modifier = Modifier.weight(1f), maxLines = 2, overflow = TextOverflow.Ellipsis,
                    )
                    FloeCapsuleAction(
                        label = stringResource(
                            com.floe.android.workspacebridge.R.string.workspace_p03_sync_now),
                        enabled = !syncBusy,
                        onClick = {
                            syncBusy = true
                            scope.launch {
                                try {
                                    val result = bound.client.syncLive()
                                    if (bound.isCurrent()) {
                                        liveSync = result
                                        bound.ide.refreshWorkspace()
                                        presenter.refreshTreeKeepingExpansion()
                                    }
                                } catch (cancelled: CancellationException) {
                                    throw cancelled
                                } catch (_: Exception) { }
                                finally { if (bound.isCurrent()) syncBusy = false }
                            }
                        },
                    )
                }
            }
            FloeIdeWorkspace(
                presenter,
                onBack = {
                    if (pick === picking) {
                        if (picking != null) pick = null else onDismiss()
                    }
                },
                modifier = Modifier.weight(1f),
                onOpenDocument = { path ->
                    when {
                        pick !== picking || viewCopy != null || externalEditorPath != null -> true
                        picking == null -> openDocument(path)
                        else -> {
                            pick = null
                            val epoch = host.nativeRootEpoch()
                            if (epoch != null && epoch > 0 && paneCurrent()) {
                                if (picking.edit) externalEditorPath = path
                                else {
                                    val identity = WorkspaceOfficeSnapshotStager.Owner(
                                        bound.client.taskID, bound.client.workspaceID, epoch, host.commandClient.generation())
                                    viewCopy = WorkspaceReadOnlyCopy(identity, path)
                                }
                            }
                            true
                        }
                    }
                },
                fileSelectionOnly = picking != null,
                windowWidthDp = windowWidthDp,
                smallestWindowWidthDp = minimumWindowWidthDp,
                bottomAccessory = terminalAccessory,
            )
        } else {
            // The full-window cover owns the ONLY editor view (and the only
            // attached terminal slot) for this presenter. Mounting the
            // covered pane's IDE as well would create a second Sora editor /
            // terminal attachment bound to the same drafts and selection. The
            // pane yields its body while the cover is up; the presenter keeps
            // every tab, draft, undo step and recovery row, and the pane
            // re-mounts on that exact projection when the cover closes.
            Box(Modifier.weight(1f).fillMaxWidth()) {}
        }
    }
    // The full-window document cover. One opaque page over the whole window —
    // never a sidebar/tree/editor row squeezed into the pane. Back/system
    // Back returns to this pane's exact file list; the typed surface's Close
    // leaves the pane to the owning task. Neither path discards a draft.
    documentRequest?.let { request ->
        WorkspaceDocumentDestination(
            request = request,
            host = host,
            presenter = presenter,
            bottomAccessory = terminalAccessory,
            ownerTaskID = bound.client.taskID,
            ownerWorkspaceID = bound.client.workspaceID,
            ownerCurrent = bound.isCurrent(),
            temporary = entry.isTemporary,
            onBackToFiles = ::closeDocument,
            onCloseTask = {
                closeDocument()
                onDismiss()
            },
            onOpenFolder = ::openEnclosingFolder,
        )
    }
    val newAnchor = newTriggerBounds
    if (toolbarMenu == WorkspaceToolbarMenu.NEW && newAnchor != null) {
        WorkspaceAnchoredMenu(
            anchorBounds = newAnchor,
            tag = "workspace.newMenu",
            items = listOf(
                WorkspaceMenuItem(stringResource(R.string.workspace_new_file), enabled = !busy) {
                    toolbarMenu = null
                    source = ""; destination = ""; operationError = null
                    action = WorkspaceAction.FILE
                },
                WorkspaceMenuItem(stringResource(R.string.workspace_new_folder), enabled = !busy) {
                    toolbarMenu = null
                    source = ""; destination = ""; operationError = null
                    action = WorkspaceAction.DIRECTORY
                },
            ),
            onDismiss = { toolbarMenu = null },
        )
    }
    val moreAnchor = moreTriggerBounds
    if (toolbarMenu == WorkspaceToolbarMenu.MORE && moreAnchor != null) {
        WorkspaceAnchoredMenu(
            anchorBounds = moreAnchor,
            tag = "workspace.moreMenu",
            items = listOf(
                WorkspaceMenuItem(stringResource(R.string.linux_desktop_title), enabled = !busy) {
                    toolbarMenu = null
                    // The global Apps entry opens applications, not the last
                    // document the user happened to view in this workspace.
                    linuxDesktopPath = ""
                    linuxDesktopVisible = true
                },
                WorkspaceMenuItem(stringResource(R.string.workspace_view_copy), enabled = !busy && viewCopy == null) {
                    toolbarMenu = null
                    pick = WorkspaceFilePick(edit = false)
                },
                WorkspaceMenuItem(stringResource(R.string.external_edit_title), enabled = !busy) {
                    toolbarMenu = null
                    pick = WorkspaceFilePick(edit = true)
                    presenter.showCompactFileList()
                },
                WorkspaceMenuItem(stringResource(R.string.workspace_file_actions), enabled = !busy) {
                    toolbarMenu = null
                    source = ""; destination = ""; operationError = null
                    action = WorkspaceAction.MOVE
                },
                // Menu labels are full EN/zh titles: the previous capsule row
                // used the "Network" short title with the full name only as
                // an a11y description; a menu row shows the real name (iOS
                // FileInspectorView workspaceActions menu does the same).
                WorkspaceMenuItem(stringResource(R.string.workspace_source_title), enabled = !busy) {
                    toolbarMenu = null; sourcesVisible = true
                },
                WorkspaceMenuItem(stringResource(R.string.network_workspace_title), enabled = !busy) {
                    toolbarMenu = null; networkVisible = true
                },
                WorkspaceMenuItem(stringResource(R.string.workspace_live_title), enabled = !busy && selectedLiveSession != null) {
                    toolbarMenu = null; livePreviewSession = selectedLiveSession
                },
                WorkspaceMenuItem(stringResource(R.string.workspace_recovery_title), enabled = !busy) {
                    toolbarMenu = null; recoveryVisible = true
                },
                WorkspaceMenuItem(
                    stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_trash_title),
                    enabled = !busy,
                ) {
                    toolbarMenu = null; trashVisible = true
                },
            ),
            onDismiss = { toolbarMenu = null },
        )
    }
    if (linuxDesktopVisible) LinuxDesktopSheet(host, bound.client.taskID, bound.client.workspaceID,
        linuxDesktopPath, onDismiss = { linuxDesktopVisible = false })
    viewCopy?.let { request ->
        key(request) {
            WorkspaceCopySheet(host, request, current = {
                owner.live.get() && bound.isCurrent() && host.conversations.entryFor(taskID) === entry &&
                    host.nativeRootEpoch() == request.owner.nativeEpoch &&
                    host.commandClient.generation() == request.owner.hostGeneration
            }, onDismiss = { if (viewCopy === request) viewCopy = null })
        }
    }
    externalEditorPath?.let { selected ->
        ExternalEditorSheet(host, bound.client.taskID, bound.client.workspaceID,
            selected, true, onOpenLinux = { path ->
                externalEditorPath = null
                linuxDesktopPath = path
                linuxDesktopVisible = true
            }, onDismiss = {
                externalEditorPath = null
                if (bound.isCurrent()) {
                    bound.ide.refreshWorkspace()
                    presenter.refreshTreeKeepingExpansion()
                }
            }, requestIsCurrent = { externalEditorPath == selected && paneCurrent() })
    }
    livePreviewSession?.let { sessionID ->
        if (liveController != null) WorkspaceLiveFilesDialog(liveController, bound.client.taskID, sessionID,
            syncClient = bound.client,
            onDismiss = {
                livePreviewSession = null
                if (bound.isCurrent()) {
                    bound.ide.refreshWorkspace()
                    presenter.refreshTreeKeepingExpansion()
                }
            })
    }
    WorkspaceRecoveryPanel(host, bound.client, recoveryVisible, onDismiss = { recoveryVisible = false },
        onOpenFile = ::openFromPanel, onTreeChanged = { bound.ide.refreshWorkspace(); presenter.refreshTreeKeepingExpansion() })
    WorkspaceTrashSheet(bound.client, visible = trashVisible, onDismiss = { trashVisible = false },
        onOpenFile = ::openFromPanel, onTreeChanged = { bound.ide.refreshWorkspace(); presenter.refreshTreeKeepingExpansion() })
    FloeActionSheet(visible = networkVisible, onDismiss = { networkVisible = false }, maxCardWidth = 640.dp) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
            WorkspaceNetworkPanel(
                host = host, taskID = bound.client.taskID, workspaceID = bound.client.workspaceID,
                isOwnerCurrent = bound.isCurrent,
                onOpenWorkspaceFile = { path -> openFromPanel(path); networkVisible = false },
                onWorkspaceTreeChanged = { bound.ide.refreshWorkspace(); presenter.refreshTreeKeepingExpansion() },
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
    FloeActionSheet(visible = sourcesVisible, onDismiss = { sourcesVisible = false }, maxCardWidth = 640.dp) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
            WorkspaceSourcePanel(sourceLane,
                onOpenWorkspaceFile = { path -> openFromPanel(path); sourcesVisible = false },
                onWorkspaceTreeChanged = { bound.ide.refreshWorkspace(); presenter.refreshTreeKeepingExpansion() },
                modifier = Modifier.fillMaxWidth())
        }
    }
    FloeActionSheet(visible = action != null, onDismiss = { if (!busy) action = null }) {
        val selected = action ?: return@FloeActionSheet
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            FloeText(stringResource(selected.label), style = Floe.typography.toolbarTitle, color = Floe.colors.label)
            if (selected in setOf(WorkspaceAction.MOVE, WorkspaceAction.COPY, WorkspaceAction.DELETE)) {
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    listOf(WorkspaceAction.MOVE, WorkspaceAction.COPY, WorkspaceAction.DELETE).forEach { item ->
                        FloeCapsuleButton(stringResource(item.label), onClick = { action = item; operationError = null },
                            modifier = Modifier.weight(1f), enabled = !busy, prominent = item == selected)
                    }
                }
            }
            FloePlainFormField(stringResource(R.string.workspace_relative_path), source, { source = it }, enabled = !busy, monospaced = true)
            if (selected == WorkspaceAction.MOVE || selected == WorkspaceAction.COPY) {
                FloePlainFormField(stringResource(R.string.workspace_destination_path), destination, { destination = it }, enabled = !busy, monospaced = true)
            }
            if (selected == WorkspaceAction.DELETE) {
                FloeText(stringResource(R.string.workspace_delete_confirmation), style = Floe.typography.body, color = Floe.colors.secondaryLabel)
                FloeText(stringResource(com.floe.android.workspacebridge.R.string.workspace_p03_delete_recoverable),
                    style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
            }
            operationError?.let { FloeText(it, style = Floe.typography.body, color = Floe.colors.secondaryLabel) }
            if (busy) FloeActivityIndicator()
            val requestedPathDirty = source.trim() in dirtyDraftPaths ||
                (destination.isNotBlank() && destination.trim() in dirtyDraftPaths)
            FloeCapsuleButton(stringResource(if (selected == WorkspaceAction.DELETE) R.string.workspace_delete else R.string.workspace_apply),
                enabled = !busy && source.isNotBlank() && !requestedPathDirty &&
                    (selected !in setOf(WorkspaceAction.MOVE, WorkspaceAction.COPY) || destination.isNotBlank()),
                prominent = true, onClick = {
                    val path = source.trim(); val target = destination.trim(); val requested = selected
                    if (path in dirtyDraftPaths || target in dirtyDraftPaths) {
                        operationError = errorText("dirtyDocument")
                        return@FloeCapsuleButton
                    }
                    busy = true; operationError = null
                    scope.launch {
                        try {
                            withContext(host.ioDispatcher) {
                                val operation = when (requested) {
                                    WorkspaceAction.FILE -> "createFile"; WorkspaceAction.DIRECTORY -> "createDirectory"
                                    WorkspaceAction.MOVE -> "move"; WorkspaceAction.COPY -> "copy"; WorkspaceAction.DELETE -> "delete"
                                }
                                bound.client.request(operation, buildJsonObject {
                                    if (requested == WorkspaceAction.MOVE || requested == WorkspaceAction.COPY) {
                                        put("from", path); put("to", target)
                                    } else put("path", path)
                                    if (requested == WorkspaceAction.FILE) put("content", "")
                                    if (requested == WorkspaceAction.DELETE) put("recursive", true)
                                })
                            }
                            if (owner.live.get()) { action = null; bound.ide.refreshWorkspace(); presenter.refreshTreeKeepingExpansion() }
                        } catch (error: Exception) {
                            if (error is CancellationException) throw error
                            if (owner.live.get()) operationError = errorText((error as? G04WorkspaceBridgeClient.Failure)?.code ?: "internalError")
                        } finally { if (owner.live.get()) busy = false }
                    }
                })
            FloeCapsuleButton(stringResource(R.string.cancel), onClick = { action = null }, enabled = !busy)
        }
    }
}

/**
 * The pane's single header row, byte-for-byte reproducing the inspector's
 * generic chrome geometry (height, padding, title style, 34dp close circle
 * with contentDescription [R.string.close], trailing placement) and its
 * divider, with optional [actions] between the weighted, ellipsized title
 * and the always-visible close. Only WorkspaceFilesPane uses it, so the
 * design-system sheet/theme files stay untouched per Main's split; no
 * global header state and no effects — plain composable slotting.
 */
@Composable
private fun WorkspacePaneHeader(
    title: String,
    onDismiss: () -> Unit,
    actions: @Composable RowScope.() -> Unit = {},
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .height(FloeLayout.ToolbarHeight + 4.dp)
            .padding(horizontal = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        FloeText(
            title,
            style = Floe.typography.toolbarTitle,
            color = Floe.colors.label,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        actions()
        FloeCircleButton(
            icon = FloeIcons.Xmark,
            contentDescription = stringResource(R.string.close),
            onClick = onDismiss,
            visualSize = 34.dp,
            iconSize = 15.dp,
        )
    }
    FloeDivider()
}

/** One row inside the pane-local compact command menu. */
private class WorkspaceMenuItem(val label: String, val enabled: Boolean, val onClick: () -> Unit)

private data class WorkspaceMenuMetrics(
    val horizontalMarginPx: Int,
    val verticalMarginPx: Int,
    val overlapPx: Int,
    val topInsetPx: Int,
    val imeBottomPx: Int,
)

/** Real free space (px) for the menu above/below the measured trigger,
 * between the safeDrawing top and the IME-excluded bottom of the LIVE
 * window — the same numbers the placement provider and the content height
 * bound use, so origin clamping and size clamping never disagree. */
private fun workspaceMenuFreeSpace(
    anchor: Rect,
    windowHeightPx: Int,
    metrics: WorkspaceMenuMetrics,
): Pair<Float, Float> {
    val safeWindowHeight = windowHeightPx.coerceAtLeast(1)
    val spaceAbove =
        (anchor.top - metrics.verticalMarginPx - metrics.topInsetPx - metrics.overlapPx)
            .coerceAtLeast(0f)
    val spaceBelow =
        (safeWindowHeight - anchor.bottom - metrics.verticalMarginPx - metrics.imeBottomPx +
            metrics.overlapPx)
            .coerceAtLeast(0f)
    return spaceAbove to spaceBelow
}

/**
 * Trailing-edge placement policy mirrored from the proven provider protocol
 * menu (feature/providers/ProviderProtocolMenu.kt, ⇄ iPad pull-down menu):
 * aligns the menu's right edge to the measured trigger, prefers the space
 * above with a small overlap, flips below when neither side fits and picks
 * the roomier side, and clamps every edge into the live window. Pure math
 * over the actual anchor/window/popup sizes — no global screen pixels, no
 * full-screen sheet on tablets.
 */
private fun resolveWorkspaceMenuPosition(
    anchor: Rect,
    windowWidthPx: Int,
    windowHeightPx: Int,
    popupWidthPx: Int,
    popupHeightPx: Int,
    metrics: WorkspaceMenuMetrics,
): IntOffset {
    val safeWindowWidth = windowWidthPx.coerceAtLeast(1)
    val safeWindowHeight = windowHeightPx.coerceAtLeast(1)
    val widthPx = popupWidthPx.coerceIn(1, (safeWindowWidth - metrics.horizontalMarginPx * 2).coerceAtLeast(1))
    val popupHeight = popupHeightPx.coerceAtLeast(1)
    val maxX = (safeWindowWidth - metrics.horizontalMarginPx - widthPx)
        .coerceAtLeast(metrics.horizontalMarginPx)
    val x = (anchor.right.roundToInt() - widthPx)
        .coerceIn(metrics.horizontalMarginPx, maxX)
    val (spaceAbove, spaceBelow) = workspaceMenuFreeSpace(anchor, safeWindowHeight, metrics)
    val placeAbove = when {
        spaceAbove >= popupHeight -> true
        spaceBelow >= popupHeight -> false
        else -> spaceAbove >= spaceBelow
    }
    val rawY = if (placeAbove) {
        anchor.top.roundToInt() - popupHeight + metrics.overlapPx
    } else {
        anchor.bottom.roundToInt() - metrics.overlapPx
    }
    val topLimitPx = metrics.verticalMarginPx + metrics.topInsetPx
    val maxY = (safeWindowHeight - metrics.verticalMarginPx - metrics.imeBottomPx - popupHeight)
        .coerceAtLeast(topLimitPx)
    return IntOffset(x, rawY.coerceIn(topLimitPx, maxY))
}

private class WorkspaceMenuPositionProvider(
    private val anchor: Rect,
    private val metrics: WorkspaceMenuMetrics,
) : PopupPositionProvider {
    override fun calculatePosition(
        anchorBounds: IntRect,
        windowSize: IntSize,
        layoutDirection: LayoutDirection,
        popupContentSize: IntSize,
    ): IntOffset = resolveWorkspaceMenuPosition(
        anchor = anchor,
        windowWidthPx = windowSize.width,
        windowHeightPx = windowSize.height,
        popupWidthPx = popupContentSize.width,
        popupHeightPx = popupContentSize.height,
        metrics = metrics,
    )
}

/**
 * WorkspaceFiles-local compact anchored menu (presentation wrapper only).
 * A separate focusable popup window: 272dp menu width clamped to the live
 * window, content-fit height, 48dp rows independent of label size, and
 * outside-tap + system-Back dismissal that wins while the menu is open, so
 * dismissing New/More returns to the pane and the New file / New folder /
 * panel forms then open normally from the next explicit selection.
 * Deliberately NOT a new design-system sheet/popover API (FloeSheet stays
 * untouched per Main) and never a full-screen dialog for six commands.
 */
@Composable
private fun WorkspaceAnchoredMenu(
    anchorBounds: Rect,
    tag: String,
    items: List<WorkspaceMenuItem>,
    onDismiss: () -> Unit,
) {
    val density = LocalDensity.current
    val windowInfo = LocalWindowInfo.current
    val windowWidthPx = windowInfo.containerSize.width.coerceAtLeast(1)
    val windowHeightPx = windowInfo.containerSize.height.coerceAtLeast(1)
    val menuWidth = 272.dp.coerceAtMost(with(density) { windowWidthPx.toDp() } - 32.dp)
        .coerceAtLeast(1.dp)
    // REAL live-window insets read per composition (the same source the
    // composer/geometry lanes use): the menu may never cover the status/
    // cutout band or hide behind an open IME, on a short landscape phone or
    // at any font scale. No global display metrics, no guessed rows.
    val metrics = WorkspaceMenuMetrics(
        horizontalMarginPx = with(density) { 16.dp.roundToPx() },
        verticalMarginPx = with(density) { 12.dp.roundToPx() },
        overlapPx = with(density) { 6.dp.roundToPx() },
        topInsetPx = WindowInsets.safeDrawing.getTop(density),
        imeBottomPx = maxOf(WindowInsets.safeDrawing.getBottom(density), WindowInsets.ime.getBottom(density)),
    )
    val (spaceAbovePx, spaceBelowPx) = workspaceMenuFreeSpace(anchorBounds, windowHeightPx, metrics)
    val maxMenuHeight = with(density) {
        maxOf(spaceAbovePx, spaceBelowPx).roundToInt().coerceAtLeast(1).toDp()
    }
    val scrollState = rememberScrollState()
    val shape = RoundedCornerShape(FloeLayout.BubbleCorner)
    Popup(
        popupPositionProvider = WorkspaceMenuPositionProvider(anchorBounds, metrics),
        onDismissRequest = onDismiss,
        properties = PopupProperties(
            focusable = true,
            dismissOnBackPress = true,
            dismissOnClickOutside = true,
            clippingEnabled = false,
        ),
    ) {
        // Content-fit bounded card: it grows with its rows and is clamped to
        // the actual free space on the roomier side; anything taller (font
        // scale, translation, 4-row More menu on a short window) scrolls
        // INSIDE the card instead of overflowing the window. 48dp targets
        // and the focusable-popup Back behaviour are unchanged. The surface
        // chrome is the existing Floe popover one (shadow + corner clip +
        // hairline), like PopoverSurfaceCard / FloeHostPopoverCard.
        Box(
            modifier = Modifier
                .width(menuWidth)
                .heightIn(max = maxMenuHeight)
                .testTag(tag)
                .shadow(elevation = 20.dp, shape = shape, clip = false)
                .clip(shape)
                .background(Floe.colors.sectionCardSurface)
                .border(0.5.dp, Floe.colors.chromeHairline, shape),
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(scrollState)
                    .padding(vertical = 4.dp),
            ) {
                items.forEach { item ->
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = FloeLayout.MinimumTarget)
                            .clickable(enabled = item.enabled, role = Role.Button, onClick = item.onClick)
                            .semantics { if (!item.enabled) disabled() }
                            .padding(horizontal = 12.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        FloeText(
                            item.label,
                            style = Floe.typography.body,
                            color = if (item.enabled) Floe.colors.label else Floe.colors.tertiaryLabel,
                            modifier = Modifier.weight(1f),
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun WorkspaceCopySheet(
    host: RuntimeHost,
    request: WorkspaceReadOnlyCopy,
    current: () -> Boolean,
    onDismiss: () -> Unit,
) {
    val context = LocalContext.current.applicationContext
    val activity = LocalActivity.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val live = remember(request) { AtomicBoolean(true) }
    var ready by remember { mutableStateOf(false) }
    var issue by remember { mutableIntStateOf(if (request.supported) 0 else R.string.workspace_view_unsupported) }
    fun close() {
        live.set(false)
        onDismiss()
    }
    DisposableEffect(lifecycle, request) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) close()
        }
        lifecycle.addObserver(observer)
        onDispose {
            live.set(false)
            lifecycle.removeObserver(observer)
        }
    }
    LaunchedEffect(request) {
        if (!request.supported) return@LaunchedEffect
        try {
            withContext(host.ioDispatcher) {
                val producer = this
                val cache = MessageAttachmentPreviewController.previewCache(context)
                request.prepare(WorkspaceOfficeSnapshotStager(cache)) {
                    producer.isActive && live.get() && current()
                }
            }
            ready = true
            awaitCancellation()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            issue = when ((error as? WorkspaceOfficeSnapshotStager.Failure)?.code) {
                "invalidPDF" -> R.string.workspace_document_preview_invalid
                "contentTooLarge" -> R.string.workspace_size_error
                "ownerChanged" -> R.string.workspace_owner_error
                else -> R.string.workspace_document_preview_source
            }
        } finally {
            withContext(NonCancellable + host.ioDispatcher) { request.release() }
        }
    }

    FloeActionSheet(visible = true, onDismiss = ::close) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)) {
            request.name?.let { FloeText(it, style = Floe.typography.body) }
            when {
                issue != 0 -> FloeText(stringResource(issue), style = Floe.typography.body)
                !ready -> FloeActivityIndicator()
                else -> {
                    FloeText(stringResource(R.string.workspace_view_notice), style = Floe.typography.body)
                    FloeCapsuleButton(stringResource(R.string.message_attachment_open_with), onClick = {
                        val target = activity
                        if (target == null) {
                            issue = R.string.message_attachment_external_unavailable
                            return@FloeCapsuleButton
                        }
                        try {
                            val shown = request.requestViewer({
                                live.get() && current() && !target.isFinishing && !target.isDestroyed &&
                                    lifecycle.currentState == Lifecycle.State.RESUMED && !host.uiModalSurfaceOwned &&
                                    host.conversations.currentVisibleConversationId() == request.owner.taskID
                            }) { file, name, mime ->
                                MessageAttachmentPreviewController.showReadOnlyCopy(target, file, name, mime)
                            }
                            if (shown) close() else issue = R.string.workspace_owner_error
                        } catch (_: Exception) {
                            issue = R.string.message_attachment_external_unavailable
                        }
                    }, maxLines = 3)
                }
            }
            FloeCapsuleButton(stringResource(R.string.cancel), onClick = ::close)
        }
    }
}
