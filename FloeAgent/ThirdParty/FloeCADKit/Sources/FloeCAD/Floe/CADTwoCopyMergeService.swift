import Foundation

@MainActor
final class CADTwoCopyMergeService {
    private final class Plan {
        weak var owner: FloeCADDocument?
        let source: URL
        let current: CADTwoCopyMergeSnapshot
        let incoming: CADTwoCopyMergeSnapshot
        let baseline: CADTwoCopyMergeSnapshot
        let changeCount: Int
        let review: CADTwoCopyMergeReview
        let expires = Date().addingTimeInterval(15 * 60)
        init(owner: FloeCADDocument, source: URL, current: CADTwoCopyMergeSnapshot,
             incoming: CADTwoCopyMergeSnapshot, baseline: CADTwoCopyMergeSnapshot,
             review: CADTwoCopyMergeReview) {
            self.owner = owner; self.source = source; self.current = current
            self.incoming = incoming; self.baseline = baseline
            self.changeCount = owner.liveChangeCount; self.review = review
        }
    }
    private static var plans: [UUID: Plan] = [:]
    let document: FloeCADDocument

    init(document: FloeCADDocument) { self.document = document }

    func compare(source: URL, baseVersionID: UUID) async throws -> CADTwoCopyMergeReview {
        try requireCurrent()
        guard !document.hasUnsavedChanges else {
            throw fail("unsaved", "cad.merge.saveFirst", "Save your changes before comparing copies.")
        }
        let sourcePath = source.standardizedFileURL.resolvingSymlinksInPath().path
        let targetPath = document.url.standardizedFileURL.resolvingSymlinksInPath().path
        guard source.pathExtension.lowercased() == "floecad", sourcePath != targetPath,
              !sourcePath.hasPrefix(targetPath + "/"), !targetPath.hasPrefix(sourcePath + "/") else {
            throw fail("source", "cad.merge.otherCopy", "Choose a different design copy.")
        }
        let revision = document.revision, content = document.contentSHA256, generation = document.liveChangeCount
        let target = document.url
        async let a = Self.read(target, baseVersionID: baseVersionID)
        async let b = Self.read(source, baseVersionID: baseVersionID)
        let (current, incoming) = try await (a, b)
        try Task.checkCancellation()
        try requireCurrent()
        guard generation == document.liveChangeCount, revision == document.revision,
              content == document.contentSHA256, current.manifest.contentSHA256 == content else {
            throw fail("stale", "cad.merge.stale", "A copy changed. Compare again before merging.")
        }
        // UUID/name are only selectors. A common base is established by its
        // complete verified canonical model AND exact content identity in
        // BOTH copied checkpoint packages, never by matching names or dates.
        guard current.base.modelSHA256 == incoming.base.modelSHA256,
              current.base.manifest.contentSHA256 == incoming.base.manifest.contentSHA256 else {
            throw fail("base_mismatch", "cad.merge.noSharedBase", "These copies do not share this design version.")
        }
        let base = CADTwoCopyMergeSnapshot(
            manifest: current.base.manifest, record: current.base.document,
            modelSHA256: current.base.modelSHA256, resourceSHA256: current.base.resourceSHA256, base: current.base)
        let rows = try CADTwoCopyMergeCore.rows(base: base, current: current, incoming: incoming)
        let review = CADTwoCopyMergeReview(
            id: UUID(), baseVersionID: baseVersionID, baseName: current.base.name,
            baseModelSHA256: base.modelSHA256, baseContentSHA256: base.manifest.contentSHA256,
            baseRevision: base.manifest.revision, currentRevision: revision,
            currentContentSHA256: content, currentModelSHA256: current.modelSHA256,
            incomingRevision: incoming.manifest.revision,
            incomingContentSHA256: incoming.manifest.contentSHA256, incomingModelSHA256: incoming.modelSHA256,
            rows: rows, conflictIDs: rows.filter { $0.status == "conflict" }.map(\.id),
            unsupportedIDs: rows.filter { $0.status == "unsupported" }.map(\.id))
        Self.plans = Self.plans.filter { $0.value.owner != nil && $0.value.expires > Date() && $0.value.owner !== document }
        // Bounded process RAM only; a plan is not an authorization token.
        if Self.plans.count >= 8, let oldest = Self.plans.min(by: { $0.value.expires < $1.value.expires })?.key {
            Self.plans.removeValue(forKey: oldest)
        }
        try Task.checkCancellation()
        Self.plans[review.id] = Plan(owner: document, source: source, current: current,
                                    incoming: incoming, baseline: base, review: review)
        return review
    }

    func cancel(_ id: UUID) {
        guard Self.plans[id]?.owner === document else { return }
        Self.plans.removeValue(forKey: id)
    }

    // MARK: - Common baseline checkpoints for independent copies

    /// Newest usable named checkpoint whose committed content (and canonical
    /// model, when recorded) exactly matches this document's current saved
    /// state. Read-only; never creates or rewrites a checkpoint.
    func matchingBaseVersion() async throws -> CADNamedVersionSummary? {
        try requireCurrent()
        let url = document.url
        let content = document.contentSHA256
        let model = document.modelSHA256
        return try await Self.detached {
            try Task.checkCancellation()
            CADPackageGate.acquire(url)
            defer { CADPackageGate.release(url) }
            return try CADNamedVersionStore(packageURL: url).list().first {
                $0.isUsable && $0.contentSHA256 == content && ($0.modelSHA256 == nil || $0.modelSHA256 == model)
            }
        }
    }

    /// Reuses the current committed state's existing named checkpoint or
    /// creates one through the ordinary named-version service. Only call on an
    /// independent copy unless the user explicitly asked to checkpoint this
    /// document.
    func ensureBaselineCheckpoint(named name: String) async throws -> CADNamedVersionSummary {
        try requireCurrent(writable: true)
        if let existing = try await matchingBaseVersion() { return existing }
        try requireCurrent(writable: true)
        return try await document.createNamedVersion(name: name).version
    }

    /// Read-only verified summary of one checkpoint in this package.
    func baselineSummary(_ baseVersionID: UUID) async throws -> CADNamedVersionSummary {
        try requireCurrent()
        return try await Self.readCheckpoint(at: document.url, id: baseVersionID)
    }

    static func readCheckpoint(at url: URL, id baseVersionID: UUID) async throws -> CADNamedVersionSummary {
        return try await Self.detached {
            try Self.loadUsableBaseline(url: url, id: baseVersionID).record.summary()
        }
    }

    /// Verifies that `other` carries the exact same canonical common baseline
    /// (`baseVersionID`, content digest and model digest) as this package.
    func verifySharedBaseline(_ baseVersionID: UUID, with other: URL) async throws -> CADNamedVersionSummary {
        try requireCurrent()
        let target = document.url
        try Self.validateDistinctPackage(other, target: target)
        return try await Self.detached {
            let local = try Self.loadUsableBaseline(url: target, id: baseVersionID)
            let remote = try Self.loadUsableBaseline(url: other, id: baseVersionID)
            guard local.modelSHA256 == remote.modelSHA256,
                  local.manifest.contentSHA256 == remote.manifest.contentSHA256 else {
                throw Self.failure("base_mismatch", "cad.merge.noSharedBase", "These copies do not share this design version.")
            }
            return local.record.summary()
        }
    }

    /// Installs a verified common checkpoint from a sibling copy into this
    /// package when this package does not yet carry `baseVersionID`.
    ///
    /// A checkpoint is copied as an immutable `versions/<uuid>` directory into
    /// hidden staging, re-verified through the exact `FileCADDocumentStore`
    /// package/model-digest path plus its `version.json` identity, and promoted
    /// under the package gate and this document's real owner lease. An existing
    /// checkpoint is never overwritten; if one is already present, both copies
    /// must prove identical content and model digests.
    @discardableResult
    func installCommonBaseline(from source: URL, baseVersionID: UUID) async throws -> CADNamedVersionSummary {
        try requireCurrent(writable: true)
        let target = document.url
        try Self.validateDistinctPackage(source, target: target)
        if let existing = try await baselineIfPresent(baseVersionID) {
            _ = try await verifySharedBaseline(baseVersionID, with: source)
            return existing
        }
        let owner = document.store
        let installed = try await Self.detached {
            try Task.checkCancellation()
            let incoming = try Self.loadUsableBaseline(url: source, id: baseVersionID)
            let manager = FileManager.default
            // A legacy-floor package must first be raised through
            // CADNamedVersionStore.create so older writers never strip versions/.
            let targetManifestData = try Data(contentsOf: target.appendingPathComponent("manifest.json"))
            let targetManifest = try JSONDecoder().decode(CADManifest.self, from: targetManifestData)
            guard targetManifest.schemaVersion >= CADDocumentFormat.namedVersionFormatVersion else {
                throw Self.failure("unsupported", "cad.merge.unsupported", "These changes cannot be merged yet.")
            }
            let versions = target.appendingPathComponent("versions", isDirectory: true)
            if manager.fileExists(atPath: versions.path) {
                guard try versions.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                    throw Self.failure("base_unreadable", "cad.merge.baseUnreadable", "The shared design version could not be read.")
                }
            } else {
                try manager.createDirectory(at: versions, withIntermediateDirectories: true)
            }
            let final = versions.appendingPathComponent(baseVersionID.uuidString, isDirectory: true)
            if manager.fileExists(atPath: final.path) {
                let existing = try Self.loadUsableBaseline(url: target, id: baseVersionID)
                guard existing.modelSHA256 == incoming.modelSHA256,
                      existing.manifest.contentSHA256 == incoming.manifest.contentSHA256 else {
                    throw Self.failure("base_mismatch", "cad.merge.noSharedBase", "These copies do not share this design version.")
                }
                return existing.record.summary()
            }
            let staging = versions.appendingPathComponent(".pending-\(UUID().uuidString)", isDirectory: true)
            do {
                try manager.createDirectory(at: staging, withIntermediateDirectories: false)
                let sourceRoot = source.appendingPathComponent("versions/\(baseVersionID.uuidString)", isDirectory: true)
                for leaf in ["version.json", "manifest.json", "document.json"] {
                    try Self.copyCheckpointFile(from: sourceRoot.appendingPathComponent(leaf),
                                                to: staging.appendingPathComponent(leaf))
                }
                let sourceBlobs = sourceRoot.appendingPathComponent("blobs", isDirectory: true)
                if manager.fileExists(atPath: sourceBlobs.path) {
                    var budget = CheckpointBudget()
                    try Self.copyCheckpointBlobs(from: sourceBlobs, to: staging.appendingPathComponent("blobs", isDirectory: true),
                                                 depth: 0, budget: &budget)
                }
                try Task.checkCancellation()
                let verified = try FileCADDocumentStore(packageURL: staging).verifiedPackage(at: staging)
                let recordData = try Data(contentsOf: staging.appendingPathComponent("version.json"))
                guard recordData.count <= CADNamedVersionStore.maximumRecordBytes else {
                    throw Self.failure("base_unreadable", "cad.merge.baseUnreadable", "The shared design version could not be read.")
                }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601 // CADNamedVersionStore.encoder()
                let record = try decoder.decode(CADNamedVersionRecord.self, from: recordData)
                let actualModel = try FileCADDocumentStore.modelDigest(
                    name: verified.manifest.name, unit: verified.manifest.unit,
                    tolerance: verified.manifest.tolerance, document: verified.document, blobs: verified.blobs)
                guard record.id == baseVersionID, record.recordVersion <= CADNamedVersionRecord.currentRecordVersion,
                      record.contentSHA256 == incoming.manifest.contentSHA256,
                      verified.manifest.contentSHA256 == incoming.manifest.contentSHA256,
                      verified.manifest.revision == incoming.manifest.revision,
                      record.sourceRevision == incoming.manifest.revision,
                      verified.manifest.schemaVersion == incoming.manifest.schemaVersion,
                      actualModel == incoming.modelSHA256,
                      (record.modelSHA256 ?? verified.modelSHA256) == incoming.modelSHA256,
                      !verified.formatAssessment.isOpaqueReadOnly else {
                    throw Self.failure("base_mismatch", "cad.merge.noSharedBase", "These copies do not share this design version.")
                }
                // Gate first, then the real owner lease — never the reverse.
                CADPackageGate.acquire(target)
                defer { CADPackageGate.release(target) }
                try owner.withActiveOwnerWriteLease {
                    guard !manager.fileExists(atPath: final.path) else {
                        throw Self.failure("stale", "cad.merge.stale", "A copy changed. Compare again before merging.")
                    }
                    try manager.moveItem(at: staging, to: final)
                }
                return record.summary()
            } catch {
                try? manager.removeItem(at: staging)
                throw error
            }
        }
        try requireCurrent(writable: true)
        document.project.hasNamedVersions = true
        document.project.formatVersion = max(document.project.formatVersion, installed.schemaVersion)
        return installed
    }

    private func baselineIfPresent(_ id: UUID) async throws -> CADNamedVersionSummary? {
        let url = document.url
        return try await Self.detached {
            let store = CADNamedVersionStore(packageURL: url)
            guard try store.list().contains(where: { $0.id == id }) else { return nil }
            return try Self.loadUsableBaseline(url: url, id: id).record.summary()
        }
    }

    private struct CheckpointBudget {
        var bytes = 0
        var nodes = 0
        static let maximumBytes = 512 * 1_024 * 1_024
        static let maximumNodes = 16_384
    }

    private nonisolated static func copyCheckpointFile(from source: URL, to destination: URL) throws {
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              source.standardizedFileURL.resolvingSymlinksInPath() == source.standardizedFileURL,
              let size = values.fileSize, size >= 0, size <= CheckpointBudget.maximumBytes else {
            throw Self.failure("base_unreadable", "cad.merge.baseUnreadable", "The shared design version could not be read.")
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw Self.failure("base_unreadable", "cad.merge.baseUnreadable", "The shared design version could not be read.")
        }
        try FileManager.default.copyItem(at: source, to: destination)
    }

    private nonisolated static func copyCheckpointBlobs(from source: URL, to destination: URL,
                                                        depth: Int, budget: inout CheckpointBudget) throws {
        try Task.checkCancellation()
        guard depth <= 32, (try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).isSymbolicLink != true else {
            throw Self.failure("base_unreadable", "cad.merge.baseUnreadable", "The shared design version could not be read.")
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        for child in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            try Task.checkCancellation()
            budget.nodes += 1
            guard budget.nodes <= CheckpointBudget.maximumNodes else {
                throw Self.failure("unsupported", "cad.merge.unsupported", "These changes cannot be merged yet.")
            }
            let info = try child.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey])
            guard info.isSymbolicLink != true,
                  child.standardizedFileURL.resolvingSymlinksInPath() == child.standardizedFileURL else {
                throw Self.failure("base_unreadable", "cad.merge.baseUnreadable", "The shared design version could not be read.")
            }
            let target = destination.appendingPathComponent(child.lastPathComponent)
            if info.isDirectory == true {
                try copyCheckpointBlobs(from: child, to: target, depth: depth + 1, budget: &budget)
            } else {
                guard info.isRegularFile == true, let size = info.fileSize, size >= 0,
                      size <= CheckpointBudget.maximumBytes - budget.bytes else {
                    throw Self.failure("unsupported", "cad.merge.unsupported", "These changes cannot be merged yet.")
                }
                budget.bytes += size
                try copyCheckpointFile(from: child, to: target)
            }
        }
    }

    private nonisolated static func loadUsableBaseline(url: URL, id: UUID) throws -> CADNamedVersionPackage {
        CADPackageGate.acquire(url)
        defer { CADPackageGate.release(url) }
        let package: CADNamedVersionPackage
        do { package = try CADNamedVersionStore(packageURL: url).load(id) }
        catch {
            throw Self.failure("base_unreadable", "cad.merge.baseUnreadable", "The shared design version could not be read.")
        }
        guard package.record.id == id, !package.state.isOpaqueForWrite,
              package.manifest.schemaVersion <= Project.currentFormatVersion,
              !package.modelSHA256.hasPrefix("content:"),
              package.manifest.contentSHA256 == package.record.contentSHA256,
              package.manifest.revision == package.record.sourceRevision else {
            throw Self.failure("unsupported", "cad.merge.unsupported", "These changes cannot be merged yet.")
        }
        return package
    }

    private nonisolated static func validateDistinctPackage(_ source: URL, target: URL) throws {
        let sourcePath = source.standardizedFileURL.resolvingSymlinksInPath().path
        let targetPath = target.standardizedFileURL.resolvingSymlinksInPath().path
        guard source.pathExtension.lowercased() == "floecad",
              sourcePath != targetPath, !sourcePath.hasPrefix(targetPath + "/"), !targetPath.hasPrefix(sourcePath + "/") else {
            throw Self.failure("source", "cad.merge.otherCopy", "Choose a different design copy.")
        }
    }

    private nonisolated static func failure(_ code: String, _ key: String, _ fallback: String) -> CADDocumentError {
        CADTwoCopyMergeCore.failure(code, key, fallback)
    }

    private nonisolated static func detached<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: body)
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    func apply(_ id: UUID, resolutions: [String: String]) async throws -> CADTwoCopyMergeResult {
        try requireCurrent(writable: true)
        guard let plan = Self.plans[id], plan.owner === document, plan.expires > Date() else {
            throw fail("expired", "cad.merge.expired", "Compare the copies again before merging.")
        }
        let features = try CADTwoCopyMergeCore.mergedFeatures(
            base: plan.baseline, current: plan.current, incoming: plan.incoming,
            rows: plan.review.rows, resolutions: resolutions)
        try validateLive(plan)
        let target = document.url
        // Re-read both current packages and their common checkpoints. A plan
        // cannot bless a changed file, a replaced source, a deleted checkpoint,
        // or a target whose CAS identity moved after the review.
        async let a = Self.read(target, baseVersionID: plan.review.baseVersionID)
        async let b = Self.read(plan.source, baseVersionID: plan.review.baseVersionID)
        let (current, incoming) = try await (a, b)
        try Task.checkCancellation()
        try requireCurrent(writable: true)
        try validateLive(plan)
        guard current.manifest.contentSHA256 == plan.current.manifest.contentSHA256,
              current.modelSHA256 == plan.current.modelSHA256,
              incoming.manifest.contentSHA256 == plan.incoming.manifest.contentSHA256,
              incoming.modelSHA256 == plan.incoming.modelSHA256,
              current.base.modelSHA256 == plan.baseline.modelSHA256,
              incoming.base.modelSHA256 == plan.baseline.modelSHA256,
              current.base.manifest.contentSHA256 == plan.baseline.manifest.contentSHA256,
              incoming.base.manifest.contentSHA256 == plan.baseline.manifest.contentSHA256 else {
            throw fail("stale", "cad.merge.stale", "A copy changed. Compare again before merging.")
        }
        // A cancel/second comparison may have won while file verification
        // awaited. Check exact plan registration before consuming it.
        guard Self.plans[id] === plan else {
            throw fail("expired", "cad.merge.expired", "Compare the copies again before merging.")
        }
        Self.plans.removeValue(forKey: id)
        let encodedBefore = try cadRecordEncoder().encode(document.session.document.features.nodes)
        if encodedBefore == (try cadRecordEncoder().encode(features)) {
            return result(applied: false)
        }
        let receipt = try document.store.withActiveOwnerWriteLease {
            document.session.performTwoCopyMerge(features)
        }
        guard let receipt else {
            throw fail("rebuild_failed", "cad.merge.rebuildFailed", "These feature changes cannot be rebuilt together. Nothing was merged.")
        }
        // Exact owned-command rollback includes the original Undo/Redo and
        // derived caches. It never blindly undoes an intervening user edit.
        let saved = await document.save()
        if !saved.succeeded {
            let rollback = document.session.rollbackOwnedCommand(token: receipt.token)
            if rollback == .alreadyCommitted { return result(applied: true) }
            throw CADDocumentError(code: "merge_save_failed", message: saved.error
                ?? FloeCADStrings.text("cad.merge.saveFailed", "The merge could not be saved."),
                details: ["rollback": String(describing: rollback)])
        }
        return result(applied: true)
    }

    private func result(applied: Bool) -> CADTwoCopyMergeResult {
        CADTwoCopyMergeResult(applied: applied, revision: document.revision,
                              contentSHA256: document.contentSHA256, modelSHA256: document.modelSHA256)
    }

    private func validateLive(_ plan: Plan) throws {
        guard !document.hasUnsavedChanges,
              document.liveChangeCount == plan.changeCount,
              document.revision == plan.review.currentRevision,
              document.contentSHA256 == plan.review.currentContentSHA256 else {
            throw fail("stale", "cad.merge.stale", "A copy changed. Compare again before merging.")
        }
    }

    private func requireCurrent(writable: Bool = false) throws {
        // The native owner lease is authoritative even for a previously
        // created plan. A plan never re-opens a document closed/deleted by its
        // real owner. Read-only comparison uses the same live owner check.
        try document.store.requireActiveOwnerWriteLease()
        if writable, let block = document.session.writeBlock {
            throw CADDocumentError(code: block.code, message: block.message)
        }
        if writable, document.isReadOnly {
            throw fail("read_only", "cad.merge.readOnly", "This design is read-only.")
        }
    }

    private nonisolated static func read(_ url: URL, baseVersionID: UUID) async throws -> CADTwoCopyMergeSnapshot {
        let task = Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try Task.checkCancellation()
            CADPackageGate.acquire(url)
            defer { CADPackageGate.release(url) }
            let store = FileCADDocumentStore(packageURL: url)
            let verified = try store.verifiedPackage(at: url)
            let base: CADNamedVersionPackage
            do { base = try CADNamedVersionStore(packageURL: url).load(baseVersionID) }
            catch {
                throw CADTwoCopyMergeCore.failure("base_unreadable", "cad.merge.baseUnreadable", "The shared design version could not be read.")
            }
            guard verified.manifest.schemaVersion <= Project.currentFormatVersion,
                  !verified.formatAssessment.isOpaqueReadOnly,
                  !base.state.isOpaqueForWrite,
                  !base.modelSHA256.hasPrefix("content:"),
                  base.manifest.schemaVersion <= Project.currentFormatVersion,
                  let model = verified.modelSHA256 else {
                throw CADTwoCopyMergeCore.failure("unsupported", "cad.merge.unsupported", "These changes cannot be merged yet.")
            }
            try Task.checkCancellation()
            let thinBase = CADTwoCopyMergeBase(manifest: base.manifest, document: base.document,
                modelSHA256: base.modelSHA256,
                resourceSHA256: CADTwoCopyMergeCore.resources(base.document, blobs: base.blobs), name: base.record.name)
            return CADTwoCopyMergeSnapshot(manifest: verified.manifest, record: verified.document,
                modelSHA256: model, resourceSHA256: CADTwoCopyMergeCore.resources(verified.document, blobs: verified.blobs), base: thinBase)
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private func fail(_ code: String, _ key: String, _ fallback: String) -> CADDocumentError {
        CADTwoCopyMergeCore.failure(code, key, fallback)
    }
}

public extension FloeCADDocument {
    /// Inspect the immutable checkpoint without opening a second editing session.
    static func copyBaseVersion(at url: URL, id: UUID) async throws -> CADNamedVersionSummary {
        try await CADTwoCopyMergeService.readCheckpoint(at: url, id: id)
    }

    func compareCopy(at source: URL, baseVersionID: UUID) async throws -> CADTwoCopyMergeReview {
        try await CADTwoCopyMergeService(document: self).compare(source: source, baseVersionID: baseVersionID)
    }
    func mergeCopy(planID: UUID, resolutions: [String: String] = [:]) async throws -> CADTwoCopyMergeResult {
        try await CADTwoCopyMergeService(document: self).apply(planID, resolutions: resolutions)
    }
    func cancelCopyMerge(planID: UUID) { CADTwoCopyMergeService(document: self).cancel(planID) }

    /// Whether this open document's committed package already meets the
    /// named-version storage floor, so a verified sibling checkpoint can be
    /// installed directly without migrating the package floor first.
    var supportsDirectCopyBaseInstall: Bool {
        !isClosed && project.formatVersion >= CADDocumentFormat.namedVersionFormatVersion
    }

    /// Newest usable named checkpoint matching this document's saved content.
    func matchingCopyBaseVersion() async throws -> CADNamedVersionSummary? {
        try await CADTwoCopyMergeService(document: self).matchingBaseVersion()
    }

    /// Reuses or creates a named checkpoint of this document's saved state.
    @discardableResult
    func ensureCopyBaseVersion(named name: String) async throws -> CADNamedVersionSummary {
        try await CADTwoCopyMergeService(document: self).ensureBaselineCheckpoint(named: name)
    }

    /// Verified summary of one named checkpoint in this document.
    func copyBaseVersion(_ id: UUID) async throws -> CADNamedVersionSummary {
        try await CADTwoCopyMergeService(document: self).baselineSummary(id)
    }

    /// Proves both packages carry the exact same canonical checkpoint.
    @discardableResult
    func verifySharedCopyBase(_ baseVersionID: UUID, with other: URL) async throws -> CADNamedVersionSummary {
        try await CADTwoCopyMergeService(document: self).verifySharedBaseline(baseVersionID, with: other)
    }

    /// Copies a missing verified common checkpoint from a sibling package
    /// without overwriting any existing checkpoint or document bytes.
    @discardableResult
    func installCopyBaseVersion(from source: URL, baseVersionID: UUID) async throws -> CADNamedVersionSummary {
        try await CADTwoCopyMergeService(document: self).installCommonBaseline(from: source, baseVersionID: baseVersionID)
    }

    /// sourceURL is resolved by the App host, never parsed from model payload.
    func handleCopyMergeAction(_ action: String, args: [String: Any], sourceURL: URL?) async throws -> String {
        let service = CADTwoCopyMergeService(document: self)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        switch action {
        case "merge_compare":
            guard let sourceURL, let raw = args["base_version_id"] as? String, let base = UUID(uuidString: raw) else {
                throw CADTwoCopyMergeCore.failure("arguments", "cad.merge.chooseBase", "Choose the shared starting version and the other copy.")
            }
            data = try encoder.encode(try await service.compare(source: sourceURL, baseVersionID: base))
        case "merge_apply", "merge_cancel":
            guard let raw = args["plan_id"] as? String, let id = UUID(uuidString: raw) else {
                throw CADTwoCopyMergeCore.failure("expired", "cad.merge.expired", "Compare the copies again before merging.")
            }
            if action == "merge_cancel" { service.cancel(id); return "{\"ok\":true,\"cancelled\":true}" }
            let resolutions: [String: String]
            if let raw = args["resolutions"] {
                guard let parsed = raw as? [String: String] else {
                    throw CADTwoCopyMergeCore.failure("conflicts", "cad.merge.resolveConflicts", "Choose a copy for each conflict.")
                }
                resolutions = parsed
            } else { resolutions = [:] }
            data = try encoder.encode(try await service.apply(id, resolutions: resolutions))
        default:
            throw CADTwoCopyMergeCore.failure("arguments", "cad.merge.expired", "Compare the copies again before merging.")
        }
        return String(decoding: data, as: UTF8.self)
    }
}
