// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeCAD
import FloeManufacturingCore
import FloeManufacturingUI
import FloeWorkspace

/// A host action inside the CAD editor. Printing and subtractive machining
/// retain their existing service/session owners underneath this common entry.
@MainActor
struct CADManufacturingEntry: ViewModifier {
    let document: FloeCADDocument
    var directory: URL? = nil
    var ownerID: UUID? = nil
    var available = true
    var offered = true
    let onPreparePrint: () -> Void
    var onAssistant: (() -> Void)? = nil
    var onImportProgram: (() -> Void)? = nil
    @Environment(\.cadWorkbenchTransientlyCovered) private var alreadyCovered
    @State private var presented = false
    @State private var afterClose: Followup?
    private enum Followup: Equatable { case printing, assistant, program }
    func body(content: Content) -> some View {
        content
            .environment(\.cadWorkbenchTransientlyCovered, alreadyCovered || presented)
            .environment(\.cadManufacturingMenuAction, offered ? CADManufacturingMenuAction(
                isEnabled: available && !document.isClosed && !document.isReadOnly,
                perform: { presented = true }
            ) : nil)
            .fullScreenCover(isPresented: $presented, onDismiss: {
                let action = afterClose; afterClose = nil
                guard available, !document.isClosed else { return }
                if action == .program { onImportProgram?() }
                else if action == .printing { onPreparePrint() }
                else if action == .assistant { onAssistant?() }
            }) {
                CADManufacturingHome(document: document, directory: directory ?? Self.workspaceDirectory(document), ownerID: ownerID,
                    onPrint: { afterClose = .printing; presented = false },
                    onAssistant: onAssistant == nil ? nil : { afterClose = .assistant; presented = false },
                    onImportProgram: onImportProgram == nil ? nil : { afterClose = .program; presented = false },
                    onReturn: { presented = false })
            }
            .onChange(of: document.isClosed) { _, closed in if closed { presented = false; afterClose = nil } }
    }
    static func workspaceDirectory(_ document: FloeCADDocument) -> URL {
        CADMachiningCompanion.directory(forCADURL:document.url)
    }
}

@MainActor
private struct CADManufacturingHome: View {
    let document: FloeCADDocument
    let directory: URL
    let ownerID: UUID?
    let onPrint: () -> Void
    var onAssistant: (() -> Void)?
    var onImportProgram: (() -> Void)?
    let onReturn: () -> Void
    @State private var research: CADResearchRequest?
    @State private var opening: ManufacturingResearchFamily?
    @State private var openTask: Task<Void,Never>?
    @State private var problem: String?
    @State private var exitToAssistant: Bool?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(document.name, systemImage:"cube").font(.headline)
                        .lineLimit(2).truncationMode(.middle)
                    Text(IDELanguageRunText.t("打印和切削使用当前模型。程序仅供预览和复核。", "Printing and machining use this model. Imported programs are for preview and review only."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section(IDELanguageRunText.t("加工方式","Manufacturing process")) {
                    Button(action:onPrint) { Label(IDELanguageRunText.t("3D 打印","3D Printing"),systemImage:"printer") }
                        .accessibilityIdentifier("cad.manufacturing.printing")
                    NavigationLink {
                        CADCuttingSetupView(document:document,directory:directory,ownerID:ownerID,onAssistant:onAssistant,onReturn:onReturn)
                    } label: {
                        Label(IDELanguageRunText.t("切削加工与仿真","Machining and simulation"),systemImage:"wrench.and.screwdriver")
                    }.accessibilityIdentifier("cad.manufacturing.cutting")
                    if let onImportProgram {
                        Button(action:onImportProgram) {
                            Label(IDELanguageRunText.t("导入 G-code 预览","Import G-code for preview"),systemImage:"doc.viewfinder")
                        }.accessibilityIdentifier("cad.manufacturing.importProgram")
                    }
                }
                Section {
                    researchButton(.manufacturingCell,IDELanguageRunText.t("制造单元","Manufacturing cell"),"gearshape.2")
                    researchButton(.virtualMachine,IDELanguageRunText.t("虚拟机床","Virtual machine tool"),"cube.transparent")
                    researchButton(.engineeringAnalysis,IDELanguageRunText.t("材料与工程分析","Materials and engineering analysis"),"function")
                } header: { Text(IDELanguageRunText.t("仿真与分析","Simulation and analysis")) }
                footer: {
                    Text(IDELanguageRunText.t("各自的设置和结果随此工程保存。首次打开提供可编辑示例，无需先创建实体。","Each tool keeps its setup and results with this project. Start with an editable example even before creating a solid."))
                }
                if let problem { Text(problem).font(.footnote).foregroundStyle(.orange).textSelection(.enabled) }
            }
            .disabled(opening != nil)
            .navigationTitle(IDELanguageRunText.t("加工","Manufacture"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button(IDELanguageRunText.t("完成","Done"),action:onReturn)
                        .accessibilityIdentifier("cad.manufacturing.done")
                }
                if let onAssistant { ToolbarItem(placement:.primaryAction) {
                    Button(IDELanguageRunText.t("作品助手","Work assistant"),systemImage:"sparkles",action:onAssistant)
                        .accessibilityIdentifier("cad.manufacturing.assistant")
                } }
            }
        }
        .onDisappear { openTask?.cancel(); openTask = nil }
        .fullScreenCover(item:$research,onDismiss:{
            guard let assistant = exitToAssistant else { return }
            exitToAssistant = nil
            if assistant { onAssistant?() } else { onReturn() }
        }) { request in
            CADResearchSurface(request:request,assistantAvailable:onAssistant != nil) { assistant in
                exitToAssistant = assistant; research = nil
            }
        }
    }

    private func researchButton(_ family:ManufacturingResearchFamily,_ title:String,_ symbol:String) -> some View {
        Button {
            guard opening == nil else { return }
            opening = family; problem = nil
            openTask = Task { @MainActor in
                defer { opening = nil; openTask = nil }
                do {
                    let lease = try CADMachiningCompanion.storageLease(cadURL:document.url,directory:directory)
                    let sessions = try await ManufacturingSessions.openResearch(document:document,directory:directory,ownerID:ownerID,family:family)
                    try Task.checkCancellation()
                    research = .init(family:family,sessions:sessions,lease:lease)
                } catch { if !Task.isCancelled { problem = error.localizedDescription } }
            }
        } label: {
            HStack { Label(title,systemImage:symbol); Spacer(); if opening == family { ProgressView() } }
        }.accessibilityIdentifier("cad.manufacturing." + family.directoryName)
    }
}

private struct CADResearchRequest: Identifiable {
    let id = UUID()
    let family: ManufacturingResearchFamily
    let sessions: ManufacturingResearchSessions
    let lease: AnyObject
}

@MainActor private struct CADResearchSurface: View {
    let request: CADResearchRequest
    let assistantAvailable: Bool
    let finish: (Bool) -> Void
    @State private var problem: String?
    var body: some View {
        let sessions = request.sessions, family = request.family
        let directory = sessions.directory.appendingPathComponent(family.directoryName,isDirectory:true)
        let assistant: (() -> Void)? = assistantAvailable ? { save(assistant:true) } : nil
        Group {
            switch family {
            case .manufacturingCell:
                ManufacturingCellWorkbenchView(project:.demonstration(),directory:directory,sessions:sessions,
                                               onClose:{ save(assistant:false) },onAssistant:assistant)
            case .virtualMachine:
                VirtualMachineWorkbenchView(project:.demonstration(),directory:directory,sessions:sessions,
                                            onClose:{ save(assistant:false) },onAssistant:assistant)
            case .engineeringAnalysis:
                EngineeringWorkbenchView(directory:directory,sessions:sessions,onClose:{ save(assistant:false) },onAssistant:assistant)
            }
        }
        .alert(IDELanguageRunText.t("尚未保存","Not saved"),isPresented:Binding(get:{ problem != nil },set:{ if !$0 { problem = nil } })) {
            Button(IDELanguageRunText.t("继续编辑","Keep editing"),role:.cancel) {}
        } message: { Text(problem ?? "") }
    }
    private func save(assistant:Bool) {
        let sessions = request.sessions, family = request.family
        guard !sessions.isBusy else {
            problem = IDELanguageRunText.t("请等待当前计算完成或先取消计算。","Wait for the calculation to finish or cancel it first.")
            return
        }
        do {
            try sessions.saveForExit(family)
            finish(assistant)
        } catch { problem = error.localizedDescription }
    }
}

@MainActor
private struct CADCuttingSetupView: View {
    let document: FloeCADDocument
    let directory: URL
    let ownerID: UUID?
    var onAssistant: (() -> Void)?
    let onReturn: () -> Void
    @State private var model: ManufacturingModel?
    @State private var update: ManufacturingSessions.CADUpdate?
    @State private var confirmingUpdate = false
    @State private var needsReview = false
    @State private var simulation: WorkbenchRequest?
    @State private var kind: ManufacturingMachineSetup.Kind = .milling3Axis
    @State private var problem: String?
    @State private var loading = false
    @State private var workbench: WorkbenchRequest?
    @State private var exitToAssistant: Bool?
    @State private var preparingWorkbench: Task<Void,Never>?
    private struct WorkbenchRequest: Identifiable { let id = UUID(); let model: ManufacturingModel; let storageLease: AnyObject }
    var body: some View {
        Form {
            if let model, update != nil || model.requiresSourceUpdate {
                Section {
                    Label(IDELanguageRunText.t("需要同步 CAD 模型","CAD update needed"),systemImage:"exclamationmark.triangle")
                        .foregroundStyle(.orange).accessibilityIdentifier("cad.manufacturing.stale")
                    Text(IDELanguageRunText.t("原工序和设置已保留。同步几何并重新生成刀路后，才能仿真和导出。","Your operations and settings are preserved. Update the geometry and regenerate toolpaths before simulation or export."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(IDELanguageRunText.t("从当前 CAD 更新模型","Update from current CAD")) {
                        if update != nil { confirmingUpdate = true }
                        else { Task { await check(model,ask:true) } }
                    }.disabled(loading || model.isBusy).accessibilityIdentifier("cad.manufacturing.refresh")
                    Button(IDELanguageRunText.t("编辑保留的工序与设置","Edit retained operations and settings")) {
                        do {
                            let lease = try CADMachiningCompanion.storageLease(cadURL:document.url,directory:directory)
                            workbench = .init(model:model,storageLease:lease)
                        } catch { problem = error.localizedDescription }
                    }.disabled(loading || model.isBusy).accessibilityIdentifier("cad.manufacturing.editSetup")
                }
            }
            Section(IDELanguageRunText.t("机床类型", "Machine type")) {
                Picker(IDELanguageRunText.t("类型", "Type"), selection: $kind) {
                    Text(IDELanguageRunText.t("数控车床", "CNC lathe")).tag(ManufacturingMachineSetup.Kind.lathe)
                    Text(IDELanguageRunText.t("三轴铣床", "3-axis mill")).tag(ManufacturingMachineSetup.Kind.milling3Axis)
                    Text(IDELanguageRunText.t("A/C 五轴铣床", "A/C 5-axis mill")).tag(ManufacturingMachineSetup.Kind.milling5AxisAC)
                    Text(IDELanguageRunText.t("车铣复合（单主轴）", "Single-spindle turn-mill")).tag(ManufacturingMachineSetup.Kind.turnMill)
                }.accessibilityIdentifier("cad.manufacturing.machine")
                if kind == .milling5AxisAC {
                    Text(IDELanguageRunText.t("采用相交 A/C 转台；其他五轴结构可在后续机床设置中扩展。", "Uses an intersecting A/C table. Other 5-axis layouts require their own machine definition."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if kind == .lathe || kind == .turnMill {
                    Text(IDELanguageRunText.t("车削轴为模型 Z 轴。初始型线来自模型的径向外包络，请先检查型线与装夹。", "The model Z axis is the turning axis. The initial profile is the model's radial envelope; check the profile and clamping first."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                if loading { ProgressView(IDELanguageRunText.t("正在准备模型", "Preparing model")) }
                if let model {
                    LabeledContent(IDELanguageRunText.t("模型", "Model"), value: document.name)
                    if needsReview {
                        Label(IDELanguageRunText.t("几何已更新，请复核毛坯、坐标系和装夹。","Geometry updated. Review stock, coordinates and fixtures."),systemImage:"checkmark.circle")
                            .font(.footnote)
                    }
                    Button(IDELanguageRunText.t("继续：毛坯与工序", "Continue to stock and operations"), action: openWorkbench)
                        .disabled(loading || model.isBusy || model.requiresSourceUpdate || update != nil)
                        .accessibilityIdentifier("cad.manufacturing.continue")
                    if model.artifact != nil && !model.requiresSourceUpdate && update == nil {
                        Button(IDELanguageRunText.t("查看已保存的加工仿真","Review saved simulation"),systemImage:"play.rectangle") {
                            prepare(simulate:true)
                        }.disabled(loading || model.isBusy).accessibilityIdentifier("cad.manufacturing.simulate")
                    }
                } else if !loading {
                    Button(IDELanguageRunText.t("重新准备模型", "Prepare model again")) { Task { await load() } }
                }
                if let problem { Text(problem).font(.footnote).foregroundStyle(.orange).textSelection(.enabled) }
            }
        }
        .navigationTitle(IDELanguageRunText.t("切削加工", "Machining"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id:document.exchangeChangeCount) {
            if let model { await check(model) } else { await load() }
        }
        .confirmationDialog(IDELanguageRunText.t("同步当前 CAD 几何？","Update to the current CAD geometry?"),
                            isPresented:$confirmingUpdate,titleVisibility:.visible,presenting:update) { proposal in
            Button(IDELanguageRunText.t("同步几何","Update geometry")) {
                guard let model else { return }
                do {
                    try ManufacturingSessions.confirmCADUpdate(proposal,document:document,model:model)
                    update = nil; problem = nil; needsReview = true
                } catch {
                    update = nil
                    problem = IDELanguageRunText.t("模型或工序已变化，请重新检查后更新。","The model or operations changed. Check again before updating.")
                }
            }.accessibilityIdentifier("cad.manufacturing.confirmUpdate")
            Button(IDELanguageRunText.t("取消","Cancel"),role:.cancel) {}
        } message: { proposal in
            Text(proposal.stockExpanded
                ? IDELanguageRunText.t("更新参考网格和车削型线，扩展圆料以容纳新模型，必要时调整采样。保留工序、刀具、机床和装夹。原刀路失效。","Update the mesh and turning profile, expand cylindrical stock and adjust sampling if needed. Operations, tools, machine and fixtures stay in place. Old toolpaths expire.")
                : IDELanguageRunText.t("更新参考网格和车削型线，保留工序、刀具、机床、毛坯和装夹。原刀路失效。","Update the mesh and turning profile. Keep operations, tools, machine, stock and fixtures. Old toolpaths expire."))
        }
        .onDisappear { preparingWorkbench?.cancel(); preparingWorkbench = nil }
        .fullScreenCover(item:$simulation) { request in
            if let result = request.model.artifact, !request.model.requiresSourceUpdate {
                CAMSimulationWorkbenchView(source:.study(request.model.study,result),directory:directory.appendingPathComponent("preview"))
            } else {
                Button(IDELanguageRunText.t("返回检查模型","Return to check model")) { simulation = nil }
            }
        }
        .fullScreenCover(item:$workbench,onDismiss:{
            guard let assistant = exitToAssistant else { return }
            exitToAssistant = nil
            if assistant { onAssistant?() } else { onReturn() }
        }) { request in
            ManufacturingWorkbenchView(model:request.model,hostedInCAD:true,beforeCalculate:{
                try await ManufacturingSessions.validateCADSource(document:document,model:request.model,ownerID:ownerID)
            },onClose:{ finish(request.model,assistant:false) },
              onAssistant:onAssistant == nil ? nil : { finish(request.model,assistant:true) })
        }
    }
    private func finish(_ model:ManufacturingModel,assistant:Bool) {
        do {
            try model.saveDraft()
            exitToAssistant = assistant; workbench = nil
        } catch { model.report(error) }
    }
    private func load() async {
        guard model == nil, !loading else { return }
        loading = true; defer { loading = false }; problem = nil
        do {
            let value = try await ManufacturingSessions.openCAD(document: document, directory: directory, ownerID: ownerID)
            try Task.checkCancellation(); model = value
            kind = value.study.machineSetup?.kind ?? legacyKind(value.study) ?? .milling3Axis
            update = try await ManufacturingSessions.pendingCADUpdate(document:document,model:value,ownerID:ownerID)
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }
    private func check(_ model: ManufacturingModel,ask:Bool = false) async {
        guard !loading, !model.isBusy else { return }
        loading = true; defer { loading = false }; problem = nil
        do {
            update = try await ManufacturingSessions.pendingCADUpdate(document:document,model:model,ownerID:ownerID)
            if ask && update != nil { confirmingUpdate = true }
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
    }
    // Pre-machine-selector projects already own explicit tool frames and
    // motion. Entering them must not run a machine conversion as a side effect.
    private func legacyKind(_ study:ManufacturingStudy) -> ManufacturingMachineSetup.Kind? {
        if study.turning.enabled {
            return study.milling.enabled || study.cam?.enabledOperations.isEmpty == false ? .turnMill : .lathe
        }
        if study.acMotion != nil || study.cam?.operations.contains(where:{ $0.acSeed != nil }) == true {
            return .milling5AxisAC
        }
        if study.milling.enabled || study.cam?.operations.isEmpty == false { return .milling3Axis }
        return nil
    }
    private func openWorkbench() { prepare(simulate:false) }
    private func prepare(simulate:Bool) {
        guard let model, !document.isClosed, !loading else { return }
        let selectedKind = kind
        loading = true; problem = nil
        preparingWorkbench = Task { @MainActor in
            defer { loading = false; preparingWorkbench = nil }
            do {
                try await ManufacturingSessions.validateCADSource(document: document, model: model, ownerID: ownerID)
                try Task.checkCancellation()
                guard kind == selectedKind else { throw ManufacturingError.stale }
                if simulate {
                    guard model.artifact != nil, !model.requiresSourceUpdate else { throw ManufacturingError.stale }
                    let lease = try CADMachiningCompanion.storageLease(cadURL:document.url,directory:directory)
                    simulation = .init(model:model,storageLease:lease)
                    return
                }
                if (model.study.machineSetup?.kind ?? legacyKind(model.study)) != selectedKind {
                    let b = model.study.stock.bounds
                    let frame = ManufacturingCAM.Frame(originMM: [(b.min[0]+b.max[0])/2, (b.min[1]+b.max[1])/2, b.max[2]])
                    let value = try model.study.applyingMachineSetup(.init(kind: selectedKind, coordinateFrame: frame))
                    try model.replaceStudy(value, expectedFingerprint: model.study.fingerprint())
                }
                try model.saveDraft()
                let lease = try CADMachiningCompanion.storageLease(cadURL:document.url,directory:directory)
                workbench = .init(model:model,storageLease:lease)
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}
#endif
