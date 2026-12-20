import Foundation
import CryptoKit

public enum BridgeValue: Codable, Sendable, Equatable {
    case string(String), integer(Int64), bool(Bool), array([BridgeValue]), object([String: BridgeValue]), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .integer(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([BridgeValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: BridgeValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public var string: String? { if case .string(let v) = self { v } else { nil } }
    public var integer: Int64? { if case .integer(let v) = self { v } else { nil } }
    public var bool: Bool? { if case .bool(let v) = self { v } else { nil } }
    public var object: [String: BridgeValue]? { if case .object(let v) = self { v } else { nil } }
    public var array: [BridgeValue]? { if case .array(let v) = self { v } else { nil } }
}

public enum BridgeWire {
    public static let version = 1
    public static let port: UInt16 = 43871
    public static let endpoint = URL(string: "http://127.0.0.1:43871/rpc")!
    public static let maximumFrameBytes = 4 * 1_024 * 1_024
    public static let pageBytes = 64 * 1_024
    /// File RPCs may opt in to larger chunks. Terminal I/O and older peers
    /// continue using pageBytes within the same wire-1 envelope.
    public static let maximumFileChunkBytes = 1_024 * 1_024
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
    public static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    public static func pairingVerification(clientKey: Data, serverKey: Data, nonce: String) -> String {
        let identity = Data("Floe bridge pairing v1\0".utf8) + clientKey + serverKey + Data(nonce.utf8)
        let hex = String(digest(identity).prefix(12)).uppercased()
        return stride(from: 0, to: 12, by: 4).map { offset in
            String(hex.dropFirst(offset).prefix(4))
        }.joined(separator: " ")
    }
    public static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)
        } && id != "." && id != ".."
    }
}

public struct BridgeRequestBody: Codable, Sendable {
    public var version: Int
    public var id: UUID
    public var clientKey: Data
    public var issuedAt: Int64
    public var method: String
    public var payload: [String: BridgeValue]
    public init(clientKey: Data, method: String, payload: [String: BridgeValue], id: UUID = UUID()) {
        self.version = BridgeWire.version; self.id = id; self.clientKey = clientKey
        self.issuedAt = Int64(Date().timeIntervalSince1970 * 1_000)
        self.method = method; self.payload = payload
    }
}
public struct BridgeRequest: Codable, Sendable {
    public var body: BridgeRequestBody
    public var signature: Data
    public init(body: BridgeRequestBody, key: Curve25519.Signing.PrivateKey) throws {
        self.body = body; self.signature = try key.signature(for: BridgeWire.encode(body))
    }
    public func verify(now: Date = Date()) throws {
        guard abs(now.timeIntervalSince1970 - Double(body.issuedAt) / 1_000) <= 90,
              try Curve25519.Signing.PublicKey(rawRepresentation: body.clientKey)
                .isValidSignature(signature, for: BridgeWire.encode(body)) else { throw BridgeFailure.authentication }
        guard body.version == BridgeWire.version else { throw BridgeFailure.incompatible }
    }
}
public struct BridgeResponseBody: Codable, Sendable {
    public var version: Int = BridgeWire.version
    public var id: UUID
    public var serverKey: Data
    public var result: [String: BridgeValue]
    public var error: String?
    public init(id: UUID, serverKey: Data, result: [String: BridgeValue] = [:], error: String? = nil) {
        self.id = id; self.serverKey = serverKey; self.result = result; self.error = error
    }
}
public struct BridgeResponse: Codable, Sendable {
    public var body: BridgeResponseBody
    public var signature: Data
    public init(body: BridgeResponseBody, key: Curve25519.Signing.PrivateKey) throws {
        self.body = body; self.signature = try key.signature(for: BridgeWire.encode(body))
    }
    public func verified(for request: BridgeRequestBody, pinnedKey: Data?) throws -> [String: BridgeValue] {
        guard body.id == request.id,
              pinnedKey == nil || pinnedKey == body.serverKey,
              try Curve25519.Signing.PublicKey(rawRepresentation: body.serverKey)
                .isValidSignature(signature, for: BridgeWire.encode(body)) else { throw BridgeFailure.authentication }
        guard body.version == BridgeWire.version else { throw BridgeFailure.incompatible }
        if let error = body.error { throw BridgeFailure.remote(error) }
        return body.result
    }
}
public enum BridgeFailure: Error, LocalizedError, Sendable {
    case authentication, disconnected, pending, remote(String), unsafePath, incompatible, invalidResponse, ambiguous
    /// The paired companion predates the additive absolute-file read method.
    case unsupportedAbsoluteRead
    /// The absolute path is not an ordinary readable file, or changed identity.
    case unsafeAbsolutePath
    /// The canonical target matches the workspace secret-file exclusions.
    case protectedSecretPath
    /// The paired companion predates project continuation and follow-up RPCs.
    case unsupportedProjectFollowUp
    public var errorDescription: String? {
        switch self {
        case .authentication: "The Mac connection could not be verified. Reconnect in Settings."
        case .disconnected: "The Mac bridge is disconnected. Reconnect or choose a backup environment."
        case .pending: "Confirm this connection in Floe Bridge on this Mac."
        case .remote(let text): text
        case .unsafePath: "This file is outside the selected workspace."
        case .unsupportedAbsoluteRead: Self.message(
            "Update Floe Bridge on this Mac to read absolute paths. This companion does not support them.",
            "请更新此 Mac 上的 Floe Bridge 后再读取绝对路径。当前配套应用不支持该操作。")
        case .unsafeAbsolutePath: Self.message(
            "This Mac path is not a readable regular file.",
            "该 Mac 路径不是可读取的普通文件。")
        case .protectedSecretPath: Self.message(
            "This path is protected credential material and cannot be read through the Mac bridge.",
            "该路径属于受保护的凭据文件，不能通过 Mac 桥读取。")
        case .unsupportedProjectFollowUp: Self.message(
            "Update Floe Bridge on this Mac to use project continuation and proactive quote drafts. No command was run.",
            "请更新此 Mac 上的 Floe Bridge 后再使用项目接续与主动报价草稿。未执行任何命令。")
        case .incompatible: Self.message("Update Floe and Floe Bridge to compatible versions.", "请将 Floe 和 Floe Bridge 更新到兼容的版本。")
        case .invalidResponse: Self.message("The Mac response was incomplete or invalid. Reconnect and inspect the existing task.", "Mac 返回的数据不完整或无效。请重新连接并检查原任务。")
        case .ambiguous: "The connection ended before the result arrived. Reconnect and inspect the existing job; it was not run again."
        }
    }
    private static func message(_ english: String, _ chinese: String) -> String {
        Locale.current.language.languageCode?.identifier == "zh" ? chinese : english
    }
}
