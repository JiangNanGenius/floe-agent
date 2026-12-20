// SPDX-License-Identifier: MPL-2.0
import AppKit
import SwiftUI

/// Manual local history. Scanning, hashing and restoration never run on MainActor.
struct MacProjectVersionsPanel: View {
    let store: MacProjectRecoveryStore
    @Environment(\.dismiss) private var dismiss
    @State private var versions: [MacProjectVersionManifest] = []
    @State private var selected: UUID?
    @State private var target: UUID?
    @State private var estimate: MacProjectVersionEstimate?
    @State private var changes: [MacProjectVersionComparisonItem]?
    @State private var preview: String?
    @State private var title = ""
    @State private var note = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var restored: URL?

    private typealias Copy = MacRecoveryText
    private var version: MacProjectVersionManifest? { versions.first { $0.id == selected } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(Copy.t("项目版本", "Project versions")).font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(Copy.t("保存新版本…", "Save new version…"), systemImage: "plus") {
                    perform({ try $0.estimateVersion() }) { value in
                        estimate = value
                        selected = nil
                        title = ""
                        note = ""
                    }
                }.disabled(busy || estimate != nil)
                .accessibilityIdentifier("project.versions.estimate")
                Button(Copy.t("完成", "Done")) { dismiss() }
                    .disabled(busy).keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            HStack(spacing: 0) {
                List(versions, selection: $selected) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).lineLimit(2)
                        Text(item.createdAt.formatted()).font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 4).tag(item.id)
                }.frame(width: 205).disabled(estimate != nil)
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    if let estimate { saveForm(estimate) }
                    else if let version { detail(version) }
                    else {
                        ContentUnavailableView(Copy.t("尚未保存版本", "No versions saved"),
                            systemImage: "clock.arrow.circlepath",
                            description: Text(Copy.t("手动保存磁盘上的项目文件。恢复时会创建独立目录。",
                                "Save the files on disk. Restoring creates a separate folder.")))
                    }
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }.disabled(busy)
            if let problem {
                Divider()
                Text(problem).foregroundStyle(.red).textSelection(.enabled).padding()
            }
        }
        .frame(minWidth: 750, idealWidth: 800, minHeight: 500, idealHeight: 550)
        .interactiveDismissDisabled(busy || estimate != nil)
        .onAppear {
            perform({ try $0.listVersions() }) { items in versions = items; selected = items.first?.id }
        }
        .onChange(of: selected) { _, _ in target = nil; resetComparison() }
        .onChange(of: target) { _, _ in resetComparison() }
    }

    private func resetComparison() {
        changes = nil
        preview = nil
        restored = nil
        problem = nil
    }

    private func perform<Value: Sendable>(
        _ operation: @escaping @Sendable (MacProjectRecoveryStore) throws -> Value,
        onSuccess: @escaping @MainActor (Value) -> Void
    ) {
        guard !busy else { return }
        busy = true
        problem = nil
        Task { @MainActor [store] in
            defer { busy = false }
            do {
                let result = try await Task.detached(priority: .utility) { try operation(store) }.value
                onSuccess(result)
            } catch { problem = error.localizedDescription }
        }
    }

    @ViewBuilder
    private func omissions(_ items: [MacProjectVersionOmission], total: Int) -> some View {
        if total > 0 {
            DisclosureGroup(Copy.t("未收录 \(total) 项", "\(total) excluded")) {
                List(items) { item in
                    HStack {
                        Text(item.path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(item.reason.title).foregroundStyle(.secondary)
                    }
                }.frame(minHeight: 70, maxHeight: 140)
            }
        }
    }

    @ViewBuilder
    private func saveForm(_ info: MacProjectVersionEstimate) -> some View {
        Text(Copy.t("保存磁盘上的项目文件", "Save files on disk")).font(.headline)
        Text(Copy.t("不会收录未保存的编辑。保存时将重新检查文件，实际占用可能变化。",
                    "Unsaved edits are excluded. Files are rechecked at save time, so storage may vary."))
            .foregroundStyle(.secondary)
        TextField(Copy.t("版本名称（默认使用当前时间）", "Name (defaults to current time)"), text: $title)
            .accessibilityIdentifier("project.versions.name")
        TextField(Copy.t("备注（可选）", "Note (optional)"), text: $note, axis: .vertical).lineLimit(1...3)
        Text(Copy.t("\(info.fileCount) 个文件 · 预计新增 \(Copy.bytes(info.newBytes)) · 复用 \(Copy.bytes(info.reusedBytes))",
                    "\(info.fileCount) files · Estimated additional storage \(Copy.bytes(info.newBytes)) · Reused \(Copy.bytes(info.reusedBytes))"))
        omissions(info.omissions, total: info.omissionTotalCount)
        Spacer()
        HStack {
            Spacer()
            Button(Copy.t("取消", "Cancel")) { estimate = nil; selected = versions.first?.id }
            Button(Copy.t("保存版本", "Save version")) {
                let name = title, memo = note
                perform({ try $0.saveVersion(name: name, note: memo) }) { saved in
                    versions.insert(saved, at: 0)
                    estimate = nil
                    selected = saved.id
                }
            }.buttonStyle(.borderedProminent).disabled(info.fileCount == 0)
            .accessibilityIdentifier("project.versions.save")
        }
    }

    @ViewBuilder
    private func detail(_ source: MacProjectVersionManifest) -> some View {
        Text(source.name).font(.headline).lineLimit(2)
        if let memo = source.note, !memo.isEmpty { Text(memo).lineLimit(3).textSelection(.enabled) }
        Text(Copy.t("\(source.fileCount) 个文件 · 共 \(Copy.bytes(source.totalBytes)) · 新增 \(Copy.bytes(source.newBytes))",
                    "\(source.fileCount) files · \(Copy.bytes(source.totalBytes)) total · \(Copy.bytes(source.newBytes)) added"))
            .foregroundStyle(.secondary)
        omissions(source.omissions, total: source.omissionTotalCount)
        HStack {
            Picker(Copy.t("比较对象", "Compare to"), selection: $target) {
                Text(Copy.t("当前目录", "Current folder")).tag(nil as UUID?)
                ForEach(versions.filter { $0.id != source.id }) { item in
                    Text(item.name + " · " + item.createdAt.formatted()).tag(Optional(item.id))
                }
            }
            Button(Copy.t("比较", "Compare")) {
                let other = versions.first { $0.id == target }
                preview = nil
                perform({ store in
                    if let other { return store.compare(source, to: other).changedItems }
                    return try store.compareWithCurrent(source).changedItems
                }) { changes = $0 }
            }.accessibilityIdentifier("project.versions.compare")
        }
        if let changes {
            if changes.isEmpty { Text(Copy.t("收录的文件一致", "Included files match")) }
            else {
                List(changes) { change in
                    HStack {
                        Text(change.change.title).foregroundStyle(.secondary)
                        Text(change.path).lineLimit(1).truncationMode(.middle).help(change.path)
                        Spacer()
                        if change.change == .modified {
                            Button(Copy.t("差异", "Diff")) { showDiff(change.path, source: source) }
                        }
                    }
                }.frame(minHeight: 76)
            }
        }
        if let preview {
            ScrollView([.horizontal, .vertical]) {
                Text(verbatim: preview).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }.frame(minHeight: 90, maxHeight: 180)
        }
        Spacer(minLength: 0)
        HStack {
            if let restored {
                Button(Copy.t("在访达中显示", "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([restored])
                }
            }
            Spacer()
            Button(Copy.t("恢复到新目录…", "Restore to new folder…")) { restore(source) }
                .accessibilityIdentifier("project.versions.restore")
        }
    }

    private func showDiff(_ path: String, source: MacProjectVersionManifest) {
        let other = versions.first { $0.id == target }
        perform({ store -> String? in
            if let other { return try store.diff(for: path, in: other, against: source) }
            return try store.diff(for: path, in: source)
        }) { diff in
            let label = other == nil ? Copy.t("当前目录 → 已保存版本", "Current folder → saved version") : path
            preview = label + "\n" + (diff ?? Copy.t("无法预览文本差异", "Text diff unavailable"))
        }
    }

    private func restore(_ source: MacProjectVersionManifest) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = Copy.t("选择父目录", "Choose parent folder")
        panel.message = Copy.t("在项目之外选择位置。将创建独立副本，原目录不变。",
                               "Choose a location outside the project. The original folder stays unchanged.")
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let path = parent.appendingPathComponent("Floe-\(source.id.uuidString.prefix(8))-\(UUID().uuidString.prefix(6))",
                                                 isDirectory: true)
        restored = nil
        perform({ try $0.restoreVersion(source, to: path) }) { _ in
            restored = path
            NSWorkspace.shared.activateFileViewerSelecting([path])
        }
    }
}

struct MacProjectVersionsButton: View {
    let id: UUID
    let root: URL
    @State private var show = false
    @State private var ledger: MacProjectRecoveryStore?
    @State private var failure: String?
    @State private var opening = false

    var body: some View {
        Button {
            opening = true
            Task { @MainActor in
                defer { opening = false }
                do {
                    ledger = try await Task.detached(priority: .utility) { [id, root] in
                        try MacTaskWriteHistory.open(root: root, id: id)
                    }.value
                    show = true
                } catch { failure = error.localizedDescription }
            }
        } label: { Image(systemName: "clock.arrow.circlepath") }
        .help(MacRecoveryText.t("项目版本", "Project versions"))
        .accessibilityLabel(MacRecoveryText.t("项目版本", "Project versions"))
        .accessibilityIdentifier("workspace.files.versions")
        .disabled(opening)
        .sheet(isPresented: $show) {
            if let ledger { MacProjectVersionsPanel(store: ledger) }
        }
        .alert(MacRecoveryText.t("无法打开项目版本", "Cannot open project versions"),
               isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }
}
