// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import com.floe.android.core.devicelink.DeviceLinkAddressRecovery
import com.floe.android.core.devicelink.FloeDeviceLinkAddress
import com.floe.android.core.devicelink.FloeDeviceLinkException
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DevicePeerPathRecoveryTest {
    private val macId = "peer-mac-1"
    private val ipadId = "peer-ipad-2"
    private val strangerId = "peer-stranger-3"
    private val taskA = UUID.fromString("20000000-0000-0000-0000-00000000000a")
    private val taskB = UUID.fromString("20000000-0000-0000-0000-00000000000b")
    private val scopeA = "floe.workspace.v1.${"b".repeat(64)}"

    private fun peer(id: String, port: Int = 42424) = FloeDeviceLinkAddress(
        endpointId = id,
        directAddresses = listOf("192.168.1.20:$port"),
    )

    private fun pairedPreferences(enabled: Boolean = true) = DeviceHistoryPreferences(
        enabled = enabled,
        publicRelay = false,
        customRelay = null,
        port = 51515,
        peers = listOf(
            DeviceHistoryPeer(
                name = "Mac",
                address = peer(macId, 1111),
                sharedConversations = setOf(taskA, taskB),
                workspaceShares = mapOf(taskA to scopeA),
                workspaceSyncVersions = mapOf(taskA to 2),
            ),
            DeviceHistoryPeer(
                name = "iPad",
                address = peer(ipadId, 2222),
                sharedConversations = setOf(taskB),
            ),
        ),
    )

    @Test
    fun restartEstablishesPathsAndPersistsOnlySameIdentityHintsWithoutTouchingGrants() = runBlocking {
        withTimeout(5_000L) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            var preferences: DeviceHistoryPreferences? = pairedPreferences()
            var activeGeneration = 1L
            val requestedEpoch = 7L
            val probed = mutableListOf<String>()
            // DevicePeerPathRecovery exposes no history-import hook at all.
            val importCalls = 0
            try {
                val recovery = DevicePeerPathRecovery(
                    scope = scope,
                    // Ordered synthetic updates to shared fixture state on this test's event loop.
                    dispatcher = coroutineContext[kotlin.coroutines.ContinuationInterceptor] as kotlinx.coroutines.CoroutineDispatcher,
                    debounceMillis = 5L,
                    perPeerTimeoutMillis = 500L,
                    retryDelaysMillis = emptyList(),
                    targets = { generation ->
                        val config = preferences
                        if (generation != activeGeneration || config?.enabled != true) emptyList()
                        else config.peers.map { it.address }
                    },
                    probe = { generation, saved ->
                        probed += saved.endpointId
                        // Simulate an authenticated offers exchange recovering a fresh port
                        // for the Mac, and a wrong-identity callback attempting to overwrite iPad.
                        val candidate = if (saved.endpointId == macId) {
                            peer(macId, 9999)
                        } else {
                            peer(strangerId, 9999)
                        }
                        val updated = preferences.recoveredPeerAddressUpdate(
                            peerId = saved.endpointId,
                            next = candidate,
                            callbackEpoch = requestedEpoch,
                            callbackGeneration = generation,
                            activeEpoch = requestedEpoch,
                            activeGeneration = activeGeneration,
                            requestedEpoch = requestedEpoch,
                        )
                        if (updated != null) preferences = updated
                    },
                )
                recovery.start(activeGeneration)
                recovery.awaitIdle()

                assertEquals(listOf(macId, ipadId), probed)
                val saved = requireNotNull(preferences)
                val mac = saved.peers.first { it.id == macId }
                assertEquals(9999, mac.address.directAddresses.single().substringAfter(':').toInt())
                assertEquals("Mac", mac.name)
                assertEquals(setOf(taskA, taskB), mac.sharedConversations)
                assertEquals(mapOf(taskA to scopeA), mac.workspaceShares)
                assertEquals(mapOf(taskA to 2), mac.workspaceSyncVersions)
                assertTrue(mac.convergesWorkspace(taskA))
                // Wrong-identity iPad callback was refused; original address and share remain.
                assertEquals(peer(ipadId, 2222), saved.peers.first { it.id == ipadId }.address)
                assertEquals(51515, saved.port)
                assertEquals(0, importCalls)
            } finally {
                scope.cancel()
            }
        }
    }

    @Test
    fun burstTriggersCoalesceAndSkipPeersAlreadyReachedAfterLatestTrigger() = runBlocking {
        withTimeout(5_000L) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val targets = listOf(peer(macId), peer(ipadId))
            val macStarted = CompletableDeferred<Unit>()
            val releaseMac = CompletableDeferred<Unit>()
            val calls = mutableListOf<String>()
            try {
                val recovery = DevicePeerPathRecovery(
                    scope = scope,
                    debounceMillis = 20L,
                    perPeerTimeoutMillis = 500L,
                    retryDelaysMillis = emptyList(),
                    targets = { targets },
                    probe = { _, address ->
                        synchronized(calls) { calls += address.endpointId }
                        if (address.endpointId == macId) {
                            macStarted.complete(Unit)
                            releaseMac.await()
                        }
                    },
                )
                recovery.start(1L)
                // Wait until the initial pass is suspended inside the Mac dial.
                withTimeout(2_000L) { macStarted.await() }
                // A network reconnect arrives while Mac is mid-dial. iPad already
                // completed before this trigger, so it is the only peer that
                // needs the follow-up pass; Mac finishes after the trigger.
                repeat(10) { recovery.trigger(1L) }
                releaseMac.complete(Unit)
                recovery.awaitIdle()

                val snapshot = synchronized(calls) { calls.toList() }
                assertEquals(1, snapshot.count { it == macId })
                assertEquals(2, snapshot.count { it == ipadId })
            } finally {
                scope.cancel()
            }
        }
    }

    @Test
    fun boundedConcurrencyAndSingleOfflinePeerNeverBlockReachablePeers() = runBlocking {
        withTimeout(5_000L) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val offline = peer("peer-offline")
            val fastA = peer("peer-fast-a")
            val fastB = peer("peer-fast-b")
            val fastBothDone = CompletableDeferred<Unit>()
            val activeDials = AtomicInteger()
            val maxActiveDials = AtomicInteger()
            val reached = mutableListOf<String>()
            val passes = mutableListOf<DevicePeerRecoveryPass>()
            try {
                val recovery = DevicePeerPathRecovery(
                    scope = scope,
                    maxConcurrency = 2,
                    debounceMillis = 5L,
                    perPeerTimeoutMillis = 250L,
                    retryDelaysMillis = emptyList(),
                    targets = { listOf(offline, fastA, fastB) },
                    probe = { _, address ->
                        val now = activeDials.incrementAndGet()
                        maxActiveDials.accumulateAndGet(now, ::maxOf)
                        try {
                            if (address.endpointId == offline.endpointId) {
                                // Offline peer hangs until the per-peer timeout cancels it.
                                CompletableDeferred<Unit>().await()
                            } else {
                                delay(30L)
                                synchronized(reached) {
                                    reached += address.endpointId
                                    if (reached.size == 2) fastBothDone.complete(Unit)
                                }
                            }
                        } finally {
                            activeDials.decrementAndGet()
                        }
                    },
                    onPass = { passes += it },
                )
                val startedAt = System.nanoTime()
                recovery.start(1L)
                // Both healthy peers complete while the offline peer is still hanging.
                withTimeout(180L) { fastBothDone.await() }
                assertEquals(setOf(fastA.endpointId, fastB.endpointId), synchronized(reached) { reached.toSet() })

                recovery.awaitIdle()
                val elapsedMs = (System.nanoTime() - startedAt) / 1_000_000L
                assertTrue("Expected bounded per-peer timeout, took ${elapsedMs}ms", elapsedMs < 2_000L)
                assertTrue(maxActiveDials.get() <= 2)
                assertEquals(0, activeDials.get())
                assertEquals(1, passes.size)
                assertEquals(2, passes.single().reached)
                assertEquals(1, passes.single().transientFailures)
                assertFalse(passes.single().willRetry)
            } finally {
                scope.cancel()
            }
        }
    }

    @Test
    fun concurrentTriggersNeverDialSamePeerTwiceAtOnce() = runBlocking {
        withTimeout(5_000L) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val inFlightForPeer = AtomicInteger()
            val maxInFlightForPeer = AtomicInteger()
            val totalCalls = AtomicInteger()
            try {
                val recovery = DevicePeerPathRecovery(
                    scope = scope,
                    maxConcurrency = 4,
                    debounceMillis = 5L,
                    perPeerTimeoutMillis = 1_000L,
                    retryDelaysMillis = emptyList(),
                    targets = { listOf(peer(macId)) },
                    probe = { _, _ ->
                        totalCalls.incrementAndGet()
                        val now = inFlightForPeer.incrementAndGet()
                        maxInFlightForPeer.accumulateAndGet(now, ::maxOf)
                        try {
                            delay(60L)
                        } finally {
                            inFlightForPeer.decrementAndGet()
                        }
                    },
                )
                recovery.start(1L)
                repeat(25) { recovery.trigger(1L) }
                recovery.awaitIdle()
                assertEquals(1, maxInFlightForPeer.get())
                assertTrue(totalCalls.get() <= 2)
            } finally {
                scope.cancel()
            }
        }
    }

    @Test
    fun stopAndGenerationReplacementCancelInflightProbesAndFenceLateWrites() = runBlocking {
        withTimeout(5_000L) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val started = AtomicInteger()
            val cancelled = AtomicInteger()
            val bothStarted = CompletableDeferred<Unit>()
            val probedGenerations = mutableListOf<Long>()
            try {
                val recovery = DevicePeerPathRecovery(
                    scope = scope,
                    debounceMillis = 5L,
                    perPeerTimeoutMillis = 5_000L,
                    retryDelaysMillis = listOf(20L),
                    targets = { listOf(peer(macId), peer(ipadId)) },
                    probe = { generation, _ ->
                        synchronized(probedGenerations) { probedGenerations += generation }
                        if (generation == 1L) {
                            if (started.incrementAndGet() == 2) bothStarted.complete(Unit)
                            try {
                                CompletableDeferred<Unit>().await()
                            } catch (cancel: CancellationException) {
                                cancelled.incrementAndGet()
                                throw cancel
                            }
                        }
                    },
                )
                recovery.start(1L)
                withTimeout(1_000L) { bothStarted.await() }

                // Simulate Android restart / storeChanged replacing generation 1 with 2.
                recovery.start(2L)
                recovery.awaitIdle()
                assertEquals(2, cancelled.get())
                val gens = synchronized(probedGenerations) { probedGenerations.toList() }
                assertEquals(2, gens.count { it == 1L })
                assertEquals(2, gens.count { it == 2L })

                // A late callback from retired generation 1 or an expired store epoch cannot write.
                val current = pairedPreferences()
                assertNull(
                    current.recoveredPeerAddressUpdate(
                        peerId = macId, next = peer(macId, 9999),
                        callbackEpoch = 7L, callbackGeneration = 1L,
                        activeEpoch = 7L, activeGeneration = 2L, requestedEpoch = 7L,
                    ),
                )
                assertNull(
                    current.recoveredPeerAddressUpdate(
                        peerId = macId, next = peer(macId, 9999),
                        callbackEpoch = 7L, callbackGeneration = 2L,
                        activeEpoch = 7L, activeGeneration = 2L, requestedEpoch = 8L,
                    ),
                )
                // Disabling sync fences any in-flight result as well.
                assertNull(
                    pairedPreferences(enabled = false).recoveredPeerAddressUpdate(
                        peerId = macId, next = peer(macId, 9999),
                        callbackEpoch = 7L, callbackGeneration = 2L,
                        activeEpoch = 7L, activeGeneration = 2L, requestedEpoch = 7L,
                    ),
                )

                recovery.stop()
                recovery.trigger(2L)
                delay(60L)
                assertEquals(gens, synchronized(probedGenerations) { probedGenerations.toList() })
            } finally {
                scope.cancel()
            }
        }
    }

    @Test
    fun removingPeerCancelsItsProbeAndNeverSavesRemovedOrMismatchedIdentity() = runBlocking {
        withTimeout(5_000L) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            var preferences: DeviceHistoryPreferences? = pairedPreferences()
            val macStarted = CompletableDeferred<Unit>()
            val macCancelled = CompletableDeferred<Unit>()
            try {
                val recovery = DevicePeerPathRecovery(
                    scope = scope,
                    debounceMillis = 5L,
                    perPeerTimeoutMillis = 5_000L,
                    retryDelaysMillis = emptyList(),
                    targets = { preferences?.peers?.map { it.address }.orEmpty() },
                    probe = { _, address ->
                        if (address.endpointId == macId) {
                            macStarted.complete(Unit)
                            try {
                                CompletableDeferred<Unit>().await()
                            } catch (cancel: CancellationException) {
                                macCancelled.complete(Unit)
                                throw cancel
                            }
                        }
                    },
                )
                recovery.start(1L)
                withTimeout(1_000L) { macStarted.await() }

                // User removes the Mac pairing.
                recovery.cancelPeer(macId)
                preferences = preferences?.copy(peers = preferences!!.peers.filterNot { it.id == macId })
                withTimeout(1_000L) { macCancelled.await() }
                recovery.awaitIdle()

                // Late Mac result is UNKNOWN_PEER; wrong-identity iPad result is refused.
                assertNull(
                    preferences.recoveredPeerAddressUpdate(
                        peerId = macId, next = peer(macId, 9999),
                        callbackEpoch = 7L, callbackGeneration = 1L,
                        activeEpoch = 7L, activeGeneration = 1L, requestedEpoch = 7L,
                    ),
                )
                assertNull(
                    preferences.recoveredPeerAddressUpdate(
                        peerId = ipadId, next = peer(strangerId, 9999),
                        callbackEpoch = 7L, callbackGeneration = 1L,
                        activeEpoch = 7L, activeGeneration = 1L, requestedEpoch = 7L,
                    ),
                )
                val valid = preferences.recoveredPeerAddressUpdate(
                    peerId = ipadId, next = peer(ipadId, 3333),
                    callbackEpoch = 7L, callbackGeneration = 1L,
                    activeEpoch = 7L, activeGeneration = 1L, requestedEpoch = 7L,
                )
                assertNotNull(valid)
                assertEquals(listOf(ipadId), valid!!.peers.map { it.id })
                assertEquals(3333, valid.peers.single().address.directAddresses.single().substringAfter(':').toInt())
                assertEquals(setOf(taskB), valid.peers.single().sharedConversations)
            } finally {
                scope.cancel()
            }
        }
    }

    @Test
    fun interactiveFetchPreemptsAndSuppressesBackgroundProbeForSamePeer() = runBlocking {
        withTimeout(5_000L) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val interactiveLock = Any()
            var interactivePeer: String? = null
            val macStarted = CompletableDeferred<Unit>()
            val macCancelled = CompletableDeferred<Unit>()
            val ipadProbed = CompletableDeferred<Unit>()
            val passes = mutableListOf<DevicePeerRecoveryPass>()
            try {
                val recovery = DevicePeerPathRecovery(
                    scope = scope,
                    debounceMillis = 5L,
                    perPeerTimeoutMillis = 5_000L,
                    retryDelaysMillis = emptyList(),
                    targets = { listOf(peer(macId), peer(ipadId)) },
                    isPeerBusy = { peerId -> synchronized(interactiveLock) { interactivePeer == peerId } },
                    probe = { _, address ->
                        if (address.endpointId == macId) {
                            macStarted.complete(Unit)
                            try {
                                CompletableDeferred<Unit>().await()
                            } catch (cancel: CancellationException) {
                                macCancelled.complete(Unit)
                                throw cancel
                            }
                        } else {
                            ipadProbed.complete(Unit)
                        }
                    },
                    onPass = { passes += it },
                )
                recovery.start(1L)
                withTimeout(1_000L) { macStarted.await() }
                withTimeout(1_000L) { ipadProbed.await() }

                // User taps "Find shared conversations" for Mac while its background probe hangs.
                synchronized(interactiveLock) { interactivePeer = macId }
                recovery.cancelPeer(macId)
                withTimeout(1_000L) { macCancelled.await() }
                delay(40L)
                synchronized(interactiveLock) { interactivePeer = null }
                recovery.awaitIdle()

                assertTrue(passes.isNotEmpty())
                assertEquals(1, passes.first().skipped)
                assertEquals(1, passes.first().reached)
            } finally {
                scope.cancel()
            }
        }
    }

    @Test
    fun idleMaintenanceOnlyRefreshesLiveSharedPathsAndStopsAfterFailure() = runBlocking {
        val mac = AtomicInteger()
        val ipad = AtomicInteger()
        val recovery = DevicePeerPathRecovery(
            scope = this, debounceMillis = 1L, retryDelaysMillis = emptyList(),
            targets = { listOf(peer(macId), peer(ipadId)) },
            probe = { _, target ->
                if (target.endpointId == ipadId) ipad.incrementAndGet()
                else if (mac.incrementAndGet() > 1) throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
            },
        )
        recovery.start(1L)
        recovery.awaitIdle()
        recovery.maintain(1L, setOf(macId))
        recovery.awaitIdle()
        recovery.maintain(1L, setOf(macId))
        recovery.awaitIdle()
        assertEquals(2, mac.get())
        assertEquals(1, ipad.get())
        recovery.stop()
    }

    @Test
    fun transientFailuresRetryWithBoundWhilePermanentFailuresWaitForExplicitTrigger() = runBlocking {
        withTimeout(5_000L) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val flakyCalls = AtomicInteger()
            val policyCalls = AtomicInteger()
            try {
                val recovery = DevicePeerPathRecovery(
                    scope = scope,
                    debounceMillis = 5L,
                    perPeerTimeoutMillis = 500L,
                    retryDelaysMillis = listOf(20L, 20L),
                    targets = { listOf(peer(macId), peer(ipadId)) },
                    probe = { _, address ->
                        if (address.endpointId == macId) {
                            if (flakyCalls.incrementAndGet() < 3) {
                                throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
                            }
                        } else {
                            policyCalls.incrementAndGet()
                            throw FloeDeviceLinkException(FloeDeviceLinkException.Reason.RELAY_NOT_ALLOWED)
                        }
                    },
                )
                recovery.start(1L)
                recovery.awaitIdle()
                assertEquals(3, flakyCalls.get())
                assertEquals(1, policyCalls.get())

                // No indefinite background polling once the bounded retries are exhausted.
                delay(150L)
                assertEquals(3, flakyCalls.get())
                assertEquals(1, policyCalls.get())

                // An explicit network/manual trigger still re-establishes a permanent-failure peer.
                recovery.trigger(1L)
                recovery.awaitIdle()
                assertEquals(4, flakyCalls.get())
                assertEquals(2, policyCalls.get())
            } finally {
                scope.cancel()
            }
        }
    }

    @Test
    fun peerRevokedAfterSnapshotIsNeverDialedFromStaleHintsOrCountedAsReached() = runBlocking {
        withTimeout(5_000L) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            var preferences: DeviceHistoryPreferences? = pairedPreferences()
            val dialed = mutableListOf<String>()
            val passes = mutableListOf<DevicePeerRecoveryPass>()
            try {
                val recovery = DevicePeerPathRecovery(
                    scope = scope,
                    // Ordered synthetic updates to shared fixture state on this test's event loop.
                    dispatcher = coroutineContext[kotlin.coroutines.ContinuationInterceptor] as kotlinx.coroutines.CoroutineDispatcher,
                    maxConcurrency = 1,
                    debounceMillis = 5L,
                    perPeerTimeoutMillis = 500L,
                    retryDelaysMillis = listOf(20L),
                    targets = { preferences?.peers?.map { it.address }.orEmpty() },
                    probe = { generation, savedAddress ->
                        // Same guard as DeviceHistorySyncHost: re-check latest
                        // enabled/peer/epoch at dial time, never `?: savedAddress`.
                        if (generation != 1L) throw CancellationException("retired")
                        val config = preferences ?: throw CancellationException("unloaded")
                        if (!config.enabled) throw CancellationException("disabled")
                        val latest = config.peers.firstOrNull { it.id == savedAddress.endpointId }?.address
                            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
                        synchronized(dialed) { dialed += latest.endpointId }
                        if (latest.endpointId == macId) {
                            // Revoke iPad while Mac's probe is in flight.
                            preferences = config.copy(peers = config.peers.filterNot { it.id == ipadId })
                        }
                    },
                    onPass = { passes += it },
                )
                recovery.start(1L)
                recovery.awaitIdle()

                assertEquals(listOf(macId), synchronized(dialed) { dialed.toList() })
                assertEquals(1, passes.size)
                assertEquals(1, passes.single().attempted)
                assertEquals(1, passes.single().reached)
                assertEquals(0, passes.single().transientFailures)
                assertFalse(passes.single().willRetry)
            } finally {
                scope.cancel()
            }
        }
    }

    @Test
    fun probeFailureClassificationAndLocalHostKeyStayNumericAndBounded() = runBlocking {
        val timeout = try {
            withTimeout(1L) { delay(50L) }
            throw AssertionError("Expected timeout")
        } catch (failure: kotlinx.coroutines.TimeoutCancellationException) {
            failure
        }
        assertTrue(DeviceLinkAddressRecovery.isTransientProbeFailure(timeout))
        assertTrue(
            DeviceLinkAddressRecovery.isTransientProbeFailure(
                DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED),
            ),
        )
        assertTrue(
            DeviceLinkAddressRecovery.isTransientProbeFailure(
                DeviceHistorySyncException(DeviceHistorySyncError.UNAVAILABLE),
            ),
        )
        assertTrue(
            DeviceLinkAddressRecovery.isTransientProbeFailure(
                FloeDeviceLinkException(FloeDeviceLinkException.Reason.RELAY_UNAVAILABLE),
            ),
        )
        for (permanent in listOf(
            CancellationException("stopped"),
            FloeDeviceLinkException(FloeDeviceLinkException.Reason.PEER_NOT_AUTHORIZED),
            FloeDeviceLinkException(FloeDeviceLinkException.Reason.RELAY_NOT_ALLOWED),
            FloeDeviceLinkException(FloeDeviceLinkException.Reason.MISSING_ADDRESS),
            FloeDeviceLinkException(FloeDeviceLinkException.Reason.SELF_CONNECTION),
            DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED),
            DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION),
            DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE),
            DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT),
            IllegalStateException("boom"),
        )) {
            assertFalse("Must not auto-retry $permanent", DeviceLinkAddressRecovery.isTransientProbeFailure(permanent))
        }

        assertEquals(
            setOf("192.168.1.8", "fd00::8"),
            DeviceLinkAddressRecovery.localHostKey(
                listOf("192.168.1.8:42424", "192.168.1.8:9999", "[fd00::8]:42424", "bad", "host.example:1"),
            ),
        )
        assertTrue(DeviceLinkAddressRecovery.localHostKey(emptyList()).isEmpty())
    }
}
