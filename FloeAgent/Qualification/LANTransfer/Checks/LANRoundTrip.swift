// SPDX-License-Identifier: MPL-2.0
// Compile with the production LAN{Network,Storage,Sender,Receiver,Identity,TransferTypes} sources.
// --discovery-packets uses no sockets. --discovery-only adds loopback TLS, never multicast.
import Foundation
import Network
import dnssd
import os

@main enum LANRoundTrip {
    static func checkDiscovery(_ net: LANInterface) throws {
        let denied = NWError.dns(Int32(kDNSServiceErr_PolicyDenied))
        precondition(LANDiscovery.accessDenied(.waiting(denied)))
        precondition(LANDiscovery.accessDenied(.failed(denied)))
        precondition(!LANDiscovery.accessDenied(.ready))
        precondition(!LANDiscovery.accessDenied(.waiting(.posix(.ENETDOWN))))
        precondition(!LANDiscovery.accessDenied(.failed(.dns(Int32(kDNSServiceErr_Timeout)))))
        func peer(_ name: String = "设备 🌐", _ port: Int = 62123, scheme: String = "https",
                  version: String = "2.0", fingerprint: String = "untrusted") -> LANPeer {
            LANPeer(alias: name, version: version, fingerprint: fingerprint, port: port,
                    deviceModel: nil, deviceType: "desktop", protocol: scheme)
        }
        let source = "192.168.12.4"
        let packet = try LANDiscovery.announcement(peer())
        var object = try JSONSerialization.jsonObject(with: packet) as! [String: Any]
        precondition(object["announce"] as? Bool == true && object["port"] as? Int == 62123)
        precondition(LANDiscovery.multicastPeer(packet) == peer())
        object["announce"] = false
        object["ip"] = "192.168.12.99"
        let reply = try JSONSerialization.data(withJSONObject: object)
        guard let fallback = LANDiscovery.multicastPeer(reply) else { fatalError("multicast fallback") }
        object["announce"] = nil
        let bare = try JSONSerialization.data(withJSONObject: object)
        precondition(LANDiscovery.multicastPeer(bare) == nil)
        precondition(LANDiscovery.multicastPeer(reply + Data(repeating: 32, count: 4096)) == nil)
        var directory = LANDiscovery(network: net)
        for host in [net.address, "127.0.0.1", "192.168.12.255", "192.168.13.4", "example.invalid"] {
            directory.observe(peer(), from: host, now: 0)
        }
        for invalid in [peer("", 123), peer("a\u{202e}b"), peer("a\nb"), peer("A", 0), peer("A", 65536),
                        peer(scheme: "http"), peer(version: "1.0"), peer(fingerprint: "")] {
            directory.observe(invalid, from: source, now: 0)
        }
        precondition(directory.devices(now: 1).isEmpty)
        directory.observe(fallback, from: source, now: 2)
        directory.observe(peer(), from: source, now: 3)
        let rows = directory.devices(now: 4)
        precondition(rows.count == 1 && rows[0].id == source + ":62123" && rows[0].bonjourPin == nil)
        let actual = String(repeating: "b", count: 64)
        precondition(rows[0].matches(peer(fingerprint: actual)))
        precondition(!rows[0].matches(peer("changed")))
        directory.observe(peer(), from: "192.168.12.5", now: 4)
        directory.bonjour = [LANNearby(host: source, port: 62123, fingerprint: actual)]
        let merged = directory.devices(now: 4)
        precondition(merged.count == 2)
        guard let pinned = merged.first(where: { $0.host == source }) else { fatalError("merge") }
        precondition(pinned.matches(peer(fingerprint: actual)) && !pinned.matches(peer()))
        directory.bonjour = []
        precondition(directory.devices(now: 93).count == 1)
        precondition(directory.devices(now: 94).isEmpty)
        print("PASS v2 announcement and fallback, source, subnet, HTTPS, alias, duplicate, Bonjour pin, expiry")
    }

    static func main() async throws {
        let net = LANInterface(name: "en0", address: "192.168.12.2", mask: 0xffffff00)
        if CommandLine.arguments.contains("--discovery-packets") {
            try checkDiscovery(net)
            return
        }
        precondition(net.accepts("192.168.12.4"))
        for name in ["127.0.0.1", "0.0.0.0", "192.168.12.2", "192.168.12.255", "192.168.13.1", "10.0.0.3", "example.invalid"] {
            precondition(!net.accepts(name))
        }
        let address = LANAddressInput(" 192.168.12.4:62123\n", fallbackPort: "53317")
        precondition(address?.host == "192.168.12.4" && address?.port == 62123)
        precondition(LANAddressInput("192.168.12.4", fallbackPort: "64411")?.port == 64411)
        for wrong in ["", "192.168.12.4:", "192.168.12.4:9:1", "192.168.12.4:+80", "192.168.12.4:0",
                      "192.168.12.4:65536", "https://192.168.12.4:53317", "8.8.8.8", "example.invalid"] {
            precondition(LANAddressInput(wrong, fallbackPort: "53317") == nil)
        }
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
        if CommandLine.arguments.contains("--discovery-only") {
            try checkDiscovery(net)
            // Only metadata may leave this sender. Never create a file to upload.
            let inbox = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: inbox) }
            let file = LANFile(id: "fixture", fileName: "fixture.txt", size: 1, fileType: "text/plain", sha256: nil)
            let originals = [LANOutgoing(file: file, url: inbox.appendingPathComponent(file.fileName))]
            let observed = OSAllocatedUnfairLock(initialState: [LANPeer]())
            let advertised = client.info(port: 62123)
            let search = LANReceiver(peer: server.info(port: number), directory: nil, discovered: { host, peer in
                precondition(host == "127.0.0.1")
                observed.withLock { $0.append(peer) }
            }, report: { _ in fatalError("search must never accept an offer") })
            engine.withLock { $0 = search }
            let probe = LANSender(peer: advertised, identity: client.identity, host: "127.0.0.1", port: number)
            let target = try await probe.register()
            precondition(target.fingerprint == server.fingerprint && observed.withLock { $0 } == [advertised])
            do {
                try await probe.send(originals, to: target, pin: nil) { _ in fatalError("unexpected upload") }
                fatalError("discovery accepted a transfer")
            } catch LANSenderError.declined {}
            let names = try FileManager.default.contentsOfDirectory(atPath: inbox.path)
            precondition(names.isEmpty)
            search.stop()
            let enabled = LANReceiver(peer: server.info(port: number), directory: inbox, discovered: { _, peer in
                observed.withLock { $0.append(peer) }
            }, report: { _ in fatalError("register is not an offer") })
            engine.withLock { $0 = enabled }
            _ = try await probe.register()
            precondition(observed.withLock { $0 } == [advertised, advertised])
            print("PASS loopback TLS registration in search and receive modes, no upload consent or writes in search")
            return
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
        let receipt = LANSendReceipts()
        let large = originals[0].file, empty = originals[1].file
        receipt.record(.progress(.init(file: large, bytes: large.size)))
        precondition(receipt.remaining(originals).count == 2)
        receipt.record(.received(file: empty, url: originals[1].url))
        receipt.record(.received(file: empty, url: originals[1].url))
        precondition(receipt.remaining(originals).map(\.id) == [large.id])
        let metric = LANBatchProgress(files: [large, empty], progress: [large.id: 1000],
                                      completed: [empty.id], elapsed: 2)
        precondition(metric.rate == 500 && metric.acknowledged == 1 && metric.count == 2)
        precondition(metric.transferred == 1000 && metric.total == large.size)
        let zero = LANBatchProgress(files: [empty], progress: [:], completed: [empty.id], elapsed: 0)
        precondition(zero.fraction == 1 && zero.rate == nil)
        let unconfirmed = LANBatchProgress(files: [large], progress: [large.id: large.size],
                                           completed: [], elapsed: 1)
        precondition(unconfirmed.acknowledged == 0 && unconfirmed.fraction == 1)
        print("PASS address parsing, batch totals, rates, acknowledged-only retry selection")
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
        let acknowledgements = LANSendReceipts()
        try await sender.send(originals, to: peer, pin: nil) { acknowledgements.record($0) }
        precondition(acknowledgements.remaining(originals).isEmpty)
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
