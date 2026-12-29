// SPDX-License-Identifier: MPL-2.0
// Compile with the production LAN{Network,Storage,Sender,Receiver,Identity,TransferTypes} sources.
import Foundation
import Network
import os

@main enum LANRoundTrip {
    static func main() async throws {
        let net = LANInterface(name: "en0", address: "192.168.12.2", mask: 0xffffff00)
        precondition(net.accepts("192.168.12.4"))
        for name in ["127.0.0.1", "0.0.0.0", "192.168.12.2", "192.168.12.255", "192.168.13.1", "10.0.0.3", "example.invalid"] {
            precondition(!net.accepts(name))
        }
        let root = try LANStorage.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: false)
        let files = [root.appendingPathComponent("收发 🎁.txt"), root.appendingPathComponent("empty.txt")]
        let expected = [Data(String(repeating: "Floe 你好", count: 60000).utf8), Data()]
        for (file, data) in zip(files, expected) { try data.write(to: file) }
        let originals = try LANStorage.stage(files.map { .init($0) }, into: root, used: 0)
        try Data("replaced".utf8).write(to: files[0], options: .atomic)
        let server = try LANIdentity(), client = try LANIdentity()
        let parameters = try server.parameters()
        parameters.prohibitedInterfaceTypes = [.cellular, .other]
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let engine = OSAllocatedUnfairLock<LANReceiver?>(initialState: nil)
        let accept = OSAllocatedUnfairLock(initialState: false)
        listener.newConnectionHandler = { connection in
            guard case let .hostPort(.ipv4(ip), _) = connection.endpoint, ip.rawValue == IPv4Address.loopback.rawValue else {
                connection.cancel(); return
            }
            engine.withLock { $0 }?.handle(connection, host: "127.0.0.1")
        }
        listener.start(queue: DispatchQueue(label: "test.transfer"))
        defer { listener.cancel(); engine.withLock { $0 }?.stop() }
        for _ in 0..<100 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        guard let port = listener.port, port.rawValue > 0 else { fatalError("listen") }
        let number = Int(port.rawValue)
        let receiver = LANReceiver(peer: server.info(port: number), directory: inbox) { event in
            switch event {
            case .offered(let id, _, _, let batch):
                precondition(batch.count == 2)
                engine.withLock { $0 }?.decide(id: id, accept: accept.withLock { $0 })
            case .failed(let code): print("receiver", code)
            default: break
            }
        }
        engine.withLock { $0 = receiver }
        let sender = LANSender(peer: client.info(port: 53317), identity: client.identity, host: "127.0.0.1", port: number)
        let peer = try await sender.register()
        precondition(peer.fingerprint == server.fingerprint)
        print("TLS register pinned")
        do {
            try await sender.send(originals, to: peer, pin: nil) { _ in }
            fatalError("unexpected acceptance")
        } catch LANSenderError.declined {}
        let initial = try FileManager.default.contentsOfDirectory(atPath: inbox.path)
        precondition(initial.isEmpty)
        print("decline before upload")
        accept.withLock { $0 = true }
        try await sender.send(originals, to: peer, pin: nil) { _ in }
        for (file, data) in zip(files, expected) {
            let bytes = try Data(contentsOf: inbox.appendingPathComponent(file.lastPathComponent))
            precondition(bytes == data)
        }
        do {
            try await sender.send(originals, to: peer, pin: nil) { _ in }
            fatalError("unexpected overwrite")
        } catch LANSenderError.busy {}
        let kept = try Data(contentsOf: inbox.appendingPathComponent(files[0].lastPathComponent))
        precondition(kept == expected[0])
        print("collision refused after consent")
        print("PASS accepted, non-ASCII, multiple chunks, zero-byte, preserved original snapshot")
    }
}
