// SPDX-License-Identifier: MPL-2.0
package com.floe.android.workspacebridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.nio.file.Files

/**
 * P03 focused JVM regressions for the recoverable trash: preserve-before-
 * delete, default 7-day + custom retention, space accounting, single restore,
 * name-conflict suggestion, confirmed purge, and expiry cleanup that never
 * touches unresolved conflict copies.
 */
class WorkspaceTrashStoreTest {
    private val epochBase = 1_700_000_000_000L

    private fun fixture(): Triple<File, File, WorkspaceTrashStore> {
        val base = Files.createTempDirectory("floe-trash-test").toFile()
        val workspace = File(base, "workspace").apply { mkdirs() }
        val store = WorkspaceTrashStore(File(base, "trash"), JvmSwapOps(), nowMs = { epochBase })
        store.bindWorkspaceRoot(workspace)
        return Triple(base, workspace, store)
    }

    @Test
    fun `preserve moves file into recoverable trash before removal and accounts space`() {
        val (base, workspace, store) = fixture()
        try {
            val original = File(workspace, "docs/a.txt").apply {
                parentFile?.mkdirs(); writeText("recoverable bytes")
            }
            val entry = store.preserveBeforeDelete("docs/a.txt", "file", original, origin = "guest")
            assertNotNull(entry)
            assertTrue("preserve copies durably BEFORE the caller unlinks the original", original.exists())
            assertEquals("recoverable bytes", original.readText())
            assertEquals(17L, entry!!.size)

            val snapshot = store.snapshot()
            assertEquals(WorkspaceTrashStore.DEFAULT_RETENTION_DAYS, snapshot.retentionDays)
            assertEquals(17L, snapshot.totalBytes)
            assertEquals(listOf("docs/a.txt"), snapshot.items.map { it.relativePath })
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun `failed preserve returns null so caller keeps original file`() {
        val (base, workspace, _) = fixture()
        try {
            val blockedOps = object : WorkspaceSwapOps by JvmSwapOps() {
                override fun mkdir(path: File): Boolean = false
            }
            val failing = WorkspaceTrashStore(File(base, "blocked-trash"), blockedOps)
            failing.bindWorkspaceRoot(workspace)
            val original = File(workspace, "keep.txt").apply { writeText("must stay") }
            assertNull(failing.preserveBeforeDelete("keep.txt", "file", original))
            assertTrue(original.exists())
            assertEquals("must stay", original.readText())
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun `publish failure after staging copy never loses the original file or directory tree`() {
        val (base, workspace, _) = fixture()
        try {
            val baseOps = JvmSwapOps()
            val failingPublishOps = object : WorkspaceSwapOps by baseOps {
                override fun rename(from: File, to: File): Boolean =
                    if (from.name.startsWith(".staging-")) false else baseOps.rename(from, to)
            }
            val store = WorkspaceTrashStore(File(base, "publish-fail-trash"), failingPublishOps)
            store.bindWorkspaceRoot(workspace)
            val original = File(workspace, "keep.txt").apply { writeText("original survives") }
            assertNull(store.preserveBeforeDelete("keep.txt", "file", original))
            assertEquals("original survives", original.readText())

            val dir = File(workspace, "tree").apply { mkdirs() }
            File(dir, "nested.txt").writeText("nested survives")
            assertNull(store.preserveBeforeDelete("tree", "directory", dir))
            assertEquals("nested survives", File(dir, "nested.txt").readText())
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun `restore to occupied path suggests alternative name and never overwrites`() {
        val (base, workspace, store) = fixture()
        try {
            val original = File(workspace, "report.md").apply { writeText("old report") }
            val entry = store.preserveBeforeDelete("report.md", "file", original)!!
            File(workspace, "report.md").writeText("new report")
            File(workspace, "report (1).md").writeText("taken")

            val conflict = store.restore(entry.trashID)
            assertEquals(WorkspaceTrashStore.RestoreResult.NameConflict("report (2).md"), conflict)
            assertEquals("new report", File(workspace, "report.md").readText())

            val restored = store.restore(entry.trashID, "restored/report-copy.md")
            assertEquals(WorkspaceTrashStore.RestoreResult.Restored("restored/report-copy.md"), restored)
            assertEquals("old report", File(workspace, "restored/report-copy.md").readText())
            assertTrue(store.snapshot().items.isEmpty())
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun `default 7 days and custom retention drive expiry while conflicts survive`() {
        val (base, workspace, store) = fixture()
        try {
            var now = epochBase
            val clocked = WorkspaceTrashStore(File(base, "clocked-trash"), JvmSwapOps(), nowMs = { now })
            clocked.bindWorkspaceRoot(workspace)
            val a = File(workspace, "a.txt").apply { writeText("12345") }
            clocked.preserveBeforeDelete("a.txt", "file", a)!!

            now += 6 * WorkspaceTrashStore.DAY_MILLIS
            assertEquals(0, clocked.sweepExpired().first)
            assertEquals(1, clocked.snapshot().items.size)

            now += 1 * WorkspaceTrashStore.DAY_MILLIS
            assertEquals(5L, clocked.sweepExpired().second)
            assertTrue(clocked.snapshot().items.isEmpty())

            // Custom 30-day retention keeps a 10-day-old item; invalid days refuse.
            clocked.setRetentionDays(30)
            val b = File(workspace, "b.txt").apply { writeText("keep-30d") }
            clocked.preserveBeforeDelete("b.txt", "file", b, deletedAtMs = now - 10 * WorkspaceTrashStore.DAY_MILLIS)
            assertEquals(1, clocked.snapshot().items.size)
            try {
                clocked.setRetentionDays(0)
                fail("0 days must be refused")
            } catch (_: IllegalArgumentException) { }

            // Conflict preserve copies live outside the trash store and are untouched.
            val conflictCopy = File(base, "trash/.floe-ws-preserve/live-conflicts/a.txt")
            conflictCopy.parentFile?.mkdirs()
            conflictCopy.writeText("unsynced conflict")
            clocked.purge(confirmed = true)
            assertEquals(0, clocked.snapshot().totalBytes)
            assertTrue(conflictCopy.exists())
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun `purge requires explicit confirmation and reclaims space`() {
        val (base, workspace, store) = fixture()
        try {
            File(workspace, "x.bin").writeText("12345678")
            store.preserveBeforeDelete("x.bin", "file", File(workspace, "x.bin"))
            try {
                store.purge(confirmed = false)
                fail("unconfirmed purge must refuse")
            } catch (_: WorkspaceBridgeException) { }
            assertEquals(8L, store.snapshot().totalBytes)
            assertEquals(1 to 8L, store.purge(confirmed = true))
            assertEquals(0L, store.snapshot().totalBytes)
        } finally {
            base.deleteRecursively()
        }
    }
}
