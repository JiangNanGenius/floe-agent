// SPDX-License-Identifier: MPL-2.0

import Combine
import CryptoKit
import FloeDeviceLink
import Foundation

public struct DeviceHistoryIdentityStorage: Sendable {
    let load: @Sendable () throws -> Data?
    let save: @Sendable (Data) throws -> Void

    public init(load: @escaping @Sendable () throws -> Data?, save: @escaping @Sendable (Data) throws -> Void) {
        self.load = load
        self.save = save
    }
}

/// Both endpoints are supplied together by a store that commits each page
/// and its checkpoint in the same transaction.
public struct DeviceHistoryPageDestination: Sendable {
    let cursor: @MainActor @Sendable (String, UUID) async throws -> String?
    let commit: @MainActor @Sendable (String, UUID, Data, String?) async throws -> Int

    public init(cursor: @escaping @MainActor @Sendable (String, UUID) async throws -> String?,
                commit: @escaping @MainActor @Sendable (String, UUID, Data, String?) async throws -> Int) {
        self.cursor = cursor
        self.commit = commit
    }
}

public struct DeviceHistoryPeer: Codable, Identifiable, Sendable, Equatable {
    public var id: String { address.endpointID }
    public var name: String
    let address: FloeDeviceLinkAddress
    public var sharedConversations: Set<UUID>
    var workspaceScopes: [UUID: String]? = nil
    /// Per-conversation workspace convergence consent. Absent or `1` keeps
    /// the original copy-only semantics; `2` was explicitly (re)granted
    /// after delete/rename propagation existed and opts into convergence.
    var workspaceSyncVersions: [UUID: Int]? = nil
    var attachmentConsents: Set<UUID>? = nil
    /// Independent per-peer remote-control consent on the controlled Mac.
    /// Absent or `false` keeps remote control off, including after re-pairing.
    var taskGrants: [UUID: DeviceTaskGrant]?
    public internal(set) var directoryAccess: Bool?
    public internal(set) var forwardingAccess: Bool?
    var remoteControlTrusted: Bool? = nil
    // Rotating this grant isolates old drafts and stops old automatic rules.
    public internal(set) var projectDraftGrant: UUID? = nil

    public var trustsRemoteControl: Bool { remoteControlTrusted == true }

    public func sharesWorkspace(for conversationID: UUID) -> Bool {
        sharedConversations.contains(conversationID) && workspaceScopes?[conversationID] != nil
    }

    public func convergesWorkspace(for conversationID: UUID) -> Bool {
        sharesWorkspace(for: conversationID) && workspaceSyncVersions?[conversationID] == 2
    }

    public func sharesAttachments(for conversationID: UUID) -> Bool {
        sharesWorkspace(for: conversationID) && attachmentConsents?.contains(conversationID) == true
    }
}

public struct DeviceHistoryPairingTicket: Codable, Sendable, Identifiable {
    public var id: String { address.endpointID }
    public var fingerprint: String { address.endpointID }
    private let version: Int
    let address: FloeDeviceLinkAddress
    private static let prefix = "floe-device:"

    init(address: FloeDeviceLinkAddress) {
        version = 1
        self.address = address
    }

    public init(code: String) throws {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.utf8.count <= 8_192, code.hasPrefix(Self.prefix),
              let data = Data(base64Encoded: String(code.dropFirst(Self.prefix.count))) else {
            throw DeviceHistorySyncError.invalidResponse
        }
        self = try JSONDecoder().decode(Self.self, from: data)
        guard version == 1 else { throw DeviceHistorySyncError.unsupportedVersion }
        guard !id.isEmpty, id.utf8.count <= 128,
              (try? FloeDeviceLink.canonicalEndpointID(id)) == id,
              address.directAddresses.count <= 16,
              address.directAddresses.allSatisfy({ $0.utf8.count <= 256 }),
              (address.relayURL?.utf8.count ?? 0) <= 512 else {
            throw DeviceHistorySyncError.invalidResponse
        }
    }

    func code() throws -> String {
        let data = try JSONEncoder().encode(self)
        return Self.prefix + data.base64EncodedString()
    }
}

/// App settings and explicit user actions. Both platforms use the same
/// device pairing and per-conversation sharing rules.
@MainActor
public final class DeviceHistorySyncCenter: ObservableObject {
    private struct Settings: Codable {
        var enabled = false
        var usesPublicRelay = false
        var customRelayURL: URL?
        var peers: [DeviceHistoryPeer] = []
        var listeningPort: UInt16?
        var network: DeviceNetworkRoles?
    }

    public enum Status: Equatable {
        case idle, ready, unableToStart, transferFailed, conflict, incompatibleVersion
        case noLongerShared, tooLarge, workspaceBusy, workspaceUnavailable
        case interrupted(Int), cancelled(Int), received(Int)
    }

    public enum WorkspaceResult: Equatable {
        case received(DeviceWorkspaceReceiveProgress)
        case interrupted(DeviceWorkspaceReceiveProgress?, Status)
        case cancelled(DeviceWorkspaceReceiveProgress?)
    }

    public struct ReceiveProgress: Equatable {
        public let peerID: String
        public fileprivate(set) var committedPages = 0
        public fileprivate(set) var addedMessages = 0
        /// Original user attachments whose bytes were verified, stored, and
        /// bound to their message parts during this receive.
        public fileprivate(set) var restoredAttachments = 0
        /// Attachments that stayed unrestored (peer lacks them, transport
        /// failed, or verification failed). No usable link is presented for
        /// these; a later receive retries them.
        public fileprivate(set) var failedAttachments = 0
    }

    @Published private var settings = Settings()
    @Published public private(set) var status: Status = .idle
    @Published public private(set) var busy = false
    @Published public private(set) var pairingCode: String?
    @Published public private(set) var fingerprint: String?
    @Published public private(set) var receiveProgress: ReceiveProgress?
    @Published public private(set) var attachmentResult: ReceiveProgress?
    @Published public private(set) var workspaceProgress: DeviceWorkspaceReceiveProgress?
    @Published public private(set) var workspaceResult: WorkspaceResult?
    public private(set) var workspacePeerID: String?

    public var enabled: Bool { settings.enabled }
    public var usesPublicRelay: Bool { settings.usesPublicRelay }
    public var customRelayURL: URL? { settings.customRelayURL }
    public var peers: [DeviceHistoryPeer] { settings.peers }
    public var supportsWorkspaceSync: Bool { workspaceHost != nil }
    public var supportsWorkspaceChanges: Bool { workspaceHost?.canPropagateWorkspaceChanges == true }
    /// True only when a Mac host injected a remote-control handler. Without
    /// it (for example on iPad), no "allow remote control" toggle is shown.
    public var supportsRemoteControlHosting: Bool {
        remoteControlHost != nil && remoteControlProtocolVersion >= 1
    }
    /// A host that can export user-picked files outside the workspace uses
    /// a separate grant. An old copy-only workspace grant reads as off.
    public let requiresAttachmentConsent: Bool

    private let settingsURL: URL
    private let identityStorage: DeviceHistoryIdentityStorage
    private let source: DeviceHistorySource
    private let localTasks: @MainActor () async throws -> [DeviceHistoryOffer]
    private let importHistory: @MainActor (UUID, Data) async throws -> Int
    private let pagedHistory: DeviceHistoryPageDestination?
    private let workspaceHost: DeviceWorkspaceSyncHost?
    private let attachmentRestore: DeviceAttachmentRestore?
    private let importRoutePlanPage: (@MainActor (UUID, Data) async throws -> Void)?
    private let didImport: @MainActor (UUID) async -> Void
    private let remoteControlHost: DeviceRemoteControlHost?
    private let remoteControlProtocolVersion: Int
    public typealias DraftHandler = @Sendable (String, UUID, Data) async throws -> Data
    @Published public private(set) var canHostProjectDrafts = false
    private var draftHandler: DraftHandler?
    private var showDraftFolder: (@MainActor (UUID) -> Void)?

    public func installDraftHost(showFolder: @escaping @MainActor (UUID) -> Void,
                                 handler: @escaping DraftHandler) {
        draftHandler = handler
        showDraftFolder = showFolder
        canHostProjectDrafts = true
    }

    public func setDraftAccess(for peerID: String, enabled: Bool) async {
        guard canHostProjectDrafts, !busy, let i = peers.firstIndex(where: { $0.id == peerID }),
              (peers[i].projectDraftGrant != nil) != enabled else { return }
        var next = settings
        next.peers[i].projectDraftGrant = enabled ? UUID() : nil
        await update(next, rebind: false)
    }

    func revealDraftFolder(for peerID: String) {
        if let grant = peers.first(where: { $0.id == peerID })?.projectDraftGrant {
            showDraftFolder?(grant)
        }
    }

    public var activeDraftGrants: Set<UUID> {
        guard enabled, running, canHostProjectDrafts else { return [] }
        return Set(peers.compactMap(\.projectDraftGrant))
    }

    private func respondToDraft(peer: String, data: Data, revision expected: Int) async throws -> Data {
        guard revision == expected, running, enabled, let draftHandler,
              let grant = peers.first(where: { $0.id == peer })?.projectDraftGrant else {
            throw DeviceHistorySyncError.notShared
        }
        let result = try await draftHandler(peer, grant, data)
        guard revision == expected, running, enabled,
              peers.first(where: { $0.id == peer })?.projectDraftGrant == grant else {
            throw DeviceHistorySyncError.notShared
        }
        return result
    }

    public func requestProjectDraft(from peerID: String, payload: Data) async throws -> Data {
        guard payload.count <= 600 * 1024, let peer = peers.first(where: { $0.id == peerID }) else {
            throw DeviceHistorySyncError.notShared
        }
        let expected = revision
        let current = try currentService(for: expected)
        let connection = try await current.openRemoteControlConnection(to: peer.address)
        defer { try? connection.close() }
        guard revision == expected, peers.contains(where: { $0.id == peerID }) else {
            throw DeviceHistorySyncError.disconnected
        }
        let reply = try await DeviceHistorySync.request(.init(operation: .projectDraft, remotePayload: payload), on: connection)
        guard revision == expected, peers.contains(where: { $0.id == peerID }),
              let bytes = reply.remotePayload, bytes.count <= 700 * 1024 else {
            throw DeviceHistorySyncError.invalidResponse
        }
        return bytes
    }

    private var service: DeviceHistorySync?
    private let networkHost = DeviceNetworkHost()
    private var taskHost: DeviceTaskHost?
    private var followLoop: Task<Void, Never>?
    private var listProjects: (@MainActor @Sendable () async -> [DeviceLocalProject])?
    @Published public private(set) var supportsProjectTasks = false
    @Published public private(set) var networkMembers: [DeviceNetworkMember] = []
    @Published public private(set) var connectedCenters: Set<String> = []
    private var networkEpoch = UUID()
    private var networkLoops: [Task<Void, Never>] = []
    private var directoryByCenter: [String: [DeviceNetworkMember]] = [:]
    private var relayByCenter: [String: DeviceNetworkRelay] = [:]
    private var taskChannels: [String: DeviceNetworkChannel] = [:]
    private var receiveTask: Task<Void, Never>?
    private var remoteClients: [String: DeviceRemoteControlClient] = [:]
    private var remoteClientTokens: [String: UUID] = [:]
    private var loadFailed = false
    private var running = false
    private var activationPending = false
    private var revision = 0
    private var lastWorkspaceUpdate: ContinuousClock.Instant?
    private var currentWorkspaceProgress: DeviceWorkspaceReceiveProgress?

    public init(settingsURL: URL, identityStorage: DeviceHistoryIdentityStorage, source: DeviceHistorySource,
                localTasks: @escaping @MainActor () async throws -> [DeviceHistoryOffer],
                importHistory: @escaping @MainActor (UUID, Data) async throws -> Int,
                pagedHistory: DeviceHistoryPageDestination? = nil,
                workspaceHost: DeviceWorkspaceSyncHost? = nil,
                attachmentRestore: DeviceAttachmentRestore? = nil,
                requiresAttachmentConsent: Bool = false,
                importRoutePlanPage: (@MainActor (UUID, Data) async throws -> Void)? = nil,
                remoteControlHost: DeviceRemoteControlHost? = nil,
                remoteControlProtocolVersion: Int = DeviceRemoteControlLimits.protocolVersion,
                didImport: @escaping @MainActor (UUID) async -> Void = { _ in }) {
        self.settingsURL = settingsURL
        self.identityStorage = identityStorage
        self.source = source
        self.localTasks = localTasks
        self.importHistory = importHistory
        self.pagedHistory = pagedHistory
        self.workspaceHost = workspaceHost
        self.attachmentRestore = attachmentRestore
        self.requiresAttachmentConsent = requiresAttachmentConsent
        self.importRoutePlanPage = importRoutePlanPage
        self.remoteControlHost = remoteControlHost
        self.remoteControlProtocolVersion = remoteControlProtocolVersion
        self.didImport = didImport
        do {
            let data = try Data(contentsOf: settingsURL)
            settings = try JSONDecoder().decode(Settings.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // A fresh installation starts disabled.
        } catch {
            loadFailed = true
            status = .unableToStart
        }
    }

    public func activate() async {
        running = true
        guard settings.enabled, service == nil, !loadFailed else { return }
        if busy {
            activationPending = true
            return
        }
        busy = true
        defer { finishWork() }
        do { try await restart() }
        catch { status = .unableToStart }
    }

    public func pause() async {
        running = false
        stopNetworkLoops()
        activationPending = false
        revision += 1
        receiveTask?.cancel()
        await closeRemoteClients()
        workspaceResult = nil
        let previous = service
        service = nil
        pairingCode = nil
        fingerprint = nil
        status = .idle
        await previous?.stop()
    }

    public func setEnabled(_ enabled: Bool) async {
        var next = settings
        next.enabled = enabled
        await update(next)
    }

    public func setPublicRelay(_ enabled: Bool) async {
        var next = settings
        next.usesPublicRelay = enabled
        if enabled { next.customRelayURL = nil }
        await update(next)
    }

    public func setCustomRelay(_ text: String) async throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = settings
        if text.isEmpty {
            next.customRelayURL = nil
        } else {
            guard let url = URL(string: text), url.scheme == "https", url.host() != nil,
                  url.user() == nil, url.password() == nil, url.query() == nil, url.fragment() == nil else {
                throw DeviceHistorySyncError.invalidResponse
            }
            next.customRelayURL = url
            next.usesPublicRelay = false
        }
        await update(next)
    }

    public func refreshPairingCode() async {
        guard let service else { return }
        var address = await service.localAddress
        for _ in 0..<10 where address.directAddresses.isEmpty && address.relayURL == nil {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return }
            guard service === self.service else { return }
            address = await service.localAddress
        }
        guard service === self.service else { return }
        fingerprint = address.endpointID
        pairingCode = address.directAddresses.isEmpty && address.relayURL == nil ? nil :
            try? DeviceHistoryPairingTicket(address: address).code()
    }

    public func pair(_ ticket: DeviceHistoryPairingTicket, named name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, ticket.id != fingerprint else {
            status = .unableToStart
            return
        }
        var next = settings
        let previous = next.peers.first { $0.id == ticket.id }
        next.peers.removeAll { $0.id == ticket.id }
        next.peers.append(DeviceHistoryPeer(name: String(name.prefix(100)), address: ticket.address,
                                            sharedConversations: previous?.sharedConversations ?? [],
                                            workspaceScopes: previous?.workspaceScopes,
                                            workspaceSyncVersions: previous?.workspaceSyncVersions,
                                            attachmentConsents: previous?.attachmentConsents))
        await update(next, rebind: false)
    }

    public func remove(_ peerID: String) async {
        remoteClientTokens.removeValue(forKey: peerID)
        if let client = remoteClients.removeValue(forKey: peerID) {
            await client.close()
        }
        var next = settings
        next.peers.removeAll { $0.id == peerID }
        if next.network?.primary == peerID { next.network?.primary = nil }
        if next.network?.backup == peerID { next.network?.backup = nil }
        await update(next, rebind: false)
    }

    /// Persists this device's independent remote-control consent for a paired
    /// peer. Requires an injected Mac host; never changes history or file shares.
    public func setRemoteControl(_ peerID: String, enabled: Bool) async {
        guard supportsRemoteControlHosting, !busy,
              let index = settings.peers.firstIndex(where: { $0.id == peerID }) else { return }
        var next = settings
        next.peers[index].remoteControlTrusted = enabled ? true : nil
        await update(next, rebind: false)
    }

    public func share(_ taskID: UUID, with peerID: String, enabled: Bool) async {
        guard !busy, let index = settings.peers.firstIndex(where: { $0.id == peerID }) else { return }
        busy = true
        defer { finishWork() }
        var next = settings
        if enabled {
            guard next.peers[index].sharedConversations.count < DeviceHistorySync.maximumSharedTasks else {
                status = .transferFailed
                return
            }
            next.peers[index].sharedConversations.insert(taskID)
        } else {
            next.peers[index].sharedConversations.remove(taskID)
            next.peers[index].workspaceScopes?.removeValue(forKey: taskID)
            next.peers[index].workspaceSyncVersions?.removeValue(forKey: taskID)
            next.peers[index].attachmentConsents?.remove(taskID)
        }
        do {
            try save(next)
            try await service?.replaceShares(shares, workspaces: workspaceShares, versions: workspaceVersions,
                                             attachments: attachmentShares, remoteControls: remoteControlPeers)
        } catch {
            status = .transferFailed
        }
    }

    public func shareWorkspace(_ taskID: UUID, with peerID: String, enabled: Bool,
                               propagateChanges: Bool = false) async {
        guard !busy, let workspaceHost,
              let index = settings.peers.firstIndex(where: { $0.id == peerID }),
              settings.peers[index].sharedConversations.contains(taskID) else { return }
        busy = true
        defer { finishWork() }
        let revision = revision
        var next = settings
        do {
            var scopes = next.peers[index].workspaceScopes ?? [:]
            var versions = next.peers[index].workspaceSyncVersions ?? [:]
            if enabled {
                let scope = try await workspaceHost.shareScope(for: taskID)
                if scopes[taskID] != scope { next.peers[index].attachmentConsents?.remove(taskID) }
                scopes[taskID] = scope
                versions[taskID] = propagateChanges && supportsWorkspaceChanges ? DeviceWorkspaceConvergence.v2.rawValue : nil
            } else {
                scopes.removeValue(forKey: taskID)
                versions.removeValue(forKey: taskID)
                next.peers[index].attachmentConsents?.remove(taskID)
            }
            guard revision == self.revision else { return }
            next.peers[index].workspaceScopes = scopes
            next.peers[index].workspaceSyncVersions = versions
            try save(next)
            try await service?.replaceShares(shares, workspaces: workspaceShares, versions: workspaceVersions,
                                             attachments: attachmentShares, remoteControls: remoteControlPeers)
            status = .ready
        } catch {
            status = Self.failureStatus(error)
        }
    }

    public func shareAttachments(_ taskID: UUID, with peerID: String, enabled: Bool) async {
        guard requiresAttachmentConsent, !busy,
              let index = settings.peers.firstIndex(where: { $0.id == peerID }),
              settings.peers[index].sharesWorkspace(for: taskID) else { return }
        var next = settings
        var consents = next.peers[index].attachmentConsents ?? []
        if enabled { consents.insert(taskID) }
        else { consents.remove(taskID) }
        next.peers[index].attachmentConsents = consents
        await update(next, rebind: false)
    }

    public func localConversations() async -> [DeviceHistoryOffer] {
        (try? await localTasks()) ?? []
    }

    public func staleWorkspaceShares(for peerID: String) async -> Set<UUID> {
        guard let workspaceHost, let scopes = peers.first(where: { $0.id == peerID })?.workspaceScopes else { return [] }
        var stale: Set<UUID> = []
        for (id, expected) in scopes {
            if (try? await workspaceHost.shareScope(for: id)) != expected { stale.insert(id) }
        }
        return stale
    }

    public func remoteConversations(from peerID: String) async -> [DeviceHistoryOffer]? {
        guard !busy, let service, let peer = peers.first(where: { $0.id == peerID }) else { return nil }
        busy = true
        defer { finishWork() }
        let revision = revision
        do {
            let result = try await service.offers(from: peer.address)
            guard revision == self.revision else { return nil }
            status = .ready
            return result
        } catch {
            if revision == self.revision { status = Self.failureStatus(error) }
            return nil
        }
    }

    public func receive(_ taskID: UUID, from peerID: String, includeWorkspace: Bool = false) async {
        guard !busy, let service, let peer = peers.first(where: { $0.id == peerID }) else { return }
        busy = true
        receiveProgress = ReceiveProgress(peerID: peerID)
        workspaceResult = nil
        workspaceProgress = nil
        currentWorkspaceProgress = nil
        lastWorkspaceUpdate = nil
        workspacePeerID = includeWorkspace ? peerID : nil
        let revision = revision
        let task = Task { [weak self] in
            guard let self else { return }
            await self.receiveSelection(taskID, from: peer, service: service, revision: revision, includeWorkspace: includeWorkspace)
        }
        receiveTask = task
        await task.value
    }

    public func cancelReceive() {
        receiveTask?.cancel()
    }

    private func receiveSelection(_ taskID: UUID, from peer: DeviceHistoryPeer,
                                  service: DeviceHistorySync, revision: Int, includeWorkspace: Bool) async {
        attachmentResult = nil
        defer {
            receiveTask = nil
            receiveProgress = nil
            finishWork()
        }
        do {
            try await service.withReceiveSession(to: peer.address) { [weak self] session in
                guard let self else { throw CancellationError() }
                await self.pullHistory(taskID, from: peer.id, session: session, revision: revision, includeWorkspace: includeWorkspace)
            }
        } catch is CancellationError {
            if revision == self.revision { status = .cancelled(0) }
        } catch {
            if revision == self.revision { status = Self.failureStatus(error) }
        }
    }

    private func pullHistory(_ taskID: UUID, from peerID: String, session: DeviceHistorySync.ReceiveSession,
                             revision: Int, includeWorkspace: Bool) async {
        var outcome: Status
        var capabilities: DeviceHistorySync.PeerCapabilities?
        var importsAttachments = false
        do {
            if pagedHistory != nil || includeWorkspace || importRoutePlanPage != nil { capabilities = try await session.capabilities() }
            importsAttachments = includeWorkspace && attachmentRestore != nil && capabilities?.attachmentTransfer == true
                && capabilities?.offers.contains(where: { $0.id == taskID && $0.attachmentTransfer == true }) == true
            let version = importsAttachments ? 2 : 1
            // A prior text-only cursor must not skip old attachment-bearing
            // messages when the user first opts into files.
            let cursorPeer = importsAttachments ? peerID + ":attachments-v2" : peerID
            if let pagedHistory {
                let cursor = try await pagedHistory.cursor(cursorPeer, taskID)
                try await session.transferHistory(taskID, after: cursor, version: version, capabilities: capabilities) { [weak self] delivery in
                    guard let self else { throw CancellationError() }
                    try await self.commit(delivery, conversationID: taskID, peerID: peerID,
                                          revision: revision, cursorPeer: cursorPeer)
                }
            } else {
                let data = try await session.history(taskID, version: version)
                try await commit(.archive(data), conversationID: taskID, peerID: peerID, revision: revision)
            }
            if importRoutePlanPage != nil, let capabilities, capabilities.routePlans {
                try await session.transferRoutePlans(taskID, capabilities: capabilities) { [weak self] data in
                    guard let self else { throw CancellationError() }
                    try await self.commitRoutePage(data, conversationID: taskID, peerID: peerID, revision: revision)
                }
            }
            outcome = .received(receiveProgress?.addedMessages ?? 0)
        } catch is CancellationError {
            outcome = .cancelled(receiveProgress?.addedMessages ?? 0)
        } catch {
            outcome = Self.failureStatus(error)
            if outcome == .transferFailed, let progress = receiveProgress, progress.committedPages > 0 {
                outcome = .interrupted(progress.addedMessages)
            }
        }
        if let progress = receiveProgress, progress.committedPages > 0 {
            // Deliver the already committed rows even if the wire task was cancelled.
            await Task { await didImport(taskID) }.value
        }
        if revision == self.revision {
            status = outcome
            if case .received = outcome, includeWorkspace {
                if let attachmentRestore, importsAttachments {
                    await pullAttachments(taskID, session: session, restore: attachmentRestore,
                                          capabilities: capabilities, revision: revision)
                    if let progress = receiveProgress, progress.restoredAttachments > 0 || progress.failedAttachments > 0 {
                        attachmentResult = progress
                        if progress.restoredAttachments > 0 { await Task { await didImport(taskID) }.value }
                    }
                }
                receiveProgress = nil
                if let workspaceHost {
                    let offer = capabilities?.offers.first(where: { $0.id == taskID })
                    let convergence: DeviceWorkspaceConvergence = offer?.workspaceSyncVersion == 2
                        ? workspaceConvergence(for: peerID, conversationID: taskID) : .v1
                    await pullWorkspace(taskID, session: session, host: workspaceHost,
                                        convergence: convergence, revision: revision)
                }
            }
        }
    }

    /// Pulls the original user attachment bytes declared by the imported v2
    /// history. Runs only when the peer advertised the capability and the
    /// workspace share is active; per-item failures are counted and retried
    /// on a later receive, never surfaced as half-links.
    private func pullAttachments(_ taskID: UUID, session: DeviceHistorySync.ReceiveSession,
                                 restore: DeviceAttachmentRestore,
                                 capabilities: DeviceHistorySync.PeerCapabilities?, revision: Int) async {
        guard revision == self.revision,
              capabilities?.attachmentTransfer == true,
              capabilities?.offers.contains(where: { $0.id == taskID && $0.workspaceFiles == true }) == true else { return }
        let items: [DeviceAttachmentRestore.Item]
        do {
            items = try await restore.pending(taskID)
        } catch {
            return
        }
        let valid = items.filter {
            $0.byteCount >= 0 && $0.byteCount <= DeviceAttachmentRestoreLimit.maximumItemBytes
                && DeviceWorkspaceDigest.isValid($0.digest)
        }
        var budget = DeviceAttachmentRestoreLimit.maximumTotalBytes
        var restored = 0
        var failed = 0
        defer {
            if var progress = receiveProgress, restored > 0 || failed > 0 {
                progress.restoredAttachments += restored
                progress.failedAttachments += failed
                receiveProgress = progress
            }
        }
        for item in valid.prefix(DeviceAttachmentRestoreLimit.maximumItems) {
            guard revision == self.revision, !Task.isCancelled else { return }
            guard Int64(item.byteCount) <= budget else { break }
            do {
                var data = Data()
                data.reserveCapacity(min(item.byteCount, 8 * 1_024 * 1_024))
                var offset = 0
                while offset < item.byteCount {
                    try Task.checkCancellation()
                    let count = min(DeviceWorkspaceManifest.chunkSize, item.byteCount - offset)
                    let bytes = try await session.attachmentChunk(taskID: taskID, attachmentID: item.attachmentID,
                                                                  offset: offset, count: count)
                    data.append(bytes)
                    offset += bytes.count
                    guard offset <= item.byteCount else { throw DeviceHistorySyncError.invalidResponse }
                }
                guard data.count == item.byteCount,
                      DeviceWorkspaceDigest.hex(SHA256.hash(data: data)) == item.digest else {
                    throw DeviceHistorySyncError.invalidResponse
                }
                try Task.checkCancellation()
                guard revision == self.revision else { throw CancellationError() }
                budget -= Int64(item.byteCount)
                if try await restore.restore(taskID, item, data) {
                    restored += 1
                } else {
                    failed += 1
                }
            } catch is CancellationError {
                return
            } catch DeviceHistorySyncError.notShared, DeviceHistorySyncError.disconnected {
                // Authorization vanished mid-phase: stop pulling; the
                // workspace phase reports the revocation honestly.
                return
            } catch {
                failed += 1
            }
        }
    }

    private func pullWorkspace(_ taskID: UUID, session: DeviceHistorySync.ReceiveSession,
                               host: DeviceWorkspaceSyncHost,
                               convergence: DeviceWorkspaceConvergence, revision: Int) async {
        let result: WorkspaceResult
        do {
            try Task.checkCancellation()
            try await session.transferWorkspace(taskID, convergence: convergence) { [weak self] value in
                await self?.updateWorkspaceProgress(value, revision: revision)
            }
            guard let report = currentWorkspaceProgress else { throw DeviceHistorySyncError.invalidResponse }
            result = .received(report)
        } catch is CancellationError {
            result = .cancelled(currentWorkspaceProgress)
        } catch {
            result = .interrupted(currentWorkspaceProgress, Self.failureStatus(error))
        }
        if currentWorkspaceProgress != nil {
            await Task { await host.didImport(taskID) }.value
        }
        if revision == self.revision { workspaceResult = result }
        workspaceProgress = nil
        currentWorkspaceProgress = nil
    }

    private func updateWorkspaceProgress(_ progress: DeviceWorkspaceReceiveProgress, revision: Int) {
        guard self.revision == revision else { return }
        currentWorkspaceProgress = progress
        let now = ContinuousClock.now
        if progress.processed == progress.total || lastWorkspaceUpdate.map({ $0.duration(to: now) >= .milliseconds(100) }) != false {
            workspaceProgress = progress
            lastWorkspaceUpdate = now
        }
    }

    private func commit(_ delivery: DeviceHistoryDelivery, conversationID: UUID,
                        peerID: String, revision: Int, cursorPeer: String? = nil) async throws {
        try Task.checkCancellation()
        guard self.revision == revision, enabled, peers.contains(where: { $0.id == peerID }) else {
            throw CancellationError()
        }
        let added: Int
        switch delivery {
        case .archive(let data):
            added = try await importHistory(conversationID, data)
        case .page(let data, let nextCursor):
            guard let pagedHistory else { throw DeviceHistorySyncError.unsupportedVersion }
            added = try await pagedHistory.commit(cursorPeer ?? peerID, conversationID, data, nextCursor)
        }
        if var progress = receiveProgress {
            progress.addedMessages += added
            progress.committedPages += 1
            receiveProgress = progress
        }
    }

    private func commitRoutePage(_ data: Data, conversationID: UUID, peerID: String, revision: Int) async throws {
        try Task.checkCancellation()
        guard self.revision == revision, enabled, peers.contains(where: { $0.id == peerID }),
              let importRoutePlanPage else { throw CancellationError() }
        try await importRoutePlanPage(conversationID, data)
    }

    private static func failureStatus(_ error: any Error) -> Status {
        switch error {
        case DeviceHistorySyncError.conflict: .conflict
        case DeviceHistorySyncError.unsupportedVersion: .incompatibleVersion
        case DeviceHistorySyncError.notShared: .noLongerShared
        case DeviceHistorySyncError.tooLarge: .tooLarge
        case DeviceHistorySyncError.busy: .workspaceBusy
        case DeviceHistorySyncError.unavailable: .workspaceUnavailable
        default: .transferFailed
        }
    }

    private var shares: [String: Set<UUID>] {
        Dictionary(settings.peers.map { ($0.id, $0.sharedConversations) }, uniquingKeysWith: { first, _ in first })
    }

    private var workspaceShares: [String: [UUID: String]] {
        Dictionary(settings.peers.compactMap { peer in
            let scopes = peer.workspaceScopes?.filter { peer.sharedConversations.contains($0.key) } ?? [:]
            return scopes.isEmpty ? nil : (peer.id, scopes)
        }, uniquingKeysWith: { first, _ in first })
    }

    private var workspaceVersions: [String: [UUID: Int]] {
        Dictionary(settings.peers.compactMap { peer in
            let versions = peer.workspaceSyncVersions?.filter {
                peer.sharedConversations.contains($0.key) && peer.workspaceScopes?[$0.key] != nil
            } ?? [:]
            return versions.isEmpty ? nil : (peer.id, versions)
        }, uniquingKeysWith: { first, _ in first })
    }

    private var attachmentShares: [String: Set<UUID>]? {
        guard requiresAttachmentConsent else { return nil }
        return Dictionary(settings.peers.map { peer in
            (peer.id, (peer.attachmentConsents ?? []).filter { peer.sharesWorkspace(for: $0) })
        }, uniquingKeysWith: { first, _ in first })
    }

    private var remoteControlPeers: Set<String> {
        guard supportsRemoteControlHosting else { return [] }
        return Set(settings.peers.filter(\.trustsRemoteControl).map(\.id))
    }

    /// Local convergence consent for a peer conversation: explicit v2
    /// (re)grant on both ends plus the existing workspace share.
    public func workspaceConvergence(for peerID: String, conversationID: UUID) -> DeviceWorkspaceConvergence {
        guard let peer = settings.peers.first(where: { $0.id == peerID }),
              peer.convergesWorkspace(for: conversationID) else { return .v1 }
        return .v2
    }

    private func update(_ proposed: Settings, rebind: Bool = true,
                        revoking: (@MainActor (inout Settings) -> Bool)? = nil,
                        revokeFailed: (@MainActor (_ savedLocally: Bool) -> Void)? = nil) async {
        guard !busy, !loadFailed else { return }
        var next = proposed
        if let revoking {
            next = settings
            guard revoking(&next) else { return }
        }
        busy = true
        defer { finishWork() }
        var savedLocally = false
        do {
            let needsRoutes = next.network != settings.network ||
                next.peers.map(\.address) != settings.peers.map(\.address)
            try save(next)
            savedLocally = true
            if !rebind, let service {
                try await configureNetwork(service)
                if needsRoutes { startNetworkLoops(service) }
                try await service.replaceShares(shares, workspaces: workspaceShares, versions: workspaceVersions,
                                                attachments: attachmentShares, remoteControls: remoteControlPeers)
                status = .ready
            } else {
                try await restart()
            }
        } catch {
            status = .unableToStart
            if revoking != nil { revokeFailed?(savedLocally) }
        }
    }

    private func save(_ value: Settings) throws {
        try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: settingsURL, options: .atomic)
        settings = value
    }

    private func finishWork() {
        busy = false
        if activationPending {
            activationPending = false
            Task { [weak self] in
                guard let self, self.running else { return }
                await self.activate()
            }
        }
    }

    private func restart() async throws {
        stopNetworkLoops()
        revision += 1
        let revision = revision
        await closeRemoteClients()
        let previous = service
        service = nil
        pairingCode = nil
        fingerprint = nil
        await previous?.stop()
        guard running, settings.enabled, revision == self.revision else {
            status = .idle
            return
        }
        let identity: FloeDeviceLinkIdentity
        if let saved = try identityStorage.load() {
            identity = try FloeDeviceLinkIdentity(privateKeyBytes: saved)
        } else {
            identity = .generate()
            try identityStorage.save(identity.privateKeyBytes())
        }
        let relay: FloeDeviceLinkRelay = settings.customRelayURL.map(FloeDeviceLinkRelay.custom)
            ?? (settings.usesPublicRelay ? .publicIroh : .disabled)
        let link = try await FloeDeviceLink.bind(identity: identity, trustedEndpointIDs: Set(peers.map(\.id)),
            relay: relay,
            bindAddress: settings.listeningPort.map { "0.0.0.0:\($0)" })
        guard running, settings.enabled, revision == self.revision else {
            try await link.close()
            return
        }
        if settings.listeningPort == nil, let port = link.listeningPort {
            var next = settings
            next.listeningPort = port
            do { try save(next) }
            catch {
                try? await link.close()
                throw error
            }
        }
        let service = DeviceHistorySync(link: link, shares: shares, source: source, workspaceHost: workspaceHost,
                                        workspaceShares: workspaceShares, versions: workspaceVersions,
                                        attachmentShares: attachmentShares,
                                        remoteControlHost: remoteControlHost,
                                        remoteControlPeers: remoteControlPeers,
                                        remoteControlProtocolVersion: remoteControlProtocolVersion)
        self.service = service
        try await configureNetwork(service)
        await service.installProjectDraftHandler { [weak self] peer, data in
            guard let self else { throw DeviceHistorySyncError.disconnected }
            return try await self.respondToDraft(peer: peer, data: data, revision: revision)
        }
        guard revision == self.revision else { return }
        await service.start()
        guard revision == self.revision else { return }
        status = .ready
        await refreshPairingCode()
        if revision == self.revision { startNetworkLoops(service) }
    }

    // MARK: - Remote task control (independent of conversation/file shares)

    private func closeRemoteClients() async {
        let clients = remoteClients
        remoteClients.removeAll()
        remoteClientTokens.removeAll()
        for client in clients.values { await client.close() }
    }

    private func currentService(for revision: Int) throws -> DeviceHistorySync {
        guard enabled, running, self.revision == revision, let service else {
            throw DeviceHistorySyncError.disconnected
        }
        return service
    }

    /// Returns the live remote-control client for a paired peer. Reconnects
    /// after transport drops for read-only polls, and never replays mutations.
    public func remoteControlClient(for peerID: String) throws -> DeviceRemoteControlClient {
        guard enabled, running, let peer = peers.first(where: { $0.id == peerID }) else {
            throw DeviceHistorySyncError.notShared
        }
        if let existing = remoteClients[peerID] { return existing }
        let expectedRevision = revision
        let token = UUID()
        let client = DeviceRemoteControlClient(
            peer: peer.address,
            connect: { [weak self] in
                guard let self else { throw DeviceHistorySyncError.disconnected }
                let service = try await self.currentService(for: expectedRevision)
                return try await service.openRemoteControlConnection(to: peer.address)
            },
            isStillPaired: { [weak self] in
                guard let self else { return false }
                return self.enabled && self.revision == expectedRevision
                    && self.remoteClientTokens[peerID] == token
                    && self.peers.contains(where: { $0.id == peerID })
            })
        remoteClientTokens[peerID] = token
        remoteClients[peerID] = client
        return client
    }

    public func remoteControlSupport(of peerID: String) async -> DeviceRemoteControlSupport {
        guard let client = try? remoteControlClient(for: peerID) else { return .requiresHostAuthorization }
        do {
            return try await client.probe()
        } catch DeviceHistorySyncError.notShared {
            return .requiresHostAuthorization
        } catch {
            return .requiresPeerUpdate
        }
    }

    /// Fetches all ordinary task pages from a trusted peer.
    public func remoteTasks(from peerID: String) async throws -> [DeviceRemoteTaskSummary] {
        let client = try remoteControlClient(for: peerID)
        return try await client.listTasks()
    }

    /// Fetches one page of up to 200 ordinary tasks for incremental "Load More".
    public func remoteTaskPage(from peerID: String, offset: Int = 0) async throws -> DeviceRemoteTaskPage {
        let client = try remoteControlClient(for: peerID)
        return try await client.listTaskPage(offset: offset)
    }

    public func remoteTaskDetail(_ taskID: UUID, from peerID: String) async throws -> DeviceRemoteTaskDetail {
        let client = try remoteControlClient(for: peerID)
        return try await client.taskDetail(taskID)
    }

    @discardableResult
    public func resolveRemoteApproval(_ approval: DeviceRemoteApproval, decision: DeviceRemoteApprovalDecision,
                                      operationID: UUID = UUID(), on peerID: String) async throws -> DeviceRemoteApprovalReceipt {
        let decision = try decision.validated(for: approval)
        let client = try remoteControlClient(for: peerID)
        let response = try await client.perform(.resolveApproval(
            operationID: operationID, conversationID: approval.conversationID,
            runID: approval.runID, callID: approval.callID, decision: decision))
        guard case .approval(let receipt) = response else { throw DeviceHistorySyncError.invalidResponse }
        return receipt
    }

    @discardableResult
    public func answerRemoteQuestion(_ question: DeviceRemoteQuestion, item: DeviceRemoteQuestionItem,
                                     answer: DeviceRemoteQuestionAnswer, operationID: UUID = UUID(),
                                     on peerID: String) async throws -> DeviceRemoteQuestionReceipt {
        let answer = try item.validated(answer)
        let client = try remoteControlClient(for: peerID)
        let response = try await client.perform(.answerQuestion(
            operationID: operationID, target: question.target(for: item), answer: answer))
        guard case .question(let receipt) = response else { throw DeviceHistorySyncError.invalidResponse }
        return receipt
    }

    @discardableResult
    public func cancelRemoteQuestion(_ question: DeviceRemoteQuestion, operationID: UUID = UUID(),
                                     on peerID: String) async throws -> DeviceRemoteQuestionReceipt {
        let client = try remoteControlClient(for: peerID)
        let response = try await client.perform(.cancelQuestion(
            operationID: operationID, conversationID: question.conversationID,
            runID: question.runID, requestID: question.requestID))
        guard case .question(let receipt) = response else { throw DeviceHistorySyncError.invalidResponse }
        return receipt
    }

    @discardableResult
    public func steerRemoteTask(_ taskID: UUID, runID: UUID, text: String,
                                operationID: UUID = UUID(), on peerID: String) async throws -> DeviceRemoteSteerReceipt {
        let client = try remoteControlClient(for: peerID)
        let response = try await client.perform(.steer(
            operationID: operationID, conversationID: taskID, runID: runID, text: text))
        guard case .steer(let receipt) = response else { throw DeviceHistorySyncError.invalidResponse }
        return receipt
    }

    @discardableResult
    public func stopRemoteTask(_ taskID: UUID, runID: UUID,
                               operationID: UUID = UUID(), on peerID: String) async throws -> DeviceRemoteStopReceipt {
        let client = try remoteControlClient(for: peerID)
        let response = try await client.perform(.stop(
            operationID: operationID, conversationID: taskID, runID: runID))
        guard case .stop(let receipt) = response else { throw DeviceHistorySyncError.invalidResponse }
        return receipt
    }
}

extension DeviceHistorySyncCenter {
    public var networkRoles: DeviceNetworkRoles { settings.network ?? DeviceNetworkRoles() }

    public func installTaskHost(_ host: DeviceTaskHost,
                                projects: @escaping @MainActor @Sendable () async -> [DeviceLocalProject]) {
        followLoop?.cancel()
        taskHost = host
        if let follow = host.follow {
            followLoop = Task(priority: .utility) { [weak self, weak follow] in
                while !Task.isCancelled, self != nil, follow != nil {
                    // Do not depend on a connected phone, an active route or the center.
                    if self?.enabled == true, self?.networkRoles.executor == true {
                        try? await follow?.runDue()
                    }
                    try? await Task.sleep(for: .seconds(20))
                }
            }
        }
        listProjects = projects
        supportsProjectTasks = true
        if let service { Task { do { try await configureNetwork(service) } catch { status = .unableToStart } } }
    }

    public func setNetworkRoles(_ roles: DeviceNetworkRoles) async {
        guard !busy, !loadFailed, (1...128).contains(roles.name.utf8.count),
              roles.primary == nil || roles.primary != roles.backup,
              [roles.primary, roles.backup].compactMap({ $0 }).allSatisfy({ shares[$0] != nil }),
              !roles.executor || supportsProjectTasks else { return }
        var next = settings
        next.network = roles
        await update(next, rebind: false)
    }

    public func setNetworkAccess(_ peer: String, directory: Bool, forwarding: Bool) async {
        guard !busy, let index = peers.firstIndex(where: { $0.id == peer }) else { return }
        var next = settings
        next.peers[index].directoryAccess = directory
        next.peers[index].forwardingAccess = forwarding
        await update(next, rebind: false)
    }

    public func localProjects() async -> [DeviceLocalProject] { await listProjects?() ?? [] }

    public func taskProject(_ project: DeviceLocalProject, for peer: String) -> DeviceTaskProject? {
        guard let grant = peers.first(where: { $0.id == peer })?.taskGrants?[project.id],
              grant.scope == project.scope else { return nil }
        return .init(projectID: project.id, grantID: grant.id, name: project.name, files: grant.files)
    }

    public func grantedProjects(for peer: String) async throws -> [DeviceTaskProject] {
        guard enabled, running, networkRoles.executor, shares[peer] != nil else { throw DeviceHistorySyncError.notShared }
        let list = await localProjects()
        let allowed = list.compactMap { taskProject($0, for: peer) }
        guard enabled, running, networkRoles.executor, !allowed.isEmpty else { throw DeviceHistorySyncError.notShared }
        return allowed
    }

    #if os(macOS)
    var supportsFollow: Bool { taskHost?.follow != nil }

    func hostedPlans(_ project: DeviceLocalProject, peer: String) async throws -> [DeviceFollowPlan] {
        guard let follow = taskHost?.follow, let grant = taskProject(project, for: peer), grant.files else {
            throw DeviceHistorySyncError.notShared
        }
        let plans = try await follow.plans(peer, grant)
        guard taskProject(project, for: peer) == grant else { throw DeviceHistorySyncError.notShared }
        return plans
    }

    func changeHostedPlan(_ plan: DeviceFollowPlan, action: DeviceFollowAction,
                          project: DeviceLocalProject, peer: String) async throws {
        guard let follow = taskHost?.follow, let grant = taskProject(project, for: peer), grant.files else {
            throw DeviceHistorySyncError.notShared
        }
        let request = DeviceTaskRequest.followControl(project: grant, operationID: UUID(), planID: plan.id,
                                                      action: action, revision: plan.revision)
        _ = try await follow.apply(peer, request)
        if action == .resume { try await follow.runDue() }
    }
    #endif

    #if os(macOS)
    @discardableResult
    func revokeProjectAccess(_ row: MacProjectGrantRow,
                             current: @escaping @MainActor () -> Bool) async -> MacProjectRevokeFailure? {
        // A nil failure includes stale requests. It never acknowledges delivery to a peer.
        var failure: MacProjectRevokeFailure?
        // Rebuild against the live settings in update's synchronous save section.
        // A delayed click must never revoke a later grant of the same project.
        await update(settings, rebind: false, revoking: { [self] next in
            guard !Task.isCancelled, current(), supportsProjectTasks, networkRoles.executor,
                  let index = next.peers.firstIndex(where: { $0.id == row.peerID }),
                  next.peers.lazy.filter({ $0.id == row.peerID }).count == 1 else { return false }
            let peer = next.peers[index].id
            return row.remove(peer: peer, grants: &next.peers[index].taskGrants)
        }, revokeFailed: { savedLocally in
            failure = MacProjectRevokeFailure(savedLocally: savedLocally)
        })
        return failure
    }
    #endif

    public func setTaskAccess(_ project: DeviceLocalProject, for peer: String, enabled: Bool, files: Bool = false) async {
        guard !busy, supportsProjectTasks else { return }
        if enabled, !(await localProjects()).contains(project) { return }
        guard !busy, let index = peers.firstIndex(where: { $0.id == peer }) else { return }
        var next = settings
        var grants = peers[index].taskGrants ?? [:]
        if enabled, let old = grants[project.id], old.scope == project.scope, old.files == files { return }
        grants[project.id] = enabled ? .init(id: UUID(), scope: project.scope, files: files) : nil
        next.peers[index].taskGrants = grants
        await update(next, rebind: false)
    }

    private func configureNetwork(_ service: DeviceHistorySync) async throws {
        try await networkHost.configure(roles: networkRoles, members: Set(peers.filter { $0.directoryAccess == true }.map(\.id)),
                                        forwarding: Set(peers.filter { $0.forwardingAccess == true }.map(\.id)))
        await service.installNetwork(taskHost: taskHost, networkHost: networkHost)
    }

    private func stopNetworkLoops() {
        networkEpoch = UUID()
        networkLoops.forEach { $0.cancel() }
        networkLoops.removeAll()
        for relay in relayByCenter.values { Task { await relay.stop() } }
        relayByCenter.removeAll()
        taskChannels.values.forEach { $0.close() }
        taskChannels.removeAll()
        directoryByCenter.removeAll()
        networkMembers = []
        connectedCenters = []
    }

    private var chosenCenters: [String] { [networkRoles.primary, networkRoles.backup].compactMap { $0 } }

    private func startNetworkLoops(_ service: DeviceHistorySync) {
        stopNetworkLoops()
        let epoch = networkEpoch
        for id in chosenCenters {
            guard let peer = peers.first(where: { $0.id == id }) else { continue }
            networkLoops.append(Task { [weak self] in
                while !Task.isCancelled, self?.networkEpoch == epoch {
                    do {
                        let channel = try await deviceDeadline(.seconds(4)) { try await service.openDeviceChannel(to: service.admittedAddress(peer.address)) }
                        defer { channel.close() }
                        while !Task.isCancelled, let roles = self?.networkRoles, self?.networkEpoch == epoch {
                            let address = await service.localAddress
                            let members = try await deviceDeadline(.seconds(4)) {
                                _ = try await channel.network(.register(roles: roles, address: address))
                                return try await channel.network(.init(.members)).members ?? []
                            }
                            guard self?.networkEpoch == epoch else { return }
                            self?.directoryByCenter[id] = members
                            self?.connectedCenters.insert(id)
                            self?.refreshMembers()
                            try await Task.sleep(for: .seconds(20))
                        }
                    } catch {
                        guard self?.networkEpoch == epoch else { return }
                        self?.connectedCenters.remove(id)
                        self?.directoryByCenter[id] = nil
                        self?.refreshMembers()
                        try? await Task.sleep(for: .seconds(3))
                    }
                }
            })
            let destinations = Set(peers.map(\.id)).subtracting(chosenCenters)
            guard !destinations.isEmpty, let port = settings.listeningPort else { continue }
            networkLoops.append(Task { [weak self] in
                while !Task.isCancelled, self?.networkEpoch == epoch {
                    do {
                        let channel = try await deviceDeadline(.seconds(4)) { try await service.openDeviceChannel(to: service.admittedAddress(peer.address)) }
                        defer { channel.close() }
                        let relay = try DeviceNetworkRelay(channel: channel, localIrohPort: port, peers: destinations)
                        guard self?.networkEpoch == epoch else { return }
                        self?.relayByCenter[id] = relay
                        try await relay.run()
                    } catch {
                        guard self?.networkEpoch == epoch else { return }
                        self?.relayByCenter[id] = nil
                        let denied = (error as? DeviceHistorySyncError) == .notShared
                        try? await Task.sleep(for: .seconds(denied ? 20 : 2))
                    }
                }
            })
        }
    }

    private func refreshMembers() {
        var unique = Set<String>()
        networkMembers = chosenCenters.flatMap { directoryByCenter[$0] ?? [] }.filter { unique.insert($0.id).inserted }
    }

    public func pairMember(_ member: DeviceNetworkMember) async throws {
        guard networkMembers.contains(member) else { throw DeviceHistorySyncError.notShared }
        let address = try currentService(for: revision).admittedAddress(member.address())
        guard shares[address.endpointID] == nil, fingerprint != address.endpointID else { throw DeviceHistorySyncError.conflict }
        await pair(.init(address: address), named: member.name)
    }

    private func routes(_ peer: DeviceHistoryPeer) async -> [FloeDeviceLinkAddress] {
        guard let service else { return [] }
        var addresses = [try? service.admittedAddress(peer.address)].compactMap { $0 }
        for member in networkMembers {
            if let address = try? service.admittedAddress(member.address()), address.endpointID == peer.id, !addresses.contains(address) {
                addresses.insert(address, at: 0)
            }
        }
        for id in chosenCenters {
            if let relay = relayByCenter[id], let route = try? await relay.route(to: peer.id) { addresses.append(route) }
        }
        return addresses
    }

    public func deviceTask(_ request: DeviceTaskRequest, from peerID: String) async throws -> DeviceTaskReply {
        guard let peer = peers.first(where: { $0.id == peerID }) else { throw DeviceHistorySyncError.notShared }
        let expected = networkEpoch
        let current = try currentService(for: revision)
        var cached = taskChannels[peerID]
        var attempted: [FloeDeviceLinkAddress] = []
        // Registration and both forwarding pumps start asynchronously on
        // activation. A frozen list taken before the first dial can miss a
        // usable backup for the entire request. Re-read after each failure.
        let discoveryLimit = ContinuousClock.now + .seconds(4)
        while attempted.count < 4 {
            try Task.checkCancellation()
            guard expected == networkEpoch else { throw DeviceHistorySyncError.disconnected }
            let candidate = cached
            cached = nil
            var address: FloeDeviceLinkAddress?
            if candidate == nil {
                address = await routes(peer).first { !attempted.contains($0) }
                guard expected == networkEpoch else { throw DeviceHistorySyncError.disconnected }
                if address == nil {
                    guard !chosenCenters.isEmpty, ContinuousClock.now < discoveryLimit else { break }
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
            }
            var used: DeviceNetworkChannel?
            do {
                let channel: DeviceNetworkChannel
                if let candidate { channel = candidate }
                else if let address {
                    attempted.append(address)
                    channel = try await deviceDeadline(.seconds(2)) { try await current.openDeviceChannel(to: address) }
                } else { break }
                guard expected == networkEpoch else { channel.close(); throw DeviceHistorySyncError.disconnected }
                taskChannels[peerID] = channel
                used = channel
                let reply = try await deviceDeadline(.seconds(4)) { try await channel.task(request) }
                guard expected == networkEpoch, shares[peerID] != nil else { throw DeviceHistorySyncError.notShared }
                return reply
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                if let failure = error as? DeviceHistorySyncError, failure != .disconnected { throw failure }
                guard expected == networkEpoch else { throw DeviceHistorySyncError.disconnected }
                if let used {
                    if taskChannels[peerID] === used { taskChannels.removeValue(forKey: peerID) }
                    used.close()
                    if request.isMutation {
                        throw DeviceHistorySyncError.disconnected
                    }
                }
            }
        }
        throw DeviceHistorySyncError.disconnected
    }
}

#if os(macOS)
enum MacProjectRevokeFailure: Equatable {
    case save, refresh

    init(savedLocally: Bool) {
        self = savedLocally ? .refresh : .save
    }

    func applies(to row: MacProjectGrantRow, peer: String, grants: [UUID: DeviceTaskGrant]?) -> Bool {
        guard row.peerID == peer else { return false }
        switch self {
        case .save: return row.matches(peer: peer, grants: grants)
        case .refresh: return grants?[row.id] == nil
        }
    }
}

/// A revoke-only action from one visible Mac permissions page. Never route
/// by display code, name, position or a project UUID alone.
struct MacProjectGrantRow: Equatable, Identifiable {
    let peerID: String
    let project: DeviceLocalProject
    let grant: DeviceTaskGrant
    var id: UUID { project.id }

    init?(peerID: String, project: DeviceLocalProject, grants: [UUID: DeviceTaskGrant]?) {
        guard let grant = grants?[project.id], grant.scope == project.scope else { return nil }
        self.peerID = peerID
        self.project = project
        self.grant = grant
    }

    func matches(peer: String, grants: [UUID: DeviceTaskGrant]?) -> Bool {
        peerID == peer && project.scope == grant.scope && grants?[project.id] == grant
    }

    /// Only mutate a proposal. The center publishes it only if the normal save succeeds.
    func remove(peer: String, grants: inout [UUID: DeviceTaskGrant]?) -> Bool {
        guard matches(peer: peer, grants: grants) else { return false }
        grants?[project.id] = nil
        return true
    }

    /// Names can exclude ambiguous rows but are never an authority.
    static func unambiguous(_ projects: [DeviceLocalProject]) -> Set<UUID> {
        let groups = Dictionary(grouping: projects) { item in
            item.name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        }
        return Set(groups.compactMap { key, rows -> UUID? in
            guard !key.isEmpty, rows.count == 1 else { return nil }
            return rows.first?.id
        })
    }

    func canRevoke(unavailable: Bool, in projects: [DeviceLocalProject]) -> Bool {
        let matching = projects.filter { $0.id == id }
        if unavailable {
            return matching.isEmpty && Self.unambiguous(projects + [project]).contains(id)
        }
        return matching == [project]
    }
}
#endif
