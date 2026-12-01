// SPDX-License-Identifier: MPL-2.0
import GRDB
import Testing
@testable import FloePersistence

struct ReconciledSchemaTests {
    @Test(arguments: [false, true])
    func upgradesBothShippedSchemaBranches(oldIOS: Bool) throws {
        let queue = try DatabaseQueue()
        var combined = DatabaseMigrator()
        DatabaseManager.registerMigrations(into: &combined)
        try combined.migrate(queue, upTo: "v65")

        var old = DatabaseMigrator()
        if oldIOS {
            V66MemoryCandidateOrigin.register(into: &old)
        } else {
            V66FileApprovalGrants.register(into: &old)
            V67SessionSchemaAlignment.register(into: &old)
        }
        V68DeviceHistoryPaging.register(into: &old)
        try old.migrate(queue)
        try combined.migrate(queue)
        try combined.migrate(queue)

        try queue.read { db in
            #expect(try Int.fetchOne(db, sql: "PRAGMA user_version") == DatabaseManager.currentSchemaVersion)
            let grants = Set(try db.columns(in: "approval_grants").map(\.name))
            let memory = Set(try db.columns(in: "memory_candidates").map(\.name))
            #expect(grants.isSuperset(of: ["conversation_id", "authorization_identity"]))
            #expect(memory.isSuperset(of: ["origin_conversation_id", "origin_workspace_id"]))
            #expect(try db.tableExists("device_history_order"))
        }
    }
}
