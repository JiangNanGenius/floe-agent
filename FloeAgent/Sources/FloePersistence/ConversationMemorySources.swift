import Foundation
import GRDB

/// Policy for the cross-conversation memory corpus. Normal chat history never
/// uses this predicate. The owning message must be aliased as `m`.
public enum ConversationMemorySources {
    public static let eligibleMessageSQL = """
        NOT EXISTS (SELECT 1 FROM conversations owner
                    WHERE owner.id = m.conversation_id AND owner.personal_assistant = 1)
        AND NOT EXISTS (SELECT 1 FROM conversation_memory_policy p
                    WHERE p.conversation_id = m.conversation_id AND p.paused = 1)
        AND (
            EXISTS (SELECT 1 FROM runs r WHERE r.id = m.run_id AND r.conversation_id = m.conversation_id
                    AND (r.memory_capture = 'eligible' OR (r.memory_capture = 'userOnly' AND m.role = 'user')))
            OR (
                NOT EXISTS (SELECT 1 FROM conversation_memory_policy p WHERE p.conversation_id = m.conversation_id)
                AND NOT EXISTS (SELECT 1 FROM runs r WHERE r.id = m.run_id AND r.memory_capture IS NOT NULL)
            )
        )
        """

    public static func isEligible(messageID: String, database db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM messages m JOIN conversations c ON c.id=m.conversation_id
                WHERE m.id=? AND c.purpose='ordinary' AND c.is_searchable=1
                  AND m.role IN ('user', 'assistant') AND (\(eligibleMessageSQL)))
            """, arguments: [messageID]) == true
    }
}
