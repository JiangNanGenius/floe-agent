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
    enum Notice { case rejected, notPending, invalidResult, notFetched, changed, retryDownload }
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
    private struct Entry {
        let project: DeviceTaskProject
        let stamp: UUID
    }
    private var listed: [Entry] = []
    private var choice: Entry?
    private var opened: UUID?
    private var snapshot: DeviceRemoteTaskDetail?
    private var retryID: UUID?

    private func live(_ entry: Entry) -> Bool {
        journal.stamp(scope(entry.project), files: entry.project.files) == entry.stamp
    }

    // Filter at read time, even before the view receives onChange and
    // even on a list-only page that never requested a task snapshot.
    var projects: [DeviceTaskProject] { listed.compactMap { live($0) ? $0.project : nil } }
    var selected: DeviceTaskProject? {
        guard let choice, live(choice) else { return nil }
        return choice.project
    }
    var tasks: [RemoteWorkJournal.Bookmark] {
        guard let selected else { return [] }
        let key = scope(selected)
        return journal.tasks.filter { $0.scope == key }
    }
    var pending: RemoteWorkJournal.Pending? {
        guard let selected else { return nil }
        let key = scope(selected)
        return journal.pending.first { $0.scope == key }
    }
    var conversation: UUID? { selected == nil ? nil : opened }
    var detail: DeviceRemoteTaskDetail? {
        guard let snapshotStamp, currentStamp == snapshotStamp else { return nil }
        return snapshot
    }
    var canRetry: Bool { retryID != nil && retryID == pending?.id }
    private(set) var sending = false
    private(set) var downloading = false
    private struct Binding: Equatable {
        let scope: RemoteWorkScope
        let stamp: UUID
        let conversation: UUID
        let run: UUID
    }
    private struct Verified {
        let binding: Binding
        let file: RemoteWorkDownload
        let url: URL
        let path: String?
    }
    private var verified: Verified?
    private var snapshotStamp: UUID?
    var currentStamp: UUID? { selected == nil ? nil : choice?.stamp }
    var accessChanged: Bool {
        if choice != nil { return selected == nil || (snapshotStamp != nil && snapshotStamp != currentStamp) }
        return listed.contains { !live($0) }
    }

    func discardStaleSnapshot() {
        guard accessChanged else { return }
        listed = listed.filter { live($0) }
        select(nil)
        lastDirectory = nil
        state = .connecting
    }
    private var binding: Binding? {
        guard let selected, let conversation, let detail, detail.conversationID == conversation,
              let end = detail.lastTerminal, end.conversationID == conversation,
              detail.confirmedTerminal(for: end.runID)?.outcome == .completed,
              detail.run.map({ $0.runID == end.runID }) ?? true,
              let stamp = currentStamp, stamp == snapshotStamp else { return nil }
        return Binding(scope: scope(selected), stamp: stamp, conversation: conversation, run: end.runID)
    }

    var canFetch: Bool { binding != nil && !suspended && state == .ready && pending == nil && !downloading && !sending }

    var result: URL? {
        guard !suspended, !downloading, state == .ready, let verified, verified.binding == binding else { return nil }
        return verified.url
    }
    var resultPath: String? { result == nil ? nil : verified?.path }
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
    private var suspendedChoice: Entry?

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

    func stamp(for project: DeviceTaskProject) -> UUID? {
        listed.first { $0.project == project && live($0) }?.stamp
    }

    func hasPending(_ project: DeviceTaskProject) -> Bool {
        stamp(for: project) != nil && journal.pending.contains { $0.scope == scope(project) }
    }

    private func resetSnapshot() {
        epoch = UUID()
        polling = nil
        sending = false
        cursor = nil
        snapshot = nil
        snapshotStamp = nil
        notice = nil
        retryID = nil
        discardResults()
    }

    func suspend() {
        suspended = true
        resetSnapshot()
        if let choice { suspendedChoice = choice }
        choice = nil
        lastDirectory = nil
        state = .connecting
        listed = []
    }

    func resume() { suspended = false }

    @discardableResult
    func selectListed(_ project: DeviceTaskProject, stamp: UUID?) -> Bool {
        guard !suspended, !sending, let stamp, stamp == self.stamp(for: project) else { return false }
        select(project)
        return selected == project
    }

    func select(_ project: DeviceTaskProject?) {
        let entry = project.flatMap { project in listed.first { $0.project == project && live($0) } }
        guard project == nil || entry != nil else { return }
        resetSnapshot()
        suspendedChoice = nil
        opened = nil
        choice = entry
    }

    @discardableResult
    func openListed(_ task: RemoteWorkJournal.Bookmark, stamp: UUID?) -> Bool {
        guard !suspended, !sending, let stamp, currentStamp == stamp,
              tasks.contains(task) else { return false }
        open(task.id)
        return conversation == task.id
    }

    func open(_ id: UUID?) {
        guard !sending, selected != nil, id == nil || tasks.contains(where: { $0.id == id }) else { return }
        resetSnapshot()
        opened = id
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

    private func failed(_ error: Error, token: UUID) {
        guard epoch == token, !suspended, !(error is CancellationError) else { return }
        switch error {
        case DeviceHistorySyncError.notShared:
            select(nil)
            listed = []
            lastDirectory = nil
            state = .revoked
        case DeviceHistorySyncError.unsupportedVersion:
            select(nil)
            listed = []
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

    private func readDirectory(_ token: UUID) async throws {
        let ticket = journal.beginDirectory(peer)
        let directory: DeviceTaskReply
        do { directory = try await call(.directory, token) }
        catch {
            try check(token)
            guard journal.isCurrent(ticket, peer: peer) else { throw CancellationError() }
            if case DeviceHistorySyncError.notShared = error { journal.denyDirectory(ticket, peer: peer) }
            throw error
        }
        guard journal.isCurrent(ticket, peer: peer) else { throw CancellationError() }
        guard let fresh = directory.projects else { throw DeviceHistorySyncError.invalidResponse }
        do {
            try journal.applyDirectory(fresh, ticket: ticket, peer: peer)
        } catch {
            // Memory access is revoked before any fallible index write.
            if choice != nil && selected == nil {
                select(nil)
                listed = []
                lastDirectory = nil
                state = .storageFailure
                return
            }
            lastDirectory = nil
            throw error
        }
        listed = fresh.compactMap { project in
            guard let stamp = journal.stamp(scope(project), files: project.files) else { return nil }
            return Entry(project: project, stamp: stamp)
        }
        lastDirectory = .now
        if let previous = suspendedChoice {
            suspendedChoice = nil
            choice = listed.first { $0.stamp == previous.stamp && scope($0.project) == scope(previous.project) }
            if choice == nil { opened = nil }
        }
        if let choice {
            guard let updated = listed.first(where: {
                $0.stamp == choice.stamp && scope($0.project) == scope(choice.project)
            }) else {
                select(nil)
                state = .revoked
                return
            }
            self.choice = updated
        }
        if let conversation, !tasks.contains(where: { $0.id == conversation }) {
            opened = nil
            resetSnapshot()
            state = .revoked
        }
    }

    func refresh(forceDirectory: Bool = false) async {
        await synchronize(forceDirectory: forceDirectory, checkReceipt: true)
    }

    private func synchronize(forceDirectory: Bool, checkReceipt: Bool) async {
        guard !suspended, !sending, polling == nil else { return }
        discardStaleSnapshot()
        let token = epoch
        polling = token
        defer { if polling == token { polling = nil } }
        var readingProgress = false
        do {
            if forceDirectory || lastDirectory.map({ Date().timeIntervalSince($0) >= 15 }) != false ||
                accessChanged {
                try await readDirectory(token)
                try check(token)
            }
            guard let project = selected else { state = .ready; return }
            guard let stamp = currentStamp else { throw CancellationError() }
            if checkReceipt, let pending {
                let response = try await call(.receipt(project: project, operationID: pending.id), token)
                try apply(response, to: pending, stamp: stamp, queried: true)
            }
            guard let conversation else { state = .ready; return }
            guard currentStamp == stamp else { throw CancellationError() }
            readingProgress = true
            let reply: DeviceTaskReply
            do {
                reply = try await call(.progress(project: project, conversationID: conversation, after: cursor), token)
            } catch DeviceHistorySyncError.cursorExpired {
                guard currentStamp == stamp else { throw CancellationError() }
                guard cursor != nil else { throw DeviceHistorySyncError.invalidResponse }
                cursor = nil
                reply = try await call(.progress(project: project, conversationID: conversation, after: nil), token)
            }
            guard currentStamp == stamp else {
                discardStaleSnapshot()
                return
            }
            guard let next = reply.nextCursor, (1...160).contains(next.utf8.count), let changed = reply.changed else {
                throw DeviceHistorySyncError.invalidResponse
            }
            if changed {
                guard let snapshot = try reply.detail?.bounded(), snapshot.conversationID == conversation,
                      snapshot.lastTerminal.map({ $0.conversationID == conversation }) ?? true else {
                    throw DeviceHistorySyncError.invalidResponse
                }
                let previous = verified?.binding ?? binding
                snapshotStamp = stamp
                self.snapshot = snapshot
                if previous != binding { discardResults() }
                cursor = next
            } else if detail == nil || reply.detail != nil || next != cursor {
                cursor = nil
                throw DeviceHistorySyncError.invalidResponse
            }
            state = .ready
        } catch DeviceHistorySyncError.notShared where readingProgress && token == epoch && !suspended {
            // A newer local run may have displaced only this task. Never prune
            // siblings or treat this as permission to retry a mutation.
            resetSnapshot()
            opened = nil
            notice = .changed
            state = .connecting
            lastDirectory = nil
            let retry = epoch
            polling = retry
            defer { if polling == retry { polling = nil } }
            do {
                try await readDirectory(retry)
                try check(retry)
                state = .ready
            } catch { failed(error, token: retry) }
        } catch { failed(error, token: token) }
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
            await send(record, project: project)
        } catch { state = .storageFailure }
    }

    func retry() async {
        guard let pending, canRetry, !sending, !downloading, state == .ready, let selected,
              journal.pending.contains(pending) else { return }
        await send(pending, project: selected)
    }

    private func send(_ record: RemoteWorkJournal.Pending, project: DeviceTaskProject) async {
        guard !suspended, let stamp = currentStamp, selected == project,
              scope(project) == record.scope, pending == record else { return }
        // Fence an earlier progress poll before sending. No fallback to a v1 write.
        epoch = UUID()
        let token = epoch
        polling = nil
        sending = true
        retryID = nil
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
            try apply(reply, to: record, stamp: stamp, queried: false)
        } catch { failed(error, token: token) }
    }

    private func apply(_ reply: DeviceTaskReply, to record: RemoteWorkJournal.Pending, stamp: UUID, queried: Bool) throws {
        // No suspension between validating the ticket and journal.finish.
        // This covers both the initial response and a later receipt lookup.
        guard currentStamp == stamp, let selected, scope(selected) == record.scope,
              pending == record else { throw CancellationError() }
        guard let receipt = reply.receipt, receipt.operationID == record.id else {
            throw DeviceHistorySyncError.invalidResponse
        }
        retryID = nil
        switch receipt.state {
        case .unknown: retryID = queried ? record.id : nil; return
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
                opened = id
                cursor = nil
                snapshot = nil
                snapshotStamp = nil
                discardResults()
            }
        }
    }

    func cancelDownload() {
        transfer?.cancel()
        transfer = nil
        if let download { Task { await download.discard() } }
        download = nil
        received = 0
        total = 0
        downloading = false
    }

    private func discardResults() {
        cancelDownload()
        if let old = verified {
            verified = nil
            Task { await old.file.discard() }
        }
    }

    func fetch(path: String?) {
        guard canFetch, let project = selected, let binding else { return }
        do {
            if let path, !project.files || !RemoteWorkDownload.safePath(path) { throw RemoteWorkDownload.Failure.invalidResult }
            cancelDownload()
            let file = try RemoteWorkDownload(parent: folder, path: path)
            download = file
            downloading = true
            notice = nil
            transfer = Task { [weak self] in
                await self?.receive(file, project: project, expected: binding, path: path)
            }
        } catch { notice = .invalidResult }
    }

    private func receive(_ file: RemoteWorkDownload, project: DeviceTaskProject, expected: Binding,
                         path: String?) async {
        var failures = 0
        defer { if download === file { cancelDownload() } }
        while download === file, !Task.isCancelled {
            let token = epoch
            do {
                let offset = await file.offset
                guard binding == expected else { return }
                let response = try await call(.result(project: project, conversationID: expected.conversation,
                                                      runID: expected.run, offset: offset, path: path), token)
                guard binding == expected else { return }
                guard let at = response.offset, let size = response.size, let digest = response.digest,
                      let bytes = response.bytes, let more = response.hasMore else {
                    throw RemoteWorkDownload.Failure.invalidResult
                }
                let url = try await file.append(at: at, size: size, digest: digest, bytes: bytes, more: more)
                try check(token)
                guard download === file, binding == expected else { return }
                received = at + bytes.count
                total = size
                failures = 0
                if let url {
                    let old = verified
                    verified = Verified(binding: expected, file: file, url: url, path: path)
                    download = nil
                    downloading = false
                    transfer = nil
                    if let old { Task { await old.file.discard() } }
                    return
                }
            } catch {
                guard download === file else { return }
                if let reason = error as? DeviceHistorySyncError,
                   [.disconnected, .unavailable, .busy].contains(reason), failures < 4 {
                    failures += 1
                    try? await Task.sleep(for: .seconds(failures))
                    continue
                }
                // Detach the failing task before cancelling its staging file.
                transfer = nil
                cancelDownload()
                if case DeviceHistorySyncError.notShared = error {
                    // A missing path, replaced run and revoked grant all use
                    // this code. Fence old polls and require a fresh directory
                    // AND full progress before restoring any verified link.
                    epoch = UUID()
                    polling = nil
                    lastDirectory = nil
                    cursor = nil
                    snapshot = nil
                    snapshotStamp = nil
                    state = .connecting
                    let recheck = epoch
                    await synchronize(forceDirectory: true, checkReceipt: false)
                    if recheck == epoch, state == .ready, binding == expected, notice == nil {
                        notice = .notFetched
                    }
                } else { notice = failures > 0 ? .retryDownload : .invalidResult }
                return
            }
        }
    }
}
