// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloeApp

@MainActor @Suite("LAN print delivery")
struct PrinterDeliveryTests {
    @Test func restrictDestination() throws {
        func target(_ address: String) -> PrinterDestination {
            PrinterDestination(id: UUID(), name: "Fixture", kind: .moonraker, address: address, needsKey: false)
        }
        for valid in ["http://10.0.1.2", "http://printer.local:7125", "https://192.168.2.4", "http://172.31.1.1"] {
            #expect(try target(valid).baseURL().host() != nil)
        }
        for invalid in ["http://172.32.1.2", "http://8.8.8.8", "http://x.local.evil", "http://foo@printer.local",
                        "http://printer.local/path", "file:///tmp", "http://printer.local?key=abc", "http://printer.local:0"] {
            #expect(throws: PrinterIssue.address) { try target(invalid).baseURL() }
        }
    }

    @Test func closingAndReopeningPrintSettings() async throws {
        let id = UUID(), folder = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = PrintProjectDisk(root: folder)
        try await disk.create(PrintProjectDocument(projectID: id))
        let session = try await PrintProjectSession.open(id: id, directory: folder)
        session.layerHeight = 0.25
        try await session.saveSettingsForClose()
        let saved = try await PrintProjectDisk(root: folder).load()
        #expect(saved.layerHeight == 0.25)
        session.layerHeight = .infinity
        await #expect(throws: (any Error).self) { try await session.saveSettingsForClose() }
        #expect(session.hasUnsavedSettings)
        session.discardUnsavedSettings()
        #expect(session.layerHeight == 0.25)
        #expect(!session.hasUnsavedSettings)
    }
}
