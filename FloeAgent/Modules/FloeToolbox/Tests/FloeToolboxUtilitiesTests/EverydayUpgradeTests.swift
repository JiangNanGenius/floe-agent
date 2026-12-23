// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeToolboxUtilities

@Suite struct EverydayUpgradeTests {
    @Test func carryResultAndConvert() throws {
        let value = try EverydayCalculator.evaluate("2+3*4")
        #expect(EverydayUnitConverter.input(for: value, locale: Locale(identifier: "zh_CN")) == "14")
        #expect(EverydayUnitConverter.input(for: .infinity, locale: .current) == nil)
        #expect(EverydayUnitConverter.input(for: 1.5, locale: Locale(identifier: "fr_FR")) == "1,5")
        for (category, from, to, x, y) in [
            (EverydayUnitCategory.time, "h", "min", 1.5, 90.0), (.time, "min", "s", value, 840),
            (.dataSize, "MiB", "B", 1, 1_048_576), (.dataSize, "MB", "B", 1, 1_000_000)
        ] {
            let units = EverydayUnitConverter.units(for: category)
            let a = try #require(units.first { $0.id == from })
            let b = try #require(units.first { $0.id == to })
            #expect(try EverydayUnitConverter.convert(x, from: a, to: b) == y)
            #expect(try EverydayUnitConverter.convert(y, from: b, to: a) == x)
        }
        #expect(EverydayUnitCategory.allCases.allSatisfy { EverydayUnitConverter.units(for: $0).count >= 2 })
    }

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

    @Test func invalidChineseJSON() {
        let input = "{\n  \"中文\": 1,\n  \"第二行\": }\n"
        do {
            _ = try ToolboxJSON.formatWithPosition(input, style: .compact)
            Issue.record("Expected malformed JSON")
        } catch let position as ToolboxJSON.Position {
            #expect(position.line == 3)
            #expect(position.column == 10)
        } catch { Issue.record("Expected an error position") }
    }
}

extension EverydayUpgradeTests {
    @Test func depthAndSizeAreBounded() throws {
        for value in ["", String(repeating: "-", count: 300) + "1",
                      String(repeating: "1^", count: 100) + "1",
                      String(repeating: "(", count: 150) + "2" + String(repeating: ")", count: 150),
                      String(repeating: "9", count: 200_000)] {
            #expect(throws: (any Error).self) { try EverydayCalculator.evaluate(value) }
        }
        #expect(try EverydayCalculator.evaluate("-(2+3)^2") == -25)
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
