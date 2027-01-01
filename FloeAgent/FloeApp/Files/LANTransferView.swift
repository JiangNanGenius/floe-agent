// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UniformTypeIdentifiers

struct LANTransferView: View {
    struct Start: Identifiable {
        let id = UUID()
        var file: LANStorage.Selection?
        var inaccessible = false
    }

    let start: Start
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @StateObject private var model = LANTransferCenter()
    @State private var receive = false
    @State private var showPicker = false
    @State private var host = ""
    @State private var port = String(LANLimits.port)
    @State private var loaded = false
    @State private var confirmClose = false
    @State private var deleting: LANStoredFile?

    private func t(_ zh: String, _ en: String) -> String { WorkbenchText.t(zh, en) }
    private func size(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
    private var transferring: Bool { model.sending || model.offer != nil || !model.receiving.isEmpty }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker(t("传输方式", "Mode"), selection: $receive) {
                        Text(t("发送", "Send")).tag(false)
                        Text(t("接收", "Receive")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.busy || model.destination != nil)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                if let notice = model.notice {
                    Label(notice, systemImage: "info.circle").font(.callout)
                        .accessibilityIdentifier("lan.notice")
                }
                if model.sending || !model.receiving.isEmpty { batchStatus }
                if receive {
                    incoming
                    inbox
                } else {
                    outgoing
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(t("局域网传输", "Local Network Transfer"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("关闭", "Close")) {
                        if transferring { confirmClose = true } else { dismiss() }
                    }
                }
            }
            .interactiveDismissDisabled(transferring)
            .confirmationDialog(t("停止传输并关闭？", "Stop transfer and close?"), isPresented: $confirmClose, titleVisibility: .visible) {
                Button(t("停止并关闭", "Stop and Close"), role: .destructive) { model.close(); dismiss() }
                Button(t("继续传输", "Continue Transfer"), role: .cancel) {}
            }
            .alert(t("从收件箱删除？", "Delete from Inbox?"), isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), presenting: deleting) { item in
                Button(t("删除", "Delete"), role: .destructive) { model.remove(item) }
                Button(t("取消", "Cancel"), role: .cancel) {}
            } message: { item in Text(verbatim: item.url.lastPathComponent) }
            .fileImporter(isPresented: $showPicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): model.add(urls.map { LANStorage.Selection($0) })
                case .failure: model.notice = t("无法选择文件，请重试。", "Couldn’t select files. Try again.")
                }
            }
        }
        .task {
            guard !loaded else { return }
            loaded = true
            model.reload()
            if let file = start.file { model.add([file]) }
            if start.inaccessible { model.notice = t("请重新选择原文件。", "Select the original file again.") }
        }
        .onChange(of: receive) { _, _ in model.stop(); model.reload() }
        .onChange(of: phase) { _, state in
            if state == .background { model.clearDirectory() }
            if state == .background, model.waiting || model.connecting || model.sending || model.discovering || model.destination != nil {
                model.stop()
                model.notice = model.notice ?? t("已停止连接。请核对已收文件后再继续。", "Connection stopped. Check received files before continuing.")
            }
            if state == .active { model.reload() }
        }
        .onDisappear { model.close() }
    }

    @ViewBuilder private var outgoing: some View {
        Section {
            ForEach(model.selection) { item in
                HStack {
                    fileRow(item.file, active: model.sending)
                    if !model.busy {
                        Button(role: .destructive) { model.deselect(item) } label: {
                            Image(systemName: "minus.circle").frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(t("移除", "Remove") + " " + item.file.fileName)
                    }
                }
            }
            if model.preparing {
                ProgressView(t("正在准备副本…", "Preparing copies…"))
            } else if !model.sending {
                Button { showPicker = true } label: {
                    Label(t("选择文件", "Choose Files"), systemImage: "doc.badge.plus")
                }.disabled(model.busy)
            }
        } header: {
            Text(t("待发送", "To Send") + " · \(model.selection.count) · " + size(model.selectionBytes))
        } footer: {
            Text(t("最多 32 个文件，共 2 GiB。传输时请保持此页打开。", "Up to 32 files, 2 GiB total. Keep this page open during transfer."))
        }

        if let target = model.destination {
            Section {
                identity(target.address, alias: target.peer.alias)
                if model.pinNeeded {
                    SecureField("PIN", text: $model.pin).keyboardType(.numberPad).disabled(model.sending)
                }
                if !model.sending {
                    Button { model.send() } label: {
                        Label(t("确认发送", "Confirm and Send"), systemImage: "paperplane.fill")
                    }
                    .disabled(model.selection.isEmpty || model.busy || (model.pinNeeded && model.pin.isEmpty))
                }
                Button(model.sending ? t("停止发送", "Stop Sending") : t("更换设备", "Change Device"), role: .destructive) { model.stop() }
            } header: { Text(t("核对接收设备", "Verify Receiver")) }
        } else if model.connecting {
            ProgressView(t("正在连接…", "Connecting…"))
            Button(t("取消", "Cancel"), role: .cancel) { model.stop() }
        } else {
            Section {
                if let kept = model.stoppedResults {
                    HStack {
                        Label(t("已停止 · 保留 \(kept.rows.count) 项", "Stopped · \(kept.rows.count) results kept"),
                              systemImage: "stop.circle").foregroundStyle(.secondary)
                        Spacer()
                        Button(t("清空", "Clear")) { model.clearDirectory() }
                            .buttonStyle(.borderless).frame(minHeight: 44)
                    }
                }
                if model.discovering {
                    if model.discoveryAccessDenied, let settings = URL(string: UIApplication.openSettingsURLString) {
                        Text(t("本地网络访问受限。请在设置中允许 Floe 访问本地网络，返回后重新搜索。",
                               "Local network access is restricted. Allow Local Network for Floe in Settings, then search again."))
                            .font(.callout)
                        Button(t("打开 Floe 设置", "Open Floe Settings")) { openURL(settings) }
                            .accessibilityIdentifier("lan.openSettings")
                    }
                    HStack {
                        if !model.discoveryAccessDenied { ProgressView() }
                        Button(t("停止搜索", "Stop Searching")) { model.stopSearching() }
                            .buttonStyle(.bordered)
                    }
                } else {
                    Button { model.browse() } label: {
                        Label(model.stoppedResults == nil ? t("搜索 Floe 和 LocalSend", "Find Floe and LocalSend Devices") : t("重新搜索", "Search again"),
                              systemImage: model.stoppedResults == nil ? "dot.radiowaves.left.and.right" : "arrow.clockwise")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }.buttonStyle(.borderedProminent)
                }
                ForEach(model.stoppedResults?.rows ?? model.nearby) { device in
                    let current = model.stoppedResults == nil || model.nearby.contains(device)
                    Button { model.connect(device) } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(verbatim: device.name).lineLimit(2)
                                Text(verbatim: device.id).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                if !current {
                                    Text(t("已过期，请重新搜索", "Expired. Search again.")).font(.caption)
                                }
                            }
                        } icon: { Image(systemName: "iphone.and.ipad") }
                    }.disabled(!current)
                }
            } header: {
                Text(t("附近设备", "Nearby Devices"))
            } footer: {
                if model.discoveryAccessDenied {
                    EmptyView()
                } else if model.discovering, let address = model.discoveryAddress {
                    if model.announced {
                        Text(t("已发出搜索请求。请在对方的 LocalSend 开启加密并刷新，点选设备后核对身份。搜索不会接收文件。",
                               "Search sent. Enable encryption and refresh in LocalSend, then select and verify the device. Search won’t accept files."))
                    } else {
                        Text(t("请在对方的 LocalSend 开启加密并刷新，也可添加此地址：\(address)。搜索不会接收文件。",
                               "Enable encryption and refresh in LocalSend, or add this address there: \(address). Search won’t accept files."))
                    }
                } else {
                    Text(t("连接同一 Wi-Fi。请对方在 Floe 开启接收，或在 LocalSend 开启加密。搜不到时可手动连接。",
                           "Join the same Wi-Fi. Ask the other person to start receiving in Floe or enable encryption in LocalSend. You can also connect manually."))
                }
            }.disabled(model.busy)

            Section {
                LabeledContent("IPv4") {
                    TextField("192.168.1.2:53317", text: $host)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel(t("接收地址", "Receiver address"))
                }
                if !host.contains(":") {
                    LabeledContent(t("端口", "Port")) {
                        TextField("53317", text: $port).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    }
                }
                Button(t("连接设备", "Connect")) { model.connect(host: host, port: port) }
                    .disabled(host.isEmpty || (!host.contains(":") && port.isEmpty))
            } header: { Text(t("手动连接 · Floe 或 LocalSend", "Manual Connection · Floe or LocalSend")) }
            footer: {
                Text(t("可直接粘贴“地址:端口”。使用 LocalSend 时请开启加密。",
                       "Enter the receiver’s address and port. Enable encryption when using LocalSend."))
            }.disabled(model.busy)
        }
    }

    @ViewBuilder private var incoming: some View {
        if let offer = model.offer {
            Section {
                Label(offer.alias, systemImage: "tray.and.arrow.down")
                Text(verbatim: offer.host).font(.subheadline.monospacedDigit())
                ForEach(offer.files) { fileRow($0, active: false) }
                Button(t("接收全部", "Accept All") + " · " + size(offer.files.reduce(0) { $0 + $1.size })) {
                    model.decide(offer.id, accept: true)
                }
                Button(t("拒绝", "Decline"), role: .destructive) { model.decide(offer.id, accept: false) }
            } header: { Text(t("仅接收可信设备的文件", "Only accept files from a trusted device")) }
        } else if !model.receiving.isEmpty {
            Section(t("正在接收", "Receiving")) {
                ForEach(model.receiving) { fileRow($0, active: true) }
            }
        }
        Section {
            if let device = model.receiverAddress {
                identity(device, alias: device.name)
                Button {
                    guard model.receiverAddress == device else { return }
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: device.id]],
                                                  options: [.expirationDate: Date().addingTimeInterval(300)])
                    model.notice = t("已复制地址和端口。", "Address and port copied.")
                } label: {
                    Label(t("复制接收地址", "Copy Receiver Address"), systemImage: "doc.on.doc")
                }
            } else if model.waiting {
                ProgressView(t("正在开启…", "Starting…"))
            }
            if model.waiting {
                Button(t("停止接收", "Stop Receiving"), role: .destructive) { model.stop(); model.reload() }
            } else {
                Button { model.listen() } label: {
                    Label(t("开启接收", "Start Receiving"), systemImage: "antenna.radiowaves.left.and.right")
                }.disabled(model.busy)
            }
        } footer: {
            Text(t("保持此页打开，每次接收都需要确认。请对方在 LocalSend 开启加密并刷新。对方注册后，停止接收并切到“发送”即可在附近设备中选择。",
                   "Keep this page open and approve each transfer. Ask the other person to enable encryption and refresh in LocalSend. Once they register, stop receiving and switch to Send to select them under Nearby Devices."))
        }
    }

    private var batchStatus: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let batch = model.batchProgress()
                VStack(alignment: .leading, spacing: 8) {
                    if batch.transferred == 0 && batch.acknowledged == 0 {
                        Label(model.sending ? t("等待对方接收或开始传输", "Waiting for acceptance or transfer")
                              : t("等待文件传入", "Waiting for files"), systemImage: "hourglass")
                    } else if batch.transferred == batch.total && batch.acknowledged < batch.count {
                        Label(t("正在确认文件", "Confirming files"), systemImage: "checkmark.circle")
                    } else {
                        Text(model.sending ? t("正在发送", "Sending") : t("正在接收", "Receiving")).font(.headline)
                    }
                    ProgressView(value: batch.fraction)
                        .accessibilityLabel(t("整批进度", "Overall progress"))
                    Text(size(batch.transferred) + " / " + size(batch.total))
                        .font(.subheadline.monospacedDigit())
                    ViewThatFits(in: .horizontal) {
                        HStack { counters(batch) }.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 4) { counters(batch) }
                    }
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder private func counters(_ batch: LANBatchProgress) -> some View {
        Text(t("已确认 \(batch.acknowledged)/\(batch.count) 个文件", "\(batch.acknowledged)/\(batch.count) files confirmed"))
        if let rate = batch.rate {
            Text(t("平均 ", "Avg. ") + size(Int64(rate)) + "/s")
        }
    }

    private var inbox: some View {
        Section(t("收件箱", "Inbox")) {
            if model.inbox.isEmpty {
                Label(t("暂无文件", "No files yet"), systemImage: "tray").foregroundStyle(.secondary)
            }
            ForEach(model.inbox) { item in
                ShareLink(item: item.url) {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: item.url.lastPathComponent).foregroundStyle(.primary)
                            Text(size(item.size) + " · " + item.modified.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button(t("删除", "Delete"), role: .destructive) { deleting = item }
                }
            }
        }
    }

    private func identity(_ address: LANNearby, alias: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(alias, systemImage: "lock.shield.fill").font(.headline)
            Text(verbatim: address.id).font(.title3.monospacedDigit()).textSelection(.enabled)
            DisclosureGroup(t("核对设备指纹", "Compare Fingerprints")) {
                Text(verbatim: address.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
            }.font(.subheadline)
        }.padding(.vertical, 4)
    }

    private func fileRow(_ file: LANFile, active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: file.fileName)
            Text(size(file.size)).foregroundStyle(.secondary).font(.caption)
            if active {
                if model.completed.contains(file.id) { Label(t("已完成", "Complete"), systemImage: "checkmark.circle") }
                else { ProgressView(value: Double(model.progress[file.id] ?? 0), total: Double(max(1, file.size))) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
