// SPDX-License-Identifier: MPL-2.0
//
// Immutable presentation projections for the G02 conversation flow.
//
// Mapping authority (current FloeApp sources, verified against the working
// tree on 2026-10-18; NOT a re-implementation):
//  - TimelineRowUi              ⇄ FloeApp/Chat/ThreadTimeline.swift ThreadTimelineItem
//  - RunEventUi + Kind          ⇄ FloeModels/AgentThread.swift RunEventRecord (+ payload
//                               fields projected BY THE HOST — Kotlin never parses
//                               payloadJSON; see lane rule "no second protocol parser")
//  - MessageUi                  ⇄ FloePersistence PersistedMessage (role subset)
//  - AttachmentChipUi           ⇄ FloeApp/Chat/UserMessageBubble.swift AttachmentChipItem
//  - StagedAttachmentUi         ⇄ FloeModels/AgentThread.swift AttachmentRef + Android
//                               SAF import lifecycle (CHA-ATTACH-INGEST-AND / -LIFECYCLE-AND)
//  - ApprovalCardUi             ⇄ FloeApp/Remote/ConversationCenter.swift PendingApproval
//                               (identity = runID + callID; raw provider call ids are NOT
//                               unique across runs — the card scopes by both)
//  - ApprovalTargetUi           ⇄ FloeModels/ToolCall.swift ToolScope
//  - PendingInputUi             ⇄ FloeModels/RunningInput.swift PendingUserInput
//  - PlanUi / GoalUi / ChecklistUi ⇄ FloeAgentRuntime PlanningModels/GoalModels +
//                               TaskChecklist projections
//  - UsageUi                    ⇄ FloeApp/Chat/ThreadDetailViewModel.swift ThreadUsageSummary
//  - ChildRunUi / ToolDecisionUi ⇄ ThreadTimeline.swift ChildRunRecord projection +
//                               ToolDecisionAnnotation
//  - ModelOptionUi              ⇄ ModelProfile: saved UUID vs wire id vs display name stay
//                               THREE DISTINCT fields (contract).
//  - ConversationListItemUi     ⇄ FloePersistence ConversationRecord (subset)
//  - BulkReceiptUi              ⇄ FloeApp/Chat/TaskBulkManagement.swift TaskBulkSummary
//
// These types carry NO business logic, NO persistence and NO wire calls. They
// are supplied by the host (shared Swift services behind the accepted bridge)
// and consumed by the composables in this module. IDs are host-authored strings
// (existing model UUIDs / run ids); this module never mints authoritative ids,
// grants or sessions.

package com.floe.android.feature.conversation

import com.floe.android.contracts.EventCursor
import com.floe.android.contracts.Revision

/* --------------------------------- identity -------------------------------- */

/**
 * One bound presentation session of a conversation thread. [conversationId] is
 * the host task identity (existing ConversationRecord.id uuidString);
 * [sessionEpoch] is owned by [ConversationFlowHolder] and increases on every
 * rebind, so a late host projection or callback addressed to an older epoch is
 * provably stale and is ignored (the provider flow's epoch contract, reused
 * here for threads; iOS achieves the same with per-conversation view models).
 */
data class ConversationSessionToken(
    val conversationId: String,
    val sessionEpoch: Long,
) {
    init {
        require(sessionEpoch >= 0) { "sessionEpoch must be non-negative" }
    }

    fun isCurrentFor(other: ConversationSessionToken): Boolean =
        conversationId == other.conversationId && sessionEpoch == other.sessionEpoch
}

/* --------------------------------- timeline -------------------------------- */

/** Persisted run-event kinds (⇄ RunEventRecord.Kind raw values, preserved). */
enum class RunEventKindUi(val swiftRaw: String) {
    ASSISTANT_TEXT("assistantText"),
    REASONING("reasoning"),
    TOOL_REQUEST("toolRequest"),
    TOOL_RESULT("toolResult"),
    TERMINAL("terminal"),
    FILE("file"),
    APPROVAL("approval"),
    ERROR("error"),
    USAGE("usage"),
    CHECKPOINT("checkpoint"),
    STATUS("status"),
    AUTO_APPROVED("autoApproved"),
    NOTICE("notice"),
}

/** One digest-addressed tool artifact (⇄ ToolArtifactReference). Bytes are never
 * carried here; previews load only through an explicit host-verified URI the
 * host chose to publish, and only when that projection says the host verified
 * the recorded digest. */
data class ToolArtifactUi(
    val id: String,
    val mimeType: String,
    val byteCount: Int,
    /** Recorded relative path (⇄ relativePath) — display only. */
    val relativePath: String,
    val sha256: String,
    /** True only after the host re-read and re-verified bytes == digest. */
    val hostVerified: Boolean = false,
    /** Explicit content/preview URI the host resolved, or null when the host
     * cannot expose one. This module never derives a filesystem path itself. */
    val previewUri: String? = null,
)

/** Host-projected fields of one tool event (payload decode authority stays
 * with the shared Swift core; these slots mirror the exact keys StepGroupView
 * and ToolCallCardView read). */
data class ToolEventProjectionUi(
    val callId: String,
    val toolName: String,
    /** Raw producer vocabulary ("ok"/"failed"/"pending"/"denied"/"expired"/
     * "cancelled"/"needsUser"/"running"/…); presentation maps it, never re-times it. */
    val statusRaw: String,
    val inputSummary: String? = null,
    val resultSummary: String? = null,
    /** Approval outcome projected for this call (⇄ approval/autoApproved rows). */
    val approvalSummary: String? = null,
    val durationSeconds: Double? = null,
    val artifacts: List<ToolArtifactUi> = emptyList(),
    /** Harness suppression is host-authoritative protocol bookkeeping; the
     * projection marks it so the timeline keeps skipping the paired rows. */
    val harnessSuppressed: Boolean = false,
    val outcomeUnknown: Boolean = false,
)

/** One SEALED per-item run output ("this run produced this user file"), as
 * the host re-derived it from the run's OWN durable toolResult records and
 * the native verified availability view. Nothing here comes from model
 * markdown, raw paths or arbitrary artifact metadata; [displayName] and
 * [mimeType] are labels only — every byte access re-enters the native
 * owner through (runId, outputId) and re-verifies there. */
data class RunOutputCardUi(
    val runId: String,
    val outputId: String,
    val producerCallId: String,
    val displayName: String,
    val mimeType: String,
    /** Sealed byte count (display only; the native reader re-measures). */
    val byteCount: Long,
    /** Native availability view: "available" | "missing" | "changed" |
     * "oversized" | "rejected" | "loading" | "unavailable". Only "available"
     * ever enables an action; other tokens render visible, honest states. */
    val availabilityRaw: String,
    /** Transient host action state (RAM only, never persisted): null |
     * "saving" | "saved" | "cancelled" | "failed" | "opening". */
    val actionStateRaw: String? = null,
)

/** One verified per-run workspace file change (⇄ iOS RunFileChange), as the
 * host re-derived it from the run's OWN durable toolResult success receipts.
 * [path] is a DISPLAY-ONLY workspace-relative receipt label: it never
 * authorizes a filesystem read and never re-enters the workspace guard —
 * the row proves "this run genuinely added/changed this file", nothing
 * more. Generated (sealed) outputs stay in [RunOutputCardUi] under their
 * authoritative per-run output IDs; a publish can only mark a file this run
 * already changed as [ACTION_DELIVERED], never mint a workspace write.
 * [actionRaw] is the closed vocabulary added/edited/moved/deleted/saved/
 * delivered; the presentation localizes it, never re-interprets it. */
data class RunFileChangeUi(
    /** Stable row key within one run's list ("path:<path>"; a path appears
     * once — later receipts for it merge into the same entry). */
    val id: String,
    val path: String,
    val actionRaw: String,
    /** The producing tool name (bounded diagnostics vocabulary only). */
    val toolName: String,
) {
    companion object {
        const val ACTION_ADDED = "added"
        const val ACTION_EDITED = "edited"
        const val ACTION_MOVED = "moved"
        const val ACTION_DELETED = "deleted"
        const val ACTION_SAVED = "saved"
        const val ACTION_DELIVERED = "delivered"
    }
}

/** One persisted run event projected for display. */
data class RunEventUi(
    val id: String,
    val runId: String,
    val sequence: Int,
    val kind: RunEventKindUi,
    /** "HH:mm"-style label the host resolved from createdAt. */
    val timeLabel: String,
    /** ⇄ status payload["state"] — run-state name for status rows. */
    val stateName: String? = null,
    /** ⇄ status payload["reason"] — durable reason (job-wait etc). */
    val statusReason: String? = null,
    /** ⇄ error payload message / notice text — already redacted by the host. */
    val message: String? = null,
    /** ⇄ assistantText payload["text"]. */
    val assistantText: String? = null,
    /** ⇄ reasoning payload excerpt. */
    val reasoningExcerpt: String? = null,
    /** ⇄ terminal payload["stopReason"]. */
    val stopReason: String? = null,
    /** Filled for toolRequest/toolResult/approval/autoApproved kinds. */
    val tool: ToolEventProjectionUi? = null,
)

/** One attachment chip of a persisted message (⇄ AttachmentChipItem: the REAL
 * part kind renders, image never masquerades as file). */
data class AttachmentChipUi(
    val id: String,
    val name: String,
    /** ⇄ MessagePart.Kind subset that can be an attachment. */
    val isImage: Boolean,
    val attachmentId: String?,
)

/** Message roles the thread renders. Unknown raw roles keep the honest
 * "other" rendering instead of silently becoming assistant text. */
enum class MessageRoleUi(val swiftRaw: String) {
    USER("user"),
    ASSISTANT("assistant"),
    GOAL_CONTINUATION("goalContinuation"),
    SYSTEM("system"),
    OTHER("");

    companion object {
        fun from(raw: String): MessageRoleUi =
            entries.firstOrNull { it.swiftRaw == raw } ?: OTHER
    }
}

data class MessageUi(
    val id: String,
    val conversationId: String,
    val runId: String?,
    val role: MessageRoleUi,
    val text: String,
    val attachmentChips: List<AttachmentChipUi> = emptyList(),
    val timeLabel: String,
    /** Trusted internal notices render the host's concise user-facing summary
     * (⇄ InternalNoticeProjection / ProposalDecisionPresentation); raw template
     * bytes never reach the ordinary surface, and `trustedNotice` says why. */
    val trustedNoticeSummary: String? = null,
    /** Original full wire timestamp for chronology; never sort by display HH:mm. */
    val createdAtEpochMillis: Long? = null,
    val sharedToolResults: List<SharedToolResultUi> = emptyList(),
    val sharedToolResultCount: Int = 0,
)

data class SharedToolResultUi(val name: String, val summary: String, val status: String?)

/* -------------------------------- approvals -------------------------------- */

/** ⇄ FloeModels ToolScope: what the call may touch, host-projected. */
sealed interface ApprovalTargetUi {
    data object Local : ApprovalTargetUi
    data class Host(val hostId: String) : ApprovalTargetUi
    data class HostPath(val hostId: String, val path: String) : ApprovalTargetUi
}

/** The four grant tiers the approval card offers (⇄ ApprovalScopeChoice). */
enum class ApprovalScopeChoiceUi(val swiftRaw: String) {
    ONCE("once"),
    TASK("task"),
    PROJECT("project"),
    HOST("host"),
}

/**
 * A pending human decision bound to one EXACT call in one EXACT run
 * (⇄ PendingApproval). `id` is the provider call id — deliberately NOT unique
 * across runs — so [runId] is part of every identity comparison
 * (APR-CALL-BOUND). [workspaceId] is the workspace captured when the approval
 * first became visible: an allowed workspace action is denied if the user
 * switches roots (the host enforces; the UI preserves the identity).
 */
data class WorkspaceFileApprovalUi(
    val workspaceId: String,
    val operation: String,
    val targetPath: String,
    val source: String,
    val overwrite: String,
    val precondition: String,
    val sourcePath: String? = null,
    val sourcePrecondition: String? = null,
    val expectedOccurrences: Long? = null,
    val recursive: Boolean? = null,
    val outputDisplayName: String? = null,
    val managedService: WorkspaceServiceApprovalUi? = null,
) {
    override fun toString(): String = "WorkspaceFileApprovalUi(operation=$operation, details=redacted)"
}

data class WorkspaceServiceApprovalUi(
    val runtime: String,
    val port: Int,
    val cwd: String,
    val arguments: List<String>,
    val waitForReadiness: Boolean,
) {
    override fun toString(): String = "WorkspaceServiceApprovalUi(details=redacted)"
}

/** Private request identity only; a verified live node is still required before allowing. */
data class DeviceActionApprovalRequestUi(
    val action: String,
    val observationId: String,
    val nodeRef: String,
    val direction: String?,
    val inputKind: String?,
) {
    override fun toString(): String = "DeviceActionApprovalRequestUi(action=$action, details=redacted)"
}

data class DeviceActionApprovalUi(
    val request: DeviceActionApprovalRequestUi,
    val packageName: String,
    val className: String,
    val label: String,
    val left: Int, val top: Int, val right: Int, val bottom: Int,
    val canonicalTargetDigest: String,
) {
    override fun toString(): String = "DeviceActionApprovalUi(details=redacted)"
}

/** Full local-only shell review, never an execution grant. */
internal fun escapePrivateShellText(value: String): String = buildString {
    var index = 0
    while (index < value.length) {
        val cp = Character.codePointAt(value, index)
        when (cp) {
            0x5c -> append("\\\\")
            0x22 -> append("\\\"")
            0x0a -> append("\\n")
            0x0d -> append("\\r")
            0x09 -> append("\\t")
            else -> when (Character.getType(cp)) {
                Character.CONTROL.toInt(), Character.FORMAT.toInt(),
                Character.LINE_SEPARATOR.toInt(), Character.PARAGRAPH_SEPARATOR.toInt(),
                Character.SURROGATE.toInt(), Character.UNASSIGNED.toInt() ->
                    append("\\u{").append(cp.toString(16).uppercase()).append('}')
                else -> appendCodePoint(cp)
            }
        }
        index += Character.charCount(cp)
    }
}

/** Split without bisecting a surrogate pair or an escaped control token. */
internal fun chunkPrivateShellText(value: String, limit: Int = 2048): List<String> {
    require(limit >= 16)
    val escaped = escapePrivateShellText(value)
    if (escaped.isEmpty()) return listOf("")
    val chunks = mutableListOf<String>()
    val current = StringBuilder()
    var index = 0
    while (index < escaped.length) {
        val end = if (escaped[index] == '\\' && index + 1 < escaped.length) {
            if (escaped[index + 1] == 'u' && index + 2 < escaped.length && escaped[index + 2] == '{') {
                val closing = escaped.indexOf('}', index + 3)
                if (closing >= 0) closing + 1 else index + 2
            } else index + 2
        } else index + Character.charCount(Character.codePointAt(escaped, index))
        if (current.isNotEmpty() && current.length + end - index > limit) {
            chunks += current.toString()
            current.setLength(0)
        }
        current.append(escaped, index, end)
        index = end
    }
    if (current.isNotEmpty()) chunks += current.toString()
    return chunks
}

data class LocalShellApprovalUi(
    val environmentId: String,
    val workspaceId: String,
    val targetRevision: Long,
    val command: String,
    val cwd: String,
    val timeoutSeconds: Double,
    val maxOutputBytes: Int,
    val environmentTransaction: Boolean,
    val shellPrivateBytes: Int? = null,
    val shellPrivateSHA256: String? = null,
    val stdinPresent: Boolean = false,
    val envCount: Int = 0,
    val stdin: String? = null,
    /** Null until the complete private page has been verified. */
    val env: Map<String, String>? = null,
    val nativeEpoch: Long? = null,
) {
    override fun toString(): String = "LocalShellApprovalUi(details=redacted)"
}

/** Full, ephemeral human review of a single scheduled-task creation. */
data class ScheduleCreateApprovalUi(
    val title: String,
    val prompt: String,
    val cadence: String,
    val scheduledAt: String,
    val timezone: String,
    val weekday: Int?,
    val intervalSeconds: Long?,
    val upstreamRunId: String?,
    val workspaceId: String?,
    val modelId: String,
    val environmentId: String?,
    val approvalMode: String,
    val recoveryPolicy: String,
    val notificationPolicy: String,
) {
    override fun toString(): String = "ScheduleCreateApprovalUi(details=redacted)"
}

/** Complete private tab operation, scoped to the currently visible card. */
data class BrowserTabApprovalUi(
    val operation: String,
    val url: String?,
    val title: String?,
    val tabId: String? = null,
    val tabIndex: Int? = null,
    val tabCount: Int? = null,
) {
    /** Match the native private presentation contract; never infer a tab from a URL. */
    fun isWellFormed(): Boolean = when (operation) {
        "create" -> tabId == null && tabIndex == null && tabCount == null && url == null && title == null
        "activate", "close" -> isCanonicalTabId(tabId) &&
            tabCount != null && tabCount > 1 && tabIndex != null && tabIndex in 1..tabCount &&
            isSafeDisplayText(url, 2_048) && isSafeDisplayText(title, 512)
        else -> false
    }

    /** An ordinal alone is insufficient if the tab strip is momentarily stale. */
    fun isReviewable(): Boolean = isWellFormed() && (operation == "create" ||
        !url.isNullOrBlank() || !title.isNullOrBlank())

    private fun isCanonicalTabId(value: String?): Boolean = value != null &&
        runCatching { java.util.UUID.fromString(value).toString() == value }.getOrDefault(false)

    private fun isSafeDisplayText(value: String?, maximumBytes: Int): Boolean {
        if (value == null) return true
        if (value.isBlank() || value.toByteArray(Charsets.UTF_8).size > maximumBytes) return false
        var offset = 0
        while (offset < value.length) {
            val scalar = Character.codePointAt(value, offset)
            when (Character.getType(scalar)) {
                Character.CONTROL.toInt(), Character.FORMAT.toInt(),
                Character.LINE_SEPARATOR.toInt(), Character.PARAGRAPH_SEPARATOR.toInt(),
                Character.SURROGATE.toInt(), Character.UNASSIGNED.toInt() -> return false
            }
            offset += Character.charCount(scalar)
        }
        return true
    }

    override fun toString(): String = "BrowserTabApprovalUi(redacted)"
}

/** Private, generation-bound browser interaction. Typed text is never carried. */
data class BrowserInteractionApprovalUi(
    val operation: String,
    val tabId: String,
    val documentId: String,
    val url: String,
    val title: String?,
    val ref: String?,
    val role: String?,
    val label: String?,
    val textBytes: Long?,
    val submit: Boolean?,
    val deltaX: Double?,
    val deltaY: Double?,
) {
    private fun safe(value: String?, limit: Int): Boolean {
        if (value == null) return true
        if (value.isBlank() || value.toByteArray(Charsets.UTF_8).size > limit) return false
        var offset = 0
        while (offset < value.length) {
            val cp = Character.codePointAt(value, offset)
            when (Character.getType(cp)) {
                Character.CONTROL.toInt(), Character.FORMAT.toInt(),
                Character.LINE_SEPARATOR.toInt(), Character.PARAGRAPH_SEPARATOR.toInt(),
                Character.SURROGATE.toInt(), Character.UNASSIGNED.toInt() -> return false
            }
            offset += Character.charCount(cp)
        }
        return true
    }

    fun isWellFormed(): Boolean {
        if (!runCatching { java.util.UUID.fromString(tabId).toString() == tabId }.getOrDefault(false) ||
            !safe(documentId, 128) || !safe(url, 2_048) || !safe(title, 512) ||
            !safe(ref, 128) || !safe(role, 128) || !safe(label, 512)) return false
        val target = ref != null && (role != null || label != null)
        return when (operation) {
            "click" -> target && textBytes == null && submit == null && deltaX == null && deltaY == null
            "type" -> target && textBytes != null && textBytes >= 0 && submit != null && deltaX == null && deltaY == null
            "scroll" -> ref == null && role == null && label == null && textBytes == null && submit == null &&
                deltaX != null && deltaX.isFinite() && deltaY != null && deltaY.isFinite()
            else -> false
        }
    }

    override fun toString(): String = "BrowserInteractionApprovalUi(redacted)"
}

/** A verified private screenshot; retained only while its approval lease is visible. */
internal fun browserVisualFitPoint(
    originalWidth: Int, originalHeight: Int, decodedWidth: Int, decodedHeight: Int,
    x: Double, y: Double, viewportWidth: Float, viewportHeight: Float,
): Pair<Float, Float> {
    val scale = minOf(viewportWidth / decodedWidth, viewportHeight / decodedHeight)
    val left = (viewportWidth - decodedWidth * scale) / 2f
    val top = (viewportHeight - decodedHeight * scale) / 2f
    return (left + (x / originalWidth).toFloat() * decodedWidth * scale) to
        (top + (y / originalHeight).toFloat() * decodedHeight * scale)
}

data class BrowserVisualApprovalUi(
    val url: String,
    val title: String?,
    val screenshot: android.graphics.Bitmap,
    val originalWidth: Int,
    val originalHeight: Int,
    val nativeEpoch: Long,
    val pointX: Double,
    val pointY: Double,
    val fallbackReason: String,
) {
    fun isWellFormed(): Boolean = nativeEpoch > 0 && !screenshot.isRecycled &&
        originalWidth > 0 && originalHeight > 0 && screenshot.width > 0 && screenshot.height > 0 &&
        pointX.isFinite() && pointY.isFinite() && pointX >= 0 && pointY >= 0 &&
        pointX < originalWidth && pointY < originalHeight &&
        fallbackReason in setOf("noStructuredTarget", "insufficientStructuredInformation")

    override fun toString(): String = "BrowserVisualApprovalUi(redacted)"
}

data class ApprovalCardUi(
    val approvalId: String,           // ⇄ toolCall.id (provider call id)
    val runId: String,
    val conversationId: String,
    val workspaceId: String?,
    val toolName: String,
    val target: ApprovalTargetUi,
    val scopeDescription: String,
    /** Why the policy escalated to a human (host-provided, redacted). */
    val reason: String,
    /** Deterministic catalog risk labels — never model-derived
     * (⇄ PendingApproval.riskLabels; imported content cannot add any). */
    val riskLabels: Set<String>,
    val isSideEffecting: Boolean,
    val requestedAtLabel: String,
    /** Foldable exact evidence (⇄ argumentSummary): host-projected key-sorted
     * argument lines, size-capped and redacted upstream. Display-only. */
    val evidenceLines: List<String>,
    /** Exact native request identity; absent means the runtime must be updated. */
    val requestGeneration: String? = null,
    val approvalRevision: String? = null,
    val descriptorIdentity: String? = null,
    val requestedScope: String? = null,
    val workspaceVerified: Boolean = false,
    val actionKind: String? = null,
    val actionPackage: String? = null,
    val workspaceAction: WorkspaceFileApprovalUi? = null,
    val localShellAction: LocalShellApprovalUi? = null,
    val scheduleCreateAction: ScheduleCreateApprovalUi? = null,
    val browserTabAction: BrowserTabApprovalUi? = null,
    val browserInteractionAction: BrowserInteractionApprovalUi? = null,
    val browserVisualAction: BrowserVisualApprovalUi? = null,
    val deviceAction: DeviceActionApprovalUi? = null,
    /** The generation and descriptor are verified independently of whether
     * enough action detail exists to allow the request. */
    val identityVerified: Boolean = false,
    /** True only when this presentation is sufficient for a decision. */
    val scopeVerified: Boolean = false,
) {
    /** Exact card identity: runID + callID (the membership predicate rule). */
    val key: String get() = "$runId/$approvalId"
}

enum class DeviceApprovalStopPhaseUi { STOPPING, FAILED, STOPPED }

/**
 * Host-owned projection that a user Stop/Takeover already retired one device
 * approval of this run. Display and decision-gating only: the host still
 * decides settlement from the real cancel/snapshot receipt, and a FAILED
 * phase never claims the run terminated.
 *
 * [approvalKey] binds the state to the exact call card that was retired, so a
 * later retry/incarnation with a new call is not blocked by an old stop.
 */
data class DeviceApprovalStopUi(
    val phase: DeviceApprovalStopPhaseUi,
    val approvalKey: String? = null,
    /** Captured from the real card, including explicit nulls. A reused
     * run/call ID with a new native request must not inherit the old stop. */
    val identityCaptured: Boolean = false,
    val requestGeneration: String? = null,
    val approvalRevision: String? = null,
    val descriptorIdentity: String? = null,
)

/**
 * Host truth (never inferred in this module): THIS conversation owns a LIVE
 * interactive Linux terminal that currently holds the single runtime-UID
 * engine workload slot, so a proposed engine command cannot start until the
 * user explicitly decides to end that terminal.
 *
 * Both fields are opaque fences, NOT user copy: the host re-validates the
 * exact session identity and Root generation at consent time and refuses
 * rather than stopping a session that replaced this one. Null on the holder
 * means no such terminal is live, so an ordinary approval card is unchanged.
 */
data class TerminalHandoffConflictUi(
    val sessionToken: String,
    val nativeEpoch: Long,
)

/** Typed refusal of one explicitly-consented handoff: the captured terminal
 * did NOT really release the engine, so nothing was approved or dispatched.
 * [code] is a diagnostic identity for the opened details only — the ordinary
 * surface shows one short localized sentence. */
data class TerminalHandoffRefusalUi(
    val approvalKey: String,
    val code: String,
)

/* ------------------------------ pending inputs ------------------------------ */

/** ⇄ RunningInputMode (AppSettings): what Enter does while a run is active. */
enum class RunningInputModeUi(val swiftRaw: String) { QUEUE("queue"), STEER("steer") }

/** ⇄ PendingUserInputStatus (transient states ARE projected: they are the
 * durable queue vocabulary, not invented UI states). */
enum class PendingInputStatusUi(val swiftRaw: String) {
    QUEUED("queued"),
    PROMOTING("promoting"),
    STEER_PENDING("steerPending"),
    CONSUMED("consumed"),
    CANCELLED("cancelled");

    /** ⇄ isPending */
    val isPending: Boolean
        get() = this == QUEUED || this == PROMOTING || this == STEER_PENDING
}

data class PendingInputUi(
    val id: String,
    /** Projected queue text: a native-proven full short body, a bounded
     * UTF-8 PREVIEW (see [bodyState]), or the hydrated complete body after
     * the bounded `pendingInput` detail read. It is NEVER a stand-in for
     * unread content: the editor only binds a [PendingInputBodyStateUi
     * .COMPLETE] slot. User content — masked in toString below. */
    val content: String,
    val status: PendingInputStatusUi,
    val mode: RunningInputModeUi,
    /** App-layer execution-mode raw ("agent"/"browserHandoff"/…). */
    val executionModeRaw: String,
    val position: Long,
    /** Trusted proposal-decision rows show the concise localized summary
     * instead of the raw grant/target payload (⇄ ProposalDecisionPresentation
     * .summary(for:)); null = show content verbatim. */
    val trustedSummary: String? = null,
    /** REAL durable UTF-8 length from the wire (null = a legacy page that
     * never reported it — unknown, never guessed). */
    val contentBytes: Long? = null,
    /** Body truthfulness of [content] (queue-content repair G04R2). */
    val bodyState: PendingInputBodyStateUi = PendingInputBodyStateUi.NOT_READ,
    /** The durable row's CAS version (`pendingInput.<uuid>` / updatedAt),
     * proven by the `run.snapshot` lane only. null = no version observed. */
    val inputVersion: String? = null,
) {
    val isBrowserHandoff: Boolean get() = executionModeRaw == "browserHandoff"

    /** User prompts are sensitive content: never dump them into logs. */
    override fun toString(): String =
        "PendingInputUi(id=$id, status=${status.swiftRaw}, mode=${mode.swiftRaw}, chars=${content.length})"
}

/** Body-truthfulness of one projected queue row's text (G04R2 repair). A
 * PREVIEW is a bounded excerpt and NEVER editor content; COMPLETE means the
 * slot equals the durable row text, proven by the native snapshot (a short
 * row travels whole) or by the digest-verified detail read. */
enum class PendingInputBodyStateUi { NOT_READ, PREVIEW, COMPLETE }

/** Editor hydration state for one durable queue row, published by the
 * bounded `conversation.get.detail{kind:"pendingInput"}` chain. Ready
 * carries the proven-complete text AND the native CAS version it was read
 * at; an editor binds only a Ready/COMPLETE body, and every save re-proves
 * the version against a fresh snapshot before dispatch. */
sealed interface PendingInputBodyUi {
    data object Loading : PendingInputBodyUi
    data class Ready(val text: String, val inputVersion: String) : PendingInputBodyUi
    data class Failed(val code: String) : PendingInputBodyUi
}

/* ------------------------------- plan / goal ------------------------------- */

/** ⇄ PlanExecutionRecommendation. */
enum class PlanRecommendationUi(val swiftRaw: String) { NORMAL("normal"), GOAL("goal") }

/** ⇄ PlanDraft subset the thread surface renders (status raw + decision state). */
data class PlanUi(
    val id: String,
    val title: String,
    /** ⇄ PlanStatus rawValue ("drafting"/"awaitingInput"/"ready"/"accepted"…). */
    val statusRaw: String,
    val isDecisionComplete: Boolean,
    val executionRecommendation: PlanRecommendationUi?,
    val recommendationReason: String?,
    /** ⇄ PlanDraft.revision — the number the explicit mode choice pins. */
    val revisionNumber: Int,
    /** Revision+digest identity: an accept binds to the EXACT revision the
     * user saw (host authority validates on accept; never fabricate one). */
    val revision: Revision,
    /** The durable plan's ACTUAL `digest` string from the `conversation.get`
     * plan projection (≤128). Null = not supplied by the wire: the accept
     * action then refuses honestly instead of sending a fabricated digest. */
    val digest: String? = null,
) {
    companion object {
        /** ⇄ PlanStatus awaitingInput || ready — the active-plan window. */
        fun isActiveAwaitingReview(statusRaw: String): Boolean =
            statusRaw == "awaitingInput" || statusRaw == "ready"
    }
}

/** ⇄ ConversationGoal subset for the status strip (additive goal-mode fields
 * default to "not supplied"; the confirmation affordance requires the REAL
 * revision identity members from the `conversation.get` goal projection). */
data class GoalUi(
    val id: String,
    val objective: String,
    /** ⇄ GoalStatus rawValue ("active"/"verifying"/"blocked"/…). */
    val statusRaw: String,
    val stepsCompleted: Int,
    val stepsTotal: Int,
    /** Latest non-terminal goal's durable revision + its CAS identity,
     * verbatim from the wire (`revisionVersion` is the envelope version the
     * `goal.confirm` command must echo). Null = no proven identity. */
    val revision: Int = 0,
    val revisionResourceID: String? = null,
    val revisionVersion: String? = null,
    val criteriaTotal: Int = 0,
    val criteriaSatisfied: Int = 0,
    val criteriaAwaitingUserConfirmation: Int = 0,
    val cycleCount: Int = 0,
    val modelCallCount: Int = 0,
    val totalIterationCount: Int = 0,
)

/**
 * The ORIGINAL durable goal row, reconstructed ONLY from the bounded
 * `conversation.get.detail` canonical-JSON read (exact UTF-8 byte offsets,
 * digest/revision proven across pages). The summary NEVER substitutes for
 * it: criteria/steps/evidence/blockers/budget text exists only here. No
 * checklist field exists on the goal by contract (the original
 * TaskChecklistStore read is a separate Main-owned lane; nothing here may
 * fake it).
 */
data class GoalCriterionRowUi(
    val id: String,
    val text: String,
    val isSatisfied: Boolean,
    val evidenceIDs: List<String>,
    val requiresUserConfirmation: Boolean,
)

data class GoalStepRowUi(
    val id: String,
    val title: String,
    val detail: String,
    /** ⇄ GoalStepStatus rawValue ("pending"/"inProgress"/"completed"/
     * "failed"/"skipped"). */
    val statusRaw: String,
    val order: Int,
)

data class GoalEvidenceRowUi(
    val id: String,
    /** ⇄ GoalEvidence.Kind rawValue. */
    val kindRaw: String,
    val reference: String,
    val summary: String,
    val fingerprint: String?,
)

data class GoalDetailUi(
    val id: String,
    val objective: String,
    val statusRaw: String,
    val revision: Int?,
    val sourcePlanID: String?,
    val sourcePlanDigest: String?,
    val criteria: List<GoalCriterionRowUi>,
    val steps: List<GoalStepRowUi>,
    val evidence: List<GoalEvidenceRowUi>,
    /** Explicit null = member absent from the durable row; empty list =
     * genuinely empty (the two render differently, never conflated). */
    val blockingConditions: List<String>?,
    val stoppingConditions: List<String>?,
    val maxCycles: Int?,
    val maxModelCalls: Int?,
    val cycleCount: Int,
    val modelCallCount: Int,
    val totalIterationCount: Int,
)

/** The ORIGINAL durable plan row (same detail read, `kind:"plan"`). */
data class PlanSectionRowUi(
    val id: String,
    val title: String,
    val body: String,
    val order: Int,
)

data class PlanAssumptionRowUi(
    val id: String,
    val text: String,
    val isAccepted: Boolean,
)

data class PlanRiskRowUi(
    val id: String,
    val text: String,
    val mitigation: String?,
    /** ⇄ PlanRisk.Severity rawValue. */
    val severityRaw: String,
)

data class PlanCriterionRowUi(
    val id: String,
    val text: String,
    val verification: String,
)

data class PlanDetailUi(
    val id: String,
    val revision: Int,
    /** ⇄ PlanStatus rawValue. */
    val statusRaw: String,
    val title: String,
    val summary: String,
    val sections: List<PlanSectionRowUi>,
    val assumptions: List<PlanAssumptionRowUi>,
    val risks: List<PlanRiskRowUi>,
    val criteria: List<PlanCriterionRowUi>,
    val digest: String?,
)

/** The bounded detail-read state for one conversation row (goal or plan).
 * All-or-nothing: READY carries ONLY a fully accumulated + digest-proven
 * canonical row; any mid-chain refusal keeps the LAST state visible and
 * reports typed failure honestly (never a partial row). */
/**
 * The ORIGINAL durable task-checklist row (`TaskChecklistStore`) read over
 * the SAME `conversation.get.detail` wire with `kind:"checklist"`. Its
 * step evidence is MODEL-AUTHORED progress material: `finished` means every
 * step settled (completed OR cancelled) and NEVER proves Goal
 * confirmation/completion; cancelled steps stay distinct from completed
 * ones. Ordinary sessions only — the temporary ceiling has no checklist
 * producer by contract.
 */
data class ChecklistDetailUi(
    /** The reply identity: the ACTUAL checklist.runID. */
    val runID: String,
    val revision: Int,
    val title: String,
    /** Reply-level status: "finished" (all steps settled, including
     * cancelled) or "inProgress". */
    val statusRaw: String,
    val steps: List<ChecklistStepUi>,
    /** Native reset tombstone; a reset row is closed progress, not a result. */
    val wasReset: Boolean = false,
)

sealed interface PlanGoalDetailStateUi {
    data object Idle : PlanGoalDetailStateUi
    data object Loading : PlanGoalDetailStateUi
    /** The durable row genuinely is not there (native absence reply or the
     * checklist `notFound` typed refusal — never presented as an error). */
    data object Absent : PlanGoalDetailStateUi
    data class Failed(val code: String) : PlanGoalDetailStateUi
    data class GoalReady(val row: GoalDetailUi) : PlanGoalDetailStateUi
    data class PlanReady(val row: PlanDetailUi) : PlanGoalDetailStateUi
    data class ChecklistReady(val row: ChecklistDetailUi) : PlanGoalDetailStateUi
}

/** ⇄ TaskChecklist step statuses. */
enum class ChecklistStepStatusUi(val swiftRaw: String) {
    PENDING("pending"),
    IN_PROGRESS("inProgress"),
    COMPLETED("completed"),
    BLOCKED("blocked"),
    CANCELLED("cancelled"),
}

data class ChecklistStepUi(
    val id: String,
    val title: String,
    val status: ChecklistStepStatusUi,
    val evidence: List<String>,
)

data class ChecklistUi(
    val title: String,
    val currentStepTitle: String?,
    val progressSummary: String,
    val steps: List<ChecklistStepUi>,
    /** The checklist's owning durable run. The top strip presents it ONLY
     * while this equals the selected ACTIVE run; a prior round's unfinished
     * or failed steps stay in durable history but are never shown as current. */
    val runId: String? = null,
    val revision: Int = 0,
    val isFinished: Boolean = false,
    /** Native reset tombstone: a reset round is closed, not progress. */
    val wasReset: Boolean = false,
) {
    /** True only for the current visible round (retires at terminal/new round). */
    fun isCurrent(selectedRunId: String?, selectedRunState: String?): Boolean {
        if (runId == null || selectedRunId == null ||
            !runId.equals(selectedRunId, ignoreCase = true)
        ) return false
        if (isFinished || wasReset) return false
        return selectedRunState == null || ChecklistPresentationRules.isActiveRunState(selectedRunState)
    }
}

/** Project one fully-read canonical checklist row into the top-strip summary.
 * Used only after the bounded detail chain proves the row; the live/session
 * summary remains the first-frame source. The progress fraction is deliberately
 * numeric and language-neutral because this module has no Context. */
fun ChecklistDetailUi.asCurrentChecklistUi(): ChecklistUi {
    val completed = steps.count { it.status == ChecklistStepStatusUi.COMPLETED }
    return ChecklistUi(
        title = title,
        currentStepTitle = steps.firstOrNull { it.status == ChecklistStepStatusUi.IN_PROGRESS }?.title,
        progressSummary = "$completed/${steps.size}",
        steps = steps,
        runId = runID,
        revision = revision,
        isFinished = statusRaw == "finished",
        wasReset = wasReset,
    )
}

/* --------------------------- children & decisions --------------------------- */

/** Durable delegated-child record (⇄ ChildRunRecord projection). The child
 * state is its own vocabulary — the host resolves the localized title. */
data class ChildRunUi(
    val id: String,
    val parentRunId: String,
    val delegateCallId: String,
    val stateName: String,
    /** Host-localized child-state title (never a raw machine name). */
    val stateTitle: String,
    val isTerminal: Boolean,
    val title: String,
    val summary: String?,
    val startedAtLabel: String,
)

/** A validated decision projected onto its tool call (⇄ ToolDecisionAnnotation).
 * [runId] is null only for legacy uncorrelated rows — presentation then falls
 * back exactly like the Swift helper does. */
data class ToolDecisionUi(
    val id: String,
    val callId: String,
    val runId: String?,
    val proposalId: String,
    /** Raw recorded decision vocabulary ("applied"/"rejected"/…). */
    val decision: String,
    /** Concise decision-specific localized sentence (host-resolved). */
    val summary: String,
)

/** One row of a delegated child's durable transcript (same projection family
 * as the parent thread; opened on demand, never prefetched). */
data class ChildRunDetailUi(
    val childRunId: String,
    val title: String,
    val stateName: String,
    val rows: List<TimelineRowUi>,
)

/* -------------------------------- attachments ------------------------------- */

/** ⇄ AttachmentRef.Kind. */
enum class AttachmentKindUi(val swiftRaw: String) {
    IMAGE("image"),
    DOCUMENT("document"),
    AUDIO("audio"),
    OTHER("other"),
}

/** Host-projected import lifecycle of one staged attachment
 * (CHA-ATTACH-LIFECYCLE-AND: progress, cancel, retry and failure are real;
 * a late callback cannot resurrect a removed row). */
sealed interface AttachmentImportUi {
    /** Bytes durably staged (bookmark/lease held by the host) — sendable. */
    data object Ready : AttachmentImportUi
    /** Ingest running; fraction null when the source cannot report one. */
    data class InProgress(val fraction: Float?) : AttachmentImportUi
    /** Honest failure with host-resolved, secret-free message. */
    data class Failed(val message: String) : AttachmentImportUi
}

/**
 * A composer-staged attachment. Carries the REAL name/MIME/size/digest the host
 * recorded from the picked URI (no JSON-binary fabrication), and its ownership
 * conversation — a staged row never applies to another task.
 */
data class StagedAttachmentUi(
    val id: String,
    val displayName: String,
    val mimeType: String,
    val kind: AttachmentKindUi,
    val byteCount: Long,
    val sha256: String,
    val ownerConversationId: String,
    val import: AttachmentImportUi,
) {
    val isReady: Boolean get() = import == AttachmentImportUi.Ready
    val isProcessing: Boolean get() = import is AttachmentImportUi.InProgress

    /** Digest/name are user-content-derived; keep the default data-class output
     * but never append secret-shaped payloads. (displayName is a file name; the
     * class carries no secret fields by construction.) */
    override fun toString(): String =
        "StagedAttachmentUi(id=$id, kind=${kind.swiftRaw}, bytes=$byteCount, import=${import::class.simpleName})"
}

/**
 * Explicit local Design action for ONE persisted private attachment.
 *
 * This carries the REAL conversation/message/attachment identities only; it
 * is an identity, never a permission. The App resolves the actual binding and
 * the native design owner re-verifies the attachment row, storage layer and
 * digest before any design write. Temporary chats never produce this request.
 */
data class AttachmentDesignRequest(
    val conversationId: String,
    val messageId: String,
    val attachmentId: String,
    val displayName: String,
    val isImage: Boolean,
)

/** Request to open one persisted message attachment (⇄ ChatAttachmentOpenRequest). */
data class AttachmentOpenRequest(
    val conversationId: String,
    val messageId: String,
    val attachmentId: String?,
    val displayName: String = "",
) {
    val key: String get() = "$conversationId/$messageId/${attachmentId ?: "missing"}"
}

/* ------------------------------- composer chips ----------------------------- */

/** ⇄ ComposerProject (workspace scope of the conversation; selection of an
 * existing task's workspace is immutable in the thread composer). */
data class ProjectOptionUi(val id: String, val name: String)

/**
 * One selectable model (⇄ ModelProfile via center.providerAndModel). The three
 * identities stay DISTINCT by construction: [modelId] is the saved host UUID,
 * [remoteModelId] the wire id outbound requests use, [displayName] the user
 * label (contract; Android is cloud-only — no local model rows exist here).
 */
data class ModelOptionUi(
    val modelId: String,
    val remoteModelId: String,
    val displayName: String,
    val providerId: String,
    val providerName: String,
    /** Enabled + configured + actually usable (SKL-DISCOVER-USABLE rule for
     * capability chips elsewhere reuses the same availability enum). */
    val isUsable: Boolean,
    /** Real `ModelLimits.contextTokens` from `config.models.list`; 0 = the
     * saved profile did not report a positive window (ring stays hidden). */
    val contextWindowTokens: Int = 0,
)

/** ⇄ AgentExecutionMode. */
enum class ChatReasoningUi(val swiftRaw: String) {
    FAST("fast"),
    AUTOMATIC("automatic"),
    LOW("low"),
    MEDIUM("medium"),
    HIGH("high"),
    MAXIMUM("maximum"),
}

enum class AgentExecutionModeUi(val swiftRaw: String) {
    AGENT("agent"),
    CHAT("chat"),
    PLAN("plan"),
    GOAL("goal"),
}

/** ⇄ AgentExecutionTarget: only local exists until host remote tools land. */
enum class ExecutionTargetUi(val swiftRaw: String) { LOCAL("local") }

/** ⇄ TaskApprovalMode (taskPolicy.resolvedApprovalMode projection). */
enum class ApprovalModeUi(val swiftRaw: String) {
    ASK("ask"),
    AUTOMATIC("automatic"),
    FULL_ACCESS("fullAccess"),
}

/* ---------------------------------- usage ---------------------------------- */

/** ⇄ ThreadUsageSummary (computed properties preserved). */
data class UsageUi(
    val inputTokens: Int,
    val outputTokens: Int,
    val contextTokens: Int,
    val contextWindowTokens: Int,
    val isEstimatedLive: Boolean,
    val cacheReadTokens: Int? = null,
    val cacheWriteTokens: Int? = null,
    val reasoningTokens: Int? = null,
    val tokensPerSecond: Double? = null,
    val timeToFirstTokenMs: Int? = null,
    val totalDurationMs: Int? = null,
) {
    val totalTokens: Int
        get() = inputTokens + outputTokens + (cacheReadTokens ?: 0) + (cacheWriteTokens ?: 0)

    val contextFraction: Double
        get() = if (contextWindowTokens <= 0) 0.0
        else minOf(1.0, contextTokens.toDouble() / contextWindowTokens.toDouble())

    val cacheHitRate: Double?
        get() {
            val read = cacheReadTokens ?: return null
            val cacheable = inputTokens + read + (cacheWriteTokens ?: 0)
            return if (cacheable <= 0) null else read.toDouble() / cacheable.toDouble()
        }
}

/* --------------------------- composer balance ---------------------------- */

/** Closed display kind of the trailing composer balance chip (⇄ iOS 436
 * ComposerBalanceSummary). The App host resolves the real opt-in account;
 * the feature module only formats localized copy and never reads keys. */
enum class ComposerBalanceBadgeKind {
    PLAIN,
    HIDDEN,
    AMOUNT,
    PERCENT,
    UNLIMITED,
    TEXT,
    CHECKING,
    FAILED,
    UNAVAILABLE,
}

data class ComposerBalanceBadgeUi(
    val kind: ComposerBalanceBadgeKind,
    /** Preformatted currency amount / percentage / account headline, or null. */
    val value: String? = null,
    /** True when the amount is the last successful read (prefixed "Last "). */
    val prefixLast: Boolean = false,
    val warning: Boolean = false,
    val busy: Boolean = false,
    /** True only when this provider has an enabled opt-in balance query. */
    val enabled: Boolean = false,
)

data class ComposerBalanceItemUi(
    val label: String,
    val headline: String,
    val fraction: Float?,
    val isLow: Boolean,
    val resetAtLabel: String?,
)

/** Inline details panel state for the trailing composer balance control. */
data class ComposerBalanceDetailsUi(
    val enabled: Boolean,
    val busy: Boolean,
    val cooldownSeconds: Int,
    /** Closed problem token (`KEY`/`DENIED`/`FORMAT`/`NETWORK`/`LIMITED`). */
    val problemRaw: String? = null,
    val isLow: Boolean = false,
    val isEmpty: Boolean = true,
    val items: List<ComposerBalanceItemUi> = emptyList(),
    val checkedAtLabel: String? = null,
    val stale: Boolean = false,
)

data class ComposerBalanceUi(
    val providerId: String,
    val providerName: String,
    val badge: ComposerBalanceBadgeUi,
    val expanded: Boolean,
    val details: ComposerBalanceDetailsUi,
    val onToggle: () -> Unit,
    val onRefresh: () -> Unit,
    val onManage: () -> Unit,
    val onCollapse: () -> Unit,
)

/* -------------------------------- run rows --------------------------------- */

/** ⇄ RunRecord display subset (newest first ordering is host-authoritative). */
data class RunRowUi(
    val id: String,
    /** Raw state-machine name; ONLY presentation reads it through the localizer. */
    val stateName: String,
    val modelId: String?,
    val startedAtLabel: String,
    /** `conversation.get` durable mode (`chat|plan|goal|agent`) for THIS run.
     * Null = a legacy page without the member — never guessed. The Execute
     * Plan handoff uses it to stop ONLY earlier Plan owners. */
    val conversationModeRaw: String? = null,
)

/* ------------------------------- timeline rows ------------------------------ */

/**
 * One unified-timeline row (⇄ ThreadTimelineItem). ORDERING (sequence rules,
 * step grouping, dedup, live slots) is computed by the SHARED Swift authority
 * (ThreadTimelineBuilder) and arrives projected; this module never re-derives
 * event order from raw records and never parses payload JSON.
 */
sealed interface TimelineRowUi {
    val id: String

    /** ⇄ .earlierEvents — lazy page affordance for a run's older events.
     * [firstLoadedSequence] is the oldest loaded sequence so far so the module
     * can hand the host an honest EventCursor. */
    data class EarlierEvents(val runId: String, val firstLoadedSequence: Int?) : TimelineRowUi {
        override val id get() = "earlier-events.$runId"
    }

    data class UserMessage(val message: MessageUi) : TimelineRowUi {
        override val id get() = "user.${message.id}"
    }

    /** Final/interim assistant text row (from an assistantText event or a
     * persisted message; [attachedMessageId] links real returned attachments). */
    data class AssistantMessage(
        val rowId: String,
        val text: String,
        val attachedMessageId: String? = null,
        val attachmentChips: List<AttachmentChipUi> = emptyList(),
        val sharedToolResults: List<SharedToolResultUi> = emptyList(),
        val sharedToolResultCount: Int = 0,
    ) : TimelineRowUi {
        override val id get() = "assistant.$rowId"
    }

    data class Event(val event: RunEventUi) : TimelineRowUi {
        override val id get() = "event.${event.id}"
    }

    /** Consecutive reasoning/tool events collapsed into one disclosure
     * (⇄ .stepGroup). [events] are already in stored sequence order. */
    data class StepGroup(
        val groupId: String,
        val events: List<RunEventUi>,
        val isLatest: Boolean,
    ) : TimelineRowUi {
        override val id get() = "stepGroup.${events.firstOrNull()?.id ?: "empty"}"
    }

    /** Per-item sealed file outputs owned by one run, rendered beside that
     * run's recorded activity. [scanTruncated] honestly flags that the
     * native bounded scan stopped before the run tail (never "no more"). */
    data class RunOutputGroup(
        val runId: String,
        val outputs: List<RunOutputCardUi>,
        val scanTruncated: Boolean = false,
    ) : TimelineRowUi {
        override val id get() = "runOutputs.$runId"
    }

    /** The workspace files this run verifiably added/changed (⇄ iOS
     * RunFileChangesDisclosure), rendered beside the same run's recorded
     * activity and its [RunOutputGroup]. [changes] come only from genuine
     * success/effect receipts; the paths are display-only and never become
     * filesystem reads. Empty runs emit no row. */
    data class RunFileChanges(
        val runId: String,
        val changes: List<RunFileChangeUi>,
    ) : TimelineRowUi {
        override val id get() = "runFileChanges.$runId"
    }

    data class Terminal(val event: RunEventUi) : TimelineRowUi {
        override val id get() = "terminal.${event.id}"
    }

    /** Honest "no final reply" surface (⇄ .missingFinalMessage). */
    data class MissingFinal(val runId: String) : TimelineRowUi {
        override val id get() = "missingFinal.$runId"
    }

    data object LiveReasoning : TimelineRowUi { override val id get() = "live.reasoning" }
    data object LiveAssistantTail : TimelineRowUi { override val id get() = "live.tail" }
    data object LiveThinking : TimelineRowUi { override val id get() = "live.thinking" }

    data class Approval(val card: ApprovalCardUi) : TimelineRowUi {
        override val id get() = "approval.${card.key}"
    }

    /**
     * One trusted system-role lifecycle notice (for example "background work
     * updated; the task continued"). It is NOT a user message: the durable
     * row says `system`, and the body is never rendered as human speech.
     */
    data class SystemNotice(val message: MessageUi) : TimelineRowUi {
        override val id get() = "system.${message.id}"
    }
}

/* --------------------------- background job surface ------------------------- */

enum class BackgroundServiceAction { RESTART, OPEN_PREVIEW }

/**
 * One task-owned background job, projected from the durable native row
 * (`floe.taskjobs/30`). Only closed identity/state/progress fields exist: the
 * host never sends payloads, commands, output text, workspace paths or private
 * paths here, and this module never infers a terminal state from a
 * cancellation request.
 */
data class BackgroundJobUi(
    val jobId: String,
    val runId: String,
    /** Closed target class: shell / web / officeEdit / service / other. */
    val targetKind: String,
    /** Durable BackgroundJobState raw value. */
    val stateName: String,
    val terminal: Boolean,
    /** A Stop was requested; the processor has not acknowledged yet. */
    val cancellationRequested: Boolean,
    val resultAvailable: Boolean,
    val outputBytes: Long? = null,
    /** Durable progress stage/units (null = the processor reported none). */
    val progressStage: String? = null,
    val completedUnits: Int? = null,
    val totalUnits: Int? = null,
    /** `job` or `service` when this job is a required dependency. */
    val dependencyKind: String? = null,
    val dependencyState: String? = null,
    val canRestartService: Boolean = false,
    val canOpenServicePreview: Boolean = false,
) {
    /** Per-job Stop is offered only while the durable row is nonterminal. */
    val canCancel: Boolean get() = !terminal
    /** True while this exact edge still keeps its parent run parked. */
    val isPendingDependency: Boolean get() = dependencyState == "pending"
}

/* ------------------------------ thread snapshot ----------------------------- */

/** ⇄ ConversationMessagePage cursor projected for older-message paging. */
data class MessagePageCursorUi(val createdAtLabel: String, val messageId: String)

/**
 * Everything the host publishes about the ACTIVE conversation at one moment.
 * Presentation state the iOS view model owns (draft, staged attachments,
 * selected model/queue mode, temporary keep state, scroll intent) lives in
 * [ConversationFlowHolder], not here; durable facts live here.
 */
data class ThreadUiState(
    val session: ConversationSessionToken,
    val taskTitle: String,
    val isTemporary: Boolean,
    /** The host's active temporary-session incarnation id, or null when no
     * temporary session owns this conversation. Send-origin and keep/end
     * fences compare against it (late callbacks cannot touch a replacement
     * generation that reused the same id). */
    val temporaryIncarnationId: String?,
    /** ⇄ center.lastPromotedConversationID: the conversation this host just
     * atomically promoted, if any. */
    val promotedConversationId: String?,
    /** ⇄ isConversationMissing: the durable parent row is gone. */
    val isConversationMissing: Boolean,
    val hasLoaded: Boolean,
    /** ⇄ hasProviderActivity: any provider bytes have arrived this run. */
    val hasProviderActivity: Boolean,
    /** ⇄ needsProvider: no usable provider+model exists. */
    val needsProvider: Boolean,
    val runs: List<RunRowUi>,
    val selectedRunId: String?,
    /** ⇄ liveStateName (toolbar run-state text). */
    val liveStateName: String?,
    /** ⇄ isRunning (the displayed run is non-terminal). */
    val isRunning: Boolean,
    /** ⇄ isDraining: the animator is finishing a terminal stream display. */
    val isDraining: Boolean,
    /** ⇄ selectedRunWaitingForJobs (durable `awaiting.finite.job:` reason). */
    val selectedRunWaitingForJobs: Boolean,
    val rows: List<TimelineRowUi>,
    /** Pending approvals of the SELECTED run (host-scoped filter like the VM). */
    val pendingApprovals: List<ApprovalCardUi>,
    val pendingInputs: List<PendingInputUi>,
    /** Editor hydration state by durable queue-row id (G04R2 repair): the
     * full editable body exists ONLY for rows whose digest-verified detail
     * read completed (or which the native snapshot proved short/complete).
     * Rows without an entry (or in Loading/Failed) keep the editor
     * read-locked; the unread original is never replaced. */
    val pendingInputBodies: Map<String, PendingInputBodyUi> = emptyMap(),
    val models: List<ModelOptionUi>,
    val projects: List<ProjectOptionUi>,
    /**
     * The host's AUTHORITATIVE workspace binding for this task, or null when
     * the task is genuinely unbound. This is deliberately an explicit
     * projection, NOT something the presentation may infer: repository policy
     * forbids silently choosing the first project (FloeEnvironments resolves
     * session → project → shared → base with an explicit write layer, and an
     * existing task's ownership is immutable here). The composer initializes
     * its locked selection ONLY from this binding; a null stays an honest
     * "no workspace" display and a null workspaceId on the launch request.
     */
    val boundWorkspaceId: String? = null,
    val approvalMode: ApprovalModeUi,
    val usage: UsageUi?,
    /** Context window known before the first usage receipt (ring stays
     * available without inventing tokens). */
    val contextUsage: UsageUi?,
    /** ⇄ compactionStatus — host-resolved localized line. */
    val compactionStatus: String?,
    /** ⇄ canContinue inputs: durable state + live ownership. */
    val canContinue: Boolean,
    /** ⇄ ThreadDetailViewModel.canContinueTruncatedAnswer: the newest round's
     * own durable terminal event proves a provider output-length cut that no
     * newer status event or live owner has resumed past. */
    val canContinueTruncatedAnswer: Boolean = false,
    /** Synchronous one-tap latch while a truncated-answer continuation is in
     * flight; the composer draft and staged attachments stay untouched. */
    val isContinuingAnswer: Boolean = false,
    /** Device-local frequent & recent usable model IDs (⇄ ComposerModelUsage
     * .shortcuts): up to 2 models picked more than once, then recent picks. */
    val shortcutModelIds: List<String> = emptyList(),
    val continuationTitle: String?,
    val continuationDetail: String?,
    val hasEarlierMessages: Boolean,
    val loadingEarlierMessages: Boolean,
    /** ⇄ loadingEventRunIDs: per-run older-event pages in flight. */
    val loadingEventRunIds: Set<String>,
    val earlierMessageCursor: MessagePageCursorUi?,
    val importantFiles: List<ImportantFileUi>,
    val checklist: ChecklistUi?,
    val plan: PlanUi?,
    val goal: GoalUi?,
    /** Durable next-input mode raw (`agent|chat|plan|goal`); null = legacy
     * data with no remembered choice (historical Agent default). */
    val preferredExecutionModeRaw: String? = null,
    /** The exact `planID:revision` already presented and acknowledged. A
     * newer plan revision presents once; an explicit Plan selection at this
     * same revision survives refreshes and process reopen. */
    val lastPresentedPlanRevision: String? = null,
    val chatReasoning: ChatReasoningUi = ChatReasoningUi.FAST,
    val childRuns: List<ChildRunUi>,
    val decisions: List<ToolDecisionUi>,
    /** On-demand delegated-child transcripts, published per load request. */
    val childDetails: Map<String, ChildRunDetailUi> = emptyMap(),
    /** ⇄ liveStreamedText / liveReasoningText (host display buffers). */
    val liveAssistantText: String,
    val liveReasoningText: String,
    /** Honest availability of the shared-core network/bridge actions. */
    val networkActionsAvailable: Boolean,
    /** ⇄ usesLocalModel — always false on Android (cloud-only); kept as an
     * explicit projection so bindings cannot silently invent the flag. */
    val usesLocalModel: Boolean,
    /** ⇄ Voice availability for this host build (false until a real adapter
     * exists). Input gates the microphone control; output gates read-aloud. */
    val voiceAvailable: Boolean,
    /** ⇄ skill-capability availability surfaced in chat selectors
     * (enabled+configured+usable; admin pages are a later package). */
    val capabilityChips: List<CapabilityChipUi>,
    /** The proven durable task-policy CAS pair (`taskPolicy.<uuid>` /
     * `updatedAt`) read ONLY from an actual `conversation.get` taskPolicy
     * row or `run.snapshot` `policyRevision`. Null = no proven revision:
     * a policy update refuses instead of sending a fabricated version. */
    val taskPolicyRevision: Revision? = null,
    /** Native raw vocabulary of the persisted row (absent = unknown; NEVER
     * a guessed default — the display shows the raw machine value only in
     * diagnostics, an honest pending line otherwise). */
    val taskRecoveryPolicyRaw: String? = null,
    val taskNotificationPolicyRaw: String? = null,
    /** `conversation.get` availability vocabulary
     * ("projected"/"trimmed"/"absent"), verbatim from the reply. TRIMMING
     * is never conflated with ABSENCE: a trimmed page shows its counts as
     * honestly incomplete and offers the bounded detail read; an absent
     * page shows nothing. Null = a legacy reply without the members. */
    val planAvailabilityRaw: String? = null,
    val goalAvailabilityRaw: String? = null,
    /** Per-run post-run goal-REVIEW/continuation registry activity from the
     * authoritative `run.snapshot` (`none`/`active`/`stopping`). This is
     * the REAL activity readback: an inactive goal STATUS is not a stopped
     * proof, `alreadyRequested` is not a settled proof, and flipping to
     * `none` is the only settlement proof. Runs the native reply omits
     * simply have no entry (never assumed active or settled). */
    val goalReviewByRun: Map<String, String> = emptyMap(),
    /** C03 system-recognizer availability + microphone permission. */
    val voiceInputAvailable: Boolean = false,
    /** C03 system/cloud TTS availability for read-aloud. */
    val voiceOutputAvailable: Boolean = false,
    /** Original cause from this run's native snapshot or durable status event. */
    val continuationReasonRaw: String? = null,
    /**
     * True only while the SELECTED run is in `streamingModel` AND a real
     * reasoning signal (a delta or a snapshot carrying reasoning text) was
     * observed after the last non-reasoning boundary of that step. This is
     * the truthful "still updating" input — never inferred from run state
     * alone. A false value with [isRunning] means the run is working but no
     * reasoning bytes are currently arriving ("Thinking…").
     */
    val liveReasoningAdvancing: Boolean = false,
    /**
     * The expanded live reasoning is a PREFIX/PARTIAL record: the native
     * snapshot staged the full text behind a continuation handle and the App
     * has not read it to completion (or the read failed). The footer must not
     * claim a full record while this is true.
     */
    val liveReasoningPartial: Boolean = false,
    /**
     * Bumped only when a displayed live byte actually changed. The timeline
     * uses it (with the length) as its latest-follow tick so an identical
     * repeated snapshot never re-scrolls the reader.
     */
    val liveTextRevision: Long = 0L,
    /** THIS task's finite background jobs (newest first, bounded). */
    val backgroundJobs: List<BackgroundJobUi> = emptyList(),
    /** True only after a REAL host reply replaced the projection. */
    val backgroundJobsLoaded: Boolean = false,
    val backgroundJobsLoading: Boolean = false,
    /** Typed host failure code (never raw text); null = no failure. */
    val backgroundJobsErrorCode: String? = null,
    val backgroundJobsTruncated: Boolean = false,
    /** Typed per-job cancel failure code (cleared by the next refresh). */
    val backgroundJobsActionErrorCode: String? = null,
    /**
     * True when the selected parked run's required edges are all durably
     * terminal (the automatic continuation may have been fenced by storage
     * continuity or refused by admission). Only then may an explicit
     * Continue reopen the same run.
     */
    val selectedRunDependenciesSettled: Boolean = false,
)

/** ⇄ ImportantFileShortcut (host-projected working set; this module never
 * decodes tool payloads to compute it). */
data class ImportantFileUi(val path: String, val action: String)

/** Usable-capability chip projection (SKL-DISCOVER-USABLE vocabulary). */
data class CapabilityChipUi(
    val id: String,
    val label: String,
    /** ⇄ core.contracts Availability — unavailable/needs-config rows render
     * honestly disabled, never fake-enabled. */
    val availability: com.floe.android.contracts.Availability,
)

/* ------------------------------ draft restore ------------------------------- */

/**
 * Durable draft the host restores when a thread opens (⇄ ComposerDraftStore
 * entry load at init). [text] is sensitive user content: masked in toString.
 */
data class ComposerDraftSeedUi(
    val text: String,
    val attachments: List<StagedAttachmentUi>,
    val caretIndex: Int?,
    val selectionLength: Int?,
) {
    override fun toString(): String =
        "ComposerDraftSeedUi(chars=${text.length}, attachments=${attachments.size})"
}

/* ----------------------------- history projections -------------------------- */

/** One sidebar/Chat-list conversation (⇄ ConversationRecord subset). */
data class ConversationListItemUi(
    val id: String,
    val title: String,
    val updatedAtLabel: String,
    /** ⇄ ConversationActivityBadge projected state (live run, or durable latest
     * run state with terminal stopReason/goal overrides resolved by the host). */
    val projectedStateName: String?,
    val isArchived: Boolean,
    val archivedAtLabel: String?,
    /** ⇄ ConversationRecord.pinnedAt != nil (schema v50 row column). The host
     * delivers rows in the native pinned-first order; this flag is the durable
     * state, never an optimistic UI-only marker. */
    val isPinned: Boolean = false,
)

/** ⇄ ConversationTaskBulkService.runningCount(among:) input. */
enum class TaskBulkOperationUi(val swiftRaw: String) { ARCHIVE("archive"), RESTORE("restore"), DELETE("delete") }

/** ⇄ TaskBulkSkipReason. */
enum class BulkSkipReasonUi { ALREADY_GONE, ALREADY_IN_TARGET_STATE, NOT_MANAGED_HERE }

/** ⇄ TaskBulkItemOutcome. */
sealed interface BulkItemOutcomeUi {
    data object Archived : BulkItemOutcomeUi
    data object Restored : BulkItemOutcomeUi
    data object Deleted : BulkItemOutcomeUi
    data class Skipped(val reason: BulkSkipReasonUi) : BulkItemOutcomeUi
    data class Failed(val message: String) : BulkItemOutcomeUi
    /** Attempted but durable state unprovable — never success, never gone. */
    data class Unverified(val message: String) : BulkItemOutcomeUi
    data object NotAttempted : BulkItemOutcomeUi

    /** ⇄ isResolved: acted on, provably needs no action, or was never managed
     * here. `unverified` is NOT resolved: it may not even have been applied. */
    val isResolved: Boolean
        get() = this is Archived || this is Restored || this is Deleted || this is Skipped

    /** Display-ready issue line, null for clean resolutions. */
    val issueText: String?
        get() = when (this) {
            is Failed -> message
            is Unverified -> message
            else -> null
        }
}

data class BulkItemResultUi(
    val conversationId: String,
    val title: String,
    val outcome: BulkItemOutcomeUi,
)

/** ⇄ TaskBulkSummary: one batch receipt. Counts/selection rules mirror the
 * Swift pure logic exactly (Kotlin never executes it; the host publishes the
 * receipt after running the existing single-target commands). */
data class BulkReceiptUi(
    val operation: TaskBulkOperationUi,
    val results: List<BulkItemResultUi>,
    val wasCancelled: Boolean,
) {
    val isEmpty: Boolean get() = results.isEmpty()

    val archivedCount: Int get() = results.count { it.outcome is BulkItemOutcomeUi.Archived }
    val restoredCount: Int get() = results.count { it.outcome is BulkItemOutcomeUi.Restored }
    val deletedCount: Int get() = results.count { it.outcome is BulkItemOutcomeUi.Deleted }
    val skippedCount: Int get() = results.count { it.outcome is BulkItemOutcomeUi.Skipped }
    val failedCount: Int get() = results.count { it.outcome is BulkItemOutcomeUi.Failed }
    val notAttemptedCount: Int get() = results.count { it.outcome is BulkItemOutcomeUi.NotAttempted }
    val unverifiedCount: Int get() = results.count { it.outcome is BulkItemOutcomeUi.Unverified }

    /** Resolved identities leave the selection… */
    val removedIds: Set<String> get() = results.filter { it.outcome.isResolved }.map { it.conversationId }.toSet()

    /** …unresolved ones stay selected for a truthful retry. */
    val retainedIds: Set<String> get() = results.filter { !it.outcome.isResolved }.map { it.conversationId }.toSet()

    val unresolvedItems: List<BulkItemResultUi> get() = results.filter { it.outcome.issueText != null }
}

/** Host projection of in-flight batch progress. */
data class BulkProgressUi(val operation: TaskBulkOperationUi, val token: Long, val doneCount: Int, val totalCount: Int)

/**
 * Everything the Chat/history surface renders at one moment. Selection,
 * edit-mode, confirmation freeze, search query and receipts stay in
 * [ConversationHistoryHolder] (presentation RAM); durable rows arrive here.
 */
data class HistoryListUiState(
    val isLoading: Boolean,
    val items: List<ConversationListItemUi>,
    val archivedItems: List<ConversationListItemUi>,
    /** Host CJK-capable content search results (⇄ matchingConversationSnippets),
     * keyed by conversation id; [searchEpoch] echoes the request epoch so a
     * stale page for an earlier query cannot land on a newer one. */
    val contentSnippets: Map<String, String>,
    val searchEpoch: Long,
    val isSearching: Boolean,
    val needsProvider: Boolean,
    /** Conversation ids with live runs (delete/archive impact wording only). */
    val runningConversationIds: Set<String>,
    val bulkProgress: BulkProgressUi?,
    val networkActionsAvailable: Boolean,
)
