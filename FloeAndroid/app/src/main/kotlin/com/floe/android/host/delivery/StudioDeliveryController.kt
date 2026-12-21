// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import com.floe.android.safgateway.PickRequestSpec
import com.floe.android.safgateway.SafCancelToken
import com.floe.android.safgateway.SafDocumentRef
import com.floe.android.safgateway.SafFailure
import com.floe.android.safgateway.SafGatewayService
import com.floe.android.safgateway.SafOperation
import com.floe.android.safgateway.SafOutcome
import com.floe.android.safgateway.SafPlatformBackend
import java.io.File
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal data class StudioDeliveryPick(
    val incarnation: Long,
    val spec: PickRequestSpec,
)

internal sealed interface StudioDeliveryExportSource {
    val displayName: String

    data class Member(val batchId: String, val member: StudioDeliveryMember) : StudioDeliveryExportSource {
        override val displayName: String get() = member.name
    }

    data class RestoredArchive(val copyId: String, override val displayName: String) : StudioDeliveryExportSource
    data class RestoredFile(val copyId: String, val relativePath: String, override val displayName: String) : StudioDeliveryExportSource
}

internal data class StudioDeliveryExportPick(
    val incarnation: Long,
    val spec: PickRequestSpec,
    val source: StudioDeliveryExportSource,
)

internal enum class StudioDeliveryBusy { IMPORT, PIN, COMPARE, RESTORE, EXPORT, SOURCE_CHECK }

internal data class StudioDeliverySourceCheckResult(
    val batchId: String,
    val source: StudioDeliverySourceRevision,
    val result: StudioDeliveryFreshnessResult,
)

internal sealed interface StudioDeliveryNotice {
    data class Imported(
        val batchId: String,
        val deduplicated: Boolean,
        val keptAlongsideExisting: Boolean,
    ) : StudioDeliveryNotice

    data class SnapshotRestored(
        val copyId: String,
        val title: String,
        val deduplicated: Boolean,
    ) : StudioDeliveryNotice

    data class PinChanged(val batchId: String, val pinned: Boolean) : StudioDeliveryNotice
    data class Exported(val name: String, val readbackVerified: Boolean) : StudioDeliveryNotice
    data class Failed(val problem: StudioDeliveryProblem, val detail: String? = null) : StudioDeliveryNotice
    data object PickCancelled : StudioDeliveryNotice
}

internal sealed interface StudioDeliveryPreview {
    val name: String
    val bytes: Long
    val source: StudioDeliveryExportSource

    data class Text(
        override val name: String,
        override val bytes: Long,
        val mimeType: String,
        val text: String,
        override val source: StudioDeliveryExportSource,
    ) : StudioDeliveryPreview

    data class Image(
        override val name: String,
        override val bytes: Long,
        val file: File,
        override val source: StudioDeliveryExportSource,
    ) : StudioDeliveryPreview

    data class Pdf(
        override val name: String,
        override val bytes: Long,
        val file: File,
        val pageCount: Int,
        override val source: StudioDeliveryExportSource,
    ) : StudioDeliveryPreview

    data class Binary(
        override val name: String,
        override val bytes: Long,
        val mimeType: String,
        val sha256: String,
        override val source: StudioDeliveryExportSource,
    ) : StudioDeliveryPreview
}

internal data class StudioDeliveryUiState(
    val loaded: Boolean = false,
    val batches: List<StudioDeliveryBatch> = emptyList(),
    val restoredCopies: List<StudioDeliveryRestoredCopy> = emptyList(),
    val areaFilter: StudioDeliveryArea? = null,
    val pick: StudioDeliveryPick? = null,
    val exportPick: StudioDeliveryExportPick? = null,
    val sourceCheckPick: StudioDeliveryPick? = null,
    val sourceCheckBatchId: String? = null,
    val sourceCheckResult: StudioDeliverySourceCheckResult? = null,
    val busy: StudioDeliveryBusy? = null,
    val notice: StudioDeliveryNotice? = null,
    val compareBaseId: String? = null,
    val comparison: StudioDeliveryComparison? = null,
    val preview: StudioDeliveryPreview? = null,
    val previewLoading: Boolean = false,
    val freshness: Map<String, StudioDeliveryFreshnessResult> = emptyMap(),
    val batchModels: Map<String, StudioDeliveryEdaModelReport> = emptyMap(),
) {
    val visibleBatches: List<StudioDeliveryBatch>
        get() = if (areaFilter == null) batches else batches.filter { it.area == areaFilter }
}

/**
 * Service-owned controller behind `StudioDeliverySheet` and the Space → Files
 * delivery action. Provider IO runs through the real `SafGatewayService`;
 * archive/PDF/snapshot verification and atomic commits run in [store].
 */
internal class StudioDeliveryController(
    private val service: SafGatewayService,
    private val backend: SafPlatformBackend,
    val store: StudioDeliveryStore,
    private val scope: CoroutineScope,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    /** Caller-owned cache directory for transient SAF working copies. */
    private val stagingRoot: File,
    val launchNamespace: String,
) {
    private val comparator = StudioDeliveryComparator(store)
    private val freshnessInspector = StudioDeliveryFreshnessInspector(store)
    private val _state = MutableStateFlow(StudioDeliveryUiState())
    val state: StateFlow<StudioDeliveryUiState> = _state

    private val started = AtomicBoolean(false)
    private val closed = AtomicBoolean(false)
    private val pickIncarnation = AtomicLong(0)
    private val previewGeneration = AtomicLong(0)
    private val operationMutex = Mutex()
    private val transientDir = File(stagingRoot, "delivery-imports")

    init {
        if (!transientDir.isDirectory) transientDir.mkdirs()
    }

    fun start() {
        if (closed.get()) return
        scope.launch(ioDispatcher) {
            if (started.compareAndSet(false, true)) {
                // Only on the first start of this controller generation: clear
                // orphaned SAF working copies left by a prior process death.
                transientDir.listFiles()?.forEach { file ->
                    if (file.isFile && !Files.isSymbolicLink(file.toPath())) file.delete()
                }
            }
            reloadInternal()
        }
    }

    fun revalidate() {
        if (closed.get() || !started.get()) return
        scope.launch(ioDispatcher) { reloadInternal() }
    }

    fun viewDetached() {
        previewGeneration.incrementAndGet()
        _state.update {
            it.copy(
                pick = null,
                exportPick = null,
                sourceCheckPick = null,
                sourceCheckBatchId = null,
                sourceCheckResult = null,
                preview = null,
                previewLoading = false,
            )
        }
    }

    fun close() {
        if (closed.compareAndSet(false, true)) {
            previewGeneration.incrementAndGet()
            scope.cancel()
        }
    }

    fun refresh() {
        if (closed.get()) return
        scope.launch(ioDispatcher) { reloadInternal() }
    }

    fun setAreaFilter(area: StudioDeliveryArea?) {
        _state.update { it.copy(areaFilter = area, compareBaseId = null, comparison = null) }
    }

    fun dismissNotice() {
        _state.update { it.copy(notice = null) }
    }

    // ------------------------------------------------------------------
    // Import (system picker or direct Space → Files row)
    // ------------------------------------------------------------------

    fun requestImport() {
        if (_state.value.busy != null || _state.value.pick != null) return
        val spec = service.grants.pickerForOpenDocument(StudioDeliveryFileKinds.pickerMimeTypes)
        _state.update {
            it.copy(
                pick = StudioDeliveryPick(pickIncarnation.incrementAndGet(), spec),
                notice = null,
            )
        }
    }

    fun cancelPicker(incarnation: Long) {
        _state.update { current ->
            if (current.pick?.incarnation == incarnation) current.copy(pick = null) else current
        }
    }

    fun onPickerResult(incarnation: Long, uriString: String?, flags: Int) {
        val pending = _state.value.pick?.takeIf { it.incarnation == incarnation } ?: return
        _state.update { it.copy(pick = null) }
        if (uriString.isNullOrBlank()) {
            _state.update { it.copy(notice = StudioDeliveryNotice.PickCancelled) }
            return
        }
        scope.launch(ioDispatcher) {
            val accepted = service.grants.acceptPickResult(pending.spec, uriString, flags)
            when (accepted) {
                is com.floe.android.safgateway.PickAcceptResult.Cancelled ->
                    _state.update { it.copy(notice = StudioDeliveryNotice.PickCancelled) }
                is com.floe.android.safgateway.PickAcceptResult.Rejected ->
                    _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.UNSUPPORTED_FILE, accepted.detail)) }
                is com.floe.android.safgateway.PickAcceptResult.Accepted -> {
                    val ref = SafDocumentRef(
                        tree = null,
                        documentId = backend.documentIdOf(accepted.uri),
                        parentDocumentId = null,
                        uri = accepted.uri,
                    )
                    importRefInternal(ref)
                }
            }
        }
    }

    /** Entry used by Space → Files when the user taps a delivery ZIP / Source snapshot. */
    fun importDocument(ref: SafDocumentRef) {
        if (closed.get()) return
        scope.launch(ioDispatcher) { importRefInternal(ref) }
    }

    private suspend fun importRefInternal(ref: SafDocumentRef) {
        if (!operationMutex.tryLock()) {
            _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.IO, "busy")) }
            return
        }
        try {
            _state.update { it.copy(busy = StudioDeliveryBusy.IMPORT, notice = null) }
            val meta = awaitProvider { cancel -> service.operations.metadata(ref, cancel) }
            val document = when (meta) {
                is SafOutcome.Success -> meta.value
                is SafOutcome.Failure -> {
                    publishFailure(meta)
                    return
                }
            }
            if (document.isVirtual || !StudioDeliveryFileKinds.isSupportedImportName(document.displayName)) {
                _state.update {
                    it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.UNSUPPORTED_FILE, document.displayName))
                }
                return
            }
            val staged = when (val outcome = awaitProvider { cancel ->
                service.operations.stageToWorkingCopy(ref, transientDir, StudioDeliveryLimits.MAX_ARCHIVE_BYTES, cancel)
            }) {
                is SafOutcome.Success -> outcome.value
                is SafOutcome.Failure -> {
                    publishFailure(outcome)
                    return
                }
            }
            try {
                val current = currentCoroutineContext()
                val result = withContext(ioDispatcher) {
                    if (StudioDeliveryFileKinds.isSnapshotName(staged.displayName)) {
                        store.importStandaloneSnapshot(staged.local.file, staged.displayName) { current.ensureActive() }
                    } else {
                        store.importZip(staged.local.file, staged.displayName) { current.ensureActive() }
                    }
                }
                reloadInternal()
                when (result) {
                    is StudioDeliveryImportResult.PackageImported -> _state.update {
                        it.copy(
                            notice = StudioDeliveryNotice.Imported(
                                batchId = result.batch.id,
                                deduplicated = result.deduplicated,
                                keptAlongsideExisting = result.keptAlongsideExisting,
                            ),
                        )
                    }
                    is StudioDeliveryImportResult.SnapshotImported -> _state.update {
                        it.copy(
                            notice = StudioDeliveryNotice.SnapshotRestored(
                                copyId = result.restoredCopy.id,
                                title = result.restoredCopy.title,
                                deduplicated = result.deduplicated,
                            ),
                        )
                    }
                }
            } catch (e: StudioDeliveryException) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(e.problem, e.detail)) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.IO, e.message)) }
            } finally {
                staged.local.file.delete()
            }
        } finally {
            operationMutex.unlock()
            _state.update { it.copy(busy = null) }
        }
    }

    // ------------------------------------------------------------------
    // Pin / Keep important versions
    // ------------------------------------------------------------------

    fun setPinned(batchId: String, pinned: Boolean, note: String? = null) {
        scope.launch(ioDispatcher) {
            if (!operationMutex.tryLock()) return@launch
            try {
                _state.update { it.copy(busy = StudioDeliveryBusy.PIN, notice = null) }
                val updated = store.setPinned(batchId, pinned, note)
                reloadInternal()
                _state.update { it.copy(notice = StudioDeliveryNotice.PinChanged(updated.id, updated.pinned)) }
            } catch (e: StudioDeliveryException) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(e.problem, e.detail)) }
            } catch (e: Exception) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.IO, e.message)) }
            } finally {
                operationMutex.unlock()
                _state.update { it.copy(busy = null) }
            }
        }
    }

    // ------------------------------------------------------------------
    // Version comparison
    // ------------------------------------------------------------------

    fun selectForComparison(batchId: String, chinese: Boolean) {
        val base = _state.value.compareBaseId
        if (base == null) {
            _state.update { it.copy(compareBaseId = batchId, comparison = null, notice = null) }
            return
        }
        if (base == batchId) return
        scope.launch(ioDispatcher) {
            if (!operationMutex.tryLock()) return@launch
            try {
                _state.update { it.copy(busy = StudioDeliveryBusy.COMPARE, notice = null) }
                val report = comparator.compare(base, batchId, chinese)
                _state.update { it.copy(compareBaseId = null, comparison = report) }
            } catch (e: StudioDeliveryException) {
                _state.update { it.copy(compareBaseId = null, notice = StudioDeliveryNotice.Failed(e.problem, e.detail)) }
            } catch (e: Exception) {
                _state.update { it.copy(compareBaseId = null, notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.IO, e.message)) }
            } finally {
                operationMutex.unlock()
                _state.update { it.copy(busy = null) }
            }
        }
    }

    fun cancelComparisonSelection() {
        _state.update { it.copy(compareBaseId = null) }
    }

    fun dismissComparison() {
        _state.update { it.copy(comparison = null) }
    }

    // ------------------------------------------------------------------
    // Independent snapshot restore
    // ------------------------------------------------------------------

    fun restoreSnapshot(batchId: String, title: String? = null) {
        scope.launch(ioDispatcher) {
            if (!operationMutex.tryLock()) return@launch
            try {
                _state.update { it.copy(busy = StudioDeliveryBusy.RESTORE, notice = null) }
                val copy = store.restoreSnapshot(batchId, title)
                reloadInternal()
                _state.update {
                    it.copy(notice = StudioDeliveryNotice.SnapshotRestored(copy.id, copy.title, deduplicated = false))
                }
            } catch (e: StudioDeliveryException) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(e.problem, e.detail)) }
            } catch (e: Exception) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.IO, e.message)) }
            } finally {
                operationMutex.unlock()
                _state.update { it.copy(busy = null) }
            }
        }
    }

    // ------------------------------------------------------------------
    // Preview (report, exported files, restored snapshot contents)
    // ------------------------------------------------------------------

    fun previewMember(batchId: String, member: StudioDeliveryMember) {
        val source = StudioDeliveryExportSource.Member(batchId, member)
        launchPreview(member.name, source)
    }

    fun previewRestoredArchive(copyId: String) {
        val copy = _state.value.restoredCopies.firstOrNull { it.id == copyId } ?: return
        launchPreview(copy.archiveName, StudioDeliveryExportSource.RestoredArchive(copyId, copy.archiveName))
    }

    fun previewRestoredFile(copyId: String, relativePath: String) {
        val name = relativePath.substringAfterLast('/')
        launchPreview(name, StudioDeliveryExportSource.RestoredFile(copyId, relativePath, name))
    }

    fun dismissPreview() {
        previewGeneration.incrementAndGet()
        _state.update { it.copy(preview = null, previewLoading = false) }
    }

    private fun launchPreview(name: String, source: StudioDeliveryExportSource) {
        val generation = previewGeneration.incrementAndGet()
        _state.update { it.copy(preview = null, previewLoading = true) }
        scope.launch(ioDispatcher) {
            val result = try {
                val file = when (source) {
                    is StudioDeliveryExportSource.Member -> store.verifiedMemberFile(source.batchId, source.member)
                    is StudioDeliveryExportSource.RestoredArchive -> store.restoredArchiveFile(source.copyId)
                    is StudioDeliveryExportSource.RestoredFile -> store.restoredContentFile(source.copyId, source.relativePath)
                }
                buildPreview(name, file, source)
            } catch (e: StudioDeliveryException) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(e.problem, e.detail)) }
                null
            } catch (e: Exception) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.IO, e.message)) }
                null
            }
            if (generation == previewGeneration.get()) {
                _state.update { it.copy(preview = result, previewLoading = false) }
            }
        }
    }

    private fun buildPreview(name: String, file: File, source: StudioDeliveryExportSource): StudioDeliveryPreview {
        val lower = name.lowercase()
        val ext = StudioDeliveryFileKinds.extensionOf(lower)
        val size = file.length()
        if (ext == "pdf") {
            val bytes = file.readBytes()
            val manifest = (source as? StudioDeliveryExportSource.Member)?.let { s ->
                runCatching { store.loadBatch(s.batchId).manifest }.getOrNull()
            }
            val pages = if (manifest != null) {
                StudioDeliveryReport.inspect(bytes, manifest.revision, manifest.projectId, manifest.draft, manifest.language).pageCount
            } else {
                0
            }
            return StudioDeliveryPreview.Pdf(name, size, file, pages, source)
        }
        if (ext in setOf("png", "jpg", "jpeg", "webp", "gif", "bmp") && size in 1..64L * 1024 * 1024) {
            return StudioDeliveryPreview.Image(name, size, file, source)
        }
        if (ext in TEXT_PREVIEW_EXTENSIONS && size in 0..StudioDeliveryLimits.TEXT_PREVIEW_LIMIT.toLong()) {
            val text = decodeStrictUtf8(file.readBytes())
            if (text != null) {
                return StudioDeliveryPreview.Text(name, size, StudioDeliveryFileKinds.mimeFor(name), text, source)
            }
        }
        return StudioDeliveryPreview.Binary(
            name = name,
            bytes = size,
            mimeType = StudioDeliveryFileKinds.mimeFor(name),
            sha256 = StudioDeliveryZip.sha256File(file, StudioDeliveryLimits.MAX_MEMBER_BYTES).second,
            source = source,
        )
    }

    // ------------------------------------------------------------------
    // Export to user-chosen SAF destination (ACTION_CREATE_DOCUMENT)
    // ------------------------------------------------------------------

    fun requestExport(source: StudioDeliveryExportSource) {
        if (_state.value.busy != null || _state.value.exportPick != null) return
        val suggested = source.displayName.substringAfterLast('/').ifBlank { "Delivery.bin" }
        if (!StudioDeliveryNames.isValidDisplayName(suggested)) {
            _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.UNSAFE_PATH, suggested)) }
            return
        }
        val spec = service.grants.pickerForCreateDocument(StudioDeliveryFileKinds.mimeFor(suggested), suggested)
        _state.update {
            it.copy(exportPick = StudioDeliveryExportPick(pickIncarnation.incrementAndGet(), spec, source), notice = null)
        }
    }

    fun cancelExportPicker(incarnation: Long) {
        _state.update { current ->
            if (current.exportPick?.incarnation == incarnation) current.copy(exportPick = null) else current
        }
    }

    fun onExportPickerResult(incarnation: Long, uriString: String?, flags: Int) {
        val pending = _state.value.exportPick?.takeIf { it.incarnation == incarnation } ?: return
        _state.update { it.copy(exportPick = null) }
        if (uriString.isNullOrBlank()) {
            _state.update { it.copy(notice = StudioDeliveryNotice.PickCancelled) }
            return
        }
        scope.launch(ioDispatcher) {
            if (!operationMutex.tryLock()) return@launch
            try {
                _state.update { it.copy(busy = StudioDeliveryBusy.EXPORT, notice = null) }
                val accepted = service.grants.acceptPickResult(pending.spec, uriString, flags)
                if (accepted !is com.floe.android.safgateway.PickAcceptResult.Accepted) {
                    _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.GRANT_REVOKED)) }
                    return@launch
                }
                val ref = SafDocumentRef(
                    tree = null,
                    documentId = backend.documentIdOf(accepted.uri),
                    parentDocumentId = null,
                    uri = accepted.uri,
                )
                val sourceFile = when (val s = pending.source) {
                    is StudioDeliveryExportSource.Member -> store.verifiedMemberFile(s.batchId, s.member)
                    is StudioDeliveryExportSource.RestoredArchive -> store.restoredArchiveFile(s.copyId)
                    is StudioDeliveryExportSource.RestoredFile -> store.restoredContentFile(s.copyId, s.relativePath)
                }
                val expectedSha = StudioDeliveryZip.sha256File(sourceFile, StudioDeliveryLimits.MAX_ARCHIVE_BYTES).second
                val verified = writeAndVerifyProvider(ref, sourceFile, expectedSha)
                _state.update {
                    it.copy(notice = StudioDeliveryNotice.Exported(pending.source.displayName, verified))
                }
            } catch (e: StudioDeliveryException) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(e.problem, e.detail)) }
            } catch (e: Exception) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.IO, e.message)) }
            } finally {
                operationMutex.unlock()
                _state.update { it.copy(busy = null) }
            }
        }
    }

    private suspend fun writeAndVerifyProvider(ref: SafDocumentRef, source: File, expectedSha: String): Boolean {
        val written = awaitProvider { cancel ->
            when (val open = backend.openWriteTruncate(ref, cancel)) {
                is com.floe.android.safgateway.WriteOpen.NotFound -> SafOutcome.failure(SafFailure.NotFound)
                is com.floe.android.safgateway.WriteOpen.UnsupportedMode ->
                    SafOutcome.failure(SafFailure.Unsupported("provider does not support truncate-write on the new document"))
                is com.floe.android.safgateway.WriteOpen.Opened -> {
                    try {
                        open.output.use { out ->
                            source.inputStream().buffered(64 * 1024).use { input ->
                                val buffer = ByteArray(64 * 1024)
                                while (true) {
                                    cancel.ensureActive()
                                    val count = input.read(buffer)
                                    if (count < 0) break
                                    if (count > 0) out.write(buffer, 0, count)
                                }
                            }
                        }
                        SafOutcome.success(true)
                    } catch (e: Exception) {
                        SafOutcome.failure(SafFailure.Io(e.message ?: "write failed"))
                    }
                }
            }
        }
        if (written is SafOutcome.Failure) throw StudioDeliveryException(StudioDeliveryProblem.IO, written.detail)
        val digest = MessageDigest.getInstance("SHA-256")
        var total = 0L
        val read = awaitProvider { cancel ->
            service.operations.streamRead(ref, StudioDeliveryLimits.MAX_ARCHIVE_BYTES, null, cancel) { chunk, count ->
                digest.update(chunk, 0, count)
                total += count
            }
        }
        if (read is SafOutcome.Failure) return false
        return total == source.length() && StudioDeliveryZip.run { digest.digest().toHex() } == expectedSha
    }

    // ------------------------------------------------------------------
    // Design-source freshness check (read-only; never mutates history)
    // ------------------------------------------------------------------

    fun requestSourceCheck(batchId: String) {
        if (_state.value.busy != null || _state.value.pick != null || _state.value.sourceCheckPick != null) return
        val batch = _state.value.batches.firstOrNull { it.id == batchId } ?: return
        if (batch.projectId == null) return
        val spec = service.grants.pickerForOpenDocument(StudioDeliveryFileKinds.pickerMimeTypes)
        _state.update {
            it.copy(
                sourceCheckPick = StudioDeliveryPick(pickIncarnation.incrementAndGet(), spec),
                sourceCheckBatchId = batchId,
                sourceCheckResult = null,
                notice = null,
            )
        }
    }

    fun cancelSourceCheckPicker(incarnation: Long) {
        _state.update { current ->
            if (current.sourceCheckPick?.incarnation == incarnation) {
                current.copy(sourceCheckPick = null, sourceCheckBatchId = null)
            } else {
                current
            }
        }
    }

    fun onSourceCheckPickerResult(incarnation: Long, uriString: String?, flags: Int) {
        val current = _state.value
        val pending = current.sourceCheckPick?.takeIf { it.incarnation == incarnation } ?: return
        val batchId = current.sourceCheckBatchId ?: return
        _state.update { it.copy(sourceCheckPick = null, sourceCheckBatchId = null) }
        if (uriString.isNullOrBlank()) {
            _state.update { it.copy(notice = StudioDeliveryNotice.PickCancelled) }
            return
        }
        scope.launch(ioDispatcher) {
            if (!operationMutex.tryLock()) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.IO, "busy")) }
                return@launch
            }
            var stagedFile: File? = null
            try {
                _state.update { it.copy(busy = StudioDeliveryBusy.SOURCE_CHECK, notice = null) }
                val accepted = service.grants.acceptPickResult(pending.spec, uriString, flags)
                if (accepted !is com.floe.android.safgateway.PickAcceptResult.Accepted) {
                    _state.update {
                        it.copy(
                            notice = if (accepted is com.floe.android.safgateway.PickAcceptResult.Cancelled) {
                                StudioDeliveryNotice.PickCancelled
                            } else {
                                StudioDeliveryNotice.Failed(StudioDeliveryProblem.GRANT_REVOKED)
                            },
                        )
                    }
                    return@launch
                }
                val ref = SafDocumentRef(
                    tree = null,
                    documentId = backend.documentIdOf(accepted.uri),
                    parentDocumentId = null,
                    uri = accepted.uri,
                )
                val meta = awaitProvider { cancel -> service.operations.metadata(ref, cancel) }
                val document = when (meta) {
                    is SafOutcome.Success -> meta.value
                    is SafOutcome.Failure -> {
                        publishFailure(meta)
                        return@launch
                    }
                }
                if (document.isVirtual || !StudioDeliveryFileKinds.isSnapshotName(document.displayName)) {
                    _state.update {
                        it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.UNSUPPORTED_FILE, document.displayName))
                    }
                    return@launch
                }
                val staged = when (val outcome = awaitProvider { cancel ->
                    service.operations.stageToWorkingCopy(ref, transientDir, StudioDeliveryLimits.MAX_SNAPSHOT_BYTES, cancel)
                }) {
                    is SafOutcome.Success -> outcome.value
                    is SafOutcome.Failure -> {
                        publishFailure(outcome)
                        return@launch
                    }
                }
                stagedFile = staged.local.file
                val currentCoroutine = currentCoroutineContext()
                val outcome = withContext(ioDispatcher) {
                    val targetBatch = store.loadBatch(batchId)
                    val inspection = freshnessInspector.inspectBatch(targetBatch, currentCoroutine::ensureActive)
                    val target = inspection.target
                        ?: throw StudioDeliveryException(StudioDeliveryProblem.SNAPSHOT_INVALID, "unreadable delivery")
                    val source = freshnessInspector.inspectSourceFile(staged.local.file, staged.displayName, currentCoroutine::ensureActive)
                    if (source.projectId != target.projectId) {
                        throw StudioDeliveryException(StudioDeliveryProblem.FOREIGN_PROJECT, "source project mismatch")
                    }
                    val result = StudioDeliveryFreshness.evaluate(target, source)
                    StudioDeliverySourceCheckResult(batchId, source, result)
                }
                _state.update {
                    it.copy(
                        sourceCheckResult = outcome,
                        freshness = it.freshness + (batchId to outcome.result),
                        batchModels = if (outcome.result.status == StudioDeliveryFreshnessStatus.CONSISTENT && outcome.source.modelReport != null) {
                            it.batchModels + (batchId to outcome.source.modelReport)
                        } else {
                            it.batchModels
                        },
                    )
                }
            } catch (e: StudioDeliveryException) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(e.problem, e.detail)) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(notice = StudioDeliveryNotice.Failed(StudioDeliveryProblem.IO, e.message)) }
            } finally {
                stagedFile?.delete()
                operationMutex.unlock()
                _state.update { it.copy(busy = null) }
            }
        }
    }

    fun dismissSourceCheckResult() {
        _state.update { it.copy(sourceCheckResult = null) }
    }

    // ------------------------------------------------------------------
    // Shared internals
    // ------------------------------------------------------------------

    private fun reloadInternal() {
        val batches = store.listBatches()
        val copies = store.listRestoredCopies()
        val inspections = HashMap<String, StudioDeliveryBatchInspection>()
        val batchModels = HashMap<String, StudioDeliveryEdaModelReport>()
        for (batch in batches) {
            val inspection = runCatching { freshnessInspector.inspectBatch(batch) }.getOrNull() ?: continue
            inspections[batch.id] = inspection
            inspection.target?.modelReport?.let { report -> batchModels[batch.id] = report }
        }
        val copySources = copies.mapNotNull { copy ->
            runCatching { freshnessInspector.inspectRestoredCopy(copy) }.getOrNull()
        }
        val batchSources = inspections.values.mapNotNull { it.ownSource }
        val allSources = copySources + batchSources
        val freshness = HashMap<String, StudioDeliveryFreshnessResult>()
        for ((id, inspection) in inspections) {
            val target = inspection.target ?: continue
            freshness[id] = freshnessInspector.bestLocalFreshness(target, allSources).second
        }
        _state.update {
            it.copy(
                loaded = true,
                batches = batches,
                restoredCopies = copies,
                compareBaseId = it.compareBaseId?.takeIf { id -> batches.any { b -> b.id == id } },
                sourceCheckResult = it.sourceCheckResult?.takeIf { r -> batches.any { b -> b.id == r.batchId } },
                freshness = freshness + (it.sourceCheckResult?.let { r -> mapOf(r.batchId to r.result) } ?: emptyMap()),
                batchModels = batchModels,
            )
        }
    }

    private fun publishFailure(outcome: SafOutcome.Failure<*>) {
        val problem = when (outcome.failure) {
            is SafFailure.Revoked, is SafFailure.GrantMissing, is SafFailure.RePickRequired -> StudioDeliveryProblem.GRANT_REVOKED
            is SafFailure.Cancelled -> StudioDeliveryProblem.CANCELLED
            is SafFailure.SizeLimitExceeded -> StudioDeliveryProblem.TOO_LARGE
            is SafFailure.Unsupported -> StudioDeliveryProblem.UNSUPPORTED_FILE
            is SafFailure.Conflict -> StudioDeliveryProblem.SOURCE_CHANGED
            else -> StudioDeliveryProblem.IO
        }
        _state.update { it.copy(notice = StudioDeliveryNotice.Failed(problem, outcome.detail ?: outcome.failure.code)) }
    }

    private suspend fun <T> awaitProvider(block: (SafCancelToken) -> SafOutcome<T>): SafOutcome<T> {
        val caller = currentCoroutineContext()
        val operation: SafOperation<T> = try {
            withContext(ioDispatcher) { service.submit(block) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            return SafOutcome.failure(SafFailure.Failed(error.message ?: "gateway admission closed"))
        }
        return withContext(NonCancellable + ioDispatcher) {
            val watch = launch(Dispatchers.Default) {
                while (!operation.isDone) {
                    if (!caller.isActive) operation.cancel()
                    delay(20L)
                }
            }
            try {
                operation.await()
            } finally {
                watch.cancel()
            }
        }
    }

    private fun decodeStrictUtf8(bytes: ByteArray): String? {
        if (bytes.isEmpty()) return ""
        if (bytes.any { it == 0.toByte() }) return null
        return runCatching {
            Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes))
                .toString()
        }.getOrNull()
    }

    companion object {
        private val TEXT_PREVIEW_EXTENSIONS = setOf(
            "txt", "md", "markdown", "json", "csv", "tsv", "xml", "yaml", "yml", "log",
            "nc", "gcode", "dxf", "gbr", "drl", "svg", "ini", "toml", "cfg", "py", "sh",
        )
    }
}
