// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCore
import SwiftUI
import Observation
import SwiftMath
import FloeLaTeXCore
import FloeLaTeXUI
import FloeLaTeXEngine
import FloeLaTeXHostAdapter

@MainActor @Observable final class LaTeXProjectSession {
    let original:LaTeXOriginal
    let editor:LaTeXEditorSession
    private let access:LaTeXHostProject
    private let composition:LaTeXAppComposition
    private let openedRevision:Int64?
    private let openedTitle:String?
    private(set) var preparingToolchain=false
    @ObservationIgnored private var shownNativeFailureID:UUID?
    @ObservationIgnored private var preparationTask:Task<[LaTeXEngineCapability],Error>?
    private init(original:LaTeXOriginal,access:LaTeXHostProject,composition:LaTeXAppComposition,editor:LaTeXEditorSession) {
        self.original=original;self.access=access;self.composition=composition;self.editor=editor
        self.openedRevision=editor.manifest?.revision;self.openedTitle=original.libraryRecord?.title
    }
    static func open(id:UUID,composition:LaTeXAppComposition) async throws -> LaTeXProjectSession {
        let host=try await composition.host(),original=try await composition.original(id)
        let access=try await composition.acquireNative(original)
        let editor=LaTeXEditorSession(store:access.store,builds:host.builds,chinese:IDELanguageRunText.isChinese,
            lifetime:access,formulaRenderer:LaTeXFormulaImage.image,typesetAction:{store,revision,configuration in
                try await composition.nativeRuntime.typeset(store,revision:revision,configuration:configuration)
            },operationIsActive:{composition.nativeRuntime.operations[id] != nil},preflightProvider:{_,revision,offline in
                try? await host.preflight(project:access,expectedRevision:revision,configuration:LaTeXBuildConfiguration(offline:offline))
            })
        await editor.load()
        return .init(original:original,access:access,composition:composition,editor:editor)
    }
    /// The editor debounces keystrokes by 600 ms. Tapping Done or Prepare
    /// while that debounced save is already writing used to call `save()`,
    /// which throws "Saving is in progress" and either blocks closing or
    /// aborts preparation. Join the active write first, then save any
    /// remaining draft under the same CAS revision rules.
    func savePendingInput() async throws {
        editor.commitInput()
        let deadline=ContinuousClock.now.advanced(by:.seconds(15))
        // The store write itself suspends. An IME or keyboard edit during
        // that write must be flushed too, not left to a dismissed editor.
        while editor.saving || editor.dirty {
            try Task.checkCancellation()
            guard editor.conflict==nil else {
                throw LaTeXError.revisionConflict(expected:editor.manifest?.revision ?? 0,
                    actual:(try? await editor.store.manifest().revision) ?? (editor.manifest?.revision ?? 0))
            }
            guard ContinuousClock.now<deadline else {
                throw LaTeXError.invalidOperation(IDELanguageRunText.t("保存耗时过长，请稍后重试。","Saving is taking too long. Try again shortly."))
            }
            if editor.saving { try await Task.sleep(for:.milliseconds(20)) }
            else { try await editor.save() }
        }
        if editor.conflict != nil {
            throw LaTeXError.revisionConflict(expected:editor.manifest?.revision ?? 0,
                actual:(try? await editor.store.manifest().revision) ?? (editor.manifest?.revision ?? 0))
        }
    }
    func flushForClose() async -> Bool {
        do {
            try await savePendingInput()
            if original.libraryRecord != nil,let manifest=editor.manifest,
               manifest.revision != openedRevision || manifest.title != openedTitle {
                try await PersonalContentService.shared.library().markChanged(original.id,title:manifest.title)
                NotificationCenter.default.post(name:.floeStudioDocumentDidChange,object:original.id)
            }
            // Updating the library also crosses an actor boundary.
            guard !editor.dirty, !editor.saving, editor.conflict == nil else {
                throw LaTeXError.invalidOperation(IDELanguageRunText.t("还有新输入，请保存后再关闭。","New input arrived. Save it before closing."))
            }
            NotificationCenter.default.post(name:.floeLaTeXDocumentDidChange,object:original.id)
            return true
        } catch {editor.report(error);return false}
    }
    func refresh() async {await editor.refresh()}
    var nativeFailureID:UUID? {composition.nativeRuntime.failures[original.id]?.id}
    func presentNativeFailure() {
        guard let failure=composition.nativeRuntime.failures[original.id],shownNativeFailureID != failure.id else {return}
        shownNativeFailureID=failure.id;editor.report(LaTeXError.unavailable(failure.message))
    }
    var workbenchOperation:LaTeXWorkbenchOperation? {
        let operation=composition.nativeRuntime.operations[original.id]
        guard preparingToolchain || operation != nil else {return nil}
        let phase=operation?.preparationProgress
        let preparing=operation?.kind != .typesetting || (phase != nil && phase?.stage != .compiling)
        let status:String
        if operation?.waitingRecovery==true {status=IDELanguageRunText.t("正在确认任务已停止…","Confirming the task has stopped…")}
        else if operation?.cancelling==true {status=IDELanguageRunText.t("正在停止…","Stopping…")}
        else if phase?.stage == .downloading,let bytes=phase?.downloadBytes,bytes>0 {
            let amount=ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file)
            status=FloeL10n.l("app.la_te_xproject_session.downloading_typesetting_resources_about", amount)
        } else {status=preparing ? IDELanguageRunText.t("正在准备排版所需内容…","Preparing typesetting resources…"):IDELanguageRunText.t("正在排版…","Typesetting…")}
        return .init(status:status,stopLabel:preparing ? IDELanguageRunText.t("停止准备","Stop preparation"):IDELanguageRunText.t("停止排版","Stop typesetting"),stop:{self.cancelPreparation()})
    }
    func prepareToolchain() async {
        guard workbenchOperation==nil,!editor.isBuilding else {return}
        preparingToolchain=true;defer {preparingToolchain=false;preparationTask=nil}
        do {
            try await savePendingInput()
            guard let revision=editor.manifest?.revision else {throw LaTeXError.invalidProject}
            await editor.refreshPreflight()
            if let blocking=editor.preflightReport?.validationError() {throw blocking}
            let task=Task { @MainActor in try await self.composition.nativeRuntime.prepare(self.editor.store,revision:revision) }
            preparationTask=task
            let values=try await withTaskCancellationHandler(operation:{try await task.value},onCancel:{task.cancel()})
            editor.updateCapabilities(values)
        } catch {editor.report(error)}
    }
    func cancelPreparation() {editor.stop();preparationTask?.cancel();composition.nativeRuntime.cancel(projectID:original.id)}
}

@MainActor enum LaTeXFormulaImage {
    static func image(_ source:String,size:CGFloat)->UIImage? {
        guard source.utf8.count<=8192 else {return nil}
        var depth=0
        for character in source {
            if character=="{" {depth+=1};if character=="}" {depth-=1}
            if depth<0 || depth>64 {return nil}
        }
        guard depth==0 else {return nil}
        var formula=MathImage(latex:source,fontSize:size,textColor:.label)
        let (error,image,_)=formula.asImage()
        guard error==nil,let image,image.size.width>0,image.size.height>0,image.size.width<1600,image.size.height<800 else {return nil}
        return image
    }
}

struct LaTeXEditorSurface:View {
    let session:LaTeXProjectSession
    var onAssistant:(@MainActor ()->Void)?=nil
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var resolvingConflict=false
    var body:some View {
        VStack(spacing:0) {
            // The workbench's conflict dialog can be dismissed with "Decide
            // later", after which its status bar would keep saying "Saving…"
            // forever. Keep a reachable bilingual conflict banner until the
            // user explicitly chooses which revision survives.
            if session.editor.conflict != nil {conflictBanner}
            LaTeXWorkbench(session:session.editor,pdfRenderer:renderPreview,onAssistant:onAssistant,operation:session.workbenchOperation)
                .onChange(of:session.nativeFailureID,initial:true) {_,_ in session.presentNativeFailure()}
        }
    }
    private var conflictBanner:some View {
        let message=HStack(spacing:8) {
            Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(IDELanguageRunText.t("正文已在其他位置更新，当前草稿尚未保存。","This document changed elsewhere. Your draft is not saved yet."))
                .fixedSize(horizontal:false,vertical:true)
        }
        let actions=HStack(spacing:8) {
            if sizeClass != .compact {Spacer(minLength:0)}
            Button(IDELanguageRunText.t("保留我的草稿","Keep my draft")) {resolveConflict(keepDraft:true)}
                .buttonStyle(.bordered).controlSize(.small).disabled(resolvingConflict)
                .accessibilityIdentifier("latex.conflict.keepDraft")
            Button(IDELanguageRunText.t("使用最新修订","Use latest")) {resolveConflict(keepDraft:false)}
                .buttonStyle(.bordered).controlSize(.small).disabled(resolvingConflict)
                .accessibilityIdentifier("latex.conflict.useLatest")
        }
        return Group {
            if sizeClass == .compact {
                VStack(alignment:.leading,spacing:6) {message;HStack {Spacer(minLength:0);actions}}
            } else {
                HStack(spacing:12) {message;actions}
            }
        }
        .font(.caption)
        .padding(.horizontal,12).padding(.vertical,8)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(.orange.opacity(0.12))
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("latex.conflict.banner")
    }
    private func resolveConflict(keepDraft:Bool) {
        guard !resolvingConflict else {return}
        resolvingConflict=true
        Task {await session.editor.resolveConflict(keepDraft:keepDraft);resolvingConflict=false}
    }
    private func renderPreview(_ preview:LaTeXPreviewContext)->AnyView {
        let destination:PDFReadingDestination?
        if let location=preview.location {destination=PDFReadingDestination(page:location.page,x:location.x,y:location.y)}else {destination=nil}
        let sourceAction:(@MainActor (Int,Double,Double)->Void)?
        if session.editor.pdfIsCurrent {sourceAction=preview.onSource}else {sourceAction=nil}
        return AnyView(InlinePDFReader(url:preview.url,destination:destination,onSource:sourceAction))
    }
}
#endif
