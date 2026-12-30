// SPDX-License-Identifier: MPL-2.0
import Foundation
import Combine
import Network

/// Owns one visible transfer session. Starting discovery never enables receiving.
@MainActor
final class LANTransferCenter: ObservableObject {
    struct Offer {
        let id: UUID
        let host: String
        let alias: String
        let files: [LANFile]
    }
    struct Destination {
        let address: LANNearby
        let peer: LANPeer
    }

    @Published private(set) var selection: [LANOutgoing] = []
    @Published private(set) var inbox: [LANStoredFile] = []
    @Published private(set) var nearby: [LANNearby] = []
    @Published private(set) var receiverAddress: LANNearby?
    @Published private(set) var destination: Destination?
    @Published private(set) var preparing = false
    @Published private(set) var discovering = false
    @Published private(set) var connecting = false
    @Published private(set) var waiting = false
    @Published private(set) var sending = false
    @Published private(set) var pinNeeded = false
    @Published private(set) var offer: Offer?
    @Published private(set) var progress: [String: Int64] = [:]
    @Published private(set) var completed: Set<String> = []
    @Published private(set) var receiving: [LANFile] = []
    @Published var notice: String?
    @Published var pin = ""

    private var receipts: LANSendReceipts?
    private var firstByteAt: TimeInterval?

    func batchProgress() -> LANBatchProgress {
        LANBatchProgress(files: sending ? selection.map(\.file) : receiving, progress: progress,
                         completed: completed, elapsed: firstByteAt.map { ProcessInfo.processInfo.systemUptime - $0 })
    }

    private let queue = DispatchQueue(label: "floe.lan.control", qos: .userInitiated)
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var inbound: LANReceiver?
    private var outbound: LANSender?
    private var work: Task<Void, Never>?
    private var staging: URL?
    private var epoch = UUID()
    private var browseID = UUID()
    private var listID = UUID()
    private var stageID = UUID()
    private var importer: Task<[LANOutgoing], Error>?
    var busy: Bool { preparing || connecting || sending || waiting }
    var selectionBytes: Int64 { selection.reduce(0) { $0 + $1.file.size } }

    private func t(_ zh: String, _ en: String) -> String { WorkbenchText.t(zh, en) }

    func reload() {
        let id = UUID()
        listID = id
        Task {
            let result = try? await Task.detached(priority: .utility) { try LANStorage.list() }.value
            guard listID == id else { return }
            inbox = result ?? []
            if result == nil { notice = t("无法读取收件箱。", "Couldn’t read the inbox.") }
        }
    }

    func remove(_ item: LANStoredFile) {
        guard inbox.contains(item) else { return }
        do {
            let root = try LANStorage.inbox()
            guard item.url.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else {
                throw LANStorage.Failure.changed
            }
            try FileManager.default.removeItem(at: item.url)
        } catch { notice = t("无法删除，请刷新后重试。", "Couldn’t delete the file. Refresh and try again.") }
        reload()
    }

    func add(_ sources: [LANStorage.Selection]) {
        guard !busy, !sources.isEmpty else { return }
        guard sources.count + selection.count <= LANLimits.fileCount else {
            notice = t("一次最多选 32 个文件。", "Select up to 32 files at a time.")
            return
        }
        let names = selection.map { $0.file.fileName.lowercased() } + sources.map { $0.name.lowercased() }
        guard names.count == Set(names).count else {
            notice = t("选取的文件中有重名，请分开发送或先改名。", "Some files have the same name. Send separately or rename them first.")
            return
        }
        let bytes = selectionBytes
        let dir: URL
        do {
            dir = try staging ?? LANStorage.staging()
            staging = dir
        } catch {
            notice = t("无法准备文件，请检查可用空间。", "Couldn’t prepare files. Check free space.")
            return
        }
        notice = nil
        preparing = true
        let id = UUID()
        stageID = id
        let task = Task.detached(priority: .userInitiated) {
            try LANStorage.stage(sources, into: dir, used: bytes)
        }
        importer = task
        Task {
            let result = await task.result
            guard stageID == id else { return }
            preparing = false
            importer = nil
            switch result {
            case .success(let items): selection += items
            case .failure(LANStorage.Failure.limit):
                notice = t("文件总计不能超过 2 GiB。", "Files can total up to 2 GiB.")
            case .failure(LANStorage.Failure.name):
                notice = t("请先简化文件名，再重新选择。", "Shorten or simplify the file name and select it again.")
            case .failure:
                notice = t("请先将文件下载到本机，确认可读且空间充足，再重新选择。",
                           "Download the files to this device, check access and free space, then select again.")
            }
        }
    }

    func deselect(_ item: LANOutgoing) {
        guard !busy, selection.contains(where: { $0.id == item.id }) else { return }
        try? FileManager.default.removeItem(at: item.url)
        selection.removeAll { $0.id == item.id }
    }

    private var networkError: String {
        t("请连接同一局域网，并在系统设置中允许 Floe 访问本地网络。",
          "Join the same local network and allow Local Network access for Floe in Settings.")
    }

    func browse() {
        guard !busy, browser == nil else { return }
        guard let network = LANInterface.current() else { notice = networkError; return }
        let token = UUID()
        browseID = token
        notice = nil
        discovering = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: LANNearby.type, domain: "local."), using: .tcp)
        browser = b
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var found = [String: LANNearby]()
            for result in results {
                if let item = LANNearby.item(result, on: network) { found[item.id] = item }
            }
            let devices = found.values.sorted { $0.name < $1.name }
            Task { @MainActor [weak self] in
                guard let self, self.browseID == token else { return }
                self.nearby = devices
            }
        }
        b.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .waiting:
                Task { @MainActor [weak self] in
                    guard let self, self.browseID == token else { return }
                    self.endBrowse()
                    self.notice = self.networkError
                }
            default: break
            }
        }
        b.start(queue: queue)
    }

    func endBrowse() {
        browseID = UUID()
        browser?.cancel()
        browser = nil
        discovering = false
        nearby = []
    }

    func connect(host: String, port: String, expected: String? = nil) {
        guard !busy else { return }
        stop()
        guard let address = LANAddressInput(host, fallbackPort: port) else {
            notice = t("请输入 IPv4 地址，可带端口，例如 192.168.1.2:53317。",
                       "Enter an IPv4 address, optionally with a port, such as 192.168.1.2:53317.")
            return
        }
        let ip = address.host, port = address.port
        guard let network = LANInterface.current() else { notice = networkError; return }
        guard network.accepts(ip) else {
            notice = t("请输入同一局域网内另一台设备的 IPv4 地址和端口。",
                       "Enter the IPv4 address and port of another device on this local network.")
            return
        }
        let token = epoch
        connecting = true
        work = Task {
            do {
                let identity = try await Task.detached { try LANIdentity() }.value
                guard epoch == token else { return }
                let client = LANSender(peer: identity.info(port: LANLimits.port), identity: identity.identity,
                                       host: ip, port: port)
                outbound = client
                let remote = try await client.register()
                guard epoch == token else { return }
                guard LANInterface.current() == network, expected == nil || expected == remote.fingerprint else {
                    throw LANSenderError.certificateChanged
                }
                let address = LANNearby(host: ip, port: port, fingerprint: remote.fingerprint)
                destination = Destination(address: address, peer: remote)
                connecting = false
            } catch {
                guard epoch == token else { return }
                stop()
                notice = explanation(error)
            }
        }
    }

    func send() {
        guard let target = destination, let client = outbound, !selection.isEmpty, !busy else { return }
        guard LANInterface.current()?.accepts(target.address.host) == true else {
            stop()
            notice = networkError
            return
        }
        let token = epoch
        let items = selection
        let code = pinNeeded ? pin : nil
        pin = ""
        notice = nil
        let ledger = LANSendReceipts()
        receipts = ledger
        firstByteAt = nil
        let forward = report(for: token)
        sending = true
        progress = [:]
        completed = []
        work = Task {
            do {
                try await client.send(items, to: target.peer, pin: code) { event in
                    ledger.record(event)
                    forward(event)
                }
                guard epoch == token else { return }
                stop()
                discardStaging()
                notice = t("接收方已确认收到全部文件。", "The receiver confirmed all files.")
            } catch {
                guard epoch == token else { return }
                if error as? LANSenderError == .pinRequired {
                    sending = false
                    receipts = nil
                    pinNeeded = true
                    notice = t("请核对接收端显示的 PIN。", "Check the PIN shown on the receiving device.")
                } else {
                    stop()
                    notice = explanation(error) + " " + (notice ?? retryHint)
                }
            }
        }
    }

    private var retryHint: String {
        t("请先核对对方已收文件，再决定是否重发。", "Check what arrived before sending again.")
    }

    private func explanation(_ error: Error) -> String {
        switch error as? LANSenderError {
        case .certificateChanged: return t("设备身份已变化，请重新核对。", "Device identity changed. Verify it again.")
        case .declined: return t("对方未接受。", "The receiver declined.")
        case .partial: return t("对方只接受了部分文件。", "Only some files were accepted.")
        case .busy: return t("对方正在传输或已有同名文件。", "The receiver is busy or already has a file with that name.")
        case .rateLimited: return t("尝试过于频繁，请稍后再试。", "Too many attempts. Try again later.")
        case .timedOut: return t("连接超时，请核对地址并让对方保持接收。", "Timed out. Check the address and keep the receiver open.")
        default: return t("连接失败。请核对局域网、端口和本地网络权限。LocalSend 需开启加密。",
                          "Connection failed. Check the network, port and local permission. Enable encryption in LocalSend.")
        }
    }

    func listen() {
        guard !busy else { return }
        stop()
        guard let network = LANInterface.current() else { notice = networkError; return }
        let token = epoch
        waiting = true
        work = Task {
            do {
                let identity = try await Task.detached { try LANIdentity() }.value
                guard epoch == token else { return }
                try start(identity, network: network, port: LANLimits.port, token: token)
            } catch {
                guard epoch == token else { return }
                stop()
                notice = networkError
            }
        }
    }

    private func start(_ identity: LANIdentity, network: LANInterface, port: Int, token: UUID) throws {
        guard let ip = IPv4Address(network.address) else { throw LANIdentity.Failure.identity }
        let options = try identity.parameters()
        options.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: NWEndpoint.Port(rawValue: UInt16(port))!)
        let server = try NWListener(using: options)
        listener = server
        server.stateUpdateHandler = { [weak self, weak server] state in
            Task { @MainActor [weak self, weak server] in
                guard let self, let server, self.epoch == token, self.listener === server else { return }
                switch state {
                case .ready:
                    guard let actual = server.port, self.inbound == nil else { return }
                    let bound = Int(actual.rawValue)
                    let address = LANNearby(host: network.address, port: bound, fingerprint: identity.fingerprint)
                    do {
                        self.inbound = LANReceiver(peer: identity.info(port: bound), directory: try LANStorage.inbox(),
                                                   report: self.report(for: token))
                        self.receiverAddress = address
                        server.service = address.service
                    } catch {
                        self.stop()
                        self.notice = self.t("无法创建收件箱。", "Couldn’t create the inbox.")
                    }
                case .failed(.posix(.EADDRINUSE)) where port != 0:
                    server.cancel()
                    do { try self.start(identity, network: network, port: 0, token: token) }
                    catch { self.stop(); self.notice = self.networkError }
                case .failed, .waiting:
                    self.stop()
                    self.notice = self.networkError
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] connection in
            guard case .hostPort(let host, _) = connection.endpoint, case .ipv4(let source) = host,
                  network == LANInterface.current() else {
                connection.cancel()
                return
            }
            let address = source.rawValue.map { String($0) }.joined(separator: ".")
            guard network.accepts(address) else { connection.cancel(); return }
            Task { @MainActor [weak self, weak server] in
                guard let self, let server, self.epoch == token, self.listener === server, let engine = self.inbound else {
                    connection.cancel()
                    return
                }
                engine.handle(connection, host: address)
            }
        }
        server.start(queue: queue)
    }

    private func report(for token: UUID) -> LANReport {
        { [weak self] event in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.epoch == token else { return }
                self.consume(event)
            }
        }
    }

    private func consume(_ event: LANEvent) {
        switch event {
        case let .offered(id, host, alias, files):
            firstByteAt = nil
            progress = [:]
            completed = []
            notice = nil
            offer = Offer(id: id, host: host, alias: alias, files: files)
        case .progress(let update):
            if firstByteAt == nil, update.bytes > 0 { firstByteAt = ProcessInfo.processInfo.systemUptime }
            if progress[update.file.id] == nil || update.bytes == update.file.size ||
                update.bytes - (progress[update.file.id] ?? 0) >= max(262144, update.file.size / 200) {
                progress[update.file.id] = update.bytes
            }
        case let .received(file, _):
            completed.insert(file.id)
            progress[file.id] = file.size
            if waiting { reload() }
        case .finished:
            guard waiting else { return }
            receiving = []
            notice = t("已保存到收件箱。可从这里分享或存储到“文件”。",
                       "Saved to Inbox. Share or save to Files from here.")
            reload()
        case .failed(let code):
            receiving = []
            offer = nil
            notice = code == "exists" ? t("收件箱已有同名文件，请先另存并移除旧文件。", "A file with this name is already in Inbox. Save and remove the old file first.") :
                code == "timeout" ? t("等待超时。", "Request timed out.") :
                t("本次接收已结束。已收完整的文件仍在收件箱。", "Receiving ended. Completed files remain in Inbox.")
            reload()
        }
    }

    func decide(_ id: UUID, accept: Bool) {
        guard let pending = offer, pending.id == id, let inbound else { return }
        offer = nil
        if accept { receiving = pending.files }
        inbound.decide(id: id, accept: accept)
    }

    func stop() {
        epoch = UUID()
        work?.cancel()
        work = nil
        endBrowse()
        listener?.cancel()
        listener = nil
        inbound?.stop()
        inbound = nil
        outbound?.cancel()
        outbound = nil
        let wasSending = sending
        let oldCount = selection.count
        if let receipts {
            let pending = receipts.remaining(selection)
            let ids = Set(pending.map(\.id))
            for item in selection where !ids.contains(item.id) {
                try? FileManager.default.removeItem(at: item.url)
            }
            selection = pending
            self.receipts = nil
        }
        firstByteAt = nil
        destination = nil
        receiverAddress = nil
        connecting = false
        waiting = false
        sending = false
        pinNeeded = false
        pin = ""
        notice = nil
        if wasSending {
            let confirmed = oldCount - selection.count
            if confirmed == oldCount {
                notice = t("对方已确认全部文件。", "All files were confirmed.")
            } else if confirmed > 0 {
                notice = t("对方已确认 \(confirmed) 个文件，列表只保留未确认项。", "\(confirmed) files confirmed. Only unconfirmed files remain.") + " " + retryHint
            } else { notice = retryHint }
        }
        offer = nil
        receiving = []
        progress = [:]
        completed = []
    }

    private func discardStaging() {
        stageID = UUID()
        importer?.cancel()
        importer = nil
        preparing = false
        selection = []
        if let staging {
            self.staging = nil
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: staging) }
        }
    }

    func close() {
        stop()
        discardStaging()
        listID = UUID()
    }
}
