// SPDX-License-Identifier: MPL-2.0

import SwiftUI

public struct DeviceHistorySyncSettings: View {
    @ObservedObject private var center: DeviceHistorySyncCenter
    private let showsEnableControl: Bool
    @State private var addingPeer = false
    @State private var peerName = ""
    @State private var peerCode = ""
    @State private var pairError = false
    @State private var editingRelay = false
    @State private var relayAddress = ""
    @State private var relayError = false
    @State private var proposed: DeviceHistoryPairingTicket?
    #if os(macOS)
    @State private var selectedPeer: DeviceHistoryPeer?
    #endif

    public init(center: DeviceHistorySyncCenter, showsEnableControl: Bool = true) {
        self.center = center
        self.showsEnableControl = showsEnableControl
    }

    public var body: some View {
        #if os(macOS)
        pairingForm.sheet(item: $selectedPeer) { peer in
            DeviceHistoryPeerSettings(center: center, peerID: peer.id, title: peer.name)
        }
        #else
        pairingForm
        #endif
    }

    private var pairingForm: some View {
        Form {
            if showsEnableControl {
                Section {
                    Toggle(label("跨设备同步", "Sync Across Devices"), isOn: Binding(
                        get: { center.enabled }, set: { value in Task { await center.setEnabled(value) } }))
                        .disabled(center.busy)
                        .accessibilityIdentifier("deviceHistorySync.enabled")
                    if !center.enabled, let statusText {
                        Text(statusText).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if center.enabled {
                NetworkRoleSection(center: center)
                Section(label("本机配对", "Pair This Device")) {
                    if let code = center.pairingCode {
                        ShareLink(item: code, preview: SharePreview(label("Floe 设备配对信息", "Floe Device Pairing"))) {
                            Label(label("分享配对信息", "Share Pairing Info"), systemImage: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("deviceHistorySync.sharePairing")
                    }
                    Button(label("刷新配对地址", "Refresh Pairing Address"), systemImage: "arrow.clockwise") {
                        Task { await center.refreshPairingCode() }
                    }
                    .disabled(center.fingerprint == nil || center.busy)
                    if let fingerprint = center.fingerprint {
                        DisclosureGroup(label("本机设备指纹", "This Device’s Fingerprint")) {
                            Text(fingerprint).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                .accessibilityIdentifier("deviceHistorySync.fingerprint")
                        }
                    }
                    if let statusText { Text(statusText).font(.callout).foregroundStyle(.secondary) }
                }

                Section(label("已配对设备", "Paired Devices")) {
                    ForEach(center.peers) { peer in
                        #if os(macOS)
                        Button {
                            selectedPeer = peer
                        } label: {
                            peerLabel(peer)
                        }
                        #else
                        NavigationLink {
                            DeviceHistoryPeerSettings(center: center, peerID: peer.id, title: peer.name)
                        } label: {
                            peerLabel(peer)
                        }
                        #endif
                    }
                    Button(label("添加设备", "Add Device"), systemImage: "plus") {
                        peerName = ""
                        peerCode = ""
                        pairError = false
                        addingPeer = true
                    }
                    .disabled(center.pairingCode == nil || center.busy)
                    .accessibilityIdentifier("deviceHistorySync.addDevice")
                }

                Section {
                    Toggle(label("跨网使用第三方公共中继", "Use third-party public relay across networks"), isOn: Binding(
                        get: { center.usesPublicRelay }, set: { value in Task { await center.setPublicRelay(value) } }))
                        .disabled(center.busy)
                    Button {
                        relayAddress = center.customRelayURL?.absoluteString ?? ""
                        relayError = false
                        editingRelay = true
                    } label: {
                        LabeledContent(label("自定义中继", "Custom Relay"), value: center.customRelayURL?.host() ?? "—")
                    }
                    .disabled(center.busy)
                } header: {
                    Text(label("连接选项", "Connection Options"))
                } footer: {
                    Text(label("优先直连。第三方中继可能看到连接元数据，无法保证可用性。自定义中继需兼容 Iroh。", "Direct connections are preferred. Third-party relays see connection metadata and may be unavailable. Custom relays must support Iroh."))
                }
            } else if !showsEnableControl {
                ContentUnavailableView(label("设备同步已关闭", "Device Sync Is Off"),
                                       systemImage: "laptopcomputer")
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("deviceHistorySync.settings")
        .task {
            // The containing app scene owns activation when the switch lives outside this page.
            if showsEnableControl { await center.activate() }
        }
        .sheet(isPresented: $addingPeer) { pairing }
        .alert(label("自定义中继", "Custom Relay"), isPresented: $editingRelay) {
            TextField("https://", text: $relayAddress)
            Button(label("保存", "Save")) {
                Task { do { try await center.setCustomRelay(relayAddress) } catch { relayError = true } }
            }
            Button(label("取消", "Cancel"), role: .cancel) {}
        }
        .alert(label("请输入有效的 HTTPS 中继地址。", "Enter a valid HTTPS relay address."), isPresented: $relayError) {
            Button(label("好", "OK")) {}
        }
    }

    private func peerLabel(_ peer: DeviceHistoryPeer) -> some View {
        LabeledContent(peer.name) {
            Text(label("已共享 \(peer.sharedConversations.count) 个会话",
                       "\(peer.sharedConversations.count) conversations shared"))
        }
    }

    private var statusText: String? {
        center.busy ? label("处理中…", "Working…") : deviceHistoryStatusText(center.status)
    }

    private var pairing: some View {
        NavigationStack {
            Form {
                TextField(label("设备名称", "Device Name"), text: $peerName)
                TextField(label("粘贴对方的配对信息", "Paste Pairing Info"), text: $peerCode, axis: .vertical)
                    .lineLimit(3...5)
                    .font(.caption.monospaced())
                if pairError {
                    Text(label("配对信息无法识别。", "Pairing info couldn’t be read.")).foregroundStyle(.secondary)
                }
                if let proposed {
                    Section(label("核对设备指纹", "Verify the Device Fingerprint")) {
                        Text(proposed.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                        Button(label("确认配对", "Confirm Pairing")) {
                            Task {
                                await center.pair(proposed, named: peerName)
                                if center.peers.contains(where: { $0.id == proposed.id }) { addingPeer = false }
                            }
                        }
                        .disabled(center.busy || peerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } else {
                    Button(label("核对设备", "Verify Device")) {
                        proposed = try? DeviceHistoryPairingTicket(code: peerCode)
                        pairError = proposed == nil
                    }
                    .disabled(peerCode.isEmpty || peerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(label("添加设备", "Add Device"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(label("取消", "Cancel")) { addingPeer = false }
                }
            }
            .onAppear { proposed = nil }
            .onChange(of: peerCode) { _, _ in proposed = nil; pairError = false }
        }
        #if os(macOS)
        .frame(width: 520, height: 430)
        #endif
    }
}

private struct DeviceHistoryPeerSettings: View {
    @ObservedObject var center: DeviceHistorySyncCenter
    let peerID: String
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var local: [DeviceHistoryOffer] = []
    @State private var remote: [DeviceHistoryOffer]?
    @State private var confirmsRemoval = false
    @State private var staleShares: Set<UUID> = []

    var body: some View {
        #if os(macOS)
        NavigationStack {
            details
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(label("完成", "Done")) { dismiss() }
                    }
                }
        }
        .frame(width: 565, height: 570)
        #else
        details
        #endif
    }

    private var details: some View {
        Form {
            Section(label("对方共享的会话", "Shared by This Device")) {
                Button(label("获取会话列表", "Get Conversation List"), systemImage: "arrow.clockwise") {
                    Task { remote = await center.remoteConversations(from: peerID) }
                }
                .accessibilityIdentifier("deviceHistorySync.getConversations")
                .disabled(center.busy)
                if let remote {
                    ForEach(remote) { task in
                        LabeledContent(task.title) {
                            receiveControl(for: task)
                        }
                    }
                    if remote.isEmpty { Text(label("对方暂无共享会话。", "The other device hasn’t shared any conversations.")).foregroundStyle(.secondary) }
                }
                if let progress = center.receiveProgress, progress.peerID == peerID {
                    ProgressView(label("正在同步，已保存 \(progress.addedMessages) 条新消息",
                                       "Syncing · \(progress.addedMessages) new messages saved"))
                        .accessibilityIdentifier("deviceHistorySync.receiveProgress")
                    Button(label("取消同步", "Cancel Sync"), action: center.cancelReceive)
                        .accessibilityIdentifier("deviceHistorySync.cancelReceive")
                } else if center.busy, center.workspacePeerID == peerID {
                    if let progress = center.workspaceProgress {
                        ProgressView(value: Double(progress.processed), total: Double(max(1, progress.total))) {
                            Text(label("正在同步文件 · \(progress.processed)/\(progress.total) 项",
                                       "Syncing files · \(progress.processed)/\(progress.total) items"))
                        }
                    } else {
                        ProgressView(label("正在准备工作区文件…", "Preparing workspace files…"))
                    }
                    Button(label("取消同步", "Cancel Sync"), action: center.cancelReceive)
                } else if center.busy {
                    ProgressView()
                } else if let text = deviceHistoryStatusText(center.status) {
                    Text(text).foregroundStyle(.secondary)
                }
                if center.workspacePeerID == peerID, let result = center.workspaceResult {
                    Text(workspaceStatusText(result)).foregroundStyle(.secondary)
                }
                if let result = center.attachmentResult, result.peerID == peerID {
                    Text(label("已接收 \(result.restoredAttachments) 个附件。",
                               "Received \(result.restoredAttachments) attachments.")).foregroundStyle(.secondary)
                    if result.failedAttachments > 0 {
                        Text(label("\(result.failedAttachments) 个附件未接收，可再次同步。",
                                   "\(result.failedAttachments) attachments are pending. Sync again to retry."))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                ForEach(local) { task in
                    Toggle(task.title, isOn: Binding(get: {
                        center.peers.first(where: { $0.id == peerID })?.sharedConversations.contains(task.id) == true
                    }, set: { enabled in
                        Task { await center.share(task.id, with: peerID, enabled: enabled) }
                    }))
                    .disabled(center.busy)
                    if center.supportsWorkspaceSync,
                       center.peers.first(where: { $0.id == peerID })?.sharedConversations.contains(task.id) == true {
                        Toggle(label("同时共享工作区文件", "Also Share Workspace Files"), isOn: Binding(get: {
                            !staleShares.contains(task.id)
                                && center.peers.first(where: { $0.id == peerID })?.sharesWorkspace(for: task.id) == true
                        }, set: { enabled in
                            Task {
                                await center.shareWorkspace(task.id, with: peerID, enabled: enabled)
                                staleShares = await center.staleWorkspaceShares(for: peerID)
                            }
                        }))
                        .disabled(center.busy)
                        .accessibilityLabel(label("共享 \(task.title) 的工作区文件", "Share workspace files for \(task.title)"))
                        .accessibilityIdentifier("deviceHistorySync.shareWorkspace.\(task.id.uuidString)")
                        if center.requiresAttachmentConsent, !staleShares.contains(task.id),
                           let peer = center.peers.first(where: { $0.id == peerID }), peer.sharesWorkspace(for: task.id) {
                            Toggle(label("共享附件和工具结果", "Share Attachments and Tool Results"), isOn: Binding(get: {
                                center.peers.first(where: { $0.id == peerID })?.sharesAttachments(for: task.id) == true
                            }, set: { enabled in
                                Task { await center.shareAttachments(task.id, with: peerID, enabled: enabled) }
                            }))
                            .disabled(center.busy)
                            .accessibilityIdentifier("deviceHistorySync.shareAttachments.\(task.id.uuidString)")
                        }
                        if center.supportsWorkspaceChanges, !staleShares.contains(task.id),
                           let peer = center.peers.first(where: { $0.id == peerID }), peer.sharesWorkspace(for: task.id) {
                            Toggle(label("同步重命名和删除", "Sync Renames and Deletions"), isOn: Binding(get: {
                                center.peers.first(where: { $0.id == peerID })?.convergesWorkspace(for: task.id) == true
                            }, set: { enabled in
                                Task { await center.shareWorkspace(task.id, with: peerID, enabled: true, propagateChanges: enabled) }
                            }))
                            .disabled(center.busy)
                        }
                        if staleShares.contains(task.id) {
                            Text(label("工作区已变更。重新开启文件共享后可继续同步。",
                                       "The workspace changed. Turn on file sharing again to sync the new workspace."))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if local.isEmpty { Text(label("当前没有可共享的会话。", "No conversations to share.")).foregroundStyle(.secondary) }
            } header: {
                Text(label("共享给这台设备", "Share With This Device"))
            } footer: {
                if center.supportsWorkspaceSync {
                    if center.requiresAttachmentConsent {
                        Text(label("双方开启同步删除后，移除的文件可在工作区的 Floe Sync Conflicts 中找回。",
                                   "When both devices sync deletions, removed files can be recovered in Floe Sync Conflicts."))
                    } else {
                        Text(label("授权后，对方可以接收会话附件和工作区文件。双方开启同步删除时，移除的文件可在工作区的 Floe Sync Conflicts 中找回。",
                                   "File sharing includes conversation attachments and workspace files. With deletion sync on for both devices, removed files can be recovered in Floe Sync Conflicts."))
                    }
                }
            }
            if center.networkRoles.executor || center.networkRoles.center || center.networkRoles.forwarder {
                NetworkGrantSection(center: center, peerID: peerID)
            }
            if center.canHostProjectDrafts {
                Section {
                    Toggle(label("允许接续报价草稿", "Allow quote drafts"), isOn: Binding(
                        get: { center.peers.first(where: { $0.id == peerID })?.projectDraftGrant != nil },
                        set: { enabled in Task { await center.setDraftAccess(for: peerID, enabled: enabled) } }))
                        .disabled(center.busy)
                    if center.peers.first(where: { $0.id == peerID })?.projectDraftGrant != nil {
                        Button(label("打开草稿工作区", "Open drafts folder")) { center.revealDraftFolder(for: peerID) }
                    }
                } footer: {
                    Text(label("只允许该设备提交纪要、取回报价，并在独立工作区内设置跟进。关闭后停止跟进，保留已有文件。",
                               "This device can submit notes, retrieve quotes and schedule follow-ups in a separate folder. Turning this off stops follow-ups and keeps files."))
                }
            }
            Section {
                if center.supportsRemoteControlHosting {
                    Toggle(label("允许远程控制", "Allow Remote Control"), isOn: Binding(
                        get: { center.peers.first(where: { $0.id == peerID })?.trustsRemoteControl == true },
                        set: { enabled in Task { await center.setRemoteControl(peerID, enabled: enabled) } }))
                        .disabled(center.busy)
                        .accessibilityIdentifier("deviceHistorySync.remoteControl.\(peerID)")
                }
                NavigationLink {
                    DeviceRemoteTasksView(center: center, peerID: peerID, title: title + " · Beta")
                } label: {
                    Label(label("远程任务", "Remote Tasks"), systemImage: "macwindow")
                }
                .accessibilityIdentifier("deviceHistorySync.remoteTasks.\(peerID)")
            } header: {
                Text(label("远程控制", "Remote Control"))
            } footer: {
                if center.supportsRemoteControlHosting {
                    Text(label("开启后，这台已配对设备可查看你的全部普通任务、审批操作、回答问题、发送引导和停止任务，无需共享会话或文件。",
                               "When on, this paired device can view all your ordinary tasks, approve actions, answer questions, send guidance, and stop tasks without conversation or file sharing."))
                } else {
                    Text(label("查看对方 Mac 的普通任务并实时操作。对方需开启远程控制授权。",
                               "View and control ordinary tasks on the other Mac. The other device must allow remote control."))
                }
            }
            Section {
                Button(label("解除配对", "Unpair"), role: .destructive) { confirmsRemoval = true }
                    .disabled(center.busy)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(title)
        .task {
            local = await center.localConversations()
            staleShares = await center.staleWorkspaceShares(for: peerID)
        }
        .confirmationDialog(label("解除与此设备的配对？", "Unpair This Device?"), isPresented: $confirmsRemoval) {
            Button(label("解除配对", "Unpair"), role: .destructive) {
                Task { await center.remove(peerID); dismiss() }
            }
        }
    }

    @ViewBuilder
    private func receiveControl(for task: DeviceHistoryOffer) -> some View {
        if task.workspaceFiles == true, center.supportsWorkspaceSync {
            Menu(label("同步", "Sync")) {
                Button(label("会话和工作区", "Conversation and Workspace"), systemImage: "folder") {
                    Task { await center.receive(task.id, from: peerID, includeWorkspace: true) }
                }
                Button(label("仅会话", "Conversation Only"), systemImage: "text.bubble") {
                    Task { await center.receive(task.id, from: peerID) }
                }
            }
            .disabled(center.busy)
        } else {
            Button(label("同步", "Sync")) {
                Task { await center.receive(task.id, from: peerID) }
            }
            .disabled(center.busy)
        }
    }
}

private func workspaceStatusText(_ result: DeviceHistorySyncCenter.WorkspaceResult) -> String {
    switch result {
    case .received(let progress):
        if progress.movedFiles > 0 || progress.deletedFiles > 0 || progress.preservedRemovals > 0 {
            return label("已保存 \(progress.savedFiles) 个文件，重命名 \(progress.movedFiles) 个，移入恢复文件夹 \(progress.deletedFiles) 个，保留 \(progress.conflicts + progress.preservedRemovals) 项不同内容。",
                         "Saved \(progress.savedFiles) files, renamed \(progress.movedFiles), moved \(progress.deletedFiles) to recovery, and preserved \(progress.conflicts + progress.preservedRemovals) differences.")
        }
        if progress.conflicts > 0 {
            return label("已保存 \(progress.savedFiles) 个文件，\(progress.conflicts) 项冲突留在工作区的 Floe Sync Conflicts 文件夹。",
                         "Saved \(progress.savedFiles) files. Find \(progress.conflicts) conflicts in the workspace’s Floe Sync Conflicts folder.")
        }
        return label("工作区已同步，保存 \(progress.savedFiles) 个文件。",
                     "Workspace synced. Saved \(progress.savedFiles) files.")
    case .interrupted(let progress, let reason):
        let saved = progress?.savedFiles ?? 0
        switch reason {
        case .noLongerShared:
            return label("对方已停止共享工作区。已保存 \(saved) 个文件。",
                         "The other device stopped sharing its workspace. Saved \(saved) files.")
        case .tooLarge:
            return label("工作区超出同步上限。", "This workspace exceeds the sync limit.")
        case .workspaceBusy:
            return label("工作区正在使用。结束相关任务后可重试，已保存 \(saved) 个文件。",
                         "This workspace is in use. Finish its active tasks and try again. Saved \(saved) files.")
        case .workspaceUnavailable:
            return label("暂时无法访问工作区。请检查会话的工作区位置。", "The workspace is unavailable. Check the conversation’s workspace location.")
        default:
            return label("工作区同步未完成。已保存 \(saved) 个文件，可以重试。",
                         "Workspace sync was interrupted. Saved \(saved) files. You can try again.")
        }
    case .cancelled(let progress):
        let saved = progress?.savedFiles ?? 0
        return label("工作区同步已取消，已保存 \(saved) 个文件。",
                     "Workspace sync cancelled. Saved \(saved) files.")
    }
}

private func deviceHistoryStatusText(_ status: DeviceHistorySyncCenter.Status) -> String? {
    switch status {
    case .idle, .ready: nil
    case .unableToStart: label("暂时无法启动设备同步。", "Device sync couldn’t start.")
    case .transferFailed: label("同步未完成。请检查网络和设备的同步设置后重试。",
                                "Sync couldn’t finish. Check the network and both devices’ sync settings, then try again.")
    case .conflict: label("发现不同版本的消息。两台设备都保留了自己的内容。",
                          "A message differs across devices. Both copies were preserved.")
    case .incompatibleVersion: label("两台设备的同步版本不兼容。", "These devices use incompatible sync versions.")
    case .noLongerShared: label("对方当前没有共享此会话。", "The other device isn’t sharing this conversation.")
    case .tooLarge: label("此次数据超出同步上限。请检查两台设备的版本和会话内容。",
                          "This transfer exceeds its size limit. Check both app versions and the conversation.")
    case .workspaceBusy: label("工作区正在使用。结束相关任务后可重试。", "This workspace is in use. Finish its active tasks and try again.")
    case .workspaceUnavailable: label("暂时无法访问工作区。请检查会话的工作区位置。",
                                      "The workspace is unavailable. Check the conversation’s workspace location.")
    case .interrupted(let count): label("连接中断，已保存 \(count) 条新消息。再次同步可继续。",
                                        "Connection lost. Saved \(count) new messages. Sync again to continue.")
    case .cancelled(let count): label("同步已取消，已保存 \(count) 条新消息。",
                                      "Sync cancelled. Saved \(count) new messages.")
    case .received(let count): label("已同步 \(count) 条新消息。", "Synced \(count) new messages.")
    }
}

func deviceSyncLabel(_ zh: String, _ en: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
}

private func label(_ zh: String, _ en: String) -> String {
    deviceSyncLabel(zh, en)
}

private struct NetworkRoleSection: View {
    @ObservedObject var center: DeviceHistorySyncCenter
    @State private var candidate: DeviceNetworkMember?
    @State private var name = ""
    @State private var failed = false

    private func binding<Value>(_ key: WritableKeyPath<DeviceNetworkRoles, Value>) -> Binding<Value> {
        Binding(get: { center.networkRoles[keyPath: key] }, set: { value in
            var roles = center.networkRoles
            roles[keyPath: key] = value
            Task { await center.setNetworkRoles(roles) }
        })
    }

    var body: some View {
        Section {
            TextField(label("本机名称", "Device name"), text: $name)
                .onAppear { name = center.networkRoles.name }
                .onSubmit {
                    let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if (1...128).contains(value.utf8.count) { binding(\.name).wrappedValue = value }
                    else { name = center.networkRoles.name }
                }
            #if os(macOS)
            Toggle(label("作为设备中心", "Host a directory"), isOn: binding(\.center))
            if center.supportsProjectTasks {
                Toggle(label("在本机执行项目任务", "Execute project tasks here"), isOn: binding(\.executor))
                    .accessibilityIdentifier("deviceNetwork.executor")
            }
            Toggle(label("允许加密转发", "Forward encrypted traffic"), isOn: binding(\.forwarder))
            #endif
            ForEach([true, false], id: \.self) { primary in
                let other = primary ? center.networkRoles.backup : center.networkRoles.primary
                Picker(primary ? label("主中心", "Primary") : label("备用中心", "Backup"),
                       selection: binding(primary ? \.primary : \.backup)) {
                    Text(label("无", "None")).tag(String?.none)
                    ForEach(center.peers.filter { $0.id != other }) { peer in
                        Text(peer.name + (center.connectedCenters.contains(peer.id) ? " ✓" : "")).tag(Optional(peer.id))
                    }
                }
            }
            ForEach(center.networkMembers) { member in
                if let address = try? member.address(), !center.peers.contains(where: { $0.id == address.endpointID }) {
                    Button { candidate = member } label: {
                        Label(member.name, systemImage: "person.badge.plus")
                    }
                }
            }
            if failed { Text(label("无法添加该设备，请重新核对。", "Could not add device. Verify it again.")) }
        } header: { Text(label("设备网络", "Device Network")) }
        footer: {
            Text(label("先与中心配对，再核对成员指纹。中心只能发现设备或转发密文。每台电脑分别授权项目和文件，任务留在执行电脑。",
                       "Pair with a center, then verify each member. Centers discover peers or relay ciphertext. Grant projects and files separately on each computer. Tasks stay on their host."))
        }
        .disabled(center.busy)
        .alert(label("核对设备指纹", "Verify fingerprint"), isPresented: Binding(
            get: { candidate != nil }, set: { if !$0 { candidate = nil } }), presenting: candidate) { member in
            Button(label("已核对，添加", "Verified, add")) {
                Task {
                    do { try await center.pairMember(member); failed = false }
                    catch { failed = true }
                }
            }
            Button(label("取消", "Cancel"), role: .cancel) {}
        } message: { member in
            Text(member.name + "\n" + ((try? member.address().endpointID) ?? member.id))
        }
    }
}

private struct NetworkGrantSection: View {
    @ObservedObject var center: DeviceHistorySyncCenter
    let peerID: String
    @State private var projects: [DeviceLocalProject] = []
    #if os(macOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var refreshID = UUID()
    @State private var checked: CodeRequest?
    @State private var remembered: [MacProjectGrantRow] = []
    @State private var pendingRevoke: UUID?
    @State private var revokeIssue: (row: MacProjectGrantRow, failure: MacProjectRevokeFailure)?
    @State private var listed: CodeRequest?
    @State private var codes: [DeviceTaskProject: String]?

    private struct CodeRequest: Equatable {
        let peerID: String
        let grants: [UUID: DeviceTaskGrant]?
        let visible: Bool
        let eligible: Bool
        let refreshID: UUID
    }

    private var codeRequest: CodeRequest {
        CodeRequest(peerID: peerID, grants: peer?.taskGrants,
                    visible: scenePhase == .active && !center.busy && center.networkRoles.executor,
                    eligible: center.enabled && center.status != .idle && center.status != .unableToStart,
                    refreshID: refreshID)
    }

    // The local list includes projects for other peers. Show a prefix only
    // after the host's own live directory agrees with this peer's grant rows.
    private func refreshCodes(_ request: CodeRequest) async {
        guard !Task.isCancelled, request == codeRequest else { return }
        checked = nil
        listed = nil
        codes = nil
        remembered.removeAll { !$0.matches(peer: request.peerID, grants: request.grants) }
        guard request.visible else { return }
        let local = await center.localProjects()
        guard !Task.isCancelled, request == codeRequest else { return }
        projects = local
        listed = request
        let granted = local.compactMap { center.taskProject($0, for: request.peerID) }
        guard request.eligible, !granted.isEmpty,
              let directory = try? await center.grantedProjects(for: request.peerID),
              !Task.isCancelled, request == codeRequest, directory.count == granted.count,
              Set(directory) == Set(granted) else { return }
        guard let labels = DeviceProjectCode.labels(for: directory) else { return }
        codes = labels
        checked = request
        let visibleIDs = Set(local.map(\.id))
        remembered.removeAll { visibleIDs.contains($0.id) }
        let unique = MacProjectGrantRow.unambiguous(local + remembered.map(\.project))
        remembered.removeAll { !unique.contains($0.id) }
        remembered += local.compactMap { project in
            guard unique.contains(project.id) else { return nil }
            return MacProjectGrantRow(peerID: request.peerID, project: project, grants: request.grants)
        }
    }

    private var unavailableRows: [MacProjectGrantRow] {
        let request = codeRequest
        guard listed == request, request.visible else { return [] }
        let liveIDs = Set(projects.map(\.id))
        let missing = remembered.filter { !liveIDs.contains($0.id) }
        let unique = MacProjectGrantRow.unambiguous(projects + missing.map(\.project))
        return missing.filter {
            $0.matches(peer: request.peerID, grants: request.grants) && unique.contains($0.id)
        }
    }

    private var revokeMessage: String? {
        guard let issue = revokeIssue, let peer, center.status == .unableToStart,
              issue.failure.applies(to: issue.row, peer: peer.id, grants: peer.taskGrants) else { return nil }
        switch issue.failure {
        case .save:
            return label("未能保存，授权仍保留。", "Couldn’t save. Access is still granted.")
        case .refresh:
            return label("本机已撤销，设备同步刷新失败。", "Access was revoked on this Mac. Device sync couldn’t refresh.")
        }
    }

    private func revoke(_ row: MacProjectGrantRow, from request: CodeRequest, unavailable: Bool) {
        guard pendingRevoke == nil, request == codeRequest, listed == request else { return }
        let token = UUID()
        revokeIssue = nil
        pendingRevoke = token
        Task { @MainActor in
            defer {
                if pendingRevoke == token {
                    pendingRevoke = nil
                    refreshID = UUID()
                }
            }
            let current: @MainActor () -> Bool = {
                pendingRevoke == token && request == codeRequest && listed == request &&
                    request.visible && row.matches(peer: request.peerID, grants: request.grants) &&
                    (!unavailable || remembered.contains(row))
            }
            guard current() else { return }
            let local = await center.localProjects()
            guard !Task.isCancelled, current(), row.canRevoke(unavailable: unavailable, in: local) else { return }
            // Saving changes the grants and invalidates the pre-save directory.
            // Check the originating page here and the resulting grant in revokeMessage.
            if let failure = await center.revokeProjectAccess(row, current: current),
               pendingRevoke == token, !Task.isCancelled {
                revokeIssue = (row, failure)
            }
        }
    }

    @ViewBuilder private func projectToggle(_ project: DeviceLocalProject) -> some View {
        let request = codeRequest
        let row = MacProjectGrantRow(peerID: request.peerID, project: project, grants: request.grants)
        Toggle(project.name, isOn: Binding(
            get: { center.taskProject(project, for: peerID) != nil },
            set: { enabled in
                if !enabled, let row {
                    revoke(row, from: request, unavailable: false)
                } else if enabled, row == nil {
                    Task { await center.setTaskAccess(project, for: peerID, enabled: true) }
                }
            }))
    }

    @ViewBuilder private var unavailableActions: some View {
        let request = codeRequest
        ForEach(unavailableRows) { row in
            HStack {
                VStack(alignment: .leading) {
                    Text(verbatim: row.project.name)
                    Text(label("原项目当前不可用", "Original project currently unavailable"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(label("撤销授权", "Revoke Access"), role: .destructive) {
                    revoke(row, from: request, unavailable: true)
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func comparison(_ grant: DeviceTaskProject) -> String {
        guard checked == codeRequest, let codes else {
            return label("请刷新项目授权", "Refresh project access")
        }
        guard let code = codes[grant] else {
            return label("项目码无法区分，请核对电脑上的项目", "Project codes match. Check the projects on your computer.")
        }
        return label("项目码 ", "Project code ") + code
    }
    #endif
    private var fileAccessLabel: String {
        #if os(macOS)
        label("允许读取、下载和审批写入项目文件", "Allow reading, downloading and approving writes to project files")
        #else
        label("允许取回项目文件", "Allow project file retrieval")
        #endif
    }
    private var peer: DeviceHistoryPeer? { center.peers.first { $0.id == peerID } }
    var body: some View {
        Section {
            if center.networkRoles.center {
                Toggle(label("允许登记和发现成员", "Allow registration and discovery"), isOn: Binding(
                    get: { peer?.directoryAccess == true },
                    set: { value in Task { await center.setNetworkAccess(peerID, directory: value, forwarding: peer?.forwardingAccess == true) } }))
            }
            if center.networkRoles.forwarder {
                Toggle(label("允许使用本机加密转发", "Allow encrypted forwarding"), isOn: Binding(
                    get: { peer?.forwardingAccess == true },
                    set: { value in Task { await center.setNetworkAccess(peerID, directory: peer?.directoryAccess == true, forwarding: value) } }))
            }
            if center.networkRoles.executor {
                ForEach(projects) { project in
                    #if os(macOS)
                    projectToggle(project)
                    #else
                    Toggle(project.name, isOn: Binding(
                        get: { center.taskProject(project, for: peerID) != nil },
                        set: { enabled in Task { await center.setTaskAccess(project, for: peerID, enabled: enabled) } }))
                    #endif
                    if let grant = center.taskProject(project, for: peerID) {
                        #if os(macOS)
                        Text(verbatim: comparison(grant))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        #endif
                        Toggle(fileAccessLabel, isOn: Binding(
                            get: { grant.files }, set: { enabled in Task {
                                await center.setTaskAccess(project, for: peerID, enabled: true, files: enabled)
                            } })).padding(.leading)
                        #if os(macOS)
                        if grant.files && center.supportsFollow {
                            HostedProjectPlans(center: center, project: project, peer: peerID)
                                .id(grant.grantID)
                        }
                        #endif
                    }
                }
                #if os(macOS)
                unavailableActions
                #endif
                if projects.isEmpty { Text(label("没有可用项目", "No available projects")).foregroundStyle(.secondary) }
            }
        } header: {
            #if os(macOS)
            HStack {
                Text(label("本机授权", "Permissions on this computer"))
                if center.networkRoles.executor {
                    Button { refreshID = UUID() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help(label("刷新项目授权", "Refresh project access"))
                    .accessibilityLabel(label("刷新项目授权", "Refresh project access"))
                }
            }
            #else
            Text(label("本机授权", "Permissions on this computer"))
            #endif
        }
        footer: {
            #if os(macOS)
            Text(label("勾选项目后，对方可交办任务、查看进度、处理审批和取回回复。开启文件访问后，模型可读取项目文件，对方可下载文件并逐次批准写入。无需开启全部任务远控。",
                       "A selected project allows tasks, progress, approvals and replies. File access lets the model read project files and the peer download files and approve individual writes. Global remote control is not required."))
            #else
            Text(label("勾选项目后，对方可在该项目中交办任务、查看进度、处理审批和取回回复。文件下载单独授权，无需开启全部任务远控。",
                       "A selected project allows task creation, progress, approvals and replies. File downloads are separate. Global remote control is not required."))
            #endif
        }
        #if os(macOS)
        .task(id: codeRequest) { [request = codeRequest] in
            await refreshCodes(request)
        }
        .disabled(pendingRevoke != nil)
        .alert(label("项目授权", "Project Access"), isPresented: Binding(
            get: { revokeMessage != nil }, set: { if !$0 { revokeIssue = nil } }
        ), presenting: revokeMessage) { _ in
            Button(label("好", "OK"), role: .cancel) {}
        } message: { text in
            Text(verbatim: text)
        }
        .onChange(of: center.status) {
            if center.status != .unableToStart { revokeIssue = nil }
        }
        .onChange(of: peer?.taskGrants) {
            if revokeMessage == nil { revokeIssue = nil }
        }
        .onChange(of: peerID) {
            pendingRevoke = nil
            revokeIssue = nil
            remembered = []
            refreshID = UUID()
        }
        .onChange(of: scenePhase) {
            pendingRevoke = nil
            revokeIssue = nil
            refreshID = UUID()
        }
        .onDisappear {
            pendingRevoke = nil
            revokeIssue = nil
            remembered = []
            checked = nil
            listed = nil
            codes = nil
            refreshID = UUID()
        }
        #else
        .task(id: peerID) { projects = await center.localProjects() }
        #endif
        .disabled(center.busy)
    }
}

#if os(macOS)
// One poll at a time. A confirmed control supersedes that read, and owns
// the next refresh. Folder visibility can change without a new plan revision.
private struct HostedPlanReads {
    private var pending: UUID?
    private(set) var changing = false

    mutating func beginChange() -> Bool {
        guard !changing else { return false }
        pending = nil
        changing = true
        return true
    }

    mutating func begin(afterChange: Bool = false) -> UUID? {
        guard changing == afterChange, pending == nil else { return nil }
        let id = UUID()
        pending = id
        return id
    }

    mutating func finish(_ id: UUID) -> Bool {
        guard pending == id else { return false }
        pending = nil
        changing = false
        return !Task.isCancelled
    }
}

private struct HostedProjectPlans: View {
    @ObservedObject var center: DeviceHistorySyncCenter
    let project: DeviceLocalProject
    let peer: String
    @State private var plans: [DeviceFollowPlan] = []
    @State private var stopping: DeviceFollowPlan?
    @State private var reads = HostedPlanReads()
    @State private var readFailed = false
    @State private var changeFailed = false

    var body: some View {
        Group {
            ForEach(plans) { plan in
                DisclosureGroup {
                    Text(verbatim: plan.folder).textSelection(.enabled)
                    if let at = plan.nextAt {
                        Text(Date(timeIntervalSince1970: Double(at)), format: .dateTime.year().month().day().hour().minute())
                    }
                    ForEach(plan.checks.indices.reversed(), id: \.self) { i in
                        let check = plan.checks[i]
                        Text(Date(timeIntervalSince1970: Double(check.at)), format: .dateTime.month().day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                        switch check.outcome {
                        case .draft: Text(verbatim: check.draft ?? "").textSelection(.enabled)
                        case .failed: Text(label("检查失败", "Check failed"))
                        case .empty: Text(label("暂无资料", "No materials"))
                        case .unchanged: Text(label("资料未变", "No changes"))
                        }
                    }
                    if plan.state != .stopped {
                        HStack {
                            if plan.once != true {
                                Button(plan.state == .paused ? label("恢复", "Resume") : label("暂停", "Pause")) {
                                    change(plan, plan.state == .paused ? .resume : .pause)
                                }
                            }
                            Button(label("停止", "Stop"), role: .destructive) { stopping = plan }
                        }.disabled(reads.changing)
                    }
                } label: {
                    HStack {
                        Text(plan.kind == .quote ? label("报价草稿", "Quote draft") : label("项目简报", "Project brief"))
                        Spacer()
                        Text(state(plan)).foregroundStyle(.secondary)
                    }
                }.padding(.leading)
            }
            if readFailed || changeFailed { Text(label("未能更新跟进计划，请重试。", "Could not update plans. Try again.")) }
        }
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .alert(label("停止这项跟进？", "Stop this follow-up?"), isPresented: Binding(
            get: { stopping != nil }, set: { if !$0 { stopping = nil } }), presenting: stopping) { plan in
                Button(label("停止", "Stop"), role: .destructive) { change(plan, .stop) }
                Button(label("取消", "Cancel"), role: .cancel) { }
            }
    }

    private func state(_ plan: DeviceFollowPlan) -> String {
        switch plan.state {
        case .active: plan.once == true ? label("仅这次", "Once") : label("每 24 小时", "Every 24 hours")
        case .paused: label("已暂停", "Paused")
        case .stopped: label("已停止", "Stopped")
        }
    }

    private func refresh(afterChange: Bool = false) async {
        guard let id = reads.begin(afterChange: afterChange) else { return }
        let current = try? await center.hostedPlans(project, peer: peer)
        guard reads.finish(id) else { return }
        readFailed = current == nil
        let snapshot = current ?? []
        if plans != snapshot { plans = snapshot }
    }

    private func change(_ plan: DeviceFollowPlan, _ action: DeviceFollowAction) {
        guard reads.beginChange() else { return }
        Task {
            do {
                try await center.changeHostedPlan(plan, action: action, project: project, peer: peer)
                changeFailed = false
            } catch { changeFailed = true }
            await refresh(afterChange: true)
        }
    }
}
#endif
