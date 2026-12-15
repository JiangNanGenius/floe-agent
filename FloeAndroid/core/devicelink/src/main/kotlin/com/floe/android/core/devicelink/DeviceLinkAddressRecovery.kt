// SPDX-License-Identifier: MPL-2.0
package com.floe.android.core.devicelink

import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException

/**
 * Pure reachability-hint recovery rules for paired device links.
 *
 * Only the endpoint ID authenticates a peer. Direct socket addresses and relay
 * URLs carried in a pairing ticket are untrusted hints that go stale when a
 * peer restarts or changes networks. These helpers never perform DNS lookups
 * and never widen trust: an unknown or different endpoint ID is always refused.
 */
object DeviceLinkAddressRecovery {
    const val MAXIMUM_DIRECT_ADDRESSES = 16
    private const val MAXIMUM_DIRECT_ADDRESS_BYTES = 256

    /**
     * Extracts the negotiated listening port from Iroh's bound sockets.
     *
     * Iroh binds IPv4 and IPv6 separately: asking for `0.0.0.0:PORT` keeps the
     * IPv4 port while the IPv6 socket can hold an unrelated ephemeral port.
     * Selecting whichever socket happened to be listed first could persist the
     * ephemeral IPv6 port and move the IPv4 listener on the next restart.
     */
    fun listeningPort(boundSockets: List<String>, bindAddress: String? = null): Int? {
        val parsed = boundSockets.mapNotNull(::parseSocketAddress)
        val preferIpv6 = bindAddress?.trim()?.startsWith("[") == true
        val ordered = if (preferIpv6) {
            parsed.sortedBy { if (it.isIpv6) 0 else 1 }
        } else {
            parsed.sortedBy { if (it.isIpv6) 1 else 0 }
        }
        return ordered.firstOrNull()?.port
    }

    /** Whether [value] is a bounded `host:port` or `[ipv6]:port` literal with port in `1..65535`. */
    fun isValidDirectAddress(value: String): Boolean = parseSocketAddress(value) != null

    /**
     * Combines saved pairing hints with Iroh's live address book for the SAME
     * authenticated endpoint ID. LAN/private paths are ordered first so an
     * already-paired device prefers the local network, followed by fresher live
     * hints and then remaining saved hints (deduplicated and bounded).
     *
     * A relay URL is used only when it is already configured locally. When LAN
     * addresses exist, an unconfigured ticket relay is omitted rather than
     * failing the dial with `RELAY_NOT_ALLOWED`; when no direct address exists,
     * the unconfigured relay hint is preserved so the dial reports the precise
     * `RELAY_NOT_ALLOWED` policy refusal instead of a generic missing address.
     */
    fun mergePeerAddress(
        saved: FloeDeviceLinkAddress,
        live: FloeDeviceLinkAddress?,
        allowedRelayUrls: Set<String>,
        localDirectAddresses: List<String> = emptyList(),
    ): FloeDeviceLinkAddress {
        val matchingLive = live?.takeIf { it.endpointId == saved.endpointId }
        val localHosts = localDirectAddresses.mapNotNull { parseSocketAddress(it)?.host }
        val savedDirect = saved.directAddresses.filter(::isValidDirectAddress)
        val liveDirect = matchingLive?.directAddresses.orEmpty().filter(::isValidDirectAddress)

        val mergedDirect = (liveDirect + savedDirect)
            .distinct()
            .sortedWith(compareBy<String> { directPreference(it, localHosts) }
                .thenBy { it !in liveDirect }
                .thenBy { address -> localHosts.indexOfFirst { sameLan(parseSocketAddress(address)!!.host, it) } })
            .take(MAXIMUM_DIRECT_ADDRESSES)

        val configuredRelay = sequenceOf(saved.relayUrl, matchingLive?.relayUrl)
            .filterNotNull()
            .firstOrNull { it in allowedRelayUrls }
        val relay = if (mergedDirect.isNotEmpty()) {
            configuredRelay
        } else {
            configuredRelay ?: saved.relayUrl ?: matchingLive?.relayUrl
        }
        return saved.copy(relayUrl = relay, directAddresses = mergedDirect)
    }

    /**
     * Whether a failed initial QUIC dial may be retried once with refreshed
     * hints. This applies strictly before any request stream is opened; once a
     * receive session starts, pages, attachments and workspace segments are
     * never blindly replayed.
     */
    fun isRetryableDialFailure(error: Throwable): Boolean = when (error) {
        is DeviceHistorySyncException -> error.error == DeviceHistorySyncError.DISCONNECTED
        is TimeoutCancellationException -> true
        is CancellationException -> false
        else -> false
    }

    /**
     * Whether a failed background path-establishment probe is worth one of the
     * host's bounded delayed retries. Timeouts, disconnects and temporarily
     * unavailable relays are transient; policy refusals, missing hints,
     * unauthorized identities and wire mismatches wait for a real network,
     * pairing or manual refresh event instead of being hammered.
     */
    fun isTransientProbeFailure(error: Throwable): Boolean = when (error) {
        is TimeoutCancellationException -> true
        is DeviceHistorySyncException -> error.error == DeviceHistorySyncError.DISCONNECTED ||
            error.error == DeviceHistorySyncError.UNAVAILABLE
        is FloeDeviceLinkException -> error.reason == FloeDeviceLinkException.Reason.ENDPOINT_CLOSED ||
            error.reason == FloeDeviceLinkException.Reason.RELAY_UNAVAILABLE
        else -> false
    }

    /**
     * Canonical local interface host set (ports stripped) used to distinguish
     * an actual local address change from routine signal/bandwidth capability
     * callbacks. Numeric parsing only; never performs DNS or interface I/O.
     */
    fun localHostKey(directAddresses: List<String>): Set<String> =
        directAddresses.mapNotNullTo(sortedSetOf()) { parseSocketAddress(it)?.host }

    private data class SocketLiteral(val host: String, val port: Int, val isIpv6: Boolean)

    private fun parseSocketAddress(value: String): SocketLiteral? {
        val trimmed = value.trim()
        if (trimmed.isEmpty() || trimmed.encodeToByteArray().size > MAXIMUM_DIRECT_ADDRESS_BYTES) return null
        if (trimmed.any { it.isWhitespace() }) return null
        val host: String
        val portText: String
        val ipv6: Boolean
        if (trimmed.startsWith("[")) {
            val end = trimmed.indexOf(']')
            if (end <= 1 || end + 1 >= trimmed.length || trimmed[end + 1] != ':') return null
            if (trimmed.indexOf('[', 1) >= 0 || trimmed.indexOf(']', end + 1) >= 0) return null
            host = trimmed.substring(1, end)
            portText = trimmed.substring(end + 2)
            ipv6 = true
        } else {
            val colon = trimmed.lastIndexOf(':')
            if (colon <= 0 || colon != trimmed.indexOf(':')) return null
            host = trimmed.substring(0, colon)
            portText = trimmed.substring(colon + 1)
            ipv6 = false
        }
        if (portText.isEmpty() || portText.any { it !in '0'..'9' }) return null
        val port = portText.toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
        val ip = parseIpBytes(host) ?: return null
        if (!ipv6 && ip.size != 4) return null
        if (ipv6 && ip.size != 16) return null
        return SocketLiteral(host, port, ipv6)
    }

    /** Lower ranks are dialed first: same-LAN > other private/local > live > saved. */
    private fun directPreference(address: String, localHosts: List<String>): Int {
        val parsed = parseSocketAddress(address) ?: return 3
        if (localHosts.any { sameLan(parsed.host, it) }) return 0
        if (isLocalOrPrivate(parsed.host)) return 1
        return 2
    }

    private fun sameLan(left: String, right: String): Boolean {
        val a = parseIpBytes(left) ?: return false
        val b = parseIpBytes(right) ?: return false
        if (a.size != b.size) return false
        if (a.size == 4) {
            if (a[0] == 127.toByte() && b[0] == 127.toByte()) return true
            return when {
                a[0] == 10.toByte() && b[0] == 10.toByte() -> true
                a[0] == 192.toByte() && a[1] == 168.toByte() && b[0] == 192.toByte() && b[1] == 168.toByte() ->
                    a[2] == b[2]
                a[0] == 172.toByte() && b[0] == 172.toByte() &&
                    a[1].toInt() in 16..31 && b[1].toInt() in 16..31 -> a[1] == b[1]
                a[0] == 169.toByte() && a[1] == 254.toByte() && b[0] == 169.toByte() && b[1] == 254.toByte() -> true
                else -> false
            }
        }
        val leftScope = left.substringAfter('%', "")
        val rightScope = right.substringAfter('%', "")
        val aUla = a[0].toInt() and 0xfe == 0xfc
        val bUla = b[0].toInt() and 0xfe == 0xfc
        if (aUla && bUla) {
            // Unique-local IPv6: compare the 48-bit global/prefix portion.
            return a.copyOfRange(0, 6).contentEquals(b.copyOfRange(0, 6))
        }
        val aLinkLocal = a[0] == 0xfe.toByte() && (a[1].toInt() and 0xc0) == 0x80
        val bLinkLocal = b[0] == 0xfe.toByte() && (b[1].toInt() and 0xc0) == 0x80
        if (aLinkLocal && bLinkLocal) {
            return leftScope.isNotEmpty() && leftScope == rightScope
        }
        if (a.all { it == 0.toByte() } || b.all { it == 0.toByte() }) return false
        // Global IPv6 on the same /64 prefix.
        return a.copyOfRange(0, 8).contentEquals(b.copyOfRange(0, 8))
    }

    private fun isLocalOrPrivate(host: String): Boolean {
        val bytes = parseIpBytes(host) ?: return false
        if (bytes.size == 4) {
            val first = bytes[0].toInt() and 0xff
            val second = bytes[1].toInt() and 0xff
            return first == 10 || first == 127 ||
                (first == 192 && second == 168) ||
                (first == 172 && second in 16..31) ||
                (first == 169 && second == 254)
        }
        val first = bytes[0].toInt() and 0xff
        val second = bytes[1].toInt() and 0xff
        val loopback = bytes.copyOfRange(0, 15).all { it == 0.toByte() } && bytes[15] == 1.toByte()
        return loopback || (first and 0xfe) == 0xfc || (first == 0xfe && (second and 0xc0) == 0x80)
    }

    /** Numeric-only IPv4 / IPv6 parser (no DNS, no interface lookup). */
    private fun parseIpBytes(host: String): ByteArray? {
        val bare = host.substringBefore('%').lowercase(Locale.ROOT)
        if (bare.indexOf(':') < 0) {
            val parts = bare.split('.')
            if (parts.size != 4) return null
            val out = ByteArray(4)
            for (index in parts.indices) {
                val part = parts[index]
                if (part.isEmpty() || part.length > 3 || part.any { it !in '0'..'9' }) return null
                val value = part.toIntOrNull() ?: return null
                if (value !in 0..255) return null
                out[index] = value.toByte()
            }
            return out
        }
        if (!bare.matches(Regex("[0-9a-f:.]+"))) return null
        val doubleColon = bare.indexOf("::")
        if (doubleColon >= 0 && bare.indexOf("::", doubleColon + 2) >= 0) return null
        val head = if (doubleColon >= 0) bare.substring(0, doubleColon) else bare
        val tail = if (doubleColon >= 0) bare.substring(doubleColon + 2) else ""
        val headGroups = if (head.isEmpty()) emptyList() else head.split(':')
        val tailGroups = if (tail.isEmpty()) emptyList() else tail.split(':')
        if (headGroups.any { it.isEmpty() } || tailGroups.any { it.isEmpty() }) return null

        fun expand(groups: List<String>, ipv4AtEnd: Boolean): List<Int>? {
            val values = ArrayList<Int>()
            groups.forEachIndexed { index, group ->
                if (group.contains('.')) {
                    if (!ipv4AtEnd || index != groups.lastIndex) return null
                    val v4 = parseIpBytes(group) ?: return null
                    values.add(((v4[0].toInt() and 0xff) shl 8) or (v4[1].toInt() and 0xff))
                    values.add(((v4[2].toInt() and 0xff) shl 8) or (v4[3].toInt() and 0xff))
                } else {
                    if (group.length !in 1..4 || group.any { it !in '0'..'9' && it !in 'a'..'f' }) return null
                    values.add(group.toInt(16))
                }
            }
            return values
        }

        val hasEmbeddedV4 = bare.contains('.')
        val headValues = expand(headGroups, hasEmbeddedV4 && tailGroups.isEmpty()) ?: return null
        val tailValues = expand(tailGroups, hasEmbeddedV4) ?: return null
        val total = headValues.size + tailValues.size
        if (doubleColon >= 0) {
            if (total >= 8) return null
            val out = ShortArray(8)
            headValues.forEachIndexed { index, value -> out[index] = value.toShort() }
            tailValues.forEachIndexed { index, value -> out[8 - tailValues.size + index] = value.toShort() }
            return ByteArray(16).also { bytes ->
                out.forEachIndexed { index, value ->
                    bytes[index * 2] = (value.toInt() ushr 8).toByte()
                    bytes[index * 2 + 1] = value.toByte()
                }
            }
        }
        if (total != 8) return null
        return ByteArray(16).also { bytes ->
            (headValues + tailValues).forEachIndexed { index, value ->
                bytes[index * 2] = (value ushr 8).toByte()
                bytes[index * 2 + 1] = value.toByte()
            }
        }
    }
}
