// SPDX-License-Identifier: MPL-2.0
import AppKit
import FloeDeviceSync
import FloeMacBridgeProtocol

extension MacTaskScheduleCenter {
    func installPairedDrafts(_ sync: DeviceHistorySyncCenter, testSupport: URL?) {
        let host = PairedDraftHost(directory: testSupport?.appendingPathComponent("PairedDrafts")
            ?? URL.applicationSupportDirectory.appending(path: "Floe Mac/PairedDrafts", directoryHint: .isDirectory),
            authorization: { [weak sync] grant in
                guard let sync, sync.activeDraftGrants.contains(grant) else { return nil }
                let peers = sync.peers.filter { $0.projectDraftGrant == grant }
                return peers.count == 1 ? peers.first?.id : nil
            })
        draftHost = host
        sync.installDraftHost(showFolder: { [weak sync] grant in
            Task {
                if let url = try? await host.workspace(for: grant), sync?.activeDraftGrants.contains(grant) == true {
                    NSWorkspace.shared.open(url)
                }
            }
        }, handler: { peer, grant, bytes in
            do { return try await host.handle(peer: peer, grant: grant, request: bytes) }
            catch { throw DeviceHistorySyncError.invalidResponse }
        })
    }

    func updatePairedDrafts(_ sync: DeviceHistorySyncCenter?) async {
        guard let sync, let draftHost else { return }
        await draftHost.poll(active: sync.activeDraftGrants)
    }
}

/// The same project UUID may appear on multiple devices, or after rotating a
/// grant. Stale actions must never fall back to the legacy Bridge service.
struct MacDraftRoute: Hashable, Sendable {
    let peer: String
    let grant: UUID
    let project: String
    var key: String { "paired/" + grant.uuidString + "/" + PairedDraftHost.clientID(peer: peer, project: project) }

    @MainActor func isCurrent(_ sync: DeviceHistorySyncCenter) -> Bool {
        sync.activeDraftGrants.contains(grant) && sync.peers.contains { $0.id == peer && $0.projectDraftGrant == grant }
    }
}
