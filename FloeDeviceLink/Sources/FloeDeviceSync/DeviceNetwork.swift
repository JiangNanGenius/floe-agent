// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeDeviceLink
import Darwin

public struct DeviceNetworkRoles: Codable, Sendable, Equatable {
    public var center = false
    public var executor = false
    public var forwarder = false
    public var primary: String?
    public var backup: String?
    public var name: String = "Floe"
    public init() {}
}

public struct DeviceNetworkMember: Codable, Identifiable, Sendable, Equatable {
    public var id: String { endpointID }
    public let endpointID: String
    public let name: String
    public let center: Bool
    public let executor: Bool
    public let forwarder: Bool
    public let directAddresses: [String]
    public let relayURL: String?

    public func address() throws -> FloeDeviceLinkAddress {
        guard (1...128).contains(name.utf8.count), directAddresses.count <= 16,
              directAddresses.allSatisfy(Self.validAddress) else { throw DeviceHistorySyncError.invalidResponse }
        if let relayURL {
            guard relayURL.utf8.count <= 512, let url = URL(string: relayURL), url.scheme == "https",
                  url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                throw DeviceHistorySyncError.invalidResponse
            }
        }
        return FloeDeviceLinkAddress(endpointID: try FloeDeviceLink.nativeID(endpointID),
                                     relayURL: relayURL, directAddresses: directAddresses)
    }

    private static func validAddress(_ value: String) -> Bool {
        guard value.utf8.count <= 96, !value.utf8.contains(0), let i = value.lastIndex(of: ":"),
              let port = UInt16(value[value.index(after: i)...]), port > 0 else { return false }
        let host = String(value[..<i])
        var ip4 = in_addr()
        var ip6 = in6_addr()
        if host.first == "[", host.last == "]" {
            let literal = String(host.dropFirst().dropLast())
            return inet_pton(AF_INET6, literal, &ip6) == 1 && !literal.lowercased().hasPrefix("ff") && literal != "::"
        }
        return inet_pton(AF_INET, host, &ip4) == 1 && ip4.s_addr != 0 && (ip4.s_addr.bigEndian >> 24) < 224
    }
}

public struct DeviceNetworkPacket: Codable, Sendable {
    public let to: String?
    public let from: String?
    public let bytes: Data
    public init(to: String, bytes: Data) { self.to = to; self.from = nil; self.bytes = bytes }
    init(from: String, bytes: Data) { self.to = nil; self.from = from; self.bytes = bytes }
}

public struct DeviceNetworkMessage: Codable, Sendable {
    public enum Operation: String, Codable, Sendable { case roles, register, members, exchange }
    public let version: Int
    public let operation: Operation
    public var name: String?
    public var center: Bool?
    public var executor: Bool?
    public var forwarder: Bool?
    public var directAddresses: [String]?
    public var relayURL: String?
    public var leaseSeconds: Int?
    public var members: [DeviceNetworkMember]?
    public var packets: [DeviceNetworkPacket]?
    public init(_ operation: Operation) { version = 2; self.operation = operation }
    public static func register(roles: DeviceNetworkRoles, address: FloeDeviceLinkAddress) -> Self {
        var message = Self(.register)
        message.name = roles.name
        message.center = roles.center
        message.executor = roles.executor
        message.forwarder = roles.forwarder
        message.directAddresses = address.directAddresses
        message.relayURL = address.relayURL
        return message
    }
    public static func exchange(_ packets: [DeviceNetworkPacket]) -> Self {
        var message = Self(.exchange)
        message.packets = packets
        return message
    }

    func checkReply(to request: Self) throws {
        let invalid = DeviceHistorySyncError.invalidResponse
        guard version == 2, operation == request.operation else { throw invalid }
        switch operation {
        case .roles:
            guard center != nil, executor != nil, forwarder != nil else { throw invalid }
        case .register:
            guard leaseSeconds == 60 else { throw invalid }
        case .members:
            guard let members, members.count <= 128, Set(members.map(\.id)).count == members.count else { throw invalid }
            for member in members { _ = try member.address() }
        case .exchange:
            guard let packets, packets.count <= 32, packets.allSatisfy({
                $0.to == nil && $0.from != nil && (1...2048).contains($0.bytes.count)
            }) else { throw invalid }
        }
    }
}

/// A volatile, permission-scoped directory and QUIC datagram switch. No
/// operation here opens a socket to an address supplied in the payload.
public actor DeviceNetworkHost {
    private struct Datagram {
        let expires: ContinuousClock.Instant
        let packet: DeviceNetworkPacket
    }
    private var roles = DeviceNetworkRoles()
    private var members: Set<String> = []
    private var forwarding: Set<String> = []
    private var leases: [String: (DeviceNetworkMember, ContinuousClock.Instant)] = [:]
    private var queues: [String: [Datagram]] = [:]
    public private(set) var forwardedPackets = 0
    public private(set) var forwardedBytes = 0
    public init() {}

    public func configure(roles: DeviceNetworkRoles, members: Set<String>, forwarding: Set<String>) throws {
        let allowed = try Set(members.map(FloeDeviceLink.networkID))
        let routes = try Set(forwarding.map(FloeDeviceLink.networkID))
        self.roles = roles
        self.members = roles.center ? allowed : []
        self.forwarding = roles.forwarder ? routes : []
        leases = leases.filter { self.members.contains($0.key) }
        queues = queues.filter { self.forwarding.contains($0.key) }
        for id in queues.keys {
            queues[id]?.removeAll { !self.forwarding.contains($0.packet.from ?? "") }
        }
    }

    func handle(_ peer: String, payload: Data, now: ContinuousClock.Instant = .now) throws -> Data {
        let sender = try FloeDeviceLink.networkID(peer)
        let request = try JSONDecoder().decode(DeviceNetworkMessage.self, from: payload)
        guard request.version == 2 else { throw DeviceHistorySyncError.unsupportedVersion }
        var reply = DeviceNetworkMessage(request.operation)
        switch request.operation {
        case .roles:
            reply.center = members.contains(sender)
            reply.executor = roles.executor
            reply.forwarder = forwarding.contains(sender)
        case .register:
            guard members.contains(sender) else { throw DeviceHistorySyncError.notShared }
            guard let name = request.name, let center = request.center, let executor = request.executor,
                  let forwarder = request.forwarder, let addresses = request.directAddresses else {
                throw DeviceHistorySyncError.invalidResponse
            }
            let member = DeviceNetworkMember(endpointID: sender, name: name, center: center, executor: executor,
                forwarder: forwarder, directAddresses: addresses, relayURL: request.relayURL)
            _ = try member.address()
            leases[sender] = (member, now + .seconds(60))
            reply.leaseSeconds = 60
        case .members:
            guard members.contains(sender) else { throw DeviceHistorySyncError.notShared }
            leases = leases.filter { $0.value.1 > now }
            reply.members = Array(leases.values.map(\.0).filter { $0.id != sender }.sorted { $0.id < $1.id }.prefix(128))
        case .exchange:
            guard forwarding.contains(sender) else { throw DeviceHistorySyncError.notShared }
            guard let packets = request.packets, packets.count <= 32 else { throw DeviceHistorySyncError.invalidResponse }
            for packet in packets {
                guard let target = packet.to, target != sender, forwarding.contains(target), packet.from == nil,
                      (1...2048).contains(packet.bytes.count) else { throw DeviceHistorySyncError.notShared }
            }
            for packet in packets {
                guard let target = packet.to else { continue }
                if queues[target, default: []].count >= 128 { queues[target]?.removeFirst() }
                queues[target, default: []].append(Datagram(expires: now + .seconds(3),
                    packet: .init(from: sender, bytes: packet.bytes)))
            }
            queues[sender]?.removeAll { $0.expires <= now }
            let batch = (queues[sender] ?? []).prefix(32).map(\.packet)
            queues[sender]?.removeFirst(batch.count)
            forwardedPackets &+= batch.count
            forwardedBytes &+= batch.reduce(0) { $0 + $1.bytes.count }
            reply.packets = batch
        }
        return try JSONEncoder().encode(reply)
    }
}

public struct DeviceLocalProject: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let scope: String
    public init(id: UUID, name: String, scope: String) {
        self.id = id
        self.name = name
        self.scope = scope
    }
}

struct DeviceTaskGrant: Codable, Sendable, Equatable {
    let id: UUID
    let scope: String
    let files: Bool
}
