// SPDX-License-Identifier: MPL-2.0
import Foundation
import Network
import Security
import Testing
import os
#if canImport(FloeApp)
@testable import FloeApp
#endif

@Suite(.serialized)
struct LANSenderTests {
    @Test func stoppedResultsKeepNamesButNotExpiredOrChangedDevices() {
        let shown = LANDiscovery.Device(host: "192.0.2.7", port: 53317, name: "Tablet", bonjourPin: "a")
        let changed = LANDiscovery.Device(host: shown.host, port: shown.port, name: shown.name, bonjourPin: "b")
        let stopped = LANDiscovery.StoppedResults(rows: [shown], now: 10)
        #expect(stopped.current([shown], now: 99) == [shown])
        #expect(stopped.current([changed], now: 11).isEmpty)
        #expect(stopped.current([], now: 12).isEmpty)
        #expect(stopped.current([shown], now: 100).isEmpty)
        #expect(stopped.rows == [shown])
    }

    private let local = LANPeer(alias: "Sender", version: "2.0", fingerprint: String(repeating: "a", count: 64),
                                port: 53317, deviceModel: nil, deviceType: "mobile", protocol: "https")

    private func item(_ id: String, size: Int64 = 1, url: URL? = nil) -> LANOutgoing {
        LANOutgoing(file: LANFile(id: id, fileName: id + ".txt", size: size, fileType: "text/plain", sha256: nil),
                    url: url ?? URL(fileURLWithPath: "/unused/" + id))
    }

    private func reply(_ status: Int = 200, _ body: String = "") -> LANSender.Reply {
        .init(status: status, body: Data(body.utf8), fingerprint: local.fingerprint)
    }

    @Test func registerUsesTLSAndOriginalPort() throws {
        let response = reply(200, #"{"alias":"设备","version":"2.0","fingerprint":"untrusted"}"#)
        let peer = try LANSender.registration(response, port: 51234)
        #expect(peer.alias == "设备" && peer.fingerprint == local.fingerprint)
        #expect(peer.protocol == "https" && peer.port == 51234)
        for body in [#"{"alias":" "}"#, #"{"alias":"peer","protocol":"http"}"#, #"{"alias":"bad\rname"}"#] {
            #expect(throws: LANSenderError.invalidResponse) {
                try LANSender.registration(reply(200, body), port: 51234)
            }
        }
        #expect(throws: LANSenderError.invalidResponse) {
            try LANSender.registration(reply(302, #"{"alias":"redirect"}"#), port: 51234)
        }
    }

    @Test func framingAndLimits() throws {
        func bytes(_ s: String) -> Data { Data(("HTTP/1.1 200 OK\r\n" + s).utf8) }
        let chunked = bytes("Transfer-Encoding: chunked\r\n\r\n3\r\n文\r\n1\r\n!\r\n0\r\n\r\n")
        for i in 0..<chunked.count {
            let partial = try LANHTTPResponse.parse(chunked.prefix(i), eof: false)
            #expect(partial == nil)
        }
        let data = try LANHTTPResponse.parse(chunked, eof: false)?.1
        #expect(data == Data("文!".utf8))
        let empty = try LANHTTPResponse.parse(bytes("Content-Length: 0\r\n\r\n"), eof: false)
        #expect(empty?.0 == 200 && empty?.1.isEmpty == true)
        for text in ["Content-Length: 4\r\n\r\na", "Content-Length: 0\r\nContent-Length: 1\r\n\r\n",
                     "Content-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n",
                     "Content-Length: 65537\r\n\r\n", "Transfer-Encoding: chunked\r\n\r\n2\r\na"] {
            #expect(throws: LANSenderError.invalidResponse) {
                try LANHTTPResponse.parse(bytes(text), eof: true)
            }
        }
    }

    @Test func offerSubsetAndOrder() async throws {
        let recordings = OSAllocatedUnfairLock(initialState: [String]())
        let items = [item("z"), item("x"), item("a")]
        let grant = reply(200, #"{"sessionId":"s+&","files":{"a":"A/=","z":"Z?"}}"#)
        do {
            try await LANSender.transfer(items, from: local, pin: "03+&", report: { event in
                guard case .received(let file, let url) = event else { Issue.record("Unexpected event"); return }
                #expect(items.first { $0.id == file.id }?.url == url)
                recordings.withLock { $0.append(file.id) }
            }, operation: .init()) { request in
                recordings.withLock { $0.append(request.path) }
                if case .prepare(let data, _) = request {
                    struct Offer: Decodable { let info: LANPeer; let files: [String: LANFile] }
                    let offer = try JSONDecoder().decode(Offer.self, from: data)
                    #expect(offer.info == local && offer.files.count == 3)
                    #expect(offer.files["z"] == items.first?.file)
                    return grant
                }
                return reply()
            }
            Issue.record("Subset counted as full success")
        } catch { #expect(error as? LANSenderError == .partial) }
        let steps = recordings.withLock { $0 }
        #expect(steps == ["/api/localsend/v2/prepare-upload?pin=03%2B%26",
                          "/api/localsend/v2/upload?sessionId=s%2B%26&fileId=z&token=Z%3F", "z",
                          "/api/localsend/v2/upload?sessionId=s%2B%26&fileId=a&token=A%2F%3D", "a"])
    }

    @Test func validationBeforeOffer() async {
        for items in [[], [item("a"), item("a")], [item("x", size: -1)], [item("x", size: LANLimits.totalBytes), item("y")],
                      [item("../a")], (0...LANLimits.fileCount).map { item(String($0)) }] {
            do {
                try await LANSender.transfer(items, from: local, pin: nil, report: { _ in Issue.record("Unexpected event") },
                                            operation: .init()) { _ in
                    Issue.record("Invalid offer sent")
                    return reply()
                }
                Issue.record("Invalid offer accepted")
            } catch { #expect(error as? LANSenderError == .invalidFiles) }
        }
    }

    @Test func prepareFailureNeverSendsBytes() async {
        let errors: [Int: LANSenderError] = [401: .pinRequired, 403: .declined, 204: .declined, 409: .busy,
                                             429: .rateLimited, 307: .invalidResponse, 200: .invalidResponse]
        for (code, expected) in errors {
            let count = OSAllocatedUnfairLock(initialState: 0)
            do {
                try await LANSender.transfer([item("a")], from: local, pin: nil,
                                            report: { _ in Issue.record("Unexpected event") }, operation: .init()) { request in
                    #expect(request.path == "/api/localsend/v2/prepare-upload")
                    count.withLock { $0 += 1 }
                    return reply(code)
                }
                Issue.record("Unexpected acceptance")
            } catch { #expect(error as? LANSenderError == expected) }
            #expect(count.withLock { $0 } == 1)
        }
    }

    @Test func badGrantOrCancellationClosesOnlyOriginalSession() async {
        for cancel in [true, false] {
            let op = LANSender.Operation()
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            do {
                try await LANSender.transfer([item("a")], from: local, pin: nil,
                                            report: { _ in Issue.record("Unexpected event") }, operation: op) { request in
                    calls.withLock { $0.append(request.path) }
                    if case .prepare = request, cancel { op.cancel() }
                    return reply(200, #"{"sessionId":"01/2","files":{"a":"A","other":"B"}}"#)
                }
                Issue.record("Unexpected acceptance")
            } catch {
                #expect(error as? LANSenderError == (cancel ? .cancelled : .invalidResponse))
            }
            #expect(calls.withLock { $0 } == ["/api/localsend/v2/prepare-upload", "/api/localsend/v2/cancel?sessionId=01%2F2"])
        }
    }

    @Test func boundedFileAndNoSymlink() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let link = url.appendingPathExtension("link")
        let bytes = Data(repeating: 5, count: 131075)
        try bytes.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        defer { try? FileManager.default.removeItem(at: link) }
        let size = Int64(bytes.count)
        #expect(throws: LANSenderError.invalidFiles) { try LANUploadStream(item("a", size: size, url: link)) }
        #expect(throws: LANSenderError.invalidFiles) { try LANUploadStream(item("a", size: size - 1, url: url)) }
        let stream = try LANUploadStream(item("a", size: size, url: url))
        let first = try stream.next()
        #expect(first?.count == 131072)
        try FileHandle(forWritingTo: url).truncate(atOffset: 1)
        #expect(throws: LANSenderError.invalidFiles) { try stream.next() }
    }

    @Test func loopbackTLSAndPinnedUpload() async throws {
        let source = try LANIdentity()
        let destination = try LANIdentity()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0x81, count: 270123)
        let url = root.appendingPathComponent("synthetic.bin")
        try bytes.write(to: url, options: .withoutOverwriting)
        let offered = item("sample", size: Int64(bytes.count), url: url)
        let receiverBox = OSAllocatedUnfairLock<LANReceiver?>(initialState: nil)
        let offers = OSAllocatedUnfairLock(initialState: 0)
        let receiver = LANReceiver(peer: destination.info(port: 53317), directory: root) { event in
            if case .offered(let id, _, _, _) = event {
                offers.withLock { $0 += 1 }
                receiverBox.withLock { $0 }?.decide(id: id, accept: true)
            }
        }
        receiverBox.withLock { $0 = receiver }
        defer {
            receiver.stop()
            receiverBox.withLock { $0 = nil }
        }
        let tls = NWProtocolTLS.Options()
        let localID = try #require(sec_identity_create(destination.identity))
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, localID)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let boundPort = OSAllocatedUnfairLock<Int?>(initialState: nil)
        listener.stateUpdateHandler = { [weak listener] state in
            if case .ready = state, let port = listener?.port, port.rawValue > 0 {
                boundPort.withLock { $0 = Int(port.rawValue) }
            }
        }
        listener.newConnectionHandler = { connection in
            receiver.handle(connection, host: "127.0.0.1")
        }
        listener.start(queue: DispatchQueue(label: "test.lan.sender.loopback"))
        defer { listener.cancel() }
        let limit = ContinuousClock.now + .seconds(3)
        while boundPort.withLock({ $0 == nil }) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        let port = try #require(boundPort.withLock { $0 })
        let sender = LANSender(peer: source.info(port: 53317), identity: source.identity,
                               host: "127.0.0.1", port: port)
        let target = try await sender.register()
        #expect(target.fingerprint == destination.fingerprint && target.port == port)
        do {
            try await sender.send([offered], to: source.info(port: port), pin: nil) { _ in
                Issue.record("Unpinned transfer reported progress")
            }
            Issue.record("Unpinned transfer accepted")
        } catch { #expect(error as? LANSenderError == .certificateChanged) }
        #expect(offers.withLock { $0 } == 0)
        let events = OSAllocatedUnfairLock(initialState: [String]())
        try await sender.send([offered], to: target, pin: nil) { event in
            switch event {
            case .progress(let p): events.withLock { $0.append(String(p.bytes)) }
            case .received(let file, let staged):
                #expect(file == offered.file && staged == url)
                events.withLock { $0.append("received") }
            case .finished: events.withLock { $0.append("finished") }
            default: Issue.record("Unexpected sender event")
            }
        }
        #expect(offers.withLock { $0 } == 1)
        #expect(events.withLock { $0 } == ["131072", "262144", "270123", "received", "finished"])
        let actual = try Data(contentsOf: root.appendingPathComponent(offered.file.fileName))
        #expect(actual == bytes)
    }
}
