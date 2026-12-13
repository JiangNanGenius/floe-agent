// SPDX-License-Identifier: MPL-2.0
import XCTest
import FloeExecution
import SwiftUI
import UIKit
@testable import FloeApp

@MainActor
final class LinuxAccelerationCheckTests: XCTestCase {
    private func outcome(_ check: LinuxAccelerationCheck, _ json: String, exit: Int = 0) -> LinuxAccelerationCheck.Outcome {
        check.evaluate(exit: exit, stdout: json, details: "").outcome
    }

    func testOfflineInstallerAndUnboundDiagnosticsSheet() throws {
        let command = try LocalLinuxAccelerationInstaller.command()
        let payload = try XCTUnwrap(Data(base64Encoded: command.standardInput))
        XCTAssertTrue(payload.starts(with: Data("!<arch>\n".utf8)))
        XCTAssertEqual(command.argv.last?.count, 64)
        let root = FileManager.default.temporaryDirectory
        let owner = LocalLinuxAccelerationOwner(root: root,
            sessions: ShellSessionCenter(backend: UnavailableShellBackend()), conversationID: nil)
        let display = LocalLinuxDisplayOwner(conversationID: nil, workspaceRoot: root,
            resolver: { _, _ in throw CancellationError() },
            services: LocalLinuxDisplayServices(
                startLocalService: { _, _, _ in throw CancellationError() },
                stopLocalService: { _ in }, serviceSnapshot: { _ in fatalError("Unexpected display") },
                activateGuest: { _, _ in throw CancellationError() },
                environmentOwned: { _ in false }, lifecycleEvents: { nil }))
        let host = UIHostingController(rootView: LocalLinuxAccelerationView(owner: owner, display: display))
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 760)
        host.beginAppearanceTransition(true, animated: false)
        host.endAppearanceTransition()
        host.view.layoutIfNeeded()
        XCTAssertFalse(host.view.subviews.isEmpty)
        XCTAssertNil(display.environmentID)
        XCTAssertFalse(owner.isBusy)
        XCTAssertTrue(owner.reports.isEmpty)
        host.beginAppearanceTransition(false, animated: false)
        host.endAppearanceTransition()
    }

    func testInventoryAndPartialEvidenceAreNotHardwareProof() {
        XCTAssertEqual(outcome(.device, "deviceName = Apple M4 GPU"), .enumerated)
        XCTAssertEqual(outcome(.window, "deviceName = Apple M4 GPU"), .unconfirmed)
        XCTAssertEqual(outcome(.window, "", exit: 69), .missing)
        let valid = #"{"probe":"window","schemaVersion":1,"available":true,"hardware":true,"rendered":true,"frames":6,"presented":true,"resized":true}"#
        XCTAssertEqual(outcome(.window, valid), .verified)
        XCTAssertEqual(outcome(.window, valid, exit: 124), .failed)
        XCTAssertEqual(outcome(.window, valid.replacingOccurrences(of: "resized", with: "other")), .failed)
        XCTAssertEqual(outcome(.offscreen, valid), .failed)
        XCTAssertEqual(outcome(.offscreen, valid.replacingOccurrences(of: "window", with: "offscreen")), .verified)
        XCTAssertEqual(outcome(.glx, #"{"probe":"glx","schemaVersion":1,"available":true,"hardware":true,"rendered":true}"#), .failed)
        XCTAssertEqual(outcome(.glx, #"{"probe":"glx","schemaVersion":1,"available":true,"software":true,"rendered":true,"readback":{"match":true}}"#), .software)
    }

    func testRoundTripRequiresAllSixOutputs() {
        let json = #"{"schemaVersion":1,"probe":"video","ok":true,"codec":"h264","frames":3,"hardware":true,"hardwareOutputs":6,"softwareOutputs":0,"failedFrames":0}"#
        XCTAssertEqual(outcome(.video, json), .verified)
        XCTAssertEqual(outcome(.video, json.replacingOccurrences(of: ":6", with: ":3")), .unconfirmed)
        XCTAssertEqual(outcome(.video, json.replacingOccurrences(of: ":6", with: ":null")), .unconfirmed)
        XCTAssertEqual(outcome(.video, json.replacingOccurrences(of: "failedFrames", with: "unknown")), .failed)
    }

    func testBLASChecksActualSubmissionAndFailures() {
        let json = #"{"kind":"floe-blas-probe","ok":true,"gpuSubmitted":1,"gpuCompleted":1,"gpuDispatches":1,"gpuFailed":0,"fallbackCpu":0,"fallbackReference":0}"#
        XCTAssertEqual(outcome(.compute, json), .verified)
        XCTAssertEqual(outcome(.compute, json.replacingOccurrences(of: "fallbackCpu", with: "missing")), .unconfirmed)
        XCTAssertEqual(outcome(.compute, json.replacingOccurrences(of: "gpuCompleted", with: "missing")), .failed)
        XCTAssertEqual(outcome(.compute, json.replacingOccurrences(of: #""fallbackCpu":0"#, with: #""fallbackCpu":1"#)), .unconfirmed)
        XCTAssertEqual(outcome(.compute, #"{"kind":"floe-blas-probe","ok":false,"error":"gpu-unavailable"}"#, exit: 3), .unavailable)
        XCTAssertEqual(LinuxAccelerationCheck.allCases.filter(\.needsScreen), [.window, .glx])
    }
}
