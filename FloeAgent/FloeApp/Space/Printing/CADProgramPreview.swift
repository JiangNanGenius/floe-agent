// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UniformTypeIdentifiers
import FloeNCProgram
import FloePrintCore

nonisolated enum PrintProgramKind: String, Sendable, Equatable, CaseIterable {
    case fdmGCode, cncProgram, sliced3MF, model3MF, unknown
}

nonisolated struct PrintProgramInspection: Sendable, Equatable {
    let kind: PrintProgramKind
    let plates: [PrintThreeMF.PlateEntry]
    let hasModel: Bool
    let detail: String?
}

/// Edge classification for plain G-code/NC and 3MF containers. Magic bytes and
/// archive entry names decide, never the filename extension alone, so a
/// misnamed plain program is never routed into geometry slicing.
nonisolated enum PrintProgramClassifier {
    static func isZIP(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let b = [UInt8](data.prefix(4))
        return b[0] == 0x50 && b[1] == 0x4B &&
            ((b[2] == 0x03 && b[3] == 0x04) || (b[2] == 0x05 && b[3] == 0x06))
    }

    /// Bounded central-directory scan (entry names only; never inflates).
    static func archiveSummary(_ data: Data) -> (hasModel: Bool, hasProgram: Bool)? {
        guard isZIP(data), data.count >= 22, data.count <= PrintThreeMF.maximumArchiveBytes else { return nil }
        let bytes = [UInt8](data)
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 | Int(bytes[o + 2]) << 16 | Int(bytes[o + 3]) << 24 }
        let lower = max(0, bytes.count - 22 - 65_536)
        var eocd = bytes.count - 22
        while eocd >= lower {
            if bytes[eocd] == 0x50, bytes[eocd + 1] == 0x4B, bytes[eocd + 2] == 0x05, bytes[eocd + 3] == 0x06 { break }
            eocd -= 1
        }
        guard eocd >= lower, eocd + 22 <= bytes.count else { return nil }
        let count: Int = u16(eocd + 10)
        let size: Int = u32(eocd + 12)
        let offset: Int = u32(eocd + 16)
        let directoryEnd = offset + size
        guard count > 0, count <= PrintThreeMF.maximumEntries, size > 0, offset >= 0, directoryEnd <= bytes.count else { return nil }
        var cursor = offset, hasModel = false, hasProgram = false
        for _ in 0..<count {
            guard cursor + 46 <= directoryEnd,
                  bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B, bytes[cursor + 2] == 0x01, bytes[cursor + 3] == 0x02 else { return nil }
            let nameLength: Int = u16(cursor + 28)
            let extra: Int = u16(cursor + 30)
            let comment: Int = u16(cursor + 32)
            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLength
            guard nameLength > 0, nameEnd <= directoryEnd else { return nil }
            let name = String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self).lowercased()
            if name == "3d/3dmodel.model" || name.hasSuffix(".model") { hasModel = true }
            if [".gcode", ".gco", ".nc", ".ngc", ".tap"].contains(where: name.hasSuffix) { hasProgram = true }
            cursor = nameEnd + extra + comment
        }
        return (hasModel, hasProgram)
    }

    static func archiveContainsProgram(_ data: Data) -> Bool {
        if let entries = try? PrintThreeMF.plateEntries(in: data), !entries.isEmpty { return true }
        return archiveSummary(data)?.hasProgram ?? false
    }

    static func looksLikeMeshText(_ prefix: String) -> Bool {
        let lowered = prefix.lowercased()
        if lowered.hasPrefix("solid "), lowered.contains("facet "), lowered.contains("vertex ") { return true }
        var vertexLines = 0, faceLines = 0
        for line in prefix.split(separator: "\n", omittingEmptySubsequences: true).prefix(400) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("v ") { vertexLines += 1 }
            if trimmed.hasPrefix("f ") { faceLines += 1 }
        }
        return vertexLines >= 3 && faceLines >= 1
    }

    static func containsPlainProgram(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= PrintThreeMF.maximumArchiveBytes, !isZIP(data) else { return false }
        if data.count >= 84 {
            let count = Int(data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 80, as: UInt32.self)) })
            if count > 0, count <= 1_000_000, 84 + count * 50 == data.count { return false }
        }
        let head = data.prefix(262_144)
        guard !head.contains(0), let text = String(data: head, encoding: .utf8) else { return false }
        if looksLikeMeshText(text) { return false }
        if GCodeInspector.containsExtruderMotion(data) { return true }
        var commands = 0
        for line in text.split(separator: "\n").prefix(300) {
            let code = line.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).uppercased()
            guard !code.isEmpty else { continue }
            let compact = code.replacingOccurrences(of: " ", with: "")
            if ["G0", "G1", "G2", "G3", "G00", "G01", "G02", "G03"].contains(where: compact.hasPrefix),
               ["X", "Y", "Z"].contains(where: compact.contains) {
                commands += 1
            } else if ["G28", "G90", "G91", "M82", "M83", "M104", "M140", "M109", "M190", "M30", "M2"].contains(where: compact.hasPrefix) {
                commands += 1
            }
            if commands >= 2 { return true }
        }
        return false
    }

    static func inspect(data: Data, fileExtension: String) -> PrintProgramInspection {
        let ext = fileExtension.lowercased()
        guard !data.isEmpty else {
            return .init(kind: .unknown, plates: [], hasModel: false,
                         detail: IDELanguageRunText.t("文件为空。", "The file is empty."))
        }
        if isZIP(data) || ext == "3mf" {
            if !isZIP(data), containsPlainProgram(data) {
                let fdm = GCodeInspector.containsExtruderMotion(data)
                return .init(kind: fdm ? .fdmGCode : .cncProgram, plates: [], hasModel: false,
                             detail: IDELanguageRunText.t("扩展名为 .3mf，但内容是纯文本程序；已按程序分类，可手动更正。",
                                 "The .3mf extension contains plain program text; classified as a program and can be corrected."))
            }
            let summary = archiveSummary(data)
            do {
                let plates = try PrintThreeMF.plateEntries(in: data)
                if !plates.isEmpty {
                    return .init(kind: .sliced3MF, plates: plates, hasModel: summary?.hasModel ?? false, detail: nil)
                }
                if summary?.hasProgram == true {
                    return .init(kind: .unknown, plates: [], hasModel: summary?.hasModel ?? false,
                                 detail: IDELanguageRunText.t("3MF 内含非标准路径的 G-code，无法确定打印盘；可切换为 FDM 程序或模型预览。",
                                     "The 3MF holds G-code at a non-standard path; switch to FDM program or model preview to inspect it."))
                }
                if summary?.hasModel == true {
                    return .init(kind: .model3MF, plates: [], hasModel: true, detail: nil)
                }
                return .init(kind: .unknown, plates: [], hasModel: false,
                             detail: IDELanguageRunText.t("3MF 容器中没有模型或切片程序。", "The 3MF container has neither a model nor sliced plates."))
            } catch {
                return .init(kind: .unknown, plates: [], hasModel: summary?.hasModel ?? false,
                             detail: IDELanguageRunText.t("3MF 容器无法读取：", "Cannot read the 3MF container: ") + error.localizedDescription)
            }
        }
        if GCodeInspector.containsExtruderMotion(data) {
            return .init(kind: .fdmGCode, plates: [], hasModel: false, detail: nil)
        }
        if !data.contains(0), String(data: data, encoding: .utf8) != nil {
            return .init(kind: .cncProgram, plates: [], hasModel: false, detail: nil)
        }
        return .init(kind: .unknown, plates: [], hasModel: false,
                     detail: IDELanguageRunText.t("不是可识别的 G-code、CNC 程序或 3MF 容器。", "Not a recognizable G-code, CNC program or 3MF container."))
    }
}

/// One immutable read for both file routes. The file picker is only available
/// to the standalone sheet. A workspace snapshot never falls back to its URL.
/// The user can explicitly correct the preview classification without ever
/// feeding a plain program into geometry slicing.
struct CADProgramPreview: View {
    nonisolated static let supportedExtensions: Set<String> = ["gcode", "gco", "gc", "nc", "ngc", "tap", "cnc", "3mf"]
    private struct Input: Equatable {
        var url: URL
        var data: Data?
    }
    private struct Request: Equatable {
        var input: Input?
        var reload: UUID?
        var override: PrintProgramKind?
    }
    private let initial: Input?
    @State private var selection: Input?
    @State private var importing = false
    @State private var selectionID = UUID()
    @State private var modeOverride: PrintProgramKind?
    @State private var inspection: PrintProgramInspection?
    @State private var failure: String?
    @State private var content: Content?
    @Environment(\.dismiss) private var dismiss

    init() { initial = nil }
    init(url: URL, sourceData: Data? = nil) { initial = .init(url: url, data: sourceData) }

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }
    private var input: Input? { initial ?? selection }
    private var request: Request { .init(input: input, reload: initial == nil ? selectionID : nil, override: modeOverride) }

    var body: some View {
        Group {
            if initial != nil {
                preview
                    .navigationTitle(input?.url.lastPathComponent ?? t("程序预览", "Program preview"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { previewModeMenu }
            } else {
                NavigationStack {
                    preview
                        .navigationTitle(input?.url.lastPathComponent ?? t("程序预览", "Program preview"))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(t("完成", "Done")) { dismiss() }
                            }
                            previewModeMenu
                            ToolbarItem(placement: .primaryAction) {
                                Button(t("打开文件", "Open file"), systemImage: "folder") { importing = true }
                                    .accessibilityIdentifier("program.open")
                            }
                        }
                }
                .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
                    do {
                        let url = try result.get()
                        guard Self.supportedExtensions.contains(url.pathExtension.lowercased()) else {
                            throw PrintError.unsupportedFormat
                        }
                        selection = Input(url: url)
                        modeOverride = nil
                        selectionID = UUID()
                    } catch {
                        failure = t("请选择 G-code、NC 或已切片的 3MF 文件。", "Choose G-code, NC or a sliced 3MF.")
                    }
                }
            }
        }
        .task(id: request) {
            failure = nil
            content = nil
            inspection = nil
            guard let input else { return }
            let requestedOverride = modeOverride
            do {
                let work = Task.detached(priority: .userInitiated) { () -> (Content, PrintProgramInspection) in
                    let bytes = try Self.readBytes(url: input.url, sourceData: input.data)
                    let summary = PrintProgramClassifier.inspect(data: bytes, fileExtension: input.url.pathExtension)
                    let loaded = try Self.decode(bytes: bytes, as: requestedOverride ?? summary.kind)
                    return (loaded, summary)
                }
                let (loaded, summary) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                inspection = summary
                content = loaded
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    @ToolbarContentBuilder private var previewModeMenu: some ToolbarContent {
        if input != nil {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button(t("自动识别", "Auto-detect")) { modeOverride = nil }
                    Divider()
                    Button(t("FDM 切片程序", "FDM G-code")) { modeOverride = .fdmGCode }
                    Button(t("CNC 程序", "CNC program")) { modeOverride = .cncProgram }
                    Button(t("3MF 模型几何", "3MF model geometry")) { modeOverride = .model3MF }
                    Button(t("3MF 切片程序", "Sliced 3MF")) { modeOverride = .sliced3MF }
                } label: {
                    Label(t("预览方式", "Preview as"), systemImage: "eye")
                }
                .accessibilityIdentifier("program.previewMode")
            }
        }
    }

    @ViewBuilder private var preview: some View {
        VStack(spacing: 0) {
            if let inspection, let detail = inspection.detail {
                Label(detail, systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal).padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.08))
            } else if modeOverride != nil {
                Text(t("已手动选择预览方式，原文件未修改。纯程序不会作为几何重切。",
                       "Preview mode chosen manually; the original file is unchanged. Plain programs are never re-sliced as geometry."))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal).padding(.vertical, 6)
                    .background(.bar)
            }
            Group {
                if let failure {
                    ContentUnavailableView {
                        Label(t("无法按此方式预览", "Cannot preview in this mode"), systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(failure)
                    } actions: {
                        correctionButtons
                    }
                } else if let input {
                    switch content {
                    case .printing(let bytes):
                        PrintResultPreview(url: input.url, sourceData: bytes).id("\(input.url.absoluteString)-\(modeOverride?.rawValue ?? "auto")")
                    case .machining(let source):
                        CNCReadOnlyReview(source: source)
                    case .model(let bytes):
                        PrintModelGeometryPreview(data: bytes)
                    case .unresolved(let summary):
                        ContentUnavailableView {
                            Label(t("无法确定预览方式", "Preview mode unclear"), systemImage: "questionmark.folder")
                        } description: {
                            Text(summary.detail ?? t("请选择与文件内容匹配的预览方式。", "Choose a preview mode that matches the file contents."))
                        } actions: {
                            correctionButtons
                        }
                    case nil:
                        ProgressView(t("正在读取程序", "Reading program"))
                    }
                } else {
                    ContentUnavailableView {
                        Label(t("只读预览", "Read-only preview"), systemImage: "square.stack.3d.up")
                    } description: {
                        Text(t("查看打印层、耗材和移动时间，或复核 CNC 轨迹。不会连接设备。", "Inspect print layers, filament and motion time or review CNC paths offline."))
                    } actions: {
                        Button(t("选择程序文件", "Choose a program file")) { importing = true }.buttonStyle(.borderedProminent)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var correctionButtons: some View {
        VStack(spacing: 8) {
            Button(t("按 FDM 切片程序预览", "Preview as FDM G-code")) { modeOverride = .fdmGCode }.buttonStyle(.bordered)
            Button(t("按 CNC 程序预览", "Preview as CNC program")) { modeOverride = .cncProgram }.buttonStyle(.bordered)
            if input?.url.pathExtension.lowercased() == "3mf" || modeOverride == .model3MF {
                Button(t("按 3MF 模型几何预览", "Preview as 3MF model")) { modeOverride = .model3MF }.buttonStyle(.bordered)
            }
        }.accessibilityIdentifier("program.correctPreview")
    }

    nonisolated enum Content: Sendable {
        case printing(Data)
        case machining(String)
        case model(Data)
        case unresolved(PrintProgramInspection)
    }

    nonisolated static func load(url: URL, sourceData: Data? = nil, as override: PrintProgramKind? = nil) throws -> Content {
        let bytes = try readBytes(url: url, sourceData: sourceData)
        let summary = PrintProgramClassifier.inspect(data: bytes, fileExtension: url.pathExtension)
        return try decode(bytes: bytes, as: override ?? summary.kind, fallback: summary)
    }

    nonisolated static func readBytes(url: URL, sourceData: Data? = nil) throws -> Data {
        try Task.checkCancellation()
        let limit = PrintThreeMF.maximumArchiveBytes
        if let sourceData {
            guard !sourceData.isEmpty, sourceData.count <= limit else { throw PrintError.sizeLimit }
            return sourceData
        }
        guard url.isFileURL else { throw PrintError.unsupportedFormat }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
              size > 0, size <= limit else { throw PrintError.sizeLimit }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: size + 1) ?? Data()
        guard bytes.count == size else { throw PrintError.invalidArtifact }
        return bytes
    }

    nonisolated static func decode(bytes: Data, as kind: PrintProgramKind,
                                   fallback: PrintProgramInspection? = nil) throws -> Content {
        try Task.checkCancellation()
        switch kind {
        case .fdmGCode:
            _ = try PrintGCodePreview.read(bytes)
            return .printing(bytes)
        case .cncProgram:
            guard bytes.count <= NCConfiguration().maximumBytes else { throw PrintError.sizeLimit }
            guard !bytes.isEmpty, !bytes.contains(0), let source = String(data: bytes, encoding: .utf8) else {
                throw PrintError.invalidArtifact
            }
            return .machining(source)
        case .model3MF:
            // Validates geometry-only 3MF; any embedded program is rejected.
            _ = try PrintThreeMF.model(in: bytes)
            return .model(bytes)
        case .sliced3MF:
            guard try !PrintThreeMF.plateEntries(in: bytes).isEmpty else { throw PrintError.unsupportedFormat }
            return .printing(bytes)
        case .unknown:
            return .unresolved(fallback ?? PrintProgramClassifier.inspect(data: bytes, fileExtension: ""))
        }
    }
}

/// Read-only 3D preview for a geometry-only 3MF, reusing the print viewport
/// over an ephemeral disk snapshot that is deleted when the preview closes.
private struct PrintModelGeometryPreview: View {
    let data: Data
    @State private var prepared: (disk: PrintProjectDisk, document: PrintProjectDocument, triangles: Int, size: [Double])?
    @State private var failure: String?
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        Group {
            if let prepared {
                VStack(spacing: 0) {
                    PrintMeshPreview(disk: prepared.disk, document: prepared.document)
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Label(t("3MF 模型 · 尚未切片", "3MF model · Not sliced"), systemImage: "cube")
                            Spacer()
                            Text("\(prepared.triangles.formatted()) " + t("三角面", "triangles"))
                        }
                        Text(String(format: "%.2f × %.2f × %.2f mm", prepared.size[0], prepared.size[1], prepared.size[2]) +
                             " · " + t("可在打印工作台导入几何并切片。", "Import the geometry into Print to slice."))
                            .foregroundStyle(.secondary)
                    }.font(.caption).padding(.horizontal).padding(.vertical, 8).background(.bar)
                }
            } else if let failure {
                ContentUnavailableView(t("无法读取 3MF 模型", "Cannot read 3MF model"), systemImage: "cube", description: Text(failure))
            } else {
                ProgressView(t("正在读取模型…", "Reading model…"))
            }
        }
        .task(id: data.count) {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("floe-3mf-preview-\(UUID().uuidString)")
            var retained = false
            defer { if !retained { try? FileManager.default.removeItem(at: folder) } }
            do {
                let snapshot = data
                let mesh = try await Task.detached(priority: .userInitiated) { try PrintThreeMF.model(in: snapshot) }.value
                try Task.checkCancellation()
                let disk = PrintProjectDisk(root: folder)
                let asset = try await disk.storeMesh(mesh)
                var document = PrintProjectDocument(projectID: UUID())
                document.plates = [.init(id: document.plateID, name: IDELanguageRunText.t("模型", "Model"))]
                document.objects = [.init(plateID: document.plateID, name: "3MF", meshAsset: asset)]
                let bounds = PrintProjectSession.bounds(mesh)
                prepared = (disk, document, mesh.triangleCount, zip(bounds.high, bounds.low).map { $0.0 - $0.1 })
                retained = true
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .onDisappear {
            if let prepared { try? FileManager.default.removeItem(at: prepared.disk.root) }
        }
    }
}

private struct CNCReadOnlyReview: View {
    let source: String
    @State private var session = NCLocalSession()
    @State private var plane = 0
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Label(t("CNC 只读复核", "CNC read-only review"), systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.headline)
                if session.busy { ProgressView(t("正在核对轨迹", "Checking paths")) }
                else if let error = session.error {
                    Text(error).foregroundStyle(.orange).textSelection(.enabled)
                } else if let report = session.report {
                    Picker(t("投影面", "Plane"), selection: $plane) {
                        Text("XY").tag(0)
                        Text("XZ").tag(1)
                        Text("YZ").tag(2)
                    }.pickerStyle(.segmented)
                    if !session.paths.isEmpty {
                        CNCProjection(paths: session.paths, plane: plane).frame(height: 320)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                        HStack {
                            Label(t("进给", "Feed"), systemImage: "line.diagonal").foregroundStyle(.blue)
                            Label(t("快速移动", "Rapid"), systemImage: "line.diagonal").foregroundStyle(.orange)
                        }.font(.caption)
                    }
                    LabeledContent(t("运动段", "Moves"), value: report.motions.formatted())
                    LabeledContent(t("采样点", "Samples"), value: report.sampledPoints.formatted())
                    LabeledContent(t("回读一致性", "Round-trip check"), value: report.passed ? t("一致", "Matched") : t("需复核", "Check required"))
                    if let axes = session.program?.finalPosition.unresolvedAxes, !axes.isEmpty {
                        Text(t("未指定的轴按参考平面显示", "Unspecified axes use the reference plane") + " · " + axes)
                    }
                    Text(t("仅按程序坐标预览，未核对机床、刀具或碰撞。", "Program coordinates only. Machine, tooling and collisions are unverified."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Text(t("程序原文", "Program source")).font(.headline)
                Text(verbatim: String(source.prefix(16_384))).font(.caption.monospaced()).textSelection(.enabled)
                if source.utf8.count > 16_384 {
                    Text(t("长程序仅展示开头部分。", "Showing the beginning of the program.")).font(.caption)
                }
            }.padding().frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: source) { session.replaceSource(source); session.calculate() }
        .onDisappear { session.cancel() }
        .accessibilityIdentifier("program.cncReview")
    }
}

private struct CNCProjection: View {
    let paths: [NCSampledPath]
    let plane: Int
    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            let x = plane == 2 ? 1 : 0, y = plane == 0 ? 1 : 2
            var low = CGPoint(x: Double.infinity, y: Double.infinity)
            var high = CGPoint(x: -Double.infinity, y: -Double.infinity)
            for path in paths {
                for sample in path.samples {
                    low.x = min(low.x, sample.point[x]); low.y = min(low.y, sample.point[y])
                    high.x = max(high.x, sample.point[x]); high.y = max(high.y, sample.point[y])
                }
            }
            guard low.x.isFinite, low.y.isFinite else { return }
            let scale = min(size.width / max(0.01, high.x - low.x), size.height / max(0.01, high.y - low.y)) * 0.9
            var rapid = Path(), feed = Path()
            for path in paths {
                var line = Path()
                for (i, sample) in path.samples.enumerated() {
                    let point = CGPoint(x: size.width / 2 + (sample.point[x] - (low.x + high.x) / 2) * scale,
                                        y: size.height / 2 - (sample.point[y] - (low.y + high.y) / 2) * scale)
                    if i == 0 { line.move(to: point) } else { line.addLine(to: point) }
                }
                if path.rapid { rapid.addPath(line) } else { feed.addPath(line) }
            }
            context.stroke(rapid, with: .color(.orange), style: .init(lineWidth: 1, dash: [4,3]))
            context.stroke(feed, with: .color(.blue), lineWidth: 1.5)
        }
    }
}
#endif
