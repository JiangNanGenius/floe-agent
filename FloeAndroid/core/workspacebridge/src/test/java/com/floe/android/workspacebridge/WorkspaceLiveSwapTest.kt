// SPDX-License-Identifier: MPL-2.0
package com.floe.android.workspacebridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest

/**
 * P03 focused JVM regressions for RUNNING guest-side delta apply and safe
 * retirement ([WorkspaceImportSwap.applyLive] / [WorkspaceImportSwap.retireLive]).
 */
class WorkspaceLiveSwapTest {
    private class LiveJvmOps(
        private val base: JvmSwapOps = JvmSwapOps(),
    ) : WorkspaceSwapOps by base {
        override fun kindNoFollow(root: File, relativePath: String): SwapKind {
            val parts = WorkspaceRelativeValidation.validate(relativePath) ?: return SwapKind.UNREADABLE
            var cursor = root
            for (part in parts.dropLast(1)) {
                cursor = File(cursor, part)
                when (base.kind(cursor)) {
                    SwapKind.MISSING -> return SwapKind.MISSING
                    SwapKind.DIRECTORY -> Unit
                    else -> return SwapKind.UNREADABLE
                }
            }
            return base.kind(File(root, relativePath))
        }

        override fun installNewFile(stage: File, root: File, relativePath: String): Boolean = try {
            val target = File(root, relativePath)
            target.parentFile?.mkdirs()
            // Atomic no-replace hard link (fails if a concurrent guest won).
            Files.createLink(target.toPath(), stage.toPath())
            stage.delete()
            true
        } catch (_: Exception) { false }

        override fun createNewDirectory(root: File, relativePath: String): Boolean = try {
            Files.createDirectory(File(root, relativePath).toPath()); true
        } catch (_: Exception) { false }

        override fun createNewSymlink(root: File, relativePath: String, target: String): Boolean = try {
            Files.createSymbolicLink(File(root, relativePath).toPath(), File(target).toPath()); true
        } catch (_: Exception) { false }
    }

    private fun sha(text: String) =
        MessageDigest.getInstance("SHA-256").digest(text.toByteArray()).joinToString("") { "%02x".format(it) }

    private fun proof(path: String, text: String) =
        WorkspaceSyncedProof(path, "file", text.toByteArray().size.toLong(), sha(text), null)

    @Test
    fun `live apply replaces proven guest file but preserves unsynced guest edit as conflict`() {
        val base = Files.createTempDirectory("floe-live-swap").toFile()
        try {
            val destination = File(base, "Workspaces/p1").apply { mkdirs() }
            val journal = File(base, ".floe-wt-live").apply { mkdirs() }
            val stage = File(journal, "stage").apply { mkdirs() }
            val preserve = File(journal, "preserve").apply { mkdirs() }
            val swap = WorkspaceImportSwap(destination, stage, preserve, File(journal, "swap.jsonl"),
                null, LiveJvmOps())

            // 1. Clean replacement of a proven file.
            File(destination, "index.html").writeText("v1")
            File(stage, "index.html").writeText("v2")
            val clean = swap.applyLive(listOf(StagedEntry("index.html", "file", 420, null, sha("v2"), 2)),
                mapOf("index.html" to proof("index.html", "v1"))) { false }
            assertEquals(listOf("index.html"), clean.applied.map { it.path })
            assertEquals("v2", File(destination, "index.html").readText())

            // 2. Guest edited after last sync: Core edit must NOT overwrite it.
            File(destination, "draft.txt").writeText("guest-unsaved")
            File(stage, "draft.txt").writeText("core-edit")
            val conflict = swap.applyLive(listOf(StagedEntry("draft.txt", "file", 420, null, sha("core-edit"), 9)),
                mapOf("draft.txt" to proof("draft.txt", "base"))) { false }
            assertEquals(listOf("draft.txt"), conflict.conflicts)
            assertEquals("guest-unsaved", File(destination, "draft.txt").readText())
            assertTrue(File(preserve, "live-conflicts").listFiles().orEmpty().isNotEmpty())

            // 3. Concurrent guest creation wins against no-replace install.
            File(destination, "new.txt").writeText("guest-won")
            File(stage, "new.txt").writeText("core-new")
            val raced = swap.applyLive(listOf(StagedEntry("new.txt", "file", 420, null, sha("core-new"), 8)),
                emptyMap()) { false }
            assertEquals(listOf("new.txt"), raced.conflicts)
            assertEquals("guest-won", File(destination, "new.txt").readText())

            // 4. Committed backups are pruned, conflict copies stay.
            swap.pruneLiveBackups(setOf("index.html"))
            assertFalse(File(preserve, "live-backup").exists())
            assertTrue(File(preserve, "live-conflicts").exists())
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun `retireLive deletes only after durable trash copy and never deletes modified guest file`() {
        val base = Files.createTempDirectory("floe-live-retire").toFile()
        try {
            val destination = File(base, "Workspaces/p1").apply { mkdirs() }
            val journal = File(base, ".floe-wt-live").apply { mkdirs() }
            val stage = File(journal, "stage").apply { mkdirs() }
            val preserve = File(journal, "preserve").apply { mkdirs() }
            val swap = WorkspaceImportSwap(destination, stage, preserve, File(journal, "swap.jsonl"),
                null, LiveJvmOps())
            val trash = WorkspaceTrashStore(File(base, "trash"), JvmSwapOps())
            trash.bindWorkspaceRoot(destination)

            File(destination, "gone.txt").writeText("bye")
            val outcome = swap.retireLive("gone.txt", proof("gone.txt", "bye")) { file, kind, link ->
                trash.preserveBeforeDelete("gone.txt", kind, file, link) != null
            }
            assertEquals("trashed", outcome)
            assertFalse(File(destination, "gone.txt").exists())
            assertEquals(1, trash.snapshot().items.size)

            // Modified guest file: never deleted even if Core sent a tombstone.
            File(destination, "modified.txt").writeText("guest-edit")
            val kept = swap.retireLive("modified.txt", proof("modified.txt", "old-synced")) { file, kind, link ->
                trash.preserveBeforeDelete("modified.txt", kind, file, link) != null
            }
            assertEquals("conflict", kept)
            assertEquals("guest-edit", File(destination, "modified.txt").readText())

            // Trash failure: guest file stays intact.
            val blockedTrash = WorkspaceTrashStore(File(base, "blocked"), object : WorkspaceSwapOps by JvmSwapOps() {
                override fun mkdir(path: File) = false
            })
            File(destination, "keep.txt").writeText("keep")
            val deferred = swap.retireLive("keep.txt", proof("keep.txt", "keep")) { file, kind, link ->
                blockedTrash.preserveBeforeDelete("keep.txt", kind, file, link) != null
            }
            assertEquals("trashUnavailable", deferred)
            assertEquals("keep", File(destination, "keep.txt").readText())
        } finally {
            base.deleteRecursively()
        }
    }
}
