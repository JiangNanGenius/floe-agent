// SPDX-License-Identifier: MPL-2.0
import Foundation

/// No model, task executor or write callback is available to this scheduler.
/// The host reauthorizes each scan independently of an incoming connection.
public actor DeviceFollowHost {
    public typealias Resolve = @MainActor @Sendable (String, UUID, UUID) async throws -> DeviceWorkspaceRoot
    private struct Job: Codable {
        let peer: String
        let project: UUID
        let grant: UUID
        let binding: String
        var plan: DeviceFollowPlan
        var operations: [UUID]
        // The earlier C1 snapshot stored only an aggregate digest.
        var digest: String?
        var versions: [String: String]?
        func matches(_ peer: String, _ project: UUID?, _ grant: UUID?) -> Bool {
            self.peer == peer && self.project == project && self.grant == grant
        }

        // Project, grant and root were checked by the caller. A missing or
        // replaced child must not expose drafts, or revoke sibling plans.
        func folderIsCurrent(in directory: DeviceWorkspaceDirectory) throws -> Bool {
            if plan.folder == "." {
                guard try directory.followBinding(".") == binding else { throw DeviceHistorySyncError.notShared }
                return true
            }
            guard DeviceFollowPlan.permitsFolder(plan.folder) else { throw DeviceHistorySyncError.notShared }
            return (try? directory.followBinding(plan.folder)) == binding
        }

        var controlsOnly: DeviceFollowPlan {
            var control = plan
            control.checks = []
            return control
        }

        func statusReply(for request: DeviceTaskRequest, readable: Bool) throws -> Data {
            let snapshot = readable ? plan : controlsOnly
            var bytes = try deviceCanonical(snapshot)
            // Keep readable C1 cursors unchanged. Even an originally empty
            // history must be replaced on loss and return of this directory.
            if !readable { bytes.insert(0, at: bytes.startIndex) }
            let cursor = deviceDigest(bytes)
            var reply = DeviceTaskReply(.followStatus)
            reply.nextCursor = cursor
            reply.changed = cursor != request.after
            if cursor != request.after { reply.plan = snapshot }
            try reply.validate(for: request)
            return try deviceCanonical(reply)
        }
    }
    private let file: URL
    private let resolve: Resolve
    private let now: @Sendable () -> Int64
    private var scanning = Set<UUID>()

    public init(directory: URL, resolve: @escaping Resolve) {
        self.init(directory: directory, now: { Int64(Date().timeIntervalSince1970) }, resolve: resolve)
    }

    init(directory: URL, now: @escaping @Sendable () -> Int64, resolve: @escaping Resolve) {
        self.file = directory.appendingPathComponent("daily-v1.json")
        self.resolve = resolve
        self.now = now
    }

    // Persist the operation and its plan in the same atomic replacement. The
    // ordinary task ledger reserves the shared operationID before this step.
    private func load() throws -> [Job] {
        do { return try JSONDecoder().decode([Job].self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return [] }
    }

    private func save(_ jobs: [Job]) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try deviceCanonical(jobs)
        guard data.count <= 16 * 1024 * 1024 else { throw DeviceHistorySyncError.tooLarge }
        try data.write(to: file, options: .atomic)
    }

    func recovered(_ peer: String, _ request: DeviceTaskRequest) throws -> DeviceTaskReceipt? {
        guard let id = request.operationID, let job = try load().first(where: {
            $0.matches(peer, request.projectID, request.grantID) && $0.operations.contains(id)
        }) else { return nil }
        return .init(operationID: id, state: .accepted, planID: job.plan.id)
    }

    func plans(_ peer: String, _ project: DeviceTaskProject) async throws -> [DeviceFollowPlan] {
        guard project.files else { throw DeviceHistorySyncError.notShared }
        let jobs = try load().filter { $0.matches(peer, project.projectID, project.grantID) }
        guard !jobs.isEmpty else { return [] }
        let directory = try DeviceWorkspaceDirectory(await resolve(peer, project.projectID, project.grantID))
        try await directory.validate()
        return try jobs.map { try $0.folderIsCurrent(in: directory) ? $0.plan : $0.controlsOnly }
    }

    func status(_ peer: String, _ request: DeviceTaskRequest,
                reauthorize: @Sendable () async throws -> Void) async throws -> Data {
        guard let job = try load().first(where: {
            $0.matches(peer, request.projectID, request.grantID) && $0.plan.id == request.planID
        }) else { throw DeviceHistorySyncError.notShared }
        let directory = try DeviceWorkspaceDirectory(await resolve(peer, job.project, job.grant))
        try await directory.validate()
        let readable = try job.folderIsCurrent(in: directory)
        let encoded = try job.statusReply(for: request, readable: readable)
        // Recheck the project after encoding, then the held root and original
        // child after the last suspension, including unchanged cursor replies.
        try await reauthorize()
        try await directory.validate()
        if try job.folderIsCurrent(in: directory) != readable {
            return try job.statusReply(for: request, readable: false)
        }
        return encoded
    }

    func apply(_ peer: String, _ request: DeviceTaskRequest) async throws -> DeviceTaskReceipt {
        guard let id = request.operationID, let project = request.projectID, let grant = request.grantID else {
            throw DeviceHistorySyncError.invalidResponse
        }
        if let kind = request.kind, let folder = request.folder, request.operation == .followStart {
            let directory = try DeviceWorkspaceDirectory(await resolve(peer, project, grant))
            try await directory.validate()
            let binding = try directory.followBinding(folder)
            try await directory.validate()
            var jobs = try load()
            guard jobs.count < 256 else { throw DeviceHistorySyncError.tooLarge }
            guard !jobs.contains(where: {
                $0.plan.id == id || ($0.matches(peer, project, grant) && $0.plan.state != .stopped &&
                $0.binding == binding && $0.plan.kind == kind && request.once != true && $0.plan.once != true)
            }) else { throw DeviceHistorySyncError.conflict }
            let plan = DeviceFollowPlan(planID: id, folder: folder, kind: kind, revision: 1, state: .active,
                                        nextAt: now(), once: request.once)
            jobs.append(Job(peer: peer, project: project, grant: grant, binding: binding, plan: plan, operations: [id]))
            try save(jobs)
            return .init(operationID: id, state: .accepted, planID: id)
        }
        guard request.operation == .followControl, let action = request.action else {
            throw DeviceHistorySyncError.invalidResponse
        }
        // Pause and stop need the existing project permission, not the child.
        // Load revision and all jobs only after the last await to avoid a stale save.
        let resumeDirectory: DeviceWorkspaceDirectory?
        if action == .resume {
            let directory = try DeviceWorkspaceDirectory(await resolve(peer, project, grant))
            try await directory.validate()
            resumeDirectory = directory
        } else { resumeDirectory = nil }
        var jobs = try load()
        guard let index = jobs.firstIndex(where: {
            $0.matches(peer, project, grant) && $0.plan.id == request.planID
        }) else { throw DeviceHistorySyncError.notShared }
        var plan = jobs[index].plan
        guard request.revision == plan.revision, plan.state != .stopped, plan.revision < Int(Int32.max),
              action == .stop || plan.once != true else { throw DeviceHistorySyncError.conflict }
        switch (action, plan.state) {
        case (.pause, .active): plan.state = .paused
        case (.resume, .paused):
            guard let resumeDirectory, try jobs[index].folderIsCurrent(in: resumeDirectory) else {
                throw DeviceHistorySyncError.conflict
            }
            plan.state = .active
        case (.stop, _): plan.state = .stopped
        default: throw DeviceHistorySyncError.conflict
        }
        plan.revision += 1
        plan.nextAt = plan.state == .active ? now() : nil
        jobs[index].plan = plan
        jobs[index].operations.append(id)
        try save(jobs)
        return .init(operationID: id, state: .accepted, planID: plan.id)
    }

    func runDue() async throws {
        let current = now()
        let due = try load().filter { $0.plan.state == .active && ($0.plan.nextAt ?? .max) <= current }
        for job in due {
            try Task.checkCancellation()
            guard scanning.insert(job.plan.id).inserted else { continue }
            defer { scanning.remove(job.plan.id) }
            try await check(job, at: current)
        }
    }

    private func check(_ job: Job, at time: Int64) async throws {
        var versions = job.versions
        let result: DeviceFollowCheck
        do {
            let directory = try DeviceWorkspaceDirectory(await resolve(job.peer, job.project, job.grant))
            try await directory.validate()
            let inputs = try await directory.followInputs(job.plan.folder, binding: job.binding)
            let scan = try DeviceFollowDraft.render(inputs, kind: job.plan.kind, previous: versions,
                                                     legacyDigest: job.digest, at: time)
            try await directory.validate()
            versions = scan.versions
            result = scan.check
        } catch is CancellationError { throw CancellationError() }
        catch DeviceHistorySyncError.notShared { return }
        catch { result = .init(at: time, outcome: .failed) }
        try Task.checkCancellation()
        // A pause/stop or a competing scan during any await invalidates this result.
        var jobs = try load()
        guard let i = jobs.firstIndex(where: { $0.plan.id == job.plan.id }),
              jobs[i].plan == job.plan else { return }
        var plan = job.plan
        plan.checks = Array((plan.checks + [result]).suffix(7))
        if plan.once == true { plan.state = .stopped; plan.nextAt = nil }
        else { plan.nextAt = time + 86400 }
        jobs[i].plan = plan
        if result.outcome != .failed {
            jobs[i].versions = versions
            jobs[i].digest = nil
        }
        try save(jobs)
    }
}
