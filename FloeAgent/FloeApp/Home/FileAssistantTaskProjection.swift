// FloeApp — Task-center projection for document-bound file assistants.
//
// SPDX-License-Identifier: MPL-2.0
//
// Pure classification logic: which task-center rows are ordinary chats and
// which are file (document-bound) assistants, plus every section the task
// center renders (running / failed / completed / the persisted file area).
// Binding truth is the durable `document_assistants` set owned by
// StudioDocumentAccess — never a title heuristic and never the archive
// flag. Kept free of App-runtime dependencies (Foundation + FloePersistence
// only, no UIKit) so the exact production entry the views consume is
// directly testable on any Apple platform.

import Foundation
import FloePersistence

enum FileAssistantTaskProjection {

    /// One row of the persisted file-task area.
    struct FileTask: Equatable, Identifiable {
        var id: UUID { conversation.id }
        var conversation: ConversationRecord
        /// Latest run state name, nil when the assistant has no runs yet.
        var state: String?
    }

    /// The full task-center section set. `running` and `failed` are MERGED
    /// buckets (ordinary rows plus globally-visible file tasks), so a bound
    /// conversation appears there OR in the file area — never duplicated.
    /// `completed` holds ordinary rows only: a finished file task returns
    /// to the file area instead of inflating the global list.
    struct TaskCenterSections: Equatable {
        var ordinary: [ConversationRecord]
        var fileArea: [FileTask]
        var running: [ConversationRecord]
        var failed: [ConversationRecord]
        var completed: [ConversationRecord]
        /// Non-terminal runs parked on a human decision, answer or pause.
        /// Defaults to empty so existing memberwise callers stay source-
        /// compatible; `sections(...)` always populates it.
        var awaitingInput: [ConversationRecord] = []
    }

    /// Terminal states mirror RunStateLocalizer.isTerminal (§6.2 mapping)
    /// without importing the UI layer, so this helper compiles for the app
    /// target and for focused component tests alike.
    static let terminalStates: Set<String> = [
        "completed", "failed", "recoveryFailed", "interrupted", "cancelled",
        "noProgress", "budgetLimited", "truncated", "checkpointed",
    ]
    /// Attention states mirror the task center's failed/interrupted bucket.
    static let attentionStates: Set<String> = ["failed", "interrupted", "checkpointed"]
    /// Parked states where the task cannot advance without the user.
    static let inputWaitingStates: Set<String> = [
        "waitingApproval", "waitingUser", "waitingUserQuestion", "paused", "blocked",
    ]
    /// States surfaced first in the Task Center's priority area.
    static let priorityAttentionStates: Set<String> = [
        "failed", "recoveryFailed", "interrupted", "checkpointed",
        "noProgress", "budgetLimited", "truncated",
        "waitingApproval", "waitingUser", "waitingUserQuestion", "paused", "blocked",
    ]

    /// Classifies `records` into the task-center sections.
    /// `boundConversationIDs` is the caller's durable binding truth;
    /// `latestRunState` resolves the newest run state per id (nil when
    /// unknown). Input order is preserved within every output bucket, and
    /// no conversation id appears in more than one rendered bucket.
    static func sections(
        records: [ConversationRecord],
        boundConversationIDs: Set<UUID>,
        latestRunState: (UUID) -> String?
    ) -> TaskCenterSections {
        var ordinary: [ConversationRecord] = []
        var fileArea: [FileTask] = []
        var running: [ConversationRecord] = []
        var failed: [ConversationRecord] = []
        var completed: [ConversationRecord] = []
        var awaitingInput: [ConversationRecord] = []
        var seen: Set<UUID> = []
        for record in records where record.purpose == .ordinary {
            guard seen.insert(record.id).inserted else { continue }
            let state = latestRunState(record.id)
            if let state, inputWaitingStates.contains(state) {
                awaitingInput.append(record)
            }
            guard boundConversationIDs.contains(record.id) || record.editorOwnership != nil else {
                ordinary.append(record)
                guard let state else { continue }
                if !terminalStates.contains(state), state != "waitingApproval" {
                    running.append(record)
                } else if attentionStates.contains(state) {
                    failed.append(record)
                } else if state == "completed" {
                    completed.append(record)
                }
                continue
            }
            if let state, !terminalStates.contains(state), state != "waitingApproval" {
                running.append(record)
            } else if let state, attentionStates.contains(state) {
                failed.append(record)
            } else {
                fileArea.append(FileTask(conversation: record, state: state))
            }
        }
        return TaskCenterSections(ordinary: ordinary, fileArea: fileArea,
                                  running: running, failed: failed, completed: completed,
                                  awaitingInput: awaitingInput)
    }

    // MARK: - Prioritized Task Center display (build 436)

    /// Display-ready buckets in priority order. Unlike `TaskCenterSections`
    /// (which preserves the historical bucket contract), a conversation
    /// appears in at most ONE of these buckets so the user never sees the
    /// same task repeated down the screen.
    struct PriorityDisplay: Equatable {
        /// Pending approvals, interrupted/failed runs and runs waiting on
        /// the user's input or a paused goal.
        var needsAttention: [ConversationRecord]
        /// Live runs that are actually progressing without user input.
        var running: [ConversationRecord]
        /// One-tap resume for the most recent work not already visible above
        /// (including document assistants parked in the collapsed file area).
        var continueLastWork: ConversationRecord?
        /// Bounded most-recently-finished ordinary tasks.
        var recentlyCompleted: [ConversationRecord]
    }

    static func priorityDisplay(
        sections: TaskCenterSections,
        latestRunState: (UUID) -> String?,
        pendingApprovalConversationIDs: Set<UUID> = [],
        completedLimit: Int = 5
    ) -> PriorityDisplay {
        func recency(_ lhs: ConversationRecord, _ rhs: ConversationRecord) -> Bool {
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        var attentionByID: [UUID: ConversationRecord] = [:]
        func noteAttention(_ record: ConversationRecord) {
            if attentionByID[record.id] == nil { attentionByID[record.id] = record }
        }
        for record in sections.failed { noteAttention(record) }
        for record in sections.awaitingInput { noteAttention(record) }
        let everyRecord = sections.ordinary
            + sections.fileArea.map(\.conversation)
            + sections.running
            + sections.completed
        for record in everyRecord {
            let state = latestRunState(record.id)
            if pendingApprovalConversationIDs.contains(record.id)
                || (state.map { priorityAttentionStates.contains($0) } ?? false) {
                noteAttention(record)
            }
        }
        let needsAttention = attentionByID.values.sorted(by: recency)
        let attentionIDs = Set(attentionByID.keys)
        var runningSeen: Set<UUID> = []
        let running = sections.running.filter {
            !attentionIDs.contains($0.id) && runningSeen.insert($0.id).inserted
        }
        let visibleIDs = attentionIDs.union(runningSeen)
        var resumeSeen: Set<UUID> = []
        let continueLastWork = (sections.ordinary + sections.fileArea.map(\.conversation))
            .filter { !visibleIDs.contains($0.id) && resumeSeen.insert($0.id).inserted }
            .sorted(by: recency)
            .first
        var completedSeen: Set<UUID> = []
        let recentlyCompleted = sections.completed
            .filter {
                !attentionIDs.contains($0.id)
                    && $0.id != continueLastWork?.id
                    && completedSeen.insert($0.id).inserted
            }
            .sorted(by: recency)
        return PriorityDisplay(
            needsAttention: needsAttention,
            running: running,
            continueLastWork: continueLastWork,
            recentlyCompleted: Array(recentlyCompleted.prefix(max(0, completedLimit))))
    }

    /// Backward-compatible view of the same classification for callers that
    /// need the file-assistant buckets without the merged global sections.
    struct Projection: Equatable {
        var ordinary: [ConversationRecord]
        var fileArea: [FileTask]
        var running: [ConversationRecord]
        var failed: [ConversationRecord]
    }

    static func project(
        records: [ConversationRecord],
        boundConversationIDs: Set<UUID>,
        latestRunState: (UUID) -> String?
    ) -> Projection {
        let value = sections(
            records: records,
            boundConversationIDs: boundConversationIDs,
            latestRunState: latestRunState)
        return Projection(ordinary: value.ordinary, fileArea: value.fileArea,
                          running: value.running, failed: value.failed)
    }
}
