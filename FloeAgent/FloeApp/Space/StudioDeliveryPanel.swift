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

/// A presentation-only projection. Never use its first match as the review,
/// comparison base, or input to the next export.
nonisolated struct StudioDeliveryHistoryFilter: Equatable {
    enum Kind: Hashable { case all, kept, formal, drafts }
    var kind: Kind = .all
    var query = ""
    var boardID: UUID?
    var variant: String?
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var active: Bool { kind != .all || boardID != nil || variant != nil || !term.isEmpty }

    func matching(_ batches: [StudioDeliveryBatch], history: StudioPCBHistory? = nil) -> [StudioDeliveryBatch] {
        guard active || history != nil else { return batches }
        let search = term
        return batches.filter { batch in
            if let history, !history.contains(batch) { return false }
            switch kind {
            case .kept: guard batch.pinned else { return false }
            case .formal: guard !batch.draft else { return false }
            case .drafts: guard batch.draft else { return false }
            case .all: break
            }
            let board = history?.board(for: batch)
            if let boardID, board?.id != boardID { return false }
            if let variant, board?.variant != variant { return false }
            return search.isEmpty || board?.name?.localizedStandardContains(search) == true ||
                history?.choice(for: board)?.name.localizedStandardContains(search) == true ||
                board?.variant?.localizedStandardContains(search) == true ||
                batch.note?.localizedStandardContains(search) == true ||
                batch.members.contains { $0.name.localizedStandardContains(search) }
        }
    }
}

/// A single-board export can have a nil board in the request. Only its
/// verified manifest can supply the implicit board and variant from that time.
nonisolated struct StudioHistoryBoard: Equatable, Sendable {
    let id: UUID?
    let name: String?
    let variant: String?

    static func resolve(_ batch: StudioDeliveryBatch, available: [UUID: String]) -> Self? {
        let request = batch.review.request
        guard request.area == .pcb else { return nil }
        let names = ["PCBProduction.json", "Draft-Manifest.json"]
        let entries = batch.members.filter { $0.kind == .file && names.contains($0.name) }
        if entries.isEmpty {
            return Self(id: request.boardID, name: request.boardID.flatMap { available[$0] }, variant: request.variant)
        }
        guard entries.count == 1, let file = entries.first,
              file.name == (batch.draft ? names[1] : names[0]),
              file.bytes <= 1_048_576, let url = try? batch.verified(file),
              let source = try? PersonalPreviewFile(root: url.deletingLastPathComponent(), url: url, maximumBytes: 1_048_576),
              let data = try? source.data(expectedSHA256: file.sha256),
              let saved = try? JSONDecoder().decode(StudioPCBDelivery.Manifest.self, from: data),
              saved.format == "org.floe.electronics.delivery", saved.version == 1,
              saved.projectID == request.projectID, saved.draft == batch.draft,
              request.boardID == nil || request.boardID == saved.boardID,
              request.variant == nil || request.variant == saved.variant else { return nil }
        let name = saved.boardID.flatMap { saved.boardName ?? available[$0] }
        return Self(id: saved.boardID, name: name, variant: saved.variant)
    }
}

/// Built from this project's validated history, never from the active export selection.
/// A historical board keeps its UUID even if it is renamed or removed from the design.
nonisolated struct StudioPCBHistory: Sendable {
    struct Source: Equatable, Sendable {
        let projectID: UUID
        let batches: [StudioDeliveryBatch]
        let available: [UUID: String]
        let generation: UUID
    }

    struct Choice: Identifiable, Sendable {
        let id: UUID
        let name: String
        let historical: Bool
        let ordinal: Int?
    }

    let source: Source
    let boards: [Choice]
    let variants: [String]
    private let receiptIDs: Set<UUID>
    private let entries: [UUID: StudioHistoryBoard]
    private let choices: [UUID: Choice]

    init(_ source: Source) throws {
        self.source = source
        var receiptIDs = Set<UUID>()
        var entries = [UUID: StudioHistoryBoard]()
        var names = [UUID: (date: Date, name: String)]()
        var variants = Set<String>()
        for batch in source.batches {
            try Task.checkCancellation()
            guard batch.review.request.area == .pcb,
                  (try? batch.validateReceipt(project: source.projectID, id: batch.id)) != nil else { continue }
            receiptIDs.insert(batch.id)
            guard let board = StudioHistoryBoard.resolve(batch, available: source.available) else { continue }
            entries[batch.id] = board
            if let variant = board.variant, !variant.isEmpty { variants.insert(variant) }
            guard let id = board.id else { continue }
            let name = (source.available[id] ?? board.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let prior = names[id], !prior.name.isEmpty && (name.isEmpty || prior.date >= batch.date) { continue }
            names[id] = (batch.date, name)
        }
        self.receiptIDs = receiptIDs
        self.entries = entries
        self.variants = variants.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        // Stable numbers disambiguate identical menu labels. Only the UUID is used to filter.
        let groups = Dictionary(grouping: names.keys) { names[$0]?.name ?? "" }
        var list = [Choice]()
        for name in groups.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let ids = (groups[name] ?? []).sorted { $0.uuidString < $1.uuidString }
            for (offset, id) in ids.enumerated() {
                list.append(Choice(id: id, name: name, historical: source.available[id] == nil,
                                   ordinal: ids.count > 1 ? offset + 1 : nil))
            }
        }
        boards = list
        choices = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }

    func contains(_ batch: StudioDeliveryBatch) -> Bool {
        batch.review.request.projectID == source.projectID && batch.review.request.area == .pcb && receiptIDs.contains(batch.id)
    }

    func board(for batch: StudioDeliveryBatch) -> StudioHistoryBoard? {
        contains(batch) ? entries[batch.id] : nil
    }

    func choice(for board: StudioHistoryBoard?) -> Choice? { board?.id.flatMap { choices[$0] } }
}

private extension StudioPCBHistory.Choice {
    var title: String {
        let label = name.isEmpty ? IDELanguageRunText.t("未命名电路板", "Unnamed board") : name
        return label + (ordinal.map { " · \($0)" } ?? "")
            + (historical ? IDELanguageRunText.t("（仅历史）", " (History only)") : "")
    }
}

private struct StudioHistoryBoardLabel: View {
    let saved: StudioHistoryBoard?
    let choice: StudioPCBHistory.Choice?

    var body: some View {
        let name = saved?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let variant = saved?.variant?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let board = choice.map { IDELanguageRunText.t("电路板：", "Board: ") + $0.title }
            ?? IDELanguageRunText.t("电路板未确认", "Board unconfirmed")
        let prior = !name.isEmpty && name != choice?.name
            ? IDELanguageRunText.t(" · 出图时：", " · At export: ") + name : ""
        let suffix = variant.isEmpty ? "" : IDELanguageRunText.t(" · 装配版本：", " · Variant: ") + variant
        Text(verbatim: board + prior + suffix)
            .font(.footnote).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("studio.delivery.boardScope")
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
    private var boardNames: [UUID: String] {
        Dictionary(grouping: boards, by: \.id).compactMapValues { $0.count == 1 ? $0.first?.name : nil }
    }
    @State private var variants: [String] = []
    @State private var boardID: UUID?
    @State private var variant: String?
    @State private var scopeSelected = false
    @State private var review: StudioDeliveryReview?
    @State private var historyFilter = StudioDeliveryHistoryFilter()
    @State private var filterExpanded = false
    @State private var pcbHistory: StudioPCBHistory?
    @State private var historyGeneration = UUID()
    @State private var batches: [StudioDeliveryBatch] = []
    @State private var busy = false
    @State private var message: String?
    @State private var sync: StudioDelivery.Outcome?
    @State private var share: Share?
    @State private var edit: Edit?
    @State private var keepTarget: KeepTarget?
    @State private var compareBase: StudioDeliveryBatch?
    @State private var comparison: ComparisonRoute?
    @State private var restoreTarget: StudioDeliveryBatch?
    @State private var restored: PersonalContentRecord?
    @State private var copyLineage: StudioCopyLineage?
    @State private var copyPrompt: CopyPrompt?
    @State private var showingMerge = false
    @State private var openedCopy: PersonalContentRecord?
    private struct Share: Identifiable { let id = UUID(); let file: URL }
    private struct Edit: Identifiable { let id = UUID(); var focus: StudioChangeFocus? }
    private struct KeepTarget: Identifiable { let id = UUID(); var note = "" }
    private struct CopyPrompt: Identifiable {
        let id = UUID()
        let batch: StudioDeliveryBatch?
        var title: String
    }
    fileprivate struct ComparisonRoute: Identifiable {
        let id = UUID()
        let base: StudioDeliveryBatch
        let target: StudioDeliveryBatch
        let report: StudioDeliveryComparison
    }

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
        let source = area == .pcb && !batches.isEmpty
            ? StudioPCBHistory.Source(projectID: record.id, batches: batches, available: boardNames, generation: historyGeneration) : nil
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
                    if let message {
                        Text(message).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let sync {
                        Text(sync.title).font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let review {
                        if review.findings.isEmpty {
                            Label(t("未发现阻碍交付的问题", "No delivery issues found"), systemImage: "checkmark.circle")
                        }
                        ForEach(review.repairs.indices, id: \.self) {
                            Text(review.repairs[$0]).font(.footnote)
                                .fixedSize(horizontal: false, vertical: true)
                        }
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
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) {
                            keepButton
                            recheckButton
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            keepButton
                            recheckButton
                        }
                    }
                    .buttonStyle(.borderless)
                    if StudioProjectCopyService.supportedKinds.contains(record.kind) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 16) { copyButtons }
                            VStack(alignment: .leading, spacing: 10) { copyButtons }
                        }
                        .buttonStyle(.borderless)
                    }
                } header: {
                    Text(record.title).lineLimit(2)
                }
                if let compareBase {
                    Section {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "rectangle.on.rectangle")
                            Text(t("对比基准：", "Comparing from: ") + compareBase.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.footnote).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button(t("取消", "Cancel")) { self.compareBase = nil }
                                .font(.footnote).fixedSize()
                        }
                    }
                }
                if let review, !review.findings.isEmpty { issues(review) }
                deliveryHistory(pcbHistory?.source == source ? pcbHistory : nil)
            }
            .task(id: source) {
                guard let source else { pcbHistory = nil; return }
                let index = try? await personalPreviewOffMain { try StudioPCBHistory(source) }
                guard !Task.isCancelled else { return }
                pcbHistory = index
            }
            .disabled(busy)
            .navigationTitle(t("检查与交付", "Review & deliver"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(t("完成", "Done")) { dismiss() }.disabled(busy) }
            .task(id: area) {
                review = nil
                historyFilter = .init()
                filterExpanded = false
                batches = []
                compareBase = nil
                await execute(.review)
            }
            .sheet(item: $share) { StudioProjectShare(url: $0.file) }
            .sheet(item: $comparison) { route in
                StudioDeliveryComparisonSheet(route: route)
            }
            .alert(t("保留当前版本", "Keep Current Version"), isPresented: Binding(
                get: { keepTarget != nil }, set: { if !$0 { keepTarget = nil } }
            )) {
                TextField(t("备注（可选）", "Note (optional)"), text: Binding(
                    get: { keepTarget?.note ?? "" },
                    set: { keepTarget?.note = String($0.prefix(StudioDeliveryBatch.maximumNoteCharacters)) }
                ))
                Button(t("取消", "Cancel"), role: .cancel) { keepTarget = nil }
                Button(t("保留", "Keep")) {
                    let note = keepTarget?.note
                    keepTarget = nil
                    keepCurrentVersion(note: note)
                }.accessibilityIdentifier("studio.delivery.keep.confirm")
            } message: {
                Text(t("保存当前工程快照与检查结果，不修改原件。", "Saves a project snapshot and review without changing the original."))
            }
            .confirmationDialog(t("恢复为独立工程？", "Restore as an independent project?"),
                                isPresented: Binding(get: { restoreTarget != nil }, set: { if !$0 { restoreTarget = nil } }),
                                titleVisibility: .visible) {
                Button(t("恢复副本", "Restore Copy")) {
                    if let target = restoreTarget { restore(target) }
                    restoreTarget = nil
                }.accessibilityIdentifier("studio.delivery.restore.confirm")
                Button(t("取消", "Cancel"), role: .cancel) { restoreTarget = nil }
            } message: {
                Text(t("校验快照后另存为新工程，原工程不会被覆盖。", "Verifies the snapshot and saves a new project. The original is never overwritten."))
            }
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
            .fullScreenCover(item: $restored, onDismiss: { run(.review) }) { item in
                PersonalContentEditor(record: item).interactiveDismissDisabled()
            }
            .alert(t("创建独立副本", "Create Independent Copy"),
                   isPresented: Binding(get: { copyPrompt != nil }, set: { if !$0 { copyPrompt = nil } })) {
                TextField(t("副本名称", "Copy name"), text: Binding(
                    get: { copyPrompt?.title ?? "" },
                    set: { copyPrompt?.title = String($0.prefix(StudioCopyLineage.maximumTitleCharacters)) }
                ))
                Button(t("取消", "Cancel"), role: .cancel) { copyPrompt = nil }
                Button(t("创建", "Create")) {
                    if let prompt = copyPrompt {
                        copyPrompt = nil
                        createIndependentCopy(title: prompt.title, batch: prompt.batch)
                    }
                }.accessibilityIdentifier("studio.delivery.copy.confirm")
            } message: {
                Text(copyPrompt?.batch == nil
                     ? t("以当前已保存内容创建独立副本，原工程不会被修改。", "Creates an independent copy from the saved content. The original is never changed.")
                     : t("从已校验的历史快照创建独立副本，原工程不会被修改。", "Creates an independent copy from the verified snapshot. The original is never changed."))
            }
            .sheet(isPresented: $showingMerge) {
                StudioCopyMergeSheet(record: record, area: area, currentRevision: review?.revision) { merged in
                    showingMerge = false
                    openedCopy = merged
                }
            }
            .fullScreenCover(item: $openedCopy, onDismiss: { run(.review) }) { item in
                PersonalContentEditor(record: item).interactiveDismissDisabled()
            }
        }.interactiveDismissDisabled(busy)
    }

    @ViewBuilder private var copyButtons: some View {
        Button(t("创建副本", "Create Copy"), systemImage: "square.on.square") {
            copyPrompt = CopyPrompt(batch: nil, title: StudioCopyLineage.suggestedTitle(
                basedOn: record.title, suffix: String(UUID().uuidString.prefix(4))))
        }.accessibilityIdentifier("studio.delivery.copy")
        if copyLineage != nil, area != .cad {
            Button(t("同步并重新生成", "Sync & regenerate"), systemImage: "arrow.triangle.2.circlepath") {
                synchronizeCurrentCopy()
            }.accessibilityIdentifier("studio.delivery.copy.sync")
        }
        if record.kind == .cad3D {
            Button(t("合并并行副本", "Merge Copies"), systemImage: "arrow.triangle.merge") {
                showingMerge = true
            }.accessibilityIdentifier("studio.delivery.merge")
        }
    }

    private var keepButton: some View {
        Button(t("保留当前版本", "Keep Version"), systemImage: "bookmark") {
            keepTarget = KeepTarget()
        }.accessibilityIdentifier("studio.delivery.keep")
    }

    private var recheckButton: some View {
        Button(t("重新检查", "Check again"), systemImage: "arrow.clockwise") { run(.review) }
    }

    @ViewBuilder private func boardFilters(_ history: StudioPCBHistory) -> some View {
        if !history.boards.isEmpty || historyFilter.boardID != nil {
            Picker(t("电路板", "Board"), selection: $historyFilter.boardID) {
                Text(t("全部电路板", "All boards")).tag(nil as UUID?)
                if let id = historyFilter.boardID, !history.boards.contains(where: { $0.id == id }) {
                    Text(t("原电路板不可用", "Board unavailable")).tag(Optional(id))
                }
                ForEach(history.boards) { choice in Text(verbatim: choice.title).tag(Optional(choice.id)) }
            }.pickerStyle(.menu).accessibilityIdentifier("studio.delivery.filter.board")
        }
        if history.variants.count > 1 || historyFilter.variant != nil {
            Picker(t("装配版本", "Assembly variant"), selection: $historyFilter.variant) {
                Text(t("全部装配版本", "All variants")).tag(nil as String?)
                if let variant = historyFilter.variant, !history.variants.contains(variant) {
                    Text(verbatim: variant).tag(Optional(variant))
                }
                ForEach(history.variants, id: \.self) { Text(verbatim: $0).tag(Optional($0)) }
            }.pickerStyle(.menu).accessibilityIdentifier("studio.delivery.filter.variant")
        }
    }

    @ViewBuilder private func deliveryHistory(_ history: StudioPCBHistory?) -> some View {
        if !batches.isEmpty {
            let loading = area == .pcb && history == nil
            let results = historyFilter.matching(batches, history: history)
            Section {
                if batches.count > 1 || historyFilter.active {
                    DisclosureGroup(isExpanded: $filterExpanded) {
                        Picker(t("类型", "Type"), selection: $historyFilter.kind) {
                            Text(t("全部", "All")).tag(StudioDeliveryHistoryFilter.Kind.all)
                            Text(t("已保留", "Kept")).tag(StudioDeliveryHistoryFilter.Kind.kept)
                            Text(t("正式交付", "Formal deliveries")).tag(StudioDeliveryHistoryFilter.Kind.formal)
                            Text(t("草稿", "Drafts")).tag(StudioDeliveryHistoryFilter.Kind.drafts)
                        }.pickerStyle(.menu).accessibilityIdentifier("studio.delivery.filter.kind")
                        if let history { boardFilters(history) }
                        TextField(area == .pcb ? t("板名、装配版本、备注或文件名", "Board, variant, note or file")
                                              : t("备注或文件名", "Note or filename"), text: $historyFilter.query)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("studio.delivery.filter.query")
                    } label: {
                        Label(t("筛选", "Filter") + " · " + String(results.count), systemImage: "line.3.horizontal.decrease.circle")
                    }.accessibilityIdentifier("studio.delivery.filter")
                    if historyFilter.active {
                        Button(t("清除筛选", "Clear filters")) { historyFilter = .init() }
                            .accessibilityIdentifier("studio.delivery.filter.clear")
                    }
                    if loading {
                        ProgressView(t("正在读取电路板历史", "Loading board history"))
                    } else if results.isEmpty {
                        Text(t("没有匹配的历史版本", "No matching versions")).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(t("历史版本与交付文件", "Versions & deliverables"))
            }
            ForEach(results) { batch in batchSection(batch, history: history) }
        }
    }

    @ViewBuilder private func batchSection(_ batch: StudioDeliveryBatch, history: StudioPCBHistory?) -> some View {
        Section {
            if let history {
                let board = history.board(for: batch)
                StudioHistoryBoardLabel(saved: board, choice: history.choice(for: board))
            }
            if batch.review.request != review?.request || batch.review.revision != review?.revision {
                Text(t("这是先前生成的文件，使用前请核对版本。", "Earlier files. Check the version before use."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = batch.note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            snapshotStatus(batch)
            ForEach(batch.members) { member in
                Button {
                    shareFile(batch, member)
                } label: {
                    memberLabel(member)
                }.accessibilityIdentifier("studio.delivery." + member.kind.rawValue)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { batchActions(batch) }
                VStack(alignment: .leading, spacing: 8) { batchActions(batch) }
            }.font(.subheadline)
        } header: {
            Text((batch.draft ? t("草稿 · 请勿用于生产", "Draft · Not for production") : t("交付文件", "Delivery"))
                + (batch.pinned ? " · " + t("已保留", "Kept") : "")
                + " · " + batch.date.formatted(date: .abbreviated, time: .standard))
        }
    }

    @ViewBuilder private func snapshotStatus(_ batch: StudioDeliveryBatch) -> some View {
        if let snapshot = batch.snapshot {
            Label(snapshot.includesUnsaved
                  ? t("含可恢复的工程快照", "Includes a restorable project snapshot")
                  : t("快照对应上次保存内容（不含未保存修改）", "Snapshot reflects last saved content (unsaved edits excluded)"),
                  systemImage: "clock.arrow.circlepath")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if batch.snapshotIssue == "expired" {
            Text(t("旧快照已清理，交付文件仍可使用。", "The older snapshot expired. Delivery files are still available."))
                .font(.caption).foregroundStyle(.secondary)
        } else if batch.snapshotIssue == "unsavedChanges" {
            Text(t("请先保存工程再保留快照。", "Save the project before keeping a snapshot."))
                .font(.caption).foregroundStyle(.secondary)
        } else if batch.snapshotIssue == "overLimit" {
            Text(t("工程超过快照大小上限，已保留交付文件，未附加可恢复快照。",
                   "The project exceeds the snapshot limit. Deliverables were kept without a restorable snapshot."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(t("此早期交付包未包含工程快照，仍可查看报告与文件。", "This earlier package has no project snapshot; its report and files remain available."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func memberLabel(_ member: StudioDeliveryBatch.Member) -> some View {
        let title = member.kind == .archive ? t("完整 ZIP", "Complete ZIP") :
            member.kind == .report ? t("检查报告", "Check report") : member.name
        let icon = member.kind == .archive ? "doc.zipper" : "doc"
        let size = ByteCountFormatter.string(fromByteCount: Int64(member.bytes), countStyle: .file)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Label(title, systemImage: icon).lineLimit(1)
                Spacer(minLength: 4)
                Text(size).font(.caption).foregroundStyle(.secondary).fixedSize()
                Image(systemName: "square.and.arrow.up").foregroundStyle(.secondary).fixedSize()
            }
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Label(title, systemImage: icon).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    Text(size).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "square.and.arrow.up").foregroundStyle(.secondary).fixedSize()
            }
        }
    }

    @ViewBuilder private func batchActions(_ batch: StudioDeliveryBatch) -> some View {
        Button(batch.pinned ? t("取消保留", "Unpin") : t("保留", "Keep"),
               systemImage: batch.pinned ? "bookmark.fill" : "bookmark") {
            togglePin(batch)
        }.buttonStyle(.borderless).accessibilityIdentifier("studio.delivery.pin")
        if batch.snapshot != nil {
            Button(t("恢复副本", "Restore Copy"), systemImage: "arrow.uturn.backward.square") {
                restoreTarget = batch
            }.buttonStyle(.borderless).accessibilityIdentifier("studio.delivery.restore")
            Button(t("建副本", "Create Copy"), systemImage: "square.on.square") {
                copyPrompt = CopyPrompt(batch: batch, title: StudioCopyLineage.suggestedTitle(
                    basedOn: record.title, suffix: String(batch.review.revision.prefix(6))))
            }.buttonStyle(.borderless).accessibilityIdentifier("studio.delivery.copyFromSnapshot")
        }
        if batches.count > 1 {
            Button(compareBase?.id == batch.id ? t("已选基准", "Base Selected") :
                   compareBase == nil ? t("对比", "Compare") : t("与此对比", "Compare with This"),
                   systemImage: "rectangle.on.rectangle") {
                selectForComparison(batch)
            }.buttonStyle(.borderless).disabled(compareBase?.id == batch.id)
                .accessibilityIdentifier("studio.delivery.compare")
        }
    }

    private func issues(_ review: StudioDeliveryReview) -> some View {
        Section {
            ForEach(review.findings.indices, id: \.self) { index in
                let issue = review.findings[index]
                let title = t(issue.zh, issue.en)
                VStack(alignment: .leading, spacing: 6) {
                    Label(title, systemImage: issue.severity == .blocker ? "exclamationmark.octagon" : "exclamationmark.triangle")
                        .foregroundStyle(issue.severity == .blocker ? Color.red : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) { issueActions(issue, review: review, title: title) }
                        VStack(alignment: .leading, spacing: 8) { issueActions(issue, review: review, title: title) }
                    }.buttonStyle(.borderless).font(.subheadline)
                }
            }
        } header: { Text(review.blocked ? t("请先处理以下问题", "Resolve before delivery") : t("提醒", "Warnings")) }
    }

    @ViewBuilder private func issueActions(_ issue: StudioDeliveryFinding, review: StudioDeliveryReview, title: String) -> some View {
        Button(t("打开工程", "Open project")) {
            edit = Edit(focus: StudioChangeFocus.delivery(issue: issue, review: review))
        }.accessibilityIdentifier("studio.delivery.open")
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

    private func selectForComparison(_ batch: StudioDeliveryBatch) {
        guard let base = compareBase else {
            compareBase = batch
            message = t("已选择对比基准，请点选另一个版本的“与此对比”。", "Base selected. Tap Compare with This on another version.")
            return
        }
        guard base.id != batch.id else { return }
        compareBase = nil
        message = nil
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let report = try await StudioDeliveryCenter.shared.compare(base, batch)
                comparison = ComparisonRoute(base: base, target: batch, report: report)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func togglePin(_ batch: StudioDeliveryBatch) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let updated = try await StudioDeliveryCenter.shared.setPinned(batch, pinned: !batch.pinned)
                if let index = batches.firstIndex(where: { $0.id == updated.id }) { batches[index] = updated }
                message = updated.pinned ? t("已保留此版本，不会随缓存清理。", "Version kept. It won't be evicted with cached drafts.")
                                         : nil
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func keepCurrentVersion(note: String?) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let (request, value) = try await resolveRequest()
                let id = record.id
                let batch = try await StudioDeliveryCenter.shared.keepVersion(
                    request: request, note: note, record: value.record, directory: value.url) {
                        let current = try await PersonalContentService.shared.library().resolve(id)
                        guard current.url == value.url, current.record.title == value.record.title else {
                            throw PersonalContentError.changedDocument
                        }
                    }
                batches.removeAll { $0.id == batch.id }
                historyFilter = .init()
                batches.insert(batch, at: 0)
                message = t("已保留当前版本快照。", "Current version snapshot kept.")
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func restore(_ batch: StudioDeliveryBatch) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let id = record.id
                let copy = try await StudioDeliveryCenter.shared.restoreSnapshot(batch) {
                    let current = try await PersonalContentService.shared.library().resolve(id)
                    guard current.record.kind == record.kind else { throw PersonalContentError.changedDocument }
                }
                message = t("已另存独立工程，原工程未改动。", "Saved as an independent project. The original is unchanged.")
                restored = copy
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func createIndependentCopy(title: String, batch: StudioDeliveryBatch?) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let (request, value) = try await resolveRequest()
                let id = record.id
                let expected: String?
                if batch == nil {
                    let inspected = try await StudioDeliveryCenter.shared.perform(
                        .review, request: request, expected: nil, record: value.record, directory: value.url) {
                            let current = try await PersonalContentService.shared.library().resolve(id)
                            guard current.url == value.url, current.record.title == value.record.title else {
                                throw PersonalContentError.changedDocument
                            }
                        }
                    expected = inspected.review.revision
                } else { expected = nil }
                let outcome = try await StudioProjectCopyService.createCopy(
                    from: value.record, directory: value.url, title: title, area: request.area,
                    boardID: request.boardID, variant: request.variant,
                    batch: batch, expectedRevision: expected) {
                        let current = try await PersonalContentService.shared.library().resolve(id)
                        guard current.url == value.url, current.record.title == value.record.title else {
                            throw PersonalContentError.changedDocument
                        }
                    }
                environment.studioCoordinator.changed(outcome.record.id)
                message = t("已创建独立副本，原工程未改动。", "Independent copy created. The original is unchanged.")
                openedCopy = outcome.record
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func synchronizeCurrentCopy() {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let (request, value) = try await resolveRequest()
                let id = record.id
                let outcome = try await StudioProjectCopyService.synchronizeCopy(
                    record: value.record, directory: value.url, area: request.area,
                    boardID: request.boardID, variant: request.variant,
                    expectedRevision: review?.revision) {
                        let current = try await PersonalContentService.shared.library().resolve(id)
                        guard current.url == value.url, current.record.title == value.record.title else {
                            throw PersonalContentError.changedDocument
                        }
                    }
                environment.studioCoordinator.changed(id)
                sync = await environment.studioDelivery.flush(id)
                review = outcome.review
                message = outcome.notes.isEmpty
                    ? t("已复查当前副本，无需重新生成。", "Copy rechecked; nothing needed regenerating.")
                    : outcome.notes.joined(separator: "；")
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func run(_ action: StudioDeliveryCenter.Action) {
        Task { await execute(action) }
    }

    private func resolveRequest() async throws -> (StudioDeliveryRequest, (record: PersonalContentRecord, url: URL)) {
        let id = record.id, selected = area
        let value = try await PersonalContentService.shared.library().resolve(id)
        var request = StudioDeliveryRequest(projectID: id, area: selected)
        if selected == .pcb {
            let snapshot = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: id, directory: value.url) }
            boards = snapshot.project.boards.map { Board(id: $0.id, name: $0.name) }
            variants = snapshot.project.variants
            if !scopeSelected {
                boardID = batches.first?.review.request.boardID
                variant = batches.first?.review.request.variant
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
            if boards.count > 1 && boardID == nil { throw StudioPCBDeliveryError.boardSelectionRequired }
            if variants.count > 1 && variant == nil { variant = variants.contains("Default") ? "Default" : variants.first }
            request.boardID = boardID
            request.variant = variant
        }
        return (request, value)
    }

    private func execute(_ action: StudioDeliveryCenter.Action) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        do {
            let id = record.id, selected = area
            if let resolved = try? await PersonalContentService.shared.library().resolve(id) {
                copyLineage = StudioProjectCopyService.loadLineage(in: resolved.url)
            } else { copyLineage = nil }
            let saved = try await personalPreviewOffMain { try StudioDeliveryBatch.history(id, area: selected) }
            if selected == .pcb { historyGeneration = UUID() }
            let pinned = saved.first(where: { $0.id == batchID })
            batches = pinned.map { [$0] + saved.filter { $0.id != batchID } } ?? saved
            if batchID != nil && pinned == nil && review == nil {
                message = t("找不到原交付包，可按当前工程重新生成。", "The original package is unavailable. Generate a new one from this project.")
            }
            if selected == .pcb && !scopeSelected {
                let value = try await PersonalContentService.shared.library().resolve(id)
                let snapshot = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: id, directory: value.url) }
                boards = snapshot.project.boards.map { Board(id: $0.id, name: $0.name) }
                variants = snapshot.project.variants
                boardID = pinned?.review.request.boardID
                variant = pinned?.review.request.variant
                scopeSelected = true
            }
            if selected == .pcb && boards.count > 1 && boardID == nil {
                review = nil
                message = t("请选择要检查和导出的电路板。", "Choose a board to review and export.")
                return
            }
            let (request, value) = try await resolveRequest()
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
                historyFilter = .init()
                batches.insert(batch, at: 0)
                if result.reused {
                    message = t("已核验并复用当前版本的交付文件。", "Verified and reused the current version's delivery files.")
                }
            } else if case .deliver = action {
                message = t("未生成交付包，请查看检查结果。", "No package created. Review the issues below.")
            }
        } catch {
            review = nil
            message = error.localizedDescription
        }
    }
}

/// Scrollable version comparison covering parameters, assets, operations,
/// review findings and deliverable files, with explicit notes for legacy
/// packages or sections that cannot be compared item by item.
private struct StudioDeliveryComparisonSheet: View {
    let route: StudioDeliveryPanel.ComparisonRoute
    @Environment(\.dismiss) private var dismiss

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    private func title(_ category: StudioDeliveryComparison.Section.Category) -> String {
        switch category {
        case .parameters: t("对象与参数", "Objects & Parameters")
        case .assets: t("素材", "Assets & Materials")
        case .operations: t("工序", "Operations & Process")
        case .issues: t("检查问题", "Review Findings")
        case .files: t("文件差异", "File Changes")
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    metaLine(t("基准版本", "Base"), route.base)
                    metaLine(t("对比版本", "Target"), route.target)
                    Text(route.report.totalChanges == 0
                         ? t("两个版本未发现差异。", "No differences found between these versions.")
                         : t("共 \(route.report.totalChanges) 项差异。", "\(route.report.totalChanges) change(s) in total."))
                        .font(.subheadline).bold()
                }
                ForEach(route.report.sections) { section in
                    Section {
                        if section.lines.isEmpty {
                            Text(t("无变化", "No changes")).font(.footnote).foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(section.lines.enumerated()), id: \.offset) { _, line in
                                Text(line).font(.footnote).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if section.totalChanges > section.lines.count {
                                Text(t("仅显示前 \(section.lines.count) 项，共 \(section.totalChanges) 项。",
                                       "Showing the first \(section.lines.count) of \(section.totalChanges) changes."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("\(title(section.category)) (\(section.totalChanges))")
                    }
                }
                if !route.report.notes.isEmpty {
                    Section(t("说明", "Notes")) {
                        ForEach(Array(route.report.notes.enumerated()), id: \.offset) { _, note in
                            Text(note).font(.footnote).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .navigationTitle(t("版本对比", "Compare Versions"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(t("完成", "Done")) { dismiss() } }
        }
    }

    private func metaLine(_ label: String, _ batch: StudioDeliveryBatch) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(batch.date.formatted(date: .abbreviated, time: .standard)
                 + " · " + (batch.draft ? t("草稿", "Draft") : t("成品", "Final"))
                 + " · \(batch.review.revision.prefix(10))")
                .font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// User-driven parallel CAD copy merge. Compares in scratch first, shows real
/// feature conflicts with current vs incoming values, and only then publishes
/// a brand-new merged copy. Neither source copy nor the original is modified.
private struct StudioCopyMergeSheet: View {
    let record: PersonalContentRecord
    let area: StudioDeliveryArea
    let currentRevision: String?
    let onOpen: (PersonalContentRecord) -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var environment: AppEnvironment

    private struct Candidate: Identifiable {
        let record: PersonalContentRecord
        let directory: URL
        let lineage: StudioCopyLineage?
        let revision: String
        var id: UUID { record.id }
    }

    @State private var candidates: [Candidate] = []
    @State private var currentCADRevision: String?
    @State private var selectedID: UUID?
    @State private var preflight: StudioProjectCopyService.MergePreflight?
    @State private var choices: [String: String] = [:]
    @State private var busy = false
    @State private var message: String?

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(t("将两个同源三维副本的兼容特征修改合并为一个新副本；原工程与两份副本均保留不变。",
                           "Merges compatible feature edits from two copies of the same 3D design into a new copy. The original and both copies stay unchanged."))
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if candidates.isEmpty, !busy {
                        Text(t("没有找到同一基线的其他三维副本，请先创建两个副本分别修改。",
                               "No other 3D copy from the same baseline was found. Create two copies and edit them separately first."))
                            .font(.footnote)
                    } else if !candidates.isEmpty {
                        Picker(t("另一副本", "Other copy"), selection: Binding(
                            get: { selectedID },
                            set: { selectedID = $0; preflight = nil; choices = [:]; message = nil }
                        )) {
                            Text(t("请选择", "Choose")).tag(nil as UUID?)
                            ForEach(candidates) { item in
                                Text(item.record.title).tag(Optional(item.id))
                            }
                        }.accessibilityIdentifier("studio.delivery.merge.pick")
                    }
                }
                if let preflight {
                    Section {
                        LabeledContent(t("共同基线", "Common baseline"), value: String(preflight.baseContentSHA256.prefix(10)))
                        if preflight.conflicts.isEmpty {
                            Label(t("未发现冲突，已合并为新副本。", "No conflicts; merged into a new copy."),
                                  systemImage: "checkmark.circle")
                        } else {
                            ForEach(preflight.conflicts) { row in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(row.name.isEmpty ? row.id : row.name).font(.subheadline).bold()
                                    Picker(t("选择保留版本", "Keep version"), selection: Binding(
                                        get: { choices[row.id] },
                                        set: { choices[row.id] = $0 }
                                    )) {
                                        Text(t("未选择", "Not chosen")).tag(nil as String?)
                                        Text(t("当前副本：", "Current: ") + row.current).tag(Optional("current"))
                                        Text(t("另一副本：", "Incoming: ") + row.incoming).tag(Optional("incoming"))
                                    }.pickerStyle(.inline).labelsHidden()
                                }.padding(.vertical, 2)
                            }
                        }
                    } header: {
                        Text(preflight.conflicts.isEmpty ? t("检查结果", "Check result")
                             : t("存在 \(preflight.conflicts.count) 项冲突，请逐项选择", "\(preflight.conflicts.count) conflict(s) — choose for each"))
                    }
                }
                if let message {
                    Section { Text(message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
                }
                if !candidates.isEmpty {
                    Section {
                        if busy { ProgressView(t("正在处理", "Working")) }
                        if needsConflictChoices {
                            Button(t("按选择合并为新副本", "Merge Choices into New Copy"), systemImage: "arrow.triangle.merge") {
                                merge(resolutions: choices)
                            }.disabled(busy || !StudioCopyMergePlanner.missingResolutions(
                                choices, conflictIDs: preflight?.review.conflictIDs ?? []).isEmpty)
                                .accessibilityIdentifier("studio.delivery.merge.apply")
                        } else {
                            Button(t("检查并合并为新副本", "Check & Merge into New Copy"), systemImage: "arrow.triangle.merge") {
                                merge(resolutions: nil)
                            }.disabled(busy || selectedID == nil)
                                .accessibilityIdentifier("studio.delivery.merge.compare")
                        }
                    }
                }
            }
            .navigationTitle(t("合并并行副本", "Merge Parallel Copies"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(t("关闭", "Close")) { dismiss() }.disabled(busy) }
            .task { await loadCandidates() }
            .interactiveDismissDisabled(busy)
        }
    }

    private var needsConflictChoices: Bool {
        guard let preflight else { return false }
        return !preflight.conflicts.isEmpty
    }

    private func loadCandidates() async {
        busy = true
        defer { busy = false }
        do {
            let library = try await PersonalContentService.shared.library()
            let current = try await library.resolve(record.id)
            // The merge compares CAD revisions even from the printing or CAM panel.
            let checked = try await StudioDeliveryCenter.shared.perform(
                .review, request: StudioDeliveryRequest(projectID: record.id, area: .cad),
                expected: nil, record: current.record, directory: current.url, fence: {})
            if area == .cad, let currentRevision, currentRevision != checked.review.revision {
                throw StudioCopyError.staleRevision
            }
            currentCADRevision = checked.review.revision
            let sourceID = StudioProjectCopyService.loadLineage(in: current.url)?.sourceProjectID ?? record.id
            var found: [Candidate] = []
            for item in try await library.records() where item.kind == .cad3D && item.id != record.id {
                try Task.checkCancellation()
                guard let location = try? await library.resolve(item.id) else { continue }
                let lineage = StudioProjectCopyService.loadLineage(in: location.url)
                let related = lineage?.sourceProjectID == sourceID || item.id == sourceID
                guard related else { continue }
                let reviewed = try? await StudioDeliveryCenter.shared.perform(
                    .review, request: StudioDeliveryRequest(projectID: item.id, area: .cad),
                    expected: nil, record: location.record, directory: location.url, fence: {})
                found.append(Candidate(record: location.record, directory: location.url,
                                       lineage: lineage, revision: reviewed?.review.revision ?? ""))
            }
            candidates = found.sorted { $0.record.modifiedAt > $1.record.modifiedAt }
            if candidates.count == 1 { selectedID = candidates.first?.id }
        } catch {
            message = error.localizedDescription
        }
    }

    private func merge(resolutions: [String: String]?) {
        guard !busy, let selectedID, let other = candidates.first(where: { $0.id == selectedID }) else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let library = try await PersonalContentService.shared.library()
                let current = try await library.resolve(record.id)
                let incoming = try await library.resolve(other.record.id)
                guard let currentCADRevision, !other.revision.isEmpty else { throw StudioCopyError.staleRevision }
                let outcome = try await StudioProjectCopyService.mergeCopies(
                    current: current, incoming: incoming,
                    baseVersionID: StudioProjectCopyService.loadLineage(in: current.url)?.baseVersionID,
                    area: area, expectedCurrentRevision: currentCADRevision,
                    expectedIncomingRevision: other.revision,
                    resolutions: resolutions, syncDerived: true) {
                        let a = try await library.resolve(record.id)
                        let b = try await library.resolve(other.record.id)
                        guard a.url == current.url, b.url == incoming.url else { throw PersonalContentError.changedDocument }
                    }
                switch outcome {
                case .conflicts(let report):
                    preflight = report
                    choices = choices.filter { report.review.conflictIDs.contains($0.key) }
                    message = t("请为每项冲突选择保留哪个版本，不会覆盖任何现有工程。",
                                "Choose which version to keep for each conflict. No existing project is overwritten.")
                case .merged(record: let merged, lineage: _, preflight: _, applied: _,
                             syncNotes: let syncNotes, review: _, replayed: _):
                    environment.studioCoordinator.changed(merged.id)
                    if !syncNotes.isEmpty { message = syncNotes.joined(separator: "；") }
                    onOpen(merged)
                }
            } catch {
                preflight = nil
                choices = [:]
                message = error.localizedDescription
            }
        }
    }
}
#endif
