// SPDX-License-Identifier: MPL-2.0
package com.floe.android.feature.ide

import com.floe.android.feature.ide.api.IdeCommandPayload
import com.floe.android.feature.ide.api.IdeCommandReply
import com.floe.android.feature.ide.api.IdeCommandRequest
import com.floe.android.feature.ide.api.IdeConflictChoice
import com.floe.android.feature.ide.api.IdeConflictPayload
import com.floe.android.feature.ide.api.IdeDocumentCapabilities
import com.floe.android.feature.ide.api.IdeDocumentKey
import com.floe.android.feature.ide.api.IdeDocumentSnapshot
import com.floe.android.feature.ide.api.IdeEditOrigin
import com.floe.android.feature.ide.api.IdeEditTransaction
import com.floe.android.feature.ide.api.IdeHost
import com.floe.android.feature.ide.api.IdeOwnerScope
import com.floe.android.feature.ide.api.IdeReceiver
import com.floe.android.feature.ide.api.IdeReplyOutcome
import com.floe.android.feature.ide.api.IdeSaveOutcome
import com.floe.android.feature.ide.api.IdeTabDescriptor
import com.floe.android.feature.ide.api.IdeTabsSnapshot
import com.floe.android.feature.ide.api.IdeTextSelection
import com.floe.android.feature.ide.api.IdeUtf16Range
import com.floe.android.feature.ide.api.NativeRevision
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * External file-change refresh contract for the IDE presenter:
 *  - re-entry/foreground/run-writeback asks the host to re-read matching open
 *    files and coalesces the visible tree read;
 *  - clean active AND background tabs adopt the confirmed native revision
 *    without changing tab order or the focused tab (same display names in
 *    different folders stay distinct by workspace-relative path);
 *  - an unchanged native revision never rewinds the local caret or resets the
 *    editor projection;
 *  - dirty native drafts are never overwritten; Save routes to the three-way
 *    conflict review, which an external refresh cannot clobber;
 *  - external writes under unconfirmed typing preserve the local tail with an
 *    explicit restore/dismiss notice;
 *  - IME composition, task switches and released presenters fence late pushes.
 *
 * AUTHORED SOURCE ONLY: Main owns compilation/execution in the unified batch.
 */
class IdeExternalRefreshTest {

    private class SimulatedIdeHost(
        override val taskId: String = "task",
        override val workspaceId: String = "ws",
        override var bindingGeneration: Long = 1L,
    ) : IdeHost {
        private data class Disk(val text: String, val mtime: Long)

        class NativeDoc(
            val id: String,
            val path: String,
            var text: String,
            var baseline: String,
            var mtime: Long,
            var revision: String,
            var selection: IdeTextSelection = IdeTextSelection(0, 0),
            var undo: Boolean = false,
            var conflict: IdeConflictPayload? = null,
        ) {
            val dirty: Boolean get() = text != baseline
        }

        var receiver: IdeReceiver? = null
        val disk = LinkedHashMap<String, Disk>()
        val docs = LinkedHashMap<String, NativeDoc>()
        var activeId: String? = null
        private var revisionSeq = 0
        private var tabSeq = 0L
        private var mtimeSeq = 0L
        val refreshRequests = ArrayList<Set<String>?>()
        val opens = ArrayList<String>()
        val pendingEdits = ArrayList<IdeEditTransaction>()
        var autoAckEdits = true

        val owner get() = IdeOwnerScope(taskId, workspaceId, bindingGeneration)

        fun seedDisk(path: String, text: String) {
            mtimeSeq++
            disk[path] = Disk(text, mtimeSeq)
        }

        fun openDocument(path: String, makeActive: Boolean = true): NativeDoc {
            opens += path
            val existing = docs.values.firstOrNull { it.path == path }
            if (existing != null) {
                if (makeActive) activeId = existing.id
                val current = disk[path] ?: error("missing $path")
                // Mirrors G04WorkspaceDocumentSession.open: only a CLEAN buffer
                // reloads on an external SHA/mtime change; dirty drafts stay.
                if (!existing.dirty && existing.mtime != current.mtime) {
                    val changed = existing.text != current.text
                    existing.text = current.text
                    existing.baseline = current.text
                    existing.mtime = current.mtime
                    existing.revision = "r${++revisionSeq}"
                    existing.conflict = null
                    existing.selection = IdeTextSelection(0, 0)
                    if (changed) existing.undo = false
                }
                return existing
            }
            val current = disk[path] ?: error("missing $path")
            val doc = NativeDoc("doc-${docs.size + 1}", path, current.text, current.text,
                current.mtime, "r${++revisionSeq}")
            docs[doc.id] = doc
            if (makeActive) activeId = doc.id
            return doc
        }

        fun snapshot(doc: NativeDoc) = IdeDocumentSnapshot(
            key = IdeDocumentKey(taskId, workspaceId, doc.id),
            revision = NativeRevision(doc.revision),
            generation = doc.revision.removePrefix("r").toLong(),
            text = doc.text,
            fileName = doc.path.substringAfterLast('/'),
            relativePath = doc.path,
            capabilities = IdeDocumentCapabilities(undo = doc.undo, save = true, find = true),
            selection = doc.selection,
            caretUtf16 = doc.selection.endUtf16,
        )

        fun publishTabs() {
            receiver?.onTabs(IdeTabsSnapshot(
                owner, activeId,
                docs.values.map { IdeTabDescriptor(it.id, it.path, it.path.substringAfterLast('/'), dirty = it.dirty) },
                ++tabSeq,
            ))
        }

        private fun reply(requestId: String, key: IdeDocumentKey?, outcome: IdeReplyOutcome) {
            receiver?.onCommandReply(IdeCommandReply(requestId, owner, key, outcome))
        }

        override fun attach(receiver: IdeReceiver): () -> Unit {
            this.receiver = receiver
            return { if (this.receiver === receiver) this.receiver = null }
        }

        override fun submitEdit(transaction: IdeEditTransaction) {
            if (!autoAckEdits) {
                pendingEdits += transaction
                return
            }
            val doc = docs[transaction.documentKey.documentId] ?: return
            if (doc.revision != transaction.expectedRevision.opaque) {
                reply(transaction.transactionId, transaction.documentKey,
                    IdeReplyOutcome.StaleRevision(snapshot(doc)))
                return
            }
            doc.text = doc.text.replaceRange(
                transaction.range.startUtf16, transaction.range.endUtf16, transaction.replacement)
            doc.selection = IdeTextSelection(
                transaction.range.startUtf16 + transaction.replacement.length,
                transaction.range.startUtf16 + transaction.replacement.length)
            doc.undo = true
            doc.revision = "r${++revisionSeq}"
            reply(transaction.transactionId, transaction.documentKey,
                IdeReplyOutcome.Acknowledged(NativeRevision(doc.revision)))
            publishTabs()
        }

        override fun sendCommand(command: IdeCommandRequest) {
            when (command) {
                is IdeCommandRequest.ExpandTree -> reply(command.requestId, null,
                    IdeReplyOutcome.Executed(IdeCommandPayload(IdeCommandPayload.Kind.TREE_CHILDREN,
                        treeChildren = com.floe.android.feature.ide.api.IdeTreeChildrenEvent(
                            owner, command.parentRelativePath, command.requestGeneration, emptyList()))))
                is IdeCommandRequest.OpenFile -> {
                    val doc = openDocument(command.relativePath)
                    reply(command.requestId, null, IdeReplyOutcome.Executed(
                        IdeCommandPayload(IdeCommandPayload.Kind.SNAPSHOT, snapshot = snapshot(doc))))
                    publishTabs()
                }
                is IdeCommandRequest.ReopenDocument -> {
                    val doc = docs[command.documentId] ?: return
                    openDocument(doc.path, makeActive = true)
                    reply(command.requestId, null, IdeReplyOutcome.Executed(
                        IdeCommandPayload(IdeCommandPayload.Kind.SNAPSHOT, snapshot = snapshot(doc))))
                    publishTabs()
                }
                is IdeCommandRequest.UpdateSelection -> {
                    val doc = docs[command.documentKey.documentId] ?: return
                    doc.selection = command.selection
                    reply(command.requestId, command.documentKey,
                        IdeReplyOutcome.Acknowledged(NativeRevision(doc.revision)))
                }
                is IdeCommandRequest.Save -> {
                    val doc = docs[command.documentKey.documentId] ?: return
                    val current = disk[doc.path] ?: return
                    if (doc.dirty && doc.mtime != current.mtime) {
                        val conflict = IdeConflictPayload(command.documentKey, doc.baseline,
                            doc.text, current.text, NativeRevision("sha-${current.mtime}"))
                        doc.conflict = conflict
                        reply(command.requestId, command.documentKey, IdeReplyOutcome.Executed(
                            IdeCommandPayload(IdeCommandPayload.Kind.SAVE,
                                save = IdeSaveOutcome(NativeRevision(doc.revision), conflict))))
                    } else {
                        doc.baseline = doc.text
                        doc.mtime = current.mtime
                        doc.revision = "r${++revisionSeq}"
                        doc.conflict = null
                        reply(command.requestId, command.documentKey, IdeReplyOutcome.Executed(
                            IdeCommandPayload(IdeCommandPayload.Kind.SAVE,
                                save = IdeSaveOutcome(NativeRevision(doc.revision)))))
                    }
                    publishTabs()
                }
                is IdeCommandRequest.ResolveConflict -> {
                    val doc = docs[command.documentKey.documentId] ?: return
                    when (command.choice) {
                        IdeConflictChoice.KEEP_LOCAL -> {
                            doc.text = command.chosenText
                            doc.baseline = command.chosenText
                            doc.mtime = disk[doc.path]!!.mtime
                            doc.revision = "r${++revisionSeq}"
                            doc.conflict = null
                            reply(command.requestId, command.documentKey, IdeReplyOutcome.Executed(
                                IdeCommandPayload(IdeCommandPayload.Kind.SNAPSHOT, snapshot = snapshot(doc))))
                        }
                        IdeConflictChoice.USE_REMOTE -> {
                            val current = disk[doc.path]!!
                            doc.text = current.text
                            doc.baseline = current.text
                            doc.mtime = current.mtime
                            doc.revision = "r${++revisionSeq}"
                            doc.conflict = null
                            reply(command.requestId, command.documentKey, IdeReplyOutcome.Executed(
                                IdeCommandPayload(IdeCommandPayload.Kind.SNAPSHOT, snapshot = snapshot(doc))))
                        }
                        IdeConflictChoice.KEEP_BOTH -> Unit
                    }
                    publishTabs()
                }
                is IdeCommandRequest.CloseDocument -> {
                    docs.remove(command.documentId)
                    if (activeId == command.documentId) activeId = docs.keys.firstOrNull()
                    reply(command.requestId, null, IdeReplyOutcome.Executed(
                        IdeCommandPayload(IdeCommandPayload.Kind.CLOSED, closedDocumentId = command.documentId)))
                    publishTabs()
                }
                else -> Unit
            }
        }

        override fun refreshOpenDocuments(relativePaths: Set<String>?) {
            refreshRequests += relativePaths
            val targets = docs.values.filter { relativePaths == null || it.path in relativePaths }
            val changed = ArrayList<NativeDoc>()
            for (doc in targets) {
                val before = doc.revision
                openDocument(doc.path, makeActive = false)
                if (doc.revision != before) changed += doc
            }
            publishTabs()
            changed.forEach { receiver?.onDocumentSnapshot(snapshot(it)) }
        }
    }

    private inner class Fixture {
        val host = SimulatedIdeHost()
        val presenter = IdePresenter(host)

        init { presenter.start() }

        fun open(path: String, text: String): IdeDocumentKey {
            host.seedDisk(path, text)
            presenter.openFile(path)
            return presenter.state.value.activeDocumentKey!!
        }
    }

    @Test
    fun reentryRefreshesMatchingCleanTabsByRelativePathAndKeepsFocusAndOrder() {
        val f = Fixture()
        val first = f.open("src/a.kt", "one")
        val second = f.open("test/a.kt", "two")
        val third = f.open("b.kt", "three")
        // Focus the middle tab (same display name "a.kt" as the first tab).
        f.presenter.activateTab(second.documentId)
        assertEquals(second, f.presenter.state.value.activeDocumentKey)
        val resetsBefore = f.presenter.state.value.editorResetVersion

        f.host.seedDisk("src/a.kt", "one-external")
        assertTrue(f.presenter.refreshForExternalChanges(setOf("src/a.kt")))
        // Only the matching relative path reloaded; test/a.kt was untouched.
        assertEquals("one-external", f.presenter.snapshotFor(first.documentId)?.text)
        assertEquals("two", f.presenter.snapshotFor(second.documentId)?.text)
        assertEquals(second, f.presenter.state.value.activeDocumentKey)
        assertEquals(resetsBefore, f.presenter.state.value.editorResetVersion)

        f.host.seedDisk("test/a.kt", "two-external")
        f.presenter.refreshForExternalChanges()
        assertEquals("two-external", f.presenter.state.value.mirrorText)
        assertEquals(second, f.presenter.state.value.activeDocumentKey)
        assertEquals(listOf("src/a.kt", "test/a.kt", "b.kt"),
            f.presenter.state.value.tabs.map { it.descriptor.relativePath })
        assertEquals(listOf(first.documentId, second.documentId, third.documentId),
            f.presenter.state.value.tabs.map { it.descriptor.documentId })
        assertEquals(second.documentId, f.presenter.state.value.tabs.single { it.active }.descriptor.documentId)
    }

    @Test
    fun unchangedRevisionRefreshKeepsLocalCaretAndSkipsEditorReset() {
        val f = Fixture()
        val key = f.open("a.kt", "hello world")
        f.presenter.reportEditorSelection(key.documentId, IdeTextSelection(4, 4), 0)
        val resets = f.presenter.state.value.editorResetVersion

        f.presenter.refreshForExternalChanges()
        assertEquals(resets, f.presenter.state.value.editorResetVersion)
        assertEquals(IdeTextSelection(4, 4), f.presenter.restoreSelectionFor(key.documentId))
        assertEquals(IdeSyncPlan.Keep, f.presenter.syncPlanFor(key.documentId, "hello world", false))

        // Dynamic host capabilities may still arrive on an unchanged revision.
        f.host.receiver!!.onDocumentSnapshot(
            f.host.snapshot(f.host.docs.values.single()).copy(
                capabilities = IdeDocumentCapabilities(undo = true, save = true, run = true)))
        assertTrue(f.presenter.state.value.snapshot!!.capabilities.run)
        assertEquals(IdeTextSelection(4, 4), f.presenter.restoreSelectionFor(key.documentId))
        assertEquals(resets, f.presenter.state.value.editorResetVersion)
    }

    @Test
    fun dirtyDraftSurvivesExternalWriteAndSaveRoutesToConflictReview() {
        val f = Fixture()
        val key = f.open("notes/a.txt", "base")
        f.presenter.applyProjectionEdit(key, IdeUtf16Range(4, 4), "-mine", IdeEditOrigin.USER_TYPING)
        assertEquals("base-mine", f.presenter.state.value.mirrorText)
        assertTrue(f.presenter.state.value.tabs.single().descriptor.dirty)

        f.host.seedDisk("notes/a.txt", "base-theirs")
        f.presenter.refreshForExternalChanges(setOf("notes/a.txt"))
        assertEquals("base-mine", f.presenter.state.value.mirrorText)
        assertTrue(f.presenter.state.value.dirtyLocal)
        assertNull(f.presenter.state.value.conflict)

        f.presenter.requestSave()
        val conflict = f.presenter.state.value.conflict!!
        assertEquals("base", conflict.baseText)
        assertEquals("base-mine", conflict.localDraftText)
        assertEquals("base-theirs", conflict.remoteText)

        // A late external refresh while the review is open never clobbers it.
        f.host.seedDisk("notes/a.txt", "base-theirs-2")
        f.presenter.refreshForExternalChanges()
        assertEquals(conflict, f.presenter.state.value.conflict)
        assertEquals("base-mine", f.presenter.state.value.mirrorText)

        f.presenter.resolveConflict(IdeConflictChoice.USE_REMOTE, "base-theirs")
        assertNull(f.presenter.state.value.conflict)
        // USE_REMOTE closes the old tab and opens the latest file on disk.
        assertEquals("base-theirs-2", f.presenter.state.value.mirrorText)
        assertEquals("base-theirs", conflict.remoteText)
        assertFalse(f.presenter.state.value.dirtyLocal)
    }

    @Test
    fun externalWriteUnderUnconfirmedTypingPreservesTailWithNoticeAndRestore() {
        val f = Fixture()
        val key = f.open("a.kt", "base")
        // Leave the local transaction unacknowledged, then an external write lands.
        f.host.autoAckEdits = false
        f.presenter.applyProjectionEdit(key, IdeUtf16Range(4, 4), "!", IdeEditOrigin.USER_TYPING)
        assertEquals(1, f.host.pendingEdits.size)
        val pendingEdit = f.host.docs.values.single()
        f.host.seedDisk("a.kt", "external")
        // Simulate native reload minting a new revision before the edit ACK.
        f.host.openDocument("a.kt", makeActive = false)
        f.presenter.onDocumentSnapshot(f.host.snapshot(pendingEdit))

        val state = f.presenter.state.value
        assertEquals("external", state.mirrorText)
        assertTrue(state.hasRejectedEdits)
        assertTrue(state.externalEditsPreserved)
        assertEquals("base!", f.presenter.recoveryProjections().single().text)

        f.presenter.dismissSyncError()
        assertFalse(f.presenter.state.value.externalEditsPreserved)
        assertTrue(f.presenter.state.value.hasRejectedEdits)

        f.presenter.restoreRejectedEdits()
        // Restore the exact saved draft. Replaying an offset onto a changed base would corrupt it.
        assertEquals("base!", f.presenter.state.value.mirrorText)
        assertEquals("external", f.presenter.state.value.snapshot?.text)
        assertFalse(f.presenter.state.value.externalEditsPreserved)
        assertFalse(f.presenter.state.value.hasRejectedEdits)
    }

    @Test
    fun composingDefersExternalAdoptionUntilCompositionEnds() {
        val f = Fixture()
        val key = f.open("a.kt", "hello")
        f.presenter.setComposing(key.documentId, true)
        f.host.seedDisk("a.kt", "external")
        f.host.openDocument("a.kt", makeActive = false)
        f.presenter.onDocumentSnapshot(f.host.snapshot(f.host.docs.values.single()))
        assertEquals("hello", f.presenter.state.value.mirrorText)
        f.presenter.setComposing(key.documentId, false)
        assertEquals("external", f.presenter.state.value.mirrorText)
    }

    @Test
    fun taskSwitchAndReleasedPresenterFenceLateExternalCallbacks() {
        val f = Fixture()
        f.open("a.kt", "current")
        val lateReceiver = f.host.receiver!!
        val staleOwner = f.host.owner.copy(bindingGeneration = 0L)
        f.presenter.refreshForExternalChanges()
        f.presenter.release()
        val requests = f.host.refreshRequests.size

        assertFalse(f.presenter.refreshForExternalChanges())
        assertEquals(requests, f.host.refreshRequests.size)
        lateReceiver.onDocumentSnapshot(f.host.snapshot(f.host.docs.values.single()).copy(text = "late"))
        lateReceiver.onTabs(IdeTabsSnapshot(staleOwner, null, emptyList(), 99))
        assertEquals("current", f.presenter.state.value.mirrorText)
        assertNotNull(f.presenter.state.value.snapshot)
    }
}
