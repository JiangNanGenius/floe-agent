// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.paireddraft

/**
 * Pairing-scoped quote-draft handoff models. Mirrors the 437
 * `BridgeProjectFollowUp` / `PairedDraftTransport` wire contract without
 * sharing editor state or granting shell, network, send or approval rights.
 */
internal data class PairedDraftRoute(
    val projectId: String,
    val localId: String,
    val remotePeerId: String,
) {
    val accountDigest: String get() = PairedDraftWire.accountDigest(remotePeerId, localId, projectId)
    val expectedOwnerId: String get() = PairedDraftWire.ownerClientId(localId, projectId)
}

internal enum class PairedDraftTaskState(val wire: String) {
    PENDING_CONFIRMATION("pendingConfirmation"),
    COMPLETED("completed"),
    CANCELLED("cancelled"),
    FAILED("failed"),
    ;

    val isTerminal: Boolean get() = this != PENDING_CONFIRMATION

    companion object {
        fun fromWire(value: String): PairedDraftTaskState? = entries.firstOrNull { it.wire == value }
    }
}

internal data class PairedDraftTaskSource(
    val ruleId: String? = null,
    val ruleVersion: Long? = null,
) {
    val isProactive: Boolean get() = ruleId != null
}

internal data class PairedDraftTask(
    val id: String,
    val projectId: String,
    val workspaceId: String,
    val ownerClientId: String,
    val source: PairedDraftTaskSource,
    val sourcePath: String,
    val sourceSha256: String,
    val title: String,
    val state: PairedDraftTaskState,
    val createdAtMillis: Long,
    val updatedAtMillis: Long,
    val confirmedAtMillis: Long? = null,
    val cancelledAtMillis: Long? = null,
    val failureReason: String? = null,
    val draftRelativePath: String? = null,
    val receiptRelativePath: String? = null,
    val draftSha256: String? = null,
) {
    val requiresConfirmation: Boolean get() = state == PairedDraftTaskState.PENDING_CONFIRMATION
    val canSave: Boolean get() = state == PairedDraftTaskState.COMPLETED &&
        confirmedAtMillis != null && cancelledAtMillis == null && draftSha256 != null

    fun matchesConfirmedReceipt(receipt: PairedDraftReceipt): Boolean =
        canSave && !receipt.requiresConfirmation && confirmedAtMillis == receipt.confirmedAtMillis &&
            id == receipt.taskId && ownerClientId == receipt.ownerClientId &&
            projectId == receipt.projectId && workspaceId == receipt.workspaceId &&
            source == receipt.source && sourcePath == receipt.sourcePath &&
            sourceSha256 == receipt.sourceSha256 && draftSha256 == receipt.draftSha256
}

internal data class PairedDraftLineItem(
    val item: String,
    val quantity: Double? = null,
    val unit: String? = null,
    val unitPrice: Double? = null,
    val amount: Double? = null,
    val currency: String? = null,
)

internal data class PairedDraftReceipt(
    val taskId: String,
    val projectId: String,
    val workspaceId: String,
    val ownerClientId: String,
    val source: PairedDraftTaskSource,
    val sourcePath: String,
    val sourceSha256: String,
    val draftRelativePath: String,
    val draftSha256: String,
    val title: String,
    val customer: String? = null,
    val currency: String? = null,
    val lineItems: List<PairedDraftLineItem>,
    val totalAmount: Double? = null,
    val notes: List<String>,
    val requiresConfirmation: Boolean,
    val confirmedAtMillis: Long? = null,
    val createdAtMillis: Long,
    val sentExternally: Boolean = false,
    val executedCommand: Boolean = false,
    val markdown: String,
)

internal data class PairedDraftRule(
    val id: String,
    val version: Long,
    val projectId: String,
    val workspaceId: String,
    val ownerClientId: String,
    val ownerLabel: String,
    val watchPath: String,
    val intervalSeconds: Long,
    val expiresAtMillis: Long,
    val isPaused: Boolean,
    val isRevoked: Boolean,
    val createdAtMillis: Long,
    val updatedAtMillis: Long,
    val lastScanAtMillis: Long? = null,
    val nextScanAtMillis: Long? = null,
) {
    fun isActive(atMillis: Long): Boolean =
        !isPaused && !isRevoked && expiresAtMillis > atMillis
}

/** Persisted BEFORE the first `followup.submit` so a lost reply reuses the exact task ID. */
internal data class ContinuationSubmissionRecord(
    val taskId: String,
    val projectId: String,
    val projectName: String,
    val workspaceId: String,
    val sourcePath: String,
    val sourceSha256: String,
    val title: String,
    val requireConfirmation: Boolean,
    val createdAtMillis: Long,
)

/** Durable per-project Mac follow-up grant; revocations survive offline restarts. */
internal data class PairedDraftAuthorization(
    val projectId: String,
    val projectName: String,
    val workspaceId: String,
    val ruleId: String,
    val ruleVersion: Long,
    val watchPath: String,
    val intervalSeconds: Long,
    val expiresAtMillis: Long,
    val ownerLabel: String,
    val isPaused: Boolean,
    val isRevoked: Boolean,
    val pendingRevocation: Boolean,
    val pendingRegistration: Boolean = false,
    val pairingDigest: String,
    val confirmedAtMillis: Long,
    val updatedAtMillis: Long,
)

/** Typed failure rendered in English or Simplified Chinese by the sheet. */
internal sealed class PairedDraftFailure(message: String) : IllegalStateException(message) {
    /** Mac is reachable and supports drafts, but has not granted this device (`notShared`). */
    data object Denied : PairedDraftFailure("denied")

    /** Peer predates `projectDraft` / `projectFollowUpV1`. */
    data object OldVersion : PairedDraftFailure("oldVersion")

    /** Local sync disabled, peer unpaired, timeout, or transport lost. */
    data object Disconnected : PairedDraftFailure("disconnected")

    /** Malformed reply, cross-project/cross-owner mismatch, or body digest mismatch. */
    data object Invalid : PairedDraftFailure("invalid")

    /** Invalid/unsafe source or watch path, non-Markdown file, or size/title limit. */
    data object UnsafePath : PairedDraftFailure("unsafePath")

    /** Local notes snapshot or project file changed since preparation. */
    data object SourceChanged : PairedDraftFailure("sourceChanged")

    /** Mac auto follow-up requires its own explicit per-project opt-in. */
    data object ProactiveDisabled : PairedDraftFailure("proactiveDisabled")

    /** Explicit project confirmation was not supplied. */
    data object ProjectConfirmationRequired : PairedDraftFailure("confirmationRequired")

    /** Another paired computer still holds an active or unacknowledged grant for this project. */
    data object PreviousComputerActive : PairedDraftFailure("previousComputerActive")

    /** Local durable write failed; no remote mutation was attempted. */
    data object PersistenceFailed : PairedDraftFailure("persistenceFailed")

    /** Remote refusal (for example a stale rule version or unavailable task). */
    data class Remote(val detail: String? = null) : PairedDraftFailure(detail ?: "remote")
}

/** Minimal transport surface implemented by `DeviceHistorySyncHost`. */
internal interface PairedDraftGateway {
    fun isPaired(peerId: String): Boolean
    suspend fun requestProjectDraft(peerId: String, payload: ByteArray): ByteArray
}

/** Durable pairing-scoped journal; contains no credentials. */
internal interface PairedDraftStore {
    fun routes(): List<PairedDraftRoute>
    fun addRoute(route: PairedDraftRoute)
    fun autoFollowUpEnabled(accountDigest: String): Boolean
    fun setAutoFollowUpEnabled(accountDigest: String, enabled: Boolean)
    fun authorizations(accountDigest: String): List<PairedDraftAuthorization>
    fun saveAuthorizations(accountDigest: String, records: List<PairedDraftAuthorization>)
    fun updateAuthorizations(
        accountDigest: String,
        transform: (List<PairedDraftAuthorization>) -> List<PairedDraftAuthorization>,
    ): List<PairedDraftAuthorization> {
        val next = transform(authorizations(accountDigest))
        saveAuthorizations(accountDigest, next)
        return next
    }
    fun continuations(accountDigest: String): List<ContinuationSubmissionRecord>
    fun saveContinuations(accountDigest: String, records: List<ContinuationSubmissionRecord>)
    fun updateContinuations(
        accountDigest: String,
        transform: (List<ContinuationSubmissionRecord>) -> List<ContinuationSubmissionRecord>,
    ): List<ContinuationSubmissionRecord> {
        val next = transform(continuations(accountDigest))
        saveContinuations(accountDigest, next)
        return next
    }
    fun writeContinuationSnapshot(accountDigest: String, taskId: String, bytes: ByteArray)
    fun readContinuationSnapshot(accountDigest: String, taskId: String): ByteArray?
}
