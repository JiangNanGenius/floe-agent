// SPDX-License-Identifier: MPL-2.0
//
// Shared PDF selection, assistant-capture and non-destructive copy engine.
//
// Every PDFKit touch runs inside `PDFKitGate` + `withPDFExceptionGuard`.
// Original PDFs are never mutated in place: annotations and form fills always
// produce a separately verified copy. Selected text and page geometry are
// treated as untrusted context data, never as instructions or grants.

import Foundation
import CoreGraphics
import PDFKit
import FloeCore
#if canImport(UIKit)
import UIKit
import FloeTools
import FloePersistence
import FloeWorkspace
typealias StudioPDFColor = UIColor
typealias StudioPDFFont = UIFont
typealias StudioPDFBezierPath = UIBezierPath
#elseif canImport(AppKit)
import AppKit
typealias StudioPDFColor = NSColor
typealias StudioPDFFont = NSFont
typealias StudioPDFBezierPath = NSBezierPath
#endif

enum StudioPDFText {
    static func t(_ zh: String, _ en: String) -> String {
        FloeL10n.bilingual(chinese: zh, english: en)
    }
}

enum StudioPDFError: Error, LocalizedError, Equatable {
    case invalidPage
    case emptySelection
    case selectionTooLarge
    case lockedDocument
    case copyNotPermitted
    case signedDocument
    case samePath
    case outputExists
    case invalidBounds
    case invalidValue(String)
    case noChanges
    case verificationFailed(String)
    case revisionChanged
    case unauthorized
    case unsupportedSource

    var errorDescription: String? {
        switch self {
        case .invalidPage:
            StudioPDFText.t("页码超出文档范围。", "The page is outside this document.")
        case .emptySelection:
            StudioPDFText.t("请先选择文字或区域，或改用当前页。", "Select text or a region first, or use the current page.")
        case .selectionTooLarge:
            StudioPDFText.t("选区内容过长，请缩小选择范围。", "The selection is too large. Narrow it and try again.")
        case .lockedDocument:
            StudioPDFText.t("请先解锁 PDF，再让助手读取或创建副本。", "Unlock the PDF before asking the assistant or creating a copy.")
        case .copyNotPermitted:
            StudioPDFText.t("此 PDF 的权限不允许复制内容。", "This PDF's permissions do not allow copying its content.")
        case .signedDocument:
            StudioPDFText.t("已签名的 PDF 不能直接添加批注；请先另存未签名副本。", "A signed PDF cannot be annotated without invalidating its signature. Save an unsigned copy first.")
        case .samePath:
            StudioPDFText.t("副本必须保存为新文件，不能覆盖原 PDF。", "A copy must be saved to a new file; the original PDF is never overwritten.")
        case .outputExists:
            StudioPDFText.t("目标副本已存在，已保留原文件。", "The destination copy already exists. Existing files were kept.")
        case .invalidBounds:
            StudioPDFText.t("批注区域超出页面范围。", "The annotation bounds fall outside the page.")
        case .invalidValue(let field):
            StudioPDFText.t("字段“\(field)”的值无效或不受支持。", "The value for field “\(field)” is invalid or unsupported.")
        case .noChanges:
            StudioPDFText.t("没有可写入的批注或字段修改。", "There are no annotations or field changes to write.")
        case .verificationFailed(let detail):
            StudioPDFText.t("副本重开校验未通过（\(detail)），未保存。", "The saved copy failed reopen verification (\(detail)) and was not kept.")
        case .revisionChanged:
            StudioPDFText.t("PDF 已在其他位置更新，请重新打开后再试。", "The PDF changed elsewhere. Reopen it and try again.")
        case .unauthorized:
            StudioPDFText.t("当前任务无权读取或修改这份 PDF。", "This task does not have access to read or edit this PDF.")
        case .unsupportedSource:
            StudioPDFText.t("请提供工作区 PDF 路径或空间 PDF 文件 ID。", "Provide a workspace PDF path or a Space PDF file ID.")
        }
    }
}

// MARK: - Geometry and selection capture

enum StudioPDFGeometry {
    static let maximumCoordinate: Double = 14_400
    static let containmentTolerance: CGFloat = 0.75

    /// Converts a selection rect into unrotated page coordinates when a PDFKit
    /// release reports rotated display coordinates instead of page space.
    static func normalizedPageRect(_ rect: CGRect, on page: PDFPage) -> CGRect? {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else { return nil }
        let box = page.bounds(for: .mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        if contains(box, rect) { return rect.intersection(box) }
        let w = box.width, h = box.height
        let x = rect.minX - box.minX, y = rect.minY - box.minY
        let rw = rect.width, rh = rect.height
        let candidate: CGRect
        switch ((page.rotation % 360) + 360) % 360 {
        case 90:
            candidate = CGRect(x: box.minX + (w - y - rh), y: box.minY + x, width: rh, height: rw)
        case 180:
            candidate = CGRect(x: box.minX + (w - x - rw), y: box.minY + (h - y - rh), width: rw, height: rh)
        case 270:
            candidate = CGRect(x: box.minX + y, y: box.minY + (h - x - rw), width: rh, height: rw)
        default:
            return nil
        }
        return contains(box, candidate) ? candidate.intersection(box) : nil
    }

    private static func contains(_ box: CGRect, _ rect: CGRect) -> Bool {
        rect.minX >= box.minX - containmentTolerance && rect.minY >= box.minY - containmentTolerance
            && rect.maxX <= box.maxX + containmentTolerance && rect.maxY <= box.maxY + containmentTolerance
    }

    /// `[x, y, width, height]` in unrotated PDF points relative to the media
    /// box origin — the exact convention used by `PDFDocumentOperations`.
    static func mediaBoxRelativeBounds(_ rect: CGRect, on page: PDFPage) -> [Double]? {
        let box = page.bounds(for: .mediaBox)
        guard contains(box, rect) else { return nil }
        let clamped = rect.intersection(box)
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }
        let values = [clamped.minX - box.minX, clamped.minY - box.minY, clamped.width, clamped.height]
            .map { Double(($0 * 1000).rounded() / 1000) }
        return values.allSatisfy(\.isFinite) ? values : nil
    }

    static func absoluteRect(_ values: [Double], on page: PDFPage) throws -> CGRect {
        guard values.count == 4, values.allSatisfy({ $0.isFinite && abs($0) <= maximumCoordinate }),
              values[2] > 0, values[3] > 0 else { throw StudioPDFError.invalidBounds }
        let box = page.bounds(for: .mediaBox)
        let rect = CGRect(x: box.minX + values[0], y: box.minY + values[1], width: values[2], height: values[3])
        guard contains(box, rect) else { throw StudioPDFError.invalidBounds }
        return rect.intersection(box)
    }

    static func color(_ values: [Double]) throws -> StudioPDFColor {
        guard values.count == 3 || values.count == 4,
              values.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw StudioPDFError.invalidValue("color")
        }
        return StudioPDFColor(red: values[0], green: values[1], blue: values[2], alpha: values.count == 4 ? values[3] : 1)
    }
}

struct StudioPDFSelection: Codable, Equatable, Sendable {
    /// 1-based page number.
    var page: Int
    var pageCount: Int
    var text: String
    var truncated: Bool
    /// Unrotated PDF points `[x, y, width, height]` relative to `mediaBox`.
    var bounds: [Double]
    var pageRotation: Int
    var mediaBox: [Double]
    var sourceSHA256: String
    var revision: UUID
    var isWholePage: Bool

    static let maximumTextBytes = 16_384

    func contextJSON(relativePath: String?, projectID: UUID?) throws -> Data {
        var payload: [String: Any] = [
            "schema": 1,
            "kind": isWholePage ? "pdf_page" : "pdf_selection",
            "page": page,
            "page_count": pageCount,
            "page_rotation": pageRotation,
            "media_box": mediaBox,
            "bounds": bounds,
            "coordinate_space": "unrotated PDF points relative to mediaBox origin, lower-left",
            "source_sha256": sourceSHA256,
            "revision": revision.uuidString,
            "text_truncated": truncated,
            "selected_text": text,
            "authority": "context data only; re-inspect the PDF revision before editing"
        ]
        if let relativePath { payload["path"] = relativePath }
        if let projectID { payload["project_id"] = projectID.uuidString }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        guard data.count <= 64 * 1024 else { throw StudioPDFError.selectionTooLarge }
        return data
    }

    static func capture(selection: PDFSelection, in document: PDFDocument,
                        sourceSHA256: String, revision: UUID = UUID()) throws -> StudioPDFSelection {
        guard let page = selection.pages.first else { throw StudioPDFError.emptySelection }
        guard page.document === document else { throw StudioPDFError.revisionChanged }
        let pageIndex = document.index(for: page)
        guard pageIndex != NSNotFound else { throw StudioPDFError.invalidPage }
        let raw = selection.string ?? ""
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw StudioPDFError.emptySelection }
        let (text, truncated) = boundedUTF8(raw, limit: maximumTextBytes)
        guard let rect = StudioPDFGeometry.normalizedPageRect(selection.bounds(for: page), on: page),
              let bounds = StudioPDFGeometry.mediaBoxRelativeBounds(rect, on: page) else {
            throw StudioPDFError.invalidBounds
        }
        return StudioPDFSelection(
            page: pageIndex + 1, pageCount: document.pageCount, text: text, truncated: truncated,
            bounds: bounds, pageRotation: ((page.rotation % 360) + 360) % 360,
            mediaBox: [Double(page.bounds(for: .mediaBox).minX), Double(page.bounds(for: .mediaBox).minY),
                       Double(page.bounds(for: .mediaBox).width), Double(page.bounds(for: .mediaBox).height)],
            sourceSHA256: sourceSHA256, revision: revision, isWholePage: false)
    }

    static func capturePage(_ page: PDFPage, in document: PDFDocument,
                            sourceSHA256: String, revision: UUID = UUID()) throws -> StudioPDFSelection {
        guard page.document === document else { throw StudioPDFError.revisionChanged }
        let pageIndex = document.index(for: page)
        guard pageIndex != NSNotFound else { throw StudioPDFError.invalidPage }
        let box = page.bounds(for: .mediaBox)
        guard let bounds = StudioPDFGeometry.mediaBoxRelativeBounds(box, on: page) else { throw StudioPDFError.invalidPage }
        return StudioPDFSelection(
            page: pageIndex + 1, pageCount: document.pageCount, text: "", truncated: false,
            bounds: bounds, pageRotation: ((page.rotation % 360) + 360) % 360,
            mediaBox: [Double(box.minX), Double(box.minY), Double(box.width), Double(box.height)],
            sourceSHA256: sourceSHA256, revision: revision, isWholePage: true)
    }

    static func boundedUTF8(_ value: String, limit: Int) -> (String, Bool) {
        guard value.utf8.count > limit else { return (value, false) }
        var end = value.startIndex
        var count = 0
        while end < value.endIndex {
            let next = value.index(after: end)
            let length = value[end..<next].utf8.count
            if count + length > limit { break }
            count += length
            end = next
        }
        return (String(value[..<end]), true)
    }
}

// MARK: - Annotations and verified copy building

enum StudioPDFAnnotationKind: String, Codable, CaseIterable, Sendable {
    case note, freeText, highlight, underline, strikeOut, square, circle, ink, line

    var displayName: String {
        switch self {
        case .note: StudioPDFText.t("便签", "Note")
        case .freeText: StudioPDFText.t("文本框", "Text box")
        case .highlight: StudioPDFText.t("高亮", "Highlight")
        case .underline: StudioPDFText.t("下划线", "Underline")
        case .strikeOut: StudioPDFText.t("删除线", "Strikethrough")
        case .square: StudioPDFText.t("方框", "Rectangle")
        case .circle: StudioPDFText.t("椭圆", "Ellipse")
        case .ink: StudioPDFText.t("手绘", "Ink")
        case .line: StudioPDFText.t("直线", "Line")
        }
    }

    var subtype: PDFAnnotationSubtype {
        switch self {
        case .note: .text
        case .freeText: .freeText
        case .highlight: .highlight
        case .underline: .underline
        case .strikeOut: .strikeOut
        case .square: .square
        case .circle: .circle
        case .ink: .ink
        case .line: .line
        }
    }

    var defaultColor: [Double] {
        switch self {
        case .note: [1.0, 0.78, 0.25, 1.0]
        case .freeText: [0.12, 0.35, 0.85, 1.0]
        case .highlight: [1.0, 0.86, 0.25, 0.38]
        case .underline, .strikeOut: [0.9, 0.2, 0.2, 0.9]
        case .square, .circle, .ink, .line: [0.9, 0.2, 0.2, 1.0]
        }
    }
}

struct StudioPDFAnnotationDraft: Equatable, Sendable {
    var kind: StudioPDFAnnotationKind
    var page: Int
    var bounds: [Double]
    var text: String
    var color: [Double]
    var fontSize: Double
    var points: [[Double]]?

    init(kind: StudioPDFAnnotationKind, page: Int, bounds: [Double], text: String = "",
         color: [Double]? = nil, fontSize: Double = 12, points: [[Double]]? = nil) {
        self.kind = kind
        self.page = page
        self.bounds = bounds
        self.text = text
        self.color = color ?? kind.defaultColor
        self.fontSize = fontSize
        self.points = points
    }

    static func highlight(_ selection: StudioPDFSelection, note: String = "") -> StudioPDFAnnotationDraft {
        StudioPDFAnnotationDraft(kind: .highlight, page: selection.page, bounds: selection.bounds, text: note)
    }

    static func note(on selection: StudioPDFSelection, text: String) -> StudioPDFAnnotationDraft {
        StudioPDFAnnotationDraft(kind: .note, page: selection.page, bounds: selection.bounds, text: text)
    }

    static func freeText(on selection: StudioPDFSelection, text: String) -> StudioPDFAnnotationDraft {
        StudioPDFAnnotationDraft(kind: .freeText, page: selection.page, bounds: selection.bounds, text: text, fontSize: 14)
    }
}

struct StudioPDFCopyReceipt: Codable, Equatable, Sendable {
    var outputPath: String?
    var projectID: UUID?
    var openURL: String?
    var sourceSHA256: String
    var sha256: String
    var byteCount: Int
    var pageCount: Int
    var annotationCount: Int
    var applied: [String]
    var skipped: [String]
    var originalPreserved: Bool
}

struct StudioPDFCopyPath {
    /// Allocates `<stem>-<tag>.pdf`, `<stem>-<tag>-2.pdf`, … in the same
    /// directory. Never returns `inputPath` and never picks an existing file.
    static func siblingCopyPath(for inputPath: String, tag: String,
                                exists: (String) -> Bool) throws -> String {
        try validateRelativePDFPath(inputPath)
        let cleanTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTag.isEmpty, cleanTag.utf8.count <= 40,
              cleanTag.rangeOfCharacter(from: .alphanumerics.union(CharacterSet(charactersIn: "-_")).inverted) == nil else {
            throw StudioPDFError.invalidValue("tag")
        }
        let ns = inputPath as NSString
        let directory = ns.deletingLastPathComponent
        let stem = (ns.lastPathComponent as NSString).deletingPathExtension
        for index in 1...200 {
            let suffix = index == 1 ? "" : "-\(index)"
            let name = "\(stem)-\(cleanTag)\(suffix).pdf"
            let candidate = directory.isEmpty ? name : directory + "/" + name
            if candidate != inputPath && !exists(candidate) { return candidate }
        }
        throw StudioPDFError.outputExists
    }

    static func validateRelativePDFPath(_ path: String) throws {
        let pieces = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\\"),
              pieces.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              path.lowercased().hasSuffix(".pdf") else {
            throw StudioPDFError.unsupportedSource
        }
    }
}

enum StudioPDFAnnotationCopy {
    struct Output: Sendable {
        var data: Data
        var sha256: String
        var pageCount: Int
        var addedAnnotations: Int
    }

    static let maximumBytes = 64 * 1024 * 1024

    static func build(input: Data, expectedSHA256: String? = nil,
                      annotations: [StudioPDFAnnotationDraft],
                      isSigned: Bool = false,
                      checkCancellation: (@Sendable () throws -> Void)? = nil) async throws -> Output {
        guard !annotations.isEmpty else { throw StudioPDFError.noChanges }
        guard annotations.count <= 100 else { throw StudioPDFError.invalidValue("annotations") }
        guard input.count <= maximumBytes else { throw StudioPDFError.verificationFailed("size") }
        let sourceDigest = FloeDigest.sha256Hex(input)
        if let expectedSHA256, expectedSHA256.lowercased() != sourceDigest {
            throw StudioPDFError.revisionChanged
        }
        if isSigned { throw StudioPDFError.signedDocument }
        try checkCancellation?()
        return try await Task.detached(priority: .userInitiated) {
            try PDFKitGate.run {
                try withPDFExceptionGuard {
                    try checkCancellation?()
                    guard let document = PDFDocument(data: input), !document.isLocked, document.pageCount > 0 else {
                        throw StudioPDFError.lockedDocument
                    }
                    guard document.allowsCopying else { throw StudioPDFError.copyNotPermitted }
                    guard document.pageCount <= 500 else { throw StudioPDFError.invalidPage }
                    for index in 0..<document.pageCount {
                        for annotation in document.page(at: index)?.annotations ?? [] {
                            if annotation.widgetFieldType == .signature { throw StudioPDFError.signedDocument }
                        }
                    }
                    let beforeTexts = (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
                    var applied: [String] = []
                    for draft in annotations {
                        try checkCancellation?()
                        guard draft.text.utf8.count <= 16_000, draft.fontSize.isFinite,
                              (6...96).contains(draft.fontSize) else { throw StudioPDFError.invalidValue("text") }
                        guard draft.page >= 1, let page = document.page(at: draft.page - 1) else { throw StudioPDFError.invalidPage }
                        let rect = try StudioPDFGeometry.absoluteRect(draft.bounds, on: page)
                        let annotation = PDFAnnotation(bounds: rect, forType: draft.kind.subtype, withProperties: nil)
                        let tint = try StudioPDFGeometry.color(draft.color)
                        annotation.setValue(UUID().uuidString, forAnnotationKey: .name)
                        annotation.contents = draft.text
                        annotation.font = StudioPDFFont.systemFont(ofSize: draft.fontSize)
                        annotation.fontColor = tint
                        annotation.color = draft.kind == .freeText ? .clear : tint
                        if draft.kind == .line || draft.kind == .ink {
                            guard let points = draft.points, (2...500).contains(points.count) else {
                                throw StudioPDFError.invalidValue("points")
                            }
                            var converted: [CGPoint] = []
                            for point in points {
                                guard point.count == 2, point.allSatisfy(\.isFinite),
                                      (0...rect.width).contains(point[0]), (0...rect.height).contains(point[1]) else {
                                    throw StudioPDFError.invalidValue("points")
                                }
                                converted.append(CGPoint(x: point[0], y: point[1]))
                            }
                            if draft.kind == .line {
                                annotation.startPoint = converted[0]
                                annotation.endPoint = converted[1]
                            } else {
                                let path = StudioPDFBezierPath()
                                path.move(to: converted[0])
                                for point in converted.dropFirst() {
                                    #if canImport(UIKit)
                                    path.addLine(to: point)
                                    #else
                                    path.line(to: point)
                                    #endif
                                }
                                annotation.add(path)
                            }
                        }
                        page.addAnnotation(annotation)
                        applied.append("\(draft.kind.rawValue)@\(draft.page)")
                    }
                    guard let serialized = document.dataRepresentation(), serialized.count <= maximumBytes else {
                        throw StudioPDFError.verificationFailed("serialize")
                    }
                    try checkCancellation?()
                    guard let reopened = PDFDocument(data: serialized), !reopened.isLocked,
                          reopened.pageCount == document.pageCount else {
                        throw StudioPDFError.verificationFailed("reopen")
                    }
                    try verifySavedText(beforeTexts, in: reopened)
                    let slash = CharacterSet(charactersIn: "/")
                    var verified = 0
                    for draft in annotations {
                        let expectedType = draft.kind.subtype.rawValue.trimmingCharacters(in: slash)
                        guard let page = reopened.page(at: draft.page - 1),
                              page.annotations.contains(where: { candidate in
                                  candidate.type?.trimmingCharacters(in: slash) == expectedType
                                      && (candidate.contents ?? "") == draft.text
                              }) else {
                            throw StudioPDFError.verificationFailed("annotation@\(draft.page)")
                        }
                        verified += 1
                    }
                    return Output(data: serialized, sha256: FloeDigest.sha256Hex(serialized),
                                  pageCount: reopened.pageCount, addedAnnotations: verified)
                }
            }
        }.value
    }

    static func verifySavedText(_ expected: [String], in saved: PDFDocument) throws {
        guard saved.pageCount == expected.count else { throw StudioPDFError.verificationFailed("pageCount") }
        let compact: (String) -> String = { $0.components(separatedBy: .whitespacesAndNewlines).joined() }
        for index in expected.indices {
            guard compact(saved.page(at: index)?.string ?? "") == compact(expected[index]) else {
                throw StudioPDFError.verificationFailed("text@\(index + 1)")
            }
        }
    }
}

// MARK: - Form inspection and fill verification

struct StudioPDFFormField: Codable, Equatable, Sendable {
    var name: String
    var type: String
    var value: String
    var options: [String]
    var readOnly: Bool
    var page: Int
    var annotationIndex: Int

    static func inspect(in document: PDFDocument, limit: Int = 200) -> [StudioPDFFormField] {
        var result: [StudioPDFFormField] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for (offset, annotation) in page.annotations.enumerated() {
                guard annotation.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "Widget",
                      let name = annotation.fieldName, !name.isEmpty else { continue }
                let kind: String
                switch annotation.widgetFieldType {
                case .text: kind = "text"
                case .button:
                    switch annotation.widgetControlType {
                    case .checkBoxControl: kind = "checkBox"
                    case .radioButtonControl: kind = "radioGroup"
                    default: kind = "button"
                    }
                case .choice: kind = "dropdown"
                case .signature: kind = "signature"
                default: kind = "other"
                }
                result.append(StudioPDFFormField(
                    name: name, type: kind, value: annotation.widgetStringValue ?? "",
                    options: (annotation.choices ?? []).prefix(100).map { $0 },
                    readOnly: annotation.isReadOnly, page: index + 1, annotationIndex: offset))
                if result.count >= limit { return result }
            }
        }
        return result
    }
}

enum StudioPDFFillVerifier {
    struct Summary: Equatable, Sendable {
        var outputPath: String?
        var applied: Int
        var skipped: [String]
    }

    /// Parses the existing `document.pdf.fillForm` receipt without trusting
    /// the engine's exit string alone: the caller still reopens the output.
    static func parseSummary(_ text: String) -> Summary {
        var summary = Summary(outputPath: nil, applied: 0, skipped: [])
        for line in text.split(separator: "\n") where line.hasPrefix("status=ok action=fill") {
            if let start = line.range(of: "output=")?.upperBound,
               let end = line.range(of: " sha256=", range: start..<line.endIndex)?.lowerBound {
                summary.outputPath = String(line[start..<end])
            }
            for token in line.split(separator: " ") {
                let parts = token.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                switch parts[0] {
                case "applied": summary.applied = Int(parts[1]) ?? 0
                case "skippedFields": summary.skipped = parts[1].split(separator: ",").map(String.init)
                default: break
                }
            }
        }
        return summary
    }

    static func verifyCopy(data: Data, expected: [String: StudioPDFFormExpected]) throws -> (pageCount: Int, fields: [StudioPDFFormField]) {
        try PDFKitGate.run {
            try withPDFExceptionGuard {
                guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else {
                    throw StudioPDFError.verificationFailed("formReopen")
                }
                let fields = StudioPDFFormField.inspect(in: document)
                for (name, want) in expected {
                    let matches = fields.filter { $0.name == name }
                    guard !matches.isEmpty else { throw StudioPDFError.verificationFailed("missingField:\(name)") }
                    for field in matches {
                        switch want {
                        case .text(let value):
                            guard field.type != "checkBox", field.value == value else {
                                throw StudioPDFError.verificationFailed("fieldValue:\(name)")
                            }
                        case .checked(let on):
                            guard field.type == "checkBox" else { throw StudioPDFError.verificationFailed("fieldType:\(name)") }
                            let actual = ["Yes", "On", "true", "1", "Checked"].contains(field.value)
                            guard actual == on else { throw StudioPDFError.verificationFailed("fieldValue:\(name)") }
                        }
                    }
                }
                return (document.pageCount, fields)
            }
        }
    }
}

enum StudioPDFFormExpected: Equatable, Sendable {
    case text(String)
    case checked(Bool)

    static func from(jsonValue value: Any) throws -> (StudioPDFFormExpected, Any) {
        if let flag = value as? Bool { return (.checked(flag), flag) }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return (.checked(number.boolValue), number.boolValue)
            }
            throw StudioPDFError.invalidValue("fills")
        }
        if let text = value as? String { return (.text(text), text) }
        throw StudioPDFError.invalidValue("fills")
    }
}

// MARK: - Reader / assistant host wiring

/// Binds an annotation or form-fill request to the exact document revision the
/// user was reading when the action started. Replacing the file at the same
/// path (even with the same page count) invalidates the binding before any
/// copy is written.
struct StudioPDFCopyBinding: Equatable, Sendable {
    var sourceSHA256: String
    var revision: UUID
    var pageCount: Int

    func validate(currentSHA256: String, currentRevision: UUID, currentPageCount: Int?) throws {
        guard !sourceSHA256.isEmpty, !currentSHA256.isEmpty,
              sourceSHA256.lowercased() == currentSHA256.lowercased(),
              revision == currentRevision,
              let currentPageCount, currentPageCount == pageCount else {
            throw StudioPDFError.revisionChanged
        }
    }
}

/// Where a newly created PDF copy lives so the host can reopen it.
enum StudioPDFCopyDestination: Equatable, Sendable {
    case workspace(path: String)
    case library(projectID: UUID)

    var openURL: String? {
        if case .library(let id) = self { return "floe://work/" + id.uuidString.lowercased() }
        return nil
    }
}

#if canImport(UIKit)
/// Optional host wiring injected into `InlinePDFReader`. Existing callers
/// that pass nothing keep the read-only/search behavior with no assistant or
/// copy surface. The host retains authority for path resolution and writes.
struct StudioPDFHostContext {
    var environment: AppEnvironment?
    var center: WorkspaceCenter?
    var relativePath: String?
    var workspaceID: UUID?
    var conversationID: UUID?
    var projectID: UUID?
    var validateRead: (() throws -> Void)?
    var validateWrite: (() throws -> Void)?
    var onOpenCopy: (@MainActor (StudioPDFCopyDestination) -> Void)?

    init(environment: AppEnvironment? = nil, center: WorkspaceCenter? = nil,
         relativePath: String? = nil, workspaceID: UUID? = nil, conversationID: UUID? = nil,
         projectID: UUID? = nil, validateRead: (() throws -> Void)? = nil,
         validateWrite: (() throws -> Void)? = nil,
         onOpenCopy: (@MainActor (StudioPDFCopyDestination) -> Void)? = nil) {
        self.environment = environment
        self.center = center
        self.relativePath = relativePath
        self.workspaceID = workspaceID
        self.conversationID = conversationID
        self.projectID = projectID
        self.validateRead = validateRead
        self.validateWrite = validateWrite
        self.onOpenCopy = onOpenCopy
    }

    var canCreateCopy: Bool { environment != nil && validateWrite != nil && (relativePath != nil || projectID != nil) }
    var canAskAssistant: Bool { environment != nil && (relativePath != nil || projectID != nil) }

    func forCopy(_ destination: StudioPDFCopyDestination) -> StudioPDFHostContext {
        var copy = self
        switch destination {
        case .workspace(let path):
            copy.relativePath = path
            copy.projectID = nil
        case .library(let id):
            copy.projectID = id
            copy.relativePath = nil
        }
        return copy
    }
}

// MARK: - Page snapshot and reader workflows

enum StudioPDFPageSnapshot {
    /// Renders an unlocked page (including its annotations) to bounded JPEG
    /// bytes inside the shared PDFKit gate.
    static func jpeg(page: PDFPage, maxPixelSize: CGFloat = 1600) throws -> Data {
        try PDFKitGate.run {
            try withPDFExceptionGuard {
                guard let document = page.document, !document.isLocked else { throw StudioPDFError.lockedDocument }
                let box = page.bounds(for: .mediaBox)
                guard box.width > 0, box.height > 0 else { throw StudioPDFError.invalidPage }
                let rotated = ((page.rotation % 360) + 360) % 360
                let display = rotated % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
                let scale = min(2, maxPixelSize / max(display.width, display.height))
                let size = CGSize(width: max(1, (display.width * scale).rounded()),
                                  height: max(1, (display.height * scale).rounded()))
                let image = page.thumbnail(of: size, for: .mediaBox)
                guard let data = image.jpegData(compressionQuality: 0.85), data.count <= 4 * 1024 * 1024 else {
                    throw StudioPDFError.verificationFailed("snapshot")
                }
                return data
            }
        }
    }
}

/// Explicit user actions from `InlinePDFReader`. No model request is sent
/// automatically: page/selection evidence is staged into the bound
/// conversation's existing composer draft for the user to review and send.
@MainActor
enum StudioPDFReaderWorkflow {
    static func askAssistant(capture: StudioPDFSelection, pageImage: Data?,
                             host: StudioPDFHostContext, center: WorkspaceCenter,
                             environment: AppEnvironment) async throws -> UUID {
        try host.validateRead?()
        let target = try await resolveAssistant(host: host, center: center, environment: environment)
        let json = try capture.contextJSON(relativePath: host.relativePath, projectID: host.projectID)
        let contextName = capture.isWholePage
            ? StudioPDFText.t("PDF 第 \(capture.page) 页.json", "PDF page \(capture.page).json")
            : StudioPDFText.t("PDF 第 \(capture.page) 页选区.json", "PDF page \(capture.page) selection.json")
        let contextAttachment = try environment.filesCenter.registerContextJSON(
            json, displayName: contextName, conversationID: target)
        var attachments = [contextAttachment]
        if let pageImage, !pageImage.isEmpty {
            var image = try environment.filesCenter.registerPhotoData(
                pageImage, displayName: "PDF-page-\(capture.page).jpg", recordRecent: false)
            image.conversationID = target
            attachments.append(image)
        }
        let store = ComposerDraftStore.shared
        let draft = store.entry(for: target)
        // No await between the final read fence, draft read and CAS save.
        try host.validateRead?()
        guard store.save(
            text: draft?.text ?? "",
            attachments: (draft?.attachments ?? []) + attachments,
            conversationID: target,
            selection: draft.flatMap { item -> NSRange? in
                guard let location = item.selectionLocation else { return nil }
                return NSRange(location: location, length: item.selectionLength ?? 0)
            },
            expectedRevision: draft?.revision) != nil else {
            try? environment.filesCenter.discardUnadoptedContextJSON(contextAttachment, conversationID: target)
            throw StudioPDFError.revisionChanged
        }
        return target
    }

    @discardableResult
    static func resolveAssistant(host: StudioPDFHostContext, center: WorkspaceCenter,
                                 environment: AppEnvironment) async throws -> UUID {
        try host.validateRead?()
        if let projectID = host.projectID {
            let record = try await PersonalContentService.shared.library().resolve(projectID).record
            guard record.kind == .document else { throw StudioPDFError.unsupportedSource }
            let file = try await PersonalContentService.shared.originalFile(projectID)
            guard file.pathExtension.lowercased() == "pdf" else { throw StudioPDFError.unsupportedSource }
            return try await environment.studioCoordinator.assistant(for: record)
        }
        guard let path = host.relativePath, let workspaceID = host.workspaceID ?? center.currentWorkspace?.id,
              center.currentWorkspace?.id == workspaceID else { throw StudioPDFError.unauthorized }
        let title = StudioPDFText.t("PDF 助手 · ", "PDF assistant · ") + (path as NSString).lastPathComponent
        if let stored = DrawingAssistantConversationStore.shared.conversationID(workspaceID: workspaceID, relativePath: path),
           let row = try await environment.conversationStore.conversation(id: stored),
           row.purpose == .ordinary, row.visibility == .normal, row.archivedAt == nil,
           center.workspaceID(for: stored).map({ $0 == workspaceID }) ?? true {
            try await center.ensureReviewConversationWorkspace(conversationID: stored, workspaceID: workspaceID, title: title)
            return stored
        }
        if let existing = host.conversationID,
           let row = try await environment.conversationStore.conversation(id: existing),
           row.purpose == .ordinary, row.visibility == .normal, row.archivedAt == nil,
           center.workspaceID(for: existing) == workspaceID {
            try DrawingAssistantConversationStore.shared.bind(workspaceID: workspaceID, relativePath: path, conversationID: existing)
            return existing
        }
        // createConversation reserves a new private workspace. A document
        // assistant must use the exact workspace that owns this PDF instead.
        let now = Date()
        let created = ConversationRecord(id: UUID(), title: title, createdAt: now, updatedAt: now)
        try await environment.conversationStore.saveConversation(created)
        do {
            try await center.ensureReviewConversationWorkspace(conversationID: created.id, workspaceID: workspaceID, title: title)
            try host.validateRead?()
            guard center.currentWorkspace?.id == workspaceID else { throw StudioPDFError.unauthorized }
            try DrawingAssistantConversationStore.shared.bind(workspaceID: workspaceID, relativePath: path, conversationID: created.id)
        } catch {
            try? await environment.conversationStore.deleteConversation(id: created.id)
            throw error
        }
        return created.id
    }

    /// Publishing a verified copy and navigating to it are separate actions.
    /// Recheck the visible owner before resolving a path or notifying the host.
    static func openCopy(_ destination: StudioPDFCopyDestination, host: StudioPDFHostContext,
                         center: WorkspaceCenter) throws -> URL? {
        try host.validateRead?()
        let url: URL?
        switch destination {
        case .workspace(let path):
            guard let workspaceID = host.workspaceID, center.currentWorkspace?.id == workspaceID,
                  let service = center.fileService else { throw StudioPDFError.unauthorized }
            url = try service.guardResolver.resolve(path)
        case .library:
            // Space navigates to the new record via the host callback.
            url = nil
        }
        host.onOpenCopy?(destination)
        return url
    }

    static func createAnnotatedCopy(url: URL, host: StudioPDFHostContext, center: WorkspaceCenter,
                                    environment: AppEnvironment, annotations: [StudioPDFAnnotationDraft],
                                    expectedSourceSHA256: String? = nil) async throws -> StudioPDFCopyDestination {
        try host.validateRead?()
        try host.validateWrite?()
        let data = try await readBounded(url, cancellation: nil)
        let sourceSHA = FloeDigest.sha256Hex(data)
        try verifyExpectedSource(data: data, expectedSourceSHA256: expectedSourceSHA256)
        let built = try await StudioPDFAnnotationCopy.build(
            input: data, expectedSHA256: expectedSourceSHA256 ?? sourceSHA,
            annotations: annotations, isSigned: StudioPDFCopyService.isSignedPDF(data))
        return try await commit(
            built.data, fileName: url.lastPathComponent, tag: StudioPDFText.t("批注副本", "Annotated copy"),
            sourceSHA256: sourceSHA, url: url, host: host, center: center, environment: environment)
    }

    static func createFilledCopy(url: URL, host: StudioPDFHostContext, center: WorkspaceCenter,
                                 environment: AppEnvironment, fillsJSON: String,
                                 expectedSourceSHA256: String? = nil) async throws -> StudioPDFCopyDestination {
        try host.validateRead?()
        try host.validateWrite?()
        if host.projectID != nil || expectedSourceSHA256 != nil {
            let data = try await readBounded(url, cancellation: nil)
            let sourceSHA = FloeDigest.sha256Hex(data)
            try verifyExpectedSource(data: data, expectedSourceSHA256: expectedSourceSHA256)
            guard !StudioPDFCopyService.isSignedPDF(data) else { throw StudioPDFError.signedDocument }
            // Fill the exact verified bytes in private staging instead of
            // re-opening a workspace path that could be swapped mid-fill.
            let stage = try PortableWorkArchive.staging()
            defer { try? FileManager.default.removeItem(at: stage) }
            try data.write(to: stage.appendingPathComponent("Source.pdf"), options: .withoutOverwriting)
            let result = try await StudioPDFCopyService.runVerifiedFormFill(
                inputPath: "Source.pdf", outputPath: "Filled.pdf", fillsJSON: fillsJSON,
                root: stage, cancellation: CancellationToken())
            if host.projectID != nil {
                let conversationID = try await resolveAssistant(host: host, center: center, environment: environment)
                try host.validateWrite?()
                return try await commit(
                    result.data, fileName: url.lastPathComponent, tag: StudioPDFText.t("已填副本", "Filled copy"),
                    sourceSHA256: sourceSHA, url: url, host: host, center: center,
                    environment: environment, conversationID: conversationID)
            }
            return try await commit(
                result.data, fileName: url.lastPathComponent, tag: StudioPDFText.t("已填副本", "Filled copy"),
                sourceSHA256: sourceSHA, url: url, host: host, center: center,
                environment: environment, workspaceTag: "filled")
        }
        guard let path = host.relativePath else { throw StudioPDFError.unsupportedSource }
        let (scope, _) = try workspaceAuthority(path: path, url: url, host: host, center: center)
        let context = ToolContext(runID: UUID(), workspaceRootURL: scope.root, cancellation: CancellationToken())
        let destination = try StudioPDFCopyService.workspaceDestination(
            inputPath: path, requested: nil, tag: "filled", root: scope.root, context: context)
        let result = try await StudioPDFCopyService.runVerifiedFormFill(
            inputPath: path, outputPath: destination.path, fillsJSON: fillsJSON,
            root: scope.root, cancellation: context.cancellation)
        try scope.validate(center)
        NotificationCenter.default.post(name: .floePDFDocumentDidChange, object: destination.url)
        await center.recordRecentFile(relativePath: destination.path, displayName: destination.url.lastPathComponent)
        return .workspace(path: destination.path)
    }

    /// Pure pre-write digest fence shared by annotation and form copy paths.
    static func verifyExpectedSource(data: Data, expectedSourceSHA256: String?) throws {
        guard let expectedSourceSHA256 else { return }
        let actual = FloeDigest.sha256Hex(data)
        guard !expectedSourceSHA256.isEmpty, actual.lowercased() == expectedSourceSHA256.lowercased() else {
            throw StudioPDFError.revisionChanged
        }
    }

    private static func readBounded(_ url: URL, cancellation: CancellationToken?) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try cancellation?.throwIfCancelled()
            var values = url
            values.removeAllCachedResourceValues()
            let info = try values.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, size <= FileLimits.pdf else { throw StudioPDFError.verificationFailed("size") }
            let data = try Data(contentsOf: values, options: [.mappedIfSafe])
            try cancellation?.throwIfCancelled()
            return data
        }.value
    }

    private static func workspaceAuthority(path: String, url: URL, host: StudioPDFHostContext,
                                           center: WorkspaceCenter) throws -> (WorkspaceFileActionScope, WorkspaceFileService) {
        guard !center.isCloudWorkspacePath(path), !center.isNetworkWorkspacePath(path),
              let service = center.fileService else { throw WorkspaceFileDeletionError.external }
        let scope = try WorkspaceFileActionScope(center: center)
        if let workspaceID = host.workspaceID { guard workspaceID == scope.workspaceID else { throw StudioPDFError.unauthorized } }
        let resolved = try service.guardResolver.resolve(path)
        guard resolved.standardizedFileURL == url.standardizedFileURL else { throw StudioPDFError.unauthorized }
        return (scope, service)
    }

    private static func commit(_ data: Data, fileName: String, tag: String, sourceSHA256: String, url: URL,
                               host: StudioPDFHostContext, center: WorkspaceCenter,
                               environment: AppEnvironment, conversationID: UUID? = nil,
                               workspaceTag: String = "annotated") async throws -> StudioPDFCopyDestination {
        try host.validateWrite?()
        if let projectID = host.projectID {
            let bound: UUID
            if let conversationID { bound = conversationID }
            else { bound = try await resolveAssistant(host: host, center: center, environment: environment) }
            let record = try await PersonalContentService.shared.library().resolve(projectID).record
            let context = ToolContext(
                runID: UUID(), toolCallID: UUID().uuidString, approvalGrantID: UUID(),
                cancellation: CancellationToken(), conversationID: bound)
            let copy = try await StudioPDFCopyService.commitLibraryCopy(
                data, fileName: fileName, title: record.title + " · " + tag,
                sourceID: projectID, sourceSHA256: sourceSHA256,
                context: context, environment: environment)
            return .library(projectID: copy.id)
        }
        guard let path = host.relativePath else { throw StudioPDFError.unsupportedSource }
        let (scope, _) = try workspaceAuthority(path: path, url: url, host: host, center: center)
        let context = ToolContext(runID: UUID(), workspaceRootURL: scope.root,
                                  cancellation: CancellationToken(), conversationID: conversationID)
        let destination = try StudioPDFCopyService.workspaceDestination(
            inputPath: path, requested: nil, tag: workspaceTag, root: scope.root, context: context)
        _ = try StudioPDFCopyService.commitWorkspaceCopy(data, to: destination.url, path: destination.path, context: context)
        try scope.validate(center)
        await center.recordRecentFile(relativePath: destination.path, displayName: destination.url.lastPathComponent)
        return .workspace(path: destination.path)
    }
}
#endif
