// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CoreText
import PDFKit
import Testing
import FloeCore
import FloeDocuments
import FloeExecution
import FloePersistence
import FloeTools
@testable import FloeApp

/// D03 (PDF same-path replacement after selection) and D04 (Office original
/// edit/undo write-ahead recovery, restart reconciliation and read-back).
@MainActor @Suite("Studio 435 Office and PDF write-back recovery", .serialized)
struct Studio435OfficeTests {
    private struct InjectedFault: Error, Equatable {}

    // MARK: - D03: PDF read-time digest binding

    @Test func pdfCopyBindingRejectsSamePathSamePageCountReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio435PDFBinding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("contract.pdf")
        let dataA = try makeTextPDF(marker: "Alpha-435", pages: 2)
        let dataB = try makeTextPDF(marker: "Bravo-435 replacement", pages: 2)
        try dataA.write(to: url, options: .withoutOverwriting)

        let reader = PDFReadingSession()
        await reader.load(url, force: true)
        #expect(reader.error == nil)
        let binding = try #require(reader.copyBinding)
        #expect(binding.pageCount == 2)
        #expect(binding.sourceSHA256 == FloeDigest.sha256Hex(dataA))
        try reader.validateCopyBinding(binding)

        // Same path, same page count, different bytes BEFORE the reader's poll
        // reloads the document: the write-time digest fence must refuse.
        try dataB.write(to: url, options: .atomic)
        #expect(PDFDocument(data: dataB)?.pageCount == 2)
        #expect(throws: StudioPDFError.revisionChanged) {
            try StudioPDFReaderWorkflow.verifyExpectedSource(
                data: Data(contentsOf: url), expectedSourceSHA256: binding.sourceSHA256)
        }

        // Once the reader observes the replacement, the stale binding is also
        // rejected by revision identity even though the page count is equal.
        await reader.load(url, force: true)
        #expect(reader.error == nil)
        #expect(reader.sourceSHA256 == FloeDigest.sha256Hex(dataB))
        #expect(reader.documentRevision != binding.revision)
        #expect(throws: StudioPDFError.revisionChanged) { try reader.validateCopyBinding(binding) }

        // Pure binding contract: page count, revision and digest must all match.
        let currentRevision = UUID()
        let current = StudioPDFCopyBinding(sourceSHA256: binding.sourceSHA256, revision: currentRevision, pageCount: 2)
        try current.validate(currentSHA256: binding.sourceSHA256.uppercased(),
                             currentRevision: currentRevision, currentPageCount: 2)
        #expect(throws: StudioPDFError.revisionChanged) {
            try current.validate(currentSHA256: binding.sourceSHA256, currentRevision: UUID(), currentPageCount: 2)
        }
        #expect(throws: StudioPDFError.revisionChanged) {
            try current.validate(currentSHA256: binding.sourceSHA256, currentRevision: currentRevision, currentPageCount: 3)
        }
        #expect(throws: StudioPDFError.revisionChanged) {
            try current.validate(currentSHA256: FloeDigest.sha256Hex(dataB),
                                 currentRevision: currentRevision, currentPageCount: 2)
        }
    }

    @Test func pdfSelectionFromAnotherDocumentIsRefused() throws {
        let dataA = try makeTextPDF(marker: "OwnerA", pages: 1)
        let dataB = try makeTextPDF(marker: "OwnerB", pages: 1)
        let docA = try #require(PDFDocument(data: dataA))
        let docB = try #require(PDFDocument(data: dataB))
        let pageA = try #require(docA.page(at: 0))
        let text = try #require(pageA.string)
        let range = try #require(text.range(of: "OwnerA"))
        let selection = try #require(pageA.selection(for: NSRange(range, in: text)))
        let digestA = FloeDigest.sha256Hex(dataA)
        let captured = try StudioPDFSelection.capture(selection: selection, in: docA, sourceSHA256: digestA)
        #expect(captured.text.contains("OwnerA"))
        #expect(throws: StudioPDFError.revisionChanged) {
            _ = try StudioPDFSelection.capture(selection: selection, in: docB, sourceSHA256: digestA)
        }
        #expect(throws: StudioPDFError.revisionChanged) {
            _ = try StudioPDFSelection.capturePage(pageA, in: docB, sourceSHA256: digestA)
        }
    }

    @Test func pdfAnnotationAndFormCopyRefuseSwappedSourceBeforeWriting() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        let conversationID = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(
            .init(id: conversationID, title: "Studio435 PDF swap", createdAt: now, updatedAt: now))
        _ = try await SQLiteWorkspaceStore(database: environment.database)
            .ensureWorkspace(conversationID: conversationID, title: "Studio435 PDF swap")
        try await center.openTaskWorkspace(conversationID: conversationID)
        let scope = try WorkspaceFileActionScope(center: center)
        func cleanup() async {
            center.closeCurrentWorkspace()
            try? await environment.conversationStore.deleteConversation(id: conversationID)
            try? FileManager.default.removeItem(at: scope.root)
        }
        do {
            let service = try #require(center.fileService)
            let formURL = try service.guardResolver.resolve("Forms/apply.pdf")
            try FileManager.default.createDirectory(at: formURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let formA = try await makeFormPDF(marker: "Applicant A")
            let formB = try await makeFormPDF(marker: "Replacement B")
            #expect(formA != formB)
            try formA.write(to: formURL, options: .withoutOverwriting)

            let reader = PDFReadingSession()
            await reader.load(formURL, force: true)
            #expect(reader.error == nil)
            let binding = try #require(reader.copyBinding)

            // Replace the file at the same path with another 1-page AcroForm.
            try formB.write(to: formURL, options: .atomic)
            let host = StudioPDFHostContext(
                environment: environment, center: center,
                relativePath: "Forms/apply.pdf", workspaceID: scope.workspaceID,
                conversationID: conversationID,
                validateRead: { try scope.validate(center) },
                validateWrite: { try scope.validate(center) })

            await #expect(throws: StudioPDFError.revisionChanged) {
                _ = try await StudioPDFReaderWorkflow.createFilledCopy(
                    url: formURL, host: host, center: center, environment: environment,
                    fillsJSON: #"{"applicant.name":"Li Si","agree.terms":true}"#,
                    expectedSourceSHA256: binding.sourceSHA256)
            }
            await #expect(throws: StudioPDFError.revisionChanged) {
                _ = try await StudioPDFReaderWorkflow.createAnnotatedCopy(
                    url: formURL, host: host, center: center, environment: environment,
                    annotations: [.init(kind: .note, page: 1, bounds: [30, 210, 200, 30], text: "stale")],
                    expectedSourceSHA256: binding.sourceSHA256)
            }
            #expect(!FileManager.default.fileExists(atPath: try service.guardResolver.resolve("Forms/apply-filled.pdf").path))
            #expect(!FileManager.default.fileExists(atPath: try service.guardResolver.resolve("Forms/apply-annotated.pdf").path))
            #expect(try Data(contentsOf: formURL) == formB)

            // Unchanged source: both copies succeed, reopen verified, and keep
            // the source bytes untouched.
            try formA.write(to: formURL, options: .atomic)
            let filled = try await StudioPDFReaderWorkflow.createFilledCopy(
                url: formURL, host: host, center: center, environment: environment,
                fillsJSON: #"{"applicant.name":"Li Si","agree.terms":true}"#,
                expectedSourceSHA256: binding.sourceSHA256)
            #expect(filled == .workspace(path: "Forms/apply-filled.pdf"))
            let filledData = try Data(contentsOf: try service.guardResolver.resolve("Forms/apply-filled.pdf"))
            let verified = try StudioPDFFillVerifier.verifyCopy(
                data: filledData, expected: ["applicant.name": .text("Li Si"), "agree.terms": .checked(true)])
            #expect(verified.pageCount == 1)
            #expect(verified.fields.first { $0.name == "applicant.name" }?.value == "Li Si")

            let annotated = try await StudioPDFReaderWorkflow.createAnnotatedCopy(
                url: formURL, host: host, center: center, environment: environment,
                annotations: [.init(kind: .highlight, page: 1, bounds: [30, 210, 200, 30], text: "重点")],
                expectedSourceSHA256: binding.sourceSHA256)
            #expect(annotated == .workspace(path: "Forms/apply-annotated.pdf"))
            let annotatedData = try Data(contentsOf: try service.guardResolver.resolve("Forms/apply-annotated.pdf"))
            let reopened = try withPDFExceptionGuard {
                let doc = PDFDocument(data: annotatedData)
                return doc?.page(at: 0)?.annotations.contains { $0.contents == "重点" } ?? false
            }
            #expect(reopened)
            #expect(try Data(contentsOf: formURL) == formA)
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    // MARK: - D04: Pure crash-window decision table

    @Test func officeRecoveryDecisionTableCoversEveryCrashWindow() {
        let base = String(repeating: "a", count: 64)
        let committed = String(repeating: "b", count: 64)
        let third = String(repeating: "c", count: 64)

        // Apply write-ahead prepared before replacing the original.
        #expect(OfficeHistoryRecovery.decide(
            phase: .prepared, undoPrepared: false, undone: false,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: base.uppercased(), snapshotValid: false) == .discardPreparedApply)
        #expect(OfficeHistoryRecovery.decide(
            phase: .prepared, undoPrepared: false, undone: false,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: committed, snapshotValid: true) == .finalizeCommit)
        #expect(OfficeHistoryRecovery.decide(
            phase: .prepared, undoPrepared: false, undone: false,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: committed, snapshotValid: false).isFence)
        #expect(OfficeHistoryRecovery.decide(
            phase: .prepared, undoPrepared: false, undone: false,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: third, snapshotValid: true).isFence)
        #expect(OfficeHistoryRecovery.decide(
            phase: .prepared, undoPrepared: false, undone: false,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: nil, snapshotValid: true).isFence)

        // Undo write-ahead fence.
        #expect(OfficeHistoryRecovery.decide(
            phase: .committed, undoPrepared: true, undone: false,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: base, snapshotValid: true) == .finalizeUndo)
        #expect(OfficeHistoryRecovery.decide(
            phase: .committed, undoPrepared: true, undone: false,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: committed, snapshotValid: true) == .resetUndoPreparation)
        #expect(OfficeHistoryRecovery.decide(
            phase: .committed, undoPrepared: true, undone: false,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: third, snapshotValid: true).isFence)
        #expect(OfficeHistoryRecovery.decide(
            phase: .committed, undoPrepared: true, undone: false,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: base, snapshotValid: false).isFence)

        // Completed / externally superseded commits.
        #expect(OfficeHistoryRecovery.decide(
            phase: nil, undoPrepared: false, undone: false,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: third, snapshotValid: true) == .keep)
        #expect(OfficeHistoryRecovery.decide(
            phase: .committed, undoPrepared: false, undone: true,
            baseRevision: base, committedRevision: committed,
            currentFileSHA: base, snapshotValid: false) == .keep)
    }

    // MARK: - D04: Fault injection, restart reconciliation and read-back

    @Test func officeApplyFaultBeforeCommitLeavesOriginalAndIndexUntouched() throws {
        for format in [PersonalOfficeFormat.word, .workbook, .presentation] {
            try withSeededProject(format: format) { projectID, root, original, baseBytes, key, _ in
                let batch = UUID().uuidString.lowercased()
                #expect(throws: InjectedFault.self) {
                    _ = try StudioOfficeOriginalTransaction.apply(
                        projectID: projectID, projectDirectory: root, originalURL: original,
                        updates: [key: "Should not land"], expectedRevision: hash(baseBytes), batchID: batch,
                        check: {},
                        faultHook: { if $0 == .afterPreparedJournal { throw InjectedFault() } })
                }
                #expect(try Data(contentsOf: original) == baseBytes)
                #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root) == nil)
                let snapshot = try StudioOfficeHistoryStore.snapshotURL(
                    for: root, batchID: batch, fileExtension: original.pathExtension)
                #expect(FileManager.default.fileExists(atPath: snapshot.path))

                // Simulated restart: prepared apply with untouched original is discarded.
                let report = StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: original)
                #expect(report.discardedPrepared == [batch])
                #expect(!report.hasIssues)
                #expect(!FileManager.default.fileExists(atPath: snapshot.path))
                #expect(try StudioOfficeHistoryStore.recordsThrowing(projectDirectory: root).isEmpty)
            }
        }
    }

    @Test func officeApplyFaultAfterCommitRecoversWithoutDuplicateExecution() throws {
        for format in [PersonalOfficeFormat.word, .workbook, .presentation] {
            try withSeededProject(format: format) { projectID, root, original, baseBytes, key, editedText in
                let baseSHA = hash(baseBytes)
                let batch = UUID().uuidString.lowercased()
                // Crash after the original CAS commit, before history finalization.
                #expect(throws: InjectedFault.self) {
                    _ = try StudioOfficeOriginalTransaction.apply(
                        projectID: projectID, projectDirectory: root, originalURL: original,
                        updates: [key: editedText], expectedRevision: baseSHA, batchID: batch,
                        check: {},
                        faultHook: { if $0 == .afterOriginalCommit { throw InjectedFault() } })
                }
                let committedBytes = try Data(contentsOf: original)
                let committedSHA = hash(committedBytes)
                #expect(committedSHA != baseSHA)
                #expect(try OfficeDocumentService.inspect(url: original).fields.first { $0.id == key }?.text == editedText)
                let pending = try #require(try StudioOfficeHistoryStore.recordsThrowing(projectDirectory: root).first)
                #expect(pending.id == batch && pending.phase == .prepared)
                #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root) == nil,
                        "A prepared batch must not be offered for undo before reconciliation")

                // Restart reconciliation finalizes the landed commit exactly once.
                let report = StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: original)
                #expect(report.finalizedCommits == [batch])
                #expect(!report.hasIssues)
                let active = try #require(StudioOfficeHistoryStore.latestActive(projectDirectory: root))
                #expect(active.id == batch && active.committedRevision == committedSHA)

                // Retrying the same tool request returns the durable receipt
                // without re-running the package rewrite.
                let hookReached = LockedFlag()
                let replay = try StudioOfficeOriginalTransaction.apply(
                    projectID: projectID, projectDirectory: root, originalURL: original,
                    updates: [key: editedText], expectedRevision: baseSHA, batchID: batch,
                    check: {},
                    faultHook: { _ in hookReached.set() })
                #expect(!hookReached.isSet, "An already-durable batch must never re-execute")
                #expect(replay.revision == committedSHA)
                #expect(replay.undoBatchID == batch && replay.canUndo)
                #expect(try Data(contentsOf: original) == committedBytes)

                let undone = try StudioOfficeOriginalTransaction.undo(
                    projectID: projectID, projectDirectory: root, originalURL: original,
                    batchID: batch, expectedRevision: committedSHA, check: {})
                #expect(undone.revision == baseSHA)
                #expect(!undone.canUndo)
                #expect(try Data(contentsOf: original) == baseBytes)
            }
        }
    }

    @Test func officeLegacyOrphanedSnapshotAdoptsOnlyExactCommit() throws {
        try withSeededProject(format: .word) { projectID, root, original, baseBytes, key, editedText in
            let baseSHA = hash(baseBytes)
            let batch = UUID().uuidString.lowercased()
            // Pre-435 crash window: snapshot staged, original replaced, no journal row.
            _ = try StudioOfficeHistoryStore.stageSnapshot(
                projectDirectory: root, batchID: batch, fileExtension: "docx",
                sourceURL: original, expectedBaseSHA: baseSHA)
            let staged = root.appendingPathComponent("LegacyStaged.docx")
            _ = try OfficeDocumentService.update(sourceURL: original, outputURL: staged,
                                                 updates: [key: editedText], expectedSHA256: baseSHA)
            _ = try FileManager.default.replaceItemAt(original, withItemAt: staged)
            let committedBytes = try Data(contentsOf: original)
            let committedSHA = hash(committedBytes)

            let recovered = try StudioOfficeOriginalTransaction.apply(
                projectID: projectID, projectDirectory: root, originalURL: original,
                updates: [key: editedText], expectedRevision: baseSHA, batchID: batch, check: {})
            #expect(recovered.revision == committedSHA && recovered.canUndo)
            #expect(try Data(contentsOf: original) == committedBytes)

            // A second orphan whose file ALSO carries a later manual edit must
            // never be adopted (undo would otherwise wipe the manual edit).
            let page = try StudioOfficePage.inspect(original)
            let secondKey = try #require(page.fields.first { $0.id != key }?.id)
            let orphan = UUID().uuidString.lowercased()
            _ = try StudioOfficeHistoryStore.stageSnapshot(
                projectDirectory: root, batchID: orphan, fileExtension: "docx",
                sourceURL: original, expectedBaseSHA: committedSHA)
            let mixed = root.appendingPathComponent("Mixed.docx")
            _ = try OfficeDocumentService.update(
                sourceURL: original, outputURL: mixed,
                updates: [key: "Assistant again", secondKey: "Manual user edit"],
                expectedSHA256: committedSHA)
            _ = try FileManager.default.replaceItemAt(original, withItemAt: mixed)
            let mixedBytes = try Data(contentsOf: original)
            try expectRevisionConflict {
                _ = try StudioOfficeOriginalTransaction.apply(
                    projectID: projectID, projectDirectory: root, originalURL: original,
                    updates: [key: "Assistant again"], expectedRevision: committedSHA, batchID: orphan, check: {})
            }
            #expect(try Data(contentsOf: original) == mixedBytes)
        }
    }

    @Test func officeUndoFaultAfterCommitReconcilesIdempotently() throws {
        try withSeededProject(format: .workbook) { projectID, root, original, baseBytes, key, editedText in
            let baseSHA = hash(baseBytes)
            let batch = UUID().uuidString.lowercased()
            let applied = try StudioOfficeOriginalTransaction.apply(
                projectID: projectID, projectDirectory: root, originalURL: original,
                updates: [key: editedText], expectedRevision: baseSHA, batchID: batch, check: {})

            #expect(throws: InjectedFault.self) {
                _ = try StudioOfficeOriginalTransaction.undo(
                    projectID: projectID, projectDirectory: root, originalURL: original,
                    batchID: batch, expectedRevision: applied.revision, check: {},
                    faultHook: { if $0 == .afterUndoOriginalCommit { throw InjectedFault() } })
            }
            #expect(try Data(contentsOf: original) == baseBytes)
            let midUndo = try #require(try StudioOfficeHistoryStore.recordsThrowing(projectDirectory: root).first)
            #expect(midUndo.undoneAt == nil && midUndo.undoPreparedAt != nil)

            // Restart / retry: reconciliation sees base bytes on disk and
            // finalizes `undoneAt`; the retry is a pure read-back.
            let replay = try StudioOfficeOriginalTransaction.undo(
                projectID: projectID, projectDirectory: root, originalURL: original,
                batchID: batch, expectedRevision: applied.revision, check: {})
            #expect(replay.revision == baseSHA)
            #expect(!replay.canUndo)
            #expect(try Data(contentsOf: original) == baseBytes)
            let settled = try #require(try StudioOfficeHistoryStore.recordsThrowing(projectDirectory: root).first)
            #expect(settled.undoneAt != nil && settled.undoPreparedAt == nil)
            #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root) == nil)
        }
    }

    @Test func officeStaleBatchCannotUndoManualEditAndHistoryStaysTruthful() throws {
        try withSeededProject(format: .presentation) { projectID, root, original, baseBytes, key, editedText in
            let baseSHA = hash(baseBytes)
            let receipt = try StudioOfficeOriginalTransaction.apply(
                projectID: projectID, projectDirectory: root, originalURL: original,
                updates: [key: editedText], expectedRevision: baseSHA,
                batchID: UUID().uuidString.lowercased(), check: {})
            let assistantBytes = try Data(contentsOf: original)

            // A later manual save moves the original to a third revision.
            let manual = root.appendingPathComponent("Manual.pptx")
            _ = try OfficeDocumentService.update(
                sourceURL: original, outputURL: manual,
                updates: [key: "Manual user change"], expectedSHA256: receipt.revision)
            _ = try FileManager.default.replaceItemAt(original, withItemAt: manual)
            let manualBytes = try Data(contentsOf: original)

            #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root) == nil,
                    "Unfiltered canUndoOriginal must follow the actual original bytes")
            try expectRevisionConflict {
                _ = try StudioOfficeOriginalTransaction.undo(
                    projectID: projectID, projectDirectory: root, originalURL: original,
                    batchID: receipt.undoBatchID, expectedRevision: receipt.revision, check: {})
            }
            #expect(try Data(contentsOf: original) == manualBytes)

            // Reopening/reconciling keeps the superseded entry fenced from undo.
            _ = StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: original)
            #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root) == nil)
            #expect(try Data(contentsOf: original) != assistantBytes)
        }
    }

    @Test func officeTamperedSnapshotAndCorruptJournalSurfaceFeedback() throws {
        try withSeededProject(format: .word) { projectID, root, original, baseBytes, key, editedText in
            let batch = UUID().uuidString.lowercased()
            let receipt = try StudioOfficeOriginalTransaction.apply(
                projectID: projectID, projectDirectory: root, originalURL: original,
                updates: [key: editedText], expectedRevision: hash(baseBytes), batchID: batch, check: {})
            let committedBytes = try Data(contentsOf: original)
            let snapshot = try StudioOfficeHistoryStore.snapshotURL(for: root, batchID: batch, fileExtension: "docx")
            try Data("tampered".utf8).write(to: snapshot)

            let report = StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: original)
            #expect(report.hasIssues)
            #expect(report.fencedBatchIDs == [batch])
            #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root, committedRevision: receipt.revision) == nil)
            try expectRevisionConflict {
                _ = try StudioOfficeOriginalTransaction.undo(
                    projectID: projectID, projectDirectory: root, originalURL: original,
                    batchID: batch, expectedRevision: receipt.revision, check: {})
            }
            #expect(try Data(contentsOf: original) == committedBytes)

            let journal = root.appendingPathComponent("OfficeHistory/journal.json")
            try Data("{corrupted".utf8).write(to: journal, options: .atomic)
            #expect(throws: StudioOfficeTransactionError.historyCorrupted) {
                _ = try StudioOfficeHistoryStore.recordsThrowing(projectDirectory: root)
            }
            let corruptReport = StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: original)
            #expect(corruptReport.hasIssues)
            #expect(try Data(contentsOf: original) == committedBytes)
        }
    }

    @Test func officeCommittedBatchJournalReconcilesPreparedEntriesOnRestart() throws {
        let journal = OfficeCommittedBatchJournal.shared
        let documentID = "Studio435/\(UUID().uuidString)/Document.docx"
        let sha1 = String(repeating: "1", count: 64)
        let sha2 = String(repeating: "2", count: 64)
        let sha3 = String(repeating: "3", count: 64)
        let uncommitted = UUID().uuidString
        let landed = UUID().uuidString
        let diverged = UUID().uuidString
        defer {
            journal.remove(batchID: uncommitted)
            journal.remove(batchID: landed)
            journal.remove(batchID: diverged)
        }
        func entry(_ id: String, expected: String) -> OfficeCommittedBatchJournal.Entry {
            .init(batchID: id, documentID: documentID, workspacePath: nil, operationID: id,
                  expectedSHA256: expected, snapshotPath: nil, snapshotSHA256: sha1,
                  commands: ["studio.office.fields"], preparedAt: Date(), committedAt: nil, note: nil)
        }
        try journal.prepare(entry(uncommitted, expected: sha2))
        #expect(journal.reconcile(documentID: documentID, currentFileSHA: sha1) == [uncommitted])
        #expect(journal.entry(batchID: uncommitted) == nil)

        try journal.prepare(entry(landed, expected: sha2))
        #expect(journal.reconcile(documentID: documentID, currentFileSHA: sha2.uppercased()) == [landed])
        #expect(journal.entry(batchID: landed)?.isCommitted == true)

        try journal.prepare(entry(diverged, expected: sha2))
        #expect(journal.reconcile(documentID: documentID, currentFileSHA: sha3).isEmpty)
        #expect(journal.entry(batchID: diverged)?.isCommitted == false)
    }

    @Test func mountedPersonalOfficeOwnerKeepsExactBatchIndexAcrossFormats() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let library = try await PersonalContentService.shared.library()
        for format in [PersonalOfficeFormat.word, .workbook, .presentation] {
            let record = try await PersonalContentService.shared.createDocument(
                format: format, title: "435 \(format.rawValue)")
            func cleanup() async {
                if let current = try? await library.resolve(record.id) {
                    try? await PersonalLibraryFileActions.delete(current.record, environment: environment)
                }
            }
            do {
                let location = try await library.resolve(record.id)
                let original = try await PersonalContentService.shared.originalFile(record.id)
                let seed = location.url.appendingPathComponent("Seed.\(format.rawValue)")
                try writeRichPackage(format: format, to: seed)
                _ = try FileManager.default.replaceItemAt(original, withItemAt: seed)
                let baseBytes = try Data(contentsOf: original)
                let baseSHA = hash(baseBytes)
                let key = try #require(StudioOfficePage.inspect(original).fields.first?.id)

                let owner = try await PersonalOfficeDocument.open(
                    record: location.record, directory: location.url, url: original)
                let receipt = try await owner.applyOriginalEdit(
                    updates: [key: "435 mounted edit"], expectedRevision: baseSHA) {}
                #expect(receipt.canUndo)
                #expect(receipt.undoBatchID != nil)
                #expect(owner.historyIssue == nil)
                #expect(try OfficeDocumentService.inspect(url: original).fields.first { $0.id == key }?.text == "435 mounted edit")

                // A stale undo request for the old revision is refused.
                await expectRevisionConflict {
                    _ = try await owner.undoOriginalEdit(
                        expectedRevision: baseSHA, batchID: receipt.undoBatchID) {}
                }
                let undone = try await owner.undoOriginalEdit(
                    expectedRevision: receipt.revision, batchID: receipt.undoBatchID) {}
                #expect(undone.revision == baseSHA)
                #expect(!undone.canUndo)
                #expect(try Data(contentsOf: original) == baseBytes)
                #expect(await owner.close())
                try PersonalOfficeDocument.requireClosedForFileAction(projectID: record.id)
                await cleanup()
            } catch {
                await cleanup()
                throw error
            }
        }
    }

    @Test func mountedOwnerSurfacesFencedHistoryAndRecoversOnRetry() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let library = try await PersonalContentService.shared.library()
        let record = try await PersonalContentService.shared.createDocument(format: .word, title: "435 recovery UI")
        func cleanup() async {
            if let current = try? await library.resolve(record.id) {
                try? await PersonalLibraryFileActions.delete(current.record, environment: environment)
            }
        }
        do {
            let location = try await library.resolve(record.id)
            let original = try await PersonalContentService.shared.originalFile(record.id)
            let baseBytes = try Data(contentsOf: original)
            let baseSHA = hash(baseBytes)
            let key = try #require(StudioOfficePage.inspect(original).fields.first?.id)

            let owner = try await PersonalOfficeDocument.open(
                record: location.record, directory: location.url, url: original)
            let applied = try await owner.applyOriginalEdit(
                updates: [key: "Editable again"], expectedRevision: baseSHA) {}
            #expect(owner.historyIssue == nil)
            #expect(owner.lastEditReceipt?.canUndo == true)
            let committedBytes = try Data(contentsOf: original)
            let batch = try #require(applied.undoBatchID)
            let snapshot = try StudioOfficeHistoryStore.snapshotURL(for: location.url, batchID: batch, fileExtension: "docx")
            try Data("broken".utf8).write(to: snapshot)

            // Reconciliation fences the broken snapshot and updates the bar.
            await owner.recoverHistory()
            #expect(owner.historyIssue != nil)
            #expect(owner.lastEditReceipt?.canUndo == false)
            #expect(try Data(contentsOf: original) == committedBytes)
            owner.dismissEditReceipt()
            #expect(owner.lastEditReceipt == nil)
            #expect(await owner.close())
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    // MARK: - D04: Read-only query isolation and interrupted-undo retry

    @Test func officeReadOnlyQueriesNeverSettleOrDeleteWriteAheadEntries() throws {
        for format in [PersonalOfficeFormat.word, .workbook, .presentation] {
            try withSeededProject(format: format) { projectID, root, original, baseBytes, key, editedText in
                let baseSHA = hash(baseBytes)
                let journal = root.appendingPathComponent("OfficeHistory/journal.json")

                // 1. Prepared apply before the original was replaced: reads must
                // keep both the journal row and the staged snapshot intact.
                let uncommitted = UUID().uuidString.lowercased()
                #expect(throws: InjectedFault.self) {
                    _ = try StudioOfficeOriginalTransaction.apply(
                        projectID: projectID, projectDirectory: root, originalURL: original,
                        updates: [key: editedText], expectedRevision: baseSHA, batchID: uncommitted,
                        check: {},
                        faultHook: { if $0 == .afterPreparedJournal { throw InjectedFault() } })
                }
                let journalBeforeReads = try Data(contentsOf: journal)
                let stagedSnapshot = try StudioOfficeHistoryStore.snapshotURL(
                    for: root, batchID: uncommitted, fileExtension: original.pathExtension)
                let recordedIDs = StudioOfficeHistoryStore.records(projectDirectory: root).map(\.id)
                #expect(recordedIDs == [uncommitted])
                #expect(try StudioOfficeHistoryStore.recordsThrowing(projectDirectory: root).first?.phase == .prepared)
                #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root) == nil)
                #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root, committedRevision: baseSHA) == nil)
                #expect(try Data(contentsOf: journal) == journalBeforeReads)
                #expect(FileManager.default.fileExists(atPath: stagedSnapshot.path))

                let discarded = StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: original)
                #expect(discarded.discardedPrepared == [uncommitted])
                #expect(!FileManager.default.fileExists(atPath: stagedSnapshot.path))

                // 2. Prepared undo where the original still has committed bytes:
                // reads must not clear the fence or offer undo; reconcile resets
                // the fence so the committed batch becomes undoable again.
                let applied = try StudioOfficeOriginalTransaction.apply(
                    projectID: projectID, projectDirectory: root, originalURL: original,
                    updates: [key: editedText], expectedRevision: baseSHA,
                    batchID: UUID().uuidString.lowercased(), check: {})
                let batch = try #require(applied.undoBatchID)
                try StudioOfficeHistoryStore.prepareUndo(projectDirectory: root, batchID: batch)
                let fencedJournal = try Data(contentsOf: journal)
                #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root) == nil)
                #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root, committedRevision: applied.revision) == nil)
                #expect(try StudioOfficeHistoryStore.recordsThrowing(projectDirectory: root).first?.undoPreparedAt != nil)
                #expect(try Data(contentsOf: journal) == fencedJournal)

                let reset = StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: original)
                #expect(reset.finalizedUndos.isEmpty && reset.discardedPrepared.isEmpty && !reset.hasIssues)
                #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root, committedRevision: applied.revision)?.id == batch)

                // 3. Prepared undo after the original was restored: reads must
                // not finalize `undoneAt`; reconcile finalizes it exactly once.
                let snapshot = try StudioOfficeHistoryStore.snapshotURL(
                    for: root, batchID: batch, fileExtension: original.pathExtension)
                let undoStage = root.appendingPathComponent("UndoStage.\(format.rawValue)")
                try FileManager.default.copyItem(at: snapshot, to: undoStage)
                try StudioOfficeHistoryStore.prepareUndo(projectDirectory: root, batchID: batch)
                try StudioOfficeOriginalTransaction.commit(
                    originalURL: original, stagedURL: undoStage, expectedRevision: applied.revision)
                let restoredJournal = try Data(contentsOf: journal)
                #expect(StudioOfficeHistoryStore.records(projectDirectory: root).first?.undoneAt == nil)
                #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root, committedRevision: applied.revision) == nil)
                #expect(try Data(contentsOf: journal) == restoredJournal)
                #expect(try Data(contentsOf: original) == baseBytes)

                let finalized = StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: original)
                #expect(finalized.finalizedUndos == [batch])
                #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root) == nil)
            }
        }
    }

    @Test func officeOrphanedSnapshotAdoptionAcrossFormatsAndBatchReuseGuard() throws {
        for format in [PersonalOfficeFormat.word, .workbook, .presentation] {
            try withSeededProject(format: format) { projectID, root, original, baseBytes, key, editedText in
                let baseSHA = hash(baseBytes)
                let batch = UUID().uuidString.lowercased()
                _ = try StudioOfficeHistoryStore.stageSnapshot(
                    projectDirectory: root, batchID: batch, fileExtension: format.rawValue,
                    sourceURL: original, expectedBaseSHA: baseSHA)
                let staged = root.appendingPathComponent("Orphan.\(format.rawValue)")
                _ = try OfficeDocumentService.update(
                    sourceURL: original, outputURL: staged,
                    updates: [key: editedText], expectedSHA256: baseSHA)
                let committedSHA = hash(try Data(contentsOf: staged))
                _ = try FileManager.default.replaceItemAt(original, withItemAt: staged)

                let adopted = try StudioOfficeOriginalTransaction.apply(
                    projectID: projectID, projectDirectory: root, originalURL: original,
                    updates: [key: editedText], expectedRevision: baseSHA, batchID: batch, check: {})
                #expect(adopted.revision == committedSHA && adopted.canUndo && adopted.undoBatchID == batch)
                let adoptedValues = adopted.changes.map(\.after)
                #expect(adoptedValues == [editedText])
                let settled = StudioOfficeHistoryStore.reconcile(projectDirectory: root, originalURL: original)
                #expect(!settled.changedAnything && !settled.hasIssues)

                // Undo the adopted commit, then refuse reusing the consumed
                // batch ID so history can never say "undone" for live bytes.
                let undone = try StudioOfficeOriginalTransaction.undo(
                    projectID: projectID, projectDirectory: root, originalURL: original,
                    batchID: batch, expectedRevision: committedSHA, check: {})
                #expect(undone.revision == baseSHA && !undone.canUndo)
                #expect(try Data(contentsOf: original) == baseBytes)
                #expect(throws: PersonalContentError.self) {
                    _ = try StudioOfficeOriginalTransaction.apply(
                        projectID: projectID, projectDirectory: root, originalURL: original,
                        updates: [key: editedText], expectedRevision: baseSHA, batchID: batch, check: {})
                }
                #expect(try Data(contentsOf: original) == baseBytes)
            }

            try withSeededProject(format: format) { projectID, root, original, baseBytes, key, editedText in
                // An orphaned snapshot whose requested field landed with a
                // DIFFERENT value must not be adopted as this batch.
                let baseSHA = hash(baseBytes)
                let wrongBatch = UUID().uuidString.lowercased()
                _ = try StudioOfficeHistoryStore.stageSnapshot(
                    projectDirectory: root, batchID: wrongBatch, fileExtension: format.rawValue,
                    sourceURL: original, expectedBaseSHA: baseSHA)
                let wrong = root.appendingPathComponent("Wrong.\(format.rawValue)")
                _ = try OfficeDocumentService.update(
                    sourceURL: original, outputURL: wrong,
                    updates: [key: "Different manual value"], expectedSHA256: baseSHA)
                _ = try FileManager.default.replaceItemAt(original, withItemAt: wrong)
                let wrongBytes = try Data(contentsOf: original)
                try expectRevisionConflict {
                    _ = try StudioOfficeOriginalTransaction.apply(
                        projectID: projectID, projectDirectory: root, originalURL: original,
                        updates: [key: editedText], expectedRevision: baseSHA, batchID: wrongBatch, check: {})
                }
                #expect(try Data(contentsOf: original) == wrongBytes)
                #expect(!StudioOfficeHistoryStore.records(projectDirectory: root).contains { $0.id == wrongBatch })
            }
        }
    }

    @Test func mountedOwnerUndoRetryAfterInterruptedUndoReturnsReadBackReceipt() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let library = try await PersonalContentService.shared.library()
        let record = try await PersonalContentService.shared.createDocument(format: .word, title: "435 undo retry")
        func cleanup() async {
            if let current = try? await library.resolve(record.id) {
                try? await PersonalLibraryFileActions.delete(current.record, environment: environment)
            }
        }
        do {
            let location = try await library.resolve(record.id)
            let original = try await PersonalContentService.shared.originalFile(record.id)
            let baseBytes = try Data(contentsOf: original)
            let baseSHA = hash(baseBytes)
            let key = try #require(StudioOfficePage.inspect(original).fields.first?.id)

            let owner = try await PersonalOfficeDocument.open(
                record: location.record, directory: location.url, url: original)
            let applied = try await owner.applyOriginalEdit(
                updates: [key: "Interruptible undo"], expectedRevision: baseSHA) {}
            let batch = try #require(applied.undoBatchID)
            let committedRevision = applied.revision
            let projectID = record.id, root = location.url

            // Crash after the undo CAS commit, before `markUndone`.
            await Task.detached(priority: .userInitiated) {
                do {
                    _ = try StudioOfficeOriginalTransaction.undo(
                        projectID: projectID, projectDirectory: root, originalURL: original,
                        batchID: batch, expectedRevision: committedRevision, check: {},
                        faultHook: { if $0 == .afterUndoOriginalCommit { throw InjectedFault() } })
                    Issue.record("Expected InjectedFault after undo original commit")
                } catch is InjectedFault {
                    // Exact crash window reached.
                } catch {
                    Issue.record("Unexpected error instead of InjectedFault: \(error)")
                }
            }.value
            #expect(try Data(contentsOf: original) == baseBytes)

            // Retrying through the mounted owner reconciles and returns the
            // durable undo receipt instead of a spurious revision conflict.
            let replay = try await owner.undoOriginalEdit(
                expectedRevision: applied.revision, batchID: batch) {}
            #expect(replay.revision == baseSHA)
            #expect(!replay.canUndo && replay.undoBatchID == nil)
            #expect(owner.historyIssue == nil)
            #expect(try Data(contentsOf: original) == baseBytes)
            let settled = try #require(try StudioOfficeHistoryStore.recordsThrowing(projectDirectory: root).first)
            #expect(settled.undoneAt != nil && settled.undoPreparedAt == nil)
            #expect(await owner.close())
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    // MARK: - Fixtures

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func expectRevisionConflict(_ body: () throws -> Void) throws {
        do {
            try body()
            Issue.record("Expected OfficeDocumentError.revisionConflict")
        } catch OfficeDocumentError.revisionConflict {
            // Exact conflict proven.
        } catch {
            Issue.record("Unexpected error instead of revisionConflict: \(error)")
        }
    }

    private func expectRevisionConflict(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("Expected OfficeDocumentError.revisionConflict")
        } catch OfficeDocumentError.revisionConflict {
            // Exact conflict proven.
        } catch {
            Issue.record("Unexpected error instead of revisionConflict: \(error)")
        }
    }

    private func hash(_ data: Data) -> String { FloeDigest.sha256Hex(data) }

    private func withSeededProject(
        format: PersonalOfficeFormat,
        _ body: (UUID, URL, URL, Data, String, String) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio435Office-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projectID = UUID()
        let original = try PersonalOfficeOriginalFactory.create(format: format, title: "435 baseline", directory: root)
        let seed = root.appendingPathComponent("Seed.\(format.rawValue)")
        try writeRichPackage(format: format, to: seed)
        _ = try FileManager.default.replaceItemAt(original, withItemAt: seed)
        let baseBytes = try Data(contentsOf: original)
        let page = try StudioOfficePage.inspect(original)
        let key = try #require(page.fields.first?.id)
        try body(projectID, root, original, baseBytes, key, "435 revised \(format.rawValue)")
    }

    private func writeRichPackage(format: PersonalOfficeFormat, to url: URL) throws {
        switch format {
        case .word:
            try OfficeDocumentBuilder.createWord(
                at: url, title: "435 文档", paragraphs: ["第一段正文", "Second paragraph"])
        case .workbook:
            try OfficeDocumentBuilder.createWorkbook(at: url, sheets: [
                .init(name: "Data", rows: [["Item", "Qty"], ["Apples", "12"], ["Pears", "7"]])
            ])
        case .presentation:
            try OfficeDocumentBuilder.createPresentation(
                at: url, title: "435 演示", slides: [.init(title: "第一页标题", bullets: ["要点一", "要点二"])])
        case .plainText:
            throw PersonalContentError.invalidProject
        }
    }

    private func makeTextPDF(marker: String, pages: Int) throws -> Data {
        var box = CGRect(x: 0, y: 0, width: 400, height: 300)
        let pageData = NSMutableData()
        let context = try #require(CGContext(
            consumer: CGDataConsumer(data: pageData)!, mediaBox: &box,
            [kCGPDFContextMediaBox: withUnsafeBytes(of: box) { Data($0) } as CFData] as CFDictionary))
        for index in 0..<pages {
            context.beginPDFPage(nil)
            let attributed = NSAttributedString(
                string: "\(marker) page \(index + 1)",
                attributes: [.font: UIFont.systemFont(ofSize: 16)])
            let line = CTLineCreateWithAttributedString(attributed)
            context.textPosition = CGPoint(x: 40, y: 250)
            CTLineDraw(line, context)
            context.endPDFPage()
        }
        context.closePDF()
        let document = try #require(PDFDocument(data: pageData as Data))
        return try #require(document.dataRepresentation())
    }

    private func makeFormPDF(marker: String) async throws -> Data {
        let safeMarker = marker.replacingOccurrences(of: "'", with: "")
        let script = #"""
        (async()=>{
          const doc=await PDFLib.PDFDocument.create();
          const font=await doc.embedFont(PDFLib.StandardFonts.Helvetica);
          const page=doc.addPage([400,300]);
          page.drawText('__MARKER__',{x:40,y:265,size:16,font:font});
          const form=doc.getForm();
          const nameField=form.createTextField('applicant.name');
          nameField.setText(''); nameField.addToPage(page,{x:40,y:220,width:200,height:24});
          const agree=form.createCheckBox('agree.terms');
          agree.addToPage(page,{x:40,y:180,width:16,height:16});
          const out=await doc.save();
          printJSON({pdf:__b64(out)});
          function __b64(u){const c='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';let s='';for(let i=0;i<u.length;i+=3){const a=u[i],b=i+1<u.length?u[i+1]:null,d=i+2<u.length?u[i+2]:null;s+=c[a>>2]+c[((a&3)<<4)|(b===null?0:b>>4)]+(b===null?'=':c[((b&15)<<2)|(d===null?0:d>>6)])+(d===null?'=':c[d&63]);}return s;}
        })();
        """#.replacingOccurrences(of: "__MARKER__", with: safeMarker)
        let outcome = await JavaScriptExecutionService().run(
            ScriptExecutionRequest(script: script, timeout: 30), cancellation: nil)
        guard case .ok(let resultJSON, _, _, _, _, _) = outcome, let resultJSON,
              let object = try JSONSerialization.jsonObject(with: Data(resultJSON.utf8)) as? [String: Any],
              let encoded = object["pdf"] as? String,
              let data = Data(base64Encoded: encoded) else {
            throw FloeError.internalError("form fixture could not be created")
        }
        return data
    }
}

private extension OfficeHistoryRecovery.Decision {
    var isFence: Bool {
        if case .fence = self { return true }
        return false
    }
}
#endif
