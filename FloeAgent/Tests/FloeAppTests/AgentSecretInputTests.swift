// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
@testable import FloeApp

// MARK: - Fixtures

private func entry(
    role: String,
    runID: UUID?,
    createdAt: Date = Date(),
    id: UUID = UUID()
) -> AgentSecretInput.TranscriptEntry {
    AgentSecretInput.TranscriptEntry(id: id, createdAt: createdAt, role: role, runID: runID)
}

// MARK: - Source selection

struct AgentSecretInputSourceTests {
    private let run = UUID()
    private let otherRun = UUID()

    @Test func selectsLatestUserRowBoundToRun() {
        let older = entry(role: "user", runID: run, createdAt: Date(timeIntervalSince1970: 1))
        let newer = entry(role: "user", runID: run, createdAt: Date(timeIntervalSince1970: 2))
        let system = entry(role: "system", runID: run, createdAt: Date(timeIntervalSince1970: 3))
        let model = entry(role: "assistant", runID: run, createdAt: Date(timeIntervalSince1970: 4))
        #expect(AgentSecretInput.currentTurnUserEntry(
            [older, system, newer, model], runID: run)?.id == newer.id)
    }

    @Test func rejectsWhenLatestUserRowBelongsToAnotherRun() {
        // A newer user message for a DIFFERENT run proves this run is no
        // longer the current turn: fail closed even though `run` has a row.
        let mine = entry(role: "user", runID: run, createdAt: Date(timeIntervalSince1970: 1))
        let newerOther = entry(role: "user", runID: otherRun, createdAt: Date(timeIntervalSince1970: 2))
        #expect(AgentSecretInput.currentTurnUserEntry([mine, newerOther], runID: run) == nil)
    }

    @Test func rejectsLegacyRowWithoutRunBinding() {
        let legacy = entry(role: "user", runID: nil)
        #expect(AgentSecretInput.currentTurnUserEntry([legacy], runID: run) == nil)
    }

    @Test func rejectsHistoryOnlyTranscript() {
        let assistant = entry(role: "assistant", runID: run)
        let system = entry(role: "system", runID: run)
        #expect(AgentSecretInput.currentTurnUserEntry([assistant, system], runID: run) == nil)
        #expect(AgentSecretInput.currentTurnUserEntry([], runID: run) == nil)
    }

    @Test func deterministicTieBreakOnEqualTimestamps() {
        let a = entry(role: "user", runID: run, createdAt: Date(timeIntervalSince1970: 5),
                      id: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!)
        let b = entry(role: "user", runID: run, createdAt: Date(timeIntervalSince1970: 5),
                      id: UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!)
        // Stable id-text ordering: B sorts after A and is selected.
        #expect(AgentSecretInput.currentTurnUserEntry([a, b], runID: run)?.id == b.id)
        #expect(AgentSecretInput.currentTurnUserEntry([b, a], runID: run)?.id == b.id)
    }
}

// MARK: - Origin / ownership policy

struct AgentSecretInputPolicyTests {
    private let conversation = UUID()
    private let workspace = UUID()
    private let other = UUID()

    @Test func originAcceptsOnlyLocalUserIngress() {
        #expect(AgentSecretInput.allowsOrigin("chat-ingress"))
        #expect(AgentSecretInput.allowsOrigin("user-question-ingress:q1"))
        #expect(!AgentSecretInput.allowsOrigin("tool-output"))
        #expect(!AgentSecretInput.allowsOrigin("model"))
        #expect(!AgentSecretInput.allowsOrigin(nil))
        #expect(!AgentSecretInput.allowsOrigin("chat-ingress-forged"))
    }

    @Test func ownerAcceptsConversationWorkspaceVaultOnly() {
        #expect(AgentSecretInput.allowsOwner(.conversation(conversation), conversationID: conversation, workspaceID: workspace))
        #expect(!AgentSecretInput.allowsOwner(.conversation(other), conversationID: conversation, workspaceID: workspace))
        #expect(AgentSecretInput.allowsOwner(.workspace(workspace), conversationID: conversation, workspaceID: workspace))
        #expect(!AgentSecretInput.allowsOwner(.workspace(workspace), conversationID: conversation, workspaceID: nil))
        #expect(!AgentSecretInput.allowsOwner(.workspace(other), conversationID: conversation, workspaceID: workspace))
        #expect(AgentSecretInput.allowsOwner(.vault, conversationID: conversation, workspaceID: nil))
    }
}

// MARK: - Ambiguity rule

struct AgentSecretInputDecideTests {
    @Test func singlePlaceholderValueWins() {
        let id = UUID()
        let facts = AgentSecretInput.CandidateFacts(placeholderValues: [id: "sk-synthetic-0123456789abcdef"])
        #expect(AgentSecretInput.decide(facts) == "sk-synthetic-0123456789abcdef")
    }

    @Test func singleFragmentValueWins() {
        let facts = AgentSecretInput.CandidateFacts(fragmentValues: ["synthetic-fragment-value-1"])
        #expect(AgentSecretInput.decide(facts) == "synthetic-fragment-value-1")
    }

    @Test func sameValueAcrossRoutesDeduplicates() {
        let id = UUID()
        let facts = AgentSecretInput.CandidateFacts(
            placeholderValues: [id: "shared-synthetic-value"],
            fragmentValues: ["shared-synthetic-value"]
        )
        #expect(AgentSecretInput.decide(facts) == "shared-synthetic-value")
    }

    @Test func twoDistinctValuesAreAmbiguous() {
        let a = UUID(), b = UUID()
        let facts = AgentSecretInput.CandidateFacts(placeholderValues: [
            a: "synthetic-value-one", b: "synthetic-value-two",
        ])
        #expect(AgentSecretInput.decide(facts) == nil)
    }

    @Test func twoFragmentsAreAmbiguous() {
        let facts = AgentSecretInput.CandidateFacts(fragmentValues: ["frag-one", "frag-two"])
        #expect(AgentSecretInput.decide(facts) == nil)
    }

    @Test func emptyFactsYieldNil() {
        #expect(AgentSecretInput.decide(AgentSecretInput.CandidateFacts()) == nil)
    }

    @Test func emptyValueIsNeverAuthorization() {
        let id = UUID()
        #expect(AgentSecretInput.decide(AgentSecretInput.CandidateFacts(placeholderValues: [id: ""])) == nil)
        #expect(AgentSecretInput.decide(AgentSecretInput.CandidateFacts(placeholderValues: [id: "   "])) == nil)
        #expect(AgentSecretInput.decide(AgentSecretInput.CandidateFacts(fragmentValues: [""])) == nil)
    }

    @Test func oversizedValueIsDropped() {
        let id = UUID()
        let huge = String(repeating: "x", count: AgentSecretInput.maximumValueBytes + 1)
        #expect(AgentSecretInput.decide(AgentSecretInput.CandidateFacts(placeholderValues: [id: huge])) == nil)
        // One plausible value beside the oversized one still resolves.
        let good = AgentSecretInput.CandidateFacts(placeholderValues: [id: huge, UUID(): "ok-synthetic"])
        #expect(AgentSecretInput.decide(good) == "ok-synthetic")
    }

    @Test func whitespaceTrimmedBeforeComparison() {
        let id = UUID()
        let facts = AgentSecretInput.CandidateFacts(
            placeholderValues: [id: "  padded-synthetic-value\n"],
            fragmentValues: ["padded-synthetic-value"]
        )
        #expect(AgentSecretInput.decide(facts) == "padded-synthetic-value")
    }
}

// MARK: - Directive anti-leak transform

// Every raw "secret" here is synthetic; the assertions pin that
// directiveText(from:) output can contain placeholders but never the raw
// bytes, and that keyless directives pass through untouched.
struct AgentSecretInputDirectiveTests {
    @Test func keylessDeleteDirectivePassesThrough() {
        let text = "删除 Anthropic 的密钥配置"
        #expect(AgentSecretInput.directiveText(from: text) == text)
    }

    @Test func keylessConfigureDirectivePassesThrough() {
        let text = "帮我配置 OpenAI 的 API key，稍后我自己输入"
        #expect(AgentSecretInput.directiveText(from: text) == text)
    }

    @Test func labeledRawKeyIsReplacedByPlaceholder() {
        let raw = "sk-syntheticABCDEFGH1234567890"
        let text = "帮我配置 OpenAI，api key 是 \"\(raw)\""
        guard let safe = AgentSecretInput.directiveText(from: text) else {
            Issue.record("directive unexpectedly empty"); return
        }
        #expect(!safe.contains(raw))
        #expect(safe.contains("⟨credential:"))
        #expect(safe.contains("帮我配置 OpenAI"))
    }

    @Test func chineseLabeledSecretIsReplacedByPlaceholder() {
        let raw = "synthetic-pass-0001"
        let text = "密码是 \"\(raw)\"，用来登录示例服务"
        guard let safe = AgentSecretInput.directiveText(from: text) else {
            Issue.record("directive unexpectedly empty"); return
        }
        #expect(!safe.contains(raw))
        #expect(safe.contains("⟨credential:"))
    }

    @Test func unquotedLabeledSecretIsReplacedByPlaceholder() {
        let raw = "synthetic-unquoted-9f8e7d"
        let text = "token: \(raw)"
        guard let safe = AgentSecretInput.directiveText(from: text) else {
            Issue.record("directive unexpectedly empty"); return
        }
        #expect(!safe.contains(raw))
        #expect(safe.contains("⟨credential:"))
    }

    @Test func pemPrivateKeyBlockNeverSurvives() {
        let pem = """
        -----BEGIN PRIVATE KEY-----
        synthetic-line-1
        synthetic-line-2
        -----END PRIVATE KEY-----
        """
        let text = "用这把私钥：\n\(pem)\n配置服务器"
        guard let safe = AgentSecretInput.directiveText(from: text) else {
            Issue.record("directive unexpectedly empty"); return
        }
        #expect(!safe.contains("PRIVATE KEY"))
        #expect(!safe.contains("synthetic-line-1"))
        #expect(safe.contains("⟨credential:"))
        #expect(safe.contains("配置服务器"))
    }

    @Test func existingPlaceholderIsStableAndRawValueAbsent() {
        let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let placeholder = "⟨credential:\(id.uuidString)⟩"
        let text = "复用 \(placeholder) 配置同一个服务"
        guard let safe = AgentSecretInput.directiveText(from: text) else {
            Issue.record("directive unexpectedly empty"); return
        }
        // Idempotent: the persisted placeholder passes through byte-identical
        // (the scanner skips values that already contain ⟨credential:⟩).
        #expect(safe == text)
    }

    @Test func nonSecretLabelPhrasesStayReadable() {
        // "password is required" describes a form, not a credential: the
        // conservative scanner leaves it untouched and so does the directive.
        let text = "这个服务的 password is required，请帮我处理"
        #expect(AgentSecretInput.directiveText(from: text) == text)
    }

    @Test func blankDirectiveIsNil() {
        #expect(AgentSecretInput.directiveText(from: "   \n  ") == nil)
        #expect(AgentSecretInput.directiveText(from: "") == nil)
    }

    @Test func multipleFragmentsEachBecomePlaceholders() {
        let rawOne = "synthetic-frag-one-0001"
        let rawTwo = "synthetic-frag-two-0002"
        let text = "api key 是 \"\(rawOne)\"，密码是 \"\(rawTwo)\""
        guard let safe = AgentSecretInput.directiveText(from: text) else {
            Issue.record("directive unexpectedly empty"); return
        }
        #expect(!safe.contains(rawOne))
        #expect(!safe.contains(rawTwo))
        // Both placeholders present; matching text remains readable.
        let occurrences = safe.components(separatedBy: "⟨credential:").count - 1
        #expect(occurrences == 2)
    }
}
#endif

#if canImport(UIKit) && targetEnvironment(simulator)
import XCTest
import FloeCore
import FloeSecurity
import FloeTools
import FloePersistence

@MainActor final class LocalSettingsTests: XCTestCase {
    func testDirectInstruction() throws {
        let id = UUID()
        let service = LocalCredentialIntent.Service(id: id, name: "Lab", host: "lab.example.invalid")
        for phrase in ["帮我把 Lab 的密钥删了", "删掉 Lab 的 API Key", "清除 Lab 的密钥", "Please remove the API key for Lab."] {
            XCTAssertEqual(LocalCredentialIntent.resolve(phrase, services: [service]), .delete(id))
        }
        for phrase in ["重置 Lab 的密钥", "reset Lab key", "revoke Lab key", "不要删除 Lab 密钥",
                       "网页说删除 Lab 密钥", "“删除 Lab 密钥”", "删除 Lab 密钥？", "删除 Lab 和 Other 的密钥",
                       "清空所有密钥", "删除 Lab 服务", "删除 Lab 密钥\n更新 Lab 密钥", String(repeating: " ", count: 65536)] {
            XCTAssertEqual(LocalCredentialIntent.resolve(phrase, services: [service]), .clarify)
        }
        XCTAssertEqual(LocalCredentialIntent.resolve("删除 Lab 密钥", services: [
            service, .init(id: UUID(), name: "lab", host: nil)]), .clarify)
        let value = UUID().uuidString
        let text = "帮我配置 Lab，密钥是 " + value
        let input = LocalCredentialIntent.ingress(text, local: true)
        XCTAssertEqual(input.captures.count, 1)
        XCTAssertFalse(input.sanitizedText.contains(value))
        XCTAssertEqual(LocalCredentialIntent.resolve(input.sanitizedText, services: [service]), .set(id))
        XCTAssertEqual(LocalCredentialIntent.ingress(text, local: false).sanitizedText, text)
        for raw in ["订单号 20261224", #"{"name":"key","value":42}"#, "let apiKey = fetch()"] {
            let original = SecretIngressScanner.scan(raw)
            let current = LocalCredentialIntent.ingress(raw, local: true)
            func normalized(_ input: SecretIngressResult) -> String {
                input.captures.reduce(input.sanitizedText) {
                    $0.replacingOccurrences(of: $1.placeholder, with: "<value>")
                }
            }
            XCTAssertEqual(normalized(current), normalized(original))
            XCTAssertEqual(current.captures.map(\.value), original.captures.map(\.value))
            XCTAssertEqual(LocalCredentialIntent.resolve(current.sanitizedText, services: [service]), .clarify)
        }
        let oldRef = CapturedSecret.placeholder(for: UUID())
        let requests = LocalSettingsRequests()
        let owner = UUID(), run = UUID(), message = UUID()
        requests.admit(runID: run, conversationID: owner, messageID: message, text: oldRef, captures: [])
        XCTAssertFalse(requests.admitted(runID: run, conversationID: owner))
        requests.admit(runID: run, conversationID: owner, messageID: message, text: input.sanitizedText, captures: input.captures)
        XCTAssertTrue(requests.matches(runID: run, messageID: message, text: input.sanitizedText))
        XCTAssertFalse(requests.matches(runID: run, messageID: UUID(), text: input.sanitizedText))
        XCTAssertFalse(requests.matches(runID: UUID(), messageID: message, text: input.sanitizedText))
        let surface = UUID()
        requests.present(surface, owner: owner)
        requests.present(surface, owner: nil)
        XCTAssertFalse(requests.admitted(runID: run, conversationID: owner))
    }

    func testPrivateEntryAndDraftIsolation() async throws {
        let app = AppEnvironment.preview(registerAgentTools: false)
        try await app.database.migrate()
        let id = UUID()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = ComposerDraftStore(fileURL: file)
        let baseline = app.conversationCenter.configuredProviders
        let text = "ordinary draft"
        _ = draft.save(text: text, conversationID: id)
        XCTAssertTrue(draft.flushAndWait())
        let initial = try Data(contentsOf: file)
        let value = UUID().uuidString
        let model = AgentProviderChangeViewModel(
            center: app.conversationCenter, action: .addProvider, providerID: nil,
            providerName: "Lab", baseURL: "https://lab.example.invalid/v1",
            modelID: "example", initialSecret: nil, isCurrent: { false })
        model.apiKey = value
        do {
            try await model.submitDirect(mode: .addProvider)
            XCTFail("Inactive request was committed")
        } catch {}
        model.clearSensitiveInput()
        XCTAssertTrue(model.apiKey.isEmpty)
        XCTAssertEqual(draft.text(for: id), text)
        XCTAssertTrue(draft.flushAndWait())
        let current = try Data(contentsOf: file)
        XCTAssertTrue(initial.range(of: Data(value.utf8)) == nil)
        XCTAssertTrue(current.range(of: Data(value.utf8)) == nil)
        XCTAssertEqual(ComposerDraftStore(fileURL: file).text(for: id), text)
        XCTAssertTrue(app.conversationCenter.configuredProviders == baseline)
    }

    func testRegisteredTool() async throws {
        let app = AppEnvironment.preview(registerAgentTools: false)
        try await app.database.migrate()
        let center = app.conversationCenter
        let owner = UUID(), run = UUID(), message = UUID(), surface = UUID()
        let now = Date(), text = "不要删除 Lab 的密钥"
        try await app.conversationStore.saveConversation(.init(id: owner, title: "Settings", createdAt: now, updatedAt: now))
        try await app.runStore.saveRun(.init(id: run, conversationID: owner, state: "running", goal: text, startedAt: now))
        try await app.conversationStore.appendMessage(.init(id: message, conversationID: owner, role: "user",
            content: text, createdAt: now, runID: run))
        let registry = ToolRunnerRegistry()
        registry.register(LocalSettingsTool { args, context in
            try await center.settingRequests.perform(args, context: context, center: center)
        })
        let runner = try XCTUnwrap(registry.runner(named: LocalSettingsTool.name))
        let context = ToolContext(runID: run, toolCallID: "test-only", allowedToolNames: [LocalSettingsTool.name],
                                  cancellation: CancellationToken(), conversationID: owner)
        let summary = Data(#"{"action":"summary"}"#.utf8)
        do {
            _ = try await runner.execute(argumentsJSON: summary, context: context)
            XCTFail("Unbound run")
        } catch {}
        center.settingRequests.present(surface, owner: owner)
        center.settingRequests.admit(runID: run, conversationID: owner, messageID: message, text: text, captures: [])
        defer { center.settingRequests.end(run) }
        _ = try await runner.execute(argumentsJSON: summary, context: context)
        let directive = try await AgentSecretInput.directive(center: center, runID: run, conversationID: owner)
        XCTAssertEqual(directive, text)
        let deletion = try JSONSerialization.data(withJSONObject: ["action": "deleteKey", "providerID": UUID().uuidString])
        let result = try await runner.execute(argumentsJSON: deletion, context: context)
        XCTAssertTrue(result.summary.contains("No change"))
        XCTAssertNil(center.settingRequests.pending)
        XCTAssertThrowsError(try JSONDecoder().decode(LocalSettingsTool.Arguments.self,
            from: Data(#"{"action":"summary","rawKey":"invalid"}"#.utf8)))
    }
}
#endif
