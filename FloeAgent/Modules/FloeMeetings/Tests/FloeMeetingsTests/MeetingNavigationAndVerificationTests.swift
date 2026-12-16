// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
@testable import FloeMeetings

final class MeetingNavigationAndVerificationTests: XCTestCase {
    private var dbURL: URL?

    override func tearDown() {
        if let dbURL { TestServices.cleanup(dbURL) }
        dbURL = nil
        super.tearDown()
    }

    func testAudioNavigationMapsChunksToOriginalAndStepsAcrossBoundaries() async throws {
        let (service, url) = try TestServices.makeService()
        dbURL = url
        let meeting = try await service.createMeeting(title: "Navigation")
        let chunk = try await TestServices.importedSession(service, meeting: meeting)
        let other = try await TestServices.importedSession(service, meeting: meeting)

        _ = try await service.appendFinal(meeting: meeting, session: chunk, text: "First",
                                          range: try MediaTimeRange(start: 0, end: 2))
        _ = try await service.appendFinal(meeting: meeting, session: chunk, text: "Second",
                                          range: try MediaTimeRange(start: 4, end: 6))
        _ = try await service.appendFinal(meeting: meeting, session: chunk, text: "   ",
                                          range: try MediaTimeRange(start: 6.5, end: 7))
        _ = try await service.appendFinal(meeting: meeting, session: other, text: "Other recording",
                                          range: try MediaTimeRange(start: 1, end: 3))

        let original = CaptureSessionID()
        let stops = MeetingAudioNavigation.stops(
            segments: try await service.transcript(meeting: meeting),
            originalSession: { $0 == chunk ? original : other },
            sessionOrder: [original, other],
            isPlayableSession: { _ in true })
        XCTAssertEqual(stops.count, 3)
        XCTAssertEqual(stops.map(\.text), ["First", "Second", "Other recording"])
        XCTAssertTrue(stops.prefix(2).allSatisfy { $0.originalSessionID == original })

        XCTAssertEqual(MeetingAudioNavigation.activeStop(in: stops, session: original, at: 1.5)?.text, "First")
        XCTAssertEqual(MeetingAudioNavigation.activeStop(in: stops, session: original, at: 3.0)?.text, "First",
                       "A silence gap keeps the preceding stop active")
        XCTAssertEqual(MeetingAudioNavigation.activeStop(in: stops, session: original, at: 5.0)?.text, "Second")
        XCTAssertNil(MeetingAudioNavigation.activeStop(in: stops, session: other, at: -1))

        XCTAssertNil(MeetingAudioNavigation.adjacentStop(in: stops, from: stops[0].segmentID, direction: .previous))
        XCTAssertEqual(MeetingAudioNavigation.adjacentStop(in: stops, from: stops[0].segmentID, direction: .next)?.text, "Second")
        XCTAssertEqual(MeetingAudioNavigation.adjacentStop(in: stops, from: stops[1].segmentID, direction: .next)?.text, "Other recording")
        XCTAssertNil(MeetingAudioNavigation.adjacentStop(in: stops, from: stops[2].segmentID, direction: .next))
        XCTAssertEqual(MeetingAudioNavigation.adjacentStop(in: stops, from: stops[2].segmentID, direction: .next, wrap: true)?.text, "First")
        XCTAssertEqual(MeetingAudioNavigation.adjacentStop(in: stops, from: nil, direction: .previous)?.text, "Other recording")
        XCTAssertTrue(MeetingAudioNavigation.canStep(in: stops, from: stops[1].segmentID, direction: .next))
        XCTAssertFalse(MeetingAudioNavigation.canStep(in: stops, from: stops[2].segmentID, direction: .next))
        XCTAssertEqual(MeetingAudioNavigation.clampedSeekTime(99, in: stops[1]), 6)
        XCTAssertEqual(MeetingAudioNavigation.clampedSeekTime(.nan, in: stops[1]), 4)
    }

    func testEditedTodoUpdatesNormalizedKeyAndUserReaddReopensDismissed() async throws {
        let (service, url) = try TestServices.makeService()
        dbURL = url
        let meeting = try await service.createMeeting(title: "Todos")
        let session = try await TestServices.importedSession(service, meeting: meeting)
        let created = try await service.addTodo(meeting: meeting, text: "Draft notes", origin: .aiProposed)
        let edited = try await service.updateTodo(created.id, meeting: meeting, text: "  Send   final notes ", status: .done)
        XCTAssertEqual(edited.normalizedText, "send final notes")

        // Reopen the database from disk: the new normalized key must persist.
        let reopened = MeetingService(database: try MeetingDatabase(path: url.path))
        let proposal = try await reopened.addTodo(meeting: meeting, text: "send final NOTES", origin: .aiProposed)
        XCTAssertEqual(proposal.id, created.id)
        XCTAssertEqual(proposal.status, .done)
        XCTAssertEqual(proposal.text, "Send   final notes")
        let countAfterProposal = try await reopened.todos(meeting: meeting).count
        XCTAssertEqual(countAfterProposal, 1)

        _ = try await reopened.updateTodo(created.id, meeting: meeting, status: .dismissed)
        let anchor = SourceReference.recording(session: session, range: try MediaTimeRange(start: 3, end: 5))
        let readded = try await reopened.addTodo(meeting: meeting, text: "Send final notes", source: anchor, origin: .user)
        XCTAssertEqual(readded.id, created.id)
        XCTAssertEqual(readded.status, .open)
        XCTAssertEqual(readded.source, anchor)
        let countAfterReadd = try await reopened.todos(meeting: meeting).count
        XCTAssertEqual(countAfterReadd, 1)

        await XCTAssertThrowsErrorAsync(try await reopened.updateTodo(created.id, meeting: meeting, text: "   "))
        await XCTAssertThrowsErrorAsync(try await reopened.addTodo(meeting: meeting, text: "", origin: .user))
    }

    func testUnifiedMinutesAndVerifiedExportReadback() async throws {
        let (service, url) = try TestServices.makeService()
        dbURL = url
        let meeting = try await service.createMeeting(title: "Weekly 周会")
        let session = try await TestServices.importedSession(service, meeting: meeting)
        let speaker = try await service.addSpeaker(meeting: meeting, label: "Li", userNamed: true)
        let s1 = try await service.appendFinal(meeting: meeting, session: session,
                                               text: "确认发布 & <范围>", range: try MediaTimeRange(start: 0, end: 2),
                                               speaker: speaker.id)
        let s2 = try await service.appendFinal(meeting: meeting, session: session,
                                               text: "Ship Friday", range: try MediaTimeRange(start: 3, end: 5))
        let todo = try await service.addTodo(meeting: meeting, text: "Send recap", origin: .user)
        _ = try await service.updateTodo(todo.id, meeting: meeting, status: .done)
        _ = try await service.addTodo(meeting: meeting, text: "Book room", origin: .aiProposed)
        let dismissed = try await service.addTodo(meeting: meeting, text: "Ignore me", origin: .user)
        _ = try await service.updateTodo(dismissed.id, meeting: meeting, status: .dismissed)
        _ = try await service.recordDecision(meeting: meeting, text: "Keep original")
        _ = try await service.addNote(meeting: meeting, body: "Budget OK")
        _ = try await service.recordSummary(meeting: meeting, kind: .first, text: "Ship Friday.")

        let input = MeetingMinutesInput(
            title: "Weekly 周会", segments: [s1, s2], speakers: [speaker],
            notes: try await service.notes(meeting: meeting), todos: try await service.todos(meeting: meeting),
            decisions: try await service.decisions(meeting: meeting), summaries: try await service.summaries(meeting: meeting),
            personalNotes: "个人笔记内容")
        let md = try MeetingExport.minutesData(input: input, format: .markdown)
        let text = String(decoding: md, as: UTF8.self)
        XCTAssertTrue(text.contains("# Weekly 周会"))
        XCTAssertTrue(text.contains("[x] Send recap") && text.contains("[ ] Book room"))
        XCTAssertFalse(text.contains("Ignore me"), "Dismissed todos are excluded from unified minutes")
        XCTAssertTrue(text.contains("Li: 确认发布 & <范围>"))
        XCTAssertTrue(text.contains("个人笔记内容"))

        let mdProof = try MeetingExportVerifier.verify(data: md, format: .markdown, expectedCues: 2)
        XCTAssertEqual(mdProof.itemCount, 2)
        XCTAssertEqual(mdProof.sha256, MeetingExportVerifier.sha256Hex(md))

        let cues = try MeetingExport.cues(segments: [s1, s2])
        let srt = try MeetingExport.captionData(cues: cues, format: .srt)
        XCTAssertEqual(try MeetingExportVerifier.verify(data: srt, format: .srt, expectedCues: 2).itemCount, 2)
        XCTAssertThrowsError(try MeetingExportVerifier.verify(data: srt, format: .srt, expectedCues: 1))
        XCTAssertThrowsError(try MeetingExportVerifier.verify(data: Data(), format: .txt))
        XCTAssertThrowsError(try MeetingExportVerifier.verifyPDF(data: Data("%PDF-1.4\nbroken".utf8)))
        XCTAssertThrowsError(try MeetingExportVerifier.verifyDOCX(data: Data([0x50, 0x4B, 0x03, 0x04]) + Data("broken".utf8)))
    }
}

private func XCTAssertThrowsErrorAsync(_ expression: @autoclosure () async throws -> Any,
                                       file: StaticString = #filePath, line: UInt = #line) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch {
        // Expected failure.
    }
}
