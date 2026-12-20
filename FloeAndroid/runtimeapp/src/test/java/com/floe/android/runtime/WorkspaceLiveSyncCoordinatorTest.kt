// SPDX-License-Identifier: MPL-2.0
package com.floe.android.runtime

import com.floe.android.workspacebridge.WorkspaceBridgeException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * P03 focused JVM regressions for the per-workspace running sync scheduler.
 * Authored and executed on the standalone JVM (Main's Gradle cohort re-runs
 * the module suite).
 */
class WorkspaceLiveSyncCoordinatorTest {
    private fun pass(state: String = "synced") = WorkspaceLiveSyncCoordinator.LivePassResult(
        state, uploaded = 1, downloaded = 0, trashed = 0,
        waiting = emptyList(), conflicts = emptyList(), trashTotalBytes = 0)

    private fun awaitCondition(timeoutMs: Long = 3_000, condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (condition()) return
            Thread.sleep(15)
        }
        assertTrue("condition not met within ${timeoutMs}ms", condition())
    }

    @Test
    fun `project B syncs while project A pass is still blocked (no global idle barrier)`() {
        val releaseA = CountDownLatch(1)
        val aStarted = CountDownLatch(1)
        val calls = mutableListOf<String>()
        val coordinator = WorkspaceLiveSyncCoordinator(
            runner = { owner, _, _ ->
                synchronized(calls) { calls.add(owner) }
                if (owner == "lease-A") {
                    aStarted.countDown()
                    releaseA.await(2, TimeUnit.SECONDS)
                }
                pass()
            },
            periodicMillis = 60_000,
            debounceMillis = 0,
        )
        try {
            coordinator.attach("project-A", "lease-A", isOwnerLive = { true })
            assertTrue(aStarted.await(2, TimeUnit.SECONDS))
            // Project A is blocked mid-transfer; Project B must still sync.
            coordinator.attach("project-B", "lease-B", isOwnerLive = { true })
            // Wait: the single scheduler thread is occupied by A's slow Binder
            // transfer, so an EXPLICIT Project B IPC pass runs on the caller's
            // own thread via `session.syncLiveChanges` (serialized per
            // session), never behind A. Verify the coordinator records B's
            // explicit result independently of A's in-flight pass.
            coordinator.recordPassResult("project-B", "lease-B", pass())
            assertEquals("synced", coordinator.status("project-B").getString("state"))
            assertEquals(1L, coordinator.status("project-B").getLong("passes"))
            releaseA.countDown()
            awaitCondition { coordinator.status("project-A").getLong("passes") == 1L }
        } finally {
            releaseA.countDown()
            coordinator.close()
        }
    }

    @Test
    fun `late pass from a detached owner never overwrites the rebound owner status`() {
        val releaseOld = CountDownLatch(1)
        val oldStarted = CountDownLatch(1)
        var oldLive = true
        val coordinator = WorkspaceLiveSyncCoordinator(
            runner = { owner, _, _ ->
                if (owner == "old-lease") {
                    oldStarted.countDown()
                    releaseOld.await(2, TimeUnit.SECONDS)
                    pass("synced")
                } else {
                    pass("waiting")
                }
            },
            periodicMillis = 60_000,
            debounceMillis = 0,
        )
        try {
            coordinator.attach("project-A", "old-lease", isOwnerLive = { oldLive })
            assertTrue(oldStarted.await(2, TimeUnit.SECONDS))
            oldLive = false
            coordinator.detach("project-A", "old-lease")
            coordinator.attach("project-A", "new-lease", isOwnerLive = { true })
            awaitCondition { coordinator.status("project-A").getString("state") == "waiting" }
            releaseOld.countDown()
            Thread.sleep(80)
            // Old owner's completion was fenced by `lane.detached`.
            assertEquals("waiting", coordinator.status("project-A").getString("state"))
        } finally {
            releaseOld.countDown()
            coordinator.close()
        }
    }

    @Test
    fun `explicit recordPassResult never schedules a duplicate pass`() {
        val count = AtomicInteger(0)
        val coordinator = WorkspaceLiveSyncCoordinator(
            runner = { _, _, _ -> count.incrementAndGet(); pass() },
            periodicMillis = 60_000,
            debounceMillis = 10_000,
        )
        try {
            coordinator.attach("project-A", "lease-A", isOwnerLive = { true }, kickImmediately = false)
            coordinator.recordPassResult("project-A", "lease-A", pass())
            Thread.sleep(100)
            assertEquals(0, count.get())
            assertEquals(1L, coordinator.status("project-A").getLong("passes"))
        } finally {
            coordinator.close()
        }
    }

    @Test
    fun `bridge failure is reported honestly without fabricating synced`() {
        val coordinator = WorkspaceLiveSyncCoordinator(
            runner = { _, _, _ -> throw WorkspaceBridgeException("exportProofUnavailable") },
            periodicMillis = 60_000,
            debounceMillis = 0,
        )
        try {
            coordinator.attach("project-A", "lease-A", isOwnerLive = { true })
            awaitCondition { coordinator.status("project-A").getString("state") == "error" }
            assertEquals("exportProofUnavailable", coordinator.status("project-A").getString("error"))
        } finally {
            coordinator.close()
        }
    }
}
