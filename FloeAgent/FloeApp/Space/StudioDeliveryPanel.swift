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
    @State private var keepTarget: KeepTarget?
    @State private var compareBase: StudioDeliveryBatch?
    @State private var comparison: ComparisonRoute?
    @State private var restoreTarget: StudioDeliveryBatch?
    @State private var restored: PersonalContentRecord?
    private struct Share: Identifiable { let id = UUID(); let file: URL }
    private struct Edit: Identifiable { let id = UUID(); var focus: StudioChangeFocus? }
    private struct KeepTarget: Identifiable { let id = UUID(); var note = "" }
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
                if !batches.isEmpty {
                    Section {
                        EmptyView()
                    } header: {
                        Text(t("历史版本与交付文件", "Versions & deliverables"))
                    }
                }
                ForEach(batches) { batch in
                    batchSection(batch)
                }
            }
            .disabled(busy)
            .navigationTitle(t("检查与交付", "Review & deliver"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(t("完成", "Done")) { dismiss() }.disabled(busy) }
            .task(id: area) {
                review = nil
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
        }.interactiveDismissDisabled(busy)
    }

    private var keepButton: some View {
        Button(t("保留当前版本", "Keep Version"), systemImage: "bookmark") {
            keepTarget = KeepTarget()
        }.accessibilityIdentifier("studio.delivery.keep")
    }

    private var recheckButton: some View {
        Button(t("重新检查", "Check again"), systemImage: "arrow.clockwise") { run(.review) }
    }

    @ViewBuilder private func batchSection(_ batch: StudioDeliveryBatch) -> some View {
        Section {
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
            let saved = try await personalPreviewOffMain { try StudioDeliveryBatch.history(id, area: selected) }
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
#endif
