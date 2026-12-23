// SPDX-License-Identifier: MPL-2.0
import Darwin
import Foundation
import Testing
import FloeDeviceLink
@testable import FloeDeviceSync

private enum LabError: Error { case invalidPipe, timeout, invalidHost, missingReceipt, mismatch, noResult }

private func exchangeTicket(_ dir: String, code: String) throws -> DeviceHistoryPairingTicket {
    let folder = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard folder >= 0 else { throw LabError.invalidPipe }
    defer { close(folder) }
    var s = stat()
    guard fstat(folder, &s) == 0, s.st_uid == getuid(), s.st_mode & 0o777 == 0o700 else { throw LabError.invalidPipe }
    let deadline = ContinuousClock.now + .seconds(90)
    func fifo(_ name: String, _ mode: Int32) throws -> Int32 {
        guard fstatat(folder, name, &s, AT_SYMLINK_NOFOLLOW) == 0, s.st_uid == getuid(),
              s.st_mode & S_IFMT == S_IFIFO, s.st_mode & 0o777 == 0o600 else { throw LabError.invalidPipe }
        let initial = s
        while ContinuousClock.now < deadline {
            let fd = openat(folder, name, mode | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0, errno == ENXIO { usleep(25000); continue }
            guard fd >= 0 else { throw LabError.invalidPipe }
            guard fstat(fd, &s) == 0, s.st_ino == initial.st_ino, s.st_dev == initial.st_dev,
                  s.st_mode == initial.st_mode, s.st_uid == getuid() else { close(fd); throw LabError.invalidPipe }
            return fd
        }
        throw LabError.timeout
    }
    let input = try fifo("host-out", O_RDONLY)
    defer { close(input) }
    let output = try fifo("client-out", O_WRONLY)
    let sent = Data((code + "\n").utf8)
    let ok = fcntl(output, F_SETNOSIGPIPE, 1) != -1 && sent.withUnsafeBytes {
        write(output, $0.baseAddress, $0.count) == $0.count
    }
    close(output)
    guard ok else { throw LabError.invalidPipe }
    var bytes = Data()
    var block = [UInt8](repeating: 0, count: 4096)
    while bytes.count <= 8192, ContinuousClock.now < deadline {
        let n = read(input, &block, block.count)
        if n <= 0 { usleep(25000); continue }
        bytes.append(contentsOf: block.prefix(n))
        if bytes.last == 10 {
            guard let ticket = try? DeviceHistoryPairingTicket(code: String(decoding: bytes, as: UTF8.self)),
                  ticket.address.relayURL == nil, !ticket.address.directAddresses.isEmpty,
                  ticket.address.directAddresses.allSatisfy({ $0.hasPrefix("127.0.0.1:") || $0.hasPrefix("[::1]:") })
            else { throw LabError.invalidHost }
            return ticket
        }
    }
    throw LabError.timeout
}

extension DeviceNetworkV2Tests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLOE_V2_LAB"] != nil), .timeLimit(.minutes(5)))
    func interop() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["FLOE_V2_LAB"], directory.hasPrefix("/") else { throw LabError.invalidPipe }
        let endpoint = try await FloeDeviceLink.bind(identity: .generate(), trustedEndpointIDs: [],
                                                       relay: .disabled, bindAddress: "127.0.0.1:0")
        let service = DeviceHistorySync(link: endpoint, shares: [:], source: .init(list: { _ in [] }, export: { _ in Data() }))
        do {
            let address = endpoint.address()
            let own = FloeDeviceLinkAddress(endpointID: address.endpointID,
                                          directAddresses: ["127.0.0.1:\(try #require(endpoint.listeningPort))"])
            let ticket = try exchangeTicket(directory, code: DeviceHistoryPairingTicket(address: own).code())
            try await service.replaceShares([ticket.id: []])
            await service.start()
            let host = ticket.address
            @Sendable func connect() async throws -> DeviceNetworkChannel {
                try await deviceDeadline(.seconds(6)) { try await service.openDeviceChannel(to: host) }
            }
            let channel = try await connect()
            let projects = try await channel.task(.directory).projects ?? []
            guard projects.count == 1, let project = projects.first else { throw LabError.invalidHost }
            if env["FLOE_V2_FOLLOW"] == "1" {
                guard project.files, project.followVersion == 1 else { throw LabError.invalidHost }
                let reverse = env["FLOE_V2_NOTES_FIRST"] == "1"
                let id = UUID()
                let create = DeviceTaskRequest.followStart(project: project, operationID: id,
                                                          folder: reverse ? "notes" : ".", kind: .quote)
                _ = try await channel.task(create)
                channel.close()
                let recovered = try await connect()
                defer { recovered.close() }
                try await Self.followExchange(recovered, project: project, id: id, create: create, reverse: reverse,
                                              revoke: env["FLOE_V2_REVOKE"] == "1" ? directory : nil)
                await service.stop()
                return
            }
            print("V2 directory=1")
            let id = UUID()
            let create = DeviceTaskRequest.create(project: project, operationID: id,
                text: env["FLOE_V2_PROMPT"] ?? "Calculate 6 times 7 and return the result.")
            // Deliberately discard the decoded create reply. This simulates
            // client receipt loss, not a packet drop on the network.
            _ = try await channel.task(create)
            channel.close()
            let recovered = try await connect()
            defer { recovered.close() }
            let query = DeviceTaskRequest.receipt(project: project, operationID: id)
            var receipt = try await recovered.task(query).receipt
            for _ in 0..<40 where receipt?.state == .pending {
                try await Task.sleep(for: .milliseconds(250))
                receipt = try await recovered.task(query).receipt
            }
            guard let receipt, receipt.state == .accepted, let conversation = receipt.conversationID,
                  try await recovered.task(create).receipt?.conversationID == conversation else { throw LabError.missingReceipt }
            print("V2 recovered=true duplicateSame=true")
            var cursor: String?
            var controls = Set<String>()
            var final: UUID?
            for _ in 0..<240 {
                let state = try await recovered.task(.progress(project: project, conversationID: conversation, after: cursor))
                cursor = state.nextCursor
                if let detail = state.detail {
                    if let end = detail.lastTerminal, end.confirmed {
                        guard end.outcome == .completed else { throw LabError.noResult }
                        final = end.runID
                        break
                    }
                    var command: DeviceRemoteControlRequest?
                    if let q = detail.pendingQuestion, let item = q.currentQuestion, !q.isCredentialQuestion,
                       controls.insert(q.cardIdentity).inserted {
                        let answer = item.options.first.map { DeviceRemoteQuestionAnswer(selectedOptionIDs: [$0.id]) }
                            ?? .init(freeText: "Report")
                        command = .answerQuestion(operationID: UUID(), target: q.target(for: item), answer: answer)
                    } else if let a = detail.pendingApproval, controls.insert(a.callID).inserted {
                        command = .resolveApproval(operationID: UUID(), conversationID: conversation,
                                                   runID: a.runID, callID: a.callID, decision: .deny)
                    } else if let run = detail.run, run.isActive, env["FLOE_V2_STEER"] == "1",
                              controls.insert("guide").inserted {
                        command = .steer(operationID: UUID(), conversationID: conversation, runID: run.runID,
                                         text: "Return only the result.")
                    }
                    if let command {
                        guard try await recovered.task(.control(project: project, command: command)).receipt?.state == .accepted
                        else { throw LabError.missingReceipt }
                        print("V2 control received")
                    }
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            guard let run = final else { throw LabError.noResult }
            let bytes = try await recovered.verifiedResult(project: project, conversationID: conversation, runID: run)
            guard !bytes.isEmpty else { throw LabError.noResult }
            print("V2 verifiedBytes=\(bytes.count) digest=\(deviceDigest(bytes)) controls=\(controls.count)")
            if env["FLOE_V2_REVOKE"] == "1" {
                let signal = URL(filePath: directory).appendingPathComponent("result-verified")
                try Data("ready".utf8).write(to: signal, options: .withoutOverwriting)
                var denied = false
                for _ in 0..<120 {
                    do { _ = try await recovered.task(query) }
                    catch DeviceHistorySyncError.notShared { denied = true; break }
                    try await Task.sleep(for: .milliseconds(500))
                }
                guard denied else { throw LabError.mismatch }
                await #expect(throws: DeviceHistorySyncError.notShared) {
                    try await recovered.task(.result(project: project, conversationID: conversation, runID: run))
                }
                print("V2 revoked=true")
            }
        } catch {
            await service.stop()
            throw error
        }
        await service.stop()
    }
}

extension DeviceNetworkV2Tests {
    static func followExchange(_ channel: DeviceNetworkChannel, project: DeviceTaskProject, id: UUID,
                               create: DeviceTaskRequest, reverse: Bool, revoke: String?) async throws {
        let query = DeviceTaskRequest.receipt(project: project, operationID: id)
        var receipt = try await channel.task(query).receipt
        for _ in 0..<40 where receipt?.state == .pending {
            try await Task.sleep(for: .milliseconds(250))
            receipt = try await channel.task(query).receipt
        }
        guard receipt?.state == .accepted, receipt?.planID == id,
              try await channel.task(create).receipt?.planID == id else { throw LabError.missingReceipt }
        print("C1 recovered=true replay=true")
        func read(_ planID: UUID, state: DeviceFollowPlan.State, count: Int) async throws -> DeviceFollowPlan {
            for _ in 0..<120 {
                let status = try await channel.task(.followStatus(project: project, planID: planID))
                if let plan = status.plan, plan.state == state, plan.checks.count >= count {
                    return plan
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw LabError.noResult
        }
        var plan = try await read(id, state: .active, count: 1)
        guard plan.once != true, plan.kind == .quote, plan.folder == create.folder, plan.checks.count == 1,
              let draft = plan.checks.first?.draft, draft.contains("支架"), draft.contains("42") else { throw LabError.mismatch }
        let status = try await channel.task(.followStatus(project: project, planID: id))
        guard try await channel.task(.followStatus(project: project, planID: id, after: status.nextCursor)).changed == false
        else { throw LabError.mismatch }
        print("C1 draft=true subtotal=true cursor=true")
        for (action, state) in [(DeviceFollowAction.pause, DeviceFollowPlan.State.paused), (.resume, .active), (.stop, .stopped)] {
            let revision = plan.revision
            let operation = UUID()
            let command = DeviceTaskRequest.followControl(project: project, operationID: operation,
                                                           planID: id, action: action, revision: revision)
            guard try await channel.task(command).receipt?.planID == id,
                  try await channel.task(.receipt(project: project, operationID: operation)).receipt?.planID == id
            else { throw LabError.missingReceipt }
            plan = try await read(id, state: state, count: action == .pause ? 1 : 2)
            guard plan.revision == revision + 1, plan.checks.filter({ $0.outcome == .draft }).count == 1,
                  action == .pause || plan.checks.last?.outcome == .unchanged else { throw LabError.mismatch }
        }
        print("C1 paused=true resumed=true unchanged=true stopped=true")
        let once = UUID()
        let start = DeviceTaskRequest.followStart(project: project, operationID: once,
                                                  folder: reverse ? "." : "notes", kind: .brief, once: true)
        guard try await channel.task(start).receipt?.planID == once else { throw LabError.missingReceipt }
        let brief = try await read(once, state: .stopped, count: 1)
        guard brief.kind == .brief, brief.once == true, brief.folder == start.folder, brief.checks.count == 1,
              let body = brief.checks.first?.draft, reverse || body.contains("交期周五") else { throw LabError.mismatch }
        print("C1 once=true brief=true")
        if let revoke {
            try Data("ready".utf8).write(to: URL(filePath: revoke).appendingPathComponent("result-verified"),
                                         options: .withoutOverwriting)
            var denied = false
            for _ in 0..<120 {
                do { _ = try await channel.task(query) }
                catch DeviceHistorySyncError.notShared { denied = true; break }
                try await Task.sleep(for: .milliseconds(500))
            }
            guard denied else { throw LabError.mismatch }
            for target in [id, once] {
                do {
                    _ = try await channel.task(.followStatus(project: project, planID: target))
                    throw LabError.mismatch
                } catch DeviceHistorySyncError.notShared {}
            }
            print("C1 revoked=true")
        }
    }
}
