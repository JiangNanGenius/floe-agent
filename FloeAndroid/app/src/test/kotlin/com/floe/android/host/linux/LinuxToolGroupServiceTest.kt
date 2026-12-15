// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Focused JVM state-machine regressions for [LinuxToolGroupService] over a
 * deterministic in-memory guest channel (no Android/JNI/Gradle required).
 */
class LinuxToolGroupServiceTest {
    private val taskA = LinuxToolTarget("11111111-1111-4111-8111-111111111111", "Task A", null)
    private val taskB = LinuxToolTarget("22222222-2222-4222-8222-222222222222", "Task B", null)

    private class FakeBackend(
        val targets: List<LinuxToolTarget>,
    ) : LinuxToolBackend {
        val installed = mutableMapOf<String, LinuxToolPackageInfo>()
        val commands = mutableListOf<String>()
        var workspace: String? = null
        var sessionsOpened = 0
        var sessionsClosed = 0
        var failNextDownload = false
        var indexError: LinuxToolCommandResult? = null
        var changeDuringInstall = false
        var downloadGate: CompletableDeferred<Unit>? = null
        var canCancelDuringInstall: Boolean? = null
        var verifySucceeds = true
        val verifyChecked = AtomicBoolean(false)
        var onCommand: ((String) -> Unit)? = null

        override suspend fun listTargets(): List<LinuxToolTarget> = targets

        override suspend fun <T> withSession(
            target: LinuxToolTarget,
            block: suspend (LinuxToolCommandChannel) -> T,
        ): T {
            sessionsOpened += 1
            try {
                return block(Channel(this))
            } finally {
                sessionsClosed += 1
            }
        }

        private class Channel(
            val backend: FakeBackend,
            val cancelled: AtomicBoolean = AtomicBoolean(false),
        ) : LinuxToolCommandChannel {
            override val workspaceID: String? get() = backend.workspace
            override val environmentID: String = "env-project-1"

            override suspend fun run(
                command: String,
                timeoutMillis: Long,
                maxOutputBytes: Int,
            ): LinuxToolCommandResult {
                if (cancelled.get()) return LinuxToolCommandResult(130, "", cancelled = true)
                backend.commands += command
                backend.onCommand?.invoke(command)
                return when {
                    command.contains("dpkg-query") -> {
                        val rows = backend.installed.values
                            .filter { it.name in LinuxToolGroup.entries.filter { g -> g != LinuxToolGroup.SCIENCE }.flatMap { it.aptPackages } }
                            .joinToString("") { "${it.name}\t${it.version}\tii \t${(it.sizeBytes ?: 0L) / 1024L}\n" }
                        LinuxToolCommandResult(0, rows + "inventory-end\n")
                    }
                    command.contains("importlib.metadata") -> {
                        val rows = backend.installed.values
                            .filter { it.name in LinuxToolGroup.SCIENCE.pythonDistributions }
                            .joinToString("") { "${it.name}\t${it.version}\tinstall ok installed\t${it.sizeBytes ?: ""}\n" }
                        LinuxToolCommandResult(0, rows + "inventory-end\n")
                    }
                    command.contains("apt-get") && command.contains(" update") ->
                        backend.indexError ?: LinuxToolCommandResult(0, "Reading package lists...\n")
                    command.contains("--print-uris") -> LinuxToolCommandResult(
                        0,
                        "The following additional packages will be installed:\n  libcurl4t64\n" +
                            "Need to get 10.0 MB of archives.\n" +
                            "After this operation, 25.0 MB of additional disk space will be used.\n",
                    )
                    command.contains("--download-only") -> {
                        backend.downloadGate?.let { gate ->
                            kotlinx.coroutines.withTimeoutOrNull(5_000) { gate.await() }
                        }
                        if (cancelled.get()) return LinuxToolCommandResult(130, "cancelled", cancelled = true)
                        if (backend.failNextDownload) {
                            backend.failNextDownload = false
                            return LinuxToolCommandResult(100, "E: Failed to fetch https://private.invalid/git.deb")
                        }
                        LinuxToolCommandResult(0, "Download complete\n")
                    }
                    command.contains("--no-download") -> {
                        backend.canCancelDuringInstall = backend.onCanCancel?.invoke()
                        if (backend.changeDuringInstall) {
                            backend.installed.remove("curl")
                        } else {
                            val requested = LinuxToolGroup.entries.flatMap { it.aptPackages }
                                .filter { command.contains("'$it'") }
                            for (pkg in requested) {
                                val dist = LinuxToolGroup.SCIENCE.aptPackages.indexOf(pkg)
                                val key = if (dist >= 0) LinuxToolGroup.SCIENCE.pythonDistributions[dist] else pkg
                                backend.installed[key] = LinuxToolPackageInfo(key, "1.0-test", 1024L * 1024L)
                            }
                        }
                        LinuxToolCommandResult(0, "Setting up packages...\n")
                    }
                    command.contains("FLOE_DIAG:") -> {
                        val probe = LinuxDiagnosticProbe.entries.first { command.contains("FLOE_DIAG_END:${it.wire}") }
                        val body = when (probe) {
                            LinuxDiagnosticProbe.CPU -> "cores=8\ndurationMs=12"
                            LinuxDiagnosticProbe.MEMORY -> "totalKiB=4194304\nmeasured=1\ndurationMs=10\nbandwidthMiBps=800"
                            LinuxDiagnosticProbe.STORAGE -> "fs_workspace_avail=5000000000\nmeasured=1\nwriteMiBps=100\nreadMiBps=200"
                            LinuxDiagnosticProbe.GRAPHICS -> "vulkanDevice=llvmpipe\nvulkanSoftware=1"
                            LinuxDiagnosticProbe.VIDEO -> "nodes=\nencoder=libx264\ndecodedBytes=18432\nsoftwareRoundTrip=1"
                            LinuxDiagnosticProbe.COMPUTE -> "gpuNode=absent\nmeasured=1\nengine=python-fp\nsize=48\ndurationMs=5"
                        }
                        LinuxToolCommandResult(0, body.lineSequence().joinToString("") { "FLOE_DIAG:${probe.wire}:$it\n" } + "FLOE_DIAG_END:${probe.wire}\n")
                    }
                    command.contains("command -v") || command.contains("importlib.import_module") -> {
                        backend.verifyChecked.set(true)
                        LinuxToolCommandResult(if (backend.verifySucceeds) 0 else 1, "")
                    }
                    else -> LinuxToolCommandResult(0, "")
                }
            }

            override fun requestCancel() {
                cancelled.set(true)
                backend.downloadGate?.complete(Unit)
            }
        }

        var onCanCancel: (() -> Boolean?)? = null
    }

    private suspend fun awaitState(
        service: LinuxToolGroupService,
        predicate: (LinuxToolServiceState) -> Boolean,
    ): LinuxToolServiceState = withTimeout(5_000) { service.state.first(predicate) }

    private fun selectA(service: LinuxToolGroupService) {
        service.selectTarget(taskA.taskID)
        assertEquals(taskA.taskID, service.state.value.selectedTaskID)
    }

    @Test fun noImplicitTargetIsSelectedAndActionsRequireExplicitChoice() = runBlocking {
        val backend = FakeBackend(listOf(taskA, taskB))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val service = LinuxToolGroupService(backend, scope)
            service.refreshTargets()
            awaitState(service) { it.targetsLoaded }
            assertNull(service.state.value.selectedTaskID)
            service.check()
            service.runDiagnostics()
            assertTrue(backend.commands.isEmpty())
            assertEquals(0, backend.sessionsOpened)

            selectA(service)
            service.check()
            awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.notice == LinuxToolNotice.CHECK_COMPLETE }
            assertEquals(taskA.taskID, service.state.value.selectedTaskID)
            assertEquals(1, backend.sessionsOpened)
            assertEquals(1, backend.sessionsClosed)
            assertFalse(backend.commands.any { it.contains("apt-get") })
        } finally {
            scope.cancel()
        }
    }

    @Test fun switchingTargetsClearsInventoryAndPlans() = runBlocking {
        val backend = FakeBackend(listOf(taskA, taskB))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val service = LinuxToolGroupService(backend, scope)
            service.refreshTargets()
            awaitState(service) { it.targetsLoaded }
            selectA(service)
            service.check()
            awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.installed != null }
            service.selectTarget(taskB.taskID)
            assertEquals(taskB.taskID, service.state.value.selectedTaskID)
            assertNull(service.state.value.groups[LinuxToolGroup.BASICS]?.installed)
        } finally {
            scope.cancel()
        }
    }

    @Test fun prepareEstimatesWithoutInstallingAndConfirmDownloadsInstallsAndVerifies() = runBlocking {
        val backend = FakeBackend(listOf(taskA))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val service = LinuxToolGroupService(backend, scope)
            service.refreshTargets()
            awaitState(service) { it.targetsLoaded }
            selectA(service)

            service.prepare(LinuxToolGroup.BASICS)
            val planned = awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.plan != null }
            val plan = planned.groups[LinuxToolGroup.BASICS]!!.plan!!
            assertEquals(LinuxToolGroup.BASICS.aptPackages, plan.missing)
            assertEquals(10_000_000L, plan.downloadBytes)
            assertEquals(25_000_000L, plan.diskBytes)
            assertEquals(listOf("libcurl4t64"), plan.dependencies)
            assertFalse("prepare never installs", backend.commands.any { it.contains("--no-download") })

            backend.onCanCancel = { service.state.value.groups[LinuxToolGroup.BASICS]?.canCancel }
            service.confirmInstall(plan)
            val done = awaitState(service) {
                it.groups[LinuxToolGroup.BASICS]?.notice == LinuxToolNotice.INSTALLED_VERIFIED
            }
            assertEquals(false, backend.canCancelDuringInstall)
            assertTrue(backend.verifyChecked.get())
            assertEquals(1_048_576L, done.groups[LinuxToolGroup.BASICS]?.installed?.get("git")?.sizeBytes)
            assertNull(done.groups[LinuxToolGroup.BASICS]?.plan)
            assertTrue(backend.commands.any { it.contains("--download-only") && !it.contains("--print-uris") })
            assertTrue(backend.commands.any { it.contains("--no-download") })
            assertEquals(2, backend.sessionsClosed)
        } finally {
            scope.cancel()
        }
    }

    @Test fun switchAfterIndexTimeoutPreservesTaskAndInvalidatesOldPlans() = runBlocking {
        val backend = FakeBackend(listOf(taskA))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val saved = mutableListOf<String>()
        try {
            val service = LinuxToolGroupService(backend, scope, persistSource = { saved.add(it.key) })
            service.refreshTargets()
            awaitState(service) { it.targetsLoaded }
            selectA(service)
            val group = LinuxToolGroup.BASICS
            backend.indexError = LinuxToolCommandResult(124, "Failed to fetch https://private.invalid/index", timedOut = true)
            service.prepare(group)
            val failed = awaitState(service) { it.groups[group]?.failed == true }.groups.getValue(group)
            assertEquals("repo_timeout", failed.failureCode)
            assertFalse(failed.details.contains("private.invalid"))
            assertFalse(backend.commands.any { "--print-uris" in it })
            backend.indexError = null
            service.selectSource(LinuxAptSource.TUNA)
            service.prepare(group)
            val old = awaitState(service) { it.groups[group]?.plan != null }.groups.getValue(group).plan!!
            assertEquals(LinuxAptSource.TUNA, old.source)
            service.selectSource(LinuxAptSource.USTC)
            assertNull(service.state.value.groups.getValue(group).plan)
            val count = backend.sessionsOpened
            service.confirmInstall(old)
            assertEquals(count, backend.sessionsOpened)
            backend.commands.clear()
            service.prepare(group)
            val plan = awaitState(service) { it.groups[group]?.plan != null }.groups.getValue(group).plan!!
            backend.onCommand = { service.selectSource(LinuxAptSource.ALIYUN) }
            service.confirmInstall(plan)
            awaitState(service) { it.groups[group]?.notice == LinuxToolNotice.INSTALLED_VERIFIED }
            assertEquals(listOf("tuna", "ustc"), saved)
            assertEquals(LinuxAptSource.USTC, LinuxAptSource.stored(saved.last()))
            assertEquals(LinuxAptSource.ENVIRONMENT, LinuxAptSource.stored("bad"))
            val apt = backend.commands.filter { "apt-get" in it }
            assertEquals(4, apt.size)
            assertTrue(apt.all { "https://mirrors.ustc.edu.cn/" in it && "signed-by=" in it })
        } finally {
            scope.cancel()
        }
    }

    @Test fun managedMirrorsNeverRewriteUserFilesOrOverrideTrust() {
        for (source in LinuxAptSource.entries) {
            val cmd = LinuxToolGroupCatalog.updateIndexCommand(source)
            assertFalse("trusted=yes" in cmd || "allow-unauthenticated" in cmd)
            assertFalse("/etc/apt/" in cmd)
            if (source == LinuxAptSource.ENVIRONMENT) {
                assertFalse("sourcelist" in cmd)
            } else {
                assertTrue("bookworm-security" in cmd && "bookworm-updates" in cmd)
                assertTrue("Dir::Etc::sourceparts=-" in cmd)
                assertTrue("debian-archive-keyring.gpg" in cmd)
                assertTrue("https://" in cmd && "http://" !in cmd)
            }
        }
    }

    @Test fun alreadyInstalledGroupVerifiesRealCommandsWithoutNetworkUpdate() = runBlocking {
        val backend = FakeBackend(listOf(taskA))
        for (pkg in LinuxToolGroup.MULTIMEDIA.aptPackages) {
            backend.installed[pkg] = LinuxToolPackageInfo(pkg, "5.1", 2048L)
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val service = LinuxToolGroupService(backend, scope)
            service.refreshTargets()
            awaitState(service) { it.targetsLoaded }
            selectA(service)
            service.prepare(LinuxToolGroup.MULTIMEDIA)
            awaitState(service) { it.groups[LinuxToolGroup.MULTIMEDIA]?.notice == LinuxToolNotice.VERIFIED }
            assertTrue(backend.verifyChecked.get())
            assertFalse(backend.commands.any { it.contains("apt-get") })
        } finally {
            scope.cancel()
        }
    }

    @Test fun reboundWorkspaceRejectsInstallBeforeRunningAnyCommand() = runBlocking {
        val backend = FakeBackend(listOf(taskA))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val service = LinuxToolGroupService(backend, scope)
            service.refreshTargets()
            awaitState(service) { it.targetsLoaded }
            selectA(service)
            service.prepare(LinuxToolGroup.BASICS)
            val plan = awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.plan != null }
                .groups[LinuxToolGroup.BASICS]!!.plan!!
            val count = backend.commands.size
            backend.workspace = "another-project"
            service.confirmInstall(plan)
            awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.notice == LinuxToolNotice.COMPONENTS_CHANGED }
            assertEquals(count, backend.commands.size)
        } finally {
            scope.cancel()
        }
    }

    @Test fun stalePlanAndComponentDriftNeverInstall() = runBlocking {
        val backend = FakeBackend(listOf(taskA))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val service = LinuxToolGroupService(backend, scope)
            service.refreshTargets()
            awaitState(service) { it.targetsLoaded }
            selectA(service)
            service.prepare(LinuxToolGroup.BASICS)
            val plan = awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.plan != null }
                .groups[LinuxToolGroup.BASICS]!!.plan!!

            // Foreign plan ID is ignored outright.
            service.confirmInstall(plan.copy(id = "00000000-0000-0000-0000-000000000000"))
            assertFalse(backend.commands.any { it.contains("--no-download") })

            // A package appearing before confirmation invalidates the plan.
            backend.installed["git"] = LinuxToolPackageInfo("git", "1:2.39", 4096L)
            service.confirmInstall(plan)
            awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.notice == LinuxToolNotice.COMPONENTS_CHANGED }
            assertNull(service.state.value.groups[LinuxToolGroup.BASICS]?.plan)
            assertFalse(backend.commands.any { it.contains("--no-download") })
        } finally {
            scope.cancel()
        }
    }

    @Test fun cancelDuringDownloadNeverRunsDpkgInstall() = runBlocking {
        val backend = FakeBackend(listOf(taskA))
        val gate = CompletableDeferred<Unit>()
        backend.downloadGate = gate
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val service = LinuxToolGroupService(backend, scope)
            service.refreshTargets()
            awaitState(service) { it.targetsLoaded }
            selectA(service)
            service.prepare(LinuxToolGroup.BASICS)
            val plan = awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.plan != null }
                .groups[LinuxToolGroup.BASICS]!!.plan!!
            service.confirmInstall(plan)
            awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.phase == LinuxToolPhase.DOWNLOADING }
            assertEquals(true, service.state.value.groups[LinuxToolGroup.BASICS]?.canCancel)
            service.cancel()
            awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.notice == LinuxToolNotice.CANCELLED }
            assertFalse(backend.commands.any { it.contains("--no-download") })
            assertEquals(2, backend.sessionsClosed)
        } finally {
            scope.cancel()
        }
    }

    @Test fun downloadFailureRedactsDetailsAndRetryRepeatsLastIntent() = runBlocking {
        val backend = FakeBackend(listOf(taskA))
        backend.failNextDownload = true
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val service = LinuxToolGroupService(backend, scope)
            service.refreshTargets()
            awaitState(service) { it.targetsLoaded }
            selectA(service)
            service.prepare(LinuxToolGroup.BASICS)
            val plan = awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.plan != null }
                .groups[LinuxToolGroup.BASICS]!!.plan!!
            service.confirmInstall(plan)
            val failed = awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.failed == true }
            assertEquals(LinuxToolNotice.FAILED, failed.groups[LinuxToolGroup.BASICS]?.notice)
            assertEquals("exit_100", failed.groups[LinuxToolGroup.BASICS]?.failureCode)
            assertFalse(backend.commands.any { it.contains("--no-download") })

            backend.commands.clear()
            service.retry()
            awaitState(service) { it.groups[LinuxToolGroup.BASICS]?.notice == LinuxToolNotice.INSTALLED_VERIFIED }
            assertTrue(backend.commands.any { it.contains("--no-download") })
        } finally {
            scope.cancel()
        }
    }

    @Test fun diagnosticsRunAllSixProbesInOneOwnedSession() = runBlocking {
        val backend = FakeBackend(listOf(taskA))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val service = LinuxToolGroupService(backend, scope)
            service.refreshTargets()
            awaitState(service) { it.targetsLoaded }
            selectA(service)
            service.runDiagnostics()
            val done = awaitState(service) {
                !it.diagnostics.running && it.diagnostics.reports.size == LinuxDiagnosticProbe.entries.size
            }
            assertEquals(LinuxDiagnosticOutcome.HARDWARE, done.diagnostics.reports[LinuxDiagnosticProbe.CPU]?.outcome)
            assertEquals(LinuxDiagnosticOutcome.SOFTWARE, done.diagnostics.reports[LinuxDiagnosticProbe.GRAPHICS]?.outcome)
            assertEquals(LinuxDiagnosticOutcome.SOFTWARE, done.diagnostics.reports[LinuxDiagnosticProbe.VIDEO]?.outcome)
            assertEquals(1, backend.sessionsOpened)
            assertEquals(1, backend.sessionsClosed)
        } finally {
            scope.cancel()
        }
    }
}
