import Foundation
import SwiftUI
import FloeToolboxUtilities
import FloeToolboxCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Both workbenches run conversions on a serial worker. Revoking a generation
/// discards even a Foundation call which finished after cancellation.
@MainActor public final class ToolboxTextUtilityModel: ObservableObject {
    public enum Action: String, CaseIterable, Sendable, Hashable {
        case formatJSON, compactJSON, sortJSON, base64Encode, base64Decode, urlEncode, urlDecode

        public var inverse: Self {
            switch self {
            case .base64Encode: .base64Decode
            case .base64Decode: .base64Encode
            case .urlEncode: .urlDecode
            case .urlDecode: .urlEncode
            default: self
            }
        }
    }
    private enum Conversion: Sendable {
        case output(String, preview: String)
        case invalid(String, ToolboxJSON.Position?)
        case limit
    }
    private actor Worker {
        func run(_ action: Action, input: String) -> Conversion {
            guard !Task.isCancelled else { return .invalid("", nil) }
            return convert(action, input)
        }
    }
    private let worker = Worker()
    private var task: Task<Void, Never>?
    private var generation = UUID()
    @Published public var input = "" {
        didSet { invalidate(); previous = nil }
    }
    @Published public private(set) var output = ""
    @Published public private(set) var preview = ""
    @Published public private(set) var errorDetail: String?
    @Published public private(set) var position: ToolboxJSON.Position?
    @Published public private(set) var lastAction: Action?
    @Published public private(set) var busy = false
    @Published private var previous: (String, Action)?
    public var canUndo: Bool { previous != nil }
    public var failed: Bool { errorDetail != nil }
    public init() {}

    public func invalidate() {
        generation = UUID()
        task?.cancel()
        task = nil
        busy = false
        output = ""
        preview = ""
        position = nil
        errorDetail = nil
        lastAction = nil
    }

    public func useOutput() -> Action? {
        guard let lastAction, !busy, !failed, !output.isEmpty else { return nil }
        let original = input
        input = output
        previous = (original, lastAction)
        return lastAction.inverse
    }

    public func undo() -> Action? {
        guard let previous else { return nil }
        input = previous.0
        return previous.1
    }

    public func start(_ action: Action) {
        invalidate()
        let frozen = input, token = generation, worker = worker
        busy = true
        task = Task { [weak self] in
            let result = await worker.run(action, input: frozen)
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.apply(result, action: action)
        }
    }

    // Preserve the synchronous model API for existing non-view callers.
    public func perform(_ action: Action) {
        invalidate()
        apply(Self.convert(action, input), action: action)
    }

    private nonisolated static func convert(_ action: Action, _ input: String) -> Conversion {
        do {
            let value: String
            switch action {
            case .formatJSON: value = try ToolboxJSON.formatWithPosition(input, style: .pretty)
            case .compactJSON: value = try ToolboxJSON.formatWithPosition(input, style: .compact)
            case .sortJSON: value = try ToolboxJSON.formatWithPosition(input, style: .sorted)
            case .base64Encode: value = try ToolboxTextEncoding.base64Encode(input)
            case .base64Decode: value = try ToolboxTextEncoding.base64Decode(input)
            case .urlEncode: value = try ToolboxTextEncoding.urlEncode(input)
            case .urlDecode: value = try ToolboxTextEncoding.urlDecode(input)
            }
            let preview = value.utf8.count <= 32_768 ? value :
                String(decoding: value.utf8.prefix(32_768), as: UTF8.self)
            return .output(value, preview: preview)
        } catch let location as ToolboxJSON.Position {
            return .invalid("JSON", location)
        } catch ToolboxError.limit {
            return .limit
        } catch {
            return .invalid(String(describing: action), nil)
        }
    }

    private func apply(_ result: Conversion, action: Action) {
        busy = false
        task = nil
        lastAction = action
        switch result {
        case let .output(value, snippet): output = value; preview = snippet
        case let .invalid(reason, location): errorDetail = reason; position = location
        case .limit: errorDetail = "limit"
        }
    }

    public func issue(_ locale: Locale) -> String {
        if let position {
            return workbenchText("第 \(position.line) 行，第 \(position.column) 列",
                                 "Line \(position.line), column \(position.column)", locale)
        }
        if errorDetail == "limit" { return workbenchText("内容过长或层级过深", "Size or nesting limit exceeded", locale) }
        return workbenchText("请检查输入格式", "Check the input format", locale)
    }
}

public struct ToolboxTextUtilityView: View {
    public enum Mode: Sendable { case json, encoding }
    private let mode: Mode
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @StateObject private var model = ToolboxTextUtilityModel()
    @State private var action:ToolboxTextUtilityModel.Action
    @State private var copied=false
    @FocusState private var inputFocused:Bool
    public init(mode: Mode) {
        self.mode = mode
        _action=State(initialValue:mode == .json ? .formatJSON:.base64Encode)
    }
    public var body: some View {
        GeometryReader { geometry in
            if geometry.size.width>=760 && !dynamicTypeSize.isAccessibilitySize {
                HStack(alignment:.top,spacing:16) {
                    GroupBox { inputEditor.frame(maxHeight:.infinity) } label:{ Label(workbenchText("输入","Input",locale),systemImage:"text.cursor") }
                    GroupBox { resultContent.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading) } label:{ Label(workbenchText("结果","Result",locale),systemImage:"text.alignleft") }
                }.padding(16)
            } else {
                Form {
                    Section(workbenchText("输入","Input",locale)) { inputEditor.frame(minHeight:160,maxHeight:240) }
                    if model.busy || model.failed || model.lastAction != nil {
                        Section(workbenchText("结果","Result",locale)) {
                            resultContent.frame(minHeight: model.lastAction == nil ? 64 : 220)
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge:.bottom,spacing:0) {
            operationControls.padding(.horizontal,16).padding(.vertical,10).background(.bar)
        }
        .navigationTitle(mode == .json ? workbenchText("JSON 格式化","JSON formatter",locale) : workbenchText("文本编码","Text encoding",locale))
        .onChange(of: model.output) { _, _ in copied = false }
        .onChange(of: action) { _, _ in model.invalidate() }
        .onDisappear { if model.busy { model.invalidate() } }
    }
    private var actions:[ToolboxTextUtilityModel.Action] {
        mode == .json ? [.formatJSON,.compactJSON,.sortJSON]:[.base64Encode,.base64Decode,.urlEncode,.urlDecode]
    }
    private func title(_ action:ToolboxTextUtilityModel.Action)->String {
        switch action {
        case .formatJSON:workbenchText("格式化 JSON","Format JSON",locale)
        case .compactJSON:workbenchText("压缩 JSON","Compact JSON",locale)
        case .sortJSON:workbenchText("按键名排序","Sort JSON keys",locale)
        case .base64Encode:workbenchText("Base64 编码","Base64 encode",locale)
        case .base64Decode:workbenchText("Base64 解码","Base64 decode",locale)
        case .urlEncode:workbenchText("URL 编码","URL encode",locale)
        case .urlDecode:workbenchText("URL 解码","URL decode",locale)
        }
    }
    private var inputEditor:some View {
        ZStack(alignment:.topLeading) {
            TextEditor(text:$model.input).font(.system(.body,design:.monospaced))
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled().focused($inputFocused)
                .accessibilityLabel(workbenchText("输入内容","Input text",locale))
                .accessibilityIdentifier("toolbox.utility.input")
            if model.input.isEmpty {
                Text(mode == .json ? workbenchText("粘贴 JSON 内容","Paste JSON here",locale):workbenchText("输入要编码或解码的文本","Enter text to encode or decode",locale))
                    .foregroundStyle(.secondary).padding(.horizontal,6).padding(.vertical,8)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
    private var operationControls:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:16) { operationPicker;Spacer(minLength:8);runButton }
            VStack(alignment:.leading,spacing:8) { operationPicker;runButton.frame(maxWidth:.infinity,alignment:.trailing) }
        }
    }
    @ViewBuilder private var operationPicker:some View {
        if model.canUndo {
            Button(workbenchText("撤销替换", "Undo replacement", locale)) {
                if let restored = model.undo() { action = restored }
            }.frame(minHeight: 44).accessibilityIdentifier("toolbox.utility.undo")
        }
        Picker(workbenchText("转换方式","Conversion",locale),selection:$action) {
            ForEach(actions,id:\.self) { action in Text(title(action)).tag(action) }
        }.pickerStyle(.menu).accessibilityIdentifier("toolbox.utility.operation")
    }
    private var runButton:some View {
        Button {
            inputFocused = false; model.start(action)
        } label: {
            Label(model.failed ? workbenchText("重试","Retry",locale) : workbenchText("转换","Convert",locale),
                  systemImage:"arrow.right")
                .frame(minHeight:32)
        }.buttonStyle(.borderedProminent).disabled(model.input.isEmpty || model.busy)
            .accessibilityIdentifier("toolbox.utility.convert")
    }
    @ViewBuilder private var resultContent:some View {
        if model.busy {
            ProgressView()
            Button(workbenchText("取消", "Cancel", locale)) { model.invalidate() }
        } else if model.failed {
            VStack(alignment:.leading,spacing:12) {
                Label(workbenchText("未能转换","Unable to convert",locale),systemImage:"exclamationmark.triangle")
                Text(model.issue(locale)).foregroundStyle(.secondary).textSelection(.enabled)
            }
        } else if let lastAction=model.lastAction {
            VStack(alignment:.leading,spacing:12) {
                HStack {
                    Text(title(lastAction)).font(.subheadline.weight(.medium))
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64(model.output.utf8.count), countStyle: .file))
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
                if model.output.isEmpty {
                    ContentUnavailableView(workbenchText("结果为空","Empty result",locale),systemImage:"text.alignleft",description:Text(workbenchText("转换已完成，输出为空。","Conversion completed with empty output.",locale)))
                } else {
                    if model.preview.utf8.count < model.output.utf8.count {
                        Text(workbenchText("部分预览，操作使用完整结果", "Preview only. Actions use the full result.", locale)).font(.caption)
                    }
                    ScrollView {Text(verbatim: model.preview).font(.system(.body,design:.monospaced)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)}
                        .accessibilityIdentifier("toolbox.utility.result")
                    ViewThatFits(in:.horizontal) {
                        HStack(spacing:12) { resultActions }
                        VStack(alignment:.leading,spacing:8) { resultActions }
                    }.buttonStyle(.bordered)
                }
            }
        } else {
            ContentUnavailableView(workbenchText("等待转换","Ready to convert",locale),systemImage:"arrow.left.arrow.right",description:Text(workbenchText("输入内容并选择转换方式，结果会显示在这里。","Enter text and choose a conversion. The result appears here.",locale)))
        }
    }
    @ViewBuilder private var resultActions:some View {
        Button(workbenchText("用作输入", "Use as input", locale)) {
            if let next = model.useOutput() { action = next }
        }.frame(minHeight: 44).accessibilityIdentifier("toolbox.utility.reuse")
        Button(copied ? workbenchText("已复制","Copied",locale):workbenchText("复制结果","Copy result",locale),systemImage:copied ? "checkmark":"doc.on.doc") {
            workbenchCopy(model.output);copied=true
        }.frame(minHeight:44).accessibilityIdentifier("toolbox.utility.copy")
        ShareLink(item:model.output) {Label(workbenchText("分享结果","Share result",locale),systemImage:"square.and.arrow.up")}
            .frame(minHeight:44).accessibilityIdentifier("toolbox.utility.share")
    }
}

@MainActor private func workbenchCopy(_ value:String) {
    #if os(iOS)
    UIPasteboard.general.string=value
    #elseif os(macOS)
    NSPasteboard.general.clearContents();NSPasteboard.general.setString(value,forType:.string)
    #endif
}
public struct ToolboxQRView: View {
    @Environment(\.locale) private var locale
    @StateObject private var generator = ToolboxQRGenerator()
    @FocusState private var editingInput: Bool
    @State private var result: [String] = []
    @State private var readingFailed = false
    @State private var reading = false
    @State private var didRead = false
    @State private var showingScanner = false
    @State private var readTask: Task<Void, Never>?
    @State private var readGeneration = UUID()
    private let importImage: @MainActor () async throws -> Data?
    private let exportImage: (Data)->Void
    public init(importImage: @escaping @MainActor () async throws -> Data?,exportImage: @escaping (Data)->Void) { self.importImage = importImage; self.exportImage = exportImage }
    public var body: some View {
        Form {
            Section(workbenchText("生成二维码","Generate QR code",locale)) {
                TextField(workbenchText("文本或网址","Text or URL",locale),text:$generator.input,axis:.vertical)
                    .autocorrectionDisabled().focused($editingInput).accessibilityIdentifier("toolbox.qr.input")
                ToolboxQRSettings(generator)
                Button {
                    editingInput = false
                    generator.start()
                } label: {
                    Label(workbenchText("生成二维码", "Generate QR code", locale), systemImage: "qrcode")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }.buttonStyle(.borderedProminent).disabled(generator.input.isEmpty || generator.busy).accessibilityIdentifier("toolbox.qr.generate")
                if generator.busy { ProgressView() }
                if generator.failed {
                    Label(workbenchText("未能生成，请检查内容长度后重试。","Unable to generate. Check the text length and retry.",locale),systemImage:"exclamationmark.triangle").foregroundStyle(.secondary)
                }
            }
            if let png = generator.png {
                Section {
                    qrImage(png).interpolation(.none).resizable().scaledToFit().frame(maxWidth:320,maxHeight:320).frame(maxWidth: .infinity).accessibilityLabel(workbenchText("生成的二维码","Generated QR code",locale))
                    Button(workbenchText("导出图片","Export image",locale),systemImage:"square.and.arrow.up") { if let current = generator.png { exportImage(current) } }
                        .accessibilityIdentifier("toolbox.qr.export")
                }
            }
            Section(workbenchText("扫描与识别","Scan and read",locale)) {
                #if os(iOS)
                Button(workbenchText("扫描二维码","Scan QR code",locale), systemImage:"qrcode.viewfinder") {
                    showingScanner = true
                }
                .disabled(reading)
                .accessibilityIdentifier("toolbox.qr.scan")
                #endif
                Button(workbenchText("选择图片识别","Choose an image to read",locale),systemImage:"photo") {readImage()}
                    .disabled(reading).accessibilityIdentifier("toolbox.qr.read")
                if reading {ProgressView(workbenchText("正在读取图片","Reading image",locale))}
                else if readingFailed {
                    Label(workbenchText("未能读取这张图片，请选择其他图片重试。","Unable to read this image. Choose another image and retry.",locale),systemImage:"exclamationmark.triangle").foregroundStyle(.secondary)
                } else if didRead,result.isEmpty {
                    ContentUnavailableView(workbenchText("未发现二维码","No QR code found",locale),systemImage:"qrcode",description:Text(workbenchText("请换一张二维码完整、清晰的图片。","Choose an image with a complete, clear QR code.",locale)))
                } else if !didRead {
                    Text(workbenchText("扫描或选择图片，识别出的内容可复制、分享或用于生成二维码。","Scan or choose an image, then copy, share, or generate a QR code from the result.",locale)).foregroundStyle(.secondary)
                }
            }
            if didRead,!reading,!result.isEmpty {
                Section(workbenchText("识别结果","Recognized content",locale)) {
                    ForEach(Array(result.enumerated()),id:\.offset) { index,text in
                        VStack(alignment:.leading,spacing:8) {
                            if result.count>1 {Text(workbenchText("二维码 \(index+1)","QR code \(index+1)",locale)).font(.subheadline).foregroundStyle(.secondary)}
                            Text(text).textSelection(.enabled)
                            ViewThatFits(in:.horizontal) {
                                HStack(spacing:12) {qrResultActions(text)}
                                    .fixedSize(horizontal:true,vertical:false)
                                VStack(alignment:.leading,spacing:8) {qrResultActions(text)}
                            }
                            .labelStyle(.titleAndIcon)
                        }.padding(.vertical,4)
                    }
                }
            }
        }.navigationTitle(workbenchText("二维码","QR code",locale))
            #if os(iOS)
            .sheet(isPresented: $showingScanner) {
                ToolboxQRScannerView { text in
                    result = [text]
                    didRead = true
                    readingFailed = false
                }
            }
            #endif
            .onDisappear {
                generator.cancel()
                readGeneration = UUID()
                readTask?.cancel()
                readTask = nil
                reading = false
            }
    }
    private func readImage() {
        guard !reading else {return};reading=true;readingFailed=false
        let token = UUID()
        readGeneration = token
        readTask = Task { @MainActor in
            defer { if readGeneration == token { reading=false;readTask=nil } }
            do {
                guard let data=try await importImage() else {return}
                guard readGeneration == token, !Task.isCancelled else { return }
                result=[];didRead=false
                let work=Task.detached(priority:.userInitiated) {
                    try Task.checkCancellation()
                    let values=try ToolboxQR.read(imageData:data)
                    try Task.checkCancellation();return values
                }
                let values=try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                guard readGeneration == token, !Task.isCancelled else { return }
                result=values
                didRead=true
            } catch is CancellationError {} catch {
                guard readGeneration == token, !Task.isCancelled else { return }
                result=[];didRead=false;readingFailed=true
            }
        }
    }
    @ViewBuilder private func qrResultActions(_ text:String)->some View {
        if let url = ToolboxQRLink.destination(for: text) {
            Link(destination: url) {
                Label(workbenchText("打开链接", "Open link", locale), systemImage: "arrow.up.right.square")
            }
            .buttonStyle(.borderless).labelStyle(.titleAndIcon).frame(minHeight:44)
            .accessibilityIdentifier("toolbox.qr.openLink")
        }
        Button(workbenchText("复制内容","Copy content",locale),systemImage:"doc.on.doc") {workbenchCopy(text)}
            .buttonStyle(.borderless).frame(minHeight:44)
            .accessibilityIdentifier("toolbox.qr.copyResult")
        ShareLink(item:text) {Label(workbenchText("分享内容","Share content",locale),systemImage:"square.and.arrow.up")}
            .buttonStyle(.borderless).frame(minHeight:44)
            .accessibilityIdentifier("toolbox.qr.shareResult")
        Button(workbenchText("用于生成","Use to generate",locale), systemImage:"qrcode") { generator.input = text }
            .buttonStyle(.borderless).frame(minHeight:44).accessibilityIdentifier("toolbox.qr.useResult")
    }
    private func qrImage(_ bytes: Data) -> Image {
        #if os(iOS)
        if let image = UIImage(data:bytes) { return Image(uiImage:image) }
        #elseif os(macOS)
        if let image = NSImage(data:bytes) { return Image(nsImage:image) }
        #endif
        return Image(systemName:"qrcode")
    }
}

/// Treat a QR result as a web link only when the payload already contains
/// an absolute HTTP(S) URL. Keep its path, query and fragment untouched.
enum ToolboxQRLink {
    nonisolated static func destination(for payload: String) -> URL? {
        guard payload.utf8.count <= 8192 else { return nil }
        let text = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: text, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        let invalidHostCharacters = CharacterSet.whitespacesAndNewlines
            .union(.controlCharacters).union(CharacterSet(charactersIn: "/\\?#@"))
        guard !host.unicodeScalars.contains(where: { invalidHostCharacters.contains($0) }) else { return nil }
        return url
    }
}

public struct ToolboxSelectedChecksumFile: Sendable {
    public let title: String
    public let byteCount: UInt64?
    public let read: ToolboxByteReader
    public init(title: String,byteCount: UInt64?,read: @escaping ToolboxByteReader) { self.title = title; self.byteCount = byteCount; self.read = read }
}
@MainActor public final class ChecksumWorkbenchModel: ObservableObject {
    @Published public var algorithm = ToolboxChecksumAlgorithm.sha256 {
        didSet {
            guard algorithm != oldValue else {return}
            comparison = ""
            cancel();result=nil;title="";completedBytes=0;expectedBytes=nil;failed=false;cancelled=false
        }
    }
    @Published public var comparison = ""
    @Published public private(set) var result: ToolboxChecksum?
    @Published public private(set) var title = ""
    @Published public private(set) var completedBytes: UInt64 = 0
    @Published public private(set) var expectedBytes: UInt64?
    @Published public private(set) var busy = false
    @Published public private(set) var failed = false
    @Published public private(set) var cancelled = false
    @Published public private(set) var stopping = false
    private let selectFile: @MainActor () async throws -> ToolboxSelectedChecksumFile?
    private var operation: Task<Void,Never>?
    private var generation = UUID()
    public init(selectFile: @escaping @MainActor () async throws -> ToolboxSelectedChecksumFile?) { self.selectFile = selectFile }
    public func selectAndCalculate() {
        guard !busy else { return }
        let selectedAlgorithm=algorithm
        busy=true;failed=false;cancelled=false;completedBytes=0;expectedBytes=nil;result=nil;title=""
        let run = UUID(); generation = run
        operation = Task { [weak self] in
            guard let self else { return }
            defer {if generation==run {busy=false;stopping=false;operation=nil}}
            do {
                guard let file = try await selectFile() else { if generation == run { busy = false;operation=nil }; return }
                guard generation == run, !Task.isCancelled else { return }; title = file.title;expectedBytes=file.byteCount
                let work=Task.detached(priority:.userInitiated) { [weak self] in
                    try await ToolboxFileChecksum.calculate(selectedAlgorithm,expectedByteCount:file.byteCount,read:file.read,progress:{ [weak self] bytes in await self?.progress(bytes,run:run) })
                }
                let value=try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                guard generation == run, !Task.isCancelled else { return }; result = value; busy = false; operation = nil
            } catch { guard generation == run else { return };let wasCancelled=error is CancellationError || Task.isCancelled;failed = !wasCancelled;cancelled=wasCancelled }
        }
    }
    private func progress(_ bytes: UInt64,run: UUID) { if generation == run,busy,!stopping { completedBytes = bytes } }
    public func cancel() {
        guard busy || operation != nil else {return}
        operation?.cancel();stopping=true;cancelled=true
    }
}
public struct ChecksumWorkbenchView: View {
    @ObservedObject private var model: ChecksumWorkbenchModel
    @Environment(\.locale) private var locale
    @State private var copied=false
    public init(model: ChecksumWorkbenchModel) { self.model = model }
    public var body: some View {
        Form {
            Section(workbenchText("校验文件","File to verify",locale)) {
                Picker(workbenchText("算法","Algorithm",locale),selection:$model.algorithm) {
                    ForEach(ToolboxChecksumAlgorithm.allCases,id:\.self) {Text($0.rawValue.uppercased()).tag($0)}
                }.disabled(model.busy).accessibilityIdentifier("toolbox.checksum.algorithm")
                Button { model.selectAndCalculate() } label: {
                    Label(model.failed ? workbenchText("重新选择文件","Choose another file",locale)
                                       : workbenchText("选择文件并计算","Choose file and calculate",locale),
                          systemImage:"doc.badge.plus")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }.buttonStyle(.borderedProminent)
                    .disabled(model.busy).accessibilityIdentifier("toolbox.checksum.choose")
                if !model.title.isEmpty {
                    LabeledContent(workbenchText("文件","File",locale)) {Text(model.title).lineLimit(3).textSelection(.enabled)}
                }
            }
            if model.busy {
                Section {
                    if model.stopping {ProgressView(workbenchText("正在停止校验","Stopping checksum",locale))}
                    else if let total=model.expectedBytes,total>0 {
                        ProgressView(workbenchText("正在计算摘要","Calculating checksum",locale),value:Double(min(model.completedBytes,total)),total:Double(total))
                    } else {ProgressView(model.title.isEmpty ? workbenchText("等待选择文件","Waiting for a file",locale):workbenchText("正在计算摘要","Calculating checksum",locale))}
                    HStack {
                        Text(ByteCountFormatter.string(fromByteCount:Int64(clamping:model.completedBytes),countStyle:.file)).monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                        Button(workbenchText("停止校验","Stop checksum",locale),systemImage:"stop.circle") {model.cancel()}.frame(minHeight:44).disabled(model.stopping)
                    }
                }.accessibilityIdentifier("toolbox.checksum.progress")
            }
            if let result = model.result {
                Section(workbenchText("校验结果","Checksum result",locale)) {
                    LabeledContent(workbenchText("算法","Algorithm",locale),value:result.algorithm.rawValue.uppercased())
                    LabeledContent(workbenchText("文件大小","File size",locale),value:ByteCountFormatter.string(fromByteCount:Int64(clamping:result.byteCount),countStyle:.file))
                    Text(result.hexadecimal).font(.system(.body,design:.monospaced)).textSelection(.enabled)
                        .accessibilityIdentifier("toolbox.checksum.result")
                    Button(copied ? workbenchText("已复制","Copied",locale):workbenchText("复制校验值","Copy checksum",locale),systemImage:copied ? "checkmark":"doc.on.doc") {workbenchCopy(result.hexadecimal);copied=true}
                        .accessibilityIdentifier("toolbox.checksum.copy")
                    ShareLink(item:result.hexadecimal) {Label(workbenchText("分享校验值","Share checksum",locale),systemImage:"square.and.arrow.up")}
                }
                Section(workbenchText("比较校验值","Compare checksum",locale)) {
                    ChecksumComparisonView(result, filename: model.title, candidate: $model.comparison,
                                           prefix: "toolbox.checksum")
                }
            } else if model.failed {
                Section {Label(workbenchText("未能完成校验","Unable to complete checksum",locale),systemImage:"exclamationmark.triangle");Text(workbenchText("请重新选择文件再试，未生成新的校验结果。","Choose the file again to retry. No new checksum was produced.",locale)).foregroundStyle(.secondary)}
            } else if model.cancelled {
                Section {Label(workbenchText("校验已停止","Checksum stopped",locale),systemImage:"stop.circle");Text(workbenchText("可以重新选择文件继续。","Choose a file to start again.",locale)).foregroundStyle(.secondary)}
            } else if !model.busy {
                Section {
                    Label(workbenchText("计算完成后可粘贴原校验值进行比较。", "After calculating, paste the expected checksum to compare.", locale),
                          systemImage: "equal.circle").font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }.navigationTitle(workbenchText("文件校验","File checksum",locale))
            .onChange(of:model.result) {_,_ in copied=false}
    }
}
