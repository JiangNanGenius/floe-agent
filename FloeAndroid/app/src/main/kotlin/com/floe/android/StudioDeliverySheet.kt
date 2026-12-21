// SPDX-License-Identifier: MPL-2.0
@file:OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)

package com.floe.android

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.ParcelFileDescriptor
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.floe.android.design.Floe
import com.floe.android.design.FloeActionSheet
import com.floe.android.design.FloeActivityIndicator
import com.floe.android.design.FloeBadgePill
import com.floe.android.design.FloeBadgeTone
import com.floe.android.design.FloeCapsuleButton
import com.floe.android.design.FloeChoiceChip
import com.floe.android.design.FloeCircleButton
import com.floe.android.design.FloeConfirmDialog
import com.floe.android.design.FloeDivider
import com.floe.android.design.FloeIcons
import com.floe.android.design.FloeLayout
import com.floe.android.design.FloePlainFormField
import com.floe.android.design.FloeText
import com.floe.android.design.FloeToolbarIconButton
import com.floe.android.design.IconGlyph
import com.floe.android.host.PlatformLaunchOwnership
import com.floe.android.host.delivery.StudioDeliveryArea
import com.floe.android.host.delivery.StudioDeliveryBatch
import com.floe.android.host.delivery.StudioDeliveryBusy
import com.floe.android.host.delivery.StudioDeliveryComparison
import com.floe.android.host.delivery.StudioDeliveryController
import com.floe.android.host.delivery.StudioDeliveryEdaModelReport
import com.floe.android.host.delivery.StudioDeliveryEdaModelState
import com.floe.android.host.delivery.StudioDeliveryExportSource
import com.floe.android.host.delivery.StudioDeliveryFileKinds
import com.floe.android.host.delivery.StudioDeliveryFreshnessResult
import com.floe.android.host.delivery.StudioDeliveryFreshnessStatus
import com.floe.android.host.delivery.StudioDeliveryHost
import com.floe.android.host.delivery.StudioDeliveryMember
import com.floe.android.host.delivery.StudioDeliveryMemberKind
import com.floe.android.host.delivery.StudioDeliveryNames
import com.floe.android.host.delivery.StudioDeliveryNotice
import com.floe.android.host.delivery.StudioDeliveryPreview
import com.floe.android.host.delivery.StudioDeliveryProblem
import com.floe.android.host.delivery.StudioDeliveryRestoredCopy
import com.floe.android.host.delivery.StudioDeliverySeverity
import com.floe.android.host.delivery.StudioDeliverySourceCheckResult
import com.floe.android.host.delivery.StudioDeliveryWorkspaceImporter
import com.floe.android.safgateway.SafDocumentRef
import com.floe.android.safgateway.SafPickerIntents
import java.io.File
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.math.roundToInt

/**
 * Space → Engineering Deliveries (`P04`).
 *
 * Receives iPadOS 436 delivery ZIPs (CAD / slicing / CAM / PCB), verifies the
 * manifest, Report.pdf and every exported file, keeps restart-safe history,
 * compares versions, pins important versions, and restores verified
 * `Source.floework` / `Source.floeeda` snapshots as independent copies.
 * A plain ZIP never fabricates a snapshot, so Restore Copy is offered only
 * when a verified snapshot actually exists.
 */
@Composable
internal fun StudioDeliverySheet(
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
    initialDocument: SafDocumentRef? = null,
    initialBatchId: String? = null,
) {
    val context = LocalContext.current
    val controller = remember(context.applicationContext) {
        StudioDeliveryHost.controller(context.applicationContext)
    }
    val state by controller.state.collectAsState()
    val lifecycleOwner = LocalLifecycleOwner.current
    val chinese = androidx.compose.ui.platform.LocalConfiguration.current.locales.let { locales ->
        locales.size() > 0 && locales[0].language == "zh"
    }

    LaunchedEffect(controller) { controller.start() }
    DisposableEffect(controller, lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) controller.revalidate()
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            controller.viewDetached()
        }
    }

    var importedInitial by rememberSaveable(controller) { mutableStateOf(false) }
    LaunchedEffect(controller, initialDocument) {
        if (!importedInitial && initialDocument != null) {
            importedInitial = true
            controller.importDocument(initialDocument)
        }
    }
    var highlightedBatchId by rememberSaveable(controller) { mutableStateOf(initialBatchId) }

    // ---- system import picker -------------------------------------------
    val importLedger = remember(controller) { PlatformLaunchOwnership.LaneLedger(controller.launchNamespace + ":import") }
    var importIssuedKey by rememberSaveable(controller) { mutableStateOf<String?>(null) }
    val importPicker = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val accepted = result.resultCode == android.app.Activity.RESULT_OK
        val uriString = if (accepted) SafPickerIntents.resultUriString(result.data) else null
        val flags = if (accepted) SafPickerIntents.resultFlags(result.data) else 0
        when (val decision = importLedger.onCallback(controller.state.value.pick?.incarnation)) {
            is PlatformLaunchOwnership.CallbackDecision.Dispatch ->
                controller.onPickerResult(decision.incarnation, uriString, flags)
            PlatformLaunchOwnership.CallbackDecision.Drop -> Unit
        }
        importIssuedKey = null
    }
    val pendingPick = state.pick
    LaunchedEffect(controller, pendingPick?.incarnation, importIssuedKey) {
        if (importIssuedKey != null) {
            importLedger.restore(PlatformLaunchOwnership.LaunchKey.decode(importIssuedKey))
        }
        val pick = pendingPick ?: return@LaunchedEffect
        when (val decision = importLedger.onPending(pick.incarnation)) {
            is PlatformLaunchOwnership.PendingDecision.Launch -> {
                importIssuedKey = decision.savedKey.encode()
                runCatching { importPicker.launch(SafPickerIntents.from(pick.spec)) }
                    .onFailure {
                        importLedger.release()
                        importIssuedKey = null
                        controller.cancelPicker(pick.incarnation)
                    }
            }
            PlatformLaunchOwnership.PendingDecision.Hold -> Unit
        }
    }

    // ---- save-a-copy picker (ACTION_CREATE_DOCUMENT) ---------------------
    val exportLedger = remember(controller) { PlatformLaunchOwnership.LaneLedger(controller.launchNamespace + ":export") }
    var exportIssuedKey by rememberSaveable(controller) { mutableStateOf<String?>(null) }
    val exportPicker = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val accepted = result.resultCode == android.app.Activity.RESULT_OK
        val uriString = if (accepted) SafPickerIntents.resultUriString(result.data) else null
        val flags = if (accepted) SafPickerIntents.resultFlags(result.data) else 0
        when (val decision = exportLedger.onCallback(controller.state.value.exportPick?.incarnation)) {
            is PlatformLaunchOwnership.CallbackDecision.Dispatch ->
                controller.onExportPickerResult(decision.incarnation, uriString, flags)
            PlatformLaunchOwnership.CallbackDecision.Drop -> Unit
        }
        exportIssuedKey = null
    }
    val pendingExport = state.exportPick
    LaunchedEffect(controller, pendingExport?.incarnation, exportIssuedKey) {
        if (exportIssuedKey != null) {
            exportLedger.restore(PlatformLaunchOwnership.LaunchKey.decode(exportIssuedKey))
        }
        val pick = pendingExport ?: return@LaunchedEffect
        when (val decision = exportLedger.onPending(pick.incarnation)) {
            is PlatformLaunchOwnership.PendingDecision.Launch -> {
                exportIssuedKey = decision.savedKey.encode()
                runCatching { exportPicker.launch(SafPickerIntents.from(pick.spec)) }
                    .onFailure {
                        exportLedger.release()
                        exportIssuedKey = null
                        controller.cancelExportPicker(pick.incarnation)
                    }
            }
            PlatformLaunchOwnership.PendingDecision.Hold -> Unit
        }
    }

    // ---- source-file consistency picker (read-only check) ----------------
    val sourceCheckLedger = remember(controller) { PlatformLaunchOwnership.LaneLedger(controller.launchNamespace + ":source-check") }
    var sourceCheckIssuedKey by rememberSaveable(controller) { mutableStateOf<String?>(null) }
    val sourceCheckPicker = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val accepted = result.resultCode == android.app.Activity.RESULT_OK
        val uriString = if (accepted) SafPickerIntents.resultUriString(result.data) else null
        val flags = if (accepted) SafPickerIntents.resultFlags(result.data) else 0
        when (val decision = sourceCheckLedger.onCallback(controller.state.value.sourceCheckPick?.incarnation)) {
            is PlatformLaunchOwnership.CallbackDecision.Dispatch ->
                controller.onSourceCheckPickerResult(decision.incarnation, uriString, flags)
            PlatformLaunchOwnership.CallbackDecision.Drop -> Unit
        }
        sourceCheckIssuedKey = null
    }
    val pendingSourceCheck = state.sourceCheckPick
    LaunchedEffect(controller, pendingSourceCheck?.incarnation, sourceCheckIssuedKey) {
        if (sourceCheckIssuedKey != null) {
            sourceCheckLedger.restore(PlatformLaunchOwnership.LaunchKey.decode(sourceCheckIssuedKey))
        }
        val pick = pendingSourceCheck ?: return@LaunchedEffect
        when (val decision = sourceCheckLedger.onPending(pick.incarnation)) {
            is PlatformLaunchOwnership.PendingDecision.Launch -> {
                sourceCheckIssuedKey = decision.savedKey.encode()
                runCatching { sourceCheckPicker.launch(SafPickerIntents.from(pick.spec)) }
                    .onFailure {
                        sourceCheckLedger.release()
                        sourceCheckIssuedKey = null
                        controller.cancelSourceCheckPicker(pick.incarnation)
                    }
            }
            PlatformLaunchOwnership.PendingDecision.Hold -> Unit
        }
    }

    // ---- local presentation state ---------------------------------------
    var restoreTarget by remember { mutableStateOf<StudioDeliveryBatch?>(null) }
    var keepTarget by remember { mutableStateOf<StudioDeliveryBatch?>(null) }
    var keepNote by remember { mutableStateOf("") }
    var expandedFindings by remember { mutableStateOf<Set<String>>(emptySet()) }
    var expandedDetails by remember { mutableStateOf<Set<String>>(emptySet()) }
    var expandedCopies by remember { mutableStateOf<Set<String>>(emptySet()) }
    var shareError by remember { mutableStateOf<String?>(null) }
    val scope = androidx.compose.runtime.rememberCoroutineScope()

    val shareFile: (File, String, String) -> Unit = { file, name, mime ->
        scope.launch {
            shareError = null
            val staged = withContext(Dispatchers.IO) {
                runCatching { StudioDeliveryHost.stageForSharing(context, file, name) }.getOrNull()
            }
            if (staged == null) {
                shareError = context.getString(R.string.delivery_error_io)
                return@launch
            }
            val uri = runCatching {
                FileProvider.getUriForFile(context, "${context.packageName}.externaledits", staged)
            }.getOrNull()
            if (uri == null) {
                shareError = context.getString(R.string.delivery_error_io)
                return@launch
            }
            val send = Intent(Intent.ACTION_SEND).apply {
                type = mime
                putExtra(Intent.EXTRA_STREAM, uri)
                clipData = ClipData.newRawUri(name, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            try {
                context.startActivity(Intent.createChooser(send, null))
            } catch (_: ActivityNotFoundException) {
                shareError = context.getString(R.string.space_files_error_no_handler)
            } catch (_: Exception) {
                shareError = context.getString(R.string.delivery_error_io)
            }
        }
    }

    val shareSource: (StudioDeliveryExportSource) -> Unit = { source ->
        scope.launch {
            val file = withContext(Dispatchers.IO) {
                runCatching {
                    val store = controller.store
                    when (source) {
                        is StudioDeliveryExportSource.Member -> store.verifiedMemberFile(source.batchId, source.member)
                        is StudioDeliveryExportSource.RestoredArchive -> store.restoredArchiveFile(source.copyId)
                        is StudioDeliveryExportSource.RestoredFile -> store.restoredContentFile(source.copyId, source.relativePath)
                    }
                }.getOrNull()
            }
            if (file == null) {
                shareError = context.getString(R.string.delivery_error_source_changed)
            } else {
                shareFile(file, source.displayName, StudioDeliveryFileKinds.mimeFor(source.displayName))
            }
        }
    }

    ImeFirstBackHandler {
        when {
            state.sourceCheckResult != null -> controller.dismissSourceCheckResult()
            state.preview != null || state.previewLoading -> controller.dismissPreview()
            state.comparison != null -> controller.dismissComparison()
            state.compareBaseId != null -> controller.cancelComparisonSelection()
            else -> onClose()
        }
    }

    Column(
        modifier = modifier
            .fillMaxSize()
            .background(Floe.colors.readingSurface)
            .navigationBarsPadding(),
    ) {
        StudioDeliveryHeader(
            busy = state.busy,
            onBack = onClose,
            onImport = controller::requestImport,
        )
        FloeDivider()
        StudioDeliveryFilterBar(
            selected = state.areaFilter,
            enabled = state.busy == null,
            onSelect = controller::setAreaFilter,
        )

        val banner = shareError?.let { StudioDeliveryNotice.Failed(StudioDeliveryProblem.IO, it) } ?: state.notice
        if (banner != null) {
            StudioDeliveryNoticeBanner(
                notice = banner,
                onDismiss = {
                    shareError = null
                    controller.dismissNotice()
                },
            )
        }
        if (state.busy == StudioDeliveryBusy.IMPORT || state.busy == StudioDeliveryBusy.SOURCE_CHECK) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                FloeActivityIndicator()
                FloeText(
                    stringResource(
                        if (state.busy == StudioDeliveryBusy.SOURCE_CHECK) {
                            R.string.delivery_freshness_checking
                        } else {
                            R.string.delivery_importing
                        },
                    ),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                )
            }
        }
        val compareBase = state.compareBaseId?.let { id -> state.batches.firstOrNull { it.id == id } }
        if (compareBase != null) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 20.dp, vertical = 6.dp)
                    .clip(RoundedCornerShape(10.dp))
                    .background(Floe.colors.accentFillFaint)
                    .padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                FloeText(
                    text = stringResource(R.string.delivery_compare_base_selected, formatDeliveryDate(compareBase.sortDateMillis)),
                    style = Floe.typography.metadata,
                    color = Floe.colors.accent,
                    modifier = Modifier.weight(1f),
                )
                DeliveryTextAction(
                    label = stringResource(R.string.cancel),
                    onClick = controller::cancelComparisonSelection,
                )
            }
        }

        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
            val visible = state.visibleBatches
            if (state.loaded && visible.isEmpty() && state.restoredCopies.isEmpty()) {
                StudioDeliveryEmptyState(
                    onImport = controller::requestImport,
                    enabled = state.busy == null,
                )
            } else {
                LazyColumn(
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = androidx.compose.foundation.layout.PaddingValues(
                        horizontal = if (maxWidth >= 840.dp) 28.dp else 16.dp,
                        vertical = 12.dp,
                    ),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    items(visible, key = { "batch-${it.id}" }) { batch ->
                        StudioDeliveryBatchCard(
                            batch = batch,
                            highlighted = highlightedBatchId == batch.id,
                            busy = state.busy != null,
                            compareBaseId = state.compareBaseId,
                            freshness = state.freshness[batch.id],
                            modelReport = state.batchModels[batch.id],
                            detailsExpanded = batch.id in expandedDetails,
                            onToggleDetails = {
                                expandedDetails = if (batch.id in expandedDetails) {
                                    expandedDetails - batch.id
                                } else {
                                    expandedDetails + batch.id
                                }
                            },
                            onCheckSource = { controller.requestSourceCheck(batch.id) },
                            findingsExpanded = batch.id in expandedFindings,
                            onToggleFindings = {
                                expandedFindings = if (batch.id in expandedFindings) {
                                    expandedFindings - batch.id
                                } else {
                                    expandedFindings + batch.id
                                }
                            },
                            onPreview = { member -> controller.previewMember(batch.id, member) },
                            onShare = { member -> shareSource(StudioDeliveryExportSource.Member(batch.id, member)) },
                            onTogglePin = {
                                if (batch.pinned) {
                                    controller.setPinned(batch.id, pinned = false)
                                } else {
                                    keepNote = batch.note.orEmpty()
                                    keepTarget = batch
                                }
                            },
                            onCompare = { controller.selectForComparison(batch.id, chinese) },
                            onRestore = { restoreTarget = batch },
                            onConsumeHighlight = { if (highlightedBatchId == batch.id) highlightedBatchId = null },
                        )
                    }
                    if (state.restoredCopies.isNotEmpty()) {
                        item(key = "restored-header") {
                            FloeText(
                                stringResource(R.string.delivery_restored_copies),
                                style = Floe.typography.section,
                                modifier = Modifier.padding(top = 8.dp),
                            )
                        }
                        items(state.restoredCopies, key = { "copy-${it.id}" }) { copy ->
                            StudioDeliveryRestoredCopyCard(
                                copy = copy,
                                expanded = copy.id in expandedCopies,
                                onToggle = {
                                    expandedCopies = if (copy.id in expandedCopies) expandedCopies - copy.id
                                    else expandedCopies + copy.id
                                },
                                onPreviewArchive = { controller.previewRestoredArchive(copy.id) },
                                onPreviewFile = { path -> controller.previewRestoredFile(copy.id, path) },
                                onShareArchive = {
                                    shareSource(StudioDeliveryExportSource.RestoredArchive(copy.id, copy.archiveName))
                                },
                                onShareFile = { path ->
                                    val name = path.substringAfterLast('/')
                                    shareSource(StudioDeliveryExportSource.RestoredFile(copy.id, path, name))
                                },
                                onSaveArchive = {
                                    controller.requestExport(
                                        StudioDeliveryExportSource.RestoredArchive(copy.id, copy.archiveName),
                                    )
                                },
                                importer = StudioDeliveryHost.workspaceImporter,
                                onImportToTask = { importer, path ->
                                    scope.launch {
                                        val ok = withContext(Dispatchers.IO) {
                                            runCatching {
                                                val store = controller.store
                                                val recorded = copy.files.first { it.relativePath == path }
                                                val file = store.restoredContentFile(copy.id, path)
                                                importer.importRestoredFile(
                                                    copy,
                                                    path,
                                                    file,
                                                    recorded.bytes,
                                                    recorded.sha256,
                                                )
                                            }.getOrDefault(false)
                                        }
                                        if (!ok) shareError = context.getString(R.string.delivery_error_io)
                                    }
                                },
                            )
                        }
                    }
                    item(key = "bottom-spacer") { Spacer(Modifier.height(16.dp)) }
                }
            }
        }
    }

    keepTarget?.let { target ->
        FloeActionSheet(
            visible = true,
            onDismiss = { keepTarget = null },
            maxCardWidth = 520.dp,
        ) {
            Column(
                Modifier.fillMaxWidth().padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                FloeText(stringResource(R.string.delivery_keep), style = Floe.typography.toolbarTitle)
                FloePlainFormField(
                    label = stringResource(R.string.delivery_note_hint),
                    value = keepNote,
                    onValueChange = { keepNote = it.take(com.floe.android.host.delivery.StudioDeliveryLimits.MAX_NOTE_CHARS) },
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    FloeCapsuleButton(
                        label = stringResource(R.string.delivery_keep),
                        onClick = {
                            keepTarget = null
                            controller.setPinned(target.id, pinned = true, note = keepNote.ifBlank { null })
                        },
                        modifier = Modifier.weight(1f),
                        prominent = true,
                    )
                    FloeCapsuleButton(
                        label = stringResource(R.string.cancel),
                        onClick = { keepTarget = null },
                        modifier = Modifier.weight(1f),
                    )
                }
            }
        }
    }

    restoreTarget?.let { target ->
        FloeConfirmDialog(
            title = stringResource(R.string.delivery_restore_confirm_title),
            message = stringResource(R.string.delivery_restore_confirm_message),
            confirmLabel = stringResource(R.string.delivery_restore_copy),
            dismissLabel = stringResource(R.string.cancel),
            onConfirm = {
                restoreTarget = null
                controller.restoreSnapshot(target.id)
            },
            onDismiss = { restoreTarget = null },
        )
    }

    StudioDeliveryComparisonSheet(
        comparison = state.comparison,
        batches = state.batches,
        onDismiss = controller::dismissComparison,
    )

    StudioDeliverySourceCheckSheet(
        check = state.sourceCheckResult,
        batches = state.batches,
        onDismiss = controller::dismissSourceCheckResult,
    )

    StudioDeliveryPreviewSheet(
        preview = state.preview,
        loading = state.previewLoading,
        onDismiss = controller::dismissPreview,
        onShare = shareSource,
        onOpenWith = { source ->
            scope.launch {
                val uri = stageDeliveryUri(context, controller, source)
                if (uri == null) {
                    shareError = context.getString(R.string.delivery_error_io)
                    return@launch
                }
                val intent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, StudioDeliveryFileKinds.mimeFor(source.displayName))
                    clipData = ClipData.newRawUri(source.displayName, uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                try {
                    context.startActivity(intent)
                } catch (_: ActivityNotFoundException) {
                    shareError = context.getString(R.string.space_files_error_no_handler)
                } catch (_: Exception) {
                    shareError = context.getString(R.string.delivery_error_io)
                }
            }
        },
        onSaveCopy = { source -> controller.requestExport(source) },
    )
}

@Composable
private fun StudioDeliveryHeader(
    busy: StudioDeliveryBusy?,
    onBack: () -> Unit,
    onImport: () -> Unit,
) {
    Column(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = FloeLayout.MinimumTarget)
                .clickable(role = Role.Button, onClick = onBack),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconGlyph(FloeIcons.ChevronBack, Floe.colors.accent, 16.dp)
            Spacer(Modifier.width(6.dp))
            FloeText(
                stringResource(R.string.space_title),
                style = Floe.typography.bodyEmphasized,
                color = Floe.colors.accent,
            )
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    IconGlyph(FloeIcons.PlanList, Floe.colors.accent, 22.dp)
                    FloeText(stringResource(R.string.delivery_title), style = Floe.typography.title)
                }
                FloeText(
                    stringResource(R.string.delivery_subtitle),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                )
            }
            FloeCircleButton(
                icon = FloeIcons.Plus,
                contentDescription = stringResource(R.string.delivery_import),
                onClick = onImport,
                enabled = busy == null,
            )
        }
    }
}

@Composable
private fun StudioDeliveryFilterBar(
    selected: StudioDeliveryArea?,
    enabled: Boolean,
    onSelect: (StudioDeliveryArea?) -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState())
            .padding(horizontal = 16.dp, vertical = 6.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        FloeChoiceChip(
            label = stringResource(R.string.delivery_filter_all),
            selected = selected == null,
            onClick = { onSelect(null) },
            enabled = enabled,
        )
        listOf(
            StudioDeliveryArea.CAD,
            StudioDeliveryArea.PRINT,
            StudioDeliveryArea.CAM,
            StudioDeliveryArea.PCB,
        ).forEach { area ->
            FloeChoiceChip(
                label = areaLabel(area),
                selected = selected == area,
                onClick = { onSelect(area) },
                enabled = enabled,
            )
        }
    }
}

@Composable
private fun StudioDeliveryEmptyState(onImport: () -> Unit, enabled: Boolean) {
    Column(
        modifier = Modifier.fillMaxSize().padding(28.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Box(
            modifier = Modifier.size(64.dp).clip(CircleShape).background(Floe.colors.fillTertiary),
            contentAlignment = Alignment.Center,
        ) {
            IconGlyph(FloeIcons.PlanList, Floe.colors.secondaryLabel, 28.dp)
        }
        Spacer(Modifier.height(14.dp))
        FloeText(stringResource(R.string.delivery_empty_title), style = Floe.typography.section)
        Spacer(Modifier.height(6.dp))
        FloeText(
            stringResource(R.string.delivery_empty_body),
            style = Floe.typography.metadata,
            color = Floe.colors.secondaryLabel,
        )
        Spacer(Modifier.height(16.dp))
        FloeCapsuleButton(
            label = stringResource(R.string.delivery_import),
            onClick = onImport,
            enabled = enabled,
            prominent = true,
            modifier = Modifier.widthIn(max = 280.dp),
        )
    }
}

@Composable
private fun StudioDeliveryNoticeBanner(notice: StudioDeliveryNotice, onDismiss: () -> Unit) {
    val isFailure = notice is StudioDeliveryNotice.Failed
    val text = noticeText(notice) ?: return
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 4.dp)
            .clip(RoundedCornerShape(12.dp))
            .background(Floe.colors.fillTertiary)
            .padding(horizontal = 12.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconGlyph(
            icon = if (isFailure) FloeIcons.WarningTriangle else FloeIcons.CheckCircle,
            tint = if (isFailure) Floe.colors.destructive else Floe.colors.accent,
            size = 18.dp,
        )
        Spacer(Modifier.width(8.dp))
        FloeText(
            text = text,
            style = Floe.typography.metadata,
            color = if (isFailure) Floe.colors.destructive else Floe.colors.label,
            modifier = Modifier.weight(1f),
        )
        DeliveryTextAction(label = stringResource(R.string.space_files_notice_dismiss), onClick = onDismiss)
    }
}

@Composable
private fun StudioDeliveryBatchCard(
    batch: StudioDeliveryBatch,
    highlighted: Boolean,
    busy: Boolean,
    compareBaseId: String?,
    freshness: StudioDeliveryFreshnessResult?,
    modelReport: StudioDeliveryEdaModelReport?,
    detailsExpanded: Boolean,
    onToggleDetails: () -> Unit,
    onCheckSource: () -> Unit,
    findingsExpanded: Boolean,
    onToggleFindings: () -> Unit,
    onPreview: (StudioDeliveryMember) -> Unit,
    onShare: (StudioDeliveryMember) -> Unit,
    onTogglePin: () -> Unit,
    onCompare: () -> Unit,
    onRestore: () -> Unit,
    onConsumeHighlight: () -> Unit,
) {
    LaunchedEffect(highlighted) {
        if (highlighted) onConsumeHighlight()
    }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .background(if (highlighted) Floe.colors.accentFillFaint else Floe.colors.fillTertiary)
            .padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            FloeBadgePill(areaLabel(batch.area), FloeBadgeTone.ACCENT)
            if (batch.manifest != null) {
                FloeBadgePill(
                    text = stringResource(if (batch.draft) R.string.delivery_draft_badge else R.string.delivery_final_badge),
                    tone = if (batch.draft) FloeBadgeTone.PENDING else FloeBadgeTone.SUCCESS,
                )
            }
            if (batch.pinned) {
                FloeBadgePill(stringResource(R.string.delivery_kept_badge), FloeBadgeTone.SECONDARY)
            }
        }
        FloeText(batch.title, style = Floe.typography.bodyEmphasized, maxLines = 2, overflow = TextOverflow.Ellipsis)
        val revision = batch.revision?.take(10).orEmpty()
        FloeText(
            text = listOfNotNull(
                formatDeliveryDate(batch.sortDateMillis),
                revision.takeIf { it.isNotEmpty() },
                batch.note,
            ).joinToString(" · "),
            style = Floe.typography.metadata,
            color = Floe.colors.secondaryLabel,
        )
        if (freshness != null) {
            val chinese = LocalConfiguration.current.locales.let { it.size() > 0 && it[0].language == "zh" }
            val (statusRes, tone) = freshnessBadge(freshness.status)
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                FloeBadgePill(stringResource(statusRes), tone)
                FloeText(
                    text = freshness.localized(chinese),
                    style = Floe.typography.metadata,
                    color = when (freshness.status) {
                        StudioDeliveryFreshnessStatus.STALE -> Floe.colors.pending
                        StudioDeliveryFreshnessStatus.CONSISTENT -> Floe.colors.success
                        StudioDeliveryFreshnessStatus.UNVERIFIABLE -> Floe.colors.secondaryLabel
                    },
                )
            }
        }
        if (batch.manifest != null) {
            if (batch.findings.isEmpty()) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    IconGlyph(FloeIcons.CheckCircle, Floe.colors.success, 16.dp)
                    FloeText(
                        stringResource(R.string.delivery_no_issues),
                        style = Floe.typography.metadata,
                        color = Floe.colors.success,
                    )
                }
            } else {
                DeliveryTextAction(
                    label = stringResource(
                        R.string.delivery_findings_count,
                        batch.blockers,
                        batch.warnings,
                    ) + if (findingsExpanded) " ▴" else " ▾",
                    onClick = onToggleFindings,
                )
                if (findingsExpanded) {
                    val chinese = LocalConfiguration.current.locales.let { it.size() > 0 && it[0].language == "zh" }
                    batch.findings.forEach { finding ->
                        Row(verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            IconGlyph(
                                icon = if (finding.severity == StudioDeliverySeverity.BLOCKER) FloeIcons.XOctagon else FloeIcons.WarningTriangle,
                                tint = if (finding.severity == StudioDeliverySeverity.BLOCKER) Floe.colors.destructive else Floe.colors.pending,
                                size = 15.dp,
                            )
                            FloeText(
                                finding.localized(chinese),
                                style = Floe.typography.metadata,
                                color = Floe.colors.label,
                            )
                        }
                    }
                }
            }
            if (batch.repairs.isNotEmpty()) {
                FloeText(
                    stringResource(R.string.delivery_repairs, batch.repairs.size),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                )
                batch.repairs.take(4).forEach { repair ->
                    FloeText("✓ $repair", style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                }
            }
        }
        FloeText(
            text = snapshotStatusText(batch),
            style = Floe.typography.metadata,
            color = Floe.colors.secondaryLabel,
        )
        if (batch.area == StudioDeliveryArea.PCB && modelReport != null) {
            StudioDeliveryPcbModelSection(modelReport)
        }
        if (detailsExpanded) {
            FloeDivider()
            StudioDeliveryBatchDetails(batch = batch, freshness = freshness)
        }
        FloeDivider()
        batch.members.forEach { member ->
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = FloeLayout.MinimumTarget)
                    .clip(RoundedCornerShape(8.dp))
                    .clickable(role = Role.Button, enabled = !busy) { onPreview(member) }
                    .padding(vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                IconGlyph(
                    icon = if (member.kind == StudioDeliveryMemberKind.ARCHIVE) FloeIcons.Folder else FloeIcons.Document,
                    tint = Floe.colors.accent,
                    size = 18.dp,
                )
                Spacer(Modifier.width(8.dp))
                Column(Modifier.weight(1f)) {
                    FloeText(
                        text = when (member.kind) {
                            StudioDeliveryMemberKind.ARCHIVE -> stringResource(R.string.delivery_complete_zip)
                            StudioDeliveryMemberKind.REPORT -> stringResource(R.string.delivery_report)
                            StudioDeliveryMemberKind.SNAPSHOT -> stringResource(R.string.delivery_snapshot_file)
                            StudioDeliveryMemberKind.FILE -> member.name
                        },
                        style = Floe.typography.body,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (member.kind != StudioDeliveryMemberKind.FILE) {
                        FloeText(
                            "${member.name} · ${formatDeliveryBytes(member.bytes)}",
                            style = Floe.typography.metadata,
                            color = Floe.colors.secondaryLabel,
                        )
                    } else {
                        FloeText(
                            formatDeliveryBytes(member.bytes),
                            style = Floe.typography.metadata,
                            color = Floe.colors.secondaryLabel,
                        )
                    }
                }
                FloeToolbarIconButton(
                    icon = FloeIcons.Share,
                    contentDescription = stringResource(R.string.delivery_share),
                    onClick = { onShare(member) },
                    enabled = !busy,
                    tint = Floe.colors.accent,
                )
            }
        }
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            DeliveryTextAction(
                label = stringResource(if (batch.pinned) R.string.delivery_unpin else R.string.delivery_keep),
                onClick = onTogglePin,
                enabled = !busy,
            )
            if (batch.hasRestorableSnapshot) {
                DeliveryTextAction(
                    label = stringResource(R.string.delivery_restore_copy),
                    onClick = onRestore,
                    enabled = !busy,
                )
            }
            if (batch.projectId != null) {
                DeliveryTextAction(
                    label = stringResource(R.string.delivery_freshness_check_with_file),
                    onClick = onCheckSource,
                    enabled = !busy,
                )
            }
            DeliveryTextAction(
                label = stringResource(
                    if (detailsExpanded) R.string.delivery_freshness_hide_details else R.string.delivery_freshness_details,
                ),
                onClick = onToggleDetails,
                enabled = !busy,
            )
            if (compareBaseId != batch.id) {
                DeliveryTextAction(
                    label = stringResource(
                        if (compareBaseId == null) R.string.delivery_compare else R.string.delivery_compare_with_this,
                    ),
                    onClick = onCompare,
                    enabled = !busy,
                )
            }
        }
    }
}

@Composable
private fun StudioDeliveryRestoredCopyCard(
    copy: StudioDeliveryRestoredCopy,
    expanded: Boolean,
    onToggle: () -> Unit,
    onPreviewArchive: () -> Unit,
    onPreviewFile: (String) -> Unit,
    onShareArchive: () -> Unit,
    onShareFile: (String) -> Unit,
    onSaveArchive: () -> Unit,
    importer: StudioDeliveryWorkspaceImporter?,
    onImportToTask: (StudioDeliveryWorkspaceImporter, String) -> Unit,
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .background(Floe.colors.fillTertiary)
            .padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            IconGlyph(FloeIcons.ShieldCheck, Floe.colors.success, 20.dp)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                FloeText(copy.title, style = Floe.typography.bodyEmphasized, maxLines = 2, overflow = TextOverflow.Ellipsis)
                FloeText(
                    listOfNotNull(
                        "${copy.format} · ${stringResource(R.string.delivery_copy_files, copy.files.size)} · ${formatDeliveryDate(copy.restoredAtMillis)}",
                        copy.edaRevision?.let { "r$it · ${copy.savedRevision.take(10)}…" },
                    ).joinToString(" · "),
                    style = Floe.typography.metadata,
                    color = Floe.colors.secondaryLabel,
                )
                if (copy.hasVerifiedLineage) {
                    FloeText(
                        stringResource(R.string.delivery_freshness_copy_independent, copy.originalProjectId.take(8)),
                        style = Floe.typography.metadata,
                        color = Floe.colors.success,
                    )
                }
            }
        }
        if (copy.format == "floeeda" && copy.modelReport != null) {
            StudioDeliveryPcbModelSection(copy.modelReport)
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            DeliveryTextAction(stringResource(R.string.delivery_preview), onPreviewArchive)
            DeliveryTextAction(stringResource(R.string.delivery_share), onShareArchive)
            DeliveryTextAction(stringResource(R.string.delivery_save_to_folder), onSaveArchive)
            DeliveryTextAction(
                label = stringResource(if (expanded) R.string.space_files_up else R.string.delivery_details),
                onClick = onToggle,
            )
        }
        if (expanded) {
            FloeDivider()
            copy.files.take(100).forEach { file ->
                Row(
                    modifier = Modifier.fillMaxWidth().heightIn(min = FloeLayout.MinimumTarget),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    FloeText(
                        text = "${file.relativePath} (${formatDeliveryBytes(file.bytes)})",
                        style = Floe.typography.metadata,
                        modifier = Modifier.weight(1f)
                            .clip(RoundedCornerShape(6.dp))
                            .clickable(role = Role.Button) { onPreviewFile(file.relativePath) }
                            .padding(vertical = 8.dp),
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                    DeliveryTextAction(
                        label = stringResource(R.string.delivery_share),
                        onClick = { onShareFile(file.relativePath) },
                    )
                    if (importer != null) {
                        DeliveryTextAction(
                            label = stringResource(R.string.delivery_import_to_task),
                            onClick = { onImportToTask(importer, file.relativePath) },
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun StudioDeliveryComparisonSheet(
    comparison: StudioDeliveryComparison?,
    batches: List<StudioDeliveryBatch>,
    onDismiss: () -> Unit,
) {
    FloeActionSheet(
        visible = comparison != null,
        onDismiss = onDismiss,
        maxCardWidth = 760.dp,
    ) {
        if (comparison != null) {
            val base = batches.firstOrNull { it.id == comparison.baseId }
            val target = batches.firstOrNull { it.id == comparison.targetId }
            Column(
                Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                FloeText(stringResource(R.string.delivery_compare_title), style = Floe.typography.toolbarTitle)
                if (base != null && target != null) {
                    ComparisonMetaLine(stringResource(R.string.delivery_compare_base), base)
                    ComparisonMetaLine(stringResource(R.string.delivery_compare_target), target)
                }
                FloeText(
                    text = if (comparison.totalChanges == 0) {
                        stringResource(R.string.delivery_compare_no_changes)
                    } else {
                        stringResource(R.string.delivery_compare_changes_count, comparison.totalChanges)
                    },
                    style = Floe.typography.bodyEmphasized,
                )
                comparison.sections.forEach { section ->
                    FloeDivider()
                    FloeText(
                        "${sectionTitle(section.category)} (${section.totalChanges})",
                        style = Floe.typography.section,
                    )
                    if (section.lines.isEmpty()) {
                        FloeText(
                            stringResource(R.string.delivery_compare_no_section_changes),
                            style = Floe.typography.metadata,
                            color = Floe.colors.secondaryLabel,
                        )
                    } else {
                        SelectionContainer {
                            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                section.lines.forEach { line ->
                                    FloeText(line, style = Floe.typography.metadata, color = Floe.colors.label)
                                }
                            }
                        }
                        if (section.totalChanges > section.lines.size) {
                            FloeText(
                                stringResource(
                                    R.string.delivery_compare_truncated,
                                    section.lines.size,
                                    section.totalChanges,
                                ),
                                style = Floe.typography.metadata,
                                color = Floe.colors.secondaryLabel,
                            )
                        }
                    }
                }
                if (comparison.notes.isNotEmpty()) {
                    FloeDivider()
                    FloeText(stringResource(R.string.delivery_notes), style = Floe.typography.section)
                    comparison.notes.forEach { note ->
                        FloeText(note, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
                    }
                }
                FloeCapsuleButton(label = stringResource(R.string.close), onClick = onDismiss)
            }
        }
    }
}

@Composable
private fun ComparisonMetaLine(label: String, batch: StudioDeliveryBatch) {
    Column {
        FloeText(label, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
        FloeText(
            "${formatDeliveryDate(batch.sortDateMillis)} · ${batch.revision?.take(10).orEmpty()}",
            style = Floe.typography.metadata,
        )
    }
}

private fun freshnessBadge(status: StudioDeliveryFreshnessStatus): Pair<Int, FloeBadgeTone> = when (status) {
    StudioDeliveryFreshnessStatus.CONSISTENT -> R.string.delivery_freshness_consistent to FloeBadgeTone.SUCCESS
    StudioDeliveryFreshnessStatus.STALE -> R.string.delivery_freshness_stale to FloeBadgeTone.PENDING
    StudioDeliveryFreshnessStatus.UNVERIFIABLE -> R.string.delivery_freshness_unverifiable to FloeBadgeTone.SECONDARY
}

@Composable
private fun DeliveryDetailRow(label: String, value: String) {
    Column(verticalArrangement = Arrangement.spacedBy(1.dp)) {
        FloeText(label, style = Floe.typography.metadata, color = Floe.colors.secondaryLabel)
        SelectionContainer {
            FloeText(value, style = Floe.typography.metadata.copy(fontFamily = FontFamily.Monospace), color = Floe.colors.label)
        }
    }
}

@Composable
private fun StudioDeliveryBatchDetails(
    batch: StudioDeliveryBatch,
    freshness: StudioDeliveryFreshnessResult?,
) {
    val none = stringResource(R.string.delivery_freshness_none)
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        batch.projectId?.let { DeliveryDetailRow(stringResource(R.string.delivery_freshness_project_id), it) }
        DeliveryDetailRow(stringResource(R.string.delivery_freshness_review_token), batch.revision ?: none)
        batch.snapshot?.let { snapshot ->
            DeliveryDetailRow(stringResource(R.string.delivery_freshness_delivery_rev), snapshot.savedRevision)
            DeliveryDetailRow(stringResource(R.string.delivery_freshness_snapshot_digest), snapshot.sha256)
        }
        freshness?.sourceLabel?.let { DeliveryDetailRow(stringResource(R.string.delivery_freshness_source_file), it) }
        freshness?.sourceRevisionLabel?.let { DeliveryDetailRow(stringResource(R.string.delivery_freshness_source_rev), it) }
        FloeText(
            stringResource(R.string.delivery_freshness_reverify_local),
            style = Floe.typography.metadata,
            color = Floe.colors.secondaryLabel,
        )
    }
}

@Composable
private fun StudioDeliveryPcbModelSection(report: StudioDeliveryEdaModelReport) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (report.referencedCount == 0) {
            FloeText(
                stringResource(R.string.delivery_freshness_pcb_models_none),
                style = Floe.typography.metadata,
                color = Floe.colors.secondaryLabel,
            )
            return@Column
        }
        val complete = report.missingCount == 0 && report.unpinnedCount == 0 && !report.hasBlockingAmbiguity
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            IconGlyph(
                icon = if (complete) FloeIcons.CheckCircle else FloeIcons.WarningTriangle,
                tint = if (complete) Floe.colors.success else Floe.colors.pending,
                size = 15.dp,
            )
            FloeText(
                text = buildString {
                    append(stringResource(R.string.delivery_freshness_pcb_models, report.embeddedCount, report.referencedCount))
                    if (report.missingCount > 0) {
                        append(" · ").append(stringResource(R.string.delivery_freshness_pcb_models_missing, report.missingCount))
                    }
                    if (report.unpinnedCount > 0) {
                        append(" · ").append(stringResource(R.string.delivery_freshness_pcb_models_unpinned, report.unpinnedCount))
                    }
                },
                style = Floe.typography.metadata,
                color = if (complete) Floe.colors.success else Floe.colors.label,
            )
        }
        if (complete) {
            FloeText(
                stringResource(R.string.delivery_freshness_pcb_models_complete),
                style = Floe.typography.metadata,
                color = Floe.colors.secondaryLabel,
            )
        } else {
            report.models.take(12).forEach { model ->
                val stateRes = when (model.state) {
                    StudioDeliveryEdaModelState.EMBEDDED -> R.string.delivery_freshness_pcb_model_state_embedded
                    StudioDeliveryEdaModelState.MISSING -> R.string.delivery_freshness_pcb_model_state_missing
                    StudioDeliveryEdaModelState.UNPINNED -> R.string.delivery_freshness_pcb_model_state_unpinned
                    StudioDeliveryEdaModelState.AMBIGUOUS -> R.string.delivery_freshness_pcb_model_state_ambiguous
                }
                val users = model.usedBy.take(4).joinToString(", ")
                FloeText(
                    text = "${model.fileName} · ${stringResource(stateRes)}" + if (users.isEmpty()) "" else " ($users)",
                    style = Floe.typography.metadata,
                    color = if (model.state == StudioDeliveryEdaModelState.EMBEDDED) {
                        Floe.colors.secondaryLabel
                    } else {
                        Floe.colors.label
                    },
                )
            }
        }
    }
}

@Composable
private fun StudioDeliverySourceCheckSheet(
    check: StudioDeliverySourceCheckResult?,
    batches: List<StudioDeliveryBatch>,
    onDismiss: () -> Unit,
) {
    FloeActionSheet(
        visible = check != null,
        onDismiss = onDismiss,
        maxCardWidth = 560.dp,
    ) {
        if (check != null) {
            val batch = batches.firstOrNull { it.id == check.batchId }
            val chinese = LocalConfiguration.current.locales.let { it.size() > 0 && it[0].language == "zh" }
            val (statusRes, tone) = freshnessBadge(check.result.status)
            val none = stringResource(R.string.delivery_freshness_none)
            Column(
                Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                FloeText(stringResource(R.string.delivery_freshness_source_check_title), style = Floe.typography.toolbarTitle)
                if (batch != null) {
                    FloeText(batch.title, style = Floe.typography.bodyEmphasized, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                FloeBadgePill(stringResource(statusRes), tone)
                FloeText(check.result.localized(chinese), style = Floe.typography.body, color = Floe.colors.label)
                FloeDivider()
                DeliveryDetailRow(stringResource(R.string.delivery_freshness_source_file), check.source.label)
                DeliveryDetailRow(
                    stringResource(R.string.delivery_freshness_delivery_rev),
                    check.result.deliveryRevisionLabel ?: none,
                )
                DeliveryDetailRow(
                    stringResource(R.string.delivery_freshness_source_rev),
                    check.result.sourceRevisionLabel ?: none,
                )
                check.source.modelReport?.let { StudioDeliveryPcbModelSection(it) }
                FloeCapsuleButton(label = stringResource(R.string.close), onClick = onDismiss)
            }
        }
    }
}

private sealed interface DeliveryPdfPages {
    data object Loading : DeliveryPdfPages
    data class Ready(val bitmaps: List<ImageBitmap>, val totalPages: Int) : DeliveryPdfPages
    data object Failed : DeliveryPdfPages
}

@Composable
private fun StudioDeliveryPreviewSheet(
    preview: StudioDeliveryPreview?,
    loading: Boolean,
    onDismiss: () -> Unit,
    onShare: (StudioDeliveryExportSource) -> Unit,
    onOpenWith: (StudioDeliveryExportSource) -> Unit,
    onSaveCopy: (StudioDeliveryExportSource) -> Unit,
) {
    FloeActionSheet(
        visible = preview != null || loading,
        onDismiss = onDismiss,
        maxCardWidth = 760.dp,
    ) {
        Column(
            Modifier.fillMaxWidth().padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            when {
                loading -> Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    FloeActivityIndicator()
                    FloeText(stringResource(R.string.space_files_busy_preview), style = Floe.typography.metadata)
                }
                preview != null -> {
                    FloeText(
                        preview.name,
                        style = Floe.typography.toolbarTitle,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                    FloeText(
                        formatDeliveryBytes(preview.bytes),
                        style = Floe.typography.metadata,
                        color = Floe.colors.secondaryLabel,
                    )
                    when (preview) {
                        is StudioDeliveryPreview.Text -> Box(
                            Modifier.fillMaxWidth().heightIn(max = 440.dp).verticalScroll(rememberScrollState()),
                        ) {
                            SelectionContainer {
                                FloeText(
                                    preview.text.ifEmpty { stringResource(R.string.space_files_preview_empty) },
                                    style = Floe.typography.metadata.copy(fontFamily = FontFamily.Monospace),
                                )
                            }
                        }
                        is StudioDeliveryPreview.Image -> {
                            val screen = LocalConfiguration.current
                            val density = LocalDensity.current.density
                            val maxEdge = (maxOf(screen.screenWidthDp, screen.screenHeightDp) * density * 0.85f)
                                .toInt().coerceIn(640, 1600)
                            val bitmap by produceState<ImageBitmap?>(null, preview.file, maxEdge) {
                                value = withContext(Dispatchers.IO) { decodeDeliveryImage(preview.file, maxEdge) }
                            }
                            if (bitmap != null) {
                                Image(
                                    bitmap = bitmap!!,
                                    contentDescription = preview.name,
                                    modifier = Modifier.fillMaxWidth().heightIn(max = 440.dp),
                                    contentScale = ContentScale.Fit,
                                )
                            } else {
                                FloeText(stringResource(R.string.space_files_preview_unavailable), style = Floe.typography.body)
                            }
                        }
                        is StudioDeliveryPreview.Pdf -> {
                            val pages by produceState<DeliveryPdfPages>(DeliveryPdfPages.Loading, preview.file) {
                                value = withContext(Dispatchers.IO) { renderDeliveryPdf(preview.file) }
                            }
                            when (val current = pages) {
                                DeliveryPdfPages.Loading -> FloeActivityIndicator()
                                DeliveryPdfPages.Failed -> FloeText(
                                    stringResource(R.string.space_files_preview_unavailable),
                                    style = Floe.typography.body,
                                )
                                is DeliveryPdfPages.Ready -> Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                    current.bitmaps.forEach { page ->
                                        Image(
                                            bitmap = page,
                                            contentDescription = preview.name,
                                            modifier = Modifier.fillMaxWidth().heightIn(max = 480.dp),
                                            contentScale = ContentScale.Fit,
                                        )
                                    }
                                    if (current.totalPages > current.bitmaps.size) {
                                        FloeText(
                                            stringResource(
                                                R.string.delivery_compare_truncated,
                                                current.bitmaps.size,
                                                current.totalPages,
                                            ),
                                            style = Floe.typography.metadata,
                                            color = Floe.colors.secondaryLabel,
                                        )
                                    }
                                }
                            }
                        }
                        is StudioDeliveryPreview.Binary -> Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            FloeText(
                                stringResource(R.string.space_files_preview_unavailable),
                                style = Floe.typography.bodyEmphasized,
                            )
                            FloeText(
                                "${preview.mimeType} · SHA-256 ${preview.sha256.take(16)}…",
                                style = Floe.typography.metadata,
                                color = Floe.colors.secondaryLabel,
                            )
                        }
                    }
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        FloeCapsuleButton(
                            label = stringResource(R.string.delivery_share),
                            onClick = { onShare(preview.source) },
                            modifier = Modifier.widthIn(min = 140.dp),
                            prominent = true,
                        )
                        FloeCapsuleButton(
                            label = stringResource(R.string.delivery_open_with),
                            onClick = { onOpenWith(preview.source) },
                            modifier = Modifier.widthIn(min = 140.dp),
                        )
                        FloeCapsuleButton(
                            label = stringResource(R.string.delivery_save_to_folder),
                            onClick = {
                                onDismiss()
                                onSaveCopy(preview.source)
                            },
                            modifier = Modifier.widthIn(min = 140.dp),
                        )
                    }
                    FloeCapsuleButton(label = stringResource(R.string.close), onClick = onDismiss)
                }
                else -> FloeCapsuleButton(label = stringResource(R.string.close), onClick = onDismiss)
            }
        }
    }
}

@Composable
private fun DeliveryTextAction(
    label: String,
    onClick: () -> Unit,
    enabled: Boolean = true,
) {
    Box(
        modifier = Modifier
            .heightIn(min = FloeLayout.MinimumTarget)
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .padding(horizontal = 4.dp),
        contentAlignment = Alignment.Center,
    ) {
        FloeText(
            text = label,
            style = Floe.typography.bodyEmphasized,
            color = if (enabled) Floe.colors.accent else Floe.colors.tertiaryLabel,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

@Composable
private fun noticeText(notice: StudioDeliveryNotice): String? = when (notice) {
    StudioDeliveryNotice.PickCancelled -> stringResource(R.string.delivery_error_cancelled)
    is StudioDeliveryNotice.Imported -> when {
        notice.deduplicated -> stringResource(R.string.delivery_notice_deduplicated)
        notice.keptAlongsideExisting -> stringResource(R.string.delivery_notice_kept_alongside)
        else -> stringResource(R.string.delivery_notice_imported)
    }
    is StudioDeliveryNotice.SnapshotRestored -> stringResource(R.string.delivery_notice_snapshot_restored, notice.title)
    is StudioDeliveryNotice.PinChanged -> stringResource(
        if (notice.pinned) R.string.delivery_notice_pinned else R.string.delivery_notice_unpinned,
    )
    is StudioDeliveryNotice.Exported -> stringResource(
        if (notice.readbackVerified) R.string.delivery_exported_verified else R.string.delivery_exported_unverified,
        notice.name,
    )
    is StudioDeliveryNotice.Failed -> stringResource(deliveryProblemRes(notice.problem))
}

@Composable
private fun deliveryProblemRes(problem: StudioDeliveryProblem): Int = when (problem) {
    StudioDeliveryProblem.UNSUPPORTED_FILE -> R.string.delivery_error_unsupported_file
    StudioDeliveryProblem.INVALID_ZIP -> R.string.delivery_error_invalid_zip
    StudioDeliveryProblem.UNSAFE_PATH -> R.string.delivery_error_unsafe_path
    StudioDeliveryProblem.UNSUPPORTED_SCHEMA -> R.string.delivery_error_unsupported_schema
    StudioDeliveryProblem.INVALID_MANIFEST -> R.string.delivery_error_invalid_manifest
    StudioDeliveryProblem.REPORT_INVALID -> R.string.delivery_error_report_invalid
    StudioDeliveryProblem.DIGEST_MISMATCH -> R.string.delivery_error_digest_mismatch
    StudioDeliveryProblem.SOURCE_CHANGED -> R.string.delivery_error_source_changed
    StudioDeliveryProblem.TOO_LARGE -> R.string.delivery_error_too_large
    StudioDeliveryProblem.STORAGE_UNAVAILABLE -> R.string.delivery_error_storage
    StudioDeliveryProblem.DUPLICATE_OR_CONFLICT -> R.string.delivery_error_conflict
    StudioDeliveryProblem.SNAPSHOT_MISSING -> R.string.delivery_error_snapshot_missing
    StudioDeliveryProblem.SNAPSHOT_INVALID -> R.string.delivery_error_snapshot_invalid
    StudioDeliveryProblem.SNAPSHOT_TOO_LARGE -> R.string.delivery_error_snapshot_too_large
    StudioDeliveryProblem.FOREIGN_PROJECT -> R.string.delivery_error_foreign_project
    StudioDeliveryProblem.GRANT_REVOKED -> R.string.delivery_error_grant_revoked
    StudioDeliveryProblem.CANCELLED -> R.string.delivery_error_cancelled
    StudioDeliveryProblem.IO -> R.string.delivery_error_io
}

@Composable
private fun snapshotStatusText(batch: StudioDeliveryBatch): String {
    val snapshot = batch.snapshot
    if (snapshot != null) {
        return stringResource(
            if (snapshot.includesUnsaved) R.string.delivery_snapshot_restorable
            else R.string.delivery_snapshot_saved_only,
        )
    }
    return when (batch.snapshotIssue) {
        "expired" -> stringResource(R.string.delivery_snapshot_expired)
        "unsavedChanges" -> stringResource(R.string.delivery_snapshot_unsaved)
        "overLimit" -> stringResource(R.string.delivery_snapshot_over_limit)
        else -> stringResource(R.string.delivery_snapshot_not_included)
    }
}

@Composable
private fun areaLabel(area: StudioDeliveryArea): String = stringResource(
    when (area) {
        StudioDeliveryArea.CAD -> R.string.delivery_area_cad
        StudioDeliveryArea.CAM -> R.string.delivery_area_cam
        StudioDeliveryArea.PRINT -> R.string.delivery_area_print
        StudioDeliveryArea.PCB -> R.string.delivery_area_pcb
        StudioDeliveryArea.UNKNOWN -> R.string.delivery_area_unknown
    },
)

@Composable
private fun sectionTitle(category: StudioDeliveryComparison.Category): String = stringResource(
    when (category) {
        StudioDeliveryComparison.Category.PARAMETERS -> R.string.delivery_section_parameters
        StudioDeliveryComparison.Category.ASSETS -> R.string.delivery_section_assets
        StudioDeliveryComparison.Category.OPERATIONS -> R.string.delivery_section_operations
        StudioDeliveryComparison.Category.ISSUES -> R.string.delivery_section_issues
        StudioDeliveryComparison.Category.FILES -> R.string.delivery_section_files
    },
)

private fun formatDeliveryDate(millis: Long): String =
    DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(millis))

private fun formatDeliveryBytes(bytes: Long): String = StudioDeliveryNames.run {
    when {
        bytes < 1024 -> "$bytes B"
        bytes < 1024 * 1024 -> "%.1f KB".format(bytes / 1024.0)
        bytes < 1024L * 1024 * 1024 -> "%.1f MB".format(bytes / (1024.0 * 1024))
        else -> "%.2f GB".format(bytes / (1024.0 * 1024 * 1024))
    }
}

private fun decodeDeliveryImage(file: File, maxEdge: Int): ImageBitmap? = runCatching {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(file.path, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return@runCatching null
    var sample = 1
    while (bounds.outWidth / sample > maxEdge || bounds.outHeight / sample > maxEdge) sample *= 2
    BitmapFactory.decodeFile(file.path, BitmapFactory.Options().apply { inSampleSize = sample })?.asImageBitmap()
}.getOrNull()

/** Bounded on-device PDF preview via platform [PdfRenderer] (up to 10 pages). */
private fun renderDeliveryPdf(file: File): DeliveryPdfPages {
    var pfd: ParcelFileDescriptor? = null
    var renderer: PdfRenderer? = null
    val bitmaps = ArrayList<ImageBitmap>()
    return try {
        pfd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
        val pdf = PdfRenderer(pfd)
        renderer = pdf
        val total = pdf.pageCount
        for (index in 0 until minOf(total, 10)) {
            val page = pdf.openPage(index)
            try {
                if (page.width <= 0 || page.height <= 0) continue
                val scale = minOf(1.5f, 1200f / page.width, 1600f / page.height).coerceIn(0.2f, 1.5f)
                val w = (page.width * scale).roundToInt().coerceAtLeast(1)
                val h = (page.height * scale).roundToInt().coerceAtLeast(1)
                if (w.toLong() * h.toLong() > 4_000_000L) continue
                val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                bitmap.eraseColor(Color.WHITE)
                page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                bitmaps += bitmap.asImageBitmap()
            } finally {
                runCatching { page.close() }
            }
        }
        DeliveryPdfPages.Ready(bitmaps, total)
    } catch (_: Throwable) {
        DeliveryPdfPages.Failed
    } finally {
        runCatching { renderer?.close() }
        runCatching { pfd?.close() }
    }
}

private suspend fun stageDeliveryUri(
    context: Context,
    controller: StudioDeliveryController,
    source: StudioDeliveryExportSource,
): Uri? = withContext(Dispatchers.IO) {
    runCatching {
        val store = controller.store
        val file = when (source) {
            is StudioDeliveryExportSource.Member -> store.verifiedMemberFile(source.batchId, source.member)
            is StudioDeliveryExportSource.RestoredArchive -> store.restoredArchiveFile(source.copyId)
            is StudioDeliveryExportSource.RestoredFile -> store.restoredContentFile(source.copyId, source.relativePath)
        }
        val staged = StudioDeliveryHost.stageForSharing(context, file, source.displayName)
        FileProvider.getUriForFile(context, "${context.packageName}.externaledits", staged)
    }.getOrNull()
}
