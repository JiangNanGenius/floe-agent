import SwiftUI
import FloeChemistryCore

extension ToolbarItemPlacement {
    static var chemistryLeading: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .automatic
        #endif
    }
    static var chemistryTrailing: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .primaryAction
        #endif
    }
}

struct ChemistryDrawerSearchable: ViewModifier {
    @Binding var text: String
    let prompt: String
    func body(content: Content) -> some View {
        #if os(iOS)
        content.searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: prompt)
        #else
        content.searchable(text: $text, prompt: prompt)
        #endif
    }
}

struct ChemistryOptionalNavigationTitle: ViewModifier {
    let title: String
    let isEnabled: Bool
    func body(content: Content) -> some View {
        if isEnabled {
            content.navigationTitle(title)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
        } else {
            content
        }
    }
}

struct ChemistryObjectLabel: View {
    let object: ChemicalObject
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: chemistryObjectSymbol(object.kind)).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(object.title).lineLimit(2)
                Text(object.displaySummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

/// Searchable object switcher used on compact widths where the sidebar is hidden.
@MainActor struct ChemistryObjectNavigator: View {
    let objects: [ChemicalObject]
    let selectedID: UUID?
    let onSelect: (UUID) -> Void
    var showsDoneButton = true
    @State private var query = ChemistryObjectQuery()
    @Environment(\.dismiss) private var dismiss

    private var kinds: [ChemicalKind] { ChemistryObjectQuery.presentKinds(in: objects) }
    private var filtered: [ChemicalObject] { query.filter(objects) }

    var body: some View {
        Group {
            if objects.isEmpty {
                ContentUnavailableView(chemistryText("No objects yet", "还没有对象"), systemImage: "atom",
                    description: Text(chemistryText("Create a drawing or import a structure to begin.", "新建绘图或导入结构即可开始。")))
            } else if filtered.isEmpty {
                ContentUnavailableView {
                    Label(chemistryText("No matching objects", "没有匹配的对象"), systemImage: "magnifyingglass")
                } description: {
                    Text(chemistryText("Try another name, formula or object type.", "试试其他名称、分子式或对象类型。"))
                } actions: {
                    if query.isActive {
                        Button(chemistryText("Clear filters", "清除筛选")) { query = ChemistryObjectQuery() }
                    }
                }
            } else {
                List(filtered) { object in
                    Button {
                        onSelect(object.id)
                        if showsDoneButton { dismiss() }
                    } label: {
                        HStack {
                            ChemistryObjectLabel(object: object)
                            Spacer(minLength: 8)
                            if object.id == selectedID {
                                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Color.accentColor)
                            }
                        }.contentShape(Rectangle()).frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("chemistry.navigator.object.\(object.id.uuidString)")
                }
                .listStyle(.plain)
            }
        }
        .modifier(ChemistryDrawerSearchable(text: $query.text, prompt: chemistryText("Find by name, formula or SMILES", "按名称、分子式或 SMILES 查找")))
        .modifier(ChemistryOptionalNavigationTitle(title: chemistryText("Objects", "对象"), isEnabled: showsDoneButton))
        .toolbar {
            if kinds.count > 1 {
                ToolbarItem(placement: .chemistryLeading) {
                    Menu {
                        Button { query.kind = nil } label: {
                            if query.kind == nil { Label(chemistryText("All types", "全部类型"), systemImage: "checkmark") }
                            else { Text(chemistryText("All types", "全部类型")) }
                        }
                        ForEach(kinds, id: \.self) { kind in
                            Button { query.kind = kind } label: {
                                if query.kind == kind { Label(kind.displayTitle, systemImage: "checkmark") }
                                else { Label(kind.displayTitle, systemImage: chemistryObjectSymbol(kind)) }
                            }
                        }
                    } label: {
                        Label(chemistryText("Filter by type", "按类型筛选"), systemImage: "line.3.horizontal.decrease.circle")
                    }.accessibilityIdentifier("chemistry.navigator.filter")
                }
            }
            if showsDoneButton {
                ToolbarItem(placement: .chemistryTrailing) {
                    Button(chemistryText("Done", "完成")) { dismiss() }
                }
            }
        }
    }
}

/// Searchable document outline: sidebar in Document mode on wide layouts, and
/// a jump-to-section sheet on compact widths.
@MainActor struct ChemistryDocumentOutlineList: View {
    let sections: [ChemistryDocumentSection]
    let activeSectionID: UUID?
    let onJump: (UUID) -> Void
    var showsDoneButton = false
    var showsTitle = true
    var onAddText: (() -> Void)? = nil
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var filtered: [ChemistryDocumentSection] { ChemistryDocumentOutline.matching(sections, query: query) }

    var body: some View {
        Group {
            if sections.isEmpty {
                ContentUnavailableView(chemistryText("No document sections", "还没有文档段落"), systemImage: "text.alignleft",
                    description: Text(chemistryText("Add text or create an object to build the document.", "添加文字或新建对象即可生成文档段落。")))
            } else if filtered.isEmpty {
                ContentUnavailableView.search(text: query.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                List(filtered) { section in
                    Button {
                        onJump(section.id)
                        if showsDoneButton { dismiss() }
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: section.symbol).foregroundStyle(.secondary).frame(width: 18).padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(section.title).font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(2)
                                if !section.detail.isEmpty {
                                    Text(section.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                if !section.preview.isEmpty {
                                    Text(section.preview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            Spacer(minLength: 4)
                            if section.id == activeSectionID {
                                Image(systemName: "location.fill").font(.caption).foregroundStyle(Color.accentColor).padding(.top, 3)
                            }
                        }.contentShape(Rectangle()).padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("chemistry.outline.section.\(section.id.uuidString)")
                }
                .listStyle(.plain)
            }
        }
        .modifier(ChemistryDrawerSearchable(text: $query, prompt: chemistryText("Find in document", "在文档中查找")))
        .modifier(ChemistryOptionalNavigationTitle(title: chemistryText("Document sections", "文档段落"), isEnabled: showsTitle))
        .safeAreaInset(edge: .bottom) {
            if let onAddText {
                Button(chemistryText("Add text", "添加文字"), systemImage: "text.badge.plus", action: onAddText)
                    .frame(maxWidth: .infinity, minHeight: 44).padding(.horizontal).background(.regularMaterial)
            }
        }
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .chemistryTrailing) {
                    Button(chemistryText("Done", "完成")) { dismiss() }
                }
            }
        }
    }
}
