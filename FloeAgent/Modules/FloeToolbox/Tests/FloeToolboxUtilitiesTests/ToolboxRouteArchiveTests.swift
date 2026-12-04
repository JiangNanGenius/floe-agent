// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloeToolboxUtilities

struct ToolboxRouteArchiveTests {
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    private func route(_ count: Int = 130) -> ToolboxTripDraft {
        .init(origin: nil, stops: (0..<count).map { index in
            .init(place: .init(id: "seed-\(index)", name: "Stop \(index)", address: "Transient map result",
                               latitude: 30, longitude: Double(index) / 1_000, applePlaceID: "place-\(index)"),
                  behavior: index == 1 ? .visit : .passThrough)
        }, mode: .walking)
    }

    @Test func longPlanUsesStablePagesAndCommitsOnlyWhenComplete() async throws {
        let a = root(), b = root()
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let sender = ToolboxRouteArchive(directory: a), receiver = ToolboxRouteArchive(directory: b)
        let owner = UUID(), routeID = UUID()
        let plan = try await sender.save(.init(routeID: routeID, conversationID: owner, name: "Two days", draft: route()))
        var cursor: String?
        var packets: [Data] = []
        repeat {
            let next = try await sender.routePlanPage(conversationID: owner, after: cursor)
            if let data = next.data { packets.append(data) }
            cursor = next.next
        } while cursor != nil
        #expect(packets.count > 1)
        await #expect(throws: ToolboxRouteArchive.Issue.stale) {
            try await receiver.importRoutePage(packets[1], conversationID: owner)
        }
        for (index, page) in packets.enumerated() {
            let committed = try await receiver.importRoutePage(page, conversationID: owner)
            #expect(committed == (index == packets.count - 1))
            let json = String(decoding: page, as: UTF8.self)
            #expect(!json.contains("latitude") && !json.contains("Transient map result") && !json.contains("recording"))
        }
        let copy = try #require(try await receiver.preferredRoute(routeID, conversationID: owner))
        #expect(copy.draft.stops == plan.draft.stops)
        #expect(copy.imported)
        #expect(try await receiver.routePlanPage(conversationID: owner, after: nil).data == nil)
        for page in packets { try await receiver.importRoutePage(page, conversationID: owner) }
        #expect(try await receiver.routes(conversationID: owner).count == 1)
    }

    @Test func checkpointsPreserveAnOrderedVisitAcrossAColdLaunch() async throws {
        let dir = root()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ToolboxRouteArchive(directory: dir)
        let draft = route()
        let routeID = UUID(), activityID = UUID(), owner = UUID()
        var progress = ToolboxTripProgress(stops: draft.stops)
        let start = ToolboxRouteCheckpoint(id: activityID, routeID: routeID, planRevision: nil, conversationID: owner,
            draft: draft, progress: progress, recording: false, sequence: 0, startedAt: .now)
        #expect(try await store.writeCheckpoint(start, starting: true))
        #expect(progress.arrive(at: draft.stops[0].id) == .advance)
        #expect(progress.arrive(at: draft.stops[1].id) == .pause)
        let paused = ToolboxRouteCheckpoint(id: activityID, routeID: routeID, planRevision: nil, conversationID: owner,
            draft: draft, progress: progress, recording: true, sequence: 1, startedAt: start.startedAt)
        #expect(try await store.writeCheckpoint(paused))
        #expect(try await store.writeCheckpoint(start) == false)
        let relaunched = ToolboxRouteArchive(directory: dir)
        let recovered = try #require(try await relaunched.active())
        #expect(recovered.id == activityID && recovered.recording && recovered.waitingAtStop)
        #expect(recovered.progress?.next?.id == draft.stops[2].id)
        #expect(recovered.progress?.upcomingLegs == 2..<5)
        await #expect(throws: ToolboxRouteArchive.Issue.activeTripExists) {
            try await relaunched.writeCheckpoint(start, starting: true)
        }
        let closed = ToolboxRouteCheckpoint(id: activityID, routeID: routeID, planRevision: nil, conversationID: owner,
            draft: draft, progress: progress, recording: false, sequence: 2, startedAt: start.startedAt, state: .ended)
        #expect(try await relaunched.writeCheckpoint(closed))
        #expect(try await ToolboxRouteArchive(directory: dir).active() == nil)
        #expect(try await relaunched.activities().map(\.id) == [activityID])
    }

    @Test func draftBatchesAreIsolatedAndFrozenWhenPublished() async throws {
        let dir = root()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ToolboxRouteArchive(directory: dir)
        let run = UUID(), chat = UUID(), draft = route()
        var proposal = try await store.createProposal(.init(runID: run, conversationID: chat,
            draft: .init(origin: nil, stops: [try #require(draft.stops.last)], mode: .walking)))
        await #expect(throws: ToolboxRouteArchive.Issue.unavailable) {
            try await store.ownedProposal(proposal.id, runID: UUID(), conversationID: chat)
        }
        let finalIndex = draft.stops.count - 1
        for base in stride(from: 0, to: finalIndex, by: 16) {
            let batch = draft.stops[base..<min(base + 16, finalIndex)]
            var stops = proposal.draft.stops
            stops.insert(contentsOf: batch, at: stops.count - 1)
            let current = proposal
            let changed = ToolboxTripDraft(origin: nil, stops: stops, mode: .walking)
            proposal = try await store.updateProposal(current, draft: changed, publish: false)
            await #expect(throws: ToolboxRouteArchive.Issue.stale) {
                try await store.updateProposal(current, draft: changed, publish: false)
            }
        }
        #expect(try await store.displayedProposal(proposal.id, conversationID: chat) == nil)
        let published = try await store.updateProposal(proposal, draft: proposal.draft, publish: true)
        #expect(try await store.displayedProposal(published.id, conversationID: chat)?.draft.stops.map(\.id) == draft.stops.map(\.id))
        #expect(try await store.displayedProposal(published.id, conversationID: UUID()) == nil)
        await #expect(throws: ToolboxRouteArchive.Issue.stale) {
            try await store.updateProposal(published, draft: published.draft, publish: false)
        }
    }

    @Test func trackBatchesAreDeduplicatedAndKeepSignalGaps() async throws {
        let dir = root()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ToolboxRouteArchive(directory: dir)
        let draft = route(3), id = UUID(), batch = UUID()
        let progress = ToolboxTripProgress(stops: draft.stops)
        let time = Date(timeIntervalSince1970: 20_000)
        let current = ToolboxRouteCheckpoint(id: id, routeID: UUID(), planRevision: nil, conversationID: nil,
            draft: draft, progress: progress, recording: true, sequence: 0, startedAt: time)
        try await store.writeCheckpoint(current, starting: true)
        var sampler = ToolboxTrackSampler()
        let firstSample = sampler.sample(latitude: 40, longitude: 20, accuracy: 4, at: time)
        let first = try #require(firstSample)
        #expect(sampler.sample(latitude: 40, longitude: 20, accuracy: 4, at: time.addingTimeInterval(8)) == nil)
        let secondSample = sampler.sample(latitude: 40.0002, longitude: 20, accuracy: 4, at: time.addingTimeInterval(16))
        let thirdSample = sampler.sample(latitude: 40.001, longitude: 20, accuracy: 4, at: time.addingTimeInterval(70))
        let second = try #require(secondSample)
        let third = try #require(thirdSample)
        try await store.appendTrack([first, second, third], activityID: id, batch: batch)
        try await store.appendTrack([first, second, third], activityID: id, batch: batch)
        #expect(try await store.track(id) == [[first, second], [third]])
        #expect(try await store.track(UUID()).isEmpty)
        await #expect(throws: ToolboxRouteArchive.Issue.activeTripExists) { try await store.deleteTrack(id) }
    }

    @Test func deletingAConversationKeepsRoutesAndActivitiesLocal() async throws {
        let dir = root()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ToolboxRouteArchive(directory: dir)
        let chat = UUID(), routeID = UUID(), draft = route(4)
        let saved = try await store.save(.init(routeID: routeID, conversationID: chat, name: "Morning", draft: draft))
        let checkpoint = ToolboxRouteCheckpoint(id: UUID(), routeID: routeID, planRevision: saved.id, conversationID: chat,
            draft: draft, progress: .init(stops: draft.stops), recording: false, sequence: 0, startedAt: .now)
        try await store.writeCheckpoint(checkpoint, starting: true)
        try await store.discardProposals(for: chat)
        #expect(try await store.routes(conversationID: chat).isEmpty)
        #expect(try await store.routes().first?.conversationID == nil)
        #expect(try await store.active()?.id == checkpoint.id)
        #expect(try await store.active()?.conversationID == nil)
        let later = try await store.save(.init(routeID: routeID, previousRevision: saved.id,
                                               conversationID: chat, name: "Morning edit", draft: draft))
        #expect(later.conversationID == nil)
        #expect(try await store.routes().map(\.id) == [later.id])
        await #expect(throws: ToolboxRouteArchive.Issue.unavailable) {
            try await store.createProposal(.init(runID: UUID(), conversationID: chat, draft: draft))
        }
        await #expect(throws: ToolboxRouteArchive.Issue.unavailable) {
            try await store.routePlanPage(conversationID: chat, after: nil)
        }
    }

    @Test func concurrentRouteRevisionsKeepBothBranches() async throws {
        let dir = root()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ToolboxRouteArchive(directory: dir)
        let chat = UUID(), id = UUID(), draft = route(4)
        let base = try await store.save(.init(routeID: id, conversationID: chat, name: "Base", draft: draft))
        let local = try await store.save(.init(routeID: id, previousRevision: base.id, conversationID: chat, name: "Local", draft: draft))
        let imported = try await store.save(.init(routeID: id, previousRevision: base.id, conversationID: chat, name: "Peer",
                                                   draft: draft, imported: true))
        #expect(try await Set(store.routes(conversationID: chat).map(\.id)) == [local.id, imported.id])
        #expect(try await store.preferredRoute(id, conversationID: chat)?.id == local.id)
    }
}
