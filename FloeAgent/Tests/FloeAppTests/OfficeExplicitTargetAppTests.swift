#if canImport(UIKit)
import Foundation
import Testing
import ZIPFoundation
import FloeCore
import FloeDocuments
import FloeTools
@testable import FloeApp

@Suite("FloeApp.OfficeExplicitTargets")
@MainActor
struct OfficeExplicitTargetAppTests {
    @Test("exact sheet/range bridge sends native part selection before the range and engine operation")
    func bridgePlan() throws {
        let target = OfficeExplicitTarget(baseSHA256: String(repeating: "a", count: 64), member: "xl/worksheets/sheet7.xml", sheetName: "Actual Sheet", sheetIndex: 2)
        let raw = try OfficeCommandBridge.requestJSON([.explicit(.excelAutoFilter(target, range: "B2:C5"))])
        let object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        let commands = object?["commands"] as? [[String: Any]], steps = commands?.first?["steps"] as? [[String: Any]]
        #expect(steps?.first?["kind"] as? String == "selectPart")
        #expect(steps?.first?["index"] as? Int == 2)
        #expect(steps?[1]["name"] as? String == ".uno:GoToCell")
        #expect(steps?[2]["name"] as? String == ".uno:DataFilterAutoFilter")
    }
    @Test("package-prepared exact paragraph edits cannot masquerade as an empty successful native dispatch")
    func rejectUnpreparedDispatch() {
        let target = OfficeExplicitTarget(baseSHA256: String(repeating: "a", count: 64), member: "word/document.xml", paragraphIndex: 0)
        #expect(throws: (any Error).self) { try OfficeCommandBridge.requestJSON([.explicit(.wordAlignment(target, .left))]) }
    }
    @Test("saved-package proposal supports an exact range plus workbook recalculation without a visible editor")
    func savedProposal() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("office-proposal-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("data.xlsx")
        try OfficeDocumentBuilder.createWorkbook(at: source, sheets: [.init(name: "First", rows: [["999"]]), .init(name: "Target", rows: [["2", "20"], ["1", "10"]])])
        let manifest = try OfficeExplicitTargets.read(url: source)
        let commands: [OfficeEngineCommand] = [.explicit(.excelSort(manifest.sheets[1], range: "A1:B2", ascending: true)), .excelRecalculate]
        let center = OfficeCommandCenter()
        let access = OfficeCommandAccess(environmentID: nil, workspacePath: dir.path, ownerKind: "workspace", ownerID: nil)
        let proposal = try await center.prepareProposal(documentID: "data.xlsx", baseSHA256: manifest.baseSHA256, summary: "Exact target", commandsJSON: OfficeCommandCodec.encode(commands), access: access)
        try await center.storeProposal(proposal)
        #expect(proposal.selectionFingerprint == nil)
        #expect(try await center.loadProposal(id: proposal.id, access: access) == proposal)
        await #expect(throws: (any Error).self) { try await center.apply(proposal: proposal, grantID: "invented", requestID: "wrong-route", access: access) }
    }

    @Test("saved-copy live binding admits clean recalculation but never exact targets, dirty or stale sessions")
    func savedCopyLiveBindingPolicy() {
        let sha = String(repeating: "b", count: 64)
        let target = OfficeExplicitTarget(baseSHA256: sha, member: "xl/worksheets/sheet1.xml", sheetName: "Sheet1", sheetIndex: 0)
        #expect(OfficeSavedCopyLiveBinding.canBind(commands: [.excelRecalculate], editable: true, unsavedChanges: false, liveSHA256: sha.uppercased(), baseSHA256: sha))
        #expect(!OfficeSavedCopyLiveBinding.canBind(commands: [.excelRecalculate], editable: false, unsavedChanges: false, liveSHA256: sha, baseSHA256: sha))
        #expect(!OfficeSavedCopyLiveBinding.canBind(commands: [.excelRecalculate], editable: true, unsavedChanges: true, liveSHA256: sha, baseSHA256: sha))
        #expect(!OfficeSavedCopyLiveBinding.canBind(commands: [.excelRecalculate], editable: true, unsavedChanges: false, liveSHA256: String(repeating: "c", count: 64), baseSHA256: sha))
        #expect(!OfficeSavedCopyLiveBinding.canBind(commands: [.explicit(.excelSort(target, range: "A1:B2", ascending: true)), .excelRecalculate], editable: true, unsavedChanges: false, liveSHA256: sha, baseSHA256: sha))
    }

    @Test("assistant export confines Word, Excel and PowerPoint copies inside the workspace and never overwrites different bytes")
    func exportConfinesDestinationToWorkspace() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("office-export-guard-\(UUID())")
        let root = parent.appendingPathComponent("workspace")
        let outside = parent.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked-out"), withDestinationURL: outside)

        let word = root.appendingPathComponent("report.docx")
        let book = root.appendingPathComponent("budget.xlsx")
        let deck = root.appendingPathComponent("slides.pptx")
        try OfficeDocumentBuilder.createWord(at: word, title: "Report", paragraphs: ["Keep original"])
        try OfficeDocumentBuilder.createWorkbook(at: book, sheets: [.init(name: "Data", rows: [["7", "9"]])])
        try OfficeDocumentBuilder.createPresentation(at: deck, title: "Slides", slides: [.init(title: "Intro", bullets: ["Point"])])
        let center = OfficeCommandCenter()
        let access = OfficeCommandAccess(environmentID: nil, workspacePath: root.path, ownerKind: "workspace", ownerID: nil)

        for name in ["report.docx", "budget.xlsx", "slides.pptx"] {
            let ext = (name as NSString).pathExtension
            await #expect(throws: (any Error).self) {
                _ = try await center.export(documentID: name, relativeOutput: "../escaped.\(ext)", access: access)
            }
            await #expect(throws: (any Error).self) {
                _ = try await center.export(documentID: name, relativeOutput: "linked-out/escaped.\(ext)", access: access)
            }
            await #expect(throws: (any Error).self) {
                _ = try await center.export(documentID: name, relativeOutput: outside.path + "/absolute.\(ext)", access: access)
            }
            await #expect(throws: (any Error).self) {
                _ = try await center.export(documentID: name, relativeOutput: ".", access: access)
            }
            #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("escaped.\(ext)").path))
            #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("escaped.\(ext)").path))

            let receipt = try await center.export(documentID: name, relativeOutput: "exports/\(name)", access: access)
            let sourceURL = root.appendingPathComponent(name)
            let exportedURL = root.appendingPathComponent("exports/\(name)")
            #expect(receipt.sha256 == (try FloeDigest.sha256Hex(ofFileAt: sourceURL)))
            #expect(try Data(contentsOf: exportedURL) == Data(contentsOf: sourceURL))
            _ = try OfficeDocumentService.inspect(url: exportedURL)

            // A different existing file is never overwritten by an export.
            let collision = root.appendingPathComponent("collision-\(name)")
            try Data("foreign".utf8).write(to: collision)
            await #expect(throws: (any Error).self) {
                _ = try await center.export(documentID: name, relativeOutput: "collision-\(name)", access: access)
            }
            #expect(try Data(contentsOf: collision) == Data("foreign".utf8))
        }
    }

    @Test("real Word, Excel and PowerPoint assistant tools edit, reject stale saves, reopen and export with content intact")
    func assistantToolsOfficeClosure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("office-assistant-closure-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = ToolContext(runID: UUID(), workspaceRootURL: root, cancellation: CancellationToken())
        func fieldID(named text: String, in summary: String) throws -> String {
            let line = try #require(summary.split(separator: "\n").first { $0.hasSuffix("text=\(text)") })
            return try #require(line.split(separator: " ").first.map { String($0.dropFirst("id=".count)) })
        }
        func revision(in summary: String) throws -> String {
            try #require(summary.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("sha256=") }.map { String($0.dropFirst("sha256=".count)) })
        }
        func args<T: Decodable>(_ type: T.Type, _ json: [String: Any]) throws -> T {
            try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]))
        }

        // Word: real create -> inspect -> updateText -> reopen -> stale conflict.
        let createWord = DocumentCreateWordTool(rootProvider: { root })
        let inspect = OfficeInspectTool(rootProvider: { root })
        let update = OfficeUpdateTextTool(rootProvider: { root })
        let createdWord = try await createWord.execute(try args(DocumentCreateWordTool.Arguments.self,
            ["path": "report.docx", "title": "季度报告", "paragraphs": ["初稿段落", "保留段落"]]), context: context)
        #expect(createdWord.exitStatus == 0)
        let wordBefore = try await inspect.execute(try args(OfficeInspectTool.Arguments.self, ["path": "report.docx"]), context: context)
        let wordSHA = try revision(in: wordBefore.summary)
        let bodyID = try fieldID(named: "初稿段落", in: wordBefore.summary)
        let wordUpdate = try await update.execute(try args(OfficeUpdateTextTool.Arguments.self,
            ["path": "report.docx", "updates": [bodyID: "助手修订段落"], "expectedSHA256": wordSHA]), context: context)
        #expect(wordUpdate.exitStatus == 0)
        let wordReopened = try OfficeDocumentService.inspect(url: root.appendingPathComponent("report.docx"))
        #expect(wordReopened.fields.map(\.text).contains("助手修订段落"))
        #expect(wordReopened.fields.map(\.text).contains("保留段落"))
        let wordBytes = try Data(contentsOf: root.appendingPathComponent("report.docx"))
        let staleWord = try await update.execute(try args(OfficeUpdateTextTool.Arguments.self,
            ["path": "report.docx", "updates": [bodyID: "过期覆盖"], "expectedSHA256": wordSHA]), context: context)
        #expect(staleWord.exitStatus == 2)
        let wordAfterStale = try Data(contentsOf: root.appendingPathComponent("report.docx"))
        #expect(wordAfterStale == wordBytes)

        // Excel: real create with formula -> inspect -> updateText -> readSheet read-back -> stale conflict -> engine propose/export.
        let createBook = DocumentCreateWorkbookTool(rootProvider: { root })
        let createdBook = try await createBook.execute(try args(DocumentCreateWorkbookTool.Arguments.self,
            ["path": "budget.xlsx", "sheets": [["name": "预算", "rows": [["项目", "金额"], ["研发", "120"], ["合计", "=SUM(B2:B2)"]]]]]), context: context)
        #expect(createdBook.exitStatus == 0)
        let bookBefore = try await inspect.execute(try args(OfficeInspectTool.Arguments.self, ["path": "budget.xlsx"]), context: context)
        let bookSHA = try revision(in: bookBefore.summary)
        let cellID = try fieldID(named: "120", in: bookBefore.summary)
        let updatedBook = try await update.execute(try args(OfficeUpdateTextTool.Arguments.self,
            ["path": "budget.xlsx", "updates": [cellID: "240"], "expectedSHA256": bookSHA]), context: context)
        #expect(updatedBook.exitStatus == 0)
        let reader = DocumentReadSheetTool(rootProvider: { root })
        let sheetRead = try await reader.execute(try args(DocumentReadSheetTool.Arguments.self, ["path": "budget.xlsx", "sheet": "预算"]), context: context)
        #expect(sheetRead.exitStatus == 0)
        #expect(sheetRead.summary.contains("240"))
        #expect(sheetRead.summary.contains("=SUM(B2:B2)"))
        let bookBytes = try Data(contentsOf: root.appendingPathComponent("budget.xlsx"))
        let staleBook = try await update.execute(try args(OfficeUpdateTextTool.Arguments.self,
            ["path": "budget.xlsx", "updates": [cellID: "999"], "expectedSHA256": bookSHA]), context: context)
        #expect(staleBook.exitStatus == 2)
        let bookAfterStale = try Data(contentsOf: root.appendingPathComponent("budget.xlsx"))
        #expect(bookAfterStale == bookBytes)

        let center = OfficeCommandCenter()
        let engineTool = OfficeEditTool(host: center, workspaceRoot: { root })
        let readResult = try await engineTool.execute(OfficeEditArguments(action: .read, path: "budget.xlsx"), context: context)
        #expect(readResult.exitStatus == 0)
        let currentBookSHA = try FloeDigest.sha256Hex(ofFileAt: root.appendingPathComponent("budget.xlsx"))
        let proposed = try await engineTool.execute(OfficeEditArguments(
            action: .propose, path: "budget.xlsx", summary: "重算预算公式",
            commands: [.init(id: "excel.recalculate", arguments: [:])], expectedSHA256: currentBookSHA
        ), context: context)
        #expect(proposed.exitStatus == 0)
        #expect(proposed.summary.contains("status=proposed"))
        let exported = try await engineTool.execute(OfficeEditArguments(action: .export, path: "budget.xlsx", output: "exports/budget-copy.xlsx"), context: context)
        #expect(exported.exitStatus == 0)
        #expect(exported.summary.contains("sourceUnchanged=true"))
        let exportedBook = try OfficeDocumentService.inspect(url: root.appendingPathComponent("exports/budget-copy.xlsx"))
        #expect(exportedBook.fields.map(\.text).contains("240"))

        // PowerPoint: real deck with native chart -> inspect -> updateText title/bullet -> reopen keeps chart and notes.
        let createDeck = PresentationCreateDeckTool(rootProvider: { root })
        let createdDeck = try await createDeck.execute(try args(PresentationCreateDeckTool.Arguments.self, [
            "path": "deck.pptx", "title": "产品发布",
            "slides": [["title": "旧标题", "bullets": ["旧要点"], "notes": "[Sources] internal",
                        "objects": [["kind": "chart", "name": "SalesChart", "layout": "right",
                                     "chart": ["chartType": "bar", "title": "销量", "categories": ["Q1", "Q2"],
                                               "series": [["name": "北区", "values": [3, 5]]]]]]]]
        ]), context: context)
        #expect(createdDeck.exitStatus == 0)
        let deckBefore = try await inspect.execute(try args(OfficeInspectTool.Arguments.self, ["path": "deck.pptx"]), context: context)
        let deckSHA = try revision(in: deckBefore.summary)
        let titleID = try fieldID(named: "旧标题", in: deckBefore.summary)
        let bulletID = try fieldID(named: "旧要点", in: deckBefore.summary)
        let updatedDeck = try await update.execute(try args(OfficeUpdateTextTool.Arguments.self,
            ["path": "deck.pptx", "updates": [titleID: "新标题", bulletID: "新要点"], "expectedSHA256": deckSHA]), context: context)
        #expect(updatedDeck.exitStatus == 0)
        let deckReopened = try OfficeDocumentService.inspect(url: root.appendingPathComponent("deck.pptx"))
        #expect(deckReopened.fields.map(\.text).contains("新标题"))
        #expect(deckReopened.fields.map(\.text).contains("新要点"))
        #expect(deckReopened.fields.map(\.text).contains("[Sources] internal"))
        let deckArchive = try Archive(url: root.appendingPathComponent("deck.pptx"), accessMode: .read)
        let deckPaths = deckArchive.map(\.path)
        #expect(deckPaths.contains { $0.hasPrefix("ppt/charts/chart") && $0.hasSuffix(".xml") })
        #expect(deckPaths.contains { $0.hasPrefix("ppt/embeddings/") && $0.hasSuffix(".xlsx") })

        // Personal Space originals: real OOXML creation verifies and refuses a second Original.
        for format in PersonalOfficeFormat.allCases {
            let directory = root.appendingPathComponent("personal-\(format.rawValue)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let original = try PersonalOfficeOriginalFactory.create(format: format, title: "闭环验证", directory: directory)
            try PersonalOfficeOriginalFactory.verify(format: format, url: original)
            #expect(throws: (any Error).self) {
                _ = try PersonalOfficeOriginalFactory.create(format: format, title: "重复创建", directory: directory)
            }
        }
    }
}
#endif
