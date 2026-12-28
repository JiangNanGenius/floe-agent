// SPDX-License-Identifier: MPL-2.0
package com.floe.android.core.devicelink

import java.util.UUID
import org.json.JSONObject

/** C1 reads use the existing deviceTask session. The computer owns scheduling and scanning. */
enum class DeviceFollowKind(val wire: String) { QUOTE("quote"), BRIEF("brief") }

data class DeviceFollowCheck(val at: Long, val outcome: Outcome, val draft: String?) {
    enum class Outcome(val wire: String) {
        DRAFT("draft"), UNCHANGED("unchanged"), EMPTY("empty"), FAILED("failed"),
    }
}

data class DeviceFollowPlan(
    val planID: UUID, val folder: String, val kind: DeviceFollowKind, val once: Boolean,
    val revision: Int, val state: State, val nextAt: Long?, val checks: List<DeviceFollowCheck>,
) {
    enum class State(val wire: String) { ACTIVE("active"), PAUSED("paused"), STOPPED("stopped") }

    companion object {
        fun permitsFolder(folder: String): Boolean = folder == "." ||
            (DeviceWorkspacePath.collisionKey(folder) != null &&
                folder.split('/').none { it.startsWith('.') || it.endsWith('.') || it.endsWith(' ') })

        internal fun decode(row: JSONObject, expected: UUID): DeviceFollowPlan {
            verifyV2(row.id("planID") == expected)
            val folder = row.text("folder", 1024)
            verifyV2(permitsFolder(folder))
            val kind = DeviceFollowKind.entries.firstOrNull { it.wire == row.opt("kind") } ?: invalidV2()
            val once = !row.isNull("once") && row.flag("once")
            val revision = row.long("revision")
            verifyV2(revision in 1L..Int.MAX_VALUE.toLong())
            val state = State.entries.firstOrNull { it.wire == row.opt("state") } ?: invalidV2()
            val next = if (row.isNull("nextAt")) null else row.long("nextAt")
            verifyV2((state == State.ACTIVE) == (next != null) && (next == null || next >= 0))
            val rows = row.array("checks", if (once) 1 else 7)
            verifyV2(!once || (state != State.PAUSED && (rows.length() == 0 || state == State.STOPPED)))
            var previous = 0L
            val checks = List(rows.length()) { index ->
                val item = rows.optJSONObject(index) ?: invalidV2()
                val at = item.long("at")
                verifyV2(at >= previous)
                previous = at
                val outcome = DeviceFollowCheck.Outcome.entries.firstOrNull { it.wire == item.opt("outcome") }
                    ?: invalidV2()
                val draft = if (item.isNull("draft")) null else item.text("draft", 8192)
                verifyV2((outcome == DeviceFollowCheck.Outcome.DRAFT) == (draft != null))
                DeviceFollowCheck(at, outcome, draft)
            }
            return DeviceFollowPlan(expected, folder, kind, once, revision.toInt(), state, next, checks)
        }
    }
}

data class DeviceFollowProgress(val cursor: String, val plan: DeviceFollowPlan?)

/** A plan receipt is never a task receipt, including after an ambiguous delivery. */
data class DeviceFollowReceipt(val operationID: UUID, val state: State, val planID: UUID?) {
    enum class State(val wire: String) {
        UNKNOWN("unknown"), PENDING("pending"), ACCEPTED("accepted"), REJECTED("rejected"),
    }

    companion object {
        fun decode(row: JSONObject, operationID: UUID, expectedPlanID: UUID): DeviceFollowReceipt {
            verifyV2(row.id("operationID") == operationID)
            verifyV2(row.isNull("conversationID") && row.isNull("runID") && row.isNull("response"))
            val state = State.entries.firstOrNull { it.wire == row.opt("state") } ?: invalidV2()
            val planID = if (row.isNull("planID")) null else row.id("planID")
            verifyV2(if (state == State.ACCEPTED) planID == expectedPlanID else planID == null)
            return DeviceFollowReceipt(operationID, state, planID)
        }
    }
}
