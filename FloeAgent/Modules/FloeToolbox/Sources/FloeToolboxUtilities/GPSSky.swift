// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Local, geometric GPS sky prediction. No receiver, antenna or signal measurements.
public struct GPSSky: Sendable {
    public struct Satellite: Identifiable, Equatable, Sendable {
        public let id: Int // GPS PRN in the YUMA view, NORAD number in the active catalogue
        public let name: String?
        public let azimuth: Double // degrees clockwise from true north
        public let elevation: Double

        public var isStarlink: Bool { group == .starlink }
        public let group: Filter

        /// Signed shortest turn from the top of a level screen (true north).
        public func turn(from heading: Int) -> Int {
            (Int(azimuth.rounded()) - heading + 540) % 360 - 180
        }

        /// Octants, clockwise from true north.
        public var octant: Int { Int((azimuth + 22.5) / 45) % 8 }

        init(id: Int, name: String? = nil, azimuth: Double, elevation: Double) {
            self.id = id
            self.name = name
            self.group = Filter.classify(name)
            self.azimuth = azimuth
            self.elevation = elevation
        }
    }

    public enum Filter: CaseIterable, Sendable {
        case gps, glonass, beidou, galileo, starlink, oneWeb, stations, regional, other, all, high

        // GP Active has names, not a guaranteed constellation field. Match
        // recognizable catalogue names only. An unnamed YUMA entry is a GPS PRN.
        fileprivate static func classify(_ name: String?) -> Self {
            guard let name else { return .gps }
            let value = name.uppercased()
            if value.hasPrefix("STARLINK-") { return .starlink }
            if value.hasPrefix("ONEWEB-") { return .oneWeb }
            if value.hasPrefix("NAVSTAR ") || value.hasPrefix("GPS ") { return .gps }
            if value.contains("GLONASS") { return .glonass }
            if value.hasPrefix("BEIDOU-") || value.hasPrefix("BEIDOU ") { return .beidou }
            if value.contains("GALILEO") { return .galileo }
            if value.hasPrefix("ISS (") || value.hasPrefix("CSS (") { return .stations }
            if value.hasPrefix("QZS-") || value.hasPrefix("IRNSS-") { return .regional }
            return .all
        }

        /// Filter only the current above-horizon prediction. Do not reinterpret
        /// the catalogue as receiver locks or optical visibility.
        public func matches(_ items: [Satellite], query: String, highOnly: Bool = false) -> [Satellite] {
            let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if self == .all && !highOnly && key.isEmpty { return items }
            return items.filter { satellite in
                if highOnly && satellite.elevation < 45 { return false }
                switch self {
                case .all: break
                case .high: guard satellite.elevation >= 45 else { return false }
                case .other: guard !satellite.isStarlink else { return false }
                default: guard satellite.group == self else { return false }
                }
                return key.isEmpty || String(satellite.id).contains(key)
                    || satellite.name?.localizedCaseInsensitiveContains(key) == true
            }
        }
    }

    public enum Issue: Error, Equatable, Sendable {
        case invalidAlmanac, expired, noLocation, unavailable
    }

    public let epoch: Date
    public let fetchedAt: Date
    private let orbits: [Orbit]
    static let maximumBytes = 64 * 1024
    // USNO: GPS − UTC since 2017-01-01. Revisit when a leap second is announced.
    private static let gpsOrigin = Date(timeIntervalSince1970: 315_964_800 - 18)
    private static let week = 604_800.0

    /// IS-GPS-200N §20.3.3.5.2.2: the reference time normally lies in the
    /// future. Enforce the normal ±3.5 day window, even on an offline reopen.
    public func isCurrent(at time: Date) -> Bool {
        abs(time.timeIntervalSince(epoch)) < Self.week / 2
    }

    private struct Orbit: Sendable {
        let prn: Int
        let e, inclination, rate, axis, node, perigee, anomaly, toa: Double
    }

    init(yuma data: Data, fetchedAt: Date) throws {
        guard data.count <= Self.maximumBytes, let text = String(data: data, encoding: .ascii),
              fetchedAt.timeIntervalSince1970.isFinite else { throw Issue.invalidAlmanac }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // GPS ICD-240, Fig. 40-2. Require complete, uniquely identified
        // records and a single epoch. Reject partial last rows and HTML.
        let names = ["ID", "Health", "Eccentricity", "TimeofApplicability(s)", "OrbitalInclination(rad)",
                     "RateofRightAscen(r/s)", "SQRT(A)(m1/2)", "RightAscenatWeek(rad)", "ArgumentofPerigee(rad)",
                     "MeanAnom(rad)", "Af0(s)", "Af1(s/s)", "week"]
        let length = names.count + 1
        guard (1...32).contains(lines.count / length), lines.count % length == 0 else { throw Issue.invalidAlmanac }
        var seen: Set<Int> = []
        var reference: Date?
        var healthy: [Orbit] = []
        for index in stride(from: 0, to: lines.count, by: length) {
            let header = lines[index].split(whereSeparator: \.isWhitespace)
            guard header.count == 7, header[0] == "********", header[1] == "Week",
                  let week = Int(header[2]), (0...8191).contains(week),
                  header[3] == "almanac", header[4] == "for", header[5].hasPrefix("PRN-"),
                  let prn = Int(header[5].dropFirst(4)), (1...32).contains(prn),
                  header[6] == "********", seen.insert(prn).inserted else { throw Issue.invalidAlmanac }
            let values = try names.enumerated().map { offset, name -> Double in
                let pair = lines[index + 1 + offset].split(separator: ":", maxSplits: 1)
                guard pair.count == 2, pair[0].filter({ !$0.isWhitespace }) == name,
                      let value = Double(pair[1].trimmingCharacters(in: .whitespaces)), value.isFinite
                else { throw Issue.invalidAlmanac }
                return value
            }
            let toa = values[3]
            guard values[0] == Double(prn), values[12] == Double(week),
                  (0...255).contains(values[1]), values[1].rounded() == values[1],
                  (0..<Self.week).contains(toa), toa.truncatingRemainder(dividingBy: 4096) == 0
            else { throw Issue.invalidAlmanac }
            // Resolve the 10-bit week once, against retrieval time, never by
            // wrapping an arbitrary old time difference into the current week.
            let weeks = fetchedAt.timeIntervalSince(Self.gpsOrigin) / Self.week
            let cycle = week < 1024 ? ((weeks - Double(week)) / 1024).rounded() * 1024 : 0
            let date = Self.gpsOrigin.addingTimeInterval((cycle + Double(week)) * Self.week + toa)
            guard reference == nil || reference == date else { throw Issue.invalidAlmanac }
            reference = date
            guard values[1] == 0 else { continue }
            guard (0..<0.05).contains(values[2]), (0.8...1.1).contains(values[4]),
                  abs(values[5]) < 1e-6, (5_000...5_300).contains(values[6]),
                  values[7...9].allSatisfy({ abs($0) <= .pi + 1e-6 }) else { throw Issue.invalidAlmanac }
            healthy.append(Orbit(prn: prn, e: values[2], inclination: values[4], rate: values[5],
                                 axis: values[6] * values[6], node: values[7], perigee: values[8],
                                 anomaly: values[9], toa: toa))
        }
        guard let reference, !healthy.isEmpty else { throw Issue.invalidAlmanac }
        epoch = reference
        self.fetchedAt = fetchedAt
        orbits = healthy
    }

    public func aboveHorizon(for fix: ToolboxLocationFix, at time: Date) throws -> [Satellite] {
        guard fix.isFresh(at: time) else { throw Issue.noLocation }
        guard isCurrent(at: time) else { throw Issue.expired }
        let dt = time.timeIntervalSince(epoch)
        let lat = fix.latitude * .pi / 180, lon = fix.longitude * .pi / 180
        let slat = sin(lat), clat = cos(lat), slon = sin(lon), clon = cos(lon)
        // WGS 84 ellipsoid. Core Location altitude is not ellipsoidal height.
        let e2 = 6.6943799901413165e-3
        let n = 6_378_137 / sqrt(1 - e2 * slat * slat)
        let x0 = n * clat * clon, y0 = n * clat * slon, z0 = n * (1 - e2) * slat
        return orbits.compactMap { orbit -> Satellite? in
            // IS-GPS-200N Table 20-IV and §20.3.3.5.2.1. YUMA already
            // gives full inclination in radians, and the node at week start.
            let a = orbit.axis, e = orbit.e
            let mean = orbit.anomaly + sqrt(3.986005e14 / (a * a * a)) * dt
            var eccentric = mean
            for _ in 0..<10 { eccentric = mean + e * sin(eccentric) }
            let trueAnomaly = atan2(sqrt(1 - e * e) * sin(eccentric), cos(eccentric) - e)
            let u = trueAnomaly + orbit.perigee
            let r = a * (1 - e * cos(eccentric))
            let node = orbit.node + orbit.rate * dt - 7.2921151467e-5 * (orbit.toa + dt)
            let p = r * cos(u), q = r * sin(u)
            let dx = p * cos(node) - q * cos(orbit.inclination) * sin(node) - x0
            let dy = p * sin(node) + q * cos(orbit.inclination) * cos(node) - y0
            let dz = q * sin(orbit.inclination) - z0
            let east = -slon * dx + clon * dy
            let north = -slat * (clon * dx + slon * dy) + clat * dz
            let up = clat * (clon * dx + slon * dy) + slat * dz
            guard up > 0 else { return nil }
            let az = atan2(east, north) * 180 / .pi
            return Satellite(id: orbit.prn, azimuth: az < 0 ? az + 360 : az,
                             elevation: atan2(up, hypot(east, north)) * 180 / .pi)
        }.sorted { $0.elevation == $1.elevation ? $0.id < $1.id : $0.elevation > $1.elevation }
    }
}

/// Only public orbital elements and their retrieval time enter this store.
/// Neither the fetcher nor its cache accepts a position.
public actor GPSSkyStore {
    public static let shared = GPSSkyStore(
        cache: URL.cachesDirectory.appending(path: "FloeToolbox-CelesTrak-GPS-YUMA.json"),
        download: { try await GPSSkyStore.fetch() }
    )
    static let source = URL(string: "https://celestrak.org/GPS/almanac/Yuma/almanac.yuma.txt")!
    private struct Entry: Codable { let yuma: Data; let fetchedAt: Date }
    private let cache: URL?
    private let download: @Sendable () async throws -> Data
    private var latest: GPSSky?
    private let clock: @Sendable () -> Date

    init(cache: URL?, clock: @escaping @Sendable () -> Date = { .now },
         download: @escaping @Sendable () async throws -> Data) {
        self.cache = cache
        self.clock = clock
        self.download = download
    }

    public func cached() -> GPSSky? {
        if let latest { return latest }
        guard let cache, let size = try? cache.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= GPSSky.maximumBytes * 2, let data = try? Data(contentsOf: cache),
              let item = try? JSONDecoder().decode(Entry.self, from: data),
              let sky = try? GPSSky(yuma: item.yuma, fetchedAt: item.fetchedAt),
              sky.isCurrent(at: item.fetchedAt) else { return nil }
        latest = sky
        return sky
    }

    public func refresh() async throws -> GPSSky {
        let data = try await download()
        try Task.checkCancellation()
        let now = clock()
        let value = try GPSSky(yuma: data, fetchedAt: now)
        guard value.isCurrent(at: now) else { throw GPSSky.Issue.expired }
        if let latest, latest.isCurrent(at: now), latest.epoch > value.epoch { return latest }
        latest = value
        if let cache, let encoded = try? JSONEncoder().encode(Entry(yuma: data, fetchedAt: now)) {
            try? encoded.write(to: cache, options: .atomic)
        }
        return value
    }

    static func permits(_ url: URL?, for source: URL = GPSSkyStore.source) -> Bool {
        guard let url, url.scheme == "https", let host = url.host,
              ["celestrak.org", "www.celestrak.org"].contains(host),
              url.user == nil, url.password == nil, url.port == nil, url.query == source.query,
              url.fragment == nil, url.path == source.path else { return false }
        return true
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        let source: URL
        init(source: URL) { self.source = source }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(GPSSkyStore.permits(request.url, for: source) ? request : nil)
        }
    }

    static func fetch(activeCatalogue: Bool = false) async throws -> Data {
        let source = activeCatalogue ? ActiveSky.source : Self.source
        let limit = activeCatalogue ? ActiveSky.maximumBytes : GPSSky.maximumBytes
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration, delegate: Redirects(source: source), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: source)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              permits(http.url, for: source), http.expectedContentLength <= limit
        else { throw GPSSky.Issue.unavailable }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw GPSSky.Issue.invalidAlmanac }
            data.append(byte)
        }
        return data
    }
}
