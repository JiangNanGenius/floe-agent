// SPDX-License-Identifier: MPL-2.0

import Foundation
import Network

struct MacWebRequest {
    let method: String
    let path: String
    let authorization: String?
    let body: Data

    static let headLimit = 12 * 1024
    static let bodyLimit = 64 * 1024

    /// Exactly one HTTP/1.1 request. No URL normalization, chunk decoding or pipelining.
    static func parse(_ data: Data, port: UInt16) throws -> Self? {
        guard data.count <= headLimit + bodyLimit else { throw MacWebError.large }
        guard let divider = data.range(of: Data("\r\n\r\n".utf8)) else {
            if data.count >= headLimit { throw MacWebError.large }
            return nil
        }
        guard divider.upperBound <= headLimit,
              let raw = String(data: data[..<divider.lowerBound], encoding: .utf8) else { throw MacWebError.bad }
        var lines = raw.components(separatedBy: "\r\n")
        let first = lines.removeFirst().components(separatedBy: " ")
        guard first.count == 3, first[2] == "HTTP/1.1", ["GET","POST"].contains(first[0]),
              first[1].hasPrefix("/"), first[1].utf8.count <= 160, lines.count <= 64 else { throw MacWebError.bad }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line[..<colon].utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                      (48...57).contains($0) || $0 == 45 }),
                  line.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }) else { throw MacWebError.bad }
            let key = line[..<colon].lowercased()
            guard headers[key] == nil else { throw MacWebError.bad }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let host = "127.0.0.1:\(port)"
        guard headers["host"] == host, headers["origin"].map({ $0 == "http://" + host }) ?? true
        else { throw MacWebError.forbidden }
        guard headers["transfer-encoding"] == nil, headers["content-encoding"] == nil,
              headers["expect"] == nil, headers["upgrade"] == nil else { throw MacWebError.bad }
        let len = headers["content-length"] ?? "0"
        guard len.utf8.allSatisfy({ (48...57).contains($0) }), let size = Int(len) else { throw MacWebError.bad }
        guard size <= bodyLimit else { throw MacWebError.large }
        if first[0] == "POST" {
            let parts = headers["content-type"]?.lowercased().components(separatedBy: ";")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts == ["application/json"] || parts == ["application/json","charset=utf-8"]
            else { throw MacWebError.media }
            guard size > 0 else { throw MacWebError.bad }
        } else if size != 0 { throw MacWebError.bad }
        let end = divider.upperBound + size
        if data.count < end { return nil }
        guard data.count == end else { throw MacWebError.bad }
        return Self(method: first[0], path: first[1], authorization: headers["authorization"],
                    body: data.subdata(in: divider.upperBound..<end))
    }
}

enum MacWebError: Int, Error {
    case bad = 400, unauthorized = 401, forbidden = 403, missing = 404, conflict = 409
    case large = 413, media = 415, busy = 429, unavailable = 503
}

struct MacWebReply {
    let status: Int
    let mime: String
    let data: Data

    static func json<T: Encodable>(_ value: T) throws -> Self {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 1024 * 1024 else { throw MacWebError.large }
        return .init(status: 200, mime: "application/json; charset=utf-8", data: data)
    }

    static func failure(_ failure: MacWebError) -> Self {
        let zh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let message = switch failure {
        case .unauthorized: zh ? "请从 Mac 重新打开网页。" : "Open the page again from your Mac."
        case .forbidden: zh ? "没有访问权限。" : "Access denied."
        case .conflict: zh ? "任务状态已变更。" : "Task state changed."
        case .busy: zh ? "请稍后重试。" : "Try again later."
        case .unavailable: zh ? "请在 Mac 检查项目与模型配置。" : "Check project and model settings on the Mac."
        default: zh ? "请求无效。" : "Invalid request."
        }
        return .init(status: failure.rawValue, mime: "application/json; charset=utf-8",
                     data: (try? JSONEncoder().encode(["error": message])) ?? Data())
    }

    var wire: Data {
        let csp = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; base-uri 'none'; object-src 'none'; frame-ancestors 'none'; form-action 'none'"
        let headers = [
            "HTTP/1.1 \(status) " + (status == 200 ? "OK" : "Error"),
            "Content-Type: \(mime)", "Content-Length: \(data.count)", "Connection: close",
            "Cache-Control: no-store", "X-Content-Type-Options: nosniff", "Referrer-Policy: no-referrer",
            "Content-Security-Policy: \(csp)", "X-Frame-Options: DENY", "Cross-Origin-Resource-Policy: same-origin"
        ]
        return Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8) + data
    }
}

/// Never share a listener or authority with the Bridge RPC endpoint.
@MainActor final class MacWebServer {
    private let listener: NWListener
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var stopped = false
    private(set) var port: UInt16?
    private let handle: @MainActor (MacWebRequest) async throws -> MacWebReply

    init(handle: @escaping @MainActor (MacWebRequest) async throws -> MacWebReply) throws {
        self.handle = handle
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start(changed: @escaping @MainActor @Sendable (UInt16?) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Task { @MainActor in
                    guard let self, !self.stopped else { return }
                    self.port = self.listener.port?.rawValue
                    changed(self.port)
                }
            case .failed, .waiting:
                Task { @MainActor in if self?.stopped == false { changed(nil) } }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [connection] in
                guard let self, !self.stopped, self.clients.count < 16 else { connection.cancel(); return }
                self.clients[ObjectIdentifier(connection)] = connection
                connection.start(queue: .main)
                self.receive(connection, Data())
                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self, weak connection] in
                    if let connection { self?.close(connection) }
                }
            }
        }
        listener.start(queue: .main)
    }

    func stop() {
        stopped = true
        listener.cancel()
        port = nil
        for connection in clients.values { connection.forceCancel() }
        clients.removeAll()
    }

    private func close(_ connection: NWConnection) {
        clients.removeValue(forKey: ObjectIdentifier(connection))?.cancel()
    }

    private func receive(_ connection: NWConnection, _ prior: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] bytes, _, done, error in
            Task { @MainActor in
                guard let self, let port = self.port, self.clients[ObjectIdentifier(connection)] != nil else { return }
                guard error == nil, let bytes, !bytes.isEmpty else { self.close(connection); return }
                let reply: MacWebReply
                do {
                    let buffer = prior + bytes
                    guard let request = try MacWebRequest.parse(buffer, port: port) else {
                        if done { throw MacWebError.bad }
                        self.receive(connection, buffer)
                        return
                    }
                    reply = try await self.handle(request)
                } catch { reply = .failure(error as? MacWebError ?? .unavailable) }
                guard !self.stopped, self.clients[ObjectIdentifier(connection)] != nil else { return }
                connection.send(content: reply.wire, completion: .contentProcessed { [weak self] _ in
                    Task { @MainActor in self?.close(connection) }
                })
            }
        }
    }
}
