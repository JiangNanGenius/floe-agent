// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Darwin
import Foundation
import Network

/// The listener supplies unstarted TLS connections and a validated numeric source address.
/// All protocol state, file I/O and report callbacks live on one non-main queue.
final class LANReceiver: Sendable {
    private let engine: ReceiveEngine

    convenience init(peer: LANPeer, directory: URL, report: @escaping LANReport) {
        self.init(peer: peer, directory: directory, discovered: { _, _ in }, report: report)
    }

    /// A nil directory authorizes only the LocalSend discovery routes.
    init(peer: LANPeer, directory: URL?, discovered: @escaping @Sendable (String, LANPeer) -> Void,
         report: @escaping LANReport) {
        engine = ReceiveEngine(peer: peer, directory: directory, discovered: discovered, report: report)
    }

    func handle(_ connection: NWConnection, host: String) {
        engine.queue.async { [engine] in engine.start(connection, host: host) }
    }

    func decide(id: UUID, accept: Bool) {
        engine.queue.async { [engine] in engine.decide(id, accept: accept) }
    }

    func stop() {
        engine.queue.async { [engine] in engine.stop() }
    }

    deinit { stop() }
}

private struct ReceiveError: Error {
    let status: Int
    let code: String
    init(_ status: Int = 400, _ code: String = "invalid") {
        self.status = status
        self.code = code
    }
}

private struct SenderInfo: Decodable {
    let alias: String
    let fingerprint: String
}
private struct UploadOffer: Decodable {
    let info: SenderInfo
    let files: [String: LANFile]
}
private struct UploadGrant: Encodable {
    let sessionId: String
    let files: [String: String]
}

private func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

private final class IncomingSession {
    let id = UUID()
    let host: String
    let offerID: UUID
    let files: [String: LANFile]
    let expires = uptime() + 2 * 60 * 60
    var idle = uptime() + 90
    var grant: UploadGrant?
    var claimed: Set<String> = []
    var completed = 0

    init(request: IncomingRequest, files: [String: LANFile]) {
        host = request.host
        offerID = request.id
        self.files = files
    }
}

// Each connection carries precisely one request. Never interpret trailing bytes as a second request.
private final class IncomingRequest {
    enum Framing {
        case headers, fixed(Int64), chunkSize, chunk(Int64), separator, trailers, complete
    }
    let id = UUID()
    let connection: NWConnection
    let host: String
    var deadline = uptime() + 15
    var buffer = Data()
    var framing = Framing.headers
    var metadataBytes = 0
    var route = ""
    var query: [String: String] = [:]
    var body = Data()
    var upload: IncomingFile?
    var replying = false
    var waiting = false

    init(_ connection: NWConnection, host: String) {
        self.connection = connection
        self.host = host
    }

    private func line(until delimiter: String, limit: Int) throws -> String? {
        guard let range = buffer.range(of: Data(delimiter.utf8)) else {
            guard buffer.count <= limit else { throw ReceiveError() }
            return nil
        }
        let bytes = buffer[..<range.lowerBound]
        guard bytes.count <= limit, let value = String(data: bytes, encoding: .utf8) else {
            throw ReceiveError()
        }
        buffer.removeSubrange(..<range.upperBound)
        return value
    }

    func parseHeaders(discoveryOnly: Bool) throws -> Bool {
        guard let text = try line(until: "\r\n\r\n", limit: 16_384) else { return false }
        let lines = text.components(separatedBy: "\r\n")
        guard lines.count <= 100, lines.allSatisfy({ line in
            line.utf8.allSatisfy { ($0 >= 32 && $0 != 127) || $0 == 9 }
        }) else { throw ReceiveError() }
        let first = lines[0].components(separatedBy: " ")
        guard first.count == 3, first[2] == "HTTP/1.1", !first[1].isEmpty, !first[1].contains("#") else {
            throw ReceiveError()
        }
        let parts = first[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let prefix = "/api/localsend/v2/"
        guard parts[0].hasPrefix(prefix) else { throw ReceiveError(404) }
        route = String(parts[0].dropFirst(prefix.count))
        guard ["info", "register", "prepare-upload", "upload", "cancel"].contains(route) else {
            throw ReceiveError(404)
        }
        guard first[0] == (route == "info" ? "GET" : "POST") else { throw ReceiveError(405) }
        // Refuse before 100 Continue, upload claims, or any offer/session state.
        if discoveryOnly && route != "info" && route != "register" { throw ReceiveError(403) }
        if parts.count == 2 && !parts[1].isEmpty {
            for pair in parts[1].split(separator: "&", omittingEmptySubsequences: false) {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard kv.count == 2, let name = kv[0].removingPercentEncoding, !name.isEmpty,
                      let value = kv[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding,
                      query.updateValue(value, forKey: name) == nil else { throw ReceiveError() }
            }
        }
        var fields: [String: String] = [:]
        for row in lines.dropFirst() {
            guard let split = row.firstIndex(of: ":"), split != row.startIndex,
                  row[..<split].utf8.allSatisfy({ (33...126).contains($0) }) else { throw ReceiveError() }
            let key = row[..<split].lowercased()
            let value = row[row.index(after: split)...].trimmingCharacters(in: .whitespaces)
            if ["host","transfer-encoding","content-length","expect"].contains(key) {
                guard fields.updateValue(value, forKey: key) == nil else { throw ReceiveError() }
            }
        }
        guard let hostHeader = fields["host"], !hostHeader.isEmpty else { throw ReceiveError() }
        if let encoding = fields["transfer-encoding"] {
            guard encoding.lowercased() == "chunked", fields["content-length"] == nil else {
                throw ReceiveError()
            }
            framing = .chunkSize
        } else {
            if route == "upload", fields["content-length"] == nil { throw ReceiveError(411) }
            let raw = fields["content-length"] ?? "0"
            guard raw.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int64(raw) else {
                throw ReceiveError()
            }
            framing = .fixed(length)
        }
        if let expect = fields["expect"] {
            guard expect.lowercased() == "100-continue" else { throw ReceiveError(417) }
            connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
        }
        return true
    }

    private var remaining: Int64 {
        if let upload { return upload.file.size - upload.count }
        return 256 * 1024 - Int64(body.count)
    }

    func consume(_ progress: LANReport) throws -> Bool {
        while true {
            switch framing {
            case .headers: throw ReceiveError()
            case .fixed(let n), .chunk(let n):
                guard n <= remaining else { throw ReceiveError(413, "size") }
                let fixed: Bool
                if case .fixed = framing { fixed = true } else { fixed = false }
                if n == 0 {
                    framing = fixed ? .complete : .separator
                    continue
                }
                guard !buffer.isEmpty else { return false }
                let length = min(buffer.count, Int(n))
                let part = buffer.prefix(length)
                if let upload { try upload.append(part, progress) } else { body.append(part) }
                buffer.removeFirst(length)
                framing = fixed ? .fixed(n - Int64(length)) : .chunk(n - Int64(length))
            case .chunkSize:
                guard let row = try line(until: "\r\n", limit: 1024) else { return false }
                let field = row.prefix { $0 != ";" }
                metadataBytes += row.utf8.count + 4
                guard metadataBytes <= 16 * 1024 * 1024, !field.isEmpty, field.count <= 16,
                      field.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                      let length = Int64(field, radix: 16) else { throw ReceiveError() }
                framing = length == 0 ? .trailers : .chunk(length)
            case .separator:
                guard buffer.count >= 2 else { return false }
                guard buffer.starts(with: [13, 10]) else { throw ReceiveError() }
                buffer.removeFirst(2)
                framing = .chunkSize
            case .trailers:
                guard let row = try line(until: "\r\n", limit: 1024) else { return false }
                metadataBytes += row.utf8.count + 2
                guard metadataBytes <= 16 * 1024 * 1024 else { throw ReceiveError() }
                if row.isEmpty { framing = .complete }
                else { guard row.contains(":") else { throw ReceiveError() } }
            case .complete:
                guard buffer.isEmpty else { throw ReceiveError() }
                return true
            }
        }
    }
}

private final class ReceiveDirectory {
    let url: URL
    let fd: Int32

    init(_ url: URL) {
        self.url = url
        fd = url.isFileURL ? open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) : -1
    }

    deinit { if fd >= 0 { close(fd) } }

    func verify() throws {
        var bound = stat(), current = stat()
        guard fd >= 0, fstat(fd, &bound) == 0, lstat(url.path, &current) == 0,
              current.st_dev == bound.st_dev, current.st_ino == bound.st_ino else {
            throw ReceiveError(500, "storage")
        }
    }

    func available(_ name: String) throws {
        var entry = stat()
        guard fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else {
            throw ReceiveError(409, "exists")
        }
    }
}

private final class IncomingFile {
    let file: LANFile
    private let directory: ReceiveDirectory
    private let temporary = ".floe-\(UUID().uuidString).part"
    private let handle: FileHandle
    private var published = false
    private var hash = SHA256()
    private var lastReport = uptime()
    private(set) var count: Int64 = 0

    init(file: LANFile, directory: ReceiveDirectory) throws {
        self.file = file
        self.directory = directory
        try directory.verify()
        try directory.available(file.fileName)
        let fd = openat(directory.fd, temporary, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ReceiveError(500, "storage") }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    deinit {
        if !published && ownsStagingFile() { unlinkat(directory.fd, temporary, 0) }
    }

    private func ownsStagingFile() -> Bool {
        var opened = stat(), staged = stat()
        return fstat(handle.fileDescriptor, &opened) == 0 &&
            fstatat(directory.fd, temporary, &staged, AT_SYMLINK_NOFOLLOW) == 0 &&
            staged.st_dev == opened.st_dev && staged.st_ino == opened.st_ino
    }

    func append(_ bytes: Data, _ report: LANReport) throws {
        try handle.write(contentsOf: bytes)
        if file.sha256 != nil { hash.update(data: bytes) }
        count += Int64(bytes.count)
        let now = uptime()
        if now - lastReport >= 0.2 || count == file.size {
            report(.progress(LANProgress(file: file, bytes: count)))
            lastReport = now
        }
    }

    func commit() throws -> URL {
        guard count == file.size else { throw ReceiveError(400, "size") }
        if let expected = file.sha256 {
            let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual == expected.lowercased() else { throw ReceiveError(400, "checksum") }
        }
        try handle.synchronize()
        try directory.verify()
        var opened = stat()
        guard ownsStagingFile(), fstat(handle.fileDescriptor, &opened) == 0,
              opened.st_size == count, opened.st_nlink == 1 else {
            throw ReceiveError(500, "storage")
        }
        guard renameatx_np(directory.fd, temporary, directory.fd, file.fileName, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? ReceiveError(409, "exists") : ReceiveError(500, "storage")
        }
        published = true
        return directory.url.appendingPathComponent(file.fileName, isDirectory: false)
    }
}

// Reference types above never leave this queue. Network callbacks capture request IDs only.
private final class ReceiveEngine: @unchecked Sendable {
    let queue = DispatchQueue(label: "Floe.LAN.receive", qos: .utility)
    private let peer: LANPeer
    private let directory: ReceiveDirectory?
    private let discovered: @Sendable (String, LANPeer) -> Void
    private let report: LANReport
    private var requests: [UUID: IncomingRequest] = [:]
    private var session: IncomingSession?
    private var timer: DispatchSourceTimer?
    private var stopped = false

    init(peer: LANPeer, directory: URL?, discovered: @escaping @Sendable (String, LANPeer) -> Void,
         report: @escaping LANReport) {
        self.peer = peer
        self.directory = directory.map { ReceiveDirectory($0) }
        self.discovered = discovered
        self.report = report
    }

    func start(_ connection: NWConnection, host: String) {
        guard !stopped, !host.isEmpty, requests.count < LANLimits.fileCount + 8 else {
            connection.cancel()
            return
        }
        let request = IncomingRequest(connection, host: host)
        let id = request.id
        requests[id] = request
        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + 1, repeating: 1)
            source.setEventHandler { [weak self] in self?.expire() }
            timer = source
            source.resume()
        }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.lost(id)
            default: break
            }
        }
        connection.start(queue: queue)
        read(request)
    }

    private func expire() {
        let now = uptime()
        if let session, now >= min(session.expires, session.idle) {
            abort("timeout", status: 408)
        }
        for r in Array(requests.values) where now >= r.deadline {
            if r.replying { lost(r.id) }
            else { reject(r, ReceiveError(408, "timeout")) }
        }
        if session == nil && requests.isEmpty {
            timer?.cancel()
            timer = nil
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        timer?.cancel()
        timer = nil
        for id in Array(requests.keys) { close(id) }
        if session != nil {
            session = nil
            report(.failed("stopped"))
        }
    }

    private func close(_ id: UUID) {
        guard let r = requests.removeValue(forKey: id) else { return }
        r.upload = nil
        r.connection.stateUpdateHandler = nil
        r.connection.cancel()
    }

    private func lost(_ id: UUID) {
        guard let r = requests[id] else { return }
        let active = session?.offerID == id || r.upload != nil
        close(id)
        if active { abort("disconnected", status: 400) }
    }

    private func abort(_ code: String, status: Int) {
        guard let current = session else { return }
        session = nil
        for r in Array(requests.values) where r.id == current.offerID || r.upload != nil {
            r.upload = nil
            if r.replying { close(r.id) }
            else { reply(r, status) }
        }
        report(.failed(code))
    }

    private func reject(_ r: IncomingRequest, _ error: ReceiveError) {
        if session?.offerID == r.id || r.upload != nil {
            abort(error.code, status: error.status)
        } else {
            reply(r, error.status)
        }
    }

    private func read(_ r: IncomingRequest) {
        let id = r.id
        r.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, eof, error in
            guard let self, let request = self.requests[id], !request.replying else { return }
            guard error == nil, let data, !data.isEmpty, !request.waiting else {
                self.lost(id)
                return
            }
            do {
                request.buffer.append(data)
                if case .headers = request.framing {
                    guard try request.parseHeaders(discoveryOnly: self.directory == nil) else {
                        if eof { self.lost(id) } else { self.read(request) }
                        return
                    }
                    if request.route == "upload" { try self.claim(request) }
                }
                if request.upload != nil {
                    request.deadline = uptime() + 60
                    self.session?.idle = uptime() + 120
                }
                if try request.consume(self.report) {
                    try self.dispatch(request)
                } else if eof {
                    self.reject(request, ReceiveError(400, "disconnected"))
                } else { self.read(request) }
            } catch let failure as ReceiveError {
                self.reject(request, failure)
            } catch is DecodingError {
                self.reject(request, ReceiveError())
            } catch {
                self.reject(request, ReceiveError(500, "storage"))
            }
        }
    }

    private func claim(_ r: IncomingRequest) throws {
        guard let directory, let s = session, let grant = s.grant, s.host == r.host,
              r.query["sessionId"] == grant.sessionId,
              let id = r.query["fileId"], let file = s.files[id],
              file.id.utf8.elementsEqual(id.utf8), let token = grant.files[id],
              r.query["token"] == token else { throw ReceiveError(403) }
        guard !s.claimed.contains(id) else { throw ReceiveError(409) }
        if case .fixed(let length) = r.framing, length != file.size {
            abort("size", status: 400)
            throw ReceiveError(400, "size")
        }
        do {
            r.upload = try IncomingFile(file: file, directory: directory)
            s.claimed.insert(id)
        } catch let error as ReceiveError {
            abort(error.code, status: error.status)
            throw error
        }
    }

    private func dispatch(_ r: IncomingRequest) throws {
        switch r.route {
        case "info", "register":
            if r.route == "register" {
                // A bare info request (or a legacy partial registration) doesn't
                // tell us the sender's listening port. Never infer it from TCP.
                if let remote = try? JSONDecoder().decode(LANPeer.self, from: r.body) {
                    guard !remote.fingerprint.isEmpty else { throw ReceiveError() }
                    discovered(r.host, remote)
                } else {
                    let sender = try JSONDecoder().decode(SenderInfo.self, from: r.body)
                    guard !sender.fingerprint.isEmpty else { throw ReceiveError() }
                }
            }
            reply(r, 200, try JSONEncoder().encode(peer))
        case "prepare-upload":
            guard session == nil else { throw ReceiveError(409) }
            let offer = try JSONDecoder().decode(UploadOffer.self, from: r.body)
            try validate(offer)
            let s = IncomingSession(request: r, files: offer.files)
            session = s
            r.waiting = true
            r.deadline = s.idle
            r.body = Data()
            report(.offered(id: s.id, host: r.host, alias: offer.info.alias,
                            files: offer.files.values.sorted { $0.fileName < $1.fileName }))
            // Notice a disconnect while the user is deciding, without accepting another request.
            read(r)
        case "upload":
            guard let s = session, let upload = r.upload else { throw ReceiveError(403) }
            let url = try upload.commit()
            r.upload = nil
            s.completed += 1
            reply(r, 200)
            report(.received(file: upload.file, url: url))
            if s.completed == s.files.count {
                session = nil
                report(.finished)
            }
        case "cancel":
            guard let s = session, s.host == r.host, let grant = s.grant,
                  r.query["sessionId"] == grant.sessionId else { throw ReceiveError(403) }
            abort("cancelled", status: 403)
            reply(r, 200)
        default: throw ReceiveError(404)
        }
    }

    private func validate(_ offer: UploadOffer) throws {
        guard let directory else { throw ReceiveError(403) }
        func clean(_ value: String, _ limit: Int) -> Bool {
            !value.isEmpty && value.utf8.count <= limit &&
                value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
                value.unicodeScalars.allSatisfy {
                    !CharacterSet.controlCharacters.contains($0) &&
                        !CharacterSet.newlines.contains($0) && !$0.properties.isBidiControl
                }
        }
        guard clean(offer.info.alias, 256), clean(offer.info.fingerprint, 256),
              !offer.files.isEmpty, offer.files.count <= LANLimits.fileCount else { throw ReceiveError() }
        try directory.verify()
        var budget = LANLimits.totalBytes
        var names = Set<String>()
        for (id, f) in offer.files {
            let name = f.fileName
            guard clean(id, 256), id.utf8.elementsEqual(f.id.utf8), clean(name, 255),
                  clean(f.fileType, 256), name.utf8.first != 46, name.utf8.last != 46,
                  !name.utf8.contains(where: { $0 == 47 || $0 == 92 || $0 == 58 }),
                  names.insert(name.lowercased()).inserted else { throw ReceiveError() }
            guard (0...budget).contains(f.size) else { throw ReceiveError(413) }
            budget -= f.size
            if let digest = f.sha256 {
                guard digest.utf8.count == 64, digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                    throw ReceiveError()
                }
            }
            // Check for collisions only after consent, before issuing any upload tokens.
        }
    }

    func decide(_ id: UUID, accept: Bool) {
        guard let directory, let s = session, s.id == id, s.grant == nil,
              let r = requests[s.offerID], !r.replying else { return }
        guard uptime() < s.idle else { abort("timeout", status: 408); return }
        guard accept else { abort("declined", status: 403); return }
        do {
            try directory.verify()
            for f in s.files.values { try directory.available(f.fileName) }
            let grant = UploadGrant(sessionId: UUID().uuidString, files: s.files.mapValues { _ in UUID().uuidString })
            let data = try JSONEncoder().encode(grant)
            s.grant = grant
            s.idle = uptime() + 120
            reply(r, 200, data)
        } catch let failure as ReceiveError {
            abort(failure.code, status: failure.status)
        } catch {
            abort("storage", status: 500)
        }
    }

    private func reply(_ r: IncomingRequest, _ status: Int, _ data: Data = Data()) {
        guard !r.replying else { return }
        r.replying = true
        r.deadline = uptime() + 10
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found",
                      405: "Method Not Allowed", 408: "Request Timeout", 409: "Conflict",
                      411: "Length Required", 413: "Payload Too Large", 417: "Expectation Failed"][status]
            ?? "Internal Server Error"
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: \(data.count)\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n"
        let id = r.id
        r.connection.send(content: Data(header.utf8) + data, contentContext: .finalMessage,
                          isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.lost(id) } else { self?.close(id) }
        })
    }
}
