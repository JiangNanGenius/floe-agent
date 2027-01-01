// SPDX-License-Identifier: MPL-2.0
import Darwin
import dnssd
import Foundation
import Network

struct LANInterface: Equatable, Sendable {
    let name: String
    let address: String
    let mask: UInt32

    static func number(_ literal: String) -> UInt32? {
        guard literal.utf8.count < INET_ADDRSTRLEN, let ip = IPv4Address(literal),
              ip.rawValue.map({ String($0) }).joined(separator: ".") == literal else { return nil }
        let n = ip.rawValue.reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
        switch n >> 16 {
        case 0x0a00 ... 0x0aff, 0xac10 ... 0xac1f, 0xc0a8, 0xa9fe: return n
        default: return nil
        }
    }

    func accepts(_ host: String) -> Bool {
        guard let source = Self.number(address), let dest = Self.number(host),
              source != dest, mask != 0, source & mask == dest & mask else { return false }
        return dest & ~mask != 0 && dest & ~mask != ~mask
    }

    static func current() -> LANInterface? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = entry.pointee
            let name = String(cString: item.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge"),
                  item.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let address = item.ifa_addr, address.pointee.sa_family == AF_INET,
                  let mask = item.ifa_netmask else { continue }
            func bytes(_ p: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
            }
            let n = bytes(address)
            let literal = [24, 16, 8, 0].map { String((n >> $0) & 255) }.joined(separator: ".")
            if number(literal) != nil { return Self(name: name, address: literal, mask: bytes(mask)) }
        }
        return nil
    }
}

struct LANNearby: Sendable, Identifiable, Equatable {
    let host: String
    let port: Int
    let fingerprint: String
    var id: String { host + ":" + String(port) }
    var name: String { "Floe " + fingerprint.prefix(6).uppercased() }
    static let type = "_floe-share._tcp"

    static func item(_ result: NWBrowser.Result, on network: LANInterface) -> Self? {
        guard case .bonjour(let data) = result.metadata,
              let host = data["ip"], network.accepts(host),
              let p = data["port"], let port = Int(p), (1...65535).contains(port),
              let fingerprint = data["fp"], fingerprint.utf8.count == 64,
              fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return Self(host: host, port: port, fingerprint: fingerprint)
    }

    var service: NWListener.Service {
        let record = NWTXTRecord(["ip": host, "port": String(port), "fp": fingerprint])
        return NWListener.Service(name: name, type: Self.type, domain: nil, txtRecord: record.data)
    }
}

/// Short-lived routing hints. Only a fresh HTTPS registration can supply the
/// certificate shown to the user and pinned for subsequent requests.
struct LANDiscovery {
    /// Bonjour may wait while local network access is being decided. A busy
    /// listener or unavailable multicast entitlement is a separate condition.
    static func accessDenied(_ state: NWBrowser.State) -> Bool {
        switch state {
        case .waiting(.dns(let code)), .failed(.dns(let code)):
            return code == Int32(kDNSServiceErr_PolicyDenied)
        default:
            return false
        }
    }

    struct Device: Identifiable, Sendable, Equatable {
        let host: String
        let port: Int
        let name: String
        let bonjourPin: String?
        var id: String { host + ":" + String(port) }

        func matches(_ peer: LANPeer) -> Bool {
            guard peer.port == port, peer.protocol == "https" else { return false }
            if let bonjourPin { return peer.fingerprint == bonjourPin }
            return peer.alias == name
        }
    }

    /// Manual stop retains the displayed rows for this sheet, not a new
    /// trust decision. A stopped Bonjour observation also needs an expiry.
    struct StoppedResults: Sendable {
        let rows: [Device]
        private let deadline: TimeInterval

        init(rows: [Device], now: TimeInterval) {
            self.rows = rows
            deadline = now + 90
        }

        func current(_ devices: [Device], now: TimeInterval) -> [Device] {
            guard now < deadline else { return [] }
            let entries = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return rows.filter { entries[$0.id] == $0 }
        }
    }

    let network: LANInterface
    var bonjour: [LANNearby] = []
    private var registrations: [String: (Device, TimeInterval)] = [:]

    init(network: LANInterface) { self.network = network }

    mutating func observe(_ peer: LANPeer, from host: String, now: TimeInterval) {
        let name = peer.alias
        guard network.accepts(host), peer.protocol == "https", (1...65535).contains(peer.port),
              peer.version.hasPrefix("2."), !peer.fingerprint.isEmpty, peer.fingerprint.utf8.count <= 256,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf8.count <= 256,
              !name.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ||
                      $0.properties.isBidiControl
              }) else { return }
        let device = Device(host: host, port: peer.port, name: name, bonjourPin: nil)
        registrations = registrations.filter { $0.value.1 > now }
        guard registrations.count < 32 || registrations[device.id] != nil else { return }
        registrations[device.id] = (device, now + 90)
    }

    mutating func devices(now: TimeInterval) -> [Device] {
        registrations = registrations.filter { $0.value.1 > now }
        var devices = registrations.mapValues { $0.0 }
        // An untrusted registration must never override a Bonjour fingerprint.
        for item in bonjour where network.accepts(item.host) {
            devices[item.id] = Device(host: item.host, port: item.port, name: item.name, bonjourPin: item.fingerprint)
        }
        return devices.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    static func announcement(_ peer: LANPeer) throws -> Data {
        struct Announcement: Encodable {
            let announce = true
            let peer: LANPeer
            enum Keys: String, CodingKey { case announce }
            func encode(to encoder: Encoder) throws {
                try peer.encode(to: encoder)
                var fields = encoder.container(keyedBy: Keys.self)
                try fields.encode(announce, forKey: .announce)
            }
        }
        return try JSONEncoder().encode(Announcement(peer: peer))
    }

    static func multicastPeer(_ data: Data) -> LANPeer? {
        struct Header: Decodable { let announce: Bool }
        guard data.count <= 4096, (try? JSONDecoder().decode(Header.self, from: data)) != nil else { return nil }
        // Accept both announcements and fallback replies. Never auto-connect.
        return try? JSONDecoder().decode(LANPeer.self, from: data)
    }
}

/// Parse only the address displayed by a receiver. Connecting and validating
/// the current interface and peer still require explicit user actions.
struct LANAddressInput: Equatable, Sendable {
    let host: String
    let port: Int

    init?(_ value: String, fallbackPort: String) {
        guard value.utf8.count <= 64 else { return nil }
        let parts = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let ip = String(parts[0])
        let number = parts.count == 2 ? String(parts[1]) : fallbackPort
        guard LANInterface.number(ip) != nil, (1...5).contains(number.utf8.count),
              number.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = Int(number), (1...65535).contains(port) else { return nil }
        self.host = ip
        self.port = port
    }
}
