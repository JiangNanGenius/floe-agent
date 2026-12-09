import Foundation
import NIO
import NIOSSH

/// A single TCP or jump-channel open followed by SSH login. The caller owns
/// retry policy and supplies the unused budget for the current hop.
public final class SSHConnectionAttempt: @unchecked Sendable {
    public enum Phase: Sendable { case transport, handshake, hostKey, authentication }

    public struct Snapshot: Sendable {
        public var phase: Phase = .transport
        public var authenticationStarted = false
        public var waitingForHostKeyDecision = false
        public var remaining: Duration
    }

    private let lock = NSLock()
    private let loginTimeout: Duration
    private var progress: Snapshot
    private var stageRemaining: Duration
    private var runningSince: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?
    private var timerID = 0
    private var channels: [ObjectIdentifier: Channel] = [:]
    private var winner: ObjectIdentifier?
    private var completion: EventLoopPromise<SSHClientSession>?
    private var cancelled = false
    private var authenticated = false
    private var validation: Task<Void, Never>?

    public init(remaining: Duration, transportTimeout: Duration, loginTimeout: Duration) {
        progress = Snapshot(remaining: remaining)
        stageRemaining = transportTimeout
        self.loginTimeout = loginTimeout
    }

    public var snapshot: Snapshot { lock.withLock { progress } }

    fileprivate func begin(_ completion: EventLoopPromise<SSHClientSession>) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            self.completion = completion
            armTimer()
            return true
        }
    }

    fileprivate func register(_ channel: Channel) -> EventLoopFuture<Void> {
        let accepted = lock.withLock {
            guard completion != nil else { return false }
            channels[ObjectIdentifier(channel)] = channel
            return true
        }
        return accepted ? channel.eventLoop.makeSucceededVoidFuture() : channel.eventLoop.makeFailedFuture(CancellationError())
    }

    fileprivate func beginHandshake(on channel: Channel) -> Bool {
        lock.withLock {
            guard completion != nil, timeLeft > .zero else { return false }
            chargeTime()
            winner = ObjectIdentifier(channel)
            progress.phase = .handshake
            stageRemaining = loginTimeout
            armTimer()
            return true
        }
    }

    public func beginHostKeyVerification() -> Bool {
        lock.withLock {
            if authenticated { return true } // A later rekey still uses the same validator.
            guard completion != nil, timeLeft > .zero else { return false }
            progress.phase = .hostKey
            return true
        }
    }

    public func finishHostKeyVerification() -> Bool {
        lock.withLock {
            if authenticated { return true }
            guard completion != nil, timeLeft > .zero else { return false }
            progress.phase = .handshake
            return true
        }
    }

    public func trackHostKeyValidation(_ task: Task<Void, Never>) {
        let accepted = lock.withLock {
            if authenticated { return true }
            guard completion != nil else { return false }
            validation = task
            return true
        }
        if !accepted { task.cancel() }
    }

    public func pauseForHostKeyDecision() -> Bool {
        lock.withLock {
            if authenticated { return true }
            guard completion != nil, timeLeft > .zero else { return false }
            chargeTime()
            invalidateTimer()
            progress.waitingForHostKeyDecision = true
            return true
        }
    }

    public func resumeAfterHostKeyDecision() -> Bool {
        lock.withLock {
            if authenticated { return true }
            guard completion != nil, progress.waitingForHostKeyDecision else { return false }
            progress.waitingForHostKeyDecision = false
            armTimer()
            return true
        }
    }

    public func beginAuthentication() -> Bool {
        lock.withLock {
            guard completion != nil, timeLeft > .zero else { return false }
            // Fence retries before passing control to the credential delegate.
            progress.phase = .authentication
            progress.authenticationStarted = true
            return true
        }
    }

    private var timeLeft: Duration {
        min(progress.remaining, stageRemaining) - (runningSince?.duration(to: .now) ?? .zero)
    }

    private func chargeTime() {
        if let runningSince {
            let elapsed = runningSince.duration(to: .now)
            progress.remaining = max(.zero, progress.remaining - elapsed)
            stageRemaining = max(.zero, stageRemaining - elapsed)
            self.runningSince = nil
        }
    }

    private func invalidateTimer() {
        timerID += 1
        timer?.cancel()
        timer = nil
    }

    private func armTimer() {
        invalidateTimer()
        let id = timerID
        let began = ContinuousClock.now
        runningSince = began
        let deadline = began.advanced(by: min(progress.remaining, stageRemaining))
        timer = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) }
            catch { return }
            self?.finish(.failure(ChannelError.connectTimeout(.zero)), timerID: id)
        }
    }

    fileprivate func cancel() {
        lock.withLock { cancelled = true }
        finish(.failure(CancellationError()))
    }

    fileprivate func finish(_ outcome: Result<SSHClientSession, Error>, timerID: Int? = nil) {
        let action = lock.withLock { () -> (EventLoopPromise<SSHClientSession>, Result<SSHClientSession, Error>, [Channel], Task<Void, Never>?)? in
            guard let completion, timerID == nil || timerID == self.timerID else { return nil }
            self.completion = nil
            chargeTime()
            invalidateTimer()
            let result: Result<SSHClientSession, Error>
            if cancelled {
                result = .failure(CancellationError())
            } else if case .success = outcome, timeLeft <= .zero {
                result = .failure(ChannelError.connectTimeout(.zero))
            } else {
                result = outcome
            }
            if case .success = result { authenticated = true }
            let discard = channels.filter { !authenticated || $0.key != winner }.map(\.value)
            channels.removeAll()
            let validation = self.validation
            self.validation = nil
            return (completion, result, discard, authenticated ? nil : validation)
        }
        guard let (completion, result, discard, validation) = action else { return }
        validation?.cancel()
        for channel in discard { channel.close(promise: nil) }
        completion.completeWith(result)
    }
}

/// An authenticated parent's event-loop-bound channel opener. This crosses
/// task boundaries without transferring ownership of the mutable SSHClient.
public struct SSHJumpTransport: Sendable {
    fileprivate let eventLoop: EventLoop
    fileprivate let sshHandler: NIOLoopBoundBox<NIOSSHHandler>
}

extension SSHClient {
    public var jumpTransport: SSHJumpTransport {
        SSHJumpTransport(eventLoop: eventLoop, sshHandler: session.sshHandler)
    }

    /// Request child/parent closes in ownership order without waiting for a
    /// remote jump server to acknowledge a child close before its parent closes.
    public func closeAfterConnectionFailure() {
        session.channel.close(promise: nil)
    }

    /// Opens and authenticates exactly one connection, using the existing
    /// Citadel pipeline. A timed-out jump child never owns its parent.
    public static func connect(
        to settings: SSHClientSettings, through parent: SSHJumpTransport?, attempt: SSHConnectionAttempt
    ) async throws -> SSHClient {
        let originator = try SocketAddress(ipAddress: "fe80::1", port: 22)
        let eventLoop = parent?.eventLoop ?? settings.group.any()
        let completion = eventLoop.makePromise(of: SSHClientSession.self)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard attempt.begin(completion) else { throw CancellationError() }
            let prepare: @Sendable (Channel) -> EventLoopFuture<Void> = { channel in
                attempt.register(channel).flatMap { channel.setOption(ChannelOptions.autoRead, value: false) }
            }
            let opened: EventLoopFuture<Channel>
            if let parent {
                // Literal originator per the existing jump API. Only the
                // explicitly requested host/port receives a forwarded socket.
                opened = Self.directTCPIPChannelFuture(eventLoop: eventLoop, sshHandler: parent.sshHandler,
                    using: .init(targetHost: settings.host,
                    targetPort: settings.port, originatorAddress: originator), initialize: prepare)
            } else {
                opened = ClientBootstrap(group: eventLoop)
                    .channelInitializer(prepare)
                    .connectTimeout(settings.connectTimeout)
                    .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
                    .connect(host: settings.host, port: settings.port)
            }

            opened.flatMap { channel -> EventLoopFuture<SSHClientSession> in
                guard attempt.beginHandshake(on: channel) else {
                    channel.close(promise: nil)
                    return channel.eventLoop.makeFailedFuture(ChannelError.connectTimeout(.zero))
                }
                // NIOSSH consumes channelInactive itself. Watch the channel's
                // close future so EOF does not wait for the login timer.
                channel.closeFuture.whenComplete { _ in attempt.finish(.failure(ChannelError.eof)) }
                let handshake = ClientHandshakeHandler(eventLoop: channel.eventLoop, loginTimeout: nil)
                let inbound = SSHClientInboundChannelHandler()
                return SSHClientSession.addHandlers(on: channel, inboundChannelHandler: inbound,
                    settings: settings, handshake: handshake).flatMap {
                        channel.setOption(ChannelOptions.autoRead, value: true)
                    }.flatMap {
                        // SSH child channels do not trigger a read when the
                        // auto-read option is enabled on an active channel.
                        channel.read()
                        return handshake.authenticated
                    }.flatMap {
                        channel.pipeline.handler(type: NIOSSHHandler.self)
                    }.map { handler in
                        SSHClientSession(channel: channel, inboundChannelHandler: inbound, sshHandler: handler)
                    }
            }.whenComplete { attempt.finish($0) }

            let session = try await completion.futureResult.get()
            if Task.isCancelled {
                session.channel.close(promise: nil)
                throw CancellationError()
            }
            return SSHClient(session: session, authenticationMethod: settings.authenticationMethod(),
                hostKeyValidator: settings.hostKeyValidator, algorithms: settings.algorithms,
                protocolOptions: settings.protocolOptions)
        } onCancel: {
            attempt.cancel()
        }
    }
}
