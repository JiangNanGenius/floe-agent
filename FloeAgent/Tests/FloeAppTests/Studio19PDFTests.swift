// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CoreText
import PDFKit
import Testing
import FloeCore
import FloeExecution
import FloeModels
import FloePersistence
import FloeTools
@testable import FloeApp

/// Exercises the real PDF selection, assistant staging, annotation copy and
/// `document.pdf.fillForm` copy paths without any model or network request.
@MainActor @Suite("Studio19 PDF assistant and non-destructive copies", .serialized)
struct Studio19PDFTests {
    private typealias Object = [String: Any]

    // MARK: - Fixtures

    /// Build a real AcroForm using the production package injection. A missing
    /// app resource must fail the test, not fall back to the source checkout.
    private static func makeFormPDF(service: any ScriptExecutionService) async throws -> Data {
        let script = #"""
        (async()=>{
          const doc=await PDFLib.PDFDocument.create();
          const font=await doc.embedFont(PDFLib.StandardFonts.Helvetica);
          const page=doc.addPage([400,300]);
          page.drawText('Project Application / 2026',{x:40,y:265,size:16,font:font});
          const form=doc.getForm();
          const nameField=form.createTextField('applicant.name');
          nameField.setText(''); nameField.addToPage(page,{x:40,y:220,width:200,height:24});
          const agree=form.createCheckBox('agree.terms');
          agree.addToPage(page,{x:40,y:180,width:16,height:16});
          const plan=form.createDropdown('plan.tier');
          plan.addOptions(['free','pro','team']); plan.addToPage(page,{x:40,y:130,width:120,height:24});
          const out=await doc.save();
          printJSON({pdf:__b64(out)});
          function __b64(u){const c='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';let s='';for(let i=0;i<u.length;i+=3){const a=u[i],b=i+1<u.length?u[i+1]:null,d=i+2<u.length?u[i+2]:null;s+=c[a>>2]+c[((a&3)<<4)|(b===null?0:b>>4)]+(b===null?'=':c[((b&15)<<2)|(d===null?0:d>>6)])+(d===null?'=':c[d&63]);}return s;}
        })();
        """#
        let outcome = await service.run(ScriptExecutionRequest(script: script, timeout: 30), cancellation: nil)
        guard case .ok(let resultJSON, _, _, _, _, _) = outcome, let resultJSON,
              let object = try JSONSerialization.jsonObject(with: Data(resultJSON.utf8)) as? Object,
              let encoded = object["pdf"] as? String,
              let data = Data(base64Encoded: encoded) else {
            throw FloeError.internalError("form fixture could not be created")
        }
        return data
    }

    /// Creates a searchable multi-page PDF with real text and a non-zero
    /// media-box origin so coordinate normalization is genuinely exercised.
    private static func makeTextPDF(marker: String, rotateFirstPage: Bool = false) throws -> Data {
        // One CGContext owns both pages: cross-document PDFPage insertion can
        // make PDFKit rebuild CJK ToUnicode maps to Kangxi radical code points.
        var box = CGRect(x: 10, y: 20, width: 400, height: 300)
        let pageData = NSMutableData()
        let context = CGContext(consumer: CGDataConsumer(data: pageData)!, mediaBox: &box, [
            kCGPDFContextMediaBox: withUnsafeBytes(of: box) { Data($0) } as CFData
        ] as CFDictionary)!
        for index in 0..<2 {
            context.beginPDFPage(nil)
            let string = "\(marker) page \(index + 1) — 项目条款"
            let attributed = NSAttributedString(string: string, attributes: [.font: UIFont.systemFont(ofSize: 16)])
            let line = CTLineCreateWithAttributedString(attributed)
            context.textPosition = CGPoint(x: 40, y: 250)
            CTLineDraw(line, context)
            context.endPDFPage()
        }
        context.closePDF()
        let document = try #require(PDFDocument(data: pageData as Data))
        if rotateFirstPage { document.page(at: 0)!.rotation = 90 }
        let data = try #require(document.dataRepresentation())
        let check = try #require(PDFDocument(data: data))
        #expect((check.page(at: 0)?.string ?? "").contains("项目条款"))
        return data
    }

    private struct WorkspaceFixture {
        let environment: AppEnvironment
        let center: WorkspaceCenter
        let scope: WorkspaceFileActionScope
        let conversationID: UUID
        let root: URL
    }

    private func openWorkspace(_ title: String, archived: Bool = true) async throws -> WorkspaceFixture {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        let id = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(.init(id: id, title: title, createdAt: now, updatedAt: now))
        _ = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: id, title: title)
        if archived { try await environment.conversationStore.setArchived(id: id, archived: true) }
        try await center.openTaskWorkspace(conversationID: id)
        let scope = try WorkspaceFileActionScope(center: center)
        return WorkspaceFixture(environment: environment, center: center, scope: scope, conversationID: id, root: scope.root)
    }

    private func closeWorkspace(_ fixture: WorkspaceFixture, extraConversations: [UUID] = []) async {
        ComposerDraftStore.shared.clear(conversationID: fixture.conversationID)
        fixture.center.closeCurrentWorkspace()
        for id in [fixture.conversationID] + extraConversations {
            ComposerDraftStore.shared.clear(conversationID: id)
            try? await fixture.environment.conversationStore.deleteConversation(id: id)
        }
        try? FileManager.default.removeItem(at: fixture.root)
    }

    private func toolContext(conversationID: UUID, name: String, root: URL? = nil,
                             grant: Bool = true, temporary: Bool = false) async throws -> ToolContext {
        let environment = FloeAgentApp.liveEnvironment
        let run = UUID()
        try await environment.runStore.saveRun(.init(id: run, conversationID: conversationID,
            state: "executing", goal: "Verify PDF copy tools", startedAt: Date()))
        var context = ToolContext(runID: run, toolCallID: UUID().uuidString,
            approvalGrantID: grant ? UUID() : nil,
            allowedToolNames: StudioPDFTools.names.union(StudioCoordinator.names),
            workspaceRootURL: root, cancellation: CancellationToken(), conversationID: conversationID,
            temporaryReadOnly: temporary,
            frozenEffectiveCatalogNames: StudioPDFTools.names.union(StudioCoordinator.names))
        context.executionToolName = name
        return context
    }

    /// Exercise the installed app runner, schema decoding, tool routing and
    /// JSON receipt exactly as an assistant call does. Never register a test
    /// substitute or inject a test-specific form processor.
    private func executeCopy(_ name: String, _ arguments: Object, context: ToolContext) async throws -> StudioPDFCopyReceipt {
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        try #require(runner.isAvailable())
        let json = try JSONSerialization.data(withJSONObject: arguments)
        try runner.validateArguments(json)
        var invocation = context
        invocation.toolCallID = UUID().uuidString
        invocation.executionToolName = name
        let output = try await runner.execute(argumentsJSON: json, context: invocation)
        let data = Data((output.capturedOutput ?? output.summary).utf8)
        return try JSONDecoder().decode(StudioPDFCopyReceipt.self, from: data)
    }

    // MARK: - Selection capture and geometry

    @Test func selectionCaptureNormalizesRotatedPageAndBoundsContext() async throws {
        let marker = "Sel-\(UUID().uuidString.prefix(6))"
        let data = try Self.makeTextPDF(marker: marker, rotateFirstPage: true)
        let digest = FloeDigest.sha256Hex(data)
        let document = try #require(PDFDocument(data: data))
        let page = try #require(document.page(at: 0))
        #expect(page.rotation == 90)
        let text = try #require(page.string)
        let range = try #require(text.range(of: marker))
        let nsRange = NSRange(range, in: text)
        let selection = try #require(page.selection(for: nsRange))
        let captured = try StudioPDFSelection.capture(selection: selection, in: document, sourceSHA256: digest)
        #expect(captured.page == 1)
        #expect(captured.pageCount == 2)
        #expect(captured.text.contains(marker))
        #expect(!captured.isWholePage)
        #expect(captured.pageRotation == 90)
        #expect(captured.bounds.count == 4)
        let box = page.bounds(for: .mediaBox)
        #expect(captured.bounds[0] >= 0 && captured.bounds[1] >= 0)
        #expect(captured.bounds[0] + captured.bounds[2] <= box.width + 0.01)
        #expect(captured.bounds[1] + captured.bounds[3] <= box.height + 0.01)

        let json = try captured.contextJSON(relativePath: "Docs/合同.pdf", projectID: nil)
        let object = try #require(JSONSerialization.jsonObject(with: json) as? Object)
        #expect(object["kind"] as? String == "pdf_selection")
        #expect(object["path"] as? String == "Docs/合同.pdf")
        #expect(object["page"] as? Int == 1)
        #expect(object["source_sha256"] as? String == digest)
        #expect((object["selected_text"] as? String)?.contains(marker) == true)
        #expect((object["authority"] as? String)?.contains("context data only") == true)

        // Multi-byte truncation never splits a UTF-8 scalar.
        let long = String(repeating: "汉a", count: 20_000)
        let (bounded, truncated) = StudioPDFSelection.boundedUTF8(long, limit: 1024)
        #expect(truncated)
        #expect(bounded.utf8.count <= 1024)
        #expect(long.hasPrefix(bounded))

        // Out-of-page bounds and empty selections fail closed.
        #expect(throws: StudioPDFError.self) {
            _ = try StudioPDFGeometry.absoluteRect([0, 0, 500, 100], on: page)
        }
        let empty = PDFSelection(document: document)
        #expect(throws: StudioPDFError.self) {
            _ = try StudioPDFSelection.capture(selection: empty, in: document, sourceSHA256: digest)
        }
    }

    // MARK: - Reader session, annotation copy and reopen

    @Test func nonEmptyWorkspacePDFAnnotatedCopyReopensWithOriginalUntouched() async throws {
        let fixture = try await openWorkspace("PDF 批注副本")
        let marker = "Note-\(UUID().uuidString.prefix(6))"
        var openedCopies: [StudioPDFCopyDestination] = []
        do {
            let originalData = try Self.makeTextPDF(marker: marker)
            let originalSHA = FloeDigest.sha256Hex(originalData)
            let relative = "资料/协议.pdf"
            let service = try #require(fixture.center.fileService)
            let originalURL = try service.guardResolver.resolve(relative)
            try FileManager.default.createDirectory(at: originalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try originalData.write(to: originalURL, options: .withoutOverwriting)

            let reader = PDFReadingSession()
            await reader.load(originalURL, force: true, validateRead: {
                guard fixture.center.currentWorkspace?.id == fixture.scope.workspaceID else { throw StudioPDFError.unauthorized }
            })
            #expect(reader.error == nil)
            #expect(reader.document?.pageCount == 2)
            #expect(reader.sourceSHA256 == originalSHA)
            reader.searchVisible = true
            reader.searchQuery = marker
            reader.beginSearch()
            for _ in 0..<40 {
                if reader.searchCount > 0 || !reader.searchBusy { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(reader.searchCount >= 1)

            var host = StudioPDFHostContext(
                environment: fixture.environment, center: fixture.center,
                relativePath: relative, workspaceID: fixture.scope.workspaceID,
                conversationID: fixture.conversationID,
                validateRead: { try fixture.scope.validate(fixture.center) },
                validateWrite: { try fixture.scope.validate(fixture.center) },
                onOpenCopy: { openedCopies.append($0) })
            let page = try #require(reader.document?.page(at: 0))
            let pageCapture = try StudioPDFSelection.capturePage(page, in: try #require(reader.document), sourceSHA256: originalSHA)
            let destination = try await StudioPDFReaderWorkflow.createAnnotatedCopy(
                url: originalURL, host: host, center: fixture.center, environment: fixture.environment,
                annotations: [
                    .init(kind: .highlight, page: 1, bounds: [30, 235, 220, 24], text: "重点条款"),
                    .note(on: pageCapture, text: "请复核第 1 页"),
                    .init(kind: .freeText, page: 2, bounds: [40, 120, 200, 40], text: "已阅 \(marker)")
                ])
            guard case .workspace(let copyPath) = destination else {
                Issue.record("Expected a workspace copy")
                return
            }
            #expect(copyPath == "资料/协议-annotated.pdf")
            #expect(openedCopies.isEmpty)
            let openedURL = try StudioPDFReaderWorkflow.openCopy(destination, host: host, center: fixture.center)
            #expect(openedCopies == [destination])
            #expect(try Data(contentsOf: originalURL) == originalData)
            #expect(FloeDigest.sha256Hex(try Data(contentsOf: originalURL)) == originalSHA)

            // Reopen the copy through the real reader session.
            let copyURL = try #require(openedURL)
            let expectedCopyURL = try service.guardResolver.resolve(copyPath)
            #expect(copyURL == expectedCopyURL)
            let reopened = PDFReadingSession()
            await reopened.load(copyURL, force: true)
            #expect(reopened.error == nil)
            let reopenedDoc = try #require(reopened.document)
            #expect(reopenedDoc.pageCount == 2)
            #expect(reopenedDoc.page(at: 0)?.annotations.count == 2)
            #expect(reopenedDoc.page(at: 1)?.annotations.count == 1)
            #expect(reopenedDoc.page(at: 0)?.annotations.contains { $0.contents == "请复核第 1 页" } == true)
            #expect(reopenedDoc.page(at: 1)?.annotations.contains { $0.contents == "已阅 \(marker)" } == true)
            #expect((reopenedDoc.page(at: 0)?.string ?? "").contains(marker))
            #expect(reopened.sourceSHA256 != originalSHA)

            // The registered assistant action must allocate a distinct sibling
            // after the reader copy and preserve the original and first copy.
            let firstCopy = try Data(contentsOf: copyURL)
            let context = try await toolContext(conversationID: fixture.conversationID,
                                               name: StudioPDFTools.annotateName, root: fixture.scope.root)
            let annotations: [Object] = [
                ["kind": "note", "page": 1, "bounds": [30, 220, 80, 30], "text": "Registered \(marker)"],
                ["kind": "square", "page": 2, "bounds": [40, 110, 100, 40]]
            ]
            let receipt = try await executeCopy(StudioPDFTools.annotateName,
                ["inputPath": relative, "expectedSHA256": originalSHA, "annotations": annotations], context: context)
            let registeredPath = try #require(receipt.outputPath)
            #expect(registeredPath == "资料/协议-annotated-2.pdf")
            #expect(receipt.sourceSHA256 == originalSHA && receipt.originalPreserved)
            #expect(receipt.annotationCount == 2 && receipt.applied == ["note@1", "square@2"])
            let registeredURL = try service.guardResolver.resolve(registeredPath)
            let registeredBytes = try Data(contentsOf: registeredURL)
            #expect(receipt.sha256 == FloeDigest.sha256Hex(registeredBytes) && receipt.byteCount == registeredBytes.count)
            let registeredReader = PDFReadingSession()
            await registeredReader.load(registeredURL, force: true)
            #expect(registeredReader.error == nil && registeredReader.sourceSHA256 == receipt.sha256)
            let registeredDoc = try #require(registeredReader.document)
            #expect(registeredDoc.pageCount == 2 && receipt.pageCount == 2)
            #expect(registeredDoc.page(at: 0)?.annotations.contains { $0.contents == "Registered \(marker)" } == true)
            #expect(registeredDoc.page(at: 1)?.annotations.count == 1)
            #expect(try Data(contentsOf: copyURL) == firstCopy)

            // The reader can also create another copy of the first copy.
            host = host.forCopy(destination)
            let second = try await StudioPDFReaderWorkflow.createAnnotatedCopy(
                url: copyURL, host: host, center: fixture.center, environment: fixture.environment,
                annotations: [.init(kind: .square, page: 1, bounds: [20, 40, 80, 60])])
            #expect(second == .workspace(path: "资料/协议-annotated-annotated.pdf"))
            #expect(try Data(contentsOf: originalURL) == originalData)
            await closeWorkspace(fixture)
        } catch {
            await closeWorkspace(fixture)
            throw error
        }
    }

    @Test func copyRefusesOverwriteStaleRevisionLockedSignedAndRevokedAccess() async throws {
        let fixture = try await openWorkspace("PDF 拒绝覆盖")
        do {
            let data = try Self.makeTextPDF(marker: "Guard")
            let service = try #require(fixture.center.fileService)
            let originalURL = try service.guardResolver.resolve("a.pdf")
            try data.write(to: originalURL, options: .withoutOverwriting)
            let existingURL = try service.guardResolver.resolve("a-annotated.pdf")
            try Data("keep-existing".utf8).write(to: existingURL, options: .withoutOverwriting)
            let context = try await toolContext(conversationID: fixture.conversationID, name: StudioPDFTools.annotateName, root: fixture.scope.root)

            let notes: [Object] = [["kind": "note", "page": 1, "bounds": [10, 10, 20, 20], "text": "x"]]
            let arguments: Object = ["inputPath": "a.pdf", "annotations": notes]
            var stale = arguments
            stale["expectedSHA256"] = String(repeating: "0", count: 64)
            await #expect(throws: StudioPDFError.revisionChanged) {
                _ = try await executeCopy(StudioPDFTools.annotateName, stale, context: context)
            }

            // Explicit same-path and existing-path outputs are refused.
            #expect(throws: StudioPDFError.self) {
                _ = try StudioPDFCopyService.workspaceDestination(inputPath: "a.pdf", requested: "a.pdf", tag: "annotated", root: fixture.scope.root, context: context)
            }
            #expect(throws: StudioPDFError.self) {
                _ = try StudioPDFCopyService.workspaceDestination(inputPath: "a.pdf", requested: "a-annotated.pdf", tag: "annotated", root: fixture.scope.root, context: context)
            }
            let next = try StudioPDFCopyService.workspaceDestination(inputPath: "a.pdf", requested: nil, tag: "annotated", root: fixture.scope.root, context: context)
            #expect(next.path == "a-annotated-2.pdf")

            // Stale revision digest is refused before any mutation.
            await #expect(throws: StudioPDFError.self) {
                _ = try await StudioPDFAnnotationCopy.build(input: data, expectedSHA256: String(repeating: "0", count: 64),
                    annotations: [.init(kind: .note, page: 1, bounds: [10, 10, 20, 20], text: "x")])
            }

            // Locked PDFs cannot be read for assistant capture or copied.
            let lockOptions: [PDFDocumentWriteOption: Any] = [
                .userPasswordOption: "secret", .ownerPasswordOption: "owner-secret"
            ]
            let lockedData = try #require(PDFDocument(data: data)?.dataRepresentation(options: lockOptions))
            await #expect(throws: StudioPDFError.self) {
                _ = try await StudioPDFAnnotationCopy.build(input: lockedData,
                    annotations: [.init(kind: .note, page: 1, bounds: [10, 10, 20, 20], text: "x")])
            }
            try lockedData.write(to: originalURL, options: .atomic)
            await #expect(throws: StudioPDFError.self) {
                _ = try await executeCopy(StudioPDFTools.annotateName, arguments, context: context)
            }
            let lockedReader = PDFReadingSession()
            await lockedReader.load(originalURL, force: true)
            #expect(lockedReader.locked)
            #expect(throws: StudioPDFError.self) { _ = try lockedReader.currentCapture() }

            // Signature widgets are treated as signed documents.
            let signedDoc = try #require(PDFDocument(data: data))
            let signedData = try withPDFExceptionGuard { () throws -> Data in
                let widget = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 100, height: 30), forType: .widget, withProperties: nil)
                widget.widgetFieldType = .signature
                signedDoc.page(at: 0)!.addAnnotation(widget)
                return try #require(signedDoc.dataRepresentation())
            }
            await #expect(throws: StudioPDFError.self) {
                _ = try await StudioPDFAnnotationCopy.build(input: signedData,
                    annotations: [.init(kind: .note, page: 1, bounds: [10, 10, 20, 20], text: "x")])
            }

            try signedData.write(to: originalURL, options: .atomic)
            await #expect(throws: StudioPDFError.signedDocument) {
                _ = try await executeCopy(StudioPDFTools.annotateName, arguments, context: context)
            }

            // Revoked host write access blocks before any copy is created.
            try Data(data).write(to: originalURL, options: .atomic)
            let revoked = StudioPDFHostContext(
                environment: fixture.environment, center: fixture.center,
                relativePath: "a.pdf", workspaceID: fixture.scope.workspaceID,
                validateRead: {}, validateWrite: { throw StudioPDFError.unauthorized })
            await #expect(throws: StudioPDFError.self) {
                _ = try await StudioPDFReaderWorkflow.createAnnotatedCopy(
                    url: originalURL, host: revoked, center: fixture.center, environment: fixture.environment,
                    annotations: [.init(kind: .note, page: 1, bounds: [10, 10, 20, 20], text: "x")])
            }
            // Temporary read-only runs may not write copies either.
            let temporary = try await toolContext(conversationID: fixture.conversationID, name: StudioPDFTools.annotateName,
                                                  root: fixture.scope.root, temporary: true)
            await #expect(throws: FloeError.self) {
                _ = try await executeCopy(StudioPDFTools.annotateName, arguments, context: temporary)
            }
            #expect(try Data(contentsOf: existingURL) == Data("keep-existing".utf8))
            #expect(!FileManager.default.fileExists(atPath: service.guardResolver.rootURL.appendingPathComponent("a-annotated-2.pdf").path))
            await closeWorkspace(fixture)
        } catch {
            await closeWorkspace(fixture)
            throw error
        }
    }

    // MARK: - Form-fill copy via existing document.pdf.fillForm

    @Test func formFillCopyReusesFillFormEngineAndReopensVerifiedValues() async throws {
        let fixture = try await openWorkspace("PDF 填表副本")
        do {
            let service = try #require(fixture.center.fileService)
            let formData = try await Self.makeFormPDF(service: JavaScriptExecutionService())
            let formURL = try service.guardResolver.resolve("Forms/apply.pdf")
            try FileManager.default.createDirectory(at: formURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try formData.write(to: formURL, options: .withoutOverwriting)
            let originalSHA = FloeDigest.sha256Hex(formData)
            let fields = try PDFKitGate.run { StudioPDFFormField.inspect(in: try #require(PDFDocument(data: formData))) }
            #expect(Set(fields.map(\.name)).isSuperset(of: ["applicant.name", "agree.terms", "plan.tier"]))

            let context = try await toolContext(conversationID: fixture.conversationID, name: StudioPDFTools.fillFormName, root: fixture.scope.root)
            let args: Object = [
                "inputPath": "Forms/apply.pdf", "expectedSHA256": originalSHA,
                "fills": #"{"applicant.name":"Zhang San","agree.terms":true,"plan.tier":"pro","missing.field":"x"}"#
            ]
            var stale = args
            stale["expectedSHA256"] = String(repeating: "0", count: 64)
            await #expect(throws: StudioPDFError.revisionChanged) {
                _ = try await executeCopy(StudioPDFTools.fillFormName, stale, context: context)
            }
            let receipt = try await executeCopy(StudioPDFTools.fillFormName, args, context: context)
            #expect(receipt.sourceSHA256 == originalSHA && receipt.pageCount == 1)
            #expect(receipt.outputPath == "Forms/apply-filled.pdf")
            #expect(receipt.applied == ["agree.terms", "applicant.name", "plan.tier"])
            #expect(receipt.skipped == ["missing.field:missing"])
            #expect(receipt.originalPreserved)
            #expect(try Data(contentsOf: formURL) == formData)
            #expect(FloeDigest.sha256Hex(try Data(contentsOf: formURL)) == originalSHA)

            // Reopen the filled copy in the real reader and widget verifier.
            let filledURL = try service.guardResolver.resolve("Forms/apply-filled.pdf")
            let reader = PDFReadingSession()
            await reader.load(filledURL, force: true)
            #expect(reader.error == nil)
            let firstFilled = try Data(contentsOf: filledURL)
            #expect(reader.sourceSHA256 == receipt.sha256 && receipt.sha256 == FloeDigest.sha256Hex(firstFilled))
            #expect(receipt.byteCount == firstFilled.count)
            let verified = try StudioPDFFillVerifier.verifyCopy(
                data: firstFilled,
                expected: ["applicant.name": .text("Zhang San"), "agree.terms": .checked(true), "plan.tier": .text("pro")])
            #expect(verified.pageCount == 1)
            #expect(verified.fields.first { $0.name == "applicant.name" }?.value == "Zhang San")
            #expect((reader.document?.page(at: 0)?.string ?? "").contains("Project Application"))

            // Invalid dropdown option is skipped and left unchanged while the
            // checkbox still applies and verifies on reopen.
            let optionReceipt = try await executeCopy(StudioPDFTools.fillFormName, [
                "inputPath": "Forms/apply.pdf", "outputPath": "Forms/apply-partial.pdf",
                "expectedSHA256": originalSHA, "fills": #"{"agree.terms":true,"plan.tier":"enterprise"}"#
            ], context: context)
            #expect(optionReceipt.applied == ["agree.terms"])
            #expect(optionReceipt.skipped == ["plan.tier:invalidValue"])
            let partialData = try Data(contentsOf: service.guardResolver.resolve("Forms/apply-partial.pdf"))
            _ = try StudioPDFFillVerifier.verifyCopy(data: partialData,
                expected: ["agree.terms": .checked(true), "plan.tier": .text("")])

            // pdf-lib's default WinAnsi form font cannot encode CJK on save:
            // the fill fails closed, leaves no partial copy and keeps the original.
            await #expect(throws: FloeError.self) {
                _ = try await executeCopy(StudioPDFTools.fillFormName, [
                    "inputPath": "Forms/apply.pdf", "outputPath": "Forms/apply-cjk.pdf",
                    "expectedSHA256": originalSHA, "fills": #"{"applicant.name":"张三","agree.terms":true}"#
                ], context: context)
            }
            #expect(!FileManager.default.fileExists(atPath: try service.guardResolver.resolve("Forms/apply-cjk.pdf").path))

            // When every requested field is skipped, no unchanged copy is kept.
            await #expect(throws: StudioPDFError.self) {
                _ = try await executeCopy(StudioPDFTools.fillFormName, [
                    "inputPath": "Forms/apply.pdf", "outputPath": "Forms/apply-none.pdf",
                    "expectedSHA256": originalSHA, "fills": #"{"missing.field":"x"}"#
                ], context: context)
            }
            #expect(!FileManager.default.fileExists(atPath: try service.guardResolver.resolve("Forms/apply-none.pdf").path))
            #expect(try Data(contentsOf: formURL) == formData)

            // Reader workflow writes a second filled copy without overwriting the first.
            let host = StudioPDFHostContext(
                environment: fixture.environment, center: fixture.center,
                relativePath: "Forms/apply.pdf", workspaceID: fixture.scope.workspaceID,
                validateRead: { try fixture.scope.validate(fixture.center) },
                validateWrite: { try fixture.scope.validate(fixture.center) })
            let second = try await StudioPDFReaderWorkflow.createFilledCopy(
                url: formURL, host: host, center: fixture.center, environment: fixture.environment,
                fillsJSON: #"{"applicant.name":"Li Si","agree.terms":false,"plan.tier":"team"}"#)
            #expect(second == .workspace(path: "Forms/apply-filled-2.pdf"))
            let secondData = try Data(contentsOf: service.guardResolver.resolve("Forms/apply-filled-2.pdf"))
            _ = try StudioPDFFillVerifier.verifyCopy(data: secondData,
                expected: ["applicant.name": .text("Li Si"), "agree.terms": .checked(false), "plan.tier": .text("team")])
            #expect(try Data(contentsOf: formURL) == formData)
            #expect(try Data(contentsOf: filledURL) == firstFilled)
            await closeWorkspace(fixture)
        } catch {
            await closeWorkspace(fixture)
            throw error
        }
    }

    // MARK: - Space .document PDF copy and assistant staging

    @Test func spaceLibraryPDFCopyCreatesIndependentFileAndSurvivesReopen() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let service = PersonalContentService.shared
        let library = try await service.library()
        let marker = "Space-\(UUID().uuidString.prefix(6))"
        let staging = try PortableWorkArchive.staging()
        var records: [PersonalContentRecord] = []
        var conversations: [UUID] = []
        var stranger: WorkspaceFixture?
        func cleanup() async {
            if let stranger { await closeWorkspace(stranger) }
            for id in conversations { ComposerDraftStore.shared.clear(conversationID: id); try? await environment.conversationStore.deleteConversation(id: id) }
            for record in records { _ = try? await library.softDelete(record) }
            try? FileManager.default.removeItem(at: staging)
        }
        do {
            let sourceURL = staging.appendingPathComponent("合同.pdf")
            try Self.makeTextPDF(marker: marker).write(to: sourceURL, options: .withoutOverwriting)
            let original = try await service.importFile(sourceURL, folders: [])
            records.append(original)
            let originalFile = try await service.originalFile(original.id)
            let originalBytes = try Data(contentsOf: originalFile)
            let assistant = try await environment.studioCoordinator.assistant(for: original)
            conversations.append(assistant)

            let context = try await toolContext(conversationID: assistant, name: StudioPDFTools.annotateName)
            let notes: [Object] = [["kind": "note", "page": 1, "bounds": [30, 220, 200, 30], "text": "空间批注 \(marker)"]]
            let args: Object = ["projectID": original.id.uuidString, "title": "合同批注副本",
                                "expectedSHA256": FloeDigest.sha256Hex(originalBytes), "annotations": notes]
            let receipt = try await executeCopy(StudioPDFTools.annotateName, args, context: context)
            #expect(receipt.sourceSHA256 == FloeDigest.sha256Hex(originalBytes) && receipt.originalPreserved)
            let copyID = try #require(receipt.projectID)
            records.append(try await library.resolve(copyID).record)
            #expect(copyID != original.id)
            #expect(receipt.openURL == "floe://work/" + copyID.uuidString.lowercased())
            #expect(try Data(contentsOf: originalFile) == originalBytes)

            // Reopen the new Space file from disk and verify both text and note.
            let copyFile = try await service.originalFile(copyID)
            let reader = PDFReadingSession()
            await reader.load(copyFile, force: true)
            #expect(reader.error == nil)
            #expect(reader.document?.page(at: 0)?.annotations.contains { $0.contents == "空间批注 \(marker)" } == true)
            #expect((reader.document?.page(at: 0)?.string ?? "").contains(marker))

            // An unrelated conversation cannot read or annotate the Space original.
            let other = try await openWorkspace("陌生任务")
            stranger = other
            let strangerContext = try await toolContext(conversationID: other.conversationID, name: StudioPDFTools.annotateName)
            await #expect(throws: (any Error).self) {
                _ = try await executeCopy(StudioPDFTools.annotateName, args, context: strangerContext)
            }
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    @Test func firstOpenWithoutActiveChatBindsOnlyToPDFWorkspace() async throws {
        let fixture = try await openWorkspace("PDF assistant without chat")
        var created: [UUID] = []
        do {
            let host = StudioPDFHostContext(
                environment: fixture.environment, center: fixture.center,
                relativePath: "first.pdf", workspaceID: fixture.scope.workspaceID,
                conversationID: nil, validateRead: { try fixture.scope.validate(fixture.center) })
            let id = try await StudioPDFReaderWorkflow.resolveAssistant(
                host: host, center: fixture.center, environment: fixture.environment)
            created.append(id)
            #expect(id != fixture.conversationID)
            let owner = try await SQLiteWorkspaceStore(database: fixture.environment.database).workspaceID(conversationID: id)
            #expect(owner == fixture.scope.workspaceID)
            let reopened = try await StudioPDFReaderWorkflow.resolveAssistant(
                host: host, center: fixture.center, environment: fixture.environment)
            #expect(reopened == id)
            await closeWorkspace(fixture, extraConversations: created)
        } catch {
            await closeWorkspace(fixture, extraConversations: created)
            throw error
        }
    }

    @Test func assistantStagesSelectionAndPageSnapshotWithoutAutoSending() async throws {
        // The workspace assistant reuses a live, unarchived task only.
        let fixture = try await openWorkspace("PDF 助手暂存", archived: false)
        do {
            let data = try Self.makeTextPDF(marker: "AskAssistant")
            let service = try #require(fixture.center.fileService)
            let url = try service.guardResolver.resolve("brief.pdf")
            try data.write(to: url, options: .withoutOverwriting)
            let digest = FloeDigest.sha256Hex(data)
            let document = try #require(PDFDocument(data: data))
            let page = try #require(document.page(at: 0))
            let text = try #require(page.string)
            let range = try #require(text.range(of: "AskAssistant"))
            let selection = try #require(page.selection(for: NSRange(range, in: text)))
            let capture = try StudioPDFSelection.capture(selection: selection, in: document, sourceSHA256: digest)
            let image = try StudioPDFPageSnapshot.jpeg(page: page)
            #expect(!image.isEmpty)

            let store = ComposerDraftStore.shared
            _ = store.save(text: "请解释这段条款", conversationID: fixture.conversationID)
            let host = StudioPDFHostContext(
                environment: fixture.environment, center: fixture.center,
                relativePath: "brief.pdf", workspaceID: fixture.scope.workspaceID,
                conversationID: fixture.conversationID,
                validateRead: { try fixture.scope.validate(fixture.center) })
            try #require(fixture.center.workspaceID(for: fixture.conversationID) == fixture.scope.workspaceID)
            let runsBefore = try await fixture.environment.runStore.nonTerminalRuns().count
            let target = try await StudioPDFReaderWorkflow.askAssistant(
                capture: capture, pageImage: image, host: host, center: fixture.center, environment: fixture.environment)
            #expect(target == fixture.conversationID)
            #expect(store.text(for: target) == "请解释这段条款")
            let attachments = store.attachments(for: target)
            #expect(attachments.count == 2)
            let jsonAttachment = try #require(attachments.first { $0.uti == "public.json" })
            let stagedURL = try fixture.environment.filesCenter.resolveURL(for: jsonAttachment)
            let stagedData = try Data(contentsOf: stagedURL)
            #expect(FloeDigest.sha256Hex(stagedData) == jsonAttachment.sha256)
            let object = try #require(JSONSerialization.jsonObject(with: stagedData) as? Object)
            #expect(object["kind"] as? String == "pdf_selection")
            #expect(object["path"] as? String == "brief.pdf")
            #expect((object["selected_text"] as? String) == "AskAssistant")
            // Reopening resolves the SAME durable PDF assistant conversation.
            let resolved = try await StudioPDFReaderWorkflow.resolveAssistant(host: host, center: fixture.center, environment: fixture.environment)
            #expect(resolved == target)
            #expect(DrawingAssistantConversationStore.shared.conversationID(
                workspaceID: fixture.scope.workspaceID, relativePath: "brief.pdf") == target)
            let runsAfter = try await fixture.environment.runStore.nonTerminalRuns().count
            #expect(runsAfter == runsBefore)
            await closeWorkspace(fixture)
        } catch {
            await closeWorkspace(fixture)
            throw error
        }
    }

    @Test func bilingualCopyCoversErrorsAndAnnotationKinds() {
        let suiteName = "Studio19PDFTests.\(UUID().uuidString)"
        let standard = UserDefaults(suiteName: suiteName + ".standard")!
        let shared = UserDefaults(suiteName: suiteName)!
        defer {
            standard.removePersistentDomain(forName: suiteName + ".standard")
            shared.removePersistentDomain(forName: suiteName)
            _ = FloeL10n.bootstrap()
        }
        _ = FloeL10n.setPreference(rawValue: "zhHans", standardDefaults: standard, suiteDefaults: shared, arguments: [])
        #expect(StudioPDFError.samePath.errorDescription?.contains("不能覆盖") == true)
        #expect(StudioPDFAnnotationKind.highlight.displayName == "高亮")
        _ = FloeL10n.setPreference(rawValue: "en", standardDefaults: standard, suiteDefaults: shared, arguments: [])
        #expect(StudioPDFError.samePath.errorDescription?.contains("never overwritten") == true)
        #expect(StudioPDFAnnotationKind.highlight.displayName == "Highlight")
    }
}
#endif
