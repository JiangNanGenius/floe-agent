// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeModels
import FloeProviders
import FloeDesktopResults

/// One instance per start. The host owns the conversation and the active wire
/// ID. Even two starts with identical wire IDs cannot share a result store.
struct DesktopToolResults: Sendable {
    private let context: ToolResultPagingTool.Context
    private let conversationID: UUID
    private let runID: UUID
    private let store: ToolResultCaptureStore

    init(conversationID: UUID) {
        self.conversationID = conversationID
        let scope = UUID()
        runID = scope
        context = .init(conversationID: conversationID, runID: scope)
        store = ToolResultCaptureStore(durableRoot: nil, caps: .memoryStandard)
    }

    static var schema: ToolSchemaDescriptor {
        .init(name: ToolResultPagingTool.name, description: ToolResultPagingTool.toolDescription,
              parametersJSON: ToolResultPagingTool.parametersJSON)
    }

    // A result can only reduce its own indicated completeness. A tool body
    // can never supply authority, a trusted reference, or a storage location.
    static func sourceGap(_ text: String, tool: String) -> Bool {
        // Only the first fixed, host-constructed record is trusted. The
        // Linux "exit=N" line ends all metadata. Even line two is user data.
        if tool == "web.fetch" { return text.hasPrefix("status=206 finalURL=") }
        guard ["exec.shell", "jobs.result", "jobs.submit"].contains(tool),
              text.hasPrefix("stdoutBytes="),
              let eol = text.utf8.prefix(160).firstIndex(of: 10) else { return false }
        let fields = text[..<eol].split(separator: " ", omittingEmptySubsequences: false)
        func counter(_ field: Substring, _ key: String) -> Bool {
            let bytes = field.utf8.dropFirst(key.utf8.count)
            return field.hasPrefix(key) && !bytes.isEmpty && bytes.allSatisfy { (48...57).contains($0) }
        }
        guard fields.count == 4 || (fields.count == 5 && fields[4] == "timedOut=true"),
              counter(fields[0], "stdoutBytes="), counter(fields[1], "stderrBytes="),
              fields[2] == "stdoutTruncated=false" || fields[2] == "stdoutTruncated=true",
              fields[3] == "stderrTruncated=false" || fields[3] == "stderrTruncated=true"
        else { return false }
        return fields[2] == "stdoutTruncated=true" || fields[3] == "stderrTruncated=true" || fields.count == 5
    }

    private static func readable(_ name: String, in mode: WireMode) -> Bool {
        switch name {
        case "web.fetch", "web.search", "workspace.readFile", "files.read":
            return true
        case "workspace.listDirectory", "workspace.searchFiles", "files.list":
            return mode != .chat
        case "exec.shell", "jobs.result", "jobs.submit", "skill.read":
            return mode == .agent
        default:
            return mode == .agent && name.hasPrefix("mcp.")
        }
    }

    struct Receipt: Sendable {
        let ref: String
        let call: ToolCall
        let summaryDigest: String
        let outputDigest: String
        let inline: ToolResult?
    }

    struct Settlement: Sendable {
        let result: ToolResult
        let receipt: Receipt?
        var retained: Bool { receipt != nil }
    }

    // Recheck the live store before each request. A call id, a printed
    // ref, or even a previously admitted page is never a new receipt.
    func replay(_ pairs: [ReplayedToolPair], receipts: [String: Receipt],
                config: ProviderRunEngine.Configuration) async
        -> (pairs: [ReplayedToolPair], references: [String: String]) {
        guard config.conversationID == conversationID, config.answerRecovery == nil else {
            return (pairs, [:])
        }
        var used = Set<String>()
        var ambiguous = Set<String>()
        for pair in pairs {
            let id = pair.call.id
            if !used.insert(id).inserted || pair.result.callID != id || pair.isPortableHistory == true {
                ambiguous.insert(id)
                ambiguous.insert(pair.result.callID)
            }
        }
        var live: [String: String] = [:]
        var prepared = pairs
        for (index, pair) in pairs.enumerated() {
            let id = pair.call.id
            guard !ambiguous.contains(id), let receipt = receipts[id],
                  receipt.call == pair.call, pair.result.status == .ok, !pair.result.outcomeUnknown,
                  pair.result.outputDigest == receipt.outputDigest,
                  FloeDigest.sha256Hex(Data(pair.result.outputSummary.utf8)) == receipt.summaryDigest,
                  Self.readable(pair.call.toolName, in: config.mode),
                  config.allToolNames.contains(pair.call.toolName),
                  config.toolSchemas.contains(where: { $0.name == pair.call.toolName }),
                  let item = await store.retainedCapture(conversationID: conversationID, ref: receipt.ref),
                  item.conversationID == conversationID, item.runID == runID,
                  item.callID == id, item.toolName == pair.call.toolName else { continue }
            live[id] = item.ref
            if config.provider.kind != .local, let inline = receipt.inline {
                prepared[index].result = inline
            }
        }
        return (prepared, live)
    }

    func settle(_ raw: ToolResult, call: ToolCall, config: ProviderRunEngine.Configuration)
        async -> Settlement {
        let original = raw.capturedOutput ?? raw.outputSummary
        let safe = SecretRedactor.redact(original, secret: config.credentials.apiKey)
        let digest = FloeDigest.sha256Hex(Data(safe.utf8))
        // A v1 error text is diagnostic information, not the source body.
        var provenance = raw
        if raw.status == .failed && raw.exitStatus == nil { provenance.capturedOutput = nil }
        let incomplete = ToolResultPagingTool.executionWasTruncated(
            toolName: call.toolName, result: provenance, redactedText: safe)
        guard raw.callID == call.id, !raw.outcomeUnknown, raw.status == .ok, Self.readable(call.toolName, in: config.mode),
              config.answerRecovery == nil, config.conversationID == conversationID,
              config.allToolNames.contains(call.toolName),
              config.toolSchemas.contains(where: { $0.name == call.toolName }) else {
            // Do not turn answers, approval traffic, errors or unknown tools
            // into searchable captures. Preserve the existing summary limit.
            let note = "\n[Partial result. No retained copy for paging.]"
            let preview: String
            if raw.outcomeUnknown || raw.status == .cancelled || (raw.status == .failed && safe.isEmpty) {
                preview = "[No verified output was retained. Do not automatically repeat the operation.]"
            } else {
                preview = safe.count > 4096 ? String(safe.prefix(4096 - note.count)) + note : safe
            }
            return Settlement(result: ToolResult(callID: call.id, status: raw.outcomeUnknown ? .failed : raw.status,
                               outputSummary: preview, outputDigest: digest,
                               outcomeUnknown: raw.outcomeUnknown), receipt: nil)
        }
        let gap = incomplete || Self.sourceGap(original, tool: call.toolName)
        let receipt = await store.capture(
            conversationID: conversationID, runID: runID, callID: call.id,
            toolName: call.toolName, status: raw.status.rawValue, text: safe,
            temporary: false, executionReportedTruncation: gap)
        let retained = await store.retainedCapture(conversationID: conversationID, ref: receipt.ref)
        let valid = receipt.retained && retained?.runID == runID && retained?.callID == call.id
            && retained?.conversationID == conversationID && retained?.toolName == call.toolName
        let content = valid ? (retained?.text ?? safe) : safe
        let input = ToolResultSelectionInput(
            callID: call.id, toolName: call.toolName, text: content,
            ref: valid ? receipt.ref : nil, totalBytes: valid ? receipt.retainedBytes : safe.utf8.count,
            captureTruncated: receipt.retentionTruncated,
            executionReportedTruncation: gap, captureUnavailable: !valid)
        func projected(offered: Bool) -> ToolResult {
            let selection = ToolResultPlanner.plan(
                inputs: [input], budgetBytes: 12_000, pagingOffered: offered).items[0]
            var preview = selection.output
            if offered && (!selection.complete || gap || receipt.retentionTruncated) {
                preview += "\n[persistence=memory-only-no-durable-root. This reference expires at the end of the current run. Do not repeat the source automatically.]"
            }
            return ToolResult(callID: call.id, status: raw.status, outputSummary: preview,
                              outputDigest: digest, maximumSummaryCharacters: preview.count)
        }
        let summary = projected(offered: false)
        guard valid else { return Settlement(result: summary, receipt: nil) }
        let binding = Receipt(ref: receipt.ref, call: call,
                              summaryDigest: FloeDigest.sha256Hex(Data(summary.outputSummary.utf8)),
                              outputDigest: digest,
                              inline: config.provider.kind == .local ? nil : projected(offered: true))
        return Settlement(result: summary, receipt: binding)
    }

    func read(_ call: ToolCall) async throws -> ToolResult {
        let args = call.argumentsJSON
        let output: (text: String, exitStatus: Int32)
        do {
            guard args.count <= 4096,
                  case .object(let object) = try JSONDecoder().decode(AnyJSON.self, from: args),
                  Set(object.keys).isSubset(of: ["ref", "callID", "query", "offset", "length", "maxBytes"]),
                  !(object["ref"] != nil && object["callID"] != nil),
                  !object.values.contains(.null) else {
                throw FloeError.validationFailed("invalid tools.readResult arguments")
            }
            let input = try JSONDecoder().decode(ToolResultPagingTool.Arguments.self, from: args)
            output = try await ToolResultPagingTool(store: store).execute(input, context: context)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            output = ("status=invalid Use one literal query, an index request, or a bounded UTF-8 range.", 64)
        }
        return ToolResult(callID: call.id, status: output.exitStatus == 0 ? .ok : .failed,
                          outputSummary: output.text,
                          outputDigest: FloeDigest.sha256Hex(Data(output.text.utf8)),
                          exitStatus: output.exitStatus,
                          maximumSummaryCharacters: ToolResultPagingTool.maximumRenderedBytes)
    }
}
