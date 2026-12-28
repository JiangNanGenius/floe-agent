// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import Observation
import FloeInteriorCore
import FloeBuildingAssets

struct BuildingFurnitureKey: Hashable {
    let assetID: String
    let version: String
    init(assetID: String, version: String) { self.assetID = assetID; self.version = version }
    init(_ item: FurnitureAssetSummary) {assetID=item.assetID;version=item.version}
}


enum BuildingPlanItem: Sendable {
    case basic(BuildingEssential)
    case fixture(BuildingLocalModel)
    case collection(BuildingFurnitureCollection.Item)
    case openModel(BuildingOpenModel)
    case duplicate(FurniturePlacementInput, FurnitureDimensions)

    static func catalog(_ asset: BuildingOpenAsset) -> Self { .openModel(BuildingOpenModel(asset)) }

    var key: (assetID: String, version: String) {
        switch self {
        case .basic(let item): (item.assetID, item.version)
        case .collection(let item): (item.assetID, item.version)
        case .fixture(let item): (item.assetID, item.version)
        case .openModel(let item): (item.assetID, item.version)
        case .duplicate(let input, _): (input.assetID, input.assetVersion)
        }
    }
    func name(_ zh: Bool) -> String {
        switch self {
        case .basic(let item): item.name(chinese: zh)
        case .collection(let item): zh ? item.zh : item.en
        case .fixture(let item): zh ? item.zh : item.en
        case .openModel(let item): item.name(chinese: zh)
        case .duplicate: zh ? "家具副本" : "Furniture copy"
        }
    }
    var dimensions: SIMD3<Double> {
        switch self {
        case .basic(let item): item.dimensions
        case .collection(let item): item.dimensions
        case .fixture(let item): item.dimensions
        case .openModel(let item): item.asset.dimensions
        case .duplicate(_, let size): SIMD3(size.widthMM, size.depthMM, size.heightMM)
        }
    }
    var sizing: FurnitureSizing {
        switch self {
        case .basic, .fixture, .collection: .sourceUnits(millimetresPerUnit: 1)
        case .openModel: .sourceUnits(millimetresPerUnit: 1000)
        case .duplicate(let input, _): input.sizing
        }
    }
    func validate(_ bundle: FurnitureAssetBundle) throws {
        let file = bundle.manifest
        guard file.assetID == key.assetID, file.version == key.version else {
            throw BuildingFurnitureInputError.wrongOfflinePin
        }
        switch self {
        case .basic(let item): try item.validate(bundle)
        case .collection(let item): try item.validate(bundle)
        case .fixture(let item): try item.validate(bundle)
        case .openModel(let item): try item.validate(bundle)
        case .duplicate(let input, _):
            guard file.mainFile.sha256 == input.sourceSHA256,
                  file.dependencySHA256 == input.dependencySHA256,
                  file.sourceBounds == input.sourceBounds, file.sourceOrientation == input.orientation
            else { throw BuildingFurnitureInputError.wrongOfflinePin }
        }
    }
}

struct BuildingBuiltInChoice: Identifiable, Sendable {
    let item: BuildingPlanItem
    let category: String
    var id: String { item.key.assetID }

    private init(_ item: BuildingPlanItem, _ category: String) {
        self.item = item
        self.category = category
    }

    static let all: [BuildingBuiltInChoice] = BuildingEssential.allCases.map { BuildingBuiltInChoice(.basic($0), $0.category) }
        + BuildingLocalModel.all.map { BuildingBuiltInChoice(.fixture($0), $0.category) }
    static let categories: [String] = all.reduce(into: [String]()) { keys, choice in
        if !keys.contains(choice.category) { keys.append(choice.category) }
    }

    static func title(_ key: String, chinese: Bool) -> String {
        switch key {
        case "bed": chinese ? "床" : "Beds"
        case "seating": chinese ? "座椅和沙发" : "Seating"
        case "table": chinese ? "桌几" : "Tables"
        case "storage": chinese ? "收纳" : "Storage"
        case "bathroom": chinese ? "卫浴" : "Bathroom"
        case "kitchen": chinese ? "厨具" : "Kitchen"
        default: chinese ? "全部" : "All"
        }
    }

    static func matching(_ query: String, category: String) -> [Self] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return all.filter { row in
            guard category.isEmpty || row.category == category else { return false }
            return text.isEmpty || [row.item.name(true), row.item.name(false), row.category,
                title(row.category, chinese: true), title(row.category, chinese: false)]
                .contains { $0.localizedCaseInsensitiveContains(text) }
        }
    }
}

enum BuildingFurnitureInputError: Error {case incompleteNumber(String), sizingRequired, selectionRequired, wrongOfflinePin, packageFileBudget}

/// Project-owned UI state. Views may be reconstructed or switched without
/// losing input or restarting a library job. Closing drains this owner's job
/// before the integrating project releases its working resource directory.
@MainActor @Observable
final class BuildingFurnitureWorkspace {
    enum Operation: Equatable {case idle, loading, importing, placing}
    typealias Place = @MainActor (URL, FurniturePlacementInput, FurnitureAssetPin) async throws -> Void
    let library: FurnitureAssetLibrary
    let resourcesDirectory: URL
    let copyLedger: BuildingFurnitureCopyLedger?
    private let placeNative: Place
    @ObservationIgnored private var listing: UUID?
    var rows: [FurnitureAssetSummary] = [] {
        didSet { listing = nil }
    }
    var projectPlacements: @MainActor () -> [FurniturePlacementInput] = { [] }
    var collectionInventory: BuildingCollectionInventory {
        BuildingCollectionInventory(rows: rows, pins: projectPins(), placements: projectPlacements())
    }
    var visibleProjectCollection: [BuildingCollectionInventory.Entry] {
        collectionInventory.projectEntries(in: BuildingFurnitureCollection.bundled?.items ?? [], search: search)
    }

    /// Reading the picker must not clear a placement notice or own an import.
    /// A newer list, remount or cancelled picker invalidates this result.
    func refreshPickerRows() async {
        guard !closed, !Task.isCancelled else { return }
        let token = UUID()
        listing = token
        defer { if listing == token { listing = nil } }
        guard let snapshot = try? await library.list(), listing == token, !closed, !Task.isCancelled else { return }
        if snapshot != rows { rows = snapshot }
    }
    var selection: BuildingFurnitureKey?
    var projectPins: @MainActor () -> [FurnitureAssetPin] = { [] }
    private var selectedProjectPin: FurnitureAssetPin?
    private(set) var projectCopyUnavailable = false
    private(set) var roomConflict: BuildingRoomClearance.Conflict?
    var selectedBundle: FurnitureAssetBundle? {
        didSet {
            selectedProjectPin = nil
            ceilingEligible = false
            fitWidth = false
            widthText = ""
            sourceSize = selectedBundle.flatMap { try? Self.orientedSize($0.manifest) }
        }
    }
    var fitWidth = false
    var widthText = ""
    private var sourceSize: FurnitureDimensions?

    // Only the source axes matter here. The placement itself is verified
    // again using the pinned offline copy and its measured native bounds.
    private static func orientedSize(_ manifest: FurnitureAssetManifest) throws -> FurnitureDimensions {
        let input = FurniturePlacementInput(instanceID: UUID(), roomID: nil, assetID: manifest.assetID,
            assetVersion: manifest.version, sourceSHA256: manifest.mainFile.sha256,
            dependencySHA256: manifest.dependencySHA256, sourceBounds: manifest.sourceBounds,
            orientation: manifest.sourceOrientation, sizing: .sourceUnits(millimetresPerUnit: 1),
            pose: .init(planXMM: 0, planYMM: 0, floorElevationMM: 0, elevationAboveFloorMM: 0,
                        yawDegrees: 0, anchor: .bottomCenter))
        return try FurniturePlacementPlanner.make(input).dimensionsMM
    }

    var proposedSize: FurnitureDimensions? {
        guard let sourceSize else { return nil }
        let ratio: Double
        if fitWidth {
            guard let width = try? number(widthText, field: "width"), width > 0 else { return nil }
            ratio = width / sourceSize.widthMM
        } else if useCatalogDimensions, let value = selectedBundle?.manifest.declaredDimensions {
            return value.millimetres
        } else if let sourceUnit {
            ratio = sourceUnit.millimetresPerUnit
        } else { return nil }
        let values = [sourceSize.widthMM, sourceSize.depthMM, sourceSize.heightMM].map { $0 * ratio }
        guard values.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 1e9 }) else { return nil }
        return .init(widthMM: values[0], depthMM: values[1], heightMM: values[2])
    }
    var search = ""
    var xText = "0"
    var yText = "0"
    var elevationText = "0" { didSet { manualLift = true } }
    var ceilingLayout: @MainActor () -> BuildingCeilingPlacement? = { nil }
    private(set) var ceilingEligible = false
    var manualLift = false

    // The panel also serves the built-in picker. Never apply this derived
    // field to a built-in choice, copy, move, or previously persisted pose.
    private func ceilingLift(_ pose: FurniturePose) -> Double? {
        guard ceilingEligible, !manualLift, let size = proposedSize else { return nil }
        return ceilingLayout()?.lift(floorID: nil, roomID: roomID, pose: pose,
                                     size: SIMD3(size.widthMM, size.depthMM, size.heightMM))
    }

    var panelLiftText: String {
        get {
            guard ceilingEligible, !manualLift, let current = try? pose(), let lift = ceilingLift(current)
            else { return elevationText }
            return String(format: "%.3f", lift)
        }
        set { elevationText = newValue }
    }

    func panelPose() throws -> FurniturePose {
        var result = try pose()
        if let lift = ceilingLift(result) { result.elevationAboveFloorMM = lift }
        return result
    }
    var yawText = "0"
    var floorElevationMM = 0.0
    var roomID: UUID?
    var useCatalogDimensions = true
    var allowNonUniformScaling = false
    var sourceUnit: FurnitureLengthUnit?
    var anchor: FurnitureAnchor = .bottomCenter
    var operation: Operation = .idle
    var errorDetails: String?
    var completedPlacementID: UUID?
    private var task: Task<Void, Never>?
    private var operationID: UUID?
    private var closed = false

    init(library: FurnitureAssetLibrary, resourcesDirectory: URL,
         copyLedger: BuildingFurnitureCopyLedger? = nil, place: @escaping Place) {
        self.copyLedger = copyLedger
        self.library=library;self.resourcesDirectory=resourcesDirectory;self.placeNative=place
    }
    private func createProjectCopy(_ pin: FurnitureAssetPin, at url: URL) async throws -> FurnitureAssetOfflineCopy {
        if let copyLedger {
            return try await copyLedger.makeOfflineCopy(library: library, pin: pin, to: url)
        }
        return try await library.makeOfflineCopy(pin: pin, to: url)
    }

    var busy: Bool {operation != .idle}
    // A retained pin is still reusable after removing the last instance.
    // Never enumerate the working directory: it can contain uncommitted copies.
    func hasProjectCopy(_ item: BuildingOpenAsset) -> Bool {
        item.isModel && hasProjectEdition(BuildingOpenModel(item))
    }
    func hasProjectEdition(_ item: BuildingOpenModel) -> Bool {
        projectPins().contains { $0.assetID == item.assetID && $0.version == item.version }
    }
    func isAvailable(_ item: BuildingOpenModel) -> Bool {
        hasProjectEdition(item) || rows.contains {
            $0.assetID == item.assetID && $0.version == item.version && $0.admission == .ready
        }
    }
    var projectModels: [BuildingOpenModel] {
        let pins = projectPins()
        return BuildingOpenAsset.allCases.flatMap { $0.editions }.filter { item in
            pins.contains { $0.assetID == item.assetID && $0.version == item.version }
        }
    }
    var visibleProjectModels: [BuildingOpenModel] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return projectModels.filter { item in
            item.asset.matches(query) || [item.assetID, item.version, item.asset.category]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }
    var visibleRows: [FurnitureAssetSummary] {
        let q=search.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = projectModels
        let savedCollection = Set(collectionInventory.projectEntries(
            in: BuildingFurnitureCollection.bundled?.items ?? [], search: "").map {
                BuildingFurnitureKey(assetID: $0.item.assetID, version: $0.item.version)
            })
        return rows.filter { row in
            guard !savedCollection.contains(BuildingFurnitureKey(row)), !saved.contains(where: { $0.assetID == row.assetID && $0.version == row.version }) else { return false }
            if q.isEmpty { return true }
            if [row.name, row.assetID, row.category ?? ""].contains(where: { $0.localizedCaseInsensitiveContains(q) }) {
                return true
            }
            if row.assetID.hasPrefix("floe.sh3d."), let item = BuildingFurnitureCollection.bundled?.items.first(where: {
                $0.assetID == row.assetID && $0.version == row.version
            }) {
                return [item.zh, item.en, item.collection].contains { $0.localizedCaseInsensitiveContains(q) }
            }
            return BuildingOpenModel.installed(row)?.asset.matches(q) == true
        }
    }
    private func launch(_ next: Operation, work: @escaping @MainActor () async throws -> Void) {
        guard !closed,!busy else{return}
        let id=UUID();operationID=id;operation=next;errorDetails=nil;completedPlacementID=nil
        projectCopyUnavailable = false
        roomConflict = nil
        planDownloadFailure = nil
        task=Task { @MainActor in
            defer {if operationID==id{operation = .idle;operationID=nil;task=nil}}
            do {try await work()}
            catch {
                guard !closed,operationID==id,!Task.isCancelled else{return}
                roomConflict = error as? BuildingRoomClearance.Conflict
                if case BuildingFurnitureInputError.wrongOfflinePin = error { projectCopyUnavailable = true }
                errorDetails=error.localizedDescription
            }
        }
    }
    private func requireActive() throws {try Task.checkCancellation();if closed{throw CancellationError()}}
    func reload() {
        launch(.loading){
            let rows=try await self.library.list();try self.requireActive();self.rows=rows
        }
    }
    // Only a successful undo of the owning placement can retire this choice.
    // A library selection can have exactly the same ID, version and geometry.
    func clearRetiredProjectSelection(_ pin: FurnitureAssetPin) {
        guard selectedProjectPin == pin, !projectPins().contains(pin) else { return }
        selection = nil
        selectedBundle = nil
        projectCopyUnavailable = false
    }

    func isSelectedProjectCopy(_ pin: FurnitureAssetPin) -> Bool {
        selectedProjectPin == pin && selectedBundle?.manifestSHA256 == pin.manifestSHA256
    }

    func selectCollectionItem(_ item: BuildingFurnitureCollection.Item, expected: FurnitureAssetPin? = nil) {
        guard BuildingFurnitureCollection.bundled != nil else { return }
        let requested = projectPins().filter { $0.assetID == item.assetID && $0.version == item.version }
        let target = capturePlacement?()
        launch(.loading) {
            try self.requireActive()
            try target?()
            let pins = self.projectPins().filter { $0.assetID == item.assetID && $0.version == item.version }
            guard pins.count <= 1, pins == requested, expected == nil || pins.first == expected else {
                throw BuildingFurnitureInputError.wrongOfflinePin
            }
            let bundle: FurnitureAssetBundle
            if let pin = pins.first {
                guard pin.manifestSHA256.utf8.count == 64,
                      pin.manifestSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else { throw BuildingFurnitureInputError.wrongOfflinePin }
                bundle = try await self.verifiedCopy(pin).bundle
            } else {
                bundle = try await item.open(in: self.library)
                try self.requireActive()
                let updated = try await self.library.list()
                try self.requireActive()
                self.rows = updated
            }
            try self.requireActive()
            try target?()
            try item.validate(bundle)
            guard self.projectPins().filter({ $0.assetID == item.assetID && $0.version == item.version }) == pins
            else { throw BuildingFurnitureInputError.wrongOfflinePin }
            self.selectModel(bundle)
            self.ceilingEligible = item.mountsOnCeiling
            self.selectedProjectPin = pins.first
        }
    }

    func select(_ row: FurnitureAssetSummary) {
        if row.assetID.hasPrefix("floe.sh3d."), let item = BuildingFurnitureCollection.bundled?.items.first(where: {
            $0.assetID == row.assetID && $0.version == row.version
        }) {
            selectCollectionItem(item)
            return
        }
        if let saved = projectModels.first(where: { $0.assetID == row.assetID && $0.version == row.version }) {
            selectProjectEdition(saved)
            return
        }
        launch(.loading){
            let bundle=try await self.library.open(assetID:row.assetID,version:row.version)
            try self.requireActive()
            if let edition = BuildingOpenModel.installed(row) {
                try edition.validate(bundle)
            }
            // Redo may have restored the project row while the library opened.
            guard !self.projectModels.contains(where: { $0.assetID == row.assetID && $0.version == row.version }) else { return }
            self.selection = .init(row);self.selectedBundle=bundle
            self.sourceUnit=bundle.manifest.sourceBoundsUnit
            self.useCatalogDimensions=bundle.manifest.declaredDimensions != nil
            self.allowNonUniformScaling=false
        }
    }
    var openAssets: BuildingOpenAssetStore = .shared
    private(set) var surfaceTiles: [String: Data] = [:]
    func restoreTiles() async {
        for item in BuildingOpenAsset.allCases where !item.isModel && surfaceTiles[item.assetID] == nil {
            guard let data = try? await openAssets.load(item, offline: true, project: resourcesDirectory),
                  !Task.isCancelled, !closed else { continue }
            surfaceTiles[item.assetID] = data
        }
    }

    private(set) var surfaceProgress = 0.0
    func applySurface(_ item: BuildingOpenAsset, apply: @escaping @MainActor () async throws -> Void) {
        guard !item.isModel else { return }
        launch(.importing) {
            self.surfaceProgress = 0
            defer { self.surfaceProgress = 0 }
            let data = try await self.openAssets.load(item, project: self.resourcesDirectory) {
                [weak observer = self] value in observer?.surfaceProgress = value
            }
            try self.requireActive()
            try await apply()
            self.surfaceTiles[item.assetID] = data
        }
    }

    private func projectPin(for item: BuildingOpenModel) throws -> FurnitureAssetPin {
        let matches = projectPins().filter { $0.assetID == item.assetID && $0.version == item.version }
        guard item.asset.isModel, matches.count == 1, let pin = matches.first,
              pin.manifestSHA256.utf8.count == 64,
              pin.manifestSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw BuildingFurnitureInputError.wrongOfflinePin
        }
        return pin
    }

    private func requireCurrentCopy(_ saved: FurnitureAssetPin, bundle: FurnitureAssetBundle) throws {
        if saved.assetID.hasPrefix("floe.sh3d."), let item = BuildingFurnitureCollection.bundled?.items.first(where: {
            $0.assetID == saved.assetID && $0.version == saved.version
        }) {
            guard projectPins().filter({ $0.assetID == item.assetID && $0.version == item.version }) == [saved],
                  saved.manifestSHA256 == bundle.manifestSHA256 else { throw BuildingFurnitureInputError.wrongOfflinePin }
            try item.validate(bundle)
            return
        }
        guard let item = projectModels.first(where: { $0.assetID == saved.assetID && $0.version == saved.version }),
              try projectPin(for: item) == saved, bundle.manifestSHA256 == saved.manifestSHA256 else {
            throw BuildingFurnitureInputError.wrongOfflinePin
        }
        try item.validate(bundle)
    }

    /// Check the project record and its exact directory. Reading the thumbnail
    /// must not repeatedly hash the full OBJ and textures while scrolling.
    private nonisolated static func openProjectCopy(_ pin: FurnitureAssetPin, in root: URL) throws -> FurnitureAssetOfflineCopy {
        try Task.checkCancellation()
        guard pin.manifestSHA256.utf8.count == 64,
              pin.manifestSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw BuildingFurnitureInputError.wrongOfflinePin }
        let parent = root.deletingLastPathComponent().resolvingSymlinksInPath()
        let expected = parent.appendingPathComponent(root.lastPathComponent, isDirectory: true)
            .appendingPathComponent(pin.manifestSHA256, isDirectory: true)
        guard expected.resolvingSymlinksInPath().path == expected.path else {
            throw BuildingFurnitureInputError.wrongOfflinePin
        }
        let copy = try FurnitureAssetOfflineCopy(rootURL: expected)
        guard copy.rootURL.path == expected.path, copy.pin == pin else {
            throw BuildingFurnitureInputError.wrongOfflinePin
        }
        return copy
    }

    // Compare just this card's storage identity. Changing the number of
    // placements never changes the bytes of a pinned thumbnail.
    private func matchesPreview(_ item: BuildingFurnitureCollection.Item,
                                _ location: BuildingCollectionInventory.Location) -> Bool {
        let pins = projectPins().filter { $0.assetID == item.assetID && $0.version == item.version }
        if case .project(let pin, _) = location { return pins == [pin] }
        guard pins.isEmpty, location != .conflict else { return false }
        let ready = rows.contains {
            $0.assetID == item.assetID && $0.version == item.version && $0.admission == .ready
        }
        return location == (ready ? .library : .remote)
    }

    func collectionPreview(_ item: BuildingFurnitureCollection.Item,
                           location: BuildingCollectionInventory.Location) async throws -> Data {
        let bad = BuildingFurnitureInputError.wrongOfflinePin
        try requireActive()
        guard matchesPreview(item, location) else { throw bad }
        let root = resourcesDirectory, library = self.library
        let job = Task.detached(priority: .utility) { () async throws -> Data in
            try Task.checkCancellation()
            let bundle: FurnitureAssetBundle
            switch location {
            case .project(let pin, _):
                bundle = try Self.openProjectCopy(pin, in: root).bundle
            case .library:
                bundle = try await library.open(assetID: item.assetID, version: item.version, verifyFiles: false)
            case .remote:
                return try await BuildingAssetTransport.shared.preview(item)
            case .conflict:
                throw BuildingFurnitureInputError.wrongOfflinePin
            }
            try Task.checkCancellation()
            try item.validate(bundle)
            guard let bytes = try bundle.verifiedThumbnail(maximumBytes: item.icon.size),
                  item.icon.accepts(bytes) else { throw BuildingFurnitureInputError.wrongOfflinePin }
            return bytes
        }
        let data = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try requireActive()
        guard matchesPreview(item, location) else { throw bad }
        return data
    }

    private func verifiedCopy(_ pin: FurnitureAssetPin) async throws -> FurnitureAssetOfflineCopy {
        let root = resourcesDirectory
        let verify = Task.detached {
            let copy = try Self.openProjectCopy(pin, in: root)
            guard try copy.bundle.pin() == pin else { throw BuildingFurnitureInputError.wrongOfflinePin }
            try Task.checkCancellation()
            return copy
        }
        do {
            return try await withTaskCancellationHandler { try await verify.value } onCancel: { verify.cancel() }
        } catch {
            try Task.checkCancellation()
            throw BuildingFurnitureInputError.wrongOfflinePin
        }
    }

    func selectProjectModel(_ item: BuildingOpenAsset) {
        selectProjectEdition(BuildingOpenModel(item))
    }

    func selectProjectEdition(_ item: BuildingOpenModel) {
        let target = capturePlacement?()
        launch(.loading) {
            try self.requireActive()
            try target?()
            let pin = try self.projectPin(for: item)
            let copy = try await self.verifiedCopy(pin)
            try self.requireActive()
            try target?()
            guard try self.projectPin(for: item) == pin else {
                throw BuildingFurnitureInputError.wrongOfflinePin
            }
            try item.validate(copy.bundle)
            self.selectModel(copy.bundle)
            self.selectedProjectPin = pin
        }
    }

    private func selectModel(_ bundle: FurnitureAssetBundle) {
        selection = .init(.init(manifest: bundle.manifest))
        selectedBundle = bundle
        sourceUnit = bundle.manifest.sourceBoundsUnit
        useCatalogDimensions = false
        allowNonUniformScaling = false
    }

    func importOpenModel(_ item: BuildingOpenAsset, chinese: Bool) {
        guard item.isModel else { return }
        if hasProjectCopy(item) {
            selectProjectModel(item)
            return
        }
        launch(.importing) {
            try self.requireActive()
            guard !self.hasProjectCopy(item) else { return }
            let bundle = try await self.openAssets.importModel(item, into: self.library, chinese: chinese)
            try self.requireActive()
            let updated = try await self.library.list()
            try self.requireActive()
            self.rows = updated
            guard !self.hasProjectCopy(item) else { return }
            self.selectModel(bundle)
        }
    }

    func importStarter() {
        launch(.importing){
            let source=try BuildingStarterFurniture.armchair()
            let version=try await source.importInto(self.library)
            try self.requireActive()
            let rows=try await self.library.list()
            let bundle=try await self.library.open(assetID:version.manifest.assetID,version:version.manifest.version)
            try self.requireActive()
            self.rows=rows
            self.selection = .init(.init(manifest:version.manifest))
            self.selectedBundle=bundle
            self.sourceUnit=nil;self.useCatalogDimensions=true;self.allowNonUniformScaling=true
        }
    }
    /// The folder was explicitly chosen by the user. The caller chooses an
    /// exact OBJ when several exist; this never picks a guessed first file.
    func importOBJ(folder: URL, relativePath: String, name: String,
                   unit: FurnitureLengthUnit?,orientation: FurnitureSourceOrientation,
                   declaredDimensions: FurnitureDeclaredDimensions? = nil) {
        guard !closed,!busy else{return}
        // Acquire before returning to the sheet: its own grant may be released
        // immediately after this call, before the Task starts executing.
        let access=folder.startAccessingSecurityScopedResource()
        launch(.importing){
            defer {if access{folder.stopAccessingSecurityScopedResource()}}
            let version=try await self.library.importOBJ(sourceRootURL:folder,relativePath:relativePath,
                assetID:"user."+UUID().uuidString.lowercased(),version:"1",name:name,category:nil,
                provenance:.userProvided(source:"User-selected OBJ package"),
                declaredDimensions:declaredDimensions,sourceBoundsUnit:unit,sourceOrientation:orientation)
            try self.requireActive()
            let rows=try await self.library.list()
            let bundle=try await self.library.open(assetID:version.manifest.assetID,version:version.manifest.version)
            try self.requireActive()
            self.rows=rows
            self.selection = .init(.init(manifest:version.manifest))
            self.selectedBundle=bundle
            self.sourceUnit=unit;self.useCatalogDimensions=declaredDimensions != nil;self.allowNonUniformScaling=false
        }
    }
    // The project issues this fence when the user taps Place, before the first await.
    var capturePlacement: (@MainActor () -> (@MainActor () throws -> Void))?

    // A draft owns its own destination. No write to the inspector's current
    // asset, room or coordinate fields, even on a failed import.
    private var planRequest: (id: UUID, room: UUID?, originalRoom: UUID?, source: FurniturePlacementInput?)?
    func copySource(for input: FurniturePlacementInput) throws -> FurniturePlacementInput? {
        guard let request = planRequest, let source = request.source else { return nil }
        guard acceptsPlacement(input), source.instanceID != input.instanceID,
              source.roomID == input.roomID, source.pose.floorElevationMM == input.pose.floorElevationMM,
              source.assetID == input.assetID, source.assetVersion == input.assetVersion,
              source.sourceSHA256 == input.sourceSHA256 else { throw BuildingEditorProjectError.staleBuilding }
        return source
    }
    private(set) var planProgress: Double?
    private(set) var planDownloadFailure: (id: UUID, code: URLError.Code)?
    func acceptsPlacement(_ input: FurniturePlacementInput) -> Bool {
        guard let request = planRequest else { return roomID == input.roomID }
        return request.id == input.instanceID && request.room == input.roomID && request.originalRoom == roomID
    }
    func cancelPlan(_ id: UUID) {
        guard planRequest?.id == id else { return }
        task?.cancel()
    }
    func confirmPlan(_ item: BuildingPlanItem, id: UUID, pose: FurniturePose, room: UUID?,
                     chinese: Bool, validate: @escaping @MainActor () throws -> Void) {
        guard !closed, !busy, planRequest == nil else { return }
        let validateTarget = capturePlacement?()
        let source: FurniturePlacementInput?
        if case .duplicate(let value, _) = item { source = value } else { source = nil }
        planRequest = (id, room, roomID, source)
        launch(.placing) {
            defer { self.planRequest = nil; self.planProgress = nil }
            try self.requireActive()
            try validateTarget?()
            try validate()
            let key = item.key
            let matching = self.projectPins().filter { $0.assetID == key.assetID && $0.version == key.version }
            guard matching.count <= 1 else { throw BuildingFurnitureInputError.wrongOfflinePin }
            let offline: FurnitureAssetOfflineCopy
            if let pin = matching.first {
                guard pin.manifestSHA256.utf8.count == 64,
                      pin.manifestSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else { throw BuildingFurnitureInputError.wrongOfflinePin }
                offline = try await self.verifiedCopy(pin)
            } else {
                let bundle: FurnitureAssetBundle
                switch item {
                case .duplicate: throw BuildingFurnitureInputError.wrongOfflinePin
                case .basic(let basic): bundle = try await basic.open(in: self.library)
                case .fixture(let model): bundle = try await model.open(in: self.library)
                case .collection(let model):
                    self.planProgress = 0
                    do {
                        bundle = try await model.open(in: self.library) { [weak observer = self] value in
                            guard let observer, observer.planRequest?.id == id, !observer.closed else { return }
                            observer.planProgress = value
                        }
                    } catch let error as URLError {
                        if !Task.isCancelled, !self.closed, self.planRequest?.id == id, error.code != .cancelled {
                            self.planDownloadFailure = (id, error.code)
                        }
                        throw error
                    }
                case .openModel(let edition) where edition.legacy:
                    // A retired edition may only be read from the project above
                    // or from this exact local library version.
                    bundle = try await self.library.open(assetID: edition.assetID, version: edition.version)
                case .openModel(let edition):
                    self.planProgress = 0
                    do {
                        bundle = try await self.openAssets.importModel(edition.asset, into: self.library, chinese: chinese) {
                            [weak observer = self] value in
                            guard let observer, observer.planRequest?.id == id, !observer.closed else { return }
                            observer.planProgress = value
                        }
                    } catch let error as URLError {
                        if !Task.isCancelled, !self.closed, self.planRequest?.id == id, error.code != .cancelled {
                            self.planDownloadFailure = (id, error.code)
                        }
                        throw error
                    }
                }
                try self.requireActive()
                try validateTarget?()
                try validate()
                try item.validate(bundle)
                let pin = try bundle.pin()
                let dest = self.resourcesDirectory.appendingPathComponent(pin.manifestSHA256, isDirectory: true)
                if FileManager.default.fileExists(atPath: dest.path) {
                    offline = try await self.verifiedCopy(pin)
                } else {
                    offline = try await self.createProjectCopy(pin, at: dest)
                }
            }
            try self.requireActive()
            try item.validate(offline.bundle)
            guard self.projectPins().filter({ $0.assetID == key.assetID && $0.version == key.version }) == matching
            else { throw BuildingFurnitureInputError.wrongOfflinePin }
            let input = try offline.placementInput(instanceID: id, roomID: room, pose: pose, sizing: item.sizing)
            let size = try FurniturePlacementPlanner.make(input).dimensionsMM
            let preview = item.dimensions
            guard abs(size.widthMM - preview.x) <= 0.1, abs(size.depthMM - preview.y) <= 0.1,
                  abs(size.heightMM - preview.z) <= 0.1, self.acceptsPlacement(input) else {
                throw BuildingFurnitureInputError.wrongOfflinePin
            }
            let url = try offline.mainFileURL()
            try validateTarget?()
            try validate()
            try self.requireActive()
            try await self.placeNative(url, input, offline.pin)
            if !self.closed { self.completedPlacementID = id }
        }
    }

    // Selecting an entry never opens an asset or replaces an imported selection.
    func placeBuiltIn(_ choice: BuildingBuiltInChoice, id: UUID, chinese: Bool) {
        guard !closed, !busy else { return }
        do {
            let position = try pose()
            confirmPlan(choice.item, id: id, pose: position, room: roomID, chinese: chinese, validate: {})
        } catch {
            completedPlacementID = nil
            errorDetails = error.localizedDescription
        }
    }

    func place() {
        let validateTarget = capturePlacement?()
        launch(.placing){
            try self.requireActive()
            try validateTarget?()
            guard let bundle=self.selectedBundle else{throw BuildingFurnitureInputError.selectionRequired}
            let pose=try self.panelPose()
            let sizing=try self.sizing(bundle.manifest)
            let room=self.roomID,id=UUID()
            let saved = self.selectedProjectPin
            let pin = try saved ?? bundle.pin()
            if let saved { try self.requireCurrentCopy(saved, bundle: bundle) }
            let destination=self.resourcesDirectory.appendingPathComponent(pin.manifestSHA256,isDirectory:true)
            let offline: FurnitureAssetOfflineCopy
            if saved != nil || FileManager.default.fileExists(atPath: destination.path) {
                offline = try await self.verifiedCopy(pin)
            } else {
                offline = try await self.createProjectCopy(pin, at: destination)
            }
            try self.requireActive()
            if let saved { try self.requireCurrentCopy(saved, bundle: offline.bundle) }
            let input=try offline.placementInput(instanceID:id,roomID:room,pose:pose,sizing:sizing)
            let url=try offline.mainFileURL()
            try validateTarget?()
            try await self.placeNative(url,input,pin)
            // After the synchronous acceptance point cancellation is too late.
            // Do not report an already committed placement as missing.
            if !self.closed { self.completedPlacementID = id }
        }
    }
    private func number(_ value: String, field: String) throws -> Double {
        guard let n=Double(value.trimmingCharacters(in:.whitespacesAndNewlines)),n.isFinite,abs(n)<=1e9 else {
            throw BuildingFurnitureInputError.incompleteNumber(field)
        }
        return n
    }
    private func pose() throws -> FurniturePose {
        .init(planXMM:try number(xText,field:"x"),planYMM:try number(yText,field:"y"),
              floorElevationMM:floorElevationMM,elevationAboveFloorMM:try number(elevationText,field:"elevation"),
              yawDegrees:try number(yawText,field:"yaw"),anchor:anchor)
    }
    private func sizing(_ manifest: FurnitureAssetManifest) throws -> FurnitureSizing {
        if fitWidth {
            guard let dimensions = proposedSize else { throw BuildingFurnitureInputError.sizingRequired }
            return .catalogDimensions(dimensions, allowNonUniformScaling: false)
        }
        if useCatalogDimensions,let dimensions=manifest.declaredDimensions {
            return .catalogDimensions(dimensions.millimetres,allowNonUniformScaling:allowNonUniformScaling)
        }
        guard let sourceUnit else{throw BuildingFurnitureInputError.sizingRequired}
        return .sourceUnits(millimetresPerUnit:sourceUnit.millimetresPerUnit)
    }
    func cancel() {task?.cancel()}
    func waitForIdle() async {let owned=task;await owned?.value}
    func stop() async {
        closed=true;task?.cancel()
        let owned=task
        await owned?.value
        operation = .idle;operationID=nil;task=nil
    }
}
#endif
