import XCTest
@testable import FloeMusicCore

@MainActor
final class MusicBatchEditingTests: XCTestCase {
    func testBatchTrackEditsAdvanceRevisionOnceAndReopenFromRepository() async throws {
        let a = try MusicFixtures.audioClip(id: "a", trackID: "t1", assetID: "asset-1", duration: 10_000)
        let b = try MusicFixtures.midiClip(id: "b", trackID: "t2", notes: [MusicFixtures.midiNote()])
        let t1 = try MusicTrack(id: .init(rawValue: "t1"), name: "鼓组", kind: .audio, clips: [a])
        let t2 = try MusicTrack(id: .init(rawValue: "t2"), name: "合成器", kind: .midi, clips: [b],
                                instrument: .init(pluginID: MusicTimbre.synthID))
        let asset = try MusicFixtures.asset()
        let document = try MusicDocument(name: "批量", assets: [asset], tracks: [t1, t2])
        let repository = FixtureMusicRepository()
        _ = try await repository.stageAsset(.init(asset: asset, bytes: Data("asset-1".utf8)))
        let store = try await MusicProjectStore(document: document, repository: repository)
        let owner = await store.beginSession(ownerToken: "batch")
        let selected: Set<MusicTrackID> = [t1.id, t2.id]
        let ops = try MusicBatchEditing.trackOperations(.setGain(0.5), trackIDs: selected, in: document)
        let saved = try await store.commit(.init(baseRevision: 0, ops: ops), as: owner)
        XCTAssertEqual(saved.revision, 1)
        XCTAssertTrue(saved.tracks.allSatisfy { $0.strip.gain == 0.5 })

        let muted = try MusicBatchEditing.trackOperations(.setMuted(true), trackIDs: selected, in: saved)
        let mutedDoc = try await store.commit(.init(baseRevision: 1, ops: muted),
                                              as: await store.beginSession(ownerToken: "batch"))
        XCTAssertEqual(mutedDoc.revision, 2)
        XCTAssertTrue(mutedDoc.tracks.allSatisfy(\.strip.muted))

        let reopened = try await MusicProjectStore.open(projectID: document.id, repository: repository)
        let snapshot = try await reopened.currentSnapshot()
        XCTAssertEqual(snapshot, mutedDoc)
        await XCTAssertThrowsErrorAsync(try await store.commit(.init(baseRevision: 1, ops: [.removeTrack(t1.id)]),
                                                               as: await store.beginSession(ownerToken: "batch")))
    }

    func testBatchClipSplitDuplicateAndRemoveKeepPayloadsValid() throws {
        let clip = try MusicFixtures.audioClip(id: "c1", trackID: "t1", assetID: "asset-1", offset: 0,
                                               duration: 4_000, fadeIn: 100, fadeOut: 200)
        let track = try MusicTrack(id: .init(rawValue: "t1"), name: "Audio", kind: .audio, clips: [clip])
        let document = try MusicDocument(name: "Clips", assets: [MusicFixtures.asset()], tracks: [track])
        let ids: Set<MusicClipID> = [clip.id]
        let split = try MusicBatchEditing.clipOperations(.splitAt(.init(1_500)), clipIDs: ids, in: document)
        var draft = document
        for op in split { try draft.apply(op) }
        XCTAssertEqual(draft.tracks[0].clips.count, 2)
        let right = draft.tracks[0].clips[1]
        guard case .audio(let rightPayload) = right.body else { return XCTFail("expected audio") }
        XCTAssertEqual(right.offset.value, 1_500)
        XCTAssertEqual(rightPayload.durationSamples, 2_500)

        let duplicated = try MusicBatchEditing.clipOperations(.duplicate, clipIDs: [right.id], in: draft)
        for op in duplicated { try draft.apply(op) }
        try draft.validate()
        XCTAssertEqual(draft.tracks[0].clips.count, 3)
        let removed = try MusicBatchEditing.clipOperations(.remove, clipIDs: Set(draft.tracks[0].clips.map(\.id)), in: draft)
        for op in removed { try draft.apply(op) }
        XCTAssertTrue(draft.tracks[0].clips.isEmpty)
    }

    func testRelinkReplacesAssetSlotAndClipsAtomicallyWithUndo() async throws {
        let originalAsset = try MusicFixtures.asset(id: "old", durationSamples: 48_000)
        let replacement = try MusicAsset(id: .init(rawValue: "new"), sourceLocator: "relink/old/hash",
                                         contentHash: MusicFixtures.hexHash("new"), sourceRevision: 1,
                                         kind: .audioPCM, durationSamples: .init(96_000), name: "replacement.wav")
        let clip = try MusicFixtures.audioClip(id: "c", trackID: "t", assetID: "old", duration: 24_000)
        let track = try MusicTrack(id: .init(rawValue: "t"), name: "Vocal", kind: .audio, clips: [clip])
        let document = try MusicDocument(name: "Relink", assets: [originalAsset], tracks: [track])
        let repository = FixtureMusicRepository()
        _ = try await repository.stageAsset(.init(asset: originalAsset, bytes: Data("old".utf8)))
        _ = try await repository.stageAsset(.init(asset: replacement, bytes: Data("new".utf8)))
        let store = try await MusicProjectStore(document: document, repository: repository)
        let ops = try MusicBatchEditing.relinkOperations(assetID: originalAsset.id, replacement: replacement, in: document)
        XCTAssertEqual(ops.count, 2)
        let saved = try await store.commit(.init(baseRevision: 0, ops: ops), as: await store.beginSession(ownerToken: "relink"))
        XCTAssertEqual(saved.assets, [replacement])
        guard case .audio(let payload) = saved.tracks[0].clips[0].body else { return XCTFail("audio clip") }
        XCTAssertEqual(payload.assetID, replacement.id)
        let reopened = try await MusicProjectStore.open(projectID: document.id, repository: repository)
        let reopenedDoc = try await reopened.currentSnapshot()
        XCTAssertEqual(reopenedDoc, saved)
        let undone = try await store.undo(await store.beginSession(ownerToken: "relink"))
        XCTAssertEqual(undone.assets, [originalAsset])

        let short = try MusicAsset(id: .init(rawValue: "short"), sourceLocator: "relink/old/short",
                                   contentHash: MusicFixtures.hexHash("short"), sourceRevision: 2,
                                   kind: .audioPCM, durationSamples: .init(10_000), name: "short.wav")
        XCTAssertThrowsError(try MusicBatchEditing.relinkOperations(assetID: originalAsset.id, replacement: short, in: document))
    }

    func testStemPlanClearsBusSoloFiltersAutomationAndFlagsMissingSources() throws {
        let bus = try MusicBus(id: .init(rawValue: "fx"), name: "FX",
                               strip: .init(soloed: true), sends: [MusicBus.masterBusID])
        let asset = try MusicFixtures.asset(id: "asset-1")
        let clip = try MusicFixtures.audioClip(id: "c", trackID: "t", assetID: "asset-1", duration: 4_000)
        let track = try MusicTrack(id: .init(rawValue: "t"), name: "人声/主唱", kind: .audio, clips: [clip], outputBusID: bus.id)
        let midi = try MusicTrack(id: .init(rawValue: "m"), name: "No synth", kind: .midi,
                                  clips: [MusicFixtures.midiClip(id: "mc", trackID: "m", notes: [MusicFixtures.midiNote()])])
        let lane = try MusicAutomationLane(ownerID: "t", target: .trackGain,
                                           points: [.init(sample: .init(0), value: 1)])
        let document = try MusicDocument(name: "Stems", assets: [asset], tracks: [track, midi], buses: [bus], automationLanes: [lane])

        let plan = try MusicBatchEditing.stemPlan(trackIDs: [track.id], in: document)
        XCTAssertTrue(plan.canExport)
        XCTAssertEqual(plan.documents.count, 1)
        XCTAssertEqual(plan.documents[0].id, document.id)
        XCTAssertEqual(plan.documents[0].revision, document.revision)
        XCTAssertFalse(plan.documents[0].buses[0].strip.soloed)
        XCTAssertEqual(plan.documents[0].automationLanes.count, 1)
        XCTAssertTrue(plan.warnings.contains { $0.kind == .omittedAutomation })
        XCTAssertFalse(MusicBatchEditing.stemFileStem(index: 0, track: track, revision: 3, unique: "abc").contains("/"))

        let missingPlan = try MusicBatchEditing.stemPlan(trackIDs: [track.id], in: document, missingAssetIDs: [asset.id])
        XCTAssertFalse(missingPlan.canExport)
        XCTAssertEqual(missingPlan.blockingIssues.first?.kind, .missingAsset)

        let midiPlan = try MusicBatchEditing.stemPlan(trackIDs: [midi.id], in: document)
        XCTAssertFalse(midiPlan.canExport)
        XCTAssertEqual(midiPlan.blockingIssues.first?.kind, .missingInstrument)
    }
}
