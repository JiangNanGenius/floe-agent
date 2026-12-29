// SPDX-License-Identifier: MPL-2.0
import Foundation
import Network
import Security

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
