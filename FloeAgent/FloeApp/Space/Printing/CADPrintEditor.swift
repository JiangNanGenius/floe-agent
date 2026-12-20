// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeCAD
import FloeWorkspace

/// Presentation scope only. The CAD document and any active slicing job belong
/// to their original services, including while another surface covers them.
@MainActor struct CADPrintRoute: Identifiable {
    let id = UUID()
    let document: FloeCADDocument
    let directory: URL
    let owner: UUID?
    let lease: AnyObject?
    var focus: StudioChangeFocus? = nil
    init(document: FloeCADDocument, owner: UUID, focus: StudioChangeFocus? = nil) {
        self.document = document
        self.owner = owner
        self.focus = focus
        directory = document.url.deletingLastPathComponent().appendingPathComponent("Printing")
        lease = nil
    }
    init(workspaceDocument document: FloeCADDocument) throws {
        let root = CADMachiningCompanion.directory(forCADURL: document.url)
        lease = try CADMachiningCompanion.storageLease(cadURL: document.url, directory: root)
        self.document = document
        directory = root.appendingPathComponent("Printing")
        owner = nil
    }
}

struct CADPrintEditor: View {
    let route: CADPrintRoute
    var changeFocus: StudioChangeFocus? = nil
    var onAssistant: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var session: PrintProjectSession?
    @State private var leave = PrintDeparture()
    @State private var error: String?
    @State private var coverage: CADExchangeCoverage?
    @State private var updating = false
    @State private var confirming = false
    @State private var closing = false
    @State private var syncRequested = false
    @State private var request = UUID()
    @State private var accepted: CADExchangeCoverage?
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh,en) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let session {
                    if session.cadSourceNeedsUpdate {
                        HStack {
                            Label(t("模型已更改，请更新后重新切片。","Model changed. Update before slicing again."), systemImage: "exclamationmark.triangle")
                                .font(.subheadline).frame(maxWidth:.infinity,alignment:.leading)
                            Button(t("更新模型","Update model")) { confirming = true }
                                .buttonStyle(.bordered).disabled(session.isBusy || session.isEditing || updating)
                                .accessibilityIdentifier("cad.print.sync")
                        }.padding(.horizontal).padding(.vertical,6).background(.orange.opacity(0.12))
                    }
                    PrintProjectView(session: session, changeFocus: changeFocus)
                        .disabled(updating || closing)
                } else if !updating && coverage == nil {
                    ContentUnavailableView {
                        Label(t("未能打开打印盘","Couldn’t open print plate"),systemImage:"printer")
                    } actions: {
                        Button(t("重试","Retry")) { request = UUID() }
                    }
                }
            }
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .overlay { if updating { ProgressView(t("正在准备打印盘…","Preparing plate…")).padding().background(.regularMaterial,in:RoundedRectangle(cornerRadius:14)) } }
            .navigationTitle(route.document.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button(t("完成","Done")) { finish(assistant:false) }
                        .disabled(closing || updating && session != nil).accessibilityIdentifier("cad.print.done")
                }
                if onAssistant != nil {
                    ToolbarItem(placement:.primaryAction) {
                        Button(t("作品助手","Work assistant"),systemImage:"sparkles") { finish(assistant:true) }
                            .disabled(updating || closing).accessibilityIdentifier("space.editor.assistant")
                    }
                }
            }
        }
        .interactiveDismissDisabled()
        .modifier(PrintDepartureDialog(leave: leave))
        .onDisappear { leave.resolve(.stay) }
        .task(id: request) { await open() }
        .confirmationDialog(t("更新打印盘中的模型？","Update the model on the plate?"),isPresented:$confirming,titleVisibility:.visible) {
            Button(t("更新并保留设置","Update and keep settings")) { syncRequested = true; request = UUID() }
            Button(t("取消","Cancel"),role:.cancel) {}
        } message: {
            Text(t("保留排版和打印设置。更新后需要重新切片。","Keep layout and print settings. Slice again after updating."))
        }
        .alert(t("部分零件无法打印","Some parts can’t be printed"),isPresented:Binding(get:{coverage != nil},set:{if !$0 { coverage = nil }}),presenting:coverage) { value in
            Button(t("使用可打印的零件","Use printable parts")) { accepted = value; request = UUID() }
            Button(t("取消","Cancel"),role:.cancel) {}
        } message: { value in
            Text(t("可用零件 \(value.includedCount) 个，排除 \(value.excludedCount) 个。","\(value.includedCount) parts available, \(value.excludedCount) excluded."))
        }
        .alert(t("打印","Printing"),isPresented:Binding(get:{error != nil},set:{if !$0 {error = nil}})) {
            Button(t("好","OK")) { error = nil }
        } message: { Text(error ?? "") }
    }

    @MainActor private func open() async {
        updating = true
        let agreement = accepted
        accepted = nil
        defer { updating = false }
        do {
            let cad = route.document
            guard !cad.isClosed, !cad.isReadOnly else { throw PersonalContentError.changedDocument }
            let owner: UUID
            if let id = route.owner { owner = id }
            else if FileManager.default.fileExists(atPath:route.directory.appendingPathComponent("print.json").path) {
                let asset = route.directory.appendingPathComponent("print.json")
                guard try route.directory.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true,
                      try asset.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true else { throw PersonalContentError.invalidProject }
                owner = try await PrintProjectDisk(root:route.directory).load().projectID
            } else { owner = UUID() }
            if syncRequested, let session, session.hasUnsavedSettings { try await session.saveSettingsForClose() }
            let ready = try await CADPrintAttachment.open(document:cad,id:owner,directory:route.directory,
                synchronize:syncRequested,acceptedCoverage:agreement)
            try Task.checkCancellation()
            session = ready
            syncRequested = false
            if let id = route.owner { try await PersonalContentService.shared.library().markChanged(id) }
        } catch is CancellationError { return }
        catch PrintHandoffError.incomplete(let value) { coverage = value }
        catch { self.error = error.localizedDescription }
    }

    @MainActor private func finish(assistant: Bool) {
        guard !closing else { return }
        closing = true
        Task { @MainActor in
            defer { closing = false }
            if let session {
                guard !session.isEditing else { error = t("正在更新打印盘，请稍后再试。","The plate is updating. Try again shortly."); return }
                if session.hasUnsavedSettings || session.isBusy {
                    let revision = session.document.revision
                    let decision = await leave.ask(busy:session.isBusy)
                    guard !session.isEditing else { return }
                    switch decision {
                    case .continueSlicing:
                        guard !session.hasUnsavedSettings, route.lease == nil else {
                            error = t("请等待切片完成或停止后再退出。","Wait for slicing to finish or stop it before closing."); return
                        }
                    case .save, .discard:
                        guard !session.isBusy, revision == session.document.revision else { return }
                        if decision == .save {
                            do { try await session.saveSettingsForClose() }
                            catch { self.error = error.localizedDescription; return }
                        } else { session.discardUnsavedSettings() }
                    case .stay: return
                    }
                }
                if route.lease != nil, !session.isBusy { try? session.releaseSavedSession() }
            }
            if assistant { onAssistant?() }
            dismiss()
        }
    }
}
#endif
