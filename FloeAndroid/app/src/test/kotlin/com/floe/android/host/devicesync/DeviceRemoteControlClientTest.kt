// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceHistoryCatalog
import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import com.floe.android.core.devicelink.DeviceRemoteControlClient
import com.floe.android.core.devicelink.DeviceRemoteControlRequest
import com.floe.android.core.devicelink.DeviceRemoteControlResponse
import com.floe.android.core.devicelink.DeviceRemoteControlSupport
import com.floe.android.core.devicelink.DeviceRemotePeerCapability
import com.floe.android.core.devicelink.DeviceRemoteSession
import com.floe.android.core.devicelink.DeviceRemoteSessionFactory
import com.floe.android.core.devicelink.DeviceRemoteTaskPage
import com.floe.android.core.devicelink.DeviceRemoteTaskSummary
import com.floe.android.core.devicelink.FloeDeviceLinkAddress
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** Exercises Swift `DeviceRemoteControlClient` session semantics without a live QUIC socket. */
class DeviceRemoteControlClientTest {
    private val peer = FloeDeviceLinkAddress("peer-endpoint-mac", directAddresses = listOf("127.0.0.1:42424"))

    private class FakeSession(
        override val peerEndpointId: String,
        private val capability: DeviceRemotePeerCapability,
        private val allTasks: List<DeviceRemoteTaskSummary> = emptyList(),
        private val dropOnMutation: Boolean = false,
    ) : DeviceRemoteSession {
        val sent = mutableListOf<DeviceRemoteControlRequest>()
        var catalogCalls = 0
        var closed = false

        override suspend fun catalog(): DeviceHistoryCatalog {
            catalogCalls += 1
            return DeviceHistoryCatalog(offers = emptyList(), historyPages = false, remoteControl = capability)
        }

        override suspend fun send(request: DeviceRemoteControlRequest): DeviceRemoteControlResponse {
            sent += request
            if (dropOnMutation && request.isMutation) {
                closed = true
                throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
            }
            return when (request) {
                is DeviceRemoteControlRequest.ListPage -> {
                    val slice = allTasks.drop(request.offset).take(200)
                    DeviceRemoteControlResponse.TaskPage(
                        DeviceRemoteTaskPage(
                            offset = request.offset,
                            totalCount = allTasks.size,
                            hasMore = request.offset + slice.size < allTasks.size,
                            tasks = slice,
                        ),
                    )
                }
                else -> throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
            }
        }

        override fun close() {
            closed = true
        }
    }

    @Test
    fun legacyPeerIsProbedAndNeverSentRemoteControlOperations() = runBlocking {
        val session = FakeSession(peer.endpointId, DeviceRemotePeerCapability.LEGACY)
        val client = DeviceRemoteControlClient(peer, object : DeviceRemoteSessionFactory {
            override suspend fun open(): DeviceRemoteSession = session
        })
        try {
            client.listTaskPage(0)
            fail("Legacy peer must fail with unsupportedVersion")
        } catch (failure: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.UNSUPPORTED_VERSION, failure.error)
        }
        assertEquals(1, session.catalogCalls)
        assertTrue("Legacy peer must never receive a remoteControl operation", session.sent.isEmpty())
    }

    @Test
    fun unauthorizedPeerIsProbedAndNeverSentRemoteControlOperations() = runBlocking {
        val session = FakeSession(peer.endpointId, DeviceRemotePeerCapability.DISABLED)
        val client = DeviceRemoteControlClient(peer, object : DeviceRemoteSessionFactory {
            override suspend fun open(): DeviceRemoteSession = session
        })
        try {
            client.perform(DeviceRemoteControlRequest.Steer(UUID.randomUUID(), UUID.randomUUID(), UUID.randomUUID(), "once"))
            fail("Unauthorized peer must fail with notShared")
        } catch (failure: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.NOT_SHARED, failure.error)
        }
        assertTrue(session.sent.isEmpty())
    }

    @Test
    fun listTasksPagesThroughAllOrdinaryTasks() = runBlocking {
        val all = (0 until 450).map { DeviceRemoteTaskSummary(UUID.randomUUID(), "Task $it") }
        val session = FakeSession(peer.endpointId, DeviceRemotePeerCapability.ENABLED, all)
        val client = DeviceRemoteControlClient(peer, object : DeviceRemoteSessionFactory {
            override suspend fun open(): DeviceRemoteSession = session
        })
        val fetched = client.listTasks()
        assertEquals(450, fetched.size)
        assertEquals(all.map { it.title }, fetched.map { it.title })
        assertEquals(
            listOf(0, 200, 400),
            session.sent.filterIsInstance<DeviceRemoteControlRequest.ListPage>().map { it.offset },
        )
    }

    @Test
    fun droppedMutationIsSentOnceAndReadOnlyPollReconnectsWithoutReplay() = runBlocking {
        val all = (0 until 5).map { DeviceRemoteTaskSummary(UUID.randomUUID(), "Task $it") }
        val first = FakeSession(peer.endpointId, DeviceRemotePeerCapability.ENABLED, all, dropOnMutation = true)
        val second = FakeSession(peer.endpointId, DeviceRemotePeerCapability.ENABLED, all)
        val opens = AtomicInteger()
        val client = DeviceRemoteControlClient(peer, object : DeviceRemoteSessionFactory {
            override suspend fun open(): DeviceRemoteSession = if (opens.getAndIncrement() == 0) first else second
        })
        try {
            client.perform(DeviceRemoteControlRequest.Steer(UUID.randomUUID(), UUID.randomUUID(), UUID.randomUUID(), "once"))
            fail("Dropped steer must surface disconnected")
        } catch (failure: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.DISCONNECTED, failure.error)
        }
        assertEquals(1, first.sent.count { it is DeviceRemoteControlRequest.Steer })
        assertTrue(first.closed)

        val reread = client.listTaskPage(0)
        assertEquals(5, reread.totalCount)
        assertTrue("The dropped mutation must never be replayed on reconnect", second.sent.none { it.isMutation })
        assertEquals(2, opens.get())
    }

    @Test
    fun revocationWhileConnectingClosesSessionAndFailsClosed() = runBlocking {
        var paired = true
        val session = FakeSession(peer.endpointId, DeviceRemotePeerCapability.ENABLED)
        val client = DeviceRemoteControlClient(
            peer = peer,
            sessions = object : DeviceRemoteSessionFactory {
                override suspend fun open(): DeviceRemoteSession {
                    paired = false
                    return session
                }
            },
            isStillPaired = { paired },
        )
        try {
            client.probe()
            fail("Revoked pairing must fail closed")
        } catch (failure: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.NOT_SHARED, failure.error)
        }
        assertTrue(session.closed)
        assertEquals(DeviceRemoteControlSupport.REQUIRES_HOST_AUTHORIZATION, DeviceRemoteControlSupport.REQUIRES_HOST_AUTHORIZATION)
    }
}
