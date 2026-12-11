// FloeAgentRuntime — Checkpoint payload.
// See blazing-aurora-darwin.md §5.12. Checkpoints persist the exact
// resumable state of a run; `formatVersion` gates migrations of the
// checkpoint file itself while `schemaVersion` tracks the GRDB schema the
// embedded records were written against.

import Foundation
import FloeCore
import FloeModels
import FloeProviders
import FloeSecurity

/// Codable, provider-neutral form of the bounded execution ledger. Keeping it
/// in the checkpoint prevents a resumed run from re-running observations that
/// already succeeded before suspension.
public struct AgentExecutionLedgerEntry: Sendable, Codable, Hashable {
    public var toolName: String
    public var callFingerprint: String
    public var status: ToolResult.Status
    public var resultFingerprint: String
    public var excerpt: String
    public var occurrenceCount: Int
    /// Whether the committed call crossed a mutating tool boundary. Optional
    /// keeps checkpoints written by older builds decodable.
    public var isSideEffecting: Bool?
    /// Whether the call provably crossed the executor boundary before this
    /// result existed. False is a trusted pre-execution rejection (policy,
    /// gate, suppression, budget, recovery synthesis): nothing could have
    /// happened externally. Nil (older checkpoints) reads as dispatched —
    /// the conservative answer.
    public var wasDispatched: Bool?
    /// Trusted same-operation identity (typed `outputWrite` target
    /// arguments plus resolved target paths) proving which concrete NEW
    /// output file this receipt's work produced. Nil when the concrete
    /// output cannot be proven; the closure gate then never treats the
    /// receipt as a correctable attempt.
    public var operationIdentity: String?
    public var remoteGuardianTask: RemoteGuardianTaskReceipt?

    public init(
        toolName: String,
        callFingerprint: String,
        status: ToolResult.Status,
        resultFingerprint: String,
        excerpt: String,
        occurrenceCount: Int,
        isSideEffecting: Bool? = nil,
        wasDispatched: Bool? = nil,
        operationIdentity: String? = nil,
        remoteGuardianTask: RemoteGuardianTaskReceipt? = nil
    ) {
        self.toolName = toolName
        self.callFingerprint = callFingerprint
        self.status = status
        self.resultFingerprint = resultFingerprint
        self.excerpt = excerpt
        self.occurrenceCount = occurrenceCount
        self.isSideEffecting = isSideEffecting
        self.wasDispatched = wasDispatched
        self.operationIdentity = operationIdentity
        self.remoteGuardianTask = remoteGuardianTask
    }
}

/// Durable execution boundary for one structured tool call. `recorded` and
/// `approved` prove that no external action started; `dispatched` means a
/// crash may have happened after the request crossed the executor boundary;
/// `resultCommitted` proves the paired result reached a recovery checkpoint.
public enum AgentToolLifecyclePhase: String, Sendable, Codable, Hashable {
    case recorded
    case approved
    case dispatched
    case resultCommitted
}

public struct AgentToolLifecycleEntry: Sendable, Codable, Hashable {
    public var callID: String
    public var toolName: String
    public var authorizationIdentity: String?
    public var executorContextFingerprint: String?
    /// Frozen pre-dispatch effect classification. Optional so checkpoints
    /// written before this field decode unchanged (additive compatible).
    /// Recovery uses it when the capability is absent or replaced at restart;
    /// without it, recovery only trusts the current descriptor while its
    /// authorization identity still matches, and otherwise fails
    /// conservatively (treats the dispatch as a possible mutation).
    public var isSideEffecting: Bool?
    public var phase: AgentToolLifecyclePhase
    public var updatedAt: Date

    public init(
        callID: String,
        toolName: String,
        authorizationIdentity: String? = nil,
        executorContextFingerprint: String? = nil,
        isSideEffecting: Bool? = nil,
        phase: AgentToolLifecyclePhase,
        updatedAt: Date = Date()
    ) {
        self.callID = callID
        self.toolName = toolName
        self.authorizationIdentity = authorizationIdentity
        self.executorContextFingerprint = executorContextFingerprint
        self.isSideEffecting = isSideEffecting
        self.phase = phase
        self.updatedAt = updatedAt
    }
}

/// Stable, secret-free description of the canonical provider boundary that
/// was committed before dispatch. A modelInputProjection marker explicitly
/// distinguishes a safe recovery projection from materialized RAM-only input. It lets recovery reject a
/// run restored with a different provider/model and keeps the prompt, schema
/// and tool-pairing inputs auditable without persisting credentials or raw
/// image bytes a second time.
public struct ProviderDispatchEnvelope: Sendable, Codable, Hashable {
    public var providerID: UUID
    public var providerKind: String
    public var wireProtocol: String
    public var modelID: UUID
    public var remoteModelID: String
    public var conversationMode: String
    /// Digest of the canonical safe request. A non-nil projection marker
    /// explicitly means it is not a hash of disclosed plaintext wire bytes.
    public var modelInputProjection: String? = nil
    public var messagesDigest: String
    public var toolSchemasDigest: String
    public var pendingCallIDs: [String]
    public var pendingResultCallIDs: [String]
    public var reasoningDigest: String?
    public var createdAt: Date

    public init(
        providerID: UUID,
        providerKind: String,
        wireProtocol: String,
        modelID: UUID,
        remoteModelID: String,
        conversationMode: String,
        messagesDigest: String,
        toolSchemasDigest: String,
        pendingCallIDs: [String],
        pendingResultCallIDs: [String],
        reasoningDigest: String? = nil,
        createdAt: Date = Date()
    ) {
        self.providerID = providerID
        self.providerKind = providerKind
        self.wireProtocol = wireProtocol
        self.modelID = modelID
        self.remoteModelID = remoteModelID
        self.conversationMode = conversationMode
        self.messagesDigest = messagesDigest
        self.toolSchemasDigest = toolSchemasDigest
        self.pendingCallIDs = pendingCallIDs
        self.pendingResultCallIDs = pendingResultCallIDs
        self.reasoningDigest = reasoningDigest
        self.createdAt = createdAt
    }
}

/// Secret-free, wire-neutral recovery copy of the request. When marked with
/// modelInputProjection, authorized user plaintext is rehydrated only in RAM
/// for the selected primary; this is not a claim to retain exact raw bytes. A digest alone can detect drift, but cannot replay the
/// original request after a process restart. Persisting this snapshot keeps
/// recovery independent from a second compaction pass or catalog ordering.
public struct ProviderDispatchRequestSnapshot: Sendable, Codable, Hashable {
    public struct Message: Sendable, Codable, Hashable {
        public enum Part: Sendable, Codable, Hashable {
            case text(String)
            case imageData(mimeType: String, base64: String)
            case imageURL(URL)
        }

        public var role: String
        public var content: [Part]
        public var reasoningContent: String? = nil
    }

    public struct Result: Sendable, Codable, Hashable {
        public var callID: String
        public var output: String
    }

    public struct Schema: Sendable, Codable, Hashable {
        public var name: String
        public var description: String
        public var parametersJSON: String
    }

    public var provider: ProviderProfile
    public var model: ModelProfile
    /// Raw source input is materialized only in RAM for the selected primary.
    public var modelInputProjection: String? = nil
    public var messages: [Message]
    public var toolResults: [Result]
    public var pendingToolCalls: [ToolCall]
    /// Settled pairs the original request replayed as history. Optional so
    /// snapshots written before cross-turn replay remain decodable.
    public var replayedToolPairs: [ReplayedToolPair]?
    public var pendingAssistantReasoning: String?
    public var toolSchemas: [Schema]
    /// The run's full capability ceiling (the exact set tools.list enumerates)
    /// so compat-mode reverse name mapping stays total after a relaunch.
    /// Optional so snapshots written before this field remain decodable; a nil
    /// value restores the previous conservative behavior.
    public var allToolNames: [String]?
    public var exactLocalToolNames: [String]?
    public var reasoningDisabled: Bool

    public init(request: ProviderStreamRequest) {
        provider = request.provider
        model = request.model
        messages = request.effectiveMessages.map { message in
            Message(role: message.role, content: message.content.map { part in
                switch part {
                case .text(let value): return .text(value)
                case .imageData(let mimeType, let base64):
                    return .imageData(mimeType: mimeType, base64: base64)
                case .imageURL(let url): return .imageURL(url)
                }
            }, reasoningContent: message.reasoningContent)
        }
        // Copy the live request exactly. The runtime compacts pending tool
        // results and bounds pending reasoning BEFORE the dispatch envelope
        // is computed, so the live wire body, this snapshot and the resumed
        // rebuild stay byte-identical; compacting again here could alter
        // already-bounded bytes and break exact-boundary recovery.
        toolResults = request.toolResults.map { Result(callID: $0.callID, output: $0.output) }
        pendingToolCalls = request.pendingToolCalls
        replayedToolPairs = request.replayedToolPairs
        pendingAssistantReasoning = request.pendingAssistantReasoning
        toolSchemas = request.toolSchemas.map {
            Schema(name: $0.name, description: $0.description, parametersJSON: $0.parametersJSON)
        }
        allToolNames = request.allToolNames
        exactLocalToolNames = request.exactLocalToolNames.isEmpty ? nil : request.exactLocalToolNames
        reasoningDisabled = request.reasoningPolicy == .disabled
    }

    public func request() -> ProviderStreamRequest {
        var request = ProviderStreamRequest(
            provider: provider,
            model: model,
            contentMessages: messages.map { message in
                ProviderMessage(role: message.role, content: message.content.map { part in
                    switch part {
                    case .text(let value): return .text(value)
                    case .imageData(let mimeType, let base64):
                        return .imageData(mimeType: mimeType, base64: base64)
                    case .imageURL(let url): return .imageURL(url)
                    }
                }, reasoningContent: message.reasoningContent)
            },
            toolResults: toolResults.map { (callID: $0.callID, output: $0.output) },
            pendingToolCalls: pendingToolCalls,
            replayedToolPairs: replayedToolPairs ?? [],
            pendingAssistantReasoning: pendingAssistantReasoning,
            toolSchemas: toolSchemas.map {
                ToolSchemaDescriptor(
                    name: $0.name,
                    description: $0.description,
                    parametersJSON: $0.parametersJSON
                )
            },
            allToolNames: allToolNames ?? [],
            reasoningPolicy: reasoningDisabled ? .disabled : .modelDefault
        )
        request.exactLocalToolNames = exactLocalToolNames ?? []
        return request
    }
}

/// Serializable snapshot of an agent run, written on cancellation, app
/// suspension, or explicit user pause timeout.
public struct AgentCheckpoint: Sendable, Codable, Hashable {
    struct ModelBinding: Sendable, Codable, Hashable {
        let providerID: UUID
        let modelID: UUID
        let remoteModelID: String
        let providerKind: String
        let wireProtocol: String

        init(provider: ProviderProfile, model: ModelProfile) {
            providerID = provider.id
            modelID = model.id
            remoteModelID = model.remoteModelID
            providerKind = provider.kind.rawValue
            wireProtocol = provider.wireProtocol.rawValue
        }
    }

    /// Checkpoint file format version. Current: 5.
    public var formatVersion: Int
    public var runID: UUID
    public var conversationID: UUID
    /// State at checkpoint time. `streamingModel`/`executingTool` are
    /// always persisted downgraded to `preparing` (replay resumes from the
    /// last tool-result boundary).
    public var state: AgentState
    /// Conversation messages in wire-neutral form.
    public var messages: [ConversationMessage]
    /// Tool calls requested but not yet executed.
    public var pendingToolCalls: [ToolCall]
    /// Tool results produced since the last model turn, not yet sent.
    public var pendingToolResults: [ToolResult]
    /// Active approval grants at checkpoint time.
    public var approvals: [ApprovalGrant]
    /// Idempotency keys already executed in this run (dedup on replay).
    public var idempotencyKeys: Set<String>
    public var createdAt: Date
    /// GRDB schema version the embedded records were written against.
    public var schemaVersion: Int
    /// V2 orchestration metadata. Optional fields keep V1 files decodable.
    public var parentRunID: UUID?
    public var conversationMode: ConversationMode?
    public var executionBinding: TaskExecutionBinding?
    public var planID: UUID?
    public var goalID: UUID?
    public var contextCompaction: ContextCompactionRecord?
    public var activeChildRunIDs: [UUID]?
    public var parentIterationCount: Int?
    public var totalIterationCount: Int?
    /// Bounded evidence of tool attempts already completed in this run.
    /// Optional so V1/V2 checkpoints written before Build 53 remain readable.
    public var executionLedgerEntries: [AgentExecutionLedgerEntry]?
    /// Exact dispatch boundary for pending calls. Optional so older
    /// checkpoints remain decodable and are repaired conservatively.
    public var toolLifecycleEntries: [AgentToolLifecycleEntry]?
    /// Last committed provider request boundary. Optional for legacy files.
    public var providerDispatchEnvelope: ProviderDispatchEnvelope?
    /// Exact request paired with `providerDispatchEnvelope`. Optional keeps
    /// older checkpoints decodable; legacy files use conservative rebuild and
    /// digest validation.
    public var providerDispatchRequest: ProviderDispatchRequestSnapshot?
    /// Reasoning attached to a committed tool batch before its next dispatch.
    public var pendingAssistantReasoning: String?
    /// Run-level settled tool pairs replayed as provider history on later
    /// turns. Bounded at settlement (compacted summaries, capped reasoning,
    /// pair/byte budget) so this channel stays small in every checkpoint; the
    /// dispatch boundary applies the same budget again to the per-request copy.
    /// Optional so checkpoints written before cross-turn replay decode.
    public var replayedToolPairs: [ReplayedToolPair]?

    /// Explicit ownership prevents live context refresh from replacing a
    /// historical summary. Optional for checkpoints written by older builds.
    public var ownedSystemContextID: UUID?

    /// Pending calls whose Cookie/Authorization arguments were scrubbed from
    /// this durable record. They are NEVER automatically replayed after
    /// recovery: the correct action is to rebuild the request with fresh
    /// explicit authorization. Optional so older checkpoints decode.
    public var sensitiveToolCallIDs: [String]?

    /// Request identifiers of durable user questions that still blocked or
    /// optionally waited when this checkpoint was written. Only identifiers
    /// are stored here; question text, options and answers stay in the
    /// UserQuestionStore. Nil for runs without questions and for temporary
    /// conversations (RAM-only questions never enter a durable checkpoint).
    public var pendingUserQuestionRequestIDs: [String]?
    public var toolAccess: ConversationToolAccess?

    /// Trusted task.wait identities/deadlines/receipts. Optional for older checkpoints.
    public var runtimeWaits: [AgentWaitRecord]?

    /// Pending calls still need the normal recovery checks before their
    /// results can be projected as history for the replacement model.
    var modelRebound: Bool?
    var modelBinding: ModelBinding?

    public var savedModelID: UUID? {
        modelBinding?.modelID ?? providerDispatchEnvelope?.modelID ?? providerDispatchRequest?.model.id
    }

    public func matchesModel(provider: ProviderProfile, model: ModelProfile) -> Bool? {
        if let modelBinding { return modelBinding == ModelBinding(provider: provider, model: model) }
        if let envelope = providerDispatchEnvelope {
            return envelope.providerID == provider.id && envelope.modelID == model.id
                && envelope.remoteModelID == model.remoteModelID
                && envelope.providerKind == provider.kind.rawValue
                && envelope.wireProtocol == provider.wireProtocol.rawValue
        }
        if let request = providerDispatchRequest {
            return ModelBinding(provider: request.provider, model: request.model)
                == ModelBinding(provider: provider, model: model)
        }
        return nil
    }

    func rebindingModel(provider: ProviderProfile, model: ModelProfile) -> AgentCheckpoint {
        var checkpoint = self
        // Clearing a stale wire request cannot make a previously invalid
        // approval eligible for dispatch on the new provider.
        if case .waitingApproval = state, undispatchedApproval == nil {
            checkpoint.state = .preparing(.init(goal: messages.last { $0.role == "user" }?.content ?? "",
                                                  resumedFromCheckpoint: true))
        }
        checkpoint.providerDispatchEnvelope = nil
        checkpoint.providerDispatchRequest = nil
        checkpoint.pendingAssistantReasoning = nil
        for index in checkpoint.messages.indices {
            checkpoint.messages[index].reasoningContent = nil
        }
        checkpoint.replayedToolPairs = checkpoint.replayedToolPairs?.map { pair in
            var portable = pair
            portable.assistantReasoning = nil
            portable.isPortableHistory = true
            return portable
        }
        checkpoint.modelRebound = true
        checkpoint.modelBinding = ModelBinding(provider: provider, model: model)
        return checkpoint
    }

    public var hasUnknownToolOutcome: Bool {
        let ledger = HarnessExecutionLedger(records: executionLedgerEntries ?? [])
        return ledger.entries.contains { $0.outcomeUnknown || $0.isUnknownOutcomeOverflowSentinel }
            || pendingToolResults.contains(where: \.outcomeUnknown)
            || (replayedToolPairs?.contains { $0.result.outcomeUnknown } ?? false)
    }

    /// A saved human decision boundary can reopen only its exact,
    /// undispatched call, with fresh authorization.
    public var undispatchedApproval: AgentState.WaitingApproval? {
        guard case .waitingApproval(let waiting) = state,
              providerDispatchEnvelope == nil, providerDispatchRequest == nil,
              pendingToolCalls.filter({ $0.id == waiting.toolCall.id }) == [waiting.toolCall],
              pendingToolResults.allSatisfy({ $0.callID != waiting.toolCall.id }),
              sensitiveToolCallIDs?.contains(waiting.toolCall.id) != true,
              let entries = toolLifecycleEntries else { return nil }
        let owners = entries.filter { $0.callID == waiting.toolCall.id }
        guard owners.count == 1, owners.first?.phase == .recorded,
              owners.first?.toolName == waiting.toolCall.toolName else { return nil }
        return waiting
    }

    /// Current checkpoint file format.
    public static let currentFormatVersion = 5
    /// Current GRDB schema version.
    public static let currentSchemaVersion = 1

    public init(
        formatVersion: Int = AgentCheckpoint.currentFormatVersion,
        runID: UUID,
        conversationID: UUID,
        state: AgentState,
        messages: [ConversationMessage],
        pendingToolCalls: [ToolCall] = [],
        pendingToolResults: [ToolResult] = [],
        approvals: [ApprovalGrant] = [],
        idempotencyKeys: Set<String> = [],
        createdAt: Date = Date(),
        schemaVersion: Int = AgentCheckpoint.currentSchemaVersion,
        parentRunID: UUID? = nil,
        conversationMode: ConversationMode? = nil,
        executionBinding: TaskExecutionBinding? = nil,
        planID: UUID? = nil,
        goalID: UUID? = nil,
        contextCompaction: ContextCompactionRecord? = nil,
        activeChildRunIDs: [UUID]? = nil,
        parentIterationCount: Int? = nil,
        totalIterationCount: Int? = nil,
        executionLedgerEntries: [AgentExecutionLedgerEntry]? = nil,
        toolLifecycleEntries: [AgentToolLifecycleEntry]? = nil,
        providerDispatchEnvelope: ProviderDispatchEnvelope? = nil,
        providerDispatchRequest: ProviderDispatchRequestSnapshot? = nil,
        pendingAssistantReasoning: String? = nil,
        replayedToolPairs: [ReplayedToolPair]? = nil,
        ownedSystemContextID: UUID? = nil,
        sensitiveToolCallIDs: [String]? = nil,
        pendingUserQuestionRequestIDs: [String]? = nil,
        runtimeWaits: [AgentWaitRecord]? = nil
    ) {
        self.formatVersion = formatVersion
        self.runID = runID
        self.conversationID = conversationID
        self.state = state
        self.messages = messages
        self.pendingToolCalls = pendingToolCalls
        self.pendingToolResults = pendingToolResults
        self.approvals = approvals
        self.idempotencyKeys = idempotencyKeys
        self.createdAt = createdAt
        self.schemaVersion = schemaVersion
        self.parentRunID = parentRunID
        self.conversationMode = conversationMode
        self.executionBinding = executionBinding
        self.planID = planID
        self.goalID = goalID
        self.contextCompaction = contextCompaction
        self.activeChildRunIDs = activeChildRunIDs
        self.parentIterationCount = parentIterationCount
        self.totalIterationCount = totalIterationCount
        self.executionLedgerEntries = executionLedgerEntries
        self.toolLifecycleEntries = toolLifecycleEntries
        self.providerDispatchEnvelope = providerDispatchEnvelope
        self.providerDispatchRequest = providerDispatchRequest
        self.pendingAssistantReasoning = pendingAssistantReasoning
        self.replayedToolPairs = replayedToolPairs
        self.ownedSystemContextID = ownedSystemContextID
        self.sensitiveToolCallIDs = sensitiveToolCallIDs
        self.pendingUserQuestionRequestIDs = pendingUserQuestionRequestIDs
        self.runtimeWaits = runtimeWaits
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(self)
    }

    public static func decoded(from data: Data) throws -> AgentCheckpoint {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let checkpoint = try decoder.decode(AgentCheckpoint.self, from: data)
        guard checkpoint.formatVersion <= currentFormatVersion else {
            throw FloeError.validationFailed(
                "Checkpoint format v\(checkpoint.formatVersion) is newer than supported v\(currentFormatVersion)"
            )
        }
        return checkpoint
    }
}

/// Wire-neutral conversation message persisted in checkpoints and GRDB.
public struct ConversationMessage: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    public var role: String
    public var content: String
    public var createdAt: Date
    /// Bounded inline visual evidence belonging to this message. It is only
    /// sent when the selected model actually declares vision support.
    public var images: [ConversationImagePart]
    /// Provider protocol continuity, not tool-state or authorization input.
    public var reasoningContent: String?
    /// App-generated summary coverage. Kept in checkpoints, never serialized
    /// into provider text. This lets a later summary replace the underlying
    /// durable messages even when an earlier summary had a synthetic ID.
    public var contextSourceMessageIDs: [UUID]?

    public init(
        id: UUID = UUID(),
        role: String,
        content: String,
        createdAt: Date = Date(),
        images: [ConversationImagePart] = [],
        reasoningContent: String? = nil,
        contextSourceMessageIDs: [UUID]? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
        self.images = images
        self.reasoningContent = reasoningContent
        self.contextSourceMessageIDs = contextSourceMessageIDs
    }

    private enum CodingKeys: String, CodingKey { case id, role, content, createdAt, images, reasoningContent, contextSourceMessageIDs }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        role = try values.decode(String.self, forKey: .role)
        content = try values.decode(String.self, forKey: .content)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        images = try values.decodeIfPresent([ConversationImagePart].self, forKey: .images) ?? []
        reasoningContent = try values.decodeIfPresent(String.self, forKey: .reasoningContent)
        contextSourceMessageIDs = try values.decodeIfPresent([UUID].self, forKey: .contextSourceMessageIDs)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(role, forKey: .role)
        try values.encode(content, forKey: .content)
        try values.encode(createdAt, forKey: .createdAt)
        if !images.isEmpty { try values.encode(images, forKey: .images) }
        try values.encodeIfPresent(reasoningContent, forKey: .reasoningContent)
        try values.encodeIfPresent(contextSourceMessageIDs, forKey: .contextSourceMessageIDs)
    }
}

public struct ConversationImagePart: Sendable, Codable, Hashable {
    public var mimeType: String
    public var base64: String

    public init(mimeType: String, base64: String) {
        self.mimeType = mimeType
        self.base64 = base64
    }
}
