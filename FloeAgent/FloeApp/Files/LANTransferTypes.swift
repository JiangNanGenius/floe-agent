// SPDX-License-Identifier: MPL-2.0
import Foundation
import Network
import Security
import os

struct LANPeer: Codable, Sendable, Equatable {
    let alias: String
    let version: String
    let fingerprint: String
    let port: Int
    let deviceModel: String?
    let deviceType: String?
    let `protocol`: String
}
struct LANFile: Codable, Sendable, Identifiable, Equatable {
    let id: String
    let fileName: String
    let size: Int64
    let fileType: String
    let sha256: String?
}
struct LANOutgoing: Sendable, Identifiable {
    let file: LANFile
    let url: URL
    var id: String { file.id }
}
enum LANLimits {
    static let fileCount = 32
    static let totalBytes: Int64 = 2 * 1024 * 1024 * 1024
    static let port = 53317
}
struct LANProgress: Sendable {
    let file: LANFile
    let bytes: Int64 // cumulative for this file
}
enum LANEvent: Sendable {
    case offered(id: UUID, host: String, alias: String, files: [LANFile])
    case progress(LANProgress)
    case received(file: LANFile, url: URL)
    case finished
    case failed(String) // non-sensitive error code
}
typealias LANReport = @Sendable (LANEvent) -> Void

/// One ledger per send. HTTP acknowledgements can precede main-queue delivery
/// of the last progress callback, especially on cancellation or partial sends.
final class LANSendReceipts: Sendable {
    private let confirmed = OSAllocatedUnfairLock(initialState: Set<String>())

    func record(_ event: LANEvent) {
        if case .received(let file, _) = event {
            confirmed.withLock { _ = $0.insert(file.id) }
        }
    }

    func remaining(_ files: [LANOutgoing]) -> [LANOutgoing] {
        let ids = confirmed.withLock { $0 }
        return files.filter { !ids.contains($0.id) }
    }
}

struct LANBatchProgress: Equatable, Sendable {
    let count: Int
    let acknowledged: Int
    let transferred: Int64
    let total: Int64
    let rate: Double?
    var fraction: Double {
        total > 0 ? Double(transferred) / Double(total) : Double(acknowledged) / Double(max(1, count))
    }

    init(files: [LANFile], progress: [String: Int64], completed: Set<String>, elapsed: TimeInterval?) {
        count = files.count
        var done = 0, sent: Int64 = 0, size: Int64 = 0
        for file in files {
            size += file.size
            if completed.contains(file.id) {
                done += 1
                sent += file.size
            } else {
                sent += min(max(0, progress[file.id] ?? 0), file.size)
            }
        }
        acknowledged = done
        transferred = sent
        total = size
        if let elapsed, elapsed.isFinite, elapsed >= 0.5, sent > 0, sent < size {
            rate = Double(sent) / elapsed
        } else {
            rate = nil
        }
    }
}
