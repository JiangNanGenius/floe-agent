// SPDX-License-Identifier: MPL-2.0
package com.floe.android.core.devicelink

import java.math.BigDecimal
import java.util.Base64
import java.util.Locale
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.cancellation.CancellationException
import kotlin.math.roundToLong
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject

/**
 * Wire and projection bounds for live remote task control, mirroring Swift's
 * `DeviceRemoteControlLimits`. Every response stays below the 1 MiB QUIC
 * payload ceiling (`FloeDeviceLinkConnection.MAXIMUM_PAYLOAD_BYTES`).
 */
object DeviceRemoteControlLimits {
    const val PROTOCOL_VERSION = 1
    const val MAXIMUM_TASKS = 200
    const val MAXIMUM_TASK_PAGE_SIZE = 200
    const val MAXIMUM_TOTAL_TASKS = 10_000
    const val MAXIMUM_TITLE_BYTES = 1_024
    const val MAXIMUM_PREVIEW_BYTES = 2_048
    const val MAXIMUM_IDENTIFIER_BYTES = 256
    const val MAXIMUM_OUTPUT_BYTES = 256 * 1_024
    const val MAXIMUM_REASONING_BYTES = 64 * 1_024
    const val MAXIMUM_APPROVAL_TEXT_BYTES = 32 * 1_024
    const val MAXIMUM_TOOL_ARGUMENTS_BYTES = 128 * 1_024
    const val MAXIMUM_TOOL_ACTIVITIES = 50
    const val MAXIMUM_ACTIVITY_SUMMARY_BYTES = 2_048
    const val MAXIMUM_QUEUED_INPUTS = 20
    const val MAXIMUM_QUEUED_TEXT_BYTES = 8_192
    const val MAXIMUM_STEER_BYTES = 16_384
    const val MAXIMUM_QUESTION_TEXT_BYTES = 2_048
    const val MAXIMUM_FREE_TEXT_BYTES = 8_192
    const val MAXIMUM_RESPONSE_BYTES = 900 * 1_024
}

/** Peer support state resolved from the v1 `offers` reply without sending control operations. */
enum class DeviceRemoteControlSupport {
    /** Peer omitted `remoteControl`: older Floe build that must be updated. */
    REQUIRES_PEER_UPDATE,

    /** Peer supports remote control (`remoteControl: false`) but has not granted this device. */
    REQUIRES_HOST_AUTHORIZATION,

    /** Peer granted this paired device remote control (`remoteControl: true`). */
    ENABLED,
}

// MARK: - Approval scopes and tool projection

enum class DeviceRemoteFileGrantScope(val wire: String) {
    TASK("task"),
    WORKSPACE("workspace"),
}

enum class DeviceRemoteToolGrantScope(val wire: String) {
    TASK("task"),
    PROJECT("project"),
    SESSION("session"),
}

/** Tool execution scope, matching Swift's synthesized `DeviceRemoteToolScope` Codable. */
sealed class DeviceRemoteToolScope {
    data object Local : DeviceRemoteToolScope()
    data class Host(val hostID: UUID) : DeviceRemoteToolScope()
    data class HostPath(val hostID: UUID, val path: String) : DeviceRemoteToolScope()

    fun encode(): JSONObject = when (this) {
        Local -> JSONObject().put("local", JSONObject())
        is Host -> JSONObject().put("host", JSONObject().put("_0", hostID.toString().uppercase(Locale.US)))
        is HostPath -> JSONObject().put(
            "hostPath",
            JSONObject()
                .put("hostID", hostID.toString().uppercase(Locale.US))
                .put("path", path),
        )
    }

    companion object {
        fun decode(json: JSONObject): DeviceRemoteToolScope = try {
            when {
                json.has("local") && !json.isNull("local") -> {
                    json.getJSONObject("local")
                    Local
                }
                json.has("host") && !json.isNull("host") ->
                    Host(DeviceRemoteWire.requiredUUID(json.getJSONObject("host"), "_0"))
                json.has("hostPath") && !json.isNull("hostPath") -> {
                    val body = json.getJSONObject("hostPath")
                    HostPath(DeviceRemoteWire.requiredUUID(body, "hostID"), DeviceRemoteWire.requiredString(body, "path"))
                }
                else -> throw DeviceRemoteWire.invalid()
            }
        } catch (failure: DeviceHistorySyncException) {
            throw failure
        } catch (failure: Exception) {
            throw DeviceRemoteWire.invalid()
        }
    }
}

/** A pending tool approval projected from the Mac host. */
data class DeviceRemoteApproval(
    val conversationID: UUID,
    val runID: UUID,
    val workspaceID: UUID,
    val workspaceName: String? = null,
    val callID: String,
    val toolName: String,
    val argumentsJSON: ByteArray? = null,
    val scope: DeviceRemoteToolScope = DeviceRemoteToolScope.Local,
    val reason: String = "",
    val actionTitle: String? = null,
    val path: String? = null,
    val text: String? = null,
    val previousText: String? = null,
    val riskLabels: List<String> = emptyList(),
    val changesState: Boolean = true,
    val canAllow: Boolean = true,
    val rememberFileScopes: List<DeviceRemoteFileGrantScope> = emptyList(),
    val rememberToolScopes: List<DeviceRemoteToolGrantScope> = emptyList(),
    /** Unix epoch milliseconds, converted from Swift's reference-date wire value. */
    val requestedAtMillis: Long = 0L,
    /** Local evidence only. Never trust a peer to set or clear it. */
    val previewTruncated: Boolean = false,
) {
    val id: String get() = "${runID.toString().uppercase(Locale.US)}:$callID"

    fun validated(): DeviceRemoteApproval {
        DeviceRemoteWire.validateIdentifier(callID)
        DeviceRemoteWire.validateIdentifier(toolName)
        if (argumentsJSON != null && argumentsJSON.size > DeviceRemoteControlLimits.MAXIMUM_TOOL_ARGUMENTS_BYTES) {
            throw DeviceHistorySyncException(DeviceHistorySyncError.TOO_LARGE)
        }
        if (!canAllow && (rememberFileScopes.isNotEmpty() || rememberToolScopes.isNotEmpty())) {
            throw DeviceRemoteWire.invalid()
        }
        if (rememberFileScopes.distinct().size != rememberFileScopes.size ||
            rememberToolScopes.distinct().size != rememberToolScopes.size ||
            riskLabels.distinct().size != riskLabels.size
        ) {
            throw DeviceRemoteWire.invalid()
        }
        val shownPath = path?.let { DeviceRemoteWire.clamp(it, DeviceRemoteControlLimits.MAXIMUM_TITLE_BYTES) }
        val original = previousText?.let { DeviceRemoteWire.clamp(it, DeviceRemoteControlLimits.MAXIMUM_APPROVAL_TEXT_BYTES) }
        val proposed = text?.let { DeviceRemoteWire.clamp(it, DeviceRemoteControlLimits.MAXIMUM_APPROVAL_TEXT_BYTES) }
        // A second bounded() pass sees only prefixes. Never re-enable a clipped card.
        val clipped = previewTruncated || shownPath?.truncated == true ||
            original?.truncated == true || proposed?.truncated == true
        return copy(
            workspaceName = workspaceName?.let { DeviceRemoteWire.clamp(it, DeviceRemoteControlLimits.MAXIMUM_TITLE_BYTES).text },
            reason = DeviceRemoteWire.clamp(reason, DeviceRemoteControlLimits.MAXIMUM_PREVIEW_BYTES).text,
            actionTitle = actionTitle?.let { DeviceRemoteWire.clamp(it, DeviceRemoteControlLimits.MAXIMUM_PREVIEW_BYTES).text },
            path = shownPath?.text,
            text = proposed?.text,
            previousText = original?.text,
            previewTruncated = clipped,
            canAllow = canAllow && !clipped,
            rememberFileScopes = if (clipped) emptyList() else rememberFileScopes,
            rememberToolScopes = if (clipped) emptyList() else rememberToolScopes,
            riskLabels = riskLabels.take(16).map { DeviceRemoteWire.clamp(it, 128).text },
        )
    }

    fun encode(): JSONObject = JSONObject()
        .put("conversationID", conversationID.toString().uppercase(Locale.US))
        .put("runID", runID.toString().uppercase(Locale.US))
        .put("workspaceID", workspaceID.toString().uppercase(Locale.US))
        .putOptional("workspaceName", workspaceName)
        .put("callID", callID)
        .put("toolName", toolName)
        .putOptional("argumentsJSON", argumentsJSON?.let { Base64.getEncoder().encodeToString(it) })
        .put("scope", scope.encode())
        .put("reason", reason)
        .putOptional("actionTitle", actionTitle)
        .putOptional("path", path)
        .putOptional("text", text)
        .putOptional("previousText", previousText)
        .put("riskLabels", JSONArray(riskLabels))
        .put("changesState", changesState)
        .put("canAllow", canAllow)
        .put("rememberFileScopes", JSONArray(rememberFileScopes.map { it.wire }))
        .put("rememberToolScopes", JSONArray(rememberToolScopes.map { it.wire }))
        .put("requestedAt", DeviceRemoteWire.epochMillisToSwiftDate(requestedAtMillis))

    companion object {
        fun decode(json: JSONObject): DeviceRemoteApproval = DeviceRemoteApproval(
            conversationID = DeviceRemoteWire.requiredUUID(json, "conversationID"),
            runID = DeviceRemoteWire.requiredUUID(json, "runID"),
            workspaceID = DeviceRemoteWire.requiredUUID(json, "workspaceID"),
            workspaceName = DeviceRemoteWire.optionalString(json, "workspaceName"),
            callID = DeviceRemoteWire.requiredString(json, "callID"),
            toolName = DeviceRemoteWire.requiredString(json, "toolName"),
            argumentsJSON = DeviceRemoteWire.optionalBase64(json, "argumentsJSON"),
            scope = DeviceRemoteToolScope.decode(DeviceRemoteWire.requiredObject(json, "scope")),
            reason = DeviceRemoteWire.requiredString(json, "reason"),
            actionTitle = DeviceRemoteWire.optionalString(json, "actionTitle"),
            path = DeviceRemoteWire.optionalString(json, "path"),
            text = DeviceRemoteWire.optionalString(json, "text"),
            previousText = DeviceRemoteWire.optionalString(json, "previousText"),
            riskLabels = DeviceRemoteWire.requiredStringList(json, "riskLabels"),
            changesState = DeviceRemoteWire.requiredBoolean(json, "changesState"),
            canAllow = DeviceRemoteWire.requiredBoolean(json, "canAllow"),
            rememberFileScopes = DeviceRemoteWire.requiredEnumList(json, "rememberFileScopes", DeviceRemoteFileGrantScope.entries) { it.wire },
            rememberToolScopes = DeviceRemoteWire.requiredEnumList(json, "rememberToolScopes", DeviceRemoteToolGrantScope.entries) { it.wire },
            requestedAtMillis = DeviceRemoteWire.requiredDateMillis(json, "requestedAt"),
        )
    }
}

data class DeviceRemoteApprovalDecision(
    val allow: Boolean,
    val rememberFileScope: DeviceRemoteFileGrantScope? = null,
    val rememberToolScope: DeviceRemoteToolGrantScope? = null,
) {
    val normalized: DeviceRemoteApprovalDecision
        get() = if (allow) this else copy(rememberFileScope = null, rememberToolScope = null)

    fun validated(approval: DeviceRemoteApproval): DeviceRemoteApprovalDecision {
        val decision = normalized
        if (decision.allow && !approval.validated().canAllow) throw DeviceRemoteWire.invalid()
        if (decision.rememberFileScope != null && decision.rememberFileScope !in approval.rememberFileScopes) {
            throw DeviceRemoteWire.invalid()
        }
        if (decision.rememberToolScope != null && decision.rememberToolScope !in approval.rememberToolScopes) {
            throw DeviceRemoteWire.invalid()
        }
        return decision
    }

    fun encode(): JSONObject = JSONObject()
        .put("allow", allow)
        .putOptional("rememberFileScope", rememberFileScope?.wire)
        .putOptional("rememberToolScope", rememberToolScope?.wire)

    companion object {
        val DENY = DeviceRemoteApprovalDecision(allow = false)

        fun allow(
            rememberFile: DeviceRemoteFileGrantScope? = null,
            rememberTool: DeviceRemoteToolGrantScope? = null,
        ): DeviceRemoteApprovalDecision = DeviceRemoteApprovalDecision(true, rememberFile, rememberTool)

        fun decode(json: JSONObject): DeviceRemoteApprovalDecision = DeviceRemoteApprovalDecision(
            allow = DeviceRemoteWire.requiredBoolean(json, "allow"),
            rememberFileScope = DeviceRemoteWire.optionalEnum(json, "rememberFileScope", DeviceRemoteFileGrantScope.entries) { it.wire },
            rememberToolScope = DeviceRemoteWire.optionalEnum(json, "rememberToolScope", DeviceRemoteToolGrantScope.entries) { it.wire },
        )
    }
}

enum class DeviceRemoteApprovalResolution(val wire: String) {
    ACCEPTED("accepted"),
    NOT_PENDING("notPending"),
    REJECTED("rejected"),
}

data class DeviceRemoteApprovalReceipt(
    val operationID: UUID,
    val resolution: DeviceRemoteApprovalResolution,
) {
    val accepted: Boolean get() = resolution == DeviceRemoteApprovalResolution.ACCEPTED

    fun encode(): JSONObject = JSONObject()
        .put("operationID", operationID.toString().uppercase(Locale.US))
        .put("resolution", resolution.wire)

    companion object {
        fun decode(json: JSONObject): DeviceRemoteApprovalReceipt = DeviceRemoteApprovalReceipt(
            operationID = DeviceRemoteWire.requiredUUID(json, "operationID"),
            resolution = DeviceRemoteWire.requiredEnum(json, "resolution", DeviceRemoteApprovalResolution.entries) { it.wire },
        )
    }
}

// MARK: - Question projection

enum class DeviceRemoteQuestionSensitivity(val wire: String) {
    ORDINARY("ordinary"),
    CREDENTIAL("credential"),
}

enum class DeviceRemoteQuestionSelectionMode(val wire: String) {
    SINGLE("single"),
    MULTIPLE("multiple"),
}

enum class DeviceRemoteQuestionWaitPolicy(val wire: String) {
    REQUIRED("required"),
    OPTIONAL_CONTINUE("optionalContinue"),
    OPTIONAL_DEADLINE("optionalDeadline"),
}

enum class DeviceRemoteQuestionStatus(val wire: String) {
    PENDING("pending"),
    ANSWERED("answered"),
    EXPIRED("expired"),
    CANCELLED("cancelled"),
}

enum class DeviceRemoteQuestionRequestState(val wire: String) {
    AWAITING_ANSWER("awaitingAnswer"),
    AWAITING_OPTIONAL("awaitingOptional"),
    SETTLED("settled"),
    CANCELLED("cancelled"),
}

data class DeviceRemoteQuestionOption(
    val id: String,
    val label: String,
    val detail: String? = null,
) {
    fun encode(): JSONObject = JSONObject()
        .put("id", id)
        .put("label", label)
        .putOptional("detail", detail)

    companion object {
        fun decode(json: JSONObject): DeviceRemoteQuestionOption = DeviceRemoteQuestionOption(
            id = DeviceRemoteWire.requiredString(json, "id"),
            label = DeviceRemoteWire.requiredString(json, "label"),
            detail = DeviceRemoteWire.optionalString(json, "detail"),
        )
    }
}

data class DeviceRemoteQuestionItem(
    val questionID: String,
    val text: String,
    val answerSensitivity: DeviceRemoteQuestionSensitivity = DeviceRemoteQuestionSensitivity.ORDINARY,
    val options: List<DeviceRemoteQuestionOption> = emptyList(),
    val selectionMode: DeviceRemoteQuestionSelectionMode = DeviceRemoteQuestionSelectionMode.SINGLE,
    val allowsFreeText: Boolean = false,
    val waitPolicy: DeviceRemoteQuestionWaitPolicy = DeviceRemoteQuestionWaitPolicy.REQUIRED,
    val status: DeviceRemoteQuestionStatus = DeviceRemoteQuestionStatus.PENDING,
    val revision: Int = 1,
    val deadlineAtMillis: Long? = null,
) {
    val id: String get() = questionID
    val isTextOnly: Boolean get() = options.isEmpty()
    val isPending: Boolean get() = status == DeviceRemoteQuestionStatus.PENDING

    /** Same answer rules as Swift's `DeviceRemoteQuestionItem.validated(_:partial:)`. */
    fun validated(answer: DeviceRemoteQuestionAnswer, partial: Boolean = false): DeviceRemoteQuestionAnswer {
        val text = answer.freeText?.trim { it.isWhitespace() }?.takeIf { it.isNotEmpty() }
        val custom = answer.customText?.trim { it.isWhitespace() }?.takeIf { it.isNotEmpty() }
        for (value in listOfNotNull(text, custom)) {
            if (value.encodeToByteArray().size > DeviceRemoteControlLimits.MAXIMUM_FREE_TEXT_BYTES) {
                throw DeviceHistorySyncException(DeviceHistorySyncError.TOO_LARGE)
            }
        }
        if (answer.selectedOptionIDs.distinct().size != answer.selectedOptionIDs.size) {
            throw DeviceRemoteWire.invalid()
        }
        val known = options.mapTo(HashSet()) { it.id }
        if (!answer.selectedOptionIDs.all { it in known }) throw DeviceRemoteWire.invalid()
        if (isTextOnly) {
            if (answer.selectedOptionIDs.isNotEmpty() || custom != null) throw DeviceRemoteWire.invalid()
            if (!partial && text == null) throw DeviceRemoteWire.invalid()
        } else {
            if (custom != null && answer.selectedOptionIDs.isNotEmpty() &&
                selectionMode == DeviceRemoteQuestionSelectionMode.SINGLE
            ) {
                throw DeviceRemoteWire.invalid()
            }
            if (!partial) {
                when (selectionMode) {
                    DeviceRemoteQuestionSelectionMode.SINGLE ->
                        if (answer.selectedOptionIDs.size != 1 && custom == null) throw DeviceRemoteWire.invalid()
                    DeviceRemoteQuestionSelectionMode.MULTIPLE ->
                        if (answer.selectedOptionIDs.isEmpty() && custom == null) throw DeviceRemoteWire.invalid()
                }
            } else if (selectionMode == DeviceRemoteQuestionSelectionMode.SINGLE && answer.selectedOptionIDs.size > 1) {
                throw DeviceRemoteWire.invalid()
            }
            if (text != null && !allowsFreeText) throw DeviceRemoteWire.invalid()
        }
        return DeviceRemoteQuestionAnswer(
            selectedOptionIDs = answer.selectedOptionIDs,
            freeText = text,
            customText = custom ?: (if (partial && answer.customText != null) "" else null),
        )
    }

    fun encode(): JSONObject = JSONObject()
        .put("questionID", questionID)
        .put("text", text)
        .put("answerSensitivity", answerSensitivity.wire)
        .put("options", JSONArray(options.map { it.encode() }))
        .put("selectionMode", selectionMode.wire)
        .put("allowsFreeText", allowsFreeText)
        .put("waitPolicy", waitPolicy.wire)
        .put("status", status.wire)
        .put("revision", revision)
        .putOptional("deadlineAt", deadlineAtMillis?.let(DeviceRemoteWire::epochMillisToSwiftDate))

    companion object {
        fun decode(json: JSONObject): DeviceRemoteQuestionItem = DeviceRemoteQuestionItem(
            questionID = DeviceRemoteWire.requiredString(json, "questionID"),
            text = DeviceRemoteWire.requiredString(json, "text"),
            answerSensitivity = DeviceRemoteWire.requiredEnum(json, "answerSensitivity", DeviceRemoteQuestionSensitivity.entries) { it.wire },
            options = if (json.isNull("options")) emptyList() else {
                val array = DeviceRemoteWire.requiredArray(json, "options")
                List(array.length()) { index -> DeviceRemoteQuestionOption.decode(DeviceRemoteWire.objectAt(array, index)) }
            },
            selectionMode = DeviceRemoteWire.requiredEnum(json, "selectionMode", DeviceRemoteQuestionSelectionMode.entries) { it.wire },
            allowsFreeText = DeviceRemoteWire.requiredBoolean(json, "allowsFreeText"),
            waitPolicy = DeviceRemoteWire.requiredEnum(json, "waitPolicy", DeviceRemoteQuestionWaitPolicy.entries) { it.wire },
            status = DeviceRemoteWire.requiredEnum(json, "status", DeviceRemoteQuestionStatus.entries) { it.wire },
            revision = DeviceRemoteWire.requiredInt(json, "revision"),
            deadlineAtMillis = DeviceRemoteWire.optionalDateMillis(json, "deadlineAt"),
        )
    }
}

data class DeviceRemoteQuestionAnswerTarget(
    val requestID: String,
    val questionID: String,
    val conversationID: UUID,
    val runID: UUID,
    val expectedRevision: Int,
) {
    fun encode(): JSONObject = JSONObject()
        .put("requestID", requestID)
        .put("questionID", questionID)
        .put("conversationID", conversationID.toString().uppercase(Locale.US))
        .put("runID", runID.toString().uppercase(Locale.US))
        .put("expectedRevision", expectedRevision)

    companion object {
        fun decode(json: JSONObject): DeviceRemoteQuestionAnswerTarget = DeviceRemoteQuestionAnswerTarget(
            requestID = DeviceRemoteWire.requiredString(json, "requestID"),
            questionID = DeviceRemoteWire.requiredString(json, "questionID"),
            conversationID = DeviceRemoteWire.requiredUUID(json, "conversationID"),
            runID = DeviceRemoteWire.requiredUUID(json, "runID"),
            expectedRevision = DeviceRemoteWire.requiredInt(json, "expectedRevision"),
        )
    }
}

data class DeviceRemoteQuestionAnswer(
    val selectedOptionIDs: List<String> = emptyList(),
    val freeText: String? = null,
    val customText: String? = null,
) {
    fun encode(): JSONObject = JSONObject()
        .put("selectedOptionIDs", JSONArray(selectedOptionIDs))
        .putOptional("freeText", freeText)
        .putOptional("customText", customText)

    companion object {
        fun decode(json: JSONObject): DeviceRemoteQuestionAnswer = DeviceRemoteQuestionAnswer(
            selectedOptionIDs = if (json.isNull("selectedOptionIDs")) emptyList()
                else DeviceRemoteWire.requiredStringList(json, "selectedOptionIDs"),
            freeText = DeviceRemoteWire.optionalString(json, "freeText"),
            customText = DeviceRemoteWire.optionalString(json, "customText"),
        )
    }
}

data class DeviceRemoteQuestion(
    val requestID: String,
    val conversationID: UUID,
    val runID: UUID,
    val toolCallID: String,
    val waitPolicy: DeviceRemoteQuestionWaitPolicy = DeviceRemoteQuestionWaitPolicy.REQUIRED,
    val state: DeviceRemoteQuestionRequestState = DeviceRemoteQuestionRequestState.AWAITING_ANSWER,
    val questions: List<DeviceRemoteQuestionItem>,
    val createdAtMillis: Long,
    val updatedAtMillis: Long,
) {
    val currentQuestion: DeviceRemoteQuestionItem? get() = questions.firstOrNull { it.isPending }
    val isCredentialQuestion: Boolean
        get() = currentQuestion?.answerSensitivity == DeviceRemoteQuestionSensitivity.CREDENTIAL
    val cardIdentity: String
        get() = requestID + ":" + (currentQuestion?.let { "${it.questionID}.${it.revision}" } ?: "settled")

    fun target(question: DeviceRemoteQuestionItem): DeviceRemoteQuestionAnswerTarget =
        DeviceRemoteQuestionAnswerTarget(requestID, question.questionID, conversationID, runID, question.revision)

    fun encode(): JSONObject = JSONObject()
        .put("requestID", requestID)
        .put("conversationID", conversationID.toString().uppercase(Locale.US))
        .put("runID", runID.toString().uppercase(Locale.US))
        .put("toolCallID", toolCallID)
        .put("waitPolicy", waitPolicy.wire)
        .put("state", state.wire)
        .put("questions", JSONArray(questions.map { it.encode() }))
        .put("createdAt", DeviceRemoteWire.epochMillisToSwiftDate(createdAtMillis))
        .put("updatedAt", DeviceRemoteWire.epochMillisToSwiftDate(updatedAtMillis))

    companion object {
        fun decode(json: JSONObject): DeviceRemoteQuestion {
            val array = DeviceRemoteWire.requiredArray(json, "questions")
            return DeviceRemoteQuestion(
                requestID = DeviceRemoteWire.requiredString(json, "requestID"),
                conversationID = DeviceRemoteWire.requiredUUID(json, "conversationID"),
                runID = DeviceRemoteWire.requiredUUID(json, "runID"),
                toolCallID = DeviceRemoteWire.requiredString(json, "toolCallID"),
                waitPolicy = DeviceRemoteWire.requiredEnum(json, "waitPolicy", DeviceRemoteQuestionWaitPolicy.entries) { it.wire },
                state = DeviceRemoteWire.requiredEnum(json, "state", DeviceRemoteQuestionRequestState.entries) { it.wire },
                questions = List(array.length()) { index -> DeviceRemoteQuestionItem.decode(DeviceRemoteWire.objectAt(array, index)) },
                createdAtMillis = DeviceRemoteWire.requiredDateMillis(json, "createdAt"),
                updatedAtMillis = DeviceRemoteWire.requiredDateMillis(json, "updatedAt"),
            )
        }
    }
}

data class DeviceRemoteQuestionReceipt(
    val operationID: UUID,
    val accepted: Boolean,
    val alreadySettled: Boolean = false,
) {
    fun encode(): JSONObject = JSONObject()
        .put("operationID", operationID.toString().uppercase(Locale.US))
        .put("accepted", accepted)
        .put("alreadySettled", alreadySettled)

    companion object {
        fun decode(json: JSONObject): DeviceRemoteQuestionReceipt = DeviceRemoteQuestionReceipt(
            operationID = DeviceRemoteWire.requiredUUID(json, "operationID"),
            accepted = DeviceRemoteWire.requiredBoolean(json, "accepted"),
            alreadySettled = DeviceRemoteWire.requiredBoolean(json, "alreadySettled"),
        )
    }
}

// MARK: - Task and run snapshots

enum class DeviceRemoteRunPhase(val wire: String) {
    LAUNCHED("launched"),
    RUNNING("running"),
    CANCELLING("cancelling"),
    ENDED("ended"),
    START_FAILED("startFailed"),
    TORN_DOWN("tornDown"),
    ;

    val isActive: Boolean
        get() = this == LAUNCHED || this == RUNNING || this == CANCELLING
}

enum class DeviceRemoteTerminalOutcome(val wire: String) {
    COMPLETED("completed"),
    FAILED("failed"),
    INTERRUPTED("interrupted"),
    CANCELLED("cancelled"),
    BLOCKED("blocked"),
    PAUSED("paused"),
    ABORTED_BEFORE_DISPATCH("abortedBeforeDispatch"),
    UNKNOWN("unknown"),
}

data class DeviceRemoteToolActivity(
    val id: String,
    val toolName: String,
    val state: String,
    val summary: String? = null,
    val outputPath: String? = null,
) {
    fun encode(): JSONObject = JSONObject()
        .put("id", id)
        .put("toolName", toolName)
        .put("state", state)
        .putOptional("summary", summary)
        .putOptional("outputPath", outputPath)

    companion object {
        fun decode(json: JSONObject): DeviceRemoteToolActivity = DeviceRemoteToolActivity(
            id = DeviceRemoteWire.requiredString(json, "id"),
            toolName = DeviceRemoteWire.requiredString(json, "toolName"),
            state = DeviceRemoteWire.requiredString(json, "state"),
            summary = DeviceRemoteWire.optionalString(json, "summary"),
            outputPath = DeviceRemoteWire.optionalString(json, "outputPath"),
        )
    }
}

data class DeviceRemoteQueuedInput(
    val id: UUID,
    val text: String,
    val isGuidance: Boolean = false,
) {
    fun encode(): JSONObject = JSONObject()
        .put("id", id.toString().uppercase(Locale.US))
        .put("text", text)
        .put("isGuidance", isGuidance)

    companion object {
        fun decode(json: JSONObject): DeviceRemoteQueuedInput = DeviceRemoteQueuedInput(
            id = DeviceRemoteWire.requiredUUID(json, "id"),
            text = DeviceRemoteWire.requiredString(json, "text"),
            isGuidance = DeviceRemoteWire.requiredBoolean(json, "isGuidance"),
        )
    }
}

data class DeviceRemoteRunSnapshot(
    val runID: UUID,
    val startedAtMillis: Long,
    val phase: DeviceRemoteRunPhase = DeviceRemoteRunPhase.RUNNING,
    val prompt: String? = null,
    val answerText: String = "",
    val reasoningText: String = "",
    val answerTruncated: Boolean = false,
    val reasoningTruncated: Boolean = false,
    val awaitingModel: Boolean = false,
    val reconnectAttempt: Int? = null,
    val stopping: Boolean = false,
    val toolActivities: List<DeviceRemoteToolActivity> = emptyList(),
    val queuedInputs: List<DeviceRemoteQueuedInput> = emptyList(),
) {
    val isActive: Boolean get() = phase.isActive

    fun encode(): JSONObject = JSONObject()
        .put("runID", runID.toString().uppercase(Locale.US))
        .put("startedAt", DeviceRemoteWire.epochMillisToSwiftDate(startedAtMillis))
        .put("phase", phase.wire)
        .putOptional("prompt", prompt)
        .put("answerText", answerText)
        .put("reasoningText", reasoningText)
        .put("answerTruncated", answerTruncated)
        .put("reasoningTruncated", reasoningTruncated)
        .put("awaitingModel", awaitingModel)
        .putOptional("reconnectAttempt", reconnectAttempt)
        .put("stopping", stopping)
        .put("toolActivities", JSONArray(toolActivities.map { it.encode() }))
        .put("queuedInputs", JSONArray(queuedInputs.map { it.encode() }))

    companion object {
        fun decode(json: JSONObject): DeviceRemoteRunSnapshot {
            val activities = DeviceRemoteWire.requiredArray(json, "toolActivities")
            val queued = DeviceRemoteWire.requiredArray(json, "queuedInputs")
            return DeviceRemoteRunSnapshot(
                runID = DeviceRemoteWire.requiredUUID(json, "runID"),
                startedAtMillis = DeviceRemoteWire.requiredDateMillis(json, "startedAt"),
                phase = DeviceRemoteWire.requiredEnum(json, "phase", DeviceRemoteRunPhase.entries) { it.wire },
                prompt = DeviceRemoteWire.optionalString(json, "prompt"),
                answerText = DeviceRemoteWire.requiredString(json, "answerText"),
                reasoningText = DeviceRemoteWire.requiredString(json, "reasoningText"),
                answerTruncated = DeviceRemoteWire.requiredBoolean(json, "answerTruncated"),
                reasoningTruncated = DeviceRemoteWire.requiredBoolean(json, "reasoningTruncated"),
                awaitingModel = DeviceRemoteWire.requiredBoolean(json, "awaitingModel"),
                reconnectAttempt = DeviceRemoteWire.optionalInt(json, "reconnectAttempt"),
                stopping = DeviceRemoteWire.requiredBoolean(json, "stopping"),
                toolActivities = List(activities.length()) { DeviceRemoteToolActivity.decode(DeviceRemoteWire.objectAt(activities, it)) },
                queuedInputs = List(queued.length()) { DeviceRemoteQueuedInput.decode(DeviceRemoteWire.objectAt(queued, it)) },
            )
        }
    }
}

data class DeviceRemoteTerminalReceipt(
    val runID: UUID,
    val conversationID: UUID,
    val outcome: DeviceRemoteTerminalOutcome,
    val confirmed: Boolean,
    val finishedAtMillis: Long? = null,
    val unconfirmedReason: String? = null,
) {
    fun encode(): JSONObject = JSONObject()
        .put("runID", runID.toString().uppercase(Locale.US))
        .put("conversationID", conversationID.toString().uppercase(Locale.US))
        .put("outcome", outcome.wire)
        .put("confirmed", confirmed)
        .putOptional("finishedAt", finishedAtMillis?.let(DeviceRemoteWire::epochMillisToSwiftDate))
        .putOptional("unconfirmedReason", unconfirmedReason)

    companion object {
        fun decode(json: JSONObject): DeviceRemoteTerminalReceipt = DeviceRemoteTerminalReceipt(
            runID = DeviceRemoteWire.requiredUUID(json, "runID"),
            conversationID = DeviceRemoteWire.requiredUUID(json, "conversationID"),
            outcome = DeviceRemoteWire.requiredEnum(json, "outcome", DeviceRemoteTerminalOutcome.entries) { it.wire },
            confirmed = DeviceRemoteWire.requiredBoolean(json, "confirmed"),
            finishedAtMillis = DeviceRemoteWire.optionalDateMillis(json, "finishedAt"),
            unconfirmedReason = DeviceRemoteWire.optionalString(json, "unconfirmedReason"),
        )
    }
}

data class DeviceRemoteTaskSummary(
    val conversationID: UUID,
    val title: String,
    val isRunning: Boolean = false,
    val runID: UUID? = null,
    val phase: DeviceRemoteRunPhase? = null,
    val stopping: Boolean = false,
    val hasPendingApproval: Boolean = false,
    val hasPendingQuestion: Boolean = false,
    val updatedAtMillis: Long? = null,
    val preview: String? = null,
) {
    val id: UUID get() = conversationID

    fun encode(): JSONObject = JSONObject()
        .put("conversationID", conversationID.toString().uppercase(Locale.US))
        .put("title", title)
        .put("isRunning", isRunning)
        .putOptional("runID", runID?.toString()?.uppercase(Locale.US))
        .putOptional("phase", phase?.wire)
        .put("stopping", stopping)
        .put("hasPendingApproval", hasPendingApproval)
        .put("hasPendingQuestion", hasPendingQuestion)
        .putOptional("updatedAt", updatedAtMillis?.let(DeviceRemoteWire::epochMillisToSwiftDate))
        .putOptional("preview", preview)

    companion object {
        fun decode(json: JSONObject): DeviceRemoteTaskSummary = DeviceRemoteTaskSummary(
            conversationID = DeviceRemoteWire.requiredUUID(json, "conversationID"),
            title = DeviceRemoteWire.requiredString(json, "title"),
            isRunning = DeviceRemoteWire.requiredBoolean(json, "isRunning"),
            runID = DeviceRemoteWire.optionalUUID(json, "runID"),
            phase = DeviceRemoteWire.optionalEnum(json, "phase", DeviceRemoteRunPhase.entries) { it.wire },
            stopping = DeviceRemoteWire.requiredBoolean(json, "stopping"),
            hasPendingApproval = DeviceRemoteWire.requiredBoolean(json, "hasPendingApproval"),
            hasPendingQuestion = DeviceRemoteWire.requiredBoolean(json, "hasPendingQuestion"),
            updatedAtMillis = DeviceRemoteWire.optionalDateMillis(json, "updatedAt"),
            preview = DeviceRemoteWire.optionalString(json, "preview"),
        )
    }
}

/** One page of ordinary tasks from the controlled Mac. */
data class DeviceRemoteTaskPage(
    val offset: Int,
    val totalCount: Int,
    val hasMore: Boolean,
    val tasks: List<DeviceRemoteTaskSummary>,
) {
    fun encode(): JSONObject = JSONObject()
        .put("offset", offset)
        .put("totalCount", totalCount)
        .put("hasMore", hasMore)
        .put("tasks", JSONArray(tasks.map { it.encode() }))

    companion object {
        fun decode(json: JSONObject): DeviceRemoteTaskPage {
            val array = DeviceRemoteWire.requiredArray(json, "tasks")
            return DeviceRemoteTaskPage(
                offset = DeviceRemoteWire.requiredInt(json, "offset"),
                totalCount = DeviceRemoteWire.requiredInt(json, "totalCount"),
                hasMore = DeviceRemoteWire.requiredBoolean(json, "hasMore"),
                tasks = List(array.length()) { DeviceRemoteTaskSummary.decode(DeviceRemoteWire.objectAt(array, it)) },
            )
        }
    }
}

data class DeviceRemoteTaskDetail(
    val conversationID: UUID,
    val title: String,
    val version: Long = 0L,
    val fetchedAtMillis: Long = 0L,
    val run: DeviceRemoteRunSnapshot? = null,
    val pendingApproval: DeviceRemoteApproval? = null,
    val pendingQuestion: DeviceRemoteQuestion? = null,
    val lastTerminal: DeviceRemoteTerminalReceipt? = null,
) {
    val isRunning: Boolean get() = run?.isActive == true

    /** A confirmed terminal receipt only when [runID] is no longer active and the host proved durability. */
    fun confirmedTerminal(runID: UUID): DeviceRemoteTerminalReceipt? {
        if (run?.runID == runID && run.isActive) return null
        val terminal = lastTerminal ?: return null
        return terminal.takeIf { it.runID == runID && it.confirmed }
    }

    /** Clamps host-supplied text to wire budgets without dropping the snapshot. */
    fun bounded(): DeviceRemoteTaskDetail {
        if (title.encodeToByteArray().size > DeviceRemoteControlLimits.MAXIMUM_TITLE_BYTES * 4) {
            throw DeviceRemoteWire.invalid()
        }
        var copy = copy(title = DeviceRemoteWire.clamp(title, DeviceRemoteControlLimits.MAXIMUM_TITLE_BYTES).text)
        pendingApproval?.let { approval ->
            val valid = approval.validated()
            if (valid.conversationID != conversationID || (run != null && valid.runID != run.runID)) {
                throw DeviceRemoteWire.invalid()
            }
            copy = copy.copy(pendingApproval = valid)
        }
        pendingQuestion?.let { question ->
            DeviceRemoteWire.validateIdentifier(question.requestID)
            DeviceRemoteWire.validateIdentifier(question.toolCallID)
            if (question.conversationID != conversationID ||
                question.questions.size !in 1..3 ||
                question.questions.map { it.questionID }.distinct().size != question.questions.size
            ) {
                throw DeviceRemoteWire.invalid()
            }
            copy = copy.copy(
                pendingQuestion = question.copy(
                    questions = question.questions.map { item ->
                        item.copy(
                            text = DeviceRemoteWire.clamp(item.text, DeviceRemoteControlLimits.MAXIMUM_QUESTION_TEXT_BYTES).text,
                            options = item.options.take(8).map { option ->
                                option.copy(
                                    label = DeviceRemoteWire.clamp(option.label, 800).text,
                                    detail = option.detail?.let { DeviceRemoteWire.clamp(it, 1_600).text },
                                )
                            },
                        )
                    },
                ),
            )
        }
        run?.let { snapshot ->
            val answer = DeviceRemoteWire.clamp(snapshot.answerText, DeviceRemoteControlLimits.MAXIMUM_OUTPUT_BYTES)
            val reasoning = DeviceRemoteWire.clamp(snapshot.reasoningText, DeviceRemoteControlLimits.MAXIMUM_REASONING_BYTES)
            copy = copy.copy(
                run = snapshot.copy(
                    prompt = snapshot.prompt?.let { DeviceRemoteWire.clamp(it, DeviceRemoteControlLimits.MAXIMUM_PREVIEW_BYTES).text },
                    answerText = answer.text,
                    reasoningText = reasoning.text,
                    answerTruncated = snapshot.answerTruncated || answer.truncated,
                    reasoningTruncated = snapshot.reasoningTruncated || reasoning.truncated,
                    toolActivities = snapshot.toolActivities.takeLast(DeviceRemoteControlLimits.MAXIMUM_TOOL_ACTIVITIES).map { activity ->
                        activity.copy(
                            id = DeviceRemoteWire.clamp(activity.id, DeviceRemoteControlLimits.MAXIMUM_IDENTIFIER_BYTES).text,
                            toolName = DeviceRemoteWire.clamp(activity.toolName, DeviceRemoteControlLimits.MAXIMUM_IDENTIFIER_BYTES).text,
                            state = DeviceRemoteWire.clamp(activity.state, 64).text,
                            summary = activity.summary?.let { DeviceRemoteWire.clamp(it, DeviceRemoteControlLimits.MAXIMUM_ACTIVITY_SUMMARY_BYTES).text },
                            outputPath = activity.outputPath?.let { DeviceRemoteWire.clamp(it, DeviceRemoteControlLimits.MAXIMUM_TITLE_BYTES).text },
                        )
                    },
                    queuedInputs = snapshot.queuedInputs.takeLast(DeviceRemoteControlLimits.MAXIMUM_QUEUED_INPUTS).map { input ->
                        input.copy(text = DeviceRemoteWire.clamp(input.text, DeviceRemoteControlLimits.MAXIMUM_QUEUED_TEXT_BYTES).text)
                    },
                ),
            )
        }
        return copy
    }

    fun encode(): JSONObject = JSONObject()
        .put("conversationID", conversationID.toString().uppercase(Locale.US))
        .put("title", title)
        .put("version", version)
        .put("fetchedAt", DeviceRemoteWire.epochMillisToSwiftDate(fetchedAtMillis))
        .putOptional("run", run?.encode())
        .putOptional("pendingApproval", pendingApproval?.encode())
        .putOptional("pendingQuestion", pendingQuestion?.encode())
        .putOptional("lastTerminal", lastTerminal?.encode())

    companion object {
        fun decode(json: JSONObject): DeviceRemoteTaskDetail = DeviceRemoteTaskDetail(
            conversationID = DeviceRemoteWire.requiredUUID(json, "conversationID"),
            title = DeviceRemoteWire.requiredString(json, "title"),
            version = DeviceRemoteWire.requiredUnsignedLong(json, "version"),
            fetchedAtMillis = DeviceRemoteWire.requiredDateMillis(json, "fetchedAt"),
            run = if (json.isNull("run")) null else DeviceRemoteRunSnapshot.decode(DeviceRemoteWire.requiredObject(json, "run")),
            pendingApproval = if (json.isNull("pendingApproval")) null
                else DeviceRemoteApproval.decode(DeviceRemoteWire.requiredObject(json, "pendingApproval")),
            pendingQuestion = if (json.isNull("pendingQuestion")) null
                else DeviceRemoteQuestion.decode(DeviceRemoteWire.requiredObject(json, "pendingQuestion")),
            lastTerminal = if (json.isNull("lastTerminal")) null
                else DeviceRemoteTerminalReceipt.decode(DeviceRemoteWire.requiredObject(json, "lastTerminal")),
        )
    }
}

// MARK: - Typed requests and responses

data class DeviceRemoteSteerReceipt(
    val operationID: UUID,
    val accepted: Boolean,
    val queuedInputID: UUID? = null,
    val promoted: Boolean = false,
) {
    fun encode(): JSONObject = JSONObject()
        .put("operationID", operationID.toString().uppercase(Locale.US))
        .put("accepted", accepted)
        .putOptional("queuedInputID", queuedInputID?.toString()?.uppercase(Locale.US))
        .put("promoted", promoted)

    companion object {
        fun decode(json: JSONObject): DeviceRemoteSteerReceipt = DeviceRemoteSteerReceipt(
            operationID = DeviceRemoteWire.requiredUUID(json, "operationID"),
            accepted = DeviceRemoteWire.requiredBoolean(json, "accepted"),
            queuedInputID = DeviceRemoteWire.optionalUUID(json, "queuedInputID"),
            promoted = DeviceRemoteWire.requiredBoolean(json, "promoted"),
        )
    }
}

data class DeviceRemoteStopReceipt(
    val operationID: UUID,
    val accepted: Boolean,
    val terminal: DeviceRemoteTerminalReceipt? = null,
) {
    val confirmedStopped: Boolean get() = terminal?.confirmed == true

    fun encode(): JSONObject = JSONObject()
        .put("operationID", operationID.toString().uppercase(Locale.US))
        .put("accepted", accepted)
        .putOptional("terminal", terminal?.encode())

    companion object {
        fun decode(json: JSONObject): DeviceRemoteStopReceipt = DeviceRemoteStopReceipt(
            operationID = DeviceRemoteWire.requiredUUID(json, "operationID"),
            accepted = DeviceRemoteWire.requiredBoolean(json, "accepted"),
            terminal = if (json.isNull("terminal")) null
                else DeviceRemoteTerminalReceipt.decode(DeviceRemoteWire.requiredObject(json, "terminal")),
        )
    }
}

/**
 * Typed request delivered to the Mac host. Mutating requests carry a
 * caller-generated [operationID] for host-side deduplication plus the exact
 * session, run, request/call, and expected revision identities.
 */
sealed class DeviceRemoteControlRequest {
    data object ListTasks : DeviceRemoteControlRequest()
    data class ListPage(val offset: Int) : DeviceRemoteControlRequest()
    data class TaskDetail(
        override val conversationID: UUID,
    ) : DeviceRemoteControlRequest()
    data class ResolveApproval(
        override val operationID: UUID,
        override val conversationID: UUID,
        override val runID: UUID,
        val callID: String,
        val decision: DeviceRemoteApprovalDecision,
    ) : DeviceRemoteControlRequest()
    data class AnswerQuestion(
        override val operationID: UUID,
        val target: DeviceRemoteQuestionAnswerTarget,
        val answer: DeviceRemoteQuestionAnswer,
    ) : DeviceRemoteControlRequest() {
        override val conversationID: UUID get() = target.conversationID
        override val runID: UUID get() = target.runID
        override val requestID: String get() = target.requestID
    }
    data class CancelQuestion(
        override val operationID: UUID,
        override val conversationID: UUID,
        override val runID: UUID,
        override val requestID: String,
    ) : DeviceRemoteControlRequest()
    data class Steer(
        override val operationID: UUID,
        override val conversationID: UUID,
        override val runID: UUID,
        val text: String,
    ) : DeviceRemoteControlRequest()
    data class Stop(
        override val operationID: UUID,
        override val conversationID: UUID,
        override val runID: UUID,
    ) : DeviceRemoteControlRequest()

    val version: Int get() = DeviceRemoteControlLimits.PROTOCOL_VERSION

    open val operationID: UUID? get() = null
    open val conversationID: UUID? get() = null
    open val runID: UUID? get() = null
    open val requestID: String? get() = null

    val isMutation: Boolean
        get() = when (this) {
            ListTasks, is ListPage, is TaskDetail -> false
            is ResolveApproval, is AnswerQuestion, is CancelQuestion, is Steer, is Stop -> true
        }

    fun validated(): DeviceRemoteControlRequest = when (this) {
        ListTasks -> this
        is ListPage -> {
            if (offset < 0 || offset % DeviceRemoteControlLimits.MAXIMUM_TASK_PAGE_SIZE != 0 ||
                offset >= DeviceRemoteControlLimits.MAXIMUM_TOTAL_TASKS
            ) {
                throw DeviceRemoteWire.invalid()
            }
            this
        }
        is TaskDetail -> this
        is ResolveApproval -> {
            DeviceRemoteWire.validateIdentifier(callID)
            if (!decision.allow && (decision.rememberFileScope != null || decision.rememberToolScope != null)) {
                throw DeviceRemoteWire.invalid()
            }
            this
        }
        is AnswerQuestion -> {
            DeviceRemoteWire.validateIdentifier(target.requestID)
            DeviceRemoteWire.validateIdentifier(target.questionID)
            if (target.expectedRevision < 1) throw DeviceRemoteWire.invalid()
            this
        }
        is CancelQuestion -> {
            DeviceRemoteWire.validateIdentifier(requestID)
            this
        }
        is Steer -> {
            val trimmed = text.trim { it.isWhitespace() }
            if (trimmed.isEmpty() || text.encodeToByteArray().size > DeviceRemoteControlLimits.MAXIMUM_STEER_BYTES ||
                text.indexOf('\u0000') >= 0
            ) {
                throw DeviceRemoteWire.invalid()
            }
            this
        }
        is Stop -> this
    }

    fun encode(): ByteArray {
        val json = JSONObject().put("version", DeviceRemoteControlLimits.PROTOCOL_VERSION)
        when (this) {
            ListTasks -> json.put("operation", "listTasks")
            is ListPage -> json.put("operation", "listPage").put("offset", offset)
            is TaskDetail -> json.put("operation", "taskDetail")
                .put("conversationID", conversationID.toString().uppercase(Locale.US))
            is ResolveApproval -> json.put("operation", "resolveApproval")
                .put("operationID", operationID.toString().uppercase(Locale.US))
                .put("conversationID", conversationID.toString().uppercase(Locale.US))
                .put("runID", runID.toString().uppercase(Locale.US))
                .put("callID", callID)
                .put("decision", decision.normalized.encode())
            is AnswerQuestion -> json.put("operation", "answerQuestion")
                .put("operationID", operationID.toString().uppercase(Locale.US))
                .put("target", target.encode())
                .put("answer", answer.encode())
            is CancelQuestion -> json.put("operation", "cancelQuestion")
                .put("operationID", operationID.toString().uppercase(Locale.US))
                .put("conversationID", conversationID.toString().uppercase(Locale.US))
                .put("runID", runID.toString().uppercase(Locale.US))
                .put("requestID", requestID)
            is Steer -> json.put("operation", "steer")
                .put("operationID", operationID.toString().uppercase(Locale.US))
                .put("conversationID", conversationID.toString().uppercase(Locale.US))
                .put("runID", runID.toString().uppercase(Locale.US))
                .put("text", text)
            is Stop -> json.put("operation", "stop")
                .put("operationID", operationID.toString().uppercase(Locale.US))
                .put("conversationID", conversationID.toString().uppercase(Locale.US))
                .put("runID", runID.toString().uppercase(Locale.US))
        }
        return json.toString().encodeToByteArray()
    }

    companion object {
        fun decode(payload: ByteArray): DeviceRemoteControlRequest {
            val json = DeviceRemoteWire.parseObject(payload)
            val version = DeviceRemoteWire.optionalInt(json, "version")
                ?: throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
            if (version != DeviceRemoteControlLimits.PROTOCOL_VERSION) {
                throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
            }
            val operation = DeviceRemoteWire.optionalString(json, "operation")
                ?: throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
            val request = try {
                when (operation) {
                    "listTasks" -> ListTasks
                    "listPage" -> ListPage(DeviceRemoteWire.requiredInt(json, "offset"))
                    "taskDetail" -> TaskDetail(DeviceRemoteWire.requiredUUID(json, "conversationID"))
                    "resolveApproval" -> ResolveApproval(
                        operationID = DeviceRemoteWire.requiredUUID(json, "operationID"),
                        conversationID = DeviceRemoteWire.requiredUUID(json, "conversationID"),
                        runID = DeviceRemoteWire.requiredUUID(json, "runID"),
                        callID = DeviceRemoteWire.requiredString(json, "callID"),
                        decision = DeviceRemoteApprovalDecision.decode(DeviceRemoteWire.requiredObject(json, "decision")),
                    )
                    "answerQuestion" -> AnswerQuestion(
                        operationID = DeviceRemoteWire.requiredUUID(json, "operationID"),
                        target = DeviceRemoteQuestionAnswerTarget.decode(DeviceRemoteWire.requiredObject(json, "target")),
                        answer = DeviceRemoteQuestionAnswer.decode(DeviceRemoteWire.requiredObject(json, "answer")),
                    )
                    "cancelQuestion" -> CancelQuestion(
                        operationID = DeviceRemoteWire.requiredUUID(json, "operationID"),
                        conversationID = DeviceRemoteWire.requiredUUID(json, "conversationID"),
                        runID = DeviceRemoteWire.requiredUUID(json, "runID"),
                        requestID = DeviceRemoteWire.requiredString(json, "requestID"),
                    )
                    "steer" -> Steer(
                        operationID = DeviceRemoteWire.requiredUUID(json, "operationID"),
                        conversationID = DeviceRemoteWire.requiredUUID(json, "conversationID"),
                        runID = DeviceRemoteWire.requiredUUID(json, "runID"),
                        text = DeviceRemoteWire.requiredString(json, "text"),
                    )
                    "stop" -> Stop(
                        operationID = DeviceRemoteWire.requiredUUID(json, "operationID"),
                        conversationID = DeviceRemoteWire.requiredUUID(json, "conversationID"),
                        runID = DeviceRemoteWire.requiredUUID(json, "runID"),
                    )
                    else -> throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
                }
            } catch (failure: DeviceHistorySyncException) {
                throw failure
            } catch (failure: Exception) {
                throw DeviceRemoteWire.invalid()
            }
            return request.validated()
        }
    }
}

sealed class DeviceRemoteControlResponse {
    data class TaskList(val tasks: List<DeviceRemoteTaskSummary>) : DeviceRemoteControlResponse()
    data class TaskPage(val page: DeviceRemoteTaskPage) : DeviceRemoteControlResponse()
    data class TaskDetail(val detail: DeviceRemoteTaskDetail) : DeviceRemoteControlResponse()
    data class Approval(val approval: DeviceRemoteApprovalReceipt) : DeviceRemoteControlResponse()
    data class Question(val question: DeviceRemoteQuestionReceipt) : DeviceRemoteControlResponse()
    data class Steer(val steer: DeviceRemoteSteerReceipt) : DeviceRemoteControlResponse()
    data class Stop(val stop: DeviceRemoteStopReceipt) : DeviceRemoteControlResponse()

    val version: Int get() = DeviceRemoteControlLimits.PROTOCOL_VERSION

    fun validatedFor(request: DeviceRemoteControlRequest): DeviceRemoteControlResponse = when {
        request is DeviceRemoteControlRequest.ListTasks && this is TaskList -> {
            if (tasks.size > DeviceRemoteControlLimits.MAXIMUM_TASK_PAGE_SIZE) throw DeviceRemoteWire.invalid()
            TaskList(boundedTasks(tasks))
        }
        request is DeviceRemoteControlRequest.ListPage && this is TaskPage -> {
            val offset = request.offset
            val count = page.tasks.size.toLong()
            if (page.offset != offset || page.totalCount < 0 ||
                page.totalCount > DeviceRemoteControlLimits.MAXIMUM_TOTAL_TASKS ||
                offset > page.totalCount ||
                page.tasks.size > DeviceRemoteControlLimits.MAXIMUM_TASK_PAGE_SIZE ||
                offset.toLong() + count > page.totalCount.toLong() ||
                page.hasMore != (offset.toLong() + count < page.totalCount.toLong()) ||
                (page.hasMore && page.tasks.isEmpty())
            ) {
                throw DeviceRemoteWire.invalid()
            }
            TaskPage(page.copy(tasks = boundedTasks(page.tasks)))
        }
        request is DeviceRemoteControlRequest.TaskDetail && this is TaskDetail -> {
            if (detail.conversationID != request.conversationID) throw DeviceRemoteWire.invalid()
            TaskDetail(detail.bounded())
        }
        request is DeviceRemoteControlRequest.ResolveApproval && this is Approval -> {
            if (approval.operationID != request.operationID) throw DeviceRemoteWire.invalid()
            this
        }
        request is DeviceRemoteControlRequest.AnswerQuestion && this is Question -> {
            if (question.operationID != request.operationID) throw DeviceRemoteWire.invalid()
            this
        }
        request is DeviceRemoteControlRequest.CancelQuestion && this is Question -> {
            if (question.operationID != request.operationID) throw DeviceRemoteWire.invalid()
            this
        }
        request is DeviceRemoteControlRequest.Steer && this is Steer -> {
            if (steer.operationID != request.operationID) throw DeviceRemoteWire.invalid()
            this
        }
        request is DeviceRemoteControlRequest.Stop && this is Stop -> {
            if (stop.operationID != request.operationID ||
                (stop.terminal != null && (stop.terminal.runID != request.runID || stop.terminal.conversationID != request.conversationID))
            ) {
                throw DeviceRemoteWire.invalid()
            }
            this
        }
        else -> throw DeviceRemoteWire.invalid()
    }

    fun encode(): ByteArray {
        val json = JSONObject().put("version", DeviceRemoteControlLimits.PROTOCOL_VERSION)
        when (this) {
            is TaskList -> json.put("kind", "taskList").put("tasks", JSONArray(tasks.map { it.encode() }))
            is TaskPage -> json.put("kind", "taskPage").put("page", page.encode())
            is TaskDetail -> json.put("kind", "taskDetail").put("detail", detail.encode())
            is Approval -> json.put("kind", "approval").put("approval", approval.encode())
            is Question -> json.put("kind", "question").put("question", question.encode())
            is Steer -> json.put("kind", "steer").put("steer", steer.encode())
            is Stop -> json.put("kind", "stop").put("stop", stop.encode())
        }
        return json.toString().encodeToByteArray()
    }

    companion object {
        fun decode(payload: ByteArray): DeviceRemoteControlResponse {
            val json = DeviceRemoteWire.parseObject(payload)
            val version = DeviceRemoteWire.optionalInt(json, "version")
                ?: throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
            if (version != DeviceRemoteControlLimits.PROTOCOL_VERSION) {
                throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)
            }
            val kind = DeviceRemoteWire.requiredString(json, "kind")
            return try {
                when (kind) {
                    "taskList" -> {
                        val array = DeviceRemoteWire.requiredArray(json, "tasks")
                        TaskList(List(array.length()) { DeviceRemoteTaskSummary.decode(DeviceRemoteWire.objectAt(array, it)) })
                    }
                    "taskPage" -> TaskPage(DeviceRemoteTaskPage.decode(DeviceRemoteWire.requiredObject(json, "page")))
                    "taskDetail" -> TaskDetail(DeviceRemoteTaskDetail.decode(DeviceRemoteWire.requiredObject(json, "detail")))
                    "approval" -> Approval(DeviceRemoteApprovalReceipt.decode(DeviceRemoteWire.requiredObject(json, "approval")))
                    "question" -> Question(DeviceRemoteQuestionReceipt.decode(DeviceRemoteWire.requiredObject(json, "question")))
                    "steer" -> Steer(DeviceRemoteSteerReceipt.decode(DeviceRemoteWire.requiredObject(json, "steer")))
                    "stop" -> Stop(DeviceRemoteStopReceipt.decode(DeviceRemoteWire.requiredObject(json, "stop")))
                    else -> throw DeviceRemoteWire.invalid()
                }
            } catch (failure: DeviceHistorySyncException) {
                throw failure
            } catch (failure: Exception) {
                throw DeviceRemoteWire.invalid()
            }
        }

        private fun boundedTasks(tasks: List<DeviceRemoteTaskSummary>): List<DeviceRemoteTaskSummary> {
            if (tasks.map { it.conversationID }.distinct().size != tasks.size) throw DeviceRemoteWire.invalid()
            return tasks.map { task ->
                task.copy(
                    title = DeviceRemoteWire.clamp(task.title, DeviceRemoteControlLimits.MAXIMUM_TITLE_BYTES).text,
                    preview = task.preview?.let { DeviceRemoteWire.clamp(it, DeviceRemoteControlLimits.MAXIMUM_PREVIEW_BYTES).text },
                )
            }
        }
    }
}

// MARK: - Swift Codable wire helpers

internal object DeviceRemoteWire {
    private const val APPLE_REFERENCE_EPOCH_SECONDS = 978_307_200.0
    private val UUID_PATTERN = Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")

    data class Clamped(val text: String, val truncated: Boolean)

    fun invalid(): DeviceHistorySyncException = DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)

    fun validateIdentifier(value: String) {
        if (value.isEmpty() || value.encodeToByteArray().size > DeviceRemoteControlLimits.MAXIMUM_IDENTIFIER_BYTES ||
            value.indexOf('\u0000') >= 0
        ) {
            throw invalid()
        }
    }

    /** UTF-8 byte clamp that never splits a surrogate pair or code point. */
    fun clamp(value: String, maxBytes: Int): Clamped {
        if (value.encodeToByteArray().size <= maxBytes) return Clamped(value, false)
        val builder = StringBuilder(value.length)
        var bytes = 0
        var index = 0
        while (index < value.length) {
            val codePoint = value.codePointAt(index)
            val charCount = Character.charCount(codePoint)
            val piece = value.substring(index, index + charCount)
            val length = piece.encodeToByteArray().size
            if (bytes + length > maxBytes) break
            builder.append(piece)
            bytes += length
            index += charCount
        }
        return Clamped(builder.toString(), true)
    }

    fun swiftDateToEpochMillis(seconds: Double): Long {
        if (!seconds.isFinite()) throw invalid()
        val millis = (seconds + APPLE_REFERENCE_EPOCH_SECONDS) * 1_000.0
        if (!millis.isFinite() || millis < Long.MIN_VALUE.toDouble() || millis > Long.MAX_VALUE.toDouble()) {
            throw invalid()
        }
        return millis.roundToLong()
    }

    fun epochMillisToSwiftDate(millis: Long): Double = millis / 1_000.0 - APPLE_REFERENCE_EPOCH_SECONDS

    fun parseObject(payload: ByteArray): JSONObject {
        val json = try {
            JSONObject(payload.decodeToString(throwOnInvalidSequence = true))
        } catch (failure: Exception) {
            throw invalid()
        }
        return json
    }

    fun requiredObject(json: JSONObject, key: String): JSONObject =
        (if (json.isNull(key)) null else json.opt(key) as? JSONObject) ?: throw invalid()

    fun requiredArray(json: JSONObject, key: String): JSONArray =
        (if (json.isNull(key)) null else json.opt(key) as? JSONArray) ?: throw invalid()

    fun objectAt(array: JSONArray, index: Int): JSONObject = array.opt(index) as? JSONObject ?: throw invalid()

    fun requiredString(json: JSONObject, key: String): String =
        (if (json.isNull(key)) null else json.opt(key) as? String) ?: throw invalid()

    fun optionalString(json: JSONObject, key: String): String? =
        if (json.isNull(key)) null else json.opt(key) as? String ?: throw invalid()

    fun requiredBoolean(json: JSONObject, key: String): Boolean =
        (if (json.isNull(key)) null else json.opt(key) as? Boolean) ?: throw invalid()

    private fun exactIntegralNumber(raw: Any?): Long? = when (raw) {
        is Int -> raw.toLong()
        is Long -> raw
        is Double -> if (raw.isFinite() && raw == Math.floor(raw) && raw >= Long.MIN_VALUE.toDouble() && raw < 9.223372036854776E18) raw.toLong() else null
        is Float -> exactIntegralNumber(raw.toDouble())
        is BigDecimal -> try {
            raw.longValueExact()
        } catch (failure: ArithmeticException) {
            null
        }
        else -> null
    }

    fun requiredLong(json: JSONObject, key: String): Long =
        exactIntegralNumber(if (json.isNull(key)) null else json.opt(key)) ?: throw invalid()

    fun requiredUnsignedLong(json: JSONObject, key: String): Long =
        requiredLong(json, key).also { if (it < 0) throw invalid() }

    fun optionalLong(json: JSONObject, key: String): Long? =
        if (json.isNull(key)) null else exactIntegralNumber(json.opt(key)) ?: throw invalid()

    fun requiredInt(json: JSONObject, key: String): Int {
        val value = requiredLong(json, key)
        if (value < Int.MIN_VALUE || value > Int.MAX_VALUE) throw invalid()
        return value.toInt()
    }

    fun optionalInt(json: JSONObject, key: String): Int? {
        val value = optionalLong(json, key) ?: return null
        if (value < Int.MIN_VALUE || value > Int.MAX_VALUE) throw invalid()
        return value.toInt()
    }

    fun requiredDateMillis(json: JSONObject, key: String): Long {
        if (json.isNull(key)) throw invalid()
        val raw = json.opt(key) as? Number ?: throw invalid()
        return swiftDateToEpochMillis(raw.toDouble())
    }

    fun optionalDateMillis(json: JSONObject, key: String): Long? {
        if (json.isNull(key)) return null
        val raw = json.opt(key) as? Number ?: throw invalid()
        return swiftDateToEpochMillis(raw.toDouble())
    }

    fun parseUUID(value: String): UUID {
        if (!UUID_PATTERN.matches(value)) throw invalid()
        return try {
            UUID.fromString(value)
        } catch (failure: IllegalArgumentException) {
            throw invalid()
        }
    }

    fun requiredUUID(json: JSONObject, key: String): UUID = parseUUID(requiredString(json, key))

    fun optionalUUID(json: JSONObject, key: String): UUID? = optionalString(json, key)?.let(::parseUUID)

    fun optionalBase64(json: JSONObject, key: String): ByteArray? {
        val value = optionalString(json, key) ?: return null
        return try {
            Base64.getDecoder().decode(value)
        } catch (failure: IllegalArgumentException) {
            throw invalid()
        }
    }

    fun requiredStringList(json: JSONObject, key: String): List<String> {
        val array = requiredArray(json, key)
        return List(array.length()) { index ->
            (if (array.isNull(index)) null else array.opt(index) as? String) ?: throw invalid()
        }
    }

    fun <T> requiredEnum(json: JSONObject, key: String, entries: List<T>, wire: (T) -> String): T {
        val raw = requiredString(json, key)
        return entries.firstOrNull { wire(it) == raw } ?: throw invalid()
    }

    fun <T> optionalEnum(json: JSONObject, key: String, entries: List<T>, wire: (T) -> String): T? {
        val raw = optionalString(json, key) ?: return null
        return entries.firstOrNull { wire(it) == raw } ?: throw invalid()
    }

    fun <T> requiredEnumList(json: JSONObject, key: String, entries: List<T>, wire: (T) -> String): List<T> {
        val array = requiredArray(json, key)
        return List(array.length()) { index ->
            val raw = (if (array.isNull(index)) null else array.opt(index) as? String) ?: throw invalid()
            entries.firstOrNull { wire(it) == raw } ?: throw invalid()
        }
    }
}

/** Swift Codable omits nil optionals; absent keys are never written as JSON null. */
private fun JSONObject.putOptional(name: String, value: Any?): JSONObject {
    if (value != null) put(name, value)
    return this
}

// MARK: - Client session (read-only reconnect, never replay commands)

/** One authenticated remote-control session over an open device-link connection. */
interface DeviceRemoteSession {
    val peerEndpointId: String
    suspend fun catalog(): DeviceHistoryCatalog
    suspend fun send(request: DeviceRemoteControlRequest): DeviceRemoteControlResponse
    fun close()
}

/** Opens authenticated remote-control sessions for one bound peer identity. */
interface DeviceRemoteSessionFactory {
    suspend fun open(): DeviceRemoteSession
}

/**
 * A remote-control client over the already authenticated Iroh link, mirroring
 * Swift's `DeviceRemoteControlClient`.
 *
 * Read-only polls ([listTasks], [listTaskPage], [taskDetail]) may reconnect and
 * re-read after a disconnect. Mutating requests ([perform]) are sent at most
 * once per call: if the connection drops mid-command, the client discards the
 * connection, throws, and leaves reconciliation to the next read-only poll.
 * [close] can be invoked from any thread to revoke the session immediately.
 */
class DeviceRemoteControlClient(
    val peer: FloeDeviceLinkAddress,
    private val sessions: DeviceRemoteSessionFactory,
    private val isStillPaired: () -> Boolean = { true },
) {
    constructor(
        sync: DeviceHistorySync,
        peer: FloeDeviceLinkAddress,
        isStillPaired: () -> Boolean = { true },
    ) : this(peer, sync.remoteSessionFactory(peer), isStillPaired)

    val peerID: String get() = peer.endpointId

    private val mutex = Mutex()
    private val sessionRef = AtomicReference<DeviceRemoteSession?>(null)
    @Volatile private var support: DeviceRemoteControlSupport? = null
    @Volatile private var closed = false

    /** Immediately closes the live connection and clears negotiated support. */
    fun close() {
        closed = true
        support = null
        sessionRef.getAndSet(null)?.let { runCatching { it.close() } }
    }

    /**
     * Probes peer support via v1 `offers` without sending any remote-control
     * operation, so legacy peers are never sent an operation they cannot decode.
     */
    suspend fun probe(): DeviceRemoteControlSupport = mutex.withLock {
        probeLocked()
    }

    /** Fetches every ordinary task page. Read-only and safe to restart at offset 0. */
    suspend fun listTasks(): List<DeviceRemoteTaskSummary> = mutex.withLock {
        val tasks = ArrayList<DeviceRemoteTaskSummary>()
        val seen = HashSet<UUID>()
        var offset = 0
        while (true) {
            val page = listTaskPageLocked(offset)
            for (task in page.tasks) {
                if (seen.add(task.conversationID)) tasks.add(task)
            }
            if (!page.hasMore) break
            if (page.tasks.isEmpty()) throw DeviceRemoteWire.invalid()
            offset += page.tasks.size
        }
        tasks.toList()
    }

    /** Fetches one page of up to 200 ordinary tasks. Read-only. */
    suspend fun listTaskPage(offset: Int = 0): DeviceRemoteTaskPage = mutex.withLock {
        listTaskPageLocked(offset)
    }

    /** Fetches one task's live detail. Read-only. */
    suspend fun taskDetail(conversationID: UUID): DeviceRemoteTaskDetail = mutex.withLock {
        val response = performLocked(DeviceRemoteControlRequest.TaskDetail(conversationID))
        (response as? DeviceRemoteControlResponse.TaskDetail)?.detail ?: throw DeviceRemoteWire.invalid()
    }

    /**
     * Sends a typed request once. Mutations are never retried automatically;
     * a transport drop closes the connection and throws `DISCONNECTED`.
     */
    suspend fun perform(request: DeviceRemoteControlRequest): DeviceRemoteControlResponse = mutex.withLock {
        performLocked(request)
    }

    private suspend fun listTaskPageLocked(offset: Int): DeviceRemoteTaskPage {
        val response = performLocked(DeviceRemoteControlRequest.ListPage(offset))
        return (response as? DeviceRemoteControlResponse.TaskPage)?.page ?: throw DeviceRemoteWire.invalid()
    }

    private suspend fun performLocked(request: DeviceRemoteControlRequest): DeviceRemoteControlResponse {
        val validated = request.validated()
        val current = if (support != DeviceRemoteControlSupport.ENABLED) probeLocked() else support!!
        if (current != DeviceRemoteControlSupport.ENABLED) {
            throw DeviceHistorySyncException(
                if (current == DeviceRemoteControlSupport.REQUIRES_PEER_UPDATE) {
                    DeviceHistorySyncError.UNSUPPORTED_VERSION
                } else {
                    DeviceHistorySyncError.NOT_SHARED
                },
            )
        }
        val session = ensureSessionLocked()
        return try {
            val response = session.send(validated)
            response.validatedFor(validated)
        } catch (failure: Throwable) {
            handleFailureLocked(failure, session)
        }
    }

    private suspend fun probeLocked(): DeviceRemoteControlSupport {
        val session = ensureSessionLocked()
        return try {
            val capabilities = session.catalog()
            val resolved = when (capabilities.remoteControl) {
                DeviceRemotePeerCapability.ENABLED -> DeviceRemoteControlSupport.ENABLED
                DeviceRemotePeerCapability.DISABLED -> DeviceRemoteControlSupport.REQUIRES_HOST_AUTHORIZATION
                DeviceRemotePeerCapability.LEGACY -> DeviceRemoteControlSupport.REQUIRES_PEER_UPDATE
            }
            support = resolved
            resolved
        } catch (failure: Throwable) {
            handleFailureLocked(failure, session)
        }
    }

    private suspend fun ensureSessionLocked(): DeviceRemoteSession {
        if (closed || !isStillPaired()) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
        sessionRef.get()?.let { return it }
        val opened = try {
            sessions.open()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: DeviceHistorySyncException) {
            throw failure
        } catch (failure: Exception) {
            throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
        }
        if (closed || !isStillPaired()) {
            runCatching { opened.close() }
            throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
        }
        sessionRef.set(opened)
        support = null
        return opened
    }

    private suspend fun <T> handleFailureLocked(failure: Throwable, session: DeviceRemoteSession): T {
        if (failure is CancellationException && !currentCoroutineContext().isActive) {
            sessionRef.compareAndSet(session, null)
            throw failure
        }
        if (failure is DeviceHistorySyncException) {
            when (failure.error) {
                DeviceHistorySyncError.NOT_SHARED -> support = DeviceRemoteControlSupport.REQUIRES_HOST_AUTHORIZATION
                DeviceHistorySyncError.UNSUPPORTED_VERSION -> support = DeviceRemoteControlSupport.REQUIRES_PEER_UPDATE
                DeviceHistorySyncError.DISCONNECTED -> dropSession(session)
                else -> Unit
            }
            throw failure
        }
        // Transport failure or internal request timeout: drop the broken
        // connection. A later read-only poll reconnects and re-reads; a
        // mutation is never replayed.
        dropSession(session)
        throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
    }

    private fun dropSession(session: DeviceRemoteSession) {
        if (sessionRef.compareAndSet(session, null)) {
            support = null
            runCatching { session.close() }
        }
    }
}
