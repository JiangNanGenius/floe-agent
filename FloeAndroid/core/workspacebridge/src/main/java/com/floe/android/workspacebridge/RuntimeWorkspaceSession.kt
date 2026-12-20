// SPDX-License-Identifier: MPL-2.0
package com.floe.android.workspacebridge

import android.content.Context
import android.os.IBinder
import android.os.Parcel
import android.os.ParcelFileDescriptor
import android.os.RemoteException
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructStat
import com.floe.android.runtimeipc.RuntimePackages
import com.floe.android.runtimeipc.RuntimePeerVerifier
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap

/**
 * The RUNTIME-side session: the only view a distinct-UID runtime process has
 * of one explicitly granted Core workspace. It holds an opaque grant Binder
 * (Main transports it beside foregroundPermit; nothing here can mint or
 * deserialize a grant from JSON), addresses entries ONLY by workspace-
 * relative paths + indexes, and never learns any Core absolute path.
 *
 * Insertion contract (Main):
 *  * `importBeforeLaunch` — after the native environment lease is acquired
 *    and BEFORE the Linux process launches. The lease destination is the
 *    STABLE `Workspaces/<projectUUID>` directory: a repeat import is
 *    transactional (journal-owned staging outside the destination + atomic
 *    move-aside/swap; cancel restores the prior workspace; un-synced prior
 *    bytes stay recoverable; independent unmarked data is never touched).
 *    After the fresh snapshot lands, paths ABSENT from it but proven
 *    previously synced (durable import manifest + successful-export ledger)
 *    are retired through the same journal: an exact unchanged copy follows
 *    the authoritative native deletion, while diverged bytes move to the
 *    owner-marked preserve tree and are reported as recoverable conflicts.
 *  * `exportAfterQuiescence` — AFTER the supervisor's whole-UID stop proof
 *    and BEFORE lease release/result completion (no output sync while Linux
 *    descendants can still mutate the workspace).
 *  * the Core foreground lease stays held across both (the grant DRAINS
 *    entered file transactions when Main's pump closes it before lease
 *    release).
 *
 * Failures/cancellation preserve the existing runtime workspace plus the
 * recoverable staged data on the Core side, and report conflict/unsynced
 * honestly — never CLI success when output never reached Core.
 */
class RuntimeWorkspaceSession(
    contextRuntime: Context,
    private val grant: IBinder,
    private val expectedProjectID: String,
    private val expectedRunID: String,
    destination: File,
    private val atomicInputMove: (File, Int, String) -> Int,
) : java.io.Closeable {

    private val context = contextRuntime.applicationContext
    private val destination: File = destination.canonicalFile
    private var budgets: WorkspaceBudgetsView? = null
    private var sessionKey: String? = null
    private var journalDirectory: File? = null
    private var imported = false
    private var exportSettled = false
    /** R3 preflight precommit guard input: the ACTUAL imported baseline
     *  representation (kind/size/contained link target per relative path),
     *  recorded from the same staged entries that were swapped into the
     *  destination. Memory-only, session-scoped, never a second pipeline. */
    private val importedBaseline = HashMap<String, WorkspaceMirrorEntry>()
    /** Complete latest successful-export proof, bound to the ACKed import
     * generation; null for additions-only transfers (they never export). */
    private var syncedLedger: WorkspaceSyncedLedger? = null

    // P03 running bidirectional delta state. `provenCurrent` is the exact
    // representation proven synced on BOTH sides (seeded from the ACKed
    // import, advanced after every live commit in EITHER direction). It is
    // what prevents an applied Core edit from echoing straight back to Core.
    private val provenCurrent = LinkedHashMap<String, WorkspaceSyncedProof>()
    // Only a walk hint. Uploads, swaps and deletion still verify actual bytes.
    private data class Stamp(val inode: Long, val bytes: Long, val ctime: Long, val nanos: Long)
    private val liveDigests = mutableMapOf<String, Pair<Stamp, String>>()
    private fun StructStat.liveStamp() = Stamp(st_ino, st_size, st_ctim.tv_sec, st_ctim.tv_nsec)
    private val liveStability = WorkspaceLiveSyncPlanner.StabilityTracker()
    private var liveTrashStore: WorkspaceTrashStore? = null
    private var livePassInFlight = false

    init {
        val packages = RuntimePackages.forRuntime(context.packageName)
        // Exact counterpart Core package UID + signature, BEFORE any async
        // work — a same-signer stranger or shared-UID package is refused.
        RuntimePeerVerifier(context).verifyPeer(packages.core)
        val dataRoot = context.dataDir.canonicalFile
        require(WorkspaceRelativeValidation.containedCanonical(dataRoot, destination)) {
            "Workspace destination must live inside this runtime's app-private storage"
        }
        require(!destination.canonicalPath.contains("/.floe-wt-") &&
            !destination.canonicalPath.contains("/.floe-ws-")) { "destination cannot be a transfer journal" }
        if (!destination.isDirectory) {
            // The original lease materializes the engine workspace; creating
            // an own-territory directory here never selects a new location.
            if (!destination.mkdirs() && !destination.isDirectory) {
                throw WorkspaceBridgeException("destinationUnavailable")
            }
        }
    }

    // MARK: - Import (transactional fresh swap into the STABLE destination)

    private var inputOnly = false
    private var inputTransferClosed = false

    fun importBeforeLaunch(cancel: WorkspaceCancelSignal): WorkspaceImportReceipt =
        importSnapshot(cancel, newInputsOnly = false)

    fun importNewInputs(cancel: WorkspaceCancelSignal,
                        onCreated: (String, Long, StagedEntry) -> Unit): WorkspaceImportReceipt =
        importSnapshot(cancel, newInputsOnly = true, onCreated = onCreated)

    /** Extend this original owner's baseline with one actually installed input. */
    fun adoptNewInput(sourceSessionKey: String, index: Long, entry: StagedEntry) {
        check(imported && !inputOnly && !exportSettled) { "inputOwnerUnavailable" }
        val result = requireOk(transact(WorkspaceBridgeWire.ADOPT_INPUT,
            JSONObject().put("sourceSessionKey", sourceSessionKey).put("index", index)).first,
            "inputBaselineAdoptionFailed")
        if (result.optString("state") != "adopted") throw WorkspaceBridgeException("inputBaselineAdoptionUncertain")
        importedBaseline[entry.path] = WorkspaceMirrorEntry(entry.kind, entry.size, entry.linkTarget, entry.digest)
        // The Core baseline adopted these EXACT bytes; prove it durably now,
        // before a later export can replace the ledger. A ledger failure
        // never changes the already-committed adoption.
        runCatching { syncedProofFor(entry)?.let { proof -> syncedLedger?.merge(proof) } }
    }

    private fun importSnapshot(cancel: WorkspaceCancelSignal, newInputsOnly: Boolean,
                               onCreated: ((String, Long, StagedEntry) -> Unit)? = null): WorkspaceImportReceipt {
        require(!newInputsOnly || onCreated != null)
        inputOnly = newInputsOnly
        require(!imported) { "import already completed for this session" }
        val state = requireOk(
            transact(WorkspaceBridgeWire.GET_STATE, identityControl()).first,
            "stateUnavailable",
        )
        budgets = requireBudgets(state.optJSONObject("budgets"))
        if (!state.optBoolean("open", false)) throw WorkspaceBridgeException("grantClosed")
        // Exact case-sensitive identity echo (owner IDs ride UNCHANGED).
        if (state.optString("projectID") != expectedProjectID || state.optString("runID") != expectedRunID) {
            throw WorkspaceBridgeException("grantIdentityMismatch")
        }
        val view = budgets ?: throw WorkspaceBridgeException("budgetsMissing")
        val begin = requireOk(transact(WorkspaceBridgeWire.BASELINE_BEGIN, JSONObject()).first, "baselineUnavailable")
        val key = begin.optString("sessionKey")
        if (!key.matches(Regex(WorkspaceBridgeWire.SESSION_KEY_REGEX))) throw WorkspaceBridgeException("sessionKeyInvalid")
        sessionKey = key
        liveSessions.put(key, true)
        val entryCount = begin.optLong("entryCount", -1)
        if (entryCount < 0 || entryCount > view.entryCount.toLong()) {
            throw WorkspaceBridgeException(if (entryCount < 0) "baselineMalformed" else "budgetExceeded")
        }
        val skipped = begin.optInt("skippedCount", 0)

        val journal = openJournal(key)
        val stageRoot = File(journal, "stage")
        val preserveRoot = File(journal, "preserve")
        if (!stageRoot.mkdirs() || !preserveRoot.mkdirs()) {
            throw WorkspaceBridgeException("journalUnavailable")
        }
        val ops = DefaultSwapOps(atomicInputMove)
        val journalParent = destination.parentFile ?: throw WorkspaceBridgeException("destinationRootInvalid")
        val manifest = WorkspaceSyncManifest(journalParent, expectedProjectID, ops)
        // Additions-only transfers have no export baseline and must never
        // prune: they neither read nor write the project export ledger.
        val ledger = if (newInputsOnly) null else WorkspaceSyncedLedger(journalParent, expectedProjectID, ops)
        syncedLedger = ledger
        // Read prior facts before any ACK rewrites the import manifest. A
        // complete latest export replaces, rather than unions, old versions.
        val proofs = if (newInputsOnly) emptyMap() else
            mergeSyncedProofs(emptyList(), ledger?.snapshotOrNull() ?: manifest.snapshot())
        val allowSyncedPrune = manifest.generation() != null
        val swap = WorkspaceImportSwap(destination, stageRoot, preserveRoot, File(journal, "swap.jsonl"),
                                       manifest, ops,
                                       priorProofs = if (allowSyncedPrune) proofs else emptyMap(),
                                       onFirstAppliedChange = {
            com.floe.android.runtimeipc.RuntimeExecutionTrace.mark(
                com.floe.android.runtimeipc.RuntimeExecutionTrace.Stage.WORKSPACE_IMPORT_FIRST_CHANGE_APPLIED)
        })

        val staged = mutableListOf<StagedEntry>()
        val sourceIndices = mutableMapOf<String, Long>()
        var stagedBytes = 0L
        var retainedExistingInputs = 0
        var swapOutcome: WorkspaceImportSwap.SwapOutcome? = null
        try {
            // Phase 1: stream every baseline entry into the journal-owned
            // staging tree (destination untouched). Digests are computed
            // over the ACTUAL bytes received.
            var index = 0L
            while (index < entryCount) {
                if (cancel.shouldCancel() || !grant.alive()) throw WorkspaceBridgeException("importCancelled")
                val headerReply = requireOk(
                    transact(WorkspaceBridgeWire.BASELINE_HEADER, JSONObject().put("index", index)).first,
                    "headerUnavailable",
                )
                if (headerReply.optBoolean("end", false)) {
                    throw WorkspaceBridgeException("snapshotTableShort") // integrity: refuse, never truncate
                }
                val path = headerReply.optString("path")
                val components = WorkspaceRelativeValidation.validate(path)
                    ?: throw WorkspaceBridgeException("snapshotPathUnsafe")
                val kind = headerReply.optString("kind")
                sourceIndices[path] = index
                if (newInputsOnly) {
                    val current = ops.kindNoFollow(destination, path)
                    if (current == SwapKind.UNREADABLE) throw WorkspaceBridgeException("newInputPathUnavailable")
                    if (current != SwapKind.MISSING) {
                        // Existing guest bytes are the live truth. Do not even
                        // request their source PFD, stage or replace them.
                        retainedExistingInputs += 1
                        index += 1
                        continue
                    }
                }
                when (kind) {
                    "file" -> {
                        val dataReply = transact(WorkspaceBridgeWire.BASELINE_DATA, JSONObject().put("index", index))
                        requireOk(dataReply.first, "dataUnavailable")
                        if (dataReply.first.optString("path") != path ||
                            dataReply.first.optString("kind") != "file"
                        ) {
                            dataReply.second?.close()
                            throw WorkspaceBridgeException("snapshotHeaderMismatch")
                        }
                        val descriptor = dataReply.second ?: throw WorkspaceBridgeException("snapshotDataMissing")
                        try {
                            val size = dataReply.first.optLong("size", -1)
                            if (size < 0 || size > view.maximumEntryBytes) throw WorkspaceBridgeException("budgetExceeded")
                            val target = File(stageRoot, path)
                            target.parentFile?.let { parent ->
                                if (!parent.isDirectory && !parent.mkdirs()) {
                                    throw WorkspaceBridgeException("stageParentUnavailable")
                                }
                            }
                            if (freeBytes(journal) - size < view.freeDiskReserveBytes) {
                                throw WorkspaceBridgeException("diskReserveUnmet")
                            }
                            if (stagedBytes + size > view.totalBytes) throw WorkspaceBridgeException("budgetExceeded")
                            val written = streamToStage(descriptor.fileDescriptor, target, size + 1, view, cancel)
                            if (written != size) throw WorkspaceBridgeException("snapshotSizeUnderrun:$written")
                            stagedBytes += written
                            val digest = digestOfFile(target) ?: throw WorkspaceBridgeException("stageDigestFailed")
                            staged.add(StagedEntry(path, "file", dataReply.first.optInt("mode", WorkspaceFileModes.FILE_DEFAULT)
                                                 and WorkspaceFileModes.SAFE_MASK, null, digest, written))
                        } finally {
                            descriptor.close()
                        }
                    }
                    "directory" -> staged.add(StagedEntry(path, "directory",
                        headerReply.optInt("mode", WorkspaceFileModes.DIR_DEFAULT) and WorkspaceFileModes.SAFE_MASK,
                        null, "", 0))
                    "symlink" -> {
                        val targetValue = headerReply.optString("linkTarget")
                        if (!WorkspaceRelativeValidation.linkTargetContained(
                                targetValue, components, view.maximumLinkTargetBytes
                            )
                        ) {
                            // A Core snapshot that violates containment is a
                            // hostile/corrupt reply: refuse the WHOLE import;
                            // never follow links outside the destination.
                            throw WorkspaceBridgeException("snapshotLinkEscape")
                        }
                        staged.add(StagedEntry(path, "symlink", WorkspaceFileModes.LINK_NOMINAL, targetValue, "", 0))
                    }
                    else -> throw WorkspaceBridgeException("snapshotKindUnknown")
                }
                index += 1
            }

            // Every path the new snapshot owns, including implicit ancestor
            // directories, is LIVE and can never be retired by absence.
            val livePaths = HashSet<String>(staged.size * 2)
            for (entry in staged) {
                livePaths.add(entry.path)
                var slash = entry.path.indexOf('/')
                while (slash > 0) {
                    livePaths.add(entry.path.substring(0, slash))
                    slash = entry.path.indexOf('/', slash + 1)
                }
            }
            // Phase 2: atomic swap into the STABLE destination, then retire
            // ONLY previously proven entries absent from this snapshot.
            swapOutcome = try {
                if (newInputsOnly) swap.applyMissingOnly(staged, onCreated = { entry ->
                    checkNotNull(onCreated).invoke(key, checkNotNull(sourceIndices[entry.path]), entry)
                }) { cancel.shouldCancel() || !grant.alive() }
                else {
                    val applied = swap.apply(staged) { cancel.shouldCancel() || !grant.alive() }
                    val retired = swap.retireAbsent(proofs, livePaths, allowSyncedPrune) {
                        cancel.shouldCancel() || !grant.alive()
                    }
                    applied.copy(
                        conflicts = applied.conflicts + retired.conflicts,
                        retiredSynced = retired.retiredSynced,
                        retiredModified = retired.retiredModified,
                    )
                }
            } catch (failure: WorkspaceSwapException) {
                if (newInputsOnly) throw WorkspaceBridgeException(failure.code, failure)
                val restore = swap.restoreDetailed()
                // Finite, data-free phase observations from SUCCESSFUL reverse
                // operations, never planned changes. User cancellation may
                // retire the native waiter before the original drain settles;
                // diagnostics must not resurrect that waiter to report recovery.
                if (restore.restoredPriorChanges > 0) {
                    com.floe.android.runtimeipc.RuntimeExecutionTrace.mark(
                        com.floe.android.runtimeipc.RuntimeExecutionTrace.Stage.WORKSPACE_IMPORT_PRIOR_RESTORED)
                }
                if (restore.revertedNewEntries > 0) {
                    com.floe.android.runtimeipc.RuntimeExecutionTrace.mark(
                        com.floe.android.runtimeipc.RuntimeExecutionTrace.Stage.WORKSPACE_IMPORT_NEW_REVERTED)
                }
                if (restore.retainedFailures > 0) {
                    com.floe.android.runtimeipc.RuntimeExecutionTrace.mark(
                        com.floe.android.runtimeipc.RuntimeExecutionTrace.Stage.WORKSPACE_IMPORT_RESTORE_INCOMPLETE)
                }
                // The reverse restore's ACTUAL typed outcome: how many prior
                // changes were genuinely renamed back, how many new entries
                // were genuinely reverted, how many failures stay retained in
                // the preserve journal. Counters increment only on successful
                // operations. This structured evidence rides the exception.
                // Since job-150dee8e1ed14ba1 it reaches the app through the
                // bounded failed-start receipt handoff (kernel terminal
                // addenda -> host pump re-bind -> ORIGINAL claim status-1
                // -> typed mailbox failure -> explicit tool-failure detail),
                // published ONLY after the real drain/quiescence and the
                // original grant close. Until Main runs the actual supported
                // mid-import cancel fixture on an installed build, this stays
                // component/journal truth, not a device-proven rollback.
                // The legacy code string below is byte-identical to before.
                val restoreEvidence = JSONObject()
                    .put("record", "importRestore")
                    .put("sessionKey", key)
                    .put("runID", expectedRunID)
                    .put("trigger", failure.code)
                    .put("restoredPriorChanges", restore.restoredPriorChanges.toLong())
                    .put("revertedNewEntries", restore.revertedNewEntries.toLong())
                    .put("retainedFailures", restore.retainedFailures.toLong())
                throw WorkspaceBridgeException(
                    if (restore.retainedFailures == 0) failure.code
                    else "${failure.code}:restoreFailures${restore.retainedFailures}",
                    failure,
                    restoreEvidence,
                )
            }

            if (newInputsOnly) {
                // This was a read-only Core snapshot used for additions. It is
                // NOT a faithful full mirror and must never mint ready/export
                // evidence through BASELINE_FINISH.
                requireOk(transact(WorkspaceBridgeWire.ABORT,
                    JSONObject().put("reason", "new-input-transfer-complete")).first, "inputSnapshotCloseFailed")
                inputTransferClosed = true
            } else {
                // Phase 3: Core acknowledgement, THEN prune only synced backups.
                requireOk(
                    transact(
                        WorkspaceBridgeWire.BASELINE_FINISH,
                        JSONObject().put("appliedCount", staged.size.toLong()).put("appliedBytes", stagedBytes),
                    ).first,
                    "finishUnavailable",
                )
                val settled = requireNotNull(swapOutcome) { "swap outcome missing before acknowledge" }
                // A conflict path was NOT installed from the snapshot (its
                // staged copy was stashed instead), so it must never become
                // a durable import proof. Retirement paths are absent from
                // `staged` and therefore unaffected.
                val conflictSet = settled.conflicts.toSet()
                swap.acknowledge(staged.filter { it.path !in conflictSet })
                markJournalAcknowledged(journal, key)
            }
        } catch (failure: Exception) {
            if (newInputsOnly) runCatching {
                transact(WorkspaceBridgeWire.ABORT, JSONObject().put("reason", "new-input-transfer-stopped"))
            }
            // Staging-only leftovers never reached the destination; the swap
            // journal (if any) was restored above. Keep the journal directory
            // for recovery/sweep; independent destination data is untouched.
            if (failure is WorkspaceBridgeException) throw failure
            throw WorkspaceBridgeException("importFailed", failure)
        }
        imported = true
        // Record the faithful representation of the imported baseline BEFORE
        // any later export decision (the R3 preflight precommit guard).
        for (entry in staged) {
            importedBaseline[entry.path] = WorkspaceMirrorEntry(entry.kind, entry.size, entry.linkTarget, entry.digest)
            syncedProofFor(entry)?.let { proof -> provenCurrent[entry.path] = proof }
        }
        if (!newInputsOnly) {
            val parent = destination.parentFile
            if (parent != null) {
                val store = WorkspaceTrashStore(
                    File(parent, ".floe-ws-" + expectedProjectID.lowercase() + "/trash"),
                    ops,
                )
                store.bindWorkspaceRoot(destination)
                liveTrashStore = store
            }
        }
        val outcome = requireNotNull(swapOutcome) { "swap outcome missing after acknowledged import" }
        val conflicts = if (newInputsOnly) outcome.conflicts else outcomeConflicts(swap, journal)
        // Digest-verified preserved copies: ONLY real custody facts the swap
        // engine measured on successful move-aside + install. Entries it
        // cannot show (symlink preserves, kind mismatch, unhashed legacy
        // journals) stay honestly absent, never zeroed or fabricated.
        val verifiedPreserved = outcome.preserved.filter { fact ->
            fact.action == "swappedPreserved" &&
                fact.preservedSha256.matches(RECOVERY_DIGEST) &&
                fact.installedSha256.matches(RECOVERY_DIGEST) &&
                fact.preservedBytes in 0..view.maximumEntryBytes &&
                fact.installedBytes in 0..view.maximumEntryBytes &&
                fact.path.toByteArray(Charsets.UTF_8).size <= RECOVERY_MAX_PATH_BYTES &&
                WorkspaceRelativeValidation.validate(fact.path) != null
        }
        stageRoot.deleteRecursivelySafe()
        return WorkspaceImportReceipt(
            key,
            retainedExistingCount = retainedExistingInputs + outcome.retainedExisting,
            runID = expectedRunID,
            createdCount = outcome.created,
            replacedSyncedCount = outcome.replacedSynced,
            preservedUnsyncedCount = outcome.preservedUnsynced,
            unchangedCount = outcome.unchanged,
            conflictPaths = conflicts.take(16),
            conflictsTruncated = conflicts.size > 16,
            appliedBytes = if (newInputsOnly) outcome.createdBytes else stagedBytes,
            skippedCount = skipped,
            budgets = view,
            preservedCopies = verifiedPreserved.take(RECOVERY_MAX_ENTRIES).map { fact ->
                WorkspacePreservedCopy(fact.path, fact.preservedSha256, fact.preservedBytes,
                                       fact.installedSha256, fact.installedBytes)
            },
            preservedCopiesTruncated = verifiedPreserved.size > RECOVERY_MAX_ENTRIES,
            retiredSyncedCount = outcome.retiredSynced,
            retiredModifiedCount = outcome.retiredModified,
        )
    }

    private fun outcomeConflicts(swap: WorkspaceImportSwap, journal: File): List<String> {
        // Conflicts are recorded as swap journal "conflict" lines (both sides
        // preserved: destination intact, staged copy moved to preserve) and
        // as retirement lines whose divergent prior bytes were moved to the
        // owner-marked preserve tree. A non-empty directory replacing a
        // proven file/symlink is journaled as "conflict" without mutation.
        return runCatching {
            File(journal, "swap.jsonl").readLines().mapNotNull { line ->
                val record = runCatching { JSONObject(line) }.getOrNull()
                when (record?.optString("action")) {
                    "conflict", "retiredModified", "retiredModifiedDirectory" ->
                        record.optString("path").takeIf { it.isNotEmpty() }
                    else -> null
                }
            }.distinct()
        }.getOrDefault(emptyList())
    }

    // MARK: - Export

    /**
     * `faithfulMirror` is the R3 preflight-only mode (default OFF keeps the
     * ORIGINAL shell-export semantics untouched, including legitimate
     * deletions). When ON, the guest tree is walked and checked against the
     * recorded imported baseline BEFORE `EXPORT_BEGIN`: a missing baseline
     * entry (deletion plan) or a changed representation is refused with a
     * recoverable failure that never reached any Core commit. The existing
     * applied-plan honesty check remains the post-commit second layer; this
     * is the same pipeline, not a parallel workspace mechanism.
     */
    @Synchronized
    fun exportAfterQuiescence(cancel: WorkspaceCancelSignal, faithfulMirror: Boolean = false): WorkspaceExportOutcome {
        check(!inputOnly) { "An additions-only transfer has no export baseline" }
        val key = sessionKey ?: return WorkspaceExportOutcome.RecoverableFailure("noSession", false, null)
        val view = budgets ?: return WorkspaceExportOutcome.RecoverableFailure("budgetsMissing", false, key)
        if (!imported) return WorkspaceExportOutcome.RecoverableFailure("importPending", false, key)
        if (exportSettled) return WorkspaceExportOutcome.RecoverableFailure("exportSettled", false, key)
        // PRECOMMIT faithful mirror: the walk + baseline check run BEFORE
        // EXPORT_BEGIN so an unfaithful mirror never reaches ANY Core commit
        // (v1 checked honesty only after EXPORT_FINISH had applied the
        // transaction, which is too late to refuse a deletion/empty plan).
        var prewalked: List<GuestEntry>? = null
        if (faithfulMirror) {
            val walked = walkGuestTree(view)
                ?: return WorkspaceExportOutcome.RecoverableFailure("budgetExceeded", false, key)
            val mirrored = walked.associate { entry ->
                val digest = if (entry.kind == "file" && importedBaseline.containsKey(entry.path)) {
                    digestOfFile(File(destination, entry.path))
                        ?: return WorkspaceExportOutcome.RecoverableFailure("mirror_unreadable", false, key)
                } else ""
                entry.path to WorkspaceMirrorEntry(entry.kind, entry.size, entry.linkTarget, digest)
            }
            faithfulMirrorViolation(importedBaseline.toMap(), mirrored)?.let {
                return WorkspaceExportOutcome.RecoverableFailure(it, false, key)
            }
            prewalked = walked
        }
        // Durable uncertainty precedes any Core export mutation. A lost
        // receipt/ledger write must not leave older versions licensed for
        // deletion. Failure preserves the guest copy without starting export.
        if (syncedLedger?.beginExport() != true)
            return WorkspaceExportOutcome.RecoverableFailure("exportProofUnavailable", true, key)
        try {
            requireOk(transact(WorkspaceBridgeWire.EXPORT_BEGIN, JSONObject()).first, "exportBeginUnavailable")
        } catch (failure: WorkspaceBridgeException) {
            return WorkspaceExportOutcome.RecoverableFailure(failure.code, true, key)
        }
        var sequence = 0L
        val exportedProofs = mutableListOf<WorkspaceSyncedProof>()
        try {
            val entries = prewalked ?: run {
                walkGuestTree(view) ?: run {
                    abortOnce("budgetExceeded")
                    return WorkspaceExportOutcome.RecoverableFailure("budgetExceeded", true, key)
                }
            }
            for (entry in entries) {
                if (cancel.shouldCancel()) {
                    abortOnce("cancelled")
                    return WorkspaceExportOutcome.RecoverableFailure("cancelled", true, key)
                }
                val header = entry.header(sequence)
                var descriptor: ParcelFileDescriptor? = null
                try {
                    descriptor = if (entry.kind == "file") {
                        // An unreadable guest file is a HARD failure: skipping
                        // it would make Core classify the path as deleted.
                        // The guest tree is quiescent here (whole-UID stop
                        // proof precedes export per Main's insertion point),
                        // so the walk-time lstat (S_ISREG, never a symlink)
                        // plus this open cannot race a swap-under path.
                        try {
                            ParcelFileDescriptor.open(File(destination, entry.path),
                                                      ParcelFileDescriptor.MODE_READ_ONLY)
                        } catch (_: Exception) {
                            throw WorkspaceBridgeException("entryUnreadable")
                        }
                    } else {
                        null
                    }
                    val reply = transact(WorkspaceBridgeWire.EXPORT_STAGE, header, descriptor)
                    val staged = requireOk(reply.first, "stageUnavailable")
                    if (staged.optString("state") != "staged")
                        throw WorkspaceBridgeException("stageRefused")
                    // Reuse the Core stream's ACTUAL digest/byte receipt.
                    // This covers edited baseline files as well as creations,
                    // without rehashing the workspace after every command.
                    val proof = WorkspaceSyncedProof(entry.path, entry.kind,
                        if (entry.kind == "file") staged.optLong("recordedSize", -1) else 0L,
                        if (entry.kind == "file") staged.optString("recordedDigest", "") else "",
                        entry.linkTarget)
                    if (!validSyncedProof(proof)) throw WorkspaceBridgeException("stageProofUnavailable")
                    exportedProofs.add(proof)
                } finally {
                    descriptor?.close()
                }
                sequence += 1
            }
        } catch (failure: WorkspaceBridgeException) {
            // An uncertain STAGE is not permission to FINISH a partial tree.
            // Uncertain FINISH receipts are re-read only after the full loop.
            abortOnce(failure.code)
            return WorkspaceExportOutcome.RecoverableFailure(failure.code, true, key)
        } catch (failure: Exception) {
            abortOnce("exportStagingFailed")
            return WorkspaceExportOutcome.RecoverableFailure("exportStagingFailed", true, key)
        }
        return finishExport(key, exportedProofs)
    }

    /** Read the terminal receipt and, ONLY for a complete zero-refusal sync,
     *  durably record what this export actually committed beyond the import
     *  baseline. A failed/partial/refused export never becomes a deletion
     *  proof. This is deliberately best-effort: the Core commit already
     *  settled, so a private-ledger write failure must not rewrite success —
     *  it only leaves the next deletion conservatively unproven (preserve,
     *  never delete). */
    private fun finishExport(key: String, proofs: List<WorkspaceSyncedProof>): WorkspaceExportOutcome {
        val outcome = readFinishReceiptOnce(key)
        if (outcome is WorkspaceExportOutcome.Synced && outcome.stagedRefusals == 0) {
            runCatching { syncedLedger?.commit(proofs) }
        }
        return outcome
    }

    private fun readFinishReceiptOnce(key: String): WorkspaceExportOutcome {
        val first = try {
            transact(WorkspaceBridgeWire.EXPORT_FINISH, JSONObject())
        } catch (_: RemoteException) {
            null
        } catch (_: Exception) {
            null
        }
        val reply = first ?: try {
            // One re-read of the TERMINAL RECEIPT (idempotent; no effects
            // can re-run). Still uncertain => explicit unknown, never a
            // fabricated sync.
            transact(WorkspaceBridgeWire.EXPORT_FINISH, JSONObject())
        } catch (_: Exception) {
            return WorkspaceExportOutcome.RecoverableFailure("exportResultUncertain", true, key)
        }
        val outcome = try {
            requireOk(reply.first, "finishMalformed")
        } catch (_: WorkspaceBridgeException) {
            return WorkspaceExportOutcome.RecoverableFailure("finishUnavailable", true, key)
        }
        exportSettled = true
        val result = outcome.optString("result")
        val applied = outcome.optJSONObject("applied") ?: JSONObject()
        val counts = outcome.optJSONObject("counts") ?: JSONObject()
        val preview = outcome.optJSONObject("preview") ?: JSONObject()
        val recovery = outcome.optJSONObject("recovery") ?: JSONObject()
        val conflicts = mutableListOf<WorkspaceConflictRecord>()
        preview.optJSONArray("conflicts")?.let { array ->
            for (i in 0 until array.length()) {
                val item = array.optJSONObject(i) ?: continue
                conflicts.add(
                    WorkspaceConflictRecord(item.optString("path"), item.optString("kind"),
                                            item.optBoolean("artifact", false)),
                )
            }
        }
        val truncated = preview.optBoolean("truncated", false) || outcome.optBoolean("previewTruncated", false)
        return when (result) {
            "synced" -> WorkspaceExportOutcome.Synced(
                key,
                applied.optLong("created"), applied.optLong("replaced"), applied.optLong("directories"),
                applied.optLong("deleted"), applied.optLong("links"),
                counts.optInt("stagedRefusals"), outcome.optString("planDigest"),
            )
            "conflict", "aborted" -> WorkspaceExportOutcome.Conflict(
                key, result,
                applied.optLong("created"), applied.optLong("replaced"), applied.optLong("directories"),
                applied.optLong("deleted"), applied.optLong("links"),
                conflicts, truncated,
                counts.optInt("failed"), counts.optInt("stagedRefusals"),
                recovery.optString("indexDigest", "unavailable"),
            )
            "receiptIncomplete" -> WorkspaceExportOutcome.RecoverableFailure("receiptIncomplete", true, key)
            else -> WorkspaceExportOutcome.RecoverableFailure("finishResultUnknown", true, key)
        }
    }

    // MARK: - P03 Running bidirectional delta sync

    /** Bounded live pass result (counts + bounded relative conflict/waiting paths). */
    data class LiveSyncSummary(
        val state: String,             // "synced" | "conflict" | "waiting" | "settled"
        val uploaded: Int,
        val downloaded: Int,
        val trashed: Int,
        val waiting: List<String>,
        val conflicts: List<String>,
        val trashTotalBytes: Long,
    )

    /**
     * Runs ONE bounded bidirectional delta pass on an ALREADY-IMPORTED live
     * session WITHOUT closing it and WITHOUT waiting for global runtime-UID
     * quiescence:
     *
     *   Guest -> Core: stable changed/new entries (two identical observations)
     *     stream via LIVE_EXPORT_STAGE; proven entries missing from a
     *     COMPLETELY enumerated guest tree ride as EXPLICIT tombstones in
     *     LIVE_EXPORT_COMMIT (Core trash-preserves before unlink; CAS keeps
     *     concurrent Core edits as conflicts).
     *   Core -> Guest: LIVE_IMPORT_BEGIN pages Core's delta vs the session
     *     baseline; each file streams via LIVE_IMPORT_DATA into journal
     *     staging, is digest-verified, three-way classified against
     *     [provenCurrent] + the CURRENT guest bytes + [dirtyDraftPaths], then
     *     atomically applied (`applyLive`) or trash-preserved + retired
     *     (`retireLive`). LIVE_IMPORT_COMMIT adopts ONLY verified applied
     *     paths into BOTH sides' baselines, so the next pass is a no-op.
     *
     * A stale/rebound/revoked grant throws `WorkspaceBridgeException` before
     * any further commit; [close] or [exportAfterQuiescence] remains the exit
     * reconciliation owner.
     */
    @Synchronized
    fun syncLiveChanges(
        cancel: WorkspaceCancelSignal,
        dirtyDraftPaths: Set<String> = emptySet(),
    ): LiveSyncSummary {
        check(!inputOnly) { "inputOnlySession" }
        check(imported && !exportSettled) { "liveSessionNotReady" }
        if (sessionKey == null) throw WorkspaceBridgeException("noSession")
        val view = budgets ?: throw WorkspaceBridgeException("budgetsMissing")
        if (!grant.alive()) throw WorkspaceBridgeException("grantClosed")
        val walk = walkGuestTreeWithCompleteness(view, cancel)
        liveDigests.keys.retainAll(walk.entries.keys)
        liveStability.retainOnly(provenCurrent.keys + walk.entries.keys)

        var uploaded = 0
        var downloaded = 0
        var trashed = 0
        val waiting = LinkedHashSet<String>()
        val conflicts = LinkedHashSet<String>()

        // ---- Direction 1: Guest -> Core -------------------------------------
        val guestActions = WorkspaceLiveSyncPlanner.planGuestToCore(
            provenCurrent.toMap(), walk, liveStability, System.currentTimeMillis())
        val uploads = guestActions.filterIsInstance<WorkspaceLiveSyncPlanner.GuestAction.Upload>()
            .take(WorkspaceBridgeWire.MAX_LIVE_BATCH_ENTRIES)
        val tombstones = guestActions.filterIsInstance<WorkspaceLiveSyncPlanner.GuestAction.Tombstone>()
            .take(WorkspaceBridgeWire.MAX_LIVE_TOMBSTONES)
        for (action in guestActions) {
            if (action is WorkspaceLiveSyncPlanner.GuestAction.Waiting) waiting.add(action.path)
        }
        if (uploads.isNotEmpty() || tombstones.isNotEmpty()) {
            requireOk(transact(WorkspaceBridgeWire.LIVE_EXPORT_BEGIN, identityControl()).first,
                "liveExportBeginUnavailable")
            var sequence = 0L
            for (upload in uploads) {
                if (cancel.shouldCancel() || !grant.alive()) throw WorkspaceBridgeException("importCancelled")
                val observation = upload.observation
                val header = JSONObject()
                    .put("seq", sequence)
                    .put("path", observation.path)
                    .put("kind", observation.kind)
                    .put("size", observation.size)
                    .put("mode", WorkspaceFileModes.FILE_DEFAULT)
                if (observation.linkTarget != null) header.put("linkTarget", observation.linkTarget)
                var descriptor: ParcelFileDescriptor? = null
                try {
                    if (observation.kind == "file") {
                        val file = File(destination, observation.path)
                        val rawFd = Os.open(file.absolutePath,
                            OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW or OsConstants.O_CLOEXEC, 0)
                        descriptor = try {
                            ParcelFileDescriptor.dup(rawFd)
                        } finally {
                            Os.close(rawFd)
                        }
                        val actualSize = Os.fstat(descriptor.fileDescriptor).st_size
                        if (actualSize != observation.size) {
                            // Grew/shrank between walk and open: wait for the
                            // next settle window, never stream a torn file.
                            waiting.add(observation.path)
                            continue
                        }
                    }
                    val reply = transact(WorkspaceBridgeWire.LIVE_EXPORT_STAGE, header, descriptor)
                    val staged = requireOk(reply.first, "liveStageUnavailable")
                    if (staged.optString("state") != "staged" ||
                        (observation.kind == "file" &&
                            (staged.optLong("recordedSize", -1) != observation.size ||
                                staged.optString("recordedDigest") != observation.digest))) {
                        throw WorkspaceBridgeException("liveStageProofMismatch")
                    }
                    sequence += 1
                } finally {
                    descriptor?.close()
                }
            }
            val commitControl = identityControl().put("tombstones", org.json.JSONArray().apply {
                for (tombstone in tombstones) {
                    put(JSONObject().put("path", tombstone.proof.path).put("kind", tombstone.proof.kind)
                        .put("digest", tombstone.proof.digest)
                        .put("linkTarget", tombstone.proof.linkTarget ?: JSONObject.NULL))
                }
            })
            val committed = requireOk(transact(WorkspaceBridgeWire.LIVE_EXPORT_COMMIT, commitControl).first,
                "liveExportCommitUnavailable")
            val result = committed.optString("result")
            if (result != "synced" && result != "conflict") {
                throw WorkspaceBridgeException("liveExportUncertain")
            }
            val committedPaths = committed.optJSONArray("committed") ?: org.json.JSONArray()
            for (index in 0 until committedPaths.length()) {
                val item = committedPaths.optJSONObject(index) ?: continue
                val path = item.optString("path")
                val deleted = item.optBoolean("deleted", false)
                if (deleted) {
                    provenCurrent.remove(path)
                    importedBaseline.remove(path)
                } else {
                    val proof = WorkspaceSyncedProof(path, item.optString("kind"),
                        item.optLong("size", 0), item.optString("digest", ""),
                        if (item.isNull("linkTarget")) null else item.optString("linkTarget").takeIf { it.isNotEmpty() })
                    if (validSyncedProof(proof)) {
                        provenCurrent[path] = proof
                        importedBaseline[path] = WorkspaceMirrorEntry(proof.kind, proof.size, proof.linkTarget, proof.digest)
                        runCatching { syncedLedger?.merge(proof) }
                    }
                }
                uploaded += 1
            }
            val exportConflicts = committed.optJSONArray("conflicts") ?: org.json.JSONArray()
            for (index in 0 until exportConflicts.length()) {
                val item = exportConflicts.optJSONObject(index) ?: continue
                conflicts.add(item.optString("path"))
            }
            val exportWaiting = committed.optJSONArray("waiting") ?: org.json.JSONArray()
            for (index in 0 until exportWaiting.length()) {
                exportWaiting.optString(index).takeIf { it.isNotEmpty() }?.let(waiting::add)
            }
        }

        // ---- Direction 2: Core -> Guest -------------------------------------
        var cursor = 0
        while (!cancel.shouldCancel() && grant.alive()) {
            val page = requireOk(transact(WorkspaceBridgeWire.LIVE_IMPORT_BEGIN,
                identityControl().put("cursor", cursor)).first, "liveImportBeginUnavailable")
            val token = page.optString("token")
            if (!token.matches(Regex(WorkspaceBridgeWire.SESSION_KEY_REGEX))) {
                throw WorkspaceBridgeException("liveImportTokenInvalid")
            }
            val rows = page.optJSONArray("entries") ?: org.json.JSONArray()
            if (rows.length() == 0) break
            val journal = journalDirectory ?: throw WorkspaceBridgeException("journalUnavailable")
            // Use the same private stage root for streaming and installation.
            // Keep it separate from uncommitted initial-import recovery files.
            val liveStage = File(journal, "live-stage")
            val swap = WorkspaceImportSwap(destination, liveStage, File(journal, "preserve"),
                File(journal, "swap.jsonl"), null, DefaultSwapOps(atomicInputMove))
            val toApply = ArrayList<StagedEntry>()
            val applied = ArrayList<WorkspaceSyncedProof>()
            val deleted = ArrayList<String>()
            for (i in 0 until rows.length()) {
                if (cancel.shouldCancel() || !grant.alive()) throw WorkspaceBridgeException("importCancelled")
                val row = rows.optJSONObject(i) ?: continue
                val delta = WorkspaceLiveSyncPlanner.CoreDeltaEntry(
                    index = row.optInt("index", i),
                    path = row.optString("path"),
                    kind = row.optString("kind"),
                    change = row.optString("change"),
                    size = row.optLong("size", 0),
                    digest = row.optString("digest", ""),
                    linkTarget = if (row.isNull("linkTarget")) null else row.optString("linkTarget").takeIf { it.isNotEmpty() },
                )
                val action = WorkspaceLiveSyncPlanner.classifyCoreDelta(
                    delta, provenCurrent[delta.path], observeGuestEntry(delta.path), dirtyDraftPaths)
                when (action) {
                    is WorkspaceLiveSyncPlanner.CoreAction.Unchanged -> {
                        delta.proofOrNull()?.let { applied.add(it) } ?: deleted.add(delta.path)
                    }
                    is WorkspaceLiveSyncPlanner.CoreAction.Waiting -> waiting.add(delta.path)
                    is WorkspaceLiveSyncPlanner.CoreAction.Conflict -> conflicts.add(delta.path)
                    is WorkspaceLiveSyncPlanner.CoreAction.TrashAndDelete -> {
                        if (action.dirtyDraft) {
                            // Unsaved Android editor typing: keep guest bytes.
                            waiting.add(delta.path)
                        } else {
                            val proof = action.proof
                            val store = liveTrashStore
                            if (store == null) {
                                waiting.add(delta.path)
                            } else {
                                when (swap.retireLive(delta.path, proof) { file, kind, link ->
                                    store.preserveBeforeDelete(delta.path, kind, file, link, origin = "guest") != null
                                }) {
                                    "trashed", "absent" -> {
                                        trashed += 1
                                        deleted.add(delta.path)
                                        provenCurrent.remove(delta.path)
                                        importedBaseline.remove(delta.path)
                                    }
                                    "conflict" -> conflicts.add(delta.path)
                                    else -> waiting.add(delta.path)
                                }
                            }
                        }
                    }
                    is WorkspaceLiveSyncPlanner.CoreAction.Apply -> {
                        when (delta.kind) {
                            "directory" -> toApply.add(StagedEntry(delta.path, "directory",
                                WorkspaceFileModes.DIR_DEFAULT, null, "", 0))
                            "symlink" -> {
                                val link = delta.linkTarget
                                if (link != null && WorkspaceRelativeValidation.linkTargetContained(
                                        link, WorkspaceRelativeValidation.validate(delta.path).orEmpty())) {
                                    toApply.add(StagedEntry(delta.path, "symlink",
                                        WorkspaceFileModes.LINK_NOMINAL, link, "", 0))
                                } else conflicts.add(delta.path)
                            }
                            "file" -> {
                                val dataReply = transact(WorkspaceBridgeWire.LIVE_IMPORT_DATA, identityControl()
                                    .put("token", token).put("index", delta.index.toLong()))
                                val header = try {
                                    requireOk(dataReply.first, "liveImportDataUnavailable")
                                } catch (failure: WorkspaceBridgeException) {
                                    dataReply.second?.close()
                                    if (failure.code == "ioFailed" || failure.code == "changedSinceScan") {
                                        waiting.add(delta.path)
                                        continue
                                    }
                                    throw failure
                                }
                                val descriptor = dataReply.second ?: throw WorkspaceBridgeException("liveImportDataMissing")
                                try {
                                    if (header.optString("path") != delta.path || delta.kind != "file") {
                                        throw WorkspaceBridgeException("liveImportHeaderMismatch")
                                    }
                                    if (delta.size !in 0..view.maximumEntryBytes ||
                                        freeBytes(journal) - delta.size < view.freeDiskReserveBytes) {
                                        waiting.add(delta.path)
                                        continue
                                    }
                                    val target = File(liveStage, delta.path)
                                    target.parentFile?.mkdirs()
                                    if (target.exists()) target.delete()
                                    val written = streamToStage(descriptor.fileDescriptor, target,
                                        delta.size + 1, view, cancel)
                                    val digest = digestOfFile(target)
                                    if (written != delta.size || digest != delta.digest) {
                                        target.delete()
                                        waiting.add(delta.path)
                                        continue
                                    }
                                    toApply.add(StagedEntry(delta.path, "file", WorkspaceFileModes.FILE_DEFAULT,
                                        null, digest, written))
                                } finally {
                                    descriptor.close()
                                }
                            }
                            else -> conflicts.add(delta.path)
                        }
                    }
                }
            }
            if (toApply.isNotEmpty()) {
                val outcome = swap.applyLive(toApply, provenCurrent.toMap()) { cancel.shouldCancel() || !grant.alive() }
                applied.addAll(outcome.applied)
                conflicts.addAll(outcome.conflicts)
                waiting.addAll(outcome.waiting)
            }
            val commitImport = identityControl()
                .put("token", token)
                .put("applied", org.json.JSONArray().apply {
                    for (proof in applied) {
                        put(JSONObject().put("path", proof.path).put("kind", proof.kind)
                            .put("size", proof.size).put("digest", proof.digest)
                            .put("linkTarget", proof.linkTarget ?: JSONObject.NULL))
                    }
                })
                .put("deleted", org.json.JSONArray().apply { deleted.forEach { put(it) } })
            val importReceipt = requireOk(transact(WorkspaceBridgeWire.LIVE_IMPORT_COMMIT, commitImport).first,
                "liveImportCommitUnavailable")
            val adopted = importReceipt.optJSONArray("adopted") ?: org.json.JSONArray()
            for (i in 0 until adopted.length()) {
                val item = adopted.optJSONObject(i) ?: continue
                val path = item.optString("path")
                if (item.optBoolean("deleted", false)) {
                    provenCurrent.remove(path)
                    importedBaseline.remove(path)
                } else {
                    val proof = WorkspaceSyncedProof(path, item.optString("kind"), item.optLong("size", 0),
                        item.optString("digest", ""),
                        if (item.isNull("linkTarget")) null else item.optString("linkTarget").takeIf { it.isNotEmpty() })
                    if (validSyncedProof(proof)) {
                        provenCurrent[path] = proof
                        importedBaseline[path] = WorkspaceMirrorEntry(proof.kind, proof.size, proof.linkTarget, proof.digest)
                        runCatching { syncedLedger?.merge(proof) }
                        downloaded += 1
                    }
                }
            }
            swap.pruneLiveBackups(applied.map { it.path }.toSet())
            if (page.optBoolean("done", true)) break
            cursor += rows.length()
        }

        val trashBytes = liveTrashStore?.snapshot()?.totalBytes ?: 0L
        val state = when {
            conflicts.isNotEmpty() -> "conflict"
            waiting.isNotEmpty() -> "waiting"
            else -> "synced"
        }
        return LiveSyncSummary(state, uploaded, downloaded, trashed,
            waiting.take(16).toList(), conflicts.take(16).toList(), trashBytes)
    }

    /** No-follow single-entry observation used by the three-way classifier. */
    private fun observeGuestEntry(relative: String): WorkspaceLiveSyncPlanner.Observation? {
        val parts = WorkspaceRelativeValidation.validate(relative) ?: return null
        var cursor = destination
        for ((index, part) in parts.withIndex()) {
            cursor = File(cursor, part)
            val stat = cursor.lstatOrNull() ?: return null
            val last = index == parts.lastIndex
            if (!last && !OsConstants.S_ISDIR(stat.st_mode)) return null
            if (last) {
                return when {
                    OsConstants.S_ISREG(stat.st_mode) -> WorkspaceLiveSyncPlanner.Observation(
                        relative, "file", stat.st_size, stat.workspaceMtimeMillis(), digestOfFile(cursor) ?: return null, null)
                    OsConstants.S_ISDIR(stat.st_mode) -> WorkspaceLiveSyncPlanner.Observation(
                        relative, "directory", 0, stat.workspaceMtimeMillis(), "", null)
                    OsConstants.S_ISLNK(stat.st_mode) -> WorkspaceLiveSyncPlanner.Observation(
                        relative, "symlink", 0, stat.workspaceMtimeMillis(), "",
                        runCatching { Os.readlink(cursor.absolutePath) }.getOrNull() ?: return null)
                    else -> null
                }
            }
        }
        return null
    }

    /** Bounded no-follow guest walk that records EXACTLY which directories
     *  were enumerated completely. Any unreadable directory, vanished child,
     *  unsafe name or budget breach marks that subtree incomplete so absence
     *  can NEVER be mistaken for a deletion. */
    private fun walkGuestTreeWithCompleteness(view: WorkspaceBudgetsView, cancel: WorkspaceCancelSignal): WorkspaceLiveSyncPlanner.GuestWalk {
        val entries = LinkedHashMap<String, WorkspaceLiveSyncPlanner.Observation>()
        val complete = HashSet<String>()
        var totalBytes = 0L
        val stack = ArrayDeque<Pair<String, Int>>()
        stack.addLast("" to 0)
        while (stack.isNotEmpty()) {
            val (prefix, depth) = stack.removeLast()
            if (depth > WorkspaceRelativeValidation.MAX_COMPONENTS) continue
            val level = if (prefix.isEmpty()) destination else File(destination, prefix)
            if (cancel.shouldCancel() || !grant.alive()) throw WorkspaceBridgeException("importCancelled")
            if (level.lstatOrNull()?.let { OsConstants.S_ISDIR(it.st_mode) } != true) continue
            val names = level.list()?.sorted()
            if (names == null) continue // NOT complete: never infer deletions here
            var directoryComplete = true
            for (rawName in names) {
                val relative = if (prefix.isEmpty()) rawName else "$prefix/$rawName"
                if (WorkspaceRelativeValidation.validate(relative) == null) {
                    directoryComplete = false
                    continue
                }
                val absolute = File(destination, relative)
                val stat = absolute.lstatOrNull()
                if (stat == null) {
                    directoryComplete = false
                    continue
                }
                when {
                    OsConstants.S_ISREG(stat.st_mode) -> {
                        if (stat.st_size > view.maximumEntryBytes || totalBytes + stat.st_size > view.totalBytes) {
                            directoryComplete = false
                            continue
                        }
                        val stamp = stat.liveStamp()
                        val digest = liveDigests[relative]?.takeIf { it.first == stamp }?.second
                            ?: digestOfFile(absolute)
                        if (digest == null || absolute.lstatOrNull()?.liveStamp() != stamp) {
                            directoryComplete = false
                            continue
                        }
                        liveDigests[relative] = stamp to digest
                        totalBytes += stat.st_size
                        entries[relative] = WorkspaceLiveSyncPlanner.Observation(
                            relative, "file", stat.st_size, stat.workspaceMtimeMillis(), digest, null)
                    }
                    OsConstants.S_ISDIR(stat.st_mode) -> {
                        entries[relative] = WorkspaceLiveSyncPlanner.Observation(
                            relative, "directory", 0, stat.workspaceMtimeMillis(), "", null)
                        stack.addLast(relative to depth + 1)
                    }
                    OsConstants.S_ISLNK(stat.st_mode) -> {
                        val target = runCatching { Os.readlink(absolute.absolutePath) }.getOrNull()
                        if (target == null) {
                            directoryComplete = false
                            continue
                        }
                        entries[relative] = WorkspaceLiveSyncPlanner.Observation(
                            relative, "symlink", 0, stat.workspaceMtimeMillis(), "", target)
                    }
                    else -> {
                        // FIFO/socket/device is never exported and never
                        // licenses deleting a proven entry of another kind.
                        directoryComplete = false
                    }
                }
                if (entries.size > view.entryCount) throw WorkspaceBridgeException("entryCountExceeded")
            }
            if (directoryComplete) complete.add(prefix)
        }
        return WorkspaceLiveSyncPlanner.GuestWalk(entries, complete)
    }

    private fun WorkspaceLiveSyncPlanner.CoreDeltaEntry.proofOrNull(): WorkspaceSyncedProof? {
        if (change == "deleted") return null
        val proof = WorkspaceSyncedProof(path, kind, if (kind == "file") size else 0L,
            if (kind == "file") digest else "", linkTarget)
        return proof.takeIf { validSyncedProof(it) }
    }

    /** The GRANT closes only through the Core-side drained close; the runtime
     *  session forgets local bookkeeping. Acknowledged journals with zero
     *  open preserves become sweep-eligible; anything else is preserved. */
    @Synchronized
    override fun close() {
        if (inputOnly && inputTransferClosed) {
            journalDirectory?.deleteRecursivelySafe()
        }
        sessionKey?.let { liveSessions.remove(it) }
        val journal = journalDirectory
        if (imported && journal != null && openPreserveCount(journal) == 0 && isAcknowledged(journal)) {
            journal.deleteRecursivelySafe()
        }
    }

    // MARK: - Guest tree walk (bounded, no-follow listing)

    private class GuestEntry(val path: String, val kind: String, val size: Long, val mode: Int, val linkTarget: String?) {
        fun header(sequence: Long): JSONObject {
            val control = JSONObject().put("seq", sequence).put("path", path).put("kind", kind)
            if (kind == "file") control.put("size", size).put("mode", mode)
            if (kind == "directory") control.put("mode", mode)
            if (kind == "symlink") control.put("linkTarget", linkTarget ?: "")
            return control
        }
    }

    private fun walkGuestTree(view: WorkspaceBudgetsView): List<GuestEntry>? {
        val entries = mutableListOf<GuestEntry>()
        var totalBytes = 0L
        val stack = ArrayDeque<Pair<String, Int>>()
        stack.addLast("" to 0)
        while (stack.isNotEmpty()) {
            val (prefix, depth) = stack.removeLast()
            if (depth > WorkspaceRelativeValidation.MAX_COMPONENTS) return null
            val level = if (prefix.isEmpty()) destination else File(destination, prefix)
            val names = level.list()?.sorted() ?: continue
            for (rawName in names) {
                val relative = if (prefix.isEmpty()) rawName else "$prefix/$rawName"
                WorkspaceRelativeValidation.validate(relative) ?: return null
                val absolute = File(destination, relative)
                val stat = absolute.lstatOrNull() ?: return null // unreadable mid-quit: fail closed
                val mode = stat.st_mode and WorkspaceFileModes.ALL_BITS
                when {
                    OsConstants.S_ISREG(stat.st_mode) -> {
                        if (stat.st_size > view.maximumEntryBytes) return null
                        totalBytes += stat.st_size
                        if (totalBytes > view.totalBytes) return null
                        entries.add(GuestEntry(relative, "file", stat.st_size, mode, null))
                    }
                    OsConstants.S_ISDIR(stat.st_mode) -> {
                        entries.add(GuestEntry(relative, "directory", 0, mode, null))
                        stack.addLast(relative to depth + 1)
                    }
                    OsConstants.S_ISLNK(stat.st_mode) -> {
                        val target = try {
                            Os.readlink(absolute.absolutePath)
                        } catch (_: Exception) {
                            return null
                        }
                        entries.add(GuestEntry(relative, "symlink", 0, WorkspaceFileModes.LINK_NOMINAL, target))
                    }
                    else -> continue // FIFO/socket/device: never exported
                }
                if (entries.size > view.entryCount) return null
            }
        }
        return entries
    }

    // MARK: - Staging primitives (journal-owned, exclusive, no-follow)

    private fun streamToStage(source: java.io.FileDescriptor, target: File, maxBytes: Long,
                              view: WorkspaceBudgetsView, cancel: WorkspaceCancelSignal): Long {
        val outFd = try {
            Os.open(target.absolutePath, OsConstants.O_WRONLY or OsConstants.O_CREAT or
                OsConstants.O_EXCL or OsConstants.O_NOFOLLOW or OsConstants.O_CLOEXEC,
                WorkspaceFileModes.FILE_DEFAULT)
        } catch (failure: ErrnoException) {
            throw WorkspaceBridgeException("stageOpenFailed:${failure.errno}")
        }
        try {
            val buffer = ByteArray(view.frameBytes)
            var moved = 0L
            while (true) {
                if (cancel.shouldCancel()) throw WorkspaceBridgeException("importCancelled")
                val count = try {
                    Os.read(source, buffer, 0, buffer.size)
                } catch (failure: ErrnoException) {
                    throw WorkspaceBridgeException("sourceReadFailed:${failure.errno}")
                }
                if (count == 0) break
                moved += count
                if (moved > maxBytes) throw WorkspaceBridgeException("sourceSizeOverflow")
                var written = 0
                while (written < count) {
                    val n = try {
                        Os.write(outFd, buffer, written, count - written)
                    } catch (failure: ErrnoException) {
                        throw WorkspaceBridgeException("stageWriteFailed:${failure.errno}")
                    }
                    written += n
                }
            }
            try {
                Os.fsync(outFd)
            } catch (failure: ErrnoException) {
                throw WorkspaceBridgeException("stageFsyncFailed:${failure.errno}")
            }
            return moved
        } finally {
            runCatching { Os.close(outFd) }
        }
    }

    private fun digestOfFile(file: File): String? {
        val fd = try {
            Os.open(file.absolutePath, OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW or OsConstants.O_CLOEXEC, 0)
        } catch (_: Exception) {
            return null
        }
        try {
            val hasher = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(65_536)
            while (true) {
                val count = try {
                    Os.read(fd, buffer, 0, buffer.size)
                } catch (_: ErrnoException) {
                    return null
                }
                if (count == 0) break
                hasher.update(buffer, 0, count)
            }
            return hasher.digest().joinToString("") { "%02x".format(it) }
        } finally {
            runCatching { Os.close(fd) }
        }
    }

    private fun freeBytes(path: File): Long = try {
        android.os.StatFs(path.absolutePath).availableBytes
    } catch (_: Exception) {
        -1
    }

    // MARK: - Journal lifecycle

    private fun openJournal(key: String): File {
        val parent = destination.parentFile ?: throw WorkspaceBridgeException("destinationRootInvalid")
        val directory = File(parent, ".floe-wt-$key")
        if (directory.exists()) throw WorkspaceBridgeException("journalCollision")
        if (!directory.mkdirs()) throw WorkspaceBridgeException("journalUnavailable")
        JSONObject().put("record", "session").put("sessionKey", key).put("runID", expectedRunID)
            .put("createdAtMs", System.currentTimeMillis()).writeFsynced(File(directory, "marker.json"))
        journalDirectory = directory
        return directory
    }

    private fun markJournalAcknowledged(journal: File, key: String) {
        JSONObject().put("record", "ack").put("sessionKey", key)
            .put("acknowledgedAtMs", System.currentTimeMillis()).appendFsynced(File(journal, "journal.jsonl"))
    }

    private fun isAcknowledged(journal: File): Boolean = workspaceJournalAcknowledged(journal)

    private fun openPreserveCount(journal: File): Int = workspacePreserveCount(journal)

    // MARK: - Transport helpers

    private fun identityControl(): JSONObject = JSONObject()
        .put("projectID", expectedProjectID)
        .put("runID", expectedRunID)

    private fun transact(code: Int, control: JSONObject,
                         descriptor: ParcelFileDescriptor? = null): Pair<JSONObject, ParcelFileDescriptor?> {
        val data = Parcel.obtain()
        val reply = Parcel.obtain()
        try {
            data.writeInterfaceToken(WorkspaceBridgeWire.DESCRIPTOR)
            val text = control.toString()
            if (!WorkspaceBridgeWire.fitsBound(text)) throw WorkspaceBridgeException("requestOverBound")
            data.writeString(text)
            if (descriptor != null) data.writeFileDescriptor(descriptor.fileDescriptor)
            if (!grant.transact(code, data, reply, 0)) throw WorkspaceBridgeException("transportUncertain")
            return WorkspaceParcelIO.readReply(reply)
        } catch (failure: RemoteException) {
            throw WorkspaceBridgeException("transportUncertain", failure)
        } finally {
            data.recycle()
            reply.recycle()
        }
    }

    private fun requireOk(reply: JSONObject, codePrefix: String): JSONObject {
        if (!reply.optBoolean("ok", false)) {
            throw WorkspaceBridgeException(reply.optString("code").takeIf { it.isNotEmpty() } ?: codePrefix)
        }
        return reply
    }

    private fun requireBudgets(json: JSONObject?): WorkspaceBudgetsView {
        return WorkspaceBudgetsView.sanitize(json) ?: throw WorkspaceBridgeException("budgetsUnsanitary")
    }

    private fun abortOnce(reason: String) {
        runCatching { transact(WorkspaceBridgeWire.ABORT, JSONObject().put("reason", reason)) }
        // Deliberately NO retry loop: an uncertain abort leaves the native
        // session recoverable; Core-side drained grant.close() finalizes it.
    }

    private fun File.lstatOrNull(): StructStat? = try {
        Os.lstat(absolutePath)
    } catch (_: Exception) {
        null
    }

    /** Android `StructStat` exposes whole seconds in `st_mtime` and the
     *  nanosecond `st_mtim` timespec on API 26+; never references the JVM
     *  `BasicFileAttributes.lastModifiedTime()` spelling. */
    private fun StructStat.workspaceMtimeMillis(): Long = try {
        st_mtim.tv_sec * 1000L + st_mtim.tv_nsec / 1_000_000L
    } catch (_: Throwable) {
        st_mtime * 1000L
    }

    private fun JSONObject.writeFsynced(file: File) {
        FileOutputStream(file).use { stream ->
            stream.write(toString().toByteArray(Charsets.UTF_8))
            stream.flush()
            stream.fd.sync()
        }
    }

    private fun JSONObject.appendFsynced(file: File) {
        FileOutputStream(file, true).use { stream ->
            stream.write((toString() + "\n").toByteArray(Charsets.UTF_8))
            stream.flush()
            stream.fd.sync()
        }
    }

    private fun File.deleteRecursivelySafe() { deleteWorkspaceTreeNoFollow() }

    companion object {
        /**
         * Precommit faithful-mirror decision (pure and boundary-testable):
         * EVERY imported baseline entry must still be represented in the
         * guest tree with the same kind (a file keeps its byte size, a
         * symlink keeps its contained target). A missing baseline entry is
         * the headline forbidden case — an applied plan would delete Core
         * content (including the empty mirror of a non-empty baseline) — so
         * it must be refused BEFORE any commit. Independent guest-side
         * ADDITIONS are legitimate (the ORIGINAL import never touched them)
         * and stay permitted, exactly like the unchanged shell semantics.
         */
        fun faithfulMirrorViolation(baseline: Map<String, WorkspaceMirrorEntry>,
                                    guest: Map<String, WorkspaceMirrorEntry>): String? {
            var deleted = false
            var unfaithful = false
            for ((path, expected) in baseline) {
                val actual = guest[path]
                if (actual == null) { deleted = true; continue }
                if (actual.kind != expected.kind ||
                    (expected.kind == "file" && (actual.size != expected.size || actual.sha256 != expected.sha256)) ||
                    (expected.kind == "symlink" && actual.linkTarget != expected.linkTarget)
                ) unfaithful = true
            }
            return when {
                deleted -> "deletion_plan"
                unfaithful -> "mirror_unfaithful"
                else -> null
            }
        }

        private val liveSessions = ConcurrentHashMap<String, Boolean>()

        // Recovery projection bounds (diagnostic metadata ONLY; the real
        // transaction budgets live in WorkspaceRelativeValidation and the
        // grant budgets, and nothing here widens them).
        private const val RECOVERY_MAX_ENTRIES = 16
        private const val RECOVERY_MAX_PATH_BYTES = 256
        private const val RECOVERY_MAX_JSON_BYTES = 8_192
        private val RECOVERY_DIGEST = Regex("^[0-9a-f]{64}$")
        private val BOUNDED_TOKEN = Regex("^[!-~]{1,48}$")

        /**
         * Bounded per-execution recovery projection from the ORIGINAL owned
         * session facts ONLY: the opaque recovery/session key, the exact run
         * identity echoed by the grant, what the import swap actually
         * installed/preserved (measured digests + byte sizes of real custody
         * moves), and what the export settle actually reported. Relative
         * paths and counters only — no absolute paths, no content, no raw
         * keys beyond the recovery key the failure card already shows.
         * Returns null when there is NOTHING truthful to add (a consumer
         * must then leave the field ABSENT, never a fake zero). The final
         * envelope is serialized-size bound-guarded: over-budget entries are
         * dropped with an honest truncated flag rather than widening the
         * wire or truncating mid-string.
         */
        fun executionRecoveryJSON(receipt: WorkspaceImportReceipt,
                                  outcome: WorkspaceExportOutcome): JSONObject? {
            if (!receipt.sessionKey.matches(Regex(WorkspaceBridgeWire.SESSION_KEY_REGEX))) return null
            val importSection = JSONObject()
                .put("outcome", when {
                    receipt.preservedUnsyncedCount > 0 -> "swappedPreserved"
                    receipt.conflictPaths.isNotEmpty() || receipt.conflictsTruncated -> "conflict"
                    receipt.replacedSyncedCount > 0 -> "swappedSynced"
                    else -> "clean"
                })
                .put("created", receipt.createdCount.toLong())
                .put("replacedSynced", receipt.replacedSyncedCount.toLong())
                .put("preservedUnsynced", receipt.preservedUnsyncedCount.toLong())
                .put("unchanged", receipt.unchangedCount.toLong())
                .put("appliedBytes", receipt.appliedBytes)
            // OPTIONAL additive facts: a native deletion was applied to
            // previously proven-synced guest entries. `retiredModified`
            // paths are also present in `conflicts` below; the count makes
            // the distinction from ordinary staged conflicts explicit.
            if (receipt.retiredSyncedCount > 0) {
                importSection.put("retiredSynced", receipt.retiredSyncedCount.toLong())
            }
            if (receipt.retiredModifiedCount > 0) {
                importSection.put("retiredModified", receipt.retiredModifiedCount.toLong())
            }
            val copies = importCopies(receipt)
            if (copies.isNotEmpty()) {
                importSection.put("preserved", org.json.JSONArray().apply { copies.forEach { put(it) } })
                if (receipt.preservedCopiesTruncated) importSection.put("preservedTruncated", true)
            }
            if (receipt.conflictPaths.isNotEmpty()) {
                importSection.put("conflicts", org.json.JSONArray().apply {
                    receipt.conflictPaths.filter { it.toByteArray(Charsets.UTF_8).size <= RECOVERY_MAX_PATH_BYTES }
                        .take(RECOVERY_MAX_ENTRIES).forEach { put(it) }
                })
                if (receipt.conflictsTruncated) importSection.put("conflictsTruncated", true)
            }
            val export = exportSectionJSON(outcome)
            val envelope = JSONObject()
                .put("sessionKey", receipt.sessionKey)
                .put("import", importSection)
                .put("export", export)
            if (receipt.runID.isNotEmpty()) envelope.put("runID", receipt.runID)
            if (envelope.toString().toByteArray(Charsets.UTF_8).size <= RECOVERY_MAX_JSON_BYTES) return envelope
            // Over budget: drop the largest optional lists (never the status
            // or identity skeleton), then re-check; still over → NO metadata.
            importSection.remove("preserved"); importSection.remove("preservedTruncated")
            importSection.put("preservedDroppedForBudget", true)
            importSection.remove("conflicts"); importSection.remove("conflictsTruncated")
            importSection.put("conflictsDroppedForBudget", true)
            dropOverBudgetSections(export)
            return if (envelope.toString().toByteArray(Charsets.UTF_8).size <= RECOVERY_MAX_JSON_BYTES)
                envelope else null
        }

        private fun importCopies(receipt: WorkspaceImportReceipt): MutableList<JSONObject> =
            receipt.preservedCopies.take(RECOVERY_MAX_ENTRIES).map { copy ->
                JSONObject()
                    .put("path", copy.path)
                    .put("action", "swappedPreserved")
                    .put("preservedSha256", copy.preservedSha256)
                    .put("preservedBytes", copy.preservedBytes)
                    .put("installedBaselineSha256", copy.installedBaselineSha256)
                    .put("installedBaselineBytes", copy.installedBaselineBytes)
            }.toMutableList()

        /** The runtime's OWN typed export view from the original outcome
         *  classes. The Core-side pump may REPLACE this section with the
         *  captured EXPORT_FINISH reply (same session key); both views keep
         *  the original vocabularies, and unobserved fields stay absent. */
        private fun exportSectionJSON(outcome: WorkspaceExportOutcome): JSONObject = when (outcome) {
            is WorkspaceExportOutcome.Synced -> JSONObject()
                .put("result", "synced")
                .put("applied", appliedJSON(outcome.created, outcome.replaced, outcome.directories,
                                            outcome.deleted, outcome.links))
                .put("stagedRefusals", outcome.stagedRefusals.toLong())
                .apply { putOptionalDigest("planDigest", outcome.planDigest) }
            is WorkspaceExportOutcome.Conflict -> JSONObject()
                .put("result", if (outcome.status == "aborted") "aborted" else "conflict")
                .put("applied", appliedJSON(outcome.created, outcome.replaced, outcome.directories,
                                            outcome.deleted, outcome.links))
                .put("failed", outcome.failed.toLong())
                .put("stagedRefusals", outcome.stagedRefusals.toLong())
                .apply {
                    val shown = outcome.conflicts
                        .filter { it.path.toByteArray(Charsets.UTF_8).size <= RECOVERY_MAX_PATH_BYTES &&
                                 it.kind.matches(BOUNDED_TOKEN) }
                        .take(RECOVERY_MAX_ENTRIES)
                    if (shown.isNotEmpty()) {
                        put("conflicts", org.json.JSONArray().apply {
                            shown.forEach { conflict ->
                                put(JSONObject().put("path", conflict.path).put("kind", conflict.kind)
                                    .put("artifact", conflict.hasArtifact))
                            }
                        })
                        if (outcome.conflictsTruncated) put("conflictsTruncated", true)
                    }
                    putOptionalDigest("indexDigest", outcome.indexDigest)
                }
            is WorkspaceExportOutcome.RecoverableFailure -> JSONObject().apply {
                outcome.code.takeIf { it.matches(BOUNDED_TOKEN) }?.let { put("failureCode", it) }
                put("stagedPreserved", outcome.stagedPreserved)
                if (outcome.sessionKey != null &&
                    outcome.sessionKey.matches(Regex(WorkspaceBridgeWire.SESSION_KEY_REGEX))
                ) put("exportSessionKey", outcome.sessionKey)
            }
        }

        private fun appliedJSON(created: Long, replaced: Long, directories: Long,
                                deleted: Long, links: Long): JSONObject =
            JSONObject().put("created", created).put("replaced", replaced)
                .put("directories", directories).put("deleted", deleted).put("links", links)

        private fun JSONObject.putOptionalDigest(key: String, value: String): JSONObject {
            if (value.matches(RECOVERY_DIGEST)) put(key, value)
            return this
        }

        private fun dropOverBudgetSections(export: JSONObject) {
            export.remove("conflicts"); export.remove("conflictsTruncated")
            export.remove("applied")
        }

        /** G03-R3 cleanup gate: true while a session key has an OPEN runtime
         * -side transfer session. A scoped wipe must DEFER (never delete)
         *  under a live grant; recovery journals are only wiped when their
         *  key is provably not live. */
        fun isLiveSessionKey(sessionKey: String): Boolean =
            sessionKey.matches(Regex(WorkspaceBridgeWire.SESSION_KEY_REGEX)) &&
                liveSessions.containsKey(sessionKey)

        /** Sweep STALE runtime-side transfer journals ONLY: acknowledged,
         *  zero open preserves, valid marker, session key outside the live
         *  set, older than the grace. Unknown/active/UN-ACKED/with-unsynced-
         *  preserves journals are preserved (recoverable, never blindly
         *  deleted). */
        fun sweepStaleRuntimeJournals(journalParent: File, nowMs: Long, graceMs: Long): JSONObject {
            var cleaned = 0
            var preserved = 0
            val noFollow = java.nio.file.LinkOption.NOFOLLOW_LINKS
            if (!java.nio.file.Files.isDirectory(journalParent.toPath(), noFollow) || journalParent.canonicalFile != journalParent) {
                return JSONObject().put("cleaned", 0).put("preserved", 0)
            }
            val children = journalParent.listFiles { file -> file.name.startsWith(".floe-wt-") }
                ?: return JSONObject().put("cleaned", 0).put("preserved", 0)
            for (directory in children) {
                val key = directory.name.removePrefix(".floe-wt-")
                val marker = if (java.nio.file.Files.isDirectory(directory.toPath(), noFollow))
                    readWorkspaceMarker(File(directory, "marker.json")) else null
                val createdAt = marker?.optLong("createdAtMs", -1) ?: -1
                val validMarker = marker != null && marker.optString("record") == "session" &&
                    marker.optString("sessionKey") == key && key.matches(Regex(WorkspaceBridgeWire.SESSION_KEY_REGEX)) &&
                    createdAt in 1..nowMs
                if (!validMarker || liveSessions.containsKey(key) || nowMs - createdAt <= graceMs ||
                    !workspaceJournalAcknowledged(directory) || workspacePreserveCount(directory) != 0) {
                    preserved += 1
                } else if (directory.deleteWorkspaceTreeNoFollow()) cleaned += 1 else preserved += 1
            }
            return JSONObject().put("cleaned", cleaned).put("preserved", preserved)
        }
    }
}

/** One recorded baseline/guest representation used by the R3 precommit
 *  faithful-mirror guard (kind + byte size for files + contained symlink
 *  target). Deliberately path-keyed and relative-only: no Core absolute
 *  path, no second transfer machinery. */
data class WorkspaceMirrorEntry(val kind: String, val size: Long, val linkTarget: String?, val sha256: String = "")

/** Cheap liveness check WITHOUT allocating a binder callback: false once the
 *  Core grant object is gone; close/ownership then follows Main's pump rules. */
private fun IBinder.alive(): Boolean = try {
    pingBinder()
} catch (_: Exception) {
    false
}


/** Cleanup is a no-follow tree operation, including links to directories. */
private fun File.deleteWorkspaceTreeNoFollow(): Boolean = runCatching {
    java.nio.file.Files.walkFileTree(toPath(), object : java.nio.file.SimpleFileVisitor<java.nio.file.Path>() {
        override fun visitFile(file: java.nio.file.Path, attrs: java.nio.file.attribute.BasicFileAttributes): java.nio.file.FileVisitResult {
            java.nio.file.Files.delete(file)
            return java.nio.file.FileVisitResult.CONTINUE
        }
        override fun postVisitDirectory(dir: java.nio.file.Path, error: java.io.IOException?): java.nio.file.FileVisitResult {
            if (error != null) throw error
            java.nio.file.Files.delete(dir)
            return java.nio.file.FileVisitResult.CONTINUE
        }
    })
}.isSuccess

private fun readWorkspaceMarker(file: File): JSONObject? = runCatching {
    if (!java.nio.file.Files.isRegularFile(file.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS)) return null
    java.nio.file.Files.newInputStream(file.toPath(), java.nio.file.StandardOpenOption.READ,
        java.nio.file.LinkOption.NOFOLLOW_LINKS).use { input ->
        val bytes = ByteArray(4097)
        var count = 0
        while (count < bytes.size) {
            val n = input.read(bytes, count, bytes.size - count)
            if (n < 0) break
            count += n
        }
        if (count > 4096) return null
        JSONObject(Charsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(bytes, 0, count)).toString())
    }
}.getOrNull()

/** A terminal acknowledgement is at the journal tail; never load a whole guest-sized log. */
private fun workspaceJournalAcknowledged(journal: File): Boolean = runCatching {
    val path = File(journal, "journal.jsonl").toPath()
    if (!java.nio.file.Files.isRegularFile(path, java.nio.file.LinkOption.NOFOLLOW_LINKS)) return false
    java.nio.file.Files.newByteChannel(path, java.nio.file.StandardOpenOption.READ,
        java.nio.file.LinkOption.NOFOLLOW_LINKS).use { channel ->
        val size = channel.size()
        val buffer = java.nio.ByteBuffer.allocate(minOf(65536L, size).toInt())
        channel.position(maxOf(0L, size - buffer.capacity()))
        while (buffer.hasRemaining() && channel.read(buffer) > 0) { }
        buffer.flip()
        val text = Charsets.UTF_8.decode(buffer).toString()
        text.lineSequence().any { line ->
            val row = runCatching { JSONObject(line) }.getOrNull()
            row?.optString("record") == "ack" && row.optString("sessionKey") == journal.name.removePrefix(".floe-wt-")
        }
    }
}.getOrDefault(false)

/** Unknown/unreadable or linked recovery directories must be retained. */
private fun workspacePreserveCount(journal: File): Int = runCatching {
    val path = File(journal, "preserve").toPath()
    val noFollow = java.nio.file.LinkOption.NOFOLLOW_LINKS
    if (java.nio.file.Files.notExists(path, noFollow)) return 0
    if (!java.nio.file.Files.isDirectory(path, noFollow)) return Int.MAX_VALUE
    java.nio.file.Files.newDirectoryStream(path).use { if (it.iterator().hasNext()) 1 else 0 }
}.getOrDefault(Int.MAX_VALUE)
