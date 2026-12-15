import Foundation
import FloeDeviceLink
import FloeDeviceSync
#if os(iOS)
import SwiftUI
@main struct PadProbe: App {
    var body: some Scene {
        WindowGroup {
            Text("Floe Sync · Synthetic peer").task {
                await Probe.start(.documentsDirectory, mac: false)
            }
        }
    }
}
#else
@main struct MacProbe {
    static func main() async {
        await Probe.start(URL(fileURLWithPath: CommandLine.arguments[1]), mac: true)
    }
}
#endif

// The harness exchanges ephemeral public addresses and barrier files only.
// History and document bytes must cross the actual Iroh transport.
enum Probe {
    enum Failure: Error { case timeout(String), mismatch(String) }
    static func start(_ rendezvous: URL, mac: Bool) async {
        let role = mac ? "mac" : "pad"
        let receipt = rendezvous.appending(path: role + ".result")
        do {
            try await run(rendezvous, role: role, mac: mac)
            try Data("passed".utf8).write(to: receipt, options: .atomic)
        } catch {
            try? Data(String(describing: error).utf8).write(to: receipt, options: .atomic)
        }
    }

    static func run(_ base: URL, role: String, mac: Bool) async throws {
        let other = mac ? "pad" : "mac"
        let task = UUID(uuidString: "BA91DAC1-3CAE-47B6-B57E-4C1BBCA36E6D")!
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        let root = scratch.appending(path: "files")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        func signal(_ key: String, _ data: Data = Data()) throws {
            try data.write(to: base.appending(path: role + "." + key), options: .atomic)
        }
        @discardableResult func wait(_ key: String) async throws -> Data {
            let file = base.appending(path: other + "." + key)
            for _ in 0..<600 {
                if let bytes = try? Data(contentsOf: file) { return bytes }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure.timeout(key)
        }
        let identity = FloeDeviceLinkIdentity.generate()
        let link = try await FloeDeviceLink.bind(identity: identity, trustedEndpointIDs: [],
                                                 relay: .disabled, bindAddress: "127.0.0.1:0")
        guard let port = link.listeningPort else { throw Failure.mismatch("listen") }
        let me = FloeDeviceLinkAddress(endpointID: identity.endpointID, directAddresses: ["127.0.0.1:\(port)"])
        try signal("address", JSONEncoder().encode(me))
        let peer = try JSONDecoder().decode(FloeDeviceLinkAddress.self, from: await wait("address"))
        guard peer.relayURL == nil, peer.directAddresses.count == 1,
              peer.directAddresses[0].hasPrefix("127.0.0.1:") else { throw Failure.mismatch("address") }
        let history = Data(String(repeating: role + " 合成会话\n", count: 42000).utf8)
        let source = DeviceHistorySource(list: { _ in [.init(id: task, title: "Fixture")] }, export: { _ in history })
        let host = DeviceWorkspaceSyncHost(resolve: { id, _ in
            guard id == task else { throw DeviceHistorySyncError.notShared }
            return DeviceWorkspaceRoot(scope: role, url: root, guardCurrent: {})
        }, ledgerDirectory: scratch.appending(path: "ledger"))
        let sync = DeviceHistorySync(link: link, shares: [:], source: source, workspaceHost: host)
        let shares: [String: Set<UUID>] = [peer.endpointID: [task]]
        try await sync.replaceShares(shares)
        await sync.start()
        do {
            try signal("started")
            try await wait("started")
            let original = Data(repeating: 0x43, count: 1_121_381)
            let updated = Data("iPad 修改".utf8)
            let path = root.appending(path: "来自Mac.bin")
            if mac {
                try original.write(to: path)
                try Data("fixture".utf8).write(to: root.appending(path: ".env"))
            }
            let remote = try await sync.history(task, from: peer)
            guard remote == Data(String(repeating: other + " 合成会话\n", count: 42000).utf8),
                  try await sync.offers(from: peer).first?.workspaceFiles == nil else {
                throw Failure.mismatch("history or independent consent")
            }
            try signal("history")
            try await wait("history")
            try await sync.replaceShares(shares, workspaces: [peer.endpointID: [task: role]])
            try signal("shared")
            try await wait("shared")
            if mac {
                try await wait("edited")
                try await sync.transferWorkspace(task, from: peer) { _ in }
                guard try Data(contentsOf: path) == updated else { throw Failure.mismatch("reverse") }
                try await sync.replaceShares(shares)
                try signal("withdrawn")
                try await wait("blocked")
            } else {
                for _ in 0..<2 { try await sync.transferWorkspace(task, from: peer) { _ in } }
                guard try Data(contentsOf: path) == original,
                      !FileManager.default.fileExists(atPath: root.appending(path: ".env").path)
                else { throw Failure.mismatch("file or exclusion") }
                try updated.write(to: path)
                try signal("edited")
                try await wait("withdrawn")
                do {
                    try await sync.transferWorkspace(task, from: peer) { _ in }
                    throw Failure.mismatch("withdrawal")
                } catch DeviceHistorySyncError.notShared {}
                guard try await sync.history(task, from: peer) == remote else { throw Failure.mismatch("history after withdrawal") }
                try signal("blocked")
            }
            await sync.stop()
        } catch {
            await sync.stop()
            throw error
        }
    }
}
