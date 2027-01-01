// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FloeExecution
import FloeToolboxCore
import FloeToolboxUI
import FloeToolboxClients
import FloeToolboxUtilities
import FloeToolboxWorkbenches
import FloeToolboxDiagnostics

struct ToolboxRootView<SpaceSections: View>: View {
    private let spaceSections: SpaceSections
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.locale) private var locale
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.openToolboxNavigation) private var openNavigation
    @ObservedObject var center: ToolboxCenter
    @ObservedObject private var files: ToolboxFileAccess
    private let usesPhoneLayout: Bool
    @State private var selection: ToolboxTool?
    @State private var exportArtifact: ToolboxExportArtifact?
    @State private var exportFailed = false
    @State private var diagnosticOpenFailed = false
    @State private var showingCaptures = false
    @State private var transfer: LANTransferView.Start?
    @State private var toolSearch = ""
    @State private var showingSearch = false
    @FocusState private var searchFocused: Bool
    @State private var showingPhoneLevel = false
    @State private var phoneLevel = ToolboxLevelPhonePresentation()
    @State private var selectedGroup: ToolboxGroup?
    @State private var opensLevelAfterPop = false

    init(center: ToolboxCenter, usesPhoneLayout: Bool, @ViewBuilder spaceSections: () -> SpaceSections) {
        self.spaceSections = spaceSections()
        self.center = center
        self.usesPhoneLayout = usesPhoneLayout
        files = center.files
    }
    private var availability: [ToolboxTool: ToolboxAvailability] {
        var values: [ToolboxTool: ToolboxAvailability] = [:]
        for tool in ToolboxTool.allCases {
            switch tool {
            case .http, .webSocket, .mqtt, .serialAssistant:
                values[tool] = center.connections[tool]?.active == true ? .available :
                    .needsConfiguration(IDELanguageRunText.t("打开后选择连接", "Choose a connection after opening"))
            case .terminal, .vnc:
                values[tool] = .needsConfiguration(IDELanguageRunText.t("选择运行环境或机器", "Choose an environment or machine"))
            default: values[tool] = .available
            }
        }
        return values
    }
    var body: some View {
        // Space is part of the directory, never a sibling of the navigation stack.
        // Pushing a tool, including interactive Back, moves the entire directory.
        NavigationStack {
            VStack(spacing: 0) {
                if !showingPhoneLevel && !opensLevelAfterPop && transfer == nil && !showingCaptures {
                    HStack(spacing: 0) {
                        spaceSections
                        if !usesPhoneLayout {
                            capturesButton.labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44).padding(.trailing, 8)
                        }
                    }
                }
                if usesPhoneLayout {
                    phoneDirectoryActions
                    if !showingSearch && verticalSizeClass != .compact { phoneGroupChips }
                }
                ToolboxHomeView(availability: availability, search: usesPhoneLayout ? $toolSearch : nil,
                                showsFeaturedTools: !usesPhoneLayout,
                                groupFilter: phoneGroupFilter, onOpenNavigation: {
                                    searchFocused = false
                                    openNavigation()
                                }, onOpenTransfer: {
                                    searchFocused = false
                                    transfer = .init()
                                }, onOpen: openTool)
            }
            .accessibilityIdentifier("toolbox.home")
            .floeThemeSidebarSurface()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .task { await center.purgeStaleAssistantsIfNeeded() }
            .navigationDestination(item: $selection) { tool in
                destination(tool)
                    .id(tool)
                    .navigationTitle(tool.title(in: locale))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar(.visible, for: .navigationBar)
                    .toolbar {
                        if usesPhoneLayout {
                            ToolbarItem(placement: .topBarTrailing) { phoneToolSwitcher(current: tool) }
                        }
                    }
            }
        }
        .preference(key: FloeToolSurfaceKey.self,
                    value: selection != nil || showingPhoneLevel || opensLevelAfterPop || transfer != nil || showingCaptures)
        .background {
            if usesPhoneLayout { phoneLevel.sourceWindowAnchor }
        }
        .fullScreenCover(isPresented: $showingPhoneLevel, onDismiss: phoneLevel.finish) {
            NavigationStack {
                ToolboxLevelView(phonePresentation: phoneLevel)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(IDELanguageRunText.t("返回工具箱", "Back to Toolbox"), systemImage: "chevron.backward") {
                                showingPhoneLevel = false
                            }
                            .accessibilityIdentifier("toolbox.level.close")
                        }
                    }
                    .accessibilityIdentifier("toolbox.level.fullScreen")
            }
        }
        .sheet(isPresented: $showingCaptures) { ToolboxCaptureBrowser() }
        .sheet(item: $transfer) { LANTransferView(start: $0) }
        .onDisappear {
            // A full-screen presentation hides this source too. The cover
            // owns cleanup through its onDisappear and the host's onDismiss.
            guard !showingPhoneLevel else { return }
            opensLevelAfterPop = false
            phoneLevel.finish()
        }
        .onChange(of: selection) { old, new in
            if showingPhoneLevel, new != nil { showingPhoneLevel = false }
            if new == nil, opensLevelAfterPop {
                opensLevelAfterPop = false
                Task { @MainActor in openTool(.level) }
            }
            guard let old, old != new else { return }
            if old == .hash { center.checksum.cancel() }
            if old == .browser { environment.toolboxBrowser.leave() }
            // Real route change (Back or another tool), never a sheet,
            // inspector, full-screen file view, rotation or reconstruction.
            // Ownership is revoked synchronously before any deletion await.
            center.disposeAssistantsNow(for: old)
            center.disconnectNow(old); environment.toolboxDiagnostics.closeNow(old)
            if old == .terminal || old == .vnc { environment.toolboxRemote.closeNow() }
        }
        .fileImporter(isPresented: $files.presenting, allowedContentTypes: files.types, allowsMultipleSelection: false) { result in
            files.finish(result.map { $0.first })
        }
        .sheet(item: $exportArtifact) { artifact in
            NavigationStack {
                VStack(spacing: 20) {
                    Image(systemName: "doc.badge.arrow.up").font(.largeTitle)
                    Text(artifact.url.lastPathComponent).textSelection(.enabled)
                        .accessibilityIdentifier("toolbox.export.filename")
                    ShareLink(item: artifact.url) { Label(IDELanguageRunText.t("存储或分享", "Save or share"), systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("toolbox.export.share")
                }.padding()
                .navigationTitle(IDELanguageRunText.t("导出", "Export"))
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(IDELanguageRunText.t("完成", "Done")) { exportArtifact = nil } } }
            }.presentationDetents([.medium, .large])
        }
        .alert(IDELanguageRunText.t("无法打开检测", "Unable to open check"), isPresented: $diagnosticOpenFailed) {
            Button(IDELanguageRunText.t("好", "OK"), role:.cancel) {}
        }
        .alert(IDELanguageRunText.t("未能导出", "Unable to export"), isPresented: $exportFailed) {
            Button(IDELanguageRunText.t("好", "OK"), role: .cancel) {}
        }
    }

    private var capturesButton: some View {
        Button(IDELanguageRunText.t("记录与抓包", "Captures"), systemImage: "list.bullet.rectangle") {
            searchFocused = false
            showingCaptures = true
        }
        .accessibilityIdentifier("toolbox.captures")
    }

    private var phoneGroupFilter: Binding<ToolboxGroup?>? {
        guard usesPhoneLayout else { return nil }
        // Search everything without losing the category to return to on close.
        return showingSearch ? .constant(nil) : $selectedGroup
    }

    private var phoneDirectoryActions: some View {
        HStack(spacing: 8) {
            if showingSearch {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(IDELanguageRunText.t("搜索工具", "Search tools"), text: $toolSearch)
                        .focused($searchFocused)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.search)
                        .onSubmit { searchFocused = false }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("toolbox.search.field")
                    if !toolSearch.isEmpty {
                        Button(IDELanguageRunText.t("清空搜索", "Clear search"), systemImage: "xmark.circle.fill") { toolSearch = "" }
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                .padding(.leading, 12)
                .floePhoneControl(selected: searchFocused, fallback: Color(uiColor: .quaternarySystemFill), radius: 14)
                Button(IDELanguageRunText.t("关闭搜索", "Close search"), systemImage: "xmark") {
                    searchFocused = false
                    toolSearch = ""
                    showingSearch = false
                }
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("toolbox.search.close")
            } else {
                if verticalSizeClass == .compact {
                    phoneGroupChips
                } else {
                    Text(IDELanguageRunText.t("工具箱", "Toolbox"))
                        .font(.title2.bold())
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                Button(IDELanguageRunText.t("搜索工具", "Search tools"), systemImage: "magnifyingglass") {
                    showingSearch = true
                }
                .frame(minWidth: 44, minHeight: 44)
                .floePhoneControl()
                .accessibilityIdentifier("toolbox.search.open")
            }
            if !showingSearch {
                capturesButton.frame(minWidth: 44, minHeight: 44).floePhoneControl()
            }
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .onChange(of: showingSearch) { _, active in searchFocused = active }
    }

    private var phoneGroupChips: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    phoneGroupChip(title: IDELanguageRunText.t("全部", "All"), group: nil)
                    ForEach(ToolboxDirectoryFilter.groups(availability: availability), id: \.self) { group in
                        phoneGroupChip(title: group.title(in: locale), group: group)
                    }
                }
                .padding(.horizontal, verticalSizeClass == .compact ? 4 : 16)
            }
            .onChange(of: selectedGroup, initial: true) { _, group in
                proxy.scrollTo(group?.rawValue ?? "all", anchor: .center)
            }
            .accessibilityIdentifier("toolbox.groups")
        }
    }

    private func phoneGroupChip(title: String, group: ToolboxGroup?) -> some View {
        let selected = selectedGroup == group
        return Button {
            selectedGroup = group
        } label: {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .lineLimit(1)
                .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .floePhoneControl(selected: selected, fallback: selected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.10))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("toolbox.group.\(group?.rawValue ?? "all")")
        .id(group?.rawValue ?? "all")
    }

    private func phoneToolSwitcher(current: ToolboxTool) -> some View {
        Menu {
            ForEach(ToolboxDirectoryFilter.groups(availability: availability), id: \.self) { group in
                Section(group.title(in: locale)) {
                    ForEach(switcherTools(in: group)) { tool in
                        switcherButton(for: tool, current: current)
                    }
                }
            }
        } label: {
            Image(systemName: "square.grid.2x2")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(IDELanguageRunText.t("切换工具", "Switch tool"))
        .accessibilityIdentifier("toolbox.switch")
    }

    private func switcherTools(in group: ToolboxGroup) -> [ToolboxTool] {
        ToolboxDirectoryFilter.tools(availability: availability, group: group, locale: locale)
    }

    private func switcherButton(for tool: ToolboxTool, current: ToolboxTool) -> some View {
        let selected = tool == current
        return Button {
            switchTool(to: tool)
        } label: {
            Label(tool.title(in: locale), systemImage: selected ? "checkmark" : tool.symbol)
        }
        .disabled(selected || isUnsupported(tool))
    }

    private func isUnsupported(_ tool: ToolboxTool) -> Bool {
        if case .unsupported = availability[tool] { return true }
        return false
    }

    private func switchTool(to tool: ToolboxTool) {
        searchFocused = false
        guard tool != selection else { return }
        if usesPhoneLayout && tool == .level {
            if selection == nil {
                openTool(.level)
            } else {
                opensLevelAfterPop = true
                selection = nil
            }
        } else {
            selection = tool
        }
    }

    private func openTool(_ tool: ToolboxTool) {
        searchFocused = false
        if usesPhoneLayout && tool == .level {
            guard !showingPhoneLevel else { return }
            phoneLevel.prepare()
            showingPhoneLevel = true
        } else {
            selection = tool
        }
    }
    @ViewBuilder private func destination(_ tool: ToolboxTool) -> some View {
        switch tool {
        case .http, .webSocket, .mqtt, .serialAssistant:
            ToolboxConnectionPage(tool: tool, center: center, onSave: showExport, onExport: { save($0, extension: "jsonl") })
        case .ping, .traceroute, .dns, .port, .lan:
            ToolboxDiagnosticPage(tool: tool, center: environment.toolboxDiagnostics, onUseEndpoint: useDiagnosticEndpoint)
        case .wifi:
            ToolboxWiFiPage(center: environment.toolboxDiagnostics)
        case .roaming:
            ToolboxRoamingPage(center: environment.toolboxDiagnostics, onExport: { save($0, extension: "json") })
        case .json: ToolboxTextUtilityView(mode: .json)
        case .encoding: ToolboxTextUtilityView(mode: .encoding)
        case .qr: ToolboxQRView(importImage: { try await files.image() }, exportImage: { save($0, extension: "png") })
        case .hash: ChecksumWorkbenchView(model: center.checksum)
        case .terminal, .vnc: ToolboxRemoteWorkspace(kind: tool == .terminal ? .terminal : .vnc)
        case .browser: ToolboxBrowserWorkspace()
        case .level: ToolboxLevelView()
        case .motion: ToolboxMotionView()
        case .compass: ToolboxCompassView()
        case .ruler: ToolboxRulerView()
        case .measure: ToolboxSpatialMeasurementView()
        case .calculator: ToolboxCalculatorView()
        case .location: ToolboxLocationPage()
        case .photoMeasure: ToolboxPhotoMeasureView(importImage: { try await files.image() }, exportImage: { save($0, extension: "png") })
        case .barometer: ToolboxPressureView()
        case .sound: ToolboxSoundPage(environment: environment)
        case .magnifier: ToolboxMagnifierView()
        case .scanner: ToolboxScannerView(importImage: { try await files.image() }, exportArtifact: { data, suffix in
            guard ["png", "pdf", "txt"].contains(suffix) else { exportFailed = true; return }
            save(data, extension: suffix)
        }, saveNote: { text in
            try await ToolboxNotesExport.save(title: IDELanguageRunText.t("扫描记录", "Scan record"), text: text)
        })
        case .timer: ToolboxTimerPage()
        }
    }
    private func useDiagnosticEndpoint(_ tool: ToolboxTool, _ host: String, _ port: UInt16?) {
        guard tool == .ping || tool == .port else { return }
        do {
            let model = try environment.toolboxDiagnostics.model(for:tool)
            guard !model.running else { diagnosticOpenFailed = true; return }
            model.target = host
            if tool == .port, let port { model.ports = String(port) }
            selection = tool // Fill only. An explicit Start on the destination performs the check.
        } catch { diagnosticOpenFailed = true }
    }
    private func showExport(_ url: URL) { exportArtifact = ToolboxExportArtifact(url: url) }
    private func save(_ data: Data, extension suffix: String) {
        do {
            let root = try PersonalContentLibrary.applicationRoot().deletingLastPathComponent().appendingPathComponent("Toolbox/Exports", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent("Export-" + UUID().uuidString).appendingPathExtension(suffix)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            showExport(url)
        } catch { exportFailed = true }
    }
}

private struct ToolboxExportArtifact: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ToolboxConnectionPage: View {
    let tool: ToolboxTool
    @ObservedObject var center: ToolboxCenter
    @ObservedObject private var usbDevices: ToolboxUSBDevices
    let onSave: (URL) -> Void
    let onExport: (Data) -> Void
    @EnvironmentObject private var environment: AppEnvironment
    @State private var setup = ToolboxConnectionSetup()
    @State private var attemptedConnection = false
    @State private var assistant: ToolboxConnection?
    @State private var peripherals: [BluetoothSerialPeripheral] = []
    @State private var selectedPeripheral: UUID?
    @State private var serviceUUID = ""
    @State private var writeUUID = ""
    @State private var notifyUUID = ""
    @State private var scanning = false
    @State private var scanFailure: String?
    @State private var scanGeneration = UUID()
    @State private var scanTask: Task<Void, Never>?
    @State private var manualBluetooth = false
    @State private var packetFailure: String?
    @State private var confirmingConfiguration = false
    @MainActor init(tool: ToolboxTool, center: ToolboxCenter, onSave: @escaping (URL) -> Void, onExport: @escaping (Data) -> Void) {
        self.tool = tool; self.center = center; self.onSave = onSave; self.onExport = onExport
        _usbDevices = ObservedObject(wrappedValue: center.usbDevices)
    }
    var body: some View {
        Group {
            if let owner = center.connections[tool], owner.active {
                connectedWorkbench(owner)
                    .toolbar {
                        Button(IDELanguageRunText.t("助手", "Assistant"), systemImage: "sparkles") { assistant = owner }
                            .accessibilityIdentifier("toolbox.assistant")
                        if tool == .serialAssistant {
                            Button(IDELanguageRunText.t("导入抓包", "Import packets"), systemImage: "square.and.arrow.down") {
                                Task {
                                    do {
                                        guard let url = try await center.files.choose([UTType(filenameExtension: "pcap") ?? .data, UTType(filenameExtension: "pcapng") ?? .data]) else { return }
                                        let capture = try await ToolboxPacketImport.read(url)
                                        guard owner.active else { return }
                                        try await ToolboxPacketImport.append(capture, to: owner.journal)
                                        await owner.serialModel?.refresh()
                                    } catch { packetFailure = IDELanguageRunText.t("未能导入，请检查 PCAP/PCAPNG 文件。", "Unable to import. Check the PCAP/PCAPNG file.") }
                                }
                            }
                        }
                        if tool != .serialAssistant {
                            Button(IDELanguageRunText.t("断开", "Disconnect"), systemImage: "xmark.circle") { center.disconnectNow(tool) }
                        }
                    }
            } else { connectionForm }
        }
        .sheet(item: $assistant) { ToolboxAssistantView(connection: $0) }
        .confirmationDialog(IDELanguageRunText.t("断开后修改连接设置？", "Disconnect to change connection settings?"), isPresented: $confirmingConfiguration, titleVisibility: .visible) {
            Button(IDELanguageRunText.t("断开并配置", "Disconnect and configure")) { center.disconnectNow(tool) }
            Button(IDELanguageRunText.t("取消", "Cancel"), role: .cancel) { }
        }
        .alert(IDELanguageRunText.t("抓包导入", "Packet import"), isPresented: Binding(get: { packetFailure != nil }, set: { if !$0 { packetFailure = nil } })) {
            Button(IDELanguageRunText.t("好", "OK"), role: .cancel) { packetFailure = nil }
        } message: { Text(packetFailure ?? "") }
    }
    private var connectionForm: some View {
        Form {
            if tool == .serialAssistant {
                Section {
                    Label(center.connecting.contains(tool) ? IDELanguageRunText.t("正在连接", "Connecting") : IDELanguageRunText.t("未连接", "Disconnected"),
                        systemImage: center.connecting.contains(tool) ? "arrow.triangle.2.circlepath" : "cable.connector")
                        .accessibilityIdentifier("toolbox.serial.connectionStatus")
                }
                Section { SerialAssistantSetupView(configuration: $setup.serial, connected: false,
                    allowsUSB: ToolboxConnection.includesUSBSerialDriver) }
                    .disabled(center.connecting.contains(tool))
            }
            Section(IDELanguageRunText.t("连接", "Connection")) {
                if tool == .serialAssistant, setup.serial.connection == .bluetooth {
                    bluetoothFields
                } else if tool == .serialAssistant, setup.serial.connection == .usb {
                    if ToolboxConnection.includesUSBSerialDriver {
                        ToolboxUSBSetupView(devices: usbDevices, setup: $setup,
                            busy: center.connecting.contains(tool),
                            find: center.refreshUSBDevices)
                    }
                } else {
                    TextField([ToolboxTool.http, .webSocket].contains(tool) ? "URL" : IDELanguageRunText.t("地址或主机名", "Address or hostname"), text: $setup.address)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("toolbox.address")
                    inputError(.address)
                    if ![ToolboxTool.http, .webSocket].contains(tool) {
                        TextField(IDELanguageRunText.t("端口", "Port"), text: $setup.port).keyboardType(.numberPad)
                            .accessibilityIdentifier("toolbox.port")
                        inputError(.port)
                        if tool == .mqtt || setup.serial.connection == .tcp { Toggle("TLS", isOn: $setup.useTLS) }
                    }
                }
                if tool == .mqtt {
                    Picker(IDELanguageRunText.t("版本", "Version"), selection: $setup.mqttVersion) {
                        Text("MQTT 5").tag(MQTTVersion.v5); Text("MQTT 3.1.1").tag(MQTTVersion.v311)
                    }
                    TextField(IDELanguageRunText.t("用户名（可选）", "Username (optional)"), text: $setup.username).textInputAutocapitalization(.never)
                    SecureField(IDELanguageRunText.t("密码（可选）", "Password (optional)"), text: $setup.password)
                }
                if inputIssues.isEmpty, let error = center.failures[tool] {
                    Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                        .accessibilityIdentifier("toolbox.connection.error")
                }
                if let details = center.failureDetails[tool] {
                    DisclosureGroup(IDELanguageRunText.t("详情", "Details")) { Text(details).font(.caption.monospaced()).textSelection(.enabled) }
                }
                Button(IDELanguageRunText.t("连接", "Connect")) {
                    attemptedConnection = true
                    var value = connectionInput
                    guard value.inputIssues(for: tool).isEmpty else { return }
                    cancelBluetoothScan()
                    do {
                        if tool == .serialAssistant, value.serial.connection == .usb {
                            value.usbRequest = try usbDevices.request(settings: value.usbSettings())
                        }
                        center.connect(tool, setup: value); setup.password = ""
                    } catch { center.reportUSBFailure(error) }
                }.disabled(center.connecting.contains(tool) || (tool == .serialAssistant && setup.serial.connection == .usb && (!ToolboxConnection.includesUSBSerialDriver || !usbDevices.canConnect || usbDevices.configurationIssue(setup) != nil)))
                    .accessibilityIdentifier("toolbox.connect")
                if center.connecting.contains(tool) {
                    HStack { ProgressView(); Button(IDELanguageRunText.t("取消", "Cancel")) { Task { await center.disconnect(tool) } } }
                }
            }
            ToolboxHistorySection(tool: tool, history: center.history, busy: center.connecting.contains(tool)) { configuration in
                guard let restored = configuration.connectionSetup(),
                      restored.serial.connection != .usb || ToolboxConnection.includesUSBSerialDriver else { return }
                cancelBluetoothScan()
                setup = restored; attemptedConnection = false
                selectedPeripheral = restored.bluetooth?.peripheralID; manualBluetooth = false
                peripherals = []; serviceUUID = restored.bluetooth?.serviceUUID ?? ""
                writeUUID = restored.bluetooth?.writeCharacteristicUUID ?? ""; notifyUUID = restored.bluetooth?.notifyCharacteristicUUID ?? ""
                center.clearBluetoothChannels()
                center.resetUSBDevices()
                if restored.serial.connection == .usb { usbDevices.scanIfNeeded() }
            }
        }
        .onChange(of: setup.serial.connection) { _, value in
            if value != .tcp { setup.useTLS = false }
            if value != .usb { center.resetUSBDevices() }
            if value != .bluetooth { cancelBluetoothScan(); center.clearBluetoothChannels() }
        }
        .onDisappear { cancelBluetoothScan() }
    }
    private var connectionInput: ToolboxConnectionSetup {
        var value = setup
        if tool == .serialAssistant, setup.serial.connection == .bluetooth {
            value.bluetoothPeripheralID = selectedPeripheral
            if let selectedPeripheral, manualBluetooth {
                value.bluetooth = .init(peripheralID: selectedPeripheral, serviceUUID: serviceUUID,
                    writeCharacteristicUUID: writeUUID, notifyCharacteristicUUID: notifyUUID.isEmpty ? nil : notifyUUID)
            } else if value.bluetooth?.peripheralID != selectedPeripheral { value.bluetooth = nil }
        }
        return value
    }
    private var inputIssues: [ToolboxConnectionInputIssue] {
        attemptedConnection ? connectionInput.inputIssues(for: tool) : []
    }
    private func cancelBluetoothScan() {
        scanGeneration = UUID(); scanTask?.cancel(); scanTask = nil; scanning = false
    }
    private var bluetoothFields: some View {
        Group {
            Button(IDELanguageRunText.t("查找蓝牙设备", "Find Bluetooth devices")) {
                guard !scanning else { return }; scanning = true; scanFailure = nil
                let generation = UUID(); scanGeneration = generation
                scanTask = Task {
                    defer { if scanGeneration == generation { scanning = false; scanTask = nil } }
                    do {
                        let result = try await environment.bluetoothSerialService.scan(duration: 5)
                        try Task.checkCancellation()
                        guard scanGeneration == generation else { return }; peripherals = result
                    } catch is CancellationError { }
                    catch { if scanGeneration == generation { scanFailure = ToolboxBluetoothPresentation.message(error) } }
                }
            }.disabled(scanning)
            if scanning { ProgressView() }
            if let scanFailure { Text(scanFailure).foregroundStyle(.secondary) }
            Picker(IDELanguageRunText.t("设备", "Device"), selection: Binding(get: { selectedPeripheral }, set: {
                selectedPeripheral = $0; setup.bluetooth = nil; attemptedConnection = false
                center.clearBluetoothChannels()
            })) {
                Text(IDELanguageRunText.t("请选择", "Choose")).tag(UUID?.none)
                if let selectedPeripheral, !peripherals.contains(where: { $0.id == selectedPeripheral }) {
                    Text(IDELanguageRunText.t("上次使用的设备", "Previously used device")).tag(Optional(selectedPeripheral))
                }
                ForEach(peripherals, id: \.id) {
                    Text(($0.name ?? IDELanguageRunText.t("未命名设备", "Unnamed device")) + " · \($0.rssi) dBm").tag(Optional($0.id))
                }
            }.accessibilityIdentifier("toolbox.bluetooth.device")
            inputError(.bluetooth)
            if !manualBluetooth, setup.bluetooth != nil {
                Text(IDELanguageRunText.t("使用上次选择的通道", "Using the previously selected channel")).foregroundStyle(.secondary)
                Button(IDELanguageRunText.t("重新识别通道", "Detect channels again")) {
                    setup.bluetooth = nil; center.clearBluetoothChannels()
                }
            }
            let channels = center.bluetoothChannels.filter { $0.endpoint.peripheralID == selectedPeripheral }
            if !manualBluetooth, !channels.isEmpty {
                ForEach(channels.indices, id: \.self) { index in
                    Button {
                        setup.bluetooth = channels[index].endpoint
                        var value = setup; value.bluetoothPeripheralID = selectedPeripheral
                        center.connect(tool, setup: value)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(ToolboxBluetoothPresentation.title(channels[index], index: index), systemImage: "arrow.up.arrow.down")
                            Text(channels[index].recognition == .unverified
                                ? IDELanguageRunText.t("仅在确认为设备的数据通道时选择", "Choose only if this is your device's data channel")
                                : IDELanguageRunText.t("发送与接收", "Send and receive"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.accessibilityIdentifier("toolbox.bluetooth.channel.\(index)")
                }
            }
            DisclosureGroup(IDELanguageRunText.t("高级设置", "Advanced settings")) {
                Toggle(IDELanguageRunText.t("手动指定通道", "Specify channel manually"), isOn: Binding(get: { manualBluetooth }, set: {
                    manualBluetooth = $0; setup.bluetooth = nil; center.clearBluetoothChannels()
                }))
                if manualBluetooth {
                    TextField(IDELanguageRunText.t("服务 UUID", "Service UUID"), text: $serviceUUID)
                    TextField(IDELanguageRunText.t("写入特征 UUID", "Write characteristic UUID"), text: $writeUUID)
                    TextField(IDELanguageRunText.t("通知特征 UUID（可选）", "Notify characteristic UUID (optional)"), text: $notifyUUID)
                }
                if let endpoint = setup.bluetooth {
                    Text("\(endpoint.serviceUUID)\n\(endpoint.writeCharacteristicUUID)\n\(endpoint.notifyCharacteristicUUID ?? "")")
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
            }.textInputAutocapitalization(.never).autocorrectionDisabled()
        }.disabled(center.connecting.contains(tool))
    }
    @ViewBuilder private func inputError(_ field: ToolboxConnectionInputIssue.Field) -> some View {
        if let issue = inputIssues.first(where: { $0.field == field }) {
            Label(issue.localizedDescription, systemImage: "exclamationmark.circle.fill")
                .font(.callout).foregroundStyle(.red)
                .accessibilityIdentifier("toolbox." + field.rawValue + ".error")
        }
    }
    @ViewBuilder private func connectedWorkbench(_ owner: ToolboxConnection) -> some View {
        if tool == .serialAssistant {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(IDELanguageRunText.t("已连接", "Connected"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityIdentifier("toolbox.serial.connectionStatus")
                        if let endpoint = owner.serial?.endpoint {
                            Text([endpoint.title, owner.usbSummary].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer()
                    Button(IDELanguageRunText.t("连接设置", "Connection settings"), systemImage: "slider.horizontal.3") { confirmingConfiguration = true }
                        .accessibilityIdentifier("toolbox.serial.configure")
                    Button(IDELanguageRunText.t("断开", "Disconnect")) { center.disconnectNow(tool) }
                        .accessibilityIdentifier("toolbox.serial.disconnect")
                }.padding(.horizontal).padding(.vertical, 8)
                Divider()
                workbench(owner)
            }
        } else { workbench(owner) }
    }
    @ViewBuilder private func workbench(_ owner: ToolboxConnection) -> some View {
        if let model = owner.httpModel { HTTPWorkbenchView(model: model, onSave: onSave, onExport: onExport) }
        else if let model = owner.webSocketModel { WebSocketWorkbenchView(model: model, onSave: onSave, onExport: onExport) }
        else if let model = owner.mqttModel { MQTTWorkbenchView(model: model, onSave: onSave, onExport: onExport) }
        else if let model = owner.modbusModel { ModbusWorkbenchView(model: model, onSave: onSave, onExport: onExport) }
        else if let model = owner.serialModel { SerialClientPanel(model: model, onSaved: onSave, onExport: onExport) }
    }
}

private struct ToolboxDiagnosticPage: View {
    @EnvironmentObject private var environment: AppEnvironment
    let tool: ToolboxTool
    @ObservedObject var center: ToolboxDiagnosticsCenter
    var onUseEndpoint: ((ToolboxTool, String, UInt16?) -> Void)? = nil
    @State private var model: DiagnosticWorkbenchModel?
    @State private var failed = false
    var body: some View {
        Group {
            if let model {
                DiagnosticWorkbenchView(model:model,history:AnyView(ToolboxDiagnosticHistory(model:model,history:center.history)),
                    onUseEndpoint:onUseEndpoint,onOpenSettings:{
                        guard let url = URL(string:UIApplication.openSettingsURLString) else { return }
                        UIApplication.shared.open(url)
                    }, ipInformationSettings: tool == .traceroute ? AnyView(
                        IPInformationSettingsShell(owner: environment.toolboxIPInformation)
                    ) : nil)
            }
            else if failed { ContentUnavailableView(IDELanguageRunText.t("暂时无法打开", "Unable to open"), systemImage: "network.slash") }
            else { ProgressView() }
        }.task { do { model = try center.model(for: tool) } catch { failed = true } }
    }
}

private struct ToolboxDiagnosticHistory: View {
    @ObservedObject var model: DiagnosticWorkbenchModel
    @ObservedObject var history: ToolboxHistoryStore
    var body: some View {
        ToolboxHistorySection(tool: model.tool, history: history, runsImmediately: true, busy: model.running || model.stopping) { configuration in
            guard !model.running, !model.stopping else { return }
            configuration.apply(to: model); model.run()
        }
    }
}

private struct ToolboxRoamingPage: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var center: ToolboxDiagnosticsCenter
    let onExport: (Data) -> Void
    @State private var target = ""
    @State private var targetWasEdited = false
    @State private var showingHistory = false
    var body: some View {
        VStack(spacing: 0) {
            ToolboxWiFiIdentityPanel(center: center).padding()
            Divider()
            if let snapshot = center.roaming {
                RoamingTraceView(snapshot: snapshot, isRecording: center.tracing,
                    onStart: { center.startTrace(target: $0, interval: $1) },
                    onStop: { Task { await center.stopTrace() } },
                    onExport: { if let bytes = try? JSONEncoder().encode(snapshot) { onExport(bytes) } },
                    defaultGateway: center.defaultGateway)
            } else {
                Form {
                    TextField(IDELanguageRunText.t("探测目标", "Probe target"), text: Binding(
                        get: { target }, set: { target = $0; targetWasEdited = true }))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("toolbox.roaming.target")
                    Button(IDELanguageRunText.t("使用当前网关", "Use current gateway")) {
                        if let gateway = center.defaultGateway { target = gateway; targetWasEdited = false }
                    }.disabled(center.defaultGateway == nil || center.tracing)
                    if !center.readingNetwork && center.defaultGateway == nil {
                        Text(IDELanguageRunText.t("未能读取当前 Wi-Fi 网关，可手动填写探测目标。", "The current Wi-Fi gateway is unavailable. Enter a probe target manually."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button(IDELanguageRunText.t("开始追踪", "Start trace")) { center.startTrace(target: target.trimmingCharacters(in: .whitespacesAndNewlines), interval: 1) }
                        .disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || center.tracing)
                        .accessibilityIdentifier("toolbox.roaming.start")
                    if center.tracing { ProgressView() }
                    if center.failed { Text(IDELanguageRunText.t("未能开始，请检查目标与权限。", "Unable to start. Check the target and permissions.")) }
                    historySection
                }
            }
        }
        .toolbar {
            if center.roaming != nil {
                Button(IDELanguageRunText.t("历史记录", "History"), systemImage: "clock.arrow.circlepath") { showingHistory = true }
            }
        }
        .sheet(isPresented: $showingHistory) {
            NavigationStack {
                Form { historySection }.navigationTitle(IDELanguageRunText.t("漫游追踪历史", "Roaming history"))
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button(IDELanguageRunText.t("完成", "Done")) { showingHistory = false } } }
            }
        }
        .task { await refresh() }
        .onChange(of: center.defaultGateway) { _, gateway in
            if !targetWasEdited, let gateway { target = gateway }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await refresh() } } }
    }
    private var historySection: some View {
        ToolboxHistorySection(tool: .roaming, history: center.history, runsImmediately: true, busy: center.tracing) { configuration in
            guard !center.tracing else { return }
            target = configuration.target; targetWasEdited = true; showingHistory = false
            center.startTrace(target: configuration.target, interval: configuration.interval)
        }
    }
    private func refresh() async {
        await center.refreshNetworkInfo()
        if !targetWasEdited, let gateway = center.defaultGateway { target = gateway }
    }
}

private struct ToolboxWiFiPage: View {
    @ObservedObject var center: ToolboxDiagnosticsCenter
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        Form {
            ToolboxWiFiIdentityPanel(center: center)
            LabeledContent(IDELanguageRunText.t("网关", "Gateway"), value: center.defaultGateway ?? "—")
            Button(IDELanguageRunText.t("刷新", "Refresh")) { Task { await center.refreshNetworkInfo() } }
                .disabled(center.readingNetwork)
        }
        .task { await center.refreshNetworkInfo() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await center.refreshNetworkInfo() } } }
    }
}

private struct ToolboxWiFiIdentityPanel: View {
    @Environment(\.openURL) private var openURL
    @ObservedObject var center: ToolboxDiagnosticsCenter
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(IDELanguageRunText.t("网络名称（SSID）", "Network name (SSID)"), value: identity?.ssid ?? "—")
            LabeledContent(IDELanguageRunText.t("当前 AP（BSSID）", "Current AP (BSSID)")) {
                Text(identity?.bssid ?? "—").monospaced().textSelection(.enabled)
            }.accessibilityIdentifier("toolbox.wifi.bssid")
            if let message = center.wifiIdentityMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if !center.canReadWiFiIdentity {
                Button(center.needsInitialWiFiAuthorization ? IDELanguageRunText.t("允许读取 Wi-Fi 信息", "Allow Wi-Fi information") : IDELanguageRunText.t("打开定位设置", "Open Location settings")) {
                    if center.needsInitialWiFiAuthorization { Task { await center.requestWiFiIdentityAuthorization() } }
                    else if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }.frame(minHeight: 44)
            }
            if center.readingNetwork { ProgressView().accessibilityLabel(IDELanguageRunText.t("正在读取网络", "Reading network")) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private var identity: FloeToolboxDiagnostics.WiFiIdentity? {
        center.wifiIdentity
    }
}
#endif
