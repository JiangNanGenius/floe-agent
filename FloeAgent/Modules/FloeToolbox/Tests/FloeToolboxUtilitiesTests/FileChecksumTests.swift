// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeToolboxCore
@testable import FloeToolboxUtilities

@Test func checksumsStreamRealBytesAndMatchKnownVectors() async throws {
    let expected: [ToolboxChecksumAlgorithm:String] = [.sha256:"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        .sha512:"ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f",
        .sha1:"a9993e364706816aba3e25717850c26c9cd0d89d",.md5:"900150983cd24fb0d6963f7d28e17f72",.crc32:"352441c2"]
    for (algorithm,hex) in expected {
        let result = try await ToolboxFileChecksum.calculate(algorithm,expectedByteCount:3,read:{ offset,maximum in
            Data(Data("abc".utf8).dropFirst(Int(offset)).prefix(maximum))
        })
        #expect(result.hexadecimal == hex && result.byteCount == 3)
        #expect(result.matches(hex.uppercased()))
        #expect(!result.matches("not a hash"))
    }
}
@Test func checksumRejectsReaderOverflowSourceChangeAndCancellation() async throws {
    await #expect(throws:ToolboxError.self) { try await ToolboxFileChecksum.calculate(.sha256,maximumBytes:8,read:{ _,_ in Data(repeating:0,count:10) }) }
    await #expect(throws:ToolboxError.revisionConflict) { try await ToolboxFileChecksum.calculate(.sha256,expectedByteCount:1,read:{ _,_ in Data() }) }
    let task = Task { try await ToolboxFileChecksum.calculate(.sha256,read:{ _,_ in try await Task.sleep(for:.seconds(5)); return Data() }) }
    task.cancel(); await #expect(throws:CancellationError.self) { try await task.value }
}
@Suite struct EverydayUpgradeTests {
    @Test func listAndDigest() async throws {
        let result = try await ToolboxFileChecksum.calculate(.sha256, expectedByteCount: 3, read: { offset, _ in
            offset == 0 ? Data("abc".utf8) : Data()
        })
        let hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        let wrong = String(repeating: "1", count: 64)
        let file = "报价 1.csv"
        let list = "\(wrong)  other.csv\r\n\(hash) *notes/\(file)\r\n"
        #expect(result.compare(hash.uppercased(), filename: file) == .match)
        #expect(result.compare(list, filename: file) == .match)
        #expect(result.compare("SHA256 (\(file)) = \(hash)", filename: file) == .match)
        #expect(result.compare(list + "\(wrong)  \(file)", filename: file) == .ambiguous)
        #expect(result.compare(list, filename: "absent") == .missing)
        #expect(result.compare(wrong, filename: file) == .mismatch)
        #expect(result.compare("abc", filename: file) == .invalid)
        #expect(result.compare(String(repeating: "a", count: 131_073), filename: file) == .invalid)
        #expect(result.compare(list + "bad entry", filename: file) == .invalid)
    }

    @Test func cancelLargeStream() async throws {
        let size: UInt64 = 4 * 1024 * 1024 * 1024
        let task = Task {
            try await ToolboxFileChecksum.calculate(.sha256, expectedByteCount: size, read: { offset, limit in
                guard offset < 8 * 1024 * 1024 else { throw CancellationError() }
                return Data(repeating: 42, count: limit)
            }, progress: { progress in
                if progress >= 2 * 1024 * 1024 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            })
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(task.isCancelled)
    }
}
