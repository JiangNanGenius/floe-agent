// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.SocketTimeoutException
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class PeerTunnelsTest {
    private val target = "a".repeat(64)
    private val other = "b".repeat(64)
    private val local = InetAddress.getByName("127.0.0.1")
    private fun udp() = DatagramSocket(0, local).apply { soTimeout = 250 }

    @Test fun stableAcrossRequestsAndCentersAndReleasedOnStop() = runBlocking {
        udp().use { endpoint ->
            val pool = PeerTunnels(endpoint.localPort)
            val first = pool.useRoute(target, { true }) { it }
            repeat(20) {
                pool.useRoute(target, { true }) { assertSame(first, it) }
            }
            pool.useRoute(other, { true }) { assertNotEquals(first.hint.directAddresses, it.hint.directAddresses) }
            val port = first.hint.directAddresses.single().substringAfterLast(':').toInt()
            pool.close()
            DatagramSocket(port, local).close()
            assertTrue(runCatching { pool.useRoute(target, { true }) { fail() } }.exceptionOrNull() is DeviceHistorySyncException)
            PeerTunnels(endpoint.localPort).use { replacement ->
                replacement.useRoute(target, { true }) { assertNotSame(first, it) }
            }
        }
    }

    @Test fun queuedReaderChecksRevocationBeforeUse() = runBlocking {
        udp().use { endpoint ->
            PeerTunnels(endpoint.localPort).use { pool ->
                var authorized = true
                var calls = 0
                val queued = pool.useRoute(target, { true }) {
                    val second = async(start = CoroutineStart.UNDISPATCHED) {
                        runCatching { pool.useRoute(target, { authorized }) { calls++ } }
                    }
                    assertFalse(second.isCompleted)
                    authorized = false
                    second
                }
                assertTrue(queued.await().exceptionOrNull() is DeviceHistorySyncException)
                assertEquals(0, calls)
            }
        }
    }

    @Test fun backupUsesTheSameConnectedPortAfterPrimaryDisconnects() = runBlocking {
        udp().use { endpoint ->
            PeerTunnels(endpoint.localPort).use { pool ->
                val first = pool.useRoute(target, { true }) { it.hint }
                val address = first.directAddresses.single().substringAfterLast(':').toInt()
                val replies = mutableListOf<String>()
                for (path in listOf("primary", "backup")) {
                    val via = DeviceNetworkSession(DeviceV2Session { bytes ->
                        val batch = org.json.JSONObject(bytes.decodeToString()).getJSONArray("packets")
                        assertEquals(1, batch.length())
                        assertEquals(target, batch.getJSONObject(0).getString("to"))
                        replies.add(path)
                        if (path == "primary") throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
                        """{"version":2,"operation":"exchange","packets":[{"from":"$target","bytes":"Qg=="}]}""".toByteArray()
                    })
                    endpoint.send(DatagramPacket(byteArrayOf(1), 1, local, address))
                    val failure = runCatching {
                        pool.useRoute(target, { true }) { tunnel ->
                            var delivered = false
                            tunnel.pump(via) {
                                if (replies.lastOrNull() != "backup") true
                                else if (delivered) false
                                else { delivered = true; true }
                            }
                        }
                    }.exceptionOrNull()
                    if (path == "primary") assertTrue(failure is DeviceHistorySyncException)
                    else assertNull(failure)
                }
                assertEquals(listOf("primary", "backup"), replies)
                val packet = DatagramPacket(ByteArray(8), 8)
                endpoint.receive(packet)
                assertEquals(address, packet.port)
                assertEquals('B'.code, packet.data[0].toInt())
            }
        }
    }

    @Test fun wrongPeerAndLateResponseCannotInjectDatagrams() = runBlocking {
        udp().use { endpoint ->
            PeerTunnels(endpoint.localPort).use { pool ->
                for (late in listOf(false, true)) {
                    var active = true
                    val response = DeviceV2Session {
                        if (late) active = false
                        """{"version":2,"operation":"exchange","packets":[
                          {"from":"$other","bytes":"WA=="},{"from":"$target","bytes":"WQ=="}]}""".toByteArray()
                    }
                    pool.useRoute(target, { true }) { adapter ->
                        val once = launch(Dispatchers.IO) {
                            adapter.pump(DeviceNetworkSession(response)) { active }
                        }
                        try {
                            val packet = DatagramPacket(ByteArray(8), 8)
                            if (!late) {
                                endpoint.receive(packet)
                                assertEquals('Y'.code, packet.data[0].toInt())
                            } else {
                                withTimeout(1000) { once.join() }
                                try { endpoint.receive(packet); fail("revoked packet received") }
                                catch (_: SocketTimeoutException) {}
                            }
                        } finally { once.cancelAndJoin() }
                    }
                }
            }
        }
    }
}
