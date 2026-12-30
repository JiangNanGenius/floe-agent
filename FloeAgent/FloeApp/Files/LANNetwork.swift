// SPDX-License-Identifier: MPL-2.0
import Darwin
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
