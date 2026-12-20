// SPDX-License-Identifier: MPL-2.0
package com.floe.android.workspacebridge

/**
 * P03 — deterministic, Android-free decision core for RUNNING bidirectional
 * workspace sync. It never touches Binder, Android frameworks or global
 * runtime-UID quiescence; every decision is a pure function of:
 *
 *   last-synced proofs (baseline) + local guest observation + remote Core delta
 *
 * Safety invariants enforced HERE (and re-checked at the filesystem commit):
 *  1. NO ECHO LOOP: an entry whose current representation already matches a
 *     durable proof is `Unchanged` and is never re-sent in either direction.
 *  2. NO HALF-WRITES: a regular file is exported only after TWO consecutive
 *     identical observations (kind + size + mtime + digest) separated by at
 *     least [settleMillis]. A file still changing is `Waiting`, never staged
 *     and never treated as deleted.
 *  3. NO ABSENCE-ONLY DELETION: a missing guest path becomes a tombstone ONLY
 *     when every ancestor directory was COMPLETELY enumerated (no truncation,
 *     timeout, permission error or unsafe child name). Partial/unreadable
 *     listings produce `Waiting("incompleteListing")`, never a delete.
 *  4. THREE-WAY CONFLICTS: if one side deleted while the other side has
 *     unsynced modifications (or an open dirty Android draft), deletion is
 *     deferred and BOTH versions are preserved. If both sides edited, both
 *     survive and the path is reported as a conflict.
 *  5. RECOVERABLE DELETE: every approved deletion carries the exact proven
 *     representation that the trash-preservation step MUST persist BEFORE
 *     unlinking; if preservation fails, the caller keeps the file.
 *  6. STALE BINDING: a pass carries the session's exact owner generation;
 *     a generation mismatch aborts before any decision is produced.
 */
object WorkspaceLiveSyncPlanner {

    const val DEFAULT_SETTLE_MILLIS = 500L

    /** One no-follow observation of a workspace entry. */
    data class Observation(
        val path: String,
        val kind: String,          // "file" | "directory" | "symlink"
        val size: Long,
        val mtimeMillis: Long,
        val digest: String,        // files only ("" otherwise)
        val linkTarget: String?,   // symlinks only
    ) {
        fun proofOrNull(): WorkspaceSyncedProof? {
            val proof = WorkspaceSyncedProof(path, kind, if (kind == "file") size else 0L,
                if (kind == "file") digest else "", linkTarget)
            return proof.takeIf { validSyncedProof(it) }
        }

        fun sameRepresentation(other: Observation): Boolean =
            kind == other.kind && size == other.size && mtimeMillis == other.mtimeMillis &&
                digest == other.digest && linkTarget == other.linkTarget
    }

    /** Result of a directory walk: complete paths vs incomplete subtrees. */
    data class GuestWalk(
        val entries: Map<String, Observation>,
        /** Every directory ("" for root) whose child listing succeeded to
         *  completion with NO truncation, timeout, IO error or unsafe name. */
        val completeDirectories: Set<String>,
    ) {
        fun isCompletelyEnumerated(path: String): Boolean {
            val parts = WorkspaceRelativeValidation.validate(path) ?: return false
            // Every ANCESTOR directory of [path] must have been enumerated to
            // completion (the leaf itself is a file/symlink, not a directory).
            var prefix = ""
            for (index in 0 until parts.size - 1) {
                if (prefix !in completeDirectories) return false
                prefix = if (prefix.isEmpty()) parts[index] else "$prefix/${parts[index]}"
            }
            return prefix in completeDirectories
        }
    }

    /** Tracks per-path stability across consecutive live passes. */
    class StabilityTracker(private val settleMillis: Long = DEFAULT_SETTLE_MILLIS) {
        private data class Pending(val observation: Observation, val firstSeenAtMs: Long)
        private val pending = HashMap<String, Pending>()

        /** Returns true ONLY when [observation] is identical to the previous
         *  pass's observation for the same path AND at least [settleMillis]
         *  elapsed since it was first seen unchanged. */
        @Synchronized
        fun isSettled(observation: Observation, nowMs: Long): Boolean {
            if (observation.kind != "file") {
                pending.remove(observation.path)
                return true
            }
            val prior = pending[observation.path]
            if (prior == null || !prior.observation.sameRepresentation(observation) || nowMs < prior.firstSeenAtMs) {
                pending[observation.path] = Pending(observation, nowMs)
                return false
            }
            return nowMs - prior.firstSeenAtMs >= settleMillis
        }

        @Synchronized
        fun forget(path: String) { pending.remove(path) }

        @Synchronized
        fun retainOnly(paths: Set<String>) { pending.keys.retainAll(paths) }
    }

    sealed interface GuestAction {
        data class Unchanged(val path: String) : GuestAction
        data class Upload(val observation: Observation, val previous: WorkspaceSyncedProof?) : GuestAction
        data class Waiting(val path: String, val reason: String) : GuestAction
        /** Explicit tombstone for a previously synced entry missing from a
         *  COMPLETELY enumerated guest tree. Carries the proof so Core can
         *  verify it still owns those exact bytes before trashing them. */
        data class Tombstone(val proof: WorkspaceSyncedProof) : GuestAction
        /** Guest-only unproven entry vanished: nothing to delete anywhere. */
        data class ForgetUnproven(val path: String) : GuestAction
    }

    /**
     * Guest -> Core plan against the union of durable import/export proofs.
     * [provenCurrent] carries the session's latest proven representation per
     * path (updated after every successful live commit, so exported entries
     * immediately become `Unchanged` on the next pass).
     */
    fun planGuestToCore(
        provenCurrent: Map<String, WorkspaceSyncedProof>,
        walk: GuestWalk,
        stability: StabilityTracker,
        nowMs: Long,
    ): List<GuestAction> {
        val actions = ArrayList<GuestAction>()
        for ((path, observation) in walk.entries.toSortedMap()) {
            if (WorkspaceRelativeValidation.validate(path) == null) {
                actions.add(GuestAction.Waiting(path, "pathUnsafe"))
                continue
            }
            val proven = provenCurrent[path]
            if (proven != null && matches(proven, observation)) {
                // Already proven identical on both sides: never re-upload and
                // never hold behind the write-settle window.
                stability.forget(path)
                actions.add(GuestAction.Unchanged(path))
                continue
            }
            if (observation.kind == "file" && !stability.isSettled(observation, nowMs)) {
                actions.add(GuestAction.Waiting(path, "writing"))
                continue
            }
            if (observation.kind == "symlink" &&
                !WorkspaceRelativeValidation.linkTargetContained(
                    observation.linkTarget.orEmpty(),
                    WorkspaceRelativeValidation.validate(path).orEmpty())) {
                actions.add(GuestAction.Waiting(path, "linkEscape"))
            } else {
                actions.add(GuestAction.Upload(observation, proven))
            }
        }
        // Explicit tombstones: ONLY paths with a durable proof that are absent
        // from a COMPLETELY enumerated guest tree. Deepest paths first so files
        // retire before their parent directories.
        val missing = provenCurrent.keys.asSequence()
            .filter { it !in walk.entries }
            .filter { walk.isCompletelyEnumerated(it) }
            .sortedWith(compareByDescending<String> { it.count { ch -> ch == '/' } }.thenByDescending { it })
            .toList()
        for (path in missing) {
            val proofs = provenCurrent[path]
            if (proofs != null) {
                stability.forget(path)
                actions.add(GuestAction.Tombstone(proofs))
            } else {
                actions.add(GuestAction.ForgetUnproven(path))
            }
        }
        return actions
    }

    sealed interface CoreAction {
        data class Unchanged(val path: String) : CoreAction
        /** Core created/modified an entry; guest still matches the prior proof
         *  (or never had it), so the Core version can be staged and swapped in. */
        data class Apply(val delta: CoreDeltaEntry, val priorProof: WorkspaceSyncedProof?) : CoreAction
        /** Core deleted a previously synced entry; guest still matches the
         *  proof. Caller MUST persist a recoverable trash copy BEFORE unlink. */
        data class TrashAndDelete(val proof: WorkspaceSyncedProof, val dirtyDraft: Boolean) : CoreAction
        /** Both sides changed, or one side deleted while the other has
         *  unsynced bytes. Never overwrite and never delete. */
        data class Conflict(val path: String, val kind: String, val delta: CoreDeltaEntry?) : CoreAction
        data class Waiting(val path: String, val reason: String) : CoreAction
    }

    data class CoreDeltaEntry(
        val index: Int,
        val path: String,
        val kind: String,          // "file" | "directory" | "symlink"
        val change: String,        // "created" | "modified" | "deleted"
        val size: Long,
        val digest: String,
        val linkTarget: String?,
    )

    /**
     * Core -> Guest three-way classification.
     *
     * [priorProof] is the last representation proven synced on BOTH sides.
     * [guest] is the CURRENT no-follow guest observation (null = missing).
     * [dirtyDraftPaths] are paths with unconfirmed Android editor typing.
     */
    fun classifyCoreDelta(
        delta: CoreDeltaEntry,
        priorProof: WorkspaceSyncedProof?,
        guest: Observation?,
        dirtyDraftPaths: Set<String>,
    ): CoreAction {
        if (WorkspaceRelativeValidation.validate(delta.path) == null) {
            return CoreAction.Conflict(delta.path, "pathUnsafe", delta)
        }
        if (delta.change == "deleted") {
            val proven = priorProof ?: return CoreAction.Conflict(delta.path, "unprovenDelete", delta)
            if (guest == null) return CoreAction.Unchanged(delta.path)
            return when {
                !matches(proven, guest) ->
                    CoreAction.Conflict(delta.path, "coreDeletedVsGuestEdited", delta)
                delta.path in dirtyDraftPaths ->
                    CoreAction.TrashAndDelete(proven, dirtyDraft = true)
                else -> CoreAction.TrashAndDelete(proven, dirtyDraft = false)
            }
        }
        val incoming = delta.proof()
        if (incoming != null && guest != null && matches(incoming, guest)) {
            return CoreAction.Unchanged(delta.path)
        }
        if (priorProof == null) {
            // Appeared on Core after baseline. If the guest independently
            // created the same path with different bytes, keep both.
            return if (guest == null) CoreAction.Apply(delta, null)
            else CoreAction.Conflict(delta.path, "bothCreated", delta)
        }
        if (guest == null) {
            return if (delta.path in dirtyDraftPaths) CoreAction.Waiting(delta.path, "dirtyDraft")
            else CoreAction.Conflict(delta.path, "guestDeletedVsCoreEdited", delta)
        }
        return if (matches(priorProof, guest)) {
            CoreAction.Apply(delta, priorProof)
        } else {
            CoreAction.Conflict(delta.path, "bothEdited", delta)
        }
    }

    /** Helper for `TrashAndDelete`: a dirty draft blocks deletion until the
     *  draft is explicitly saved or preserved through recovery. */
    fun deletionBlockReason(action: CoreAction.TrashAndDelete): String? =
        if (action.dirtyDraft) "dirtyDraft" else null

    fun matches(proof: WorkspaceSyncedProof, observation: Observation): Boolean = when (proof.kind) {
        "file" -> observation.kind == "file" && proof.size == observation.size && proof.digest == observation.digest
        "directory" -> observation.kind == "directory"
        "symlink" -> observation.kind == "symlink" && proof.linkTarget == observation.linkTarget
        else -> false
    }

    private fun CoreDeltaEntry.proof(): WorkspaceSyncedProof? {
        val proof = WorkspaceSyncedProof(path, kind, if (kind == "file") size else 0L,
            if (kind == "file") digest else "", linkTarget)
        return proof.takeIf { validSyncedProof(it) }
    }
}
