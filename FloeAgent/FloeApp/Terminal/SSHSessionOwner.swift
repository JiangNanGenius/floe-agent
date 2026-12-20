// FloeApp — SSH terminal session owner (app-internal).
//
// SPDX-License-Identifier: MPL-2.0
//
// Owns the Citadel SSHSessionHandle + PTYSessionHandle for one terminal
// session, OUTSIDE the view lifecycle. Runs the output pump, accepts
// paste/resize, and writes state transitions into RemoteSessionRegistry so
// a backgrounded/relaunched app reports connected/suspended/unknown
// honestly. Views render snapshots; they never hold these handles.

#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import FloeModels
import FloePersistence
import FloeSSH

/// Minimal PTY channel seam so `SSHSessionOwner` write/lifecycle semantics are
/// testable without a socket. `PTYSessionHandle` is the sole production impl.
protocol TerminalPTYChannel: Sendable {
    var output: AsyncThrowingStream<Data, Error> { get }
    func write(_ data: Data) async throws
    func resize(columns: Int, rows: Int) async throws
    func close() async
}

extension PTYSessionHandle: TerminalPTYChannel {}

/// Owns one SSH terminal session's live handles and output pump.
@MainActor
final class SSHSessionOwner {
    static let maximumWriteBytes = 64 * 1024

    let sessionID: UUID
    let hostID: UUID

    private(set) var handle: SSHSessionHandle?
    private(set) var pty: PTYSessionHandle?
    private var channel: (any TerminalPTYChannel)?
    /// Monotonic identity of the attached PTY channel. A write that crosses a
    /// detach/reattach boundary fails as unconfirmed and is never replayed.
    private(set) var connectionGeneration = UUID()
    private(set) var isChannelOpen = false
    private var pumpTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    let presentation = TerminalPresentation()
    private let registry: any RemoteSessionRegistry

    /// Terminal output buffer (bounded; the view renders the tail).
    private(set) var output = Data()
    private(set) var outputEnd = 0
    private let maxOutputBytes = 256 * 1024
    /// Called on the main actor when new output arrives.
    var onOutput: (() -> Void)?
    /// Called on the main actor when the connection drops.
    var onDisconnect: (() -> Void)?

    init(sessionID: UUID, hostID: UUID, registry: any RemoteSessionRegistry) {
        self.sessionID = sessionID
        self.hostID = hostID
        self.registry = registry
    }

    /// Installs the connected handles and starts the output pump.
    func attach(handle: SSHSessionHandle, pty: PTYSessionHandle) {
        self.handle = handle
        attachChannel(pty)
    }

    /// Testable channel installation sharing the exact pump/write path.
    func attachChannel(_ channel: any TerminalPTYChannel) {
        pumpTask?.cancel()
        if let previous = detachChannel() {
            Task { await previous.close() }
        }
        connectionGeneration = UUID()
        self.channel = channel
        if let pty = channel as? PTYSessionHandle { self.pty = pty }
        isChannelOpen = true
        startPump()
    }

    private func startPump() {
        guard let channel else { return }
        pumpTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await chunk in channel.output {
                    if Task.isCancelled { break }
                    self.append(chunk)
                }
            } catch {
                // Stream threw; the disconnect handler marks honest state.
            }
            await self.handlePumpEnded()
        }
    }

    private func append(_ chunk: Data) {
        outputEnd += chunk.count
        output.append(chunk)
        if output.count > maxOutputBytes {
            output = output.suffix(maxOutputBytes)
        }
        // Parse every byte before the bounded history can roll over. SwiftTerm
        // batches display invalidation; observable UI refreshes are capped here.
        presentation.consume(output, byteEnd: outputEnd, generation: sessionID)
        if refreshTask == nil {
            refreshTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self else { return }
                self.refreshTask = nil
                self.onOutput?()
            }
        }
    }

    private func handlePumpEnded() async {
        // An explicit disconnect already closed the channel and recorded
        // `.disconnected`; never overwrite that with `.unknown`.
        guard isChannelOpen else { return }
        let ended = detachChannel()
        await ended?.close()
        // The PTY stream ended. If the app didn't drive this (suspend/
        // disconnect), the socket fate is unknown — never report paused.
        await markState(.unknown)
        onDisconnect?()
    }

    @discardableResult
    private func detachChannel() -> (any TerminalPTYChannel)? {
        isChannelOpen = false
        connectionGeneration = UUID()
        let detached = channel
        channel = nil
        pty = nil
        return detached
    }

    func send(_ data: Data) async throws {
        guard data.count <= Self.maximumWriteBytes else {
            throw TerminalInputError.tooLarge(limit: Self.maximumWriteBytes)
        }
        guard isChannelOpen, let channel else {
            throw TerminalInputError.notConnected
        }
        let generation = connectionGeneration
        try await channel.write(data)
        guard connectionGeneration == generation, isChannelOpen else {
            // Bytes may have reached the old PTY; report unconfirmed and
            // never replay them onto a replacement channel.
            throw TerminalInputError.generationChanged
        }
    }

    func resize(columns: Int, rows: Int) async throws {
        guard columns > 0, rows > 0 else { return }
        guard isChannelOpen, let channel else {
            throw TerminalInputError.notConnected
        }
        try await channel.resize(columns: columns, rows: rows)
    }

    /// Marks the session suspended (app backgrounding). The handle stays
    /// alive; reconciliation on resume re-marks honestly.
    func suspend() async {
        await markState(.suspended)
    }

    func disconnect() async {
        pumpTask?.cancel()
        pumpTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        let closingChannel = detachChannel()
        await closingChannel?.close()
        await handle?.close()
        handle = nil
        await markState(.disconnected)
    }

    private func markState(_ state: RemoteSessionRecord.State) async {
        try? await registry.updateState(
            id: sessionID,
            state: state,
            lastHeartbeatAt: Date()
        )
    }
}
#endif
