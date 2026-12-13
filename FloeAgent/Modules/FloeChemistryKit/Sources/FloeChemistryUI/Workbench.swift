import SwiftUI
import Charts
import FloeChemistryCore
import FloeChemistryEngine

@MainActor public struct ChemistryLibraryView: View {
    public let service: ChemistryService
    @State private var projects: [ChemistryProject] = []
    @State private var title = chemistryText("Chemistry project", "化学工程")
    @State private var route: UUID?
    @State private var error: String?
    public init(service: ChemistryService) { self.service = service }
    public var body: some View {
        NavigationStack {
            List {
                Section(chemistryText("New project", "新建工程")) {
                    TextField(chemistryText("Project name", "工程名称"), text: $title)
                    Button(chemistryText("Create chemistry project", "新建化学工程"), systemImage: "plus") {
                        Task {
                            do { route = try await service.create(title: title).id; projects = try await service.projects() }
                            catch { self.error = error.localizedDescription }
                        }
                    }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section(chemistryText("Projects", "工程")) {
                    if projects.isEmpty {
                        Text(chemistryText("No projects yet. Create one above to begin.", "还没有工程，在上方新建一个即可开始。"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(projects) { p in
                        Button { route = p.id } label: {
                            VStack(alignment: .leading) {
                                Text(p.title).font(.headline)
                                Text("\(p.objects.count) " + chemistryText("objects", "个对象")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let error { Section(chemistryText("Details", "详情")) { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle(chemistryText("Chemistry", "化学"))
            .navigationDestination(item: $route) { id in ChemistryWorkbench(service: service, projectID: id) }
            .task { do { projects = try await service.projects() } catch { self.error = error.localizedDescription } }
        }
    }
}

private enum ChemistrySheet: String, Identifiable { case importer, inspector, history, objects, outline; var id: String { rawValue } }
@MainActor public struct ChemistryWorkbench: View {
    @State private var state: ChemistryEditorState
    @State private var mode = 0
    @State private var atoms: [Int] = []
    @State private var drawing = false
    @State private var showRuns = false
    @State private var observedRunCount: Int?
    @State private var showsSidebar = false
    @State private var sidebarObjectQuery = ChemistryObjectQuery()
    @State private var activeSectionID: UUID?
    @State private var pendingSectionJump: UUID?
    @State private var sheet: ChemistrySheet?
    @State private var deferredPreviewID: UUID?
    @State private var pendingPreparation: UUID?
    @State private var removalRequest: ChemicalObject?
    private let onPrepareStructure: (@MainActor (UUID) -> Void)?
    @Environment(\.scenePhase) private var scenePhase
    public init(service: ChemistryService, projectID: UUID) {
        _state = State(initialValue: ChemistryEditorState(service: service, projectID: projectID))
        onPrepareStructure = nil
    }
    /// The App owns one editor state and calculation service across Notes,
    /// assistants and transient navigation. The standalone initializer remains.
    public init(state: ChemistryEditorState, onPrepareStructure: (@MainActor (UUID) -> Void)? = nil) {
        _state = State(initialValue: state)
        self.onPrepareStructure = onPrepareStructure
    }
    public var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width > 750
            let isDrawing = mode == 0 && drawing
            HStack(spacing: 0) {
                if wide && !isDrawing {
                    Group {
                        if mode == 0 { objectList } else { documentOutlineSidebar }
                    }.frame(width: 244)
                    Divider()
                }
                VStack(spacing: 0) {
                    Picker(chemistryText("View", "视图"), selection: $mode) {
                        Text(chemistryText("Workbench", "工作台")).tag(0)
                        Text(chemistryText("Document", "文档")).tag(1)
                    }.pickerStyle(.segmented).frame(maxWidth: 320).padding(.horizontal).padding(.vertical, isDrawing ? 4 : 8)
                    if mode == 0 { objectContent } else { document }
                    if state.project?.runs.isEmpty == false && !isDrawing {
                        Divider()
                        calculationTray(runs: state.project?.runs ?? [])
                    }
                }
                if geometry.size.width > 1100 && !isDrawing { Divider(); inspector.frame(width: 300) }
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width > 750 } action: { showsSidebar = $0 }
        .navigationTitle(state.project?.title ?? chemistryText("Chemistry", "化学"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup {
                Text(state.saveStatus)
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("chemistry.saveStatus")
                if showsSidebar && !(mode == 0 && drawing) && (state.project?.objects.count ?? 0) <= 8 {
                    Menu {
                        let objects = state.project?.objects ?? []
                        if objects.isEmpty {
                            Text(chemistryText("No objects yet", "还没有对象"))
                        }
                        ForEach(objects) { object in
                            Button { selectObject(object.id) } label: {
                                if state.selectedID == object.id { Label(object.title, systemImage: "checkmark") }
                                else { Label(object.title, systemImage: chemistryObjectSymbol(object.kind)) }
                            }
                        }
                    } label: { Label(chemistryText("Objects", "对象"), systemImage: "square.stack.3d.up") }
                } else {
                    Button { sheet = .objects } label: { Label(chemistryText("Objects", "对象"), systemImage: "square.stack.3d.up") }
                        .accessibilityIdentifier("chemistry.objects.open")
                }
                Menu {
                    Button(chemistryText("New drawing", "新建结构绘图"), systemImage: "pencil.tip") { Task { await state.createDrawing(); drawing = true; mode = 0 } }
                    Button(chemistryText("Import or create", "导入或新建"), systemImage: "square.and.arrow.down") { sheet = .importer }
                } label: { Label(chemistryText("Add object", "添加对象"), systemImage: "plus") }
                Button { sheet = .inspector } label: { Label(chemistryText("Properties and methods", "属性与方法"), systemImage: "slider.horizontal.3") }
                Button { sheet = .history } label: { Label(chemistryText("History", "历史版本"), systemImage: "clock.arrow.circlepath") }
            }
        }
        .sheet(item: $sheet, onDismiss: {
            if let id = pendingPreparation { pendingPreparation = nil; onPrepareStructure?(id) }
        }) { item in
            switch item {
            case .importer: ChemistryImportSheet(state: state)
            case .inspector: ChemistryInspectorSheet(state: state, selectedAtoms: atoms,
                onPrepareStructure: onPrepareStructure == nil ? nil : requestPreparation)
            case .history: ChemistryHistorySheet(state: state)
            case .objects:
                NavigationStack {
                    ChemistryObjectNavigator(objects: state.project?.objects ?? [], selectedID: state.selectedID, onSelect: selectObject)
                }.presentationDetents([.medium, .large])
            case .outline:
                NavigationStack {
                    ChemistryDocumentOutlineList(sections: documentSections, activeSectionID: activeSectionID,
                        onJump: jumpToSection, showsDoneButton: true, onAddText: {
                            sheet = nil
                            addTextBlock()
                        })
                }.presentationDetents([.medium, .large])
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let error = state.error {
                DisclosureGroup(chemistryText("Operation incomplete · details", "操作未完成 · 详情")) {
                    Text(error).textSelection(.enabled).font(.caption)
                    Button(chemistryText("Dismiss", "关闭")) { state.error = nil }
                }.padding().background(.regularMaterial)
            }
        }
        .overlay { if state.busy { ProgressView().padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
        .task {
            await state.refresh()
            syncRunTray(state.project?.runs ?? [])
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if state.project?.runs.contains(where: { [.queued, .running].contains($0.status) }) == true { await state.refresh() }
            }
        }
        .onChange(of: state.project?.runs ?? []) { _, runs in syncRunTray(runs) }
        .onChange(of: state.selectedID) { _, _ in atoms = []; deferredPreviewID = nil; drawing = state.selected?.sketchDocument != nil }
        .confirmationDialog(chemistryText("Remove this object?", "移除这个对象？"),
                            isPresented: Binding(get: { removalRequest != nil }, set: { if !$0 { removalRequest = nil } }),
                            presenting: removalRequest) { object in
            Button(chemistryText("Remove", "移除"), role: .destructive) {
                let id = object.id; removalRequest = nil
                Task { await state.removeObject(id) }
            }
            Button(chemistryText("Cancel", "取消"), role: .cancel) { removalRequest = nil }
        } message: { object in
            Text(state.hasUnsavedEdits(for: object.id)
                ? chemistryText("“\(object.title)” has unsaved edits that will be discarded. Content already saved can be restored from History.", "“\(object.title)”有未保存的修改，移除后会丢弃这些修改；已保存的内容可在历史版本中恢复。")
                : chemistryText("“\(object.title)” will be removed. Content already saved can be restored from History.", "将移除“\(object.title)”。已保存的内容可在历史版本中恢复。"))
        }
        .onDisappear { Task { await state.flush() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { Task { await state.flush() } } }
    }
    private var documentSections: [ChemistryDocumentSection] {
        ChemistryDocumentOutline.sections(blocks: state.project?.blocks ?? [], objects: state.project?.objects ?? [], drafts: state.drafts)
    }
    private var objectList: some View {
        let all = state.project?.objects ?? []
        let kinds = ChemistryObjectQuery.presentKinds(in: all)
        let filtered = sidebarObjectQuery.filter(all)
        return List(selection: $state.selectedID) {
            Section {
                if filtered.isEmpty {
                    Text(sidebarObjectQuery.isActive
                         ? chemistryText("No matching objects. Try another name, formula or type.", "没有匹配的对象，试试其他名称、分子式或类型。")
                         : chemistryText("No objects yet.", "还没有对象。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if sidebarObjectQuery.isActive {
                    Button {
                        sidebarObjectQuery = ChemistryObjectQuery()
                    } label: {
                        Label(chemistryText("Clear filters", "清除筛选"), systemImage: "xmark.circle")
                            .font(.subheadline).frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("chemistry.objects.reset")
                }
                ForEach(filtered) { object in
                    ChemistryObjectLabel(object: object).tag(object.id)
                        .swipeActions { Button(role: .destructive) { removalRequest = object } label: {
                            Label(chemistryText("Remove", "移除"), systemImage: "trash") }.accessibilityIdentifier("chemistry.object.remove") }
                        .contextMenu {
                            Button { openInDocument(object.id) } label: {
                                Label(chemistryText("Open in Document", "在文档中打开"), systemImage: "text.alignleft")
                            }
                            Button(role: .destructive) { removalRequest = object } label: {
                                Label(chemistryText("Remove object", "移除对象"), systemImage: "trash")
                            }
                        }
                }
            } header: {
                HStack {
                    Text(chemistryText("Objects", "对象"))
                    Spacer()
                    Text(filtered.count, format: .number).monospacedDigit()
                    if kinds.count > 1 || sidebarObjectQuery.kind != nil {
                        Menu {
                            Button { sidebarObjectQuery.kind = nil } label: {
                                if sidebarObjectQuery.kind == nil { Label(chemistryText("All types", "全部类型"), systemImage: "checkmark") }
                                else { Text(chemistryText("All types", "全部类型")) }
                            }
                            ForEach(kinds, id: \.self) { kind in
                                Button { sidebarObjectQuery.kind = kind } label: {
                                    if sidebarObjectQuery.kind == kind { Label(kind.displayTitle, systemImage: "checkmark") }
                                    else { Label(kind.displayTitle, systemImage: chemistryObjectSymbol(kind)) }
                                }
                            }
                        } label: {
                            Image(systemName: sidebarObjectQuery.kind == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                        }.accessibilityLabel(chemistryText("Filter by type", "按类型筛选"))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .modifier(ChemistryDrawerSearchable(text: $sidebarObjectQuery.text,
                    prompt: chemistryText("Find by name, formula or SMILES", "按名称、分子式或 SMILES 查找")))
    }
    private var documentOutlineSidebar: some View {
        ChemistryDocumentOutlineList(sections: documentSections, activeSectionID: activeSectionID,
            onJump: jumpToSection, showsTitle: false, onAddText: addTextBlock)
    }
    private func calculationTray(runs: [ChemistryRun]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { showRuns.toggle() } label: {
                    HStack(spacing: 6) {
                        Label(chemistryText("Calculations", "计算任务") + " (\(runs.count))", systemImage: showRuns ? "chevron.down" : "chevron.right")
                        if let summary = ChemistryRunTray.statusSummary(runs: runs) {
                            Text("· " + summary).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }.buttonStyle(.plain).frame(minHeight: 32)
                    .accessibilityIdentifier("chemistry.calculations.toggle")
                Spacer(minLength: 8)
                if runs.contains(where: { [.queued, .running].contains($0.status) }) {
                    ProgressView().controlSize(.small)
                }
            }.font(.subheadline.weight(.semibold)).padding(.horizontal).padding(.vertical, 2)
            if showRuns { runList.frame(maxHeight: 150) }
        }
    }
    @ViewBuilder private var objectContent: some View {
        if let object = state.selected {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(object.title).font(.headline).lineLimit(drawing ? 1 : 2)
                        Text(object.displaySummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if !drawing {
                        Button { openInDocument(object.id) } label: {
                            Image(systemName: "text.alignleft").frame(width: 32, height: 32)
                        }.buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel(chemistryText("Open in Document", "在文档中打开"))
                            .help(chemistryText("Open in Document", "在文档中打开"))
                            .accessibilityIdentifier("chemistry.object.openInDocument")
                    }
                    if !object.requiresPreparation && (object.kind == .molecule || object.sketchDocument != nil) {
                        Picker(chemistryText("Structure view", "结构视图"), selection: $drawing) {
                            Text(chemistryText("2D drawing", "二维绘图")).tag(true)
                            Text(object.kind == .molecule ? chemistryText("3D preview", "三维预览") : chemistryText("Reaction", "反应")).tag(false)
                        }.pickerStyle(.segmented).frame(maxWidth: showsSidebar ? 240 : 176)
                        .accessibilityIdentifier("chemistry.structureView")
                    } else if object.requiresPreparation && deferredPreviewID == object.id {
                        Button(chemistryText("View source", "查看原文")) { deferredPreviewID = nil }
                    }
                }.padding(.horizontal).padding(.vertical, drawing ? 4 : 8)
                Divider()
            if object.requiresPreparation && deferredPreviewID != object.id {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Label(chemistryText("Awaiting processing", "待处理"), systemImage: "hourglass").font(.headline)
                        Text(chemistryText("The original is saved. Choose a processing method in Properties and methods.", "原始内容已保存，可在“属性与方法”中选择处理方法。"))
                            .foregroundStyle(.secondary)
                        if object.kind == .molecule {
                            Button(chemistryText("3D preview", "三维预览"), systemImage: "cube") { deferredPreviewID = object.id; drawing = false }
                                .accessibilityIdentifier("chemistry.prepare3D")
                        }
                        Button(chemistryText("Properties and methods", "属性与方法")) { sheet = .inspector }
                        DisclosureGroup(chemistryText("Source preview", "原始内容预览")) {
                            Text(String(object.source.prefix(65536))).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            if object.source.prefix(65537).count > 65536 {
                                Text(chemistryText("Export the original format to save the full source.", "导出为原始格式可保存完整内容。")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding()
                }.accessibilityIdentifier("chemistry.pendingPreparation")
            } else if drawing && (object.kind == .molecule || object.sketchDocument != nil) {
                ChemistryDrawing(state: state, object: object).id(object.id)
            } else
            if object.kind == .spectrum, let data = try? SpectrumAnalysis.csv(object.source) {
                VStack {
                    Chart(data.points, id: \.x) { p in LineMark(x: .value("x", p.x), y: .value("Signal", p.y)) }.padding()
                    Text(chemistryText("Trapezoidal integral", "梯形积分") + ": \(data.area.formatted())").padding()
                }
            } else if object.kind == .reaction || object.kind == .note {
                ScrollView { VStack(alignment: .leading) {
                    Text(object.title).font(.title2)
                    Text(object.source).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    if let facts = object.facts, let bytes = try? JSONEncoder().encode(facts) { Text(String(decoding: bytes, as: UTF8.self)).textSelection(.enabled) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding() }
            } else {
                if object.kind == .molecule {
                    ChemistryMoleculePreviewPane(editor: state, object: object, selectedAtoms: $atoms)
                        .id(object.id)
                } else {
                    ChemistryMoleculeView(object: object, selectedAtoms: $atoms)
                }
            }
            }
        } else if state.project == nil && state.error == nil {
            ProgressView(chemistryText("Loading project…", "正在打开工程…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label(chemistryText("Create a chemical object", "创建化学对象"), systemImage: "atom")
            } description: { Text(chemistryText("Import a structure, reaction or spectrum to begin.", "导入结构、反应或谱图，开始编辑与计算。")) }
            actions: {
                Button(chemistryText("New drawing", "新建结构绘图")) { Task { await state.createDrawing(); drawing = true } }.buttonStyle(.borderedProminent)
                Button(chemistryText("Import or create", "导入或新建")) { sheet = .importer }
            }
        }
    }
    private var document: some View {
        let blocks = state.project?.blocks ?? []
        return VStack(spacing: 0) {
            if !showsSidebar {
                HStack {
                    Button { sheet = .outline } label: {
                        Label(chemistryText("Sections", "段落") + " (\(blocks.count))", systemImage: "list.bullet")
                    }.disabled(blocks.isEmpty).accessibilityIdentifier("chemistry.outline.open")
                    Spacer()
                    Button(chemistryText("Add text", "添加文字"), systemImage: "text.badge.plus") { addTextBlock() }
                        .labelStyle(.iconOnly).accessibilityLabel(chemistryText("Add text", "添加文字"))
                }.font(.subheadline).padding(.horizontal).frame(minHeight: 40)
                Divider()
            }
            if state.project == nil && state.error == nil {
                ProgressView(chemistryText("Loading project…", "正在打开工程…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if blocks.isEmpty {
                ContentUnavailableView {
                    Label(chemistryText("No document notes yet", "还没有文档记录"), systemImage: "text.alignleft")
                } description: {
                    Text(chemistryText("Add a text section for observations, or create a structure to link it here.", "添加文字段落记录观察，或新建结构自动关联到这里。"))
                } actions: {
                    Button(chemistryText("Add text", "添加文字"), systemImage: "text.badge.plus") { addTextBlock() }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("chemistry.document.addEmptyText")
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            ForEach(blocks) { block in
                                documentBlock(block)
                                    .id(block.id)
                                    .background(activeSectionID == block.id ? Color.accentColor.opacity(0.06) : .clear,
                                                in: RoundedRectangle(cornerRadius: 8))
                            }
                            Button(chemistryText("Add text", "添加文字"), systemImage: "text.badge.plus") { addTextBlock() }
                                .frame(minHeight: 44)
                        }.padding()
                    }
                    .onChange(of: pendingSectionJump) { _, _ in performPendingJump(proxy) }
                    .onAppear { performPendingJump(proxy) }
                }
            }
        }
    }
    private func documentBlock(_ block: ChemistryBlock) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let id = block.objectID, let object = state.project?.objects.first(where: { $0.id == id }) {
                HStack(spacing: 8) {
                    Button { selectObject(id); mode = 0 } label: {
                        Label(object.title, systemImage: chemistryObjectSymbol(object.kind)).font(.headline)
                    }.buttonStyle(.plain)
                    Text(object.displaySummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            TextEditor(text: Binding(get: { state.drafts[block.id] ?? block.text }, set: { state.setText(block.id, text: $0) }))
                .frame(minHeight: 100).border(.quaternary)
        }
    }
    private var inspector: some View {
        ChemistryInspector(state: state, selectedAtoms: atoms,
            onPrepareStructure: onPrepareStructure == nil ? nil : requestPreparation)
    }
    private func selectObject(_ id: UUID) {
        state.selectedID = id
        atoms = []
        mode = 0
    }
    private func openInDocument(_ objectID: UUID) {
        if let blockID = ChemistryDocumentOutline.sectionID(forObjectID: objectID, in: state.project?.blocks ?? []) {
            jumpToSection(blockID)
        } else {
            mode = 1
        }
    }
    private func jumpToSection(_ id: UUID) {
        activeSectionID = id
        mode = 1
        pendingSectionJump = id
    }
    private func performPendingJump(_ proxy: ScrollViewProxy) {
        guard let id = pendingSectionJump else { return }
        pendingSectionJump = nil
        Task { @MainActor in
            await Task.yield()
            withAnimation { proxy.scrollTo(id, anchor: .top) }
        }
    }
    private func addTextBlock() {
        Task {
            await state.perform { _ = try await state.service.addText(state.projectID, text: "") }
            if state.error == nil, let newBlock = state.project?.blocks.last {
                jumpToSection(newBlock.id)
            }
        }
    }
    private func syncRunTray(_ runs: [ChemistryRun]) {
        if ChemistryRunTray.shouldExpand(runs: runs, previousCount: observedRunCount) { showRuns = true }
        observedRunCount = runs.count
    }
    private func requestPreparation(_ id: UUID) {
        if sheet != nil { pendingPreparation = id; sheet = nil }
        else { onPrepareStructure?(id) }
    }
    private var runList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach((state.project?.runs ?? []).reversed()) { run in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(run.input.title + " · " + chemistryMethodTitle(run.method)).font(.headline)
                            Text(state.environmentTitle(run.environmentID) + " · " + run.status.displayTitle).font(.caption).foregroundStyle(.secondary)
                            if let energy = run.result?["energy"]?.number { Text("\(energy.formatted()) " + (run.result?["units"]?.string ?? "")) }
                            if let reason = run.result?["stopReason"]?.string, reason != "evaluated" {
                                Text(reason == "converged" ? chemistryText("Converged", "已收敛") : (reason == "stalled" ? chemistryText("Stopped making progress · not converged", "优化停滞 · 未收敛") : chemistryText("Iteration limit reached · not converged", "达到迭代上限 · 未收敛")))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let error = run.error { DisclosureGroup(chemistryText("Details", "详情")) { Text(error).font(.caption).textSelection(.enabled) } }
                        }
                        Spacer()
                        if [.queued, .running].contains(run.status) {
                            ProgressView()
                            Button(chemistryText("Stop", "停止")) { Task { await state.cancel(runID: run.id) } }
                        } else if run.status == .succeeded, run.result?["cjson"] != nil || run.result?["molblock"] != nil {
                            Button(chemistryText("Apply structure", "应用结构")) {
                                Task { await state.perform { _ = try await state.service.apply(state.projectID, runID: run.id, expectedObjectRevision: run.input.revision) } }
                            }.disabled(state.project?.objects.first(where: { $0.id == run.input.id }) != run.input)
                        }
                    }.padding(.horizontal)
                }
            }.padding(.vertical, 8)
        }
    }
}
