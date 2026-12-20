// SPDX-License-Identifier: MPL-2.0
package com.floe.android.workspacebridge

import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.attribute.BasicFileAttributes
import java.security.MessageDigest
import java.security.SecureRandom

/**
 * P03 — recoverable local trash policy and Android-free storage engine.
 *
 * Scope: ONLY deletions of this device's shared workspace directories. It is
 * never consulted for cross-device sync and NEVER stores unresolved conflict
 * copies or unsaved drafts (those live in their own preserve/recovery stores
 * and are never subject to the trash retention clock).
 *
 * Durability contract:
 *  * [preserveBeforeDelete] durably stages + fsyncs the payload AND its
 *    `entry.json` BEFORE returning success. A caller MUST keep the original
 *    file whenever this method returns a failure.
 *  * [restore] never overwrites an existing target: an occupied path returns
 *    [RestoreResult.NameConflict] with a deterministic `name (N).ext`
 *    suggestion, and [restore] with an explicit free `destination` performs a
 *    no-replace atomic move.
 *  * [purge] requires explicit `confirmed = true`; [sweepExpired] only
 *    collects items whose age exceeds the configured retention (default 7d).
 */
class WorkspaceTrashStore(
    private val root: File,
    private val ops: WorkspaceSwapOps,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
) {
    data class Policy(val retentionDays: Int = DEFAULT_RETENTION_DAYS) {
        val retentionMillis: Long get() = retentionDays * DAY_MILLIS
        fun validate(): Policy {
            require(retentionDays in MIN_RETENTION_DAYS..MAX_RETENTION_DAYS) { "retentionOutOfRange" }
            return this
        }
    }

    data class Entry(
        val trashID: String,
        val relativePath: String,
        val kind: String,          // "file" | "directory" | "symlink"
        val size: Long,
        val sha256: String,
        val linkTarget: String?,
        val deletedAtMs: Long,
        val source: String,        // "user" | "guest" | "core"
    ) {
        fun expiresAtMs(policy: Policy): Long = deletedAtMs + policy.retentionMillis
        fun isExpired(policy: Policy, now: Long): Boolean = now - deletedAtMs >= policy.retentionMillis

        fun toJson(): JSONObject = JSONObject()
            .put("trashID", trashID)
            .put("path", relativePath)
            .put("kind", kind)
            .put("size", size)
            .put("sha256", sha256)
            .put("linkTarget", linkTarget ?: JSONObject.NULL)
            .put("deletedAtMs", deletedAtMs)
            .put("source", source)

        companion object {
            fun fromJson(json: JSONObject): Entry? {
                val id = json.optString("trashID")
                val path = json.optString("path")
                val kind = json.optString("kind")
                val size = json.optLong("size", -1)
                val digest = json.optString("sha256")
                val link = if (json.isNull("linkTarget")) null else json.optString("linkTarget").takeIf { it.isNotEmpty() }
                val deleted = json.optLong("deletedAtMs", -1)
                val source = json.optString("source")
                if (!id.matches(Regex("[0-9a-f]{32}"))) return null
                if (WorkspaceRelativeValidation.validate(path) == null) return null
                if (kind !in setOf("file", "directory", "symlink") || size < 0 || deleted <= 0) return null
                if (source !in setOf("user", "guest", "core")) return null
                if (kind == "file" && !digest.matches(Regex("[0-9a-f]{64}"))) return null
                if (kind == "symlink" && (link == null || !WorkspaceRelativeValidation.linkTargetContained(
                        link, WorkspaceRelativeValidation.validate(path).orEmpty()))) return null
                return Entry(id, path, kind, size, if (kind == "file") digest else "", link, deleted, source)
            }
        }
    }

    data class Snapshot(
        val retentionDays: Int,
        val totalBytes: Long,
        val items: List<Entry>,
    )

    sealed interface RestoreResult {
        data class Restored(val path: String) : RestoreResult
        data class NameConflict(val suggestedPath: String) : RestoreResult
        data class Failed(val code: String) : RestoreResult
    }

    private val lock = Any()
    private val random = SecureRandom()

    private val policyFile: File get() = File(root, "policy.json")
    private val itemsDirectory: File get() = File(root, "items")

    fun retentionDays(): Int = synchronized(lock) { readPolicy().retentionDays }

    fun setRetentionDays(days: Int): Policy = synchronized(lock) {
        val policy = Policy(days).validate()
        ensureRoot() ?: throw WorkspaceBridgeException("trashUnavailable")
        writeJsonAtomic(policyFile, JSONObject().put("retentionDays", policy.retentionDays))
        sweepExpiredLocked(nowMs(), policy)
        policy
    }

    /**
     * Durably COPIES [source] (inside the workspace) into the trash BEFORE
     * any destructive step. The original is NEVER moved or renamed here:
     *  * regular files are streamed into staging and SHA-256 verified;
     *  * directories are recursively copied (no-follow) so the whole subtree
     *    is recoverable;
     *  * only AFTER the payload AND `entry.json` are fsynced and atomically
     *    published does this return non-null; a null return leaves the
     *    original untouched and means the caller MUST keep it.
     */
    fun preserveBeforeDelete(
        relativePath: String,
        kind: String,
        source: File,
        linkTarget: String? = null,
        origin: String = "guest",
        deletedAtMs: Long = nowMs(),
    ): Entry? = synchronized(lock) {
        val components = WorkspaceRelativeValidation.validate(relativePath) ?: return null
        if (origin !in setOf("user", "guest", "core")) return null
        val itemRoot = ensureRoot() ?: return null
        val trashID = newTrashID()
        val staging = File(itemRoot, ".staging-$trashID")
        val itemDirectory = File(itemsDirectory, trashID)
        try {
            if (!staging.mkdirs()) return null
            val payload = File(staging, "payload")
            var size = 0L
            var digest = ""
            var actualLink: String? = null
            when (kind) {
                "file" -> {
                    if (ops.kind(source) != SwapKind.FILE) return null
                    val measured = ops.streamDigest(source) ?: return null
                    digest = measured.first
                    size = measured.second
                    if (!copyVerifiedFile(source, payload, digest, size)) return null
                }
                "directory" -> {
                    if (ops.kind(source) != SwapKind.DIRECTORY) return null
                    if (!copyDirectoryNoFollow(source, payload)) return null
                }
                "symlink" -> {
                    val target = linkTarget ?: ops.readLink(source) ?: return null
                    if (!WorkspaceRelativeValidation.linkTargetContained(target, components)) return null
                    if (!ops.symlink(target, payload)) return null
                    actualLink = target
                }
                else -> return null
            }
            val entry = Entry(trashID, relativePath, kind, size, digest, actualLink, deletedAtMs, origin)
            writeJsonAtomic(File(staging, "entry.json"), entry.toJson())
            ops.fsyncDirectory(staging)
            if (ops.kind(itemDirectory) != SwapKind.MISSING) return null
            if (!ops.rename(staging, itemDirectory)) return null
            ops.fsyncDirectory(itemsDirectory)
            entry
        } catch (_: Exception) {
            null
        } finally {
            // Only our own staging copy is cleaned on failure; the original
            // workspace entry was never moved and stays intact.
            if (ops.kind(staging) == SwapKind.DIRECTORY) deleteTreeNoFollow(staging)
        }
    }

    /** Sweeps expired items, then returns the bounded snapshot + space use. */
    fun snapshot(): Snapshot = synchronized(lock) {
        val policy = readPolicy()
        val now = nowMs()
        sweepExpiredLocked(now, policy)
        val items = readItemsLocked().sortedWith(compareByDescending<Entry> { it.deletedAtMs }.thenBy { it.trashID })
        Snapshot(policy.retentionDays, items.sumOf { it.size }, items)
    }

    fun entry(trashID: String): Entry? = synchronized(lock) {
        if (!trashID.matches(Regex("[0-9a-f]{32}"))) return null
        readEntry(File(itemsDirectory, trashID))
    }

    fun restore(trashID: String, destination: String? = null): RestoreResult = synchronized(lock) {
        if (!trashID.matches(Regex("[0-9a-f]{32}"))) return RestoreResult.Failed("invalidItem")
        val itemDirectory = File(itemsDirectory, trashID)
        val entry = readEntry(itemDirectory) ?: return RestoreResult.Failed("notFound")
        val targetRelative = destination ?: entry.relativePath
        val parts = WorkspaceRelativeValidation.validate(targetRelative)
            ?: return RestoreResult.Failed("pathUnsafe")
        if (destination == null) {
            val existing = workspaceResolve(parts)
            if (existing != null && ops.kind(existing) != SwapKind.MISSING) {
                return RestoreResult.NameConflict(suggestAvailableName(entry.relativePath))
            }
        }
        val target = workspaceResolve(parts) ?: return RestoreResult.Failed("pathUnsafe")
        if (ops.kind(target) != SwapKind.MISSING) return RestoreResult.NameConflict(suggestAvailableName(targetRelative))
        val payload = File(itemDirectory, "payload")
        if (ops.kind(payload) == SwapKind.MISSING) return RestoreResult.Failed("payloadMissing")
        if (entry.kind == "file") {
            val measured = ops.streamDigest(payload) ?: return RestoreResult.Failed("payloadUnreadable")
            if (measured.first != entry.sha256 || measured.second != entry.size) {
                return RestoreResult.Failed("payloadDigestMismatch")
            }
        }
        var parent = workspaceRoot
        for (part in parts.dropLast(1)) {
            parent = File(parent, part)
            when (ops.kind(parent)) {
                SwapKind.DIRECTORY -> Unit
                SwapKind.MISSING -> if (!ops.mkdir(parent)) return RestoreResult.Failed("parentUnavailable")
                else -> return RestoreResult.Failed("parentNotDirectory")
            }
        }
        if (!ops.rename(payload, target)) return RestoreResult.Failed("restoreMoveFailed")
        ops.fsyncDirectory(target.parentFile ?: workspaceRoot)
        deleteTreeNoFollow(itemDirectory)
        ops.fsyncDirectory(itemsDirectory)
        RestoreResult.Restored(targetRelative)
    }

    /** Confirmed manual purge of one item or the entire trash. */
    fun purge(itemID: String? = null, confirmed: Boolean): Pair<Int, Long> = synchronized(lock) {
        if (!confirmed) throw WorkspaceBridgeException("confirmationRequired")
        val targets = if (itemID != null) {
            if (!itemID.matches(Regex("[0-9a-f]{32}"))) return@synchronized (0 to 0L)
            listOfNotNull(readEntry(File(itemsDirectory, itemID)))
        } else readItemsLocked()
        var removed = 0
        var bytes = 0L
        for (entry in targets) {
            val directory = File(itemsDirectory, entry.trashID)
            if (deleteTreeNoFollow(directory)) {
                removed += 1
                bytes += entry.size
            }
        }
        ops.fsyncDirectory(itemsDirectory)
        removed to bytes
    }

    fun sweepExpired(): Pair<Int, Long> = synchronized(lock) {
        val policy = readPolicy()
        sweepExpiredLocked(nowMs(), policy)
    }

    /** Deterministic `name (N).ext` suggestion that does not exist yet. */
    fun suggestAvailableName(relativePath: String): String {
        val parts = WorkspaceRelativeValidation.validate(relativePath) ?: return relativePath
        val leaf = parts.last()
        val dot = leaf.lastIndexOf('.').takeIf { it > 0 } ?: -1
        val stem = if (dot > 0) leaf.substring(0, dot) else leaf
        val ext = if (dot > 0) leaf.substring(dot) else ""
        val parent = parts.dropLast(1).joinToString("/")
        for (ordinal in 1..999) {
            val candidateLeaf = "$stem ($ordinal)$ext"
            val candidate = if (parent.isEmpty()) candidateLeaf else "$parent/$candidateLeaf"
            val resolved = workspaceResolve(WorkspaceRelativeValidation.validate(candidate) ?: continue)
            if (resolved == null || ops.kind(resolved) == SwapKind.MISSING) return candidate
        }
        return "$stem (${System.currentTimeMillis()})$ext".let { if (parent.isEmpty()) it else "$parent/$it" }
    }

    // ---- internals -----------------------------------------------------------

    private val rootWorkspace: File get() = File(root, "workspace-root")

    /** In production Core/Runtime pass a store whose `workspaceResolve` points
     *  at the REAL workspace root; the default constructor keeps `root` as a
     *  self-contained trash volume for tests via [workspaceRoot]. */
    var workspaceRoot: File = rootWorkspace
        private set

    fun bindWorkspaceRoot(workspace: File) {
        workspaceRoot = workspace.canonicalFile
    }

    private fun workspaceResolve(parts: List<String>): File? {
        var cursor = workspaceRoot
        for (part in parts) cursor = File(cursor, part)
        val base = workspaceRoot.canonicalFile
        val resolved = cursor.canonicalFile
        return if (resolved.toPath().startsWith(base.toPath())) resolved else null
    }

    private fun ensureRoot(): File? {
        return try {
            if (ops.kind(root) == SwapKind.MISSING && !ops.mkdir(root)) return null
            if (ops.kind(root) != SwapKind.DIRECTORY) return null
            if (ops.kind(itemsDirectory) == SwapKind.MISSING && !ops.mkdir(itemsDirectory)) return null
            if (ops.kind(itemsDirectory) != SwapKind.DIRECTORY) return null
            root
        } catch (_: Exception) { null }
    }

    private fun readPolicy(): Policy {
        if (ops.kind(policyFile) != SwapKind.FILE) return Policy()
        return runCatching {
            val json = JSONObject(policyFile.readText(Charsets.UTF_8))
            Policy(json.optInt("retentionDays", DEFAULT_RETENTION_DAYS)).validate()
        }.getOrDefault(Policy())
    }

    private fun readItemsLocked(): List<Entry> {
        if (ops.kind(itemsDirectory) != SwapKind.DIRECTORY) return emptyList()
        val names = itemsDirectory.list() ?: return emptyList()
        return names.mapNotNull { name ->
            if (name.startsWith(".staging-")) return@mapNotNull null
            readEntry(File(itemsDirectory, name))
        }
    }

    private fun readEntry(directory: File): Entry? {
        if (ops.kind(directory) != SwapKind.DIRECTORY) return null
        val metadata = File(directory, "entry.json")
        if (ops.kind(metadata) != SwapKind.FILE) return null
        return runCatching { Entry.fromJson(JSONObject(metadata.readText(Charsets.UTF_8))) }.getOrNull()
            ?.takeIf { it.trashID == directory.name }
    }

    private fun sweepExpiredLocked(now: Long, policy: Policy): Pair<Int, Long> {
        var removed = 0
        var bytes = 0L
        for (entry in readItemsLocked()) {
            if (!entry.isExpired(policy, now)) continue
            if (deleteTreeNoFollow(File(itemsDirectory, entry.trashID))) {
                removed += 1
                bytes += entry.size
            }
        }
        if (removed > 0) ops.fsyncDirectory(itemsDirectory)
        return removed to bytes
    }

    private fun newTrashID(): String {
        val bytes = ByteArray(16)
        random.nextBytes(bytes)
        return bytes.joinToString("") { "%02x".format(it) }
    }

    private fun copyVerifiedFile(source: File, target: File, expectedDigest: String, expectedSize: Long): Boolean {
        return try {
            Files.copy(source.toPath(), target.toPath(), NOFOLLOW_LINKS)
            ops.fsyncDirectory(target.parentFile ?: return false)
            val verify = ops.streamDigest(target) ?: return false
            verify.first == expectedDigest && verify.second == expectedSize
        } catch (_: Exception) { false }
    }

    private fun copyDirectoryNoFollow(source: File, target: File): Boolean = runCatching {
        Files.walkFileTree(source.toPath(), object : java.nio.file.SimpleFileVisitor<java.nio.file.Path>() {
            override fun preVisitDirectory(dir: java.nio.file.Path, attrs: BasicFileAttributes): java.nio.file.FileVisitResult {
                Files.createDirectory(target.toPath().resolve(source.toPath().relativize(dir)))
                return java.nio.file.FileVisitResult.CONTINUE
            }
            override fun visitFile(file: java.nio.file.Path, attrs: BasicFileAttributes): java.nio.file.FileVisitResult {
                val dest = target.toPath().resolve(source.toPath().relativize(file))
                if (attrs.isSymbolicLink) {
                    Files.createSymbolicLink(dest, Files.readSymbolicLink(file))
                } else if (attrs.isRegularFile) {
                    Files.copy(file, dest, NOFOLLOW_LINKS)
                }
                return java.nio.file.FileVisitResult.CONTINUE
            }
        })
        true
    }.getOrDefault(false)

    private fun writeJsonAtomic(file: File, json: JSONObject) {
        val temp = File(file.parentFile, ".${file.name}.${newTrashID()}.tmp")
        try {
            FileOutputStream(temp, false).use { stream ->
                stream.write(json.toString().toByteArray(Charsets.UTF_8))
                stream.flush()
                stream.fd.sync()
            }
            if (!ops.rename(temp, file)) throw WorkspaceBridgeException("trashWriteFailed")
            ops.fsyncDirectory(file.parentFile ?: return)
        } finally {
            if (ops.kind(temp) != SwapKind.MISSING) ops.unlink(temp)
        }
    }

    private fun deleteTreeNoFollow(directory: File): Boolean {
        if (ops.kind(directory) == SwapKind.MISSING) return true
        if (ops.kind(directory) != SwapKind.DIRECTORY) return false
        return runCatching {
            Files.walkFileTree(directory.toPath(), object : java.nio.file.SimpleFileVisitor<java.nio.file.Path>() {
                override fun visitFile(file: java.nio.file.Path, attrs: BasicFileAttributes): java.nio.file.FileVisitResult {
                    Files.delete(file)
                    return java.nio.file.FileVisitResult.CONTINUE
                }
                override fun postVisitDirectory(dir: java.nio.file.Path, error: java.io.IOException?): java.nio.file.FileVisitResult {
                    if (error != null) throw error
                    Files.delete(dir)
                    return java.nio.file.FileVisitResult.CONTINUE
                }
            })
            true
        }.getOrDefault(false)
    }

    companion object {
        const val DEFAULT_RETENTION_DAYS = 7
        const val MIN_RETENTION_DAYS = 1
        const val MAX_RETENTION_DAYS = 90
        val PRESET_RETENTION_DAYS = listOf(1, 3, 7, 14, 30)
        const val DAY_MILLIS = 24L * 60 * 60 * 1000L

        fun retentionMillis(days: Int): Long {
            require(days in MIN_RETENTION_DAYS..MAX_RETENTION_DAYS) { "retentionOutOfRange" }
            return days * DAY_MILLIS
        }
    }
}
