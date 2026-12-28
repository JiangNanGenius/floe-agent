// SPDX-License-Identifier: MPL-2.0
import Foundation

public enum ChecksumComparison: Sendable, Equatable {
    case match, mismatch, invalid, missing, ambiguous

    public func title(_ locale: Locale) -> String {
        let zh = locale.language.languageCode?.identifier == "zh"
        switch self {
        case .match: return zh ? "校验值一致" : "Checksums match"
        case .mismatch: return zh ? "校验值不一致" : "Checksums do not match"
        case .invalid: return zh ? "校验值或清单格式无效" : "Invalid checksum or list"
        case .missing: return zh ? "清单中没有此文件" : "File not listed"
        case .ambiguous: return zh ? "有多个同名条目" : "Multiple entries for this file"
        }
    }
}

public extension ToolboxChecksum {
    /// GNU sha256sum and BSD SHA256 output. Names are labels only, never paths to open.
    func compare(_ candidate: String, filename: String) -> ChecksumComparison {
        compare(candidate, filename: filename, windowsFilenames: false, allowHyphenatedSHA256: false)
    }

    /// Desktop compatibility only. Apple callers retain exact labels and basename matching.
    func compare(_ candidate: String, filename: String, windowsFilenames: Bool,
                 allowHyphenatedSHA256: Bool) -> ChecksumComparison {
        guard candidate.utf8.count <= 128 * 1024 else { return .invalid }
        let candidate = windowsFilenames ? String(candidate.drop(while: { $0 == "\u{feff}" })) : candidate
        func valid(_ digest: Substring) -> Bool {
            digest.utf8.count == hexadecimal.utf8.count && digest.utf8.allSatisfy {
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }
        }
        let raw = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if valid(raw[...]) { return matches(raw) ? .match : .mismatch }
        guard algorithm == .sha256, !filename.isEmpty else { return .invalid }
        var selected: String?
        var entries = 0
        for line in candidate.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#") || line.allSatisfy(\.isWhitespace) { continue }
            entries += 1
            guard entries <= 1024 else { return .invalid }
            let name: Substring, digest: Substring
            let prefixLength = allowHyphenatedSHA256 && line.starts(with: "SHA-256 (") ? 9 : 8
            let prefix = prefixLength == 9 ? "SHA-256 (" : "SHA256 ("
            if (windowsFilenames ? line.prefix(prefixLength).uppercased() == prefix : line.hasPrefix(prefix)),
               let sep = line.range(of: ") = ", options: .backwards) {
                name = line[..<sep.lowerBound].dropFirst(prefixLength)
                digest = line[sep.upperBound...]
            } else {
                digest = line.prefix(64)
                let suffix = line.dropFirst(64)
                guard suffix.hasPrefix("  ") || suffix.hasPrefix(" *") else { return .invalid }
                name = suffix.dropFirst(2)
            }
            guard valid(digest), !name.isEmpty, !name.hasSuffix("/"), !name.hasSuffix("\\"),
                  !name.utf8.contains(0) else { return .invalid }
            let basename = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last
            if windowsFilenames && (name.allSatisfy(\.isWhitespace) || name.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            })) { return .invalid }
            guard let basename else { return .invalid }
            if windowsFilenames ? String(basename).caseInsensitiveCompare(filename) == .orderedSame : basename == filename[...] {
                guard selected == nil else { return .ambiguous }
                selected = String(digest)
            }
        }
        guard entries != 0 else { return .invalid }
        guard let selected else { return .missing }
        return matches(selected) ? .match : .mismatch
    }
}
