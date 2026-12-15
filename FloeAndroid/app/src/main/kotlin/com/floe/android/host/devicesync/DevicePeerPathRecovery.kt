// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import com.floe.android.core.devicelink.DeviceLinkAddressRecovery
import com.floe.android.core.devicelink.FloeDeviceLinkAddress
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.supervisorScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withTimeout

/** Counts-only outcome of one automatic path-establishment pass (never logs IDs or addresses). */
internal data class DevicePeerRecoveryPass(
    val generation: Long,
    val attempted: Int,
    val reached: Int,
    val transientFailures: Int,
    val skipped: Int,
    val willRetry: Boolean,
)

private enum class ProbeOutcome { REACHED, TRANSIENT, PERMANENT, SKIPPED }

private data class ProbeBatch(
    val reached: Int,
    val skipped: Int,
    val transientPeers: Set<String>,
)

/**
 * Proactively establishes authenticated paths to already-paired peers after a
 * host restart or network change so remote peers can dial back immediately
 * without a relay.
 *
 * Contract:
 * - Runs entirely on [dispatcher]; control methods never block the caller.
 * - At most [maxConcurrency] peer dials are in flight; each dial has its own
 *   [perPeerTimeoutMillis] budget, so one offline peer never blocks the rest.
 * - Duplicate triggers coalesce into at most one follow-up pass, and a peer is
 *   never probed twice concurrently (nor while the user is fetching from it).
 * - Only peers with transient transport failures get up to
 *   [retryDelaysMillis.size] spaced retries; permanent/policy failures wait for
 *   the next explicit trigger. There is no indefinite polling.
 * - [stop], [start] with a new generation and [cancelPeer] cancel in-flight
 *   work immediately. The probe lambda itself owns share/identity fencing.
 */
internal class DevicePeerPathRecovery(
    private val scope: CoroutineScope,
    private val dispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val maxConcurrency: Int = DEFAULT_MAX_CONCURRENCY,
    private val perPeerTimeoutMillis: Long = DEFAULT_PEER_TIMEOUT_MILLIS,
    private val debounceMillis: Long = DEFAULT_DEBOUNCE_MILLIS,
    private val retryDelaysMillis: List<Long> = DEFAULT_RETRY_DELAYS_MILLIS,
    private val targets: suspend (generation: Long) -> List<FloeDeviceLinkAddress>,
    private val isPeerBusy: (peerId: String) -> Boolean = { false },
    private val probe: suspend (generation: Long, address: FloeDeviceLinkAddress) -> Unit,
    private val onPass: (DevicePeerRecoveryPass) -> Unit = {},
) {
    init {
        require(maxConcurrency > 0)
        require(perPeerTimeoutMillis > 0)
        require(debounceMillis >= 0)
        require(retryDelaysMillis.all { it > 0 })
    }

    private val lock = Any()
    private var generation: Long? = null
    private var passJob: Job? = null
    private var passJobId: Long = 0L
    private var pendingFullPass = false
    private var triggerSequence = 0L
    private val inFlight = mutableMapOf<String, Job>()
    /** Last trigger sequence for which each peer completed an authenticated path. */
    private val recoveredAt = mutableMapOf<String, Long>()
    private val idle = MutableStateFlow(true)

    /** Starts (or replaces) the active endpoint generation and schedules an initial pass. */
    fun start(generation: Long) {
        val previous: Job?
        synchronized(lock) {
            if (this.generation == generation) {
                scheduleLocked(debounceMillis, fullPass = true)
                return
            }
            this.generation = generation
            recoveredAt.clear()
            pendingFullPass = false
            previous = passJob
            passJob = null
            inFlight.values.forEach { it.cancel() }
            inFlight.clear()
            scheduleLocked(debounceMillis, fullPass = true)
        }
        previous?.cancel()
    }

    /** Coalesces a network, pairing or manual refresh event into the active generation. */
    fun trigger(generation: Long) {
        synchronized(lock) {
            if (this.generation != generation) return
            scheduleLocked(debounceMillis, fullPass = true)
        }
    }

    /** Refresh only already-authenticated paths, never poll failed/offline peers. */
    fun maintain(gen: Long, sharing: Set<String>) {
        synchronized(lock) {
            if (generation != gen || passJob != null || sharing.isEmpty()) return
            val warm = sharing.filterTo(mutableSetOf()) { recoveredAt[it] == triggerSequence }
            if (warm.isEmpty()) return
            warm.forEach { recoveredAt.remove(it) }
            scheduleLocked(0, fullPass = false, only = warm)
        }
    }

    /** Cancels any queued or in-flight probe for one removed or preempted peer. */
    fun cancelPeer(peerId: String) {
        val job = synchronized(lock) {
            recoveredAt.remove(peerId)
            inFlight.remove(peerId)
        }
        job?.cancel()
    }

    /** Stops all passes, retries and in-flight dials for the current generation. */
    fun stop() {
        val previous: Job?
        synchronized(lock) {
            generation = null
            recoveredAt.clear()
            pendingFullPass = false
            previous = passJob
            passJob = null
            inFlight.values.forEach { it.cancel() }
            inFlight.clear()
            idle.value = true
        }
        previous?.cancel()
    }

    /** Suspends until no pass or retry is scheduled (used by host shutdown/tests). */
    suspend fun awaitIdle() {
        idle.first { it }
    }

    private fun scheduleLocked(delayMillis: Long, fullPass: Boolean, only: Set<String>? = null) {
        val activeGeneration = generation ?: return
        if (fullPass) {
            pendingFullPass = true
            triggerSequence += 1
        }
        if (passJob?.isActive == true) return
        val jobId = ++passJobId
        idle.value = false
        passJob = scope.launch(dispatcher) { runLoop(activeGeneration, jobId, delayMillis, only) }
    }

    private suspend fun runLoop(gen: Long, jobId: Long, firstDelayMillis: Long, only: Set<String>?) {
        val loopContext = currentCoroutineContext()
        var retryPeers: Set<String>? = only
        var nextDelay = firstDelayMillis
        var retryIndex = 0
        try {
            while (true) {
                if (nextDelay > 0) delay(nextDelay)
                val batchTargets: List<FloeDeviceLinkAddress>
                synchronized(lock) {
                    if (generation != gen || !loopContext.isActive) return
                    if (pendingFullPass) {
                        retryPeers = null
                        retryIndex = 0
                    }
                    pendingFullPass = false
                }
                val snapshot = try {
                    targets(gen).distinctBy { it.endpointId }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    emptyList()
                }
                synchronized(lock) {
                    if (generation != gen || !loopContext.isActive) return
                    batchTargets = snapshot.filter { address ->
                        val id = address.endpointId
                        retryPeers?.contains(id) != false && id !in inFlight && (recoveredAt[id] ?: Long.MIN_VALUE) < triggerSequence
                    }
                }
                val batch = probeAll(gen, batchTargets)
                var willRetry: Boolean
                synchronized(lock) {
                    if (generation != gen || !loopContext.isActive) return
                    willRetry = when {
                        pendingFullPass -> {
                            nextDelay = debounceMillis
                            retryIndex = 0
                            true
                        }
                        batch.transientPeers.isNotEmpty() && retryIndex < retryDelaysMillis.size -> {
                            retryPeers = batch.transientPeers
                            nextDelay = retryDelaysMillis[retryIndex]
                            retryIndex += 1
                            true
                        }
                        else -> false
                    }
                }
                runCatching {
                    onPass(
                        DevicePeerRecoveryPass(
                            generation = gen,
                            attempted = batchTargets.size - batch.skipped,
                            reached = batch.reached,
                            transientFailures = batch.transientPeers.size,
                            skipped = batch.skipped,
                            willRetry = willRetry,
                        ),
                    )
                }
                if (!willRetry) {
                    // A trigger arriving during onPass must not be lost while
                    // [passJob] is still active; keep the loop alive for it.
                    willRetry = synchronized(lock) {
                        if (generation == gen && pendingFullPass) {
                            nextDelay = debounceMillis
                            retryIndex = 0
                            true
                        } else {
                            false
                        }
                    }
                    if (!willRetry) return
                }
            }
        } finally {
            synchronized(lock) {
                if (passJobId == jobId) {
                    passJob = null
                    if (generation == gen && pendingFullPass) scheduleLocked(debounceMillis, fullPass = false)
                    updateIdleLocked()
                }
            }
        }
    }

    private fun updateIdleLocked() {
        idle.value = passJob == null
    }

    private suspend fun probeAll(gen: Long, batchTargets: List<FloeDeviceLinkAddress>): ProbeBatch =
        supervisorScope {
            val semaphore = Semaphore(maxConcurrency)
            val transient = mutableSetOf<String>()
            var reached = 0
            var skipped = 0
            batchTargets.map { target ->
                launch {
                    val peerId = target.endpointId
                    val job = checkNotNull(currentCoroutineContext()[Job])
                    val registered = synchronized(lock) {
                        if (generation == gen && peerId !in inFlight) {
                            inFlight[peerId] = job
                            true
                        } else {
                            false
                        }
                    }
                    if (!registered) {
                        synchronized(lock) { if (generation == gen) skipped += 1 }
                        return@launch
                    }
                    try {
                        if (isPeerBusy(peerId)) {
                            synchronized(lock) { if (generation == gen) skipped += 1 }
                            return@launch
                        }
                        val outcome = semaphore.withPermit {
                            val stillActive = synchronized(lock) { generation == gen }
                            if (!stillActive || !currentCoroutineContext().isActive || isPeerBusy(peerId)) {
                                ProbeOutcome.SKIPPED
                            } else {
                                probeOne(gen, target)
                            }
                        }
                        synchronized(lock) {
                            if (generation == gen) {
                                when (outcome) {
                                    ProbeOutcome.REACHED -> {
                                        recoveredAt[peerId] = triggerSequence
                                        reached += 1
                                    }
                                    ProbeOutcome.TRANSIENT -> transient += peerId
                                    ProbeOutcome.SKIPPED -> skipped += 1
                                    ProbeOutcome.PERMANENT -> Unit
                                }
                            }
                        }
                    } catch (cancelled: CancellationException) {
                        synchronized(lock) { if (generation == gen) skipped += 1 }
                        throw cancelled
                    } finally {
                        synchronized(lock) {
                            if (inFlight[peerId] === job) inFlight.remove(peerId)
                        }
                    }
                }
            }.joinAll()
            ProbeBatch(reached = reached, skipped = skipped, transientPeers = transient)
        }

    private suspend fun probeOne(gen: Long, target: FloeDeviceLinkAddress): ProbeOutcome = try {
        withTimeout(perPeerTimeoutMillis) {
            probe(gen, target)
        }
        ProbeOutcome.REACHED
    } catch (timeout: TimeoutCancellationException) {
        // A per-peer deadline is a transient failure; an enclosing stop/rebind
        // cancels this coroutine and must propagate instead.
        currentCoroutineContext().ensureActive()
        if (synchronized(lock) { generation != gen }) ProbeOutcome.SKIPPED else ProbeOutcome.TRANSIENT
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (failure: Exception) {
        if (synchronized(lock) { generation != gen }) {
            ProbeOutcome.SKIPPED
        } else if (failure is DeviceHistorySyncException && failure.error == DeviceHistorySyncError.NOT_SHARED) {
            ProbeOutcome.SKIPPED
        } else if (DeviceLinkAddressRecovery.isTransientProbeFailure(failure)) {
            ProbeOutcome.TRANSIENT
        } else {
            ProbeOutcome.PERMANENT
        }
    }

    companion object {
        const val DEFAULT_MAX_CONCURRENCY = 2
        const val DEFAULT_PEER_TIMEOUT_MILLIS = 10_000L
        const val DEFAULT_DEBOUNCE_MILLIS = 400L
        val DEFAULT_RETRY_DELAYS_MILLIS = listOf(5_000L, 20_000L)
    }
}
