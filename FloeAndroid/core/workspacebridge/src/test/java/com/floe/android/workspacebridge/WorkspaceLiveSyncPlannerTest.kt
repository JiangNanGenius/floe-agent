// SPDX-License-Identifier: MPL-2.0
package com.floe.android.workspacebridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.security.MessageDigest

/**
 * P03 focused JVM regressions for the running bidirectional sync planner:
 * two-project isolation, half-write settling, no echo loop, complete-listing
 * tombstones vs partial-listing protection, and three-way draft/conflict rules.
 */
class WorkspaceLiveSyncPlannerTest {
    private fun sha(text: String): String =
        MessageDigest.getInstance("SHA-256").digest(text.toByteArray()).joinToString("") { "%02x".format(it) }

    private fun proof(path: String, text: String) =
        WorkspaceSyncedProof(path, "file", text.toByteArray().size.toLong(), sha(text), null)

    private fun file(path: String, text: String, mtime: Long = 1_000L) =
        WorkspaceLiveSyncPlanner.Observation(path, "file", text.toByteArray().size.toLong(), mtime, sha(text), null)

    @Test
    fun `unchanged proven entry is never re-uploaded (no echo loop)`() {
        val proven = mapOf("a.txt" to proof("a.txt", "hello"))
        val walk = WorkspaceLiveSyncPlanner.GuestWalk(
            mapOf("a.txt" to file("a.txt", "hello", mtime = 9_999L)), setOf(""))
        val actions = WorkspaceLiveSyncPlanner.planGuestToCore(proven, walk,
            WorkspaceLiveSyncPlanner.StabilityTracker(500), nowMs = 10_000)
        assertEquals(listOf(WorkspaceLiveSyncPlanner.GuestAction.Unchanged("a.txt")), actions)
    }

    @Test
    fun `active write must settle across two identical observations before upload`() {
        val tracker = WorkspaceLiveSyncPlanner.StabilityTracker(settleMillis = 500)
        val first = WorkspaceLiveSyncPlanner.planGuestToCore(emptyMap(),
            WorkspaceLiveSyncPlanner.GuestWalk(mapOf("out.bin" to file("out.bin", "part1", 100)), setOf("")),
            tracker, nowMs = 1_000)
        assertEquals(listOf(WorkspaceLiveSyncPlanner.GuestAction.Waiting("out.bin", "writing")), first)

        // Still growing: resets the settle window.
        val growing = WorkspaceLiveSyncPlanner.planGuestToCore(emptyMap(),
            WorkspaceLiveSyncPlanner.GuestWalk(mapOf("out.bin" to file("out.bin", "part1-more", 200)), setOf("")),
            tracker, nowMs = 1_800)
        assertTrue(growing.single() is WorkspaceLiveSyncPlanner.GuestAction.Waiting)

        // Same bytes, but too early: still waiting.
        val early = WorkspaceLiveSyncPlanner.planGuestToCore(emptyMap(),
            WorkspaceLiveSyncPlanner.GuestWalk(mapOf("out.bin" to file("out.bin", "part1-more", 200)), setOf("")),
            tracker, nowMs = 2_100)
        assertTrue(early.single() is WorkspaceLiveSyncPlanner.GuestAction.Waiting)

        // Identical observation after the settle window: eligible for upload.
        val settled = WorkspaceLiveSyncPlanner.planGuestToCore(emptyMap(),
            WorkspaceLiveSyncPlanner.GuestWalk(mapOf("out.bin" to file("out.bin", "part1-more", 200)), setOf("")),
            tracker, nowMs = 2_300)
        assertTrue(settled.single() is WorkspaceLiveSyncPlanner.GuestAction.Upload)
    }

    @Test
    fun `missing proven file in complete listing emits explicit tombstone but partial listing never deletes`() {
        val proven = mapOf("docs/report.md" to proof("docs/report.md", "done"))
        val tracker = WorkspaceLiveSyncPlanner.StabilityTracker(0)

        // Complete root + docs listing: explicit tombstone.
        val complete = WorkspaceLiveSyncPlanner.planGuestToCore(proven,
            WorkspaceLiveSyncPlanner.GuestWalk(emptyMap(), setOf("", "docs")), tracker, 1_000)
        assertEquals(listOf(WorkspaceLiveSyncPlanner.GuestAction.Tombstone(proof("docs/report.md", "done"))), complete)

        // `docs` listing failed/timed out: absence must NEVER delete.
        val partial = WorkspaceLiveSyncPlanner.planGuestToCore(proven,
            WorkspaceLiveSyncPlanner.GuestWalk(emptyMap(), setOf("")), tracker, 1_000)
        assertTrue("unreadable subtree must not produce a tombstone", partial.isEmpty())

        // Missing root proof too: no deletion at all.
        val rootMissing = WorkspaceLiveSyncPlanner.planGuestToCore(proven,
            WorkspaceLiveSyncPlanner.GuestWalk(emptyMap(), emptySet()), tracker, 1_000)
        assertTrue(rootMissing.isEmpty())
    }

    @Test
    fun `two projects stay isolated by their own proof maps`() {
        val projectA = mapOf("shared-name.txt" to proof("shared-name.txt", "A"))
        val projectB = mapOf("shared-name.txt" to proof("shared-name.txt", "B"))
        val trackerA = WorkspaceLiveSyncPlanner.StabilityTracker(0)
        val trackerB = WorkspaceLiveSyncPlanner.StabilityTracker(0)
        // Project B deletes its copy; Project A still has identical bytes.
        val a = WorkspaceLiveSyncPlanner.planGuestToCore(projectA,
            WorkspaceLiveSyncPlanner.GuestWalk(mapOf("shared-name.txt" to file("shared-name.txt", "A")), setOf("")),
            trackerA, 10)
        val b = WorkspaceLiveSyncPlanner.planGuestToCore(projectB,
            WorkspaceLiveSyncPlanner.GuestWalk(emptyMap(), setOf("")), trackerB, 10)
        assertEquals(listOf(WorkspaceLiveSyncPlanner.GuestAction.Unchanged("shared-name.txt")), a)
        assertTrue(b.single() is WorkspaceLiveSyncPlanner.GuestAction.Tombstone)
    }

    @Test
    fun `core delete vs unsynced guest edit or dirty draft never deletes guest bytes`() {
        val delta = WorkspaceLiveSyncPlanner.CoreDeltaEntry(0, "a.txt", "file", "deleted", 0, "", null)
        val prior = proof("a.txt", "synced")
        val edited = file("a.txt", "guest-unsaved-work")
        val conflict = WorkspaceLiveSyncPlanner.classifyCoreDelta(delta, prior, edited, emptySet())
        assertEquals(WorkspaceLiveSyncPlanner.CoreAction.Conflict("a.txt", "coreDeletedVsGuestEdited", delta), conflict)

        val clean = file("a.txt", "synced")
        val dirty = WorkspaceLiveSyncPlanner.classifyCoreDelta(delta, prior, clean, setOf("a.txt"))
            as WorkspaceLiveSyncPlanner.CoreAction.TrashAndDelete
        assertEquals("dirtyDraft", WorkspaceLiveSyncPlanner.deletionBlockReason(dirty))

        val cleanAllowed = WorkspaceLiveSyncPlanner.classifyCoreDelta(delta, prior, clean, emptySet())
            as WorkspaceLiveSyncPlanner.CoreAction.TrashAndDelete
        assertEquals(null, WorkspaceLiveSyncPlanner.deletionBlockReason(cleanAllowed))
    }

    @Test
    fun `both edited and both created stay conflicts while clean core edit applies`() {
        val delta = WorkspaceLiveSyncPlanner.CoreDeltaEntry(0, "a.txt", "file", "modified", 6, sha("core!!"), null)
        val prior = proof("a.txt", "base")
        assertTrue(WorkspaceLiveSyncPlanner.classifyCoreDelta(delta, prior, file("a.txt", "guest!"), emptySet())
            is WorkspaceLiveSyncPlanner.CoreAction.Conflict)
        assertTrue(WorkspaceLiveSyncPlanner.classifyCoreDelta(delta, prior, file("a.txt", "base"), emptySet())
            is WorkspaceLiveSyncPlanner.CoreAction.Apply)
        assertTrue(WorkspaceLiveSyncPlanner.classifyCoreDelta(delta, null, file("a.txt", "other"), emptySet())
            is WorkspaceLiveSyncPlanner.CoreAction.Conflict)
        // Applying a Core edit that the guest already has is a no-op (no loop).
        assertTrue(WorkspaceLiveSyncPlanner.classifyCoreDelta(delta, prior, file("a.txt", "core!!"), emptySet())
            is WorkspaceLiveSyncPlanner.CoreAction.Unchanged)
    }

    @Test
    fun `dirty draft blocks recreating a user-deleted path until resolved`() {
        val delta = WorkspaceLiveSyncPlanner.CoreDeltaEntry(1, "x.txt", "file", "modified", 4, sha("new!"), null)
        val action = WorkspaceLiveSyncPlanner.classifyCoreDelta(delta, proof("x.txt", "old"), null, setOf("x.txt"))
        assertEquals(WorkspaceLiveSyncPlanner.CoreAction.Waiting("x.txt", "dirtyDraft"), action)
        assertFalse(WorkspaceLiveSyncPlanner.matches(proof("x.txt", "old"), file("x.txt", "new!")))
    }

    @Test
    fun concurrentEditDoesNotSilentlyUndoGuestDeletion() {
        val change = WorkspaceLiveSyncPlanner.CoreDeltaEntry(1, "x.txt", "file", "modified", 4, sha("new!"), null)
        val action = WorkspaceLiveSyncPlanner.classifyCoreDelta(change, proof("x.txt", "old"), null, emptySet())
        assertTrue(action is WorkspaceLiveSyncPlanner.CoreAction.Conflict)
    }
}
