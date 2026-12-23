// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Parse only a credential operation's own, already bound user turn. This
/// matcher is never run on a draft, document, title, tool reply or chat stream.
enum LocalCredentialIntent {
    struct Service {
        let id: UUID
        let name: String?
        let host: String?
    }

    enum Decision: Equatable {
        case set(UUID), delete(UUID), add, clarify
    }

    private static func escaped(_ value: String) -> String {
        NSRegularExpression.escapedPattern(for: value)
    }

    private static func matches(_ phrase: String, _ pattern: String) -> Bool {
        phrase.range(of: #"(?i)\A"# + pattern + #"[。.!！]?\z"#, options: .regularExpression) != nil
    }

    static func resolve(_ text: String, services: [Service], newURL: String? = nil,
                        model: String? = nil, newName: String? = nil) -> Decision {
        guard text.utf8.prefix(2049).count <= 2048, services.count <= 256 else { return .clarify }
        var phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only the ingress projection can create an eligible value. Its
        // presence here is grammatical, never proof of ownership or consent.
        let placeholder = #"⟨credential:[0-9a-fA-F-]{36}⟩"#
        phrase = phrase.replacingOccurrences(of: placeholder, with: "§", options: .regularExpression)
        let markerCount = phrase.filter { $0 == "§" }.count
        guard markerCount <= 1, !text.contains("§"), !phrase.contains("⟨"),
              phrase.rangeOfCharacter(from: .controlCharacters.subtracting(.newlines)) == nil else { return .clarify }
        // Bound whitespace runs before matching optional grammar. Preserve
        // non-ASCII service labels and never interpolate unescaped names.
        guard !phrase.contains("\n"), !phrase.contains("\r") else { return .clarify }
        phrase = phrase.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let prefix = #"(?:(?:请|麻烦)?(?:帮我|给我|替我)?|please\s+)\s*"#
        let key = #"(?:api\s*(?:key|密钥)|密钥|秘钥|令牌|key|token)"#
        let deletion = #"(?:删除|清除|清空|移除|删掉|删了|delete|remove|clear)"#
        let change = #"(?:设置|更新|修改|替换|覆盖|新增|添加|配置|更换|换成|set|update|replace|configure|add)"#
        let value = #"(?:\s*(?:是|为|到|改为|换成|设为|替换为|[:：=]|to|with)?\s*§)?"#
        let sep = #" *(?:[,，、:：] *)?"#
        let join = #"\s*(?:的|服务的)?\s*"#
        var hits = Set<UUID>()
        var removing = false
        for service in services {
            for name in [service.id.uuidString, service.name, service.host].compactMap({ $0 }) {
                guard !name.isEmpty, name.utf8.prefix(129).count <= 128, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.contains("  "), phrase.range(of: name, options: .caseInsensitive) != nil,
                      name.range(of: #"\A[\p{L}\p{N}._+@()\[\] -]+\z"#, options: .regularExpression) != nil else { continue }
                let target = escaped(name)
                let object = "(?:\(target)\(join)\(key)|\(key)\\s+(?:for|of)\\s+\(target))"
                let deletePatterns = [
                    prefix + deletion + #"\s*(?:我的|the\s+|my\s+)?"# + object,
                    prefix + #"(?:把|将)\s*"# + object + #"\s*"# + deletion,
                ]
                if markerCount == 0 && deletePatterns.contains(where: { matches(phrase, $0) }) {
                    hits.insert(service.id)
                    removing = true
                    break
                }
                let setPatterns = [
                    prefix + change + #"\s*(?:我的|the\s+|my\s+)?"# + object + value,
                    prefix + change + #"\s*"# + target + sep + key + value,
                    prefix + change + #"\s*"# + target + sep + "§",
                    prefix + #"(?:把|将)\s*"# + object + #"\s*"# + change + value,
                    prefix + #"(?:给|为)\s*"# + target + #"\s*"# + change + #"\s*"# + key + value,
                ]
                if setPatterns.contains(where: { matches(phrase, $0) }) { hits.insert(service.id); break }
            }
        }
        if hits.count == 1, let id = hits.first { return removing ? .delete(id) : .set(id) }
        guard hits.isEmpty, let newURL, let model, let newName,
              newURL.utf8.count <= 512, !newURL.isEmpty, phrase.contains(newURL), phrase.contains(model),
              let parts = URLComponents(string: newURL), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, !newURL.contains("\\"),
              newName.utf8.count <= 80, model.utf8.count <= 128,
              newName.range(of: #"^[\p{L}\p{N}._ -]+$"#, options: .regularExpression) != nil,
              model.range(of: #"^[a-zA-Z0-9_./:-]+$"#, options: .regularExpression) != nil,
              !services.contains(where: { $0.name?.caseInsensitiveCompare(newName) == .orderedSame }) else { return .clarify }
        let address = #"(?:地址|接口|base\s*url|url|at)?"# + sep + "(?-i:" + escaped(newURL) + ")"
        let modelPart = #"(?:模型|model)?"# + sep + "(?-i:" + escaped(model) + ")"
        let keyPart = key + value
        let addPrefix = prefix + change + #"\s*(?:供应商|服务商|服务|provider\s*)?\s*"# + escaped(newName) + sep
        let order = [[address,modelPart,keyPart],[address,keyPart,modelPart],[keyPart,address,modelPart],
                     [modelPart,address,keyPart],[modelPart,keyPart,address],[keyPart,modelPart,address]]
        return order.contains(where: { matches(phrase, addPrefix + $0.joined(separator: sep)) }) ? .add : .clarify
    }
}

#if canImport(FloeSecurity)
import FloeSecurity

extension LocalCredentialIntent {
    /// This extra label applies only to directly submitted local settings
    /// requests. Keep the ordinary scanner and its projection for all others.
    static func ingress(_ goal: String, local: Bool) -> SecretIngressResult {
        var input = SecretIngressScanner.scan(goal)
        guard local, input.captures.isEmpty, goal.utf8.prefix(2049).count <= 2048,
              !goal.contains("⟨"), !goal.contains("\n"),
              goal.range(of: #"^\s*(?:请|麻烦)?(?:帮我|给我|替我)?(?:把|将|为|给|设置|更新|修改|替换|覆盖|新增|添加|配置|更换)"#, options: .regularExpression) != nil,
              let pattern = try? NSRegularExpression(pattern: #"(?i)(?:密钥|秘钥|令牌|api[ _-]?key)\s*(?:是|为|改为|换成|设为|[:：=])\s*([a-z0-9_.+/~=-]{4,512})(?=[\s，,。！]|\z)"#)
        else { return input }
        let labels = pattern.matches(in: goal, range: NSRange(goal.startIndex..., in: goal))
        guard labels.count == 1, let match = labels.first,
              let region = Range(match.range(at: 1), in: goal) else { return input }
        let value = String(goal[region])
        guard !["null", "none", "empty", "blank", "reset", "unchanged", "example"].contains(value.lowercased()) else { return input }
        let capture = CapturedSecret(label: "API key", value: Data(value.utf8))
        input.sanitizedText.replaceSubrange(region, with: capture.placeholder)
        input.captures = [capture]
        return input
    }
}
#endif
