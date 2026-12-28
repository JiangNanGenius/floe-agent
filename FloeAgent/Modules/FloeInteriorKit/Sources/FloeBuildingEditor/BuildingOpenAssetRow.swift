// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD
import FloeBuildingProject
import FloeBuildingResources
import FloeInteriorCore

struct BuildingOpenAssetRow: View {
    @Environment(\.locale) private var locale
    let item: BuildingOpenAsset
    let installed: Bool
    private var chinese: Bool { locale.language.languageCode?.identifier == "zh" }
    private var dimensions: String {
        let values = item.dimensions
        let sizes = item.isModel ? [values.x,values.y,values.z] : [values.x,values.y]
        return sizes.map { String(Int($0.rounded())) }.joined(separator: " × ") + " mm"
    }
    var body: some View {
        HStack(spacing: 12) {
            if let preview = BuildingResourceCatalog.openAssetPreview(item.id) {
                Image(uiImage: preview).resizable().scaledToFit()
                    .frame(width: 64, height: 56).clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name(chinese: chinese)).foregroundStyle(.primary)
                if item.baseColor != nil {
                    Text(chinese ? "含贴图" : "Textured").font(.caption).foregroundStyle(.secondary)
                }
                Text(dimensions).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            if !installed {
                VStack {
                    Image(systemName: "arrow.down.circle")
                    Text(ByteCountFormatter.string(fromByteCount: Int64(item.downloadSize), countStyle: .file))
                        .font(.caption2)
                }
            } else {
                Image(systemName: item.isModel ? "checkmark.circle" : "paintroller")
            }
        }.contentShape(Rectangle())
    }
}

struct BuildingWallTextureTarget: Identifiable {
    enum Destination {
        case wall(BuildingWallSnapshot.Wall, InteriorWallSide)
        case floor(CADBuildingElement)
    }
    let destination: Destination
    let snapshot: BuildingWallSnapshot
    let mount: UUID
    var id: UUID {
        switch destination {
        case .wall(let wall, _): wall.id
        case .floor(let surface): surface.id
        }
    }
    var isFloor: Bool {
        if case .floor = destination { return true }
        return false
    }
    func title(_ chinese: Bool) -> String {
        switch destination {
        case .floor(let surface): surface.name + (chinese ? " · 地面" : " · Floor")
        case .wall(let wall, let side):
            wall.name + " · " + (side == .left ? (chinese ? "左饰面" : "Left face") : (chinese ? "右饰面" : "Right face"))
        }
    }
    init(wall: BuildingWallSnapshot.Wall, side: InteriorWallSide, snapshot: BuildingWallSnapshot, mount: UUID) {
        self.destination = .wall(wall, side)
        self.snapshot = snapshot
        self.mount = mount
    }
    init(floor: CADBuildingElement, snapshot: BuildingWallSnapshot, mount: UUID) {
        self.destination = .floor(floor)
        self.snapshot = snapshot
        self.mount = mount
    }

    @MainActor
    func apply(_ item: BuildingOpenAsset, to project: BuildingEditorProjectSession,
               workspace: BuildingFurnitureWorkspace) throws {
        guard !item.isModel, project.mountID == mount, project.projectID == snapshot.recordsProjectID,
              project.furniture === workspace, !project.closed else { throw BuildingEditorProjectError.closed }
        workspace.applySurface(item) { [weak project, weak workspace] in
            guard let project, let workspace, project.mountID == mount, project.furniture === workspace,
                  !project.closed else { throw BuildingEditorProjectError.closed }
            try Task.checkCancellation()
            switch destination {
            case .wall(_, let side):
                try await project.applyWallCommand(
                    .setFinish(wallID: id, side: side, finishID: item.assetID),
                    expectedChangeCount: snapshot.changeCount, expectedWallRevision: snapshot.wallRevision)
            case .floor(let floor):
                try await project.applyFloorTile(item, to: floor, mount: mount, snapshot: snapshot, workspace: workspace)
            }
            // Reselecting the same swatch can restore an older project's missing image.
            if project.published?.record.files.contains(where: {
                $0.section == .assetResources && $0.relativePath == item.tileFile && $0.sha256 == item.pin.hash
            }) != true { project.stateChanged = true }
        }
    }
}

struct BuildingWallTexturePicker: View {
    let target: BuildingWallTextureTarget
    let project: BuildingEditorProjectSession
    let workspace: BuildingFurnitureWorkspace
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var waiting = false
    private func text(_ zh: String, _ en: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? zh : en
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(BuildingOpenAsset.allCases.filter { !$0.isModel && $0.matches(search) }) { item in
                        Button {
                            waiting = true
                            do { try target.apply(item, to: project, workspace: workspace) }
                            catch { workspace.errorDetails = error.localizedDescription }
                        } label: {
                            BuildingOpenAssetRow(item: item, installed: workspace.surfaceTiles[item.assetID] != nil)
                        }
                        .disabled(workspace.busy || project.busy)
                        .accessibilityIdentifier("building.surface." + item.id)
                    }
                } header: {
                    Text(target.title(locale.language.languageCode?.identifier == "zh"))
                } footer: {
                    Text(text("Poly Haven · CC0。点按应用，首次使用自动下载。", "Poly Haven · CC0. Tap to apply. Downloads on first use."))
                }
                if waiting && workspace.busy {
                    ProgressView(text("正在获取贴图…", "Getting texture…"), value: workspace.surfaceProgress)
                } else if waiting, let error = workspace.errorDetails {
                    Text(text("未应用。请重试或重新选择表面。", "Not applied. Retry or select the surface again."))
                    DisclosureGroup(text("详细信息", "Details")) { Text(error) }
                }
            }
            .navigationTitle(target.isFloor ? text("地面贴图", "Floor textures") : text("墙面贴图", "Wall textures"))
            .searchable(text: $search, prompt: text("搜索贴图", "Search textures"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(text("取消","Cancel")) {
                        if waiting && workspace.busy { workspace.cancel() }
                        dismiss()
                    }
                }
            }
            .interactiveDismissDisabled(waiting && workspace.busy)
            .onChange(of: workspace.busy) { _, busy in
                if waiting && !busy && workspace.errorDetails == nil { dismiss() }
            }
        }
    }
}
#endif
