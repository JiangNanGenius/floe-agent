// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeLinuxCore

/// Only the public, package-local index is read. Never open task state or provider credentials.
struct ProviderDirectory: Decodable {
    struct Row: Decodable {
        let id: String
        let name: String
        let aliases: [String]
        let api: String
        let endpoint: String
        let models: [String]
    }

    struct Match: Encodable {
        let id: String
        let name: String
        let api: String
        let endpoint: String
        let models: [String]
    }

    let version: Int
    let providers: [Row]
    static let file = "cli-providers.json"

    private static func clean(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 1024 && text.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return false
            default: return true
            }
        }
    }

    private static func valid(_ row: Row) -> Bool {
        let suffix: String
        switch row.api {
        case "openai": suffix = "/chat/completions"
        case "anthropic": suffix = "/v1/messages"
        default: return false
        }
        guard clean(row.id), clean(row.name), clean(row.endpoint),
              row.aliases.allSatisfy(clean), !row.models.isEmpty, row.models.allSatisfy(clean),
              let address = URLComponents(string: row.endpoint), address.scheme == "https",
              address.host?.isEmpty == false, address.user == nil, address.password == nil,
              address.fragment == nil, address.query == nil, address.path.hasSuffix(suffix)
        else { return false }
        return true
    }

    private static func normalized(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased()
    }

    static func run(_ tokens: [String], guide: CommandGuide) throws {
        let usage = FloeLinuxHostError.usage(guide.chinese
            ? "请用 floe-linux help providers 查看筛选方式。"
            : "See floe-linux help providers for filters.")
        var args = tokens.dropFirst()
        var options = [String: String]()
        while let flag = args.popFirst() {
            guard options[flag] == nil else { throw usage }
            switch flag {
            case "--compact", "--human":
                options[flag] = "1"
            case "--api", "--provider", "--search":
                guard let value = args.popFirst(), !value.hasPrefix("--"), clean(value),
                      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw usage }
                options[flag] = value
            default: throw usage
            }
        }
        let human = options["--human"] != nil
        let compact = options["--compact"] != nil
        guard !(human && compact) else { throw usage }
        if let api = options["--api"], api != "openai" && api != "anthropic" { throw usage }

        let missing = FloeLinuxHostError.usage(guide.chinese
            ? "无法读取随包目录，请保留完整解压目录。仍可手动指定模型和地址。"
            : "Keep the bundled catalog beside the CLI. Manual model and endpoint flags still work.")
        let fileURL = guide.directory.appendingPathComponent(file)
        guard let info = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= 1_048_576,
              let data = try? Data(contentsOf: fileURL), data.count == size,
              let directory = try? JSONDecoder().decode(Self.self, from: data),
              directory.version == 1, (1...256).contains(directory.providers.count),
              directory.providers.allSatisfy(valid)
        else { throw missing }

        let terms = normalized(options["--search"] ?? "").split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var hits: [Match] = []
        for row in directory.providers {
            if let filter = options["--api"], filter != row.api { continue }
            if let id = options["--provider"], normalized(id) != normalized(row.id) { continue }
            let fields = normalized(([row.id, row.name, row.endpoint] + row.aliases).joined(separator: " "))
            let remaining = terms.filter { !fields.contains($0) }
            let models = remaining.isEmpty ? row.models : row.models.filter { model in
                let candidate = normalized(model)
                return remaining.allSatisfy { candidate.contains($0) }
            }
            if !models.isEmpty {
                hits.append(Match(id: row.id, name: row.name, api: row.api, endpoint: row.endpoint, models: models))
            }
        }
        if !human {
            try emit(hits, compact: compact)
            return
        }
        if hits.isEmpty {
            print(guide.chinese ? "没有匹配的对话模型。" : "No matching chat models.")
            return
        }
        print(guide.chinese ? "本地目录 · 未核验账户权限" : "Local catalog · account access not checked")
        for hit in hits {
            print("\n\(hit.name) [\(hit.id)] · \(hit.models.count)")
            print("  --api \(hit.api)")
            print("  --endpoint \(hit.endpoint)")
            if options["--provider"] != nil || !terms.isEmpty {
                for model in hit.models { print("  --model \(model)") }
            }
        }
        if options["--provider"] == nil && terms.isEmpty {
            print(guide.chinese ? "\n加 --provider ID 查看模型。" : "\nAdd --provider ID to see model IDs.")
        }
    }
}
