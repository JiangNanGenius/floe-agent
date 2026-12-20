// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host

import com.floe.android.feature.conversation.AgentExecutionModeUi
import com.floe.android.feature.conversation.ChatReasoningUi
import com.floe.android.feature.conversation.ApprovalCardUi
import com.floe.android.feature.conversation.ApprovalModeUi
import com.floe.android.feature.conversation.ApprovalTargetUi
import com.floe.android.feature.conversation.WorkspaceFileApprovalUi
import com.floe.android.feature.conversation.WorkspaceServiceApprovalUi
import com.floe.android.feature.conversation.LocalShellApprovalUi
import com.floe.android.feature.conversation.ScheduleCreateApprovalUi
import com.floe.android.feature.conversation.BrowserTabApprovalUi
import com.floe.android.feature.conversation.BrowserInteractionApprovalUi
import com.floe.android.feature.conversation.DeviceActionApprovalRequestUi
import com.floe.android.feature.conversation.AttachmentChipUi
import com.floe.android.feature.conversation.AttachmentKindUi
import com.floe.android.feature.conversation.BackgroundJobUi
import com.floe.android.feature.conversation.CapabilityChipUi
import com.floe.android.feature.conversation.RunOutputCardUi
import com.floe.android.feature.conversation.ChecklistDetailUi
import com.floe.android.feature.conversation.ChecklistStepStatusUi
import com.floe.android.feature.conversation.ChecklistStepUi
import com.floe.android.feature.conversation.ChecklistUi
import com.floe.android.feature.conversation.ChildRunDetailUi
import com.floe.android.feature.conversation.ChildRunUi
import com.floe.android.feature.conversation.ConversationListItemUi
import com.floe.android.feature.conversation.ConversationSessionToken
import com.floe.android.contracts.EventCursor
import com.floe.android.feature.conversation.FloeRunStateLocalizer
import com.floe.android.feature.conversation.GoalUi
import com.floe.android.feature.conversation.GoalCriterionRowUi
import com.floe.android.feature.conversation.GoalDetailUi
import com.floe.android.feature.conversation.GoalEvidenceRowUi
import com.floe.android.feature.conversation.GoalStepRowUi
import com.floe.android.feature.conversation.ImportantFileUi
import com.floe.android.feature.conversation.MessagePageCursorUi
import com.floe.android.feature.conversation.MessageRoleUi
import com.floe.android.feature.conversation.MessageUi
import com.floe.android.feature.conversation.SharedToolResultUi
import com.floe.android.feature.conversation.ModelOptionUi
import com.floe.android.feature.conversation.PendingInputStatusUi
import com.floe.android.feature.conversation.PendingInputUi
import com.floe.android.feature.conversation.PlanRecommendationUi
import com.floe.android.feature.conversation.PlanUi
import com.floe.android.feature.conversation.PlanAssumptionRowUi
import com.floe.android.feature.conversation.PlanCriterionRowUi
import com.floe.android.feature.conversation.PlanDetailUi
import com.floe.android.feature.conversation.PlanRiskRowUi
import com.floe.android.feature.conversation.PlanSectionRowUi
import com.floe.android.feature.conversation.PendingInputBodyStateUi
import com.floe.android.feature.conversation.PendingInputBodyUi
import com.floe.android.feature.conversation.ProjectOptionUi
import com.floe.android.contracts.Revision
import com.floe.android.feature.conversation.RunEventKindUi
import com.floe.android.feature.conversation.RunEventUi
import com.floe.android.feature.conversation.RunFileChangeUi
import com.floe.android.feature.conversation.ToolEventProjectionUi
import com.floe.android.feature.conversation.ToolArtifactUi
import com.floe.android.feature.conversation.RunLaunchRequest
import com.floe.android.feature.conversation.RunRowUi
import com.floe.android.feature.conversation.RunningInputModeUi
import com.floe.android.feature.conversation.RunningInputRequest
import com.floe.android.feature.conversation.StagedAttachmentUi
import com.floe.android.feature.conversation.ThreadUiState
import com.floe.android.feature.conversation.TimelineRowUi
import com.floe.android.feature.conversation.UsageUi
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull

/**
 * Stable prefix of the ONE trusted dependency-lifecycle system message written
 * by `RuntimeFacadeJobResume.dependencyResumeNote`. It is never displayed; it
 * is the closed discriminator between that notice and any other system row.
 */
private const val BACKGROUND_LIFECYCLE_PREFIX = "[Floe background work]"

/**
 * Incremental, host-owned [ThreadUiState] projection builder. One builder
 * exists per conversation surface; it accumulates the durable session reply,
 * message pages, run events, attachments and child details, and emits
 * complete immutable snapshots through [ConversationFlowHolder.applyHostSnapshot].
 * The builder never invents identities: everything traces to a decoded wire
 * page or typed effect.
 */
/** Reject partial, ambiguous or misleading file targets rather than
 * displaying a truncated/rewritten name as an approved destination. */
// A general run.snapshot is not yet an approved private channel for these
// paths. Keep the parser and UI dormant until a dedicated, verified local
// human-approval channel is integrated; never infer its presence from fields.
private const val WORKSPACE_APPROVAL_CHANNEL_READY = false

internal fun workspaceApprovalDetails(tool: String, value: JsonObject?): WorkspaceFileApprovalUi? {
    val details = value ?: return null
    fun string(key: String): String? = (details[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
    fun displayable(value: String, limit: Int = 256, path: Boolean = true): Boolean {
        if (value.toByteArray(Charsets.UTF_8).size > limit ||
            (path && (value.isEmpty() || value.trim() != value))) return false
        val prohibitedTypes = setOf(Character.CONTROL.toInt(), Character.FORMAT.toInt(),
            Character.LINE_SEPARATOR.toInt(), Character.PARAGRAPH_SEPARATOR.toInt(),
            Character.SURROGATE.toInt(), Character.UNASSIGNED.toInt())
        return !value.codePoints().anyMatch { Character.getType(it) in prohibitedTypes } &&
            (!path || (!Character.isSpaceChar(value.codePointAt(0)) &&
                !Character.isSpaceChar(value.codePointBefore(value.length))))
    }
    fun path(raw: String?, limit: Int = 256): String? {
        val value = raw ?: return null
        if (!displayable(value, limit) || '\\' in value) return null
        val pieces = value.split('/')
        if (pieces.any { it.isEmpty() || it == "." || it == ".." } ||
            pieces.first() == "Network" || pieces.first() == "Mounts") return null
        return value
    }
    if (string("kind") != "workspaceFile") return null
    val workspaceId = string("workspaceID") ?: return null
    if (runCatching { java.util.UUID.fromString(workspaceId).toString() }.getOrNull() != workspaceId) return null
    val operation = string("operation") ?: return null
    val serviceOperation = operation == "startService"
    if (tool != (if (serviceOperation) "jobs.submit" else "workspace.$operation")) return null
    val target = path(string("target"), if (serviceOperation) 2048 else 256) ?: return null
    val source = string("source") ?: return null
    val overwrite = string("overwrite") ?: return null
    val precondition = string("precondition") ?: return null
    val baseKeys = setOf("kind", "workspaceID", "operation", "target", "source", "overwrite", "precondition")
    val sourcePath = if (source == "workspaceFile") path(string("sourcePath")) ?: return null else null
    val sourcePrecondition = if (source == "workspaceFile") string("sourcePrecondition") else null
    val expectedKeys = baseKeys + (if (source == "workspaceFile") setOf("sourcePath", "sourcePrecondition") else emptySet()) +
        (if (operation == "replaceText") setOf("expectedOccurrences") else emptySet()) +
        (if (operation == "deleteFile") setOf("recursive") else emptySet()) +
        (if (operation == "publishOutput") setOf("displayName") else emptySet()) +
        (if (serviceOperation) setOf("service") else emptySet())
    if (details.keys != expectedKeys) return null
    val displayName = if (operation == "publishOutput") {
        string("displayName")?.takeIf {
            displayable(it) && '/' !in it && '\\' !in it && !it.startsWith('.') &&
                it.toByteArray(Charsets.UTF_8).size <= 255
        } ?: return null
    } else null
    val occurrences = if (operation == "replaceText") {
        (details["expectedOccurrences"] as? JsonPrimitive)?.takeUnless { it.isString }?.longOrNull?.takeIf { it > 0 } ?: return null
    } else null
    val recursive = if (operation == "deleteFile") {
        (details["recursive"] as? JsonPrimitive)?.takeUnless { it.isString }?.booleanOrNull ?: return null
    } else null
    val managedService = if (serviceOperation) {
        val info = details["service"] as? JsonObject ?: return null
        if (info.keys != setOf("runtime", "cwd", "port", "arguments", "wait")) return null
        fun serviceString(key: String): String? =
            (info[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
        val runtime = serviceString("runtime")?.takeIf { it in setOf("shell", "node", "python") } ?: return null
        val cwd = serviceString("cwd")?.let { if (it == ".") it else path(it, 2048) } ?: return null
        val port = (info["port"] as? JsonPrimitive)?.takeUnless { it.isString }?.longOrNull
            ?.takeIf { it in 1024..65535 }?.toInt() ?: return null
        val arguments = (info["arguments"] as? JsonArray)?.takeIf { it.size <= 32 }?.map { argument ->
            (argument as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?.takeIf { displayable(it, 2048, path = false) } ?: return null
        } ?: return null
        val wait = (info["wait"] as? JsonPrimitive)?.takeUnless { it.isString }?.booleanOrNull ?: return null
        WorkspaceServiceApprovalUi(runtime, port, cwd, arguments, wait)
    } else null
    val valid = when (operation) {
        "createFile" -> source == "inline" && overwrite in setOf("allowed", "forbidden") && precondition == "none"
        "applyPatch" -> source == "patch" && overwrite == "conditional" && precondition == "patchContext"
        "writeFile" -> {
            val expectedOverwrite = when (precondition) {
                "none" -> if (source == "inline") "allowed" else "forbidden"
                "sha256", "mtime", "sha256AndMtime" -> "conditional"
                else -> null
            }
            source in setOf("inline", "workspaceFile") && overwrite == expectedOverwrite &&
                (source != "workspaceFile" || sourcePrecondition == "sha256")
        }
        "appendFile" -> source == "inline" && overwrite == "conditional" && precondition in setOf("fileExists", "fileExistsAndSha256")
        "replaceText" -> source == "inline" && overwrite == "conditional" && precondition in setOf("occurrences", "occurrencesAndSha256")
        "createDirectory" -> source == "none" && overwrite == "forbidden" && precondition == "none"
        "moveFile", "copyFile" -> source == "workspaceFile" && sourcePath != target && sourcePrecondition == "exists" &&
            overwrite == "forbidden" && precondition == "sourceExists"
        "deleteFile" -> source == "none" && overwrite == "conditional" && precondition == "exists"
        "publishOutput", "startService" -> source == "none" && overwrite == "forbidden" && precondition == "fileExists"
        "importOutput" -> source == "savedOutput" && overwrite == "forbidden" && precondition == "none"
        else -> false
    }
    if (!valid) return null
    return WorkspaceFileApprovalUi(workspaceId, operation, target, source, overwrite, precondition,
        sourcePath, sourcePrecondition, occurrences, recursive, displayName, managedService)
}

/** Decode only the ephemeral human-facing page; never project it into a run snapshot. */
private fun privateApprovalPage(value: JsonElement?, card: ApprovalCardUi,
    requiredRisk: String = "writesFiles", workspaceVerified: Boolean = true,
    requireToken: Boolean = true): Pair<JsonObject, String?>? {
    val page = value as? JsonObject ?: return null
    fun str(o: JsonObject, key: String) = (o[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
    fun sameUUID(a: String?, b: String): Boolean = runCatching {
        java.util.UUID.fromString(a) == java.util.UUID.fromString(b)
    }.getOrDefault(false)
    val generation = card.requestGeneration ?: return null
    val descriptor = card.descriptorIdentity ?: return null
    val token = str(page, "presentationToken")
    if ((requireToken && token == null) || (token != null &&
            runCatching { java.util.UUID.fromString(token).toString() }.getOrNull() != token) ||
        str(page, "schema") != "floe.approval-presentation/1" ||
        !sameUUID(str(page, "conversationID"), card.conversationId) ||
        !sameUUID(str(page, "runID"), card.runId) || str(page, "callID") != card.approvalId ||
        str(page, "generation") != generation || card.approvalRevision != "generation:$generation" ||
        !card.identityVerified || card.scopeVerified) return null
    val presentation = page["presentation"] as? JsonObject ?: return null
    fun bool(key: String): Boolean? = (presentation[key] as? JsonPrimitive)?.takeUnless { it.isString }?.booleanOrNull
    val risks = (presentation["riskLabels"] as? JsonArray)?.map {
        (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content ?: return null
    } ?: return null
    if (str(presentation, "status") != "available" || str(presentation, "detailStatus") != "available" ||
        str(presentation, "generation") != generation || str(presentation, "tool") != card.toolName ||
        str(presentation, "descriptorIdentity") != descriptor || str(presentation, "effect") != "mutating" ||
        bool("isSideEffecting") != true || !card.isSideEffecting ||
        risks.toSet() != card.riskLabels || risks.size != risks.toSet().size ||
        requiredRisk !in card.riskLabels || str(presentation, "requestedScope") != "local" ||
        card.requestedScope != "local" || str(presentation, "grantScope") != "singleUse" ||
        bool("workspaceVerified") != workspaceVerified) return null
    return (presentation["actionDetails"] as? JsonObject ?: return null) to token
}

internal fun privateWorkspaceApprovalPage(value: JsonElement?, card: ApprovalCardUi): Pair<WorkspaceFileApprovalUi, String>? {
    val (details, token) = privateApprovalPage(value, card) ?: return null
    return (workspaceApprovalDetails(card.toolName, details) ?: return null) to (token ?: return null)
}

/** Accept only the exact private, complete and generation-bound tab target. */
internal fun privateBrowserTabApprovalPage(value: JsonElement?, card: ApprovalCardUi): Pair<BrowserTabApprovalUi, String>? {
    if (card.toolName != "browser.tab") return null
    val (details, token) = privateApprovalPage(value, card, requiredRisk = "controlsGUI", workspaceVerified = false) ?: return null
    fun str(key: String) = (details[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
    val operation = str("operation") ?: return null
    val expected = when (operation) {
        "create" -> setOf("kind", "operation", "url", "title")
        "activate", "close" -> setOf("kind", "operation", "tabID", "tabIndex", "tabCount", "url", "title")
        else -> return null
    }
    if (details.keys != expected || str("kind") != "browserTab") return null
    for (key in listOf("url", "title")) {
        val field = details[key]
        if (field !is kotlinx.serialization.json.JsonNull &&
            (field !is JsonPrimitive || !field.isString)) return null
    }
    if (operation == "create" && (details["url"] !is kotlinx.serialization.json.JsonNull ||
            details["title"] !is kotlinx.serialization.json.JsonNull)) return null
    fun integer(key: String): Int? = (details[key] as? JsonPrimitive)
        ?.takeUnless { it.isString }?.content?.toIntOrNull()
    val action = BrowserTabApprovalUi(operation, str("url")?.takeUnless { it.isBlank() },
        str("title")?.takeUnless { it.isBlank() }, str("tabID"),
        integer("tabIndex"), integer("tabCount"))
    if (!action.isWellFormed()) return null
    return action to (token ?: return null)
}

/** Strict private interaction page; the submitted text itself is never transported here. */
internal fun privateBrowserInteractionApprovalPage(
    value: JsonElement?, card: ApprovalCardUi,
): Pair<BrowserInteractionApprovalUi, String>? {
    if (card.toolName !in setOf("browser.click", "browser.type", "browser.scroll")) return null
    val (details, token) = privateApprovalPage(
        value, card, requiredRisk = "controlsGUI", workspaceVerified = false,
    ) ?: return null
    if (details.keys != setOf("kind", "operation", "tabID", "documentID", "url", "title",
            "ref", "role", "label", "textBytes", "submit", "deltaX", "deltaY")) return null
    fun str(key: String) = (details[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
    fun nullableString(key: String) = details[key] is kotlinx.serialization.json.JsonNull || str(key) != null
    fun number(key: String): Double? = (details[key] as? JsonPrimitive)
        ?.takeIf { !it.isString }?.content?.toDoubleOrNull()?.takeIf { it.isFinite() }
    fun nullableNumber(key: String) = details[key] is kotlinx.serialization.json.JsonNull || number(key) != null
    fun integer(key: String) = (details[key] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
    fun bool(key: String) = (details[key] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull
    if (str("kind") != "browserInteraction" ||
        str("operation") != card.toolName.removePrefix("browser.") ||
        listOf("title", "ref", "role", "label").any { !nullableString(it) } ||
        (details["textBytes"] !is kotlinx.serialization.json.JsonNull && integer("textBytes") == null) ||
        (details["submit"] !is kotlinx.serialization.json.JsonNull && bool("submit") == null) ||
        !nullableNumber("deltaX") || !nullableNumber("deltaY")) return null
    val action = BrowserInteractionApprovalUi(
        operation = str("operation") ?: return null,
        tabId = str("tabID") ?: return null,
        documentId = str("documentID") ?: return null,
        url = str("url") ?: return null,
        title = str("title"), ref = str("ref"), role = str("role"), label = str("label"),
        textBytes = integer("textBytes"), submit = bool("submit"),
        deltaX = number("deltaX"), deltaY = number("deltaY"),
    )
    return if (action.isWellFormed()) action to (token ?: return null) else null
}

/** Private screenshot metadata; no path is accepted from this page. */
internal data class BrowserVisualEvidence(
    val url: String, val title: String?, val filename: String, val sha256: String,
    val byteCount: Int, val width: Int, val height: Int,
    val pointX: Double, val pointY: Double, val fallbackReason: String,
) {
    override fun toString() = "BrowserVisualEvidence(redacted)"
}

/** Power-of-two sampling bounds decoded pixels independently of source size. */
internal fun browserVisualSampleSize(width: Int, height: Int): Int? {
    if (width !in 1..8192 || height !in 1..8192 || width.toLong() * height > 33_554_432) return null
    var sample = 1
    while (((width.toLong() + sample - 1) / sample) *
        ((height.toLong() + sample - 1) / sample) > 4_194_304) sample *= 2
    return sample
}

internal fun browserVisualRootCurrent(epoch: Long, native: Long?, accepted: Long?, admitted: Boolean): Boolean =
    epoch > 0 && admitted && native == epoch && accepted == epoch

internal fun privateBrowserVisualApprovalPage(value: JsonElement?, card: ApprovalCardUi): Pair<BrowserVisualEvidence, String>? {
    if (card.toolName != "browser.clickPoint") return null
    val (details, token) = privateApprovalPage(value, card, requiredRisk = "controlsGUI", workspaceVerified = false) ?: return null
    if (details.keys != setOf("kind", "operation", "tabID", "documentID", "url", "title",
            "ref", "role", "label", "textBytes", "submit", "deltaX", "deltaY",
            "evidenceFileName", "evidenceSHA256", "evidenceByteCount", "pixelWidth", "pixelHeight",
            "pointX", "pointY", "fallbackReason")) return null
    fun str(key: String) = (details[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
    fun number(key: String) = (details[key] as? JsonPrimitive)?.takeIf { !it.isString }
        ?.content?.toDoubleOrNull()?.takeIf { it.isFinite() }
    fun integer(key: String) = (details[key] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
    fun safe(value: String?, max: Int): Boolean {
        if (value == null || value.isBlank() || value.toByteArray(Charsets.UTF_8).size > max) return false
        return value.codePoints().allMatch { cp ->
            Character.getType(cp) !in setOf(Character.CONTROL.toInt(), Character.FORMAT.toInt(),
                Character.LINE_SEPARATOR.toInt(), Character.PARAGRAPH_SEPARATOR.toInt(),
                Character.SURROGATE.toInt(), Character.UNASSIGNED.toInt())
        }
    }
    if (str("kind") != "browserInteraction" || str("operation") != "clickPoint" ||
        listOf("ref", "role", "label", "textBytes", "submit", "deltaX", "deltaY")
            .any { details[it] !is kotlinx.serialization.json.JsonNull }) return null
    val tab = str("tabID") ?: return null
    if (runCatching { java.util.UUID.fromString(tab).toString() != tab }.getOrDefault(true) ||
        !safe(str("documentID"), 128)) return null
    val url = str("url")?.takeIf { safe(it, 2048) } ?: return null
    val title = str("title")
    if (details["title"] !is kotlinx.serialization.json.JsonNull && !safe(title, 512)) return null
    val filename = str("evidenceFileName") ?: return null
    if (!filename.endsWith(".jpg") || runCatching {
            val id = filename.removeSuffix(".jpg")
            java.util.UUID.fromString(id).toString().equals(id, ignoreCase = true)
        }.getOrDefault(false).not()) return null
    val sha = str("evidenceSHA256")?.takeIf { it.matches(Regex("[0-9a-f]{64}")) } ?: return null
    val count = integer("evidenceByteCount")?.takeIf { it in 1..(8L * 1024 * 1024) }?.toInt() ?: return null
    val width = integer("pixelWidth")?.takeIf { it in 1..8192 }?.toInt() ?: return null
    val height = integer("pixelHeight")?.takeIf { it in 1..8192 }?.toInt() ?: return null
    if (browserVisualSampleSize(width, height) == null) return null
    val x = number("pointX")?.takeIf { it >= 0 && it < width } ?: return null
    val y = number("pointY")?.takeIf { it >= 0 && it < height } ?: return null
    val reason = str("fallbackReason")?.takeIf { it in setOf("noStructuredTarget", "insufficientStructuredInformation") } ?: return null
    return BrowserVisualEvidence(url, title, filename, sha, count, width, height, x, y, reason) to (token ?: return null)
}

/** Accept only a complete, generation-bound, local human-review page. */
internal fun privateScheduleCreateApprovalPage(value: JsonElement?, card: ApprovalCardUi): Pair<ScheduleCreateApprovalUi, String>? {
    if (card.toolName != "task.schedule") return null
    val (details, token) = privateApprovalPage(value, card, requiredRisk = "changesAgentBehavior", workspaceVerified = false) ?: return null
    if (details.keys != setOf("kind", "action", "title", "prompt", "cadence", "scheduledAt", "timezone", "weekday", "intervalSeconds", "upstreamRunID", "workspaceID", "modelID", "environmentID", "approvalMode", "recoveryPolicy", "notificationPolicy")) return null
    fun str(key: String) = (details[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
    fun optionalString(key: String): String? = if (details[key] is kotlinx.serialization.json.JsonNull) null else str(key)
    fun nullableValid(key: String) = details[key] is kotlinx.serialization.json.JsonNull || str(key) != null
    fun number(key: String): Long? = (details[key] as? JsonPrimitive)?.takeUnless { it.isString }?.longOrNull
    fun uuid(value: String?): Boolean = value != null && runCatching { java.util.UUID.fromString(value).toString() == value }.getOrDefault(false)
    fun readable(value: String, limit: Int, newline: Boolean): Boolean {
        if (value.isEmpty() || value.toByteArray(Charsets.UTF_8).size > limit) return false
        val bad = setOf(Character.CONTROL.toInt(), Character.FORMAT.toInt(), Character.LINE_SEPARATOR.toInt(),
            Character.PARAGRAPH_SEPARATOR.toInt(), Character.SURROGATE.toInt(), Character.UNASSIGNED.toInt())
        return value.codePoints().noneMatch { cp -> !(newline && cp == 10) && Character.getType(cp) in bad }
    }
    if (str("kind") != "scheduleCreate" || str("action") != "create") return null
    val title = str("title")?.takeIf { readable(it, 160, false) && it.isNotBlank() } ?: return null
    val prompt = str("prompt")?.takeIf { readable(it, 16384, true) && it.isNotBlank() } ?: return null
    val cadence = str("cadence")?.takeIf { it in setOf("once", "daily", "weekly", "interval", "afterSuccess", "charging", "networkConnected") } ?: return null
    val time = str("scheduledAt")?.takeIf { it.matches(Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\\.[0-9]{3}Z")) && runCatching { java.time.Instant.parse(it) }.isSuccess } ?: return null
    val timezone = str("timezone")?.takeIf { readable(it, 64, false) && runCatching { java.time.ZoneId.of(it) }.isSuccess } ?: return null
    val weekday = if (details["weekday"] is kotlinx.serialization.json.JsonNull) null else number("weekday")?.takeIf { it in 1L..7L }?.toInt() ?: return null
    val interval = if (details["intervalSeconds"] is kotlinx.serialization.json.JsonNull) null else number("intervalSeconds")?.takeIf { it in 60L..31536000L } ?: return null
    if ((cadence == "weekly") != (weekday != null) || (cadence == "interval") != (interval != null)) return null
    if (weekday != null) {
        val zonedWeekday = runCatching { java.time.Instant.parse(time).atZone(java.time.ZoneId.of(timezone)).dayOfWeek.value % 7 + 1 }.getOrNull()
        if (weekday != zonedWeekday) return null
    }
    if (!nullableValid("upstreamRunID") || !nullableValid("workspaceID") || !nullableValid("environmentID")) return null
    val upstream = optionalString("upstreamRunID")
    val workspace = optionalString("workspaceID")
    val environment = optionalString("environmentID")
    if ((cadence == "afterSuccess") != (upstream != null) || (upstream != null && !uuid(upstream)) ||
        (workspace != null && !uuid(workspace)) || (environment != null && (!readable(environment, 128, false) || workspace == null))) return null
    val model = str("modelID")?.takeIf(::uuid) ?: return null
    val approval = str("approvalMode")?.takeIf { it in setOf("ask", "automatic", "fullAccess") } ?: return null
    val recovery = str("recoveryPolicy")?.takeIf { it in setOf("safePoint", "alwaysRetry") } ?: return null
    val notifications = str("notificationPolicy")?.takeIf { it in setOf("off", "terminal", "critical", "stages") } ?: return null
    return ScheduleCreateApprovalUi(title, prompt, cadence, time, timezone, weekday, interval, upstream, workspace, model, environment,
        approval, recovery, notifications) to (token ?: return null)
}

/** Decode an action request only. This is not a target proof or an Allow. */
internal fun privateDeviceActionApprovalPage(value: JsonElement?, card: ApprovalCardUi,
    expectedDigest: String? = null): Pair<DeviceActionApprovalRequestUi, String?>? {
    if (card.toolName != "device.act") return null
    val (details, token) = privateApprovalPage(value, card, requiredRisk = "controlsGUI", workspaceVerified = false, requireToken = false) ?: return null
    if (details.keys != setOf("kind", "action", "observationId", "nodeRef", "direction", "inputKind", "canonicalTargetDigest")) return null
    fun str(key: String): String? = (details[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
    val root = value as? JsonObject ?: return null
    val rootDigest = (root["canonicalTargetDigest"] as? JsonPrimitive)?.takeIf { it.isString }?.content
    val actionDigest = str("canonicalTargetDigest")
    if (expectedDigest == null) {
        if (token != null || root["presentationToken"] !is kotlinx.serialization.json.JsonNull ||
            root["canonicalTargetDigest"] !is kotlinx.serialization.json.JsonNull ||
            details["canonicalTargetDigest"] !is kotlinx.serialization.json.JsonNull) return null
    } else if (!expectedDigest.matches(Regex("[0-9a-f]{64}")) || rootDigest != expectedDigest ||
        actionDigest != expectedDigest || token == null) return null
    if (str("kind") != "deviceAction") return null
    val action = str("action")?.takeIf { it in setOf("click", "setText", "scroll", "swipe", "focus", "commit") } ?: return null
    val observation = str("observationId") ?: return null
    val suffix = observation.removePrefix("adbui-")
    if (runCatching { java.util.UUID.fromString(suffix).toString() }.getOrNull() != suffix) return null
    val ref = str("nodeRef")?.takeIf { it.matches(Regex("[A-Za-z0-9]{1,16}")) } ?: return null
    val direction = if (details["direction"] is kotlinx.serialization.json.JsonNull) null else str("direction") ?: return null
    val input = if (details["inputKind"] is kotlinx.serialization.json.JsonNull) null else str("inputKind") ?: return null
    when (action) {
        "scroll" -> if (direction !in setOf("forward", "backward") || input != null) return null
        "swipe" -> if (direction !in setOf("up", "down", "left", "right") || input != null) return null
        "setText" -> if (input !in setOf("text", "sensitiveText") || direction != null) return null
        else -> if (direction != null || input != null) return null
    }
    return DeviceActionApprovalRequestUi(action, observation, ref, direction, input) to token
}

internal fun privateLocalShellApprovalPage(value: JsonElement?, card: ApprovalCardUi): Pair<LocalShellApprovalUi, String>? {
    if (card.toolName != "exec.shell") return null
    val (details, token) = privateApprovalPage(value, card) ?: return null
    val baseKeys = setOf("kind", "target", "environmentID", "workspaceID", "targetRevision", "command", "cwd",
        "timeoutSeconds", "maxOutputBytes", "environmentTransaction")
    val privateKeys = setOf("shellPrivateBytes", "shellPrivateSHA256", "stdinPresent", "envCount")
    val hasPrivate = details.keys == baseKeys + privateKeys
    if (!hasPrivate && details.keys != baseKeys) return null
    fun str(key: String): String? = (details[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
    fun primitive(key: String): JsonPrimitive? = (details[key] as? JsonPrimitive)?.takeUnless { it.isString }
    fun readable(value: String, limit: Int, allowNewline: Boolean): Boolean {
        if (value.isEmpty() || value.toByteArray(Charsets.UTF_8).size > limit) return false
        val badTypes = setOf(Character.CONTROL.toInt(), Character.FORMAT.toInt(), Character.LINE_SEPARATOR.toInt(),
            Character.PARAGRAPH_SEPARATOR.toInt(), Character.SURROGATE.toInt(), Character.UNASSIGNED.toInt())
        return value.codePoints().noneMatch { cp -> !(allowNewline && cp == 10) && Character.getType(cp) in badTypes }
    }
    if (str("kind") != "localShell" || str("target") != "localLinux") return null
    val environment = str("environmentID")?.takeIf { readable(it, 128, false) } ?: return null
    val workspace = str("workspaceID") ?: return null
    if (runCatching { java.util.UUID.fromString(workspace).toString() }.getOrNull() != workspace) return null
    val revision = primitive("targetRevision")?.longOrNull?.takeIf { it > 0 } ?: return null
    val command = str("command")?.takeIf { readable(it, 16384, true) && it.isNotBlank() } ?: return null
    val cwd = str("cwd")?.takeIf { readable(it, 1024, false) } ?: return null
    if (cwd != "." && (cwd.startsWith("/") || cwd.startsWith("~") || '\\' in cwd ||
            cwd.split('/').any { it.isEmpty() || it == "." || it == ".." })) return null
    val timeout = primitive("timeoutSeconds")?.doubleOrNull?.takeIf { it.isFinite() && it >= 0.05 && it <= 120.0 } ?: return null
    val maxOutput = primitive("maxOutputBytes")?.longOrNull?.takeIf { it in 1L..262144L }?.toInt() ?: return null
    val transaction = primitive("environmentTransaction")?.booleanOrNull ?: return null
    val privateBytes = if (hasPrivate) primitive("shellPrivateBytes")?.longOrNull
        ?.takeIf { it in 1..2_097_152 }?.toInt() ?: return null else null
    val privateSHA = if (hasPrivate) str("shellPrivateSHA256")
        ?.takeIf { it.matches(Regex("[0-9a-f]{64}")) } ?: return null else null
    val stdinPresent = if (hasPrivate) primitive("stdinPresent")?.booleanOrNull ?: return null else false
    val envCount = if (hasPrivate) primitive("envCount")?.longOrNull
        ?.takeIf { it in 0..32 }?.toInt() ?: return null else 0
    if (hasPrivate && !stdinPresent && envCount == 0) return null
    return LocalShellApprovalUi(environment, workspace, revision, command, cwd, timeout, maxOutput, transaction,
        privateBytes, privateSHA, stdinPresent, envCount) to (token ?: return null)
}

internal data class ShellPrivateChunk(val bytes: ByteArray, val nextOffset: Int?) {
    override fun toString() = "ShellPrivateChunk(redacted)"
}

internal fun privateShellChunk(value: JsonElement?, card: ApprovalCardUi,
    shell: LocalShellApprovalUi, expectedOffset: Int): ShellPrivateChunk? {
    val root = value as? JsonObject ?: return null
    if (root.keys != setOf("schema", "conversationID", "runID", "callID", "generation",
            "offset", "totalBytes", "sha256", "dataBase64", "nextOffset")) return null
    fun str(key: String) = (root[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
    fun num(key: String) = (root[key] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
    fun sameUUID(a: String?, b: String) = runCatching {
        java.util.UUID.fromString(a) == java.util.UUID.fromString(b)
    }.getOrDefault(false)
    val total = shell.shellPrivateBytes ?: return null
    if (str("schema") != "floe.shell-approval-chunk/1" ||
        !sameUUID(str("conversationID"), card.conversationId) || !sameUUID(str("runID"), card.runId) ||
        str("callID") != card.approvalId || str("generation") != card.requestGeneration ||
        num("offset") != expectedOffset.toLong() || num("totalBytes") != total.toLong() ||
        str("sha256") != shell.shellPrivateSHA256) return null
    val encoded = str("dataBase64")?.takeIf { it.length <= 32_768 } ?: return null
    val bytes = runCatching { java.util.Base64.getDecoder().decode(encoded) }.getOrNull() ?: return null
    if (bytes.isEmpty() || bytes.size > 24_576 || expectedOffset < 0 ||
        bytes.size > total - expectedOffset) { bytes.fill(0); return null }
    val end = expectedOffset + bytes.size
    val next = if (root["nextOffset"] is kotlinx.serialization.json.JsonNull) null
        else num("nextOffset")?.takeIf { it in 0..Int.MAX_VALUE }?.toInt() ?: run { bytes.fill(0); return null }
    if ((end == total && next != null) || (end < total && next != end)) {
        bytes.fill(0); return null
    }
    return ShellPrivateChunk(bytes, next)
}

internal fun privateShellPayload(bytes: ByteArray, shell: LocalShellApprovalUi): Pair<String?, Map<String, String>>? {
    val text = runCatching {
        Charsets.UTF_8.newDecoder().onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
            .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
            .decode(java.nio.ByteBuffer.wrap(bytes)).toString()
    }.getOrNull() ?: return null
    val root = runCatching { kotlinx.serialization.json.Json.parseToJsonElement(text) as? JsonObject }.getOrNull() ?: return null
    if (root.keys != setOf("stdin", "env")) return null
    val stdin = if (root["stdin"] is kotlinx.serialization.json.JsonNull) null else
        (root["stdin"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
    if ((stdin != null) != shell.stdinPresent || (stdin?.toByteArray(Charsets.UTF_8)?.size ?: 0) > 262_144) return null
    val raw = root["env"] as? JsonObject ?: return null
    if (raw.size != shell.envCount || raw.size > 32) return null
    var bytesTotal = 0L
    val env = linkedMapOf<String, String>()
    for ((key, value) in raw) {
        val string = (value as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
        if (!key.matches(Regex("[A-Za-z_][A-Za-z0-9_]{0,63}")) ||
            key.startsWith("PROOT_") || key.startsWith("FLOE_") ||
            key.startsWith("DYLD_") || key.startsWith("LD_") ||
            key in setOf("HOME", "TMPDIR", "PATH", "PYTHONHOME", "PYTHONPATH") ||
            '\u0000' in string || string.toByteArray(Charsets.UTF_8).size > 16_384) return null
        bytesTotal += key.toByteArray(Charsets.UTF_8).size + string.toByteArray(Charsets.UTF_8).size
        if (bytesTotal > 32_768) return null
        env[key] = string
    }
    return stdin to env
}

class ThreadProjectionBuilder internal constructor(
    private val conversationId: String,
    /** Read at build time so permission/TTS readiness never stays stale. */
    private val voiceAvailability: () -> Pair<Boolean, Boolean> = { false to false },
) {
    var session: ConversationSessionToken = ConversationSessionToken(conversationId, 0L)
    var taskTitle: String = ""
    var isTemporary: Boolean = false
    var temporaryIncarnationId: String? = null
    /**
     * The REAL durable identity an atomic Keep committed for THIS exact
     * conversation (the `temp.keep` receipt's `conversationID`, adopted
     * only from a committed/alreadyCommitted value carrier). Null until a
     * committed Keep is projected: the holder's promoted guard is fenced
     * on `promotedConversationId == conversationId && !isTemporary`, so a
     * bare success string can never acknowledge promotion.
     */
    var promotedConversationId: String? = null
    var conversationRevision: Revision? = null
    var earlierCursor: MessagePageCursorUi? = null
    var hasEarlierMessages: Boolean = false
    @Volatile var selectedRunId: String? = null
    val childDetails = mutableMapOf<String, ChildRunDetailUi>()
    /**
     * Durable next-input mode + presentation acknowledgement for THIS task
     * (⇄ ChatPreferenceStore preferredExecutionMode/lastPresentedPlanRevision).
     * Written by the host from its app-private durable preference record;
     * the builder only projects it. A plan presentation is acknowledged by
     * exact `planID:revision`; it grants no execution or tool permission.
     */
    var preferredExecutionModeRaw: String? = null
    var lastPresentedPlanRevision: String? = null
    var chatReasoning: ChatReasoningUi = ChatReasoningUi.FAST
    /** Current-round checklist summary from the session reply (never a
     * historical round presented as current; the UI also scopes by run). */
    private var checklistProjection: ChecklistUi? = null

    fun applyContinuityPreferences(modeRaw: String?, lastPresentedPlanRevision: String?) {
        preferredExecutionModeRaw = modeRaw
        this.lastPresentedPlanRevision = lastPresentedPlanRevision
    }

    fun applyChecklistProjection(checklist: ChecklistUi?) {
        checklistProjection = checklist
    }

    private var missing: Boolean = false
    private var hasLoaded: Boolean = false
    private val userMessages = LinkedHashMap<String, MessageUi>()
    private val assistantMessages = LinkedHashMap<String, MessageUi>()
    /** Trusted system-role lifecycle rows (never rendered as human speech). */
    private val systemMessages = LinkedHashMap<String, MessageUi>()
    /** THIS task's durable finite jobs (bounded, newest first). */
    private val backgroundJobs = LinkedHashMap<String, BackgroundJobUi>()
    private var backgroundJobsLoaded = false
    private var backgroundJobsLoading = false
    private var backgroundJobsErrorCode: String? = null
    private var backgroundJobsTruncated = false
    private var backgroundJobsActionErrorCode: String? = null
    private val runEvents = LinkedHashMap<String, MutableList<RunEventUi>>()
    private val runEventBytes = mutableMapOf<String, MutableMap<Int, Int>>()
    private val runRows = LinkedHashMap<String, RunRowUi>()
    private val staged = LinkedHashMap<String, StagedAttachmentUi>()
    private val pendingApprovalsByRun = LinkedHashMap<String, MutableList<ApprovalCardUi>>()
    private val pendingInputs = LinkedHashMap<String, PendingInputUi>()
    private var liveAssistant: String = ""
    private var liveReasoning: String = ""
    /**
     * Authoritative CURRENT streamed text from the last applied
     * `run.snapshot` (`answerText`/`reasoningText`). The native snapshot
     * carries the run service's own in-progress accumulation for the current
     * assistant step; durable `assistantText`/`reasoning` rows flush only at
     * segment boundaries. The overlay REPLACES (never appends to) the already
     * durable prefix of that same step — see [composeLiveTail] — so live
     * content becomes visible without double counting durable segments.
     * `null` means "no authoritative live text known" (cold/no live owner,
     * dropped-by-budget or a failed refresh): the durable tail stays as-is.
     */
    private var snapshotAnswerOverlay: String? = null
    private var snapshotReasoningOverlay: String? = null
    /**
     * Durable flush segments of the CURRENT live tail, in arrival order. They
     * are exact prefixes of the native in-progress text while a step streams,
     * so the authoritative overlay can replace exactly the already-durable
     * prefix of the step. Bounded: oldest segments are dropped first and the
     * overlay then only replaces what the retained window proves.
     */
    private data class LiveTextSegment(val sequence: Long, val text: String)
    private val liveAssistantSegments = ArrayDeque<LiveTextSegment>()
    private val liveReasoningSegments = ArrayDeque<LiveTextSegment>()
    private var assistantDroppedThrough = 0L
    private var reasoningDroppedThrough = 0L
    private var snapshotTextRevision: Long? = null
    private var snapshotAnswerBase: Long? = null
    private var snapshotAnswerThrough: Long? = null
    private var snapshotReasoningBase: Long? = null
    private var snapshotReasoningThrough: Long? = null
    private var liveSegmentChars: Int = 0

    /**
     * Paged live snapshot text (native `*ContinuationHandle`). The inline
     * `answerText`/`reasoningText` member is only a bounded prefix (8 KiB of
     * reasoning / 16 KiB of answer) whenever the native builder stages the
     * FULL current text behind an owned `chunk:v1:` handle. The
     * [SnapshotContinuation] below is the display-side assembly: the byte
     * offset already shown, the adopted handle and the exact step identity
     * (run + textRevision + [SnapshotContinuation.stepEpoch]). Reads go
     * through the EXISTING authorised `content.read` command and are fenced
     * against every adoption/reset/close; the inline prefix remains visible
     * when a page cannot be read, and completion is never inferred.
     */
    @Volatile
    private var answerContinuation: SnapshotContinuation? = null

    @Volatile
    private var reasoningContinuation: SnapshotContinuation? = null

    /**
     * Monotonic per-run step identity for continuation reads. A reset (new
     * step/revision with a different prefix, retry, close) increments it so
     * every in-flight reply from the previous step is rejected even when it
     * still carries the same run/handle/revision spelling.
     */
    private var continuationStepCounter: Long = 0L

    /**
     * The native live text is append-only inside one assistant step
     * (`ConversationRunService.streamedText/reasoningText` reset only at a
     * real step boundary/retry). The display therefore continues reading a
     * newer handle from the bytes already shown instead of restarting at 0.
     */
    private class SnapshotContinuation(
        val runID: String,
        val reasoning: Boolean,
        var revision: Long?,
        var handle: String?,
        var text: String,
        var bytesKnown: Int,
        var done: Boolean,
        var failed: Boolean,
        var truncated: Boolean,
        var failureCode: String?,
        var stepEpoch: Long,
        /** Native durable base sequence of THIS step; a changed base is a
         * real new step even when the first bytes repeat older words. */
        var baseSequence: Long?,
        /** The inline prefix of the newest applied page; used to prove a
         * same-step continuation after the full text grew beyond it. */
        var lastInlinePrefix: String,
    )

    /** Run that owns the live tail buffers currently displayed. */
    private var liveTailRunId: String? = null
    /** Run whose live tail reached its durable close boundary (never revived). */
    private var liveTailClosedFor: String? = null
    /** Bumped ONLY when a displayed live byte actually changed; lets the
     * timeline distinguish a real text tick from a repeated snapshot rebuild. */
    private var liveTextRevisionValue: Long = 0L
    /**
     * True only while a reasoning signal (a real delta or a page carrying
     * reasoning text) was observed AFTER the last non-reasoning boundary of
     * the same step. The activity footer uses this instead of inferring
     * "still updating" from the run state alone.
     */
    private var reasoningStepOpen: Boolean = false
    private var actionError: String? = null
    private data class RunReason(val state: String, val reason: String?, val sequence: Long)
    private val runReasons = LinkedHashMap<String, RunReason>()
    private val runStreamFailures = LinkedHashMap<String, String>()

    /** Display-only provenance: a read/pump error is never a run's stop reason. */
    private fun recordRunReason(
        runID: String, state: String, reason: String?, sequence: Long,
        preserveMissing: Boolean = false,
    ) {
        val previous = runReasons[runID]
        if (previous != null && sequence < previous.sequence) return
        // A retired owner's snapshot can omit checkpointReason. That absence
        // must not erase the reason already proven by its durable journal.
        if (preserveMissing && reason == null) return
        runReasons[runID] = RunReason(state, reason, sequence)
        while (runReasons.size > 512) {
            val old = runReasons.keys.firstOrNull { it != selectedRunId } ?: break
            runReasons.remove(old)
            runStreamFailures.remove(old)
        }
    }
    /**
     * D04 owned run-output cards per run, fed ONLY by the native owned
     * reader (the run's own durable toolResult records + verified
     * availability). Nothing here is inferred from model markdown, raw
     * paths or arbitrary artifact metadata. [runOutputActionStates] is a
     * RAM-only transient overlay (saving/saved/failed/cancelled) merged
     * into the cards on projection; it is never persisted and never
     * survives as a claim on reload.
     */
    private val runOutputsByRun = LinkedHashMap<String, MutableList<RunOutputCardUi>>()
    private val runOutputScanTruncatedByRun = LinkedHashMap<String, Boolean>()
    private val runOutputActionStates = LinkedHashMap<String, String>()
    private var policyApprovalMode: ApprovalModeUi = ApprovalModeUi.ASK
    /**
     * The REAL durable task-policy CAS pair (`taskPolicy.<uuid>` /
     * `updatedAt`), read ONLY from actual wire pages: the `conversation.get`
     * taskPolicy projection or the authoritative `run.snapshot`
     * `policyRevision`. Null means "no proven revision" — a policy update
     * then refuses instead of sending a fabricated version.
     */
    private var policyRevisionValue: Revision? = null
    /** Native raw vocabulary of the persisted row (never guessed). */
    private var policyRecoveryRaw: String? = null
    private var policyNotificationRaw: String? = null
    private var snapshotCounter = 0L

    /**
     * Host-projected composer model options. The host owns the REAL
     * provider/model join (enabled provider + configured secret + enabled
     * model row); the builder never infers usability from row presence.
     */
    var models: List<ModelOptionUi> = emptyList()
        private set

    /**
     * Honest "configure a provider/model" state. True only when the host
     * projection has no usable model; never a hard-coded false.
     */
    var needsProvider: Boolean = false
        private set

    /** Device-local frequent & recent usable model IDs (⇄ ComposerModelUsage). */
    var shortcutModelIds: List<String> = emptyList()
        private set

    /** Composer's currently selected/default model UUID (host-projected), used
     * for the pre-first-run context window ring and exact live-run routing. */
    var draftModelId: String? = null

    /** Exact model UUIDs proven for runs launched/retried in this session. */
    private val runModelIds = LinkedHashMap<String, String>()
    private val runProviderNames = LinkedHashMap<String, String?>()
    private val usageByRun = LinkedHashMap<String, ConversationWire.SnapshotUsageWire>()
    private val liveOwnerByRun = LinkedHashMap<String, Boolean>()
    private var latestRunId: String? = null

    /** True while a truncated-answer continuation for [runID] is in flight;
     * latches synchronously so a second tap/reopen cannot fork the same cut. */
    @Volatile var continuingAnswerRunId: String? = null

    internal fun noteRunModel(runID: String, modelID: String) {
        runModelIds[runID] = modelID
    }

    /** Per-run CAS revision (`run.<UPPER uuid>` / native durable state). */
    private val runRevisions = LinkedHashMap<String, Revision>()

    /** Per-approval CAS revision version (`requestedAt` wire date). */
    private val approvalVersions = LinkedHashMap<String, String>()

    /**
     * Per-run ABA fence for the transient approval projection: the newest
     * run sequence at which approval state for this run was observed from
     * an authoritative carrier (a `run.snapshot` page or a durable approval
     * record). A page older than this fence is a late pre-decision read:
     * its approval member — present or absent — must neither clear a newer
     * request nor resurrect a retired card. The value is the run's own
     * append-only sequence (`SnapshotPage.durableWatermark` / the durable
     * record's `sequence`); no wall clock and no invented state.
     */
    private val approvalFenceByRun = LinkedHashMap<String, Long>()
    private val approvalAbsenceFenceByRun = LinkedHashMap<String, Long>()
    private val approvalVersionByRunCall = LinkedHashMap<String, String>()
    private val retiredApprovalVersions = LinkedHashSet<String>()
    private fun approvalKey(runID: String, callID: String) = "$runID/$callID"

    private fun sameApprovalOwner(value: String?): Boolean {
        if (value.isNullOrBlank()) return false
        val actual = runCatching { java.util.UUID.fromString(value) }.getOrNull()
        val expected = runCatching { java.util.UUID.fromString(conversationId) }.getOrNull()
        return if (actual != null && expected != null) actual == expected else value == conversationId
    }

    private fun pruneApprovalFences() {
        while (retiredApprovalVersions.size > 4096) {
            retiredApprovalVersions.remove(retiredApprovalVersions.first())
        }
        while (approvalFenceByRun.size > 512) {
            val old = approvalFenceByRun.keys.firstOrNull {
                it != selectedRunId && pendingApprovalsByRun[it].isNullOrEmpty()
            } ?: break
            approvalFenceByRun.remove(old)
            approvalAbsenceFenceByRun.remove(old)
            approvalVersionByRunCall.keys.removeAll { it.startsWith("$old/") }
            retiredApprovalVersions.removeAll { it.startsWith("$old/") }
        }
    }

    private fun approvalFence(runID: String): Long = approvalFenceByRun[runID] ?: 0L

    private fun advanceApprovalFence(runID: String, observed: Long) {
        if (observed > approvalFence(runID)) approvalFenceByRun[runID] = observed
        pruneApprovalFences()
    }

    /**
     * Retires every projected pending-approval card of ONE run because a
     * fresh authoritative carrier proved the run has none. Display-only:
     * this never claims allow/deny, execution or success — the grant
     * authority stays with the native runtime. Other runs' cards and CAS
     * versions are untouched; a version entry drops only when no other run
     * still projects a card with the same call id.
     */
    private fun retirePendingApprovals(runID: String, watermark: Long) {
        approvalAbsenceFenceByRun[runID] = maxOf(
            approvalAbsenceFenceByRun[runID] ?: -1L, watermark)
        val cards = pendingApprovalsByRun.remove(runID).orEmpty()
        for (card in cards) {
            val key = approvalKey(runID, card.approvalId)
            approvalVersionByRunCall.remove(key)?.let { retiredApprovalVersions.add("$key/$it") }
            val stillProjectedElsewhere = pendingApprovalsByRun.values.any { list ->
                list.any { it.approvalId == card.approvalId }
            }
            if (!stillProjectedElsewhere) approvalVersions.remove(card.approvalId)
        }
    }

    /** Pending-input row CAS versions (`pendingInput.<uuid>` / updatedAt). */
    private val inputVersions = LinkedHashMap<String, String>()

    /**
     * Editor hydration state for one durable queue row, published ONLY by
     * the bounded `conversation.get.detail{kind:"pendingInput"}` chain on a
     * digest-verified complete assembly (Loading → Ready(text, native CAS
     * version) | Failed(code)). The full editable body NEVER exists before
     * Ready; a preview is display content, not editor content.
     */
    private val pendingInputBodies = LinkedHashMap<String, PendingInputBodyUi>()

    /**
     * Rows ABSENT from the most recent authoritative COMPLETE queue page.
     * A row is retired only after TWO consecutive complete pages proved its
     * absence: one late pre-change complete page (read before a newer row
     * was durable, settled after a newer page showed it) can mark it a
     * candidate but never deletes it, while the steady state (consumed /
     * cancelled rows leaving the native pending predicate) retires within
     * one extra refresh. Truncated pages never touch this set.
     */
    private val queueAbsentCandidates = LinkedHashSet<String>()

    /** One projected queue row, by durable id (editor-open validation). */
    fun pendingInputRow(inputID: String): PendingInputUi? = pendingInputs[inputID]

    /** The current editor hydration state for one queue row. */
    fun pendingInputBody(inputID: String): PendingInputBodyUi? = pendingInputBodies[inputID]

    /** Publish/clear one editor hydration state (bounded; stale rows drop). */
    internal fun setPendingInputBody(inputID: String, state: PendingInputBodyUi?) {
        if (state == null) {
            pendingInputBodies.remove(inputID)
            return
        }
        pendingInputBodies[inputID] = state
        while (pendingInputBodies.size > 32) {
            val drop = pendingInputBodies.keys.firstOrNull { it !in pendingInputs }
                ?: pendingInputBodies.keys.firstOrNull()
                ?: break
            pendingInputBodies.remove(drop)
        }
    }

    /**
     * Publishes ONE proven-complete durable body: the row's display slot
     * becomes the exact full text (never blank, never preview) and the
     * editor binding carries the native CAS version the read proved. A row
     * the projection has already retired (or whose projected version moved
     * past this read) is refused — the caller re-reads instead.
     */
    internal fun applyPendingInputBody(inputID: String, text: String, inputVersion: String): Boolean {
        val row = pendingInputs[inputID] ?: return false
        val version = inputVersions[inputID]
        if (version != null && version != inputVersion) return false
        pendingInputs[inputID] = row.copy(
            content = text,
            bodyState = PendingInputBodyStateUi.COMPLETE,
            inputVersion = inputVersion,
        )
        pendingInputBodies[inputID] = PendingInputBodyUi.Ready(text, inputVersion)
        return true
    }

    /**
     * The CAS version at which this row CURRENTLY has a proven complete
     * body, or null when no editable full text exists. `run.input.edit`
     * dispatch re-proves this against a FRESH snapshot before any envelope
     * leaves the App (an unread original is never overwritten by blank or
     * by a bounded preview).
     */
    internal fun provenBodyVersion(inputID: String): String? {
        val version = inputVersions[inputID]
        when (val body = pendingInputBodies[inputID]) {
            is PendingInputBodyUi.Ready ->
                if (version == null || version == body.inputVersion) return body.inputVersion
            is PendingInputBodyUi.Loading, is PendingInputBodyUi.Failed, null -> Unit
        }
        val row = pendingInputs[inputID]
            ?: return null
        return if (row.bodyState == PendingInputBodyStateUi.COMPLETE &&
            row.inputVersion != null &&
            (version == null || version == row.inputVersion)
        ) row.inputVersion else null
    }

    /**
     * Applies the retirement rule described on [queueAbsentCandidates].
     * `complete` is the native PROVEN completeness of this page's queue
     * window (`pendingInputsTruncated == false`); a trimmed/legacy page is
     * never retirement authority and keeps every unknown row.
     */
    private fun reconcileQueueAbsentRows(presentIDs: Set<String>, complete: Boolean) {
        if (!complete) return
        val absent = pendingInputs.keys.filterTo(LinkedHashSet()) { it !in presentIDs }
        val retire = absent.intersect(queueAbsentCandidates)
        queueAbsentCandidates.clear()
        queueAbsentCandidates.addAll(absent)
        if (retire.isEmpty()) return
        for (id in retire) {
            pendingInputs.remove(id)
            inputVersions.remove(id)
            pendingInputBodies.remove(id)
            queueAbsentCandidates.remove(id)
        }
    }

    /**
     * Merge one `conversation.get` page row into a known projection. That
     * lane carries NO body and NO CAS version, so an already proven body
     * (hydrated full text or native-complete content) and the tracked
     * version stay exactly as they are; only metadata refreshes.
     */
    private fun PendingInputUi.mergeSessionPage(incoming: PendingInputUi): PendingInputUi =
        copy(
            status = incoming.status,
            mode = incoming.mode,
            executionModeRaw = incoming.executionModeRaw,
            position = incoming.position,
            contentBytes = incoming.contentBytes ?: contentBytes,
            trustedSummary = incoming.trustedSummary ?: trustedSummary,
        )

    /**
     * Merge one `run.snapshot` wire row (typed `PendingInputWire`) into the
     * projection. Body precedence: a proven COMPLETE slot is NEVER replaced
     * by a bounded preview; the native `previewComplete` proof may promote
     * the slot to COMPLETE (short bodies travel whole); otherwise the fresh
     * preview replaces an unproven slot, and a same-version PREVIEW is kept
     * when this page carries no preview member. A version move resets the
     * slot to THIS page's truth (the old text described the previous row).
     */
    private fun PendingInputUi?.mergeSnapshotWire(
        input: ConversationWire.PendingInputWire,
        versionMoved: Boolean,
    ): PendingInputUi {
        val known = this
        val knownComplete = known != null && !versionMoved &&
            known.bodyState == PendingInputBodyStateUi.COMPLETE
        val incomingComplete = input.preview != null && input.previewComplete == true
        val (text, state) = when {
            knownComplete -> known!!.content to PendingInputBodyStateUi.COMPLETE
            incomingComplete -> input.preview!! to PendingInputBodyStateUi.COMPLETE
            input.preview != null -> input.preview to PendingInputBodyStateUi.PREVIEW
            known != null && !versionMoved &&
                known.bodyState == PendingInputBodyStateUi.PREVIEW ->
                known.content to PendingInputBodyStateUi.PREVIEW
            else -> "" to PendingInputBodyStateUi.NOT_READ
        }
        return PendingInputUi(
            id = input.id,
            content = text,
            status = input.status,
            mode = input.mode,
            executionModeRaw = input.executionModeRaw
                ?: known?.takeIf { !versionMoved }?.executionModeRaw
                ?: "agent",
            position = input.position,
            contentBytes = input.contentBytes
                ?: known?.takeIf { !versionMoved }?.contentBytes,
            bodyState = state,
            inputVersion = input.inputVersion,
            trustedSummary = if (versionMoved) null else known?.trustedSummary,
        )
    }

    /** Durable queue order revision (`pendingQueue.<uuid>` / queue digest). */
    var queueRevision: Revision? = null
        private set

    /** Durable child graph rows (real `child.list` page). */
    private var childRuns: List<ChildRunUi> = emptyList()

    /**
     * Additive `conversation.get` plan/goal projections (approved
     * goal-core-code-batch-20261021 read map). Decoded ONLY from real page
     * members: an absent member stays null (never a RAM reconstruction);
     * a TRIMMED page is honestly labelled by the availability members
     * below. Full criterion/step/evidence content travels the separate
     * bounded `conversation.get.detail` byte-exact read — never inferred
     * from these counts.
     */
    var plan: PlanUi? = null
        private set
    var goal: GoalUi? = null
        private set

    /** ROUNDS 2/3 `projected|trimmed|absent` availability (verbatim; null
     * = a legacy reply). Trimming is never conflated with absence. */
    var planAvailabilityRaw: String? = null
        private set
    var goalAvailabilityRaw: String? = null
        private set

    /**
     * Additive `conversation.get.workspace` projection (workspace-core
     * batch 2026-10-23): the REAL durable ownership binding of THIS thread,
     * decoded only from the native page member. An absent/null member is an
     * honest unbound (a temporary session never carries one, and a header
     * before its first durable launch has no ownership row) — never a
     * first-workspace guess or a RAM reconstruction.
     */
    internal var workspace: ConversationWire.WorkspaceBindingUi? = null
        private set

    internal fun bindFirstApprovalWorkspace(binding: ConversationWire.WorkspaceBindingUi): Boolean {
        if (isTemporary || workspace != null) return false
        workspace = binding
        return true
    }

    /** Per-run post-run review/continuation registry activity ("none"/
     * "active"/"stopping") read ONLY from an actual `run.snapshot` page.
     * A run the pages never mention has NO entry — never assumed. */
    private val goalReviewByRunValue = LinkedHashMap<String, String>()

    /** Host-composed localized manual-compaction status line (real reply
     * members only; cleared by a newer durable refresh). */
    var compactionStatus: String? = null
        private set

    /** Apply one settled `conversation.compact` reply (typed page members). */
    fun applyCompactionStatus(line: String?) {
        compactionStatus = line
    }

    fun runIds(): Set<String> = runRows.keys.toSet()

    /** Apply the host's real model projection (see [models] above). */
    internal fun applyModels(
        options: List<ModelOptionUi>,
        needsProvider: Boolean,
        shortcutModelIds: List<String> = emptyList(),
    ) {
        models = options
        this.needsProvider = needsProvider
        val usable = options.filter { it.isUsable }.map { it.modelId }.toSet()
        this.shortcutModelIds = shortcutModelIds.filter { it in usable }.take(4)
    }

    /** The tracked durable state name of a run (native vocabulary). */
    internal fun runStateName(runID: String): String? = runRows[runID]?.stateName

    /** The tracked CAS revision of a run, when a real producer supplied it. */
    internal fun runRevision(runID: String): Revision? = runRevisions[runID]

    /** The tracked `requestedAt` approval version for one live call. */
    @Synchronized internal fun approvalVersion(callID: String): String? = approvalVersions[callID]

    /** Only immutable, exact-run, generation-bound trusted presentations can
     * become a human decision. The current native snapshot does not yet carry
     * complete scope information, so such cards remain non-decidable. */
    @Synchronized internal fun approvalBinding(runID: String, callID: String): ApprovalCardUi? =
        pendingApprovalsByRun[runID]?.firstOrNull {
            it.approvalId == callID && it.identityVerified && it.approvalRevision != null &&
                approvalVersionByRunCall[approvalKey(runID, callID)] == it.approvalRevision
        }

    /** The tracked `inputVersion` of one durable pending-input row. */
    internal fun inputVersion(inputID: String): String? = inputVersions[inputID]

    internal fun applySession(reply: ConversationWire.SessionReply) {
        hasLoaded = true
        emptyRunsProven = reply.emptyRunsProven
        taskTitle = reply.title
        conversationRevision = reply.revision
        // The native snapshot orders runs NEWEST-FIRST (`started_at DESC, id`,
        // RuntimeFacadeConversations), so the FIRST row is the most recent
        // run. A fresh builder must select that newest run — the live or
        // retryable tail the user actually continues — never the oldest row
        // (the previous `lastOrNull()` pinned the OLDEST run, so a cold reopen
        // after a checkpoint rendered the stale round with no Continue). A
        // refresh keeps the current selection while that run still exists in
        // the page: no jump on reload, no clobber of an explicit selection,
        // and a run selected by applyPrepared survives while present.
        // N03: the page is a BOUNDED window (native SQL LIMIT 160), so page
        // absence is not deletion — a run this builder already carries
        // authoritatively (an exact recorded-run presentation applied its
        // `run.snapshot`) keeps its selection across refreshes instead of
        // silently jumping back to the newest row.
        val retainedSelection = selectedRunId
        if (retainedSelection == null ||
            (reply.runs.none { it.runID == retainedSelection } &&
                !runRows.containsKey(retainedSelection))
        ) {
            selectedRunId = reply.runs.firstOrNull()?.runID ?: retainedSelection
        }
        if (reply.runs.isNotEmpty()) {
            latestRunId = reply.runs.first().runID
        }
        for (run in reply.runs) {
            runRows[run.runID] = RunRowUi(
                id = run.runID,
                stateName = run.state,
                modelId = run.modelName,
                startedAtLabel = run.startedAt,
                conversationModeRaw = run.conversationModeRaw,
            )
            runProviderNames[run.runID] = run.providerName
            if (run.state.isNotBlank() && run.state != "unknown") {
                runRevisions[run.runID] =
                    Revision(ConversationWire.runResourceID(run.runID), run.state)
            }
        }
        for (input in reply.pendingInputs) {
            val known = pendingInputs[input.id]
            pendingInputs[input.id] = if (known == null) input else known.mergeSessionPage(input)
        }
        // Authoritative queue reconciliation (G04R2 repair): only a page
        // whose native builder PROVED completeness (`pendingInputsTruncated
        // == false`) may retire absent rows. A trimmed page, or a legacy
        // page without the member, keeps every known row — an unknown row
        // is never a gone row. See [reconcileQueueAbsentRows].
        reconcileQueueAbsentRows(
            presentIDs = reply.pendingInputs.map { it.id }.toSet(),
            complete = reply.pendingInputsTruncated == false,
        )
        reply.approvalMode?.let { policyApprovalMode = it }
        reply.policyRecoveryRaw?.let { policyRecoveryRaw = it }
        reply.policyNotificationRaw?.let { policyNotificationRaw = it }
        // The session reply proves a durable taskPolicy row exists when it
        // carries the row's `updatedAt`; adopt that exact CAS identity. A
        // reply without the member leaves the previous (possibly snapshot-
        // derived) revision untouched — never a synthesized one.
        if (reply.policyRevision != null) policyRevisionValue = reply.policyRevision
        // Plan/goal summaries: the CURRENT page is the whole truth for the
        // projection — an absent member is an absent surface (a trimmed page
        // under native page pressure reads the same way; the accept/confirm
        // producers then refuse rather than bind stale identities, and the
        // bounded conversation.get.detail read is the recovery path for a
        // TRIMMED page — the availability members record which it is).
        plan = reply.plan
        goal = reply.goal
        checklistProjection = reply.checklist
        planAvailabilityRaw = reply.planAvailabilityRaw
        goalAvailabilityRaw = reply.goalAvailabilityRaw
        // The CURRENT page is the whole truth (same rule as plan/goal): an
        // absent member clears the binding — a moved/deleted ownership row is
        // never shadow-projected from an older page.
        workspace = reply.workspace
    }

    /** Refresh result metadata without rewinding live rows, queue or CAS. */
    internal fun applyIntelligenceFromSession(reply: ConversationWire.SessionReply) {
        plan = reply.plan
        goal = reply.goal
        planAvailabilityRaw = reply.planAvailabilityRaw
        goalAvailabilityRaw = reply.goalAvailabilityRaw
    }

    /**
     * Applies the ACTUAL typed `run.snapshot` page (F7 typed carrier). This
     * is the authoritative CAS source: the durable run state/revision, the
     * live pending approval (`callID` + `requestedAt` version), the durable
     * pending-input rows with their `inputVersion`, and the queue-order
     * revision. Nothing here is synthesized: a missing member stays absent.
     */
    @Synchronized internal fun applySnapshot(page: ConversationWire.SnapshotPage) {
        runRows[page.runID] = (runRows[page.runID]
            ?: RunRowUi(page.runID, page.durableState, null, ""))
            .copy(
                stateName = page.durableState,
                conversationModeRaw = page.conversationModeRaw
                    ?: runRows[page.runID]?.conversationModeRaw,
            )
        runRevisions[page.runID] = page.revision
        liveOwnerByRun[page.runID] = page.liveOwner
        page.usage?.let { usageByRun[page.runID] = it }
        recordRunReason(page.runID, page.durableState, page.checkpointReason,
            page.durableWatermark, preserveMissing = true)
        val approval = page.pendingApproval
        if (page.isTerminal && page.durableWatermark >= approvalFence(page.runID)) {
            // A proven terminal run cannot accept a pending decision even
            // after its live owner retired. This does not claim an allow.
            retirePendingApprovals(page.runID, page.durableWatermark)
            advanceApprovalFence(page.runID, page.durableWatermark)
        } else if (approval != null && page.liveOwner && sameApprovalOwner(page.conversationID)) {
            // A page older than the newest observed approval state for this
            // run is a late pre-decision read: it must not resurrect a
            // retired card nor roll back a newer request.
            val key = approvalKey(page.runID, approval.callID)
            val incomingVersion = page.approvalRevision?.version
            val retired = incomingVersion != null && "$key/$incomingVersion" in retiredApprovalVersions
            if (page.durableWatermark >= approvalFence(page.runID) &&
                page.durableWatermark > (approvalAbsenceFenceByRun[page.runID] ?: -1L) && !retired
            ) {
                val cards = pendingApprovalsByRun.getOrPut(page.runID) { mutableListOf() }
                val generation = approval.generation?.let { raw ->
                    runCatching { java.util.UUID.fromString(raw) }.getOrNull()
                        ?.toString()?.takeIf { it == raw }
                }
                val revision = page.approvalRevision?.takeIf {
                    generation != null && it.resourceID == ConversationWire.approvalResourceID(approval.callID) &&
                        it.version == "generation:$generation"
                }?.version
                val presentation = approval.presentation?.takeIf {
                    it.status == "available" && it.generation == generation && it.tool == approval.tool &&
                        it.effect in setOf("readOnly", "internalState", "mutating") &&
                        it.requestedScope in setOf("local", "host", "hostPath") &&
                        it.grantScope == "singleUse" && it.workspaceVerified != null &&
                        it.descriptorIdentity?.matches(Regex("[0-9a-f]{64}")) == true &&
                        it.isSideEffecting != null && it.riskLabels != null
                }
                // Only complete, generation-bound action details can make
                // an approval ready for an explicit user decision.
                val details = presentation?.actionDetails
                val action = details?.get("action")?.let { (it as? JsonPrimitive)?.takeIf { v -> v.isString }?.content }
                val packageName = details?.get("packageName")?.let { (it as? JsonPrimitive)?.takeIf { v -> v.isString }?.content }
                val validPackage = packageName != null && packageName.toByteArray(Charsets.UTF_8).size <= 180 &&
                    packageName.matches(Regex("[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+"))
                val completeAction = when (action) {
                    "back", "home" -> details?.keys == setOf("action")
                    "launch" -> details?.keys == setOf("action", "packageName") && validPackage
                    else -> false
                }
                val deviceReady = revision != null && presentation != null && approval.tool == "device.act" &&
                    presentation.detailStatus == "available" && completeAction && presentation.requestedScope == "local" &&
                    presentation.workspaceVerified == false &&
                    !(presentation.effect == "readOnly" && presentation.isSideEffecting == true)
                val fileDetails = if (WORKSPACE_APPROVAL_CHANNEL_READY && revision != null && presentation != null &&
                    presentation.workspaceVerified == true && presentation.detailStatus == "available" &&
                    presentation.requestedScope == "local" && presentation.effect == "mutating" &&
                    presentation.isSideEffecting == true && presentation.riskLabels?.contains("writesFiles") == true
                ) workspaceApprovalDetails(approval.tool, details) else null
                val linuxStartReady = revision != null && presentation != null &&
                    approval.tool == "environment.startLinux" && presentation.detailStatus == "available" &&
                    presentation.requestedScope == "local" && presentation.workspaceVerified == false &&
                    presentation.effect == "mutating" && presentation.isSideEffecting == true &&
                    action == "startLocalLinux" && details?.keys == setOf("action")
                val allowReady = deviceReady || linuxStartReady || fileDetails != null
                // Every field comes from THIS snapshot. In particular, never
                // carry an old unversioned event's tool, path or scope here.
                val card = ApprovalCardUi(
                            approvalId = approval.callID,
                            runId = page.runID,
                            conversationId = conversationId,
                            workspaceId = fileDetails?.workspaceId,
                            toolName = approval.tool,
                            target = ApprovalTargetUi.Local,
                            scopeDescription = "",
                            reason = approval.reason,
                            riskLabels = presentation?.riskLabels?.toSet() ?: emptySet(),
                            isSideEffecting = presentation?.isSideEffecting ?: true,
                            requestedAtLabel = approval.requestedAt,
                            evidenceLines = emptyList(),
                            requestGeneration = generation,
                            approvalRevision = revision,
                            descriptorIdentity = presentation?.descriptorIdentity,
                            requestedScope = presentation?.requestedScope,
                            workspaceVerified = fileDetails != null,
                            actionKind = action.takeIf { deviceReady || linuxStartReady },
                            actionPackage = packageName.takeIf { deviceReady },
                            workspaceAction = fileDetails,
                            identityVerified = revision != null && presentation != null,
                            scopeVerified = allowReady,
                        )
                val previousVersion = approvalVersionByRunCall[key]
                if (previousVersion != null && previousVersion != revision) {
                    retiredApprovalVersions.add("$key/$previousVersion")
                }
                // The live snapshot has one pending approval for this run;
                // cards for older calls must not survive a changed gate.
                val oldCallIDs = cards.map { it.approvalId }.toSet()
                for (old in cards) {
                    if (old.approvalId != approval.callID) {
                        val oldKey = approvalKey(page.runID, old.approvalId)
                        approvalVersionByRunCall.remove(oldKey)?.let { retiredApprovalVersions.add("$oldKey/$it") }
                    }
                }
                cards.clear()
                cards.add(card)
                for (oldID in oldCallIDs) {
                    if (oldID != approval.callID && pendingApprovalsByRun.values.none { list -> list.any { it.approvalId == oldID } }) {
                        approvalVersions.remove(oldID)
                    }
                }
                approvalVersionByRunCall.remove(key)
                revision?.let {
                    approvalVersions[approval.callID] = it
                    approvalVersionByRunCall[key] = it
                }
                if (revision == null && pendingApprovalsByRun.none { (run, list) ->
                        run != page.runID && list.any { it.approvalId == approval.callID }
                    }) approvalVersions.remove(approval.callID)
                advanceApprovalFence(page.runID, page.durableWatermark)
            }
        } else if (page.liveOwner) {
            // The live owner reporting NO pending approval is authoritative
            // absence: the native builder emits this member for every owned
            // run and never budget-drops it (RuntimeFacadeRunEvents). Without
            // a live owner the page writes an explicit null that means
            // "unknowable", never "none" — that absence is NOT authoritative
            // and must not clear anything. A page older than the fence is a
            // pre-request read: it predates a later durable request and must
            // not clear it either.
            if (page.durableWatermark >= approvalFence(page.runID)) {
                retirePendingApprovals(page.runID, page.durableWatermark)
                advanceApprovalFence(page.runID, page.durableWatermark)
            }
        }
        for (input in page.pendingInputs) {
            val previousVersion = inputVersions[input.id]
            inputVersions[input.id] = input.inputVersion
            val known = pendingInputs[input.id]
            val versionMoved = (previousVersion != null && previousVersion != input.inputVersion) ||
                (known?.inputVersion != null && known.inputVersion != input.inputVersion)
            if (versionMoved) {
                // The CAS version moved: any previously read full body or
                // preview described the OLD row content and must never keep
                // the editor bound to it. The slot rebuilds from THIS page.
                pendingInputBodies.remove(input.id)
            }
            pendingInputs[input.id] = known.mergeSnapshotWire(input, versionMoved)
        }
        // Snapshot-side retirement: the native builder reports the REAL
        // truncation of this page's queue window. Completeness here is
        // authoritative for the pending predicate (queued/promoting/
        // steerPending); absent pending rows on TWO consecutive complete
        // pages are retired from the projection (display only — the durable
        // store stays the sole content authority).
        reconcileQueueAbsentRows(
            presentIDs = page.pendingInputs.map { it.id }.toSet(),
            complete = page.pendingInputsTruncated == false,
        )
        page.queueRevision?.let { queueRevision = it }
        // The snapshot is the authoritative CAS source for the live task
        // policy (the native builder computes `policyRevision` from the
        // persisted row itself). Adopt it whenever it proves a revision.
        page.policyRevision?.let { policyRevisionValue = it }
        // ROUNDS 2/3: the REAL goal-review registry activity for THIS run.
        // A page carrying the member records it; a page WITHOUT the member
        // (legacy) records nothing — the App never assumes active or settled.
        page.goalReviewRaw?.let { goalReviewByRunValue[page.runID] = it }
    }

    internal fun applyMessagePage(page: ConversationWire.MessagePage, earlier: Boolean) {
        for (message in page.rows) {
            when (message.role) {
                MessageRoleUi.USER -> userMessages[message.id] = message
                MessageRoleUi.ASSISTANT -> assistantMessages[message.id] = message
                MessageRoleUi.SYSTEM -> systemMessages[message.id] = message
                else -> Unit
            }
        }
    }

    /**
     * Replace the loaded message window with one bounded native window
     * around a search hit. The window is the CURRENT truth for the thread
     * body; run events and the live tail remain untouched. Used only by the
     * explicit find-reveal path, never by ordinary paging (which appends).
     */
    internal fun applyMessageWindow(page: ConversationWire.MessagePage) {
        userMessages.clear()
        assistantMessages.clear()
        systemMessages.clear()
        applyMessagePage(page, earlier = false)
        earlierCursor = page.earlierCursor
        hasEarlierMessages = page.hasEarlier
    }

    /**
     * Appends one verified `content.read` chunk to the SAME message row.
     * Only an oversize row that arrived with a handle can reach this; the
     * row's text grows in exact chunk order and the row identity/role/run is
     * never rewritten.
     */
    internal fun appendMessageContent(messageID: String, chunk: String) {
        if (chunk.isEmpty()) return
        userMessages[messageID]?.let {
            userMessages[messageID] = it.copy(text = it.text + chunk)
        }
        assistantMessages[messageID]?.let {
            assistantMessages[messageID] = it.copy(text = it.text + chunk)
        }
    }

    internal fun applyPrepared(prepared: ConversationWire.Prepared) {
        // A new run owns a fresh live tail: the previous run's buffers must
        // never leak into it.
        resetLiveTail(prepared.runID)
        runRows[prepared.runID] = RunRowUi(
            id = prepared.runID,
            stateName = "prepared",
            modelId = null,
            startedAtLabel = "",
        )
        latestRunId = prepared.runID
        selectedRunId = prepared.runID
    }

    /** Drop every live-tail buffer/overlay and bind the tail to [runID]. */
    private fun resetLiveTail(runID: String?) {
        liveAssistant = ""
        liveReasoning = ""
        snapshotAnswerOverlay = null
        snapshotReasoningOverlay = null
        snapshotTextRevision = null
        snapshotAnswerBase = null
        snapshotAnswerThrough = null
        snapshotReasoningBase = null
        snapshotReasoningThrough = null
        assistantDroppedThrough = 0L
        reasoningDroppedThrough = 0L
        liveAssistantSegments.clear()
        liveReasoningSegments.clear()
        liveSegmentChars = 0
        answerContinuation = null
        reasoningContinuation = null
        continuationStepCounter += 1L
        reasoningStepOpen = false
        liveTailRunId = runID
        liveTailClosedFor = null
    }

    /**
     * Projects ONE durable `RunEventRecord` from the ORIGINAL engine
     * vocabulary (FloeModels/AgentThread.swift Kind):
     * `assistantText`/`reasoning{text}`/`toolRequest`/`toolResult`/
     * `terminal{stopReason}`/`file`/`approval{tool,callID,scope,reason}` or
     * `approval{tool,callID,outcome}`/`error`/`usage`/`checkpoint`/
     * `status{state,reason}`/`autoApproved`/`notice`.
     *
     * `status` carries the run-state transitions (including the terminal
     * status appended for failed/checkpointed runs); `terminal` is only the
     * successful provider-completion close. Both update the durable run state
     * and its CAS revision version — never an invented `stateChanged`.
     */
    @Synchronized fun applyRunEvent(frame: HostRunEventFrame) {
        val kind = frame.kind
        val payload = frame.payload
        when (kind) {
            "assistantText" -> {
                val text = payload?.string("text")
                if (text != null) {
                    if (!liveTailAccepts(frame.runID)) return
                    if (liveAssistantSegments.lastOrNull()?.sequence?.let { it >= frame.sequence } == true) return
                    liveAssistant += text
                    recordLiveSegment(text, frame.sequence, reasoning = false)
                    // Visible answer bytes are the real end of this step's
                    // reasoning; a later reasoning delta reopens it.
                    reasoningStepOpen = false
                }
            }
            "reasoning" -> {
                // Native reasoning payload is {"text"}.
                val text = payload?.string("text") ?: payload?.string("excerpt")
                if (text != null) {
                    if (!liveTailAccepts(frame.runID)) return
                    if (liveReasoningSegments.lastOrNull()?.sequence?.let { it >= frame.sequence } == true) return
                    liveReasoning += text
                    recordLiveSegment(text, frame.sequence, reasoning = true)
                    reasoningStepOpen = true
                }
            }
            "terminal" -> {
                val runID = frame.runID
                if (runID == liveTailRunId || runID == selectedRunId) reasoningStepOpen = false
                if (frame.sequence >= approvalFence(runID)) {
                    retirePendingApprovals(runID, frame.sequence)
                    advanceApprovalFence(runID, frame.sequence)
                }
                val current = runRows[runID]
                // The provider-completion close; the durable state transition
                // (completed) arrives through `status`/the snapshot. Keep a
                // real non-terminal state if the status has not landed yet.
                val next = current?.takeIf { it.stateName in ACTIVE_STATES }
                    ?: (current ?: RunRowUi(runID, "completed", null, ""))
                runRows[runID] = next
                if (current == null) {
                    runRevisions[runID] =
                        Revision(ConversationWire.runResourceID(runID), "completed")
                }
            }
            "status" -> {
                val state = payload?.string("state")
                if (state != null) {
                    if (state != "streamingModel" &&
                        (frame.runID == liveTailRunId || frame.runID == selectedRunId)
                    ) {
                        reasoningStepOpen = false
                    }
                    runRows[frame.runID] = (runRows[frame.runID]
                        ?: RunRowUi(frame.runID, state, null, ""))
                        .copy(stateName = state)
                    runRevisions[frame.runID] =
                        Revision(ConversationWire.runResourceID(frame.runID), state)
                    if (state in TERMINAL_STATES && frame.sequence >= approvalFence(frame.runID)) {
                        retirePendingApprovals(frame.runID, frame.sequence)
                        advanceApprovalFence(frame.runID, frame.sequence)
                    }
                }
            }
            "toolRequest", "toolResult", "autoApproved", "planChanged", "goalChanged" -> {
                // A tool/plan boundary closes the visible reasoning step; a
                // later real reasoning delta reopens it with actual bytes.
                if (frame.runID == liveTailRunId || frame.runID == selectedRunId) {
                    reasoningStepOpen = false
                }
            }
            "approval" -> {
                if (frame.runID == liveTailRunId || frame.runID == selectedRunId) {
                    reasoningStepOpen = false
                }
                // Historical approval events have no generation and cannot
                // establish scope or retire a newer card. The host schedules
                // an authoritative run.snapshot after this hint instead.
            }
            "userInputConsumed" -> {
                // Historical/forward-compatible vocabulary: the durable queue
                // row status is authoritative (snapshot `pendingInputs`).
                val inputID = payload?.string("inputID")
                if (inputID != null) {
                    pendingInputs[inputID] = pendingInputs[inputID]?.copy(
                        status = PendingInputStatusUi.CONSUMED) ?: return
                }
            }
            "stateChanged" -> {
                val state = payload?.string("state")
                if (state != null) {
                    runRows[frame.runID] = (runRows[frame.runID]
                        ?: RunRowUi(frame.runID, state, null, ""))
                        .copy(stateName = state)
                    runRevisions[frame.runID] =
                        Revision(ConversationWire.runResourceID(frame.runID), state)
                }
            }
            else -> Unit
        }
        recordRunEvent(frame)
    }

    private val historicalEarlier = mutableMapOf<String, Int?>()

    /** Journal replay is display-only: never replay state/CAS/approval or live-tail effects. */
    internal fun applyRecordedEvents(runID: String, frames: List<HostRunEventFrame>, hasEarlier: Boolean, browsingEarlier: Boolean = false) {
        frames.forEach { recordRunEvent(it, trim = false) }
        val list = runEvents[runID] ?: return
        // Keep the window the user is browsing; older-page requests must progress.
        list.sortBy { it.sequence }
        val evictedEarlier = trimRunEvents(runID, browsingEarlier)
        historicalEarlier[runID] = if (hasEarlier || evictedEarlier) list.firstOrNull()?.sequence else null
    }

    private fun trimRunEvents(runID: String, browsingEarlier: Boolean): Boolean {
        val list = runEvents[runID] ?: return false
        val sizes = runEventBytes.getOrPut(runID) { mutableMapOf() }
        var bytes = list.sumOf { (sizes[it.sequence] ?: RecordedRunHistory.maximumPayloadBytes).toLong() }
        var evictedEarlier = false
        while (list.size > 1 && (list.size > 512 || bytes > RecordedRunHistory.maximumPayloadBytes)) {
            val removed = list.removeAt(if (browsingEarlier) list.lastIndex else 0)
            bytes -= sizes.remove(removed.sequence) ?: RecordedRunHistory.maximumPayloadBytes
            if (!browsingEarlier) evictedEarlier = true
        }
        return evictedEarlier
    }

    private fun recordRunEvent(frame: HostRunEventFrame, trim: Boolean = true) {
        val kind = frame.kind
        val payload = frame.payload
        if (kind == "status" || kind == "stateChanged") {
            payload?.string("state")?.let { state ->
                recordRunReason(frame.runID, state, payload.string("reason"), frame.sequence)
            }
        }
        val list = runEvents.getOrPut(frame.runID) { mutableListOf() }
        if (list.any { it.sequence.toLong() == frame.sequence }) return
        runEventBytes.getOrPut(frame.runID) { mutableMapOf() }[frame.sequence.toInt()] = frame.bytes.coerceAtLeast(1)
        run {
            list.add(
                RunEventUi(
                    id = "${frame.runID}:${frame.sequence}",
                    runId = frame.runID,
                    sequence = frame.sequence.toInt(),
                    kind = when (kind) {
                        "assistantText" -> RunEventKindUi.ASSISTANT_TEXT
                        "reasoning" -> RunEventKindUi.REASONING
                        "terminal" -> RunEventKindUi.TERMINAL
                        "approval" -> RunEventKindUi.APPROVAL
                        "approvalRequested", "approvalResolved" -> RunEventKindUi.APPROVAL
                        "status", "stateChanged" -> RunEventKindUi.STATUS
                        "toolRequest" -> RunEventKindUi.TOOL_REQUEST
                        "toolResult" -> RunEventKindUi.TOOL_RESULT
                        "usage" -> RunEventKindUi.USAGE
                        "file" -> RunEventKindUi.FILE
                        "checkpoint" -> RunEventKindUi.CHECKPOINT
                        "childRunChanged" -> RunEventKindUi.STATUS
                        "userInputConsumed" -> RunEventKindUi.STATUS
                        "autoApproved" -> RunEventKindUi.AUTO_APPROVED
                        "notice" -> RunEventKindUi.NOTICE
                        "error" -> RunEventKindUi.ERROR
                        else -> RunEventKindUi.NOTICE
                    },
                    timeLabel = "",
                    stateName = payload?.string("state"),
                    statusReason = payload?.string("reason"),
                    message = payload?.string("message"),
                    assistantText = payload?.string("text"),
                    reasoningExcerpt = payload?.string("text") ?: payload?.string("excerpt"),
                    stopReason = payload?.string("stopReason"),
                    tool = ConversationWire.decodeToolEvent(kind, payload),
                ),
            )
        }
        if (trim && trimRunEvents(frame.runID, browsingEarlier = false))
            historicalEarlier[frame.runID] = list.firstOrNull()?.sequence
    }

    fun stageAttachment(stagedAttachment: StagedAttachmentUi) {
        staged[stagedAttachment.id] = stagedAttachment
    }

    fun unstageAttachment(attachmentId: String) {
        staged.remove(attachmentId)
    }

    fun markMissing(reason: String) {
        missing = true
        actionError = reason
    }

    fun actionError(reason: String) {
        actionError = reason
    }

    /** A later real acceptance supersedes a stale error banner. */
    fun clearActionError() {
        actionError = null
    }

    /**
     * Clears the live display buffers once the durable close boundary has
     * been reached; the committed message rows are the authority from then on.
     * The closed run is remembered so a LATE authoritative snapshot (a read
     * that raced the terminal) can never resurrect the retired tail.
     */
    internal fun clearLiveBuffers() {
        liveAssistant = ""
        liveReasoning = ""
        snapshotAnswerOverlay = null
        snapshotReasoningOverlay = null
        snapshotTextRevision = null
        snapshotAnswerBase = null
        snapshotAnswerThrough = null
        snapshotReasoningBase = null
        snapshotReasoningThrough = null
        assistantDroppedThrough = 0L
        reasoningDroppedThrough = 0L
        liveAssistantSegments.clear()
        liveReasoningSegments.clear()
        liveSegmentChars = 0
        answerContinuation = null
        reasoningContinuation = null
        continuationStepCounter += 1L
        reasoningStepOpen = false
        liveTailClosedFor = liveTailRunId
    }

    /**
     * Closes the live tail of [runID] at its durable close boundary. A
     * terminal callback for ANOTHER run (a late old-run terminal while a newer
     * run is selected) must never clear or close the selected run's tail, so
     * this is a no-op unless [runID] is the current selection.
     */
    internal fun closeLiveTail(runID: String): Boolean {
        if (selectedRunId != runID) return false
        clearLiveBuffers()
        liveTailClosedFor = runID
        return true
    }

    /**
     * Re-arms a NEW stream incarnation of the SAME durable run after a REAL
     * accepted `run.retry`. This is the only path that may lift the terminal
     * close boundary: retrying the same run id keeps its durable messages,
     * CAS revision and checkpoint, and only the presentation tail is rebound.
     * Stale/failed retries, cold reads, live hints and late snapshots must
     * never call this.
     */
    internal fun rearmLiveTailForRetry(runID: String): Boolean {
        if (selectedRunId != runID) return false
        val closedHere = liveTailClosedFor == runID
        val retryableState = runRows[runID]?.stateName in RETRYABLE_STATES
        if (!closedHere && !retryableState) return false
        resetLiveTail(runID)
        // This method is admitted only after native run.retry acceptance.
        // A previous subscription's error cannot describe the new stream.
        runStreamFailures.remove(runID)
        return true
    }

    /**
     * Applies the authoritative current answer/reasoning text of one typed
     * `run.snapshot` page by REPLACEMENT of the already-durable prefix of the
     * same streaming step (see [composeLiveTail]).
     *
     * Honesty rules (never relaxed):
     * * Only the SELECTED run's tail is touched; a snapshot for another run is
     *   canonical for its revisions only.
     * * A terminal page or a run whose durable close boundary was observed is
     *   refused — committed durable messages are the terminal authority and a
     *   late snapshot must not revive the old tail.
     * * `liveOwner = false` (cold history / no live service) or a missing
     *   text member leaves the durable tail untouched: absence is unknown,
     *   never an empty answer.
     * * `answerContinuationHandle != null` means the inline text is a bounded
     *   PREFIX of the current step. The prefix is displayed immediately and
     *   the exact FULL text is paged through the existing authorised
     *   `content.read` channel by [snapshotContinuationPlan]. A page that
     *   cannot be read is an explicit PARTIAL record — never "complete".
     */
    internal fun applySnapshotLiveText(page: ConversationWire.SnapshotPage) {
        if (page.runID != selectedRunId) return
        if (page.isTerminal) return
        if (liveTailClosedFor == page.runID) return
        if (!page.liveOwner) return
        val durableState = runRows[page.runID]?.stateName ?: page.durableState
        if (durableState in TERMINAL_STATES) return
        val answer = page.answerText
        val reasoning = page.reasoningText
        // Only the native `chunk:v1:<32 hex>` shape is a readable handle.
        // A malformed/unknown member is honest absence, never a read target.
        val answerHandle = page.answerContinuationHandle
            ?.takeIf { CONTINUATION_HANDLE.matches(it) }
        val reasoningHandle = page.reasoningContinuationHandle
            ?.takeIf { CONTINUATION_HANDLE.matches(it) }
        if (answer == null && reasoning == null &&
            answerHandle == null && reasoningHandle == null
        ) return
        val revision = page.textRevision
        val previousRevision = snapshotTextRevision
        if (previousRevision != null && (revision == null || revision < previousRevision)) return
        liveTailRunId = page.runID
        revision?.let { snapshotTextRevision = it }
        var textChanged = false
        if (answer != null || answerHandle != null) {
            textChanged = adoptSnapshotContinuation(
                reasoning = false,
                runID = page.runID,
                text = answer,
                handle = answerHandle,
                revision = revision,
                baseSequence = page.answerBaseSequence,
            ) || textChanged
            snapshotAnswerBase = page.answerBaseSequence
            snapshotAnswerThrough = page.answerDurableSequence
        }
        // Absence is unknown, not an empty stream or a new step.
        if (reasoning != null || reasoningHandle != null) {
            textChanged = adoptSnapshotContinuation(
                reasoning = true,
                runID = page.runID,
                text = reasoning,
                handle = reasoningHandle,
                revision = revision,
                baseSequence = page.reasoningBaseSequence,
            ) || textChanged
            snapshotReasoningBase = page.reasoningBaseSequence
            snapshotReasoningThrough = page.reasoningDurableSequence
            if (durableState == "streamingModel" && !reasoning.isNullOrEmpty()) {
                reasoningStepOpen = true
            }
        }
        if (answer != null && reasoning == null && reasoningHandle == null) {
            // Visible answer bytes are the real end of this step's reasoning;
            // a later reasoning delta re-opens it.
            reasoningStepOpen = false
        }
        if (textChanged) bumpLiveTextRevision()
    }

    /**
     * One bounded read step for an adopted snapshot continuation. The host
     * issues it through the EXISTING `content.read` command; all identity
     * (run, handle, revision, stepEpoch, byte offset) is carried here so a
     * late/foreign/closed reply can never append to another tail.
     */
    internal data class SnapshotContinuationPlan(
        val runID: String,
        val handle: String,
        val revision: Long?,
        val offset: Int,
        val maxBytes: Int,
        val reasoning: Boolean,
        val stepEpoch: Long,
    )

    /** The next read step for [reasoning], or null when the current text is
     * inline-complete/terminal/closed/already failed/truncated. */
    internal fun snapshotContinuationPlan(reasoning: Boolean): SnapshotContinuationPlan? {
        val current = (if (reasoning) reasoningContinuation else answerContinuation)
            ?: return null
        if (current.runID != selectedRunId) return null
        if (liveTailClosedFor == current.runID) return null
        if (runRows[current.runID]?.stateName in TERMINAL_STATES) return null
        if (current.done || current.failed || current.truncated) return null
        if (current.bytesKnown >= MAXIMUM_SNAPSHOT_TEXT_BYTES) {
            current.truncated = true
            setSnapshotOverlay(reasoning, current.text)
            bumpLiveTextRevision()
            return null
        }
        val handle = current.handle ?: return null
        return SnapshotContinuationPlan(
            runID = current.runID,
            handle = handle,
            revision = current.revision,
            offset = current.bytesKnown,
            maxBytes = minOf(
                MAXIMUM_SNAPSHOT_READ_CHUNK_BYTES,
                MAXIMUM_SNAPSHOT_TEXT_BYTES - current.bytesKnown,
            ),
            reasoning = reasoning,
            stepEpoch = current.stepEpoch,
        )
    }

    /**
     * Appends one verified `content.read` slice. Accepted only for the EXACT
     * adopted step and the EXACT expected byte offset; a gap, a shrinking
     * handle, a foreign step or an offset mismatch marks the record PARTIAL
     * and publishes nothing invented. Returns true when display state changed
     * (the caller republishes the holder snapshot).
     */
    internal fun applySnapshotContinuationChunk(
        plan: SnapshotContinuationPlan,
        chunk: String,
        done: Boolean,
        nextOffset: Int?,
        totalBytes: Int?,
    ): Boolean {
        val current = (if (plan.reasoning) reasoningContinuation else answerContinuation)
            ?: return false
        if (current.runID != plan.runID || current.reasoning != plan.reasoning) return false
        if (current.stepEpoch != plan.stepEpoch) return false
        if (current.done || current.failed || current.truncated) return false
        if (current.bytesKnown != plan.offset) return false
        val chunkBytes = utf8Length(chunk)
        val expected = current.bytesKnown + chunkBytes
        if (totalBytes != null && totalBytes < expected) {
            current.failed = true
            current.failureCode = "contentShrank"
            setSnapshotOverlay(plan.reasoning, current.text)
            bumpLiveTextRevision()
            return true
        }
        if (chunk.isEmpty() && !done) return false
        if (nextOffset == null && !done) return false
        if (nextOffset != null && nextOffset != expected) {
            current.failed = true
            current.failureCode = "contentGap"
            setSnapshotOverlay(plan.reasoning, current.text)
            bumpLiveTextRevision()
            return true
        }
        if (expected > MAXIMUM_SNAPSHOT_TEXT_BYTES) {
            current.truncated = true
            current.failed = true
            current.failureCode = "contentTruncated"
            setSnapshotOverlay(plan.reasoning, current.text)
            bumpLiveTextRevision()
            return true
        }
        current.text = current.text + chunk
        current.bytesKnown = expected
        // `done` proves THIS handle is exhausted. If a newer handle was
        // adopted while this read was in flight, the step may have grown:
        // the caller continues at the new handle's same byte offset instead
        // of claiming the live text complete.
        if (done) current.done = current.handle == plan.handle
        setSnapshotOverlay(plan.reasoning, current.text)
        bumpLiveTextRevision()
        return true
    }

    /** A typed refusal/read failure for the adopted continuation: keep the
     * honest prefix, mark the record partial and stop paging THIS revision.
     * A genuinely newer revision may clear the failure and retry. */
    internal fun markSnapshotContinuationUnavailable(
        plan: SnapshotContinuationPlan,
        code: String,
    ): Boolean {
        val current = (if (plan.reasoning) reasoningContinuation else answerContinuation)
            ?: return false
        if (current.runID != plan.runID || current.stepEpoch != plan.stepEpoch) return false
        // A newer page may already have adopted a newer handle/revision while
        // this old read was in flight; its failure cannot poison that handle.
        if (current.handle != plan.handle || current.revision != plan.revision) return false
        if (current.done || current.failed) return false
        current.failed = true
        current.failureCode = code
        setSnapshotOverlay(plan.reasoning, current.text)
        bumpLiveTextRevision()
        return true
    }

    private fun continuationFor(reasoning: Boolean): SnapshotContinuation? =
        if (reasoning) reasoningContinuation else answerContinuation

    private fun setContinuation(reasoning: Boolean, value: SnapshotContinuation?) {
        if (reasoning) reasoningContinuation = value else answerContinuation = value
    }

    private fun snapshotOverlay(reasoning: Boolean): String? =
        if (reasoning) snapshotReasoningOverlay else snapshotAnswerOverlay

    private fun setSnapshotOverlay(reasoning: Boolean, text: String) {
        if (reasoning) snapshotReasoningOverlay = text else snapshotAnswerOverlay = text
    }

    /**
     * Adopt one page's inline text/handle into the selected run's step.
     * The same-step test compares the inline prefix with the already shown
     * bytes (native live text is append-only inside one assistant step and
     * resets on a real new step/retry). On a reset the old text/stepEpoch is
     * replaced atomically, so every in-flight reply of the previous step is
     * rejected. Handles are always adopted newest-first; the reader continues
     * at [SnapshotContinuation.bytesKnown], never by re-reading the prefix.
     */
    private fun adoptSnapshotContinuation(
        reasoning: Boolean,
        runID: String,
        text: String?,
        handle: String?,
        revision: Long?,
        baseSequence: Long?,
    ): Boolean {
        val prefix = text.orEmpty()
        val prefixBytes = utf8Length(prefix)
        val current = continuationFor(reasoning)
        val previousDisplay = snapshotOverlay(reasoning)
        if (current == null || current.runID != runID) {
            val fresh = SnapshotContinuation(
                runID = runID,
                reasoning = reasoning,
                revision = revision,
                handle = handle,
                text = prefix,
                bytesKnown = prefixBytes,
                done = handle == null,
                failed = false,
                truncated = false,
                failureCode = null,
                stepEpoch = ++continuationStepCounter,
                baseSequence = baseSequence,
                lastInlinePrefix = prefix,
            )
            setContinuation(reasoning, fresh)
            setSnapshotOverlay(reasoning, fresh.text)
            return previousDisplay != fresh.text
        }
        val stepBoundaryChanged = current.baseSequence != null &&
            baseSequence != null && current.baseSequence != baseSequence
        // A non-null EMPTY current text is a real reset (provider retry /
        // resumed generation), not a budget-dropped member (that is null).
        val explicitEmpty = text != null && text.isEmpty()
        val sameStep = !stepBoundaryChanged && !explicitEmpty &&
            (current.text.isEmpty() || prefix.isEmpty() ||
                current.text.startsWith(prefix) || prefix.startsWith(current.text))
        if (!sameStep) {
            val fresh = SnapshotContinuation(
                runID = runID,
                reasoning = reasoning,
                revision = revision,
                handle = handle,
                text = prefix,
                bytesKnown = prefixBytes,
                done = handle == null,
                failed = false,
                truncated = false,
                failureCode = null,
                stepEpoch = ++continuationStepCounter,
                baseSequence = baseSequence,
                lastInlinePrefix = prefix,
            )
            setContinuation(reasoning, fresh)
            setSnapshotOverlay(reasoning, fresh.text)
            return previousDisplay != fresh.text
        }
        val previousRevision = current.revision
        current.baseSequence = baseSequence ?: current.baseSequence
        if (handle != null) {
            // A newer page always stages the FULL current text; continue at
            // the bytes already shown. Only a genuinely newer revision may
            // clear a previous read failure (the same revision can restage a
            // fresh handle on every snapshot and must never spin).
            if (current.failed && revision != null && previousRevision != null &&
                revision > previousRevision
            ) {
                current.failed = false
                current.truncated = false
                current.failureCode = null
            }
            // The SAME revision never grows; a repeated page with a restaged
            // handle must not re-open an already completed read.
            val sameRevision = revision != null && previousRevision != null &&
                revision == previousRevision
            val sameLegacyHandle = revision == null && previousRevision == null &&
                current.handle == handle
            current.revision = revision ?: current.revision
            current.handle = handle
            if (!(current.done && (sameRevision || sameLegacyHandle))) {
                current.done = false
            }
            current.lastInlinePrefix = prefix
        } else {
            // Inline-only text is the whole current step: no handle remains
            // to page and no late chunk may append after it.
            current.revision = revision ?: current.revision
            current.handle = null
            current.done = true
            current.failed = false
            current.truncated = false
            current.failureCode = null
            current.lastInlinePrefix = prefix
            if (text != null) {
                if (text.length >= current.text.length && text.startsWith(current.text)) {
                    current.text = text
                    current.bytesKnown = prefixBytes
                    // The inline text may have grown beyond the previous
                    // read; the same stepEpoch keeps a late reply harmless
                    // because its offset no longer matches bytesKnown.
                } else if (!current.text.startsWith(text)) {
                    current.text = text
                    current.bytesKnown = prefixBytes
                    current.stepEpoch = ++continuationStepCounter
                }
            }
        }
        setSnapshotOverlay(reasoning, current.text)
        return previousDisplay != current.text
    }

    private fun utf8Length(text: String): Int = text.toByteArray(Charsets.UTF_8).size

    private fun bumpLiveTextRevision() {
        liveTextRevisionValue += 1L
    }

    /** A durable frame may extend the tail only for the run that owns it. */
    private fun liveTailAccepts(runID: String): Boolean {
        if (liveTailClosedFor == runID) return false
        val owner = liveTailRunId
        if (owner != null && owner != runID) {
            // A different run's durable text must never append onto another
            // run's answer. The SELECTED run rebinds a fresh tail instead.
            if (runID != selectedRunId) return false
            resetLiveTail(runID)
            return true
        }
        liveTailRunId = runID
        return true
    }

    private fun recordLiveSegment(text: String, sequence: Long, reasoning: Boolean) {
        if (text.isEmpty()) return
        val segments = if (reasoning) liveReasoningSegments else liveAssistantSegments
        segments.addLast(LiveTextSegment(sequence, text))
        liveSegmentChars += text.length
        while (segments.size > LIVE_SEGMENT_LIMIT ||
            liveSegmentChars > LIVE_SEGMENT_CHAR_LIMIT
        ) {
            val dropped = segments.removeFirstOrNull() ?: break
            liveSegmentChars -= dropped.text.length
            if (reasoning) reasoningDroppedThrough = maxOf(reasoningDroppedThrough, dropped.sequence)
            else assistantDroppedThrough = maxOf(assistantDroppedThrough, dropped.sequence)
        }
        bumpLiveTextRevision()
    }

    /** Display tails: durable segmented truth plus the authoritative overlay. */
    private fun assistantTailText(): String =
        composeLiveTail(liveAssistant, liveAssistantSegments, snapshotAnswerOverlay,
            snapshotAnswerBase, snapshotAnswerThrough, assistantDroppedThrough)

    private fun reasoningTailText(): String =
        composeLiveTail(liveReasoning, liveReasoningSegments, snapshotReasoningOverlay,
            snapshotReasoningBase, snapshotReasoningThrough, reasoningDroppedThrough)

    /**
     * The authoritative overlay already contains the current step's durable
     * prefix (native `streamedText` accumulates the same deltas that flush to
     * `assistantText`/`reasoning` rows), so the displayed tail replaces that
     * prefix instead of appending on top of it:
     *
     * * `overlay == null` → durable tail (no authoritative live text known).
     * * `overlay` empty → durable tail (nothing streaming right now).
     * * durable tail empty → overlay.
     * * the overlay already landed durably (same suffix) → durable tail.
     * * otherwise remove the longest trailing run of durable segments that is
     *   an exact prefix of the overlay, then append the overlay.
     *
     * Every branch is bounded by the retained segment window and the buffer
     * sizes; nothing loops per token.
     */
    private fun composeLiveTail(
        durable: String,
        segments: ArrayDeque<LiveTextSegment>,
        overlay: String?,
        baseSequence: Long?,
        throughSequence: Long?,
        droppedThrough: Long,
    ): String {
        if (overlay == null) return durable
        if (overlay.isEmpty()) return durable
        if (durable.isEmpty()) return overlay
        if (baseSequence != null && throughSequence != null &&
            baseSequence >= 0 && throughSequence >= baseSequence
        ) {
            // The service pins the current step's durable range atomically
            // with its text, rather than comparing repeated words. A later
            // durable flush wins over an older snapshot; a new step may
            // legitimately say exactly the same words as the previous step.
            if (droppedThrough > baseSequence || segments.any { it.sequence > throughSequence }) {
                return durable
            }
            val replaced = segments.filter { it.sequence > baseSequence }.sumOf { it.text.length }
            // An inline continuation prefix cannot erase already known text.
            if (replaced > overlay.length || replaced > durable.length) return durable
            return durable.dropLast(replaced) + overlay
        }
        if (overlay.length <= durable.length && durable.endsWith(overlay)) {
            return durable
        }
        var overlap = 0
        val candidate = StringBuilder()
        var index = segments.size - 1
        while (index >= 0) {
            candidate.insert(0, segments[index].text)
            if (candidate.length >= overlay.length) {
                // The durable tail already carries at least the overlay's
                // characters: it is FRESHER than this (possibly stale) read,
                // so never append the older prefix again.
                if (candidate.startsWith(overlay)) return durable
                break
            }
            if (overlay.startsWith(candidate)) overlap = candidate.length
            index -= 1
        }
        return if (overlap > 0) durable.dropLast(overlap) + overlay else durable + overlay
    }

    /** Replace the durable child graph rows (child.list page). */
    internal fun applyChildRuns(rows: List<ChildRunUi>) {
        childRuns = rows
    }

    /** The proven durable task-policy CAS pair, or null when unread. */
    internal val policyRevision: Revision? get() = policyRevisionValue

    /** True once the first REAL `conversation.get` page applied to this
     * builder — the honest "thread loaded" signal (never a fabricated
     * state). */
    internal val hasLoadedThread: Boolean get() = hasLoaded
    private var emptyRunsProven = false
    internal val hasProvenNoRuns: Boolean get() = emptyRunsProven && runRows.isEmpty()

    /** Forget an invalidated revision (typed stale refusal): the next
     * policy action must re-read the authoritative page, never replay the
     * rejected version. The mode projection itself stays at the durable
     * truth (the last accepted `conversation.get`/`run.snapshot` value). */
    internal fun invalidatePolicyRevision() {
        policyRevisionValue = null
    }

    /** Apply ONE accepted `run.policy.update` result: the accepted mode is
     * the host's own explicit value and the reply's `policyVersion` is the
     * REAL new CAS identity (never a bump the App invents). */
    internal fun applyPolicyUpdateSettled(
        mode: ApprovalModeUi,
        policyVersion: String?,
    ) {
        policyApprovalMode = mode
        if (policyVersion != null) {
            policyRevisionValue = Revision(
                ConversationWire.taskPolicyResourceID(conversationId),
                policyVersion,
            )
        } else {
            policyRevisionValue = null
        }
    }

    /** Apply ONE explicit pre-first-run draft selection. No durable
     * task-policy row exists yet (the conversation owns no run), so the
     * human's own choice travels with the FIRST launch through the existing
     * run.start `approvalMode` key (persisted atomically by the native C1) —
     * never through a fabricated `run.policy.update` CAS. The durable lane
     * owns the truth once a run exists; the next authoritative page
     * re-reads/corrects this projection. */
    internal fun applyDraftApprovalMode(mode: ApprovalModeUi) {
        draftApprovalMode = mode
    }

    /** A policy-only read never reconciles an older session page's run,
     * queue, workspace or CAS state over newer live snapshot values. */
    internal fun applyApprovalModeFromSession(mode: ApprovalModeUi) {
        policyApprovalMode = mode
    }

    // An unsent draft can have a default task-policy row already. A refresh
    // of that row must not erase the explicit choice for its first launch.
    private var draftApprovalMode: ApprovalModeUi? = null

    /**
     * A typed pump failure for [runID]: surfaced in the projection so the UI
     * can show an actionable line; the durable snapshot remains authoritative.
     */
    fun eventStreamFailure(runID: String, code: String) {
        runStreamFailures[runID] = code
        while (runStreamFailures.size > 512) {
            val old = runStreamFailures.keys.firstOrNull { it != selectedRunId } ?: break
            runStreamFailures.remove(old)
        }
    }

    fun eventStreamRecovered(runID: String, code: String) {
        if (runStreamFailures[runID] == code) runStreamFailures.remove(runID)
    }

    // ------------------------------------------------ D04 run-output cards

    /** Runs whose owned-output view this session already requested from the
     * native reader (any answer, including the honest empty/removal one).
     * The bounded eager cold-load window only covers the recent prefix;
     * recorded-event reads for an older run (cold reopen, on-demand
     * historical selection beyond that window) fill its cards exactly once
     * through [refreshRunOutputCards]. Explicit refreshes (terminal close,
     * "Check again", save-copy settle) re-request deliberately. */
    private val runOutputRefreshRequested = mutableSetOf<String>()

    private val pendingOutputReads = mutableMapOf<String, Long>()
    private var nextOutputRead = 0L

    @Synchronized fun runOutputRefreshNeeded(runID: String): Boolean = !runOutputRefreshRequested.contains(runID)

    /** The host accepted an owned-output read for these runs (the async
     * reply lands later through [applyRunOutputs]/[markRunOutputsUnavailable]);
     * recording the request up front keeps a racing recorded-event read from
     * duplicating the same native list read on cold load. */
    @Synchronized fun markRunOutputRefreshRequested(runIDs: Collection<String>): Long {
        val request = ++nextOutputRead
        runOutputRefreshRequested.addAll(runIDs)
        runIDs.forEach { pendingOutputReads[it] = request }
        return request
    }

    /** A late empty/refused cold read must never erase newer terminal receipts. */
    @Synchronized internal fun finishRunOutputRefresh(runID: String, request: Long, apply: () -> Unit) {
        if (pendingOutputReads[runID] != request) return
        pendingOutputReads.remove(runID)
        apply()
    }

    /** Replaces the last verified owned-output view for one run. An empty
     * list removes the group entirely (the honest "this run sealed no
     * user outputs"); it never leaves stale cards behind. Transient action
     * states are merged by (run/output) key. */
    @Synchronized fun applyRunOutputs(runID: String, items: List<RunOutputCardUi>, scanTruncated: Boolean) {
        runOutputRefreshRequested.add(runID)
        if (items.isEmpty()) {
            runOutputsByRun.remove(runID)
            runOutputScanTruncatedByRun.remove(runID)
            return
        }
        runOutputsByRun[runID] = items.map { card ->
            card.copy(actionStateRaw = runOutputActionStates["$runID/${card.outputId}"]
                ?: card.actionStateRaw)
        }.toMutableList()
        runOutputScanTruncatedByRun[runID] = scanTruncated
    }

    /** The native lane itself is unavailable/fenced for this run: existing
     * verified cards stay (they came from real durable records) but flip to
     * the honest non-actionable "unavailable" state. Never the reverse. */
    @Synchronized fun markRunOutputsUnavailable(runID: String) {
        runOutputRefreshRequested.remove(runID)
        runOutputsByRun[runID]?.replaceWith { it.copy(availabilityRaw = "unavailable") }
    }

    private fun MutableList<RunOutputCardUi>.replaceWith(
        transform: (RunOutputCardUi) -> RunOutputCardUi,
    ) {
        for (index in indices) this[index] = transform(this[index])
    }

    @Synchronized fun setRunOutputActionState(runID: String, outputID: String, stateRaw: String?) {
        val key = "$runID/$outputID"
        if (stateRaw == null) runOutputActionStates.remove(key)
        else runOutputActionStates[key] = stateRaw
        runOutputsByRun[runID]?.replaceWith {
            if (it.outputId == outputID) it.copy(actionStateRaw = stateRaw) else it
        }
    }

    fun cachedRunOutputCard(runID: String, outputID: String): RunOutputCardUi? =
        runOutputsByRun[runID]?.firstOrNull { it.outputId == outputID }

    /** Replace the bounded THIS-task job projection from one real host reply. */
    internal fun applyBackgroundJobs(
        jobs: List<BackgroundJobUi>,
        truncated: Boolean,
        errorCode: String?,
    ) {
        backgroundJobsListingReceived()
        backgroundJobs.clear()
        for (job in jobs) backgroundJobs[job.jobId] = job
        backgroundJobsTruncated = truncated
        backgroundJobsErrorCode = errorCode
        backgroundJobsLoaded = errorCode == null
        backgroundJobsLoading = false
        backgroundJobsActionErrorCode = null
    }

    /** Mark a bounded host read in flight (the previous rows stay visible). */
    internal fun backgroundJobsListingStarted() {
        backgroundJobsLoading = true
        backgroundJobsErrorCode = null
    }

    /** A read settled without a page: keep the last known rows, show the code. */
    internal fun backgroundJobsListingReceived() {
        backgroundJobsLoading = false
    }

    internal fun applyBackgroundJobsFailure(code: String) {
        backgroundJobsLoading = false
        backgroundJobsErrorCode = code
        backgroundJobsLoaded = false
    }

    internal fun applyBackgroundJobActionFailure(code: String) {
        backgroundJobsActionErrorCode = code
    }

    internal fun clearBackgroundJobActionError() {
        backgroundJobsActionErrorCode = null
    }

    /**
     * Resolves the selected run's real context window from the joined model
     * catalog. An exact UUID (proven launch/retry or composer draft) wins; a
     * cold `conversation.get` row carries only `modelName` + `providerName`,
     * so it resolves ONLY when that pair matches exactly ONE catalog model.
     * An ambiguous or missing match returns 0 (ring hidden), never a guessed
     * window.
     */
    internal fun resolveContextWindowTokens(selectedRunID: String?): Int {
        val explicit = selectedRunID?.let { runModelIds[it] } ?: draftModelId
        if (explicit != null) {
            models.firstOrNull { it.modelId.equals(explicit, ignoreCase = true) }
                ?.let { return it.contextWindowTokens.coerceAtLeast(0) }
        }
        val modelName = selectedRunID?.let { runRows[it]?.modelId }
        if (!modelName.isNullOrBlank()) {
            val provider = selectedRunID?.let { runProviderNames[it] }
            val matches = models.filter {
                it.displayName == modelName && (provider == null || it.providerName == provider)
            }
            if (matches.size == 1) return matches.single().contextWindowTokens.coerceAtLeast(0)
        }
        return 0
    }

    /**
     * ⇄ ThreadDetailViewModel.usageSummary / contextUsageSummary. Reads the
     * run's OWN persisted provider usage (`run.snapshot.usage`) and the real
     * model window. Unreported optional telemetry stays null ("not reported"),
     * never 0; a budget-trimmed (>16 record) window never reports a partial
     * optional sum as a complete total.
     */
    private fun usageSummaries(
        selectedRunID: String?,
        running: Boolean,
        window: Int,
        liveAnswer: String,
    ): Pair<UsageUi?, UsageUi?> {
        val wire = selectedRunID?.let { usageByRun[it] }
        val liveEstimate = if (running && selectedRunID != null &&
            liveTailRunId == selectedRunID && liveAnswer.isNotEmpty()
        ) estimateTokens(liveAnswer) else 0
        val persistedInput = wire?.totalInput ?: 0
        val persistedOutput = wire?.totalOutput ?: 0
        if (wire == null || persistedInput + persistedOutput + liveEstimate <= 0) {
            val empty = if (window > 0) UsageUi(0, 0, 0, window, isEstimatedLive = false) else null
            return null to empty
        }
        val last = wire.recent.lastOrNull()
        val lastContext = last?.let {
            it.inputTokens.toLong() + it.outputTokens + (it.cacheReadTokens ?: 0)
        } ?: 0L
        val liveContext = if (running) {
            (last?.inputTokens ?: persistedInput).toLong() + liveEstimate + (last?.cacheReadTokens ?: 0)
        } else 0L
        val context = maxOf(lastContext, liveContext).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
        val cacheRead = if (!wire.truncated) {
            wire.recent.mapNotNull { it.cacheReadTokens }.takeIf { it.isNotEmpty() }?.sum()
        } else null
        val reasoning = if (!wire.truncated) {
            wire.recent.mapNotNull { it.reasoningTokens }.takeIf { it.isNotEmpty() }?.sum()
        } else null
        val summary = UsageUi(
            inputTokens = persistedInput,
            outputTokens = (persistedOutput.toLong() + liveEstimate).coerceAtMost(Int.MAX_VALUE.toLong()).toInt(),
            contextTokens = context,
            contextWindowTokens = window,
            isEstimatedLive = running && liveEstimate > (last?.outputTokens ?: 0),
            cacheReadTokens = cacheRead,
            reasoningTokens = reasoning,
            totalDurationMs = last?.totalDurationMs,
        )
        return summary to summary
    }

    /**
     * ⇄ ConversationRunService.truncatedAnswerContinuation (iPadOS 436):
     * only the newest round's own durable terminal event with a provider
     * length-limit stop reason qualifies. A newer status event (a resume
     * already started/settled), a live owner, a parked dependency wait, a
     * missing task or an in-flight continuation all refuse.
     */
    internal fun isTruncatedAnswerContinuable(runID: String?): Boolean {
        if (runID == null || missing) return false
        val newest = latestRunId ?: runRows.keys.firstOrNull()
        if (runID != selectedRunId || runID != newest) return false
        if (continuingAnswerRunId == runID) return false
        if (runRows[runID]?.stateName != "completed") return false
        if (liveOwnerByRun[runID] == true) return false
        val reason = runReasons[runID]?.takeIf { it.state == "completed" }?.reason
        if (FloeRunStateLocalizer.isAwaitingBackgroundJobs("completed", reason)) return false
        val events = runEvents[runID].orEmpty()
        val terminal = events.lastOrNull { it.kind == RunEventKindUi.TERMINAL } ?: return false
        if (terminal.stopReason !in LENGTH_LIMIT_STOP_REASONS) return false
        return events.none {
            it.sequence > terminal.sequence && it.kind == RunEventKindUi.STATUS && it.stateName != null
        }
    }

    /** Build the complete immutable snapshot. */
    @Synchronized fun build(): ThreadUiState {
        val voice = voiceAvailability()
        snapshotCounter += 1
        val rows = ArrayList<TimelineRowUi>()
        val messages = (userMessages.values + assistantMessages.values
            + systemMessages.values)
            .sortedWith(compareBy<MessageUi> { it.createdAtEpochMillis ?: Long.MIN_VALUE }
                .thenBy { if (it.createdAtEpochMillis != null) it.id else "" })
        val projectedEventRuns = mutableSetOf<String>()
        fun appendRecordedActivity(runId: String?) {
            if (runId == null || !projectedEventRuns.add(runId)) return
            val events = runEvents[runId].orEmpty().sortedBy { it.sequence }
            historicalEarlier[runId]?.let { rows.add(TimelineRowUi.EarlierEvents(runId, it)) }
            // Cold runs may have assistant segments but no final persisted message.
            if (assistantMessages.values.none { it.runId == runId }) {
                events.filter { it.kind == RunEventKindUi.ASSISTANT_TEXT && !it.assistantText.isNullOrBlank() }
                    .forEach { rows.add(TimelineRowUi.AssistantMessage("recorded:${it.id}", it.assistantText!!)) }
            }
            val tools = events.filter {
                it.kind == RunEventKindUi.REASONING || (it.tool != null && it.kind in setOf(
                    RunEventKindUi.TOOL_REQUEST, RunEventKindUi.TOOL_RESULT,
                    RunEventKindUi.APPROVAL, RunEventKindUi.AUTO_APPROVED,
                ))
            }
            if (tools.isNotEmpty()) {
                rows.add(TimelineRowUi.StepGroup("$runId:recorded-tools", tools, runId == selectedRunId))
            }
            events.filter {
                (it.kind == RunEventKindUi.ERROR || it.kind == RunEventKindUi.NOTICE) &&
                    !it.message.isNullOrBlank()
            }.forEach { rows.add(TimelineRowUi.Event(it)) }
            // Per-run verified workspace file changes ride with the same
            // recorded activity. Receipts only — temporary chat is fenced
            // before its RAM-only run can ever reach the durable journal.
            if (!isTemporary) {
                val changes = RunFileChangeReceipts.changesFor(events)
                if (changes.isNotEmpty()) rows.add(TimelineRowUi.RunFileChanges(runId, changes))
            }
            runOutputsByRun[runId]?.takeIf { it.isNotEmpty() }?.let { outputs ->
                rows.add(
                    TimelineRowUi.RunOutputGroup(
                        runId, outputs.toList(),
                        runOutputScanTruncatedByRun[runId] == true,
                    ),
                )
            }
        }
        for (message in messages) {
            when (message.role) {
                MessageRoleUi.USER -> rows.add(TimelineRowUi.UserMessage(message))
                MessageRoleUi.ASSISTANT, MessageRoleUi.GOAL_CONTINUATION -> {
                    appendRecordedActivity(message.runId)
                    rows.add(
                        TimelineRowUi.AssistantMessage(
                            rowId = "a:${message.id}",
                            text = message.text,
                            attachedMessageId = message.id,
                            attachmentChips = message.attachmentChips,
                            sharedToolResults = message.sharedToolResults,
                            sharedToolResultCount = message.sharedToolResultCount,
                        ),
                    )
                }
                MessageRoleUi.SYSTEM -> {
                    // Only the trusted dependency-lifecycle notice (written by
                    // RuntimeFacadeJobResume with this stable prefix) becomes a
                    // background-work row. Other system rows keep their
                    // previous non-timeline behavior instead of being
                    // mislabeled as background work.
                    if (message.text.startsWith(BACKGROUND_LIFECYCLE_PREFIX)) {
                        rows.add(TimelineRowUi.SystemNotice(message))
                    }
                }
                else -> Unit
            }
        }
        runEvents.keys.forEach(::appendRecordedActivity)
        // Cards survive App reload from real stored records: on cold load
        // terminal runs have no pumped events, but the native owned reader
        // still answered their sealed outputs — emit those groups too
        // (appendRecordedActivity dedups via projectedEventRuns).
        runOutputsByRun.keys.forEach(::appendRecordedActivity)
        val assistantTail = assistantTailText()
        val reasoningTail = reasoningTailText()
        if (assistantTail.isNotEmpty()) {
            rows.add(TimelineRowUi.LiveAssistantTail)
        }
        if (reasoningTail.isNotEmpty()) {
            rows.add(TimelineRowUi.LiveReasoning)
        }
        val (selected, approvals) = synchronized(this) {
            val run = selectedRunId
            run to run?.let { pendingApprovalsByRun[it]?.toList() }.orEmpty()
        }
        val selectedState = selected?.let { runRows[it]?.stateName }
        // ⇄ the ORIGINAL AgentState vocabulary (FloeAgentRuntime/AgentState.swift):
        // only these states are live work; `interrupted` is a PARKED
        // dead-generation row (no live window), and completed/failed/
        // checkpointed/idle are durable-terminal.
        val running = selectedState != null && selectedState in ACTIVE_STATES
        val reasoningAdvancing = reasoningStepOpen && running && selectedState == "streamingModel"
        val reasoningContinuationHere = reasoningContinuation
            ?.takeIf { it.runID == selected }
        val reasoningPartial = reasoningContinuationHere != null &&
            (!reasoningContinuationHere.done || reasoningContinuationHere.failed ||
                reasoningContinuationHere.truncated)
        val continuationReason = selected?.let { runReasons[it] }
            ?.takeIf { it.state == selectedState }?.reason
        val waitingForJobs = FloeRunStateLocalizer.isAwaitingBackgroundJobs(
            selectedState, continuationReason)
        val jobList = backgroundJobs.values.toList()
        val dependenciesSettled = waitingForJobs &&
            !backgroundJobsTruncated &&
            FloeRunStateLocalizer.requiredDependenciesSettled(
                jobList, selected, backgroundJobsLoaded)
        // Continue stays hidden while a required edge is still pending; once
        // every edge is durably terminal an explicit Continue may reopen the
        // same run even if the automatic continuation was fenced.
        val retryable = selectedState != null && selectedState in RETRYABLE_STATES &&
            (!waitingForJobs || dependenciesSettled)
        val canContinueTruncated = isTruncatedAnswerContinuable(selected)
        val contextWindow = resolveContextWindowTokens(selected)
        val (usageSummary, contextSummary) = usageSummaries(
            selected, running, contextWindow, assistantTail)
        return ThreadUiState(
            session = session,
            taskTitle = taskTitle,
            isTemporary = isTemporary,
            temporaryIncarnationId = temporaryIncarnationId,
            promotedConversationId = promotedConversationId,
            isConversationMissing = missing,
            hasLoaded = hasLoaded,
            hasProviderActivity = assistantTail.isNotEmpty(),
            needsProvider = needsProvider,
            runs = runRows.values.toList(),
            selectedRunId = selected,
            liveStateName = selectedState,
            isRunning = running,
            isDraining = false,
            selectedRunWaitingForJobs = waitingForJobs,
            selectedRunDependenciesSettled = dependenciesSettled,
            backgroundJobs = jobList,
            backgroundJobsLoaded = backgroundJobsLoaded,
            backgroundJobsLoading = backgroundJobsLoading,
            backgroundJobsErrorCode = backgroundJobsErrorCode,
            backgroundJobsTruncated = backgroundJobsTruncated,
            backgroundJobsActionErrorCode = backgroundJobsActionErrorCode,
            rows = rows,
            pendingApprovals = approvals,
            pendingInputs = pendingInputs.values.toList(),
            pendingInputBodies = pendingInputBodies.toMap(),
            models = models,
            // The ONE honest projection: at most the thread's OWN bound
            // workspace (never the first project, never an empty placeholder
            // hiding a real durable row).
            projects = workspace?.let { listOf(ProjectOptionUi(it.id, it.name)) }.orEmpty(),
            boundWorkspaceId = workspace?.id,
            approvalMode = if (runRows.isEmpty()) draftApprovalMode ?: policyApprovalMode else policyApprovalMode,
            usage = usageSummary,
            contextUsage = contextSummary,
            compactionStatus = compactionStatus,
            canContinue = retryable || canContinueTruncated,
            canContinueTruncatedAnswer = canContinueTruncated,
            isContinuingAnswer = selected != null && continuingAnswerRunId == selected,
            shortcutModelIds = shortcutModelIds,
            continuationTitle = if (retryable || canContinueTruncated) "Continue" else null,
            continuationDetail = actionError ?: selected?.let { runStreamFailures[it] },
            continuationReasonRaw = continuationReason,
            hasEarlierMessages = hasEarlierMessages,
            loadingEarlierMessages = false,
            loadingEventRunIds = emptySet(),
            earlierMessageCursor = earlierCursor,
            importantFiles = emptyList(),
            checklist = checklistProjection,
            plan = plan,
            goal = goal,
            preferredExecutionModeRaw = preferredExecutionModeRaw,
            lastPresentedPlanRevision = lastPresentedPlanRevision,
            chatReasoning = chatReasoning,
            planAvailabilityRaw = planAvailabilityRaw,
            goalAvailabilityRaw = goalAvailabilityRaw,
            goalReviewByRun = goalReviewByRunValue.toMap(),
            childRuns = childRuns,
            decisions = emptyList(),
            childDetails = childDetails.toMap(),
            liveAssistantText = assistantTail,
            liveReasoningText = reasoningTail,
            networkActionsAvailable = true,
            usesLocalModel = false,
            voiceAvailable = voice.first || voice.second,
            voiceInputAvailable = voice.first,
            voiceOutputAvailable = voice.second,
            capabilityChips = emptyList(),
            taskPolicyRevision = policyRevisionValue,
            taskRecoveryPolicyRaw = policyRecoveryRaw,
            taskNotificationPolicyRaw = policyNotificationRaw,
            liveReasoningAdvancing = reasoningAdvancing,
            liveReasoningPartial = reasoningPartial,
            liveTextRevision = liveTextRevisionValue,
        )
    }

    companion object {
        /** Native ACTIVE (live) run states — FloeAndroidCore
         * `FacadeRunDomain.activeRunStates` minus `interrupted`, which is a
         * parked dead-generation marker with no live window. */
        internal val ACTIVE_STATES = setOf(
            "preparing", "streamingModel", "waitingApproval", "executingTool",
            "compacting", "paused", "verifying", "cancelling",
        )

        /** Native durable-terminal states (`terminalRunStates`). */
        internal val TERMINAL_STATES = setOf(
            "completed", "failed", "checkpointed", "idle",
        )

        /** States that honestly offer Continue/retry (native resume sources). */
        internal val RETRYABLE_STATES = setOf(
            "failed", "checkpointed", "interrupted",
        )

        /** ⇄ ConversationRunService.lengthLimitStopReasons (provider output cap). */
        internal val LENGTH_LIMIT_STOP_REASONS = setOf("maxTokens", "length")

        /** Same CJK-aware fallback estimator as ConversationRunService. */
        internal fun estimateTokens(text: String): Int {
            if (text.isEmpty()) return 0
            var cjk = 0
            var otherUtf8 = 0
            text.codePoints().forEach { cp ->
                when (cp) {
                    in 0x3400..0x9FFF, in 0xF900..0xFAFF, in 0x3040..0x30FF, in 0xAC00..0xD7AF -> cjk += 1
                    else -> otherUtf8 += String(Character.toChars(cp)).toByteArray(Charsets.UTF_8).size
                }
            }
            return maxOf(1, cjk + kotlin.math.ceil(otherUtf8 / 4.0).toInt())
        }

        /** Bounded live-tail segment window (answer + reasoning share it). */
        private const val LIVE_SEGMENT_LIMIT = 256
        private const val LIVE_SEGMENT_CHAR_LIMIT = 1 shl 20

        /** Native FacadeContentReader aggregate ceiling (4 MiB) and its
         * per-read page bound. The display assembly never asks for more than
         * the reader can return; exceeding the ceiling is an explicit
         * truncated/partial record, never a completion claim. */
        internal const val MAXIMUM_SNAPSHOT_TEXT_BYTES = 4 * 1_024 * 1_024
        internal const val MAXIMUM_SNAPSHOT_READ_CHUNK_BYTES = 32_768
        private val CONTINUATION_HANDLE = Regex("chunk:v1:[0-9a-fA-F]{32}")
    }
}

/** Strict-tolerant decoders for the conversation/run owner wire pages. */
internal object ConversationWire {
    private val wireTime = SimpleDateFormat("HH:mm", Locale.US)

    /** ORIGINAL persisted event members from ConversationRunService. Output
     * is the recorded, redacted summary, never a manufactured success string.
     * Artifact metadata alone confers no preview/file or tool authority.
     */
    fun decodeToolEvent(kind: String, payload: JsonObject?): ToolEventProjectionUi? {
        if (kind !in setOf("toolRequest", "toolResult", "approval", "autoApproved")) return null
        val value = payload ?: return null
        val callId = value.string("id") ?: value.string("callID") ?: return null
        val name = value.string("tool") ?: return null
        val status = value.string("status") ?: value.string("outcome") ?: return null
        val artifacts = value.string("artifactRefsJSON")?.let { raw ->
            runCatching { kotlinx.serialization.json.Json.parseToJsonElement(raw) as? JsonArray }.getOrNull()
        }.orEmpty().mapNotNull { element ->
            val artifact = element as? JsonObject ?: return@mapNotNull null
            val id = artifact.string("id") ?: return@mapNotNull null
            val mime = artifact.string("mimeType") ?: return@mapNotNull null
            val bytes = artifact.long("byteCount")?.takeIf { it in 0..Int.MAX_VALUE.toLong() }
                ?: return@mapNotNull null
            val path = artifact.string("relativePath") ?: return@mapNotNull null
            val digest = artifact.string("sha256") ?: return@mapNotNull null
            ToolArtifactUi(id, mime, bytes.toInt(), path, digest, hostVerified = false)
        }
        return ToolEventProjectionUi(
            callId = callId,
            toolName = name,
            statusRaw = status,
            inputSummary = value.string("input"),
            resultSummary = value.string("summary"),
            approvalSummary = value.string("outcome"),
            durationSeconds = value.string("durationMs")?.toDoubleOrNull()
                ?.takeIf { it.isFinite() && it >= 0 }?.div(1000.0),
            artifacts = artifacts,
            harnessSuppressed = value.bool("harnessSuppressed") ?: false,
            outcomeUnknown = value.bool("outcomeUnknown") == true || value.string("outcomeUnknown") == "true",
        )
    }

    class SessionReply(
        val title: String,
        val revision: Revision?,
        val runs: List<RunSummary>,
        val pendingInputs: List<PendingInputUi>,
        val approvalMode: ApprovalModeUi?,
        /** An explicit empty wire array, not a missing or malformed page. */
        val emptyRunsProven: Boolean = false,
        /** `taskPolicy.<uuid>` / the row's `updatedAt` when the reply
         * proves a durable policy row; null = no proven revision. */
        val policyRevision: Revision? = null,
        /** Native raw vocabulary of the persisted row (absent = unknown). */
        val policyRecoveryRaw: String? = null,
        val policyNotificationRaw: String? = null,
        /** Additive goal-core batch projections (absent/null = genuinely
         * absent — a temporary session or a store without rows answers
         * null; never an empty-object reinterpretation). */
        val plan: PlanUi? = null,
        val goal: GoalUi? = null,
        /** N10 task continuity: the current round's bounded checklist
         * summary; null = absent/trimmed/terminal-previous round. */
        val checklist: ChecklistUi? = null,
        /** Additive goal-core batch projections (ROUNDS 2/3): the
         * `projected|trimmed|absent` availability vocabulary, decoded
         * verbatim. TRIMMING (a summary squeezed out by page pressure) is
         * never conflated with ABSENCE (no durable row): the App offers the
         * bounded detail read for `trimmed` and shows nothing for `absent`.
         * Null = a legacy round-1 reply without the members. */
        val planAvailabilityRaw: String? = null,
        val goalAvailabilityRaw: String? = null,
        /** Additive workspace-core projection: the real durable ownership
         * binding. A missing/null member decodes to null — the honest
         * unbound. */
        val workspace: WorkspaceBindingUi? = null,
        /** Additive queue-content repair (G04R2): the native page's REAL
         * full-store pending count and the honest truncation flag of this
         * window. Only `pendingInputsTruncated == false` proves the page
         * listed every durable pending row (retirement authority); a
         * trimmed page (`true`) or a legacy null NEVER is. */
        val pendingInputsTotalCount: Long? = null,
        val pendingInputsTruncated: Boolean? = null,
    )

    /** One honest conversation workspace binding (native `{workspaceID,
     * name,kind}` read shape). Missing identity or name is a null decode —
     * the App never binds a guessed workspace. */
    data class WorkspaceBindingUi(val id: String, val name: String, val kind: String)

    class RunSummary(
        val runID: String,
        val state: String,
        val modelName: String?,
        val startedAt: String,
        /** Durable `conversation_mode` for THIS run (`chat|plan|goal`). */
        val conversationModeRaw: String? = null,
        /** The App composer's EXPLICIT `agent|chat|plan|goal` selection the
         * launch recorded, or null when it was never recorded (legacy/
         * unlabeled). Null is honest absence — never default it to Agent. */
        val explicitExecutionModeRaw: String? = null,
        /** Persisted provider display label for THIS run (disambiguates a
         * shared model display name when resolving the real context window). */
        val providerName: String? = null,
    )

    class MessagePage(
        val rows: List<MessageUi>,
        val earlierCursor: MessagePageCursorUi?,
        val hasEarlier: Boolean,
    )

    class Prepared(
        val conversationID: String,
        val runID: String,
        val resourceID: String,
        val version: String,
    )

    /** One typed `run.snapshot` document (F7 carrier) — the CAS source. */
    class SnapshotPage(
        val runID: String,
        val durableState: String,
        val revision: Revision,
        val isTerminal: Boolean,
        /** The owning task identity the native page always emits
         * (RunSnapshotWireBuilder `conversationID`). The N03 exact-run read
         * uses it as the ownership proof: a page whose task differs from the
         * requesting one is a foreign carrier, never presented. Null = a
         * legacy page without the member — honest unknown, never guessed. */
        val conversationID: String? = null,
        val pendingApproval: PendingApprovalWire?,
        val approvalRevision: Revision?,
        val pendingInputs: List<PendingInputWire>,
        val queueRevision: Revision?,
        /**
         * Last durable event sequence the native run store already holds.
         * A resumed stream (same run id after retry) must start AFTER this
         * watermark so prior-incarnation durable events (including an old
         * terminal) are never replayed.
         */
        val durableWatermark: Long = 0L,
        /**
         * Native `liveOwner`: a live run service currently owns this run.
         * False means the transient live text is unknowable (cold history).
         */
        val liveOwner: Boolean = false,
        /** Authoritative current-step answer text (null = honest absence). */
        val answerText: String? = null,
        /** Native completion claim; a handle-prefixed text is never complete. */
        val answerComplete: Boolean = false,
        /** Non-null when [answerText] is a bounded prefix of the full text. */
        val answerContinuationHandle: String? = null,
        val reasoningText: String? = null,
        val reasoningComplete: Boolean = false,
        val reasoningContinuationHandle: String? = null,
        val answerBaseSequence: Long? = null,
        val answerDurableSequence: Long? = null,
        val reasoningBaseSequence: Long? = null,
        val reasoningDurableSequence: Long? = null,
        val textRevision: Long? = null,
        /** The durable task-policy CAS pair for `run.policy.update`
         * (`taskPolicy.<uuid>` / row `updatedAt`), computed by the native
         * snapshot builder from the persisted row. Null for a temporary run
         * (no durable row — the honest null) or when the member is absent. */
        val policyRevision: Revision? = null,
        /** ROUNDS 2/3 additive `goalReview` — the REAL post-run review/
         * continuation registry for THIS run: "none" / "active" /
         * "stopping". Flipping stopping→none IS the settlement proof; no
         * local timer or ack word substitutes for it. Null = a round-1
         * page without the member (never assumed). */
        val goalReviewRaw: String? = null,
        /** Native checkpoint cause; unrelated transport failures never fill it. */
        val checkpointReason: String? = null,
        /** Additive queue-content repair (G04R2): the native builder's REAL
         * completeness proof for this page's `pendingInputs` window. False
         * means EVERY durable pending row (the store's pending predicate)
         * was listed — the only state from which absent rows may retire.
         * True means the window was budget-trimmed (unknown rows exist);
         * null = a legacy page without the member (never retirement
         * authority). */
        val pendingInputsTruncated: Boolean? = null,
        /** Additive durable facts; legacy pages keep honest absence. */
        val conversationModeRaw: String? = null,
        val durableTerminal: Boolean? = null,
        val terminalDispositionRaw: String? = null,
        /** Whether the native snapshot actually supplied a valid liveOwner
         * boolean. Existing presentation may use the false fallback above;
         * stop settlement must not confuse an omitted member with proof that
         * a run has no live owner. */
        val liveOwnerPresent: Boolean = false,
        /** Strict stop-proof carrier facts. Missing/malformed members are
         * unknown, never evidence that a run or its approval has settled. */
        val snapshotSchema: String? = null,
        val isTerminalPresent: Boolean = false,
        val durableTerminalPresent: Boolean = false,
        val durableWatermarkPresent: Boolean = false,
        val pendingApprovalExplicitlyAbsent: Boolean = false,
        val stopSettlement: JsonObject? = null,
        /** Current native ownership; absent or malformed is unknown. */
        val currentOwnerPhase: String? = null,
        val currentLiveProducer: Boolean? = null,
        /** Native live presentation state (`ConversationRunService.Snapshot
         * .stateName`, e.g. `truncated` for a maxTokens completion). Null on a
         * cold ownerless page — never inferred into durableState. */
        val liveStateName: String? = null,
        /** Real persisted token usage from the run's OWN store (null when the
         * page omitted or budget-dropped the member; never clears last-good). */
        val usage: SnapshotUsageWire? = null,
    )

    class SnapshotUsageRecordWire(
        val inputTokens: Int,
        val outputTokens: Int,
        val estimated: Boolean,
        val cacheReadTokens: Int?,
        val reasoningTokens: Int?,
        val totalDurationMs: Int?,
    )

    class SnapshotUsageWire(
        val totalInput: Int,
        val totalOutput: Int,
        val recent: List<SnapshotUsageRecordWire>,
        val truncated: Boolean,
    )

    class PendingApprovalWire(
        val callID: String,
        val tool: String,
        val reason: String,
        val requestedAt: String,
        val generation: String? = null,
        val presentation: ApprovalPresentationWire? = null,
    )

    class ApprovalPresentationWire(
        val status: String?, val generation: String?, val tool: String?, val effect: String?,
        val isSideEffecting: Boolean?, val riskLabels: List<String>?, val requestedScope: String?,
        val grantScope: String?, val workspaceVerified: Boolean?, val descriptorIdentity: String?,
        val detailStatus: String?, val actionDetails: JsonObject?,
    )

    class PendingInputWire(
        val id: String,
        val position: Long,
        val status: PendingInputStatusUi,
        val mode: RunningInputModeUi,
        val inputVersion: String,
        /** Bounded UTF-8 preview of the durable row (native ≤512-byte
         * lane). Null = a legacy page WITHOUT the member — the slot stays
         * unread, never blank-as-complete. */
        val preview: String? = null,
        /** Native PROOF the preview equals the whole row text (short body). */
        val previewComplete: Boolean? = null,
        /** REAL durable UTF-8 length (preview labelling). */
        val contentBytes: Long? = null,
        /** ORIGINAL row vocabulary (null = legacy absence, never guessed). */
        val executionModeRaw: String? = null,
    )

    fun firstApprovalWorkspace(
        value: JsonElement, conversationId: String, runId: String,
    ): WorkspaceBindingUi? {
        val root = value as? JsonObject ?: return null
        if (root.string("conversationID")?.equals(conversationId, ignoreCase = true) != true) return null
        val reply = decodeSessionReply(root) ?: return null
        if (reply.runs.none { it.runID.equals(runId, ignoreCase = true) }) return null
        val workspace = reply.workspace ?: return null
        val parsed = runCatching { java.util.UUID.fromString(workspace.id) }.getOrNull() ?: return null
        return workspace.takeIf { parsed.toString().equals(it.id, ignoreCase = true) }
    }

    fun decodeSessionReply(value: JsonElement): SessionReply? {
        val root = value as? JsonObject ?: return null
        val id = root.string("conversationID") ?: return null
        val revision = decodeRevision(root)
        val runs = (root["runs"] as? JsonArray)?.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            RunSummary(
                runID = obj.string("runID") ?: return@mapNotNull null,
                state = obj.string("state") ?: "unknown",
                modelName = obj.string("modelName"),
                startedAt = obj.string("startedAt") ?: "",
                conversationModeRaw = obj.string("conversationMode"),
                explicitExecutionModeRaw = obj.string("explicitExecutionMode"),
                providerName = obj.string("providerName"),
            )
        } ?: emptyList()
        val pendingInputs = (root["pendingInputs"] as? JsonArray)?.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val inputID = obj.string("id") ?: return@mapNotNull null
            PendingInputUi(
                id = inputID,
                content = "",
                status = when (obj.string("status")) {
                    "queued" -> PendingInputStatusUi.QUEUED
                    "promoting" -> PendingInputStatusUi.PROMOTING
                    "steerPending" -> PendingInputStatusUi.STEER_PENDING
                    "consumed" -> PendingInputStatusUi.CONSUMED
                    "cancelled" -> PendingInputStatusUi.CANCELLED
                    else -> PendingInputStatusUi.QUEUED
                },
                mode = if (obj.string("mode") == "steer") {
                    RunningInputModeUi.STEER
                } else {
                    RunningInputModeUi.QUEUE
                },
                executionModeRaw = obj.string("executionMode") ?: "agent",
                position = obj.long("position") ?: 0L,
                // The conversation page carries REAL durable byte length
                // (metadata only — the body stays on the read lanes).
                contentBytes = obj.long("contentBytes"),
            )
        } ?: emptyList()
        val policy = root["taskPolicy"] as? JsonObject
        // `resolvedApprovalMode` is the native TaskApprovalMode rawValue
        // vocabulary (`ask`/`automatic`/`fullAccess`), NOT the Kotlin enum
        // NAME (`FULL_ACCESS`). Comparing names silently dropped the
        // persisted Full access value on a cold-opened task and left the
        // composer chip on its default Ask; map the actual wire spelling and
        // keep an unknown value as honest absence.
        val approvalMode = policy?.string("resolvedApprovalMode")?.let { raw ->
            ApprovalModeUi.entries.firstOrNull { it.swiftRaw == raw }
        }
        // The REAL persisted row identity for run.policy.update CAS: the
        // projection carries `updatedAt` under the native TaskPolicy raw
        // vocabulary; a reply WITHOUT the row (or without a parseable
        // stamp) yields NO revision — the App then re-reads the snapshot
        // or refuses, never fabricates a version.
        val policyRevision = policy?.string("updatedAt")?.takeIf { it.isNotBlank() }?.let {
            Revision(taskPolicyResourceID(id), it)
        }
        return SessionReply(
            title = root.string("title") ?: id,
            revision = revision,
            runs = runs,
            pendingInputs = pendingInputs,
            approvalMode = approvalMode,
            emptyRunsProven = (root["runs"] as? JsonArray)?.isEmpty() == true &&
                root.bool("runsTruncated") != true &&
                (root.long("runsTotalCount") ?: 0L) == 0L,
            policyRevision = policyRevision,
            policyRecoveryRaw = policy?.string("recoveryPolicy"),
            policyNotificationRaw = policy?.string("notificationPolicy"),
            plan = decodePlanSummary(root["plan"] as? JsonObject),
            goal = decodeGoalSummary(root["goal"] as? JsonObject),
            checklist = decodeChecklistSummary(root["checklist"] as? JsonObject),
            planAvailabilityRaw = root.string("planAvailability"),
            goalAvailabilityRaw = root.string("goalAvailability"),
            workspace = decodeWorkspaceBinding(root["workspace"] as? JsonObject),
            pendingInputsTotalCount = root.long("pendingInputsTotalCount"),
            pendingInputsTruncated = root.bool("pendingInputsTruncated"),
        )
    }

    /** The additive `conversation.get.workspace` member (approved read
     * shape): `{workspaceID,name,kind}`. A foreign/partial object without
     * its real identity or name decodes to null — the projection then shows
     * the honest unbound instead of binding a guessed workspace. */
    fun decodeWorkspaceBinding(obj: JsonObject?): WorkspaceBindingUi? {
        if (obj == null) return null
        val id = obj.string("workspaceID") ?: return null
        val name = obj.string("name") ?: return null
        return WorkspaceBindingUi(id = id, name = name.take(120), kind = obj.string("kind") ?: "")
    }

    /** The additive `conversation.get.plan` summary (approved read map):
     * `{id,status,isDecisionComplete,executionRecommendation?,
     *   recommendationReason?,revision,digest,title}`. A foreign/partial
     * object without its real id/revision decodes to null — the accept
     * action then refuses rather than binding a guessed identity. */
    fun decodePlanSummary(obj: JsonObject?): PlanUi? {
        if (obj == null) return null
        val id = obj.string("id") ?: return null
        val status = obj.string("status") ?: return null
        val decisionComplete = obj.bool("isDecisionComplete") ?: return null
        val revisionNumber = obj.long("revision")?.toInt() ?: return null
        return PlanUi(
            id = id,
            title = obj.string("title") ?: "",
            statusRaw = status,
            isDecisionComplete = decisionComplete,
            executionRecommendation = when (obj.string("executionRecommendation")) {
                "normal" -> PlanRecommendationUi.NORMAL
                "goal" -> PlanRecommendationUi.GOAL
                else -> null
            },
            recommendationReason = obj.string("recommendationReason"),
            revisionNumber = revisionNumber,
            revision = Revision("plan.$id", revisionNumber.toString()),
            digest = obj.string("digest"),
        )
    }

    /** N10 additive `conversation.get.checklist` summary. Strict: the
     * owning run id, revision and every step status must decode; a partial
     * or foreign document is honest absence, never a merged/progress-invented
     * row. The full canonical row remains on the detail chain. */
    fun decodeChecklistSummary(obj: JsonObject?): ChecklistUi? {
        if (obj == null) return null
        val runID = obj.string("runID") ?: return null
        val revision = obj.long("revision")?.toInt() ?: return null
        if (revision < 1) return null
        val steps = (obj["steps"] as? JsonArray)?.mapNotNull { element ->
            val step = element as? JsonObject ?: return@mapNotNull null
            val id = step.string("id") ?: return@mapNotNull null
            val title = step.string("title") ?: return@mapNotNull null
            val statusRaw = step.string("status") ?: return@mapNotNull null
            val status = ChecklistStepStatusUi.entries.firstOrNull { it.swiftRaw == statusRaw }
                ?: return@mapNotNull null
            ChecklistStepUi(
                id = id,
                title = title,
                status = status,
                evidence = (step["evidence"] as? JsonArray)
                    ?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
                    ?: emptyList(),
            )
        } ?: emptyList()
        return ChecklistUi(
            title = obj.string("title") ?: "",
            currentStepTitle = obj.string("currentStepTitle"),
            // Native localized bundles are not the Android UI language source.
            progressSummary = "${steps.count { it.status == ChecklistStepStatusUi.COMPLETED }}/${steps.size}",
            steps = steps,
            runId = runID,
            revision = revision,
            isFinished = obj.bool("isFinished") ?: false,
            wasReset = obj.bool("wasReset") ?: false,
        )
    }

    /** The additive `conversation.get.goal` summary (approved read map):
     * counts + status + the REAL action revision identity
     * (`revisionResourceID`/`revisionVersion` are echoed verbatim into
     * `goal.confirm`). No criterion/step/evidence text exists in this
     * summary; the bounded detail read (still pending from the Core owner)
     * is the only future source, and nothing here substitutes for it. */
    fun decodeGoalSummary(obj: JsonObject?): GoalUi? {
        if (obj == null) return null
        val id = obj.string("id") ?: return null
        val status = obj.string("status") ?: return null
        return GoalUi(
            id = id,
            objective = obj.string("objective") ?: "",
            statusRaw = status,
            stepsCompleted = obj.long("stepsCompleted")?.toInt() ?: 0,
            stepsTotal = obj.long("stepsTotal")?.toInt() ?: 0,
            revision = obj.long("revision")?.toInt() ?: 0,
            revisionResourceID = obj.string("revisionResourceID"),
            revisionVersion = obj.string("revisionVersion"),
            criteriaTotal = obj.long("criteriaTotal")?.toInt() ?: 0,
            criteriaSatisfied = obj.long("criteriaSatisfied")?.toInt() ?: 0,
            criteriaAwaitingUserConfirmation =
                obj.long("criteriaAwaitingUserConfirmation")?.toInt() ?: 0,
            cycleCount = obj.long("cycleCount")?.toInt() ?: 0,
            modelCallCount = obj.long("modelCallCount")?.toInt() ?: 0,
            totalIterationCount = obj.long("totalIterationCount")?.toInt() ?: 0,
        )
    }

    /**
     * Reads a CAS revision from the ACTUAL conversation replies. The frozen
     * native `ConversationSessionReply` / `ConversationCreateReply` carry
     * `resourceID` and the digest as a STRING sibling
     * (`"revision":"<floe.conversation-row.v1 digest>"`); the authored
     * effect-detail shape uses a `{resourceID,version}` object. Both denote
     * the same canonical revision and neither is synthesized here.
     */
    fun decodeRevision(root: JsonObject): Revision? {
        (root["revision"] as? JsonObject)?.let {
            val resourceID = it.string("resourceID")
            val version = it.string("version")
            if (resourceID != null && version != null) return Revision(resourceID, version)
        }
        val version = root.string("revision")
        val resourceID = root.string("resourceID")
        if (version != null && resourceID != null) return Revision(resourceID, version)
        return null
    }

    fun decodeMessagePage(value: JsonElement, conversationId: String = ""): MessagePage? {
        val root = value as? JsonObject ?: return null
        val rows = (root["rows"] as? JsonArray)?.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val id = obj.string("id") ?: return@mapNotNull null
            val roleRaw = obj.string("role") ?: "user"
            val text = obj.string("content") ?: ""
            val createdAt = obj.string("createdAt") ?: ""
            val sharedTools = (obj["sharedToolResults"] as? JsonArray).orEmpty()
                .take(32).mapNotNull { item ->
                    val tool = item as? JsonObject ?: return@mapNotNull null
                    val name = tool.string("name")?.takeIf(String::isNotBlank) ?: return@mapNotNull null
                    val summary = tool.string("summary")?.takeIf(String::isNotBlank) ?: return@mapNotNull null
                    SharedToolResultUi(name, summary, tool.string("status"))
                }
            MessageUi(
                id = id,
                conversationId = conversationId,
                runId = obj.string("runID"),
                role = when (roleRaw.lowercase()) {
                    "assistant" -> MessageRoleUi.ASSISTANT
                    "user" -> MessageRoleUi.USER
                    "goalContinuation" -> MessageRoleUi.GOAL_CONTINUATION
                    "system" -> MessageRoleUi.SYSTEM
                    else -> MessageRoleUi.OTHER
                },
                text = text,
                attachmentChips = (obj["attachments"] as? JsonArray)
                    ?.mapNotNull { chip -> decodeAttachmentChip(chip as? JsonObject) }
                    ?: emptyList(),
                timeLabel = formatTime(createdAt),
                createdAtEpochMillis = runCatching { java.time.Instant.parse(createdAt).toEpochMilli() }.getOrNull(),
                sharedToolResults = sharedTools,
                sharedToolResultCount = ((obj["sharedToolResultCount"] as? JsonPrimitive)?.intOrNull ?: sharedTools.size)
                    .coerceIn(sharedTools.size, 32),
            )
        } ?: emptyList()
        val earlierCursor = when (val element = root["earlierCursor"]) {
            is JsonObject -> {
                val createdAt = element.string("createdAt")
                val id = element.string("id")
                if (createdAt != null && id != null) {
                    MessagePageCursorUi(createdAtLabel = createdAt, messageId = id)
                } else null
            }
            // ACTUAL native wire: the opaque `k1.` keyset cursor string
            // (base64url of {"createdAt","id"}). Decode it ONLY to recover the
            // real (createdAt,id) for the continuation request; the exact
            // string is re-encoded canonically when the next page is asked.
            is JsonPrimitive -> element.contentOrNull?.let(::decodeOpaqueMessageCursor)
            else -> null
        }
        val hasEarlier = root.bool("hasEarlier") ?: (earlierCursor != null)
        return MessagePage(rows, earlierCursor, hasEarlier)
    }

    /**
     * The oversize-row handles of one ACTUAL `conversation.messagePage`
     * reply. A row whose FULL content moved to an owned handle carries
     * `contentHandle` and no inline content; the host fetches it through the
     * SAME `content.read` contract (temporary handles are re-authorized by
     * the session incarnation core-side). Rows with inline content are not
     * listed and are never re-read.
     */
    fun contentHandles(value: JsonElement?): List<Pair<String, String>> {
        val root = value as? JsonObject ?: return emptyList()
        val rows = root["rows"] as? JsonArray ?: return emptyList()
        return rows.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val id = obj.string("id") ?: return@mapNotNull null
            val handle = obj.string("contentHandle")?.takeIf { it.isNotBlank() }
                ?: return@mapNotNull null
            if (!handle.startsWith("chunk:v1:")) return@mapNotNull null
            id to handle
        }
    }

    data class ContentSlice(
        val chunk: String,
        val done: Boolean,
        val nextOffset: Int?,
        /** Native total handle bytes; used to reject an offset that a
         * RESET/shrunk snapshot handle cannot satisfy. Null = legacy reply
         * without the member (never treated as a shrink proof). */
        val totalBytes: Int? = null,
    )

    /** Decodes one ACTUAL `conversationLifecycle content.read` reply. */
    fun decodeContentSlice(value: JsonElement?): ContentSlice? {
        val root = value as? JsonObject ?: return null
        val chunk = root.string("chunk") ?: return null
        return ContentSlice(
            chunk = chunk,
            done = root.bool("done") ?: false,
            nextOffset = root.long("nextOffset")?.toInt(),
            totalBytes = root.long("totalBytes")?.toInt(),
        )
    }

    /**
     * Decodes the native `ConversationCursorCodec` message cursor:
     * `k1.` + base64url(JSON `{"createdAt":"<wire date>","id":"<uuid>"}`).
     * A non-`k1.`/malformed cursor is absence, never a guessed position.
     */
    internal fun decodeOpaqueMessageCursor(raw: String): MessagePageCursorUi? {
        if (!raw.startsWith("k1.")) return null
        val encoded = raw.removePrefix("k1.")
            .replace('-', '+')
            .replace('_', '/')
            .let { it + "=".repeat((4 - it.length % 4) % 4) }
        val text = try {
            String(java.util.Base64.getDecoder().decode(encoded), Charsets.UTF_8)
        } catch (t: Throwable) {
            return null
        }
        val root = try {
            kotlinx.serialization.json.Json.parseToJsonElement(text) as? JsonObject
        } catch (t: Throwable) {
            null
        } ?: return null
        val createdAt = root.string("createdAt")?.takeIf { it.isNotBlank() } ?: return null
        val id = root.string("id")?.takeIf { it.isNotBlank() } ?: return null
        runCatching { java.util.UUID.fromString(id) }.getOrNull() ?: return null
        return MessagePageCursorUi(createdAtLabel = createdAt, messageId = id)
    }

    /**
     * Re-encodes the native opaque message cursor from the real identity the
     * previous page carried. Key order is irrelevant to the native JSON
     * decoder; the date/id are never rewritten or truncated.
     */
    internal fun encodeOpaqueMessageCursor(cursor: MessagePageCursorUi): String? {
        if (cursor.createdAtLabel.isBlank() || cursor.messageId.isBlank()) return null
        runCatching { java.util.UUID.fromString(cursor.messageId) }.getOrNull() ?: return null
        val document = JsonObject(linkedMapOf(
            "createdAt" to JsonPrimitive(cursor.createdAtLabel),
            "id" to JsonPrimitive(cursor.messageId),
        ))
        val encoded = java.util.Base64.getUrlEncoder().withoutPadding()
            .encodeToString(document.toString().toByteArray(Charsets.UTF_8))
        return "k1.$encoded"
    }

    private fun decodeAttachmentChip(obj: JsonObject?): AttachmentChipUi? {
        obj ?: return null
        val id = obj.string("id") ?: return null
        return AttachmentChipUi(
            id = id,
            name = obj.string("displayName") ?: id,
            isImage = obj.string("kind") == "image",
            attachmentId = obj.string("attachmentId"),
        )
    }

    fun decodeApprovalCard(conversationId: String, runId: String, payload: JsonObject): ApprovalCardUi? {
        val callID = payload.string("callID") ?: return null
        val tool = payload.string("tool") ?: return null
        return ApprovalCardUi(
            approvalId = callID,
            runId = runId,
            conversationId = conversationId,
            workspaceId = payload.string("workspaceID"),
            toolName = tool,
            target = ApprovalTargetUi.Local,
            // The engine approval payload's scope description key is `scope`.
            scopeDescription = payload.string("scope")
                ?: payload.string("scopeDescription") ?: "",
            reason = payload.string("reason") ?: "",
            riskLabels = (payload["riskLabels"] as? JsonArray)
                ?.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }?.toSet() ?: emptySet(),
            isSideEffecting = payload.bool("isSideEffecting") ?: false,
            requestedAtLabel = formatTime(payload.string("requestedAt") ?: ""),
            evidenceLines = emptyList(),
        )
    }

    /**
     * Decodes the ACTUAL typed `run.snapshot` page returned through the F7
     * `RuntimeCommandResult.page` carrier. Required members: `runID`,
     * `durableState`, `revision{resourceID,version}`. The remaining members
     * are projected only when the native page carries them (honest absence).
     */
    fun decodeSnapshotPage(value: JsonElement?): SnapshotPage? {
        val root = value as? JsonObject ?: return null
        val runID = root.string("runID") ?: return null
        val durableState = root.string("durableState") ?: return null
        val revision = (root["revision"] as? JsonObject)?.let {
            val resourceID = it.string("resourceID")
            val version = it.string("version")
            if (resourceID != null && version != null) Revision(resourceID, version) else null
        } ?: return null
        val approval = (root["pendingApproval"] as? JsonObject)?.let { obj ->
            val callID = obj.string("callID") ?: return@let null
            val presentation = (obj["presentation"] as? JsonObject)?.let { value ->
                val riskArray = value["riskLabels"] as? JsonArray
                val risks = riskArray?.mapNotNull { element ->
                    (element as? JsonPrimitive)?.takeIf { it.isString }?.content
                        ?.takeIf { it.length in 1..64 }
                }?.takeIf { it.size == riskArray.size && it.size <= 32 }
                ApprovalPresentationWire(value.string("status"), value.string("generation"),
                    value.string("tool"), value.string("effect"), value.bool("isSideEffecting"), risks,
                    value.string("requestedScope"), value.string("grantScope"),
                    value.bool("workspaceVerified"), value.string("descriptorIdentity"),
                    value.string("detailStatus"), value["actionDetails"] as? JsonObject)
            }
            PendingApprovalWire(
                callID = callID,
                tool = obj.string("tool") ?: "",
                reason = obj.string("reason") ?: "",
                requestedAt = obj.string("requestedAt") ?: "",
                generation = obj.string("generation"),
                presentation = presentation,
            )
        }
        val approvalRevision = (root["approvalRevision"] as? JsonObject)?.let {
            val resourceID = it.string("resourceID")
            val version = it.string("version")
            if (resourceID != null && version != null) Revision(resourceID, version) else null
        }
        val inputs = (root["pendingInputs"] as? JsonArray).orEmpty().mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val id = obj.string("inputID") ?: return@mapNotNull null
            val version = obj.string("inputVersion") ?: return@mapNotNull null
            PendingInputWire(
                id = id,
                position = obj.long("position") ?: 0L,
                status = when (obj.string("status")) {
                    "queued" -> PendingInputStatusUi.QUEUED
                    "promoting" -> PendingInputStatusUi.PROMOTING
                    "steerPending" -> PendingInputStatusUi.STEER_PENDING
                    "consumed" -> PendingInputStatusUi.CONSUMED
                    "cancelled" -> PendingInputStatusUi.CANCELLED
                    else -> PendingInputStatusUi.QUEUED
                },
                mode = if (obj.string("mode") == "steer") {
                    RunningInputModeUi.STEER
                } else {
                    RunningInputModeUi.QUEUE
                },
                inputVersion = version,
                // Queue-content members are honest nullables: a legacy page
                // without them keeps the row UNREAD (never a blank slot that
                // claims completeness).
                preview = obj.string("preview"),
                previewComplete = obj.bool("previewComplete"),
                contentBytes = obj.long("contentBytes"),
                executionModeRaw = obj.string("executionMode"),
            )
        }
        val queueRevision = (root["queueRevision"] as? JsonObject)?.let {
            val resourceID = it.string("resourceID")
            val version = it.string("version")
            if (resourceID != null && version != null) Revision(resourceID, version) else null
        }
        return SnapshotPage(
            runID = runID,
            durableState = durableState,
            revision = revision,
            isTerminal = root.bool("isTerminal") ?: (durableState in ThreadProjectionBuilder.TERMINAL_STATES),
            conversationID = root.string("conversationID"),
            pendingApproval = approval,
            approvalRevision = approvalRevision,
            pendingInputs = inputs,
            queueRevision = queueRevision,
            durableWatermark = root.long("durableWatermark") ?: 0L,
            // Live text members are honest nullables: a missing member is
            // unknown, never an empty answer. The native page emits them for
            // every owned run and drops them only under its strict frame
            // budget; the decoder mirrors that exactly.
            liveOwner = root.bool("liveOwner") ?: false,
            answerText = root.string("answerText"),
            answerComplete = root.bool("answerComplete") ?: false,
            answerContinuationHandle = root.string("answerContinuationHandle"),
            reasoningText = root.string("reasoningText"),
            reasoningComplete = root.bool("reasoningComplete") ?: false,
            reasoningContinuationHandle = root.string("reasoningContinuationHandle"),
            answerBaseSequence = root.long("answerBaseSequence"),
            answerDurableSequence = root.long("answerDurableSequence"),
            reasoningBaseSequence = root.long("reasoningBaseSequence"),
            reasoningDurableSequence = root.long("reasoningDurableSequence"),
            textRevision = root.long("textRevision"),
            // The native page emits `policyRevision` as an object OR an
            // explicit null (temporary run / no durable row). Only the
            // object form yields a CAS identity; JSON null and absence both
            // decode to null — never a synthesized version.
            policyRevision = (root["policyRevision"] as? JsonObject)?.let {
                val resourceID = it.string("resourceID")
                val version = it.string("version")
                if (resourceID != null && version != null) Revision(resourceID, version) else null
            },
            goalReviewRaw = root.string("goalReview"),
            checkpointReason = root.string("checkpointReason"),
            pendingInputsTruncated = root.bool("pendingInputsTruncated"),
            conversationModeRaw = root.string("conversationMode"),
            durableTerminal = root.bool("durableTerminal"),
            terminalDispositionRaw = root.string("terminalDisposition"),
            liveOwnerPresent = (root["liveOwner"] as? JsonPrimitive)
                ?.takeIf { !it.isString }?.booleanOrNull != null,
            snapshotSchema = root.string("schema"),
            isTerminalPresent = (root["isTerminal"] as? JsonPrimitive)
                ?.takeIf { !it.isString }?.booleanOrNull != null,
            durableTerminalPresent = (root["durableTerminal"] as? JsonPrimitive)
                ?.takeIf { !it.isString }?.booleanOrNull != null,
            durableWatermarkPresent = (root["durableWatermark"] as? JsonPrimitive)
                ?.takeIf { !it.isString }?.longOrNull != null,
            pendingApprovalExplicitlyAbsent = root["pendingApproval"] is kotlinx.serialization.json.JsonNull,
            stopSettlement = root["stopSettlement"] as? JsonObject,
            currentOwnerPhase = (root["currentOwnerPhase"] as? JsonPrimitive)
                ?.takeIf { it.isString }?.contentOrNull,
            currentLiveProducer = (root["currentLiveProducer"] as? JsonPrimitive)
                ?.takeIf { !it.isString }?.booleanOrNull,
            liveStateName = root.string("stateName"),
            usage = decodeSnapshotUsage(root["usage"] as? JsonObject),
        )
    }

    /** Decodes `RuntimeFacadeRunEvents`'s `usage{recent,totalInput,totalOutput,
     * truncated}` object. Counts are non-negative and Int-bounded; a malformed
     * required total drops the member (honest absence, never zero-filled). */
    private fun decodeSnapshotUsage(obj: JsonObject?): SnapshotUsageWire? {
        obj ?: return null
        val totalInput = obj.long("totalInput")?.takeIf { it in 0..Int.MAX_VALUE.toLong() }?.toInt()
            ?: return null
        val totalOutput = obj.long("totalOutput")?.takeIf { it in 0..Int.MAX_VALUE.toLong() }?.toInt()
            ?: return null
        fun count(value: JsonElement?): Int? = (value as? JsonPrimitive)
            ?.takeUnless { it.isString }?.longOrNull
            ?.takeIf { it in 0..Int.MAX_VALUE.toLong() }?.toInt()
        val recent = (obj["recent"] as? JsonArray).orEmpty().takeLast(16).mapNotNull { element ->
            val row = element as? JsonObject ?: return@mapNotNull null
            SnapshotUsageRecordWire(
                inputTokens = count(row["inputTokens"]) ?: return@mapNotNull null,
                outputTokens = count(row["outputTokens"]) ?: return@mapNotNull null,
                estimated = row.bool("estimated") ?: false,
                cacheReadTokens = count(row["cacheReadTokens"]),
                reasoningTokens = count(row["reasoningTokens"]),
                totalDurationMs = count(row["totalDurationMs"]),
            )
        }
        return SnapshotUsageWire(
            totalInput = totalInput,
            totalOutput = totalOutput,
            recent = recent,
            truncated = obj.bool("truncated") ?: false,
        )
    }

    /** One `conversation.get.detail` reply page (closed members; the
     * additive ROUNDS 2/3 read). `content` is a valid UTF-8 substring of
     * the canonical durable-row JSON at exact byte boundaries; ONLY
     * `nextOffset` drives continuation. A malformed member decodes to null
     * and the reader treats that as a typed failure (never a partial
     * publish). */
    class DetailPage(
        val kind: String,
        val id: String,
        val statusRaw: String,
        val revision: Long?,
        val digest: String,
        val encoding: String,
        val offset: Long,
        val nextOffset: Long,
        val totalBytes: Long,
        val truncated: Boolean,
        val content: String,
        val revisionResourceID: String?,
        val revisionVersion: String?,
        val planDigest: String?,
        val isDecisionComplete: Boolean?,
    )

    /** Decodes the `detail` member out of a `conversation.get` reply. */
    fun decodeDetailPage(value: JsonElement): DetailPage? {
        val root = value as? JsonObject ?: return null
        val detail = root["detail"] as? JsonObject ?: return null
        val kind = detail.string("kind") ?: return null
        if (kind != "goal" && kind != "plan" && kind != "checklist" &&
            kind != "pendingInput") return null
        val id = detail.string("id") ?: return null
        val digest = detail.string("digest") ?: return null
        if (!digest.matches(Regex("[0-9a-f]{64}")) || detail.string("encoding") != "json-utf8") return null
        val offset = detail.long("offset") ?: return null
        val nextOffset = detail.long("nextOffset") ?: return null
        val totalBytes = detail.long("totalBytes") ?: return null
        if (offset < 0 || nextOffset < offset || totalBytes < nextOffset) return null
        val content = detail.string("content") ?: return null
        return DetailPage(
            kind = kind,
            id = id,
            statusRaw = detail.string("status") ?: "",
            revision = detail.long("revision"),
            digest = digest,
            encoding = "json-utf8",
            offset = offset,
            nextOffset = nextOffset,
            totalBytes = totalBytes,
            truncated = detail.bool("truncated") ?: false,
            content = content,
            revisionResourceID = detail.string("revisionResourceID"),
            revisionVersion = detail.string("revisionVersion"),
            planDigest = detail.string("planDigest"),
            isDecisionComplete = detail.bool("isDecisionComplete"),
        )
    }

    /** Reconstruct the projected queue row from the fully accumulated
     * `detail{kind:"pendingInput"}` byte-exact chain (only ever called on
     * a COMPLETE digest-verified assembly). Strict: the row id must match
     * the page identity, the native CAS pair (`pendingInput.<UPPER uuid>`
     * + updatedAt-derived `inputVersion`) must agree between the page
     * members and the row document, and content/status/mode/executionMode
     * must be REAL members. Any mismatch decodes to null — a partial or
     * foreign document never reaches the editor, and nothing here guesses
     * queue bytes. */
    fun decodePendingInputBodyRow(
        json: JsonObject,
        pageID: String,
        pageRevisionResourceID: String?,
        pageRevisionVersion: String?,
    ): PendingInputBodyRow? {
        val id = json.string("id") ?: return null
        if (id != pageID) return null
        val content = json.string("content") ?: return null
        val status = json.string("status") ?: return null
        val mode = json.string("mode") ?: return null
        val executionMode = json.string("executionMode") ?: return null
        val inputVersion = json.string("inputVersion") ?: return null
        if (pageRevisionVersion != null && pageRevisionVersion != inputVersion) return null
        if (pageRevisionResourceID != null &&
            pageRevisionResourceID != pendingInputResourceID(id)) return null
        return PendingInputBodyRow(
            id = id,
            content = content,
            statusRaw = status,
            modeRaw = mode,
            executionModeRaw = executionMode,
            inputVersion = inputVersion,
        )
    }

    /** One proven-complete durable queue row (editor hydration input). */
    class PendingInputBodyRow(
        val id: String,
        val content: String,
        val statusRaw: String,
        val modeRaw: String,
        val executionModeRaw: String,
        val inputVersion: String,
    )

    /** Reconstruct the ORIGINAL durable goal row from the fully accumulated
     * canonical JSON (only ever called on a COMPLETE byte-exact chain).
     * Strict: the row identity/objective/status must exist; a foreign or
     * partial document decodes to null. Absent optional members stay null
     * (distinct from empty), per the row's real shape. No `checks` field
     * exists on the goal by contract — nothing is synthesized here. */
    fun decodeGoalDetailRow(json: JsonObject): GoalDetailUi? {
        val id = json.string("id") ?: return null
        val objective = json.string("objective") ?: return null
        val statusRaw = json.string("status") ?: return null
        val criteria = (json["acceptanceCriteria"] as? JsonArray).orEmpty().mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val cid = obj.string("id") ?: return@mapNotNull null
            GoalCriterionRowUi(
                id = cid,
                text = obj.string("text") ?: "",
                isSatisfied = obj.bool("isSatisfied") ?: false,
                evidenceIDs = (obj["evidenceIDs"] as? JsonArray)
                    ?.mapNotNull { (it as? kotlinx.serialization.json.JsonPrimitive)?.content }
                    ?: emptyList(),
                requiresUserConfirmation = obj.bool("requiresUserConfirmation") ?: false,
            )
        }
        val steps = (json["steps"] as? JsonArray).orEmpty().mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val sid = obj.string("id") ?: return@mapNotNull null
            GoalStepRowUi(
                id = sid,
                title = obj.string("title") ?: "",
                detail = obj.string("detail") ?: "",
                statusRaw = obj.string("status") ?: "pending",
                order = obj.long("order")?.toInt() ?: 0,
            )
        }
        val evidence = (json["evidence"] as? JsonArray).orEmpty().mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val eid = obj.string("id") ?: return@mapNotNull null
            GoalEvidenceRowUi(
                id = eid,
                kindRaw = obj.string("kind") ?: "",
                reference = obj.string("reference") ?: "",
                summary = obj.string("summary") ?: "",
                fingerprint = obj.string("fingerprint"),
            )
        }
        val progress = json["progress"] as? JsonObject
        val budgets = json["budgets"] as? JsonObject
        return GoalDetailUi(
            id = id,
            objective = objective,
            statusRaw = statusRaw,
            revision = json.long("revision")?.toInt(),
            sourcePlanID = json.string("sourcePlanID"),
            sourcePlanDigest = json.string("sourcePlanDigest"),
            criteria = criteria,
            steps = steps.sortedBy { it.order },
            evidence = evidence,
            blockingConditions = (json["blockingConditions"] as? JsonArray)
                ?.mapNotNull { (it as? kotlinx.serialization.json.JsonPrimitive)?.content },
            stoppingConditions = (json["stoppingConditions"] as? JsonArray)
                ?.mapNotNull { (it as? kotlinx.serialization.json.JsonPrimitive)?.content },
            maxCycles = budgets?.long("maxCycles")?.toInt(),
            maxModelCalls = budgets?.long("maxModelCalls")?.toInt(),
            cycleCount = progress?.long("cycleCount")?.toInt() ?: 0,
            modelCallCount = progress?.long("modelCallCount")?.toInt() ?: 0,
            totalIterationCount = progress?.long("totalIterationCount")?.toInt() ?: 0,
        )
    }

    /** Reconstruct the ORIGINAL durable plan row (same rules as the goal
     * row: complete chain only, strict identity, absent ≠ empty). */
    fun decodePlanDetailRow(json: JsonObject): PlanDetailUi? {
        val id = json.string("id") ?: return null
        val revision = json.long("revision")?.toInt() ?: return null
        val statusRaw = json.string("status") ?: return null
        val sections = (json["sections"] as? JsonArray).orEmpty().mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val sid = obj.string("id") ?: return@mapNotNull null
            PlanSectionRowUi(
                id = sid,
                title = obj.string("title") ?: "",
                body = obj.string("body") ?: "",
                order = obj.long("order")?.toInt() ?: 0,
            )
        }
        val assumptions = (json["assumptions"] as? JsonArray).orEmpty().mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val aid = obj.string("id") ?: return@mapNotNull null
            PlanAssumptionRowUi(
                id = aid,
                text = obj.string("text") ?: "",
                isAccepted = obj.bool("isAccepted") ?: false,
            )
        }
        val risks = (json["risks"] as? JsonArray).orEmpty().mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val rid = obj.string("id") ?: return@mapNotNull null
            PlanRiskRowUi(
                id = rid,
                text = obj.string("text") ?: "",
                mitigation = obj.string("mitigation"),
                severityRaw = obj.string("severity") ?: "",
            )
        }
        val criteria = (json["acceptanceCriteria"] as? JsonArray).orEmpty().mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val cid = obj.string("id") ?: return@mapNotNull null
            PlanCriterionRowUi(
                id = cid,
                text = obj.string("text") ?: "",
                verification = obj.string("verification") ?: "",
            )
        }
        return PlanDetailUi(
            id = id,
            revision = revision,
            statusRaw = statusRaw,
            title = json.string("title") ?: "",
            summary = json.string("summary") ?: "",
            sections = sections.sortedBy { it.order },
            assumptions = assumptions,
            risks = risks,
            criteria = criteria,
            digest = json.string("digest"),
        )
    }

    /** Reconstruct the ORIGINAL durable checklist row from its canonical
     * JSON (complete byte-exact chain only). The body carries NO id field;
     * identity travels the reply-level `detail.id` (the real runID) and the
     * body's `runID`/`revision` must agree with the proven page — any
     * mismatch decodes to null (typed failure, never a merged snapshot).
     * Original step statuses are preserved verbatim (completed stays
     * distinct from cancelled). */
    fun decodeChecklistDetailRow(
        json: JsonObject,
        pageRunID: String,
        pageRevision: Long?,
        pageStatusRaw: String,
    ): ChecklistDetailUi? {
        val bodyRunID = json.string("runID") ?: return null
        if (bodyRunID != pageRunID) return null
        val revision = json.long("revision")?.toInt() ?: return null
        if (pageRevision != null && pageRevision.toInt() != revision) return null
        val steps = (json["steps"] as? JsonArray).orEmpty().mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val sid = obj.string("id") ?: return@mapNotNull null
            val statusRaw = obj.string("status") ?: return@mapNotNull null
            val status = ChecklistStepStatusUi.entries.firstOrNull { it.swiftRaw == statusRaw }
                ?: return@mapNotNull null
            ChecklistStepUi(
                id = sid,
                title = obj.string("title") ?: "",
                status = status,
                evidence = (obj["evidence"] as? JsonArray)
                    ?.mapNotNull { (it as? JsonPrimitive)?.content }
                    ?: emptyList(),
            )
        }
        return ChecklistDetailUi(
            runID = bodyRunID,
            revision = revision,
            title = json.string("title") ?: "",
            statusRaw = pageStatusRaw,
            steps = steps,
            wasReset = json.bool("wasReset") ?: false,
        )
    }

    fun decodePrepared(value: JsonElement): Prepared? {
        val root = value as? JsonObject ?: return null
        val runID = root.string("runID") ?: return null
        val conversationID = root.string("conversationID") ?: return null
        val revision = decodeRevision(root)
        return Prepared(
            conversationID = conversationID,
            runID = runID,
            resourceID = revision?.resourceID ?: "run.$runID",
            version = revision?.version ?: "",
        )
    }

    /**
     * Reads the REAL run identities from the non-terminal `prepared` effect
     * emitted by the run domain AFTER its atomic launch commit. The frozen
     * producer carries them in the bounded `detail` map:
     * `conversationID`, `runID`, `resourceID` (`run.<uuid>`), `version`
     * (`floe.run-row.v1` state token). The terminal `accepted` deliberately
     * carries no value, so this frame is the only correct source of the
     * minted identities.
     */
    fun preparedFromEffect(detail: Map<String, String>): Prepared? {
        val runID = detail["runID"]?.takeIf { it.isNotBlank() } ?: return null
        val conversationID = detail["conversationID"]?.takeIf { it.isNotBlank() } ?: return null
        val resourceID = detail["resourceID"]?.takeIf { it.isNotBlank() } ?: "run.$runID"
        val version = detail["version"] ?: ""
        return Prepared(conversationID, runID, resourceID, version)
    }

    /**
     * The EXACT frozen `run.start` payload (`RunStartQuery.allowedKeys`):
     * `{goal,mode,providerID,modelID,stagedAttachments,…}` — closed keys.
     *
     * * `mode` is the ORIGINAL `RunLaunchMode` vocabulary `chat|plan|goal`;
     *   the composer's AGENT and CHAT both mean the ordinary chat-capable
     *   turn, while PLAN/GOAL keep their own spellings.
     * * `executionMode` is the additive, OPTIONAL provenance member. It is
     *   present only when the App really holds an explicit selection: either
     *   the durable per-conversation composer choice ([persistedModeRaw], the
     *   same `TaskContinuityPreferences` record restored on reopen) agrees
     *   with this launch, or the mode is CHAT — which can never be the
     *   untouched Agent default. An absent member stays NULL in native
     *   storage (legacy/unlabeled), never a fabricated Agent choice, and old
     *   callers (`run.startTask`, meeting assistant) keep their exact bytes.
     *   PLAN/GOAL remain exact in `conversation_mode` even when the member is
     *   absent.
     * * CHAT is a normal task-authorized turn: it does NOT send an empty
     *   `toolCeiling`. Ordinary text/voice Chat and Agent share the persisted
     *   task policy, tool availability and approvals; only Plan's read-only
     *   projection and the separate temporary ceiling narrow the toolchain.
     * * `providerID` + `modelID` are REQUIRED native UUIDs; the App sends the
     *   real selected model's provider/model identities (never a default or a
     *   fabricated id).
     * * No `workspaceID`/`temporaryIncarnation` key exists in this grammar —
     *   the previous App invented both and native rejected the whole
     *   payload. Temporary launches travel the dedicated `temp.*` surface.
     */
    fun runStartPayload(request: RunLaunchRequest,
                        stagedHandles: List<String>,
                        persistedModeRaw: String? = null): JsonObject {
        val members = mutableMapOf<String, JsonElement>(
            "goal" to JsonPrimitive(request.goalText),
            "mode" to JsonPrimitive(runLaunchMode(request.executionMode)),
            "stagedAttachments" to JsonArray(stagedHandles.map { JsonPrimitive(it) }),
        )
        request.providerId?.let { members["providerID"] = JsonPrimitive(it) }
        request.modelId?.let { members["modelID"] = JsonPrimitive(it) }
        // Presence-based provenance. A stored composer choice that matches
        // this launch is the user's real selection (AGENT included); CHAT is
        // inherently a selection because the untouched default is AGENT.
        // Everything else stays absent, so native records NULL — never a
        // claimed Agent — and a temporary session invents nothing here.
        val declaredMode = when {
            persistedModeRaw != null && persistedModeRaw == request.executionMode.swiftRaw ->
                request.executionMode.swiftRaw
            request.executionMode == AgentExecutionModeUi.CHAT ->
                AgentExecutionModeUi.CHAT.swiftRaw
            else -> null
        }
        if (declaredMode != null && request.temporaryIncarnationId == null) {
            members["executionMode"] = JsonPrimitive(declaredMode)
            if (declaredMode == AgentExecutionModeUi.CHAT.swiftRaw) {
                request.chatReasoning?.let { members["chatReasoning"] = JsonPrimitive(it.swiftRaw) }
            }
        }
        // The Home draft-task policy for the FIRST fresh launch of a new
        // ordinary conversation (⇄ persisted atomically with the launch by
        // the native C1). Absent key = the ORIGINAL native default (.ask);
        // recovery/notification keep their existing defaults (never sent).
        request.approvalMode?.let { members["approvalMode"] = JsonPrimitive(it.swiftRaw) }
        // Structured thread GoalBuilder definition (approved additive
        // `goalDefinition` key; mode goal only — the caller contract is the
        // host's createGoal path). Closed members mirror
        // `RunStartQuery.goalDefinitionKeys`; empty criteria arrays stay
        // ABSENT (the ORIGINAL native default-criterion rule is Swift-side,
        // never composed here). Bounds are the native parser's; the host
        // refuses an over-budget producer BEFORE dispatch.
        request.goalDefinition?.let { definition ->
            val objective = definition.objective.trim()
            if (objective.isNotEmpty() && request.executionMode == AgentExecutionModeUi.GOAL) {
                val goalMembers = mutableMapOf<String, JsonElement>(
                    "objective" to JsonPrimitive(objective),
                )
                definition.boundedCriteria()?.let {
                    goalMembers["criteria"] = JsonArray(it.map { v -> JsonPrimitive(v) })
                }
                definition.boundedBlockingConditions()?.let {
                    goalMembers["blockingConditions"] = JsonArray(it.map { v -> JsonPrimitive(v) })
                }
                definition.boundedStoppingConditions()?.let {
                    goalMembers["stoppingConditions"] = JsonArray(it.map { v -> JsonPrimitive(v) })
                }
                members["goalDefinition"] = JsonObject(goalMembers)
            }
        }
        return JsonObject(members)
    }

    /** ⇄ RunLaunchMode raw (chat|plan|goal). */
    internal fun runLaunchMode(mode: AgentExecutionModeUi): String = when (mode) {
        AgentExecutionModeUi.AGENT, AgentExecutionModeUi.CHAT -> "chat"
        AgentExecutionModeUi.PLAN -> "plan"
        AgentExecutionModeUi.GOAL -> "goal"
    }

    /**
     * `run.queue` payload (allowedKeys `content,mode,selectedModelID,
     * stagedAttachments,executionMode`). `run.queue` enqueues a NEW durable
     * pending row; an `inputID` key is not part of this grammar (the
     * previous App sent the RUN id under it, which native rejected).
     *
     * G04R2 queue-input repair: the composer's REAL execution mode rides
     * the payload so the durable row owns it (iOS parity) and the native
     * terminal drain launches exactly the queued mode instead of a silent
     * default. Native keeps the historical `agent` default for an absent
     * key, so the grammar stays additive. The member's PRESENCE is also the
     * row's explicit-provenance source: the drain persists it on the run
     * (an old envelope without the key stays NULL, never a claimed Agent).
     */
    fun runningInputPayload(request: RunningInputRequest, stagedHandles: List<String>): JsonObject {
        val members = mutableMapOf<String, JsonElement>(
            "content" to JsonPrimitive(request.content),
            "mode" to JsonPrimitive(RunningInputModeUi.QUEUE.swiftRaw),
            "executionMode" to JsonPrimitive(request.executionMode.swiftRaw),
        )
        request.modelId?.let { members["selectedModelID"] = JsonPrimitive(it) }
        if (stagedHandles.isNotEmpty()) members["stagedAttachments"] =
            JsonArray(stagedHandles.map { JsonPrimitive(it) })
        return JsonObject(members)
    }

    /**
     * `run.steer` payload (allowedKeys `inputID,expectedState`). `inputID` is
     * the DURABLE PENDING-ROW uuid (never the run id); steer always promotes
     * an already-queued row.
     */
    fun steerPayload(inputID: String, expectedState: String): JsonObject = JsonObject(
        mapOf(
            "inputID" to JsonPrimitive(inputID),
            "expectedState" to JsonPrimitive(expectedState),
        ),
    )

    fun decodeConversationList(value: JsonElement): HistoryPage? {
        val root = value as? JsonObject ?: return null
        val rows = (root["rows"] as? JsonArray)?.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val id = obj.string("conversationID") ?: return@mapNotNull null
            ConversationListItemUi(
                id = id,
                title = obj.string("title") ?: id,
                updatedAtLabel = formatTime(obj.string("updatedAt") ?: ""),
                projectedStateName = obj.string("projectedStateName"),
                isArchived = obj.bool("archived") ?: false,
                archivedAtLabel = obj.string("archivedAt")?.let { formatTime(it) },
            )
        } ?: emptyList()
        return HistoryPage(
            active = rows.filter { !it.isArchived },
            archived = rows.filter { it.isArchived },
        )
    }

    fun decodeSearch(value: JsonElement): List<ConversationListItemUi> =
        ((value as? JsonObject)?.get("rows") as? JsonArray)?.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val id = obj.string("conversationID") ?: return@mapNotNull null
            ConversationListItemUi(
                id = id,
                title = obj.string("conversationTitle") ?: id,
                updatedAtLabel = formatTime(obj.string("createdAt") ?: ""),
                projectedStateName = null,
                isArchived = false,
                archivedAtLabel = null,
                isPinned = obj.bool("pinned") ?: false,
            )
        }?.distinctBy { it.id } ?: emptyList()

    fun decodeSearchSnippets(value: JsonElement): Map<String, String> =
        ((value as? JsonObject)?.get("rows") as? JsonArray)?.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val id = obj.string("conversationID") ?: return@mapNotNull null
            val snippet = obj.string("snippet") ?: return@mapNotNull null
            id to snippet
        }?.toMap().orEmpty()

    /**
     * Decodes the ACTUAL `child.entries` typed page:
     * `{childRunID, entries:[{sequence,kind,payload(JSON string),createdAt}],
     *   hasMore, nextSequence}`. Rows are projected from the entry facts; the
     * previous version always returned an empty row list.
     */
    fun decodeChildDetail(childRunId: String, value: JsonElement?): ChildRunDetailUi {
        val root = value as? JsonObject
        val entries = (root?.get("entries") as? JsonArray).orEmpty()
        val rows = entries.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val sequence = obj.long("sequence") ?: return@mapNotNull null
            val kind = obj.string("kind") ?: return@mapNotNull null
            val payloadRaw = obj.string("payload")
            val payload = payloadRaw?.let {
                try {
                    kotlinx.serialization.json.Json.parseToJsonElement(it) as? JsonObject
                } catch (t: Throwable) {
                    null
                }
            }
            TimelineRowUi.Event(
                RunEventUi(
                    id = "$childRunId:$sequence",
                    runId = childRunId,
                    sequence = sequence.toInt(),
                    kind = when (kind) {
                        "assistantText" -> RunEventKindUi.ASSISTANT_TEXT
                        "reasoning" -> RunEventKindUi.REASONING
                        "terminal" -> RunEventKindUi.TERMINAL
                        "approval" -> RunEventKindUi.APPROVAL
                        "status" -> RunEventKindUi.STATUS
                        "toolRequest" -> RunEventKindUi.TOOL_REQUEST
                        "toolResult" -> RunEventKindUi.TOOL_RESULT
                        "usage" -> RunEventKindUi.USAGE
                        "file" -> RunEventKindUi.FILE
                        "checkpoint" -> RunEventKindUi.CHECKPOINT
                        "autoApproved" -> RunEventKindUi.AUTO_APPROVED
                        "notice" -> RunEventKindUi.NOTICE
                        "error" -> RunEventKindUi.ERROR
                        else -> RunEventKindUi.NOTICE
                    },
                    timeLabel = formatTime(obj.string("createdAt") ?: ""),
                    stateName = payload?.string("state"),
                    statusReason = payload?.string("reason"),
                    message = payload?.string("message"),
                    assistantText = payload?.string("text"),
                    reasoningExcerpt = payload?.string("text"),
                    stopReason = payload?.string("stopReason"),
                    tool = decodeToolEvent(kind, payload),
                ),
            )
        }
        return ChildRunDetailUi(
            childRunId = childRunId,
            title = root?.string("title") ?: childRunId,
            stateName = root?.string("stateName") ?: "unknown",
            rows = rows,
        )
    }

    /**
     * Decodes the ACTUAL `child.list` typed page
     * (`{parentRunID, children:[childJSON], childrenTruncated}`) into the
     * durable child graph rows. No UI-emulated children.
     */
    fun decodeChildList(value: JsonElement?, titleFor: (String) -> String): List<ChildRunUi> {
        val root = value as? JsonObject
        val children = (root?.get("children") as? JsonArray).orEmpty()
        return children.mapNotNull { element ->
            val obj = element as? JsonObject ?: return@mapNotNull null
            val childID = obj.string("childRunID") ?: return@mapNotNull null
            val state = obj.string("state") ?: "unknown"
            ChildRunUi(
                id = childID,
                parentRunId = obj.string("parentRunID") ?: "",
                delegateCallId = "",
                stateName = state,
                stateTitle = titleFor(state),
                isTerminal = obj.bool("terminal") ?: false,
                title = obj.string("taskSummary") ?: titleFor(state),
                summary = obj.string("resultSummary"),
                startedAtLabel = formatTime(obj.string("startedAt") ?: ""),
            )
        }
    }

    /**
     * The ORIGINAL durable AgentState vocabulary. `terminal`/`cancelled`/
     * `succeeded` are NOT native states and must never close a pump.
     */
    fun isTerminalState(state: String): Boolean =
        state in ThreadProjectionBuilder.TERMINAL_STATES

    /** A run may only be pumped while the native engine owns a live window. */
    fun isActiveState(state: String): Boolean =
        state in ThreadProjectionBuilder.ACTIVE_STATES

    /**
     * The durable close boundary: the provider-completion `terminal` event OR
     * a `status` transition to a native terminal state. Failed/checkpointed
     * runs settle through the terminal `status` row (there is no durable
     * `terminal` event on that path).
     */
    fun isTerminalFrame(frame: HostRunEventFrame): Boolean =
        frame.kind == "terminal" ||
            (frame.kind == "status" && frame.payload?.string("state")?.let {
                isTerminalState(it)
            } == true)

    fun isTerminalKind(kind: String): Boolean = kind == "terminal"

    /* -------- closed CAS revision resource identities (native spelling) ----- */

    /** `run.<UPPER uuid>` — Swift `UUID.uuidString` is uppercase. */
    fun runResourceID(runID: String): String = "run.${upperUUID(runID)}"

    /** `conversation.<UPPER uuid>`. */
    fun conversationResourceID(conversationID: String): String =
        "conversation.${upperUUID(conversationID)}"

    /** `pendingInput.<UPPER uuid>`. */
    fun pendingInputResourceID(inputID: String): String = "pendingInput.${upperUUID(inputID)}"

    /** `pendingQueue.<UPPER uuid>`. */
    fun pendingQueueResourceID(conversationID: String): String =
        "pendingQueue.${upperUUID(conversationID)}"

    /** `taskPolicy.<UPPER uuid>` (native `RunWireRevision.taskPolicyResourceID`). */
    fun taskPolicyResourceID(conversationID: String): String =
        "taskPolicy.${upperUUID(conversationID)}"

    /** `approval.<callID>` verbatim (call ids are opaque provider ids). */
    fun approvalResourceID(callID: String): String = "approval.$callID"

    private fun upperUUID(raw: String): String = try {
        java.util.UUID.fromString(raw).toString().uppercase()
    } catch (t: Throwable) {
        raw
    }

    fun exportMarkdown(builder: ThreadProjectionBuilder): String {
        val snapshot = builder.build()
        val out = StringBuilder()
        out.append("# ").append(snapshot.taskTitle).append("\n\n")
        for (row in snapshot.rows) {
            when (row) {
                is TimelineRowUi.UserMessage -> {
                    out.append("**User** ").append(row.message.text).append("\n\n")
                }
                is TimelineRowUi.AssistantMessage -> {
                    out.append(row.text).append("\n\n")
                }
                else -> Unit
            }
        }
        return out.toString()
    }

    fun exportPlainText(builder: ThreadProjectionBuilder): String {
        val snapshot = builder.build()
        val out = StringBuilder()
        for (row in snapshot.rows) {
            when (row) {
                is TimelineRowUi.UserMessage -> out.append(row.message.text).append("\n\n")
                is TimelineRowUi.AssistantMessage -> out.append(row.text).append("\n\n")
                else -> Unit
            }
        }
        return out.toString()
    }

    private fun formatTime(raw: String): String = try {
        if (raw.isEmpty()) ""
        else wireTime.format(Date.from(java.time.Instant.parse(raw)))
    } catch (t: Throwable) {
        raw.take(16)
    }

    private fun JsonObject.string(key: String): String? =
        (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull

    private fun JsonObject.bool(key: String): Boolean? =
        (this[key] as? JsonPrimitive)?.booleanOrNull

    private fun JsonObject.long(key: String): Long? =
        (this[key] as? JsonPrimitive)?.longOrNull
}

/** Per-run workspace file-change receipts (⇄ iOS RunFileChangeList.consume,
 * narrowed to the ANDROID producer vocabulary in
 * `FloeWorkspace/Tools/FileWriteTools.swift`, `FileManageTools.swift` and
 * `WorkspacePublishOutputTool.swift`).
 *
 * The projection never invents a change from model prose, artifact metadata
 * or a workspace path: one change exists only where the run's OWN durable
 * toolResult event carries BOTH `status == "ok"` AND one of the sealed
 * effect receipts, in the exact shapes those tools commit:
 *   * `workspace.createFile`  → `created=<path> bytes=N sha256=… mtime=…`
 *   * `workspace.writeFile`   → `written=<path> bytes=N sha256=… mtime=…`
 *   * `workspace.applyPatch`  → `patched=<path> hunks=N added=N removed=N sha256=…`
 *   * `workspace.moveFile`    → `moved=<from> -> <to>`
 *   * `workspace.copyFile`    → `copied=<from> -> <to>`
 *   * `workspace.deleteFile`  → `deleted=<path> recursive=<bool>`
 *   * `workspace.publishOutput` → `published=…` marks a file THIS run
 *     already changed as delivered (the request path is read from the paired
 *     toolRequest's redacted input arguments). Publishing an existing file
 *     alone is not a workspace write, so it never mints a change row.
 * Anything else — unknown tools, malformed receipts, interrupted results
 * (`status` != "ok"), and the explicit iOS `change=unchanged saved=true`
 * no-op marker — produces nothing. `workspace.createDirectory` also emits a
 * `created=` string; the strict tool gate keeps it out of the FILE change
 * list. Parsed paths are re-validated (relative, no `..`/NUL) before they
 * may render, and they stay DISPLAY-ONLY: no code path turns one into a
 * filesystem read.
 *
 * Merge discipline (mirrors the iOS run-local group): first-seen order is
 * kept; a later receipt for the same path merges into its entry; a delete of
 * a file this run added cancels the entry (net no-op); a move folds the
 * origin entry into the destination (an added origin stays added at the new
 * path). A retried call keeps every genuine earlier receipt: the ledger
 * consumes ALL ok results in sequence order, so an ok result followed by a
 * later failed retry leaves the earlier change visible (⇄ db3d1b4ee). */
internal object RunFileChangeReceipts {

    private const val TOOL_CREATE = "workspace.createFile"
    private const val TOOL_WRITE = "workspace.writeFile"
    private const val TOOL_PATCH = "workspace.applyPatch"
    private const val TOOL_APPEND = "workspace.appendFile"
    private const val TOOL_REPLACE = "workspace.replaceText"
    private const val TOOL_MOVE = "workspace.moveFile"
    private const val TOOL_COPY = "workspace.copyFile"
    private const val TOOL_DELETE = "workspace.deleteFile"
    private const val TOOL_PUBLISH = "workspace.publishOutput"
    private const val TOOL_IMPORT = "workspace.importOutput"

    private val CHANGE_TOOLS = setOf(
        TOOL_CREATE, TOOL_WRITE, TOOL_PATCH, TOOL_APPEND, TOOL_REPLACE,
        TOOL_MOVE, TOOL_COPY, TOOL_DELETE, TOOL_PUBLISH, TOOL_IMPORT,
    )

    /** The explicit no-op write marker honored for shared/legacy receipts. */
    private const val UNCHANGED_MARKER = " change=unchanged saved=true"

    /** All recorded events of ONE run, in stored sequence order. */
    fun changesFor(events: List<RunEventUi>): List<RunFileChangeUi> {
        val publicationPaths = HashMap<String, String>()
        val createOnlyCalls = HashSet<String>()
        val files = LinkedHashMap<String, Entry>()
        fun record(path: String, action: String, tool: String) {
            val key = path
            val existing = files[key]
            if (existing == null) {
                files[key] = Entry(path, action, tool)
                return
            }
            // Merge into the run-local entry (iOS RunFileChangeList.record).
            if (existing.action == RunFileChangeUi.ACTION_ADDED &&
                action == RunFileChangeUi.ACTION_DELETED) {
                files.remove(key)
                return
            }
            existing.action = when {
                action == RunFileChangeUi.ACTION_DELIVERED -> existing.action
                existing.action == RunFileChangeUi.ACTION_ADDED &&
                    action in setOf(RunFileChangeUi.ACTION_EDITED, RunFileChangeUi.ACTION_SAVED) ->
                    existing.action
                existing.action == RunFileChangeUi.ACTION_DELETED &&
                    action == RunFileChangeUi.ACTION_ADDED -> RunFileChangeUi.ACTION_EDITED
                else -> action
            }
        }
        for (event in events) {
            val tool = event.tool ?: continue
            if (tool.toolName !in CHANGE_TOOLS) continue
            when (event.kind) {
                RunEventKindUi.TOOL_REQUEST -> {
                    if (tool.statusRaw != "pending") continue
                    if (tool.toolName == TOOL_PUBLISH) {
                        publicationPath(tool.inputSummary)?.let { publicationPaths[tool.callId] = it }
                    } else if (tool.toolName == TOOL_CREATE) {
                        createOnlyCalls.remove(tool.callId)
                        val args = receiptArguments(tool.inputSummary)
                        val overwrite = args?.get("overwrite")
                        if (args != null && (overwrite == null || overwrite == kotlinx.serialization.json.JsonNull ||
                                (overwrite as? JsonPrimitive)?.booleanOrNull == false)) {
                            createOnlyCalls.add(tool.callId)
                        }
                    }
                }
                RunEventKindUi.TOOL_RESULT -> {
                    if (tool.statusRaw != "ok" || tool.outcomeUnknown) continue
                    val summary = tool.resultSummary ?: continue
                    if (summary.contains(UNCHANGED_MARKER)) continue
                    when (tool.toolName) {
                        TOOL_CREATE -> receiptPath(summary, "created=", " bytes=")
                            ?.let { path ->
                                // Overwrite-enabled saves use the same producer
                                // prefix as insert-only creates, including old receipts.
                                val action = if (tool.callId in createOnlyCalls) RunFileChangeUi.ACTION_ADDED
                                    else RunFileChangeUi.ACTION_SAVED
                                record(path, action, TOOL_CREATE)
                            }
                        TOOL_WRITE -> receiptPath(summary, "written=", " bytes=")
                            ?.let { record(it, RunFileChangeUi.ACTION_EDITED, TOOL_WRITE) }
                        TOOL_PATCH -> receiptPath(summary, "patched=", " hunks=")
                            ?.let { record(it, RunFileChangeUi.ACTION_EDITED, TOOL_PATCH) }
                        TOOL_APPEND, TOOL_REPLACE -> receiptPath(summary, "edited=", " bytes=")
                            ?.let { record(it, RunFileChangeUi.ACTION_EDITED, tool.toolName) }
                        TOOL_DELETE -> receiptPath(summary, "deleted=", " recursive=")
                            ?.let { record(it, RunFileChangeUi.ACTION_DELETED, TOOL_DELETE) }
                        TOOL_MOVE -> {
                            val pair = arrowPair(summary, "moved=") ?: continue
                            // Fold the origin entry into the destination: an
                            // added origin stays added at its new path.
                            val origin = pair.first
                            val target = pair.second
                            val previous = files.remove(origin)
                            if (previous != null && origin != target) {
                                val carried = if (previous.action == RunFileChangeUi.ACTION_ADDED)
                                    RunFileChangeUi.ACTION_ADDED else RunFileChangeUi.ACTION_MOVED
                                val merged = files[target]
                                if (merged == null) {
                                    files[target] = Entry(target, carried, TOOL_MOVE)
                                } else {
                                    merged.action = carried
                                }
                            } else {
                                record(target, RunFileChangeUi.ACTION_MOVED, TOOL_MOVE)
                            }
                        }
                        TOOL_COPY -> {
                            val pair = arrowPair(summary, "copied=") ?: continue
                            // The destination did not exist before the run:
                            // the copy genuinely added it.
                            record(pair.second, RunFileChangeUi.ACTION_ADDED, TOOL_COPY)
                        }
                        TOOL_PUBLISH -> {
                            if (!summary.startsWith("published=")) continue
                            val requested = publicationPaths.remove(tool.callId) ?: continue
                            // Delivering an already-changed file: mark it; a
                            // bare publish of an untouched file is not a write.
                            if (files.containsKey(requested)) {
                                record(requested, RunFileChangeUi.ACTION_DELIVERED, TOOL_PUBLISH)
                            }
                        }
                        TOOL_IMPORT -> {
                            // A verified non-overwriting output import genuinely
                            // ADDS a new workspace file; the source output is
                            // preserved and never re-listed as a workspace path.
                            val path = importOutputPath(summary) ?: continue
                            record(path, RunFileChangeUi.ACTION_ADDED, TOOL_IMPORT)
                        }
                    }
                }
                else -> Unit
            }
        }
        return files.values.map { RunFileChangeUi("path:${it.path}", it.path, it.action, it.tool) }
    }

    private class Entry(val path: String, var action: String, val tool: String)

    /** `<prefix><path><delimiter>…` → the validated display path, else null. */
    private fun receiptPath(summary: String, prefix: String, delimiter: String): String? {
        if (!summary.startsWith(prefix)) return null
        val end = summary.indexOf(delimiter, startIndex = prefix.length)
        if (end < 0) return null
        return displayPath(summary.substring(prefix.length, end))
    }

    /** `<prefix><from> -> <to>[ network=true]` → the validated pair. */
    private fun arrowPair(summary: String, prefix: String): Pair<String, String>? {
        if (!summary.startsWith(prefix)) return null
        val body = summary.substring(prefix.length)
        val split = body.lastIndexOf(" -> ")
        if (split < 0) return null
        val from = displayPath(body.substring(0, split)) ?: return null
        var to = body.substring(split + 4)
        val network = to.indexOf(" network=true")
        if (network >= 0) to = to.substring(0, network)
        val target = displayPath(to) ?: return null
        return from to target
    }

    /** The redacted publish arguments (`{"path":"…"}`) → the request path. */
    private fun publicationPath(inputSummary: String?): String? {
        val parsed = receiptArguments(inputSummary) ?: return null
        val path = (parsed["path"] as? JsonPrimitive)
            ?.takeIf { it.isString }?.contentOrNull ?: return null
        return displayPath(path)
    }

    private fun receiptArguments(inputSummary: String?): JsonObject? = inputSummary?.let { raw ->
        runCatching { kotlinx.serialization.json.Json.parseToJsonElement(raw) as? JsonObject }.getOrNull()
    }

    /**
     * Strictly validates the `workspace.importOutput` JSON receipt
     * (`{importedPath,sourceRunID,outputID,sha256,byteCount,sourcePreserved:true}`
     * plus optional `mimeType`). Any missing/foreign/malformed proof refuses
     * rather than rendering a fabricated file change.
     */
    private fun importOutputPath(summary: String): String? {
        val obj = receiptArguments(summary) ?: return null
        val allowed = setOf(
            "importedPath", "sourceRunID", "outputID", "sha256",
            "byteCount", "sourcePreserved", "mimeType",
        )
        if (!obj.keys.all { it in allowed }) return null
        fun string(key: String): String? = (obj[key] as? JsonPrimitive)
            ?.takeIf { it.isString }?.contentOrNull
        val path = string("importedPath")?.takeIf {
            it == it.trim() && '\\' !in it && !it.startsWith('/')
        } ?: return null
        string("sourceRunID")
            ?.let { runCatching { java.util.UUID.fromString(it) }.getOrNull() } ?: return null
        string("outputID")?.takeIf { it.matches(Regex("[0-9a-f]{64}")) } ?: return null
        string("sha256")?.takeIf { it.matches(Regex("[0-9a-f]{64}")) } ?: return null
        val bytes = (obj["byteCount"] as? JsonPrimitive)?.takeUnless { it.isString }
            ?.longOrNull?.takeIf { it > 0 } ?: return null
        val preserved = (obj["sourcePreserved"] as? JsonPrimitive)?.takeUnless { it.isString }
            ?.booleanOrNull == true
        if (!preserved) return null
        val mime = obj["mimeType"]
        if (mime != null && mime !is kotlinx.serialization.json.JsonNull && string("mimeType") == null) return null
        return displayPath(path)
    }

    /** Defense-in-depth display validation (⇄ iOS RunFileChangeList
     * .relativePath): relative, no `..`/`.` litter, no NUL, non-empty.
     * A receipt that cannot produce a clean display path never renders. */
    private fun displayPath(raw: String): String? {
        if (raw.isEmpty() || raw.startsWith("/") || raw.startsWith("~") ||
            raw.contains('\u0000')) return null
        val pieces = raw.split('/').filter { it.isNotEmpty() && it != "." }
        if (pieces.isEmpty() || pieces.any { it == ".." }) return null
        return pieces.joinToString("/")
    }
}

class HistoryPage(
    val active: List<com.floe.android.feature.conversation.ConversationListItemUi>,
    val archived: List<com.floe.android.feature.conversation.ConversationListItemUi>,
)
