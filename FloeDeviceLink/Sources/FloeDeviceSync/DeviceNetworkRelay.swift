// SPDX-License-Identifier: MPL-2.0
import Darwin
import Foundation
import FloeDeviceLink
import Synchronization

/// No address on the wire is ever used as the destination. Connected UDP
/// restricts both directions to the local Iroh socket, including on receive.
private final class DeviceLoopbackSocket: Sendable {
    let fd: Int32
    let address: String
    init(port: UInt16) throws {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { throw DeviceHistorySyncError.unavailable }
        do {
            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            local.sin_family = sa_family_t(AF_INET)
            local.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            let size = socklen_t(local.sin_len)
            guard withUnsafePointer(to: &local, { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(socket, $0, size) }
            }) == 0 else { throw DeviceHistorySyncError.unavailable }
            local.sin_port = port.bigEndian
            guard withUnsafePointer(to: &local, { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, size) }
            }) == 0 else { throw DeviceHistorySyncError.unavailable }
            var length = size
            guard withUnsafeMutablePointer(to: &local, { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
            }) == 0 else { throw DeviceHistorySyncError.unavailable }
            fd = socket
            address = "127.0.0.1:\(UInt16(bigEndian: local.sin_port))"
        } catch { Darwin.close(socket); throw error }
    }
    deinit { Darwin.close(fd) }

    func next() -> Data? {
        var buffer = [UInt8](repeating: 0, count: 2049)
        let count = Darwin.recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
        guard (1...2048).contains(count) else { return nil }
        return Data(buffer.prefix(count))
    }
    func inject(_ bytes: Data) {
        _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
    }
}

/// Each remote gets a distinct loopback address. An untrusted center can
/// drop/reorder packets but cannot select the authenticated inner peer.
public actor DeviceNetworkRelay {
    private let channel: DeviceNetworkChannel
    private let sockets: [String: DeviceLoopbackSocket]
    private var stopped = false
    private var running = false
    private var nextIndex = 0
    public private(set) var delivered = 0

    public init(channel: DeviceNetworkChannel, localIrohPort: UInt16, peers: Set<String>) throws {
        guard channel.supportsNetwork, localIrohPort > 0, !peers.isEmpty, peers.count <= 128,
              !peers.contains(channel.peerID) else { throw DeviceHistorySyncError.invalidResponse }
        self.channel = channel
        var sockets: [String: DeviceLoopbackSocket] = [:]
        for peer in peers {
            sockets[try FloeDeviceLink.networkID(peer)] = try DeviceLoopbackSocket(port: localIrohPort)
        }
        self.sockets = sockets
    }

    public func route(to endpoint: String) throws -> FloeDeviceLinkAddress {
        guard !stopped, let socket = try sockets[FloeDeviceLink.networkID(endpoint)] else {
            throw DeviceHistorySyncError.notShared
        }
        return .init(endpointID: endpoint, directAddresses: [socket.address])
    }

    public func stop() {
        stopped = true
        channel.close()
    }

    public func run() async throws {
        guard !running, !stopped else { throw DeviceHistorySyncError.busy }
        running = true
        defer { running = false; stop() }
        let targets = Array(sockets.keys)
        var idle = 0
        while !stopped {
            try Task.checkCancellation()
            var outgoing: [DeviceNetworkPacket] = []
            for _ in targets.indices {
                let target = targets[nextIndex]
                nextIndex = (nextIndex + 1) % targets.count
                while outgoing.count < 32, let data = sockets[target]?.next() {
                    outgoing.append(.init(to: target, bytes: data))
                }
                if outgoing.count == 32 { break }
            }
            let reply = try await deviceDeadline(.seconds(4)) { [channel, outgoing] in
                try await channel.network(.exchange(outgoing))
            }
            guard !stopped, !Task.isCancelled else { return }
            for packet in reply.packets ?? [] {
                guard let sender = packet.from, let socket = sockets[sender] else { continue }
                socket.inject(packet.bytes)
                delivered &+= 1
            }
            if outgoing.isEmpty && reply.packets?.isEmpty == true {
                idle = min(idle + 1, 20)
                try await Task.sleep(for: .milliseconds(idle < 20 ? 12 : 350))
            } else { idle = 0 }
        }
    }
}

// Iroh's FFI dial may finish after cancellation. Bound the caller's wait,
// discard late results and never turn a timeout into an automatic mutation.
private final class DeviceRace<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Error>?
        var tasks: [Task<Void, Never>] = []
        var done = false
    }
    private let state = Mutex(State())
    func install(_ c: CheckedContinuation<Value, Error>) -> Bool {
        state.withLock { s in
            guard !s.done else { return false }
            s.continuation = c
            return true
        }
    }
    func add(_ t: Task<Void, Never>) {
        let cancel = state.withLock { s in
            guard !s.done else { return true }
            s.tasks.append(t)
            return false
        }
        if cancel { t.cancel() }
    }
    func finish(_ result: Result<Value, Error>) {
        let saved = state.withLock { s -> State in
            let old = s
            s = State(done: true)
            return old
        }
        saved.tasks.forEach { $0.cancel() }
        saved.continuation?.resume(with: result)
    }
}

func deviceDeadline<Value: Sendable>(_ duration: Duration, run: @escaping @Sendable () async throws -> Value) async throws -> Value {
    let race = DeviceRace<Value>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { c in
            guard race.install(c) else { c.resume(throwing: CancellationError()); return }
            race.add(Task {
                do { try Task.checkCancellation(); race.finish(.success(try await run())) }
                catch { race.finish(.failure(error)) }
            })
            race.add(Task {
                do { try await Task.sleep(for: duration); race.finish(.failure(DeviceHistorySyncError.disconnected)) }
                catch {}
            })
        }
    } onCancel: { race.finish(.failure(CancellationError())) }
}
