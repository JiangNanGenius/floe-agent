// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UIKit
import FloePrintCore
import UniformTypeIdentifiers

private struct PrintFocusNotice: Equatable {
    var text: String
    var isDeletion: Bool
    var isResolved: Bool = false
}

struct PrintProjectView: View {
    @Bindable var session: PrintProjectSession
    var changeFocus: StudioChangeFocus? = nil
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var focusNotice: PrintFocusNotice?
    @State private var appliedFocusID: String?
    @State private var importing = false
    @State private var showingChecks = false
    @State private var importingProfile = false
    @State private var incomingProfile: PrintProfileReview?
    @State private var stage: Stage = .prepare
    @State private var inspector: Inspector = .process
    @State private var showingMachine = false
    @State private var showingMultiPlateReview = false
    @State private var showingInspector = true
    @State private var showingAssistant = false
    @State private var showingIssue = false
    @State private var tool: ObjectTool = .select
    @State private var transformX = 0.0
    @State private var transformY = 0.0
    @State private var transformZ = 0.0
    @State private var rotation = 90.0
    @State private var scale = 100.0
    @State private var viewReset = 0
    @State private var showSettingsRequest = 0
    @State private var exportConfiguration: URL?
    @FocusState private var focusedSetting: String?
    @State private var inspectorViewport = CGSize.zero
    @State private var inspectorKeyboardRevision: UInt64 = 0
    enum Stage: String, CaseIterable { case prepare, preview, export }
    enum Inspector: String, CaseIterable { case process, support, material, model }
    enum ObjectTool: String, CaseIterable { case select, move, rotate, scale }
    private var disabled: Bool { session.isBusy || session.isEditing }
    private var invalidLayer: Bool { !session.preset.layerHeightRange.contains(session.layerHeight) }
    private var layerHint: String {
        let limits = session.preset.layerHeightRange
        return text("层高范围", "Layer height range") + " " + limits.lowerBound.formatted() + "–" + limits.upperBound.formatted() + " mm"
    }
    private var plateName: String { session.plates.first(where: { $0.id == session.document.plateID })?.name ?? text("打印盘", "Plate") }
    private var inspectorScrollRequest: PrintInspectorScrollRequest {
        .init(owner: session.id, field: focusedSetting, viewport: inspectorViewport, keyboardRevision: inspectorKeyboardRevision)
    }
    private func text(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }
    private var highlightedIssueObjects: Set<UUID> {
        let plateID = session.document.plateID
        let failures = session.locatedFailures.filter { $0.plateID == plateID }.flatMap(\.objectIDs)
        return Set(failures).union(session.reviewHighlightObjectIDs)
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                header
                focusBannerInset
                Divider()
                commandBar
                Divider()
                Group {
                if geometry.size.width >= 960 {
                    HStack(alignment: .top, spacing: 0) {
                        objectSidebar.frame(width: 176)
                        Divider()
                        viewport
                        if showingInspector { Divider(); inspectorPanel.frame(width: 264) }
                    }
                } else if geometry.size.width >= 680 {
                    VStack(spacing: 0) {
                        compactPlates
                        Divider()
                        HStack(alignment: .top, spacing: 0) { viewport; if showingInspector { Divider(); inspectorPanel.frame(width: 250) } }
                    }
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 0) {
                                compactPlates.id("plates")
                                viewport.frame(height: max(360, geometry.size.height * 0.56))
                                if showingInspector { Divider(); inspectorPanel.id("settings") }
                            }
                        }
                        .scrollDismissesKeyboard(.interactively)
                        .onChange(of: stage) { _, _ in proxy.scrollTo("plates", anchor: .top) }
                        .onChange(of: viewReset) { _, _ in proxy.scrollTo("plates", anchor: .top) }
                        .onChange(of: session.isBusy) { _, busy in
                            if busy { proxy.scrollTo("plates", anchor: .top) }
                        }
                        .onChange(of: showSettingsRequest) { _, _ in proxy.scrollTo("settings", anchor: .top) }
                    }
                }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).clipped()
                Divider()
                footer
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
            .background(Color(uiColor: .systemBackground))
            .clipped()
            .accessibilityElement(children: .contain)
#if DEBUG
            .background {
                PrintNativeInputObservation(geometrySize: geometry.size,
                    geometryFrame: geometry.frame(in: .global), geometryInsets: geometry.safeAreaInsets,
                    stage: stage.rawValue, busy: session.isBusy, editing: session.isEditing,
                    completed: session.completed, revision: session.document.revision,
                    rootInputFocused: focusedSetting != nil)
                    .allowsHitTesting(false)
            }
#endif
        }
        // This workbench owns its root settings inputs. A foreign or stale
        // keyboard inset must not reserve its viewport when none is editing.
        // Restore ordinary avoidance for every actual root TextField focus.
        .ignoresSafeArea(.keyboard, edges: focusedSetting == nil ? .bottom : [])
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if focusedSetting != nil {
                    Spacer()
                    Button(text("完成", "Done")) { focusedSetting = nil }
                        .accessibilityIdentifier("printing.keyboard.done")
                }
            }
        }
        .onChange(of: stage) { _, _ in focusedSetting = nil }
        .onChange(of: inspector) { _, _ in focusedSetting = nil }
        .onChange(of: showingInspector) { _, visible in if !visible { focusedSetting = nil } }
        .onChange(of: showingMachine) { _, presented in if presented { focusedSetting = nil } }
        .onChange(of: importing) { _, presented in if presented { focusedSetting = nil } }
        .onChange(of: session.preset) { _, _ in focusedSetting = nil }
        .sheet(isPresented: $showingMachine) { PrintMachineEditor(session: session) }
        .sheet(isPresented: $showingChecks) { PrintPlateChecks(session: session) }
        .sheet(isPresented: $showingMultiPlateReview) {
            PrintMultiPlateReview(session: session, onSelectPlate: { plateID in
                Task {
                    await session.perform(.init(action: .selectPlate, plateID: plateID))
                    showingMultiPlateReview = false; stage = .prepare
                }
            }, onLocate: { plateID, objectID in
                Task {
                    if plateID != session.document.plateID {
                        await session.locate(plateID: plateID, objectIDs: objectID.map { [$0] } ?? [])
                    } else if let objectID {
                        session.selectedObjectID = objectID
                    }
                    showingMultiPlateReview = false; stage = .prepare
                    inspector = .model; showingInspector = true; showSettingsRequest += 1
                }
            }, onDeliver: { plateID in
                Task {
                    await session.perform(.init(action: .selectPlate, plateID: plateID))
                    focusedSetting = nil
                    showingMultiPlateReview = false; stage = .export
                }
            })
        }
        .sheet(item: $incomingProfile) { review in
            PrintProfileConfirmation(session: session, review: review)
        }
        .fileImporter(isPresented: $importingProfile, allowedContentTypes: [.json]) { result in
            Task { await readProfile(result) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: PrintProjectHandoff.fileExtensions.sorted().map {
            UTType(filenameExtension: $0) ?? .data
        }, allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                stage = .prepare
                Task {
                    var failures: [String] = []
                    for url in urls {
                        await session.importModel(url)
                        if let issue = session.diagnostic {
                            failures.append(url.lastPathComponent + " · " + issue)
                        }
                    }
                    if failures.count < urls.count { viewReset += 1 }
                    if !failures.isEmpty {
                        session.diagnostic = failures.joined(separator: "\n")
                        showingIssue = true
                    }
                }
            case .failure(let error): session.diagnostic = error.localizedDescription
            }
        }
        .alert(text("操作未完成", "Operation did not finish"), isPresented: $showingIssue) {
            Button(text("关闭", "Close"), role: .cancel) {}
        } message: { Text(session.diagnostic ?? "") }
        .onAppear {
            // Reopening a verified plate should resume review, without a new slicing job.
            if stage == .prepare, session.document.cadAttached == true, session.resultIsCurrent, changeFocus == nil {
                stage = .preview
            }
        }
        .task(id: "\(session.id.uuidString):\(changeFocus?.id ?? "")") {
            await applyDeliveryFocus()
        }
        .onChange(of: session.document.revision) { _, _ in
            revalidateDeliveryFocus()
        }
        .onChange(of: session.isBusy) { _, busy in
            if !busy, let changeFocus, appliedFocusID == changeFocus.id, focusNotice?.isResolved == false {
                revalidateDeliveryFocus()
            }
        }
        .onChange(of: session.completedSliceRevision) { _, revision in
            if revision != nil, session.completed, session.resultIsCurrent { stage = .preview }
        }
        .onChange(of: session.document.plateID) { _, _ in stage = .prepare }
        .onChange(of: session.draftSettings) { _, _ in exportConfiguration = nil }
        .accessibilityIdentifier("printing.workbench")
    }

    @ViewBuilder private var focusBannerInset: some View {
        if let notice = focusNotice {
            focusBanner(notice)
            Divider()
        }
    }

    @ViewBuilder private func focusBanner(_ notice: PrintFocusNotice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: notice.isResolved ? "checkmark.circle" : (notice.isDeletion ? "info.circle" : "scope"))
                .foregroundStyle(notice.isResolved ? Color.green : (notice.isDeletion ? Color.secondary : Color.accentColor))
            Text(notice.text).font(.caption).lineLimit(3)
            Spacer(minLength: 4)
            if notice.isDeletion {
                Button(text("刷新", "Refresh")) {
                    Task { await applyDeliveryFocus(force: true) }
                }
                .font(.caption).buttonStyle(.borderless)
                .accessibilityIdentifier("printing.changeFocus.refresh")
            }
            Button { focusNotice = nil } label: {
                Image(systemName: "xmark").frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(text("关闭提示", "Dismiss"))
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(notice.isResolved ? Color.green.opacity(0.10) : (notice.isDeletion ? Color.yellow.opacity(0.12) : Color.accentColor.opacity(0.10)))
        .accessibilityIdentifier("printing.changeFocus.banner")
    }

    @MainActor private func applyDeliveryFocus(force: Bool = false) async {
        guard let changeFocus, changeFocus.matches(projectID: session.id) else {
            focusNotice = nil
            return
        }
        if !force, appliedFocusID == changeFocus.id, focusNotice?.isResolved == true { return }
        appliedFocusID = changeFocus.id
        // An attached CAD print session may still be finishing its initial load.
        for _ in 0..<20 where session.isBusy || session.isEditing {
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return }
        }
        guard !session.isBusy, !session.isEditing else {
            focusNotice = PrintFocusNotice(text: text("打印工作台正在处理，请稍后重试定位。", "The print workbench is busy. Try locating again shortly."), isDeletion: true)
            return
        }
        switch StudioPrintFocus.resolve(focus: changeFocus, projectID: session.id, in: session.document) {
        case .plate(let plateID, let objectIDs, let selected):
            await session.locate(plateID: plateID, objectIDs: objectIDs, selected: selected)
            guard !Task.isCancelled else { return }
            stage = .prepare
            if !objectIDs.isEmpty {
                inspector = .model
                showingInspector = true
                showSettingsRequest += 1
            }
            focusNotice = PrintFocusNotice(text: changeFocus.summaryText, isDeletion: false)
            revalidateDeliveryFocus()
        case .project:
            stage = .prepare
            focusNotice = PrintFocusNotice(text: changeFocus.summaryText, isDeletion: false)
        case .deleted:
            session.clearLocatedFailures()
            focusNotice = PrintFocusNotice(
                text: StudioChangeFocus.deletedRefreshText(chinese: IDELanguageRunText.isChinese),
                isDeletion: true)
        case .mismatch:
            focusNotice = nil
        }
    }

    @MainActor private func revalidateDeliveryFocus() {
        guard let changeFocus, appliedFocusID == changeFocus.id, focusNotice?.isDeletion == false else { return }
        let resolution = StudioPrintFocus.resolve(focus: changeFocus, projectID: session.id, in: session.document)
        if case .deleted = resolution {
            focusNotice = PrintFocusNotice(
                text: StudioChangeFocus.deletedRefreshText(chinese: IDELanguageRunText.isChinese),
                isDeletion: true)
            return
        }
        guard let hint = changeFocus.hint, !session.isBusy, !session.isEditing else { return }
        let summaries = session.plateSummaries
        let resolved: Bool
        switch hint.code {
        case "slice.unsliced", "slice.stale", "slice.damaged":
            if case .plate(let plateID, _, _) = resolution {
                resolved = summaries[plateID]?.resultIsCurrent == true && (summaries[plateID]?.errorCount ?? 0) == 0
            } else {
                resolved = session.outdatedPopulatedPlates.isEmpty && !summaries.isEmpty
                    && summaries.values.allSatisfy { $0.resultIsCurrent && $0.errorCount == 0 }
            }
        case "outsideBed", "belowBed", "floating", "overlap", "mixedTools", "openEdges", "nonManifoldEdges", "inconsistentEdges", "removableFaces":
            if case .plate(let plateID, _, _) = resolution {
                resolved = (summaries[plateID]?.errorCount ?? 0) == 0
            } else { resolved = false }
        default:
            resolved = false
        }
        if resolved {
            focusNotice = PrintFocusNotice(
                text: text("已复查：该问题已解决。", "Rechecked: this issue is resolved."),
                isDeletion: false, isResolved: true)
        }
    }

    private var header: some View {
        Group {
            if horizontalSizeClass == .compact { compactHeader }
            else {
                ViewThatFits(in: .horizontal) {
                    wideHeader
                    compactHeader
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .accessibilityIdentifier("printing.header")
    }
    private var wideHeader: some View {
        HStack(spacing: 12) {
            headerIdentity
            Spacer(minLength: 4)
            methodPicker.frame(width: 176)
            headerActions
        }
    }
    private var compactHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                headerIdentity
                Spacer(minLength: 4)
                headerActions
            }
            methodPicker
        }
    }
    private var headerIdentity: some View {
        HStack(spacing: 12) {
            Image(systemName: "printer").font(.title3).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(text("打印工作台", "Print workbench")).font(.headline)
                Text(session.hasUnsavedSettings ? text("设置尚未保存", "Unsaved settings") : text("项目已保存", "Project saved")).font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1)
        }.frame(minWidth: 140, alignment: .leading)
    }
    private var methodPicker: some View {
        Picker(text("打印方式", "Printing method"), selection: Binding(get: { session.preset }, set: { session.changePreset($0); stage = .prepare })) {
            Text("FDM").tag(PrintPreset.genericMarlinPLA)
            Text(text("光固化", "Resin")).tag(PrintPreset.genericCTBV3)
        }.pickerStyle(.segmented).frame(minHeight: 44).disabled(disabled).accessibilityIdentifier("printing.method")
    }
    private var headerActions: some View {
        HStack(spacing: 4) {
            Button { showingAssistant.toggle() } label: { Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44) }
                .accessibilityLabel(text("快捷调整", "Quick adjustments"))
            Menu {
                checkButton
                Button(text("多盘复核与排版", "Multi-plate review & layout"), systemImage: "square.stack.3d.up") {
                    focusedSetting = nil; showingMultiPlateReview = true
                }.disabled(disabled).accessibilityIdentifier("printing.multiPlateReview")
                Button(text("切片所有非空盘", "Slice all populated plates"), systemImage: "square.stack.3d.up") {
                    focusedSetting = nil; stage = .prepare; session.slice(allPlates: true)
                }.disabled(disabled || session.cadSourceNeedsUpdate || session.populatedPlates.count < 2 || invalidLayer)
                    .accessibilityIdentifier("printing.sliceAll")
                if !session.outdatedPopulatedPlates.isEmpty, session.outdatedPopulatedPlates.count < session.populatedPlates.count {
                    Button(text("切片需更新的盘", "Slice outdated plates") + " (\(session.outdatedPopulatedPlates.count))", systemImage: "square.stack.3d.up") {
                        focusedSetting = nil; stage = .prepare; session.slice(allPlates: true, onlyOutdated: true)
                    }.disabled(disabled || session.cadSourceNeedsUpdate || invalidLayer)
                        .accessibilityIdentifier("printing.sliceOutdated")
                }
                Button(text("机器配置", "Machine configuration"), systemImage: "slider.horizontal.3") { showingMachine = true }.disabled(disabled)
                importProfileButton
                Button(text("保存项目", "Save project"), systemImage: "square.and.arrow.down") { Task { await session.saveSettings() } }.disabled(disabled)
                Button(text("撤销", "Undo"), systemImage: "arrow.uturn.backward") { Task { await session.undo() } }.disabled(!session.canUndo)
                Button(text("重做", "Redo"), systemImage: "arrow.uturn.forward") { Task { await session.redo() } }.disabled(!session.canRedo)
            } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
            .accessibilityLabel(text("项目菜单", "Project menu"))
        }
    }
    private func readProfile(_ result: Result<URL, any Error>) async {
        let revision = session.document.revision, draft = session.draftSettings
        do {
            let data = try await PrintProjectHandoff.selectedFile(result.get(), limit: 512 * 1024)
            let settings = try JSONDecoder().decode(PrintSettingsFile.self, from: data).validated()
            incomingProfile = PrintProfileReview(settings: settings, revision: revision, draft: draft)
        } catch {
            session.diagnostic = text("无法读取打印配置。", "Cannot read print settings.") + " " + error.localizedDescription
            showingIssue = true
        }
    }
    private var checkButton: some View {
        Button(text("检查打印盘", "Check plate"), systemImage: "checklist") {
            focusedSetting = nil; showingChecks = true
        }.disabled(disabled || session.objects.isEmpty).accessibilityIdentifier("printing.checkPlate")
    }
    private var commandBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { stagePicker; Spacer(); prepareActions; inspectorButton }
            HStack(spacing: 4) { stagePicker; Spacer(minLength: 0); compactActions }
            HStack(spacing: 0) { stagePicker.labelStyle(.iconOnly); Spacer(minLength: 0); compactActions }
        }.padding(.horizontal, 12).padding(.vertical, 4)
    }
    private var stagePicker: some View {
        HStack(spacing: 2) {
            stageButton(.prepare, text("准备", "Prepare"), "cube")
            stageButton(.preview, text("预览", "Preview"), "square.stack.3d.up")
            stageButton(.export, text("导出", "Export"), "square.and.arrow.up")
        }
    }
    private func stageButton(_ value: Stage, _ title: String, _ icon: String) -> some View {
        Button { stage = value } label: { Label(title, systemImage: icon).font(.subheadline.weight(stage == value ? .semibold : .regular)).padding(.horizontal, 10).frame(minHeight: 44).background(stage == value ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8)) }
            .buttonStyle(.plain).foregroundStyle(stage == value ? Color.accentColor : Color.primary)
            .accessibilityIdentifier("printing.stage.\(value.rawValue)")
            .accessibilityAddTraits(stage == value ? .isSelected : [])
    }
    private var importButton: some View {
        Button { importing = true } label: { Label(text("导入", "Import"), systemImage: "square.and.arrow.down").frame(minHeight: 44) }
            .disabled(disabled).accessibilityIdentifier("printing.import")
    }
    private var arrangeButton: some View {
        Button {
            stage = .prepare
            Task {
                await session.perform(.init(action: .arrange))
                if session.diagnostic == nil { viewReset += 1 }
                else { showingIssue = true }
            }
        } label: { Label(text("排列", "Arrange"), systemImage: "square.grid.2x2").frame(minWidth: 44, minHeight: 44) }
            .disabled(disabled || session.objects.isEmpty)
            .accessibilityHint(text("按模型尺寸排列当前盘并落到平台，保留 2 mm 间距。", "Fit this plate by object size and drop to bed with 2 mm spacing."))
            .accessibilityIdentifier("printing.arrange")
    }
    private var compactActions: some View {
        HStack(spacing: 0) { importButton.frame(minWidth: 44); arrangeButton; inspectorButton }
            .labelStyle(.iconOnly)
    }
    private var prepareActions: some View {
        HStack(spacing: 14) {
            importButton
            arrangeButton
            Button { Task { await session.editMesh(.dropToBed) } } label: { Label(text("落到平台", "Drop to bed"), systemImage: "arrow.down.to.line").frame(minHeight: 44) }.disabled(disabled || session.selectedObject == nil)
            Button { Task { await session.undo() } } label: { Image(systemName: "arrow.uturn.backward").frame(width: 44, height: 44) }.disabled(!session.canUndo).accessibilityLabel(text("撤销", "Undo"))
        }.font(.subheadline)
    }
    private func revealInspector(_ section: Inspector) {
        inspector = section
        showingInspector = true
        showSettingsRequest += 1
    }
    private var inspectorButton: some View {
        Button {
            showingInspector.toggle()
            if showingInspector { showSettingsRequest += 1 }
        } label: { Image(systemName: "sidebar.right").frame(width: 44, height: 44) }
            .accessibilityLabel(text("显示或隐藏检查器", "Show or hide inspector"))
            .accessibilityAddTraits(showingInspector ? .isSelected : [])
    }
    private var objectSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Text(text("打印盘", "Plates")).font(.subheadline.weight(.semibold)); Spacer(); addPlateButton }.padding(.leading, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: 6) { ForEach(session.plates) { plate in plateButton(plate, compact: false) } }.padding(.horizontal, 8)
                Divider().padding(.vertical, 12)
                HStack { Text(text("模型", "Objects")).font(.subheadline.weight(.semibold)); Spacer(); addObjectMenu }.padding(.leading, 12)
                VStack(spacing: 3) {
                    ForEach(session.objects) { object in
                        Button { session.selectedObjectID = object.id; inspector = .model } label: {
                            HStack(spacing: 8) { Image(systemName: "cube.fill").foregroundStyle(object.toolID == 0 ? Color.teal : Color.orange); Text(object.name).lineLimit(2); Spacer(minLength: 0) }
                                .font(.subheadline).padding(.horizontal, 10).frame(minHeight: 44)
                                .background(session.selectedObject?.id == object.id ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain).contextMenu { objectMenu(object) }
                    }
                    if session.objects.isEmpty { Text(text("当前盘没有模型", "No objects on this plate")).font(.caption).foregroundStyle(.secondary).padding() }
                }.padding(.horizontal, 8)
                }
            }.frame(maxHeight: .infinity)
            Button { showingMultiPlateReview = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "checklist")
                    Text(text("多盘复核", "Review all plates")).font(.caption.weight(.medium))
                    Spacer(minLength: 0)
                    let errors = session.plateSummaries.values.reduce(0) { $0 + $1.errorCount }
                    if errors > 0 {
                        Text("\(errors)").font(.caption2.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2).background(.red, in: Capsule())
                    }
                }.padding(.horizontal, 12).frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(disabled).accessibilityIdentifier("printing.sidebar.multiPlateReview")
            Label(text("毫米", "Millimetres"), systemImage: "ruler").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.bottom, 8)
        }.frame(maxHeight: .infinity, alignment: .top).background(Color(uiColor: .secondarySystemBackground))
    }
    private var addPlateButton: some View {
        Button { Task { await session.perform(.init(action: .addPlate)) } } label: { Image(systemName: "plus").frame(width: 44, height: 44) }.disabled(disabled).accessibilityLabel(text("添加打印盘", "Add plate"))
    }
    private var addObjectMenu: some View {
        Menu {
            Button(text("导入模型文件", "Import model file"), systemImage: "square.and.arrow.down") { importing = true }
            Button(text("添加 20 mm 立方体", "Add 20 mm cube"), systemImage: "cube") { Task { await session.addCube() } }
        } label: { Image(systemName: "plus").frame(width: 44, height: 44) }.disabled(disabled).accessibilityIdentifier("printing.addObject")
    }
    private func plateSubtitle(_ plate: PrintPlateDocument) -> String {
        let summary = session.plateSummaries[plate.id]
        let count = summary?.objectCount ?? (session.document.objects ?? []).filter { $0.plateID == plate.id }.count
        var parts = [text("模型", "Objects") + " \(count)"]
        if let summary, summary.errorCount > 0 {
            parts.append(text("阻断问题", "Issues") + " \(summary.errorCount)")
        } else if let summary, summary.resultIsCurrent, let layers = summary.layerCount {
            parts.append("\(layers) " + text("层", "layers"))
            if let seconds = summary.estimatedSeconds {
                parts.append(Duration.seconds(seconds).formatted(.time(pattern: .hourMinute)))
            }
        } else if let summary, summary.warningCount > 0 {
            parts.append(text("提醒", "Warnings") + " \(summary.warningCount)")
        }
        return parts.joined(separator: " · ")
    }
    private func plateButton(_ plate: PrintPlateDocument, compact: Bool) -> some View {
        let summary = session.plateSummaries[plate.id]
        let hasIssue = (summary?.errorCount ?? 0) > 0
        return Button { Task { await session.perform(.init(action: .selectPlate, plateID: plate.id)) } } label: {
            HStack(spacing: 9) {
                Image(systemName: "square.3.layers.3d").font(compact ? .body : .title2).foregroundStyle(hasIssue ? Color.red : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(plate.name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    if !compact { Text(plateSubtitle(plate)).font(.caption).foregroundStyle(hasIssue ? Color.red : Color.secondary).lineLimit(1) }
                }
                if !compact { Spacer(minLength: 0) }
                if hasIssue {
                    Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                        .accessibilityLabel(text("有阻断问题", "Has blocking issues"))
                } else if plate.resultAsset != nil {
                    Image(systemName: "doc.text").foregroundStyle(summary?.resultIsCurrent == true ? Color.green : Color.secondary)
                        .accessibilityLabel(text("有切片记录", "Has slice history"))
                }
            }.padding(.horizontal, 10).frame(minHeight: compact ? 44 : 62)
                .background(plate.id == session.document.plateID ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).disabled(disabled)
            .contextMenu { if session.plates.count > 1 { Button(text("移除打印盘及模型", "Remove plate and objects"), role: .destructive) { Task { await session.perform(.init(action: .removePlate, plateID: plate.id)) } } } }
    }
    private var compactPlates: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(session.plates) { plate in plateButton(plate, compact: true) }
                addPlateButton
                Button { showingMultiPlateReview = true } label: {
                    Image(systemName: "checklist").frame(width: 44, height: 44)
                }.disabled(disabled).accessibilityLabel(text("多盘复核", "Multi-plate review"))
                    .accessibilityIdentifier("printing.compact.multiPlateReview")
                Divider().frame(height: 24)
                Menu {
                    ForEach(session.objects) { object in Button(object.name) { session.selectedObjectID = object.id; revealInspector(.model) } }
                } label: { Label(text("模型", "Objects") + " \(session.objects.count)", systemImage: "cube").frame(minHeight: 44) }
                addObjectMenu
            }.padding(.horizontal, 10)
        }.background(Color(uiColor: .secondarySystemBackground))
    }
    private var viewport: some View {
        VStack(spacing: 0) {
            Group {
                if stage == .prepare {
                    PrintMeshPreview(disk: session.disk, document: session.document, machine: session.plateMachine, selectedObjectID: session.selectedObject?.id,
                                     issueObjectIDs: highlightedIssueObjects,
                                     reset: viewReset) { id in session.selectedObjectID = id }
                } else if stage == .preview, session.resultIsCurrent, let result = session.result {
                    PrintResultPreview(url: result, machine: session.plateMachine)
                } else if stage == .export { exportPanel }
                else {
                    ContentUnavailableView {
                        Label(session.result == nil ? text("准备好后开始切片", "Slice when ready") : text("请重新切片", "Slice again"), systemImage: "square.stack.3d.up")
                    } description: {
                        Text(session.result == nil ? text("切片完成后，可以查看逐层路径或曝光图。", "After slicing, inspect layer paths or exposure images.") :
                                text("模型或设置已更改，旧预览已隐藏。", "The model or settings changed. The previous preview is hidden."))
                    }
                    actions: { Button(text("返回准备", "Back to prepare")) { stage = .prepare } }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            // Floating controls must not become the minimum height of the
            // HStack shared with the scrollable settings while typing.
            .overlay(alignment: .bottom) {
                if stage == .prepare, session.objects.isEmpty {
                    HStack(spacing: 12) {
                        Button(text("导入模型文件", "Import model file")) { importing = true }.buttonStyle(.borderedProminent).disabled(disabled)
                        Button(text("添加立方体", "Add cube")) { Task { await session.addCube() } }.frame(minHeight: 44).disabled(disabled).accessibilityIdentifier("printing.cube")
                    }.padding(.bottom, 42).frame(maxWidth: .infinity)
                }
            }
            .overlay(alignment: .topLeading) {
                if stage == .prepare {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack { Text(plateName).font(.subheadline.weight(.semibold)); Spacer(); Button { viewReset += 1 } label: { Image(systemName: "viewfinder").frame(width: 44, height: 44) }.accessibilityLabel(text("适应视图", "Fit view")) }
                        objectTools
                        Spacer()
                        Text(text("拖动旋转视角 · 双指缩放", "Drag to orbit · Pinch to zoom")).font(.caption).foregroundStyle(.secondary)
                    }.padding(12)
                }
            }
            .overlay(alignment: .bottom) {
                if session.isBusy {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(session.plateProgress).font(.caption).lineLimit(1)
                        ProgressView(value: session.progress) {
                            Text(session.isCancelling ? text("正在停止", "Stopping") : session.progressTitle)
                        } currentValueLabel: {
                            Text(session.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                        }
                    }.padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding().accessibilityIdentifier("printing.progress")
                }
            }
            if showingAssistant { assistantPanel }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var objectTools: some View {
        VStack(spacing: 0) {
            ForEach(ObjectTool.allCases, id: \.self) { item in
                Button { tool = item; if item != .select { revealInspector(.model) } } label: {
                    Image(systemName: item == .select ? "cursorarrow" : item == .move ? "move.3d" : item == .rotate ? "rotate.3d" : "arrow.up.left.and.arrow.down.right")
                        .frame(width: 44, height: 44).background(tool == item ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                }.accessibilityLabel(item == .select ? text("选择", "Select") : item == .move ? text("移动", "Move") : item == .rotate ? text("旋转", "Rotate") : text("缩放", "Scale"))
            }
            Divider().frame(width: 28)
            Button { revealInspector(.support) } label: { Image(systemName: "point.3.connected.trianglepath.dotted").frame(width: 44, height: 44) }.accessibilityLabel(text("支撑", "Supports"))
        }.padding(4).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11)).disabled(disabled)
    }
    private var inspectorPanel: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Button { showingMachine = true } label: {
                    HStack { Image(systemName: session.preset == .genericMarlinPLA ? "printer" : "cube.transparent"); VStack(alignment: .leading, spacing: 3) { Text(session.machine.name).font(.subheadline.weight(.semibold)).lineLimit(2); Text(String(format: "%.0f × %.0f × %.0f mm", session.machine.bedWidth, session.machine.bedDepth, session.machine.buildHeight)).font(.caption).foregroundStyle(.secondary) }; Spacer(minLength: 2); Image(systemName: "chevron.right").font(.caption) }.frame(minHeight: 44)
                }.buttonStyle(.plain)
                HStack(spacing: 0) {
                    inspectorTab(.process, text("工艺", "Process")); inspectorTab(.support, text("支撑", "Support")); inspectorTab(.material, text("材料", "Material")); inspectorTab(.model, text("模型", "Model"))
                }
                Group {
                    switch inspector { case .process: processInspector; case .support: supportInspector; case .material: materialInspector; case .model: modelInspector }
                }.disabled(disabled)
                if let diagnostic = session.diagnostic {
                    Divider()
                    Label(text("操作未完成", "Operation did not finish"), systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.orange)
                    DisclosureGroup(text("详情", "Details")) { Text(diagnostic).font(.caption).textSelection(.enabled) }
                }
                Spacer(minLength: 12)
            }.padding(14)
        }.frame(maxHeight: .infinity, alignment: .top).background(Color(uiColor: .systemBackground)).clipped()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport in
                inspectorViewport = viewport
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)) { note in
                guard focusedSetting != nil,
                      (note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool) != false else { return }
                // A keyboard can change its scroll inset after reporting the
                // same viewport size (for example after native numeric input).
                inspectorKeyboardRevision &+= 1
            }
            .background {
                PrintInspectorLayoutCompletion(request: inspectorScrollRequest) { completed in
                    guard completed == inspectorScrollRequest, let field = completed.field else { return }
                    proxy.scrollTo(field, anchor: .center)
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
    private func inspectorTab(_ value: Inspector, _ title: String) -> some View {
        Button { inspector = value } label: { Text(title).font(.caption.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44).background(inspector == value ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6)) }.buttonStyle(.plain).foregroundStyle(inspector == value ? Color.accentColor : Color.secondary)
    }
    private var processInspector: some View {
        VStack(alignment: .leading, spacing: 16) {
            numberField(text("层高", "Layer height") + " · mm", value: $session.layerHeight).accessibilityIdentifier("printing.layerHeight")
            if invalidLayer {
                Label(layerHint, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).accessibilityIdentifier("printing.layer.issue")
            }
            if session.preset == .genericMarlinPLA {
                numericSlider(text("填充密度", "Infill"), key: "sliceFillSparse", default: 0.15, range: 0...1, percent: true)
                numberField(text("外壁层数", "Walls"), value: setting("sliceShells", 2))
                numberField(text("顶层", "Top layers"), value: setting("sliceTopLayers", 4))
                numberField(text("底层", "Bottom layers"), value: setting("sliceBottomLayers", 4))
                numberField(text("打印速度", "Print speed") + " · mm/s", value: setting("outputFeedrate", 45))
                Toggle(text("生成支撑", "Generate supports"), isOn: flag("sliceSupportEnable"))
            } else {
                numberField(text("曝光", "Exposure") + " · s", value: setting("slaLayerOn", 2.5))
                numberField(text("底层曝光", "Bottom exposure") + " · s", value: setting("slaBaseOn", 25))
                numberField(text("壳体厚度", "Shell thickness") + " · mm", value: setting("slaShell", 0))
                numberField(text("底层数", "Bottom layers"), value: Binding(get: { Double(session.machine.resin.bottomLayers) }, set: { session.machine.resin.bottomLayers = Int($0.isFinite ? $0.clamped(to: 0...1_000) : 0) }))
                Button(text("平台、升降与曝光布局", "Platform, lift and exposure layout"), systemImage: "slider.horizontal.3") { showingMachine = true }.frame(minHeight: 44)
            }
            Divider()
            HStack { Text(text("当前盘", "Current plate")).foregroundStyle(.secondary); Spacer(); Text("\(session.objects.count) " + text("个模型", "objects")) }.font(.caption)
            if let layers = session.document.resultLayerCount {
                HStack {
                    Text(session.resultIsCurrent ? text("切片层数", "Sliced layers") : text("上次切片", "Previous slice")).foregroundStyle(.secondary)
                    Spacer()
                    Text(layers.formatted()).monospacedDigit()
                }.font(.caption)
                if !session.resultIsCurrent { Text(text("模型或设置已改变，请重新切片。", "The model or settings changed. Slice again.")).font(.caption).foregroundStyle(.secondary) }
            }
            Button { Task { await session.saveSettings() } } label: { Label(text("保存配置", "Save settings"), systemImage: "checkmark").frame(maxWidth: .infinity, minHeight: 44) }.buttonStyle(.bordered).disabled(!session.hasUnsavedSettings)
        }
    }
    private var supportInspector: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle(text("生成支撑", "Generate supports"), isOn: flag(session.preset == .genericMarlinPLA ? "sliceSupportEnable" : "slaSupportEnable"))
            numericSlider(text("支撑密度", "Support density"), key: session.preset == .genericMarlinPLA ? "sliceSupportDensity" : "slaSupportDensity", default: 0.15, range: 0.01...1, percent: true)
            if session.preset == .genericMarlinPLA { numberField(text("悬垂角度", "Overhang angle") + " · °", value: setting("sliceSupportAngle", 45)) }
            else { numberField(text("支撑直径", "Support diameter") + " · mm", value: setting("slaSupportSize", 0.4)); numberField(text("基座层数", "Raft layers"), value: setting("slaSupportLayers", 5)) }
            Text(text("自动支撑会在下次切片时生成。", "Automatic supports are generated during the next slice.")).font(.caption).foregroundStyle(.secondary)
        }
    }
    private var materialInspector: some View {
        VStack(alignment: .leading, spacing: 16) {
            if session.preset == .genericMarlinPLA {
                ForEach(session.machine.tools) { nozzle in
                    HStack { Circle().fill(nozzle.id == 0 ? Color.teal : Color.orange).frame(width: 12, height: 12); Text(text("工具", "Tool") + " \(nozzle.id) · " + String(format: "%.2f mm", nozzle.nozzleDiameter)); Spacer() }.font(.subheadline)
                }
                if let object = session.selectedObject {
                    Picker(text("所选模型的工具", "Selected object tool"), selection: Binding(get: { object.toolID }, set: { value in Task { await session.perform(.init(action: .assignTool, objectID: object.id, toolID: value)) } })) {
                        ForEach(session.machine.tools) { nozzle in Text(text("工具", "Tool") + " \(nozzle.id)").tag(nozzle.id) }
                    }
                }
                numberField(text("喷嘴温度", "Nozzle temperature") + " · °C", value: setting("outputTemp", 200))
                numberField(text("热床温度", "Bed temperature") + " · °C", value: setting("outputBedTemp", 60))
                Button(text("喷头与工具偏移", "Nozzles and tool offsets"), systemImage: "wrench.adjustable") { showingMachine = true }.frame(minHeight: 44)
                Text(text("每盘使用一个工具。不同工具的模型可分盘切片。", "Use one tool per plate. Slice different tools on separate plates.")).font(.caption).foregroundStyle(.secondary)
            } else {
                Label(text("树脂 · CTB v3", "Resin · CTB v3"), systemImage: "drop.fill").foregroundStyle(.purple)
                numberField(text("曝光", "Exposure") + " · s", value: setting("slaLayerOn", 2.5))
                numberField(text("底层曝光", "Bottom exposure") + " · s", value: setting("slaBaseOn", 25))
                Button(text("曝光布局", "Exposure layout"), systemImage: "rectangle.and.hand.point.up.left") { showingMachine = true }.frame(minHeight: 44)
            }
        }
    }
    private var modelInspector: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let object = session.selectedObject {
                checkButton
                Label(object.name, systemImage: "cube.fill").font(.subheadline.weight(.semibold)).foregroundStyle(.teal)
                if tool == .select || tool == .move {
                    numberField("ΔX · mm", value: $transformX); numberField("ΔY · mm", value: $transformY); numberField("ΔZ · mm", value: $transformZ)
                    Button(text("应用移动", "Apply move"), systemImage: "move.3d") { Task { await session.editMesh(.translate(transformX, transformY, transformZ)); transformX = 0; transformY = 0; transformZ = 0 } }.frame(minHeight: 44)
                }
                if tool == .select || tool == .rotate {
                    numberField(text("旋转角度", "Rotation") + " · °", value: $rotation)
                    HStack { ForEach(0..<3) { axis in Button("\(["X", "Y", "Z"][axis])") { Task { await session.editMesh(.rotate(axis: axis, degrees: rotation)) } }.buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 44) } }
                }
                if tool == .select || tool == .scale {
                    numberField(text("缩放", "Scale") + " · %", value: $scale)
                    Button(text("应用缩放", "Apply scale"), systemImage: "arrow.up.left.and.arrow.down.right") { Task { await session.editMesh(.scale(scale / 100)); scale = 100 } }.frame(minHeight: 44)
                }
                Divider()
                Button(text("居中", "Center"), systemImage: "scope") { Task { await session.editMesh(.center) } }.frame(minHeight: 44)
                Button(text("落到平台", "Drop to bed"), systemImage: "arrow.down.to.line") { Task { await session.editMesh(.dropToBed) } }.frame(minHeight: 44)
                objectMenu(object)
            } else { Text(text("选择模型以调整位置和尺寸。", "Select an object to adjust its position and size.")).foregroundStyle(.secondary) }
        }
    }
    @ViewBuilder private func objectMenu(_ object: PrintObjectDocument) -> some View {
        Button(text("复制到当前盘", "Duplicate on plate"), systemImage: "doc.on.doc") { Task { await session.perform(.init(action: .duplicateObject, objectID: object.id)) } }.frame(minHeight: 44)
        Menu(text("移到另一打印盘", "Move to another plate"), systemImage: "square.3.layers.3d") {
            ForEach(session.plates.filter { $0.id != object.plateID }) { plate in Button(plate.name) { Task { await session.perform(.init(action: .moveObject, objectID: object.id, plateID: plate.id)) } } }
        }.frame(minHeight: 44).disabled(session.plates.count < 2)
        Button(text("移除模型", "Remove object"), systemImage: "trash", role: .destructive) { Task { await session.perform(.init(action: .removeObject, objectID: object.id)) } }.frame(minHeight: 44)
    }
    private var assistantPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Label(text("打印助手", "Print assistant"), systemImage: "sparkles").font(.subheadline.weight(.semibold)); Spacer(); Button { showingAssistant = false } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }.accessibilityLabel(text("收起助手", "Close assistant")) }
            ScrollView(.horizontal) { HStack {
                Button(text("排好这一盘", "Arrange this plate")) { Task { await session.perform(.init(action: .arrange)) } }
                Button(text("优先考虑强度", "Prioritize strength")) { session.processSettings["sliceFillSparse"] = 0.4; session.processSettings["sliceShells"] = 4; Task { await session.saveSettings() } }.disabled(session.preset != .genericMarlinPLA)
                Button(text("减少支撑用料", "Reduce support material")) { session.processSettings[session.preset == .genericMarlinPLA ? "sliceSupportDensity" : "slaSupportDensity"] = 0.1; Task { await session.saveSettings() } }
            }.buttonStyle(.bordered).disabled(disabled) }
            Text(text("这些快捷调整会直接应用，可撤销。也可在对话中让 AI 编辑此项目。", "Quick adjustments apply directly and can be undone. You can also ask AI to edit this project in a conversation.")).font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 14).padding(.bottom, 12).background(.bar)
    }
    private var importProfileButton: some View {
        Button(text("导入配置", "Import settings"), systemImage: "square.and.arrow.down") {
            focusedSetting = nil; importingProfile = true
        }.disabled(disabled).accessibilityIdentifier("printing.importSettings")
    }
    private var exportPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Label(text("导出打印文件", "Export print file"), systemImage: "square.and.arrow.up").font(.title2.weight(.semibold))
                if let result = session.result {
                    LabeledContent(text("打印盘", "Plate"), value: plateName).lineLimit(2)
                    if !session.resultIsCurrent { Label(text("设置或模型已更改，请重新切片。", "Settings or objects changed. Slice again."), systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    LabeledContent(text("文件格式", "Format"), value: result.pathExtension.uppercased())
                    if let count = session.document.resultLayerCount { LabeledContent(session.resultIsCurrent ? text("层数", "Layers") : text("上次结果层数", "Previous result layers"), value: count.formatted()) }
                    ShareLink(item: result) { Label(text("存储或共享完整文件", "Save or share complete file"), systemImage: "square.and.arrow.up").frame(maxWidth: .infinity, minHeight: 44) }.buttonStyle(.borderedProminent).disabled(!session.resultIsCurrent).accessibilityIdentifier("printing.export")
                } else {
                    Text(text("完成切片后可以导出完整 G-code 或 CTB 文件。", "Slice first to export a complete G-code or CTB file.")).foregroundStyle(.secondary)
                    Button(text("返回准备", "Back to prepare")) { stage = .prepare }.buttonStyle(.bordered)
                }
                PrintDeliverySection(session: session)
                Divider()
                Text(text("机器与工艺配置", "Machine and process settings")).font(.headline)
                importProfileButton
                Button(text("保存配置副本", "Save settings copy"), systemImage: "doc.badge.gearshape") {
                    Task { exportConfiguration = await session.exportConfiguration() }
                }.disabled(disabled || invalidLayer).accessibilityIdentifier("printing.exportSettings")
                if let exportConfiguration {
                    ShareLink(item: exportConfiguration) {
                        Label(text("共享配置", "Share settings"), systemImage: "square.and.arrow.up")
                    }
                }
            }.padding(24).frame(maxWidth: 480).frame(maxWidth: .infinity)
        }.accessibilityIdentifier("printing.export.scroll")
    }
    private var footer: some View {
        HStack(spacing: 12) {
            if invalidLayer {
                Button {
                    revealInspector(.process)
                    focusedSetting = text("层高", "Layer height") + " · mm"
                } label: { Label(layerHint, systemImage: "exclamationmark.triangle").lineLimit(2) }
                    .font(.caption).foregroundStyle(.orange).frame(minHeight: 44)
            } else if !session.locatedFailures.isEmpty {
                Button {
                    if let first = session.locatedFailures.first {
                        Task {
                            await session.focusOnFailure(first)
                            stage = .prepare; inspector = .model; showingInspector = true; showSettingsRequest += 1
                        }
                    }
                } label: {
                    Label(text("定位失败模型", "Locate failed object") + " (\(session.locatedFailures.count))", systemImage: "scope").frame(minHeight: 44)
                }.font(.caption).foregroundStyle(.red).accessibilityIdentifier("printing.locateFailure")
                Button { showingMultiPlateReview = true } label: {
                    Image(systemName: "list.bullet.rectangle").frame(width: 36, height: 44)
                }.accessibilityLabel(text("打开多盘复核", "Open multi-plate review"))
            } else if session.diagnostic != nil {
                Button { showingIssue = true } label: {
                    Label(text("查看问题", "Review issue"), systemImage: "exclamationmark.triangle").frame(minHeight: 44)
                }.font(.caption).foregroundStyle(.orange).accessibilityIdentifier("printing.issue")
            } else {
                Label(plateName + " · \(session.objects.count) " + text("个模型", "objects"), systemImage: "square.3.layers.3d").font(.caption).lineLimit(1)
            }
            Spacer(minLength: 0)
            if session.isBusy {
                Text(session.progress.formatted(.percent.precision(.fractionLength(0)))).font(.caption).monospacedDigit()
                Button(role: .destructive) { session.cancel() } label: {
                    Label(session.isCancelling ? text("正在停止", "Stopping") : text("停止", "Stop"), systemImage: "stop.fill")
                        .frame(minHeight: 44)
                }.buttonStyle(.bordered).disabled(session.isCancelling).accessibilityIdentifier("printing.stop")
            } else {
                let canExport = stage == .preview && session.resultIsCurrent
                let canPreview = stage == .export && session.resultIsCurrent
                Button {
                    if canExport { stage = .export }
                    else if canPreview { stage = .preview }
                    else { session.slice() }
                } label: {
                    Label(canExport ? text("导出文件", "Export file") : canPreview ? text("预览", "Preview") : text("切片", "Slice"),
                          systemImage: canExport ? "square.and.arrow.up" : canPreview ? "square.stack.3d.up" : "play.fill")
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 44).padding(.horizontal, 10)
                }
                .buttonStyle(.borderedProminent)
                .disabled(disabled || session.cadSourceNeedsUpdate || session.objects.isEmpty || invalidLayer)
                .accessibilityIdentifier("printing.slice")
            }
        }.padding(.horizontal, 14).padding(.vertical, 8).background(.bar)
    }
    private func setting(_ key: String, _ fallback: Double) -> Binding<Double> { Binding(get: { session.processSettings[key] ?? fallback }, set: { session.processSettings[key] = $0 }) }
    private func flag(_ key: String) -> Binding<Bool> { Binding(get: { (session.processSettings[key] ?? 0) != 0 }, set: { session.processSettings[key] = $0 ? 1 : 0 }) }
    private func numberField(_ title: String, value: Binding<Double>) -> some View {
        HStack { Text(title).font(.subheadline); Spacer(minLength: 6); TextField(title, value: value, format: .number.precision(.fractionLength(0...3))).keyboardType(.numbersAndPunctuation).focused($focusedSetting, equals: title).submitLabel(.done).onSubmit { focusedSetting = nil }.multilineTextAlignment(.trailing).frame(width: 90).padding(.horizontal, 8).frame(minHeight: 44).background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 6)) }.accessibilityElement(children: .contain).id(title)
    }
    private func numericSlider(_ title: String, key: String, default fallback: Double, range: ClosedRange<Double>, percent: Bool = false) -> some View {
        VStack(spacing: 6) { HStack { Text(title); Spacer(); Text(percent ? (session.processSettings[key] ?? fallback).formatted(.percent.precision(.fractionLength(0))) : (session.processSettings[key] ?? fallback).formatted()).monospacedDigit().foregroundStyle(.secondary) }.font(.subheadline); Slider(value: setting(key, fallback), in: range).accessibilityLabel(title) }
    }
}
private struct PrintInspectorScrollRequest: Equatable, Sendable {
    let owner: UUID
    let field: String?
    let viewport: CGSize
    let keyboardRevision: UInt64
}

/// Pure layout observation: no accessibility element, input, value or host
/// management. Deliver after this normal native layout call stack completes.
private struct PrintInspectorLayoutCompletion: UIViewRepresentable {
    let request: PrintInspectorScrollRequest
    let ready: @MainActor (PrintInspectorScrollRequest) -> Void
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.update(request, ready: ready) }
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.stop() }

    @MainActor final class Probe: UIView {
        private var request: PrintInspectorScrollRequest?
        private var ready: (@MainActor (PrintInspectorScrollRequest) -> Void)?
        private var generation: UInt64 = 0
        private var scheduled: UInt64?
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false; isAccessibilityElement = false; accessibilityElementsHidden = true
        }
        required init?(coder: NSCoder) { nil }
        func update(_ request: PrintInspectorScrollRequest, ready: @escaping @MainActor (PrintInspectorScrollRequest) -> Void) {
            self.ready = ready
            if self.request != request { self.request = request; generation &+= 1; scheduled = nil }
            setNeedsLayout()
        }
        func stop() { generation &+= 1; request = nil; ready = nil }
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let request, request.field != nil, let window,
                  window.isKeyWindow, window.windowScene?.activationState == .foregroundActive,
                  request.viewport.width.isFinite, request.viewport.height.isFinite,
                  request.viewport.width > 0, request.viewport.height > 0 else { return }
            let pixel = 1 / max(1, traitCollection.displayScale)
            guard abs(bounds.width - request.viewport.width) <= pixel,
                  abs(bounds.height - request.viewport.height) <= pixel, scheduled != generation else { return }
            let token = generation, boundsAtLayout = bounds, windowBoundsAtLayout = window.bounds
            scheduled = token
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, self.generation == token else { return }
                guard let window, self.window === window, window.isKeyWindow,
                      self.request == request, self.bounds == boundsAtLayout,
                      window.bounds == windowBoundsAtLayout else { self.scheduled = nil; return }
                self.ready?(request)
            }
        }
    }
}
private extension Double { func clamped(to range: ClosedRange<Double>) -> Double { min(range.upperBound, max(range.lowerBound, self)) } }

private struct PrintProfileReview: Identifiable {
    let id = UUID()
    let settings: PrintSettingsFile
    let revision: UInt64
    let draft: PrintSettingsFile
}

private struct PrintProfileConfirmation: View {
    let session: PrintProjectSession
    let review: PrintProfileReview
    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        let machine = review.settings.machine
        NavigationStack {
            Form {
                Section {
                    LabeledContent(t("机器", "Machine"), value: machine.name)
                    LabeledContent(t("构建空间", "Build volume"), value: String(format: "%.1f × %.1f × %.1f mm", machine.bedWidth, machine.bedDepth, machine.buildHeight))
                    LabeledContent(t("工艺", "Process"), value: review.settings.preset == .genericMarlinPLA ? "FDM" : "CTB v3")
                    LabeledContent(t("层高", "Layer height"), value: review.settings.layerHeight.formatted() + " mm")
                } footer: {
                    Text(t("替换所有盘的机器和工艺设置，包括未保存的更改。应用后需要重新切片。",
                           "Replaces machine and process settings for all plates, including unsaved changes. Slice again after applying."))
                }
                if machine.scripts != review.draft.machine.scripts || machine.scripts != PrintGCodeScripts() {
                    Section(t("自定义 G-code", "Custom G-code")) {
                        Text(t("请先检查以下指令。仅导入可信来源的配置。", "Review these commands. Only apply trusted settings."))
                            .foregroundStyle(.orange)
                        block(t("开始", "Start"), machine.scripts.start)
                        block(t("结束", "End"), machine.scripts.end)
                        block(t("换工具", "Tool change"), machine.scripts.toolChange)
                        block(t("每层前", "Before layer"), machine.scripts.beforeLayer)
                        block(t("每层后", "After layer"), machine.scripts.afterLayer)
                        block(t("暂停", "Pause"), machine.scripts.pause)
                    }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .navigationTitle(t("复核打印配置", "Review settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(t("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("应用", "Apply")) {
                        Task {
                            do {
                                guard review.draft == session.draftSettings else { throw PersonalContentError.changedDocument }
                                try await session.applyConfiguration(review.settings, expectedRevision: review.revision)
                                dismiss()
                            } catch { failure = error.localizedDescription }
                        }
                    }
                    .disabled(session.isBusy || session.isEditing)
                }
            }
        }
    }

    @ViewBuilder private func block(_ label: String, _ value: String) -> some View {
        if !value.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(verbatim: value).font(.footnote.monospaced()).textSelection(.enabled)
            }
        }
    }
}

private struct PrintPlateChecks: View {
    let session: PrintProjectSession
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [PrintObjectCheck] = []
    @State private var revision: UInt64?
    @State private var failure: String?
    @State private var selection = Set<UUID>()
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        NavigationStack {
            List {
                if let failure { Text(failure).foregroundStyle(.red) }
                if let revision, revision == session.document.revision {
                    Section {
                        if Set(rows.map(\.tool)).count > 1 {
                            warning(t("请将不同工具的模型分盘。", "Separate objects by tool onto different plates."))
                        }
                        Button(t("自动排布", "Arrange all"), systemImage: "square.grid.2x2") {
                            commit([.init(action: .arrange)], revision: revision)
                        }.disabled(rows.isEmpty)
                        if !selection.isEmpty {
                            Menu {
                                ForEach(session.plates.filter { $0.id != session.document.plateID }) { plate in
                                    Button(plate.name) {
                                        commit(selection.map { .init(action: .moveObject, objectID: $0, plateID: plate.id) }, revision: revision)
                                    }
                                }
                            } label: {
                                Label(t("移动到其他盘", "Move to plate") + " (\(selection.count))", systemImage: "square.stack")
                            }.disabled(session.plates.count < 2 || selection.count > 100)
                        }
                    } footer: {
                        Text(t("勾选模型可批量移盘，每次最多 100 个。检查结果仅供复核，不会自动修改模型。",
                               "Select up to 100 objects to move between plates. Checks do not modify the models."))
                    }
                    ForEach(rows) { row in
                        Section { object(row, revision: revision) }
                    }
                } else if failure == nil {
                    ProgressView(t("正在检查模型", "Checking models"))
                }
            }
            .disabled(session.isBusy || session.isEditing)
            .navigationTitle(t("检查打印盘", "Check plate"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(t("完成", "Done")) { dismiss() } }
            }
            .task(id: session.document.revision) {
                let key = session.document.revision
                failure = nil
                do {
                    let values = try await session.disk.inspect(session.objects)
                    guard !Task.isCancelled, key == session.document.revision else { return }
                    selection.removeAll()
                    rows = values
                    revision = key
                } catch { if !Task.isCancelled { failure = error.localizedDescription } }
            }
        }
    }

    private func warning(_ issue: String) -> some View {
        Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
    }

    @ViewBuilder private func object(_ row: PrintObjectCheck, revision: UInt64) -> some View {
        let geometry = row.geometry
        let size = geometry.maximum - geometry.minimum
        Button {
            if !selection.insert(row.id).inserted { selection.remove(row.id) }
        } label: {
            Label(row.name, systemImage: selection.contains(row.id) ? "checkmark.circle.fill" : "circle")
        }
        LabeledContent("T\(row.tool)", value: String(format: "%.2f × %.2f × %.2f mm", size.x, size.y, size.z))
        if !geometry.fits(session.plateMachine) { warning(t("超出构建空间", "Outside the build volume")) }
        if geometry.minimum.z > 0.001 { warning(t("未接触平台", "Above the bed")) }
        if rows.contains(where: { $0.id != row.id && geometry.overlapsBounds(of: $0.geometry) }) {
            warning(t("包围盒重叠，请确认模型间距。", "Bounding boxes overlap. Check spacing."))
        }
        if !geometry.isClosedAndConsistent {
            warning(t("表面连接异常，请在原模型中修复。", "Review surface connections in the source model."))
            LabeledContent(t("开放边", "Open edges"), value: geometry.boundaryEdges.formatted())
            LabeledContent(t("非流形边", "Non-manifold edges"), value: geometry.nonManifoldEdges.formatted())
            LabeledContent(t("方向不一致的边", "Inconsistent edges"), value: geometry.inconsistentEdges.formatted())
        } else if geometry.removableFaces == 0 {
            Label(t("表面闭合，边方向一致", "Closed surface with consistent edges"), systemImage: "checkmark.circle").foregroundStyle(.green)
        }
        if geometry.removableFaces > 0 {
            Button(t("移除重复面和退化面", "Remove duplicate and degenerate faces") + " (\(geometry.removableFaces))") {
                Task {
                    do { try await session.repairObject(row.id, expectedRevision: revision) }
                    catch { failure = error.localizedDescription }
                }
            }
        }
    }
    private func commit(_ edits: [PrintProjectEdit], revision: UInt64) {
        Task {
            do { try await session.apply(edits, expectedRevision: revision) }
            catch { failure = error.localizedDescription }
        }
    }
}
#endif
