// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import com.floe.android.core.devicelink.DeviceLinkAddressRecovery
import com.floe.android.core.devicelink.FloeDeviceLink
import com.floe.android.core.devicelink.FloeDeviceLinkAddress
import com.floe.android.core.devicelink.FloeDeviceLinkException
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class DeviceSyncRecoveryTest {
    private val peerId = "peer-endpoint-1"
    private val otherPeerId = "peer-endpoint-2"
    private val taskA = UUID.fromString("10000000-0000-0000-0000-00000000000a")
    private val taskB = UUID.fromString("10000000-0000-0000-0000-00000000000b")
    private val scopeA = "floe.workspace.v1.${"a".repeat(64)}"

    // MARK: - Dual-stack listening port stability

    @Test
    fun ipv4BindKeepsIpv4PortWhenIpv6SocketIsListedFirst() {
        val sockets = listOf("[::]:51823", "0.0.0.0:42424")
        assertEquals(42424, FloeDeviceLink.listeningPortOf(sockets, "0.0.0.0:42424"))
        assertEquals(42424, FloeDeviceLink.listeningPortOf(sockets, "0.0.0.0:0"))
        assertEquals(42424, FloeDeviceLink.listeningPortOf(sockets, null))
        assertEquals(51823, FloeDeviceLink.listeningPortOf(sockets, "[::]:0"))
    }

    @Test
    fun listeningPortIgnoresInvalidOrUnboundEntries() {
        assertEquals(42424, FloeDeviceLink.listeningPortOf(listOf("0.0.0.0:0", "bad", "[::]:-1", "0.0.0.0:42424")))
        assertEquals(null, FloeDeviceLink.listeningPortOf(listOf("0.0.0.0:0", "bad", "[::]:70000")))
        assertEquals(null, FloeDeviceLink.listeningPortOf(emptyList()))
    }

    // MARK: - Direct socket address validation

    @Test
    fun directAddressValidationAcceptsIpLiteralsAndRejectsMalformedHints() {
        assertTrue(DeviceLinkAddressRecovery.isValidDirectAddress("192.168.1.20:42424"))
        assertTrue(DeviceLinkAddressRecovery.isValidDirectAddress("127.0.0.1:1"))
        assertTrue(DeviceLinkAddressRecovery.isValidDirectAddress("[fe80::1%25wlan0]:42424"))
        assertTrue(DeviceLinkAddressRecovery.isValidDirectAddress("[2001:db8::5]:65535"))
        for (bad in listOf(
            "", " ", "relay.example:42424", "999.1.1.1:42424", "192.168.1.20:0",
            "192.168.1.20:65536", "192.168.1.20", "fe80::1:42424", "[::1]:abc",
            "[::1]:42424:1", "192.168.1.20:42424 ", "[::1",
        )) {
            // Leading/trailing whitespace is trimmed by the parser; internal spaces are refused.
            if (bad == "192.168.1.20:42424 ") {
                assertTrue(DeviceLinkAddressRecovery.isValidDirectAddress(bad))
            } else {
                assertFalse("Expected invalid: '$bad'", DeviceLinkAddressRecovery.isValidDirectAddress(bad))
            }
        }
    }

    // MARK: - Same-identity hint merging, LAN preference and relay policy

    @Test
    fun mergePrefersLanAndLiveHintsWithoutLosingSavedFallbacks() {
        val saved = FloeDeviceLinkAddress(
            endpointId = peerId,
            relayUrl = null,
            directAddresses = listOf("203.0.113.9:1111", "192.168.1.20:42424"),
        )
        val live = FloeDeviceLinkAddress(
            endpointId = peerId,
            relayUrl = null,
            directAddresses = listOf("[fd00::20]:42424", "192.168.1.20:42424", "192.168.1.21:42424"),
        )
        val merged = DeviceLinkAddressRecovery.mergePeerAddress(
            saved = saved,
            live = live,
            allowedRelayUrls = emptySet(),
            localDirectAddresses = listOf("192.168.1.8:42424", "[fd00::8]:42424"),
        )
        assertEquals(peerId, merged.endpointId)
        // Same-LAN hints come first (live before saved within the same rank),
        // while the off-LAN saved hint remains available as a fallback.
        assertEquals("192.168.1.20:42424", merged.directAddresses.first())
        assertTrue("192.168.1.21:42424" in merged.directAddresses)
        assertTrue("[fd00::20]:42424" in merged.directAddresses)
        assertEquals("192.168.1.20:42424", merged.directAddresses[0])
        assertEquals(1, merged.directAddresses.count { it == "192.168.1.20:42424" })
        assertTrue(merged.directAddresses.indexOf("203.0.113.9:1111") > merged.directAddresses.indexOf("[fd00::20]:42424"))
    }

    @Test
    fun mergeDropsUnconfiguredRelayWhenLanExistsAndNeverMixesIdentities() {
        val saved = FloeDeviceLinkAddress(
            endpointId = peerId,
            relayUrl = "https://peer-relay.example/",
            directAddresses = listOf("192.168.1.20:42424"),
        )
        val wrongLive = FloeDeviceLinkAddress(
            endpointId = otherPeerId,
            relayUrl = "https://allowed-relay.example/",
            directAddresses = listOf("192.168.1.99:42424"),
        )
        val lanOnly = DeviceLinkAddressRecovery.mergePeerAddress(
            saved = saved,
            live = wrongLive,
            allowedRelayUrls = setOf("https://allowed-relay.example/"),
        )
        // An unconfigured ticket relay must not block LAN, and a different
        // endpoint's live hints must never be merged into this peer.
        assertEquals(null, lanOnly.relayUrl)
        assertEquals(listOf("192.168.1.20:42424"), lanOnly.directAddresses)

        val noLan = DeviceLinkAddressRecovery.mergePeerAddress(
            saved = saved.copy(directAddresses = emptyList()),
            live = wrongLive,
            allowedRelayUrls = setOf("https://allowed-relay.example/"),
        )
        assertEquals("https://peer-relay.example/", noLan.relayUrl)
        assertTrue(noLan.directAddresses.isEmpty())

        val configured = DeviceLinkAddressRecovery.mergePeerAddress(
            saved = saved,
            live = null,
            allowedRelayUrls = setOf("https://peer-relay.example/"),
        )
        assertEquals("https://peer-relay.example/", configured.relayUrl)
    }

    @Test
    fun mergeCapsDirectHintsAtWireLimit() {
        val many = (1..30).map { "10.0.0.$it:42424" }
        val merged = DeviceLinkAddressRecovery.mergePeerAddress(
            saved = FloeDeviceLinkAddress(peerId, directAddresses = many),
            live = null,
            allowedRelayUrls = emptySet(),
        )
        assertEquals(DeviceLinkAddressRecovery.MAXIMUM_DIRECT_ADDRESSES, merged.directAddresses.size)
    }

    // MARK: - Dial-only recovery policy (never replay a started/committed transfer)

    @Test
    fun onlyPreStreamTransportDialFailuresAreRetryable() = runBlocking {
        val timeout = try {
            withTimeout(1L) { delay(100L) }
            throw AssertionError("Expected timeout")
        } catch (failure: TimeoutCancellationException) {
            failure
        }
        assertTrue(DeviceLinkAddressRecovery.isRetryableDialFailure(DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)))
        assertTrue(DeviceLinkAddressRecovery.isRetryableDialFailure(timeout))
        assertFalse(DeviceLinkAddressRecovery.isRetryableDialFailure(CancellationException("user cancelled")))
        assertFalse(DeviceLinkAddressRecovery.isRetryableDialFailure(FloeDeviceLinkException(FloeDeviceLinkException.Reason.PEER_NOT_AUTHORIZED)))
        assertFalse(DeviceLinkAddressRecovery.isRetryableDialFailure(FloeDeviceLinkException(FloeDeviceLinkException.Reason.RELAY_NOT_ALLOWED)))
        assertFalse(DeviceLinkAddressRecovery.isRetryableDialFailure(FloeDeviceLinkException(FloeDeviceLinkException.Reason.SELF_CONNECTION)))
        for (error in listOf(
            DeviceHistorySyncError.NOT_SHARED,
            DeviceHistorySyncError.CONFLICT,
            DeviceHistorySyncError.CURSOR_EXPIRED,
            DeviceHistorySyncError.UNSUPPORTED_VERSION,
            DeviceHistorySyncError.INVALID_RESPONSE,
            DeviceHistorySyncError.TOO_LARGE,
            DeviceHistorySyncError.BUSY,
        )) {
            assertFalse("Must not replay $error", DeviceLinkAddressRecovery.isRetryableDialFailure(DeviceHistorySyncException(error)))
        }
    }

    // MARK: - Same-identity ticket refresh preserves permissions and rejects wrong identity

    private fun pairedPreferences() = DeviceHistoryPreferences(
        enabled = true,
        publicRelay = false,
        customRelay = "https://relay.example/",
        port = 42424,
        peers = listOf(
            DeviceHistoryPeer(
                name = "iPad",
                address = FloeDeviceLinkAddress(peerId, null, listOf("192.168.1.20:1111")),
                sharedConversations = setOf(taskA, taskB),
                workspaceShares = mapOf(taskA to scopeA),
                workspaceSyncVersions = mapOf(taskA to 2),
            ),
        ),
    )

    @Test
    fun sameIdentityRefreshPreservesEveryPermissionAndConsent() {
        val previous = pairedPreferences()
        val fresh = FloeDeviceLinkAddress(peerId, null, listOf("192.168.1.20:2222", "[fd00::20]:2222"))
        val (next, result) = previous.refreshPeerAddress(peerId, fresh)
        assertEquals(DevicePeerAddressRefresh.UPDATED, result)
        assertNotEquals(previous, next)
        assertEquals(42424, next.port)
        assertEquals("https://relay.example/", next.customRelay)
        assertFalse(next.publicRelay)
        val peer = next.peers.single()
        assertEquals("iPad", peer.name)
        assertEquals(fresh, peer.address)
        assertEquals(setOf(taskA, taskB), peer.sharedConversations)
        assertEquals(mapOf(taskA to scopeA), peer.workspaceShares)
        assertEquals(mapOf(taskA to 2), peer.workspaceSyncVersions)
        assertTrue(peer.convergesWorkspace(taskA))
        assertEquals(previous.shares(), next.shares())
        assertEquals(previous.workspaceShares(), next.workspaceShares())
        assertEquals(previous.workspaceVersions(), next.workspaceVersions())
    }

    @Test
    fun wrongIdentityEmptyAddressAndUnknownPeerNeverMutateSettings() {
        val previous = pairedPreferences()
        val (mismatchNext, mismatch) = previous.refreshPeerAddress(
            peerId, FloeDeviceLinkAddress(otherPeerId, null, listOf("192.168.1.99:2222")),
        )
        assertEquals(DevicePeerAddressRefresh.IDENTITY_MISMATCH, mismatch)
        assertSame(previous, mismatchNext)

        val (emptyNext, empty) = previous.refreshPeerAddress(peerId, FloeDeviceLinkAddress(peerId))
        assertEquals(DevicePeerAddressRefresh.MISSING_ADDRESS, empty)
        assertSame(previous, emptyNext)

        val (unknownNext, unknown) = previous.refreshPeerAddress(
            otherPeerId, FloeDeviceLinkAddress(otherPeerId, null, listOf("192.168.1.99:2222")),
        )
        assertEquals(DevicePeerAddressRefresh.UNKNOWN_PEER, unknown)
        assertSame(previous, unknownNext)

        val unchangedAddress = previous.peers.single().address
        val (sameNext, unchanged) = previous.refreshPeerAddress(peerId, unchangedAddress)
        assertEquals(DevicePeerAddressRefresh.UNCHANGED, unchanged)
        assertSame(previous, sameNext)
    }

    // MARK: - High-frequency progress refresh coalescing

    @Test
    fun progressGateCoalescesBurstsButPublishesUrgentAndFinalOutcomes() {
        var now = 1_000L
        val emitted = mutableListOf<DeviceAttachmentRestoreOutcome>()
        val gate = DeviceProgressRefreshGate(minIntervalMillis = 100L, nowMillis = { now }, emit = { emitted += it })

        gate.onProgress(DeviceAttachmentRestoreOutcome(restored = 1))
        assertEquals(1, emitted.size)

        // 200 rapid item updates inside the 100 ms window coalesce.
        repeat(200) { index ->
            now += 1
            gate.onProgress(DeviceAttachmentRestoreOutcome(restored = index + 2))
        }
        assertEquals(1, emitted.size)

        // Revocation is urgent and must not wait for the window.
        now += 1
        gate.onProgress(DeviceAttachmentRestoreOutcome(restored = 201, deferred = 10, interrupted = true, revoked = true))
        assertEquals(2, emitted.size)
        assertTrue(emitted.last().revoked)

        // Window elapsed publishes the latest snapshot.
        now += 100
        gate.onProgress(DeviceAttachmentRestoreOutcome(restored = 202, deferred = 10, interrupted = true, revoked = true))
        assertEquals(3, emitted.size)

        val terminal = DeviceAttachmentRestoreOutcome(restored = 202, deferred = 10, interrupted = true, revoked = true)
        gate.flush(terminal)
        assertEquals("Already-emitted terminal outcome is not duplicated", 3, emitted.size)

        val changedTerminal = terminal.copy(restored = 203)
        gate.flush(changedTerminal)
        assertEquals(4, emitted.size)
        assertEquals(changedTerminal, emitted.last())
    }

    // MARK: - Bilingual recovery copy

    @Test
    fun recoveryCopyCoversEnglishAndSimplifiedChinese() {
        val zh = DeviceHistorySyncCopy.forLanguage("zh-CN")
        val zhHans = DeviceHistorySyncCopy.forLanguage("zh-Hans")
        val en = DeviceHistorySyncCopy.forLanguage("en-US")
        val fallback = DeviceHistorySyncCopy.forLanguage("fr-FR")
        val missing = DeviceHistorySyncCopy.forLanguage(null)
        assertEquals(zh, zhHans)
        assertEquals(en, fallback)
        assertEquals(en, missing)
        assertNotEquals(en.refreshPeerAddress, zh.refreshPeerAddress)
        assertTrue(zh.peerIdentityMismatch.contains("指纹"))
        assertTrue(en.peerIdentityMismatch.contains("fingerprint"))
        for (copy in listOf(zh, en)) {
            val fields = listOf(
                copy.refreshPeerAddress, copy.refreshPeerAddressTitle, copy.refreshPeerAddressHint,
                copy.pasteLatestPairing, copy.updateAndConnect, copy.updateAddressOnly,
                copy.peerAddressUpdated, copy.peerAddressUnchanged, copy.peerIdentityMismatch,
                copy.peerAddressMissing, copy.relayRequired, copy.transferRecoveryHint, copy.peerFingerprint,
            )
            assertTrue(fields.all { it.isNotBlank() })
        }
    }
}
