// SPDX-License-Identifier: MPL-2.0
package com.floe.android.core.devicelink

import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import java.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

data class DeviceRoles(val center: Boolean, val executor: Boolean, val forwarder: Boolean)
data class DeviceMember(val address: FloeDeviceLinkAddress, val name: String, val roles: DeviceRoles)
data class DevicePacket(val peer: String, val bytes: ByteArray)

private val hexKey = Regex("[0-9a-f]{64}")

/** Wire B alone uses hex. Preserve the app's canonical pairing identity everywhere else. */
fun deviceNetworkID(id: String): String {
    if (id.matches(hexKey)) return id
    verifyV2(id.length == 52)
    var value = 0
    var bits = 0
    val key = StringBuilder()
    for (letter in id.lowercase()) {
        val digit = "abcdefghijklmnopqrstuvwxyz234567".indexOf(letter)
        verifyV2(digit >= 0)
        value = (value shl 5) or digit
        bits += 5
        if (bits >= 8) {
            bits -= 8
            key.append("%02x".format((value ushr bits) and 255))
        }
    }
    verifyV2(value and 15 == 0 && key.length == 64)
    return key.toString()
}

private fun JSONObject.roles() = DeviceRoles(flag("center"), flag("executor"), flag("forwarder"))

class DeviceNetworkSession(private val channel: DeviceV2Session) {
    suspend fun roles() = channel.send(v2("roles")).roles()

    suspend fun register(member: DeviceMember) {
        val a = member.address
        validateName(member.name)
        checkHints(a.directAddresses, a.relayUrl)
        val reply = channel.send(v2("register").put("name", member.name)
            .put("center", member.roles.center).put("executor", member.roles.executor)
            .put("forwarder", member.roles.forwarder).put("directAddresses", JSONArray(a.directAddresses))
            .put("relayURL", a.relayUrl))
        verifyV2(reply.long("leaseSeconds") == 60L)
    }

    suspend fun members(local: String, approvedRelays: Set<String>): List<DeviceMember> {
        val rows = channel.send(v2("members")).array("members", 128)
        val seen = mutableSetOf<String>()
        val self = deviceNetworkID(local)
        return List(rows.length()) { i ->
            val member = rows.getJSONObject(i)
            val id = member.text("endpointID", 64)
            verifyV2(id.matches(hexKey) && seen.add(id))
            val hints = member.array("directAddresses", 16)
            val addresses = List(hints.length()) { hints.get(it) as? String ?: invalidV2() }
            val relay = if (member.has("relayURL")) member.text("relayURL", 512) else null
            checkHints(addresses, relay)
            val name = member.text("name", 128)
            validateName(name)
            DeviceMember(FloeDeviceLinkAddress(id, relay?.takeIf { it in approvedRelays }, addresses), name, member.roles())
        }.filter { it.address.endpointId != self }
    }

    suspend fun exchange(packets: List<DevicePacket>): List<DevicePacket> {
        verifyV2(packets.size <= 32)
        val outgoing = JSONArray()
        for (packet in packets) {
            verifyV2(packet.bytes.size in 1..2048)
            outgoing.put(JSONObject().put("to", deviceNetworkID(packet.peer))
                .put("bytes", Base64.getEncoder().encodeToString(packet.bytes)))
        }
        val rows = channel.send(v2("exchange").put("packets", outgoing)).array("packets", 32)
        return List(rows.length()) { i ->
            val entry = rows.getJSONObject(i)
            val id = entry.text("from", 64)
            val bytes = entry.binary(2048)
            verifyV2(id.matches(hexKey) && bytes.isNotEmpty() && !entry.has("to"))
            DevicePacket(id, bytes)
        }
    }

    private fun validateName(value: String) = verifyV2(value.isNotBlank() && value.none(Char::isISOControl) &&
        value.encodeToByteArray(throwOnInvalidSequence = true).size <= 128)

    private fun checkHints(hints: List<String>, relay: String?) {
        verifyV2(hints.size <= 16 && hints.all {
            it.length <= 96 && DeviceLinkAddressRecovery.isValidDirectAddress(it)
        })
        if (relay != null) {
            val url = java.net.URI(relay)
            verifyV2(relay.encodeToByteArray().size <= 512 && url.scheme == "https" && url.host != null &&
                url.rawUserInfo == null && url.rawFragment == null)
        }
    }
}

/** Connected UDP confines reads AND writes to this device's own Iroh port.
 * Only ciphertext crosses the center. The inner Iroh handshake still checks target identity. */
class DeviceLoopback(private val target: String, port: Int) : java.io.Closeable {
    private val remote = deviceNetworkID(target)
    private val local = InetAddress.getByName("127.0.0.1")
    private val socket = DatagramSocket(InetSocketAddress(local, 0)).apply {
        try {
            require(port in 1..65535)
            connect(local, port)
            soTimeout = 4
        } catch (e: Exception) { close(); throw e }
    }
    val hint = FloeDeviceLinkAddress(target, directAddresses = listOf("127.0.0.1:" + socket.localPort))

    suspend fun pump(session: DeviceNetworkSession, authorized: () -> Boolean) = withContext(Dispatchers.IO) {
        val buffer = ByteArray(2049)
        while (authorized()) {
            currentCoroutineContext().ensureActive()
            val batch = mutableListOf<DevicePacket>()
            while (batch.size < 32) {
                val datagram = DatagramPacket(buffer, buffer.size)
                try { socket.receive(datagram) } catch (_: SocketTimeoutException) { break }
                if (datagram.length in 1..2048) batch.add(DevicePacket(remote, buffer.copyOf(datagram.length)))
            }
            if (!authorized()) break
            val incoming = session.exchange(batch)
            for (entry in incoming) {
                currentCoroutineContext().ensureActive()
                if (entry.peer == remote && authorized()) socket.send(DatagramPacket(entry.bytes, entry.bytes.size))
            }
            if (incoming.isEmpty() && batch.isEmpty()) kotlinx.coroutines.delay(25)
        }
    }
    override fun close() = socket.close()
}
