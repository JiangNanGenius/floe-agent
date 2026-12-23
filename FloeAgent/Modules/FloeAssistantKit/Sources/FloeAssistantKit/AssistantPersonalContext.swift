// SPDX-License-Identifier: MPL-2.0
import Foundation
import GRDB

/// Local assistant context only. A note can never confer device or file access.
public struct AssistantNote: Identifiable, Codable, Sendable, Equatable {
    public enum Category: String, Codable, Sendable, CaseIterable {
        case preference, goal, project, todo, quiet
    }
    public let id: UUID
    public let revision: Int
    public var category: Category
    public var text: String
    public var workspaceID: UUID?
    public var paused: Bool

    public init(category: Category, text: String, workspaceID: UUID? = nil) {
        self.init(id: UUID(), revision: 0, category: category, text: text, workspaceID: workspaceID, paused: false)
    }

    fileprivate init(id: UUID, revision: Int, category: Category, text: String, workspaceID: UUID?, paused: Bool) {
        self.id = id
        self.revision = revision
        self.category = category
        self.text = text
        self.workspaceID = workspaceID
        self.paused = paused
    }

    private var interval: (Int, Int)? {
        func minutes(_ value: Substring) -> Int? {
            let parts = value.split(separator: ":")
            guard value.count == 5, parts.count == 2, parts.allSatisfy({
                $0.count == 2 && $0.utf8.allSatisfy { (48...57).contains($0) }
            }), let hour = Int(parts[0]), hour < 24, let minute = Int(parts[1]), minute < 60 else { return nil }
            return hour * 60 + minute
        }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let start = minutes(parts[0]), let end = minutes(parts[1]), start != end else { return nil }
        return (start, end)
    }

    public var valid: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 1024 &&
        (category != .quiet || (interval != nil && workspaceID == nil)) &&
        (category != .project || workspaceID != nil)
    }

    public func silences(hour: Int, minute: Int) -> Bool {
        guard !paused, category == .quiet, let (start, end) = interval else { return false }
        let now = hour * 60 + minute
        return start < end ? now >= start && now < end : now >= start || now < end
    }
}

public struct AssistantPersonalContext: Sendable {
    public let paused: Bool
    public let notes: [AssistantNote]
    public init(paused: Bool = false, notes: [AssistantNote] = []) {
        self.paused = paused
        self.notes = notes
    }

    public func quiet(hour: Int, minute: Int) -> Bool {
        // Pausing recall must not turn notifications back on.
        notes.contains { $0.silences(hour: hour, minute: minute) }
    }

    public func relevant(to query: String, project: UUID?, preferences: Bool = true) -> [AssistantNote] {
        guard !paused else { return [] }
        let words = query.prefix(512).lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .filter { $0.count >= 2 }.prefix(20)
        // Chinese sentences rarely have spaces. Match adjacent ideographs
        // rather than treating an entire sentence as a single query word.
        let han = words.flatMap { word -> [String] in
            zip(word, word.dropFirst()).compactMap { a, b in
                guard a.unicodeScalars.first?.properties.isIdeographic == true,
                      b.unicodeScalars.first?.properties.isIdeographic == true else { return nil }
                return String([a, b])
            }
        }
        let candidates = notes.filter {
            !$0.paused && $0.category != .quiet && ($0.workspaceID == nil || $0.workspaceID == project)
        }
        let matches = candidates.filter { note in
            words.contains { note.text.localizedCaseInsensitiveContains(String($0)) } ||
                han.contains { note.text.contains($0) }
        }
        let defaults = candidates.filter { $0.category == .preference && !matches.contains($0) }
        return Array((matches + (preferences ? defaults : [])).prefix(3))
    }
}

extension AssistantFollowUpStore {
    public func personalContext() throws -> AssistantPersonalContext {
        try database.read { db in
            let data = try Data.fetchAll(db, sql: "SELECT payload FROM assistantPrivateNote ORDER BY rowid DESC")
            return try AssistantPersonalContext(paused: Self.contextPaused(db),
                notes: data.map { try JSONDecoder().decode(AssistantNote.self, from: $0) })
        }
    }

    private static func contextPaused(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM assistantPrivatePause)") == true
    }

    public func pauseContext(_ paused: Bool) throws {
        try database.write { db in
            try db.execute(sql: paused ? "INSERT OR IGNORE INTO assistantPrivatePause VALUES (1)" :
                "DELETE FROM assistantPrivatePause")
        }
    }

    @discardableResult
    public func saveNote(_ note: AssistantNote) throws -> AssistantNote {
        guard note.valid else { throw AssistantError.invalidSelection }
        return try database.write { db in
            guard try !Self.contextPaused(db) else { throw AssistantError.ruleUnavailable }
            let old = try Self.readNote(note.id, db)
            guard (old?.revision ?? 0) == note.revision else { throw AssistantError.sourceChanged }
            let next = AssistantNote(id: note.id, revision: note.revision + 1, category: note.category,
                text: note.text.trimmingCharacters(in: .whitespacesAndNewlines),
                workspaceID: note.workspaceID, paused: note.paused)
            try db.execute(sql: "INSERT OR REPLACE INTO assistantPrivateNote VALUES (?, ?)",
                           arguments: [note.id.uuidString, try JSONEncoder().encode(next)])
            return next
        }
    }

    public func forgetNote(_ note: AssistantNote) throws {
        try database.write { db in
            guard try Self.readNote(note.id, db)?.revision == note.revision else { throw AssistantError.sourceChanged }
            try db.execute(sql: "DELETE FROM assistantPrivateNote WHERE id = ?", arguments: [note.id.uuidString])
        }
    }

    private static func readNote(_ id: UUID, _ db: Database) throws -> AssistantNote? {
        guard let data = try Data.fetchOne(db, sql: "SELECT payload FROM assistantPrivateNote WHERE id = ?",
                                           arguments: [id.uuidString]) else { return nil }
        return try JSONDecoder().decode(AssistantNote.self, from: data)
    }
}
