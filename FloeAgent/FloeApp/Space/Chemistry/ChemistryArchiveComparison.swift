// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeChemistryCore

nonisolated struct ChemistryArchiveSnapshot: Sendable {
    let revision: UInt64
    let digest: String
    let project: ChemistryProject
}

/// Read-only, hash-verified access to immutable Chemistry revision files.
/// It never acquires the store lock, mutates HEAD or resumes historical runs.
nonisolated enum ChemistryArchiveReader {
    static let maximumBytes = 128 * 1_024 * 1_024

    static func load(store: ChemistryProjectStore, id: UUID, revision: ChemistryRevision) async throws -> ChemistryArchiveSnapshot {
        let projectID = id
        return try await Task.detached(priority: .userInitiated) {
            let history = try await store.history(projectID)
            guard let pinned = history.first(where: { $0.revision == revision.revision && $0.digest == revision.digest }) else {
                throw PersonalContentError.changedDocument
            }
            let directory = store.root.appendingPathComponent(projectID.uuidString, isDirectory: true)
            let folder = directory.appendingPathComponent("revisions", isDirectory: true)
            let url = folder.appendingPathComponent(pinned.filename)
            for component in [directory, folder, url] {
                let values = try component.resourceValues(forKeys: [.isSymbolicLinkKey])
                guard values.isSymbolicLink != true else { throw PersonalContentError.invalidProject }
            }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= maximumBytes else {
                throw PersonalContentError.invalidProject
            }
            let bytes = try Data(contentsOf: url, options: [.mappedIfSafe])
            guard bytes.count == size, ChemistryProjectStore.digest(bytes) == pinned.digest else {
                throw PersonalContentError.changedDocument
            }
            let project = try JSONDecoder().decode(ChemistryProject.self, from: bytes)
            guard project.id == projectID, project.revision == pinned.revision else { throw PersonalContentError.invalidProject }
            try project.validate()
            return ChemistryArchiveSnapshot(revision: pinned.revision, digest: pinned.digest, project: project)
        }.value
    }
}

nonisolated struct ChemistryDiffLine: Sendable, Equatable, Identifiable {
    enum Kind: String, Sendable { case added, removed, context }
    let kind: Kind
    let text: String
    var id: String { "\(kind.rawValue):\(text.hashValue):\(text)" }
}

nonisolated struct ChemistryStructureDelta: Sendable, Equatable, Identifiable {
    enum Change: String, Sendable { case added, removed, modified }
    let objectID: UUID
    let title: String
    let change: Change
    let fields: [String]
    let beforeFormula: String?
    let afterFormula: String?
    let beforeSMILES: String?
    let afterSMILES: String?
    let diff: [ChemistryDiffLine]
    var id: UUID { objectID }
}

nonisolated struct ChemistryDocumentDelta: Sendable, Equatable, Identifiable {
    let blockID: UUID
    let title: String
    let change: ChemistryStructureDelta.Change
    let diff: [ChemistryDiffLine]
    let addedLines: Int
    let removedLines: Int
    var id: UUID { blockID }
}

nonisolated struct ChemistryNumericDelta: Sendable, Equatable, Identifiable {
    let key: String
    let before: Double?
    let after: Double?
    var id: String { key }
    var delta: Double? {
        guard let before, let after else { return nil }
        return after - before
    }
}

nonisolated struct ChemistryResultDelta: Sendable, Equatable, Identifiable {
    let beforeRunID: UUID
    let afterRunID: UUID
    let title: String
    let method: String
    let engineVersion: String
    let environmentID: String
    let inputRevisionBefore: UInt64
    let inputRevisionAfter: UInt64
    let inputDigestMatches: Bool
    let beforeSHA256: String?
    let afterSHA256: String?
    let numericDeltas: [ChemistryNumericDelta]
    let addedFields: [String]
    let removedFields: [String]
    var id: String { "\(beforeRunID.uuidString):\(afterRunID.uuidString)" }
}

nonisolated struct ChemistryArchiveComparison: Sendable, Equatable {
    let baseRevision: UInt64
    let targetRevision: UInt64
    let title: String
    let structureChanges: [ChemistryStructureDelta]
    let documentChanges: [ChemistryDocumentDelta]
    let addedRuns: [ChemistryRun]
    let removedRuns: [ChemistryRun]
    let sharedRunComparisons: [ChemistryResultDelta]

    static func compare(base: ChemistryProject, target: ChemistryProject) throws -> ChemistryArchiveComparison {
        let baseObjects = Dictionary(uniqueKeysWithValues: base.objects.map { ($0.id, $0) })
        let targetObjects = Dictionary(uniqueKeysWithValues: target.objects.map { ($0.id, $0) })
        var structures: [ChemistryStructureDelta] = []
        for object in target.objects {
            guard let old = baseObjects[object.id] else {
                structures.append(.init(objectID: object.id, title: object.title, change: .added, fields: ["object"],
                    beforeFormula: nil, afterFormula: formula(of: object), beforeSMILES: nil, afterSMILES: smiles(of: object),
                    diff: lineDiff("", object.source)))
                continue
            }
            guard old != object else { continue }
            var fields: [String] = []
            if old.title != object.title { fields.append("title") }
            if old.kind != object.kind { fields.append("kind") }
            if old.format != object.format || old.source != object.source { fields.append("source") }
            if formula(of: old) != formula(of: object) { fields.append("formula") }
            if smiles(of: old) != smiles(of: object) { fields.append("smiles") }
            if old.facts != object.facts { fields.append("facts") }
            if old.sketchDocument != object.sketchDocument { fields.append("drawing") }
            structures.append(.init(objectID: object.id, title: object.title, change: .modified, fields: fields,
                beforeFormula: formula(of: old), afterFormula: formula(of: object),
                beforeSMILES: smiles(of: old), afterSMILES: smiles(of: object),
                diff: lineDiff(old.source, object.source)))
        }
        for object in base.objects where targetObjects[object.id] == nil {
            structures.append(.init(objectID: object.id, title: object.title, change: .removed, fields: ["object"],
                beforeFormula: formula(of: object), afterFormula: nil, beforeSMILES: smiles(of: object), afterSMILES: nil,
                diff: lineDiff(object.source, "")))
        }

        let objectTitles = Dictionary((base.objects + target.objects).map { ($0.id, $0.title) }, uniquingKeysWith: { _, new in new })
        let baseBlocks = Dictionary(uniqueKeysWithValues: base.blocks.filter { $0.objectID == nil }.map { ($0.id, $0) })
        let targetBlocks = Dictionary(uniqueKeysWithValues: target.blocks.filter { $0.objectID == nil }.map { ($0.id, $0) })
        var documents: [ChemistryDocumentDelta] = []
        for block in target.blocks where block.objectID == nil {
            let title = block.runID.flatMap { id in (base.runs + target.runs).first { $0.id == id }?.input.title }
                ?? objectTitles[block.objectID ?? UUID()] ?? ""
            if let old = baseBlocks[block.id] {
                guard old.text != block.text else { continue }
                let diff = lineDiff(old.text, block.text)
                documents.append(.init(blockID: block.id, title: title, change: .modified, diff: diff,
                    addedLines: diff.filter { $0.kind == .added }.count, removedLines: diff.filter { $0.kind == .removed }.count))
            } else {
                let diff = lineDiff("", block.text)
                documents.append(.init(blockID: block.id, title: title, change: .added, diff: diff,
                    addedLines: diff.count, removedLines: 0))
            }
        }
        for block in base.blocks where block.objectID == nil && targetBlocks[block.id] == nil {
            let diff = lineDiff(block.text, "")
            documents.append(.init(blockID: block.id, title: "", change: .removed, diff: diff,
                addedLines: 0, removedLines: diff.count))
        }

        let baseRuns = Dictionary(uniqueKeysWithValues: base.runs.map { ($0.id, $0) })
        let targetRuns = Dictionary(uniqueKeysWithValues: target.runs.map { ($0.id, $0) })
        let addedRuns = target.runs.filter { baseRuns[$0.id] == nil }
        let removedRuns = base.runs.filter { targetRuns[$0.id] == nil }
        var shared: [ChemistryResultDelta] = []
        for run in target.runs {
            guard let old = baseRuns[run.id], old != run else { continue }
            shared.append(try compareRuns(old, run))
        }
        return ChemistryArchiveComparison(baseRevision: base.revision, targetRevision: target.revision,
            title: target.title, structureChanges: structures, documentChanges: documents,
            addedRuns: addedRuns, removedRuns: removedRuns, sharedRunComparisons: shared)
    }

    static func compareRuns(_ before: ChemistryRun, _ after: ChemistryRun) throws -> ChemistryResultDelta {
        func numbers(_ run: ChemistryRun) throws -> (snapshot: ChemistryResultData.Snapshot?, values: [String: Double]) {
            guard let result = run.result else { return (nil, [:]) }
            let snapshot = try ChemistryResultData.snapshot(result)
            var values: [String: Double] = [:]
            if case .object(let fields) = result {
                for (key, value) in fields {
                    switch value {
                    case .number(let n): values[key] = n
                    case .array(let items):
                        let nums = items.compactMap { if case .number(let n) = $0 { n } else { nil } }
                        if !nums.isEmpty, nums.count == items.count {
                            values["\(key).count"] = Double(nums.count)
                            values["\(key).min"] = nums.min()
                            values["\(key).max"] = nums.max()
                            values["\(key).mean"] = nums.reduce(0, +) / Double(nums.count)
                            values["\(key).sum"] = nums.reduce(0, +)
                        }
                    default: break
                    }
                }
            } else if case .number(let n) = result { values["value"] = n }
            return (snapshot, values)
        }
        let lhs = try numbers(before), rhs = try numbers(after)
        let keys = Set(lhs.values.keys).union(rhs.values.keys).sorted()
        let deltas = keys.compactMap { key -> ChemistryNumericDelta? in
            let a = lhs.values[key], b = rhs.values[key]
            return a == b ? nil : ChemistryNumericDelta(key: key, before: a, after: b)
        }
        let beforeFields = Set(lhs.snapshot?.fields.map(\.key) ?? [])
        let afterFields = Set(rhs.snapshot?.fields.map(\.key) ?? [])
        return ChemistryResultDelta(beforeRunID: before.id, afterRunID: after.id, title: after.input.title,
            method: after.method, engineVersion: after.engineVersion, environmentID: after.environmentID,
            inputRevisionBefore: before.input.revision, inputRevisionAfter: after.input.revision,
            inputDigestMatches: before.inputDigest == after.inputDigest,
            beforeSHA256: lhs.snapshot?.sha256, afterSHA256: rhs.snapshot?.sha256,
            numericDeltas: deltas, addedFields: afterFields.subtracting(beforeFields).sorted(),
            removedFields: beforeFields.subtracting(afterFields).sorted())
    }

    private static func formula(of object: ChemicalObject) -> String? {
        object.facts?["formula"]?.string
    }
    private static func smiles(of object: ChemicalObject) -> String? {
        object.sketchSMILES ?? (["smi", "smiles"].contains(object.format.lowercased()) ? object.source : nil)
    }

    /// Bounded LCS line diff. Oversized inputs fall back to whole-block replacement.
    static func lineDiff(_ before: String, _ after: String) -> [ChemistryDiffLine] {
        let lhs = before.isEmpty ? [] : before.components(separatedBy: .newlines)
        let rhs = after.isEmpty ? [] : after.components(separatedBy: .newlines)
        guard lhs.count <= 1500, rhs.count <= 1500 else {
            return lhs.map { .init(kind: .removed, text: $0) } + rhs.map { .init(kind: .added, text: $0) }
        }
        var table = Array(repeating: Array(repeating: 0, count: rhs.count + 1), count: lhs.count + 1)
        if !lhs.isEmpty && !rhs.isEmpty {
            for i in stride(from: lhs.count - 1, through: 0, by: -1) {
                for j in stride(from: rhs.count - 1, through: 0, by: -1) {
                    table[i][j] = lhs[i] == rhs[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
                }
            }
        }
        var result: [ChemistryDiffLine] = []
        var i = 0, j = 0
        while i < lhs.count || j < rhs.count {
            if i < lhs.count, j < rhs.count, lhs[i] == rhs[j] {
                result.append(.init(kind: .context, text: lhs[i])); i += 1; j += 1
            } else if j < rhs.count, i == lhs.count || table[i][j + 1] >= table[i + 1][j] {
                result.append(.init(kind: .added, text: rhs[j])); j += 1
            } else {
                result.append(.init(kind: .removed, text: lhs[i])); i += 1
            }
        }
        return result
    }
}

#if canImport(UIKit)
import SwiftUI

/// Read-only archival comparison of project structures, document text and
/// saved calculation results. Never mutates the original or restores a run.
@MainActor struct ChemistryArchiveComparisonSheet: View {
    let session: ChemistryProjectSession
    @Environment(\.dismiss) private var dismiss
    @State private var revisions: [ChemistryRevision] = []
    @State private var baseRevision: UInt64?
    @State private var targetRevision: UInt64?
    @State private var current: ChemistryProject?
    @State private var comparison: ChemistryArchiveComparison?
    @State private var tab = 0
    @State private var runA: UUID?
    @State private var runB: UUID?
    @State private var runDelta: ChemistryResultDelta?
    @State private var loading = false
    @State private var error: String?

    private var succeededRuns: [ChemistryRun] {
        (current?.runs ?? []).filter { $0.status == .succeeded && $0.result != nil }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Form {
                    Section(IDELanguageRunText.t("归档版本", "Archive revisions")) {
                        Picker(IDELanguageRunText.t("基准版本", "Base"), selection: $baseRevision) {
                            ForEach(revisions, id: \.revision) { item in
                                Text("r\(item.revision) · \(item.digest.prefix(8))").tag(Optional(item.revision))
                            }
                        }
                        Picker(IDELanguageRunText.t("对比版本", "Target"), selection: $targetRevision) {
                            ForEach(revisions, id: \.revision) { item in
                                Text(item.revision == current?.revision
                                    ? IDELanguageRunText.t("当前 r\(item.revision)", "Current r\(item.revision)")
                                    : "r\(item.revision) · \(item.digest.prefix(8))").tag(Optional(item.revision))
                            }
                        }
                    }
                    if let error { Section { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) } }
                }
                .frame(maxHeight: 190)
                Picker(IDELanguageRunText.t("对比内容", "Comparison"), selection: $tab) {
                    Text(IDELanguageRunText.t("结构 (\(comparison?.structureChanges.count ?? 0))", "Structures (\(comparison?.structureChanges.count ?? 0))")).tag(0)
                    Text(IDELanguageRunText.t("文档 (\(comparison?.documentChanges.count ?? 0))", "Document (\(comparison?.documentChanges.count ?? 0))")).tag(1)
                    Text(IDELanguageRunText.t("结果", "Results")).tag(2)
                }.pickerStyle(.segmented).padding(10)
                Divider()
                if loading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if tab == 0 {
                    structureList
                } else if tab == 1 {
                    documentList
                } else {
                    resultComparison
                }
            }
            .navigationTitle(IDELanguageRunText.t("归档对比", "Archive comparison"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(IDELanguageRunText.t("完成", "Done")) { dismiss() } } }
            .task { await loadInitial() }
            .onChange(of: baseRevision) { _, _ in Task { await compare() } }
            .onChange(of: targetRevision) { _, _ in Task { await compare() } }
        }
    }

    private var structureList: some View {
        List {
            if comparison?.structureChanges.isEmpty != false {
                ContentUnavailableView(IDELanguageRunText.t("结构无变化", "No structure changes"), systemImage: "atom")
            }
            ForEach(comparison?.structureChanges ?? []) { item in
                Section {
                    HStack {
                        Text(item.title).font(.subheadline.weight(.medium))
                        Spacer()
                        Text(changeLabel(item.change)).font(.caption).foregroundStyle(.secondary)
                    }
                    if item.beforeFormula != item.afterFormula || item.beforeSMILES != item.afterSMILES {
                        LabeledContent(IDELanguageRunText.t("分子式", "Formula"), value: "\(item.beforeFormula ?? "—") → \(item.afterFormula ?? "—")")
                        if item.beforeSMILES != item.afterSMILES {
                            Text("\(item.beforeSMILES ?? "—") → \(item.afterSMILES ?? "—")").font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    if !item.fields.isEmpty {
                        Text(item.fields.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                    DisclosureGroup(IDELanguageRunText.t("来源差异", "Source diff")) { diffView(item.diff) }
                    if item.change != .removed {
                        Button(IDELanguageRunText.t("在工作台中定位", "Locate in workbench")) {
                            session.locateObject(item.objectID); dismiss()
                        }.font(.caption)
                    }
                }
            }
        }.listStyle(.insetGrouped)
    }

    private var documentList: some View {
        List {
            if comparison?.documentChanges.isEmpty != false {
                ContentUnavailableView(IDELanguageRunText.t("文档文字无变化", "No document text changes"), systemImage: "text.alignleft")
            }
            ForEach(comparison?.documentChanges ?? []) { item in
                Section {
                    HStack {
                        Text(item.title.isEmpty ? IDELanguageRunText.t("文档段落", "Document section") : item.title)
                        Spacer()
                        Text("+\(item.addedLines) / -\(item.removedLines)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    diffView(item.diff)
                }
            }
        }.listStyle(.insetGrouped)
    }

    private var resultComparison: some View {
        List {
            Section(IDELanguageRunText.t("计算结果对比", "Saved result comparison")) {
                Picker(IDELanguageRunText.t("结果 A", "Result A"), selection: $runA) {
                    Text(IDELanguageRunText.t("请选择", "Choose")).tag(UUID?.none)
                    ForEach(succeededRuns) { run in Text("\(run.input.title) · \(run.method) · r\(run.input.revision)").tag(Optional(run.id)) }
                }
                Picker(IDELanguageRunText.t("结果 B", "Result B"), selection: $runB) {
                    Text(IDELanguageRunText.t("请选择", "Choose")).tag(UUID?.none)
                    ForEach(succeededRuns) { run in Text("\(run.input.title) · \(run.method) · r\(run.input.revision)").tag(Optional(run.id)) }
                }
            }
            if let runDelta {
                Section(IDELanguageRunText.t("溯源", "Provenance")) {
                    LabeledContent(IDELanguageRunText.t("方法 / 引擎", "Method / engine"), value: "\(runDelta.method) · \(runDelta.engineVersion)")
                    LabeledContent(IDELanguageRunText.t("环境", "Environment"), value: runDelta.environmentID)
                    LabeledContent(IDELanguageRunText.t("输入版本", "Input revisions"), value: "r\(runDelta.inputRevisionBefore) → r\(runDelta.inputRevisionAfter)")
                    Label(runDelta.inputDigestMatches ? IDELanguageRunText.t("输入摘要一致", "Input digests match") : IDELanguageRunText.t("输入摘要不同", "Input digests differ"),
                          systemImage: runDelta.inputDigestMatches ? "checkmark.circle" : "exclamationmark.triangle")
                    if let a = runDelta.beforeSHA256, let b = runDelta.afterSHA256 {
                        Text("SHA-256: \(a.prefix(12))… → \(b.prefix(12))…").font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                Section(IDELanguageRunText.t("数值变化 (\(runDelta.numericDeltas.count))", "Numeric deltas (\(runDelta.numericDeltas.count))")) {
                    if runDelta.numericDeltas.isEmpty { Text(IDELanguageRunText.t("无数值差异", "No numeric differences")).foregroundStyle(.secondary) }
                    ForEach(runDelta.numericDeltas) { delta in
                        LabeledContent(delta.key, value: "\(format(delta.before)) → \(format(delta.after))" + (delta.delta.map { " (\($0 >= 0 ? "+" : "")\(format($0)))" } ?? ""))
                    }
                }
                if !runDelta.addedFields.isEmpty || !runDelta.removedFields.isEmpty {
                    Section(IDELanguageRunText.t("字段变化", "Field changes")) {
                        if !runDelta.addedFields.isEmpty { Text("+" + runDelta.addedFields.joined(separator: ", ")).font(.caption).foregroundStyle(.green) }
                        if !runDelta.removedFields.isEmpty { Text("−" + runDelta.removedFields.joined(separator: ", ")).font(.caption).foregroundStyle(.red) }
                    }
                }
            }
            if let comparison, !comparison.addedRuns.isEmpty || !comparison.removedRuns.isEmpty || !comparison.sharedRunComparisons.isEmpty {
                Section(IDELanguageRunText.t("版本间计算记录", "Runs across revisions")) {
                    ForEach(comparison.addedRuns) { run in Label("+\(run.input.title) · \(run.method)", systemImage: "plus.circle").font(.caption) }
                    ForEach(comparison.removedRuns) { run in Label("−\(run.input.title) · \(run.method)", systemImage: "minus.circle").font(.caption) }
                    ForEach(comparison.sharedRunComparisons) { delta in
                        Button { runA = delta.beforeRunID; runB = delta.afterRunID } label: {
                            Label("\(delta.title) · \(delta.method): \(delta.numericDeltas.count) \(IDELanguageRunText.t("项数值变化", "numeric changes"))", systemImage: "arrow.left.arrow.right")
                        }
                    }
                }
            }
        }.listStyle(.insetGrouped)
        .onChange(of: runA) { _, _ in compareSelectedRuns() }
        .onChange(of: runB) { _, _ in compareSelectedRuns() }
    }

    private func diffView(_ lines: [ChemistryDiffLine]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.prefix(120).enumerated()), id: \.offset) { _, line in
                Text((line.kind == .added ? "+ " : line.kind == .removed ? "− " : "  ") + line.text)
                    .font(.caption.monospaced()).foregroundStyle(line.kind == .added ? .green : line.kind == .removed ? .red : .secondary)
                    .textSelection(.enabled)
            }
            if lines.count > 120 { Text("… \(lines.count - 120)").font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func changeLabel(_ change: ChemistryStructureDelta.Change) -> String {
        switch change {
        case .added: IDELanguageRunText.t("新增", "Added")
        case .removed: IDELanguageRunText.t("移除", "Removed")
        case .modified: IDELanguageRunText.t("已修改", "Modified")
        }
    }
    private func format(_ value: Double?) -> String {
        value?.formatted(.number.precision(.fractionLength(0...5))) ?? "—"
    }

    private func snapshot(_ revision: UInt64) async throws -> ChemistryProject {
        guard let current else { throw PersonalContentError.changedDocument }
        if revision == current.revision { return current }
        guard let pin = revisions.first(where: { $0.revision == revision }) else { throw PersonalContentError.changedDocument }
        return try await ChemistryArchiveReader.load(store: session.service.store, id: session.projectID, revision: pin).project
    }

    private func loadInitial() async {
        loading = true; error = nil
        defer { loading = false }
        do {
            let project = try await session.projectForRead()
            let history = try await session.service.history(session.projectID)
            guard let latest = history.first else { return }
            current = project; revisions = history
            targetRevision = latest.revision
            baseRevision = history.dropFirst().first?.revision ?? latest.revision
            runA = succeededRuns.dropFirst().first?.id ?? succeededRuns.first?.id
            runB = succeededRuns.first?.id
            await compare(); compareSelectedRuns()
        } catch { self.error = error.localizedDescription }
    }

    private func compare() async {
        guard let baseRevision, let targetRevision, !loading else { return }
        do {
            let base = try await snapshot(baseRevision), target = try await snapshot(targetRevision)
            comparison = try ChemistryArchiveComparison.compare(base: base, target: target)
        } catch { self.error = error.localizedDescription }
    }

    private func compareSelectedRuns() {
        guard let runA, let runB,
              let a = succeededRuns.first(where: { $0.id == runA }),
              let b = succeededRuns.first(where: { $0.id == runB }) else { runDelta = nil; return }
        runDelta = try? ChemistryArchiveComparison.compareRuns(a, b)
    }
}
#endif
