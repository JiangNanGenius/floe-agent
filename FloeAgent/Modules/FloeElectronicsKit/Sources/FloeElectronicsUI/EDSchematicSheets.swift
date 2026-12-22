// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import FloeElectronicsCore

/// UI sheet operations preserve object identities. Even an empty sheet may be
/// part of a hierarchy imported from another application.
enum EDSheetAction {
    case add(UUID, String)
    case child(parent: UUID, id: UUID, name: String)
    case detach(UUID)
    case rename(UUID, String)
    case move(UUID, Int)
    case removeEmpty(UUID)

    static func canRemove(_ sheet: EDASheet, in project: EDAProject) -> Bool {
        project.sheets.count > 1 && sheet.symbols.isEmpty && sheet.wires.isEmpty &&
        sheet.junctions.isEmpty && sheet.labels.isEmpty && sheet.noConnects.isEmpty &&
        sheet.buses.isEmpty && sheet.graphics.isEmpty && sheet.children.isEmpty &&
        !project.sheets.contains { $0.children.contains { $0.childSheetID == sheet.id } }
    }

    static func nextName(in project: EDAProject) -> String {
        let names = Set(project.sheets.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let prefix = edText("图页 ", "Sheet ")
        var number = project.sheets.count + 1
        while names.contains(prefix.lowercased() + String(number)) { number += 1 }
        return prefix + String(number)
    }

    static func validName(_ text: String, in project: EDAProject, excluding id: UUID? = nil) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120, name.rangeOfCharacter(from: .controlCharacters) == nil,
              !project.sheets.contains(where: {
                  $0.id != id && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name.lowercased()
              }) else { return nil }
        return name
    }

    func perform(in project: inout EDAProject) throws {
        switch self {
        case .add(let id, let text):
            guard !project.sheets.contains(where: { $0.id == id }),
                  let name = Self.validName(text, in: project) else { throw EDAError.invalid("sheet name") }
            project.sheets.append(EDASheet(id: id, name: name))
        case .child(let parent, let id, let text):
            guard let index = project.sheets.firstIndex(where: { $0.id == parent }) else { throw EDAError.missing("parent") }
            try Self.add(id, text).perform(in: &project)
            let childName = project.sheets[project.sheets.count - 1].name
            project.sheets[index].children.append(.init(childSheetID: id, name: childName))
        case .detach(let id):
            guard let index = project.sheets.firstIndex(where: { $0.children.contains { $0.childSheetID == id && $0.ports.isEmpty } }),
                  let child = project.sheets.first(where: { $0.id == id }),
                  !child.labels.contains(where: { $0.scope == .hierarchical }) else { throw EDAError.invalid("sheet in use") }
            project.sheets[index].children.removeAll { $0.childSheetID == id }
        case .rename(let id, let text):
            guard let index = project.sheets.firstIndex(where: { $0.id == id }),
                  let name = Self.validName(text, in: project, excluding: id) else { throw EDAError.invalid("sheet name") }
            let old = project.sheets[index].name
            project.sheets[index].name = name
            for parent in project.sheets.indices {
                if let link = project.sheets[parent].children.firstIndex(where: { $0.childSheetID == id && $0.name == old }) {
                    project.sheets[parent].children[link].name = name
                }
            }
        case .move(let id, let offset):
            guard let index = project.sheets.firstIndex(where: { $0.id == id }),
                  offset == -1 || offset == 1, project.sheets.indices.contains(index + offset) else {
                throw EDAError.invalid("sheet position")
            }
            project.sheets.swapAt(index, index + offset)
        case .removeEmpty(let id):
            guard let index = project.sheets.firstIndex(where: { $0.id == id }),
                  Self.canRemove(project.sheets[index], in: project) else { throw EDAError.invalid("sheet in use") }
            project.sheets.remove(at: index)
        }
    }
}

struct EDSheetStrip: View {
    @Bindable var session: EDWorkbenchSession
    @Binding var selected: UUID?
    let onPort: (EDPendingPort) -> Void
    @State private var editing: EDASheet?
    @State private var removing: EDASheet?
    @State private var name = ""
    @State private var revision: UInt64 = 0

    private var locked: Bool { session.busy || session.isClosed || session.conflictWithOriginal || session.isRouting }
    private var pages: [EDASheet] { session.project.sheets }

    var body: some View {
        HStack(spacing: 2) {
            if let parent = pages.first(where: { page in page.children.contains { $0.childSheetID == selected } }) {
                Button { selected = parent.id } label: {
                    Image(systemName: "arrow.up.left").frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel(edText("返回上级图页 ", "Return to parent sheet ") + parent.name)
                    .accessibilityIdentifier("electronics.sheet.parent")
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 4) {
                        ForEach(Array(pages.enumerated()), id: \.element.id) { index, page in
                            tab(page, index: index).id(page.id)
                        }
                    }.padding(.horizontal, 6)
                }
                .scrollIndicators(.hidden)
                .onChange(of: selected, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
            Divider().frame(height: 22)
            Button {
                let id = UUID()
                commit(.add(id, EDSheetAction.nextName(in: session.project)), at: session.revision, activate: id)
            } label: { Image(systemName: "plus").frame(width: 44, height: 44).contentShape(Rectangle()) }
                .disabled(locked || pages.count >= 1000)
                .accessibilityLabel(edText("添加原理图页", "Add schematic sheet"))
                .accessibilityIdentifier("electronics.sheet.add")
            if let index = pages.firstIndex(where: { $0.id == selected }) {
                Menu { actions(pages[index], index: index) } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }.disabled(locked).accessibilityLabel(edText("管理当前图页", "Manage current sheet"))
                    .accessibilityIdentifier("electronics.sheet.manage")
            }
        }
        .buttonStyle(.plain).frame(height: 48).background(.bar)
        .alert(edText("重命名图页", "Rename sheet"), isPresented: Binding(
            get: { editing != nil }, set: { if !$0 { editing = nil } }), presenting: editing) { page in
            TextField(edText("图页名称", "Sheet name"), text: $name)
            Button(edText("取消", "Cancel"), role: .cancel) {}
            Button(edText("保存", "Save")) { commit(.rename(page.id, name), at: revision) }
                .disabled(EDSheetAction.validName(name, in: session.project, excluding: page.id) == nil)
        } message: { _ in
            Text(edText("输入不重复的名称，最多 120 个字符。", "Choose a unique name up to 120 characters."))
        }
        .confirmationDialog(edText("删除空白图页？", "Delete empty sheet?"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { page in
            Button(edText("删除", "Delete") + " “" + page.name + "”", role: .destructive) {
                commit(.removeEmpty(page.id), at: revision)
            }
        }
    }

    private func tab(_ page: EDASheet, index: Int) -> some View {
        let active = selected == page.id
        return Button { selected = page.id } label: {
            HStack(spacing: 6) {
                Text(String(index + 1)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if !page.children.isEmpty { Image(systemName: "point.3.connected.trianglepath.dotted").font(.caption) }
                Text(page.name).font(.subheadline.weight(active ? .semibold : .regular))
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 180)
            }
            .padding(.horizontal, 10).frame(minHeight: 36)
            .foregroundStyle(active ? Color.accentColor : Color.primary)
            .background(active ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 9))
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("electronics.sheet.tab." + String(index))
        .contextMenu { actions(page, index: index).disabled(locked) }
    }

    @ViewBuilder private func actions(_ page: EDASheet, index: Int) -> some View {
        Button(edText("重命名", "Rename"), systemImage: "pencil") {
            revision = session.revision
            name = page.name
            editing = page
        }
        Button(edText("新建子图", "New subsheet"), systemImage: "plus.rectangle.on.folder") {
            let id = UUID()
            commit(.child(parent: page.id, id: id, name: EDSheetAction.nextName(in: session.project)),
                   at: session.revision, activate: id)
        }.disabled(pages.count >= 1000)
        if let parent = pages.first(where: { $0.children.contains { $0.childSheetID == page.id && $0.ports.isEmpty } }),
           !page.labels.contains(where: { $0.scope == .hierarchical }) {
            Button(edText("移出上级图页 ", "Detach from ") + parent.name, systemImage: "arrow.up.forward") {
                commit(.detach(page.id), at: session.revision)
            }
        }
        ForEach(page.children) { link in
            if let child = pages.first(where: { $0.id == link.childSheetID }) {
                Menu {
                    Button(edText("进入子图", "Open subsheet"), systemImage: "arrow.down.right") { selected = child.id }
                    let available = EDPendingPort.available(link: link, child: child)
                    if !available.isEmpty && page.id == selected {
                        Section(edText("在本页放置端口", "Place pin on this sheet")) {
                            ForEach(available, id: \.self) { name in
                                Button(name) {
                                    onPort(EDPendingPort(parentID: page.id, linkID: link.id, name: name, revision: session.revision))
                                }
                            }
                        }
                    }
                } label: { Label(child.name, systemImage: "rectangle.connected.to.line.below") }
            }
        }
        Button(edText("向前移", "Move earlier"), systemImage: "arrow.left") {
            commit(.move(page.id, -1), at: session.revision)
        }.disabled(index == 0)
        Button(edText("向后移", "Move later"), systemImage: "arrow.right") {
            commit(.move(page.id, 1), at: session.revision)
        }.disabled(index + 1 >= pages.count)
        if EDSheetAction.canRemove(page, in: session.project) {
            Button(edText("删除空白图页", "Delete empty sheet"), systemImage: "trash", role: .destructive) {
                revision = session.revision
                removing = page
            }
        }
    }

    private func commit(_ action: EDSheetAction, at revision: UInt64, activate: UUID? = nil) {
        let before = selected
        Task {
            do {
                try await session.transaction(expectedRevision: revision) { try action.perform(in: &$0) }
                if let activate, before == selected { selected = activate }
            } catch { session.report(error) }
        }
    }
}

struct EDLabelProperties: View {
    let session: EDWorkbenchSession
    let sheetID: UUID
    let label: EDANetLabel

    var body: some View {
        EDInspectorEditor(session: session, value: label,
            source: { $0.sheets.first(where: { $0.id == sheetID })?.labels.first(where: { $0.id == label.id }) },
            edits: { updated, project in
                guard project.sheets.first(where: { $0.id == sheetID })?.labels.contains(where: { $0.id == updated.id }) == true
                else { throw EDAError.missing("selected label") }
                var result = updated
                if result.name != label.name {
                    result.name = result.name.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if label.scope == .hierarchical, result.scope == .hierarchical, result.name != label.name,
                   project.sheets.contains(where: { parent in parent.children.contains { link in
                       link.childSheetID == sheetID && link.ports.contains { $0.name == label.name }
                   } }) {
                    return try EDASheetPorts.rename(label.name, to: result.name, childID: sheetID, in: project)
                }
                return [.putLabel(sheet: sheetID, result)]
            }, delete: { value, _ in [.removeSchematicObject(sheet: sheetID, object: value.id)] }) { draft in
                Text(edText("网络标签", "Net label")).font(.headline)
                EDInspectorTextField(edText("网络名称", "Net name"), text: draft.name)
                Picker(edText("连接范围", "Connectivity"), selection: draft.scope) {
                    Text(edText("本页", "Local")).tag(EDALabelScope.local)
                    Text(edText("全局", "Global")).tag(EDALabelScope.global)
                    if label.scope == .hierarchical || session.project.sheets.contains(where: { $0.children.contains { $0.childSheetID == sheetID } }) {
                        Text(edText("层级端口", "Hierarchical port")).tag(EDALabelScope.hierarchical)
                    }
                }
                if label.scope == .hierarchical, draft.wrappedValue.scope == .hierarchical,
                   let parent = session.project.sheets.first(where: { $0.children.contains { $0.childSheetID == sheetID } }),
                   let link = parent.children.first(where: { $0.childSheetID == sheetID }),
                   let pin = link.ports.first(where: { $0.name == label.name }) {
                    if draft.wrappedValue.name == label.name {
                        Button {
                            session.requestFocus(.init(context: .schematic(sheetID: parent.id),
                                                       positionMillimetres: pin.position, objectIDs: [link.id]))
                        } label: { Label(parent.name + " · " + pin.name, systemImage: "arrow.up.left") }
                        .accessibilityIdentifier("electronics.sheet.locateParentPin")
                    } else {
                        Text(edText("上级图页的端口将一起改名。", "The matching parent pin will also be renamed."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if draft.wrappedValue.scope == .global {
                    Text(edText("各图页同名的全局标签会连接到同一个网络。", "Global labels with this name connect across sheets."))
                        .font(.caption).foregroundStyle(.secondary)
                    if draft.wrappedValue == label {
                        ForEach(session.project.sheets) { sheet in
                            if sheet.id != sheetID, let other = sheet.labels.first(where: { $0.scope == .global && $0.name == label.name }) {
                                Button {
                                    session.requestFocus(.init(context: .schematic(sheetID: sheet.id),
                                                               positionMillimetres: other.position, objectIDs: [other.id]))
                                } label: { Label(sheet.name, systemImage: "arrow.up.forward.square") }
                            }
                        }
                    }
                }
            }
    }
}

struct EDSheetNavigator: View {
    @Bindable var session: EDWorkbenchSession
    @Binding var selected: UUID?
    let didChoose: () -> Void
    @State private var search = ""

    struct Page: Identifiable {
        let id: UUID
        let name: String
        let depth: Int
        let parentName: String?
        let number: Int
    }

    /// Display the hierarchy independently from the project's export order.
    /// Visit each sheet once, including orphaned sheets from older imports.
    static func outline(_ sheets: [EDASheet]) -> [Page] {
        let indices = Dictionary(sheets.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: min)
        let childIDs = Set(sheets.flatMap { $0.children.map(\.childSheetID) })
        let roots = sheets.indices.filter { !childIDs.contains(sheets[$0].id) }
        var seen = Set<UUID>()
        var result = [Page]()
        for root in roots + Array(sheets.indices) where !seen.contains(sheets[root].id) {
            var stack: [(Int, Int, String?)] = [(root, 0, nil)]
            while let (index, depth, parent) = stack.popLast() {
                let sheet = sheets[index]
                guard seen.insert(sheet.id).inserted else { continue }
                result.append(Page(id: sheet.id, name: sheet.name, depth: depth,
                                   parentName: parent, number: index + 1))
                let children = sheet.children.compactMap { indices[$0.childSheetID] }
                for child in children.sorted(by: >) { stack.append((child, depth + 1, sheet.name)) }
            }
        }
        return result
    }

    struct Hit: Identifiable {
        let id: UUID
        let title: String
        let position: EDAPoint
        let icon: String
    }

    struct Group: Identifiable {
        let id: UUID
        let title: String
        let hits: [Hit]
    }

    static func results(in project: EDAProject, selected: UUID?, query: String) -> [Group] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = selected ?? project.sheets.first?.id
        let parts = Dictionary(uniqueKeysWithValues: project.components.map { ($0.id, $0) })
        return project.sheets.compactMap { sheet -> Group? in
            if term.isEmpty && sheet.id != current { return nil }
            let all = term.isEmpty || sheet.name.localizedCaseInsensitiveContains(term)
            var hits = sheet.symbols.compactMap { placement -> Hit? in
                guard let component = parts[placement.componentID] else { return nil }
                let title = component.reference + " " + component.value
                guard all || title.localizedCaseInsensitiveContains(term) else { return nil }
                return Hit(id: placement.id, title: title, position: placement.position, icon: "cpu")
            }
            hits += sheet.labels.compactMap { label -> Hit? in
                guard all || label.name.localizedCaseInsensitiveContains(term) else { return nil }
                return Hit(id: label.id, title: label.name, position: label.position,
                           icon: label.scope == .global ? "globe" : "tag")
            }
            guard !hits.isEmpty else { return nil }
            return Group(id: sheet.id, title: sheet.name, hits: hits)
        }
    }

    var body: some View {
        Section(edText("图页", "Sheets")) {
            TextField(edText("图页、位号、网络标签", "Sheet, reference or label"), text: $search)
                .textFieldStyle(.roundedBorder).accessibilityIdentifier("electronics.sheet.search")
            ForEach(Self.outline(session.project.sheets)) { sheet in
                if search.isEmpty || sheet.name.localizedCaseInsensitiveContains(search) {
                    Button {
                        selected = sheet.id
                        session.selection = .none
                        didChoose()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: selected == sheet.id ? "checkmark.circle.fill" :
                                  sheet.depth > 0 ? "arrow.turn.down.right" : "doc")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sheet.name).lineLimit(2)
                                if let parent = sheet.parentName, !search.isEmpty || sheet.depth > 4 {
                                    Text(parent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 2)
                            Text(String(sheet.number)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .padding(.leading, search.isEmpty ? CGFloat(min(sheet.depth, 4)) * 12 : 0)
                        .contentShape(Rectangle())
                    }
                }
            }
            Button(edText("添加图页", "Add sheet"), systemImage: "plus") {
                let id = UUID(), revision = session.revision
                let action = EDSheetAction.add(id, EDSheetAction.nextName(in: session.project))
                let previous = selected
                Task {
                    do {
                        try await session.transaction(expectedRevision: revision) { try action.perform(in: &$0) }
                        if previous == selected { selected = id; didChoose() }
                    } catch { session.report(error) }
                }
            }.disabled(session.busy || session.conflictWithOriginal || session.project.sheets.count >= 1000)
        }
        ForEach(Self.results(in: session.project, selected: selected, query: search)) { group in
            Section(group.title) {
                ForEach(group.hits) { hit in
                    Button {
                        session.requestFocus(.init(context: .schematic(sheetID: group.id),
                                                   positionMillimetres: hit.position, objectIDs: [hit.id]))
                        didChoose()
                    } label: { Label(hit.title, systemImage: hit.icon) }
                }
            }
        }
    }
}

struct EDPendingPort: Equatable {
    let parentID: UUID
    let linkID: UUID
    let name: String
    let revision: UInt64

    static func available(link: EDASheetLink, child: EDASheet) -> [String] {
        guard link.childSheetID == child.id else { return [] }
        let names = Set(child.labels.lazy.filter { $0.scope == .hierarchical }.map(\.name))
        return names.subtracting(link.ports.map(\.name)).sorted()
    }

    func edit(in project: EDAProject, at point: EDAPoint) throws -> EDAEdit {
        guard revision == project.revision,
              var link = project.sheets.first(where: { $0.id == parentID })?.children.first(where: { $0.id == linkID }),
              let child = project.sheets.first(where: { $0.id == link.childSheetID }),
              Self.available(link: link, child: child).contains(name) else {
            throw EDAError.invalid(edText("图页已更新，请重新选择端口。", "Sheet changed. Select the pin again."))
        }
        link.ports.append(.init(name: name, position: point))
        return .putSheetLink(sheet: parentID, link)
    }
}

struct EDSubsheetProperties: View {
    let session: EDWorkbenchSession
    let parentID: UUID
    let link: EDASheetLink
    var body: some View {
        if let sheet = session.project.sheets.first(where: { $0.id == link.childSheetID }) {
            List {
                Section(sheet.name) {
                    ForEach(link.ports) { port in
                        HStack {
                            if let label = sheet.labels.first(where: { $0.scope == .hierarchical && $0.name == port.name }) {
                                Button {
                                    session.requestFocus(.init(context: .schematic(sheetID: sheet.id),
                                                               positionMillimetres: label.position, objectIDs: [label.id]))
                                } label: { Label(port.name, systemImage: "arrow.down.right") }
                            } else {
                                Label(port.name, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                let revision = session.revision
                                var value = link
                                value.ports.removeAll { $0.id == port.id }
                                Task {
                                    do { try await session.apply([.putSheetLink(sheet: parentID, value)], expectedRevision: revision) }
                                    catch { session.report(error) }
                                }
                            } label: { Image(systemName: "minus.circle").frame(minWidth: 44, minHeight: 44) }
                                .accessibilityLabel(edText("移除端口 ", "Remove pin ") + port.name)
                        }.buttonStyle(.borderless)
                    }
                }
            }
        }
    }
}
