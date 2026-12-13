// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeBiologyCore

/// One searchable navigator for project datasets and analysis history, shared
/// by the wide sidebar and the compact popover/sheet. Reuses the existing
/// selection, rename, delete and run-viewing actions.
struct BiologyMaterialsNavigator:View {
    @Bindable var model:BiologyWorkbenchModel
    var compact:Bool
    var onSelectRun:(UUID)->Void
    var onRename:(BiologyAsset)->Void
    var onDelete:(BiologyAsset)->Void
    var onChosen:(()->Void)?=nil
    @State private var query=""

    private var assets:[BiologyAsset] {model.project?.assets ?? []}
    private var runs:[BiologyRun] {(model.project?.runs ?? []).reversed()}
    private var results:BiologyMaterialResults {
        BiologyNavigation.filter(assets:assets,runs:runs,query:query,
            kindLabel:{BiologyLabels.kind($0)},
            methodLabel:{BiologyLabels.method($0)},
            statusLabel:{BiologyLabels.status($0)})
    }
    var body:some View {
        if compact {
            NavigationStack {
                list
                    .navigationTitle(biologyText("Research materials","研究资料"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar{ToolbarItem(placement:.confirmationAction){Button(biologyText("Done","完成")){onChosen?()}.accessibilityIdentifier("biology.closeMaterials")}}
            }
        } else {
            list.listStyle(.sidebar)
        }
    }
    @ViewBuilder private var list:some View {
        let selection:Binding<UUID?>=$model.selectedID
        if compact {
            List {sections}
                .searchable(text:$query,prompt:biologyText("Find datasets or results","查找数据或结果"))
        } else if assets.isEmpty && runs.isEmpty && query.isEmpty {
            List { sections }
        } else {
            List(selection:selection) {sections}
                .searchable(text:$query,prompt:biologyText("Find datasets or results","查找数据或结果"))
        }
    }
    @ViewBuilder private var sections:some View {
        let results = self.results
        Section(biologyText("Research materials","研究资料")) {
            ForEach(results.assets){a in
                if compact {
                    Button {model.selectedID=a.id;onChosen?()}label:{assetLabel(a,showsCheckmark:true)}
                        .buttonStyle(.plain).frame(minHeight:44)
                        .accessibilityIdentifier(identifier(for:a))
                        .contextMenu{assetActions(a)}
                } else {
                    assetLabel(a,showsCheckmark:false).tag(a.id).frame(minHeight:44)
                        .accessibilityIdentifier(identifier(for:a))
                        .contextMenu{assetActions(a)}
                }
            }
            if assets.isEmpty && query.isEmpty {
                Text(biologyText("No datasets in this project yet.","项目中还没有数据。"))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        if !results.runs.isEmpty {
            Section(biologyText("Analysis history","分析历史")) {
                ForEach(results.runs){r in
                    Button {onSelectRun(r.id);onChosen?()}label:{runLabel(r)}
                        .buttonStyle(.plain).frame(minHeight:44)
                        .accessibilityIdentifier("biology.run."+r.id.uuidString)
                }
            }
        }
        if !BiologyNavigation.normalized(query).isEmpty && results.isEmpty {
            ContentUnavailableView(biologyText("No matching datasets or results","没有匹配的数据或结果"),systemImage:"magnifyingglass",description:Text(query))
                Button(biologyText("Clear search","清除搜索")) { query = "" }
                    .frame(minHeight:44)
                .listRowBackground(Color.clear)
        }
    }
    private func identifier(for a:BiologyAsset)->String {
        a.kind == .externalDataset ? "biology.assetFormat."+a.originalFormat:"biology.asset."+a.kind.rawValue
    }
    private func subtitle(for a:BiologyAsset)->String {
        let kind=BiologyLabels.kind(a.kind),format=a.originalFormat.uppercased()
        guard !format.isEmpty,(format != "JSON" || a.kind == .externalDataset) else {return kind}
        return kind+" · "+format
    }
    @ViewBuilder private func assetLabel(_ a:BiologyAsset,showsCheckmark:Bool)->some View {
        let label=Label {
            VStack(alignment:.leading,spacing:3) {
                Text(a.title).lineLimit(2)
                Text(subtitle(for:a)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        } icon:{Image(systemName:BiologyLabels.icon(a.kind))}
        if showsCheckmark {
            HStack(spacing:8) {
                label
                if model.selectedID==a.id {
                    Spacer(minLength:4)
                    Image(systemName:"checkmark").font(.caption.weight(.semibold)).foregroundStyle(.tint)
                }
            }.contentShape(Rectangle())
        } else {label}
    }
    private func runLabel(_ r:BiologyRun)->some View {
        let source=model.project?.assets.first{$0.id==r.assetID}
        let detail=[source?.title,BiologyLabels.status(r.status)].compactMap{$0}.joined(separator:" · ")
        return HStack(spacing:8) {
            Label {
                VStack(alignment:.leading,spacing:3) {
                    Text(BiologyLabels.method(r.method)).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            } icon:{Image(systemName:r.status == .succeeded ? "checkmark.circle":r.isActive ? "hourglass":"exclamationmark.circle")}
            if compact && model.selectedRunID==r.id {
                Spacer(minLength:4)
                Image(systemName:"checkmark").font(.caption.weight(.semibold)).foregroundStyle(.tint)
            }
        }.contentShape(Rectangle())
    }
    @ViewBuilder private func assetActions(_ a:BiologyAsset)->some View {
        Button(biologyText("Rename","重命名"),systemImage:"pencil"){onRename(a)}.accessibilityIdentifier("biology.renameAsset")
        Button(biologyText("Delete","删除"),systemImage:"trash",role:.destructive){onDelete(a)}.accessibilityIdentifier("biology.deleteAsset")
    }
}
#endif
