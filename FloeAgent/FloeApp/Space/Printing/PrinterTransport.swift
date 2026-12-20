// SPDX-License-Identifier: MPL-2.0
import Foundation
import CryptoKit
import Darwin
import os

nonisolated enum PrinterIssue: Error, Equatable {
    case address, credential, unauthorized, unsupported, malformed, conflict, stale, unknown, remoteStart, notFound, storage
}

nonisolated struct PrinterDestination: Codable, Sendable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case moonraker = "Moonraker"
        case octoPrint = "OctoPrint"
    }

    let id: UUID
    let name: String
    let kind: Kind
    let address: String
    let needsKey: Bool

    func baseURL() throws -> URL {
        guard let parts = URLComponents(string: address),
              parts.scheme == "http" || parts.scheme == "https",
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.query == nil,
              parts.path == "" || parts.path == "/", (1...65535).contains(parts.port ?? 80),
              let url = parts.url else { throw PrinterIssue.address }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let a = UInt32(bigEndian: ipv4.s_addr)
            guard a >> 24 == 10 || a >> 20 == 0xac1 || a >> 16 == 0xc0a8 || a == 0x7f000001 else {
                throw PrinterIssue.address
            }
        } else {
            guard host.hasSuffix(".local"), host.utf8.count <= 253,
                  host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      (1...63).contains(label.count) && !label.hasPrefix("-") && !label.hasSuffix("-") &&
                      label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  }) else { throw PrinterIssue.address }
        }
        return url
    }
}

nonisolated struct PrinterReceipt: Codable, Identifiable, Sendable, Equatable {
    enum Phase: String, Codable, Sendable {
        case sending, absent, notSent, uncertain, received, printing, paused, finished, failed, cancelled, other, unknown
        var terminal: Bool { self == .absent || self == .notSent || self == .finished || self == .failed || self == .cancelled }
        /// Confirmed uploads whose remote bytes may be explicitly reused by
        /// another plate. Interrupted, missing or failed attempts never qualify.
        var canServeAsReuseSource: Bool {
            switch self {
            case .received, .other, .printing, .paused, .finished: true
            case .sending, .absent, .notSent, .uncertain, .failed, .cancelled, .unknown: false
            }
        }
    }
    let id: UUID
    let printer: UUID
    let project: UUID
    let plate: UUID
    let revision: UInt64
    let digest: String
    let byteCount: Int
    let created: Date
    var phase: Phase
    var fraction: Double?
    var lastUpdate: Date?
    var observedRunning = false
    /// Populated only by an explicit user-confirmed reuse of another plate's
    /// verified remote upload. A matching digest alone never sets this.
    var remoteFilename: String? = nil
    var reusedFrom: UUID? = nil

    init(id: UUID, printer: UUID, project: UUID, plate: UUID, revision: UInt64,
         digest: String, byteCount: Int, created: Date, phase: Phase,
         fraction: Double? = nil, lastUpdate: Date? = nil, observedRunning: Bool = false,
         remoteFilename: String? = nil, reusedFrom: UUID? = nil) {
        self.id = id; self.printer = printer; self.project = project; self.plate = plate
        self.revision = revision; self.digest = digest; self.byteCount = byteCount
        self.created = created; self.phase = phase; self.fraction = fraction
        self.lastUpdate = lastUpdate; self.observedRunning = observedRunning
        self.remoteFilename = remoteFilename.flatMap { Self.isValidRemoteFilename($0) ? $0 : nil }
        self.reusedFrom = reusedFrom
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        printer = try container.decode(UUID.self, forKey: .printer)
        project = try container.decode(UUID.self, forKey: .project)
        plate = try container.decode(UUID.self, forKey: .plate)
        revision = try container.decode(UInt64.self, forKey: .revision)
        digest = try container.decode(String.self, forKey: .digest)
        byteCount = try container.decode(Int.self, forKey: .byteCount)
        created = try container.decode(Date.self, forKey: .created)
        phase = try container.decode(Phase.self, forKey: .phase)
        fraction = try container.decodeIfPresent(Double.self, forKey: .fraction)
        lastUpdate = try container.decodeIfPresent(Date.self, forKey: .lastUpdate)
        observedRunning = try container.decodeIfPresent(Bool.self, forKey: .observedRunning) ?? false
        let candidate = try container.decodeIfPresent(String.self, forKey: .remoteFilename)
        remoteFilename = candidate.flatMap { Self.isValidRemoteFilename($0) ? $0 : nil }
        let source = try container.decodeIfPresent(UUID.self, forKey: .reusedFrom)
        reusedFrom = remoteFilename == nil ? nil : source
    }

    static func isValidRemoteFilename(_ name: String) -> Bool {
        guard name.hasPrefix("Floe-"), name.hasSuffix(".gcode"), name.utf8.count == 47 else { return false }
        let stem = name.dropFirst(5).dropLast(6)
        return stem == stem.lowercased() && UUID(uuidString: String(stem)) != nil
    }

    var filename: String {
        if let remoteFilename, Self.isValidRemoteFilename(remoteFilename) { return remoteFilename }
        return "Floe-" + id.uuidString.lowercased() + ".gcode"
    }
}

/// One read-only snapshot of the job currently selected on a printer.
nonisolated struct PrinterLiveStatus: Sendable, Equatable {
    let filename: String?
    let state: String
    let fraction: Double?
}

nonisolated struct PrintPlateDeliverySummary: Sendable, Equatable {
    let plateID: UUID
    let latest: PrinterReceipt?
    let latestMatchesCurrentSlice: Bool
    let activeCount: Int
    let totalCount: Int
    /// Newest receipt matching this plate's fresh, verified slice. `latest` is
    /// the newest attempt even when the plate has since changed or failed.
    let current: PrinterReceipt?

    init(plateID: UUID, latest: PrinterReceipt?, latestMatchesCurrentSlice: Bool,
         activeCount: Int, totalCount: Int, current: PrinterReceipt? = nil) {
        self.plateID = plateID; self.latest = latest
        self.latestMatchesCurrentSlice = latestMatchesCurrentSlice
        self.activeCount = activeCount; self.totalCount = totalCount
        self.current = current
    }
}

/// Pure receipt recovery and per-plate matching, independent of UIKit,
/// Keychain or network access. Interrupted uploads are never treated as
/// delivered, and matching a plate never authorizes sending or starting a job.
nonisolated enum PrintDeliveryRecovery {
    static func restoredJobs(_ jobs: [PrinterReceipt]) -> [PrinterReceipt] {
        jobs.map { job in
            guard job.phase == .sending else { return job }
            var copy = job; copy.phase = .uncertain; return copy
        }
    }

    static func summarize(plateID: UUID, plateResultAsset: String?, plateResultIsCurrent: Bool = true,
                          receipts: [PrinterReceipt]) -> PrintPlateDeliverySummary {
        let mine = receipts.filter { $0.plate == plateID }.sorted {
            $0.created == $1.created ? $0.id.uuidString > $1.id.uuidString : $0.created > $1.created
        }
        let digest = plateResultAsset.flatMap { asset -> String? in
            let stem = (asset as NSString).deletingPathExtension
            return stem.isEmpty ? nil : stem
        }
        let latest = mine.first
        let current = plateResultIsCurrent
            ? digest.flatMap { value in mine.first(where: { $0.digest == value && $0.phase != .notSent && $0.phase != .absent }) }
            : nil
        let matches = plateResultIsCurrent && latest != nil && digest != nil && latest?.digest == digest
        return PrintPlateDeliverySummary(plateID: plateID, latest: latest, latestMatchesCurrentSlice: matches,
                                         activeCount: mine.filter { !$0.phase.terminal }.count, totalCount: mine.count,
                                         current: current)
    }

    /// Confirmed uploads of identical bytes on another plate of the same
    /// project and printer. These are candidates for explicit user reuse only;
    /// their progress is never attached to a plate implicitly.
    static func reusableSources(project: UUID, printer: UUID, excludingPlate: UUID,
                                digest: String, byteCount: Int, receipts: [PrinterReceipt]) -> [PrinterReceipt] {
        receipts.filter {
            $0.project == project && $0.printer == printer && $0.plate != excludingPlate &&
            $0.digest == digest && $0.byteCount == byteCount && $0.phase.canServeAsReuseSource
        }.sorted { $0.created > $1.created }
    }

    /// Applies one shared printer snapshot to one receipt. Only an exact
    /// filename match may adopt the snapshot's state, progress or completion;
    /// other plates never inherit another file's finished state or fraction.
    static func reconcile(_ job: PrinterReceipt, with live: PrinterLiveStatus,
                          kind: PrinterDestination.Kind, at date: Date = Date()) -> PrinterReceipt {
        var result = job
        result.lastUpdate = date
        result.fraction = nil
        guard live.filename == job.filename else {
            result.phase = job.observedRunning ? .unknown : ((live.filename ?? "").isEmpty ? .received : .other)
            return result
        }
        result.fraction = live.fraction.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
        // An explicitly reused remote file can still be the printer's previous
        // completed/stopped job. Do not inherit that earlier run's terminal
        // state or fraction until this receipt has actually been observed running.
        let awaitingFirstRun = job.reusedFrom != nil && !job.observedRunning
        switch live.state.lowercased() {
        case "printing", "starting", "resuming", "finishing": result.phase = .printing; result.observedRunning = true
        case "paused", "pausing": result.phase = .paused; result.observedRunning = true
        case "complete", "completed":
            if awaitingFirstRun { result.phase = .received; result.fraction = nil } else { result.phase = .finished }
        case "error", "failed":
            if awaitingFirstRun { result.phase = .received; result.fraction = nil } else { result.phase = .failed }
        case "cancelled", "canceled":
            if awaitingFirstRun { result.phase = .received; result.fraction = nil } else { result.phase = .cancelled }
        case "operational" where kind == .octoPrint && job.observedRunning && result.fraction == 1: result.phase = .finished
        default: result.phase = job.observedRunning ? .unknown : .received
        }
        return result
    }
}

private nonisolated final class PrinterRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Progress = @Sendable (Double) -> Void
    private let progress: Progress?
    // All mutable fields are accessed on the serial delegate queue after resume().
    private var continuation: CheckedContinuation<Data, Error>?
    private var responseData = Data()
    private let limit = 512 * 1024
    private var tooLarge = false
    init(progress: Progress?) { self.progress = progress }

    func execute(_ request: URLRequest, file: URL?) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = file == nil ? 30 : 900
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let active = OSAllocatedUnfairLock<URLSessionTask?>(initialState: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { reply in
                continuation = reply
                let task: URLSessionTask
                if let file { task = session.uploadTask(with: request, fromFile: file) }
                else { task = session.dataTask(with: request) }
                active.withLock { $0 = task }
                if Task.isCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: { active.withLock { $0 }?.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend totalBytesExpected: Int64) {
        if totalBytesExpected > 0 { progress?(Double(totalBytesSent) / Double(totalBytesExpected)) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= limit - responseData.count else { tooLarge = true; dataTask.cancel(); return }
        responseData.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let reply = continuation else { return }
        continuation = nil
        if tooLarge { reply.resume(throwing: PrinterIssue.malformed); return }
        if let error { reply.resume(throwing: error); return }
        switch (task.response as? HTTPURLResponse)?.statusCode {
        case 200, 201: reply.resume(returning: responseData)
        case 401, 403: reply.resume(throwing: PrinterIssue.unauthorized)
        case 409: reply.resume(throwing: PrinterIssue.conflict)
        case 404: reply.resume(throwing: PrinterIssue.notFound)
        default: reply.resume(throwing: PrinterIssue.unsupported)
        }
    }
}

nonisolated struct PrinterTransport: Sendable {
    typealias Object = [String: Any]
    let printer: PrinterDestination
    let key: String

    private func request(_ endpoint: String, body: URL? = nil, boundary: String? = nil,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws -> Object {
        guard let url = URL(string: endpoint, relativeTo: try printer.baseURL())?.absoluteURL else { throw PrinterIssue.address }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        if printer.needsKey {
            guard !key.isEmpty, key.utf8.count <= 512, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw PrinterIssue.credential }
            request.setValue(key, forHTTPHeaderField: "X-Api-Key")
        }
        if let boundary {
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        }
        try Task.checkCancellation()
        let data = try await PrinterRequest(progress: progress).execute(request, file: body)
        guard let object = try JSONSerialization.jsonObject(with: data) as? Object else { throw PrinterIssue.malformed }
        return object
    }

    func check() async throws {
        switch printer.kind {
        case .moonraker:
            let reply = try await request("/server/info")
            guard let info = reply["result"] as? Object, info["moonraker_version"] is String,
                  (info["components"] as? [String])?.contains("file_manager") == true else { throw PrinterIssue.unsupported }
        case .octoPrint:
            let reply = try await request("/api/version")
            guard reply["api"] is String, reply["server"] is String else { throw PrinterIssue.unsupported }
            _ = try await request("/api/job")
        }
    }

    private func remoteSize(_ job: PrinterReceipt) async throws -> Int {
        switch printer.kind {
        case .moonraker:
            let reply = try await request("/server/files/metadata?filename=" + job.filename)
            guard let info = reply["result"] as? Object, info["filename"] as? String == job.filename,
                  let size = info["size"] as? Int else { throw PrinterIssue.malformed }
            if let checksum = info["checksum"] as? String, checksum.utf8.count == 64,
               checksum.lowercased() != job.digest.lowercased() { throw PrinterIssue.conflict }
            return size
        case .octoPrint:
            let reply = try await request("/api/files/local/" + job.filename)
            guard reply["path"] as? String == job.filename, reply["origin"] as? String == "local",
                  let size = reply["size"] as? Int else { throw PrinterIssue.malformed }
            return size
        }
    }

    /// Read-only verification before another plate explicitly reuses an
    /// already uploaded file. Never uploads, selects or starts anything.
    func verifyReusable(_ source: PrinterReceipt) async throws {
        guard printer.id == source.printer, source.phase.canServeAsReuseSource,
              source.byteCount > 0, source.digest.utf8.count == 64 else { throw PrinterIssue.stale }
        try Task.checkCancellation()
        guard try await remoteSize(source) == source.byteCount else { throw PrinterIssue.conflict }
    }

    func upload(_ job: PrinterReceipt, from url: URL, validate: @Sendable () async throws -> Void,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        guard job.printer == printer.id, job.phase == .sending, job.byteCount > 0, job.byteCount <= 128 * 1024 * 1024,
              url.pathExtension == "gcode", url.lastPathComponent == job.digest + ".gcode" else { throw PrinterIssue.stale }
        let boundary = "Floe-" + UUID().uuidString
        let multipart = FileManager.default.temporaryDirectory.appendingPathComponent(boundary)
        defer { try? FileManager.default.removeItem(at: multipart) }
        try stage(job, source: url, output: multipart, boundary: boundary)
        try await check()
        do {
            _ = try await remoteSize(job)
            throw PrinterIssue.conflict
        } catch PrinterIssue.notFound { }
        try await validate()
        let endpoint = printer.kind == .moonraker ? "/server/files/upload" : "/api/files/local"
        let reply = try await request(endpoint, body: multipart, boundary: boundary, progress: progress)
        if printer.kind == .moonraker {
            guard reply["print_started"] as? Bool == false, reply["print_queued"] as? Bool != true else { throw PrinterIssue.remoteStart }
            guard let item = reply["item"] as? Object, item["root"] as? String == "gcodes",
                  item["path"] as? String == job.filename else { throw PrinterIssue.malformed }
        } else {
            guard reply["effectivePrint"] as? Bool != true, reply["effectiveSelect"] as? Bool != true else {
                throw PrinterIssue.remoteStart
            }
            guard let files = reply["files"] as? Object, let item = files["local"] as? Object,
                  item["path"] as? String == job.filename else { throw PrinterIssue.malformed }
        }
        guard try await remoteSize(job) == job.byteCount else { throw PrinterIssue.conflict }
    }

    private func stage(_ job: PrinterReceipt, source: URL, output: URL, boundary: String) throws {
        guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw PrinterIssue.storage }
        let out = try FileHandle(forWritingTo: output)
        defer { try? out.close() }
        func append(_ text: String) throws { try out.write(contentsOf: Data(text.utf8)) }
        let fields = printer.kind == .moonraker ? ["root":"gcodes", "checksum":job.digest, "print":"false"] : ["select":"false","print":"false"]
        for (field, value) in fields {
            try append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"\r\n\r\n\(value)\r\n")
        }
        try append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(job.filename)\"\r\nContent-Type: application/octet-stream\r\n\r\n")
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var digest = SHA256()
        var total = 0
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            total += chunk.count
            guard total <= job.byteCount else { throw PrinterIssue.stale }
            digest.update(data: chunk)
            try out.write(contentsOf: chunk)
        }
        guard total == job.byteCount, digest.finalize().map({ String(format: "%02x", $0) }).joined() == job.digest else { throw PrinterIssue.stale }
        try append("\r\n--\(boundary)--\r\n")
    }

    /// Fetches the printer's currently selected job once. Callers tracking
    /// several plates on one printer share this snapshot across all of them.
    func liveStatus() async throws -> PrinterLiveStatus {
        switch printer.kind {
        case .moonraker:
            let reply = try await request("/printer/objects/query?print_stats&virtual_sdcard")
            guard let root = reply["result"] as? Object, let status = root["status"] as? Object,
                  let stats = status["print_stats"] as? Object, let state = stats["state"] as? String else { throw PrinterIssue.malformed }
            return PrinterLiveStatus(filename: stats["filename"] as? String, state: state,
                                     fraction: (status["virtual_sdcard"] as? Object)?["progress"] as? Double)
        case .octoPrint:
            let reply = try await request("/api/job")
            guard let state = reply["state"] as? String else { throw PrinterIssue.malformed }
            let file = (reply["job"] as? Object)?["file"] as? Object
            let name = file?["origin"] as? String == "local" ? file?["path"] as? String : nil
            return PrinterLiveStatus(filename: name, state: state,
                                     fraction: ((reply["progress"] as? Object)?["completion"] as? Double).map { $0 / 100 })
        }
    }

    /// Reconciles one receipt against an already fetched snapshot, verifying
    /// this receipt's own remote file size without re-querying the live job.
    func reconcile(_ job: PrinterReceipt, with live: PrinterLiveStatus) async throws -> PrinterReceipt {
        guard printer.id == job.printer, !job.phase.terminal else { throw PrinterIssue.stale }
        do {
            guard try await remoteSize(job) == job.byteCount else { throw PrinterIssue.conflict }
        } catch PrinterIssue.notFound where !job.observedRunning {
            // A missing status endpoint or a lost connection cannot confirm absence.
            try await check()
            var result = job
            result.lastUpdate = Date(); result.phase = .absent; result.fraction = nil
            return result
        }
        return PrintDeliveryRecovery.reconcile(job, with: live, kind: printer.kind)
    }

    func status(_ job: PrinterReceipt) async throws -> PrinterReceipt {
        guard printer.id == job.printer else { throw PrinterIssue.stale }
        if job.phase.terminal { return job }
        let live = try await liveStatus()
        return try await reconcile(job, with: live)
    }
}
