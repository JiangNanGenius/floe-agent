import Foundation
import Citadel
import Crypto
import FloeCore
import FloePersistence
import NIOCore
import NIOPosix
import NIOSSH

public struct HostKeyChallenge: Sendable, Hashable, Identifiable {
    public var hostID: UUID
    public var address: String
    public var port: Int
    public var keyType: String
    public var fingerprintSHA256: String

    public init(hostID: UUID, address: String, port: Int, keyType: String, fingerprintSHA256: String) {
        self.hostID = hostID
        self.address = address
        self.port = port
        self.keyType = keyType
        self.fingerprintSHA256 = fingerprintSHA256
    }

    public var id: String { "\(address):\(port):\(keyType):\(fingerprintSHA256)" }
}

public enum SSHConnectionFailureCategory: String, Codable, Sendable, Hashable {
    case configurationMissing
    case credentialMissing
    case authenticationFailed
    case hostKeyRejected
    case hostKeyChanged
    case networkUnreachable
    case connectionRefused
    case timedOut
    case protocolIncompatible
    case transportFailed
}

public enum SSHConnectionFailureStage: String, Codable, Sendable, Hashable {
    case configuration
    case credentialResolution
    case hostKeyVerification
    case transport
    case authentication
    case protocolHandshake
}

public struct SSHConnectionAttemptDetails: Sendable, Hashable {
    public let stage: SSHConnectionFailureStage
    public let attempts: Int
    public let target: String
    public let authenticationStarted: Bool
    public let retryable: Bool
}

public enum SSHConnectionError: Error, Sendable, LocalizedError, Hashable {
    case sshNotConfigured
    case hostKeyRejected(HostKeyChallenge)
    case hostKeyChanged(expected: String, received: String)
    case invalidCredential
    case invalidHostKey
    case unsupportedKeyType(SSHAuthMethod.SSHKeyType)
    case authenticationFailed(user: String, address: String)
    case connectionRefused(address: String, port: Int)
    case hostNotFound(address: String)
    case timedOut(address: String, port: Int)
    case networkUnreachable(address: String)
    case protocolNegotiationFailed
    case transport(String)
    indirect case attemptFailed(cause: SSHConnectionError, details: SSHConnectionAttemptDetails)

    public var errorDescription: String? {
        switch self {
        case .sshNotConfigured: "This device does not have an SSH connection configured."
        case .hostKeyRejected: "The SSH host key was not trusted."
        case .hostKeyChanged(let expected, let received):
            "SSH host key changed. Expected \(expected), received \(received)."
        case .invalidCredential: "The SSH credential is missing or malformed."
        case .invalidHostKey: "The SSH server returned a malformed host key."
        case .unsupportedKeyType(let type): "Unsupported SSH private key type: \(type.rawValue)."
        case .authenticationFailed(let user, let address):
            "SSH authentication was rejected for \(user)@\(address). Check the saved password/key and whether that login is allowed."
        case .connectionRefused(let address, let port):
            "SSH connection to \(address):\(port) was refused. Confirm that sshd is listening and the firewall allows this port."
        case .hostNotFound(let address): "SSH host name could not be resolved: \(address)."
        case .timedOut(let address, let port):
            "SSH connection to \(address):\(port) timed out. Check reachability, VPN, firewall, and the configured port."
        case .networkUnreachable(let address):
            "SSH host \(address) is unreachable from this device. Check the route, VPN, and address."
        case .protocolNegotiationFailed:
            "The server and this client could not negotiate a supported SSH protocol or key."
        case .transport(let detail): "SSH transport failed: \(detail)"
        case .attemptFailed(let cause, _): cause.errorDescription
        }
    }

    public var category: SSHConnectionFailureCategory {
        switch self {
        case .sshNotConfigured: .configurationMissing
        case .invalidCredential: .credentialMissing
        case .authenticationFailed: .authenticationFailed
        case .hostKeyRejected: .hostKeyRejected
        case .hostKeyChanged: .hostKeyChanged
        case .connectionRefused: .connectionRefused
        case .hostNotFound, .networkUnreachable: .networkUnreachable
        case .timedOut: .timedOut
        case .invalidHostKey, .unsupportedKeyType, .protocolNegotiationFailed: .protocolIncompatible
        case .transport: .transportFailed
        case .attemptFailed(let cause, _): cause.category
        }
    }

    public var stage: SSHConnectionFailureStage {
        switch self {
        case .sshNotConfigured: .configuration
        case .invalidCredential, .unsupportedKeyType: .credentialResolution
        case .authenticationFailed: .authentication
        case .hostKeyRejected, .hostKeyChanged, .invalidHostKey: .hostKeyVerification
        case .connectionRefused, .hostNotFound, .timedOut, .networkUnreachable: .transport
        case .transport, .protocolNegotiationFailed: .protocolHandshake
        case .attemptFailed(_, let details): details.stage
        }
    }

    public var retryable: Bool {
        switch self {
        case .connectionRefused, .hostNotFound, .timedOut, .networkUnreachable, .transport:
            true
        case .sshNotConfigured, .hostKeyRejected, .hostKeyChanged, .invalidCredential,
             .invalidHostKey, .unsupportedKeyType, .authenticationFailed, .protocolNegotiationFailed:
            false
        case .attemptFailed(_, let details): details.retryable
        }
    }

    public var target: String? {
        switch self {
        case .authenticationFailed(_, let address), .networkUnreachable(let address),
             .hostNotFound(let address):
            address
        case .connectionRefused(let address, let port), .timedOut(let address, let port):
            "\(address):\(port)"
        case .hostKeyRejected(let challenge):
            "\(challenge.address):\(challenge.port)"
        case .attemptFailed(_, let details): details.target
        default:
            nil
        }
    }

    public var attemptDetails: SSHConnectionAttemptDetails? {
        if case .attemptFailed(_, let details) = self { return details }
        return nil
    }

    public var cause: SSHConnectionError {
        if case .attemptFailed(let cause, _) = self { return cause.cause }
        return self
    }

    /// Machine-readable, secret-free failure supplied to agent tools.
    public var toolSummary: String {
        var payload: [String: Any] = [
            "status": "connectionFailed",
            "category": category.rawValue,
            "stage": stage.rawValue,
            "retryable": retryable,
            "target": target ?? NSNull(),
            "reason": errorDescription ?? "SSH connection failed"
        ]
        if let attemptDetails {
            payload["attempts"] = attemptDetails.attempts
            payload["authenticationStarted"] = attemptDetails.authenticationStarted
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return errorDescription ?? "SSH connection failed"
        }
        return String(decoding: data, as: UTF8.self)
    }
}

public typealias SSHCredentialResolver = @Sendable (SecretReference) async throws -> Data
public typealias HostKeyDecisionHandler = @Sendable (HostKeyChallenge) async -> Bool

public protocol SSHConnectionServiceProtocol: Sendable {
    func connect(
        profile: RemoteHostProfile,
        credentialResolver: @escaping SSHCredentialResolver,
        hostKeyDecision: @escaping HostKeyDecisionHandler
    ) async throws -> SSHSessionHandle
}

public final class SSHConnectionService: SSHConnectionServiceProtocol, @unchecked Sendable {
    private let hostStore: RemoteHostStore

    public init(hostStore: RemoteHostStore) {
        self.hostStore = hostStore
    }

    public func connect(
        profile: RemoteHostProfile,
        credentialResolver: @escaping SSHCredentialResolver,
        hostKeyDecision: @escaping HostKeyDecisionHandler
    ) async throws -> SSHSessionHandle {
        do {
            return try await connectUnnormalized(
                profile: profile,
                credentialResolver: credentialResolver,
                hostKeyDecision: hostKeyDecision
            )
        } catch is CancellationError { throw CancellationError() }
        catch FloeError.cancelled { throw FloeError.cancelled }
        catch { throw Self.normalizedConnectionError(error, profile: profile) }
    }

    /// A temporary Toolbox machine does not create a saved host or remember new host keys.
    public func connectTemporary(
        profile: RemoteHostProfile,
        credentialResolver: @escaping SSHCredentialResolver,
        hostKeyDecision: @escaping HostKeyDecisionHandler
    ) async throws -> SSHSessionHandle {
        do {
            return try await connectUnnormalized(profile: profile, credentialResolver: credentialResolver,
                hostKeyDecision: hostKeyDecision, shouldPersist: false)
        } catch is CancellationError { throw CancellationError() }
        catch FloeError.cancelled { throw FloeError.cancelled }
        catch { throw Self.normalizedConnectionError(error, profile: profile) }
    }

    private func connectUnnormalized(
        profile: RemoteHostProfile,
        credentialResolver: @escaping SSHCredentialResolver,
        hostKeyDecision: @escaping HostKeyDecisionHandler,
        shouldPersist: Bool = true
    ) async throws -> SSHSessionHandle {
        try profile.validate()
        guard profile.auth != .none else { throw SSHConnectionError.sshNotConfigured }
        if shouldPersist { try await persist(profile) }

        var clients: [SSHClient] = []
        let hops = profile.jumpChain.map {
            (address: $0.address, port: $0.port, user: $0.user, auth: $0.auth, policy: HostKeyPolicy.trustOnFirstUse)
        } + [(address: profile.address, port: profile.port, user: profile.user, auth: profile.auth, policy: profile.hostKeyPolicy)]
        do {
            for hop in hops {
                try Task.checkCancellation()
                let authentication: AuthenticationFactory
                do {
                    authentication = try await Self.authenticationFactory(user: hop.user, auth: hop.auth,
                        credentialResolver: credentialResolver)
                } catch is CancellationError { throw CancellationError() }
                catch FloeError.cancelled { throw FloeError.cancelled }
                catch let error as SSHConnectionError { throw error }
                catch { throw SSHConnectionError.invalidCredential }
                let client = try await connectHop(address: hop.address, port: hop.port, user: hop.user,
                    parent: clients.last?.jumpTransport) { attempt in
                    let validator = PersistentHostKeyValidator(hostID: profile.id, address: hop.address,
                        port: hop.port, policy: hop.policy, hostStore: hostStore, decision: hostKeyDecision,
                        rememberHostKey: shouldPersist, attempt: attempt)
                    return SSHClientSettings(host: hop.address, port: hop.port, authenticationMethod: {
                        .custom(TrackedAuthentication(method: authentication.make(), attempt: attempt))
                    }, hostKeyValidator: .custom(validator))
                }
                clients.append(client)
            }
            try Task.checkCancellation()
            return SSHSessionHandle(clients: clients)
        } catch {
            for client in clients.reversed() { client.closeAfterConnectionFailure() }
            throw error
        }
    }

    private func connectHop(
        address: String, port: Int, user: String, parent: SSHJumpTransport?,
        settings: (SSHConnectionAttempt) -> SSHClientSettings
    ) async throws -> SSHClient {
        var remaining = Duration.seconds(60)
        let backoff = Duration.milliseconds(500)
        var number = 1
        while true {
            try Task.checkCancellation()
            let attempt = SSHConnectionAttempt(remaining: remaining, transportTimeout: .seconds(30), loginTimeout: .seconds(30))
            do {
                return try await SSHClient.connect(to: settings(attempt), through: parent, attempt: attempt)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                let state = attempt.snapshot
                let cause = Self.normalizedConnectionError(error, address: address, port: port, user: user)
                let stage: SSHConnectionFailureStage
                switch state.phase {
                case .transport: stage = .transport
                case .handshake: stage = .protocolHandshake
                case .hostKey: stage = .hostKeyVerification
                case .authentication: stage = .authentication
                }
                let retryable = !state.authenticationStarted && !state.waitingForHostKeyDecision && Self.isTransient(error)
                let details = SSHConnectionAttemptDetails(stage: stage, attempts: number, target: "\(address):\(port)",
                    authenticationStarted: state.authenticationStarted, retryable: retryable)
                let failure = SSHConnectionError.attemptFailed(cause: cause, details: details)
                guard number == 1, retryable, state.remaining > backoff else { throw failure }
                let began = ContinuousClock.now
                try await Task.sleep(for: backoff)
                remaining = state.remaining - began.duration(to: .now)
                guard remaining > .zero else { throw failure }
                number += 1
            }
        }
    }

    /// Converts NIO/Citadel transport errors into stable reasons suitable for
    /// tool output. The classifier never includes credential bytes.
    static func normalizedConnectionError(
        _ error: Error,
        profile: RemoteHostProfile
    ) -> SSHConnectionError {
        normalizedConnectionError(error, address: profile.address, port: profile.port, user: profile.user)
    }

    private static func normalizedConnectionError(_ error: Error, address: String, port: Int, user: String) -> SSHConnectionError {
        if let known = error as? SSHConnectionError { return known }
        if let connect = error as? NIOConnectionError {
            let failures = connect.connectionErrors.map(\.error)
            guard let failure = failures.first(where: { !isTransient($0) }) ?? failures.first else {
                return .hostNotFound(address: address)
            }
            return normalizedConnectionError(failure, address: address, port: port, user: user)
        }
        if let code = posixCode(error) {
            switch code {
            case ECONNREFUSED: return .connectionRefused(address: address, port: port)
            case ETIMEDOUT: return .timedOut(address: address, port: port)
            case ENETUNREACH, EHOSTUNREACH, ENETDOWN, EHOSTDOWN: return .networkUnreachable(address: address)
            default: break
            }
        }
        switch error {
        case ChannelError.connectTimeout:
            return .timedOut(address: address, port: port)
        case SocketAddressError.unknown:
            return .hostNotFound(address: address)
        case SSHClientError.allAuthenticationOptionsFailed, SSHClientError.unsupportedPasswordAuthentication,
             SSHClientError.unsupportedPrivateKeyAuthentication, SSHClientError.unsupportedHostBasedAuthentication,
             is AuthenticationFailed:
            return .authenticationFailed(user: user, address: address)
        case is InvalidHostKey:
            return .invalidHostKey
        case let error as URLError:
            switch error.code {
            case .timedOut: return .timedOut(address: address, port: port)
            case .cannotFindHost, .dnsLookupFailed: return .hostNotFound(address: address)
            default: break
            }
        case let error as NIOSSHError:
            switch error.type {
            case .keyExchangeNegotiationFailure, .unsupportedVersion, .invalidHostKeyForKeyExchange,
                 .protocolViolation, .invalidExchangeHashSignature:
                return .protocolNegotiationFailed
            case .invalidUserAuthSignature:
                return .authenticationFailed(user: user, address: address)
            case .channelSetupRejected:
                return .transport("The jump server rejected the forwarded connection.")
            default: break
            }
        default: break
        }
        if isTransient(error) { return .transport("The connection closed before SSH login completed.") }
        return .transport("The connection could not be established.")
    }

    private static func posixCode(_ error: Error) -> Int32? {
        if let io = error as? IOError { return io.errnoCode }
        let nsError = error as NSError
        return nsError.domain == NSPOSIXErrorDomain ? Int32(exactly: nsError.code) : nil
    }

    private static func isTransient(_ error: Error) -> Bool {
        if let connect = error as? NIOConnectionError {
            return !connect.connectionErrors.isEmpty && connect.connectionErrors.allSatisfy { isTransient($0.error) }
        }
        if let code = posixCode(error) { return [ECONNRESET, ECONNABORTED, EPIPE, ETIMEDOUT].contains(code) }
        if let error = error as? NIOSSHError { return error.type == .tcpShutdown }
        if let error = error as? URLError { return error.code == .timedOut || error.code == .networkConnectionLost }
        switch error {
        case ChannelError.connectTimeout, ChannelError.eof, ChannelError.ioOnClosedChannel,
             ChannelError.inputClosed, ChannelError.alreadyClosed:
            return true
        default: return false
        }
    }

    private static func authenticationFactory(
        user: String,
        auth: SSHAuthMethod,
        credentialResolver: SSHCredentialResolver
    ) async throws -> AuthenticationFactory {
        switch auth {
        case .none:
            throw SSHConnectionError.sshNotConfigured
        case .password(let reference):
            let data = try await credentialResolver(reference)
            guard let password = String(data: data, encoding: .utf8) else {
                throw SSHConnectionError.invalidCredential
            }
            return AuthenticationFactory {
                .passwordBased(username: user, password: password)
            }

        case .importedKey(let reference, let keyType),
             .deviceGeneratedKey(let reference, let keyType):
            let data = try await credentialResolver(reference)
            switch keyType {
            case .ed25519:
                _ = try Curve25519.Signing.PrivateKey(sshEd25519: data)
                return AuthenticationFactory {
                    .ed25519(
                        username: user,
                        privateKey: try! Curve25519.Signing.PrivateKey(sshEd25519: data)
                    )
                }
            case .ecdsaP256:
                _ = try P256.Signing.PrivateKey(rawRepresentation: data)
                return AuthenticationFactory {
                    .p256(
                        username: user,
                        privateKey: try! P256.Signing.PrivateKey(rawRepresentation: data)
                    )
                }
            case .rsa4096:
                _ = try Insecure.RSA.PrivateKey(sshRsa: data)
                return AuthenticationFactory {
                    .rsa(
                        username: user,
                        privateKey: try! Insecure.RSA.PrivateKey(sshRsa: data)
                    )
                }
            }
        }
    }

    private func persist(_ profile: RemoteHostProfile) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func string<T: Encodable>(_ value: T) throws -> String {
            guard let result = String(data: try encoder.encode(value), encoding: .utf8) else {
                throw FloeError.internalError("Could not encode remote host profile")
            }
            return result
        }
        let policy: String
        switch profile.hostKeyPolicy {
        case .trustOnFirstUse: policy = "trustOnFirstUse"
        case .pinned(let fingerprint): policy = "pinned:\(fingerprint)"
        }
        try await hostStore.saveHost(
            id: profile.id,
            displayName: profile.displayName,
            address: profile.address,
            port: profile.port,
            user: profile.user,
            authJSON: try string(profile.auth),
            jumpChainJSON: try string(profile.jumpChain),
            hostKeyPolicy: policy,
            allowsLegacyAlgorithms: profile.allowsLegacyAlgorithms,
            vncEndpointJSON: try profile.vncEndpoint.map(string),
            deviceKind: profile.deviceKind.rawValue,
            isRemoteExecutionEnvironment: profile.isRemoteExecutionEnvironment,
            vncEndpointsJSON: try string(profile.vncEndpoints),
            auxiliaryConnectionsJSON: try string(profile.auxiliaryConnections)
        )
    }
}

private final class AuthenticationFactory: @unchecked Sendable {
    private let factory: () -> SSHAuthenticationMethod

    init(_ factory: @escaping () -> SSHAuthenticationMethod) {
        self.factory = factory
    }

    func make() -> SSHAuthenticationMethod { factory() }
}

private final class TrackedAuthentication: NIOSSHClientUserAuthenticationDelegate {
    let method: SSHAuthenticationMethod
    let attempt: SSHConnectionAttempt

    init(method: SSHAuthenticationMethod, attempt: SSHConnectionAttempt) {
        self.method = method
        self.attempt = attempt
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard attempt.beginAuthentication() else {
            nextChallengePromise.fail(ChannelError.connectTimeout(.zero))
            return
        }
        method.nextAuthenticationType(availableMethods: availableMethods, nextChallengePromise: nextChallengePromise)
    }
}

enum SSHHostKeyFingerprint {
    static func parse(openSSH: String) -> (keyType: String, fingerprintSHA256: String)? {
        let parts = openSSH.split(whereSeparator: \Character.isWhitespace)
        guard parts.count >= 2, let keyData = Data(base64Encoded: String(parts[1])) else {
            return nil
        }
        let digest = SHA256.hash(data: keyData)
        let fingerprint = "SHA256:" + Data(digest).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return (String(parts[0]), fingerprint)
    }

    static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "SHA256:", with: "", options: [.caseInsensitive, .anchored])
            .replacingOccurrences(of: "=", with: "")
    }
}

private final class PersistentHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let hostID: UUID
    let address: String
    let port: Int
    let policy: HostKeyPolicy
    let hostStore: RemoteHostStore
    let decision: HostKeyDecisionHandler
    let rememberHostKey: Bool
    let attempt: SSHConnectionAttempt

    init(
        hostID: UUID,
        address: String,
        port: Int,
        policy: HostKeyPolicy,
        hostStore: RemoteHostStore,
        decision: @escaping HostKeyDecisionHandler,
        rememberHostKey: Bool,
        attempt: SSHConnectionAttempt
    ) {
        self.hostID = hostID
        self.address = address
        self.port = port
        self.policy = policy
        self.hostStore = hostStore
        self.decision = decision
        self.rememberHostKey = rememberHostKey
        self.attempt = attempt
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        guard attempt.beginHostKeyVerification() else {
            validationCompletePromise.fail(ChannelError.connectTimeout(.zero))
            return
        }
        let openSSH = String(openSSHPublicKey: hostKey)
        guard let parsed = SSHHostKeyFingerprint.parse(openSSH: openSSH) else {
            validationCompletePromise.fail(SSHConnectionError.invalidHostKey)
            return
        }
        let keyType = parsed.keyType
        let fingerprint = parsed.fingerprintSHA256
        let challenge = HostKeyChallenge(
            hostID: hostID,
            address: address,
            port: port,
            keyType: keyType,
            fingerprintSHA256: fingerprint
        )

        let validation = Task {
            do {
                switch policy {
                case .pinned(let expected):
                    guard SSHHostKeyFingerprint.normalize(expected) == SSHHostKeyFingerprint.normalize(fingerprint) else {
                        throw SSHConnectionError.hostKeyChanged(expected: expected, received: fingerprint)
                    }
                case .trustOnFirstUse:
                    if let known = try await hostStore.knownHost(address: address, port: port, keyType: keyType) {
                        guard SSHHostKeyFingerprint.normalize(known.fingerprintSHA256) == SSHHostKeyFingerprint.normalize(fingerprint) else {
                            throw SSHConnectionError.hostKeyChanged(
                                expected: known.fingerprintSHA256,
                                received: fingerprint
                            )
                        }
                        if rememberHostKey { try await hostStore.touch(id: known.id) }
                    } else {
                        guard attempt.pauseForHostKeyDecision() else { throw CancellationError() }
                        let trusted = await decision(challenge)
                        guard attempt.resumeAfterHostKeyDecision() else { throw CancellationError() }
                        guard trusted else {
                            throw SSHConnectionError.hostKeyRejected(challenge)
                        }
                        if rememberHostKey {
                            try Task.checkCancellation()
                            let record = KnownHostRecord(hostID: hostID, address: address, port: port,
                                keyType: keyType, fingerprintSHA256: fingerprint)
                            guard try await hostStore.trustIfAbsentOrMatching(record) else {
                                let expected = try await hostStore.knownHost(address: address, port: port, keyType: keyType)
                                throw SSHConnectionError.hostKeyChanged(expected: expected?.fingerprintSHA256 ?? "unknown", received: fingerprint)
                            }
                        }
                    }
                }
                guard attempt.finishHostKeyVerification() else { throw ChannelError.connectTimeout(.zero) }
                validationCompletePromise.succeed(())
            } catch {
                validationCompletePromise.fail(error)
            }
        }
        attempt.trackHostKeyValidation(validation)
    }

}

public final class SSHSessionHandle: @unchecked Sendable {
    private let clients: [SSHClient]
    /// The target (last-hop) client, exposed for exec-channel operations
    /// (e.g. `executeWithStdin` in SSHExecService).
    var targetClient: SSHClient { clients[clients.count - 1] }

    init(clients: [SSHClient]) {
        precondition(!clients.isEmpty)
        self.clients = clients
    }

    public var isConnected: Bool { targetClient.isConnected }

    public func openPTY(term: String = "xterm-256color", columns: Int = 80, rows: Int = 24) async throws -> PTYSessionHandle {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        // This PTY owns the connection opened for it, including jump hosts.
        let control = PTYControl(clients: clients)
        let request = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: term,
            terminalCharacterWidth: columns,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: .init([.ECHO: 1])
        )
        let task = Task {
            do {
                try await targetClient.withPTY(request) { inbound, writer in
                    await control.install(TTYWriterBox(writer))
                    for try await output in inbound {
                        switch output {
                        case .stdout(let buffer), .stderr(let buffer):
                            continuation.yield(Data(buffer.readableBytesView))
                        }
                    }
                }
                await control.close()
                continuation.finish()
            } catch {
                await control.fail(error)
                await control.close()
                continuation.finish(throwing: error)
            }
        }
        await control.install(task: task)
        return PTYSessionHandle(output: stream, control: control)
    }

    public func openDirectTCPIP(host: String, port: Int) async throws -> SSHByteChannel {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let handler = ByteChannelHandler(continuation: continuation)
        let origin = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let channel = try await targetClient.createDirectTCPIPChannel(
            using: .init(targetHost: host, targetPort: port, originatorAddress: origin)
        ) { channel in
            channel.pipeline.addHandler(handler)
        }
        return SSHByteChannel(channel: channel, stream: stream, continuation: continuation)
    }

    public func close() async {
        for client in clients.reversed() { try? await client.close() }
    }
}

public struct PTYSessionHandle: Sendable {
    public let output: AsyncThrowingStream<Data, Error>
    private let control: PTYControl

    fileprivate init(output: AsyncThrowingStream<Data, Error>, control: PTYControl) {
        self.output = output
        self.control = control
    }

    public func write(_ data: Data) async throws { try await control.write(data) }
    public func resize(columns: Int, rows: Int) async throws {
        try await control.resize(columns: columns, rows: rows)
    }
    public func close() async { await control.close() }
}

private actor PTYControl {
    private let clients: [SSHClientBox]
    private var writer: TTYWriterBox?
    private var task: Task<Void, Never>?
    private var waiters: [CheckedContinuation<TTYWriterBox, Error>] = []
    private var terminalError: Error?

    private var closed = false
    init(clients: [SSHClient]) { self.clients = clients.map(SSHClientBox.init) }

    func install(_ writer: TTYWriterBox) {
        guard !closed, terminalError == nil else { return }
        self.writer = writer
        let waiters = self.waiters
        self.waiters.removeAll()
        for waiter in waiters { waiter.resume(returning: writer) }
    }

    func install(task: Task<Void, Never>) {
        guard !closed, terminalError == nil else { task.cancel(); return }
        self.task = task
    }

    func fail(_ error: Error) {
        terminalError = error
        writer = nil
        task = nil
        let waiters = self.waiters
        self.waiters.removeAll()
        for waiter in waiters { waiter.resume(throwing: error) }
    }

    func write(_ data: Data) async throws {
        try await readyWriter().write(data)
    }

    func resize(columns: Int, rows: Int) async throws {
        try await readyWriter().resize(columns: columns, rows: rows)
    }

    func close() async {
        guard !closed else { return }
        closed = true
        task?.cancel()
        fail(FloeError.cancelled)
        for client in clients.reversed() { await client.close() }
    }

    private func readyWriter() async throws -> TTYWriterBox {
        if let terminalError { throw terminalError }
        if let writer { return writer }
        return try await withCheckedThrowingContinuation { waiters.append($0) }
    }
}

private final class TTYWriterBox: @unchecked Sendable {
    private let writer: TTYStdinWriter

    init(_ writer: TTYStdinWriter) { self.writer = writer }

    func write(_ data: Data) async throws {
        try await writer.write(ByteBuffer(bytes: data))
    }

    func resize(columns: Int, rows: Int) async throws {
        try await writer.changeSize(cols: columns, rows: rows, pixelWidth: 0, pixelHeight: 0)
    }
}

private final class SSHClientBox: @unchecked Sendable {
    private let client: SSHClient

    init(_ client: SSHClient) { self.client = client }

    func close() async { try? await client.close() }
}

public final class SSHByteChannel: @unchecked Sendable {
    private let channel: Channel
    public let inbound: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation

    fileprivate init(
        channel: Channel,
        stream: AsyncThrowingStream<Data, Error>,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) {
        self.channel = channel
        self.inbound = stream
        self.continuation = continuation
    }

    public func write(_ data: Data) async throws {
        try await channel.writeAndFlush(ByteBuffer(bytes: data))
    }

    public func close() async {
        try? await channel.close()
        continuation.finish()
    }
}

private final class ByteChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation

    init(continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        continuation.yield(Data(buffer.readableBytesView))
    }

    func channelInactive(context: ChannelHandlerContext) {
        continuation.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        continuation.finish(throwing: error)
        context.close(promise: nil)
    }
}
