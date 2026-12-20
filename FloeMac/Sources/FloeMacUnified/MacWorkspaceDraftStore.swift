// SPDX-License-Identifier: MPL-2.0

import Combine
import Darwin
import FloeCore
import FloeModels
import Foundation

@MainActor
final class MacWorkspaceDraftStore: ObservableObject {
    private typealias Document = ComposerDraftDocument<DesignJSONValue, DesignJSONValue>
    nonisolated private static let legacyTextByteLimit = 1_048_576
    nonisolated private static let documentByteLimit = 32 * 1_048_576
    // Only tolerate malformed entries. A damaged envelope or receipt ledger
    // must keep the original read-only failure path.
    private struct RecoverableEntry: Decodable {
        let value: ComposerDraftEntry?
        init(from decoder: Decoder) throws {
            value = try? ComposerDraftEntry(from: decoder)
        }
    }
    private struct RecoveryEnvelope: Decodable {
        let drafts: [String: RecoverableEntry]
        let handoffs: [String: DesignJSONValue]
        let landingProofs: [String: DesignJSONValue]?
    }
    private(set) var quarantinedKeys = Set<String>()
    func hasQuarantinedDraft(_ id: UUID) -> Bool { quarantinedKeys.contains(Self.key(for: id)) }

    private let directory: URL?
    private let fileQueue = DispatchQueue(label: "org.floeagent.mac.drafts", qos: .utility)
    private var document = Document(drafts: [:], handoffs: [:])
    private var adoptedHomeKey: String?
    private let writer = ArchiveWriter()
    private var visibleDrafts: [String: MacDraftText] = [:]
    @Published private var failedKeys: Set<String> = []

    func exceedsCapacity(_ id: UUID) -> Bool { failedKeys.contains(Self.key(for: id)) }
    var hasArchiveError: Bool { saveFailed && failedKeys.isEmpty }

    func editor(for id: UUID) -> MacDraftText {
        let key = Self.key(for: id)
        if let editor = visibleDrafts[key] { return editor }
        let editor = MacDraftText(text: text(for: id)) { [weak self] in self?.setText($0, for: id) }
        visibleDrafts[key] = editor
        return editor
    }

    private var textRevisions = ComposerDraftTextRevisions()
    private var dirty = false
    private var readFailed = false
    private var deferredWrite: Task<Void, Never>?
    private var scheduledWrite: UUID?
    @Published private(set) var saveFailed = false

    init(directory: URL?) {
        self.directory = directory
        guard let directory else { return }
        do {
            guard try Self.checkDirectory(directory) else { return }
            let archive = directory.appendingPathComponent("drafts.json")
            if let bytes = try Self.readFile(archive, limit: Self.documentByteLimit) {
                let decoder = JSONDecoder()
                if let stored = try? decoder.decode(Document.self, from: bytes) {
                    document = stored
                } else {
                    let entries: [String: RecoverableEntry]
                    var recovered = Document(drafts: [:], handoffs: [:])
                    if let envelope = try? decoder.decode(RecoveryEnvelope.self, from: bytes) {
                        entries = envelope.drafts
                        recovered.handoffs = envelope.handoffs
                        recovered.landingProofs = envelope.landingProofs
                    } else {
                        let legacy = try decoder.decode([String: RecoverableEntry].self, from: bytes)
                        guard legacy.keys.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        entries = legacy
                    }
                    recovered.drafts = entries.compactMapValues(\.value)
                    let damaged = Set(entries.keys).subtracting(recovered.drafts.keys)
                    if !damaged.isEmpty {
                        guard !recovered.drafts.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                        let backup = directory.appendingPathComponent("drafts-recovery-\(UUID().uuidString).json")
                        try bytes.write(to: backup, options: .withoutOverwriting)
                        guard try Self.readFile(backup, limit: Self.documentByteLimit) == bytes else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        quarantinedKeys = damaged
                        writer.seed(recovered)
                    }
                    document = recovered
                    dirty = true
                }
            } else {
                let legacy = try Self.readLegacyDrafts(in: directory)
                document.drafts = legacy
                dirty = !legacy.isEmpty
            }
        } catch {
            // An unreadable archive or legacy draft stays in place for recovery.
            readFailed = true
            saveFailed = true
        }
    }

    func text(for conversation: UUID?) -> String {
        document.drafts[Self.key(for: conversation)]?.text ?? ""
    }

    func attachments(for conversation: UUID?) -> [AttachmentRef] {
        document.drafts[Self.key(for: conversation)]?.attachments ?? []
    }

    func adoptLegacyHomeDraft(for id: UUID) {
        let home = Self.key(for: nil)
        let target = Self.key(for: id)
        guard let prior = document.drafts[home], document.drafts[target] == nil else { return }
        document.drafts.removeValue(forKey: home)
        document.drafts[target] = prior
        visibleDrafts[target]?.update(prior.text)
        visibleDrafts[home]?.update("")
        adoptedHomeKey = target
        textRevisions.advance(for: Document.homeDraftID)
        textRevisions.advance(for: id)
        dirty = true
        flush()
    }

    func uncommittedDrafts(excluding known: Set<UUID>) -> [(id: UUID, date: Date)] {
        document.drafts.compactMap { key, draft in
            guard let id = UUID(uuidString: key), id != Document.homeDraftID, !known.contains(id),
                  !draft.text.isEmpty || !draft.attachments.isEmpty else { return nil }
            return (id, draft.updatedAt)
        }.sorted { $0.date > $1.date }
    }

    var attachmentURLs: Set<URL> {
        Set(document.drafts.values.flatMap(\.attachments).compactMap { attachment in
            guard attachment.storage == .securityScopedBookmark, let bookmark = attachment.urlBookmark else { return nil }
            var stale = false
            return (try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                             relativeTo: nil, bookmarkDataIsStale: &stale))?.standardizedFileURL
        })
    }

    func setText(_ text: String, for conversation: UUID?) {
        update(conversation) { $0.text = text }
    }

    func setAttachments(_ attachments: [AttachmentRef], for conversation: UUID?) {
        update(conversation) { $0.attachments = attachments }
    }

    func clear(for conversation: UUID) {
        update(conversation) {
            $0.text = ""
            $0.attachments = []
        }
    }

    func captureSendCommit(for conversation: UUID) -> () -> Void {
        let token = textRevisions.token(for: conversation)
        return { [weak self] in
            guard let self, textRevisions.matches(token, for: conversation) else { return }
            setText("", for: conversation)
        }
    }

    private func update(_ conversation: UUID?, edit: (inout ComposerDraftEntry) -> Void) {
        let key = Self.key(for: conversation)
        let previous = document.drafts[key] ?? ComposerDraftEntry(text: "", attachments: [], revision: 0, updatedAt: Date())
        var updated = previous
        edit(&updated)
        let textChanged = !MacDraftText.identical(updated.text, previous.text)
        guard textChanged || updated.attachments != previous.attachments else { return }
        if textChanged {
            textRevisions.advance(for: conversation ?? Document.homeDraftID)
        }
        updated.revision = min(max(previous.revision, 0), Int.max - 1) + 1
        updated.updatedAt = Date()
        document.drafts[key] = updated
        if textChanged { visibleDrafts[key]?.update(updated.text) }
        guard directory != nil, !readFailed else { return }
        dirty = true
        deferredWrite?.cancel()
        deferredWrite = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.flush()
        }
    }

    var readyForUpdate: Bool {
        !dirty && scheduledWrite == nil && !saveFailed
    }

    func flush() {
        deferredWrite?.cancel()
        deferredWrite = nil
        guard let directory, dirty, !readFailed, scheduledWrite == nil else { return }
        let snapshot = document
        let homeKey = adoptedHomeKey
        let writeID = UUID()
        scheduledWrite = writeID
        dirty = false
        fileQueue.async { [weak self, writer] in
            let result = writer.write(snapshot, to: directory, adoptedHomeKey: homeKey)
            Task { @MainActor [weak self] in
                guard let self, scheduledWrite == writeID else { return }
                scheduledWrite = nil
                let editedDuringWrite = dirty
                accept(result)
                // A partial write needs a new edit or an explicit retry. Never spin on a full archive.
                if editedDuringWrite && deferredWrite == nil { flush() }
            }
        }
    }

    private func accept(_ result: WriteResult) {
        if failedKeys != result.skipped { failedKeys = result.skipped }
        let failed = result.ioFailure || !result.skipped.isEmpty
        if saveFailed != failed { saveFailed = failed }
        if failed { dirty = true }
    }

    func flushBeforeClosing() {
        deferredWrite?.cancel()
        deferredWrite = nil
        guard let directory, !readFailed, dirty || scheduledWrite != nil else { return }
        let snapshot = document
        let homeKey = adoptedHomeKey
        let result = fileQueue.sync { writer.write(snapshot, to: directory, adoptedHomeKey: homeKey) }
        scheduledWrite = nil
        dirty = false
        accept(result)
    }

    private struct WriteResult: Sendable {
        var skipped: Set<String> = []
        var ioFailure = false
    }

    // Accessed exclusively on fileQueue. Keep the last committed entries so that
    // an oversized edit can never erase the previous revision of that task.
    private final class ArchiveWriter: @unchecked Sendable {
        private var durable: Document?
        private let encoder = JSONEncoder()

        // Called only during initialization, before the first write is scheduled.
        func seed(_ document: Document) { durable = document }

        func write(_ snapshot: Document, to directory: URL, adoptedHomeKey: String?) -> WriteResult {
            do {
                if try !checkDirectory(directory) {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                }
                guard try checkDirectory(directory) else { throw CocoaError(.fileWriteNoPermission) }
                let archive = directory.appendingPathComponent("drafts.json")
                let rawSize = snapshot.drafts.values.reduce(0) { $0 + $1.text.utf8.count }
                var bytes = rawSize <= documentByteLimit ? try encoder.encode(snapshot) : Data()
                var saved = snapshot
                var result = WriteResult()
                if bytes.isEmpty || bytes.count > documentByteLimit {
                    bytes = Data()
                    if durable == nil, let data = try readFile(archive, limit: documentByteLimit) {
                        let decoder = JSONDecoder()
                        if let prior = try? decoder.decode(Document.self, from: data) {
                            durable = prior
                        } else {
                            durable = Document(drafts: try decoder.decode([String: ComposerDraftEntry].self, from: data), handoffs: [:])
                        }
                    }
                    var entries = durable?.drafts ?? [:]
                    let home = Document.homeDraftID.uuidString
                    if let target = adoptedHomeKey, entries[target] == nil, let old = entries[home] {
                        entries.removeValue(forKey: home)
                        entries[target] = old
                    }
                    saved.drafts = entries
                    var used = try encoder.encode(saved).count
                    var edits: [(key: String, growth: Int)] = []
                    for (key, entry) in snapshot.drafts where entry != entries[key] {
                        guard entry.text.utf8.count <= documentByteLimit else {
                            result.skipped.insert(key)
                            continue
                        }
                        let size = try encoder.encode(entry).count
                        if let old = entries[key] {
                            let previousSize = try encoder.encode(old).count
                            edits.append((key, size - previousSize))
                        } else {
                            // Encoded key, colon and (except for the first entry) comma.
                            let keySize = try encoder.encode(key).count
                            edits.append((key, size + keySize + 1))
                        }
                    }
                    // Apply reductions first, then smaller increases. Account for
                    // JSON escaping and metadata, not just the text's byte count.
                    for edit in edits.sorted(by: { ($0.growth, $0.key) < ($1.growth, $1.key) }) {
                        let comma = saved.drafts[edit.key] == nil && !saved.drafts.isEmpty ? 1 : 0
                        let next = used + edit.growth + comma
                        if next <= documentByteLimit {
                            saved.drafts[edit.key] = snapshot.drafts[edit.key]
                            used = next
                        } else { result.skipped.insert(edit.key) }
                    }
                    bytes = try encoder.encode(saved)
                }
                guard bytes.count <= documentByteLimit else { throw CocoaError(.fileWriteOutOfSpace) }
                try bytes.write(to: archive, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
                durable = saved
                return result
            } catch {
                return WriteResult(ioFailure: true)
            }
        }
    }

    private static func key(for conversation: UUID?) -> String {
        (conversation ?? Document.homeDraftID).uuidString
    }

    private static func readLegacyDrafts(in directory: URL) throws -> [String: ComposerDraftEntry] {
        var drafts: [String: ComposerDraftEntry] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let name = file.lastPathComponent
            let id = name == "new-task" ? Document.homeDraftID : UUID(uuidString: name)
            guard let id, let bytes = try readFile(file, limit: legacyTextByteLimit) else { continue }
            guard let text = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            drafts[id.uuidString] = ComposerDraftEntry(text: text, attachments: [], revision: 1, updatedAt: modified ?? .distantPast)
        }
        return drafts
    }

    nonisolated private static func readFile(_ url: URL, limit: Int) throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_size <= limit else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    nonisolated private static func checkDirectory(_ directory: URL) throws -> Bool {
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw CocoaError(.fileReadNoPermission)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return true
    }
}
