//
//  MeshImportKit.swift
//  openshape3d
//
//  Mesh import for the formats a downloaded model actually comes in — glTF
//  (.glb / .gltf), USDZ, and OBJ with its MTL and textures, alone or inside a
//  zip. Every path lands in the same `ImportedPart`: a RenderMesh that keeps
//  its texture coordinates, plus a BodyMaterialSpec carrying the base colour
//  and, when the file has one, the encoded albedo image. Geometry that arrives
//  with a texture keeps its own vertex splits (a UV seam is a real seam), so
//  no welding happens here; untextured parts weld like an STL would.
//
//  Units: glTF is metres by specification and is scaled to the app's
//  millimetres (×1000); USD defaults to centimetres (×10) unless a text
//  layer declares `metersPerUnit`; OBJ is unitless and taken 1:1 — each
//  scale is a parameter so a caller with better knowledge can override it.
//

import Compression
import CoreGraphics
import Foundation
import ImageIO
import ModelIO
import UniformTypeIdentifiers
import simd

/// One body-to-be from an imported file.
nonisolated struct ImportedPart: Sendable {
    var name: String
    var mesh: RenderMesh
    var material: BodyMaterialSpec?

    /// Keep the body pivot and the reference check on exactly the same Float path.
    static func centeredForImport(_ part: ImportedPart) -> (RenderMesh, SIMD3<Float>) {
        var mesh = part.mesh
        let aabb = mesh.localAABB
        let center = (aabb.min + aabb.max) * 0.5
        for i in mesh.positions.indices { mesh.positions[i] -= center }
        return (mesh, center)
    }
}

nonisolated enum MeshImportError: Error, Equatable {
    case unsupportedFormat(String)
    case malformed(String)
    case empty
    /// The import was cancelled through the caller's cooperative token. No
    /// body, proposal or committed file exists for a cancelled import.
    case cancelled
    /// The asset's DECLARED expansion, triangle count or body count exceeds
    /// one of `MeshImportLimits`. The message states which budget and the
    /// concrete number so the UI can name the limitation truthfully.
    case overBudget(String)
}

// MARK: - One import's resource budget and cooperative cancellation

/// A cancellation signal every parser in one import polls. `CancellationToken`
/// in the App conforms to this through a one-line extension, so the kernel
/// package stays independent of FloeTools while the tool/UI token remains the
/// single authority.
public protocol MeshImportCancellationChecking: Sendable {
    nonisolated var isCancelled: Bool { get }
}

/// One import's cancellation token. It can observe an outer token (the
/// tool-task token) and also be cancelled by its own owner (a closing panel or
/// a cancelled Task), so both routes stop the same parse.
public nonisolated final class MeshImportCancellation: MeshImportCancellationChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let observed: (any MeshImportCancellationChecking)?

    public init(observed: (any MeshImportCancellationChecking)? = nil) {
        self.observed = observed
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    public nonisolated var isCancelled: Bool {
        if observed?.isCancelled == true { return true }
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// The ceilings one import may consume. The values reuse the App's existing
/// scene/archive policies instead of inventing a smaller per-format cap:
///   * triangles/parts are the presentation scene's own hard ceilings
///     (`CADPresentationLimits.maximumTrianglesPerScene` / `.maximumBodies`),
///     so an import never produces a document the viewport must drop;
///   * the expanded-byte/entry ceilings are the workspace archive engine's
///     `ArchiveLimits` defaults (256 MiB / 5,000 entries). FloeCADKit cannot
///     import FloeWorkspace, so the numbers are mirrored here and documented;
///     every App import uses `MeshImportLimits.standard`.
public nonisolated struct MeshImportLimits: Sendable, Equatable {
    public var maximumTriangles: Int
    public var maximumParts: Int
    public var maximumExpandedBytes: Int
    public var maximumArchiveEntries: Int

    public init(maximumTriangles: Int = 8_000_000,
                maximumParts: Int = 4_096,
                maximumExpandedBytes: Int = 256 * 1024 * 1024,
                maximumArchiveEntries: Int = 5_000) {
        self.maximumTriangles = maximumTriangles
        self.maximumParts = maximumParts
        self.maximumExpandedBytes = maximumExpandedBytes
        self.maximumArchiveEntries = maximumArchiveEntries
    }

    public static let standard = MeshImportLimits()
}

/// Test-only checkpoint emitted by a REAL parse under an installed probe.
/// Production leaves `MeshImportKit.testParseCheckpoint` nil and pays nothing.
nonisolated struct MeshImportCheckpoint: Sendable {
    let phase: String
    let fileName: String
    let ranOnMainThread: Bool
    let chargedBytes: Int
    let triangles: Int
}

/// Mutable accounting for one import. Every parser charges the allocation it
/// is about to make BEFORE growing an array or inflating a buffer, so a
/// declared expansion bomb is refused without first allocating it. The
/// counters are logical decoded bytes (not RSS); the App measures the real
/// process footprint separately.
nonisolated final class MeshImportBudget {
    let limits: MeshImportLimits
    let cancellation: (any MeshImportCancellationChecking)?
    let fileName: String
    private(set) var chargedBytes = 0
    private(set) var triangles = 0
    private(set) var parts = 0
    private(set) var entries = 0
    private var firedTestPhases: Set<String> = []

    init(limits: MeshImportLimits,
         cancellation: (any MeshImportCancellationChecking)?,
         fileName: String) {
        self.limits = limits
        self.cancellation = cancellation
        self.fileName = fileName
    }

    /// A default argument instance for direct/legacy importer calls. The
    /// production entry points always pass the import's real budget.
    static func fresh(fileName: String = "import") -> MeshImportBudget {
        MeshImportBudget(limits: .standard, cancellation: nil, fileName: fileName)
    }

    var isCancelled: Bool { cancellation?.isCancelled == true }

    func checkCancellation() throws {
        if isCancelled { throw MeshImportError.cancelled }
    }

    /// Charges an allocation that is about to happen. Cancellation is checked
    /// on the same path, so a cancelled import stops before the allocation.
    func charge(_ bytes: Int, _ what: @autoclosure () -> String) throws {
        try checkCancellation()
        guard bytes >= 0 else {
            throw MeshImportError.malformed("\(fileName): \(what()) declared a negative size")
        }
        let (sum, overflow) = chargedBytes.addingReportingOverflow(bytes)
        guard !overflow, sum <= limits.maximumExpandedBytes else {
            let required = bytes / (1024 * 1024)
            let limit = limits.maximumExpandedBytes / (1024 * 1024)
            throw MeshImportError.overBudget(
                "\(what()) needs \(required) MiB more, over the \(limit) MiB import budget")
        }
        chargedBytes = sum
        checkpoint(phase: "charge")
        // A test gate may have blocked above; a cancellation that arrived
        // while it was held still refuses BEFORE the caller allocates.
        try checkCancellation()
    }

    func addTriangles(_ count: Int) throws {
        try checkCancellation()
        guard count >= 0 else {
            throw MeshImportError.malformed("\(fileName): negative triangle count")
        }
        let (sum, overflow) = triangles.addingReportingOverflow(count)
        guard !overflow, sum <= limits.maximumTriangles else {
            let required = count
            throw MeshImportError.overBudget(
                "the file needs \(required) more triangles, over the \(limits.maximumTriangles)-triangle import budget")
        }
        triangles = sum
    }

    func addPart(_ name: String) throws {
        try checkCancellation()
        parts += 1
        guard parts <= limits.maximumParts else {
            throw MeshImportError.overBudget(
                "the file has more than \(limits.maximumParts) parts (at '\(name)')")
        }
    }

    func addEntry(_ name: String) throws {
        try checkCancellation()
        entries += 1
        guard entries <= limits.maximumArchiveEntries else {
            throw MeshImportError.overBudget(
                "the archive has more than \(limits.maximumArchiveEntries) entries (at '\(name)')")
        }
    }

    /// Fires the installed test probe at most once per import, on the thread
    /// that is doing the real parse. Never installed in production.
    func checkpoint(phase: String) {
        guard !firedTestPhases.contains(phase),
              let probe = MeshImportKit.testParseCheckpoint else { return }
        firedTestPhases.insert(phase)
        probe(MeshImportCheckpoint(phase: phase,
                                   fileName: fileName,
                                   ranOnMainThread: Thread.isMainThread,
                                   chargedBytes: chargedBytes,
                                   triangles: triangles))
    }
}

/// A length unit a mesh file may have been authored in (Shapr3D's import
/// prompt offers the same five).
nonisolated enum MeshImportUnit: String, CaseIterable, Identifiable, Sendable {
    case millimetres, centimetres, metres, inches, feet

    var id: String { rawValue }

    var millimetresPerUnit: Double {
        switch self {
        case .millimetres: return 1
        case .centimetres: return 10
        case .metres: return 1000
        case .inches: return 25.4
        case .feet: return 304.8
        }
    }

    var label: String {
        switch self {
        case .millimetres: return FloeCADStrings.text("cad.import.unit.mm", "Millimetres")
        case .centimetres: return FloeCADStrings.text("cad.import.unit.cm", "Centimetres")
        case .metres: return FloeCADStrings.text("cad.import.unit.m", "Metres")
        case .inches: return FloeCADStrings.text("cad.import.unit.in", "Inches")
        case .feet: return FloeCADStrings.text("cad.import.unit.ft", "Feet")
        }
    }

    var abbreviation: String {
        switch self {
        case .millimetres: return "mm"
        case .centimetres: return "cm"
        case .metres: return "m"
        case .inches: return "in"
        case .feet: return "ft"
        }
    }

    /// The unit whose scale is closest (in ratio) to `scale` mm per unit.
    static func nearest(toScale scale: Double) -> MeshImportUnit {
        guard scale > 0, scale.isFinite else { return .millimetres }
        return allCases.min { abs(log($0.millimetresPerUnit / scale)) < abs(log($1.millimetresPerUnit / scale)) }!
    }

    /// "mm", "cm", "m", "in", "ft" and the usual spellings.
    static func parse(_ text: String) -> MeshImportUnit? {
        switch text.trimmingCharacters(in: .whitespaces).lowercased() {
        case "mm", "millimetre", "millimetres", "millimeter", "millimeters": return .millimetres
        case "cm", "centimetre", "centimetres", "centimeter", "centimeters": return .centimetres
        case "m", "metre", "metres", "meter", "meters": return .metres
        case "in", "inch", "inches", "\"": return .inches
        case "ft", "foot", "feet", "'": return .feet
        default: return nil
        }
    }
}

/// A parsed mesh file BEFORE units are applied: the parts in the file's own
/// units, what the format declares (if anything), and the guess a silent
/// import would make. The import prompt shows the model's size under each
/// unit from this; `MeshImportKit.scaled` applies the choice.
nonisolated struct MeshImportProbe: Identifiable, Sendable {
    let id = UUID()
    let fileName: String
    /// "OBJ", "STL", "glTF", "GLB", "USDZ", "Blender" — for the prompt's note.
    let format: String
    /// Parts in the FILE's units (unscaled).
    let parts: [ImportedPart]
    /// Bounding-box size in file units.
    let rawExtent: SIMD3<Float>
    let triangleCount: Int
    /// Millimetres per file unit a silent import applies: the declared unit
    /// for glTF/USD/Blender, the size heuristic for OBJ and STL.
    let detectedScale: Double
    /// The format records its unit (glTF, USD, Blender); false for OBJ/STL.
    let unitIsDeclared: Bool
    var coverage: CADMeshImportCoverage? = nil

    /// The prompt's preselection: the unit nearest `detectedScale`.
    var detectedUnit: MeshImportUnit { MeshImportUnit.nearest(toScale: detectedScale) }

    func extentMillimetres(for unit: MeshImportUnit) -> SIMD3<Double> {
        SIMD3<Double>(rawExtent) * unit.millimetresPerUnit
    }

    /// "4.75 × 1.96 × 2.69 m" or "47.00 × 47.00 × 47.00 mm": metres once the
    /// longest side reaches a metre, millimetres otherwise, two decimals.
    func sizeDescription(for unit: MeshImportUnit) -> String {
        let mm = extentMillimetres(for: unit)
        let longest = max(mm.x, mm.y, mm.z)
        let (divisor, suffix) = longest >= 1000 ? (1000.0, "m") : (1.0, "mm")
        return String(format: "%.2f × %.2f × %.2f %@",
                      mm.x / divisor, mm.y / divisor, mm.z / divisor, suffix)
    }

    /// One sentence for the prompt about how sure the detection is.
    var unitNote: String {
        if unitIsDeclared {
            return FloeCADStrings.text("cad.import.declaredNote", "The file records its unit. Confirm it matches the source.")
        }
        return FloeCADStrings.text("cad.import.undeclaredNote", "The file has no declared unit. Choose the unit used by its author; the detected size is a hint.")
    }
}

nonisolated enum MeshImportKit {
    /// Test-only seam: receives one checkpoint from a real parse (start and
    /// the first large charge) when a test installs it. Never set in
    /// production; the production path then takes no branch.
    nonisolated(unsafe) static var testParseCheckpoint: (@Sendable (MeshImportCheckpoint) -> Void)?

    /// Test-only seam for the exact-format (STEP/IGES) import path: called
    /// after each body has been PREPARED but before the single commit, so a
    /// test can cancel deterministically and prove no partial bodies remain.
    /// In the off-main E31-R2 path this fires on the parse worker; the legacy
    /// synchronous `nativeImportData` runs it on the MainActor. Never set in
    /// production.
    nonisolated(unsafe) static var testImportBodyCheckpoint: (@Sendable (Int) -> Void)?

    /// Parts from `data` named `fileName`, in millimetres. `siblings` are
    /// other files that travelled with it (a zip's entries, keyed by their
    /// path inside the archive), where an OBJ's .mtl and textures or a
    /// .gltf's buffers live. `unitScale` (mm per file unit) overrides the
    /// detected unit — the import prompt's choice, or the bridge's `units`.
    static func parts(from data: Data, fileName: String,
                      siblings: [String: Data] = [:],
                      unitScale: Double? = nil,
                      limits: MeshImportLimits = .standard,
                      cancellation: (any MeshImportCancellationChecking)? = nil)
        throws -> [ImportedPart] {
        let probe = try probe(data: data, fileName: fileName, siblings: siblings,
                              limits: limits, cancellation: cancellation)
        try requireSelectedUnits(probe, selectedScale: unitScale)
        return scaled(probe.parts, by: unitScale ?? probe.detectedScale)
    }

    /// A binary USD layer may declare units that Model I/O does not expose.
    /// Unknown is not the same as the USD default: keep the ordinary preview
    /// and unit picker, but require a choice before a silent/tool import.
    static func requireSelectedUnits(_ probe: MeshImportProbe, selectedScale: Double?, required: Bool = false) throws {
        if selectedScale == nil, !probe.unitIsDeclared,
           required || probe.format == "USD" || probe.format == "USDZ" {
            throw CADDocumentError(code: "import_units_required",
                message: FloeCADStrings.text("cad.import.chooseUnit",
                    "Choose the file’s unit before importing."))
        }
    }

    /// Parse without applying units (see `MeshImportProbe`).
    static func probe(data: Data, fileName: String,
                      siblings: [String: Data] = [:],
                      limits: MeshImportLimits = .standard,
                      cancellation: (any MeshImportCancellationChecking)? = nil)
        throws -> MeshImportProbe {
        let budget = MeshImportBudget(limits: limits, cancellation: cancellation,
                                      fileName: (fileName as NSString).lastPathComponent)
        try budget.checkCancellation()
        return try probe(data: data, fileName: fileName, siblings: siblings, budget: budget)
    }

    /// Shared parse with an existing budget, so a zip's payload does not get a
    /// second allowance and the whole import is charged once.
    static func probe(data: Data, fileName: String,
                      siblings: [String: Data],
                      budget: MeshImportBudget) throws -> MeshImportProbe {
        try budget.checkCancellation()
        budget.checkpoint(phase: "start")
        let ext = (fileName as NSString).pathExtension.lowercased()
        let siblings = try CADImportResources.rebased(siblings, primary: fileName)
        var coverage = try CADMeshImportCoverage.inspect(data: data, fileName: fileName, resources: siblings)
        try coverage.requireCompleteResources()
        let parts: [ImportedPart]
        let declaredScale: Double?
        let format: String
        switch ext {
        case "glb", "gltf":
            parts = try GLTFImporter.parts(from: data, isBinary: ext == "glb",
                                           siblings: siblings, unitScale: 1, budget: budget)
            declaredScale = 1000   // glTF is metres by specification
            format = ext == "glb" ? "GLB" : "glTF"
        case "usdz", "usd", "usda", "usdc":
            // The container's declared expansion is refused BEFORE Model I/O
            // expands it; the unit probe is a bounded second read.
            parts = try USDImporter.parts(from: data, fileName: fileName, unitScale: 1,
                                          budget: budget)
            declaredScale = try USDImporter.unitScale(of: data, ext: ext)
            format = ext == "usdz" ? "USDZ" : "USD"
        case "obj":
            parts = try OBJTexturedImporter.parts(from: data, siblings: siblings, unitScale: 1,
                                                  budget: budget)
            declaredScale = nil
            format = "OBJ"
        case "stl":
            let mesh: RenderMesh
            do { mesh = try STLImporter.importSTL(data, budget: budget) }
            catch let error as MeshImportError {
                switch error {
                case .cancelled, .overBudget: throw error
                default: throw MeshImportError.malformed("not a valid STL file")
                }
            } catch {
                throw MeshImportError.malformed("not a valid STL file")
            }
            let stem = ((fileName as NSString).lastPathComponent as NSString).deletingPathExtension
            try budget.addPart(stem.isEmpty ? "Part" : stem)
            parts = [ImportedPart(name: stem.isEmpty ? "Part" : stem, mesh: mesh, material: nil)]
            declaredScale = nil
            format = "STL"
        case "blend":
            parts = try BlendImporter.parts(from: data, siblings: siblings, unitScale: 1,
                                            budget: budget)
            declaredScale = 1000   // Blender scenes are metres at unit scale 1
            format = "Blender"
        case "zip":
            let entries = try ZipReader.entries(in: data, budget: budget)
            // The archive's payload file, by preference: a self-contained
            // scene first, then the OBJ (its MTL/textures ride as siblings).
            let order = ["glb", "gltf", "usdz", "usd", "usda", "usdc", "obj", "blend", "stl"]
            let candidates = entries.filter {
                order.contains(($0.key as NSString).pathExtension.lowercased())
                    && !($0.key as NSString).lastPathComponent.hasPrefix(".")
            }.sorted { $0.key < $1.key }
            guard candidates.count <= 1 else {
                throw CADDocumentError(code: "ambiguous_import_group",
                    message: "The ZIP contains several model roots: \(candidates.map(\.key).joined(separator: ", ")). Select one complete model group; nothing was imported.")
            }
            for wanted in order {
                if let (path, bytes) = candidates.first(where: {
                    ($0.key as NSString).pathExtension.lowercased() == wanted
                }) {
                    // Bodies take the ARCHIVE's name, not the payload's
                    // ("Untitled_Scan…", not "textured_output").
                    let inner = try probe(data: bytes, fileName: path, siblings: entries,
                                          budget: budget)
                    var innerCoverage = inner.coverage
                    innerCoverage?.fileName = (fileName as NSString).lastPathComponent
                    innerCoverage?.sourceSHA256 = CADImportResources.sha256(data)
                    return MeshImportProbe(
                        fileName: (fileName as NSString).lastPathComponent, format: inner.format,
                        parts: inner.parts, rawExtent: inner.rawExtent,
                        triangleCount: inner.triangleCount, detectedScale: inner.detectedScale,
                        unitIsDeclared: inner.unitIsDeclared, coverage: innerCoverage)
                }
            }
            throw MeshImportError.unsupportedFormat("zip without a .glb, .gltf, .usdz, .obj, .blend or .stl inside")
        default:
            throw MeshImportError.unsupportedFormat(ext)
        }
        try budget.checkCancellation()
        let live = parts.filter { $0.mesh.indices.count >= 3 }
        try CADMeshImportService.validateParts(live)
        guard let extent = overallExtentVector(of: live) else { throw MeshImportError.empty }
        let longest = Double(max(extent.x, extent.y, extent.z))
        // No unit in OBJ/STL: a whole model under 10 units across is metres
        // (a LiDAR room scan is 3–8 m; a 4.7 m scan came in as a 4.7 mm
        // object while this threshold was 2). The prompt lets the user
        // overrule the guess before anything is built.
        let detected = declaredScale ?? ((longest > 0 && longest < 10) ? 1000 : 1)
        coverage.actualPartCount = live.count
        coverage.actualTriangleCount = live.reduce(0) { $0 + $1.mesh.triangleCount }
        return MeshImportProbe(
            fileName: (fileName as NSString).lastPathComponent, format: format, parts: live,
            rawExtent: extent, triangleCount: live.reduce(0) { $0 + $1.mesh.triangleCount },
            detectedScale: detected, unitIsDeclared: declaredScale != nil, coverage: coverage)
    }

    /// Every part's positions multiplied by `factor` (mm per file unit).
    static func scaled(_ parts: [ImportedPart], by factor: Double) -> [ImportedPart] {
        guard factor != 1 else { return parts }
        let f = Float(factor)
        return parts.map { part in
            var scaled = part
            for i in scaled.mesh.positions.indices { scaled.mesh.positions[i] *= f }
            return scaled
        }
    }

    /// Bounding-box size of every part combined, in the parts' units.
    static func overallExtentVector(of parts: [ImportedPart]) -> SIMD3<Float>? {
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for part in parts where !part.mesh.positions.isEmpty {
            let aabb = part.mesh.localAABB
            lo = simd_min(lo, aabb.min); hi = simd_max(hi, aabb.max)
        }
        guard lo.x.isFinite else { return nil }
        return hi - lo
    }

    /// The longest side of every part's combined bounding box.
    static func overallExtent(of parts: [ImportedPart]) -> Float? {
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for part in parts where !part.mesh.positions.isEmpty {
            let aabb = part.mesh.localAABB
            lo = simd_min(lo, aabb.min); hi = simd_max(hi, aabb.max)
        }
        guard lo.x.isFinite else { return nil }
        return (hi - lo).max()
    }

    /// Files that sit beside `url` (and one folder down, for textures/), for
    /// callers that can read the directory — the DEBUG bridge, or a file
    /// opened in place on the Mac. An OBJ's .mtl and images, a .gltf's .bin,
    /// a .blend's unpacked textures all live there.
    static func folderSiblings(of url: URL, limitBytes: Int = 256 << 20) -> [String: Data] {
        let dir = url.deletingLastPathComponent()
        let fm = FileManager.default
        guard let top = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else { return [:] }
        var out: [String: Data] = [:]
        var budget = limitBytes
        func add(_ file: URL, key: String) {
            guard file != url, let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                  size <= budget, let data = try? Data(contentsOf: file) else { return }
            budget -= size
            out[key] = data
        }
        for entry in top {
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                for inner in (try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
                    add(inner, key: "\(entry.lastPathComponent)/\(inner.lastPathComponent)")
                }
            } else {
                add(entry, key: entry.lastPathComponent)
            }
        }
        return out
    }

    /// Case-insensitive lookup of a referenced file among the siblings, by
    /// full relative path first, then by bare file name.
    static func sibling(_ reference: String, in siblings: [String: Data]) -> Data? {
        guard let key = CADImportResources.name(reference) else { return nil }
        if let bytes = siblings[key] { return bytes }
        let matches = siblings.filter { CADImportResources.name($0.key) == key }
        return matches.count == 1 ? matches.first?.value : nil
    }

    /// Smooth per-vertex normals from the triangle list, for files that ship
    /// none. Area-weighted, so large faces dominate their shared vertices.
    static func computedNormals(positions: [SIMD3<Float>], indices: [UInt32]) -> [SIMD3<Float>] {
        var normals = [SIMD3<Float>](repeating: .zero, count: positions.count)
        var i = 0
        while i + 2 < indices.count {
            let a = Int(indices[i]), b = Int(indices[i + 1]), c = Int(indices[i + 2])
            i += 3
            guard a < positions.count, b < positions.count, c < positions.count else { continue }
            let n = simd_cross(positions[b] - positions[a], positions[c] - positions[a])
            normals[a] += n; normals[b] += n; normals[c] += n
        }
        return normals.map { simd_length($0) > 1e-12 ? simd_normalize($0) : SIMD3(0, 1, 0) }
    }

    /// PNG bytes for a CGImage (how ModelIO's decoded textures are stored).
    static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

// MARK: - Zip (stored + deflate, enough for model archives)

nonisolated enum ZipReader {
    /// Every file entry, keyed by its path inside the archive.
    ///
    /// The DECLARED uncompressed size is charged against the import budget
    /// before a buffer of that size is allocated, so an expansion bomb is
    /// refused without ever materialising it. Entry count and the running
    /// total are bounded by `MeshImportLimits`; cancellation is polled on the
    /// same path.
    static func entries(in data: Data, budget: MeshImportBudget = MeshImportBudget.fresh(fileName: "zip")) throws -> [String: Data] {
        var out: [String: Data] = [:]
        // Walk local file headers (PK\3\4) from the front — model archives
        // are small and simple; the central directory would add nothing but
        // the ability to skip data descriptors, which these files rarely use.
        var offset = 0
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int {
            Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
        }
        // Sizes may be deferred to a data descriptor (flag bit 3); read them
        // from the central directory in that case.
        let central = centralSizes(bytes)
        while offset + 30 <= bytes.count, u32(offset) == 0x04034b50 {
            try budget.checkCancellation()
            let flags = u16(offset + 6)
            let method = u16(offset + 8)
            var compressed = u32(offset + 18)
            var uncompressed = u32(offset + 22)
            let nameLength = u16(offset + 26)
            let extraLength = u16(offset + 28)
            let nameStart = offset + 30
            guard nameStart + nameLength <= bytes.count else { throw MeshImportError.malformed("zip: truncated name") }
            let name = String(decoding: bytes[nameStart..<nameStart + nameLength], as: UTF8.self)
            let dataStart = nameStart + nameLength + extraLength
            if flags & 0x08 != 0, let sizes = central[name] {
                compressed = sizes.compressed; uncompressed = sizes.uncompressed
            }
            // A central record may declare a different uncompressed size than
            // the local header; use the larger so neither can understate the
            // expansion this archive asks for.
            if let sizes = central[name], sizes.uncompressed > uncompressed {
                uncompressed = sizes.uncompressed
            }
            guard dataStart + compressed <= bytes.count else { throw MeshImportError.malformed("zip: truncated entry \(name)") }
            try budget.addEntry(name)
            if !name.hasSuffix("/") {
                switch method {
                case 0:
                    // Stored entries expand to their declared size, too.
                    try budget.charge(uncompressed, "zip entry '\(name)'")
                    guard compressed <= bytes.count - dataStart else {
                        throw MeshImportError.malformed("zip: truncated entry \(name)")
                    }
                    out[name] = Data(bytes[dataStart..<dataStart + compressed])
                case 8:
                    try budget.charge(uncompressed, "zip entry '\(name)'")
                    out[name] = try inflate(Data(bytes[dataStart..<dataStart + compressed]),
                                            expected: uncompressed,
                                            maximum: budget.limits.maximumExpandedBytes)
                default: throw MeshImportError.malformed("zip: unsupported compression \(method) for \(name)")
                }
            }
            offset = dataStart + compressed
            if flags & 0x08 != 0 { offset += 16 } // data descriptor (with signature)
        }
        guard !out.isEmpty else { throw MeshImportError.malformed("zip: no entries") }
        return out
    }

    /// Metadata-only declared-size check for a container another reader will
    /// expand itself (USDZ through Model I/O). It charges the same budget
    /// without inflating anything, so an oversized archive is refused before
    /// the framework allocates its own buffers.
    static func chargeDeclaredSizes(in data: Data, budget: MeshImportBudget) throws {
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int {
            Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
        }
        guard bytes.count >= 22 else { return }
        let central = centralSizes(bytes)
        var offset = 0
        var seen = 0
        while offset + 30 <= bytes.count, u32(offset) == 0x04034b50 {
            try budget.checkCancellation()
            let flags = u16(offset + 6)
            let nameLength = u16(offset + 26)
            let extraLength = u16(offset + 28)
            var compressed = u32(offset + 18)
            var uncompressed = u32(offset + 22)
            let nameStart = offset + 30
            guard nameStart + nameLength <= bytes.count else { throw MeshImportError.malformed("zip: truncated name") }
            let name = String(decoding: bytes[nameStart..<nameStart + nameLength], as: UTF8.self)
            if flags & 0x08 != 0, let sizes = central[name] {
                compressed = sizes.compressed; uncompressed = sizes.uncompressed
            }
            if let sizes = central[name], sizes.uncompressed > uncompressed {
                uncompressed = sizes.uncompressed
            }
            let dataStart = nameStart + nameLength + extraLength
            guard dataStart + compressed <= bytes.count else { throw MeshImportError.malformed("zip: truncated entry \(name)") }
            if !name.hasSuffix("/") {
                try budget.addEntry(name)
                try budget.charge(uncompressed, "archive entry '\(name)'")
                seen += 1
            }
            offset = dataStart + compressed
            if flags & 0x08 != 0 { offset += 16 }
        }
        if seen == 0 { throw MeshImportError.malformed("zip: no entries") }
    }

    private static func centralSizes(_ bytes: [UInt8]) -> [String: (compressed: Int, uncompressed: Int)] {
        var sizes: [String: (Int, Int)] = [:]
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int {
            Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
        }
        // End-of-central-directory record: scan back for PK\5\6.
        var eocd = bytes.count - 22
        while eocd >= 0, !(bytes.count >= eocd + 4 && u32(eocd) == 0x06054b50) { eocd -= 1 }
        guard eocd >= 0 else { return sizes }
        var p = u32(eocd + 16)
        while p + 46 <= bytes.count, u32(p) == 0x02014b50 {
            let compressed = u32(p + 20), uncompressed = u32(p + 24)
            let n = u16(p + 28), e = u16(p + 30), c = u16(p + 32)
            guard p + 46 + n <= bytes.count else { break }
            let name = String(decoding: bytes[p + 46..<p + 46 + n], as: UTF8.self)
            sizes[name] = (compressed, uncompressed)
            p += 46 + n + e + c
        }
        return sizes
    }

    private static func inflate(_ data: Data, expected: Int, maximum: Int) throws -> Data {
        // Defense in depth: refuse a declared expansion before allocating the
        // destination even if a caller forgot to charge it first.
        guard expected >= 0, expected <= maximum else {
            let limit = maximum / (1024 * 1024)
            throw MeshImportError.overBudget(
                "an archive entry declares \(expected / (1024 * 1024)) MiB, over the \(limit) MiB import budget")
        }
        let capacity = max(expected, 1)
        var out = Data(count: capacity)
        let produced = out.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                compression_decode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard produced > 0 else { throw MeshImportError.malformed("zip: inflate failed") }
        out.count = produced
        return out
    }
}

// MARK: - glTF 2.0 (.glb and .gltf)

nonisolated enum GLTFImporter {
    private static let magic: UInt32 = 0x46546C67
    private static let jsonChunk: UInt32 = 0x4E4F534A
    private static let binChunk: UInt32 = 0x004E4942

    private static func textureMetadata(
        slot: MaterialTextureSlot, data: Data,
        orientation: MaterialTextureOrientation = .topLeft
    ) -> CADMaterialTextureMetadata {
        let mime = MaterialImageSniffer.mimeType(of: data) ?? "image/png"
        return CADMaterialTextureMetadata(
            assetID: UUID(), slot: slot, mimeType: mime,
            colorSpace: slot == .baseColor || slot == .emissive ? .srgb : .linear,
            orientation: orientation,
            sha256: CADMaterialTexture.digest(data),
            byteCount: data.count)
    }

    /// glTF texture info is an index plus optional KHR_texture_transform. The
    /// exporter writes a pure V flip for a bottom-up authored map; recognise
    /// exactly that and report anything else as top-left (unsupported
    /// rotation/scale transforms are not guessed at).
    private static func textureOrientation(_ info: [String: Any])
        -> MaterialTextureOrientation {
        guard let extensions = info["extensions"] as? [String: Any],
              let transform = extensions["KHR_texture_transform"] as? [String: Any],
              let scale = transform["scale"] as? [Double], scale.count == 2,
              let offset = transform["offset"] as? [Double], offset.count == 2,
              abs(scale[0] - 1) < 1e-9,
              abs(scale[1] + 1) < 1e-9,
              abs(offset[0]) < 1e-9,
              abs(offset[1] - 1) < 1e-9 else { return .topLeft }
        return .bottomLeft
    }

    /// Decode one image with the same bounds as the viewport texture cache
    /// (4096×4096 / 64 MiB RGBA), checked from ImageIO's metadata BEFORE a
    /// CGImage is allocated. Returns straight-alpha, top-left RGBA code
    /// values so channel data is not altered by premultiplication.
    private static func decodedRGBA(_ data: Data)
        -> (width: Int, height: Int, pixels: [UInt8])? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0,
              width <= CADImagePackingLimits.maximumDimension,
              height <= CADImagePackingLimits.maximumDimension,
              width * height <= CADImagePackingLimits.maximumPixelCount,
              width * height * 4 <= CADImagePackingLimits.maximumDecodedBytes,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width > 0, image.height > 0,
              image.width <= CADImagePackingLimits.maximumDimension,
              image.height <= CADImagePackingLimits.maximumDimension,
              image.width * image.height <= CADImagePackingLimits.maximumPixelCount,
              image.width * image.height * 4 <= CADImagePackingLimits.maximumDecodedBytes else {
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var drew = false
        bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            drew = true
        }
        guard drew else { return nil }
        var pixel = 0
        while pixel < bytes.count {
            let alpha = Int(bytes[pixel + 3])
            if alpha == 0 {
                bytes[pixel] = 0
                bytes[pixel + 1] = 0
                bytes[pixel + 2] = 0
            } else if alpha < 255 {
                for channel in 0..<3 {
                    let value = Int(bytes[pixel + channel]) * 255
                    bytes[pixel + channel] = UInt8(min(255, (value + alpha / 2) / alpha))
                }
            }
            pixel += 4
        }
        return (width, height, bytes)
    }

    /// Split a glTF packed metallic-roughness image's G (roughness) or B
    /// (metallic) channel into an opaque grayscale PNG. The renderer and the
    /// exporter both read scalar maps as luminance, so this keeps the
    /// round-trip value exact instead of assigning the packed image to both
    /// slots (which would read the same luminance twice).
    private static func channelPNG(_ data: Data, channel: Int) -> Data? {
        guard channel == 1 || channel == 2,
              let decoded = decodedRGBA(data) else { return nil }
        let pixelCount = decoded.width * decoded.height
        var pixels = [UInt8](repeating: 255, count: pixelCount * 4)
        for pixel in 0..<pixelCount {
            let value = decoded.pixels[pixel * 4 + channel]
            pixels[pixel * 4] = value
            pixels[pixel * 4 + 1] = value
            pixels[pixel * 4 + 2] = value
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(
                width: decoded.width, height: decoded.height,
                bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: decoded.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue:
                    CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent) else { return nil }
        return MeshImportKit.pngData(image)
    }

    static func parts(from data: Data, isBinary: Bool, siblings: [String: Data],
                      unitScale: Double, budget: MeshImportBudget = MeshImportBudget.fresh(fileName: "gltf")) throws -> [ImportedPart] {
        var json: [String: Any]
        var binaryBuffer: Data?
        if isBinary {
            guard data.count >= 20 else { throw MeshImportError.malformed("glb: too short") }
            func u32(_ at: Int) -> UInt32 {
                data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt32.self) }
            }
            guard u32(0) == magic else { throw MeshImportError.malformed("glb: bad magic") }
            var offset = 12
            var jsonData: Data?
            while offset + 8 <= data.count {
                let length = Int(u32(offset)), type = u32(offset + 4)
                let start = offset + 8
                guard start + length <= data.count else { throw MeshImportError.malformed("glb: truncated chunk") }
                let chunk = data.subdata(in: start..<start + length)
                if type == jsonChunk { jsonData = chunk } else if type == binChunk { binaryBuffer = chunk }
                offset = start + length
            }
            guard let jsonData,
                  let parsed = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                throw MeshImportError.malformed("glb: no JSON chunk")
            }
            json = parsed
        } else {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw MeshImportError.malformed("gltf: not a JSON object")
            }
            json = parsed
        }

        // Old Floe GLBs (generator "openshape3d") wrote model millimetres into
        // a glTF header that the spec defines as metres. Treat those legacy
        // bytes as needing an extra 0.001 so importing them with the normal
        // 1000 mm/m factor recovers the original millimetres. New FloeCAD
        // exports carry the root mm->m transform and need no legacy factor.
        let generator = ((json["asset"] as? [String: Any])?["generator"] as? String) ?? ""
        let legacyMillimetreConversion: Double = generator == "openshape3d" ? 0.001 : 1

        // Buffers: the GLB's BIN chunk, data: URIs, or files that came along.
        var buffers: [Data] = []
        for (i, entry) in ((json["buffers"] as? [[String: Any]]) ?? []).enumerated() {
            if let uri = entry["uri"] as? String {
                if let bytes = decodeDataURI(uri) ?? MeshImportKit.sibling(uri, in: siblings) {
                    buffers.append(bytes)
                } else {
                    throw MeshImportError.malformed("gltf: buffer \(i) '\(uri)' is not in the import")
                }
            } else if i == 0, let binaryBuffer {
                buffers.append(binaryBuffer)
            } else {
                throw MeshImportError.malformed("gltf: buffer \(i) has no data")
            }
        }
        let views = (json["bufferViews"] as? [[String: Any]]) ?? []
        let accessors = (json["accessors"] as? [[String: Any]]) ?? []
        let materials = (json["materials"] as? [[String: Any]]) ?? []
        let textures = (json["textures"] as? [[String: Any]]) ?? []
        let images = (json["images"] as? [[String: Any]]) ?? []
        let meshes = (json["meshes"] as? [[String: Any]]) ?? []
        let nodes = (json["nodes"] as? [[String: Any]]) ?? []

        func viewBytes(_ index: Int) throws -> (Data, stride: Int) {
            guard index >= 0, index < views.count else { throw MeshImportError.malformed("gltf: bufferView \(index)") }
            let view = views[index]
            let b = view["buffer"] as? Int ?? 0
            guard b >= 0, b < buffers.count else { throw MeshImportError.malformed("gltf: buffer \(b)") }
            let offset = view["byteOffset"] as? Int ?? 0
            let length = view["byteLength"] as? Int ?? 0
            guard offset >= 0, length >= 0,
                  offset <= buffers[b].count,
                  length <= buffers[b].count - offset else {
                throw MeshImportError.malformed("gltf: bufferView \(index) overruns its buffer")
            }
            return (buffers[b].subdata(in: offset..<offset + length), view["byteStride"] as? Int ?? 0)
        }

        /// Accessor → floats (every component as Float, normalized types
        /// scaled to 0…1 / −1…1) plus the component count per element.
        func floats(_ index: Int) throws -> (values: [Float], components: Int, count: Int) {
            guard index >= 0, index < accessors.count else { throw MeshImportError.malformed("gltf: accessor \(index)") }
            let acc = accessors[index]
            let count = acc["count"] as? Int ?? 0
            let type = acc["type"] as? String ?? "SCALAR"
            let components = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16][type] ?? 1
            let componentType = acc["componentType"] as? Int ?? 5126
            let normalized = acc["normalized"] as? Bool ?? false
            // Counts are file-declared: reject a negative/overflowing count and
            // charge the Float array BEFORE reserveCapacity, so a tiny file
            // that claims billions of components is refused without growing it.
            guard count >= 0 else {
                throw MeshImportError.malformed("gltf: accessor \(index) has a negative count")
            }
            let (elementCount, elementOverflow) = count.multipliedReportingOverflow(by: components)
            let (floatBytes, byteOverflow) = elementCount.multipliedReportingOverflow(
                by: MemoryLayout<Float>.size)
            guard !elementOverflow, !byteOverflow else {
                throw MeshImportError.overBudget("accessor \(index) declares \(count) elements, an unrepresentable allocation")
            }
            let size: Int
            switch componentType {
            case 5120, 5121: size = 1
            case 5122, 5123: size = 2
            default: size = 4
            }
            guard let viewIndex = acc["bufferView"] as? Int else {
                try budget.charge(floatBytes, "accessor \(index) (zero-filled)")
                try budget.checkCancellation()
                return ([Float](repeating: 0, count: elementCount), components, count)
            }
            let (bytes, declaredStride) = try viewBytes(viewIndex)
            let base = acc["byteOffset"] as? Int ?? 0
            guard base >= 0, base <= bytes.count else {
                throw MeshImportError.malformed("gltf: accessor \(index) has a bad byteOffset")
            }
            let stride = declaredStride > 0 ? declaredStride : size * components
            // Validate the declared extent against the actual view BEFORE
            // reserving the output: a count that overruns its buffer is a
            // malformed file, not a request for a huge temporary array.
            if count > 0 {
                let (span, spanOverflow) = (count - 1).multipliedReportingOverflow(by: stride)
                let (step, stepOverflow) = (components - 1).multipliedReportingOverflow(by: size)
                let (tail, tailOverflow) = step.addingReportingOverflow(size)
                let (end, endOverflow) = span.addingReportingOverflow(tail)
                let (finalEnd, finalOverflow) = base.addingReportingOverflow(end)
                guard !spanOverflow, !stepOverflow, !tailOverflow,
                      !endOverflow, !finalOverflow, finalEnd <= bytes.count else {
                    throw MeshImportError.malformed("gltf: accessor \(index) overruns its view")
                }
            }
            try budget.charge(floatBytes, "accessor \(index)")
            var out = [Float](); out.reserveCapacity(elementCount)
            try bytes.withUnsafeBytes { raw in
                for e in 0..<count {
                    if e % 4096 == 0 { try budget.checkCancellation() }
                    for c in 0..<components {
                        let at = base + e * stride + c * size
                        guard at + size <= raw.count else { throw MeshImportError.malformed("gltf: accessor \(index) overruns its view") }
                        let v: Float
                        switch componentType {
                        case 5120: let x = raw.load(fromByteOffset: at, as: Int8.self); v = normalized ? max(Float(x) / 127, -1) : Float(x)
                        case 5121: let x = raw.load(fromByteOffset: at, as: UInt8.self); v = normalized ? Float(x) / 255 : Float(x)
                        case 5122: let x = raw.loadUnaligned(fromByteOffset: at, as: Int16.self); v = normalized ? max(Float(x) / 32767, -1) : Float(x)
                        case 5123: let x = raw.loadUnaligned(fromByteOffset: at, as: UInt16.self); v = normalized ? Float(x) / 65535 : Float(x)
                        case 5125: v = Float(raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
                        default: v = raw.loadUnaligned(fromByteOffset: at, as: Float.self)
                        }
                        out.append(v)
                    }
                }
            }
            return (out, components, count)
        }

        func indices(_ index: Int) throws -> [UInt32] {
            guard index >= 0, index < accessors.count else { throw MeshImportError.malformed("gltf: index accessor \(index)") }
            let acc = accessors[index]
            let count = acc["count"] as? Int ?? 0
            guard count >= 0 else {
                throw MeshImportError.malformed("gltf: index accessor \(index) has a negative count")
            }
            guard count <= budget.limits.maximumTriangles * 3 else {
                throw MeshImportError.overBudget(
                    "index accessor \(index) declares \(count) indices, over the "
                    + "\(budget.limits.maximumTriangles * 3)-index import budget")
            }
            let componentType = acc["componentType"] as? Int ?? 5125
            guard let viewIndex = acc["bufferView"] as? Int else { return [] }
            let (bytes, declaredStride) = try viewBytes(viewIndex)
            let base = acc["byteOffset"] as? Int ?? 0
            guard base >= 0, base <= bytes.count else {
                throw MeshImportError.malformed("gltf: index accessor \(index) has a bad byteOffset")
            }
            let size = componentType == 5121 ? 1 : componentType == 5123 ? 2 : 4
            let stride = declaredStride > 0 ? declaredStride : size
            if count > 0 {
                let (span, spanOverflow) = (count - 1).multipliedReportingOverflow(by: stride)
                let (end, endOverflow) = span.addingReportingOverflow(size)
                let (finalEnd, finalOverflow) = base.addingReportingOverflow(end)
                guard !spanOverflow, !endOverflow, !finalOverflow, finalEnd <= bytes.count else {
                    throw MeshImportError.malformed("gltf: indices overrun their view")
                }
            }
            let (byteCount, byteOverflow) = count.multipliedReportingOverflow(
                by: MemoryLayout<UInt32>.stride)
            guard !byteOverflow else {
                throw MeshImportError.overBudget("index accessor \(index) declares an unrepresentable allocation")
            }
            try budget.charge(byteCount, "index accessor \(index)")
            var out = [UInt32](); out.reserveCapacity(count)
            try bytes.withUnsafeBytes { raw in
                for e in 0..<count {
                    if e % 4096 == 0 { try budget.checkCancellation() }
                    let at = base + e * stride
                    guard at + size <= raw.count else { throw MeshImportError.malformed("gltf: indices overrun their view") }
                    switch size {
                    case 1: out.append(UInt32(raw.load(fromByteOffset: at, as: UInt8.self)))
                    case 2: out.append(UInt32(raw.loadUnaligned(fromByteOffset: at, as: UInt16.self)))
                    default: out.append(raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
                    }
                }
            }
            return out
        }

        func imageBytes(_ imageIndex: Int) throws -> Data? {
            guard imageIndex >= 0, imageIndex < images.count else { throw MeshImportError.malformed("gltf: invalid referenced image index") }
            let image = images[imageIndex]
            if let viewIndex = image["bufferView"] as? Int {
                let (bytes, _) = try viewBytes(viewIndex)
                if case .failure = CADExportImage.decode(bytes) { throw MeshImportError.malformed("gltf: unsupported or invalid embedded image \(imageIndex)") }
                try budget.charge(bytes.count, "texture \(imageIndex)")
                return bytes
            }
            if let uri = image["uri"] as? String {
                let bytes = decodeDataURI(uri) ?? MeshImportKit.sibling(uri, in: siblings)
                guard let bytes else { throw CADDocumentError(code: "missing_import_resources", message: "Missing image \(uri). Nothing was imported.") }
                if case .failure = CADExportImage.decode(bytes) { throw MeshImportError.malformed("gltf: unsupported or invalid image \(uri)") }
                try budget.charge(bytes.count, "texture \(imageIndex)")
                return bytes
            }
            return nil
        }

        func material(_ index: Int?) throws -> BodyMaterialSpec? {
            guard let index, index < materials.count else { return nil }
            let m = materials[index]
            // glTF's own defaults: baseColorFactor [1,1,1,1], metallicFactor 1,
            // roughnessFactor 1. (The CAD document default is 0/0, but an
            // imported glTF material must keep the values a glTF viewer sees.)
            var spec = BodyMaterialSpec(baseColor: SIMD4(1, 1, 1, 1),
                                        metallic: 1, roughness: 1)
            spec.materialName = (m["name"] as? String).flatMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : String(trimmed.prefix(120))
            }
            let pbr = m["pbrMetallicRoughness"] as? [String: Any]
            if let f = pbr?["baseColorFactor"] as? [Double], f.count == 4 {
                spec.baseColor = SIMD4(f[0], f[1], f[2], f[3])
                spec.opacity = f[3]
            }
            if let metallic = pbr?["metallicFactor"] as? Double { spec.metallic = metallic }
            if let roughness = pbr?["roughnessFactor"] as? Double { spec.roughness = roughness }
            let extensions = m["extensions"] as? [String: Any]
            var baseTexture = pbr?["baseColorTexture"] as? [String: Any]
            if baseTexture == nil,
               let sg = extensions?["KHR_materials_pbrSpecularGlossiness"] as? [String: Any] {
                baseTexture = sg["diffuseTexture"] as? [String: Any]
                if let f = sg["diffuseFactor"] as? [Double], f.count == 4 {
                    spec.baseColor = SIMD4(f[0], f[1], f[2], f[3])
                    spec.opacity = f[3]
                }
            }
            func textureBytes(_ rawIndex: Any?) throws -> Data? {
                guard let rawIndex = rawIndex as? Int, rawIndex >= 0,
                      rawIndex < textures.count,
                      let source = textures[rawIndex]["source"] as? Int else { return nil }
                return try imageBytes(source)
            }
            func textureData(_ info: [String: Any]?) throws -> (data: Data,
                                                               orientation: MaterialTextureOrientation)? {
                guard let info else { return nil }
                guard let index = info["index"] as? Int, let data = try textureBytes(index) else {
                    throw MeshImportError.malformed("gltf: invalid or missing referenced material texture")
                }
                return (data, Self.textureOrientation(info))
            }
            if let base = try textureData(baseTexture) {
                spec.baseColorTexture = base.data
                spec.textureMetadata = [Self.textureMetadata(
                    slot: .baseColor, data: base.data, orientation: base.orientation)]
            }
            if let normal = try textureData(m["normalTexture"] as? [String: Any]) {
                spec.normalTexture = normal.data
                spec.textureMetadata = (spec.textureMetadata ?? [])
                    + [Self.textureMetadata(
                        slot: .normal, data: normal.data, orientation: normal.orientation)]
            }
            // glTF's one packed metallic-roughness image carries G=roughness,
            // B=metallic. Split the channels into the two Floe map slots so
            // factor×map stays the same in engineering, Present and on
            // re-export; assigning the packed image to both slots would read
            // its RGB luminance twice and lose the per-channel meaning.
            if let packed = try textureData(pbr?["metallicRoughnessTexture"] as? [String: Any]) {
                if let roughness = Self.channelPNG(packed.data, channel: 1) {
                    spec.roughnessTexture = roughness
                    spec.textureMetadata = (spec.textureMetadata ?? [])
                        + [Self.textureMetadata(
                            slot: .roughness, data: roughness,
                            orientation: packed.orientation)]
                }
                if let metallic = Self.channelPNG(packed.data, channel: 2) {
                    spec.metallicTexture = metallic
                    spec.textureMetadata = (spec.textureMetadata ?? [])
                        + [Self.textureMetadata(
                            slot: .metallic, data: metallic,
                            orientation: packed.orientation)]
                }
            }
            // Emissive RGB without KHR strength has glTF's implicit 1.0. A
            // zero strength stays zero (emission truly off), matching the
            // shader and Present's `emissive.rgb × strength`.
            if let f = m["emissiveFactor"] as? [Double], f.count == 3 {
                spec.emissive = SIMD3(f[0], f[1], f[2])
                spec.emissiveStrength = (extensions?["KHR_materials_emissive_strength"]
                    as? [String: Any])?["emissiveStrength"] as? Double ?? 1
            } else if let strength = (extensions?["KHR_materials_emissive_strength"]
                as? [String: Any])?["emissiveStrength"] as? Double {
                spec.emissiveStrength = strength
            }
            if let emissive = try textureData(m["emissiveTexture"] as? [String: Any]) {
                spec.emissiveTexture = emissive.data
                spec.textureMetadata = (spec.textureMetadata ?? [])
                    + [Self.textureMetadata(
                        slot: .emissive, data: emissive.data,
                        orientation: emissive.orientation)]
            }
            if (m["alphaMode"] as? String)?.uppercased() == "BLEND" {
                spec.opacity = spec.opacity ?? spec.baseColor.w
            }
            return spec
        }

        func localMatrix(_ node: [String: Any]) -> simd_double4x4 {
            if let m = node["matrix"] as? [Double], m.count == 16 {
                return simd_double4x4(columns: (
                    SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                    SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15])))
            }
            var out = matrix_identity_double4x4
            if let t = node["translation"] as? [Double], t.count == 3 {
                out.columns.3 = SIMD4(t[0], t[1], t[2], 1)
            }
            var rs = matrix_identity_double4x4
            if let r = node["rotation"] as? [Double], r.count == 4 {
                let q = simd_quatd(ix: r[0], iy: r[1], iz: r[2], r: r[3])
                rs = simd_double4x4(q)
            }
            if let s = node["scale"] as? [Double], s.count == 3 {
                rs = rs * simd_double4x4(diagonal: SIMD4(s[0], s[1], s[2], 1))
            }
            return out * rs
        }

        var parts: [ImportedPart] = []
        func emit(meshIndex: Int, world: simd_double4x4, nodeName: String?) throws {
            guard meshIndex >= 0, meshIndex < meshes.count else { throw MeshImportError.malformed("gltf: unknown mesh index") }
            let mesh = meshes[meshIndex]
            let meshName = mesh["name"] as? String
            let primitives = (mesh["primitives"] as? [[String: Any]]) ?? []
            for (pi, prim) in primitives.enumerated() {
                let mode = prim["mode"] as? Int ?? 4
                guard mode == 4 else { throw MeshImportError.malformed("gltf: unsupported primitive mode \(mode)") }
                guard let attributes = prim["attributes"] as? [String: Any],
                      let positionAccessor = attributes["POSITION"] as? Int else { throw MeshImportError.malformed("gltf: primitive has no POSITION accessor") }
                let (p, pc, pcount) = try floats(positionAccessor)
                guard pc == 3, pcount > 0 else { throw MeshImportError.malformed("gltf: unusable POSITION accessor") }
                var idx: [UInt32]
                if let ia = prim["indices"] as? Int {
                    idx = try indices(ia)
                } else {
                    guard pcount <= Int(UInt32.max) else {
                        throw MeshImportError.overBudget("a primitive declares more than UInt32.max vertices")
                    }
                    idx = (0..<UInt32(pcount)).map { $0 }
                }
                guard idx.count >= 3, idx.count % 3 == 0, idx.allSatisfy({ Int($0) < pcount }) else { throw MeshImportError.malformed("gltf: invalid triangle indices") }
                try budget.charge(idx.count * MemoryLayout<UInt32>.stride, "glTF triangle indices")
                idx = Array(idx.prefix(idx.count - idx.count % 3))

                // Normal matrix: inverse-transpose of the upper 3×3.
                let m3 = simd_double3x3(
                    SIMD3(world.columns.0.x, world.columns.0.y, world.columns.0.z),
                    SIMD3(world.columns.1.x, world.columns.1.y, world.columns.1.z),
                    SIMD3(world.columns.2.x, world.columns.2.y, world.columns.2.z))
                let nm = m3.inverse.transpose
                let mirrored = m3.determinant < 0

                try budget.charge(pcount * MemoryLayout<SIMD3<Float>>.stride, "glTF positions")
                var positions = [SIMD3<Float>](); positions.reserveCapacity(pcount)
                for i in 0..<pcount {
                    let v = world * SIMD4(Double(p[i * 3]), Double(p[i * 3 + 1]), Double(p[i * 3 + 2]), 1)
                    let scale = unitScale * legacyMillimetreConversion
                    positions.append(SIMD3<Float>(Float(v.x * scale), Float(v.y * scale), Float(v.z * scale)))
                }
                if mirrored { // keep the winding outward
                    for t in stride(from: 0, to: idx.count, by: 3) { idx.swapAt(t + 1, t + 2) }
                }
                try budget.charge(pcount * MemoryLayout<SIMD3<Float>>.stride, "glTF normals")
                var normals: [SIMD3<Float>]
                var explicitNormals: (values: [Float], components: Int, count: Int)?
                if let na = attributes["NORMAL"] as? Int {
                    do {
                        explicitNormals = try floats(na)
                    } catch let error as MeshImportError {
                        switch error {
                        case .cancelled, .overBudget: throw error
                        default: explicitNormals = nil
                        }
                    } catch {
                        explicitNormals = nil
                    }
                }
                if let (n, nc, ncount) = explicitNormals, nc == 3, ncount == pcount {
                    normals = (0..<pcount).map { i in
                        let v = nm * SIMD3(Double(n[i * 3]), Double(n[i * 3 + 1]), Double(n[i * 3 + 2]))
                        let len = simd_length(v)
                        return len > 1e-12 ? SIMD3<Float>(v / len) : SIMD3(0, 1, 0)
                    }
                } else {
                    normals = MeshImportKit.computedNormals(positions: positions, indices: idx)
                }
                var render = RenderMesh(positions: positions, normals: normals, indices: idx)
                var explicitTexcoords: (values: [Float], components: Int, count: Int)?
                if let ta = attributes["TEXCOORD_0"] as? Int {
                    do {
                        explicitTexcoords = try floats(ta)
                    } catch let error as MeshImportError {
                        switch error {
                        case .cancelled, .overBudget: throw error
                        default: explicitTexcoords = nil
                        }
                    } catch {
                        explicitTexcoords = nil
                    }
                }
                if let (t, tc, tcount) = explicitTexcoords, tc == 2, tcount == pcount {
                    // glTF's (0,0) is the image's top-left — Metal's too.
                    try budget.charge(pcount * MemoryLayout<SIMD2<Float>>.stride, "glTF texture coordinates")
                    render.texcoords = (0..<pcount).map { SIMD2(t[$0 * 2], t[$0 * 2 + 1]) }
                }
                var spec = try material(prim["material"] as? Int)
                if render.texcoords == nil, spec?.hasAnyTexture == true {
                    throw CADDocumentError(code: "unsupported_import_content", message: "A textured glTF primitive has no supported TEXCOORD_0. Its texture cannot be retained; nothing was imported.")
                }
                if render.texcoords == nil {
                    spec?.baseColorTexture = nil
                    spec?.normalTexture = nil
                    spec?.emissiveTexture = nil
                    spec?.opacityTexture = nil
                    spec?.roughnessTexture = nil
                    spec?.metallicTexture = nil
                    spec?.textureMetadata = nil
                }
                let base = nodeName ?? meshName ?? "Part"
                let name = primitives.count > 1 ? "\(base) \(pi + 1)" : base
                try budget.addTriangles(idx.count / 3)
                try budget.addPart(name)
                parts.append(ImportedPart(name: name, mesh: render, material: spec))
            }
        }
        func visit(_ index: Int, parent: simd_double4x4, depth: Int) throws {
            guard index >= 0, index < nodes.count else { throw MeshImportError.malformed("gltf: invalid referenced node index") }
            guard depth < 64 else { throw MeshImportError.overBudget("glTF hierarchy depth exceeds 64; no nodes were silently dropped") }
            try budget.checkCancellation()
            let node = nodes[index]
            let world = parent * localMatrix(node)
            if let meshIndex = node["mesh"] as? Int {
                try emit(meshIndex: meshIndex, world: world, nodeName: node["name"] as? String)
            }
            for child in (node["children"] as? [Int]) ?? [] {
                try visit(child, parent: world, depth: depth + 1)
            }
        }
        let scenes = (json["scenes"] as? [[String: Any]]) ?? []
        let sceneIndex = json["scene"] as? Int ?? 0
        guard sceneIndex >= 0, scenes.isEmpty || sceneIndex < scenes.count else { throw MeshImportError.malformed("gltf: invalid selected scene") }
        var roots: [Int] = sceneIndex < scenes.count ? ((scenes[sceneIndex]["nodes"] as? [Int]) ?? []) : []
        if roots.isEmpty {
            // No scene: every node nobody lists as a child is a root.
            var children = Set<Int>()
            for node in nodes { for c in (node["children"] as? [Int]) ?? [] { children.insert(c) } }
            roots = nodes.indices.filter { !children.contains($0) }
        }
        for root in roots { try visit(root, parent: matrix_identity_double4x4, depth: 0) }
        if parts.isEmpty, !meshes.isEmpty {
            // Meshes but no nodes referencing them (rare, but legal).
            for i in meshes.indices { try emit(meshIndex: i, world: matrix_identity_double4x4, nodeName: nil) }
        }
        try budget.checkCancellation()
        guard !parts.isEmpty else { throw MeshImportError.empty }
        return parts
    }

    private static func decodeDataURI(_ uri: String) -> Data? {
        guard uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ",") else { return nil }
        let header = uri[uri.startIndex..<comma]
        let payload = String(uri[uri.index(after: comma)...])
        if header.hasSuffix(";base64") {
            return Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
        }
        return payload.removingPercentEncoding?.data(using: .utf8)
    }
}

// MARK: - OBJ with MTL and textures

nonisolated enum OBJTexturedImporter {
    private struct MTL {
        var color: SIMD4<Double> = SIMD4(0.8, 0.8, 0.8, 1)
        var texture: String?
    }

    static func parts(from data: Data, siblings: [String: Data], unitScale: Double,
                      budget: MeshImportBudget = MeshImportBudget.fresh(fileName: "obj")) throws -> [ImportedPart] {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw MeshImportError.malformed("obj: not text")
        }
        try budget.charge(data.count, "OBJ text")
        var positions: [SIMD3<Float>] = [], texcoords: [SIMD2<Float>] = [], normals: [SIMD3<Float>] = []
        var materials: [String: MTL] = [:]
        // A group being accumulated: corner tuples → vertex indices.
        struct Corner: Hashable { let v: Int, t: Int, n: Int }
        struct Builder {
            var name: String
            var materialName: String?
            var corners: [Corner: UInt32] = [:]
            var positions: [SIMD3<Float>] = [], texcoords: [SIMD2<Float>] = [], normals: [SIMD3<Float>] = []
            var indices: [UInt32] = []
            var hasTexcoords = true, hasNormals = true
        }
        var builders: [Builder] = []
        var current = Builder(name: "Part")
        var groupName = "Part"
        var currentMaterial: String?
        func flush() {
            if !current.indices.isEmpty { builders.append(current) }
            current = Builder(name: groupName, materialName: currentMaterial)
        }
        var parsedLines = 0
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            parsedLines += 1
            if parsedLines % 4096 == 0 { try budget.checkCancellation() }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let key = fields.first else { continue }
            switch key {
            case "v" where fields.count >= 4:
                try budget.charge(MemoryLayout<SIMD3<Float>>.stride, "OBJ vertices")
                positions.append(SIMD3(Float(fields[1]) ?? 0, Float(fields[2]) ?? 0, Float(fields[3]) ?? 0) * Float(unitScale))
            case "vt" where fields.count >= 3:
                // OBJ's origin is the image's bottom-left; the renderer's is top-left.
                try budget.charge(MemoryLayout<SIMD2<Float>>.stride, "OBJ texture coordinates")
                texcoords.append(SIMD2(Float(fields[1]) ?? 0, 1 - (Float(fields[2]) ?? 0)))
            case "vn" where fields.count >= 4:
                try budget.charge(MemoryLayout<SIMD3<Float>>.stride, "OBJ normals")
                normals.append(SIMD3(Float(fields[1]) ?? 0, Float(fields[2]) ?? 0, Float(fields[3]) ?? 0))
            case "o", "g":
                flush()
                groupName = fields.count > 1 ? fields.dropFirst().joined(separator: " ") : "Part"
                current.name = groupName
            case "usemtl":
                flush()
                currentMaterial = fields.count > 1 ? fields.dropFirst().joined(separator: " ") : nil
                current.materialName = currentMaterial
            case "mtllib":
                for name in fields.dropFirst() {
                    if let bytes = MeshImportKit.sibling(name, in: siblings) {
                        materials.merge(parseMTL(bytes, fileName: name)) { _, new in new }
                    }
                }
            case "f" where fields.count >= 4:
                // A face corner retains ~24 B of position plus its corner
                // tuple; charge before the builder grows for this face.
                try budget.charge((fields.count - 1) * 96, "OBJ face corners")
                var cornerIDs: [UInt32] = []
                for f in fields.dropFirst() {
                    let parts = f.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                    func resolve(_ s: String?, count: Int) -> Int {
                        guard let s, let i = Int(s) else { return -1 }
                        return i > 0 ? i - 1 : count + i
                    }
                    let v = resolve(parts.first, count: positions.count)
                    let t = resolve(parts.count > 1 ? parts[1] : nil, count: texcoords.count)
                    let n = resolve(parts.count > 2 ? parts[2] : nil, count: normals.count)
                    guard v >= 0, v < positions.count else { throw MeshImportError.malformed("obj: face references an invalid vertex") }
                    let corner = Corner(v: v, t: t, n: n)
                    if let existing = current.corners[corner] {
                        cornerIDs.append(existing)
                    } else {
                        let id = UInt32(current.positions.count)
                        current.corners[corner] = id
                        current.positions.append(positions[v])
                        if t >= 0, t < texcoords.count { current.texcoords.append(texcoords[t]) } else { current.hasTexcoords = false; current.texcoords.append(.zero) }
                        if n >= 0, n < normals.count { current.normals.append(normals[n]) } else { current.hasNormals = false; current.normals.append(.zero) }
                        cornerIDs.append(id)
                    }
                }
                // Fan-triangulate polygons.
                if cornerIDs.count >= 3 {
                    try budget.addTriangles(cornerIDs.count - 2)
                    for k in 1..<(cornerIDs.count - 1) {
                        current.indices.append(contentsOf: [cornerIDs[0], cornerIDs[k], cornerIDs[k + 1]])
                    }
                }
            default:
                continue
            }
        }
        flush()
        try budget.checkCancellation()
        guard !builders.isEmpty else { throw MeshImportError.empty }
        var parts: [ImportedPart] = []
        var used: [String: Int] = [:]
        for b in builders {
            // The finalized RenderMesh copies the builder arrays and, when the
            // file had no normals, computes one more full normal array.
            try budget.charge(b.positions.count * MemoryLayout<SIMD3<Float>>.stride
                              + b.indices.count * MemoryLayout<UInt32>.stride,
                              "OBJ finalized mesh")
            if !b.hasNormals {
                try budget.charge(b.positions.count * MemoryLayout<SIMD3<Float>>.stride,
                                  "OBJ computed normals")
            }
            if b.hasTexcoords {
                try budget.charge(b.texcoords.count * MemoryLayout<SIMD2<Float>>.stride,
                                  "OBJ finalized texture coordinates")
            }
            var mesh = RenderMesh(positions: b.positions,
                                  normals: b.hasNormals ? b.normals.map { simd_length($0) > 1e-12 ? simd_normalize($0) : SIMD3(0, 1, 0) }
                                                        : MeshImportKit.computedNormals(positions: b.positions, indices: b.indices),
                                  indices: b.indices)
            if b.hasTexcoords { mesh.texcoords = b.texcoords }
            var spec: BodyMaterialSpec?
            if let mname = b.materialName, let mtl = materials[mname] {
                spec = BodyMaterialSpec(baseColor: mtl.color, metallic: 0, roughness: 0.5)
                if mtl.texture != nil, !b.hasTexcoords {
                    throw CADDocumentError(code: "unsupported_import_content", message: "OBJ material \(mname) references an image but this part has no supported UV mapping.")
                }
                if b.hasTexcoords, let texName = mtl.texture, let bytes = MeshImportKit.sibling(texName, in: siblings) {
                    try budget.charge(bytes.count, "OBJ texture '\(texName)'")
                    mesh.texcoords = b.texcoords
                    spec?.baseColorTexture = bytes
                }
            } else if b.hasTexcoords {
                mesh.texcoords = b.texcoords
            }
            var name = b.name
            if let m = b.materialName, builders.filter({ $0.name == b.name }).count > 1 { name = "\(b.name) (\(m))" }
            let n = (used[name] ?? 0) + 1; used[name] = n
            let finalName = n > 1 ? "\(name) \(n)" : name
            try budget.addPart(finalName)
            parts.append(ImportedPart(name: finalName, mesh: mesh, material: spec))
        }
        return parts
    }

    private static func parseMTL(_ data: Data, fileName: String) -> [String: MTL] {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return [:] }
        var out: [String: MTL] = [:]
        var name: String?
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let key = fields.first else { continue }
            switch key {
            case "newmtl":
                name = fields.dropFirst().joined(separator: " ")
                if let name { out[name] = MTL() }
            case "Kd" where fields.count >= 4:
                if let name { out[name]?.color = SIMD4(Double(fields[1]) ?? 0.8, Double(fields[2]) ?? 0.8, Double(fields[3]) ?? 0.8, 1) }
            case "d" where fields.count >= 2:
                if let name, let d = Double(fields[1]) { out[name]?.color.w = d }
            case "map_Kd":
                // The file name is the last field; options (-s, -o …) precede it.
                if let name, let file = fields.last, fields.count >= 2 { out[name]?.texture = CADImportResources.name(file, relativeTo: fileName) }
            default:
                continue
            }
        }
        return out
    }
}

// MARK: - USD / USDZ through Model I/O

nonisolated enum USDImporter {
    /// Only a readable root layer can establish the authored unit (or its
    /// absent-metadata default). Binary crate metadata is not exposed by
    /// Model I/O; return unknown instead of silently assuming centimetres.
    static func unitScale(of data: Data, ext: String) throws -> Double? {
        let maximumHeader = 64 * 1024
        let prefix: Data
        let truncated: Bool
        if ext == "usdz" {
            // USDZ stores its root first and without compression. Read only a
            // bounded prefix; do not inflate textures a second time merely
            // to discover stage metadata. Model I/O's container expansion
            // already passed the caller's budget before this metadata probe.
            guard data.count >= 30 else { throw MeshImportError.malformed("usdz: missing root layer") }
            func u16(_ at: Int) -> Int { data.withUnsafeBytes { Int(UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt16.self))) } }
            func u32(_ at: Int) -> Int { data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self))) } }
            guard u32(0) == 0x04034b50 else { throw MeshImportError.malformed("usdz: missing root layer") }
            guard u16(8) == 0, u16(6) & 0x08 == 0 else { return nil }
            let start = 30 + u16(26) + u16(28), count = u32(18)
            guard start <= data.count, count <= data.count - start else { throw MeshImportError.malformed("usdz: truncated root layer") }
            prefix = data.subdata(in: start..<start+min(count, maximumHeader))
            truncated = count > maximumHeader
        } else {
            prefix = Data(data.prefix(maximumHeader))
            truncated = data.count > maximumHeader
        }
        guard let text = String(data: prefix, encoding: .utf8),
              text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#usda") else { return nil }
        // Only stage metadata, never an identically named attribute on a prim.
        let definition = try NSRegularExpression(pattern: "(?m)^\\s*(?:def|over|class)\\s")
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let firstDefinition = definition.firstMatch(in: text, range: range)?.range.location
        let headerEnd = try NSRegularExpression(pattern: "(?m)^\\s*\\)").firstMatch(in: text, range: range)?.range.location
        if truncated && firstDefinition == nil && headerEnd == nil { return nil }
        let limit = firstDefinition ?? (text as NSString).length
        let header = (text as NSString).substring(to: limit)
        // Do not mistake a property-looking line inside a multiline document
        // string for stage metadata; that uncommon header needs a unit choice.
        if header.contains("\"\"\"") || header.contains("'''") { return nil }
        let declaration = try NSRegularExpression(pattern: "(?m)^\\s*metersPerUnit\\s*=\\s*([^\\s#)]+)")
        guard let match = declaration.firstMatch(in: header, range: NSRange(location: 0, length: (header as NSString).length)) else { return 10 }
        let raw = (header as NSString).substring(with: match.range(at: 1))
        guard let metres = Double(raw), metres.isFinite, metres > 0,
              (metres * 1000).isFinite else { throw MeshImportError.malformed("usd: invalid length unit") }
        return metres * 1000
    }

    static func parts(from data: Data, fileName: String, unitScale: Double,
                      budget: MeshImportBudget = MeshImportBudget.fresh(fileName: "usd")) throws -> [ImportedPart] {
        let ext = (fileName as NSString).pathExtension.lowercased()
        // USDZ is a ZIP container; check its DECLARED expansion before Model
        // I/O opens and expands it. Model I/O owns the actual buffers, so this
        // bound is on what the file asks for, not on framework internals.
        if ext == "usdz" {
            try ZipReader.chargeDeclaredSizes(in: data, budget: budget)
        }
        try budget.checkCancellation()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("os3d-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("model.\(ext.isEmpty ? "usdz" : ext)")
        try data.write(to: url)
        guard MDLAsset.canImportFileExtension(url.pathExtension) else {
            throw MeshImportError.unsupportedFormat(url.pathExtension)
        }
        let asset = MDLAsset(url: url)
        asset.loadTextures()
        try budget.checkCancellation()
        guard let meshes = asset.childObjects(of: MDLMesh.self) as? [MDLMesh], !meshes.isEmpty else {
            throw MeshImportError.empty
        }
        var parts: [ImportedPart] = []
        for mesh in meshes {
            try budget.checkCancellation()
            if mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal) == nil {
                mesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.5)
            }
            guard let positionData = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3),
                  let normalData = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal, as: .float3)
            else { continue }
            let texcoordData = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeTextureCoordinate, as: .float2)
            let count = mesh.vertexCount
            guard count >= 0 else { throw MeshImportError.malformed("usd: negative vertex count") }
            try budget.charge(count * (2 * MemoryLayout<SIMD3<Float>>.stride
                                       + MemoryLayout<SIMD2<Float>>.stride),
                              "USD vertex arrays")
            let world = MDLTransform.globalTransform(with: mesh, atTime: 0)
            let m3 = simd_float3x3(SIMD3(world.columns.0.x, world.columns.0.y, world.columns.0.z),
                                   SIMD3(world.columns.1.x, world.columns.1.y, world.columns.1.z),
                                   SIMD3(world.columns.2.x, world.columns.2.y, world.columns.2.z))
            let nm = m3.inverse.transpose
            var positions = [SIMD3<Float>](); positions.reserveCapacity(count)
            var normals = [SIMD3<Float>](); normals.reserveCapacity(count)
            var texcoords: [SIMD2<Float>]? = texcoordData == nil ? nil : []
            for i in 0..<count {
                let p = positionData.dataStart.advanced(by: i * positionData.stride).assumingMemoryBound(to: Float.self)
                let n = normalData.dataStart.advanced(by: i * normalData.stride).assumingMemoryBound(to: Float.self)
                let wp = world * SIMD4(p[0], p[1], p[2], 1)
                positions.append(SIMD3(wp.x, wp.y, wp.z) * Float(unitScale))
                let wn = nm * SIMD3(n[0], n[1], n[2])
                normals.append(simd_length(wn) > 1e-12 ? simd_normalize(wn) : SIMD3(0, 1, 0))
                if let t = texcoordData {
                    let uv = t.dataStart.advanced(by: i * t.stride).assumingMemoryBound(to: Float.self)
                    texcoords?.append(SIMD2(uv[0], 1 - uv[1]))   // USD's st origin is bottom-left
                }
            }
            for (si, sub) in ((mesh.submeshes as? [MDLSubmesh]) ?? []).enumerated() {
                try budget.checkCancellation()
                guard sub.geometryType == .triangles || sub.geometryType == .quads else { continue }
                let map = sub.indexBuffer.map()
                var raw = [UInt32](); raw.reserveCapacity(sub.indexCount)
                for i in 0..<sub.indexCount {
                    switch sub.indexType {
                    case .uInt8: raw.append(UInt32(map.bytes.load(fromByteOffset: i, as: UInt8.self)))
                    case .uInt16: raw.append(UInt32(map.bytes.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self)))
                    default: raw.append(map.bytes.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self))
                    }
                }
                var indices: [UInt32] = []
                if sub.geometryType == .quads {
                    for q in stride(from: 0, to: raw.count - 3, by: 4) {
                        indices += [raw[q], raw[q + 1], raw[q + 2], raw[q], raw[q + 2], raw[q + 3]]
                    }
                } else {
                    indices = Array(raw.prefix(raw.count - raw.count % 3))
                }
                guard indices.count >= 3, indices.allSatisfy({ Int($0) < count }) else { continue }
                if m3.determinant < 0 {
                    for t in stride(from: 0, to: indices.count, by: 3) { indices.swapAt(t + 1, t + 2) }
                }
                var render = RenderMesh(positions: positions, normals: normals, indices: indices)
                render.texcoords = texcoords
                var spec: BodyMaterialSpec?
                if let material = sub.material {
                    spec = BodyMaterialSpec(baseColor: SIMD4(0.8, 0.8, 0.8, 1), metallic: 0, roughness: 0.5)
                    if let base = material.property(with: .baseColor) {
                        switch base.type {
                        case .float3: spec?.baseColor = SIMD4(Double(base.float3Value.x), Double(base.float3Value.y), Double(base.float3Value.z), 1)
                        case .float4: spec?.baseColor = SIMD4(Double(base.float4Value.x), Double(base.float4Value.y), Double(base.float4Value.z), Double(base.float4Value.w))
                        case .texture:
                            if let texture = base.textureSamplerValue?.texture,
                               let image = texture.imageFromTexture()?.takeUnretainedValue(),
                               let png = MeshImportKit.pngData(image) {
                                spec?.baseColorTexture = png
                            }
                        default: break
                        }
                    }
                    if let m = material.property(with: .metallic), m.type == .float { spec?.metallic = Double(m.floatValue) }
                    if let r = material.property(with: .roughness), r.type == .float { spec?.roughness = Double(r.floatValue) }
                }
                if render.texcoords == nil { spec?.baseColorTexture = nil }
                let base = mesh.name.isEmpty ? "Part" : mesh.name
                let name = (mesh.submeshes?.count ?? 1) > 1 ? "\(base) \(si + 1)" : base
                try budget.addTriangles(indices.count / 3)
                try budget.addPart(name)
                parts.append(ImportedPart(name: name, mesh: render, material: spec))
            }
        }
        guard !parts.isEmpty else { throw MeshImportError.empty }
        return parts
    }
}
