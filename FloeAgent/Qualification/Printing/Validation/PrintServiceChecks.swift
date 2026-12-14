// SPDX-License-Identifier: MPL-2.0
// Compile with the shipping transport. Only the ephemeral loopback server is used.
import Foundation
import CryptoKit

@main struct PrintServiceChecks {
    static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = Data(String(repeating: "; Floe local-only transport fixture\n", count: 12000).utf8)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let file = folder.appendingPathComponent(hash + ".gcode")
        try data.write(to: file)
        for kind in PrinterDestination.Kind.allCases {
            let target = PrinterDestination(id: UUID(), name: "Fixture", kind: kind, address: "http://127.0.0.1:" + CommandLine.arguments[1], needsKey: true)
            let client = PrinterTransport(printer: target, key: "fixture")
            do {
                try await PrinterTransport(printer: target, key: "invalid").check()
                fatalError("Accepted invalid credentials")
            } catch PrinterIssue.unauthorized {}
            do {
                try await PrinterTransport(printer: target, key: "redirect").check()
                fatalError("Accepted redirection")
            } catch PrinterIssue.unsupported {}
            var item = PrinterReceipt(id: UUID(), printer: target.id, project: UUID(), plate: UUID(),
                                      revision: 1, digest: hash, byteCount: data.count, created: Date(), phase: .sending)
            var missing = item
            missing.phase = .uncertain
            let absent = try await client.status(missing)
            precondition(absent.phase == .absent)
            do {
                try await client.upload(item, from: file, validate: { throw PrinterIssue.stale }, progress: { _ in })
                fatalError("Stale upload")
            } catch PrinterIssue.stale {}
            try await client.upload(item, from: file, validate: {}, progress: { _ in })
            for desired in [PrinterReceipt.Phase.received, .other, .printing, .paused, .finished] {
                item = try await client.status(item)
                precondition(item.phase == desired, "expected \(desired), saw \(item.phase)")
                if desired == .printing { precondition(item.fraction == 0.375) }
                if desired == .other { precondition(item.fraction == nil) }
            }
            item.phase = .sending
            do {
                try await client.upload(item, from: file, validate: {}, progress: { _ in })
                fatalError("Duplicate upload")
            } catch PrinterIssue.conflict {}
            var retry = PrinterReceipt(id: UUID(), printer: target.id, project: UUID(), plate: UUID(),
                                       revision: 2, digest: hash, byteCount: data.count, created: Date(), phase: .sending)
            do {
                try await PrinterTransport(printer: target, key: "lost-reply").upload(retry, from: file, validate: {}, progress: { _ in })
                fatalError("Lost reply treated as success")
            } catch is URLError {}
            retry.phase = .uncertain
            let recovered = try await client.status(retry)
            precondition(recovered.phase == .received)
            print(kind.rawValue, "auth, redirect, stale, upload, duplicate, idle, unrelated, progress, pause, complete, lost receipt OK")
        }
    }
}
