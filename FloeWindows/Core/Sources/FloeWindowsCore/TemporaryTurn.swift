// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeModels
import FloeProviders

// Dedicated pipe operation. It cannot decode a store, conversation or grant.
private struct TemporaryTurn: Decodable {
    let v: Int
    let op, id, baseUrl, key, model: String
    let provider: WireProvider
    let messages: [WireStartMessage]
    let tools: [WireToolSpec]?

    func validate() throws -> URL {
        let bad = TemporaryFailure.invalidRequest
        guard v == WireProtocol.version, op == "temporary",
              !id.isEmpty, id.utf8.count <= 128, id.utf8.allSatisfy({ (33...126).contains($0) }),
              let url = URL(string: baseUrl), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !baseUrl.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              (tools != nil || host.lowercased() != "localhost" || url.scheme?.lowercased() == "https"),
              url.port != 0, !baseUrl.contains("\\"),
              url.scheme?.lowercased() == "https" || (url.scheme?.lowercased() == "http" &&
                  ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased())),
              !model.isEmpty, key.utf8.count <= 8192, key.utf8.allSatisfy({ (32...126).contains($0) }),
              key == key.trimmingCharacters(in: .whitespaces), messages.count % 2 == 1 else { throw bad }
        let names = (tools ?? []).map(\.name)
        guard names.count == Set(names).count, Set(names).isSubset(of: ["web_fetch", "web_search"]) else { throw bad }
        for (index, message) in messages.enumerated() {
            let user = index % 2 == 0
            guard message.role == (user ? "user" : "assistant"), message.images == nil,
                  !message.content.contains("\0"), !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw bad }
            if tools == nil && message.content.utf8.count > (user ? 16384 : 131072) { throw TemporaryFailure.tooLarge }
        }
        if tools == nil {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard messages.count <= 63, try encoder.encode(messages).count <= 524288 else { throw TemporaryFailure.tooLarge }
        } else {
            guard messages.last!.content.utf16.count <= 65536,
                  messages.reduce(0, { $0 + $1.content.utf16.count }) <= 524288 else { throw TemporaryFailure.tooLarge }
        }
        return url
    }
}

extension HostRunService {
    public static func temporary(read: @Sendable () throws -> Data, sink: EventSink) async {
        var id = ""
        do {
            let data = try read()
            let turn = try JSONDecoder().decode(TemporaryTurn.self, from: data)
            id = turn.id
            let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let raw, Set(raw.keys).isSubset(of: ["v","op","id","provider","model","key","baseUrl","messages","tools"]),
                  let messages = raw["messages"] as? [[String:Any]],
                  messages.allSatisfy({ Set($0.keys) == ["role","content"] }) else {
                throw TemporaryFailure.invalidRequest
            }
            let baseURL = try turn.validate()
            let tools = (turn.tools ?? []).map {
                ToolSchemaDescriptor(name: $0.name, description: $0.description,
                                     parametersJSON: $0.parameters.canonicalJSONString)
            }
            let (profile, model) = profiles(endpoint: turn.provider, baseURL: baseURL, name: turn.model,
                                            hasTools: !tools.isEmpty)
            let credentials = ProviderCredentials(apiKey: turn.key.isEmpty ? nil : turn.key)
            var request = ProviderStreamRequest(provider: profile, model: model,
                messages: turn.messages.map { ($0.role, $0.content) },
                contentMessages: turn.messages.map { ProviderMessage(role: $0.role, text: $0.content) },
                toolSchemas: tools, allToolNames: tools.map(\.name), ephemeralTransport: true)
            var seen = Set<String>()
            for round in 0..<5 {
                let calls = try await request.temporaryTurn(credentials: credentials, textOnly: turn.tools == nil) {
                    sink(.delta(id: turn.id, text: $0))
                }
                if calls.isEmpty { sink(.done(id: id)); return }
                guard round < 4, calls.count + seen.count <= 6 else { throw TemporaryFailure.tooLarge }
                let validated = try calls.map { call in
                    guard !call.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          seen.insert(call.id).inserted,
                          case .object(let args) = try JSONDecoder().decode(AnyJSON.self, from: call.argumentsJSON),
                          args.count == 1, case .string = args[call.toolName == "web_fetch" ? "url" : "query"]
                    else { throw TemporaryFailure.providerFailure }
                    return (call, args)
                }
                for (call, args) in validated {
                    sink(.tool(id: id, callId: call.id, name: call.toolName, arguments: .object(args)))
                    guard case .result(let result) = try WireInbound(jsonData: read()), result.id == id,
                          result.callId == call.id, !result.error, result.text.utf16.count <= 16000
                    else { throw TemporaryFailure.invalidRequest }
                    // The authorized response already fits this temporary turn's
                    // separate 16k UTF-16 limit. No history or capture files.
                    let text = SecretRedactor.redact(result.text, secret: credentials.apiKey)
                    let reply = ToolResult(callID: call.id, status: .ok, outputSummary: text,
                                           outputDigest: FloeDigest.sha256Hex(Data(text.utf8)),
                                           maximumSummaryCharacters: text.count)
                    request.replayedToolPairs.append(ReplayedToolPair(call: call, result: reply))
                }
            }
        } catch is CancellationError {
            sink(.cancelled(id: id))
        } catch {
            let reason = (error as? TemporaryFailure) ?? ((error as? URLError)?.code == .timedOut ? .timeout : .providerFailure)
            sink(.error(id: id, text: reason.rawValue))
        }
    }
}
