// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeSecurity
import FloePrintCore

private func printText(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

extension PrinterIssue {
    var message: String {
        switch self {
        case .address: printText("请输入带 http 或 https 的局域网 IPv4 地址或 .local 主机名。", "Use a LAN IPv4 address or .local hostname with http or https.")
        case .unauthorized, .credential: printText("请检查 API 密钥及访问权限。", "Check the API key and access permissions.")
        case .conflict: printText("远端文件与本次发送不符。请在打印服务中核对。", "Remote file conflict. Check the file on the print service.")
        case .stale: printText("模型、打印盘或设置已改变，请重新核对切片。", "The model, plate or settings changed. Review the slice again.")
        case .unsupported, .malformed: printText("无法确认打印服务，请核对类型和地址。", "Check the service type and address.")
        case .notFound: printText("在服务中未找到该文件，请稍后刷新。", "File not found on the service. Refresh shortly.")
        case .remoteStart: printText("服务报告可能已排队或启动，请立即在设备端核对。", "The service may have queued or started the file. Check the device immediately.")
        case .storage: printText("无法保存发送记录，请检查可用空间。", "Couldn’t save transfer history. Check free space.")
        case .unknown: printText("连接中断，请核对网络并刷新状态。", "Connection interrupted. Check the network and refresh.")
        }
    }
}

extension PrinterReceipt.Phase {
    var label: String {
        switch self {
        case .absent: printText("服务未找到文件，请核对后再发送", "File not found. Check the service before sending again.")
        case .notSent: printText("发送失败", "Transfer failed")
        case .sending: printText("正在发送", "Sending")
        case .uncertain: printText("收件未确认，请先刷新", "Receipt unconfirmed. Refresh first.")
        case .received: printText("已收件，等待设备端确认", "Received. Confirm on the printer.")
        case .printing: printText("正在打印", "Printing")
        case .paused: printText("已暂停", "Paused")
        case .finished: printText("打印完成", "Print complete")
        case .failed: printText("打印失败", "Print failed")
        case .cancelled: printText("设备已取消", "Cancelled on device")
        case .other: printText("已收件，设备选中了其他文件", "Received. Another file is selected.")
        case .unknown: printText("当前任务状态未知", "Current job status unknown")
        }
    }
}

@Observable @MainActor final class PrintDeliveryStore {
    static let shared = PrintDeliveryStore()
    private struct Catalog: Codable {
        var printers: [PrinterDestination] = []
        var jobs: [PrinterReceipt] = []
    }
    private var catalog = Catalog()
    private let keys = KeychainStore(service: "org.floeagent.ios.print-service", synchronizable: false, accessibility: .whenUnlockedThisDeviceOnly)
    private let file = URL.applicationSupportDirectory.appendingPathComponent("PrintConnections-v1.json")
    private(set) var unavailable = false
    private(set) var messages: [UUID: String] = [:]
    private(set) var progress: [UUID: Double] = [:]
    private(set) var refreshing = Set<UUID>()
    @ObservationIgnored private var uploads: [UUID: Task<Void, Never>] = [:]

    var printers: [PrinterDestination] { catalog.printers }
    func history(_ id: UUID) -> [PrinterReceipt] {
        catalog.jobs.filter { $0.project == id }.sorted {
            $0.created == $1.created ? $0.id.uuidString > $1.id.uuidString : $0.created > $1.created
        }
    }
    func history(_ id: UUID, plate: UUID) -> [PrinterReceipt] { history(id).filter { $0.plate == plate } }
    func summary(for plate: PrintPlateDocument, project: UUID) -> PrintPlateDeliverySummary {
        PrintDeliveryRecovery.summarize(plateID: plate.id, plateResultAsset: plate.resultAsset, receipts: history(project))
    }
    func summary(for plate: PrintPlateDocument, in session: PrintProjectSession) -> PrintPlateDeliverySummary {
        PrintDeliveryRecovery.summarize(plateID: plate.id, plateResultAsset: plate.resultAsset,
            plateResultIsCurrent: Self.plateIsCurrent(plate.id, in: session), receipts: history(session.id))
    }
    func inUse(_ printer: UUID) -> Bool { catalog.jobs.contains { $0.printer == printer && ($0.phase == .sending || refreshing.contains($0.id)) } }

    private init() {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            var value = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: file))
            value.jobs = PrintDeliveryRecovery.restoredJobs(value.jobs)
            catalog = value
            // Persist the recovered state so a relaunch never re-reads an
            // interrupted transfer as actively sending.
            try? persist(value)
        } catch { unavailable = true }
    }

    private func persist(_ next: Catalog) throws {
        guard !unavailable else { throw PrinterIssue.storage }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtection])
            catalog = next
        } catch { throw PrinterIssue.storage }
    }

    func add(_ target: PrinterDestination, key: String) throws {
        guard printers.count < 32, !target.name.isEmpty, !printers.contains(where: { $0.id == target.id }) else { throw PrinterIssue.conflict }
        _ = try target.baseURL()
        if target.needsKey { try keys.store(account: target.id.uuidString, secret: Data(key.utf8)) }
        do {
            var next = catalog
            next.printers.append(target)
            try persist(next)
        } catch {
            try? keys.delete(account: target.id.uuidString)
            throw error
        }
    }

    func remove(_ target: PrinterDestination) throws {
        guard !inUse(target.id) else { throw PrinterIssue.conflict }
        var next = catalog
        next.printers.removeAll { $0.id == target.id }
        next.jobs.removeAll { $0.printer == target.id }
        if target.needsKey {
            do { try keys.delete(account: target.id.uuidString) } catch KeychainStoreError.itemNotFound {}
        }
        try persist(next)
    }

    private func connection(_ target: PrinterDestination) throws -> PrinterTransport {
        guard printers.contains(target) else { throw PrinterIssue.address }
        var key = ""
        if target.needsKey {
            guard let data = try? keys.read(account: target.id.uuidString),
                  let value = String(data: data, encoding: .utf8) else { throw PrinterIssue.credential }
            key = value
        }
        return PrinterTransport(printer: target, key: key)
    }

    static func current(_ job: PrinterReceipt, _ session: PrintProjectSession) -> Bool {
        session.id == job.project && session.document.plateID == job.plate && session.document.revision == job.revision &&
        session.resultIsCurrent && !session.isBusy && !session.isEditing && session.preset == .genericMarlinPLA &&
        session.result?.lastPathComponent == job.digest + ".gcode"
    }

    /// Freshness of a specific plate's own slice, independent of which plate
    /// is currently selected in the workbench. Unsaved project settings
    /// invalidate every plate that inherits them, even before the next refresh.
    static func plateIsCurrent(_ plateID: UUID, in session: PrintProjectSession) -> Bool {
        guard !session.isBusy, !session.isEditing,
              let plate = session.plates.first(where: { $0.id == plateID }),
              !(session.hasUnsavedSettings && plate.settings == nil),
              session.plateSummaries[plateID]?.resultIsCurrent == true,
              plate.resultAsset != nil,
              session.effectiveSettings(for: plate).preset == .genericMarlinPLA else { return false }
        return true
    }

    /// Whether a receipt represents the owning plate's latest verified slice.
    /// Never compares against the editor's currently selected plate.
    static func isCurrent(_ job: PrinterReceipt, in session: PrintProjectSession) -> Bool {
        guard session.id == job.project,
              let plate = session.plates.first(where: { $0.id == job.plate }),
              plate.resultAsset == job.digest + ".gcode" else { return false }
        return plateIsCurrent(job.plate, in: session)
    }

    private func replace(_ receipt: PrinterReceipt) throws {
        var next = catalog
        guard let i = next.jobs.firstIndex(where: { $0.id == receipt.id }) else { throw PrinterIssue.stale }
        next.jobs[i] = receipt
        do { try persist(next) } catch {
            catalog.jobs[i].phase = .uncertain
            throw error
        }
    }

    #if DEBUG
    /// Test-only seam: persists already constructed receipts for one project
    /// without network transfers. Never used to send or start a print.
    func setHistoryForTesting(_ jobs: [PrinterReceipt], project: UUID) throws {
        var next = catalog
        next.jobs.removeAll { $0.project == project }
        next.jobs.append(contentsOf: jobs.filter { $0.project == project })
        try persist(next)
    }
    #endif

    private func hasActiveDuplicate(of job: PrinterReceipt) -> Bool {
        catalog.jobs.contains {
            $0.id == job.id || ($0.printer == job.printer && $0.project == job.project &&
                $0.plate == job.plate && $0.digest == job.digest && !$0.phase.terminal)
        }
    }

    func reuseSources(for job: PrinterReceipt) -> [PrinterReceipt] {
        PrintDeliveryRecovery.reusableSources(project: job.project, printer: job.printer,
            excludingPlate: job.plate, digest: job.digest, byteCount: job.byteCount, receipts: catalog.jobs)
    }

    func hasReuseSource(project: UUID, printer: UUID, excludingPlate: UUID, digest: String) -> Bool {
        catalog.jobs.contains {
            $0.project == project && $0.printer == printer && $0.plate != excludingPlate &&
            $0.digest == digest && $0.phase.canServeAsReuseSource
        }
    }

    func send(_ job: PrinterReceipt, session: PrintProjectSession) throws {
        guard Self.current(job, session), let url = session.result,
              let target = printers.first(where: { $0.id == job.printer }),
              !inUse(target.id), !hasActiveDuplicate(of: job) else { throw PrinterIssue.conflict }
        let client = try connection(target)
        var next = catalog
        if next.jobs.count >= 200 {
            guard let index = next.jobs.lastIndex(where: { $0.phase.terminal }) else { throw PrinterIssue.storage }
            next.jobs.remove(at: index)
        }
        next.jobs.insert(job, at: 0)
        try persist(next)
        progress[job.id] = 0
        session.beginDelivery()
        uploads[job.id] = Task {
            defer { session.finishDelivery(); uploads[job.id] = nil; progress[job.id] = nil }
            var updated = job
            do {
                try await client.upload(job, from: url, validate: {
                    try await MainActor.run {
                        guard Self.current(job, session) else { throw PrinterIssue.stale }
                    }
                }, progress: { value in
                    Task { @MainActor in
                        if let current = self.progress[job.id], value > current { self.progress[job.id] = value }
                    }
                })
                updated.phase = .received
                updated.lastUpdate = Date()
                try replace(updated)
            } catch {
                let issue = error as? PrinterIssue ?? .unknown
                updated.phase = [.stale, .unauthorized, .credential, .address].contains(issue) ? .notSent : .uncertain
                messages[job.id] = issue.message
                do { try replace(updated) } catch { messages[job.id] = PrinterIssue.storage.message }
            }
        }
    }

    /// Explicitly binds a fresh plate slice to another plate's already
    /// verified remote upload with identical bytes. Issues read-only metadata
    /// and status queries only: never re-uploads, selects or starts a job, and
    /// never adopts a previous run's completion before this file runs again.
    func reuse(_ source: PrinterReceipt, for job: PrinterReceipt, session: PrintProjectSession) async throws {
        guard Self.current(job, session), job.project == source.project, job.printer == source.printer,
              job.plate != source.plate, job.digest == source.digest, job.byteCount == source.byteCount,
              source.phase.canServeAsReuseSource,
              let target = printers.first(where: { $0.id == job.printer }),
              !inUse(target.id), !hasActiveDuplicate(of: job) else { throw PrinterIssue.conflict }
        let client = try connection(target)
        try await client.verifyReusable(source)
        let live = try? await client.liveStatus()
        try Task.checkCancellation()
        // Re-check the exact plate/revision after the read-only network awaits.
        guard Self.current(job, session) else { throw PrinterIssue.stale }
        var reused = job
        reused.remoteFilename = source.filename
        reused.reusedFrom = source.id
        reused.phase = .received
        reused.lastUpdate = Date()
        if let live {
            reused = PrintDeliveryRecovery.reconcile(reused, with: live, kind: target.kind)
        }
        var next = catalog
        if next.jobs.count >= 200 {
            guard let index = next.jobs.lastIndex(where: { $0.phase.terminal }) else { throw PrinterIssue.storage }
            next.jobs.remove(at: index)
        }
        next.jobs.insert(reused, at: 0)
        try persist(next)
        messages[reused.id] = nil
    }

    func stop(_ id: UUID) { uploads[id]?.cancel() }

    func refresh(_ id: UUID) async {
        guard let item = catalog.jobs.first(where: { $0.id == id }), item.phase != .sending, !item.phase.terminal,
              let target = printers.first(where: { $0.id == item.printer }), refreshing.insert(id).inserted else { return }
        defer { refreshing.remove(id) }
        do {
            let result = try await connection(target).status(item)
            try Task.checkCancellation()
            try replace(result)
            messages[id] = nil
        } catch {
            if !Task.isCancelled { messages[id] = (error as? PrinterIssue ?? .unknown).message }
        }
    }

    /// Restores live delivery status using read-only queries: one live-job
    /// snapshot per printer, reconciled against every pending plate's own file.
    /// It never uploads a file, starts a print, or copies another file's state.
    func refreshProject(_ project: UUID) async {
        let pending = history(project).filter { !$0.phase.terminal && $0.phase != .sending }
        let grouped = Dictionary(grouping: pending, by: \.printer)
        for (printerID, candidates) in grouped {
            guard !Task.isCancelled else { return }
            // Another refresh may have finished while the previous printer was queried.
            let ids = Set(candidates.map(\.id))
            let jobs = catalog.jobs.filter {
                ids.contains($0.id) && !refreshing.contains($0.id) && !$0.phase.terminal && $0.phase != .sending
            }
            guard let target = printers.first(where: { $0.id == printerID }), !jobs.isEmpty else { continue }
            refreshing.formUnion(jobs.map(\.id))
            defer { refreshing.subtract(jobs.map(\.id)) }
            do {
                let client = try connection(target)
                let live = try await client.liveStatus()
                for job in jobs {
                    try Task.checkCancellation()
                    do {
                        let updated = try await client.reconcile(job, with: live)
                        try Task.checkCancellation()
                        try replace(updated)
                        messages[job.id] = nil
                    } catch {
                        if !Task.isCancelled { messages[job.id] = (error as? PrinterIssue ?? .unknown).message }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    let message = (error as? PrinterIssue ?? .unknown).message
                    for job in jobs { messages[job.id] = message }
                }
            }
        }
    }
}

private struct AddPrinterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = "http://"
    @State private var key = ""
    @State private var kind = PrinterDestination.Kind.moonraker
    @State private var checking = false
    @State private var errorMessage: String?
    @State private var task: Task<Void, Never>?
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(printText("打印服务", "Service"), selection: $kind) {
                        ForEach(PrinterDestination.Kind.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    TextField(printText("设备名称", "Printer name"), text: $name)
                    TextField("http://printer.local", text: $address).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField(printText("API 密钥（按需）", "API key if required"), text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } footer: {
                    Text(printText("仅连接受信任的局域网服务。HTTP 会明文传输密钥和文件，建议使用 HTTPS。", "Connect only to trusted LAN services. HTTP sends keys and files in plain text. Prefer HTTPS."))
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
                Button {
                    checking = true
                    errorMessage = nil
                    let destination = PrinterDestination(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines), kind: kind,
                        address: address.trimmingCharacters(in: .whitespacesAndNewlines), needsKey: !key.isEmpty)
                    task = Task {
                        defer { checking = false }
                        do {
                            try await PrinterTransport(printer: destination, key: key).check()
                            try Task.checkCancellation()
                            try PrintDeliveryStore.shared.add(destination, key: key)
                            key = ""
                            dismiss()
                        } catch { errorMessage = (error as? PrinterIssue ?? .unknown).message }
                    }
                } label: {
                    if checking { ProgressView() }
                    else { Label(printText("测试连接并保存", "Test and save"), systemImage: "network") }
                }.accessibilityIdentifier("printing.delivery.test").disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 80)
            }
            .disabled(checking)
            .navigationTitle(printText("添加打印服务", "Add print service"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(printText("取消", "Cancel")) { task?.cancel(); dismiss() }
                }
            }
        }
        .onDisappear { task?.cancel() }
    }
}

struct PrintDeliverySection: View {
    let session: PrintProjectSession
    @Environment(\.scenePhase) private var scenePhase
    @State private var adding = false
    @State private var pending: PrinterReceipt?
    @State private var removing: PrinterDestination?
    @State private var issue: String?
    @State private var reusing = false
    private let store = PrintDeliveryStore.shared

    private var plates: [PrintPlateDocument] { session.plates }
    private var selectedPlate: PrintPlateDocument? {
        let selectedID = session.document.plateID
        return plates.first(where: { $0.id == selectedID })
    }
    private var sendPresented: Binding<Bool> {
        Binding(get: { pending != nil }, set: { shown in if !shown && !reusing { pending = nil } })
    }
    private var removePresented: Binding<Bool> {
        Binding(get: { removing != nil }, set: { shown in if !shown { removing = nil } })
    }

    private func plateName(_ id: UUID, fallback: String) -> String {
        plates.first(where: { $0.id == id })?.name ?? fallback
    }
    private func printerName(_ id: UUID) -> String {
        store.printers.first(where: { $0.id == id })?.name ?? ""
    }
    private func canSend(_ target: PrinterDestination) -> Bool {
        session.resultIsCurrent && !session.isBusy && !session.isEditing &&
        session.preset == .genericMarlinPLA && !store.inUse(target.id)
    }
    private func hasReusableSource(for target: PrinterDestination) -> Bool {
        guard session.resultIsCurrent, let url = session.result, url.pathExtension == "gcode" else { return false }
        return store.hasReuseSource(project: session.id, printer: target.id,
                                    excludingPlate: session.document.plateID,
                                    digest: url.deletingPathExtension().lastPathComponent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            headerRow
            if store.unavailable {
                Text(PrinterIssue.storage.message)
            } else if store.printers.isEmpty {
                Button { adding = true } label: {
                    Label(printText("连接 Moonraker 或 OctoPrint", "Connect Moonraker or OctoPrint"), systemImage: "plus.circle")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("printing.delivery.add")
            }
            Text(sendFooter)
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(store.printers) { target in
                printerRow(target)
            }
            if let issue { Text(issue).foregroundStyle(.red) }
            ForEach(store.history(session.id)) { job in
                receipt(job)
            }
        }
        .sheet(isPresented: $adding) { AddPrinterSheet() }
        .confirmationDialog(printText("发送至打印服务？", "Send to print service?"),
                            isPresented: sendPresented, titleVisibility: .visible, presenting: pending) { job in
            sendDialogActions(job)
        } message: { job in
            Text(confirmationSummary(job))
        }
        .alert(printText("移除服务和本机发送记录？", "Remove service and local transfer history?"),
               isPresented: removePresented, presenting: removing) { target in
            Button(printText("移除", "Remove"), role: .destructive) {
                do { try store.remove(target) } catch { issue = PrinterIssue.storage.message }
            }
            Button(printText("取消", "Cancel"), role: .cancel) {}
        } message: { _ in
            Text(printText("设备端文件和任务不受影响。", "Files and jobs on the printer are unchanged."))
        }
        .task(id: scenePhase == .active ? session.id : nil) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await store.refreshProject(session.id)
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
            }
        }
    }

    private var headerRow: some View {
        HStack {
            Label(printText("局域网打印", "LAN printing"), systemImage: "printer").font(.headline)
            Spacer()
            if !store.printers.isEmpty {
                Button { adding = true } label: {
                    Image(systemName: "plus").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(printText("添加打印服务", "Add print service"))
                .accessibilityIdentifier("printing.delivery.add").disabled(store.unavailable)
            }
        }
    }

    private var sendFooter: String {
        let name = selectedPlate?.name ?? printText("当前盘", "the current plate")
        return printText("发送 \(name) 的 FDM 文件，请在设备端核对并启动打印。",
                         "Sends the FDM file for \(name). Review and start it on the printer.")
    }

    private func printerRow(_ target: PrinterDestination) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(target.name).font(.headline)
            Text(target.kind.rawValue + " · " + target.address).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button {
                    do { pending = try prepare(target); issue = nil }
                    catch { issue = (error as? PrinterIssue ?? .stale).message }
                } label: { Label(printText("发送此盘", "Send plate"), systemImage: "paperplane") }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend(target))
                    .accessibilityIdentifier("printing.delivery.send.\(target.id.uuidString)")
                Spacer()
                Button(printText("移除", "Remove"), role: .destructive) { removing = target }
                    .disabled(store.inUse(target.id))
            }
            if hasReusableSource(for: target) {
                Label(printText("另一盘已有相同内容的远端文件，发送时可选择复用。",
                                "Another plate already sent identical bytes; you can reuse its remote file."),
                      systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 6)
    }

    @ViewBuilder private func sendDialogActions(_ job: PrinterReceipt) -> some View {
        let sources = Array(store.reuseSources(for: job).prefix(3))
        ForEach(sources) { source in
            let name = plateName(source.plate, fallback: printText("另一打印盘", "another plate"))
            Button(printText("复用 \(name) 的远端文件", "Reuse remote file from \(name)")) {
                performReuse(source, for: job)
            }.disabled(reusing).accessibilityIdentifier("printing.delivery.reuse")
        }
        Button(sendButtonTitle(hasReuse: !sources.isEmpty)) {
            do { try store.send(job, session: session); issue = nil; pending = nil }
            catch { issue = (error as? PrinterIssue ?? .credential).message }
        }.disabled(reusing).accessibilityIdentifier("printing.delivery.confirmSend")
        Button(printText("取消", "Cancel"), role: .cancel) { pending = nil }.disabled(reusing)
    }

    private func sendButtonTitle(hasReuse: Bool) -> String {
        hasReuse ? printText("上传此盘新文件", "Upload this plate as a new file") : printText("发送文件", "Send file")
    }

    private func confirmationSummary(_ job: PrinterReceipt) -> String {
        let target = store.printers.first(where: { $0.id == job.printer })
        let plate = plates.first(where: { $0.id == job.plate })
        let settings: PrintSettingsFile
        if let plate { settings = session.effectiveSettings(for: plate) } else { settings = session.draftSettings }
        var lines: [String] = []
        if let value = target?.name { lines.append(value) }
        if let value = target?.address { lines.append(value) }
        if let value = plate?.name { lines.append(value) }
        lines.append(settings.machine.name)
        lines.append(String(format: "%.3g mm", settings.layerHeight))
        lines.append(job.filename)
        lines.append(ByteCountFormatter.string(fromByteCount: Int64(job.byteCount), countStyle: .file))
        if !store.reuseSources(for: job).isEmpty {
            lines.append(printText("另一盘已发送完全相同的文件。复用不会重新上传、选择或启动打印；上传新文件则使用此盘独立的远端文件名。",
                                   "Another plate already sent identical bytes. Reusing skips upload, selection and start; uploading creates an independent remote file for this plate."))
        }
        if reusing { lines.append(printText("正在核对远端文件…", "Verifying remote file…")) }
        return lines.joined(separator: "\n")
    }

    private func prepare(_ target: PrinterDestination) throws -> PrinterReceipt {
        guard let url = session.result, session.resultIsCurrent, url.pathExtension == "gcode",
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw PrinterIssue.stale }
        return PrinterReceipt(id: UUID(), printer: target.id, project: session.id, plate: session.document.plateID,
            revision: session.document.revision, digest: url.deletingPathExtension().lastPathComponent,
            byteCount: size, created: Date(), phase: .sending)
    }

    private func performReuse(_ source: PrinterReceipt, for job: PrinterReceipt) {
        guard !reusing else { return }
        reusing = true
        Task {
            defer { reusing = false }
            do {
                try await store.reuse(source, for: job, session: session)
                issue = nil; pending = nil
            } catch {
                if !Task.isCancelled { issue = (error as? PrinterIssue ?? .stale).message; pending = nil }
            }
        }
    }

    private func receipt(_ job: PrinterReceipt) -> some View {
        let plate = plates.first(where: { $0.id == job.plate })
        let matchesCurrent = PrintDeliveryStore.isCurrent(job, in: session)
        let isSelected = job.plate == session.document.plateID
        return VStack(alignment: .leading, spacing: 5) {
            Divider()
            HStack {
                Text(printerName(job.printer)).font(.headline)
                Spacer()
                Button {
                    Task { await session.perform(.init(action: .selectPlate, plateID: job.plate)) }
                } label: {
                    Text(plate?.name ?? printText("已移除的打印盘", "Removed plate")).font(.caption).lineLimit(1)
                }
                .buttonStyle(.plain)
                .disabled(plate == nil || session.isBusy || session.isEditing || isSelected)
                .accessibilityHint(printText("切换到该打印盘", "Switch to this plate"))
            }
            if !matchesCurrent {
                Text(printText("来自较早的切片，不是该盘最新结果。", "From an earlier slice, not this plate’s latest result."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(printText("对应该盘当前切片", "Matches this plate’s current slice"))
                    .font(.caption).foregroundStyle(.green)
            }
            if job.reusedFrom != nil {
                Text(printText("显式复用另一盘的远端文件，未重复上传。", "Explicitly reuses another plate’s remote file; nothing was re-uploaded."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(job.filename).font(.caption.monospaced()).textSelection(.enabled)
            Text(job.created.formatted()).font(.caption).foregroundStyle(.secondary)
            if job.phase == .sending {
                ProgressView(value: store.progress[job.id] ?? 0)
                Button(printText("停止传输", "Stop transfer"), role: .cancel) { store.stop(job.id) }
            } else {
                Text(job.phase.label)
                if let fraction = job.fraction { ProgressView(value: fraction) }
                if let updated = job.lastUpdate { Text(updated.formatted()).font(.caption).foregroundStyle(.secondary) }
                if !job.phase.terminal {
                    Button(printText("刷新状态", "Refresh status"), systemImage: "arrow.clockwise") { Task { await store.refresh(job.id) } }
                        .disabled(store.refreshing.contains(job.id))
                }
            }
            if let message = store.messages[job.id] { Text(message).font(.footnote).foregroundStyle(.orange) }
        }
    }
}
#endif
