// SPDX-License-Identifier: MPL-2.0
import Foundation
import Observation
import FloeDeviceSync

/// Durable intent belongs to one execution peer and grant. The machine owns
/// the data. Never archive its drafts or a cursor without the matching snapshot.
@MainActor @Observable
final class AssistantFollowSession {
    typealias Exchange = @MainActor (DeviceTaskRequest, String) async throws -> DeviceTaskReply
    enum Phase: String, Codable { case waiting, accepted, stopping, rejected, failed }
    struct Item: Identifiable, Codable {
        let id: UUID
        let peer: String
        let project: DeviceTaskProject
        let folder: String
        let kind: DeviceFollowKind
        let once: Bool
        var phase: Phase = .waiting
        var operation: UUID?
        var action: DeviceFollowAction?
        var revision: Int?
        var stopRequested = false
        var ended = false
        var plan: DeviceFollowPlan?
        var cursor: String?
        enum CodingKeys: CodingKey {
            case id, peer, project, folder, kind, once, phase, operation, action, revision, stopRequested, ended
        }
        func matches(_ peer: String, _ project: DeviceTaskProject, _ folder: String, _ kind: DeviceFollowKind) -> Bool {
            self.peer == peer && self.project.projectID == project.projectID &&
            self.project.grantID == project.grantID && self.folder.utf8.elementsEqual(folder.utf8) && self.kind == kind
        }
    }

    private let file: URL
    private let exchange: Exchange
    private(set) var items: [Item] = []
    private(set) var offline: Set<String> = []
    private(set) var busy: Set<String> = []
    private var versions: [String: Int] = [:]
    private(set) var storageFailed = false

    init(directory: URL, exchange: @escaping Exchange) {
        self.exchange = exchange
        file = directory.appendingPathComponent("assistant-follow-v1.json")
        do {
            items = try JSONDecoder().decode([Item].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile { }
        catch { storageFailed = true }
    }

    private func commit(_ updated: [Item]) throws {
        guard !storageFailed else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: file, options: [.atomic, .completeFileProtection])
        items = updated
    }

    private func replace(_ item: Item) throws {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { throw CancellationError() }
        var updated = items
        updated[index] = item
        try commit(updated)
    }

    func revoke(peer: String, project: UUID? = nil) throws {
        versions[peer, default: 0] += 1
        offline.remove(peer)
        let remaining = items.filter { $0.peer != peer || (project != nil && $0.project.projectID != project) }
        guard remaining.count != items.count else { return }
        items = remaining
        do { try commit(remaining) } catch { storageFailed = true; throw error }
    }

    func existing(peer: String, project: DeviceTaskProject, folder: String, kind: DeviceFollowKind) -> Item? {
        items.first { !$0.once && !$0.ended && $0.phase != .rejected && $0.matches(peer, project, folder, kind) }
    }

    private func send(_ request: DeviceTaskRequest, peer: String, token: Int) async throws -> DeviceTaskReply {
        guard versions[peer, default: 0] == token else { throw CancellationError() }
        let response: DeviceTaskReply
        do { response = try await exchange(request, peer) }
        catch {
            guard versions[peer, default: 0] == token else { throw CancellationError() }
            if let failure = error as? DeviceHistorySyncError, failure == .notShared {
                try revoke(peer: peer, project: request.projectID)
            } else if let failure = error as? DeviceHistorySyncError,
                      [.disconnected, .busy, .unavailable].contains(failure) { offline.insert(peer) }
            throw error
        }
        guard versions[peer, default: 0] == token else { throw CancellationError() }
        try Task.checkCancellation()
        guard response.operation == request.operation else { throw DeviceHistorySyncError.invalidResponse }
        return response
    }

    private func directory(_ peer: String, token: Int) async throws -> [DeviceTaskProject] {
        let reply = try await send(.directory, peer: peer, token: token)
        guard let projects = reply.projects, projects.count <= 512,
              Set(projects.map(\.projectID)).count == projects.count else { throw DeviceHistorySyncError.invalidResponse }
        let available = projects.filter { $0.files && $0.followVersion == 1 }
        let kept = items.filter { item in
            item.peer != peer || projects.contains {
                $0.files && $0.projectID == item.project.projectID && $0.grantID == item.project.grantID
            }
        }
        if kept.count != items.count {
            items = kept
            do { try commit(kept) } catch { storageFailed = true; throw error }
        }
        return available
    }

    @discardableResult
    func start(peer: String, project: DeviceTaskProject, folder: String, kind: DeviceFollowKind,
               once: Bool, confirmed: Bool, operationID: UUID = UUID()) async throws -> UUID {
        guard project.files, project.followVersion == 1, DeviceFollowPlan.permitsFolder(folder),
              !peer.isEmpty else { throw DeviceHistorySyncError.notShared }
        guard busy.insert(peer).inserted else { throw DeviceHistorySyncError.busy }
        defer { busy.remove(peer) }
        let token = versions[peer, default: 0]
        guard try await directory(peer, token: token).contains(project) else { throw DeviceHistorySyncError.notShared }
        if let old = items.first(where: { $0.id == operationID }) {
            guard old.once == once, old.matches(peer, project, folder, kind) else { throw DeviceHistorySyncError.conflict }
            return old.id
        }
        if !once, let old = existing(peer: peer, project: project, folder: folder, kind: kind) { return old.id }
        guard confirmed else { throw DeviceHistorySyncError.notShared }
        let item = Item(id: operationID, peer: peer, project: project, folder: folder, kind: kind,
                        once: once, operation: operationID)
        try commit(items + [item])
        try await sync(item, token: token, fresh: true)
        return item.id
    }

    func restore(peer: String) async throws {
        guard busy.insert(peer).inserted else { throw DeviceHistorySyncError.busy }
        defer { busy.remove(peer) }
        let token = versions[peer, default: 0]
        let projects = try await directory(peer, token: token)
        offline.remove(peer)
        var failure: Error?
        for item in items where item.peer == peer && item.phase != .rejected {
            guard token == versions[peer, default: 0] else { throw CancellationError() }
            guard projects.contains(where: { $0.projectID == item.project.projectID && $0.grantID == item.project.grantID })
            else { offline.insert(peer); failure = DeviceHistorySyncError.unsupportedVersion; continue }
            do { try await sync(item, token: token, fresh: false) }
            catch { failure = error }
        }
        if let failure { throw failure }
    }

    func control(id: UUID, action: DeviceFollowAction) async throws {
        guard let source = items.first(where: { $0.id == id }), !source.ended, (!source.once || action == .stop),
              source.phase != .rejected else { throw DeviceHistorySyncError.conflict }
        let peer = source.peer
        guard busy.insert(peer).inserted else { throw DeviceHistorySyncError.busy }
        defer { busy.remove(peer) }
        let token = versions[peer, default: 0]
        var item = source
        if action == .stop {
            item.stopRequested = true
            item.phase = .stopping
            try replace(item)
        } else {
            guard let plan = item.plan, item.operation == nil, !item.stopRequested,
                  (action == .pause && plan.state == .active) || (action == .resume && plan.state == .paused)
            else { throw DeviceHistorySyncError.conflict }
            item.operation = UUID()
            item.action = action
            item.revision = plan.revision
            item.phase = .waiting
            try replace(item)
        }
        guard try await directory(peer, token: token).contains(where: {
            $0.projectID == item.project.projectID && $0.grantID == item.project.grantID
        }) else { throw DeviceHistorySyncError.notShared }
        try await sync(item, token: token, fresh: action != .stop)
    }

    // Fence in-flight work synchronously, before disabling the assistant.
    func requestStopAll() throws {
        for peer in Set(items.map(\.peer)).union(busy) { versions[peer, default: 0] += 1 }
        var updated = items
        for index in updated.indices where !updated[index].ended && updated[index].phase != .rejected {
            updated[index].stopRequested = true
            updated[index].phase = .stopping
            updated[index].plan = nil
            updated[index].cursor = nil
        }
        if !updated.isEmpty { try commit(updated) }
    }

    private func sync(_ source: Item, token: Int, fresh: Bool) async throws {
        var item = source
        if let op = item.operation {
            var receipt: DeviceTaskReceipt?
            if !fresh {
                receipt = try await send(.receipt(project: item.project, operationID: op),
                                         peer: item.peer, token: token).receipt
                guard receipt?.operationID == op else { throw DeviceHistorySyncError.invalidResponse }
            }
            if fresh || receipt?.state == .unknown {
                if item.stopRequested && item.action == nil {
                    // The original request may still arrive. Never replay a start after Stop.
                    return
                }
                if item.stopRequested && item.action != .stop {
                    item.operation = nil
                    item.action = nil
                    item.cursor = nil
                    try replace(item)
                    return try await sync(item, token: token, fresh: false)
                }
                let request: DeviceTaskRequest
                if let action = item.action, let revision = item.revision {
                    request = .followControl(project: item.project, operationID: op, planID: item.id,
                                             action: action, revision: revision)
                } else {
                    request = .followStart(project: item.project, operationID: op, folder: item.folder,
                                           kind: item.kind, once: item.once)
                }
                do { receipt = try await send(request, peer: item.peer, token: token).receipt }
                catch DeviceHistorySyncError.conflict {
                    let wasStarting = item.action == nil
                    item.phase = wasStarting ? .rejected : .failed
                    item.operation = nil
                    item.action = nil
                    item.cursor = nil
                    try replace(item)
                    if !wasStarting { try await sync(item, token: token, fresh: false) }
                    throw DeviceHistorySyncError.conflict
                }
            }
            guard let receipt, receipt.operationID == op else { throw DeviceHistorySyncError.invalidResponse }
            switch receipt.state {
            case .pending, .unknown: return
            case .rejected:
                item.phase = item.action == nil ? .rejected : .failed
                item.operation = nil
                item.action = nil
                if item.phase == .rejected { item.stopRequested = false }
                try replace(item)
                return
            case .accepted:
                guard receipt.planID == item.id else { throw DeviceHistorySyncError.invalidResponse }
                item.operation = nil
                item.action = nil
                item.phase = item.stopRequested ? .stopping : .accepted
                item.cursor = nil
                try replace(item)
            }
        }
        let response: DeviceTaskReply
        do { response = try await send(.followStatus(project: item.project, planID: item.id, after: item.cursor),
                                      peer: item.peer, token: token)
        } catch DeviceHistorySyncError.cursorExpired where item.cursor != nil {
            item.cursor = nil
            try replace(item)
            return try await sync(item, token: token, fresh: false)
        }
        guard let next = response.nextCursor, !next.isEmpty else { throw DeviceHistorySyncError.invalidResponse }
        if response.changed == true, let plan = response.plan {
            guard plan.id == item.id, plan.folder.utf8.elementsEqual(item.folder.utf8), plan.kind == item.kind,
                  (plan.once == true) == item.once, plan.revision >= (item.plan?.revision ?? 1),
                  !item.ended || plan.state == .stopped else { throw DeviceHistorySyncError.invalidResponse }
            item.plan = plan
            item.ended = plan.state == .stopped
            if item.ended { item.stopRequested = false; item.phase = .accepted }
        } else if response.changed != false || item.plan == nil || response.plan != nil {
            throw DeviceHistorySyncError.invalidResponse
        }
        item.cursor = next
        try replace(item)
        if item.stopRequested, item.phase != .failed, let plan = item.plan, !item.ended,
           source.action != .stop {
            item.action = .stop
            item.operation = UUID()
            item.revision = plan.revision
            try replace(item)
            try await sync(item, token: token, fresh: true)
        }
    }
}
