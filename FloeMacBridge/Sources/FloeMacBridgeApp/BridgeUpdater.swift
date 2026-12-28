#if os(macOS)
import AppKit
import Combine
import Foundation
import Sparkle

/// Exact Objective-C selectors are pinned to Sparkle 2.10.1 public headers.
/// This delegate can be contract-tested without starting an updater or UI.
@MainActor
final class BridgeUpdaterDelegate: NSObject, SPUUpdaterDelegate {
    let installation: BridgeUpdateInstallation
    var setFailed: ((Bool) -> Void)?
    init(installation: BridgeUpdateInstallation) { self.installation = installation }

    var source: BridgeUpdateSource = .automatic
    private var feed: BridgeUpdateDelivery?
    private var archive: BridgeUpdateDelivery?
    private var localFeedURL: URL?

    func updater(_ updater: SPUUpdater, mayPerform check: SPUUpdateCheck) throws {
        resetTransfers()
        guard let value = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String else { return }
        let transfer: BridgeUpdateTransfer
        #if FLOE_OTA_REHEARSAL
        if let url = URL(string: value), url.host == "127.0.0.1" {
            transfer = BridgeUpdateTransfer(sources: [url.deletingLastPathComponent().appendingPathComponent("broken.xml"), url], package: nil)
        } else { return }
        #else
        guard value == BridgeUpdateTransfer.canonicalFeed else { return }
        transfer = .feed()
        #endif
        let delivery = try BridgeUpdateDelivery(transfer)
        localFeedURL = try delivery.start()
        feed = delivery
    }

    func feedURLString(for updater: SPUUpdater) -> String? { localFeedURL?.absoluteString }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        archive?.cancel()
        guard let encoded = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              let key = Data(base64Encoded: encoded),
              let transfer = try? BridgeUpdateTransfer.archive(item: item, choice: source, key: key),
              let delivery = try? BridgeUpdateDelivery(transfer), let route = try? delivery.start() else {
            // Fail closed. Sparkle rejects non-HTTP schemes before opening a connection.
            request.url = URL(string: "about:blank")
            return
        }
        archive = delivery
        request.timeoutInterval = Double(transfer.sources.count * 365)
        request.url = route
    }

    func userDidCancelDownload(_ updater: SPUUpdater) { resetTransfers() }

    private func resetTransfers() {
        feed?.cancel(); feed = nil
        archive?.cancel(); archive = nil
        localFeedURL = nil
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock handler: @escaping () -> Void) -> Bool {
        installation.postpone(handler); return true
    }
    // Automatic downloads can be staged for installation on quit without the
    // relaunch callback. Own that standard path too, using the same admission.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock handler: @escaping () -> Void) -> Bool {
        installation.postpone(handler); return true
    }
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        resetTransfers()
        installation.updaterDidFail()
        let error = error as NSError
        let expected = error.domain == SUSparkleErrorDomain &&
            (error.code == SUError.noUpdateError.rawValue || error.code == SUError.installationCanceledError.rawValue)
        setFailed?(installation.activity.isAdmissionClosed || !expected)
    }
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor check: SPUUpdateCheck, error: Error?) {
        resetTransfers()
        // A successful cycle may have handed off to an installer. It must not
        // reopen admission in the gap before the process actually terminates.
        if error != nil {
            installation.updaterDidFail()
            if installation.activity.isAdmissionClosed { setFailed?(true) }
        } else if !installation.activity.isAdmissionClosed {
            setFailed?(false)
        }
    }
}

@MainActor
final class BridgeUpdaterModel: ObservableObject {
    let installation: BridgeUpdateInstallation
    private let delegate: BridgeUpdaterDelegate
    private var controller: SPUStandardUpdaterController!
    private var observations: [NSKeyValueObservation] = []
    private var started = false
    @Published private(set) var failed = false
    @Published var downloadSource: BridgeUpdateSource = .automatic {
        didSet {
            delegate.source = downloadSource
            UserDefaults.standard.set(downloadSource.rawValue, forKey: "FloeUpdateDownloadSource")
        }
    }
    #if FLOE_UNIFIED_MAC && FLOE_MAC_HOST_SMOKE
    var smokeAutomaticChecksFrame: CGRect?
    var smokeDownloadSourceFrame: CGRect?
    #endif

    init(activity: BridgeUpdateActivity) {
        let installation = BridgeUpdateInstallation(activity: activity)
        self.installation = installation
        self.delegate = BridgeUpdaterDelegate(installation: installation)
        let source = UserDefaults.standard.string(forKey: "FloeUpdateDownloadSource").flatMap(BridgeUpdateSource.init(rawValue:)) ?? .automatic
        downloadSource = source
        delegate.source = source
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: delegate, userDriverDelegate: nil)
        installation.stateChanged = { [weak self] in self?.objectWillChange.send() }
        delegate.setFailed = { [weak self] in self?.failed = $0 }
        let updater = controller.updater
        func observe<Value>(_ keyPath: KeyPath<SPUUpdater, Value>) -> NSKeyValueObservation {
            updater.observe(keyPath, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.objectWillChange.send() }
            }
        }
        observations = [observe(\.canCheckForUpdates), observe(\.automaticallyChecksForUpdates),
                        observe(\.automaticallyDownloadsUpdates), observe(\.allowsAutomaticUpdates)]
    }
    var updater: SPUUpdater { controller.updater }
    var canCheckForUpdates: Bool { started && !needsRestartAfterFailure && updater.canCheckForUpdates }
    var needsRestartAfterFailure: Bool { failed && installation.activity.isAdmissionClosed }
    var automaticallyChecks: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }
    var automaticallyDownloads: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set { updater.automaticallyDownloadsUpdates = newValue }
    }
    var allowsAutomaticDownloads: Bool { updater.allowsAutomaticUpdates }
    func start() {
        guard !started else { return }
        do { try updater.start(); started = true }
        catch { failed = true }
        objectWillChange.send()
    }
    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        failed = false; controller.checkForUpdates(nil)
    }
}
#endif
