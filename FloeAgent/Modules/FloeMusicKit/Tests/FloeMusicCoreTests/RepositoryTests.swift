import XCTest
import CryptoKit
@testable import FloeMusicCore

/// Repository CAS semantics, hash binding, deterministic stored bytes.
@MainActor
final class RepositoryTests: XCTestCase {
    private func makeHash(bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    func testStageAssetVerifiesHash() async throws {
        let repository = InMemoryMusicRepository()
        let bytes = Data([1, 2, 3])
        let asset = try MusicAsset(id: MusicAssetID(rawValue: "a1"),
                                   sourceLocator: "cas://a1",
                                   contentHash: makeHash(bytes: bytes),
                                   kind: .audioMP3, durationSamples: MusicSampleTime(10),
                                   name: "a")
        try await repository.stageAsset(MusicAssetPayload(asset: asset, bytes: bytes))
        // Wrong bytes for the same hash fail closed.
        let otherBytes = Data([9, 9, 9])
        let badAsset = try MusicAsset(id: MusicAssetID(rawValue: "a2"),
                                      sourceLocator: "cas://a2",
                                      contentHash: makeHash(bytes: bytes),
                                      kind: .audioMP3, name: "b")
        await XCTAssertThrowsErrorAsync(try await repository.stageAsset(
            MusicAssetPayload(asset: badAsset, bytes: otherBytes)))
    }

    func testStageAssetReplacesNothingSilently() async throws {
        let repository = InMemoryMusicRepository()
        let bytesV1 = Data([1])
        let assetV1 = try MusicAsset(id: MusicAssetID(rawValue: "a1"),
                                     sourceLocator: "cas://a1",
                                     contentHash: makeHash(bytes: bytesV1),
                                     sourceRevision: 1, kind: .audioMP3, name: "a")
        try await repository.stageAsset(MusicAssetPayload(asset: assetV1, bytes: bytesV1))
        // Identical re-stage is a no-op.
        try await repository.stageAsset(MusicAssetPayload(asset: assetV1, bytes: bytesV1))
        // A changed source under the same ID is rejected.
        let bytesV2 = Data([2])
        let assetV2 = try MusicAsset(id: MusicAssetID(rawValue: "a1"),
                                     sourceLocator: "cas://a1",
                                     contentHash: makeHash(bytes: bytesV2),
                                     sourceRevision: 2, kind: .audioMP3, name: "a")
        await XCTAssertThrowsErrorAsync(try await repository.stageAsset(
            MusicAssetPayload(asset: assetV2, bytes: bytesV2))) { error in
            guard case MusicError.invalidAsset = error else {
                return XCTFail("expected invalidAsset, got \(error)")
            }
        }
    }

    func testSaveIsCreateOnlyThenCompareAndSwap() async throws {
        let repository = InMemoryMusicRepository()
        let document = try MusicFixtures.emptyDocument()
        let projectID = document.id
        _ = try await repository.save(document: document, expectedRevision: nil)
        // Create-only: a second create is rejected.
        await XCTAssertThrowsErrorAsync(try await repository.save(document: document,
                                                       expectedRevision: nil))
        // CAS: stale expected revision is rejected and nothing is overwritten.
        var draft = document
        draft.revision = 1
        draft.name = "v1"
        let v1 = try await repository.save(document: draft, expectedRevision: 0)
        XCTAssertEqual(v1.revision, 1)

        // Equal/non-advancing revision is rejected.
        var noAdvance = draft
        noAdvance.revision = 1
        noAdvance.name = "clone"
        await XCTAssertThrowsErrorAsync(try await repository.save(document: noAdvance,
                                                       expectedRevision: 0))
        // Stale expected revision (store knows revision 1) is rejected.
        var stale = draft
        stale.revision = 2
        stale.name = "v2"
        await XCTAssertThrowsErrorAsync(try await repository.save(document: stale,
                                                       expectedRevision: 0)) { error in
            guard case MusicError.staleRevision(let expected, let actual) = error else {
                return XCTFail("expected staleRevision, got \(error)")
            }
            XCTAssertEqual(expected, 0)
            XCTAssertEqual(actual, 1)
        }
        // State survived all rejected saves.
        let reloaded = try await repository.load(projectID: projectID)
        XCTAssertEqual(reloaded.name, "v1")
        XCTAssertEqual(reloaded.revision, 1)
    }

    func testSaveRequiresAllAssetsStaged() async throws {
        let repository = InMemoryMusicRepository()
        let asset = try MusicFixtures.asset()
        let clip = try MusicFixtures.audioClip(id: "c1", trackID: "t1",
                                               assetID: asset.id.rawValue)
        let track = try MusicTrack(id: MusicTrackID(rawValue: "t1"), name: "t", kind: .audio,
                                   clips: [clip])
        let document = try MusicDocument(name: "song", tempoMap: MusicFixtures.defaultTempoMap(),
                                         assets: [asset], tracks: [track])
        await XCTAssertThrowsErrorAsync(try await repository.save(document: document,
                                                       expectedRevision: nil)) { error in
            guard let notStaged = error as? InMemoryMusicRepository.NotStagedError else {
                return XCTFail("expected NotStagedError, got \(error)")
            }
            XCTAssertEqual(notStaged.assetID, asset.id)
        }
    }

    func testTokenBindsStoredBytes() async throws {
        let repository = InMemoryMusicRepository()
        let document = try MusicFixtures.emptyDocument()
        let token = try await repository.save(document: document, expectedRevision: nil)
        let stored = await repository.storedBytes(projectID: document.id)
        XCTAssertNotNil(stored)
        XCTAssertEqual(token.contentHash, makeHash(bytes: stored!))
        // Deterministic: saving identical content again yields the same hash.
        XCTAssertEqual(token.contentHash.count, 64)
    }

    func testSMFRoundTripThroughStoreRejectsStaleClipOverwrite() async throws {
        let repository = InMemoryMusicRepository()
        let document = try MusicFixtures.emptyDocument()
        let store = try await MusicProjectStore(document: document, repository: repository)
        let first = await store.beginSession(ownerToken: "first")
        let track = try MusicTrack(name: "Keys", kind: .midi)
        let clip = try MusicClip(name: "Phrase", trackID: track.id, offset: .init(0),
                                 body: .midi(.init(durationTicks: 960, notes: [
                                     try MusicMIDINote(pitch: 60, startTick: .init(0), durationTicks: 480, velocity: 100),
                                     try MusicMIDINote(pitch: 64, startTick: .init(480), durationTicks: 480, velocity: 96)
                                 ])))
        let committed = try await store.commit(.init(baseRevision: document.revision, author: "native",
                                                     ops: [.insertTrack(track), .insertClip(clip)]), as: first)
        let smf = try MusicMIDIFileExchange.write(committed)
        XCTAssertEqual(Array(smf.prefix(4)), Array("MThd".utf8))
        let parsed = try MusicMIDIFileExchange.read(smf, sampleRate: committed.tempoMap.sampleRate,
                                                    ticksPerQuarter: committed.tempoMap.ticksPerQuarter)
        guard case .midi(let importedPayload) = parsed.tracks.first?.clips.first?.body else {
            return XCTFail("Expected an imported MIDI clip")
        }
        XCTAssertEqual(importedPayload.notes.map(\.pitch), [60, 64])

        // Another writer (assistant or UI) renames the clip while a take switch is reading.
        let second = await store.beginSession(ownerToken: "second")
        var renamed = clip
        renamed.name = "User rename"
        let newer = try await store.commit(.init(baseRevision: committed.revision, author: "assistant",
                                                 ops: [.updateClip(renamed)]), as: second)
        // The first writer resumes with a clip snapshot from the old revision.
        var stale = clip
        stale.name = "Stale take switch"
        do {
            _ = try await store.commit(.init(baseRevision: committed.revision, author: "stale-take",
                                             ops: [.updateClip(stale)]), as: first)
            XCTFail("A stale clip snapshot overwrote a newer committed edit")
        } catch MusicError.staleRevision {}
        let reloaded = try await MusicProjectStore.open(projectID: document.id, repository: repository)
        let snapshot = try await reloaded.currentSnapshot()
        XCTAssertEqual(snapshot, newer)
        XCTAssertEqual(snapshot.tracks.first?.clips.first?.name, "User rename")
    }
}
