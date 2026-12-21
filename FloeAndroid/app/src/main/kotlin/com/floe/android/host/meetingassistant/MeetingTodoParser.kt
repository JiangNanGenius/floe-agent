// SPDX-License-Identifier: MPL-2.0
//
// Deterministic parser for durable `TODOS` assistant answers.
//
// Only the exact durable answer of a completed `TODOS` turn for this meeting
// is parsed. Markdown bullets become individual proposals; bracketed/parenthesized
// `[mm:ss]` / `(h:mm:ss)` citations produced from the transcript are resolved
// against the transcript's real material so the user can play the source back.
// Nothing here calls a model or reads the calendar.

package com.floe.android.host.meetingassistant

import com.floe.android.host.meeting.MeetingDetail

internal object MeetingTodoParser {
    private val bulletPattern = Regex("""^\s*(?:[-*+•]|\d{1,3}[.)])\s+(?:\[[ xX✓]\]\s+)?(.+?)\s*$""")
    private val citationPattern = Regex("""[\[（(]\s*(\d{1,3}:\d{2}(?::\d{2})?)\s*[\]）)]""")
    private val bareHmsPattern = Regex("""(?<![\d:])([0-5]?\d:[0-5]\d:[0-5]\d)(?![\d:])""")
    private val placeholderPattern = Regex(
        """^(?:\(?\s*(?:not stated|none|n/?a|no action items?|no to-?dos?|nothing)\s*\)?[.。]?|无|暂无|没有|未提及|无待办|无行动项|没有待办)[.。]?$""",
        RegexOption.IGNORE_CASE,
    )
    private const val MAX_PROPOSALS_PER_ENTRY = 32

    fun proposalsForEntry(
        entry: MeetingAssistantEntry,
        detail: MeetingDetail,
    ): List<MeetingTodoProposal> {
        if (entry.action != MeetingAssistantAction.TODOS) return emptyList()
        if (entry.status != MeetingAssistantEntryStatus.ANSWERED &&
            entry.status != MeetingAssistantEntryStatus.PARTIAL
        ) {
            return emptyList()
        }
        if (!entry.id.startsWith("${detail.id}${MeetingAssistantStore.ENTRY_ID_SEPARATOR}")) return emptyList()
        val answer = entry.answer?.takeIf { it.isNotBlank() } ?: return emptyList()
        val boundMaterial = detail.transcription.materialId
            ?.let { id -> detail.materials.firstOrNull { it.id == id && it.isPlayable } }

        val result = ArrayList<MeetingTodoProposal>()
        val seen = HashSet<String>()
        for (rawLine in answer.lineSequence()) {
            if (result.size >= MAX_PROPOSALS_PER_ENTRY) break
            val line = rawLine.trim()
            if (line.isEmpty() || line.startsWith("#")) continue
            val match = bulletPattern.matchEntire(line) ?: continue
            var body = match.groupValues[1].trim()
            if (body.isEmpty() || isPlaceholder(body)) continue

            val citation = extractCitation(body, boundMaterial?.id, boundMaterial?.durationMillis ?: 0L)
            body = citation.cleanedText
            val text = MeetingTodoRules.boundedText(body) ?: continue
            if (isPlaceholder(text)) continue
            val normalized = MeetingTodoRules.normalized(text)
            if (normalized.isEmpty() || !seen.add(normalized)) continue

            val index = result.size
            result.add(
                MeetingTodoProposal(
                    id = "${entry.id}#$index",
                    meetingId = detail.id,
                    entryId = entry.id,
                    text = text,
                    normalizedText = normalized,
                    source = MeetingTodoSource(
                        materialId = citation.materialId,
                        startMillis = citation.startMillis,
                        endMillis = citation.endMillis,
                        entryId = entry.id,
                        referenceLabel = citation.label,
                    ),
                    createdAtMillis = entry.createdAtMillis,
                ),
            )
        }
        return result
    }

    private data class Citation(
        val cleanedText: String,
        val materialId: String?,
        val startMillis: Long?,
        val endMillis: Long?,
        val label: String?,
    )

    private fun extractCitation(
        body: String,
        materialId: String?,
        materialDurationMillis: Long,
    ): Citation {
        val bracketed = citationPattern.find(body)
        val rawTime = bracketed?.groupValues?.get(1)
            ?: bareHmsPattern.find(body)?.groupValues?.get(1)
        if (rawTime == null) {
            return Citation(body.trim(), null, null, null, null)
        }
        val millis = parseOffsetMillis(rawTime) ?: return Citation(body.trim(), null, null, null, null)
        val start = if (materialDurationMillis > 0L) millis.coerceAtMost(materialDurationMillis) else millis
        val end = if (materialDurationMillis > 0L) {
            (start + 5_000L).coerceAtMost(materialDurationMillis)
        } else {
            null
        }
        val cleaned = if (bracketed != null) {
            body.removeRange(bracketed.range).replace(Regex("""\s{2,}"""), " ").trim(' ', '—', '-', '·', ',', '，')
        } else {
            body
        }
        return Citation(
            cleanedText = cleaned.ifBlank { body.trim() },
            materialId = materialId,
            startMillis = start,
            endMillis = end,
            label = MeetingTodoRules.formatOffset(start),
        )
    }

    fun parseOffsetMillis(raw: String): Long? {
        val parts = raw.split(':').map { it.toLongOrNull() ?: return null }
        val seconds = when (parts.size) {
            2 -> parts[0] * 60 + parts[1]
            3 -> parts[0] * 3_600 + parts[1] * 60 + parts[2]
            else -> return null
        }
        if (parts.last() > 59 || (parts.size == 3 && parts[1] > 59)) return null
        return seconds * 1_000L
    }

    private fun isPlaceholder(text: String): Boolean {
        val normalized = text
            .replace(Regex("""[*_`]+"""), "")
            .trim()
            .trim('—', '-', ':', '：')
            .trim()
        return normalized.isEmpty() || placeholderPattern.matches(normalized)
    }
}
