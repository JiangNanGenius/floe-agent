import Foundation
import Citadel
import Crypto
import FloeCore
import FloePersistence
import NIOCore
import NIOPosix
import NIOSSH
import Testing
@testable import FloeSSH

@Suite("SSH connection lifecycle")
struct SSHConnectionServiceTests {
    @Test("At 400 ms RTT, a pre-authentication EOF retries once and dispatches the command once")
    func retriesEarlyEOF() async throws {
        try await withServer(disconnect: 1, simulatedRTT: .milliseconds(400)) { server in
            let service = try SSHConnectionService(hostStore: .init(database: .inMemory()))
            let session = try await service.connectTemporary(profile: server.profile,
                credentialResolver: { _ in Data("fixture-password".utf8) }, hostKeyDecision: { _ in false })
            do {
                let result = try await session.targetClient.executeCommand("fixture-command", maxResponseSize: 1024)
                #expect(String(decoding: result.readableBytesView, as: UTF8.self) == "fixture-result")
                #expect(server.counts == .init(sockets: 2, passwords: 1, commands: 1))
                await session.close()
            } catch {
                await session.close()
                throw error
            }
        }
    }

    @Test("A jump child retries without reconnecting its authenticated parent")
    func retainsAuthenticatedJump() async throws {
        try await withServer(allowJump: true) { server in
            let database = try DatabaseManager.inMemory()
            try await database.migrate()
            let service = SSHConnectionService(hostStore: .init(database: database))
            var target = server.profile
            target.jumpChain = [.init(address: target.address, port: target.port, user: target.user, auth: target.auth)]
            target.address = "target.fixture.invalid"
            target.port = 22
            let session = try await service.connectTemporary(profile: target,
                credentialResolver: { _ in Data("fixture-password".utf8) }, hostKeyDecision: { _ in true })
            #expect(session.isConnected)
            #expect(server.counts == .init(sockets: 1, passwords: 2, commands: 0, jumpChildren: 2))
            await session.close()
        }
    }

    @Test("Host key mismatches and denied trust never retry or submit a password")
    func hostKeyFailures() async throws {
        try await withServer { server in
            let database = try DatabaseManager.inMemory()
            try await database.migrate()
            let store = RemoteHostStore(database: database)
            let service = SSHConnectionService(hostStore: store)
            for policy in [HostKeyPolicy.pinned(fingerprintSHA256: "SHA256:other"), .trustOnFirstUse] {
                var profile = server.profile
                profile.hostKeyPolicy = policy
                do {
                    let session = try await service.connectTemporary(profile: profile,
                        credentialResolver: { _ in Data("fixture-password".utf8) }, hostKeyDecision: { _ in false })
                    await session.close()
                    Issue.record("An untrusted host must be refused")
                } catch let error as SSHConnectionError {
                    let category: SSHConnectionFailureCategory = policy == .trustOnFirstUse ? .hostKeyRejected : .hostKeyChanged
                    #expect(error.category == category)
                    #expect(error.stage == .hostKeyVerification)
                    #expect(error.attemptDetails?.attempts == 1)
                    #expect(error.attemptDetails?.authenticationStarted == false)
                    #expect(!error.retryable)
                }
            }
            #expect(server.counts == .init(sockets: 2, passwords: 0, commands: 0))
        }
    }

    @Test("Authentication failure records one attempt and never repeats the password")
    func rejectedAuthentication() async throws {
        try await withServer { server in
            let service = try SSHConnectionService(hostStore: .init(database: .inMemory()))
            do {
                let session = try await service.connectTemporary(profile: server.profile,
                    credentialResolver: { _ in Data("wrong-password".utf8) }, hostKeyDecision: { _ in false })
                await session.close()
                Issue.record("The fixture must reject this password")
            } catch let error as SSHConnectionError {
                #expect(error.category == .authenticationFailed)
                #expect(error.stage == .authentication)
                #expect(error.attemptDetails?.attempts == 1)
                #expect(error.attemptDetails?.authenticationStarted == true)
                #expect(!error.retryable)
            }
            #expect(server.counts == .init(sockets: 1, passwords: 1, commands: 0))
        }
    }

    @Test("First-use host approval pauses both the login and total network deadlines")
    func pausesForHostApproval() async throws {
        try await withServer { server in
            let attempt = SSHConnectionAttempt(remaining: .seconds(2), transportTimeout: .seconds(1), loginTimeout: .seconds(1))
            let decision = DelayedFixtureApproval(attempt: attempt)
            let settings = SSHClientSettings(host: server.profile.address, port: server.profile.port,
                authenticationMethod: { .passwordBased(username: "fixture", password: "fixture-password") },
                hostKeyValidator: .custom(decision))
            let started = ContinuousClock.now
            let client = try await SSHClient.connect(to: settings, through: nil, attempt: attempt)
            #expect(started.duration(to: .now) >= .seconds(2))
            #expect(attempt.snapshot.remaining > .zero)
            #expect(server.counts.passwords == 1)
            try await client.close()
        }
    }

    @Test("Cancellation wakes a stalled login and does not retry")
    func cancelledLogin() async throws {
        try await withServer(stall: true) { server in
            let service = try SSHConnectionService(hostStore: .init(database: .inMemory()))
            let connection = Task {
                try await service.connectTemporary(profile: server.profile,
                    credentialResolver: { _ in Data("fixture-password".utf8) }, hostKeyDecision: { _ in false })
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while server.counts.sockets == 0, .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(server.counts.sockets == 1)
            let cancelledAt = ContinuousClock.now
            connection.cancel()
            do {
                let session = try await connection.value
                await session.close()
                Issue.record("The cancelled login succeeded")
            } catch is CancellationError { }
            #expect(cancelledAt.duration(to: .now) < .seconds(2))
            #expect(server.counts == .init(sockets: 1, passwords: 0, commands: 0))
        }
    }

    private func withServer(disconnect: Int = 0, stall: Bool = false, simulatedRTT: TimeAmount? = nil, allowJump: Bool = false,
                            run: (ConnectionFixture) async throws -> Void) async throws {
        let state = FixtureState()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                let number = state.accept(channel)
                if number <= disconnect {
                    // Drop the first connection after actual TCP data arrives,
                    // while only the SSH identification string is in flight.
                    return channel.pipeline.addHandler(CloseOnFirstRead())
                }
                if stall { return channel.eventLoop.makeSucceededVoidFuture() }
                return channel.eventLoop.makeCompletedFuture {
                    if let simulatedRTT {
                        try channel.pipeline.syncOperations.addHandler(DelayInboundTraffic(delay: simulatedRTT))
                    }
                    try state.installSSH(on: channel, allowJump: allowJump)
                }
            }.bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(listener.localAddress?.port)
        let fingerprint = try #require(SSHHostKeyFingerprint.parse(openSSH: String(openSSHPublicKey: state.key.publicKey)))
        let profile = RemoteHostProfile(displayName: "SSH fixture", address: "127.0.0.1", port: port,
            user: "fixture", auth: .password(.init(keychainAccount: "fixture", synchronizable: false)),
            hostKeyPolicy: .pinned(fingerprintSHA256: fingerprint.fingerprintSHA256))
        do {
            try await run(.init(state: state, profile: profile))
            try await listener.close()
        } catch {
            try? await listener.close()
            state.close()
            throw error
        }
        state.close()
    }
}

private final class CloseOnFirstRead: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    func channelRead(context: ChannelHandlerContext, data: NIOAny) { context.close(promise: nil) }
}

private struct DelayedFixtureApproval: NIOSSHClientServerAuthenticationDelegate, Sendable {
    let attempt: SSHConnectionAttempt

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        guard attempt.beginHostKeyVerification(), attempt.pauseForHostKeyDecision() else {
            validationCompletePromise.fail(ChannelError.connectTimeout(.seconds(1)))
            return
        }
        let task = Task {
            do {
                try await Task.sleep(for: .milliseconds(2_100))
                guard attempt.resumeAfterHostKeyDecision(), attempt.finishHostKeyVerification() else {
                    throw CancellationError()
                }
                validationCompletePromise.succeed(())
            } catch { validationCompletePromise.fail(error) }
        }
        attempt.trackHostKeyValidation(task)
    }
}

/// Delays the client-to-server leg of the loopback fixture. TCP still carries
/// real NIO SSH traffic and each round trip incurs the configured latency.
private final class DelayInboundTraffic: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    let delay: TimeAmount

    init(delay: TimeAmount) { self.delay = delay }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let context = NIOLoopBound(context, eventLoop: context.eventLoop)
        let buffer = unwrapInboundIn(data)
        context.value.eventLoop.scheduleTask(in: delay) {
            guard context.value.channel.isActive else { return }
            context.value.fireChannelRead(self.wrapInboundOut(buffer))
            context.value.fireChannelReadComplete()
        }
    }

    func channelReadComplete(context: ChannelHandlerContext) {}
}

private struct ConnectionFixture {
    let state: FixtureState
    let profile: RemoteHostProfile
    var counts: FixtureState.Counts { state.counts }
}

private final class FixtureState: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
    struct Counts: Equatable {
        var sockets: Int = 0
        var passwords: Int = 0
        var commands: Int = 0
        var jumpChildren: Int = 0
    }

    let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
    private let lock = NSLock()
    private var children: [Channel] = []
    private var activity = Counts()
    var counts: Counts { lock.withLock { activity } }
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }

    func installSSH(on channel: Channel, allowJump: Bool) throws {
        let configuration = SSHServerConfiguration(hostKeys: [key], userAuthDelegate: self)
        try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(
            role: .server(configuration), allocator: channel.allocator, inboundChildChannelInitializer: { child, type in
                switch type {
                case .session:
                    return child.pipeline.addHandler(FixtureCommand(state: self))
                case .directTCPIP(let request) where allowJump && request.targetHost == "target.fixture.invalid" && request.targetPort == 22:
                    let number = self.lock.withLock {
                        self.activity.jumpChildren += 1
                        return self.activity.jumpChildren
                    }
                    return child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(FixtureTunnelCodec())
                        if number == 1 {
                            try child.pipeline.syncOperations.addHandler(CloseOnFirstRead())
                        } else {
                            try self.installSSH(on: child, allowJump: false)
                        }
                    }
                default:
                    return child.eventLoop.makeFailedFuture(ChannelError.operationUnsupported)
                }
            }))
    }

    func accept(_ channel: Channel) -> Int {
        lock.withLock {
            children.append(channel)
            activity.sockets += 1
            return activity.sockets
        }
    }

    func close() {
        let channels = lock.withLock {
            let channels = children
            children.removeAll()
            return channels
        }
        for channel in channels { channel.close(promise: nil) }
    }

    func requestReceived(request: NIOSSHUserAuthenticationRequest,
                         responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        guard case .password(let offered) = request.request else { responsePromise.succeed(.failure); return }
        lock.withLock { activity.passwords += 1 }
        responsePromise.succeed(offered.password == "fixture-password" ? .success : .failure)
    }

    func recordCommand() { lock.withLock { activity.commands += 1 } }
}

private final class FixtureTunnelCodec: ChannelDuplexHandler, Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .byteBuffer(let bytes) = unwrapInboundIn(data).data else { return }
        context.fireChannelRead(wrapInboundOut(bytes))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let packet = SSHChannelData(type: .channel, data: .byteBuffer(unwrapOutboundIn(data)))
        context.write(wrapOutboundOut(packet), promise: promise)
    }
}

private final class FixtureCommand: ChannelInboundHandler, Sendable {
    typealias InboundIn = SSHChannelData
    private let state: FixtureState

    init(state: FixtureState) { self.state = state }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let request = event as? SSHChannelRequestEvent.ExecRequest else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        state.recordCommand()
        if request.wantReply { context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
        let data = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: "fixture-result")))
        context.writeAndFlush(NIOAny(data), promise: nil)
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: 0), promise: nil)
        context.close(promise: nil)
    }
}
