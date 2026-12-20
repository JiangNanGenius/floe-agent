import Foundation
import Testing
@testable import FloeMacBridgeProtocol

@Suite("Mac Bridge project follow-up wire contract")
struct BridgeProjectFollowUpTests {
    private let clientID = String(repeating: "a", count: 64)
    private let workspaceID = "workspace-1"

    @Test("Only workspace-relative Markdown notes and safe watch folders pass validation")
    func pathValidation() {
        #expect(BridgeProjectFollowUp.isMarkdownPath("notes/meeting.md"))
        #expect(BridgeProjectFollowUp.isMarkdownPath("meetings/2026-12-20.sync-up.MARKDOWN"))
        #expect(BridgeProjectFollowUp.isSafeWatchPath("."))
        #expect(BridgeProjectFollowUp.isSafeWatchPath("notes/2026"))

        for bad in [
            "../escape.md", "/abs/path.md", "~/notes/a.md", "notes/../escape.md",
            "notes//double.md", "notes/./dot.md", "notes/.hidden/secret.md",
            ".floe/project-follow-up/drafts/x.md", ".floe/terminal/a.md",
            "node_modules/pkg/readme.md", ".ssh/id.md", "notes/.env", "notes/id_rsa.md",
            "notes/server.pem", "notes/key.key", "notes/image.png", "notes/readme.txt",
            "notes\\win.md", "", "notes/trailing/",
        ] {
            #expect(!BridgeProjectFollowUp.isMarkdownPath(bad), "Accepted unsafe Markdown path: \(bad)")
        }
        for bad in ["../outside", "/tmp", ".git", ".floe", "node_modules", ".aws", ".gnupg", "a//b"] {
            #expect(!BridgeProjectFollowUp.isSafeWatchPath(bad), "Accepted unsafe watch path: \(bad)")
        }
    }

    @Test("Submit requests enforce digest, size, closed action and UUID identity")
    func submitValidation() throws {
        let taskID = UUID().uuidString
        let notes = Data("# Meeting\n| Item | Qty | Unit Price |\n| --- | ---: | ---: |\n| Design | 2 | 100 |\n".utf8)
        let request = try BridgeProjectFollowUp.submitRequest(
            taskID: taskID, projectID: "project-1", workspaceID: workspaceID,
            sourcePath: "notes/meeting.md", notes: notes, title: "Acme Quote")
        let parsed = try BridgeProjectFollowUp.parseSubmitRequest(request)
        #expect(parsed.taskID == taskID)
        #expect(parsed.notes == notes)
        #expect(parsed.sourceSHA256 == BridgeWire.digest(notes))

        var tampered = request
        tampered["markdown"] = .string("changed")
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseSubmitRequest(tampered) }

        var wrongAction = request
        wrongAction["action"] = .string("shell")
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseSubmitRequest(wrongAction) }

        var escaping = request
        escaping["sourcePath"] = .string("../outside.md")
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseSubmitRequest(escaping) }

        let oversized = Data(repeating: 0x61, count: BridgeProjectFollowUp.maximumNotesBytes + 1)
        let big = try BridgeProjectFollowUp.submitRequest(
            taskID: UUID().uuidString, projectID: "project-1", workspaceID: workspaceID,
            sourcePath: "notes/big.md", notes: oversized, title: "Big")
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseSubmitRequest(big) }
    }

    @Test("Rule saves enforce interval, expiry and safe watch folder")
    func ruleValidation() {
        let now = Date()
        let valid = BridgeProjectFollowUp.ruleSaveRequest(
            ruleID: UUID().uuidString, version: 1, projectID: "project-1",
            workspaceID: workspaceID, ownerLabel: "Studio Mac", watchPath: "notes",
            intervalSeconds: 300, expiresAt: now.addingTimeInterval(86_400))
        #expect((try? BridgeProjectFollowUp.parseRuleSaveRequest(valid, now: now)) != nil)

        var expired = valid
        expired["expiresAt"] = .integer(Int64((now.timeIntervalSince1970 - 10) * 1_000))
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseRuleSaveRequest(expired, now: now) }

        var tooLong = valid
        tooLong["expiresAt"] = .integer(Int64((now.timeIntervalSince1970 + 100 * 86_400) * 1_000))
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseRuleSaveRequest(tooLong, now: now) }

        var tooFrequent = valid
        tooFrequent["intervalSeconds"] = .integer(5)
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseRuleSaveRequest(tooFrequent, now: now) }

        var escaping = valid
        escaping["watchPath"] = .string("../other-project")
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseRuleSaveRequest(escaping, now: now) }
    }

    @Test("Proactive task IDs are deterministic UUIDs bound to rule, path and note digest")
    func deterministicIdentity() {
        let digest = BridgeProjectFollowUp.itemDigest(ruleID: "rule-1", sourcePath: "notes/a.md", sourceSHA256: String(repeating: "b", count: 64))
        let first = BridgeProjectFollowUp.deterministicTaskID(for: digest)
        let second = BridgeProjectFollowUp.deterministicTaskID(for: digest)
        #expect(first == second)
        #expect(UUID(uuidString: first) != nil)
        let other = BridgeProjectFollowUp.deterministicTaskID(for: String(repeating: "c", count: 64))
        #expect(first != other)
    }

    @Test("Receipts verify exact Markdown bytes and forbid external send or command claims")
    func receiptAttestation() throws {
        let taskID = UUID().uuidString
        let markdown = "# Draft\n| Item | Amount |\n| --- | ---: |\n| Design | 200 |\n"
        let receipt = BridgeProjectFollowUp.QuoteDraftReceipt(
            taskID: taskID, projectID: "project-1", workspaceID: workspaceID,
            ownerClientID: clientID, source: .continuation, sourcePath: "notes/a.md",
            sourceSHA256: String(repeating: "b", count: 64),
            draftRelativePath: BridgeProjectFollowUp.draftPath(taskID: taskID),
            draftSHA256: BridgeWire.digest(Data(markdown.utf8)), title: "Quote",
            customer: "Acme", currency: "CNY",
            lineItems: [.init(item: "Design", amount: 200, currency: "CNY")],
            totalAmount: 200, notes: ["Meeting"], requiresConfirmation: true,
            confirmedAt: nil, createdAt: Date())
        let payload = BridgeProjectFollowUp.receiptPayload(receipt, markdown: markdown)
        let (decoded, text) = try BridgeProjectFollowUp.parseReceipt(payload)
        #expect(decoded.taskID == receipt.taskID)
        #expect(decoded.draftSHA256 == receipt.draftSHA256)
        #expect(decoded.lineItems == receipt.lineItems)
        #expect(decoded.totalAmount == receipt.totalAmount)
        #expect(decoded.requiresConfirmation == receipt.requiresConfirmation)
        #expect(abs(decoded.createdAt.timeIntervalSince(receipt.createdAt)) < 0.001)
        #expect(text == markdown)

        var tamperedMarkdown = payload
        tamperedMarkdown["markdown"] = .string(markdown + " ")
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseReceipt(tamperedMarkdown) }

        var claimedSend = payload
        claimedSend["sentExternally"] = .bool(true)
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseReceipt(claimedSend) }

        var claimedCommand = payload
        claimedCommand["executedCommand"] = .bool(true)
        #expect(throws: BridgeFailure.self) { _ = try BridgeProjectFollowUp.parseReceipt(claimedCommand) }
    }

    @Test("Chinese table and English list notes extract priced lines deterministically")
    func quoteExtraction() {
        let chinese = """
        # 项目沟通纪要
        客户：Acme 公司
        | 项目 | 数量 | 单位 | 单价 | 金额 |
        | --- | ---: | --- | ---: | ---: |
        | 界面设计 | 2 | 天 | 1500 | 3000 |
        | 前端开发 | 10 | 小时 | 200 | 2000 |
        | 合计 | | | | 5000 |
        下周确认交付时间。
        """
        let extracted = BridgeQuoteDraftExtractor.extract(from: chinese)
        #expect(extracted.customer == "Acme 公司")
        #expect(extracted.currency == "CNY")
        #expect(extracted.lineItems.count == 2)
        #expect(extracted.lineItems.first?.amount == 3000)
        #expect(extracted.totalAmount == 5000)

        let english = "- Development 10h @ 80 USD\n- QA 5 hours x 40 USD\n"
        let extractedEN = BridgeQuoteDraftExtractor.extract(from: english)
        #expect(extractedEN.lineItems.count == 2)
        #expect(extractedEN.lineItems.first?.quantity == 10)
        #expect(extractedEN.lineItems.first?.unitPrice == 80)
        #expect(extractedEN.lineItems.first?.amount == 800)

        let first = BridgeQuoteDraftExtractor.render(
            taskID: "TASK", title: "Quote", sourcePath: "notes/a.md",
            sourceSHA256: String(repeating: "d", count: 64),
            extraction: extracted, requiresConfirmation: true)
        let second = BridgeQuoteDraftExtractor.render(
            taskID: "TASK", title: "Quote", sourcePath: "notes/a.md",
            sourceSHA256: String(repeating: "d", count: 64),
            extraction: extracted, requiresConfirmation: true)
        #expect(first == second)
        #expect(first.contains("5,000") || first.contains("5000"))
        #expect(first.contains("not sent"))
    }
}
