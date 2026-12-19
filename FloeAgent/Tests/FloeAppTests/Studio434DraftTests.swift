// FloeAppTests — C01 composer draft corruption isolation & reread recovery
// (job-f504f738d0f24da4, build 434).
//
// Pins the persistence contract in ComposerDraftStore:
// * one bad key or invalid value (draft entry, handoff receipt or landing
//   proof) is isolated without discarding other conversations' good drafts
// * original bytes are preserved beside the live file before any recovery
//   write; when a backup cannot be created, the original file is NEVER
//   overwritten (even when the file itself is writable)
// * a transient READ failure is not quarantined or overwritten: it stays
//   retryable via `retryPendingLoad()` and automatic pre-flush retry
// * a late-arriving disk read merges UNDER newer local input (raising the
//   revision floor above disk) and never resurrects explicit local deletes
//
// Synthetic fixtures only: unique temporary directories, no real accounts,
// no network, no shared Application Support state.

#if canImport(UIKit)
import Foundation
import Testing
import UIKit
import FloeCore
import FloeModels
@testable import FloeApp

// MARK: - Fixtures

private func draftTempDirectory(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("studio434-draft-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func draftAttachment(_ name: String) -> AttachmentRef {
    var ref = AttachmentRef(kind: .document, displayName: name, uti: "public.data")
    ref.storage = .applicationSupport
    ref.relativePath = "staged/\(name)"
    return ref
}

private func draftEntryJSON(
    text: String,
    revision: Int,
    attachments: [AttachmentRef] = [],
    selectionLocation: Int? = 1,
    selectionLength: Int? = 0
) throws -> [String: Any] {
    let encodedAttachments = try JSONSerialization.jsonObject(
        with: JSONEncoder().encode(attachments)
    )
    var json: [String: Any] = [
        "text": text,
        "attachments": encodedAttachments,
        "revision": revision,
        "updatedAt": Date(timeIntervalSince1970: 1_700_000_000).timeIntervalSince1970,
    ]
    if let selectionLocation { json["selectionLocation"] = selectionLocation }
    if let selectionLength { json["selectionLength"] = selectionLength }
    return json
}

@discardableResult
private func writeDraftJSONObject(_ object: Any, to url: URL) throws -> Data {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    try data.write(to: url, options: .atomic)
    return data
}

private func receiptJSON(
    destinationID: UUID,
    entryID: UUID,
    claimToken: String
) -> [String: Any] {
    [
        "destinationID": destinationID.uuidString.lowercased(),
        "entryID": entryID.uuidString,
        "claimToken": claimToken,
    ]
}

private func landingProofJSON(
    landingID: String,
    conversationID: UUID,
    receipt: ComposerDraftStore.ShortcutHandoffReceipt,
    incomingText: String,
    attachmentIDs: [UUID]
) -> [String: Any] {
    [
        "landingID": landingID,
        "conversationID": conversationID.uuidString,
        "receipt": receiptJSON(
            destinationID: conversationID,
            entryID: receipt.entryID,
            claimToken: receipt.claimToken
        ),
        "incomingText": incomingText,
        "incomingAttachmentIDs": attachmentIDs.map(\.uuidString),
    ]
}

private func corruptSidecars(in directory: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.contains(".corrupt-") }
}

/// Lock-protected fault switches safe to read from `@Sendable` I/O seams.
private final class DraftFaultSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var _failReads = false
    private var _failBackups = false

    var failReads: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failReads }
        set { lock.lock(); _failReads = newValue; lock.unlock() }
    }

    var failBackups: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failBackups }
        set { lock.lock(); _failBackups = newValue; lock.unlock() }
    }
}

@Suite("FloeApp.Studio434Draft")
@MainActor
struct Studio434DraftTests {

    @Test("One invalid draft value is isolated without losing sibling conversations")
    func singleInvalidValuePreservesSiblingDrafts() throws {
        let dir = try draftTempDirectory("bad-value")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("drafts.json")
        let home = ComposerDraftStore.homeDraftID
        let taskA = UUID()
        let taskB = UUID()
        let badRevision = UUID()
        let badText = UUID()
        let badAttachments = UUID()
        let homeFile = draftAttachment("brief.pdf")
        let original = try writeDraftJSONObject([
            "drafts": [
                home.uuidString: try draftEntryJSON(
                    text: "首页未发送草稿", revision: 4,
                    attachments: [homeFile], selectionLocation: 2, selectionLength: 1
                ),
                taskA.uuidString: try draftEntryJSON(text: "alpha draft", revision: 2),
                taskB.uuidString: try draftEntryJSON(text: "beta draft", revision: 7),
                badRevision.uuidString: [
                    "text": "must be isolated", "attachments": [],
                    "revision": "not-an-int", "updatedAt": 1_700_000_000,
                ],
                badText.uuidString: [
                    "text": 42, "attachments": [],
                    "revision": 1, "updatedAt": 1_700_000_000,
                ],
                badAttachments.uuidString: [
                    "text": "broken attachments", "attachments": "not-an-array",
                    "revision": 1, "updatedAt": 1_700_000_000,
                ],
            ],
            "handoffs": [:],
        ], to: url)

        let store = ComposerDraftStore(fileURL: url)
        #expect(!store.hasPendingLoadRecovery)
        #expect(store.lastWriteState.failureMessage != nil)
        #expect(store.entry(for: home)?.text == "首页未发送草稿")
        #expect(store.entry(for: home)?.revision == 4)
        #expect(store.entry(for: home)?.attachments.map(\.id) == [homeFile.id])
        #expect(store.entry(for: home)?.selection == NSRange(location: 2, length: 1))
        #expect(store.entry(for: taskA)?.text == "alpha draft")
        #expect(store.entry(for: taskA)?.revision == 2)
        #expect(store.entry(for: taskB)?.text == "beta draft")
        #expect(store.entry(for: taskB)?.revision == 7)
        #expect(store.entry(for: badRevision) == nil)
        #expect(store.entry(for: badText) == nil)
        #expect(store.entry(for: badAttachments) == nil)

        let sidecars = try corruptSidecars(in: dir)
        #expect(sidecars.count == 1)
        #expect(try Data(contentsOf: try #require(sidecars.first)) == original)

        // The recovered good drafts survive a clean rewrite and relaunch.
        #expect(store.flushAndWait())
        #expect(store.lastWriteState == ComposerDraftStore.WriteState.idle)
        let reloaded = ComposerDraftStore(fileURL: url)
        #expect(reloaded.lastWriteState == .idle)
        #expect(reloaded.text(for: home) == "首页未发送草稿")
        #expect(reloaded.text(for: taskA) == "alpha draft")
        #expect(reloaded.text(for: taskB) == "beta draft")
        #expect(try corruptSidecars(in: dir).count == 1)
    }

    @Test("One bad key or negative revision is isolated in both v2 and v1 documents")
    func singleBadKeyIsolatedInV2AndV1() throws {
        let dir = try draftTempDirectory("bad-key")
        defer { try? FileManager.default.removeItem(at: dir) }
        let v2URL = dir.appendingPathComponent("v2.json")
        let first = UUID(), second = UUID(), negative = UUID()
        let v2Original = try writeDraftJSONObject([
            "drafts": [
                "not-a-conversation-uuid": try draftEntryJSON(text: "wrong key", revision: 1),
                first.uuidString: try draftEntryJSON(text: "first good", revision: 3),
                second.uuidString: try draftEntryJSON(text: "second good", revision: 5),
                negative.uuidString: try draftEntryJSON(text: "negative rev", revision: -2),
            ],
            "handoffs": [:],
        ], to: v2URL)

        let v2Store = ComposerDraftStore(fileURL: v2URL)
        #expect(v2Store.lastWriteState.failureMessage != nil)
        #expect(v2Store.text(for: first) == "first good")
        #expect(v2Store.text(for: second) == "second good")
        #expect(v2Store.entry(for: negative) == nil)
        let v2Sidecars = try corruptSidecars(in: dir)
        #expect(v2Sidecars.count == 1)
        #expect(try Data(contentsOf: try #require(v2Sidecars.first)) == v2Original)

        let v1URL = dir.appendingPathComponent("v1.json")
        let legacy = UUID()
        let v1Original = try writeDraftJSONObject([
            "still-not-a-uuid": try draftEntryJSON(text: "bad v1 key", revision: 1),
            legacy.uuidString: try draftEntryJSON(text: "legacy kept", revision: 9),
        ], to: v1URL)
        let v1Store = ComposerDraftStore(fileURL: v1URL)
        #expect(v1Store.text(for: legacy) == "legacy kept")
        #expect(v1Store.entry(for: legacy)?.revision == 9)
        #expect(v1Store.lastWriteState.failureMessage != nil)
        #expect(v1Store.flushAndWait())
        let v1Sidecars = try corruptSidecars(in: dir)
        #expect(v1Sidecars.count == 2)
        #expect(try v1Sidecars.contains { try Data(contentsOf: $0) == v1Original })
        #expect(ComposerDraftStore(fileURL: v1URL).text(for: legacy) == "legacy kept")
    }

    @Test("Corrupt handoff receipts and landing proofs never discard valid drafts")
    func corruptLedgersDoNotDiscardDrafts() throws {
        let dir = try draftTempDirectory("ledgers")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("drafts.json")
        let taskA = UUID(), taskB = UUID()
        let goodEntryID = UUID(), mismatchedEntryID = UUID(), badReceiptEntryID = UUID()
        let goodReceipt = ComposerDraftStore.ShortcutHandoffReceipt(
            destinationID: taskA.uuidString.lowercased(),
            entryID: goodEntryID,
            claimToken: "token-good"
        )
        let goodLandingID = ComposerDraftStore.importedDraftLandingID(
            conversationID: taskB, receipt: goodReceipt
        )
        let mismatchedProof = ComposerDraftStore.ImportedDraftProof(
            landingID: "landing-mismatched",
            conversationID: taskB,
            receipt: goodReceipt,
            incomingText: "imported",
            incomingAttachmentIDs: []
        )
        let original = try writeDraftJSONObject([
            "drafts": [
                taskA.uuidString: try draftEntryJSON(text: "draft A", revision: 3),
                taskB.uuidString: try draftEntryJSON(text: "draft B imported", revision: 6),
            ],
            "handoffs": [
                goodEntryID.uuidString: receiptJSON(
                    destinationID: taskA, entryID: goodEntryID, claimToken: "token-good"
                ),
                mismatchedEntryID.uuidString: receiptJSON(
                    destinationID: taskA, entryID: UUID(), claimToken: "token-mismatch"
                ),
                badReceiptEntryID.uuidString: ["entryID": "not-a-uuid"],
            ],
            "landingProofs": [
                goodLandingID: landingProofJSON(
                    landingID: goodLandingID, conversationID: taskB,
                    receipt: goodReceipt, incomingText: "imported", attachmentIDs: []
                ),
                "wrong-landing-key": landingProofJSON(
                    landingID: mismatchedProof.landingID, conversationID: taskB,
                    receipt: goodReceipt, incomingText: "other", attachmentIDs: []
                ),
            ],
        ], to: url)

        let store = ComposerDraftStore(fileURL: url)
        #expect(store.text(for: taskA) == "draft A")
        #expect(store.text(for: taskB) == "draft B imported")
        #expect(store.unsettledHandoffReceipts == [goodReceipt])
        #expect(store.handoffReceiptOnDisk(goodReceipt))
        #expect(store.lastWriteState.failureMessage != nil)
        #expect(try Data(contentsOf: #require(try corruptSidecars(in: dir).first)) == original)

        // After the clean rewrite, the valid receipt + proof still prove the
        // content-aware disk check while the corrupt ledgers stay isolated.
        #expect(store.flushAndWait())
        let reloaded = ComposerDraftStore(fileURL: url)
        #expect(reloaded.text(for: taskA) == "draft A")
        #expect(reloaded.text(for: taskB) == "draft B imported")
        #expect(reloaded.unsettledHandoffReceipts == [goodReceipt])
        #expect(reloaded.handoffReceiptOnDisk(goodReceipt))
        #expect(reloaded.lastWriteState == .idle)
    }

    @Test("An invalid optional caret recovers the draft text with a nil selection")
    func corruptSelectionDoesNotLoseDraftText() throws {
        let dir = try draftTempDirectory("caret")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("drafts.json")
        let id = UUID()
        let original = try writeDraftJSONObject([
            "drafts": [
                id.uuidString: [
                    "text": "正文必须保留", "attachments": [], "revision": 5,
                    "updatedAt": 1_700_000_000, "selectionLocation": "broken-caret",
                    "selectionLength": -3,
                ],
            ],
            "handoffs": [:],
        ], to: url)
        let store = ComposerDraftStore(fileURL: url)
        #expect(store.text(for: id) == "正文必须保留")
        #expect(store.entry(for: id)?.revision == 5)
        #expect(store.entry(for: id)?.selection == nil)
        #expect(store.lastWriteState.failureMessage != nil)
        #expect(try Data(contentsOf: #require(try corruptSidecars(in: dir).first)) == original)
        #expect(store.flushAndWait())
        #expect(ComposerDraftStore(fileURL: url).text(for: id) == "正文必须保留")
    }

    @Test("When backup is impossible in a read-only directory, the original file is never overwritten")
    func unbackedCorruptOriginalInReadOnlyDirectoryIsNeverOverwritten() throws {
        let dir = try draftTempDirectory("readonly")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let url = dir.appendingPathComponent("drafts.json")
        let good = UUID(), bad = UUID()
        let original = try writeDraftJSONObject([
            "drafts": [
                good.uuidString: try draftEntryJSON(text: "recovered good", revision: 3),
                bad.uuidString: ["text": "corrupt", "revision": "bad"],
            ],
            "handoffs": [:],
        ], to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)

        let store = ComposerDraftStore(fileURL: url)
        #expect(store.hasPendingLoadRecovery)
        #expect(store.lastWriteState.failureMessage != nil)
        #expect(store.text(for: good) == "recovered good")
        #expect(try corruptSidecars(in: dir).isEmpty)
        #expect(try Data(contentsOf: url) == original)

        let editedRevision = store.save(text: "recovered good + edit", conversationID: good)
        #expect(editedRevision != nil)
        #expect(!store.flushAndWait())
        #expect(store.lastWriteState.failureMessage != nil)
        // Even though `drafts.json` itself is writable, no backup exists:
        // the original bytes must remain intact.
        #expect(try Data(contentsOf: url) == original)
        #expect(try corruptSidecars(in: dir).isEmpty)

        // Once storage allows a backup again, the flush preserves the
        // original sidecar and writes the recovered + edited state.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        #expect(store.flushAndWait())
        #expect(!store.hasPendingLoadRecovery)
        #expect(store.lastWriteState == ComposerDraftStore.WriteState.idle)
        let sidecars = try corruptSidecars(in: dir)
        #expect(sidecars.count == 1)
        #expect(try Data(contentsOf: try #require(sidecars.first)) == original)
        let reloaded = ComposerDraftStore(fileURL: url)
        #expect(reloaded.text(for: good) == "recovered good + edit")
        #expect(reloaded.entry(for: bad) == nil)
    }

    @Test("The preservation gate blocks overwrite even when an atomic write would succeed")
    func preservationGateBlocksWritableFileWhenBackupFails() throws {
        let dir = try draftTempDirectory("gate")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("drafts.json")
        let good = UUID(), bad = UUID()
        let original = try writeDraftJSONObject([
            "drafts": [
                good.uuidString: try draftEntryJSON(text: "good", revision: 1),
                bad.uuidString: ["text": 99],
            ],
            "handoffs": [:],
        ], to: url)
        let faults = DraftFaultSwitch()
        faults.failBackups = true
        let store = ComposerDraftStore(
            fileURL: url,
            preserveFile: { candidate in
                guard !faults.failBackups else { return nil }
                let sidecar = candidate.deletingPathExtension()
                    .appendingPathExtension("corrupt-injected-\(UUID().uuidString)")
                    .appendingPathExtension("json")
                do {
                    try FileManager.default.moveItem(at: candidate, to: sidecar)
                    return sidecar
                } catch {
                    return nil
                }
            }
        )
        #expect(store.hasPendingLoadRecovery)
        store.save(text: "good edited", conversationID: good)
        #expect(!store.flushAndWait())
        #expect(try Data(contentsOf: url) == original)

        faults.failBackups = false
        #expect(store.retryPendingLoad())
        #expect(store.flushAndWait())
        #expect(ComposerDraftStore(fileURL: url).text(for: good) == "good edited")
        #expect(try corruptSidecars(in: dir).count == 1)
    }

    @Test("A transient read failure is retryable and never quarantined or overwritten")
    func transientReadFailureIsRetryable() throws {
        let dir = try draftTempDirectory("transient-read")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("drafts.json")
        let a = UUID(), b = UUID(), c = UUID()
        let original = try writeDraftJSONObject([
            "drafts": [
                a.uuidString: try draftEntryJSON(text: "disk-A", revision: 4),
                b.uuidString: try draftEntryJSON(text: "disk-B", revision: 2),
                c.uuidString: try draftEntryJSON(text: "disk-C", revision: 7),
            ],
            "handoffs": [:],
        ], to: url)
        let faults = DraftFaultSwitch()
        faults.failReads = true
        let store = ComposerDraftStore(
            fileURL: url,
            readData: { candidate in
                if faults.failReads { throw CocoaError(.fileReadUnknown) }
                return try Data(contentsOf: candidate)
            }
        )
        #expect(store.hasPendingLoadRecovery)
        #expect(store.lastWriteState.failureMessage != nil)
        #expect(store.entry(for: a) == nil)
        // A read failure is NOT corruption: no sidecar, no move, no overwrite.
        #expect(try corruptSidecars(in: dir).isEmpty)
        #expect(try Data(contentsOf: url) == original)

        store.save(text: "local while unreadable", conversationID: a)
        #expect(!store.flushAndWait())
        #expect(try Data(contentsOf: url) == original)
        #expect(try corruptSidecars(in: dir).isEmpty)

        faults.failReads = false
        #expect(store.retryPendingLoad())
        #expect(!store.hasPendingLoadRecovery)
        #expect(store.flushAndWait())
        #expect(store.lastWriteState == ComposerDraftStore.WriteState.idle)
        #expect(store.text(for: a) == "local while unreadable")
        #expect(store.text(for: b) == "disk-B")
        #expect(store.text(for: c) == "disk-C")
        let reloaded = ComposerDraftStore(fileURL: url)
        #expect(reloaded.text(for: a) == "local while unreadable")
        #expect(reloaded.text(for: b) == "disk-B")
        #expect(reloaded.text(for: c) == "disk-C")
    }

    @Test("Recovery merge respects newer local input and explicit deletion")
    func recoveryMergeRespectsNewInputAndExplicitDeletion() throws {
        let dir = try draftTempDirectory("merge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("drafts.json")
        let a = UUID(), b = UUID(), c = UUID()
        let diskAttachment = draftAttachment("disk.pdf")
        let newAttachment = draftAttachment("new.pdf")
        _ = try writeDraftJSONObject([
            "drafts": [
                a.uuidString: try draftEntryJSON(
                    text: "stale disk A", revision: 4, attachments: [diskAttachment]
                ),
                b.uuidString: try draftEntryJSON(text: "untouched disk B", revision: 2),
                c.uuidString: try draftEntryJSON(text: "deleted while unreadable C", revision: 7),
            ],
            "handoffs": [:],
        ], to: url)
        let faults = DraftFaultSwitch()
        faults.failReads = true
        let store = ComposerDraftStore(
            fileURL: url,
            readData: { candidate in
                if faults.failReads { throw CocoaError(.fileReadNoPermission) }
                return try Data(contentsOf: candidate)
            }
        )
        #expect(store.hasPendingLoadRecovery)
        let localRevision = try #require(store.save(
            text: "new human A", attachments: [newAttachment], conversationID: a
        ))
        #expect(localRevision == 1)
        // Explicit deletion before the disk baseline was read: must tombstone.
        store.clear(conversationID: c)

        faults.failReads = false
        // `flushAndWait` automatically retries the pending read and merges.
        #expect(store.flushAndWait())
        #expect(store.lastWriteState == ComposerDraftStore.WriteState.idle)
        #expect(store.text(for: a) == "new human A")
        #expect(store.attachments(for: a).map(\.id) == [newAttachment.id])
        #expect(store.text(for: b) == "untouched disk B")
        #expect(store.entry(for: b)?.revision == 2)
        #expect(store.entry(for: c) == nil)
        // A stale async writer holding the pre-delete disk revision stays dead.
        #expect(store.save(text: "stale C", conversationID: c, expectedRevision: 7) == nil)
        // The live editor's next CAS against its own local revision succeeds
        // and advances strictly above the disk revision it never saw.
        let nextA = store.save(
            text: "new human A+", attachments: [newAttachment],
            conversationID: a, expectedRevision: localRevision
        )
        #expect(nextA != nil && (nextA ?? 0) > 4)
        #expect(store.flushAndWait())

        let reloaded = ComposerDraftStore(fileURL: url)
        #expect(reloaded.text(for: a) == "new human A+")
        #expect(reloaded.attachments(for: a).map(\.id) == [newAttachment.id])
        #expect(reloaded.text(for: b) == "untouched disk B")
        #expect(reloaded.entry(for: c) == nil)
    }

    @Test("Partial recovery followed by edits and deletes before the first flush survives relaunch")
    func partialRecoveryEditAndDeleteBeforeFlush() throws {
        let dir = try draftTempDirectory("partial-edit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("drafts.json")
        let a = UUID(), bad = UUID(), c = UUID()
        let original = try writeDraftJSONObject([
            "drafts": [
                a.uuidString: try draftEntryJSON(text: "A-original", revision: 3),
                bad.uuidString: ["text": "broken", "updatedAt": "not-a-date"],
                c.uuidString: try draftEntryJSON(text: "C-original", revision: 2),
            ],
            "handoffs": [:],
        ], to: url)
        let store = ComposerDraftStore(fileURL: url)
        #expect(store.text(for: a) == "A-original")
        #expect(store.text(for: c) == "C-original")
        #expect(store.entry(for: bad) == nil)

        #expect(store.save(text: "A-edited", conversationID: a, expectedRevision: 3) == 4)
        store.clear(conversationID: c)
        #expect(store.flushAndWait())
        #expect(store.lastWriteState == ComposerDraftStore.WriteState.idle)

        let reloaded = ComposerDraftStore(fileURL: url)
        #expect(reloaded.text(for: a) == "A-edited")
        #expect(reloaded.entry(for: a)?.revision == 4)
        #expect(reloaded.entry(for: c) == nil)
        #expect(reloaded.entry(for: bad) == nil)
        #expect(try Data(contentsOf: #require(try corruptSidecars(in: dir).first)) == original)
    }

    @Test("A wholly undecodable document is still quarantined and recovers on the next save")
    func whollyCorruptDocumentQuarantinesAndRecovers() throws {
        let dir = try draftTempDirectory("wholly-corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("drafts.json")
        let original = Data("{ this is not valid json".utf8)
        try original.write(to: url)
        let store = ComposerDraftStore(fileURL: url)
        #expect(!store.hasPendingLoadRecovery)
        #expect(store.lastWriteState.failureMessage != nil)
        #expect(try Data(contentsOf: #require(try corruptSidecars(in: dir).first)) == original)

        let id = UUID()
        store.save(text: "fresh after quarantine", conversationID: id)
        #expect(store.flushAndWait())
        #expect(store.lastWriteState == ComposerDraftStore.WriteState.idle)
        #expect(ComposerDraftStore(fileURL: url).text(for: id) == "fresh after quarantine")
        #expect(try corruptSidecars(in: dir).count == 1)
    }
}
#endif
