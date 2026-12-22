// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CryptoKit
import Darwin
import Observation
import simd
import FloePrintCore
import enum FloeManufacturingCore.ManufacturingMeshImport
import enum FloeManufacturingCore.ManufacturingError

struct PrintPlateDocument: Codable, Sendable, Identifiable {
    var id = UUID()
    var name: String
    var resultAsset: String?
    var resultFingerprint: String?
    var resultLayerCount: Int?
    /// Quantities and timing measured from the verified slice bytes.
    var resultFilamentMM: Double? = nil
    var resultMotionSeconds: Double? = nil
    var resultHasUnknownFeed: Bool? = nil
    var resultEstimatedSeconds: Double? = nil
    var resultSlicedAt: Date? = nil
    /// Optional per-plate settings override; nil follows the project settings.
    var settings: PrintSettingsFile? = nil

    mutating func clearResult() {
        resultAsset = nil; resultFingerprint = nil; resultLayerCount = nil
        resultFilamentMM = nil; resultMotionSeconds = nil; resultHasUnknownFeed = nil
        resultEstimatedSeconds = nil; resultSlicedAt = nil
    }

    mutating func recordResult(asset: String, fingerprint: String, metrics: PrintSliceMetrics, slicedAt: Date = Date()) {
        resultAsset = asset; resultFingerprint = fingerprint; resultLayerCount = metrics.layerCount
        resultFilamentMM = metrics.filamentMM; resultMotionSeconds = metrics.motionSeconds
        resultHasUnknownFeed = metrics.hasUnknownFeed; resultEstimatedSeconds = metrics.estimatedSeconds
        resultSlicedAt = slicedAt
    }
}
struct PrintObjectDocument: Codable, Sendable, Identifiable {
    var id = UUID()
    var plateID: UUID
    var name: String
    var meshAsset: String
    var toolID = 0
    /// Never infer a CAD link from a filename. An imported file can be byte-identical.
    var cadPlacement: CADPrintPlacement?
}

/// A CAD snapshot includes the whole part/assembly. Each duplicate of that
/// snapshot follows the same source but has its own orientation and scale.
/// Translation, including automatic layout, is read from the actual bed mesh.
nonisolated struct CADPrintPlacement: Codable, Sendable {
    var sourceGeometrySHA256: String
    var rotation = SIMD4<Double>(0, 0, 0, 1)
    var scale = 1.0
    var repair = false

    mutating func record(_ edit: PrintProjectEdit) throws {
        if let degrees = edit.degrees {
            var axis = SIMD3<Double>.zero
            axis[edit.axis ?? 2] = 1 // already validated by transform
            rotation = (simd_quatd(angle: degrees * .pi / 180, axis: axis) * simd_quatd(vector: rotation)).normalized.vector
        }
        scale *= edit.scale ?? 1
        try validate()
    }

    func validate() throws {
        guard scale.isFinite, scale > 0, abs(simd_length(rotation) - 1) < 1e-6 else {
            throw CADPrintAttachmentError.unmatched
        }
    }

    func placing(_ newMesh: PrintMesh, like previous: PrintMesh) throws -> PrintMesh {
        try validate()
        let old = PrintProjectSession.bounds(previous)
        var positions = newMesh.positions
        let orientation = simd_quatd(vector: rotation)
        var low = SIMD3<Double>(repeating: .infinity), high = -low
        for i in stride(from: 0, to: positions.count, by: 3) {
            if i % 12_288 == 0 { try Task.checkCancellation() }
            let point = SIMD3(Double(positions[i]), Double(positions[i+1]), Double(positions[i+2]))
            let placed = orientation.act(point) * scale
            low = simd_min(low, placed)
            high = simd_max(high, placed)
            for axis in 0..<3 { positions[i + axis] = Float(placed[axis]) }
        }
        // Keep the XY footprint centre and the actual distance from the bed
        // even when the new geometry has a different size or triangle count.
        let offset = SIMD3((old.low[0] + old.high[0] - low.x - high.x) * 0.5,
                           (old.low[1] + old.high[1] - low.y - high.y) * 0.5, old.low[2] - low.z)
        for i in stride(from: 0, to: positions.count, by: 3) {
            if i % 12_288 == 0 { try Task.checkCancellation() }
            for axis in 0..<3 { positions[i + axis] += Float(offset[axis]) }
        }
        let result = try PrintMesh(positions: positions)
        return repair ? try PrintMeshCheck.removingRedundantFaces(from: result) : result
    }
}
struct PrintProjectDocument: Codable, Sendable {
    var projectID: UUID
    var plateID = UUID()
    var revision: UInt64 = 0
    var preset: PrintPreset = .genericMarlinPLA
    var layerHeight = 0.2
    var meshAsset: String?
    var resultAsset: String?
    var resultFingerprint: String?
    var resultLayerCount: Int?
    var meshName: String?
    var sourceSnapshot: PrintSourceSnapshot?
    /// Absent on independent print files, including 423 CAD exports.
    var cadAttached: Bool?
    var processSettings: [String: Double]?
    var machine: PrintMachineConfiguration?
    var plates: [PrintPlateDocument]?
    var objects: [PrintObjectDocument]?
    /// User-saved reusable templates, persisted with the project (max 16).
    var presetTemplates: [PrintPresetTemplate]? = nil

    mutating func clearTopLevelResult() {
        resultAsset = nil; resultFingerprint = nil; resultLayerCount = nil
    }
}

nonisolated enum PrintMeshEdit: Sendable {
    case translate(Double, Double, Double)
    case rotate(axis: Int, degrees: Double)
    case scale(Double)
    case center, dropToBed
}
/// Shared manual/AI transaction. A batch is committed once against the exact revision.
struct PrintProjectEdit: Codable, Sendable {
    enum Action: String, Codable, Sendable {
        case addPlate, selectPlate, removePlate, addCube, duplicateObject, removeObject, moveObject, transform, arrange, renameObject, settings, assignTool
        case arrangeAll, applyTemplate, clearPlateSettings, saveTemplate, deleteTemplate
    }
    var action: Action
    var objectID: UUID?
    var plateID: UUID?
    var name: String?
    var sizeMM: Double?
    var x: Double?, y: Double?, z: Double?
    var axis: Int?, degrees: Double?, scale: Double?
    var preset: PrintPreset?
    var layerHeight: Double?
    var processSettings: [String: Double]?
    var machine: PrintMachineConfiguration?
    var toolID: Int?
    /// Cross-plate packing: permit creating plates up to the 32-plate ceiling.
    var allowNewPlates: Bool?
    /// Batch template target; nil or empty applies to project settings.
    var plateIDs: [UUID]?
    var template: PrintPresetTemplate?
    var templateID: UUID?
    /// When applying a template to specific plates, keep each plate's own
    /// machine/bed override and apply only process and layer-height settings.
    var keepPlateMachine: Bool? = nil
}

/// One actionable failure bound to the plate and (when identifiable) objects.
nonisolated struct PrintLocatedFailure: Identifiable, Sendable, Equatable {
    let id = UUID()
    let plateID: UUID
    let objectIDs: [UUID]
    let message: String
    let revision: UInt64
}

/// Lightweight sidebar/review summary refreshed after committed edits and slices.
nonisolated struct PrintPlateSummary: Sendable, Equatable {
    let plateID: UUID
    let objectCount: Int
    let errorCount: Int
    let warningCount: Int
    let resultIsCurrent: Bool
    let layerCount: Int?
    let estimatedSeconds: Double?
    let filamentMM: Double?
}

/// Selection-scoped slicing plan for the multi-plate review: exactly which
/// populated plates a selection slice will process, which of them still need
/// slicing, and how many selected ids cannot be queued.
nonisolated struct PrintSliceSelection: Sendable {
    /// Populated plates a selection-scoped slice will process, in document order.
    let populated: [PrintPlateDocument]
    /// Subset of `populated` whose stored slice is missing, stale or damaged.
    let outdated: [PrintPlateDocument]
    /// Selected ids skipped because their plate is empty or no longer exists.
    let skipped: Int
}

struct PrintObjectCheck: Identifiable, Sendable {
    let id: UUID
    let name: String
    let geometry: PrintMeshCheck
    let tool: Int
}

/// Immutable assets and a locked manifest CAS preserve prior bytes on a failed edit.
actor PrintProjectDisk {
    let root: URL
    init(root: URL) { self.root = root }
    private var manifest: URL { root.appendingPathComponent("print.json") }
    private func exists(_ url: URL, directory: Bool = false) throws -> Bool {
        var info = stat()
        if Darwin.lstat(url.path, &info) != 0 {
            guard errno == ENOENT else { throw PersonalContentError.storageUnavailable }
            return false
        }
        guard (info.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG) else { throw PersonalContentError.invalidProject }
        return true
    }
    func hasManifest() throws -> Bool {
        guard root.isFileURL else { throw PersonalContentError.invalidProject }
        return try exists(root, directory: true) && exists(manifest)
    }
    func geometryDigest(_ mesh: PrintMesh) -> String { mesh.sha256 }
    private func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func locked<T>(_ operation: () throws -> T) throws -> T {
        if try !exists(root, directory: true) {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let fd = Darwin.open(root.appendingPathComponent(".print.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw PersonalContentError.storageUnavailable }
        defer { Darwin.close(fd) }
        while flock(fd, LOCK_EX) != 0 { if errno != EINTR { throw PersonalContentError.storageUnavailable } }
        defer { _ = flock(fd, LOCK_UN) }
        return try operation()
    }
    private func persist(_ document: PrintProjectDocument) throws {
        let data = try JSONEncoder().encode(document)
        guard data.count < 512 * 1_024 else { throw PrintError.sizeLimit }
        try data.write(to: manifest, options: .atomic)
    }
    func create(_ document: PrintProjectDocument) throws {
        try locked {
            guard try !exists(manifest) else { throw PersonalContentError.changedDocument }
            try persist(document)
        }
    }
    func load() throws -> PrintProjectDocument {
        guard try hasManifest() else { throw PersonalContentError.invalidProject }
        let bytes = try Data(contentsOf: manifest)
        guard bytes.count < 512 * 1_024 else { throw PersonalContentError.invalidProject }
        let document = try JSONDecoder().decode(PrintProjectDocument.self, from: bytes)
        let assets = [document.meshAsset, document.resultAsset, document.sourceSnapshot?.geometryAsset,
                      document.sourceSnapshot?.initialPlacement?.geometryAsset].compactMap { $0 }
            + (document.objects ?? []).map(\.meshAsset) + (document.plates ?? []).compactMap(\.resultAsset)
        for name in assets { try validateAssetName(name) }
        try document.machine?.validate()
        try document.sourceSnapshot?.validate()
        guard (document.plates?.count ?? 1) <= 32, (document.objects?.count ?? 1) <= 200,
              (document.presetTemplates?.count ?? 0) <= 16 else { throw PrintError.sizeLimit }
        if let templates = document.presetTemplates {
            guard Set(templates.map(\.id)).count == templates.count else { throw PersonalContentError.invalidProject }
            for template in templates { _ = try template.validated() }
        }
        for plate in document.plates ?? [] { _ = try plate.settings?.validated() }
        return document
    }
    private func validateAssetName(_ name: String) throws {
        guard name == (name as NSString).lastPathComponent, !name.contains("\\"), !name.hasPrefix(".") else { throw PersonalContentError.invalidProject }
    }
    private func store(_ asset: Data, fileExtension: String) throws -> String {
        guard ["mesh", "gcode", "ctb"].contains(fileExtension), asset.count <= 128 * 1_024 * 1_024 else { throw PrintError.sizeLimit }
        let digest = hash(asset), name = digest + "." + fileExtension, url = root.appendingPathComponent(digest + "." + fileExtension)
        if try exists(url) {
            guard hash(try Data(contentsOf: url, options: .mappedIfSafe)) == digest else { throw PrintError.invalidArtifact }
        } else { try asset.write(to: url, options: .atomic) }
        return name
    }
    func storeMesh(_ mesh: PrintMesh) throws -> String {
        try locked { try store(mesh.positions.withUnsafeBytes { Data($0) }, fileExtension: "mesh") }
    }
    func commit(_ proposed: PrintProjectDocument, expectedRevision: UInt64,
                asset: Data? = nil, fileExtension: String = "mesh",
                plateResult: (id: UUID, fingerprint: String, metrics: PrintSliceMetrics)? = nil) throws -> PrintProjectDocument {
        try locked {
            let current = try load()
            guard current.projectID == proposed.projectID, current.revision == expectedRevision,
                  expectedRevision < UInt64.max else { throw PersonalContentError.changedDocument }
            var next = proposed
            if let asset {
                let name = try store(asset, fileExtension: fileExtension)
                if fileExtension == "mesh" { next.meshAsset = name }
                else {
                    let id = plateResult?.id ?? next.plateID
                    if let index = next.plates?.firstIndex(where: { $0.id == id }) {
                        if let plateResult {
                            next.plates?[index].recordResult(asset: name, fingerprint: plateResult.fingerprint, metrics: plateResult.metrics)
                        } else {
                            next.plates?[index].resultAsset = name
                        }
                    } else if plateResult != nil { throw PrintError.staleResult }
                    if next.plateID == id {
                        next.resultAsset = name
                        if let plateResult {
                            next.resultFingerprint = plateResult.fingerprint
                            next.resultLayerCount = plateResult.metrics.layerCount
                        }
                    }
                }
            }
            next.revision = expectedRevision + 1
            try persist(next)
            return next
        }
    }
    func meshAsset(_ name: String) throws -> PrintMesh {
        try validateAssetName(name)
        guard try exists(root.appendingPathComponent(name)) else { throw PrintError.invalidMesh }
        let data = try Data(contentsOf: root.appendingPathComponent(name), options: .mappedIfSafe)
        guard data.count <= 36_000_000, data.count % 4 == 0, name == hash(data) + ".mesh" else { throw PrintError.invalidMesh }
        var positions = [Float](); positions.reserveCapacity(data.count / 4)
        data.withUnsafeBytes { buffer in
            for offset in stride(from: 0, to: data.count, by: 4) {
                positions.append(Float(bitPattern: UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))))
            }
        }
        return try PrintMesh(positions: positions)
    }
    func inspect(_ objects: [PrintObjectDocument]) throws -> [PrintObjectCheck] {
        var checked = [String: PrintMeshCheck]()
        return try objects.map { object in
            try Task.checkCancellation()
            let geometry = try checked[object.meshAsset] ?? PrintMeshCheck.inspect(meshAsset(object.meshAsset))
            checked[object.meshAsset] = geometry
            return PrintObjectCheck(id: object.id, name: object.name, geometry: geometry, tool: object.toolID)
        }
    }
    func repair(_ asset: String) throws -> String {
        let result = try PrintMeshCheck.removingRedundantFaces(from: meshAsset(asset))
        try Task.checkCancellation()
        return try storeMesh(result)
    }
    func arrange(_ assets: [String], on machine: PrintMachineConfiguration) throws -> [String] {
        var meshes = [PrintMesh](), coordinateCount = 0
        var cache: [String: PrintMesh] = [:]
        for name in assets {
            try Task.checkCancellation()
            let mesh = try cache[name] ?? meshAsset(name)
            coordinateCount += mesh.positions.count
            guard coordinateCount <= 9_000_000 else { throw PrintError.sizeLimit }
            meshes.append(mesh)
            cache[name] = mesh
        }
        return try PrintPlateLayout.arrange(meshes, on: machine).map { mesh in
            try Task.checkCancellation()
            return try storeMesh(mesh)
        }
    }
    func installingCAD(_ mesh: PrintMesh, source: PrintSourceSnapshot, into original: PrintProjectDocument) async throws -> PrintProjectDocument {
        var next = original
        var objects = original.objects ?? []
        let linked = objects.indices.filter { objects[$0].cadPlacement != nil }
        let plates = original.plates ?? []
        guard original.cadAttached == true, Set(plates.map(\.id)).count == plates.count,
              plates.contains(where: { $0.id == original.plateID }),
              Set(objects.map(\.id)).count == objects.count,
              linked.isEmpty == (original.sourceSnapshot == nil) else { throw CADPrintAttachmentError.unmatched }
        if linked.isEmpty && objects.count >= 200 { throw PrintError.sizeLimit }
        var perPlate = [UUID: Int]()
        for index in linked {
            let object = objects[index]
            guard let placement = object.cadPlacement, let prior = original.sourceSnapshot, prior.kind == .cad,
                  placement.sourceGeometrySHA256 == prior.geometrySHA256,
                  plates.contains(where: { $0.id == object.plateID }) else { throw CADPrintAttachmentError.unmatched }
            try placement.validate()
            perPlate[object.plateID, default: 0] += mesh.triangleCount
            guard perPlate[object.plateID, default: 0] <= 1_000_000 else { throw PrintError.sizeLimit }
        }
        let prepared = try await PrintInitialPlacement.prepare(mesh, sourceFrame: .cadWorldYUp)
        var metadata = source
        metadata.geometryAsset = try storeMesh(mesh)
        metadata.geometrySHA256 = prepared.placement.sourceGeometrySHA256
        metadata.initialPlacement = prepared.placement
        try metadata.validate()
        let initial = try storeMesh(prepared.mesh)
        guard initial == prepared.placement.geometryAsset else { throw PrintError.invalidArtifact }
        var changedPlates = Set<UUID>()
        if !linked.isEmpty {
            for index in linked {
                try Task.checkCancellation()
                let object = objects[index]
                guard var placement = object.cadPlacement else { throw CADPrintAttachmentError.unmatched }
                let previous = try meshAsset(object.meshAsset)
                let placed = try placement.placing(prepared.mesh, like: previous)
                objects[index].meshAsset = try storeMesh(placed)
                placement.sourceGeometrySHA256 = metadata.geometrySHA256
                objects[index].cadPlacement = placement
                changedPlates.insert(object.plateID)
            }
        } else {
            let tool = (original.machine ?? .generic(for: original.preset)).selectedTool
            objects.append(.init(plateID: original.plateID, name: String(source.sourceName.prefix(160)),
                                 meshAsset: initial, toolID: tool, cadPlacement: .init(sourceGeometrySHA256: metadata.geometrySHA256)))
            changedPlates.insert(original.plateID)
        }
        next.objects = objects
        next.sourceSnapshot = metadata
        next.meshAsset = objects.first(where: { $0.plateID == next.plateID })?.meshAsset
        next.meshName = objects.first(where: { $0.plateID == next.plateID })?.name
        // Validate every affected plate before committing. Do not modify any
        // unaffected result or silently scale a large part to fit a bed.
        for index in (next.plates ?? []).indices {
            guard let plate = next.plates?[index], changedPlates.contains(plate.id) else { continue }
            var check = next
            check.plateID = plate.id
            _ = try self.mesh(check)
            next.plates?[index].clearResult()
        }
        if changedPlates.contains(next.plateID) {
            next.clearTopLevelResult()
        }
        return next
    }

    /// Cross-plate packing stores only translated meshes and reuses existing
    /// plates (preferring a matching tool) before appending new plates.
    /// When a plate has its own machine/bed override, packing and final bounds
    /// checks honour that plate's machine rather than the selected plate's bed.
    func arrangeAcrossPlates(objects: [PrintObjectDocument], plates: [PrintPlateDocument],
                             machine: PrintMachineConfiguration, allowNewPlates: Bool,
                             plateMachines: [UUID: PrintMachineConfiguration] = [:])
    throws -> (objects: [PrintObjectDocument], plates: [PrintPlateDocument], changed: Set<UUID>) {
        guard !objects.isEmpty else { throw PrintError.invalidMesh }
        var cache: [String: PrintMesh] = [:]
        var coordinateCount = 0
        var inputs: [PrintLayoutObject] = []
        inputs.reserveCapacity(objects.count)
        for object in objects {
            try Task.checkCancellation()
            let mesh: PrintMesh
            if let cached = cache[object.meshAsset] { mesh = cached }
            else {
                mesh = try meshAsset(object.meshAsset)
                coordinateCount += mesh.positions.count
                guard coordinateCount <= 9_000_000 else { throw PrintError.sizeLimit }
                cache[object.meshAsset] = mesh
            }
            inputs.append(.init(id: object.id, name: object.name, toolID: object.toolID, mesh: mesh))
        }
        let hasBedOverrides = plates.contains { plate in
            guard let custom = plateMachines[plate.id] else { return false }
            return custom != machine
        }
        if hasBedOverrides {
            return try arrangeWithPlateMachines(objects: objects, inputs: inputs, plates: plates,
                                                projectMachine: machine, allowNewPlates: allowNewPlates,
                                                plateMachines: plateMachines)
        }
        let origins = Dictionary(grouping: objects, by: \.plateID).mapValues { Set($0.map(\.id)) }
        let plan = try PrintCrossPlateLayout.plan(objects: inputs, on: machine,
                                                  existingPlates: plates.count, allowNewPlates: allowNewPlates)
        var nextObjects = objects
        var nextPlates = plates
        var usedPlateIDs = Set<UUID>()
        var reserved: [Int: UUID] = [:]
        // Reserve original destinations for every tool before filling spare
        // plates. An overflow bin must not steal a later tool's plate preset.
        for (index, assignment) in plan.plates.enumerated() {
            if let plate = plates.first(where: {
                !usedPlateIDs.contains($0.id) && origins[$0.id]?.isDisjoint(with: assignment.objectIDs) == false
            }) {
                reserved[index] = plate.id
                usedPlateIDs.insert(plate.id)
            }
        }
        var changed = Set<UUID>()
        for (index, assignment) in plan.plates.enumerated() {
            let target = reserved[index] ?? plates.first { !usedPlateIDs.contains($0.id) }?.id
            let plateID: UUID
            if let target {
                plateID = target
            } else {
                let created = PrintPlateDocument(name: IDELanguageRunText.t("盘", "Plate") + " \(nextPlates.count + 1)")
                nextPlates.append(created)
                plateID = created.id
            }
            usedPlateIDs.insert(plateID)
            for objectID in assignment.objectIDs {
                guard let index = nextObjects.firstIndex(where: { $0.id == objectID }),
                      let mesh = plan.meshes[objectID] else { throw PrintError.invalidMesh }
                let previousPlate = nextObjects[index].plateID
                let asset = try storeMesh(mesh)
                if previousPlate != plateID || nextObjects[index].meshAsset != asset {
                    changed.insert(previousPlate); changed.insert(plateID)
                }
                nextObjects[index].plateID = plateID
                nextObjects[index].meshAsset = asset
            }
        }
        return (nextObjects, nextPlates, changed)
    }

    private func arrangeWithPlateMachines(objects: [PrintObjectDocument], inputs: [PrintLayoutObject],
                                          plates: [PrintPlateDocument], projectMachine: PrintMachineConfiguration,
                                          allowNewPlates: Bool,
                                          plateMachines: [UUID: PrintMachineConfiguration])
    throws -> (objects: [PrintObjectDocument], plates: [PrintPlateDocument], changed: Set<UUID>) {
        try projectMachine.validate()
        var bins: [PrintPlatePackingBin] = []
        var nextPlates = plates
        for plate in plates {
            let configured = plateMachines[plate.id] ?? projectMachine
            try configured.validate()
            let plateTools = Set(objects.filter { $0.plateID == plate.id }.map(\.toolID))
            bins.append(PrintPlatePackingBin(plateID: plate.id, toolID: plateTools.count == 1 ? plateTools.first : nil,
                                             machine: configured))
        }
        let originIndex = Dictionary(uniqueKeysWithValues: objects.enumerated().map { ($0.element.id, $0.offset) })
        let originPlate = Dictionary(uniqueKeysWithValues: objects.map { ($0.id, $0.plateID) })
        let spacing = PrintCrossPlateLayout.spacing
        var measured: [(input: PrintLayoutObject, low: SIMD3<Double>, size: SIMD3<Double>)] = []
        var oversized: [PrintLayoutObject] = []
        for (index, input) in inputs.enumerated() {
            if index % 8 == 0 { try Task.checkCancellation() }
            var low = SIMD3<Double>(repeating: .infinity), high = -low
            for i in stride(from: 0, to: input.mesh.positions.count, by: 3) {
                if i % 12_288 == 0 { try Task.checkCancellation() }
                for axis in 0..<3 {
                    let value = Double(input.mesh.positions[i + axis])
                    low[axis] = min(low[axis], value); high[axis] = max(high[axis], value)
                }
            }
            let size = high - low
            guard size.x.isFinite, size.y.isFinite, size.z.isFinite else {
                oversized.append(input); continue
            }
            let fitsAny = bins.contains { $0.supports(tool: input.toolID) && $0.fits(size: size) } ||
                (projectMachine.tools.contains(where: { $0.id == input.toolID }) &&
                 size.x <= projectMachine.bedWidth && size.y <= projectMachine.bedDepth && size.z <= projectMachine.buildHeight)
            if !fitsAny { oversized.append(input) } else { measured.append((input, low, size)) }
        }
        guard oversized.isEmpty else {
            throw PrintLayoutFailure(reason: .tooLarge, objectIDs: oversized.map(\.id), objectNames: oversized.map(\.name))
        }
        let ordered = measured.sorted { a, b in
            if a.input.toolID != b.input.toolID { return a.input.toolID < b.input.toolID }
            let am = max(a.size.x, a.size.y), bm = max(b.size.x, b.size.y)
            if am != bm { return am > bm }
            let aa = a.size.x * a.size.y, ba = b.size.x * b.size.y
            if aa != ba { return aa > ba }
            if a.size.z != b.size.z { return a.size.z > b.size.z }
            return (originIndex[a.input.id] ?? 0) < (originIndex[b.input.id] ?? 0)
        }
        var unplaced: [PrintLayoutObject] = []
        for item in ordered {
            try Task.checkCancellation()
            let origin = originPlate[item.input.id]
            var bestIndex: Int?
            var bestScore: (Int, Double, Double)?
            for (index, bin) in bins.enumerated() where bin.supports(tool: item.input.toolID) {
                guard let score = bin.score(width: item.size.x, height: item.size.y) else { continue }
                // Prefer keeping a part on its own plate when that plate's
                // actual machine fits it; otherwise use best short-side fit.
                let candidate = (bin.plateID == origin ? 0 : 1, score.0, score.1)
                if bestScore == nil || candidate < bestScore! { bestScore = candidate; bestIndex = index }
            }
            if let chosen = bestIndex {
                bins[chosen].insert(item, spacing: spacing)
                continue
            }
            guard allowNewPlates, nextPlates.count < 32,
                  projectMachine.tools.contains(where: { $0.id == item.input.toolID }),
                  item.size.x <= projectMachine.bedWidth, item.size.y <= projectMachine.bedDepth,
                  item.size.z <= projectMachine.buildHeight else {
                unplaced.append(item.input); continue
            }
            let created = PrintPlateDocument(name: IDELanguageRunText.t("盘", "Plate") + " \(nextPlates.count + 1)")
            nextPlates.append(created)
            var bin = PrintPlatePackingBin(plateID: created.id, toolID: item.input.toolID, machine: projectMachine)
            bin.insert(item, spacing: spacing)
            bins.append(bin)
        }
        guard unplaced.isEmpty else {
            throw PrintLayoutFailure(reason: .noSpace, objectIDs: unplaced.map(\.id), objectNames: unplaced.map(\.name))
        }
        var nextObjects = objects
        var changed = Set<UUID>()
        for bin in bins where !bin.members.isEmpty {
            let bedX = bin.machine.bedWidth, bedY = bin.machine.bedDepth, bedZ = bin.machine.buildHeight
            let originX = -bin.usedW / 2, originY = -bin.usedH / 2
            for (item, rect) in bin.members {
                var vertices = item.input.mesh.positions
                let dx = originX + rect.x - item.low.x
                let dy = originY + rect.y - item.low.y
                let dz = -item.low.z
                for i in stride(from: 0, to: vertices.count, by: 3) {
                    let x = Double(vertices[i]) + dx, y = Double(vertices[i + 1]) + dy, z = Double(vertices[i + 2]) + dz
                    guard abs(x) <= bedX / 2, abs(y) <= bedY / 2, z >= -1e-6, z <= bedZ else {
                        throw PrintLayoutFailure(reason: .tooLarge, objectIDs: [item.input.id], objectNames: [item.input.name])
                    }
                    vertices[i] = Float(x); vertices[i + 1] = Float(y); vertices[i + 2] = Float(max(0, z))
                }
                let mesh = try PrintMesh(positions: vertices)
                guard let index = nextObjects.firstIndex(where: { $0.id == item.input.id }) else { throw PrintError.invalidMesh }
                let previousPlate = nextObjects[index].plateID
                let asset = try storeMesh(mesh)
                if previousPlate != bin.plateID || nextObjects[index].meshAsset != asset {
                    changed.insert(previousPlate); changed.insert(bin.plateID)
                }
                nextObjects[index].plateID = bin.plateID
                nextObjects[index].meshAsset = asset
            }
        }
        return (nextObjects, nextPlates, changed)
    }

    /// Verifies geometry for every object on a plate without throwing on the
    /// first damaged mesh, so one broken asset cannot hide other failures.
    func validity(plateID: UUID, objects: [PrintObjectDocument], machine: PrintMachineConfiguration) -> PrintPlateValidity {
        var cache: [String: PrintMeshCheck?] = [:]
        let inputs = objects.map { object -> PrintObjectGeometryInput in
            let check: PrintMeshCheck?
            if let cached = cache[object.meshAsset] { check = cached }
            else {
                check = try? PrintMeshCheck.inspect(meshAsset(object.meshAsset))
                cache[object.meshAsset] = check
            }
            return .init(id: object.id, name: object.name, toolID: object.toolID, check: check)
        }
        return PrintGeometryValidator.evaluate(plateID: plateID, objects: inputs, machine: machine)
    }
    func mesh(_ document: PrintProjectDocument) throws -> PrintMesh {
        if let objects = document.objects {
            let plateObjects = objects.filter { $0.plateID == document.plateID }
            var remainingUses = plateObjects.reduce(into: [String: Int]()) {
                $0[$1.meshAsset, default: 0] += 1
            }
            var repeatedMeshes: [String: PrintMesh] = [:]
            var positions = [Float]()
            for object in plateObjects {
                try Task.checkCancellation()
                let name = object.meshAsset
                let part = try repeatedMeshes[name] ?? meshAsset(name)
                guard positions.count + part.positions.count <= 9_000_000 else { throw PrintError.sizeLimit }
                positions += part.positions
                remainingUses[name, default: 1] -= 1
                repeatedMeshes[name] = remainingUses[name] == 0 ? nil : part
            }
            return try PrintMesh(positions: positions)
        }
        guard let name = document.meshAsset else { throw PrintError.invalidMesh }
        return try meshAsset(name)
    }
    func slicingInput(_ document: PrintProjectDocument, verifiedMesh: PrintMesh? = nil) throws -> PrintInput {
        var overrides = PrintProjectSession.resolvedProcessSettings(document.processSettings, preset: document.preset)
        overrides[document.preset == .genericMarlinPLA ? "sliceHeight" : "slaSlice"] = document.layerHeight
        return try PrintInput(mesh: verifiedMesh ?? mesh(document), preset: document.preset, overrides: overrides,
                              machine: document.machine ?? .generic(for: document.preset))
    }
    func resultURL(_ document: PrintProjectDocument) throws -> URL? {
        guard let name = document.resultAsset else { return nil }
        try validateAssetName(name)
        let url = root.appendingPathComponent(name)
        guard try exists(url) else { throw PrintError.invalidArtifact }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= 128 * 1_024 * 1_024, name.hasPrefix(hash(data) + ".") else { throw PrintError.invalidArtifact }
        return url
    }
}

/// MaxRects bin bound to one plate's actual machine. Used when plates carry
/// independent bed overrides so cross-plate packing never assumes one bed.
private struct PrintPlatePackingBin {
    typealias Item = (input: PrintLayoutObject, low: SIMD3<Double>, size: SIMD3<Double>)
    struct Rect: Equatable {
        var x: Double, y: Double, w: Double, h: Double
    }
    let plateID: UUID
    let toolID: Int?
    let machine: PrintMachineConfiguration
    var free: [Rect]
    var members: [(item: Item, rect: Rect)] = []
    var usedW = 0.0, usedH = 0.0

    init(plateID: UUID, toolID: Int?, machine: PrintMachineConfiguration) {
        self.plateID = plateID; self.toolID = toolID; self.machine = machine
        let spacing = PrintCrossPlateLayout.spacing
        self.free = [Rect(x: 0, y: 0, w: machine.bedWidth + spacing, h: machine.bedDepth + spacing)]
    }
    func supports(tool: Int) -> Bool {
        if let toolID, toolID != tool { return false }
        return machine.tools.contains(where: { $0.id == tool })
    }
    func fits(size: SIMD3<Double>) -> Bool {
        size.x <= machine.bedWidth && size.y <= machine.bedDepth && size.z <= machine.buildHeight
    }
    func score(width: Double, height: Double) -> (Double, Double)? {
        let spacing = PrintCrossPlateLayout.spacing
        let rw = width + spacing, rh = height + spacing
        var best: (Double, Double)?
        for f in free where rw <= f.w && rh <= f.h {
            let candidate = (min(f.w - rw, f.h - rh), max(f.w - rw, f.h - rh))
            if best == nil || candidate < best! { best = candidate }
        }
        return best
    }
    mutating func insert(_ item: Item, spacing: Double) {
        let rw = item.size.x + spacing, rh = item.size.y + spacing
        var bestIndex: Int?
        var bestScore: (Double, Double)?
        for (index, f) in free.enumerated() where rw <= f.w && rh <= f.h {
            let candidate = (min(f.w - rw, f.h - rh), max(f.w - rw, f.h - rh))
            if bestScore == nil || candidate < bestScore! ||
                (candidate == bestScore! && (f.y, f.x) < (free[bestIndex!].y, free[bestIndex!].x)) {
                bestScore = candidate; bestIndex = index
            }
        }
        guard let chosen = bestIndex else { return }
        let origin = free[chosen]
        let placed = Rect(x: origin.x, y: origin.y, w: rw, h: rh)
        var split: [Rect] = []
        for f in free where Self.intersects(f, placed) {
            if placed.x > f.x { split.append(Rect(x: f.x, y: f.y, w: placed.x - f.x, h: f.h)) }
            if placed.x + placed.w < f.x + f.w {
                let x = placed.x + placed.w
                split.append(Rect(x: x, y: f.y, w: f.x + f.w - x, h: f.h))
            }
            if placed.y > f.y { split.append(Rect(x: f.x, y: f.y, w: f.w, h: placed.y - f.y)) }
            if placed.y + placed.h < f.y + f.h {
                let y = placed.y + placed.h
                split.append(Rect(x: f.x, y: y, w: f.w, h: f.y + f.h - y))
            }
        }
        free = Self.prune(split)
        let actual = Rect(x: origin.x, y: origin.y, w: item.size.x, h: item.size.y)
        members.append((item, actual))
        usedW = max(usedW, actual.x + actual.w)
        usedH = max(usedH, actual.y + actual.h)
    }
    private static func intersects(_ a: Rect, _ b: Rect) -> Bool {
        a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
    }
    private static func contains(_ outer: Rect, _ inner: Rect) -> Bool {
        outer.x <= inner.x && outer.y <= inner.y &&
        outer.x + outer.w >= inner.x + inner.w && outer.y + outer.h >= inner.y + inner.h
    }
    private static func prune(_ rects: [Rect]) -> [Rect] {
        var kept: [Rect] = []
        for (index, rect) in rects.enumerated() where rect.w > 0 && rect.h > 0 {
            let contained = rects.enumerated().contains { otherIndex, other in
                otherIndex != index && contains(other, rect) && (other != rect || otherIndex < index)
            }
            if !contained { kept.append(rect) }
        }
        return kept
    }
}

@MainActor @Observable final class PrintProjectSession {
    private static var sessions: [UUID: PrintProjectSession] = [:]
    static func requireIdleForDeletion(id: UUID) throws {
        guard sessions[id]?.isBusy != true, sessions[id]?.isEditing != true,
              (sessions[id]?.activeDeliveries ?? 0) == 0 else { throw PersonalFileActionError.busy }
    }

    static func prepareForCADMove(id: UUID) throws {
        guard !CADPrintAttachment.isAccessing(id) else { throw PersonalFileActionError.busy }
        guard let session = sessions[id] else { return }
        try session.releaseSavedSession()
    }

    private var activeDeliveries = 0
    func beginDelivery() { activeDeliveries += 1 }
    func finishDelivery() { activeDeliveries -= 1 }
    private var retired = false
    private var cadCheck: (@MainActor () -> Bool)?
    var cadSourceNeedsUpdate: Bool { document.cadAttached == true && cadCheck?() != true }

    func bindCAD(check: @escaping @MainActor () -> Bool) {
        // Undoing a synchronization restores the old snapshot. It must not
        // inherit the verification performed for its replacement.
        let verified = document.sourceSnapshot
        cadCheck = { [weak self] in check() && self?.document.sourceSnapshot == verified }
    }

    func synchronizeCAD(mesh: PrintMesh, source: PrintSourceSnapshot, validate: () throws -> Void) async throws {
        guard !retired, !isBusy, !isEditing, activeDeliveries == 0 else { throw PrintError.busy }
        isEditing = true
        defer { isEditing = false }
        let previous = document
        let next = try await disk.installingCAD(mesh, source: source, into: applyingDraft())
        try validate()
        document = try await disk.commit(next, expectedRevision: previous.revision)
        remember(previous)
        try await refresh()
        diagnostic = nil
        try validate()
    }

    private static let service = PrintSlicingService(backend: NativePrintBackend())
    let id: UUID
    let disk: PrintProjectDisk
    private(set) var document: PrintProjectDocument
    var preset: PrintPreset
    var layerHeight: Double
    var machine: PrintMachineConfiguration
    var processSettings: [String: Double]
    var selectedObjectID: UUID?
    private(set) var triangleCount = 0
    private(set) var isBusy = false
    private(set) var isCancelling = false
    private(set) var progress = 0.0
    private(set) var progressTitle = ""
    private(set) var plateProgress = ""
    private(set) var finishedPlates = 0
    var populatedPlates: [PrintPlateDocument] {
        let populated = Set((document.objects ?? []).map(\.plateID))
        return plates.filter { populated.contains($0.id) }
    }
    var currentPlate: PrintPlateDocument? { plates.first { $0.id == document.plateID } }
    var currentPlateHasOverride: Bool { currentPlate?.settings != nil }
    var projectSettings: PrintSettingsFile {
        PrintSettingsFile(preset: document.preset, layerHeight: document.layerHeight,
                          processSettings: Self.resolvedProcessSettings(document.processSettings, preset: document.preset),
                          machine: document.machine ?? .generic(for: document.preset))
    }
    func effectiveSettings(for plate: PrintPlateDocument, usingDraft: Bool = false) -> PrintSettingsFile {
        if let override = plate.settings { return override }
        return usingDraft && plate.id == document.plateID ? draftSettings : projectSettings
    }
    private nonisolated static func configuredMachine(for plateID: UUID, in document: PrintProjectDocument) -> PrintMachineConfiguration {
        document.plates?.first(where: { $0.id == plateID })?.settings?.machine
            ?? document.machine ?? .generic(for: document.preset)
    }
    var plateMachine: PrintMachineConfiguration {
        var configured = currentPlate.flatMap { $0.settings?.machine } ?? document.machine ?? .generic(for: document.preset)
        if let tool = objects.first?.toolID { configured.selectedTool = tool }
        return configured
    }
    var draftSettings: PrintSettingsFile {
        PrintSettingsFile(preset: preset, layerHeight: layerHeight, processSettings: processSettings, machine: machine)
    }
    private(set) var completed = false
    /// Changes only after a newly sliced artifact is durably committed.
    /// A Bool can return to true within one UI update on a repeated slice.
    private(set) var completedSliceRevision: UInt64?
    private var storedResult: URL?
    var result: URL? { retired || cadSourceNeedsUpdate ? nil : storedResult }
    private(set) var resultMatchesConfiguration = false
    /// Manifest references a slice asset whose bytes are missing or corrupt.
    private(set) var resultAssetDamaged = false
    private(set) var plateSummaries: [UUID: PrintPlateSummary] = [:]
    private(set) var locatedFailures: [PrintLocatedFailure] = []
    /// Objects highlighted in the viewport after locating a review issue.
    private(set) var reviewHighlightObjectIDs: Set<UUID> = []
    var diagnostic: String?
    private(set) var isEditing = false
    private var undoDocuments: [PrintProjectDocument] = []
    private var redoDocuments: [PrintProjectDocument] = []
    var canUndo: Bool { !undoDocuments.isEmpty && !isBusy && !isEditing }
    var canRedo: Bool { !redoDocuments.isEmpty && !isBusy && !isEditing }
    var plates: [PrintPlateDocument] { document.plates ?? [] }
    var objects: [PrintObjectDocument] { (document.objects ?? []).filter { $0.plateID == document.plateID } }
    var selectedObject: PrintObjectDocument? { objects.first { $0.id == selectedObjectID } ?? objects.first }
    var hasUnsavedSettings: Bool { preset != document.preset || layerHeight != document.layerHeight || processSettings != Self.resolvedProcessSettings(document.processSettings, preset: document.preset) || machine != (document.machine ?? .generic(for: document.preset)) }
    private var selectedSliceMatches: Bool {
        result != nil && !resultAssetDamaged && (!hasUnsavedSettings || currentPlateHasOverride) && resultMatchesConfiguration
    }
    var resultIsCurrent: Bool { !isEditing && !isBusy && selectedSliceMatches }
    private var operation: Task<Void, Never>?
    private var identity: PrintRequestIdentity?
    private var lastError: (any Error)?

    private init(document: PrintProjectDocument, disk: PrintProjectDisk) {
        self.document = document; id = document.projectID; self.disk = disk
        preset = document.preset; layerHeight = document.layerHeight
        processSettings = Self.resolvedProcessSettings(document.processSettings, preset: document.preset); machine = document.machine ?? .generic(for: document.preset)
        self.document.plates = document.plates ?? [.init(id: document.plateID, name: IDELanguageRunText.t("盘 1", "Plate 1"), resultAsset: document.resultAsset, resultFingerprint: document.resultFingerprint, resultLayerCount: document.resultLayerCount)]
        if document.objects == nil {
            self.document.objects = document.meshAsset.map { [.init(plateID: document.plateID, name: document.meshName ?? IDELanguageRunText.t("模型", "Model"), meshAsset: $0)] } ?? []
        }
        selectedObjectID = self.document.objects?.first?.id
    }
    static func open(id: UUID, directory: URL) async throws -> PrintProjectSession {
        if let existing = sessions[id] {
            if existing.disk.root.standardizedFileURL.path == directory.standardizedFileURL.path { return existing }
            try existing.releaseSavedSession()
        }
        let disk = PrintProjectDisk(root: directory), document = try await disk.load()
        guard document.projectID == id else { throw PersonalContentError.invalidProject }
        let value = PrintProjectSession(document: document, disk: disk)
        try await value.refresh()
        if let existing = sessions[id] {
            guard existing.disk.root.standardizedFileURL.path == directory.standardizedFileURL.path else {
                throw PersonalContentError.changedDocument
            }
            return existing
        }
        sessions[id] = value; return value
    }
    /// Evict only the exact idle owner. A stale editor must not drop a newer
    /// session, unsaved settings, or an in-flight service job.
    func releaseSavedSession() throws {
        guard Self.sessions[id] === self, !hasUnsavedSettings else { throw PersonalContentError.changedDocument }
        try Self.requireIdleForDeletion(id: id)
        retired = true
        cadCheck = nil
        Self.sessions.removeValue(forKey: id)
    }
    private func refresh() async throws {
        // A failed refresh must never make a prior plate's URL exportable.
        resultMatchesConfiguration = false
        let activeMesh = objects.isEmpty ? nil : try await disk.mesh(document)
        triangleCount = activeMesh?.triangleCount ?? 0
        do {
            storedResult = try await disk.resultURL(document)
            resultAssetDamaged = document.resultAsset != nil && storedResult == nil
        } catch {
            if Task.isCancelled { throw error }
            // A missing/corrupt historical slice must not lock users out of
            // their geometry; export and delivery stay disabled until re-sliced.
            storedResult = nil; resultAssetDamaged = document.resultAsset != nil
        }
        completed = storedResult != nil
        if let current = currentPlate {
            let settings = effectiveSettings(for: current)
            var job = document
            job.preset = settings.preset; job.layerHeight = settings.layerHeight
            job.processSettings = settings.processSettings; job.machine = plateMachine
            if storedResult != nil, let fingerprint = document.resultFingerprint, let activeMesh,
               Set(objects.map(\.toolID)).count == 1 {
                let input = try? await disk.slicingInput(job, verifiedMesh: activeMesh)
                resultMatchesConfiguration = input?.fingerprint == fingerprint
            }
        }
        if !objects.contains(where: { $0.id == selectedObjectID }) { selectedObjectID = objects.first?.id }
        var summaries: [UUID: PrintPlateSummary] = [:]
        for plate in plates {
            let plateObjects = (document.objects ?? []).filter { $0.plateID == plate.id }
            let settings = effectiveSettings(for: plate)
            var machine = settings.machine
            if let tool = plateObjects.first?.toolID { machine.selectedTool = tool }
            let validity = await disk.validity(plateID: plate.id, objects: plateObjects, machine: machine)
            // Refresh runs inside the edit/slice operation. Cache the verified
            // match, never the transient busy flag that gates export.
            var current = plate.id == document.plateID && selectedSliceMatches
            if plate.id != document.plateID, !hasUnsavedSettings || plate.settings != nil,
               plate.resultAsset != nil, let fingerprint = plate.resultFingerprint,
               !plateObjects.isEmpty, Set(plateObjects.map(\.toolID)).count == 1,
               (try? await disk.resultURL(.init(projectID: id, plateID: plate.id, resultAsset: plate.resultAsset))) != nil {
                var job = document
                job.plateID = plate.id; job.preset = settings.preset; job.layerHeight = settings.layerHeight
                job.processSettings = settings.processSettings; job.machine = machine
                if let input = try? await disk.slicingInput(job) { current = input.fingerprint == fingerprint }
            }
            summaries[plate.id] = PrintPlateSummary(plateID: plate.id, objectCount: plateObjects.count,
                errorCount: validity.errors.count, warningCount: validity.warnings.count, resultIsCurrent: current,
                layerCount: plate.resultLayerCount, estimatedSeconds: plate.resultEstimatedSeconds,
                filamentMM: plate.resultFilamentMM)
        }
        plateSummaries = summaries
    }
    private func remember(_ previous: PrintProjectDocument) {
        undoDocuments.append(previous)
        if undoDocuments.count > 50 { undoDocuments.removeFirst(undoDocuments.count - 50) }
        redoDocuments.removeAll()
    }
    /// Keep the binary STL path (up to one million triangles) intact. Text
    /// formats share the bounded, indexed mesh reader with the CAM workbench.
    nonisolated static func readImportedModel(_ data: Data, fileExtension: String) throws -> PrintMesh {
        let ext = fileExtension.lowercased()
        // Plain programs are never geometry, even when misnamed as .stl/.obj/.3mf.
        if PrintProgramClassifier.containsPlainProgram(data) { throw PrintError.unsupportedFormat }
        if ext == "3mf" {
            guard !PrintProgramClassifier.archiveContainsProgram(data) else { throw PrintError.unsupportedFormat }
            return try PrintThreeMF.model(in: data)
        }
        guard ext == "stl" || ext == "obj" else { throw PrintError.unsupportedFormat }
        if ext == "stl", let binary = try? PrintMesh(binarySTL: data) { return binary }
        guard data.count <= 32_000_000 else { throw PrintError.sizeLimit }
        let mesh = try ManufacturingMeshImport.read(data, extension: ext).mesh
        var positions: [Float] = []
        positions.reserveCapacity(mesh.triangles.count * 9)
        for (index, triangle) in mesh.triangles.enumerated() {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            for vertex in triangle {
                for coordinate in mesh.vertices[vertex] { positions.append(Float(coordinate)) }
            }
        }
        return try PrintMesh(positions: positions)
    }
    func importModel(_ url: URL) async {
        do { try await importModel(url, expectedRevision: document.revision) }
        catch is ManufacturingError {
            diagnostic = IDELanguageRunText.t("请检查网格。文本 STL 或 OBJ 需要三角面，最多 12 万个顶点、18 万个三角面。",
                "Check the mesh. Text STL and OBJ need triangular faces with up to 120,000 vertices and 180,000 triangles.")
        } catch PrintError.unsupportedFormat {
            diagnostic = IDELanguageRunText.t("无法作为模型导入。已切片的 3MF、G-code 或 CNC 程序请在程序预览中查看，纯程序不能当作几何重切。",
                "Cannot import as a model. Open sliced 3MF, G-code or CNC programs in Program Preview; plain programs cannot be re-sliced as geometry.")
        } catch { diagnostic = error.localizedDescription }
    }
    func importModel(_ url: URL, expectedRevision: UInt64) async throws {
        guard !retired, !isBusy, !isEditing, document.revision == expectedRevision else { throw PrintError.busy }
        guard (document.objects?.count ?? 0) < 200 else { throw PrintError.sizeLimit }
        isEditing = true; defer { isEditing = false }
        var next = try applyingDraft()
        let mesh = try await PrintProjectHandoff.importedMesh(url)
        try Task.checkCancellation()
        guard triangleCount + mesh.triangleCount <= 1_000_000 else { throw PrintError.sizeLimit }
        let object = PrintObjectDocument(plateID: next.plateID, name: String(url.deletingPathExtension().lastPathComponent.prefix(160)),
                                         meshAsset: try await disk.storeMesh(mesh), toolID: machine.selectedTool)
        next.objects?.append(object); next.meshAsset = next.objects?.first(where: { $0.plateID == next.plateID })?.meshAsset; invalidate(&next, plateID: next.plateID)
        let previous = document
        document = try await disk.commit(next, expectedRevision: expectedRevision); remember(previous)
        selectedObjectID = object.id; try await refresh(); diagnostic = nil
    }
    func addCube() async { await perform(.init(action: .addCube)) }
    func perform(_ edit: PrintProjectEdit) async {
        do { try await apply([edit], expectedRevision: document.revision) } catch { diagnostic = error.localizedDescription }
    }
    func editMesh(_ edit: PrintMeshEdit) async {
        do {
            guard let object = selectedObject else { return }
            let revision = document.revision
            var command = PrintProjectEdit(action: .transform, objectID: object.id)
            switch edit {
            case .translate(let x, let y, let z): command.x = x; command.y = y; command.z = z
            case .rotate(let axis, let degrees): command.axis = axis; command.degrees = degrees
            case .scale(let scale): command.scale = scale
            case .center, .dropToBed:
                let mesh = try await disk.meshAsset(object.meshAsset), bounds = Self.bounds(mesh)
                if case .center = edit { command.x = -(bounds.low[0] + bounds.high[0]) / 2; command.y = -(bounds.low[1] + bounds.high[1]) / 2 }
                else { command.z = -bounds.low[2] }
            }
            try await apply([command], expectedRevision: revision)
        } catch { diagnostic = error.localizedDescription }
    }
    private func invalidate(_ value: inout PrintProjectDocument, plateID: UUID?) {
        for index in (value.plates ?? []).indices {
            let plate = value.plates?[index]
            // Project-wide settings govern only plates without an override.
            let affected = plateID.map { $0 == plate?.id } ?? (plate?.settings == nil)
            if affected { value.plates?[index].clearResult() }
        }
        if plateID.map({ $0 == value.plateID }) ?? (value.plates?.first(where: { $0.id == value.plateID })?.settings == nil) {
            value.clearTopLevelResult()
        }
    }
    private func applyingDraft() throws -> PrintProjectDocument {
        var next = document
        guard hasUnsavedSettings else { return next }
        let settings = try draftSettings.validated()
        next.preset = settings.preset; next.layerHeight = settings.layerHeight
        next.machine = settings.machine; next.processSettings = settings.processSettings
        invalidate(&next, plateID: nil)
        return next
    }

    func repairObject(_ id: UUID, expectedRevision: UInt64) async throws {
        guard !retired, !isEditing, !isBusy, document.revision == expectedRevision,
              let index = document.objects?.firstIndex(where: { $0.id == id && $0.plateID == document.plateID }),
              let object = document.objects?[index] else { throw PersonalContentError.changedDocument }
        isEditing = true
        defer { isEditing = false }
        var next = try applyingDraft()
        let asset = try await disk.repair(object.meshAsset)
        guard asset != object.meshAsset else { return }
        next.objects?[index].meshAsset = asset
        next.objects?[index].cadPlacement?.repair = true
        next.meshAsset = next.objects?.first(where: { $0.plateID == next.plateID })?.meshAsset
        invalidate(&next, plateID: next.plateID)
        try Task.checkCancellation()
        let previous = document
        document = try await disk.commit(next, expectedRevision: expectedRevision)
        remember(previous)
        selectedObjectID = id
        try await refresh()
    }

    func apply(_ edits: [PrintProjectEdit], expectedRevision: UInt64) async throws {
        guard !retired, !isBusy, !isEditing, document.revision == expectedRevision else { throw PersonalContentError.changedDocument }
        guard (1...100).contains(edits.count) else { throw PrintError.sizeLimit }
        isEditing = true; defer { isEditing = false }
        var next = document
        var selection = selectedObjectID
        if hasUnsavedSettings {
            next.preset = preset; next.layerHeight = layerHeight; next.processSettings = processSettings; next.machine = machine
            // Object edits also save the current draft. Reject an invalid layer
            // before writing meshes or changing the selection, but allow a
            // settings edit to correct it in the same transaction.
            if edits.first?.action != .settings, edits.first?.action != .applyTemplate,
               !next.preset.layerHeightRange.contains(next.layerHeight) {
                throw PrintError.invalidSetting("layer height")
            }
            invalidate(&next, plateID: nil)
        }
        for edit in edits {
            switch edit.action {
            case .settings:
                let previousPreset = next.preset
                next.preset = edit.preset ?? next.preset; next.layerHeight = edit.layerHeight ?? next.layerHeight
                if previousPreset != next.preset { next.processSettings = Self.resolvedProcessSettings(nil, preset: next.preset) }
                if let settings = edit.processSettings {
                    let changes = try PrintInput.validatedOverrides(settings, preset: next.preset)
                    next.processSettings = try PrintInput.validatedOverrides(
                        Self.resolvedProcessSettings(next.processSettings, preset: next.preset).merging(changes) { _, new in new }, preset: next.preset)
                }
                if let machine = edit.machine { next.machine = machine }
                else if next.preset != document.preset { next.machine = .generic(for: next.preset) }
                try (next.machine ?? .generic(for: next.preset)).validate()
                guard next.layerHeight.isFinite, next.preset.layerHeightRange.contains(next.layerHeight) else { throw PrintError.invalidSetting("layer height") }
                invalidate(&next, plateID: nil)
            case .addPlate:
                guard (next.plates?.count ?? 0) < 32 else { throw PrintError.sizeLimit }
                let plate = PrintPlateDocument(name: edit.name ?? IDELanguageRunText.t("盘", "Plate") + " \((next.plates?.count ?? 0) + 1)")
                next.plates?.append(plate); next.plateID = plate.id
            case .selectPlate:
                guard let plateID = edit.plateID, next.plates?.contains(where: { $0.id == plateID }) == true else { throw PrintError.invalidSetting("plate") }
                next.plateID = plateID
            case .removePlate:
                let plateID = edit.plateID ?? next.plateID
                guard (next.plates?.count ?? 0) > 1 else { throw PrintError.invalidSetting("last plate") }
                next.objects?.removeAll { $0.plateID == plateID }; next.plates?.removeAll { $0.id == plateID }
                if next.plateID == plateID, let first = next.plates?.first { next.plateID = first.id }
            case .addCube:
                guard (next.objects?.count ?? 0) < 200 else { throw PrintError.sizeLimit }
                let mesh = try Self.cube(sizeMM: edit.sizeMM ?? 20)
                let object = PrintObjectDocument(plateID: next.plateID, name: edit.name ?? IDELanguageRunText.t("立方体", "Cube"),
                    meshAsset: try await disk.storeMesh(mesh), toolID: Self.configuredMachine(for: next.plateID, in: next).selectedTool)
                next.objects?.append(object); selection = object.id; invalidate(&next, plateID: next.plateID)
            case .arrange:
                guard var objects = next.objects else { throw PrintError.invalidMesh }
                let indices = objects.indices.filter { objects[$0].plateID == next.plateID }
                guard !indices.isEmpty else { throw PrintError.invalidMesh }
                let assets = indices.map { objects[$0].meshAsset }
                let configured = Self.configuredMachine(for: next.plateID, in: next)
                do {
                    let arranged = try await disk.arrange(assets, on: configured)
                    try Task.checkCancellation()
                    for (index, asset) in zip(indices, arranged) { objects[index].meshAsset = asset }
                } catch {
                    locatedFailures = await locateArrangeFailure(error, objects: indices.map { objects[$0] },
                                                                 plateID: next.plateID, machine: configured)
                    throw error
                }
                next.objects = objects
                invalidate(&next, plateID: next.plateID)
            case .arrangeAll:
                guard let objects = next.objects, !objects.isEmpty else { throw PrintError.invalidMesh }
                let projectMachine = next.machine ?? .generic(for: next.preset)
                let machines = Dictionary(uniqueKeysWithValues: (next.plates ?? []).map {
                    ($0.id, Self.configuredMachine(for: $0.id, in: next))
                })
                do {
                    let packed = try await disk.arrangeAcrossPlates(objects: objects, plates: next.plates ?? [],
                        machine: projectMachine, allowNewPlates: edit.allowNewPlates ?? true, plateMachines: machines)
                    next.objects = packed.objects; next.plates = packed.plates
                    for plateID in packed.changed { invalidate(&next, plateID: plateID) }
                } catch {
                    locatedFailures = await locateArrangeFailure(error, objects: objects,
                                                                 plateID: next.plateID, machine: projectMachine)
                    throw error
                }
            case .applyTemplate:
                guard let template = try edit.template?.validated() else { throw PrintError.invalidSetting("template") }
                let tools = Set(template.settings.machine.tools.map(\.id))
                if let requested = edit.plateIDs, !requested.isEmpty {
                    let targets = Set(requested)
                    guard let plates = next.plates, !plates.isEmpty,
                          targets.allSatisfy({ id in plates.contains(where: { $0.id == id }) }) else {
                        throw PrintError.invalidSetting("plate")
                    }
                    let affected = (next.objects ?? []).filter { targets.contains($0.plateID) }
                    for id in targets {
                        let machine = edit.keepPlateMachine == true ? Self.configuredMachine(for: id, in: next) : template.settings.machine
                        let plateObjects = affected.filter { $0.plateID == id }
                        let validity = await disk.validity(plateID: id, objects: plateObjects, machine: machine)
                        guard plateObjects.allSatisfy({ object in machine.tools.contains(where: { tool in tool.id == object.toolID }) }) else {
                            throw PrintError.invalidSetting(IDELanguageRunText.t("新配置缺少已分配的工具，请先调整模型的工具。", "Reassign objects before applying a profile that omits their tools."))
                        }
                        let outside = validity.errors.filter { $0.kind == .outsideBed || $0.kind == .belowBed }.flatMap(\.objectIDs)
                        guard outside.isEmpty else {
                            let names = plateObjects.filter { outside.contains($0.id) }.map(\.name).prefix(3).joined(separator: ", ")
                            throw PrintError.invalidSetting(IDELanguageRunText.t("模板机器的平台放不下：\(names)。可保留各盘机器配置，或先调整模型。",
                                "Objects do not fit the template machine: \(names). Keep each plate’s machine or adjust the objects first."))
                        }
                    }
                    for index in (next.plates ?? []).indices {
                        guard let id = next.plates?[index].id, targets.contains(id) else { continue }
                        if edit.keepPlateMachine == true {
                            let machine = Self.configuredMachine(for: id, in: next)
                            next.plates?[index].settings = PrintSettingsFile(
                                preset: template.settings.preset, layerHeight: template.settings.layerHeight,
                                processSettings: template.settings.processSettings, machine: machine)
                        } else {
                            next.plates?[index].settings = template.settings
                        }
                        invalidate(&next, plateID: id)
                    }
                } else {
                    guard (next.objects ?? []).allSatisfy({ tools.contains($0.toolID) }) else {
                        throw PrintError.invalidSetting(IDELanguageRunText.t("新配置缺少已分配的工具，请先调整模型的工具。", "Reassign objects before applying a profile that omits their tools."))
                    }
                    for plate in next.plates ?? [] {
                        let plateObjects = (next.objects ?? []).filter { $0.plateID == plate.id }
                        let validity = await disk.validity(plateID: plate.id, objects: plateObjects, machine: template.settings.machine)
                        let outside = validity.errors.filter { $0.kind == .outsideBed || $0.kind == .belowBed }.flatMap(\.objectIDs)
                        guard outside.isEmpty else {
                            let names = plateObjects.filter { outside.contains($0.id) }.map(\.name).prefix(3).joined(separator: ", ")
                            throw PrintError.invalidSetting(IDELanguageRunText.t("模板机器的平台放不下：\(names)。请先调整模型或机器配置。",
                                "Objects do not fit the template machine: \(names). Adjust the objects or machine settings first."))
                        }
                    }
                    next.preset = template.settings.preset; next.layerHeight = template.settings.layerHeight
                    next.processSettings = template.settings.processSettings; next.machine = template.settings.machine
                    for index in (next.plates ?? []).indices { next.plates?[index].settings = nil }
                    invalidate(&next, plateID: nil)
                }
            case .clearPlateSettings:
                let targets = Set(edit.plateIDs ?? [next.plateID])
                for index in (next.plates ?? []).indices where targets.contains(next.plates?[index].id ?? UUID()) {
                    if next.plates?[index].settings != nil {
                        next.plates?[index].settings = nil
                        if let id = next.plates?[index].id { invalidate(&next, plateID: id) }
                    }
                }
            case .saveTemplate:
                guard let template = try edit.template?.validated(), template.builtInKey == nil else {
                    throw PrintError.invalidSetting("template")
                }
                var templates = next.presetTemplates ?? []
                guard templates.count < 16 || templates.contains(where: { $0.id == template.id }) else { throw PrintError.sizeLimit }
                if let index = templates.firstIndex(where: { $0.id == template.id }) { templates[index] = template }
                else { templates.append(template) }
                guard try JSONEncoder().encode(templates).count <= 128 * 1_024 else { throw PrintError.sizeLimit }
                next.presetTemplates = templates
            case .deleteTemplate:
                guard let templateID = edit.templateID else { throw PrintError.invalidSetting("template") }
                next.presetTemplates?.removeAll { $0.id == templateID && $0.builtInKey == nil }
            default:
                guard let objectID = edit.objectID ?? selection,
                      let index = next.objects?.firstIndex(where: { $0.id == objectID }), let object = next.objects?[index] else { throw PrintError.invalidSetting("object") }
                switch edit.action {
                case .duplicateObject:
                    guard (next.objects?.count ?? 0) < 200 else { throw PrintError.sizeLimit }
                    let moved = try Self.transform(try await disk.meshAsset(object.meshAsset), .translate(10, 10, 0))
                    let copy = PrintObjectDocument(plateID: object.plateID, name: object.name + IDELanguageRunText.t(" 副本", " copy"), meshAsset: try await disk.storeMesh(moved), toolID: object.toolID, cadPlacement: object.cadPlacement)
                    next.objects?.append(copy); selection = copy.id
                case .removeObject: next.objects?.remove(at: index)
                case .moveObject:
                    guard let plateID = edit.plateID, next.plates?.contains(where: { $0.id == plateID }) == true else { throw PrintError.invalidSetting("plate") }
                    next.objects?[index].plateID = plateID; invalidate(&next, plateID: plateID)
                case .renameObject:
                    guard let name = edit.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name.utf8.count <= 160 else { throw PrintError.invalidSetting("name") }
                    next.objects?[index].name = name
                case .assignTool:
                    guard let tool = edit.toolID,
                          Self.configuredMachine(for: object.plateID, in: next).tools.contains(where: { $0.id == tool }) else {
                        throw PrintError.invalidSetting("tool")
                    }
                    next.objects?[index].toolID = tool
                case .transform:
                    var mesh = try await disk.meshAsset(object.meshAsset)
                    if edit.x != nil || edit.y != nil || edit.z != nil { mesh = try Self.transform(mesh, .translate(edit.x ?? 0, edit.y ?? 0, edit.z ?? 0)) }
                    if let degrees = edit.degrees { mesh = try Self.transform(mesh, .rotate(axis: edit.axis ?? 2, degrees: degrees)) }
                    if let scale = edit.scale { mesh = try Self.transform(mesh, .scale(scale)) }
                    try next.objects?[index].cadPlacement?.record(edit)
                    next.objects?[index].meshAsset = try await disk.storeMesh(mesh)
                default: break
                }
                invalidate(&next, plateID: object.plateID)
            }
        }
        if let plate = next.plates?.first(where: { $0.id == next.plateID }) {
            next.resultAsset = plate.resultAsset; next.resultFingerprint = plate.resultFingerprint; next.resultLayerCount = plate.resultLayerCount
        }
        next.meshAsset = next.objects?.first(where: { $0.plateID == next.plateID })?.meshAsset
        let previous = document
        try Task.checkCancellation()
        try next.machine?.validate()
        if let settings = next.processSettings { _ = try PrintInput.validatedOverrides(settings, preset: next.preset) }
        document = try await disk.commit(next, expectedRevision: expectedRevision); remember(previous)
        selectedObjectID = selection
        preset = document.preset; layerHeight = document.layerHeight; processSettings = Self.resolvedProcessSettings(document.processSettings, preset: document.preset); machine = document.machine ?? .generic(for: preset)
        try await refresh(); diagnostic = nil
        reviewHighlightObjectIDs = []
        if edits.contains(where: { $0.action != .selectPlate }) { locatedFailures = [] }
    }
    func discardUnsavedSettings() {
        preset = document.preset
        layerHeight = document.layerHeight
        processSettings = Self.resolvedProcessSettings(document.processSettings, preset: preset)
        machine = document.machine ?? .generic(for: preset)
    }
    func saveSettingsForClose() async throws {
        guard !retired, !isBusy, !isEditing else { throw PrintError.busy }
        guard hasUnsavedSettings else { return }
        try await applyConfiguration(draftSettings, expectedRevision: document.revision)
    }
    func saveSettings() async {
        do { try await saveSettingsForClose() }
        catch { diagnostic = error.localizedDescription }
    }
    func applyConfiguration(_ settings: PrintSettingsFile, expectedRevision: UInt64) async throws {
        let configuration = try settings.validated()
        guard !retired, !isBusy, !isEditing, document.revision == expectedRevision else { throw PersonalContentError.changedDocument }
        let tools = Set(configuration.machine.tools.map(\.id))
        guard (document.objects ?? []).allSatisfy({ tools.contains($0.toolID) }) else {
            throw PrintError.invalidSetting(IDELanguageRunText.t("新配置缺少已分配的工具，请先调整模型的工具。", "Reassign objects before applying a profile that omits their tools."))
        }
        isEditing = true; defer { isEditing = false }
        let previous = document
        var next = document
        next.preset = configuration.preset; next.layerHeight = configuration.layerHeight
        next.processSettings = configuration.processSettings; next.machine = configuration.machine
        invalidate(&next, plateID: nil)
        try Task.checkCancellation()
        document = try await disk.commit(next, expectedRevision: expectedRevision)
        remember(previous); discardUnsavedSettings()
        try await refresh(); diagnostic = nil
    }
    func changePreset(_ value: PrintPreset) { preset = value; layerHeight = value == .genericMarlinPLA ? 0.2 : 0.05; processSettings = Self.resolvedProcessSettings(nil, preset: value); machine = .generic(for: value) }
    func undo() async { await restoreHistory(undoing: true) }
    func redo() async { await restoreHistory(undoing: false) }
    private func restoreHistory(undoing: Bool) async {
        guard !retired, !isBusy, !isEditing, let stored = undoing ? undoDocuments.last : redoDocuments.last else { return }
        isEditing = true; defer { isEditing = false }
        do {
            let previous = document; document = try await disk.commit(stored, expectedRevision: document.revision)
            if undoing { undoDocuments.removeLast(); redoDocuments.append(previous) } else { redoDocuments.removeLast(); undoDocuments.append(previous) }
            preset = document.preset; layerHeight = document.layerHeight; processSettings = Self.resolvedProcessSettings(document.processSettings, preset: document.preset); machine = document.machine ?? .generic(for: preset)
            try await refresh(); diagnostic = nil
        } catch { diagnostic = error.localizedDescription }
    }
    func updateSettings(preset: PrintPreset, layerHeight: Double, expectedRevision: UInt64) async throws {
        try await apply([.init(action: .settings, preset: preset, layerHeight: layerHeight)], expectedRevision: expectedRevision)
    }
    /// Display, persistence and slicing share one resolved set of defaults.
    /// Missing keys must not fall through to a different engine preset.
    nonisolated static func resolvedProcessSettings(_ saved: [String: Double]?, preset: PrintPreset) -> [String: Double] {
        PrintSettingsFile.resolvedProcessSettings(saved, preset: preset)
    }

    func arrangeAcrossPlates(allowNewPlates: Bool = true) async {
        await perform(.init(action: .arrangeAll, allowNewPlates: allowNewPlates))
    }
    func applyTemplate(_ template: PrintPresetTemplate, to plateIDs: [UUID]? = nil,
                       keepPlateMachine: Bool = false, expectedRevision: UInt64) async throws {
        try await apply([.init(action: .applyTemplate, plateIDs: plateIDs, template: template,
                               keepPlateMachine: keepPlateMachine)], expectedRevision: expectedRevision)
    }
    func saveTemplate(_ template: PrintPresetTemplate, expectedRevision: UInt64) async throws {
        try await apply([.init(action: .saveTemplate, template: template)], expectedRevision: expectedRevision)
    }
    func deleteTemplate(id: UUID, expectedRevision: UInt64) async throws {
        try await apply([.init(action: .deleteTemplate, templateID: id)], expectedRevision: expectedRevision)
    }
    func clearPlateSettings(_ plateIDs: [UUID], expectedRevision: UInt64) async throws {
        try await apply([.init(action: .clearPlateSettings, plateIDs: plateIDs)], expectedRevision: expectedRevision)
    }
    func clearLocatedFailures() { locatedFailures = []; reviewHighlightObjectIDs = [] }
    /// Selects the failing plate and object so the user lands directly on the
    /// geometry that blocked slicing or packing.
    func focusOnFailure(_ failure: PrintLocatedFailure) async {
        await locate(plateID: failure.plateID, objectIDs: failure.objectIDs)
    }

    /// Selects a plate and highlights every object involved in a review issue
    /// (for example both sides of an overlap or all mixed-tool objects).
    func locate(plateID: UUID, objectIDs: [UUID], selected: UUID? = nil) async {
        guard !isBusy, !isEditing, !retired else { return }
        if plateID != document.plateID {
            do { try await apply([.init(action: .selectPlate, plateID: plateID)], expectedRevision: document.revision) }
            catch { diagnostic = error.localizedDescription; return }
        }
        let valid = Set(objects.map(\.id))
        reviewHighlightObjectIDs = Set(objectIDs).intersection(valid)
        if let target = selected.flatMap({ valid.contains($0) ? $0 : nil }) ?? objectIDs.first(where: { valid.contains($0) }) {
            selectedObjectID = target
        }
    }

    private func locateArrangeFailure(_ error: any Error, objects: [PrintObjectDocument],
                                      plateID: UUID, machine: PrintMachineConfiguration) async -> [PrintLocatedFailure] {
        let message = error.localizedDescription
        if let failure = error as? PrintLayoutFailure {
            let byID = Dictionary(uniqueKeysWithValues: objects.map { ($0.id, $0.plateID) })
            return failure.objectIDs.map {
                PrintLocatedFailure(plateID: byID[$0] ?? plateID, objectIDs: [$0], message: message, revision: document.revision)
            }
        }
        if let layoutError = error as? PrintPlateLayout.Failure {
            var checks: [String: PrintMeshCheck] = [:]
            for object in objects where checks[object.meshAsset] == nil {
                if let mesh = try? await disk.meshAsset(object.meshAsset) {
                    checks[object.meshAsset] = try? PrintMeshCheck.inspect(mesh)
                }
            }
            let bed = SIMD3(machine.bedWidth, machine.bedDepth, machine.buildHeight)
            switch layoutError {
            case .tooLarge:
                let oversized = objects.filter { object in
                    guard let check = checks[object.meshAsset] else { return true }
                    let size = check.maximum - check.minimum
                    return !check.fits(machine) || size.x > bed.x || size.y > bed.y || size.z > bed.z
                }
                let targets = oversized.isEmpty ? objects : oversized
                return targets.map { PrintLocatedFailure(plateID: $0.plateID, objectIDs: [$0.id], message: message, revision: document.revision) }
            case .noSpace:
                let candidates = objects.compactMap { object -> (UUID, UUID, SIMD3<Double>)? in
                    guard let check = checks[object.meshAsset], check.fits(machine) else { return nil }
                    return (object.id, object.plateID, check.maximum - check.minimum)
                }
                let culprit = Self.firstOverflowingFootprint(candidates.map(\.2), bed: bed)
                if let culprit {
                    let item = candidates[culprit]
                    return [PrintLocatedFailure(plateID: item.1, objectIDs: [item.0], message: message, revision: document.revision)]
                }
            }
        }
        let validity = await disk.validity(plateID: plateID, objects: objects, machine: machine)
        let outside = validity.errors.filter { $0.kind == .outsideBed || $0.kind == .belowBed }.flatMap(\.objectIDs)
        let ids = outside.isEmpty ? objects.map(\.id) : outside
        return ids.map { PrintLocatedFailure(plateID: plateID, objectIDs: [$0], message: message, revision: document.revision) }
    }

    /// Replays PrintPlateLayout's shelf order to name the first object whose
    /// padded footprint no longer fits the bed in either row orientation.
    private nonisolated static func firstOverflowingFootprint(_ sizes: [SIMD3<Double>], bed: SIMD3<Double>) -> Int? {
        let spacing = PrintCrossPlateLayout.spacing
        func overflows(_ across: Int) -> Int? {
            let along = 1 - across
            let order = sizes.indices.sorted { i, j in
                if sizes[i][along] != sizes[j][along] { return sizes[i][along] > sizes[j][along] }
                if sizes[i][across] != sizes[j][across] { return sizes[i][across] > sizes[j][across] }
                return i < j
            }
            var rows: [(width: Double, depth: Double)] = []
            var depth = 0.0
            for i in order {
                let width = sizes[i][across]
                if let row = rows.firstIndex(where: { $0.width + spacing + width <= bed[across] }) {
                    rows[row].width += spacing + width
                } else {
                    depth += (rows.isEmpty ? 0 : spacing) + sizes[i][along]
                    guard depth <= bed[along] else { return i }
                    rows.append((width, sizes[i][along]))
                }
            }
            return nil
        }
        if let first = overflows(0), let second = overflows(1) { return max(first, second) }
        return nil
    }

    private func locateSliceFailures(for error: any Error, on plate: PrintPlateDocument,
                                     projectDraft: PrintSettingsFile) async -> [PrintLocatedFailure] {
        let plateObjects = (document.objects ?? []).filter { $0.plateID == plate.id }
        let settings = (try? (plate.settings ?? projectDraft).validated()) ?? projectDraft
        var machine = settings.machine
        if let tool = plateObjects.first?.toolID { machine.selectedTool = tool }
        let validity = await disk.validity(plateID: plate.id, objects: plateObjects, machine: machine)
        let message = error.localizedDescription
        if let failure = error as? PrintLayoutFailure {
            return failure.objectIDs.map { PrintLocatedFailure(plateID: plate.id, objectIDs: [$0], message: message, revision: document.revision) }
        }
        let kinds: Set<PrintGeometryIssueKind>
        switch error as? PrintError {
        case .outsideBed: kinds = [.outsideBed, .belowBed]
        case .invalidMesh: kinds = [.unreadableMesh, .openEdges, .nonManifoldEdges, .inconsistentEdges]
        case .invalidSetting: kinds = [.mixedTools]
        default: kinds = []
        }
        var matched = validity.issues.filter { kinds.contains($0.kind) && !$0.objectIDs.isEmpty }
        if matched.isEmpty, error is NativePrintError || error as? PrintError == nil {
            // Engine failures arrive as text. When geometry checks already know
            // which meshes have blocking errors or suspect surfaces, name those
            // objects instead of blaming every object on the plate.
            let lowered = message.lowercased()
            let named = plateObjects.filter { $0.name.count >= 3 && lowered.contains($0.name.lowercased()) }.map(\.id)
            if !named.isEmpty {
                matched = [PrintGeometryIssue(plateID: plate.id, objectIDs: named, kind: .unreadableMesh, severity: .error)]
            } else if !validity.errors.isEmpty {
                matched = validity.errors
            } else if ["manifold", "open edge", "degenerate", "self-intersect", "surface", "mesh", "triangle", "vertex", "hole"]
                .contains(where: lowered.contains) {
                let priority: [PrintGeometryIssueKind] = [.nonManifoldEdges, .inconsistentEdges, .openEdges, .removableFaces]
                for kind in priority {
                    let suspects = validity.warnings.filter { $0.kind == kind && !$0.objectIDs.isEmpty }
                    if !suspects.isEmpty { matched = suspects; break }
                }
            }
        }
        if !matched.isEmpty {
            return matched.map { PrintLocatedFailure(plateID: plate.id, objectIDs: $0.objectIDs, message: message, revision: document.revision) }
        }
        return [PrintLocatedFailure(plateID: plate.id, objectIDs: plateObjects.map(\.id), message: message, revision: document.revision)]
    }

    /// Populated plates whose slice is missing, stale or damaged.
    var outdatedPopulatedPlates: [PrintPlateDocument] {
        populatedPlates.filter { plateSummaries[$0.id]?.resultIsCurrent != true }
    }

    /// Selection-scoped plan for the multi-plate review: the populated plates a
    /// selection slice will process (document order, never empty or deleted
    /// plates), the outdated subset, and how many selected ids were skipped.
    /// Unselected plates keep their settings and results.
    func slicePlan(for selection: Set<UUID>) -> PrintSliceSelection {
        let populated = populatedPlates.filter { selection.contains($0.id) }
        let outdated = populated.filter { plateSummaries[$0.id]?.resultIsCurrent != true }
        return PrintSliceSelection(populated: populated, outdated: outdated, skipped: selection.count - populated.count)
    }

    private nonisolated static func abortsBatchSlice(_ error: any Error) -> Bool {
        if error is CADPrintAttachmentError || error is PersonalContentError { return true }
        return (error as? PrintError) == .busy
    }

    func slice(allPlates: Bool = false, onlyOutdated: Bool = false, requestedPlates: Set<UUID>? = nil) {
        guard !retired, !isBusy, !isEditing else { return }
        guard !cadSourceNeedsUpdate else {
            diagnostic = CADPrintAttachmentError.stale.localizedDescription
            lastError = CADPrintAttachmentError.stale
            return
        }
        let active = populatedPlates.filter { $0.id == document.plateID }
        var queue = active + (allPlates ? populatedPlates.filter { $0.id != document.plateID } : [])
        if let requestedPlates { queue = slicePlan(for: requestedPlates).populated }
        if onlyOutdated { queue = queue.filter { plateSummaries[$0.id]?.resultIsCurrent != true } }
        guard !queue.isEmpty else {
            if onlyOutdated { diagnostic = nil; lastError = nil }
            return
        }
        isBusy = true; isCancelling = false; diagnostic = nil; lastError = nil; completed = false
        locatedFailures = []
        progress = 0; finishedPlates = 0; plateProgress = ""; progressTitle = ""
        let draft = draftSettings
        operation = Task { [self] in
            defer {
                isBusy = false; isCancelling = false; operation = nil; identity = nil
                if finishedPlates == queue.count && completed && queue.contains(where: { $0.id == document.plateID }) {
                    completedSliceRevision = document.revision
                }
            }
            do {
                let projectDraft = try draft.validated()
                var collected: [PrintLocatedFailure] = []
                var failures: [(plate: String, message: String)] = []
                var firstFailure: (any Error)?
                for (offset, plate) in queue.enumerated() {
                    try Task.checkCancellation()
                    plateProgress = "\(offset + 1)/\(queue.count) · \(plate.name)"
                    progressTitle = IDELanguageRunText.t("正在检查模型", "Checking models")
                    do {
                        try await slicePlate(plate, projectDraft: projectDraft, offset: offset, count: queue.count)
                        finishedPlates += 1
                    } catch {
                        if Task.isCancelled || (error as? PrintError) == .cancelled || Self.abortsBatchSlice(error) { throw error }
                        // One plate's geometry/settings failure must not block
                        // slicing the remaining plates; keep every located cause.
                        collected.append(contentsOf: await locateSliceFailures(for: error, on: plate, projectDraft: projectDraft))
                        failures.append((plate.name, error.localizedDescription))
                        if firstFailure == nil { firstFailure = error }
                    }
                    progress = Double(offset + 1) / Double(queue.count)
                }
                locatedFailures = collected
                if let firstFailure {
                    lastError = firstFailure
                    diagnostic = failures.map { queue.count > 1 ? "\($0.plate) · \($0.message)" : $0.message }
                        .joined(separator: "\n")
                }
            } catch {
                lastError = error
                if !Task.isCancelled, (error as? PrintError) != .cancelled {
                    diagnostic = (queue.count > 1 ? plateProgress + " · " : "") + error.localizedDescription
                }
            }
        }
    }

    /// Keep the editor on its selected plate. Each result is committed independently so
    /// a failure or cancellation cannot discard a previously completed plate.
    private func slicePlate(_ plate: PrintPlateDocument, projectDraft: PrintSettingsFile, offset: Int, count: Int) async throws {
        guard !cadSourceNeedsUpdate else { throw CADPrintAttachmentError.stale }
        let assigned = Set((document.objects ?? []).filter { $0.plateID == plate.id }.map(\.toolID))
        guard assigned.count == 1, let tool = assigned.first else {
            throw PrintError.invalidSetting(IDELanguageRunText.t("请将不同工具的模型分盘切片。", "Move objects that use different tools to separate plates."))
        }
        let settings = try (plate.settings ?? projectDraft).validated()
        var configured = settings.machine
        configured.selectedTool = tool
        var job = document
        job.preset = settings.preset; job.layerHeight = settings.layerHeight
        job.processSettings = settings.processSettings; job.machine = configured; job.plateID = plate.id
        let input = try await disk.slicingInput(job)
        try Task.checkCancellation()
        let isSelected = plate.id == document.plateID
        if offset == 0 {
            // Save the project draft without overwriting it with a plate override.
            var saved = document
            saved.preset = projectDraft.preset; saved.layerHeight = projectDraft.layerHeight
            saved.processSettings = projectDraft.processSettings; saved.machine = projectDraft.machine
            document = try await disk.commit(saved, expectedRevision: document.revision)
            discardUnsavedSettings()
            resultMatchesConfiguration = isSelected && plate.settings == nil && result != nil && document.resultFingerprint == input.fingerprint
        }
        try Task.checkCancellation()
        guard !cadSourceNeedsUpdate else { throw CADPrintAttachmentError.stale }
        let request = PrintRequest(identity: .init(projectID: id, plateID: plate.id, revision: document.revision), input: input)
        identity = request.identity
        progressTitle = IDELanguageRunText.t("正在分层", "Slicing layers")
        let artifact = try await Self.service.slice(request) { [weak self] update in
            await MainActor.run {
                guard let self, self.identity == update.identity, !self.isCancelling else { return }
                let preparing = update.stage == "prepare"
                if preparing { self.progressTitle = IDELanguageRunText.t("正在生成打印数据", "Preparing print data") }
                let fraction = (preparing ? 0.5 : 0) + 0.47 * update.fraction
                self.progress = max(self.progress, (Double(offset) + fraction) / Double(count))
            }
        }
        try Task.checkCancellation()
        guard !cadSourceNeedsUpdate else { throw CADPrintAttachmentError.stale }
        guard identity == artifact.identity, document.revision == request.identity.revision,
              artifact.inputFingerprint == input.fingerprint else { throw PrintError.staleResult }
        progressTitle = IDELanguageRunText.t("正在统计用量与工时", "Measuring material and time")
        let data = artifact.data, format = artifact.format
        let metrics = try await Task.detached(priority: .userInitiated) {
            try PrintSliceMetrics.measure(data: data, format: format)
        }.value
        try Task.checkCancellation()
        guard !cadSourceNeedsUpdate, document.revision == request.identity.revision else { throw PrintError.staleResult }
        progressTitle = IDELanguageRunText.t("正在保存", "Saving")
        document = try await disk.commit(document, expectedRevision: document.revision, asset: artifact.data,
            fileExtension: artifact.format == .gcode ? "gcode" : "ctb",
            plateResult: (plate.id, artifact.inputFingerprint, metrics))
        if isSelected {
            resultMatchesConfiguration = false
            storedResult = try await disk.resultURL(document)
            resultAssetDamaged = false
            completed = storedResult != nil; resultMatchesConfiguration = completed
        }
        try await refresh()
        guard !cadSourceNeedsUpdate else { throw CADPrintAttachmentError.stale }
    }

    func exportConfiguration() async -> URL? {
        do {
            guard !retired else { throw PersonalContentError.changedDocument }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let bytes = try encoder.encode(draftSettings.validated())
            guard bytes.count <= 512 * 1024 else { throw PrintError.sizeLimit }
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let url = disk.root.appendingPathComponent("print-configuration-\(digest).json")
            try bytes.write(to: url, options: .atomic)
            guard try Data(contentsOf: url) == bytes else { throw PrintError.invalidArtifact }
            diagnostic = nil
            return url
        } catch { diagnostic = error.localizedDescription; return nil }
    }
    func cancel() { guard isBusy else { return }; isCancelling = true; operation?.cancel() }
    /// Regenerate only the plates found missing, corrupt or outdated. The
    /// selected plate may be empty and must stay selected throughout.
    func regenerateForDelivery(_ plates: Set<UUID>) async throws {
        guard !retired, !isBusy, !isEditing, !hasUnsavedSettings else { throw PrintError.busy }
        guard !cadSourceNeedsUpdate else { throw CADPrintAttachmentError.stale }
        guard !plates.isEmpty, plates.isSubset(of: Set(populatedPlates.map(\.id))) else { throw PrintError.invalidMesh }
        slice(allPlates: true, requestedPlates: plates)
        guard let task = operation else { throw PrintError.invalidArtifact }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        if let lastError { throw lastError }
        guard finishedPlates == plates.count else { throw PrintError.invalidArtifact }
    }

    func sliceAndWait(allPlates: Bool = false, onlyOutdated: Bool = false, requestedPlates: Set<UUID>? = nil) async throws -> URL {
        guard !retired, !isBusy, !isEditing else { throw PrintError.busy }
        guard !cadSourceNeedsUpdate else { throw CADPrintAttachmentError.stale }
        let plan = requestedPlates.map { slicePlan(for: $0) }
        if let plan {
            guard !plan.populated.isEmpty else { throw PrintError.invalidMesh }
        } else {
            guard !objects.isEmpty else { throw PrintError.invalidMesh }
        }
        slice(allPlates: allPlates, onlyOutdated: onlyOutdated, requestedPlates: requestedPlates)
        if let task = operation {
            await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
        try Task.checkCancellation()
        if let lastError { throw lastError }
        if let plan {
            // The visible plate may be empty, unselected or already current. Return
            // a verified result from the request without changing the visible plate.
            let queued = onlyOutdated ? plan.outdated : plan.populated
            let revision = document.revision
            guard (queued.isEmpty || finishedPlates == queued.count),
                  let target = queued.first ?? plan.populated.first,
                  let plate = plates.first(where: { $0.id == target.id }),
                  plateSummaries[plate.id]?.resultIsCurrent == true,
                  let url = try await disk.resultURL(.init(projectID: id, plateID: plate.id, resultAsset: plate.resultAsset))
            else { throw PrintError.invalidArtifact }
            try Task.checkCancellation()
            guard !retired, document.revision == revision, !cadSourceNeedsUpdate else { throw PrintError.staleResult }
            return url
        }
        guard completed, let result else { throw PrintError.invalidArtifact }
        return result
    }

    /// Assistant-scoped single-plate slicing: queue exactly the requested
    /// plate, wait for the real slice and return its verified result URL.
    /// The visible plate is never selected or modified, so a partial project
    /// cannot gain or lose results outside the request. `onlyOutdated`
    /// reuses the recorded result when it is still current. This stays on
    /// the selection-scoped `sliceAndWait` path so revision checks, caller
    /// cancellation and content-hash verification match user-driven slicing.
    @MainActor func slicePlateAndWait(_ plateID: UUID, onlyOutdated: Bool) async throws -> URL {
        // Reject a wrong plate before any work starts; an existing but empty
        // plate surfaces the same invalidMesh error the batch path uses.
        guard plates.contains(where: { $0.id == plateID }) else { throw PrintError.invalidSetting("plate") }
        return try await sliceAndWait(allPlates: false, onlyOutdated: onlyOutdated, requestedPlates: [plateID])
    }

    /// Confirms a file produced by `slicePlateAndWait` is still the verified
    /// result of exactly `plateID` and that the project has not moved past
    /// `revision` (pass the revision captured when the result was produced).
    /// Any later edit, cancellation, stale CAD source, damaged bytes or a
    /// replaced/orphaned file fails closed before the assistant publishes.
    func verifyPlateResult(_ file: URL, plateID: UUID, revision: UInt64) async throws {
        try Task.checkCancellation()
        guard !retired else { throw PersonalContentError.changedDocument }
        guard document.revision == revision, !cadSourceNeedsUpdate else { throw PrintError.staleResult }
        guard let plate = plates.first(where: { $0.id == plateID }) else { throw PrintError.invalidSetting("plate") }
        // resultURL re-hashes the bytes on disk and rejects a missing or
        // corrupt asset; URL equality pins the exact recorded plate file.
        guard let verified = try await disk.resultURL(.init(projectID: id, plateID: plate.id, resultAsset: plate.resultAsset)),
              verified.standardizedFileURL == file.standardizedFileURL else { throw PrintError.invalidArtifact }
    }
    nonisolated static func bounds(_ mesh: PrintMesh) -> (low: [Double], high: [Double]) {
        var low = [Double](repeating: .infinity, count: 3), high = [Double](repeating: -.infinity, count: 3)
        for i in stride(from: 0, to: mesh.positions.count, by: 3) { for axis in 0..<3 { low[axis] = min(low[axis], Double(mesh.positions[i + axis])); high[axis] = max(high[axis], Double(mesh.positions[i + axis])) } }
        return (low, high)
    }
    nonisolated private static func transform(_ mesh: PrintMesh, _ edit: PrintMeshEdit) throws -> PrintMesh {
        var p = mesh.positions; let bounds = bounds(mesh), center = zip(bounds.low, bounds.high).map { Float(($0.0 + $0.1) / 2) }
        for i in stride(from: 0, to: p.count, by: 3) {
            switch edit {
            case .translate(let x, let y, let z):
                guard [x,y,z].allSatisfy({ $0.isFinite && abs($0) <= 10_000 }) else { throw PrintError.invalidSetting("position") }; p[i] += Float(x); p[i + 1] += Float(y); p[i + 2] += Float(z)
            case .scale(let scale):
                guard scale.isFinite, (0.001...1_000).contains(scale) else { throw PrintError.invalidSetting("scale") }
                for axis in 0..<3 { let anchor = axis == 2 ? Float(bounds.low[axis]) : center[axis]; p[i + axis] = anchor + (p[i + axis] - anchor) * Float(scale) }
            case .rotate(let axis, let degrees):
                guard (0..<3).contains(axis), degrees.isFinite, abs(degrees) <= 36_000 else { throw PrintError.invalidSetting("rotation") }
                let a = (axis + 1) % 3, b = (axis + 2) % 3, angle = Float(degrees * .pi / 180), x = p[i + a] - center[a], y = p[i + b] - center[b]
                p[i + a] = center[a] + x * cos(angle) - y * sin(angle); p[i + b] = center[b] + x * sin(angle) + y * cos(angle)
            case .center: p[i] -= center[0]; p[i + 1] -= center[1]
            case .dropToBed: p[i + 2] -= Float(bounds.low[2])
            }
        }
        if case .rotate = edit { let minimum = stride(from: 2, to: p.count, by: 3).map { p[$0] }.min() ?? 0; for i in stride(from: 2, to: p.count, by: 3) { p[i] -= minimum } }
        return try PrintMesh(positions: p)
    }
    nonisolated private static func cube(sizeMM: Double = 20) throws -> PrintMesh {
        guard sizeMM.isFinite, (0.01...2_000).contains(sizeMM) else { throw PrintError.invalidSetting("cube sizeMM") }
        let half = Float(sizeMM / 2), height = Float(sizeMM)
        let v: [[Float]] = [[-half,-half,0],[half,-half,0],[half,half,0],[-half,half,0],
            [-half,-half,height],[half,-half,height],[half,half,height],[-half,half,height]]
        let faces = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        return try PrintMesh(positions: faces.flatMap { $0.flatMap { v[$0] } })
    }
}
#endif
