// FloeWindowsCoreTests — offline protocol and engine-loop tests.
// No network, no device: the provider adapter is replaced by a canned
// script adapter through the engine's explicit test seam.

import XCTest
import Foundation
import FloeModels
import FloeProviders
@testable import FloeWindowsCore

final class WireProtocolTests: XCTestCase {

    func testDecodeStartOperation() throws {
        let json = """
        {"v":1,"op":"start","id":"run-1","baseUrl":"https://api.example.com/v1",
         "key":"sk-test","model":"test-model","provider":"chat","mode":"agent",
         "messages":[{"role":"system","content":"You are helpful."},
                     {"role":"user","content":"Hello"}],
         "tools":[{"name":"exec.shell","description":"Run a command",
                   "parameters":{"type":"object","properties":{"command":{"type":"string"}}}}],
         "db":"C:\\\\floe\\\\engine.db","conversationId":"2A183FBF-3F38-4D0F-9C6B-6D8E90123456"}
        """
        let inbound = try WireInbound(jsonData: Data(json.utf8))
        guard case .start(let start) = inbound else { return XCTFail("expected start") }
        XCTAssertEqual(start.id, "run-1")
        XCTAssertEqual(start.provider, .chat)
        XCTAssertEqual(start.mode, .agent)
        XCTAssertEqual(start.messages.count, 2)
        XCTAssertEqual(start.tools.count, 1)
        XCTAssertEqual(start.tools[0].name, "exec.shell")
        XCTAssertEqual(start.conversationId.uuidString, "2A183FBF-3F38-4D0F-9C6B-6D8E90123456")
    }

    func testRejectsUnsupportedVersion() {
        let json = #"{"v":2,"op":"cancel","id":"x"}"#
        XCTAssertThrowsError(try WireInbound(jsonData: Data(json.utf8))) { error in
            guard case WireError.unsupportedVersion = error else {
                return XCTFail("expected unsupportedVersion, got \(error)")
            }
        }
    }

    func testRejectsUnknownOp() {
        let json = #"{"v":1,"op":"restart","id":"x"}"#
        XCTAssertThrowsError(try WireInbound(jsonData: Data(json.utf8)))
    }

    func testDecodeResultCancelSteer() throws {
        let result = try WireInbound(jsonData: Data(#"{"v":1,"op":"result","id":"r","callId":"c","text":"out","error":false}"#.utf8))
        guard case .result(let r) = result else { return XCTFail() }
        XCTAssertEqual(r.callId, "c")
        XCTAssertFalse(r.error)

        let cancel = try WireInbound(jsonData: Data(#"{"v":1,"op":"cancel","id":"r"}"#.utf8))
        guard case .cancel(let c) = cancel else { return XCTFail() }
        XCTAssertEqual(c.id, "r")

        let steer = try WireInbound(jsonData: Data(#"{"v":1,"op":"steer","id":"r","text":"faster"}"#.utf8))
        guard case .steer(let s) = steer else { return XCTFail() }
        XCTAssertEqual(s.text, "faster")
    }

    func testEncodeDeltaEvent() throws {
        let text = try WireOutboundEvent.delta(id: "run-1", text: "hi").encodedString()
        XCTAssertTrue(text.contains("\"v\":1"))
        XCTAssertTrue(text.contains("\"event\":\"delta\""))
        XCTAssertTrue(text.contains("\"text\":\"hi\""))
    }

    func testEncodeToolEventWithArgumentsObject() throws {
        let event = WireOutboundEvent.tool(
            id: "run-1", callId: "call-9",
            name: "exec.shell",
            arguments: .object(["command": .string("ls")]))
        let text = try event.encodedString()
        XCTAssertTrue(text.contains("\"callId\":\"call-9\""))
        XCTAssertTrue(text.contains("\"name\":\"exec.shell\""))
        XCTAssertTrue(text.contains("\"command\":\"ls\""))
    }

    func testEncodeTerminalEvents() throws {
        for (event, marker) in [
            (WireOutboundEvent.done(id: "r"), "\"done\""),
            (WireOutboundEvent.error(id: "r", text: "boom"), "\"error\""),
            (WireOutboundEvent.cancelled(id: "r"), "\"cancelled\""),
        ] {
            let text = try event.encodedString()
            XCTAssertTrue(text.contains(marker), "\(text) must contain \(marker)")
        }
    }

    func testDataURLParsing() {
        let parsed = HostRunService.parseDataURL("data:image/png;base64,aGVsbG8=")
        XCTAssertEqual(parsed?.mimeType, "image/png")
        XCTAssertEqual(parsed?.base64, "aGVsbG8=")
        XCTAssertNil(HostRunService.parseDataURL("https://example.com/x.png"))
    }
}
