// SPDX-License-Identifier: MPL-2.0
import Foundation
import CryptoKit

public struct DeviceTaskProject: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID { projectID }
    public let projectID: UUID
    public let grantID: UUID
    public let name: String
    public let files: Bool
    public let followVersion: Int?
    public init(projectID: UUID, grantID: UUID, name: String, files: Bool, followVersion: Int? = nil) {
        self.followVersion = followVersion
        self.projectID = projectID
        self.grantID = grantID
        self.name = name
        self.files = files
    }
}

public struct DeviceTaskRequest: Codable, Sendable {
    public enum Operation: String, Codable, Sendable { case directory, create, control, receipt, progress, result
        case followStart, followControl, followStatus
    }
    public private(set) var version: Int
    public let operation: Operation
    public private(set) var projectID: UUID?
    public private(set) var grantID: UUID?
    public private(set) var operationID: UUID?
    public private(set) var text: String?
    public private(set) var command: DeviceRemoteControlRequest?
    public private(set) var conversationID: UUID?
    public private(set) var runID: UUID?
    public private(set) var after: String?
    public private(set) var offset: Int?
    public private(set) var path: String?

    public private(set) var once: Bool?
    public private(set) var folder: String?
    public private(set) var kind: DeviceFollowKind?
    public private(set) var action: DeviceFollowAction?
    public private(set) var planID: UUID?
    public private(set) var revision: Int?
    var isFollowMutation: Bool { operation == .followStart || operation == .followControl }
    var isMutation: Bool { isFollowMutation || operation == .create || operation == .control }

    public static func followStart(project: DeviceTaskProject, operationID: UUID, folder: String, kind: DeviceFollowKind, once: Bool = false) -> Self {
        var request = Self(.followStart, project, operationID)
        request.once = once ? true : nil
        request.folder = folder
        request.kind = kind
        return request
    }
    public static func followControl(project: DeviceTaskProject, operationID: UUID, planID: UUID,
                                     action: DeviceFollowAction, revision: Int) -> Self {
        var request = Self(.followControl, project, operationID)
        request.planID = planID
        request.action = action
        request.revision = revision
        return request
    }
    public static func followStatus(project: DeviceTaskProject, planID: UUID, after: String? = nil) -> Self {
        var request = Self(.followStatus, project)
        request.planID = planID
        request.after = after
        return request
    }

    private init(_ operation: Operation, _ project: DeviceTaskProject? = nil, _ id: UUID? = nil) {
        self.version = 2
        self.operation = operation
        projectID = project?.projectID
        grantID = project?.grantID
        operationID = id
    }

    public static let directory = Self(.directory)
    public static func create(project: DeviceTaskProject, operationID: UUID, text: String) -> Self {
        var request = Self(.create, project, operationID)
        request.text = text
        return request
    }
    public static func control(project: DeviceTaskProject, command: DeviceRemoteControlRequest) -> Self {
        var request = Self(.control, project, command.operationID)
        request.command = command
        return request
    }
    public static func receipt(project: DeviceTaskProject, operationID: UUID) -> Self {
        Self(.receipt, project, operationID)
    }
    public static func progress(project: DeviceTaskProject, conversationID: UUID, after: String? = nil) -> Self {
        var request = Self(.progress, project)
        request.conversationID = conversationID
        request.after = after
        return request
    }
    public static func result(project: DeviceTaskProject, conversationID: UUID, runID: UUID,
                              offset: Int = 0, path: String? = nil) -> Self {
        var request = Self(.result, project)
        request.conversationID = conversationID
        request.runID = runID
        request.offset = offset
        request.path = path
        return request
    }

    var normalized: Self {
        var request = self
        if once == false { request.once = nil }
        return request
    }

    func validate() throws {
        guard version == 2 else { throw DeviceHistorySyncError.unsupportedVersion }
        let invalid = DeviceHistorySyncError.invalidResponse
        guard (projectID != nil) == (operation != .directory), (grantID != nil) == (operation != .directory),
              (operationID != nil) == (isMutation || operation == .receipt),
              once == nil || operation == .followStart,
              (folder != nil) == (operation == .followStart), (kind != nil) == (operation == .followStart),
              (planID != nil) == (operation == .followStatus || operation == .followControl),
              (action != nil) == (operation == .followControl), (revision != nil) == (operation == .followControl),
              (1...Int(Int32.max)).contains(revision ?? 1),
              (conversationID != nil) == [.progress, .result].contains(operation),
              (text != nil) == (operation == .create), (command != nil) == (operation == .control),
              (runID != nil) == (operation == .result), (offset != nil) == (operation == .result),
              (offset ?? 0) >= 0, path == nil || operation == .result,
              after == nil || operation == .progress || operation == .followStatus else { throw invalid }
        if let folder, !DeviceFollowPlan.permitsFolder(folder) { throw DeviceHistorySyncError.notShared }
        if let command {
            guard command.isMutation, command.operationID == operationID else { throw invalid }
            _ = try command.validated()
        }
        if let text {
            guard text.utf8.count <= 65536, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid }
        }
        if let after, !(1...160).contains(after.utf8.count) { throw invalid }
        if let path {
            guard path.utf8.count <= 4096, !path.contains("\\"), !path.utf8.contains(0),
                  path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                      !$0.isEmpty && !$0.hasPrefix(".") && $0.utf8.count <= 255
                  }) else { throw DeviceHistorySyncError.notShared }
        }
    }
}

public struct DeviceTaskReceipt: Codable, Sendable {
    public enum State: String, Codable, Sendable { case unknown, pending, accepted, rejected }
    public let operationID: UUID
    public let state: State
    public var conversationID: UUID?
    public var runID: UUID?
    public var response: DeviceRemoteControlResponse?
    public var planID: UUID?

    public init(operationID: UUID, state: State, conversationID: UUID? = nil,
                runID: UUID? = nil, response: DeviceRemoteControlResponse? = nil, planID: UUID? = nil) {
        self.planID = planID
        self.operationID = operationID
        self.state = state
        self.conversationID = conversationID
        self.runID = runID
        self.response = response
    }
}

public struct DeviceTaskReply: Codable, Sendable {
    public private(set) var version: Int
    public let operation: DeviceTaskRequest.Operation
    public internal(set) var projects: [DeviceTaskProject]?
    public internal(set) var receipt: DeviceTaskReceipt?
    public internal(set) var nextCursor: String?
    public internal(set) var changed: Bool?
    public internal(set) var plan: DeviceFollowPlan?
    public internal(set) var detail: DeviceRemoteTaskDetail?
    public internal(set) var offset: Int?
    public internal(set) var size: Int?
    public internal(set) var digest: String?
    public internal(set) var bytes: Data?
    public internal(set) var hasMore: Bool?

    public init(_ operation: DeviceTaskRequest.Operation) {
        version = 2
        self.operation = operation
    }

    func validate(for request: DeviceTaskRequest) throws {
        let invalid = DeviceHistorySyncError.invalidResponse
        guard version == 2, operation == request.operation, plan == nil || operation == .followStatus else { throw invalid }
        switch operation {
        case .directory:
            guard let projects, projects.count <= 512, Set(projects.map(\.projectID)).count == projects.count,
                  projects.allSatisfy({ (1...1024).contains($0.name.utf8.count) }) else { throw invalid }
        case .followStatus:
            guard let nextCursor, (1...160).contains(nextCursor.utf8.count), changed == (plan != nil),
                  plan?.valid(for: request.planID) ?? (request.after == nextCursor),
                  plan == nil || nextCursor != request.after else { throw invalid }
        case .receipt, .create, .control, .followStart, .followControl:
            guard let receipt, receipt.operationID == request.operationID else { throw invalid }
            if let id = receipt.planID {
                guard request.isFollowMutation || operation == .receipt,
                      receipt.state == .accepted, receipt.conversationID == nil, receipt.runID == nil,
                      receipt.response == nil, operation == .receipt || id == (request.planID ?? request.operationID)
                else { throw invalid }
            } else if receipt.state == .accepted && (receipt.conversationID == nil || request.isFollowMutation) {
                throw invalid
            }
            if let command = request.command, receipt.state == .accepted {
                guard let response = receipt.response, receipt.conversationID == command.conversationID,
                      receipt.runID == command.runID else { throw invalid }
                _ = try response.validated(for: command)
            }
        case .progress:
            guard let nextCursor, (1...160).contains(nextCursor.utf8.count),
                  changed == (detail != nil), detail != nil || request.after == nextCursor else { throw invalid }
            if let detail {
                guard detail.conversationID == request.conversationID else { throw invalid }
                _ = try DeviceRemoteControlResponse.taskDetail(detail).validated(for: .taskDetail(conversationID: detail.conversationID))
            }
        case .result:
            guard let offset, offset == request.offset, let size, size >= offset, let bytes,
                  bytes.count <= 393216, bytes.count <= size-offset, !bytes.isEmpty || size == offset,
                  hasMore == (bytes.count < size-offset), let digest, digest.utf8.count == 64,
                  digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw invalid }
        }
    }
}

func deviceDigest(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

func deviceCanonical<Value: Encodable>(_ value: Value) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

/// Only a digest and the minimal receipt survive a restart. No prompts or file contents.
private actor DeviceCommandLedger {
    private struct Entry: Codable {
        let projectID: UUID
        let grantID: UUID
        let digest: String
        let receipt: DeviceTaskReceipt
    }
    private let directory: URL
    init(directory: URL) { self.directory = directory }

    private func file(_ peer: String, _ id: UUID) -> URL {
        directory.appendingPathComponent(deviceDigest(Data(peer.utf8))).appendingPathComponent(id.uuidString)
    }

    func enter(_ peer: String, _ request: DeviceTaskRequest) throws -> DeviceTaskReceipt? {
        guard let id = request.operationID, let project = request.projectID, let grant = request.grantID
        else { throw DeviceHistorySyncError.invalidResponse }
        let url = file(peer, id)
        let query = request.operation == .receipt
        let digest = try deviceDigest(deviceCanonical(request))
        do {
            let entry = try JSONDecoder().decode(Entry.self, from: Data(contentsOf: url))
            guard entry.grantID == grant, entry.projectID == project else { throw DeviceHistorySyncError.notShared }
            guard entry.receipt.operationID == id, query || entry.digest == digest else { throw DeviceHistorySyncError.conflict }
            return entry.receipt
        } catch CocoaError.fileReadNoSuchFile {
            if query { return DeviceTaskReceipt(operationID: id, state: .unknown) }
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let entry = Entry(projectID: project, grantID: grant, digest: digest, receipt: .init(operationID: id, state: .pending))
        // Exclusive reservation also protects concurrent service instances.
        try deviceCanonical(entry).write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: url)
        try handle.synchronize()
        try handle.close()
        return nil
    }

    func owner(_ peer: String, _ request: DeviceTaskRequest) throws -> DeviceTaskReceipt {
        guard let task = request.conversationID ?? request.command?.conversationID else {
            throw DeviceHistorySyncError.notShared
        }
        let index = file(peer, task).appendingPathExtension("owner")
        guard let raw = try? Data(contentsOf: index),
              let entry = try? JSONDecoder().decode(Entry.self, from: raw),
              entry.receipt.state == .accepted, entry.receipt.conversationID == task,
              entry.grantID == request.grantID, entry.projectID == request.projectID else {
            throw DeviceHistorySyncError.notShared
        }
        if let requested = request.runID ?? request.command?.runID, requested != entry.receipt.runID {
            throw DeviceHistorySyncError.notShared
        }
        return entry.receipt
    }

    func finish(_ peer: String, _ request: DeviceTaskRequest, _ receipt: DeviceTaskReceipt) throws {
        guard let project = request.projectID, let grant = request.grantID, request.operationID == receipt.operationID
        else { throw DeviceHistorySyncError.invalidResponse }
        let entry = Entry(projectID: project, grantID: grant, digest: try deviceDigest(deviceCanonical(request)), receipt: receipt)
        let encoded = try deviceCanonical(entry)
        if request.operation == .create, receipt.state == .accepted, let task = receipt.conversationID {
            try encoded.write(to: file(peer, task).appendingPathExtension("owner"), options: .atomic)
        }
        try encoded.write(to: file(peer, receipt.operationID), options: .atomic)
    }
}

public final class DeviceTaskHost: Sendable {
    public typealias Projects = @MainActor @Sendable (String) async throws -> [DeviceTaskProject]
    public typealias Mutation = @MainActor @Sendable (String, DeviceTaskRequest) async throws -> DeviceTaskReceipt
    public typealias Snapshot = @MainActor @Sendable (String, DeviceTaskRequest) async throws -> DeviceRemoteTaskDetail
    public typealias ResultBytes = @MainActor @Sendable (String, DeviceTaskRequest) async throws -> Data
    let follow: DeviceFollowHost?
    private let ledger: DeviceCommandLedger
    private let projects: Projects
    private let mutation: Mutation
    private let snapshot: Snapshot
    private let result: ResultBytes

    public init(directory: URL, follow: DeviceFollowHost? = nil, projects: @escaping Projects, mutate: @escaping Mutation,
                snapshot: @escaping Snapshot, result: @escaping ResultBytes) {
        self.follow = follow
        ledger = DeviceCommandLedger(directory: directory)
        self.projects = projects
        self.mutation = mutate
        self.snapshot = snapshot
        self.result = result
    }

    /// Local executor presentation only. Candidates come from the latest local
    /// runs, never from the network. An owner index alone can precede receipt
    /// commit. Require both, and re-check the live grants after actor hops.
    /// Does not reserve operations, fetch content, or confer control rights.
    public func acceptedTaskRuns(
        for peer: String, matching candidates: [UUID: (projectID: UUID, runID: UUID)]
    ) async -> [UUID: DeviceTaskProject] {
        guard !candidates.isEmpty, !Task.isCancelled,
              let allowed = try? await projects(peer), !allowed.isEmpty else { return [:] }
        var matches: [UUID: DeviceTaskProject] = [:]
        for (task, candidate) in candidates {
            guard !Task.isCancelled else { return [:] }
            guard let project = allowed.first(where: { $0.projectID == candidate.projectID }),
                  let owner = try? await ledger.owner(peer, .result(project: project, conversationID: task,
                                                                   runID: candidate.runID)),
                  let receipt = try? await ledger.enter(peer, .receipt(project: project, operationID: owner.operationID)),
                  receipt.state == .accepted, receipt.conversationID == task, receipt.runID == candidate.runID,
                  receipt.planID == nil, receipt.response == nil else { continue }
            matches[task] = project
        }
        guard !matches.isEmpty, let current = try? await projects(peer), !Task.isCancelled else { return [:] }
        return matches.filter { current.contains($0.value) }
    }

    private func authorize(_ peer: String, _ request: DeviceTaskRequest) async throws -> [DeviceTaskProject] {
        let list = try await projects(peer)
        if request.operation != .directory {
            guard let project = list.first(where: { $0.projectID == request.projectID && $0.grantID == request.grantID }),
                  request.path == nil || project.files else { throw DeviceHistorySyncError.notShared }
            if request.isFollowMutation || request.operation == .followStatus {
                guard project.files else { throw DeviceHistorySyncError.notShared }
                guard follow != nil else { throw DeviceHistorySyncError.unsupportedVersion }
            }
        }
        return list
    }

    func handle(_ peer: String, payload: Data) async throws -> Data {
        let request = try JSONDecoder().decode(DeviceTaskRequest.self, from: payload).normalized
        try request.validate()
        let allowed = try await authorize(peer, request)
        if request.operation == .control || request.operation == .result {
            _ = try await ledger.owner(peer, request)
        }
        if case .resolveApproval(_, _, _, _, let decision) = request.command,
           decision.rememberFileScope != nil || decision.rememberToolScope != nil {
            throw DeviceHistorySyncError.notShared
        }
        var reply = DeviceTaskReply(request.operation)
        switch request.operation {
        case .directory:
            reply.projects = allowed.map { project in
                .init(projectID: project.projectID, grantID: project.grantID, name: project.name,
                      files: project.files, followVersion: follow != nil && project.files ? 1 : nil)
            }
        case .followStatus:
            guard let follow else { throw DeviceHistorySyncError.unsupportedVersion }
            // The follow host checks the bound folder again after this final grant check.
            return try await follow.status(peer, request) {
                _ = try await self.authorize(peer, request)
            }
        case .create, .control, .receipt, .followStart, .followControl:
            if let existing = try await ledger.enter(peer, request) {
                reply.receipt = existing
                if existing.state == .pending, let follow, let committed = try await follow.recovered(peer, request) {
                    reply.receipt = committed
                }
            } else {
                _ = try await authorize(peer, request)
                let receipt: DeviceTaskReceipt
                if request.isFollowMutation, let follow {
                    do { receipt = try await follow.apply(peer, request) }
                    catch {
                        if let id = request.operationID {
                            try await ledger.finish(peer, request, .init(operationID: id, state: .rejected))
                        }
                        throw error
                    }
                    if request.operation == .followStart || request.action == .resume {
                        Task(priority: .utility) { try? await follow.runDue() }
                    }
                } else {
                    receipt = try await mutation(peer, request)
                }
                reply.receipt = receipt
                try reply.validate(for: request)
                try await ledger.finish(peer, request, receipt)
            }
        case .progress:
            let owner = try await ledger.owner(peer, request)
            var detail = try await snapshot(peer, request).bounded()
            // A local continuation may share the conversation ID, but the
            // project grant only covers the run accepted for this operation.
            let runs = [detail.run?.runID, detail.pendingQuestion?.runID,
                        detail.pendingApproval?.runID, detail.lastTerminal?.runID]
            guard runs.compactMap({ $0 }).allSatisfy({ $0 == owner.runID }) else {
                throw DeviceHistorySyncError.notShared
            }
            let fetched = detail.fetchedAt
            let revision = detail.version
            detail.version = 0
            detail.fetchedAt = Date(timeIntervalSinceReferenceDate: 0)
            let cursor = try deviceDigest(deviceCanonical(detail))
            detail.version = revision
            detail.fetchedAt = fetched
            reply.nextCursor = cursor
            reply.changed = cursor != request.after
            if cursor != request.after { reply.detail = detail }
        case .result:
            let data = try await result(peer, request)
            guard let offset = request.offset, offset <= data.count else { throw DeviceHistorySyncError.invalidResponse }
            let length = min(data.count-offset, 393216)
            reply.offset = offset
            reply.size = data.count
            reply.digest = deviceDigest(data)
            reply.bytes = data.subdata(in: offset..<(offset+length))
            reply.hasMore = length < data.count-offset
        }
        try reply.validate(for: request)
        let encoded = try deviceCanonical(reply)
        let current = try await authorize(peer, request)
        if reply.receipt?.planID != nil {
            guard follow != nil, current.contains(where: {
                $0.projectID == request.projectID && $0.grantID == request.grantID && $0.files
            }) else { throw DeviceHistorySyncError.notShared }
        }
        if request.operation == .directory, current != allowed { throw DeviceHistorySyncError.notShared }
        return encoded
    }
}

extension DeviceTaskProject {
    public static func permitsFilePath(_ path: String) -> Bool {
        DeviceWorkspacePath.isSyncable(path) &&
            !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0.hasPrefix(".") }
    }
}
