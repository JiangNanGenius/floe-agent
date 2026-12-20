// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeElectronicsCore

extension StudioDeliveryArea {
    var title: String {
        switch self {
        case .cad: "CAD"
        case .cam: "CAM"
        case .print: IDELanguageRunText.t("切片", "Slicing")
        case .pcb: "PCB"
        }
    }
}

struct StudioDeliveryPanel: View {
    let record: PersonalContentRecord
    let batchID: UUID?
    var ask: ((String) -> Void)?
    let canOpenAssistant: Bool
    @State private var showingAssistant = false
    @State private var stagedInput: ThreadComposerInput?
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var area: StudioDeliveryArea
    private struct Board: Identifiable, Sendable { let id: UUID; let name: String }
    @State private var boards: [Board] = []
    @State private var variants: [String] = []
    @State private var boardID: UUID?
    @State private var variant: String?
    @State private var scopeSelected = false
    @State private var review: StudioDeliveryReview?
    @State private var batches: [StudioDeliveryBatch] = []
    @State private var busy = false
    @State private var message: String?
    @State private var sync: StudioDelivery.Outcome?
    @State private var share: Share?
    @State private var edit: Edit?
    private struct Share: Identifiable { let id = UUID(); let file: URL }
    private struct Edit: Identifiable { let id = UUID(); var focus: StudioChangeFocus? }

    init(record: PersonalContentRecord, initialArea: StudioDeliveryArea? = nil, batchID: UUID? = nil,
         canOpenAssistant: Bool = true, ask: ((String) -> Void)? = nil) {
        self.record = record
        self.batchID = batchID
        self.ask = ask
        self.canOpenAssistant = canOpenAssistant
        let areas = StudioDeliveryArea.choices(record.kind)
        _area = State(initialValue: initialArea.flatMap { areas.contains($0) ? $0 : nil } ?? areas.first ?? .cad)
    }
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        NavigationStack {
            List {
                let areas = StudioDeliveryArea.choices(record.kind)
                if areas.count > 1 {
                    Picker(t("交付内容", "Deliverable"), selection: $area) {
                        ForEach(areas, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                }
                if area == .pcb && boards.count > 1 {
                    Picker(t("电路板", "Board"), selection: Binding(get: { boardID }, set: { id in
                        boardID = id
                        review = nil
                        run(.review)
                    })) {
                        if boardID == nil {
                            Text(t("请选择电路板", "Choose a board")).tag(nil as UUID?)
                        }
                        ForEach(boards) { Text($0.name).tag(Optional($0.id)) }
                    }
                }
                if area == .pcb && variants.count > 1 {
                    Picker(t("装配版本", "Assembly variant"), selection: Binding(get: { variant }, set: { value in
                        variant = value
                        review = nil
                        run(.review)
                    })) {
                        ForEach(variants, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                }
                Section {
                    if busy { ProgressView(t("正在处理", "Working")) }
                    if let message { Text(message).foregroundStyle(.orange) }
                    if let sync { Text(sync.title).font(.footnote) }
                    if let review {
                        if review.findings.isEmpty {
                            Label(t("未发现阻碍交付的问题", "No delivery issues found"), systemImage: "checkmark.circle")
                        }
                        ForEach(review.repairs.indices, id: \.self) { Text(review.repairs[$0]).font(.footnote) }
                        if review.automatic != nil {
                            Button(t("自动修复并复查", "Repair and recheck"), systemImage: "wand.and.stars") {
                                run(.repair)
                            }.accessibilityIdentifier("studio.delivery.repair")
                        }
                        if !review.blocked || review.automatic != nil {
                            Button(t("检查并生成交付包", "Check and package"), systemImage: "shippingbox") {
                                run(.deliver(draft: false))
                            }.accessibilityIdentifier("studio.delivery.export")
                        }
                        if review.blocked {
                            Button(t("导出可读取的草稿", "Export readable drafts"), systemImage: "doc.badge.clock") {
                                run(.deliver(draft: true))
                            }
                        }
                    }
                    Button(t("重新检查", "Check again"), systemImage: "arrow.clockwise") { run(.review) }
                } header: { Text(record.title).lineLimit(2) }
                if let review, !review.findings.isEmpty { issues(review) }
                ForEach(batches) { batch in
                    Section {
                        if batch.review.request != review?.request || batch.review.revision != review?.revision {
                            Text(t("这是先前生成的文件，使用前请核对版本。", "Earlier files. Check the version before use."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(batch.members) { member in
                            Button {
                                shareFile(batch, member)
                            } label: {
                                HStack {
                                    Label(member.kind == .archive ? t("完整 ZIP", "Complete ZIP") :
                                        member.kind == .report ? t("检查报告", "Check report") : member.name,
                                        systemImage: member.kind == .archive ? "doc.zipper" : "doc").lineLimit(2)
                                    Spacer()
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(member.bytes), countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Image(systemName: "square.and.arrow.up")
                                }
                            }.accessibilityIdentifier("studio.delivery." + member.kind.rawValue)
                        }
                    } header: {
                        Text((batch.draft ? t("草稿 · 请勿用于生产", "Draft · Not for production") : t("交付文件", "Delivery"))
                            + " · " + batch.date.formatted(date: .abbreviated, time: .standard))
                    }
                }
            }
            .disabled(busy)
            .navigationTitle(t("检查与交付", "Review & deliver"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(t("完成", "Done")) { dismiss() }.disabled(busy) }
            .task(id: area) {
                review = nil
                batches = []
                await execute(.review)
            }
            .sheet(item: $share) { StudioProjectShare(url: $0.file) }
            .fullScreenCover(isPresented: $showingAssistant, onDismiss: {
                stagedInput = nil
                run(.review)
            }) {
                StudioAssistantView(record: record, composerInput: stagedInput, onInputConsumed: { id in
                    if stagedInput?.id == id { stagedInput = nil }
                }, onClose: { showingAssistant = false })
            }
            .fullScreenCover(item: $edit, onDismiss: { run(.review) }) { item in
                PersonalContentEditor(record: record, changeFocus: item.focus).interactiveDismissDisabled()
            }
        }.interactiveDismissDisabled(busy)
    }

    private func issues(_ review: StudioDeliveryReview) -> some View {
        Section {
            ForEach(review.findings.indices, id: \.self) { index in
                let issue = review.findings[index]
                let title = t(issue.zh, issue.en)
                VStack(alignment: .leading, spacing: 6) {
                    Label(title, systemImage: issue.severity == .blocker ? "exclamationmark.octagon" : "exclamationmark.triangle")
                        .foregroundStyle(issue.severity == .blocker ? Color.red : Color.orange)
                    HStack {
                        Button(t("打开工程", "Open project")) { edit = Edit(focus: focus(issue)) }
                        if ask != nil || canOpenAssistant {
                            Button(t("交给助手", "Ask assistant")) {
                                let board = boards.first(where: { $0.id == boardID })?.name
                                let scope = [board, variant].compactMap { $0 }.joined(separator: " · ")
                                let prompt = t("请重新检查当前工程的 \(area.title) 问题，自动处理可恢复项并复查。修改几何、替换元件或覆盖文件前先问我。",
                                               "Review the current \(area.title) project, apply safe repairs and check again. Ask before changing geometry, replacing parts or overwriting files.")
                                    + "\n" + [scope, title].filter { !$0.isEmpty }.joined(separator: " · ")
                                if let ask {
                                    ask(prompt)
                                    dismiss()
                                } else {
                                    stagedInput = ThreadComposerInput(text: prompt, attachments: [], sendImmediately: false)
                                    showingAssistant = true
                                }
                            }.accessibilityIdentifier("studio.delivery.ask")
                        }
                    }.buttonStyle(.borderless).font(.subheadline)
                }
            }
        } header: { Text(review.blocked ? t("请先处理以下问题", "Resolve before delivery") : t("提醒", "Warnings")) }
    }

    private func focus(_ issue: StudioDeliveryFinding) -> StudioChangeFocus? {
        guard let id = issue.objectID, area == .cad || area == .pcb else { return nil }
        let surface: StudioChangeFocus.SurfaceKind = area == .pcb ? .electronics : (record.kind == .cad2D ? .cad2D : .cad3D)
        return .init(projectID: record.id, surface: surface, changedCount: 1,
                     targets: [.init(id: id, role: area == .pcb ? .component : .cadBody, change: .changed)])
    }

    private func shareFile(_ batch: StudioDeliveryBatch, _ member: StudioDeliveryBatch.Member) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { share = Share(file: try await personalPreviewOffMain { try batch.verified(member) }) }
            catch { message = t("文件有变化，请重新生成。", "This file changed. Generate it again.") }
        }
    }

    private func run(_ action: StudioDeliveryCenter.Action) {
        Task { await execute(action) }
    }
    private func execute(_ action: StudioDeliveryCenter.Action) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        do {
            let id = record.id, selected = area
            let saved = try await personalPreviewOffMain { try StudioDeliveryBatch.history(id, area: selected) }
            let pinned = saved.first(where: { $0.id == batchID })
            batches = pinned.map { [$0] + saved.filter { $0.id != batchID } } ?? saved
            if batchID != nil && pinned == nil && review == nil {
                message = t("找不到原交付包，可按当前工程重新生成。", "The original package is unavailable. Generate a new one from this project.")
            }
            let value = try await PersonalContentService.shared.library().resolve(id)
            var request = StudioDeliveryRequest(projectID: id, area: selected)
            if selected == .pcb {
                let snapshot = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: id, directory: value.url) }
                boards = snapshot.project.boards.map { Board(id: $0.id, name: $0.name) }
                variants = snapshot.project.variants
                if !scopeSelected {
                    boardID = pinned?.review.request.boardID
                    variant = pinned?.review.request.variant
                    scopeSelected = true
                }
                if let current = boardID, !boards.contains(where: { $0.id == current }) {
                    boardID = nil
                    throw PersonalContentError.changedDocument
                }
                if let current = variant, !variants.contains(current) {
                    variant = nil
                    throw PersonalContentError.changedDocument
                }
                if boards.count > 1 && boardID == nil {
                    review = nil
                    message = t("请选择要检查和导出的电路板。", "Choose a board to review and export.")
                    return
                }
                if variants.count > 1 && variant == nil { variant = variants.contains("Default") ? "Default" : variants.first }
                request.boardID = boardID
                request.variant = variant
            }
            let result = try await StudioDeliveryCenter.shared.perform(action, request: request, expected: review?.revision,
                record: value.record, directory: value.url) {
                    let current = try await PersonalContentService.shared.library().resolve(id)
                    guard current.url == value.url, current.record.title == value.record.title else { throw PersonalContentError.changedDocument }
                }
            review = result.review
            if !result.review.repairs.isEmpty {
                environment.studioCoordinator.changed(id)
                sync = await environment.studioDelivery.flush(id)
            }
            if let batch = result.batch {
                batches.removeAll { $0.id == batch.id }
                batches.insert(batch, at: 0)
            } else if case .deliver = action {
                message = t("未生成交付包，请查看检查结果。", "No package created. Review the issues below.")
            }
        } catch {
            review = nil
            message = error.localizedDescription
        }
    }
}
#endif
