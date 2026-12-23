// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.reporting

import android.app.ActivityManager
import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.util.AtomicFile
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import com.floe.android.BuildConfig
import com.floe.android.FloeApplication
import com.floe.android.R
import com.floe.android.host.entryflow.C07EntryRedactor
import java.io.File
import java.security.MessageDigest
import java.time.Instant
import java.util.Locale
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

internal data class DiagnosticReportRow(val id: String, val kind: String, val state: String,
    val reportID: String?, val errorCode: String?, val attachments: Int,
    val transferred: Long = 0, val transferTotal: Long = 0, val uploading: Boolean = false)
internal data class DiagnosticReportingState(val automatic: Boolean = false,
    val reports: List<DiagnosticReportRow> = emptyList())

/** Consent and transport owner, independent of task execution. Never accepts task exception events. */
internal class DiagnosticReportService(private val context: Context) {
    private val preferences = context.getSharedPreferences("diagnostic_reporting", Context.MODE_PRIVATE)
    private val root = File(context.noBackupFilesDir, "DiagnosticReports")
    private val gate = Any()
    private val uploadLanes = ReportUploadLanes()
    private val transfers = HashMap<String, Pair<Long, Long>>()
    private val activeUploads = HashMap<String, ReportUploadSession>()
    private val uploadAdmissions = HashMap<String, UUID>()
    private val transport = ReportUploadTransport()
    private val mutable = MutableStateFlow(DiagnosticReportingState())
    val state = mutable.asStateFlow()
    private var attached = false
    private val crashFile = AtomicFile(File(context.noBackupFilesDir, "last-managed-fault"))
    private val writingCrash = java.util.concurrent.atomic.AtomicBoolean()

    private fun rememberCrash(error: Throwable) {
        if (!writingCrash.compareAndSet(false, true)) return
        val data = "${System.currentTimeMillis()}\n${CrashSummary.managed(error)}".toByteArray()
        val stream = crashFile.startWrite()
        try {
            stream.write(data)
            crashFile.finishWrite(stream)
        } catch (failure: Throwable) {
            crashFile.failWrite(stream)
            throw failure
        }
    }

    private fun lastManaged(now: Long): CrashSummary.Snapshot? = runCatching {
        val text = crashFile.openRead().use { input ->
            require(input.channel.size() in 1..3000)
            input.bufferedReader().readText()
        }
        val time = text.substringBefore('\n').toLong()
        if (time !in (now - CrashSummary.RETENTION)..now) {
            crashFile.delete()
            return null
        }
        CrashSummary.Snapshot(time, text.substringAfter('\n'))
    }.getOrNull()

    suspend fun latestCrash(): CrashSummary.Snapshot? = withContext(Dispatchers.IO) {
        val now = System.currentTimeMillis()
        val exits = if (Build.VERSION.SDK_INT >= 30) runCatching {
            context.getSystemService(ActivityManager::class.java)
                .getHistoricalProcessExitReasons(context.packageName, 0, 32)
                .mapNotNull { exit ->
                    CrashSummary.exit(exit.reason, exit.status, exit.importance, exit.pss, exit.rss)
                        ?.let { CrashSummary.Snapshot(exit.timestamp, it) }
                }
        }.getOrDefault(emptyList()) else emptyList()
        CrashSummary.latest(now, lastManaged(now), exits)
    }

    fun attach() {
        if (attached) return
        attached = true
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            if (error !is CancellationException) {
                // Do not acquire the queue lock or make network calls from a dying thread.
                runCatching { rememberCrash(error) }
            }
            previous?.uncaughtException(thread, error)
        }
        refresh()
        val saved = lastManaged(System.currentTimeMillis())
        if (preferences.getBoolean("automatic", false)) runCatching { collectPreviousExit(saved) }
        if (state.value.reports.any { it.state == "queued" }) enqueue()
    }

    fun setAutomatic(allowed: Boolean) {
        synchronized(gate) {
            val changed = preferences.getBoolean("automatic", false) != allowed
            if (changed) {
                val saved = preferences.edit().putBoolean("automatic", allowed)
                    .putLong("consent_at", if (allowed) System.currentTimeMillis() else 0)
                    .putLong("consent_revision", preferences.getLong("consent_revision", 0) + 1)
                    .commit()
                if (allowed && !saved) preferences.edit().putBoolean("automatic", false).apply()
            }
            if (!allowed) {
                records().filter { it.optString("kind") != "manual" && it.optString("state") != "sent" }
                    .forEach(::removeRecord)
            }
        }
        refresh()
    }

    /** Call only for App faults, never provider/tool/task failures or normal cancellation. */
    fun recordAppFault(code: String, error: Throwable) {
        if (!code.matches(Regex("[a-z_]{1,48}")) || error is CancellationException) return
        recordFault(code, CrashSummary.managed(error), enqueue = true)
    }

    private fun currentConsentRevision(): Long? =
        preferences.getLong("consent_revision", 0).takeIf { preferences.getBoolean("automatic", false) }

    private fun recordFault(code: String, signature: String, enqueue: Boolean, crashedAt: Long? = null) {
        val consent = synchronized(gate) {
            if (crashedAt != null && (crashedAt < preferences.getLong("consent_at", Long.MAX_VALUE) ||
                crashedAt <= preferences.getLong("managed_seen", 0))) return
            currentConsentRevision()
        } ?: return
        val fingerprint = sha256(signature.toByteArray())
        synchronized(gate) {
            if (currentConsentRevision() != consent) return
            if (records().any { it.optString("fingerprint") == fingerprint &&
                    System.currentTimeMillis() - it.optLong("created") < 3_600_000 }) return
            val report = newRecord("app_fault", "$code\n$signature", emptyList(), false)
            report.put("fingerprint", fingerprint)
            save(report)
            if (crashedAt != null) preferences.edit().putLong("managed_seen", crashedAt).apply()
        }
        refresh()
        if (enqueue) enqueue()
    }

    private fun collectPreviousExit(saved: CrashSummary.Snapshot?) {
        if (saved != null) recordFault("process_crash", saved.summary, enqueue = false, crashedAt = saved.timestamp)
        if (Build.VERSION.SDK_INT < 30) return
        val (consent, consentAt, lastSeen) = synchronized(gate) {
            val revision = currentConsentRevision() ?: return
            Triple(revision, preferences.getLong("consent_at", Long.MAX_VALUE), preferences.getLong("exit_seen", 0))
        }
        val exits = context.getSystemService(ActivityManager::class.java)
            .getHistoricalProcessExitReasons(context.packageName, 0, 4)
        synchronized(gate) {
            if (currentConsentRevision() != consent) return
            for (exit in exits.sortedBy { it.timestamp }) {
                if (exit.timestamp < consentAt || exit.timestamp <= lastSeen) continue
                val summary = CrashSummary.exit(exit.reason, exit.status, exit.importance, exit.pss, exit.rss) ?: continue
                if (exit.reason == android.app.ApplicationExitInfo.REASON_CRASH && saved != null &&
                    exit.timestamp - saved.timestamp in 0..5000) continue
                val row = newRecord("app_fault", summary, emptyList(), false)
                row.put("id", UUID.nameUUIDFromBytes("exit:${exit.pid}:${exit.timestamp}".toByteArray()).toString())
                if (!file(row.getString("id")).exists()) save(row)
            }
            val newest = maxOf(lastSeen, exits.maxOfOrNull { it.timestamp } ?: lastSeen)
            preferences.edit().putLong("exit_seen", newest).apply()
        }
        refresh()
    }

    suspend fun submitManual(problem: String, screenshots: List<Uri>, allowAttachmentsOnAnyNetwork: Boolean,
        crash: CrashSummary.Snapshot? = null): String =
        withContext(Dispatchers.IO) {
            require((problem.isNotBlank() || screenshots.isNotEmpty()) && screenshots.size <= 4)
            val id = UUID.randomUUID().toString()
            val images = ArrayList<File>()
            try {
                root.mkdirs()
                screenshots.forEachIndexed { index, uri ->
                    images += importScreenshot(uri, File(root, "$id-$index.jpg"), ReportScreenshot.attachmentBudget(screenshots.size))
                }
                val description = problem.takeIf { it.isNotBlank() }
                    ?: context.getString(R.string.reporting_screenshot_feedback, images.size)
                val note = CrashSummary.selected(description.take(8_000), crash, if (crash != null) latestCrash() else null)
                val row = newRecord("manual", C07EntryRedactor.redact(note), images,
                    allowAttachmentsOnAnyNetwork).put("id", id)
                synchronized(gate) { save(row) }
            } catch (error: Exception) { images.forEach { it.delete() }; throw error }
            refresh()
            enqueue()
            id
        }

    private fun importScreenshot(uri: Uri, destination: File, budget: Int): File {
        val source = File(root, "${UUID.randomUUID()}.import")
        val input = context.contentResolver.openInputStream(uri) ?: throw java.io.IOException("image_unreadable")
        return ReportScreenshot.prepare(input, source, destination, budget)
    }

    private fun newRecord(kind: String, message: String, images: List<File>, anyNetwork: Boolean): JSONObject {
        val id = UUID.randomUUID().toString()
        val now = System.currentTimeMillis()
        val event = JSONObject().put("client_event_id", id).put("occurred_at", Instant.ofEpochMilli(now).toString())
            .put("level", if (kind == "manual") "info" else "error")
            .put("category", if (kind == "manual") "feedback" else "app")
            .put("message", boundedText(C07EntryRedactor.redact(message), 7_000))
            .put("app_version", BuildConfig.VERSION_NAME).put("app_build", BuildConfig.VERSION_CODE.toString())
            .put("os_version", "Android ${Build.VERSION.RELEASE}").put("device_model", Build.MODEL.take(80))
            .put("metadata", JSONObject().put("platform", "android").put("kind", kind))
        return JSONObject().put("id", id).put("created", now).put("kind", kind).put("state", "queued")
            .put("any_network", anyNetwork).put("images", JSONArray(images.map { it.name }))
            .put("manifest", JSONObject().put("problem", boundedText(C07EntryRedactor.redact(message), 7_000))
                .put("locale", Locale.getDefault().toLanguageTag()).put("events", JSONArray().put(event)))
    }

    suspend fun flush(reportID: String? = null): Boolean {
        val rows = synchronized(gate) { records().filter {
            it.optString("state") == "queued" && (reportID == null || it.optString("id") == reportID)
        }.sortedBy { it.getJSONArray("images").length() > 0 } }
        for (row in rows) flushOne(row.getString("id"), row.getJSONArray("images").length() > 0)
        refresh()
        return synchronized(gate) { records().none { it.optString("state") == "queued" &&
            (reportID == null || it.optString("id") == reportID) } }
    }

    private suspend fun flushOne(id: String, hasAttachments: Boolean): Unit = uploadLanes.withPermit(hasAttachments) {
        val row = synchronized(gate) { read(id)?.takeIf { it.optString("state") == "queued" } }
            ?: return@withPermit
        if (row.getString("kind") != "manual" && !preferences.getBoolean("automatic", false)) return@withPermit
        val images = row.getJSONArray("images")
        if (images.length() > 0 && !row.optBoolean("any_network") && !onWifi()) {
            synchronized(gate) { read(row.getString("id"))?.takeIf { it.optString("state") == "queued" }
                ?.let { save(it.put("error", "waiting_wifi")) } }
            return@withPermit // A screenshot must not block later text-only reports.
        }
        val attempts = row.optInt("attempts", 0)
        val session = ReportUploadSession()
        val admitted = synchronized(gate) {
            val current = read(row.getString("id"))
            when {
                current == null || current.optString("state") != "queued" -> false
                row.getString("kind") != "manual" && !preferences.getBoolean("automatic", false) -> false
                attempts >= 5 -> {
                    save(row.put("state", "failed").put("error", "retry_limit"))
                    false
                }
                else -> {
                    row.remove("error"); save(row.put("attempts", attempts + 1))
                    activeUploads[id] = session
                    true
                }
            }
        }
        if (!admitted) return@withPermit
        try {
            refresh() // Clear the previous attempt's error before showing new progress.
            val receipt = withContext(Dispatchers.IO) { upload(row, session) }
            synchronized(gate) {
                // A concurrent opt-out/removal must not recreate a deleted report.
                if (allowsPublication(id, session)) {
                    row.put("state", "sent").put("report_id", receipt).remove("error")
                    save(row)
                    for (index in 0 until images.length()) File(root, images.getString(index)).delete()
                }
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: ReportReceiptRejected) {
            synchronized(gate) {
                if (allowsPublication(id, session))
                    save(row.put("state", "failed").put("error", "invalid_receipt"))
            }
        }
        catch (failure: ReportRejected) {
            synchronized(gate) {
                if (allowsPublication(id, session)) save(row.put("state", "failed").put("error", failure.code))
            }
        } catch (failure: Exception) {
            synchronized(gate) {
                if (allowsPublication(id, session))
                    save(row.put("state", if (attempts + 1 >= 5) "failed" else "queued")
                        .put("error", when (failure) {
                            is ReportTransportFailure -> failure.code
                            is java.net.UnknownHostException -> "network_dns"
                            is java.io.InterruptedIOException -> "network_timeout"
                            is javax.net.ssl.SSLException -> "network_tls"
                            else -> "network_connection"
                        }))
            }
        } finally {
            synchronized(gate) { if (activeUploads[id] === session) activeUploads.remove(id) }
            refresh()
        }
    }

    private suspend fun upload(row: JSONObject, session: ReportUploadSession): String {
        val id = row.getString("id")
        try {
            session.checkActive()
            val names = row.getJSONArray("images")
            val images = (0 until names.length()).map { File(root, names.getString(it)) }
            // Previously queued reports keep their identity and images across
            // upgrades. Reduce old oversized attachments before resuming them.
            val budget = if (images.isEmpty()) ReportScreenshot.OUTPUT_LIMIT else ReportScreenshot.attachmentBudget(images.size)
            for (image in images) if (image.length() > budget) {
                session.checkActive()
                val temporary = File(root, "${UUID.randomUUID()}.jpg")
                try {
                    ReportScreenshot.prepare(image.inputStream(), File(root, "${UUID.randomUUID()}.import"), temporary, budget)
                    synchronized(gate) {
                        // Removal/opt-out can win during compression. Do not
                        // recreate an attachment after its report was deleted.
                        session.checkActive()
                        java.nio.file.Files.move(temporary.toPath(), image.toPath(),
                            java.nio.file.StandardCopyOption.ATOMIC_MOVE, java.nio.file.StandardCopyOption.REPLACE_EXISTING)
                    }
                } finally { temporary.delete() }
            }
            val (status, data) = transport.post(ENDPOINT, row.getJSONObject("manifest").toString(), images, session) { bytes, total ->
                synchronized(gate) {
                    session.checkActive()
                    transfers[id] = bytes to total
                    mutable.value = mutable.value.copy(reports = mutable.value.reports.map {
                        if (it.id == id) it.copy(transferred = bytes, transferTotal = total, uploading = true) else it
                    })
                }
            }
            if (status == 429 || status >= 500) throw ReportTransportFailure("http_$status")
            if (status !in 200..299) throw ReportRejected(ReportResponsePolicy.rejectionCode(status, data))
            val receipt = try { JSONObject(data) } catch (_: org.json.JSONException) { throw ReportReceiptRejected() }
            val reportID = receipt.optString("report_id")
            val eventID = row.getJSONObject("manifest").getJSONArray("events").getJSONObject(0).getString("client_event_id")
            // One event is submitted per report. Fresh accepted IDs are server
            // storage IDs; duplicate IDs echo client_event_id (the server contract).
            val accepted = receipt.optJSONArray("accepted")
            val duplicates = receipt.optJSONArray("duplicates")
            val rejected = receipt.optJSONArray("rejected")
            val fresh = accepted?.length() == 1 &&
                accepted.optString(0).matches(Regex("[A-Za-z0-9_-]{8,128}"))
            val duplicate = duplicates?.let { ids ->
                (0 until ids.length()).any { ids.optString(it) == eventID }
            } == true
            if (!reportID.matches(Regex("[A-Za-z0-9_-]{8,128}")) ||
                rejected == null || rejected.length() != 0 || !(fresh || duplicate)) throw ReportReceiptRejected()
            return reportID
        } finally { synchronized(gate) { transfers.remove(id) }; refresh() }
    }

    fun retry(id: String) {
        val reset = synchronized(gate) { read(id)?.takeIf { it.optString("state") == "failed" }?.let {
            save(it.put("state", "queued").put("attempts", 0).apply { remove("error") })
            true
        } ?: false }
        refresh()
        // An explicit retry must not be lost behind the previous cancelled
        // attempt's still-settling WorkManager chain.
        if (reset) enqueue(replaceID = id)
    }

    /** Stop this attempt and its retry work, retaining the original manifest
     * and attachments for an explicit retry. Never revoke a received report. */
    fun cancel(id: String) {
        synchronized(gate) {
            val row = read(id) ?: return@synchronized
            if (row.optString("state") != "queued") return@synchronized
            uploadAdmissions.remove(id)
            activeUploads.remove(id)?.cancel()
            // Enqueue cancellation before publishing the retryable row. A
            // later explicit retry enqueues its replacement after this work.
            runCatching { WorkManager.getInstance(context).cancelUniqueWork(uploadWorkName(id)) }
            save(row.put("state", "failed").put("error", "upload_cancelled"))
            transfers.remove(id)
        }
        refresh()
    }

    /** Caller holds gate, so cancellation and terminal publication linearize. */
    private fun allowsPublication(id: String, session: ReportUploadSession): Boolean =
        session.allowsPublication(activeUploads[id], read(id)?.optString("state"))

    fun remove(id: String) { synchronized(gate) { read(id)?.let(::removeRecord) }; refresh() }
    private fun removeRecord(row: JSONObject) {
        val id = row.getString("id")
        uploadAdmissions.remove(id)
        activeUploads.remove(id)?.cancel()
        transfers.remove(id)
        if (row.optString("state") == "queued") {
            runCatching { WorkManager.getInstance(context).cancelUniqueWork(uploadWorkName(id)) }
        }
        val images = row.optJSONArray("images") ?: JSONArray()
        for (i in 0 until images.length()) File(root, images.getString(i)).delete()
        AtomicFile(file(id)).delete()
    }
    private fun file(id: String): File { UUID.fromString(id); return File(root, "$id.json") }
    private fun read(id: String): JSONObject? = runCatching {
        val target = file(id)
        require(target.length() <= 65_536)
        JSONObject(AtomicFile(target).openRead().bufferedReader().use { it.readText() }).also { row ->
            require(row.getString("id") == id && row.getLong("created") > 0)
            require(row.getString("kind") in setOf("manual", "app_fault"))
            require(row.getString("state") in setOf("queued", "sent", "failed"))
            row.getJSONObject("manifest").getJSONArray("events")
            val images = row.getJSONArray("images")
            require(images.length() <= 4)
            for (index in 0 until images.length()) require(
                images.getString(index).matches(Regex("[a-f0-9-]{36}-[0-3]\\.jpg")))
        }
    }.getOrNull()
    private fun records(): List<JSONObject> = root.listFiles().orEmpty()
        .filter { it.name.endsWith(".json") }.mapNotNull { read(it.name.removeSuffix(".json")) }
        .sortedBy { it.optLong("created") }
    private fun save(row: JSONObject) {
        root.mkdirs()
        val others = records().filter { it.getString("id") != row.getString("id") }
        require(others.count { it.optString("state") != "sent" } < 20)
        if (!file(row.getString("id")).exists())
            require(root.walkTopDown().filter { it.isFile }.sumOf { it.length() } <= 24L * 1_024 * 1_024)
        others.filter { it.optString("state") == "sent" }.dropLast(49).forEach(::removeRecord)
        val atomic = AtomicFile(file(row.getString("id")))
        val stream = atomic.startWrite()
        try { stream.write(row.toString().toByteArray()); atomic.finishWrite(stream) }
        catch (error: Exception) { atomic.failWrite(stream); throw error }
    }
    private fun refresh() { synchronized(gate) {
        mutable.value = DiagnosticReportingState(preferences.getBoolean("automatic", false), records().map {
            DiagnosticReportRow(it.getString("id"), it.getString("kind"), it.getString("state"),
                it.optString("report_id").takeIf(String::isNotEmpty), it.optString("error").takeIf(String::isNotEmpty),
                it.getJSONArray("images").length(), transfers[it.getString("id")]?.first ?: 0,
                transfers[it.getString("id")]?.second ?: 0, transfers.containsKey(it.getString("id")))
        })
    } }
    private fun onWifi(): Boolean {
        val manager = context.getSystemService(ConnectivityManager::class.java)
        return manager.getNetworkCapabilities(manager.activeNetwork)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
    }
    private fun enqueue(replaceID: String? = null) {
        // Each report owns its retry. A waiting Wi-Fi attachment or an older
        // retry backoff must not delay newly submitted text feedback.
        synchronized(gate) {
            val work = runCatching { WorkManager.getInstance(context) }.getOrNull()
            val autoAllowed = currentConsentRevision() != null
            for (row in records()) {
                if (row.optString("state") != "queued" || (!autoAllowed && row.optString("kind") != "manual")) continue
                val id = row.getString("id")
                if (activeUploads.containsKey(id) ||
                    (uploadAdmissions.containsKey(id) && id != replaceID)) continue
                val request = OneTimeWorkRequestBuilder<DiagnosticReportWorker>()
                    .setInputData(workDataOf("report_id" to id))
                    .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                    .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
                    .build()
                uploadAdmissions[id] = request.id
                runCatching {
                    val result = checkNotNull(work).enqueueUniqueWork(uploadWorkName(id),
                        if (id == replaceID) ExistingWorkPolicy.REPLACE else ExistingWorkPolicy.KEEP,
                        request).result
                    result.addListener({
                        val accepted = runCatching { result.get() }.isSuccess
                        finishUploadAdmission(id, request.id, accepted)
                    }, Executor { it.run() })
                }.onFailure {
                    finishUploadAdmission(id, request.id, accepted = false)
                }
            }
        }
    }

    private fun finishUploadAdmission(id: String, requestID: UUID, accepted: Boolean) {
        val changed = synchronized(gate) {
            // A cancelled attempt or revoked consent cannot settle a newer record.
            if (uploadAdmissions[id] != requestID) return
            uploadAdmissions.remove(id)
            if (accepted || activeUploads.containsKey(id)) return
            val current = read(id)?.takeIf { it.optString("state") == "queued" } ?: return
            runCatching { save(current.put("state", "failed").put("error", "upload_schedule_failed")) }
                .isSuccess
        }
        if (changed) refresh()
    }

    private fun uploadWorkName(id: String): String = "floe.diagnostics.upload.$id"
    private class ReportTransportFailure(val code: String) : java.io.IOException()
    private class ReportReceiptRejected : Exception()
    private class ReportRejected(val code: String) : Exception()
    companion object {
        private const val ENDPOINT = "https://www.floe-agent.com/api/v1/public/reports"
        private fun boundedText(value: String, maxBytes: Int): String {
            var size = 0
            val result = StringBuilder()
            val points = value.codePoints().iterator()
            while (points.hasNext()) {
                val point = points.nextInt()
                val chars = String(Character.toChars(point))
                val count = chars.toByteArray(Charsets.UTF_8).size
                if (size + count > maxBytes) break
                result.append(chars); size += count
            }
            return result.toString()
        }
        private fun sha256(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    }
}

class DiagnosticReportWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        val reporter = (applicationContext as? FloeApplication)?.diagnosticReporter ?: return Result.failure()
        return if (reporter.flush(inputData.getString("report_id"))) Result.success() else Result.retry()
    }
}
