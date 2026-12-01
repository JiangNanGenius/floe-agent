// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloeToolboxUtilities

struct ToolboxRouteProgressTests {
    private let start = Date(timeIntervalSince1970: 10_000)

    @Test func progressesWithoutReversingAndConfirmsArrival() throws {
        var progress = try #require(ToolboxRouteProgress(points: [.init(x: 0, y: 0), .init(x: 100, y: 0)]))
        for (seconds, position) in [(0.0, 0.0), (6, 70), (8, 65), (10, 96)] {
            let fix = start.addingTimeInterval(seconds)
            #expect(progress.observe(point: .init(x: position, y: 2), accuracy: 5, speed: 12,
                                     timestamp: fix, now: fix) == .onRoute)
            #expect(progress.travelled >= position)
        }
        let end = start.addingTimeInterval(12)
        #expect(progress.observe(point: .init(x: 99, y: 0), accuracy: 5, speed: 1,
                                 timestamp: end, now: end) == .arrived)
    }

    @Test func waitsForFreshAccurateFixAndRequiresSustainedDeviation() throws {
        var progress = try #require(ToolboxRouteProgress(points: [.init(x: 0, y: 0), .init(x: 150, y: 0)]))
        let away = ToolboxRouteProgress.Point(x: 20, y: 95)
        #expect(progress.observe(point: away, accuracy: 90, speed: nil, timestamp: start, now: start) == .waiting)
        #expect(progress.observe(point: away, accuracy: 5, speed: nil, timestamp: start,
                                 now: start.addingTimeInterval(16)) == .waiting)
        for seconds in [0.0, 4] {
            let now = start.addingTimeInterval(seconds)
            #expect(progress.observe(point: away, accuracy: 5, speed: nil, timestamp: now, now: now) == .offRoute)
        }
        let offRoute = start.addingTimeInterval(8)
        #expect(progress.observe(point: away, accuracy: 5, speed: nil, timestamp: offRoute, now: offRoute) == .reroute)
        progress.suspend()
        let resumed = start.addingTimeInterval(32)
        #expect(progress.observe(point: away, accuracy: 5, speed: nil, timestamp: resumed, now: resumed) == .offRoute)
    }
}
