// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Foundation

public actor AssistantService {
    private let store: AssistantFollowUpStore
    private let workspace: any AssistantSourceAccess
    private let generate: AssistantBriefGenerator?
    private var activeBriefs: Set<UUID> = []
    private let inputByteLimit = 256 * 1024
    private let draftByteLimit = 128 * 1024

    public init(store: AssistantFollowUpStore, workspace: any AssistantWorkspaceAccess, generate: @escaping AssistantBriefGenerator) {
        self.store = store
        self.workspace = workspace
        self.generate = generate
    }

    /// Discovery hosts may use a durable work queue instead of synchronous brief generation.
    public init(store: AssistantFollowUpStore, reader: any AssistantSourceAccess) {
        self.store = store
        self.workspace = reader
        self.generate = nil
    }

    public func generateBrief(_ request: AssistantBriefRequest) async throws -> AssistantDraft {
        guard let generate, let workspace = workspace as? any AssistantWorkspaceAccess else { throw AssistantError.ruleUnavailable }
        guard (1...16).contains(request.sources.count),
              request.sources.allSatisfy({ $0.key.workspaceID == request.workspaceID }),
              Set(request.sources.map(\.key)).count == request.sources.count else { throw AssistantError.invalidSelection }
        guard activeBriefs.insert(request.id).inserted else { throw AssistantError.briefInProgress }
        defer { activeBriefs.remove(request.id) }
        try Task.checkCancellation()
        if let existing = try await workspace.existingDraft(for: request) {
            guard existing.request == request else { throw AssistantError.idConflict }
            return existing
        }

        var snapshots: [AssistantSourceSnapshot] = []
        var totalBytes = 0
        for version in request.sources {
            let snapshot = try await read(version)
            totalBytes += snapshot.title.utf8.count + snapshot.markdown.utf8.count
            guard totalBytes <= inputByteLimit else { throw AssistantError.inputTooLarge }
            snapshots.append(snapshot)
        }
        try Task.checkCancellation()
        let markdown = try await generate(snapshots)
        guard markdown.utf8.count <= draftByteLimit,
              !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AssistantError.invalidDraft }
        try Task.checkCancellation()
        let committed = try await workspace.commitDraft(.init(request: request, markdown: markdown))
        guard committed.request == request else { throw AssistantError.idConflict }
        return committed
    }

    /// Establish the baseline from the current authorized source. Re-enabling starts a new generation.
    public func enableFollowUp(id: UUID, source: AssistantSourceVersion) async throws {
        let expected = try store.rule(id: id)
        let snapshot = try await read(source)
        guard !snapshot.isAssistantOutput else { throw AssistantError.invalidSelection }
        try store.enable(id: id, source: source, baseline: checklist(in: snapshot).map(\.digest), expected: expected)
    }

    public func pauseFollowUp(id: UUID, workspaceID: UUID) throws {
        try store.pause(id: id, workspaceID: workspaceID)
    }

    /// Consume an event for a committed source revision. Only suggestion state can change here.
    @discardableResult
    public func observeChange(ruleID: UUID, source: AssistantSourceVersion) async throws -> UUID? {
        guard let rule = try store.rule(id: ruleID), rule.key == source.key else { throw AssistantError.ruleUnavailable }
        guard rule.enabled else { return nil }
        let snapshot = try await read(source)
        guard !snapshot.isAssistantOutput else { return nil }
        return try store.recordEvaluation(rule, revision: source.revision, digests: checklist(in: snapshot).map(\.digest))
    }

    /// Load evidence from its live source under the workspace's current access policy.
    public func pendingSuggestions(in workspaceID: UUID) async throws -> [AssistantSuggestion] {
        var result: [AssistantSuggestion] = []
        for record in try store.pending(workspaceID: workspaceID) {
            do {
                let snapshot = try await read(record.source)
                guard !snapshot.isAssistantOutput else { continue }
                let additions = additions(record, in: snapshot)
                result.append(AssistantSuggestion(
                    id: record.id, ruleID: record.ruleID, source: record.source,
                    sourceTitle: snapshot.title, addedItems: additions
                ))
            } catch AssistantError.sourceUnavailable {
                continue
            } catch AssistantError.sourceChanged {
                continue
            }
        }
        // Permissions are checked by the source reader. Also discard decisions or rule edits made
        // while the actor was suspended fetching evidence from other sources.
        let current = Dictionary(uniqueKeysWithValues: try store.pending(workspaceID: workspaceID).map { ($0.id, $0.source) })
        return result.filter { current[$0.id] == $0.source }
    }

    /// Acceptance reserves one request identity. The caller submits it through the regular task path.
    public func acceptSuggestion(id: UUID, workspaceID: UUID) async throws -> AssistantBriefRequest {
        let record = try store.suggestion(id: id, workspaceID: workspaceID)
        guard record.decision != .dismissed else { throw AssistantError.suggestionUnavailable }
        if record.decision == .pending {
            _ = try await read(record.source)
            try store.decide(id: id, workspaceID: workspaceID, decision: .accepted, expectedSource: record.source)
        }
        return AssistantBriefRequest(id: id, workspaceID: workspaceID, sources: [record.source])
    }

    public func schedule(_ item: AssistantSuggestion, remember: Bool = false, automatic: Bool = false) async throws -> AssistantWork {
        // Revalidate just the selected file. Scanning every other pending
        // source for every consent was quadratic for a busy workspace.
        let record = try store.suggestion(id: item.id, workspaceID: item.source.key.workspaceID)
        guard record.decision == .pending, record.source == item.source, record.ruleID == item.ruleID,
              let rule = try store.rule(id: item.ruleID), rule.enabled, rule.key == record.source.key,
              rule.generation == record.generation, rule.sourceRevision == record.source.revision else {
            throw AssistantError.suggestionUnavailable
        }
        let snapshot = try await read(record.source)
        guard !snapshot.isAssistantOutput, snapshot.title == item.sourceTitle,
              additions(record, in: snapshot) == item.addedItems else { throw AssistantError.suggestionUnavailable }
        try Task.checkCancellation()
        return try store.enqueue(item, remember: remember, automatic: automatic)
    }

    public func dismissSuggestion(id: UUID, workspaceID: UUID) throws {
        try store.decide(id: id, workspaceID: workspaceID, decision: .dismissed)
    }

    private func read(_ expected: AssistantSourceVersion) async throws -> AssistantSourceSnapshot {
        try Task.checkCancellation()
        let value = try await workspace.readSource(expected.key)
        try Task.checkCancellation()
        guard value.version.key == expected.key else { throw AssistantError.sourceUnavailable }
        guard value.version.revision == expected.revision else { throw AssistantError.sourceChanged }
        guard value.title.utf8.count + value.markdown.utf8.count <= inputByteLimit else { throw AssistantError.inputTooLarge }
        return value
    }

    private func additions(_ record: SuggestionRecord, in snapshot: AssistantSourceSnapshot) -> [String] {
        let digests = Set(record.addedItemDigests)
        return checklist(in: snapshot).filter { digests.contains($0.digest) }.map(\.text)
    }

    /// Resolve only the items covered by this decision, including after a
    /// restart. A manual whole-file draft has no associated suggestion.
    public func focus(for job: AssistantWork, in snapshot: AssistantSourceSnapshot) throws -> [String] {
        guard snapshot.version == job.version, !snapshot.isAssistantOutput,
              let rule = try store.rule(id: job.ruleID), rule.enabled,
              rule.generation == job.generation, rule.key == job.version.key,
              rule.sourceRevision == job.revision else { throw AssistantError.sourceChanged }
        let record: SuggestionRecord?
        do { record = try store.suggestion(id: job.id, workspaceID: job.workspaceID) }
        catch AssistantError.suggestionUnavailable { return [] }
        guard let record, record.decision == .accepted, record.source == job.version,
              record.generation == job.generation else { throw AssistantError.ruleChanged }
        let result = additions(record, in: snapshot)
        guard !result.isEmpty, result.count == record.addedItemDigests.count else { throw AssistantError.sourceChanged }
        return result
    }

    private func checklist(in snapshot: AssistantSourceSnapshot) -> [(text: String, digest: String)] {
        var items: [(String, String)] = []
        var seen: Set<String> = []
        var codeFence: (marker: Character, count: Int)?
        for line in snapshot.markdown.split(whereSeparator: \.isNewline) {
            let trimmed = line.drop(while: \.isWhitespace)
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let run = trimmed.prefix(while: { $0 == marker })
                if run.count >= 3 {
                    if let open = codeFence {
                        if open.marker == marker, run.count >= open.count,
                           trimmed.dropFirst(run.count).allSatisfy(\.isWhitespace) { codeFence = nil }
                    } else {
                        codeFence = (marker, run.count)
                    }
                    continue
                }
            }
            guard codeFence == nil else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, ["-", "*", "+"].contains(parts[0]),
                  parts[1].hasPrefix("[ ] ") else { continue }
            let excerpt = parts[1].dropFirst(4).trimmingCharacters(in: .whitespaces)
            let normalized = excerpt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .precomposedStringWithCanonicalMapping
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            let digest = SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
            items.append((excerpt, digest))
        }
        return items
    }
}
