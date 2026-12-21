// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.paireddraft

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** Exact 437 `BridgeWire` / `BridgeProjectFollowUp` wire compatibility vectors. */
class PairedDraftWireTest {
    private val project = "E621E1F8-1111-2222-3333-444455556666"
    private val taskId = "10000000-0000-0000-0000-0000000000A1"
    private val ruleId = "20000000-0000-0000-0000-0000000000B2"
    private val local = "phone-endpoint-1"
    private val remote = "peer-mac-endpoint-1"

    @Test
    fun knownAnswerDigestsMatchSwiftDeviceDraftV1() {
        assertEquals(
            "e42d3d5bb2639e7cdc0ea9c86223f23b4a91238ddfe5ee6f2ec0efd86729eaf4",
            PairedDraftWire.accountDigest(remote, local, project),
        )
        assertEquals(
            "adc591f1da24e9b5b9eeedf48d00a4d4ee057c94071e86aa65087f8f345d7a28",
            PairedDraftWire.ownerClientId(local, project),
        )
        val notes = "# 会议纪要\n- 设计 2 天 x 250 CNY\n".encodeToByteArray()
        assertEquals("4ffc19ca02d4f9ad860913c09d02dc58464bfd7af845453956e760aa2bb4637b", PairedDraftWire.sha256Hex(notes))
    }

    @Test
    fun canonicalEnvelopeSortsKeysAndDoesNotEscapeSlashesOrUnicode() {
        val support = PairedDraftWire.encodeEnvelope(project, "support", JSONObject()).decodeToString()
        assertEquals(
            "{\"action\":\"support\",\"input\":{},\"projectID\":\"$project\",\"version\":1}",
            support,
        )

        val notes = "# 会议纪要\n- 设计 2 天 x 250 CNY\n".encodeToByteArray()
        val submit = PairedDraftWire.submitRequest(taskId, project, "notes/job.md", notes, "报价/Quote")
        val envelope = PairedDraftWire.encodeEnvelope(project, "followup.submit", submit).decodeToString()
        assertEquals(
            "{\"action\":\"followup.submit\",\"input\":{\"action\":\"quoteDraft\",\"markdown\":\"# 会议纪要\\n- 设计 2 天 x 250 CNY\\n\"," +
                "\"projectID\":\"$project\",\"requireConfirmation\":false,\"sourcePath\":\"notes/job.md\"," +
                "\"sourceSHA256\":\"4ffc19ca02d4f9ad860913c09d02dc58464bfd7af845453956e760aa2bb4637b\"," +
                "\"taskID\":\"$taskId\",\"title\":\"报价/Quote\",\"version\":1,\"workspaceID\":\"$project\"}," +
                "\"projectID\":\"$project\",\"version\":1}",
            envelope,
        )
        assertFalse(envelope.contains("\\/"))
    }

    @Test
    fun submitRequestValidatesSizeMarkdownAndUppercaseTaskId() {
        val notes = "note".encodeToByteArray()
        assertThrows(PairedDraftFailure.UnsafePath::class.java) {
            PairedDraftWire.submitRequest(taskId.lowercase(), project, "notes/a.md", notes, "Quote")
        }
        assertThrows(PairedDraftFailure.UnsafePath::class.java) {
            PairedDraftWire.submitRequest(taskId, project, "notes/a.txt", notes, "Quote")
        }
        assertThrows(PairedDraftFailure.UnsafePath::class.java) {
            PairedDraftWire.submitRequest(taskId, project, "notes/a.md", ByteArray(0), "Quote")
        }
        assertThrows(PairedDraftFailure.UnsafePath::class.java) {
            PairedDraftWire.submitRequest(taskId, project, "notes/a.md", ByteArray(256 * 1024 + 1) { 65 }, "Quote")
        }
        val oversizedTitle = "报".repeat(80) // 240 UTF-8 bytes; must truncate to <= 160 bytes on a boundary.
        val built = PairedDraftWire.submitRequest(taskId, project, "notes/a.md", notes, oversizedTitle)
        assertTrue(built.getString("title").encodeToByteArray().size <= 160)
        assertTrue(built.getBoolean("requireConfirmation") == false)
    }

    @Test
    fun safePathsMatchBridgeProjectFollowUpPolicy() {
        assertTrue(PairedDraftWire.isMarkdownPath("notes/quote.md"))
        assertTrue(PairedDraftWire.isMarkdownPath("quote.MARKDOWN"))
        assertTrue(PairedDraftWire.isSafeWatchPath("."))
        assertTrue(PairedDraftWire.isSafeWatchPath("notes/2026"))

        listOf(
            "../a.md", "/abs/a.md", "~/a.md", "notes\\a.md", "notes//a.md", "./a.md", "notes/",
            ".floe/project-follow-up/x.md", "node_modules/a.md", "notes/.hidden/a.md",
            ".ssh/id.md", ".env.md", "keys/server.pem", ".git/config.md",
        ).forEach { path ->
            assertFalse("Expected unsafe: $path", PairedDraftWire.isMarkdownPath(path))
        }
        assertFalse(PairedDraftWire.isSafeWatchPath(".."))
        assertFalse(PairedDraftWire.isSafeWatchPath(".floe"))
    }

    @Test
    fun parseTaskAcceptsMacPayloadAndRejectsCrossShapeDrift() {
        val payload = taskPayload()
        val task = PairedDraftWire.parseTask(payload)
        assertEquals(taskId, task.id)
        assertEquals(project, task.projectId)
        assertEquals(PairedDraftTaskState.COMPLETED, task.state)
        assertFalse(task.requiresConfirmation)

        // Floating-point timestamps are not Swift Int64 and must be rejected.
        assertThrows(PairedDraftFailure.Invalid::class.java) {
            PairedDraftWire.parseTask(taskPayload().put("createdAt", 1_797_820_800_000.5))
        }
        assertThrows(PairedDraftFailure.Invalid::class.java) {
            PairedDraftWire.parseTask(taskPayload().put("draftRelativePath", ".floe/project-follow-up/drafts/other.md"))
        }
        assertThrows(PairedDraftFailure.Invalid::class.java) {
            PairedDraftWire.parseTask(taskPayload().put("requiresConfirmation", true))
        }
        assertThrows(PairedDraftFailure.Invalid::class.java) {
            PairedDraftWire.parseTask(taskPayload().put("action", "runShell"))
        }
    }

    @Test
    fun parseReceiptVerifiesBodyDigestAndNoSendNoCommandAttestation() {
        val markdown = "# 报价草稿 / Quote Draft · Quote\n\n- 合计 / Total: CNY 500\n"
        val digest = PairedDraftWire.sha256Hex(markdown.encodeToByteArray())
        assertEquals("5c57d6c8feb8b112a48faa5b508d6c7e68dd655b0cf4ce174ba87dd595045bc9", digest)

        val receipt = PairedDraftWire.parseReceipt(receiptPayload(markdown, digest))
        assertEquals(digest, receipt.draftSha256)
        assertEquals(500.0, receipt.totalAmount!!, 0.0001)
        assertEquals(250.0, receipt.lineItems.first().unitPrice!!, 0.0001)
        assertFalse(receipt.sentExternally)
        assertFalse(receipt.executedCommand)

        // Tampered body fails the draft digest check.
        assertThrows(PairedDraftFailure.Invalid::class.java) {
            PairedDraftWire.parseReceipt(receiptPayload("$markdown\nextra", digest))
        }
        assertThrows(PairedDraftFailure.Invalid::class.java) {
            PairedDraftWire.parseReceipt(receiptPayload(markdown, digest).put("sentExternally", true))
        }
        assertThrows(PairedDraftFailure.Invalid::class.java) {
            PairedDraftWire.parseReceipt(receiptPayload(markdown, digest).put("executedCommand", true))
        }
        assertThrows(PairedDraftFailure.Invalid::class.java) {
            PairedDraftWire.parseReceipt(receiptPayload(markdown, digest).put("confirmedAt", JSONObject.NULL))
        }
    }

    @Test
    fun ruleRequestAndParserEnforceIntervalAndExpiryBounds() {
        val now = 1_797_820_800_000L
        val valid = PairedDraftWire.ruleSaveRequest(
            ruleId, 1, project, "Android", "notes", 300, now + 86_400_000, nowMillis = now,
        )
        assertTrue(valid.get("expiresAt") is Long)
        assertThrows(PairedDraftFailure.UnsafePath::class.java) {
            PairedDraftWire.ruleSaveRequest(ruleId, 1, project, "Android", "notes", 59, now + 86_400_000, nowMillis = now)
        }
        assertThrows(PairedDraftFailure.UnsafePath::class.java) {
            PairedDraftWire.ruleSaveRequest(ruleId, 1, project, "Android", "notes", 300, now, nowMillis = now)
        }
        assertThrows(PairedDraftFailure.UnsafePath::class.java) {
            PairedDraftWire.ruleSaveRequest(
                ruleId, 1, project, "Android", "notes", 300, now + 91L * 86_400_000, nowMillis = now,
            )
        }

        val ruleJson = JSONObject()
            .put("ruleID", ruleId).put("ruleVersion", 1)
            .put("projectID", project).put("workspaceID", project)
            .put("ownerClientID", PairedDraftWire.ownerClientId(local, project))
            .put("ownerLabel", "Android").put("action", "quoteDraft")
            .put("watchPath", "notes").put("intervalSeconds", 300)
            .put("expiresAt", now + 86_400_000)
            .put("isPaused", false).put("isRevoked", false)
            .put("createdAt", now).put("updatedAt", now)
            .put("nextScanAt", JSONObject.NULL)
        val rule = PairedDraftWire.parseRule(ruleJson)
        assertNull(rule.nextScanAtMillis)
        assertTrue(rule.isActive(now))
        assertFalse(rule.isActive(now + 86_400_000))
    }

    private fun taskPayload() = JSONObject()
        .put("taskID", taskId)
        .put("projectID", project)
        .put("workspaceID", project)
        .put("ownerClientID", PairedDraftWire.ownerClientId(local, project))
        .put("action", "quoteDraft")
        .put("source", JSONObject().put("kind", "continuation"))
        .put("sourcePath", "notes/job.md")
        .put("sourceSHA256", "4ffc19ca02d4f9ad860913c09d02dc58464bfd7af845453956e760aa2bb4637b")
        .put("title", "Quote")
        .put("state", "completed")
        .put("createdAt", 1_797_820_800_000L)
        .put("updatedAt", 1_797_820_800_000L)
        .put("confirmedAt", 1_797_820_800_000L)
        .put("draftRelativePath", PairedDraftWire.draftPath(taskId))
        .put("receiptRelativePath", PairedDraftWire.receiptPath(taskId))
        .put("draftSHA256", "5c57d6c8feb8b112a48faa5b508d6c7e68dd655b0cf4ce174ba87dd595045bc9")
        .put("requiresConfirmation", false)
        .put("deduplicated", false)

    private fun receiptPayload(markdown: String, digest: String) = JSONObject()
        .put("taskID", taskId)
        .put("projectID", project)
        .put("workspaceID", project)
        .put("ownerClientID", PairedDraftWire.ownerClientId(local, project))
        .put("action", "quoteDraft")
        .put("source", JSONObject().put("kind", "continuation"))
        .put("sourcePath", "notes/job.md")
        .put("sourceSHA256", "4ffc19ca02d4f9ad860913c09d02dc58464bfd7af845453956e760aa2bb4637b")
        .put("draftRelativePath", PairedDraftWire.draftPath(taskId))
        .put("draftSHA256", digest)
        .put("title", "Quote")
        .put("currency", "CNY")
        .put("lineItems", JSONArray().put(
            JSONObject().put("item", "Design").put("quantity", "2").put("unitPrice", "250").put("amount", 500),
        ))
        .put("totalAmount", "500")
        .put("notes", JSONArray().put("客户确认"))
        .put("requiresConfirmation", false)
        .put("confirmedAt", 1_797_820_800_000L)
        .put("createdAt", 1_797_820_800_000L)
        .put("sentExternally", false)
        .put("executedCommand", false)
        .put("markdown", markdown)

    private fun <T : Throwable> assertThrows(type: Class<T>, block: () -> Unit): T {
        try {
            block()
        } catch (failure: Throwable) {
            if (type.isInstance(failure)) return type.cast(failure)
            throw AssertionError("Expected ${type.simpleName}, got ${failure.javaClass.simpleName}: ${failure.message}", failure)
        }
        fail("Expected ${type.simpleName}")
        throw AssertionError("unreachable")
    }
}
