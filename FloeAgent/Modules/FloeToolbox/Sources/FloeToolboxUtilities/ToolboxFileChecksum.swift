// SPDX-License-Identifier: MPL-2.0
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import FloeToolboxCore

public enum ToolboxChecksumAlgorithm: String, CaseIterable, Codable, Sendable { case sha256, sha512, sha1, md5, crc32 }
public struct ToolboxChecksum: Sendable, Equatable {
    public let algorithm: ToolboxChecksumAlgorithm
    public let hexadecimal: String
    public let byteCount: UInt64
    public func matches(_ candidate: String) -> Bool {
        let value = candidate.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        guard value.utf8.count == hexadecimal.utf8.count, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
        return value == hexadecimal
    }
}
public typealias ToolboxByteReader = @Sendable (_ offset: UInt64, _ maximumBytes: Int) async throws -> Data
private enum ChecksumState {
    case sha256(SHA256), sha512(SHA512), sha1(Insecure.SHA1), md5(Insecure.MD5), crc32(UInt32)
    init(_ algorithm: ToolboxChecksumAlgorithm) {
        switch algorithm {
        case .sha256: self = .sha256(SHA256())
        case .sha512: self = .sha512(SHA512())
        case .sha1: self = .sha1(Insecure.SHA1())
        case .md5: self = .md5(Insecure.MD5())
        case .crc32: self = .crc32(0xffffffff)
        }
    }
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 0 ? value >> 1 : (value >> 1)^0xedb88320 }
        return value
    }
    mutating func update(_ bytes: Data) {
        switch self {
        case .sha256(var value): value.update(data:bytes); self = .sha256(value)
        case .sha512(var value): value.update(data:bytes); self = .sha512(value)
        case .sha1(var value): value.update(data:bytes); self = .sha1(value)
        case .md5(var value): value.update(data:bytes); self = .md5(value)
        case .crc32(var value):
            for byte in bytes { value = Self.table[Int((value^UInt32(byte))&255)]^(value >> 8) }
            self = .crc32(value)
        }
    }
    var hexadecimal: String {
        let bytes: [UInt8]
        switch self {
        case .sha256(let value): bytes = Array(value.finalize())
        case .sha512(let value): bytes = Array(value.finalize())
        case .sha1(let value): bytes = Array(value.finalize())
        case .md5(let value): bytes = Array(value.finalize())
        case .crc32(let value): return String(format:"%08x",value^0xffffffff)
        }
        return bytes.map { String(format:"%02x",$0) }.joined()
    }
}
public enum ToolboxFileChecksum {
    /// Reader adapts the existing selected-file service. This module chooses no directory or interpreter.
    public static func calculate(_ algorithm: ToolboxChecksumAlgorithm, expectedByteCount: UInt64? = nil,
                                 maximumBytes: UInt64 = 32*1024*1024*1024, read: ToolboxByteReader,
                                 progress: @Sendable (UInt64) async -> Void = { _ in }) async throws -> ToolboxChecksum {
        guard maximumBytes > 0, maximumBytes <= 1024*1024*1024*1024,
              expectedByteCount.map({ $0 <= maximumBytes }) ?? true else { throw ToolboxError.limit("checksum size") }
        var state = ChecksumState(algorithm), offset: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let count = Int(min(65536,maximumBytes-offset+1))
            let bytes = try await read(offset,count); try Task.checkCancellation()
            guard bytes.count <= count, UInt64(bytes.count) <= maximumBytes-offset else { throw ToolboxError.limit("checksum reader") }
            if bytes.isEmpty { break }
            state.update(bytes); offset += UInt64(bytes.count); await progress(offset)
        }
        guard expectedByteCount.map({ $0 == offset }) ?? true else { throw ToolboxError.revisionConflict }
        return ToolboxChecksum(algorithm:algorithm,hexadecimal:state.hexadecimal,byteCount:offset)
    }
}
