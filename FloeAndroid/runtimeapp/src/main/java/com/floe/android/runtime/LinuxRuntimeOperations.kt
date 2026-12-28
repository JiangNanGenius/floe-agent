// SPDX-License-Identifier: MPL-2.0
package com.floe.android.runtime

import android.content.Context
import android.os.IBinder
import android.os.Process
import android.os.SystemClock
import com.floe.android.runtimeipc.RuntimeExecutionTrace
import com.floe.android.runtimeipc.RuntimeExecutionTrace.Stage
import android.util.Base64
import com.floe.android.linuxruntime.*
import com.floe.android.linuxruntime.install.*
import com.floe.android.linuxruntime.rootfs.LinuxEnvironmentTransaction
import com.floe.android.linuxruntime.rootfs.LinuxRootfsMaterializer
import com.floe.android.linuxruntime.supervision.*
import com.floe.android.runtimeipc.RuntimePackages
import com.floe.android.runtimeipc.RuntimePeerVerifier
import com.floe.android.runtimeipc.RuntimeWire
import com.floe.android.runtimeipc.ShellStopReason
import com.floe.android.runtimeipc.ShellStopReasonLatch
import com.floe.android.workspacebridge.RuntimeWorkspaceSession
import com.floe.android.workspacebridge.WorkspaceCancelSignal
import com.floe.android.workspacebridge.WorkspaceImportReceipt
import com.floe.android.workspacebridge.WorkspaceExportOutcome
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import org.json.JSONObject

/** Service-owned composition. Original Swift registry + lease, real installer + PTY.
 *
 *  [onOwnedWorkReleased] — G03-R3 first-start admission repair: the kernel's
 *  stopping-fence convergence note. Invoked ONLY after finish() has REALLY
 *  released the held lease/running slot through the ORIGINAL authority
 *  hand-back (never on a pending-proof return, never on a failed release),
 *  so a stop that arrived while this pump thread was still draining no
 *  longer leaves a stale kernel fence refusing the next admission. The
 *  default keeps every other constructor call site byte-compatible. */
internal fun putWorkspaceExportFrame(
    result: JSONObject,
    released: Boolean,
    workspaceResult: JSONObject?,
    workspaceOwner: Boolean,
) {
    if (!released) return
    val files = workspaceResult ?: return
    result.put("workspaceStatus", files.optString("workspaceStatus", "unknown"))
    if (files.has("workspaceKey")) result.put("workspaceKey", files.getString("workspaceKey"))
    result.put("workspaceOwner", workspaceOwner)
    if (files.has("workspaceRecoveryRef")) result.put("workspaceRecoveryRef", files.getString("workspaceRecoveryRef"))
    if (files.has("workspaceRecovery")) result.put("workspaceRecovery", files.getJSONObject("workspaceRecovery"))
}

internal class LinuxRuntimeOperations(
    private val context: Context,
    private val onOwnedWorkReleased: () -> Unit = {},
) : RuntimeOperations {
    // Runtime owns the native implementation; the shared workspace bridge
    // must not pull Linux runtime binaries/dependencies into the Play host.
    private fun openWorkspaceSession(grant: IBinder, projectID: String, runID: String, workspace: File) =
        RuntimeWorkspaceSession(context, grant, projectID, runID, workspace) { stage, parentFD, leaf ->
            PosixBridge.moveNewWorkspaceInput(stage.absolutePath, parentFD, leaf)
        }

    private val root = context.filesDir.canonicalFile
    private val catalog = FloeRootfsCatalog.debianBookwormAarch64PdV470
    private val revision = "debian-bookworm-" + catalog.archiveSha256.take(16)
    private val revisionDirectory = File(root, "Base/$revision")
    private val installer = RootfsInstaller(File(root, "Installer"))
    private val authority = LinuxAuthorityClient(context)
    private val supervisor: RuntimeWorkSupervisor
    private val census: ProcCensus
    /** Bounded install/preparation cancellation lane (never a per-session stop). */
    private val cancelPreparation = AtomicBoolean()
    /**
     * TRUE only after the constructor's existing `recover()` (and the rest of
     * the original init) completed. `RuntimeKernel.status` exposes this bit so
     * a successor-process generation can be used as ownership proof only when
     * its real whole-UID recovery/census actually ran. It is never set from a
     * timer, a status read, a counter or a caller value.
     */
    private val recoveryProven = AtomicBoolean(false)
    private val installID = AtomicReference<String?>()
    // G07.3A: EVERY in-flight shell.start wire request id (concurrent starts
    // are admitted). A session-less stop is validated ONLY against one of
    // these exact ids, so it can request cancellation of a preparation that
    // has not surfaced a session yet and never touches unrelated work.
    private val pendingShellStartIDs: MutableSet<String> =
        java.util.concurrent.ConcurrentHashMap.newKeySet()
    private val cancelledStarts: MutableMap<String, AtomicBoolean> =
        java.util.concurrent.ConcurrentHashMap()
    // R3 first-use preflight ownership (kernel admission serializes install /
    // preflight / first-start through the exclusive-work gate).
    private val activePreflightID = AtomicReference<String?>()
    /**
     * The preflight request id whose ORIGINAL never-started lease may still
     * be retained AFTER execute returned (a failed release keeps the lease in
     * `preflightLease`). It stays owned until that lease is really gone, so
     * the service never retires a still-required foreground permit merely
     * because the execute window closed.
     */
    private val retainedPreflightID = AtomicReference<String?>()
    private val preflightCancelled = AtomicBoolean()
    // The ACTUAL verified published-revision archive digest, set only after
    // the ORIGINAL installer manifest verification succeeds in configure().
    // Never minted from a string; absent (null) means NOT installed-proof.
    @Volatile private var rootfsReceiptDigest: String? = null
    private val progress = AtomicReference(JSONObject().put("phase", "not_installed"))
    /** The first-use preflight's own never-started lease (exclusive lane). */
    private val preflightLease = AtomicReference<LinuxAuthorityClient.Lease?>()
    /** Serializes the capacity snapshot with registration (no over-admission). */
    private val admissionBudget = Any()
    // G07.3A: one real PTY pump thread per admitted workload (max 3: two
    // interactive + one shared execution). A single thread would serialize two
    // live terminals and starve one session's output while the other blocks.
    private val pumpExecutor = java.util.concurrent.ThreadPoolExecutor(5, 5, 30,
        java.util.concurrent.TimeUnit.SECONDS, java.util.concurrent.ArrayBlockingQueue(16)) {
            Thread(it, "floe-linux-pty")
        }.apply { allowCoreThreadTimeOut(true) }
    /** Live environment leases keyed by the engine session/lease id. */
    private val heldLeases = java.util.concurrent.ConcurrentHashMap<String, LinuxAuthorityClient.Lease>()
    private val environmentTransactions by lazy {
        val kernel = runCatching { android.system.Os.uname().release }.getOrNull()
        val barrier: ((java.nio.file.Path) -> Unit)? = if (kernel != null && reportsSyncfsWritebackErrors(kernel)) {
            { path -> PosixBridge.syncfsDirectory(path.toString()) }
        } else null
        LinuxEnvironmentTransaction(LinuxRootfsMaterializer(durabilityBarrier = barrier,
            ownerUid = android.os.Process.myUid(), sourceMutationsAllowed = { running.isEmpty() }))
    }
    // Designed never-started cleanup retries only. The original held lease
    // remains the positive owner until rollback AND abandon are acknowledged.
    private val retainedTransactionAbandons = java.util.concurrent.ConcurrentHashMap<String, () -> Unit>()
    /**
     * Live lease id -> the exact `shell.start` request id that acquired it.
     * Removed only with the lease itself, so a preparation/acquire retained
     * after a failed start (or a failed cleanup) is still owned by its exact
     * permit association, never silently treated as settled.
     */
    private val leaseStartIDs = java.util.concurrent.ConcurrentHashMap<String, String>()
    private val leaseRoles = java.util.concurrent.ConcurrentHashMap<String, WorkloadRole>()
    /** Live workloads keyed by their engine lease id (== sessionID on the wire). */
    private val running = java.util.concurrent.ConcurrentHashMap<String, Running>()
    /** Bounded settled receipts for poll-after-terminal reads. */
    private val completed = java.util.concurrent.ConcurrentHashMap<String, Running>()
    private val sessionReads = RuntimeSessionReadIndex(running, completed)
    /** projectID -> the ONE workspace owner lease still responsible for import/export. */
    private val workspaceOwners = java.util.concurrent.ConcurrentHashMap<String, String>()
    /** projectID -> live participant lease ids sharing the owner's guest workspace. */
    private val workspaceParticipants =
        java.util.concurrent.ConcurrentHashMap<String, MutableSet<String>>()
    /** projectID -> the deferred export obligation retained after the owner stops. */
    private val deferredExports = java.util.concurrent.ConcurrentHashMap<String, DeferredExport>()
    /** projectID -> the real export outcome (closed vocabulary) for status reads. */
    private val exportStatuses = java.util.concurrent.ConcurrentHashMap<String, JSONObject>()
    /**
     * Serializes a workload START against a global workspace EXPORT. The
     * ORIGINAL boundary is actual whole runtime-UID quiescence: while any
     * sibling is live, exports defer; the last workload proves global
     * quiescence and services every retained obligation. The gate guarantees
     * no new process can appear between that proof and the exports.
     */
    private val workspaceGate = java.util.concurrent.locks.ReentrantLock()
    // G03-R3 cleanup lane receiver (job-7e9db10b801940c2). Constructed after
    // the supervisor; consumes ONLY the typed `runtimeWorkspaceCopies.clear`
    // control and never runs during an admitted workload.
    private val workspaceCleanup by lazy {
        RuntimeWorkspaceCleanup(context, authority, supervisor) {
            installID.get() != null || activePreflightID.get() != null ||
                preflightLease.get() != null || heldLeases.isNotEmpty() || running.isNotEmpty() ||
                deferredExports.isNotEmpty()
        }
    }
    /** Live read-only guest file snapshots (bounded, identity-bound). */
    private val liveFiles by lazy { LiveWorkspaceFiles() }
    /** P03: live owner lease id -> the imported RuntimeWorkspaceSession that
     *  serves RUNNING bidirectional delta passes (never global idle). */
    private val liveSyncSessions = java.util.concurrent.ConcurrentHashMap<String, RuntimeWorkspaceSession>()
    private val liveSyncCoordinator by lazy {
        WorkspaceLiveSyncCoordinator(runner = { ownerLeaseID, cancel, dirty ->
            val session = liveSyncSessions[ownerLeaseID]
                ?: throw com.floe.android.workspacebridge.WorkspaceBridgeException("ownerUnavailable")
            val summary = session.syncLiveChanges(cancel, dirty)
            WorkspaceLiveSyncCoordinator.LivePassResult(
                summary.state, summary.uploaded, summary.downloaded, summary.trashed,
                summary.waiting, summary.conflicts, summary.trashTotalBytes)
        })
    }
    /** Validated first-use preparation receipts (rootfs/workspace generation). */
    private val preparation = WorkspacePreparationReceipts(File(root, "Prepare"))

    /**
     * One admitted workload. [workspace] is non-null ONLY for the workspace
     * owner; a participant mounts the owner's live guest workspace without an
     * import or export of its own.
     */
    private class Running(
        val lease: LinuxAuthorityClient.Lease,
        /** Common proof-bearing workload surface (PTY or separated stdio). */
        val job: SupervisedWorkload,
        /** Non-null ONLY for the C01 no-PTY stdio service lane. */
        val stdio: SupervisedPipeJob?,
        val deadline: Long,
        val scratch: File,
        val role: WorkloadRole,
        val projectID: String,
        val workspaceRoot: File,
        val workspaceOwner: Boolean,
        val workspace: RuntimeWorkspaceSession?,
        val imported: WorkspaceImportReceipt?,
        /** The exact `shell.start` request id that admitted this workload. */
        val startID: String,
        /** The SAME cancellation token as `cancelledStarts[startID]`, so a
         *  target stop can arm it before OR after this Running is published
         *  without a gap between the map handoff and `running[...]`. */
        startCancellation: AtomicBoolean,
        /** G07.1 terminal04: bounded runtime phase composition for
         *  THIS workload (diagnostic only; no admission effect). */
        val latency: LinuxRuntimePhaseTiming.Run,
        val environmentTransaction: LinuxEnvironmentTransaction.Handle? = null,
    ) {
        val terminal = AtomicReference<WorkloadTerminal?>()
        val finished = AtomicBoolean()
        val startCancelled: AtomicBoolean = startCancellation
        val stopCause = ShellStopReasonLatch()
        @Volatile var authorityBound = false
        @Volatile var nativeReleaseFailed = false
        @Volatile var cleanupDeferred = false
        @Volatile var workspaceResult: JSONObject? = null
        @Volatile var transactionReceipt: LinuxEnvironmentTransaction.Receipt? = null
        @Volatile var networkReleased = false
    }

    /** A workspace whose owner stopped while participants were still live. */
    private class DeferredExport(
        val projectID: String,
        val environmentID: String,
        val baseRevision: String,
        val workspaceRoot: java.io.File,
        val workspace: RuntimeWorkspaceSession,
        val imported: WorkspaceImportReceipt,
        /** The exact `shell.start` request id of the OWNER whose foreground
         *  grant/permit the deferred export still needs. This keeps the
         *  owner's permit association alive until the LAST global workload
         *  proves whole-UID quiescence and the real export settles. */
        val ownerStartID: String,
    ) {
        val completed = AtomicBoolean()
        val outcome = AtomicReference<JSONObject?>()
    }

    init {
        // Validate the actual OS boundary before inspecting/stopping ANY process.
        val pair = RuntimePackages.forRuntime(context.packageName)
        RuntimePeerVerifier(context).verifyPeer(pair.core)
        val reader = AndroidPackageMetadataReader(context)
        val core = checkNotNull(reader.read(pair.core))
        val runtime = checkNotNull(reader.read(pair.runtime))
        val result = RuntimeUidBoundary.validate(pair.core, core.signatureSha256.first(),
            pair.runtime, runtime.signatureSha256.first(), Process.myUid(), Process.myPid(), reader)
        val boundary = (result as? BoundaryCheck.Accepted)?.boundary ?: error("Runtime UID boundary unavailable")
        val signals = PosixSignalBoundary()
        census = ProcCensus(boundary, LinuxProcReader, signals)
        val quiescer = RuntimeUidQuiescer(boundary, census, signals)
        supervisor = RuntimeWorkSupervisor(
            boundary, DefaultLinuxRuntimeBackend(), census, signals, quiescer,
            // Keep short bursts until the existing 16 KiB reader catches up.
            jobPolicy = PtyJobPolicy(maxRetainedOutputBytes = 1024 * 1024),
        )
        val handshake = authority.handshake()
        check(handshake.getInt("wireVersion") == 1 && !handshake.getBoolean("activeLease"))
        recover()
        RuntimeWorkspaceSession.sweepStaleRuntimeJournals(File(root, "Workspaces"),
            System.currentTimeMillis(), 24L * 60 * 60 * 1000)
        installer.sweepStaleWorkspace(maxAgeMs = 0)
        LinuxRootfsMaterializer().restoreMissingLayersBeforeRegistry(File(root, "Environments/Containers"))
        environmentTransactions.recover(File(root, "Environments/Containers"))
        RuntimeNetworkConfiguration.sweepStaleSocketDirs(context)
        RuntimeNetworkConfiguration.installGuestResolverAssets(context) // fail-closed signed-asset staging
        if (revisionDirectory.exists()) {
            configure()
            progress.set(installedProgress())
        }
        // The original init completed: recover() above proved whole-UID
        // quiescence. Only now may status advertise successor-recovery proof.
        recoveryProven.set(true)
    }

    private fun recover() {
        val recovery = supervisor.recoverBeforeAdmission("service-admission")
        check(recovery is RecoveryOutcome.Swept && recovery.quiescence is Quiescence.Proven) {
            "Runtime process recovery is incomplete; environment retained"
        }
    }

    override fun hasProvenRecovery(): Boolean = recoveryProven.get()

    override fun hasOwnedWork(): Boolean =
        installID.get() != null || activePreflightID.get() != null ||
            preflightLease.get() != null || heldLeases.isNotEmpty() ||
            // A retained deferred export is real owned work even after its
            // process/lease settled: no install/root teardown may pass it.
            deferredExports.isNotEmpty()
    /** Install/first-use preflight are still exclusive with every workload. */
    override fun hasExclusiveWork(): Boolean =
        installID.get() != null || activePreflightID.get() != null
    override fun isExecuting(): Boolean = running.isNotEmpty()

    /**
     * Every exact request id that still owns runtime work: install/preflight,
     * pending start, retained lease/failed lease, live Running.startID and
     * the OWNER start id of every retained deferred export. A completed/stale
     * target is absent here; only that positive removal may retire its
     * foreground-permit association. No elapsed-time/budget term exists.
     */
    override fun ownedRequestIDs(): Set<String> {
        val ids = LinkedHashSet<String>()
        installID.get()?.let(ids::add)
        activePreflightID.get()?.let { ids.add(it) }
        if (preflightLease.get() != null) {
            (activePreflightID.get() ?: retainedPreflightID.get())?.let(ids::add)
        }
        ids.addAll(pendingShellStartIDs)
        ids.addAll(leaseStartIDs.values)
        for (owned in running.values) {
            if (!owned.finished.get()) ids.add(owned.startID)
        }
        for (deferred in deferredExports.values) ids.add(deferred.ownerStartID)
        return ids
    }
    override fun snapshot(request: RuntimeWire.Request): JSONObject? = when (request.operation) {
        "install.status" -> { fields(request.payload, emptySet()); JSONObject(progress.get().toString()) }
        "shell.poll" -> poll(request.payload)
        // C01 separated stdio: memory-only pages of BOTH independent streams.
        // This never blocks the control thread and never crosses admission.
        "stdio.poll" -> stdioPoll(request.payload)
        "workspace.exportStatus" -> exportStatus(request.payload)
        // P03: memory-only per-workspace live sync status (never queued).
        "workspace.syncStatus" -> syncStatus(request.payload)
        // C01 service readiness: PROVES the declared loopback port is a LISTEN
        // socket owned by the exact service session's process tree. It never
        // starts a probe process, never trusts a log line and never claims a
        // port from model text.
        "service.readiness" -> serviceReadiness(request.payload)
        else -> null
    }

    override fun execute(request: RuntimeWire.Request, workspaceGrant: android.os.IBinder?, cancelled: () -> Boolean): JSONObject = when (request.operation) {
        "install.start" -> install(request, cancelled)
        "install.status" -> { fields(request.payload, emptySet()); JSONObject(progress.get().toString()) }
        "environment.list" -> {
            fields(request.payload, setOf("projectID"))
            configure()
            // Full120 catalog-paging repair: the scoped catalog is fetched
            // through the ADDITIVE bounded native `listPage` path. The legacy
            // global `list` reply is deliberately NOT fetched and then
            // filtered here: one large registry overflows the native 64 KiB
            // wire ceiling (`authority_replyTooLarge`) before the requested
            // project rows are ever visible. The reader validates the trusted
            // project echo, page continuity and the runtime reply bound; it
            // fails explicitly instead of returning a partial catalog.
            val projectID = if (request.payload.has("projectID")) {
                java.util.UUID.fromString(request.payload.getString("projectID"))
                    .toString().uppercase(java.util.Locale.ROOT)
            } else {
                null
            }
            RuntimeEnvironmentCatalogReader(
                RuntimeCatalogPageSource { requested, cursor, limit ->
                    authority.listPage(requested, cursor, limit)
                },
                cancelled = cancelled,
            ).read(projectID)
        }
        "shell.start" -> {
            // G07.3A: every in-flight start id is exposed for target-scoped
            // session-less cancellation; concurrent starts never share one.
            pendingShellStartIDs.add(request.id)
            try {
                start(request, checkNotNull(workspaceGrant), cancelled)
            } finally {
                pendingShellStartIDs.remove(request.id)
            }
        }
        "stdio.start" -> {
            // C01 managed-service stdio: same admission/exact-stop accounting
            // as shell.start, but a no-PTY three-pipe child under the service
            // role.
            pendingShellStartIDs.add(request.id)
            try {
                startStdio(request, checkNotNull(workspaceGrant), cancelled)
            } finally {
                pendingShellStartIDs.remove(request.id)
            }
        }
        "stdio.write" -> stdioWrite(request.payload)
        "stdio.stdinEof" -> stdioStdinEof(request.payload)
        "workspace.preflight" -> preflight(request, checkNotNull(workspaceGrant), cancelled)
        // N07 R1 repair: hot-publish newly staged Core inputs into the LIVE
        // runtime-UID task workspace through the EXISTING participant
        // new-inputs import. Non-executing (no process, no lease, no
        // command), grant-bearing, serialized against starts/exports by the
        // SAME workspaceGate, and refused honestly when no live workspace
        // serves the exact project.
        "workspace.syncInputs" -> syncWorkspaceInputs(request, checkNotNull(workspaceGrant), cancelled)
        // P03: immediate RUNNING bidirectional delta pass for ONE exact live
        // project workspace. Never waits for global UID quiescence and never
        // closes a terminal.
        "workspace.syncLive" -> syncLiveWorkspace(request, cancelled)
        "workspace.syncStatus" -> syncStatus(request.payload)
        "shell.poll" -> poll(request.payload)
        "shell.input" -> input(request.payload)
        "shell.resize" -> resize(request.payload)
        // Bounded read-only guest file snapshot over the EXISTING runtime IPC.
        // Identity-bound (live session + project + generation) and never an
        // export path: nothing is written to Core, no terminal is closed and
        // the writable-export quiescence rules are untouched.
        "workspace.files.tree", "workspace.files.read" -> liveFiles(request)
        "workspace.exportStatus" -> exportStatus(request.payload)
        // C01 service readiness: PROVES the declared loopback port is a LISTEN
        // socket owned by the exact service session's process tree. It never
        // starts a probe process, never trusts a log line and never claims a
        // port from model text.
        "service.readiness" -> serviceReadiness(request.payload)
        // G03-R3: the scoped runtime-UID workspace-copy wipe. The receiver
        // returns a TYPED cleared/refused result (never throws for a refusal
        // — an honest retention keeps the Core obligation retryable).
        "runtimeWorkspaceCopies.clear" -> workspaceCleanup.execute(request)
        else -> throw IllegalArgumentException("Unknown runtime operation")
    }

    private fun install(request: RuntimeWire.Request, cancelled: () -> Boolean): JSONObject {
        fields(request.payload, emptySet())
        check(heldLeases.isEmpty() && preflightLease.get() == null)
        recover()
        check(installID.compareAndSet(null, request.id))
        cancelPreparation.set(false)
        try {
            if (!revisionDirectory.exists()) {
                val parent = checkNotNull(revisionDirectory.parentFile)
                check(parent.mkdirs() || parent.isDirectory)
                installer.install(catalog, revisionDirectory,
                    ProgressListener { value -> progress.set(JSONObject().put("phase", value.phase.name.lowercase())
                        .put("requestID", request.id).put("archiveBytes", value.archiveBytesDone)
                        .put("archiveTotal", value.archiveBytesTotal).put("entries", value.entriesDone)
                        .put("extractedBytes", value.extractedBytesDone)) },
                    CancellationCheck { cancelPreparation.get() || cancelled() })
            }
            check(!cancelPreparation.get() && !cancelled())
            progress.set(JSONObject(progress.get().toString()).put("phase", "configure"))
            configure()
            progress.set(installedProgress(requestID = request.id))
            return JSONObject(progress.get().toString())
        } catch (failure: Exception) {
            val previous = progress.get()
            val cause = generateSequence(failure as Throwable) { it.cause }.take(8).firstOrNull {
                it is java.net.UnknownHostException || it is java.net.SocketTimeoutException ||
                    it is javax.net.ssl.SSLException || it is java.net.ConnectException
            }
            val installFailure = failure as? com.floe.android.linuxruntime.install.RootfsInstallException
            val code = installFailure?.httpStatus?.let { "HTTP_$it" } ?: cause?.javaClass?.simpleName
                ?: installFailure?.failure?.name
                ?: failure.javaClass.simpleName
            progress.set(JSONObject().put("phase", if (cancelPreparation.get()) "cancelled" else "failed")
                .put("requestID", request.id).put("failureCode", code)
                .put("archiveBytes", previous.optLong("archiveBytes", 0))
                .put("archiveTotal", previous.optLong("archiveTotal", -1))
                .put("entries", previous.optLong("entries", 0))
                .put("extractedBytes", previous.optLong("extractedBytes", 0))
                .put("failureStage", previous.optString("phase", "configure"))
                .put("failureType", failure.javaClass.simpleName))
            throw failure
        } finally { installID.compareAndSet(request.id, null) }
    }

    private fun configure() {
        val manifest = installer.verifyPublishedRevision(revisionDirectory)
        check(manifest.archiveSha256 == catalog.archiveSha256 && manifest.catalogId == catalog.catalogId)
        authority.configure(File(revisionDirectory, "rootfs"), revision)
        // Published revision verification PASSED: this is the genuine
        // rootfs receipt the trusted host may ingest.
        rootfsReceiptDigest = manifest.archiveSha256
    }

    /** Honest installed snapshot: the receipt fields appear ONLY after a
     *  real verifyPublishedRevision pass; a mere directory presence never
     *  qualifies them. */
    private fun installedProgress(requestID: String? = null): JSONObject {
        val value = JSONObject().put("phase", "installed").put("baseRevision", revision)
        rootfsReceiptDigest?.let { value.put("rootfsReceiptDigest", it).put("rootfsVersion", revision) }
        requestID?.let { value.put("requestID", it) }
        return value
    }

    /** First-use NON-EXECUTING workspace preflight (R3). Same single-slot
     *  serialization as shell/install; the helper itself can spawn nothing. */
    private fun preflight(request: RuntimeWire.Request, grant: android.os.IBinder,
                          cancelled: () -> Boolean): JSONObject {
        check(running.isEmpty() && heldLeases.isEmpty() && installID.get() == null) { "preflightBusy" }
        check(activePreflightID.compareAndSet(null, request.id)) { "preflightBusy" }
        preflightCancelled.set(false)
        try {
            return RuntimeWorkspacePreflight.execute(
                PreflightHarness(
                    acquire = authority::acquire,
                    abandon = authority::abandonUnstarted,
                    snapshot = census::snapshot,
                    ensureConfigured = { recover(); configure() },
                    ownedPath = ::ownedPath,
                    heldLease = preflightLease,
                    installID = installID,
                    openWorkspace = { projectID, runID, workspace ->
                        val session = openWorkspaceSession(grant, projectID, runID, workspace)
                        PreflightWorkspace(
                            importBeforeLaunch = { cancel -> session.importBeforeLaunch(cancel) },
                            exportAfterQuiescence = { cancel ->
                                session.exportAfterQuiescence(cancel, faithfulMirror = true)
                            },
                            close = { session.close() },
                        )
                    },
                    // SAME authority instance/directory as the live start
                    // lane; the previous default silently used a SECOND
                    // File(context.filesDir, "Prepare") root, so invalidation
                    // and preflight receipts could never agree.
                    preparation = preparation,
                ),
                request.payload) { cancelled() || preflightCancelled.get() }
        } finally {
            activePreflightID.compareAndSet(request.id, null)
            // A failed ORIGINAL release keeps the never-started lease; the
            // exact request id remains owned until that lease really clears.
            if (preflightLease.get() != null) retainedPreflightID.set(request.id)
        }
    }

    private fun start(request: RuntimeWire.Request, workspaceGrant: android.os.IBinder,
                      cancelled: () -> Boolean): JSONObject {
        val payload = request.payload
        RuntimeExecutionTrace.mark(Stage.OPS_START_ENTER)
        // G07.1 terminal04: the runtime half of this start's composition.
        val latency = LinuxRuntimePhaseTiming.begin()
        fields(payload, setOf("projectID", "runID", "conversationID", "environmentID", "command", "cwd",
            "env", "rows", "columns", "timeoutSeconds", "stdinDelivery", "leaseRole", "workspaceReuse", "environmentTransaction", "environmentScope"))
        if (payload.has("environmentScope")) {
            require(payload.opt("environmentScope") == "project" &&
                payload.optString("conversationID").isNotEmpty() && !payload.has("environmentID")) {
                "environmentScope invalid"
            }
        }
        if (payload.has("environmentTransaction")) require(payload.opt("environmentTransaction") is Boolean)
        val transactional = payload.optBoolean("environmentTransaction", false)
        if (transactional) require(payload.optString("leaseRole", "agent") == "agent" && !hasOwnedWork()) {
            "environmentTransactionRequiresIdleSessions"
        }
        // G07.3A: a start may coexist with OTHER admitted workloads. The
        // exclusive lanes (install / first-use preflight) still fence it; the
        // destructive single-workload swap paths do not.
        check(installID.get() == null && activePreflightID.get() == null) { "runtimeBusy" }
        val role = WorkloadRole.fromWire(payload.optString("leaseRole", WorkloadRole.AGENT.wireName))
            ?: throw IllegalArgumentException("leaseRole invalid")
        synchronized(admissionBudget) {
            val live = running.values.filter { !it.finished.get() }
            require(live.count { it.role == role } < role.maximumConcurrent) {
                "workloadCapacity:${role.wireName}"
            }
            if (role.isExecution) {
                // Agent and run share the ONE execution slot.
                require(live.count { it.role.isExecution } < 1) {
                    "workloadCapacity:execution"
                }
            }
            require(live.size < MAX_CONCURRENT_WORKLOADS) { "workloadCapacity:total" }
        }
        check(cancelledStarts.putIfAbsent(request.id, AtomicBoolean()) == null) { "duplicateStart" }
        fun isCancelled(): Boolean = canceled(cancelled) || cancelledStarts[request.id]?.get() == true
        val reuse = payload.optJSONObject("workspaceReuse")
        val projectID = payload.getString("projectID")
        val runID = payload.getString("runID")
        // A full-UID recovery sweep is only safe when nothing is live. With a
        // sibling workload already admitted, the supervisor's SCOPED admission
        // proof is the gate (it excludes only other owned jobs and never kills
        // an unattributable process while one is live).
        if (running.isEmpty()) {
            RuntimeExecutionTrace.mark(Stage.OPS_RECOVER)
            recover()
            if (heldLeases.isEmpty()) environmentTransactions.recover(File(root, "Environments/Containers"))
            latency.mark(LinuxRuntimePhaseTiming.Phase.RECOVER)
        }
        RuntimeExecutionTrace.mark(Stage.OPS_CONFIGURE)
        configure()
        latency.mark(LinuxRuntimePhaseTiming.Phase.CONFIGURE)
        val command = payload.getString("command")
        require(command.isNotBlank() && command.toByteArray(Charsets.UTF_8).size <= 16_384 && '\u0000' !in command)
        val extraEnvironment = mutableMapOf<String, String>()
        if (payload.has("env")) {
            val values = payload.getJSONObject("env")
            require(values.length() <= 32)
            var bytes = 0
            for (key in values.keys()) {
                require(key.matches(Regex("[A-Za-z_][A-Za-z0-9_]{0,63}")) &&
                    !key.startsWith("PROOT_") && !key.startsWith("FLOE_") && key !in setOf("HOME", "TMPDIR"))
                val value = values.get(key)
                require(value is String && '\u0000' !in value)
                bytes += key.toByteArray(Charsets.UTF_8).size + value.toByteArray(Charsets.UTF_8).size
                require(bytes <= 32_768)
                extraEnvironment[key] = value
            }
        }
        val cwd = payload.optString("cwd", ".")
        require(!cwd.startsWith('/') && '\u0000' !in cwd && cwd.length <= 4096 && cwd.split('/').none { it == ".." })
        val rows = payload.optInt("rows", 24); val columns = payload.optInt("columns", 80)
        require(rows in 1..512 && columns in 1..512)
        val seconds = payload.optDouble("timeoutSeconds", 600.0)
        require(seconds.isFinite() && seconds in 0.05..86_400.0)
        val stdinDelivery = payload.optString("stdinDelivery", "pty")
        require(stdinDelivery in setOf("pty", "pipe")) { "stdinDelivery invalid" }
        RuntimeExecutionTrace.mark(Stage.OPS_ACQUIRE)
        val lease = authority.acquire(payload)
        latency.mark(LinuxRuntimePhaseTiming.Phase.ACQUIRE)
        RuntimeExecutionTrace.mark(Stage.OPS_ACQUIRED)
        heldLeases[lease.id] = lease
        leaseStartIDs[lease.id] = request.id
        leaseRoles[lease.id] = role
        var child: Running? = null
        var preparedScratch: File? = null
        var preparedWorkspace: RuntimeWorkspaceSession? = null
        var environmentSnapshot: LinuxEnvironmentTransaction.Handle? = null
        var retainedAbandon: (() -> Unit)? = null
        var safeToAbandon = true
        var startedOwner = false
        var registeredParticipant = false
        val terminal = AtomicReference<WorkloadTerminal?>()
        try {
            // A start and a global export never overlap. The lock is released
            // after this workload is registered (or the start fails).
            workspaceGate.lock()
            val descriptor = lease.descriptor
            val writable = ownedPath(descriptor.getString("writableLayer"))
            val layers = descriptor.getJSONArray("orderedLayers")
            val ordered = (0 until layers.length()).map { ownedPath(layers.getString(it)) }
            RuntimeExecutionTrace.mark(Stage.OPS_MATERIALIZE)
            // Validated base-revision reuse: the ORIGINAL materializer returns
            // `reused = true` only when the writable layer's own marker names
            // this exact environment AND base revision. The marker is written
            // after a complete, fsynced, atomic publication; a half-copied tree
            // never carries it. No writable hardlink is ever created across
            // tasks: the copier uses CREATE_NEW + full byte copies.
            //
            // Cold-copy durability: the extracted base is 10,206 members (8,014 regular files) /
            // 221,379,155 bytes. Per-file `force(true)` + per-directory fsync
            // serialized the copy behind ~9k flush latencies (actual
            // cold runs: 27.4 s, 38.1 s, still copying after 148 s under load).
            // One filesystem syncfs(fd) on the controlled stage directory is
            // the SAME publication rule (marker only after all bytes/metadata
            // are durable), but reports real errno and avoids ~9k flushes.
            // On kernels that cannot report syncfs writeback errors the
            // materializer keeps EVERY per-file force and per-directory fsync
            // on the owned descriptors, and only overlaps their latency
            // through its bounded copy/force pipeline (joined before any
            // cleanup or publication can proceed).
            val prepareStart = SystemClock.elapsedRealtime()
            // Use the bulk barrier ONLY where the running kernel actually
            // reports syncfs writeback errors (>= 5.8). Older/unknown kernels
            // keep the original per-file fsync failure semantics.
            val kernel = runCatching { android.system.Os.uname().release }.getOrNull()
            val syncfsReportsErrors = kernel != null && reportsSyncfsWritebackErrors(kernel)
            RuntimeExecutionTrace.materializeProgress(
                if (syncfsReportsErrors) "BARRIER_SYNCFS" else "BARRIER_PER_FILE", 0, 0, 0)
            val barrier: ((java.nio.file.Path) -> Unit)? = if (syncfsReportsErrors) {
                { stage ->
                    // Native opens ONLY this materializer-owned stage path with
                    // O_DIRECTORY|O_CLOEXEC, syncfs(es) it, and closes it.
                    PosixBridge.syncfsDirectory(stage.toString())
                }
            } else null
            val materialized = LinuxRootfsMaterializer(
                durabilityBarrier = barrier,
                ownerUid = android.os.Process.myUid(),
                sourceMutationsAllowed = { running.isEmpty() },
                progress = { value ->
                    RuntimeExecutionTrace.materializeProgress(
                        value.phase.name, value.entries, value.bytes, value.elapsedMillis)
                },
            ).prepare(
                LinuxRootfsMaterializer.Plan(lease.environmentID, descriptor.getString("baseRevision"),
                    writable, ordered)) { isCancelled() }
            val prepareMillis = SystemClock.elapsedRealtime() - prepareStart
            latency.mark(LinuxRuntimePhaseTiming.Phase.MATERIALIZE)
            check(!isCancelled())
            RuntimeExecutionTrace.mark(Stage.OPS_MATERIALIZED)
            android.util.Log.i("FloeLinuxStart", "ROOTFS_ENDPOINTS_SKIPPED count=${materialized.skippedRuntimeEntries}")
            if (transactional) {
                environmentSnapshot = environmentTransactions.prepare(lease.environmentID, writable) { isCancelled() }
                check(!isCancelled())
            }
            val workspace = ownedPath(descriptor.getString("workspaceRoot"))
            // ONE workspace owner per project imports/exports. The client
            // reuse hint is ADVISORY: a stale hint (owner settled or a
            // previous runtime generation) must not deadlock a live task.
            // The runtime re-resolves the ONE authoritative live owner of
            // this exact project, joins a retained deferred export, or
            // starts a normal new owner; it refuses while a retained owner
            // still owns the slot, so files are never swapped under it.
            val requestedShared = reuse?.optString("mode") == "shared"
            val expectedOwner = reuse?.optString("ownerSessionID")?.takeIf { it.isNotEmpty() }
            val ownerLeaseID = workspaceOwners[projectID]
            // Only a STILL-RUNNING owner entry is a retained owner. A map
            // value whose Running was already released is a transient/stale
            // entry (finish removes Running before the map), not a reason to
            // refuse a live task indefinitely.
            val retainedOwnerLeaseID = ownerLeaseID?.takeIf { id ->
                running[id]?.finished?.get() == false
            }
            val liveProjectOwners = running.values.filter {
                it.projectID == projectID && it.workspaceOwner && !it.finished.get()
            }.map { it.lease.id }
            val admission = resolveWorkspaceAdmission(
                requestedShared = requestedShared,
                expectedOwnerSessionID = expectedOwner,
                projectOwnerLeaseID = retainedOwnerLeaseID,
                liveProjectOwnerLeaseIDs = liveProjectOwners,
                deferredLive = deferredExports.containsKey(projectID),
            )
            admission.refusal?.let { error(it) }
            val sharedOwner: Running? = admission.ownerLeaseID?.let { running[it] }
            val isReuseParticipant = admission.participant
            var workspaceSession: RuntimeWorkspaceSession? = null
            var imported: WorkspaceImportReceipt? = null
            var importMillis = 0L
            var importedEntries = 0L
            var newInputEntries = 0
            var retainedInputEntries = 0
            if (!isReuseParticipant) {
                // An owner start begins a new live workspace epoch. Any
                // earlier preparation receipt can no longer prove the guest
                // tree is unchanged, so it is invalidated BEFORE the import.
                preparation.invalidate(projectID)
                // A previous generation's export status must not be served to
                // this new live generation.
                exportStatuses.remove(projectID)
                val session = openWorkspaceSession(workspaceGrant, projectID, runID, workspace)
                workspaceSession = session
                preparedWorkspace = session
                RuntimeExecutionTrace.mark(Stage.OPS_IMPORT)
                val importStart = SystemClock.elapsedRealtime()
                val receipt = session.importBeforeLaunch(WorkspaceCancelSignal { isCancelled() })
                importMillis = SystemClock.elapsedRealtime() - importStart
                latency.mark(LinuxRuntimePhaseTiming.Phase.IMPORT)
                RuntimeExecutionTrace.mark(Stage.OPS_IMPORTED)
                check(receipt.skippedCount == 0) { "Workspace snapshot contains unsupported entries" }
                imported = receipt
                importedEntries = (receipt.createdCount + receipt.replacedSyncedCount +
                    receipt.preservedUnsyncedCount + receipt.unchangedCount).toLong()
                check(!isCancelled())
            } else {
                val baselineOwner = checkNotNull(sharedOwner?.workspace ?: deferredExports[projectID]?.workspace) {
                    "inputOwnerUnavailable"
                }
                openWorkspaceSession(workspaceGrant, projectID, runID, workspace).use { transfer ->
                    val receipt = transfer.importNewInputs(
                        WorkspaceCancelSignal { isCancelled() }, baselineOwner::adoptNewInput)
                    check(receipt.skippedCount == 0 && receipt.conflictPaths.isEmpty()) { "newWorkspaceInputsUnavailable" }
                    newInputEntries = receipt.createdCount
                    retainedInputEntries = receipt.retainedExistingCount
                }
                latency.mark(LinuxRuntimePhaseTiming.Phase.IMPORT)
            }
            val scratchParent = File(root, "Scratch").apply { check(mkdirs() || isDirectory) }
            check(scratchParent.canonicalFile == scratchParent)
            val scratch = File(scratchParent, lease.id)
            java.nio.file.Files.createDirectory(scratch.toPath())
            java.nio.file.Files.write(File(scratch, ".floe-owner").toPath(), lease.id.toByteArray(Charsets.UTF_8),
                java.nio.file.StandardOpenOption.CREATE_NEW, java.nio.file.StandardOpenOption.WRITE)
            preparedScratch = scratch
            RuntimeExecutionTrace.mark(Stage.OPS_BUILD_SPEC)
            val spec = PRootLaunchSpec(File(context.applicationInfo.nativeLibraryDir), writable, scratch,
                "/workspace" + (if (cwd == ".") "" else "/$cwd"), "/home/floe", "/tmp",
                listOf(LinuxBind(workspace, "/workspace"), LinuxBind(File("/dev"), "/dev"), LinuxBind(File("/proc"), "/proc")) +
                    RuntimeNetworkConfiguration.prepareBinds(context, scratch),
                RunOwnership(lease.environmentID, descriptor.getString("runID"), descriptor.getString("projectContainerID"), writable.path),
                emulateGuestRoot = true).command(listOf("/bin/sh", "-lc", command),
                    guestVariables(descriptor, writable, ordered) + extraEnvironment +
                        mapOf("FLOE_ENVIRONMENT_ID" to lease.environmentID), rows, columns,
                    stdinDelivery = if (stdinDelivery == "pipe") StdinDelivery.OneShotPipe
                    else StdinDelivery.PtyInput)
            latency.mark(LinuxRuntimePhaseTiming.Phase.SPEC)
            RuntimeExecutionTrace.mark(Stage.OPS_SPEC_READY)
            RuntimeExecutionTrace.mark(Stage.OPS_SPAWN)
            when (val outcome = supervisor.start(
                spec, LeaseToken(lease.id, descriptor.getString("runID")),
                onTerminal = { terminal.set(it) },
                admission = WorkloadAdmission.concurrent,
            )) {
                is StartOutcome.Refused -> error("Linux process was not admitted")
                is StartOutcome.Abandoned -> {
                    safeToAbandon = outcome.terminal.quiescence == null || outcome.terminal.quiescence is Quiescence.Proven
                    error("Linux process launch failed")
                }
                is StartOutcome.Accepted -> {
                    latency.mark(LinuxRuntimePhaseTiming.Phase.SPAWN)
                    RuntimeExecutionTrace.mark(Stage.OPS_SPAWN_ACCEPTED)
                    // REAL EXECUTION ADMISSION. The supervisor accepted the
                    // spawn here; the caller's command budget begins at this
                    // monotonic instant and nowhere earlier. Recovery,
                    // configure, acquire, cold rootfs materialization, the
                    // workspace import, spec build and spawn are PREPARATION
                    // bounded by their own phases — they must never consume
                    // the command timeout.
                    val admittedAtMillis = SystemClock.elapsedRealtime()
                    safeToAbandon = false
                    val isOwner = !isReuseParticipant
                    // Hand the START's OWN cancellation token to the Running;
                    // the map entry is removed only by this start's finally,
                    // after Running is published. A target stop that lands in
                    // that handoff window therefore cannot be lost.
                    val startCancellation = checkNotNull(cancelledStarts[request.id]) {
                        "startCancellationMissing"
                    }
                    val owned = Running(lease, outcome.job, null,
                        executionDeadlineMillis(admittedAtMillis, seconds),
                        scratch, role, projectID, workspace, isOwner, workspaceSession, imported,
                        request.id, startCancellation, latency, environmentSnapshot)
                    owned.startCancelled.set(isCancelled())
                    child = owned
                    if (isOwner) {
                        workspaceOwners[projectID] = lease.id
                        startedOwner = true
                    } else {
                        workspaceParticipants.getOrPut(projectID) { java.util.concurrent.ConcurrentHashMap.newKeySet() }
                            .add(lease.id)
                        registeredParticipant = true
                    }
                    running[lease.id] = owned
                    synchronized(owned) {
                        authority.started(lease, outcome.job.rootBirth)
                        owned.authorityBound = true
                    }
                    if (isOwner) {
                        // P03: start the RUNNING per-workspace bidirectional
                        // delta lane immediately; Project B's report reaches
                        // Core while Project A's web server stays up.
                        checkNotNull(workspaceSession)?.let { liveSession ->
                            liveSyncSessions[lease.id] = liveSession
                            liveSyncCoordinator.attach(
                                projectID = projectID,
                                ownerLeaseID = lease.id,
                                isOwnerLive = {
                                    running[lease.id] === owned && !owned.finished.get() &&
                                        owned.terminal.get() == null && !owned.startCancelled.get()
                                },
                            )
                        }
                    }
                    latency.mark(LinuxRuntimePhaseTiming.Phase.BIND)
                    RuntimeExecutionTrace.mark(Stage.OPS_BIND_STARTED)
                    pumpExecutor.execute {
                        RuntimeExecutionTrace.mark(Stage.OPS_PUMP_ENTER)
                        try {
                            while (owned.job.stateNow != JobState.TERMINATED) {
                                if (isStartCancelled(owned) || canceled(cancelled)) {
                                    owned.job.requestCancel(owned.stopCause.capture(ShellStopReason.USER_STOP).wireValue)
                                }
                                else if (SystemClock.elapsedRealtime() >= owned.deadline) {
                                    owned.job.requestCancel(owned.stopCause.capture(ShellStopReason.TIMEOUT).wireValue)
                                }
                                val pumped = owned.job.pump()
                                if (pumped is PumpOutcome.Blocked || pumped is PumpOutcome.QuiescePending || pumped is PumpOutcome.ReadFailed) break
                            }
                            RuntimeExecutionTrace.mark(Stage.OPS_PUMP_ENDED)
                            owned.terminal.set(terminal.get())
                            finish(owned)
                            RuntimeExecutionTrace.mark(Stage.OPS_FINISH_RETURNED)
                        } catch (_: Exception) {
                            RuntimeExecutionTrace.mark(Stage.OPS_PUMP_EXCEPTION)
                            owned.nativeReleaseFailed = true
                        }
                        reconcileUntilReleased(owned, terminal)
                    }
                    return JSONObject().put("sessionID", lease.id).put("environmentID", lease.environmentID)
                        .put("runtimeGeneration", RuntimeProcessIdentity.bootToken)
                        .put("leaseRole", role.wireName)
                        .put("workspaceOwner", isOwner)
                        .put("prepareReused", materialized.reused)
                        .put("prepareMillis", prepareMillis)
                        .put("prepareCopiedBytes", materialized.copiedBytes)
                        .put("importMillis", importMillis)
                        .put("importedEntries", importedEntries)
                        .put("newInputEntries", newInputEntries)
                        .put("retainedInputEntries", retainedInputEntries)
                }
            }
        } catch (failure: Exception) {
            RuntimeExecutionTrace.mark(Stage.OPS_START_EXCEPTION)
            latency.publish(
                if (safeToAbandon) LinuxRuntimePhaseTiming.TERMINAL_FAILED
                else LinuxRuntimePhaseTiming.TERMINAL_RETAINED)
            if (safeToAbandon) {
                liveSyncCoordinator.detach(projectID, lease.id)
                liveSyncSessions.remove(lease.id)
                runCatching { preparedWorkspace?.close() }
                preparedScratch?.let { RuntimeNetworkConfiguration.release(it) }
                // The native abandon reply is the ONLY ack that settles this
                // never-started lease. A failed abandon retains the exact
                // held lease/start/role maps (and any owner/participant
                // registration) so a later foreground-permit loss is not
                // misread as an already-settled participant. The original
                // start failure is still the exception rethrown below.
                val abandonAcknowledged = runCatching {
                    if (transactional) environmentTransactions.recover(File(root, "Environments/Containers"))
                    authority.abandonUnstarted(lease)
                }.isSuccess
                val cleanup = startAbandonCleanup(
                    abandonAcknowledged = abandonAcknowledged,
                    startedOwner = startedOwner,
                    registeredParticipant = registeredParticipant,
                )
                if (cleanup.removeHeldLease) heldLeases.remove(lease.id)
                if (cleanup.removeLeaseStart) leaseStartIDs.remove(lease.id)
                if (cleanup.removeLeaseRole) leaseRoles.remove(lease.id)
                if (cleanup.removeWorkspaceOwner) workspaceOwners.remove(projectID, lease.id)
                if (cleanup.removeParticipant) workspaceParticipants[projectID]?.remove(lease.id)
                preparedScratch?.let { cleanupScratch(it, lease.id) }
                if (!abandonAcknowledged && transactional) {
                    val retainedOwner = startedOwner
                    val retainedParticipant = registeredParticipant
                    retainedAbandon = {
                        synchronized(lease) {
                            if (heldLeases[lease.id] === lease && running[lease.id] == null) {
                                workspaceGate.lock()
                                try {
                                    environmentTransactions.recover(File(root, "Environments/Containers"))
                                    authority.abandonUnstarted(lease)
                                    val settled = startAbandonCleanup(true, retainedOwner, retainedParticipant)
                                    if (settled.removeHeldLease) heldLeases.remove(lease.id, lease)
                                    if (settled.removeLeaseStart) leaseStartIDs.remove(lease.id)
                                    if (settled.removeLeaseRole) leaseRoles.remove(lease.id)
                                    if (settled.removeWorkspaceOwner) workspaceOwners.remove(projectID, lease.id)
                                    if (settled.removeParticipant) workspaceParticipants[projectID]?.remove(lease.id)
                                    retainedTransactionAbandons.remove(lease.id)
                                } finally { workspaceGate.unlock() }
                                runCatching { onOwnedWorkReleased() }
                            }
                        }
                    }
                }
            } else child?.let { owned ->
                owned.startCancelled.set(true)
                val stopped = runCatching {
                    owned.job.requestCancel(owned.stopCause.capture(ShellStopReason.START_BINDING_FAILED).wireValue)
                }.getOrNull()
                if (stopped is CancelOutcome.Terminated) owned.terminal.set(stopped.terminal)
                reconcileUntilReleased(owned, terminal)
            }
            throw failure
        } finally {
            cancelledStarts.remove(request.id)
            if (workspaceGate.isHeldByCurrentThread) workspaceGate.unlock()
            retainedAbandon?.let { if (heldLeases[lease.id] === lease) retainedTransactionAbandons[lease.id] = it }
        }
    }

    /**
     * C01 managed-service stdio start. The child is the SAME validated PRoot
     * guest launch as every other workload, but with THREE distinct pipes and
     * NO PTY, under the trusted `.service` role:
     *
     *   child fd0 <- parent stdin pipe (data + real descriptor EOF)
     *   child fd1 -> parent stdout pipe (newline JSON-RPC; never merged)
     *   child fd2 -> parent stderr pipe (diagnostics only)
     *
     * The payload carries an exact, already-validated argv (not a shell
     * string) and a workspace-relative cwd. `command` is resolved to an
     * absolute GUEST path: a bare name is searched inside the selected
     * environment's own writable root using the fixed guest PATH order; a
     * relative path is resolved against the validated cwd; an absolute path is
     * used verbatim. A component `..`, an empty command or a command that is
     * not found refuses BEFORE a process exists. No host interpreter is ever
     * consulted and no shell metacharacter expansion happens.
     */
    private fun startStdio(request: RuntimeWire.Request, workspaceGrant: android.os.IBinder,
                           cancelled: () -> Boolean): JSONObject {
        val payload = request.payload
        fields(payload, setOf("projectID", "runID", "conversationID", "environmentID",
            "command", "arguments", "cwd", "timeoutSeconds", "leaseRole"))
        check(installID.get() == null && activePreflightID.get() == null) { "runtimeBusy" }
        val role = WorkloadRole.fromWire(payload.optString("leaseRole"))
            ?: throw IllegalArgumentException("leaseRole invalid")
        require(role == WorkloadRole.SERVICE) { "stdio.start requires the service lease role" }
        synchronized(admissionBudget) {
            val live = running.values.filter { !it.finished.get() }
            require(live.count { it.role == role } < role.maximumConcurrent) {
                "workloadCapacity:${role.wireName}"
            }
            require(live.size < MAX_CONCURRENT_WORKLOADS) { "workloadCapacity:total" }
        }
        val projectID = payload.getString("projectID")
        val runID = payload.getString("runID")
        val command = payload.getString("command")
        require(command.isNotBlank() && command.toByteArray(Charsets.UTF_8).size <= 512 &&
            '\u0000' !in command && '\n' !in command && '\r' !in command) { "stdioCommand invalid" }
        val argumentArray = payload.optJSONArray("arguments") ?: org.json.JSONArray()
        require(argumentArray.length() <= 64)
        val arguments = (0 until argumentArray.length()).map { index ->
            val value = argumentArray.opt(index)
            require(value is String && value.toByteArray(Charsets.UTF_8).size <= 4_096 &&
                '\u0000' !in value && '\n' !in value && '\r' !in value) { "stdioArguments invalid" }
            value as String
        }
        val cwd = payload.optString("cwd", ".")
        require(!cwd.startsWith('/') && '\u0000' !in cwd && cwd.length <= 4096 &&
            cwd.split('/').none { it == ".." }) { "stdioCwd invalid" }
        val seconds = payload.optDouble("timeoutSeconds", 86_400.0)
        require(seconds.isFinite() && seconds in 0.05..86_400.0)
        check(cancelledStarts.putIfAbsent(request.id, AtomicBoolean()) == null) { "duplicateStart" }
        fun isCancelled(): Boolean =
            canceled(cancelled) || cancelledStarts[request.id]?.get() == true
        if (running.isEmpty()) {
            RuntimeExecutionTrace.mark(Stage.OPS_RECOVER)
            recover()
        }
        configure()
        val lease = authority.acquire(payload)
        heldLeases[lease.id] = lease
        leaseStartIDs[lease.id] = request.id
        leaseRoles[lease.id] = role
        var child: Running? = null
        var preparedScratch: File? = null
        var preparedWorkspace: RuntimeWorkspaceSession? = null
        var safeToAbandon = true
        var startedOwner = false
        var registeredParticipant = false
        val terminal = AtomicReference<WorkloadTerminal?>(null)
        try {
            workspaceGate.lock()
            val descriptor = lease.descriptor
            val writable = ownedPath(descriptor.getString("writableLayer"))
            val layers = descriptor.getJSONArray("orderedLayers")
            val ordered = (0 until layers.length()).map { ownedPath(layers.getString(it)) }
            val prepareStart = SystemClock.elapsedRealtime()
            val kernel = runCatching { android.system.Os.uname().release }.getOrNull()
            val syncfsReportsErrors = kernel != null && reportsSyncfsWritebackErrors(kernel)
            RuntimeExecutionTrace.materializeProgress(
                if (syncfsReportsErrors) "BARRIER_SYNCFS" else "BARRIER_PER_FILE", 0, 0, 0)
            val barrier: ((java.nio.file.Path) -> Unit)? = if (syncfsReportsErrors) {
                { stage -> PosixBridge.syncfsDirectory(stage.toString()) }
            } else null
            val materialized = LinuxRootfsMaterializer(
                durabilityBarrier = barrier,
                ownerUid = android.os.Process.myUid(),
                sourceMutationsAllowed = { running.isEmpty() },
                progress = { value ->
                    RuntimeExecutionTrace.materializeProgress(
                        value.phase.name, value.entries, value.bytes, value.elapsedMillis)
                },
            ).prepare(
                LinuxRootfsMaterializer.Plan(lease.environmentID, descriptor.getString("baseRevision"),
                    writable, ordered)) { cancelled() }
            val prepareMillis = SystemClock.elapsedRealtime() - prepareStart
            check(!cancelled())
            val workspace = ownedPath(descriptor.getString("workspaceRoot"))
            val liveProjectOwners = running.values.filter {
                it.projectID == projectID && it.workspaceOwner && !it.finished.get()
            }.map { it.lease.id }
            val retainedOwnerLeaseID = workspaceOwners[projectID]?.takeIf { id ->
                running[id]?.finished?.get() == false
            }
            val admission = resolveWorkspaceAdmission(
                requestedShared = false,
                expectedOwnerSessionID = null,
                projectOwnerLeaseID = retainedOwnerLeaseID,
                liveProjectOwnerLeaseIDs = liveProjectOwners,
                deferredLive = deferredExports.containsKey(projectID),
            )
            admission.refusal?.let { error(it) }
            val sharedOwner: Running? = admission.ownerLeaseID?.let { running[it] }
            val isReuseParticipant = admission.participant
            var workspaceSession: RuntimeWorkspaceSession? = null
            var imported: WorkspaceImportReceipt? = null
            var importMillis = 0L
            var importedEntries = 0L
            var newInputEntries = 0
            var retainedInputEntries = 0
            if (!isReuseParticipant) {
                preparation.invalidate(projectID)
                exportStatuses.remove(projectID)
                val session = openWorkspaceSession(workspaceGrant, projectID, runID, workspace)
                workspaceSession = session
                preparedWorkspace = session
                val importStart = SystemClock.elapsedRealtime()
                val receipt = session.importBeforeLaunch(WorkspaceCancelSignal { cancelled() })
                importMillis = SystemClock.elapsedRealtime() - importStart
                check(receipt.skippedCount == 0) { "Workspace snapshot contains unsupported entries" }
                imported = receipt
                importedEntries = (receipt.createdCount + receipt.replacedSyncedCount +
                    receipt.preservedUnsyncedCount + receipt.unchangedCount).toLong()
                check(!cancelled())
            } else {
                val baselineOwner = checkNotNull(sharedOwner?.workspace ?: deferredExports[projectID]?.workspace) {
                    "inputOwnerUnavailable"
                }
                openWorkspaceSession(workspaceGrant, projectID, runID, workspace).use { transfer ->
                    val receipt = transfer.importNewInputs(
                        WorkspaceCancelSignal { cancelled() }, baselineOwner::adoptNewInput)
                    check(receipt.skippedCount == 0 && receipt.conflictPaths.isEmpty()) { "newWorkspaceInputsUnavailable" }
                    newInputEntries = receipt.createdCount
                    retainedInputEntries = receipt.retainedExistingCount
                }
            }
            val scratchParent = File(root, "Scratch").apply { check(mkdirs() || isDirectory) }
            check(scratchParent.canonicalFile == scratchParent)
            val scratch = File(scratchParent, lease.id)
            java.nio.file.Files.createDirectory(scratch.toPath())
            java.nio.file.Files.write(File(scratch, ".floe-owner").toPath(), lease.id.toByteArray(Charsets.UTF_8),
                java.nio.file.StandardOpenOption.CREATE_NEW, java.nio.file.StandardOpenOption.WRITE)
            preparedScratch = scratch
            val guestArgv = resolveStdioArgv(command, arguments, cwd, writable)
            val spec = PRootLaunchSpec(File(context.applicationInfo.nativeLibraryDir), writable, scratch,
                "/workspace" + (if (cwd == "." || cwd.isEmpty()) "" else "/$cwd"), "/home/floe", "/tmp",
                listOf(LinuxBind(workspace, "/workspace"), LinuxBind(File("/dev"), "/dev"),
                    LinuxBind(File("/proc"), "/proc")) +
                    RuntimeNetworkConfiguration.prepareBinds(context, scratch),
                RunOwnership(lease.environmentID, descriptor.getString("runID"),
                    descriptor.getString("projectContainerID"), writable.path),
                emulateGuestRoot = true).command(guestArgv,
                    guestVariables(descriptor, writable, ordered) +
                        mapOf("FLOE_ENVIRONMENT_ID" to lease.environmentID),
                    24, 80, stdinDelivery = StdinDelivery.OneShotPipe)
            when (val outcome = supervisor.startPipe(
                spec, LeaseToken(lease.id, descriptor.getString("runID")),
                onTerminal = { terminal.set(it) },
                admission = WorkloadAdmission.concurrent,
            )) {
                is PipeStartOutcome.Refused -> error("Linux stdio process was not admitted")
                is PipeStartOutcome.Abandoned -> {
                    safeToAbandon = outcome.terminal.quiescence == null ||
                        outcome.terminal.quiescence is Quiescence.Proven
                    error("Linux stdio process launch failed")
                }
                is PipeStartOutcome.Accepted -> {
                    val admittedAtMillis = SystemClock.elapsedRealtime()
                    safeToAbandon = false
                    val isOwner = !isReuseParticipant
                    val startCancellation = checkNotNull(cancelledStarts[request.id]) {
                        "startCancellationMissing"
                    }
                    val owned = Running(lease, outcome.job, outcome.job,
                        executionDeadlineMillis(admittedAtMillis, seconds),
                        scratch, role, projectID, workspace, isOwner, workspaceSession, imported,
                        request.id, startCancellation, LinuxRuntimePhaseTiming.begin())
                    owned.startCancelled.set(isCancelled())
                    child = owned
                    if (isOwner) {
                        workspaceOwners[projectID] = lease.id
                        startedOwner = true
                    } else {
                        workspaceParticipants.getOrPut(projectID) {
                            java.util.concurrent.ConcurrentHashMap.newKeySet()
                        }.add(lease.id)
                        registeredParticipant = true
                    }
                    running[lease.id] = owned
                    synchronized(owned) {
                        authority.started(lease, outcome.job.rootBirth)
                        owned.authorityBound = true
                    }
                    if (isOwner) {
                        checkNotNull(workspaceSession)?.let { liveSession ->
                            liveSyncSessions[lease.id] = liveSession
                            liveSyncCoordinator.attach(
                                projectID = projectID,
                                ownerLeaseID = lease.id,
                                isOwnerLive = {
                                    running[lease.id] === owned && !owned.finished.get() &&
                                        owned.terminal.get() == null && !owned.startCancelled.get()
                                },
                            )
                        }
                    }
                    pumpExecutor.execute {
                        try {
                            while (owned.job.stateNow != JobState.TERMINATED) {
                                if (isStartCancelled(owned) || canceled(cancelled)) {
                                    owned.job.requestCancel(owned.stopCause.capture(ShellStopReason.USER_STOP).wireValue)
                                } else if (SystemClock.elapsedRealtime() >= owned.deadline) {
                                    owned.job.requestCancel(owned.stopCause.capture(ShellStopReason.TIMEOUT).wireValue)
                                }
                                val pumped = owned.job.pump()
                                if (pumped is PumpOutcome.Blocked || pumped is PumpOutcome.QuiescePending ||
                                    pumped is PumpOutcome.ReadFailed) break
                            }
                            owned.terminal.set(terminal.get())
                            finish(owned)
                        } catch (_: Exception) {
                            owned.nativeReleaseFailed = true
                        }
                        reconcileUntilReleased(owned, terminal)
                    }
                    return JSONObject().put("sessionID", lease.id)
                        .put("environmentID", lease.environmentID)
                        .put("runtimeGeneration", RuntimeProcessIdentity.bootToken)
                        .put("leaseRole", role.wireName)
                        .put("workspaceOwner", isOwner)
                        .put("prepareReused", materialized.reused)
                        .put("prepareMillis", prepareMillis)
                        .put("prepareCopiedBytes", materialized.copiedBytes)
                        .put("importMillis", importMillis)
                        .put("importedEntries", importedEntries)
                        .put("newInputEntries", newInputEntries)
                        .put("retainedInputEntries", retainedInputEntries)
                        .put("stdioContractVersion", RuntimeKernel.STDIO_CONTRACT)
                }
            }
        } catch (failure: Exception) {
            RuntimeExecutionTrace.mark(Stage.OPS_START_EXCEPTION)
            if (safeToAbandon) {
                liveSyncCoordinator.detach(projectID, lease.id)
                liveSyncSessions.remove(lease.id)
                runCatching { preparedWorkspace?.close() }
                preparedScratch?.let { RuntimeNetworkConfiguration.release(it) }
                val abandonAcknowledged = runCatching { authority.abandonUnstarted(lease) }.isSuccess
                val cleanup = startAbandonCleanup(
                    abandonAcknowledged = abandonAcknowledged,
                    startedOwner = startedOwner,
                    registeredParticipant = registeredParticipant,
                )
                if (cleanup.removeHeldLease) heldLeases.remove(lease.id)
                if (cleanup.removeLeaseStart) leaseStartIDs.remove(lease.id)
                if (cleanup.removeLeaseRole) leaseRoles.remove(lease.id)
                if (cleanup.removeWorkspaceOwner) workspaceOwners.remove(projectID, lease.id)
                if (cleanup.removeParticipant) workspaceParticipants[projectID]?.remove(lease.id)
                preparedScratch?.let { cleanupScratch(it, lease.id) }
            } else child?.let { owned ->
                owned.startCancelled.set(true)
                val stopped = runCatching {
                    owned.job.requestCancel(owned.stopCause.capture(ShellStopReason.START_BINDING_FAILED).wireValue)
                }.getOrNull()
                if (stopped is CancelOutcome.Terminated) owned.terminal.set(stopped.terminal)
                reconcileUntilReleased(owned, terminal)
            }
            throw failure
        } finally {
            cancelledStarts.remove(request.id)
            if (workspaceGate.isHeldByCurrentThread) workspaceGate.unlock()
        }
    }

    /**
     * Resolve the saved command to an absolute GUEST path without a shell.
     * The pure resolver is [C01StdioCommand]; this wrapper only binds the
     * SELECTED environment's own writable root (never a host PATH).
     */
    private fun resolveStdioArgv(command: String, arguments: List<String>,
                                 cwd: String, writable: File): List<String> =
        C01StdioCommand.resolve(command, arguments, cwd, writable)

    /**
     * Memory-only page of BOTH stdio streams. `stdout` and `stderr` are
     * independent cursors/EOF flags; a gap in either is reported, never
     * silently resynchronized. Works for a completed session too (the rings
     * and terminal fields stay readable until the bounded completed ring
     * evicts the record).
     */
    private fun stdioPoll(payload: JSONObject): JSONObject {
        fields(payload, setOf("sessionID", "stdoutCursor", "stderrCursor", "maxBytes"))
        val sessionID = payload.getString("sessionID")
        val owned = sessionReads.find(sessionID)
        if (owned == null) {
            // The session was already settled AND evicted from the bounded
            // completed ring. Nothing survives to read: report a real closed
            // terminal envelope (never fabricated bytes, never a hang).
            return JSONObject().put("sessionID", sessionID).put("state", "released")
                .put("stdoutBase64", "").put("stdoutCursor", 0L).put("stdoutGapBytes", 0L)
                .put("stdoutMore", false).put("stdoutDroppedBytes", 0L).put("stdoutEof", true)
                .put("stderrBase64", "").put("stderrCursor", 0L).put("stderrGapBytes", 0L)
                .put("stderrMore", false).put("stderrDroppedBytes", 0L).put("stderrEof", true)
                .put("leaseReleased", true).put("cancelled", false)
        }
        val pipe = owned.stdio
            ?: throw IllegalArgumentException("Not a separated stdio session")
        val stdoutCursor = payload.optLong("stdoutCursor", 0)
        val stderrCursor = payload.optLong("stderrCursor", 0)
        val max = payload.optInt("maxBytes", 16_384)
        require(stdoutCursor >= 0 && stderrCursor >= 0 && max in 1..16_384)
        val pages = pipe.pages(stdoutCursor, stderrCursor, max)
        val terminal = owned.terminal.get()
        // ONE immutable release snapshot for the WHOLE frame: finish() assigns
        // workspaceResult BEFORE owned.finished becomes true, so a poll that
        // re-reads finished separately from the workspace metadata could mix
        // leaseReleased=false with workspaceStatus="deferred" — the exact
        // combination the trusted Swift poll decoder correctly refuses as
        // malformed. Publish export/workspace metadata ONLY from the same true
        // snapshot (the decoder contract: a deferred status only ever rides a
        // released terminal).
        val released = owned.finished.get()
        return JSONObject().put("sessionID", owned.lease.id)
            .put("state", if (owned.nativeReleaseFailed) "lease_retained"
                else owned.job.stateNow.name.lowercase())
            .put("stdoutBase64", Base64.encodeToString(pages.stdout.bytes, Base64.NO_WRAP))
            .put("stdoutCursor", pages.stdout.nextCursor)
            .put("stdoutGapBytes", pages.stdout.gapBytes)
            .put("stdoutMore", pages.stdout.truncatedMore)
            .put("stdoutDroppedBytes", pages.stdout.totalDroppedBytes)
            .put("stdoutEof", pages.stdoutEof)
            .put("stderrBase64", Base64.encodeToString(pages.stderr.bytes, Base64.NO_WRAP))
            .put("stderrCursor", pages.stderr.nextCursor)
            .put("stderrGapBytes", pages.stderr.gapBytes)
            .put("stderrMore", pages.stderr.truncatedMore)
            .put("stderrDroppedBytes", pages.stderr.totalDroppedBytes)
            .put("stderrEof", pages.stderrEof)
            .put("leaseReleased", released)
            .put("cancelled", terminal is WorkloadTerminal.Cancelled)
            .put("cleanupDeferred", owned.cleanupDeferred)
            .also { result ->
                (terminal as? WorkloadTerminal.Cancelled)?.let {
                    result.put("stopReason", it.reason)
                }
            }
            .also { result ->
                (terminal as? WorkloadTerminal.Completed)?.let {
                    result.put("exitCode", it.exit.exitCode)
                    result.put("termSig", it.exit.termSig)
                    result.put("waitErrno", it.exit.waitErrno)
                }
                (terminal as? WorkloadTerminal.Cancelled)?.let {
                    result.put("exitCode", it.exit.exitCode)
                    result.put("termSig", it.exit.termSig)
                    result.put("waitErrno", it.exit.waitErrno)
                }
            }
            .also { result -> putWorkspaceExportFrame(result, released, owned.workspaceResult, owned.workspaceOwner) }
            .also { result ->
                val stdin = pipe.stdinStatus()
                result.put("stdin", JSONObject().put("delivery", "pipe")
                    .put("acceptedBytes", stdin.acceptedBytes).put("eof", stdin.eofDelivered)
                    .also { value -> stdin.lastErrno?.let { value.put("lastErrno", it) } })
            }
    }

    /** One bounded stdin page into the owned stdio pipe (never a PTY write). */
    private fun stdioWrite(payload: JSONObject): JSONObject {
        fields(payload, setOf("sessionID", "dataBase64"))
        val sessionID = payload.getString("sessionID")
        val owned = running[sessionID]
        if (owned == null || owned.stdio == null) {
            return JSONObject().put("acceptedBytes", 0).put("partial", false)
                .put("errno", 9 /* EBADF: the owned pipe is gone */)
                .put("state", "released")
        }
        val pipe = owned.stdio
            ?: throw IllegalArgumentException("Not a separated stdio session")
        check(running[owned.lease.id] === owned) { "Session already finished" }
        val encoded = payload.getString("dataBase64")
        require(encoded.length <= 22_000)
        val bytes = Base64.decode(encoded, Base64.NO_WRAP)
        require(bytes.size <= 16_384)
        var accepted = 0
        var partial = false
        var errno: Int? = null
        while (accepted < bytes.size) {
            val take = minOf(pipe.maxStdinChunkBytes, bytes.size - accepted)
            when (val result = pipe.writeStdin(bytes, accepted, take)) {
                is StdinWrite.Complete -> accepted += result.bytes
                is StdinWrite.Partial -> {
                    accepted += result.bytes
                    partial = true
                    errno = result.errno
                    break
                }
                is StdinWrite.Failed -> {
                    accepted += result.bytesAlreadyWritten
                    errno = result.errno
                    break
                }
            }
        }
        return JSONObject().put("acceptedBytes", accepted).also {
            if (partial) it.put("partial", true)
            if (errno != null) it.put("errno", errno)
        }
    }

    /** Close the owned stdin write end: REAL descriptor EOF, never an exit. */
    private fun stdioStdinEof(payload: JSONObject): JSONObject {
        fields(payload, setOf("sessionID"))
        val sessionID = payload.getString("sessionID")
        val owned = sessionReads.find(sessionID)
        if (owned == null || owned.stdio == null) {
            return JSONObject().put("stdinEof", "rejected").put("reason", "sessionReleased")
                .put("leaseReleased", true)
        }
        val pipe = owned.stdio
            ?: throw IllegalArgumentException("Not a separated stdio session")
        if (running[owned.lease.id] !== owned) {
            return JSONObject().put("stdinEof", "rejected").put("reason", "sessionReleased")
                .put("leaseReleased", owned.finished.get())
        }
        return when (val eof = pipe.requestStdinEof()) {
            is StdinEof.Closed -> JSONObject().put("acceptedBytes", 0)
                .put("stdinEof", if (eof.idempotent) "closed-idempotent" else "closed")
            is StdinEof.Failed -> JSONObject().put("acceptedBytes", 0)
                .put("stdinEof", "failed").put("errno", eof.errno)
            is StdinEof.Rejected -> JSONObject().put("acceptedBytes", 0)
                .put("stdinEof", "rejected").put("reason", eof.reason)
        }
    }

    /** Per-session cancellation flag; a global stop uses the kernel's fence. */
    private fun isStartCancelled(owned: Running): Boolean = owned.startCancelled.get()

    /** A cancellation source that covers the global install/preflight flag. */
    private fun canceled(cancelled: () -> Boolean): Boolean = cancelPreparation.get() || cancelled()

    /** Translate ORIGINAL authority paths into this complete guest snapshot.
     * Never inherit Core/Android process environment or guess a write layer. */
    private fun guestVariables(descriptor: JSONObject, writable: File, ordered: List<File>): Map<String, String> {
        val variables = descriptor.getJSONObject("variables")
        val roots = (listOf(writable) + ordered).map { it.canonicalFile.toPath() }.distinct()
        fun guest(path: String): String {
            require(path.startsWith('/') && '\u0000' !in path)
            val normalized = File(path).canonicalFile.toPath()
            for (root in roots) if (normalized.startsWith(root)) return "/" + root.relativize(normalized).toString()
            require(path in setOf("/usr/bin", "/bin", "/usr/local/bin", "/usr/sbin", "/sbin", "/usr/local/sbin"))
            return path
        }
        check(ownedPath(descriptor.getString("home")).toPath().startsWith(writable.toPath()))
        check(ownedPath(descriptor.getString("tmp")).toPath().startsWith(writable.toPath()))
        check(guest(descriptor.getString("home")) == "/home/floe" && guest(descriptor.getString("tmp")) == "/tmp")
        val result = mutableMapOf("HOME" to "/home/floe", "TMPDIR" to "/tmp")
        for (key in listOf("PATH", "PYTHONPATH", "NODE_PATH")) {
            val paths = variables.getString(key).split(':').filter { it.isNotEmpty() }.map(::guest)
            result[key] = (paths + if (key == "PATH") listOf("/usr/local/sbin", "/usr/sbin", "/sbin") else emptyList())
                .distinct().joinToString(":")
        }
        return result
    }

    private fun finish(owned: Running) {
        synchronized(owned) {
            if (owned.finished.get()) return
            val terminal = owned.terminal.get() ?: return
            // G07.1 terminal04: the pump loop ended on a REAL terminal, so the
            // process/stop-proof window closes here; export + native release
            // are measured separately below (diagnostic only).
            owned.latency.mark(LinuxRuntimePhaseTiming.Phase.RUN)
            val exit: ExitResult
            val proof: Quiescence.Proven
            when (terminal) {
                is WorkloadTerminal.Completed -> { exit = terminal.exit; proof = terminal.quiescence }
                is WorkloadTerminal.Cancelled -> { exit = terminal.exit; proof = terminal.quiescence }
                is WorkloadTerminal.SpawnAbandoned -> return
            }
            if (!owned.authorityBound) {
                // A lost binding reply is retryable with the exact measured
                // root birth. No export/completion can precede that binding.
                authority.started(owned.lease, owned.job.rootBirth)
                owned.authorityBound = true
            }
            if (owned.workspaceOwner) {
                // P03: stop scheduling NEW live passes for this owner BEFORE
                // the exit reconciliation below. `exportAfterQuiescence` is
                // @Synchronized on the same session monitor, so it waits for
                // any already-entered delta pass to finish before the final
                // whole-tree export settles.
                liveSyncCoordinator.detach(owned.projectID, owned.lease.id)
                liveSyncSessions.remove(owned.lease.id)
            }
            // The ORIGINAL writable-export boundary is actual whole-runtime-UID
            // quiescence. While ANY sibling owned workload is live, every
            // owner close defers; the LAST global workload proves quiescence
            // and services every retained obligation (all projects) with the
            // exact owner's grant/import baseline. The gate keeps a new start
            // out of the UID between that proof and those exports.
            workspaceGate.lock()
            try {
                if (owned.workspaceResult == null) {
                    val othersLive = running.entries.any {
                        it.key != owned.lease.id && !it.value.finished.get()
                    }
                    if (othersLive) {
                        if (owned.workspaceOwner) {
                            deferredExports[owned.projectID] = DeferredExport(
                                projectID = owned.projectID,
                                environmentID = owned.lease.environmentID,
                                baseRevision = owned.lease.descriptor.optString("baseRevision"),
                                workspaceRoot = owned.workspaceRoot,
                                workspace = checkNotNull(owned.workspace),
                                imported = checkNotNull(owned.imported),
                                ownerStartID = owned.startID,
                            )
                            preparation.invalidate(owned.projectID)
                        }
                        owned.workspaceResult = deferredResult(owned.projectID)
                    } else {
                        // Remove self FIRST so the global proof sees no live
                        // owned job; the whole-UID census then proves the exact
                        // ORIGINAL export boundary (and may reap strays).
                        sessionReads.beginSettlement(owned.lease.id, owned)
                        running.remove(owned.lease.id, owned)
                        val globalProof = supervisor.globalQuiescence("workspace-export")
                        if (globalProof is Quiescence.Proven) {
                            owned.environmentTransaction?.let { transaction ->
                                if (!owned.networkReleased) {
                                    RuntimeNetworkConfiguration.release(owned.scratch)
                                    owned.networkReleased = true
                                }
                                if (owned.transactionReceipt == null) {
                                    owned.transactionReceipt = environmentTransactions.finish(transaction,
                                        terminal is WorkloadTerminal.Completed && exit.exitCode == 0 && !exit.signaled &&
                                            exit.termSig == 0 && exit.waitErrno == 0 && !owned.startCancelled.get())
                                }
                            }
                            if (owned.workspaceOwner) {
                                owned.workspaceResult = exportWorkspace(
                                    projectID = owned.projectID,
                                    environmentID = owned.lease.environmentID,
                                    baseRevision = owned.lease.descriptor.optString("baseRevision"),
                                    workspaceRoot = owned.workspaceRoot,
                                    workspace = checkNotNull(owned.workspace),
                                    imported = checkNotNull(owned.imported),
                                )
                            } else {
                                owned.workspaceResult = deferredResult(owned.projectID)
                            }
                            serviceDeferredExports(owned)
                        } else {
                            check(owned.environmentTransaction == null) { "Environment transaction still needs actual UID quiescence" }
                            // Never export without the real whole-UID proof.
                            // There is no later workload to retry, so the
                            // obligation is reported unknown and closed, never
                            // a fake synced/deferred success.
                            if (owned.workspaceOwner) {
                                runCatching { owned.workspace?.close() }
                                owned.workspaceResult = JSONObject()
                                    .put("workspaceStatus", "unknown")
                                    .put("workspaceKey", owned.projectID)
                            }
                            failDeferredExports(owned)
                        }
                    }
                }
            } finally {
                workspaceGate.unlock()
            }
            owned.latency.mark(LinuxRuntimePhaseTiming.Phase.EXPORT)
            // Release shared resolver/session resources while this original
            // lease still proves ownership, never after positive work removal.
            if (!owned.networkReleased) {
                RuntimeNetworkConfiguration.release(owned.scratch)
                owned.networkReleased = true
            }
            try {
                authority.complete(owned.lease, owned.job.rootBirth, exit, proof)
            } catch (failure: Exception) {
                owned.nativeReleaseFailed = true
                owned.latency.publish(LinuxRuntimePhaseTiming.TERMINAL_RETAINED)
                throw failure
            }
            owned.latency.mark(LinuxRuntimePhaseTiming.Phase.COMPLETE)
            // The authority hand-back is real: release the supervisor's
            // transient job entry (the deferred workspace obligation, if any,
            // lives in `deferredExports`, not in the process table).
            runCatching { supervisor.retireSettled(owned.job.lease) }
            // Native completion is authoritative. A later scratch-cleanup
            // failure must not turn a released lease into a fabricated live one.
            owned.nativeReleaseFailed = false
            owned.environmentTransaction?.let {
                // Cleanup cannot undo an acknowledged native release. A
                // terminal journal is safe to retry before the next admission.
                if (runCatching { environmentTransactions.release(it) }.isFailure) owned.cleanupDeferred = true
            }
            owned.finished.set(true)
            completed[owned.lease.id] = owned
            sessionReads.endSettlement(owned.lease.id, owned)
            while (completed.size > 32) completed.keys.firstOrNull()?.let { completed.remove(it) }
            running.remove(owned.lease.id, owned)
            heldLeases.remove(owned.lease.id)
            leaseStartIDs.remove(owned.lease.id)
            leaseRoles.remove(owned.lease.id)
            if (owned.workspaceOwner) {
                workspaceOwners.remove(owned.projectID, owned.lease.id)
            } else {
                workspaceParticipants[owned.projectID]?.remove(owned.lease.id)
            }
            // Keep the participant set entry while a deferred export still
            // exists: the last participant is identified from it.
            val participants = workspaceParticipants[owned.projectID]
            if (participants != null && participants.isEmpty() && !deferredExports.containsKey(owned.projectID)) {
                workspaceParticipants.remove(owned.projectID)
            }
            owned.cleanupDeferred = !cleanupScratch(owned.scratch, owned.lease.id) || owned.cleanupDeferred
            // G03-R3 first-start admission repair: notify the kernel that the
            // REAL owned-work release landed. The fence re-checks ownership,
            // so a sibling still live keeps it raised.
            runCatching { onOwnedWorkReleased() }
            // Published exactly once, after the REAL release path succeeded.
            owned.latency.publish(
                if (terminal is WorkloadTerminal.Cancelled) LinuxRuntimePhaseTiming.TERMINAL_CANCELLED
                else LinuxRuntimePhaseTiming.TERMINAL_EXITED)
        }
    }

    private fun deferredResult(projectID: String): JSONObject =
        JSONObject().put("workspaceStatus", "deferred").put("workspaceKey", projectID)

    /**
     * Exports ONE exact owner's workspace after the caller has proven the
     * real whole-runtime-UID quiescence. Records the actual outcome/status and
     * the validated preparation receipt; closes the Core grant session.
     */
    private fun exportWorkspace(
        projectID: String,
        environmentID: String,
        baseRevision: String,
        workspaceRoot: java.io.File,
        workspace: RuntimeWorkspaceSession,
        imported: WorkspaceImportReceipt,
    ): JSONObject {
        val outcome = try {
            workspace.exportAfterQuiescence(WorkspaceCancelSignal {
                Thread.currentThread().isInterrupted
            })
        } catch (_: Exception) {
            WorkspaceExportOutcome.RecoverableFailure("exportUnknown", true, imported.sessionKey)
        }
        val result = workspaceResult(outcome, imported).put("workspaceKey", projectID)
        runCatching { workspace.close() }
        val status = result.optString("workspaceStatus")
        if (status == "synced") {
            preparation.record(projectID, environmentID, baseRevision, workspaceRoot, 0L, 0L)
        } else {
            preparation.invalidate(projectID)
        }
        exportStatuses[projectID] = result
        return result
    }

    /** Services EVERY retained deferred export after global quiescence. */
    private fun serviceDeferredExports(current: Running) {
        for (deferred in deferredExports.values.toList()) {
            val result = exportWorkspace(
                projectID = deferred.projectID,
                environmentID = deferred.environmentID,
                baseRevision = deferred.baseRevision,
                workspaceRoot = deferred.workspaceRoot,
                workspace = deferred.workspace,
                imported = deferred.imported,
            )
            if (deferred.projectID == current.projectID) current.workspaceResult = result
            deferredExports.remove(deferred.projectID)
        }
    }

    /** No whole-UID proof: every obligation is honestly unknown, never saved. */
    private fun failDeferredExports(current: Running) {
        for (deferred in deferredExports.values.toList()) {
            val result = JSONObject().put("workspaceStatus", "unknown")
                .put("workspaceKey", deferred.projectID)
            runCatching { deferred.workspace.close() }
            exportStatuses[deferred.projectID] = result
            if (deferred.projectID == current.projectID) current.workspaceResult = result
            deferredExports.remove(deferred.projectID)
        }
    }

    /**
     * Read-only live guest file snapshot over the EXISTING runtime IPC.
     * Every identity clause is re-proven on THIS call: the addressed session
     * must still be live, belong to the exact project and environment, and
     * carry the caller's runtime-generation token. A stale/foreign address is
     * refused before any path is touched. The root is the live session's own
     * canonical workspace; no caller path selects it.
     */
    private fun liveFiles(request: RuntimeWire.Request): JSONObject {
        val payload = request.payload
        fields(payload, setOf("sessionID", "workspaceKey", "environmentID", "generation",
            "relativePath", "maxEntries", "maxDepth", "recursive", "offset", "maxBytes"))
        val sessionID = payload.getString("sessionID")
        val owned = running[sessionID] ?: return liveFilesRefusal("staleSession")
        if (payload.getString("workspaceKey") != owned.projectID) {
            return liveFilesRefusal("pathOutOfScope")
        }
        if (payload.getString("environmentID") != owned.lease.environmentID) {
            return liveFilesRefusal("environmentMismatch")
        }
        if (payload.getString("generation") != RuntimeProcessIdentity.bootToken) {
            return liveFilesRefusal("staleGeneration")
        }
        if (owned.finished.get() || owned.terminal.get() != null) return liveFilesRefusal("staleSession")
        return if (request.operation == "workspace.files.tree") {
            liveFiles.tree(owned.workspaceRoot, payload)
        } else {
            liveFiles.read(owned.workspaceRoot, payload)
        }
    }

    private fun liveFilesRefusal(code: String): JSONObject =
        JSONObject().put("state", "refused").put("code", code)

    /**
     * N07 R1 repair — the LIVE workspace half of the hot resource publish.
     * The destination is re-proved on THIS call: the exact project's LIVE
     * workspace owner (or its retained deferred export), the canonical
     * `Workspaces/<projectID>` directory, and the grant's own identity echo
     * inside the transfer session. The workspaceGate serializes the transfer
     * against starts and the whole-UID export paths exactly like a
     * participant start's own new-inputs import; an install/first-use
     * preflight owning the UID refuses (`runtimeBusy`) instead of racing its
     * full swap. Everything decision-shaped lives in
     * [RuntimeWorkspaceInputSync] (JVM-testable); this function only binds
     * the REAL runtime facts.
     */
    private fun syncWorkspaceInputs(request: RuntimeWire.Request, workspaceGrant: android.os.IBinder,
                                    cancelled: () -> Boolean): JSONObject {
        workspaceGate.lock()
        try {
            return RuntimeWorkspaceInputSync.execute(
                harness = InputSyncHarness(
                    workspacesRoot = File(root, "Workspaces"),
                    liveWorkspace = { projectID -> liveInputSyncWorkspace(projectID) },
                    openWorkspace = { projectID, runID, workspace ->
                        val session = openWorkspaceSession(workspaceGrant, projectID, runID, workspace)
                        InputSyncWorkspace(
                            importNewInputs = { cancel, baseline ->
                                session.importNewInputs(cancel, baseline::adopt)
                            },
                            close = { session.close() })
                    },
                    exclusiveWork = { hasExclusiveWork() }),
                payload = request.payload,
                cancelled = cancelled)
        } finally {
            workspaceGate.unlock()
        }
    }

    /** The LIVE workspace facts for one exact project: the running owner,
     *  else the retained deferred export whose guest tree participants still
     *  mount. Anything else (settled, foreign, never-started) is null — the
     *  honest `workspaceNotLive` boundary, never a fresh import into a dead
     *  tree. */
    private fun liveInputSyncWorkspace(projectID: String): LiveInputSyncWorkspace? {
        val owner = workspaceOwners[projectID]?.let { running[it] }
            ?.takeIf {
                !it.finished.get() && it.terminal.get() == null &&
                    it.workspaceOwner && it.projectID == projectID
            }
        if (owner != null) {
            val workspace = owner.workspace ?: return null
            return LiveInputSyncWorkspace(
                owner.workspaceRoot, InputSyncBaseline(workspace::adoptNewInput))
        }
        val deferred = deferredExports[projectID] ?: return null
        return LiveInputSyncWorkspace(
            deferred.workspaceRoot, InputSyncBaseline(deferred.workspace::adoptNewInput))
    }

    /**
     * P03 — immediate RUNNING bidirectional delta pass for ONE exact live
     * project. Identity is re-proven against the LIVE workspace owner (never a
     * caller-selected path or a settled/foreign session), and the session's
     * own grant performs the transfer. The caller's foreground/lease ownership
     * was already checked by RuntimeKernel; a stop/rebind fences the pass.
     */
    private fun syncLiveWorkspace(request: RuntimeWire.Request, cancelled: () -> Boolean): JSONObject {
        val payload = request.payload
        fields(payload, setOf("projectID", "runID", "dirtyPaths"))
        val projectID = payload.getString("projectID")
        val dirty = LinkedHashSet<String>()
        payload.optJSONArray("dirtyPaths")?.let { array ->
            for (index in 0 until minOf(array.length(), 64)) {
                val path = array.optString(index)
                if (com.floe.android.workspacebridge.WorkspaceRelativeValidation.validate(path) != null) {
                    dirty.add(path)
                }
            }
        }
        if (hasExclusiveWork() || cancelled()) {
            return JSONObject().put("state", "refused").put("code", "runtimeBusy")
        }
        val owner = workspaceOwners[projectID]?.let { running[it] }
            ?.takeIf {
                !it.finished.get() && it.terminal.get() == null &&
                    it.workspaceOwner && it.projectID == projectID
            }
            ?: return JSONObject().put("state", "refused").put("code", "workspaceNotLive")
        if (payload.optString("runID").isNotEmpty() &&
            payload.getString("runID") != owner.lease.descriptor.optString("runID")) {
            return JSONObject().put("state", "refused").put("code", "workspaceIdentityChanged")
        }
        val session = liveSyncSessions[owner.lease.id]
            ?: return JSONObject().put("state", "refused").put("code", "workspaceNotLive")
        // Exactly ONE immediate pass per explicit request (never also queued
        // onto the periodic coordinator); @Synchronized on the session
        // serializes against a periodic pass already in flight.
        return try {
            val summary = session.syncLiveChanges(WorkspaceCancelSignal {
                cancelled() || owner.finished.get() || owner.terminal.get() != null
            }, dirty)
            if (owner.finished.get() || owner.terminal.get() != null) {
                return JSONObject().put("state", "refused").put("code", "workspaceNotLive")
            }
            val result = WorkspaceLiveSyncCoordinator.LivePassResult(
                summary.state, summary.uploaded, summary.downloaded, summary.trashed,
                summary.waiting, summary.conflicts, summary.trashTotalBytes)
            liveSyncCoordinator.recordPassResult(projectID, owner.lease.id, result)
            JSONObject()
                .put("state", summary.state)
                .put("uploaded", summary.uploaded)
                .put("downloaded", summary.downloaded)
                .put("trashed", summary.trashed)
                .put("waiting", org.json.JSONArray().apply { summary.waiting.forEach { put(it) } })
                .put("conflicts", org.json.JSONArray().apply { summary.conflicts.forEach { put(it) } })
                .put("trashBytes", summary.trashTotalBytes)
        } catch (failure: com.floe.android.workspacebridge.WorkspaceBridgeException) {
            JSONObject().put("state", "refused")
                .put("code", failure.code.take(48))
        }
    }

    /** Memory-only live sync projection for the Files surface. */
    private fun syncStatus(payload: JSONObject): JSONObject {
        fields(payload, setOf("projectID", "workspaceKey"))
        val key = payload.optString("projectID").takeIf { it.isNotEmpty() }
            ?: payload.optString("workspaceKey")
        require(key.isNotEmpty()) { "projectID required" }
        return liveSyncCoordinator.status(key)
    }

    /** Recompute the authoritative export outcome for status reads. */
    private fun exportStatus(payload: JSONObject): JSONObject {
        fields(payload, setOf("workspaceKey"))
        val key = payload.getString("workspaceKey")
        val base = exportStatuses[key]?.let { JSONObject(it.toString()) }
            ?: JSONObject().put("workspaceStatus", if (deferredExports.containsKey(key)) "pending" else "unknown")
        return base.put("liveSync", liveSyncCoordinator.status(key))
    }

    private fun workspaceResult(outcome: WorkspaceExportOutcome, receipt: WorkspaceImportReceipt): JSONObject {
        val sessionKey = receipt.sessionKey
        val status = when (outcome) {
            is WorkspaceExportOutcome.Synced -> "synced"
            is WorkspaceExportOutcome.Conflict -> if (outcome.status == "aborted") "aborted" else "conflict"
            is WorkspaceExportOutcome.RecoverableFailure -> "error"
        }
        return JSONObject().put("workspaceStatus", status).also {
            if (status != "synced" && sessionKey.matches(Regex("^[0-9a-f]{32}$"))) {
                it.put("workspaceRecoveryRef", sessionKey)
            }
            // Additive OPTIONAL per-execution recovery projection built ONLY
            // from this session's OWN original receipt + typed outcome. It
            // never changes workspaceStatus semantics; consumers treat a
            // missing object exactly like the pre-feature legacy results.
            RuntimeWorkspaceSession.executionRecoveryJSON(receipt, outcome)?.let { recovery ->
                it.put("workspaceRecovery", recovery)
            }
        }
    }

    private fun matching(payload: JSONObject): Running {
        val id = payload.getString("sessionID")
        return sessionReads.find(id) ?: error("Unknown Linux session")
    }

    /**
     * C01 owned readiness proof. The service session's engine lease id is the
     * key; its root process is the PRoot child launched for that workload.
     * We inspect only the runtime UID's own /proc entries:
     *   1. collect the session process tree (bounded),
     *   2. collect SOCKET fds owned by those pids,
     *   3. match a LISTEN socket in /proc/net/tcp{,6} for the declared port.
     * A permission/read failure, a finished session or no owned LISTEN socket
     * answers `starting`/`unknown`; it never answers ready. No connection is
     * made and no process is started.
     */
    private fun serviceReadiness(payload: JSONObject): JSONObject {
        fields(payload, setOf("sessionID", "port"))
        val sessionID = payload.getString("sessionID")
        val port = payload.getInt("port")
        require(port in 1024..65535)
        val owned = running[sessionID]
        if (owned == null || owned.finished.get() || owned.role != WorkloadRole.SERVICE) {
            return JSONObject().put("state", "starting").put("port", port)
                .put("owned", false).put("detail", "sessionNotLive")
        }
        val pids = serviceProcessTree(owned.job.pid)
        if (pids.isEmpty()) {
            return JSONObject().put("state", "starting").put("port", port)
                .put("owned", false).put("detail", "processTreeUnreadable")
        }
        val inodes = HashSet<String>()
        for (pid in pids) {
            val fdDir = java.io.File("/proc/$pid/fd")
            val entries = fdDir.list() ?: continue
            for (entry in entries) {
                val target = runCatching {
                    java.nio.file.Files.readSymbolicLink(java.io.File(fdDir, entry).toPath()).toString()
                }.getOrNull() ?: continue
                if (target.startsWith("socket:[") && target.endsWith("]")) {
                    inodes.add(target.substring(8, target.length - 1))
                }
            }
        }
        if (inodes.isEmpty()) {
            return JSONObject().put("state", "starting").put("port", port)
                .put("owned", false).put("detail", "noOwnedSocket")
        }
        val listening = listeningInodes(port)
        if (listening.isEmpty()) {
            return JSONObject().put("state", "starting").put("port", port)
                .put("owned", false).put("detail", "listenerNotListening")
        }
        val match = inodes.any { it in listening }
        return JSONObject()
            .put("state", if (match) "ready" else "starting")
            .put("port", port)
            .put("owned", match)
            .put("detail", if (match) "ownedListener" else "listenerOwnedByAnotherProcess")
    }

    /** Bounded process-tree walk rooted at the engine session's root pid. */
    private fun serviceProcessTree(rootPid: Int): Set<Int> {
        if (rootPid <= 0) return emptySet()
        val result = LinkedHashSet<Int>()
        val queue = ArrayDeque<Int>()
        queue.add(rootPid)
        while (queue.isNotEmpty() && result.size < 128) {
            val pid = queue.removeFirst()
            if (!result.add(pid)) continue
            val childrenFile = java.io.File("/proc/$pid/task/$pid/children")
            val text = runCatching { childrenFile.readText() }.getOrNull() ?: continue
            for (token in text.trim().split(' ')) {
                val child = token.toIntOrNull() ?: continue
                if (child > 0 && child !in result) queue.add(child)
            }
        }
        return result
    }

    /** Socket inodes in LISTEN state for the exact loopback port. */
    private fun listeningInodes(port: Int): Set<String> {
        val found = HashSet<String>()
        for (file in listOf("/proc/net/tcp", "/proc/net/tcp6")) {
            val lines = runCatching { java.io.File(file).readLines() }.getOrNull() ?: continue
            for (line in lines.drop(1)) {
                val fields = line.trim().split(Regex("\\s+"))
                if (fields.size < 10) continue
                val local = fields[1]
                val state = fields[3]
                if (state != "0A") continue
                val localPort = local.substringAfter(':', "").toIntOrNull(16) ?: continue
                if (localPort != port) continue
                val inode = fields[9].trim()
                if (inode.isNotEmpty() && inode != "0") found.add(inode)
            }
        }
        return found
    }

    private fun poll(payload: JSONObject): JSONObject {
        fields(payload, setOf("sessionID", "cursor", "maxBytes"))
        val owned = matching(payload)
        require(owned.stdio == null) { "shell.poll addresses a stdio session; use stdio.poll" }
        val cursor = payload.optLong("cursor", 0)
        val max = payload.optInt("maxBytes", 16_384)
        require(cursor >= 0 && max in 1..16_384)
        // ONE immutable release snapshot for the WHOLE frame. finish() assigns
        // workspaceResult BEFORE owned.finished becomes true, so re-reading
        // finished separately from the workspace metadata could mix
        // leaseReleased=false with workspaceStatus="deferred" — the exact
        // combination the trusted Swift poll decoder correctly refuses as
        // malformed. Publish export/workspace metadata ONLY from the same true
        // snapshot (the decoder contract: a deferred status only ever rides a
        // released terminal).
        // Acquire completion BEFORE reading the ring. A pre-completion
        // empty page must never be mistaken for the final drained page.
        val released = owned.finished.get()
        val page = owned.job.output(cursor, max)
        return JSONObject().put("sessionID", owned.lease.id)
            .put("state", if (owned.nativeReleaseFailed) "lease_retained" else owned.job.stateNow.name.lowercase())
            .put("outputBase64", Base64.encodeToString(page.bytes, Base64.NO_WRAP))
            .put("cursor", page.nextCursor).put("gapBytes", page.gapBytes).put("more", page.truncatedMore)
            .put("capturedOutputTruncated", page.capturedOutputTruncated)
            .put("droppedBytes", page.totalDroppedBytes).put("leaseReleased", released)
            .also { value ->
                if (released) owned.transactionReceipt?.let { receipt ->
                    value.put("environmentTransaction", JSONObject().put("id", receipt.id)
                        .put("outcome", if (receipt.outcome == LinuxEnvironmentTransaction.Outcome.COMMITTED) "committed" else "rolledBack")
                        .put("snapshotBytes", receipt.snapshotBytes))
                }
            }
            .put("cancelled", owned.terminal.get() is WorkloadTerminal.Cancelled)
            .put("cleanupDeferred", owned.cleanupDeferred)
            .also { result -> putWorkspaceExportFrame(result, released, owned.workspaceResult, owned.workspaceOwner) }
            .also { result -> (owned.terminal.get() as? WorkloadTerminal.Cancelled)?.let { result.put("stopReason", it.reason) } }
            .also { result -> owned.job.exitResult?.let { result.put("exitCode", it.exitCode).put("termSig", it.termSig).put("waitErrno", it.waitErrno) } }
            // Additive honest stdin facts for one-shot pipe sessions only
            // (counts and descriptor state, never stdin content).
            .also { result -> owned.job.stdinStatus()
                .takeIf { it.delivery == StdinDelivery.OneShotPipe }
                ?.let { s -> result.put("stdin", JSONObject().put("delivery", "pipe")
                    .put("acceptedBytes", s.acceptedBytes).put("eof", s.eofDelivered)
                    .also { e -> s.lastErrno?.let { e.put("lastErrno", it) } }) } }
    }

    private fun input(payload: JSONObject): JSONObject {
        fields(payload, setOf("sessionID", "inputBase64"))
        val owned = matching(payload)
        require(owned.stdio == null) { "shell.input addresses a stdio session; use stdio.write" }
        if (running[owned.lease.id] !== owned) {
            // G03-R3 fast-exit stdin contract: the trusted one-shot backend
            // ALWAYS commands exactly one trailing EMPTY shell.input EOF
            // page after the start reply (including nil stdin); a fast
            // command can settle the session before that page is executed.
            // The lifecycle already closed the write end at the REAL
            // terminal, so the honest answer is the SAME rejected EOF the
            // running engine reports — bound to the actual terminal facts —
            // never a fabricated accepted delivery. A NON-empty input page
            // to a finished session still refuses (no data ever crosses
            // after terminal).
            val encoded = payload.getString("inputBase64")
            require(encoded.isEmpty()) { "Session already finished" }
            val terminal = owned.terminal.get()
            return JSONObject().put("sessionID", owned.lease.id).put("acceptedBytes", 0)
                .put("stdinEof", "rejected").put("reason", "sessionReleased")
                .put("leaseReleased", owned.finished.get())

                .also { page ->
                    (terminal as? WorkloadTerminal.Completed)?.let { page.put("exitCode", it.exit.exitCode) }
                    (terminal as? WorkloadTerminal.Cancelled)?.let {
                        page.put("cancelled", true).put("stopReason", it.reason)
                    }
                }
        }
        check(running[owned.lease.id] === owned)
        val encoded = payload.getString("inputBase64")
        require(encoded.length <= 22_000)
        val bytes = Base64.decode(encoded, Base64.NO_WRAP)
        require(bytes.size <= 16_384)
        if (bytes.isEmpty() && owned.job.stdinDelivery == StdinDelivery.OneShotPipe) {
            // EMPTY PAGE ON A ONE-SHOT PIPE SESSION = REAL EOF COMMAND: close
            // the owned stdin write end. Zero bytes can never be confused
            // with stdin data (unlike an EOT byte, which is ordinary data in
            // raw mode). This is distinct from process exit and output drain:
            // the shared PTY master stays open. On PTY-delivery sessions an
            // empty page remains the unchanged no-op.
            return when (val eof = owned.job.requestStdinEof()) {
                is StdinEof.Closed -> JSONObject().put("acceptedBytes", 0)
                    .put("stdinEof", if (eof.idempotent) "closed-idempotent" else "closed")
                is StdinEof.Failed -> JSONObject().put("acceptedBytes", 0)
                    .put("stdinEof", "failed").put("errno", eof.errno)
                is StdinEof.Rejected -> JSONObject().put("acceptedBytes", 0)
                    .put("stdinEof", "rejected").put("reason", eof.reason)
            }
        }
        // Feed one <=16 KiB wire page through the bounded stdin pump in
        // maxStdinChunkBytes chunks so a valid wire page is never refused
        // wholesale. acceptedBytes is the progress cursor: the caller re-sends
        // only the remainder after Partial/Failed, so bytes are never
        // duplicated and never silently dropped.
        var accepted = 0
        var partial = false
        var errno: Int? = null
        while (accepted < bytes.size) {
            val take = minOf(owned.job.maxStdinChunkBytes, bytes.size - accepted)
            when (val result = owned.job.writeStdin(bytes, accepted, take)) {
                is StdinWrite.Complete -> accepted += result.bytes
                is StdinWrite.Partial -> {
                    accepted += result.bytes
                    partial = true
                    errno = result.errno
                    break
                }
                is StdinWrite.Failed -> {
                    accepted += result.bytesAlreadyWritten
                    errno = result.errno
                    break
                }
            }
        }
        return JSONObject().put("acceptedBytes", accepted).also {
            if (partial) it.put("partial", true)
            if (errno != null) it.put("errno", errno)
        }
    }

    private fun resize(payload: JSONObject): JSONObject {
        fields(payload, setOf("sessionID", "rows", "columns"))
        val owned = matching(payload)
        require(owned.stdio == null) { "a separated stdio process has no terminal size" }
        check(running[owned.lease.id] === owned)
        val rows = payload.getInt("rows"); val columns = payload.getInt("columns")
        require(rows in 1..512 && columns in 1..512)
        return JSONObject().put("resized", owned.job.resize(rows, columns))
    }

    private fun retainedTransactionStartIDs(): Set<String> = retainedTransactionAbandons.keys
        .mapNotNull { id -> if (heldLeases.containsKey(id)) leaseStartIDs[id] else null }.toSet()

    override fun validateCancellation(request: RuntimeWire.Request) {
        if (request.operation == "install.cancel") {
            fields(request.payload, setOf("requestID"))
            require(request.payload.getString("requestID") == installID.get())
        } else if (request.operation == RuntimeWire.PREFLIGHT_CANCEL) {
            // Target-scoped: cancels ONLY the matching own preflight request;
            // an unrelated workload is never touched by this path.
            fields(request.payload, setOf("requestID"))
            require(request.payload.getString("requestID") == activePreflightID.get())
        } else {
            // Exactly TWO target-scoped shell.cancel grammars:
            //  * started session: {sessionID} must name an ACTUAL live lease
            //    (never another session's id, never a completed one);
            //  * pending start: {requestID} must name this service's own
            //    in-flight shell.start wire id.
            // Any other shape or identity mismatch refuses. A stop for one
            // session can never address another.
            val scope = shellCancelScope(
                keys = request.payload.keys().asSequence().toSet(),
                sessionID = request.payload.optString("sessionID").takeIf { it.isNotEmpty() },
                requestID = request.payload.optString("requestID").takeIf { it.isNotEmpty() },
                heldLeaseIDs = heldLeases.keys.toSet(),
                pendingStartIDs = pendingShellStartIDs.toSet() + retainedTransactionStartIDs(),
                stopReason = request.payload.opt("stopReason")?.toString(),
                runningSessionIDs = running.keys,
            )
            require(scope != null) { "Cancellation does not address owned work" }
        }
    }

    /**
     * ORIGINAL global / target-scoped stop receiver. The scope is resolved
     * from the CURRENT lifecycle facts at execution time, never from the
     * admission-time validation alone: a target that settled while queued is
     * a NO-OP, and it must never fall through to every held lease.
     */
    override fun stopOwnedWork(request: RuntimeWire.Request?) {
        val resolution = if (request == null) {
            StopResolution(StopTarget.ALL)
        } else {
            resolveStop(
                operation = request.operation,
                keys = request.payload.keys().asSequence().toSet(),
                requestID = request.payload.optString("requestID").takeIf { it.isNotEmpty() },
                sessionID = request.payload.optString("sessionID").takeIf { it.isNotEmpty() },
                installID = installID.get(),
                preflightID = activePreflightID.get(),
                heldLeaseIDs = heldLeases.keys,
                pendingStartIDs = cancelledStarts.keys + retainedTransactionStartIDs(),
                runningStartIDs = running.values.map { it.startID },
                stopReason = request.payload.opt("stopReason")?.toString(),
                runningSessionIDs = running.keys,
            )
        }
        when (resolution.target) {
            StopTarget.NONE -> Unit
            StopTarget.ALL -> {
                // A preflight has NO process: authority.cancel (the started-
                // lease path) does not apply. Flag the owning thread; it
                // performs the real recoverable abort and the no-children
                // lease release itself. (ORIGINAL global rule.)
                if (activePreflightID.get() != null) {
                    preflightCancelled.set(true)
                    return
                }
                val targets = running.values.toList()
                if (targets.isEmpty()) {
                    // Preparation or failed-spawn ownership still counts as
                    // real work. A stop request only cancels its token; it
                    // never invents an exit. This is the ONLY path that may
                    // touch every held lease, and ONLY for a genuine global
                    // stop (null request).
                    heldLeases.values.forEach { runCatching { authority.cancel(it) } }
                    retainedTransactionAbandons.values.toList().forEach { runCatching { it() } }
                    return
                }
                // One failing target must not suppress the other exact
                // targets of a genuine global stop.
                targets.forEach { runCatching { cancelOwned(it) } }
            }
            StopTarget.INSTALL -> cancelPreparation.set(true)
            StopTarget.PREFLIGHT -> preflightCancelled.set(true)
            StopTarget.PENDING_START -> {
                // Session-less start cancellation: arm its OWN shared token
                // (covers a start before Running) and stop the exact published
                // start if it already exists. A settled/foreign id is a no-op.
                val target = checkNotNull(resolution.id)
                cancelledStarts[target]?.set(true)
                running.values.firstOrNull { it.startID == target && !it.finished.get() }
                    ?.let { runCatching { cancelOwned(it) } }
                retainedTransactionAbandons.entries.firstOrNull { leaseStartIDs[it.key] == target }
                    ?.value?.let { runCatching { it() } }
            }
            StopTarget.SESSION -> {
                val target = checkNotNull(resolution.id)
                running[target]?.let { runCatching { cancelOwned(it, resolution.reason) } }
                    ?: heldLeases[target]?.let { lease ->
                        // Exact held lease (pre-Running/finish window): arm
                        // only ITS start token, then cancel only THIS lease.
                        leaseStartIDs[target]?.let { cancelledStarts[it]?.set(true) }
                        runCatching { authority.cancel(lease) }
                        retainedTransactionAbandons[target]?.let { runCatching { it() } }
                    }
            }
        }
    }

    /** Real stop + the designed completion retry for exactly this workload. */
    private fun cancelOwned(owned: Running, reason: ShellStopReason = ShellStopReason.USER_STOP) {
        // Publish before the cancellation flags: the pump may observe either
        // flag immediately and must submit the SAME cause to the supervisor.
        val acceptedCause = owned.stopCause.capture(reason)
        owned.startCancelled.set(true)
        authority.cancel(owned.lease)
        val cancelled = supervisor.cancelActive(owned.job.lease, acceptedCause.wireValue)
        if (cancelled is CancelOutcome.Terminated) {
            owned.terminal.set(cancelled.terminal)
            finish(owned)
        } else if (cancelled is CancelOutcome.Rejected && owned.job.stateNow == JobState.TERMINATED) {
            // The job already reached its REAL terminal but an earlier
            // release attempt failed; retry only the designed completion.
            runCatching { finish(owned) }
        }
    }

    /**
     * G03-R3 runtime-start repair — bounded OWNED release reconciliation.
     * The drain loop above ends on Blocked/QuiescePending/ReadFailed, and
     * finish() then either returned WITHOUT a terminal (proof pending: root
     * reap or whole-runtime-UID census not Proven yet) or threw at the
     * retryable authority hand-back. Nothing retried those DESIGNED entries
     * (SupervisedPtyJob.settleLease had no production caller at all), so a
     * transient proof miss became a permanent held lease: every later
     * shell.start refused as busy (exit=125 runtime_not_started, candidate
     * 05) and the Core foreground ownership kept the wake lock.
     *
     * This loop runs on the service's own pump thread and retries ONLY the
     * real completion paths: settleLease re-runs the missing terminal proof
     * (root reap re-poll + whole-runtime-UID census), and finish() re-runs
     * the export-cached authority completion, which the frozen native lease
     * contract keeps retryable. Invariants: a Pending settlement keeps
     * everything exactly as claimed; a release is NEVER granted on a budget,
     * never fabricated from an absent child at one sample, and the engine
     * deadline stays enforced here even after a transport read failure
     * (requestCancel performs the real stop + whole-UID proof). The loop
     * exits when the real release lands (finished) or when this session no
     * longer owns the running slot; it never bypasses quiescence, ownership,
     * cancellation or drain ordering.
     */
    private fun reconcileUntilReleased(owned: Running,
                                       terminal: AtomicReference<WorkloadTerminal?>) {
        while (!owned.finished.get() && (running[owned.lease.id] === owned || owned.terminal.get() != null)) {
            val action = nextReconcileAction(
                state = owned.job.stateNow,
                finished = owned.finished.get(),
                terminalPresent = owned.terminal.get() != null || terminal.get() != null,
                deadlinePassed = SystemClock.elapsedRealtime() >= owned.deadline,
                stopRequested = owned.startCancelled.get(),
            )
            when (action) {
                ReconcileAction.DONE -> return
                ReconcileAction.REQUEST_STOP -> runCatching {
                    owned.job.requestCancel(owned.stopCause.capture(ShellStopReason.USER_STOP).wireValue)
                }
                ReconcileAction.ENFORCE_DEADLINE -> runCatching {
                    owned.job.requestCancel(owned.stopCause.capture(ShellStopReason.TIMEOUT).wireValue)
                }
                ReconcileAction.SETTLE -> {
                    val settlement = runCatching { supervisor.settleLease(owned.job.lease) }.getOrNull()
                    if (settlement is LeaseSettlement.Released) {
                        if (owned.terminal.get() == null) owned.terminal.set(terminal.get() ?: settlement.terminal)
                        runCatching { finish(owned) }
                    }
                }
                ReconcileAction.RETRY_FINISH -> {
                    if (owned.terminal.get() == null) owned.terminal.set(terminal.get())
                    runCatching { finish(owned) }
                }
                ReconcileAction.WAIT -> Unit
            }
            if (owned.finished.get()) return
            try { Thread.sleep(1_000) }
            catch (_: InterruptedException) { Thread.currentThread().interrupt(); return }
        }
    }

    private fun ownedPath(path: String): File {
        val value = File(path)
        require(value.isAbsolute && value.canonicalPath == value.path && value.toPath().startsWith(root.toPath()))
        return value
    }

    private fun fields(payload: JSONObject, allowed: Set<String>) {
        require(payload.keys().asSequence().all { it in allowed })
    }

    /** Best-effort pruning only after proof/no-child retirement; never follows guest links. */
    private fun cleanupScratch(directory: File, leaseID: String): Boolean =
        runCatching {
            val expected = File(root, "Scratch/$leaseID")
            check(directory == expected && directory.canonicalFile == expected)
            val path = directory.toPath()
            val marker = path.resolve(".floe-owner")
            check(java.nio.file.Files.isRegularFile(marker, java.nio.file.LinkOption.NOFOLLOW_LINKS))
            check(java.nio.file.Files.size(marker) <= 64 && String(java.nio.file.Files.readAllBytes(marker), Charsets.UTF_8) == leaseID)
            java.nio.file.Files.walkFileTree(path, object : java.nio.file.SimpleFileVisitor<java.nio.file.Path>() {
                override fun preVisitDirectory(dir: java.nio.file.Path, attrs: java.nio.file.attribute.BasicFileAttributes): java.nio.file.FileVisitResult {
                    java.nio.file.Files.setAttribute(dir, "unix:mode", 0x1C0, java.nio.file.LinkOption.NOFOLLOW_LINKS)
                    return java.nio.file.FileVisitResult.CONTINUE
                }
                override fun visitFile(file: java.nio.file.Path, attrs: java.nio.file.attribute.BasicFileAttributes): java.nio.file.FileVisitResult {
                    java.nio.file.Files.delete(file); return java.nio.file.FileVisitResult.CONTINUE
                }
                override fun postVisitDirectory(dir: java.nio.file.Path, exc: java.io.IOException?): java.nio.file.FileVisitResult {
                    if (exc != null) throw exc
                    java.nio.file.Files.delete(dir); return java.nio.file.FileVisitResult.CONTINUE
                }
            })
        }.isSuccess // Failed ownership/IO checks retain only this marker-owned scratch.

    internal enum class ReconcileAction { DONE, REQUEST_STOP, ENFORCE_DEADLINE, SETTLE, RETRY_FINISH, WAIT }

    /** Exact execution-time stop scope. */
    internal enum class StopTarget { NONE, ALL, INSTALL, PREFLIGHT, PENDING_START, SESSION }

    internal data class StopResolution(
        val target: StopTarget,
        val id: String? = null,
        val reason: ShellStopReason = ShellStopReason.USER_STOP,
    )

    /**
     * Exact ownership-map cleanup for the safe-to-abandon start path.
     * A failed/native-unacknowledged abandon is NOT settlement: every map
     * stays retained so the foreground permit association and the original
     * failure/recovery path keep the exact owned lease.
     */
    internal data class StartAbandonCleanup(
        val removeHeldLease: Boolean,
        val removeLeaseStart: Boolean,
        val removeLeaseRole: Boolean,
        val removeWorkspaceOwner: Boolean,
        val removeParticipant: Boolean,
    )

    companion object {
        /** Hard ceiling: 2 interactive + ONE shared Agent/run execution slot. */
        const val MAX_CONCURRENT_WORKLOADS = 5

        /**
         * Closed admission answer for ONE start against the runtime's OWN
         * authoritative project workspace state. A client `workspaceReuse`
         * hint is advisory: it is never trusted as proof that its named lease
         * is still live, and a stale hint (the original owner already
         * settled/retired) must not deadlock the task with
         * `workspaceOwnerUnavailable`. The runtime re-resolves the ONE live
         * owner of the request's exact project, or joins a retained deferred
         * export, or admits this start as the project's new owner. It refuses
         * only when a retained/unknown owner still owns the project slot or
         * when more than one live owner is observed (inconsistent state).
         * No project is inferred from the UI/first selection: projectID
         * always came from the trusted start payload.
         */
        internal data class WorkspaceAdmission(
            val ownerLeaseID: String?,
            val participant: Boolean,
            val refusal: String?,
        )

        internal fun resolveWorkspaceAdmission(
            requestedShared: Boolean,
            expectedOwnerSessionID: String?,
            projectOwnerLeaseID: String?,
            liveProjectOwnerLeaseIDs: Collection<String>,
            deferredLive: Boolean,
        ): WorkspaceAdmission {
            // A `mode=shared` request MUST name an owner lease. A malformed
            // shape is not the stale-owner case; keep the original refusal.
            if (requestedShared && expectedOwnerSessionID.isNullOrEmpty()) {
                return WorkspaceAdmission(null, false, "workspaceOwnerUnavailable")
            }
            val live = liveProjectOwnerLeaseIDs.distinct()
            if (live.size > 1) {
                // Two live owners for one project is never resolved by
                // choosing one: fail closed and let the caller retry after
                // the inconsistent owner settles.
                return WorkspaceAdmission(null, false, "workspaceOwnerUnavailable")
            }
            val liveOwner = live.singleOrNull()
            if (liveOwner != null) {
                // Both an ordinary start and ANY shared hint (including a
                // stale one naming an old generation) join the runtime's
                // actual live project owner. The named hint is only a hint.
                return WorkspaceAdmission(liveOwner, participant = true, refusal = null)
            }
            if (deferredLive) {
                // The owner stopped while participants remained: the guest
                // tree is still the live truth and the last global session
                // owns the export.
                return WorkspaceAdmission(null, participant = true, refusal = null)
            }
            if (projectOwnerLeaseID != null) {
                // A retained/unknown owner still owns the project slot (for
                // example an unacknowledged native release). Starting a new
                // owner here could swap files under an unproven owner, so it
                // stays refused until that owner really settles.
                return WorkspaceAdmission(null, false, "workspaceOwnerUnavailable")
            }
            // No live owner, no deferred tree, and no retained owner: this
            // start becomes the project's new owner and performs the normal
            // import. A stale shared hint naming a settled session is thus
            // harmless; no grant, run or epoch authority is bypassed.
            return WorkspaceAdmission(null, participant = false, refusal = null)
        }

        /**
         * The ONE command-deadline anchor for an admitted workload.
         * `admittedAtElapsedMillis` is the monotonic [SystemClock.elapsedRealtime]
         * reading taken when the supervisor ACCEPTED the spawn; the caller's
         * validated `timeoutSeconds` is added there and nowhere earlier.
         * Cold rootfs materialization, the workspace import and the launch-spec
         * build happen before admission and are bounded by their own phases, so
         * they can never consume the command budget. Pure and clock-injected so
         * the anchor is regression-tested on the JVM (no device, no spawn).
         */
        internal fun executionDeadlineMillis(admittedAtElapsedMillis: Long,
                                             timeoutSeconds: Double): Long =
            admittedAtElapsedMillis + (timeoutSeconds * 1000.0).toLong()

        /**
         * Pure shell.cancel scope decision (no Android, no org.json): a
         * non-null answer means the cancellation addresses EXACTLY this
         * service's own owned work. "session" is the unchanged started
         * grammar; "pendingStart" is the additive session-less grammar
         * bound to the exact in-flight start request id (the same id the
         * kernel validated before routing the urgent stop — target-scoped,
         * never a broad runtime cancel). Anything else refuses.
         */
        internal fun shellCancelScope(
            keys: Set<String>,
            sessionID: String?,
            requestID: String?,
            heldLeaseIDs: Collection<String>,
            pendingStartIDs: Collection<String>,
            stopReason: String? = null,
            runningSessionIDs: Collection<String> = emptyList(),
        ): String? = when {
            keys == setOf("sessionID") && stopReason == null ->
                if (sessionID != null && heldLeaseIDs.contains(sessionID)) "session" else null
            keys == setOf("sessionID", "stopReason") &&
                ShellStopReason.fromWire(stopReason) != null ->
                if (sessionID != null && sessionID in heldLeaseIDs && sessionID in runningSessionIDs) "session" else null
            keys == setOf("requestID") && stopReason == null ->
                if (requestID != null && pendingStartIDs.contains(requestID)) "pendingStart" else null
            else -> null
        }

        /** Legacy single-lease shape retained for the authored older tests. */
        internal fun shellCancelScope(
            keys: Set<String>,
            sessionID: String?,
            requestID: String?,
            heldLeaseID: String?,
            pendingStartID: String?,
        ): String? = shellCancelScope(
            keys = keys,
            sessionID = sessionID,
            requestID = requestID,
            heldLeaseIDs = listOfNotNull(heldLeaseID),
            pendingStartIDs = listOfNotNull(pendingStartID),
        )

        /**
         * Pure safe-to-abandon ownership decision (no Android, no org.json).
         * The ORIGINAL native `abandonUnstarted` reply is the ONLY settlement
         * of this never-started lease. A thrown/failed abandon keeps the
         * held lease, its exact start id and its role (and any owner /
         * participant registration) retained; it must never be reported as
         * settled merely because the start itself failed.
         */
        internal fun startAbandonCleanup(
            abandonAcknowledged: Boolean,
            startedOwner: Boolean,
            registeredParticipant: Boolean,
        ): StartAbandonCleanup =
            if (!abandonAcknowledged) {
                StartAbandonCleanup(
                    removeHeldLease = false,
                    removeLeaseStart = false,
                    removeLeaseRole = false,
                    removeWorkspaceOwner = false,
                    removeParticipant = false,
                )
            } else {
                StartAbandonCleanup(
                    removeHeldLease = true,
                    removeLeaseStart = true,
                    removeLeaseRole = true,
                    removeWorkspaceOwner = startedOwner,
                    removeParticipant = registeredParticipant,
                )
            }

        /**
         * Pure EXECUTION-TIME stop resolution (no Android, no org.json). The
         * admission-time validation is deliberately NOT repeated here: a
         * target may settle while the bounded stop task is queued, and the
         * correct answer then is [StopTarget.NONE] — never a broad cancel of
         * other held leases. Only a null request is [StopTarget.ALL].
         *
         * A started session is addressed by its live lease id; a pending or
         * already-published start is addressed by the exact `shell.start`
         * request id (the same id the kernel/service ownership seam uses).
         * Install/preflight cancellations are exact request-id matches,
         * including a mismatch/absent owner -> NONE.
         */
        internal fun resolveStop(
            operation: String?,
            keys: Set<String>,
            requestID: String?,
            sessionID: String?,
            installID: String?,
            preflightID: String?,
            heldLeaseIDs: Collection<String>,
            pendingStartIDs: Collection<String>,
            runningStartIDs: Collection<String>,
            stopReason: String? = null,
            runningSessionIDs: Collection<String> = emptyList(),
        ): StopResolution {
            if (operation == null) return StopResolution(StopTarget.ALL)
            return when (operation) {
                "install.cancel" ->
                    if (keys == setOf("requestID") && requestID != null && requestID == installID) {
                        StopResolution(StopTarget.INSTALL, requestID)
                    } else StopResolution(StopTarget.NONE)
                RuntimeWire.PREFLIGHT_CANCEL ->
                    if (keys == setOf("requestID") && requestID != null && requestID == preflightID) {
                        StopResolution(StopTarget.PREFLIGHT, requestID)
                    } else StopResolution(StopTarget.NONE)
                "shell.cancel" -> when {
                    keys == setOf("sessionID") && stopReason == null && sessionID != null &&
                        sessionID in heldLeaseIDs ->
                        StopResolution(StopTarget.SESSION, sessionID)
                    keys == setOf("sessionID", "stopReason") &&
                        ShellStopReason.fromWire(stopReason) != null && sessionID != null &&
                        sessionID in heldLeaseIDs && sessionID in runningSessionIDs ->
                        StopResolution(StopTarget.SESSION, sessionID, checkNotNull(ShellStopReason.fromWire(stopReason)))
                    keys == setOf("requestID") && stopReason == null && requestID != null &&
                        (requestID in pendingStartIDs || requestID in runningStartIDs) ->
                        StopResolution(StopTarget.PENDING_START, requestID)
                    else -> StopResolution(StopTarget.NONE)
                }
                else -> StopResolution(StopTarget.NONE)
            }
        }

        /**
         * Pure next-step decision for the bounded owned release
         * reconciliation. Only real, already-designed completion entries are
         * chosen; WAIT/SETTLE never release anything themselves — the
         * release happens only through settleLease's proven terminal plus
         * finish()'s authority hand-back success (finished).
         */
        internal fun nextReconcileAction(
            state: JobState,
            finished: Boolean,
            terminalPresent: Boolean,
            deadlinePassed: Boolean,
            stopRequested: Boolean = false,
        ): ReconcileAction = when {
            finished -> ReconcileAction.DONE
            state == JobState.TERMINATED ->
                if (terminalPresent) ReconcileAction.RETRY_FINISH else ReconcileAction.SETTLE
            state == JobState.LEASE_RETAINED ->
                if (terminalPresent) ReconcileAction.RETRY_FINISH else ReconcileAction.SETTLE
            state == JobState.RUNNING ->
                if (stopRequested) ReconcileAction.REQUEST_STOP
                else if (deadlinePassed) ReconcileAction.ENFORCE_DEADLINE else ReconcileAction.WAIT
            else -> ReconcileAction.WAIT // CANCELLING: the stop owner converges
        }
    }
}
