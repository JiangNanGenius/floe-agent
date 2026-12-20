// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UniformTypeIdentifiers
import FloeWorkbench

private func studioText(_ copy: StudioMediaCopy) -> String { WorkbenchText.t(copy.zh, copy.en) }

/// Studio 19 workbench chrome: adds layer/mask tools, before/after comparison,
/// missing-asset relink, batch clip edits and export preflight around the
/// existing `MediaV2Workspace` without replacing its canvas or timeline.
struct MediaV2WorkbenchChrome<Content: View>: View {
    @Bindable var session: MediaV2Session
    @ViewBuilder let content: () -> Content
    @State private var controller: MediaV2WorkbenchController?
    @State private var showingLayers = false
    @State private var showingCompare = false
    @State private var showingPreflight = false

    var body: some View {
        VStack(spacing: 0) {
            if let controller { studioBar(controller) }
            content()
        }
        .onAppear {
            if controller == nil {
                let value = MediaV2WorkbenchController(session: session)
                value.start()
                controller = value
            }
        }
        .onChange(of: session.document.revision) { _, _ in
            controller?.documentDidChange()
        }
        .sheet(isPresented: $showingLayers) {
            if let controller { MediaV2LayerMaskSheet(session: session, controller: controller) }
        }
        .sheet(isPresented: $showingCompare) {
            if let controller { MediaV2BeforeAfterSheet(session: session, controller: controller) }
        }
        .sheet(isPresented: $showingPreflight) {
            if let controller { MediaV2AssetPreflightSheet(session: session, controller: controller) }
        }
    }

    private func studioBar(_ controller: MediaV2WorkbenchController) -> some View {
        let missing = controller.assetStatuses.filter(\.isMissing).count
        return HStack(spacing: 8) {
            if session.project.kind == .image {
                Button { showingLayers = true } label: {
                    Label(WorkbenchText.t("图层与蒙版", "Layers & Masks"), systemImage: "square.3.layers.3d")
                        .font(.caption.weight(.medium)).frame(minHeight: 36)
                }.buttonStyle(.bordered)
                    .accessibilityIdentifier("media.studio.layersButton")
                Button { showingCompare = true } label: {
                    Label(WorkbenchText.t("前后对比", "Before / After"), systemImage: "rectangle.split.2x1")
                        .font(.caption.weight(.medium)).frame(minHeight: 36)
                }.buttonStyle(.bordered)
                    .accessibilityIdentifier("media.studio.compareButton")
            }
            if session.project.kind == .video || missing > 0 {
                Button { showingPreflight = true } label: {
                    HStack(spacing: 5) {
                        Label(session.project.kind == .video ? WorkbenchText.t("素材、批量与预检", "Assets, Batch & Preflight")
                                                           : WorkbenchText.t("素材检查", "Inspect assets"),
                              systemImage: missing > 0 ? "exclamationmark.triangle" : "checklist")
                        if missing > 0 {
                            Text("\(missing)").font(.caption2.weight(.bold)).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2).background(Color.orange, in: Capsule())
                        }
                    }.font(.caption.weight(.medium)).frame(minHeight: 36)
                }.buttonStyle(.bordered)
                    .tint(missing > 0 ? .orange : .accentColor)
                    .accessibilityIdentifier("media.studio.preflightButton")
            }
            if session.project.kind == .video, missing == 0, !session.hasUnappliedImageWarp, !session.hasPendingSubmissions {
                Label(WorkbenchText.t("素材就绪", "Assets ready"), systemImage: "checkmark.seal")
                    .font(.caption2).foregroundStyle(.green).lineLimit(1)
            }
            Spacer(minLength: 0)
            if controller.isWorking || session.hasPendingSubmissions {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Color(uiColor: .secondarySystemBackground))
        .overlay(alignment: .bottom) { Divider() }
    }
}

// MARK: - Before / after comparison

struct MediaV2BeforeAfterSheet: View {
    @Bindable var session: MediaV2Session
    @Bindable var controller: MediaV2WorkbenchController
    @Environment(\.dismiss) private var dismiss
    @State private var split: CGFloat = 0.5
    @State private var holdingOriginal = false
    @State private var currentImage: CGImage?

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker(WorkbenchText.t("对比方式", "Comparison mode"), selection: $controller.comparisonMode) {
                    Text(WorkbenchText.t("分屏", "Split")).tag(MediaComparisonMode.split)
                    Text(WorkbenchText.t("按住看原图", "Hold")).tag(MediaComparisonMode.holdOriginal)
                    Text(WorkbenchText.t("并排", "Side by Side")).tag(MediaComparisonMode.sideBySide)
                }.pickerStyle(.segmented).padding(.horizontal)
                .onChange(of: controller.comparisonMode) { _, mode in controller.setComparisonMode(mode) }

                GeometryReader { geometry in
                    let canvas = session.document.canvas ?? .init(width: 1600, height: 1200)
                    let scale = min(geometry.size.width / CGFloat(canvas.width), geometry.size.height / CGFloat(canvas.height))
                    let size = CGSize(width: CGFloat(canvas.width) * scale, height: CGFloat(canvas.height) * scale)
                    ZStack {
                        CheckerboardBackground()
                        if controller.isRenderingBefore && controller.beforeImage == nil {
                            ProgressView(WorkbenchText.t("正在渲染基准版本…", "Rendering baseline…"))
                        } else {
                            switch controller.comparisonMode {
                            case .split: splitView(size: size)
                            case .holdOriginal: holdView(size: size)
                            case .sideBySide: sideBySideView(size: size)
                            case .off: splitView(size: size)
                            }
                        }
                    }.frame(width: geometry.size.width, height: geometry.size.height)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8)).padding(.horizontal)

                HStack(spacing: 12) {
                    if let baseline = controller.baselineProject {
                        Text(WorkbenchText.t("基准版本", "Baseline") + " r\(baseline.prepared?.revision ?? baseline.revision)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(WorkbenchText.t("以当前版本为基准", "Use current as baseline")) {
                        controller.resetBaselineToCurrent()
                    }.font(.caption).frame(minHeight: 36)
                        .accessibilityIdentifier("media.studio.compare.resetBaseline")
                }.padding(.horizontal)
            }.padding(.vertical, 8)
            .navigationTitle(WorkbenchText.t("前后对比", "Before / After"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(WorkbenchText.t("完成", "Done")) { dismiss() } } }
            .task {
                controller.setComparisonMode(controller.comparisonMode == .off ? .split : controller.comparisonMode)
                if let preview = session.preview { currentImage = preview }
                else if let canvas = session.document.canvas {
                    let project = session.project, renderer = session.imageRenderer
                    let urls = (try? session.resolvedAssets()) ?? [:]
                    currentImage = try? await renderer.render(project: project, canvas: .init(width: canvas.width, height: canvas.height),
                                                              resolveAsset: { urls[$0] }, previewMaxEdge: 2048)
                }
            }
        }
    }

    private func fittedImage(_ image: CGImage?, size: CGSize) -> some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
            } else {
                Color.clear
            }
        }.frame(width: size.width, height: size.height)
    }

    private func splitView(size: CGSize) -> some View {
        ZStack(alignment: .leading) {
            fittedImage(currentImage, size: size)
            fittedImage(controller.beforeImage, size: size)
                .mask(alignment: .leading) {
                    Rectangle().frame(width: max(0, size.width * split))
                }
            Rectangle().fill(Color.accentColor).frame(width: 2, height: size.height)
                .offset(x: size.width * split - 1)
                .overlay {
                    Image(systemName: "chevron.left.chevron.right")
                        .font(.caption.weight(.bold)).foregroundStyle(.white)
                        .frame(width: 36, height: 36).background(Color.accentColor, in: Circle())
                        .offset(x: size.width * split)
                }
            VStack {
                HStack {
                    Text(WorkbenchText.t("原图", "Before")).font(.caption2.weight(.semibold)).padding(6).background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                    Text(WorkbenchText.t("当前", "After")).font(.caption2.weight(.semibold)).padding(6).background(.ultraThinMaterial, in: Capsule())
                }.padding(8)
                Spacer()
            }.frame(width: size.width, height: size.height)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            split = min(1, max(0, value.location.x / max(1, size.width)))
        })
        .accessibilityIdentifier("media.studio.compare.split")
    }

    private func holdView(size: CGSize) -> some View {
        VStack(spacing: 10) {
            fittedImage(holdingOriginal ? controller.beforeImage : currentImage, size: CGSize(width: size.width, height: max(80, size.height - 54)))
            Text(holdingOriginal ? WorkbenchText.t("正在显示原图", "Showing original") : WorkbenchText.t("当前效果", "Current result"))
                .font(.caption).foregroundStyle(.secondary)
            Label(WorkbenchText.t("按住查看原图", "Hold to view original"), systemImage: "eye")
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.white)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { _ in holdingOriginal = true }.onEnded { _ in holdingOriginal = false })
                .accessibilityIdentifier("media.studio.compare.hold")
                .accessibilityAddTraits(.isButton)
        }.frame(width: size.width)
    }

    private func sideBySideView(size: CGSize) -> some View {
        let half = CGSize(width: size.width / 2 - 6, height: max(60, size.height - 26))
        return HStack(spacing: 12) {
            VStack(spacing: 6) {
                Text(WorkbenchText.t("原图", "Before")).font(.caption).foregroundStyle(.secondary)
                CheckerboardBackground().overlay { fittedImage(controller.beforeImage, size: half) }.frame(width: half.width, height: half.height).clipShape(RoundedRectangle(cornerRadius: 6))
            }
            VStack(spacing: 6) {
                Text(WorkbenchText.t("当前", "After")).font(.caption).foregroundStyle(.secondary)
                CheckerboardBackground().overlay { fittedImage(currentImage, size: half) }.frame(width: half.width, height: half.height).clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }.frame(width: size.width, height: size.height)
    }
}

// MARK: - Layers and masks

struct MediaV2LayerMaskSheet: View {
    @Bindable var session: MediaV2Session
    @Bindable var controller: MediaV2WorkbenchController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Toggle(WorkbenchText.t("多选图层", "Multi-select"), isOn: $session.multipleLayerSelection)
                            .onChange(of: session.multipleLayerSelection) { _, on in
                                session.selectedLayerIDs = on ? (session.selectedLayerID.map { [$0] } ?? []) : []
                                controller.persistSelection()
                            }
                        Spacer()
                        Button(WorkbenchText.t("编组", "Group")) { Task { await controller.groupSelectedLayers() } }
                            .disabled(controller.selectedLayerSet.isEmpty || session.saving)
                            .accessibilityIdentifier("media.studio.group")
                        Button(WorkbenchText.t("合并", "Merge")) {
                            var input = MediaV2ToolInput(); input.objectIDs = Array(controller.selectedLayerSet); input.expectedRevision = session.document.revision
                            Task { try? await session.performTool("image.merge-layer", input: input) }
                        }.disabled(controller.selectedLayerSet.count < 2 || session.saving)
                    }
                }
                Section(WorkbenchText.t("图层", "Layers")) {
                    ForEach(session.document.layers.reversed()) { layer in
                        if isVisibleInTree(layer) { layerRow(layer) }
                    }
                }
                if let layer = session.selectedLayer {
                    maskSection(layer)
                }
            }
            .navigationTitle(WorkbenchText.t("图层与蒙版", "Layers & Masks"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(WorkbenchText.t("完成", "Done")) { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }

    private func isVisibleInTree(_ layer: MediaPreparedLayer) -> Bool {
        var parent = layer.parentID
        while let id = parent, let group = session.document.layer(id) {
            if !controller.expandedGroupIDs.contains(id) { return false }
            parent = group.parentID
        }
        return true
    }

    private func depth(of layer: MediaPreparedLayer) -> Int {
        var value = 0, parent = layer.parentID
        while let id = parent, let group = session.document.layer(id) { value += 1; parent = group.parentID }
        return value
    }

    private func layerRow(_ layer: MediaPreparedLayer) -> some View {
        let selected = session.multipleLayerSelection ? session.selectedLayerIDs.contains(layer.id) : session.selectedLayerID == layer.id
        return HStack(spacing: 8) {
            if layer.contentKind == .group {
                Button { controller.toggleGroupExpanded(layer.id) } label: {
                    Image(systemName: controller.expandedGroupIDs.contains(layer.id) ? "chevron.down" : "chevron.right")
                        .frame(width: 24, height: 32)
                }.buttonStyle(.plain)
            }
            Button { controller.selectLayer(layer, extending: session.multipleLayerSelection) } label: {
                HStack(spacing: 8) {
                    if session.multipleLayerSelection {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    }
                    Image(systemName: layer.contentKind == .group ? "folder" : layer.contentKind == .text ? "character.cursor.ibeam"
                        : layer.contentKind == .strokes ? "paintbrush" : layer.contentKind == .adjustment ? "slider.horizontal.3" : "photo")
                    Text(layer.name).lineLimit(1)
                    if layer.mask != nil { Image(systemName: "mask").font(.caption2).foregroundStyle(.secondary) }
                    if layer.clip != nil { Image(systemName: "arrow.down.to.line").font(.caption2).foregroundStyle(.secondary) }
                    if layer.isLocked { Image(systemName: "lock.fill").font(.caption2) }
                    Spacer(minLength: 0)
                }.frame(minHeight: 40)
            }.buttonStyle(.plain)
            Button { session.toggleLayerVisibility(layer) } label: {
                Image(systemName: layer.isVisible ? "eye" : "eye.slash").frame(width: 36, height: 36)
            }.buttonStyle(.plain)
        }
        .padding(.leading, CGFloat(depth(of: layer)) * 14)
        .listRowBackground(selected ? Color.accentColor.opacity(0.12) : Color.clear)
        .swipeActions(edge: .trailing) {
            if layer.contentKind == .group {
                Button(WorkbenchText.t("取消编组", "Ungroup")) { Task { await controller.ungroup(layer) } }.tint(.blue)
            }
            Button(WorkbenchText.t("复制", "Duplicate")) {
                var input = MediaV2ToolInput(); input.objectID = layer.id; input.expectedRevision = session.document.revision
                Task { try? await session.performTool("image.duplicate-layer", input: input) }
            }.tint(.gray)
        }
    }

    @ViewBuilder private func maskSection(_ layer: MediaPreparedLayer) -> some View {
        Section(WorkbenchText.t("蒙版与剪贴 · ", "Mask & Clipping · ") + layer.name) {
            Button {
                Task { await controller.applySelectionAsMask() }
            } label: {
                Label(session.selection?.bitmap != nil
                      ? WorkbenchText.t("将像素选区存为无损蒙版", "Save pixel selection as non-destructive mask")
                      : WorkbenchText.t("将选区应用为图层蒙版", "Apply selection as layer mask"),
                      systemImage: "selection.pin.in.out")
            }.disabled(session.selection == nil || layer.isLocked || session.saving)
                .accessibilityIdentifier("media.studio.applyMask")

            if let clip = layer.clip {
                HStack {
                    Text(WorkbenchText.t("已剪贴到下方图层", "Clipped to layer below")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(WorkbenchText.t("解除", "Release")) {
                        session.submit([.setLayerClip(id: layer.id, expectedRevision: layer.revision, clip: nil)])
                    }
                }
            } else {
                Button(WorkbenchText.t("剪贴到下方图层", "Clip to layer below")) {
                    let siblings = session.document.layers.filter { $0.parentID == layer.parentID }
                    if let index = siblings.firstIndex(where: { $0.id == layer.id }), index > 0 {
                        let base = siblings[index - 1]
                        session.submit([.setLayerClip(id: layer.id, expectedRevision: layer.revision, clip: .init(baseLayerID: base.id))])
                    }
                }.disabled(layer.isLocked)
            }

            if let mask = layer.mask {
                Toggle(WorkbenchText.t("启用蒙版", "Enable mask"), isOn: Binding(
                    get: { mask.isEnabled }, set: { controller.setMaskEnabled($0, on: layer.id) }))
                Toggle(WorkbenchText.t("反转蒙版", "Invert mask"), isOn: Binding(
                    get: { mask.isInverted }, set: { controller.setMaskEnabled(mask.isEnabled, inverted: $0, on: layer.id) }))
                if !mask.strokes.isEmpty || mask.featherStrokes?.isEmpty == false {
                    Button(WorkbenchText.t("清除画笔擦除与羽化", "Clear painted strokes & feather")) {
                        controller.clearMaskStrokes(on: layer.id)
                    }
                }
                Menu(WorkbenchText.t("从其他图层复制蒙版", "Copy mask from layer…")) {
                    ForEach(session.document.layers.filter { $0.id != layer.id && $0.mask != nil }) { source in
                        Button(source.name) { Task { await controller.copyMask(from: source.id, to: layer.id) } }
                    }
                }.disabled(!session.document.layers.contains { $0.id != layer.id && $0.mask != nil })
                Button(WorkbenchText.t("移除蒙版", "Remove mask"), role: .destructive) {
                    session.submit([.setLayerMask(id: layer.id, expectedRevision: layer.revision, mask: nil)])
                }.disabled(layer.isLocked)
            } else {
                Text(WorkbenchText.t("尚未添加蒙版。建立选区后可保存为无损蒙版，不会栅格化文字或笔迹。",
                                      "No mask yet. Apply a selection to keep text and strokes editable."))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }.disabled(session.saving)
    }
}

// MARK: - Assets, batch clips & export preflight

struct MediaV2AssetPreflightSheet: View {
    @Bindable var session: MediaV2Session
    @Bindable var controller: MediaV2WorkbenchController
    @Environment(\.dismiss) private var dismiss
    @State private var relinkTarget: MediaAssetReference?
    @State private var pickingRelink = false
    @State private var report: MediaExportPreflightReport?

    var body: some View {
        NavigationStack {
            List {
                if let report {
                    Section(WorkbenchText.t("导出预检", "Export preflight")) {
                        LabeledContent(WorkbenchText.t("画面片段", "Visual clips"), value: "\(report.visibleVideoClips)")
                        if session.project.kind == .video {
                            LabeledContent(WorkbenchText.t("有声片段", "Audible clips"), value: "\(report.audibleClips)")
                            LabeledContent(WorkbenchText.t("字幕片段", "Captions"), value: "\(report.captionClips)")
                            LabeledContent(WorkbenchText.t("总时长", "Duration"), value: String(format: "%.2f s", report.durationSeconds))
                        }
                        HStack {
                            Label(WorkbenchText.t("阻断问题", "Blocking"), systemImage: report.blockingIssues.isEmpty ? "checkmark.circle" : "xmark.octagon")
                                .foregroundStyle(report.blockingIssues.isEmpty ? .green : .red)
                            Spacer(); Text("\(report.blockingIssues.count)").monospacedDigit()
                        }
                        if !report.warnings.isEmpty {
                            Label(WorkbenchText.t("提醒", "Warnings") + " \(report.warnings.count)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                    }
                    if !report.issues.isEmpty {
                        Section(WorkbenchText.t("检查结果", "Findings")) {
                            ForEach(report.issues) { issue in
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: issue.severity == .blocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                                        .foregroundStyle(issue.severity == .blocking ? .red : .orange)
                                    Text(studioText(issue.copy)).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                                    if let assetID = issue.assetID, let asset = session.document.asset(assetID) {
                                        Button(WorkbenchText.t("重新链接", "Relink")) { beginRelink(asset) }
                                            .font(.caption).frame(minHeight: 32)
                                            .disabled(controller.isWorking || session.saving)
                                            .accessibilityIdentifier("media.studio.relink.\(assetID.uuidString)")
                                    }
                                }
                            }
                        }
                    }
                }

                if let notice = controller.relinkNotice {
                    Section {
                        Label(notice, systemImage: "arrow.triangle.2.circlepath")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("media.studio.relinkNotice")
                    }
                }

                Section {
                    Toggle(WorkbenchText.t("深度检查素材内容", "Deep-check asset contents"), isOn: Binding(
                        get: { controller.verifyHashes },
                        set: { controller.refreshAssets(verify: $0); refreshReport() }))
                    ForEach(controller.assetStatuses) { status in
                        HStack(spacing: 8) {
                            Image(systemName: statusIcon(status.availability)).foregroundStyle(status.isMissing ? .orange : .green)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(status.asset.originalName).font(.callout).lineLimit(1)
                                Text("\(status.asset.kind.rawValue) · \(ByteCountFormatter.string(fromByteCount: status.actualBytes ?? status.asset.byteCount ?? 0, countStyle: .file)) · "
                                     + WorkbenchText.t("\(status.uses.count) 处引用", "\(status.uses.count) uses"))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(WorkbenchText.t("重新链接", "Relink")) { beginRelink(status.asset) }
                                .font(.caption).frame(minHeight: 36)
                                .disabled(controller.isWorking || session.saving)
                                .accessibilityIdentifier("media.studio.assetRelink.\(status.id.uuidString)")
                        }
                    }
                } header: {
                    HStack {
                        Text(WorkbenchText.t("工程素材", "Project assets"))
                        Spacer()
                        Button(WorkbenchText.t("重新读取", "Reload")) {
                            Task { await controller.reloadAssets(); refreshReport() }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .frame(minHeight: 28)
                        .disabled(controller.isWorking || session.saving)
                        .accessibilityIdentifier("media.studio.reloadAssets")
                    }
                }

                if session.project.kind == .video {
                    Section(WorkbenchText.t("批量片段编辑", "Batch clip editing")) {
                        HStack {
                            Text(WorkbenchText.t("已选 \(controller.selectedClipSet.count) 个片段", "\(controller.selectedClipSet.count) clips selected"))
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button(WorkbenchText.t("全选", "All")) {
                                session.selectedClipIDs = Set(session.document.trackGraph.tracks.flatMap(\.clips).map(\.id))
                                session.selectedClipID = session.selectedClipIDs.first
                                session.multipleClipSelection = session.selectedClipIDs.count > 1
                            }.font(.caption)
                            Button(WorkbenchText.t("清除", "Clear")) {
                                session.selectedClipIDs = []; session.selectedClipID = nil; session.multipleClipSelection = false
                            }.font(.caption)
                        }
                        Button(WorkbenchText.t("在播放头处分割所选片段", "Split selected clips at playhead")) {
                            Task { await controller.applyBatchClip(.splitAtPlayhead(session.playhead)); refreshReport() }
                        }.disabled(controller.selectedClipSet.isEmpty || session.saving)
                            .accessibilityIdentifier("media.studio.batchSplit")
                        HStack {
                            Button(WorkbenchText.t("静音", "Mute")) { Task { await controller.applyBatchClip(.setMuted(true)); refreshReport() } }
                            Spacer()
                            Button(WorkbenchText.t("取消静音", "Unmute")) { Task { await controller.applyBatchClip(.setMuted(false)); refreshReport() } }
                        }.disabled(controller.selectedClipSet.isEmpty || session.saving)
                        Menu(WorkbenchText.t("设置速度", "Set speed")) {
                            ForEach([0.5, 1.0, 1.5, 2.0, 4.0], id: \.self) { speed in
                                Button("\(speed, specifier: "%.1f")×") { Task { await controller.applyBatchClip(.setSpeed(speed)); refreshReport() } }
                            }
                        }.disabled(controller.selectedClipSet.isEmpty || session.saving)
                        Button(WorkbenchText.t("删除所选片段", "Delete selected clips"), role: .destructive) {
                            Task { await controller.applyBatchClip(.remove); refreshReport() }
                        }.disabled(controller.selectedClipSet.isEmpty || session.saving)
                    }
                }

                if let diagnostic = session.diagnostic {
                    Section { Text(diagnostic).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
                }
            }
            .navigationTitle(session.project.kind == .video ? WorkbenchText.t("素材、批量与预检", "Assets, Batch & Preflight")
                                                          : WorkbenchText.t("素材检查", "Asset inspection"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(WorkbenchText.t("完成", "Done")) { dismiss() } }
                if session.project.kind == .video {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(WorkbenchText.t("导出 MP4", "Export MP4")) {
                            let current = controller.preflight()
                            report = current
                            guard current.canExport else { return }
                            session.export(); dismiss()
                        }.disabled(!(report?.canExport ?? controller.preflight().canExport) || session.rendering)
                            .accessibilityIdentifier("media.studio.exportMP4")
                    }
                }
            }
            .fileImporter(isPresented: $pickingRelink, allowedContentTypes: relinkTypes) { result in
                guard let target = relinkTarget else { return }
                relinkTarget = nil
                switch result {
                case .success(let url):
                    Task {
                        do { try await controller.relink(asset: target, to: url) }
                        catch { session.diagnostic = error.localizedDescription }
                        refreshReport()
                    }
                case .failure(let error):
                    session.diagnostic = error.localizedDescription
                    refreshReport()
                }
            }
            .onAppear {
                controller.start()
                controller.refreshAssets()
                refreshReport()
            }
            .onChange(of: session.document.revision) { _, _ in
                controller.refreshAssets()
                refreshReport()
            }
        }.presentationDetents([.medium, .large])
    }

    private var relinkTypes: [UTType] {
        switch relinkTarget?.kind {
        case .image: return [.image]
        case .audio: return [.audio]
        case .video: return [.movie, .video]
        case nil: return [.image, .audio, .movie]
        }
    }

    private func beginRelink(_ asset: MediaAssetReference) {
        relinkTarget = asset; pickingRelink = true
    }

    private func refreshReport() {
        report = controller.preflight()
    }

    private func statusIcon(_ status: MediaAssetAvailability) -> String {
        switch status {
        case .available: return "checkmark.circle.fill"
        case .missing: return "questionmark.folder.fill"
        case .outsideRoot: return "lock.slash"
        case .notRegularFile: return "doc.badge.gearshape"
        case .sizeMismatch, .hashMismatch: return "exclamationmark.triangle.fill"
        }
    }
}
#endif
