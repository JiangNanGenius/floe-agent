// SPDX-License-Identifier: MPL-2.0
import Foundation
import simd
import Darwin

public enum ManufacturingArchive {
    public static let archiveByteLimit = 64_000_000
    public static let draftByteLimit = 32_000_000

    /// Verify a private sibling before replacing a reusable result. A failed
    /// export must leave the last successfully delivered file untouched.
    public static func writeVerified(_ data: Data, to url: URL, limit: Int) throws {
        guard url.isFileURL, !data.isEmpty, data.count <= limit else {
            throw ManufacturingError.archive("empty or oversized output")
        }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".machining-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        let bytes = try Data(contentsOf: temporary, options: .mappedIfSafe)
        guard bytes == data else { throw ManufacturingError.archive("output verification failed") }
        guard rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private struct Envelope: Codable {
        var formatVersion: Int
        var study: ManufacturingStudy
        var artifact: ManufacturingArtifact
        var artifactSHA256: String
        var previousStudy: ManufacturingStudy?
        var previousFingerprint: String?
    }
    public static func save(study: ManufacturingStudy, artifact: ManufacturingArtifact, to url: URL) throws {
        try writeVerified(prepare(study:study,artifact:artifact), to:url, limit:archiveByteLimit)
    }

    /// Validate the encoded representation before publishing it. A caller
    /// may do this off the main actor, then recheck ownership before writing.
    package static func prepare(study: ManufacturingStudy, artifact: ManufacturingArtifact, previous: ManufacturingStudy? = nil) throws -> Data {
        try prepareWithHistory(study: study, artifact: artifact, previous: previous).0
    }
    package static func prepareWithHistory(study: ManufacturingStudy, artifact: ManufacturingArtifact,
                                           previous: ManufacturingStudy?) throws -> (Data, ManufacturingStudy?) {
        try study.validate()
        guard artifact.studyID == study.id, artifact.inputSHA256 == (try study.fingerprint()) else { throw ManufacturingError.stale }
        guard artifact.startingStockSHA256 == nil else { throw ManufacturingError.archive("continued jobs must be saved in their complete cell archive") }
        try artifact.result.validate(for: study)
        let body = try ManufacturingStudy.encoder.encode(artifact)
        let envelope = Envelope(formatVersion:1,study:study,artifact:artifact,artifactSHA256:ManufacturingStudy.digest(body))
        var data = try ManufacturingStudy.encoder.encode(envelope)
        // The comparison is optional. A large history entry must not prevent
        // saving a result that fits the existing archive limit.
        if let previous, previous.id == study.id, previous.cam != nil, study.cam != nil,
           previous != study, data.count < archiveByteLimit {
            var history = envelope
            history.previousStudy = previous
            history.previousFingerprint = try previous.fingerprint()
            let candidate = try ManufacturingStudy.encoder.encode(history)
            if candidate.count <= archiveByteLimit { data = candidate }
        }
        let (input, output, retained) = try decode(data)
        guard input == study, output.inputSHA256 == artifact.inputSHA256 else { throw ManufacturingError.stale }
        return (data, retained)
    }
    public static func open(_ url: URL) throws -> (ManufacturingStudy,ManufacturingArtifact) {
        let (study, result, _) = try openWithHistory(url)
        return (study, result)
    }
    package static func openWithHistory(_ url: URL) throws -> (ManufacturingStudy, ManufacturingArtifact, ManufacturingStudy?) {
        let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max
        guard size <= archiveByteLimit else { throw ManufacturingError.archive("file budget") }
        return try decode(Data(contentsOf:url))
    }
    private static func decode(_ data:Data) throws -> (ManufacturingStudy, ManufacturingArtifact, ManufacturingStudy?) {
        guard data.count <= archiveByteLimit else { throw ManufacturingError.archive("file budget") }
        let envelope = try JSONDecoder().decode(Envelope.self,from:data)
        guard envelope.formatVersion == 1 else { throw ManufacturingError.archive("unsupported version; original bytes retained") }
        try envelope.study.validate()
        let artifact = envelope.artifact
        guard artifact.startingStockSHA256 == nil, artifact.studyID == envelope.study.id,
              artifact.inputSHA256 == (try envelope.study.fingerprint()),
              envelope.artifactSHA256 == ManufacturingStudy.digest(try ManufacturingStudy.encoder.encode(artifact)) else { throw ManufacturingError.archive("source/result digest mismatch") }
        try artifact.result.validate(for:envelope.study)
        if let previous = envelope.previousStudy {
            try previous.validate()
            guard previous.id == envelope.study.id, try previous.fingerprint() == envelope.previousFingerprint else {
                throw ManufacturingError.archive("comparison study mismatch")
            }
        } else if envelope.previousFingerprint != nil { throw ManufacturingError.archive("missing comparison study") }
        return (envelope.study, artifact, envelope.previousStudy)
    }
    public static func stl(_ result: ManufacturingResult) throws -> Data {
        guard (1...180_000).contains(result.triangles.count) else { throw ManufacturingError.archive("mesh budget") }
        var data = Data("Floe native manufacturing prototype; sampled stock".utf8)
        data.append(Data(repeating:0,count:max(0,80-data.count)))
        func append<T>(_ value: T) { var v = value; withUnsafeBytes(of:&v) { data.append(contentsOf:$0) } }
        append(UInt32(result.triangles.count).littleEndian)
        for triangle in result.triangles {
            guard triangle.count == 3, triangle.allSatisfy({ result.vertices.indices.contains($0) }) else { throw ManufacturingError.archive("mesh indices") }
            let points = try triangle.map { index -> SIMD3<Float> in
                let p = result.vertices[index]
                guard p.count == 3, p.allSatisfy({ $0.isFinite && abs($0) < 100_000 }) else { throw ManufacturingError.archive("mesh coordinate") }
                return SIMD3(Float(p[0]),Float(p[1]),Float(p[2]))
            }
            // Check the coordinates the STL reader will actually see. A small
            // stock facet may be valid even when its squared cross product
            // falls below 1e-16. Reject triangles collapsed by Float rounding.
            let a = SIMD3<Double>(points[0])
            let raw = simd_cross(SIMD3<Double>(points[1])-a,SIMD3<Double>(points[2])-a)
            guard simd_length(raw) > ManufacturingCAM.Mesh.minimumDoubleAreaMM2 else {
                throw ManufacturingError.archive("degenerate STL face")
            }
            for p in [SIMD3<Float>(simd_normalize(raw))]+points {
                for value in [p.x,p.y,p.z] { append(value.bitPattern.littleEndian) }
            }
            append(UInt16(0))
        }
        return data
    }
    public static func toolpath(_ result: ManufacturingResult) throws -> Data {
        guard let timeline = result.cuttingTimeline else { return try ManufacturingStudy.encoder.encode(result.paths) }
        struct TimedPaths: Encodable {
            let formatVersion = 2
            let units = "mm, seconds, rpm, mm/min"
            let scope: String
            let paths: [ManufacturingResult.Path]
            let cuttingTimeline: CuttingTimeline
        }
        return try ManufacturingStudy.encoder.encode(TimedPaths(scope:timeline.formatVersion == 2 ? "explicit linear motion and dwell; excludes missing links, acceleration, spindle transients, tool changes and rotary-axis time" : "nominal linear cutting paths; no rapid links, acceleration, spindle transients, tool changes or A/C time",paths:result.paths,cuttingTimeline:timeline))
    }
}
