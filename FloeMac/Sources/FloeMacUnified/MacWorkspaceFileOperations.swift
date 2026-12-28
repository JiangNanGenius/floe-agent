// SPDX-License-Identifier: MPL-2.0
import AppKit
import Darwin
import FloeMacBridgeProtocol
import FloeMacSelfCore
import Foundation
import UniformTypeIdentifiers

@MainActor
enum MacExternalFileOpening {
    static var codeApplication: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode")
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCodeInsiders")
    }

    static func chooseApplication(for item: URL, isCurrent: @escaping () -> Bool = { true },
                                  opened: @escaping () -> Void = {}) {
        let panel = NSOpenPanel()
        panel.title = String(localized: "mac.external.openWith")
        panel.directoryURL = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.begin { result in
            guard result == .OK, let application = panel.url, isCurrent() else { return }
            open(item, in: application, isCurrent: isCurrent, opened: opened)
        }
    }

    static func open(_ item: URL, in application: URL,
                     isCurrent: @escaping () -> Bool = { true }, opened: @escaping () -> Void = {}) {
        Task {
            guard isCurrent() else { return }
            do {
                _ = try await NSWorkspace.shared.open([item], withApplicationAt: application,
                                                       configuration: NSWorkspace.OpenConfiguration())
                opened()
            } catch {
                guard isCurrent() else { return }
                let alert = NSAlert()
                alert.messageText = String(localized: "mac.external.openFailed")
                alert.alertStyle = .warning
                if let window = NSApp.keyWindow {
                    alert.beginSheetModal(for: window, completionHandler: nil)
                } else {
                    _ = alert.runModal()
                }
            }
        }
    }
}

/// Only the UI check, pinned metadata and one exclusive syscall run together.
/// The main actor awaits the detached worker without blocking it. Never
/// synchronously wait for that worker on the main queue.
struct MacFileCopyPublication: Sendable {
    let current: @MainActor @Sendable () -> Bool

    enum Outcome<Value: Sendable>: Sendable {
        case failure(Error)
        case unverified(String)
        case success(Value)
    }

    // Synchronous, local to this worker. Only an exclusive installation can
    // report a name. Once installed, a failed check is never a fresh conflict.
    static func tracking<Value: Sendable>(
        _ save: (_ published: (String) -> Void) throws -> Value
    ) -> Outcome<Value> {
        var installed: String?
        do { return .success(try save { installed = $0 }) }
        catch {
            if let installed { return .unverified(installed) }
            return .failure(error)
        }
    }

    // Capture errno on the thread that issued the syscall.
    private static func result(_ status: Int32) -> Int32 { status == 0 ? 0 : errno }

    @MainActor private func commit(_ install: @Sendable () throws -> Int32) throws -> Int32 {
        guard current() else { throw CocoaError(.fileWriteNoPermission) }
        return Self.result(try install())
    }

    static func attempt(_ request: Self?, install: @Sendable () throws -> Int32) throws -> Int32 {
        guard let request else { return result(try install()) }
        try Task.checkCancellation()
        if Thread.isMainThread {
            return try MainActor.assumeIsolated { try request.commit(install) }
        }
        return try DispatchQueue.main.sync {
            try MainActor.assumeIsolated { try request.commit(install) }
        }
    }
}

/// Names and identities are captured when the user opens the action, then
/// checked again through the pinned directory when they confirm it.
struct MacWorkspaceFileOperations: Sendable {
    struct Identity: Sendable, Equatable, Codable {
        let device: dev_t
        let inode: ino_t
        let type: mode_t
        let birthSeconds: Int
        let birth: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            type = info.st_mode & S_IFMT
            birthSeconds = info.st_birthtimespec.tv_sec
            birth = info.st_birthtimespec.tv_nsec
        }
    }

    struct Item: Sendable, Codable {
        let name: String
        let identity: Identity
    }

    struct TrashReceipt: Identifiable, Sendable {
        let id: UUID
        let original: MacWorkspaceFileOperations
        let item: Item
        let trashed: URL
        let history: URL?
        let trashDirectoryIdentity: Identity
    }

    /// Why one item of a batch trash could not be moved. The case set is
    /// deliberately small so the UI can phrase one honest sentence per
    /// survivor; the item itself stays in place for every kind.
    enum TrashFailureKind: String, Sendable, Codable {
        /// A draft attachment, the managed conversations root or one of its
        /// task folders still references the item or its directory.
        case protected
        /// The pinned identity no longer matches: the item changed or was
        /// replaced after the user opened the action.
        case changed
        /// The item is no longer at its captured name.
        case missing
        /// Any other filesystem refusal (permissions, locks, ...).
        case denied
    }

    struct TrashBatchFailure: Sendable, Equatable {
        let name: String
        let kind: TrashFailureKind
    }

    /// Batch outcome keeps successes and failures apart so the caller can
    /// report both honestly; every failed item is still at its origin.
    /// `moved` counts every item the system Trash accepted, independent of
    /// `receipts`: Finder can take an item yet deny the app read-back, so a
    /// verifiable receipt is never required for a truthful moved count.
    struct TrashBatchOutcome: Sendable {
        var moved: [String] = []
        var receipts: [TrashReceipt] = []
        var failures: [TrashBatchFailure] = []
    }

    let directory: URL
    private let root: MacAgentWorkspaceRoot
    private let directoryPath: String
    let directoryIdentity: Identity
    var rootURL: URL? { root.physicalPath.map { URL(fileURLWithPath: $0, isDirectory: true) } }

    init(root rootURL: URL, directory dirURL: URL, managedConversationsRoot: URL?) throws {
        let root = MacAgentWorkspaceRoot(rootURL)
        guard let base = root.physicalPath,
              let folder = MacAgentWorkspacePinSupport.physicalPath(dirURL.path),
              Self.canonicalInput(rootURL.path, matches: base), Self.canonicalInput(dirURL.path, matches: folder),
              base != "/", MacAgentWorkspacePinSupport.isContained(folder, in: base)
        else { throw CocoaError(.fileWriteNoPermission) }
        if let managedConversationsRoot,
           let protected = MacAgentWorkspacePinSupport.physicalPath(managedConversationsRoot.path),
           folder == protected { throw CocoaError(.fileWriteNoPermission) }
        self.root = root
        self.directory = URL(fileURLWithPath: folder, isDirectory: true)
        let relative = URL(fileURLWithPath: folder).pathComponents.dropFirst(URL(fileURLWithPath: base).pathComponents.count)
        self.directoryPath = (Array(relative) + ["floe-entry"]).joined(separator: "/")
        _ = try MacAgentWorkspacePinSupport.standardizedRelativePath(directoryPath)
        directoryIdentity = try MacAgentWorkspacePinSupport.withPinnedTarget(physicalRoot: base, relative: directoryPath, root: root) { pin in
            var info = stat()
            guard fstat(pin.parentFileDescriptor, &info) == 0 else { throw CocoaError(.fileReadNoPermission) }
            return Identity(info)
        }
    }

    private static func canonicalInput(_ path: String, matches actual: String) -> Bool {
        path == actual || (["/tmp", "/var"].contains { path == $0 || path.hasPrefix($0 + "/") } && "/private" + path == actual)
    }

    /// Foundation can present /private/var and /private/tmp without /private.
    /// Permit only the two existing canonical aliases, never an arbitrary link.
    func matchesCurrentDirectory(_ visible: URL) -> Bool {
        Self.canonicalInput(visible.path, matches: directory.path)
            && MacAgentWorkspacePinSupport.physicalPath(visible.path) == directory.path
            && parentIsCurrent()
    }

    private func withParent<T>(_ work: (Int32) throws -> T) throws -> T {
        guard let base = root.physicalPath else { throw CocoaError(.fileWriteNoPermission) }
        return try MacAgentWorkspacePinSupport.withPinnedTarget(physicalRoot: base, relative: directoryPath, root: root) { pin in
            var info = stat()
            guard fstat(pin.parentFileDescriptor, &info) == 0, Identity(info) == directoryIdentity else {
                throw CocoaError(.fileWriteNoPermission)
            }
            return try work(pin.parentFileDescriptor)
        }
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains(":") && !name.contains("\\")
            && name.utf8.count <= 255 && (try? MacAgentWorkspacePinSupport.standardizedRelativePath(name)) == name
    }

    /// Active or saved draft attachments, their containing directories, and
    /// the app-owned conversation roots cannot be renamed or trashed here.
    static func canMove(_ url: URL, protecting files: Set<URL>, managedConversationsRoot: URL?) -> Bool {
        let source = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard !files.contains(where: { $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with: source) }) else { return false }
        if let managed = managedConversationsRoot?.resolvingSymlinksInPath().standardizedFileURL.pathComponents {
            if managed.starts(with: source) || Array(source.dropLast()) == managed { return false }
        }
        return true
    }

    private static func identity(at name: String, in parent: Int32) throws -> Identity {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure() }
        let type = info.st_mode & S_IFMT
        guard type == S_IFDIR || (type == S_IFREG && info.st_nlink == 1) else { throw CocoaError(.fileWriteNoPermission) }
        return Identity(info)
    }

    private static func failure() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    func parentIsCurrent() -> Bool {
        (try? withParent { _ in true }) == true
    }

    func capture(_ name: String) throws -> Item {
        guard Self.validName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
        return try withParent { Item(name: name, identity: try Self.identity(at: name, in: $0)) }
    }

    func createFolder(_ name: String) throws {
        guard Self.validName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
        try withParent { parent in
            guard mkdirat(parent, name, 0o700) == 0 else { throw Self.failure() }
        }
    }

    /// Exclusive publish with before/after identity validation. If another
    /// process substituted an item, put it back only into a vacant slot.
    private static func move(_ item: Item, from source: Int32, to target: Int32, name: String) throws {
        guard try identity(at: item.name, in: source) == item.identity else { throw CocoaError(.fileWriteFileExists) }
        guard renameatx_np(source, item.name, target, name, UInt32(RENAME_EXCL)) == 0 else { throw failure() }
        guard (try? identity(at: name, in: target)) == item.identity else {
            _ = renameatx_np(target, name, source, item.name, UInt32(RENAME_EXCL))
            throw CocoaError(.fileWriteFileExists)
        }
    }

    func rename(_ item: Item, to name: String) throws {
        guard Self.validName(name), item.name != name else { throw CocoaError(.fileWriteInvalidFileName) }
        try withParent { try Self.move(item, from: $0, to: $0, name: name) }
    }

    func move(_ item: Item, to destination: Self, protecting files: Set<URL>, managedConversationsRoot: URL?) throws {
        let source = directory.appendingPathComponent(item.name)
        guard root.physicalPath == destination.root.physicalPath, directoryIdentity != destination.directoryIdentity,
              Self.canMove(source, protecting: files, managedConversationsRoot: managedConversationsRoot),
              !destination.directory.pathComponents.starts(with: source.pathComponents) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        // Space can display the parent of several managed task folders.
        // A move must retain the conversation that owns those files.
        if let managed = managedConversationsRoot?.resolvingSymlinksInPath().standardizedFileURL.pathComponents {
            func taskFolder(_ url: URL) -> String? {
                let path = url.pathComponents
                return path.starts(with: managed) ? path.dropFirst(managed.count).first : nil
            }
            guard taskFolder(directory) == taskFolder(destination.directory) else { throw CocoaError(.fileWriteNoPermission) }
        }
        try withParent { from in
            try destination.withParent { to in try Self.move(item, from: from, to: to, name: item.name) }
        }
    }

    /// Copy a regular file through held descriptors, preserving its contents
    /// and metadata. Publish only a complete copy and never replace a name.
    func duplicate(_ item: Item, suffix: String) throws -> String {
        guard item.identity.type == S_IFREG, Self.validName(suffix) else { throw CocoaError(.fileWriteNoPermission) }
        return try withParent { parent in
            let source = openat(parent, item.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard source >= 0 else { throw Self.failure() }
            defer { close(source) }
            var before = stat()
            guard fstat(source, &before) == 0, Identity(before) == item.identity, before.st_nlink == 1 else {
                throw CocoaError(.fileReadNoPermission)
            }
            let stage = ".floe-duplicate-" + UUID().uuidString
            let copy = openat(parent, stage, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard copy >= 0 else { throw Self.failure() }
            defer {
                var held = stat(), named = stat()
                if fstat(copy, &held) == 0, fstatat(parent, stage, &named, AT_SYMLINK_NOFOLLOW) == 0,
                   Identity(held) == Identity(named) { _ = unlinkat(parent, stage, 0) }
                close(copy)
            }
            guard fcopyfile(source, copy, nil, copyfile_flags_t(COPYFILE_ALL)) == 0, fsync(copy) == 0 else { throw Self.failure() }
            var after = stat(), copied = stat()
            guard fstat(source, &after) == 0, after.st_nlink == 1,
                  after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec, after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
                  try Self.identity(at: item.name, in: parent) == item.identity,
                  fstat(copy, &copied) == 0, copied.st_size == before.st_size else { throw CocoaError(.fileReadCorruptFile) }
            let staged = Item(name: stage, identity: Identity(copied))
            let extensionText = (item.name as NSString).pathExtension
            let ending = extensionText.isEmpty ? "" : "." + extensionText
            let stem = (item.name as NSString).deletingPathExtension
            for number in 1...Int.max {
                let tail = " " + suffix + (number == 1 ? "" : " " + String(number)) + ending
                var prefix = stem
                while !prefix.isEmpty && prefix.utf8.count + tail.utf8.count > 255 { prefix.removeLast() }
                let name = prefix + tail
                guard Self.validName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
                do {
                    try withParent { target in try Self.move(staged, from: parent, to: target, name: name) }
                    return name
                } catch let cause as NSError where cause.domain == NSPOSIXErrorDomain && cause.code == Int(EEXIST) {
                    continue
                }
            }
            throw CocoaError(.fileWriteFileExists)
        }
    }

    func trash(_ item: Item, recordingIn history: URL? = nil) throws -> TrashReceipt? {
        // FileManager's Trash API accepts URLs. A private staging directory
        // lets us hand it the checked inode under its original display name.
        try withParent { parent in
            let id = UUID()
            var trashedBySystem = false
            defer {
                if !trashedBySystem, let history { MacWorkspaceTrashRecord.forget(id, in: history) }
            }
            // Journal before moving. A bookmark can follow the original inode
            // even if the process exits before Trash returns its collision name.
            var record: MacWorkspaceTrashRecord?
            if let history {
                record = try MacWorkspaceTrashRecord(id: id, original: self, item: item)
                try record?.save(in: history)
            }
            let stage = "Floe Recovery " + UUID().uuidString
            guard mkdirat(parent, stage, 0o700) == 0 else { throw Self.failure() }
            defer { _ = unlinkat(parent, stage, AT_REMOVEDIR) } // only if empty
            let fd = openat(parent, stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Self.failure() }
            defer { close(fd) }
            try Self.move(item, from: parent, to: fd, name: item.name)
            let staged = directory.appendingPathComponent(stage, isDirectory: true).appendingPathComponent(item.name)
            var resulting: NSURL?
            do {
                guard let reference = (staged as NSURL).fileReferenceURL(),
                      try Self.identity(at: item.name, in: fd) == item.identity else { throw CocoaError(.fileReadNoPermission) }
                try FileManager.default.trashItem(at: reference, resultingItemURL: &resulting)
                trashedBySystem = true
            } catch {
                // Preserve a recoverable copy in the recovery folder if the
                // original name has meanwhile been claimed.
                try Self.move(item, from: fd, to: parent, name: item.name)
                throw error
            }
            let trashed = resulting as URL?
            if let history, var record {
                // The system move has committed. Metadata is best-effort now:
                // never report a failed delete or try to move the item again
                // merely because Trash is private to Finder on this Mac.
                record.didTrash(to: trashed)
                try? record.save(in: history)
            }
            guard let trashed, trashed.isFileURL else { return nil }
            guard let trashDirectoryIdentity = Self.readableTrashDirectory(trashed.deletingLastPathComponent()) else { return nil }
            var info = stat()
            guard lstat(trashed.path, &info) == 0, Identity(info) == item.identity else { return nil }
            let receipt = TrashReceipt(id: id, original: self, item: item, trashed: trashed, history: history,
                                       trashDirectoryIdentity: trashDirectoryIdentity)
            return receipt
        }
    }

    /// Batch move to the system Trash reuses the single-item `trash` path for
    /// every entry: same pinned-identity staging, same journaling, same
    /// exclusive publish. One item's failure never aborts the remaining items
    /// and never hides them; the origin of every failed item is untouched, so
    /// the caller can keep reporting it (and the user can retry) after a
    /// partial run. Successful items are recoverable through the same
    /// receipts and history records as a single trash.
    func trashBatch(_ items: [Item], protecting files: Set<URL>,
                    managedConversationsRoot: URL?, recordingIn history: URL?) -> TrashBatchOutcome {
        var outcome = TrashBatchOutcome()
        var seen = Set<String>()
        for item in items where seen.insert(item.name).inserted {
            let url = directory.appendingPathComponent(item.name)
            guard Self.canMove(url, protecting: files, managedConversationsRoot: managedConversationsRoot) else {
                outcome.failures.append(.init(name: item.name, kind: .protected))
                continue
            }
            do {
                if let receipt = try trash(item, recordingIn: history) {
                    outcome.receipts.append(receipt)
                }
                // A nil receipt still means the system Trash accepted the
                // item: only the private receipt could not be verified.
                // Never report that as a failure or move anything back.
                outcome.moved.append(item.name)
            } catch let error as NSError {
                let kind: TrashFailureKind
                if (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
                    || (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileNoSuchFile.rawValue) {
                    kind = .missing
                } else if (error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST))
                    || (error.domain == NSCocoaErrorDomain
                        && (error.code == CocoaError.fileWriteFileExists.rawValue
                            || error.code == CocoaError.fileReadNoPermission.rawValue
                            || error.code == CocoaError.fileWriteNoPermission.rawValue)) {
                    // Identity mismatch and guard refusals both surface as
                    // "changed or protected"; phrase it as a refresh hint.
                    kind = .changed
                } else {
                    kind = .denied
                }
                outcome.failures.append(.init(name: item.name, kind: kind))
            }
        }
        return outcome
    }

    static func readableTrashDirectory(_ directory: URL) -> Identity? {
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return Identity(info)
    }

    static func restore(_ receipt: TrashReceipt) throws {
        let trashParent = receipt.trashed.deletingLastPathComponent()
        guard let actual = MacAgentWorkspacePinSupport.physicalPath(trashParent.path),
              canonicalInput(trashParent.path, matches: actual) else { throw CocoaError(.fileWriteNoPermission) }
        // The system .Trashes ancestor on external volumes is search-only.
        // Open the user-specific directory directly, then bind the actual
        // descriptor to the captured identity before touching its entries.
        let source = open(actual, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { throw failure() }
        defer { close(source) }
        var info = stat()
        guard fstat(source, &info) == 0, Identity(info) == receipt.trashDirectoryIdentity else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try receipt.original.withParent { destination in
            try move(Item(name: receipt.trashed.lastPathComponent, identity: receipt.item.identity),
                     from: source, to: destination, name: receipt.item.name)
        }
        if let history = receipt.history {
            MacWorkspaceTrashRecord.forget(receipt.id, in: history)
        }
    }

    // MARK: - Office body reading & verified editable copies

    /// Same 128 MiB package ceiling `OfficeDocumentService` enforces.
    static let maximumOfficeBytes: Int64 = 128 * 1_024 * 1_024

    /// A verified editable Office copy published under a fresh name.
    struct OfficeCopyResult: Sendable {
        let name: String
        let url: URL
        let identity: Identity
        let page: FloeMacOfficePage
    }

    /// Reads the visible Office body (`.docx`/`.xlsx`/`.pptx`) of a pinned
    /// regular file through `FloeDocuments.OfficeDocumentService` (iPad 425
    /// `StudioOfficePage` visible-cell rules). The bytes are streamed from the
    /// verified `O_NOFOLLOW` descriptor into a private 0700 staging directory
    /// inside the workspace, so `OfficeDocumentService` never follows a swapped
    /// path outside the root or reads credential material.
    func readOffice(_ item: Item) throws -> FloeMacOfficePage {
        try withOfficeStaging(for: item) { parent, source, before, stageURL, _ in
            let sourceURL = stageURL.appendingPathComponent("source.\(officeExtension(item.name))")
            let page = try FloeMacOfficeProjection.inspect(url: sourceURL)
            try verifyOfficeSourceUnchanged(item, open: source, expected: before, in: parent)
            return page
        }
    }

    /// Writes the user's field edits as a NEW editable Office copy beside the
    /// original, leaving the original untouched. All package rewriting and
    /// reopen verification happen inside the private 0700 staging directory;
    /// the finished copy is then published into the pinned workspace directory
    /// with `renameatx_np(RENAME_EXCL)` (hard-link fallback), so an existing
    /// file is never overwritten. External edits to the original — both path
    /// replacement and in-place writes — are rejected as `.changedDocument`.
    func saveOfficeCopy(_ item: Item, updates: [String: String],
                        expectedRevision: String, suffix: String,
                        publication: MacFileCopyPublication? = nil,
                        published didPublish: (String) -> Void = { _ in }) throws -> OfficeCopyResult {
        guard Self.validName(suffix), !updates.isEmpty else {
            throw FloeMacOfficeError.invalidUpdate
        }
        return try withOfficeStaging(for: item) { parent, source, before, stageURL, stage in
            let ext = officeExtension(item.name)
            let sourceURL = stageURL.appendingPathComponent("source.\(ext)")
            let outputLeaf = "copy.\(ext)"
            let outputURL = stageURL.appendingPathComponent(outputLeaf)
            let page = try FloeMacOfficeProjection.writeVerifiedCopy(
                sourceURL: sourceURL,
                outputURL: outputURL,
                fileName: item.name,
                updates: updates,
                expectedSHA256: expectedRevision
            )
            try Task.checkCancellation()
            try verifyOfficeSourceUnchanged(item, open: source, expected: before, in: parent)

            let output = openat(stage, outputLeaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard output >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { Darwin.close(output) }
            var staged = stat()
            guard fstat(output, &staged) == 0, staged.st_mode & S_IFMT == S_IFREG,
                  staged.st_nlink == 1, staged.st_uid == geteuid(),
                  fchmod(output, before.st_mode & 0o777) == 0, fsync(output) == 0 else {
                throw CocoaError(.fileWriteNoPermission)
            }
            let verifiedOutput = Identity(staged)
            let publishedName = try publishOfficeCopy(stage: stage, leaf: outputLeaf, parent: parent,
                                                       originalName: item.name, suffix: suffix, publication: publication) {
                try verifyOfficeSourceUnchanged(item, open: source, expected: before, in: parent)
                guard try Self.identity(at: outputLeaf, in: stage) == verifiedOutput else {
                    throw FloeMacOfficeError.changedDocument
                }
            }
            didPublish(publishedName)
            var published = stat()
            guard fstatat(parent, publishedName, &published, AT_SYMLINK_NOFOLLOW) == 0,
                  published.st_dev == staged.st_dev, published.st_ino == staged.st_ino,
                  published.st_mode & S_IFMT == S_IFREG, published.st_nlink == 1,
                  fsync(parent) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            return OfficeCopyResult(
                name: publishedName,
                url: directory.appendingPathComponent(publishedName),
                identity: Identity(published),
                page: page
            )
        }
    }

    private func officeExtension(_ name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }

    /// Streams the pinned original into a private 0700 staging directory inside
    /// the pinned workspace directory, verifies containment and no-follow
    /// identity on every descriptor, and removes the staging directory on exit.
    private func withOfficeStaging<T>(
        for item: Item,
        _ body: (_ parent: Int32, _ source: Int32, _ before: stat, _ stageURL: URL, _ stage: Int32) throws -> T
    ) throws -> T {
        guard item.identity.type == S_IFREG,
              OfficeDocumentKind(url: URL(fileURLWithPath: item.name)) != nil else {
            throw FloeMacOfficeError.unsupportedFormat
        }
        return try withParent { parent in
            let source = openat(parent, item.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard source >= 0 else { throw Self.failure() }
            defer { Darwin.close(source) }
            var before = stat()
            var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fstat(source, &before) == 0 else { throw Self.failure() }
            guard Identity(before) == item.identity else { throw FloeMacOfficeError.changedDocument }
            guard before.st_nlink == 1, before.st_size >= 0, before.st_size <= Self.maximumOfficeBytes,
                  fcntl(source, F_GETPATH, &pathBuffer) == 0,
                  let openedPath = pathBuffer.withUnsafeBufferPointer({ buffer in
                      buffer.baseAddress.flatMap { String(validatingCString: $0) }
                  }),
                  let base = root.physicalPath,
                  let physicalSource = MacAgentWorkspacePinSupport.physicalPath(openedPath),
                  MacAgentWorkspacePinSupport.isContained(physicalSource, in: base),
                  !BridgeAbsoluteFileRead.isSecretPath(physicalSource) else {
                throw CocoaError(.fileReadNoPermission)
            }

            let stageName = ".floe-office-" + UUID().uuidString
            guard mkdirat(parent, stageName, 0o700) == 0 else { throw Self.failure() }
            let stage = openat(parent, stageName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard stage >= 0 else {
                _ = unlinkat(parent, stageName, AT_REMOVEDIR)
                throw Self.failure()
            }
            let ext = officeExtension(item.name)
            let sourceLeaf = "source.\(ext)"
            let outputLeaf = "copy.\(ext)"
            // `stage` is a private 0700 directory we just created: remove our
            // two leaves, close the descriptor once, then remove the empty dir.
            defer {
                _ = unlinkat(stage, sourceLeaf, 0)
                _ = unlinkat(stage, outputLeaf, 0)
                Darwin.close(stage)
                _ = unlinkat(parent, stageName, AT_REMOVEDIR)
            }

            var stageInfo = stat(), namedStage = stat()
            let stagePath = directory.appendingPathComponent(stageName, isDirectory: true).path
            guard fstat(stage, &stageInfo) == 0, stageInfo.st_mode & S_IFMT == S_IFDIR,
                  stageInfo.st_uid == geteuid(),
                  fstatat(parent, stageName, &namedStage, AT_SYMLINK_NOFOLLOW) == 0,
                  stageInfo.st_dev == namedStage.st_dev, stageInfo.st_ino == namedStage.st_ino,
                  let base = root.physicalPath,
                  let physicalStage = MacAgentWorkspacePinSupport.physicalPath(stagePath),
                  physicalStage == stagePath,
                  MacAgentWorkspacePinSupport.isContained(physicalStage, in: base),
                  !BridgeAbsoluteFileRead.isSecretPath(physicalStage) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            let stageURL = URL(fileURLWithPath: physicalStage, isDirectory: true)
            let sourceFD = openat(stage, sourceLeaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard sourceFD >= 0 else { throw Self.failure() }
            var copyError: Error?
            do {
                var buffer = [UInt8](repeating: 0, count: 256 * 1_024)
                var offset: off_t = 0
                while offset < before.st_size {
                    try Task.checkCancellation()
                    let count = min(Int64(buffer.count), before.st_size - offset)
                    let readCount = buffer.withUnsafeMutableBytes { raw in
                        Darwin.pread(source, raw.baseAddress!, Int(count), offset)
                    }
                    if readCount < 0 && errno == EINTR { continue }
                    guard readCount > 0 else { throw CocoaError(.fileReadCorruptFile) }
                    var written = 0
                    while written < readCount {
                        let writeCount = buffer[written..<readCount].withUnsafeBytes { raw in
                            Darwin.write(sourceFD, raw.baseAddress!, raw.count)
                        }
                        if writeCount < 0 && errno == EINTR { continue }
                        guard writeCount > 0 else { throw CocoaError(.fileWriteUnknown) }
                        written += writeCount
                    }
                    offset += off_t(readCount)
                }
                guard offset == before.st_size, fsync(sourceFD) == 0 else {
                    throw CocoaError(.fileWriteUnknown)
                }
            } catch {
                copyError = error
            }
            Darwin.close(sourceFD)
            if let copyError { throw copyError }
            try verifyOfficeSourceUnchanged(item, open: source, expected: before, in: parent)

            return try body(parent, source, before, stageURL, stage)
        }
    }

    private func verifyOfficeSourceUnchanged(_ item: Item, open source: Int32,
                                             expected before: stat, in parent: Int32) throws {
        var after = stat(), named = stat()
        guard fstat(source, &after) == 0, after.st_nlink == 1,
              after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
              fstatat(parent, item.name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              Identity(named) == item.identity, named.st_nlink == 1 else {
            throw FloeMacOfficeError.changedDocument
        }
    }

    /// Publishes the verified copy from `stage` into `parent` under the first
    /// vacant `<stem> <suffix>.<ext>`, `<stem> <suffix> 2.<ext>`, ... name.
    /// `RENAME_EXCL` (or `linkat` where exchange flags are unsupported) makes
    /// overwriting an existing workspace entry impossible, even under a race.
    private func publishOfficeCopy(stage: Int32, leaf: String, parent: Int32,
                                   originalName: String, suffix: String, publication: MacFileCopyPublication?,
                                   validate: @Sendable () throws -> Void) throws -> String {
        let ext = (originalName as NSString).pathExtension
        let ending = ext.isEmpty ? "" : "." + ext
        let stem = (originalName as NSString).deletingPathExtension
        for number in 1...Int.max {
            try Task.checkCancellation()
            let tail = " " + suffix + (number == 1 ? "" : " " + String(number)) + ending
            var prefix = stem
            while !prefix.isEmpty && prefix.utf8.count + tail.utf8.count > 255 { prefix.removeLast() }
            let name = prefix + tail
            guard Self.validName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
            var code = try MacFileCopyPublication.attempt(publication) {
                try validate()
                return renameatx_np(stage, leaf, parent, name, UInt32(RENAME_EXCL))
            }
            if code == 0 { return name }
            if code == ENOTSUP || code == EOPNOTSUPP {
                code = try MacFileCopyPublication.attempt(publication) {
                    try validate()
                    return linkat(stage, leaf, parent, name, 0)
                }
                if code == 0 {
                    _ = unlinkat(stage, leaf, 0)
                    return name
                }
            }
            if code == EEXIST { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

#if FLOE_MAC_HOST_SMOKE
enum MacWorkspaceFileOperationsSmoke {
    static func verifyTransfers(in root: URL) throws -> Bool {
        let fm = FileManager.default
        let base = root.appendingPathComponent("Transfers-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let from = try MacWorkspaceFileOperations(root: base, directory: base, managedConversationsRoot: nil)
        try from.createFolder("Destination")
        let folder = base.appendingPathComponent("Destination", isDirectory: true)
        let into = try MacWorkspaceFileOperations(root: base, directory: folder, managedConversationsRoot: nil)
        let file = base.appendingPathComponent("example.dat"), bytes = Data([0, 0xff, 7, 12])
        try bytes.write(to: file)
        let item = try from.capture("example.dat")
        let copy = try from.duplicate(item, suffix: "copy")
        let next = try from.duplicate(item, suffix: "copy")
        guard copy == "example copy.dat", next == "example copy 2.dat",
              try Data(contentsOf: base.appendingPathComponent(copy)) == bytes,
              try Data(contentsOf: base.appendingPathComponent(next)) == bytes else { return false }
        func rejected(_ action: () throws -> Void) -> Bool {
            do { try action(); return false } catch { return true }
        }
        let target = folder.appendingPathComponent(item.name)
        let otherBytes = Data([0x18])
        try otherBytes.write(to: target)
        guard rejected({ try from.move(item, to: into, protecting: [], managedConversationsRoot: nil) }),
              try Data(contentsOf: target) == otherBytes, try Data(contentsOf: file) == bytes else { return false }
        try fm.removeItem(at: target)
        let differentRoot = try MacWorkspaceFileOperations(root: folder, directory: folder, managedConversationsRoot: nil)
        guard rejected({ try from.move(item, to: differentRoot, protecting: [], managedConversationsRoot: nil) }),
              rejected({ try from.move(item, to: into, protecting: [file], managedConversationsRoot: nil) }),
              rejected({ try from.move(try from.capture("Destination"), to: into, protecting: [], managedConversationsRoot: nil) }),
              rejected({ _ = try from.duplicate(try from.capture("Destination"), suffix: "copy") }) else { return false }
        try from.move(item, to: into, protecting: [], managedConversationsRoot: nil)
        try bytes.write(to: file)
        guard try Data(contentsOf: target) == bytes,
              rejected({ _ = try from.duplicate(item, suffix: "copy") }),
              rejected({ try from.move(item, to: into, protecting: [], managedConversationsRoot: nil) }) else { return false }
        try into.createFolder("Nested")
        let nested = try into.capture("Nested"), held = folder.appendingPathComponent("Nested/attached.txt")
        try bytes.write(to: held)
        guard rejected({ try into.move(nested, to: from, protecting: [held], managedConversationsRoot: nil) }) else { return false }
        try into.move(nested, to: from, protecting: [], managedConversationsRoot: nil)
        let alias = base.appendingPathComponent("Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
        return try Data(contentsOf: base.appendingPathComponent("Nested/attached.txt")) == bytes
            && rejected({ _ = try from.capture("Alias") })
            && rejected({ _ = try MacWorkspaceFileOperations(root: base, directory: alias, managedConversationsRoot: nil) })
    }

    /// Synthetic batch-trash checks against the same fixture style as the
    /// single-item path: everything lives under a unique temporary root and
    /// is removed on return; the real Trash and user folders are untouched.
    static func verifyBatchTrash(in root: URL) throws -> Bool {
        func fail(_ label: String, _ detail: String = "") -> Bool {
            FileHandle.standardError.write(Data("Batch trash fixture \(label): \(detail)\n".utf8))
            return false
        }
        let fm = FileManager.default
        let base = root.appendingPathComponent("BatchTrash-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let ops = try MacWorkspaceFileOperations(root: base, directory: base, managedConversationsRoot: nil)
        // Unique fixture names keep the real system Trash scoped to this run.
        let tag = String(UUID().uuidString.prefix(8))
        // Each phase journals in its own history directory so a phase that
        // legitimately leaves records (restricted Trash introspection) can
        // never contaminate another phase's assertions.
        let history1 = base.appendingPathComponent("History1", isDirectory: true)
        let history2 = base.appendingPathComponent("History2", isDirectory: true)
        let history3 = base.appendingPathComponent("History3", isDirectory: true)

        // Full success. Hosts whose privacy settings deny Trash introspection
        // still journal confirmed records but can hand back zero (or only
        // some) receipts; the moved count must be truthful in every mix, and
        // put-back is exercised only when every receipt verified.
        var names: [String] = []
        var captured: [MacWorkspaceFileOperations.Item] = []
        for index in 0..<3 {
            let name = "Batch \(index) \(tag).dat"
            try Data([UInt8(index)]).write(to: base.appendingPathComponent(name))
            names.append(name)
            captured.append(try ops.capture(name))
        }
        let outcome = ops.trashBatch(captured, protecting: [], managedConversationsRoot: nil, recordingIn: history1)
        guard outcome.failures.isEmpty else {
            return fail("full.failures", outcome.failures.map { "\($0.name):\($0.kind.rawValue)" }.joined(separator: ","))
        }
        guard outcome.moved.count == 3 else {
            return fail("full.moved", "moved=\(outcome.moved.count) receipts=\(outcome.receipts.count)")
        }
        for name in names where fm.fileExists(atPath: base.appendingPathComponent(name).path) {
            return fail("full.stillAtOrigin", name)
        }
        var records = try MacWorkspaceTrashRecord.entries(for: base, in: history1)
        guard records.count == 3 else { return fail("full.records", "count=\(records.count)") }
        guard records.allSatisfy(\.confirmedBySystem) else { return fail("full.unconfirmed") }
        if outcome.receipts.count == 3 {
            for name in names {
                guard let record = records.first(where: { $0.name == name }) else { return fail("full.recordMissing", name) }
                do { try record.restore(root: base, history: history1, managed: nil) }
                catch { return fail("full.restore", "\(name): \(error)") }
            }
            for (index, name) in names.enumerated() {
                let bytes = try Data(contentsOf: base.appendingPathComponent(name))
                guard bytes == Data([UInt8(index)]) else { return fail("full.bytes", "\(name): \(bytes.count)B") }
            }
            records = try MacWorkspaceTrashRecord.entries(for: base, in: history1)
            guard records.isEmpty else { return fail("full.recordsLeft", "count=\(records.count)") }

            // Partial failure: one captured item is replaced before the
            // batch runs. It alone fails (kind .changed) and stays at the
            // origin with the replacement bytes; the other item still
            // reaches the Trash and restores cleanly.
            let doomed = "Doomed \(tag).dat", healthy = "Healthy \(tag).dat"
            try Data("original".utf8).write(to: base.appendingPathComponent(doomed))
            try Data("fine".utf8).write(to: base.appendingPathComponent(healthy))
            let batch = [try ops.capture(doomed), try ops.capture(healthy)]
            // Atomic replace yields a new inode/birth, so the pinned identity
            // no longer matches the name — the same guard a real swap trips.
            try Data("replacement".utf8).write(to: base.appendingPathComponent(doomed), options: .atomic)
            let partial = ops.trashBatch(batch, protecting: [], managedConversationsRoot: nil, recordingIn: history2)
            guard partial.failures.count == 1, partial.failures.first?.name == doomed,
                  partial.failures.first?.kind == .changed else {
                return fail("partial.failures", partial.failures.map { "\($0.name):\($0.kind.rawValue)" }.joined(separator: ","))
            }
            guard partial.moved == [healthy] else { return fail("partial.moved", partial.moved.joined(separator: ",")) }
            guard partial.receipts.count == 1 else { return fail("partial.receipts", "count=\(partial.receipts.count)") }
            let doomedBytes = try Data(contentsOf: base.appendingPathComponent(doomed))
            guard doomedBytes == Data("replacement".utf8) else { return fail("partial.doomedBytes") }
            guard !fm.fileExists(atPath: base.appendingPathComponent(healthy).path) else { return fail("partial.healthyAtOrigin") }
            guard let healthyRecord = try MacWorkspaceTrashRecord.entries(for: base, in: history2).first,
                  healthyRecord.name == healthy else { return fail("partial.recordMissing") }
            do { try healthyRecord.restore(root: base, history: history2, managed: nil) }
            catch { return fail("partial.restore", String(describing: error)) }
            guard try Data(contentsOf: base.appendingPathComponent(healthy)) == Data("fine".utf8) else {
                return fail("partial.healthyBytes")
            }
        } else if outcome.receipts.isEmpty {
            FileHandle.standardError.write(Data(("Batch trash fixture: restricted Trash read-back; "
                                                + "skipped put-back checks, \(names.count) uniquely named "
                                                + "items remain in the system Trash.\n").utf8))
        } else {
            FileHandle.standardError.write(Data(("Batch trash fixture: mixed Trash read-back "
                                                + "(\(outcome.receipts.count)/3); skipped put-back checks.\n").utf8))
        }

        // Protection guard: an item referenced by the protected set is
        // reported as .protected, kept in place, and never journaled. This
        // phase never depends on Trash introspection.
        let held = "Held \(tag).dat"
        let heldURL = base.appendingPathComponent(held)
        try Data("held".utf8).write(to: heldURL)
        let blocked = ops.trashBatch([try ops.capture(held)], protecting: [heldURL],
                                     managedConversationsRoot: nil, recordingIn: history3)
        guard blocked.moved.isEmpty else { return fail("protected.moved", blocked.moved.joined(separator: ",")) }
        guard blocked.receipts.isEmpty else { return fail("protected.receipts") }
        guard blocked.failures == [.init(name: held, kind: .protected)] else {
            return fail("protected.failures", blocked.failures.map { "\($0.name):\($0.kind.rawValue)" }.joined(separator: ","))
        }
        guard try Data(contentsOf: heldURL) == Data("held".utf8) else { return fail("protected.bytes") }
        guard try MacWorkspaceTrashRecord.entries(for: base, in: history3).isEmpty else { return fail("protected.journaled") }
        return true
    }

    // MARK: Synthetic Office body & verified-copy checks

    private static let officeCRCTable: [UInt32] = (0..<256).map { value -> UInt32 in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1 }
        return crc
    }

    /// Minimal stored (method 0) ZIP package so the Office checks need no
    /// external fixture files or third-party writers.
    private static func storedOfficeZip(_ entries: [(String, String)]) -> Data {
        func crc32(_ bytes: [UInt8]) -> UInt32 {
            var crc: UInt32 = 0xffff_ffff
            for byte in bytes { crc = (crc >> 8) ^ officeCRCTable[Int((crc ^ UInt32(byte)) & 0xff)] }
            return crc ^ 0xffff_ffff
        }
        func u16(_ value: UInt16, into out: inout [UInt8]) {
            out.append(UInt8(value & 0xff)); out.append(UInt8(value >> 8))
        }
        func u32(_ value: UInt32, into out: inout [UInt8]) {
            for shift in [0, 8, 16, 24] { out.append(UInt8((value >> shift) & 0xff)) }
        }
        var out: [UInt8] = [], central: [UInt8] = []
        for (name, content) in entries {
            let data = [UInt8](content.utf8), nameBytes = [UInt8](name.utf8)
            let crc = crc32(data), offset = UInt32(out.count)
            u32(0x0403_4b50, into: &out); u16(20, into: &out); u16(0, into: &out); u16(0, into: &out)
            u16(0, into: &out); u16(0, into: &out); u32(crc, into: &out)
            u32(UInt32(data.count), into: &out); u32(UInt32(data.count), into: &out)
            u16(UInt16(nameBytes.count), into: &out); u16(0, into: &out)
            out.append(contentsOf: nameBytes); out.append(contentsOf: data)

            u32(0x0201_4b50, into: &central); u16(20, into: &central); u16(20, into: &central)
            u16(0, into: &central); u16(0, into: &central); u16(0, into: &central); u16(0, into: &central)
            u32(crc, into: &central); u32(UInt32(data.count), into: &central); u32(UInt32(data.count), into: &central)
            u16(UInt16(nameBytes.count), into: &central); u16(0, into: &central); u16(0, into: &central)
            u16(0, into: &central); u16(0, into: &central); u32(0, into: &central); u32(offset, into: &central)
            central.append(contentsOf: nameBytes)
        }
        let directoryOffset = UInt32(out.count)
        out.append(contentsOf: central)
        u32(0x0605_4b50, into: &out); u16(0, into: &out); u16(0, into: &out)
        u16(UInt16(entries.count), into: &out); u16(UInt16(entries.count), into: &out)
        u32(UInt32(central.count), into: &out); u32(directoryOffset, into: &out); u16(0, into: &out)
        return Data(out)
    }

    private static func officeDOCXFixture(_ paragraphs: [String]) -> Data {
        let w = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
        let body = paragraphs.map { "<w:p><w:r><w:t>\($0)</w:t></w:r></w:p>" }.joined()
        return storedOfficeZip([
            ("[Content_Types].xml", "<Types/>"),
            ("word/document.xml", "<w:document xmlns:w=\"\(w)\"><w:body>\(body)</w:body></w:document>"),
        ])
    }

    private static func officeXLSXFixture() -> Data {
        let s = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let r = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let workbook = "<workbook xmlns=\"\(s)\" xmlns:r=\"\(r)\"><sheets>"
            + "<sheet name=\"Public\" sheetId=\"1\" r:id=\"rId1\"/>"
            + "<sheet name=\"Secret\" sheetId=\"2\" state=\"hidden\" r:id=\"rId2\"/></sheets></workbook>"
        let rels = "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
            + "<Relationship Id=\"rId1\" Type=\"\(r)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
            + "<Relationship Id=\"rId2\" Type=\"\(r)/worksheet\" Target=\"worksheets/sheet2.xml\"/></Relationships>"
        let sheet1 = "<worksheet xmlns=\"\(s)\"><cols><col min=\"3\" max=\"3\" hidden=\"1\"/></cols><sheetData>"
            + "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>Visible A1</t></is></c>"
            + "<c r=\"C1\" t=\"inlineStr\"><is><t>Hidden C1</t></is></c></row>"
            + "<row r=\"2\" hidden=\"1\"><c r=\"A2\" t=\"inlineStr\"><is><t>Hidden A2</t></is></c></row>"
            + "</sheetData></worksheet>"
        let sheet2 = "<worksheet xmlns=\"\(s)\"><sheetData><row r=\"1\">"
            + "<c r=\"A1\" t=\"inlineStr\"><is><t>Secret A1</t></is></c></row></sheetData></worksheet>"
        return storedOfficeZip([
            ("[Content_Types].xml", "<Types/>"),
            ("xl/workbook.xml", workbook),
            ("xl/_rels/workbook.xml.rels", rels),
            ("xl/worksheets/sheet1.xml", sheet1),
            ("xl/worksheets/sheet2.xml", sheet2),
        ])
    }

    /// Exercises the real `MacWorkspaceFileOperations` Office path against a
    /// unique temporary workspace: visible-cell parity with iPad 425, original
    /// preservation, no-overwrite collision naming, external in-place and
    /// atomic-replacement conflicts, hidden-cell refusal, symlink/hard-link
    /// refusal, and staging cleanup. Nothing outside `root` is touched.
    static func verifyOfficeCopies(in root: URL) throws -> Bool {
        func fail(_ label: String, _ detail: String = "") -> Bool {
            FileHandle.standardError.write(Data("Office copy fixture \(label): \(detail)\n".utf8))
            return false
        }
        let fm = FileManager.default
        let base = root.appendingPathComponent("OfficeCopies-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: base) }
        let ops = try MacWorkspaceFileOperations(root: base, directory: base, managedConversationsRoot: nil)

        let docxName = "Plan \(UUID().uuidString.prefix(8)).docx"
        let docxURL = base.appendingPathComponent(docxName)
        let docxBytes = officeDOCXFixture(["Original title", "Body paragraph"])
        try docxBytes.write(to: docxURL, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: docxURL.path)
        let docxItem = try ops.capture(docxName)
        let docxPage = try ops.readOffice(docxItem)
        guard try docxPage.bodyText(limit: 10_000) == "Original title\nBody paragraph" else {
            return fail("docx.read", docxPage.fields.map(\.text).joined(separator: "|"))
        }
        let first = try ops.saveOfficeCopy(
            docxItem, updates: ["word/document.xml|p|0": "Edited title 已编辑"],
            expectedRevision: docxPage.revision, suffix: "copy"
        )
        let expectedCopyName = (docxName as NSString).deletingPathExtension + " copy.docx"
        guard first.name == expectedCopyName,
              try Data(contentsOf: docxURL) == docxBytes,
              try first.page.bodyText(limit: 10_000) == "Edited title 已编辑\nBody paragraph" else {
            return fail("docx.copy", first.name)
        }
        let second = try ops.saveOfficeCopy(
            docxItem, updates: ["word/document.xml|p|1": "Second pass"],
            expectedRevision: docxPage.revision, suffix: "copy"
        )
        let firstCopyBytes = try Data(contentsOf: first.url)
        let secondCopyBytes = try Data(contentsOf: second.url)
        guard second.name == (docxName as NSString).deletingPathExtension + " copy 2.docx",
              secondCopyBytes != firstCopyBytes,
              try Data(contentsOf: docxURL) == docxBytes else {
            return fail("docx.noOverwrite", second.name)
        }
        let copiedMode = (try fm.attributesOfItem(atPath: first.url.path)[.posixPermissions] as? NSNumber)?.intValue
        guard copiedMode == 0o640 else { return fail("docx.mode", "\(copiedMode ?? -1)") }

        // XLSX: visible cells only; hidden row/column/sheet writes fail closed.
        let xlsxName = "Book \(UUID().uuidString.prefix(8)).xlsx"
        let xlsxURL = base.appendingPathComponent(xlsxName)
        try officeXLSXFixture().write(to: xlsxURL, options: .withoutOverwriting)
        let xlsxBytes = try Data(contentsOf: xlsxURL)
        let part = "xl/worksheets/sheet1.xml"
        let xlsxItem = try ops.capture(xlsxName)
        let xlsxPage = try ops.readOffice(xlsxItem)
        guard xlsxPage.partial, xlsxPage.sheets.map(\.name) == ["Public"],
              xlsxPage.fields.map(\.id) == [part + "|c|A1"] else {
            return fail("xlsx.visible", xlsxPage.fields.map(\.id).joined(separator: ","))
        }
        let bookCopy = try ops.saveOfficeCopy(
            xlsxItem, updates: [part + "|c|A1": "Updated", part + "|c|B4": "7"],
            expectedRevision: xlsxPage.revision, suffix: "copy"
        )
        let bookValues = Dictionary(uniqueKeysWithValues: bookCopy.page.fields.map { ($0.id, $0.text) })
        guard bookValues[part + "|c|A1"] == "Updated", bookValues[part + "|c|B4"] == "7",
              try Data(contentsOf: xlsxURL) == xlsxBytes else { return fail("xlsx.copy") }
        for hidden in [[part + "|c|C1": "x"], [part + "|c|A2": "x"], ["xl/worksheets/sheet2.xml|c|A1": "x"]] {
            do {
                _ = try ops.saveOfficeCopy(xlsxItem, updates: hidden, expectedRevision: xlsxPage.revision, suffix: "blocked")
                return fail("xlsx.hiddenAccepted", hidden.keys.first ?? "")
            } catch FloeMacOfficeError.invalidUpdate {}
        }

        // Pre-existing collision target is never overwritten.
        let sentinelURL = base.appendingPathComponent("Sentinel.docx")
        let sentinel = Data("keep existing".utf8)
        try sentinel.write(to: sentinelURL)
        let stem = (docxName as NSString).deletingPathExtension
        let collisionURL = base.appendingPathComponent(stem + " blocked.docx")
        try sentinel.write(to: collisionURL)
        let afterCollision = try ops.saveOfficeCopy(
            docxItem, updates: ["word/document.xml|p|1": "Third pass"],
            expectedRevision: docxPage.revision, suffix: "blocked"
        )
        guard afterCollision.name == stem + " blocked 2.docx",
              try Data(contentsOf: collisionURL) == sentinel else { return fail("collision.overwrote") }

        // External in-place write and atomic replacement both reject stale copies.
        let handle = try FileHandle(forWritingTo: xlsxURL)
        handle.seekToEndOfFile()
        handle.write(Data([0x0a]))
        try handle.close()
        do {
            _ = try ops.saveOfficeCopy(xlsxItem, updates: [part + "|c|A1": "stale"],
                                       expectedRevision: xlsxPage.revision, suffix: "stale")
            return fail("conflict.inPlaceAccepted")
        } catch FloeMacOfficeError.changedDocument {}
        let externalXLSX = try Data(contentsOf: xlsxURL)
        try officeDOCXFixture(["External replacement"]).write(to: docxURL, options: .atomic)
        let externalDOCX = try Data(contentsOf: docxURL)
        do {
            _ = try ops.saveOfficeCopy(docxItem, updates: ["word/document.xml|p|0": "stale"],
                                       expectedRevision: docxPage.revision, suffix: "stale")
            return fail("conflict.replaceAccepted")
        } catch FloeMacOfficeError.changedDocument {}
        guard try Data(contentsOf: xlsxURL) == externalXLSX,
              try Data(contentsOf: docxURL) == externalDOCX else { return fail("conflict.overwroteExternal") }

        // Symlinks and multiply-linked files are refused before staging.
        let linkURL = base.appendingPathComponent("Linked.docx")
        try fm.createSymbolicLink(at: linkURL, withDestinationURL: docxURL)
        let hardURL = base.appendingPathComponent("Hard.docx")
        try fm.linkItem(at: first.url, to: hardURL)
        guard (try? ops.capture("Linked.docx")) == nil, (try? ops.capture("Hard.docx")) == nil else {
            return fail("boundary.linksAccepted")
        }
        let residue = try fm.contentsOfDirectory(atPath: base.path).filter { $0.hasPrefix(".floe-office-") }
        guard residue.isEmpty else { return fail("staging.residue", residue.joined(separator: ",")) }
        return true
    }

    static func verify(in root: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            func fail(_ error: Error? = nil, line: Int = #line) -> Bool {
                let detail = error.map { String(describing: $0) } ?? "unexpected file state"
                FileHandle.standardError.write(Data("File actions fixture line \(line): \(detail)\n".utf8))
                return false
            }
            let fm = FileManager.default
            let base = root.appendingPathComponent("FileActions-" + UUID().uuidString, isDirectory: true)
            do {
                try fm.createDirectory(at: base, withIntermediateDirectories: false)
                defer { try? fm.removeItem(at: base) }
                let ops = try MacWorkspaceFileOperations(root: base, directory: base, managedConversationsRoot: nil)
                guard try verifyTransfers(in: base) else { return fail() }
                guard try verifyBatchTrash(in: base) else { return fail() }
                guard try verifyOfficeCopies(in: base) else { return fail() }
                try ops.createFolder("Input")
                try ops.createFolder("Other")
                do { try ops.createFolder("Input"); return fail() } catch {}
                do { try ops.createFolder("../outside"); return fail() } catch {}
                let source = try ops.capture("Input")
                do { try ops.rename(source, to: "Other"); return fail() } catch {}
                let original = base.appendingPathComponent("Input", isDirectory: true)
                let held = original.appendingPathComponent("note.txt")
                try Data("Original fixture".utf8).write(to: held)
                guard !MacWorkspaceFileOperations.canMove(original, protecting: [held], managedConversationsRoot: nil),
                      !MacWorkspaceFileOperations.canMove(original, protecting: [], managedConversationsRoot: base) else { return fail() }
                try ops.rename(source, to: "Renamed")
                try ops.createFolder("Input") // Replacement at the old path.
                do { try ops.rename(source, to: "Wrong"); return fail() } catch {}
                let name = "Floe fixture " + UUID().uuidString
                try ops.rename(ops.capture("Renamed"), to: name)
                let target = base.appendingPathComponent(name, isDirectory: true)
                let symlink = base.appendingPathComponent("Link")
                try fm.createSymbolicLink(at: symlink, withDestinationURL: target)
                let history = base.appendingPathComponent("History", isDirectory: true)
                guard (try? ops.capture("Link")) == nil,
                      (try? MacWorkspaceFileOperations(root: base, directory: symlink, managedConversationsRoot: nil)) == nil else { return fail() }
                guard let receipt = try ops.trash(ops.capture(name), recordingIn: history) else {
                    let entries = try MacWorkspaceTrashRecord.entries(for: base, in: history)
                    guard !fm.fileExists(atPath: target.path), entries.count == 1,
                          let entry = entries.first, entry.name == name, entry.confirmedBySystem,
                          case .unavailable = entry.availability(root: base, history: history, managed: nil)
                    else { return fail() }
                    FileHandle.standardError.write(Data("Verified Finder recovery with restricted Trash access.\n".utf8))
                    return true
                }
                defer {
                    if !fm.fileExists(atPath: target.path) { try? MacWorkspaceFileOperations.restore(receipt) }
                }
                // Reopen only durable metadata: the live receipt is never
                // passed to the restore being exercised here.
                guard !fm.fileExists(atPath: target.path),
                      let reopened = try MacWorkspaceTrashRecord.entries(for: base, in: history).first,
                      reopened.id == receipt.id,
                      try MacWorkspaceTrashRecord.entries(for: original, in: history).isEmpty,
                      case .unavailable = reopened.availability(root: base.appendingPathComponent("Offline"), history: history, managed: nil)
                else { return fail() }
                try ops.createFolder(name)
                do { try reopened.restore(root: base, history: history, managed: nil); return fail() } catch {}
                guard try MacWorkspaceTrashRecord.entries(for: base, in: history).count == 1 else { return fail() }
                try ops.rename(ops.capture(name), to: "Collision kept")
                try reopened.restore(root: base, history: history, managed: nil)
                guard try MacWorkspaceTrashRecord.entries(for: base, in: history).isEmpty else { return fail() }

                // Simulate Finder moving or emptying only this test's items.
                for moveAway in [true, false] {
                    let leaf = "Floe file actions " + UUID().uuidString
                    let url = base.appendingPathComponent(leaf)
                    try Data("Fixture".utf8).write(to: url)
                    guard let moved = try ops.trash(ops.capture(leaf), recordingIn: history),
                          let remembered = try MacWorkspaceTrashRecord.entries(for: base, in: history).first else { return fail() }
                    let elsewhere = base.appendingPathComponent("Finder " + leaf)
                    if moveAway { try fm.moveItem(at: moved.trashed, to: elsewhere) }
                    else { try fm.removeItem(at: moved.trashed) }
                    do { try remembered.restore(root: base, history: history, managed: nil); return fail() }
                    catch MacWorkspaceTrashRecord.HistoryError.removed {}
                    guard !fm.fileExists(atPath: url.path), try MacWorkspaceTrashRecord.entries(for: base, in: history).isEmpty,
                          !moveAway || (try? Data(contentsOf: elsewhere)) == Data("Fixture".utf8) else { return fail() }
                }
                return try Data(contentsOf: target.appendingPathComponent("note.txt")) == Data("Original fixture".utf8)
                    && fm.fileExists(atPath: base.appendingPathComponent("Other").path)
                    && fm.fileExists(atPath: base.appendingPathComponent("Input").path)
                    && fm.fileExists(atPath: base.appendingPathComponent("Collision kept").path)
            } catch { return fail(error) }
        }.value
    }
}
#endif
