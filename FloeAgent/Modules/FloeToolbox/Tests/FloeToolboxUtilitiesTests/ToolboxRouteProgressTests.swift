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

    @Test func upcomingAndImmediatePromptsAdvanceOncePerStep() throws {
        var cues = ToolboxManeuverProgress(offsets: [200, 360], mode: .driving)
        #expect(cues.observe(travelled: 30, speed: 10)?.prompt == nil)
        #expect(cues.observe(travelled: 80, speed: 10)?.prompt == .upcoming)
        #expect(cues.observe(travelled: 79, speed: 10)?.prompt == nil)
        #expect(cues.observe(travelled: 170, speed: 10)?.prompt == .now)
        #expect(cues.observe(travelled: 172, speed: 10)?.prompt == nil)
        let nextCue = cues.observe(travelled: 240, speed: 10)
        let next = try #require(nextCue)
        #expect(next.index == 1 && next.prompt == .upcoming && next.distance == 120)
        #expect(cues.observe(travelled: 380, speed: 10) == nil)
    }

    @Test func pedestrianAndCyclingLeadDistancesDiffer() {
        var walk = ToolboxManeuverProgress(offsets: [100], mode: .walking)
        var cycle = ToolboxManeuverProgress(offsets: [100], mode: .cycling)
        #expect(walk.observe(travelled: 40, speed: 1)?.prompt == nil)
        #expect(cycle.observe(travelled: 40, speed: 5)?.prompt == .upcoming)
        #expect(walk.observe(travelled: 93, speed: 1)?.prompt == .now)
        #expect(walk.observe(travelled: 95, speed: 1)?.prompt == nil)
        #expect(cycle.observe(travelled: 90, speed: 5)?.prompt == .now)
    }

    @Test func headingDisambiguatesAnOppositeParallelLeg() throws {
        var route = try #require(ToolboxRouteProgress(points: [
            .init(x: 0, y: 0), .init(x: 70, y: 0), .init(x: 70, y: 10), .init(x: 0, y: 10)
        ]))
        #expect(route.observe(point: .init(x: 27, y: 6), accuracy: 5, speed: 6,
                              timestamp: start, now: start, course: 90) == .onRoute)
        #expect(abs(route.travelled - 27) < 0.01)
        let later = start.addingTimeInterval(16)
        #expect(route.observe(point: .init(x: 27, y: 10), accuracy: 5, speed: 6,
                              timestamp: later, now: later, course: 270) == .onRoute)
        #expect(abs(route.travelled - 123) < 0.01)
    }

    @Test func stepGeometryCanSelectALaterPassThroughTheSamePoint() throws {
        let route = try #require(ToolboxRouteProgress(points: [
            .init(x: 0, y: 0), .init(x: 50, y: 0), .init(x: 0, y: 0), .init(x: 0, y: 50)
        ]))
        #expect(route.offset(of: .init(x: 0, y: 0), atOrAfter: 60, expected: 98) == 100)
        #expect(route.offset(of: .init(x: 0, y: 0), atOrAfter: 0, expected: 0) == 0)
    }

    @Test func inaccurateFixesDoNotAccumulateArrivalOrTriggerReroute() throws {
        var route = try #require(ToolboxRouteProgress(points: [.init(x: 0, y: 0), .init(x: 90, y: 0)]))
        let near = ToolboxRouteProgress.Point(x: 89, y: 0)
        #expect(route.observe(point: near, accuracy: 5, speed: 2, timestamp: start, now: start) == .onRoute)
        route.suspend()
        let unreliable = start.addingTimeInterval(1)
        #expect(route.observe(point: near, accuracy: 80, speed: 2, timestamp: unreliable, now: unreliable) == .waiting)
        let recovered = start.addingTimeInterval(2)
        #expect(route.observe(point: near, accuracy: 5, speed: 2, timestamp: recovered, now: recovered) == .onRoute)
        let final = start.addingTimeInterval(3)
        #expect(route.observe(point: near, accuracy: 5, speed: 2, timestamp: final, now: final) == .arrived)
    }
}
