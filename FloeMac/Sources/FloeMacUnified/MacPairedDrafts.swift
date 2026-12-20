// SPDX-License-Identifier: MPL-2.0
import AppKit
import FloeDeviceSync

private let pairedDraftHost = PairedDraftHost(directory:
    URL.applicationSupportDirectory.appending(path: "Floe Mac/PairedDrafts", directoryHint: .isDirectory))

extension MacTaskScheduleCenter {
    func updatePairedDrafts(_ sync: DeviceHistorySyncCenter?) async {
        guard let sync else { return }
        if !sync.canHostProjectDrafts {
            sync.installDraftHost(showFolder: { grant in
                Task {
                    if let url = try? await pairedDraftHost.workspace(for: grant) {
                        NSWorkspace.shared.open(url)
                    }
                }
            }, handler: { peer, grant, bytes in
                do { return try await pairedDraftHost.handle(peer: peer, grant: grant, request: bytes) }
                catch { throw DeviceHistorySyncError.invalidResponse }
            })
        }
        await pairedDraftHost.poll(active: sync.activeDraftGrants)
    }
}
