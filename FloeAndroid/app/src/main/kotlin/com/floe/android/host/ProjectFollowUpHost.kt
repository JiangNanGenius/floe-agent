// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import androidx.core.app.NotificationCompat
import androidx.work.*
import com.floe.android.FloeApplication
import com.floe.android.R
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.*

internal fun JsonObject.followField(key: String) = (this[key] as? JsonPrimitive)?.contentOrNull.orEmpty()
internal fun JsonObject.followRows(key: String) = (this[key] as? JsonArray)?.filterIsInstance<JsonObject>().orEmpty()
internal data class FollowUpView(
    val snapshot: JsonObject = JsonObject(emptyMap()), val error: String = "", val busy: Boolean = false,
    val ready: Boolean = false, val checked: Long = 0,
) {
    val enabled get() = snapshot.followField("enabled") == "true"
    val pending get() = snapshot.followRows("pending")
    val jobs get() = snapshot.followRows("jobs")
    val count get() = pending.size + jobs.count { it.followField("state") != "stopped" }
}

/** The host survives activity replacement. Only native, durable consent can trigger a scan. */
internal class ProjectFollowUpHost(private val app: FloeApplication, private val scope: CoroutineScope) {
    private val mutable = MutableStateFlow(FollowUpView())
    val state = mutable.asStateFlow()
    private val mutex = Mutex()
    private var epoch: Long? = null
    private var monitor: Job? = null
    private var lastNotice: String? = null
    private val channel = "floe.project.followup"
    private val notification = 146037
    private val openRequest = MutableStateFlow(false)
    val showActivity = openRequest.asStateFlow()
    fun closeActivity() { openRequest.value = false }

    // A notification opens the activity list only. It cannot select a project,
    // enable automation or grant access to a source.
    fun admit(intent: android.content.Intent?) {
        if (intent?.action == channel && intent.component?.packageName == app.packageName) {
            openRequest.value = true
            intent.action = null
        }
    }

    fun bind(host: RuntimeHost) {
        monitor?.cancel()
        mutable.value = FollowUpView()
        monitor = scope.launch {
            while (isActive && app.runtimeHost === host) {
                if (host.nativeRootEpoch() == null) { mutable.value = FollowUpView(); delay(3000); continue }
                val now = state.value
                if (!now.ready || epoch != host.nativeRootEpoch()) perform("state")
                else if (now.enabled && app.isActivityInForeground() && !now.busy) {
                    perform(if (System.currentTimeMillis() - now.checked >= 30000L) "scan" else "state")
                }
                delay(if (state.value.jobs.any { it.followField("state") == "generating" }) 2300L else 15000L)
            }
        }
    }

    fun send(action: String, vararg arguments: Pair<String,String>) {
        val saved = state.value
        val expected = app.runtimeHost?.nativeRootEpoch() ?: return
        scope.launch {
            if (app.runtimeHost?.nativeRootEpoch() == expected)
                perform(action, mapOf(*arguments) + ("route" to saved.snapshot.followField("route")))
        }
    }

    // The caller owns the live paired grant. Re-evaluate it on every chunk,
    // independently of the local proactive assistant's enabled state.
    suspend fun pairedSources(project: String): List<String>? = mutex.withLock {
        (request("pairedSources", mapOf("project" to project))?.get("sources") as? JsonArray)
            ?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
    }

    suspend fun pairedRead(project: String, path: String, authorized: () -> Boolean): ByteArray? = mutex.withLock {
        val root = app.runtimeHost?.nativeRootEpoch() ?: return@withLock null
        val bytes = java.io.ByteArrayOutputStream()
        var digest = ""
        var size = 0
        do {
            currentCoroutineContext().ensureActive()
            if (!authorized() || app.runtimeHost?.nativeRootEpoch() != root) return@withLock null
            val page = request("pairedRead", mapOf("project" to project, "path" to path, "digest" to digest,
                "offset" to bytes.size().toString()), authorized) ?: return@withLock null
            val count = page.followField("size").toIntOrNull() ?: return@withLock null
            if (bytes.size() == 0) { size = count; digest = page.followField("digest") }
            if (size !in 1..262144 || count != size || digest != page.followField("digest")) return@withLock null
            val data = runCatching { java.util.Base64.getDecoder().decode(page.followField("bytes")) }.getOrNull()
                ?: return@withLock null
            if (data.size !in 1..30720 || bytes.size() + data.size > size) return@withLock null
            bytes.write(data)
        } while (bytes.size() < size)
        bytes.toByteArray().takeIf { authorized() && digest == sha256(it) && app.runtimeHost?.nativeRootEpoch() == root }
    }

    suspend fun pairedSave(project: String, id: String, digest: String, body: ByteArray,
                           authorized: () -> Boolean): String? = mutex.withLock {
        val root = app.runtimeHost?.nativeRootEpoch() ?: return@withLock null
        if (body.size !in 1..524288 || sha256(body) != digest) return@withLock null
        for (offset in body.indices step 30720) {
            currentCoroutineContext().ensureActive()
            if (!authorized() || app.runtimeHost?.nativeRootEpoch() != root) return@withLock null
            val end = minOf(body.size, offset + 30720)
            val part = java.util.Base64.getEncoder().encodeToString(body.copyOfRange(offset, end))
            val result = request("pairedSave", mapOf("project" to project, "id" to id, "digest" to digest,
                "size" to body.size.toString(), "offset" to offset.toString(), "bytes" to part),
                authorized) ?: return@withLock null
            if (end == body.size) return@withLock result.followField("saved").takeIf { it.isNotBlank() && authorized() }
            if (result.followField("offset").toIntOrNull() != end) return@withLock null
        }
        null
    }

    private fun sha256(data: ByteArray): String = java.security.MessageDigest.getInstance("SHA-256")
        .digest(data).joinToString("") { "%02x".format(it) }

    suspend fun sources(project: String) = mutex.withLock {
        val reply = request("sources",mapOf("project" to project))
        (reply?.get("sources") as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
    }
    suspend fun read(id: String) = mutex.withLock {
        request("read",mapOf("id" to id))?.takeIf { "text" in it }
    }

    suspend fun save(id: String, digest: String, text: String) = mutex.withLock {
        !request("saveDraft", mapOf("id" to id, "digest" to digest, "text" to text))?.followField("saved").isNullOrEmpty()
    }

    suspend fun perform(action: String, args: Map<String,String> = emptyMap()): Boolean = mutex.withLock {
        val host = app.runtimeHost ?: return@withLock false
        val root = host.nativeRootEpoch() ?: return@withLock false
        val previous = if (epoch == root) state.value else FollowUpView()
        epoch = root
        val background = action == "scan" || action == "state"
        if (!background) mutable.value = previous.copy(busy = true, error = "")
        val reply = request(action, args)
        if (root != host.nativeRootEpoch() || app.runtimeHost !== host) {
            mutable.value = FollowUpView()
            return@withLock false
        }
        if (reply == null || "enabled" !in reply) {
            mutable.value = previous.copy(error = reply?.followField("error")?.ifEmpty { "failed" } ?: "failed", busy = false)
            return@withLock false
        }
        val next = FollowUpView(reply, if (background && previous.error != "failed") previous.error else "",
            ready = true, checked = if (action == "scan") System.currentTimeMillis() else previous.checked)
        mutable.value = next
        if (!previous.ready || previous.enabled != next.enabled) {
            val manager = WorkManager.getInstance(app)
            if (next.enabled) manager.enqueueUniquePeriodicWork(channel, ExistingPeriodicWorkPolicy.KEEP,
                PeriodicWorkRequestBuilder<FollowUpWorker>(15,TimeUnit.MINUTES).build())
            else manager.cancelUniqueWork(channel)
        }
        updateNotice(next)
        true
    }

    private suspend fun request(action: String, args: Map<String,String>, authorized: () -> Boolean = { true }): JsonObject? {
        val host = app.runtimeHost ?: return null
        val root = host.nativeRootEpoch() ?: return null
        val result = withTimeoutOrNull(30000L) {
            suspendCancellableCoroutine<HostOperationOutcome> { callback ->
                host.trackOperation(HostCommandRequest("assistant.activity",
                    HostScope.ApplicationConfiguration("projects"), false, host.commandClient.correlationID("follow"),
                    payload = buildJsonObject {
                        put("action",action)
                        args.forEach { (key,value) -> put(key,value) }
                    }), beforeSubmit = { root == host.nativeRootEpoch() && authorized() }) { if (callback.isActive) callback.resume(it) }
            }
        }
        if (root != host.nativeRootEpoch() || app.runtimeHost !== host) return null
        return (result as? HostOperationOutcome.Completed)?.value as? JsonObject
    }

    private fun updateNotice(view: FollowUpView) {
        val manager = app.getSystemService(NotificationManager::class.java) ?: return
        val ids = view.pending.map { it.followField("id") } + view.jobs.filter { it.followField("state") == "complete" }.map { it.followField("id") }
        val key = ids.joinToString()
        if (!view.enabled || ids.isEmpty()) {
            if (lastNotice != "") manager.cancel(notification)
            lastNotice = ""
            return
        }
        if (key == lastNotice) return
        val shouldAlert = lastNotice != null && !app.isActivityInForeground()
        lastNotice = key
        if (!shouldAlert || !manager.areNotificationsEnabled()) return
        val label = app.getString(R.string.follow_activity)
        manager.createNotificationChannel(NotificationChannel(channel,label,NotificationManager.IMPORTANCE_DEFAULT))
        val open = android.content.Intent(app, com.floe.android.MainActivity::class.java)
            .setAction(channel).addFlags(android.content.Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val intent = PendingIntent.getActivity(app,notification,open,PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        runCatching {
            manager.notify(notification,NotificationCompat.Builder(app,channel)
                .setSmallIcon(android.R.drawable.ic_menu_agenda).setContentTitle(label)
                .setContentText(app.getString(R.string.follow_notice)).setContentIntent(intent)
                .setAutoCancel(true).setVisibility(NotificationCompat.VISIBILITY_PRIVATE).build())
        }
    }
}

class FollowUpWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result {
        val app = applicationContext as? FloeApplication ?: return Result.failure()
        val host = app.followUp
        val ready = withTimeoutOrNull(25000L) {
            while (!host.state.value.ready) delay(500)
            true
        } ?: false
        if (!ready) return if (runAttemptCount == 0) Result.retry() else Result.failure()
        if (!host.state.value.enabled) return Result.success()
        if (!host.perform("scan")) return Result.failure()
        withTimeoutOrNull(180000L) {
            while (host.state.value.jobs.any { it.followField("state") == "generating" }) {
                delay(3500)
                if (!host.perform("state")) break
            }
        }
        return Result.success()
    }
}
