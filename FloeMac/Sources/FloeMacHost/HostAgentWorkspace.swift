// SPDX-License-Identifier: MPL-2.0

import Combine
import FloeAgentRuntime
import FloeCore
import FloeMacSelfCore
import FloeModels
import FloePersistence
import FloeProviders
import FloeSecurity
import Foundation
import Observation
import UniformTypeIdentifiers
#if FLOE_UNIFIED_MAC
import FloeDeviceSync
import FloeLocalModelCatalog
import FloeLocalModels
import FloeSkills
import FloeSync
import FloeTools
import LocalAuthentication
#endif

/// One staged file attachment prepared for the next send. The draft carries
/// a read-only security-scoped bookmark created at pick time plus verified
/// size and digest metadata; it grants no tool or permission authority.
/// The runtime verifies eligible attachments again before sending any bytes.
struct HostAgentAttachmentDraft: Hashable, Identifiable, Sendable {
    enum Kind: String, Hashable, Sendable {
        case image
        case document
    }

    let id: UUID
    let kind: Kind
    let url: URL
    let bookmark: Data
    let displayName: String
    let byteCount: Int
    let sha256: String
    let uti: String
    var createdAt = Date()

    var reference: AttachmentRef {
        AttachmentRef(id: id, kind: kind == .image ? .image : .document,
                      displayName: displayName, uti: uti, byteCount: byteCount, sha256: sha256,
                      storage: .securityScopedBookmark, urlBookmark: bookmark, createdAt: createdAt)
    }
}

struct HostAgentProvider: Codable {
    var profile: ProviderProfile
    var model: ModelProfile
    /// This record is encoded only for the app's device-bound Keychain.
    let apiKey: String
    /// Optional preset identity (`ProviderTemplateID.rawValue`) this record
    /// was created from. Records written before presets existed decode this
    /// as nil and keep working; the effective preset is still resolvable
    /// from the endpoint when needed.
    var presetID: String?
    private var runtimeAdapter: (any ProviderAdapter)?

    private enum CodingKeys: String, CodingKey { case profile, model, apiKey, presetID }

    /// The label shown in the provider list: the user-chosen name when set,
    /// otherwise the model ID (the 1.3.0 single-profile behavior).
    var displayTitle: String { profile.displayName ?? model.displayName }

    @MainActor
    init(displayName: String? = nil, endpoint: String, protocolKind: ModelProtocol, modelID: String, apiKey: String,
         supportsImages: Bool = false, supportsTools: Bool = false, presetID: String? = nil,
         limits: ModelLimits = .init(contextTokens: 32_768, maxOutputTokens: 0), allowsPlainHTTP: Bool = false,
         catalog: ProviderCatalogIndex? = HostProviderAccount.providerCatalog) throws {
        let account = try HostProviderAccount.configured(name: displayName, endpoint: endpoint, protocolKind: protocolKind,
            apiKey: apiKey, presetID: presetID, allowsPlainHTTP: allowsPlainHTTP, catalog: catalog)
        let modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        profile = account.profile
        var capabilities = ModelCapabilities.defaultTextModel(for: protocolKind).subtracting([.tools, .vision])
        if supportsImages { capabilities.insert(.vision) }
        if supportsTools { capabilities.insert(.tools) }
        model = ModelProfile(providerID: profile.id, remoteModelID: modelID, displayName: modelID,
                             limits: limits,
                             capabilities: capabilities)
        self.apiKey = account.apiKey
        self.presetID = presetID
        try validate()
    }

    mutating func setApprovalEligibility(_ enabled: Bool) {
        if enabled { model.capabilities.insert(.approval); model.useSurfaces?.insert(.approval) }
        else { model.capabilities.remove(.approval); model.useSurfaces?.remove(.approval) }
        model.explicitCapabilities = (model.explicitCapabilities ?? []).union(.approval)
    }

    mutating func applyCatalogModel(_ discovered: ModelProfile?) {
        guard let discovered, discovered.remoteModelID == model.remoteModelID else { return }
        let editable: ModelCapabilities = [.tools, .vision]
        let selected = model.capabilities.intersection(editable)
        let overrides = selected.symmetricDifference(discovered.capabilities.intersection(editable))
        let owned = (model.explicitCapabilities ?? []).union(editable)
        model.capabilities = discovered.capabilities.subtracting(owned).union(model.capabilities.intersection(owned))
        model.displayName = discovered.displayName
        if let metadata = discovered.reasoningMetadata { model.reasoningMetadata = metadata }
        if !overrides.isEmpty {
            model.explicitCapabilities = (model.explicitCapabilities ?? []).union(overrides)
        }
    }

    func validate() throws {
        try ProviderConfigurationValidation.validate(profile)
        try ProviderConfigurationValidation.validate(model)
    }

    func binding() -> FloeMacSelfProviderBinding {
        FloeMacSelfProviderBinding(provider: profile, model: model,
            adapter: runtimeAdapter ?? ProviderAdapterFactory().adapter(for: profile),
            credentials: ProviderCredentials(apiKey: apiKey.isEmpty ? nil : apiKey))
    }

    init(profile: ProviderProfile, model: ModelProfile, apiKey: String, presetID: String?,
         runtimeAdapter: (any ProviderAdapter)? = nil) {
        self.profile = profile
        self.model = model
        self.apiKey = apiKey
        self.presetID = presetID
        self.runtimeAdapter = runtimeAdapter
    }

    var canSelectAsPrimary: Bool {
        profile.isEnabled && model.isEnabled && model.isVisibleInPrimaryPicker && model.supportsChatAgentSurface
    }

}

enum HostAgentMode: String, CaseIterable {
    case agent, chat, plan, goal

    var runtimeMode: ConversationMode {
        switch self {
        case .chat, .agent: .chat
        case .plan: .plan
        case .goal: .goal
        }
    }
}

struct HostExtensionApproval: Equatable {
    let title: String
    let target: String?
    let riskLabels: Set<String>
    let changesState: Bool
}

struct HostAgentApproval: Equatable {
    let conversationID: UUID
    let runID: UUID
    let workspaceID: UUID
    let requestedAt: Date
    let toolCall: ToolCall
    let reason: String
    let path: String?
    let text: String?
    let previousText: String?
    let extensionAction: HostExtensionApproval?
    var callID: String { toolCall.id }
    var toolName: String { toolCall.toolName }
    var canAllow: Bool {
        #if FLOE_UNIFIED_MAC
        if MacNativeCommandPolicy.review(toolCall) != nil || MacTaskActionPreview(toolCall) != nil
            || MacTaskBrowserApproval.applies(to: toolCall) { return true }
        if extensionAction != nil, text != nil { return true }
        if toolName == WorkspaceOutputPublication.name,
           let args = try? JSONDecoder().decode(WorkspaceOutputPublication.Arguments.self, from: toolCall.argumentsJSON),
           let relative = try? MacAgentWorkspacePinSupport.standardizedRelativePath(args.path) {
            return relative != "." && (args.displayName.map(RunOutputFile.isValidDisplayName) ?? true)
        }
        if toolName == MacAgentWorkspaceTools.createDirectoryToolName, let path,
           let relative = try? MacAgentWorkspacePinSupport.standardizedRelativePath(path) {
            return relative != "."
        }
        #endif
        if toolName == DelegateTool.name { return text?.isEmpty == false }
        return path?.isEmpty == false && text != nil
    }

    #if FLOE_UNIFIED_MAC
    var cardRequest: PendingApproval {
        let writesFiles = MacAgentWorkspaceTools.writeToolNames.contains(toolName)
        let conversationAction = MacTaskActionPreview(toolCall)
        let riskLabels: Set<String>
        switch toolName {
        case _ where extensionAction != nil: riskLabels = extensionAction?.riskLabels ?? []
        case MacNativeShellTool.name: riskLabels = ["executesLocalCode", "writesFiles"]
        case MacDesktopControl.name: riskLabels = ["controlsGUI"]
        case _ where MacTaskBrowserApproval.applies(to: toolCall):
            riskLabels = MacTaskBrowserApproval.riskLabels(for: toolCall)
        case DelegateTool.name: riskLabels = Set(DelegateTool.riskLabels.map(\.rawValue))
        case _ where conversationAction != nil: riskLabels = conversationAction?.riskLabels ?? []
        default: riskLabels = writesFiles ? ["writesFiles"] : []
        }
        let displayReason = reason == "Human approval policy requires explicit user decision" ? "" : reason
        return PendingApproval(runID: runID, conversationID: conversationID, toolCall: toolCall,
                               reason: displayReason, riskLabels: riskLabels,
                               isSideEffecting: extensionAction?.changesState ?? conversationAction?.changesState ?? !riskLabels.isEmpty,
                               requestedAt: requestedAt, workspaceID: workspaceID)
    }
    #endif
}

#if FLOE_UNIFIED_MAC
// Request-local proof only. The actual lease must still be covered by the
// original project grant even if the conversation moves during an await.
struct MacResultFileScope: Sendable {
    let peer: String
    let projectID: UUID
    let grantID: UUID
    let bookmark: Data

    func matches(_ record: WorkspaceRecord) -> Bool {
        record.kind == .project && record.activeTarget == .local &&
            record.id == projectID && record.rootBookmark == bookmark
    }

    @MainActor
    func permits(_ scope: String, projects: [WorkspaceRecord],
                 grant: (DeviceLocalProject, String) -> DeviceTaskProject?) -> Bool {
        guard let record = projects.first(where: { $0.id == projectID }), matches(record) else { return false }
        let actual = DeviceLocalProject(id: record.id, name: String(record.name.prefix(128)), scope: scope)
        guard let allowed = grant(actual, peer) else { return false }
        return allowed.projectID == projectID && allowed.grantID == grantID && allowed.files
    }
}

enum MacTaskInspection {
    static func canView(visible: Bool?, allowPendingRegistration: Bool, running: Bool) -> Bool {
        // A manually started schedule binds its live UUID before the list reloads.
        visible ?? (allowPendingRegistration && running)
    }

    static func permitsRecovery(origin: UUID, current: UUID, inspecting: UUID?,
                                notificationPending: Bool, alwaysRetry: Bool,
                                resumesOriginal: Bool, awaitingApproval: Bool) -> Bool {
        origin == current && inspecting != current && !notificationPending
            && alwaysRetry && resumesOriginal && !awaitingApproval
    }
}

enum MacTaskBrowserApproval {
    static func applies(to call: ToolCall) -> Bool {
        guard case .local = call.scope else { return false }
        return !riskLabels(for: call).isEmpty
    }

    static func riskLabels(for call: ToolCall) -> Set<String> {
        switch call.toolName {
        case "browser.download": ["networkAccess", "writesFiles"]
        case "browser.previewWorkspace": ["readsFiles", "controlsGUI"]
        case "browser.exportFile": ["writesFiles"]
        case "browser.tab", "browser.click", "browser.type", "browser.scroll", "browser.takeover",
             "browser.clickVisualText", "browser.clickPoint": ["controlsGUI"]
        default: []
        }
    }

    static func preview(_ call: ToolCall) -> (path: String?, text: String?)? {
        guard applies(to: call) else { return nil }
        struct Download: Decodable { let path: String; let url: URL }
        if call.toolName == "browser.download",
           let download = try? JSONDecoder().decode(Download.self, from: call.argumentsJSON) {
            return (download.path, download.url.host())
        }
        struct WorkspacePath: Decodable { let path: String }
        if ["browser.previewWorkspace", "browser.exportFile"].contains(call.toolName),
           let args = try? JSONDecoder().decode(WorkspacePath.self, from: call.argumentsJSON) {
            return (String(args.path.prefix(1_024)), nil)
        }
        return (nil, call.toolName)
    }
}

private struct MacProjectApprovalContext {
    let grants: FloeMacSelfApprovalGrants
    let workspaceID: UUID
    let conversationID: UUID
    let root: URL
    let identities: [String: String]
    let primaryIsOnDevice: Bool
    let networkStatus: NetworkStatusMonitor
    let connectorBindings: [String: MacWorkbenchConnectorToolBinding]

    func policy(_ mode: TaskApprovalMode, reviewer: FloeMacSelfProviderBinding?) -> any ApprovalPolicy {
        let taskPolicy = MacTaskApprovalPolicy.make(mode: mode, reviewer: reviewer,
            primaryIsOnDevice: primaryIsOnDevice, isOffline: networkStatus.isOffline)
        let files = grants.wrapping(taskPolicy, workspaceID: workspaceID, conversationID: conversationID,
                                   workspaceRoot: root, authorizationIdentities: identities)
        let scoped = MacScopedToolGrantPolicy(base: files, grants: .shared, session: .shared,
            workspaceID: workspaceID, conversationID: conversationID,
            bindings: connectorBindings, askModeOnly: mode == .ask)
        return MacMemoryApprovalPolicy(base: MacNativeCommandPolicy(mode: mode, base: scoped))
    }
}

struct HostAgentToolActivity: Identifiable, Equatable {
    let id: String
    let toolName: String
    var state: String
    var summary: String?
    var outputPath: String?
    var outputWorkspaceID: UUID?
    var mediaArtifacts: [ToolArtifactReference] = []

    mutating func applyMediaReceipt(_ values: [String: String], conversationID: UUID, workspaceID: UUID?) {
        mediaArtifacts = []
        guard values["tool"] == toolName, values["id"] == id, values["status"] == "ok",
              values["dispatched"] == "true", values["outcomeUnknown"] != "true",
              let owner = values["workspaceID"].flatMap(UUID.init(uuidString:)), owner == workspaceID,
              let json = values["artifactRefsJSON"], json.utf8.count <= 65_536 else { return }
        let folder: String
        let mimePrefix: String
        switch toolName {
        case MacTaskImageGenerateTool.name:
            folder = "GeneratedImages/" + conversationID.uuidString + "/"
            mimePrefix = "image/"
        case "video.generate", "video.status", "video.cancel":
            folder = MacTaskVideoOwner.directoryName(conversationID) + "/"
            mimePrefix = "video/"
        default: return
        }
        guard let references = try? JSONDecoder().decode([ToolArtifactReference].self, from: Data(json.utf8)) else { return }
        var seenPaths = Set<String>()
        var seenIDs = Set<UUID>()
        for ref in references where ref.byteCount > 0 && ref.mimeType.hasPrefix(mimePrefix)
            && ref.relativePath.hasPrefix(folder) && MacAgentWorkspaceTools.canRememberFile(ref.relativePath)
            && ref.sha256.utf8.count == 64 && ref.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            guard !seenIDs.contains(ref.id), seenPaths.insert(ref.relativePath).inserted else { continue }
            seenIDs.insert(ref.id)
            mediaArtifacts.append(ref)
        }
        if !mediaArtifacts.isEmpty { outputWorkspaceID = owner }
    }
}
#endif

@MainActor
final class HostAgentWorkspace: ObservableObject {
    typealias ReleaseWork = @MainActor () -> Void
    typealias AdmitWork = @MainActor () throws -> ReleaseWork

    fileprivate struct StreamContent: Equatable {
        var answer = ""
        var reasoning = ""
    }

    // A run's text changes much more often than its lifecycle. The transcript
    // observes this reference without invalidating the workbench on each chunk.
    @Observable
    fileprivate final class LiveStream {
        // Only insertion/removal of live rows changes timeline structure.
        // Keep token-level observation inside the corresponding row.
        private(set) var hasAnswer = false
        private(set) var hasReasoning = false
        var content = StreamContent() {
            didSet {
                if oldValue.answer.isEmpty != content.answer.isEmpty { hasAnswer = !content.answer.isEmpty }
                if oldValue.reasoning.isEmpty != content.reasoning.isEmpty { hasReasoning = !content.reasoning.isEmpty }
            }
        }
    }

    private struct LiveRun {
        let prompt: String?
        let mode: HostAgentMode
        let startedAt = Date()
        var handle: FloeMacSelfSessionHandle?
        var phase: FloeMacSelfSessionPhase?
        let stream = LiveStream()
        var reconnectAttempt: Int?
        var awaitingModel = false
        var waitingForQuestion = false
        var reviewingCalls = Set<String>()
        var approvalToken = UUID()
        var remoteOperations: Set<UUID> = []
        var approval: HostAgentApproval? {
            didSet { if oldValue != approval { approvalToken = UUID() } }
        }
        /// Live question card projected from the durable question center.
        var question: HostAgentQuestion?
        var stopping = false
        var resolvingApproval = false
        var steering = false
        var lastSteer: String?
        var modelID: UUID?
        #if FLOE_UNIFIED_MAC
        var approvalContext: MacProjectApprovalContext?
        var extensionApprovals: [String: HostExtensionApproval] = [:]
        var approvalMode: TaskApprovalMode = .ask
        var usesDefaultApproval = false
        var notificationPolicy: TaskNotificationPolicy = .stages
        #endif
    }

    @Published private(set) var isReady = false
    @Published private(set) var isPreparing = false
    @Published private(set) var isTerminating = false
    @Published private var liveRuns: [UUID: LiveRun] = [:]
    #if FLOE_UNIFIED_MAC
    private var questionEdits: [UserQuestionAnswerTarget: MacQuestionDraftEdit] = [:]
    // Unchecked Other is editor text only, never part of the saved or submitted answer.
    private(set) var inactiveQuestionText: [UserQuestionAnswerTarget: String] = [:]
    private var remoteRevision: UInt64 = 0
    private struct RemoteTerminal {
        let receipt: FloeMacSelfTerminalReceipt
        let startedAt: Date
        let finishedAt: Date
        var projection: DeviceRemoteTerminalReceipt {
            .init(runID: receipt.runID, conversationID: receipt.conversationID,
                  outcome: .init(rawValue: receipt.outcome.rawValue) ?? .unknown,
                  confirmed: receipt.confirmed, finishedAt: finishedAt)
        }
    }
    let webUI = MacWebUI()
    #if FLOE_MAC_HOST_SMOKE
    private var smokeDeviceToolNames = Set<String>()
    #endif
    private var attentionHost: DeviceTaskHost?
    private var attentionLookup = UUID()
    private var attentionMembership = UUID()
    @Published private var attentionQuestions = UUID()
    private var attentionVisibleIDs = Set<UUID>()
    @Published private var attentionSnapshot: [UUID: DeviceAttention] = [:]
    private var remoteTerminals: [UUID: RemoteTerminal] = [:]
    #endif
    #if !FLOE_UNIFIED_MAC
    private var newDraftRunID: UUID?
    #else
    private var voiceTurns: [UUID: UUID] = [:]
    #endif
    private var liveSnapshotVersions: [UUID: Int] = [:]

    private var visibleTaskID: UUID? {
        #if FLOE_UNIFIED_MAC
        selectedID ?? cachedDraftTaskID
        #else
        selectedID ?? newDraftRunID
        #endif
    }

    private var visibleRun: LiveRun? {
        guard let id = visibleTaskID else { return nil }
        return liveRuns[id]
    }

    private var activeRun: FloeMacSelfSessionHandle? { visibleRun?.handle }
    var isSending: Bool { visibleRun != nil }
    var isStopping: Bool { visibleRun?.stopping == true }
    var activeRunCount: Int { liveRuns.count }
    var pendingApproval: HostAgentApproval? { visibleRun?.approval }
    /// The question card for the visible task: the live run projection while a
    /// run is parked, otherwise the durable card restored for a reopened task.
    var pendingQuestion: HostAgentQuestion? {
        if let visibleRun { return visibleRun.question }
        return selectedID.flatMap { restoredQuestions[$0] }
    }
    var isResolvingApproval: Bool { visibleRun?.resolvingApproval == true }
    var runPhase: FloeMacSelfSessionPhase? { visibleRun?.phase }
    var hasLiveAnswer: Bool { visibleRun?.stream.hasAnswer == true }
    var hasLiveReasoning: Bool { visibleRun?.stream.hasReasoning == true }
    var liveReasoning: String { visibleRun?.stream.content.reasoning ?? "" }
    var awaitingModel: Bool { visibleRun?.awaitingModel == true }
    var reconnectAttempt: Int? { visibleRun?.reconnectAttempt }
    var isReviewingApproval: Bool { visibleRun?.reviewingCalls.isEmpty == false }
    var streamedText: String { visibleRun?.stream.content.answer ?? "" }
    var pendingPrompt: String? {
        guard let run = visibleRun else { return nil }
        if let id = run.handle?.identity.userMessageID, messages.contains(where: { $0.id == id }) { return nil }
        return run.prompt
    }

    var backgroundTaskIDs: [UUID] {
        liveRuns.filter { $0.key != visibleTaskID }
            .sorted { $0.value.startedAt < $1.value.startedAt }
            .map(\.key)
    }

    // MARK: - Owned background project subagents (host-facing surface)

    /// Active and completed children of the presented task (durable read).
    var presentedChildSubagents: [HostChildSubagentSnapshot] { childSubagents.presentedChildren }

    /// Durable children of any task, bound or not — the history surface.
    func childSubagents(of taskID: UUID) async -> [HostChildSubagentSnapshot] {
        await childSubagents.children(of: taskID)
    }

    /// Cancels exactly one background child of one bound parent run; the
    /// child settles durably as terminal `.cancelled`.
    @discardableResult
    func cancelChildSubagent(runID: UUID, conversationID: UUID, childID: UUID) async -> Bool {
        await childSubagents.cancelChild(runID: runID, conversationID: conversationID, childID: childID)
    }

    func isTaskRunning(_ id: UUID) -> Bool { liveRuns[id] != nil }
    func hasPendingApproval(in id: UUID) -> Bool { liveRuns[id]?.approval != nil }
    func isWaitingForAnswer(in id: UUID) -> Bool { liveRuns[id]?.waitingForQuestion == true }
    #if FLOE_UNIFIED_MAC
    enum WindowAction {
        case newTask, findTask, findTaskTitles, stopTask, toggleFiles
        case openSpace(MacSpacePage)
    }
    struct WindowCommand {
        let id = UUID()
        let action: WindowAction
    }
    @Published var windowCommand: WindowCommand?
    @Published var isSettingsPresented = false
    @Published var windowShowsTask = false
    // Selection requests have a single consumer. Do not invalidate every pane
    // for both setting and clearing the transient notification.
    let taskNavigationRequests = CurrentValueSubject<UUID?, Never>(nil)
    var notificationTaskID: UUID? {
        get { taskNavigationRequests.value }
        set { taskNavigationRequests.send(newValue) }
    }
    let recentTranscripts = MacThreadTranscript.RecentProjections()
    private var navigation: Task<Void, Never>?
    // Scope inspection to this selection, including a late bootstrap callback.
    // A normal reselection gets a new identity. Manual continuation is unchanged.
    private var scheduleInspectionSelection: UUID?
    // The only optimistic UI during a switch is the live answer owned by
    // this exact task. History, permissions and tools always rebind normally.
    func canShowLiveTail(for id: UUID) -> Bool {
        guard selectedID == id, isLoadingHistory, readingPosition(in: id) == nil,
              let live = liveRuns[id], live.handle?.identity.conversationID == id,
              live.stream.hasAnswer, !live.stopping, live.approval == nil,
              live.question == nil, !live.waitingForQuestion else { return false }
        return true
    }
    func navigate(to id: UUID, recoverSafePoint: Bool = true) {
        guard isReady, !isTerminating, !isAcceptingPlan else { return }
        guard selectedID != id else {
            if !recoverSafePoint { scheduleInspectionSelection = historySelection }
            return
        }
        guard let runtime, let release = admit() else { return }
        #if FLOE_MAC_HOST_SMOKE
        traceNavigation(true)
        #endif
        navigation?.cancel()
        if !stagedAttachments.isEmpty { clearStagedAttachments() }
        let selection = resetTaskSelection(to: id)
        if !recoverSafePoint { scheduleInspectionSelection = selection }
        let open: @MainActor @Sendable () async -> Void = { [weak self] in
            defer { release() }
            guard let self, historySelection == selection, !Task.isCancelled else { return }
            await finishSelection(id, selection: selection, runtime: runtime)
        }
        // Start the independent reads before SwiftUI lays out the selection
        // transition. The stores perform their work off the UI actor.
        if #available(macOS 26.0, *) {
            navigation = Task.immediate(priority: .userInitiated) { @MainActor in await open() }
        } else {
            navigation = Task(priority: .userInitiated) { @MainActor in await open() }
        }
    }
    var endTaskTerminal: ((UUID) async -> Bool)?
    var draftSelectionID: UUID { historySelection }
    private(set) var previewSelection: UUID?

    func revealLoadingTranscript(selection: UUID) {
        guard isLoadingHistory, selection == historySelection else { return }
        objectWillChange.send()
        previewSelection = selection
    }
    #if FLOE_MAC_HOST_SMOKE
    var smokeNavigationTrace: [[Double]] = []
    private var smokeStart: ContinuousClock.Instant?
    private func traceNavigation(_ start: Bool = false) {
        guard CommandLine.arguments.contains("--workbench-performance-only") else { return }
        if start {
            smokeStart = .now
            smokeNavigationTrace.append([])
        }
        guard let smokeStart, !smokeNavigationTrace.isEmpty else { return }
        let t = smokeStart.duration(to: .now).components
        smokeNavigationTrace[smokeNavigationTrace.count - 1].append(Double(t.seconds) + Double(t.attoseconds) / 1e18)
    }
    var smokeOwnerAuthentication: (() -> Bool)?
    var smokeAuxiliaryModelsMounted = false
    var smokeTaskSearchMounted = false
    var smokeTaskFindInvocations = 0
    var smokeConversationSearchMounted = false
    var smokeApprovalFrames: [Bool: CGRect] = [:]
    var smokeRunningModeFrame: CGRect?
    var smokePendingInputsFrame: CGRect?
    var smokeComposerSurfaceFrame: CGRect?
    var smokeStopFrame: CGRect?
    var smokePromptFrame: CGRect?
    var smokeSteerFrame: CGRect?
    var smokeModeFrame: CGRect?
    var smokeReasoningFrame: CGRect?
    var smokeComposerModelFrame: CGRect?
    var smokeClosePlanFrame: CGRect?
    var smokeReopenPlanFrame: CGRect?
    var smokePlanExecuteFrame: CGRect?
    var smokeProjectNewTaskFrames: [UUID: CGRect] = [:]
    var smokeProjectNameFrames: [UUID: CGRect] = [:]
    var smokeSpacePage: MacSpacePage?
    var smokeCreativeMounted = false
    var smokeMediaAddFrame: CGRect?
    var smokeMediaSettingsRole: String?
    var smokeCreativeFrame: CGRect?
    var smokeSpaceFrame: CGRect?
    var smokeSpacePickerFrame: CGRect?
    var smokeInspectorShown = false
    var smokeTaskPermissionsFrame: CGRect?
    var smokeFilesTakeDetail = false
    #endif
    @Published var allowsWorkspaceWrites: Bool { didSet { preferences.set(allowsWorkspaceWrites, forKey: "floe.mac.workspace.allowWrites") } }
    @Published var verifyAgentAnswers: Bool { didSet { preferences.set(verifyAgentAnswers, forKey: "floe.mac.agent.verifyAnswers") } }
    @Published var defaultMode: HostAgentMode { didSet { preferences.set(defaultMode.rawValue, forKey: "floe.mac.agent.defaultMode") } }
    @Published var computerUseBackend: MacComputerUseBackend {
        didSet { preferences.set(computerUseBackend.rawValue, forKey: Self.computerUseBackendKey) }
    }
    @Published private(set) var defaultApprovalMode: TaskApprovalMode
    @Published private(set) var approvalModelID: UUID?
    @Published private(set) var selectedTaskPolicy: TaskPolicy?
    @Published private var draftApprovalMode: TaskApprovalMode?
    @Published private(set) var savingApprovalMode = false
    @Published private(set) var approvalSettingsError: String?
    private static let defaultApprovalKey = "floe.mac.agent.defaultApprovalMode"
    private static let reviewerKey = "floe.mac.agent.approvalModelID"
    private static let computerUseBackendKey = "floe.mac.agent.computerUseBackend"

    var taskApprovalMode: TaskApprovalMode {
        selectedID == nil ? draftApprovalMode ?? defaultApprovalMode
            : selectedTaskPolicy?.effectiveApprovalMode(defaultMode: defaultApprovalMode) ?? .ask
    }

    let taskSchedules = MacTaskScheduleCenter()
    let voiceSession = MacVoiceSession()
    var voiceLocale: Locale {
        preferences.string(forKey: VoiceRecognitionLanguage.defaultsKey)
            .flatMap(VoiceRecognitionLanguage.init(rawValue:))?.locale ?? .current
    }
    var taskNotifications: MacTaskNotifications?
    private var attemptedSafeRecovery = Set<UUID>()

    private var reviewer: FloeMacSelfProviderBinding? {
        providers.first { $0.model.id == approvalModelID && $0.profile.isEnabled && $0.model.isEnabled && $0.model.supportsApprovalSurface }?.binding()
    }

    func approvalGrantStore() async throws -> FloeMacSelfApprovalGrants {
        guard isReady, let runtime else { throw CocoaError(.fileReadUnknown) }
        return try await runtime.approvalGrantStore()
    }

    func setApprovalModelID(_ id: UUID?) {
        guard !savingApprovalMode, id != approvalModelID, !isTerminating,
              id == nil || providers.contains(where: {
                  $0.model.id == id && $0.profile.isEnabled && $0.model.isEnabled && $0.model.supportsApprovalSurface
              }) else { return }
        approvalModelID = id
        preferences.set(id?.uuidString, forKey: Self.reviewerKey)
        #if FLOE_UNIFIED_MAC
        markPreferenceModified("approvalModelID")
        #endif
        refreshAutomaticReviewers()
    }

    private func refreshAutomaticReviewers() {
        let handles = liveRuns.values.compactMap { run -> (FloeMacSelfSessionHandle, MacProjectApprovalContext)? in
            guard run.approvalMode == .automatic, !run.stopping, let handle = run.handle,
                  let context = run.approvalContext else { return nil }
            return (handle, context)
        }
        guard !handles.isEmpty, !savingApprovalMode, let release = admit() else { return }
        let selected = reviewer
        savingApprovalMode = true
        Task {
            defer { savingApprovalMode = false; release() }
            for (handle, context) in handles where liveRuns[context.conversationID]?.handle?.identity == handle.identity {
                _ = await handle.updateApprovalPolicy(context.policy(.automatic, reviewer: selected))
                await updateLiveRun(handle)
            }
        }
    }

    private func authorizeFullAccess() async throws -> Bool {
        #if FLOE_MAC_HOST_SMOKE
        if vault == nil, let smokeOwnerAuthentication { return smokeOwnerAuthentication() }
        #endif
        return try await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
            localizedReason: String(localized: "mac.permissions.authenticate"))
    }

    @discardableResult
    func setApprovalMode(_ mode: TaskApprovalMode, asDefault: Bool) async -> Bool {
        if !asDefault, selectedID != nil {
            return await editSelectedTaskPolicy(.approval(mode))
        }
        guard isReady, !isTerminating, !savingApprovalMode,
              !asDefault || !liveRuns.values.contains(where: { $0.handle == nil && $0.phase == nil }),
              let release = admit() else { return false }
        let selection = historySelection
        approvalSettingsError = nil
        guard asDefault || (!isLoadingHistory && (!isSending || activeRun != nil)) else { release(); return false }
        if mode == (asDefault ? defaultApprovalMode : taskApprovalMode) { release(); return true }
        savingApprovalMode = true
        defer { savingApprovalMode = false; release() }
        do {
            if mode == .fullAccess {
                guard try await authorizeFullAccess() else { return false }
            }
            guard !isTerminating, asDefault || (selection == historySelection && selectedID == nil) else { return false }
            if asDefault {
                defaultApprovalMode = mode
                preferences.set(mode.rawValue, forKey: Self.defaultApprovalKey)
                let inheriting = liveRuns.compactMap { $0.value.usesDefaultApproval ? $0.key : nil }
                for id in inheriting { await refreshApproval(for: id, mode: mode) }
            } else { draftApprovalMode = mode }
            return true
        } catch {
            if let auth = error as? LAError, [.userCancel, .appCancel, .systemCancel].contains(auth.code) { return false }
            let message = (error as? LAError)?.localizedDescription ?? String(localized: "mac.permissions.saveFailed")
            if asDefault { approvalSettingsError = message }
            if selection == historySelection { notice = message }
            return false
        }
    }

    @discardableResult
    func editSelectedTaskPolicy(_ setting: TaskPolicySetting) async -> Bool {
        guard isReady, !isTerminating, !savingApprovalMode, !isLoadingHistory,
              !isSending || activeRun != nil, let id = selectedID, selectedTaskPolicy != nil,
              let runtime, let release = admit() else { return false }
        let selection = historySelection
        savingApprovalMode = true
        defer { savingApprovalMode = false; release() }
        do {
            if case .approval(let mode) = setting, (mode ?? defaultApprovalMode) == .fullAccess,
               !(try await authorizeFullAccess()) { return false }
            guard !isTerminating, selection == historySelection, selectedID == id else { return false }
            let policy = try await runtime.updateTaskPolicy(setting, conversationID: id)
            if selection == historySelection { selectedTaskPolicy = policy }
            liveRuns[id]?.notificationPolicy = policy.notificationPolicy
            if case .approval = setting {
                liveRuns[id]?.usesDefaultApproval = policy.approvalMode == nil
                await refreshApproval(for: id, mode: policy.effectiveApprovalMode(defaultMode: defaultApprovalMode))
            }
            return true
        } catch {
            if let auth = error as? LAError, [.userCancel, .appCancel, .systemCancel].contains(auth.code) { return false }
            if selection == historySelection { notice = String(localized: "mac.permissions.saveFailed") }
            return false
        }
    }

    private func refreshApproval(for id: UUID, mode: TaskApprovalMode) async {
        liveRuns[id]?.approvalMode = mode
        guard let handle = liveRuns[id]?.handle, let context = liveRuns[id]?.approvalContext else { return }
        _ = await handle.updateApprovalPolicy(context.policy(mode, reviewer: reviewer))
        await updateLiveRun(handle)
    }

    @Published private(set) var chatReasoning: ChatReasoningPreference = .fast
    @Published private(set) var savingChatReasoning = false

    func changeChatReasoning(_ value: ChatReasoningPreference) async {
        guard !isSending, !isTerminating, !isLoadingHistory, !savingChatReasoning, let runtime else { return }
        guard let id = selectedID else { chatReasoning = value; return }
        guard let release = admit() else { return }
        let selection = historySelection
        savingChatReasoning = true
        defer { savingChatReasoning = false; release() }
        do {
            try await runtime.setChatReasoning(value, conversationID: id)
            if selection == historySelection { chatReasoning = value }
        } catch {
            if selection == historySelection { notice = String(localized: "mac.reasoning.saveFailed") }
        }
    }

    func changeModelEffort(_ value: ModelReasoningEffort, modelID: UUID) {
        _ = updateProviderStore { store in
            let (i, j) = try store.indices(for: modelID)
            store.accounts[i].models[j].reasoningEffort = value == .automatic ? nil : value
        }
    }

    #if FLOE_UNIFIED_MAC
    var modelCapabilityUpdates: [ProviderCatalogCapabilityProposal] {
        capabilityUpdates(in: accounts)
    }

    private func capabilityUpdates(in accounts: [HostProviderAccount]) -> [ProviderCatalogCapabilityProposal] {
        let profiles = accounts.map { account in
            var profile = account.profile
            profile.presetID = profile.presetID ?? account.presetID
            return profile
        }
        return ProviderCatalogCapabilityMigration.proposals(
            providers: profiles,
            modelsByProvider: Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.models) }),
            catalog: modelProviderCatalog
        )
    }

    func applyModelCapabilityUpdates(_ reviewed: [ProviderCatalogCapabilityProposal]) -> Bool {
        guard !reviewed.isEmpty else { return false }
        return updateProviderStore { store in
            // Compare against the current stored rows and catalog within
            // the same serialized write. Commit the reviewed batch together.
            let current = Dictionary(uniqueKeysWithValues: capabilityUpdates(in: store.accounts).map { ($0.id, $0) })
            for proposal in reviewed {
                let (account, model) = try store.indices(for: proposal.modelID)
                let saved = store.accounts[account].models[model]
                guard current[proposal.id] == proposal,
                      ProviderCatalogCapabilityMigration.matches(proposal, current: saved) else {
                    throw FloeError.validationFailed("Model capability review expired")
                }
                store.accounts[account].models[model] = ProviderCatalogCapabilityMigration.applying(proposal, to: saved)
            }
        }
    }

    #if FLOE_MAC_HOST_SMOKE
    func smokeStoredModel(id: UUID) -> ModelProfile? {
        (try? loadProviderStore())?.providers.first(where: { $0.model.id == id })?.model
    }
    #endif
    #endif

    @Published private var draftMode: HostAgentMode?
    @Published var goalBuilderRequest: UUID?
    @Published private var taskModes: [String: String] = [:]
    private static let taskModesKey = "floe.mac.agent.taskModes"

    var composerMode: HostAgentMode {
        get {
            if let visibleRun {
                return visibleRun.mode == .goal && visibleRun.handle != nil ? .agent : visibleRun.mode
            }
            guard let id = selectedID else { return draftMode ?? defaultMode }
            if let raw = taskModes[id.uuidString], let mode = HostAgentMode(rawValue: raw) { return mode }
            if goal?.status.isTerminal == false { return .goal }
            if plan?.status == .accepted { return .agent }
            if plan != nil { return .plan }
            return defaultMode
        }
        set {
            guard !isSending else { return }
            if let id = selectedID { saveTaskMode(newValue, for: id) }
            else { draftMode = newValue }
        }
    }

    private func saveTaskMode(_ mode: HostAgentMode?, for id: UUID) {
        taskModes[id.uuidString] = mode?.rawValue
        preferences.set(taskModes, forKey: Self.taskModesKey)
    }
    weak var taskImages: MacImageGeneration?
    weak var taskVideos: MacVideoGeneration?
    var makeTaskBrowserTools: ((UUID, URL) -> [AnyAgentTool])?
    var workbenchSkills: MacWorkbenchSkillsService?
    var workbenchConnectors: MacWorkbenchConnectorsService?
    var deviceHistorySync: DeviceHistorySyncCenter?
    var deviceAttachmentFiles: HostAgentDatabase.DeviceAttachmentFiles?
    var endTaskBrowserRun: ((UUID) -> Void)?
    let webSearch: MacSearchSettings
    private let networkStatus = NetworkStatusMonitor()
    @Published private(set) var auxiliaryPreferences: ModelSelectionPreferences
    @Published var auxiliaryVisionReasoning: Bool {
        didSet { preferences.set(auxiliaryVisionReasoning, forKey: Self.visionReasoningKey) }
    }
    /// Set once legacy media defaults are migrated, cloud preferences arrive,
    /// or the user edits image routing. Prevents automatic first-model fill
    /// from overwriting an explicit "Not configured" choice.
    private(set) var imageRoutingInitialized = false
    /// Called on the main actor after `auxiliaryPreferences` changes so the
    /// image workbench can align its default generation route.
    var onImageRoutingChanged: (@MainActor () -> Void)?
    private var modifiedPreferenceFields = Set<String>()
    private static let auxiliaryPreferencesKey = "floe.mac.agent.auxiliaryModels.v1"
    private static let visionReasoningKey = "floe.mac.agent.auxiliaryVisionReasoning"
    private static let imageRoutingInitializedKey = "floe.mac.agent.auxiliaryModels.imageRoutingInitialized.v1"
    private static let modifiedPreferenceFieldsKey = "floe.mac.sync.modifiedPreferenceFields.v1"
    private static let imageModeFields: Set<String> = [
        "auxiliaryImageMode", "sharedImageModelID", "imageGenerationModelID", "imageEditingModelID"
    ]
    private static let cloudOwnedPreferenceFields: Set<String> = [
        "defaultAgentModelID", "generalAuxiliaryLLMModelID", "visionModelID", "approvalModelID",
        "autonomousImageRouting", "auxiliaryImageMode", "sharedImageModelID",
        "imageGenerationModelID", "imageEditingModelID", "defaultVideoModelID"
    ]
    private var namingTasks: [UUID: Task<Void, Never>] = [:]

    func updateProviderOptions(providerID: UUID, modelID: UUID, enabled: Bool, compatibility: Bool,
                               headers: [String: String], displayName: String, hidden: Bool, omitReasoning: Bool) -> Bool {
        updateProviderStore { store in
            let (i, j) = try store.indices(for: modelID)
            guard store.accounts[i].id == providerID else { throw ProviderStoreError.missingRecord }
            store.accounts[i].profile.isEnabled = enabled
            store.accounts[i].profile.toolNameCompatibility = compatibility
            store.accounts[i].profile.nonSecretHeaders = headers
            store.accounts[i].models[j].displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            store.accounts[i].models[j].isHiddenFromPrimaryPicker = hidden
            store.accounts[i].models[j].omitReasoningParameters = omitReasoning
        }
    }

    func auxiliaryCandidates(_ role: MacAuxiliaryRole) -> [HostAgentProvider] {
        switch role {
        case .text, .vision:
            providers.filter { $0.profile.isEnabled && $0.model.isEnabled && role.accepts($0.model) }
        case .sharedImage:
            providers.filter {
                supportsImageOperation(.generate, provider: $0.profile, model: $0.model)
                    && supportsImageOperation(.edit, provider: $0.profile, model: $0.model)
            }
        case .imageGeneration:
            imageCandidates(for: .generate)
        case .imageEditing:
            imageCandidates(for: .edit)
        }
    }

    /// Same capability + adapter + billing-contract eligibility rule the
    /// runtime route builder uses, so a picker never offers a dead route.
    func supportsImageOperation(_ operation: RemoteImageOperation, provider: ProviderProfile, model: ModelProfile) -> Bool {
        guard provider.isEnabled, model.isEnabled, model.providerID == provider.id,
              model.supportsImageGenerationSurface,
              model.capabilities.contains(operation == .generate ? .imageGeneration : .imageEditing),
              ProviderConfigurationValidation.issues(for: provider).isEmpty,
              ProviderConfigurationValidation.issues(for: model).isEmpty,
              let adapter = ImageProviderAdapterFactory().adapter(for: provider),
              adapter.supports(operation, for: provider),
              ImageGenerationPresetResolver.isEligible(provider: provider, model: model, operation: operation)
        else { return false }
        return true
    }

    func imageCandidates(for operation: RemoteImageOperation) -> [HostAgentProvider] {
        providers.filter { supportsImageOperation(operation, provider: $0.profile, model: $0.model) }
    }

    func preferredImageModelID(for operation: RemoteImageOperation) -> UUID? {
        switch auxiliaryPreferences.auxiliaryImageMode {
        case .shared: auxiliaryPreferences.sharedImageModelID
        case .separate:
            operation == .generate ? auxiliaryPreferences.imageGenerationModelID : auxiliaryPreferences.imageEditingModelID
        }
    }

    /// Returns the configured route only when it is currently usable for
    /// `operation`; a missing or incompatible selection is never substituted.
    func selectedImageModel(for operation: RemoteImageOperation) -> HostAgentProvider? {
        guard let id = preferredImageModelID(for: operation),
              let record = providers.first(where: { $0.model.id == id }),
              supportsImageOperation(operation, provider: record.profile, model: record.model) else { return nil }
        return record
    }

    func setAuxiliaryModel(_ id: UUID?, for role: MacAuxiliaryRole) {
        guard id == nil || auxiliaryCandidates(role).contains(where: { $0.model.id == id }) else { return }
        var next = auxiliaryPreferences
        setAuxiliarySelection(id, for: role, in: &next)
        if role.isImage { markImageRoutingInitialized() }
        markPreferenceModified(role.preferenceField)
        saveAuxiliaryPreferences(next)
    }

    func setAuxiliaryImageMode(_ mode: AuxiliaryImageMode) {
        var next = auxiliaryPreferences
        let modelsByID = Dictionary(providers.map { ($0.model.id, $0.model) }, uniquingKeysWith: { first, _ in first })
        next.switchAuxiliaryMode(to: mode) { id in modelsByID[id]?.capabilities }
        guard next != auxiliaryPreferences else { return }
        markImageRoutingInitialized()
        for field in Self.imageModeFields { markPreferenceModified(field) }
        saveAuxiliaryPreferences(next)
    }

    func setAutonomousImageRouting(_ enabled: Bool) {
        var next = auxiliaryPreferences
        next.autonomousImageRouting = enabled
        markImageRoutingInitialized()
        markPreferenceModified("autonomousImageRouting")
        saveAuxiliaryPreferences(next)
    }

    /// Called when the user explicitly picks a default image model in the
    /// provider/media settings so both settings surfaces stay aligned.
    func adoptImageProviderSelection(_ selection: MacMediaProviderSelection) {
        guard let record = providers.first(where: {
            $0.profile.id == selection.accountID && $0.model.id == selection.modelID
        }) else { return }
        let canGenerate = supportsImageOperation(.generate, provider: record.profile, model: record.model)
        let canEdit = supportsImageOperation(.edit, provider: record.profile, model: record.model)
        guard canGenerate || canEdit else { return }
        var next = auxiliaryPreferences
        var touched: Set<String> = []
        switch next.auxiliaryImageMode {
        case .shared:
            if canGenerate && canEdit, next.sharedImageModelID != record.model.id {
                next.sharedImageModelID = record.model.id
                touched.insert("sharedImageModelID")
            } else if !(canGenerate && canEdit) {
                next.switchAuxiliaryMode(to: .separate) { _ in nil }
                next.imageGenerationModelID = canGenerate ? record.model.id : nil
                next.imageEditingModelID = canEdit ? record.model.id : nil
                touched.formUnion(Self.imageModeFields)
            }
        case .separate:
            if canGenerate, next.imageGenerationModelID != record.model.id {
                next.imageGenerationModelID = record.model.id
                touched.insert("imageGenerationModelID")
            }
            if canEdit, next.imageEditingModelID != record.model.id {
                next.imageEditingModelID = record.model.id
                touched.insert("imageEditingModelID")
            }
        }
        markImageRoutingInitialized()
        for field in touched { markPreferenceModified(field) }
        saveAuxiliaryPreferences(next)
    }

    /// One-time migration of the pre-build67 workbench defaults
    /// (`floe.mac.media.default.image` / `.video`) into the shared iPad
    /// `ModelSelectionPreferences`. Also fills the first usable image default
    /// on a fresh install without ever overwriting an existing choice.
    func migrateLegacyImageRoutingIfNeeded() {
        guard !imageRoutingInitialized, !isTerminating else { return }
        let legacyImage = MacMediaProviderSelection.load(from: preferences, role: .image)
        let legacyVideo = MacMediaProviderSelection.load(from: preferences, role: .video)
        guard legacyImage != nil || legacyVideo != nil else { return }
        var next = auxiliaryPreferences
        if next.defaultVideoModelID == nil, let id = legacyVideo?.modelID,
           providers.contains(where: { $0.model.id == id && $0.profile.isEnabled && $0.model.isEnabled && $0.model.supportsVideoGenerationSurface }) {
            next.defaultVideoModelID = id
            markPreferenceModified("defaultVideoModelID")
        }
        if let legacyImage,
           let record = providers.first(where: { $0.model.id == legacyImage.modelID && $0.profile.id == legacyImage.accountID }) {
            let canGenerate = supportsImageOperation(.generate, provider: record.profile, model: record.model)
            let canEdit = supportsImageOperation(.edit, provider: record.profile, model: record.model)
            switch next.auxiliaryImageMode {
            case .shared where next.sharedImageModelID == nil:
                if canGenerate && canEdit {
                    next.sharedImageModelID = record.model.id
                    markPreferenceModified("sharedImageModelID")
                } else if canGenerate || canEdit {
                    next.auxiliaryImageMode = .separate
                    next.imageGenerationModelID = canGenerate ? record.model.id : nil
                    next.imageEditingModelID = canEdit ? record.model.id : nil
                    for field in Self.imageModeFields { markPreferenceModified(field) }
                }
            case .separate:
                if next.imageGenerationModelID == nil, canGenerate {
                    next.imageGenerationModelID = record.model.id
                    markPreferenceModified("imageGenerationModelID")
                }
                if next.imageEditingModelID == nil, canEdit {
                    next.imageEditingModelID = record.model.id
                    markPreferenceModified("imageEditingModelID")
                }
            default: break
            }
        }
        markImageRoutingInitialized()
        saveAuxiliaryPreferences(next)
    }

    private func setAuxiliarySelection(_ id: UUID?, for role: MacAuxiliaryRole, in preferences: inout ModelSelectionPreferences) {
        switch role {
        case .text: preferences.generalAuxiliaryLLMModelID = id
        case .vision: preferences.visionModelID = id
        case .sharedImage: preferences.sharedImageModelID = id
        case .imageGeneration: preferences.imageGenerationModelID = id
        case .imageEditing: preferences.imageEditingModelID = id
        }
    }

    private func markImageRoutingInitialized() {
        guard !imageRoutingInitialized else { return }
        imageRoutingInitialized = true
        preferences.set(true, forKey: Self.imageRoutingInitializedKey)
    }

    private func markPreferenceModified(_ field: String) {
        guard modifiedPreferenceFields.insert(field).inserted else { return }
        preferences.set(modifiedPreferenceFields.sorted(), forKey: Self.modifiedPreferenceFieldsKey)
    }

    private func saveAuxiliaryPreferences(_ value: ModelSelectionPreferences) {
        var next = value
        guard next != auxiliaryPreferences else { return }
        next.updatedAt = Date()
        next.syncRevision += 1
        guard let data = try? JSONEncoder().encode(next) else { return }
        preferences.set(data, forKey: Self.auxiliaryPreferencesKey)
        auxiliaryPreferences = next
        onImageRoutingChanged?()
    }

    /// Clears only selections that are present in the current catalog and
    /// positively known to be incompatible (plus known-incompatible approval
    /// routes). Temporarily missing synced models are preserved so a later
    /// provider import or catalog refresh can resolve them.
    func reconcileAuxiliaryModels() {
        let modelsByID = Dictionary(providers.map { ($0.model.id, $0.model) }, uniquingKeysWith: { first, _ in first })
        var next = auxiliaryPreferences
        next.clearKnownIncompatibleApprovalModels(modelsByID: modelsByID)
        for role in MacAuxiliaryRole.allCases {
            guard let id = role.selection(in: next), let model = modelsByID[id], !role.accepts(model) else { continue }
            setAuxiliarySelection(nil, for: role, in: &next)
        }
        saveAuxiliaryPreferences(next)
        if let approvalModelID, let model = modelsByID[approvalModelID], !model.supportsApprovalSurface {
            self.approvalModelID = nil
            preferences.removeObject(forKey: Self.reviewerKey)
        }
    }

    /// Explicit local deletion removes routes bound to the deleted models;
    /// disabling or temporarily missing cloud models never passes through here.
    private func clearDeletedModelReferences(_ deletedIDs: Set<UUID>) {
        guard !deletedIDs.isEmpty else { return }
        var next = auxiliaryPreferences
        for role in MacAuxiliaryRole.allCases {
            if let id = role.selection(in: next), deletedIDs.contains(id) {
                setAuxiliarySelection(nil, for: role, in: &next)
            }
        }
        saveAuxiliaryPreferences(next)
        if let approvalModelID, deletedIDs.contains(approvalModelID) {
            self.approvalModelID = nil
            preferences.removeObject(forKey: Self.reviewerKey)
            refreshAutomaticReviewers()
        }
    }

    func selectedAuxiliary(_ role: MacAuxiliaryRole) -> HostAgentProvider? {
        let id = role.selection(in: auxiliaryPreferences)
        return auxiliaryCandidates(role).first { $0.model.id == id }
    }

    private func auxiliaryText(for main: FloeMacSelfProviderBinding) -> FloeMacSelfProviderBinding? {
        if auxiliaryPreferences.generalAuxiliaryLLMModelID != nil { return selectedAuxiliary(.text)?.binding() }
        return main.model.supportsGeneralAuxiliaryLLM ? main : nil
    }

    private func auxiliaryRoutes(for main: FloeMacSelfProviderBinding) -> FloeMacSelfAuxiliaryRoutes {
        let helper = auxiliaryText(for: main)
        let classifier = helper.flatMap { binding -> AutomaticReasoningEffortAuxiliaryClassifier? in
            if binding.provider.kind == .local && binding.model.id == main.model.id { return nil }
            return .init(provider: binding.provider, model: binding.model, credentials: binding.credentials, adapter: binding.adapter)
        }
        return .init(vision: selectedAuxiliary(.vision)?.binding(), visionReasoning: auxiliaryVisionReasoning, effortClassifier: classifier)
    }

    private func scheduleTaskTitle(_ id: UUID, prompt: String, helper: FloeMacSelfProviderBinding,
                                   primary: FloeMacSelfProviderBinding, runtime: FloeMacSelfRuntime) {
        guard !isTerminating, namingTasks[id] == nil else { return }
        let safePrompt = SecretRedactor.redact(SecretRedactor.redact(prompt, secret: primary.credentials.apiKey), secret: helper.credentials.apiKey)
        guard !safePrompt.contains(SecretRedactor.replacement) else { return }
        namingTasks[id] = Task { [weak self] in
            defer { self?.namingTasks.removeValue(forKey: id) }
            guard let title = try? await MacTaskNaming.title(for: safePrompt, using: helper),
                  !Task.isCancelled, let self, !self.isTerminating,
                  (try? await runtime.saveAutomaticTitle(title, conversationID: id)) == true else { return }
            try? await self.reloadConversations(using: runtime)
        }
    }

    private let preferences: UserDefaults
    @Published private var taskModelID: UUID?
    @Published private var failedRunID: UUID?
    @Published private var historyContinuation: (run: RunRecord, action: FloeMacSelfContinuation)?
    var continuableRun: RunRecord? {
        guard isReady, !isSending, !isLoadingHistory, !historyLoadFailed, !isTerminating, !isAcceptingPlan,
              pendingAcceptedPlan == nil, plan?.awaitsConfirmation != true, pendingQuestion == nil,
              let run = historyContinuation?.run, run.conversationID == selectedID else { return nil }
        return run
    }
    var resumesOriginalRun: Bool { historyContinuation?.action.resumesOriginalRun == true }
    var restoredApprovalSummary: String? {
        guard let approval = historyContinuation?.action.pendingApproval else { return nil }
        return "\(approval.toolCall.toolName) · \(approval.reason)"
    }
    var needsInterruptedRunReview: Bool { historyContinuation?.action.needsReview == true }
    @Published private var changingGoals = Set<UUID>()
    private var goalReviews: [UUID: Task<ConversationGoal?, Never>] = [:]
    @Published private(set) var settledQuestions: [UUID: [UserQuestionWaitingSnapshot]] = [:]
    /// Durable question card re-presented for a reopened task that has no
    /// live run (relaunch/reconnect). The durable store and coordinator remain
    /// the only writers; this is a read projection of their exact
    /// conversation/run/request/question state. It is set only for the
    /// selected task with a stable load generation, and it steps aside the
    /// moment a live run exists for the same task again.
    @Published private(set) var restoredQuestions: [UUID: HostAgentQuestion] = [:]
    @Published private(set) var runToolActivity: [UUID: [HostAgentToolActivity]] = [:]
    @Published private(set) var showsModelSettingsForFailure = false
    var officialCatalogs: FloeMacOfficialCatalogs?
    @Published private(set) var modelProviderCatalog = HostProviderAccount.providerCatalog
    @Published private(set) var refreshingModelProviderCatalog = false
    private var modelProviderCatalogRevision = UUID()

    func loadActiveModelProviderCatalog() async {
        let revision = modelProviderCatalogRevision
        guard let officialCatalogs, !refreshingModelProviderCatalog,
              let bytes = try? await officialCatalogs.active(.models),
              let catalog = try? ProviderCatalogIndex.validated(from: bytes),
              revision == modelProviderCatalogRevision else { return }
        modelProviderCatalog = catalog
    }

    func refreshModelProviderCatalog() async throws {
        guard let officialCatalogs, !refreshingModelProviderCatalog else { return }
        modelProviderCatalogRevision = UUID()
        refreshingModelProviderCatalog = true
        defer { refreshingModelProviderCatalog = false }
        if let bytes = try await officialCatalogs.refresh(.models, validate: {
            _ = try ProviderCatalogIndex.validated(from: $0)
        }) {
            modelProviderCatalog = try ProviderCatalogIndex.validated(from: bytes)
        }
    }

    var liveToolActivity: [HostAgentToolActivity] {
        guard let runID = activeRun?.identity.runID else { return [] }
        return runToolActivity[runID] ?? []
    }

    @Published private(set) var installedLocalModels: [HostAgentProvider] = []
    @Published private(set) var selectedLocalModelID: UUID?
    @Published private(set) var appleSystemModelEnabled = false
    @Published private(set) var appleSystemModelAvailability: AppleFoundationModelAvailability = .unsupportedOS
    private static let selectedLocalModelKey = "floe.mac.models.defaultLocalModelID"
    private static let appleSystemModelKey = "floe.mac.models.appleSystemModelEnabled"
    private static let onDeviceModelIDs = Set(CuratedLocalModelCatalog.knownEntries.map(\.profileID))
        .union([AppleFoundationModelIdentity.profileID])

    var taskModelChoices: [HostAgentProvider] {
        installedLocalModels + providers.filter { !Self.onDeviceModelIDs.contains($0.model.id) }
    }

    var taskModelProviderProfiles: [ProviderProfile] {
        (installedLocalModels.first.map { [$0.profile] } ?? []) + accounts.map(\.profile)
    }

    var selectedPrimaryModelID: UUID? { selectedLocalModelID ?? selectedModelID }

    func publishInstalledLocalModels(_ models: [ModelProfile], provider: ProviderProfile, adapter: any ProviderAdapter,
                                     appleAvailability: AppleFoundationModelAvailability = .unsupportedOS) {
        guard !isTerminating, provider.kind == .local, provider.id == ProviderProfile.onDeviceProviderID else { return }
        appleSystemModelAvailability = appleAvailability
        var seen = Set<UUID>()
        installedLocalModels = models.compactMap { model in
            guard Self.onDeviceModelIDs.contains(model.id), model.providerID == provider.id,
                  seen.insert(model.id).inserted else { return nil }
            var model = model
            if model.id == AppleFoundationModelIdentity.profileID {
                model.isEnabled = appleSystemModelEnabled && appleAvailability.isAvailable
            }
            return HostAgentProvider(profile: provider, model: model, apiKey: "", presetID: nil, runtimeAdapter: adapter)
        }
    }

    func setAppleSystemModelEnabled(_ enabled: Bool) {
        guard !isTerminating, !isSending, !enabled || appleSystemModelAvailability.isAvailable,
              let index = installedLocalModels.firstIndex(where: { $0.model.id == AppleFoundationModelIdentity.profileID })
        else { return }
        preferences.set(enabled, forKey: Self.appleSystemModelKey)
        appleSystemModelEnabled = enabled
        installedLocalModels[index].model.isEnabled = enabled
    }

    private func localModel(withID id: UUID) -> HostAgentProvider? {
        installedLocalModels.first { $0.model.id == id && $0.canSelectAsPrimary }
    }

    private func isLocalModel(_ id: UUID) -> Bool {
        selectedLocalModelID == id || Self.onDeviceModelIDs.contains(id)
    }

    var needsLocalModel: Bool {
        guard let id = taskModelID ?? selectedLocalModelID, isLocalModel(id) else { return false }
        return localModel(withID: id) == nil
    }

    var composerProvider: HostAgentProvider? {
        if let taskModelID {
            if isLocalModel(taskModelID) { return localModel(withID: taskModelID) }
            if let chosen = providers.first(where: { $0.model.id == taskModelID && $0.canSelectAsPrimary }) { return chosen }
        }
        if let selectedLocalModelID { return localModel(withID: selectedLocalModelID) }
        return providers.first { $0.model.id == selectedModelID && $0.canSelectAsPrimary }
            ?? providers.first(where: \.canSelectAsPrimary)
    }

    var failedUserMessage: PersistedMessage? {
        guard let failedRunID else { return nil }
        return messages.first {
            $0.runID == failedRunID && $0.role == "user"
                && PlanConfirmationSnapshot.from(message: $0) == nil
        }
    }

    func selectComposerProvider(_ id: UUID) {
        if let model = taskModelChoices.first(where: { $0.profile.id == id && $0.canSelectAsPrimary }) { selectComposerModel(model.model.id) }
    }

    @discardableResult
    func selectComposerModel(_ id: UUID) -> Bool {
        guard !isSending, !isLoadingHistory, !isTerminating,
              taskModelChoices.contains(where: { $0.model.id == id && $0.canSelectAsPrimary }) else { return false }
        taskModelID = id
        preferences.set(id.uuidString, forKey: modelSelectionKey)
        ComposerModelUsage.record(id, defaults: preferences)
        return true
    }

    #endif
    @Published private(set) var modelName: String?
    @Published private(set) var conversations: [ConversationRecord] = [] {
        didSet {
            sidebarCache = nil
            #if FLOE_UNIFIED_MAC
            recentTranscripts.keep(Set(conversations.map(\.id)))
            attentionVisibleIDs = Set(conversations.lazy.filter(\.isVisibleInOrdinaryList).map(\.id))
            #endif
        }
    }
    @Published private(set) var recentTaskRuns: [UUID: RunRecord] = [:]
    @Published private(set) var taskRunLookupFailed = false
    // Task Center cross-conversation content search. Query/scope are host
    // in-memory state only (never persisted), so returning from an opened
    // match restores the exact search without keeping any user query log.
    @Published var taskCenterQuery = ""
    @Published var taskCenterShowsArchived = false
    @Published private(set) var taskContentMatchesByID: [UUID: ConversationSearchMatch] = [:]
    @Published private(set) var taskContentSearchFailed = false
    @Published private(set) var selectedID: UUID?
    #if FLOE_UNIFIED_MAC
    @Published private(set) var admittedDraftID: UUID?
    let readingCache = MacReadingCache()
    private var readingAnchors: [(owner: UUID, anchor: ThreadTranscriptReadingAnchor)] = []

    func readingPosition(in owner: UUID) -> UUID? {
        readingAnchor(in: owner)?.messageID
    }

    func readingAnchor(in owner: UUID) -> ThreadTranscriptReadingAnchor? {
        readingAnchors.last(where: { $0.owner == owner })?.anchor
    }

    func rememberReadingAnchor(_ anchor: ThreadTranscriptReadingAnchor?, in owner: UUID, selection: UUID) {
        guard selectedID == owner, selection == historySelection, !isLoadingHistory,
              readingAnchor(in: owner) != anchor else { return }
        readingAnchors.removeAll { $0.owner == owner }
        if let anchor {
            if readingAnchors.count >= 10 { readingAnchors.removeFirst() }
            readingAnchors.append((owner,anchor))
        }
    }

    func rememberReadingPosition(_ message: UUID?, in owner: UUID, selection: UUID) {
        rememberReadingAnchor(message.map {
            ThreadTranscriptReadingAnchor(rowID: "", messageID: $0, rowOffset: 0, contentOffsetY: 0)
        }, in: owner, selection: selection)
    }

    private let transcriptPager = ThreadHistoryPager()
    private var transcriptObservation: AnyCancellable?
    var messages: [PersistedMessage] { transcriptPager.messages }
    var hasEarlierMessages: Bool { transcriptPager.hasEarlierMessages }
    var transcriptLiveRunID: UUID? { activeRun?.identity.runID }

    private var shellOutputByConversation: [UUID: [MacShellOutputUpdate]] = [:]

    func liveShellOutput(for conversationID: UUID) -> [MacShellOutputUpdate] {
        guard selectedID == conversationID else { return [] }
        return shellOutputByConversation[conversationID] ?? []
    }

    private func receiveShellOutput(_ update: MacShellOutputUpdate) {
        guard liveRuns[update.conversationID]?.handle?.identity.runID == update.runID,
              liveRuns[update.conversationID]?.stopping == false else { return }
        if selectedID == update.conversationID { objectWillChange.send() }
        var outputs = shellOutputByConversation[update.conversationID] ?? []
        outputs.removeAll { $0.id == update.id }
        outputs.append(update)
        shellOutputByConversation[update.conversationID] = Array(outputs.suffix(4))
    }
    var transcriptRuns: [RunRecord] {
        let visible = Set(messages.compactMap(\.runID))
            .union([transcriptLiveRunID ?? transcriptPager.runs.first?.id].compactMap { $0 })
        return transcriptPager.runs.filter { visible.contains($0.id) }
    }
    var transcriptEventsByRun: [UUID: [RunEventRecord]] { transcriptPager.eventsByRun }
    var earlierEventRunIDs: Set<UUID> { transcriptPager.earlierEventRunIDs }
    var loadingEventRunIDs: Set<UUID> { transcriptPager.loadingEventRunIDs }
    var failedEarlierEventRunIDs: Set<UUID> { transcriptPager.failedEarlierEventRunIDs }
    #else
    @Published private(set) var messages: [PersistedMessage] = []
    @Published private(set) var hasEarlierMessages = false
    #endif
    @Published private(set) var isLoadingHistory = false
    @Published private(set) var isLoadingEarlierMessages = false
    @Published private(set) var historyLoadFailed = false
    /// Projects the user can choose for a new task.
    @Published private(set) var workspaces: [WorkspaceRecord] = []
    @Published private(set) var projectTaskMembership: [UUID: Set<UUID>]? {
        didSet { sidebarCache = nil }
    }

    /// Keep the store's pinned/recent order in every group. A selection alone
    /// changes neither input, even when it publishes several loading states.
    struct SidebarHistory {
        private(set) var personal: [ConversationRecord] = []
        private(set) var projects: [UUID: [ConversationRecord]] = [:]

        init(records: [ConversationRecord], membership: [UUID: Set<UUID>]) {
            var owners: [UUID: [UUID]] = [:]
            for (project, ids) in membership {
                for id in ids { owners[id, default: []].append(project) }
            }
            for record in records where record.isVisibleInOrdinaryList {
                if let ids = owners[record.id] {
                    for id in ids { projects[id, default: []].append(record) }
                } else {
                    personal.append(record)
                }
            }
        }
    }

    private var sidebarCache: SidebarHistory?
    var sidebarHistory: SidebarHistory {
        if let sidebarCache { return sidebarCache }
        let result = SidebarHistory(records: conversations, membership: projectTaskMembership ?? [:])
        sidebarCache = result
        return result
    }
    @Published private(set) var projectTasksUnavailable = false
    @Published private(set) var selectedWorkspaceID: UUID?
    #if FLOE_UNIFIED_MAC

    /// Stable UUID of the current unsaved draft, persisting across
    /// navigating away and relaunches until the first send is durably
    /// admitted. A draft's personal safe-files root
    /// (`PrivateTasks/<draft UUID>`) is therefore stable from before the
    /// first send through admission; the next draft — including one started
    /// after an admitted conversation or while other runs are live — always
    /// allocates a fresh UUID once the previous one has been admitted.
    /// Reading this property never creates a directory; it only mints and
    /// persists an id on first use, so repeated SwiftUI body reads observe
    /// one constant value.
    private var cachedDraftTaskID: UUID?
    private static let draftTaskIDKey = "floe.mac.agent.draftTaskID"

    var attachmentOwnerID: UUID { selectedID ?? draftTaskID }
    var uncommittedDraftID: UUID { draftTaskID }
    var idsWithRuns: Set<UUID> { Set(liveRuns.keys) }

    private var draftTaskID: UUID {
        if let cachedDraftTaskID { return cachedDraftTaskID }
        if let raw = preferences.string(forKey: Self.draftTaskIDKey),
           let persisted = UUID(uuidString: raw) {
            cachedDraftTaskID = persisted
            return persisted
        }
        let minted = UUID()
        preferences.set(minted.uuidString, forKey: Self.draftTaskIDKey)
        cachedDraftTaskID = minted
        return minted
    }

    /// Called once a draft's first send is durably admitted: the admitted
    /// conversation itself owns the id from here on, so the next draft must
    /// allocate a distinct UUID.
    private func clearDraftTaskID() {
        cachedDraftTaskID = nil
        preferences.removeObject(forKey: Self.draftTaskIDKey)
    }
    #endif
    @Published private(set) var selectedConversationWorkspace: WorkspaceRecord?
    /// Files staged for the next send; cleared once a run starts.
    @Published private(set) var stagedAttachments: [HostAgentAttachmentDraft] = []
    @Published private(set) var workspaceRevision = UUID()
    @Published private(set) var rejectedPrompt: String?
    @Published private(set) var plan: PlanDraft?
    @Published private(set) var goal: ConversationGoal?
    @Published private(set) var isAcceptingPlan = false
    @Published var notice: String?
    private(set) var storageErrorKind: String?

    /// Staged file ceiling. Inline content has narrower runtime limits.
    static let maximumAttachmentBytes = 32 * 1_024 * 1_024
    /// Mirrors the runtime's per-run attachment ceiling.
    static let maximumStagedAttachmentCount = 8
    /// Inline images above this size never reach the model; staging matches
    /// the runtime's image inlining bound instead of staging a file that
    /// would silently degrade.
    static let maximumInlineImageBytes = 8 * 1_024 * 1_024
    /// Key material and certificate exports are never staged: they are
    /// reference secrets, not model or task content.
    static let blockedAttachmentExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "der", "cer", "crt", "keystore",
        "jks", "asc", "gpg", "kdbx", "ppk", "mobileprovision"
    ]

    /// Saved provider records (list order). Records are validated on load;
    /// corrupt entries are dropped and the cleaned list is written back.
    @Published private(set) var providers: [HostAgentProvider] = []
    /// The provider `send` uses for new runs. Nil only when no provider
    /// exists or the Keychain is unavailable.
    @Published private(set) var selectedProviderID: UUID?

    private let supportDirectory: URL
    private let namespace: String
    private let vault: KeychainStore?
    private let admitWork: AdmitWork
    var loadAttachmentDraft: ((UUID?) -> [AttachmentRef])?
    var saveAttachmentDraft: ((UUID?, [AttachmentRef]) -> Void)?
    #if FLOE_UNIFIED_MAC
    private(set) var sourceLibrary: MacSourceLibrary?
    @Published var sourceReveal: MacSourceResult?
    #endif
    private var runtime: FloeMacSelfRuntime?
    /// Owned background project subagents (shared iOS v1.8.57 delegation on
    /// Mac). One controller for the workspace; every project Agent/Goal run
    /// binds its parent run for the session's lifetime, concurrently with
    /// any background task. Selection is presentation only.
    let childSubagents = HostChildSubagentController()
    private var conversationListReload = UUID()
    private var projectMembershipLoad = UUID()
    private var changingTasks = Set<UUID>()
    #if FLOE_UNIFIED_MAC
    private var isSynchronizingCloudModels = false
    var hasPendingWorkspaceFileChanges = false
    #endif
    #if FLOE_MAC_HOST_SMOKE
    private(set) var smokeRunDiagnostics: [String] = []
    #endif
    private var taskRunLookup = UUID()
    private var taskContentLookup = UUID()
    private var taskContentSearchTask: Task<Void, Never>?
    /// Debounce for typing-driven Task Center content search (mirrors the
    /// in-conversation find model). Restoration (on appear / scope change)
    /// reschedules and is covered by the same latest-query-wins fence.
    private static let taskContentSearchDebounce: Duration = .milliseconds(180)
    private var historySelection = UUID()
    #if !FLOE_UNIFIED_MAC
    private var earlierMessageCursor: ConversationMessageCursor?
    #endif
    /// Durable user-question event subscription (one per runtime lifetime).
    private var questionSubscription: UUID?
    private static let settingsAccount = "selected-chat-provider.v1"
    private static let providerListAccount = "chat-providers.v2"
    #if FLOE_UNIFIED_MAC
    // Mac stores each key in the saved account envelope. Never query an editor draft.
    lazy var balances = ProviderBalanceStore(defaults: preferences, read: { [weak self] profile in
        guard let self else { throw BalanceIssue.credentials }
        return try await self.savedBalanceKey(profile)
    })

    func savedBalanceKey(_ profile: ProviderProfile) throws -> Data {
        guard !isTerminating, profile.isEnabled, profile.id != ProviderProfile.onDeviceProviderID,
              let account = accounts.first(where: { $0.id == profile.id }),
              account.profile == profile, !account.apiKey.isEmpty else { throw BalanceIssue.credentials }
        return Data(account.apiKey.utf8)
    }
    #endif

    @Published private(set) var accounts: [HostProviderAccount] = [] {
        didSet {
            #if FLOE_UNIFIED_MAC
            balances.reconcile(previous: oldValue.map(\.profile), updated: accounts.map(\.profile))
            // Key-only edits keep the same profile. Cancel in-flight requests and clear the old result.
            let prior = Dictionary(oldValue.map { ($0.id, $0.apiKey) }, uniquingKeysWith: { _, new in new })
            for account in accounts where prior[account.id] != nil && prior[account.id] != account.apiKey {
                balances.invalidate(account.id, forget: account.apiKey.isEmpty)
            }
            #endif
        }
    }
    @Published private(set) var selectedModelID: UUID?

    init(supportDirectory: URL, namespace: String, useKeychain: Bool = true, preferences: UserDefaults = .standard,
         admitWork: @escaping AdmitWork = { {} }) {
        self.supportDirectory = supportDirectory
        self.namespace = namespace
        self.vault = useKeychain ? KeychainStore(service: namespace + ".chat",
            synchronizable: false, accessibility: .whenUnlockedThisDeviceOnly) : nil
        self.admitWork = admitWork
        #if FLOE_UNIFIED_MAC
        self.webSearch = MacSearchSettings(namespace: namespace, useKeychain: useKeychain, preferences: preferences)
        self.preferences = preferences
        self.computerUseBackend = preferences.string(forKey: Self.computerUseBackendKey)
            .flatMap(MacComputerUseBackend.init(rawValue:)) ?? .kimi
        self.selectedLocalModelID = preferences.string(forKey: Self.selectedLocalModelKey).flatMap(UUID.init(uuidString:))
        self.appleSystemModelEnabled = preferences.bool(forKey: Self.appleSystemModelKey)
        self.auxiliaryPreferences = preferences.data(forKey: Self.auxiliaryPreferencesKey)
            .flatMap { try? JSONDecoder().decode(ModelSelectionPreferences.self, from: $0) } ?? .init()
        self.imageRoutingInitialized = preferences.bool(forKey: Self.imageRoutingInitializedKey)
        self.modifiedPreferenceFields = Set(preferences.stringArray(forKey: Self.modifiedPreferenceFieldsKey) ?? [])
        self.auxiliaryVisionReasoning = preferences.bool(forKey: Self.visionReasoningKey)
        self.defaultApprovalMode = preferences.string(forKey: Self.defaultApprovalKey).flatMap(TaskApprovalMode.init(rawValue:)) ?? .ask
        self.approvalModelID = preferences.string(forKey: Self.reviewerKey).flatMap(UUID.init(uuidString:))
        self.allowsWorkspaceWrites = preferences.object(forKey: "floe.mac.workspace.allowWrites") as? Bool ?? true
        self.verifyAgentAnswers = preferences.bool(forKey: "floe.mac.agent.verifyAnswers")
        // A fresh install composes in Agent: both the first launch and every
        // new task default to Agent until the user explicitly picks another
        // mode (the explicit choice keeps persisting here).
        self.defaultMode = preferences.string(forKey: "floe.mac.agent.defaultMode").flatMap(HostAgentMode.init(rawValue:)) ?? .agent
        self.taskModes = preferences.dictionary(forKey: Self.taskModesKey) as? [String: String] ?? [:]
        self.transcriptObservation = transcriptPager.objectWillChange.sink { [weak self] in
            // The loading view does not render individual pages. The ready
            // transition publishes them together unless a slow read needs a preview.
            guard let self, !isLoadingHistory || previewSelection == historySelection else { return }
            objectWillChange.send()
        }
        #endif
    }

    func prepare() async {
        guard !isReady, !isPreparing, !isTerminating else { return }
        guard let release = admit() else { return }
        isPreparing = true
        storageErrorKind = nil
        notice = nil
        defer { isPreparing = false; release() }
        do {
            if runtime == nil {
                runtime = try HostAgentDatabase.open(applicationSupport: supportDirectory, namespace: namespace)
            }
            guard let runtime else { return }
            try await runtime.bootstrap()
            #if FLOE_UNIFIED_MAC
            if let library = try? await runtime.sourceIndex() {
                sourceLibrary = library
                try? await library.start { @MainActor [weak self] in
                    guard let self, self.isReady, !self.isTerminating else { return nil }
                    return self.selectedAuxiliary(.text)?.binding()
                }
            }
            await MacScopedToolGrants.shared.bindHostStorage(MacSQLiteScopedToolGrantPersistence(
                try await runtime.workspaceApprovalRecords()
            ))
            #endif
            try await childSubagents.prepare(runtime: runtime)
            // Archived tasks stay out of the workspace; they are only
            // reachable again after an explicit restore.
            conversations = try await runtime.conversations(includeArchived: true)
            #if FLOE_UNIFIED_MAC
            if conversations.contains(where: { $0.id == draftTaskID }) { clearDraftTaskID() }
            #endif
            workspaces = try await runtime.workspaces()
            await reloadProjectTasks(using: runtime)
            if let recent = conversations.first(where: { $0.isVisibleInOrdinaryList }) {
                selectedID = recent.id
                #if FLOE_UNIFIED_MAC
                try await refreshTranscript(for: recent.id, runtime: runtime)
                #else
                applyHistory(try await runtime.conversationMessagePage(conversationID: recent.id))
                #endif
                selectedConversationWorkspace = try? await runtime.workspaceForConversation(recent.id)
                #if FLOE_UNIFIED_MAC
                let run = transcriptPager.runs.first
                selectedTaskPolicy = try await runtime.taskPolicy(conversationID: recent.id)
                chatReasoning = try await runtime.chatReasoning(conversationID: recent.id)
                applyComposerRun(run)
                if let run {
                    await loadToolActivity(runID: run.id, conversationID: recent.id, runtime: runtime)
                    await loadHistoryContinuation(run, runtime: runtime)
                }
                #endif
                await loadPlanning(conversationID: recent.id, runtime: runtime)
            }
            #if FLOE_UNIFIED_MAC
            // A notification can already be queued before the window is ready.
            let initialSelection = historySelection
            let openingNotification = hasPendingTaskInspection
            #endif
            isReady = true
            restoreStagedAttachments(for: selectedID)
            reloadProviders()
            #if FLOE_UNIFIED_MAC
            Task { [weak self] in
                guard let self, !self.isTerminating else { return }
                await self.deviceHistorySync?.activate()
            }
            if let store = try? await runtime.taskScheduleStore() {
                taskSchedules.bind(store: store, workspace: self)
            }
            if let selectedID { await refreshQueue(selectedID) }
            #endif
            await subscribeQuestionEvents(using: runtime)
            if let selectedID { await restoreQuestion(for: selectedID) }
            #if FLOE_UNIFIED_MAC
            if !openingNotification { await recoverSelectedSafePoint(for: initialSelection) }
            #endif
        } catch {
            #if FLOE_MAC_HOST_SMOKE
            if vault == nil { smokeRunDiagnostics.append("prepare: \(error)") }
            #endif
            if let error = error as? HostAgentDatabase.StorageError {
                storageErrorKind = error.rawValue
            } else if let error = error as? FloeMacSelfCoreError {
                storageErrorKind = error.code
            } else {
                storageErrorKind = "historyUnavailable"
            }
            notice = String(localized: "host.chat.storageUnavailable")
        }
    }

    /// Single-profile form used by the nonunified host. Keeps the 1.3.0
    /// behavior in list terms: update the selected provider when one exists,
    /// otherwise create it and make it the selected provider.
    func saveProvider(endpoint: String, protocolKind: ModelProtocol, modelID: String, key: String) -> Bool {
        if let active = providers.first(where: { $0.model.id == selectedModelID }) {
            return updateProvider(id: active.profile.id, name: active.profile.displayName, endpoint: endpoint,
                                  protocolKind: protocolKind, modelID: modelID, key: key, editingModelID: active.model.id)
        }
        return addProvider(name: nil, endpoint: endpoint, protocolKind: protocolKind, modelID: modelID, key: key)
    }

    private var configuredProviderCatalog: ProviderCatalogIndex? {
        #if FLOE_UNIFIED_MAC
        modelProviderCatalog
        #else
        HostProviderAccount.providerCatalog
        #endif
    }

    #if FLOE_UNIFIED_MAC
    /// Commits the provider connection and the chosen models together, with
    /// stable saved IDs and connection-specific credential validation.
    func saveProviderModels(accountID: UUID?, draft: MacProviderDraft, selection: ProviderModelSelection) -> Bool {
        updateProviderStore { store in
            let index = try accountID.map { try store.accountIndex($0) }
            let existing = index.map { store.accounts[$0] }
            let selected = selection.selectedModels
            guard existing != nil || !selected.isEmpty else { throw ProviderStoreError.missingRecord }
            var updated = try HostProviderAccount.configured(name: draft.name, endpoint: draft.endpoint,
                protocolKind: draft.protocolKind, apiKey: draft.key, presetID: draft.savedPresetID,
                allowsPlainHTTP: draft.allowsPlainHTTP, catalog: configuredProviderCatalog)
            updated.initialRole = existing?.initialRole ?? draft.role
            if let existing { updated.profile = existing.profileForEdit(updated.profile) }
            let selectedRemoteIDs = Set(selected.map(\.remoteModelID))
            updated.models = existing?.models.filter {
                !draft.role.groups($0) && !selectedRemoteIDs.contains($0.remoteModelID)
            } ?? []
            for var model in selected {
                let original = existing?.models.first { $0.remoteModelID == model.remoteModelID }
                if let original {
                    model.id = original.id
                    model.isEnabled = original.isEnabled
                }
                model.providerID = updated.id
                if original.map({ draft.role.groups($0) }) != true { draft.role.configureNewModel(&model) }
                if draft.role == .conversation, model.remoteModelID == draft.modelID {
                    for (capability, enabled) in [(ModelCapabilities.vision, draft.supportsImages), (.tools, draft.supportsTools)]
                        where draft.editedCapabilities.contains(capability) {
                        if enabled { model.capabilities.insert(capability) }
                        else { model.capabilities.remove(capability) }
                    }
                    model.explicitCapabilities = (model.explicitCapabilities ?? []).union(draft.editedCapabilities)
                    model.limits = draft.limits
                    if draft.editedCapabilities.contains(.approval) {
                        var record = updated.record(model)
                        record.setApprovalEligibility(draft.supportsApproval)
                        model = record.model
                    }
                }
                updated.models.append(model)
            }
            if let index { store.accounts[index] = updated }
            else { store.accounts.append(updated) }
        }
    }
    #endif

    /// Media-only accounts leave the currently selected chat model in place.
    @discardableResult
    func addProvider(name: String?, endpoint: String, protocolKind: ModelProtocol,
                     modelID: String, key: String, supportsImages: Bool = false, supportsTools: Bool = false,
                     presetID: String? = nil, limits: ModelLimits = .init(contextTokens: 32_768, maxOutputTokens: 0),
                     allowsPlainHTTP: Bool = false, catalogModel: ModelProfile? = nil,
                     explicit: ModelCapabilities = [], supportsApproval: Bool? = nil,
                     role: ProviderCatalogServiceRole = .conversation) -> Bool {
        updateProviderStore { store in
            if modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var account = try HostProviderAccount.configured(name: name, endpoint: endpoint, protocolKind: protocolKind,
                    apiKey: key, presetID: presetID, allowsPlainHTTP: allowsPlainHTTP, catalog: configuredProviderCatalog)
                account.initialRole = role
                store.accounts.append(account)
                return
            }
            var record = try HostAgentProvider(displayName: name, endpoint: endpoint,
                                               protocolKind: protocolKind, modelID: modelID, apiKey: key,
                                               supportsImages: supportsImages, supportsTools: supportsTools,
                                               presetID: presetID, limits: limits, allowsPlainHTTP: allowsPlainHTTP,
                                               catalog: configuredProviderCatalog)
            record.model.explicitCapabilities = explicit
            record.applyCatalogModel(catalogModel)
            if let supportsApproval { record.setApprovalEligibility(supportsApproval) }
            role.configureNewModel(&record.model)
            var account = HostProviderAccount(record)
            account.initialRole = role
            store.accounts.append(account)
            if store.selected == nil, record.canSelectAsPrimary { store.selectedModelID = record.model.id }
        }
    }

    /// Replaces the record at `id`, keeping its identity so existing
    /// selections and conversations stay bound to the same provider.
    @discardableResult
    func updateProvider(id: UUID, name: String?, endpoint: String, protocolKind: ModelProtocol,
                        modelID: String, key: String, supportsImages: Bool = false, supportsTools: Bool = false,
                        presetID: String? = nil, limits: ModelLimits? = nil, allowsPlainHTTP: Bool = false,
                        catalogModel: ModelProfile? = nil, explicit: ModelCapabilities = [], supportsApproval: Bool? = nil, editingModelID: UUID? = nil) -> Bool {
        updateProviderStore { store in
            let i = try store.accountIndex(id)
            let account = store.accounts[i]
            guard let j = account.models.firstIndex(where: { $0.id == editingModelID }) ?? (editingModelID == nil ? account.models.indices.first : nil)
            else {
                guard account.models.isEmpty && editingModelID == nil else { throw ProviderStoreError.missingRecord }
                var updated = try HostProviderAccount.configured(name: name, endpoint: endpoint, protocolKind: protocolKind,
                    apiKey: key, presetID: presetID, allowsPlainHTTP: allowsPlainHTTP, catalog: configuredProviderCatalog)
                updated.initialRole = account.initialRole
                updated.profile = account.profileForEdit(updated.profile)
                store.accounts[i] = updated
                return
            }
            let previous = account.record(account.models[j])
            var record = try HostAgentProvider(displayName: name, endpoint: endpoint,
                                               protocolKind: protocolKind, modelID: modelID, apiKey: key,
                                               supportsImages: supportsImages, supportsTools: supportsTools,
                                               presetID: presetID, limits: limits ?? previous.model.limits,
                                               allowsPlainHTTP: allowsPlainHTTP, catalog: configuredProviderCatalog)
            record.profile = account.profileForEdit(record.profile)
            if previous.profile.baseURL == record.profile.baseURL && previous.profile.wireProtocol == protocolKind {
                if previous.model.remoteModelID == record.model.remoteModelID {
                    let editable: ModelCapabilities = [.vision, .tools]
                    let selectedCapabilities = record.model.capabilities.intersection(editable)
                    var model = previous.model
                    model.limits = record.model.limits
                    let changed = model.capabilities.intersection(editable).symmetricDifference(selectedCapabilities)
                    model.capabilities.subtract(editable)
                    model.capabilities.formUnion(selectedCapabilities)
                    if !changed.isEmpty {
                        model.explicitCapabilities = (model.explicitCapabilities ?? []).union(changed)
                    }
                    record.model = model
                }
            }
            if !explicit.isEmpty {
                record.model.explicitCapabilities = (record.model.explicitCapabilities ?? []).union(explicit)
            }
            record.applyCatalogModel(catalogModel)
            if let supportsApproval { record.setApprovalEligibility(supportsApproval) }
            if previous.model.supportsImageGenerationSurface || previous.model.supportsVideoGenerationSurface {
                record.model.capabilities = previous.model.capabilities
                record.model.useSurfaces = previous.model.useSurfaces
                record.model.isHiddenFromPrimaryPicker = previous.model.isHiddenFromPrimaryPicker
                record.model.explicitCapabilities = previous.model.explicitCapabilities
            }
            record.model.isEnabled = previous.model.isEnabled
            record.model.id = previous.model.id
            record.model.providerID = id
            if previous.model.displayName != previous.model.remoteModelID && previous.model.remoteModelID == record.model.remoteModelID {
                record.model.displayName = previous.model.displayName
            }
            store.accounts[i].profile = record.profile
            store.accounts[i].apiKey = record.apiKey
            store.accounts[i].presetID = record.presetID
            store.accounts[i].models[j] = record.model
        }
    }

    /// Editing shared connection fields from an empty role on a mixed account
    /// never selects an arbitrary sibling model to update.
    @discardableResult
    func updateProviderAccount(id: UUID, name: String?, endpoint: String, protocolKind: ModelProtocol,
                               key: String, presetID: String?, allowsPlainHTTP: Bool) -> Bool {
        updateProviderStore { store in
            let i = try store.accountIndex(id)
            let updated = try HostProviderAccount.configured(name: name, endpoint: endpoint,
                protocolKind: protocolKind, apiKey: key, presetID: presetID, allowsPlainHTTP: allowsPlainHTTP,
                catalog: configuredProviderCatalog)
            store.accounts[i].profile = store.accounts[i].profileForEdit(updated.profile)
            store.accounts[i].apiKey = updated.apiKey
            store.accounts[i].presetID = presetID
        }
    }

    @discardableResult
    func setAccountEnabled(id: UUID, enabled: Bool) -> Bool {
        updateProviderStore { store in
            let i = try store.accountIndex(id)
            store.accounts[i].profile.isEnabled = enabled
        }
    }

    @discardableResult
    func addProviderModel(providerID: UUID, model: ModelProfile) -> Bool {
        updateProviderStore { store in
            let i = try store.accountIndex(providerID)
            var added = model
            added.providerID = providerID
            store.accounts[i].models.append(added)
        }
    }

    /// Explicitly adopt an existing model created as text by an older editor.
    /// Keep its stable ID, enabled state and every other account model intact.
    @discardableResult
    func assignMediaRole(_ role: ProviderCatalogServiceRole, to modelID: UUID, providerID: UUID) -> Bool {
        guard role != .conversation else { return false }
        return updateProviderStore { store in
            let (i, j) = try store.indices(for: modelID)
            guard store.accounts[i].id == providerID else { throw ProviderStoreError.missingRecord }
            role.configureNewModel(&store.accounts[i].models[j])
        }
    }

    @discardableResult
    func removeProviderModel(modelID: UUID) -> Bool {
        let removed = updateProviderStore { store in
            let (i, j) = try store.indices(for: modelID)
            store.accounts[i].models.remove(at: j)
        }
        #if FLOE_UNIFIED_MAC
        if removed { clearDeletedModelReferences([modelID]) }
        #endif
        return removed
    }

    @discardableResult
    func setProviderModelEnabled(modelID: UUID, enabled: Bool) -> Bool {
        updateProviderStore { store in
            let (i, j) = try store.indices(for: modelID)
            store.accounts[i].models[j].isEnabled = enabled
        }
    }

    #if FLOE_UNIFIED_MAC
    func synchronizeCloudModels(publishingModelID modelID: UUID? = nil) async throws -> [MacCloudModelEntry] {
        guard cloudSyncPreferences.overallEnabled, cloudSyncPreferences.configurationEnabled,
              vault != nil, isReady, !isSending, !isTerminating, !isSynchronizingCloudModels,
              let release = admit() else { throw MacICloudModelError.temporarilyUnavailable }
        isSynchronizingCloudModels = true
        defer { isSynchronizingCloudModels = false; release() }
        let entry: MacCloudModelEntry?
        if let modelID {
            guard let record = providers.first(where: { $0.model.id == modelID }),
                  record.apiKey.isEmpty || !record.profile.baseURL.absoluteString.contains(record.apiKey),
                  MacCloudModelEntry.accepts(record.profile, model: record.model) else {
                throw MacICloudModelError.invalidProvider
            }
            var profile = record.profile
            profile.presetID = record.presetID ?? profile.presetID
            entry = .init(provider: profile, model: record.model)
        } else {
            entry = nil
        }
        let service = MacICloudModelSync(applicationSupport: supportDirectory, namespace: namespace)
        return try await service.synchronize(publishing: entry)
    }

    func importCloudModel(_ entry: MacCloudModelEntry) -> Bool {
        guard !isSynchronizingCloudModels, MacCloudModelEntry.accepts(entry.provider, model: entry.model) else {
            return false
        }
        return updateProviderStore { store in
            try Self.mergeCloudModel(entry, providerKey: nil, into: &store)
        }
    }

    private static func mergeCloudModel(_ entry: MacCloudModelEntry, providerKey: String?,
                                        into store: inout ProviderListEnvelope) throws {
        guard MacCloudModelEntry.accepts(entry.provider, model: entry.model) else { throw MacICloudModelError.invalidProvider }
        var base = entry.provider
        base.secretRef = nil
        guard let index = store.accounts.firstIndex(where: { $0.id == base.id }) else {
            store.accounts.append(HostProviderAccount(profile: base, apiKey: providerKey ?? "",
                                                       presetID: base.presetID, models: [entry.model]))
            return
        }
        let saved = store.accounts[index].profile
        guard saved.baseURL == base.baseURL, saved.wireProtocol == base.wireProtocol, saved.kind == base.kind else {
            throw MacICloudModelError.invalidProvider
        }
        if let modelIndex = store.accounts[index].models.firstIndex(where: { $0.id == entry.model.id }) {
            guard store.accounts[index].models[modelIndex].remoteModelID == entry.model.remoteModelID else {
                throw MacICloudModelError.invalidProvider
            }
            store.accounts[index].models[modelIndex] = entry.model
        } else {
            store.accounts[index].models.append(entry.model)
        }
        if store.accounts[index].apiKey.isEmpty, let providerKey { store.accounts[index].apiKey = providerKey }
    }

    func synchronizeCloudConfiguration(publishing configuration: MacCloudConfiguration? = nil,
                                       includeCredentials: Bool) async throws -> MacCloudConfigurationExchange {
        guard cloudSyncPreferences.overallEnabled, cloudSyncPreferences.configurationEnabled,
              !includeCredentials || cloudSyncPreferences.savedCredentialsEnabled,
              vault != nil, isReady, !isSending, !isTerminating, !isSynchronizingCloudModels,
              let release = admit() else { throw MacICloudModelError.temporarilyUnavailable }
        isSynchronizingCloudModels = true
        defer { isSynchronizingCloudModels = false; release() }
        let credentialAccount = includeCredentials ? preferences.string(forKey: Self.cloudCredentialAccountKey) : nil
        guard !includeCredentials || credentialAccount != nil else { throw MacICloudModelError.credentialAccessUnavailable }
        let keys = if configuration != nil && includeCredentials {
            Dictionary(uniqueKeysWithValues: accounts.filter { !$0.apiKey.isEmpty }.map { ($0.id, $0.apiKey) })
        } else { [UUID: String]() }
        let service = MacICloudModelSync(applicationSupport: supportDirectory, namespace: namespace)
        return try await service.synchronizeConfiguration(publishing: configuration, credentialAccount: credentialAccount,
                                                           localProviderKeys: keys)
    }

    private static let cloudCredentialAccountKey = "floe.mac.sync.authorizedCredentialAccount"

    var cloudSyncPreferences: SyncControlPreferences { .load(from: preferences) }

    func setCloudSyncPreferences(_ value: SyncControlPreferences, credentialAccount: String? = nil) {
        if let credentialAccount { preferences.set(credentialAccount, forKey: Self.cloudCredentialAccountKey) }
        else if !value.savedCredentialsEnabled { preferences.removeObject(forKey: Self.cloudCredentialAccountKey) }
        value.save(to: preferences)
    }

    func configurationForCloud(settings: [ApplicationSettingRecord], videoModelID: UUID?) -> MacCloudConfiguration {
        let entries = providers.compactMap { record -> MacCloudModelEntry? in
            guard (record.apiKey.isEmpty || !record.profile.baseURL.absoluteString.contains(record.apiKey)),
                  MacCloudModelEntry.accepts(record.profile, model: record.model) else { return nil }
            var profile = record.profile
            profile.presetID = record.presetID ?? profile.presetID
            return .init(provider: profile, model: record.model)
        }
        var selected = auxiliaryPreferences
        selected.defaultAgentModelID = selectedModelID
        selected.approvalModelID = approvalModelID
        if let videoModelID { selected.defaultVideoModelID = videoModelID }
        return .init(entries: entries, preferences: selected, settings: settings,
                     modifiedPreferenceFields: modifiedPreferenceFields)
    }

    func applyCloudConfiguration(_ exchange: MacCloudConfigurationExchange) -> Bool {
        guard !isSynchronizingCloudModels else { return false }
        let applied = updateProviderStore { store in
            for entry in exchange.configuration.entries {
                try Self.mergeCloudModel(entry, providerKey: exchange.providerKeys[entry.provider.id], into: &store)
            }
            if selectedLocalModelID == nil, let id = exchange.configuration.preferences?.defaultAgentModelID,
               store.providers.contains(where: { $0.model.id == id && $0.canSelectAsPrimary }) {
                store.selectedModelID = id
            }
        }
        guard applied else { return false }
        if let selection = exchange.configuration.preferences {
            applyCloudPreferences(selection)
        }
        return true
    }

    /// Applies Mac-owned routing fields from iCloud, including explicit nil
    /// clears. Known-incompatible catalog models are never adopted, while
    /// temporarily missing synced IDs are preserved for a later import.
    private func applyCloudPreferences(_ selection: ModelSelectionPreferences) {
        let modelsByID = Dictionary(providers.map { ($0.model.id, $0.model) }, uniquingKeysWith: { first, _ in first })
        var next = auxiliaryPreferences
        next.auxiliaryImageMode = selection.auxiliaryImageMode
        if let autonomy = selection.autonomousImageRouting {
            next.autonomousImageRouting = autonomy
        }
        for role in MacAuxiliaryRole.allCases {
            let incoming = role.selection(in: selection)
            if let incoming, let model = modelsByID[incoming], !role.accepts(model) {
                setAuxiliarySelection(nil, for: role, in: &next)
            } else {
                setAuxiliarySelection(incoming, for: role, in: &next)
            }
        }
        if let videoID = selection.defaultVideoModelID {
            if let model = modelsByID[videoID], !model.supportsVideoGenerationSurface {
                next.defaultVideoModelID = nil
            } else {
                next.defaultVideoModelID = videoID
            }
        } else {
            next.defaultVideoModelID = nil
        }
        markImageRoutingInitialized()
        saveAuxiliaryPreferences(next)

        let incomingApproval = selection.approvalModelID
        let resolvedApproval: UUID?
        if let incomingApproval, let model = modelsByID[incomingApproval], !model.supportsApprovalSurface {
            resolvedApproval = nil
        } else {
            resolvedApproval = incomingApproval
        }
        if resolvedApproval != approvalModelID {
            approvalModelID = resolvedApproval
            preferences.set(resolvedApproval?.uuidString, forKey: Self.reviewerKey)
            refreshAutomaticReviewers()
        }
        modifiedPreferenceFields.subtract(Self.cloudOwnedPreferenceFields)
        preferences.set(modifiedPreferenceFields.sorted(), forKey: Self.modifiedPreferenceFieldsKey)
    }
    #endif

    /// Removes the record and its stored key. Chat history is kept; when the
    /// removed provider was selected, the first remaining one takes over.
    @discardableResult
    func removeProvider(id: UUID) -> Bool {
        var removedModelIDs = Set<UUID>()
        let removed = updateProviderStore { store in
            let i = try store.accountIndex(id)
            removedModelIDs = Set(store.accounts[i].models.map(\.id))
            store.accounts.remove(at: i)
        }
        #if FLOE_UNIFIED_MAC
        if removed { clearDeletedModelReferences(removedModelIDs) }
        #endif
        return removed
    }

    @discardableResult
    func selectDefaultModel(_ id: UUID) -> Bool {
        #if FLOE_UNIFIED_MAC
        if isLocalModel(id) {
            guard !isSending, !isTerminating, localModel(withID: id) != nil, let release = admit() else { return false }
            defer { release() }
            preferences.set(id.uuidString, forKey: Self.selectedLocalModelKey)
            selectedLocalModelID = id
            markPreferenceModified("defaultAgentModelID")
            return true
        }
        #endif
        let updated = updateProviderStore { store in
            guard store.providers.contains(where: { $0.model.id == id && $0.canSelectAsPrimary }) else { throw ProviderStoreError.missingRecord }
            store.selectedModelID = id
        }
        #if FLOE_UNIFIED_MAC
        if updated {
            markPreferenceModified("defaultAgentModelID")
            if selectedLocalModelID != nil {
                preferences.removeObject(forKey: Self.selectedLocalModelKey)
                selectedLocalModelID = nil
            }
        }
        #endif
        return updated
    }


    func select(_ id: UUID?) async {
        guard !Task.isCancelled, isReady, !isTerminating, !isAcceptingPlan, let runtime else { return }
        guard let release = admit() else { return }
        defer { release() }
        let selection = resetTaskSelection(to: id)
        guard let id else { return }
        await finishSelection(id, selection: selection, runtime: runtime)
    }

    #if FLOE_UNIFIED_MAC
    private func refreshSelectedStream(_ handle: FloeMacSelfSessionHandle?) async {
        guard let handle, !Task.isCancelled else { return }
        await updateLiveRun(handle)
    }

    private func restoreSelectedInputs(for id: UUID, selection: UUID) async {
        guard historySelection == selection, selectedID == id, !Task.isCancelled else { return }
        // An answer can enqueue guidance. Keep that order while the transcript
        // and policy load concurrently, and never apply another owner's inputs.
        await restoreQuestion(for: id)
        guard historySelection == selection, selectedID == id, !Task.isCancelled else { return }
        await refreshQueue(id)
    }
    #endif

    private func finishSelection(_ id: UUID, selection: UUID, runtime: FloeMacSelfRuntime) async {
        #if !FLOE_UNIFIED_MAC
        if let handle = liveRuns[id]?.handle { await updateLiveRun(handle) }
        #endif
        defer {
            if historySelection == selection, isLoadingHistory {
                if Task.isCancelled { historyLoadFailed = true }
                isLoadingHistory = false
            }
        }
        do {
            #if FLOE_UNIFIED_MAC
            let openedAt = ContinuousClock.now
            let fence = transcriptFence(for: id, selection: selection)
            try fence.guardCurrent()
            #if FLOE_MAC_HOST_SMOKE
            traceNavigation()
            #endif
            async let readOwner = try? runtime.workspaceForConversation(id)
            async let readReasoning = runtime.chatReasoning(conversationID: id)
            async let readPolicy = runtime.taskPolicy(conversationID: id)
            async let planning = Self.readPlanning(conversationID: id, runtime: runtime)
            async let pending: Void = restoreSelectedInputs(for: id, selection: selection)
            let currentHandle = liveRuns[id]?.handle
            async let snapshot: Void = refreshSelectedStream(currentHandle)
            try await refreshTranscript(for: id, runtime: runtime)
            try fence.guardCurrent()
            #if FLOE_MAC_HOST_SMOKE
            traceNavigation()
            #endif
            // The live tail already renders from its stream. Avoid competing
            // with editor restoration for speculative formatting of older rows.
            if currentHandle == nil {
                readingCache.prewarm(messages.suffix(12).compactMap { $0.role == "assistant" ? $0.content : nil })
            }
            if let anchor = readingPosition(in: id), !messages.contains(where: { $0.id == anchor }),
               let window = try? await runtime.conversationMessageWindow(conversationID: id, around: anchor) {
                try fence.guardCurrent()
                if window.contains(where: { $0.id == anchor }) {
                    transcriptPager.mergeSearchWindow(window)
                    let stores = try await runtime.transcriptReadStores()
                    try fence.guardCurrent()
                    try await hydrateTranscriptRuns(for: id, store: stores.runs, fence: fence)
                }
            }
            let (owner, reasoning, policy) = try await (readOwner, readReasoning, readPolicy)
            try fence.guardCurrent()
            let run = transcriptPager.runs.first
            #if FLOE_MAC_HOST_SMOKE
            traceNavigation()
            #endif
            await pending
            await snapshot
            try fence.guardCurrent()
            let restored = await planning
            try fence.guardCurrent()
            // If teardown and reads already occupied a frame, let AppKit
            // service pending input before mounting TextKit and the timeline.
            // Recheck the owner so rapid clicks can skip obsolete layouts.
            if openedAt.duration(to: .now) >= .milliseconds(12), previewSelection != selection {
                try await Task.sleep(for: .milliseconds(2), tolerance: .milliseconds(1))
                try fence.guardCurrent()
            }
            // Publish the read-only bindings together, after the last suspension.
            if selectedConversationWorkspace != owner { selectedConversationWorkspace = owner }
            if selectedTaskPolicy != policy { selectedTaskPolicy = policy }
            if chatReasoning != reasoning { chatReasoning = reasoning }
            applyComposerRun(run)
            applyPlanning(restored)
            // An attached live session already owns its continuation. Opening
            // its history must not compete with its event/checkpoint writer.
            if let run, run.state != "completed", liveRuns[id]?.handle?.identity.runID != run.id {
                await loadHistoryContinuation(run, runtime: runtime)
                try fence.guardCurrent()
            }
            #else
            let page = try await runtime.conversationMessagePage(conversationID: id)
            guard historySelection == selection, !Task.isCancelled else { return }
            applyHistory(page)
            let owner = try? await runtime.workspaceForConversation(id)
            guard historySelection == selection, !Task.isCancelled else { return }
            selectedConversationWorkspace = owner
            await loadPlanning(conversationID: id, runtime: runtime)
            await restoreQuestion(for: id)
            #endif
            #if FLOE_UNIFIED_MAC
            try fence.guardCurrent()
            #if FLOE_MAC_HOST_SMOKE
            traceNavigation()
            #endif
            isLoadingHistory = false
            await recoverSelectedSafePoint(for: selection)
            // Auxiliary receipts must not delay the first usable composer.
            if let run, fence.isCurrent(), !Task.isCancelled {
                await loadVisibleToolActivity(runID: run.id, conversationID: id)
            }
            #endif
        } catch {
            if historySelection == selection, !Task.isCancelled { historyLoadFailed = true }
        }
    }

    #if FLOE_UNIFIED_MAC
    func selectNewDraft(in projectID: UUID?, recovering draftID: UUID? = nil) -> Bool {
        guard isReady, !isTerminating, !isAcceptingPlan, let release = admit() else { return false }
        defer { release() }
        if let draftID {
            guard liveRuns[draftID] == nil, !conversations.contains(where: { $0.id == draftID }) else { return false }
            cachedDraftTaskID = draftID
            preferences.set(draftID.uuidString, forKey: Self.draftTaskIDKey)
        } else if let current = cachedDraftTaskID, liveRuns[current] != nil || selectedWorkspaceID != projectID {
            // A pending launch or a different project keeps its draft. The
            // newly opened composer uses a separate identity.
            clearDraftTaskID()
        }
        selectedWorkspaceID = projectID
        if selectedID != nil { clearStagedAttachments() }
        _ = resetTaskSelection(to: nil)
        return true
    }
    #endif

    private func resetTaskSelection(to id: UUID?) -> UUID {
        let selection = UUID()
        historySelection = selection
        #if FLOE_UNIFIED_MAC
        sourceLibrary?.prioritizeInteraction()
        if selectedTaskPolicy != nil { selectedTaskPolicy = nil }
        if draftApprovalMode != nil { draftApprovalMode = nil }
        if chatReasoning != .fast { chatReasoning = .fast }
        #endif
        isLoadingHistory = id != nil
        if isLoadingEarlierMessages { isLoadingEarlierMessages = false }
        if historyLoadFailed { historyLoadFailed = false }
        #if FLOE_UNIFIED_MAC
        transcriptPager.reset()
        #else
        applyHistory(.init(messages: [], earlierCursor: nil, hasEarlier: false))
        #endif
        selectedID = id
        if selectedConversationWorkspace != nil { selectedConversationWorkspace = nil }
        #if FLOE_UNIFIED_MAC
        applyComposerRun(nil)
        if !settledQuestions.isEmpty { settledQuestions.removeAll() }
        if showsModelSettingsForFailure { showsModelSettingsForFailure = false }
        if !runToolActivity.isEmpty {
            let liveIDs = Set(liveRuns.values.compactMap { $0.handle?.identity.runID })
            if !runToolActivity.keys.allSatisfy(liveIDs.contains) {
                runToolActivity = runToolActivity.filter { liveIDs.contains($0.key) }
            }
        }
        #endif
        if plan != nil { plan = nil }
        if goal != nil { goal = nil }
        if notice != nil { notice = nil }
        restoreStagedAttachments(for: id)
        return selection
    }

    #if FLOE_UNIFIED_MAC
    private func transcriptFence(for id: UUID, selection: UUID) -> ThreadHistoryPager.Fence {
        .init { [weak self] in
            self?.selectedID == id && self?.historySelection == selection
                && self?.isTerminating == false && !Task.isCancelled
        }
    }

    private func refreshTranscript(for id: UUID, runtime: FloeMacSelfRuntime, runID: UUID? = nil,
                                   updatedMessageID: UUID? = nil) async throws {
        let fence = transcriptFence(for: id, selection: historySelection)
        try fence.guardCurrent()
        let stores = try await runtime.transcriptReadStores()
        try fence.guardCurrent()
        // Independent GRDB reads can run concurrently. Both merges still
        // check the selection fence, including after a cancellation.
        async let headers: Void = transcriptPager.loadRunHeaders(conversationID: id, store: stores.runs, fence: fence)
        let openingTail = isLoadingHistory && readingPosition(in: id) == nil && runID == nil
        try await transcriptPager.loadLatestMessages(conversationID: id, store: stores.conversations, fence: fence,
                                                    initialLimit: openingTail ? 6 : nil)
        if let updatedMessageID {
            try await transcriptPager.refreshPresentedMessage(id: updatedMessageID, conversationID: id,
                                                               store: stores.conversations, fence: fence)
        }
        try await headers
        try fence.guardCurrent()
        let focusedRunID = runID ?? transcriptPager.runs.first?.id
        // Event I/O is independent of the older steer lookup and header
        // hydration. Both paths still publish through the same selection fence.
        async let events: Void = loadFocusedEvents(focusedRunID, store: stores.runs, fence: fence)
        if let focusedRunID, let cursor = transcriptPager.earlierMessageCursor,
           let store = stores.conversations as? SQLiteConversationStore {
            let steers = try? await store.consumedSteers(conversationID: id, runID: focusedRunID, before: cursor)
            try fence.guardCurrent()
            if let steers, !steers.isEmpty { transcriptPager.mergeSearchWindow(steers) }
        }
        try await hydrateTranscriptRuns(for: id, store: stores.runs, fence: fence)
        try await events
        try fence.guardCurrent()
    }

    private func loadFocusedEvents(_ id: UUID?, store: any RunStore, fence: ThreadHistoryPager.Fence) async throws {
        guard let id else { return }
        try fence.guardCurrent()
        try await transcriptPager.loadLatestEvents(runID: id, store: store, fence: fence)
    }

    private func hydrateTranscriptRuns(for id: UUID, store: any RunStore, fence: ThreadHistoryPager.Fence) async throws {
        let ids = Set(messages.compactMap(\.runID))
        try await transcriptPager.ensureRunHeaders(ids, conversationID: id, store: store, fence: fence)
        let known = Set(transcriptPager.runs.map(\.id))
        transcriptPager.markRunsNeedingEventHydration(ids.intersection(known))
    }

    func loadEarlierMessages() async {
        guard let id = selectedID, hasEarlierMessages, !isLoadingHistory, !isLoadingEarlierMessages,
              !isTerminating, let runtime, let release = admit() else { return }
        let selection = historySelection
        let fence = transcriptFence(for: id, selection: selection)
        isLoadingEarlierMessages = true
        defer {
            if historySelection == selection { isLoadingEarlierMessages = false }
            release()
        }
        do {
            let stores = try await runtime.transcriptReadStores()
            try fence.guardCurrent()
            try await transcriptPager.loadEarlierMessages(conversationID: id, store: stores.conversations, fence: fence)
            try await hydrateTranscriptRuns(for: id, store: stores.runs, fence: fence)
        } catch {
            if fence.isCurrent() { notice = String(localized: "host.chat.historyUnavailable") }
        }
    }

    func loadEarlierEvents(runID: UUID) async {
        guard let id = selectedID, earlierEventRunIDs.contains(runID), !loadingEventRunIDs.contains(runID),
              !isTerminating, let runtime, let release = admit() else { return }
        defer { release() }
        let fence = transcriptFence(for: id, selection: historySelection)
        do {
            let stores = try await runtime.transcriptReadStores()
            try fence.guardCurrent()
            try await transcriptPager.loadEarlierEvents(runID: runID, store: stores.runs, fence: fence)
        } catch {
            if fence.isCurrent(), failedEarlierEventRunIDs.contains(runID) {
                notice = String(localized: "host.chat.historyUnavailable")
            }
        }
    }

    private func refreshTranscriptEvents(runID: UUID, conversationID: UUID, runtime: FloeMacSelfRuntime) async {
        guard selectedID == conversationID, !isLoadingHistory, !isTerminating else { return }
        let fence = transcriptFence(for: conversationID, selection: historySelection)
        do {
            let stores = try await runtime.transcriptReadStores()
            try fence.guardCurrent()
            try await transcriptPager.loadLatestEvents(runID: runID, store: stores.runs, fence: fence)
        } catch {
            // Refresh the durable tail again at the end of the run.
        }
    }

    /// A queued steer can carry a timestamp outside the latest message page.
    /// Read the committed user turn by its receipt and keep the page cursor.
    private func showConsumedSteer(_ receipt: SteerConsumptionReceipt, in conversationID: UUID,
                                   runtime: FloeMacSelfRuntime) async throws -> Bool {
        let fence = transcriptFence(for: conversationID, selection: historySelection)
        try fence.guardCurrent()
        let stores = try await runtime.transcriptReadStores()
        guard let message = try await stores.conversations.message(id: receipt.inputID, conversationID: conversationID),
              message.role == "user", message.runID == receipt.runID else { return false }
        try fence.guardCurrent()
        try? await transcriptPager.loadLatestEvents(runID: receipt.runID, store: stores.runs, fence: fence)
        try fence.guardCurrent()
        transcriptPager.presentCommittedMessage(message)
        queuedInputs[conversationID]?.removeAll { $0.id == receipt.inputID }
        return true
    }

    func searchTranscript(_ query: ConversationSearchQuery, in conversationID: UUID) async -> ThreadSearchResult {
        let empty = ThreadSearchResult(hits: [], includesDurableHistory: false)
        guard !query.isEmpty, selectedID == conversationID, !isTerminating, let runtime, let release = admit() else { return empty }
        defer { release() }
        let fence = transcriptFence(for: conversationID, selection: historySelection)
        let local = ThreadSearchText.hits(in: messages.compactMap(ThreadSearchText.document(for:)), query: query)
        let durable = try? await runtime.conversationMessageMatches(conversationID: conversationID, rawQuery: query.raw)
        guard fence.isCurrent() else { return empty }
        var byID = Dictionary(uniqueKeysWithValues: local.map { ($0.messageID, $0) })
        for match in durable ?? [] where byID[match.messageID] == nil {
            byID[match.messageID] = ThreadSearchHit(messageID: match.messageID, role: match.role,
                createdAt: match.createdAt, snippet: match.snippet)
        }
        let hits = byID.values.sorted { ($0.createdAt, $0.messageID.uuidString) < ($1.createdAt, $1.messageID.uuidString) }
        return ThreadSearchResult(hits: hits, includesDurableHistory: durable != nil)
    }

    func revealMessage(_ messageID: UUID, in conversationID: UUID) async -> Bool {
        guard selectedID == conversationID, !isLoadingHistory, !isTerminating,
              let runtime, let release = admit() else { return false }
        defer { release() }
        let fence = transcriptFence(for: conversationID, selection: historySelection)
        do {
            if !messages.contains(where: { $0.id == messageID }) {
                let window = try await runtime.conversationMessageWindow(conversationID: conversationID, around: messageID)
                try fence.guardCurrent()
                guard window.contains(where: { $0.id == messageID }) else { return false }
                transcriptPager.mergeSearchWindow(window)
            }
            guard let target = messages.first(where: { $0.id == messageID }),
                  ThreadSearchText.document(for: target) != nil else { return false }
            if let runID = target.runID {
                let stores = try await runtime.transcriptReadStores()
                try fence.guardCurrent()
                try await hydrateTranscriptRuns(for: conversationID, store: stores.runs, fence: fence)
                if target.role == "assistant", transcriptPager.eventsByRun[runID] == nil {
                    try await transcriptPager.loadLatestEvents(runID: runID, store: stores.runs, fence: fence)
                }
            }
            return fence.isCurrent()
        } catch { return false }
    }
    #else
    func loadEarlierMessages() async {
        guard let id = selectedID, let cursor = earlierMessageCursor, hasEarlierMessages,
              !isLoadingHistory, !isLoadingEarlierMessages, !isTerminating,
              let runtime, let release = admit() else { return }
        let selection = historySelection
        isLoadingEarlierMessages = true
        defer {
            if historySelection == selection { isLoadingEarlierMessages = false }
            release()
        }
        do {
            let page = try await runtime.conversationMessagePage(conversationID: id, before: cursor)
            guard historySelection == selection, earlierMessageCursor == cursor, !Task.isCancelled else { return }
            messages.insert(contentsOf: page.messages, at: 0)
            earlierMessageCursor = page.earlierCursor
            hasEarlierMessages = page.hasEarlier
        } catch {
            if historySelection == selection, !Task.isCancelled {
                notice = String(localized: "host.chat.historyUnavailable")
            }
        }
    }
    #endif

    func transcript(conversationID: UUID) async throws -> [PersistedMessage] {
        guard let runtime, isReady, !isSending, !isTerminating,
              conversations.contains(where: { $0.id == conversationID && $0.isVisibleInOrdinaryList }),
              let release = admit() else { throw CancellationError() }
        defer { release() }
        return try await runtime.conversationTranscript(conversationID: conversationID)
    }

    func exportStructuredConversation(conversationID: UUID, to url: URL) async throws {
        guard let runtime, isReady, !isTerminating,
              conversations.contains(where: { $0.id == conversationID && $0.isVisibleInOrdinaryList }),
              let release = admit() else { throw CancellationError() }
        defer { release() }
        try await runtime.exportStructuredConversation(conversationID: conversationID, to: url)
    }

    func withSavedAttachment(id: UUID, conversationID: UUID, use: (URL) -> Void) async {
        guard let runtime, selectedID == conversationID, !isTerminating,
              let release = admit() else { return }
        let selection = historySelection
        defer { release() }
        do {
            guard let attachment = try await runtime.conversationAttachment(id: id, conversationID: conversationID) else {
                throw CocoaError(.fileNoSuchFile)
            }
            guard historySelection == selection, selectedID == conversationID, !Task.isCancelled else { return }
            #if FLOE_UNIFIED_MAC
            if attachment.storage == .applicationSupport, let deviceAttachmentFiles {
                let url = try await deviceAttachmentFiles.verifiedURL(for: attachment)
                guard historySelection == selection, selectedID == conversationID, !Task.isCancelled else { return }
                use(url)
                return
            }
            #endif
            guard attachment.storage == .securityScopedBookmark, let bookmark = attachment.urlBookmark else {
                throw CocoaError(.fileNoSuchFile)
            }
            var stale = false
            let url = try URL(resolvingBookmarkData: bookmark,
                              options: [.withSecurityScope, .withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileNoSuchFile)
            }
            use(url)
        } catch {
            if historySelection == selection, !Task.isCancelled {
                notice = String(localized: "mac.workspace.attachmentUnavailable")
            }
        }
    }

    #if !FLOE_UNIFIED_MAC
    private func applyHistory(_ page: ConversationMessagePage, retainingVisibleHistory: Bool = false) {
        if retainingVisibleHistory, let first = page.messages.first,
           let overlap = messages.firstIndex(where: { $0.id == first.id }) {
            messages = Array(messages.prefix(upTo: overlap)) + page.messages
            return
        }
        messages = page.messages
        earlierMessageCursor = page.earlierCursor
        hasEarlierMessages = page.hasEarlier
    }
    #endif

    /// Sets the project for the next draft submission. Existing tasks keep
    /// the workspace captured when their run was admitted.
    func selectWorkspace(_ id: UUID?) {
        guard isReady, !isSending, !isTerminating else { return }
        selectedWorkspaceID = id
    }

    /// Registers a project workspace for an explicitly picked local folder.
    /// The runtime is idempotent per resolved root path: re-adding the same
    /// folder returns the existing record instead of creating a duplicate.
    @discardableResult
    func addWorkspace(name: String, rootURL: URL, selectForNewTask: Bool = true) async -> WorkspaceRecord? {
        guard let runtime, isReady, !isTerminating, let release = admit() else { return nil }
        defer { release() }
        do {
            let bookmark = try rootURL.bookmarkData(options: [
                .withSecurityScope, .securityScopeAllowOnlyReadAccess
            ])
            let record = try await runtime.registerWorkspace(name: name, rootBookmark: bookmark)
            workspaces = try await runtime.workspaces()
            if selectForNewTask, !isSending { selectedWorkspaceID = record.id }
            return record
        } catch {
            notice = String(
                localized: "host.chat.workspaceSaveFailed",
                defaultValue: "The workspace could not be saved."
            )
            return nil
        }
    }

    func renameProject(_ id: UUID, name: String) async -> Bool {
        guard let runtime, isReady, !isTerminating, let release = admit() else { return false }
        defer { release() }
        do {
            guard let record = try await runtime.renameProject(id: id, name: name) else { return false }
            if let index = workspaces.firstIndex(where: { $0.id == id }) {
                workspaces[index] = record
                workspaces.sort { ($0.name.lowercased(), $0.id.uuidString) < ($1.name.lowercased(), $1.id.uuidString) }
            }
            if selectedConversationWorkspace?.id == id { selectedConversationWorkspace = record }
            return true
        } catch {
            return false
        }
    }

    /// Stages picked files for the next send. Only regular files that open
    /// for reading, produce a read-only security-scoped bookmark, and pass
    /// the bounded size/type rules are staged; duplicates of an already
    /// staged path are ignored. The bounded read fetches at most the ceiling
    /// plus one byte so an oversized file is rejected without being fully
    /// loaded. The returned array lists exactly what was staged.
    ///
    /// Staging stays available while the visible task runs: the in-flight
    /// run captured its attachment set at admission, so anything staged now
    /// belongs to the next queued or steered message and is consumed only
    /// when the user submits that message (see `enqueue`/`steer`).
    @discardableResult
    func stageAttachments(_ urls: [URL], importedImageID: UUID? = nil) -> [HostAgentAttachmentDraft] {
        guard isReady, !isTerminating else { return [] }
        var staged: [HostAgentAttachmentDraft] = []
        var stagedPaths = Set(stagedAttachments.map {
            $0.url.resolvingSymlinksInPath().standardizedFileURL
        })
        for url in urls {
            guard stagedAttachments.count + staged.count < Self.maximumStagedAttachmentCount else { break }
            let pathExtension = url.pathExtension.lowercased()
            guard !pathExtension.isEmpty,
                  !Self.blockedAttachmentExtensions.contains(pathExtension) else { continue }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            guard let bookmark = try? url.bookmarkData(options: [
                .withSecurityScope, .securityScopeAllowOnlyReadAccess
            ]) else { continue }
            var stale = false
            guard let resolved = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ), !stale else { continue }
            let standardized = resolved.resolvingSymlinksInPath().standardizedFileURL
            guard stagedPaths.insert(standardized).inserted else { continue }
            // Read at most the document ceiling plus one byte; anything
            // larger is skipped before the image classification read.
            guard let head = Self.boundedContents(of: resolved, limit: Self.maximumAttachmentBytes),
                  !head.isEmpty else { continue }
            let rasterMIME = Self.rasterImageMIME(head)
            let kind: HostAgentAttachmentDraft.Kind = rasterMIME == nil ? .document : .image
            // Images must satisfy the stricter inline bound or they would
            // stage as model-visible drafts that the runtime then drops.
            if kind == .image, head.count > Self.maximumInlineImageBytes { continue }
            staged.append(HostAgentAttachmentDraft(
                id: urls.count == 1 ? (importedImageID ?? UUID()) : UUID(),
                kind: kind,
                url: resolved,
                bookmark: bookmark,
                displayName: url.lastPathComponent,
                byteCount: head.count,
                sha256: FloeDigest.sha256Hex(head),
                uti: UTType(filenameExtension: url.pathExtension)?.identifier ?? "public.data"
            ))
        }
        guard !staged.isEmpty else { return [] }
        stagedAttachments.append(contentsOf: staged)
        saveAttachmentDraft?(attachmentDraftKey(for: selectedID), stagedAttachments.map(\.reference))
        return staged
    }

    /// Reads at most `limit` bytes from one exact path. The descriptor is
    /// opened `O_NOFOLLOW | O_NONBLOCK` (a swapped-in symlink or FIFO can
    /// neither redirect the read nor block the staging UI) and `fstat` must
    /// confirm a regular file before any byte is read.
    private static func boundedContents(of url: URL, limit: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { return nil }
        var data = Data()
        data.reserveCapacity(min(limit, max(0, Int(status.st_size))))
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while data.count <= limit {
            let readCount = read(fd, &buffer, buffer.count)
            guard readCount > 0 else { break }
            data.append(contentsOf: buffer[0..<readCount])
        }
        guard !data.isEmpty, data.count <= limit else { return nil }
        return data
    }

    func unstageAttachment(_ id: UUID) {
        guard let index = stagedAttachments.firstIndex(where: { $0.id == id }) else { return }
        let removed = stagedAttachments.remove(at: index)
        saveAttachmentDraft?(attachmentDraftKey(for: selectedID), stagedAttachments.map(\.reference))
        #if FLOE_UNIFIED_MAC
        HostAgentDatabase.discardComposerImage(removed.url, id: removed.id, owner: attachmentOwnerID,
                                              runtimeDirectory: personalTaskLeaseBase)
        #endif
    }

    func clearStagedAttachments() {
        stagedAttachments.removeAll()
    }

    private func restoreStagedAttachments(for conversationID: UUID?) {
        guard let references = loadAttachmentDraft?(attachmentDraftKey(for: conversationID)) else { return }
        if references.isEmpty && stagedAttachments.isEmpty { return }
        stagedAttachments = references.prefix(Self.maximumStagedAttachmentCount).compactMap { draftAttachment($0, id: $0.id) }
        if stagedAttachments.count != references.count {
            notice = String(localized: "mac.workspace.attachmentUnavailable")
        }
    }

    private func attachmentDraftKey(for conversationID: UUID?) -> UUID? {
        #if FLOE_UNIFIED_MAC
        conversationID ?? draftTaskID
        #else
        conversationID
        #endif
    }

    private func draftAttachment(_ reference: AttachmentRef, id: UUID) -> HostAgentAttachmentDraft? {
        guard reference.storage == .securityScopedBookmark, let bookmark = reference.urlBookmark,
              reference.kind == .image || reference.kind == .document,
              reference.byteCount > 0, reference.byteCount <= Self.maximumAttachmentBytes else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI],
                                 relativeTo: nil, bookmarkDataIsStale: &stale), !stale else { return nil }
        return .init(id: id, kind: reference.kind == .image ? .image : .document,
                     url: url, bookmark: bookmark, displayName: reference.displayName,
                     byteCount: reference.byteCount, sha256: reference.sha256, uti: reference.uti,
                     createdAt: reference.createdAt)
    }

    #if FLOE_UNIFIED_MAC
    func editFailedInput(_ message: PersistedMessage, applyText: (String) -> Bool) async {
        guard let id = selectedID, id == message.conversationID, failedUserMessage?.id == message.id,
              !isSending, stagedAttachments.isEmpty, !isTerminating, let runtime, let release = admit(),
              let text = CredentialMessagePart.clipboardText(message.content) else { return }
        defer { release() }
        let selection = historySelection
        do {
            var restored: [HostAgentAttachmentDraft] = []
            for part in message.parts where part.kind == .image || part.kind == .file {
                guard let key = part.attachmentID, let ref = try await runtime.conversationAttachment(id: key, conversationID: id),
                      let draft = draftAttachment(ref, id: UUID()) else { throw CocoaError(.fileNoSuchFile) }
                restored.append(draft)
            }
            guard historySelection == selection, selectedID == id, !isSending, !isTerminating,
                  failedUserMessage?.id == message.id, stagedAttachments.isEmpty, applyText(text) else { return }
            stagedAttachments = restored
            saveAttachmentDraft?(id, restored.map(\.reference))
        } catch {
            if selectedID == id { notice = String(localized: "mac.workspace.attachmentUnavailable") }
        }
    }
    #endif

    /// Raster signatures accepted by the runtime's image inlining. Kept in
    /// sync with the upstream normalizer; non-raster files stage as
    /// durable-only documents.
    private static func rasterImageMIME(_ data: Data) -> String? {
        if data.count >= 3, data.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if data.count >= 8, data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
        if data.count >= 6, data.starts(with: Array("GIF8".utf8)) { return "image/gif" }
        if data.count >= 12,
           data.prefix(4) == Data("RIFF".utf8),
           data.dropFirst(8).prefix(4) == Data("WEBP".utf8) { return "image/webp" }
        return nil
    }

    /// Renames or pins a saved conversation through the runtime and reloads
    /// the list on success. False means the change was not applied; callers
    /// surface their own message.
    @discardableResult
    func changeConversationMetadata(id: UUID,
                                    change: FloeMacSelfRuntime.ConversationMetadataChange) async -> Bool {
        guard let runtime, isReady, !isTaskRunning(id), !changingTasks.contains(id), !isTerminating,
              let release = admit() else { return false }
        changingTasks.insert(id)
        defer { changingTasks.remove(id); release() }
        do {
            #if FLOE_UNIFIED_MAC
            if case .delete = change, let endTaskTerminal, !(await endTaskTerminal(id)) { return false }
            #endif
            try await runtime.changeConversationMetadata(id: id, change: change)
            #if FLOE_UNIFIED_MAC
            if case .delete = change {
                questionEdits = questionEdits.filter { $0.key.conversationID != id }
                inactiveQuestionText = inactiveQuestionText.filter { $0.key.conversationID != id }
                saveTaskMode(nil, for: id)
                runningInputModeOverrides.removeValue(forKey: id)
                HostAgentDatabase.removeComposerImages(for: id, runtimeDirectory: personalTaskLeaseBase)
                await deviceAttachmentFiles?.remove(for: id)
            }
            #endif
            try await reloadConversations(using: runtime)
            return true
        } catch {
            return false
        }
    }

    #if FLOE_UNIFIED_MAC
    func retryProjectTasks() async {
        guard isReady, !isTerminating, let runtime, let release = admit() else { return }
        defer { release() }
        await reloadProjectTasks(using: runtime)
    }

    func moveTask(_ id: UUID, to workspaceID: UUID?) async -> Bool {
        guard let runtime, isReady, !isTaskRunning(id), !changingTasks.contains(id), !isTerminating,
              !isAcceptingPlan, let release = admit() else { return false }
        changingTasks.insert(id)
        defer { changingTasks.remove(id); release() }
        do {
            if let endTaskTerminal, !(await endTaskTerminal(id)) { return false }
            let owner = try await runtime.moveConversation(id: id, toWorkspaceID: workspaceID)
            if selectedID == id { selectedConversationWorkspace = owner }
            if let latest = try? await runtime.workspaces() { workspaces = latest }
            await reloadProjectTasks(using: runtime)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Personal file workspace

    /// Stable scope for the current task. The file browser and other file
    /// actions resolve this record only when they need the directory.
    var fileWorkspaceForCurrentTask: WorkspaceRecord? {
        if selectedID != nil { return selectedConversationWorkspace }
        if let projectID = selectedWorkspaceID,
           let project = workspaces.first(where: { $0.id == projectID && $0.kind == .project }) {
            return project
        }
        let id = draftTaskID
        return WorkspaceRecord(id: id, name: "Chat", rootBookmark: Data(), kind: .privateTask,
                               internalRelativePath: "PrivateTasks/\(id.uuidString)",
                               createdAt: .distantPast, updatedAt: .distantPast)
    }

    func saveGeneratedMedia(_ source: URL, owner: UUID, workspaceID: UUID) async -> Bool {
        guard isReady, !isTerminating, !changingTasks.contains(owner), !hasPendingWorkspaceFileChanges,
              owner == attachmentOwnerID, let record = fileWorkspaceForCurrentTask, record.id == workspaceID,
              let type = UTType(filenameExtension: source.pathExtension),
              type.conforms(to: .image) || type.conforms(to: .movie), let release = admit() else { return false }
        changingTasks.insert(owner)
        defer { changingTasks.remove(owner); release() }
        let leaseBase = personalTaskLeaseBase
        let publication = Task.detached(priority: .userInitiated) {
            let root: URL
            if record.kind == .privateTask {
                root = try MacAgentWorkspaceTools.resolvePrivateTaskRoot(record, base: leaseBase)
            } else {
                var stale = false
                root = try URL(resolvingBookmarkData: record.rootBookmark, options: [.withoutUI],
                               relativeTo: nil, bookmarkDataIsStale: &stale)
                guard !stale else { throw CocoaError(.fileWriteNoPermission) }
            }
            let accessing = root.startAccessingSecurityScopedResource()
            defer { if accessing { root.stopAccessingSecurityScopedResource() } }
            return try MacWorkspaceFileImport.save(source, in: root)
        }
        let saved = await withTaskCancellationHandler {
            try? await publication.value
        } onCancel: {
            publication.cancel()
        }
        guard saved != nil else { return false }
        workspaceRevision = UUID()
        return true
    }

    /// App-owned directory that aggregates every personal task folder
    /// (`<runtime directory>/PrivateTasks`). Space browsing only; pure
    /// location lookup, no I/O and no directory creation.
    var defaultConversationsDirectory: URL? {
        HostAgentDatabase.privateTasksDirectoryURL(applicationSupport: supportDirectory, namespace: namespace)
    }

    /// Owner-only runtime directory: the lease base every personal task
    /// root resolves under (`<base>/PrivateTasks/<task UUID>`).
    var personalTaskLeaseBase: URL {
        HostAgentDatabase.runtimeDirectoryURL(applicationSupport: supportDirectory, namespace: namespace)
    }

    var runOutputArtifactRoot: URL {
        HostAgentDatabase.runOutputArtifactRoot(in: personalTaskLeaseBase)
    }

    #endif

    #if FLOE_UNIFIED_MAC
    func usageStatistics() async throws -> UsageStatistics {
        guard isReady, let runtime, let release = admit() else {
            throw FloeMacSelfCoreError.hostGateUnavailable("usage")
        }
        defer { release() }
        return try await runtime.usageStatistics()
    }

    func keepTemporaryConversation(_ snapshot: ConversationPromoter.Snapshot,
                                   configuration: [ConversationPromoter.ModelConfiguration],
                                   checkCancellation: @escaping @Sendable () throws -> Void) async throws {
        guard isReady, !isTerminating, let runtime, let release = admit() else {
            throw FloeMacSelfCoreError.hostGateUnavailable("temporary.keep")
        }
        defer { release() }
        try await runtime.keepTemporaryConversation(snapshot, configuration: configuration, checkCancellation: checkCancellation)
        // The Keep transaction already committed. A list refresh can retry on the next load.
        try? await reloadConversations(using: runtime)
    }
    #endif

    private func reloadConversations(using runtime: FloeMacSelfRuntime) async throws {
        let generation = UUID()
        conversationListReload = generation
        let records = try await runtime.conversations(includeArchived: true)
        if conversationListReload == generation {
            conversations = records
            await reloadProjectTasks(using: runtime)
        }
    }

    private func reloadProjectTasks(using runtime: FloeMacSelfRuntime) async {
        let generation = UUID()
        projectMembershipLoad = generation
        do {
            let members = try await runtime.projectConversationIDs()
            guard !Task.isCancelled, generation == projectMembershipLoad else { return }
            #if FLOE_UNIFIED_MAC
            attentionMembership = generation
            #endif
            projectTaskMembership = members
            projectTasksUnavailable = false
        } catch {
            guard !Task.isCancelled, generation == projectMembershipLoad else { return }
            projectTasksUnavailable = true
        }
    }

    func loadTaskRuns() async {
        guard let runtime, isReady, let release = admit() else { return }
        defer { release() }
        let lookup = UUID()
        taskRunLookup = lookup
        let ids = conversations.filter {
            $0.purpose == .ordinary && $0.visibility == .normal && $0.editorOwnership == nil
        }.map(\.id)
        do {
            let records = try await runtime.latestRuns(conversationIDs: ids)
            guard !Task.isCancelled, lookup == taskRunLookup else { return }
            recentTaskRuns = records
            taskRunLookupFailed = false
        } catch {
            if !Task.isCancelled, lookup == taskRunLookup { taskRunLookupFailed = true }
        }
    }

    // MARK: - Task Center cross-conversation content search

    /// Durable message-text search across the user's ordinary conversations,
    /// reusing the shared `SQLiteIntelligenceStore.conversationSearchMatches`
    /// contract (visible-text matcher, projected snippets). `archived: false`
    /// addresses the current visible list; `archived: true` addresses the
    /// archived scope. Local SQLite only; results are bounded by the store.
    func taskContentMatches(_ query: String, archived: Bool, projectID: UUID? = nil) async throws -> [ConversationSearchMatch] {
        guard let runtime, isReady, !isTerminating, let release = admit() else { throw CancellationError() }
        defer { release() }
        return try await runtime.taskContentMatches(query, archived: archived, projectID: projectID)
    }

    /// Debounced, latest-query-wins search scheduling. A newer query cancels
    /// the pending lookup and invalidates any in-flight publish, so a stale
    /// or cancelled search never touches the published matches (and the UI
    /// selection is never yanked by an old query). An empty query clears
    /// results immediately without a store round trip.
    func scheduleTaskContentSearch(query: String, archived: Bool, projectID: UUID? = nil) {
        taskContentSearchTask?.cancel()
        taskContentLookup = UUID()
        let lookup = taskContentLookup
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        taskContentMatchesByID = [:]
        taskContentSearchFailed = false
        guard !trimmed.isEmpty, !isTerminating else { return }
        taskContentSearchTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: Self.taskContentSearchDebounce)
            guard !Task.isCancelled, lookup == self.taskContentLookup, self.isReady else { return }
            do {
                let results = try await self.taskContentMatches(trimmed, archived: archived, projectID: projectID)
                guard !Task.isCancelled, lookup == self.taskContentLookup else { return }
                var byID: [UUID: ConversationSearchMatch] = [:]
                for match in results where byID[match.conversationID] == nil {
                    byID[match.conversationID] = match
                }
                self.taskContentMatchesByID = byID
                self.taskContentSearchFailed = false
            } catch {
                guard !Task.isCancelled, lookup == self.taskContentLookup else { return }
                self.taskContentMatchesByID = [:]
                self.taskContentSearchFailed = true
            }
        }
    }

    /// A new task can bind to a project before its first run. An existing
    /// task keeps its original workspace when the sidebar selection changes.
    @discardableResult
    func send(_ goal: String, workspaceID: UUID? = nil, mode: HostAgentMode = .chat,
              criterion: String = "", onAdmitted: (() -> Void)? = nil) -> Bool {
        let text = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let runtime, isReady, !isSending, !isTerminating, !isAcceptingPlan,
              !isLoadingHistory, !historyLoadFailed, !text.isEmpty else { return false }
        do {
            guard let config = try configuration() else {
                #if FLOE_UNIFIED_MAC
                notice = needsLocalModel ? String(localized: "mac.localModels.selectedUnavailable") : String(localized: "host.chat.configureFirst")
                #else
                notice = String(localized: "host.chat.configureFirst")
                #endif
                return false
            }
            #if FLOE_UNIFIED_MAC
            let acceptsImages = config.model.capabilities.contains(.vision) || selectedAuxiliary(.vision) != nil
            #else
            let acceptsImages = config.model.capabilities.contains(.vision)
            #endif
            guard acceptsImages || !stagedAttachments.contains(where: { $0.kind == .image }) else {
                notice = String(localized: "mac.workspace.selectVisionModel")
                return false
            }
            guard mode == .chat || config.model.capabilities.contains(.tools) else {
                notice = String(localized: "mac.agent.toolsModelRequired")
                return false
            }
            return beginSend(text, runtime: runtime, provider: config.binding(), workspaceID: workspaceID,
                             mode: mode, criterion: criterion.trimmingCharacters(in: .whitespacesAndNewlines),
                             onAdmitted: onAdmitted)
        } catch {
            notice = String(localized: "host.chat.keychainUnavailable")
            return false
        }
    }

    private static func initialTaskTitle(_ prompt: String, provider: FloeMacSelfProviderBinding) -> String {
        let firstLine = prompt.split(maxSplits: 1, whereSeparator: \.isNewline).first ?? ""
        let safeText = SecretRedactor.redact(String(firstLine), secret: provider.credentials.apiKey)
        guard !safeText.contains(SecretRedactor.replacement) else { return "" }
        let words = safeText.split(whereSeparator: \.isWhitespace).prefix(8)
        return String(words.joined(separator: " ").prefix(48))
    }

    private struct ScheduledRun {
        let schedule: TaskScheduleRecord
        let occurrence: TaskScheduleOccurrence
        let store: SQLiteTaskScheduleStore
        let onBound: MacTaskScheduleCenter.ManualLaunch?
    }

    #if FLOE_UNIFIED_MAC
    func admitScheduleWork() -> ReleaseWork? { admit() }

    // Reuse the completed project-list generation. An in-flight refresh
    // must never bless a stale project list with its new generation.
    var scheduleMembership: UUID? {
        guard !projectTasksUnavailable, projectTaskMembership != nil,
              projectMembershipLoad == attentionMembership else { return nil }
        return projectMembershipLoad
    }

    enum ScheduleSource {
        case unrelated, unavailable
        case bound(plan: UUID, run: UUID, owner: UUID, selection: UUID, membership: UUID)
    }

    // The local occurrence ID doubles as the conversation ID. Look up the
    // actual binding even if the run has fallen off the recent list.
    func originalScheduleSource(for task: UUID, selection: UUID) async -> ScheduleSource {
        guard selection == historySelection, task == selectedID, let runtime,
              let release = admitScheduleWork() else { return .unavailable }
        defer { release() }
        do {
            let store = try await runtime.taskScheduleStore()
            guard let item = try await store.occurrence(id: task) else { return .unrelated }
            guard item.conversationID == task, let run = item.runID, let membership = scheduleMembership,
                  await canReviewScheduledRun(item, selection: selection),
                  membership == scheduleMembership, selection == historySelection, task == selectedID,
                  let owner = selectedConversationWorkspace else { return .unavailable }
            return .bound(plan: item.scheduleID, run: run, owner: owner.id,
                          selection: selection, membership: membership)
        } catch { return .unavailable }
    }

    func currentScheduleID(_ source: ScheduleSource, for task: UUID, projectID: UUID?) -> UUID? {
        guard case let .bound(plan, run, owner, selection, membership) = source,
              selectedID == task, historySelection == selection, scheduleMembership == membership,
              !isLoadingHistory, !historyLoadFailed, !isTaskRunning(task),
              transcriptPager.runs.first?.id == run, let current = selectedConversationWorkspace,
              current.id == owner, !changingTasks.contains(task),
              conversations.contains(where: { $0.id == task && $0.isVisibleInOrdinaryList }) else { return nil }
        switch current.kind {
        case .project:
            guard owner == projectID, workspaces.contains(where: { $0.id == owner && $0.kind == .project })
            else { return nil }
        case .privateTask:
            guard projectID == nil else { return nil }
        }
        return plan
    }

    func isLiveScheduleRun(_ item: TaskScheduleOccurrence) -> Bool {
        guard item.state == .running, item.conversationID == item.id, let run = item.runID,
              liveRuns[item.id]?.handle?.identity.runID == run else { return false }
        return conversations.contains { $0.id == item.id && $0.isVisibleInOrdinaryList }
    }

    func canReviewScheduledRun(_ item: TaskScheduleOccurrence, selection: UUID) async -> Bool {
        guard selection == historySelection, let task = item.conversationID, let run = item.runID,
              isReady, !isTerminating, !isAcceptingPlan, !isLoadingHistory, !changingTasks.contains(task),
              !isTaskRunning(task), let runtime, let release = admitScheduleWork() else { return false }
        defer { release() }
        guard let membership = scheduleMembership,
              let owner = try? await runtime.scheduledReviewOwner(item),
              !Task.isCancelled, selection == historySelection, membership == projectMembershipLoad,
              isReady, !isTerminating, !isAcceptingPlan, !isLoadingHistory, !changingTasks.contains(task),
              !isTaskRunning(task), conversations.contains(where: { $0.id == task && $0.isVisibleInOrdinaryList }),
              selectedID != task || (!historyLoadFailed && transcriptPager.runs.first?.id == run &&
                                     selectedConversationWorkspace?.id == owner.id),
              !projectTasksUnavailable, let members = projectTaskMembership else { return false }
        let projects = members.compactMap { $0.value.contains(task) ? $0.key : nil }
        switch owner.kind {
        case .project:
            return projects == [owner.id] && workspaces.contains { $0.id == owner.id && $0.kind == .project }
        case .privateTask:
            return projects.isEmpty
        }
    }

    func authenticateScheduledFullAccess() async -> Bool {
        (try? await authorizeFullAccess()) == true
    }

    func launchScheduledTask(_ schedule: TaskScheduleRecord, occurrence: TaskScheduleOccurrence,
                             store: SQLiteTaskScheduleStore, onBound: MacTaskScheduleCenter.ManualLaunch?) -> Bool {
        guard isReady, !isTerminating, let runtime,
              schedule.workspaceID == nil || workspaces.contains(where: { $0.id == schedule.workspaceID && $0.kind == .project }) else { return false }
        let eligible = taskModelChoices.filter { $0.profile.isEnabled && $0.model.isEnabled && $0.model.capabilities.contains(.tools) }
        guard let requested = schedule.modelID ?? selectedPrimaryModelID,
              let provider = eligible.first(where: { $0.model.id == requested }) else { return false }
        return beginSend(schedule.prompt, runtime: runtime, provider: provider.binding(), workspaceID: schedule.workspaceID,
                         mode: .agent, scheduled: .init(schedule: schedule, occurrence: occurrence, store: store, onBound: onBound))
    }

    func recentScheduleRuns() async -> [RecentRunSummary] {
        (try? await runtime?.recentScheduleRuns()) ?? []
    }

    func remoteDataStores() async throws -> MacRemoteDatabase.Storage {
        guard let runtime, isReady else { throw CocoaError(.userCancelled) }
        return try await runtime.remoteDataStores()
    }

    func installedSkillStore() async throws -> SQLiteSkillStore {
        guard let runtime, isReady, !isTerminating else { throw CocoaError(.userCancelled) }
        return try await runtime.installedSkillStore()
    }

    func withMemoryLibrary<T: Sendable>(_ operation: (FloeMacMemoryLibrary) async throws -> T) async throws -> T {
        guard let runtime, isReady, !isTerminating else { throw CocoaError(.userCancelled) }
        let release = try admitWork()
        defer { release() }
        let library = try await runtime.memoryLibrary()
        return try await operation(library)
    }

    func runVoiceTurn(_ text: String, owner: UUID) async throws -> String {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isReady, !isTerminating, !isSending, !isLoadingHistory, !historyLoadFailed, !isAcceptingPlan,
              !prompt.isEmpty, attachmentOwnerID == owner, voiceTurns[owner] == nil,
              queuedInputs[owner]?.isEmpty != false, let runtime, let provider = try configuration() else {
            throw CocoaError(.featureUnsupported)
        }
        let project = selectedID == nil ? selectedWorkspaceID : nil
        let token = UUID()
        let answer: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, attachmentOwnerID == owner else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                voiceTurns[owner] = token
                let launched = beginSend(prompt, runtime: runtime, provider: provider.binding(), workspaceID: project,
                                         mode: .chat, onVoiceReply: { [weak self] reply in
                    guard let self, self.voiceTurns.removeValue(forKey: owner) == token,
                          self.attachmentOwnerID == owner else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if let reply { continuation.resume(returning: reply) }
                    else { continuation.resume(throwing: CocoaError(.featureUnsupported)) }
                })
                if !launched {
                    voiceTurns.removeValue(forKey: owner)
                    continuation.resume(throwing: CocoaError(.featureUnsupported))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.voiceTurns[owner] == token else { return }
                self?.stopTask(owner)
            }
        }
        try Task.checkCancellation()
        return answer
    }

    func deviceHistoryOffers(shared: Set<UUID>? = nil) -> [DeviceHistoryOffer] {
        guard isReady, !isTerminating else { return [] }
        return conversations.compactMap { task in
            guard task.isVisibleInOrdinaryList, shared?.contains(task.id) != false else { return nil }
            let title = String(SecretRedactor.redact(task.title).prefix(256))
            guard !title.isEmpty else { return nil }
            return DeviceHistoryOffer(id: task.id, title: title)
        }
    }

    func exportDeviceHistory(_ id: UUID, version: Int = 1) async throws -> Data {
        guard isReady, !isTerminating, let runtime, let release = admit() else { throw CocoaError(.userCancelled) }
        defer { release() }
        do {
            return try await runtime.deviceHistory(conversationID: id, version: version).encoded()
        } catch DeviceConversationHistoryError.sizeLimit {
            throw DeviceHistorySyncError.tooLarge
        }
    }

    func exportDeviceHistoryPage(_ id: UUID, after: String?, through: Int64?, version: Int = 1) async throws -> DeviceHistoryPage {
        guard isReady, !isTerminating, let runtime, let release = admit() else { throw CocoaError(.userCancelled) }
        defer { release() }
        do {
            let page = try await runtime.deviceHistoryPage(conversationID: id, after: after, through: through, version: version)
            return .init(archive: page.archive, nextCursor: page.nextCursor, through: page.through, hasMore: page.hasMore)
        } catch DeviceConversationHistoryError.sizeLimit {
            throw DeviceHistorySyncError.tooLarge
        } catch DeviceConversationHistoryError.cursorExpired {
            throw DeviceHistorySyncError.cursorExpired
        }
    }

    func receivedDeviceHistoryCursor(from peerID: String, conversationID id: UUID) async throws -> String? {
        guard isReady, !isTerminating, let runtime, liveRuns[id] == nil,
              !changingTasks.contains(id), let release = admit() else { throw DeviceHistorySyncError.busy }
        defer { release() }
        return try await runtime.deviceHistoryCursor(from: peerID, conversationID: id)
    }

    func exportDeviceAttachment(_ owner: UUID, id: UUID, offset: Int64, count: Int) async throws -> Data {
        guard isReady, !isTerminating, !changingTasks.contains(owner), let runtime, let deviceAttachmentFiles,
              let release = admit() else { throw DeviceHistorySyncError.busy }
        defer { release() }
        guard let reference = try await runtime.deviceHistoryAttachment(conversationID: owner, id: id) else {
            throw DeviceHistorySyncError.notShared
        }
        return try await deviceAttachmentFiles.chunk(of: reference, offset: offset, count: count)
    }

    func pendingDeviceAttachments(_ id: UUID) async throws -> [DeviceAttachmentRestore.Item] {
        guard isReady, !isTerminating, let runtime, let release = admit() else { throw DeviceHistorySyncError.unavailable }
        defer { release() }
        return try await runtime.pendingDeviceHistoryAttachments(conversationID: id).compactMap { reference in
            guard let messageID = reference.messageID, !reference.sha256.isEmpty else { return nil }
            return .init(attachmentID: reference.id, messageID: messageID, kind: reference.kind == .image ? .image : .file,
                         displayName: reference.displayName, byteCount: reference.byteCount, digest: reference.sha256)
        }
    }

    func restoreDeviceAttachment(_ owner: UUID, item: DeviceAttachmentRestore.Item, data: Data) async throws -> Bool {
        guard isReady, !isTerminating, !changingTasks.contains(owner), liveRuns[owner] == nil,
              let runtime, let deviceAttachmentFiles, let release = admit() else { throw DeviceHistorySyncError.busy }
        changingTasks.insert(owner)
        defer {
            changingTasks.remove(owner)
            release()
        }
        guard let reference = try await runtime.deviceHistoryAttachment(conversationID: owner, id: item.attachmentID),
              reference.storage == .none, reference.messageID == item.messageID,
              reference.sha256 == item.digest, reference.byteCount == data.count else { return false }
        let name = try await deviceAttachmentFiles.store(data, matching: reference)
        try Task.checkCancellation()
        return try await runtime.restoreDeviceHistoryAttachment(conversationID: owner, attachmentID: item.attachmentID,
                                                                 messageID: item.messageID, digest: item.digest, relativePath: name)
    }

    func receiveDeviceHistory(_ id: UUID, _ data: Data, from peerID: String? = nil, nextCursor: String? = nil) async throws -> Int {
        guard isReady, !isTerminating, let runtime, liveRuns[id] == nil,
              !changingTasks.contains(id), let release = admit() else {
            throw DeviceHistorySyncError.busy
        }
        changingTasks.insert(id)
        defer {
            changingTasks.remove(id)
            release()
        }
        let history = try DeviceConversationHistory(data: data)
        guard history.id == id else { throw DeviceHistorySyncError.invalidResponse }
        do {
            try Task.checkCancellation()
            let result = try await runtime.importDeviceHistory(history, sourcePeerID: peerID, nextCursor: nextCursor)
            return result.addedMessages
        } catch DeviceConversationHistoryError.messageConflict {
            throw DeviceHistorySyncError.conflict
        }
    }

    func refreshReceivedDeviceHistory(_ id: UUID) async {
        // A cancelled transfer can still have committed pages to show.
        await Task { @MainActor [weak self] in
            guard let self, isReady, !isTerminating, let runtime, let release = admit() else { return }
            defer { release() }
            let selection = historySelection
            do {
                try await reloadConversations(using: runtime)
                if selectedID == id, historySelection == selection, liveRuns[id] == nil {
                    try await refreshTranscript(for: id, runtime: runtime)
                }
            } catch {
                if !isTerminating, historySelection == selection {
                    notice = String(localized: "mac.deviceSync.readBackFailed")
                }
            }
        }.value
    }

    private func checkResultFileScope(_ access: MacResultFileScope, scope: String) throws {
        guard isReady, !isTerminating, let sync = deviceHistorySync, sync.enabled, sync.networkRoles.executor,
              access.permits(scope, projects: workspaces, grant: { sync.taskProject($0, for: $1) })
        else { throw DeviceHistorySyncError.notShared }
    }

    /// The paired-device transport is given only the root of this saved
    /// local task. It keeps the bookmark and activity lease for each transfer.
    func acquireDeviceWorkspaceRoot(
        _ id: UUID,
        receiving: Bool,
        resultFile: MacResultFileScope? = nil,
        terminalsAreBusy: @escaping @MainActor @Sendable (Set<UUID>) -> Bool
    ) async throws -> DeviceWorkspaceRoot {
        guard isReady, !isTerminating, let runtime, let release = admit() else {
            throw DeviceHistorySyncError.unavailable
        }
        do {
            guard let binding = try await runtime.deviceWorkspaceBinding(for: id, createIfMissing: receiving) else {
                throw DeviceHistorySyncError.unavailable
            }
            let record = binding.record
            if let resultFile {
                guard !receiving, resultFile.matches(record) else { throw DeviceHistorySyncError.notShared }
            }
            if receiving { try checkDeviceWorkspaceIdle(binding.taskIDs, terminalsAreBusy: terminalsAreBusy) }
            let url: URL
            if record.kind == .privateTask {
                let path = record.internalRelativePath?.split(separator: "/", omittingEmptySubsequences: false) ?? []
                guard path.count == 2, path[0] == "PrivateTasks", UUID(uuidString: String(path[1])) == id else {
                    throw DeviceHistorySyncError.unavailable
                }
                url = try MacAgentWorkspaceTools.resolvePrivateTaskRoot(record, base: personalTaskLeaseBase)
            } else {
                var stale = false
                url = try URL(resolvingBookmarkData: record.rootBookmark,
                              options: [.withSecurityScope, .withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
                guard !stale else { throw DeviceHistorySyncError.unavailable }
            }

            let scoped = record.kind == .project && url.startAccessingSecurityScopedResource()
            let root = url.resolvingSymlinksInPath()
            guard let identity = DesignFreezeRegistry.fileIdentity(of: root) else {
                if scoped { url.stopAccessingSecurityScopedResource() }
                throw DeviceHistorySyncError.unavailable
            }
            let scope = FloeDigest.sha256Hex(Data("\(record.id)\0\(root.path)\0\(identity.device):\(identity.inode)".utf8))
            if let resultFile {
                do { try checkResultFileScope(resultFile, scope: scope) }
                catch {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                    throw error
                }
            }
            return .init(scope: scope, url: root, guardCurrent: { [weak self] in
                guard let self,
                      let live = try await runtime.deviceWorkspaceBinding(for: id),
                      live.record.id == record.id,
                      live.record.kind == record.kind,
                      live.record.internalRelativePath == record.internalRelativePath,
                      live.record.rootBookmark == record.rootBookmark,
                      let pinned = DesignFreezeRegistry.fileIdentity(of: root),
                      pinned.device == identity.device, pinned.inode == identity.inode else {
                    throw DeviceHistorySyncError.notShared
                }
                if let resultFile { try await self.checkResultFileScope(resultFile, scope: scope) }
                if receiving { try await self.checkDeviceWorkspaceIdle(live.taskIDs, terminalsAreBusy: terminalsAreBusy) }
            }, mutate: { path, operation in
                let lock = ManagedFileMutationLock.shared
                lock.lock()
                defer { lock.unlock() }
                guard DesignFreezeRegistry.shared.protection(for: path) == nil else { throw DeviceHistorySyncError.busy }
                try operation()
            }, release: {
                if scoped { url.stopAccessingSecurityScopedResource() }
                Task { @MainActor in release() }
            })
        } catch {
            release()
            throw error
        }
    }

    private func checkDeviceWorkspaceIdle(_ taskIDs: Set<UUID>,
                                          terminalsAreBusy: @MainActor @Sendable (Set<UUID>) -> Bool) throws {
        guard !isTerminating, !hasPendingWorkspaceFileChanges,
              taskIDs.isDisjoint(with: liveRuns.keys),
              taskIDs.isDisjoint(with: changingTasks),
              !liveRuns.values.contains(where: { $0.handle == nil }),
              !terminalsAreBusy(taskIDs) else { throw DeviceHistorySyncError.busy }
    }

    func refreshReceivedDeviceWorkspace(_ id: UUID) async {
        guard isReady, !isTerminating, let runtime, let release = admit() else { return }
        defer { release() }
        let selection = historySelection
        guard let record = try? await runtime.workspaceForConversation(id), !isTerminating else { return }
        if selectedID == id, historySelection == selection {
            selectedConversationWorkspace = record
        }
        workspaceRevision = UUID()
    }

    private static func skillTools(for service: MacWorkbenchSkillsService, allowsNetwork: Bool) -> [AnyAgentTool] {
        let manager = service.makeManager()
        let catalog = allowsNetwork ? service.makeCatalogProvider() : nil
        return [
            AnyAgentTool(SkillListTool(manager: manager)),
            AnyAgentTool(SkillSearchTool(manager: manager, catalog: catalog)),
            AnyAgentTool(SkillReadTool(manager: manager, catalog: catalog)),
            AnyAgentTool(SkillManageTool(manager: manager))
        ]
    }

    func isCompletedScheduleRun(_ id: UUID) async throws -> Bool {
        try await runtime?.isCompletedScheduleRun(id) == true
    }

    /// Exact run/model target for the independent context-usage observer.
    /// `selection` is the `historySelection` fence at read time so a late
    /// result from a replaced conversation selection is discarded.
    struct ContextUsageTarget: Equatable, Sendable {
        let conversationID: UUID
        let runID: UUID?
        let modelID: UUID?
        let modelName: String?
        let contextWindowTokens: Int
        let isRunning: Bool
        let selection: UUID
    }

    struct ContextUsageSession {
        let target: ContextUsageTarget
        let handle: FloeMacSelfSessionHandle?
    }

    private func contextModel(for id: UUID) -> ModelProfile? {
        guard selectedID == id else { return nil }
        let lastRun = transcriptRuns.max { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
        let modelID = liveRuns[id]?.modelID ?? lastRun?.modelID
        if let modelID {
            return taskModelChoices.first { $0.model.id == modelID }?.model
                ?? providers.first { $0.model.id == modelID }?.model
        }
        return composerProvider?.model
    }

    func hasContextWindow(for id: UUID) -> Bool {
        (contextModel(for: id)?.limits.contextTokens ?? 0) > 0
    }

    /// Synchronous, side-effect-free description of the conversation's live
    /// run (when present) or latest persisted run. The independent usage view
    /// keys its observation task on this value; it never touches `@Published`
    /// state, so observing usage cannot invalidate `MacWorkspaceRootView`.
    func contextUsageSession(for id: UUID) -> ContextUsageSession? {
        guard selectedID == id, !isTerminating,
              let model = contextModel(for: id), model.limits.contextTokens > 0 else { return nil }
        let liveRun = liveRuns[id]
        let handle = liveRun?.handle
        let lastRun = transcriptRuns.max { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
        let runID = handle?.identity.runID ?? lastRun?.id
        let runModelID = transcriptRuns.first(where: { $0.id == runID })?.modelID
        let target = ContextUsageTarget(
            conversationID: id,
            runID: runID,
            modelID: liveRun?.modelID ?? runModelID ?? model.id,
            modelName: model.displayName,
            contextWindowTokens: model.limits.contextTokens,
            isRunning: liveRun != nil,
            selection: historySelection
        )
        return ContextUsageSession(target: target, handle: handle)
    }

    /// Reads existing persisted `RunUsageRecord` rows once for the exact
    /// target. Returns `nil` (never a fabricated empty array) when the read
    /// fails or the selection/run fence moved on while SQLite was in flight.
    func readPersistedContextUsage(for target: ContextUsageTarget) async -> [RunUsageRecord]? {
        guard !isTerminating, selectedID == target.conversationID,
              historySelection == target.selection else { return nil }
        guard let runID = target.runID else { return [] }
        guard let runtime else { return nil }
        do {
            let records = try await runtime.runUsage(runID: runID)
            guard !Task.isCancelled, !isTerminating, selectedID == target.conversationID,
                  historySelection == target.selection else { return nil }
            return records
        } catch {
            return nil
        }
    }

    /// One-shot full-field summary for callers outside the live observer.
    /// Live streaming observation is owned by `MacContextUsageModel`.
    func contextUsage(for id: UUID) async -> ThreadUsageSummary? {
        guard let session = contextUsageSession(for: id) else { return nil }
        let records = await readPersistedContextUsage(for: session.target) ?? []
        var streamedTail = ""
        var running = false
        if session.target.isRunning, let handle = session.handle,
           let snapshot = await handle.snapshot(), !snapshot.isTerminal {
            streamedTail = snapshot.assistantTextTail
            running = true
        }
        guard !Task.isCancelled, selectedID == id, historySelection == session.target.selection else { return nil }
        return MacContextUsageMath.summary(
            contextWindowTokens: session.target.contextWindowTokens,
            records: records,
            isRunning: running,
            streamedText: streamedTail
        )
    }
    #endif

    /// `queuedAttachments` carries the durable refs of a queued row being
    /// launched: they reach the session request directly, so draining the
    /// queue for one task never touches (or leaks through) the visible
    /// task's staged composer strip.
    private struct NetworkLaunch {
        let task: UUID
        let run: UUID
        let files: Bool
        let authorized: @MainActor @Sendable () async -> Bool
        let didStart: @MainActor (Bool) -> Void
        var webAdmission: (@MainActor @Sendable () -> Bool)? = nil
    }

    private func beginSend(_ text: String, runtime: FloeMacSelfRuntime,
                            provider: FloeMacSelfProviderBinding,
                            workspaceID: UUID? = nil, mode: HostAgentMode = .chat, criterion: String = "",
                            acceptedPlan: PlanConfirmationSnapshot? = nil, resumingGoal: Bool = false,
                            continuingFromHistory: Bool = false, checkpointRunID: UUID? = nil, resumeModelID: UUID? = nil, continuingAnswer: Bool = false,
                            queued: PendingUserInput? = nil, queuedGoal: ConversationGoal? = nil,
                            automaticGoal: (predecessor: UUID, goal: ConversationGoal)? = nil,
                            queuedAttachments: [HostAgentAttachmentDraft] = [],
                            scheduled: ScheduledRun? = nil, network: NetworkLaunch? = nil,
                            onAdmitted: (() -> Void)? = nil,
                            onVoiceReply: ((String?) -> Void)? = nil) -> Bool {
        #if FLOE_UNIFIED_MAC
        let auxRoutes = auxiliaryRoutes(for: provider)
        let titleHelper = auxiliaryText(for: provider)
        #else
        let auxRoutes = FloeMacSelfAuxiliaryRoutes()
        #endif
        let independent = scheduled != nil || network != nil
        let currentID = !independent ? automaticGoal?.goal.conversationID ?? queued?.conversationID ?? selectedID : nil
        #if FLOE_UNIFIED_MAC
        // A draft keeps its persisted stable task UUID, so its personal
        // safe-files root is the same one the file panes showed before the
        // first send; a saved task (or queued input) always uses its own id.
        let taskID = network?.task ?? scheduled?.occurrence.id ?? currentID ?? draftTaskID
        #else
        let taskID = currentID ?? UUID()
        #endif
        let originSelection = historySelection
        guard (queued != nil || automaticGoal != nil || independent ? liveRuns[taskID] == nil : !isSending),
              !isTerminating, !changingTasks.contains(taskID) else { return false }
        let attachmentDraftID = attachmentDraftKey(for: currentID)
        let currentGoal = automaticGoal?.goal ?? queuedGoal ?? (mode == .goal && criterion.isEmpty && goal?.conversationID == currentID
            && goal?.status.isTerminal == false ? goal : nil)
        var criteria: [String] = []
        if mode == .goal, currentGoal == nil, acceptedPlan == nil, !resumingGoal {
            criteria = criterion.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if criteria.isEmpty { criteria = [String(localized: "mac.agent.defaultGoalCriterion")] }
        }
        let goalCriteria = criteria
        let selectedProject = workspaces.first { $0.id == workspaceID && $0.kind == .project }
        #if FLOE_UNIFIED_MAC
        let scheduledPolicy = scheduled?.schedule.permissionJSON.flatMap { try? JSONDecoder().decode(DraftTaskPolicy.self, from: Data($0.utf8)) }
        let initialPolicy = network != nil ? DraftTaskPolicy(approvalMode: .ask) : scheduled == nil ? DraftTaskPolicy(approvalMode: draftApprovalMode ?? defaultApprovalMode)
            : scheduledPolicy ?? DraftTaskPolicy()
        guard !savingApprovalMode, !savingChatReasoning else { return false }
        let draftReasoning: ChatReasoningPreference? = currentID == nil && scheduled == nil && mode == .chat ? chatReasoning : nil
        let acceptsQuestions = true
        #else
        let draftReasoning: ChatReasoningPreference? = nil
        let acceptsQuestions = false
        #endif
        // Agent and Plan mode no longer require an explicit project: an
        // ordinary personal conversation gets its own durable safe-files
        // root instead (below), so nothing here blocks the send.
        guard let release = admit() else { return false }
        #if !FLOE_UNIFIED_MAC
        if currentID == nil { newDraftRunID = taskID }
        #endif
        let pendingPrompt = acceptedPlan == nil && checkpointRunID == nil ? text : nil
        liveRuns[taskID] = LiveRun(prompt: pendingPrompt, mode: mode, modelID: provider.model.id)
        // A live run for this task becomes the sole authority for its question
        // card, even before its handle lands; any durable restored card for an
        // earlier run steps aside.
        restoredQuestions.removeValue(forKey: taskID)
        if selectedID == currentID, !independent {
            notice = nil
            rejectedPrompt = nil
            #if FLOE_UNIFIED_MAC
            showsModelSettingsForFailure = false
            #endif
        }
        let drafts = onVoiceReply != nil || continuingFromHistory || resumingGoal || acceptedPlan != nil || automaticGoal != nil || independent ? []
            : (queued != nil ? queuedAttachments : stagedAttachments)
        // Bind delegation to the same durable run as plan execution, queued
        // input, or a manually started round.
        let delegationRunID: UUID? = mode == .agent || mode == .goal
            ? (checkpointRunID ?? acceptedPlan?.executionRunID ?? queued?.id ?? scheduled?.occurrence.id ?? network?.run ?? UUID()) : nil
        #if FLOE_UNIFIED_MAC
        let readOnly = mode == .plan || !allowsWorkspaceWrites
        let finalReview = mode != .chat && mode != .plan && verifyAgentAnswers
        #else
        let finalReview = false
        #endif
        Task {
            var admitted = false
            defer { if !admitted { network?.didStart(false) } }
            var finishedNormally = false
            var voiceAnswer: String?
            #if FLOE_UNIFIED_MAC
            var nextGoalRound: (predecessor: UUID, goal: ConversationGoal)?
            #endif
            defer {
                #if !FLOE_UNIFIED_MAC
                if newDraftRunID == taskID { newDraftRunID = nil }
                #endif
                liveSnapshotVersions.removeValue(forKey: taskID)
                liveRuns.removeValue(forKey: taskID)
                onVoiceReply?(voiceAnswer)
                #if FLOE_UNIFIED_MAC
                shellOutputByConversation.removeValue(forKey: taskID)
                if (finishedNormally && queuedInputs[taskID]?.isEmpty == false) || (queued != nil && !admitted) {
                    Task {
                        if let queued, !admitted, let store = try? await runtime.runningInputStore() {
                            try? await store.restoreQueued(id: queued.id)
                        }
                        if finishedNormally { await startNextQueued(taskID) }
                        else { await refreshQueue(taskID) }
                    }
                }
                #endif
                if let delegationRunID {
                    Task {
                        await self.childSubagents.release(runID: delegationRunID)
                        release()
                        #if FLOE_UNIFIED_MAC
                        if let nextGoalRound { self.startAutomaticGoalRound(nextGoalRound, provider: provider, runtime: runtime) }
                        #endif
                    }
                } else {
                    release()
                }
            }
            do {
                let tools: FloeMacSelfToolBinding?
                #if FLOE_UNIFIED_MAC
                let taskPolicy: TaskPolicy
                if let currentID { taskPolicy = try await runtime.taskPolicy(conversationID: currentID) }
                else {
                    taskPolicy = TaskPolicy(conversationID: taskID, approvalMode: initialPolicy.approvalMode.rawValue,
                                            recoveryPolicy: initialPolicy.recoveryPolicy, notificationPolicy: initialPolicy.notificationPolicy)
                }
                let approvalMode = taskPolicy.effectiveApprovalMode(defaultMode: defaultApprovalMode)
                let launchPolicy = DraftTaskPolicy(approvalMode: approvalMode, recoveryPolicy: taskPolicy.recoveryPolicy,
                                                   notificationPolicy: taskPolicy.notificationPolicy)
                liveRuns[taskID]?.usesDefaultApproval = taskPolicy.approvalMode == nil
                liveRuns[taskID]?.notificationPolicy = taskPolicy.notificationPolicy
                let project: WorkspaceRecord?
                let durablePersonal: WorkspaceRecord?
                if let currentID {
                    let owner = try await runtime.workspaceForConversation(currentID)
                    if let queued, owner?.id != queued.workspaceID { throw CocoaError(.userCancelled) }
                    if let owner, owner.kind == .project {
                        project = owner
                        durablePersonal = nil
                    } else {
                        // Ordinary personal conversation: its durable owner
                        // is the per-task private workspace (nil only for a
                        // legacy ownerless row, which stays tool-free rather
                        // than ever binding a shared parent).
                        project = nil
                        durablePersonal = owner
                    }
                } else {
                    project = selectedProject
                    durablePersonal = nil
                }
                // The workspace that tools bind to: the explicit project when
                // there is one, otherwise the per-task personal workspace.
                // Agent/Plan always need it; Goal uses it when present; chat
                // binds it only when the model actually offers tools.
                let toolWorkspace: WorkspaceRecord?
                if project != nil {
                    toolWorkspace = project
                } else if mode != .chat || provider.model.capabilities.contains(.tools) {
                    if let currentID {
                        toolWorkspace = durablePersonal
                    } else {
                        // First launch of a personal draft: materialize the
                        // durable per-task row (keyed by the draft's stable
                        // UUID) so the binding and the launch transaction
                        // agree on the exact owner.
                        toolWorkspace = try await runtime.ensurePersonalWorkspace(
                            conversationID: taskID,
                            title: Self.initialTaskTitle(text, provider: provider)
                        )
                    }
                } else {
                    toolWorkspace = nil
                }
                let delegationRegistry = delegationRunID == nil || network != nil ? nil : childSubagents.childRegistry
                var skillScope = MacWorkbenchSkillScope.none
                if let toolWorkspace, mode != .chat || provider.model.capabilities.contains(.tools) {
                    let grants = try await runtime.approvalGrantStore()
                    let conversations = network != nil || mode == .chat ? nil : try await runtime.conversationToolCapability()
                    let mediaEnabled = network == nil && !readOnly && (mode == .agent || mode == .goal)
                    let images = mediaEnabled ? taskImages?.taskTools(conversationID: taskID, autonomous: auxiliaryPreferences.autonomousImageRouting == true) : nil
                    var videoTools: [AnyAgentTool] = []
                    if mediaEnabled, let taskVideos {
                        videoTools = MacTaskVideoTools.make(service: taskVideos, conversationID: taskID,
                                                          workspace: toolWorkspace, privateTaskRootBase: personalTaskLeaseBase) { owner, attachment in
                            guard owner == taskID else { return nil }
                            return try await runtime.conversationAttachment(id: attachment, conversationID: taskID)
                        }
                    }
                    var extensionTools: [AnyAgentTool] = []
                    var connectorBindings: [String: MacWorkbenchConnectorToolBinding] = [:]
                    var connectorOrigins: [String: MacWorkbenchConnectorToolOrigin] = [:]
                    if network == nil, mode != .chat, let workbenchSkills {
                        extensionTools = Self.skillTools(for: workbenchSkills, allowsNetwork: taskPolicy.networkAllowed != false)
                    }
                    if network == nil, !readOnly, mode != .chat, let connectors = workbenchConnectors {
                        let published = connectors.publishedTools
                        connectorOrigins = connectors.toolOrigins
                        for tool in published {
                            if let binding = connectors.binding(for: tool.descriptor.name),
                               binding.descriptorIdentity == tool.descriptor.authorizationIdentity {
                                connectorBindings[tool.descriptor.name] = binding
                            }
                        }
                        extensionTools.append(contentsOf: published)
                    }
                    let memory = network == nil ? try await runtime.memoryLibrary() : nil
                    let binding = try MacAgentWorkspaceTools.binding(workspace: toolWorkspace,
                        privateTaskRootBase: personalTaskLeaseBase, runOutputArtifactRoot: runOutputArtifactRoot, readOnly: readOnly,
                        chatOnly: mode == .chat, deviceFiles: network?.files, deviceAuthorization: network?.authorized,
                        allowPublicFetch: network?.webAdmission == nil,
                        taskPolicy: taskPolicy, delegationRegistry: delegationRegistry,
                        search: webSearch.access, conversations: conversations,
                        imageInspectionAvailable: provider.model.capabilities.contains(.vision) || auxRoutes.vision != nil,
                        imageTools: images, videoTools: videoTools,
                        browserTools: { root in network == nil ? self.makeTaskBrowserTools?(taskID, root) ?? [] : [] },
                        computerUseBackend: computerUseBackend,
                        extensionTools: extensionTools,
                        memoryTools: memory?.tools(conversationID: taskID,
                            workspaceID: toolWorkspace.kind == .project ? toolWorkspace.id : nil, allowWrites: !readOnly) ?? [],
                        observeShellOutput: { [weak self] update in await self?.receiveShellOutput(update) }
                    ) { root, identities in
                        let context = MacProjectApprovalContext(grants: grants, workspaceID: toolWorkspace.id,
                            conversationID: taskID, root: root, identities: identities,
                            primaryIsOnDevice: provider.provider.id == ProviderProfile.onDeviceProviderID,
                            networkStatus: self.networkStatus, connectorBindings: connectorBindings)
                        self.liveRuns[taskID]?.approvalContext = context
                        self.liveRuns[taskID]?.approvalMode = approvalMode
                        if network != nil { return HumanApprovalPolicy() }
                        return context.policy(approvalMode, reviewer: self.reviewer)
                    }
                    #if FLOE_MAC_HOST_SMOKE
                    if vault == nil, network != nil, text == "QA-READ-ONLY" {
                        smokeDeviceToolNames = binding.allowedToolNames
                    }
                    #endif
                    tools = binding.allowedToolNames.isEmpty ? nil : binding
                    var extensionApprovals: [String: HostExtensionApproval] = [:]
                    for tool in extensionTools where binding.allowedToolNames.contains(tool.descriptor.name) {
                        let descriptor = tool.descriptor
                        let origin = connectorOrigins[descriptor.name]
                        let connectorTool = origin.map { String(SecretRedactor.redact($0.remoteName).prefix(128)) }
                        let target = origin.map {
                            let name = String(SecretRedactor.redact($0.serverName).prefix(128))
                            return $0.host.map { "\(name) (\($0))" } ?? name
                        }
                        extensionApprovals[descriptor.name] = .init(
                            title: connectorTool.map { MacPermissionsText.t("调用 \($0)", "Run \($0)") }
                                ?? MacPermissionsText.t("管理技能", "Manage Skill"),
                            target: target,
                            riskLabels: Set(descriptor.riskLabels.map(\.rawValue)),
                            changesState: descriptor.isSideEffecting
                        )
                    }
                    liveRuns[taskID]?.extensionApprovals = extensionApprovals
                    if binding.allowedToolNames.contains(SkillReadTool.name), let workbenchSkills {
                        skillScope = await workbenchSkills.runtimeScope()
                    }
                } else {
                    tools = nil
                }
                if network == nil, let delegationRunID, let tools {
                    // Bind the child runner before the session can dispatch so
                    // the first provider turn already sees its delegation
                    // handlers; released in the defer below. The child
                    // inherits the run's effective tool universe; per-call
                    // authority comes from the session runtime's canonical
                    // dispatcher (no Mac-side read-only allowlist).
                    try await childSubagents.bind(
                        runID: delegationRunID,
                        conversationID: taskID,
                        provider: provider,
                        projectExecutor: FloeMacPeerAwareToolExecutor(wrapping: tools.executor),
                        runtime: runtime
                    )
                }
                let runContext = FloeMacSelfRunContext(
                    deviceProjectTask: network != nil, workspaceName: toolWorkspace?.name,
                    activeSkillIDs: Set(skillScope.skillIDs.sorted().filter { $0.utf8.count <= 128 }.prefix(64)),
                    skillInstructions: skillScope.instructions.map { String(decoding: $0.utf8.prefix(8192), as: UTF8.self) }
                )
                #else
                let launchPolicy = DraftTaskPolicy()
                let toolWorkspace = selectedProject
                tools = nil
                let runContext = FloeMacSelfRunContext(workspaceName: toolWorkspace?.name)
                #endif
                let acceptedExecution: FloeMacSelfAcceptedPlanExecution?
                if let acceptedPlan, let currentID {
                    acceptedExecution = try await runtime.prepareAcceptedPlanExecution(acceptedPlan, conversationID: currentID)
                } else {
                    acceptedExecution = nil
                }
                let expectedGoal: FloeMacSelfExpectedGoal?
                if let goalID = acceptedExecution?.goalID, let revision = acceptedExecution?.goalRevision {
                    expectedGoal = .init(id: goalID, revision: revision)
                } else if let currentGoal {
                    expectedGoal = .init(id: currentGoal.id, revision: currentGoal.revision ?? 1)
                } else {
                    expectedGoal = nil
                }
                let request = FloeMacSelfSessionRequest(
                    conversationID: currentID,
                    newConversationID: currentID == nil ? taskID : nil,
                    workspaceID: tools == nil ? workspaceID : toolWorkspace?.id,
                    conversationTitle: scheduled?.schedule.title ?? (currentID == nil ? Self.initialTaskTitle(text, provider: provider) : ""),
                    goal: acceptedExecution?.goal ?? text,
                    mode: acceptedExecution?.conversationMode ?? mode.runtimeMode,
                    initialPolicy: launchPolicy,
                    runID: checkpointRunID ?? acceptedExecution?.runID ?? queued?.id ?? delegationRunID,
                    context: runContext,
                    attachments: drafts.map {
                        FloeMacSelfSessionAttachment(
                            id: $0.id,
                            kind: $0.kind == .image ? .image : .document,
                            displayName: $0.displayName,
                            uti: $0.uti,
                            byteCount: $0.byteCount,
                            sha256: $0.sha256,
                            bookmark: $0.bookmark
                        )
                    },
                    chatFastMode: mode == .chat,
                    chatReasoningPreference: draftReasoning,
                    allowsUserQuestions: acceptsQuestions,
                    verifyFinalAnswer: finalReview,
                    goalCriteria: goalCriteria,
                    reusingUserMessageID: acceptedExecution?.userMessageID,
                    expectedGoal: expectedGoal,
                    automaticGoalPredecessor: automaticGoal?.predecessor
                )
                guard liveRuns[taskID]?.stopping == false else {
                    #if FLOE_UNIFIED_MAC
                    if let scheduled { await taskSchedules.failLaunch(scheduled.occurrence, store: scheduled.store) }
                    #endif
                    return
                }
                if let network {
                    guard await network.authorized(), network.webAdmission?() != false else { return }
                }
                let handle: FloeMacSelfSessionHandle
                if resumingGoal {
                    handle = try await runtime.resumeGoalSession(request, provider: provider, tools: tools,
                                                                 auxiliary: auxRoutes, restoringCheckpoint: checkpointRunID != nil)
                } else if checkpointRunID != nil {
                    handle = try await runtime.resumeCheckpointSession(request, continuingAnswer: continuingAnswer, provider: provider, explicitModelID: resumeModelID, tools: tools, auxiliary: auxRoutes)
                } else {
                    handle = try await runtime.startSession(request, provider: provider, tools: tools, auxiliary: auxRoutes)
                }
                admitted = true
                let events = handle.events()
                var hasOriginSelection: Bool { !independent && selectedID == currentID && historySelection == originSelection }
                #if FLOE_UNIFIED_MAC
                if let scheduled {
                    await taskSchedules.bindLaunched(occurrence: scheduled.occurrence, runID: handle.identity.runID,
                                                     conversationID: taskID, store: scheduled.store, onBound: scheduled.onBound)
                    if taskPolicy.notificationPolicy.shouldNotifyStages {
                        let scheduleTitle = taskSchedules.records.first(where: { $0.id == scheduled.schedule.id })?.title
                        taskNotifications?.post(.started, taskID: taskID, key: handle.identity.runID.uuidString,
                                                title: scheduleTitle ?? notificationTaskTitle(taskID))
                    }
                }
                if let queued, let store = try? await runtime.runningInputStore() {
                    do { try await store.markConsumed(id: queued.id, runID: handle.identity.runID) }
                    catch { if selectedID == taskID { notice = String(localized: "mac.agent.queueUnavailable") } }
                    await refreshQueue(taskID)
                }
                if !continuingFromHistory, onVoiceReply == nil, automaticGoal == nil, queued == nil {
                    saveTaskMode(mode == .goal ? .agent : mode, for: taskID)
                }
                if currentID == nil, hasOriginSelection { draftMode = nil; draftApprovalMode = nil }
                #endif
                if !drafts.isEmpty,
                   loadAttachmentDraft.map({ $0(attachmentDraftID).map(\.id) == drafts.map(\.id) }) ?? true {
                    saveAttachmentDraft?(attachmentDraftID, [])
                    if hasOriginSelection, stagedAttachments == drafts { stagedAttachments = [] }
                }
                onAdmitted?()
                liveRuns[taskID]?.handle = handle
                network?.didStart(true)
                if acceptsQuestions { await refreshQuestionCard(for: taskID) }
                if liveRuns[taskID]?.stopping == true { cancelRun(handle, taskID: taskID) }
                let admittedOwner: WorkspaceRecord?
                if currentID == nil, hasOriginSelection, toolWorkspace == nil {
                    admittedOwner = try? await runtime.workspaceForConversation(handle.identity.conversationID)
                } else {
                    admittedOwner = toolWorkspace
                }
                if hasOriginSelection && currentID == nil {
                    selectedConversationWorkspace = admittedOwner
                    selectedID = handle.identity.conversationID
                    #if FLOE_UNIFIED_MAC
                    admittedDraftID = handle.identity.conversationID
                    #endif
                }
                #if FLOE_UNIFIED_MAC
                if currentID == nil, cachedDraftTaskID == taskID { clearDraftTaskID() }
                #else
                if newDraftRunID == taskID { newDraftRunID = nil }
                #endif
                #if FLOE_UNIFIED_MAC
                if selectedID == taskID {
                    selectedTaskPolicy = taskPolicy
                    taskModelID = provider.model.id
                    failedRunID = nil
                    historyContinuation = nil
                }
                #endif
                let initialPhase = await handle.phase()
                liveRuns[taskID]?.phase = initialPhase
                try? await reloadConversations(using: runtime)
                #if FLOE_UNIFIED_MAC
                if selectedID == taskID {
                    try? await refreshTranscript(for: taskID, runtime: runtime, runID: handle.identity.runID,
                                                 updatedMessageID: acceptedExecution?.userMessageID)
                    if mode == .goal { await loadPlanning(conversationID: taskID, runtime: runtime) }
                }
                #endif
                await updateLiveRun(handle)
                var lastPaint = ContinuousClock.now
                for await event in events {
                    switch event {
                    case .harness(.answerDelta), .harness(.reasoningDelta):
                        guard visibleTaskID == taskID,
                              lastPaint.duration(to: .now) >= .milliseconds(33) else { continue }
                        lastPaint = .now
                        await updateLiveRun(handle)
                        continue
                    default: break
                    }
                    await updateLiveRun(handle)
                    let phase = await handle.phase()
                    if liveRuns[taskID]?.phase != phase { liveRuns[taskID]?.phase = phase }
                    switch event {
                    case .harness(.planChanged), .harness(.goalChanged):
                        await loadPlanning(conversationID: handle.identity.conversationID, runtime: runtime)
                    #if FLOE_UNIFIED_MAC
                    case .harness(.approvalReviewChanged(let review)):
                        let key = review.callID ?? review.toolName
                        if review.isEvaluating { liveRuns[taskID]?.reviewingCalls.insert(key) }
                        else { liveRuns[taskID]?.reviewingCalls.remove(key) }
                    case .harness(.toolLifecycle(let event)):
                        updateToolActivity(event, runID: handle.identity.runID)
                        await refreshTranscriptEvents(runID: handle.identity.runID, conversationID: taskID, runtime: runtime)
                    case .harness(.approvalRequested):
                        if liveRuns[taskID]?.notificationPolicy.shouldNotifyApproval == true, let approval = liveRuns[taskID]?.approval {
                            taskNotifications?.post(.approval, taskID: taskID, key: "\(handle.identity.runID)-\(approval.callID)",
                                                    title: notificationTaskTitle(taskID))
                        }
                        await refreshTranscriptEvents(runID: handle.identity.runID, conversationID: taskID, runtime: runtime)
                    case .harness(.approvalResolved):
                        await refreshTranscriptEvents(runID: handle.identity.runID, conversationID: taskID, runtime: runtime)
                    case .harness(.userInputConsumed(let receipt)):
                        if selectedID == taskID, receipt.runID == handle.identity.runID {
                            let showedMessage = (try? await showConsumedSteer(receipt, in: taskID, runtime: runtime)) == true
                            if !showedMessage {
                                try? await refreshTranscript(for: taskID, runtime: runtime, runID: receipt.runID)
                            }
                        }
                        await refreshQueue(taskID)
                    #endif
                    default:
                        break
                    }
                }
                let terminal = await handle.waitForTerminal()
                finishedNormally = terminal?.confirmed == true && terminal?.outcome == .completed && liveRuns[taskID]?.stopping != true
                if onVoiceReply != nil, finishedNormally, let terminal {
                    voiceAnswer = try? await runtime.voiceFinalAnswer(terminal)
                }
                #if FLOE_UNIFIED_MAC
                if let terminal, terminal.runID == handle.identity.runID, terminal.conversationID == taskID {
                    if remoteTerminals.count >= 512, let oldest = remoteTerminals.min(by: {
                        $0.value.finishedAt < $1.value.finishedAt
                    }) { remoteTerminals[oldest.key] = nil }
                    remoteTerminals[taskID] = .init(receipt: terminal, startedAt: liveRuns[taskID]?.startedAt ?? Date(),
                                                     finishedAt: terminal.durableEndedAt ?? Date())
                }
                endTaskBrowserRun?(handle.identity.runID)
                if let scheduled {
                    await taskSchedules.finishRun(scheduled.occurrence, terminal: terminal, store: scheduled.store)
                } else if finishedNormally {
                    await taskSchedules.upstreamCompleted(handle.identity.runID)
                }
                notifyTerminal(terminal, taskID: taskID)
                if finishedNormally, currentID == nil, scheduled == nil, let titleHelper, providers.contains(where: { $0.model.id == provider.model.id }) {
                    scheduleTaskTitle(taskID, prompt: text, helper: titleHelper, primary: provider, runtime: runtime)
                }
                await loadToolActivity(runID: handle.identity.runID, conversationID: handle.identity.conversationID,
                                       runtime: runtime)
                #endif
                #if FLOE_MAC_HOST_SMOKE
                if vault == nil {
                    smokeRunDiagnostics.append("\(mode.rawValue): \(String(describing: terminal?.outcome))")
                    if terminal?.confirmed != true {
                        smokeRunDiagnostics.append("Unconfirmed terminal \(terminal?.durableRunState ?? "-"): \(terminal?.unconfirmedReason ?? "-")")
                    }
                    if terminal?.outcome == .failed || terminal?.outcome == .blocked,
                       let events = try? await handle.durableEvents(limit: 100) {
                        smokeRunDiagnostics.append(contentsOf: events.suffix(8).map(\.payloadJSON))
                    }
                }
                #endif
                #if FLOE_UNIFIED_MAC
                await refreshQueue(taskID)
                #endif
                if selectedID == taskID {
                    #if FLOE_UNIFIED_MAC
                    try? await refreshTranscript(for: taskID, runtime: runtime, runID: handle.identity.runID)
                    #else
                    let selection = historySelection
                    if let page = try? await runtime.conversationMessagePage(conversationID: taskID),
                       selectedID == taskID, selection == historySelection {
                        applyHistory(page, retainingVisibleHistory: true)
                    }
                    #endif
                    if mode == .plan || mode == .goal {
                        await loadPlanning(conversationID: taskID, runtime: runtime)
                    }
                }
                try? await reloadConversations(using: runtime)
                if tools != nil, let records = try? await runtime.workspaces() {
                    workspaces = records
                    workspaceRevision = UUID()
                }
                if let stream = liveRuns[taskID]?.stream, !stream.content.answer.isEmpty {
                    stream.content.answer = ""
                }
                guard let terminal, terminal.confirmed else {
                    if terminal?.unconfirmedReason == "resumeNotDispatched" {
                        _ = try? await handle.close(allowUnconfirmed: true)
                        #if FLOE_UNIFIED_MAC
                        if selectedID == taskID, let run = try? await runtime.runRecord(runID: handle.identity.runID) {
                            await loadHistoryContinuation(run, runtime: runtime)
                        }
                        #endif
                        return
                    }
                    if selectedID == taskID { notice = String(localized: "host.chat.unconfirmed") }
                    return
                }
                _ = try await handle.close()
                #if FLOE_UNIFIED_MAC
                if mode == .goal, finishedNormally, liveRuns[taskID]?.stopping != true {
                    // The execution lease has retired. Review uses a separate
                    // model request without exposing the old approval surface.
                    liveRuns[taskID]?.handle = nil
                    let roundID = handle.identity.runID
                    let review = Task { [weak self] in
                        try? await runtime.reviewCompletedGoalRound(runID: roundID, conversationID: taskID,
                                                                   provider: provider) { [weak self] in
                            await MainActor.run {
                                self?.liveRuns[taskID]?.stopping == false && self?.isTerminating == false
                            }
                        }
                    }
                    goalReviews[taskID] = review
                    if let next = await review.value, liveRuns[taskID]?.stopping == false {
                        nextGoalRound = (roundID, next)
                    }
                    goalReviews.removeValue(forKey: taskID)
                    if liveRuns[taskID]?.stopping == true {
                        finishedNormally = false
                        if let completed = try? await runtime.runRecord(runID: roundID),
                           let saved = try? await runtime.goals(conversationID: taskID).first(where: { $0.id == completed.goalID }),
                           saved.status == .active || saved.status == .verifying {
                            _ = try? await runtime.setGoalPaused(conversationID: taskID, goalID: saved.id, expectedRevision: saved.revision ?? 1)
                        }
                    }
                    if selectedID == taskID { await loadPlanning(conversationID: taskID, runtime: runtime) }
                }
                // A manual schedule can open after preparation but before dispatch.
                if let scheduled, scheduled.occurrence.isManualRun, scheduled.occurrence.id == taskID,
                   terminal.outcome == .abortedBeforeDispatch, terminal.conversationID == taskID,
                   terminal.runID == handle.identity.runID, selectedID == taskID, notice == nil {
                    notice = MacPermissionsText.t(
                        "本次运行在发送前已中止，指令未发给模型。",
                        "This run stopped before the instruction was sent to the model.")
                }
                if selectedID == taskID, [.failed, .interrupted].contains(terminal.outcome),
                   let run = try await runtime.recentRuns(conversationID: taskID, limit: 1).first,
                   run.id == handle.identity.runID {
                    await loadHistoryContinuation(run, runtime: runtime)
                }
                #endif
                if selectedID == taskID && (terminal.outcome == .failed || terminal.outcome == .blocked) {
                    #if FLOE_UNIFIED_MAC
                    failedRunID = handle.identity.runID
                    #endif
                    if notice == nil { notice = String(localized: "host.chat.runFailed") }
                }
            } catch {
                #if FLOE_UNIFIED_MAC
                if let scheduled, !admitted { await taskSchedules.failLaunch(scheduled.occurrence, store: scheduled.store) }
                #endif
                // User input and provider errors can contain private material.
                // Show the action that failed and preserve the draft for retry.
                #if FLOE_MAC_HOST_SMOKE
                if vault == nil { smokeRunDiagnostics.append("\(mode.rawValue): \(error)") }
                #endif
                guard admitted ? selectedID == taskID : (!independent && selectedID == currentID && historySelection == originSelection) else {
                    return
                }
                if !admitted, queued == nil, acceptedPlan == nil, !resumingGoal, !continuingFromHistory { rejectedPrompt = text }
                if resumingGoal, !admitted {
                    notice = String(localized: "mac.agent.goalControlFailed")
                    await loadPlanning(conversationID: taskID, runtime: runtime)
                    return
                }
                switch error as? FloeMacSelfCoreError {
                case .attachmentUnavailable(let name):
                    notice = String(format: String(localized: "mac.workspace.documentChanged"), name)
                case .attachmentUnreadable(let name):
                    notice = String(format: String(localized: "mac.workspace.documentUnreadable"), name)
                default:
                    notice = checkpointRunID == nil ? String(localized: "host.chat.runFailed")
                        : String(localized: "mac.agent.checkpointUnavailable")
                }
            }
        }
        return true
    }

    #if FLOE_UNIFIED_MAC
    private func loadHistoryContinuation(_ run: RunRecord, runtime: FloeMacSelfRuntime) async {
        guard run.conversationID == selectedID, run.state != "completed" else { return }
        let selection = historySelection
        let action = try? await runtime.continuation(after: run.id, in: run.conversationID)
        guard historySelection == selection, selectedID == run.conversationID else { return }
        historyContinuation = action.map { (run: run, action: $0) }
        if run.state == "failed" { await loadProviderFailure(run, runtime: runtime, selection: selection) }
    }

    private var hasPendingTaskInspection: Bool {
        guard let id = notificationTaskID else { return false }
        return conversations.contains { $0.id == id && $0.isVisibleInOrdinaryList }
    }

    private func permitsAutomaticRecovery(for selection: UUID, action: FloeMacSelfContinuation) -> Bool {
        MacTaskInspection.permitsRecovery(
            origin: selection, current: historySelection, inspecting: scheduleInspectionSelection,
            notificationPending: hasPendingTaskInspection,
            alwaysRetry: selectedTaskPolicy?.recoveryPolicy == .alwaysRetry,
            resumesOriginal: action.resumesOriginalRun, awaitingApproval: action.pendingApproval != nil)
    }

    private func recoverSelectedSafePoint(for selection: UUID) async {
        guard !Task.isCancelled, let run = continuableRun, let action = historyContinuation?.action,
              permitsAutomaticRecovery(for: selection, action: action),
              attemptedSafeRecovery.insert(run.id).inserted else { return }
        await continueFromHistory(run, automaticSelection: selection)
        if liveRuns[run.conversationID] == nil { attemptedSafeRecovery.remove(run.id) }
    }

    private func notifyTerminal(_ receipt: FloeMacSelfTerminalReceipt?, taskID: UUID) {
        guard let receipt, receipt.confirmed,
              let policy = liveRuns[taskID]?.notificationPolicy else { return }
        let title = notificationTaskTitle(taskID)
        switch receipt.outcome {
        case .completed:
            if policy.shouldNotifyTerminal(succeeded: true) { taskNotifications?.post(.completed, taskID: taskID, key: receipt.runID.uuidString, title: title) }
        case .failed, .blocked, .interrupted, .abortedBeforeDispatch:
            if policy.shouldNotifyTerminal(succeeded: false) { taskNotifications?.post(.failed, taskID: taskID, key: receipt.runID.uuidString, title: title) }
        case .cancelled:
            if policy.shouldNotifyCancellation { taskNotifications?.post(.cancelled, taskID: taskID, key: receipt.runID.uuidString, title: title) }
        case .paused, .unknown: break
        }
    }

    /// Display title for a task notification body; nil keeps the generic
    /// honest body in `MacTaskNotifications`.
    private func notificationTaskTitle(_ taskID: UUID) -> String? {
        conversations.first(where: { $0.id == taskID }).map(\.title)
    }

    private func loadProviderFailure(_ run: RunRecord, runtime: FloeMacSelfRuntime, selection: UUID) async {
        guard let events = try? await runtime.recentRunEvents(runID: run.id, limit: 25) else { return }
        guard historySelection == selection, selectedID == run.conversationID else { return }
        let decoder = JSONDecoder()
        var failure: [String: String]?
        for event in events.reversed() where event.kind == .error || event.kind == .status {
            guard let fields = try? decoder.decode([String: String].self, from: Data(event.payloadJSON.utf8)) else { continue }
            if event.kind == .error, fields["kind"].flatMap(AgentEvent.NormalizedError.Kind.init(rawValue:)) != nil {
                failure = fields
                break
            }
            if event.kind == .status, fields["kind"] == "providerAttempt" {
                if fields["status"] == "completed" { return }
                if ["failed", "exhausted"].contains(fields["status"] ?? "") {
                    failure = fields
                    break
                }
            }
        }
        guard let failure else { return }
        let provider = accounts.first { $0.id == run.providerID }?.profile
        let status = failure["httpStatus"].flatMap(Int.init)
        let kind = (failure["errorKind"] ?? failure["kind"]).flatMap(AgentEvent.NormalizedError.Kind.init(rawValue:))
        let reason = failure["reason"] ?? failure["message"] ?? ""
        if let provider,
           (kind == .auth && status == 400 && ProviderBillingEndpoint.resolve(provider.baseURL) == .volcengineAgentPlan
            || ProviderConnectionProbe.isInactiveVolcenginePlan(provider: provider, status: status, body: reason)) {
            notice = ProviderConnectionProbe.inactiveVolcenginePlanMessage
        } else {
            switch kind {
            case .auth:
                notice = MacPermissionsText.t("供应商拒绝了当前凭据或模型访问权限。请检查 API 密钥和模型权限。",
                                              "The provider refused access. Check the API key and the model’s permissions.")
            case .rateLimited:
                notice = MacPermissionsText.t("供应商的额度或请求频率受限。请稍后重试，或切换模型。",
                                              "The provider is rate limited or out of quota. Try again later or change models.")
            case .contextOverflow:
                notice = MacPermissionsText.t("请求超过了模型的上下文上限。请缩短消息，或选择支持更长上下文的模型。",
                                              "The request exceeded the model’s context limit. Shorten the message or choose a model with a larger context window.")
            case .malformed where status == 404:
                notice = MacPermissionsText.t("供应商找不到模型或接口。请检查接口地址、协议和模型 ID。",
                                              "The provider could not find the model or endpoint. Check the endpoint, protocol and model ID.")
            case .network, .server:
                notice = MacPermissionsText.t("未能连接模型或供应商暂时不可用。可从已保存的任务继续。",
                                              "The model could not be reached or the provider is unavailable. You can continue from the saved task.")
            case .malformed:
                let reference = status.map { " (HTTP \($0))" } ?? ""
                notice = MacPermissionsText.t("供应商未接受请求\(reference)。请检查模型配置或选择另一个模型。",
                                              "The provider rejected the request\(reference). Check the model configuration or choose another model.")
            default:
                return
            }
        }
        showsModelSettingsForFailure = true
    }

    private var modelSelectionKey: String { "FloeMac.composerModel." + attachmentOwnerID.uuidString }
    private var explicitModelID: UUID? {
        preferences.string(forKey: modelSelectionKey).flatMap(UUID.init(uuidString:))
    }
    private var continuingRuns = Set<UUID>()

    func requestContinuation(_ run: RunRecord) {
        let selection = historySelection
        let requested = explicitModelID
        Task {
            guard historySelection == selection, requested == explicitModelID else { return }
            await continueFromHistory(run, requested: requested)
        }
    }

    func continueFromHistory(_ run: RunRecord, requested: UUID? = nil, automaticSelection: UUID? = nil) async {
        guard run == continuableRun, !continuingRuns.contains(run.id), let runtime, let release = admit() else { return }
        continuingRuns.insert(run.id)
        let initialModel = taskModelID
        defer { continuingRuns.remove(run.id); release() }
        let selection = historySelection
        do {
            let action = try await runtime.continuation(after: run.id, in: run.conversationID)
            guard !Task.isCancelled, historySelection == selection, run == continuableRun,
                  initialModel == taskModelID, requested == nil || requested == explicitModelID else { return }
            // The same selected task can become inspection-only while the original
            // continuation is being read. Explicit Continue retains its own checks.
            guard let action else { historyContinuation = nil; return }
            if let automaticSelection {
                guard permitsAutomaticRecovery(for: automaticSelection, action: action) else { return }
            }
            guard let config = try configuration(), taskModelID == nil || config.model.id == taskModelID,
                  !action.resumesOriginalRun || (config.model.id == run.modelID && config.profile.id == run.providerID)
                    || (config.model.id == requested && ["failed", "interrupted", "checkpointed"].contains(run.state)) else {
                notice = action.resumesOriginalRun ? String(localized: "mac.agent.continueOriginalModel")
                    : String(localized: "host.chat.configureFirst")
                return
            }
            let mode: HostAgentMode = switch action.toolAccess { case .chat: .chat; case .task: .agent; case .plan: .plan }
            guard mode == .chat || config.model.capabilities.contains(.tools) else {
                notice = String(localized: "mac.agent.toolsModelRequired")
                return
            }
            if action.resumesOriginalRun {
                _ = beginSend(run.goal, runtime: runtime, provider: config.binding(), workspaceID: selectedConversationWorkspace?.id,
                              mode: mode, continuingFromHistory: true, checkpointRunID: run.id, resumeModelID: requested)
                return
            }
            if action.needsReview {
                try await runtime.retireForSeparateReview(runID: run.id, conversationID: run.conversationID)
                guard historySelection == selection, run == continuableRun else { return }
            }
            let prompt = action.needsReview
                ? MacPermissionsText.t(
                    "核对上一个中断回合。根据已保存的执行记录和工作区文件，说明哪些操作可以确认、哪些结果仍待核对。请先使用只读检查。",
                    "Review the interrupted round. Use the saved execution records and workspace files to distinguish confirmed outcomes from those that still need review. Start with read-only checks.")
                : MacPermissionsText.t(
                "从此会话已保存的进度继续。先核对最后完成的步骤与工具结果，只处理剩余工作。结果不确定的操作先核实，无法核实时询问我。",
                "Continue from the saved progress in this conversation. Check the last completed steps and tool results, then work on what remains. Verify any uncertain outcome and ask me if it cannot be verified.")
            _ = beginSend(prompt, runtime: runtime, provider: config.binding(), mode: mode, continuingFromHistory: true)
        } catch {
            if historySelection == selection,
               automaticSelection == nil || (scheduleInspectionSelection != selection && !hasPendingTaskInspection) {
                notice = String(localized: "host.chat.runFailed")
            }
        }
    }

    func canPauseGoal(_ candidate: ConversationGoal) -> Bool {
        canChangeGoal(candidate) && [.active, .waitingApproval, .waitingUser, .verifying].contains(candidate.status)
    }

    private func canChangeGoal(_ candidate: ConversationGoal, requiresCurrentRevision: Bool = true) -> Bool {
        candidate.id == goal?.id && selectedID == candidate.conversationID
            && (!requiresCurrentRevision || candidate == goal)
            && !isTerminating && !isAcceptingPlan && !changingGoals.contains(candidate.conversationID)
    }

    func canContinueGoal(_ candidate: ConversationGoal) -> Bool {
        let incomplete = !candidate.acceptanceCriteria.allSatisfy(\.isSatisfied)
            || candidate.steps.contains { $0.status != .completed && $0.status != .skipped }
        return canChangeGoal(candidate) && !isSending && pendingQuestion == nil && pendingApproval == nil
            && !needsInterruptedRunReview
            && ([.active, .paused, .interrupted, .blocked, .waitingUser].contains(candidate.status)
                || (candidate.status == .verifying && incomplete))
    }

    func canConfirmGoal(_ candidate: ConversationGoal) -> Bool {
        canChangeGoal(candidate) && !isSending && candidate.status == .verifying
    }

    func pauseGoal(_ candidate: ConversationGoal) async {
        guard canPauseGoal(candidate) else { return }
        await saveGoalAction(candidate)
    }

    func confirmGoal(_ candidate: ConversationGoal, completedSteps: Set<UUID>, confirmedCriteria: Set<UUID>) async {
        guard canConfirmGoal(candidate) else { return }
        await saveGoalAction(candidate, confirmation: (completedSteps, confirmedCriteria))
    }

    private func saveGoalAction(_ candidate: ConversationGoal,
                                confirmation: (steps: Set<UUID>, criteria: Set<UUID>)? = nil) async {
        guard let runtime, let release = admit() else { return }
        let id = candidate.conversationID
        let selection = historySelection
        let revision = candidate.revision ?? 1
        changingGoals.insert(id)
        defer { changingGoals.remove(id); release() }
        do {
            let updated = if let confirmation {
                try await runtime.confirmGoalCompletion(conversationID: id, goalID: candidate.id,
                                                        expectedRevision: revision, completedStepIDs: confirmation.steps,
                                                        confirmedCriterionIDs: confirmation.criteria)
            } else {
                try await runtime.setGoalPaused(conversationID: id, goalID: candidate.id, expectedRevision: revision)
            }
            if historySelection == selection {
                goal = updated
                notice = nil
            }
        } catch {
            await loadPlanning(conversationID: id, runtime: runtime)
            if historySelection == selection {
                notice = confirmation != nil ? String(localized: "mac.agent.goalConfirmationFailed")
                    : String(localized: "mac.agent.goalControlFailed")
            }
        }
    }

    func continueGoal(_ candidate: ConversationGoal) {
        guard canContinueGoal(candidate), let runtime else { return }
        let selection = historySelection
        Task {
            let route: FloeMacSelfGoalContinuation
            do {
                route = try await runtime.goalContinuation(conversationID: candidate.conversationID, goalID: candidate.id,
                                                           expectedRevision: candidate.revision ?? 1)
            } catch {
                if historySelection == selection && canContinueGoal(candidate) {
                    notice = String(localized: "mac.agent.goalControlFailed")
                }
                return
            }
            guard historySelection == selection, canContinueGoal(candidate) else { return }
            do {
                guard let config = try configuration() else {
                    notice = String(localized: "host.chat.configureFirst")
                    return
                }
                guard config.model.capabilities.contains(.tools) else {
                    notice = String(localized: "mac.agent.toolsModelRequired")
                    return
                }
                switch route {
                case .checkpoint(let original):
                    guard config.model.id == original.modelID, config.profile.id == original.providerID else {
                        notice = String(localized: "mac.agent.continueOriginalModel")
                        return
                    }
                    _ = beginSend(original.goal, runtime: runtime, provider: config.binding(),
                                  workspaceID: selectedConversationWorkspace?.id, mode: .goal, resumingGoal: true,
                                  checkpointRunID: original.id)
                case .newRound:
                    _ = beginSend(String(localized: "mac.agent.continueGoalPrompt"), runtime: runtime, provider: config.binding(),
                                  mode: .goal, resumingGoal: true)
                }
            } catch {
                notice = String(localized: "host.chat.keychainUnavailable")
            }
        }
    }

    private func startAutomaticGoalRound(_ round: (predecessor: UUID, goal: ConversationGoal),
                                         provider: FloeMacSelfProviderBinding, runtime: FloeMacSelfRuntime) {
        let taskID = round.goal.conversationID
        guard !isTerminating, !changingGoals.contains(taskID), queuedInputs[taskID]?.isEmpty != false,
              liveRuns[taskID] == nil else { return }
        let currentProvider = taskModelChoices.first { $0.profile.id == provider.provider.id && $0.model.id == provider.model.id
            && $0.profile.isEnabled && $0.model.isEnabled }?.binding()
        guard let binding = currentProvider ?? (vault == nil ? provider : nil) else { return }
        let prompt = MacPermissionsText.t(
            "继续当前目标。核对前一轮的证据与尚未完成的验收条件，在授权范围内推进。请从实际产物取得新证据，并按照目标的停止条件结束。",
            "Continue the active Goal. Check the previous round’s evidence and unfinished criteria, then make authorized progress. Verify the actual deliverable with new evidence and respect the Goal’s stopping conditions.")
        _ = beginSend(prompt, runtime: runtime, provider: binding, mode: .goal, automaticGoal: round)
    }
    #endif

    private struct PlanningSnapshot: Sendable {
        let plan: PlanDraft?
        let goal: ConversationGoal?
    }

    private nonisolated static func readPlanning(conversationID: UUID, runtime: FloeMacSelfRuntime) async -> PlanningSnapshot? {
        do {
            async let latest = runtime.latestPlan(conversationID: conversationID)
            let goals = try await runtime.goals(conversationID: conversationID)
            let current = goals.first { !$0.status.isTerminal }
                ?? goals.first.flatMap { $0.status == .cancelled ? nil : $0 }
            return try await PlanningSnapshot(plan: latest, goal: current)
        } catch { return nil }
    }

    private func applyPlanning(_ snapshot: PlanningSnapshot?) {
        guard let snapshot else {
            notice = String(localized: "mac.agent.planningLoadFailed")
            return
        }
        if snapshot.plan != nil || plan != nil { plan = snapshot.plan }
        if snapshot.goal != nil || goal != nil { goal = snapshot.goal }
    }

    private func loadPlanning(conversationID: UUID, runtime: FloeMacSelfRuntime) async {
        guard selectedID == conversationID else { return }
        let selection = historySelection
        let result = await Self.readPlanning(conversationID: conversationID, runtime: runtime)
        guard selection == historySelection, !Task.isCancelled else { return }
        applyPlanning(result)
    }

    #if FLOE_UNIFIED_MAC
    var isChangingSelectedGoal: Bool {
        selectedID.map { changingGoals.contains($0) } ?? false
    }

    func deleteGoal(_ expected: ConversationGoal) async {
        let id = expected.conversationID
        guard canChangeGoal(expected, requiresCurrentRevision: false), let runtime, let release = admit() else { return }
        let selection = historySelection
        changingGoals.insert(id)
        defer { changingGoals.remove(id); release() }
        do {
            try await runtime.deleteGoal(conversationID: id, goalID: expected.id,
                                         expectedRevision: expected.revision ?? 1, expectedDefinition: expected)
            if taskModes[id.uuidString] == HostAgentMode.goal.rawValue { saveTaskMode(.agent, for: id) }
            if historySelection == selection {
                notice = nil
                await loadPlanning(conversationID: id, runtime: runtime)
            }
        } catch {
            if historySelection == selection { notice = String(localized: "mac.agent.goalControlFailed") }
        }
    }

    func editGoal(_ expected: ConversationGoal, objective: String, criteria: [String],
                  blockers: [String], stops: [String]) async -> Bool {
        let id = expected.conversationID
        guard canChangeGoal(expected, requiresCurrentRevision: false), let runtime, let release = admit() else { return false }
        changingGoals.insert(id)
        defer { changingGoals.remove(id); release() }
        do {
            _ = try await runtime.editGoalDefinition(conversationID: id, goalID: expected.id,
                expectedRevision: expected.revision ?? 1, expectedDefinition: expected, objective: objective, criteria: criteria,
                blockers: blockers, stops: stops)
            await loadPlanning(conversationID: id, runtime: runtime)
            return true
        } catch {
            if selectedID == id { notice = String(localized: "mac.agent.goalControlFailed") }
            return false
        }
    }

    #endif

    @discardableResult
    func confirmAndRunPlan(_ candidate: PlanDraft, as execution: PlanExecutionRecommendation) async -> Bool {
        guard isReady, !isSending, !isTerminating, !isAcceptingPlan,
              candidate == plan, selectedID == candidate.conversationID else { return false }
        do {
            guard let config = try configuration(), config.model.capabilities.contains(.tools) else {
                notice = String(localized: "mac.agent.toolsModelRequired")
                return false
            }
            return await acceptPlan(candidate, as: execution, launchWith: config.binding())
        } catch {
            notice = String(localized: "host.chat.keychainUnavailable")
            return false
        }
    }

    private func acceptPlan(_ candidate: PlanDraft, as execution: PlanExecutionRecommendation = .normal,
                            launchWith provider: FloeMacSelfProviderBinding? = nil) async -> Bool {
        guard isReady, let runtime, !isSending, !isTerminating, !isAcceptingPlan,
              candidate == plan, selectedID == candidate.conversationID,
              candidate.status == .ready, candidate.isDecisionComplete, let release = admit() else { return false }
        isAcceptingPlan = true
        notice = nil
        defer { isAcceptingPlan = false; release() }
        do {
            let receipt = try await runtime.acceptPlan(candidate, conversationID: candidate.conversationID,
                                                       execution: execution)
            #if FLOE_UNIFIED_MAC
            try await refreshTranscript(for: candidate.conversationID, runtime: runtime)
            #else
            let updated = try await runtime.conversationMessagePage(conversationID: candidate.conversationID)
            applyHistory(updated, retainingVisibleHistory: true)
            #endif
            await loadPlanning(conversationID: candidate.conversationID, runtime: runtime)
            let mode: HostAgentMode = execution == .goal ? .goal : .agent
            #if FLOE_UNIFIED_MAC
            saveTaskMode(mode, for: candidate.conversationID)
            #endif
            guard let provider else { return true }
            let snapshot = receipt.snapshot
            return beginSend(snapshot.executionPrompt, runtime: runtime, provider: provider,
                             mode: mode, acceptedPlan: snapshot)
        } catch {
            #if FLOE_MAC_HOST_SMOKE
            if vault == nil { smokeRunDiagnostics.append("acceptPlan: \(error)") }
            #endif
            await loadPlanning(conversationID: candidate.conversationID, runtime: runtime)
            notice = String(localized: "mac.agent.planAcceptFailed")
            return false
        }
    }

    var pendingAcceptedPlan: PlanConfirmationSnapshot? {
        guard let plan, plan.status == .accepted else { return nil }
        return messages.reversed().lazy.filter { $0.runID == nil }
            .compactMap(PlanConfirmationSnapshot.from(message:))
            .first { $0.plan.id == plan.id && $0.plan.revision == plan.revision }
    }

    func runAcceptedPlan(_ saved: PlanConfirmationSnapshot) {
        guard isReady, let runtime, !isSending, !isTerminating, !isAcceptingPlan,
              saved == pendingAcceptedPlan, selectedID == saved.plan.conversationID else { return }
        do {
            guard let config = try configuration(), config.model.capabilities.contains(.tools) else {
                notice = String(localized: "mac.agent.toolsModelRequired")
                return
            }
            let mode: HostAgentMode = saved.execution == .goal ? .goal : .agent
            _ = beginSend(saved.executionPrompt, runtime: runtime, provider: config.binding(), mode: mode,
                          acceptedPlan: saved)
        } catch {
            notice = String(localized: "host.chat.keychainUnavailable")
        }
    }

    private func updateLiveRun(_ handle: FloeMacSelfSessionHandle) async {
        let taskID = handle.identity.conversationID
        guard liveRuns[taskID]?.handle?.identity == handle.identity else { return }
        let generation = liveSnapshotVersions[taskID, default: 0] &+ 1
        liveSnapshotVersions[taskID] = generation
        let snapshot = await handle.snapshot()
        guard liveRuns[taskID]?.handle?.identity == handle.identity,
              liveSnapshotVersions[taskID] == generation else { return }
        let content = StreamContent(answer: snapshot?.assistantTextTail ?? "", reasoning: snapshot?.reasoningText ?? "")
        if let stream = liveRuns[taskID]?.stream, stream.content != content {
            #if FLOE_UNIFIED_MAC
            if taskID == selectedID { sourceLibrary?.prioritizeInteraction() }
            #endif
            stream.content = content
        }
        let waiting = snapshot?.liveness.phase == .waitingForFirstEvent
        if liveRuns[taskID]?.awaitingModel != waiting { liveRuns[taskID]?.awaitingModel = waiting }
        let waitingForQuestion = snapshot?.stateName == "waitingUserQuestion"
        if liveRuns[taskID]?.waitingForQuestion != waitingForQuestion {
            liveRuns[taskID]?.waitingForQuestion = waitingForQuestion
        }
        let attempt = snapshot?.providerAttempt
        let reconnect = attempt.flatMap { $0.status == .retryScheduled ? $0.attempt + 1 : ($0.attempt > 1 && $0.status == .started ? $0.attempt : nil) }
        if liveRuns[taskID]?.reconnectAttempt != reconnect { liveRuns[taskID]?.reconnectAttempt = reconnect }
        guard let request = snapshot?.pendingApproval else {
            if liveRuns[taskID]?.approval != nil { liveRuns[taskID]?.approval = nil }
            return
        }
        let call = request.toolCall
        let preview: (path: String?, text: String?, previousText: String?)
        let extensionAction: HostExtensionApproval?
        #if FLOE_UNIFIED_MAC
        extensionAction = liveRuns[taskID]?.extensionApprovals[call.toolName]
        let decoder = JSONDecoder()
        if let extensionAction, case .local = call.scope,
           let arguments = try? JSONSerialization.jsonObject(with: call.argumentsJSON) as? [String: Any],
           let formatted = try? JSONSerialization.data(withJSONObject: arguments, options: [.prettyPrinted, .sortedKeys]) {
            let details = SecretRedactor.redact(String(decoding: formatted, as: UTF8.self))
            preview = (extensionAction.target, String(details.prefix(24_000)), nil)
        } else if let mutation = MacAgentWorkspaceMutationPreview.preview(of: call) {
            preview = mutation
        } else if let browser = MacTaskBrowserApproval.preview(call) {
            preview = (browser.path, browser.text, nil)
        } else {
            switch call.toolName {
            case WorkspaceOutputPublication.name:
                let args = try? decoder.decode(WorkspaceOutputPublication.Arguments.self, from: call.argumentsJSON)
                preview = (args?.path, nil, nil)
            case DelegateTool.name:
                let args = try? decoder.decode(DelegateTool.Arguments.self, from: call.argumentsJSON)
                let details = args.map { [$0.task, $0.context].compactMap { $0 }.joined(separator: "\n\n") }
                preview = (nil, details, nil)
            default:
                preview = (nil, MacNativeCommandPolicy.preview(call) ?? MacTaskActionPreview(call)?.detail, nil)
            }
        }
        #else
        extensionAction = nil
        preview = (nil, nil, nil)
        #endif
        let card = HostAgentApproval(conversationID: handle.identity.conversationID,
                                     runID: handle.identity.runID, workspaceID: handle.identity.workspaceID,
                                     requestedAt: request.requestedAt,
                                     toolCall: call, reason: request.reason, path: preview.path,
                                     text: preview.text, previousText: preview.previousText,
                                     extensionAction: extensionAction)
        if liveRuns[taskID]?.approval != card { liveRuns[taskID]?.approval = card }
    }

    func resolveApproval(_ approval: HostAgentApproval, allow: Bool, remember scope: FloeMacFileGrantScope? = nil) async {
        await resolveApproval(approval, allow: allow, remember: scope, onAccepted: nil)
    }

    #if FLOE_UNIFIED_MAC
    func canRememberScopedTool(_ approval: HostAgentApproval) -> Bool {
        guard let run = liveRuns[approval.conversationID], run.approvalMode == .ask,
              let captured = run.approvalContext?.connectorBindings[approval.toolName] else { return false }
        return workbenchConnectors?.binding(for: approval.toolName) == captured
    }

    @discardableResult
    func resolveApproval(_ approval: HostAgentApproval, allow: Bool, remember scope: FloeMacFileGrantScope?,
                         rememberScopedTool: MacScopedApprovalScope?, fromRemoteTask: Bool = false) async -> Bool {
        if scope != nil || rememberScopedTool != nil {
            let choices = approvalChoices(for: approval)
            guard allow, scope == nil || rememberScopedTool == nil,
                  scope.map(choices.files.contains) ?? true,
                  rememberScopedTool.map(choices.tools.contains) ?? true else { return false }
        }
        let run = liveRuns[approval.conversationID]
        let binding = run?.approvalContext?.connectorBindings[approval.toolName]
        let canRemember = canRememberScopedTool(approval)
        return await resolveApproval(approval, allow: allow, remember: scope, fromRemoteTask: fromRemoteTask) { [weak self] in
            guard allow, canRemember, let rememberScopedTool, let binding, let self,
                  workbenchConnectors?.binding(for: approval.toolName) == binding else { return }
            do {
                try await MacScopedApprovals.record(approval: approval, scope: rememberScopedTool, binding: binding)
            } catch {
                if selectedID == approval.conversationID { notice = String(localized: "mac.permissions.grantFailed") }
            }
        }
    }
    #endif

    @discardableResult
    private func resolveApproval(_ approval: HostAgentApproval, allow: Bool, remember scope: FloeMacFileGrantScope?,
                                 fromRemoteTask: Bool = false, onAccepted: (() async -> Void)?) async -> Bool {
        let taskID = approval.conversationID
        // Local cards are valid only in the visible conversation. A trusted
        // remote command is bound to its own run without selecting its window.
        guard fromRemoteTask || visibleTaskID == taskID,
              let run = liveRuns[taskID], !run.stopping, !run.resolvingApproval, !isTerminating,
              run.approval == approval, let handle = run.handle,
              handle.identity.conversationID == taskID, handle.identity.runID == approval.runID,
              handle.identity.workspaceID == approval.workspaceID, !allow || approval.canAllow,
              let release = admit() else { return false }
        liveRuns[taskID]?.resolvingApproval = true
        defer {
            if liveRuns[taskID]?.handle?.identity == handle.identity { liveRuns[taskID]?.resolvingApproval = false }
            release()
        }
        #if FLOE_UNIFIED_MAC
        let context = liveRuns[taskID]?.approvalContext
        #endif
        let decision: ApprovalDecision = allow
            ? .allow(scope: ApprovalScope(toolName: approval.toolName, singleUse: true), expiresAt: nil)
            : .deny(reason: "User declined this workspace operation.")
        let result = await handle.resolveApproval(.init(conversationID: approval.conversationID,
            runID: approval.runID, workspaceID: approval.workspaceID, callID: approval.callID,
            toolName: approval.toolName, decision: decision, requestedAt: approval.requestedAt))
        #if FLOE_UNIFIED_MAC
        if result == .accepted, allow, let scope, let context, context.conversationID == taskID,
           context.workspaceID == approval.workspaceID, let path = approval.path,
           FloeMacSelfApprovalGrants.canRemember(toolName: approval.toolName), MacAgentWorkspaceTools.canRememberFile(path),
           let identity = context.identities[approval.toolName] {
            do {
                try await context.grants.remember(scope: scope, workspaceID: context.workspaceID,
                    conversationID: taskID, toolName: approval.toolName, path: path, authorizationIdentity: identity, workspaceRoot: context.root)
            } catch {
                if selectedID == taskID { notice = String(localized: "mac.permissions.grantFailed") }
            }
        }
        #endif
        if result == .accepted { await onAccepted?() }
        guard liveRuns[taskID]?.handle?.identity == handle.identity else { return result == .accepted }
        if result == .accepted, liveRuns[taskID]?.approval == approval { liveRuns[taskID]?.approval = nil }
        await updateLiveRun(handle)
        if result != .accepted, selectedID == taskID, liveRuns[taskID]?.approval == approval {
            notice = String(localized: "mac.agent.approvalFailed")
        }
        return result == .accepted
    }

    #if FLOE_UNIFIED_MAC
    var runningInputMode: RunningInputMode {
        get { RunningInputMode(rawValue: preferences.string(forKey: "floe.mac.runningInputMode") ?? "") ?? .queue }
        set {
            objectWillChange.send()
            preferences.set(newValue.rawValue, forKey: "floe.mac.runningInputMode")
        }
    }

    @Published private var runningInputModeOverrides: [UUID: RunningInputMode] = [:]

    var conversationRunningInputMode: RunningInputMode {
        selectedID.flatMap { runningInputModeOverrides[$0] } ?? runningInputMode
    }

    func selectConversationRunningInputMode(_ mode: RunningInputMode) {
        guard let id = selectedID else { return }
        runningInputModeOverrides[id] = mode
    }

    @Published private(set) var queuedInputs: [UUID: [PendingUserInput]] = [:]
    private var drainingQueues = Set<UUID>()
    private var queueRefreshes: [UUID: UUID] = [:]

    private func refreshQueue(_ id: UUID) async {
        guard let runtime else { return }
        let token = UUID()
        queueRefreshes[id] = token
        do {
            let store = try await runtime.runningInputStore()
            let rows = try await store.pending(conversationID: id)
            if queueRefreshes[id] == token {
                // Mirror the iPad pending set so the row menu can offer
                // "Back to queue" for accepted-but-unconsumed guidance and a
                // converting caption for a row mid-promotion. Browser-handoff
                // notice rows stay hidden: their execution mode never maps to
                // a host mode.
                let pending = rows.filter {
                    $0.status.isPending && HostAgentMode(rawValue: $0.executionMode) != nil
                }
                if queuedInputs[id] != pending {
                    queuedInputs[id] = pending
                }
                queueRefreshes[id] = nil
            }
        } catch {
            guard queueRefreshes[id] == token else { return }
            queueRefreshes[id] = nil
            if selectedID == id, !Task.isCancelled { notice = String(localized: "mac.agent.queueUnavailable") }
        }
    }

    /// Queue and Insert use the same committed message. Insert promotes it
    /// into the active run; if the run cannot take it, it stays queued.
    func submitRunningInput(_ text: String, mode: RunningInputMode,
                            attachments: [HostAgentAttachmentDraft], onAccepted: @escaping () -> Void) {
        guard canSteer, let run = visibleRun, let id = selectedID, let handle = run.handle,
              let modelID = run.modelID, let runtime, let release = admit() else { return }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= Self.maximumQueuedContentBytes, !text.utf8.contains(0) else {
            release()
            notice = String(localized: "mac.agent.queueUnavailable")
            return
        }
        if attachments.contains(where: { $0.kind == .image }), !modelAcceptsImages(modelID) {
            release()
            notice = String(localized: "mac.workspace.selectVisionModel")
            return
        }
        let runID = handle.identity.runID
        let executionMode = run.mode == .goal ? HostAgentMode.agent : run.mode
        let input = PendingUserInput(conversationID: id, targetRunID: runID,
                                     content: text, mode: .queue, status: .queued, position: 0,
                                     attachments: attachments.map(\.reference), selectedModelID: modelID,
                                     workspaceID: handle.identity.workspaceID, executionMode: executionMode.rawValue)
        liveRuns[id]?.steering = true
        Task {
            defer {
                if liveRuns[id]?.handle?.identity == handle.identity { liveRuns[id]?.steering = false }
                release()
            }
            do {
                let store = try await runtime.runningInputStore()
                _ = try await store.enqueue(input)
                // The durable row owns the text and attachments from here.
                consumeStaged(attachments, for: id)
                onAccepted()
                if mode == .steer {
                    let promoted = (try? await handle.steer(text: text, inputID: input.id, expectedConversationID: id,
                                                              expectedRunID: runID, executionMode: executionMode.rawValue)) == true
                    if promoted, liveRuns[id]?.handle?.identity == handle.identity {
                        liveRuns[id]?.lastSteer = text
                    } else if !promoted, selectedID == id {
                        // Direct Insert failed to become running guidance
                        // (run ended, stop raced it, or an attachment could
                        // not be prepared). The durable row stays queued with
                        // its original text and attachments; say so honestly.
                        notice = String(localized: "mac.agent.queueHeld")
                    }
                }
                await refreshQueue(id)
                // The run can finish between the queue commit and promotion.
                if liveRuns[id] == nil, let receipt = await handle.waitForTerminal(),
                   receipt.confirmed, receipt.outcome == .completed { await startNextQueued(id) }
            } catch {
                if selectedID == id { notice = String(localized: "mac.agent.queueUnavailable") }
            }
        }
    }

    /// True when the model bound to `modelID`, plus the configured
    /// auxiliary vision route, can accept image attachments. Text-only
    /// runs must refuse image guidance up front: the row is never created
    /// (submit) or is kept queued (drain) with an honest notice, and the
    /// staged files plus draft stay with the user.
    private func modelAcceptsImages(_ modelID: UUID) -> Bool {
        let modelVision = taskModelChoices.first(where: { $0.model.id == modelID })?
            .model.capabilities.contains(.vision) == true
        return modelVision || selectedAuxiliary(.vision) != nil
    }

    /// Drops exactly the attachments a queued/steered submission consumed,
    /// computed against the conversation's stored draft rather than the
    /// live selection: the stored refs are filtered by the submitted ids,
    /// re-verified through the security-scoped resolution, and persisted
    /// back under the same conversation. The visible strip is mutated only
    /// while it still shows that conversation's draft, and anything staged
    /// after the submission keeps its identity.
    private func consumeStaged(_ submitted: [HostAgentAttachmentDraft], for conversationID: UUID) {
        guard !submitted.isEmpty else { return }
        let key = attachmentDraftKey(for: conversationID)
        let consumedIDs = Set(submitted.map(\.id))
        let stored = loadAttachmentDraft?(key) ?? []
        var remaining: [AttachmentRef] = []
        var dropped = false
        for reference in stored where !consumedIDs.contains(reference.id) {
            if draftAttachment(reference, id: reference.id) != nil {
                remaining.append(reference)
            } else {
                dropped = true
            }
        }
        saveAttachmentDraft?(key, remaining)
        if selectedID == conversationID {
            stagedAttachments = remaining.compactMap { draftAttachment($0, id: $0.id) }
        }
        if dropped, selectedID == conversationID {
            notice = String(localized: "mac.workspace.attachmentUnavailable")
        }
    }

    /// Withdraws one accepted-but-unconsumed guidance row through the exact
    /// live session that owns it. `row` must be the row freshly re-read from
    /// the store by the caller — never the UI-rendered copy — because the
    /// runtime consumes against durable state, not presentation state.
    /// Returns false when the row is still steerPending but could not be
    /// withdrawn (the runtime consumed it or the owning session is gone);
    /// throws for store failures. Callers must treat false as "already on
    /// its way" and never edit/delete the row.
    private func withdrawQueuedGuidanceIfLive(_ row: PendingUserInput) async throws -> Bool {
        guard row.status == .steerPending else { return true }
        guard let targetRunID = row.targetRunID,
              let handle = liveRuns[row.conversationID]?.handle,
              handle.identity.runID == targetRunID else {
            // No live session owns the steer anymore: the confirmed-terminal
            // sweep requeues it. Fail closed instead of restoring a row the
            // runtime may still consume.
            return false
        }
        return await handle.withdrawSteer(id: row.id)
    }

    /// The shared composer bound mirrored for queue edits and conversion:
    /// the runtime never accepts a user text above 1 MiB or containing NUL.
    static let maximumQueuedContentBytes = 1_048_576

    struct QueueEdit: Identifiable {
        let id = UUID()    // Distinguish two sheets editing the same row.
        let input: PendingUserInput
        let selection: UUID
        let owner: WorkspaceRecord?
        let run: UUID?
        let idleAfter: UUID?

        func matchesOwner(_ current: WorkspaceRecord?) -> Bool {
            input.workspaceID == current?.id && owner?.id == current?.id &&
                owner?.kind == current?.kind && owner?.activeTarget == current?.activeTarget &&
                owner?.createdAt == current?.createdAt &&
                owner?.rootBookmark == current?.rootBookmark &&
                owner?.internalRelativePath == current?.internalRelativePath
        }

        func matchesRow(_ row: PendingUserInput, afterWithdrawal: Bool = false) -> Bool {
            guard row.id == input.id, row.conversationID == input.conversationID,
                  row.workspaceID == input.workspaceID, row.consumedRunID == nil,
                  row.executionMode == input.executionMode, row.selectedModelID == input.selectedModelID,
                  row.content.utf8.elementsEqual(input.content.utf8), row.attachments == input.attachments
            else { return false }
            if afterWithdrawal {
                return input.status == .steerPending && row.status == .queued &&
                    row.mode == .queue && row.targetRunID == (input.executionMode == "goal" ? input.targetRunID : nil)
            }
            return (row.status == .queued || row.status == .steerPending) && row.status == input.status &&
                row.mode == input.mode && row.targetRunID == input.targetRunID && row.updatedAt == input.updatedAt
        }
    }

    func beginQueueEdit(_ input: PendingUserInput, selection: UUID) -> QueueEdit? {
        let edit = QueueEdit(input: input, selection: selection, owner: selectedConversationWorkspace,
                             run: activeRun?.identity.runID, idleAfter: transcriptPager.runs.first?.id)
        guard selection == historySelection, canRecoverQueueText(edit),
              queuedInputs[input.conversationID]?.contains(where: { edit.matchesRow($0) }) == true
        else { return nil }
        return edit
    }

    // A sent row can no longer be edited, but its unsaved replacement is
    // still the user's text. Never use the queue or a phone grant as authority.
    func canReturnToQueueTask(_ edit: QueueEdit) -> Bool {
        let task = edit.input.conversationID
        guard isReady, !isTerminating, !changingTasks.contains(task),
              conversations.contains(where: { $0.id == task && $0.isVisibleInOrdinaryList }),
              scheduleMembership != nil, let members = projectTaskMembership else { return false }
        let projects = members.compactMap { $0.value.contains(task) ? $0.key : nil }
        guard let owner = edit.owner, owner.kind == .project else { return projects.isEmpty }
        return projects == [owner.id] && workspaces.contains { $0.id == owner.id && edit.matchesOwner($0) }
    }

    func canRecoverQueueText(_ edit: QueueEdit) -> Bool {
        selectedID == edit.input.conversationID && !isLoadingHistory && !historyLoadFailed &&
            edit.matchesOwner(selectedConversationWorkspace) && canReturnToQueueTask(edit)
    }

    private static var queueChanged: PendingInputSaveOutcome {
        .failed(message: MacPermissionsText.t(
            "消息或回合已变化，修改未保存。可复制文字或放回原输入框，附件不会重复添加。",
            "The message or run changed. Edits weren’t saved. Copy the text or restore it to the original composer. Attachments won’t be added again."),
                canRetry: false)
    }

    #if FLOE_MAC_HOST_SMOKE
    // Keep the original host smoke call on the very same path.
    func editQueued(_ input: PendingUserInput, content: String) async {
        guard let edit = beginQueueEdit(input, selection: historySelection) else { return }
        _ = await saveQueueEdit(edit, content: content, isCurrent: { true })
    }
    #endif

    func saveQueueEdit(_ edit: QueueEdit, content: String,
                       isCurrent: @MainActor () -> Bool) async -> PendingInputSaveOutcome {
        let input = edit.input
        let task = input.conversationID
        @MainActor func writable() -> Bool {
            isCurrent() && !Task.isCancelled && historySelection == edit.selection && canRecoverQueueText(edit)
                && activeRun?.identity.runID == edit.run && !isStopping
                && (edit.run != nil || (visibleRun == nil && transcriptPager.runs.first?.id == edit.idleAfter))
        }
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.utf8.contains(0), text.utf8.count <= Self.maximumQueuedContentBytes else {
            return .failed(message: MacPermissionsText.t("文字须非空、不含空字符且不超过 1 MiB。",
                "Enter up to 1 MiB of nonempty text without null characters."), canRetry: false)
        }
        guard writable(), let runtime, let release = admit() else { return Self.queueChanged }
        defer { release() }
        do {
            let store = try await runtime.runningInputStore()
            guard let row = try await store.input(id: input.id), edit.matchesRow(row), writable()
            else { return Self.queueChanged }
            if text.utf8.elementsEqual(row.content.utf8) { return .saved }
            var revision = row.updatedAt
            if row.status == .steerPending {
                guard row.targetRunID == edit.run, try await withdrawQueuedGuidanceIfLive(row),
                      let restored = try await store.input(id: row.id),
                      edit.matchesRow(restored, afterWithdrawal: true)
                else {
                    await refreshQueue(task)
                    return Self.queueChanged
                }
                revision = restored.updatedAt
            }
            guard writable() else {
                await refreshQueue(task)
                return Self.queueChanged
            }
            try await store.updateContent(id: row.id, content: text, expectedUpdatedAt: revision)
            await refreshQueue(task)
            return .saved
        } catch {
            await refreshQueue(task)
            guard writable(), queuedInputs[task]?.contains(where: { edit.matchesRow($0) }) == true
            else { return Self.queueChanged }
            return .failed(message: MacPermissionsText.t(
                "未能保存修改。可重试、复制文字或放回原输入框。附件保持不变。",
                "Couldn’t save edits. Retry, copy the text or restore it to the original composer. Attachments are unchanged."),
                canRetry: true)
        }
    }

    /// Moves one queued row up or down by `offset` positions, mirroring the
    /// iPad queue reorder. The row is re-read first: only a still-queued row
    /// of this conversation participates, and a stale list fails closed
    /// through the store's exact-set check.
    func moveQueued(_ input: PendingUserInput, offset: Int) async {
        guard selectedID == input.conversationID, offset != 0, let runtime,
              let release = admit() else { return }
        defer { release() }
        let conversationID = input.conversationID
        let queued = (queuedInputs[conversationID] ?? []).filter { $0.status == .queued }
        guard let source = queued.firstIndex(where: { $0.id == input.id }) else { return }
        let destination = source + offset
        guard queued.indices.contains(destination) else { return }
        var reordered = queued
        reordered.swapAt(source, destination)
        do {
            let store = try await runtime.runningInputStore()
            guard let row = try await store.input(id: input.id),
                  row.conversationID == conversationID, row.status == .queued else {
                await refreshQueue(conversationID)
                return
            }
            try await store.reorder(conversationID: conversationID,
                                    orderedIDs: reordered.map(\.id))
            await refreshQueue(conversationID)
        } catch {
            if selectedID == conversationID { notice = String(localized: "mac.agent.queueUnavailable") }
        }
    }

    /// Converts one queued row into running guidance for the active run,
    /// reusing the row's exact id so the durable lifecycle (queued ->
    /// promoting -> steerPending -> consumed/restore) mirrors the iPad path
    /// and a rejected conversion leaves the text queued, never duplicated.
    /// The row is re-read before submission and steered with its current
    /// durable content and its own execution mode, so a restored row
    /// relaunches with its original mode, model and workspace.
    func promoteQueuedToGuidance(_ input: PendingUserInput) async {
        guard canSteer, selectedID == input.conversationID,
              let run = visibleRun, let handle = run.handle, let runtime,
              let release = admit() else { return }
        let conversationID = input.conversationID
        liveRuns[conversationID]?.steering = true
        defer {
            if liveRuns[conversationID]?.handle?.identity == handle.identity {
                liveRuns[conversationID]?.steering = false
            }
            release()
        }
        do {
            let store = try await runtime.runningInputStore()
            // Convert the durable row, not the UI copy: same exact id,
            // current content, still queued, bounded size, valid mode.
            guard let row = try await store.input(id: input.id),
                  row.conversationID == conversationID,
                  row.status == .queued,
                  HostAgentMode(rawValue: row.executionMode) != nil,
                  !row.content.utf8.contains(0),
                  row.content.utf8.count <= Self.maximumQueuedContentBytes else {
                await refreshQueue(conversationID)
                return
            }
            let goalFollowUp = run.mode == .goal && row.executionMode == HostAgentMode.agent.rawValue
                && row.targetRunID == handle.identity.runID
            guard row.workspaceID == handle.identity.workspaceID, row.selectedModelID == run.modelID,
                  row.executionMode == run.mode.rawValue || goalFollowUp else {
                if selectedID == conversationID { notice = String(localized: "mac.agent.queueHeld") }
                return
            }
            if run.mode == .goal, !goalFollowUp {
                guard let source = row.targetRunID,
                      let goalID = try await runtime.runRecord(runID: source)?.goalID,
                      try await runtime.runRecord(runID: handle.identity.runID)?.goalID == goalID,
                      try await runtime.goals(conversationID: conversationID).contains(where: { $0.id == goalID && $0.status == .active })
                else {
                    if selectedID == conversationID { notice = String(localized: "mac.agent.queueHeld") }
                    return
                }
            }
            let accepted = try await handle.steer(
                text: row.content,
                inputID: row.id,
                expectedConversationID: conversationID,
                expectedRunID: handle.identity.runID,
                executionMode: row.executionMode
            )
            if !accepted, selectedID == conversationID { notice = String(localized: "mac.agent.queueHeld") }
            await refreshQueue(conversationID)
        } catch {
            if selectedID == conversationID { notice = String(localized: "mac.agent.queueUnavailable") }
        }
    }

    /// Demotes one accepted-but-unconsumed guidance row back to the ordinary
    /// queue ("Back to queue"). The current durable row is re-read and only a
    /// steerPending row bound to the exact live session is withdrawn; false
    /// means the row was already consumed or changed, in which case the row
    /// keeps its honest status and only the list refreshes.
    func demoteQueuedGuidance(_ input: PendingUserInput) async {
        guard selectedID == input.conversationID, let runtime, let release = admit() else { return }
        defer { release() }
        let conversationID = input.conversationID
        do {
            let store = try await runtime.runningInputStore()
            let row = try await store.input(id: input.id)
            guard row?.conversationID == conversationID,
                  row?.status == .steerPending,
                  let targetRunID = row?.targetRunID,
                  let handle = liveRuns[conversationID]?.handle,
                  handle.identity.runID == targetRunID,
                  await handle.withdrawSteer(id: input.id) else {
                if selectedID == conversationID, row?.status == .steerPending {
                    notice = String(localized: "mac.agent.guidanceAlreadySent")
                }
                await refreshQueue(conversationID)
                return
            }
            await refreshQueue(conversationID)
        } catch {
            if selectedID == conversationID { notice = String(localized: "mac.agent.queueUnavailable") }
        }
    }

    func cancelQueued(_ input: PendingUserInput) async {
        guard selectedID == input.conversationID, let runtime, let release = admit() else { return }
        defer { release() }
        let conversationID = input.conversationID
        do {
            let store = try await runtime.runningInputStore()
            // Removing a guidance row re-reads it and withdraws the current
            // steerPending state first: the runtime must not consume a
            // message the user is deleting. A consumed row cannot be
            // withdrawn and stays honest instead of disappearing.
            guard let row = try await store.input(id: input.id),
                  row.conversationID == conversationID else {
                await refreshQueue(conversationID)
                return
            }
            guard try await withdrawQueuedGuidanceIfLive(row) else {
                if selectedID == conversationID {
                    notice = String(localized: "mac.agent.guidanceAlreadySent")
                }
                await refreshQueue(conversationID)
                return
            }
            try await store.cancel(id: row.id)
            await refreshQueue(conversationID)
        } catch {
            if selectedID == conversationID { notice = String(localized: "mac.agent.queueUnavailable") }
        }
    }

    func startNextQueued(_ id: UUID) async {
        guard !isTerminating, !changingTasks.contains(id), liveRuns[id] == nil, let runtime,
              !drainingQueues.contains(id), let release = admit() else { return }
        drainingQueues.insert(id)
        defer {
            drainingQueues.remove(id)
            release()
        }
        do {
            let store = try await runtime.runningInputStore()
            while let input = try await store.claimNextQueued(conversationID: id) {
                do {
                    if let existing = try await runtime.runRecord(runID: input.id), existing.conversationID == id {
                        try await store.markConsumed(id: input.id, runID: existing.id)
                        continue
                    }
                    guard let mode = HostAgentMode(rawValue: input.executionMode),
                          let model = taskModelChoices.first(where: { $0.model.id == input.selectedModelID && $0.profile.isEnabled && $0.model.isEnabled && $0.model.supportsChatAgentSurface }),
                          let owner = try await runtime.workspaceForConversation(id), owner.id == input.workspaceID,
                          !isTerminating, !changingTasks.contains(id), liveRuns[id] == nil else { throw CocoaError(.userCancelled) }
                    // A queued guidance carrying an image the bound model
                    // cannot accept stays queued with an honest notice; the
                    // exact row is never launched and never dropped.
                    if input.attachments.contains(where: { $0.kind == .image }),
                       !model.model.capabilities.contains(.vision), selectedAuxiliary(.vision) == nil {
                        try await store.restoreQueued(id: input.id)
                        if selectedID == id { notice = String(localized: "mac.workspace.selectVisionModel") }
                        break
                    }
                    // Restore the row's durable attachments through the same
                    // verified security-scoped resolution the failed-prompt
                    // recovery uses. They travel into the session request as
                    // `queuedAttachments`, so the visible task's staged strip
                    // is never mutated by a background drain.
                    let queuedAttachments: [HostAgentAttachmentDraft]
                    if input.attachments.isEmpty {
                        queuedAttachments = []
                    } else {
                        let restored = input.attachments.prefix(Self.maximumStagedAttachmentCount)
                            .compactMap { draftAttachment($0, id: $0.id) }
                        guard restored.count == input.attachments.count else {
                            try await store.restoreQueued(id: input.id)
                            if selectedID == id { notice = String(localized: "mac.workspace.attachmentUnavailable") }
                            break
                        }
                        queuedAttachments = restored
                    }
                    let priorGoal: ConversationGoal?
                    if mode == .goal {
                        guard let sourceID = input.targetRunID,
                              let goalID = try await runtime.runRecord(runID: sourceID)?.goalID,
                              let active = try await runtime.goals(conversationID: id).first(where: { $0.id == goalID }),
                              active.status == .active else { throw CocoaError(.userCancelled) }
                        priorGoal = active
                    } else { priorGoal = nil }
                    guard beginSend(input.content, runtime: runtime, provider: model.binding(),
                                    workspaceID: owner.id, mode: mode, queued: input, queuedGoal: priorGoal,
                                    queuedAttachments: queuedAttachments)
                    else { throw CocoaError(.userCancelled) }
                } catch {
                    try await store.restoreQueued(id: input.id)
                    if selectedID == id { notice = String(localized: "mac.agent.queueHeld") }
                }
                break
            }
            await refreshQueue(id)
        } catch {
            if selectedID == id { notice = String(localized: "mac.agent.queueUnavailable") }
        }
    }

    var canSteer: Bool {
        guard let run = visibleRun, let identity = run.handle?.identity else { return false }
        return identity.conversationID == selectedID && !run.steering && !run.stopping
            && !isTerminating && run.phase == .running && !isLoadingHistory
    }

    var lastSteer: String? { visibleRun?.lastSteer }
    #endif

    func stop() {
        guard let taskID = visibleTaskID else { return }
        stopTask(taskID)
    }

    func stopTask(_ taskID: UUID) {
        guard liveRuns[taskID]?.stopping == false else { return }
        liveRuns[taskID]?.stopping = true
        #if FLOE_UNIFIED_MAC
        goalReviews[taskID]?.cancel()
        #endif
        if let handle = liveRuns[taskID]?.handle { cancelRun(handle, taskID: taskID) }
    }

    private func cancelRun(_ handle: FloeMacSelfSessionHandle, taskID: UUID) {
        let release = admit()
        Task {
            defer {
                if liveRuns[taskID]?.handle?.identity == handle.identity { liveRuns[taskID]?.stopping = false }
                release?()
            }
            let cancellation = await handle.cancelAndWait()
            if cancellation.terminal?.confirmed != true, selectedID == taskID {
                notice = String(localized: "host.chat.unconfirmed")
            }
        }
    }

    var canStop: Bool { visibleRun != nil && !isStopping }

    func beginTermination() -> Bool {
        guard liveRuns.isEmpty, !isPreparing, !isAcceptingPlan else { return false }
        #if FLOE_UNIFIED_MAC
        guard !taskSchedules.isBusy else { return false }
        webUI.disable()
        #endif
        isTerminating = true
        return true
    }

    func cancelTermination() {
        isTerminating = false
        #if FLOE_UNIFIED_MAC
        taskSchedules.startPolling()
        #endif
    }

    func finishTermination() async throws {
        taskContentSearchTask?.cancel()
        await taskContentSearchTask?.value
        taskContentSearchTask = nil
        #if FLOE_UNIFIED_MAC
        await taskSchedules.stopPolling()
        let background = Array(namingTasks.values)
        for task in background { task.cancel() }
        for task in background { await task.value }
        #endif
        if let runtime {
            _ = try await runtime.shutdown(cancelActive: false)
            questionSubscription = nil
        }
        #if FLOE_UNIFIED_MAC
        questionEdits.removeAll()
        inactiveQuestionText.removeAll()
        await MacScopedToolGrants.shared.bindHostStorage(nil)
        #endif
        runtime = nil
        isReady = false
    }

    func removeSmokeStoreAfterTermination() {
        guard vault == nil, isTerminating, runtime == nil else { return }
        try? FileManager.default.removeItem(at: supportDirectory)
    }

    private func configuration() throws -> HostAgentProvider? {
        #if FLOE_UNIFIED_MAC
        if let taskModelID, isLocalModel(taskModelID) { return localModel(withID: taskModelID) }
        if taskModelID == nil, let selectedLocalModelID { return localModel(withID: selectedLocalModelID) }
        #endif
        #if FLOE_UNIFIED_MAC && FLOE_MAC_HOST_SMOKE
        if vault == nil { return composerProvider }
        #endif
        guard vault != nil else { return nil }
        let store = try loadProviderStore()
        #if FLOE_UNIFIED_MAC
        if let provider = store.providers.first(where: { $0.model.id == taskModelID && $0.profile.isEnabled && $0.model.isEnabled && $0.model.supportsChatAgentSurface }) { return provider }
        if let selectedLocalModelID { return localModel(withID: selectedLocalModelID) }
        #endif
        return store.selected
    }

    #if FLOE_UNIFIED_MAC
    private func applyComposerRun(_ run: RunRecord?) {
        if historyContinuation != nil { historyContinuation = nil }
        let model = explicitModelID ?? run?.modelID
        if taskModelID != model { taskModelID = model }
        let failure = run.flatMap { ["failed", "blocked", "interrupted"].contains($0.state) ? $0.id : nil }
        if failedRunID != failure { failedRunID = failure }
    }

    private func updateToolActivity(_ event: ToolLifecycleEvent, runID: UUID) {
        var activity = runToolActivity[runID, default: []]
        switch event {
        case .requested(let call), .started(let call):
            let state: String
            if case .started = event { state = "running" } else { state = "pending" }
            if let index = activity.firstIndex(where: { $0.id == call.id }) {
                activity[index].state = state
            } else {
                activity.append(.init(id: call.id, toolName: call.toolName, state: state))
            }
        case .executionFinished(let callID, _, _):
            guard let index = activity.firstIndex(where: { $0.id == callID }),
                  activity[index].state == "running" || activity[index].state == "pending" else { return }
            activity[index].state = "settling"
        case .finished(let result):
            if let index = activity.firstIndex(where: { $0.id == result.callID }) {
                activity[index].state = result.status.rawValue
            }
        }
        runToolActivity[runID] = Array(activity.suffix(40))
    }

    private var loadingActivityRuns: [UUID: Task<Void, Never>] = [:]

    func loadVisibleToolActivity(runID: UUID, conversationID: UUID) async {
        guard selectedID == conversationID, activeRun?.identity.runID != runID, let runtime,
              runToolActivity[runID] == nil else { return }
        if let pending = loadingActivityRuns[runID] { await pending.value; return }
        let pending = Task { await loadToolActivity(runID: runID, conversationID: conversationID, runtime: runtime) }
        loadingActivityRuns[runID] = pending
        await pending.value
        loadingActivityRuns[runID] = nil
    }

    func withOutputFile(_ step: HostAgentToolActivity, use: (URL) -> Void) {
        guard let path = step.outputPath, let project = selectedConversationWorkspace,
              project.id == step.outputWorkspaceID else { notice = String(localized: "mac.run.fileUnavailable"); return }
        do { try MacAgentWorkspaceTools.withWorkspaceFile(project, privateTaskRootBase: personalTaskLeaseBase, path: path, use: use) }
        catch { notice = String(localized: "mac.run.fileUnavailable") }
    }

    func withOutputFile(_ step: HostAgentToolActivity, artifact: ToolArtifactReference,
                        use: @escaping @MainActor @Sendable (URL) -> Void) async {
        guard let owner = selectedConversationWorkspace, owner.id == step.outputWorkspaceID,
              let conversationID = selectedID, step.mediaArtifacts.contains(artifact) else {
            notice = String(localized: "mac.run.fileUnavailable")
            return
        }
        let base = personalTaskLeaseBase
        let work = Task.detached(priority: .userInitiated) {
            try MacAgentWorkspaceTools.withWorkspaceFile(owner, privateTaskRootBase: base,
                path: artifact.relativePath, artifact: artifact) { url in
                // Keep the scoped bookmark and verified descriptor alive for the Finder request.
                DispatchQueue.main.sync {
                    guard self.selectedID == conversationID, self.selectedConversationWorkspace?.id == owner.id,
                          !self.isTerminating else { return }
                    use(url)
                }
            }
        }
        do {
            try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        } catch {
            if !Task.isCancelled, selectedID == conversationID, selectedConversationWorkspace?.id == owner.id {
                notice = String(localized: "mac.run.fileUnavailable")
            }
        }
    }

    private func loadToolActivity(runID: UUID, conversationID: UUID, runtime: FloeMacSelfRuntime) async {
        guard selectedID == conversationID else {
            // A background run's live rows lack durable receipts. Recover them when it is next opened.
            runToolActivity[runID] = nil
            return
        }
        let selection = historySelection
        guard let events = try? await runtime.recentRunEvents(runID: runID, limit: 250),
              selectedID == conversationID, historySelection == selection, !Task.isCancelled else { return }
        let owner = selectedConversationWorkspace?.id
        let steps = await Self.decodeToolActivity(events, conversationID: conversationID, workspaceID: owner)
        guard selectedID == conversationID, historySelection == selection,
              selectedConversationWorkspace?.id == owner, !Task.isCancelled else { return }
        if !steps.isEmpty || runToolActivity[runID] != nil { runToolActivity[runID] = steps }
    }

    @concurrent private static func decodeToolActivity(_ events: [RunEventRecord], conversationID: UUID,
                                                       workspaceID: UUID?) async -> [HostAgentToolActivity] {
        struct FileArgument: Decodable { var path: String }
        var paths: [String: String] = [:]
        var steps: [HostAgentToolActivity] = []
        var indexes: [String: Int] = [:]
        for event in events where event.kind == .toolRequest || event.kind == .toolResult {
            guard let values = try? JSONDecoder().decode([String: String].self, from: Data(event.payloadJSON.utf8)),
                  let id = values["id"], let status = values["status"] else { continue }
            let summary = values["summary"].flatMap { CredentialMessagePart.clipboardText(String($0.prefix(700))) }
            if event.kind == .toolRequest, let name = values["tool"],
               [MacAgentWorkspaceCreateFileTool.name, MacAgentWorkspaceReplaceTextTool.name].contains(name),
               let json = values["input"], let path = try? JSONDecoder().decode(FileArgument.self, from: Data(json.utf8)).path {
                paths[id] = path
            }
            let index: Int
            if let existing = indexes[id] {
                index = existing
                steps[index].state = status
                steps[index].summary = summary
            } else if let name = values["tool"], !name.isEmpty {
                index = steps.count
                indexes[id] = index
                steps.append(.init(id: id, toolName: name, state: status, summary: summary))
            } else { continue }
            guard event.kind == .toolResult else { continue }
            if status == "ok", values["dispatched"] == "true", values["tool"] == steps[index].toolName,
               let owner = values["workspaceID"].flatMap(UUID.init(uuidString:)), let path = paths[id] {
                steps[index].outputPath = path
                steps[index].outputWorkspaceID = owner
            }
            steps[index].applyMediaReceipt(values, conversationID: conversationID, workspaceID: workspaceID)
        }
        return Array(steps.suffix(40))
    }
    #endif

    // MARK: - Provider store

    /// Reads the persisted list, migrating the 1.3.0 single-profile account
    /// on first use. Reads are non-destructive: invalid or duplicate records
    /// fail closed (surfaced as the existing Keychain-unavailable notice)
    /// and the stored bytes are never rewritten by a read.
    private func loadProviderStore() throws -> ProviderListEnvelope {
        #if FLOE_UNIFIED_MAC && FLOE_MAC_HOST_SMOKE
        if vault == nil { return ProviderListEnvelope(accounts: accounts, selectedModelID: selectedModelID) }
        #endif
        guard let vault else { return ProviderListEnvelope() }
        do {
            return try JSONDecoder().decode(ProviderListEnvelope.self, from: vault.read(account: Self.providerListAccount))
        } catch KeychainStoreError.itemNotFound {
            do {
                let old = try JSONDecoder().decode(HostAgentProvider.self, from: vault.read(account: Self.settingsAccount))
                try old.validate()
                var store = ProviderListEnvelope(accounts: [HostProviderAccount(old)], selectedModelID: old.model.id)
                store.normalizeSelection()
                try persistProviderStore(store)
                return store
            } catch KeychainStoreError.itemNotFound { return ProviderListEnvelope() }
        }
    }

    private func persistProviderStore(_ store: ProviderListEnvelope) throws {
        guard let vault else { return }
        let encoder = JSONEncoder()
        try vault.store(account: Self.providerListAccount, secret: encoder.encode(store))
        if let selected = store.selected { try? vault.store(account: Self.settingsAccount, secret: encoder.encode(selected)) }
        else { try? vault.delete(account: Self.settingsAccount) }
    }

    private func reloadProviders() {
        guard vault != nil else {
            providers = []
            accounts = []
            selectedModelID = nil
            selectedProviderID = nil
            modelName = nil
            return
        }
        do {
            applyProviderStore(try loadProviderStore())
        } catch {
            notice = String(localized: "host.chat.keychainUnavailable")
        }
    }

    private func applyProviderStore(_ store: ProviderListEnvelope) {
        accounts = store.accounts
        providers = store.providers
        selectedModelID = store.selectedModelID
        #if FLOE_UNIFIED_MAC
        reconcileAuxiliaryModels()
        refreshAutomaticReviewers()
        #endif
        selectedProviderID = store.selected?.profile.id
        modelName = store.selected?.model.displayName
    }

    /// Serialized list mutation: load, mutate, persist, then republish. Any
    /// Keychain read/write or decode failure leaves the stored bytes
    /// untouched and reports the existing local error notices.
    @discardableResult
    private func updateProviderStore(_ mutation: (inout ProviderListEnvelope) throws -> Void) -> Bool {
        #if !(FLOE_UNIFIED_MAC && FLOE_MAC_HOST_SMOKE)
        guard vault != nil else { return false }
        #endif
        guard !isSending, !isTerminating, let release = admit() else { return false }
        defer { release() }
        do {
            var store = try loadProviderStore()
            try mutation(&store)
            try store.validate()
            store.normalizeSelection()
            try persistProviderStore(store)
            applyProviderStore(store)
            notice = nil
            return true
        } catch is KeychainStoreError, is DecodingError {
            notice = String(localized: "host.chat.keychainUnavailable")
            return false
        } catch {
            notice = String(localized: "host.chat.providerSaveFailed")
            return false
        }
    }

    // MARK: - Model discovery

    /// Live result state for the provider editor's model listing. Results
    /// come straight from the endpoint's own listing through the shared
    /// factory adapter; nothing is invented locally.
    enum HostModelDiscoveryState: Equatable {
        /// No request yet, or the draft fields are not ready (blank endpoint
        /// or a key still required before discovery may run).
        case idle
        case discovering
        case succeeded(modelCount: Int)
        /// The endpoint publishes no model listing (subscription gateways):
        /// manual model entry is the honest path.
        case listingUnavailable
        /// Redacted, localized failure the editor shows next to the manual
        /// model field.
        case failed(String)
    }

    /// Live model candidates for the editor's current draft fields. Every
    /// entry keeps the capability metadata the endpoint reported.
    @Published private(set) var discoveredModels: [ModelProfile] = []
    @Published private(set) var modelDiscoveryState: HostModelDiscoveryState = .idle

    /// Debounce for automatic discovery while the user types.
    static let modelDiscoveryDebounceNanoseconds: UInt64 = 600_000_000
    private var modelDiscoveryGeneration: UInt64 = 0
    private var modelDiscoveryTask: Task<Void, Never>?

    /// Starts one model-listing pass for the editor's draft fields. Every
    /// call invalidates the previous pass synchronously: the old task is
    /// cancelled, the generation is bumped and the visible stale results are
    /// cleared before this function returns, so a stale listing can never
    /// cross a provider, endpoint or key change. The debounced form waits
    /// briefly so a burst of edits collapses into one request; intermediate
    /// endpoints the user typed through never receive a request.
    func requestModelDiscovery(endpoint: String, protocolKind: ModelProtocol, apiKey: String,
                               debounce: Bool, allowsPlainHTTP: Bool = false, providerID: UUID? = nil,
                               presetID: ProviderTemplateID? = nil) {
        guard !isTerminating else { return }
        modelDiscoveryGeneration &+= 1
        let generation = modelDiscoveryGeneration
        modelDiscoveryTask?.cancel()
        discoveredModels = []
        modelDiscoveryState = .idle
        let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        modelDiscoveryTask = Task { [weak self] in
            if debounce {
                try? await Task.sleep(nanoseconds: Self.modelDiscoveryDebounceNanoseconds)
            }
            guard !Task.isCancelled, let self else { return }
            await self.runModelDiscovery(generation: generation, endpoint: trimmedEndpoint,
                                         protocolKind: protocolKind, apiKey: trimmedKey,
                                         allowsPlainHTTP: allowsPlainHTTP, providerID: providerID, presetID: presetID)
        }
    }

    /// Abandons any in-flight listing and clears the live results. Called
    /// when the editor closes or switches records.
    func cancelModelDiscovery() {
        modelDiscoveryGeneration &+= 1
        modelDiscoveryTask?.cancel()
        modelDiscoveryTask = nil
        modelDiscoveryState = .idle
        discoveredModels = []
    }

    #if FLOE_UNIFIED_MAC
    func testProviderConnection(endpoint: String, protocolKind: ModelProtocol, modelID: String,
                                key: String, allowsPlainHTTP: Bool = false, providerID: UUID? = nil,
                                presetID: ProviderTemplateID? = nil) async throws {
        guard isReady, !isTerminating, let release = admit() else { throw CancellationError() }
        defer { release() }
        var config = try HostProviderAccount.configured(name: nil, endpoint: endpoint, protocolKind: protocolKind,
            apiKey: key, presetID: presetID?.rawValue, allowsPlainHTTP: allowsPlainHTTP, catalog: modelProviderCatalog)
        config.profile.nonSecretHeaders = savedHeaders(for: providerID, endpoint: config.profile.baseURL)
        let credentials = ProviderCredentials(apiKey: config.apiKey.isEmpty ? nil : config.apiKey)
        try await ProviderConnectionProbe.testConnection(provider: config.profile, credentials: credentials,
            modelRemoteID: modelID, adapter: ProviderAdapterFactory().adapter(for: config.profile))
    }

    func testProviderModel(endpoint: String, protocolKind: ModelProtocol, modelID: String, key: String,
                           allowsPlainHTTP: Bool, providerID: UUID?, presetID: ProviderTemplateID?,
                           testsTools: Bool = false) async -> MacProviderDiagnostic {
        guard isReady, !isTerminating, let release = admit() else { return .init(result: .cancelled) }
        defer { release() }
        let id = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, var account = try? HostProviderAccount.configured(name: nil, endpoint: endpoint,
            protocolKind: protocolKind, apiKey: key, presetID: presetID?.rawValue,
            allowsPlainHTTP: allowsPlainHTTP, catalog: modelProviderCatalog) else { return .init(result: .rejected) }
        account.profile.nonSecretHeaders = savedHeaders(for: providerID, endpoint: account.profile.baseURL)
        let model = ModelProfile(providerID: account.profile.id, remoteModelID: id, displayName: id,
                                 limits: .init(contextTokens: 1024, maxOutputTokens: 128),
                                 capabilities: testsTools ? [.text, .tools] : [.text])
        return await MacProviderDiagnostic.verify(provider: account.profile, model: model,
            credentials: .init(apiKey: account.apiKey.isEmpty ? nil : account.apiKey),
            adapter: ProviderAdapterFactory().adapter(for: account.profile), testsTools: testsTools)
    }
    #endif

    private func savedHeaders(for accountID: UUID?, endpoint: URL) -> [String: String] {
        guard let accountID, let saved = accounts.first(where: { $0.id == accountID }),
              saved.profile.baseURL == endpoint else { return [:] }
        return saved.profile.nonSecretHeaders
    }

    private func runModelDiscovery(generation: UInt64, endpoint: String,
                                   protocolKind: ModelProtocol, apiKey: String, allowsPlainHTTP: Bool,
                                   providerID: UUID?, presetID: ProviderTemplateID?) async {
        // The endpoint must parse to an absolute http(s) URL before any
        // network work; everything else stays idle.
        guard !endpoint.isEmpty,
              let url = URL(string: endpoint),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host?.isEmpty == false else {
            applyModelDiscoveryResult(generation: generation, state: .idle, models: [])
            return
        }
        // Subscription gateways publish no `/models` listing; their honest
        // path here is manual model entry, never a fabricated catalog.
        let preset = ProviderPreset.all.first { $0.id == presetID } ?? ProviderPreset.preset(for: .custom, baseURL: url)
        guard preset.supportsModelDiscovery else {
            applyModelDiscoveryResult(generation: generation, state: .listingUnavailable, models: [])
            return
        }
        // A blank key is allowed only for keyless (local) endpoints; every
        // other listing runs with the exact current key and the key is sent
        // only to this settled endpoint.
        guard preset.authStyle == .none || !apiKey.isEmpty || (allowsPlainHTTP && url.isLocalOrPrivateNetwork) else {
            applyModelDiscoveryResult(generation: generation, state: .idle, models: [])
            return
        }
        // The same key admission rule as save: control characters are never
        // transmitted.
        guard !apiKey.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            applyModelDiscoveryResult(generation: generation,
                                      state: .failed(String(localized: "mac.provider.keyInvalid")), models: [])
            return
        }
        applyModelDiscoveryResult(generation: generation, state: .discovering, models: [])
        do {
            var profile = ProviderProfile(kind: preset.kind, wireProtocol: protocolKind,
                                          baseURL: url, displayName: nil, presetID: preset.id.rawValue)
            profile.allowsPlainHTTP = allowsPlainHTTP
            profile.nonSecretHeaders = savedHeaders(for: providerID, endpoint: url)
            try ProviderConfigurationValidation.validate(profile)
            let adapter = ProviderAdapterFactory().adapter(for: profile)
            let models = try await adapter.listModels(
                provider: profile,
                credentials: ProviderCredentials(apiKey: apiKey.isEmpty ? nil : apiKey)
            )
            try Task.checkCancellation()
            applyModelDiscoveryResult(generation: generation,
                                      state: .succeeded(modelCount: models.count), models: models)
        } catch is CancellationError {
            // A newer request owns the editor now; it republishes state.
        } catch {
            let message = SecretRedactor.redact(error.localizedDescription,
                                                secret: apiKey.isEmpty ? nil : apiKey)
            applyModelDiscoveryResult(generation: generation, state: .failed(message), models: [])
        }
    }

    private func applyModelDiscoveryResult(generation: UInt64, state: HostModelDiscoveryState,
                                           models: [ModelProfile]) {
        guard generation == modelDiscoveryGeneration else { return }
        modelDiscoveryState = state
        discoveredModels = models
    }

    private func admit() -> ReleaseWork? {
        guard !isTerminating else { return nil }
        do {
            return try admitWork()
        } catch {
            notice = String(localized: "host.chat.endingSession")
            return nil
        }
    }

    #if FLOE_MAC_HOST_SMOKE
    /// Debug-only fixture for the packaged App smoke: installs an in-memory
    /// provider aimed at the coordinator's loopback mock so an ordinary send
    /// runs without a project and without touching the Keychain, user
    /// providers or any persisted artifact. Loopback http only; production
    /// vault-backed hosts never enter this path.
    @discardableResult
    func useNativeCommandFixture(endpoint: URL) -> Bool {
        guard vault == nil, isReady, !isTerminating,
              endpoint.scheme == "http",
              endpoint.host == "127.0.0.1" || endpoint.host == "localhost",
              endpoint.port != nil,
              let config = try? HostAgentProvider(endpoint: endpoint.absoluteString,
                  protocolKind: .openAIChatCompletions, modelID: "native-mac-fixture", apiKey: "",
                  supportsTools: true, allowsPlainHTTP: true) else { return false }
        providers = [config]
        selectedProviderID = config.profile.id
        selectedModelID = config.model.id
        return true
    }

    // Used only by the packaged App smoke command with its temporary
    // database and Keychain disabled. The adapter never creates a request.
    func verifyChatSmoke(reply: String = "Synthetic persisted reply.", followUp: String? = nil,
                         expectedAttachmentText: String? = nil,
                         admissionIsClosedToInstall: () -> Bool = { true }) async -> Bool {
        let initialOwner = selectedID
        guard vault == nil, isReady, let runtime, !isSending, (followUp == nil) == (initialOwner == nil),
              let config = try? HostAgentProvider(endpoint: "https://example.invalid/v1",
                  protocolKind: .openAIChatCompletions, modelID: "mac-smoke", apiKey: "") else { return false }
        let prompt = followUp ?? "Synthetic Mac chat"
        guard beginSend(prompt, runtime: runtime,
                  provider: .init(provider: config.profile, model: config.model,
                                  adapter: SmokeChatAdapter(expectedAttachmentText: expectedAttachmentText, reply: reply),
                                  credentials: .init())) else { return false }
        let heldAdmission = admissionIsClosedToInstall()
        let deadline = ContinuousClock.now + .seconds(8)
        while isSending && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !isSending, notice == nil, let conversationID = selectedID else { return false }
        if let initialOwner {
            guard conversationID == initialOwner, messages.suffix(2).map(\.role) == ["user", "assistant"] else { return false }
        } else {
            guard messages.map(\.role) == ["user", "assistant"],
                  conversations.first(where: { $0.id == conversationID })?.title == prompt else { return false }
        }
        await select(conversationID)
        return heldAdmission && messages.suffix(2).map(\.content) == [prompt, reply]
    }

    #if FLOE_UNIFIED_MAC
    func verifyProviderAccountsSmoke() async -> Bool {
        guard vault == nil else { return false }
        let scope = "org.floeagent.qa.model-catalog." + UUID().uuidString
        let fixture = HostAgentWorkspace(supportDirectory: supportDirectory, namespace: scope,
            useKeychain: true, preferences: preferences, admitWork: { {} })
        guard let vault = fixture.vault else { return false }
        defer {
            try? vault.delete(account: Self.providerListAccount)
            try? vault.delete(account: Self.settingsAccount)
        }
        do {
            struct OldCatalog: Encodable {
                var version = 1
                let providers: [HostAgentProvider]
                let selectedProviderID: UUID
            }
            let a = try HostAgentProvider(displayName: "Example A", endpoint: "https://example.invalid/v1",
                protocolKind: .openAIChatCompletions, modelID: "base", apiKey: "synthetic-A")
            let b = try HostAgentProvider(displayName: "Example B", endpoint: "https://example.invalid/v1",
                protocolKind: .openAIChatCompletions, modelID: "base", apiKey: "synthetic-B")
            try vault.store(account: Self.providerListAccount, secret: JSONEncoder().encode(OldCatalog(providers: [a,b], selectedProviderID: b.profile.id)))
            fixture.reloadProviders()
            guard fixture.accounts.count == 2, fixture.selectedModelID == b.model.id else { return false }
            let second = ModelProfile(providerID: a.profile.id, remoteModelID: "vision", displayName: "Vision",
                                      limits: a.model.limits, capabilities: [.text, .vision])
            guard fixture.addProviderModel(providerID: a.profile.id, model: second), fixture.selectDefaultModel(second.id),
                  !fixture.addProviderModel(providerID: a.profile.id, model: second),
                  fixture.updateProviderOptions(providerID: a.profile.id, modelID: second.id, enabled: true, compatibility: true,
                    headers: ["X-Project": "fixture"], displayName: "Vision review", hidden: true, omitReasoning: true)
            else { return false }
            var stored = try fixture.loadProviderStore()
            guard stored.accounts.count == 2, stored.accounts[0].models.count == 2, stored.selectedModelID != second.id,
                  stored.accounts[0].models.last?.displayName == "Vision review", stored.accounts[0].apiKey == "synthetic-A",
                  stored.accounts[0].profile.nonSecretHeaders == ["X-Project": "fixture"],
                  stored.accounts[1].apiKey == "synthetic-B", stored.accounts[1].profile.nonSecretHeaders.isEmpty,
                  fixture.setProviderModelEnabled(modelID: second.id, enabled: false),
                  fixture.removeProviderModel(modelID: second.id), fixture.removeProviderModel(modelID: a.model.id)
            else { return false }
            stored = try fixture.loadProviderStore()
            guard stored.accounts.count == 2, stored.accounts[0].models.isEmpty, stored.selectedModelID == b.model.id,
                  fixture.addProviderModel(providerID: a.profile.id, model: second), fixture.removeProvider(id: a.profile.id),
                  fixture.removeProvider(id: b.profile.id) else { return false }
            fixture.reloadProviders()
            guard fixture.accounts.isEmpty, fixture.selectedModelID == nil,
                  fixture.addProvider(name: "Empty", endpoint: a.profile.baseURL.absoluteString, protocolKind: .openAIChatCompletions,
                                      modelID: "", key: "synthetic-C"), let empty = fixture.accounts.first, empty.models.isEmpty,
                  fixture.addProviderModel(providerID: empty.id, model: second),
                  fixture.updateProvider(id: empty.id, name: "Renamed", endpoint: a.profile.baseURL.absoluteString,
                      protocolKind: .openAIChatCompletions, modelID: second.remoteModelID, key: "synthetic-D",
                      supportsImages: true, editingModelID: second.id) else { return false }
            let saved = try fixture.loadProviderStore()
            guard saved.accounts.count == 1, saved.accounts.first?.apiKey == "synthetic-D",
                  saved.accounts.first?.models.first?.id == second.id, saved.accounts.first?.name == "Renamed",
                  saved.selectedModelID == second.id,
                  fixture.addProvider(name: "Alternate", endpoint: "https://example.invalid/v1",
                    protocolKind: .openAIChatCompletions, modelID: "alternate", key: "synthetic-alternate"),
                  let alternate = fixture.accounts.last, let alternateModel = alternate.models.first,
                  fixture.selectedModelID == second.id, fixture.selectComposerModel(alternateModel.id),
                  try fixture.configuration()?.model.id == alternateModel.id,
                  try fixture.loadProviderStore().selectedModelID == second.id,
                  fixture.removeProvider(id: alternate.id),
                  fixture.addProvider(name: "Studio", endpoint: ProviderPreset.volcengineArk.defaultBaseURL.absoluteString,
                    protocolKind: .openAIChatCompletions, modelID: "test-image", key: "synthetic-media",
                    presetID: ProviderTemplateID.volcengineArk.rawValue, role: .image),
                  let studio = fixture.accounts.last, let image = studio.models.first,
                  studio.profile.kind == .volcengineArk, image.supportsImageGenerationSurface,
                  !image.supportsChatAgentSurface, !fixture.selectDefaultModel(image.id)
            else { return false }
            var video = ModelProfile(providerID: studio.id, remoteModelID: "test-video", displayName: "Video",
                                     limits: image.limits, capabilities: [.text])
            ProviderCatalogServiceRole.video.configureNewModel(&video)
            guard fixture.addProviderModel(providerID: studio.id, model: video),
                  fixture.setProviderModelEnabled(modelID: image.id, enabled: false),
                  fixture.updateProvider(id: studio.id, name: "Studio", endpoint: studio.profile.baseURL.absoluteString,
                      protocolKind: studio.profile.wireProtocol, modelID: image.remoteModelID, key: studio.apiKey,
                      presetID: studio.presetID, editingModelID: image.id),
                  fixture.setAccountEnabled(id: studio.id, enabled: false),
                  fixture.updateProviderAccount(id: studio.id, name: "Media", endpoint: studio.profile.baseURL.absoluteString,
                      protocolKind: studio.profile.wireProtocol, key: studio.apiKey, presetID: studio.presetID,
                      allowsPlainHTTP: false)
            else { return false }
            fixture.reloadProviders()
            guard let reloaded = fixture.accounts.first(where: { $0.id == studio.id }),
                  reloaded.name == "Media", reloaded.apiKey == studio.apiKey, reloaded.initialRole == .image,
                  !reloaded.profile.isEnabled, reloaded.models.count == 2,
                  reloaded.models.contains(where: { $0.id == image.id && !$0.isEnabled && $0.supportsImageGenerationSurface }),
                  reloaded.models.contains(where: { $0.id == video.id && $0.isEnabled && $0.supportsVideoGenerationSurface }),
                  !reloaded.models.contains(where: { $0.supportsChatAgentSurface || $0.supportsGeneralAuxiliaryLLM }),
                  fixture.setAccountEnabled(id: studio.id, enabled: true)
            else { return false }
            guard fixture.selectedModelID == second.id,
                  fixture.setAccountEnabled(id: empty.id, enabled: false), fixture.selectedModelID == nil,
                  !fixture.selectDefaultModel(second.id), !fixture.selectDefaultModel(video.id),
                  fixture.setAccountEnabled(id: empty.id, enabled: true), fixture.selectedModelID == second.id
            else { return false }
            var legacyMedia = second
            legacyMedia.id = UUID()
            legacyMedia.remoteModelID = "legacy-media-as-text"
            guard fixture.addProviderModel(providerID: studio.id, model: legacyMedia),
                  fixture.assignMediaRole(.image, to: legacyMedia.id, providerID: studio.id),
                  let adopted = fixture.providers.first(where: { $0.model.id == legacyMedia.id })
            else { return false }
            return adopted.model.supportsImageGenerationSurface && !adopted.canSelectAsPrimary && fixture.selectedModelID == second.id
        } catch { return false }
    }

    func verifyAuxiliaryModelsSmoke(endpoint: URL, showConfiguredModels: @MainActor () async -> Void) async -> Bool {
        guard vault == nil, let runtime, !isSending, endpoint.host == "127.0.0.1",
              var primary = try? HostAgentProvider(endpoint: endpoint.absoluteString, protocolKind: .openAIChatCompletions,
                  modelID: "task-primary", apiKey: "fixture-primary", allowsPlainHTTP: true),
              var helper = try? HostAgentProvider(endpoint: endpoint.absoluteString, protocolKind: .openAIChatCompletions,
                  modelID: "task-helper", apiKey: "fixture-helper", supportsImages: true, allowsPlainHTTP: true)
        else { return false }
        let original = providers
        let originalAccounts = accounts
        let originalText = auxiliaryPreferences.generalAuxiliaryLLMModelID
        let originalVision = auxiliaryPreferences.visionModelID
        defer {
            providers = original
            accounts = originalAccounts
            setAuxiliaryModel(originalText, for: .text)
            setAuxiliaryModel(originalVision, for: .vision)
        }
        primary.profile.nonSecretHeaders = ["X-Floe-Route": "primary"]
        helper.profile.nonSecretHeaders = ["X-Floe-Route": "helper"]
        var second = primary
        second.model = ModelProfile(providerID: primary.profile.id, remoteModelID: "task-fast",
                                    displayName: "Fast project model", limits: primary.model.limits, capabilities: [.text])
        providers = [primary, second, helper]
        var group = HostProviderAccount(primary)
        group.models.append(second.model)
        accounts = [group, HostProviderAccount(helper)]
        setAuxiliaryModel(nil, for: .text)
        guard auxiliaryText(for: primary.binding())?.model.id == primary.model.id else { return false }
        setAuxiliaryModel(helper.model.id, for: .text)
        setAuxiliaryModel(helper.model.id, for: .vision)
        setAuxiliaryModel(primary.model.id, for: .vision)
        guard selectedAuxiliary(.vision)?.model.id == helper.model.id,
              let data = preferences.data(forKey: Self.auxiliaryPreferencesKey),
              let stored = try? JSONDecoder().decode(ModelSelectionPreferences.self, from: data),
              stored.generalAuxiliaryLLMModelID == helper.model.id, stored.visionModelID == helper.model.id
        else { return false }
        await showConfiguredModels()
        await select(nil)
        selectComposerModel(primary.model.id)
        guard send("Summarize the project notes") else { return false }
        let deadline = ContinuousClock.now + .seconds(12)
        while (isSending || !namingTasks.isEmpty) && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(35))
        }
        guard let id = selectedID, !isSending,
              messages.last?.content == "Summary from primary",
              conversations.first(where: { $0.id == id })?.title == "Project Notes",
              await changeConversationMetadata(id: id, change: .rename("My project")),
              (try? await runtime.saveAutomaticTitle("Late title", conversationID: id)) == false
        else { return false }
        return (try? await runtime.conversations().first(where: { $0.id == id })?.title) == "My project"
    }

    var smokeRenderedStream: (owner: UUID?, bytes: Int)?

    func seedPerformanceHistory(conversationID: UUID, count: Int) async throws {
        guard vault == nil, let runtime, selectedID == conversationID, !isSending else { throw CancellationError() }
        let database = try DatabaseManager(path: runtime.databaseURL)
        let store = SQLiteConversationStore(database: database)
        do {
            for index in 0..<count {
                let role = index.isMultiple(of: 2) ? "user" : "assistant"
                try await store.appendMessage(PersistedMessage(
                    id: UUID(), conversationID: conversationID, role: role,
                    content: "Fixture history \(index).\n\nA short line for the **workspace**.",
                    createdAt: Date(timeIntervalSince1970: 2_000 + Double(index))
                ))
            }
        } catch {
            try? await database.close()
            throw error
        }
        try await database.close()
    }

    func seedSwitchTasks() async throws -> [UUID] {
        guard vault == nil, let runtime else { throw CancellationError() }
        let store = try await runtime.transcriptReadStores().conversations
        var ids: [UUID] = []
        for i in 0..<10 {
            let id = UUID()
            let now = Date()
            try await store.saveConversationWithCanonicalWorkspace(
                ConversationRecord(id: id, title: "Switch \(i)", createdAt: now, updatedAt: now))
            try await store.appendMessage(PersistedMessage(id: UUID(), conversationID: id, role: "user",
                                                            content: id.uuidString, createdAt: now))
            ids.append(id)
        }
        try await reloadConversations(using: runtime)
        return ids
    }

    func verifyConversationHistorySmoke(reference: URL) async -> Bool {
        guard vault == nil, let runtime, let id = selectedID, !isSending,
              let config = try? HostAgentProvider(endpoint: "https://example.invalid/v1",
                  protocolKind: .openAIChatCompletions, modelID: "mac-smoke", apiKey: "") else { return false }
        var stage = "seed"
        defer {
            if stage != "complete" {
                smokeRunDiagnostics.append("Shared history fixture failed at \(stage), loaded=\(messages.count), earlier=\(hasEarlierMessages).")
            }
        }
        do {
            let database = try DatabaseManager(path: runtime.databaseURL)
            let store = SQLiteConversationStore(database: database)
            for index in 0..<105 {
                try await store.appendMessage(PersistedMessage(
                    id: UUID(), conversationID: id, role: "assistant",
                    content: "Fixture earlier message \(index)",
                    createdAt: Date(timeIntervalSince1970: 1_000 + Double(index))
                ))
            }
            try await database.close()
            stage = "latest page"
            await select(id)
            guard messages.count == ThreadHistoryPager.latestMessageWindow, hasEarlierMessages else { return false }
            stage = "transcript export"
            let transcript = try await transcript(conversationID: id)
            let exported = MacWorkspaceRootView.markdownTranscript(name: "Fixture", messages: transcript)
            let plain = MacWorkspaceRootView.readableTranscript(name: "Fixture", messages: transcript, markdown: false)
            let structured = reference.deletingLastPathComponent().appendingPathComponent("export-" + UUID().uuidString + ".jsonl")
            defer { try? FileManager.default.removeItem(at: structured) }
            try await exportStructuredConversation(conversationID: id, to: structured)
            let rows = try String(contentsOf: structured, encoding: .utf8).split(separator: "\n")
            guard plain.hasPrefix("Fixture\n"), plain.contains("Fixture earlier message 0"),
                  let first = rows.first, let last = rows.last,
                  let manifest = try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any],
                  let completed = try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any],
                  manifest["conversationID"] as? String == id.uuidString,
                  completed["messageCount"] as? Int == transcript.count else { return false }

            guard transcript.count == 107, let earliest = transcript.first,
                  exported.contains("Fixture earlier message 0\n"),
                  exported.contains("Synthetic persisted reply.") else { return false }
            stage = "legacy messages before newer runs"
            let latestTimeline = ThreadTimelineBuilder.buildConversation(messages: messages, runs: transcriptRuns,
                eventsByRun: transcriptEventsByRun, liveRunID: nil, isRunning: false,
                liveStreamedText: "", liveReasoningText: "", pendingApprovals: [])
            guard let oldestLoaded = messages.first,
                  latestTimeline.first?.id == "assistant.\(oldestLoaded.id.uuidString)",
                  case .terminal? = latestTimeline.last else { return false }
            stage = "exact search"
            let search = ThreadSearchModel(
                provider: { await self.searchTranscript($0, in: id) },
                reveal: { await self.revealMessage($0.messageID, in: id) }
            )
            search.begin()
            search.query = "\"Fixture earlier message 0\""
            await search.retry()
            guard search.hits.map(\.id) == [earliest.id], search.focusedMessageID == earliest.id,
                  search.errorText == nil, messages.first?.id == earliest.id,
                  messages.count < transcript.count, hasEarlierMessages else { return false }
            stage = "close find"
            search.end()
            guard search.hits.isEmpty, search.focusedMessageID == nil else { return false }
            stage = "earlier pages"
            let beforeFirstPage = messages.count
            await loadEarlierMessages()
            guard messages.count == beforeFirstPage + ThreadHistoryPager.earlierMessageWindow else { return false }
            for _ in 0..<3 where hasEarlierMessages {
                await loadEarlierMessages()
            }
            guard messages.map(\.id) == transcript.map(\.id), !hasEarlierMessages,
                  let attachment = stageAttachments([reference]).first else { return false }
            stage = "send with history open"
            let provider = FloeMacSelfProviderBinding(provider: config.profile, model: config.model,
                                                      adapter: SmokeChatAdapter(expectedAttachmentText: "Synthetic attachment"),
                                                      credentials: .init())
            guard beginSend("Fixture follow-up", runtime: runtime, provider: provider), await waitForSmokeRun(),
                  messages.count == 109, messages.first?.id == transcript.first?.id,
                  messages.contains(where: { $0.content == "Fixture follow-up" }),
                  messages.last?.content == "Synthetic persisted reply." else { return false }
            stage = "reopen the attachment"
            await select(nil)
            await select(id)
            var resolved: URL?
            await withSavedAttachment(id: attachment.id, conversationID: id) { resolved = $0 }
            guard resolved?.standardizedFileURL == reference.standardizedFileURL,
                  messages.contains(where: { $0.parts.contains(where: { $0.attachmentID == attachment.id }) }) else {
                return false
            }
            stage = "complete"
            return true
        } catch {
            return false
        }
    }

    func verifyTaskMoveSmoke(_ id: UUID, project: WorkspaceRecord) async -> Bool {
        guard vault == nil, !isSending else { return false }
        await select(id)
        let messagesBefore = messages.map(\.id)
        guard !messagesBefore.isEmpty, let personal = selectedConversationWorkspace, personal.kind == .privateTask,
              await moveTask(id, to: project.id), selectedConversationWorkspace?.id == project.id,
              projectTaskMembership?[project.id]?.contains(id) == true else {
            return false
        }
        await select(nil)
        await select(id)
        guard selectedConversationWorkspace?.id == project.id, messages.map(\.id) == messagesBefore,
              await moveTask(id, to: nil) else { return false }
        await select(id)
        guard let detached = projectTaskMembership, detached[project.id]?.contains(id) != true else { return false }
        return selectedConversationWorkspace?.id == personal.id && messages.map(\.id) == messagesBefore
            && conversations.first(where: { $0.id == id })?.isPinned == true
    }

    #endif

    private struct SmokeChatAdapter: ProviderAdapter {
        let protocolKind: ModelProtocol = .openAIChatCompletions
        var expectedAttachmentText: String? = nil
        var reply = "Synthetic persisted reply."

        func stream(request: ProviderStreamRequest,
                    credentials: ProviderCredentials) -> AsyncThrowingStream<AgentEvent, Error> {
            AsyncThrowingStream { continuation in
                let received = expectedAttachmentText.map { marker in
                    request.effectiveMessages.contains { message in
                        message.role == "user" && message.content.contains { part in
                            if case .text(let text) = part { return text.contains(marker) }
                            return false
                        }
                    }
                } ?? true
                let reply = received ? self.reply : "Required attachment absent."
                continuation.yield(.textDelta(.init(text: reply)))
                continuation.yield(.completed(.init(stopReason: .endTurn)))
                continuation.finish()
            }
        }

        func listModels(provider: ProviderProfile, credentials: ProviderCredentials) async throws -> [ModelProfile] {
            []
        }
    }

    #if FLOE_UNIFIED_MAC
    func verifyCrossTaskApproval(project: WorkspaceRecord, folder: URL,
                                 peer: DeviceHistorySyncCenter? = nil, peerID: String = "") async -> [String: Bool] {
        guard vault == nil, !isSending, let runtime else { return ["fixture": false] }
        await select(nil)
        guard await setApprovalMode(.ask, asDefault: true) else { return ["policy": false] }
        var cards: [HostAgentApproval] = []
        for filename in ["remote.txt", "visible.txt"] {
            await select(nil)
            guard let provider = smokeProvider(.createFile(filename)),
                  beginSend("Create " + filename, runtime: runtime, provider: provider,
                            workspaceID: project.id, mode: .agent) else { return ["start": false] }
            let until = ContinuousClock.now + .seconds(8)
            while pendingApproval == nil && isSending && ContinuousClock.now < until {
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard let card = pendingApproval, card.path == filename else { return ["card": false] }
            cards.append(card)
        }
        let a = cards[0], b = cards[1]
        let local = await resolveApproval(a, allow: true, remember: nil, rememberScopedTool: nil)
        let invalid = await resolveApproval(a, allow: true, remember: nil, rememberScopedTool: .toolSession, fromRemoteTask: true)
        guard case .taskDetail(let detail)? = try? await runRemoteControl(.taskDetail(conversationID: a.conversationID)),
              let token = detail.pendingApproval?.callID else { return ["detail": false] }
        let stale = try? await runRemoteControl(.resolveApproval(operationID: UUID(), conversationID: a.conversationID,
            runID: a.runID, callID: UUID().uuidString, decision: .allow()))
        let command = DeviceRemoteControlRequest.resolveApproval(operationID: UUID(), conversationID: a.conversationID,
            runID: a.runID, callID: token, decision: .allow())
        let untrusted = try? await handleRemoteControl(peer: "unpaired-fixture", request: command)
        let approved: Bool
        let duplicate: Bool
        if let peer {
            do {
                let page = try await peer.remoteTaskPage(from: peerID)
                guard page.tasks.contains(where: { $0.id == a.conversationID && $0.hasPendingApproval }),
                      page.tasks.contains(where: { $0.id == b.conversationID && $0.hasPendingApproval })
                else { return ["pairedList": false] }
                let remote = try await peer.remoteTaskDetail(a.conversationID, from: peerID)
                guard let approval = remote.pendingApproval, approval.callID == token,
                      approval.argumentsJSON == nil, Set(approval.rememberFileScopes) == [.task, .workspace]
                else { return ["pairedDetail": false] }
                let key = UUID()
                approved = try await peer.resolveRemoteApproval(approval, decision: .allow(rememberFile: .task), operationID: key, on: peerID).accepted
                duplicate = (try? await peer.resolveRemoteApproval(approval, decision: .allow(rememberFile: .task), operationID: key, on: peerID))?.accepted == true
            } catch {
                smokeRunDiagnostics.append(String(describing: error))
                return ["pairedControl": false]
            }
        } else {
            guard case .approval(let receipt)? = try? await runRemoteControl(command) else { return ["execute": false] }
            approved = receipt.accepted
            duplicate = (try? await runRemoteControl(command)) != nil
        }
        let accepted = approved && stale == nil && untrusted == nil
        let current = pendingApproval == b && selectedID == b.conversationID
        await resolveApproval(b, allow: false)
        let until = ContinuousClock.now + .seconds(8)
        while !liveRuns.isEmpty && ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(30)) }
        let written = try? String(contentsOf: folder.appendingPathComponent("remote.txt"), encoding: .utf8)
        let ledger = try? MacTaskWriteHistory.open(root: folder, id: project.id)
        let entry = try? ledger?.loadJournal(conversationID: a.conversationID, runID: a.runID)?.records.last
        let linked = entry?.path == "remote.txt" && entry?.callID == a.callID && entry?.operation == .create
        let recorded = try? await runtime.approvalGrantStore().list(workspaceID: project.id)
        let exactGrant = recorded?.count == 1 && recorded?.first?.conversationID == a.conversationID
            && recorded?.first?.path == "remote.txt" && recorded?.first?.toolName == a.toolName
        return ["linkedToTurn": linked, "rememberedTaskOnly": peer == nil || exactGrant, "staleLocalRejected": !local, "invalidGrantRejected": !invalid,
                "remoteOnlyOnce": accepted && !duplicate, "selectionUnchanged": current,
                "remoteOutput": written == "Synthetic workspace output.",
                "localDenied": !FileManager.default.fileExists(atPath: folder.appendingPathComponent("visible.txt").path),
                "settled": liveRuns.isEmpty]
    }

    func verifyAgentApprovalSmoke(project: WorkspaceRecord, checkingFile root: URL,
                                  approveOnScreen: (Bool) -> Bool) async -> (allowed: Bool, denied: Bool) {
        guard vault == nil, let runtime, !isSending else { return (false, false) }
        await select(nil)
        var results: [Bool] = []
        for (file, allow) in [("approved.txt", true), ("declined.txt", false)] {
            let output = root.appendingPathComponent(file)
            guard let provider = smokeProvider(.createFile(file)),
                  beginSend("Create \(file)", runtime: runtime, provider: provider,
                            workspaceID: selectedID == nil ? project.id : nil, mode: .agent) else { break }
            let deadline = ContinuousClock.now + .seconds(6)
            while pendingApproval == nil && isSending && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard let approval = pendingApproval, approval.path == file,
                  approval.workspaceID == project.id, let handle = activeRun,
                  !FileManager.default.fileExists(atPath: output.path) else {
                stop()
                _ = await waitForSmokeRun()
                break
            }
            let stale = await handle.resolveApproval(.init(
                conversationID: approval.conversationID, runID: approval.runID,
                workspaceID: approval.workspaceID, callID: approval.callID, toolName: approval.toolName,
                decision: .deny(reason: "Stale fixture request"),
                requestedAt: approval.requestedAt.addingTimeInterval(-1)
            ))
            guard stale == .notPending else {
                stop()
                _ = await waitForSmokeRun()
                break
            }
            try? await Task.sleep(for: .milliseconds(85))
            if !approveOnScreen(allow) {
                await resolveApproval(approval, allow: allow)
            }
            let stored = await waitForSmokeRun()
            let data = try? String(contentsOf: output, encoding: .utf8)
            results.append(stored && (allow ? data == "Synthetic workspace output." : data == nil))
        }
        return (results.first == true, results.count == 2 && results[1])
    }

    private struct SmokeApprovalReviewer: ProviderAdapter {
        let protocolKind: ModelProtocol = .openAIChatCompletions
        let modelID: UUID

        func stream(request: ProviderStreamRequest, credentials: ProviderCredentials) -> AsyncThrowingStream<AgentEvent, Error> {
            AsyncThrowingStream { stream in
                guard request.model.id == modelID, request.toolSchemas.isEmpty, !request.messages.isEmpty else {
                    stream.finish(throwing: CocoaError(.fileReadUnknown)); return
                }
                stream.yield(.textDelta(.init(text: #"{"decision":"deny","reason":"fixture reviewer decision"}"#)))
                stream.yield(.completed(.init(stopReason: .endTurn)))
                stream.finish()
            }
        }

        func listModels(provider: ProviderProfile, credentials: ProviderCredentials) async throws -> [ModelProfile] { [] }
    }

    func verifyApprovalReviewerSmoke() async -> Bool {
        guard vault == nil, let saved = try? HostAgentProvider(endpoint: "https://example.invalid/v1",
                  protocolKind: .openAIChatCompletions, modelID: "approval-fixture", apiKey: ""),
              saved.model.supportsApprovalSurface,
              let call = try? ToolCall(id: "review-fixture", toolName: "fixture.sensitive", argumentsJSON: Data("{}".utf8), scope: .local)
        else { return false }
        let action = ProposedAction(toolCall: call, riskLabels: ["accessesCredentials"], userGoal: "Inspect this action",
                                    hostAndPathScope: .local)
        let binding = FloeMacSelfProviderBinding(provider: saved.profile, model: saved.model,
            adapter: SmokeApprovalReviewer(modelID: saved.model.id), credentials: .init())
        let configured = MacTaskApprovalPolicy.make(mode: .automatic, reviewer: binding, primaryIsOnDevice: false, isOffline: false)
        let missing = MacTaskApprovalPolicy.make(mode: .automatic, reviewer: nil, primaryIsOnDevice: false, isOffline: false)
        guard case .deny = try? await configured.decide(action),
              case .escalateToHuman = try? await missing.decide(action) else { return false }
        return true
    }

    func verifyTaskPermissionSmoke(project: WorkspaceRecord, folder: URL) async -> Bool {
        guard vault == nil, !isSending, let runtime else { return false }
        await select(nil)
        guard await setApprovalMode(.ask, asDefault: true),
              let provider = smokeProvider(.createFile("permission-live.txt")),
              beginSend("Create permission-live.txt", runtime: runtime, provider: provider,
                        workspaceID: project.id, mode: .agent) else { return false }
        let deadline = ContinuousClock.now + .seconds(6)
        while pendingApproval == nil && isSending && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        guard pendingApproval?.path == "permission-live.txt", let original = selectedID,
              await setApprovalMode(.automatic, asDefault: false),
              await waitForSmokeRun(),
              (try? String(contentsOf: folder.appendingPathComponent("permission-live.txt"), encoding: .utf8)) == "Synthetic workspace output.",
              defaultApprovalMode == .ask else { stop(); return false }

        await select(nil)
        guard taskApprovalMode == .ask, await setApprovalMode(.automatic, asDefault: true),
              taskApprovalMode == .automatic,
              let next = smokeProvider(.createFile("permission-default.txt")),
              beginSend("Create permission-default.txt", runtime: runtime, provider: next,
                        workspaceID: project.id, mode: .agent), await waitForSmokeRun(),
              let second = selectedID, second != original,
              (try? String(contentsOf: folder.appendingPathComponent("permission-default.txt"), encoding: .utf8)) == "Synthetic workspace output.",
              await setApprovalMode(.ask, asDefault: true) else { stop(); return false }
        await select(original)
        guard taskApprovalMode == .automatic, await setApprovalMode(.ask, asDefault: false),
              (try? await runtime.taskApprovalMode(conversationID: original)) == .ask else { return false }
        await select(second)
        guard taskApprovalMode == .automatic, defaultApprovalMode == .ask else { return false }
        smokeOwnerAuthentication = { false }
        defer { smokeOwnerAuthentication = nil }
        guard !(await setApprovalMode(.fullAccess, asDefault: false)),
              (try? await runtime.taskApprovalMode(conversationID: second)) == .automatic else { return false }
        smokeOwnerAuthentication = { true }
        guard await setApprovalMode(.fullAccess, asDefault: false),
              let full = smokeProvider(.createFile("permission-full.txt")),
              beginSend("Create permission-full.txt", runtime: runtime, provider: full, mode: .agent),
              await waitForSmokeRun(),
              (try? String(contentsOf: folder.appendingPathComponent("permission-full.txt"), encoding: .utf8)) == "Synthetic workspace output.",
              (try? await runtime.taskApprovalMode(conversationID: second)) == .fullAccess else { stop(); return false }
        return await setApprovalMode(.ask, asDefault: false)
    }

    func verifySavedFilePermissionSmoke(project: WorkspaceRecord, folder: URL) async -> Bool {
        guard vault == nil, !isSending, let runtime else { return false }
        await select(nil)
        let path = "permission-remember.txt"
        let original = Data("before\nkeep\n".utf8)
        let url = folder.appendingPathComponent(path)
        func startEdit() -> Bool {
            guard let provider = smokeProvider(.replaceText(path, FloeDigest.sha256Hex(original))) else { return false }
            return beginSend("Edit " + path, runtime: runtime, provider: provider,
                             workspaceID: selectedID == nil ? project.id : nil, mode: .agent)
        }
        func waitForCard() async -> HostAgentApproval? {
            let deadline = ContinuousClock.now + .seconds(5)
            while pendingApproval == nil && isSending && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            return pendingApproval
        }
        do {
            try original.write(to: url, options: .withoutOverwriting)
            guard startEdit(), let card = await waitForCard(), card.path == path else { stop(); return false }
            let owner = card.conversationID
            await resolveApproval(card, allow: true, remember: .task)
            guard await waitForSmokeRun(), try String(contentsOf: url, encoding: .utf8) == "after\nkeep\n" else { return false }
            await select(nil)
            await select(owner)
            try original.write(to: url, options: .atomic)
            guard startEdit(), await waitForSmokeRun(),
                  try String(contentsOf: url, encoding: .utf8) == "after\nkeep\n" else { stop(); return false }
            await select(nil)
            try original.write(to: url, options: .atomic)
            guard startEdit(), let different = await waitForCard(), different.conversationID != owner else { stop(); return false }
            await resolveApproval(different, allow: true, remember: .workspace)
            guard await waitForSmokeRun() else { return false }
            await select(nil)
            try original.write(to: url, options: .atomic)
            guard startEdit(), await waitForSmokeRun(),
                  try String(contentsOf: url, encoding: .utf8) == "after\nkeep\n" else { stop(); return false }
            let grants = try await approvalGrantStore()
            let saved = try await grants.list(workspaceID: project.id).filter { $0.path == path }
            guard saved.count == 2 else { return false }
            for grant in saved { try await grants.revoke(id: grant.id) }
            guard try await grants.list(workspaceID: project.id).allSatisfy({ $0.path != path }) else { return false }
            await select(owner)
            try original.write(to: url, options: .atomic)
            guard startEdit(), let revoked = await waitForCard(), revoked.conversationID == owner else { stop(); return false }
            await resolveApproval(revoked, allow: false)
            _ = await waitForSmokeRun()
            return try Data(contentsOf: url) == original
        } catch { stop(); return false }
    }

    func verifyAgentTextEditSmoke(project: WorkspaceRecord, folder: URL) async -> Bool {
        guard vault == nil, let runtime, !isSending else { return false }
        await select(nil)
        do {
            for scenario in ["approved", "denied", "stale", "ambiguous"] {
                let name = "edit-\(scenario).txt"
                let url = folder.appendingPathComponent(name)
                let prefix = Data([0xef, 0xbb, 0xbf])
                let body = scenario == "ambiguous" ? "before\r\nbefore\r\n" : "before\r\nkeep\r\n"
                let original = prefix + Data(body.utf8)
                try original.write(to: url, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
                let priorCopies = try Self.smokePreviousVersions(in: folder)
                guard let provider = smokeProvider(.replaceText(name, FloeDigest.sha256Hex(original))),
                      beginSend("Edit \(name)", runtime: runtime, provider: provider,
                                workspaceID: selectedID == nil ? project.id : nil, mode: .agent) else { return false }
                let deadline = ContinuousClock.now + .seconds(6)
                while pendingApproval == nil && isSending && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(30))
                }
                guard let approval = pendingApproval, approval.path == name,
                      approval.toolName == MacAgentWorkspaceTools.replaceTextToolName,
                      approval.previousText == "before", approval.text == "after",
                      try Data(contentsOf: url) == original else {
                    stop()
                    _ = await waitForSmokeRun()
                    return false
                }
                let changedElsewhere = Data("external revision\n".utf8)
                if scenario == "stale" { try changedElsewhere.write(to: url, options: .atomic) }
                await resolveApproval(approval, allow: scenario != "denied")
                let succeeded = await waitForSmokeRun()
                guard !isSending, pendingApproval == nil else { return false }
                let events = try await runtime.runEvents(runID: approval.runID)
                let result = events.filter { $0.kind == .toolResult }.lazy
                    .compactMap { try? JSONDecoder().decode([String: String].self, from: Data($0.payloadJSON.utf8)) }
                    .first { $0["id"] == approval.callID }
                let versions = try Self.smokePreviousVersions(in: folder).subtracting(priorCopies)
                let actual = try Data(contentsOf: url)
                switch scenario {
                case "approved":
                    guard succeeded, result?["status"] == "ok", actual == prefix + Data("after\r\nkeep\r\n".utf8),
                          versions.count == 1, let backup = versions.first,
                          try Data(contentsOf: backup) == original,
                          (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?
                            .intValue == 0o640 else { return false }
                    if CommandLine.arguments.contains("--edit-recovery-only") {
                        let ledger = try MacTaskWriteHistory.open(root: folder, id: project.id)
                        let plan = try ledger.makeUndoPlan(.turn(runID: approval.runID, conversationID: approval.conversationID))
                        guard plan.readyItems.map(\.path) == [name] else {
                            smokeRunDiagnostics.append("No verified write for the approved run")
                            return false
                        }
                        let outcome = try ledger.executeUndoPlan(plan)
                        guard outcome.restoredCount == 1, try Data(contentsOf: url) == original else {
                            smokeRunDiagnostics.append(contentsOf: outcome.outcomes.map(\.summaryLine))
                            return false
                        }
                    }
                case "stale":
                    guard actual == changedElsewhere, versions.isEmpty, result?["status"] == "failed",
                          result?["summary"]?.contains("the file changed since it was inspected") == true
                    else { return false }
                case "ambiguous":
                    guard actual == original, versions.isEmpty, result?["status"] == "failed",
                          result?["summary"]?.contains("the specified text must occur exactly once") == true
                    else { return false }
                default:
                    guard succeeded, result?["status"] == "denied", actual == original, versions.isEmpty else { return false }
                }
                smokeRunDiagnostics.append("workspace.replaceText \(scenario): verified")
            }
            return true
        } catch {
            smokeRunDiagnostics.append("workspace.replaceText fixture: \(error.localizedDescription)")
            if isSending { stop(); _ = await waitForSmokeRun() }
            return false
        }
    }

    private static func smokePreviousVersions(in folder: URL) throws -> Set<URL> {
        Set(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".floe-previous-") })
    }

    func startNamedAgentFixture(_ prompt: String, modelID: String, endpoint: URL, projectID: UUID?,
                                mode: HostAgentMode = .agent) -> Bool {
        guard vault == nil, isReady, !isSending, let runtime, endpoint.scheme == "http", endpoint.host == "127.0.0.1",
              let profile = try? HostAgentProvider(endpoint: endpoint.absoluteString, protocolKind: .openAIChatCompletions,
                                                   modelID: modelID, apiKey: "", supportsTools: true, allowsPlainHTTP: true)
        else { return false }
        return beginSend(prompt, runtime: runtime, provider: profile.binding(), workspaceID: projectID, mode: mode)
    }

    func configureCheckpointFixtureModel(run: RunRecord, endpoint: URL, remoteModelID: String = "recovery-fixture",
                                         reasoningEffort: ModelReasoningEffort? = nil) -> Bool {
        guard vault == nil, endpoint.scheme == "http", endpoint.host == "127.0.0.1",
              let providerID = run.providerID, let modelID = run.modelID,
              var fixture = try? HostAgentProvider(endpoint: endpoint.absoluteString, protocolKind: .openAIChatCompletions,
                  modelID: remoteModelID, apiKey: "", supportsTools: true, allowsPlainHTTP: true) else { return false }
        fixture.profile.id = providerID
        fixture.model.id = modelID
        fixture.model.providerID = providerID
        fixture.model.reasoningEffort = reasoningEffort
        providers = [fixture]
        selectedProviderID = providerID
        selectedModelID = modelID
        return composerProvider?.model.id == modelID
    }

    func selectReplacementFixture(endpoint: URL) -> UUID? {
        guard vault == nil, endpoint.host == "127.0.0.1",
              let replacement = try? HostAgentProvider(endpoint: endpoint.absoluteString,
                  protocolKind: .openAIChatCompletions, modelID: "replacement-fixture", apiKey: "",
                  supportsTools: true, allowsPlainHTTP: true) else { return nil }
        providers.append(replacement)
        return selectComposerModel(replacement.model.id) ? replacement.model.id : nil
    }

    func latestRecoveryFixtureRun() async -> RunRecord? {
        guard vault == nil, let runtime, let selectedID else { return nil }
        return try? await runtime.recentRuns(conversationID: selectedID, limit: 1).first
    }

    func recoveryFixtureState() async -> [String: String] {
        guard vault == nil, let runtime, let run = await latestRecoveryFixtureRun() else { return [:] }
        let checkpoint = try? await runtime.recoveryPoint(runID: run.id)
        let admission = try? await runtime.admissionRecord(conversationID: run.conversationID)
        let route = try? await runtime.continuation(after: run.id, in: run.conversationID)
        return ["run": run.state, "checkpoint": checkpoint?.state.name ?? "",
                "approvalProof": String(checkpoint?.undispatchedApproval != nil),
                "providerProof": String(checkpoint?.providerDispatchEnvelope != nil),
                "admission": admission?.phase.rawValue ?? "",
                "route": route?.needsReview == true ? "review" : route?.resumesOriginalRun == true ? "resume" : "none"]
    }

    func verifyProjectTaskWorkflowSmoke(
        project: WorkspaceRecord, folder: URL, attachment: URL, endpoint: URL,
        chooseModel: (String) async -> Bool, chooseMode: (HostAgentMode) async -> Bool, answerQuestion: () async -> Bool,
        confirm: () async -> Bool, approve: () async -> Bool,
        newProjectTask: () async -> Bool, approveSubtask: () async -> Bool
    ) async -> Bool {
        guard vault == nil, let runtime, selectedID == nil, selectedWorkspaceID == project.id, activeRunCount == 0,
              endpoint.scheme == "http", endpoint.host == "127.0.0.1",
              let chosen = try? HostAgentProvider(endpoint: endpoint.absoluteString,
                  protocolKind: .openAIChatCompletions, modelID: "project-task-fixture", apiKey: "",
                  supportsTools: true, allowsPlainHTTP: true),
              let other = try? HostAgentProvider(endpoint: endpoint.absoluteString,
                  protocolKind: .openAIChatCompletions, modelID: "uncalled-fixture", apiKey: "",
                  supportsTools: true, allowsPlainHTTP: true) else { return false }
        let oldProviders = providers
        let oldProviderID = selectedProviderID
        let oldModelID = selectedModelID
        defer {
            providers = oldProviders
            selectedProviderID = oldProviderID
            selectedModelID = oldModelID
        }
        providers = [other, chosen]
        selectedProviderID = other.profile.id
        selectedModelID = other.model.id
        smokePlanExecuteFrame = nil
        guard await chooseModel(chosen.model.displayName), composerProvider?.model.id == chosen.model.id else {
            smokeRunDiagnostics.append("The intended model was unavailable in the composer menu.")
            return false
        }

        func exercise() async -> Bool {
            let prompt = "Use the attached brief to write and save the project acceptance report."
            let report = folder.appendingPathComponent("acceptance-report.md")
            guard await chooseMode(.chat), await chooseMode(.goal), await chooseMode(.agent),
                  await chooseMode(.plan), composerMode == .plan, composerProvider?.model.id == chosen.model.id,
                  let brief = stageAttachments([attachment]).first, brief.kind == .document,
                  send(prompt, workspaceID: selectedWorkspaceID, mode: composerMode),
                  await answerQuestion(),
                  await waitForSmokeRun(),
                  let taskID = selectedID, selectedConversationWorkspace?.id == project.id,
                  let proposal = plan, proposal.title == "Project acceptance report", proposal.status == .ready,
                  let planningRun = try? await runtime.recentRuns(conversationID: taskID, limit: 1).first,
                  planningRun.modelID == chosen.model.id, planningRun.conversationMode == "plan" else {
                smokeRunDiagnostics.append("Project task did not reach plan review with the selected model.")
                return false
            }
            guard await confirm() else {
                smokeRunDiagnostics.append("Project task plan confirmation control was unavailable.")
                return false
            }
            let deadline = ContinuousClock.now + .seconds(8)
            while pendingApproval == nil && ContinuousClock.now < deadline {
                if notice != nil && !isSending { break }
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard let approval = pendingApproval, approval.conversationID == taskID,
                  approval.workspaceID == project.id, approval.path == report.lastPathComponent,
                  !FileManager.default.fileExists(atPath: report.path) else {
                smokeRunDiagnostics.append("Project task did not present the correct file approval.")
                return false
            }
            guard await approve() else {
                smokeRunDiagnostics.append("Project task approval controls could not be used after sending guidance.")
                return false
            }
            guard await waitForSmokeRun(),
                  (try? String(contentsOf: report, encoding: .utf8)) == "# Acceptance\nSynthetic attachment verified.\n" else {
                smokeRunDiagnostics.append("Project task did not write the approved report.")
                return false
            }

            let queuedDeadline = ContinuousClock.now + .seconds(5)
            while !messages.contains(where: { $0.content == "Queued report summary." }) && ContinuousClock.now < queuedDeadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            await select(nil)
            await select(taskID)
            let runs = try? await runtime.recentRuns(conversationID: taskID, limit: 3)
            let owners = projectTaskMembership
            await loadVisibleToolActivity(runID: approval.runID, conversationID: taskID)
            guard let output = runToolActivity[approval.runID]?.first(where: { $0.outputPath == "acceptance-report.md" }),
                  output.outputWorkspaceID == project.id else {
                smokeRunDiagnostics.append("Saved report has no project file receipt.")
                return false
            }
            var outputURL: URL?
            withOutputFile(output) { outputURL = $0 }
            guard outputURL?.resolvingSymlinksInPath() == report.resolvingSymlinksInPath() else {
                smokeRunDiagnostics.append("Saved report receipt did not resolve in its original project.")
                return false
            }
            if CommandLine.arguments.contains("--project-question-fixture") {
                guard let center = try? await runtime.userQuestionCenter(),
                      let restored = try? await center.snapshots(conversationID: taskID, includeSettled: true),
                      let originalRun = restored.first?.runID, settledQuestions[originalRun]?.isEmpty == false,
                      restored.contains(where: { snapshot in
                    snapshot.currentQuestion == nil && snapshot.questions.contains(where: { question in
                        question.answerRecord()?.selectedOptionIDs == ["report"] && question.answerRecord()?.source == .human
                    })
                }) else {
                    smokeRunDiagnostics.append("The original project question did not retain its human answer.")
                    return false
                }
            }
            var reopenedAttachment: URL?
            await withSavedAttachment(id: brief.id, conversationID: taskID) { reopenedAttachment = $0 }
            guard selectedConversationWorkspace?.id == project.id, owners?[project.id]?.contains(taskID) == true,
                  reopenedAttachment?.standardizedFileURL == attachment.standardizedFileURL,
                  composerProvider?.model.id == chosen.model.id, plan?.status == .accepted,
                  runs?.count == 3, queuedInputs[taskID]?.isEmpty == true,
                  let next = runs?.first, next.id != approval.runID,
                  messages.contains(where: { $0.content == "Queued report summary." && $0.runID == next.id }),
                  let execution = runs?.first(where: { $0.id == approval.runID }),
                  execution.modelID == chosen.model.id, execution.id == approval.runID,
                  let message = messages.first(where: { PlanConfirmationSnapshot.from(message: $0) != nil }),
                  message.runID == execution.id,
                  messages.filter({ $0.content == "Mention the checked attachment in your reply." && $0.role == "user" && $0.runID == execution.id }).count == 1,
                  messages.contains(where: { $0.content.contains("Acceptance report saved.") }) else {
                smokeRunDiagnostics.append("Project task lost its folder, selected model, plan or attachment after reopening.")
                return false
            }
            if CommandLine.arguments.contains("--project-child-fixture") {
                guard await newProjectTask() else { return false }
                selectComposerProvider(chosen.profile.id)
                guard send("Delegate an independent project check and summarize its finding.", workspaceID: project.id,
                           mode: .agent), let review = await waitForApproval(), review.toolName == DelegateTool.name,
                      review.canAllow, await approveSubtask(), await waitForSmokeRun(),
                      let owner = selectedID, owner != taskID else {
                    smokeRunDiagnostics.append("Background work did not pass its project approval.")
                    return false
                }
                await select(nil)
                await select(owner)
                let children = await childSubagents(of: owner)
                guard children.count == 1, let child = children.first, child.status == .completed,
                      child.findings?.contains("Acceptance") == true,
                      messages.contains(where: { $0.role == "assistant" && $0.content.contains("Project check completed.") }) else {
                    smokeRunDiagnostics.append("The project subtask or its finding was missing after reopening.")
                    return false
                }
            }
            return true
        }
        let passed = await exercise()
        if isSending {
            stop()
            _ = await waitForSmokeRun()
        }
        return passed
    }

    func verifyPlanningSmoke(project: WorkspaceRecord) async -> (planSaved: Bool, goalSaved: Bool) {
        guard vault == nil, let runtime, !isSending,
              let planner = smokeProvider(.submitPlan), let worker = smokeProvider(.workOnGoal) else {
            return (false, false)
        }
        await select(nil)
        guard beginSend("Plan how to verify this project", runtime: runtime, provider: planner,
                        workspaceID: project.id, mode: .plan), await waitForSmokeRun(),
              let proposal = plan, proposal.title == "Fixture plan", proposal.status == .ready,
              let conversationID = selectedID,
              await acceptPlan(proposal) else { return (false, false) }
        await select(nil)
        await select(conversationID)
        guard plan?.id == proposal.id, plan?.status == .accepted,
              let confirmed = pendingAcceptedPlan,
              let executor = smokeProvider(.executePlan),
              beginSend(confirmed.executionPrompt, runtime: runtime, provider: executor,
                        mode: .agent, acceptedPlan: confirmed), await waitForSmokeRun() else {
            return (false, false)
        }
        guard messages.first(where: { $0.id == confirmed.messageID })?.runID == confirmed.executionRunID else {
            smokeRunDiagnostics.append("The accepted-plan message did not reach the visible execution run.")
            return (false, false)
        }
        let planSaved = pendingAcceptedPlan == nil
        let criterion = "Read the saved file and verify the requested text."
        guard beginSend("Verify the project output", runtime: runtime, provider: worker,
                        mode: .goal, criterion: criterion + "\nConfirm the result."), await waitForSmokeRun(),
              let stored = goal, stored.acceptanceCriteria.map(\.text) == [criterion, "Confirm the result."],
              stored.evidence.contains(where: { $0.kind == .toolResult }),
              (try? await runtime.recentRuns(conversationID: conversationID, limit: 1))?.first?.goalID == stored.id else {
            return (planSaved, false)
        }
        await select(nil)
        await select(conversationID)
        return (planSaved, goal?.id == stored.id)
    }

    func verifyGoalControlsSmoke() async -> Bool {
        guard vault == nil, let runtime, let initial = goal, let id = selectedID,
              canPauseGoal(initial), let provider = smokeProvider(.workOnGoal),
              let previousRun = try? await runtime.recentRuns(conversationID: id, limit: 1).first else {
            smokeRunDiagnostics.append("Goal control fixture unavailable: \(goal?.status.rawValue ?? "-")")
            return false
        }
        await pauseGoal(initial)
        guard let paused = goal, paused.status == .paused, paused.id == initial.id,
              paused.evidence == initial.evidence, canContinueGoal(paused),
              await editGoal(paused, objective: "Verify the project and report the outcome",
                             criteria: paused.acceptanceCriteria.map(\.text), blockers: ["Missing project"], stops: ["Report verified"]),
              let edited = goal, edited.status == .paused, edited.evidence == paused.evidence,
              edited.acceptanceCriteria == paused.acceptanceCriteria, edited.blockingConditions == ["Missing project"],
              edited.stoppingConditions == ["Report verified"], edited.revision != paused.revision,
              !(await editGoal(paused, objective: "Stale edit", criteria: ["Stale"], blockers: [], stops: [])),
              beginSend("Continue the fixture goal", runtime: runtime, provider: provider, mode: .goal, resumingGoal: true),
              await waitForSmokeRun(),
              let newest = try? await runtime.recentRuns(conversationID: id, limit: 1).first else { return false }
        guard newest.id != previousRun.id, newest.goalID == initial.id,
              let ready = goal, ready.id == initial.id, ready.objective == edited.objective,
              ready.progress.cycleCount == initial.progress.cycleCount + 1, ready.status == .verifying else {
            smokeRunDiagnostics.append("Goal continuation: newRun=\(newest.id != previousRun.id), sameGoal=\(newest.goalID == initial.id), status=\(goal?.status.rawValue ?? "-"), cycles=\(goal?.progress.cycleCount ?? -1), prior=\(initial.progress.cycleCount)")
            return false
        }

        await confirmGoal(ready, completedSteps: [], confirmedCriteria: [])
        guard let unchanged = goal, unchanged.status == .verifying, unchanged.evidence == ready.evidence else { return false }
        await confirmGoal(unchanged, completedSteps: Set(unchanged.steps.map(\.id)),
                          confirmedCriteria: Set(unchanged.acceptanceCriteria.map(\.id)))
        return goal?.status == .completed
            && goal?.evidence.contains(where: { $0.kind == .userConfirmation }) == true
    }

    func verifyReadOnlyModelToolsSmoke(project: WorkspaceRecord, documentName: String) async -> Bool {
        guard vault == nil, let runtime, !isSending else { return false }
        let previous = allowsWorkspaceWrites
        defer { allowsWorkspaceWrites = previous }
        guard let chat = try? MacAgentWorkspaceTools.binding(workspace: project, readOnly: false, chatOnly: true),
              chat.allowedToolNames == ["workspace.listDirectory", "workspace.searchFiles", "workspace.readFile", "web.fetch"],
              chat.executor.descriptor(named: "workspace.createFile") == nil,
              chat.executor.descriptor(named: "workspace.replaceText") == nil else { return false }
        for (tool, arguments, mode) in [
            ("workspace.searchFiles", ["query": "Synthetic attachment", "path": "fixture.md"], HostAgentMode.chat),
            ("workspace.searchFiles", ["query": "Synthetic attachment", "path": "fixture.md"], HostAgentMode.agent),
            ("workspace.readDocument", ["path": documentName], HostAgentMode.plan),
        ] {
            allowsWorkspaceWrites = mode == .chat
            await select(nil)
            guard let provider = smokeProvider(.readWorkspace(tool, arguments)),
                  beginSend("Read the fixture", runtime: runtime, provider: provider,
                            workspaceID: project.id, mode: mode),
                  await waitForSmokeRun(), let id = selectedID,
                  let run = try? await runtime.recentRuns(conversationID: id, limit: 1).first,
                  let events = try? await runtime.runEvents(runID: run.id),
                  events.contains(where: { event in
                      guard event.kind == .toolResult,
                            let values = try? JSONDecoder().decode([String: String].self, from: Data(event.payloadJSON.utf8))
                      else { return false }
                      return values["id"] == "smoke-read-workspace" && values["status"] == "ok"
                          && values["summary"]?.contains("Synthetic attachment") == true
                  }) else { return false }
        }
        return true
    }

    private func waitForApproval() async -> HostAgentApproval? {
        let deadline = ContinuousClock.now + .seconds(4)
        while pendingApproval == nil && isSending && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        return pendingApproval
    }

    func verifyConcurrentTasksSmoke(project: WorkspaceRecord, folder: URL, otherProject: WorkspaceRecord,
                                    otherFolder: URL, openProjectTask: (UUID) async -> Bool) async -> Bool {
        guard vault == nil, let runtime, activeRunCount == 0 else { return false }
        let firstName = "background-approved.txt"
        let secondName = "background-stopped.txt"
        let firstFile = folder.appendingPathComponent(firstName)
        let secondFile = otherFolder.appendingPathComponent(secondName)
        func exercise() async -> Bool {
            guard await openProjectTask(project.id), selectedWorkspaceID == project.id,
                  let first = smokeProvider(.createFile(firstName)),
                  beginSend("Create the first fixture", runtime: runtime, provider: first, workspaceID: selectedWorkspaceID, mode: .agent),
                  let approval = await waitForApproval(), approval.path == firstName,
                  approval.workspaceID == project.id else {
                smokeRunDiagnostics.append("Concurrent projects: the first approval did not arrive.")
                return false
            }
            let firstID = approval.conversationID
            guard await openProjectTask(otherProject.id), selectedWorkspaceID == otherProject.id,
                  !isSending, pendingApproval == nil, backgroundTaskIDs == [firstID] else {
                smokeRunDiagnostics.append("Concurrent projects: could not open an empty task in the second project.")
                return false
            }
            guard let second = smokeProvider(.createFile(secondName)),
                  beginSend("Create the second fixture", runtime: runtime, provider: second, workspaceID: selectedWorkspaceID, mode: .agent),
                  let secondApproval = await waitForApproval(), secondApproval.path == secondName,
                  secondApproval.workspaceID == otherProject.id, secondApproval.conversationID != firstID,
                  activeRunCount == 2 else {
                smokeRunDiagnostics.append("Concurrent projects: the second approval did not arrive with its project identity.")
                return false
            }
            let secondID = secondApproval.conversationID
            await resolveApproval(approval, allow: true)
            let scopeIsolated = pendingApproval == secondApproval && !FileManager.default.fileExists(atPath: firstFile.path)
                && hasPendingApproval(in: firstID)
            let activeCannotArchive = !(await changeConversationMetadata(id: firstID, change: .archive(true)))
            guard scopeIsolated, activeCannotArchive else {
                smokeRunDiagnostics.append("Concurrent projects: first approval or archive was accepted from the second task.")
                return false
            }
            await select(firstID)
            guard pendingApproval == approval, selectedID == firstID, backgroundTaskIDs == [secondID] else { return false }
            stopTask(secondID)
            guard pendingApproval == approval else { return false }
            await resolveApproval(approval, allow: true)
            let deadline = ContinuousClock.now + .seconds(6)
            while activeRunCount != 0 && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard activeRunCount == 0, selectedID == firstID, selectedConversationWorkspace?.id == project.id,
                  (try? String(contentsOf: firstFile, encoding: .utf8)) == "Synthetic workspace output.",
                  !FileManager.default.fileExists(atPath: secondFile.path),
                  messages.contains(where: { $0.content == "Create the first fixture" }),
                  messages.allSatisfy({ $0.conversationID == firstID }) else {
                smokeRunDiagnostics.append("Concurrent projects: final file or task ownership checks failed.")
                return false
            }
            let stoppedRun = try? await runtime.recentRuns(conversationID: secondID, limit: 1).first
            let stoppedAdmission = try? await runtime.admissionRecord(conversationID: secondID)
            guard stoppedRun?.state == "checkpointed", stoppedRun?.endedAt != nil,
                  stoppedAdmission?.phase.isUnresolved == false else { return false }
            await select(secondID)
            return selectedConversationWorkspace?.id == otherProject.id
                && messages.contains(where: { $0.content == "Create the second fixture" })
                && messages.allSatisfy { $0.conversationID == secondID }
        }
        let passed = await exercise()
        if !passed {
            let activeIDs = Array(liveRuns.keys)
            for id in activeIDs { stopTask(id) }
            let deadline = ContinuousClock.now + .seconds(6)
            while activeRunCount != 0 && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        return passed
    }

    private func waitForSmokeRun() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while isSending && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        return !isSending && notice == nil && pendingApproval == nil
    }

    private func smokeProvider(_ action: SmokeTaskAdapter.Action) -> FloeMacSelfProviderBinding? {
        guard let config = try? HostAgentProvider(endpoint: "https://example.invalid/v1",
                    protocolKind: .openAIChatCompletions, modelID: "mac-task-smoke", apiKey: "",
                    supportsTools: true) else { return nil }
        return .init(provider: config.profile, model: config.model,
                     adapter: SmokeTaskAdapter(action: action), credentials: .init())
    }

    private struct SmokeTaskAdapter: ProviderAdapter {
        enum Action: Sendable {
            case createFile(String), replaceText(String, String), submitPlan, executePlan, workOnGoal
            case readWorkspace(String, [String: String])

            var isReadOnly: Bool {
                switch self {
                case .submitPlan, .readWorkspace: true
                default: false
                }
            }
        }
        let action: Action
        let protocolKind: ModelProtocol = .openAIChatCompletions

        func stream(request: ProviderStreamRequest,
                    credentials: ProviderCredentials) -> AsyncThrowingStream<AgentEvent, Error> {
            AsyncThrowingStream { stream in
                do {
                    if action.isReadOnly, !MacAgentWorkspaceTools.writeToolNames.isDisjoint(with: request.allToolNames) {
                        throw FloeError.validationFailed("Read-only run offered a workspace write")
                    }
                    let call = try firstCall()
                    if !request.toolResults.contains(where: { $0.callID == call.id }),
                       !request.replayedToolPairs.contains(where: { $0.call.id == call.id }) {
                        guard request.allToolNames.contains(call.toolName)
                            || request.toolSchemas.contains(where: { $0.name == call.toolName }) else {
                            throw FloeError.validationFailed("Smoke tool was not offered: \(call.toolName)")
                        }
                        stream.yield(.toolRequest(call))
                        stream.yield(.completed(.init(stopReason: .toolUse)))
                    } else {
                        let wasDeclined = request.replayedToolPairs.contains { $0.call.id == call.id && $0.result.status == .denied }
                            || request.toolResults.contains { $0.callID == call.id && $0.output.contains("User declined") }
                        let answer = wasDeclined ? "The operation was declined and the file was not created." : "Synthetic task response."
                        stream.yield(.textDelta(.init(text: answer)))
                        stream.yield(.completed(.init(stopReason: .endTurn)))
                    }
                    stream.finish()
                } catch {
                    stream.finish(throwing: error)
                }
            }
        }

        private func firstCall() throws -> ToolCall {
            switch action {
            case .readWorkspace(let tool, let arguments):
                return try ToolCall(id: "smoke-read-workspace", toolName: tool,
                                    argumentsJSON: JSONEncoder().encode(arguments), scope: .local)
            case .createFile(let file):
                let body = try JSONEncoder().encode(["path": file, "content": "Synthetic workspace output."])
                return try ToolCall(id: "smoke-\(file)", toolName: "workspace.createFile", argumentsJSON: body, scope: .local)
            case .replaceText(let file, let sha256):
                let body = try JSONEncoder().encode([
                    "path": file, "oldText": "before", "newText": "after", "expectedSHA256": sha256,
                ])
                return try ToolCall(id: "smoke-\(file)", toolName: MacAgentWorkspaceTools.replaceTextToolName,
                                    argumentsJSON: body, scope: .local)
            case .submitPlan:
                let plan = PlanSubmission(title: "Fixture plan", summary: "Inspect and verify the project output.",
                    sections: [.init(title: "Inspect output", body: "Read the project output and verify its text.")],
                    acceptanceCriteria: [.init(text: "The output contains the requested text.", verification: "Read the saved file.")])
                return try ToolCall(id: "smoke-plan", toolName: "plan.submit", argumentsJSON: JSONEncoder().encode(plan), scope: .local)
            case .executePlan, .workOnGoal:
                let body = try JSONEncoder().encode(["path": "fixture.md"])
                let id = actionIsPlanExecution ? "smoke-plan-read" : "smoke-goal-read"
                return try ToolCall(id: id, toolName: "workspace.readFile",
                                    argumentsJSON: body, scope: .local)
            }
        }

        private var actionIsPlanExecution: Bool {
            if case .executePlan = action { return true }
            return false
        }

        func listModels(provider: ProviderProfile, credentials: ProviderCredentials) async throws -> [ModelProfile] { [] }
    }
    #endif
    #endif
}

#if FLOE_UNIFIED_MAC
extension MacScopedToolGrants {
    func bindHostStorage(_ storage: (any MacScopedToolGrantPersistence)?) {
        persistence = storage
    }
}
#endif

#if FLOE_UNIFIED_MAC
/// Local projection only. A pending draft never changes the answer CAS revision.
@MainActor
final class MacQuestionDraftEdit {
    let target: UserQuestionAnswerTarget
    private(set) var answer: UserQuestionAnswer?
    private(set) var writing = false
    private(set) var failed = false

    init(target: UserQuestionAnswerTarget) { self.target = target }

    // An edit is captured on the input callback, before SwiftUI can unmount
    // the card. Repeated disappear callbacks are not a retry request.
    func stage(_ value: UserQuestionAnswer?, retry: Bool = false) -> Bool {
        guard (retry ? failed && value == answer : answer != value) else { return false }
        answer = value
        failed = false
        guard !writing, value != nil else { return false }
        writing = true
        return true
    }

    func drain(_ save: @MainActor (UserQuestionAnswer) async -> UserQuestionDraftReceipt?) async {
        defer { writing = false }
        while let sent = answer {
            let receipt = await save(sent)
            // A newer edit gets its own write. Never retry an unchanged failure.
            guard answer == sent else { continue }
            failed = receipt?.saved != true || receipt?.target != target || receipt?.revision != target.expectedRevision
            return
        }
    }
}
#endif

// MARK: - User questions (projection, restore, answering)
//
// The workspace keeps unsent Mac edits only in memory. The durable store is the
// only writer and the session handle is the only answer fence. This region
// only subscribes the workbench to the runtime question center's ordered
// events, projects one card per live run, passively restores the pending
// card when a conversation is re-opened (no run resume, no provider call),
// and forwards card submit/cancel/draft actions to the exact-run session
// handle. Optional-answer next-turn delivery is runtime-owned.
extension HostAgentWorkspace {

    /// Subscribes once per runtime. The center's event order is the runtime
    /// projection first, then this host projection.
    func subscribeQuestionEvents(using runtime: FloeMacSelfRuntime) async {
        guard questionSubscription == nil, let center = try? await runtime.userQuestionCenter() else { return }
        let token = await center.subscribeEvents { [weak self] event in
            await self?.handleQuestionEvent(event)
        }
        questionSubscription = token
    }

    private func handleQuestionEvent(_ event: UserQuestionEvent) async {
        switch event {
        case .presented(let snapshot), .settled(let snapshot):
            #if FLOE_UNIFIED_MAC
            reconcileQuestionEdits(snapshot)
            // A second window or the phone may settle a card that is not selected.
            // Invalidate an in-flight passive read before projecting the event.
            if !snapshot.isEphemeral, attentionHost != nil {
                attentionQuestions = UUID()
                if let old = attentionSnapshot[snapshot.conversationID],
                   old.run == snapshot.runID, case .question(let identity) = old.reason,
                   !snapshot.hasBlockingPending || identity != HostAgentQuestion(
                       conversationID: old.id, runID: old.run, snapshot: snapshot).cardIdentity {
                    attentionSnapshot[old.id] = nil
                }
            }
            if selectedID == snapshot.conversationID { recordSettledQuestions([snapshot]) }
            #endif
            projectQuestionSnapshot(snapshot)
        case .answerAvailable(let delivery):
            // Optional-answer rows are delivered into the durable queue by
            // the runtime; the host only refreshes its queue projection.
            #if FLOE_UNIFIED_MAC
            await refreshQueue(delivery.conversationID)
            #endif
        }
    }

    private func projectQuestionSnapshot(_ snapshot: UserQuestionWaitingSnapshot) {
        if let run = liveRuns[snapshot.conversationID], run.handle?.identity.runID == snapshot.runID {
            // The live parked run stays authoritative for its own card.
            restoredQuestions[snapshot.conversationID] = nil
            if snapshot.currentQuestion == nil, run.question?.requestID != snapshot.requestID { return }
            let card = snapshot.currentQuestion == nil ? nil : HostAgentQuestion(
                conversationID: snapshot.conversationID,
                runID: snapshot.runID,
                snapshot: snapshot
            )
            if liveRuns[snapshot.conversationID]?.question != card {
                liveRuns[snapshot.conversationID]?.question = card
            }
            return
        }
        guard liveRuns[snapshot.conversationID] == nil, selectedID == snapshot.conversationID, !snapshot.isEphemeral else { return }
        // No live run: project or close the durable restored card. A settled
        // snapshot (answer, cancel, expiry or terminal fence) closes it; a
        // pending one re-presents the exact stored question.
        if snapshot.currentQuestion == nil {
            if restoredQuestions[snapshot.conversationID]?.requestID == snapshot.requestID {
                restoredQuestions[snapshot.conversationID] = nil
            }
        } else {
            restoredQuestions[snapshot.conversationID] = HostAgentQuestion(
                conversationID: snapshot.conversationID,
                runID: snapshot.runID,
                snapshot: snapshot
            )
        }
    }

    #if FLOE_UNIFIED_MAC
    private func recordSettledQuestions(_ snapshots: [UserQuestionWaitingSnapshot]) {
        for snapshot in snapshots where snapshot.currentQuestion == nil {
            var rows = settledQuestions[snapshot.runID] ?? []
            if let index = rows.firstIndex(where: { $0.requestID == snapshot.requestID }) {
                if rows[index] == snapshot { continue }
                rows[index] = snapshot
            } else {
                rows.append(snapshot)
            }
            settledQuestions[snapshot.runID] = rows.sorted { $0.createdAt < $1.createdAt }
        }
    }
    #endif

    /// Passive restored transcript: re-presenting the durable pending
    /// question for a re-opened conversation without resuming any run. This
    /// restores only for the selected task and a stable load generation, and
    /// only the durable exact question still pending for this conversation in
    /// the store (never an ephemeral row); a live parked run, when present,
    /// keeps sole ownership of the card and is left untouched here.
    func restoreQuestion(for conversationID: UUID) async {
        let selection = historySelection
        guard let runtime, let center = try? await runtime.userQuestionCenter(),
              selection == historySelection, selectedID == conversationID else { return }
        await center.restore(conversationID: conversationID)
        try? await runtime.deliverOptionalQuestionAnswers(conversationID: conversationID)
        #if FLOE_UNIFIED_MAC
        if let rows = try? await center.snapshots(conversationID: conversationID, includeSettled: true),
           selectedID == conversationID, selection == historySelection {
            recordSettledQuestions(rows)
        }
        #endif
        guard selectedID == conversationID, historySelection == selection,
              liveRuns[conversationID] == nil else { return }
        let snapshot = try? await center.pendingSnapshot(conversationID: conversationID)
        guard selectedID == conversationID, historySelection == selection, liveRuns[conversationID] == nil else { return }
        guard let snapshot, !snapshot.isEphemeral, snapshot.conversationID == conversationID,
              snapshot.currentQuestion != nil else {
            if restoredQuestions[conversationID] != nil { restoredQuestions[conversationID] = nil }
            return
        }
        #if FLOE_UNIFIED_MAC
        reconcileQuestionEdits(snapshot)
        #endif
        restoredQuestions[conversationID] = HostAgentQuestion(
            conversationID: snapshot.conversationID,
            runID: snapshot.runID,
            snapshot: snapshot
        )
    }

    private func refreshQuestionCard(for conversationID: UUID) async {
        guard let runtime, let center = try? await runtime.userQuestionCenter() else { return }
        guard let snapshot = try? await center.pendingSnapshot(conversationID: conversationID) else {
            if liveRuns[conversationID]?.question != nil { liveRuns[conversationID]?.question = nil }
            restoredQuestions[conversationID] = nil
            return
        }
        #if FLOE_UNIFIED_MAC
        reconcileQuestionEdits(snapshot)
        #endif
        projectQuestionSnapshot(snapshot)
    }

    /// Submits one complete card answer. True means this exact answer settled
    /// the question in the durable store; anything else refreshes the card
    /// from durable truth and returns false so the card shows the retry copy.
    /// A live parked run keeps its session-fenced path; a restored card (no
    /// live run) settles through the same durable coordinator CAS, which
    /// re-validates exact conversation/run/request/question ownership, the
    /// expected revision, normalization and the no-secret rule.
    @discardableResult
    func answerQuestion(target: UserQuestionAnswerTarget, answer: UserQuestionAnswer) async -> Bool {
        if let handle = liveRuns[target.conversationID]?.handle, handle.identity.runID == target.runID {
            let command = FloeMacSelfQuestionAnswerCommand(
                conversationID: target.conversationID,
                runID: target.runID,
                requestID: target.requestID,
                questionID: target.questionID,
                expectedRevision: target.expectedRevision,
                answer: answer
            )
            let result = await handle.resolveQuestion(command)
            switch result {
            case .accepted:
                return true
            case .notPending(let receipt):
                await refreshQuestionCard(for: target.conversationID)
                return receipt?.accepted == true
            case .rejected(let rejection):
                if rejection == .staleQuestion || rejection == .sessionEnded
                    || rejection == .conversationMismatch || rejection == .runMismatch {
                    await refreshQuestionCard(for: target.conversationID)
                }
                return false
            }
        }
        return await answerRestoredQuestion(target: target, answer: answer)
    }

    /// Settles a restored card's answer directly through the durable CAS. The
    /// projected card must still own the exact request/run; the store then
    /// re-applies the same binding plus the CAS revision inside its
    /// transaction, so a task change or an already settled question fails
    /// closed without touching durable state.
    private func answerRestoredQuestion(target: UserQuestionAnswerTarget, answer: UserQuestionAnswer) async -> Bool {
        guard let restored = pendingQuestion, selectedID == target.conversationID, visibleRun == nil,
              restored.runID == target.runID, restored.requestID == target.requestID,
              let runtime, !isTerminating, let release = admit() else { return false }
        defer { release() }
        let selection = historySelection
        guard let center = try? await runtime.userQuestionCenter(), historySelection == selection,
              visibleRun == nil, pendingQuestion == restored else { return false }
        do {
            let receipt = try await center.submitHumanAnswer(target: target, answer: answer)
            await refreshQuestionCard(for: target.conversationID)
            return receipt.accepted
        } catch {
            await refreshQuestionCard(for: target.conversationID)
            return false
        }
    }

    #if FLOE_UNIFIED_MAC
    // Never inject a local draft into the authoritative card, remote snapshot
    // or settlement checks. Only seed the Mac editor for the same pending item.
    func questionForEditing(_ card: HostAgentQuestion) -> HostAgentQuestion {
        var snapshot = card.snapshot
        guard !snapshot.isEphemeral, let index = snapshot.questions.firstIndex(where: { $0.isPending }),
              let answer = questionEdits[snapshot.target(for: snapshot.questions[index])]?.answer else { return card }
        snapshot.questions[index].draftAnswer = answer
        return HostAgentQuestion(conversationID: card.conversationID, runID: card.runID, snapshot: snapshot)
    }

    func questionDraftFailed(_ target: UserQuestionAnswerTarget) -> Bool {
        questionEdits[target]?.failed == true
    }

    func stageQuestionDraft(_ target: UserQuestionAnswerTarget, _ answer: UserQuestionAnswer,
                            selection: UUID, inactiveText: String? = nil, retry: Bool = false) {
        guard !isTerminating, selection == historySelection, let card = pendingQuestion,
              let question = card.currentQuestion, card.snapshot.target(for: question) == target,
              let normalized = try? answer.validated(for: question, partial: true) else { return }
        if card.snapshot.isEphemeral {
            Task { _ = await saveQuestionDraft(target: target, answer: normalized) }
            return
        }
        let existing = questionEdits[target]
        if retry && existing?.failed != true { return }
        let edit = existing ?? MacQuestionDraftEdit(target: target)
        let wasFailed = edit.failed
        let restricted = [normalized.customText, normalized.freeText].compactMap { $0 }.contains {
            !$0.isEmpty && (question.answerSensitivity == .credential || !SecretIngressScanner.scan($0).captures.isEmpty)
        }
        if !retry {
            let text = inactiveText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !restricted, normalized.customText == nil, !question.isTextOnly,
               question.answerSensitivity != .credential, !text.isEmpty,
               text.count <= UserQuestionRequest.maximumFreeTextCharacters,
               SecretIngressScanner.scan(text).captures.isEmpty {
                inactiveQuestionText[target] = text
            } else {
                inactiveQuestionText[target] = nil
            }
        }
        if existing == nil && (restricted || normalized == (question.draftAnswer ?? UserQuestionAnswer())) { return }
        questionEdits[target] = edit
        let start = edit.stage(restricted ? nil : normalized, retry: retry)
        if wasFailed && !edit.failed { objectWillChange.send() }
        guard start else { return }
        Task { [weak self] in
            guard let self else { return }
            await edit.drain { value in
                guard self.questionEdits[target] === edit else { return nil }
                return await self.saveQuestionDraft(target: target, answer: value)
            }
            if questionEdits[target] === edit, edit.failed { objectWillChange.send() }
        }
    }

    private func reconcileQuestionEdits(_ snapshot: UserQuestionWaitingSnapshot) {
        guard !snapshot.isEphemeral else { return }
        inactiveQuestionText = inactiveQuestionText.filter { target, _ in
            guard target.conversationID == snapshot.conversationID, target.runID == snapshot.runID,
                  target.requestID == snapshot.requestID else { return true }
            return snapshot.questions.contains { $0.isPending && snapshot.target(for: $0) == target }
        }
        guard !questionEdits.isEmpty else { return }
        questionEdits = questionEdits.filter { target, edit in
            guard target.conversationID == snapshot.conversationID, target.runID == snapshot.runID,
                  target.requestID == snapshot.requestID else { return true }
            guard let q = snapshot.questions.first(where: { $0.questionID == target.questionID }),
                  q.isPending, q.revision == target.expectedRevision else { return false }
            return edit.writing || edit.failed || edit.answer != q.draftAnswer
        }
    }
    #endif

    @discardableResult
    func saveQuestionDraft(target: UserQuestionAnswerTarget, answer: UserQuestionAnswer) async -> UserQuestionDraftReceipt? {
        guard let runtime, let center = try? await runtime.userQuestionCenter() else { return nil }
        let live = liveRuns[target.conversationID]?.handle?.identity.runID == target.runID
        let restored = restoredQuestions[target.conversationID]?.runID == target.runID
            && restoredQuestions[target.conversationID]?.requestID == target.requestID
        guard live || restored else { return nil }
        return try? await center.saveDraft(target: target, draft: answer)
    }

    /// Decline cancels the whole question request for this exact run; a parked
    /// run receives the cancelled tool receipt. A restored card (no live run)
    /// cancels through the same durable coordinator; its settled event closes
    /// the card without fabricating an answer.
    func declineQuestion(requestID: String) async {
        guard let id = visibleTaskID, let question = pendingQuestion,
              question.conversationID == id, question.requestID == requestID else { return }
        if let handle = liveRuns[id]?.handle, handle.identity.runID == question.runID {
            _ = await handle.cancelQuestion(requestID: requestID)
            return
        }
        guard restoredQuestions[id]?.runID == question.runID,
              restoredQuestions[id]?.requestID == requestID,
              let runtime, !isTerminating, let release = admit() else { return }
        defer { release() }
        let selection = historySelection
        guard let center = try? await runtime.userQuestionCenter(), historySelection == selection,
              visibleRun == nil, pendingQuestion == question else { return }
        try? await center.cancelRequest(requestID: requestID)
        await refreshQuestionCard(for: id)
    }

    // MARK: - Restored question recovery semantics

    /// True while the visible question card is a durable restore with no live
    /// run behind it (relaunch/reconnect), so the UI can state its recovery
    /// semantics honestly instead of implying a parked run.
    var pendingQuestionIsRestored: Bool {
        visibleRun == nil && pendingQuestion != nil
    }

    /// Concise recovery copy for a restored card: the answer is saved durably
    /// to this task; a required answer reaches the model only through the
    /// task's own continuation, an optional answer joins the task queue once.
    var pendingQuestionRecoveryNote: String? {
        guard pendingQuestionIsRestored, let question = pendingQuestion else { return nil }
        return question.snapshot.currentQuestion?.waitPolicy == .optionalContinue
            ? String(localized: "mac.question.restored.note.optional")
            : String(localized: "mac.question.restored.note.required")
    }
}

#if FLOE_UNIFIED_MAC
extension HostAgentWorkspace {
    // One set of grant choices for both local and remote cards. Treat the
    // scope returned by a client as a request, never as authority.
    struct ApprovalChoices {
        var files = Set<FloeMacFileGrantScope>()
        var tools = Set<MacScopedApprovalScope>()
    }

    func approvalChoices(for card: HostAgentApproval) -> ApprovalChoices {
        var result = ApprovalChoices()
        guard card.canAllow else { return result }
        let project = workspaces.contains { $0.id == card.workspaceID && $0.kind == .project }
        if let path = card.path, MacAgentWorkspaceTools.canRememberFile(path),
           FloeMacSelfApprovalGrants.canRemember(toolName: card.toolName) {
            result.files.insert(.task)
            if project { result.files.insert(.workspace) }
        }
        if canRememberScopedTool(card) {
            result.tools = [.toolTask, .toolSession]
            if project { result.tools.insert(.toolProject) }
        }
        return result
    }

    private func remoteSteer(_ text: String, taskID: UUID, runID: UUID, inputID: UUID) async throws -> Bool {
        guard let run = liveRuns[taskID], let handle = run.handle,
              handle.identity.conversationID == taskID, handle.identity.runID == runID,
              run.phase == .running, !run.stopping, !run.steering, !isTerminating,
              text.utf8.count <= Self.maximumQueuedContentBytes, let release = admit() else { return false }
        liveRuns[taskID]?.steering = true
        defer {
            if liveRuns[taskID]?.handle?.identity == handle.identity { liveRuns[taskID]?.steering = false }
            release()
        }
        // The session owns durable admission and checks this input ID before
        // accepting it. No access to the selected task's draft or attachments.
        let mode = run.mode == .goal ? HostAgentMode.agent : run.mode
        let accepted = try await handle.steer(text: text, inputID: inputID, expectedConversationID: taskID,
                                              expectedRunID: runID, executionMode: mode.rawValue)
        if accepted, liveRuns[taskID]?.handle?.identity == handle.identity {
            liveRuns[taskID]?.lastSteer = text
        }
        await refreshQueue(taskID)
        return accepted
    }
}
#endif

#if FLOE_UNIFIED_MAC
extension HostAgentWorkspace {
    private func remoteApproval(_ card: HostAgentApproval, token: UUID) -> DeviceRemoteApproval {
        let choices = approvalChoices(for: card)
        let request = card.cardRequest
        let review = MacNativeCommandPolicy.review(card.toolCall)
        let command = review?.detail ?? MacTaskActionPreview(card.toolCall)?.detail
        // Never put raw tool arguments, file backups or credentials on the wire.
        let preview = command ?? card.text ?? card.path ?? card.toolName
        let safe = SecretRedactor.redact(preview)
        // Redaction can expand a short path beyond the wire limit. Check the
        // same bytes on delivery and on decision, before validated() clamps.
        let displayPath = card.path.map { SecretRedactor.redact($0) }
        let reviewable = card.canAllow && (command == nil || safe == preview)
            && DeviceRemoteApprovalReview.pathFits(displayPath)
            && safe.utf8.count <= DeviceRemoteControlLimits.maximumApprovalTextBytes
        var files: [DeviceRemoteFileGrantScope] = []
        var tools: [DeviceRemoteToolGrantScope] = []
        if reviewable {
            if choices.files.contains(.task) { files.append(.task) }
            if choices.files.contains(.workspace) { files.append(.workspace) }
            if choices.tools.contains(.toolTask) { tools.append(.task) }
            if choices.tools.contains(.toolProject) { tools.append(.project) }
            if choices.tools.contains(.toolSession) { tools.append(.session) }
        }
        let scope: DeviceRemoteToolScope
        switch card.toolCall.scope {
        case .local: scope = .local
        case .host(let id): scope = .host(id)
        case .hostPath(let id, let path): scope = .hostPath(hostID: id, path: SecretRedactor.redact(path))
        }
        // Use a unique card nonce on the wire. A provider can reuse its tool
        // call ID even in the same run, so that ID alone is not a safe CAS key.
        return .init(conversationID: card.conversationID, runID: card.runID, workspaceID: card.workspaceID,
                     workspaceName: workspaces.first { $0.id == card.workspaceID }.map { SecretRedactor.redact($0.name) },
                     callID: token.uuidString, toolName: card.toolName, scope: scope,
                     reason: SecretRedactor.redact(card.reason), actionTitle: review?.risk.title, path: displayPath,
                     text: safe, riskLabels: request.riskLabels.sorted(), changesState: request.isSideEffecting,
                     canAllow: reviewable, rememberFileScopes: files, rememberToolScopes: tools, requestedAt: card.requestedAt)
    }

    private func remoteQuestion(_ card: HostAgentQuestion) -> DeviceRemoteQuestion? {
        let snapshot = card.snapshot
        guard !snapshot.isEphemeral, let q = card.currentQuestion else { return nil }
        let item = DeviceRemoteQuestionItem(questionID: q.questionID, text: SecretRedactor.redact(q.text),
            answerSensitivity: card.isCredentialQuestion ? .credential : .ordinary,
            options: q.options.map { .init(id: $0.id, label: SecretRedactor.redact($0.label),
                                         detail: $0.detail.map { SecretRedactor.redact($0) }) },
            selectionMode: q.selectionMode == .multiple ? .multiple : .single, allowsFreeText: q.allowsFreeText,
            waitPolicy: .init(rawValue: q.waitPolicy.rawValue) ?? .required,
            revision: q.revision, deadlineAt: q.deadlineAt)
        return .init(requestID: card.requestID, conversationID: card.conversationID, runID: card.runID,
                     toolCallID: snapshot.toolCallID, waitPolicy: item.waitPolicy,
                     state: .init(rawValue: snapshot.state.rawValue) ?? .awaitingAnswer, questions: [item],
                     createdAt: snapshot.createdAt, updatedAt: snapshot.updatedAt)
    }

    private func remoteList(offset: Int, paged: Bool = false) -> DeviceRemoteControlResponse {
        let ordinary = conversations.filter { $0.isVisibleInOrdinaryList }
        let ordered = ordinary.filter { liveRuns[$0.id] != nil } + ordinary.filter { liveRuns[$0.id] == nil }
        let rows: [DeviceRemoteTaskSummary] = ordered.dropFirst(offset).prefix(DeviceRemoteControlLimits.maximumTasks).map { task in
            let run = liveRuns[task.id]
            return .init(conversationID: task.id, title: SecretRedactor.redact(task.title), isRunning: run != nil,
                         runID: run?.handle?.identity.runID, phase: run?.phase.flatMap { .init(rawValue: $0.rawValue) },
                         stopping: run?.stopping == true, hasPendingApproval: run?.approval != nil,
                         hasPendingQuestion: run?.question != nil, updatedAt: task.updatedAt)
        }
        if paged {
            return .taskPage(.init(offset: offset, totalCount: ordered.count,
                                   hasMore: offset + rows.count < ordered.count, tasks: rows))
        }
        return .taskList(rows)
    }

    private func remoteDetail(_ task: ConversationRecord) async throws -> DeviceRemoteControlResponse {
        let id = task.id
        let handle = liveRuns[id]?.handle
        // Hidden tasks intentionally skip streaming paints. Read the runtime
        // directly; don't select the task or publish a global UI update.
        let snapshot = await handle?.snapshot()
        let last = remoteTerminals[id]
        var finalAnswer: String?
        if handle == nil, let last, last.receipt.confirmed, let runtime {
            // A denied tool or interruption may still have visible assistant
            // output. Keep the actual terminal outcome and only read rows with
            // the exact same run from the same ordinary conversation.
            if last.receipt.outcome == .completed, last.receipt.finalMessageVerified {
                finalAnswer = try? await runtime.voiceFinalAnswer(last.receipt)
            } else if let page = try? await runtime.conversationMessagePage(conversationID: id, limit: 12) {
                finalAnswer = page.messages.last {
                    $0.runID == last.receipt.runID && $0.role == "assistant" && !$0.content.isEmpty
                }?.content
            }
        }
        guard remoteTerminals[id]?.receipt.runID == last?.receipt.runID,
              liveRuns[id]?.handle?.identity == handle?.identity, !isTerminating,
              conversations.contains(where: { $0.id == id && $0.isVisibleInOrdinaryList })
        else { throw DeviceHistorySyncError.busy }
        remoteRevision &+= 1
        var detail = DeviceRemoteTaskDetail(conversationID: id, title: SecretRedactor.redact(task.title),
                                            version: remoteRevision, lastTerminal: last?.projection)
        if let run = liveRuns[id], let handle {
            let runID = handle.identity.runID
            let steps = (runToolActivity[runID] ?? []).map {
                DeviceRemoteToolActivity(id: $0.id, toolName: $0.toolName, state: $0.state)
            }
            detail.run = .init(runID: runID, startedAt: run.startedAt,
                phase: run.stopping ? .cancelling : (run.phase.flatMap { .init(rawValue: $0.rawValue) } ?? .launched),
                prompt: run.prompt.map { SecretRedactor.redact(String($0.prefix(1024))) },
                answerText: SecretRedactor.redact(snapshot?.assistantTextTail ?? run.stream.content.answer),
                awaitingModel: run.awaitingModel, reconnectAttempt: run.reconnectAttempt, stopping: run.stopping,
                toolActivities: steps)
            if !run.stopping {
                if !run.resolvingApproval, let card = run.approval {
                    detail.pendingApproval = remoteApproval(card, token: run.approvalToken)
                }
                detail.pendingQuestion = run.question.flatMap(remoteQuestion)
            }
        } else if let last, let finalAnswer {
            let safe = SecretRedactor.redact(finalAnswer)
            let tail = String(safe.suffix(65536))
            detail.run = .init(runID: last.receipt.runID, startedAt: last.startedAt, phase: .ended,
                               answerText: tail, answerTruncated: tail.utf8.count < safe.utf8.count)
        }
        return .taskDetail(try detail.bounded())
    }

    func handleRemoteControl(peer: String, request: DeviceRemoteControlRequest) async throws -> DeviceRemoteControlResponse {
        guard deviceHistorySync?.enabled == true, deviceHistorySync?.peers.contains(where: { $0.id == peer && $0.trustsRemoteControl }) == true
        else { throw DeviceHistorySyncError.notShared }
        return try await runRemoteControl(request)
    }

    private func runRemoteControl(_ request: DeviceRemoteControlRequest) async throws -> DeviceRemoteControlResponse {
        guard isReady, !isTerminating else { throw DeviceHistorySyncError.unavailable }
        let request = try request.validated()
        if case .listTasks = request { return remoteList(offset: 0) }
        if case .listPage(let offset) = request { return remoteList(offset: offset, paged: true) }
        guard let id = request.conversationID,
              let task = conversations.first(where: { $0.id == id && $0.isVisibleInOrdinaryList }) else {
            throw DeviceHistorySyncError.notShared
        }
        if case .taskDetail = request { return try await remoteDetail(task) }
        guard let operation = request.operationID, let run = liveRuns[id], !run.stopping,
              let handle = run.handle, handle.identity.conversationID == id, let runID = request.runID,
              handle.identity.runID == runID, run.remoteOperations.count < 4096,
              !run.remoteOperations.contains(operation) else { throw DeviceHistorySyncError.conflict }
        // Reserve before the first suspension. A different run always has a
        // different identity and its own bounded set of operation IDs.
        liveRuns[id]?.remoteOperations.insert(operation)
        switch request {
        case .resolveApproval(_, _, _, let token, let decision):
            guard !run.resolvingApproval, let card = run.approval, card.runID == runID,
                  run.approvalToken.uuidString == token else { throw DeviceHistorySyncError.conflict }
            _ = try decision.validated(for: remoteApproval(card, token: run.approvalToken))
            let file: FloeMacFileGrantScope? = decision.rememberFileScope.map { $0 == .task ? .task : .workspace }
            let tool: MacScopedApprovalScope? = decision.rememberToolScope.map {
                switch $0 { case .task: .toolTask; case .session: .toolSession; case .project: .toolProject }
            }
            let accepted = await resolveApproval(card, allow: decision.allow, remember: file,
                                                 rememberScopedTool: tool, fromRemoteTask: true)
            return .approval(.init(operationID: operation, accepted: accepted))
        case .answerQuestion(_, let target, let answer):
            guard let card = run.question, !card.isCredentialQuestion, card.runID == runID,
                  let projected = remoteQuestion(card), let question = projected.currentQuestion,
                  projected.target(for: question) == target else { throw DeviceHistorySyncError.conflict }
            let value = try question.validated(answer)
            let result = await handle.resolveQuestion(.init(conversationID: id, runID: runID,
                requestID: target.requestID, questionID: target.questionID, expectedRevision: target.expectedRevision,
                answer: .init(selectedOptionIDs: value.selectedOptionIDs, freeText: value.freeText, customText: value.customText)))
            switch result {
            case .accepted: return .question(.init(operationID: operation, accepted: true))
            case .notPending: return .question(.init(operationID: operation, accepted: false, alreadySettled: true))
            case .rejected: throw DeviceHistorySyncError.conflict
            }
        case .cancelQuestion(_, _, _, let requestID):
            guard let question = run.question, question.requestID == requestID,
                  question.runID == runID, !question.snapshot.isEphemeral else { throw DeviceHistorySyncError.conflict }
            let accepted = await handle.cancelQuestion(requestID: requestID)
            return .question(.init(operationID: operation, accepted: accepted))
        case .steer(_, _, _, let text):
            let accepted = try await remoteSteer(text, taskID: id, runID: runID, inputID: operation)
            return .steer(.init(operationID: operation, accepted: accepted,
                                queuedInputID: accepted ? operation : nil, promoted: accepted))
        case .stop:
            stopTask(id)
            return .stop(.init(operationID: operation, accepted: true))
        default: throw DeviceHistorySyncError.invalidResponse
        }
    }
}
#endif

#if FLOE_UNIFIED_MAC
extension HostAgentWorkspace: MacTruncatedAnswerHosting {
    func continueTruncatedAnswer(runID: UUID, selectedModelID: UUID?) async throws -> Bool {
        guard let id = selectedID, let run = transcriptRuns.first, run.id == runID, run.conversationID == id,
              !isSending, !isLoadingHistory, !isTerminating, !isAcceptingPlan,
              !continuingRuns.contains(runID), let runtime, let release = admit() else { return false }
        continuingRuns.insert(runID)
        defer { continuingRuns.remove(runID); release() }
        let selection = historySelection
        guard let access = try await runtime.answerContinuationAccess(runID: runID, conversationID: id),
              historySelection == selection, selectedID == id, transcriptRuns.first == run,
              !isSending, !Task.isCancelled, let config = try configuration(),
              config.model.id == selectedModelID, taskModelID == nil || config.model.id == taskModelID,
              config.model.id == run.modelID || config.model.id == explicitModelID,
              access == .chat || config.model.capabilities.contains(.tools) else { return false }
        let mode: HostAgentMode = switch access { case .chat: .chat; case .task: .agent; case .plan: .plan }
        return beginSend(run.goal, runtime: runtime, provider: config.binding(),
                         workspaceID: selectedConversationWorkspace?.id, mode: mode,
                         continuingFromHistory: true, checkpointRunID: run.id, resumeModelID: explicitModelID,
                         continuingAnswer: true)
    }
}
#endif

#if FLOE_UNIFIED_MAC
extension HostAgentWorkspace {
    /// Capture persistent directory identity as well as the bookmark's target.
    /// Project labels and paths supplied by a phone are never used for routing.
    private func networkProjects(_ ids: Set<UUID>? = nil) async -> [DeviceLocalProject] {
        let records = workspaces.filter { $0.kind == .project && ids?.contains($0.id) != false }
        let candidates = await Task.detached(priority: .utility) {
            records.compactMap { record -> DeviceLocalProject? in
                var stale = false
                guard let url = try? URL(resolvingBookmarkData: record.rootBookmark,
                    options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale),
                    !stale else { return nil }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let root = url.resolvingSymlinksInPath()
                guard let identity = DesignFreezeRegistry.fileIdentity(of: root) else { return nil }
                let scope = FloeDigest.sha256Hex(Data("\(record.id)\0\(root.path)\0\(identity.device):\(identity.inode)".utf8))
                return .init(id: record.id, name: String(record.name.prefix(128)), scope: scope)
            }
        }.value
        return candidates.filter { candidate in
            workspaces.contains { current in
                current.id == candidate.id && current.kind == .project &&
                    records.first(where: { $0.id == current.id })?.rootBookmark == current.rootBookmark
            }
        }
    }

    // A project lease for local read-only follow-up. No agent session, global
    // tool permissions or authorization based on a path sent by the client.
    private func followRoot(_ sync: DeviceHistorySyncCenter, peer: String, project: UUID,
                            grant: UUID) async throws -> DeviceWorkspaceRoot {
        guard isReady, !isTerminating, sync.enabled, sync.networkRoles.executor,
              let record = workspaces.first(where: { $0.kind == .project && $0.id == project }),
              let release = admit() else { throw DeviceHistorySyncError.notShared }
        do {
            let bookmark = record.rootBookmark
            let url = try await Task.detached(priority: .utility) {
                var stale = false
                let url = try URL(resolvingBookmarkData: bookmark,
                    options: [.withSecurityScope, .withoutMounting, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
                guard !stale else { throw DeviceHistorySyncError.unavailable }
                return url
            }.value
            let access = url.startAccessingSecurityScopedResource()
            let root = url.resolvingSymlinksInPath()
            guard let identity = DesignFreezeRegistry.fileIdentity(of: root) else {
                if access { url.stopAccessingSecurityScopedResource() }
                throw DeviceHistorySyncError.unavailable
            }
            let scope = FloeDigest.sha256Hex(Data("\(project)\0\(root.path)\0\(identity.device):\(identity.inode)".utf8))
            let member = DeviceLocalProject(id: project, name: String(record.name.prefix(128)), scope: scope)
            let verify: @MainActor @Sendable () throws -> Void = { [weak self, weak sync] in
                guard let self, let sync, self.isReady, !self.isTerminating, sync.enabled,
                      sync.networkRoles.executor, let allowed = sync.taskProject(member, for: peer),
                      allowed.files, allowed.grantID == grant,
                      self.workspaces.contains(where: { $0.kind == .project && $0.id == project && $0.rootBookmark == bookmark })
                else { throw DeviceHistorySyncError.notShared }
            }
            do { try verify() } catch {
                if access { url.stopAccessingSecurityScopedResource() }
                throw error
            }
            return DeviceWorkspaceRoot(scope: scope, url: root, guardCurrent: {
                try await verify()
                guard let current = DesignFreezeRegistry.fileIdentity(of: root),
                      current.device == identity.device, current.inode == identity.inode else {
                    throw DeviceHistorySyncError.notShared
                }
            }, mutate: { _, _ in throw DeviceHistorySyncError.notShared }, release: {
                if access { url.stopAccessingSecurityScopedResource() }
                Task { @MainActor in release() }
            })
        } catch {
            release()
            throw error
        }
    }

    func attachNetworkTasks(_ sync: DeviceHistorySyncCenter, directory: URL) {
        let follow = DeviceFollowHost(directory: directory.appendingPathComponent("ProjectFollow")) {
            [weak self, weak sync] peer, project, grant in
            guard let self, let sync else { throw DeviceHistorySyncError.notShared }
            return try await self.followRoot(sync, peer: peer, project: project, grant: grant)
        }
        let host = DeviceTaskHost(directory: directory, follow: follow, projects: { [weak sync] peer in
            guard let sync else { throw DeviceHistorySyncError.notShared }
            return try await sync.grantedProjects(for: peer)
        }, mutate: { [weak self] peer, request in
            guard let self else { throw DeviceHistorySyncError.unavailable }
            return try await self.networkMutation(peer, request)
        }, snapshot: { [weak self] peer, request in
            guard let self else { throw DeviceHistorySyncError.unavailable }
            return try await self.networkSnapshot(peer, request)
        }, result: { [weak self] peer, request in
            guard let self else { throw DeviceHistorySyncError.unavailable }
            return try await self.networkResult(peer, request)
        })
        attentionHost = host
        sync.installTaskHost(host) { [weak self] in await self?.networkProjects() ?? [] }
    }

    enum MacAttentionRead {
        static func accepts(refresh: UUID, current: UUID, unchanged: Bool) -> Bool {
            refresh == current && unchanged
        }

        static func mayOpen(selection: UUID, current: UUID, originalRun: UUID, latestRun: UUID?,
                            unchanged: Bool, visible: Bool) -> Bool {
            selection == current && originalRun == latestRun && unchanged && visible
        }
    }

    // A projection of existing local work, never an inbox or an execution queue.
    // A later run in the same conversation invalidates the phone's receipt.
    struct DeviceAttention: Equatable, Identifiable {
        enum Reason: Equatable {
            case approval(UUID), question(String), failed, interrupted, blocked, budget, truncated

            static func terminal(_ receipt: FloeMacSelfTerminalReceipt) -> Self? {
                guard receipt.confirmed else { return nil }
                switch receipt.outcome {
                case .failed, .abortedBeforeDispatch: return .failed
                case .interrupted: return .interrupted
                case .blocked: return .blocked
                case .unknown:
                    switch receipt.completionStopReason {
                    case .budgetLimited: return .budget
                    case .noProgress: return .blocked
                    case .maxTokens: return .truncated
                    default: return nil
                    }
                default: return nil
                }
            }
        }
        let id: UUID
        let run: UUID
        let peer: String
        let project: DeviceLocalProject
        let grant: DeviceTaskProject
        let reason: Reason
        let live: Bool
    }

    struct AttentionInput: Equatable {
        let enabled: Bool
        let peers: [DeviceHistoryPeer]
        let status: DeviceHistorySyncCenter.Status?
        let membership: UUID
        let questions: UUID
        let projects: [WorkspaceRecord]
        let active: Set<UUID>
        let cards: [UUID: DeviceAttention.Reason]
        let restored: [UUID: String]
    }

    private func liveAttention(_ id: UUID) -> DeviceAttention.Reason? {
        guard let live = liveRuns[id], let run = live.handle?.identity.runID, !live.stopping else { return nil }
        if let card = live.approval, card.conversationID == id, card.runID == run, !live.resolvingApproval {
            return .approval(live.approvalToken)
        }
        if let card = live.question, card.conversationID == id, card.runID == run,
           !card.snapshot.isEphemeral, card.snapshot.hasBlockingPending { return .question(card.cardIdentity) }
        return nil
    }

    var attentionInput: AttentionInput {
        let sync = deviceHistorySync
        return .init(enabled: isReady && !isTerminating && !projectTasksUnavailable &&
                        sync?.enabled == true && sync?.networkRoles.executor == true,
                     peers: sync?.peers ?? [], status: sync?.status, membership: attentionMembership, questions: attentionQuestions,
                     projects: workspaces, active: Set(liveRuns.keys),
                     cards: liveRuns.keys.reduce(into: [:]) { $0[$1] = liveAttention($1) },
                     restored: restoredQuestions.mapValues(\.cardIdentity))
    }

    private func stillCurrent(_ item: DeviceAttention) -> Bool {
        guard isReady, !isTerminating, !projectTasksUnavailable,
              let sync = deviceHistorySync, sync.enabled, sync.networkRoles.executor,
              sync.taskProject(item.project, for: item.peer) == item.grant,
              projectTaskMembership?[item.project.id]?.contains(item.id) == true,
              attentionVisibleIDs.contains(item.id) else { return false }
        if !item.live {
            guard liveRuns[item.id] == nil else { return false }
            if let terminal = remoteTerminals[item.id], terminal.receipt.runID != item.run { return false }
            return true
        }
        return liveRuns[item.id]?.handle?.identity.runID == item.run && liveAttention(item.id) == item.reason
    }

    var deviceAttention: [UUID: DeviceAttention] {
        attentionSnapshot.filter { stillCurrent($0.value) }
    }

    func discardInvalidDeviceAttention() {
        let visible = deviceAttention
        if visible != attentionSnapshot { attentionSnapshot = visible }
    }

    func refreshDeviceAttention() async {
        discardInvalidDeviceAttention()
        let generation = UUID()
        attentionLookup = generation
        let input = attentionInput
        let next = await readDeviceAttention(input)
        guard !Task.isCancelled, MacAttentionRead.accepts(refresh: generation, current: attentionLookup,
                                                           unchanged: input == attentionInput) else { return }
        let current = next.filter { stillCurrent($0.value) }
        if current != attentionSnapshot { attentionSnapshot = current }
    }

    /// Re-read on activation. Navigation is the only side effect of a verified tap.
    func canOpenAttention(_ item: DeviceAttention) async -> Bool {
        guard !isAcceptingPlan, attentionSnapshot[item.id] == item, stillCurrent(item) else { return false }
        let selection = historySelection
        let input = attentionInput
        let fresh = await readDeviceAttention(input, only: item.id)
        guard !Task.isCancelled, !isAcceptingPlan, selection == historySelection,
              input == attentionInput, attentionSnapshot[item.id] == item,
              fresh[item.id] == item, stillCurrent(item), let runtime else { return false }
        // Snapshot reads yield. Re-check the latest run before returning to the tap.
        let latest = try? await runtime.deviceAttentionHeads([item.id])
        return !Task.isCancelled && !isAcceptingPlan &&
            MacAttentionRead.mayOpen(selection: selection, current: historySelection, originalRun: item.run,
                                     latestRun: latest?[item.id]?.runID, unchanged: input == attentionInput,
                                     visible: attentionSnapshot[item.id] == item && stillCurrent(item))
    }

    private func readDeviceAttention(_ input: AttentionInput, only: UUID? = nil) async -> [UUID: DeviceAttention] {
        guard input.enabled, !input.peers.isEmpty, let sync = deviceHistorySync,
              let host = attentionHost, let runtime, let release = admit() else { return [:] }
        defer { release() }
        let visible = only.map { attentionVisibleIDs.intersection([$0]) } ?? attentionVisibleIDs
        guard !visible.isEmpty, !Task.isCancelled,
              let members = try? await runtime.projectConversationIDs() else { return [:] }
        var ownerIDs: [UUID: UUID] = [:]
        var ambiguous = Set<UUID>()
        for (project, tasks) in members {
            for task in tasks where visible.contains(task) {
                if ownerIDs.updateValue(project, forKey: task) != nil { ambiguous.insert(task) }
            }
        }
        for task in ambiguous { ownerIDs[task] = nil }
        guard !ownerIDs.isEmpty, !Task.isCancelled else { return [:] }
        let projects = await networkProjects(Set(ownerIDs.values))
        var allowed: [UUID: DeviceLocalProject] = [:]
        for project in projects where input.peers.contains(where: { sync.taskProject(project, for: $0.id) != nil }) {
            allowed[project.id] = project
        }
        let owners = ownerIDs.compactMapValues { allowed[$0] }
        guard !owners.isEmpty, !Task.isCancelled,
              let runs = try? await runtime.deviceAttentionHeads(Array(owners.keys)) else { return [:] }
        typealias Owner = (peer: String, project: DeviceLocalProject, grant: DeviceTaskProject)
        var verified: [UUID: Owner] = [:]
        for peer in input.peers {
            guard !Task.isCancelled, input == attentionInput else { return [:] }
            var candidates: [UUID: (projectID: UUID, runID: UUID)] = [:]
            for (id, project) in owners {
                guard let run = runs[id], sync.taskProject(project, for: peer.id) != nil else { continue }
                if input.active.contains(id) {
                    guard input.cards[id] != nil, liveRuns[id]?.handle?.identity.runID == run.runID else { continue }
                } else if !run.ended && !Self.canHaveDeviceQuestion(run.state) { continue }
                candidates[id] = (project.id, run.runID)
            }
            let matches = await host.acceptedTaskRuns(for: peer.id, matching: candidates)
            for (id, grant) in matches {
                guard let project = owners[id], !ambiguous.contains(id) else { continue }
                if verified[id] != nil { ambiguous.insert(id); verified[id] = nil; continue }
                verified[id] = (peer.id, project, grant)
            }
        }
        guard !Task.isCancelled, input == attentionInput, !verified.isEmpty else { return [:] }
        var terminals: [UUID: UUID] = [:]
        var reasons = input.cards
        for id in verified.keys where !input.active.contains(id) {
            guard let run = runs[id] else { continue }
            if Self.canHaveDeviceQuestion(run.state) {
                guard !Task.isCancelled, input == attentionInput else { return [:] }
                // Passive path only. A failed card read is not proof of interruption.
                guard let center = try? await runtime.userQuestionCenter(),
                      let rows = try? await center.snapshots(conversationID: id, includeSettled: true) else { continue }
                if let row = rows.first(where: {
                    !$0.isEphemeral && $0.hasBlockingPending && $0.runID == run.runID && $0.conversationID == id
                }) {
                    reasons[id] = .question(HostAgentQuestion(conversationID: id, runID: run.runID,
                                                              snapshot: row).cardIdentity)
                    continue
                }
            }
            if run.ended { terminals[id] = run.runID }
        }
        guard !Task.isCancelled, input == attentionInput else { return [:] }
        if !terminals.isEmpty, let receipts = try? await runtime.deviceAttentionTerminals(for: terminals) {
            for (id, receipt) in receipts where receipt.conversationID == id && receipt.runID == terminals[id] {
                reasons[id] = DeviceAttention.Reason.terminal(receipt)
            }
        }
        guard !Task.isCancelled, input == attentionInput else { return [:] }
        var result: [UUID: DeviceAttention] = [:]
        for (id, owner) in verified {
            guard let reason = reasons[id], let run = runs[id] else { continue }
            result[id] = .init(id: id, run: run.runID, peer: owner.peer, project: owner.project,
                               grant: owner.grant, reason: reason, live: input.active.contains(id))
        }
        return result
    }

    private static func canHaveDeviceQuestion(_ state: String) -> Bool {
        ["checkpointed", "interrupted", "waitingUserQuestion", "waitingUser"].contains(state)
    }

    #if FLOE_MAC_HOST_SMOKE
    func smokeIsolatedPreferences(_ expected: UserDefaults) -> Bool {
        vault == nil && expected !== UserDefaults.standard && preferences === expected
    }

    func smokeDeviceEventIDs(_ run: UUID) async throws -> [UUID] {
        guard vault == nil, let runtime else { throw DeviceHistorySyncError.unavailable }
        return try await runtime.recentRunEvents(runID: run, limit: 500).map(\.id)
    }

    func smokeSingleDeviceRead(task: UUID, run: UUID) async throws -> Bool {
        let safe = MacAgentWorkspaceTools.readToolNames.union(MacAgentWorkspaceTools.readOnlyVisionToolNames)
            .union([MacPublicWebFetch.name])
        guard vault == nil, let runtime, smokeDeviceToolNames.isSubset(of: safe),
              smokeDeviceToolNames.contains(MacAgentWorkspaceTools.readFileToolName) else { return false }
        let runs = try await runtime.recentRuns(conversationID: task, limit: 2)
        let events = try await runtime.recentRunEvents(runID: run, limit: 500)
        guard runs.count == 1, runs.first?.id == run, events.count < 500 else { return false }
        var reads = 0
        for event in events where event.kind == .toolResult {
            let fields = try JSONDecoder().decode([String: String].self, from: Data(event.payloadJSON.utf8))
            guard let tool = fields["tool"] else { return false }
            if tool == "tools.search" { continue }
            guard tool == MacAgentWorkspaceTools.readFileToolName, fields["dispatched"] == "true",
                  fields["status"] == "ok" else { return false }
            reads += 1
        }
        return reads == 1
    }
    #endif

    private func networkOwner(_ peer: String, _ request: DeviceTaskRequest) async throws -> ConversationRecord {
        guard let runtime, let id = request.conversationID ?? request.command?.conversationID,
              let owner = try await runtime.workspaceForConversation(id), owner.id == request.projectID, owner.kind == .project,
              let sync = deviceHistorySync, let project = try await sync.grantedProjects(for: peer).first(where: {
                  $0.projectID == owner.id && $0.grantID == request.grantID
              }), request.path == nil || project.files,
              workspaces.contains(where: { $0.id == owner.id && $0.rootBookmark == owner.rootBookmark }),
              let task = conversations.first(where: { $0.id == id && $0.isVisibleInOrdinaryList }) else {
            throw DeviceHistorySyncError.notShared
        }
        return task
    }

    private func networkMutation(_ peer: String, _ request: DeviceTaskRequest) async throws -> DeviceTaskReceipt {
        guard let operation = request.operationID, let project = request.projectID,
              let runtime, !isTerminating, isReady else { throw DeviceHistorySyncError.unavailable }
        if let command = request.command {
            let task = try await networkOwner(peer, request)
            if case .resolveApproval(_, _, _, _, let decision) = command,
               decision.rememberFileScope != nil || decision.rememberToolScope != nil {
                throw DeviceHistorySyncError.notShared
            }
            let response = try await runRemoteControl(command)
            return .init(operationID: operation, state: .accepted, conversationID: task.id,
                         runID: command.runID, response: response)
        }
        guard let text = request.text, let model = selectedPrimaryModelID,
              let provider = taskModelChoices.first(where: { $0.model.id == model && $0.profile.isEnabled &&
                  $0.model.isEnabled && $0.model.capabilities.contains(.tools) }),
              let record = workspaces.first(where: { $0.id == project && $0.kind == .project })
        else { return .init(operationID: operation, state: .rejected) }
        guard let grant = try await deviceHistorySync?.grantedProjects(for: peer).first(where: {
            $0.projectID == project && $0.grantID == request.grantID
        }) else { throw DeviceHistorySyncError.notShared }
        let id = UUID(), run = UUID()
        let accepted = await withCheckedContinuation { continuation in
            let launch = NetworkLaunch(task: id, run: run, files: grant.files, authorized: { [weak self] in
                guard let self, let sync = self.deviceHistorySync,
                      let grants = try? await sync.grantedProjects(for: peer),
                      grants.contains(where: { $0.projectID == project && $0.grantID == request.grantID }),
                      !self.isTerminating else { return false }
                return self.workspaces.contains { $0.id == project && $0.rootBookmark == record.rootBookmark }
            }, didStart: { continuation.resume(returning: $0) })
            if !beginSend(text, runtime: runtime, provider: provider.binding(), workspaceID: project,
                          mode: .agent, network: launch) { continuation.resume(returning: false) }
        }
        guard accepted else { return .init(operationID: operation, state: .rejected) }
        if !conversations.contains(where: { $0.id == id }) { try? await reloadConversations(using: runtime) }
        return .init(operationID: operation, state: .accepted, conversationID: id, runID: run)
    }

    private func networkSnapshot(_ peer: String, _ request: DeviceTaskRequest) async throws -> DeviceRemoteTaskDetail {
        let task = try await networkOwner(peer, request)
        if liveRuns[task.id] == nil, remoteTerminals[task.id] == nil, let runtime,
           let record = try await runtime.recentRuns(conversationID: task.id, limit: 1).first,
           let end = record.endedAt {
            let terminal = try await runtime.deviceTerminal(conversationID: task.id, runID: record.id)
            if terminal.confirmed && liveRuns[task.id] == nil {
                remoteTerminals[task.id] = .init(receipt: terminal, startedAt: record.startedAt, finishedAt: end)
            }
        }
        guard case .taskDetail(var detail) = try await remoteDetail(task) else { throw DeviceHistorySyncError.unavailable }
        detail.pendingApproval?.rememberFileScopes = []
        detail.pendingApproval?.rememberToolScopes = []
        _ = try await networkOwner(peer, request)
        return detail
    }

    private func networkResult(_ peer: String, _ request: DeviceTaskRequest) async throws -> Data {
        let owner = try await networkOwner(peer, request)
        guard let run = request.runID, let runtime else { throw DeviceHistorySyncError.notShared }
        let receipt = try await runtime.deviceTerminal(conversationID: owner.id, runID: run)
        guard receipt.confirmed, receipt.outcome == .completed else { throw DeviceHistorySyncError.unavailable }
        let data: Data
        if let path = request.path {
            guard let project = request.projectID, let grant = request.grantID,
                  let record = workspaces.first(where: { $0.id == project && $0.kind == .project })
            else { throw DeviceHistorySyncError.notShared }
            let access = MacResultFileScope(peer: peer, projectID: project, grantID: grant, bookmark: record.rootBookmark)
            let root = try await acquireDeviceWorkspaceRoot(owner.id, receiving: false, resultFile: access,
                                                            terminalsAreBusy: { _ in false })
            data = try await root.taskFile(path)
            _ = try await networkOwner(peer, request)
            try checkResultFileScope(access, scope: root.scope)
            return data
        } else {
            guard let result = try await runtime.voiceFinalAnswer(receipt) else { throw DeviceHistorySyncError.unavailable }
            data = Data(SecretRedactor.redact(result).utf8)
        }
        _ = try await networkOwner(peer, request)
        return data
    }
}
#endif

#if FLOE_UNIFIED_MAC
extension HostAgentWorkspace: MacWebTaskSource {
    private var webProvider: HostAgentProvider? {
        guard let model = selectedPrimaryModelID else { return nil }
        return taskModelChoices.first {
            $0.model.id == model && $0.profile.isEnabled && $0.model.isEnabled && $0.model.capabilities.contains(.tools)
        }
    }

    var webModelReady: Bool {
        #if FLOE_MAC_HOST_SMOKE
        if usesWebFixture { return true }
        #endif
        return isReady && !isTerminating && webProvider != nil
    }

    func webProjects(_ ids: Set<UUID>?) async -> [MacWebProject] {
        guard isReady, !isTerminating, ids?.isEmpty != true else { return [] }
        return await networkProjects(ids).map { MacWebProject(id: $0.id, name: $0.name, scope: $0.scope) }
    }

    #if FLOE_MAC_HOST_SMOKE
    private var usesWebFixture: Bool {
        vault == nil && CommandLine.arguments.contains("--web-ui-only") &&
            CommandLine.arguments.contains("--unified-smoke-report")
    }
    #endif

    func webStart(_ run: MacWebRun, text: String, grant: MacWebGrant,
                  active: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        let project = grant.project
        guard let runtime, isReady, !isTerminating, active(), !grant.revoked,
              let record = workspaces.first(where: { $0.id == project.id && $0.kind == .project }) else { return false }
        let binding: FloeMacSelfProviderBinding?
        #if FLOE_MAC_HOST_SMOKE
        if usesWebFixture { binding = smokeProvider(.createFile("web-check.txt")) }
        else { binding = webProvider?.binding() }
        #else
        binding = webProvider?.binding()
        #endif
        guard let binding else { return false }
        let accepted = await withCheckedContinuation { continuation in
            let launch = NetworkLaunch(task: run.task, run: run.run, files: grant.files, authorized: { [weak self] in
                guard let self, !grant.revoked, !self.isTerminating,
                      await self.networkProjects([project.id]).first?.scope == project.scope else { return false }
                return !grant.revoked && self.workspaces.contains {
                    $0.id == project.id && $0.rootBookmark == record.rootBookmark
                }
            }, didStart: { continuation.resume(returning: $0) }, webAdmission: active)
            if !beginSend(text, runtime: runtime, provider: binding, workspaceID: project.id, mode: .agent, network: launch) {
                continuation.resume(returning: false)
            }
        }
        return accepted
    }

    func webProgress(_ run: MacWebRun, project: UUID, detail: Bool) async throws -> MacWebProgress {
        // The normal sidebar refresh can be superseded by another task finishing.
        // Read this exact durable record, independently of the UI's reload generation.
        guard let runtime, !isTerminating else { throw MacWebError.unavailable }
        let store = try await runtime.transcriptReadStores().conversations
        guard try await store.conversation(id: run.task)?.isVisibleInOrdinaryList == true,
              try await runtime.workspaceForConversation(run.task)?.id == project else { throw MacWebError.forbidden }
        if let current = liveRuns[run.task] {
            guard let handle = current.handle, handle.identity.runID == run.run else { throw MacWebError.forbidden }
            let waiting = current.approval != nil || current.question != nil
            let text = detail ? await handle.snapshot()?.assistantTextTail ?? current.stream.content.answer : ""
            if let latest = liveRuns[run.task] {
                guard latest.handle?.identity == handle.identity else { throw MacWebError.forbidden }
                return .init(status: waiting && !latest.stopping ? "waiting" : "running",
                             answer: SecretRedactor.redact(text), canStop: !latest.stopping)
            }
            // Cancellation may have completed while awaiting the snapshot. Read
            // the matching terminal receipt instead of losing the stop response.
        }
        guard let terminal = remoteTerminals[run.task]?.receipt, terminal.runID == run.run else {
            throw MacWebError.forbidden
        }
        let status: String = switch terminal.outcome {
        case .completed: terminal.confirmed ? "completed" : "failed"
        case .cancelled: "cancelled"
        case .interrupted: "interrupted"
        case .paused, .blocked: "waiting"
        default: "failed"
        }
        var answer = ""
        if detail, status == "completed", terminal.finalMessageVerified {
            answer = SecretRedactor.redact((try? await runtime.voiceFinalAnswer(terminal)) ?? "")
        }
        guard liveRuns[run.task] == nil, remoteTerminals[run.task]?.receipt.runID == run.run else {
            throw MacWebError.forbidden
        }
        return .init(status: status, answer: answer)
    }

    func webStop(_ run: MacWebRun) -> Bool {
        guard !isTerminating, let live = liveRuns[run.task], live.handle?.identity.runID == run.run,
              !live.stopping else { return false }
        stopTask(run.task)
        return true
    }
}
#endif
