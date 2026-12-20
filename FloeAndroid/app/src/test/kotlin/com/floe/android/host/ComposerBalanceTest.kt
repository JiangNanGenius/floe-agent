// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host

import com.floe.android.feature.conversation.ComposerBalanceBadgeKind
import com.floe.android.feature.conversation.ModelOptionUi
import com.floe.android.host.balance.BalanceAccount
import com.floe.android.host.balance.BalanceItem
import com.floe.android.host.balance.BalanceMethod
import com.floe.android.host.balance.BalanceProblem
import com.floe.android.host.balance.BalanceRow
import java.math.BigDecimal
import java.util.Locale
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Focused JVM coverage for P02 composer balance, recent models, real context
 * usage, truncated-answer continuation and output-import receipts. */
class ComposerBalanceTest {
    private val account = BalanceAccount(
        "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", "DeepSeek",
        "https://api.deepseek.com/v1", true, "1")
    private val task = "40000000-0000-0000-0000-000000000001"
    private val run = "40000000-0000-0000-0000-000000000002"
    private val olderRun = "40000000-0000-0000-0000-000000000003"
    private val modelId = "50000000-0000-0000-0000-000000000001"
    private val now = 1_700_000_000_000L

    private fun row(
        method: BalanceMethod? = BalanceMethod.deepSeek,
        items: List<BalanceItem> = listOf(BalanceItem("CNY", "CNY", BigDecimal("12.3456789"))),
        checked: Long? = now,
        problem: BalanceProblem? = null,
        busy: Boolean = false,
        last: Long? = null,
        retryAt: Long = 0,
        thresholds: Map<String, BigDecimal> = emptyMap(),
        enabled: Boolean = true,
    ) = BalanceRow(
        account = account.copy(enabled = enabled),
        method = method,
        items = items,
        checked = checked,
        problem = problem,
        busy = busy,
        last = last,
        retryAt = retryAt,
        thresholds = thresholds,
    )

    @Test
    fun badgeHonorsOptInDisableAndPrivacyMask() {
        val locale = Locale.US
        assertFalse(ComposerBalanceProjection.badge(null, hidden = false, now = now, locale = locale).enabled)
        assertEquals(ComposerBalanceBadgeKind.PLAIN,
            ComposerBalanceProjection.badge(row(method = null), hidden = false, now = now, locale = locale).kind)
        assertFalse(ComposerBalanceProjection.badge(row(enabled = false), hidden = false, now = now, locale = locale).enabled)

        val visible = ComposerBalanceProjection.badge(row(), hidden = false, now = now, locale = locale)
        assertEquals(ComposerBalanceBadgeKind.AMOUNT, visible.kind)
        assertEquals("¥12.345679", visible.value)
        assertFalse(visible.warning)
        assertFalse(visible.prefixLast)

        val hidden = ComposerBalanceProjection.badge(row(), hidden = true, now = now, locale = locale)
        assertEquals(ComposerBalanceBadgeKind.HIDDEN, hidden.kind)
        assertEquals("••••", hidden.value)
        assertFalse(hidden.warning)
    }

    @Test
    fun badgeFiltersExpiredWindowsAndFlagsStaleLowAndFailedReads() {
        val locale = Locale.US
        val expired = BalanceItem("5h", "count", BigDecimal(1), BigDecimal(100), resetAt = now - 1)
        val active = BalanceItem("7d", "count", BigDecimal(5), BigDecimal(100), resetAt = now + 60_000)
        val percent = ComposerBalanceProjection.badge(
            row(method = BalanceMethod.kimiCode, items = listOf(expired, active)),
            hidden = false, now = now, locale = locale)
        assertEquals(ComposerBalanceBadgeKind.PERCENT, percent.kind)
        assertEquals("5%", percent.value)
        assertTrue(percent.warning)

        val stale = ComposerBalanceProjection.badge(
            row(checked = now - 600_001), hidden = false, now = now, locale = locale)
        assertTrue(stale.prefixLast)
        assertFalse(stale.warning)

        val low = ComposerBalanceProjection.badge(
            row(thresholds = mapOf("CNY" to BigDecimal(20))), hidden = false, now = now, locale = locale)
        assertTrue(low.warning)

        val failed = ComposerBalanceProjection.badge(
            row(items = emptyList(), checked = null, problem = BalanceProblem.NETWORK),
            hidden = false, now = now, locale = locale)
        assertEquals(ComposerBalanceBadgeKind.FAILED, failed.kind)
        assertTrue(failed.warning)

        val busy = ComposerBalanceProjection.badge(
            row(items = emptyList(), checked = null, busy = true),
            hidden = false, now = now, locale = locale)
        assertEquals(ComposerBalanceBadgeKind.CHECKING, busy.kind)
        assertTrue(busy.busy)
    }

    @Test
    fun detailsRespectManualCooldownAndKeepLastSuccessOnNetworkFailure() {
        val details = ComposerBalanceProjection.details(
            row(last = now - 5_000, problem = BalanceProblem.NETWORK),
            hidden = false, now = now, locale = Locale.US)
        assertTrue(details.enabled)
        assertEquals(25, details.cooldownSeconds)
        assertEquals("NETWORK", details.problemRaw)
        assertEquals(1, details.items.size)
        assertNotNull(details.checkedAtLabel)
        assertTrue("A failed refresh must label cached amounts as stale", details.stale)
    }

    @Test
    fun modelUsageRecordsBoundedOrderedHistoryAndBuildsFrequentThenRecentShortcuts() {
        val a = "50000000-0000-0000-0000-00000000000a"
        val b = "50000000-0000-0000-0000-00000000000b"
        val c = "50000000-0000-0000-0000-00000000000c"
        val d = "50000000-0000-0000-0000-00000000000d"
        val e = "50000000-0000-0000-0000-00000000000e"
        var history = emptyList<String>()
        for (id in listOf(a, b, c, b, d, a, e)) history = ComposerModelUsage.record(id, history)
        // Frequent (>1 pick, max 2) lead, then remaining recent picks up to 4;
        // ineligible/unknown IDs are excluded.
        assertEquals(
            listOf(a.uppercase(), b.uppercase(), e.uppercase(), d.uppercase()),
            ComposerModelUsage.shortcuts(setOf(a, b, c, d, e), history),
        )
        assertEquals(
            listOf(b.uppercase(), c.uppercase()),
            ComposerModelUsage.shortcuts(setOf(b, c), history),
        )
        assertTrue(ComposerModelUsage.shortcuts(emptySet(), history).isEmpty())
        assertTrue(ComposerModelUsage.shortcuts(setOf(a), listOf("not-a-uuid", "also bad")).isEmpty())
        var longHistory = emptyList<String>()
        repeat(40) { index ->
            longHistory = ComposerModelUsage.record(
                "50000000-0000-0000-0000-%012d".format(index), longHistory)
        }
        assertEquals(ComposerModelUsage.MAX_ENTRIES, longHistory.size)
    }

    private fun snapshot(
        state: String = "completed",
        liveOwner: Boolean = false,
        usageJson: JsonObject? = null,
        watermark: Long = 10,
    ): ConversationWire.SnapshotPage {
        val values = linkedMapOf<String, kotlinx.serialization.json.JsonElement>(
            "runID" to JsonPrimitive(run),
            "conversationID" to JsonPrimitive(task),
            "durableState" to JsonPrimitive(state),
            "liveOwner" to JsonPrimitive(liveOwner),
            "durableWatermark" to JsonPrimitive(watermark),
            "revision" to JsonObject(mapOf(
                "resourceID" to JsonPrimitive("run.$run"),
                "version" to JsonPrimitive(state),
            )),
        )
        usageJson?.let { values["usage"] = it }
        return ConversationWire.decodeSnapshotPage(JsonObject(values))!!
    }

    private fun event(sequence: Long, kind: String, payload: JsonObject) =
        HostRunEventFrame(run, sequence, kind, payload, 128)

    @Test
    fun contextUsageUsesRealRunUsageAndModelWindowWithoutInventingTotals() {
        val builder = ThreadProjectionBuilder(task).apply {
            selectedRunId = run
            draftModelId = modelId
            applyModels(
                listOf(ModelOptionUi(modelId, "remote", "Model", account.id, "DeepSeek", true, 128_000)),
                needsProvider = false,
            )
        }
        // Before the first usage receipt: empty ring with the real window only.
        val before = builder.build()
        assertNull(before.usage)
        assertEquals(128_000, before.contextUsage?.contextWindowTokens)
        assertEquals(0, before.contextUsage?.contextTokens)

        builder.applySnapshot(snapshot(usageJson = JsonObject(mapOf(
            "totalInput" to JsonPrimitive(9_000),
            "totalOutput" to JsonPrimitive(300),
            "truncated" to JsonPrimitive(false),
            "recent" to JsonPrimitive("ignored"),
        ))))
        // Malformed `recent` still yields exact run totals, never invented cache/reasoning.
        val summary = builder.build().usage!!
        assertEquals(9_000, summary.inputTokens)
        assertEquals(300, summary.outputTokens)
        assertEquals(128_000, summary.contextWindowTokens)
        assertNull(summary.cacheReadTokens)
        assertNull(summary.reasoningTokens)
    }

    @Test
    fun contextWindowResolutionRefusesAmbiguousColdModelNames() {
        val builder = ThreadProjectionBuilder(task).apply {
            selectedRunId = run
            applyModels(
                listOf(
                    ModelOptionUi(modelId, "r1", "Shared", "p1", "P1", true, 64_000),
                    ModelOptionUi("50000000-0000-0000-0000-000000000002", "r2", "Shared", "p2", "P2", true, 200_000),
                ),
                needsProvider = false,
            )
        }
        // Two providers expose "Shared"; with no proven UUID the builder must
        // NOT guess a window. An exact proven UUID resolves immediately.
        assertEquals(0, builder.resolveContextWindowTokens(run))
        builder.noteRunModel(run, "50000000-0000-0000-0000-000000000002")
        assertEquals(200_000, builder.resolveContextWindowTokens(run))
    }

    @Test
    fun truncatedAnswerContinuationRequiresNewestRunAndUnresumedLengthTerminal() {
        val builder = ThreadProjectionBuilder(task).apply { selectedRunId = run }
        builder.applySnapshot(snapshot(state = "completed", liveOwner = false))
        builder.applyRecordedEvents(run, listOf(
            event(8, "assistantText", JsonObject(mapOf("text" to JsonPrimitive("Half an")))),
            event(9, "terminal", JsonObject(mapOf("stopReason" to JsonPrimitive("maxTokens")))),
        ), hasEarlier = false)
        assertTrue(builder.isTruncatedAnswerContinuable(run))
        assertTrue(builder.build().canContinueTruncatedAnswer)
        assertTrue(builder.build().canContinue)

        // Double-tap latch closes the gate synchronously.
        builder.continuingAnswerRunId = run
        assertFalse(builder.isTruncatedAnswerContinuable(run))
        builder.continuingAnswerRunId = null

        // A newer status event (a resume already started) closes the cut.
        builder.applyRunEvent(event(11, "status", JsonObject(mapOf("state" to JsonPrimitive("preparing")))))
        assertFalse(builder.isTruncatedAnswerContinuable(run))
    }

    @Test
    fun cleanStopOrLiveOwnerOrOlderRoundNeverOffersAnswerContinuation() {
        val builder = ThreadProjectionBuilder(task).apply { selectedRunId = run }
        builder.applySnapshot(snapshot(state = "completed", liveOwner = false))
        builder.applyRecordedEvents(run, listOf(
            event(9, "terminal", JsonObject(mapOf("stopReason" to JsonPrimitive("endTurn")))),
        ), hasEarlier = false)
        assertFalse(builder.isTruncatedAnswerContinuable(run))

        builder.applyRecordedEvents(run, listOf(
            event(10, "terminal", JsonObject(mapOf("stopReason" to JsonPrimitive("length")))),
        ), hasEarlier = false)
        builder.applySnapshot(snapshot(state = "completed", liveOwner = true, watermark = 11))
        assertFalse(builder.isTruncatedAnswerContinuable(run))

        builder.applySnapshot(snapshot(state = "completed", liveOwner = false, watermark = 12))
        assertTrue(builder.isTruncatedAnswerContinuable(run))
        // A newer round exists; selecting the older truncated run must refuse.
        builder.applyPrepared(ConversationWire.Prepared(task, olderRun, "run.$olderRun", "prepared"))
        builder.selectedRunId = run
        assertFalse(builder.isTruncatedAnswerContinuable(run))
    }

    @Test
    fun workspaceImportApprovalAndFileChangeReceiptRequireExactProof() {
        val valid = JsonObject(mapOf(
            "kind" to JsonPrimitive("workspaceFile"),
            "workspaceID" to JsonPrimitive("60000000-0000-0000-0000-000000000001"),
            "operation" to JsonPrimitive("importOutput"),
            "target" to JsonPrimitive("assets/report.pdf"),
            "source" to JsonPrimitive("savedOutput"),
            "overwrite" to JsonPrimitive("forbidden"),
            "precondition" to JsonPrimitive("none"),
        ))
        assertNotNull(workspaceApprovalDetails("workspace.importOutput", valid))
        assertNull(workspaceApprovalDetails("workspace.importOutput", JsonObject(
            valid + ("overwrite" to JsonPrimitive("allowed"))))
        )
        assertNull(workspaceApprovalDetails("workspace.importOutput", JsonObject(
            valid + ("source" to JsonPrimitive("workspaceFile"))))
        )

        val receipt = """
            {"importedPath":"assets/report.pdf","sourceRunID":"$olderRun",
             "outputID":"${"a".repeat(64)}","sha256":"${"b".repeat(64)}",
             "byteCount":120,"mimeType":"application/pdf","sourcePreserved":true}
        """.trimIndent()
        fun result(summary: String) = HostRunEventFrame(
            run, 5, "toolResult",
            JsonObject(mapOf(
                "id" to JsonPrimitive("call-1"),
                "tool" to JsonPrimitive("workspace.importOutput"),
                "status" to JsonPrimitive("ok"),
                "summary" to JsonPrimitive(summary),
            )), 256)
        val changes = RunFileChangeReceipts.changesFor(
            listOf(ConversationWire.decodeToolEvent("toolResult", result(receipt).payload)!!.let {
                com.floe.android.feature.conversation.RunEventUi(
                    id = "e1", runId = run, sequence = 5,
                    kind = com.floe.android.feature.conversation.RunEventKindUi.TOOL_RESULT,
                    timeLabel = "", tool = it)
            }))
        assertEquals(1, changes.size)
        assertEquals("assets/report.pdf", changes.single().path)
        assertEquals("added", changes.single().actionRaw)

        // sourcePreserved=false or path traversal is never a valid import receipt.
        assertTrue(RunFileChangeReceipts.changesFor(listOf(
            com.floe.android.feature.conversation.RunEventUi(
                id = "e2", runId = run, sequence = 6,
                kind = com.floe.android.feature.conversation.RunEventKindUi.TOOL_RESULT,
                timeLabel = "",
                tool = ConversationWire.decodeToolEvent(
                    "toolResult",
                    result(receipt.replace("\"sourcePreserved\":true", "\"sourcePreserved\":false")).payload)
            ))).isEmpty())
    }
}
