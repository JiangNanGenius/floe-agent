// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.paireddraft

import java.io.File
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/**
 * Durable, pairing-scoped journal under app-private `noBackupFilesDir`.
 * Missing files mean an empty ledger; corrupt or unwritable files fail closed
 * with [PairedDraftFailure.PersistenceFailed] so a disk error is never mistaken
 * for "no grants" or a confirmed revocation.
 */
internal class FilePairedDraftStore(private val root: File) : PairedDraftStore {
    private val lock = Any()
    private val routesFile = File(root, "routes.json")

    override fun routes(): List<PairedDraftRoute> = synchronized(lock) {
        val array = readJsonArray(routesFile) ?: return emptyList()
        if (array.length() > MAX_ROUTES) fail()
        (0 until array.length()).map { index ->
            val row = array.get(index) as? JSONObject ?: fail()
            val project = PairedDraftWire.canonicalUuid(PairedDraftWire.optionalString(row, "project")) ?: fail()
            val local = PairedDraftWire.optionalString(row, "local")?.takeIf { it.isNotBlank() } ?: fail()
            val remote = PairedDraftWire.optionalString(row, "remote")?.takeIf { it.isNotBlank() } ?: fail()
            PairedDraftRoute(project, local, remote)
        }.distinct()
    }

    override fun addRoute(route: PairedDraftRoute) = synchronized(lock) {
        val existing = routes()
        if (route in existing) return
        if (existing.size >= MAX_ROUTES) fail()
        val next = existing + route
        writeJsonArray(
            routesFile,
            JSONArray(next.map { row ->
                JSONObject()
                    .put("project", row.projectId)
                    .put("local", row.localId)
                    .put("remote", row.remotePeerId)
            }),
        )
    }

    override fun autoFollowUpEnabled(accountDigest: String): Boolean = synchronized(lock) {
        val file = accountFile(accountDigest, "preferences.json")
        val json = readJsonObject(file) ?: return false
        PairedDraftWire.optionalBoolean(json, "autoFollowUpEnabled") ?: false
    }

    override fun setAutoFollowUpEnabled(accountDigest: String, enabled: Boolean) = synchronized(lock) {
        writeJsonObject(
            accountFile(accountDigest, "preferences.json"),
            JSONObject().put("version", 1).put("autoFollowUpEnabled", enabled),
        )
    }

    override fun authorizations(accountDigest: String): List<PairedDraftAuthorization> = synchronized(lock) {
        val array = readJsonArray(accountFile(accountDigest, "authorizations.json")) ?: return emptyList()
        if (array.length() > MAX_RULES) fail()
        (0 until array.length()).map { index ->
            val row = array.get(index) as? JSONObject ?: fail()
            PairedDraftAuthorization(
                projectId = PairedDraftWire.canonicalUuid(PairedDraftWire.optionalString(row, "projectID")) ?: fail(),
                projectName = PairedDraftWire.optionalString(row, "projectName") ?: fail(),
                workspaceId = PairedDraftWire.canonicalUuid(PairedDraftWire.optionalString(row, "workspaceID")) ?: fail(),
                ruleId = PairedDraftWire.canonicalUuid(PairedDraftWire.optionalString(row, "ruleID")) ?: fail(),
                ruleVersion = PairedDraftWire.optionalInt64(row, "ruleVersion")?.takeIf { it >= 1 } ?: fail(),
                watchPath = PairedDraftWire.optionalString(row, "watchPath")?.takeIf(PairedDraftWire::isSafeWatchPath) ?: fail(),
                intervalSeconds = PairedDraftWire.optionalInt64(row, "intervalSeconds")
                    ?.takeIf(PairedDraftWire::validInterval) ?: fail(),
                expiresAtMillis = PairedDraftWire.optionalInt64(row, "expiresAt")?.takeIf { it > 0 } ?: fail(),
                ownerLabel = PairedDraftWire.optionalString(row, "ownerLabel") ?: fail(),
                isPaused = PairedDraftWire.optionalBoolean(row, "isPaused") ?: fail(),
                isRevoked = PairedDraftWire.optionalBoolean(row, "isRevoked") ?: fail(),
                pendingRevocation = PairedDraftWire.optionalBoolean(row, "pendingRevocation") ?: fail(),
                pendingRegistration = PairedDraftWire.optionalBoolean(row, "pendingRegistration") ?: false,
                pairingDigest = PairedDraftWire.optionalString(row, "pairingDigest")
                    ?.takeIf(PairedDraftWire::validDigest) ?: fail(),
                confirmedAtMillis = PairedDraftWire.optionalInt64(row, "confirmedAt")?.takeIf { it > 0 } ?: fail(),
                updatedAtMillis = PairedDraftWire.optionalInt64(row, "updatedAt")?.takeIf { it > 0 } ?: fail(),
            )
        }
    }

    override fun saveAuthorizations(accountDigest: String, records: List<PairedDraftAuthorization>) = synchronized(lock) {
        if (records.size > MAX_RULES) fail()
        writeJsonArray(
            accountFile(accountDigest, "authorizations.json"),
            JSONArray(records.map { record ->
                JSONObject()
                    .put("projectID", record.projectId)
                    .put("projectName", record.projectName)
                    .put("workspaceID", record.workspaceId)
                    .put("ruleID", record.ruleId)
                    .put("ruleVersion", record.ruleVersion)
                    .put("watchPath", record.watchPath)
                    .put("intervalSeconds", record.intervalSeconds)
                    .put("expiresAt", record.expiresAtMillis)
                    .put("ownerLabel", record.ownerLabel)
                    .put("isPaused", record.isPaused)
                    .put("isRevoked", record.isRevoked)
                    .put("pendingRevocation", record.pendingRevocation)
                    .put("pendingRegistration", record.pendingRegistration)
                    .put("pairingDigest", record.pairingDigest)
                    .put("confirmedAt", record.confirmedAtMillis)
                    .put("updatedAt", record.updatedAtMillis)
            }),
        )
    }

    override fun updateAuthorizations(
        accountDigest: String,
        transform: (List<PairedDraftAuthorization>) -> List<PairedDraftAuthorization>,
    ): List<PairedDraftAuthorization> = synchronized(lock) {
        val next = transform(authorizations(accountDigest))
        saveAuthorizations(accountDigest, next)
        next
    }

    override fun continuations(accountDigest: String): List<ContinuationSubmissionRecord> = synchronized(lock) {
        val array = readJsonArray(accountFile(accountDigest, "continuations.json")) ?: return emptyList()
        if (array.length() > MAX_CONTINUATIONS) fail()
        (0 until array.length()).map { index ->
            val row = array.get(index) as? JSONObject ?: fail()
            ContinuationSubmissionRecord(
                taskId = PairedDraftWire.canonicalUuid(PairedDraftWire.optionalString(row, "taskID")) ?: fail(),
                projectId = PairedDraftWire.canonicalUuid(PairedDraftWire.optionalString(row, "projectID")) ?: fail(),
                projectName = PairedDraftWire.optionalString(row, "projectName") ?: fail(),
                workspaceId = PairedDraftWire.canonicalUuid(PairedDraftWire.optionalString(row, "workspaceID")) ?: fail(),
                sourcePath = PairedDraftWire.optionalString(row, "sourcePath")
                    ?.takeIf(PairedDraftWire::isMarkdownPath) ?: fail(),
                sourceSha256 = PairedDraftWire.optionalString(row, "sourceSHA256")
                    ?.takeIf(PairedDraftWire::validDigest) ?: fail(),
                title = PairedDraftWire.optionalString(row, "title") ?: fail(),
                requireConfirmation = PairedDraftWire.optionalBoolean(row, "requireConfirmation") ?: fail(),
                createdAtMillis = PairedDraftWire.optionalInt64(row, "createdAt")?.takeIf { it > 0 } ?: fail(),
            )
        }
    }

    override fun saveContinuations(accountDigest: String, records: List<ContinuationSubmissionRecord>) = synchronized(lock) {
        if (records.size > MAX_CONTINUATIONS) fail()
        writeJsonArray(
            accountFile(accountDigest, "continuations.json"),
            JSONArray(records.map { record ->
                JSONObject()
                    .put("taskID", record.taskId)
                    .put("projectID", record.projectId)
                    .put("projectName", record.projectName)
                    .put("workspaceID", record.workspaceId)
                    .put("sourcePath", record.sourcePath)
                    .put("sourceSHA256", record.sourceSha256)
                    .put("title", record.title)
                    .put("requireConfirmation", record.requireConfirmation)
                    .put("createdAt", record.createdAtMillis)
            }),
        )
    }

    override fun updateContinuations(
        accountDigest: String,
        transform: (List<ContinuationSubmissionRecord>) -> List<ContinuationSubmissionRecord>,
    ): List<ContinuationSubmissionRecord> = synchronized(lock) {
        val next = transform(continuations(accountDigest))
        saveContinuations(accountDigest, next)
        next
    }

    override fun writeContinuationSnapshot(accountDigest: String, taskId: String, bytes: ByteArray) = synchronized(lock) {
        if (bytes.isEmpty() || bytes.size > PairedDraftWire.MAXIMUM_NOTES_BYTES) fail()
        writeAtomic(snapshotFile(accountDigest, taskId), bytes)
    }

    override fun readContinuationSnapshot(accountDigest: String, taskId: String): ByteArray? = synchronized(lock) {
        val file = snapshotFile(accountDigest, taskId)
        val bytes = readBounded(file, PairedDraftWire.MAXIMUM_NOTES_BYTES) ?: return null
        if (bytes.isEmpty()) fail()
        bytes
    }

    private fun accountFile(accountDigest: String, name: String): File {
        if (!PairedDraftWire.validDigest(accountDigest)) fail()
        return File(File(root, "accounts/$accountDigest"), name)
    }

    private fun snapshotFile(accountDigest: String, taskId: String): File {
        if (PairedDraftWire.canonicalUuid(taskId) != taskId) fail()
        return File(accountFile(accountDigest, "continuations"), "$taskId.md")
    }

    private fun readJsonObject(file: File): JSONObject? {
        val bytes = readBounded(file, MAX_JSON_BYTES) ?: return null
        return try {
            JSONObject(bytes.decodeToString(throwOnInvalidSequence = true))
        } catch (_: Exception) {
            fail()
        }
    }

    private fun readJsonArray(file: File): JSONArray? {
        val bytes = readBounded(file, MAX_JSON_BYTES) ?: return null
        return try {
            JSONArray(bytes.decodeToString(throwOnInvalidSequence = true))
        } catch (_: Exception) {
            fail()
        }
    }

    private fun readBounded(file: File, maxBytes: Int): ByteArray? {
        val input = try {
            file.inputStream()
        } catch (_: FileNotFoundException) {
            if (file.exists()) fail()
            return null
        } catch (_: Exception) {
            fail()
        }
        return input.use {
            val size = it.channel.size()
            if (size !in 1L..maxBytes.toLong()) fail()
            val bytes = ByteArray(size.toInt())
            try {
                java.io.DataInputStream(it).readFully(bytes)
            } catch (_: Exception) {
                fail()
            }
            bytes
        }
    }

    private fun writeJsonObject(file: File, value: JSONObject) = writeAtomic(file, value.toString().encodeToByteArray())

    private fun writeJsonArray(file: File, value: JSONArray) = writeAtomic(file, value.toString().encodeToByteArray())

    private fun writeAtomic(file: File, bytes: ByteArray) {
        if (bytes.size > MAX_JSON_BYTES) fail()
        val parent = file.parentFile ?: fail()
        if (!parent.exists() && !parent.mkdirs() && !parent.isDirectory) fail()
        val temp = File(parent, ".${file.name}.${UUID.randomUUID()}.tmp")
        try {
            FileOutputStream(temp).use { output ->
                temp.setReadable(false, false)
                temp.setWritable(false, false)
                temp.setReadable(true, true)
                temp.setWritable(true, true)
                output.write(bytes)
                output.fd.sync()
            }
            if (!temp.renameTo(file)) {
                Files.move(temp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING)
            }
        } catch (_: Exception) {
            fail()
        } finally {
            if (temp.exists()) temp.delete()
        }
    }

    private fun fail(): Nothing = throw PairedDraftFailure.PersistenceFailed

    private companion object {
        const val MAX_JSON_BYTES = 1_048_576
        const val MAX_ROUTES = 500
        const val MAX_RULES = PairedDraftWire.MAXIMUM_RULES_PER_CLIENT
        const val MAX_CONTINUATIONS = 500
    }
}
