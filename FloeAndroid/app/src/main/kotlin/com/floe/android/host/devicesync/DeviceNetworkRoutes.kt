// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Iroh learns the inner UDP address. Keep it stable across requests and center
 * changes, with only one exchange reader for a given destination at a time. */
internal class PeerTunnels(private val port: Int) : java.io.Closeable {
    private class Route(val socket: DeviceLoopback, val lock: Mutex = Mutex())
    private val routes = mutableMapOf<String, Route>()
    @Volatile private var closed = false

    suspend fun <T> useRoute(peer: String, allowed: () -> Boolean,
        action: suspend (DeviceLoopback) -> T): T {
        fun checkAccess() {
            if (closed || !allowed()) throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
        }
        val route = synchronized(this) {
            checkAccess()
            routes.getOrPut(peer) { Route(DeviceLoopback(peer, port)) }
        }
        return route.lock.withLock {
            checkAccess()
            action(route.socket).also { checkAccess() }
        }
    }

    @Synchronized override fun close() {
        closed = true
        routes.values.forEach { it.socket.close() }
        routes.clear()
    }
}

/** No center is a trust root. Members are hints; route selection always
 * preserves the locally paired destination, including on inner loopback. */
internal class DeviceNetworkRoutes(
    private val config: () -> DeviceHistoryPreferences?,
    private val paired: (String) -> Boolean,
) {
    data class Listing(val members: List<DeviceMember>, val forwarding: Boolean, val expires: Long)
    val listings = MutableStateFlow<Map<String, Listing>>(emptyMap())
    private var refresh: Job? = null
    @Volatile private var tunnels: PeerTunnels? = null
    private fun centers() = config()?.let { listOfNotNull(it.primary, it.backup) }.orEmpty()
    private fun enabled(id: String) = paired(id) && id in centers()
    private fun address(id: String) = config()?.peers?.firstOrNull { it.id == id }?.address

    fun stop() {
        tunnels?.close()
        tunnels = null
        refresh?.cancel()
        refresh = null
        listings.value = emptyMap()
    }

    fun start(scope: CoroutineScope, link: FloeDeviceLink, sync: DeviceHistorySync) {
        stop()
        if (centers().isEmpty()) return
        tunnels = link.listeningPort?.let(::PeerTunnels)
        refresh = scope.launch(Dispatchers.IO) {
            centers().forEach { center ->
                launch {
                    while (isActive && enabled(center)) {
                        val start = System.nanoTime()
                        try {
                            val dest = address(center) ?: break
                            val listing = sync.withDeviceSession(dest, true, { enabled(center) && isActive }) { session ->
                                val api = DeviceNetworkSession(session)
                                val roles = api.roles()
                                val local = link.address()
                                val members = if (roles.center) {
                                    api.register(DeviceMember(local, "Android", DeviceRoles(false, false, false)))
                                    api.members(local.endpointId, link.approvedRelayUrls)
                                } else emptyList()
                                Listing(members, roles.forwarder, start + 60_000_000_000L)
                            }
                            ensureActive()
                            if (enabled(center)) listings.update { it + (center to listing) }
                        } catch (error: Exception) {
                            ensureActive()
                            val previous = listings.value[center]
                            if (previous == null || previous.expires <= System.nanoTime() ||
                                !DeviceLinkAddressRecovery.isRetryableDialFailure(error)) {
                                listings.update { it - center }
                            }
                        }
                        delay((20_000 - (System.nanoTime() - start) / 1_000_000).coerceAtLeast(1000))
                    }
                }
            }
        }
    }

    suspend fun <T> task(sync: DeviceHistorySync, link: FloeDeviceLink, target: FloeDeviceLinkAddress,
        valid: () -> Boolean, block: suspend (DeviceV2Session) -> T): T {
        val id = target.endpointId
        val bound = tunnels
        val identity = deviceNetworkID(id)
        val active = centers().filter { it != id && enabled(it) }.mapNotNull { peer ->
            listings.value[peer]?.takeIf { it.expires > System.nanoTime() }?.let { peer to it }
        }
        val hints = active.flatMap { it.second.members }.map { it.address }.filter { it.endpointId == identity }
        val direct = target.copy(directAddresses = (target.directAddresses + hints.flatMap { it.directAddresses })
            .distinct().take(16), relayUrl = target.relayUrl?.takeIf { it in link.approvedRelayUrls }
                ?: hints.firstNotNullOfOrNull { it.relayUrl })
        val forwards = active.filter { it.second.forwarding }.mapNotNull { address(it.first) }
        return routeBeforeRequest(direct, forwards, block) { via, request ->
            if (via.endpointId == id) sync.withDeviceSession(direct, false, valid, block = request)
            else {
                val pool = bound ?: throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
                val stillLive = { tunnels === pool && valid() && enabled(via.endpointId) }
                pool.useRoute(id, stillLive) { tunnel ->
                    sync.withDeviceSession(via, true, stillLive) { outer ->
                        coroutineScope {
                            val pump = launch { tunnel.pump(DeviceNetworkSession(outer), stillLive) }
                            try {
                                sync.withDeviceSession(tunnel.hint, false, stillLive, ephemeral = true, block = request)
                            } finally { pump.cancel() }
                        }
                    }
                }
            }
        }
    }
}

internal suspend fun <T> routeBeforeRequest(direct: FloeDeviceLinkAddress, backups: List<FloeDeviceLinkAddress>,
    action: suspend (DeviceV2Session) -> T,
    dial: suspend (FloeDeviceLinkAddress, suspend (DeviceV2Session) -> T) -> T): T {
    var started = false
    for (address in (listOf(direct) + backups.take(2)).distinctBy { it.endpointId }) {
        try {
            return dial(address) { channel ->
                started = true
                action(channel)
            }
        } catch (e: Exception) {
            currentCoroutineContext().ensureActive()
            if (e is TimeoutCancellationException) {
                if (started) throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
            } else if (started || !DeviceLinkAddressRecovery.isRetryableDialFailure(e)) throw e
        }
    }
    throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
}
