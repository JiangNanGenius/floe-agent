// SPDX-License-Identifier: MPL-2.0

import Foundation
import Observation
import FloeDeviceSync

/// One explicit destination. Route changes never change the authenticated peer.
/// Snapshots and cursors form a pair held in memory; a cold start requests a
/// complete snapshot using only the durable conversation identity.
@Observable @MainActor
final class RemoteProjectSession {
    enum State { case connecting, ready, reconnecting, revoked, legacy, invalid, storageFailure }
    enum Notice { case rejected, notPending, invalidResult, changed, retryDownload }
    typealias Exchange = @MainActor (DeviceTaskRequest, String) async throws -> DeviceTaskReply

    enum Mutation: Codable {
        case create(String)
        case control(DeviceRemoteControlRequest)
    }

    let peer: String
    private let journal: RemoteWorkJournal
    private let exchange: Exchange
    private let folder: URL
    private(set) var state: State = .connecting
    private(set) var projects: [DeviceTaskProject] = []
    private(set) var selected: DeviceTaskProject?
    private(set) var tasks: [RemoteWorkJournal.Bookmark] = []
    private(set) var conversation: UUID?
    private(set) var detail: DeviceRemoteTaskDetail?
    private(set) var pending: RemoteWorkJournal.Pending?
    private(set) var canRetry = false
    private(set) var sending = false
    private(set) var downloading = false
    private(set) var result: URL?
    private(set) var received = 0
    private(set) var total = 0
    var notice: Notice?
    private var cursor: String?
    private var epoch = UUID()
    private var polling: UUID?
    private var download: RemoteWorkDownload?
    private var transfer: Task<Void, Never>?
    private var lastDirectory: Date?
    private var suspended = false
    private var suspendedScope: RemoteWorkScope?

    init(peer: String, journal: RemoteWorkJournal, folder: URL, exchange: @escaping Exchange) {
        self.peer = peer
        self.journal = journal
        self.folder = folder
        self.exchange = exchange
    }

    private func scope(_ project: DeviceTaskProject) -> RemoteWorkScope {
        .init(peer: peer, project: project.projectID, grant: project.grantID)
    }

    var pendingMutation: Mutation? {
        guard let pending, let selected, scope(selected) == pending.scope else { return nil }
        return try? JSONDecoder().decode(Mutation.self, from: pending.payload)
    }

    func hasPending(_ project: DeviceTaskProject) -> Bool {
        journal.pending.contains { $0.scope == scope(project) }
    }

    private func readBookmarks() {
        guard let selected else { tasks = []; pending = nil; return }
        let identity = scope(selected)
        tasks = journal.tasks.filter { $0.scope == identity }
        pending = journal.pending.first { $0.scope == identity }
    }

    private func resetSnapshot() {
        epoch = UUID()
        polling = nil
        sending = false
        cursor = nil
        detail = nil
        notice = nil
        canRetry = false
        cancelDownload()
    }

    func suspend() {
        suspended = true
        resetSnapshot()
        if let selected { suspendedScope = scope(selected) }
        selected = nil
        lastDirectory = nil
        state = .connecting
        projects = []
        tasks = []
        pending = nil
    }

    func resume() { suspended = false }

    func select(_ project: DeviceTaskProject?) {
        if let project, !projects.contains(project) { return }
        resetSnapshot()
        suspendedScope = nil
        conversation = nil
        selected = project
        readBookmarks()
    }

    func open(_ id: UUID?) {
        guard !sending, id == nil || tasks.contains(where: { $0.id == id }) else { return }
        resetSnapshot()
        conversation = id
    }

    private func check(_ token: UUID) throws {
        guard token == epoch, !suspended else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func call(_ request: DeviceTaskRequest, _ token: UUID) async throws -> DeviceTaskReply {
        try check(token)
        let reply = try await exchange(request, peer)
        try check(token)
        guard reply.version == 2, reply.operation == request.operation else {
            throw DeviceHistorySyncError.invalidResponse
        }
        return reply
    }

    private func failed(_ error: Error, token: UUID, wholePeer: Bool = false) {
        guard epoch == token, !suspended, !(error is CancellationError) else { return }
        switch error {
        case DeviceHistorySyncError.notShared:
            let previous = selected.map(scope)
            select(nil)
            projects = []
            lastDirectory = nil
            state = .revoked
            do { try journal.prune { $0.peer == peer && (wholePeer || $0 == previous) } }
            catch { state = .storageFailure }
        case DeviceHistorySyncError.unsupportedVersion:
            select(nil)
            projects = []
            state = .legacy
        case DeviceHistorySyncError.disconnected, DeviceHistorySyncError.unavailable, DeviceHistorySyncError.busy:
            lastDirectory = nil
            state = .reconnecting
        case DeviceHistorySyncError.conflict:
            notice = .changed
            cursor = nil
        case is CocoaError, is RemoteWorkJournal.Failure, is DecodingError:
            state = .storageFailure
        default:
            state = .invalid
        }
    }

    func refresh(forceDirectory: Bool = false) async {
        guard !suspended, !sending, polling == nil else { return }
        let token = epoch
        polling = token
        defer { if polling == token { polling = nil } }
        var listing = false
        do {
            if forceDirectory || lastDirectory.map({ Date().timeIntervalSince($0) >= 15 }) != false {
                listing = true
                let directory = try await call(.directory, token)
                guard let fresh = directory.projects, fresh.count <= 512,
                      Set(fresh.map(\.projectID)).count == fresh.count else {
                    throw DeviceHistorySyncError.invalidResponse
                }
                let grants = Set(fresh.map(scope))
                try journal.prune { $0.peer == peer && !grants.contains($0) }
                projects = fresh
                lastDirectory = .now
                listing = false
                if let previous = suspendedScope {
                    suspendedScope = nil
                    selected = fresh.first { scope($0) == previous }
                    if selected == nil { conversation = nil }
                }
                if let selected {
                    guard let project = fresh.first(where: { scope($0) == scope(selected) }),
                          project.files == selected.files else {
                        select(nil)
                        state = .revoked
                        return
                    }
                    self.selected = project
                }
                readBookmarks()
                if let conversation, !tasks.contains(where: { $0.id == conversation }) {
                    self.conversation = nil
                    resetSnapshot()
                    state = .revoked
                    return
                }
            }
            state = .ready
            guard let project = selected else { return }
            if let pending {
                let response = try await call(.receipt(project: project, operationID: pending.id), token)
                try apply(response, to: pending, queried: true)
            }
            guard let conversation else { return }
            let reply: DeviceTaskReply
            do {
                reply = try await call(.progress(project: project, conversationID: conversation, after: cursor), token)
            } catch DeviceHistorySyncError.cursorExpired {
                guard cursor != nil else { throw DeviceHistorySyncError.invalidResponse }
                cursor = nil
                reply = try await call(.progress(project: project, conversationID: conversation, after: nil), token)
            }
            guard let next = reply.nextCursor, (1...160).contains(next.utf8.count), let changed = reply.changed else {
                throw DeviceHistorySyncError.invalidResponse
            }
            if changed {
                guard let snapshot = try reply.detail?.bounded(), snapshot.conversationID == conversation,
                      snapshot.lastTerminal.map({ $0.conversationID == conversation }) ?? true else {
                    throw DeviceHistorySyncError.invalidResponse
                }
                if snapshot.lastTerminal?.runID != detail?.lastTerminal?.runID { cancelDownload() }
                detail = snapshot
                cursor = next
            } else if detail == nil || reply.detail != nil || next != cursor {
                cursor = nil
                throw DeviceHistorySyncError.invalidResponse
            }
        } catch { failed(error, token: token, wholePeer: listing) }
    }

    func create(_ text: String, operationID: UUID = UUID()) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard conversation == nil, (1...65536).contains(text.utf8.count) else { return }
        await begin(.create(text), id: operationID)
    }

    func control(_ command: DeviceRemoteControlRequest) async {
        guard let id = command.operationID, let detail, detail.conversationID == command.conversationID,
              let run = detail.run, run.isActive, run.runID == command.runID,
              let checked = try? command.validated() else { return }
        switch checked {
        case .resolveApproval(_, _, _, let call, let decision):
            guard let card = detail.pendingApproval, card.callID == call,
                  (try? decision.validated(for: card)) != nil else { return }
        case .answerQuestion(_, let target, let answer):
            guard let card = detail.pendingQuestion, let item = card.currentQuestion,
                  item.answerSensitivity == .ordinary, target == card.target(for: item),
                  (try? item.validated(answer)) != nil else { return }
        case .cancelQuestion(_, _, _, let request):
            guard detail.pendingQuestion?.requestID == request else { return }
        case .steer, .stop: guard !run.stopping else { return }
        default: return
        }
        await begin(.control(checked), id: id)
    }

    private func begin(_ mutation: Mutation, id: UUID) async {
        guard state == .ready, !suspended, !sending, !downloading, pending == nil, let project = selected else { return }
        do {
            let record = try RemoteWorkJournal.Pending(scope: scope(project), id: id, conversation: conversation,
                                                       payload: JSONEncoder().encode(mutation))
            try journal.begin(record)
            readBookmarks()
            await send(record, project: project)
        } catch { state = .storageFailure }
    }

    func retry() async {
        guard let pending, canRetry, !sending, !downloading, state == .ready, let selected,
              journal.pending.contains(pending) else { return }
        await send(pending, project: selected)
    }

    private func send(_ record: RemoteWorkJournal.Pending, project: DeviceTaskProject) async {
        guard !suspended, scope(project) == record.scope, pending == record else { return }
        // Fence an earlier progress poll before sending. No fallback to a v1 write.
        epoch = UUID()
        let token = epoch
        polling = nil
        sending = true
        canRetry = false
        notice = nil
        defer { if token == epoch { sending = false } }
        do {
            let request: DeviceTaskRequest
            switch try JSONDecoder().decode(Mutation.self, from: record.payload) {
            case .create(let text):
                request = .create(project: project, operationID: record.id, text: text)
            case .control(let command):
                guard command.operationID == record.id, command.conversationID == record.conversation else {
                    throw RemoteWorkJournal.Failure.invalidOperation
                }
                request = .control(project: project, command: command)
            }
            let reply = try await call(request, token)
            try apply(reply, to: record, queried: false)
        } catch { failed(error, token: token) }
    }

    private func apply(_ reply: DeviceTaskReply, to record: RemoteWorkJournal.Pending, queried: Bool) throws {
        guard let receipt = reply.receipt, receipt.operationID == record.id else {
            throw DeviceHistorySyncError.invalidResponse
        }
        canRetry = false
        switch receipt.state {
        case .unknown: canRetry = queried; return
        case .pending: return
        case .rejected:
            try journal.finish(record, accepted: nil)
            notice = .rejected
        case .accepted:
            guard let id = receipt.conversationID else { throw DeviceHistorySyncError.invalidResponse }
            if case .control(let command) = try JSONDecoder().decode(Mutation.self, from: record.payload) {
                guard let response = receipt.response, id == record.conversation,
                      receipt.runID == command.runID else {
                    throw DeviceHistorySyncError.invalidResponse
                }
                switch try response.validated(for: command) {
                case .approval(let item): if !item.accepted { notice = .notPending }
                case .question(let item): if !item.accepted { notice = .notPending }
                case .steer(let item): if !item.accepted { notice = .rejected }
                case .stop(let item): if !item.accepted { notice = .notPending }
                default: throw DeviceHistorySyncError.invalidResponse
                }
            }
            try journal.finish(record, accepted: id)
            if record.conversation == nil {
                conversation = id
                cursor = nil
                detail = nil
                cancelDownload()
            }
        }
        readBookmarks()
    }

    func cancelDownload() {
        transfer?.cancel()
        transfer = nil
        if let download { Task { await download.discard() } }
        result = nil
        download = nil
        received = 0
        total = 0
        downloading = false
    }

    func fetch(path: String?) {
        guard let project = selected, let conversation, let terminal = detail?.lastTerminal,
              terminal.confirmed, terminal.outcome == .completed, state == .ready,
              pending == nil, !downloading, !sending, !suspended else { return }
        do {
            if let path, !project.files || !RemoteWorkDownload.safePath(path) { throw RemoteWorkDownload.Failure.invalidResult }
            cancelDownload()
            let file = try RemoteWorkDownload(parent: folder, path: path)
            download = file
            downloading = true
            notice = nil
            transfer = Task { [weak self] in
                await self?.receive(file, project: project, conversation: conversation, run: terminal.runID, path: path)
            }
        } catch { notice = .invalidResult }
    }

    private func receive(_ file: RemoteWorkDownload, project: DeviceTaskProject, conversation: UUID,
                         run: UUID, path: String?) async {
        var failures = 0
        defer { if download === file { downloading = false; transfer = nil } }
        while download === file, !Task.isCancelled {
            let token = epoch
            do {
                let offset = await file.offset
                let response = try await call(.result(project: project, conversationID: conversation, runID: run,
                                                      offset: offset, path: path), token)
                guard let at = response.offset, let size = response.size, let digest = response.digest,
                      let bytes = response.bytes, let more = response.hasMore else {
                    throw RemoteWorkDownload.Failure.invalidResult
                }
                let url = try await file.append(at: at, size: size, digest: digest, bytes: bytes, more: more)
                try check(token)
                guard download === file else { return }
                received = at + bytes.count
                total = size
                failures = 0
                if let url { result = url; return }
            } catch {
                guard download === file else { return }
                if let reason = error as? DeviceHistorySyncError,
                   [.disconnected, .unavailable, .busy].contains(reason), failures < 4 {
                    failures += 1
                    try? await Task.sleep(for: .seconds(failures))
                    continue
                }
                cancelDownload()
                if case DeviceHistorySyncError.notShared = error { failed(error, token: token) }
                else { notice = failures > 0 ? .retryDownload : .invalidResult }
                return
            }
        }
    }
}
