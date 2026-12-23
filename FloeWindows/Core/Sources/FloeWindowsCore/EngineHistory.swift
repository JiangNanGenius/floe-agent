// FloeWindowsCore — durable engine history for one isolated run database.
//
// Reuses the runtime's own persistence authority (DatabaseManager schema +
// SQLiteConversationStore). History failure never kills a run: the engine
// degrades to memory-only and reports the failure on the diagnostic sink.

import Foundation
import FloePersistence

actor EngineHistory {
    private let database: DatabaseManager
    private let store: SQLiteConversationStore
    private var savedConversations: Set<UUID> = []

    static func open(path: URL) async throws -> EngineHistory {
        let database = try DatabaseManager(path: path)
        try await database.migrate()
        return EngineHistory(database: database, store: SQLiteConversationStore(database: database))
    }

    init(database: DatabaseManager, store: SQLiteConversationStore) {
        self.database = database
        self.store = store
    }

    func saveConversationIfNeeded(id: UUID, title: String) async throws {
        guard !savedConversations.contains(id) else { return }
        if try await store.conversation(id: id) == nil {
            try await store.saveConversation(ConversationRecord(
                id: id,
                title: String(title.prefix(120)),
                createdAt: Date(),
                updatedAt: Date()
            ))
        }
        savedConversations.insert(id)
    }

    func appendMessage(conversationID: UUID, role: String, text: String) async throws {
        let bounded = String(text.prefix(64_000))
        try await store.appendMessage(PersistedMessage(
            id: UUID(),
            conversationID: conversationID,
            role: role,
            content: bounded,
            createdAt: Date()
        ))
    }

    func appendToolExchange(
        conversationID: UUID,
        callID: String,
        name: String,
        argumentsJSON: String,
        output: String
    ) async throws {
        let record = """
        \(name) \(callID)
        arguments: \(String(argumentsJSON.prefix(4_000)))
        output: \(String(output.prefix(16_000)))
        """
        try await appendMessage(conversationID: conversationID, role: "tool", text: record)
    }
}
