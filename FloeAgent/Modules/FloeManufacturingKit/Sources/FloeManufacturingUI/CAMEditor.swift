// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UniformTypeIdentifiers
import FloeManufacturingCore

struct CAMEditor: View {
    var model:ManufacturingModel? = nil
    let directory:URL
    let apply:(ManufacturingStudy)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft:ManufacturingStudy
    @State private var importing = false
    @State private var readingMesh = false
    @State private var meshSize: String?
    @State private var scale = 1.0
    @State private var problem = ""
    @State private var parameters:ParameterOwner?
    @State private var confirmingRemoval = false
    @State private var selecting = false
    @State private var selectedIDs = Set<String>()
    @State private var reviewRoute:ReviewRoute?
    private enum Route:Hashable { case tool(String),operation(String) }
    private struct ParameterOwner:Identifiable { let id = UUID(); let scope:ManufacturingParameterScope }
    private enum ReviewRoute:Identifiable {
        case review,batch,templates(String?),saveTemplate(String)
        var id:String {
            switch self {
            case .review: "review"
            case .batch: "batch"
            case .templates(let id): "templates:" + (id ?? "append")
            case .saveTemplate(let id): "save:" + id
            }
        }
    }
    init(model:ManufacturingModel? = nil,study:ManufacturingStudy,directory:URL,apply:@escaping(ManufacturingStudy)->Void) {
        var value = study
        if value.cam == nil { value.cam = .init(tools:[.researchExample()],operations:[]) }
        _draft = State(initialValue:value); self.model = model; self.directory = directory; self.apply = apply
    }
    private var usesCAD: Bool { draft.source.documentID.hasPrefix("cad:") }
    private var requiresSourceUpdate: Bool { model?.requiresSourceUpdate == true }
    private var differsFromSaved: Bool {
        guard let saved = model?.lastSavedStudy else { return true }
        return (try? saved.fingerprint()) != (try? draft.fingerprint())
    }
    var body:some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent(L("已启用工序","Enabled operations")) {
                        Text("\(draft.cam?.enabledOperations.count ?? 0) / \(draft.cam?.operations.count ?? 0)").monospacedDigit()
                    }
                    if requiresSourceUpdate {
                        Label(L("需要同步 CAD 模型。可先调整工序，回加工首页同步后再生成刀路。","CAD update required. Edit operations now, then update the model in Machining before generating."),systemImage:"exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.orange)
                    } else if let model, differsFromSaved {
                        Button { reviewRoute = .review } label: {
                            Label(model.lastSavedStudy == nil
                                  ? L("尚未保存结果，点按核对工序与几何。","No saved result yet. Tap to review operations and geometry.")
                                  : L("工序已更改，原刀路已失效。点按查看差异与几何检查。","Operations changed; old toolpaths are stale. Tap to review differences and geometry."),
                                  systemImage:"checklist")
                                .font(.footnote)
                        }.accessibilityIdentifier("cam.reviewBanner")
                    }
                    if draft.cam?.tools.isEmpty == true {
                        Label(L("先添加刀具，再添加工序并核对尺寸。","Add a tool first, then add an operation and check its dimensions."),systemImage:"wrench.and.screwdriver")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if draft.cam?.operations.isEmpty == true {
                        Label(L("添加工序后，点按工序设置刀具与尺寸。", "Add an operation, then tap it to set the tool and dimensions."), systemImage:"list.number")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text(L("工序按顺序加工剩余材料。向右轻扫可启用、停用、复制或存为模板。","Operations use the remaining stock in order. Swipe right to enable, disable, duplicate or save as a template.")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section(L("刀具库","Tool library")) {
                    ForEach(draft.cam?.tools ?? []) { tool in
                        NavigationLink(value:Route.tool(tool.id)) {
                            VStack(alignment:.leading,spacing:4) {
                                Text(tool.name)
                                Text(toolKind(tool.kind)+String(format:" · Ø%.2f mm · %.2f mm",tool.diameterMM,tool.cuttingLengthMM)).font(.caption).foregroundStyle(.secondary)
                            }
                        }.accessibilityIdentifier("cam.tool."+tool.id)
                    }.onDelete(perform:deleteTools)
                    Menu {
                        ForEach(["flatEndMill","ballNose","drill"],id:\.self) { kind in
                            Button(toolKind(kind)) { draft.cam?.tools.append(.researchExample(kind:kind)); problem = "" }
                        }
                    } label: { Label(L("添加刀具","Add tool"),systemImage:"plus") }.disabled((draft.cam?.tools.count ?? 0) >= 8).accessibilityIdentifier("cam.addTool")
                }
                Section {
                    ForEach(Array((draft.cam?.operations ?? []).enumerated()), id: \.element.id) { offset, op in
                        if selecting {
                            HStack {
                                Button { toggleSelection(op.id) } label: {
                                    HStack {
                                        Image(systemName: selectedIDs.contains(op.id) ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selectedIDs.contains(op.id) ? Color.accentColor : .secondary)
                                        operationLabel(offset:offset,op:op)
                                    }.contentShape(.rect)
                                }.buttonStyle(.plain).accessibilityIdentifier("cam.select."+op.id)
                                Spacer(minLength:4)
                                Button { moveOperation(op.id,by:-1) } label: { Image(systemName:"chevron.up").frame(width:36,height:36) }
                                    .buttonStyle(.borderless).disabled(offset == 0).accessibilityLabel(L("上移","Move up"))
                                Button { moveOperation(op.id,by:1) } label: { Image(systemName:"chevron.down").frame(width:36,height:36) }
                                    .buttonStyle(.borderless).disabled(offset == (draft.cam?.operations.count ?? 0) - 1).accessibilityLabel(L("下移","Move down"))
                            }
                        } else {
                            NavigationLink(value:Route.operation(op.id)) { operationLabel(offset:offset,op:op) }
                                .accessibilityIdentifier("cam.operation."+op.id)
                                .swipeActions(edge:.leading, allowsFullSwipe:false) {
                                    Button(op.enabled ? L("停用", "Disable") : L("启用", "Enable")) {
                                        if let index = draft.cam?.operations.firstIndex(where: { $0.id == op.id }) {
                                            draft.cam?.operations[index].enabled.toggle()
                                        }
                                    }.tint(.indigo)
                                    Button(L("复制","Duplicate")) { duplicate(op) }.tint(.teal)
                                        .disabled((draft.cam?.operations.count ?? 0) >= 12)
                                    Button(L("存模板","Template")) { reviewRoute = .saveTemplate(op.id) }.tint(.blue)
                                }
                                .swipeActions(edge:.trailing, allowsFullSwipe:false) {
                                    Button(L("上移","Move up")) { moveOperation(op.id,by:-1) }.disabled(offset == 0).tint(.gray)
                                    Button(L("下移","Move down")) { moveOperation(op.id,by:1) }.disabled(offset == (draft.cam?.operations.count ?? 0) - 1).tint(.gray)
                                }
                        }
                    }.onMove { from,to in draft.cam?.operations.move(fromOffsets:from,toOffset:to) }
                    .onDelete { indices in
                        let removed = indices.map { draft.cam!.operations[$0].id }
                        draft.cam?.operations.remove(atOffsets:indices)
                        selectedIDs.subtract(removed)
                    }
                    if selecting {
                        VStack(spacing:6) {
                            HStack {
                                Button(L("全选","Select all")) { selectedIDs = Set(draft.cam?.operations.map(\.id) ?? []) }.font(.footnote)
                                Button(L("全不选","Select none")) { selectedIDs.removeAll() }.font(.footnote).disabled(selectedIDs.isEmpty)
                                Spacer()
                                Button(L("批量修改（\(selectedIDs.count)）","Batch edit (\(selectedIDs.count))")) { reviewRoute = .batch }
                                    .font(.footnote.weight(.semibold)).disabled(selectedIDs.isEmpty).accessibilityIdentifier("cam.batchEdit")
                            }
                            HStack(spacing:12) {
                                Button { batchMoveSelection(by:-1) } label: { Label(L("上移所选","Move up"),systemImage:"chevron.up") }
                                    .font(.footnote).disabled(!canMoveSelection(by:-1)).accessibilityIdentifier("cam.batchMoveUp")
                                Button { batchMoveSelection(by:1) } label: { Label(L("下移所选","Move down"),systemImage:"chevron.down") }
                                    .font(.footnote).disabled(!canMoveSelection(by:1)).accessibilityIdentifier("cam.batchMoveDown")
                                Button { duplicateSelected() } label: { Label(L("复制所选","Duplicate"),systemImage:"plus.square.on.square") }
                                    .font(.footnote).disabled(!canDuplicateSelection).accessibilityIdentifier("cam.batchDuplicate")
                            }
                            Text(L("移动与复制只改草稿：取消可放弃全部更改；点按“应用”保存后旧刀路失效。","Moves and copies only edit the draft: Cancel discards them; Apply saves and invalidates old toolpaths."))
                                .font(.caption).foregroundStyle(.secondary)
                        }.frame(minHeight:36)
                    } else {
                        HStack {
                            Menu {
                                ForEach(["face","pocket","contour","drill","surfaceRaster","swarf"],id:\.self) { strategy in
                                    Button(strategyName(strategy)) { addOperation(strategy) }
                                }
                            } label: { Label(L("添加工序","Add operation"),systemImage:"plus") }
                                .disabled((draft.cam?.operations.count ?? 0) >= 12 || (draft.cam?.tools.isEmpty ?? true)).accessibilityIdentifier("cam.addOperation")
                            Spacer()
                            Button { reviewRoute = .templates(nil) } label: { Label(L("从模板添加","Add from template"),systemImage:"square.on.square") }
                                .font(.footnote).disabled((draft.cam?.tools.isEmpty ?? true) || (draft.cam?.operations.count ?? 0) >= 12)
                                .accessibilityIdentifier("cam.addFromTemplate")
                        }.frame(minHeight:36)
                    }
                } header: {
                    HStack {
                        Text(L("执行顺序","Operation order"))
                        Spacer()
                        if !(draft.cam?.operations.isEmpty ?? true) {
                            Button(selecting ? L("完成选择","Done selecting") : L("选择","Select")) {
                                selecting.toggle(); if !selecting { selectedIDs.removeAll() }
                            }.font(.footnote).accessibilityIdentifier("cam.selectToggle")
                        }
                    }
                }
                if selecting, selectedIDs.count == 1, let id = selectedIDs.first,
                   let op = draft.cam?.operations.first(where:{ $0.id == id }) {
                    Section {
                        Button { reviewRoute = .saveTemplate(id) } label: {
                            Label(L("将“\(op.name)”存为模板","Save “\(op.name)” as template"),systemImage:"square.and.arrow.down")
                        }.accessibilityIdentifier("cam.saveSelectedTemplate")
                        Button { reviewRoute = .templates(id) } label: {
                            Label(L("用模板替换“\(op.name)”","Replace “\(op.name)” from template"),systemImage:"arrow.triangle.2.circlepath")
                        }.accessibilityIdentifier("cam.replaceFromTemplate")
                    }
                }
                Section(L("曲面参考模型","Surface reference model")) {
                    if let mesh = draft.cam?.partMesh {
                        if draft.source.documentID.hasPrefix("mesh:") {
                            Label(String(draft.source.documentID.dropFirst(5)), systemImage: "cube")
                                .lineLimit(2).truncationMode(.middle)
                        }
                        LabeledContent(L("三角面","Triangles"),value:mesh.triangles.count.formatted())
                        if let meshSize {
                            LabeledContent(L("尺寸 XYZ", "Size XYZ"), value: meshSize)
                                .monospacedDigit().accessibilityIdentifier("cam.mesh.size")
                        }
                        if !usesCAD { Button(L("移除参考网格","Remove reference mesh"),role:.destructive) { draft.cam?.partMesh = nil; meshSize = nil } }
                    }
                    if usesCAD {
                        Label(L("参考网格来自当前 CAD。需要更换时，请回到 CAD 更新模型。","This mesh comes from CAD. Return to CAD to update it."),systemImage:"link")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Picker(L("文件长度单位","File length unit"),selection:$scale) { Text("mm").tag(1.0); Text("inch").tag(25.4); Text("m").tag(1000.0) }
                        Button(draft.cam?.partMesh == nil ? L("导入 STL / OBJ","Import STL / OBJ") : L("替换 STL / OBJ","Replace STL / OBJ"),systemImage:"folder") { importing = true }.accessibilityIdentifier("cam.importMesh")
                        Text(L("单位只用于下次导入，保留模型坐标。限 32 MB，OBJ 需已三角化。","Units apply to the next import. Coordinates are preserved. Use a triangulated mesh up to 32 MB.")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button(L("移除 CAM 工序与刀具库","Remove CAM operations and library"),role:.destructive) { confirmingRemoval = true }
                        .confirmationDialog(L("移除所有铣削工序和刀具？参考网格会保留。","Remove all milling operations and tools? The reference mesh will be kept."), isPresented: $confirmingRemoval, titleVisibility: .visible) {
                            Button(L("移除","Remove"), role: .destructive) {
                                var edited = draft
                                edited.cam?.operations = []
                                edited.cam?.tools = []
                                if edited.cam?.partMesh == nil { edited.cam = nil }
                                do { try edited.validate(requireOperations:false); apply(edited); dismiss() } catch { problem = error.localizedDescription }
                            }
                        }
                }
            }
            .disabled(readingMesh)
            .overlay {
                if readingMesh {
                    ProgressView(L("正在读取网格", "Reading mesh"))
                        .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if !problem.isEmpty {
                    HStack {
                        Label(problem, systemImage: "exclamationmark.triangle").font(.callout).textSelection(.enabled).accessibilityIdentifier("cam.error")
                        Spacer()
                        Button { problem = "" } label: { Image(systemName: "xmark.circle.fill").frame(width:44,height:44) }
                            .accessibilityLabel(L("关闭", "Close"))
                    }.padding(.horizontal).background(.bar)
                }
            }
            .navigationTitle(L("刀具与工序","Tools and operations"))
            .navigationDestination(for:Route.self) { route in
                switch route {
                case .tool(let id):
                    if let item = draft.cam?.tools.first(where:{ $0.id == id }) {
                        CAMToolEditor(tool:toolBinding(item)) { parameters = .init(scope:.tool(id)) }
                    }
                case .operation(let id):
                    if let item = draft.cam?.operations.first(where:{ $0.id == id }) {
                        CAMOperationEditor(operation:operationBinding(item),tools:draft.cam?.tools ?? [],hasMesh:draft.cam?.partMesh != nil) { parameters = .init(scope:.operation(id)) }
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button(L("取消","Cancel")) { dismiss() } }
                ToolbarItem(placement:.topBarLeading) {
                    Button { reviewRoute = .review } label: { Label(L("差异复核","Review diff"),systemImage:"checklist") }
                        .accessibilityIdentifier("cam.openReview")
                }
                ToolbarItem(placement:.primaryAction) { EditButton().disabled(readingMesh || selecting).accessibilityIdentifier("cam.reorder") }
                ToolbarItem(placement:.confirmationAction) { Button(L("应用","Apply")) {
                    do {
                        var edited = draft
                        if let cam = edited.cam {
                            for operation in cam.enabledOperations {
                                if let hint = operation.setupHint(tools: cam.tools, hasMesh: cam.partMesh != nil) {
                                    problem = operation.name + " · " + hint
                                    return
                                }
                            }
                        }
                        if edited.cam?.tools.isEmpty == true && edited.cam?.operations.isEmpty == true && edited.cam?.partMesh == nil { edited.cam = nil }
                        try edited.validate(requireOperations:false); apply(edited); dismiss()
                    } catch { problem = error.localizedDescription }
                }.disabled(readingMesh).accessibilityIdentifier("cam.apply") }
            }
            .fileImporter(isPresented:$importing,allowedContentTypes:[UTType(filenameExtension:"stl") ?? .data, UTType(filenameExtension:"obj") ?? .data]) { result in
                switch result {
                case .success(let url): importMesh(url)
                case .failure(let error): problem = error.localizedDescription
                }
            }
            .task(id: draft.cam?.partMesh == nil ? nil : draft.source.contentSHA256) {
                guard let mesh = draft.cam?.partMesh else { meshSize = nil; return }
                meshSize = nil
                let size = await Task.detached(priority: .userInitiated) { Self.dimensions(mesh) }.value
                if !Task.isCancelled { meshSize = size }
            }
            .sheet(item:$parameters) { owner in
                ParameterEditor(study:draft,directory:directory,scope:owner.scope) { draft = $0 }
            }
            .sheet(item:$reviewRoute) { route in
                switch route {
                case .review:
                    if let model {
                        CAMReviewView(model:model,draft:draft)
                    } else {
                        CAMReviewView(study:draft,baseline:nil,artifact:nil,sourceNeedsUpdate:false) { format in
                            let report = try CAMReviewReport.build(study:draft,baseline:nil,artifact:nil,sourceNeedsUpdate:false)
                            let data = format == .json ? try report.encoded() : Data(report.markdown(zh:prefersChinese()).utf8)
                            let url = directory.appendingPathComponent("cam-review-report."+format.fileExtension)
                            try ManufacturingArchive.writeVerified(data,to:url,limit:ManufacturingArchive.draftByteLimit)
                            return url
                        }
                    }
                case .batch:
                    CAMBatchEditSheet(study:draft,selectedIDs:selectedIDs) { edit in
                        do {
                            let result = try edit.apply(to:draft,operationIDs:selectedIDs)
                            draft = result.study
                            problem = result.skipped.isEmpty ? "" : L("已更新 \(result.changedOperationIDs.count) 道工序；未记录主轴转速的工序跳过了转速设置。","Updated \(result.changedOperationIDs.count) operations; spindle RPM was skipped where not recorded.")
                        } catch { problem = error.localizedDescription }
                    }
                case .templates(let replacing):
                    CAMTemplateLibrarySheet(directory:directory,model:model,study:draft,replacingOperationID:replacing) { edited in
                        draft = edited; problem = ""
                    }
                case .saveTemplate(let id):
                    if let op = draft.cam?.operations.first(where:{ $0.id == id }) {
                        CAMSaveTemplateSheet(directory:directory,model:model,operation:op,tool:draft.cam?.tools.first { $0.id == op.toolID }) { _ in }
                    }
                }
            }
        }.presentationDetents([.large])
    }
    private func operationLabel(offset:Int,op:ManufacturingCAM.Operation) -> some View {
        HStack {
            Text((offset + 1).formatted()).font(.subheadline.weight(.semibold)).monospacedDigit()
                .frame(minWidth: 30, minHeight: 30)
                .foregroundStyle(op.enabled ? Color.accentColor : .secondary)
                .background((op.enabled ? Color.accentColor : .secondary).opacity(0.12), in: Circle())
            VStack(alignment:.leading,spacing:4) {
                Text(op.name).strikethrough(!op.enabled).foregroundStyle(.primary)
                if !op.enabled {
                    Text(L("已停用", "Disabled")).font(.caption).foregroundStyle(.secondary)
                }
                Text(strategyName(op.strategy)+" · "+(draft.cam?.tools.first { $0.id == op.toolID }?.name ?? L("未选择刀具","No tool"))).font(.caption).foregroundStyle(.secondary)
                if op.enabled, let message = op.setupHint(tools: draft.cam?.tools ?? [], hasMesh: draft.cam?.partMesh != nil) {
                    Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }
    private func toggleSelection(_ id:String) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }
    private var orderedSelectedIndices:[Int] {
        (draft.cam?.operations ?? []).enumerated().filter { selectedIDs.contains($0.element.id) }.map(\.offset)
    }
    private func canMoveSelection(by offset:Int) -> Bool {
        let indices = orderedSelectedIndices
        guard let count = draft.cam?.operations.count, indices.count == selectedIDs.count,
              let first = indices.first, let last = indices.last else { return false }
        return offset < 0 ? first > 0 : last + 1 < count
    }
    private var canDuplicateSelection:Bool {
        !selectedIDs.isEmpty && ((draft.cam?.operations.count ?? 0) + selectedIDs.count) <= 12
    }
    private func batchMoveSelection(by offset:Int) {
        do { draft = try CAMSequenceEdit.moving(draft,operationIDs:selectedIDs,by:offset) }
        catch { problem = error.localizedDescription }
    }
    private func duplicateSelected() {
        do {
            let result = try CAMSequenceEdit.duplicating(draft,operationIDs:selectedIDs)
            var edited = result.study
            for id in result.newOperationIDs {
                if let index = edited.cam?.operations.firstIndex(where:{ $0.id == id }) {
                    edited.cam?.operations[index].name += L(" 副本"," copy")
                }
            }
            draft = edited
            selectedIDs = Set(result.newOperationIDs)
        } catch { problem = error.localizedDescription }
    }
    private func moveOperation(_ id:String,by offset:Int) {
        do { draft = try CAMSequenceEdit.moving(draft,operationID:id,by:offset) }
        catch { problem = error.localizedDescription }
    }
    private func toolBinding(_ item:ManufacturingCAM.Tool) -> Binding<ManufacturingCAM.Tool> {
        Binding(get: { draft.cam?.tools.first { $0.id == item.id } ?? item }, set: { value in
            guard let index = draft.cam?.tools.firstIndex(where: { $0.id == item.id }) else { return }
            draft.cam?.tools[index] = value
        })
    }
    private func operationBinding(_ item:ManufacturingCAM.Operation) -> Binding<ManufacturingCAM.Operation> {
        Binding(get: { draft.cam?.operations.first { $0.id == item.id } ?? item }, set: { value in
            guard let index = draft.cam?.operations.firstIndex(where: { $0.id == item.id }) else { return }
            draft.cam?.operations[index] = value
        })
    }
    private func deleteTools(_ indices:IndexSet) {
        let referenced = Set(draft.cam?.operations.map(\.toolID) ?? [])
        guard let tools = draft.cam?.tools, indices.allSatisfy(tools.indices.contains) else { return }
        if indices.contains(where:{ referenced.contains(tools[$0].id) }) { problem = L("请先更换使用此刀具的工序。","Reassign operations before removing their tool."); return }
        draft.cam?.tools.remove(atOffsets:indices)
    }
    private func duplicate(_ op:ManufacturingCAM.Operation) {
        guard (draft.cam?.operations.count ?? 0) < 12 else { return }
        var copy = op; copy.id = UUID().uuidString.lowercased(); copy.name += L(" 副本"," copy")
        let index = (draft.cam?.operations.firstIndex { $0.id == op.id } ?? -1)+1
        draft.cam?.operations.insert(copy,at:index)
    }
    private func addOperation(_ strategy:String) {
        guard let tool = draft.cam?.tools.first(where: { $0.supports(strategy: strategy) }) else {
            problem = strategy == "drill" ? L("请先在刀具库添加钻头。", "Add a drill to the tool library first.") :
                L("请先在刀具库添加平底铣刀或球头铣刀。", "Add a flat end mill or ball nose to the tool library first.")
            return
        }
        problem = ""
        var op = ManufacturingCAM.Operation(name:strategyName(strategy),strategy:strategy,toolID:tool.id)
        op.frame = draft.machineSetup?.coordinateFrame ?? .init(originMM: [0,0,draft.stock.zMaxMM])
        if draft.machineSetup?.kind == .milling5AxisAC {
            op.acSeed = [0,0,50,0,0]
            if let index = draft.cam?.tools.firstIndex(where: { $0.id == tool.id }), draft.cam?.tools[index].gaugeLengthMM == nil {
                draft.cam?.tools[index].gaugeLengthMM = 50
            }
        }
        if strategy == "drill" { op.holesUVMM = [[0,0]] }
        draft.cam?.operations.append(op)
    }
    private nonisolated static func dimensions(_ mesh: ManufacturingCAM.Mesh) -> String? {
        guard let first = mesh.vertices.first, first.count == 3 else { return nil }
        var low = first, high = first
        for point in mesh.vertices {
            guard point.count == 3 else { return nil }
            for i in 0..<3 { low[i] = min(low[i], point[i]); high[i] = max(high[i], point[i]) }
        }
        return (0..<3).map { (high[$0] - low[$0]).formatted(.number.precision(.fractionLength(0...3))) }
            .joined(separator: " × ") + " mm"
    }
    private nonisolated static func readMesh(_ url: URL, scale: Double) throws -> ManufacturingMeshImport.Imported {
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard (try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max) <= 32_000_000 else { throw ManufacturingError.invalid("mesh file budget") }
        return try ManufacturingMeshImport.read(Data(contentsOf:url),extension:url.pathExtension,scaleToMM:scale)
    }
    private func importMesh(_ url: URL) {
        guard !readingMesh else { return }
        let unit = scale
        readingMesh = true; problem = ""
        Task {
            defer { readingMesh = false }
            do {
                let imported = try await Task.detached(priority: .userInitiated) { try Self.readMesh(url, scale: unit) }.value
                draft.cam?.partMesh = imported.mesh
                let digest = ManufacturingStudy.digest(Data((imported.contentSHA256+";scaleToMM=\(unit)").utf8))
                draft.source = .init(documentID:"mesh:"+url.lastPathComponent,revision:draft.source.revision+1,contentSHA256:digest)
            } catch ManufacturingError.invalid(let reason) {
                if reason.contains("budget") || reason.contains("input size") {
                    problem = L("请将网格精简到 32 MB、12 万个顶点和 18 万个三角面以内。","Reduce the mesh to 32 MB, 120,000 vertices and 180,000 triangles or fewer.")
                } else if reason.contains("coordinate") {
                    problem = L("坐标无效。请检查文件单位和模型位置。","Invalid coordinates. Check file units and model position.")
                } else {
                    problem = L("无法读取网格。请检查三角面是否完整，移除退化面后重新导出 STL 或 OBJ。","Couldn’t read the mesh. Check for missing or degenerate triangles and export STL or OBJ again.")
                }
            } catch { problem = error.localizedDescription }
        }
    }
}

func strategyName(_ kind:String) -> String {
    switch kind {
    case "face": L("面铣","Facing")
    case "pocket": L("圆形型腔","Circular pocket")
    case "contour": L("轮廓","Contour")
    case "drill": L("孔加工","Hole machining")
    case "surfaceRaster": L("曲面栅格","Surface raster")
    case "swarf": L("侧刃五轴","Five-axis swarf")
    default: kind
    }
}
func toolKind(_ kind:String) -> String {
    switch kind { case "flatEndMill": L("平底铣刀","Flat end mill"); case "ballNose": L("球头铣刀","Ball nose"); case "drill": L("钻头","Drill"); default:kind }
}
#endif
