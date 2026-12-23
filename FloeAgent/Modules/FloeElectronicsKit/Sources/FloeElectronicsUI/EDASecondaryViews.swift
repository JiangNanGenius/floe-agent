// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import UniformTypeIdentifiers
import SceneKit
import FloeElectronicsCore
#if canImport(UIKit)
import UIKit
private typealias EDABezierPath=UIBezierPath
#elseif canImport(AppKit)
import AppKit
private typealias EDABezierPath=NSBezierPath
#endif

public struct EDAChecksView:View {
    @Bindable var session:EDWorkbenchSession
    let onFocus:((EDAFocusRequest)->Void)?
    @State private var boardID:UUID?
    public init(session:EDWorkbenchSession,onFocus:((EDAFocusRequest)->Void)?=nil){self.session=session;self.onFocus=onFocus}
    public var body:some View {List{
        Section{
            Button(edText("原理图电气检查","Check schematic")){Task{await session.runCheck()}}
            Picker("PCB",selection:$boardID){ForEach(session.project.boards){Text($0.name).tag(Optional($0.id))}}
            Button(edText("PCB 规则检查","Check board rules")){guard let id=boardID ?? session.project.boards.first?.id else{return};Task{await session.runCheck(boardID:id)}}
            if session.isChecking{HStack{ProgressView();Text(edText("正在检查…","Checking…"));Spacer();Button(edText("停止","Stop")){session.cancelCheck()}}}
        }.disabled(session.busy)
        if let report=session.ercReport {
            Section(edText("原理图检查结果","Schematic results")){
                if report.revision != session.revision{Text(edText("工程已修改，请重新检查。","The design changed. Run the check again.")).foregroundStyle(.orange)}
                if report.issues.isEmpty{Text(edText("本次检查未发现电气问题。","No electrical issues were found by this check."))}
                ForEach(report.issues){issue in Button{
                    guard report.revision == session.revision else { return }
                    if let raw = issue.details["sheetID"], let id = UUID(uuidString: raw),
                       let sheet = session.project.sheets.first(where: { $0.id == id }) {
                        // Pins are addressed individually in reports, but the link owns the inspector.
                        let ids = issue.code == "subsheet_label_missing" ? Set(issue.objectIDs.suffix(1)) : Set(issue.objectIDs)
                        let request = EDAFocusRequest(context: .schematic(sheetID: sheet.id),
                            positionMillimetres: issue.position ?? .zero, objectIDs: ids)
                        session.requestFocus(request)
                    } else if let sheet=session.project.sheets.first(where:{sheet in sheet.symbols.contains{issue.objectIDs.contains($0.id) || issue.objectIDs.contains($0.componentID)} || sheet.wires.contains{issue.objectIDs.contains($0.id)} || sheet.buses.contains{bus in issue.objectIDs.contains(bus.id) || (bus.entries ?? []).contains{issue.objectIDs.contains($0.id)}}}){
                        let request=EDAFocusRequest(context:.schematic(sheetID:sheet.id),positionMillimetres:issue.position ?? .zero,objectIDs:Set(issue.objectIDs));session.requestFocus(request);onFocus?(request)
                    }
                }label:{VStack(alignment:.leading){Text(issueTitle(issue.code)); if let port = issue.details["port"] { Text(port).font(.subheadline) }; Text(issue.severity.rawValue).font(.caption).foregroundStyle(.secondary)}}}
            }
        }
        if let report=session.drcReport {
            Section(edText("PCB 检查结果","Board results")){
                if report.revision != session.revision{Text(edText("工程已修改，请重新检查。","The design changed. Run the check again.")).foregroundStyle(.orange)}
                if report.issues.isEmpty{Text(edText("本次已支持的规则未发现问题。","No issues were found by the supported rules."))}
                ForEach(report.issues){issue in Button{
                    let ids=Set(issue.objects.map{$0.footprintID ?? $0.objectID}),request=EDAFocusRequest(context:.board(boardID:report.boardID),positionMillimetres:issue.position,objectIDs:ids);session.requestFocus(request);onFocus?(request)
                }label:{VStack(alignment:.leading){Text(issueTitle(issue.rule.rawValue));if let measured=issue.measured,let required=issue.required{Text(String(format:edText("实测 %.3f mm · 要求 %.3f mm","Measured %.3f mm · required %.3f mm"),measured,required)).font(.caption)}}}}
                DisclosureGroup(edText("检查范围与详细结果","Coverage and details")){Text(json(report)).font(.caption.monospaced()).textSelection(.enabled)}
            }
        }
    }.onAppear{boardID=boardID ?? session.project.boards.first?.id}}
    private func json<T:Encodable>(_ value:T)->String{let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys];return (try? encoder.encode(value)).flatMap{String(data:$0,encoding:.utf8)} ?? ""}
    private func issueTitle(_ code:String)->String {
        let names:[String:(String,String)]=["duplicate_reference":("元件编号重复","Duplicate reference"),"unannotated_component":("元件尚未编号","Unannotated component"),"missing_symbol":("缺少元件符号","Missing symbol"),"unplaced_component":("元件尚未放置","Unplaced component"),"duplicate_symbol_unit":("符号单元重复","Duplicate symbol unit"),"connected_no_connect":("不连接标记处已有连线","Connected no-connect marker"),"unconnected_pin":("引脚未连接","Unconnected pin"),"conflicting_outputs":("输出引脚冲突","Conflicting outputs"),"undriven_power":("电源引脚缺少驱动","Undriven power input"),"undriven_input":("输入引脚缺少驱动","Undriven input"),"geometry":("几何资料不完整","Incomplete geometry"),"copperClearance":("铜间净距","Copper clearance"),"trackWidth":("走线宽度","Track width"),"viaDiameter":("过孔直径","Via diameter"),"viaDrill":("过孔孔径","Via drill"),"viaAnnularWidth":("过孔焊环","Via annulus"),"boardEdge":("板边距离","Board edge clearance"),"keepout":("禁布区冲突","Keepout conflict"),"unconnectedNet":("网络尚未布通","Unrouted connection"),"bus_members_missing":("总线尚未声明成员","Bus members are not declared"),"bus_members_invalid":("总线成员名称不明确","Invalid bus member names"),"bus_entry_detached":("引出线未接到总线","Entry is detached from the bus"),"bus_entry_no_wire":("引出线尚未接线","Entry has no wire"),"bus_entry_ambiguous_nets":("引出端接触多个网络","Entry touches multiple nets"),"bus_entry_member_unidentified":("引出网络缺少成员标签","Entry net has no member label"),"bus_member_short":("不同总线成员已短接","Different bus members are shorted")]
        if code == "subsheet_pin_missing" { return edText("上级图页尚未放置对应端口", "Missing pin on parent sheet") }
        if code == "subsheet_label_missing" { return edText("子图缺少对应的层级端口", "Missing hierarchical label on subsheet") }
        if let name=names[code]{return edText(name.0,name.1)}
        return edText("需要检查的项目","Item requiring review")
    }
}

private struct EDAExportDocument:FileDocument {
    static var readableContentTypes:[UTType]{[.data]}
    var data:Data
    init(data:Data){self.data=data}
    init(configuration:ReadConfiguration)throws{guard let data=configuration.file.regularFileContents else{throw EDAError.invalid("export data")};self.data=data}
    func fileWrapper(configuration:WriteConfiguration)throws->FileWrapper{FileWrapper(regularFileWithContents:data)}
}
public struct EDAOutputsView:View {
    @Bindable var session:EDWorkbenchSession
    let onExportPreview:((EDAExchangeFile,UInt64)->Void)?
    private enum Pages { case all, current, selected }
    let currentSheetID: UUID?
    @State private var pages: Pages = .all
    @State private var chosenIDs: Set<UUID> = []
    @State private var selectionRevision: UInt64?
    @State private var outputFormat: EDAExportFormat?
    @State private var files:[EDAExchangeFile]=[]
    @State private var limitations:[String]=[]
    @State private var exportIssues:[EDAManufacturingIssue]=[]
    @State private var selected:EDAExchangeFile?
    @State private var exporting=false
    @State private var boardID:UUID?
    @State private var variant=""
    @State private var sourceRevision:UInt64?
    @State private var generationID:UUID?
    @State private var generationTask:Task<Void,Never>?
    @State private var generating=false
    @State private var showingReview=false
    @State private var surfaceLayers=Set(EDAGerberTechnicalLayer.maskPasteSilk.map(\.rawValue))
    @State private var assemblyLayers=Set(EDAGerberTechnicalLayer.assemblyOutlines.map(\.rawValue))
    public init(session: EDWorkbenchSession, currentSheetID: UUID? = nil,
                onExportPreview: ((EDAExchangeFile, UInt64) -> Void)? = nil) {
        self.session = session
        self.currentSheetID = currentSheetID
        self.onExportPreview = onExportPreview
    }
    public var body:some View{List{
        Section{
            Picker("PCB",selection:$boardID){ForEach(session.project.boards){Text($0.name).tag(Optional($0.id))}}
            Picker(edText("装配变体","Assembly variant"),selection:$variant){ForEach(session.project.variants,id:\.self){Text($0).tag($0)}}
            Button{showingReview=true}label:{Label(edText("BOM 与生产包复核…","BOM & production package review…"),systemImage:"checklist").frame(maxWidth:.infinity,minHeight:44)}
                .accessibilityIdentifier("electronics.outputs.productionReview")
        }
        Section(edText("工程与网络","Project and connectivity")){outputButtons([.project,.netlist])}
        Section(edText("制造与装配","Fabrication and assembly")){
            DisclosureGroup("Gerber"){
                outputButtons([.gerber])
                DisclosureGroup(edText("阻焊、钢网与丝印","Solder mask, paste and silkscreen")){
                    layerSelection(EDAGerberTechnicalLayer.maskPasteSilk,selection:$surfaceLayers)
                    Button(edText("生成所选图层","Generate selected layers")){generate(.gerberTechnical,gerberLayers:surfaceLayers.sorted())}.disabled(generating || surfaceLayers.isEmpty)
                }
                DisclosureGroup(edText("装配轮廓","Assembly outlines")){
                    layerSelection(EDAGerberTechnicalLayer.assemblyOutlines,selection:$assemblyLayers)
                    Button(edText("生成装配轮廓","Generate assembly outlines")){generate(.gerberTechnical,gerberLayers:assemblyLayers.sorted())}.disabled(generating || assemblyLayers.isEmpty)
                }
            }
            outputButtons([.excellon,.bom,.positions])
        }
        Section(edText("图纸","Drawings")) {
            outputButtons([.boardSVG])
            schematicControls.disabled(generating)
        }
        if generating {
            Section {
                ProgressView(edText("正在生成文件…","Generating files…"))
                Button(edText("取消", "Cancel"), role: .cancel) { generationTask?.cancel() }
            }
        }
        if let revision=sourceRevision,revision != session.revision{Section{Text(edText("工程已修改，请重新生成导出文件。","The design changed. Generate the files again.")).foregroundStyle(.orange)}}
        if !files.isEmpty{Section(edText("已生成文件","Generated files")){ForEach(files.indices,id:\.self){i in outputRow(files[i])}}}
        if !exportIssues.isEmpty{Section(edText("需要补全的设计信息","Design data required")){ForEach(Array(exportIssues.enumerated()),id:\.offset){_,issue in
            VStack(alignment:.leading){Text(issueTitle(issue.code));DisclosureGroup(edText("定位详情","Location details")){Text(issue.path+(issue.objectID.map{" · "+$0.uuidString} ?? "")).font(.caption.monospaced()).textSelection(.enabled)}}
        }}}
        if !limitations.isEmpty{Section{DisclosureGroup(edText("导出范围与说明","Export scope and details")){ForEach(limitations,id:\.self){Text($0).font(.caption)}}}}
    }.onAppear{boardID=boardID ?? session.project.boards.first?.id;variant=session.project.variants.contains(variant) ? variant:(session.project.variants.contains("Default") ? "Default":session.project.variants.first ?? "")}
    .onDisappear{generationTask?.cancel();generationID=nil;generating=false}
    .sheet(isPresented:$showingReview){
        NavigationStack{
            EDAProductionReviewView(session:session,boardID:boardID,variant:variant)
                .navigationTitle(edText("生产与 BOM 复核","Production & BOM review"))
                .edInlineNavigationTitle()
                .toolbar{ToolbarItem(placement:.confirmationAction){Button(edText("完成","Done")){showingReview=false}}}
        }
    }
    .fileExporter(isPresented:$exporting,document:EDAExportDocument(data:selected?.data ?? Data()),contentType:.data,defaultFilename:selected?.name ?? "Project.floeeda"){result in if case .failure(let error)=result{session.report(error,operation:"export")}}}
    // Matches the App's existing EngineeringPreviewKind.gerber extensions;
    // a component-only host keeps the original export action by default.
    private let previewExtensions:Set<String>=["gbr","ger","gerber","gtl","gbl","gts","gbs","gto","gbo","gko","gm1","gml","drl","xln"]
    @ViewBuilder private func outputRow(_ file:EDAExchangeFile)->some View{
        if let onExportPreview,previewExtensions.contains((file.name as NSString).pathExtension.lowercased()){
            HStack(spacing:8){
                Button{
                    guard let revision=sourceRevision,revision==session.revision else{return}
                    onExportPreview(file,revision)
                }label:{HStack{
                    Label(file.name,systemImage:"doc.viewfinder");Spacer()
                    VStack(alignment:.trailing){Text(edText("预览","Preview"));Text(ByteCountFormatter.string(fromByteCount:Int64(file.data.count),countStyle:.file)).font(.caption).foregroundStyle(.secondary)}
                }.frame(maxWidth:.infinity,minHeight:44).contentShape(Rectangle())}
                .buttonStyle(.plain)
                .accessibilityLabel(edText("预览 ","Preview ")+file.name)
                .accessibilityIdentifier("electronics.output.preview."+file.name)
                Button{selected=file;exporting=true}label:{Image(systemName:"square.and.arrow.up").frame(width:44,height:44).contentShape(Rectangle())}
                    .buttonStyle(.borderless)
                    .accessibilityLabel(edText("存储或分享 ","Save or share ")+file.name)
                    .accessibilityIdentifier("electronics.output.export."+file.name)
            }.disabled(sourceRevision != session.revision)
        }else{
            Button{selected=file;exporting=true}label:{HStack{Label(file.name,systemImage:"doc");Spacer();Text(ByteCountFormatter.string(fromByteCount:Int64(file.data.count),countStyle:.file)).foregroundStyle(.secondary)}.frame(minHeight:44)}
                .disabled(sourceRevision != session.revision)
                .accessibilityIdentifier("electronics.output.export."+file.name)
        }
    }
    private func outputButtons(_ formats:[EDAExportFormat])->some View{ForEach(formats,id:\.self){format in Button(title(format)){generate(format)}.disabled(generating)}}
    @ViewBuilder private func layerSelection(_ layers:[EDAGerberTechnicalLayer],selection:Binding<Set<String>>)->some View{
        ForEach(layers,id:\.self){layer in
            Toggle(layerTitle(layer),isOn:Binding(get:{selection.wrappedValue.contains(layer.rawValue)},set:{enabled in if enabled{selection.wrappedValue.insert(layer.rawValue)}else{selection.wrappedValue.remove(layer.rawValue)}}))
        }
    }
    private func layerTitle(_ layer:EDAGerberTechnicalLayer)->String{switch layer{
        case .frontMask:edText("正面阻焊","Front solder mask");case .backMask:edText("背面阻焊","Back solder mask")
        case .frontPaste:edText("正面钢网","Front solder paste");case .backPaste:edText("背面钢网","Back solder paste")
        case .frontSilk:edText("正面丝印","Front silkscreen");case .backSilk:edText("背面丝印","Back silkscreen")
        case .frontAssembly:edText("正面装配轮廓","Front assembly outline");case .backAssembly:edText("背面装配轮廓","Back assembly outline")
    }}
    private func selectScope(_ scope: Pages) {
        pages = scope
        selectionRevision = session.revision
        chosenIDs = []
        if scope == .current, let currentSheetID { chosenIDs.insert(currentSheetID) }
        clearSchematicOutput()
    }

    private func clearSchematicOutput() {
        if outputFormat == .schematicSVG {
            outputFormat = nil
            files = []
            sourceRevision = nil
            selected = nil
        }
    }

    @ViewBuilder private var schematicControls: some View {
        let sheets = session.project.sheets
        let count = pages == .all ? sheets.count : chosenIDs.count
        let stale = pages != .all && selectionRevision != session.revision
        Picker(edText("原理图页", "Schematic pages"), selection: Binding(get: { pages }, set: selectScope)) {
            Text(edText("全部", "All")).tag(Pages.all)
            if currentSheetID != nil { Text(edText("当前页", "Current")).tag(Pages.current) }
            Text(edText("选页", "Choose pages")).tag(Pages.selected)
        }
        .accessibilityIdentifier("electronics.outputs.pageScope")
        if stale {
            Button(edText("工程已修改，重新选择图页", "Design changed. Reselect pages")) { selectScope(pages) }
        } else if pages == .current, let sheet = sheets.first(where: { chosenIDs.contains($0.id) }) {
            Text(sheet.name).foregroundStyle(.secondary)
        } else if pages == .selected {
            DisclosureGroup(edText("已选 \(count) 页", "\(count) selected")) {
                ForEach(sheets) { sheet in
                    Toggle(sheet.name, isOn: Binding(get: { chosenIDs.contains(sheet.id) }, set: { enabled in
                        if enabled { chosenIDs.insert(sheet.id) } else { chosenIDs.remove(sheet.id) }
                        clearSchematicOutput()
                    }))
                    .accessibilityIdentifier("electronics.outputs.page." + sheet.id.uuidString)
                }
            }
        }
        if count > EDASchematicExport.maximumPages {
            Text(edText("每次最多导出 \(EDASchematicExport.maximumPages) 页，请分批选取。",
                        "Select up to \(EDASchematicExport.maximumPages) sheets at a time."))
                .font(.caption).foregroundStyle(.secondary)
        }
        Button(title(.schematicSVG)) {
            let scope = EDASchematicExport(revision: pages == .all ? session.revision : (selectionRevision ?? session.revision),
                                          sheetIDs: pages == .all ? nil : Array(chosenIDs))
            generate(.schematicSVG, schematic: scope)
        }
        .accessibilityIdentifier("electronics.outputs.schematicSVG")
        .disabled(stale || count == 0 || count > EDASchematicExport.maximumPages)
    }

    @MainActor private func generate(_ format:EDAExportFormat,gerberLayers:[String]?=nil,
                                     schematic: EDASchematicExport? = nil){
        generationTask?.cancel();let token=UUID();generationID=token;generating=true;files=[];exportIssues=[];limitations=[];sourceRevision=nil
        let targetBoard=boardID,targetVariant=variant
        generationTask=Task{
            defer{if generationID==token{generating=false}}
            do{
                try Task.checkCancellation()
                let bundle=try await session.export(format:format,boardID:targetBoard,variant:targetVariant,gerberLayers:gerberLayers,schematic:schematic)
                guard !Task.isCancelled,generationID==token,session.revision==bundle.revision else{return}
                outputFormat=format;files=bundle.files;limitations=bundle.limitations;sourceRevision=bundle.revision
            }catch{
                guard !Task.isCancelled,generationID==token else{return}
                if let failure=error as? EDAManufacturingFailure{exportIssues=failure.issues}
                session.report(error,operation:"export")
            }
        }
    }
    private func title(_ format:EDAExportFormat)->String{switch format{
        case .project:edText("可编辑工程","Editable project")
        case .netlist:edText("网表","Netlist")
        case .bom:edText("物料清单（BOM）","Bill of materials (BOM)")
        case .positions:edText("贴片坐标","Component placement")
        case .gerber:edText("铜层与板框","Copper layers and profile")
        case .gerberTechnical:edText("阻焊、钢网与丝印","Solder mask, paste and silkscreen")
        case .excellon:edText("Excellon 钻孔与槽孔","Excellon drill and slot files")
        case .boardSVG:edText("PCB 图纸（SVG）","Board drawing (SVG)")
        case .schematicSVG:edText("原理图（SVG）","Schematic drawings (SVG)")}}
    private func issueTitle(_ code:String)->String{switch code{
        case "via_mask_unspecified":edText("请选择表层过孔盖油或开窗。","Specify tenting or openings for surface vias.")
        case "graphic_text_geometry_unspecified":edText("所选图层的文字尚缺字形轮廓。","Text on a selected layer needs explicit glyph outlines.")
        case "graphic_dimension_style_unspecified":edText("所选图层的尺寸标注尚缺完整样式。","A dimension on a selected layer needs a complete drawing style.")
        case "no_requested_layer_geometry":edText("所选图层没有已声明的开窗或图形。","The selected layers have no declared openings or graphics.")
        case "requested_gerber_layer_unsupported":edText("请选择支持的阻焊、钢网、丝印或装配轮廓层。","Choose supported mask, paste, silkscreen or assembly outline layers.")
        case "zone_fill_not_current":edText("铜区尚无当前有效填充。","A copper zone needs a current fill.")
        case "pad_drill_plating_unspecified":edText("请选择焊盘孔壁是否电镀。","Specify whether the pad hole is plated.")
        case "round_rectangle_radius_missing":edText("圆角焊盘尚缺圆角半径。","A rounded pad is missing its corner radius.")
        case "graphic_layer_unspecified":edText("图形尚未指定制造层。","A graphic has no assigned fabrication layer.")
        case "missing_footprint_definition":edText("缺少封装定义。","A footprint definition is missing.")
        case "no_drilling_geometry":edText("此板尚无钻孔或明确槽孔。","The board has no holes or explicit slots.")
        default:edText("这项设计信息尚不支持导出。","This design data is not supported for export yet.")}}
}

public enum EDABoard3DProbeDestination:Sendable,Equatable{case schematic,board}

public struct EDABoard3DView:View {
    let project:EDAProject
    let boardID:UUID?
    let modelLoader:(any EDBoard3DModelLoading)?
    let selectedFootprintIDs:Set<UUID>
    let onSelect:((UUID?)->Void)?
    let onCrossProbe:((UUID,EDABoard3DProbeDestination)->Void)?
    @State private var renderer: EDBoard3DRenderer
    @State private var presentationOwnerID = UUID()
    @State private var reloadID = UUID()
    public init(project:EDAProject,boardID:UUID?=nil,renderer:EDBoard3DRenderer?=nil,modelLoader:(any EDBoard3DModelLoading)?=nil,
                selectedFootprintIDs:Set<UUID>=[],onSelect:((UUID?)->Void)?=nil,
                onCrossProbe:((UUID,EDABoard3DProbeDestination)->Void)?=nil){
        self.project=project;self.boardID=boardID;self.modelLoader=modelLoader
        self.selectedFootprintIDs=selectedFootprintIDs;self.onSelect=onSelect;self.onCrossProbe=onCrossProbe
        _renderer = State(initialValue: renderer ?? EDBoard3DRenderer())
    }
    private struct LoadKey:Hashable { let project:UUID; let revision:UInt64; let board:UUID?; let reload:UUID }
    private var loadKey:LoadKey { .init(project:project.id,revision:project.revision,board:boardID,reload:reloadID) }
    private var board:EDABoard?{project.boards.first(where:{$0.id==boardID}) ?? project.boards.first}
    private var selectedFootprint:EDAFootprint?{
        guard selectedFootprintIDs.count==1,let id=selectedFootprintIDs.first else{return nil}
        return board?.footprints.first(where:{$0.id==id})
    }
    public var body:some View{
        VStack(spacing:0){
            EDBoard3DSceneView(scene:renderer.scene,onTap:{ point,view in
                guard let onSelect else{return}
                let hits=view.hitTest(point,options:[SCNHitTestOption.searchMode:SCNHitTestSearchMode.all.rawValue])
                let hit=hits.lazy.compactMap{EDBoard3DRenderer.footprintID(from:$0.node)}.first
                onSelect(hit)
            })
            .accessibilityIdentifier("electronics.board3d.scene")
            if let footprint=selectedFootprint {
                HStack(spacing:8){
                    VStack(alignment:.leading,spacing:2){
                        Text((footprint.reference.isEmpty ? edText("封装","Footprint") : footprint.reference)+(footprint.value.isEmpty ? "" : " · "+footprint.value))
                            .font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(project.footprints.first(where:{$0.id==footprint.definitionID})?.name ?? "")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength:4)
                    if let onCrossProbe {
                        Button{onCrossProbe(footprint.id,.board)}label:{Label(edText("在 PCB 中定位","Locate on PCB"),systemImage:"square.grid.3x3").frame(minHeight:44)}
                            .accessibilityIdentifier("electronics.board3d.locatePCB")
                        Button{onCrossProbe(footprint.id,.schematic)}label:{Label(edText("在原理图中定位","Locate on schematic"),systemImage:"square.on.circle").frame(minHeight:44)}
                            .accessibilityIdentifier("electronics.board3d.locateSchematic")
                    }
                }.padding(.horizontal,10).padding(.vertical,4).background(.bar)
            }
            VStack(alignment:.leading,spacing:4){
                if renderer.state == .loading { ProgressView().controlSize(.small) }
                Text(renderer.state == .ready ? renderer.status : (renderer.state == .idle ? edText("三维显示实际板形、开孔与厚度。","3D shows the actual board outline, holes and thickness.") : renderer.state.text))
                    .font(.caption).foregroundStyle(.secondary)
                if let detail=renderer.failureDetail, !detail.isEmpty {
                    DisclosureGroup(edText("未显示的模型","Models not shown")){ Text(detail).font(.caption2).textSelection(.enabled) }.font(.caption)
                }
                if modelLoader != nil {
                    Button { reloadID = UUID() } label: {
                        Label(edText("重新加载","Reload"),systemImage:"arrow.clockwise")
                            .frame(minHeight:44)
                    }.buttonStyle(.borderless).disabled(renderer.state == .loading)
                        .accessibilityIdentifier("electronics.board3d.reload")
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(8)
        }
        .task(id:loadKey){
            await renderer.load(project:project,boardID:boardID,loader:modelLoader,ownerID:presentationOwnerID)
            renderer.select(footprintIDs:selectedFootprintIDs)
        }
        .onChange(of:selectedFootprintIDs){_,ids in renderer.select(footprintIDs:ids)}
        .onChange(of:renderer.renderedModelCount){_,_ in renderer.select(footprintIDs:selectedFootprintIDs)}
        .onDisappear{
            let owner = presentationOwnerID
            Task { await renderer.stopAndJoin(ownerID:owner) }
        }
    }
}

/// Thin native SCNView host so tap hit-testing selects the actual component
/// node while keeping SceneKit camera control gestures intact.
private extension View{
    @ViewBuilder func edInlineNavigationTitle()->some View{
#if canImport(UIKit)
        navigationBarTitleDisplayMode(.inline)
#else
        self
#endif
    }
}

@MainActor private protocol EDBoard3DHitTesting{
    func hitTest(_ point:CGPoint,options:[SCNHitTestOption:Any]?)->[SCNHitTestResult]
}
private typealias EDBoard3DTapHandler = @MainActor (CGPoint, any EDBoard3DHitTesting) -> Void
private struct EDBoard3DSceneView{
    let scene:SCNScene
    let onTap:EDBoard3DTapHandler
}
#if canImport(UIKit)
extension SCNView:EDBoard3DHitTesting{}
extension EDBoard3DSceneView:UIViewRepresentable{
    func makeUIView(context:Context)->SCNView{
        let view=SCNView();view.scene=scene;view.allowsCameraControl=true;view.autoenablesDefaultLighting=true
        let tap=UITapGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.tapped(_:)))
        view.addGestureRecognizer(tap);context.coordinator.view=view;return view
    }
    func updateUIView(_ view:SCNView,context:Context){if view.scene!==scene{view.scene=scene};context.coordinator.onTap=onTap}
    func makeCoordinator()->Coordinator{Coordinator(onTap:onTap)}
    @MainActor final class Coordinator:NSObject{
        var onTap:EDBoard3DTapHandler
        weak var view:SCNView?
        init(onTap:@escaping EDBoard3DTapHandler){self.onTap=onTap}
        @objc func tapped(_ gesture:UITapGestureRecognizer){guard let view else{return};onTap(gesture.location(in:view),view)}
    }
}
#elseif canImport(AppKit)
extension SCNView:EDBoard3DHitTesting{}
extension EDBoard3DSceneView:NSViewRepresentable{
    func makeNSView(context:Context)->SCNView{
        let view=SCNView();view.scene=scene;view.allowsCameraControl=true;view.autoenablesDefaultLighting=true
        let click=NSClickGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.clicked(_:)))
        view.addGestureRecognizer(click);context.coordinator.view=view;return view
    }
    func updateNSView(_ view:SCNView,context:Context){if view.scene!==scene{view.scene=scene};context.coordinator.onTap=onTap}
    func makeCoordinator()->Coordinator{Coordinator(onTap:onTap)}
    @MainActor final class Coordinator:NSObject{
        var onTap:EDBoard3DTapHandler
        weak var view:SCNView?
        init(onTap:@escaping EDBoard3DTapHandler){self.onTap=onTap}
        @objc func clicked(_ gesture:NSClickGestureRecognizer){guard let view else{return};onTap(gesture.location(in:view),view)}
    }
}
#endif
