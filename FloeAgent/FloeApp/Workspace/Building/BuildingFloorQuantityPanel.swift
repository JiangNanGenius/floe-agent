// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(FloeBuildingEditor)
import SwiftUI
import CryptoKit
import Darwin
import FloeCAD
import FloeBuildingEditor
import FloeBuildingRecords
import FloeBuildingWorkspace

extension BuildingModelSnapshot {
    init(_ model: CADBuildingDocument) {
        name = model.name
        storeys = model.storeys.map { BuildingFloorSpec(id: $0.id, name: $0.name, elevationMM: $0.elevationMM, heightMM: $0.heightMM) }
        elements = model.elements.map {
            BuildingComponentSpec(id: $0.id, storeyID: $0.storeyID, kind: $0.kind.rawValue, name: $0.name,
                a: $0.a, b: $0.b, thicknessMM: $0.thicknessMM, heightMM: $0.heightMM, baseOffsetMM: $0.baseOffsetMM,
                hostID: $0.hostID, offsetMM: $0.offsetMM, widthMM: $0.widthMM, stepCount: $0.stepCount)
        }
    }

    func cadDocument() -> CADBuildingDocument {
        var document = CADBuildingDocument(name: name)
        document.storeys = storeys.map { CADBuildingStorey(name: $0.name, elevationMM: $0.elevationMM, heightMM: $0.heightMM).withID($0.id) }
        document.elements = elements.map {
            var element = CADBuildingElement(storeyID: $0.storeyID, kind: CADBuildingElement.Kind(rawValue: $0.kind) ?? .slab,
                name: $0.name, a: $0.a, b: $0.b, thicknessMM: $0.thicknessMM, heightMM: $0.heightMM,
                baseOffsetMM: $0.baseOffsetMM, hostID: $0.hostID, offsetMM: $0.offsetMM,
                widthMM: $0.widthMM, stepCount: $0.stepCount)
            element.id = $0.id
            return element
        }
        return document
    }
}

private extension CADBuildingStorey {
    func withID(_ id: UUID) -> CADBuildingStorey {
        var copy = self; copy.id = id; return copy
    }
}

/// Executes floor/component edits against the mounted project's real native CAD
/// document with the same CAS + rollback discipline as wall edits. Persistence
/// remains owned by the project's Save / checkpoint lifecycle.
@MainActor enum BuildingFloorComponentService {
    static func snapshot(context: BuildingEditorToolContext) throws -> (model: BuildingModelSnapshot, walls: BuildingWallSnapshot) {
        let walls = try context.wallSnapshot()
        let document = try context.nativeDocument.building() ?? initialBuilding(context: context)
        return (BuildingModelSnapshot(document), walls)
    }

    static func initialSnapshot(context: BuildingEditorToolContext) throws -> BuildingModelSnapshot {
        let document = try context.nativeDocument.building() ?? initialBuilding(context: context)
        return BuildingModelSnapshot(document)
    }

    static func initialBuilding(context: BuildingEditorToolContext) throws -> CADBuildingDocument {
        var model = CADBuildingDocument(name: try context.nativeDocument.name)
        let key = "floe.building.initial-floor/" + context.projectID.rawValue.uuidString
        var bytes = SHA256.hash(data: Data(key.utf8)).withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
        bytes.6 = (bytes.6 & 0x0f) | 0x80
        bytes.8 = (bytes.8 & 0x3f) | 0x80
        model.storeys[0].id = UUID(uuid: bytes)
        return model
    }

    @discardableResult
    static func apply(context: BuildingEditorToolContext, edit: BuildingModelEdit,
                      expectedChangeCount: Int, expectedWallRevision: Int) async throws -> UUID? {
        let document = try context.nativeDocument
        guard !document.isReadOnly else {
            throw BuildingFloorQuantityError.invalid(BuildingQuantityText.t("当前文档为只读。", "This document is read-only."))
        }
        let walls = try context.wallSnapshot()
        guard walls.changeCount == expectedChangeCount, walls.wallRevision == expectedWallRevision else {
            throw BuildingFloorQuantityError.stale(expected: expectedChangeCount, actual: walls.changeCount)
        }
        let existing = try document.building()
        let hadBuilding = existing != nil
        let base = try existing ?? initialBuilding(context: context)
        var value = BuildingModelSnapshot(base)
        let changedID = try edit.apply(to: &value)
        _ = try value.validated()
        let checkpoint = document.captureEditCheckpoint()
        var ownedChange = document.buildingChangeCount
        do {
            if !hadBuilding {
                try document.setBuilding(try initialBuilding(context: context), expectedChangeCount: ownedChange)
                ownedChange = document.buildingChangeCount
            }
            try document.setBuilding(value.cadDocument(), expectedChangeCount: ownedChange)
            _ = try context.wallSnapshot()
            return changedID
        } catch {
            if document.buildingChangeCount != ownedChange, !document.isClosed {
                document.restoreEditCheckpoint(checkpoint)
            }
            throw error
        }
    }

    static func quantities(context: BuildingEditorToolContext) async throws -> BuildingQuantityOverview {
        let (model, _) = try snapshot(context: context)
        let records = try await context.recordsSnapshot()
        return BuildingQuantityEngine.overview(model: model, bom: bomQuantity(records))
    }

    static func bomQuantity(_ records: BuildingWorkspaceSnapshot) -> BuildingBOMQuantity {
        var totals: [String: Double] = [:], byRole: [String: Double] = [:]
        var counted = 0, uncounted = 0
        for item in records.items {
            guard item.isCounted else { uncounted += 1; continue }
            counted += 1
            let kind = item.quantityKind?.rawValue ?? BOMQuantityKind.other.rawValue
            totals[kind, default: 0] += item.quantity
            byRole[item.role.rawValue, default: 0] += item.quantity
        }
        return BuildingBOMQuantity(totalsByKind: totals, countedItemCount: counted, uncountedItemCount: uncounted,
            byRole: byRole, draftsNeedingReview: records.drafts.filter { $0.needsReviewCount > 0 }.count,
            blockedDrafts: records.drafts.filter { $0.blockedCount > 0 }.count)
    }

    /// An export is a snapshot of the open project, not a saved CAD revision.
    nonisolated static func writeQuantityCSV(_ overview: BuildingQuantityOverview, projectID: UUID) throws -> URL {
        try Task.checkCancellation()
        let project = projectID.uuidString.lowercased()
        let root = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        // A not-yet-created directory may resolve as a file URL without a trailing slash.
        // Anchor both creation and cleanup to the opened directory, never following links.
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var directory = Darwin.open(root.path, flags)
        guard directory >= 0 else { throw PersonalContentError.changedDocument }
        defer { Darwin.close(directory) }
        var folder = root
        for part in ["FloeBuildingQuantities", project] {
            if mkdirat(directory, part, 0o700) != 0, errno != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let child = openat(directory, part, flags)
            guard child >= 0 else { throw PersonalContentError.changedDocument }
            Darwin.close(directory)
            directory = child
            folder.appendPathComponent(part, isDirectory: true)
        }
        let name = "Quantities-\(project.prefix(8))-\(UUID().uuidString.lowercased()).csv"
        let url = folder.appendingPathComponent(name)
        let bytes = Data(overview.csv().utf8)
        try Task.checkCancellation()
        let file = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            try handle.write(contentsOf: bytes)
            try handle.close()
            let saved = try PersonalPreviewFile(root: root, url: url, maximumBytes: bytes.count)
            guard try saved.data() == bytes else { throw PersonalContentError.changedDocument }
            try Task.checkCancellation()
            return url
        } catch {
            unlinkat(directory, name, 0)
            throw error
        }
    }
}

@MainActor struct BuildingFloorQuantitySheet: View {
    let context: BuildingEditorToolContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var tab = 0
    @State private var model: BuildingModelSnapshot?
    @State private var changeCount = 0
    @State private var wallRevision = 0
    @State private var quantities: BuildingQuantityOverview?
    @State private var selectedFloor: UUID?
    @State private var busy = false
    @State private var error: String?
    @State private var editingFloor: BuildingFloorSpec?
    @State private var addingFloor = false
    @State private var editingComponent: BuildingComponentSpec?
    @State private var addingComponent = false
    @State private var csvURL: URL?
    @State private var shareCSV = false
    @State private var csvTask: Task<Void, Never>?

    private func t(_ zh: String, _ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(t("视图", "View"), selection: $tab) {
                    Text(t("楼层与构件", "Floors & components")).tag(0)
                    Text(t("数量总览", "Quantities")).tag(1)
                }.pickerStyle(.segmented).padding(10)
                Divider()
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(.bar)
                }
                if busy && model == nil {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if tab == 0 {
                    floorsTab
                } else {
                    quantitiesTab
                }
            }
            .navigationTitle(t("楼层、构件与数量", "Floors, components & quantities"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("完成", "Done")) { dismiss() }.disabled(busy)
                }
                if tab == 0 {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button(t("新建楼层", "Add floor"), systemImage: "plus.rectangle") { addingFloor = true }
                            Button(t("新建构件", "Add component"), systemImage: "cube") { addingComponent = true }
                                .disabled(model?.storeys.isEmpty != false)
                        } label: { Image(systemName: "plus").frame(minWidth: 44, minHeight: 44) }
                        .accessibilityIdentifier("building.floors.addMenu")
                    }
                } else {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            guard csvTask == nil else { return }
                            csvTask = Task { @MainActor in
                                defer { csvTask = nil }
                                await exportCSV()
                            }
                        } label: { Image(systemName: "square.and.arrow.up").frame(minWidth: 44, minHeight: 44) }
                            .disabled(busy || quantities == nil)
                            .accessibilityLabel(t("导出数量 CSV", "Export quantities CSV"))
                            .accessibilityIdentifier("building.quantities.export")
                    }
                }
            }
            .sheet(isPresented: $addingFloor) {
                BuildingFloorEditSheet(floor: nil) { name, elevation, height in
                    await perform(.addFloor(name: name, elevationMM: elevation, heightMM: height))
                }
            }
            .sheet(item: $editingFloor) { floor in
                BuildingFloorEditSheet(floor: floor) { name, elevation, height in
                    await perform(.updateFloor(id: floor.id, name: name, elevationMM: elevation, heightMM: height))
                } onDelete: { destination in
                    await perform(.deleteFloor(id: floor.id, moveElementsTo: destination))
                }
            }
            .sheet(isPresented: $addingComponent) {
                if let model {
                    BuildingComponentEditSheet(component: nil, model: model, defaultFloor: selectedFloor) { component in
                        await perform(.addComponent(component))
                    }
                }
            }
            .sheet(item: $editingComponent) { component in
                if let model {
                    BuildingComponentEditSheet(component: component, model: model, defaultFloor: component.storeyID) { updated in
                        await perform(.updateComponent(id: updated.id, name: updated.name, storeyID: updated.storeyID,
                            a: updated.a, b: updated.b, thicknessMM: updated.thicknessMM,
                            heightMM: updated.heightMM, baseOffsetMM: updated.baseOffsetMM, stepCount: updated.stepCount))
                    } onDelete: {
                        await perform(.deleteComponent(id: component.id))
                    }
                }
            }
            .onDisappear { csvTask?.cancel() }
            .sheet(isPresented: $shareCSV, onDismiss: { csvURL = nil }) {
                if let csvURL { NavigationStack { ShareLink(item: csvURL) { Label(csvURL.lastPathComponent, systemImage: "doc") }.navigationTitle(t("数量导出", "Quantity export")) } }
            }
            .task { await reload() }
        }
    }

    private var floorsTab: some View {
        List {
            if let model {
                ForEach(model.storeys) { floor in
                    let elements = model.elements.filter { $0.storeyID == floor.id }
                    Section {
                        ForEach(BuildingComponentSpec.supportedKinds.sorted(), id: \.self) { kind in
                            let rows = elements.filter { $0.kind == kind }
                            if !rows.isEmpty {
                                DisclosureGroup {
                                    ForEach(rows) { element in
                                        Button { editingComponent = element } label: {
                                            HStack {
                                                Text(element.name).lineLimit(1)
                                                Spacer()
                                                Text(dimensionSummary(element)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }.contentShape(Rectangle())
                                        }.buttonStyle(.plain)
                                        .accessibilityIdentifier("building.component.\(element.id.uuidString)")
                                    }
                                } label: {
                                    Label("\(kindTitle(kind)) (\(rows.count))", systemImage: symbol(kind))
                                }
                            }
                        }
                        if elements.isEmpty {
                            Text(t("此楼层暂无构件", "No components on this floor")).font(.caption).foregroundStyle(.secondary)
                        }
                    } header: {
                        HStack {
                            Button { editingFloor = floor } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "building.2")
                                    Text(floor.name).font(.subheadline.weight(.semibold))
                                    Text("\(t("标高", "Elev.")) \(Int(floor.elevationMM)) · \(t("层高", "H")) \(Int(floor.heightMM)) mm")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.buttonStyle(.borderless)
                            .accessibilityIdentifier("building.floor.\(floor.id.uuidString)")
                            Spacer()
                        }
                    }
                }
            }
        }.listStyle(.insetGrouped).disabled(busy)
    }

    private var quantitiesTab: some View {
        List {
            if let quantities {
                Section(t("几何数量", "Geometry takeoff")) {
                    LabeledContent(t("墙体总长", "Total wall length"), value: "\(quantities.totalWallLengthM.formatted(.number.precision(.fractionLength(0...2)))) m")
                    LabeledContent(t("墙体净面积", "Net wall area"), value: "\(quantities.totalWallNetAreaM2.formatted(.number.precision(.fractionLength(0...2)))) m²")
                    LabeledContent(t("门窗洞口面积", "Door/window opening area"), value: "\(quantities.totalOpeningAreaM2.formatted(.number.precision(.fractionLength(0...2)))) m²")
                    LabeledContent(t("楼板／屋面面积", "Slab & roof area"), value: "\(quantities.totalSlabAreaM2.formatted(.number.precision(.fractionLength(0...2)))) m²")
                    LabeledContent(t("房间面积", "Space area"), value: "\(quantities.totalSpaceAreaM2.formatted(.number.precision(.fractionLength(0...2)))) m²")
                    LabeledContent(t("结构体积", "Structure volume"), value: "\(quantities.totalStructureVolumeM3.formatted(.number.precision(.fractionLength(0...3)))) m³")
                }
                ForEach(quantities.floors) { floor in
                    Section(floor.name) {
                        LabeledContent(t("墙长 / 净面积", "Wall length / net area"), value: "\(floor.wallLengthM.formatted(.number.precision(.fractionLength(0...2)))) m · \(floor.wallNetAreaM2.formatted(.number.precision(.fractionLength(0...2)))) m²")
                        if floor.openingAreaM2 > 0 {
                            LabeledContent(t("门窗洞口", "Door/window openings"), value: "\(floor.openingAreaM2.formatted(.number.precision(.fractionLength(0...2)))) m²")
                        }
                        if floor.slabAreaM2 > 0 { LabeledContent(t("楼板／屋面", "Slabs / roofs"), value: "\(floor.slabAreaM2.formatted(.number.precision(.fractionLength(0...2)))) m²") }
                        if floor.spaceAreaM2 > 0 { LabeledContent(t("房间面积", "Space area"), value: "\(floor.spaceAreaM2.formatted(.number.precision(.fractionLength(0...2)))) m²") }
                        LabeledContent(t("结构体积", "Structure volume"), value: "\(floor.structureVolumeM3.formatted(.number.precision(.fractionLength(0...3)))) m³")
                        ForEach(floor.countsByKind.sorted(by: { $0.key < $1.key }), id: \.key) { kind, count in
                            LabeledContent(kindTitle(kind), value: "\(count)")
                        }
                    }
                }
                Section(t("工程清单数量", "Records BOM quantities")) {
                    if quantities.bom.totalsByKind.isEmpty {
                        Text(t("暂无已审核采用的清单条目", "No adopted BOM items yet")).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(quantities.bom.totalsByKind.sorted(by: { $0.key < $1.key }), id: \.key) { kind, value in
                        LabeledContent(bomKindTitle(kind), value: value.formatted(.number.precision(.fractionLength(0...2))))
                    }
                    LabeledContent(t("已计数 / 未计数条目", "Counted / uncounted items"), value: "\(quantities.bom.countedItemCount) / \(quantities.bom.uncountedItemCount)")
                    if quantities.bom.draftsNeedingReview > 0 || quantities.bom.blockedDrafts > 0 {
                        Label(t("\(quantities.bom.draftsNeedingReview) 份草稿待审核，\(quantities.bom.blockedDrafts) 份有阻断问题", "\(quantities.bom.draftsNeedingReview) drafts need review; \(quantities.bom.blockedDrafts) blocked"), systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }.listStyle(.insetGrouped).disabled(busy)
    }

    private func dimensionSummary(_ element: BuildingComponentSpec) -> String {
        if ["door", "window"].contains(element.kind) {
            return "\(Int(element.widthMM ?? 0))×\(Int(element.heightMM)) mm"
        }
        if ["slab", "roof", "space"].contains(element.kind) {
            return "\(element.areaM2.formatted(.number.precision(.fractionLength(0...1)))) m² · \(Int(element.thicknessMM)) mm"
        }
        return "\(element.lengthMM.formatted(.number.precision(.fractionLength(0...0))))×\(Int(element.thicknessMM))×\(Int(element.heightMM)) mm"
    }

    private func kindTitle(_ kind: String) -> String {
        switch kind {
        case "wall": t("墙体", "Walls")
        case "slab": t("楼板", "Slabs")
        case "roof": t("屋面", "Roofs")
        case "stair": t("楼梯", "Stairs")
        case "column": t("柱", "Columns")
        case "beam": t("梁", "Beams")
        case "door": t("门", "Doors")
        case "window": t("窗", "Windows")
        case "space": t("房间", "Spaces")
        case "pipe": t("管道", "Pipes")
        case "duct": t("风管", "Ducts")
        default: kind
        }
    }
    private func bomKindTitle(_ kind: String) -> String {
        switch kind {
        case "devices": t("设备", "Devices")
        case "channels": t("通道／回路", "Channels")
        case "sets": t("套", "Sets")
        case "packages": t("包", "Packages")
        case "metres": t("米", "Metres")
        default: t("其他", "Other")
        }
    }
    private func symbol(_ kind: String) -> String {
        switch kind {
        case "wall": "rectangle.split.1x2"
        case "slab", "roof": "square.3.layers.3d"
        case "stair": "stairs"
        case "column": "column.viewfinder"
        case "beam": "lineweight"
        case "door": "door.left.hand.open"
        case "window": "window.horizontal"
        case "space": "square.dashed"
        default: "cube"
        }
    }

    private func reload() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            let snap = try BuildingFloorComponentService.snapshot(context: context)
            model = snap.model; changeCount = snap.walls.changeCount; wallRevision = snap.walls.wallRevision
            if selectedFloor == nil || !snap.model.storeys.contains(where: { $0.id == selectedFloor }) {
                selectedFloor = snap.model.storeys.first?.id
            }
            quantities = try await BuildingFloorComponentService.quantities(context: context)
        } catch { self.error = error.localizedDescription }
    }

    private func perform(_ edit: BuildingModelEdit) async -> Bool {
        guard !busy else { return false }
        busy = true; error = nil
        defer { busy = false }
        do {
            _ = try await BuildingFloorComponentService.apply(context: context, edit: edit,
                expectedChangeCount: changeCount, expectedWallRevision: wallRevision)
            await reload()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    private func exportCSV() async {
        guard !busy else { return }
        busy = true; error = nil; csvURL = nil
        defer { busy = false }
        do {
            try Task.checkCancellation()
            let (snapshot, walls) = try BuildingFloorComponentService.snapshot(context: context)
            let records = try await context.recordsSnapshot()
            try Task.checkCancellation()
            let current = try context.wallSnapshot()
            guard records.project.id == context.projectID, current.changeCount == walls.changeCount,
                  current.wallRevision == walls.wallRevision else {
                throw BuildingFloorQuantityError.stale(expected: walls.changeCount, actual: current.changeCount)
            }
            let overview = BuildingQuantityEngine.overview(model: snapshot, bom: BuildingFloorComponentService.bomQuantity(records))
            let project = context.projectID.rawValue
            let file = try await personalPreviewOffMain {
                try BuildingFloorComponentService.writeQuantityCSV(overview, projectID: project)
            }
            do {
                try Task.checkCancellation()
                let latest = try context.wallSnapshot()
                guard latest.changeCount == current.changeCount, latest.wallRevision == current.wallRevision else {
                    throw BuildingFloorQuantityError.stale(expected: current.changeCount, actual: latest.changeCount)
                }
                quantities = overview; csvURL = file; shareCSV = true
            } catch {
                if file.resolvingSymlinksInPath() == file { try? FileManager.default.removeItem(at: file) }
                throw error
            }
        } catch is CancellationError {
            return
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}

private struct BuildingFloorEditSheet: View {
    let floor: BuildingFloorSpec?
    let onSave: (String, Double?, Double) async -> Bool
    var onDelete: ((UUID?) async -> Bool)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var name = ""
    @State private var elevation = ""
    @State private var height = "3000"
    @State private var moveTo: UUID?
    @State private var busy = false
    private func t(_ zh: String, _ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }

    var body: some View {
        NavigationStack {
            Form {
                TextField(t("楼层名称", "Floor name"), text: $name)
                TextField(t("标高 mm（留空自动）", "Elevation mm (auto if empty)"), text: $elevation).keyboardType(.numbersAndPunctuation)
                TextField(t("层高 mm", "Height mm"), text: $height).keyboardType(.numberPad)
                if let onDelete {
                    Section {
                        Button(t("删除此楼层", "Delete floor"), role: .destructive) {
                            Task { busy = true; if await onDelete(moveTo) { dismiss() }; busy = false }
                        }.disabled(busy)
                    } footer: { Text(t("若楼层内仍有构件，可在楼层列表先移动构件，或取消删除。", "Move or remove components on this floor before deleting it.")) }
                }
            }
            .navigationTitle(floor == nil ? t("新建楼层", "Add floor") : t("编辑楼层", "Edit floor"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(t("取消", "Cancel")) { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("保存", "Save")) {
                        guard let h = Double(height) else { return }
                        Task { busy = true; if await onSave(name, Double(elevation), h) { dismiss() }; busy = false }
                    }.disabled(busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || Double(height) == nil)
                }
            }
            .onAppear {
                if let floor { name = floor.name; elevation = "\(floor.elevationMM)"; height = "\(floor.heightMM)" }
            }
        }
    }
}

private struct BuildingComponentEditSheet: View {
    let component: BuildingComponentSpec?
    let model: BuildingModelSnapshot
    let defaultFloor: UUID?
    let onSave: (BuildingComponentSpec) async -> Bool
    var onDelete: (() async -> Bool)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var kind = "slab"
    @State private var storeyID: UUID?
    @State private var name = ""
    @State private var au = "0"
    @State private var av = "0"
    @State private var bu = "4000"
    @State private var bv = "3000"
    @State private var thickness = "200"
    @State private var height = "3000"
    @State private var baseOffset = "0"
    @State private var steps = "12"
    @State private var hostID: UUID?
    @State private var offsetMM = "500"
    @State private var widthMM = "900"
    @State private var busy = false
    private func t(_ zh: String, _ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }
    private var floor: BuildingFloorSpec? { model.storeys.first { $0.id == storeyID } ?? model.storeys.first }

    var body: some View {
        NavigationStack {
            Form {
                Section(t("构件", "Component")) {
                    if component == nil {
                        Picker(t("类型", "Kind"), selection: $kind) {
                            ForEach(["slab", "roof", "column", "beam", "stair", "space", "pipe", "duct", "door", "window"], id: \.self) {
                                Text(title($0)).tag($0)
                            }
                        }.onChange(of: kind) { _, value in applyDefaults(value) }
                    } else {
                        LabeledContent(t("类型", "Kind"), value: title(kind))
                    }
                    TextField(t("名称", "Name"), text: $name)
                    if !["door", "window"].contains(kind) {
                        Picker(t("楼层", "Floor"), selection: $storeyID) {
                            ForEach(model.storeys) { Text($0.name).tag(Optional($0.id)) }
                        }
                    }
                }
                if ["door", "window"].contains(kind) {
                    Section(t("所在墙体洞口", "Wall opening")) {
                        Picker(t("宿主墙", "Host wall"), selection: $hostID) {
                            Text(t("请选择", "Choose")).tag(UUID?.none)
                            ForEach(model.elements.filter { $0.kind == "wall" && $0.storeyID == floor?.id }) { wall in
                                Text(wall.name).tag(Optional(wall.id))
                            }
                        }
                        TextField(t("起点距 mm", "Offset mm"), text: $offsetMM).keyboardType(.decimalPad)
                        TextField(t("宽度 mm", "Width mm"), text: $widthMM).keyboardType(.decimalPad)
                    }
                } else {
                    Section(t("平面坐标 mm", "Plan coordinates (mm)")) {
                        TextField("U1", text: $au).keyboardType(.numbersAndPunctuation)
                        TextField("V1", text: $av).keyboardType(.numbersAndPunctuation)
                        if kind != "column" {
                            TextField("U2", text: $bu).keyboardType(.numbersAndPunctuation)
                            TextField("V2", text: $bv).keyboardType(.numbersAndPunctuation)
                        }
                    }
                }
                Section(t("尺寸 mm", "Dimensions (mm)")) {
                    if kind != "space" { TextField(t("厚度／截面 mm", "Thickness mm"), text: $thickness).keyboardType(.decimalPad) }
                    if kind != "slab" && kind != "roof" && kind != "space" { TextField(t("高度 mm", "Height mm"), text: $height).keyboardType(.decimalPad) }
                    TextField(t("底部偏移 mm", "Base offset mm"), text: $baseOffset).keyboardType(.numbersAndPunctuation)
                    if kind == "stair" { TextField(t("步数 (2–64)", "Steps (2–64)"), text: $steps).keyboardType(.numberPad) }
                }
                if let onDelete {
                    Section { Button(t("删除构件", "Delete component"), role: .destructive) { Task { busy = true; if await onDelete() { dismiss() }; busy = false } }.disabled(busy) }
                }
            }
            .navigationTitle(component == nil ? t("新建构件", "Add component") : t("编辑构件", "Edit component"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(t("取消", "Cancel")) { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("保存", "Save")) { Task { await save() } }.disabled(busy || !valid)
                }
            }
            .onAppear {
                if let component {
                    kind = component.kind; storeyID = component.storeyID; name = component.name
                    au = "\(component.a[0])"; av = "\(component.a[1])"; bu = "\(component.b[0])"; bv = "\(component.b[1])"
                    thickness = "\(component.thicknessMM)"; height = "\(component.heightMM)"; baseOffset = "\(component.baseOffsetMM)"
                    steps = "\(component.stepCount ?? 12)"; hostID = component.hostID
                    offsetMM = "\(component.offsetMM ?? 500)"; widthMM = "\(component.widthMM ?? 900)"
                } else {
                    storeyID = defaultFloor ?? model.storeys.first?.id
                    applyDefaults(kind)
                }
            }
        }
    }

    private var valid: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, Double(thickness) != nil,
              Double(height) != nil, Double(baseOffset) != nil else { return false }
        if ["door", "window"].contains(kind) { return hostID != nil && Double(offsetMM) != nil && Double(widthMM) != nil }
        return Double(au) != nil && Double(av) != nil && (kind == "column" || (Double(bu) != nil && Double(bv) != nil))
    }

    private func applyDefaults(_ value: String) {
        guard let floor else { return }
        switch value {
        case "slab", "space": au = "0"; av = "0"; bu = "6000"; bv = "4000"; thickness = "200"; baseOffset = "0"
        case "roof": au = "0"; av = "0"; bu = "6000"; bv = "4000"; thickness = "200"; baseOffset = "\(floor.heightMM)"
        case "beam": au = "0"; av = "0"; bu = "4000"; bv = "0"; thickness = "200"; height = "400"; baseOffset = "\(max(0, floor.heightMM - 400))"
        case "column": au = "0"; av = "0"; thickness = "300"; height = "\(floor.heightMM)"; baseOffset = "0"
        case "stair": au = "0"; av = "0"; bu = "3000"; bv = "0"; thickness = "1000"; height = "\(floor.heightMM)"; baseOffset = "0"; steps = "12"
        case "pipe", "duct": au = "0"; av = "0"; bu = "4000"; bv = "0"; thickness = "100"; height = "100"; baseOffset = "2500"
        case "door", "window":
            if let wall = model.elements.first(where: { $0.kind == "wall" && $0.storeyID == floor.id }) {
                hostID = wall.id; au = "\(wall.a[0])"; av = "\(wall.a[1])"; bu = "\(wall.b[0])"; bv = "\(wall.b[1])"
            }
            offsetMM = "500"; widthMM = "900"; thickness = "30"
            height = value == "door" ? "2100" : "1200"; baseOffset = value == "door" ? "0" : "900"
        default: break
        }
        if name.isEmpty { name = title(value) }
    }

    private func save() async {
        guard let floor, let a0 = Double(au), let b0 = Double(av), let thick = Double(thickness),
              let h = Double(height), let base = Double(baseOffset) else { return }
        let a1 = Double(bu) ?? 0, b1 = Double(bv) ?? 0
        let isOpening = ["door", "window"].contains(kind)
        let host = isOpening ? model.elements.first(where: { $0.id == hostID }) : nil
        let spec = BuildingComponentSpec(id: component?.id ?? UUID(), storeyID: isOpening ? (host?.storeyID ?? floor.id) : floor.id,
            kind: kind, name: name, a: isOpening ? (host?.a ?? [a0, b0]) : [a0, b0], b: isOpening ? (host?.b ?? [a1, b1]) : [a1, b1],
            thicknessMM: thick, heightMM: h, baseOffsetMM: base, hostID: isOpening ? hostID : nil,
            offsetMM: isOpening ? Double(offsetMM) : nil, widthMM: isOpening ? Double(widthMM) : nil,
            stepCount: kind == "stair" ? Int(steps) : nil)
        busy = true
        if await onSave(spec) { dismiss() }
        busy = false
    }

    private func title(_ value: String) -> String {
        switch value {
        case "slab": t("楼板", "Slab")
        case "roof": t("屋面", "Roof")
        case "column": t("柱", "Column")
        case "beam": t("梁", "Beam")
        case "stair": t("楼梯", "Stair")
        case "space": t("房间", "Space")
        case "pipe": t("管道", "Pipe")
        case "duct": t("风管", "Duct")
        case "door": t("门", "Door")
        case "window": t("窗", "Window")
        default: value
        }
    }
}
#endif
