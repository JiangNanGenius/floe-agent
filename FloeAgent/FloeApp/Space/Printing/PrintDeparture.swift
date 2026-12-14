// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI

@MainActor @Observable final class PrintDeparture {
    enum Action { case save, discard, continueSlicing, stay }
    private(set) var busy = false
    private(set) var presented = false
    @ObservationIgnored private var pending: CheckedContinuation<Action, Never>?
    func ask(busy: Bool) async -> Action {
        guard pending == nil, !Task.isCancelled else { return .stay }
        self.busy = busy
        return await withTaskCancellationHandler {
            await withCheckedContinuation { pending = $0; presented = true }
        } onCancel: { Task { @MainActor in self.resolve(.stay) } }
    }
    func resolve(_ action: Action) {
        presented = false
        let reply = pending
        pending = nil
        reply?.resume(returning: action)
    }
}

struct PrintDepartureDialog: ViewModifier {
    let leave: PrintDeparture
    func body(content: Content) -> some View {
        let t = IDELanguageRunText.t
        content.confirmationDialog(leave.busy ? t("切片仍在进行", "Slicing is in progress") : t("要保存更改的打印设置吗？", "Save changes to print settings?"),
            isPresented: Binding(get: { leave.presented }, set: { shown in
                if !shown { leave.resolve(.stay) }
            }), titleVisibility: .visible) {
                if leave.busy {
                    Button(t("退出并继续切片", "Close and keep slicing")) { leave.resolve(.continueSlicing) }
                } else {
                    Button(t("保存并退出", "Save and close")) { leave.resolve(.save) }
                    Button(t("放弃设置更改", "Discard settings"), role: .destructive) { leave.resolve(.discard) }
                }
                Button(t("留在此处", "Stay here"), role: .cancel) { leave.resolve(.stay) }
            }
    }
}
#endif
