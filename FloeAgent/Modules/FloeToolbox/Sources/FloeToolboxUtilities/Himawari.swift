// SPDX-License-Identifier: MPL-2.0
import Foundation

/// JMA full-disk infrared observations. The entire regional set is identical for
/// every observer. GPS coordinates are never part of an imagery request.
public struct HimawariObservation: Equatable, Sendable, Identifiable {
    private static let root = URL(string: "https://www.jma.go.jp/bosai/himawari/data/satimg/")!
    public static let index = root.appendingPathComponent("targetTimes_fd.json")
    public let id: String
    public let date: Date
    public var tiles: [Tile] {
        let path = Self.root.appendingPathComponent("\(id)/fd/\(id)/B13/TBB/3")
        return [5, 6, 7, 0].flatMap { x in
            (2...5).map { y in Tile(x: x, y: y, url: path.appendingPathComponent("\(x)/\(y).jpg")) }
        }
    }

    public struct Tile: Equatable, Sendable {
        public let x: Int
        public let y: Int
        public let url: URL
    }

    public static func timeline(_ data: Data, now: Date = Date()) throws -> [Self] {
        struct Row: Decodable { let basetime: String; let validtime: String }
        guard data.count <= 128 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
        let rows = try JSONDecoder().decode([Row].self, from: data)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyyMMddHHmmss"
        var seen = Set<String>()
        let observations = rows.compactMap { row -> Self? in
            let id = row.validtime
            guard row.basetime == id, id.utf8.count == 14, id.utf8.allSatisfy({ (48...57).contains($0) }),
                  let date = format.date(from: id), format.string(from: date) == id,
                  date <= now, now.timeIntervalSince(date) <= 86400, seen.insert(id).inserted else { return nil }
            return Self(id: id, date: date)
        }.sorted { $0.date > $1.date }
        guard let newest = observations.first else { throw URLError(.resourceUnavailable) }
        return observations.filter { newest.date.timeIntervalSince($0.date) <= 10800 }
    }

    /// A conservative initial focus inside both the 4x4 mosaic and the Earth disk.
    public static func contains(latitude: Double, longitude: Double) -> Bool {
        guard abs(latitude) < 66, abs(longitude) <= 180 else { return false }
        let east = longitude < 0 ? longitude + 360 : longitude
        return east >= 45 && east < 225 &&
            cos(latitude * .pi / 180) * cos((east - 140.7) * .pi / 180) > 0.17
    }
}
