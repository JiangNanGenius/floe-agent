// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Preserve the command header and the last diagnostic, including across PTY polls.
/// The transport cursor still advances by every received byte.
struct ShellBoundedCapture {
    private let limit: Int
    private var head = Data()
    private var tail = Data()
    private(set) var truncated = false
    private static let marker = Data("\n[intermediate output omitted]\n".utf8)

    init(limit: Int) { self.limit = max(0, limit) }

    var remaining: Int { truncated ? 0 : limit - head.count }

    mutating func append(_ bytes: Data) {
        if !truncated && bytes.count <= remaining {
            head.append(bytes)
            return
        }
        // Tiny caller-selected caps keep the existing prefix-only semantics.
        if limit < 128 {
            head.append(bytes.prefix(remaining))
            truncated = true
            return
        }
        let front = limit / 2
        let end = limit - front - Self.marker.count
        if !truncated {
            head.append(bytes.prefix(max(0, front - head.count)))
            tail = Data(head.dropFirst(front).suffix(end))
            head = Data(head.prefix(front))
            truncated = true
        }
        if bytes.count >= end {
            tail = Data(bytes.suffix(end))
        } else {
            tail.removeFirst(max(0, tail.count + bytes.count - end))
            tail.append(bytes)
        }
    }

    var text: String {
        if !truncated || limit < 128 { return String(decoding: head, as: UTF8.self) }
        // Discard incomplete scalars at the cut. Never fuse two unrelated lines.
        var prefix = head
        if let start = prefix.suffix(4).lastIndex(where: { $0 & 0xC0 != 0x80 }),
           String(data: prefix[start...], encoding: .utf8) == nil {
            prefix.removeSubrange(start...)
        }
        return String(decoding: prefix + Self.marker + tail.drop(while: { $0 & 0xC0 == 0x80 }), as: UTF8.self)
    }

    static func preview(_ text: String) -> String {
        guard text.count > 4096 else { return text }
        return String(text.prefix(1950)) + "\n[intermediate output omitted]\n" + String(text.suffix(2050))
    }
}
