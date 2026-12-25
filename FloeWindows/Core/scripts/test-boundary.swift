import Foundation
@main
struct Bounds {
    static func drain(_ sink: TransportSink, expected: Data, failure: String = "") async throws {
        var bytes = Data(), outcome = ""
        do {
            while let next = try await sink.relay.next() { bytes.append(next) }
        } catch IncrementalTransportError.pendingBufferSaturated { outcome = "full" }
          catch is CancellationError { outcome = "cancelled" }
        precondition(bytes == expected && outcome == failure)
        precondition(sink.terminalCount == 1 && sink.relay.pendingBytes == 0 && sink.relay.pendingCount == 0)
    }
    static func main() async throws {
        let fragment = Data([0, 1, 2, 3, 4])
        let a = TransportSink(mode: .stream(maxBufferedBytes: 8192))
        for _ in 1...65 { a.handleData(fragment) }
        precondition(a.relay.pendingCount == 64 && a.relay.pendingBytes == 320)
        try await drain(a, expected: Data((0..<320).map { UInt8($0 % 5) }), failure: "full")
        print("PASS default 64 + 1 => explicit saturation after 320 bytes")
        for limit in [4<<20, 8<<20] {
            let s = TransportSink(mode: .stream(maxBufferedBytes: limit), coalesceFragments: true)
            let first = Data(repeating: 0x09, count: limit/64)
            for _ in 0..<64 { s.handleData(first) }
            precondition(s.relay.pendingBytes == limit && s.relay.pendingCount == 64)
            s.handleData(fragment)
            try await drain(s, expected: Data(repeating: 0x09, count: limit), failure: "full")
            print("PASS peak queued bytes", limit, "64 slots, explicit saturation")
        }
        let b = TransportSink(mode: .stream(maxBufferedBytes: 1031), coalesceFragments: true)
        for _ in 1...206 { b.handleData(fragment) }
        precondition(b.relay.pendingBytes == 1030 && b.relay.pendingCount == 1)
        b.handleData(fragment)
        try await drain(b, expected: Data((0..<1030).map { UInt8($0 % 5) }), failure: "full")
        print("PASS 206 x 5 bytes merged without crossing byte ceiling")
        let c = TransportSink(mode: .stream(maxBufferedBytes: 8<<20), coalesceFragments: true)
        var reference = Data()
        for n in 0..<65536 {
            let f = Data([UInt8(truncatingIfNeeded: n), 4, 2, 0, 9])
            reference.append(f)
            c.handleData(f)
        }
        precondition(c.relay.pendingCount == 21 && c.relay.pendingBytes == reference.count)
        c.handleCompletion(nil)
        c.handleData(fragment)
        try await drain(c, expected: reference)
        print("PASS FIFO, EOF, 65536 x 5 fragments drained exactly")
        let d = TransportSink(mode: .stream(maxBufferedBytes: 8192), coalesceFragments: true)
        d.handleData(fragment)
        let first = try await d.relay.next()
        precondition(first == fragment)
        d.handleData(fragment)
        d.handleData(fragment)
        d.cancelOwned()
        d.handleData(fragment)
        d.handleCompletion(nil)
        try await drain(d, expected: fragment + fragment, failure: "cancelled")
        print("PASS immediate first read, cancellation fences late data and completion")
    }
}
