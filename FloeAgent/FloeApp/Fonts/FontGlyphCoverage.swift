// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import UIKit
import CoreText
import FloeCore
import FloeHeavyEditorSupport

/// Bulk glyph coverage checking for font design drafts and compiled/managed
/// font binaries, plus real missing-glyph preview rendering and report export.
enum FontGlyphCoverage {
    enum Preset: String, CaseIterable, Identifiable, Sendable {
        case bilingual, ascii, latin1, custom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .bilingual: FontDesignText.t("常用中英文", "Common Chinese & English")
            case .ascii: "ASCII (95)"
            case .latin1: "Latin-1 (191)"
            case .custom: FontDesignText.t("自定义文本", "Custom text")
            }
        }
    }

    enum IssueKind: String, Codable, Sendable, Equatable {
        case missing, emptyOutline, duplicateUnicode, invalidUnicode, masterGap, invalidAdvance

        var title: String {
            switch self {
            case .missing: FontDesignText.t("缺字", "Missing")
            case .emptyOutline: FontDesignText.t("空字形", "Empty outline")
            case .duplicateUnicode: FontDesignText.t("重复映射", "Duplicate mapping")
            case .invalidUnicode: FontDesignText.t("无效编码", "Invalid Unicode")
            case .masterGap: FontDesignText.t("母版缺失", "Master gap")
            case .invalidAdvance: FontDesignText.t("字宽异常", "Invalid advance")
            }
        }
    }

    struct Issue: Identifiable, Codable, Sendable, Equatable {
        let kind: IssueKind
        let codePoint: UInt32?
        let character: String
        let glyphName: String?
        let masterName: String?
        let frequency: Int
        let message: String

        var id: String {
            "\(kind.rawValue):\(codePoint ?? 0):\(glyphName ?? ""):\(masterName ?? ""):\(message)"
        }
        var hex: String { codePoint.map { String(format: "U+%04X", $0) } ?? "—" }
    }

    struct Report: Identifiable, Codable, Sendable, Equatable {
        let fontID: String
        let fontName: String
        let masterCount: Int
        let checkedAt: Date
        let requestedCount: Int
        let coveredCount: Int
        let frequencies: [UInt32: Int]
        let issues: [Issue]

        var id: String { fontID }
        var missing: [Issue] { issues.filter { $0.kind == .missing } }
        var emptyOutlines: [Issue] { issues.filter { $0.kind == .emptyOutline } }
        var masterGaps: [Issue] { issues.filter { $0.kind == .masterGap } }
        var otherIssues: [Issue] {
            issues.filter { $0.kind != .missing && $0.kind != .emptyOutline && $0.kind != .masterGap }
        }
        var isComplete: Bool { issues.isEmpty }

        var missingCharacters: String {
            var seen = Set<UInt32>()
            return missing.compactMap { issue -> String? in
                guard let code = issue.codePoint, seen.insert(code).inserted else { return nil }
                return issue.character
            }.joined()
        }

        var summary: String {
            if isComplete {
                return FontDesignText.t("已覆盖全部 \(requestedCount) 个字符，未发现问题。",
                                        "All \(requestedCount) characters covered with no issues.")
            }
            return FontDesignText.t(
                "共 \(requestedCount) 字，已覆盖 \(coveredCount) 字；缺字 \(missing.count)，空字形 \(emptyOutlines.count)，母版缺失 \(masterGaps.count)。",
                "\(coveredCount) of \(requestedCount) covered; \(missing.count) missing, \(emptyOutlines.count) empty outlines, \(masterGaps.count) master gaps.")
        }
    }

    struct BulkSummary: Sendable, Equatable {
        let reports: [Report]
        /// Scalars no checked font can render.
        let uncoveredEverywhere: [UInt32]
        /// Scalars at least one checked font covers.
        let coveredBySomeFont: Int

        var totalFonts: Int { reports.count }
        var completeFonts: Int { reports.filter(\.isComplete).count }
    }

    /// Common Simplified Chinese + punctuation + ASCII sample used by the
    /// default one-tap check when the user has not pasted custom proof text.
    static let commonChineseSample = """
    的一是不了在人有我他这们中来上大为和国地到以说时要就出会可也你对生能而子那得于着下自之年过发后作里用道行所然家种事成方多经么去法学如都同现当没动面起看定天被得还进好小部其些主样理心她本前开但因只从想实日军者意无力它与长把机十民第公此已工使情明性知全三又关点正业外将两高间由问很最重并物手队向头文见世任听内二总加建交受让边常据安体轻服众建树装能形影红青黑白云雨雪风花雪月山水田土木金石水火光阴春秋夏冬东西南北左右前后上下中大小多少长短高低快慢新旧远近深浅轻重厚薄宽窄粗细硬软冷热暖凉干湿净脏香臭酸甜咸苦辣吃喝穿戴住行走跑跳坐立卧听说读写画唱玩乐学问思想感情道理方法技术科学文化艺术历史哲学经济社会政治法律环境健康幸福快乐平安
    ，。！？；：、“”‘’（）《》【】—…·～
    """

    static func scalars(for preset: Preset, customText: String) -> (ordered: [UInt32], frequencies: [UInt32: Int]) {
        let source: String
        switch preset {
        case .bilingual: source = commonChineseSample + customText
        case .ascii: source = String((0x20...0x7E).compactMap { Unicode.Scalar($0) }.map(Character.init))
        case .latin1: source = String((0x20...0x7E).compactMap { Unicode.Scalar($0) }.map(Character.init))
            + String((0xA0...0xFF).compactMap { Unicode.Scalar($0) }.map(Character.init))
        case .custom: source = customText
        }
        return normalize(source)
    }

    static func normalize(_ text: String) -> (ordered: [UInt32], frequencies: [UInt32: Int]) {
        var ordered: [UInt32] = []
        var seen = Set<UInt32>()
        var frequencies: [UInt32: Int] = [:]
        for scalar in text.unicodeScalars {
            let value = scalar.value
            // Skip C0/C1 controls and surrogates; keep space (0x20) and NBSP (0xA0).
            if value < 0x20 || (0x7F...0x9F).contains(value) || (0xD800...0xDFFF).contains(value) || value > 0x10FFFF {
                continue
            }
            frequencies[value, default: 0] += 1
            if seen.insert(value).inserted { ordered.append(value) }
        }
        return (ordered, frequencies)
    }

    static func isWhitespace(_ code: UInt32) -> Bool {
        code == 0x20 || code == 0xA0 || code == 0x3000 || (0x2000...0x200B).contains(code)
            || code == 0x2028 || code == 0x2029 || code == 0xFEFF
    }

    private struct GlyphRecord {
        let name: String
        let unicodes: [UInt32]
        let hasOutline: Bool
        let advance: Double?
    }

    private static func glyphRecords(_ json: EditorJSON) -> [GlyphRecord] {
        json.array.map { glyph in
            let contours = glyph["contours"].array.contains { !$0.array.isEmpty }
            let components = !glyph["components"].array.isEmpty
            let codes = glyph["unicodes"].array.compactMap { item -> UInt32? in
                guard let number = item.number, number.isFinite, number >= 0, number <= Double(UInt32.max) else { return nil }
                return UInt32(number)
            }
            return GlyphRecord(
                name: glyph["name"].string ?? "",
                unicodes: codes,
                hasOutline: contours || components,
                advance: glyph["advance"].number)
        }
    }

    /// Inspects a live font design document (`HeavyEditorDocument.content`)
    /// across the default master and every variation master.
    static func checkDesign(content: EditorJSON, fontID: String, fontName: String,
                            required: [UInt32], frequencies: [UInt32: Int]) -> Report {
        let data = content.fontDesignData
        let defaultGlyphs = glyphRecords(data["glyphs"])
        let masters = data["masters"].array
        var issues: [Issue] = []
        var mapped = Set<UInt32>()
        var usable = Set<UInt32>()
        var owner: [UInt32: String] = [:]

        func report(_ kind: IssueKind, code: UInt32?, glyph: String?, master: String?, message: String) {
            let character = code.flatMap { Unicode.Scalar($0) }.map { String($0) } ?? ""
            issues.append(Issue(kind: kind, codePoint: code, character: character,
                                glyphName: glyph, masterName: master,
                                frequency: code.flatMap { frequencies[$0] } ?? 0, message: message))
        }

        for glyph in defaultGlyphs {
            if let advance = glyph.advance, (!advance.isFinite || advance < 0) {
                report(.invalidAdvance, code: glyph.unicodes.first, glyph: glyph.name, master: nil,
                       message: FontDesignText.t("字宽 \(advance) 无效", "Invalid advance \(advance)"))
            }
            for code in glyph.unicodes {
                if code > 0x10FFFF || (0xD800...0xDFFF).contains(code) {
                    report(.invalidUnicode, code: code, glyph: glyph.name, master: nil,
                           message: FontDesignText.t("Unicode 标量无效", "Invalid Unicode scalar"))
                    continue
                }
                if let existing = owner[code] {
                    report(.duplicateUnicode, code: code, glyph: glyph.name, master: nil,
                           message: FontDesignText.t("与字形 \(existing) 重复映射", "Duplicate mapping with glyph \(existing)"))
                } else {
                    owner[code] = glyph.name
                }
                mapped.insert(code)
                if !glyph.hasOutline && !isWhitespace(code) {
                    report(.emptyOutline, code: code, glyph: glyph.name, master: nil,
                           message: FontDesignText.t("已映射但尚无轮廓或组件", "Mapped but has no contours or components"))
                } else {
                    // A space needs its advance, not an outline. Other empty
                    // slots remain mapped for diagnostics but cover no text.
                    usable.insert(code)
                }
            }
        }

        for code in required where !mapped.contains(code) {
            report(.missing, code: code, glyph: nil, master: nil,
                   message: FontDesignText.t("默认母版未映射此字符", "Not mapped in the default master"))
        }

        for master in masters {
            let masterName = master["name"].string ?? master["id"].string ?? "Master"
            let records = glyphRecords(master["glyphs"])
            let byName = Dictionary(records.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            for glyph in defaultGlyphs where glyph.hasOutline {
                guard let other = byName[glyph.name] else {
                    report(.masterGap, code: glyph.unicodes.first, glyph: glyph.name, master: masterName,
                           message: FontDesignText.t("母版 \(masterName) 缺少此字形", "Master \(masterName) is missing this glyph"))
                    continue
                }
                if !other.hasOutline {
                    report(.masterGap, code: other.unicodes.first, glyph: other.name, master: masterName,
                           message: FontDesignText.t("母版 \(masterName) 中轮廓为空", "Empty outline in master \(masterName)"))
                }
            }
        }

        let covered = required.filter { usable.contains($0) }.count
        return Report(fontID: fontID, fontName: fontName, masterCount: masters.count + 1,
                      checkedAt: Date(), requestedCount: required.count, coveredCount: covered,
                      frequencies: frequencies, issues: issues)
    }

    /// Real CoreText glyph lookup for compiled/managed font bytes. Catches
    /// `.notdef` fallback even when a font parses and registers successfully.
    static func checkFontData(_ fontData: Data, fontID: String, fontName: String,
                              required: [UInt32], frequencies: [UInt32: Int]) throws -> Report {
        guard !fontData.isEmpty,
              let descriptors = CTFontManagerCreateFontDescriptorsFromData(fontData as CFData) as? [CTFontDescriptor],
              let descriptor = descriptors.first else { throw FontDesignError.invalidOutput }
        let font = CTFontCreateWithFontDescriptor(descriptor, 1000, nil)
        var issues: [Issue] = []
        var covered = 0
        for code in required {
            guard var utf16 = Unicode.Scalar(code).flatMap({ Array(String($0).utf16) }) else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
            let ok = CTFontGetGlyphsForCharacters(font, &utf16, &glyphs, utf16.count)
            let scalarGlyph = glyphs.first ?? 0
            if ok, scalarGlyph != 0 {
                covered += 1
            } else {
                let character = String(Unicode.Scalar(code)!)
                issues.append(Issue(
                    kind: .missing, codePoint: code, character: character, glyphName: nil, masterName: nil,
                    frequency: frequencies[code] ?? 0,
                    message: FontDesignText.t("编译字体中无此字形（回退为缺字框）", "No glyph in compiled font (renders as .notdef)")))
            }
        }
        return Report(fontID: fontID, fontName: fontName, masterCount: 1,
                      checkedAt: Date(), requestedCount: required.count, coveredCount: covered,
                      frequencies: frequencies, issues: issues)
    }

    /// Bulk check across multiple managed/bundled/compiled fonts. Reports
    /// which characters have no coverage in ANY checked font.
    static func checkBulk(fonts: [(id: String, name: String, data: Data)],
                          required: [UInt32], frequencies: [UInt32: Int]) async throws -> BulkSummary {
        var reports: [Report] = []
        for font in fonts {
            try Task.checkCancellation()
            if let report = try? checkFontData(font.data, fontID: font.id, fontName: font.name,
                                               required: required, frequencies: frequencies) {
                reports.append(report)
            }
            await Task.yield()
        }
        var coveredUnion = Set<UInt32>()
        for report in reports {
            let missingCodes = Set(report.missing.compactMap(\.codePoint))
            for code in required where !missingCodes.contains(code) { coveredUnion.insert(code) }
        }
        let uncovered = required.filter { !coveredUnion.contains($0) }
        return BulkSummary(reports: reports, uncoveredEverywhere: uncovered, coveredBySomeFont: coveredUnion.count)
    }

    // MARK: - Missing-glyph preview & export

    struct ExportedReport: Sendable {
        let markdownURL: URL
        let jsonURL: URL
        let missingCharactersURL: URL
        let previewURLs: [URL]
        let lease: ScratchLeaseToken?
    }

    /// Renders real PNG preview pages showing sample-text tofu boxes and a
    /// labeled grid of missing/empty characters. Paginates at 96 glyphs/page
    /// so even large CJK gaps export sharp, bounded images.
    @MainActor static func renderPreviewPages(report: Report, sampleText: String) -> [Data] {
        let perPage = 96
        let items = report.missing + report.emptyOutlines
        let pageCount = max(1, Int(ceil(Double(max(1, items.count)) / Double(perPage))))
        let width: CGFloat = 1200, height: CGFloat = 1600
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return (0..<pageCount).map { pageIndex in
            UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { _ in
                UIColor.white.setFill()
                UIRectFill(CGRect(x: 0, y: 0, width: width, height: height))
                let titleAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: 38), .foregroundColor: UIColor.black
                ]
                let bodyAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 24), .foregroundColor: UIColor.darkGray
                ]
                (report.fontName as NSString).draw(at: CGPoint(x: 60, y: 48), withAttributes: titleAttrs)
                let subtitle = FontDesignText.t(
                    "缺字预览 · 第 \(pageIndex + 1)/\(pageCount) 页 · 覆盖 \(report.coveredCount)/\(report.requestedCount) · 缺字 \(report.missing.count) · 空字形 \(report.emptyOutlines.count)",
                    "Missing glyph preview · Page \(pageIndex + 1)/\(pageCount) · Covered \(report.coveredCount)/\(report.requestedCount) · Missing \(report.missing.count) · Empty \(report.emptyOutlines.count)")
                (subtitle as NSString).draw(at: CGPoint(x: 60, y: 104), withAttributes: bodyAttrs)

                let missingSet = Set(report.missing.compactMap(\.codePoint))
                let sample = sampleText.isEmpty ? report.missing.prefix(40).map(\.character).joined() : sampleText
                let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byWordWrapping
                let attributed = NSMutableAttributedString(string: String(sample.prefix(220)), attributes: [
                    .font: UIFont.systemFont(ofSize: 34), .foregroundColor: UIColor.black, .paragraphStyle: paragraph
                ])
                let prefix = String(sample.prefix(220))
                var utf16Offset = 0
                for scalar in prefix.unicodeScalars {
                    let length = String(scalar).utf16.count
                    if missingSet.contains(scalar.value) {
                        attributed.addAttributes([
                            .foregroundColor: UIColor.systemRed,
                            .backgroundColor: UIColor.systemRed.withAlphaComponent(0.16),
                            .underlineStyle: NSUnderlineStyle.single.rawValue
                        ], range: NSRange(location: utf16Offset, length: length))
                    }
                    utf16Offset += length
                }
                attributed.draw(in: CGRect(x: 60, y: 156, width: width - 120, height: 180))
                UIColor.lightGray.setStroke()
                UIRectFrame(CGRect(x: 60, y: 150, width: width - 120, height: 192))

                let columns = 8, cellW = (width - 120) / CGFloat(columns), cellH: CGFloat = 132
                let start = pageIndex * perPage
                let slice = items.dropFirst(start).prefix(perPage)
                for (offset, issue) in slice.enumerated() {
                    let col = offset % columns, row = offset / columns
                    let x = 60 + CGFloat(col) * cellW, y = 370 + CGFloat(row) * cellH
                    let cell = CGRect(x: x + 4, y: y + 4, width: cellW - 8, height: cellH - 8)
                    let tint: UIColor = issue.kind == .missing ? .systemRed : .systemOrange
                    tint.withAlphaComponent(0.08).setFill()
                    UIRectFill(cell)
                    tint.setStroke()
                    let border = UIBezierPath(rect: cell.insetBy(dx: 0.5, dy: 0.5))
                    border.lineWidth = 1.5
                    if issue.kind == .emptyOutline { border.setLineDash([6, 4], count: 2, phase: 0) }
                    border.stroke()
                    let charAttrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 48), .foregroundColor: tint
                    ]
                    let charRect = CGRect(x: cell.minX, y: cell.minY + 8, width: cell.width, height: 56)
                    (issue.character as NSString).draw(in: charRect, withAttributes: charAttrs)
                    let label = "\(issue.hex)  ×\(issue.frequency)"
                    (label as NSString).draw(at: CGPoint(x: cell.minX + 10, y: cell.maxY - 30), withAttributes: [
                        .font: UIFont.monospacedSystemFont(ofSize: 16, weight: .regular), .foregroundColor: UIColor.darkGray
                    ])
                }
            }.pngData()
        }.compactMap { $0 }
    }

    /// Exports the bilingual Markdown report, machine-readable JSON, plain
    /// missing-character list and PNG missing-glyph previews into a leased
    /// scratch folder for sharing.
    @MainActor static func export(report: Report, sampleText: String) async throws -> ExportedReport {
        let folder = try FloeScratch.makeDirectory(purpose: "fonts")
        let lease = await StorageCleanupLeaseCenter.shared.acquireToken(path: folder.path)
        var success = false
        defer {
            if !success {
                try? FileManager.default.removeItem(at: folder)
                lease?.release()
            }
        }
        let stem = NotesExport.fileName(report.fontName)
        let markdownURL = folder.appendingPathComponent("\(stem)-glyph-report.md")
        let jsonURL = folder.appendingPathComponent("\(stem)-glyph-report.json")
        let charsURL = folder.appendingPathComponent("\(stem)-missing-chars.txt")

        var md = """
        # \(report.fontName) · \(FontDesignText.t("字形检查报告", "Glyph coverage report"))

        - \(FontDesignText.t("检查时间", "Checked at")): \(report.checkedAt.formatted(date: .abbreviated, time: .shortened))
        - \(FontDesignText.t("母版数", "Masters")): \(report.masterCount)
        - \(FontDesignText.t("覆盖", "Coverage")): \(report.coveredCount) / \(report.requestedCount)
        - \(FontDesignText.t("缺字", "Missing")): \(report.missing.count)
        - \(FontDesignText.t("空字形", "Empty outlines")): \(report.emptyOutlines.count)
        - \(FontDesignText.t("母版缺失", "Master gaps")): \(report.masterGaps.count)

        """
        func table(_ title: String, _ rows: [Issue]) {
            guard !rows.isEmpty else { return }
            md += "\n## \(title) (\(rows.count))\n\n"
            md += "| \(FontDesignText.t("字符", "Char")) | Unicode | \(FontDesignText.t("次数", "Count")) | \(FontDesignText.t("字形", "Glyph")) | \(FontDesignText.t("母版", "Master")) | \(FontDesignText.t("说明", "Detail")) |\n"
            md += "| --- | --- | ---: | --- | --- | --- |\n"
            for issue in rows {
                let char = issue.character.replacingOccurrences(of: "|", with: "\\|")
                let detail = issue.message.replacingOccurrences(of: "|", with: "\\|")
                md += "| \(char) | \(issue.hex) | \(issue.frequency) | \(issue.glyphName ?? "—") | \(issue.masterName ?? "—") | \(detail) |\n"
            }
        }
        table(FontDesignText.t("缺字", "Missing glyphs"), report.missing)
        table(FontDesignText.t("空字形", "Empty outlines"), report.emptyOutlines)
        table(FontDesignText.t("母版缺失", "Master gaps"), report.masterGaps)
        table(FontDesignText.t("其他问题", "Other issues"), report.otherIssues)
        try Data(md.utf8).write(to: markdownURL, options: .atomic)

        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: jsonURL, options: .atomic)
        try Data(report.missingCharacters.utf8).write(to: charsURL, options: .atomic)

        var previewURLs: [URL] = []
        for (index, png) in renderPreviewPages(report: report, sampleText: sampleText).enumerated() {
            let url = folder.appendingPathComponent("\(stem)-missing-\(index + 1).png")
            try png.write(to: url, options: .atomic)
            previewURLs.append(url)
        }
        success = true
        return ExportedReport(markdownURL: markdownURL, jsonURL: jsonURL,
                              missingCharactersURL: charsURL, previewURLs: previewURLs, lease: lease)
    }
}
#endif
