// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Darwin
import Foundation
import Network
import Security
import os

enum LANSenderError: Error, Sendable, Equatable {
    case pinRequired, declined, partial, busy, rateLimited
    case invalidPeer, invalidIdentity, certificateChanged, invalidFiles, invalidResponse
    case unavailable, timedOut, cancelled
}

final class LANSender: Sendable {
    private let peer: LANPeer
    private let host: String
    private let port: Int
    // Only an immutable Security reference crosses queues. No export of the private key.
    private struct Credentials: @unchecked Sendable { let identity: SecIdentity }
    private let credentials: Credentials
    private let active = OSAllocatedUnfairLock<Operation?>(initialState: nil)

    init(peer: LANPeer, identity: SecIdentity, host: String, port: Int) {
        self.peer = peer
        self.host = host
        self.port = port
        credentials = Credentials(identity: identity)
    }

    func register() async throws -> LANPeer {
        try await perform { op in
            let info = try self.localInfo()
            let result = try await self.request(.register(try JSONEncoder().encode(info)), nil, op, { _ in })
            try op.check()
            return try Self.registration(result, port: self.port)
        }
    }

    func send(_ items: [LANOutgoing], to target: LANPeer, pin: String?, report: @escaping LANReport) async throws {
        try await perform { op in
            guard target.port == self.port, target.protocol == "https", Self.isFingerprint(target.fingerprint) else {
                throw LANSenderError.invalidPeer
            }
            try await Self.transfer(items, from: self.localInfo(), pin: pin, report: report, operation: op) { request in
                // Cleanup gets a separate, short deadline even when the initiating task is cancelled.
                try await self.request(request, target.fingerprint, request.isCancel ? nil : op, report)
            }
        }
    }

    func cancel() {
        active.withLock { $0 }?.cancel()
    }

    private func localInfo() throws -> LANPeer {
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(credentials.identity, &cert) == errSecSuccess, let cert,
              Self.fingerprint(cert) == peer.fingerprint else { throw LANSenderError.invalidIdentity }
        guard (1...65535).contains(peer.port) else { throw LANSenderError.invalidPeer }
        return LANPeer(alias: peer.alias, version: "2.0", fingerprint: peer.fingerprint, port: peer.port,
                       deviceModel: peer.deviceModel, deviceType: "mobile", protocol: "https")
    }

    fileprivate static func fingerprint(_ cert: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(cert) as Data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // A cancellation belongs only to the operation that received it, never to the next PIN attempt.
    final class Operation: Sendable {
        private struct State: Sendable {
            var stopped = false
            var current: LANExchange?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        func cancel() {
            let exchange = state.withLock { value in
                value.stopped = true
                return value.current
            }
            exchange?.cancel()
        }
        func check() throws {
            if Task.isCancelled || state.withLock({ $0.stopped }) { throw LANSenderError.cancelled }
        }
        fileprivate func attach(_ exchange: LANExchange?) throws {
            try state.withLock { value in
                if value.stopped && exchange != nil { throw LANSenderError.cancelled }
                value.current = exchange
            }
        }
    }

    private func perform<T: Sendable>(_ action: @Sendable (Operation) async throws -> T) async throws -> T {
        let op = Operation()
        try active.withLock { value in
            guard value == nil else { throw LANSenderError.busy }
            value = op
        }
        defer { active.withLock { $0 = nil } }
        return try await withTaskCancellationHandler {
            try op.check()
            return try await action(op)
        } onCancel: { op.cancel() }
    }

    private func request(_ request: Request, _ expected: String?, _ op: Operation?,
                         _ report: @escaping LANReport) async throws -> Reply {
        let exchange = try LANExchange(host: host, port: port, identity: credentials.identity,
                                       request: request, expected: expected, report: report)
        try op?.attach(exchange)
        defer {
            try? op?.attach(nil)
            // The cleanup POST has no owner operation, and all network callbacks are weak.
            withExtendedLifetime(exchange) {}
        }
        return try await exchange.run()
    }

    struct Reply: Sendable {
        let status: Int
        let body: Data
        let fingerprint: String
    }

    static func registration(_ reply: Reply, port: Int) throws -> LANPeer {
        struct Info: Decodable {
            let alias: String
            let version: String?
            let deviceModel: String?
            let deviceType: String?
            let `protocol`: String?
        }
        // The address, port and fingerprint are never learned from untrusted JSON.
        guard reply.status == 200, isFingerprint(reply.fingerprint),
              let info = try? JSONDecoder().decode(Info.self, from: reply.body),
              info.protocol == nil || info.protocol == "https",
              info.version == nil || info.version?.hasPrefix("2.") == true,
              validField(info.alias, limit: 256),
              !info.alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LANSenderError.invalidResponse
        }
        return LANPeer(alias: info.alias, version: "2.0", fingerprint: reply.fingerprint, port: port,
                       deviceModel: info.deviceModel, deviceType: info.deviceType, protocol: "https")
    }

    enum Request: Sendable {
        case register(Data)
        case prepare(Data, pin: String?)
        case upload(LANOutgoing, session: String, token: String)
        case cancel(String)

        var isCancel: Bool { if case .cancel = self { return true }; return false }
        var path: String {
            func encode(_ s: String) -> String {
                s.utf8.map { c in
                    switch c {
                    case 65...90, 97...122, 48...57, 45, 46, 95, 126: return String(Unicode.Scalar(c))
                    default: return String(format: "%%%02X", c)
                    }
                }.joined()
            }
            let base = "/api/localsend/v2/"
            switch self {
            case .register: return base + "register"
            case .prepare(_, let pin): return base + "prepare-upload" + (pin.map { "?pin=" + encode($0) } ?? "")
            case .upload(let item, let session, let token):
                return base + "upload?sessionId=\(encode(session))&fileId=\(encode(item.id))&token=\(encode(token))"
            case .cancel(let session): return base + "cancel?sessionId=" + encode(session)
            }
        }

        var json: Data? {
            switch self {
            case .register(let data), .prepare(let data, _): return data
            default: return nil
            }
        }
        func header(host: String, port: Int) -> Data {
            let size: Int64
            if case .upload(let item, _, _) = self { size = item.file.size }
            else { size = Int64(json?.count ?? 0) }
            let type = json == nil ? "application/octet-stream" : "application/json"
            return Data(("POST \(path) HTTP/1.1\r\nHost: \(host):\(port)\r\nConnection: close\r\n" +
                         "Content-Type: \(type)\r\nContent-Length: \(size)\r\n\r\n").utf8)
        }
    }

    private static func validField(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= limit && !value.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl
        }
    }

    static func transfer(_ items: [LANOutgoing], from peer: LANPeer, pin: String?, report: LANReport,
                         operation: Operation, exchange: @Sendable (Request) async throws -> Reply) async throws {
        struct Offer: Encodable { let info: LANPeer; let files: [String: LANFile] }
        struct Acceptance: Decodable { let sessionId: String; let files: [String: String] }
        guard (1...LANLimits.fileCount).contains(items.count) else { throw LANSenderError.invalidFiles }
        var files = [String: LANFile]()
        var remaining = LANLimits.totalBytes
        for item in items {
            let file = item.file
            guard item.url.isFileURL, validField(file.id, limit: 128), files[file.id] == nil,
                  validField(file.fileName, limit: 1024), file.fileName != ".", file.fileName != "..",
                  !file.fileName.contains("/"), !file.fileName.contains("\\"),
                  validField(file.fileType, limit: 256), (0...remaining).contains(file.size) else {
                throw LANSenderError.invalidFiles
            }
            files[file.id] = file
            remaining -= file.size
        }
        let code = pin?.isEmpty == true ? nil : pin
        if let code, !validField(code, limit: 128) { throw LANSenderError.pinRequired }
        try operation.check()
        let payload = try JSONEncoder().encode(Offer(info: peer, files: files))
        guard payload.count <= 128 * 1024 else { throw LANSenderError.invalidFiles }
        let reply = try await exchange(.prepare(payload, pin: code))
        switch reply.status {
        case 401: throw LANSenderError.pinRequired
        case 204, 403: throw LANSenderError.declined
        case 409: throw LANSenderError.busy
        case 429: throw LANSenderError.rateLimited
        case 200: break
        default: throw LANSenderError.invalidResponse
        }
        guard let accepted = try? JSONDecoder().decode(Acceptance.self, from: reply.body),
              validField(accepted.sessionId, limit: 256) else { throw LANSenderError.invalidResponse }
        let session = accepted.sessionId
        do {
            try operation.check()
            guard !accepted.files.isEmpty else { throw LANSenderError.declined }
            for (id, token) in accepted.files {
                guard let original = files[id], original.id.utf8.elementsEqual(id.utf8),
                      validField(token, limit: 1024) else { throw LANSenderError.invalidResponse }
            }
            for item in items {
                guard let token = accepted.files[item.id] else { continue }
                try operation.check()
                let response = try await exchange(.upload(item, session: session, token: token))
                try operation.check()
                guard response.status == 200 else { throw LANSenderError.invalidResponse }
                report(.received(file: item.file, url: item.url))
            }
        } catch {
            _ = try? await exchange(.cancel(session))
            throw error
        }
        try operation.check()
        guard accepted.files.count == items.count else { throw LANSenderError.partial }
        report(.finished)
    }
}

// One connection per POST. All mutable fields (including the TLS verification result,
// descriptor and the single completion) belong to queue. No redirects or HTTP state.
private final class LANExchange: @unchecked Sendable {
    private let queue = DispatchQueue(label: "floe.lan.send", qos: .utility)
    private let connection: NWConnection
    private let request: LANSender.Request
    private let header: Data
    private let report: LANReport
    // Network can enter .waiting after a TLS rejection instead of reporting .failed.
    // Observe the decision on the verification queue itself before waiting for any retry.
    private final class LeafCheck: @unchecked Sendable {
        var fingerprint: String?
        var rejected: (@Sendable () -> Void)?
    }
    private let verification = LeafCheck()
    private var started = false
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    private var timer: DispatchSourceTimer?
    private var deadline: DispatchTime = .distantFuture
    private var continuation: CheckedContinuation<LANSender.Reply, any Error>?
    private var input: LANUploadStream?
    private var response = Data()

    init(host: String, port: Int, identity: SecIdentity, request: LANSender.Request,
         expected: String?, report: @escaping LANReport) throws {
        guard let address = IPv4Address(host), address.rawValue.map({ String($0) }).joined(separator: ".") == host,
              LANInterface.number(host) != nil || host == "127.0.0.1",
              (1...65535).contains(port), let service = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw LANSenderError.invalidPeer
        }
        guard let local = sec_identity_create(identity) else { throw LANSenderError.invalidIdentity }
        self.request = request
        self.report = report
        header = request.header(host: host, port: port)
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_local_identity(options, local)
        if expected == nil {
            guard case .register = request else { throw LANSenderError.invalidPeer }
        }
        // Install before NWParameters copies TLS options. No application bytes until both
        // the leaf check and the direct-connection report have succeeded.
        let result = verification
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            guard let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate],
                  let leaf = chain.first else { complete(false); return }
            let actual = LANSender.fingerprint(leaf)
            let matches = expected == nil || actual == expected
            if matches { result.fingerprint = actual }
            complete(matches)
            if !matches { result.rejected?() }
        }, queue)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.preferNoProxies = true
        parameters.prohibitedInterfaceTypes = [.cellular, .other]
        if host == "127.0.0.1" { parameters.requiredInterfaceType = .loopback }
        let privacy = NWParameters.PrivacyContext(description: "Local file transfer")
        privacy.disableLogging()
        parameters.setPrivacyContext(privacy)
        connection = NWConnection(host: .ipv4(address), port: service, using: parameters)
        verification.rejected = { [weak self] in self?.finish(.failure(.certificateChanged)) }
    }

    func cancel() {
        cancelled.withLock { $0 = true }
        queue.async { self.finish(.failure(.cancelled)) }
    }

    func run() async throws -> LANSender.Reply {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                self.continuation = continuation
                guard !self.cancelled.withLock({ $0 }) else { self.finish(.failure(.cancelled)); return }
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                self.timer = timer
                timer.setEventHandler { [weak self] in self?.finish(.failure(.timedOut)) }
                switch self.request {
                case .cancel: self.deadline = .now() + 4
                case .register: self.deadline = .now() + 15
                case .prepare: self.deadline = .now() + 125
                case .upload: self.deadline = .now() + 3600
                }
                self.arm(12)
                timer.resume()
                self.connection.stateUpdateHandler = { [weak self] state in
                    guard let self, self.continuation != nil else { return }
                    switch state {
                    case .ready:
                        guard !self.started else { return }
                        self.started = true
                        self.connection.requestEstablishmentReport(queue: self.queue) { [weak self] report in
                            guard let self, self.continuation != nil else { return }
                            guard report?.usedProxy == false, self.verification.fingerprint != nil else {
                                self.finish(.failure(.unavailable)); return
                            }
                            if case .upload(let item, _, _) = self.request {
                                do { self.input = try LANUploadStream(item) }
                                catch { self.finish(.failure(.invalidFiles)); return }
                            }
                            self.write(self.header) { $0.sendBody() }
                        }
                    case .failed, .cancelled: self.finish(.failure(.unavailable))
                    default: break
                    }
                }
                self.connection.start(queue: self.queue)
            }
        }
    }

    private func arm(_ seconds: Int) {
        timer?.schedule(deadline: min(deadline, .now() + .seconds(seconds)))
    }

    private func finish(_ result: Result<LANSender.Reply, LANSenderError>) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        input = nil
        connection.stateUpdateHandler = nil
        connection.forceCancel()
        switch result {
        case .success(let value): continuation.resume(returning: value)
        case .failure(let error): continuation.resume(throwing: error)
        }
    }

    private func write(_ data: Data, then next: @escaping @Sendable (LANExchange) -> Void) {
        guard !cancelled.withLock({ $0 }) else { finish(.failure(.cancelled)); return }
        arm(30)
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, self.continuation != nil else { return }
            guard error == nil else { self.finish(.failure(.unavailable)); return }
            next(self)
        })
    }

    private func sendBody() {
        guard !cancelled.withLock({ $0 }) else { finish(.failure(.cancelled)); return }
        if let json = request.json { write(json) { $0.readResponse() }; return }
        guard let input else { readResponse(); return }
        do {
            guard let chunk = try input.next() else { readResponse(); return }
            write(chunk) { sender in
                guard let input = sender.input else { return }
                sender.report(.progress(LANProgress(file: input.file, bytes: input.offset)))
                sender.sendBody()
            }
        } catch { finish(.failure(.invalidFiles)) }
    }

    private func readResponse() {
        if case .prepare = request { arm(120) } else { arm(30) }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, eof, error in
            guard let self, self.continuation != nil, let fingerprint = self.verification.fingerprint else { return }
            if let data { self.response.append(data) }
            do {
                if let (status, body) = try LANHTTPResponse.parse(self.response, eof: eof && error == nil) {
                    self.finish(.success(.init(status: status, body: body, fingerprint: fingerprint)))
                } else if error != nil || eof || data?.isEmpty != false {
                    self.finish(.failure(.unavailable))
                } else { self.readResponse() }
            } catch { self.finish(.failure(.invalidResponse)) }
        }
    }
}

// Open once and stream from the same regular file, with one bounded write outstanding.
final class LANUploadStream {
    private let handle: FileHandle
    private var original = stat()
    private(set) var offset: Int64 = 0
    let file: LANFile

    init(_ item: LANOutgoing) throws {
        file = item.file
        let fd = item.url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { throw LANSenderError.invalidFiles }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fstat(fd, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
              original.st_size == file.size else { throw LANSenderError.invalidFiles }
    }

    func next() throws -> Data? {
        var current = stat()
        guard fstat(handle.fileDescriptor, &current) == 0, current.st_size == file.size,
              current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec else { throw LANSenderError.invalidFiles }
        guard offset < file.size else { return nil }
        guard let data = try handle.read(upToCount: Int(min(file.size - offset, 128 * 1024))),
              !data.isEmpty else { throw LANSenderError.invalidFiles }
        offset += Int64(data.count)
        return data
    }
}

// Keep response framing independent of TCP packet boundaries. LocalSend peers include
// both Content-Length and chunked implementations. Never accept a partial JSON reply.
enum LANHTTPResponse {
    static func parse(_ data: Data, eof: Bool) throws -> (Int, Data)? {
        let invalid = LANSenderError.invalidResponse
        guard data.count <= 80 * 1024 else { throw invalid }
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else {
            if eof || data.count > 16 * 1024 { throw invalid }
            return nil
        }
        guard split.upperBound <= 16 * 1024,
              let head = String(data: data[..<split.lowerBound], encoding: .utf8) else { throw invalid }
        let lines = head.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ", maxSplits: 2)
        guard status.count >= 2, ["HTTP/1.1", "HTTP/1.0"].contains(String(status[0])),
              status[1].count == 3, let code = Int(status[1]), (200...599).contains(code) else { throw invalid }
        var length: Int?
        var chunked = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  !line.contains("\r"), !line.contains("\n") else { throw invalid }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "content-length":
                guard length == nil, !chunked, value.utf8.allSatisfy({ (48...57).contains($0) }),
                      let size = Int(value), size <= 65536 else { throw invalid }
                length = size
            case "transfer-encoding":
                guard length == nil, !chunked, value.lowercased() == "chunked" else { throw invalid }
                chunked = true
            default: break
            }
        }
        let body = data[split.upperBound...]
        if code == 204 {
            guard body.isEmpty, length ?? 0 == 0, !chunked else { throw invalid }
            return (code, Data())
        }
        if chunked {
            var rest = body
            var decoded = Data()
            let delimiter = Data([13, 10])
            while let end = rest.range(of: delimiter) {
                let digits = rest[..<end.lowerBound]
                guard (1...8).contains(digits.count), digits.allSatisfy({ $0.isHexDigitASCII }),
                      let size = Int(String(decoding: digits, as: UTF8.self), radix: 16),
                      size <= 65536 - decoded.count else { throw invalid }
                rest = rest[end.upperBound...]
                guard rest.count >= size + 2 else { break }
                guard rest.dropFirst(size).starts(with: delimiter) else { throw invalid }
                if size == 0 {
                    guard rest.count == 2 else { throw invalid }
                    return (code, decoded)
                }
                decoded.append(rest.prefix(size))
                rest = rest.dropFirst(size + 2)
            }
            if eof { throw invalid }
            return nil
        }
        guard body.count <= length ?? 65536 else { throw invalid }
        if let length, body.count == length { return (code, Data(body)) }
        if !eof { return nil }
        guard length == nil else { throw invalid }
        return (code, Data(body))
    }
}

private extension UInt8 {
    var isHexDigitASCII: Bool { (48...57).contains(self) || (65...70).contains(self) || (97...102).contains(self) }
}
