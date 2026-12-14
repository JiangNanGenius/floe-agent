// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UniformTypeIdentifiers
import FloeNCProgram
import FloePrintCore

/// One immutable read for both file routes. The file picker is only available
/// to the standalone sheet. A workspace snapshot never falls back to its URL.
struct CADProgramPreview: View {
    nonisolated static let supportedExtensions: Set<String> = ["gcode", "gco", "gc", "nc", "ngc", "tap", "cnc", "3mf"]
    private struct Input: Equatable {
        var url: URL
        var data: Data?
    }
    private struct Request: Equatable {
        var input: Input?
        var reload: UUID?
    }
    private let initial: Input?
    @State private var selection: Input?
    @State private var importing = false
    @State private var selectionID = UUID()
    @State private var failure: String?
    @State private var content: Content?
    @Environment(\.dismiss) private var dismiss

    init() { initial = nil }
    init(url: URL, sourceData: Data? = nil) { initial = .init(url: url, data: sourceData) }

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }
    private var input: Input? { initial ?? selection }
    private var request: Request { .init(input: input, reload: initial == nil ? selectionID : nil) }

    var body: some View {
        Group {
            if initial != nil {
                preview
            } else {
                NavigationStack {
                    preview
                        .navigationTitle(input?.url.lastPathComponent ?? t("程序预览", "Program preview"))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(t("完成", "Done")) { dismiss() }
                            }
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
            guard let input else { return }
            do {
                let work = Task.detached(priority: .userInitiated) {
                    try Self.load(url: input.url, sourceData: input.data)
                }
                let loaded = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                content = loaded
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private var preview: some View {
        if let failure {
            ContentUnavailableView(t("无法打开程序", "Cannot open program"), systemImage: "exclamationmark.triangle", description: Text(failure))
        } else if let input {
            switch content {
            case .printing(let bytes):
                PrintResultPreview(url: input.url, sourceData: bytes).id(input.url)
            case .machining(let source):
                CNCReadOnlyReview(source: source)
            case .geometry:
                ContentUnavailableView(t("尚未切片", "No slice data"), systemImage: "cube",
                    description: Text(t("这份 3MF 只有模型，请在打印项目中导入并切片。", "Import this 3MF model into a print project to slice it.")))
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
    }

    nonisolated enum Content: Sendable {
        case printing(Data)
        case machining(String)
        case geometry
    }
    nonisolated static func load(url: URL, sourceData: Data? = nil) throws -> Content {
        try Task.checkCancellation()
        let limit = PrintThreeMF.maximumArchiveBytes
        let bytes: Data
        if let sourceData {
            bytes = sourceData
        } else {
            guard url.isFileURL else { throw PrintError.unsupportedFormat }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
                  size > 0, size <= limit else { throw PrintError.sizeLimit }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            bytes = try handle.read(upToCount: size + 1) ?? Data()
            guard bytes.count == size else { throw PrintError.invalidArtifact }
        }
        guard bytes.count <= limit else { throw PrintError.sizeLimit }
        try Task.checkCancellation()
        if url.pathExtension.lowercased() == "3mf" {
            return try PrintThreeMF.plateEntries(in: bytes).isEmpty ? .geometry : .printing(bytes)
        }
        if GCodeInspector.containsExtruderMotion(bytes) { return .printing(bytes) }
        try Task.checkCancellation()
        guard bytes.count <= NCConfiguration().maximumBytes else { throw PrintError.sizeLimit }
        guard !bytes.isEmpty, !bytes.contains(0), let source = String(data: bytes, encoding: .utf8) else {
            throw PrintError.invalidArtifact
        }
        return .machining(source)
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
