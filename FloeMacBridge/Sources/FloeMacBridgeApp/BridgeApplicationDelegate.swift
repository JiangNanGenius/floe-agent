#if os(macOS)
import AppKit

@MainActor
final class BridgeApplicationDelegate: NSObject, NSApplicationDelegate {
    static weak var model: BridgeAppModel?
    #if FLOE_UNIFIED_MAC
    func applicationWillFinishLaunching(_ notification: Notification) {
        #if FLOE_MAC_HOST_SMOKE
        guard !CommandLine.arguments.contains(UnifiedMacSmoke.flag) else { return }
        #endif
        MacTaskNotifications.shared.install { id in Self.model?.openNotifiedTask(id) }
    }
    #endif
    func applicationDidFinishLaunching(_ notification: Notification) { Self.model?.applicationDidFinishLaunching() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.model?.reopenPreferredWindow()
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: { $0.scheme == "floe-bridge" && $0.host == "connect" }) {
            Self.model?.openSettings(.bridge)
        }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model else { return .terminateNow }
        #if FLOE_UNIFIED_MAC
        if model.macWorkspace?.saveDraftsForExit() == false {
            let alert = NSAlert()
            alert.messageText = String(localized: "host.mode.draftSaveFailed")
            alert.informativeText = MacComposerInputText.t(
                "请先处理未保存的草稿，再退出。", "Resolve unsaved drafts before quitting.")
            alert.runModal()
            return .terminateCancel
        }
        #endif
        guard model.updates.installation.reserveForTerminationIfIdle() else {
            model.error = String(localized: "Floe Bridge is finishing work. Try again when it is idle.")
            return .terminateCancel
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) { Self.model?.stopListenerForTermination() }
}
#endif
