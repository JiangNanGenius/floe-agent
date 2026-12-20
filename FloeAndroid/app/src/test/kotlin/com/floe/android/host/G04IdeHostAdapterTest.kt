// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host

import com.floe.android.RuntimeBootstrapCapability
import com.floe.android.SecretGatewayCapability
import com.floe.android.workspaceWritebackSignal
import com.floe.android.feature.conversation.RunFileChangeUi
import com.floe.android.feature.ide.IdePresenter
import com.floe.android.feature.ide.api.IdeDocumentKey
import com.floe.android.feature.ide.api.IdeEditOrigin
import com.floe.android.feature.ide.api.IdeErrorCode
import com.floe.android.feature.ide.api.IdeReceiver
import com.floe.android.feature.ide.api.IdeReplyOutcome
import com.floe.android.feature.ide.api.IdeTextSelection
import com.floe.android.feature.ide.api.IdeUtf16Range
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Focused JVM tests for [G04IdeHostAdapter] over the REAL
 * [G04WorkspaceBridgeClient] + [RuntimeHost] command/effect pipeline (driven
 * by a controlled [HostBridgeExchange], never the native bridge), plus the
 * pure [workspaceWritebackSignal] selector used by WorkspaceFilesPane:
 *  - clean active AND background tabs reload through native `open` while
 *    preserving focused tab and tab order (same file name in two folders);
 *  - unchanged revisions skip redundant full-content transfers;
 *  - dirty drafts are never overwritten and Save yields the real three-way
 *    conflict payload;
 *  - repeated refresh signals coalesce on the serial pump;
 *  - task/root retirement and close fence late refreshes;
 *  - externally deleted files keep the open buffer and surface an honest code.
 *
 * AUTHORED SOURCE ONLY: Main owns compilation/execution in the unified batch.
 */
class G04IdeHostAdapterTest {

    private class WorkspaceBridgeScript : HostBridgeExchange {
        data class Disk(val text: String, val mtime: Long)

        class Doc(
            val id: String,
            val path: String,
            var text: String,
            var baseline: String,
            var mtime: Long,
            var revision: String,
            var selectionStart: Int = 0,
            var selectionLength: Int = 0,
            var undo: Boolean = false,
            var conflictBase: String? = null,
            var conflictCurrent: String? = null,
        ) {
            val dirty: Boolean get() = text != baseline
        }

        val disk = LinkedHashMap<String, Disk>()
        val docs = LinkedHashMap<String, Doc>()
        val order = ArrayList<String>()
        val ops = CopyOnWriteArrayList<String>()
        val openPaths = CopyOnWriteArrayList<String>()
        val contentReads = AtomicInteger(0)
        @Volatile var blockNextTabs: CountDownLatch? = null
        @Volatile var tabsEntered: CountDownLatch? = null
        private val receipts = ConcurrentHashMap<String, Pair<String?, String>>()
        private val handles = ConcurrentHashMap<String, String>()
        private val revisionSeq = AtomicInteger(0)
        private val handleSeq = AtomicInteger(0)
        private var mtimeSeq = 0L

        fun seed(path: String, text: String) {
            mtimeSeq++
            disk[path] = Disk(text, mtimeSeq)
        }

        private fun sha(bytes: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(bytes)
                .joinToString("") { "%02x".format(it.toInt() and 255) }

        private fun str(value: String): String = JsonPrimitive(value).toString()

        private fun headerJson(doc: Doc): String = buildString {
            append("""{"documentID":${str(doc.id)},"relativePath":${str(doc.path)},""")
            append(""""revision":${str(doc.revision)},"utf8Bytes":${doc.text.toByteArray(Charsets.UTF_8).size},""")
            append(""""selection":{"location":${doc.selectionStart},"length":${doc.selectionLength}},""")
            append(""""dirty":${doc.dirty},"canUndo":${doc.undo},"canRedo":false}""")
        }

        private fun newRevision(): String = "rev-${revisionSeq.incrementAndGet()}"

        private fun openNative(path: String): Doc {
            openPaths += path
            val existing = docs.values.firstOrNull { it.path == path }
            if (existing != null) {
                val current = disk[path] ?: throw Refusal("notFound")
                if (!existing.dirty && existing.mtime != current.mtime) {
                    val changed = existing.text != current.text
                    existing.text = current.text
                    existing.baseline = current.text
                    existing.mtime = current.mtime
                    existing.revision = newRevision()
                    existing.selectionStart = 0
                    existing.selectionLength = 0
                    existing.conflictBase = null
                    existing.conflictCurrent = null
                    if (changed) existing.undo = false
                }
                return existing
            }
            val current = disk[path] ?: throw Refusal("notFound")
            val doc = Doc("doc-${order.size + 1}", path, current.text, current.text,
                current.mtime, newRevision())
            docs[doc.id] = doc
            order += doc.id
            return doc
        }

        private class Refusal(val code: String) : Exception(code)

        private fun dispatch(op: String, p: JsonObject): String {
            ops += op
            fun JsonObject.req(name: String): String = (this[name] as? JsonPrimitive)?.contentOrNull
                ?: throw Refusal("invalidPayload")
            return when (op) {
                "tabs" -> {
                    blockNextTabs?.let { latch ->
                        blockNextTabs = null
                        tabsEntered?.countDown()
                        latch.await(2, TimeUnit.SECONDS)
                    }
                    val list = order.mapNotNull { docs[it] }.joinToString(",") { headerJson(it) }
                    """{"documents":[$list],"staged":false}"""
                }
                "open" -> headerJson(openNative(p.req("path")))
                "beginContent" -> {
                    val doc = docs[p.req("documentID")] ?: throw Refusal("missingDocument")
                    if (doc.revision != p.req("revision")) throw Refusal("staleRevision")
                    val text = when (p.req("part")) {
                        "document" -> doc.text
                        "conflictBase" -> doc.conflictBase ?: ""
                        "conflictCurrent" -> doc.conflictCurrent ?: ""
                        else -> throw Refusal("invalidContentPart")
                    }
                    val bytes = text.toByteArray(Charsets.UTF_8)
                    val handle = "handle-${handleSeq.incrementAndGet()}"
                    handles[handle] = text
                    """{"documentID":${str(doc.id)},"part":"document","handle":${str(handle)},""" +
                        """"byteCount":${bytes.size},"sha256":${str(sha(bytes))},"header":${headerJson(doc)}}"""
                }
                "readContent" -> {
                    contentReads.incrementAndGet()
                    val bytes = (handles[p.req("handle")] ?: throw Refusal("invalidTransfer"))
                        .toByteArray(Charsets.UTF_8)
                    """{"bytes":${str(Base64.getEncoder().encodeToString(bytes))},""" +
                        """"nextOffset":${bytes.size},"finished":true}"""
                }
                "releaseContent" -> """{"released":true}"""
                "edit" -> {
                    val doc = docs[p.req("documentID")] ?: throw Refusal("missingDocument")
                    if (doc.revision != p.req("revision")) throw Refusal("staleRevision")
                    val start = (p["location"] as JsonPrimitive).intOrNull ?: throw Refusal("invalidRange")
                    val length = (p["length"] as JsonPrimitive).intOrNull ?: throw Refusal("invalidRange")
                    val replacement = p.req("replacement")
                    doc.text = doc.text.replaceRange(start, start + length, replacement)
                    doc.selectionStart = start + replacement.length
                    doc.selectionLength = 0
                    doc.undo = true
                    doc.revision = newRevision()
                    headerJson(doc)
                }
                "selection" -> {
                    val doc = docs[p.req("documentID")] ?: throw Refusal("missingDocument")
                    if (doc.revision != p.req("revision")) throw Refusal("staleRevision")
                    doc.selectionStart = (p["location"] as JsonPrimitive).intOrNull ?: 0
                    doc.selectionLength = (p["length"] as JsonPrimitive).intOrNull ?: 0
                    headerJson(doc)
                }
                "save" -> {
                    val doc = docs[p.req("documentID")] ?: throw Refusal("missingDocument")
                    if (doc.revision != p.req("revision")) throw Refusal("staleRevision")
                    val current = disk[doc.path] ?: throw Refusal("notFound")
                    if (doc.mtime != current.mtime) {
                        doc.conflictBase = doc.baseline
                        doc.conflictCurrent = current.text
                        doc.revision = newRevision()
                        """{"state":"conflict","header":${headerJson(doc)},"conflict":{""" +
                            """"path":${str(doc.path)},"currentSHA256":${str(sha(current.text.toByteArray()))},""" +
                            """"currentMtime":${current.mtime},"recoveryPath":null,"basePresent":true,""" +
                            """"draftSHA256":${str(sha(doc.text.toByteArray()))}}}"""
                    } else {
                        doc.baseline = doc.text
                        doc.mtime = current.mtime
                        doc.revision = newRevision()
                        """{"state":"saved","header":${headerJson(doc)}}"""
                    }
                }
                "close" -> {
                    val id = p.req("documentID")
                    docs.remove(id)
                    order.remove(id)
                    """{"documentID":${str(id)},"closed":true}"""
                }
                else -> throw Refusal("unknownOperation")
            }
        }

        override fun exchange(request: String): String {
            val root = Json.parseToJsonElement(request).jsonObject
            val correlation = root["correlationID"]?.jsonPrimitive?.contentOrNull
                ?: correlationOf(request)
            val envelope = root["envelope"]?.jsonObject
            if (envelope?.get("command")?.jsonPrimitive?.contentOrNull == "effect.poll") {
                val receipt = envelope["effect"]?.jsonObject?.get("operationReceiptID")
                    ?.jsonPrimitive?.contentOrNull.orEmpty()
                val entry = receipts.remove(receipt)
                    ?: return """{"version":3,"requestID":${str(correlation)},"ok":false,""" +
                        """"error":"effectReceiptNotFound","correlationID":${str(correlation)}}"""
                val frame = if (entry.first != null) {
                    """{"sequence":1,"kind":"accepted","value":${entry.first}}"""
                } else {
                    """{"sequence":1,"kind":"rejected","code":${str(entry.second)},"detail":[]}"""
                }
                return """{"version":3,"requestID":${str(correlation)},"ok":true,""" +
                    """"schema":"floe.effect-cursor/3","correlationID":${str(correlation)},""" +
                    """"cursor":{"operationReceiptID":${str(receipt)},"sequence":1},""" +
                    """"effects":[$frame],"hasMore":false,"resyncRequired":false}"""
            }
            val command = envelope?.get("command")?.jsonPrimitive?.contentOrNull
            if (command != "workspace.read" && command != "workspace.write") {
                return """{"version":3,"ok":false,"correlationID":${str(correlation)},""" +
                    """"error":"runtimeUnavailable","reason":"fixtureOnlyWorkspace"}"""
            }
            val payload = envelope["payload"]?.jsonObject ?: JsonObject(emptyMap())
            val outcome: Pair<String?, String> = try {
                dispatch(payload["op"]?.jsonPrimitive?.contentOrNull.orEmpty(), payload) to ""
            } catch (refusal: Refusal) {
                null to refusal.code
            }
            val receipt = "op:v1:$correlation"
            receipts[receipt] = outcome
            return """{"version":3,"ok":true,"queued":true,"correlationID":${str(correlation)},""" +
                """"operationReceiptID":${str(receipt)}}"""
        }
    }

    private class RecordingReceiver : IdeReceiver {
        val replies = CopyOnWriteArrayList<com.floe.android.feature.ide.api.IdeCommandReply>()
        val snapshots = CopyOnWriteArrayList<com.floe.android.feature.ide.api.IdeDocumentSnapshot>()
        val tabs = CopyOnWriteArrayList<com.floe.android.feature.ide.api.IdeTabsSnapshot>()
        override fun onDocumentSnapshot(snapshot: com.floe.android.feature.ide.api.IdeDocumentSnapshot) {
            snapshots += snapshot
        }
        override fun onTabs(tabs: com.floe.android.feature.ide.api.IdeTabsSnapshot) {
            this.tabs += tabs
        }
        override fun onCommandReply(reply: com.floe.android.feature.ide.api.IdeCommandReply) {
            replies += reply
        }
        override fun onCompletion(completions: com.floe.android.feature.ide.api.IdeCompletionSnapshot) = Unit
        override fun onDiagnostics(diagnostics: com.floe.android.feature.ide.api.IdeDiagnosticSnapshot) = Unit
        override fun onContentFragment(fragment: com.floe.android.feature.ide.api.IdeContentFragment) = Unit
    }

    private class Harness {
        val taskId: String = UUID.randomUUID().toString()
        val workspaceId: String = UUID.randomUUID().toString()
        val script = WorkspaceBridgeScript()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val ownerCurrent = AtomicBoolean(true)
        val host: RuntimeHost = RuntimeHost(
            commandClient = RuntimeHostCommandClient(
                exchange = script,
                scope = scope,
                ioDispatcher = Dispatchers.Default,
                budgets = HostWireBudgets(effectPollIntervalMillis = 1),
            ),
            gatewayCapability = MutableStateFlow(SecretGatewayCapability.Loading),
            bootstrapCapability = MutableStateFlow(RuntimeBootstrapCapability.Idle),
            scope = scope,
            ioDispatcher = Dispatchers.Default,
        ).also {
            it.nativeRootEpochReader = { 42L }
            it.onBootstrapCapability(RuntimeBootstrapCapability.OwnedStoreReady)
            it.onDomainAvailability("workspaceDomain", true, emptyList())
        }
        val client = G04WorkspaceBridgeClient(host, taskId, workspaceId, 0L, 42L, isCurrentOwner = { ownerCurrent.get() })
        val adapter = G04IdeHostAdapter(host, client, 7L, { ownerCurrent.get() }, { code -> "err:$code" })
        val recorder = RecordingReceiver()
        val presenter = IdePresenter(adapter)

        init {
            adapter.attach(recorder)
            presenter.start()
        }

        suspend fun settle() {
            withTimeout(5_000) {
                while (!adapter.isIdle() || presenter.hasUnsettledEdits()) delay(5)
            }
            delay(20)
        }

        suspend fun open(path: String, text: String): IdeDocumentKey {
            script.seed(path, text)
            presenter.openFile(path)
            settle()
            check(presenter.state.value.tabs.any { it.descriptor.relativePath == path }) {
                "Missing tab for $path, ops=${script.ops}, response=${recorder.replies.lastOrNull()?.outcome}"
            }
            return presenter.state.value.tabs.single { it.descriptor.relativePath == path }.descriptor
                .let { IdeDocumentKey(taskId, workspaceId, it.documentId) }
        }

        fun close() {
            presenter.release()
            adapter.close()
            scope.cancel()
        }
    }

    @Test
    fun cleanActiveAndBackgroundTabsReloadThroughRealBridgeKeepingFocusAndOrder() = runBlocking {
        val h = Harness()
        try {
            val first = h.open("src/a.kt", "one")
            val second = h.open("test/a.kt", "two")
            val third = h.open("b.kt", "three")
            h.presenter.activateTab(second.documentId)
            h.settle()

            h.script.openPaths.clear()
            h.script.seed("src/a.kt", "one-external")
            h.script.seed("test/a.kt", "two-external")
            h.adapter.refreshOpenDocuments(setOf("src/a.kt"))
            h.settle()

            assertEquals(listOf("src/a.kt"), h.script.openPaths.toList())
            assertEquals("one-external", h.presenter.snapshotFor(first.documentId)?.text)
            assertEquals("two", h.presenter.snapshotFor(second.documentId)?.text)
            assertEquals(second, h.presenter.state.value.activeDocumentKey)

            h.script.openPaths.clear()
            h.adapter.refreshWorkspace()
            h.settle()

            assertEquals(listOf("src/a.kt", "test/a.kt", "b.kt"), h.script.openPaths.toList())
            assertEquals("two-external", h.presenter.state.value.mirrorText)
            assertEquals("three", h.presenter.snapshotFor(third.documentId)?.text)
            // Focus and tab order never moved even though background tabs reloaded.
            assertEquals(second, h.presenter.state.value.activeDocumentKey)
            assertEquals(listOf(first.documentId, second.documentId, third.documentId),
                h.presenter.state.value.tabs.map { it.descriptor.documentId })
            assertEquals(second.documentId, h.recorder.tabs.last().activeDocumentId)
            assertFalse(h.presenter.state.value.hasRejectedEdits)
        } finally {
            h.close()
        }
    }

    @Test
    fun unchangedRefreshSkipsContentTransferAndKeepsLocalCaret() = runBlocking {
        val h = Harness()
        try {
            val key = h.open("a.txt", "hello world")
            h.presenter.reportEditorSelection(key.documentId, IdeTextSelection(4, 4), 0)
            h.settle()
            h.script.contentReads.set(0)

            h.adapter.refreshOpenDocuments()
            h.settle()

            assertEquals(0, h.script.contentReads.get())
            assertEquals(IdeTextSelection(4, 4), h.presenter.restoreSelectionFor(key.documentId))
        } finally {
            h.close()
        }
    }

    @Test
    fun dirtyDraftSurvivesExternalWriteAndSaveYieldsRealConflictPayload() = runBlocking {
        val h = Harness()
        try {
            val key = h.open("notes/a.txt", "base")
            h.presenter.applyProjectionEdit(key, IdeUtf16Range(4, 4), "-mine", IdeEditOrigin.USER_TYPING)
            h.settle()
            assertEquals("base-mine", h.presenter.state.value.mirrorText)

            h.script.seed("notes/a.txt", "base-theirs")
            h.adapter.refreshOpenDocuments(setOf("notes/a.txt"))
            h.settle()
            assertEquals("base-mine", h.presenter.state.value.mirrorText)
            assertTrue(h.presenter.state.value.dirtyLocal)

            h.presenter.requestSave()
            h.settle()
            val conflict = h.presenter.state.value.conflict
            assertNotNull(conflict)
            assertEquals("base", conflict!!.baseText)
            assertEquals("base-mine", conflict.localDraftText)
            assertEquals("base-theirs", conflict.remoteText)
        } finally {
            h.close()
        }
    }

    @Test
    fun repeatedRefreshSignalsCoalesceIntoOneUnionPass() = runBlocking {
        val h = Harness()
        try {
            h.open("a.kt", "a0")
            h.open("b.kt", "b0")
            // Let the initial attach/open commands finish before arming the gate.
            h.settle()
            val gate = CountDownLatch(1)
            val entered = CountDownLatch(1)
            h.script.ops.clear()
            h.script.openPaths.clear()
            h.script.tabsEntered = entered
            h.script.blockNextTabs = gate
            h.adapter.refreshOpenDocuments(setOf("a.kt"))
            assertTrue(entered.await(2, TimeUnit.SECONDS))
            // The pump is now parked inside the first `tabs` read; these calls
            // must collapse into ONE follow-up pass covering the union of paths.
            h.adapter.refreshOpenDocuments(setOf("b.kt"))
            h.adapter.refreshOpenDocuments(setOf("b.kt"))
            gate.countDown()
            h.settle()

            assertEquals(2, h.script.ops.count { it == "tabs" })
            assertEquals(listOf("a.kt", "b.kt"), h.script.openPaths.toList())
        } finally {
            h.close()
        }
    }

    @Test
    fun ownerRetirementAndCloseFenceLateRefreshes() = runBlocking {
        val h = Harness()
        try {
            h.open("a.kt", "current")
            h.settle()
            h.ownerCurrent.set(false)
            h.script.ops.clear()
            h.adapter.refreshOpenDocuments()
            h.adapter.refreshWorkspace()
            h.settle()
            assertTrue(h.script.ops.isEmpty())

            h.ownerCurrent.set(true)
            h.adapter.close()
            h.adapter.refreshOpenDocuments()
            h.settle()
            assertTrue(h.script.ops.isEmpty())
        } finally {
            h.close()
        }
    }

    @Test
    fun externallyDeletedFileKeepsOpenBufferAndSurfacesMissingNotice() = runBlocking {
        val h = Harness()
        try {
            h.open("a.kt", "keep-me")
            h.settle()
            h.script.disk.remove("a.kt")
            h.adapter.refreshOpenDocuments()
            h.settle()

            assertEquals("keep-me", h.presenter.state.value.mirrorText)
            assertEquals(1, h.presenter.state.value.tabs.size)
            val failure = h.recorder.replies.last().outcome as IdeReplyOutcome.Failed
            assertEquals(IdeErrorCode.NOT_FOUND, failure.code)
            assertEquals("err:externalFileMissing", failure.message)
        } finally {
            h.close()
        }
    }

    @Test
    fun reopenActivatesOpenTabOnHostAndRefreshesExternalChange() = runBlocking {
        val h = Harness()
        try {
            val first = h.open("one.kt", "1")
            val second = h.open("two.kt", "2")
            h.script.seed("one.kt", "1-external")
            h.presenter.activateTab(first.documentId)
            h.settle()

            assertEquals(first, h.presenter.state.value.activeDocumentKey)
            assertEquals("1-external", h.presenter.state.value.mirrorText)
            assertEquals(2, h.presenter.state.value.tabs.size)
            assertEquals(first.documentId, h.recorder.tabs.last().activeDocumentId)
            assertNotNull(second)
        } finally {
            h.close()
        }
    }

    @Test
    fun writebackSignalAdvancesOnSamePathRewriteAndRunSettlement() {
        val conversation = UUID.randomUUID().toString()
        val run = UUID.randomUUID().toString()
        fun frame(seq: Long, kind: String, payload: String) = HostRunEventFrame(
            runID = run, sequence = seq, kind = kind,
            payload = Json.parseToJsonElement(payload).jsonObject, bytes = payload.length)
        val builder = ThreadProjectionBuilder(conversation)
        builder.isTemporary = true
        assertNull(workspaceWritebackSignal(builder.build()))
        builder.isTemporary = false
        builder.selectedRunId = run

        builder.applyRunEvent(frame(1, "status", """{"state":"executingTool"}"""))
        builder.applyRunEvent(frame(2, "toolResult",
            """{"tool":"workspace.writeFile","id":"c1","status":"ok","summary":"written=a.kt bytes=2 sha256=x mtime=1"}"""))
        val first = workspaceWritebackSignal(builder.build())!!
        assertEquals(setOf("a.kt"), first.paths)
        assertEquals(2, first.eventWatermark)
        assertFalse(first.settled)

        builder.applyRunEvent(frame(3, "toolResult",
            """{"tool":"workspace.writeFile","id":"c2","status":"ok","summary":"written=a.kt bytes=3 sha256=y mtime=2"}"""))
        val second = workspaceWritebackSignal(builder.build())!!
        assertEquals(first.paths, second.paths)
        assertTrue(second.eventWatermark > first.eventWatermark)

        builder.applyRunEvent(frame(4, "status", """{"state":"completed"}"""))
        val settled = workspaceWritebackSignal(builder.build())!!
        assertTrue(settled.settled)
        assertEquals(first.sessionKey, settled.sessionKey)
        builder.session = com.floe.android.feature.conversation.ConversationSessionToken(conversation, 1L)
        assertTrue(workspaceWritebackSignal(builder.build())!!.sessionKey != first.sessionKey)
        assertEquals(RunFileChangeUi.ACTION_EDITED,
            builder.build().rows.filterIsInstance<com.floe.android.feature.conversation.TimelineRowUi.RunFileChanges>()
                .single().changes.single().actionRaw)
    }
}
