// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
@testable import FloeAndroidShellTools

final class ShellBoundedCaptureTests: XCTestCase {
    func testChunkBoundaries() {
        let content = Data(("start\n" + String(repeating: "安装", count: 46000) + "\nErr:7\nexit 100").utf8)
        for size in [1, 65, 127, 200, 8192, content.count] {
            var output = ShellBoundedCapture(limit: 255)
            for offset in stride(from: 0, to: content.count, by: size) {
                output.append(content[offset..<min(content.count, offset + size)])
            }
            XCTAssertTrue(output.truncated)
            XCTAssertLessThanOrEqual(output.text.utf8.count, 255)
            XCTAssertTrue(output.text.hasPrefix("start\n"))
            XCTAssertFalse(output.text.contains("�"))
            XCTAssertTrue(output.text.contains("omitted"))
            XCTAssertTrue(output.text.hasSuffix("Err:7\nexit 100"))
        }
    }

    func testExactAndSmallBounds() {
        var output = ShellBoundedCapture(limit: 4)
        output.append(Data("test".utf8))
        XCTAssertFalse(output.truncated)
        output.append(Data("other".utf8))
        XCTAssertTrue(output.truncated)
        XCTAssertEqual(output.text, "test")
        let preview = ShellBoundedCapture.preview("first" + String(repeating: "a", count: 9999) + "last")
        XCTAssertTrue(preview.hasPrefix("first") && preview.hasSuffix("last"))
        XCTAssertLessThanOrEqual(preview.count, 4096)
    }
}
