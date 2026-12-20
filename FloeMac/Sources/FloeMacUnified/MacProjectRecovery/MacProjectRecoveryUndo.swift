// SPDX-License-Identifier: MPL-2.0
//
// MacProjectRecoveryUndo — undo planning and re-verified commit engine.
//
// Three scopes share one planner:
//   * single-file "undo last edit" (`.latestForPath` / `.record`)
//   * item-by-item selection within a turn (`.records`)
//   * whole-turn rollback to each path's first pre-write state (`.turn`)
//
// Execution rules:
//   * Clean items (live content == recorded post-write content) commit without
//     further prompts; items already holding the target bytes are idempotent.
//   * Diverged items never overwrite silently: they stay in the plan as
//     `.conflict` until individually confirmed. On confirmation the exact
//     `(device, inode, ctime, sha256)` reviewed by the user is re-verified
//     under the pinned descriptor and `flock` before `RENAME_SWAP`.
//   * Symlinks, hard links, setuid/setgid files, rebound roots, open editors
//     and externally locked files are hard-blocked, never forced.

import Foundation
import Darwin
import FloeCore

public extension MacProjectRecoveryStore {

    // MARK: Planning

    func makeUndoPlan(
        _ request: MacUndoRequest,
        editorRegistry: MacWorkspaceEditorRegistry = .shared,
        isEditorOpen: (String) -> Bool = { _ in false }
    ) throws -> MacUndoPlan {
        lock.lock()
        defer { lock.unlock() }
        try verifyRootBinding()

        var untracked: [MacUntrackedActivity] = []
        let selected: [MacWorkspaceWriteRecord]
        switch request {
        case .record(let id):
            guard let record = try findRecord(id: id) else {
                throw MacRecoveryError.notFound("write record")
            }
            selected = [record]
        case .records(let ids, let runID, let conversationID):
            let wanted = Set(ids)
            let journal = try loadJournal(conversationID: conversationID, runID: runID)
            selected = (journal?.records ?? []).filter { wanted.contains($0.id) && !$0.isUndone }
        case .turn(let runID, let conversationID):
            let journal = try loadJournal(conversationID: conversationID, runID: runID)
            let all = journal?.records ?? []
            selected = all.filter { !$0.isUndone }
            for record in all where !record.isUndone && !record.isUndoable {
                untracked.append(MacUntrackedActivity(
                    id: record.id.uuidString, runID: runID, tool: record.tool,
                    reason: record.before.nonUndoableReason ?? .baselineNotCaptured))
            }
        case .latestForPath(let rawPath, let conversationID):
            let path = try MacRecoveryFS.standardizedRelativePath(rawPath)
            let journals = try loadJournals(conversationID: conversationID)
            let candidates = journals.flatMap(\.records).filter { $0.path == path && !$0.isUndone }
            if let latest = Self.chronological(candidates).last {
                selected = [latest]
            } else {
                selected = []
            }
        case .recentWorkspace(let limit):
            let journals = try loadJournals()
            let all = journals.flatMap(\.records).filter { !$0.isUndone }
            selected = Array(Self.chronological(all).suffix(max(1, limit)))
        }

        // Group by path in chronological order so multi-write paths coalesce
        // to (first.before -> last.after).
        var order: [String] = []
        var grouped: [String: [MacWorkspaceWriteRecord]] = [:]
        for record in Self.chronological(selected) {
            if grouped[record.path] == nil { order.append(record.path) }
            grouped[record.path, default: []].append(record)
        }

        var items: [MacUndoPlanItem] = []
        for path in order {
            let group = grouped[path] ?? []
            guard let first = group.first, let last = group.last else { continue }
            let itemID = Self.planItemID(path: path, recordIDs: group.map(\.id))
            let item = assessItem(
                id: itemID, path: path, records: group,
                expectedCurrent: last.after, target: first.before,
                editorRegistry: editorRegistry, isEditorOpen: isEditorOpen
            )
            items.append(item)
        }

        return MacUndoPlan(
            id: UUID(), workspaceID: workspaceID,
            runIDs: Array(Set(selected.map(\.runID))).sorted { $0.uuidString < $1.uuidString },
            items: items, untrackedActivities: untracked
        )
    }

    /// Convenience: most recent undoable write to a file (for the Files page
    /// context menu and the Activity inspector row button).
    func latestUndoableRecord(path: String, conversationID: UUID? = nil) throws -> MacWorkspaceWriteRecord? {
        let standardized = try MacRecoveryFS.standardizedRelativePath(path)
        let journals = try loadJournals(conversationID: conversationID)
        let candidates = journals.flatMap(\.records).filter {
            $0.path == standardized && !$0.isUndone && $0.isUndoable
        }
        return Self.chronological(candidates).last
    }

    private static func chronological(_ records: [MacWorkspaceWriteRecord]) -> [MacWorkspaceWriteRecord] {
        records.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            if $0.runID != $1.runID { return $0.runID.uuidString < $1.runID.uuidString }
            return $0.sequence < $1.sequence
        }
    }

    private static func planItemID(path: String, recordIDs: [UUID]) -> UUID {
        let seed = path + "\0" + recordIDs.map(\.uuidString).joined(separator: ",")
        let hex = FloeDigest.sha256Hex(Data(seed.utf8))
        let uuidHex = String(hex.prefix(32))
        let formatted = "\(uuidHex.prefix(8))-\(uuidHex.dropFirst(8).prefix(4))-\(uuidHex.dropFirst(12).prefix(4))-\(uuidHex.dropFirst(16).prefix(4))-\(uuidHex.dropFirst(20).prefix(12))"
        return UUID(uuidString: formatted) ?? UUID()
    }

    private func assessItem(
        id: UUID,
        path: String,
        records: [MacWorkspaceWriteRecord],
        expectedCurrent: MacRecoveryFileState,
        target: MacRecoveryFileState,
        editorRegistry: MacWorkspaceEditorRegistry,
        isEditorOpen: (String) -> Bool
    ) -> MacUndoPlanItem {
        let recordIDs = records.map(\.id)
        let tools = Array(NSOrderedSet(array: records.map(\.tool))) as? [String] ?? records.map(\.tool)
        func make(_ assessment: MacUndoAssessment) -> MacUndoPlanItem {
            MacUndoPlanItem(id: id, path: path, recordIDs: recordIDs, toolNames: tools,
                            latestSequence: records.last?.sequence ?? 0,
                            expectedCurrent: expectedCurrent, target: target, assessment: assessment)
        }

        guard !expectedCurrent.exists || expectedCurrent.isDirectory || expectedCurrent.sha256 != nil else {
            return make(.blocked(.baselineUnavailable(path)))
        }
        guard target.isRestorable else {
            return make(.blocked(.baselineUnavailable(path)))
        }
        if let reason = target.nonUndoableReason {
            return make(.blocked(.nonUndoable(reason.title)))
        }

        do {
            return try withWorkspaceTarget(relative: path) { pin in
                let physical = pin.parentPhysicalPath + "/" + pin.name
                if isEditorOpen(path) || editorRegistry.containsPhysicalPath(physical) {
                    return make(.blocked(.openEditor(path)))
                }
                let (current, currentBytes) = try inspectLeaf(pin, captureLimit: policy.maxSnapshotBytes * 2)
                if current.matchesContent(target) {
                    return make(.alreadyRestored)
                }
                if current.matchesContent(expectedCurrent) {
                    if current.isDirectory, expectedCurrent.isDirectory, !target.exists {
                        let dirFD = openat(pin.parentFD, pin.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        guard dirFD >= 0 else { return make(.blocked(.notFound(path))) }
                        let isEmpty = MacRecoveryFS.directoryEntries(dirFD).isEmpty
                        Darwin.close(dirFD)
                        if !isEmpty {
                            return make(.blocked(.nonUndoable(MacNonUndoableReason.directoryNotEmpty.title)))
                        }
                    }
                    return make(.ready)
                }
                let conflict = makeConflict(expected: expectedCurrent, target: target,
                                            current: current, currentBytes: currentBytes)
                return make(.conflict(conflict))
            }
        } catch let error as MacRecoveryError {
            return make(.blocked(error))
        } catch {
            return make(.blocked(.storeUnavailable(error.localizedDescription)))
        }
    }

    private func makeConflict(
        expected: MacRecoveryFileState,
        target: MacRecoveryFileState,
        current: MacRecoveryFileState,
        currentBytes: Data?
    ) -> MacUndoConflict {
        func text(of state: MacRecoveryFileState, bytes: Data? = nil) -> String? {
            guard state.exists, !state.isDirectory, state.isText else { return nil }
            if let bytes { return WorkspaceTextPolicy.decodeUTF8(bytes) }
            guard let blob = state.blobID, state.byteCount <= MacRecoveryTextDiff.maxReversalBytes,
                  let data = try? loadBlob(blob, expectedByteCount: state.byteCount) else { return nil }
            return WorkspaceTextPolicy.decodeUTF8(data)
        }
        return MacUndoConflict(
            expectedCurrent: expected,
            target: target,
            current: current,
            baseText: text(of: expected),
            targetText: text(of: target),
            currentText: text(of: current, bytes: currentBytes)
        )
    }

    // MARK: Execution

    func executeUndoPlan(
        _ plan: MacUndoPlan,
        confirmedConflictIDs: Set<UUID> = [],
        conflictResolutions: [UUID: String] = [:],
        editorRegistry: MacWorkspaceEditorRegistry = .shared,
        isEditorOpen: (String) -> Bool = { _ in false }
    ) throws -> MacUndoResult {
        lock.lock()
        defer { lock.unlock() }
        try verifyRootBinding()
        var outcomes: [MacUndoItemOutcome] = []
        for item in plan.items {
            switch item.assessment {
            case .blocked(let error):
                outcomes.append(.blocked(path: item.path, error: error))
                continue
            case .alreadyRestored:
                try markUndone(recordIDs: item.recordIDs, batchID: plan.id)
                outcomes.append(.alreadyRestored(path: item.path))
                continue
            case .conflict where !confirmedConflictIDs.contains(item.id):
                outcomes.append(.needsConfirmation(path: item.path))
                continue
            case .ready, .conflict:
                break
            }
            do {
                let outcome = try commitUndoItem(
                    item, plan: plan, confirmedConflictIDs: confirmedConflictIDs,
                    conflictResolutions: conflictResolutions,
                    editorRegistry: editorRegistry, isEditorOpen: isEditorOpen
                )
                try markUndone(recordIDs: item.recordIDs, batchID: plan.id)
                outcomes.append(outcome)
            } catch let error as MacRecoveryError {
                outcomes.append(.blocked(path: item.path, error: error))
            } catch {
                outcomes.append(.failed(path: item.path, message: error.localizedDescription))
            }
        }
        return MacUndoResult(outcomes: outcomes)
    }

    private func markUndone(recordIDs: [UUID], batchID: UUID) throws {
        let wanted = Set(recordIDs)
        guard !wanted.isEmpty else { return }
        try updateJournals { journal in
            for index in journal.records.indices where wanted.contains(journal.records[index].id) {
                if journal.records[index].undoneAt == nil {
                    journal.records[index].undoneAt = Date()
                    journal.records[index].undoneBy = batchID
                }
            }
        }
    }

    private func commitUndoItem(
        _ item: MacUndoPlanItem,
        plan: MacUndoPlan,
        confirmedConflictIDs: Set<UUID>,
        conflictResolutions: [UUID: String],
        editorRegistry: MacWorkspaceEditorRegistry,
        isEditorOpen: (String) -> Bool
    ) throws -> MacUndoItemOutcome {
        try withWorkspaceTarget(relative: item.path) { pin in
            let physical = pin.parentPhysicalPath + "/" + pin.name
            if isEditorOpen(item.path) || editorRegistry.containsPhysicalPath(physical) {
                throw MacRecoveryError.openEditor(item.path)
            }
            var info = stat()
            guard fstatat(pin.parentFD, pin.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT {
                    if !item.target.exists { return .alreadyRestored(path: item.path) }
                    if case .conflict(let conflict) = item.assessment,
                       confirmedConflictIDs.contains(item.id),
                       !conflict.current.exists,
                       !item.target.isDirectory {
                        let data: Data
                        if let resolved = conflictResolutions[item.id] {
                            data = Data(resolved.utf8)
                        } else {
                            guard let blob = item.target.blobID else { throw MacRecoveryError.baselineUnavailable(item.path) }
                            data = try loadBlob(blob, expectedByteCount: item.target.byteCount)
                        }
                        return try restoreBytes(data, conflict: conflict, item: item, pin: pin, currentFD: -1, currentInfo: nil)
                    }
                }
                throw MacRecoveryError.notFound(item.path)
            }
            let kind = info.st_mode & S_IFMT
            guard kind != S_IFLNK else { throw MacRecoveryError.symlinkOrLink(item.path) }
            if kind == S_IFDIR, item.expectedCurrent.isDirectory, !item.target.exists {
                let dirFD = openat(pin.parentFD, pin.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard dirFD >= 0 else { throw MacRecoveryError.notFound(item.path) }
                var openedDir = stat()
                let matchesDir = fstat(dirFD, &openedDir) == 0
                    && openedDir.st_dev == info.st_dev && openedDir.st_ino == info.st_ino
                    && MacRecoveryFS.directoryEntries(dirFD).isEmpty
                Darwin.close(dirFD)
                guard matchesDir else {
                    throw MacRecoveryError.nonUndoable(MacNonUndoableReason.directoryNotEmpty.title)
                }
                try removeCreatedDirectory(pin: pin, expected: info, displayPath: item.path)
                return .removedCreated(path: item.path, movedToTrash: false)
            }
            guard kind == S_IFREG else { throw MacRecoveryError.notRegularFile(item.path) }
            guard info.st_nlink == 1 else { throw MacRecoveryError.symlinkOrLink(item.path) }
            guard info.st_mode & (S_ISUID | S_ISGID) == 0 else { throw MacRecoveryError.symlinkOrLink(item.path) }

            let currentFD = openat(pin.parentFD, pin.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard currentFD >= 0 else { throw MacRecoveryError.locked(item.path) }
            defer { Darwin.close(currentFD) }
            guard flock(currentFD, LOCK_EX | LOCK_NB) == 0 else { throw MacRecoveryError.locked(item.path) }
            defer { flock(currentFD, LOCK_UN) }

            var opened = stat()
            guard fstat(currentFD, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
                throw MacRecoveryError.revisionChanged(item.path)
            }
            let currentBytes = try MacRecoveryFS.readAll(currentFD, limit: policy.maxSnapshotBytes * 2)
            let current = MacRecoveryFileState(
                exists: true, byteCount: currentBytes.count, sha256: FloeDigest.sha256Hex(currentBytes),
                identity: MacRecoveryFileIdentity(opened),
                isText: WorkspaceTextPolicy.decodeUTF8(currentBytes) != nil && !currentBytes.contains(0)
            )
            if current.matchesContent(item.target) {
                return .alreadyRestored(path: item.path)
            }

            var overrideBytes: Data?
            switch item.assessment {
            case .ready:
                guard current.matchesContent(item.expectedCurrent) else {
                    throw MacRecoveryError.revisionChanged(item.path)
                }
            case .conflict(let conflict):
                guard confirmedConflictIDs.contains(item.id) else {
                    throw MacRecoveryError.revisionChanged(item.path)
                }
                let sameRevision = current.matchesContent(conflict.current)
                    && current.identity?.device == conflict.current.identity?.device
                    && current.identity?.inode == conflict.current.identity?.inode
                    && current.identity?.changedSeconds == conflict.current.identity?.changedSeconds
                    && current.identity?.changedNanoseconds == conflict.current.identity?.changedNanoseconds
                guard sameRevision else { throw MacRecoveryError.revisionChanged(item.path) }
                if let resolved = conflictResolutions[item.id] {
                    overrideBytes = Data(resolved.utf8)
                }
            case .alreadyRestored:
                return .alreadyRestored(path: item.path)
            case .blocked(let error):
                throw error
            }

            if !item.target.exists {
                guard item.expectedCurrent.exists, !item.expectedCurrent.isDirectory else {
                    throw MacRecoveryError.invalidArguments("invalid creation undo target")
                }
                let reviewed = expectedRemovalState(for: item, current: current)
                let trashed = try removeCreatedFile(pin: pin, expected: opened, reviewed: reviewed, displayPath: item.path)
                return .removedCreated(path: item.path, movedToTrash: trashed)
            }
            if item.target.isDirectory {
                throw MacRecoveryError.notRegularFile(item.path)
            }
            let targetData: Data
            if let overrideBytes {
                targetData = overrideBytes
            } else {
                guard let blob = item.target.blobID else { throw MacRecoveryError.baselineUnavailable(item.path) }
                targetData = try loadBlob(blob, expectedByteCount: item.target.byteCount)
            }
            return try restoreBytes(targetData, conflict: nil, item: item, pin: pin,
                                    currentFD: currentFD, currentInfo: opened, currentBytes: currentBytes)
        }
    }

    private func restoreBytes(
        _ targetData: Data,
        conflict: MacUndoConflict?,
        item: MacUndoPlanItem,
        pin: MacRecoveryPin,
        currentFD: Int32,
        currentInfo: stat?,
        currentBytes: Data? = nil
    ) throws -> MacUndoItemOutcome {
        let tempName = ".floe-restore-\(UUID().uuidString)"
        let stagedFD = openat(pin.parentFD, tempName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard stagedFD >= 0 else { throw MacRecoveryError.storeUnavailable("restore staging failed") }
        var stagedInfo = stat()
        guard fstat(stagedFD, &stagedInfo) == 0 else {
            Darwin.close(stagedFD); unlinkat(pin.parentFD, tempName, 0)
            throw MacRecoveryError.storeUnavailable("restore staging inspection failed")
        }
        defer {
            if MacRecoveryFS.matches(stagedInfo, named: tempName, in: pin.parentFD) {
                unlinkat(pin.parentFD, tempName, 0)
            }
            Darwin.close(stagedFD)
        }

        if currentFD >= 0 {
            guard fcopyfile(currentFD, stagedFD, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
                throw MacRecoveryError.storeUnavailable("metadata copy failed")
            }
        }
        if let permissions = item.target.identity?.permissions {
            guard fchmod(stagedFD, mode_t(permissions & 0o777)) == 0 else {
                throw MacRecoveryError.storeUnavailable("permissions restore failed")
            }
        }
        try MacRecoveryFS.writeAll(stagedFD, data: targetData)
        guard fsync(stagedFD) == 0,
              try MacRecoveryFS.readAll(stagedFD, limit: max(targetData.count, 1)) == targetData else {
            throw MacRecoveryError.storeUnavailable("staged restore verification failed")
        }

        if let currentInfo {
            var heldParent = stat(), namedParent = stat()
            guard fstat(pin.parentFD, &heldParent) == 0,
                  stat(pin.parentPhysicalPath, &namedParent) == 0,
                  heldParent.st_dev == namedParent.st_dev, heldParent.st_ino == namedParent.st_ino,
                  MacRecoveryFS.matches(currentInfo, named: pin.name, in: pin.parentFD),
                  MacRecoveryFS.matches(stagedInfo, named: tempName, in: pin.parentFD) else {
                throw MacRecoveryError.revisionChanged(item.path)
            }
            if let currentBytes {
                guard try MacRecoveryFS.readAll(currentFD, limit: policy.maxSnapshotBytes * 2) == currentBytes else {
                    throw MacRecoveryError.revisionChanged(item.path)
                }
            }
            guard renameatx_np(pin.parentFD, tempName, pin.parentFD, pin.name, UInt32(RENAME_SWAP)) == 0 else {
                if errno == ENOTSUP || errno == EOPNOTSUPP { throw MacRecoveryError.unsupportedFileSystem(item.path) }
                throw MacRecoveryError.storeUnavailable("exchange failed: errno \(errno)")
            }
            var displaced = stat()
            let foundDisplaced = fstatat(pin.parentFD, tempName, &displaced, AT_SYMLINK_NOFOLLOW) == 0
            guard MacRecoveryFS.matches(stagedInfo, named: pin.name, in: pin.parentFD),
                  MacRecoveryFS.matches(currentInfo, named: tempName, in: pin.parentFD),
                  currentBytes == nil || (try? MacRecoveryFS.readAll(currentFD, limit: policy.maxSnapshotBytes * 2)) == currentBytes else {
                if foundDisplaced,
                   MacRecoveryFS.matches(stagedInfo, named: pin.name, in: pin.parentFD),
                   MacRecoveryFS.matches(displaced, named: tempName, in: pin.parentFD),
                   renameatx_np(pin.parentFD, tempName, pin.parentFD, pin.name, UInt32(RENAME_SWAP)) == 0 {
                    throw MacRecoveryError.revisionChanged(item.path)
                }
                throw MacRecoveryError.storeUnavailable("restore exchange could not be confirmed")
            }
            guard fsync(pin.parentFD) == 0 else {
                throw MacRecoveryError.storeUnavailable("restore directory fsync failed")
            }
            if MacRecoveryFS.matches(currentInfo, named: tempName, in: pin.parentFD) {
                unlinkat(pin.parentFD, tempName, 0)
            }
        } else {
            // Recreating a file that was deleted externally after confirmation.
            try MacRecoveryFS.publishExclusive(parentFD: pin.parentFD, stagedName: tempName, targetName: pin.name)
            guard fsync(pin.parentFD) == 0 else {
                throw MacRecoveryError.storeUnavailable("restore directory fsync failed")
            }
        }
        return .restored(path: item.path)
    }

    /// Removes a directory created by the undone write without ever calling
    /// `unlinkat` on the workspace name directly: atomically move to an
    /// exclusive sibling name, re-verify `(dev, ino)` and emptiness, then
    /// remove with `AT_REMOVEDIR`; on any race or non-empty directory, move
    /// the directory back to its original name (never deleting user files).
    private func removeCreatedDirectory(pin: MacRecoveryPin, expected: stat, displayPath: String) throws {
        let stage = ".floe-undo-stage-\(UUID().uuidString)"
        guard renameatx_np(pin.parentFD, pin.name, pin.parentFD, stage, UInt32(RENAME_EXCL)) == 0 else {
            if errno == ENOTSUP || errno == EOPNOTSUPP { throw MacRecoveryError.unsupportedFileSystem(displayPath) }
            throw MacRecoveryError.revisionChanged(displayPath)
        }
        func handBack() {
            _ = renameatx_np(pin.parentFD, stage, pin.parentFD, pin.name, UInt32(RENAME_EXCL))
        }
        let dirFD = openat(pin.parentFD, stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            handBack()
            throw MacRecoveryError.revisionChanged(displayPath)
        }
        var opened = stat()
        let verified = fstat(dirFD, &opened) == 0
            && opened.st_dev == expected.st_dev && opened.st_ino == expected.st_ino
            && MacRecoveryFS.directoryEntries(dirFD).isEmpty
        Darwin.close(dirFD)
        guard verified, MacRecoveryFS.matches(opened, named: stage, in: pin.parentFD, type: S_IFDIR) else {
            handBack()
            throw MacRecoveryError.nonUndoable(MacNonUndoableReason.directoryNotEmpty.title)
        }
        guard unlinkat(pin.parentFD, stage, AT_REMOVEDIR) == 0, fsync(pin.parentFD) == 0 else {
            handBack()
            throw MacRecoveryError.nonUndoable(MacNonUndoableReason.directoryNotEmpty.title)
        }
    }

    private func expectedRemovalState(for item: MacUndoPlanItem, current: MacRecoveryFileState) -> MacRecoveryFileState {
        if case .conflict(let conflict) = item.assessment { return conflict.current }
        return item.expectedCurrent
    }

    /// Undoing a file creation NEVER unlinks the workspace name in place.
    /// Instead the entry is first atomically moved (`RENAME_EXCL`) to a
    /// unique sibling staging name inside the same pinned directory. Only
    /// after that staging name is re-opened and verified against BOTH the
    /// reviewed `(device, inode, ctime, sha256)` AND a fresh read of its bytes
    /// is it handed to the system Trash (or quarantined in the store). If an
    /// external writer swapped the name in the race window, the moved entry
    /// is returned to its original name (or kept at a recoverable sibling
    /// name if the original was reclaimed) and the undo fails closed.
    private func removeCreatedFile(
        pin: MacRecoveryPin,
        expected: stat,
        reviewed: MacRecoveryFileState,
        displayPath: String
    ) throws -> Bool {
        let stage = ".floe-undo-stage-\(UUID().uuidString)"
        guard renameatx_np(pin.parentFD, pin.name, pin.parentFD, stage, UInt32(RENAME_EXCL)) == 0 else {
            if errno == ENOTSUP || errno == EOPNOTSUPP { throw MacRecoveryError.unsupportedFileSystem(displayPath) }
            throw MacRecoveryError.revisionChanged(displayPath)
        }
        var stageInfo = stat()
        let stagedNamed = fstatat(pin.parentFD, stage, &stageInfo, AT_SYMLINK_NOFOLLOW) == 0
        let sameInode = stagedNamed
            && stageInfo.st_dev == expected.st_dev && stageInfo.st_ino == expected.st_ino
            && stageInfo.st_nlink == 1 && (stageInfo.st_mode & S_IFMT) == S_IFREG

        func handBack() {
            // Restore only into a vacant original name; if a third party
            // already claimed it, leave `stage` intact as a recoverable copy.
            _ = renameatx_np(pin.parentFD, stage, pin.parentFD, pin.name, UInt32(RENAME_EXCL))
        }

        // Note: rename(2) advances the inode's ctime on APFS, so the
        // post-move check compares (dev, ino, size, mtime) and then re-hashes
        // the staged bytes against the reviewed digest. Pre-rename ctime was
        // already verified in commitUndoItem.
        guard sameInode,
              stageInfo.st_size == expected.st_size,
              stageInfo.st_mtimespec.tv_sec == expected.st_mtimespec.tv_sec,
              stageInfo.st_mtimespec.tv_nsec == expected.st_mtimespec.tv_nsec else {
            handBack()
            throw MacRecoveryError.revisionChanged(displayPath)
        }

        let fd = openat(pin.parentFD, stage, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            handBack()
            throw MacRecoveryError.locked(displayPath)
        }
        defer { Darwin.close(fd) }
        var opened = stat()
        let bytes: Data
        do {
            guard fstat(fd, &opened) == 0, opened.st_dev == expected.st_dev, opened.st_ino == expected.st_ino,
                  MacRecoveryFS.matches(opened, named: stage, in: pin.parentFD) else {
                throw MacRecoveryError.revisionChanged(displayPath)
            }
            bytes = try MacRecoveryFS.readAll(fd, limit: policy.maxSnapshotBytes * 2)
        } catch {
            handBack()
            throw error
        }
        guard bytes.count == reviewed.byteCount, FloeDigest.sha256Hex(bytes) == reviewed.sha256,
              MacRecoveryFS.matches(opened, named: stage, in: pin.parentFD) else {
            handBack()
            throw MacRecoveryError.revisionChanged(displayPath)
        }

        let stageURL = URL(fileURLWithPath: pin.parentPhysicalPath + "/" + stage)
        if let reference = (stageURL as NSURL).fileReferenceURL() {
            let referencePath = reference.path
            var referenceInfo = stat()
            let referenceMatches = lstat(referencePath, &referenceInfo) == 0
                && referenceInfo.st_dev == expected.st_dev && referenceInfo.st_ino == expected.st_ino
            if referenceMatches {
                var resulting: NSURL?
                if (try? FileManager.default.trashItem(at: reference, resultingItemURL: &resulting)) != nil {
                    return true
                }
            }
        }
        // Trash unavailable: quarantine exact verified bytes inside the store,
        // then unlink ONLY the verified staging name — never `pin.name`.
        let quarantine = ".floe-undo-trash-\(UUID().uuidString)"
        try withSubdirectory(["trash"], create: true) { trashFD in
            try MacRecoveryFS.atomicWritePrivate(bytes, directoryFD: trashFD, name: quarantine)
        }
        guard MacRecoveryFS.matches(opened, named: stage, in: pin.parentFD) else {
            throw MacRecoveryError.revisionChanged(displayPath)
        }
        guard unlinkat(pin.parentFD, stage, 0) == 0, fsync(pin.parentFD) == 0 else {
            throw MacRecoveryError.storeUnavailable("could not remove staged created file")
        }
        return false
    }

    private func findRecord(id: UUID) throws -> MacWorkspaceWriteRecord? {
        for journal in try loadJournals() {
            if let record = journal.records.first(where: { $0.id == id }) { return record }
        }
        return nil
    }
}
