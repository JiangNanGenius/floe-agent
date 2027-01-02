// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
@testable import FloeWindowsCore

final class WindowsApprovalTests: XCTestCase {
    // Strings only. Neither policy tests nor the reviewer execute a command.
    func testNativeGate() async throws {
        for command in [#"Clear-Disk -Number 1"#, #"cmd /c format Z:"#,
                        #"Remove-Item -LiteralPath 'C:\Windows' -Recurse"#,
                        #"rd /s /q D:\"#, #"del /q %USERPROFILE%\*"#,
                        #"Format-Volume -DriveLetter Z"#, #"rm -rf /"#] {
            let result = await HostRunService.approval(try JSONEncoder().encode(command))
            XCTAssertEqual(result, "stopped", command)
        }
        for command in ["Get-Volume", "Get-ChildItem", "echo hello", #"dir D:\资料"#,
                        #"Remove-Item C:\Users\example\project\temp.txt"#] {
            let result = await HostRunService.approval(try JSONEncoder().encode(command))
            XCTAssertEqual(result, "clear", command)
        }
    }
}
