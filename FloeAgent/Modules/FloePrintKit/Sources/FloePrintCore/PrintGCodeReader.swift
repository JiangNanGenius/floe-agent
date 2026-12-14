// SPDX-License-Identifier: MPL-2.0
import Foundation

/// The workspace probe, print inspector and layer viewer consume the same words.
/// Iterate bounded UTF-8 lines instead of allocating an array for every line in
/// a multi-million-command file. This reader does not execute firmware macros.
enum PrintGCodeReader {
    struct Block {
        var command: Int // G numbers, or negative M numbers
        var words: [Character: Double]
        var kind: PrintPathSegment.Kind
        var isMotion: Bool { (0...3).contains(command) }
    }

    static func scan(_ data: Data, _ visit: (Block) throws -> Bool) throws {
        guard data.count <= 64 * 1024 * 1024, !data.isEmpty,
              String(data: data, encoding: .utf8) != nil else { throw PrintError.invalidArtifact }
        try data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            var start = b.starts(with: [0xEF,0xBB,0xBF]) ? 3 : 0
            var mode: Int?
            var kind: PrintPathSegment.Kind = .extrusion
            while start < b.count {
                try Task.checkCancellation()
                var end = start
                while end < b.count, b[end] != 10, b[end] != 13 {
                    guard b[end] != 0, end - start < 256 * 1024 else { throw PrintError.invalidArtifact }
                    end += 1
                }
                var cursor = start
                start = end + 1
                // Semicolons inside parenthesised comments are literal.
                var commentStart = b[cursor..<end].firstIndex(of: 59)
                if let marker = commentStart, b[cursor..<marker].contains(40) {
                    var depth = 0
                    commentStart = nil
                    for i in cursor..<end {
                        if b[i] == 40 { depth += 1 }
                        if b[i] == 41 { depth = max(0, depth - 1) }
                        if b[i] == 59 && depth == 0 { commentStart = i; break }
                    }
                }
                if let marker = commentStart {
                    let comment = String(decoding: b[marker..<min(marker + 256, end)], as: UTF8.self).lowercased()
                    if comment.contains("feature") || comment.contains("type:") {
                        if comment.contains("support") { kind = .support }
                        else if ["wall", "shell", "perimeter", "tower", "brim", "skirt"].contains(where: comment.contains) { kind = .shell }
                        else if comment.contains("fill") || comment.contains("solid") { kind = .infill }
                        else { kind = .extrusion }
                    }
                    end = marker
                }
                func digit() -> Bool { cursor < end && b[cursor] >= 48 && b[cursor] <= 57 }
                func upper() -> UInt8 {
                    guard cursor < end else { return 0 }
                    return b[cursor] >= 97 && b[cursor] <= 122 ? b[cursor] - 32 : b[cursor]
                }
                func space() throws {
                    while cursor < end {
                        if b[cursor] == 32 || b[cursor] == 9 { cursor += 1; continue }
                        guard b[cursor] == 40 else { break }
                        // Parenthesised comments are not extrusion words.
                        var depth = 1
                        cursor += 1
                        while cursor < end, depth > 0 {
                            if b[cursor] == 40 { depth += 1 }
                            if b[cursor] == 41 { depth -= 1 }
                            cursor += 1
                        }
                        guard depth == 0 else { throw PrintError.invalidArtifact }
                    }
                }
                try space()
                if upper() == 78, cursor + 1 < end, (48...57).contains(b[cursor+1]) { // N line number
                    cursor += 1
                    while digit() { cursor += 1 }
                    try space()
                }
                let first = upper()
                guard first != 0 else { continue }
                let command: Int
                if first == 71 || first == 77 { // G or M
                    cursor += 1
                    try space()
                    guard digit() else { continue }
                    var number = 0
                    while digit() {
                        number = min(100_000, number * 10 + Int(b[cursor] - 48))
                        cursor += 1
                    }
                    if cursor < end, b[cursor] == 46 { continue } // e.g. G90.1 is not G90
                    if first == 77 {
                        guard number == 82 || number == 83 else { continue }
                        command = -number
                    } else {
                        command = number
                        if (0...3).contains(number) { mode = number }
                        else if ![17,18,19,20,21,90,91,92].contains(number) { mode = nil; continue }
                    }
                } else {
                    guard let mode, [88,89,90,69,70].contains(first), cursor + 1 < end,
                          (43...57).contains(b[cursor+1]) else { continue }
                    command = mode // axis-only continuation of a linear or arc block
                }
                var block = Block(command: command, words: [:], kind: kind)
                if block.isMotion || command == 92 {
                    while cursor < end {
                        try space()
                        guard cursor < end, b[cursor] != 42 else { break } // checksum
                        let byte = upper()
                        guard (65...90).contains(byte) else { throw PrintError.invalidArtifact }
                        let key = Character(UnicodeScalar(byte))
                        cursor += 1
                        try space()
                        let begin = cursor
                        if cursor < end, b[cursor] == 43 || b[cursor] == 45 { cursor += 1 }
                        while digit() { cursor += 1 }
                        if cursor < end, b[cursor] == 46 {
                            cursor += 1
                            while digit() { cursor += 1 }
                        }
                        // Preserve scientific notation for arc parameters in
                        // spaced dialects. X1E2 means X=1, E=2 in compact code.
                        if "IJRP".contains(key), cursor + 1 < end, b[cursor] == 101,
                           (48...57).contains(b[cursor+1]) || [43, 45].contains(b[cursor+1]),
                           b[(cursor+1)..<end].contains(where: { $0 == 69 || $0 == 101 }) {
                            cursor += 1
                            if b[cursor] == 43 || b[cursor] == 45 { cursor += 1 }
                            while digit() { cursor += 1 }
                        }
                        guard "XYZEFIJRP".contains(key) else { continue }
                        guard cursor > begin, cursor - begin <= 64, block.words[key] == nil,
                              let value = Double(String(decoding: b[begin..<cursor], as: UTF8.self)), value.isFinite else {
                            throw PrintError.invalidArtifact
                        }
                        block.words[key] = value
                    }
                }
                if try !visit(block) { return }
            }
        }
    }
}

extension GCodeInspector {
    public static func containsExtruderMotion(_ data: Data) -> Bool {
        var found = false
        try? PrintGCodeReader.scan(data) { block in
            found = block.isMotion && block.words["E"] != nil &&
                block.words.keys.contains(where: { "XYZIJR".contains($0) })
            return !found
        }
        return found
    }
}
