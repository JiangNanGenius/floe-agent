import Foundation
import SwiftUI
import FloeToolboxCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension ToolboxSpacePage {
    func title(in locale: Locale) -> String {
        func text(_ zh: String,_ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }
        return switch self { case .overview: text("概览","Overview"); case .notes: text("手记","Notes"); case .files: text("文件","Files"); case .toolbox: text("工具箱","Toolbox") } }
}
extension ToolboxGroup {
    public func title(in locale: Locale) -> String {
        func text(_ zh: String,_ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }
        return switch self { case .instruments: text("测量与定位", "Measure and explore"); case .connections: text("终端与远程","Terminal and remote"); case .diagnostics: text("网络诊断","Network diagnostics"); case .communication: text("通信工具","Communication tools"); case .utilities: text("实用工具","Utilities") } }
}
extension ToolboxTool {
    public func title(in locale: Locale) -> String {
        func text(_ zh: String,_ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }
        return switch self {
        case .terminal: text("终端","Terminal"); case .vnc: text("VNC 远程桌面","VNC desktop"); case .browser: text("浏览器","Browser")
        case .ping: "Ping"; case .traceroute: text("路由跟踪","Traceroute"); case .dns: text("DNS 查询","DNS lookup")
        case .port: text("端口检测","Port probe"); case .lan: text("局域网发现","LAN discovery"); case .wifi: text("Wi-Fi 信息","Wi-Fi information")
        case .roaming: text("漫游追踪","Roaming trace")
        case .serialAssistant: text("串口助手","Serial assistant")
        case .http: "HTTP / API"; case .webSocket: "WebSocket"; case .mqtt: "MQTT"
        case .hash: text("文件校验","File checksum"); case .json: text("JSON 格式化","JSON formatter"); case .encoding: text("文本编码","Text encoding")
        case .qr: text("二维码","QR code")
        case .level: text("水平仪", "Level")
        case .motion: text("运动传感器", "Motion sensors")
        case .compass: text("指南针", "Compass")
        case .ruler: text("直尺与量角器", "Ruler and protractor")
        case .measure: text("相机测量", "Camera measure")
        case .calculator: text("计算与换算", "Calculator and converter")
        case .location: text("定位与地图", "Location and maps")
        case .photoMeasure: text("图片比例测量", "Photo measure")
        case .barometer: text("气压与高度", "Pressure and altitude")
        case .sound: text("声音分析", "Sound analyzer")
        case .magnifier: text("放大镜与照明", "Magnifier")
        case .scanner: text("扫描与识别", "Scan and read")
        case .timer: text("秒表与倒计时", "Stopwatch and timers")
        }
    }
    public var symbol: String {
        switch self {
        case .terminal: "terminal"; case .vnc: "desktopcomputer"; case .browser: "globe"; case .ping: "waveform.path.ecg"
        case .traceroute: "point.3.connected.trianglepath.dotted"; case .dns: "list.bullet.rectangle"; case .port: "network"
        case .lan: "dot.radiowaves.left.and.right"; case .wifi: "wifi"; case .roaming: "wifi.circle"
        case .serialAssistant: "cable.connector"; case .http: "curlybraces"; case .webSocket: "arrow.left.arrow.right"; case .mqtt: "point.3.filled.connected.trianglepath.dotted"
        case .hash: "doc.text.magnifyingglass"; case .json: "curlybraces.square"; case .encoding: "textformat.abc"
        case .qr: "qrcode"
        case .level: "level"
        case .motion: "gyroscope"
        case .compass: "safari"
        case .ruler: "ruler"
        case .measure: "viewfinder"
        case .calculator: "plus.forwardslash.minus"
        case .location: "map"
        case .photoMeasure: "photo"
        case .barometer: "barometer"
        case .sound: "waveform"
        case .magnifier: "magnifyingglass"
        case .scanner: "doc.viewfinder"
        case .timer: "timer"
        }
    }
}

/// System-symbol availability varies independently of a tool's capability.
/// A missing glyph must not leave a blank interactive directory entry.
private struct ToolboxToolIcon:View {
    let tool:ToolboxTool
    var body:some View {
        Image(systemName: resolvedSymbol)
            .renderingMode(.template)
            .symbolRenderingMode(.monochrome)
    }

    // Resolve availability without converting the symbol to a platform bitmap:
    // Image(uiImage:) otherwise keeps its original black rendering in dark mode.
    private var resolvedSymbol: String {
        #if os(iOS)
        return UIImage(systemName: tool.symbol) != nil ? tool.symbol : "wrench.and.screwdriver"
        #elseif os(macOS)
        return NSImage(systemSymbolName: tool.symbol, accessibilityDescription: nil) != nil
            ? tool.symbol : "wrench.and.screwdriver"
        #else
        return tool.symbol
        #endif
    }
}

public struct SerialAssistantSetupView: View {
    @Environment(\.locale) private var toolboxLocale
    private func text(_ zh: String,_ en: String) -> String { toolboxLocale.language.languageCode?.identifier == "zh" ? zh : en }
    @Binding private var configuration: SerialAssistantConfiguration
    private let connected: Bool
    private let allowsUSB: Bool
    public init(configuration: Binding<SerialAssistantConfiguration>, connected: Bool, allowsUSB: Bool = false) {
        _configuration = configuration; self.connected = connected; self.allowsUSB = allowsUSB
    }
    public var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Picker(text("连接方式","Connection"),selection:$configuration.connection) {
                Text("TCP").tag(SerialAssistantConnection.tcp)
                Text("UDP").tag(SerialAssistantConnection.udp)
                Text(text("蓝牙","Bluetooth")).tag(SerialAssistantConnection.bluetooth)
                if allowsUSB { Text("USB").tag(SerialAssistantConnection.usb) }
            }.pickerStyle(.segmented)
                .accessibilityIdentifier("toolbox.serial.transport")
            Picker(text("协议类型","Protocol"),selection:$configuration.protocolType) {
                Text(text("通用收发","Raw data")).tag(SerialAssistantProtocol.raw)
                Text("Modbus").tag(SerialAssistantProtocol.modbus)
            }
            .accessibilityIdentifier("toolbox.serial.protocol")
            if configuration.protocolType == .modbus {
                Picker(text("数据封装","Framing"),selection:$configuration.modbusFraming) {
                    Text(text("按设备说明选择","Choose for your device")).tag(Optional<ModbusFraming>.none)
                    ForEach(configuration.availableModbusFramings,id:\.self) { framing in
                        Text(framingLabel(framing)).tag(Optional(framing))
                    }
                }
                .accessibilityIdentifier("toolbox.serial.framing")
                Text(configuration.framingGuidance(locale:toolboxLocale))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("toolbox.serial.framingHint")
            }
            if connected { Text(text("断开连接后可更改设置。","Disconnect to change these settings.")).font(.caption).foregroundStyle(.secondary) }
        }
        .onChange(of: configuration.connection) { _, _ in
            if let framing = configuration.modbusFraming,
               !configuration.availableModbusFramings.contains(framing) {
                configuration.modbusFraming = nil
            }
        }
        .disabled(connected)
    }
    private func framingLabel(_ framing: ModbusFraming) -> String {
        switch framing {
        case .mbap: "MBAP"
        case .rtu: text("RTU（CRC）","RTU (CRC)")
        case .ascii: text("ASCII（LRC）","ASCII (LRC)")
        }
    }
}
extension SerialAssistantConfiguration {
    /// Connection capability determines which framings are offered; the
    /// text keeps serial-line and gateway/passthrough use distinguishable.
    func framingGuidance(locale: Locale) -> String {
        func text(_ zh: String,_ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }
        switch connection {
        case .bluetooth, .usb:
            return text("串口：RTU 使用 CRC，ASCII 使用 LRC。按设备说明选择。",
                        "Serial: RTU uses CRC and ASCII uses LRC. Choose what the device documents.")
        case .tcp:
            return text("原生 Modbus TCP 使用 MBAP。串口透传网关按设备说明选择 RTU 或 ASCII。",
                        "Native Modbus TCP uses MBAP. For a serial passthrough gateway, choose RTU or ASCII as documented.")
        case .udp:
            return text("UDP 按设备说明选择。部分网关透传 RTU/ASCII，部分设备支持 MBAP 数据报。",
                        "Use the device's UDP format. Some gateways carry RTU or ASCII. Some devices support MBAP datagrams.")
        }
    }
}

/// Mount inside the existing Space feature; does not replace the App's outer split view.
public struct ToolboxSpaceNavigation: View {
    @Environment(\.locale) private var toolboxLocale
    private func text(_ zh: String,_ en: String) -> String { toolboxLocale.language.languageCode?.identifier == "zh" ? zh : en }
    @Binding private var selection: ToolboxSpacePage
    public init(selection: Binding<ToolboxSpacePage>) { _selection = selection }
    public var body: some View {
        Picker(text("空间页面","Space page"),selection:$selection) {
            ForEach(ToolboxSpacePage.allCases,id:\.self) { page in Text(page.title(in:toolboxLocale)).tag(page) }
        }.pickerStyle(.segmented)
    }
}

/// Shared, side-effect-free tool discovery for the directory list, iPhone group
/// chips and tool switcher. An active text query always searches every group so
/// a previously selected category chip can never hide a matching tool.
public enum ToolboxDirectoryFilter {
    public static func tools(availability: [ToolboxTool: ToolboxAvailability], group: ToolboxGroup? = nil,
                             query: String = "", locale: Locale) -> [ToolboxTool] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolboxTool.allCases.filter { tool in
            guard availability[tool] != nil else { return false }
            if trimmed.isEmpty { return group == nil || tool.group == group }
            return searchableText(for: tool, locale: locale).localizedStandardContains(trimmed)
        }
    }

    public static func groups(availability: [ToolboxTool: ToolboxAvailability]) -> [ToolboxGroup] {
        ToolboxGroup.allCases.filter { group in
            ToolboxTool.allCases.contains { $0.group == group && availability[$0] != nil }
        }
    }

    public static func searchableText(for tool: ToolboxTool, locale: Locale) -> String {
        [tool.title(in: locale), summary(for: tool, locale: locale), tool.rawValue,
         tool.group.title(in: locale), aliases(for: tool)].joined(separator: " ")
    }

    public static func aliases(for tool: ToolboxTool) -> String {
        return switch tool {
        case .location: "GPS GNSS 经纬度 定位 地图 速度表 海拔 天空图 北斗 格洛纳斯 伽利略 星链 对星 卫星 云图 speedometer altitude sky satellites BeiDou GLONASS Starlink"
        case .lan: "局域网扫描 局域网发现 附近设备 查找设备 Bonjour LAN discovery"
        case .calculator: "单位换算 计算 换算器 科学计算 calculator converter units"
        case .qr: "扫码 识别 生成 二维码 QR code scan"
        case .encoding: "Base64 URL 编码 解码 encode decode"
        case .hash: "文件校验 校验值 对比 checksum SHA256 SHA-256"
        case .traceroute: "路由跟踪 路由追踪 路径跟踪 路径追踪 逐跳 tracert trace route traceroute"
        case .level: "水平 倾斜 角度 校准 归零 inclinometer tilt angle"
        case .ruler: "尺子 量角器 长度 角度 protractor"
        case .motion: "陀螺仪 加速度 gyroscope accelerometer"
        case .compass: "磁场 方向 magnetic compass bearing"
        case .scanner: "OCR 扫码 扫描 二维码 条形码 barcode"
        case .sound: "分贝 噪声 频谱 FFT spectrum audio"
        case .timer: "计时器 秒表 倒计时 stopwatch countdown"
        default: ""
        }
    }

    public static func summary(for tool: ToolboxTool, locale: Locale) -> String {
        func text(_ zh: String, _ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }
        return switch tool {
        case .terminal: text("运行命令，查看输出", "Run commands and inspect output")
        case .vnc: text("连接并操作远程桌面", "Connect to a remote desktop")
        case .browser: text("浏览网页与本地服务", "Browse websites and local services")
        case .ping: text("检查连接延迟与丢包", "Check latency and packet loss")
        case .traceroute: text("查看到目标的网络路径", "Inspect the route to a target")
        case .dns: text("查询域名解析记录", "Look up domain records")
        case .port: text("检查主机的开放端口", "Check a host's open ports")
        case .lan: text("发现当前网络的设备", "Discover devices on your network")
        case .wifi: text("查看当前无线网络", "Inspect the current wireless network")
        case .roaming: text("记录移动时的连接变化", "Record connection changes as you move")
        case .serialAssistant: text("连接设备并收发数据", "Connect to devices and exchange data")
        case .http: text("发送请求并检查响应", "Send requests and inspect responses")
        case .webSocket: text("持续收发双向消息", "Exchange messages over a live connection")
        case .mqtt: text("订阅主题与发布消息", "Subscribe to topics and publish messages")
        case .hash: text("验证文件摘要与完整性", "Verify file checksums and integrity")
        case .json: text("格式化与检查 JSON", "Format and validate JSON")
        case .encoding: text("转换文本编码", "Convert text encodings")
        case .qr: text("识别与生成二维码", "Read and generate QR codes")
        case .level: text("查看水平、倾斜与相对角度", "Check level, tilt and relative angles")
        case .motion: text("查看陀螺仪与加速度曲线", "Inspect gyroscope and acceleration data")
        case .compass: text("查看磁北方向与磁场", "Find magnetic north and inspect magnetic fields")
        case .ruler: text("校准屏幕，测量长度与角度", "Calibrate your screen to measure length and angles")
        case .measure: text("用相机测量距离与平面面积", "Measure distances and flat areas with your camera")
        case .calculator: text("科学计算与常用单位换算", "Scientific calculations and everyday conversions")
        case .location: text("在地图上查看位置、海拔与速度", "Your location, altitude and speed on a map")
        case .photoMeasure: text("按已知长度测量图片", "Measure an image from a known reference")
        case .barometer: text("查看气压与相对高度变化", "Inspect air pressure and relative altitude")
        case .sound: text("查看音量、频谱与主频", "Inspect audio levels, spectrum and frequency")
        case .magnifier: text("放大画面，冻结细节与补光", "Zoom, freeze details and illuminate")
        case .scanner: text("扫码、扫描文档与提取文字", "Scan codes and documents, and extract text")
        case .timer: text("分段秒表与多个倒计时", "Lap timing and multiple countdowns")
        }
    }
}

public struct ToolboxHomeView: View {
    @Environment(\.locale) private var toolboxLocale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var localSearch = ""
    @AppStorage("toolbox.pinnedTools.v1") private var savedPins = ""
    @State private var editingPins = false
    private func text(_ zh: String,_ en: String) -> String { toolboxLocale.language.languageCode?.identifier == "zh" ? zh : en }
    private let availability: [ToolboxTool: ToolboxAvailability]
    private let showsAssistantAvailability: Bool
    private let externalSearch: Binding<String>?
    private let featuredTools: [ToolboxTool]
    private let showsFeaturedTools: Bool
    private let groupFilter: Binding<ToolboxGroup?>?
    private let onOpenNavigation: (() -> Void)?
    private let onOpenTransfer: (() -> Void)?
    private let onOpen: (ToolboxTool) -> Void
    public init(availability: [ToolboxTool: ToolboxAvailability], showsAssistantAvailability: Bool = true,
                search: Binding<String>? = nil, featuredTools: [ToolboxTool] = [.location, .level, .measure, .calculator, .roaming, .http],
                showsFeaturedTools: Bool = true, groupFilter: Binding<ToolboxGroup?>? = nil,
                onOpenNavigation: (() -> Void)? = nil, onOpenTransfer: (() -> Void)? = nil,
                onOpen: @escaping (ToolboxTool) -> Void) {
        self.availability = availability
        self.showsAssistantAvailability = showsAssistantAvailability
        self.externalSearch = search
        self.featuredTools = featuredTools
        self.showsFeaturedTools = showsFeaturedTools
        self.groupFilter = groupFilter
        self.onOpenNavigation = onOpenNavigation
        self.onOpenTransfer = onOpenTransfer
        self.onOpen = onOpen
    }

    private var search: String { externalSearch?.wrappedValue ?? localSearch }

    public var body: some View {
        if externalSearch == nil {
            directory.navigationTitle(text("工具箱", "Toolbox"))
                .searchable(text: $localSearch, prompt: text("搜索工具", "Search tools"))
        } else {
            directory
        }
    }

    private var directory: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 700 && !dynamicTypeSize.isAccessibilitySize
            let tools = matchingTools
            let navigation = showsNavigationLink
            let transfer = showsTransferLink
            let searching = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        if !searching && groupFilter?.wrappedValue == nil && !pins.isEmpty {
                            pinnedShelf
                        } else if showsFeaturedTools && !featured.isEmpty && !searching {
                            featuredShelf(wide: wide, width: geometry.size.width)
                        }
                        VStack(alignment: .leading, spacing: 16) {
                            if groupFilter == nil || searching || groupFilter?.wrappedValue == nil {
                                HStack {
                                    Text(searching ? text("搜索结果", "Results") : text("全部工具", "All tools"))
                                        .font(.headline)
                                        .accessibilityAddTraits(.isHeader)
                                    Spacer()
                                    if !searching {
                                        Button { editingPins = true } label: {
                                            Label(text("编辑常用", "Edit favorites"), systemImage: "pin")
                                                .font(.subheadline).frame(minHeight: 44)
                                        }
                                        .accessibilityIdentifier("toolbox.pins.edit")
                                    }
                                }
                            }
                            if tools.isEmpty && !navigation && !transfer {
                                ContentUnavailableView.search(text: search)
                            }
                            ForEach(ToolboxGroup.allCases, id: \.self) { group in
                                let members = tools.filter { $0.group == group }
                                let showRoute = group == .instruments && navigation
                                let showTransfer = group == .communication && transfer
                                if !members.isEmpty || showRoute || showTransfer {
                                    directoryGroup(group, tools: members, showRoute: showRoute, showTransfer: showTransfer, wide: wide)
                                }
                            }
                        }
                        .accessibilityIdentifier("toolbox.directory")
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, groupFilter == nil ? 16 : 8)
                    .padding(.bottom, 16)
                    .frame(maxWidth: 1100)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .id("directoryTop")
                }
                #if os(iOS)
                .scrollDismissesKeyboard(.interactively)
                #endif
                .onChange(of: groupFilter?.wrappedValue) { _, _ in proxy.scrollTo("directoryTop", anchor: .top) }
                .sheet(isPresented: $editingPins) { pinEditor }
                .onChange(of: search) { _, _ in proxy.scrollTo("directoryTop", anchor: .top) }
            }
        }
    }

    private func directoryGroup(_ group: ToolboxGroup, tools: [ToolboxTool], showRoute: Bool, showTransfer: Bool, wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if groupFilter?.wrappedValue == nil {
                Text(group.title(in: toolboxLocale))
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24), count: wide ? 2 : 1),
                      alignment: .leading, spacing: 0) {
                if showRoute, let onOpenNavigation {
                    shortcutRow(icon: "point.topleft.down.to.point.bottomright.curvepath",
                                title: text("路线导航", "Directions"),
                                detail: text("规划驾车、步行和骑行路线", "Plan driving, walking and cycling routes"),
                                identifier: "toolbox.tool.navigation", action: onOpenNavigation)
                }
                if showTransfer, let onOpenTransfer {
                    shortcutRow(icon: "arrow.left.arrow.right.circle",
                                title: text("局域网传输", "Local Network Transfer"),
                                detail: text("与附近设备收发文件", "Send and receive files with nearby devices"),
                                identifier: "toolbox.tool.transfer", action: onOpenTransfer)
                }
                ForEach(tools) { tool in directoryRow(tool) }
            }
        }
    }

    private func toolBadge<Icon: View>(@ViewBuilder icon: () -> Icon) -> some View {
        icon().font(.title3.weight(.medium)).foregroundStyle(.tint)
            .frame(width: 40, height: 40)
            .background(.tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityHidden(true)
    }

    private var pinChoices: [String] {
        var keys: [String] = []
        if onOpenTransfer != nil { keys.append("transfer") }
        if onOpenNavigation != nil { keys.append("navigation") }
        keys += ToolboxTool.allCases.filter { availability[$0] != nil && !isUnsupported($0) }.map(\.rawValue)
        return keys
    }

    private var pins: [String] {
        let allowed = Set(pinChoices)
        var seen = Set<String>()
        return savedPins.split(separator: ",").map(String.init).filter { allowed.contains($0) && seen.insert($0).inserted }
    }

    private func pinTitle(_ key: String) -> String {
        if let tool = ToolboxTool(rawValue: key) { return tool.title(in: toolboxLocale) }
        return key == "transfer" ? text("局域网传输", "Local Network Transfer") : text("路线导航", "Directions")
    }

    @ViewBuilder private func pinIcon(_ key: String) -> some View {
        if let tool = ToolboxTool(rawValue: key) { ToolboxToolIcon(tool: tool) }
        else { Image(systemName: key == "transfer" ? "arrow.left.arrow.right.circle" : "location.fill") }
    }

    private func changePin(_ key: String) {
        var keys = savedPins.split(separator: ",").map(String.init)
        if keys.contains(key) { keys.removeAll { $0 == key } }
        else if pinChoices.contains(key) { keys.append(key) }
        savedPins = keys.joined(separator: ",")
    }

    private func pinAction(_ key: String) -> some View {
        let selected = pins.contains(key)
        return Button(selected ? text("从常用移除", "Remove from favorites") : text("添加到常用", "Add to favorites"),
                      systemImage: selected ? "pin.slash" : "pin") { changePin(key) }
    }

    private var pinnedShelf: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text("常用工具", "Favorites")).font(.headline).accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(pins, id: \.self) { key in
                        Button {
                            if key == "transfer" { onOpenTransfer?() }
                            else if key == "navigation" { onOpenNavigation?() }
                            else if let tool = ToolboxTool(rawValue: key) { onOpen(tool) }
                        } label: {
                            HStack(spacing: 8) {
                                pinIcon(key).foregroundStyle(.tint).accessibilityHidden(true)
                                Text(pinTitle(key)).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 14).frame(minHeight: 48)
                            .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 15))
                        }
                        .buttonStyle(.plain)
                        .contextMenu { pinAction(key) }
                        .accessibilityIdentifier("toolbox.pinned.\(key)")
                    }
                }
            }
        }
    }

    private var pinEditor: some View {
        NavigationStack {
            List(pinChoices, id: \.self) { key in
                let selected = pins.contains(key)
                Button { changePin(key) } label: {
                    HStack(spacing: 12) {
                        pinIcon(key).frame(width: 28).accessibilityHidden(true)
                        Text(pinTitle(key)).foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.accessibilityAddTraits(selected ? .isSelected : [])
            }
            .navigationTitle(text("常用工具", "Favorites"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(text("完成", "Done")) { editingPins = false }
                }
            }
        }
    }

    private var matchingTools: [ToolboxTool] {
        ToolboxDirectoryFilter.tools(availability: availability, group: groupFilter?.wrappedValue,
                                     query: search, locale: toolboxLocale)
    }

    private var showsNavigationLink: Bool {
        guard onOpenNavigation != nil,
              groupFilter?.wrappedValue == nil || groupFilter?.wrappedValue == .instruments else { return false }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || "路线导航 驾车 步行 骑行 公交 地图 Directions Navigation Driving Walking Cycling Transit"
            .localizedStandardContains(query)
    }

    private var showsTransferLink: Bool {
        guard onOpenTransfer != nil,
              groupFilter?.wrappedValue == nil || groupFilter?.wrappedValue == .communication else { return false }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || "局域网传输 本地传输 文件传输 传文件 发送 接收 附近设备 互传 LocalSend LAN Local Network Transfer Send Receive Files"
            .localizedStandardContains(query)
    }

    private func shortcutRow(icon: String, title: String, detail: String, identifier: String,
                             action: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 12) {
                    toolBadge { Image(systemName: icon) }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                        Text(detail)
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { pinAction(identifier == "toolbox.tool.transfer" ? "transfer" : "navigation") }
            .accessibilityIdentifier(identifier)
            Divider()
        }
    }

    private var featured: [ToolboxTool] {
        featuredTools.filter { availability[$0] != nil && !isUnsupported($0) }
    }

    @ScaledMetric(relativeTo: .title) private var featuredIconHeight: CGFloat = 36

    private func featuredShelf(wide: Bool, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text("快捷工具", "Quick tools")).font(.title2.bold())
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(featured) { tool in
                        Button { onOpen(tool) } label: {
                            VStack(alignment: .leading, spacing: 12) {
                                ToolboxToolIcon(tool:tool)
                                    .font(featuredIconFont).foregroundStyle(.tint)
                                    .frame(height: featuredIconHeight)
                                    .accessibilityHidden(true)
                                Text(tool.title(in: toolboxLocale))
                                    .font(featuredTitleFont).foregroundStyle(.primary)
                                Text(summary(tool)).font(featuredDetailFont).foregroundStyle(.secondary)
                                    .lineLimit(2...)
                                    .fixedSize(horizontal: false, vertical: true)
                                Label(text("打开", "Open"), systemImage: "arrow.right")
                                    .font(featuredDetailFont.weight(.semibold)).foregroundStyle(.tint)
                            }
                            .frame(maxWidth: .infinity, minHeight: featuredMinHeight, alignment: .topLeading)
                            .padding(featuredPadding)
                            #if os(macOS)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
                            #else
                            .background(.background, in: RoundedRectangle(cornerRadius: 16))
                            #endif
                            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.quaternary, lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .frame(width: featuredCardWidth(wide: wide, width: width))
                        .accessibilityIdentifier("toolbox.featured.\(tool.rawValue)")
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
        }.accessibilityIdentifier("toolbox.featured")
    }

    #if os(macOS)
    private var featuredIconFont: Font { .title3 }
    private var featuredTitleFont: Font { .headline }
    private var featuredDetailFont: Font { .callout }
    private let featuredMinHeight: CGFloat = 90
    private let featuredPadding: CGFloat = 12
    private func featuredCardWidth(wide: Bool, width: CGFloat) -> CGFloat { min(208, max(170, width - 64)) }
    #else
    private var featuredIconFont: Font { .title }
    private var featuredTitleFont: Font { .title3.weight(.semibold) }
    private var featuredDetailFont: Font { .subheadline }
    private let featuredMinHeight: CGFloat = 116
    private let featuredPadding: CGFloat = 16
    private func featuredCardWidth(wide: Bool, width: CGFloat) -> CGFloat { wide ? min(270, (width - 60) / 3) : min(255, max(200, width - 68)) }
    #endif

    private func directoryRow(_ tool: ToolboxTool) -> some View {
        VStack(spacing: 0) {
            Button { onOpen(tool) } label: {
                HStack(spacing: 12) {
                    toolBadge { ToolboxToolIcon(tool: tool) }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tool.title(in: toolboxLocale)).font(.body.weight(.medium)).foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(statusOrSummary(tool)).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 8)
                    if showsAssistantAvailability && tool.hasAssistant && !isUnsupported(tool) {
                        Image(systemName: "sparkles").foregroundStyle(.secondary)
                            .fixedSize()
                            .accessibilityLabel(text("支持 AI 助手", "AI assistant available"))
                    }
                    if !isUnsupported(tool) {
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            .fixedSize().accessibilityHidden(true)
                    }
                }.frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                    .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isUnsupported(tool))
            .contextMenu { pinAction(tool.rawValue) }
            .accessibilityIdentifier("toolbox.tool.\(tool.rawValue)")
            Divider()
        }
    }

    private func statusOrSummary(_ tool: ToolboxTool) -> String {
        switch availability[tool] {
        case .needsConfiguration(let reason), .unsupported(let reason): reason
        default: summary(tool)
        }
    }

    private func summary(_ tool: ToolboxTool) -> String {
        ToolboxDirectoryFilter.summary(for: tool, locale: toolboxLocale)
    }
    private func isUnsupported(_ tool: ToolboxTool) -> Bool { if case .unsupported = availability[tool] { true } else { false } }
}

@MainActor
public final class SerialPanelModel: ObservableObject {
    private var locale = Locale.current
    public func updateLocale(_ locale: Locale) { self.locale = locale }
    private func text(_ zh: String,_ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }
    @Published public var input = ""
    @Published public var question = ""
    @Published public var hexadecimal = false
    @Published public var displayHexadecimal = true
    @Published public var lineEnding = SerialLineEnding.none
    @Published public var clearAfterSending = false
    @Published public private(set) var active = true
    @Published private var hiddenThroughSequence: UInt64?
    @Published public private(set) var records: [CaptureRecord] = []
    @Published public private(set) var droppedRecords: UInt64 = 0
    @Published public private(set) var analysis: SerialAnalysisResult?
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var busy = false
    public let session: SerialSession
    private let journal: CaptureJournal
    private let provider: (any SerialAnalysisProvider)?
    private var generation = UUID()
    public init(session: SerialSession, journal: CaptureJournal, provider: (any SerialAnalysisProvider)?) {
        self.session = session; self.journal = journal; self.provider = provider
    }
    public var visibleRecords: [CaptureRecord] {
        guard let hiddenThroughSequence else { return records }
        return records.filter { $0.sequence > hiddenThroughSequence }
    }
    public func clearDisplay() { hiddenThroughSequence = records.map(\.sequence).max() }
    public func invalidate() { active = false; generation = UUID(); busy = false }
    public func refresh() async {
        let expected = generation, state = await journal.snapshot()
        guard active, generation == expected else { return }
        records = state.records; droppedRecords = state.droppedRecords
    }
    public func send() async {
        guard active, !busy else { return }
        let expected = generation, frozenInput = input
        busy = true; defer { if expected == generation { busy = false } }
        do {
            let bytes = try SerialPayloadEncoding.encode(frozenInput, hexadecimal: hexadecimal, lineEnding: lineEnding)
            try await session.send(bytes,expected:session.lease)
            guard active, expected == generation, !Task.isCancelled else { return }
            if clearAfterSending, input == frozenInput { input = "" }
            errorMessage = nil; await refresh()
        } catch { if active, expected == generation { present(error) } }
    }
    public func analyze() async {
        guard active, !busy else { return }
        guard let provider else { errorMessage = text("请先在设置中配置 AI 模型。","Configure an AI model in Settings first."); return }
        let expected = generation
        busy = true; defer { if expected == generation { busy = false } }
        do {
            let result = try await session.analyze(question:question,expected:session.lease,provider:provider)
            guard active, expected == generation, !Task.isCancelled else { return }
            analysis = result; errorMessage = nil
        } catch { if active, expected == generation { present(error) } }
    }
    public func saveSnapshot() async -> URL? {
        do { let url = try await journal.saveSnapshot(); errorMessage = nil; return url }
        catch { present(error); return nil }
    }
    public func export() async -> Data? {
        do { return try await journal.exportJSONLines() } catch { present(error); return nil }
    }
    private func present(_ error: Error) {
        switch error {
        case ToolboxError.invalid: errorMessage = text("发送内容格式有误，请检查 HEX 字节。","Invalid payload. Check the HEX bytes.")
        case ToolboxError.limit: errorMessage = text("发送内容过长或连接忙，请缩短后重试。","The payload is too large or the connection is busy. Shorten it and retry.")
        case ToolboxError.denied: errorMessage = text("此操作未获授权。","This operation was not authorized.")
        case ToolboxError.staleSession: errorMessage = text("连接已失效，请重新连接。","The connection is no longer active. Reconnect to continue.")
        case ToolboxError.revisionConflict: errorMessage = text("记录已在其他位置更新，请重新载入。","The capture changed elsewhere. Reload it before continuing.")
        default: errorMessage = text("操作未完成，请检查连接或输入后重试。","The operation did not finish. Check the connection and input, then retry.")
        }
    }
}

public enum SerialLineEnding: String, CaseIterable, Sendable {
    case none, lf, crlf, cr
    public var bytes: Data {
        switch self { case .none: Data(); case .lf: Data([10]); case .crlf: Data([13, 10]); case .cr: Data([13]) }
    }
}
public enum SerialPayloadEncoding {
    /// Text uses UTF-8. HEX uses exact bytes and ignores text-only line endings.
    public static func encode(_ input: String, hexadecimal: Bool, lineEnding: SerialLineEnding) throws -> Data {
        guard input.utf8.count <= 1024 * 1024 else { throw ToolboxError.limit("serial input") }
        var bytes = hexadecimal ? try Data(hex: input) : Data(input.utf8)
        if !hexadecimal { bytes.append(lineEnding.bytes) }
        guard !bytes.isEmpty, bytes.count <= 256 * 1024 else { throw ToolboxError.limit("serial payload") }
        return bytes
    }
}

/// Host owns the model/session. Reconstructing or dismissing this surface does not close its connection.
public struct SerialClientPanel: View {
    @Environment(\.locale) private var toolboxLocale
    private func text(_ zh: String,_ en: String) -> String { toolboxLocale.language.languageCode?.identifier == "zh" ? zh : en }
    @ObservedObject private var model: SerialPanelModel
    @State private var assistantVisible = false
    private let onSaved: (URL) -> Void
    private let onExport: (Data) -> Void
    public init(model: SerialPanelModel, onSaved: @escaping (URL) -> Void, onExport: @escaping (Data) -> Void) {
        self.model = model; self.onSaved = onSaved; self.onExport = onExport
    }
    public var body: some View {
        VStack(alignment:.leading,spacing:12) {
            ViewThatFits(in: .horizontal) {
                HStack { Text(text("收发记录","Receive and send log")).font(.headline); Spacer(); logControls }
                VStack(alignment: .leading, spacing: 8) { Text(text("收发记录","Receive and send log")).font(.headline); HStack { logControls } }
            }
            if model.droppedRecords > 0 { Text(text("部分较早记录已按滚动上限移除。","Older records were removed by the rolling limit.")).font(.caption).foregroundStyle(.secondary) }
            List(model.visibleRecords) { record in
                VStack(alignment:.leading,spacing:4) {
                    HStack {
                        Text(record.direction == .sent ? "TX →" : record.direction == .received ? "RX ←" : text("事件","Event")).font(.caption.monospaced())
                            .foregroundStyle(record.direction == .sent ? Color.blue : Color.secondary)
                        Text(record.timestamp?.formatted(date:.omitted,time:.standard) ?? text("无时间戳","No timestamp")).font(.caption).foregroundStyle(.secondary)
                        Spacer(); Text("\(record.bytes.count) B").font(.caption.monospacedDigit())
                    }
                    Text(record.redacted ? text("已省略敏感数据","Sensitive payload omitted") : display(record.bytes)).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                    if record.bytes.count > 256 { Text(text("显示前 256 字节","Showing the first 256 bytes")).font(.caption2).foregroundStyle(.secondary) }
                }.padding(.vertical,4)
            }.accessibilityIdentifier("toolbox.serial.log")
            ViewThatFits(in: .horizontal) {
                HStack { sendFormat; lineEnding; Spacer(); clearAfterSending }
                VStack(alignment: .leading) { HStack { sendFormat; lineEnding }; clearAfterSending }
            }
            TextField(model.hexadecimal ? "01 03 00 00" : text("发送内容","Payload"),text:$model.input,axis:.vertical)
                .lineLimit(1...5).textFieldStyle(.roundedBorder)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .accessibilityIdentifier("toolbox.serial.payload")
            HStack {
                Button(text("发送","Send"),systemImage:"paperplane") { Task { await model.send() } }
                    .disabled(model.busy || !model.active || (model.input.isEmpty && (model.hexadecimal || model.lineEnding == .none)))
                    .accessibilityIdentifier("toolbox.serial.send")
                Button(text("保存快照","Save snapshot")) { Task { if let file = await model.saveSnapshot() { onSaved(file) } } }
                Button(text("导出记录","Export capture")) { Task { if let bytes = await model.export() { onExport(bytes) } } }
            }
            if let error = model.errorMessage { Text(error).font(.callout).foregroundStyle(.red).accessibilityAddTraits(.updatesFrequently) }
        }.padding().task { await model.refresh() }
        .onChange(of: toolboxLocale, initial: true) { _, value in model.updateLocale(value) }
        .inspector(isPresented:$assistantVisible) {
            VStack(alignment:.leading,spacing:14) {
                Label(text("AI 助手","AI assistant"),systemImage:"sparkles").font(.headline)
                Text(model.session.endpoint.title).font(.caption).foregroundStyle(.secondary)
                if let analysis = model.analysis {
                    ForEach(Array(analysis.facts.enumerated()),id:\.offset) { _, fact in Text(fact).textSelection(.enabled) }
                    if !analysis.inferences.isEmpty {
                        Text(text("可能原因","Possible causes")).font(.subheadline)
                        ForEach(Array(analysis.inferences.enumerated()),id:\.offset) { _, inference in Text(inference).foregroundStyle(.secondary) }
                    }
                }
                Spacer()
                TextField(text("分析当前数据","Analyze current data"),text:$model.question,axis:.vertical).textFieldStyle(.roundedBorder)
                Button(text("分析","Analyze")) { Task { await model.analyze() } }.disabled(model.busy)
                Text(text("授权范围内诊断与收发，写入沿用现有审批。","Diagnostics and exchange stay within your authorization; writes use existing approval.")).font(.caption).foregroundStyle(.secondary)
            }.padding()
        }
    }
    private func display(_ bytes: Data) -> String {
        let prefix = Data(bytes.prefix(256))
        return model.displayHexadecimal ? prefix.hex : String(decoding: prefix, as: UTF8.self)
    }
    @ViewBuilder private var logControls: some View {
        Picker(text("显示格式","Display format"),selection:$model.displayHexadecimal) {
            Text("HEX").tag(true); Text(text("文本","Text")).tag(false)
        }.pickerStyle(.segmented).frame(width: 150).accessibilityIdentifier("toolbox.serial.displayFormat")
        Button(text("清屏","Clear display"),systemImage:"eraser") { model.clearDisplay() }
            .disabled(model.visibleRecords.isEmpty).accessibilityIdentifier("toolbox.serial.clearDisplay")
        Button(text("AI 助手","AI assistant"),systemImage:"sparkles") { assistantVisible.toggle() }
    }
    private var sendFormat: some View {
        Picker(text("发送格式","Send format"),selection:$model.hexadecimal) {
            Text(text("文本","Text")).tag(false); Text("HEX").tag(true)
        }.pickerStyle(.segmented).frame(width: 150).accessibilityIdentifier("toolbox.serial.sendFormat")
    }
    @ViewBuilder private var lineEnding: some View {
        if !model.hexadecimal {
            Picker(text("换行","Line ending"),selection:$model.lineEnding) {
                Text(text("不换行","None")).tag(SerialLineEnding.none)
                Text("LF").tag(SerialLineEnding.lf); Text("CRLF").tag(SerialLineEnding.crlf); Text("CR").tag(SerialLineEnding.cr)
            }.accessibilityIdentifier("toolbox.serial.lineEnding")
        }
    }
    private var clearAfterSending: some View {
        Toggle(text("发送后清空","Clear after sending"),isOn:$model.clearAfterSending).fixedSize()
    }
}
