// SPDX-License-Identifier: MPL-2.0
//
// Recoverable two-phase transaction policy for structured Office original
// edits and undo. A write-ahead record is persisted before the original is
// replaced; reconciliation compares the journal with the actual on-disk SHA
// after a failure or restart so a landed commit is never executed twice and a
// diverged document is never overwritten by an automatic undo.

#if canImport(UIKit)
import Foundation
import FloeCore
import FloeDocuments

/// Durable phase of a structured Office original-edit transaction.
/// Legacy journal entries without a phase decode as `.committed`.
enum StudioOfficeTransactionPhase: String, Codable, Sendable, Equatable {
    /// Write-ahead record persisted before the original is replaced.
    case prepared
    /// Original commit and history index are both durable.
    case committed
    /// Automatic reconciliation could not prove a safe state; undo is fenced.
    case needsRecovery
}

/// Exact transaction boundaries used for deterministic fault-injection tests.
/// Production callers pass no hook.
enum StudioOfficeTransactionCheckpoint: String, Sendable, Equatable {
    case afterSnapshotStaged
    case afterPreparedJournal
    case afterOriginalCommit
    case afterHistoryCommit
    case afterUndoPrepared
    case afterUndoOriginalCommit
    case afterUndoHistoryCommit
}

enum StudioOfficeTransactionError: Error, LocalizedError, Equatable {
    case historyCommitPending
    case historyUndoPending
    case historyCorrupted
    case recoveryRequired(String)

    var errorDescription: String? {
        switch self {
        case .historyCommitPending:
            IDELanguageRunText.t(
                "原件已保存，但修改历史暂未写完；重试或重新打开文档后会自动核对，无需重复修改。",
                "The original was saved, but its edit history is not finalized. Retry or reopen the document to reconcile it; do not repeat the edit.")
        case .historyUndoPending:
            IDELanguageRunText.t(
                "原件已恢复，但撤销记录暂未写完；重试或重新打开文档后会自动核对。",
                "The original was restored, but the undo record is not finalized. Retry or reopen the document to reconcile it.")
        case .historyCorrupted:
            IDELanguageRunText.t(
                "修改历史记录无法读取，原件未改动。请重试或检查设备存储。",
                "The edit history could not be read. The original is unchanged; retry or check device storage.")
        case .recoveryRequired(let detail):
            detail
        }
    }
}

struct StudioOfficeHistoryRecoveryReport: Equatable, Sendable {
    var finalizedCommits: [String] = []
    var finalizedUndos: [String] = []
    var discardedPrepared: [String] = []
    var fencedBatchIDs: [String] = []
    var issues: [String] = []

    var hasIssues: Bool { !issues.isEmpty }
    var changedAnything: Bool {
        !finalizedCommits.isEmpty || !finalizedUndos.isEmpty
            || !discardedPrepared.isEmpty || !fencedBatchIDs.isEmpty
    }
}

/// Pure crash-window decision for one journaled transaction against the actual
/// bytes currently on disk. Never infers a commit from ordering alone.
enum OfficeHistoryRecovery {
    enum Decision: Equatable, Sendable {
        /// Apply landed on disk; finalize the history record.
        case finalizeCommit
        /// Apply never replaced the original; drop the prepared index entry.
        case discardPreparedApply
        /// Undo restored the original on disk; finalize `undoneAt`.
        case finalizeUndo
        /// Undo never replaced the original; clear the undo write-ahead fence.
        case resetUndoPreparation
        /// Consistent (or externally superseded after a completed commit).
        case keep
        /// Cannot prove safety automatically; fence undo and surface feedback.
        case fence(String)
    }

    static func decide(phase: StudioOfficeTransactionPhase?,
                       undoPrepared: Bool,
                       undone: Bool,
                       baseRevision: String,
                       committedRevision: String,
                       currentFileSHA: String?,
                       snapshotValid: Bool) -> Decision {
        if undone { return .keep }
        let current = currentFileSHA?.lowercased()
        let base = baseRevision.lowercased()
        let committed = committedRevision.lowercased()

        if undoPrepared {
            guard snapshotValid else { return .fence(snapshotUnavailableMessage) }
            guard let current else { return .fence(unverifiableOriginalMessage) }
            if current == base { return .finalizeUndo }
            if current == committed { return .resetUndoPreparation }
            return .fence(IDELanguageRunText.t(
                "撤销期间原件已被其他修改更新，未自动覆盖；请先确认当前内容。",
                "The original changed elsewhere during undo and was not overwritten. Review the current content first."))
        }

        if phase == .prepared {
            guard let current else { return .fence(unverifiableOriginalMessage) }
            // The original still has the exact pre-edit bytes: no undo snapshot
            // is needed and the uncommitted write-ahead entry can be dropped.
            if current == base { return .discardPreparedApply }
            guard snapshotValid else { return .fence(snapshotUnavailableMessage) }
            if current == committed { return .finalizeCommit }
            return .fence(IDELanguageRunText.t(
                "原件在保存修改时已被其他内容更新，未自动覆盖；请重新读取后再编辑。",
                "The original changed while saving the edit and was not overwritten. Read it again before editing."))
        }

        guard snapshotValid else { return .fence(snapshotUnavailableMessage) }
        return .keep
    }

    /// Reconciles both journal layers that can own `originalURL` when an
    /// editor session (re)opens it after a relaunch or external replacement.
    @discardableResult
    static func reconcileOnOpen(originalURL: URL, documentID: String? = nil) -> StudioOfficeHistoryRecoveryReport {
        var report = StudioOfficeHistoryRecoveryReport()
        if originalURL.deletingLastPathComponent().lastPathComponent == "Original" {
            let projectDirectory = originalURL.deletingLastPathComponent().deletingLastPathComponent()
            if PersonalOfficeOriginalFactory.isOriginal(originalURL, in: projectDirectory) {
                report = StudioOfficeHistoryStore.reconcile(projectDirectory: projectDirectory, originalURL: originalURL)
            }
        }
        let journal = OfficeCommittedBatchJournal.shared
        if let documentID {
            _ = journal.reconcile(documentID: documentID, originalURL: originalURL)
        }
        _ = journal.reconcile(documentID: originalURL.lastPathComponent, originalURL: originalURL)
        return report
    }

    private static var snapshotUnavailableMessage: String {
        IDELanguageRunText.t(
            "修改前快照已缺失或校验不符，已停用此条自动撤销；原件保持不变。",
            "The pre-edit snapshot is missing or failed verification, so automatic undo is disabled for this entry. The original is unchanged.")
    }

    private static var unverifiableOriginalMessage: String {
        IDELanguageRunText.t(
            "暂时无法核对原件状态，已暂停自动撤销，请重试。",
            "The original could not be verified, so automatic undo is paused. Please retry.")
    }
}
#endif
