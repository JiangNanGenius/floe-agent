// SPDX-License-Identifier: MPL-2.0
import Foundation

// Both tools consume bounded JSONL frames with unsigned integers and strings.
enum ToolboxInput {
    enum Failure: String, Error { case invalid, limit, changed, unavailable }
    private struct Chunk: Decodable {
        let op, data: String
        let offset: UInt64
    }

    static func next() throws -> (Data, Int)? {
        var line = Data()
        while true {
            let part = FileHandle.standardInput.availableData
            if part.isEmpty {
                if line.isEmpty { return nil }
                throw Failure.invalid
            }
            guard line.count + part.count <= 1 << 20 else { throw Failure.limit }
            line.append(part)
            if let end = part.firstIndex(of: 10) {
                guard end == part.endIndex - 1 else { throw Failure.invalid }
                break
            }
        }
        guard line.first == 123, !line.contains(0) else { throw Failure.invalid }
        // Each allowed key is mandatory. Count separators outside strings
        // to reject duplicates and extras without parsing labels as paths.
        var quoted = false, escape = false, count = 0
        for byte in line {
            if escape { escape = false }
            else if quoted && byte == 92 { escape = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted {
                if byte == 58 { count += 1 }
                if byte == 46 || byte == 69 || byte == 101 || byte == 45 { throw Failure.invalid }
            }
        }
        return (line, count)
    }

    static func chunk(_ writer: StdoutWriter, offset: UInt64, maximum count: Int) throws -> Data {
        writer.writeLine(#"{"op":"read","offset":\#(offset),"maximumBytes":\#(count)}"#)
        guard let (line, keys) = try next(), keys == 3 else { throw Failure.invalid }
        let frame = try JSONDecoder().decode(Chunk.self, from: line)
        guard frame.op == "chunk" else { throw Failure.invalid }
        let value = frame.data
        guard frame.offset == offset, value.isEmpty == (count == 0) else { throw Failure.changed }
        guard value.utf8.count <= (count + 2) / 3 * 4, let bytes = Data(base64Encoded: value),
              bytes.count <= count, bytes.base64EncodedString() == value else { throw Failure.invalid }
        return bytes
    }
}
