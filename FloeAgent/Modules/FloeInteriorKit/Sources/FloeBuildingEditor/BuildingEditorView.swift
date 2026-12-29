// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import FloeCAD
import FloeBuildingUI
import FloeBuildingAssets
import FloeInteriorCore

/// The App owns assistant conversations, departure policy, protected previews
/// and registration in Space. A standalone host may omit the optional adapters.
@MainActor
public struct BuildingEditorHostActions {
    public var requestAssistant: ((BuildingEditorToolContext) -> Void)?
    /// Called once after the real project session (and its Records/CAD mount)
    /// exists. The host may use this for an explicit "ask AI on open" request;
    /// it must not create an assistant before this point.
    public var projectDidMount: ((BuildingEditorToolContext) -> Void)?
    public var beforeDeparture: (Bool) async throws -> Bool
    public var departureEnded: () -> Void
    public var didClose: () -> Void
    public var previewFile: ((URL) -> Void)?
    public var decodePlan: (@MainActor (Data, String) async throws -> CADSketchTransferEnvelope)?
    public var renderPlan: (@Sendable (Data, Int) async throws -> (image: Data, pages: Int))?
    public var encodeDWG: (@MainActor (Data) async throws -> Data)?
    public var encodeIFC: (@MainActor (Data) async throws -> Data)?
    public var publishCopy: (@MainActor (BuildingProjectCopyReceipt, URL) async throws -> Void)?

    public init(requestAssistant:((BuildingEditorToolContext)->Void)?=nil,
                projectDidMount:((BuildingEditorToolContext)->Void)?=nil,
                beforeDeparture:@escaping (Bool) async throws -> Bool={_ in true},
                departureEnded:@escaping ()->Void={},didClose:@escaping ()->Void={},
                previewFile:((URL)->Void)?=nil,
                decodePlan: (@MainActor (Data, String) async throws -> CADSketchTransferEnvelope)? = nil,
                renderPlan: (@Sendable (Data, Int) async throws -> (image: Data, pages: Int))? = nil,
                encodeDWG: (@MainActor (Data) async throws -> Data)?=nil,
                encodeIFC: (@MainActor (Data) async throws -> Data)?=nil,
                publishCopy:(@MainActor (BuildingProjectCopyReceipt, URL) async throws -> Void)?=nil) {
        self.requestAssistant=requestAssistant;self.projectDidMount=projectDidMount
        self.beforeDeparture=beforeDeparture
        self.departureEnded=departureEnded;self.didClose=didClose;self.previewFile=previewFile
        self.decodePlan = decodePlan
        self.renderPlan = renderPlan
        self.encodeDWG=encodeDWG;self.encodeIFC=encodeIFC
        self.publishCopy=publishCopy
    }
}

/// One feature surface with one navigation owner and one project Save button.
/// Present directly inside the App's existing editor destination; do not add
/// another NavigationStack, CAD host chrome or assistant conversation.
public struct BuildingEditorView: View {
    @Bindable private var project: BuildingEditorProjectSession
    private let host: BuildingEditorHostActions
    @Environment(\.locale) private var locale
    @State private var choosingFurniture=false
    @State private var folderLease:BuildingFolderAccess?
    @State private var importFailure:String?
    @State private var positioning: BuildingCabinetTarget?
    @State private var placementIssue: String?

    public init(session:BuildingEditorProjectSession,hostActions:BuildingEditorHostActions = .init()) {
        project=session;host=hostActions
    }
    public var body: some View {
        Group {
            if project.closed {
                VStack {
                    ContentUnavailableView(copy("工程已关闭","Project closed"),systemImage:"building.2")
                    if let details=project.publicationWarning {
                        DisclosureGroup(copy("工作副本保留信息","Retained working copy details")){Text(details).font(.caption).textSelection(.enabled)}.padding()
                    }
                }
            } else {
                BuildingWorkbenchView(workspace: project.workspace, actions: actions,
                                      saveAsForm: AnyView(BuildingSaveAsForm(project: project)),
                                      positionCabinet: { [mount = project.mountID] in position($0, mount: mount) }) {
                    BuildingNativeModelPanel(project:project)
                } furniture: {
                    if let furniture=project.furniture {BuildingFurniturePanel(workspace:furniture)}
                } delivery: {
                    BuildingDeliveryPanel(project: project, previewFile: host.previewFile)
                }
                .buildingPlacedCabinet { [project] id in
                    project.cad.manifest.cabinet(id: id)?.recipe
                }
                .id(project.mountID)
            }
        }
        .fileImporter(isPresented:$choosingFurniture,allowedContentTypes:[.folder]) { result in
            do {
                let url=try result.get()
                releaseFolder()
                folderLease=BuildingFolderAccess(url)
            } catch {if (error as NSError).code != NSUserCancelledError {importFailure=error.localizedDescription}}
        }
        .sheet(isPresented:Binding(get:{folderLease != nil},set:{if !$0{releaseFolder()}}),onDismiss:releaseFolder) {
            if let lease=folderLease,let furniture=project.furniture {
                BuildingFurnitureImportSheet(folder:lease.url,workspace:furniture)
            }
        }
        .sheet(item: $positioning) { target in
            BuildingCabinetPlacementSheet(project: project, target: target,
                chinese: locale.language.languageCode?.identifier == "zh")
        }
        .alert(copy("柜体定位", "Position cabinet"), isPresented: Binding(
            get: { placementIssue != nil }, set: { if !$0 { placementIssue = nil } })) {
            Button(copy("好", "OK"), role: .cancel) {}
        } message: { Text(placementIssue ?? "") }
        .onChange(of:project.closed){_,closed in if closed{releaseFolder(); positioning = nil}}
        .onChange(of:project.mountID){_,_ in releaseFolder(); positioning = nil; placementIssue = nil}
        .alert(copy("导入未完成","Import incomplete"),isPresented:Binding(get:{importFailure != nil},set:{if !$0{importFailure=nil}})) {
            Button(copy("好","OK"),role:.cancel){importFailure=nil}
        } message:{Text(importFailure ?? "")}
    }
    private func copy(_ zh:String,_ en:String)->String {locale.language.languageCode?.identifier=="zh" ? zh:en}
    // Capture the live design, including edits not yet saved to Records. Opening
    // or cancelling the sheet must not save, create an origin cabinet or switch tabs.
    private func position(_ request: BuildingWorkbenchCheckpoint, mount: UUID) {
        guard !project.closed, project.mountID == mount, !project.busy, project.furniture?.busy != true,
              request.projectID == project.projectID else { return }
        if let prior = project.cad.manifest.cabinet(id: request.cabinetRecipe.id),
           !request.cabinetRecipe.preservesPanelLayout(of: prior.recipe) {
            placementIssue = copy("请先恢复模型布局和尺寸，再调整位置。", "Restore the model layout and size before positioning.")
            return
        }
        do {
            let assembly = try CabinetBuilder.build(request.cabinetRecipe)
            var sheet = try CabinetSheetPlanner.make(assembly)
            sheet.manualNotes = request.cabinetNotes
            sheet.dimensionPresentation = request.cabinetDimensionPresentation
            _ = try CabinetSheetPlanner.make(assembly, previous: sheet)
        } catch {
            placementIssue = copy("请检查柜体尺寸、板件和图纸标注后重新定位。", "Check the dimensions, panels and drawing annotations before positioning.")
            return
        }
        do {
            let snapshot = try project.wallSnapshot()
            guard snapshot.recordsRevision == request.recordsRevision else { throw BuildingEditorProjectError.staleBuilding }
            guard let model = try project.nativeDocument.building(),
                  let target = BuildingCabinetTarget.design(request, mount: mount, snapshot: snapshot, model: model,
                      preferred: project.cad.manifest.cabinet(id: request.cabinetRecipe.id)?.placement?.roomID) else {
                placementIssue = copy("请先在二维平面建一个封闭房间，再回来定位。", "Create an enclosed room in the plan, then return to position the cabinet.")
                return
            }
            positioning = target
        } catch { placementIssue = copy("工程已变化，请刷新后再定位。", "The project changed. Refresh before positioning.") }
    }

    private func releaseFolder() {
        folderLease?.release();folderLease=nil
    }
    private var actions:BuildingWorkbenchProjectActions {
        let mount=project.mountID
        return .init(hasUnpublishedChanges:{project.mountID==mount && project.hasUnpublishedChanges},
            checkpoint:{request in
                try requireMount(mount)
                do {try await project.checkpoint(request)}catch{throw projectError(error)}
            },applyCabinet:{try requireMount(mount);try await project.applyCabinet($0)},
            reopen:{try requireMount(mount);try await project.reopenSavedMount();return .replacedWorkspace},
            close:{try requireMount(mount);try await project.close();host.didClose()},
            beforeDeparture:{closing in
                try requireMount(mount)
                guard try await host.beforeDeparture(closing) else{return false}
                try await project.settleOwnedWorkForDeparture();return true
            },departureEnded:host.departureEnded,
            recordsChanged:{if project.mountID==mount {project.noteRecordsRevision(projectID:$0,revision:$1)}},
            roomSelectionChanged:{if !project.closed,project.mountID==mount {project.selectFurnitureRoom($0)}},
            metadataRevision:{!project.closed && project.mountID==mount ? project.recordsRevision:-1},
            requestAssistant:host.requestAssistant.map { action in {if !project.closed,project.mountID==mount{action(project.assistantContext())}} },
            requestFurnitureImport:{if !project.closed,project.mountID==mount{choosingFurniture=true}},
            projectOperationBusy:{project.mountID==mount && (project.busy || project.furniture?.busy==true || project.deliveries?.busy==true)},
            cancelProjectOperation:{if project.mountID==mount{project.cancelOwnedSave();project.furniture?.cancel();project.deliveries?.cancel()}})
    }
    private func requireMount(_ mount:UUID) throws {
        guard !project.closed,project.mountID==mount else{throw BuildingEditorProjectError.closed}
    }
    private func projectError(_ error:Error)->Error {
        guard let projectError=error as? BuildingEditorProjectError else{return error}
        let message:String
        switch projectError {
        case .roomNameConflict(_):message=copy("房间名称有两种修改。请在“关联房间资料”中选择采用哪一边。","Both room names changed. Choose a name in Link room records.")
        case .missingRoomReference(_):message=copy("有关联的房间已不存在。请在“关联房间资料”中重新关联或解除关联。","A linked room is missing. Relink or unlink it in Link room records.")
        default:return error
        }
        return NSError(domain:"FloeBuildingEditor",code:1,userInfo:[NSLocalizedDescriptionKey:message,NSUnderlyingErrorKey:error])
    }
}

private final class BuildingFolderAccess:@unchecked Sendable {
    let url:URL
    private let lock=NSLock()
    private var active:Bool
    init(_ url:URL){self.url=url;active=url.startAccessingSecurityScopedResource()}
    func release() {
        lock.lock();let shouldStop=active;active=false;lock.unlock()
        if shouldStop{url.stopAccessingSecurityScopedResource()}
    }
    deinit{release()}
}
#endif
