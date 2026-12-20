// SPDX-License-Identifier: MPL-2.0
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import FloeCore
import FloeWorkbench

// MARK: - Bilingual value

/// UIKit-free bilingual string so the same planning/preflight engine runs in
/// the App and in headless package qualification.
public struct StudioMediaCopy: Sendable, Hashable, Codable {
    public let zh: String
    public let en: String
    public init(_ zh: String, _ en: String) { self.zh = zh; self.en = en }
    public func text(chinese: Bool) -> String { chinese ? zh : en }
}

// MARK: - Asset inspection and relink

public enum MediaAssetAvailability: String, Sendable, Codable, Hashable {
    case available
    case missing
    case notRegularFile
    case outsideRoot
    case sizeMismatch
    case hashMismatch

    public var isUsable: Bool { self == .available }
}

public struct MediaAssetInspection: Sendable, Hashable, Identifiable {
    public let asset: MediaAssetReference
    public let availability: MediaAssetAvailability
    public let actualBytes: Int64?
    public let generation: UInt64
    public let uses: [MediaPreparedAssetUse]
    public var id: UUID { asset.id }
    public var isMissing: Bool { !availability.isUsable }

    public init(asset: MediaAssetReference, availability: MediaAssetAvailability, actualBytes: Int64?,
                generation: UInt64, uses: [MediaPreparedAssetUse]) {
        self.asset = asset; self.availability = availability; self.actualBytes = actualBytes
        self.generation = generation; self.uses = uses
    }
}

public enum MediaWorkbenchEngineError: Error, Sendable, Equatable, LocalizedError {
    case missingAsset(UUID)
    case kindMismatch(expected: String, actual: String)
    case replacementTooShort(asset: String, required: Double, available: Double)
    case proxyCannotBeRelinked(String)
    case emptySelection
    case noMatchingClips
    case invalidParameter(String)
    case staleLayer(UUID)
    case staleAsset(UUID)

    public var errorDescription: String? {
        switch self {
        case .missingAsset(let id): return "Missing media asset \(id.uuidString)"
        case .kindMismatch(let expected, let actual): return "Replacement kind \(actual) does not match \(expected)"
        case .replacementTooShort(let name, let required, let available):
            return String(format: "Replacement for %@ is %.2fs; a clip needs %.2fs", name, available, required)
        case .proxyCannotBeRelinked(let name): return "Relink the editable compound source instead of rendered proxy \(name)"
        case .emptySelection: return "No layers or clips selected"
        case .noMatchingClips: return "The edit does not apply to any selected clip"
        case .invalidParameter(let reason): return reason
        case .staleLayer(let id): return "Layer \(id.uuidString) changed"
        case .staleAsset:
            return FloeL10n.bilingual(
                chinese: "素材或工程在重新链接期间已更新。已重新读取最新内容，请重新选择素材后再链接。",
                english: "The asset or project changed while relinking. Reloaded the latest content; choose the asset again to relink.")
        }
    }
}

/// Captures the exact asset value, per-asset generation and document revision
/// when the user initiates a relink. Re-checked after staging and again at
/// the commit boundary so an assistant or later edit is never overwritten.
public struct MediaRelinkExpectation: Sendable, Equatable {
    public let projectID: UUID
    public let assetID: UUID
    public let expectedAsset: MediaAssetReference
    public let expectedGeneration: UInt64
    public let expectedDocumentRevision: Int64

    public init(asset: MediaAssetReference, in document: MediaPreparedDocument) throws {
        // Missing or already-replaced same-ID assets are both a changed base.
        guard document.asset(asset.id) == asset else { throw MediaWorkbenchEngineError.staleAsset(asset.id) }
        self.projectID = document.id
        self.assetID = asset.id
        self.expectedAsset = asset
        self.expectedGeneration = document.assetRevisions?[asset.id] ?? 0
        self.expectedDocumentRevision = document.revision
    }

    public func validate(in document: MediaPreparedDocument) throws {
        guard document.id == projectID else { throw MediaPreparedCoreError.documentChanged }
        guard document.revision == expectedDocumentRevision,
              document.asset(assetID) == expectedAsset,
              (document.assetRevisions?[assetID] ?? 0) == expectedGeneration else {
            throw MediaWorkbenchEngineError.staleAsset(assetID)
        }
    }
}

public enum MediaWorkbenchAssetInspector {
    /// Resolves an asset strictly inside `root`, refusing symlinks that escape
    /// the original's directory. Absolute legacy paths are accepted only when
    /// they still resolve inside `root`.
    public static func resolve(_ asset: MediaAssetReference, root: URL) -> (url: URL?, availability: MediaAssetAvailability) {
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = (asset.relativePath.hasPrefix("/")
            ? URL(fileURLWithPath: asset.relativePath)
            : canonicalRoot.appendingPathComponent(asset.relativePath)).standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath()
        guard resolved.path == canonicalRoot.path || resolved.path.hasPrefix(canonicalRoot.path + "/") else {
            return (nil, .outsideRoot)
        }
        var statValue = stat()
        guard lstat(resolved.path, &statValue) == 0 else { return (resolved, .missing) }
        guard (statValue.st_mode & S_IFMT) == S_IFREG else { return (resolved, .notRegularFile) }
        return (resolved, .available)
    }

    public static func inspect(_ asset: MediaAssetReference, in document: MediaPreparedDocument,
                               root: URL, verifyHash: Bool = false) -> MediaAssetInspection {
        let (url, base) = resolve(asset, root: root)
        var availability = base
        var actualBytes: Int64?
        if availability == .available, let url {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile != true { availability = .notRegularFile }
            else {
                actualBytes = values?.fileSize.map(Int64.init)
                if let expected = asset.byteCount, expected > 0, let actualBytes, actualBytes != expected {
                    availability = .sizeMismatch
                } else if verifyHash, let expectedHash = asset.contentHash?.lowercased(), !expectedHash.isEmpty,
                          let digest = try? sha256File(url), digest != expectedHash {
                    availability = .hashMismatch
                }
            }
        }
        return MediaAssetInspection(asset: asset, availability: availability, actualBytes: actualBytes,
            generation: document.assetRevisions?[asset.id] ?? 0,
            uses: MediaPreparedAssets.references(to: asset.id, in: document))
    }

    public static func inspectAll(in document: MediaPreparedDocument, root: URL,
                                  verifyHash: Bool = false) -> [MediaAssetInspection] {
        document.assets.map { inspect($0, in: document, root: root, verifyHash: verifyHash) }
    }

    public static func sha256File(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Validates the original relink intent against the latest document before
    /// planning operations, so a same-ID replacement by the assistant or user
    /// is rejected instead of silently re-based and overwritten.
    public static func relinkOperations(expectation: MediaRelinkExpectation, replacement: MediaAssetReference,
                                        in document: MediaPreparedDocument) throws -> [MediaPreparedOperation] {
        try expectation.validate(in: document)
        return try relinkOperations(assetID: expectation.assetID, replacement: replacement, in: document)
    }

    /// Builds one atomic relink batch: replaces the asset slot (keeping its ID
    /// and advancing its generation), marks any compound that embeds the asset
    /// as needing a fresh proxy render, and validates the resulting document.
    public static func relinkOperations(assetID: UUID, replacement: MediaAssetReference,
                                        in document: MediaPreparedDocument) throws -> [MediaPreparedOperation] {
        guard let existing = document.asset(assetID) else { throw MediaWorkbenchEngineError.missingAsset(assetID) }
        guard replacement.id == assetID else {
            throw MediaWorkbenchEngineError.invalidParameter("replacement must keep the asset ID")
        }
        guard replacement.kind == existing.kind else {
            throw MediaWorkbenchEngineError.kindMismatch(expected: existing.kind.rawValue, actual: replacement.kind.rawValue)
        }
        guard replacement.relativePath != existing.relativePath || replacement.contentHash != existing.contentHash
                || replacement.byteCount != existing.byteCount else {
            throw MediaWorkbenchEngineError.invalidParameter("replacement matches the current asset reference")
        }
        if let required = document.trackGraph.tracks.flatMap(\.clips)
            .filter({ $0.assetID == assetID && $0.compound == nil })
            .map({ $0.sourceRange.endSeconds }).max(),
           let available = replacement.metadata?.durationSeconds, existing.kind != .image,
           available + 0.001 < required {
            throw MediaWorkbenchEngineError.replacementTooShort(asset: existing.originalName, required: required, available: available)
        }
        let generation = document.assetRevisions?[assetID] ?? 0
        guard generation < UInt64.max else { throw MediaWorkbenchEngineError.invalidParameter("asset generation overflow") }
        var operations: [MediaPreparedOperation] = [
            .init(action: .replaceAsset(expected: existing, expectedRevision: generation, replacement: replacement))
        ]
        for track in document.trackGraph.tracks {
            for clip in track.clips {
                guard var compound = clip.compound else { continue }
                guard compound.proxy.video.id != assetID, compound.proxy.audio?.id != assetID else {
                    throw MediaWorkbenchEngineError.proxyCannotBeRelinked(compound.name)
                }
                guard compound.source.asset(assetID) != nil else { continue }
                var inner = try MediaPreparedCompounds.source(clipID: clip.id, in: document)
                if let index = inner.assets.firstIndex(where: { $0.id == assetID }) {
                    inner.assets[index] = replacement
                    inner.assetRevisions = inner.assetRevisions ?? [:]
                    inner.assetRevisions?[assetID] = generation + 1
                }
                compound.source = inner
                compound.needsRender = true
                var anchor = clip; anchor.compound = compound
                operations.append(.init(action: .replaceClip(trackID: track.id, clipID: clip.id,
                    expectedRevision: clip.revision, clip: anchor)))
            }
        }
        var draft = document
        let mutation = try MediaPreparedEngine.apply(operations, to: &draft)
        guard !mutation.isEmpty else { throw MediaWorkbenchEngineError.invalidParameter("no relink changes") }
        try MediaPreparedIntegrity.validate(draft)
        return operations
    }
}

// MARK: - Batch clip editing

public enum MediaClipBatchEdit: Sendable, Hashable {
    case setMuted(Bool)
    case setSpeed(Double)
    case setVolume(Double)
    case splitAtPlayhead(Double)
    case remove
}

public enum MediaWorkbenchClipBatchPlanner {
    public static func time(_ seconds: Double) throws -> MediaRationalTime {
        guard seconds.isFinite, abs(seconds) <= 100_000 else { throw MediaWorkbenchEngineError.invalidParameter("time out of range") }
        return try .init(value: Int64((seconds * 90_000).rounded()), timescale: 90_000)
    }

    public static func range(start: Double, duration: Double) throws -> MediaTimeRange {
        try .init(start: time(start), duration: time(duration))
    }

    /// Plans one atomic batch across `clipIDs`. Selected visual clips also
    /// carry their explicitly linked source-audio clips through speed/split.
    public static func plan(_ edit: MediaClipBatchEdit, clipIDs: Set<UUID>,
                            in document: MediaPreparedDocument) throws -> [MediaPreparedOperation] {
        guard !clipIDs.isEmpty else { throw MediaWorkbenchEngineError.emptySelection }
        let allClips = document.trackGraph.tracks.flatMap { track in track.clips.map { (track, $0) } }
        let targets = allClips.filter { clipIDs.contains($0.1.id) }
        guard !targets.isEmpty else { throw MediaWorkbenchEngineError.noMatchingClips }
        var operations: [MediaPreparedOperation] = []
        var replaced = Set<UUID>()
        var inserted = Set<UUID>()
        var removed = Set<UUID>()

        func replace(_ track: MediaPreparedTrack, _ clip: MediaPreparedClip) throws {
            guard !replaced.contains(clip.id), !removed.contains(clip.id) else {
                throw MediaWorkbenchEngineError.invalidParameter("overlapping batch clip edits")
            }
            replaced.insert(clip.id)
            operations.append(.init(action: .replaceClip(trackID: track.id, clipID: clip.id,
                expectedRevision: clip.revision, clip: clip)))
        }

        switch edit {
        case .remove:
            for (track, clip) in targets where !track.isLocked {
                if clip.compound != nil {
                    operations += try MediaPreparedCompounds.deleteOperations(clipID: clip.id, in: document)
                } else {
                    operations.append(.init(action: .removeClip(trackID: track.id, clipID: clip.id, expectedRevision: clip.revision)))
                }
                removed.insert(clip.id)
            }
        case .setMuted(let muted):
            for (track, clip) in targets where !track.isLocked && track.kind != .caption {
                var next = clip; next.isMuted = muted
                try replace(track, next)
            }
        case .setVolume(let volume):
            guard volume.isFinite, (0...16).contains(volume) else {
                throw MediaWorkbenchEngineError.invalidParameter("clip volume must be 0...16")
            }
            for (track, clip) in targets where !track.isLocked && track.kind != .caption {
                var next = clip; next.volume = volume
                try replace(track, next)
            }
        case .setSpeed(let speed):
            guard speed.isFinite, (0.05...64).contains(speed) else {
                throw MediaWorkbenchEngineError.invalidParameter("clip speed must be 0.05...64")
            }
            for (track, clip) in targets where !track.isLocked && track.kind != .caption {
                guard clip.sourcePlayback?.holdSeconds == nil else { continue }
                let sourceDuration = clip.sourceRange.durationSeconds
                let newTimelineDuration = sourceDuration / speed
                guard newTimelineDuration > 0 else { continue }
                var next = clip; next.speed = speed
                next.timelineRange = try range(start: clip.timelineRange.startSeconds, duration: newTimelineDuration)
                next.keyframeTracks = try MediaAnimation.sliced(clip.keyframeTracks, from: 0, duration: newTimelineDuration)
                if let fade = next.fadeIn { next.fadeIn = try time(min(newTimelineDuration, fade.seconds)) }
                if let fade = next.fadeOut { next.fadeOut = try time(min(newTimelineDuration, fade.seconds)) }
                try replace(track, next)
                if track.kind == .visual {
                    for (audioTrack, linked) in allClips where audioTrack.kind == .audio && linked.sourceVisualClipID == clip.id {
                        var sound = linked; sound.speed = speed
                        sound.timelineRange = next.timelineRange; sound.sourceRange = next.sourceRange
                        sound.sourcePlayback = next.sourcePlayback
                        sound.fadeIn = try linked.fadeIn.map { try time(min(newTimelineDuration, $0.seconds)) }
                        sound.fadeOut = try linked.fadeOut.map { try time(min(newTimelineDuration, $0.seconds)) }
                        try replace(audioTrack, sound)
                    }
                }
            }
        case .splitAtPlayhead(let playhead):
            guard playhead.isFinite, playhead >= 0 else { throw MediaWorkbenchEngineError.invalidParameter("invalid playhead") }
            for (track, clip) in targets where !track.isLocked && track.kind != .caption {
                let offset = playhead - clip.timelineRange.startSeconds
                guard offset > 0.000_5, offset < clip.timelineRange.durationSeconds - 0.000_5 else { continue }
                var left = clip
                var right = clip; right.id = UUID(); right.revision = 0
                let leftDuration = offset, rightDuration = clip.timelineRange.durationSeconds - offset
                right.timelineRange = try range(start: playhead, duration: rightDuration)
                let advanced = try MediaSourcePlaybackMath.sourceTrim(sourceStart: clip.sourceRange.startSeconds,
                    sourceDuration: clip.sourceRange.durationSeconds, speed: clip.speed, offset: offset,
                    duration: rightDuration, playback: clip.sourcePlayback)
                right.sourceRange = try range(start: advanced.start, duration: advanced.duration)
                let leftSource = try MediaSourcePlaybackMath.sourceTrim(sourceStart: clip.sourceRange.startSeconds,
                    sourceDuration: clip.sourceRange.durationSeconds, speed: clip.speed, offset: 0,
                    duration: leftDuration, playback: clip.sourcePlayback)
                left.timelineRange = try range(start: clip.timelineRange.startSeconds, duration: leftDuration)
                left.sourceRange = try range(start: leftSource.start, duration: leftSource.duration)
                right.keyframeTracks = try MediaAnimation.sliced(clip.keyframeTracks, from: offset, duration: rightDuration)
                left.keyframeTracks = try MediaAnimation.sliced(clip.keyframeTracks, from: 0, duration: leftDuration)
                if let fade = left.fadeOut { left.fadeOut = try time(min(leftDuration, fade.seconds)) }
                if let fade = right.fadeIn { right.fadeIn = try time(min(rightDuration, fade.seconds)) }
                right.leadingTransition = .none; right.transitionDuration = nil
                try replace(track, left)
                guard !inserted.contains(right.id) else { continue }
                inserted.insert(right.id)
                operations.append(.init(action: .insertClip(trackID: track.id, clip: right, index: nil)))
                if track.kind == .visual {
                    for (audioTrack, linked) in allClips where audioTrack.kind == .audio && linked.sourceVisualClipID == clip.id {
                        var leftSound = linked
                        leftSound.timelineRange = left.timelineRange; leftSound.sourceRange = left.sourceRange
                        leftSound.speed = left.speed; leftSound.sourcePlayback = left.sourcePlayback
                        if let fade = leftSound.fadeOut { leftSound.fadeOut = try time(min(leftDuration, fade.seconds)) }
                        try replace(audioTrack, leftSound)
                        var rightSound = linked; rightSound.id = UUID(); rightSound.revision = 0
                        rightSound.sourceVisualClipID = right.id
                        rightSound.timelineRange = right.timelineRange; rightSound.sourceRange = right.sourceRange
                        rightSound.speed = right.speed; rightSound.sourcePlayback = right.sourcePlayback
                        rightSound.fadeIn = nil
                        if let fade = rightSound.fadeOut { rightSound.fadeOut = try time(min(rightDuration, fade.seconds)) }
                        operations.append(.init(action: .insertClip(trackID: audioTrack.id, clip: rightSound, index: nil)))
                    }
                }
            }
        }
        guard !operations.isEmpty else { throw MediaWorkbenchEngineError.noMatchingClips }
        var draft = document
        _ = try MediaPreparedEngine.apply(operations, to: &draft)
        try MediaPreparedIntegrity.validate(draft)
        return operations
    }
}

// MARK: - Export preflight

public enum MediaPreflightSeverity: String, Sendable, Codable, Hashable {
    case blocking
    case warning
}

public struct MediaPreflightIssue: Sendable, Hashable, Identifiable {
    public let code: String
    public let severity: MediaPreflightSeverity
    public let copy: StudioMediaCopy
    public let assetID: UUID?
    public let clipID: UUID?
    public var id: String { "\(code):\(assetID?.uuidString ?? ""):\(clipID?.uuidString ?? "")" }

    public init(code: String, severity: MediaPreflightSeverity, copy: StudioMediaCopy,
                assetID: UUID? = nil, clipID: UUID? = nil) {
        self.code = code; self.severity = severity; self.copy = copy; self.assetID = assetID; self.clipID = clipID
    }
}

public struct MediaExportPreflightReport: Sendable, Hashable {
    public let revision: Int64
    public let issues: [MediaPreflightIssue]
    public let assets: [MediaAssetInspection]
    public let visibleVideoClips: Int
    public let audibleClips: Int
    public let captionClips: Int
    public let durationSeconds: Double

    public var blockingIssues: [MediaPreflightIssue] { issues.filter { $0.severity == .blocking } }
    public var warnings: [MediaPreflightIssue] { issues.filter { $0.severity == .warning } }
    public var canExport: Bool { blockingIssues.isEmpty }
    public var missingAssets: [MediaAssetInspection] { assets.filter(\.isMissing) }
}

public enum MediaWorkbenchExportPreflight {
    public static func evaluate(project: MediaProject, root: URL, saving: Bool, pendingSubmissions: Int,
                                processingTool: Bool, rendering: Bool, hasUnappliedWarp: Bool,
                                verifyHashes: Bool = false) -> MediaExportPreflightReport {
        let document = project.prepared!
        let assets = MediaWorkbenchAssetInspector.inspectAll(in: document, root: root, verifyHash: verifyHashes)
        let byID = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        var issues: [MediaPreflightIssue] = []

        if saving || pendingSubmissions > 0 || processingTool {
            issues.append(.init(code: "busy", severity: .blocking,
                copy: .init("请等待当前保存或处理完成后再导出。", "Wait for the current save or edit to finish before exporting.")))
        }
        if hasUnappliedWarp {
            issues.append(.init(code: "unappliedWarp", severity: .blocking,
                copy: .init("请先应用或取消当前的透视/变形调整。", "Apply or cancel the current perspective or distort adjustment first.")))
        }
        if rendering {
            issues.append(.init(code: "rendering", severity: .warning,
                copy: .init("已有一个导出任务正在进行。", "Another export is already running.")))
        }

        let visualClips = document.trackGraph.tracks.filter { $0.kind == .visual && !$0.isMuted }
            .flatMap(\.clips).filter { $0.timelineRange.durationSeconds > 0 }
        let audibleClips = document.trackGraph.tracks.filter { $0.kind == .audio && !$0.isMuted }
            .flatMap(\.clips).filter { !$0.isMuted && $0.timelineRange.durationSeconds > 0 }
        let captions = document.trackGraph.tracks.filter { $0.kind == .caption }.flatMap(\.clips)
        if project.kind == .video && visualClips.isEmpty {
            issues.append(.init(code: "emptyTimeline", severity: .blocking,
                copy: .init("时间线还没有可导出的画面。请先加入并显示视频或图片片段。",
                            "The timeline has no visible frames to export. Add a video or image clip and make it visible.")))
        }

        for status in assets where status.isMissing {
            let onlyUnused = status.uses.isEmpty
            let severity: MediaPreflightSeverity = onlyUnused ? .warning : .blocking
            let detail: StudioMediaCopy
            switch status.availability {
            case .missing:
                detail = .init("素材文件缺失：\(status.asset.originalName)", "Missing asset file: \(status.asset.originalName)")
            case .outsideRoot:
                detail = .init("素材路径不在工程目录内：\(status.asset.originalName)", "Asset lies outside the project folder: \(status.asset.originalName)")
            case .notRegularFile:
                detail = .init("素材不是可读文件：\(status.asset.originalName)", "Asset is not a readable file: \(status.asset.originalName)")
            case .sizeMismatch:
                detail = .init("素材大小与导入时不一致：\(status.asset.originalName)", "Asset size differs from import: \(status.asset.originalName)")
            case .hashMismatch:
                detail = .init("素材校验值与导入时不一致：\(status.asset.originalName)", "Asset checksum differs from import: \(status.asset.originalName)")
            case .available:
                detail = .init(status.asset.originalName, status.asset.originalName)
            }
            issues.append(.init(code: "asset.\(status.availability.rawValue)", severity: severity, copy: detail, assetID: status.id))
        }

        var hasCanvasVisual = false
        for track in document.trackGraph.tracks {
            if track.isLocked, track.clips.contains(where: { $0.timelineRange.durationSeconds > 0 }) {
                issues.append(.init(code: "lockedTrack", severity: .warning,
                    copy: .init("轨道“\(track.name)”已锁定，批量编辑会跳过它。", "Track “\(track.name)” is locked and skipped by batch edits.")))
            }
            for clip in track.clips {
                if clip.timelineRange.durationSeconds <= 0 {
                    issues.append(.init(code: "zeroDuration", severity: .blocking,
                        copy: .init("存在时长为 0 的片段，请删除或修剪。", "A clip has zero duration; delete or trim it."), clipID: clip.id))
                }
                if let assetID = clip.assetID, let status = byID[assetID], status.availability == .available,
                   let limit = status.asset.metadata?.durationSeconds, status.asset.kind != .image,
                   clip.compound == nil, clip.sourceRange.endSeconds > limit + 0.001 {
                    issues.append(.init(code: "sourceOutOfRange", severity: .blocking,
                        copy: .init("片段“\(clip.captionText ?? track.name)”的源入点超出素材长度。",
                                    "A clip on “\(track.name)” reads past the end of its source asset."), assetID: assetID, clipID: clip.id))
                }
                if track.kind == .visual, !track.isMuted, clip.timelineRange.durationSeconds > 0 { hasCanvasVisual = true }
                if let hold = clip.sourcePlayback?.holdSeconds, !(0...clip.sourceRange.endSeconds).contains(hold) {
                    issues.append(.init(code: "invalidHold", severity: .blocking,
                        copy: .init("定格帧位置超出片段源范围。", "A freeze-frame lies outside the clip's source range."), clipID: clip.id))
                }
            }
        }
        if project.kind == .image {
            if document.layers.isEmpty || !document.layers.contains(where: { $0.isVisible && $0.opacity > 0 }) {
                issues.append(.init(code: "noVisibleLayer", severity: .blocking,
                    copy: .init("没有可见图层，导出将是空白画布。", "No visible layers; the export would be a blank canvas.")))
            }
        } else if !hasCanvasVisual {
            issues.append(.init(code: "noVisibleFrame", severity: .blocking,
                copy: .init("没有可见的视频轨画面。", "No visible video-track frames.")))
        }
        if project.kind == .video, !audibleClips.isEmpty, document.trackGraph.masterMuted {
            issues.append(.init(code: "masterMuted", severity: .warning,
                copy: .init("主混音已静音，导出的视频将没有声音。", "Master mix is muted; the exported video will be silent.")))
        }
        return MediaExportPreflightReport(revision: document.revision, issues: issues, assets: assets,
            visibleVideoClips: visualClips.count, audibleClips: audibleClips.count,
            captionClips: captions.count, durationSeconds: document.trackGraph.totalDurationSeconds)
    }
}

// MARK: - Non-destructive layer mask planning

public enum MediaWorkbenchMaskPlanner {
    /// Applies the current selection (vector OR pixel coverage) as a native
    /// non-destructive `MediaPreparedLayerMask` without rasterizing the layer.
    public static func applySelection(_ selection: ImageSelection?, to layerID: UUID,
                                      in document: MediaPreparedDocument) throws -> [MediaPreparedOperation] {
        guard let layer = document.layer(layerID) else { throw MediaWorkbenchEngineError.staleLayer(layerID) }
        guard !layer.isLocked else { throw MediaWorkbenchEngineError.invalidParameter("layer is locked") }
        guard let selection, !selection.isEmpty else { throw MediaWorkbenchEngineError.emptySelection }
        var mask = layer.mask ?? MediaPreparedLayerMask()
        mask.vector = selection
        return [.init(action: .setLayerMask(id: layerID, expectedRevision: layer.revision, mask: mask))]
    }

    public static func setEnabled(_ enabled: Bool, inverted: Bool? = nil, on layerID: UUID,
                                  in document: MediaPreparedDocument) throws -> [MediaPreparedOperation] {
        guard let layer = document.layer(layerID), var mask = layer.mask else { throw MediaWorkbenchEngineError.emptySelection }
        mask.isEnabled = enabled
        if let inverted { mask.isInverted = inverted }
        return [.init(action: .setLayerMask(id: layerID, expectedRevision: layer.revision, mask: mask))]
    }

    public static func clearPaintedStrokes(on layerID: UUID, in document: MediaPreparedDocument) throws -> [MediaPreparedOperation] {
        guard let layer = document.layer(layerID), var mask = layer.mask else { throw MediaWorkbenchEngineError.emptySelection }
        mask.strokes = []
        mask.featherStrokes = nil
        let next: MediaPreparedLayerMask? = mask.vector == nil ? nil : mask
        return [.init(action: .setLayerMask(id: layerID, expectedRevision: layer.revision, mask: next))]
    }

    public static func copyMask(from sourceID: UUID, to targetID: UUID,
                                in document: MediaPreparedDocument) throws -> [MediaPreparedOperation] {
        guard let source = document.layer(sourceID), let mask = source.mask,
              let target = document.layer(targetID), !target.isLocked else { throw MediaWorkbenchEngineError.emptySelection }
        return [.init(action: .setLayerMask(id: targetID, expectedRevision: target.revision, mask: mask))]
    }
}

// MARK: - Drawing / image selection restore

/// Bounded per-original UI selection snapshot. Stored beside (never inside)
/// the canonical project JSON so view state never dirties document history.
public struct MediaSelectionRestoreState: Sendable, Codable, Hashable {
    public static let maximumBytes = 2 * 1_024 * 1_024
    public var projectID: UUID
    public var revision: Int64
    public var selectedLayerID: UUID?
    public var selectedLayerIDs: [UUID]
    public var multipleLayerSelection: Bool
    public var selection: ImageSelection?
    public var expandedGroupIDs: [UUID]
    /// Remembers which children were grouped so undoing a group restores the
    /// user's prior multi-selection instead of dropping to nothing.
    public var groupChildren: [String: [UUID]]

    public init(projectID: UUID, revision: Int64, selectedLayerID: UUID?, selectedLayerIDs: [UUID],
                multipleLayerSelection: Bool, selection: ImageSelection?, expandedGroupIDs: [UUID],
                groupChildren: [String: [UUID]]) {
        self.projectID = projectID; self.revision = revision; self.selectedLayerID = selectedLayerID
        self.selectedLayerIDs = selectedLayerIDs; self.multipleLayerSelection = multipleLayerSelection
        self.selection = selection; self.expandedGroupIDs = expandedGroupIDs; self.groupChildren = groupChildren
    }
}

public enum MediaWorkbenchSelectionStore {
    public static func fileURL(root: URL, projectID: UUID) -> URL {
        root.appendingPathComponent("editor-selection-\(projectID.uuidString.lowercased()).json")
    }

    public static func capture(projectID: UUID, revision: Int64, selectedLayerID: UUID?,
                               selectedLayerIDs: Set<UUID>, multipleLayerSelection: Bool,
                               selection: ImageSelection?, expandedGroupIDs: Set<UUID>,
                               groupChildren: [UUID: [UUID]]) -> MediaSelectionRestoreState {
        MediaSelectionRestoreState(projectID: projectID, revision: revision, selectedLayerID: selectedLayerID,
            selectedLayerIDs: selectedLayerIDs.sorted { $0.uuidString < $1.uuidString },
            multipleLayerSelection: multipleLayerSelection, selection: selection,
            expandedGroupIDs: expandedGroupIDs.sorted { $0.uuidString < $1.uuidString },
            groupChildren: Dictionary(uniqueKeysWithValues: groupChildren.map { ($0.key.uuidString, $0.value) }))
    }

    /// Reconciles saved view state with the reopened document: dead layer IDs
    /// are pruned, and a selected group removed by undo/ungroup falls back to
    /// its remembered surviving children.
    public static func restore(_ saved: MediaSelectionRestoreState?,
                               in document: MediaPreparedDocument) -> (selectedID: UUID?, selectedIDs: Set<UUID>,
                                                                        multiple: Bool, selection: ImageSelection?,
                                                                        expanded: Set<UUID>, groupChildren: [UUID: [UUID]]) {
        let groupChildren = (saved?.groupChildren ?? [:]).reduce(into: [UUID: [UUID]]()) { result, pair in
            if let id = UUID(uuidString: pair.key) { result[id] = pair.value }
        }
        guard let saved, saved.projectID == document.id else {
            let fallback = document.layers.last?.id
            return (fallback, Set(fallback.map { [$0] } ?? []), false, nil, [], groupChildren)
        }
        let valid = Set(document.layers.map(\.id))
        var ids = Set(saved.selectedLayerIDs).intersection(valid)
        var selected = saved.selectedLayerID.flatMap { valid.contains($0) ? $0 : nil }
        var multiple = saved.multipleLayerSelection
        if selected == nil, let raw = saved.selectedLayerID, let children = groupChildren[raw] {
            let surviving = children.filter { valid.contains($0) }
            if !surviving.isEmpty {
                ids = Set(surviving); selected = surviving.last; multiple = surviving.count > 1
            }
        }
        if selected == nil { selected = ids.sorted { $0.uuidString < $1.uuidString }.last ?? document.layers.last?.id }
        if ids.isEmpty, let selected { ids = [selected] }
        if ids.count <= 1 { multiple = false }
        let selection = saved.selection.flatMap { $0.isEmpty ? nil : $0 }
        let expanded = Set(saved.expandedGroupIDs).intersection(valid)
        return (selected, ids, multiple, selection, expanded, groupChildren)
    }

    public static func save(_ state: MediaSelectionRestoreState, root: URL) throws {
        let encoder = JSONEncoder()
        let data = try encoder.encode(state)
        guard data.count <= MediaSelectionRestoreState.maximumBytes else { return }
        let target = fileURL(root: root, projectID: state.projectID)
        try data.write(to: target, options: .atomic)
    }

    public static func load(root: URL, projectID: UUID) -> MediaSelectionRestoreState? {
        let url = fileURL(root: root, projectID: projectID)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize,
              size > 0, size <= MediaSelectionRestoreState.maximumBytes,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return try? JSONDecoder().decode(MediaSelectionRestoreState.self, from: data)
    }
}
