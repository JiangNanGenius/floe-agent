// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeOrbit

/// CelesTrak GP elements for active satellites. Observer coordinates never enter the cache or request.
public struct ActiveSky: Sendable {
    static let source = URL(string: "https://celestrak.org/NORAD/elements/gp.php?GROUP=active&FORMAT=csv")!
    static let maximumBytes = 8 * 1024 * 1024
    static let interval: TimeInterval = 7200
    static let header = "OBJECT_NAME,OBJECT_ID,EPOCH,MEAN_MOTION,ECCENTRICITY,INCLINATION,RA_OF_ASC_NODE,ARG_OF_PERICENTER,MEAN_ANOMALY,EPHEMERIS_TYPE,CLASSIFICATION_TYPE,NORAD_CAT_ID,ELEMENT_SET_NO,REV_AT_EPOCH,BSTAR,MEAN_MOTION_DOT,MEAN_MOTION_DDOT"

    private struct Orbit: Sendable {
        let id: Int
        let name: String
        let elements: FloeElements
    }
    private let orbits: [Orbit]
    public let fetchedAt: Date
    public var count: Int { orbits.count }

    public func isCurrent(at time: Date) -> Bool {
        (0..<86400).contains(time.timeIntervalSince(fetchedAt))
    }

    init(csv data: Data, fetchedAt: Date) throws {
        guard data.count <= Self.maximumBytes, data.last == 10,
              let text = String(data: data, encoding: .utf8),
              fetchedAt.timeIntervalSince1970.isFinite else { throw GPSSky.Issue.invalidAlmanac }
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        guard let header = lines.next(), header == Self.header else { throw GPSSky.Issue.invalidAlmanac }
        var ids = Set<Int>()
        var records: [Orbit] = []
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        while let line = lines.next() {
            if ids.count.isMultiple(of: 256) { try Task.checkCancellation() }
            guard line.utf8.count <= 512, ids.count < 60_000 else { throw GPSSky.Issue.invalidAlmanac }
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count == 17, f[9] == "0", f[10] == "U", !f[0].isEmpty, f[0].utf8.count <= 96,
                  let id = Int(f[11]), (1...999_999_999).contains(id), ids.insert(id).inserted,
                  let date = try? format.parse(String(f[2]) + "Z"),
                  let motion = Double(f[3]), (0.05...18).contains(motion),
                  let e = Double(f[4]), (0..<1).contains(e),
                  let inclination = Double(f[5]), (0...180).contains(inclination),
                  let node = Double(f[6]), (0...360).contains(node),
                  let perigee = Double(f[7]), (0...360).contains(perigee),
                  let anomaly = Double(f[8]), (0...360).contains(anomaly),
                  let drag = Double(f[14]), abs(drag) <= 100
            else { throw GPSSky.Issue.invalidAlmanac }
            guard abs(fetchedAt.timeIntervalSince(date)) < 7 * 86400 else { continue }
            let elements = FloeElements(epoch: date.timeIntervalSince1970, motion: motion, eccentricity: e,
                                        inclination: inclination, node: node, perigee: perigee, anomaly: anomaly, drag: drag)
            records.append(Orbit(id: id, name: String(f[0]), elements: elements))
        }
        guard !ids.isEmpty else { throw GPSSky.Issue.invalidAlmanac }
        guard !records.isEmpty else { throw GPSSky.Issue.expired }
        self.fetchedAt = fetchedAt
        orbits = records
    }

    /// SGP4 returns TEME. Rotate the WGS84 observer by Greenwich sidereal time
    /// (UTC approximates UT1) and project into the local east/north/up basis.
    @concurrent public func aboveHorizon(for fix: ToolboxLocationFix, at time: Date) async throws -> [GPSSky.Satellite] {
        guard fix.isFresh(at: time) else { throw GPSSky.Issue.noLocation }
        guard isCurrent(at: time) else { throw GPSSky.Issue.expired }
        let seconds = time.timeIntervalSince1970
        let lat = fix.latitude * .pi / 180
        let theta = floeSiderealTime(seconds) + fix.longitude * .pi / 180
        let sl = sin(lat), cl = cos(lat), st = sin(theta), ct = cos(theta)
        let e2 = 6.6943799901413165e-3
        let n = 6_378_137 / sqrt(1 - e2 * sl * sl)
        var items = [GPSSky.Satellite]()
        for (i, orbit) in orbits.enumerated() {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            var r = FloePosition()
            guard floePositionAt(orbit.elements, seconds, &r) else { continue }
            let parallel = ct * r.x + st * r.y - n * cl
            let height = r.z - n * (1 - e2) * sl
            let up = cl * parallel + sl * height
            guard up > 0 else { continue }
            let east = -st * r.x + ct * r.y
            let north = -sl * parallel + cl * height
            let az = atan2(east, north) * 180 / .pi
            items.append(.init(id: orbit.id, name: orbit.name, azimuth: az < 0 ? az + 360 : az,
                               elevation: atan2(up, hypot(east, north)) * 180 / .pi))
        }
        return items.sorted { $0.elevation == $1.elevation ? $0.id < $1.id : $0.elevation > $1.elevation }
    }
}

public actor ActiveSkyStore {
    public static let shared = ActiveSkyStore(
        cache: URL.cachesDirectory.appending(path: "FloeToolbox-CelesTrak-active.csv"),
        download: { try await GPSSkyStore.fetch(activeCatalogue: true) })
    private let cache: URL?
    private let download: @Sendable () async throws -> Data
    private let clock: @Sendable () -> Date
    private var current: ActiveSky?
    private var inFlight: Task<ActiveSky, Error>?
    private var checkedDisk = false
    private var lastAttempt: Date?

    init(cache: URL?, clock: @escaping @Sendable () -> Date = { .now },
         download: @escaping @Sendable () async throws -> Data) {
        self.cache = cache
        self.clock = clock
        self.download = download
    }

    public func cached() -> ActiveSky? {
        if !checkedDisk {
            checkedDisk = true
            if let cache, let attributes = try? cache.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
               let size = attributes.fileSize, size <= ActiveSky.maximumBytes,
               let date = attributes.contentModificationDate, (0..<86400).contains(clock().timeIntervalSince(date)),
               let bytes = try? Data(contentsOf: cache) {
                current = try? ActiveSky(csv: bytes, fetchedAt: date)
            }
        }
        return current
    }

    public func refresh() async throws -> ActiveSky {
        if let inFlight { return try await inFlight.value }
        let now = clock()
        if let sky = cached(), (0..<ActiveSky.interval).contains(now.timeIntervalSince(sky.fetchedAt)) { return sky }
        if let lastAttempt, (0..<60).contains(now.timeIntervalSince(lastAttempt)) { throw GPSSky.Issue.unavailable }
        lastAttempt = now
        let job = Task { [download, clock, cache] in
            let data = try await download()
            let sky = try ActiveSky(csv: data, fetchedAt: clock())
            if let cache { try? data.write(to: cache, options: .atomic) }
            return sky
        }
        inFlight = job
        defer { inFlight = nil }
        let next = try await job.value
        current = next
        return next
    }
}
