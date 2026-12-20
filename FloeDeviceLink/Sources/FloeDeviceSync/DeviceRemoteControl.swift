// SPDX-License-Identifier: MPL-2.0

import FloeDeviceLink
import Foundation
import Synchronization

/// Wire and projection bounds for live remote task control. Every response
/// stays well below `FloeDeviceLinkConnection.maximumPayloadBytes` (1 MiB).
public enum DeviceRemoteControlLimits {
    public static let protocolVersion = 1
    /// Page size for `.listTasks` and each `.listPage(offset:)` response.
    public static let maximumTasks = 200
    public static let maximumTaskPageSize = 200
    public static let maximumTotalTasks = 10_000
    public static let maximumTitleBytes = 1_024
    public static let maximumPreviewBytes = 2_048
    public static let maximumIdentifierBytes = 256
    public static let maximumOutputBytes = 256 * 1_024
    public static let maximumReasoningBytes = 64 * 1_024
    public static let maximumApprovalTextBytes = 32 * 1_024
    public static let maximumToolArgumentsBytes = 128 * 1_024
    public static let maximumToolActivities = 50
    public static let maximumActivitySummaryBytes = 2_048
    public static let maximumQueuedInputs = 20
    public static let maximumQueuedTextBytes = 8_192
    public static let maximumSteerBytes = 16_384
    public static let maximumQuestionTextBytes = 2_048
    public static let maximumFreeTextBytes = 8_192
    public static let maximumResponseBytes = 900 * 1_024
}

public enum DeviceRemoteControlSupport: Sendable, Equatable {
    /// The peer omitted the capability key: it runs an older Floe build and
    /// must be updated before remote control can be used.
    case requiresPeerUpdate
    /// The peer understands remote control, but its user has not granted
    /// this device access (or has not injected a host).
    case requiresHostAuthorization
    /// The peer granted this paired device remote control.
    case enabled
}

// MARK: - Approval scopes and tool projection

/// File remember scopes, mirroring `FloeMacFileGrantScope` on the Mac host.
public enum DeviceRemoteFileGrantScope: String, Codable, Sendable, Hashable, CaseIterable {
    case task
    case workspace
}

/// Tool remember scopes, mirroring `MacScopedApprovalScope` on the Mac host.
public enum DeviceRemoteToolGrantScope: String, Codable, Sendable, Hashable, CaseIterable {
    case task
    case project
    case session
}

/// Tool execution scope, mirroring `ToolScope` without importing FloeModels.
public enum DeviceRemoteToolScope: Codable, Sendable, Hashable {
    case local
    case host(UUID)
    case hostPath(hostID: UUID, path: String)
}

/// A pending tool approval projected from `HostAgentApproval` /
/// `MacWorkspaceApprovalView`. `rememberFileScopes` and `rememberToolScopes`
/// list only the grants the host allows for this exact call.
public struct DeviceRemoteApproval: Codable, Sendable, Hashable, Identifiable {
    public var id: String { "\(runID.uuidString):\(callID)" }
    public var conversationID: UUID
    public var runID: UUID
    public var workspaceID: UUID
    public var workspaceName: String?
    public var callID: String
    public var toolName: String
    public var argumentsJSON: Data?
    public var scope: DeviceRemoteToolScope
    public var reason: String
    /// Optional host-localized action summary. When nil, the client derives a
    /// concise label from `toolName`.
    public var actionTitle: String?
    public var path: String?
    public var text: String?
    public var previousText: String?
    public var riskLabels: [String]
    public var changesState: Bool
    public var canAllow: Bool
    public var rememberFileScopes: [DeviceRemoteFileGrantScope]
    public var rememberToolScopes: [DeviceRemoteToolGrantScope]
    public var requestedAt: Date

    public init(conversationID: UUID, runID: UUID, workspaceID: UUID, workspaceName: String? = nil,
                callID: String, toolName: String, argumentsJSON: Data? = nil, scope: DeviceRemoteToolScope = .local,
                reason: String = "", actionTitle: String? = nil, path: String? = nil, text: String? = nil,
                previousText: String? = nil, riskLabels: [String] = [], changesState: Bool = true,
                canAllow: Bool = true, rememberFileScopes: [DeviceRemoteFileGrantScope] = [],
                rememberToolScopes: [DeviceRemoteToolGrantScope] = [], requestedAt: Date = Date()) {
        self.conversationID = conversationID
        self.runID = runID
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.callID = callID
        self.toolName = toolName
        self.argumentsJSON = argumentsJSON
        self.scope = scope
        self.reason = reason
        self.actionTitle = actionTitle
        self.path = path
        self.text = text
        self.previousText = previousText
        self.riskLabels = riskLabels
        self.changesState = changesState
        self.canAllow = canAllow
        self.rememberFileScopes = rememberFileScopes
        self.rememberToolScopes = rememberToolScopes
        self.requestedAt = requestedAt
    }

    public func validated() throws -> DeviceRemoteApproval {
        try DeviceRemoteWire.validateIdentifier(callID)
        try DeviceRemoteWire.validateIdentifier(toolName)
        if let argumentsJSON {
            guard argumentsJSON.count <= DeviceRemoteControlLimits.maximumToolArgumentsBytes else {
                throw DeviceHistorySyncError.tooLarge
            }
        }
        if !canAllow, !rememberFileScopes.isEmpty || !rememberToolScopes.isEmpty {
            throw DeviceHistorySyncError.invalidResponse
        }
        guard Set(rememberFileScopes).count == rememberFileScopes.count,
              Set(rememberToolScopes).count == rememberToolScopes.count,
              Set(riskLabels).count == riskLabels.count else {
            throw DeviceHistorySyncError.invalidResponse
        }
        return DeviceRemoteApproval(
            conversationID: conversationID, runID: runID, workspaceID: workspaceID,
            workspaceName: workspaceName.map { DeviceRemoteWire.clamp($0, DeviceRemoteControlLimits.maximumTitleBytes).text },
            callID: callID, toolName: toolName, argumentsJSON: argumentsJSON, scope: scope,
            reason: DeviceRemoteWire.clamp(reason, DeviceRemoteControlLimits.maximumPreviewBytes).text,
            actionTitle: actionTitle.map { DeviceRemoteWire.clamp($0, DeviceRemoteControlLimits.maximumPreviewBytes).text },
            path: path.map { DeviceRemoteWire.clamp($0, DeviceRemoteControlLimits.maximumTitleBytes).text },
            text: text.map { DeviceRemoteWire.clamp($0, DeviceRemoteControlLimits.maximumApprovalTextBytes).text },
            previousText: previousText.map { DeviceRemoteWire.clamp($0, DeviceRemoteControlLimits.maximumApprovalTextBytes).text },
            riskLabels: Array(riskLabels.prefix(16)).map { DeviceRemoteWire.clamp($0, 128).text },
            changesState: changesState, canAllow: canAllow,
            rememberFileScopes: rememberFileScopes, rememberToolScopes: rememberToolScopes,
            requestedAt: requestedAt)
    }
}

public struct DeviceRemoteApprovalDecision: Codable, Sendable, Hashable {
    public var allow: Bool
    public var rememberFileScope: DeviceRemoteFileGrantScope?
    public var rememberToolScope: DeviceRemoteToolGrantScope?

    public init(allow: Bool, rememberFileScope: DeviceRemoteFileGrantScope? = nil,
                rememberToolScope: DeviceRemoteToolGrantScope? = nil) {
        self.allow = allow
        self.rememberFileScope = allow ? rememberFileScope : nil
        self.rememberToolScope = allow ? rememberToolScope : nil
    }

    public static let deny = DeviceRemoteApprovalDecision(allow: false)

    public static func allow(rememberFile: DeviceRemoteFileGrantScope? = nil,
                             rememberTool: DeviceRemoteToolGrantScope? = nil) -> Self {
        Self(allow: true, rememberFileScope: rememberFile, rememberToolScope: rememberTool)
    }

    public func validated(for approval: DeviceRemoteApproval) throws -> DeviceRemoteApprovalDecision {
        guard !allow || approval.canAllow else { throw DeviceHistorySyncError.invalidResponse }
        if let rememberFileScope, !approval.rememberFileScopes.contains(rememberFileScope) {
            throw DeviceHistorySyncError.invalidResponse
        }
        if let rememberToolScope, !approval.rememberToolScopes.contains(rememberToolScope) {
            throw DeviceHistorySyncError.invalidResponse
        }
        return self
    }
}

public enum DeviceRemoteApprovalResolution: String, Codable, Sendable, Hashable {
    case accepted
    case notPending
    case rejected
}

public struct DeviceRemoteApprovalReceipt: Codable, Sendable, Hashable {
    public var operationID: UUID
    public var resolution: DeviceRemoteApprovalResolution
    public var accepted: Bool { resolution == .accepted }

    public init(operationID: UUID, resolution: DeviceRemoteApprovalResolution) {
        self.operationID = operationID
        self.resolution = resolution
    }

    public init(operationID: UUID, accepted: Bool) {
        self.init(operationID: operationID, resolution: accepted ? .accepted : .notPending)
    }
}

// MARK: - Question projection (mirrors UserQuestion / HostAgentQuestion)

public enum DeviceRemoteQuestionSensitivity: String, Codable, Sendable, Hashable {
    case ordinary, credential
}

public enum DeviceRemoteQuestionSelectionMode: String, Codable, Sendable, Hashable {
    case single, multiple
}

public enum DeviceRemoteQuestionWaitPolicy: String, Codable, Sendable, Hashable {
    case required, optionalContinue, optionalDeadline
}

public enum DeviceRemoteQuestionStatus: String, Codable, Sendable, Hashable {
    case pending, answered, expired, cancelled
}

public enum DeviceRemoteQuestionRequestState: String, Codable, Sendable, Hashable {
    case awaitingAnswer, awaitingOptional, settled, cancelled
}

public struct DeviceRemoteQuestionOption: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public var detail: String?

    public init(id: String, label: String, detail: String? = nil) {
        self.id = id
        self.label = label
        self.detail = detail
    }
}

public struct DeviceRemoteQuestionItem: Codable, Sendable, Hashable, Identifiable {
    public var id: String { questionID }
    public var questionID: String
    public var text: String
    public var answerSensitivity: DeviceRemoteQuestionSensitivity
    public var options: [DeviceRemoteQuestionOption]
    public var selectionMode: DeviceRemoteQuestionSelectionMode
    public var allowsFreeText: Bool
    public var waitPolicy: DeviceRemoteQuestionWaitPolicy
    public var status: DeviceRemoteQuestionStatus
    public var revision: Int
    public var deadlineAt: Date?

    public init(questionID: String, text: String, answerSensitivity: DeviceRemoteQuestionSensitivity = .ordinary,
                options: [DeviceRemoteQuestionOption] = [], selectionMode: DeviceRemoteQuestionSelectionMode = .single,
                allowsFreeText: Bool = false, waitPolicy: DeviceRemoteQuestionWaitPolicy = .required,
                status: DeviceRemoteQuestionStatus = .pending, revision: Int = 1, deadlineAt: Date? = nil) {
        self.questionID = questionID
        self.text = text
        self.answerSensitivity = answerSensitivity
        self.options = options
        self.selectionMode = selectionMode
        self.allowsFreeText = allowsFreeText
        self.waitPolicy = waitPolicy
        self.status = status
        self.revision = revision
        self.deadlineAt = deadlineAt
    }

    public var isTextOnly: Bool { options.isEmpty }
    public var isPending: Bool { status == .pending }

    /// Same answer rules as `UserQuestionAnswer.validated(for:partial:)`:
    /// unique known option IDs, single-select exclusivity with custom text,
    /// and notes only when `allowsFreeText` is true.
    public func validated(_ answer: DeviceRemoteQuestionAnswer, partial: Bool = false) throws -> DeviceRemoteQuestionAnswer {
        let text = (answer.freeText?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        let custom = (answer.customText?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        for value in [text, custom].compactMap({ $0 }) {
            guard value.utf8.count <= DeviceRemoteControlLimits.maximumFreeTextBytes else {
                throw DeviceHistorySyncError.tooLarge
            }
        }
        guard Set(answer.selectedOptionIDs).count == answer.selectedOptionIDs.count else {
            throw DeviceHistorySyncError.invalidResponse
        }
        let known = Set(options.map(\.id))
        guard answer.selectedOptionIDs.allSatisfy({ known.contains($0) }) else {
            throw DeviceHistorySyncError.invalidResponse
        }
        if isTextOnly {
            guard answer.selectedOptionIDs.isEmpty, custom == nil else { throw DeviceHistorySyncError.invalidResponse }
            if !partial, text == nil { throw DeviceHistorySyncError.invalidResponse }
        } else {
            if custom != nil, !answer.selectedOptionIDs.isEmpty, selectionMode == .single {
                throw DeviceHistorySyncError.invalidResponse
            }
            if !partial {
                switch selectionMode {
                case .single:
                    guard answer.selectedOptionIDs.count == 1 || custom != nil else { throw DeviceHistorySyncError.invalidResponse }
                case .multiple:
                    guard !answer.selectedOptionIDs.isEmpty || custom != nil else { throw DeviceHistorySyncError.invalidResponse }
                }
            } else if selectionMode == .single, answer.selectedOptionIDs.count > 1 {
                throw DeviceHistorySyncError.invalidResponse
            }
            if text != nil, !allowsFreeText { throw DeviceHistorySyncError.invalidResponse }
        }
        return DeviceRemoteQuestionAnswer(
            selectedOptionIDs: answer.selectedOptionIDs, freeText: text,
            customText: custom ?? (partial && answer.customText != nil ? "" : nil))
    }
}

public struct DeviceRemoteQuestionAnswerTarget: Codable, Sendable, Hashable {
    public var requestID: String
    public var questionID: String
    public var conversationID: UUID
    public var runID: UUID
    public var expectedRevision: Int

    public init(requestID: String, questionID: String, conversationID: UUID, runID: UUID, expectedRevision: Int) {
        self.requestID = requestID
        self.questionID = questionID
        self.conversationID = conversationID
        self.runID = runID
        self.expectedRevision = expectedRevision
    }
}

public struct DeviceRemoteQuestionAnswer: Codable, Sendable, Hashable {
    public var selectedOptionIDs: [String]
    public var freeText: String?
    public var customText: String?

    public init(selectedOptionIDs: [String] = [], freeText: String? = nil, customText: String? = nil) {
        self.selectedOptionIDs = selectedOptionIDs
        self.freeText = freeText
        self.customText = customText
    }
}

public struct DeviceRemoteQuestion: Codable, Sendable, Hashable, Identifiable {
    public var id: String { cardIdentity }
    public var requestID: String
    public var conversationID: UUID
    public var runID: UUID
    public var toolCallID: String
    public var waitPolicy: DeviceRemoteQuestionWaitPolicy
    public var state: DeviceRemoteQuestionRequestState
    public var questions: [DeviceRemoteQuestionItem]
    public var createdAt: Date
    public var updatedAt: Date

    public init(requestID: String, conversationID: UUID, runID: UUID, toolCallID: String,
                waitPolicy: DeviceRemoteQuestionWaitPolicy = .required,
                state: DeviceRemoteQuestionRequestState = .awaitingAnswer,
                questions: [DeviceRemoteQuestionItem], createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.requestID = requestID
        self.conversationID = conversationID
        self.runID = runID
        self.toolCallID = toolCallID
        self.waitPolicy = waitPolicy
        self.state = state
        self.questions = questions
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var currentQuestion: DeviceRemoteQuestionItem? { questions.first(where: \.isPending) }
    public var isCredentialQuestion: Bool { currentQuestion?.answerSensitivity == .credential }
    public var cardIdentity: String {
        let current = currentQuestion.map { "\($0.questionID).\($0.revision)" } ?? "settled"
        return requestID + ":" + current
    }

    public func target(for question: DeviceRemoteQuestionItem) -> DeviceRemoteQuestionAnswerTarget {
        DeviceRemoteQuestionAnswerTarget(requestID: requestID, questionID: question.questionID,
                                          conversationID: conversationID, runID: runID,
                                          expectedRevision: question.revision)
    }
}

public struct DeviceRemoteQuestionReceipt: Codable, Sendable, Hashable {
    public var operationID: UUID
    public var accepted: Bool
    public var alreadySettled: Bool

    public init(operationID: UUID, accepted: Bool, alreadySettled: Bool = false) {
        self.operationID = operationID
        self.accepted = accepted
        self.alreadySettled = alreadySettled
    }
}

// MARK: - Task and run snapshots

/// Raw values match `FloeMacSelfSessionPhase` on the Mac host.
public enum DeviceRemoteRunPhase: String, Codable, Sendable, Hashable, CaseIterable {
    case launched, running, cancelling, ended, startFailed, tornDown

    public var isActive: Bool {
        switch self {
        case .launched, .running, .cancelling: true
        case .ended, .startFailed, .tornDown: false
        }
    }
}

/// Raw values match `FloeMacSelfTerminalOutcome` on the Mac host.
public enum DeviceRemoteTerminalOutcome: String, Codable, Sendable, Hashable, CaseIterable {
    case completed, failed, interrupted, cancelled, blocked, paused, abortedBeforeDispatch, unknown
}

public struct DeviceRemoteToolActivity: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var toolName: String
    public var state: String
    public var summary: String?
    public var outputPath: String?

    public init(id: String, toolName: String, state: String, summary: String? = nil, outputPath: String? = nil) {
        self.id = id
        self.toolName = toolName
        self.state = state
        self.summary = summary
        self.outputPath = outputPath
    }
}

public struct DeviceRemoteQueuedInput: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var text: String
    public var isGuidance: Bool

    public init(id: UUID, text: String, isGuidance: Bool = false) {
        self.id = id
        self.text = text
        self.isGuidance = isGuidance
    }
}

public struct DeviceRemoteRunSnapshot: Codable, Sendable, Hashable {
    public var runID: UUID
    public var startedAt: Date
    public var phase: DeviceRemoteRunPhase
    public var prompt: String?
    public var answerText: String
    public var reasoningText: String
    public var answerTruncated: Bool
    public var reasoningTruncated: Bool
    public var awaitingModel: Bool
    public var reconnectAttempt: Int?
    public var stopping: Bool
    public var toolActivities: [DeviceRemoteToolActivity]
    public var queuedInputs: [DeviceRemoteQueuedInput]

    public init(runID: UUID, startedAt: Date = Date(), phase: DeviceRemoteRunPhase = .running,
                prompt: String? = nil, answerText: String = "", reasoningText: String = "",
                answerTruncated: Bool = false, reasoningTruncated: Bool = false,
                awaitingModel: Bool = false, reconnectAttempt: Int? = nil, stopping: Bool = false,
                toolActivities: [DeviceRemoteToolActivity] = [], queuedInputs: [DeviceRemoteQueuedInput] = []) {
        self.runID = runID
        self.startedAt = startedAt
        self.phase = phase
        self.prompt = prompt
        self.answerText = answerText
        self.reasoningText = reasoningText
        self.answerTruncated = answerTruncated
        self.reasoningTruncated = reasoningTruncated
        self.awaitingModel = awaitingModel
        self.reconnectAttempt = reconnectAttempt
        self.stopping = stopping
        self.toolActivities = toolActivities
        self.queuedInputs = queuedInputs
    }

    public var isActive: Bool { phase.isActive }
}

public struct DeviceRemoteTerminalReceipt: Codable, Sendable, Hashable {
    public var runID: UUID
    public var conversationID: UUID
    public var outcome: DeviceRemoteTerminalOutcome
    public var confirmed: Bool
    public var finishedAt: Date?
    public var unconfirmedReason: String?

    public init(runID: UUID, conversationID: UUID, outcome: DeviceRemoteTerminalOutcome,
                confirmed: Bool, finishedAt: Date? = nil, unconfirmedReason: String? = nil) {
        self.runID = runID
        self.conversationID = conversationID
        self.outcome = outcome
        self.confirmed = confirmed
        self.finishedAt = finishedAt
        self.unconfirmedReason = unconfirmedReason
    }
}

public struct DeviceRemoteTaskSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID { conversationID }
    public var conversationID: UUID
    public var title: String
    public var isRunning: Bool
    public var runID: UUID?
    public var phase: DeviceRemoteRunPhase?
    public var stopping: Bool
    public var hasPendingApproval: Bool
    public var hasPendingQuestion: Bool
    public var updatedAt: Date?
    public var preview: String?

    public init(conversationID: UUID, title: String, isRunning: Bool = false, runID: UUID? = nil,
                phase: DeviceRemoteRunPhase? = nil, stopping: Bool = false,
                hasPendingApproval: Bool = false, hasPendingQuestion: Bool = false,
                updatedAt: Date? = nil, preview: String? = nil) {
        self.conversationID = conversationID
        self.title = title
        self.isRunning = isRunning
        self.runID = runID
        self.phase = phase
        self.stopping = stopping
        self.hasPendingApproval = hasPendingApproval
        self.hasPendingQuestion = hasPendingQuestion
        self.updatedAt = updatedAt
        self.preview = preview
    }
}

/// One page of ordinary tasks from the controlled Mac. `totalCount` is the
/// full number of ordinary tasks at the time of the snapshot.
public struct DeviceRemoteTaskPage: Codable, Sendable, Hashable {
    public var offset: Int
    public var totalCount: Int
    public var hasMore: Bool
    public var tasks: [DeviceRemoteTaskSummary]

    public init(offset: Int, totalCount: Int, hasMore: Bool, tasks: [DeviceRemoteTaskSummary]) {
        self.offset = offset
        self.totalCount = totalCount
        self.hasMore = hasMore
        self.tasks = tasks
    }
}

public struct DeviceRemoteTaskDetail: Codable, Sendable, Hashable {
    public var conversationID: UUID
    public var title: String
    /// Monotonic host snapshot version for this conversation; increments
    /// whenever run text, pending cards, or lifecycle state change.
    public var version: UInt64
    public var fetchedAt: Date
    public var run: DeviceRemoteRunSnapshot?
    public var pendingApproval: DeviceRemoteApproval?
    public var pendingQuestion: DeviceRemoteQuestion?
    public var lastTerminal: DeviceRemoteTerminalReceipt?

    public init(conversationID: UUID, title: String, version: UInt64 = 0, fetchedAt: Date = Date(),
                run: DeviceRemoteRunSnapshot? = nil, pendingApproval: DeviceRemoteApproval? = nil,
                pendingQuestion: DeviceRemoteQuestion? = nil, lastTerminal: DeviceRemoteTerminalReceipt? = nil) {
        self.conversationID = conversationID
        self.title = title
        self.version = version
        self.fetchedAt = fetchedAt
        self.run = run
        self.pendingApproval = pendingApproval
        self.pendingQuestion = pendingQuestion
        self.lastTerminal = lastTerminal
    }

    public var isRunning: Bool { run?.isActive == true }

    /// Returns a confirmed terminal receipt for `runID` only when that run is
    /// no longer active and the host proved its durable terminal boundary.
    public func confirmedTerminal(for runID: UUID) -> DeviceRemoteTerminalReceipt? {
        if run?.runID == runID, run?.isActive == true { return nil }
        guard let lastTerminal, lastTerminal.runID == runID, lastTerminal.confirmed else { return nil }
        return lastTerminal
    }

    /// Clamps host-supplied text to wire budgets without dropping the snapshot.
    public func bounded() throws -> DeviceRemoteTaskDetail {
        guard title.utf8.count <= DeviceRemoteControlLimits.maximumTitleBytes * 4 else {
            throw DeviceHistorySyncError.invalidResponse
        }
        var copy = self
        copy.title = DeviceRemoteWire.clamp(title, DeviceRemoteControlLimits.maximumTitleBytes).text
        if let pendingApproval {
            let valid = try pendingApproval.validated()
            guard valid.conversationID == conversationID, valid.runID == run?.runID || run == nil else {
                throw DeviceHistorySyncError.invalidResponse
            }
            copy.pendingApproval = valid
        }
        if let pendingQuestion {
            try DeviceRemoteWire.validateIdentifier(pendingQuestion.requestID)
            try DeviceRemoteWire.validateIdentifier(pendingQuestion.toolCallID)
            guard pendingQuestion.conversationID == conversationID,
                  (1...3).contains(pendingQuestion.questions.count),
                  Set(pendingQuestion.questions.map(\.questionID)).count == pendingQuestion.questions.count else {
                throw DeviceHistorySyncError.invalidResponse
            }
            copy.pendingQuestion = DeviceRemoteQuestion(
                requestID: pendingQuestion.requestID, conversationID: conversationID, runID: pendingQuestion.runID,
                toolCallID: pendingQuestion.toolCallID, waitPolicy: pendingQuestion.waitPolicy,
                state: pendingQuestion.state,
                questions: pendingQuestion.questions.map { item in
                    DeviceRemoteQuestionItem(
                        questionID: item.questionID,
                        text: DeviceRemoteWire.clamp(item.text, DeviceRemoteControlLimits.maximumQuestionTextBytes).text,
                        answerSensitivity: item.answerSensitivity,
                        options: Array(item.options.prefix(8)).map {
                            DeviceRemoteQuestionOption(
                                id: $0.id,
                                label: DeviceRemoteWire.clamp($0.label, 800).text,
                                detail: $0.detail.map { DeviceRemoteWire.clamp($0, 1_600).text })
                        },
                        selectionMode: item.selectionMode, allowsFreeText: item.allowsFreeText,
                        waitPolicy: item.waitPolicy, status: item.status, revision: item.revision,
                        deadlineAt: item.deadlineAt)
                },
                createdAt: pendingQuestion.createdAt, updatedAt: pendingQuestion.updatedAt)
        }
        if let run {
            let answer = DeviceRemoteWire.clamp(run.answerText, DeviceRemoteControlLimits.maximumOutputBytes)
            let reasoning = DeviceRemoteWire.clamp(run.reasoningText, DeviceRemoteControlLimits.maximumReasoningBytes)
            copy.run = DeviceRemoteRunSnapshot(
                runID: run.runID, startedAt: run.startedAt, phase: run.phase,
                prompt: run.prompt.map { DeviceRemoteWire.clamp($0, DeviceRemoteControlLimits.maximumPreviewBytes).text },
                answerText: answer.text, reasoningText: reasoning.text,
                answerTruncated: run.answerTruncated || answer.truncated,
                reasoningTruncated: run.reasoningTruncated || reasoning.truncated,
                awaitingModel: run.awaitingModel, reconnectAttempt: run.reconnectAttempt, stopping: run.stopping,
                toolActivities: Array(run.toolActivities.suffix(DeviceRemoteControlLimits.maximumToolActivities)).map {
                    DeviceRemoteToolActivity(
                        id: DeviceRemoteWire.clamp($0.id, DeviceRemoteControlLimits.maximumIdentifierBytes).text,
                        toolName: DeviceRemoteWire.clamp($0.toolName, DeviceRemoteControlLimits.maximumIdentifierBytes).text,
                        state: DeviceRemoteWire.clamp($0.state, 64).text,
                        summary: $0.summary.map { DeviceRemoteWire.clamp($0, DeviceRemoteControlLimits.maximumActivitySummaryBytes).text },
                        outputPath: $0.outputPath.map { DeviceRemoteWire.clamp($0, DeviceRemoteControlLimits.maximumTitleBytes).text })
                },
                queuedInputs: Array(run.queuedInputs.suffix(DeviceRemoteControlLimits.maximumQueuedInputs)).map {
                    DeviceRemoteQueuedInput(
                        id: $0.id,
                        text: DeviceRemoteWire.clamp($0.text, DeviceRemoteControlLimits.maximumQueuedTextBytes).text,
                        isGuidance: $0.isGuidance)
                })
        }
        return copy
    }
}

// MARK: - Typed host request and response

public struct DeviceRemoteSteerReceipt: Codable, Sendable, Hashable {
    public var operationID: UUID
    public var accepted: Bool
    public var queuedInputID: UUID?
    public var promoted: Bool

    public init(operationID: UUID, accepted: Bool, queuedInputID: UUID? = nil, promoted: Bool = false) {
        self.operationID = operationID
        self.accepted = accepted
        self.queuedInputID = queuedInputID
        self.promoted = promoted
    }
}

public struct DeviceRemoteStopReceipt: Codable, Sendable, Hashable {
    public var operationID: UUID
    public var accepted: Bool
    public var terminal: DeviceRemoteTerminalReceipt?

    public init(operationID: UUID, accepted: Bool, terminal: DeviceRemoteTerminalReceipt? = nil) {
        self.operationID = operationID
        self.accepted = accepted
        self.terminal = terminal
    }

    public var confirmedStopped: Bool { terminal?.confirmed == true }
}

/// Typed request delivered to the Mac host on the main actor. The `peerID`
/// passed alongside it is the Iroh-authenticated Endpoint ID, never a
/// model- or peer-supplied string. Mutating requests carry a caller-generated
/// `operationID` for host-side deduplication plus the exact session, run,
/// request/call, and expected revision identities.
public enum DeviceRemoteControlRequest: Sendable, Hashable {
    /// First page (up to 200 tasks). Prefer `listPage(offset:)` for full lists.
    case listTasks
    /// Zero-based task page (`offset` in `0..<totalCount`, stepping by `tasks.count`).
    case listPage(offset: Int)
    case taskDetail(conversationID: UUID)
    case resolveApproval(operationID: UUID, conversationID: UUID, runID: UUID, callID: String,
                         decision: DeviceRemoteApprovalDecision)
    case answerQuestion(operationID: UUID, target: DeviceRemoteQuestionAnswerTarget, answer: DeviceRemoteQuestionAnswer)
    case cancelQuestion(operationID: UUID, conversationID: UUID, runID: UUID, requestID: String)
    case steer(operationID: UUID, conversationID: UUID, runID: UUID, text: String)
    case stop(operationID: UUID, conversationID: UUID, runID: UUID)

    public var version: Int { DeviceRemoteControlLimits.protocolVersion }

    public var operationID: UUID? {
        switch self {
        case .listTasks, .listPage, .taskDetail: nil
        case .resolveApproval(let id, _, _, _, _), .answerQuestion(let id, _, _),
             .cancelQuestion(let id, _, _, _), .steer(let id, _, _, _), .stop(let id, _, _): id
        }
    }

    public var conversationID: UUID? {
        switch self {
        case .listTasks, .listPage: nil
        case .taskDetail(let id): id
        case .resolveApproval(_, let id, _, _, _), .cancelQuestion(_, let id, _, _),
             .steer(_, let id, _, _), .stop(_, let id, _): id
        case .answerQuestion(_, let target, _): target.conversationID
        }
    }

    public var runID: UUID? {
        switch self {
        case .listTasks, .listPage, .taskDetail: nil
        case .resolveApproval(_, _, let id, _, _), .cancelQuestion(_, _, let id, _),
             .steer(_, _, let id, _), .stop(_, _, let id): id
        case .answerQuestion(_, let target, _): target.runID
        }
    }

    public var requestID: String? {
        switch self {
        case .answerQuestion(_, let target, _): target.requestID
        case .cancelQuestion(_, _, _, let id): id
        default: nil
        }
    }

    public var isMutation: Bool {
        switch self {
        case .listTasks, .listPage, .taskDetail: false
        case .resolveApproval, .answerQuestion, .cancelQuestion, .steer, .stop: true
        }
    }

    public func validated() throws -> DeviceRemoteControlRequest {
        switch self {
        case .listTasks:
            return self
        case .listPage(let offset):
            guard offset >= 0, offset % DeviceRemoteControlLimits.maximumTaskPageSize == 0,
                  offset < DeviceRemoteControlLimits.maximumTotalTasks else {
                throw DeviceHistorySyncError.invalidResponse
            }
            return .listPage(offset: offset)
        case .taskDetail(let conversationID):
            return .taskDetail(conversationID: conversationID)
        case .resolveApproval(let operationID, let conversationID, let runID, let callID, let decision):
            try DeviceRemoteWire.validateIdentifier(callID)
            guard decision.allow || (decision.rememberFileScope == nil && decision.rememberToolScope == nil) else {
                throw DeviceHistorySyncError.invalidResponse
            }
            return .resolveApproval(operationID: operationID, conversationID: conversationID, runID: runID,
                                    callID: callID, decision: decision)
        case .answerQuestion(let operationID, let target, let answer):
            try DeviceRemoteWire.validateIdentifier(target.requestID)
            try DeviceRemoteWire.validateIdentifier(target.questionID)
            guard target.expectedRevision >= 1 else { throw DeviceHistorySyncError.invalidResponse }
            return .answerQuestion(operationID: operationID, target: target, answer: answer)
        case .cancelQuestion(let operationID, let conversationID, let runID, let requestID):
            try DeviceRemoteWire.validateIdentifier(requestID)
            return .cancelQuestion(operationID: operationID, conversationID: conversationID, runID: runID, requestID: requestID)
        case .steer(let operationID, let conversationID, let runID, let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, text.utf8.count <= DeviceRemoteControlLimits.maximumSteerBytes,
                  !text.utf8.contains(0) else { throw DeviceHistorySyncError.invalidResponse }
            return .steer(operationID: operationID, conversationID: conversationID, runID: runID, text: text)
        case .stop(let operationID, let conversationID, let runID):
            return .stop(operationID: operationID, conversationID: conversationID, runID: runID)
        }
    }
}

extension DeviceRemoteControlRequest: Codable {
    private enum Operation: String, Codable {
        case listTasks, listPage, taskDetail, resolveApproval, answerQuestion, cancelQuestion, steer, stop
    }

    private enum CodingKeys: String, CodingKey {
        case version, operation, offset, operationID, conversationID, runID, callID, requestID
        case decision, target, answer, text
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 0
        guard version == DeviceRemoteControlLimits.protocolVersion else {
            throw DeviceHistorySyncError.unsupportedVersion
        }
        let operation: Operation
        do {
            operation = try values.decode(Operation.self, forKey: .operation)
        } catch {
            throw DeviceHistorySyncError.unsupportedVersion
        }
        func required<T: Decodable>(_ key: CodingKeys, _ type: T.Type = T.self) throws -> T {
            guard let value = try values.decodeIfPresent(type, forKey: key) else {
                throw DeviceHistorySyncError.invalidResponse
            }
            return value
        }
        switch operation {
        case .listTasks:
            self = .listTasks
        case .listPage:
            self = .listPage(offset: try required(.offset))
        case .taskDetail:
            self = .taskDetail(conversationID: try required(.conversationID))
        case .resolveApproval:
            self = .resolveApproval(operationID: try required(.operationID), conversationID: try required(.conversationID),
                                    runID: try required(.runID), callID: try required(.callID),
                                    decision: try required(.decision))
        case .answerQuestion:
            self = .answerQuestion(operationID: try required(.operationID), target: try required(.target),
                                   answer: try required(.answer))
        case .cancelQuestion:
            self = .cancelQuestion(operationID: try required(.operationID), conversationID: try required(.conversationID),
                                   runID: try required(.runID), requestID: try required(.requestID))
        case .steer:
            self = .steer(operationID: try required(.operationID), conversationID: try required(.conversationID),
                          runID: try required(.runID), text: try required(.text))
        case .stop:
            self = .stop(operationID: try required(.operationID), conversationID: try required(.conversationID),
                         runID: try required(.runID))
        }
        _ = try validated()
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        switch self {
        case .listTasks:
            try values.encode(Operation.listTasks, forKey: .operation)
        case .listPage(let offset):
            try values.encode(Operation.listPage, forKey: .operation)
            try values.encode(offset, forKey: .offset)
        case .taskDetail(let conversationID):
            try values.encode(Operation.taskDetail, forKey: .operation)
            try values.encode(conversationID, forKey: .conversationID)
        case .resolveApproval(let operationID, let conversationID, let runID, let callID, let decision):
            try values.encode(Operation.resolveApproval, forKey: .operation)
            try values.encode(operationID, forKey: .operationID)
            try values.encode(conversationID, forKey: .conversationID)
            try values.encode(runID, forKey: .runID)
            try values.encode(callID, forKey: .callID)
            try values.encode(decision, forKey: .decision)
        case .answerQuestion(let operationID, let target, let answer):
            try values.encode(Operation.answerQuestion, forKey: .operation)
            try values.encode(operationID, forKey: .operationID)
            try values.encode(target, forKey: .target)
            try values.encode(answer, forKey: .answer)
        case .cancelQuestion(let operationID, let conversationID, let runID, let requestID):
            try values.encode(Operation.cancelQuestion, forKey: .operation)
            try values.encode(operationID, forKey: .operationID)
            try values.encode(conversationID, forKey: .conversationID)
            try values.encode(runID, forKey: .runID)
            try values.encode(requestID, forKey: .requestID)
        case .steer(let operationID, let conversationID, let runID, let text):
            try values.encode(Operation.steer, forKey: .operation)
            try values.encode(operationID, forKey: .operationID)
            try values.encode(conversationID, forKey: .conversationID)
            try values.encode(runID, forKey: .runID)
            try values.encode(text, forKey: .text)
        case .stop(let operationID, let conversationID, let runID):
            try values.encode(Operation.stop, forKey: .operation)
            try values.encode(operationID, forKey: .operationID)
            try values.encode(conversationID, forKey: .conversationID)
            try values.encode(runID, forKey: .runID)
        }
    }
}

public enum DeviceRemoteControlResponse: Sendable, Hashable {
    case taskList([DeviceRemoteTaskSummary])
    case taskPage(DeviceRemoteTaskPage)
    case taskDetail(DeviceRemoteTaskDetail)
    case approval(DeviceRemoteApprovalReceipt)
    case question(DeviceRemoteQuestionReceipt)
    case steer(DeviceRemoteSteerReceipt)
    case stop(DeviceRemoteStopReceipt)

    public var version: Int { DeviceRemoteControlLimits.protocolVersion }

    public func validated(for request: DeviceRemoteControlRequest) throws -> DeviceRemoteControlResponse {
        switch (request, self) {
        case (.listTasks, .taskList(let tasks)):
            guard tasks.count <= DeviceRemoteControlLimits.maximumTaskPageSize else {
                throw DeviceHistorySyncError.invalidResponse
            }
            return .taskList(try Self.boundedTasks(tasks))
        case (.listPage(let offset), .taskPage(let page)):
            guard page.offset == offset, page.totalCount >= 0,
                  page.totalCount <= DeviceRemoteControlLimits.maximumTotalTasks,
                  offset <= page.totalCount,
                  page.tasks.count <= DeviceRemoteControlLimits.maximumTaskPageSize,
                  offset + page.tasks.count <= page.totalCount,
                  page.hasMore == (offset + page.tasks.count < page.totalCount),
                  page.hasMore ? !page.tasks.isEmpty : true else {
                throw DeviceHistorySyncError.invalidResponse
            }
            return .taskPage(DeviceRemoteTaskPage(
                offset: offset, totalCount: page.totalCount, hasMore: page.hasMore,
                tasks: try Self.boundedTasks(page.tasks)))
        case (.taskDetail(let conversationID), .taskDetail(let detail)):
            guard detail.conversationID == conversationID else { throw DeviceHistorySyncError.invalidResponse }
            return .taskDetail(try detail.bounded())
        case (.resolveApproval(let operationID, _, _, _, _), .approval(let receipt)):
            guard receipt.operationID == operationID else { throw DeviceHistorySyncError.invalidResponse }
            return self
        case (.answerQuestion(let operationID, _, _), .question(let receipt)),
             (.cancelQuestion(let operationID, _, _, _), .question(let receipt)):
            guard receipt.operationID == operationID else { throw DeviceHistorySyncError.invalidResponse }
            return self
        case (.steer(let operationID, _, _, _), .steer(let receipt)):
            guard receipt.operationID == operationID else { throw DeviceHistorySyncError.invalidResponse }
            return self
        case (.stop(let operationID, let conversationID, let runID), .stop(let receipt)):
            guard receipt.operationID == operationID,
                  receipt.terminal.map({ $0.runID == runID && $0.conversationID == conversationID }) ?? true else {
                throw DeviceHistorySyncError.invalidResponse
            }
            return self
        default:
            throw DeviceHistorySyncError.invalidResponse
        }
    }

    private static func boundedTasks(_ tasks: [DeviceRemoteTaskSummary]) throws -> [DeviceRemoteTaskSummary] {
        guard Set(tasks.map(\.conversationID)).count == tasks.count else {
            throw DeviceHistorySyncError.invalidResponse
        }
        return tasks.map { task in
            DeviceRemoteTaskSummary(
                conversationID: task.conversationID,
                title: DeviceRemoteWire.clamp(task.title, DeviceRemoteControlLimits.maximumTitleBytes).text,
                isRunning: task.isRunning, runID: task.runID, phase: task.phase, stopping: task.stopping,
                hasPendingApproval: task.hasPendingApproval, hasPendingQuestion: task.hasPendingQuestion,
                updatedAt: task.updatedAt,
                preview: task.preview.map { DeviceRemoteWire.clamp($0, DeviceRemoteControlLimits.maximumPreviewBytes).text })
        }
    }
}

extension DeviceRemoteControlResponse: Codable {
    private enum Kind: String, Codable {
        case taskList, taskPage, taskDetail, approval, question, steer, stop
    }

    private enum CodingKeys: String, CodingKey {
        case version, kind, tasks, page, detail, approval, question, steer, stop
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 0
        guard version == DeviceRemoteControlLimits.protocolVersion else {
            throw DeviceHistorySyncError.unsupportedVersion
        }
        switch try values.decode(Kind.self, forKey: .kind) {
        case .taskList:
            self = .taskList(try values.decode([DeviceRemoteTaskSummary].self, forKey: .tasks))
        case .taskPage:
            self = .taskPage(try values.decode(DeviceRemoteTaskPage.self, forKey: .page))
        case .taskDetail:
            self = .taskDetail(try values.decode(DeviceRemoteTaskDetail.self, forKey: .detail))
        case .approval:
            self = .approval(try values.decode(DeviceRemoteApprovalReceipt.self, forKey: .approval))
        case .question:
            self = .question(try values.decode(DeviceRemoteQuestionReceipt.self, forKey: .question))
        case .steer:
            self = .steer(try values.decode(DeviceRemoteSteerReceipt.self, forKey: .steer))
        case .stop:
            self = .stop(try values.decode(DeviceRemoteStopReceipt.self, forKey: .stop))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        switch self {
        case .taskList(let tasks):
            try values.encode(Kind.taskList, forKey: .kind)
            try values.encode(tasks, forKey: .tasks)
        case .taskPage(let page):
            try values.encode(Kind.taskPage, forKey: .kind)
            try values.encode(page, forKey: .page)
        case .taskDetail(let detail):
            try values.encode(Kind.taskDetail, forKey: .kind)
            try values.encode(detail, forKey: .detail)
        case .approval(let receipt):
            try values.encode(Kind.approval, forKey: .kind)
            try values.encode(receipt, forKey: .approval)
        case .question(let receipt):
            try values.encode(Kind.question, forKey: .kind)
            try values.encode(receipt, forKey: .question)
        case .steer(let receipt):
            try values.encode(Kind.steer, forKey: .kind)
            try values.encode(receipt, forKey: .steer)
        case .stop(let receipt):
            try values.encode(Kind.stop, forKey: .kind)
            try values.encode(receipt, forKey: .stop)
        }
    }
}

/// Mac host boundary for remote task control. The closure runs on the main
/// actor with the Iroh-authenticated `peerID` and a typed, validated request.
/// The host owns task membership, business deduplication by `operationID`,
/// approval/question CAS, steering, and durable stop confirmation; this
/// package never executes Mac operations itself.
public struct DeviceRemoteControlHost: Sendable {
    public typealias Handler = @MainActor @Sendable (String, DeviceRemoteControlRequest) async throws -> DeviceRemoteControlResponse
    public let handle: Handler

    public init(_ handle: @escaping Handler) {
        self.handle = handle
    }
}

// MARK: - Server-side per-peer authorization broker

/// Lock-protected authorization state shared by the sync listener and the
/// main-actor settings center. Every request checks trust before entering the
/// host closure and re-checks the same grant revision after the host returns,
/// so revoking a peer or unpairing fails an in-flight request closed.
final class DeviceRemoteControlBroker: Sendable {
    private struct State: Sendable {
        var host: DeviceRemoteControlHost?
        var protocolVersion: Int
        var trustedPeers: Set<String> = []
        var revision: UInt64 = 0
        var stopped = false
    }

    private let state: Mutex<State>

    init(host: DeviceRemoteControlHost?, protocolVersion: Int = DeviceRemoteControlLimits.protocolVersion) {
        state = Mutex(State(host: host, protocolVersion: protocolVersion))
    }

    var supportsRemoteControl: Bool {
        state.withLock { !$0.stopped && $0.host != nil && $0.protocolVersion >= 1 }
    }

    func update(host: DeviceRemoteControlHost? = nil, trustedPeers: Set<String>) {
        state.withLock { current in
            if let host { current.host = host }
            if current.trustedPeers != trustedPeers {
                current.trustedPeers = trustedPeers
                current.revision &+= 1
            }
        }
    }

    func stop() {
        state.withLock {
            $0.stopped = true
            $0.trustedPeers = []
            $0.revision &+= 1
        }
    }

    func support(for peer: String) -> DeviceRemoteControlSupport {
        state.withLock { current in
            guard !current.stopped, current.host != nil, current.protocolVersion >= 1 else { return .requiresPeerUpdate }
            return current.trustedPeers.contains(peer) ? .enabled : .requiresHostAuthorization
        }
    }

    func handle(peer: String, payload: Data) async throws -> Data {
        let request = try JSONDecoder().decode(DeviceRemoteControlRequest.self, from: payload).validated()
        let (host, revision) = try authorize(peer: peer)
        // Hop to the main actor first and re-check the exact grant revision
        // synchronously right before entering the host, so a revocation that
        // ran while this call waited in the main-actor queue blocks entry.
        let response = try await Self.invoke(host: host, peer: peer, request: request) { [weak self] in
            guard let self else { throw DeviceHistorySyncError.notShared }
            try self.revalidate(peer: peer, revision: revision)
        }
        try revalidate(peer: peer, revision: revision)
        let bounded = try response.validated(for: request)
        let data = try JSONEncoder().encode(bounded)
        guard data.count <= DeviceRemoteControlLimits.maximumResponseBytes else {
            throw DeviceHistorySyncError.tooLarge
        }
        try revalidate(peer: peer, revision: revision)
        return data
    }

    @MainActor
    private static func invoke(host: DeviceRemoteControlHost, peer: String, request: DeviceRemoteControlRequest,
                               beforeEntry: @MainActor () throws -> Void) async throws -> DeviceRemoteControlResponse {
        try beforeEntry()
        return try await host.handle(peer, request)
    }

    private func authorize(peer: String) throws -> (DeviceRemoteControlHost, UInt64) {
        try state.withLock { current in
            guard !current.stopped, current.protocolVersion >= 1 else {
                throw DeviceHistorySyncError.unsupportedVersion
            }
            guard let host = current.host, current.trustedPeers.contains(peer) else {
                throw DeviceHistorySyncError.notShared
            }
            return (host, current.revision)
        }
    }

    private func revalidate(peer: String, revision: UInt64) throws {
        try state.withLock { current in
            guard !current.stopped, current.revision == revision, current.trustedPeers.contains(peer) else {
                throw DeviceHistorySyncError.notShared
            }
        }
    }
}

// MARK: - Client session (read-only reconnect, never replay commands)

/// A remote-control client over the already authenticated Iroh link.
///
/// Read-only polls (`listTasks`, `taskDetail`) reconnect and re-read after a
/// disconnect. Mutating requests (`perform`) are sent at most once per call:
/// if the connection drops mid-command, the client discards the connection,
/// throws, and leaves reconciliation to the next read-only poll.
public actor DeviceRemoteControlClient {
    public nonisolated let peerID: String
    private let peer: FloeDeviceLinkAddress
    private let connect: @Sendable () async throws -> FloeDeviceLinkConnection
    private let isStillPaired: @MainActor @Sendable () -> Bool
    private var connection: FloeDeviceLinkConnection?
    private var support: DeviceRemoteControlSupport?

    public init(peer: FloeDeviceLinkAddress,
                connect: @escaping @Sendable () async throws -> FloeDeviceLinkConnection,
                isStillPaired: @escaping @MainActor @Sendable () -> Bool = { true }) {
        self.peer = peer
        self.peerID = peer.endpointID
        self.connect = connect
        self.isStillPaired = isStillPaired
    }

    deinit {
        try? connection?.close()
    }

    public func close() {
        support = nil
        let current = connection
        connection = nil
        try? current?.close()
    }

    /// Probes peer support without sending any remote-control operation, so
    /// legacy peers are never sent an operation they cannot decode.
    @discardableResult
    public func probe() async throws -> DeviceRemoteControlSupport {
        let connection = try await ensureConnection()
        let capabilities = try await DeviceHistorySync.fetchOffers(on: connection)
        let resolved: DeviceRemoteControlSupport = switch capabilities.remoteControl {
        case .enabled: .enabled
        case .disabled: .requiresHostAuthorization
        case .legacy: .requiresPeerUpdate
        }
        support = resolved
        return resolved
    }

    /// Fetches every ordinary task page from the peer. Read-only and safe to
    /// restart from offset 0 after a reconnect.
    public func listTasks() async throws -> [DeviceRemoteTaskSummary] {
        var tasks: [DeviceRemoteTaskSummary] = []
        var seen = Set<UUID>()
        var offset = 0
        while true {
            let page = try await listTaskPage(offset: offset)
            for task in page.tasks where seen.insert(task.conversationID).inserted {
                tasks.append(task)
            }
            guard page.hasMore else { return tasks }
            guard !page.tasks.isEmpty else { throw DeviceHistorySyncError.invalidResponse }
            offset += page.tasks.count
        }
    }

    /// Fetches a single page of up to `DeviceRemoteControlLimits.maximumTaskPageSize` tasks.
    public func listTaskPage(offset: Int = 0) async throws -> DeviceRemoteTaskPage {
        let response = try await perform(.listPage(offset: offset))
        guard case .taskPage(let page) = response else { throw DeviceHistorySyncError.invalidResponse }
        return page
    }

    public func taskDetail(_ conversationID: UUID) async throws -> DeviceRemoteTaskDetail {
        let response = try await perform(.taskDetail(conversationID: conversationID))
        guard case .taskDetail(let detail) = response else { throw DeviceHistorySyncError.invalidResponse }
        return detail
    }

    /// Sends a typed request once. Mutations are never retried automatically.
    @discardableResult
    public func perform(_ request: DeviceRemoteControlRequest) async throws -> DeviceRemoteControlResponse {
        let request = try request.validated()
        do {
            if support != .enabled {
                let current = try await probe()
                guard current == .enabled else { throw Self.error(for: current) }
            }
            let connection = try await ensureConnection()
            let response = try await DeviceHistorySync.sendRemote(request, on: connection)
            return try response.validated(for: request)
        } catch let failure as DeviceHistorySyncError {
            if failure == .notShared || failure == .unsupportedVersion {
                support = failure == .notShared ? .requiresHostAuthorization : .requiresPeerUpdate
            } else if failure == .disconnected {
                close()
            }
            throw failure
        } catch {
            // Transport failure: drop the broken connection. A later read-only
            // poll reconnects and re-reads; this mutation is NOT replayed.
            close()
            throw DeviceHistorySyncError.disconnected
        }
    }

    private func ensureConnection() async throws -> FloeDeviceLinkConnection {
        if let connection { return connection }
        guard await isStillPaired() else { throw DeviceHistorySyncError.notShared }
        let opened = try await connect()
        guard await isStillPaired() else {
            try? opened.close()
            throw DeviceHistorySyncError.notShared
        }
        connection = opened
        support = nil
        return opened
    }

    private static func error(for support: DeviceRemoteControlSupport) -> DeviceHistorySyncError {
        support == .requiresPeerUpdate ? .unsupportedVersion : .notShared
    }
}

enum DeviceRemoteWire {
    static func validateIdentifier(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= DeviceRemoteControlLimits.maximumIdentifierBytes,
              !value.utf8.contains(0) else {
            throw DeviceHistorySyncError.invalidResponse
        }
    }

    static func clamp(_ value: String, _ maxBytes: Int) -> (text: String, truncated: Bool) {
        guard value.utf8.count > maxBytes else { return (value, false) }
        var end = value.startIndex
        var count = 0
        while end < value.endIndex {
            let next = value.index(after: end)
            let length = value[end..<next].utf8.count
            if count + length > maxBytes { break }
            count += length
            end = next
        }
        return (String(value[..<end]), true)
    }
}
