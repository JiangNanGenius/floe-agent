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

final class StdoutWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let handle = FileHandle.standardOutput

    func writeLine(_ text: String) {
        guard let data = (text + "\n").data(using: .utf8) else { return }
        lock.lock()
        handle.write(data)
        lock.unlock()
    }
}

func writeDiagnostic(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

let writer = StdoutWriter()
if CommandLine.arguments.dropFirst().elementsEqual(["--reasoning-options"]) {
    let data = FileHandle.standardInput.readData(ofLength: 8193)
    let options = HostRunService.reasoningOptions(data)
    if let json = try? JSONEncoder().encode(options) {
        writer.writeLine(String(decoding: json, as: UTF8.self))
    }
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
