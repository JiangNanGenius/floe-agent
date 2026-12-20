import Foundation
import FloeCore
import FloeMacBridgeProtocol

/// Mainline-owned Beta switch. Unset defaults to `false`; turning it off
/// fences proactive delegation immediately and queues durable revocations to
/// the designated Mac. Turning it back on never resurrects revoked rules.
public enum MacBridgeProactivePreference {
    public static let defaultsKey = "floe.proactiveAssistant.enabled"

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }
}

public enum ProjectFollowUpError: Error, LocalizedError, Sendable, Equatable {
    case proactiveDisabled
    case projectConfirmationRequired
    case invalidInput(String)

    public var errorDescription: String? {
        switch self {
        case .proactiveDisabled:
            return FloeL10n.isChinese
                ? "主动助理 Beta 已关闭。请先在设置中开启，再为该项目单独确认。"
                : "Proactive Assistant Beta is off. Turn it on in Settings, then confirm this project separately."
        case .projectConfirmationRequired:
            return FloeL10n.isChinese
                ? "主动跟进需要单独确认该项目。普通接续任务不受影响。"
                : "Proactive follow-up requires separate confirmation for this project. Manual continuation is unaffected."
        case .invalidInput(let detail):
            return detail
        }
    }
}

public struct ProjectFollowUpAuthorization: Codable, Sendable, Equatable, Identifiable {
    public var projectID: String
    public var projectName: String
    public var workspaceID: String
    public var ruleID: String
    public var ruleVersion: Int64
    public var watchPath: String
    public var intervalSeconds: Int64
    public var expiresAt: Date
    public var ownerLabel: String
    public var isPaused: Bool
    public var isRevoked: Bool
    /// True until the designated Mac acknowledges the revocation RPC.
    public var pendingRevocation: Bool
    /// True while a locally reserved rule ID has not yet been confirmed saved
    /// on the Mac. Persisted BEFORE the first remote save so a lost reply can
    /// never orphan an untracked active rule.
    public var pendingRegistration: Bool
    /// Pinned Mac identity digest this grant belongs to; revocations are only
    /// ever sent to this exact identity.
    public var pairingDigest: String
    public var confirmedAt: Date
    public var updatedAt: Date

    public var id: String { ruleID }

    public init(projectID: String, projectName: String, workspaceID: String,
                ruleID: String, ruleVersion: Int64, watchPath: String,
                intervalSeconds: Int64, expiresAt: Date, ownerLabel: String,
                isPaused: Bool, isRevoked: Bool, pendingRevocation: Bool,
                pendingRegistration: Bool = false, pairingDigest: String = "",
                confirmedAt: Date, updatedAt: Date) {
        self.projectID = projectID; self.projectName = projectName
        self.workspaceID = workspaceID; self.ruleID = ruleID; self.ruleVersion = ruleVersion
        self.watchPath = watchPath; self.intervalSeconds = intervalSeconds
        self.expiresAt = expiresAt; self.ownerLabel = ownerLabel
        self.isPaused = isPaused; self.isRevoked = isRevoked
        self.pendingRevocation = pendingRevocation
        self.pendingRegistration = pendingRegistration; self.pairingDigest = pairingDigest
        self.confirmedAt = confirmedAt; self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case projectID, projectName, workspaceID, ruleID, ruleVersion, watchPath
        case intervalSeconds, expiresAt, ownerLabel, isPaused, isRevoked
        case pendingRevocation, pendingRegistration, pairingDigest, confirmedAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projectID = try container.decode(String.self, forKey: .projectID)
        projectName = try container.decode(String.self, forKey: .projectName)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        ruleID = try container.decode(String.self, forKey: .ruleID)
        ruleVersion = try container.decode(Int64.self, forKey: .ruleVersion)
        watchPath = try container.decode(String.self, forKey: .watchPath)
        intervalSeconds = try container.decode(Int64.self, forKey: .intervalSeconds)
        expiresAt = try container.decode(Date.self, forKey: .expiresAt)
        ownerLabel = try container.decode(String.self, forKey: .ownerLabel)
        isPaused = try container.decode(Bool.self, forKey: .isPaused)
        isRevoked = try container.decode(Bool.self, forKey: .isRevoked)
        pendingRevocation = try container.decode(Bool.self, forKey: .pendingRevocation)
        pendingRegistration = try container.decodeIfPresent(Bool.self, forKey: .pendingRegistration) ?? false
        pairingDigest = try container.decodeIfPresent(String.self, forKey: .pairingDigest) ?? ""
        confirmedAt = try container.decode(Date.self, forKey: .confirmedAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }
}

/// Persisted before the first `followup.submit` so a lost reply after Mac
/// commit retries with the exact same stable task ID and payload digest.
public struct ContinuationSubmissionRecord: Codable, Sendable, Equatable, Identifiable {
    public var taskID: String
    public var projectID: String
    public var projectName: String
    public var workspaceID: String
    public var sourcePath: String
    public var sourceSHA256: String
    public var title: String
    public var requireConfirmation: Bool
    public var createdAt: Date

    public var id: String { taskID }

    public init(taskID: String, projectID: String, projectName: String,
                workspaceID: String, sourcePath: String, sourceSHA256: String,
                title: String, requireConfirmation: Bool, createdAt: Date) {
        self.taskID = taskID; self.projectID = projectID; self.projectName = projectName
        self.workspaceID = workspaceID; self.sourcePath = sourcePath
        self.sourceSHA256 = sourceSHA256; self.title = title
        self.requireConfirmation = requireConfirmation; self.createdAt = createdAt
    }
}

public struct FollowUpTaskLists: Sendable, Equatable {
    public let continuation: [BridgeProjectFollowUp.QuoteDraftTask]
    public let proactive: [BridgeProjectFollowUp.QuoteDraftTask]

    public init(continuation: [BridgeProjectFollowUp.QuoteDraftTask],
                proactive: [BridgeProjectFollowUp.QuoteDraftTask]) {
        self.continuation = continuation; self.proactive = proactive
    }
}

public actor MacBridgeProjectFollowUpCoordinator {
    public static let shared = MacBridgeProjectFollowUpCoordinator()
    /// Non-empty sentinel returned when local outbox persistence fails, so a
    /// disk error is never mistaken for a confirmed revocation.
    public static let localPersistenceFailureSentinel = "local-persistence-failed"

    public enum ToggleResult: Sendable, Equatable {
        case enabled
        case revocationSettled
        case revocationPending([String])
        case persistenceFailed(String)
    }

    /// `UserDefaults` is thread-safe per Foundation but lacks a Sendable
    /// annotation on macOS. Keep it behind a narrow box so this actor builds
    /// with strict concurrency on both iOS and macOS.
    private final class DefaultsBox: @unchecked Sendable {
        let defaults: UserDefaults
        init(_ defaults: UserDefaults) { self.defaults = defaults }
    }

    private let transport: any MacBridgeProjectFollowUpTransport
    private let readProactiveEnabled: @Sendable () -> Bool
    private let writeProactiveEnabled: @Sendable (Bool) -> Void
    private let storageRoot: URL?
    private var isFlushingRevocations = false

    public init(
        transport: any MacBridgeProjectFollowUpTransport = MacBridgeClient.shared,
        defaults: UserDefaults = .standard,
        storageRoot: URL? = nil
    ) {
        let box = DefaultsBox(defaults)
        self.transport = transport
        self.storageRoot = storageRoot
        self.readProactiveEnabled = { MacBridgeProactivePreference.isEnabled(in: box.defaults) }
        self.writeProactiveEnabled = { box.defaults.set($0, forKey: MacBridgeProactivePreference.defaultsKey) }
    }

    /// Closure-based initializer for isolated hosts and deterministic tests.
    public init(
        transport: any MacBridgeProjectFollowUpTransport,
        storageRoot: URL? = nil,
        isProactiveEnabled: @escaping @Sendable () -> Bool,
        setProactiveEnabled: @escaping @Sendable (Bool) -> Void
    ) {
        self.transport = transport
        self.storageRoot = storageRoot
        self.readProactiveEnabled = isProactiveEnabled
        self.writeProactiveEnabled = setProactiveEnabled
    }

    public func isProactiveEnabled() -> Bool {
        readProactiveEnabled()
    }

    /// Mainline entry for the Beta switch. Disabling persists the revocation
    /// outbox before any network attempt and returns rule IDs still awaiting
    /// Mac acknowledgement (shown as pending in the UI). A local persistence
    /// failure returns `localPersistenceFailureSentinel`. Re-enabling only
    /// flushes pending shutdowns; it never auto-resumes proactive rules.
    @discardableResult
    public func setProactiveEnabled(_ enabled: Bool) async -> [String] {
        switch await setProactiveEnabledDetailed(enabled) {
        case .enabled, .revocationSettled: return []
        case .revocationPending(let ids): return ids
        case .persistenceFailed: return [Self.localPersistenceFailureSentinel]
        }
    }

    @discardableResult
    public func setProactiveEnabledDetailed(_ enabled: Bool) async -> ToggleResult {
        writeProactiveEnabled(enabled)
        guard !enabled else {
            let remaining = await flushPendingRevocations()
            if remaining.contains(Self.localPersistenceFailureSentinel) {
                return .persistenceFailed(FloeL10n.isChinese
                    ? "无法写入本地撤权队列，请检查磁盘空间后重试。"
                    : "Could not save the local revocation queue. Check disk space and try again.")
            }
            return remaining.isEmpty ? .enabled : .revocationPending(remaining)
        }
        do {
            // Resolve the pairing scope once; the read-modify-write below has
            // no suspension point, so concurrent grants cannot be lost.
            let root = try await identityRoot()
            var records = try loadAuthorizations(at: root)
            let now = Date()
            for index in records.indices where !records[index].isRevoked || records[index].pendingRevocation {
                records[index].isRevoked = true
                records[index].isPaused = true
                records[index].pendingRevocation = true
                records[index].updatedAt = now
            }
            try saveAuthorizations(records, at: root)
        } catch {
            // A user who never paired a Mac has no remote grants to revoke;
            // local switch changes still succeed. A paired device whose
            // outbox cannot be proven/persisted fails closed for retry.
            if !(await transport.hasPairing()) { return .revocationSettled }
            return .persistenceFailed(error.localizedDescription)
        }
        let remaining = await flushPendingRevocations()
        if remaining.contains(Self.localPersistenceFailureSentinel) {
            return .persistenceFailed(FloeL10n.isChinese
                ? "Mac 已确认撤权，但本地状态保存失败，请重试。"
                : "The Mac acknowledged revocation, but saving local state failed. Try again.")
        }
        return remaining.isEmpty ? .revocationSettled : .revocationPending(remaining)
    }

    /// A missing local ledger must not be treated as an empty one when
    /// switching the designated computer or durably disabling follow-ups.
    public func requiredProjectAuthorizations() async throws -> [ProjectFollowUpAuthorization] {
        let root = try await identityRoot()
        return try loadAuthorizations(at: root)
    }

    public func authorizations() async throws -> [ProjectFollowUpAuthorization] {
        guard let root = try? await identityRoot() else { return [] }
        return try loadAuthorizations(at: root)
            .sorted { $0.projectName.localizedStandardCompare($1.projectName) == .orderedAscending }
    }

    public func pendingRevocations() async throws -> [ProjectFollowUpAuthorization] {
        guard let root = try? await identityRoot() else { return [] }
        return try loadAuthorizations(at: root).filter(\.pendingRevocation)
    }

    /// Independent per-project opt-in. Requires both the global Beta switch
    /// and an explicit project confirmation. Every grant mints a fresh rule ID.
    @discardableResult
    public func authorizeProject(
        projectID: String,
        projectName: String,
        workspaceRoot: URL,
        watchPath: String,
        intervalSeconds: Int64,
        expiresAt: Date,
        ownerLabel: String,
        confirmed: Bool,
        now: Date = Date()
    ) async throws -> ProjectFollowUpAuthorization {
        guard confirmed else { throw ProjectFollowUpError.projectConfirmationRequired }
        guard isProactiveEnabled() else { throw ProjectFollowUpError.proactiveDisabled }
        guard BridgeProjectFollowUp.validProjectID(projectID),
              BridgeProjectFollowUp.isSafeWatchPath(watchPath),
              BridgeProjectFollowUp.validInterval(intervalSeconds),
              BridgeProjectFollowUp.validExpiry(expiresAt, now: now) else {
            throw ProjectFollowUpError.invalidInput(FloeL10n.isChinese
                ? "请检查跟进目录、频率（60 秒至 7 天）和有效期（90 天内）。"
                : "Check the folder, interval (60 seconds to 7 days) and expiry (within 90 days).")
        }
        guard await transport.hasPairing(), try await transport.supportsProjectFollowUp() else {
            throw BridgeFailure.unsupportedProjectFollowUp
        }
        let workspaceID = await transport.workspaceID(for: workspaceRoot)
        let root = try await identityRoot()
        let digest = try await transport.pairingIdentityDigest()
        let records = try loadAuthorizations(at: root)
        let prior = records.first { $0.projectID == projectID && $0.workspaceID == workspaceID && !$0.isRevoked }
        if let prior {
            guard !prior.pendingRevocation else {
                throw ProjectFollowUpError.invalidInput(FloeL10n.isChinese
                    ? "该项目的旧规则仍在等待撤回确认，请稍后重试。"
                    : "The previous rule for this project is still awaiting revocation. Try again shortly.")
            }
            let sameSchedule = prior.watchPath == watchPath && prior.intervalSeconds == intervalSeconds
            guard sameSchedule else {
                throw ProjectFollowUpError.invalidInput(FloeL10n.isChinese
                    ? "该项目已有生效的主动跟进规则。请先撤回旧规则，再设置新的目录或频率。"
                    : "This project already has an active rule. Revoke it before changing the folder or schedule.")
            }
        }
        let ruleID = prior?.ruleID ?? UUID().uuidString
        let nextVersion = (prior?.ruleVersion ?? 0) + 1
        // Persist the reserved rule ID BEFORE any remote mutation. If the Mac
        // saves the rule but the reply is lost, we still know the exact ID to
        // reconcile or revoke.
        var intent = ProjectFollowUpAuthorization(
            projectID: projectID, projectName: projectName, workspaceID: workspaceID,
            ruleID: ruleID, ruleVersion: nextVersion, watchPath: watchPath,
            intervalSeconds: intervalSeconds, expiresAt: expiresAt, ownerLabel: ownerLabel,
            isPaused: false, isRevoked: false, pendingRevocation: false,
            pendingRegistration: true, pairingDigest: digest, confirmedAt: now, updatedAt: now)
        var updatedRecords = records.filter { $0.ruleID != ruleID }
        updatedRecords.append(intent)
        try saveAuthorizations(updatedRecords, at: root)

        let payload = BridgeProjectFollowUp.ruleSaveRequest(
            ruleID: ruleID, version: nextVersion, projectID: projectID, workspaceID: workspaceID,
            ownerLabel: ownerLabel, watchPath: watchPath, intervalSeconds: intervalSeconds,
            expiresAt: expiresAt, isPaused: false)
        let saved: BridgeProjectFollowUp.FollowUpRule
        do {
            saved = try await transport.saveFollowUpRule(payload)
        } catch {
            // Queue revocation of the exact reserved ID so a rule created
            // before a lost reply is never left active without local tracking.
            var latest = (try? loadAuthorizations(at: root)) ?? updatedRecords
            if let index = latest.firstIndex(where: { $0.ruleID == ruleID }) {
                latest[index].pendingRegistration = false
                latest[index].isRevoked = true
                latest[index].isPaused = true
                latest[index].pendingRevocation = true
                latest[index].updatedAt = Date()
                try? saveAuthorizations(latest, at: root)
            }
            _ = await flushPendingRevocations()
            throw error
        }
        // If the master switch was turned off while the save was in flight,
        // immediately revoke this exact rule instead of leaving it active.
        let switchedOff = !isProactiveEnabled()
        if switchedOff {
            _ = try? await transport.revokeFollowUpRule(ruleID: saved.id, version: saved.version)
            intent.ruleVersion = saved.version + 1
        } else {
            intent.ruleVersion = saved.version
        }
        var latest = try loadAuthorizations(at: root)
        let revokedDuringSave = latest.first(where: { $0.ruleID == ruleID })?.isRevoked == true
        intent.pendingRegistration = false
        intent.isPaused = switchedOff || revokedDuringSave || saved.isPaused
        intent.isRevoked = switchedOff || revokedDuringSave || saved.isRevoked
        intent.pendingRevocation = intent.isRevoked
        intent.updatedAt = Date()
        latest.removeAll { $0.ruleID == ruleID }
        latest.append(intent)
        try saveAuthorizations(latest, at: root)
        return intent
    }

    @discardableResult
    public func setRulePaused(_ authorization: ProjectFollowUpAuthorization, paused: Bool) async throws -> ProjectFollowUpAuthorization {
        if !paused {
            guard isProactiveEnabled() else { throw ProjectFollowUpError.proactiveDisabled }
            guard !authorization.isRevoked, !authorization.pendingRevocation else {
                throw ProjectFollowUpError.invalidInput(FloeL10n.isChinese
                    ? "该项目的主动跟进已撤回，请重新确认授权。"
                    : "Proactive follow-up for this project was revoked. Confirm it again to start a new rule.")
            }
        }
        let saved = try await transport.pauseFollowUpRule(
            ruleID: authorization.ruleID, version: authorization.ruleVersion + 1, paused: paused)
        let root = try await identityRoot()
        var records = try loadAuthorizations(at: root)
        var updated = authorization
        updated.ruleVersion = saved.version
        updated.isPaused = saved.isPaused
        updated.updatedAt = Date()
        if let index = records.firstIndex(where: {
            $0.ruleID == authorization.ruleID && $0.projectID == authorization.projectID
                && $0.workspaceID == authorization.workspaceID
        }) {
            records[index] = updated
            try saveAuthorizations(records, at: root)
        }
        return updated
    }

    /// Revokes one project's proactive rule while keeping manual continuation
    /// tasks intact. Returns remaining pending rule IDs or the persistence
    /// failure sentinel.
    @discardableResult
    public func revokeProjectRule(_ authorization: ProjectFollowUpAuthorization) async -> [String] {
        do {
            let root = try await identityRoot()
            var records = try loadAuthorizations(at: root)
            if let index = records.firstIndex(where: {
                $0.ruleID == authorization.ruleID && $0.projectID == authorization.projectID
                    && $0.workspaceID == authorization.workspaceID
            }) {
                records[index].isRevoked = true
                records[index].isPaused = true
                records[index].pendingRevocation = true
                records[index].updatedAt = Date()
                try saveAuthorizations(records, at: root)
            }
        } catch {
            return [Self.localPersistenceFailureSentinel]
        }
        return await flushPendingRevocations()
    }

    /// Retries durable revocations with the designated Mac. Only exact rules
    /// proven to match the locally authorized project + workspace are revoked.
    /// Re-reads the ledger after network awaits so grants added concurrently
    /// are never overwritten by a stale snapshot. Returns remaining pending
    /// rule IDs plus `localPersistenceFailureSentinel` on any disk failure.
    @discardableResult
    public func flushPendingRevocations() async -> [String] {
        // Coalesce reentrant/concurrent flushes so a transport callback cannot
        // recursively issue duplicate revocations for the same outbox.
        guard !isFlushingRevocations else {
            return (try? await pendingRevocations().map(\.ruleID)) ?? [Self.localPersistenceFailureSentinel]
        }
        isFlushingRevocations = true
        defer { isFlushingRevocations = false }
        guard await transport.hasPairing() else {
            // Unpaired: nothing can be sent anywhere. Historical grants stay
            // on disk under their original Mac digest and only flush if that
            // exact Mac identity is paired again.
            return []
        }
        let root: URL
        let records: [ProjectFollowUpAuthorization]
        do {
            root = try await identityRoot()
            records = try loadAuthorizations(at: root)
        } catch {
            return [Self.localPersistenceFailureSentinel]
        }
        let pending = records.filter(\.pendingRevocation)
        guard !pending.isEmpty else { return [] }
        guard (try? await transport.supportsProjectFollowUp()) == true else {
            return pending.map(\.ruleID)
        }
        let activeDigest = try? await transport.pairingIdentityDigest()
        var settledRuleIDs = Set<String>()
        for item in pending {
            // Never send a revocation queued for one Mac identity to another.
            if !item.pairingDigest.isEmpty, item.pairingDigest != activeDigest { continue }
            guard let remoteRules = try? await transport.listFollowUpRules(workspaceID: item.workspaceID) else { continue }
            if let remote = remoteRules.first(where: { $0.id == item.ruleID }) {
                // Refuse to revoke a rule whose remote project/workspace no
                // longer matches the local grant, even on the same pairing.
                guard remote.projectID == item.projectID, remote.workspaceID == item.workspaceID else { continue }
                if remote.isRevoked {
                    settledRuleIDs.insert(item.ruleID)
                } else if (try? await transport.revokeFollowUpRule(ruleID: remote.id, version: max(remote.version, item.ruleVersion))) == true {
                    settledRuleIDs.insert(item.ruleID)
                }
            } else if (try? await transport.revokeFollowUpRule(ruleID: item.ruleID, version: item.ruleVersion)) == true {
                // Idempotent acknowledgement for an exact rule already absent
                // from this workspace on the paired Mac.
                settledRuleIDs.insert(item.ruleID)
            }
        }
        do {
            var latest = try loadAuthorizations(at: root)
            for index in latest.indices where latest[index].pendingRevocation && latest[index].isRevoked {
                guard settledRuleIDs.contains(latest[index].ruleID) else { continue }
                latest[index].pendingRevocation = false
                latest[index].updatedAt = Date()
            }
            try saveAuthorizations(latest, at: root)
            return latest.filter(\.pendingRevocation).map(\.ruleID)
        } catch {
            return pending.map(\.ruleID) + [Self.localPersistenceFailureSentinel]
        }
    }

    // MARK: - Ordinary continuation (independent of the proactive Beta switch)

    @discardableResult
    public func prepareContinuation(
        projectID: String,
        projectName: String,
        workspaceRoot: URL,
        sourcePath: String,
        notes: Data,
        title: String,
        requireConfirmation: Bool = false,
        now: Date = Date()
    ) async throws -> ContinuationSubmissionRecord {
        guard BridgeProjectFollowUp.validProjectID(projectID),
              BridgeProjectFollowUp.isMarkdownPath(sourcePath),
              !notes.isEmpty, notes.count <= BridgeProjectFollowUp.maximumNotesBytes,
              String(data: notes, encoding: .utf8) != nil else {
            throw ProjectFollowUpError.invalidInput(FloeL10n.isChinese
                ? "请选择工作区内不超过 256 KB 的 Markdown 纪要文件。"
                : "Choose a Markdown note inside the workspace (up to 256 KB).")
        }
        let fallback = URL(fileURLWithPath: sourcePath).deletingPathExtension().lastPathComponent
        guard let cleanTitle = BridgeProjectFollowUp.sanitizedTitle(title, fallback: fallback) else {
            throw ProjectFollowUpError.invalidInput(FloeL10n.isChinese ? "标题无效。" : "Invalid title.")
        }
        let workspaceID = await transport.workspaceID(for: workspaceRoot)
        let record = ContinuationSubmissionRecord(
            taskID: UUID().uuidString, projectID: projectID, projectName: projectName,
            workspaceID: workspaceID, sourcePath: sourcePath,
            sourceSHA256: BridgeWire.digest(notes), title: cleanTitle,
            requireConfirmation: requireConfirmation, createdAt: now)
        let root = try await identityRoot()
        let directory = root.appendingPathComponent("Continuations", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let snapshot = directory.appendingPathComponent(record.taskID + ".md")
        try notes.write(to: snapshot, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshot.path)
        var records = try loadContinuations(at: root)
        records.append(record)
        try saveContinuations(records, at: root)
        return record
    }

    /// Sends a prepared continuation with its stable task ID. Safe to call
    /// again after a disconnect or ambiguous reply; the Mac deduplicates by ID.
    public func sendContinuation(_ record: ContinuationSubmissionRecord) async throws -> BridgeProjectFollowUp.QuoteDraftTask {
        guard await transport.hasPairing(), try await transport.supportsProjectFollowUp() else {
            throw BridgeFailure.unsupportedProjectFollowUp
        }
        let root = try await identityRoot()
        let snapshot = root.appendingPathComponent("Continuations/\(record.taskID).md")
        let notes = try Data(contentsOf: snapshot)
        guard BridgeWire.digest(notes) == record.sourceSHA256 else {
            throw ProjectFollowUpError.invalidInput(FloeL10n.isChinese
                ? "本地纪要副本已变化，请重新发起接续。"
                : "The local notes snapshot changed. Start a new continuation.")
        }
        let payload = try BridgeProjectFollowUp.submitRequest(
            taskID: record.taskID, projectID: record.projectID,
            workspaceID: record.workspaceID, sourcePath: record.sourcePath,
            notes: notes, title: record.title, requireConfirmation: record.requireConfirmation)
        return try await transport.submitFollowUpTask(payload)
    }

    @discardableResult
    public func submitContinuation(
        projectID: String,
        projectName: String,
        workspaceRoot: URL,
        sourcePath: String,
        notes: Data,
        title: String,
        requireConfirmation: Bool = false
    ) async throws -> BridgeProjectFollowUp.QuoteDraftTask {
        // Re-tapping submit with the exact same authorized content after a
        // failed or ambiguous attempt reuses the original stable task ID.
        let workspaceID = await transport.workspaceID(for: workspaceRoot)
        let sourceSHA256 = BridgeWire.digest(notes)
        let fallback = URL(fileURLWithPath: sourcePath).deletingPathExtension().lastPathComponent
        let cleanTitle = BridgeProjectFollowUp.sanitizedTitle(title, fallback: fallback) ?? title
        let existing = try? await continuationRecords(projectID: projectID)
        let reusable = existing?.first {
            $0.workspaceID == workspaceID && $0.sourcePath == sourcePath
                && $0.sourceSHA256 == sourceSHA256 && $0.title == cleanTitle
                && $0.requireConfirmation == requireConfirmation
        }
        let record: ContinuationSubmissionRecord
        if let reusable {
            record = reusable
        } else {
            record = try await prepareContinuation(
                projectID: projectID, projectName: projectName, workspaceRoot: workspaceRoot,
                sourcePath: sourcePath, notes: notes, title: title, requireConfirmation: requireConfirmation)
        }
        return try await sendContinuation(record)
    }

    public func continuationRecords(projectID: String? = nil) async throws -> [ContinuationSubmissionRecord] {
        guard let root = try? await identityRoot() else { return [] }
        return try loadContinuations(at: root)
            .filter { projectID == nil || $0.projectID == projectID }
            .sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: - Confirmation, query, cancellation and receipts

    /// Confirms a task by stable ID. When the Beta switch is off, proactive
    /// tasks are refused; if provenance cannot be verified (offline, missing
    /// record or lookup failure), confirmation fails closed rather than
    /// confirming an unknown task.
    public func confirmTask(taskID: String) async throws -> BridgeProjectFollowUp.QuoteDraftTask {
        guard UUID(uuidString: taskID) != nil else { throw BridgeFailure.unsafePath }
        if !isProactiveEnabled() {
            let localContinuations = (try? await continuationRecords()) ?? []
            if !localContinuations.contains(where: { $0.taskID == taskID }) {
                let remote = try await transport.queryFollowUpTasks(
                    workspaceID: nil, projectID: nil, taskID: taskID, proactiveOnly: false)
                guard let task = remote.first else {
                    throw ProjectFollowUpError.invalidInput(FloeL10n.isChinese
                        ? "无法核实该任务的来源，未进行确认。"
                        : "Could not verify where this task came from. Nothing was confirmed.")
                }
                guard !task.source.isProactive else { throw ProjectFollowUpError.proactiveDisabled }
            }
        }
        return try await transport.confirmFollowUpTask(taskID: taskID)
    }

    public func cancelTask(taskID: String) async throws -> BridgeProjectFollowUp.QuoteDraftTask {
        try await transport.cancelFollowUpTask(taskID: taskID)
    }

    public func receipt(taskID: String) async throws -> (BridgeProjectFollowUp.QuoteDraftReceipt, String) {
        try await transport.fetchFollowUpReceipt(taskID: taskID)
    }

    /// Fetches tasks from the designated Mac and keeps ordinary continuation
    /// separate from proactive follow-up.
    public func refreshTasks(projectID: String? = nil, workspaceID: String? = nil) async throws -> FollowUpTaskLists {
        _ = await flushPendingRevocations()
        let tasks = try await transport.queryFollowUpTasks(
            workspaceID: workspaceID, projectID: projectID, taskID: nil, proactiveOnly: false)
        return FollowUpTaskLists(
            continuation: tasks.filter { !$0.source.isProactive },
            proactive: tasks.filter(\.source.isProactive))
    }

    // MARK: - Pairing-scoped durable storage

    private func scopeRoot() throws -> URL {
        storageRoot ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FloeMacBridgeClient/ProjectFollowUp", isDirectory: true)
    }

    private func identityRoot() async throws -> URL {
        let digest = try await transport.pairingIdentityDigest()
        guard BridgeWire.validID(digest) else { throw BridgeFailure.authentication }
        let root = try scopeRoot().appendingPathComponent(digest, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return root
    }

    private func loadAuthorizations(at root: URL) throws -> [ProjectFollowUpAuthorization] {
        let url = root.appendingPathComponent("authorizations.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try BridgeWire.decode([ProjectFollowUpAuthorization].self, from: Data(contentsOf: url))
    }

    private func saveAuthorizations(_ records: [ProjectFollowUpAuthorization], at root: URL) throws {
        let url = root.appendingPathComponent("authorizations.json")
        try BridgeWire.encode(records).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func loadContinuations(at root: URL) throws -> [ContinuationSubmissionRecord] {
        let url = root.appendingPathComponent("continuations.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try BridgeWire.decode([ContinuationSubmissionRecord].self, from: Data(contentsOf: url))
    }

    private func saveContinuations(_ records: [ContinuationSubmissionRecord], at root: URL) throws {
        let url = root.appendingPathComponent("continuations.json")
        try BridgeWire.encode(records).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
