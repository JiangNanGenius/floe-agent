// SPDX-License-Identifier: MPL-2.0
// Compile with the shipping transport. Only the ephemeral loopback server is used.
import Foundation
import CryptoKit

@main struct PrintServiceChecks {
    static func main() async throws {
        guard CommandLine.arguments.count == 2, let port = UInt16(CommandLine.arguments[1]), port > 0
        else { throw PrinterIssue.address }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = Data(String(repeating: "; Floe local-only transport fixture\n", count: 12000).utf8)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let file = folder.appendingPathComponent(hash + ".gcode")
        try data.write(to: file)
        for kind in PrinterDestination.Kind.allCases {
            let target = PrinterDestination(id: UUID(), name: "Fixture", kind: kind, address: "http://127.0.0.1:\(port)", needsKey: true)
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
            var changed = data
            changed[1] = 0x41
            try changed.write(to: file, options: .atomic)
            do {
                try await client.upload(item, from: file, validate: {}, progress: { _ in })
                fatalError("Accepted a changed slice with unchanged size")
            } catch PrinterIssue.stale {}
            try data.write(to: file, options: .atomic)
            try await client.upload(item, from: file, validate: {}, progress: { _ in })
            for desired in [PrinterReceipt.Phase.received, .other, .printing, .paused, .finished] {
                item = try await client.status(item)
                precondition(item.phase == desired, "expected \(desired), saw \(item.phase)")
                if desired == .printing { precondition(item.fraction == 0.375 && item.observedRunning) }
                if desired == .paused { precondition(item.fraction == 0.4 && item.observedRunning) }
                if desired == .finished { precondition(item.fraction == 1 && item.phase.terminal) }
                if desired == .other || desired == .received { precondition(item.fraction == nil && !item.observedRunning) }
            }
            let completed = item
            let unchanged = try await client.status(completed)
            precondition(unchanged == completed)
            item.phase = .sending
            do {
                try await client.upload(item, from: file, validate: {}, progress: { _ in })
                fatalError("Duplicate upload")
            } catch PrinterIssue.conflict {}
            let retry = PrinterReceipt(id: UUID(), printer: target.id, project: completed.project, plate: UUID(),
                                       revision: 2, digest: hash, byteCount: data.count, created: Date(), phase: .sending)
            do {
                try await PrinterTransport(printer: target, key: "lost-reply").upload(retry, from: file, validate: {}, progress: { _ in })
                fatalError("Lost reply treated as success")
            } catch is URLError {}
            // Restore the interrupted receipt through the same Codable format and
            // recovery path as PrintDeliveryStore. A refresh must only issue GETs.
            let persisted = try JSONEncoder().encode([completed, retry])
            let restored = PrintDeliveryRecovery.restoredJobs(try JSONDecoder().decode([PrinterReceipt].self, from: persisted))
            precondition(restored[0].phase == .finished && restored[1].phase == .uncertain)
            let recovered = try await client.status(restored[1])
            precondition(recovered.phase == .received && !recovered.observedRunning && recovered.lastUpdate != nil)
            let receipts = [restored[0], recovered]
            let plate = PrintDeliveryRecovery.summarize(plateID: retry.plate, plateResultAsset: file.lastPathComponent, receipts: receipts)
            precondition(plate.latest?.id == retry.id && plate.activeCount == 1 && plate.totalCount == 1 && plate.latestMatchesCurrentSlice)
            let previous = PrintDeliveryRecovery.summarize(plateID: completed.plate, plateResultAsset: "changed.gcode", receipts: receipts)
            precondition(previous.latest?.id == completed.id && previous.activeCount == 0 && !previous.latestMatchesCurrentSlice)
            // Reject a remote peer claiming a forbidden action even when all
            // actual client requests were file-only and no command was sent.
            for response in ["reported-start", "reported-queue"] {
                let probe = PrinterReceipt(id: UUID(), printer: target.id, project: retry.project, plate: retry.plate,
                                           revision: 3, digest: hash, byteCount: data.count, created: Date(), phase: .sending)
                do {
                    try await PrinterTransport(printer: target, key: response).upload(probe, from: file, validate: {}, progress: { _ in })
                    fatalError("Accepted an automatic action reported by a fixture")
                } catch PrinterIssue.remoteStart {}
            }
            print(kind.rawValue, "auth, redirect, stale, digest, upload, duplicate, idle, unrelated, progress, pause, complete, lost receipt, plate recovery, remote action rejection OK")
        }
    }
}
