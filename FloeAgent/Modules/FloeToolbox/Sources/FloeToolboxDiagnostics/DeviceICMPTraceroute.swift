// Adapted from FloeExecution; kept standalone for bounded component qualification.
// FloeExecution — Device-side ICMP traceroute.
//
// Uses the same unprivileged datagram ICMP socket as DeviceICMPPing. The
// socket is intentionally NOT connected: on XNU an unconnected ICMP datagram
// socket receives every ICMP message delivered by `rip_input`, including the
// router "time exceeded" errors that carry the intermediate hop address, and
// `icmp_dgram_ctloutput` allows `IP_TTL` per probe. No entitlement is needed.
//
// All packet build/parse logic is pure and unit-tested without networking;
// only `run` opens a real socket.

import Foundation
import Darwin

/// Backend signature for device traceroutes. Tests inject a fake.
typealias DeviceTracerouteHandler = @Sendable (String, Int, Int, CancellationToken) async throws -> DeviceTracerouteReport

public struct ICMPTracerouteReport: Sendable, Equatable {
    public enum HopStatus: Sendable, Equatable {
        case reached(rtts: [Double])
        case timeExceeded(address: String, rtts: [Double])
        case timeout
        case unreachable(String)
    }

    public struct Hop: Sendable, Equatable {
        public var ttl: Int
        public var status: HopStatus
        public init(ttl: Int, status: HopStatus) { self.ttl = ttl; self.status = status }
    }

    public var target: String
    public var resolvedAddress: String
    public var maxHops: Int
    public var hops: [Hop]
    public init(target: String, resolvedAddress: String, maxHops: Int, hops: [Hop]) {
        self.target = target; self.resolvedAddress = resolvedAddress
        self.maxHops = maxHops; self.hops = hops
    }

    public var reachedTarget: Bool {
        if case .reached = hops.last?.status { return true }
        return false
    }

    public func summaryText() -> String {
        var lines = ["method=icmpTraceroute target=\(target) resolved=\(resolvedAddress) maxHops=\(maxHops)"]
        for hop in hops {
            switch hop.status {
            case .reached(let rtts):
                lines.append(String(format: "hop ttl=%d address=%@ rttMs=%@", hop.ttl, resolvedAddress, Self.rttList(rtts)))
            case .timeExceeded(let address, let rtts):
                lines.append(String(format: "hop ttl=%d address=%@ rttMs=%@", hop.ttl, address, Self.rttList(rtts)))
            case .timeout:
                lines.append("hop ttl=\(hop.ttl) status=timeout")
            case .unreachable(let reason):
                lines.append("hop ttl=\(hop.ttl) status=unreachable reason=\(reason)")
            }
        }
        lines.append("summary hops=\(hops.count) reached=\(reachedTarget)")
        return lines.joined(separator: "\n")
    }

    private static func rttList(_ rtts: [Double]) -> String {
        rtts.isEmpty ? "none" : rtts.map { String(format: "%.2f", $0) }.joined(separator: ",")
    }
}

typealias DeviceTracerouteReport = ICMPTracerouteReport

enum DeviceICMPTraceroute {
    private final class Admission: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        func acquire() -> Bool { lock.withLock { guard active < 4 else { return false }; active += 1; return true } }
        func release() { lock.withLock { active -= 1 } }
    }
    private static let admission = Admission()
    // An internal transport seam exercises this actual worker/TTL/event loop
    // deterministically. Public/App callers always use the real socket probe.
    typealias Probe = @Sendable (Int, UInt16, CancellationToken) throws -> ProbeOutcome
    static func run(
        target: String,
        maxHops: Int,
        waitSeconds: Int,
        cancellation: CancellationToken,
        requestID: UUID = UUID(),
        onObservation: TracerouteObserver? = nil,
        probe: Probe? = nil
    ) async throws -> DeviceTracerouteReport {
        try cancellation.throwIfCancelled()
        guard admission.acquire() else { throw DiagnosticError.busy }
        defer { admission.release() }
        let addresses = try await NetworkDiagnosticTiming.withDeadline(
            seconds: 10,
            timeoutMessage: "device traceroute DNS resolution timed out after 10s"
        ) {
            try HostResolver.ipv4Addresses(target)
        }
        guard let sAddr = addresses.first else {
            throw DiagnosticError.invalid("device traceroute supports IPv4 targets only and \(target) has no A record")
        }
        try cancellation.throwIfCancelled()
        let resolved = HostResolver.presentation(sAddr)
        if let onObservation {
            await onObservation(.init(requestID: requestID, value: .resolved(address: resolved)))
        }
        try cancellation.throwIfCancelled()
        // A trace emits <=30 hops. One ordered, bounded consumer awaits each
        // callback; no detached per-hop tasks can reorder or outlive return.
        let channel = AsyncStream<TracerouteObservation>.makeStream(bufferingPolicy: .bufferingOldest(32))
        async let delivery: Void = deliver(channel.stream, to: onObservation, cancellation: cancellation)
        do {
            let result: DeviceTracerouteReport = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(with: Result {
                            try blockingSession(target: target, sAddr: sAddr,
                                maxHops: max(1, min(30, maxHops)), waitSeconds: max(1, min(5, waitSeconds)),
                                cancellation: cancellation, probe: probe, onHop: { hop in
                                    let value = TracerouteObservation(requestID: requestID,
                                        value: .hop(hop.observation(resolvedAddress: resolved)))
                                    switch channel.continuation.yield(value) {
                                    case .enqueued: break
                                    case .terminated: throw CancellationError()
                                    case .dropped: throw DiagnosticError.system("traceroute observation buffer exhausted")
                                    @unknown default: throw DiagnosticError.system("traceroute observation unavailable")
                                    }
                                })
                        })
                    }
                }
            } onCancel: { cancellation.cancel() }
            channel.continuation.finish()
            await delivery
            try cancellation.throwIfCancelled()
            return result
        } catch {
            channel.continuation.finish()
            await delivery
            throw error
        }
    }

    private static func deliver(_ stream: AsyncStream<TracerouteObservation>,
                                to observer: TracerouteObserver?, cancellation: CancellationToken) async {
        for await event in stream {
            guard !cancellation.isCancelled, !Task.isCancelled else { return }
            if let observer { await observer(event) }
        }
    }

    private static func monotonicSeconds() -> TimeInterval {
        var value = timespec()
        clock_gettime(CLOCK_MONOTONIC, &value)
        return TimeInterval(value.tv_sec) + TimeInterval(value.tv_nsec) / 1_000_000_000
    }

    private static func blockingSession(
        target: String,
        sAddr: UInt32,
        maxHops: Int,
        waitSeconds: Int,
        cancellation: CancellationToken,
        probe: Probe?,
        onHop: (DeviceTracerouteReport.Hop) throws -> Void
    ) throws -> DeviceTracerouteReport {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else {
            throw DiagnosticError.system("device ICMP socket unavailable (errno \(errno))")
        }
        defer { close(fd) }

        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = 0
        destination.sin_addr = in_addr(s_addr: sAddr)

        let identifier = UInt16.random(in: 1...UInt16.max)
        let token = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        var hops: [DeviceTracerouteReport.Hop] = []
        var nextSequence: UInt16 = 0
        let probesPerHop = 2

        for ttl in 1...maxHops {
            try cancellation.throwIfCancelled()
            var ttlValue = Int32(ttl)
            guard setsockopt(fd,IPPROTO_IP,IP_TTL,&ttlValue,socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw DiagnosticError.system("ICMP traceroute TTL setup failed (errno \(errno))")
            }

            var replies = HopReplies()
            for _ in 0..<probesPerHop {
                try cancellation.throwIfCancelled()
                let sequence = nextSequence
                nextSequence &+= 1
                let outcome: ProbeOutcome
                if let probe {
                    outcome = try probe(ttl, sequence, cancellation)
                } else {
                    let packet = DeviceICMPPacket.buildEchoRequest(
                        identifier: identifier, sequence: sequence, payload: token
                    )
                    let sentAt = monotonicSeconds()
                    let sendResult = packet.withUnsafeBytes { buffer in
                        withUnsafePointer(to: &destination) { pointer in
                            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                                sendto(fd, buffer.baseAddress, buffer.count, 0, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                    if sendResult < 0 {
                        let sendError = errno
                        guard sendError == EHOSTUNREACH || sendError == ENETUNREACH || sendError == EHOSTDOWN else {
                            throw DiagnosticError.system("ICMP traceroute send failed (errno \(sendError))")
                        }
                        replies.record(.unreachable(reason: "sendErrno=\(sendError)"))
                        continue
                    }
                    outcome = try receiveProbe(
                        fd: fd,
                        identifier:identifier,
                        destination:sAddr,
                        sequence: sequence,
                        token: token,
                        sentAt: sentAt,
                        timeoutSeconds: waitSeconds,
                        cancellation: cancellation
                    )
                }
                replies.record(outcome)
                if replies.terminal { break }
            }
            let hop = DeviceTracerouteReport.Hop(ttl: ttl, status: replies.status)
            hops.append(hop)
            try cancellation.throwIfCancelled()
            try onHop(hop)
            if replies.terminal { break }
        }
        return DeviceTracerouteReport(
            target: target,
            resolvedAddress: HostResolver.presentation(sAddr),
            maxHops: maxHops,
            hops: hops
        )
    }

    enum ProbeOutcome: Equatable {
        case echoReply(rttMs: Double)
        case timeExceeded(address: String, rttMs: Double)
        case unreachable(reason: String)
        case timeout
    }

    /// The report has one address per TTL. Never transfer a router's timing
    /// to a different responder, especially the destination.
    struct HopReplies {
        private(set) var status: ICMPTracerouteReport.HopStatus = .timeout
        var terminal: Bool {
            switch status {
            case .reached, .unreachable: true
            case .timeExceeded, .timeout: false
            }
        }

        mutating func record(_ outcome: ProbeOutcome) {
            switch outcome {
            case .echoReply(let rtt):
                status = .reached(rtts: [rtt])
            case .timeExceeded(let address, let rtt):
                if case let .timeExceeded(first, times) = status {
                    if first == address { status = .timeExceeded(address: first, rtts: times + [rtt]) }
                } else {
                    status = .timeExceeded(address: address, rtts: [rtt])
                }
            case .timeout: break
            case .unreachable(let reason): status = .unreachable(reason)
            }
        }
    }

    /// Nil keeps waiting within the original deadline. A reflected payload
    /// alone does not establish that the resolved destination replied.
    static func classify(_ message: Data, source: UInt32, destination: UInt32, identifier: UInt16,
                         sequence: UInt16, token: Data, rttMs: Double) -> ProbeOutcome? {
        if let reply = DeviceICMPPacket.parseEchoReply(message) {
            guard source == destination, reply.sequence == sequence, reply.payload == token else { return nil }
            return .echoReply(rttMs: rttMs)
        }
        guard let error = DeviceICMPPacket.parseEmbeddedError(message),
              error.matches(identifier: identifier, sequence: sequence, destination: destination, token: token) else { return nil }
        let address = HostResolver.presentation(source)
        switch error.type {
        case DeviceICMPPacket.timeExceededType:
            // Fragment reassembly expiry is neither a transit hop nor an unreachable destination.
            guard error.code == 0 else { return nil }
            return .timeExceeded(address: address, rttMs: rttMs)
        case DeviceICMPPacket.destinationUnreachableType:
            return .unreachable(reason: "address=\(address) icmpType=\(error.type) code=\(error.code)")
        default: return nil
        }
    }

    /// Waits up to `timeoutSeconds` for a reply to this probe, ignoring
    /// unrelated ICMP traffic. The receive slice stays ≤200 ms so
    /// cancellation remains responsive.
    private static func receiveProbe(
        fd: Int32,
        identifier: UInt16,
        destination: UInt32,
        sequence: UInt16,
        token: Data,
        sentAt: TimeInterval,
        timeoutSeconds: Int,
        cancellation: CancellationToken
    ) throws -> ProbeOutcome {
        let deadline = sentAt + TimeInterval(timeoutSeconds)
        var buffer = [UInt8](repeating: 0, count: 1500)
        while true {
            try cancellation.throwIfCancelled()
            let remaining = deadline - monotonicSeconds()
            if remaining <= 0 { return .timeout }
            try DeviceICMPPacket.setReceiveTimeout(fd:fd,remaining:remaining)
            var source = sockaddr_in()
            var sourceLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = withUnsafeMutablePointer(to: &source) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    recvfrom(fd, &buffer, buffer.count, 0, sockaddrPointer, &sourceLength)
                }
            }
            if received > 0 {
                let message = Data(buffer.prefix(received))
                if let outcome = classify(message, source: source.sin_addr.s_addr, destination: destination,
                                          identifier: identifier, sequence: sequence, token: token,
                                          rttMs: (monotonicSeconds() - sentAt) * 1000) { return outcome }
                continue
            }
            switch errno {
            case EAGAIN, EINTR:
                try cancellation.throwIfCancelled()
                continue
            case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN:
                return .unreachable(reason:"receiveErrno=\(errno)")
            default:
                throw DiagnosticError.system("ICMP traceroute receive failed (errno \(errno))")
            }
        }
    }
}

extension ICMPTracerouteReport.Hop {
    func observation(resolvedAddress: String) -> TraceHop {
        switch status {
        case .reached(let rtts): .init(ttl: ttl, address: resolvedAddress, milliseconds: rtts, status: .reached)
        case .timeExceeded(let address, let rtts): .init(ttl: ttl, address: address, milliseconds: rtts, status: .intermediate)
        case .timeout: .init(ttl: ttl, address: nil, milliseconds: [], status: .timeout)
        case .unreachable(let reason): .init(ttl: ttl, address: nil, milliseconds: [], status: .unreachable, reason: reason)
        }
    }
}
