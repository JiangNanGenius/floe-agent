// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeToolboxUtilities

// The desktop retains its open file and checks its identity. This child sees
// only bounded sequential byte ranges and a label for list comparison.
enum ChecksumSession {
    private typealias Failure = ToolboxInput.Failure
    private enum Source: String, Decodable { case file, text }

    private struct Frame: Decodable {
        enum Op: String, Decodable { case algorithms, begin, chunk, compare }
        let op: Op
        let algorithm: ToolboxChecksumAlgorithm?
        let kind: Source?
        let byteCount, offset: UInt64?
        let data, candidate, filename: String?

        func validate(_ count: Int) throws {
            switch op {
            case .algorithms: guard count == 1 else { throw Failure.invalid }
            case .begin: guard count == 4, algorithm != nil, kind != nil, byteCount != nil else { throw Failure.invalid }
            case .chunk: guard count == 3, offset != nil, data != nil else { throw Failure.invalid }
            case .compare: guard count == 3, filename != nil, candidate != nil else { throw Failure.invalid }
            }
        }
    }

    private static func next() throws -> Frame? {
        guard let (line, count) = try ToolboxInput.next() else { return nil }
        let frame = try JSONDecoder().decode(Frame.self, from: line)
        try frame.validate(count)
        return frame
    }

    private static func compute(_ algorithm: ToolboxChecksumAlgorithm, _ size: UInt64,
                                _ kind: Source, _ writer: StdoutWriter) async throws -> ToolboxChecksum {
        let limit: UInt64 = kind == .text ? 1 << 20 : 32 << 30
        guard size <= limit else { throw Failure.limit }
        return try await ToolboxFileChecksum.calculate(algorithm, expectedByteCount: size, maximumBytes: limit,
            read: { offset, maximum in
                try ToolboxInput.chunk(writer, offset: offset, maximum: min(maximum, Int(size - offset)))
            })
    }

    static func run(_ writer: StdoutWriter) async {
        var result: (Source, ToolboxChecksum)?
        writer.writeLine(#"{"v":1,"op":"checksum","event":"ready"}"#)
        do {
            while let event = try next() {
                switch event.op {
                case .algorithms:
                    let data = try JSONEncoder().encode(["algorithms": ToolboxChecksumAlgorithm.allCases.map(\.rawValue)])
                    writer.writeLine(String(decoding: data, as: UTF8.self))
                case .begin:
                    result = nil
                    guard let algorithm = event.algorithm, let size = event.byteCount, let kind = event.kind else {
                        throw Failure.invalid
                    }
                    let hash = try await compute(algorithm, size, kind, writer)
                    result = (kind, hash)
                    writer.writeLine(#"{"algorithm":"\#(algorithm.rawValue)","byteCount":\#(hash.byteCount),"hexadecimal":"\#(hash.hexadecimal)"}"#)
                case .compare:
                    guard let (kind, hash) = result, let filename = event.filename, let candidate = event.candidate,
                          filename.isEmpty == (kind == .text), !filename.contains("/"), !filename.contains("\\"),
                          !filename.unicodeScalars.contains(where: { $0.value < 32 }) else { throw Failure.invalid }
                    #if os(Windows)
                    let windows = true
                    #else
                    let windows = false
                    #endif
                    let comparison = hash.compare(candidate, filename: filename,
                                                  windowsFilenames: windows, allowHyphenatedSHA256: true)
                    writer.writeLine(#"{"comparison":"\#(comparison)"}"#)
                case .chunk:
                    throw Failure.invalid
                }
            }
        } catch {
            writer.writeLine(#"{"error":"\#(((error as? Failure) ?? .invalid).rawValue)"}"#)
        }
    }
}
