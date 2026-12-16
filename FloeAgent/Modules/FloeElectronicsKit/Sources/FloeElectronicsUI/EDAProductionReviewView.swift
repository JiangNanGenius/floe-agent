// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import FloeElectronicsCore

/// Bilingual read-only BOM/production preflight plus reviewed atomic batch
/// replacement. All mutations go through `EDWorkbenchSession` CAS/undo.
public struct EDAProductionReviewView: View {
    let session: EDWorkbenchSession
    let boardID: UUID?
    let variant: String
    let initialComponentIDs: [UUID]
    @Environment(\.dismiss) private var dismiss
    @State private var report: EDAProductionReviewReport?
    @State private var reviewing = false
    @State private var failure: String?
    @State private var choosingBatch = false
    @State private var batchPlan: EDALibraryBatchReplacementPlan?
    @State private var batchApplying = false
    @State private var reviewTask: Task<Void, Never>?
    @State private var pickedIDs = Set<UUID>()
    @State private var filterValue = ""

    public init(session: EDWorkbenchSession, boardID: UUID? = nil, variant: String = "Default",
                initialComponentIDs: [UUID] = []) {
        self.session = session; self.boardID = boardID; self.variant = variant
        self.initialComponentIDs = initialComponentIDs
    }

    public var body: some View {
        List {
            Section {
                if let report {
                    HStack(spacing: 10) {
                        Image(systemName: report.canExportProductionPackage ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(report.canExportProductionPackage ? .green : .orange)
                            .font(.title2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(report.canExportProductionPackage
                                 ? edText("生产预检通过", "Production preflight passed")
                                 : edText("\(report.blockers.count) 项待处理 · \(report.warnings.count) 项提醒",
                                          "\(report.blockers.count) blocker(s) · \(report.warnings.count) warning(s)"))
                                .font(.subheadline.weight(.semibold))
                            Text(edText("变体 \(report.variant) · \(report.totalActiveParts) 个元件（排除 \(report.excludedParts) 个）",
                                        "Variant \(report.variant) · \(report.totalActiveParts) active parts (\(report.excludedParts) excluded)"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.accessibilityIdentifier("electronics.review.summary")
                } else if reviewing {
                    HStack { ProgressView().controlSize(.small); Text(edText("正在执行生产预检…", "Running production preflight…")).font(.caption) }
                }
                if let failure { Label(failure, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                Button(edText("重新检查", "Re-run review")) { runReview() }
                    .disabled(reviewing || batchApplying)
                    .accessibilityIdentifier("electronics.review.rerun")
            }

            if let report {
                Section(edText("导出预检", "Export preflight")) {
                    ForEach(report.formatReadiness, id: \.format) { status in
                        HStack {
                            Image(systemName: status.ready ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(status.ready ? .green : .red)
                            Text(status.format).font(.subheadline.monospaced())
                            Spacer()
                            Text(status.ready
                                 ? edText("\(status.fileCount) 个文件 · \(ByteCountFormatter.string(fromByteCount: Int64(status.totalBytes), countStyle: .file))",
                                          "\(status.fileCount) files · \(ByteCountFormatter.string(fromByteCount: Int64(status.totalBytes), countStyle: .file))")
                                 : status.issueCodes.prefix(3).joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }.accessibilityIdentifier("electronics.review.format." + status.format)
                    }
                }

                if !report.blockers.isEmpty {
                    Section(edText("必须处理", "Blockers")) {
                        ForEach(Array(report.blockers.enumerated()), id: \.offset) { _, finding in
                            findingRow(finding, icon: "xmark.octagon", tint: .red)
                        }
                    }
                }
                if !report.warnings.isEmpty {
                    Section(edText("提醒", "Warnings")) {
                        ForEach(Array(report.warnings.enumerated()), id: \.offset) { _, finding in
                            findingRow(finding, icon: "exclamationmark.circle", tint: .orange)
                        }
                    }
                }

                Section(edText("物料清单（按值与封装合并）", "Bill of materials (grouped)")) {
                    ForEach(report.bomLines) { line in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(line.references.joined(separator: ", ")).font(.subheadline.weight(.semibold)).lineLimit(2)
                                Spacer()
                                Text("×\(line.quantity)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Text([line.value, line.footprint, line.partNumber].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                            if !line.issues.isEmpty {
                                Text(line.issues.map(issueLabel).joined(separator: " · "))
                                    .font(.caption2).foregroundStyle(.orange)
                            }
                        }.padding(.vertical, 2)
                    }
                }

                Section(edText("离线三维资源", "Offline 3D assets")) {
                    LabeledContent(edText("可用 / 引用", "Available / referenced"),
                                   value: "\(report.assets.availableCount) / \(report.assets.referencedCount)")
                    LabeledContent(edText("已嵌入文件 / 本地缓存", "Embedded / cached"),
                                   value: "\(report.assets.embeddedCount) / \(report.assets.cachedCount)")
                    if report.assets.missingCount > 0 {
                        Label(edText("\(report.assets.missingCount) 个三维模型尚未离线就绪，可在检查器中修复。",
                                     "\(report.assets.missingCount) 3D model(s) are not ready offline. Repair them in the inspector."),
                              systemImage: "cube.transparent").font(.caption).foregroundStyle(.orange)
                    }
                }

                Section(edText("批量替换", "Batch replacement")) {
                    if let batchPlan {
                        EDABatchReplacementSummary(plan: batchPlan, applying: batchApplying) {
                            applyBatch(batchPlan)
                        }
                    } else {
                        if initialComponentIDs.isEmpty {
                            Menu {
                                ForEach(session.project.components) { component in
                                    Button {
                                        if pickedIDs.contains(component.id) { pickedIDs.remove(component.id) }
                                        else { pickedIDs.insert(component.id) }
                                    } label: {
                                        Label("\(component.reference) · \(component.value)",
                                              systemImage: pickedIDs.contains(component.id) ? "checkmark.circle.fill" : "circle")
                                    }
                                }
                            } label: {
                                Label(pickedIDs.isEmpty
                                      ? edText("选择要替换的元件（可多选）", "Choose parts to replace (multi-select)")
                                      : edText("已选 \(pickedIDs.count) 个元件", "\(pickedIDs.count) parts selected"),
                                      systemImage: "checklist").frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .accessibilityIdentifier("electronics.review.pickComponents")
                            TextField(edText("或按值筛选（可选）", "Or filter by exact value (optional)"), text: $filterValue)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityIdentifier("electronics.review.filterValue")
                        }
                        Button { choosingBatch = true } label: {
                            Label(initialComponentIDs.isEmpty && pickedIDs.isEmpty
                                  ? edText("从元件库批量替换…", "Batch replace from library…")
                                  : edText("替换 \(targetIDs.count) 个元件…", "Replace \(targetIDs.count) parts…"),
                                  systemImage: "arrow.triangle.2.circlepath")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }.disabled(session.library == nil || session.isClosed || !hasBatchTarget)
                            .accessibilityIdentifier("electronics.review.batchReplace")
                        if session.library == nil {
                            Text(edText("元件库尚未就绪。", "The component library is not ready."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .task {
            if pickedIDs.isEmpty { pickedIDs = Set(initialComponentIDs) }
            runReview()
        }
        .onDisappear { reviewTask?.cancel(); reviewTask = nil }
        .sheet(isPresented: $choosingBatch) {
            NavigationStack {
                if let library = session.library {
                    EDLibraryChooser(project: session.project, footprints: false, library: library,
                        choose: { _ in }, replace: { snapshot in
                            previewBatch(snapshot)
                        }, onUpdates: nil)
                        .navigationTitle(edText("选择批量替换元件", "Choose batch replacement"))
                        .edInlineTitle()
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(edText("取消", "Cancel")) { choosingBatch = false } } }
                } else {
                    ContentUnavailableView(edText("元件库不可用", "Library unavailable"), systemImage: "books.vertical")
                }
            }
        }
    }

    @ViewBuilder private func findingRow(_ finding: EDAProductionFinding, icon: String, tint: Color) -> some View {
        let content = HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(finding.localizedMessage).font(.callout)
                if let reference = finding.reference, !reference.isEmpty {
                    Text(reference).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        if let objectID = finding.objectID, let boardID = report?.boardID {
            Button {
                session.requestFocus(.init(context: .board(boardID: boardID), positionMillimetres: .zero, objectIDs: [objectID]))
                dismiss()
            } label: { content }.buttonStyle(.plain)
        } else { content }
    }

    private func issueLabel(_ code: String) -> String {
        switch code {
        case "missing_value": edText("缺值", "Missing value")
        case "missing_footprint": edText("未分配封装", "No footprint")
        case "missing_part_number": edText("缺料号", "No part number")
        case "missing_manufacturer": edText("缺厂商", "No manufacturer")
        case "not_on_board": edText("未上板", "Not on PCB")
        default: code
        }
    }

    private func runReview() {
        reviewTask?.cancel()
        reviewing = true; failure = nil
        let project = session.project, targetBoard = boardID ?? project.boards.first?.id
        let targetVariant = variant.isEmpty ? (project.variants.contains("Default") ? "Default" : project.variants.first ?? "Default") : variant
        let inspector = session.assetInspector
        reviewTask = Task { @MainActor in
            defer { reviewing = false; reviewTask = nil }
            let assets = await inspector?(project) ?? .empty
            guard !Task.isCancelled else { return }
            let available = assets.assets.filter { $0.state != "missing" && $0.state != "unverified" && $0.state != "invalid" }
            let worker = Task.detached(priority: .userInitiated) {
                try EDAProductionReview.review(project: project, boardID: targetBoard, variant: targetVariant,
                    embeddedAssets: [], cachedModel: { reference in
                        available.contains { $0.fileName == reference.fileName && $0.format == reference.format.lowercased() }
                    }, cancelled: { Task.isCancelled })
            }
            do {
                let value = try await worker.value
                guard !Task.isCancelled else { return }
                report = value
            } catch {
                if !Task.isCancelled { failure = String(describing: error) }
            }
        }
    }

    private var targetIDs: [UUID] {
        if !initialComponentIDs.isEmpty { return initialComponentIDs }
        return pickedIDs.sorted { $0.uuidString < $1.uuidString }
    }

    private var hasBatchTarget: Bool {
        !targetIDs.isEmpty || !filterValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func previewBatch(_ snapshot: EDALibrarySnapshot) {
        let project = session.project
        let ids = targetIDs.isEmpty ? nil : targetIDs
        let trimmed = filterValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let filter: EDALibraryReplacementFilter? = ids == nil && !trimmed.isEmpty ? .init(value: trimmed) : nil
        do {
            batchPlan = try EDALibraryBatchReplacement.preview(snapshot: snapshot, componentIDs: ids,
                filter: filter, project: project)
            choosingBatch = false
        } catch {
            failure = String(describing: error); choosingBatch = false
        }
    }

    private func applyBatch(_ plan: EDALibraryBatchReplacementPlan) {
        batchApplying = true
        Task { @MainActor in
            defer { batchApplying = false }
            do {
                _ = try await session.replaceBatchLibrary(plan, acceptedDifferences: Set(plan.requiredDifferenceCodes))
                batchPlan = nil
                runReview()
            } catch {
                session.report(error)
                failure = session.lastError?.message ?? String(describing: error)
            }
        }
    }
}

struct EDABatchReplacementSummary: View {
    let plan: EDALibraryBatchReplacementPlan
    let applying: Bool
    let apply: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(edText("将替换 \(plan.items.count) 个元件", "Replacing \(plan.items.count) components"))
                .font(.subheadline.weight(.semibold))
            if !plan.requiredDifferenceCodes.isEmpty {
                Text(edText("变更范围：", "Changes: ") + plan.requiredDifferenceCodes.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(plan.blockingReasons, id: \.self) { reason in
                Label(reason, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
            }
            ForEach(plan.items, id: \.componentID) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.reference).font(.caption.weight(.semibold))
                    Text("\(item.beforeValue) → \(item.afterValue) · \(item.beforeFootprint ?? "—") → \(item.afterFootprint ?? "—")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Button(edText("确认并一次保存", "Confirm and save once"), action: apply)
                .buttonStyle(.borderedProminent)
                .disabled(!plan.canApply || applying)
                .accessibilityIdentifier("electronics.review.applyBatch")
        }.padding(.vertical, 4)
    }
}

private extension View {
    @ViewBuilder func edInlineTitle() -> some View {
#if canImport(UIKit)
        navigationBarTitleDisplayMode(.inline)
#else
        self
#endif
    }
}
