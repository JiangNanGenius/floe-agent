// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloeToolboxUtilities

struct ToolboxTripTests {
    private func stop(_ index: Int, _ behavior: ToolboxTripStop.Behavior = .visit) -> ToolboxTripStop {
        .init(place: .init(id: "stop-\(index)", name: "Stop \(index)", address: nil,
                           latitude: Double(index), longitude: 10), behavior: behavior)
    }

    @Test func visitsStopsInOrderAndOnlyPausesForVisits() {
        let street = stop(1, .passThrough), museum = stop(2), station = stop(3)
        var progress = ToolboxTripProgress(stops: [street, museum, station])
        #expect(progress.arrive(at: museum.id) == nil)
        #expect(progress.arrive(at: street.id) == .advance)
        #expect(progress.arrive(at: street.id) == nil)
        #expect(progress.arrive(at: museum.id) == .pause)
        #expect(progress.completedCount == 2)
        #expect(progress.waitingAtStop)
        #expect(progress.next == station)
        #expect(progress.arrive(at: station.id) == nil)
        progress.continueFromStop()
        #expect(progress.arrive(at: station.id) == .finish)
        #expect(progress.next == nil)
        #expect(progress.arrive(at: station.id) == nil)
    }

    @Test func replacingTheRestPreservesCompletedStopsAndTheVisitPause() {
        let museum = stop(1), station = stop(2), newStop = stop(3)
        var progress = ToolboxTripProgress(stops: [museum, station])
        let stale = progress.revision
        #expect(progress.arrive(at: museum.id) == .pause)
        let revision = progress.revision
        let staleApplied = progress.replaceRemaining(with: [newStop, station], revision: stale)
        let completedReused = progress.replaceRemaining(with: [museum, station], revision: revision)
        let duplicateApplied = progress.replaceRemaining(with: [newStop, newStop], revision: revision)
        #expect(!staleApplied && !completedReused && !duplicateApplied)
        #expect(progress.next == station)
        let changed = progress.replaceRemaining(with: [newStop, station], revision: revision)
        #expect(changed)
        #expect(progress.stops == [museum, newStop, station])
        #expect(progress.completedCount == 1 && progress.waitingAtStop)
        let appliedAgain = progress.replaceRemaining(with: [station], revision: revision)
        #expect(!appliedAgain)
        progress.continueFromStop()
        #expect(progress.arrive(at: newStop.id) == .pause)
    }

    @Test func draftPreservesOrderAndBuildsOneHandoffPerTransitLeg() throws {
        let origin = stop(4).place
        let stops = [stop(2, .passThrough), stop(1), stop(3)]
        let draft = ToolboxTripDraft(origin: origin, stops: stops, mode: .transit)
        #expect(draft.isValid)
        let decoded = try JSONDecoder().decode(ToolboxTripDraft.self, from: JSONEncoder().encode(draft))
        #expect(decoded == draft)
        let url = try #require(ToolboxTripDraft.appleMapsURL(from: origin, to: stops[0].place, mode: .transit))
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(url.host == "maps.apple.com")
        #expect(items.first { $0.name == "source" }?.value == "4.0,10.0")
        #expect(items.first { $0.name == "destination" }?.value == "2.0,10.0")
        #expect(items.first { $0.name == "mode" }?.value == "transit")
        let second = try #require(ToolboxTripDraft.appleMapsURL(from: stops[0].place, to: stops[1].place, mode: .transit))
        let next = try #require(URLComponents(url: second, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(next.first { $0.name == "source" }?.value == "2.0,10.0")
        #expect(next.first { $0.name == "destination" }?.value == "1.0,10.0")
    }

    @Test func rejectsAdjacentRepeatedPlacesAndKeepsLongItineraries() {
        let first = stop(1), second = stop(2), firstAgain = stop(1)
        #expect(!ToolboxTripDraft(origin: nil, stops: [first, firstAgain], mode: .walking).isValid)
        #expect(!ToolboxTripDraft(origin: first.place, stops: [firstAgain], mode: .walking).isValid)
        #expect(ToolboxTripDraft(origin: nil, stops: [first, second, firstAgain], mode: .walking).isValid)
        let fullRoute = (1...128).map {
            ToolboxTripStop(place: .init(id: "stop-\($0)", name: "Stop \($0)", lookupQuery: "Stop \($0)"), behavior: .passThrough)
        }
        #expect(ToolboxTripDraft(origin: nil, stops: fullRoute, mode: .walking).isValid)
        #expect(ToolboxTripDraft(origin: nil, stops: fullRoute + [stop(10)], mode: .walking).isValid)
        var progress = ToolboxTripProgress(stops: fullRoute)
        #expect(progress.arrive(at: fullRoute[0].id) == .advance)
        let extended = progress.replaceRemaining(with: Array(fullRoute.dropFirst()) + [stop(10)], revision: progress.revision)
        #expect(extended && progress.stops.count == 129)
        #expect(progress.upcomingLegs == 1..<4)
    }

    @Test func guideUsesVerifiedHTTPSLinksAndLimitsAutomaticPlayback() throws {
        let landmark = stop(1).place
        let source = ToolboxGuideStory.Source(title: "Museum", url: try #require(URL(string: "https://example.org/landmark")))
        let story = ToolboxGuideStory(place: landmark, text: "There is a museum ahead.", sources: [source], cue: .approaching)
        #expect(story.isValid)
        #expect(!ToolboxGuideStory(place: landmark, text: story.text, sources: [], cue: .arrival).isValid)
        let unsafe = ToolboxGuideStory.Source(title: "Museum", url: try #require(URL(string: "http://example.org/landmark")))
        #expect(!ToolboxGuideStory(place: landmark, text: story.text, sources: [unsafe], cue: .arrival).isValid)
        let now = Date(timeIntervalSince1970: 5_000)
        var gate = ToolboxGuidePlaybackGate()
        #expect(gate.canPlay(landmark.id, at: now))
        gate.started(landmark.id, at: now)
        #expect(!gate.canPlay("another", at: now.addingTimeInterval(89)))
        #expect(gate.canPlay("another", at: now.addingTimeInterval(90)))
        #expect(!gate.canPlay(landmark.id, at: now.addingTimeInterval(900)))
    }

    @Test func corridorProjectsOnlyOntoTheRequestedRouteSlice() throws {
        let route = try #require(ToolboxRouteProgress(points: [
            .init(x: 0, y: 0), .init(x: 100, y: 0), .init(x: 100, y: 20), .init(x: 0, y: 20)
        ]))
        let repeated = ToolboxRouteProgress.Point(x: 40, y: 10)
        #expect(route.corridorOffset(of: repeated, between: 20...90, maxDistance: 11) == 40)
        #expect(route.corridorOffset(of: repeated, between: 140...210, maxDistance: 11) == 180)
        #expect(route.corridorOffset(of: repeated, between: 80...120, maxDistance: 11) == nil)
        #expect(route.point(at: 150) == .init(x: 70, y: 20))
    }
}
