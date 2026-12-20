// FloeApp — Terminal view model (thin).
//
// SPDX-License-Identifier: MPL-2.0
//
// Thin binding between the terminal surface and RemoteSessionCenter. Holds
// only presentation state (the rendered output tail); the session handles
// stay in the center's SSHSessionOwner.

#if canImport(SwiftUI) && canImport(UIKit)
import Foundation

/// View model for the terminal surface.
@MainActor
final class TerminalViewModel: ObservableObject {

    /// Raw PTY output interpreted by SwiftTerm.
    static let maximumInputBytes = 64 * 1024

    @Published private(set) var outputData = Data()
    @Published private(set) var outputEnd = 0
    @Published private(set) var error: String?
    @Published private(set) var isSending = false
    @Published private(set) var failedInput: FailedTerminalInput?
    @Published private(set) var lastReceipt: TerminalInputReceipt?
    let presentation: TerminalPresentation

    let sessionID: UUID
    let center: RemoteSessionCenter

    init(sessionID: UUID, center: RemoteSessionCenter) {
        self.sessionID = sessionID
        self.center = center
        self.presentation = center.terminalPresentation(for: sessionID) ?? TerminalPresentation()
    }

    var snapshot: RemoteSessionSnapshot? {
        center.sessions[sessionID]
    }

    var isInteractive: Bool {
        snapshot?.isInteractive == true && center.toolboxSSHHandle(for: sessionID) != nil
    }

    /// Pulls the latest output from the center's owner.
    func refresh() {
        outputData = center.terminalOutput(for: sessionID)
        outputEnd = center.terminalOutputEnd(for: sessionID)
    }

    @discardableResult
    func send(_ data: Data) async -> TerminalInputReceipt {
        guard !data.isEmpty else { return .sent(byteCount: 0, generation: sessionID) }
        guard data.count <= Self.maximumInputBytes else {
            return reject(data, error: .tooLarge(limit: Self.maximumInputBytes))
        }
        guard isInteractive else {
            return reject(data, error: .notConnected)
        }
        do {
            try await center.send(data, to: sessionID)
            error = nil
            failedInput = nil
            let receipt = TerminalInputReceipt.sent(byteCount: data.count, generation: sessionID)
            lastReceipt = receipt
            refresh()
            return receipt
        } catch {
            let mapped = (error as? TerminalInputError) ?? .transportFailed(error.localizedDescription)
            return reject(data, error: mapped)
        }
    }

    /// Explicit retry of retained input on the same live session only.
    func retryFailedInput() async {
        guard !isSending, let failed = failedInput, failed.canRetry, isInteractive else { return }
        isSending = true
        defer { isSending = false }
        failedInput = nil
        error = nil
        _ = await send(failed.data)
    }

    func dismissError() {
        error = nil
        failedInput = nil
    }

    private func reject(_ data: Data, error: TerminalInputError) -> TerminalInputReceipt {
        let message = error.localizedDescription
        failedInput = FailedTerminalInput(
            data: data,
            generation: sessionID,
            message: message,
            canRetry: isInteractive
        )
        self.error = message
        let receipt = TerminalInputReceipt.rejected(error)
        lastReceipt = receipt
        refresh()
        return receipt
    }

    func resize(columns: Int, rows: Int) async {
        guard columns > 0, rows > 0 else { return }
        do { try await center.resize(sessionID: sessionID, columns: columns, rows: rows) }
        catch { self.error = error.localizedDescription }
    }

    func disconnect() async {
        await center.disconnectTerminal(sessionID: sessionID)
    }
}
#endif
