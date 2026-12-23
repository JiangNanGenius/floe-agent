// SPDX-License-Identifier: MPL-2.0
import Foundation
import GRDB
import Testing
import FloeAssistantKit

@Test func assistantProfileDoesNotResurrectOrCrossProjects() throws {
    let db = try DatabaseQueue()
    let source = try AssistantFollowUpStore(database: db)
    let project = UUID()
    let saved = try source.saveNote(.init(category: .project, text: "quote draft", workspaceID: project))
    var change = saved
    change.text = "quote revision"
    let newer = try source.saveNote(change)
    #expect(throws: AssistantError.sourceChanged) { try source.forgetNote(saved) }
    let reopened = try AssistantFollowUpStore(database: db)
    let profile = try reopened.personalContext()
    #expect(profile.relevant(to: "quote", project: UUID()).isEmpty)
    #expect(profile.relevant(to: "quote", project: project) == [newer])
    try reopened.pauseContext(true)
    #expect(try source.personalContext().relevant(to: "quote", project: project).isEmpty)
    #expect(throws: AssistantError.ruleUnavailable) { try source.saveNote(newer) }
    try reopened.forgetNote(newer)
    try source.pauseContext(false)
    #expect(throws: AssistantError.sourceChanged) { try source.saveNote(newer) }
    #expect(try source.personalContext().notes.isEmpty)
}

@Test func assistantQuietOvernightAndBoundedRecall() throws {
    let store = try AssistantFollowUpStore(database: DatabaseQueue())
    for text in ["24:10-10:00", "11:00-11:00", "1:00-2:00", "x", ""] {
        #expect(!AssistantNote(category: .quiet, text: text).valid)
    }
    var quiet = try store.saveNote(.init(category: .quiet, text: "22:30-07:00"))
    for i in 0..<6 { try store.saveNote(.init(category: .preference, text: "style \(i)")) }
    let profile = try store.personalContext()
    #expect(profile.quiet(hour: 22, minute: 30))
    #expect(profile.quiet(hour: 6, minute: 59))
    #expect(!profile.quiet(hour: 7, minute: 0))
    #expect(profile.relevant(to: "", project: nil).count == 3)
    quiet.paused = true
    try store.saveNote(quiet)
    #expect(try !store.personalContext().quiet(hour: 23, minute: 0))
}

@Test func assistantChineseProjectRecall() throws {
    let store = try AssistantFollowUpStore(database: DatabaseQueue())
    let project = UUID()
    var note = try store.saveNote(.init(category: .project, text: "报价只看含税价", workspaceID: project))
    func hits(_ id: UUID) throws -> Int {
        try store.personalContext().relevant(to: "这个项目的报价更新了吗", project: id).count
    }
    #expect(try hits(project) == 1)
    #expect(try hits(UUID()) == 0)
    note.paused = true
    note = try store.saveNote(note)
    #expect(try hits(project) == 0)
    note.paused = false
    note = try store.saveNote(note)
    #expect(try hits(project) == 1)
    try store.forgetNote(note)
    #expect(try hits(project) == 0)
}
