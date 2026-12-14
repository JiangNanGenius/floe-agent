// SPDX-License-Identifier: MPL-2.0
import Foundation
import Compression

/// One embedded plate G-code stream inside a sliced 3MF container.
public struct PrintThreeMFPlate: Sendable, Identifiable {
    /// 1-based plate number taken from the entry name (`plate_<n>.gcode`).
    public let id: Int
    /// Exact archive entry name, preserved for provenance and diagnostics.
    public let name: String
    /// Raw G-code bytes of this plate.
    public let data: Data
}

/// Read-only access to the plate G-code streams a slicer embedded in a 3MF
/// ZIP container (Bambu Studio / PrusaSlicer convention
/// `Metadata/plate_<n>.gcode`). This is a preview reader, not a general ZIP
/// extractor: entry names are validated before any byte is touched, only
/// matched plate entries are inflated, every length comes from the central
/// directory with full bounds checks, decompressed bytes are CRC32-verified,
/// duplicate plate IDs are rejected, and listing/inflation poll
/// cancellation. The FloeWorkspace archive codecs stay stream-oriented for
/// gzip/bzip2/xz/tar; a 3MF needs container indexing, so this reader keeps
/// FloePrintCore dependency-free.
public enum PrintThreeMF {
    public static let maximumArchiveBytes = 64 * 1024 * 1024
    public static let maximumPlateBytes = 48 * 1024 * 1024
    public static let maximumEntries = 4_096
    /// A whole-archive `plates(in:)` call stays bounded for large user files.
    public static let maximumPlates = 64
    public static let maximumTotalPlateBytes = 96 * 1024 * 1024

    private static let entryPrefix = "metadata/"
    private static let plateStem = "plate_"
    private static let entrySuffix = ".gcode"

    public struct PlateEntry: Sendable, Equatable {
        public let plateID: Int
        public let name: String
    }

    /// Lists embedded plate entries without inflating them (the central
    /// directory is a few kilobytes even for large archives). Returns an
    /// empty array for a ZIP that contains no plate G-code (a model-only 3MF
    /// is not an error; callers keep the geometry viewer route). Duplicate
    /// plate IDs are rejected: silently dropping one would print the wrong
    /// plate.
    public static func plateEntries(in archive: Data,
                                    maximumBytes: Int = maximumArchiveBytes) throws -> [PlateEntry] {
        guard archive.count >= 22, archive.count <= maximumBytes else { throw PrintError.sizeLimit }
        let directory = try centralDirectory(in: archive)
        var seen = Set<Int>()
        var entries: [PlateEntry] = []
        entries.reserveCapacity(min(directory.records.count, 64))
        for record in directory.records {
            try Task.checkCancellation()
            guard let plateID = plateNumber(record.name) else { continue }
            guard seen.insert(plateID).inserted else { throw PrintError.invalidArtifact }
            entries.append(PlateEntry(plateID: plateID, name: record.name))
        }
        return entries.sorted { $0.plateID < $1.plateID }
    }

    /// Inflates exactly one plate, selected by ID. This is the route the UI
    /// uses so opening a sliced 3MF never materializes plates the user did
    /// not ask for.
    public static func plate(_ id: Int, in archive: Data,
                             maximumBytes: Int = maximumArchiveBytes) throws -> PrintThreeMFPlate {
        guard id > 0 else { throw PrintError.unsupportedFormat }
        let entries = try plateEntries(in: archive, maximumBytes: maximumBytes)
        guard let entry = entries.first(where: { $0.plateID == id }) else { throw PrintError.unsupportedFormat }
        let directory = try centralDirectory(in: archive)
        guard let record = directory.records.first(where: { $0.name == entry.name }) else {
            throw PrintError.invalidArtifact
        }
        return PrintThreeMFPlate(id: entry.plateID, name: entry.name,
                                 data: try extract(record, from: archive))
    }

    /// Extracts and returns every embedded plate G-code, sorted by plate
    /// number, bounded by `maximumPlates` and `maximumTotalPlateBytes`.
    /// Throws `PrintError.unsupportedFormat` when the container holds no
    /// plate G-code so callers fail closed instead of showing an empty
    /// toolpath surface for an unsliced model.
    public static func plates(in archive: Data,
                              maximumBytes: Int = maximumArchiveBytes) throws -> [PrintThreeMFPlate] {
        let entries = try plateEntries(in: archive, maximumBytes: maximumBytes)
        guard !entries.isEmpty else { throw PrintError.unsupportedFormat }
        guard entries.count <= maximumPlates else { throw PrintError.sizeLimit }
        let directory = try centralDirectory(in: archive)
        var plates: [PrintThreeMFPlate] = []
        plates.reserveCapacity(entries.count)
        var totalBytes = 0
        for entry in entries {
            try Task.checkCancellation()
            guard let record = directory.records.first(where: { $0.name == entry.name }) else {
                throw PrintError.invalidArtifact
            }
            let data = try extract(record, from: archive)
            totalBytes += data.count
            guard totalBytes <= maximumTotalPlateBytes else { throw PrintError.sizeLimit }
            plates.append(PrintThreeMFPlate(id: entry.plateID, name: entry.name, data: data))
        }
        return plates
    }

    // MARK: - ZIP central directory

    private struct CentralRecord {
        let name: String
        let compression: UInt16
        let crc32: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private struct CentralDirectory {
        let records: [CentralRecord]
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    private static func centralDirectory(in archive: Data) throws -> CentralDirectory {
        let bytes = [UInt8](archive)
        // EOCD (22 bytes + up to 64 KiB comment) is at the tail of the file.
        let eocdSize = 22
        let scanWindow = min(bytes.count, eocdSize + 65_536)
        guard scanWindow >= eocdSize else { throw PrintError.invalidArtifact }
        var eocd = bytes.count - scanWindow
        let limit = bytes.count - eocdSize
        while true {
            guard eocd <= limit else { throw PrintError.invalidArtifact }
            if bytes[eocd] == 0x50, bytes[eocd + 1] == 0x4b, bytes[eocd + 2] == 0x05, bytes[eocd + 3] == 0x06 { break }
            eocd += 1
        }
        guard u16(bytes, eocd + 4) == 0, u16(bytes, eocd + 6) == 0 else { throw PrintError.unsupportedFormat }
        let totalEntries = Int(u16(bytes, eocd + 10))
        let directorySize = Int(u32(bytes, eocd + 12))
        let directoryOffset = Int(u32(bytes, eocd + 16))
        guard totalEntries > 0, totalEntries <= maximumEntries,
              directorySize > 0, directoryOffset >= 0,
              directoryOffset <= bytes.count - directorySize else { throw PrintError.invalidArtifact }
        var records: [CentralRecord] = []
        records.reserveCapacity(totalEntries)
        var cursor = directoryOffset
        let end = directoryOffset + directorySize
        for _ in 0..<totalEntries {
            try Task.checkCancellation()
            guard cursor + 46 <= end,
                  bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4b,
                  bytes[cursor + 2] == 0x01, bytes[cursor + 3] == 0x02 else { throw PrintError.invalidArtifact }
            let flags = u16(bytes, cursor + 8)
            let compression = u16(bytes, cursor + 10)
            let crc32 = u32(bytes, cursor + 16)
            let compressedSize = Int(u32(bytes, cursor + 20))
            let uncompressedSize = Int(u32(bytes, cursor + 24))
            let nameLength = Int(u16(bytes, cursor + 28))
            let extraLength = Int(u16(bytes, cursor + 30))
            let commentLength = Int(u16(bytes, cursor + 32))
            let localHeaderOffset = Int(u32(bytes, cursor + 42))
            guard nameLength > 0, cursor + 46 + nameLength <= end else { throw PrintError.invalidArtifact }
            let name = String(decoding: Data(bytes[(cursor + 46)..<(cursor + 46 + nameLength)]), as: UTF8.self)
            guard safeEntryName(name) else { throw PrintError.invalidArtifact }
            // Multi-volume and encrypted entries are not a preview input;
            // 0xFFFFFFFF sizes mean ZIP64, which the bounded reader refuses.
            guard flags & 0x01 == 0, compression == 0 || compression == 8,
                  compressedSize >= 0, uncompressedSize >= 0,
                  compressedSize <= bytes.count, uncompressedSize <= maximumPlateBytes else { throw PrintError.invalidArtifact }
            records.append(CentralRecord(name: name, compression: compression, crc32: crc32,
                compressedSize: compressedSize, uncompressedSize: uncompressedSize,
                localHeaderOffset: localHeaderOffset))
            cursor += 46 + nameLength + extraLength + commentLength
        }
        guard cursor == end else { throw PrintError.invalidArtifact }
        return CentralDirectory(records: records)
    }

    /// Entry names must stay relative, single-purpose paths. Anything with
    /// traversal, absolute roots, Windows separators, NULs or drive letters is
    /// a hostile archive, not a sliced plate container.
    static func safeEntryName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count < 1024, !name.hasPrefix("/"), !name.hasPrefix("~"),
              !name.contains("\\"), !name.contains(":"), !name.contains("\0"),
              !name.split(separator: "/").contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        return true
    }

    static func plateNumber(_ name: String) -> Int? {
        let lowered = name.lowercased()
        guard lowered.hasPrefix(entryPrefix), lowered.hasSuffix(entrySuffix) else { return nil }
        let stem = lowered.dropFirst(entryPrefix.count).dropLast(entrySuffix.count)
        guard stem.hasPrefix(plateStem) else { return nil }
        let digits = stem.dropFirst(plateStem.count)
        guard !digits.isEmpty, digits.count <= 6, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(digits), value > 0 else { return nil }
        return value
    }

    // MARK: - Entry inflation

    private static func extract(_ record: CentralRecord, from archive: Data) throws -> Data {
        let bytes = [UInt8](archive)
        let at = record.localHeaderOffset
        guard at + 30 <= bytes.count,
              bytes[at] == 0x50, bytes[at + 1] == 0x4b, bytes[at + 2] == 0x03, bytes[at + 3] == 0x04 else {
            throw PrintError.invalidArtifact
        }
        let nameLength = Int(u16(bytes, at + 26))
        let extraLength = Int(u16(bytes, at + 28))
        let dataStart = at + 30 + nameLength + extraLength
        guard dataStart <= bytes.count, record.compressedSize <= bytes.count - dataStart else {
            throw PrintError.invalidArtifact
        }
        try Task.checkCancellation()
        let compressed = Data(bytes[dataStart..<(dataStart + record.compressedSize)])
        let output: Data
        switch record.compression {
        case 0:
            guard record.compressedSize == record.uncompressedSize else { throw PrintError.invalidArtifact }
            output = compressed
        case 8:
            guard record.uncompressedSize > 0 else { throw PrintError.invalidArtifact }
            var inflated = Data(count: record.uncompressedSize)
            let written: Int = inflated.withUnsafeMutableBytes { dst in
                compressed.withUnsafeBytes { src in
                    guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstBase.assumingMemoryBound(to: UInt8.self), record.uncompressedSize,
                        srcBase.assumingMemoryBound(to: UInt8.self), compressed.count,
                        nil, COMPRESSION_ZLIB)
                }
            }
            guard written == record.uncompressedSize else { throw PrintError.invalidArtifact }
            output = inflated
        default:
            throw PrintError.unsupportedFormat
        }
        // The slicer wrote the CRC; a mismatch means corrupt bytes, never a
        // preview of the wrong toolpath.
        guard crc32(output) == record.crc32 else { throw PrintError.invalidArtifact }
        return output
    }

    // MARK: - CRC32 (ISO 3309, polynomial 0xEDB88320)

    static func crc32(_ data: Data) -> UInt32 {
        var table: [UInt32] = Array(repeating: 0, count: 256)
        for value in UInt32(0)..<256 {
            var remainder = value
            for _ in 0..<8 { remainder = remainder & 1 == 1 ? remainder >> 1 ^ 0xEDB88320 : remainder >> 1 }
            table[Int(value)] = remainder
        }
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }
}

extension PrintThreeMF {
    /// Geometry only, including nested production components. Never convert
    /// embedded G-code, material prescriptions or machine scripts to a model.
    public static func model(in archive: Data) throws -> PrintMesh {
        guard try plateEntries(in: archive).isEmpty else { throw PrintError.unsupportedFormat }
        let entries = try centralDirectory(in: archive).records.filter { $0.name.lowercased().hasSuffix(".model") }
        guard entries.count <= 128 else { throw PrintError.sizeLimit }
        var parts: [String: ThreeMFModelParser] = [:]
        var budget = maximumPlateBytes
        for entry in entries {
            try Task.checkCancellation()
            let path = entry.name.lowercased()
            guard parts[path] == nil, entry.uncompressedSize <= budget else { throw PrintError.invalidArtifact }
            budget -= entry.uncompressedSize
            let reader = ThreeMFModelParser(path: path)
            try reader.parse(extract(entry, from: archive))
            parts[path] = reader
        }
        guard let model = parts["3d/3dmodel.model"] else { throw PrintError.unsupportedFormat }
        var positions = [Float]()
        var remaining = 4096
        func emit(_ ref: ThreeMFModelParser.Reference, parent: simd_double4x4, depth: Int) throws {
            try Task.checkCancellation()
            remaining -= 1
            guard remaining >= 0, depth <= 32 else { throw PrintError.sizeLimit }
            guard let part = parts[ref.path], let object = part.objects[ref.id] else { throw PrintError.invalidMesh }
            let transform = parent * ref.transform
            let determinant = simd_determinant(transform)
            guard determinant.isFinite, determinant != 0 else { throw PrintError.invalidMesh }
            if !object.components.isEmpty {
                for component in object.components { try emit(component, parent: transform, depth: depth + 1) }
                return
            }
            guard positions.count + object.triangles.count * 9 <= 9_000_000 else { throw PrintError.sizeLimit }
            for (index, triangle) in object.triangles.enumerated() {
                if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                for axis in 0..<3 {
                    let id = triangle[determinant < 0 ? 2 - axis : axis]
                    guard object.vertices.indices.contains(id) else { throw PrintError.invalidMesh }
                    let p = transform * object.vertices[id]
                    positions.append(Float(p.x)); positions.append(Float(p.y)); positions.append(Float(p.z))
                }
            }
        }
        for ref in model.build { try emit(ref, parent: matrix_identity_double4x4, depth: 0) }
        return try PrintMesh(positions: positions)
    }
}

import simd

/// Only mesh and component geometry from bounded, in-archive model parts.
private final class ThreeMFModelParser: NSObject, XMLParserDelegate {
    struct Reference {
        var path: String
        var id: Int
        var transform: simd_double4x4
    }
    final class Object {
        var vertices: [SIMD4<Double>] = []
        var triangles: [SIMD3<Int>] = []
        var components: [Reference] = []
    }

    let path: String
    var objects: [Int: Object] = [:]
    var build: [Reference] = []
    private var object: Object?
    private var ancestry: [String] = []
    private var scale = 1.0
    private var failure: Error?
    private var productionPrefix: String?

    init(path: String) { self.path = path }

    func parse(_ data: Data) throws {
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil,
              data.range(of: Data("<!DOCTYPE".utf8)) == nil else { throw PrintError.invalidArtifact }
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        let ok = parser.parse()
        if let failure { throw failure }
        guard ok, ancestry.isEmpty else { throw PrintError.invalidArtifact }
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes a: [String: String]) {
        do {
            try Task.checkCancellation()
            guard ancestry.count < 48 else { throw PrintError.sizeLimit }
            let parent = ancestry.last
            ancestry.append(element)
            func index(_ name: String) throws -> Int {
                guard let raw = a[name], let id = Int(raw), id >= 0 else { throw PrintError.invalidMesh }
                return id
            }
            func coordinate(_ name: String) throws -> Double {
                guard let raw = a[name], let value = Double(raw), value.isFinite else { throw PrintError.invalidMesh }
                return value * scale
            }
            func reference() throws -> Reference {
                var target = path
                for (key, value) in a where key.hasSuffix(":path") {
                    guard let productionPrefix, key == productionPrefix + ":path", value.hasPrefix("/"),
                          PrintThreeMF.safeEntryName(String(value.dropFirst())) else { throw PrintError.unsupportedFormat }
                    target = value.dropFirst().lowercased()
                }
                var transform = matrix_identity_double4x4
                if let raw = a["transform"] {
                    let items = raw.split(whereSeparator: \.isWhitespace)
                    guard items.count == 12 else { throw PrintError.invalidMesh }
                    for (i, text) in items.enumerated() {
                        guard let number = Double(text), number.isFinite else { throw PrintError.invalidMesh }
                        transform[i/3][i%3] = i >= 9 ? number * scale : number
                    }
                }
                return Reference(path: target, id: try index("objectid"), transform: transform)
            }
            switch element {
            case "model":
                guard parent == nil, a["xmlns"] == "http://schemas.microsoft.com/3dmanufacturing/core/2015/02" else {
                    throw PrintError.unsupportedFormat
                }
                productionPrefix = a.first { $0.key.hasPrefix("xmlns:") && $0.value == "http://schemas.microsoft.com/3dmanufacturing/production/2015/06" }.map { String($0.key.dropFirst(6)) }
                for ext in (a["requiredextensions"] ?? "").split(whereSeparator: \.isWhitespace) where String(ext) != productionPrefix {
                    throw PrintError.unsupportedFormat
                }
                let units = ["millimeter": 1.0, "micron": 0.001, "centimeter": 10, "inch": 25.4, "foot": 304.8, "meter": 1000]
                guard let value = units[a["unit"] ?? "millimeter"] else { throw PrintError.unsupportedFormat }
                scale = value
            case "object":
                let id = try index("id")
                guard parent == "resources", id > 0, objects[id] == nil, objects.count < 4096,
                      object == nil, (a["type"] ?? "model") == "model" else { throw PrintError.unsupportedFormat }
                object = Object(); objects[id] = object
            case "vertex":
                guard parent == "vertices", let object, object.vertices.count < 3_000_000 else { throw PrintError.invalidMesh }
                object.vertices.append(try SIMD4(coordinate("x"), coordinate("y"), coordinate("z"), 1))
            case "triangle":
                guard parent == "triangles", let object, object.triangles.count < 1_000_000 else { throw PrintError.invalidMesh }
                object.triangles.append(try SIMD3(index("v1"), index("v2"), index("v3")))
            case "component":
                guard parent == "components", let object, object.components.count < 4096 else { throw PrintError.invalidMesh }
                object.components.append(try reference())
            case "item":
                guard parent == "build", build.count < 4096 else { throw PrintError.invalidMesh }
                switch a["printable"] ?? "1" {
                case "1", "true": build.append(try reference())
                case "0", "false": break
                default: throw PrintError.invalidMesh
                }
            default:
                if parent == nil { throw PrintError.unsupportedFormat }
            }
        } catch { failure = error; parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if elementName == "object" {
            guard let object, object.components.isEmpty != object.triangles.isEmpty else {
                failure = PrintError.invalidMesh; parser.abortParsing(); return
            }
            self.object = nil
        }
        _ = ancestry.popLast()
    }
}
