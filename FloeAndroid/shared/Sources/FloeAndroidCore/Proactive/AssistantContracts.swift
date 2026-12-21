// SPDX-License-Identifier: MPL-2.0
import Foundation

public struct AssistantSourceKey: Codable, Hashable, Sendable {
    public let workspaceID: UUID
    public let sourceID: String

    public init(workspaceID: UUID, sourceID: String) {
        self.workspaceID = workspaceID
        self.sourceID = sourceID
    }
}

public struct AssistantSourceVersion: Codable, Hashable, Sendable {
    public let key: AssistantSourceKey
    public let revision: String

    public init(key: AssistantSourceKey, revision: String) {
        self.key = key
        self.revision = revision
    }
}

public struct AssistantSourceSnapshot: Sendable {
    public let version: AssistantSourceVersion
    public let title: String
    public let markdown: String
    /// Set by the source owner from trusted provenance, independently of the Markdown.
    public let isAssistantOutput: Bool

    public init(version: AssistantSourceVersion, title: String, markdown: String, isAssistantOutput: Bool = false) {
        self.version = version
        self.title = title
        self.markdown = markdown
        self.isAssistantOutput = isAssistantOutput
    }
}

public struct AssistantBriefRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let workspaceID: UUID
    public let sources: [AssistantSourceVersion]

    public init(id: UUID = UUID(), workspaceID: UUID, sources: [AssistantSourceVersion]) {
        self.id = id
        self.workspaceID = workspaceID
        self.sources = sources
    }
}

public struct AssistantDraft: Codable, Equatable, Sendable {
    public let request: AssistantBriefRequest
    public let markdown: String
    public var id: UUID { request.id }

    init(request: AssistantBriefRequest, markdown: String) {
        self.request = request
        self.markdown = markdown
    }
}

public struct AssistantSuggestion: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let ruleID: UUID
    public let source: AssistantSourceVersion
    public let sourceTitle: String
    public let addedItems: [String]
}

public enum AssistantError: Error, Equatable, Sendable {
    case invalidSelection
    case sourceUnavailable
    case sourceChanged
    case inputTooLarge
    case invalidDraft
    case ruleUnavailable
    case ruleChanged
    case suggestionUnavailable
    case idConflict
    case briefInProgress
}

/// The host resolves versions and permissions against its real workspace. Source IDs are opaque.
/// Use `sourceUnavailable` for revoked or missing access and return the live revision on a successful read.
public protocol AssistantSourceAccess: Sendable {
    func readSource(_ key: AssistantSourceKey) async throws -> AssistantSourceSnapshot
}

public protocol AssistantWorkspaceAccess: AssistantSourceAccess {
    /// Read an existing draft under workspace access. Reject reuse of an ID with a different request.
    func existingDraft(for request: AssistantBriefRequest) async throws -> AssistantDraft?

    /// Commit within the host's authorized save boundary. Revalidate output permission and every
    /// source version at commit. Replaying an identical request returns its first committed draft.
    func commitDraft(_ draft: AssistantDraft) async throws -> AssistantDraft
}

/// The selected model gets the bounded snapshots for this task. The host retains model routing and tools.
public typealias AssistantBriefGenerator = @Sendable ([AssistantSourceSnapshot]) async throws -> String
