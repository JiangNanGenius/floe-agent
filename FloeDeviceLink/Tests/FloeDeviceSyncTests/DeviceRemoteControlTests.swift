// SPDX-License-Identifier: MPL-2.0

import FloeDeviceLink
@testable import FloeDeviceSync
import Foundation
import Testing

@MainActor
@Test(.timeLimit(.minutes(1)))
func remoteControlDefaultsOffAndIsIndependentOfConversationAndWorkspaceShares() async throws {
    let fixture = try RemoteCenterFixture()
    defer { Task { await fixture.cleanup() } }
    let shared = UUID(), privateTask = UUID()
    let mac = fixture.makeCenter(name: "mac", host: .init { _, request -> DeviceRemoteControlResponse in
        switch request {
        case .listTasks:
            return .taskList([.init(conversationID: shared, title: "Shared"),
                              .init(conversationID: privateTask, title: "Private ordinary")])
        case .listPage(let offset):
            let all: [DeviceRemoteTaskSummary] = [
                .init(conversationID: shared, title: "Shared"),
                .init(conversationID: privateTask, title: "Private ordinary")
            ]
            return .taskPage(.init(offset: offset, totalCount: all.count,
                                   hasMore: false, tasks: Array(all.dropFirst(offset))))
        default:
            throw DeviceHistorySyncError.invalidResponse
        }
    }, tasks: [shared, privateTask])
    let ipad = fixture.makeCenter(name: "ipad")
    try await fixture.pair(mac, ipad)

    #expect(mac.supportsRemoteControlHosting)
    #expect(!ipad.supportsRemoteControlHosting)
    let macID = mac.fingerprint ?? ""
    let ipadID = ipad.fingerprint ?? ""
    #expect(!macID.isEmpty && !ipadID.isEmpty)
    #expect(mac.peers.first?.trustsRemoteControl == false)

    // Conversation sharing alone never grants remote control.
    await mac.share(shared, with: ipadID, enabled: true)
    #expect(await ipad.remoteConversations(from: macID)?.map(\.id) == [shared])
    let offSupport = await ipad.remoteControlSupport(of: macID)
    #expect(offSupport == .requiresHostAuthorization)
    await #expect(throws: DeviceHistorySyncError.notShared) {
        _ = try await ipad.remoteTasks(from: macID)
    }

    // iPad has no host, so its own remote-control toggle cannot be enabled.
    await ipad.setRemoteControl(macID, enabled: true)
    #expect(ipad.peers.first?.trustsRemoteControl == false)

    // Granting remote control exposes every ordinary task, not only shared ones.
    await mac.setRemoteControl(ipadID, enabled: true)
    #expect(mac.peers.first?.trustsRemoteControl == true)
    let onSupport = await ipad.remoteControlSupport(of: macID)
    #expect(onSupport == .enabled)
    let tasks = try await ipad.remoteTasks(from: macID)
    #expect(Set(tasks.map(\.conversationID)) == [shared, privateTask])
    // Remote control did not widen the conversation list.
    #expect(await ipad.remoteConversations(from: macID)?.map(\.id) == [shared])

    // Revoking remote control leaves the conversation share untouched.
    await mac.setRemoteControl(ipadID, enabled: false)
    let revokedSupport = await ipad.remoteControlSupport(of: macID)
    #expect(revokedSupport == .requiresHostAuthorization)
    await #expect(throws: DeviceHistorySyncError.notShared) {
        _ = try await ipad.remoteTasks(from: macID)
    }
    #expect(await ipad.remoteConversations(from: macID)?.map(\.id) == [shared])

    // Consent persists across a center reload from the same settings file.
    await mac.setRemoteControl(ipadID, enabled: true)
    await mac.pause()
    let reloaded = fixture.makeCenter(name: "mac")
    #expect(reloaded.peers.first?.trustsRemoteControl == true)

    // Unpairing immediately invalidates trust; re-pairing starts off again.
    await reloaded.remove(ipadID)
    #expect(reloaded.peers.isEmpty)
    await reloaded.activate()
    await reloaded.pair(try DeviceHistoryPairingTicket(code: #require(ipad.pairingCode)), named: "iPad")
    #expect(reloaded.peers.first?.trustsRemoteControl == false)
    await ipad.pause()
}

@MainActor
@Test(.timeLimit(.minutes(1)))
func remoteControlRevocationFailsInFlightAndQueuedMainActorCallsClosed() async throws {
    let gate = RemoteGate()
    let entered = RemoteCounter()
    let peer = "peer-a"
    let broker = DeviceRemoteControlBroker(host: .init { _, _ in
        await entered.increment()
        await gate.wait()
        return .taskList([.init(conversationID: UUID(), title: "Late")])
    })
    broker.update(trustedPeers: [peer])
    let payload = try JSONEncoder().encode(DeviceRemoteControlRequest.listTasks)

    // 1. Revocation while the host closure is suspended must discard its result.
    let inFlight = Task { try await broker.handle(peer: peer, payload: payload) }
    await gate.waitUntilEntered()
    #expect(await entered.count == 1)
    broker.update(trustedPeers: [])
    await gate.open()
    await #expect(throws: DeviceHistorySyncError.notShared) {
        _ = try await inFlight.value
    }

    // 2. Revocation while queued behind synchronous main-thread work must prevent entry.
    broker.update(trustedPeers: [peer])
    let mainSemaphore = DispatchSemaphore(value: 0)
    DispatchQueue.main.async { _ = mainSemaphore.wait(timeout: .now() + 5) }
    let queued = Task { try await broker.handle(peer: peer, payload: payload) }
    await Task.detached {
        try? await Task.sleep(for: .milliseconds(50))
        broker.update(trustedPeers: [])
        mainSemaphore.signal()
    }.value
    await #expect(throws: DeviceHistorySyncError.notShared) {
        _ = try await queued.value
    }
    let callsAfterQueue = await entered.count
    #expect(callsAfterQueue == 1, "Host must not run after revocation while queued on the main actor")
}

@MainActor
@Test(.timeLimit(.minutes(1)))
func remoteControlLegacyPeersAndStoredSettingsStayCompatible() async throws {
    let fixture = try RemoteCenterFixture()
    defer { Task { await fixture.cleanup() } }
    let taskID = UUID()
    let archive = Data([9, 8, 7])
    let legacy = fixture.makeCenter(name: "legacy", host: .init { _, _ -> DeviceRemoteControlResponse in
        Issue.record("A legacy host must never receive remote-control requests")
        return .taskList([])
    }, protocolVersion: 0, tasks: [taskID], archive: archive)
    let ipad = fixture.makeCenter(name: "ipad")
    try await fixture.pair(legacy, ipad)
    let legacyID = legacy.fingerprint ?? ""
    await legacy.share(taskID, with: ipad.fingerprint ?? "", enabled: true)

    let legacySupport = await ipad.remoteControlSupport(of: legacyID)
    #expect(legacySupport == .requiresPeerUpdate)
    await #expect(throws: DeviceHistorySyncError.unsupportedVersion) {
        _ = try await ipad.remoteTasks(from: legacyID)
    }
    // History sync still works after the rejected remote-control probe.
    #expect(await ipad.remoteConversations(from: legacyID)?.map(\.id) == [taskID])
    await ipad.receive(taskID, from: legacyID)
    #expect(fixture.importedArchive == archive)

    // An older settings file without `remoteControlTrusted` decodes as off.
    let oldSettings = Data("""
    {"enabled":true,"usesPublicRelay":false,"peers":[{"name":"Old Mac","address":{"endpointID":"\(legacyID)","directAddresses":[]},"sharedConversations":[]}]}
    """.utf8)
    try oldSettings.write(to: fixture.url("old-settings-settings.json"), options: .atomic)
    let decoded = fixture.makeCenter(name: "old-settings")
    #expect(decoded.peers.count == 1)
    #expect(decoded.peers.first?.trustsRemoteControl == false)
    await legacy.pause()
    await ipad.pause()
}

@MainActor
@Test(.timeLimit(.minutes(1)))
func remoteControlApprovalQuestionSteerAndConfirmedStopRoundTrip() async throws {
    let fixture = try RemoteCenterFixture()
    defer { Task { await fixture.cleanup() } }
    let conversationID = UUID(), runID = UUID(), workspaceID = UUID()
    let host = SyntheticRemoteHost(conversationID: conversationID, runID: runID, workspaceID: workspaceID)
    let mac = fixture.makeCenter(name: "mac", host: .init { peer, request -> DeviceRemoteControlResponse in
        try await host.handle(peer: peer, request: request)
    })
    let ipad = fixture.makeCenter(name: "ipad")
    try await fixture.pair(mac, ipad)
    let macID = mac.fingerprint ?? "", ipadID = ipad.fingerprint ?? ""
    await mac.setRemoteControl(ipadID, enabled: true)

    let initial = try await ipad.remoteTaskDetail(conversationID, from: macID)
    let approval = try #require(initial.pendingApproval)
    #expect(approval.callID.hasPrefix("card-nonce-"))
    #expect(approval.rememberFileScopes == [.task, .workspace])
    #expect(approval.rememberToolScopes == [.task, .project, .session])

    // Remember scopes outside the offered set are rejected locally before sending.
    var fileOnlyApproval = approval
    fileOnlyApproval.rememberToolScopes = [.task, .project]
    await #expect(throws: DeviceHistorySyncError.invalidResponse) {
        _ = try await ipad.resolveRemoteApproval(
            fileOnlyApproval, decision: .allow(rememberFile: .workspace, rememberTool: .session), on: macID)
    }

    let approvalReceipt = try await ipad.resolveRemoteApproval(
        approval, decision: .allow(rememberFile: .task, rememberTool: .project), on: macID)
    #expect(approvalReceipt.accepted)
    let recorded = host.approvalDecision
    #expect(recorded?.rememberFileScope == .task && recorded?.rememberToolScope == .project)

    // Duplicate operationID returns the host receipt without reapplying.
    let duplicate = try await ipad.resolveRemoteApproval(
        approval, decision: .deny, operationID: approvalReceipt.operationID, on: macID)
    #expect(duplicate.accepted)
    let approvalCalls = host.approvalCalls
    #expect(approvalCalls == 1)

    // Question CAS: first answer wins, stale revision is never overwritten.
    let question = try #require(initial.pendingQuestion)
    let item = try #require(question.currentQuestion)
    let answer = try item.validated(.init(selectedOptionIDs: [], customText: "Use the blue theme"))
    let questionReceipt = try await ipad.answerRemoteQuestion(question, item: item, answer: answer, on: macID)
    #expect(questionReceipt.accepted)
    let stale = try await ipad.answerRemoteQuestion(question, item: item, answer: answer, on: macID)
    #expect(!stale.accepted && stale.alreadySettled)

    // Steer records durable guidance for the exact run.
    let steer = try await ipad.steerRemoteTask(conversationID, runID: runID, text: "Prefer concise output", on: macID)
    #expect(steer.accepted && steer.queuedInputID != nil)
    let steered = try await ipad.remoteTaskDetail(conversationID, from: macID)
    #expect(steered.run?.queuedInputs.map(\.text) == ["Prefer concise output"])

    // Stop is only "stopped" after the host confirms the durable terminal boundary.
    let stop = try await ipad.stopRemoteTask(conversationID, runID: runID, on: macID)
    #expect(!stop.confirmedStopped)
    let stopping = try await ipad.remoteTaskDetail(conversationID, from: macID)
    #expect(stopping.confirmedTerminal(for: runID) == nil)

    host.confirmTermination()
    let stopped = try await ipad.remoteTaskDetail(conversationID, from: macID)
    #expect(stopped.confirmedTerminal(for: runID)?.outcome == .cancelled)
    await mac.pause()
    await ipad.pause()
}

@Test(.timeLimit(.minutes(1)))
func remoteControlPagesAllTasksAndNeverReplaysDisconnectedCommands() async throws {
    let serverIdentity = FloeDeviceLinkIdentity.generate()
    let clientIdentity = FloeDeviceLinkIdentity.generate()
    let serverLink = try await FloeDeviceLink.bind(identity: serverIdentity,
        trustedEndpointIDs: [clientIdentity.endpointID], relay: .disabled, bindAddress: "127.0.0.1:0")
    let clientLink = try await FloeDeviceLink.bind(identity: clientIdentity,
        trustedEndpointIDs: [serverIdentity.endpointID], relay: .disabled, bindAddress: "127.0.0.1:0")
    defer {
        Task { try? await clientLink.close(); try? await serverLink.close() }
    }
    let allTasks = (0..<450).map { DeviceRemoteTaskSummary(conversationID: UUID(), title: "Task \($0)") }
    let counters = RemoteWireCounters()
    let listener = Task {
        while let connection = try? await serverLink.acceptNext() {
            await counters.recordConnection()
            Task {
                while let stream = try? await connection.receiveRequest() {
                    let outer = try? JSONDecoder().decode(DeviceHistorySync.Request.self, from: stream.payload)
                    if outer?.operation == .offers {
                        try? await stream.respond(JSONEncoder().encode(DeviceHistorySync.Reply(
                            offers: [], remoteControl: true)))
                        continue
                    }
                    guard let data = outer?.remotePayload,
                          let request = try? JSONDecoder().decode(DeviceRemoteControlRequest.self, from: data) else {
                        try? await stream.respond(JSONEncoder().encode(DeviceHistorySync.Reply(
                            failure: DeviceHistorySyncError.invalidResponse.rawValue)))
                        continue
                    }
                    await counters.record(request)
                    switch request {
                    case .listPage(let offset):
                        let slice = Array(allTasks.dropFirst(offset).prefix(DeviceRemoteControlLimits.maximumTaskPageSize))
                        let page = DeviceRemoteTaskPage(offset: offset, totalCount: allTasks.count,
                                                        hasMore: offset + slice.count < allTasks.count, tasks: slice)
                        let bytes = try? JSONEncoder().encode(DeviceRemoteControlResponse.taskPage(page))
                        try? await stream.respond(JSONEncoder().encode(DeviceHistorySync.Reply(remotePayload: bytes)))
                    case .steer:
                        // Simulate a drop after receiving the mutation, before any reply.
                        try? connection.close()
                        return
                    default:
                        try? await stream.respond(JSONEncoder().encode(DeviceHistorySync.Reply(
                            failure: DeviceHistorySyncError.invalidResponse.rawValue)))
                    }
                }
            }
        }
    }
    defer { listener.cancel() }

    let client = DeviceRemoteControlClient(peer: serverLink.address()) {
        try await clientLink.connect(to: serverLink.address())
    }
    let fetched = try await client.listTasks()
    #expect(fetched.count == 450)
    #expect(fetched.map(\.title) == allTasks.map(\.title))
    #expect(await counters.pageOffsets == [0, 200, 400])

    await #expect(throws: DeviceHistorySyncError.disconnected) {
        _ = try await client.perform(.steer(operationID: UUID(), conversationID: UUID(), runID: UUID(), text: "once"))
    }
    // Next read-only poll reconnects and re-reads; the dropped steer is NOT replayed.
    let reread = try await client.listTaskPage(offset: 0)
    #expect(reread.totalCount == 450)
    #expect(await counters.steerCount == 1)
    #expect(await counters.connections >= 2)
    await client.close()
    listener.cancel()
    try? await clientLink.close()
    try? await serverLink.close()
}

@Test func remoteControlWireValidationRejectsMismatchedVersionsAndReceipts() throws {
    let request = DeviceRemoteControlRequest.steer(
        operationID: UUID(), conversationID: UUID(), runID: UUID(), text: "Keep going")
    let encoded = try JSONEncoder().encode(request)
    #expect(try JSONDecoder().decode(DeviceRemoteControlRequest.self, from: encoded) == request)

    let future = Data("{\"version\":99,\"operation\":\"listTasks\"}".utf8)
    #expect(throws: DeviceHistorySyncError.unsupportedVersion) {
        _ = try JSONDecoder().decode(DeviceRemoteControlRequest.self, from: future)
    }
    let unknown = Data("{\"version\":1,\"operation\":\"execShell\"}".utf8)
    #expect(throws: DeviceHistorySyncError.unsupportedVersion) {
        _ = try JSONDecoder().decode(DeviceRemoteControlRequest.self, from: unknown)
    }
    #expect(throws: DeviceHistorySyncError.invalidResponse) {
        _ = try DeviceRemoteControlRequest.steer(
            operationID: UUID(), conversationID: UUID(), runID: UUID(),
            text: String(repeating: "x", count: DeviceRemoteControlLimits.maximumSteerBytes + 1)).validated()
    }

    // A receipt for another operation or run must never complete this call.
    #expect(throws: DeviceHistorySyncError.invalidResponse) {
        _ = try DeviceRemoteControlResponse.steer(
            .init(operationID: UUID(), accepted: true)).validated(for: request)
    }
    let conversationID = UUID(), runID = UUID()
    let stop = DeviceRemoteControlRequest.stop(operationID: UUID(), conversationID: conversationID, runID: runID)
    #expect(throws: DeviceHistorySyncError.invalidResponse) {
        _ = try DeviceRemoteControlResponse.stop(.init(
            operationID: stop.operationID!, accepted: true,
            terminal: .init(runID: UUID(), conversationID: conversationID, outcome: .cancelled, confirmed: true))
        ).validated(for: stop)
    }

    // Question answers enforce single-select/custom exclusivity and notes policy.
    let item = DeviceRemoteQuestionItem(
        questionID: "q1", text: "Pick one", options: [.init(id: "a", label: "A")],
        selectionMode: .single, allowsFreeText: false)
    #expect(throws: DeviceHistorySyncError.invalidResponse) {
        _ = try item.validated(.init(selectedOptionIDs: ["a"], customText: "other"))
    }
    #expect(throws: DeviceHistorySyncError.invalidResponse) {
        _ = try item.validated(.init(selectedOptionIDs: ["a"], freeText: "not allowed"))
    }
    #expect(throws: DeviceHistorySyncError.invalidResponse) {
        _ = try item.validated(.init(selectedOptionIDs: ["unknown"]))
    }
    #expect(try item.validated(.init(customText: "my answer")).customText == "my answer")
}

// MARK: - Synthetic fixtures

@MainActor
private final class SyntheticRemoteHost {
    let conversationID: UUID
    let runID: UUID
    let workspaceID: UUID
    var approvalCalls = 0
    var approvalDecision: DeviceRemoteApprovalDecision?
    private var handledOperations: [UUID: DeviceRemoteControlResponse] = [:]
    private var detail: DeviceRemoteTaskDetail

    init(conversationID: UUID, runID: UUID, workspaceID: UUID) {
        self.conversationID = conversationID
        self.runID = runID
        self.workspaceID = workspaceID
        let approval = DeviceRemoteApproval(
            conversationID: conversationID, runID: runID, workspaceID: workspaceID,
            callID: "card-nonce-\(UUID().uuidString)", toolName: "workspace.writeFile",
            reason: "Write report", path: "report.md", text: "hello",
            rememberFileScopes: [.task, .workspace], rememberToolScopes: [.task, .project, .session])
        let item = DeviceRemoteQuestionItem(
            questionID: "q1", text: "Which theme?", options: [
                .init(id: "blue", label: "Blue"), .init(id: "green", label: "Green")
            ], selectionMode: .single, allowsFreeText: true)
        let question = DeviceRemoteQuestion(
            requestID: "req-1", conversationID: conversationID, runID: runID,
            toolCallID: "ask-1", questions: [item])
        detail = DeviceRemoteTaskDetail(
            conversationID: conversationID, title: "Report", version: 1,
            run: .init(runID: runID, phase: .running, prompt: "Write a report", answerText: "Drafting…"),
            pendingApproval: approval, pendingQuestion: question)
    }

    func handle(peer: String, request: DeviceRemoteControlRequest) async throws -> DeviceRemoteControlResponse {
        if let operationID = request.operationID, let cached = handledOperations[operationID] {
            return cached
        }
        let response: DeviceRemoteControlResponse
        switch request {
        case .listTasks:
            response = .taskList([.init(conversationID: conversationID, title: detail.title, isRunning: detail.isRunning)])
        case .listPage(let offset):
            let all: [DeviceRemoteTaskSummary] = [
                .init(conversationID: conversationID, title: detail.title, isRunning: detail.isRunning)
            ]
            response = .taskPage(.init(offset: offset, totalCount: all.count, hasMore: false,
                                       tasks: Array(all.dropFirst(offset))))
        case .taskDetail(let id):
            guard id == conversationID else { throw DeviceHistorySyncError.invalidResponse }
            response = .taskDetail(detail)
        case .resolveApproval(_, _, let run, let callID, let decision):
            approvalCalls += 1
            guard run == runID, detail.pendingApproval?.callID == callID else {
                response = .approval(.init(operationID: request.operationID!, accepted: false))
                break
            }
            approvalDecision = decision
            detail.pendingApproval = nil
            response = .approval(.init(operationID: request.operationID!, accepted: true))
        case .answerQuestion(_, let target, let answer):
            guard target.conversationID == conversationID, target.runID == runID,
                  detail.pendingQuestion?.requestID == target.requestID,
                  let item = detail.pendingQuestion?.currentQuestion,
                  item.questionID == target.questionID, item.revision == target.expectedRevision else {
                response = .question(.init(operationID: request.operationID!, accepted: false, alreadySettled: true))
                break
            }
            _ = try item.validated(answer)
            detail.pendingQuestion = nil
            response = .question(.init(operationID: request.operationID!, accepted: true))
        case .cancelQuestion:
            detail.pendingQuestion = nil
            response = .question(.init(operationID: request.operationID!, accepted: true))
        case .steer(_, _, let run, let text):
            guard run == runID, detail.run?.isActive == true else {
                response = .steer(.init(operationID: request.operationID!, accepted: false))
                break
            }
            let inputID = UUID()
            detail.run?.queuedInputs.append(.init(id: inputID, text: text, isGuidance: true))
            response = .steer(.init(operationID: request.operationID!, accepted: true, queuedInputID: inputID, promoted: true))
        case .stop(_, _, let run):
            guard run == runID, detail.run != nil else {
                response = .stop(.init(operationID: request.operationID!, accepted: false))
                break
            }
            detail.run?.stopping = true
            detail.run?.phase = .cancelling
            response = .stop(.init(operationID: request.operationID!, accepted: true, terminal: nil))
        }
        if let operationID = request.operationID { handledOperations[operationID] = response }
        return response
    }

    func confirmTermination() {
        detail.run = nil
        detail.pendingApproval = nil
        detail.pendingQuestion = nil
        detail.lastTerminal = .init(runID: runID, conversationID: conversationID,
                                    outcome: .cancelled, confirmed: true, finishedAt: Date())
    }
}

private actor RemoteGate {
    private var entered = false
    private var isOpen = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        if isOpen { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func open() {
        isOpen = true
        let waiters = openWaiters
        openWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private actor RemoteCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor RemoteWireCounters {
    private(set) var pageOffsets: [Int] = []
    private(set) var steerCount = 0
    private(set) var connections = 0
    func record(_ request: DeviceRemoteControlRequest) {
        switch request {
        case .listPage(let offset): pageOffsets.append(offset)
        case .steer: steerCount += 1
        default: break
        }
    }
    func recordConnection() { connections += 1 }
}

@MainActor
private final class RemoteCenterFixture {
    let root: URL
    var importedArchive: Data?
    private var centers: [DeviceHistorySyncCenter] = []

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "floe-remote-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func url(_ name: String) -> URL { root.appending(path: name) }

    func makeCenter(name: String, host: DeviceRemoteControlHost? = nil, protocolVersion: Int = 1,
                    tasks: [UUID] = [], archive: Data = Data([1])) -> DeviceHistorySyncCenter {
        let keyFile = url("\(name).key")
        let center = DeviceHistorySyncCenter(
            settingsURL: url("\(name)-settings.json"),
            identityStorage: .init(load: { try? Data(contentsOf: keyFile) },
                                   save: { try $0.write(to: keyFile, options: .atomic) }),
            source: .init(list: { allowed in tasks.filter { allowed.contains($0) }.map { .init(id: $0, title: "Task") } },
                          export: { _, _ in archive }),
            localTasks: { tasks.map { .init(id: $0, title: "Task") } },
            importHistory: { [weak self] _, data in
                await MainActor.run { self?.importedArchive = data }
                return 1
            },
            remoteControlHost: host,
            remoteControlProtocolVersion: protocolVersion)
        centers.append(center)
        return center
    }

    func pair(_ left: DeviceHistorySyncCenter, _ right: DeviceHistorySyncCenter) async throws {
        await left.activate()
        await left.setEnabled(true)
        await right.activate()
        await right.setEnabled(true)
        let leftCode = try #require(left.pairingCode)
        let rightCode = try #require(right.pairingCode)
        await left.pair(try DeviceHistoryPairingTicket(code: rightCode), named: "Right")
        await right.pair(try DeviceHistoryPairingTicket(code: leftCode), named: "Left")
    }

    func cleanup() async {
        for center in centers { await center.pause() }
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
@Test(.timeLimit(.minutes(1)))
func pairedDraftsRequireAnIndependentGrantAndRotateOnReauthorization() async throws {
    let fixture = try RemoteCenterFixture()
    defer { Task { await fixture.cleanup() } }
    let mac = fixture.makeCenter(name: "host", host: .init { _, _ in .taskList([]) })
    let ipad = fixture.makeCenter(name: "client")
    try await fixture.pair(mac, ipad)
    let host = try #require(mac.fingerprint)
    let client = try #require(ipad.fingerprint)
    let notes = Data("draft quotation".utf8)
    mac.installDraftHost(showFolder: { _ in }) { peer, grant, bytes in
        guard peer == client, bytes == notes else { throw DeviceHistorySyncError.notShared }
        return Data(grant.uuidString.utf8)
    }
    await mac.setRemoteControl(client, enabled: true)
    await #expect(throws: DeviceHistorySyncError.notShared) {
        try await ipad.requestProjectDraft(from: host, payload: notes)
    }
    await mac.setRemoteControl(client, enabled: false)
    await mac.setDraftAccess(for: client, enabled: true)
    let first = try #require(mac.activeDraftGrants.first)
    let answer = try await ipad.requestProjectDraft(from: host, payload: notes)
    #expect(answer == Data(first.uuidString.utf8))
    #expect(mac.peers.first?.trustsRemoteControl == false)
    #expect(!ipad.canHostProjectDrafts)
    await mac.setDraftAccess(for: client, enabled: false)
    #expect(mac.activeDraftGrants.isEmpty)
    await #expect(throws: DeviceHistorySyncError.notShared) {
        try await ipad.requestProjectDraft(from: host, payload: notes)
    }
    await mac.setDraftAccess(for: client, enabled: true)
    #expect(mac.activeDraftGrants.count == 1 && !mac.activeDraftGrants.contains(first))
    await mac.remove(client)
    #expect(mac.activeDraftGrants.isEmpty)
}

@Test("Remote approval previews preserve both received texts and respect host limits")
func remoteApprovalReviewBoundaries() throws {
    try checkRemoteApprovalReview { passed, name in
        #expect(passed, "\(name)")
    }
}

private func checkRemoteApprovalReview(_ check: (Bool, String) -> Void) throws {
    typealias Review = DeviceRemoteApprovalReview
    let base = DeviceRemoteApproval(conversationID: UUID(), runID: UUID(), workspaceID: UUID(),
                                    callID: "review-a", toolName: "workspace.replaceText", path: "report.txt")
    func card(_ old: String?, _ new: String?) -> DeviceRemoteApproval {
        var value = base
        value.previousText = old
        value.text = new
        return value
    }
    func checkedPair(_ old: String, _ new: String, _ name: String) throws {
        let actual = try card(old, new).validated()
        let review = Review(actual)
        check(review.original?.utf8.elementsEqual(old.utf8) == true &&
              review.proposed?.utf8.elementsEqual(new.utf8) == true &&
              review.canAllow && Review.permits(.allow(), shown: actual, current: actual), name)
    }
    let at = String(repeating: "a", count: 23_999) + "Z"
    let over = at + "!"
    try checkedPair(at, over, "24000 original / 24001 replacement")
    try checkedPair(over, at, "24001 original / 24000 replacement")
    try checkedPair(over + "\r\n旧👩🏽‍💻", over + "\n新e\u{301}", "Unicode tails")
    try checkedPair("", "insert", "empty original")
    try checkedPair(over, "", "clear value")
    let full = String(repeating: "中", count: 10_921) + "a🧭"
    check(full.utf8.count == 32_768, "UTF-8 boundary")
    try checkedPair(full, String(repeating: "x", count: 32_768), "exact byte limit both sides")
    let replacement = Review(card(nil, over))
    check(replacement.replacementOnly && replacement.proposed == over && replacement.canAllow, "host sent replacement only")
    var create = card(nil, over)
    create.toolName = "workspace.createFile"
    create.rememberFileScopes = [.task]
    let file = Review(try create.validated())
    check(file.canAllow && !file.replacementOnly && file.proposed == over, "single field")
    let unsupported = DeviceRemoteApprovalDecision.allow(rememberFile: .workspace)
    check((try? unsupported.validated(for: create)) == nil, "scope still validated")
    for (name, invalid) in [("original too large", card(full + "!", "new")),
                            ("replacement too large", card("old", full + "!")),
                            ("missing replacement", card(over, nil))] {
        check(Review(invalid).restriction == .incomplete &&
              !Review.permits(.allow(), shown: invalid, current: invalid) &&
              Review.permits(.deny, shown: invalid, current: invalid), name)
    }
    var oversized = card("before", full + "!")
    oversized.canAllow = false
    let limited = try oversized.validated()
    check(limited.text == full && Review(limited).restriction == .host &&
          !Review.permits(.allow(), shown: limited, current: limited) &&
          Review.permits(.deny, shown: limited, current: limited), "host denied before clamp")
    var restricted = card(nil, "short")
    restricted.canAllow = false
    check(!Review(restricted).canAllow && Review.permits(.deny, shown: restricted, current: restricted), "short host denial")
    let shown = card(at, over)
    var other = shown
    other.callID = "review-b"
    check(!Review.permits(.allow(), shown: shown, current: other) &&
          !Review.permits(.deny, shown: shown, current: other), "same text different card")
    check(!Review.permits(.allow(), shown: shown, current: nil), "card removed")
    check(!Review.permits(.allow(), shown: shown, current: card(at, at)), "changed replacement")
    check(!Review.permits(.allow(), shown: shown, current: card(over, over)), "changed original")
    var revoked = shown
    revoked.canAllow = false
    check(!Review.permits(.allow(), shown: shown, current: revoked), "approval withdrawn")
}

@Test("Remote approval path limits apply to the actual display value, independently of the payload")
func remoteApprovalDisplayPathLimit() {
    let at = String(repeating: "路", count: 340) + "🧭"
    #expect(at.utf8.count == 1_024)
    var card = DeviceRemoteApproval(conversationID: UUID(), runID: UUID(), workspaceID: UUID(),
                                    callID: "review-path", toolName: "workspace.createFile", path: at,
                                    text: "new", rememberFileScopes: [.task])
    #expect(DeviceRemoteApprovalReview(card).canAllow)
    let previous = card
    card.path = at + "a"
    #expect(!DeviceRemoteApprovalReview.pathFits(card.path))
    #expect(!DeviceRemoteApprovalReview(card).canAllow)
    #expect(!DeviceRemoteApprovalReview.permits(.allow(rememberFile: .task), shown: card, current: card))
    #expect(DeviceRemoteApprovalReview.permits(.deny, shown: card, current: card))
    #expect(!DeviceRemoteApprovalReview.permits(.allow(), shown: previous, current: card))
    card.path = nil
    #expect(DeviceRemoteApprovalReview(card).canAllow)
    card.canAllow = false
    #expect(!DeviceRemoteApprovalReview(card).canAllow)
}
