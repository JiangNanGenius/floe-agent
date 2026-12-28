// SPDX-License-Identifier: MPL-2.0
#if os(macOS) && canImport(Sparkle)
import Foundation
import CryptoKit
import Network
import Synchronization
import Sparkle

enum BridgeUpdateSource: String, CaseIterable, Sendable {
    case automatic, github, ghProxy, ghFast

    var title: String {
        switch self {
        case .automatic: Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "自动切换" : "Automatic"
        case .github: "GitHub"
        case .ghProxy: "gh-proxy.com"
        case .ghFast: "ghfast.top"
        }
    }
}

/// Only first-party metadata determines the version, enclosure and signature.
/// A byte mirror never gets to supply metadata, a verification key or headers.
struct BridgeUpdateTransfer: Sendable {
    static let repository = "JiangNanGenius/floe-agent"
    static let canonicalFeed = "https://raw.githubusercontent.com/\(repository)/main/appcast.xml"
    static let alternateFeed = "https://api.github.com/repos/\(repository)/contents/appcast.xml?ref=main"
    enum Failure: Error { case invalidResponse, invalidSignature, permission, exhausted }
    struct Package: Sendable {
        let length: Int
        let signature: Data
        let publicKey: Data
        let digest: String?

        func verify(_ data: Data) throws {
            guard data.count == length,
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
                  key.isValidSignature(signature, for: data) else { throw Failure.invalidSignature }
            if let digest, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() != digest {
                throw Failure.invalidSignature
            }
        }
    }

    let sources: [URL]
    let package: Package?
    var limit: Int { package?.length ?? 2_097_152 }

    static func feed() -> Self {
        Self(sources: [canonicalFeed, alternateFeed, canonicalFeed].compactMap(URL.init(string:)), package: nil)
    }

    @MainActor
    static func archive(item: SUAppcastItem, choice: BridgeUpdateSource, key: Data) throws -> Self {
        let version = item.displayVersionString
        guard let url = item.fileURL, let build = UInt64(item.versionString),
              let current = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
              let installed = UInt64(current), build > installed,
              let enclosure = item.propertiesDictionary["enclosure"] as? [String: Any],
              let value = enclosure["sparkle:edSignature"] as? String,
              let signature = Data(base64Encoded: value), signature.count == 64, key.count == 32,
              item.contentLength > 0, item.contentLength <= 536_870_912 else { throw Failure.invalidResponse }
        let package = Package(length: Int(item.contentLength), signature: signature, publicKey: key,
                              digest: enclosure["sha256"] as? String)
        #if FLOE_OTA_REHEARSAL
        if url.host == "127.0.0.1", url.path == "/updated.dmg" {
            return Self(sources: [url.deletingLastPathComponent().appendingPathComponent("broken.dmg"), url], package: package)
        }
        #endif
        guard version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              url.absoluteString == "https://github.com/\(repository)/releases/download/floe-mac-v\(version)/Floe-Agent-\(version).dmg"
        else { throw Failure.invalidResponse }
        let order: [BridgeUpdateSource] = choice == .automatic ? [.github, .ghProxy, .ghFast, .github] : [choice]
        let sources = order.compactMap { source in
            source == .github ? url : URL(string: "https://\(source.title)/" + url.absoluteString)
        }
        return Self(sources: sources, package: package)
    }

    func load(fetch: @Sendable (URL, Int) async throws -> Data = BridgeUpdateRequest.fetch) async throws -> Data {
        var last: Error = Failure.exhausted
        for url in sources {
            try Task.checkCancellation()
            do {
                let bytes = try await fetch(url, limit)
                try Task.checkCancellation()
                if let package { try package.verify(bytes) }
                else { try Self.validateFeed(bytes) }
                try Task.checkCancellation()
                return bytes
            } catch {
                try Task.checkCancellation()
                let problem = error as NSError
                if error is CancellationError || error as? Failure == .permission ||
                    problem.domain == NSCocoaErrorDomain ||
                    (problem.domain == NSURLErrorDomain && [
                        URLError.cancelled, .userCancelledAuthentication, .userAuthenticationRequired,
                        .noPermissionsToReadFile, .cannotCreateFile, .cannotWriteToFile, .dataNotAllowed
                    ].contains(URLError.Code(rawValue: problem.code))) { throw error }
                last = error
            }
        }
        throw last
    }

    static func validateFeed(_ bytes: Data) throws {
        guard !bytes.isEmpty, bytes.count <= 2_097_152,
              let text = String(data: bytes, encoding: .utf8), !text.contains("<!DOCTYPE"),
              !text.contains("<!ENTITY"),
              let root = (try? XMLDocument(data: bytes, options: .nodeLoadExternalEntitiesNever))?.rootElement(),
              root.name == "rss", let first = root.elements(forName: "channel").first?.elements(forName: "item").first,
              let version = first.elements(forName: "sparkle:version").first?.stringValue, UInt64(version) != nil,
              let asset = first.elements(forName: "enclosure").first,
              let sig = asset.attribute(forName: "sparkle:edSignature")?.stringValue, Data(base64Encoded: sig)?.count == 64,
              let length = asset.attribute(forName: "length")?.stringValue, (Int(length) ?? 0) > 0,
              let link = asset.attribute(forName: "url")?.stringValue else { throw Failure.invalidResponse }
        #if FLOE_OTA_REHEARSAL
        if URL(string: link)?.host == "127.0.0.1" { return }
        #endif
        guard let versionName = first.elements(forName: "sparkle:shortVersionString").first?.stringValue,
              link == "https://github.com/\(repository)/releases/download/floe-mac-v\(versionName)/Floe-Agent-\(versionName).dmg"
        else { throw Failure.invalidResponse }
    }
}

/// A new, anonymous session per attempt. No cross-origin replay, cookie or resume data.
private final class BridgeUpdateRequest: NSObject, URLSessionDownloadDelegate, Sendable {
    let limit: Int
    private let oversized = Mutex(false)
    init(limit: Int) { self.limit = limit }

    static func fetch(_ url: URL, limit: Int) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = limit <= 2_097_152 ? 20 : 360
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        let guardrails = BridgeUpdateRequest(limit: limit)
        let session = URLSession(configuration: config, delegate: guardrails, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        if url.host == "api.github.com" {
            request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        }
        let file: URL
        let response: URLResponse
        do { (file, response) = try await session.download(for: request, delegate: guardrails) }
        catch {
            if guardrails.oversized.withLock({ $0 }) { throw BridgeUpdateTransfer.Failure.invalidResponse }
            throw error
        }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse else { throw BridgeUpdateTransfer.Failure.invalidResponse }
        if [401, 407].contains(http.statusCode) { throw BridgeUpdateTransfer.Failure.permission }
        guard http.statusCode == 200, http.mimeType != "text/html",
              let count = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, count > 0, count <= limit,
              (http.expectedContentLength < 0 || http.expectedContentLength == count ||
               http.value(forHTTPHeaderField: "Content-Encoding") != nil) else {
            throw BridgeUpdateTransfer.Failure.invalidResponse
        }
        return try Data(contentsOf: file, options: .alwaysMapped)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let origin = task.originalRequest?.url?.host
        let url = request.url
        let allowed = url?.host == origin || (origin == "github.com" && url?.host == "release-assets.githubusercontent.com")
        completionHandler(allowed && url?.scheme == "https" && url?.user == nil && url?.password == nil &&
                          (url?.port == nil || url?.port == 443) ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten total: Int64, totalBytesExpectedToWrite expected: Int64) {
        if total > limit || expected > limit {
            oversized.withLock { $0 = true }
            downloadTask.cancel()
        }
    }
}

/// Sparkle accepts only HTTP(S), not a prepared file. Give one update cycle
/// a loopback-only, unguessable GET endpoint. Never accept an upstream URL
/// from the caller. Send nothing to the installer until all bytes verify.
final class BridgeUpdateDelivery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.floeagent.update.delivery", qos: .utility)
    private let listener: NWListener
    private let route: String
    private let transfer: BridgeUpdateTransfer
    // Access only on queue after start().
    private var active: NWConnection?
    private var work: Task<Void, Never>?
    private var stopped = false

    init(_ transfer: BridgeUpdateTransfer) throws {
        self.transfer = transfer
        route = "/" + UUID().uuidString + (transfer.package == nil ? "/appcast.xml" : "/Floe-Agent.dmg")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() throws -> URL {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.stopped, self.active == nil else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.read(connection, Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + .milliseconds(500)) == .success,
              let port = listener.port,
              let url = URL(string: "http://127.0.0.1:\(port.rawValue)" + route) else {
            cancel()
            throw BridgeUpdateTransfer.Failure.exhausted
        }
        return url
    }

    private func read(_ connection: NWConnection, _ partial: Data) {
        if partial.isEmpty {
            queue.asyncAfter(deadline: .now() + 3) { [weak self, weak connection] in
                if self?.active !== connection { connection?.cancel() }
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, end, error in
            guard let self, !self.stopped, self.active == nil, !end, error == nil, let data,
                  partial.count + data.count <= 16384 else { connection.cancel(); return }
            let headers = partial + data
            guard headers.range(of: Data("\r\n\r\n".utf8)) != nil else { self.read(connection, headers); return }
            let line = String(decoding: headers.prefix(1024), as: UTF8.self)
            guard line.hasPrefix("GET " + self.route + " HTTP/1.") else { connection.cancel(); return }
            self.active = connection
            self.listener.cancel()
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                self?.cancel()
            }
            self.work = Task.detached(priority: .utility) { [weak self, transfer = self.transfer] in
                do {
                    let bytes = try await transfer.load()
                    try Task.checkCancellation()
                    let mime = transfer.package == nil ? "application/xml" : "application/octet-stream"
                    try await Self.send(connection, Data("HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nContent-Length: \(bytes.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8))
                    for start in stride(from: 0, to: bytes.count, by: 262144) {
                        try Task.checkCancellation()
                        try await Self.send(connection, bytes[start..<min(start+262144, bytes.count)])
                    }
                } catch {
                    if !Task.isCancelled {
                        try? await Self.send(connection, Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                    }
                }
                self?.cancel()
            }
        }
    }

    private static func send(_ connection: NWConnection, _ bytes: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func cancel() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            work?.cancel()
            active?.cancel()
            listener.cancel()
        }
    }

    deinit { listener.cancel(); work?.cancel(); active?.cancel() }
}
#endif
