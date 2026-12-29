// SPDX-License-Identifier: MPL-2.0
import Darwin
import Foundation
import Network
import XCTest
#if canImport(FloeApp)
@testable import FloeApp
#endif

// Loopback only. The listener's TLS identity is exercised by the app-level test.
final class LANReceiverTests: XCTestCase {
    private let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

    func testConfirmationChunkedAndReplay() throws {
        let lab = try Lab()
        defer { lab.stop() }
        let info = try lab.call("info", method: "GET")
        XCTAssertEqual(info.code, 200)
        XCTAssertEqual(try JSONDecoder().decode(LANPeer.self, from: info.body), lab.peer)
        XCTAssertEqual(try lab.call("register", body: lab.senderJSON).code, 200)
        let files = [lab.file("a +&=中", "原件.txt", 3, abc), lab.file("b", "空.bin", 0)]
        let pending = try lab.offer(files)
        let id = try lab.events.offer()
        lab.receiver.decide(id: UUID(), accept: true)
        XCTAssertEqual(try lab.offer(files).response().code, 409)
        XCTAssertFalse(pending.hasResponse())
        XCTAssertEqual(try lab.names(), [])
        lab.receiver.decide(id: id, accept: true)
        lab.receiver.decide(id: id, accept: false)
        let grant = try pending.grant()
        let path = try grant.upload(files[0].id)
        lab.events.host = "127.0.0.2"
        XCTAssertEqual(try lab.call(path, body: Data("abc".utf8)).code, 403)
        lab.events.host = "127.0.0.1"
        XCTAssertEqual(try lab.call(path + "x", body: Data("abc".utf8)).code, 403)
        XCTAssertEqual(try lab.call(path + "&fileId=b").code, 400)
        let upload = try lab.send(path, framing: "Transfer-Encoding: chunked", body: Data("1\r\na\r\n2\r\nb".utf8))
        try lab.waitForStaging()
        XCTAssertEqual(try lab.call(path, body: Data("abc".utf8)).code, 409)
        try upload.write(Data("c\r\n0\r\n\r\n".utf8))
        XCTAssertEqual(try upload.response().code, 200)
        XCTAssertEqual(try lab.call(path, body: Data("abc".utf8)).code, 409)
        XCTAssertEqual(try lab.call(grant.upload("b")).code, 200)
        try lab.events.wait { $0.finished == 1 }
        XCTAssertEqual(try lab.names(), ["原件.txt", "空.bin"].sorted())
        XCTAssertEqual(try lab.data("原件.txt"), Data("abc".utf8))
        XCTAssertEqual(try lab.data("空.bin"), Data())
        XCTAssertEqual(try lab.call(path, body: Data("abc".utf8)).code, 403)
        XCTAssertEqual(lab.events.snapshot.received, ["原件.txt", "空.bin"])
        XCTAssertEqual(lab.events.snapshot.failures, [])
    }

    func testDeclineLimitsAndNoOverwrite() throws {
        let lab = try Lab()
        defer { lab.stop() }
        for name in ["../x", "a/\u{301}b", "/x", "d\\x", ".", ".hidden", "x:y", "x\u{202E}a"] {
            XCTAssertEqual(try lab.offer([lab.file("f", name, 3)]).response().code, 400)
        }
        XCTAssertEqual(try lab.offer([lab.file("x","x", LANLimits.totalBytes),
                                      lab.file("y","y",1)]).response().code, 413)
        XCTAssertEqual(try lab.offer((0...LANLimits.fileCount).map { lab.file("\($0)", "\($0)", 0) }).response().code, 400)
        XCTAssertEqual(try lab.offer([lab.file("x","Doc",1),lab.file("y","doc",1)]).response().code, 400)
        let files = [lab.file("a", "note", 3)]
        let pending = try lab.offer(files)
        let old = try lab.events.offer()
        lab.receiver.decide(id: old, accept: false)
        XCTAssertEqual(try pending.response().code, 403)
        let grant = try lab.accept(files, number: 2)
        lab.receiver.decide(id: old, accept: true)
        try Data("old".utf8).write(to: lab.folder.appendingPathComponent("note"))
        XCTAssertEqual(try lab.call(grant.upload("a"), body: Data("abc".utf8)).code, 409)
        try lab.events.wait { $0.failures.count == 2 }
        XCTAssertEqual(lab.events.snapshot.failures, ["declined", "exists"])
        XCTAssertEqual(try lab.data("note"), Data("old".utf8))
        XCTAssertEqual(try lab.names(), ["note"])
    }

    func testDigestFramingAndCancellation() throws {
        let lab = try Lab()
        defer { lab.stop() }
        let first = lab.file("a", "a", 3, abc)
        let one = try lab.accept([first])
        XCTAssertEqual(try lab.call(one.upload("a"), body: Data("bad".utf8)).code, 400)
        let two = try lab.accept([first], number: 2)
        XCTAssertEqual(try lab.send(two.upload("a"), framing: "Transfer-Encoding: chunked",
                                    body: Data("4\r\nabcd\r\n0\r\n\r\n".utf8)).response().code, 413)
        let three = try lab.accept([first, lab.file("b", "b", 800_000)], number: 3)
        XCTAssertEqual(try lab.call(three.upload("a"), body: Data("abc".utf8)).code, 200)
        XCTAssertEqual(try lab.call("cancel?sessionId=" + one.sessionId).code, 403)
        let partial = try lab.send(three.upload("b"), framing: "Content-Length: 800000",
                                   body: Data(repeating: 2, count: 8192))
        try lab.waitForStaging()
        XCTAssertEqual(try lab.call("cancel?sessionId=" + three.sessionId).code, 200)
        XCTAssertEqual(try partial.response().code, 403)
        XCTAssertEqual(try lab.names(), ["a"])
        XCTAssertEqual(try lab.data("a"), Data("abc".utf8))
        XCTAssertEqual(lab.events.snapshot.failures, ["checksum", "size", "cancelled"])
        XCTAssertEqual(lab.events.snapshot.finished, 0)
    }

    func testLateCollisionAndStop() throws {
        let lab = try Lab()
        defer { lab.stop() }
        let grant = try lab.accept([lab.file("x", "x", 6)])
        let a = try lab.send(grant.upload("x"), framing: "Content-Length: 6", body: Data("abc".utf8))
        try lab.waitForStaging()
        try Data("old".utf8).write(to: lab.folder.appendingPathComponent("x"))
        try a.write(Data("def".utf8))
        XCTAssertEqual(try a.response().code, 409)
        let next = try lab.accept([lab.file("y","y",9)], number: 2)
        let b = try lab.send(next.upload("y"), framing: "Content-Length: 9", body: Data("part".utf8))
        try lab.waitForStaging()
        lab.receiver.stop()
        try lab.events.wait { $0.failures.count == 2 }
        withExtendedLifetime(b) {}
        XCTAssertEqual(try lab.names(), ["x"])
        XCTAssertEqual(try lab.data("x"), Data("old".utf8))
        XCTAssertEqual(lab.events.snapshot.failures, ["exists", "stopped"])
    }

    func testDisconnectAndInvalidLengthInvalidateOnlyTheirSession() throws {
        let lab = try Lab()
        defer { lab.stop() }
        let payload = Data(repeating: 0xA5, count: 256 * 1024 + 1)
        let files = [lab.file("a", "x", Int64(payload.count))]
        let one = try lab.accept(files)
        XCTAssertEqual(try lab.call(one.upload("a"), body: Data([1])).code, 400)
        XCTAssertEqual(try lab.call(one.upload("a")).code, 403)
        let two = try lab.accept(files, number: 2)
        let partial = try lab.send(two.upload("a"), framing: "Content-Length: \(payload.count)",
                                   body: payload.prefix(7))
        try lab.waitForStaging()
        XCTAssertEqual(shutdown(partial.fd, SHUT_WR), 0)
        try lab.events.wait { $0.failures.count == 2 }
        XCTAssertEqual(lab.events.snapshot.failures, ["size", "disconnected"])
        XCTAssertEqual(try lab.names(), [])
        let three = try lab.accept(files, number: 3)
        XCTAssertEqual(try lab.call(three.upload("a"), body: payload).code, 200)
        try lab.events.wait { $0.finished == 1 }
        XCTAssertEqual(try lab.data("x"), payload)
        XCTAssertEqual(lab.events.snapshot.received, ["x"])
    }

    func testChangedDirectoryNeverPublishes() throws {
        let lab = try Lab()
        defer { lab.stop() }
        let grant = try lab.accept([lab.file("a", "x", 2)])
        let upload = try lab.send(grant.upload("a"), framing: "Content-Length: 2", body: Data([1]))
        try lab.waitForStaging()
        let old = lab.folder.appendingPathExtension("old")
        let fm = FileManager.default
        try fm.moveItem(at: lab.folder, to: old)
        defer { try? fm.removeItem(at: old) }
        try fm.createDirectory(at: lab.folder, withIntermediateDirectories: false)
        try upload.write(Data([2]))
        XCTAssertEqual(try upload.response().code, 500)
        try lab.events.wait { $0.failures == ["storage"] }
        XCTAssertEqual(try lab.names(), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: old.path), [])
        XCTAssertEqual(lab.events.snapshot.received, [])
    }
}

private enum LabError: Error { case io, timeout, badResponse }
private struct Grant: Decodable {
    let sessionId: String
    let files: [String: String]
    func upload(_ id: String) throws -> String {
        let key = try XCTUnwrap(id.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        return "upload?sessionId=\(sessionId)&fileId=\(key)&token=" + (try XCTUnwrap(files[id]))
    }
}

private final class Events: @unchecked Sendable {
    struct State {
        var offers = [UUID]()
        var failures = [String]()
        var received = [String]()
        var finished = 0
        var host = "127.0.0.1"
    }
    private let lock = NSCondition()
    private var state = State()
    var snapshot: State { lock.withLock { state } }
    var host: String {
        get { snapshot.host }
        set { lock.withLock { state.host = newValue } }
    }
    func record(_ event: LANEvent) {
        lock.withLock {
            switch event {
            case .offered(let id, _, _, _): state.offers.append(id)
            case .failed(let code): state.failures.append(code)
            case .received(_, let url): state.received.append(url.lastPathComponent)
            case .finished: state.finished += 1
            case .progress: break
            }
            lock.broadcast()
        }
    }
    func wait(_ condition: (State) -> Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(4)
        while !condition(state) {
            guard lock.wait(until: deadline) else { throw LabError.timeout }
        }
    }
    func offer(_ number: Int = 1) throws -> UUID {
        try wait { $0.offers.count >= number }
        return snapshot.offers[number - 1]
    }
}

private final class Lab {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let events = Events()
    let listener: NWListener
    let receiver: LANReceiver
    let port: UInt16
    let peer = LANPeer(alias: "Lab", version: "2.0", fingerprint: String(repeating: "a", count: 64),
                       port: 53317, deviceModel: nil, deviceType: "desktop", protocol: "https")
    let senderJSON = Data(#"{"alias":"Example","fingerprint":"synthetic"}"#.utf8)

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        receiver = LANReceiver(peer: peer, directory: folder) { [events] in events.record($0) }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [events, receiver] in receiver.handle($0, host: events.host) }
        listener.start(queue: DispatchQueue(label: "Floe.test.receive"))
        guard ready.wait(timeout: .now() + 4) == .success, let value = listener.port else {
            listener.cancel()
            receiver.stop()
            try? FileManager.default.removeItem(at: folder)
            throw LabError.timeout
        }
        port = value.rawValue
    }

    func stop() {
        listener.cancel()
        receiver.stop()
        try? FileManager.default.removeItem(at: folder)
    }
    func file(_ id: String, _ name: String, _ size: Int64, _ digest: String? = nil) -> LANFile {
        LANFile(id: id, fileName: name, size: size, fileType: "application/octet-stream", sha256: digest)
    }
    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
    func data(_ name: String) throws -> Data { try Data(contentsOf: folder.appendingPathComponent(name)) }
    func waitForStaging() throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if try names().contains(where: { $0.hasSuffix(".part") }) { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
        throw LabError.timeout
    }
    func offer(_ files: [LANFile]) throws -> Client {
        struct Offer: Encodable { let info: [String: String]; let files: [String: LANFile] }
        let info = ["alias": "Example", "fingerprint": "synthetic"]
        let request = Offer(info: info, files: Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) }))
        return try send("prepare-upload", body: JSONEncoder().encode(request))
    }
    func accept(_ files: [LANFile], number: Int = 1) throws -> Grant {
        let client = try offer(files)
        receiver.decide(id: try events.offer(number), accept: true)
        return try client.grant()
    }
    func call(_ path: String, method: String = "POST", body: Data = Data()) throws -> (code: Int, body: Data) {
        try send(path, method: method, body: body).response()
    }
    func send(_ path: String, method: String = "POST", framing: String? = nil, body: Data) throws -> Client {
        let c = try Client(port)
        let frame = framing ?? "Content-Length: \(body.count)"
        try c.write(Data("\(method) /api/localsend/v2/\(path) HTTP/1.1\r\nHost: localhost\r\n\(frame)\r\n\r\n".utf8) + body)
        return c
    }
}

private final class Client {
    let fd: Int32
    init(_ port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LabError.io }
        var noSignal: Int32 = 1
        var wait = timeval(tv_sec: 5, tv_usec: 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, 4) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size)) == 0,
              withUnsafePointer(to: &addr, { p in
                  p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
              }) == 0 else { throw LabError.io }
    }
    deinit { close(fd) }
    func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                guard n > 0 else { throw LabError.io }
                sent += n
            }
        }
    }
    func hasResponse() -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&p, 1, 100) > 0
    }
    func grant() throws -> Grant {
        let result = try response()
        XCTAssertEqual(result.code, 200)
        return try JSONDecoder().decode(Grant.self, from: result.body)
    }
    func response() throws -> (code: Int, body: Data) {
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while data.count < 16384 {
            let count = recv(fd, &bytes, 4096, 0)
            guard count >= 0 else { throw LabError.io }
            if count == 0 { break }
            data.append(contentsOf: bytes.prefix(count))
        }
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let code = Int(String(decoding: data[..<end.lowerBound], as: UTF8.self).split(separator: " ")[1])
        else { throw LabError.badResponse }
        return (code, Data(data[end.upperBound...]))
    }
}

#if LAN_RECEIVER_CHECK
@main enum LANReceiverCheck {
    static func main() {
        let suite = LANReceiverTests.defaultTestSuite
        suite.run()
        guard let run = suite.testRun, run.executionCount == 6, run.hasSucceeded else { exit(1) }
        print("LAN_RECEIVER_OK \(run.executionCount)")
    }
}
#endif
