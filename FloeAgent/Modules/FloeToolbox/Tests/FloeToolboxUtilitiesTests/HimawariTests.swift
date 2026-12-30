// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeToolboxUtilities

struct HimawariTests {
    private typealias Observation = HimawariObservation
    private let now = ISO8601DateFormatter().date(from: "2026-12-30T15:34:00Z")!

    @Test func orderedObservationsOnly() throws {
        let input = [
            "20261230122000", "20261230121000", "20261230153000", "20261230152000",
            "20261230153000", "20261230154000", "20261230129000", "../untrusted", "20251230152000"
        ].map { ["basetime": $0, "validtime": $0] } + [["basetime": "20261230151000", "validtime": "20261230150000"]]
        let frames = try Observation.timeline(JSONEncoder().encode(input), now: now)
        #expect(frames.map(\.id) == ["20261230153000", "20261230152000"])
        let frame = try #require(frames.first)
        #expect(frame.date == now.addingTimeInterval(-240))
        #expect(Set(frame.tiles.map(\.url)).count == 16)
        #expect(frame.tiles.last?.url.absoluteString == "https://www.jma.go.jp/bosai/himawari/data/satimg/20261230153000/fd/20261230153000/B13/TBB/3/0/5.jpg")
    }

    @Test func rejectsEmptyStaleAndOversizedIndexes() {
        for data in [Data("[]".utf8), Data(#"[{"basetime":"20261229151000","validtime":"20261229151000"}]"#.utf8),
                     Data(repeating: 0, count: 131073)] {
            #expect(throws: (any Error).self) { try Observation.timeline(data, now: now) }
        }
    }

    @Test func focusAccountsForAntimeridianAndEarthLimb() {
        #expect(Observation.contains(latitude: 31, longitude: 121))
        #expect(Observation.contains(latitude: -35, longitude: 149))
        #expect(Observation.contains(latitude: -17, longitude: -179))
        #expect(!Observation.contains(latitude: 40, longitude: -73))
        #expect(!Observation.contains(latitude: 60, longitude: 60))
        #expect(!Observation.contains(latitude: .nan, longitude: 110))
    }
}
