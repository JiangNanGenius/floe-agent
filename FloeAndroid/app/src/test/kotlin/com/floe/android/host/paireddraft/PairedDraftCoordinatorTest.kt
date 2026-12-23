// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.paireddraft

import java.io.File

import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import java.nio.file.Files
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * End-to-end coordinator/transport qualification against an in-memory Mac host
 * that speaks the real `PairedDraftHost.handle` JSON envelope contract.
 */
class PairedDraftCoordinatorTest {
    private val project = "E621E1F8-1111-2222-3333-444455556666"
    private val otherProject = "E621E1F8-9999-8888-7777-666655554444"
    private val local = "phone-endpoint-1"
    private val macA = "peer-mac-a"
    private val macB = "peer-mac-b"
    private val notes = "# Meeting\n- Design 2 days x 250 CNY\n".encodeToByteArray()

    @Test
    fun manualContinuationPersistsBeforeSubmitAndReusesStableTaskId() = runBlocking {
        val mac = FakeMacDraftHost(local)
        val gateway = FakeGateway(mac, macA)
        val store = InMemoryStore()
        val coordinator = coordinator(gateway, store, macA)

        coordinator.open()
        val first = coordinator.submitContinuation("notes/job.md", notes, "Quote")
        assertEquals(PairedDraftTaskState.COMPLETED, first.state)
        assertEquals(PairedDraftWire.ownerClientId(local, project), first.ownerClientId)
        assertEquals(1, mac.tasks.size)
        assertEquals(1, mac.submitCount)

        // The durable record and snapshot exist before any network call returns.
        val saved = store.continuations(coordinator.accountDigest).single()
        assertEquals(first.id, saved.taskId)
        assertTrue(store.readContinuationSnapshot(coordinator.accountDigest, saved.taskId)!!.contentEquals(notes))

        // Re-submitting the exact same authorized content reuses the stable ID.
        val second = coordinator.submitContinuation("notes/job.md", notes, "Quote")
        assertEquals(first.id, second.id)
        assertEquals(1, mac.tasks.size)
        assertEquals(2, mac.submitCount) // sent to Mac, which deduplicated by taskID + submissionDigest
        assertTrue(mac.lastSubmitDeduplicated)
    }

    @Test
    fun interruptedSubmitAfterCommitRequeriesWithoutResending() = runBlocking {
        val mac = FakeMacDraftHost(local).apply { failAfterCommitOnce = true }
        val gateway = FakeGateway(mac, macA)
        val store = InMemoryStore()
        val coordinator = coordinator(gateway, store, macA)
        coordinator.open()

        assertFailure(PairedDraftFailure.Disconnected::class) {
            coordinator.submitContinuation("notes/job.md", notes, "Quote")
        }
        assertEquals(1, mac.tasks.size)
        assertEquals(1, mac.submitCount)

        // Process/view restart over the SAME durable store recovers the exact task ID.
        val restarted = coordinator(gateway, InMemoryStore.copyOf(store), macA)
        restarted.open()
        val record = restarted.localContinuations().single()
        val resumed = restarted.resumeContinuation(record)

        assertEquals(record.taskId, resumed.id)
        assertEquals(1, mac.submitCount) // queried by ID; NOT blindly re-submitted
        assertTrue(mac.receivedActions.contains("followup.query"))
        assertEquals(1, mac.tasks.size)
    }

    @Test
    fun interruptedSubmitBeforeCommitResumesWithSameTaskId() = runBlocking {
        val mac = FakeMacDraftHost(local).apply { dropBeforeCommitOnce = true }
        val gateway = FakeGateway(mac, macA)
        val store = InMemoryStore()
        val coordinator = coordinator(gateway, store, macA)
        coordinator.open()

        assertFailure(PairedDraftFailure.Disconnected::class) {
            coordinator.submitContinuation("notes/job.md", notes, "Quote")
        }
        assertEquals(0, mac.tasks.size)
        val record = coordinator.localContinuations().single()
        val resumed = coordinator.resumeContinuation(record)
        assertEquals(record.taskId, resumed.id)
        assertEquals(1, mac.tasks.size)
        assertEquals(2, mac.submitCount)
    }

    @Test
    fun fileStoreSurvivesProcessRestartAndDetectsTamperedSnapshot() = runBlocking {
        val directory = Files.createTempDirectory("paired-draft-test").toFile()
        try {
            val mac = FakeMacDraftHost(local).apply { dropBeforeCommitOnce = true }
            val gateway = FakeGateway(mac, macA)
            val store = FilePairedDraftStore(directory)
            val first = coordinator(gateway, store, macA)
            first.open()
            assertFailure(PairedDraftFailure.Disconnected::class) {
                first.submitContinuation("notes/job.md", notes, "Quote")
            }
            val record = first.localContinuations().single()

            // Fresh store + coordinator instance over the same directory (process restart).
            val reopened = FilePairedDraftStore(directory)
            val second = coordinator(gateway, reopened, macA)
            second.open()
            val restored = second.localContinuations().single()
            assertEquals(record.taskId, restored.taskId)
            assertEquals(record.taskId, second.resumeContinuation(restored).id)
            assertEquals(1, mac.tasks.size)

            // Tampering with the on-disk snapshot is refused by SHA-256 before any wire send.
            val tampered = File(directory, "accounts/${second.accountDigest}/continuations/${record.taskId}.md")
            tampered.writeBytes("tampered".encodeToByteArray())
            val sendsBefore = mac.submitCount
            assertFailure(PairedDraftFailure.SourceChanged::class) {
                second.sendContinuation(restored)
            }
            assertEquals(sendsBefore, mac.submitCount)
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun crossProjectOrCrossOwnerRepliesAreRejectedBeforeSave() = runBlocking {
        val mac = FakeMacDraftHost(local)
        val gateway = FakeGateway(mac, macA)
        val coordinator = coordinator(gateway, InMemoryStore(), macA)
        coordinator.open()
        val task = coordinator.submitContinuation("notes/job.md", notes, "Quote")

        mac.replyProjectOverride = otherProject
        assertFailure(PairedDraftFailure.Invalid::class) { coordinator.receipt(task.id) }

        mac.replyProjectOverride = null
        mac.replyOwnerOverride = PairedDraftWire.ownerClientId("another-phone", project)
        assertFailure(PairedDraftFailure.Invalid::class) { coordinator.receipt(task.id) }

        // A tampered receipt body also fails verification and never reaches project IO.
        mac.replyOwnerOverride = null
        mac.tamperReceiptBody = true
        assertFailure(PairedDraftFailure.Invalid::class) { coordinator.receipt(task.id) }

        // Even a syntactically valid receipt with altered body bytes cannot be saved.
        mac.tamperReceiptBody = false
        val receipt = coordinator.receipt(task.id)
        var saveCalls = 0
        assertFailure(PairedDraftFailure.Invalid::class) {
            coordinator.saveReceiptToProject(
                receipt = receipt.copy(markdown = receipt.markdown + "\nforged"),
                authorized = { true },
                save = { _, _, _, _, _ -> saveCalls += 1; "forged.md" },
            )
        }
        assertEquals(0, saveCalls)
    }

    @Test
    fun proactiveReceiptRequiresKnownLocalRuleProvenance() = runBlocking {
        val mac = FakeMacDraftHost(local)
        val coordinator = coordinator(FakeGateway(mac, macA), InMemoryStore(), macA)
        coordinator.open()
        val task = coordinator.submitContinuation("notes/job.md", notes, "Quote")
        mac.proactiveRuleOverride = UUID.randomUUID().toString().uppercase()
        assertFailure(PairedDraftFailure.Invalid::class) { coordinator.receipt(task.id) }
    }

    @Test
    fun offlineRevocationSurvivesRestartAndFlushesOnlyToPinnedMac() = runBlocking {
        val mac = FakeMacDraftHost(local)
        val gateway = FakeGateway(mac, macA)
        val store = InMemoryStore()
        var clock = 1_797_820_800_000L
        val coordinator = coordinator(gateway, store, macA, now = { clock })
        coordinator.open()

        assertFailure(PairedDraftFailure.ProactiveDisabled::class) {
            coordinator.authorizeProject("notes", 300, clock + 3_600_000, "Android", confirmed = true)
        }
        coordinator.setAutoFollowUpEnabled(true)
        val grant = coordinator.authorizeProject("notes", 300, clock + 3_600_000, "Android", confirmed = true)
        assertFalse(grant.pendingRegistration)
        assertEquals(1, mac.rules.size)

        // Pausing is always allowed; resuming an expired grant is refused locally.
        val paused = coordinator.setRulePaused(grant, paused = true)
        assertTrue(paused.isPaused)
        assertFailure(PairedDraftFailure.UnsafePath::class) {
            coordinator.setRulePaused(grant.copy(expiresAtMillis = clock), paused = false)
        }
        assertTrue(mac.rules.getValue(grant.ruleId).isPaused)
        assertEquals(0, mac.revokeCount)

        // Offline disable persists revocation BEFORE any network attempt.
        mac.online = false
        val pending = coordinator.setAutoFollowUpEnabled(false)
        assertEquals(listOf(grant.ruleId), pending)
        assertTrue(store.authorizations(coordinator.accountDigest).single().pendingRevocation)

        // Re-enabling while offline never auto-resumes the revoked rule.
        coordinator.setAutoFollowUpEnabled(true)
        assertTrue(store.authorizations(coordinator.accountDigest).single().isRevoked)
        assertTrue(store.authorizations(coordinator.accountDigest).single().pendingRevocation)

        // Pairing Mac B never receives Mac A's queued revocation.
        val macBHost = FakeMacDraftHost(local)
        gateway.activePeer = macB
        gateway.activeMac = macBHost
        val coordinatorB = coordinator(gateway, store, macB, now = { clock })
        assertTrue(coordinatorB.flushPendingRevocations().isEmpty())
        assertTrue(macBHost.receivedActions.none { it == "followup.rule.revoke" })

        // Reconnecting to Mac A flushes the exact pinned revocation after restart.
        gateway.activePeer = macA
        gateway.activeMac = mac
        mac.online = true
        val restartedA = coordinator(gateway, store, macA, now = { clock })
        assertEquals(emptyList<String>(), restartedA.flushPendingRevocations())
        assertFalse(store.authorizations(restartedA.accountDigest).single().pendingRevocation)
        assertTrue(mac.rules.getValue(grant.ruleId).isRevoked)
        assertEquals(1, mac.revokeCount)
    }

    @Test
    fun previousComputerGrantBlocksSwitchingUntilExpiredOrRevoked() = runBlocking {
        var clock = 1_797_820_800_000L
        val macAHost = FakeMacDraftHost(local)
        val macBHost = FakeMacDraftHost(local)
        val gateway = FakeGateway(macAHost, macA)
        val store = InMemoryStore()
        val first = coordinator(gateway, store, macA, now = { clock })
        first.open()
        first.setAutoFollowUpEnabled(true)
        first.authorizeProject("notes", 300, clock + 3_600_000, "Android", confirmed = true)

        gateway.activePeer = macB
        gateway.activeMac = macBHost
        val second = coordinator(gateway, store, macB, now = { clock })
        assertFailure(PairedDraftFailure.PreviousComputerActive::class) { second.open() }

        // Once the previous Mac grant expires, switching is allowed.
        clock += 3_600_001L
        second.open()
        assertTrue(store.routes().any { it.remotePeerId == macB })
    }

    @Test
    fun legacyPeerAndUnauthorizedPeerFailBeforeAnyMutation() = runBlocking {
        val legacy = FakeMacDraftHost(local).apply { legacyNoHandler = true }
        val gateway = FakeGateway(legacy, macA)
        val coordinator = coordinator(gateway, InMemoryStore(), macA)
        coordinator.open()
        assertFailure(PairedDraftFailure.OldVersion::class) {
            coordinator.submitContinuation("notes/job.md", notes, "Quote")
        }
        assertTrue(legacy.receivedActions.isEmpty())
        assertEquals(0, legacy.submitCount)

        val noCapability = FakeMacDraftHost(local).apply { capability = "other" }
        gateway.activeMac = noCapability
        val unsupported = coordinator(gateway, InMemoryStore(), macA)
        assertFalse(unsupported.supportsProjectFollowUp())
        assertFailure(PairedDraftFailure.OldVersion::class) {
            unsupported.submitContinuation("notes/job.md", notes, "Quote")
        }
        assertTrue(noCapability.receivedActions.isNotEmpty())
        assertTrue(noCapability.receivedActions.all { it == "support" })
        assertEquals(0, noCapability.submitCount)

        val locked = FakeMacDraftHost(local).apply { granted = false }
        gateway.activeMac = locked
        val denied = coordinator(gateway, InMemoryStore(), macA)
        assertFailure(PairedDraftFailure.Denied::class) {
            denied.submitContinuation("notes/job.md", notes, "Quote")
        }
        assertTrue(locked.receivedActions.isEmpty())

        gateway.paired = false
        assertFailure(PairedDraftFailure.Disconnected::class) { denied.open() }
    }

    @Test
    fun confirmedAndSavedReceiptReturnsProjectFileName() = runBlocking {
        val mac = FakeMacDraftHost(local)
        val coordinator = coordinator(FakeGateway(mac, macA), InMemoryStore(), macA)
        coordinator.open()
        val task = coordinator.submitContinuation("notes/job.md", notes, "Quote", requireConfirmation = true)
        assertTrue(task.requiresConfirmation)
        val confirmed = coordinator.confirmTask(task.id)
        assertEquals(PairedDraftTaskState.COMPLETED, confirmed.state)

        val receipt = coordinator.receipt(task.id)
        var savedId: String? = null
        val name = coordinator.saveReceiptToProject(
            receipt = receipt,
            authorized = { true },
            save = { p, id, digest, body, check ->
                assertEquals(project, p)
                assertEquals(task.id, id)
                assertEquals(PairedDraftWire.sha256Hex(body), digest)
                assertTrue(check())
                savedId = id
                "Floe-quotation-$id.md"
            },
        )
        assertEquals(savedId, task.id)
        assertEquals("Floe-quotation-${task.id}.md", name)
    }

    @Test
    fun pendingDraftSurvivesReopenWithoutReceiptAccessAndRequiresLiveConfirmation() = runBlocking {
        val mac = FakeMacDraftHost(local)
        val gateway = FakeGateway(mac, macA)
        val dir = java.nio.file.Files.createTempDirectory("quote-confirmation-").toFile()
        try {
            val first = coordinator(gateway, FilePairedDraftStore(dir), macA)
            first.open()
            val pending = first.submitContinuation("notes/job.md", notes, "Quote", requireConfirmation = true)
            assertFalse(pending.canSave)
            assertTrue(pending.draftSha256 != null)
            val reopened = coordinator(gateway, FilePairedDraftStore(dir), macA)
            reopened.open()
            assertFailure(PairedDraftFailure.ProjectConfirmationRequired::class) { reopened.receipt(pending.id) }
            assertFalse(mac.receivedActions.contains("followup.receipt"))
            val confirmed = reopened.confirmTask(pending.id)
            assertTrue(confirmed.canSave)
            val receipt = reopened.receipt(pending.id)
            var writes = 0
            suspend fun write(value: PairedDraftReceipt) = reopened.saveReceiptToProject(value, { true }) {
                _, _, _, _, _ -> writes++; "saved.md"
            }
            assertFailure(PairedDraftFailure.ProjectConfirmationRequired::class) {
                write(receipt.copy(confirmedAtMillis = null, requiresConfirmation = true))
            }
            assertFailure(PairedDraftFailure.Invalid::class) { write(receipt.copy(confirmedAtMillis = 1)) }
            mac.granted = false
            assertFailure(PairedDraftFailure.Denied::class) { write(receipt) }
            mac.granted = true
            reopened.cancelTask(pending.id)
            assertFailure(PairedDraftFailure.ProjectConfirmationRequired::class) { write(receipt) }
            assertEquals(0, writes)
        } finally { dir.deleteRecursively() }
    }

    @Test
    fun lateReceiptCannotWriteAfterLosingLocalOwnership() = runBlocking {
        var authorized = true
        var invalidate = false
        val mac = FakeMacDraftHost(local)
        val gateway = FakeGateway(mac, macA) { if (invalidate) authorized = false }
        val coordinator = coordinator(gateway, InMemoryStore(), macA)
        coordinator.open()
        val task = coordinator.submitContinuation("notes/job.md", notes, "Quote")
        val receipt = coordinator.receipt(task.id)
        invalidate = true
        var writes = 0
        assertFailure(PairedDraftFailure.Disconnected::class) {
            coordinator.saveReceiptToProject(receipt, { authorized }) { _, _, _, _, _ ->
                writes++
                "unexpected.md"
            }
        }
        assertEquals(0, writes)
    }

    @Test
    fun controllerDoesNotFetchPendingReceiptOrAnnounceRevocationOnEnable() = runBlocking {
        val mac = FakeMacDraftHost(local)
        val gateway = FakeGateway(mac, macA)
        val store = InMemoryStore()
        val coordinator = coordinator(gateway, store, macA)
        coordinator.open()
        val pending = coordinator.submitContinuation("notes/job.md", notes, "Quote", requireConfirmation = true)
        val controller = PairedDraftController(
            gateway, store, PairedDraftRoute(project, local, macA), "Quote", this,
        )
        controller.refresh()
        var writes = 0
        controller.saveDraft(pending.id, { true }) { _, _, _, _, _ -> writes++; "unexpected.md" }
        assertEquals(0, writes)
        assertFalse(mac.receivedActions.contains("followup.receipt"))
        controller.setAutoEnabled(true)
        assertTrue(controller.state.value.autoEnabled)
        assertNull(controller.state.value.notice)
        assertTrue(controller.loadSources { listOf("first.md") })
        assertTrue(controller.loadSources { listOf("notes/new.md") })
        assertEquals(listOf("notes/new.md"), controller.state.value.sources)
        assertFalse(controller.loadSources { null })
        assertNull(controller.state.value.sources)
    }

    @Test
    fun lostSupportReplyAllowsRetryAndRestoresPollingAfterGrant() = runBlocking {
        val mac = FakeMacDraftHost(local).apply { online = false }
        val gateway = FakeGateway(mac, macA)
        val controller = PairedDraftController(
            gateway, InMemoryStore(), PairedDraftRoute(project, local, macA), "Quote", this,
            pollIntervalMillis = 20,
        )
        suspend fun awaitAvailability(value: PairedDraftAvailability) {
            kotlinx.coroutines.withTimeout(2_000) {
                while (controller.state.value.availability != value) kotlinx.coroutines.delay(5)
            }
        }
        controller.setVisible(true)
        controller.setForeground(true)
        try {
            // 1.11.40 closes the unknown request without an unsupportedVersion reply.
            awaitAvailability(PairedDraftAvailability.SUPPORT_UNCONFIRMED)
            assertEquals(1, gateway.calls)
            mac.online = true
            mac.legacyNoHandler = true
            controller.refresh()
            assertEquals(PairedDraftAvailability.REQUIRES_PEER_UPDATE, controller.state.value.availability)
            mac.legacyNoHandler = false
            mac.granted = false
            controller.refresh()
            assertEquals(PairedDraftAvailability.REQUIRES_HOST_AUTHORIZATION, controller.state.value.availability)
            mac.granted = true
            awaitAvailability(PairedDraftAvailability.READY)
            mac.online = false
            awaitAvailability(PairedDraftAvailability.FAILED)
            mac.online = true
            awaitAvailability(PairedDraftAvailability.READY)
            mac.granted = false
            awaitAvailability(PairedDraftAvailability.REQUIRES_HOST_AUTHORIZATION)
            var read = false
            controller.sendNote("notes/job.md") { _, _, _ -> read = true; notes }
            assertFalse(read)
            assertNull(controller.state.value.sources)
            assertTrue(controller.state.value.tasks.isEmpty())
            assertTrue(mac.receivedActions.all { it == "support" || it == "followup.query" })
            assertEquals(0, mac.submitCount)
        } finally {
            controller.setVisible(false)
        }
    }

    @Test
    fun controllerReconcilesAmbiguousSubmitWithoutBlindWriteRetry() = runBlocking {
        // Case 1: Mac committed before the reply was lost; the post-failure read-only
        // refresh reconciles the task immediately and never sends a second submit.
        val committedMac = FakeMacDraftHost(local).apply { failAfterCommitOnce = true }
        val committedGateway = FakeGateway(committedMac, macA)
        val committed = PairedDraftController(
            gateway = committedGateway, store = InMemoryStore(),
            route = PairedDraftRoute(project, local, macA),
            projectName = "Quote Project", scope = this, pollIntervalMillis = 60_000,
        )
        committed.setForeground(true)
        committed.setVisible(true)
        committed.refresh()
        assertEquals(PairedDraftAvailability.READY, committed.state.value.availability)
        committed.sendNote("notes/job.md") { projectID, path, authorized ->
            assertEquals(project, projectID)
            assertEquals("notes/job.md", path)
            assertTrue(authorized())
            notes
        }
        assertEquals(1, committedMac.submitCount)
        assertEquals(PairedDraftNotice.UnconfirmedSubmit, committed.state.value.notice)
        assertTrue(committed.state.value.outstanding.isEmpty())
        assertEquals(1, committed.state.value.tasks.size)
        committed.setVisible(false)
        committed.setForeground(false)

        // Case 2: request never reached the Mac; it stays outstanding until the user
        // explicitly taps "Check Progress", which reuses the exact persisted task ID.
        val droppedMac = FakeMacDraftHost(local).apply { dropBeforeCommitOnce = true }
        val droppedGateway = FakeGateway(droppedMac, macA)
        val dropped = PairedDraftController(
            gateway = droppedGateway, store = InMemoryStore(),
            route = PairedDraftRoute(project, local, macA),
            projectName = "Quote Project", scope = this, pollIntervalMillis = 60_000,
        )
        dropped.setForeground(true)
        dropped.setVisible(true)
        dropped.refresh()
        dropped.sendNote("notes/job.md") { projectID, path, authorized ->
            assertEquals(project, projectID)
            assertEquals("notes/job.md", path)
            assertTrue(authorized())
            notes
        }
        assertEquals(1, droppedMac.submitCount)
        assertEquals(PairedDraftNotice.UnconfirmedSubmit, dropped.state.value.notice)
        val outstanding = dropped.state.value.outstanding.single()
        dropped.resume(outstanding)
        assertEquals(2, droppedMac.submitCount)
        assertEquals(1, droppedMac.tasks.size)
        assertTrue(droppedMac.tasks.containsKey(outstanding.taskId))
        assertTrue(dropped.state.value.outstanding.isEmpty())
        dropped.setVisible(false)
        dropped.setForeground(false)
    }

    @Test
    fun controllerInvalidationFencesInflightRefresh() = runBlocking {
        val gate = CompletableDeferred<Unit>()
        val mac = FakeMacDraftHost(local)
        val gateway = FakeGateway(mac, macA, beforeReply = { gate.await() })
        val controller = PairedDraftController(
            gateway = gateway, store = InMemoryStore(),
            route = PairedDraftRoute(project, local, macA),
            projectName = "Quote Project", scope = this, pollIntervalMillis = 60_000,
        )
        controller.setForeground(true)
        controller.setVisible(true)
        val job = async { controller.refresh() }
        while (gateway.calls == 0) kotlinx.coroutines.yield()
        controller.invalidate()
        gateway.paired = false
        gate.complete(Unit)
        job.await()
        assertEquals(PairedDraftAvailability.UNPAIRED, controller.state.value.availability)
        assertTrue(controller.state.value.tasks.isEmpty())
        controller.setVisible(false)
        controller.setForeground(false)
    }

    private fun coordinator(
        gateway: FakeGateway,
        store: PairedDraftStore,
        peer: String,
        now: () -> Long = System::currentTimeMillis,
    ): PairedDraftCoordinator {
        val transport = PairedDraftTransport(
            gateway = gateway, peerId = peer, projectId = project, localId = local,
            canRegisterAuto = { store.autoFollowUpEnabled(PairedDraftWire.accountDigest(peer, local, project)) },
        )
        return PairedDraftCoordinator(
            route = PairedDraftRoute(project, local, peer),
            transport = transport, store = store, projectName = "Quote Project", nowMillis = now,
        )
    }

    private suspend fun assertFailure(type: kotlin.reflect.KClass<out Throwable>, block: suspend () -> Unit) {
        try {
            block()
        } catch (failure: Throwable) {
            if (type.isInstance(failure)) return
            throw AssertionError("Expected ${type.simpleName}, got ${failure.javaClass.simpleName}: ${failure.message}", failure)
        }
        fail("Expected ${type.simpleName}")
    }

    private class FakeGateway(
        var activeMac: FakeMacDraftHost,
        var activePeer: String,
        var paired: Boolean = true,
        private val beforeReply: suspend () -> Unit = {},
    ) : PairedDraftGateway {
        @Volatile var calls: Int = 0

        override fun isPaired(peerId: String): Boolean = paired && peerId == activePeer

        override suspend fun requestProjectDraft(peerId: String, payload: ByteArray): ByteArray {
            if (!isPaired(peerId)) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
            calls += 1
            beforeReply()
            if (!isPaired(peerId)) throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
            return activeMac.handle("phone-endpoint-1", payload)
        }
    }

    /** In-memory equivalent of Mac `PairedDraftHost.handle` + `BridgeProjectFollowUpEngine`. */
    private class FakeMacDraftHost(
        private val phonePeerId: String,
        var granted: Boolean = true,
        var online: Boolean = true,
        var legacyNoHandler: Boolean = false,
        var capability: String = PairedDraftWire.CAPABILITY,
    ) {
        data class Stored(val task: PairedDraftTask, val submissionDigest: String, val markdown: String)

        val tasks = LinkedHashMap<String, Stored>()
        val rules = LinkedHashMap<String, PairedDraftRule>()
        val receivedActions = mutableListOf<String>()
        var submitCount = 0
        var revokeCount = 0
        var lastSubmitDeduplicated = false
        var failAfterCommitOnce = false
        var dropBeforeCommitOnce = false
        var replyProjectOverride: String? = null
        var replyOwnerOverride: String? = null
        var tamperReceiptBody = false
        var proactiveRuleOverride: String? = null
        private var clock = 1_797_820_800_000L

        fun handle(peer: String, bytes: ByteArray): ByteArray {
            if (legacyNoHandler) throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
            if (!online) throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
            if (!granted || peer != phonePeerId) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
            val envelope = JSONObject(bytes.decodeToString())
            check(envelope.getInt("version") == 1)
            val project = envelope.getString("projectID")
            check(PairedDraftWire.canonicalUuid(project) == project)
            val input = envelope.getJSONObject("input")
            val action = envelope.getString("action")
            receivedActions += action
            val client = PairedDraftWire.ownerClientId(peer, project)
            val owner = replyOwnerOverride ?: client
            val scopedProject = replyProjectOverride ?: project

            val reply = when (action) {
                "support" -> JSONObject().put("capability", capability)
                "followup.submit" -> {
                    submitCount += 1
                    val taskId = input.getString("taskID")
                    val markdown = input.getString("markdown")
                    val sourceSha = PairedDraftWire.sha256Hex(markdown.encodeToByteArray())
                    check(sourceSha == input.getString("sourceSHA256"))
                    val requireConfirm = input.getBoolean("requireConfirmation")
                    val canonical = JSONObject()
                        .put("version", 1).put("taskID", taskId)
                        .put("projectID", project).put("workspaceID", project)
                        .put("action", "quoteDraft").put("sourcePath", input.getString("sourcePath"))
                        .put("sourceSHA256", sourceSha).put("title", input.getString("title"))
                        .put("requireConfirmation", requireConfirm)
                    val digest = PairedDraftWire.sha256Hex(PairedDraftWire.canonicalJson(canonical).encodeToByteArray())
                    val existing = tasks[taskId]
                    if (existing != null) {
                        check(existing.submissionDigest == digest)
                        lastSubmitDeduplicated = true
                        taskPayload(existing.task, deduplicated = true)
                    } else {
                        if (dropBeforeCommitOnce) {
                            dropBeforeCommitOnce = false
                            throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
                        }
                        clock += 1_000
                        val draft = "# Quote Draft\n\n| Item | Amount |\n| --- | ---: |\n| Design | 500 |\n"
                        val task = PairedDraftTask(
                            id = taskId, projectId = project, workspaceId = project, ownerClientId = client,
                            source = PairedDraftTaskSource(), sourcePath = input.getString("sourcePath"),
                            sourceSha256 = sourceSha, title = input.getString("title"),
                            state = if (requireConfirm) PairedDraftTaskState.PENDING_CONFIRMATION else PairedDraftTaskState.COMPLETED,
                            createdAtMillis = clock, updatedAtMillis = clock,
                            confirmedAtMillis = if (requireConfirm) null else clock,
                            draftRelativePath = PairedDraftWire.draftPath(taskId),
                            receiptRelativePath = PairedDraftWire.receiptPath(taskId),
                            draftSha256 = PairedDraftWire.sha256Hex(draft.encodeToByteArray()),
                        )
                        tasks[taskId] = Stored(task, digest, draft)
                        if (failAfterCommitOnce) {
                            failAfterCommitOnce = false
                            throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
                        }
                        taskPayload(task, deduplicated = false)
                    }
                }
                "followup.query" -> {
                    val filterId = PairedDraftWire.optionalString(input, "taskID")
                    val proactiveOnly = PairedDraftWire.optionalBoolean(input, "proactiveOnly") == true
                    val rows = tasks.values.filter {
                        (filterId == null || it.task.id == filterId) &&
                            (!proactiveOnly || it.task.source.isProactive)
                    }.map { taskPayload(it.task, deduplicated = false) }
                    JSONObject().put("tasks", JSONArray(rows))
                }
                "followup.confirm" -> {
                    val id = input.getString("taskID")
                    val stored = tasks.getValue(id)
                    val updated = stored.task.copy(
                        state = PairedDraftTaskState.COMPLETED, confirmedAtMillis = clock,
                        updatedAtMillis = clock,
                    )
                    tasks[id] = stored.copy(task = updated)
                    taskPayload(updated, deduplicated = false)
                }
                "followup.cancel" -> {
                    val id = input.getString("taskID")
                    val stored = tasks.getValue(id)
                    val updated = stored.task.copy(state = PairedDraftTaskState.CANCELLED, updatedAtMillis = clock)
                    tasks[id] = stored.copy(task = updated)
                    taskPayload(updated, deduplicated = false)
                }
                "followup.receipt" -> {
                    val id = input.getString("taskID")
                    val stored = tasks.getValue(id)
                    val body = if (tamperReceiptBody) stored.markdown + "\ntampered" else stored.markdown
                    JSONObject()
                        .put("taskID", id)
                        .put("projectID", scopedProject)
                        .put("workspaceID", scopedProject)
                        .put("ownerClientID", owner)
                        .put("action", "quoteDraft")
                        .put(
                            "source",
                            if (proactiveRuleOverride != null) {
                                JSONObject().put("kind", "proactive").put("ruleID", proactiveRuleOverride).put("ruleVersion", 1)
                            } else {
                                JSONObject().put("kind", "continuation")
                            },
                        )
                        .put("sourcePath", stored.task.sourcePath)
                        .put("sourceSHA256", stored.task.sourceSha256)
                        .put("draftRelativePath", PairedDraftWire.draftPath(id))
                        .put("draftSHA256", stored.task.draftSha256!!)
                        .put("title", stored.task.title)
                        .put("lineItems", JSONArray().put(JSONObject().put("item", "Design").put("amount", "500")))
                        .put("totalAmount", "500")
                        .put("notes", JSONArray())
                        .put("requiresConfirmation", stored.task.requiresConfirmation)
                        .put("confirmedAt", stored.task.confirmedAtMillis ?: JSONObject.NULL)
                        .put("createdAt", stored.task.createdAtMillis)
                        .put("sentExternally", false)
                        .put("executedCommand", false)
                        .put("markdown", body)
                }
                "followup.rule.save" -> {
                    val id = input.getString("ruleID")
                    val version = input.getLong("ruleVersion")
                    val previous = rules[id]
                    check(previous == null || version > previous.version)
                    val rule = PairedDraftRule(
                        id = id, version = version, projectId = project, workspaceId = project,
                        ownerClientId = client, ownerLabel = input.getString("ownerLabel"),
                        watchPath = input.getString("watchPath"),
                        intervalSeconds = input.getLong("intervalSeconds"),
                        expiresAtMillis = input.getLong("expiresAt"),
                        isPaused = input.getBoolean("isPaused"), isRevoked = false,
                        createdAtMillis = previous?.createdAtMillis ?: clock, updatedAtMillis = clock,
                    )
                    rules[id] = rule
                    rulePayload(rule)
                }
                "followup.rule.pause" -> {
                    val id = input.getString("ruleID")
                    val rule = rules.getValue(id)
                    val updated = rule.copy(
                        version = input.getLong("ruleVersion"),
                        isPaused = input.getBoolean("isPaused"), updatedAtMillis = clock,
                    )
                    rules[id] = updated
                    rulePayload(updated)
                }
                "followup.rule.list" -> {
                    JSONObject().put("rules", JSONArray(rules.values.map(::rulePayload)))
                }
                "followup.rule.revoke" -> {
                    revokeCount += 1
                    val id = input.getString("ruleID")
                    rules[id]?.let { rules[id] = it.copy(isRevoked = true, isPaused = true, version = it.version + 1) }
                    JSONObject().put("ruleID", id).put("revoked", true)
                }
                else -> throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
            }
            return reply.toString().encodeToByteArray()
        }

        private fun taskPayload(task: PairedDraftTask, deduplicated: Boolean) = JSONObject()
            .put("taskID", task.id)
            .put("projectID", replyProjectOverride ?: task.projectId)
            .put("workspaceID", replyProjectOverride ?: task.workspaceId)
            .put("ownerClientID", replyOwnerOverride ?: task.ownerClientId)
            .put("action", "quoteDraft")
            .put("source", JSONObject().put("kind", "continuation"))
            .put("sourcePath", task.sourcePath)
            .put("sourceSHA256", task.sourceSha256)
            .put("title", task.title)
            .put("state", task.state.wire)
            .put("createdAt", task.createdAtMillis)
            .put("updatedAt", task.updatedAtMillis)
            .put("confirmedAt", task.confirmedAtMillis ?: JSONObject.NULL)
            .put("draftRelativePath", task.draftRelativePath)
            .put("receiptRelativePath", task.receiptRelativePath)
            .put("draftSHA256", task.draftSha256)
            .put("requiresConfirmation", task.requiresConfirmation)
            .put("deduplicated", deduplicated)

        private fun rulePayload(rule: PairedDraftRule) = JSONObject()
            .put("ruleID", rule.id)
            .put("ruleVersion", rule.version)
            .put("projectID", rule.projectId)
            .put("workspaceID", rule.workspaceId)
            .put("ownerClientID", rule.ownerClientId)
            .put("ownerLabel", rule.ownerLabel)
            .put("action", "quoteDraft")
            .put("watchPath", rule.watchPath)
            .put("intervalSeconds", rule.intervalSeconds)
            .put("expiresAt", rule.expiresAtMillis)
            .put("isPaused", rule.isPaused)
            .put("isRevoked", rule.isRevoked)
            .put("createdAt", rule.createdAtMillis)
            .put("updatedAt", rule.updatedAtMillis)
            .put("seenCount", 0)
    }

    private class InMemoryStore : PairedDraftStore {
        private val routes = mutableListOf<PairedDraftRoute>()
        private val auto = mutableMapOf<String, Boolean>()
        private val rules = mutableMapOf<String, List<PairedDraftAuthorization>>()
        private val continuations = mutableMapOf<String, List<ContinuationSubmissionRecord>>()
        private val snapshots = mutableMapOf<Pair<String, String>, ByteArray>()

        override fun routes(): List<PairedDraftRoute> = routes.toList()
        override fun addRoute(route: PairedDraftRoute) {
            if (route !in routes) routes += route
        }
        override fun autoFollowUpEnabled(accountDigest: String): Boolean = auto[accountDigest] == true
        override fun setAutoFollowUpEnabled(accountDigest: String, enabled: Boolean) {
            auto[accountDigest] = enabled
        }
        override fun authorizations(accountDigest: String): List<PairedDraftAuthorization> = rules[accountDigest].orEmpty()
        override fun saveAuthorizations(accountDigest: String, records: List<PairedDraftAuthorization>) {
            rules[accountDigest] = records
        }
        override fun continuations(accountDigest: String): List<ContinuationSubmissionRecord> = continuations[accountDigest].orEmpty()
        override fun saveContinuations(accountDigest: String, records: List<ContinuationSubmissionRecord>) {
            continuations[accountDigest] = records
        }
        override fun writeContinuationSnapshot(accountDigest: String, taskId: String, bytes: ByteArray) {
            snapshots[accountDigest to taskId] = bytes.copyOf()
        }
        override fun readContinuationSnapshot(accountDigest: String, taskId: String): ByteArray? =
            snapshots[accountDigest to taskId]?.copyOf()

        companion object {
            fun copyOf(source: InMemoryStore) = InMemoryStore().also { target ->
                source.routes.forEach { target.addRoute(it) }
                target.auto.putAll(source.auto)
                target.rules.putAll(source.rules)
                target.continuations.putAll(source.continuations)
                source.snapshots.forEach { (key, value) -> target.snapshots[key] = value.copyOf() }
            }
        }
    }
}
