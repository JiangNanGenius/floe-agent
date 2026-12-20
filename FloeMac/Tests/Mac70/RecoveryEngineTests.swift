import Foundation
import Darwin
import FloeMacBridgeProtocol

@main
@MainActor
struct RecoveryEngineTests {
    static var passed = 0
    static var failures: [String] = []

    static func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        if condition() {
            passed += 1
            print("PASS \(label)")
        } else {
            failures.append(label)
            print("FAIL \(label)")
        }
    }

    static func makeDir(_ base: URL, _ name: String) throws -> URL {
        let url = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func writeFile(_ root: URL, _ relative: String, _ text: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    static func readFile(_ root: URL, _ relative: String) -> String? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(relative)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func applyWrite(
        _ store: MacProjectRecoveryStore,
        root: URL,
        path: String,
        newText: String,
        context: MacWorkspaceWriteContext
    ) throws -> MacWorkspaceWriteRecord? {
        let url = root.appendingPathComponent(path)
        var exists = false
        var beforeData: Data?
        var beforeID: MacRecoveryFileIdentity?
        var links: UInt16 = 1
        if let data = try? Data(contentsOf: url) {
            exists = true
            beforeData = data
            var info = stat()
            if lstat(url.path, &info) == 0 {
                beforeID = MacRecoveryFileIdentity(info)
                links = UInt16(info.st_nlink)
            }
        }
        let prepared = try store.prepareWrite(
            context: context, beforeBytes: beforeData, beforeIdentity: beforeID,
            beforeExists: exists, beforeLinkCount: links
        )
        let newData = Data(newText.utf8)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try newData.write(to: url, options: .atomic)
        var afterStat = stat()
        lstat(url.path, &afterStat)
        return try prepared.commit(afterBytes: newData, afterIdentity: MacRecoveryFileIdentity(afterStat))
    }

    static func ctx(_ ws: UUID, _ conv: UUID, _ run: UUID, _ path: String, _ op: MacRecoveryOperation = .write) -> MacWorkspaceWriteContext {
        MacWorkspaceWriteContext(workspaceID: ws, conversationID: conv, runID: run,
                                 callID: UUID().uuidString, tool: "workspace.writeFile", operation: op, path: path)
    }

    static func main() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("floe-recovery-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = try makeDir(base, "root-guards")
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: workspace)
        check((try? MacProjectRecoveryStore(rootURL: workspace, workspaceID: UUID(), storeRoot: alias)) == nil, "reject store symlink")
        check((try? MacProjectRecoveryStore(rootURL: workspace, workspaceID: UUID(), storeRoot: workspace.appendingPathComponent("nested"))) == nil, "reject store inside project")
        check((try? MacRecoveryFS.standardizedRelativePath("a/../b")) == nil, "reject parent traversal")
        check((try? MacRecoveryFS.standardizedRelativePath("file ")) == nil, "do not trim a filename")
        try testDiffAndReverse()
        try testSingleFileAndRepeatedWrites(base)
        try testTwoFilesUndoRestAndConflictReverify(base)
        try testOverwriteRebindingSymlinkEditorAndLock(base)
        try testCreationUndoTOCTOU(base)
        try testProjectVersions(base)
        try testUncapturedBaselineAndUntracked(base)
        try testItemSelectionDirectoryAndBlobIntegrity(base)

        print("SUMMARY passed=\(passed) failed=\(failures.count)")
        if !failures.isEmpty {
            for failure in failures { print("FAILED: \(failure)") }
            exit(1)
        }
    }

    static func testDiffAndReverse() throws {
        let original = "\u{FEFF}line1\r\nline2\r\nline3"
        let modified = "\u{FEFF}line1\r\nline2 edited\r\nline3\r\nline4\n"
        guard let diff = MacRecoveryTextDiff.unifiedDiff(before: original, after: modified, path: "a.txt") else {
            check(false, "diff generates for CRLF+BOM")
            return
        }
        let applied = try WorkspaceTextMutationContract.apply(
            hunks: WorkspaceTextMutationContract.parseUnifiedDiff(diff), to: original).text
        // WorkspaceTextMutationContract applies the file's prevailing ending
        // (CRLF) to added lines, including the appended EOF line.
        let expectedApplied = "\u{FEFF}line1\r\nline2 edited\r\nline3\r\nline4\r\n"
        check(Data(applied.utf8) == Data(expectedApplied.utf8), "diff forward apply preserves BOM/CRLF via shared contract")
        let reversed = try MacRecoveryTextDiff.applyReverse(patch: diff, to: applied)
        if Data(reversed.utf8) != Data(original.utf8) {
            let parsed = try WorkspaceTextMutationContract.parseUnifiedDiff(diff)
            print("DIAG parsed=\(parsed)")
            print("DIAG revHunks=\(MacRecoveryTextDiff.reversedHunks(parsed))")
            print("DIAG reversed=\(reversed.debugDescription) original=\(original.debugDescription)")
        }
        check(Data(reversed.utf8) == Data(original.utf8), "reverse patch restores exact original bytes")

        let lfOriginal = "alpha\nbeta\ngamma\n"
        let lfModified = "alpha\nbeta changed\ngamma\ndelta\n"
        let lfDiff = MacRecoveryTextDiff.unifiedDiff(before: lfOriginal, after: lfModified, path: "lf.txt")!
        let lfApplied = try WorkspaceTextMutationContract.apply(
            hunks: WorkspaceTextMutationContract.parseUnifiedDiff(lfDiff), to: lfOriginal).text
        check(lfApplied == lfModified, "LF diff forward apply is byte-exact")
        let lfReversed = try MacRecoveryTextDiff.applyReverse(patch: lfDiff, to: lfApplied)
        check(lfReversed == lfOriginal, "LF reverse patch is byte-exact")

        let fromEmpty = MacRecoveryTextDiff.unifiedDiff(before: "", after: "hello\n", path: "e.txt")!
        let emptyApplied = try WorkspaceTextMutationContract.apply(
            hunks: WorkspaceTextMutationContract.parseUnifiedDiff(fromEmpty), to: "").text
        check(emptyApplied == "hello\n", "diff from empty file uses 0,0 coordinates")
        let backToEmpty = try MacRecoveryTextDiff.applyReverse(patch: fromEmpty, to: emptyApplied)
        check(backToEmpty.isEmpty, "reverse patch returns to empty file")
    }

    static func testSingleFileAndRepeatedWrites(_ base: URL) throws {
        let root = try makeDir(base, "single-root")
        let storeDir = try makeDir(base, "single-store")
        let ws = UUID(), conv = UUID(), run = UUID()
        let store = try MacProjectRecoveryStore(rootURL: root, workspaceID: ws, storeRoot: storeDir)

        try writeFile(root, "a.txt", "v0\n")
        _ = try applyWrite(store, root: root, path: "a.txt", newText: "v1\n", context: ctx(ws, conv, run, "a.txt"))
        _ = try applyWrite(store, root: root, path: "a.txt", newText: "v2\n", context: ctx(ws, conv, run, "a.txt"))
        check(readFile(root, "a.txt") == "v2\n", "repeated writes commit v2")

        let plan1 = try store.makeUndoPlan(.latestForPath("a.txt", conversationID: conv))
        if !(plan1.items.count == 1 && plan1.items[0].assessment == .ready) {
            print("DIAG plan1=\(plan1)")
            let dump = try store.loadJournals(conversationID: conv)
            print("DIAG journals=\(dump)")
        }
        check(plan1.items.count == 1 && plan1.items[0].assessment == .ready, "undo last write plans ready")
        let res1 = try store.executeUndoPlan(plan1)
        check(res1.restoredCount == 1 && readFile(root, "a.txt") == "v1\n", "undo last write restores v1")

        let plan2 = try store.makeUndoPlan(.latestForPath("a.txt", conversationID: conv))
        _ = try store.executeUndoPlan(plan2)
        check(readFile(root, "a.txt") == "v0\n", "second undo restores v0")
        let emptyPlan = try store.makeUndoPlan(.latestForPath("a.txt", conversationID: conv))
        check(emptyPlan.items.isEmpty, "no remaining undoable writes after undoing all")

        // Repeated write returning to the original content is idempotent.
        let r1 = try applyWrite(store, root: root, path: "a.txt", newText: "v1\n", context: ctx(ws, conv, run, "a.txt"))!
        _ = try applyWrite(store, root: root, path: "a.txt", newText: "v0\n", context: ctx(ws, conv, run, "a.txt"))
        let idemPlan = try store.makeUndoPlan(.record(r1.id))
        check(idemPlan.items[0].assessment == .alreadyRestored, "write already reverted is alreadyRestored")
        let idemRes = try store.executeUndoPlan(idemPlan)
        check(idemRes.restoredCount == 0 && readFile(root, "a.txt") == "v0\n", "alreadyRestored leaves bytes intact")
    }

    static func testTwoFilesUndoRestAndConflictReverify(_ base: URL) throws {
        let root = try makeDir(base, "two-root")
        let storeDir = try makeDir(base, "two-store")
        let ws = UUID(), conv = UUID(), run = UUID()
        let store = try MacProjectRecoveryStore(rootURL: root, workspaceID: ws, storeRoot: storeDir)

        try writeFile(root, "a.txt", "a0\n")
        try writeFile(root, "b.txt", "b0\n")
        _ = try applyWrite(store, root: root, path: "a.txt", newText: "a1\n", context: ctx(ws, conv, run, "a.txt"))
        _ = try applyWrite(store, root: root, path: "b.txt", newText: "b1\n", context: ctx(ws, conv, run, "b.txt"))
        _ = try applyWrite(store, root: root, path: "sub/c.txt", newText: "c1\n",
                           context: ctx(ws, conv, run, "sub/c.txt", .create))

        // External edit to b.txt after the turn.
        try writeFile(root, "b.txt", "b_external\n")
        let plan = try store.makeUndoPlan(.turn(runID: run, conversationID: conv))
        check(plan.items.count == 3, "turn plan covers all 3 paths")
        check(plan.readyItems.count == 2 && plan.conflictItems.count == 1, "clean a/c ready, diverged b conflict")

        let res = try store.executeUndoPlan(plan)
        check(res.restoredCount == 2 && res.pendingConfirmationCount == 1, "undo rest auto-applies, keeps conflict")
        check(readFile(root, "a.txt") == "a0\n", "clean file a restored to pre-turn")
        check(readFile(root, "sub/c.txt") == nil, "created file c removed by creation undo")
        check(readFile(root, "b.txt") == "b_external\n", "conflicted b untouched without confirmation")

        // Modify b again AFTER the plan was built; confirming the stale plan must fail re-verification.
        try writeFile(root, "b.txt", "b_external_2\n")
        let staleConfirm = try store.executeUndoPlan(plan, confirmedConflictIDs: [plan.conflictItems[0].id])
        check(staleConfirm.unresolvedCount == 1 && readFile(root, "b.txt") == "b_external_2\n",
              "stale conflict confirmation rejected on re-verification")

        // Fresh plan -> per-item 3-way merge resolution -> re-verified commit.
        let fresh = try store.makeUndoPlan(.turn(runID: run, conversationID: conv))
        let bItem = fresh.conflictItems[0]
        guard case .conflict(let conflict) = bItem.assessment else {
            check(false, "b still conflicted")
            return
        }
        check(conflict.baseText == "b1\n" && conflict.targetText == "b0\n" && conflict.currentText == "b_external_2\n",
              "conflict carries base/target/current texts")
        let merge = MacRecoveryMergePlan(base: conflict.baseText, target: conflict.targetText!, current: conflict.currentText!)
        check(merge.conflicts.count == 1, "overlapping edit produces one conflict block")
        let resolved = merge.resolved([0: .current])!
        let confirmed = try store.executeUndoPlan(
            fresh, confirmedConflictIDs: [bItem.id], conflictResolutions: [bItem.id: resolved])
        check(confirmed.restoredCount == 1 && readFile(root, "b.txt") == resolved,
              "confirmed per-item merge commits after re-verification")
        let post = try store.makeUndoPlan(.turn(runID: run, conversationID: conv))
        check(post.items.isEmpty, "turn fully settled after conflict resolution")
    }

    static func testOverwriteRebindingSymlinkEditorAndLock(_ base: URL) throws {
        let parent = try makeDir(base, "guard-parent")
        let root = try makeDir(parent, "project")
        let storeDir = try makeDir(base, "guard-store")
        let ws = UUID(), conv = UUID(), run = UUID()
        let store = try MacProjectRecoveryStore(rootURL: root, workspaceID: ws, storeRoot: storeDir)

        // Overwrite prevention: external user edit is never clobbered.
        try writeFile(root, "x.txt", "x0\n")
        _ = try applyWrite(store, root: root, path: "x.txt", newText: "x1\n", context: ctx(ws, conv, run, "x.txt"))
        try writeFile(root, "x.txt", "user_edit\n")
        let plan = try store.makeUndoPlan(.latestForPath("x.txt", conversationID: conv))
        _ = try store.executeUndoPlan(plan)
        check(readFile(root, "x.txt") == "user_edit\n", "overwrite prevention keeps user edit")

        // Traversal & secret paths rejected before filesystem access.
        for bad in ["../escape.txt", "/abs.txt", ".env", ".ssh/id_ed25519", "sub/../x.txt"] {
            var rejected = false
            do {
                _ = try store.prepareWrite(context: ctx(ws, conv, run, bad), beforeBytes: nil,
                                           beforeIdentity: nil, beforeExists: false)
            } catch { rejected = true }
            check(rejected, "path rejected: \(bad)")
        }

        // Symlink replacement blocked.
        let outside = try makeDir(base, "outside")
        try writeFile(outside, "secret_target.txt", "outside\n")
        try FileManager.default.removeItem(at: root.appendingPathComponent("x.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("x.txt"),
                                                   withDestinationURL: outside.appendingPathComponent("secret_target.txt"))
        let symPlan = try store.makeUndoPlan(.latestForPath("x.txt", conversationID: conv))
        if case .blocked(.symlinkOrLink) = symPlan.items[0].assessment {
            check(true, "symlink target blocked")
        } else {
            check(false, "symlink target blocked")
        }
        check(readFile(outside, "secret_target.txt") == "outside\n", "outside file untouched")

        // Hard link blocked.
        try FileManager.default.removeItem(at: root.appendingPathComponent("x.txt"))
        try writeFile(root, "hard.txt", "h0\n")
        try FileManager.default.linkItem(at: root.appendingPathComponent("hard.txt"),
                                         to: root.appendingPathComponent("hard_link.txt"))
        _ = try applyWrite(store, root: root, path: "hard.txt", newText: "h1\n", context: ctx(ws, conv, run, "hard.txt"))
        let hardPlan = try store.makeUndoPlan(.latestForPath("hard.txt", conversationID: conv))
        if case .blocked = hardPlan.items[0].assessment {
            check(true, "hard-linked file blocked")
        } else {
            check(false, "hard-linked file blocked")
        }

        // Active editor & flock blocked.
        try writeFile(root, "locked.txt", "l0\n")
        _ = try applyWrite(store, root: root, path: "locked.txt", newText: "l1\n", context: ctx(ws, conv, run, "locked.txt"))
        let editorURL = root.appendingPathComponent("locked.txt")
        MacWorkspaceEditorRegistry.shared.didOpen(editorURL)
        let editorPlan = try store.makeUndoPlan(.latestForPath("locked.txt", conversationID: conv))
        MacWorkspaceEditorRegistry.shared.didClose(editorURL)
        if case .blocked(.openEditor) = editorPlan.items[0].assessment {
            check(true, "open editor blocks undo")
        } else {
            check(false, "open editor blocks undo")
        }

        let fd = open(editorURL.path, O_RDONLY)
        flock(fd, LOCK_EX)
        let lockPlan = try store.makeUndoPlan(.latestForPath("locked.txt", conversationID: conv))
        if case .blocked(.openEditor) = lockPlan.items[0].assessment {
            // Note: editor closed above, so this should be .locked
            check(false, "expected locked not openEditor")
        } else if case .blocked(.locked) = lockPlan.items[0].assessment {
            check(true, "flock blocks undo")
        } else {
            check(false, "flock blocks undo")
        }
        flock(fd, LOCK_UN)
        close(fd)

        // Workspace root rebinding: replace root directory at the same path.
        let movedAside = parent.appendingPathComponent("project-old")
        try FileManager.default.moveItem(at: root, to: movedAside)
        _ = try makeDir(parent, "project")
        try writeFile(root, "x.txt", "new_tree\n")
        var rebindRejected = false
        do {
            _ = try MacProjectRecoveryStore(rootURL: root, workspaceID: ws, storeRoot: storeDir)
        } catch MacRecoveryError.workspaceRebound {
            rebindRejected = true
        } catch {}
        check(rebindRejected, "rebound workspace root rejected at store open")
        var planRejected = false
        do {
            _ = try store.makeUndoPlan(.latestForPath("x.txt", conversationID: conv))
        } catch MacRecoveryError.workspaceRebound {
            planRejected = true
        } catch {}
        check(planRejected && readFile(root, "x.txt") == "new_tree\n", "existing store refuses rebound root")
    }

    static func testCreationUndoTOCTOU(_ base: URL) throws {
        let root = try makeDir(base, "toctou-root")
        let storeDir = try makeDir(base, "toctou-store")
        let ws = UUID(), conv = UUID(), run = UUID()
        let store = try MacProjectRecoveryStore(rootURL: root, workspaceID: ws, storeRoot: storeDir)

        // 1) Normal creation undo moves to Trash/quarantine and removes the file.
        _ = try applyWrite(store, root: root, path: "new.txt", newText: "agent\n", context: ctx(ws, conv, run, "new.txt", .create))
        let normal = try store.makeUndoPlan(.latestForPath("new.txt", conversationID: conv))
        let normalRes = try store.executeUndoPlan(normal)
        check(normalRes.restoredCount == 1 && readFile(root, "new.txt") == nil, "creation undo removes verified file")

        // 2) Path replaced by another inode after planning: must NOT delete the replacement.
        let created = try applyWrite(store, root: root, path: "swap.txt", newText: "agent\n", context: ctx(ws, conv, run, "swap.txt", .create))!
        let plan = try store.makeUndoPlan(.record(created.id))
        check(plan.items[0].assessment == .ready, "creation plan ready")
        try FileManager.default.removeItem(at: root.appendingPathComponent("swap.txt"))
        try writeFile(root, "swap.txt", "external_replacement\n")
        let res = try store.executeUndoPlan(plan)
        check(res.unresolvedCount == 1 && readFile(root, "swap.txt") == "external_replacement\n",
              "TOCTOU replacement inode never deleted")

        // 3) Same inode modified in place after planning: must NOT delete user edit.
        try FileManager.default.removeItem(at: root.appendingPathComponent("swap.txt"))
        let created2 = try applyWrite(store, root: root, path: "inplace.txt", newText: "agent\n", context: ctx(ws, conv, run, "inplace.txt", .create))!
        let plan2 = try store.makeUndoPlan(.record(created2.id))
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("inplace.txt"))
        try handle.write(contentsOf: Data("user_edit\n".utf8))
        try handle.close()
        let res2 = try store.executeUndoPlan(plan2)
        check(res2.unresolvedCount == 1 && readFile(root, "inplace.txt") == "user_edit\n",
              "TOCTOU in-place user edit never deleted")
    }

    static func testProjectVersions(_ base: URL) throws {
        let root = try makeDir(base, "ver-root")
        let storeDir = try makeDir(base, "ver-store")
        let ws = UUID()
        var policy = MacProjectRecoveryPolicy.default
        policy.maxVersionFileBytes = 1024
        let store = try MacProjectRecoveryStore(rootURL: root, workspaceID: ws, storeRoot: storeDir, policy: policy)

        try writeFile(root, "src/main.swift", "print(\"hello\")\n")
        try writeFile(root, "README.md", "# Title\n")
        try writeFile(root, ".env", "TOKEN=secret\n")
        try writeFile(root, "id_ed25519", "PRIVATE KEY\n")
        try writeFile(root, ".git/config", "[core]\n")
        try writeFile(root, "node_modules/pkg/index.js", "module.exports = {}\n")
        try writeFile(root, "big.bin", String(repeating: "x", count: 2048))
        try writeFile(root, "hard.txt", "hard\n")
        try FileManager.default.linkItem(at: root.appendingPathComponent("hard.txt"),
                                         to: root.appendingPathComponent("hard2.txt"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path,
                                                   withDestinationPath: "/etc/passwd")

        let estimate = try store.estimateVersion()
        check(estimate.fileCount == 2, "version estimate counts 2 admissible files")
        let reasons = Dictionary(uniqueKeysWithValues: estimate.omissions.map { ($0.path, $0.reason) })
        if case .sensitive = reasons[".env"] { check(true, ".env omitted as sensitive") } else { check(false, ".env omitted as sensitive") }
        if case .sensitive = reasons["id_ed25519"] { check(true, "private key omitted as sensitive") } else { check(false, "private key omitted") }
        if case .excludedDirectory = reasons[".git"] { check(true, ".git omitted") } else { check(false, ".git omitted") }
        if case .excludedDirectory = reasons["node_modules"] { check(true, "node_modules omitted") } else { check(false, "node_modules omitted") }
        if case .symlink = reasons["link"] { check(true, "symlink omitted") } else { check(false, "symlink omitted") }
        if case .tooLarge = reasons["big.bin"] { check(true, "oversized file omitted") } else { check(false, "oversized omitted") }
        if case .hardLinked = reasons["hard.txt"] { check(true, "hardlink omitted") } else { check(false, "hardlink omitted") }

        let v1 = try store.saveVersion(name: "v1")
        check(v1.newBytes == v1.totalBytes && v1.reusedBytes == 0, "first version stores all bytes")

        try writeFile(root, "README.md", "# Title\n\nUpdated body.\n")
        let estimate2 = try store.estimateVersion()
        let mainSize = v1.files["src/main.swift"]!.byteCount
        check(estimate2.reusedBytes == mainSize && estimate2.newBytes == Int64("# Title\n\nUpdated body.\n".utf8.count),
              "incremental estimate reuses unchanged blob")
        let v2 = try store.saveVersion(name: "v2")
        check(v2.reusedBytes == mainSize && v2.parentVersionID == v1.id, "second version persists incremental delta")

        let comparison = store.compare(v1, to: v2)
        check(comparison.modifiedCount == 1 && comparison.addedCount == 0 && comparison.deletedCount == 0,
              "version comparison detects README modification")
        let diff = try store.diff(for: "README.md", in: v2, against: v1)!
        let patched = try WorkspaceTextMutationContract.apply(
            hunks: WorkspaceTextMutationContract.parseUnifiedDiff(diff), to: "# Title\n").text
        check(patched == "# Title\n\nUpdated body.\n", "version diff applies cleanly")

        // Restore destination guards.
        var insideRejected = false
        do { _ = try store.restoreVersion(v1, to: root.appendingPathComponent("restored")) }
        catch MacRecoveryError.destinationInsideWorkspace { insideRejected = true } catch {}
        check(insideRejected, "restore inside live workspace rejected")

        let nonEmpty = try makeDir(base, "non-empty")
        try writeFile(nonEmpty, "keep.txt", "keep\n")
        var nonEmptyRejected = false
        do { _ = try store.restoreVersion(v1, to: nonEmpty) }
        catch MacRecoveryError.destinationNotEmpty { nonEmptyRejected = true } catch {}
        check(nonEmptyRejected && readFile(nonEmpty, "keep.txt") == "keep\n", "non-empty destination never overwritten")

        let fresh = base.appendingPathComponent("restored-v1")
        let restored = try store.restoreVersion(v1, to: fresh)
        check(restored.restoredFiles == 2 && readFile(fresh, "README.md") == "# Title\n"
              && readFile(fresh, "src/main.swift") == "print(\"hello\")\n",
              "restore to independent directory reproduces exact version")
        check(readFile(fresh, ".env") == nil && readFile(fresh, "id_ed25519") == nil,
              "sensitive files never enter version restore")
    }

    static func testItemSelectionDirectoryAndBlobIntegrity(_ base: URL) throws {
        let root = try makeDir(base, "extra-root")
        let storeDir = try makeDir(base, "extra-store")
        let ws = UUID(), conv = UUID(), run = UUID()
        let store = try MacProjectRecoveryStore(rootURL: root, workspaceID: ws, storeRoot: storeDir)

        // Item-by-item selection coalesces non-contiguous writes to the same path.
        try writeFile(root, "a.txt", "a0\n")
        try writeFile(root, "b.txt", "b0\n")
        let r1 = try applyWrite(store, root: root, path: "a.txt", newText: "a1\n", context: ctx(ws, conv, run, "a.txt"))!
        let r2 = try applyWrite(store, root: root, path: "b.txt", newText: "b1\n", context: ctx(ws, conv, run, "b.txt"))!
        _ = try applyWrite(store, root: root, path: "a.txt", newText: "a2\n", context: ctx(ws, conv, run, "a.txt"))

        let middleOnly = try store.makeUndoPlan(.record(r1.id))
        if case .conflict = middleOnly.items[0].assessment {
            check(true, "undoing superseded middle write requires conflict review")
        } else {
            check(false, "undoing superseded middle write requires conflict review")
        }

        let selected = try store.makeUndoPlan(.records([r1.id, r2.id], runID: run, conversationID: conv))
        _ = try store.executeUndoPlan(selected)
        check(readFile(root, "b.txt") == "b0\n" && readFile(root, "a.txt") == "a2\n",
              "item selection undoes b while leaving unselected later a write intact")

        // Read-only file (0444) restored via pinned RENAME_SWAP.
        try writeFile(root, "ro.txt", "ro0\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: root.appendingPathComponent("ro.txt").path)
        let roRecord = try store.prepareWrite(context: ctx(ws, conv, run, "ro.txt"),
                                              beforeBytes: Data("ro0\n".utf8),
                                              beforeIdentity: MacRecoveryFileIdentity(try roStat(root, "ro.txt")),
                                              beforeExists: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: root.appendingPathComponent("ro.txt").path)
        try Data("ro1\n".utf8).write(to: root.appendingPathComponent("ro.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: root.appendingPathComponent("ro.txt").path)
        _ = try roRecord.commit(afterBytes: Data("ro1\n".utf8), afterIdentity: MacRecoveryFileIdentity(try roStat(root, "ro.txt")))
        let roPlan = try store.makeUndoPlan(.latestForPath("ro.txt", conversationID: conv))
        let roRes = try store.executeUndoPlan(roPlan)
        check(roRes.restoredCount == 1 && readFile(root, "ro.txt") == "ro0\n", "read-only 0444 file restored")

        // Empty created directory undone; non-empty created directory blocked.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("emptydir"), withIntermediateDirectories: false)
        _ = try store.recordDirectoryCreated(context: ctx(ws, conv, run, "emptydir", .makeDirectory),
                                             identity: MacRecoveryFileIdentity(try roStat(root, "emptydir")))
        let dirPlan = try store.makeUndoPlan(.latestForPath("emptydir", conversationID: conv))
        let dirRes = try store.executeUndoPlan(dirPlan)
        check(dirRes.restoredCount == 1 && !FileManager.default.fileExists(atPath: root.appendingPathComponent("emptydir").path),
              "empty created directory undone")

        try FileManager.default.createDirectory(at: root.appendingPathComponent("fulldir"), withIntermediateDirectories: false)
        _ = try store.recordDirectoryCreated(context: ctx(ws, conv, run, "fulldir", .makeDirectory),
                                             identity: MacRecoveryFileIdentity(try roStat(root, "fulldir")))
        try writeFile(root, "fulldir/user.txt", "keep\n")
        let fullPlan = try store.makeUndoPlan(.latestForPath("fulldir", conversationID: conv))
        let fullRes = try store.executeUndoPlan(fullPlan)
        check(fullRes.unresolvedCount == 1 && readFile(root, "fulldir/user.txt") == "keep\n",
              "non-empty created directory blocked without deleting contents")

        // Tampered blob rejected on load.
        let blob = try store.storeBlob(Data("important".utf8))
        let blobURL = storeDir.appendingPathComponent("blobs/\(blob.sha256.prefix(2))/\(blob.sha256)")
        try Data("tampered".utf8).write(to: blobURL)
        var corruptRejected = false
        do { _ = try store.loadBlob(blob.sha256) } catch MacRecoveryError.corruptBlob { corruptRejected = true } catch {}
        check(corruptRejected, "tampered blob fails digest verification")
    }

    static func roStat(_ root: URL, _ path: String) throws -> stat {
        var info = stat()
        guard lstat(root.appendingPathComponent(path).path, &info) == 0 else { throw CocoaError(.fileNoSuchFile) }
        return info
    }

    static func testUncapturedBaselineAndUntracked(_ base: URL) throws {
        let root = try makeDir(base, "uncap-root")
        let storeDir = try makeDir(base, "uncap-store")
        let ws = UUID(), conv = UUID(), run = UUID()
        let store = try MacProjectRecoveryStore(rootURL: root, workspaceID: ws, storeRoot: storeDir)
        try writeFile(root, "legacy.txt", "before\n")
        let record = try applyWrite(store, root: root, path: "legacy.txt", newText: "after\n", context: ctx(ws, conv, run, "legacy.txt"))!

        // Simulate a record whose baseline was not captured (e.g. oversized / legacy import).
        var policy = MacProjectRecoveryPolicy.default
        policy.maxSnapshotBytes = 4
        let smallStore = try MacProjectRecoveryStore(rootURL: root, workspaceID: ws, storeRoot: storeDir, policy: policy)
        _ = record
        let run2 = UUID()
        try writeFile(root, "big.txt", "1234567890\n")
        _ = try applyWrite(smallStore, root: root, path: "big.txt", newText: "1234567890ab\n", context: ctx(ws, conv, run2, "big.txt"))
        let plan = try smallStore.makeUndoPlan(.turn(runID: run2, conversationID: conv))
        check(plan.untrackedActivities.count == 1, "uncaptured original listed as non-undoable")
        if case .blocked(.baselineUnavailable) = plan.items[0].assessment {
            check(true, "uncaptured original blocked from undo")
        } else {
            check(false, "uncaptured original blocked from undo")
        }
    }
}
