import Foundation

/// Batch track mutations planned as one revision-checked `MusicEditBatch`.
public enum MusicTrackBatchEdit: Sendable, Hashable {
    case setMuted(Bool)
    case setSoloed(Bool)
    case setRecordArmed(Bool)
    case setGain(Double)
    case setPan(Double)
    case remove
}

/// Batch clip mutations planned as one revision-checked `MusicEditBatch`.
public enum MusicClipBatchEdit: Sendable, Hashable {
    case setGain(Double)
    case splitAt(MusicSampleTime)
    case duplicate
    case remove
}

public enum MusicStemIssueKind: String, Sendable, Codable, Hashable {
    case emptyTrack
    case missingInstrument
    case missingAsset
    case mutedInMix
    case silentTrack
    case mutedBus
    case omittedAutomation
    case unsupportedController
}

public struct MusicStemIssue: Sendable, Codable, Hashable, Identifiable {
    public var id: String { "\(trackID.rawValue):\(kind.rawValue):\(detail ?? "")" }
    public let trackID: MusicTrackID
    public let kind: MusicStemIssueKind
    public let detail: String?

    public init(trackID: MusicTrackID, kind: MusicStemIssueKind, detail: String? = nil) {
        self.trackID = trackID
        self.kind = kind
        self.detail = detail
    }
}

/// Pure stem-export plan. Each document keeps the source project's ID and
/// revision so the caller's `MusicRenderLease` still fences every frame.
public struct MusicStemExportPlan: Sendable {
    public let documents: [MusicDocument]
    public let blockingIssues: [MusicStemIssue]
    public let warnings: [MusicStemIssue]

    public init(documents: [MusicDocument], blockingIssues: [MusicStemIssue], warnings: [MusicStemIssue]) {
        self.documents = documents
        self.blockingIssues = blockingIssues
        self.warnings = warnings
    }

    public var canExport: Bool { !documents.isEmpty && blockingIssues.isEmpty }
    public var durationSeconds: Double {
        documents.map { Double($0.contentEndSample.value) / Double($0.tempoMap.sampleRate) }.max() ?? 0
    }
}

public enum MusicBatchEditing {
    public static func trackOperations(_ edit: MusicTrackBatchEdit, trackIDs: Set<MusicTrackID>,
                                       in document: MusicDocument) throws -> [MusicEditOp] {
        let targets = document.tracks.filter { trackIDs.contains($0.id) }
        guard !targets.isEmpty else { throw MusicError.invalidTrack(reason: "no matching tracks selected") }
        switch edit {
        case .remove:
            return targets.map { .removeTrack($0.id) }
        case .setMuted(let value):
            return try targets.map { track in
                var strip = track.strip; strip.muted = value
                return .setStrip(track.id, try MusicStripSettings(gain: strip.gain, pan: strip.pan, muted: strip.muted,
                    soloed: strip.soloed, recordArmed: strip.recordArmed, inputMonitoring: strip.inputMonitoring))
            }
        case .setSoloed(let value):
            return try targets.map { track in
                var strip = track.strip; strip.soloed = value
                return .setStrip(track.id, try MusicStripSettings(gain: strip.gain, pan: strip.pan, muted: strip.muted,
                    soloed: strip.soloed, recordArmed: strip.recordArmed, inputMonitoring: strip.inputMonitoring))
            }
        case .setRecordArmed(let value):
            return try targets.map { track in
                var strip = track.strip; strip.recordArmed = value
                return .setStrip(track.id, try MusicStripSettings(gain: strip.gain, pan: strip.pan, muted: strip.muted,
                    soloed: strip.soloed, recordArmed: strip.recordArmed, inputMonitoring: strip.inputMonitoring))
            }
        case .setGain(let gain):
            return try targets.map { track in
                .setStrip(track.id, try MusicStripSettings(gain: gain, pan: track.strip.pan, muted: track.strip.muted,
                    soloed: track.strip.soloed, recordArmed: track.strip.recordArmed, inputMonitoring: track.strip.inputMonitoring))
            }
        case .setPan(let pan):
            return try targets.map { track in
                .setStrip(track.id, try MusicStripSettings(gain: track.strip.gain, pan: pan, muted: track.strip.muted,
                    soloed: track.strip.soloed, recordArmed: track.strip.recordArmed, inputMonitoring: track.strip.inputMonitoring))
            }
        }
    }

    public static func clipOperations(_ edit: MusicClipBatchEdit, clipIDs: Set<MusicClipID>,
                                      in document: MusicDocument) throws -> [MusicEditOp] {
        let targets = document.tracks.flatMap(\.clips).filter { clipIDs.contains($0.id) }
        guard !targets.isEmpty else { throw MusicError.invalidClip(reason: "no matching clips selected") }
        switch edit {
        case .remove:
            return targets.map { .removeClip($0.id) }
        case .duplicate:
            return try targets.map { .insertClip(try MusicWorkbenchEditing.duplicate($0, tempoMap: document.tempoMap)) }
        case .splitAt(let sample):
            var operations: [MusicEditOp] = []
            for clip in targets {
                let end = try clip.endSample(tempoMap: document.tempoMap)
                guard sample.value > clip.offset.value, sample.value < end.value else { continue }
                operations += try MusicWorkbenchEditing.split(clip, at: sample, tempoMap: document.tempoMap)
            }
            guard !operations.isEmpty else {
                throw MusicError.invalidClip(reason: "split position is outside every selected clip")
            }
            return operations
        case .setGain(let gain):
            return try targets.map { clip in
                var updated = clip
                switch clip.body {
                case .audio(var payload):
                    payload = try MusicAudioClipPayload(assetID: payload.assetID, trimStartSamples: payload.trimStartSamples,
                        durationSamples: payload.durationSamples, fadeInSamples: payload.fadeInSamples,
                        fadeOutSamples: payload.fadeOutSamples, gain: gain, pan: payload.pan)
                    updated.body = .audio(payload)
                case .midi:
                    throw MusicError.invalidClip(reason: "clip gain applies to audio clips only")
                }
                return .updateClip(updated)
            }
        }
    }

    /// Rebinds an asset slot and every referencing audio clip in one atomic
    /// batch. The replacement must already be inspected and carry a fresh ID.
    public static func relinkOperations(assetID: MusicAssetID, replacement: MusicAsset,
                                        in document: MusicDocument) throws -> [MusicEditOp] {
        guard let expected = document.assets.first(where: { $0.id == assetID }) else {
            throw MusicError.invalidAsset(reason: "unknown asset \(assetID)")
        }
        var operations: [MusicEditOp] = [.replaceAsset(expected: expected, replacement: replacement)]
        for track in document.tracks {
            for clip in track.clips {
                guard case .audio(var payload) = clip.body, payload.assetID == assetID else { continue }
                payload = try MusicAudioClipPayload(assetID: replacement.id, trimStartSamples: payload.trimStartSamples,
                    durationSamples: payload.durationSamples, fadeInSamples: payload.fadeInSamples,
                    fadeOutSamples: payload.fadeOutSamples, gain: payload.gain, pan: payload.pan)
                var updated = clip; updated.body = .audio(payload)
                operations.append(.updateClip(updated))
            }
        }
        var draft = document
        for op in operations { try draft.apply(op) }
        try draft.validate()
        return operations
    }

    /// Builds one isolated render document per populated target track. Bus
    /// routing, faders and effects stay intact, while bus solo and automation
    /// lanes that the offline renderer cannot play are cleared/reported.
    public static func stemPlan(trackIDs: Set<MusicTrackID>?, in document: MusicDocument,
                                missingAssetIDs: Set<MusicAssetID> = []) throws -> MusicStemExportPlan {
        try document.validate()
        let targets = document.tracks.filter { track in
            if let trackIDs { return trackIDs.contains(track.id) && !track.clips.isEmpty }
            return !track.clips.isEmpty
        }
        guard !targets.isEmpty else { throw MusicError.invalidBatch(reason: "no populated tracks to export") }
        let anySolo = document.tracks.contains { $0.strip.soloed }
        let anyBusSolo = document.buses.contains { $0.strip.soloed }
        var documents: [MusicDocument] = []
        var blocking: [MusicStemIssue] = []
        var warnings: [MusicStemIssue] = []
        for track in targets {
            let stem = try stemDocument(for: track, in: document)
            if track.strip.muted || (anySolo && !track.strip.soloed) {
                warnings.append(.init(trackID: track.id, kind: .mutedInMix))
            }
            if track.strip.gain == 0 { warnings.append(.init(trackID: track.id, kind: .silentTrack)) }
            if anyBusSolo { warnings.append(.init(trackID: track.id, kind: .omittedAutomation, detail: "busSolo")) }
            let routedBusIDs = Set([track.outputBusID] + track.sends.map(\.busID))
            if document.buses.contains(where: { routedBusIDs.contains($0.id) && $0.strip.muted }) {
                warnings.append(.init(trackID: track.id, kind: .mutedBus))
            }
            if document.automationLanes.contains(where: { $0.ownerID != track.id.rawValue || $0.target != .trackGain }) {
                warnings.append(.init(trackID: track.id, kind: .omittedAutomation))
            }
            if track.kind == .midi {
                guard let instrument = track.instrument, instrument.pluginID == MusicTimbre.synthID,
                      instrument.stateBlob.isEmpty, instrument.enabled else {
                    blocking.append(.init(trackID: track.id, kind: .missingInstrument))
                    continue
                }
                let unsupported = track.clips.contains { clip in
                    guard case .midi(let payload) = clip.body else { return false }
                    return payload.controllerPoints.contains { ![1, 64, 128].contains($0.controller) }
                }
                if unsupported {
                    blocking.append(.init(trackID: track.id, kind: .unsupportedController))
                    continue
                }
            }
            let missing = track.clips.compactMap { clip -> MusicAssetID? in
                guard case .audio(let payload) = clip.body else { return nil }
                if missingAssetIDs.contains(payload.assetID)
                    || !document.assets.contains(where: { $0.id == payload.assetID }) { return payload.assetID }
                return nil
            }
            if let first = missing.first {
                blocking.append(.init(trackID: track.id, kind: .missingAsset, detail: first.rawValue))
                continue
            }
            try stem.validate()
            documents.append(stem)
        }
        return MusicStemExportPlan(documents: documents, blockingIssues: blocking, warnings: warnings)
    }

    public static func stemDocument(for track: MusicTrack, in document: MusicDocument) throws -> MusicDocument {
        var audible = track
        audible.strip = try MusicStripSettings(gain: track.strip.gain, pan: track.strip.pan, muted: false,
            soloed: true, recordArmed: false, inputMonitoring: false)
        var buses = document.buses
        for index in buses.indices where buses[index].strip.soloed {
            let strip = buses[index].strip
            buses[index].strip = try MusicStripSettings(gain: strip.gain, pan: strip.pan, muted: strip.muted,
                soloed: false, recordArmed: strip.recordArmed, inputMonitoring: strip.inputMonitoring)
        }
        let lanes = audible.kind == .audio
            ? document.automationLanes.filter { $0.ownerID == track.id.rawValue && $0.target == .trackGain }
            : []
        return try MusicDocument(schemaVersion: document.schemaVersion, id: document.id, name: document.name,
            createdAt: document.createdAt, updatedAt: document.updatedAt, revision: document.revision,
            tempoMap: document.tempoMap, assets: document.assets, tracks: [audible], buses: buses,
            timbres: document.timbres, masterStrip: document.masterStrip, automationLanes: lanes)
    }

    /// Sanitized per-track stem filename stem (no extension or path separators).
    public static func stemFileStem(index: Int, track: MusicTrack, revision: Int64, unique: String) -> String {
        let cleaned = track.name.components(separatedBy: CharacterSet(charactersIn: "/\\:\0\n\r\t").union(.controlCharacters))
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        let label = cleaned.isEmpty ? "track" : String(cleaned.prefix(60))
        return String(format: "stem-%02d-%@-r%lld-%@", index + 1, label, revision, unique)
    }
}
