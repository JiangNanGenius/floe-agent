// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal data class LinuxToolTarget(
    val taskID: String,
    val title: String,
    val workspaceID: String?,
)

internal data class LinuxToolCommandResult(
    val exitCode: Int,
    val output: String,
    val truncated: Boolean = false,
    val cancelled: Boolean = false,
    val timedOut: Boolean = false,
) {
    val succeeded: Boolean get() = exitCode == 0 && !cancelled && !timedOut
}

internal class LinuxToolBackendException(val code: String) : IllegalStateException("linux_tool_$code")

/** One owned, non-desktop guest session bound to an explicit task workspace. */
internal interface LinuxToolCommandChannel {
    val workspaceID: String?
    val environmentID: String?
    suspend fun run(
        command: String,
        timeoutMillis: Long,
        maxOutputBytes: Int = 128 * 1024,
    ): LinuxToolCommandResult
    fun requestCancel()
}

internal interface LinuxToolBackend {
    suspend fun listTargets(): List<LinuxToolTarget>
    suspend fun <T> withSession(
        target: LinuxToolTarget,
        block: suspend (LinuxToolCommandChannel) -> T,
    ): T
}

/** Closed user-facing notice vocabulary (localized in the Compose layer). */
internal enum class LinuxToolNotice {
    CHECK_COMPLETE,
    REVIEW_PLAN,
    VERIFIED,
    INSTALLED_VERIFIED,
    CANCELLED,
    COMPONENTS_CHANGED,
    FAILED,
}

internal data class LinuxToolGroupState(
    val installed: Map<String, LinuxToolPackageInfo>? = null,
    val indexStartedNanos: Long? = null,
    val phase: LinuxToolPhase? = null,
    val canCancel: Boolean = false,
    val plan: LinuxToolPlan? = null,
    val notice: LinuxToolNotice? = null,
    val failed: Boolean = false,
    val failureCode: String? = null,
    val details: String = "",
)

internal enum class LinuxToolPhase {
    CONNECTING,
    CHECKING,
    REFRESHING_INDEX,
    ESTIMATING,
    DOWNLOADING,
    INSTALLING,
    VERIFYING,
    CANCELLING,
    RUNNING_DIAGNOSTICS,
}

internal data class LinuxToolDiagnosticsState(
    val running: Boolean = false,
    val canCancel: Boolean = false,
    val current: LinuxDiagnosticProbe? = null,
    val reports: Map<LinuxDiagnosticProbe, LinuxDiagnosticReport> = emptyMap(),
    val failed: Boolean = false,
    val failureCode: String? = null,
)

internal data class LinuxToolServiceState(
    val source: LinuxAptSource = LinuxAptSource.ENVIRONMENT,
    val loadingTargets: Boolean = false,
    val targetsLoaded: Boolean = false,
    val targets: List<LinuxToolTarget> = emptyList(),
    val targetsError: String? = null,
    val selectedTaskID: String? = null,
    val groups: Map<LinuxToolGroup, LinuxToolGroupState> =
        LinuxToolGroup.entries.associateWith { LinuxToolGroupState() },
    val diagnostics: LinuxToolDiagnosticsState = LinuxToolDiagnosticsState(),
) {
    val busyGroup: LinuxToolGroup? get() = LinuxToolGroup.entries.firstOrNull { groups[it]?.phase != null }
    val busy: Boolean get() = busyGroup != null || diagnostics.running
    val selectedTarget: LinuxToolTarget? get() = targets.firstOrNull { it.taskID == selectedTaskID }
}

/**
 * Application-held tool-group and diagnostics state machine.
 *
 * Operations are launched in the injected application [scope], never in a
 * Compose/view scope, so dismissing the sheet does not abandon an admitted
 * download or leave a guest PTY unobserved. One [Mutex] serializes guest work
 * (matching the engine's bounded workload slots), every publication is fenced
 * by the exact operation ID and selected task, and [LinuxToolCommandChannel]
 * bounds all guest output.
 */
internal class LinuxToolGroupService(
    private val backend: LinuxToolBackend,
    private val scope: CoroutineScope,
    initialSource: LinuxAptSource = LinuxAptSource.ENVIRONMENT,
    private val persistSource: (LinuxAptSource) -> Unit = {},
    private val clock: () -> Long = { System.currentTimeMillis() },
) {
    private val mutable = MutableStateFlow(LinuxToolServiceState(source = initialSource))
    val state: StateFlow<LinuxToolServiceState> = mutable.asStateFlow()
    private val serial = Mutex()

    private class ActiveOperation(
        val id: String,
        val taskID: String?,
        val onRetry: (() -> Unit)?,
        val cancelRequested: AtomicBoolean = AtomicBoolean(false),
        @Volatile var channel: LinuxToolCommandChannel? = null,
    )

    @Volatile private var active: ActiveOperation? = null
    @Volatile private var lastRetry: (() -> Unit)? = null

    fun selectSource(source: LinuxAptSource) {
        while (true) {
            val current = mutable.value
            if (current.busy || source == current.source) return
            val next = current.copy(source = source, groups = current.groups.mapValues { (_, old) ->
                LinuxToolGroupState(installed = old.installed)
            })
            if (mutable.compareAndSet(current, next)) {
                lastRetry = null
                persistSource(source)
                return
            }
        }
    }

    fun refreshTargets() {
        scope.launch(Dispatchers.IO) {
            mutable.update { it.copy(loadingTargets = true, targetsError = null) }
            try {
                val targets = backend.listTargets()
                mutable.update { current ->
                    val stillPresent = targets.any { it.taskID == current.selectedTaskID }
                    current.copy(
                        loadingTargets = false,
                        targetsLoaded = true,
                        targets = targets,
                        targetsError = null,
                        selectedTaskID = if (stillPresent) current.selectedTaskID else null,
                        diagnostics = if (stillPresent) current.diagnostics else LinuxToolDiagnosticsState(),
                        groups = if (stillPresent) current.groups else emptyGroupStates(),
                    )
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                mutable.update {
                    it.copy(
                        loadingTargets = false,
                        targetsLoaded = true,
                        targetsError = errorCode(failure),
                    )
                }
            }
        }
    }

    /** Explicit user choice only; never defaults to the first task/project. */
    fun selectTarget(taskID: String) {
        val current = mutable.value
        if (current.busy) return
        if (current.targets.none { it.taskID == taskID }) return
        if (current.selectedTaskID == taskID) return
        lastRetry = null
        mutable.update { if (it.busy) it else it.copy(selectedTaskID = taskID, groups = emptyGroupStates(), diagnostics = LinuxToolDiagnosticsState()) }
    }

    fun check() {
        val target = requireTarget() ?: return
        startOperation(target, LinuxToolGroup.entries.first(), onRetry = { check() }) { op, channel ->
            updateGroup(op, LinuxToolGroup.BASICS) { it.copy(phase = LinuxToolPhase.CHECKING, notice = null, failed = false) }
            val versions = inspect(channel)
            publishInventory(op, versions)
            finishGroup(op, notice = LinuxToolNotice.CHECK_COMPLETE)
        }
    }

    /**
     * Read-only check first; when packages are missing, refreshes apt metadata
     * (explicit network step) and produces a bounded download/disk/dependency
     * plan for user confirmation. Nothing is installed here.
     */
    fun prepare(group: LinuxToolGroup) {
        val target = requireTarget() ?: return
        startOperation(target, group, onRetry = { prepare(group) }) { op, channel ->
            mutable.update { state ->
                state.copy(groups = state.groups.mapValues { (key, value) ->
                    if (key == group) value.copy(phase = LinuxToolPhase.CHECKING, plan = null, notice = null, failed = false, details = "")
                    else value
                })
            }
            val versions = inspect(channel)
            publishInventory(op, versions)
            val missing = missingIn(group, versions)
            if (missing.isEmpty()) {
                updateGroup(op, group) { it.copy(phase = LinuxToolPhase.VERIFYING) }
                verify(channel, group)
                finishGroup(op, group, notice = LinuxToolNotice.VERIFIED)
                return@startOperation
            }
            updateGroup(op, group) { it.copy(phase = LinuxToolPhase.REFRESHING_INDEX, indexStartedNanos = System.nanoTime()) }
            val aptNames = group.aptPackagesFor(missing)
            val source = mutable.value.source
            val update = channel.run(LinuxToolGroupCatalog.updateIndexCommand(source), INDEX_TIMEOUT_MS)
            appendDetails(op, group, update.output)
            ensureRepository(update, "index")
            updateGroup(op, group) { it.copy(phase = LinuxToolPhase.ESTIMATING) }
            val preview = channel.run(LinuxToolGroupCatalog.aptCommand(LinuxToolGroupCatalog.AptPhase.PREVIEW, aptNames, source), PREVIEW_TIMEOUT_MS)
            appendDetails(op, group, preview.output)
            ensureRepository(preview, "preview")
            val estimate = LinuxToolGroupCatalog.parseAptEstimate(preview.output)
            val plan = LinuxToolPlan(
                id = UUID.randomUUID().toString(),
                group = group,
                targetTaskID = target.taskID,
                source = source,
                environmentID = channel.environmentID ?: throw LinuxToolBackendException("superseded"),
                workspaceID = channel.workspaceID,
                missing = missing,
                downloadBytes = estimate.downloadBytes,
                diskBytes = estimate.diskBytes,
                dependencies = estimate.dependencies,
                createdAtMillis = clock(),
            )
            finishGroup(op, group, plan = plan, notice = LinuxToolNotice.REVIEW_PLAN)
        }
    }

    /**
     * Confirms ONLY the exact plan currently shown for the SAME task, after a
     * fresh inventory check proves the missing set has not drifted. Downloads
     * are cancellable; the `--no-download` dpkg unpack/configure phase is not
     * user-cancellable so an interruption cannot strand half-configured packages.
     */
    fun confirmInstall(plan: LinuxToolPlan) {
        val current = mutable.value
        if (current.selectedTaskID != plan.targetTaskID) return
        if (current.busy || current.source != plan.source || current.groups[plan.group]?.plan != plan) return
        val target = current.selectedTarget ?: return
        startOperation(target, plan.group, onRetry = { confirmInstall(plan) }, expectedPlan = plan) { op, channel ->
            if (mutable.value.source != plan.source || channel.environmentID != plan.environmentID || channel.workspaceID != plan.workspaceID) {
                finishGroup(op, plan.group, notice = LinuxToolNotice.COMPONENTS_CHANGED)
                return@startOperation
            }
            updateGroup(op, plan.group) { it.copy(phase = LinuxToolPhase.CHECKING, notice = null, failed = false) }
            val before = inspect(channel)
            publishInventory(op, before)
            val missing = missingIn(plan.group, before)
            if (missing != plan.missing) {
                finishGroup(op, plan.group, notice = LinuxToolNotice.COMPONENTS_CHANGED)
                return@startOperation
            }
            var details = mutable.value.groups[plan.group]?.details.orEmpty()
            if (missing.isNotEmpty()) {
                val aptNames = plan.group.aptPackagesFor(missing)
                updateGroup(op, plan.group) { it.copy(phase = LinuxToolPhase.DOWNLOADING, canCancel = true) }
                val download = channel.run(LinuxToolGroupCatalog.aptCommand(LinuxToolGroupCatalog.AptPhase.DOWNLOAD, aptNames, plan.source), INSTALL_TIMEOUT_MS)
                details = appendBounded(details, download.output)
                if (!download.succeeded) updateGroup(op, plan.group) { it.copy(details = details) }
                ensureRepository(download, "download")
                if (op.cancelRequested.get()) throw LinuxToolCancelledException()

                // Uncancellable dpkg phase: keep Linux running until the real receipt.
                synchronized(op) {
                    if (op.cancelRequested.get()) throw LinuxToolCancelledException()
                    updateGroup(op, plan.group) { it.copy(phase = LinuxToolPhase.INSTALLING, canCancel = false) }
                }
                val install = channel.run(LinuxToolGroupCatalog.aptCommand(LinuxToolGroupCatalog.AptPhase.INSTALL, aptNames, plan.source), INSTALL_TIMEOUT_MS)
                details = appendBounded(details, install.output)
                if (!install.succeeded) updateGroup(op, plan.group) { it.copy(details = details) }
                ensureSucceeded(install)
            }
            updateGroup(op, plan.group) { it.copy(phase = LinuxToolPhase.VERIFYING, canCancel = true, details = LinuxToolGroupCatalog.safeDetails(details)) }
            val actual = if (missing.isEmpty()) before else inspect(channel)
            publishInventory(op, actual)
            if (plan.group.inventoryNames.any { it !in actual }) {
                throw LinuxToolBackendException("incomplete_install")
            }
            verify(channel, plan.group)
            finishGroup(
                op, plan.group,
                notice = if (missing.isEmpty()) LinuxToolNotice.VERIFIED else LinuxToolNotice.INSTALLED_VERIFIED,
            )
        }
    }

    fun runDiagnostics() {
        val target = requireTarget() ?: return
        scope.launch(Dispatchers.IO) {
            serial.withLock {
                if (mutable.value.busy || mutable.value.selectedTaskID != target.taskID) return@withLock
                val op = ActiveOperation(UUID.randomUUID().toString(), target.taskID, onRetry = { runDiagnostics() })
                active = op
                mutable.update {
                    it.copy(diagnostics = LinuxToolDiagnosticsState(running = true, canCancel = true, reports = emptyMap()))
                }
                try {
                    backend.withSession(target) { channel ->
                        op.channel = channel
                        if (op.cancelRequested.get()) throw LinuxToolCancelledException()
                        for (probe in LinuxDiagnosticProbe.entries) {
                            if (op.cancelRequested.get()) throw LinuxToolCancelledException()
                            mutable.update {
                                it.copy(diagnostics = it.diagnostics.copy(current = probe, canCancel = true))
                            }
                            val result = channel.run(LinuxToolDiagnostics.script(probe), DIAGNOSTIC_TIMEOUT_MS, 65_536)
                            if (result.cancelled || op.cancelRequested.get()) throw LinuxToolCancelledException()
                            if (result.timedOut) throw LinuxToolBackendException("timeout")
                            val report = LinuxToolDiagnostics.parse(probe, result.exitCode, result.output)
                            mutable.update {
                                it.copy(diagnostics = it.diagnostics.copy(
                                    reports = it.diagnostics.reports + (probe to report),
                                ))
                            }
                        }
                        if (isCurrent(op)) {
                            mutable.update {
                                it.copy(diagnostics = it.diagnostics.copy(
                                    running = false, canCancel = false, current = null, failed = false,
                                ))
                            }
                        }
                    }
                } catch (_: LinuxToolCancelledException) {
                    if (isCurrent(op)) {
                        mutable.update {
                            it.copy(diagnostics = it.diagnostics.copy(
                                running = false, canCancel = false, current = null, failed = false,
                            ))
                        }
                    }
                } catch (cancelled: CancellationException) {
                    if (isCurrent(op)) {
                        mutable.update {
                            it.copy(diagnostics = it.diagnostics.copy(
                                running = false, canCancel = false, current = null, failed = true,
                                failureCode = "cancelled",
                            ))
                        }
                    }
                    throw cancelled
                } catch (failure: Exception) {
                    if (isCurrent(op)) {
                        mutable.update {
                            it.copy(diagnostics = it.diagnostics.copy(
                                running = false, canCancel = false, current = null,
                                failed = true, failureCode = errorCode(failure),
                            ))
                        }
                    }
                } finally {
                    if (active === op) active = null
                }
            }
        }
    }

    fun cancel() {
        val op = active ?: return
        synchronized(op) {
            if (active !== op) return
            val current = mutable.value
            val group = current.busyGroup
            val cancellable = if (group != null) {
                current.groups[group]?.canCancel == true
            } else current.diagnostics.canCancel
            if (!cancellable || !op.cancelRequested.compareAndSet(false, true)) return
            if (group != null) {
                updateGroup(op, group) { it.copy(phase = LinuxToolPhase.CANCELLING, canCancel = false) }
            } else {
                mutable.update { it.copy(diagnostics = it.diagnostics.copy(canCancel = false)) }
            }
        }
        op.channel?.requestCancel()
    }

    fun retry() {
        if (mutable.value.busy) return
        lastRetry?.invoke()
    }

    private fun requireTarget(): LinuxToolTarget? {
        val current = mutable.value
        if (current.busy) return null
        return current.selectedTarget
    }

    private fun startOperation(
        target: LinuxToolTarget,
        initialGroup: LinuxToolGroup,
        onRetry: () -> Unit,
        expectedPlan: LinuxToolPlan? = null,
        body: suspend (ActiveOperation, LinuxToolCommandChannel) -> Unit,
    ) {
        scope.launch(Dispatchers.IO) {
            serial.withLock {
                if (mutable.value.busy || mutable.value.selectedTaskID != target.taskID) return@withLock
                if (expectedPlan != null && mutable.value.groups[initialGroup]?.plan != expectedPlan) return@withLock
                val op = ActiveOperation(UUID.randomUUID().toString(), target.taskID, onRetry)
                active = op
                lastRetry = onRetry
                mutable.update { state ->
                    state.copy(groups = state.groups.mapValues { (key, value) ->
                        if (key == initialGroup || value.phase != null) {
                            value.copy(phase = LinuxToolPhase.CONNECTING, canCancel = true, failed = false, failureCode = null)
                        } else value
                    })
                }
                try {
                    backend.withSession(target) { channel ->
                        op.channel = channel
                        if (op.cancelRequested.get()) throw LinuxToolCancelledException()
                        body(op, channel)
                    }
                } catch (_: LinuxToolCancelledException) {
                    clearBusy(op, notice = LinuxToolNotice.CANCELLED)
                } catch (cancelled: CancellationException) {
                    clearBusy(op, notice = LinuxToolNotice.CANCELLED)
                    throw cancelled
                } catch (failure: Exception) {
                    failBusy(op, failure)
                } finally {
                    if (active === op) active = null
                }
            }
        }
    }

    private suspend fun inspect(channel: LinuxToolCommandChannel): Map<String, LinuxToolPackageInfo> {
        val aptNames = LinuxToolGroup.entries.filter { it != LinuxToolGroup.SCIENCE }.flatMap { it.aptPackages }
        val systemResult = channel.run(LinuxToolGroupCatalog.inventoryCommand(aptNames), COMMAND_TIMEOUT_MS)
        ensureSucceeded(systemResult)
        val system = LinuxToolGroupCatalog.parseInventory(
            systemResult.output,
            aptNames.toSet(),
            installedSizeInKiB = true,
        ) ?: throw LinuxToolBackendException("inventory_incomplete")
        val pythonNames = LinuxToolGroup.SCIENCE.pythonDistributions
        val pythonResult = channel.run(LinuxToolGroupCatalog.pythonInventoryCommand(pythonNames), COMMAND_TIMEOUT_MS)
        ensureSucceeded(pythonResult)
        val python = LinuxToolGroupCatalog.parseInventory(
            pythonResult.output,
            pythonNames.toSet(),
            installedSizeInKiB = false,
        ) ?: throw LinuxToolBackendException("inventory_incomplete")
        return system + python
    }

    private fun missingIn(group: LinuxToolGroup, versions: Map<String, LinuxToolPackageInfo>): List<String> =
        group.inventoryNames.filter { it !in versions }

    private suspend fun verify(channel: LinuxToolCommandChannel, group: LinuxToolGroup) {
        val result = channel.run(LinuxToolGroupCatalog.verifyCommand(group), VERIFY_TIMEOUT_MS)
        ensureSucceeded(result)
    }

    private fun ensureRepository(result: LinuxToolCommandResult, stage: String) {
        if (!result.cancelled && !result.succeeded) {
            val code = when {
                result.timedOut -> "repo_timeout"
                result.exitCode == 78 -> "repo_unsupported"
                result.output.contains("NO_PUBKEY") || result.output.contains("not signed") ||
                    result.output.contains("signature", ignoreCase = true) -> "repo_signature"
                result.output.contains("Certificate verification failed") -> "repo_tls"
                result.output.contains("No space left") -> "repo_space"
                stage == "download" -> "exit_${result.exitCode}"
                else -> "repo_$stage"
            }
            throw LinuxToolBackendException(code)
        }
        ensureSucceeded(result)
    }

    private fun ensureSucceeded(result: LinuxToolCommandResult) {
        if (result.cancelled) throw LinuxToolCancelledException()
        if (!result.succeeded) {
            val code = when {
                result.timedOut -> "timeout"
                result.exitCode == 69 || result.exitCode == 127 -> "missing_tool"
                else -> "exit_${result.exitCode}"
            }
            throw LinuxToolBackendException(code)
        }
    }

    private fun isCurrent(op: ActiveOperation): Boolean =
        active === op && (op.taskID == null || mutable.value.selectedTaskID == op.taskID)

    private fun publishInventory(op: ActiveOperation, versions: Map<String, LinuxToolPackageInfo>) {
        if (!isCurrent(op)) return
        mutable.update { state ->
            state.copy(groups = state.groups.mapValues { (_, value) -> value.copy(installed = versions) })
        }
    }

    private fun updateGroup(
        op: ActiveOperation,
        group: LinuxToolGroup,
        transform: (LinuxToolGroupState) -> LinuxToolGroupState,
    ) {
        if (!isCurrent(op)) return
        mutable.update { state ->
            state.copy(groups = state.groups + (group to transform(state.groups[group] ?: LinuxToolGroupState())))
        }
    }

    private fun appendDetails(op: ActiveOperation, group: LinuxToolGroup, output: String) {
        if (!isCurrent(op)) return
        updateGroup(op, group) {
            it.copy(details = appendBounded(it.details, output))
        }
    }

    private fun appendBounded(previous: String, output: String): String =
        LinuxToolGroupCatalog.safeDetails(previous + "\n" + output)

    private fun finishGroup(
        op: ActiveOperation,
        group: LinuxToolGroup = LinuxToolGroup.BASICS,
        plan: LinuxToolPlan? = null,
        notice: LinuxToolNotice,
    ) {
        if (!isCurrent(op)) return
        mutable.update { state ->
            state.copy(groups = state.groups.mapValues { (key, value) ->
                if (key == group) value.copy(
                    phase = null, canCancel = false, plan = plan, notice = notice,
                    failed = false, failureCode = null,
                ) else value.copy(phase = null, canCancel = false)
            })
        }
    }

    private fun clearBusy(op: ActiveOperation, notice: LinuxToolNotice) {
        if (!isCurrent(op)) return
        mutable.update { state ->
            state.copy(groups = state.groups.mapValues { (_, value) ->
                if (value.phase == null) value else value.copy(phase = null, canCancel = false, notice = notice)
            })
        }
    }

    private fun failBusy(op: ActiveOperation, failure: Exception) {
        if (!isCurrent(op)) return
        val code = errorCode(failure)
        val notice = if (code == "cancelled") LinuxToolNotice.CANCELLED else LinuxToolNotice.FAILED
        mutable.update { state ->
            state.copy(groups = state.groups.mapValues { (_, value) ->
                if (value.phase != null) value.copy(
                    phase = null, canCancel = false, notice = notice,
                    failed = notice == LinuxToolNotice.FAILED, failureCode = code,
                ) else value
            })
        }
    }

    private fun errorCode(failure: Exception): String = when (failure) {
        is LinuxToolCancelledException -> "cancelled"
        is LinuxToolBackendException -> failure.code.take(48)
        else -> failure.javaClass.simpleName.take(48).ifEmpty { "error" }
    }

    private class LinuxToolCancelledException : Exception("cancelled")

    private companion object {
        const val COMMAND_TIMEOUT_MS = 120_000L
        const val INDEX_TIMEOUT_MS = 600_000L
        const val PREVIEW_TIMEOUT_MS = 180_000L
        const val INSTALL_TIMEOUT_MS = 900_000L
        const val VERIFY_TIMEOUT_MS = 120_000L
        const val DIAGNOSTIC_TIMEOUT_MS = 120_000L

        fun emptyGroupStates(): Map<LinuxToolGroup, LinuxToolGroupState> =
            LinuxToolGroup.entries.associateWith { LinuxToolGroupState() }
    }
}
