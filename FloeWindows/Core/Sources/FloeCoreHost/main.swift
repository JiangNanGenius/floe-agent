// FloeCoreHost — headless Floe Windows core executable.
//
// v1 UTF-8 newline-delimited JSON on stdin/stdout (see WireProtocol.swift).
// One active run per process. Stdout carries ONLY protocol envelopes; all
// diagnostics go to stderr and never carry the API key.
//
// Concurrency shape: a dedicated thread owns the blocking stdin read; the
// top-level consumer awaits operations serially, one at a time. Nothing
// blocks the main actor while a run is active.

import Foundation
import FloeWindowsCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if canImport(Darwin) || canImport(Glibc)
// Report a lost reader as an I/O failure instead of terminating by signal.
signal(SIGPIPE, SIG_IGN)
#endif

final class StdoutWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let handle = FileHandle.standardOutput

    func writeLine(_ text: String) {
        guard let data = (text + "\n").data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        do {
            try handle.write(contentsOf: data)
        } catch {
            // The caller is gone. There is no channel for a terminal event.
            exit(1)
        }
    }
}

func writeDiagnostic(_ text: String) {
    try? FileHandle.standardError.write(contentsOf: Data((text + "\n").utf8))
}

let writer = StdoutWriter()
if CommandLine.arguments.dropFirst().elementsEqual(["--approval"]) {
    var data = Data()
    while data.count <= 131072 {
        let chunk = FileHandle.standardInput.readData(ofLength: 131073 - data.count)
        if chunk.isEmpty { break }
        data.append(chunk)
    }
    writer.writeLine(await HostRunService.approval(data))
    exit(0)
}
if CommandLine.arguments.dropFirst().elementsEqual(["--qr-read"]) {
    #if canImport(CQRRead)
    QRReadSession.run(writer)
    exit(0)
    #else
    exit(1)
    #endif
}
if CommandLine.arguments.dropFirst().elementsEqual(["--checksum"]) {
    await ChecksumSession.run(writer)
    exit(0)
}
if CommandLine.arguments.dropFirst().elementsEqual(["--calculator"]) {
    CalculatorSession.run(writer)
    exit(0)
}
if CommandLine.arguments.dropFirst().elementsEqual(["--scan-document"]) {
    ScanDocumentSession.run(writer)
    exit(0)
}
if CommandLine.arguments.dropFirst().elementsEqual(["--photo-measure"]) {
    PhotoMeasureSession.run(writer)
    exit(0)
}
if CommandLine.arguments.dropFirst().elementsEqual(["--timekeeping"]) {
    await SilentTimekeeping.run(writer)
    exit(0)
}
if CommandLine.arguments.dropFirst().elementsEqual(["--reasoning-options"]) {
    let data = FileHandle.standardInput.readData(ofLength: 8193)
    let options = HostRunService.reasoningOptions(data)
    if let json = try? JSONEncoder().encode(options) {
        writer.writeLine(String(decoding: json, as: UTF8.self))
    }
    exit(0)
}
if CommandLine.arguments.dropFirst().elementsEqual(["--temporary-chat"]) {
    // An older executable will never send this greeting. Until it arrives
    // the client withholds all private data, including the model and key.
    writer.writeLine(#"{"v":1,"op":"temporary","event":"ready"}"#)
    await HostRunService.temporary(read: {
        var data = Data()
        while data.count < 4 << 20 {
            let chunk = FileHandle.standardInput.availableData
            guard !chunk.isEmpty else { break }
            data.append(chunk)
            if data.last == 10 && data.count <= 4 << 20 { return data }
        }
        throw WireError.invalidConfiguration("invalid frame")
    }, sink: { event in
        if let text = try? event.encodedString() { writer.writeLine(text) }
    })
    exit(0)
}
let service = HostRunService()
let sink: HostRunService.EventSink = { event in
    do {
        writer.writeLine(try event.encodedString())
    } catch {
        writeDiagnostic("event encode error: \(error)")
    }
}

writeDiagnostic("FloeCoreHost v1 ready")

/// FileHandle.availableData can wait indefinitely for the next operation.
/// Blocking a cooperative executor thread here starves the consumer on one CPU.
let inboundLines: AsyncStream<Data> = AsyncStream { continuation in
    Thread.detachNewThread {
        defer { continuation.finish() }
        let stdin = FileHandle.standardInput
        var pending = Data()
        while true {
            let chunk = stdin.availableData
            if chunk.isEmpty { break }  // EOF: parent closed the pipe.
            pending.append(chunk)
            while let index = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<index]
                if case .terminated = continuation.yield(Data(line)) { return }
                pending.removeSubrange(pending.startIndex...index)
            }
        }
    }
}

for await lineData in inboundLines {
    guard !lineData.isEmpty else { continue }
    let inbound: WireInbound
    do {
        inbound = try WireInbound(jsonData: lineData)
    } catch {
        // Generic envelope only: never reflect arbitrary inbound bytes
        // (they could carry anything, including a key) back to the wire.
        sink(.error(id: "", text: "malformed operation"))
        continue
    }
    let runID: String
    switch inbound {
    case .start(let op): runID = op.id
    case .result(let op): runID = op.id
    case .cancel(let op): runID = op.id
    case .steer(let op): runID = op.id
    }
    let result = await service.handle(inbound, sink: sink)
    if case .failure(let error) = result {
        sink(.error(id: runID, text: String(describing: error)))
    }
}

// EOF: if a run is still active (parent exited mid-run), give it a moment
// to observe the broken pipe and settle, then let the process exit.
await service.waitForIdle(timeoutNanoseconds: 500_000_000)
writeDiagnostic("FloeCoreHost stdin closed; exiting")
