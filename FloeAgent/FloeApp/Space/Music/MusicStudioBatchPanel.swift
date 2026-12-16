// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UniformTypeIdentifiers
import FloeMusicCore

/// Studio 19 music chrome: multi-track selection, batch track/clip edits,
/// missing-asset relink and selected-track stem export above the existing
/// `MusicWorkbenchView`.
struct MusicStudioBatchBar: View {
    @Bindable var session: MusicProjectSession
    @State private var showingAssets = false
    @State private var showingStems = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    session.multipleTrackSelection.toggle()
                    if !session.multipleTrackSelection {
                        session.selectedTrackIDs = session.selectedTrack.map { [$0] } ?? []
                        session.selectedClipIDs = session.selectedClip.map { [$0] } ?? []
                    }
                } label: {
                    Image(systemName: session.multipleTrackSelection ? "checkmark.circle.fill" : "checklist")
                        .frame(width: 36, height: 36)
                }.buttonStyle(.bordered)
                    .accessibilityLabel(WorkbenchText.t("多选轨道", "Multi-select tracks"))
                    .accessibilityIdentifier("music.studio.multiSelect")

                Text(WorkbenchText.t("已选 \(session.batchTrackSet.count) 轨 · \(session.batchClipSet.count) 片段",
                                     "\(session.batchTrackSet.count) tracks · \(session.batchClipSet.count) clips"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Button(WorkbenchText.t("全选", "All")) { session.selectAllTracks() }.font(.caption).frame(minHeight: 36)
                Button(WorkbenchText.t("清除", "Clear")) { session.clearTrackSelection() }.font(.caption).frame(minHeight: 36)

                Divider().frame(height: 22)
                let tracks = session.document.tracks.filter { session.batchTrackSet.contains($0.id) }
                let anyUnmuted = tracks.contains { !$0.strip.muted }
                let anyUnsoloed = tracks.contains { !$0.strip.soloed }
                MusicIconButton(anyUnmuted ? "speaker.slash" : "speaker.wave.1",
                                anyUnmuted ? WorkbenchText.t("批量静音", "Mute selected") : WorkbenchText.t("取消静音", "Unmute selected")) {
                    Task { await session.applyBatchTrack(.setMuted(anyUnmuted)) }
                }.disabled(tracks.isEmpty || session.saving)
                    .accessibilityIdentifier("music.studio.batchMute")
                MusicIconButton(anyUnsoloed ? "headphones" : "headphones.slash",
                                anyUnsoloed ? WorkbenchText.t("批量独奏", "Solo selected") : WorkbenchText.t("取消独奏", "Unsolo selected")) {
                    Task { await session.applyBatchTrack(.setSoloed(anyUnsoloed)) }
                }.disabled(tracks.isEmpty || session.saving)
                    .accessibilityIdentifier("music.studio.batchSolo")
                Menu {
                    ForEach([0.25, 0.5, 0.7079, 1.0, 1.4125, 2.0], id: \.self) { gain in
                        Button("\(20 * log10(gain), specifier: "%+.0f") dB") {
                            Task { await session.applyBatchTrack(.setGain(gain)) }
                        }
                    }
                    Button(WorkbenchText.t("声像居中", "Center pan")) { Task { await session.applyBatchTrack(.setPan(0)) } }
                    Divider()
                    Button(WorkbenchText.t("删除所选轨道", "Delete selected tracks"), role: .destructive) {
                        Task { await session.applyBatchTrack(.remove) }
                    }
                } label: {
                    Label(WorkbenchText.t("轨道", "Tracks"), systemImage: "slider.horizontal.3").font(.caption).frame(minHeight: 36)
                }.disabled(tracks.isEmpty || session.saving)
                    .accessibilityIdentifier("music.studio.trackMenu")

                Divider().frame(height: 22)
                MusicIconButton("scissors", WorkbenchText.t("分割所选片段", "Split selected clips")) {
                    let sample = MusicSampleTime(Int64(session.playbackPosition * Double(session.document.tempoMap.sampleRate)))
                    Task { await session.applyBatchClip(.splitAt(sample)) }
                }.disabled(session.batchClipSet.isEmpty || session.saving)
                    .accessibilityIdentifier("music.studio.batchSplit")
                MusicIconButton("plus.square.on.square", WorkbenchText.t("复制所选片段", "Duplicate selected clips")) {
                    Task { await session.applyBatchClip(.duplicate) }
                }.disabled(session.batchClipSet.isEmpty || session.saving)
                MusicIconButton("trash", WorkbenchText.t("删除所选片段", "Delete selected clips")) {
                    Task { await session.applyBatchClip(.remove) }
                }.disabled(session.batchClipSet.isEmpty || session.saving)

                Divider().frame(height: 22)
                Button { showingAssets = true } label: {
                    Label(WorkbenchText.t("素材检查", "Assets"), systemImage: "folder.badge.gearshape").font(.caption).frame(minHeight: 36)
                }.buttonStyle(.bordered)
                    .accessibilityIdentifier("music.studio.assetsButton")
                Button { showingStems = true } label: {
                    Label(WorkbenchText.t("分轨导出", "Stem export"), systemImage: "square.stack.3d.up").font(.caption).frame(minHeight: 36)
                }.buttonStyle(.bordered)
                    .accessibilityIdentifier("music.studio.stemsButton")
            }.padding(.horizontal, 10).padding(.vertical, 4)
        }
        .background(Color(uiColor: .secondarySystemBackground))
        .overlay(alignment: .bottom) { Divider() }
        .sheet(isPresented: $showingAssets) { MusicStudioAssetSheet(session: session) }
        .sheet(isPresented: $showingStems) { MusicStudioStemExportSheet(session: session) }
    }
}

struct MusicStudioAssetSheet: View {
    @Bindable var session: MusicProjectSession
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [MusicProjectSession.AssetInspection] = []
    @State private var verifyHash = false
    @State private var loading = false
    @State private var relinkTarget: MusicAssetID?
    @State private var picking = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(WorkbenchText.t("校验 SHA-256", "Verify SHA-256"), isOn: $verifyHash)
                        .onChange(of: verifyHash) { _, _ in Task { await reload() } }
                    if rows.isEmpty && !loading {
                        Text(WorkbenchText.t("工程还没有素材。", "No assets in this project yet.")).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(rows) { row in
                        HStack(spacing: 10) {
                            Image(systemName: row.isAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(row.isAvailable ? .green : .orange)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.asset.name).font(.callout).lineLimit(1)
                                Text("\(row.asset.kind == .midiFile ? "MIDI" : "Audio") · rev \(row.asset.sourceRevision) · "
                                     + WorkbenchText.t("\(row.clipUses) 个片段引用", "\(row.clipUses) clips"))
                                    .font(.caption2).foregroundStyle(.secondary)
                                if !row.isAvailable {
                                    Text(WorkbenchText.t("素材缺失或校验不一致，请重新链接。", "Missing or checksum mismatch; relink required."))
                                        .font(.caption2).foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                            Button(WorkbenchText.t("重新链接", "Relink")) {
                                relinkTarget = row.id; picking = true
                            }.font(.caption).frame(minHeight: 36)
                                .accessibilityIdentifier("music.studio.relink.\(row.id.rawValue)")
                        }
                    }
                } header: {
                    Text(WorkbenchText.t("工程素材", "Project assets"))
                }
                if let diagnostic = session.diagnostic {
                    Section { Text(diagnostic).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
                }
            }
            .overlay { if loading { ProgressView() } }
            .navigationTitle(WorkbenchText.t("素材检查与重链接", "Asset inspection & relink"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(WorkbenchText.t("完成", "Done")) { dismiss() } } }
            .task { await reload() }
            .fileImporter(isPresented: $picking, allowedContentTypes: relinkTypes) { result in
                guard let target = relinkTarget else { return }
                relinkTarget = nil
                switch result {
                case .success(let url):
                    Task {
                        do { _ = try await session.relinkAsset(target, to: url); await reload() }
                        catch { session.diagnostic = error.localizedDescription }
                    }
                case .failure(let error): session.diagnostic = error.localizedDescription
                }
            }
        }.presentationDetents([.medium, .large])
    }

    private var relinkTypes: [UTType] {
        let asset = rows.first(where: { $0.id == relinkTarget })?.asset
        if asset?.kind == .midiFile { return [UTType(filenameExtension: "mid") ?? .data, UTType(filenameExtension: "midi") ?? .data] }
        return [.audio]
    }

    private func reload() async {
        loading = true
        rows = await session.inspectAssets(verifyHash: verifyHash)
        loading = false
    }
}

struct MusicStudioStemExportSheet: View {
    @Bindable var session: MusicProjectSession
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<MusicTrackID> = []
    @State private var plan: MusicStemExportPlan?
    @State private var exporting = false
    @State private var outputs: [URL] = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Button(WorkbenchText.t("全选", "All")) { selected = Set(populatedTracks.map(\.id)); Task { await refresh() } }.font(.caption)
                        Spacer()
                        Button(WorkbenchText.t("仅选当前多选", "Use selection")) { selected = session.batchTrackSet; Task { await refresh() } }.font(.caption)
                    }
                    ForEach(populatedTracks) { track in
                        Button {
                            if selected.contains(track.id) { selected.remove(track.id) } else { selected.insert(track.id) }
                            Task { await refresh() }
                        } label: {
                            HStack {
                                Image(systemName: selected.contains(track.id) ? "checkmark.circle.fill" : "circle")
                                Text(track.name).lineLimit(1)
                                Spacer()
                                Text("\(track.clips.count) " + WorkbenchText.t("片段", "clips")).font(.caption2).foregroundStyle(.secondary)
                            }.frame(minHeight: 36)
                        }.buttonStyle(.plain)
                    }
                } header: {
                    Text(WorkbenchText.t("选择要导出的轨道", "Tracks to export"))
                }

                if let plan {
                    Section(WorkbenchText.t("分轨预检", "Stem preflight")) {
                        LabeledContent(WorkbenchText.t("将生成", "Outputs"), value: "\(plan.documents.count) WAV")
                        LabeledContent(WorkbenchText.t("最长时长", "Max duration"), value: String(format: "%.2f s", plan.durationSeconds))
                        ForEach(plan.blockingIssues) { issue in
                            Label(issueText(issue), systemImage: "xmark.octagon.fill").font(.caption).foregroundStyle(.red)
                        }
                        ForEach(plan.warnings) { issue in
                            Label(issueText(issue), systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                        }
                    }
                }

                if !outputs.isEmpty {
                    Section(WorkbenchText.t("已生成分轨", "Rendered stems")) {
                        ForEach(outputs, id: \.self) { url in
                            ShareLink(item: url) { Label(url.lastPathComponent, systemImage: "square.and.arrow.up").lineLimit(2).frame(minHeight: 36) }
                        }
                        ShareLink(items: outputs) { Label(WorkbenchText.t("分享全部所选分轨", "Share all selected stems"), systemImage: "square.and.arrow.up.on.square") }
                    }
                }
                if let error {
                    Section { Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
                }
            }
            .navigationTitle(WorkbenchText.t("分轨导出", "Stem export"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(WorkbenchText.t("完成", "Done")) { dismiss() } } }
            .safeAreaInset(edge: .bottom) {
                Button {
                    Task { await export() }
                } label: {
                    if exporting { ProgressView().frame(maxWidth: .infinity, minHeight: 44) }
                    else { Label(WorkbenchText.t("导出所选分轨 (WAV)", "Export selected stems (WAV)"), systemImage: "square.and.arrow.down").frame(maxWidth: .infinity, minHeight: 44) }
                }.buttonStyle(.borderedProminent).padding()
                    .disabled(exporting || !(plan?.canExport ?? false))
                    .accessibilityIdentifier("music.studio.exportStems")
            }
            .task {
                selected = session.multipleTrackSelection && !session.batchTrackSet.isEmpty ? session.batchTrackSet : Set(populatedTracks.map(\.id))
                await refresh()
            }
            .onChange(of: session.document.revision) { _, _ in Task { await refresh() } }
        }.presentationDetents([.medium, .large])
    }

    private var populatedTracks: [MusicTrack] { session.document.tracks.filter { !$0.clips.isEmpty } }

    private func refresh() async {
        plan = try? await session.stemPreflight(trackIDs: selected)
        outputs = []
    }

    private func export() async {
        exporting = true; error = nil; outputs = []
        defer { exporting = false }
        do { outputs = try await session.renderStemsAndWait(trackIDs: selected) }
        catch { self.error = error.localizedDescription }
    }

    private func issueText(_ issue: MusicStemIssue) -> String {
        let name = session.document.tracks.first(where: { $0.id == issue.trackID })?.name ?? issue.trackID.rawValue
        switch issue.kind {
        case .emptyTrack: return WorkbenchText.t("\(name)：空轨道", "\(name): empty track")
        case .missingInstrument: return WorkbenchText.t("\(name)：缺少可渲染的合成音色", "\(name): missing renderable synth instrument")
        case .missingAsset: return WorkbenchText.t("\(name)：音频素材缺失，请先在素材检查中重新链接", "\(name): missing audio asset; relink in Assets first")
        case .mutedInMix: return WorkbenchText.t("\(name)：在总混音中处于静音/非独奏状态，分轨仍会导出其内容", "\(name): muted or unsoloed in the mix; its stem still renders")
        case .silentTrack: return WorkbenchText.t("\(name)：推子增益为 0", "\(name): fader gain is zero")
        case .mutedBus: return WorkbenchText.t("\(name)：输出总线已静音，分轨可能无声", "\(name): output bus is muted; stem may be silent")
        case .omittedAutomation: return WorkbenchText.t("\(name)：仅保留本轨音量自动化，其他自动化/总线独奏不应用于分轨", "\(name): only track-gain automation is rendered; other automation/bus solo is excluded")
        case .unsupportedController: return WorkbenchText.t("\(name)：包含离线渲染不支持的 MIDI 控制器", "\(name): unsupported MIDI controller")
        }
    }
}
#endif
