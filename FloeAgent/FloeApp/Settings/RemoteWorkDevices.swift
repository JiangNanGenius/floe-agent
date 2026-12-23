// SPDX-License-Identifier: MPL-2.0

#if canImport(UIKit)
import SwiftUI
import FloeCore
import FloeDeviceSync

struct RemoteTaskCenterButton: View {
    @ObservedObject var center: DeviceHistorySyncCenter
    let journal: RemoteWorkJournal
    let folder: URL
    @State private var presented = false

    var body: some View {
        if center.enabled {
            Button { presented = true } label: {
                Label(remoteLabel("远程任务", "Remote tasks") + " · Beta", systemImage: "desktopcomputer")
            }
            .accessibilityIdentifier("taskCenter.remote")
            .sheet(isPresented: $presented) {
                NavigationStack {
                    RemoteWorkDevices(center: center, journal: journal, folder: folder)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button(remoteLabel("完成", "Done")) { presented = false }
                            }
                        }
                }
            }
        }
    }
}

struct RemoteWorkDevices: View {
    @ObservedObject var center: DeviceHistorySyncCenter
    let journal: RemoteWorkJournal
    let folder: URL
    @State private var verifying: DeviceNetworkMember?
    @State private var pairingFailed = false
    @State private var storageError = false

    private var candidates: [DeviceNetworkMember] {
        let paired = Set(center.peers.map(\.id))
        return center.networkMembers.filter { member in
            guard let address = try? member.address() else { return false }
            return address.endpointID != center.fingerprint && !paired.contains(address.endpointID)
        }
    }

    var body: some View {
        Form {
            if center.enabled {
                Section {
                    ForEach(center.peers) { peer in
                        NavigationLink {
                            RemoteProjectView(center: center, peer: peer.id, journal: journal, folder: folder)
                                .id(peer.id)
                        } label: {
                            RemotePeerRow(center: center, peer: peer, journal: journal)
                        }
                        .accessibilityIdentifier("remote.peer.\(peer.id)")
                    }
                    if center.peers.isEmpty {
                        Text(remoteLabel("先与电脑配对，再在电脑上选择允许访问的项目。", "Pair a computer, then grant access to projects on that computer."))
                            .foregroundStyle(.secondary).accessibilityIdentifier("remote.empty")
                    }
                } header: {
                    Text(remoteLabel("选择执行电脑", "Choose a computer"))
                } footer: {
                    Text(remoteLabel("切换连接路径不会换电脑。项目和文件权限由各台电脑分别管理。",
                                     "Changing routes keeps tasks on the same computer. Manage project and file access on each computer."))
                }
                if !candidates.isEmpty {
                    Section(remoteLabel("网络中发现的设备", "Discovered devices")) {
                        ForEach(candidates) { member in
                            Button { verifying = member } label: {
                                Label(member.name, systemImage: member.executor ? "desktopcomputer" : "network")
                            }
                        }
                    }
                }
                Section {
                    NavigationLink {
                        RemoteWorkRoutes(center: center)
                    } label: {
                        Label(remoteLabel("连接路径", "Connection routes"), systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .accessibilityIdentifier("remote.routes")
                    NavigationLink {
                        DeviceHistorySyncSettings(center: center, showsEnableControl: false)
                            .navigationTitle(FloeL10n.l("settings.sync.device_history.devices") + " · Beta")
                    } label: {
                        Label("settings.sync.device_history.devices", systemImage: "laptopcomputer.and.iphone")
                    }
                }
                if storageError {
                    Text(remoteLabel("无法更新本机的任务记录，请解锁设备并检查存储。", "Unlock this device and check storage to update the task index."))
                }
            } else {
                Text(remoteLabel("跨设备同步已关闭", "Device sync is off"))
            }
        }
        .navigationTitle(remoteLabel("远程任务", "Remote tasks") + " · Beta")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: center.peers.map(\.id), initial: true) { _, ids in
            do {
                try journal.prune { !ids.contains($0.peer) }
                storageError = false
            } catch { storageError = true }
        }
        .sheet(item: $verifying) { member in
            NavigationStack {
                Form {
                    Section {
                        Text(member.name).font(.headline)
                        if let address = try? member.address() {
                            Text(address.endpointID).font(.callout.monospaced()).textSelection(.enabled)
                        }
                    } footer: {
                        Text(remoteLabel("与对方配对页的设备指纹逐字核对。配对后仍需在对方电脑上批准访问。",
                                         "Match the fingerprint on the other device’s pairing screen. Access still requires approval on that computer."))
                    }
                    Button(remoteLabel("指纹一致，确认配对", "Fingerprints match — pair")) {
                        Task {
                            do {
                                let address = try member.address()
                                try await center.pairMember(member)
                                pairingFailed = !center.peers.contains { $0.id == address.endpointID }
                            } catch { pairingFailed = true }
                            verifying = nil
                        }
                    }.disabled(center.busy || !center.networkMembers.contains(member))
                }
                .navigationTitle(remoteLabel("核对设备", "Verify device"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(remoteLabel("取消", "Cancel")) { verifying = nil }
                    }
                }
            }
        }
        .alert(remoteLabel("配对未完成，请刷新后重试。", "Couldn’t pair. Refresh and try again."), isPresented: $pairingFailed) {}
    }
}

private struct RemotePeerRow: View {
    @ObservedObject var center: DeviceHistorySyncCenter
    let peer: DeviceHistoryPeer
    let journal: RemoteWorkJournal
    @Environment(\.scenePhase) private var phase
    @State private var status = ""
    @State private var available = false

    var body: some View {
        HStack {
            Image(systemName: "desktopcomputer").foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(peer.name).lineLimit(2)
                Text(peer.id.prefix(10)).font(.caption.monospaced()).foregroundStyle(.secondary)
                Label(status.isEmpty ? remoteLabel("正在连接…", "Connecting…") : status,
                      systemImage: available ? "checkmark.circle" : "circle")
                    .foregroundStyle(available ? Color.green : Color.secondary).font(.footnote)
            }
        }
        .task(id: phase == .active && center.enabled) {
            guard phase == .active, center.enabled else { return }
            while !Task.isCancelled {
                do {
                    let directory = try await center.deviceTask(.directory, from: peer.id)
                    try Task.checkCancellation()
                    guard let projects = directory.projects else { throw DeviceHistorySyncError.invalidResponse }
                    let scopes = Set(projects.map { RemoteWorkScope(peer: peer.id, project: $0.projectID, grant: $0.grantID) })
                    try journal.prune { $0.peer == peer.id && !scopes.contains($0) }
                    available = !projects.isEmpty
                    status = available ? remoteLabel("可用 · \(projects.count) 个项目", "Available · Projects: \(projects.count)") :
                        remoteLabel("等待项目授权", "Project access needed")
                } catch {
                    guard !Task.isCancelled else { return }
                    available = false
                    switch error {
                    case DeviceHistorySyncError.notShared:
                        do {
                            try journal.prune { $0.peer == peer.id }
                            status = remoteLabel("需要电脑授权", "Access needed")
                        } catch { status = remoteLabel("请检查本机存储", "Check device storage") }
                    case DeviceHistorySyncError.unsupportedVersion:
                        status = remoteLabel("不支持项目任务", "Project tasks unavailable")
                    case DeviceHistorySyncError.busy: status = remoteLabel("电脑正忙", "Busy")
                    default: status = remoteLabel("暂时无法连接", "Unreachable")
                    }
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }
}

struct RemoteWorkRoutes: View {
    @ObservedObject var center: DeviceHistorySyncCenter
    @State private var error = false
    @State private var custom = ""
    @State private var editing = false
    @State private var name = ""
    @State private var saving = false

    var body: some View {
        Form {
            Section {
                TextField(remoteLabel("本机在网络中的名称", "Device name on the network"), text: $name)
                    .onSubmit { saveName() }
                    .accessibilityIdentifier(center.fingerprint == nil ? "remote.starting" : "remote.localName")
                if name != center.networkRoles.name {
                    Button(remoteLabel("保存名称", "Save name")) { saveName() }
                        .disabled(!(1...128).contains(name.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count))
                }
                route(primary: true)
                route(primary: false)
            } header: {
                Text(remoteLabel("设备中心", "Device centers"))
            } footer: {
                Text(remoteLabel("先在电脑上允许本设备加入。主、备中心都能发现设备，转发还需单独授权。能直连时优先直连。",
                                 "Allow this device on each center first. Both can discover devices. Forwarding needs separate permission. Direct connections are preferred."))
            }
            Section {
                Toggle(remoteLabel("允许跨网连接", "Connect across networks"), isOn: Binding(
                    get: { center.usesPublicRelay || center.customRelayURL != nil },
                    set: { enabled in
                        Task {
                            saving = true
                            defer { saving = false }
                            if !enabled, center.customRelayURL != nil {
                                do { try await center.setCustomRelay("") } catch { self.error = true }
                            } else { await center.setPublicRelay(enabled) }
                            error = (center.usesPublicRelay || center.customRelayURL != nil) != enabled
                        }
                    }))
                    .accessibilityIdentifier("remote.crossNetwork")
                if center.usesPublicRelay || center.customRelayURL != nil {
                    Button {
                        custom = center.customRelayURL?.absoluteString ?? ""
                        editing = true
                    } label: {
                        LabeledContent(remoteLabel("中继服务", "Relay"),
                                       value: center.customRelayURL?.host() ?? remoteLabel("第三方公共中继", "Third-party public relay"))
                    }
                    if center.customRelayURL != nil {
                        Button(remoteLabel("改用公共中继", "Use public relay")) {
                            Task { await center.setPublicRelay(true); error = !center.usesPublicRelay }
                        }
                    }
                }
            } footer: {
                Text(remoteLabel("开启后默认尝试第三方公共中继。第三方可见连接元数据，可能限流或中断服务。也可指定兼容的 HTTPS 中继。",
                                 "Enabling this tries a third-party public relay by default. The provider can see connection metadata and may limit or interrupt service. You can specify a compatible HTTPS relay."))
            }
            if center.status == .unableToStart {
                Section {
                    Text(remoteLabel("连接未启动，请检查配置。", "Connection couldn’t start. Check the settings."))
                        .accessibilityIdentifier("remote.startFailed")
                    Button(remoteLabel("重新连接", "Reconnect")) {
                        Task { if center.enabled { await center.setEnabled(true) } }
                    }
                }
            }
        }
        .disabled(center.busy || saving)
        .navigationTitle(remoteLabel("连接路径", "Connection routes"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { name = center.networkRoles.name }
        .alert(remoteLabel("自定义中继", "Custom relay"), isPresented: $editing) {
            TextField("https://", text: $custom).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(remoteLabel("保存", "Save")) {
                Task {
                    do {
                        let value = custom.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !value.isEmpty else { throw DeviceHistorySyncError.invalidResponse }
                        try await center.setCustomRelay(value)
                        error = center.customRelayURL?.absoluteString != URL(string: value)?.absoluteString
                    } catch { self.error = true }
                }
            }
            Button(remoteLabel("取消", "Cancel"), role: .cancel) {}
        }
        .alert(remoteLabel("未能保存，请检查配置。", "Couldn’t save. Check the settings."), isPresented: $error) {}
    }

    @ViewBuilder private func route(primary: Bool) -> some View {
        let roles = center.networkRoles
        let current = primary ? roles.primary : roles.backup
        let other = primary ? roles.backup : roles.primary
        Picker(remoteLabel(primary ? "主中心" : "备用中心", primary ? "Primary" : "Backup"),
               selection: Binding<String?>(get: { current }, set: { id in
                   var updated = center.networkRoles
                   if primary { updated.primary = id } else { updated.backup = id }
                   save(updated)
               })) {
            Text(remoteLabel("不使用", "None")).tag(String?.none)
            ForEach(center.peers.filter { $0.id != other }) { peer in
                Text("\(peer.name) · \(peer.id.prefix(8))").tag(Optional(peer.id))
            }
        }
        .accessibilityIdentifier(primary ? "remote.primary" : "remote.backup")
        if let current {
            let connected = center.connectedCenters.contains(current)
            Label(connected ? remoteLabel("已连接", "Connected") : remoteLabel("未连接，请检查授权和网络", "Offline. Check access and network."),
                  systemImage: connected ? "checkmark.circle" : "wifi.exclamationmark")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func saveName() {
        var roles = center.networkRoles
        roles.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        save(roles)
    }

    private func save(_ roles: DeviceNetworkRoles) {
        guard !saving, (1...128).contains(roles.name.utf8.count) else { error = true; return }
        saving = true
        Task {
            await center.setNetworkRoles(roles)
            error = center.networkRoles != roles
            name = center.networkRoles.name
            saving = false
        }
    }
}
#endif
