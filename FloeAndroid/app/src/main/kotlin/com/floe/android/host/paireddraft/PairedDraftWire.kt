// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.paireddraft

import java.security.MessageDigest
import java.util.Locale
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/**
 * Exact `BridgeWire` / `BridgeProjectFollowUp` v1 codec and validators.
 * Only `quoteDraft` exists; notes and titles are untrusted data.
 */
internal object PairedDraftWire {
    const val CAPABILITY = "projectFollowUpV1"
    const val PROTOCOL_REVISION = 1
    const val ACTION_QUOTE_DRAFT = "quoteDraft"
    const val MAXIMUM_NOTES_BYTES = 256 * 1024
    const val MAXIMUM_DRAFT_BYTES = 512 * 1024
    const val MAXIMUM_TITLE_BYTES = 160
    const val MAXIMUM_OWNER_LABEL_BYTES = 80
    const val MAXIMUM_PATH_BYTES = 1_024
    const val MINIMUM_INTERVAL_SECONDS = 60L
    const val MAXIMUM_INTERVAL_SECONDS = 7 * 24 * 3_600L
    const val MAXIMUM_EXPIRY_HORIZON_MILLIS = 90L * 24 * 3_600 * 1_000
    const val MAXIMUM_RULES_PER_CLIENT = 32
    const val MAXIMUM_LINE_ITEMS = 200
    const val MAXIMUM_TASKS_PER_QUERY = 100
    const val INTERNAL_DIRECTORY = ".floe/project-follow-up"

    private val hostDependencyDirectories = setOf(
        "node_modules", ".venv", ".floe-env", ".floe-node", "__pycache__",
        ".build", ".pytest_cache", ".mypy_cache", ".ruff_cache",
    )
    private val secretExactNames = setOf(
        ".netrc", ".npmrc", ".pypirc", ".git-credentials", ".htpasswd",
    )
    private val secretPrefixes = listOf(".env", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", ".pgpass")
    private val secretExtensions = setOf("pem", "key", "keystore", "p12", "pfx", "jks")
    private val secretDirectories = setOf(".ssh", ".aws", ".gnupg")

    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return buildString(64) {
            for (byte in digest) {
                val value = byte.toInt() and 0xff
                append(HEX[value ushr 4])
                append(HEX[value and 0x0f])
            }
        }
    }

    fun canonicalUuid(value: String?): String? {
        if (value == null) return null
        val parsed = try {
            UUID.fromString(value)
        } catch (_: IllegalArgumentException) {
            return null
        }
        return parsed.toString().uppercase(Locale.US)
    }

    fun newTaskId(): String = UUID.randomUUID().toString().uppercase(Locale.US)

    /** `sha256("device-draft-v1/<remotePeer>/<localDevice>/<project>")`. */
    fun accountDigest(peerId: String, localId: String, projectId: String): String =
        sha256Hex("device-draft-v1/$peerId/$localId/$projectId".encodeToByteArray())

    /** `sha256("device-draft-v1/<localDevice>/<project>")`, equal to Mac's `ownerClientID`. */
    fun ownerClientId(localId: String, projectId: String): String =
        sha256Hex("device-draft-v1/$localId/$projectId".encodeToByteArray())

    fun draftPath(taskId: String): String = "$INTERNAL_DIRECTORY/drafts/$taskId.md"
    fun receiptPath(taskId: String): String = "$INTERNAL_DIRECTORY/receipts/$taskId.json"

    fun validDigest(value: String?): Boolean =
        value != null && value.length == 64 && value.all { it in '0'..'9' || it in 'a'..'f' }

    fun validShortText(value: String, maximumBytes: Int): Boolean {
        val trimmed = value.trim()
        return trimmed.isNotEmpty() && trimmed.encodeToByteArray().size <= maximumBytes &&
            trimmed.none { it.isISOControl() }
    }

    fun validProjectId(value: String): Boolean =
        validShortText(value, 128) && !value.contains('/') && !value.contains('\\')

    fun validWorkspaceId(value: String): Boolean =
        value.isNotEmpty() && value.encodeToByteArray().size <= 128 && value != "." && value != ".." &&
            value.all { it.isLetterOrDigit() || it == '-' || it == '_' || it == '.' }

    /** Removes control characters, trims, and truncates on a UTF-8 boundary to 160 bytes. */
    fun sanitizedTitle(value: String, fallback: String): String? {
        val cleaned = value.filterNot { it.isISOControl() }.trim()
        if (cleaned.isEmpty()) return fallback.takeIf { validShortText(it, MAXIMUM_TITLE_BYTES) }
        return truncateUtf8(cleaned, MAXIMUM_TITLE_BYTES).takeIf { validShortText(it, MAXIMUM_TITLE_BYTES) }
    }

    fun truncateUtf8(value: String, maximumBytes: Int): String {
        if (value.encodeToByteArray().size <= maximumBytes) return value
        val builder = StringBuilder()
        var used = 0
        var index = 0
        while (index < value.length) {
            val codePoint = value.codePointAt(index)
            val charCount = Character.charCount(codePoint)
            val char = value.substring(index, index + charCount)
            val size = char.encodeToByteArray().size
            if (used + size > maximumBytes) break
            builder.append(char)
            used += size
            index += charCount
        }
        return builder.toString()
    }

    /** Lexical workspace-relative check shared by source files and watch folders. */
    fun validRelativePath(path: String, allowRoot: Boolean = false): Boolean {
        if (allowRoot && path == ".") return true
        if (path.isEmpty() || path.encodeToByteArray().size > MAXIMUM_PATH_BYTES ||
            path.startsWith("/") || path.startsWith("~") || path.contains('\\') ||
            path.contains('\u0000') || path.endsWith("/")
        ) return false
        return path.split('/').all { part ->
            part.isNotEmpty() && part != "." && part != ".." && !part.startsWith(".") &&
                part.none { it.isISOControl() }
        }
    }

    fun isSecretPath(path: String): Boolean {
        val components = path.split('/').filter { it.isNotEmpty() }
        if (components.any { it in secretDirectories }) return true
        val name = components.lastOrNull()?.lowercase(Locale.US) ?: return false
        if (name in secretExactNames) return true
        if (secretPrefixes.any { name.startsWith(it) }) return true
        val ext = name.substringAfterLast('.', "").takeIf { it != name } ?: ""
        if (ext in secretExtensions) return true
        val gitIndex = components.lastIndexOf(".git")
        if (gitIndex >= 0 && gitIndex < components.lastIndex) {
            val inside = components[gitIndex + 1]
            if (inside == "config" || inside == "credentials") return true
        }
        return false
    }

    fun isSafeWorkspacePath(path: String, allowRoot: Boolean = false): Boolean {
        if (!validRelativePath(path, allowRoot)) return false
        if (allowRoot && path == ".") return true
        if (path == ".floe" || path.startsWith(".floe/")) return false
        val components = path.split('/')
        if (components.any { it in hostDependencyDirectories }) return false
        if (listOf(".floe/terminal", ".floe/remote-sync", ".floe/migrations").any {
                path == it || path.startsWith("$it/")
            }
        ) return false
        return !isSecretPath("/$path")
    }

    fun isMarkdownPath(path: String): Boolean {
        if (!isSafeWorkspacePath(path)) return false
        val name = path.substringAfterLast('/')
        val ext = name.substringAfterLast('.', "").lowercase(Locale.US)
        return ext == "md" || ext == "markdown"
    }

    fun isSafeWatchPath(path: String): Boolean = isSafeWorkspacePath(path, allowRoot = true)

    fun validInterval(seconds: Long): Boolean =
        seconds in MINIMUM_INTERVAL_SECONDS..MAXIMUM_INTERVAL_SECONDS

    fun validExpiry(expiresAtMillis: Long, nowMillis: Long): Boolean =
        expiresAtMillis > nowMillis && expiresAtMillis - nowMillis <= MAXIMUM_EXPIRY_HORIZON_MILLIS

    fun validCurrency(value: String): Boolean =
        value.length == 3 && value.all { it in 'A'..'Z' }

    fun parseDecimal(text: String): Double? {
        val cleaned = text.replace(",", "").trim()
        if (cleaned.isEmpty() || cleaned.encodeToByteArray().size > 32) return null
        val value = cleaned.toDoubleOrNull() ?: return null
        return value.takeIf { it.isFinite() && kotlin.math.abs(it) <= 1_000_000_000_000.0 }
    }

    fun decimal(value: Double): String {
        if (!value.isFinite()) return "0"
        if (value.roundToLongExact() != null) return value.toLong().toString()
        var text = String.format(Locale.US, "%.4f", value)
        while (text.endsWith("0")) text = text.dropLast(1)
        if (text.endsWith(".")) text = text.dropLast(1)
        return text
    }

    private fun Double.roundToLongExact(): Long? =
        takeIf { it == kotlin.math.round(it) && kotlin.math.abs(it) < 9_007_199_254_740_992.0 }?.toLong()

    // MARK: - Request builders

    fun submitRequest(
        taskId: String,
        projectId: String,
        sourcePath: String,
        notes: ByteArray,
        title: String,
        requireConfirmation: Boolean = false,
    ): JSONObject {
        if (canonicalUuid(taskId) != taskId || canonicalUuid(projectId) != projectId ||
            !isMarkdownPath(sourcePath) || notes.isEmpty() || notes.size > MAXIMUM_NOTES_BYTES
        ) throw PairedDraftFailure.UnsafePath
        val markdown = try {
            notes.decodeToString(throwOnInvalidSequence = true)
        } catch (_: Exception) {
            throw PairedDraftFailure.UnsafePath
        }
        val fallback = sourcePath.substringAfterLast('/').substringBeforeLast('.')
        val cleanTitle = sanitizedTitle(title, fallback) ?: throw PairedDraftFailure.UnsafePath
        return JSONObject()
            .put("version", PROTOCOL_REVISION)
            .put("taskID", taskId)
            .put("projectID", projectId)
            .put("workspaceID", projectId)
            .put("action", ACTION_QUOTE_DRAFT)
            .put("sourcePath", sourcePath)
            .put("sourceSHA256", sha256Hex(notes))
            .put("title", cleanTitle)
            .put("requireConfirmation", requireConfirmation)
            .put("markdown", markdown)
    }

    fun ruleSaveRequest(
        ruleId: String,
        version: Long,
        projectId: String,
        ownerLabel: String,
        watchPath: String,
        intervalSeconds: Long,
        expiresAtMillis: Long,
        isPaused: Boolean = false,
        nowMillis: Long = System.currentTimeMillis(),
    ): JSONObject {
        val cleanLabel = sanitizedTitle(ownerLabel, "Mac")
            ?.takeIf { it.encodeToByteArray().size <= MAXIMUM_OWNER_LABEL_BYTES }
            ?: throw PairedDraftFailure.UnsafePath
        if (canonicalUuid(ruleId) != ruleId || canonicalUuid(projectId) != projectId ||
            version < 1 || version > 1_000_000 || !isSafeWatchPath(watchPath) ||
            !validInterval(intervalSeconds) || !validExpiry(expiresAtMillis, nowMillis)
        ) throw PairedDraftFailure.UnsafePath
        return JSONObject()
            .put("version", PROTOCOL_REVISION)
            .put("ruleID", ruleId)
            .put("ruleVersion", version)
            .put("projectID", projectId)
            .put("workspaceID", projectId)
            .put("action", ACTION_QUOTE_DRAFT)
            .put("ownerLabel", cleanLabel)
            .put("watchPath", watchPath)
            .put("intervalSeconds", intervalSeconds)
            .put("expiresAt", expiresAtMillis)
            .put("isPaused", isPaused)
    }

    fun encodeEnvelope(projectId: String, action: String, input: JSONObject): ByteArray {
        if (canonicalUuid(projectId) != projectId) throw PairedDraftFailure.UnsafePath
        val envelope = JSONObject()
            .put("version", PROTOCOL_REVISION)
            .put("projectID", projectId)
            .put("action", action)
            .put("input", input)
        return canonicalJson(envelope).encodeToByteArray()
    }

    // MARK: - Strict wire parsers

    fun parseTask(payload: JSONObject): PairedDraftTask {
        val id = canonicalUuid(requiredString(payload, "taskID")) ?: invalid()
        val projectId = requiredString(payload, "projectID").takeIf(::validProjectId) ?: invalid()
        val workspaceId = requiredString(payload, "workspaceID").takeIf(::validWorkspaceId) ?: invalid()
        val owner = requiredString(payload, "ownerClientID").takeIf(::validDigest) ?: invalid()
        if (requiredString(payload, "action") != ACTION_QUOTE_DRAFT) invalid()
        val source = parseTaskSource(requiredObject(payload, "source"))
        val sourcePath = requiredString(payload, "sourcePath").takeIf(::isMarkdownPath) ?: invalid()
        val sourceSha = requiredString(payload, "sourceSHA256").takeIf(::validDigest) ?: invalid()
        val title = requiredString(payload, "title").takeIf { validShortText(it, MAXIMUM_TITLE_BYTES) } ?: invalid()
        val state = PairedDraftTaskState.fromWire(requiredString(payload, "state")) ?: invalid()
        val created = requiredInt64(payload, "createdAt").takeIf { it > 0 } ?: invalid()
        val updated = requiredInt64(payload, "updatedAt").takeIf { it > 0 } ?: invalid()
        val confirmed = optionalPositiveMillis(payload, "confirmedAt")
        val cancelled = optionalPositiveMillis(payload, "cancelledAt")
        val draftPath = optionalString(payload, "draftRelativePath")
        if (draftPath != null && draftPath != draftPath(id)) invalid()
        val receiptPath = optionalString(payload, "receiptRelativePath")
        if (receiptPath != null && receiptPath != receiptPath(id)) invalid()
        val draftSha = optionalString(payload, "draftSHA256")
        if (draftSha != null && !validDigest(draftSha)) invalid()
        if (optionalBoolean(payload, "requiresConfirmation") != (state == PairedDraftTaskState.PENDING_CONFIRMATION)) {
            invalid()
        }
        return PairedDraftTask(
            id = id, projectId = projectId, workspaceId = workspaceId, ownerClientId = owner,
            source = source, sourcePath = sourcePath, sourceSha256 = sourceSha, title = title,
            state = state, createdAtMillis = created, updatedAtMillis = updated,
            confirmedAtMillis = confirmed, cancelledAtMillis = cancelled,
            failureReason = optionalString(payload, "failureReason"),
            draftRelativePath = draftPath, receiptRelativePath = receiptPath, draftSha256 = draftSha,
        )
    }

    fun parseReceipt(payload: JSONObject): PairedDraftReceipt {
        val taskId = canonicalUuid(requiredString(payload, "taskID")) ?: invalid()
        val projectId = requiredString(payload, "projectID").takeIf(::validProjectId) ?: invalid()
        val workspaceId = requiredString(payload, "workspaceID").takeIf(::validWorkspaceId) ?: invalid()
        val owner = requiredString(payload, "ownerClientID").takeIf(::validDigest) ?: invalid()
        if (requiredString(payload, "action") != ACTION_QUOTE_DRAFT) invalid()
        val source = parseTaskSource(requiredObject(payload, "source"))
        val sourcePath = requiredString(payload, "sourcePath").takeIf(::isMarkdownPath) ?: invalid()
        val sourceSha = requiredString(payload, "sourceSHA256").takeIf(::validDigest) ?: invalid()
        val draftRelative = requiredString(payload, "draftRelativePath")
        if (draftRelative != draftPath(taskId)) invalid()
        val draftSha = requiredString(payload, "draftSHA256").takeIf(::validDigest) ?: invalid()
        val title = requiredString(payload, "title").takeIf { validShortText(it, MAXIMUM_TITLE_BYTES) } ?: invalid()
        val itemValues = requiredArray(payload, "lineItems")
        if (itemValues.length() > MAXIMUM_LINE_ITEMS) invalid()
        val noteValues = requiredArray(payload, "notes")
        if (noteValues.length() > 40) invalid()
        val confirmedAt = optionalPositiveMillis(payload, "confirmedAt")
        val requiresConfirmation = requiredBoolean(payload, "requiresConfirmation")
        if (requiresConfirmation != (confirmedAt == null)) invalid()
        val created = requiredInt64(payload, "createdAt").takeIf { it > 0 } ?: invalid()
        if (requiredBoolean(payload, "sentExternally")) invalid()
        if (requiredBoolean(payload, "executedCommand")) invalid()
        val markdown = requiredString(payload, "markdown")
        val draftBytes = markdown.encodeToByteArray()
        if (draftBytes.isEmpty() || draftBytes.size > MAXIMUM_DRAFT_BYTES || sha256Hex(draftBytes) != draftSha) {
            invalid()
        }
        val notes = (0 until noteValues.length()).map { index ->
            val text = noteValues.get(index) as? String ?: invalid()
            if (text.encodeToByteArray().size > 1_000) invalid()
            text
        }
        val total = when (val raw = rawOrNull(payload, "totalAmount")) {
            null -> null
            is String -> parseDecimal(raw) ?: invalid()
            else -> invalid()
        }
        val currency = optionalString(payload, "currency")
        if (currency != null && !validCurrency(currency)) invalid()
        val items = (0 until itemValues.length()).map { index ->
            parseLineItem(itemValues.getJSONObjectOrNull(index) ?: invalid())
        }
        return PairedDraftReceipt(
            taskId = taskId, projectId = projectId, workspaceId = workspaceId, ownerClientId = owner,
            source = source, sourcePath = sourcePath, sourceSha256 = sourceSha,
            draftRelativePath = draftRelative, draftSha256 = draftSha, title = title,
            customer = optionalString(payload, "customer"), currency = currency,
            lineItems = items, totalAmount = total, notes = notes,
            requiresConfirmation = requiresConfirmation, confirmedAtMillis = confirmedAt,
            createdAtMillis = created, sentExternally = false, executedCommand = false, markdown = markdown,
        )
    }

    fun parseRule(payload: JSONObject): PairedDraftRule {
        val id = canonicalUuid(requiredString(payload, "ruleID")) ?: invalid()
        val version = requiredInt64(payload, "ruleVersion").takeIf { it >= 1 } ?: invalid()
        val projectId = requiredString(payload, "projectID").takeIf(::validProjectId) ?: invalid()
        val workspaceId = requiredString(payload, "workspaceID").takeIf(::validWorkspaceId) ?: invalid()
        val owner = requiredString(payload, "ownerClientID").takeIf(::validDigest) ?: invalid()
        val label = requiredString(payload, "ownerLabel")
            .takeIf { validShortText(it, MAXIMUM_OWNER_LABEL_BYTES) } ?: invalid()
        if (requiredString(payload, "action") != ACTION_QUOTE_DRAFT) invalid()
        val watchPath = requiredString(payload, "watchPath").takeIf(::isSafeWatchPath) ?: invalid()
        val interval = requiredInt64(payload, "intervalSeconds").takeIf(::validInterval) ?: invalid()
        val expires = requiredInt64(payload, "expiresAt").takeIf { it > 0 } ?: invalid()
        val paused = requiredBoolean(payload, "isPaused")
        val revoked = requiredBoolean(payload, "isRevoked")
        val created = requiredInt64(payload, "createdAt").takeIf { it > 0 } ?: invalid()
        val updated = requiredInt64(payload, "updatedAt").takeIf { it > 0 } ?: invalid()
        return PairedDraftRule(
            id = id, version = version, projectId = projectId, workspaceId = workspaceId,
            ownerClientId = owner, ownerLabel = label, watchPath = watchPath,
            intervalSeconds = interval, expiresAtMillis = expires, isPaused = paused, isRevoked = revoked,
            createdAtMillis = created, updatedAtMillis = updated,
            lastScanAtMillis = optionalPositiveMillis(payload, "lastScanAt"),
            nextScanAtMillis = optionalPositiveMillis(payload, "nextScanAt"),
        )
    }

    private fun parseTaskSource(value: JSONObject): PairedDraftTaskSource = when (requiredString(value, "kind")) {
        "continuation" -> PairedDraftTaskSource()
        "proactive" -> {
            val id = requiredString(value, "ruleID").takeIf(::validBridgeId) ?: invalid()
            val version = requiredInt64(value, "ruleVersion").takeIf { it >= 1 } ?: invalid()
            PairedDraftTaskSource(ruleId = id, ruleVersion = version)
        }
        else -> invalid()
    }

    private fun validBridgeId(id: String): Boolean =
        id.isNotEmpty() && id.encodeToByteArray().size <= 128 && id != "." && id != ".." &&
            id.all { it.isLetterOrDigit() || it == '-' || it == '_' || it == '.' }

    private fun parseLineItem(objectValue: JSONObject): PairedDraftLineItem {
        val item = requiredString(objectValue, "item").takeIf { validShortText(it, 300) } ?: invalid()
        fun number(key: String): Double? = when (val raw = rawOrNull(objectValue, key)) {
            null -> null
            is String -> parseDecimal(raw) ?: invalid()
            is Int -> raw.toDouble()
            is Long -> raw.toDouble()
            else -> invalid()
        }
        val currency = optionalString(objectValue, "currency")
        if (currency != null && !validCurrency(currency)) invalid()
        return PairedDraftLineItem(
            item = item, quantity = number("quantity"), unit = optionalString(objectValue, "unit"),
            unitPrice = number("unitPrice"), amount = number("amount"), currency = currency,
        )
    }

    // MARK: - Strict org.json accessors (Int64 rejects floating-point/boolean/string)

    private fun invalid(): Nothing = throw PairedDraftFailure.Invalid

    private fun rawOrNull(json: JSONObject, key: String): Any? =
        if (!json.has(key) || json.isNull(key)) null else json.get(key)

    fun optionalString(json: JSONObject, key: String): String? = when (val raw = rawOrNull(json, key)) {
        null -> null
        is String -> raw
        else -> invalid()
    }

    fun optionalInt64(json: JSONObject, key: String): Long? = when (val raw = rawOrNull(json, key)) {
        null -> null
        is Int -> raw.toLong()
        is Long -> raw
        else -> invalid()
    }

    fun optionalBoolean(json: JSONObject, key: String): Boolean? = when (val raw = rawOrNull(json, key)) {
        null -> null
        is Boolean -> raw
        else -> invalid()
    }

    fun optionalObject(json: JSONObject, key: String): JSONObject? = when (val raw = rawOrNull(json, key)) {
        null -> null
        is JSONObject -> raw
        else -> invalid()
    }

    fun optionalArray(json: JSONObject, key: String): JSONArray? = when (val raw = rawOrNull(json, key)) {
        null -> null
        is JSONArray -> raw
        else -> invalid()
    }

    private fun requiredString(json: JSONObject, key: String): String = optionalString(json, key) ?: invalid()
    private fun requiredInt64(json: JSONObject, key: String): Long = optionalInt64(json, key) ?: invalid()
    private fun requiredBoolean(json: JSONObject, key: String): Boolean = optionalBoolean(json, key) ?: invalid()
    private fun requiredObject(json: JSONObject, key: String): JSONObject = optionalObject(json, key) ?: invalid()
    private fun requiredArray(json: JSONObject, key: String): JSONArray = optionalArray(json, key) ?: invalid()

    private fun optionalPositiveMillis(json: JSONObject, key: String): Long? =
        optionalInt64(json, key)?.also { if (it <= 0) invalid() }

    private fun JSONArray.getJSONObjectOrNull(index: Int): JSONObject? = get(index) as? JSONObject

    // MARK: - Canonical JSON (`BridgeWire.encode`: sorted keys, unescaped slashes)

    fun canonicalJson(value: Any?): String = buildString {
        writeCanonical(value)
    }

    private fun StringBuilder.writeCanonical(value: Any?) {
        when (value) {
            null, JSONObject.NULL -> append("null")
            is Boolean -> append(value.toString())
            is Int -> append(value.toString())
            is Long -> append(value.toString())
            is String -> writeJsonString(value)
            is JSONObject -> {
                append('{')
                val keys = value.keys().asSequence().toList().sorted()
                keys.forEachIndexed { index, key ->
                    if (index > 0) append(',')
                    writeJsonString(key)
                    append(':')
                    writeCanonical(value.get(key))
                }
                append('}')
            }
            is JSONArray -> {
                append('[')
                for (index in 0 until value.length()) {
                    if (index > 0) append(',')
                    writeCanonical(value.get(index))
                }
                append(']')
            }
            else -> throw IllegalArgumentException("Unsupported canonical JSON value")
        }
    }

    private fun StringBuilder.writeJsonString(text: String) {
        append('"')
        for (char in text) {
            when (char) {
                '"' -> append("\\\"")
                '\\' -> append("\\\\")
                '\b' -> append("\\b")
                '\u000C' -> append("\\f")
                '\n' -> append("\\n")
                '\r' -> append("\\r")
                '\t' -> append("\\t")
                else -> if (char < ' ') {
                    append("\\u")
                    append(char.code.toString(16).padStart(4, '0'))
                } else {
                    append(char)
                }
            }
        }
        append('"')
    }

    private const val HEX = "0123456789abcdef"
}
